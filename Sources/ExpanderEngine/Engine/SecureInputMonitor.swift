import Carbon.HIToolbox
import Cocoa
import Darwin
import Foundation
import IOKit

public final class SecureInputMonitor {
    public static let shared = SecureInputMonitor()

    public struct LockStatus: Equatable {
        public enum AttributionSource: String, Equatable {
            case iokitHolder
            case frontmostFallback
            case none
        }

        public let isLocked: Bool
        public let holdingPID: pid_t?
        public let holdingAppName: String?
        public let holdingExecutablePath: String?
        public let attributionSource: AttributionSource

        public init(
            isLocked: Bool,
            holdingPID: pid_t?,
            holdingAppName: String?,
            holdingExecutablePath: String?,
            attributionSource: AttributionSource = .none
        ) {
            self.isLocked = isLocked
            self.holdingPID = holdingPID
            self.holdingAppName = holdingAppName
            self.holdingExecutablePath = holdingExecutablePath
            self.attributionSource = attributionSource
        }
    }

    struct ProcessInfoSnapshot: Equatable {
        let pid: pid_t
        let name: String?
        let executablePath: String?
    }

    private var monitorTimer: DispatchSourceTimer?
    private let monitorQueue = DispatchQueue(label: "com.devtype.secureinputmonitor", qos: .utility)
    /// Timer ownership, generation and the edge gate share one lock. Cancellation
    /// alone does not revoke a timer handler or a delivery already queued on main.
    private let stateLock = UnfairLock()
    private var generation: UUID?
    private var lastReportedLocked: Bool?
    private let statusProvider: (() -> LockStatus)?
    private let isSecureInputEnabled: () -> Bool
    private let consoleUsersProvider: () -> [[String: Any]]?
    private let runningApplicationLookup: (pid_t) -> ProcessInfoSnapshot?
    private let pidPathLookup: (pid_t) -> String?
    private let frontmostApplicationProvider: () -> ProcessInfoSnapshot?

    public init() {
        statusProvider = nil
        isSecureInputEnabled = { IsSecureEventInputEnabled() }
        consoleUsersProvider = Self.readIOConsoleUsers
        runningApplicationLookup = Self.lookupRunningApplication
        pidPathLookup = Self.executablePath(for:)
        frontmostApplicationProvider = Self.lookupFrontmostApplication
    }

    /// Deterministic state source for lifecycle tests; production always uses the OS probe.
    init(statusProvider: @escaping () -> LockStatus) {
        self.statusProvider = statusProvider
        isSecureInputEnabled = { IsSecureEventInputEnabled() }
        consoleUsersProvider = Self.readIOConsoleUsers
        runningApplicationLookup = Self.lookupRunningApplication
        pidPathLookup = Self.executablePath(for:)
        frontmostApplicationProvider = Self.lookupFrontmostApplication
    }

    /// Deterministic OS-probe stubs for unit testing IOKit holder attribution and fallbacks.
    init(
        isSecureInputEnabled: @escaping () -> Bool,
        consoleUsersProvider: @escaping () -> [[String: Any]]? = SecureInputMonitor.readIOConsoleUsers,
        runningApplicationLookup: @escaping (pid_t) -> ProcessInfoSnapshot? = SecureInputMonitor.lookupRunningApplication,
        pidPathLookup: @escaping (pid_t) -> String? = SecureInputMonitor.executablePath(for:),
        frontmostApplicationProvider: @escaping () -> ProcessInfoSnapshot? = SecureInputMonitor.lookupFrontmostApplication
    ) {
        statusProvider = nil
        self.isSecureInputEnabled = isSecureInputEnabled
        self.consoleUsersProvider = consoleUsersProvider
        self.runningApplicationLookup = runningApplicationLookup
        self.pidPathLookup = pidPathLookup
        self.frontmostApplicationProvider = frontmostApplicationProvider
    }

    deinit {
        stopMonitoring()
    }

    static func pollingInterval(_ interval: TimeInterval) -> TimeInterval {
        guard interval.isFinite, interval > 0 else { return 0.35 }
        return min(5, max(0.05, interval))
    }

