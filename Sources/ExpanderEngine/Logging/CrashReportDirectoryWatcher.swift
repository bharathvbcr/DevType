import Darwin
import Foundation

/// Watches a `DiagnosticReports` directory briefly after launch for a late-arriving `.ips`
/// crash report using a read-only `O_EVTONLY` file descriptor and a hard timeout.
///
/// All directory scans run off the main thread on a private utility queue. The `O_EVTONLY`
/// file descriptor is always closed in the `DispatchSource` cancel handler so descriptor leaks
/// cannot occur on match, timeout expiry, `cancel()`, or deallocation.
public final class CrashReportDirectoryWatcher {
    public static let defaultTimeout: TimeInterval = 15

    public let incidentID: UUID

    private let queue: DispatchQueue
    private let lock = NSLock()
    private let directoryFD: Int32
    private var source: DispatchSourceFileSystemObject?
    private var timeoutWorkItem: DispatchWorkItem?
    private var isFinished = false
    private var isDescriptorClosed = false
    private var descriptorCloseStatus: Int32?
    private var onDescriptorClosedCallback: (() -> Void)?

    private let scan: () -> CrashIncidentRecord?
    private let onComplete: (CrashIncidentRecord?) -> Void

    var fileDescriptorForTesting: Int32 {
        directoryFD
    }

    var isDescriptorClosedForTesting: Bool {
        lock.lock()
        defer { lock.unlock() }
        return isDescriptorClosed
    }

    var closeStatusForTesting: Int32? {
        lock.lock()
        defer { lock.unlock() }
        return descriptorCloseStatus
    }

    func setOnDescriptorClosedForTesting(_ callback: @escaping () -> Void) {
        lock.lock()
        if isDescriptorClosed {
            lock.unlock()
            callback()
            return
        }
        onDescriptorClosedCallback = callback
        lock.unlock()
    }

    init?(
        incident: CrashIncidentRecord,
        priorSentinel: UncleanExitSentinel.PreviousSentinel,
        diagnosticReportsDirectory: URL,
        crashHistoryStore: CrashHistoryStore,
        timeout: TimeInterval = CrashReportDirectoryWatcher.defaultTimeout,
        updateGlobalState: Bool = false,
        onComplete: @escaping (CrashIncidentRecord?) -> Void
    ) {
        guard let fd = Self.openWatchableDirectory(at: diagnosticReportsDirectory) else {
            return nil
        }

        self.incidentID = incident.id
        self.directoryFD = fd
        self.queue = DispatchQueue(
            label: "com.devtype.crash-report-watcher.\(incident.id.uuidString)",
            qos: .utility
        )
        self.scan = {
            UncleanExitSentinel.attachLateCrashReport(
                for: incident,
                priorSentinel: priorSentinel,
                diagnosticReportsDirectory: diagnosticReportsDirectory,
                crashHistoryStore: crashHistoryStore,
                updateGlobalState: updateGlobalState
            )
        }
        self.onComplete = onComplete

        let fileSystemSource = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: .write,
            queue: queue
        )
        fileSystemSource.setEventHandler { [weak self] in
            self?.performScan(isFinalTimeoutScan: false)
        }
        fileSystemSource.setCancelHandler { [weak self] in
            let closeStatus = Darwin.close(fd)
            self?.markDescriptorClosed(closeStatus: closeStatus)
        }

        let workItem = DispatchWorkItem { [weak self] in
            self?.performScan(isFinalTimeoutScan: true)
        }

        self.source = fileSystemSource
        self.timeoutWorkItem = workItem

        fileSystemSource.resume()
        let clampedTimeout = max(0, timeout)
        queue.asyncAfter(deadline: .now() + clampedTimeout, execute: workItem)
        // Catch reports that landed in the narrow window between `noteLaunch()` and watcher setup.
        queue.async { [weak self] in
            self?.performScan(isFinalTimeoutScan: false)
        }
    }

    deinit {
        cancel()
    }

    /// Stops watching immediately and triggers the `DispatchSource` cancel handler to close
    /// the `O_EVTONLY` directory file descriptor. Safe to call from any thread and idempotent.
    public func cancel() {
        lock.lock()
        isFinished = true
        let sourceToCancel = source
        let timerToCancel = timeoutWorkItem
        source = nil
        timeoutWorkItem = nil
        lock.unlock()

        timerToCancel?.cancel()
        sourceToCancel?.cancel()
    }

    private func performScan(isFinalTimeoutScan: Bool) {
        lock.lock()
        if isFinished {
            lock.unlock()
            return
        }
        lock.unlock()

        let matched = scan()

        lock.lock()
        if isFinished {
            lock.unlock()
            return
        }
        guard matched != nil || isFinalTimeoutScan else {
            lock.unlock()
            return
        }
        isFinished = true
        let sourceToCancel = source
        let timerToCancel = timeoutWorkItem
        source = nil
        timeoutWorkItem = nil
        lock.unlock()

        timerToCancel?.cancel()
        sourceToCancel?.cancel()

        let completion = onComplete
        DispatchQueue.main.async {
            completion(matched)
        }
    }

    private func markDescriptorClosed(closeStatus: Int32) {
        lock.lock()
        isDescriptorClosed = true
        descriptorCloseStatus = closeStatus
        let callback = onDescriptorClosedCallback
        onDescriptorClosedCallback = nil
        lock.unlock()

        callback?()
    }

    private static func openWatchableDirectory(at directory: URL) -> Int32? {
        var info = stat()
        guard lstat(directory.path, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFDIR,
              access(directory.path, R_OK | X_OK) == 0
        else {
            return nil
        }

        let fd = open(directory.path, O_EVTONLY | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else {
            return nil
        }

        var confirmed = stat()
        guard fstat(fd, &confirmed) == 0,
              (confirmed.st_mode & S_IFMT) == S_IFDIR
        else {
            _ = Darwin.close(fd)
            return nil
        }

        return fd
    }
}