    private func shouldReport(_ isLocked: Bool, generation expected: UUID) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard generation == expected else { return false }
        guard lastReportedLocked == nil || lastReportedLocked != isLocked else { return false }
        lastReportedLocked = isLocked
        return true
    }

    private func isCurrent(_ expected: UUID) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return generation == expected
    }

    public func startMonitoring(interval: TimeInterval = 0.35, onChange: @escaping (LockStatus) -> Void) {
        let interval = Self.pollingInterval(interval)
        let currentGeneration = UUID()
        let timer = DispatchSource.makeTimerSource(queue: monitorQueue)
        timer.schedule(deadline: .now(), repeating: interval)
        timer.setEventHandler { [weak self] in
            guard let self, self.isCurrent(currentGeneration) else { return }
            let status: LockStatus
            if let provider = self.statusProvider {
                status = provider()
                guard self.shouldReport(status.isLocked, generation: currentGeneration) else { return }
            } else {
                // Sample the flag first. Attribution (IOKit holder / frontmost app) is only
                // worth building on a transition, and Secure Input can stay on for hours.
                let isLocked = self.isSecureInputEnabled()
                guard self.shouldReport(isLocked, generation: currentGeneration) else { return }
                status = self.lockStatus(isLocked: isLocked)
            }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.isCurrent(currentGeneration) else { return }
                let app = DevTypeLog.boundedPublicIdentifier(
                    status.holdingAppName,
                    label: "appName"
                )
                let pid = status.holdingPID.map { String($0) } ?? "nil"
                let source = status.attributionSource.rawValue
                DevTypeLog.secureInput.info(
                    "[SecureInput] lock \(status.isLocked ? "enabled" : "released", privacy: .public) source=\(source, privacy: .public) holder=\(app, privacy: .public) pid=\(pid, privacy: .public)"
                )
                onChange(status)
            }
        }

        stateLock.lock()
        monitorTimer?.cancel()
        generation = currentGeneration
        lastReportedLocked = nil
        monitorTimer = timer
        // Resume while ownership is locked: stop/start from another thread cannot
        // cancel an unresumed source and deallocate it in the suspended state.
        timer.resume()
        stateLock.unlock()
        DevTypeLog.secureInput.info("[SecureInput] monitor started interval=\(interval, privacy: .public)s")
    }

    public func stopMonitoring() {
        stateLock.lock()
        let wasMonitoring = monitorTimer != nil
        generation = nil
        monitorTimer?.cancel()
        monitorTimer = nil
        lastReportedLocked = nil
        stateLock.unlock()
        if wasMonitoring {
            DevTypeLog.secureInput.debug("[SecureInput] monitor stopped")
        }
    }

    public func checkLockStatus() -> LockStatus {
        if let provider = statusProvider {
            return provider()
        }
        return lockStatus(isLocked: isSecureInputEnabled())
    }

    func lockStatus(isLocked: Bool) -> LockStatus {
        guard isLocked else {
            return LockStatus(
                isLocked: false,
                holdingPID: nil,
                holdingAppName: nil,
                holdingExecutablePath: nil,
                attributionSource: .none
            )
        }

        if let consoleUsers = consoleUsersProvider(),
           let holderPID = Self.resolveSecureInputPID(from: consoleUsers) {
            if let runningApp = runningApplicationLookup(holderPID) {
                let resolvedPath = runningApp.executablePath ?? pidPathLookup(holderPID)
                let resolvedName = runningApp.name
                    ?? resolvedPath.map { URL(fileURLWithPath: $0).lastPathComponent }
                return LockStatus(
                    isLocked: true,
                    holdingPID: holderPID,
                    holdingAppName: resolvedName,
                    holdingExecutablePath: resolvedPath,
                    attributionSource: .iokitHolder
                )
            }

            if let daemonPath = pidPathLookup(holderPID) {
                let daemonName = URL(fileURLWithPath: daemonPath).lastPathComponent
                return LockStatus(
                    isLocked: true,
                    holdingPID: holderPID,
                    holdingAppName: daemonName.isEmpty ? nil : daemonName,
                    holdingExecutablePath: daemonPath,
                    attributionSource: .iokitHolder
                )
            }

            return LockStatus(
                isLocked: true,
                holdingPID: holderPID,
                holdingAppName: nil,
                holdingExecutablePath: nil,
                attributionSource: .iokitHolder
            )
        }

        // Fallback when IOKit did not return a positive Secure Input holder PID.
        if let frontApp = frontmostApplicationProvider() {
            return LockStatus(
                isLocked: true,
                holdingPID: frontApp.pid,
                holdingAppName: frontApp.name ?? "Active Password/Secure Field",
                holdingExecutablePath: frontApp.executablePath ?? "Unknown",
                attributionSource: .frontmostFallback
            )
        }

        return LockStatus(
            isLocked: true,
            holdingPID: nil,
            holdingAppName: "Secure Field Application",
            holdingExecutablePath: nil,
            attributionSource: .none
        )
    }

    static func resolveSecureInputPID(from consoleUsers: [[String: Any]]) -> pid_t? {
        let onConsoleSessions = consoleUsers.filter(isOnConsoleSession)
        if !onConsoleSessions.isEmpty {
            for session in onConsoleSessions {
                if let pid = secureInputPID(from: session) {
                    return pid
                }
            }
            return nil
        }

        for session in consoleUsers {
            if let pid = secureInputPID(from: session) {
                return pid
            }
        }
        return nil
    }

    private static func isOnConsoleSession(_ session: [String: Any]) -> Bool {
        if let flag = session["kCGSSessionOnConsoleKey"] as? Bool {
            return flag
        }
        if let number = session["kCGSSessionOnConsoleKey"] as? NSNumber {
            return number.boolValue
        }
        return false
    }

    private static func secureInputPID(from session: [String: Any]) -> pid_t? {
        guard let raw = session["kCGSSessionSecureInputPID"], !(raw is Bool) else { return nil }
        let value: Int64?
        if let pidValue = raw as? pid_t {
            value = Int64(pidValue)
        } else if let intValue = raw as? Int {
            value = Int64(intValue)
        } else if let number = raw as? NSNumber {
            value = number.int64Value
        } else {
            value = nil
        }
        guard let value, value > 0, value <= Int64(pid_t.max) else { return nil }
        return pid_t(value)
    }

    private static func readIOConsoleUsers() -> [[String: Any]]? {
        let rootEntry = IORegistryGetRootEntry(kIOMainPortDefault)
        guard rootEntry != 0 else { return nil }
        defer { _ = IOObjectRelease(rootEntry) }

        guard let property = IORegistryEntryCreateCFProperty(
            rootEntry,
            "IOConsoleUsers" as CFString,
            kCFAllocatorDefault,
            0
        )?.takeRetainedValue() else {
            return nil
        }
        return property as? [[String: Any]]
    }

    private static func lookupRunningApplication(_ pid: pid_t) -> ProcessInfoSnapshot? {
        guard let app = NSRunningApplication(processIdentifier: pid) else { return nil }
        let name = app.localizedName ?? app.bundleIdentifier
        let path = app.bundleURL?.path ?? app.executableURL?.path
        return ProcessInfoSnapshot(pid: pid, name: name, executablePath: path)
    }

    private static func lookupFrontmostApplication() -> ProcessInfoSnapshot? {
        guard let frontApp = NSWorkspace.shared.frontmostApplication else { return nil }
        let pid = frontApp.processIdentifier
        let appName = frontApp.localizedName ?? frontApp.bundleIdentifier ?? "Active Password/Secure Field"
        let execPath = frontApp.bundleURL?.path ?? frontApp.executableURL?.path ?? "Unknown"
        return ProcessInfoSnapshot(pid: pid, name: appName, executablePath: execPath)
    }

    private static func executablePath(for pid: pid_t) -> String? {
        // libproc's PROC_PIDPATHINFO_MAXSIZE is `(4*MAXPATHLEN)`, a macro Swift does not import.
        let bufferSize = 4 * Int(MAXPATHLEN)
        guard bufferSize > 0 else { return nil }
        var buffer = [UInt8](repeating: 0, count: bufferSize)
        let length = proc_pidpath(pid, &buffer, UInt32(bufferSize))
        guard length > 0 else { return nil }
        let count = min(Int(length), bufferSize)
        guard let rawPath = String(bytes: buffer[..<count], encoding: .utf8) else { return nil }
        let path = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        return path.isEmpty ? nil : path
    }
}
