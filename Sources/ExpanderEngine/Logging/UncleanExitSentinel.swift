import Darwin
import Foundation

/// Records whether the previous process exited without reaching a normal termination.
///
/// `NSSetUncaughtExceptionHandler` only observes uncaught Objective-C exceptions. A Mach
/// exception such as `EXC_BREAKPOINT` / `SIGTRAP` (for example `dispatch_assert_queue`)
/// kills the process without entering that handler and without running
/// `applicationWillTerminate`. The sentinel file is the evidence those exits leave behind.
/// This type does not install a signal handler.
public enum UncleanExitSentinel {
    static let sentinelFileName = "unclean-exit.sentinel"
    /// Legacy plain-text sentinel contents written by older DevType builds.
    static let legacySentinelContents = "devtype-unclean-exit\n"
    /// Bounded sentinel read limit (4 KiB is far above the JSON payload size).
    static let maximumSentinelBytes = 4_096
    /// One mebibyte is enough for a DevType `.ips`. Anything larger is not read.
    static let maximumCrashReportBytes = 1 << 20

    struct SentinelPayload: Codable, Equatable, Sendable {
        let pid: Int32
        let launchedAt: Date
    }

    public struct PreviousSentinel: Equatable, Sendable {
        public let pid: Int32?
        public let launchedAt: Date

        public init(pid: Int32?, launchedAt: Date) {
            self.pid = pid
            self.launchedAt = launchedAt
        }
    }

    struct LaunchResult: Equatable {
        let previousRunUnclean: Bool
        let sentinelWritten: Bool
        let attachment: CrashFacts?
        let incident: CrashIncidentRecord?
        let priorSentinel: PreviousSentinel?
    }

    struct CrashFacts: Equatable {
        let basename: String
        let pid: Int32?
        let appVersion: String?
        let exceptionType: String?
        let faultingQueue: String?
    }

    private struct ParsedCrashReport {
        let facts: CrashFacts
        let hasInvalidPID: Bool
        let reportTimestamp: Date?
    }

    private static let stateLock = NSLock()
    private static var storedLines: [String] = []
    private static var storedPendingIncident: CrashIncidentRecord?
    private static var storedPriorSentinel: PreviousSentinel?

    /// Production launch. The file URL goes through `SupportDirectory.file`.
    /// A failed write is logged and does not fail launch.
    public static func noteLaunch() {
        let result = noteLaunch(
            sentinelFileURL: SupportDirectory.file(sentinelFileName),
            diagnosticReportsDirectory: defaultDiagnosticReportsDirectory,
            crashHistoryStore: .shared,
            currentPID: getpid(),
            now: Date()
        )
        let lines = diagnosticLines(for: result)
        stateLock.lock()
        storedLines = lines
        storedPendingIncident = result.incident
        storedPriorSentinel = result.attachment == nil ? result.priorSentinel : nil
        stateLock.unlock()
    }

    /// Production termination. Called at the end of `applicationWillTerminate`, so a crash
    /// during cleanup still leaves the sentinel in place. A failed delete is logged.
    public static func noteCleanTermination() {
        _ = clearSentinel(at: SupportDirectory.file(sentinelFileName))
    }

    /// Returns the newly recorded crash incident for this launch if it has not yet been handled.
    public static func pendingCrashIncident() -> CrashIncidentRecord? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return storedPendingIncident
    }

    /// Marks the pending launch crash incident as handled/dismissed so it never re-prompts.
    public static func markPendingCrashIncidentHandled(id: UUID) {
        stateLock.lock()
        if storedPendingIncident?.id == id {
            storedPendingIncident = nil
            storedPriorSentinel = nil
        }
        stateLock.unlock()
        _ = CrashHistoryStore.shared.markPrompted(id: id)
    }

    /// Starts a short-lived directory watcher for a late-arriving `.ips` file when launch
    /// recorded an unclean exit without an attached crash report.
    /// Returns `nil` when no unwatched pending incident exists or when `DiagnosticReports`
    /// is missing or unreadable.
    public static func startLateCrashReportWatcher(
        timeout: TimeInterval = CrashReportDirectoryWatcher.defaultTimeout,
        onComplete: @escaping (CrashIncidentRecord?) -> Void
    ) -> CrashReportDirectoryWatcher? {
        stateLock.lock()
        let incident = storedPendingIncident
        let priorSentinel = storedPriorSentinel
        stateLock.unlock()

        guard let incident, incident.ipsFilename == nil, let priorSentinel else {
            return nil
        }
        return CrashReportDirectoryWatcher(
            incident: incident,
            priorSentinel: priorSentinel,
            diagnosticReportsDirectory: defaultDiagnosticReportsDirectory,
            crashHistoryStore: .shared,
            timeout: timeout,
            updateGlobalState: true,
            onComplete: onComplete
        )
    }

    static func lastDiagnosticLines() -> [String] {
        stateLock.lock()
        defer { stateLock.unlock() }
        return storedLines
    }

    static func noteLaunch(
        supportDirectory: URL,
        diagnosticReportsDirectory: URL,
        crashHistoryStore: CrashHistoryStore? = nil,
        currentPID: Int32 = getpid(),
        now: Date = Date()
    ) -> LaunchResult {
        let store = crashHistoryStore ?? CrashHistoryStore(
            fileURL: supportDirectory.appendingPathComponent(CrashHistoryStore.fileName, isDirectory: false)
        )
        return noteLaunch(
            sentinelFileURL: supportDirectory.appendingPathComponent(sentinelFileName, isDirectory: false),
            diagnosticReportsDirectory: diagnosticReportsDirectory,
            crashHistoryStore: store,
            currentPID: currentPID,
            now: now
        )
    }

    @discardableResult
    static func noteCleanTermination(supportDirectory: URL) -> Bool {
        clearSentinel(
            at: supportDirectory.appendingPathComponent(sentinelFileName, isDirectory: false)
        )
    }

    static func diagnosticLines(for result: LaunchResult) -> [String] {
        guard result.previousRunUnclean else { return [] }
        var lines = ["unclean: yes"]
        guard let attachment = result.attachment else { return lines }
        lines.append("ips: \(attachment.basename)")
        if let appVersion = attachment.appVersion {
            lines.append("version: \(appVersion)")
        }
        if let exceptionType = attachment.exceptionType {
            lines.append("exception: \(exceptionType)")
        }
        if let faultingQueue = attachment.faultingQueue {
            lines.append("queue: \(faultingQueue)")
        }
        return lines
    }

    static var defaultDiagnosticReportsDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent("Logs", isDirectory: true)
            .appendingPathComponent("DiagnosticReports", isDirectory: true)
    }

    static func attachLateCrashReport(
        for incident: CrashIncidentRecord,
        priorSentinel: PreviousSentinel,
        diagnosticReportsDirectory: URL,
        crashHistoryStore: CrashHistoryStore,
        updateGlobalState: Bool
    ) -> CrashIncidentRecord? {
        let recordedFilenames = Set(crashHistoryStore.records().compactMap(\.ipsFilename))
        guard let attachment = newestMatchingCrashReport(
            in: diagnosticReportsDirectory,
            priorSentinel: priorSentinel,
            excludedFilenames: recordedFilenames
        ) else {
            return nil
        }
        logUnclean(attachment)
        let summaryResult = LaunchResult(
            previousRunUnclean: true,
            sentinelWritten: true,
            attachment: attachment,
            incident: nil,
            priorSentinel: priorSentinel
        )
        let lines = diagnosticLines(for: summaryResult)
        let updated = CrashIncidentRecord(
            id: incident.id,
            detectedAt: incident.detectedAt,
            appVersion: attachment.appVersion ?? incident.appVersion,
            macOSVersion: incident.macOSVersion,
            ipsFilename: attachment.basename,
            exceptionType: attachment.exceptionType ?? incident.exceptionType,
            faultingQueue: attachment.faultingQueue ?? incident.faultingQueue,
            summaryLines: lines,
            dismissedAt: nil
        )
        _ = crashHistoryStore.record(updated)
        if updateGlobalState {
            stateLock.lock()
            storedLines = lines
            if storedPendingIncident?.id == incident.id || storedPendingIncident == nil {
                storedPendingIncident = updated
            }
            storedPriorSentinel = nil
            stateLock.unlock()
        }
        return updated
    }

    private static func noteLaunch(
        sentinelFileURL: URL,
        diagnosticReportsDirectory: URL,
        crashHistoryStore: CrashHistoryStore,
        currentPID: Int32,
        now: Date
    ) -> LaunchResult {
        let priorSentinel = readPreviousSentinel(at: sentinelFileURL)
        let previousRunUnclean = priorSentinel != nil
        let attachment: CrashFacts?
        if let priorSentinel {
            let recordedFilenames = Set(crashHistoryStore.records().compactMap(\.ipsFilename))
            attachment = newestMatchingCrashReport(
                in: diagnosticReportsDirectory,
                priorSentinel: priorSentinel,
                excludedFilenames: recordedFilenames
            )
        } else {
            attachment = nil
        }
        var incident: CrashIncidentRecord?
        if previousRunUnclean {
            logUnclean(attachment)
            let preliminary = LaunchResult(
                previousRunUnclean: true,
                sentinelWritten: false,
                attachment: attachment,
                incident: nil,
                priorSentinel: priorSentinel
            )
            let record = CrashIncidentRecord(
                detectedAt: now,
                appVersion: attachment?.appVersion,
                macOSVersion: ProcessInfo.processInfo.operatingSystemVersionString,
                ipsFilename: attachment?.basename,
                exceptionType: attachment?.exceptionType,
                faultingQueue: attachment?.faultingQueue,
                summaryLines: diagnosticLines(for: preliminary)
            )
            _ = crashHistoryStore.record(record)
            incident = record
        } else {
            _ = crashHistoryStore.prune()
        }
        let sentinelWritten = writeSentinel(at: sentinelFileURL, pid: currentPID, launchedAt: now)
        if sentinelWritten {
            DevTypeLog.app.info("[Diagnostics] unclean-exit sentinel armed")
        }
        return LaunchResult(
            previousRunUnclean: previousRunUnclean,
            sentinelWritten: sentinelWritten,
            attachment: attachment,
            incident: incident,
            priorSentinel: priorSentinel
        )
    }

    private static func writeSentinel(at url: URL, pid: Int32, launchedAt: Date) -> Bool {
        let parent = url.deletingLastPathComponent()
        var isDirectory: ObjCBool = false
        let parentExists = FileManager.default.fileExists(atPath: parent.path, isDirectory: &isDirectory)
        if parentExists && !isDirectory.boolValue {
            logIOFailure("write", POSIXError(.ENOTDIR))
            return false
        }
        do {
            if !parentExists {
                try FileManager.default.createDirectory(
                    at: parent,
                    withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700]
                )
            }
            // Floor to milliseconds so ISO-8601 serialization never rounds `launchedAt`
            // ahead of the filesystem timestamp of a report written immediately after launch.
            let flooredLaunchedAt = Date(
                timeIntervalSince1970: floor(launchedAt.timeIntervalSince1970 * 1_000) / 1_000
            )
            let payload = SentinelPayload(pid: pid, launchedAt: flooredLaunchedAt)
            let data = try encodeSentinelPayload(payload)
            try FilePermissions.atomicWrite(data, to: url)
            return true
        } catch {
            logIOFailure("write", error)
            return false
        }
    }

    private static func encodeSentinelPayload(_ payload: SentinelPayload) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            let formatted = makeISO8601Formatter(fractionalSeconds: true).string(from: date)
            try container.encode(formatted)
        }
        var data = try encoder.encode(payload)
        data.append(UInt8(ascii: "\n"))
        return data
    }

    static func decodeSentinelPayload(from data: Data) -> SentinelPayload? {
        guard !data.isEmpty, data.count <= maximumSentinelBytes else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let raw = try container.decode(String.self)
            if let date = parseISO8601Date(raw) {
                return date
            }
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Invalid ISO-8601 launchedAt timestamp"
            )
        }
        guard let payload = try? decoder.decode(SentinelPayload.self, from: data),
              payload.pid > 0
        else {
            return nil
        }
        return payload
    }

    private static func readPreviousSentinel(at url: URL) -> PreviousSentinel? {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return nil }
        guard (info.st_mode & S_IFMT) == S_IFREG else { return nil }

        let fallbackDate = modificationDate(from: info)
        guard info.st_size >= 0, info.st_size <= off_t(maximumSentinelBytes) else {
            return PreviousSentinel(pid: nil, launchedAt: fallbackDate)
        }

        let fd = open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else {
            return PreviousSentinel(pid: nil, launchedAt: fallbackDate)
        }
        defer { close(fd) }

        var confirmed = stat()
        guard fstat(fd, &confirmed) == 0,
              (confirmed.st_mode & S_IFMT) == S_IFREG
        else {
            return nil
        }
        let confirmedFallback = modificationDate(from: confirmed)
        guard confirmed.st_size >= 0,
              confirmed.st_size <= off_t(maximumSentinelBytes),
              let data = readEntirely(fd: fd, byteCount: Int(confirmed.st_size)),
              let payload = decodeSentinelPayload(from: data)
        else {
            return PreviousSentinel(pid: nil, launchedAt: confirmedFallback)
        }
        return PreviousSentinel(pid: payload.pid, launchedAt: payload.launchedAt)
    }

    private static func modificationDate(from info: stat) -> Date {
        Date(
            timeIntervalSince1970: Double(info.st_mtimespec.tv_sec)
                + Double(info.st_mtimespec.tv_nsec) / 1_000_000_000
        )
    }

    private static func clearSentinel(at url: URL) -> Bool {
        var info = stat()
        if lstat(url.path, &info) != 0 {
            if errno == ENOENT { return true }
            logIOFailure("clear", posixError())
            return false
        }
        // `unlink` removes a symlink itself and refuses a directory. It does not follow.
        if unlink(url.path) != 0 {
            logIOFailure("clear", posixError())
            return false
        }
        return true
    }

    private static func newestMatchingCrashReport(
        in directory: URL,
        priorSentinel: PreviousSentinel,
        excludedFilenames: Set<String>
    ) -> CrashFacts? {
        var directoryInfo = stat()
        guard lstat(directory.path, &directoryInfo) == 0,
              (directoryInfo.st_mode & S_IFMT) == S_IFDIR
        else { return nil }

        let names: [String]
        do {
            names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        } catch {
            return nil
        }

        var best: (rank: Rank, facts: CrashFacts)?
        for name in names {
            guard isCandidateName(name), !excludedFilenames.contains(name) else { continue }
            let url = directory.appendingPathComponent(name, isDirectory: false)
            guard let parsed = readMatch(at: url, basename: name, priorSentinel: priorSentinel) else { continue }
            if best == nil || best!.rank < parsed.rank {
                best = parsed
            }
        }
        return best?.facts
    }

    private struct Rank: Comparable {
        var birthSec: Int64
        var birthNsec: Int64
        var modifySec: Int64
        var modifyNsec: Int64
        var name: String

        static func < (lhs: Rank, rhs: Rank) -> Bool {
            if lhs.birthSec != rhs.birthSec { return lhs.birthSec < rhs.birthSec }
            if lhs.birthNsec != rhs.birthNsec { return lhs.birthNsec < rhs.birthNsec }
            if lhs.modifySec != rhs.modifySec { return lhs.modifySec < rhs.modifySec }
            if lhs.modifyNsec != rhs.modifyNsec { return lhs.modifyNsec < rhs.modifyNsec }
            return lhs.name < rhs.name
        }
    }

    private static func readMatch(
        at url: URL,
        basename: String,
        priorSentinel: PreviousSentinel
    ) -> (rank: Rank, facts: CrashFacts)? {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return nil }
        guard (info.st_mode & S_IFMT) == S_IFREG else { return nil }
        guard info.st_size >= 0, info.st_size <= off_t(maximumCrashReportBytes) else { return nil }

        let fd = open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        defer { close(fd) }

        var confirmed = stat()
        guard fstat(fd, &confirmed) == 0, (confirmed.st_mode & S_IFMT) == S_IFREG else { return nil }
        guard confirmed.st_size >= 0, confirmed.st_size <= off_t(maximumCrashReportBytes) else { return nil }

        let fileModifiedAt = modificationDate(from: confirmed)
        guard fileModifiedAt >= priorSentinel.launchedAt else { return nil }

        guard let data = readEntirely(fd: fd, byteCount: Int(confirmed.st_size)) else { return nil }
        guard let parsed = parseCrashReport(data, basename: basename) else { return nil }

        if let reportTimestamp = parsed.reportTimestamp, reportTimestamp < priorSentinel.launchedAt {
            return nil
        }
        if let expectedPID = priorSentinel.pid {
            if let reportPID = parsed.facts.pid {
                guard reportPID == expectedPID else { return nil }
            } else if parsed.hasInvalidPID {
                return nil
            }
        }

        let rank = Rank(
            birthSec: Int64(info.st_birthtimespec.tv_sec),
            birthNsec: Int64(info.st_birthtimespec.tv_nsec),
            modifySec: Int64(info.st_mtimespec.tv_sec),
            modifyNsec: Int64(info.st_mtimespec.tv_nsec),
            name: basename
        )
        return (rank, parsed.facts)
    }

    private static func readEntirely(fd: Int32, byteCount: Int) -> Data? {
        guard byteCount > 0 else { return Data() }
        var data = Data(count: byteCount)
        var offset = 0
        let complete = data.withUnsafeMutableBytes { raw -> Bool in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return false }
            while offset < byteCount {
                let readCount = Darwin.read(fd, base.advanced(by: offset), byteCount - offset)
                if readCount == 0 { return false }
                if readCount < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                offset += readCount
            }
            return true
        }
        return complete ? data : nil
    }

    private static func parseCrashReport(_ data: Data, basename: String) -> ParsedCrashReport? {
        guard let objects = decodeJSONObjects(data), isDevType(objects) else { return nil }
        guard let safeBasename = sanitizedFact(basename, allowingPunctuation: false) else { return nil }
        var merged: [String: Any] = [:]
        for object in objects {
            for (key, value) in object {
                merged[key] = value
            }
        }
        let bundleInfo = merged["bundleInfo"] as? [String: Any]
        let version = sanitizedFact(string(merged["app_version"]))
            ?? sanitizedFact(string(bundleInfo?["CFBundleShortVersionString"]))
        let exception = sanitizedFact(string((merged["exception"] as? [String: Any])?["type"]))
        let queue = sanitizedFact(faultingQueue(in: merged))
        let pidValue = int(merged["pid"]).flatMap { value in
            value > 0 && value <= Int(Int32.max) ? Int32(value) : nil
        }
        let hasInvalidPID = merged["pid"] != nil && pidValue == nil
        let reportTimestamp = parseIPSDate(string(merged["captureTime"]))
            ?? parseIPSDate(string(merged["timestamp"]))
        let facts = CrashFacts(
            basename: safeBasename,
            pid: pidValue,
            appVersion: version,
            exceptionType: exception,
            faultingQueue: queue
        )
        return ParsedCrashReport(
            facts: facts,
            hasInvalidPID: hasInvalidPID,
            reportTimestamp: reportTimestamp
        )
    }

    private static func makeISO8601Formatter(fractionalSeconds: Bool) -> ISO8601DateFormatter {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = fractionalSeconds
            ? [.withInternetDateTime, .withFractionalSeconds]
            : [.withInternetDateTime]
        return formatter
    }

    private static func parseISO8601Date(_ raw: String) -> Date? {
        makeISO8601Formatter(fractionalSeconds: true).date(from: raw)
            ?? makeISO8601Formatter(fractionalSeconds: false).date(from: raw)
    }

    private static func parseIPSDate(_ raw: String?) -> Date? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count <= 64 else { return nil }
        if let iso = parseISO8601Date(trimmed) {
            return iso
        }
        let formats = [
            "yyyy-MM-dd HH:mm:ss.SSSS Z",
            "yyyy-MM-dd HH:mm:ss.SS Z",
            "yyyy-MM-dd HH:mm:ss Z"
        ]
        for format in formats {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = format
            if let date = formatter.date(from: trimmed) {
                return date
            }
        }
        return nil
    }

    private static func isDevType(_ objects: [[String: Any]]) -> Bool {
        for object in objects {
            if string(object["procName"]) == "DevType" { return true }
            if string(object["app_name"]) == "DevType" { return true }
            if string(object["bundleID"]) == "com.devtype.app" { return true }
            if let info = object["bundleInfo"] as? [String: Any],
               string(info["CFBundleIdentifier"]) == "com.devtype.app" {
                return true
            }
        }
        return false
    }

    private static func faultingQueue(in report: [String: Any]) -> String? {
        let threads = report["threads"] as? [[String: Any]] ?? []
        if let index = int(report["faultingThread"]), threads.indices.contains(index) {
            if let queue = string(threads[index]["queue"]) { return queue }
        }
        if let triggered = threads.first(where: { $0["triggered"] as? Bool == true }),
           let queue = string(triggered["queue"]) {
            return queue
        }
        let legacy = report["legacyInfo"] as? [String: Any]
        let triggered = legacy?["threadTriggered"] as? [String: Any]
        return string(triggered?["queue"])
    }

    static func decodeJSONObjects(_ data: Data) -> [[String: Any]]? {
        guard let slices = topLevelJSONObjects(in: data) else { return nil }
        var objects: [[String: Any]] = []
        objects.reserveCapacity(slices.count)
        for slice in slices {
            do {
                guard let object = try JSONSerialization.jsonObject(with: slice) as? [String: Any] else {
                    return nil
                }
                objects.append(object)
            } catch {
                return nil
            }
        }
        return objects
    }

    /// Splits a one- or two-object `.ips` document. macOS writes a one-line header object
    /// followed by a pretty-printed body. Brace counting stays in strings so a `}` inside a
    /// value cannot truncate the object. At most two objects are returned.
    private static func topLevelJSONObjects(in data: Data) -> [Data]? {
        let bytes = [UInt8](data)
        var index = 0
        var objects: [Data] = []
        while index < bytes.count && objects.count < 2 {
            while index < bytes.count && isJSONWhitespace(bytes[index]) {
                index += 1
            }
            if index >= bytes.count { break }
            guard bytes[index] == UInt8(ascii: "{") else { return nil }
            let start = index
            var depth = 0
            var inString = false
            var escaped = false
            var closed = false
            while index < bytes.count {
                let byte = bytes[index]
                index += 1
                if inString {
                    if escaped {
                        escaped = false
                    } else if byte == UInt8(ascii: "\\") {
                        escaped = true
                    } else if byte == UInt8(ascii: "\"") {
                        inString = false
                    }
                    continue
                }
                if byte == UInt8(ascii: "\"") {
                    inString = true
                } else if byte == UInt8(ascii: "{") {
                    depth += 1
                } else if byte == UInt8(ascii: "}") {
                    depth -= 1
                    if depth == 0 {
                        objects.append(Data(bytes[start..<index]))
                        closed = true
                        break
                    }
                }
            }
            if !closed || inString || depth != 0 { return nil }
        }
        return objects.isEmpty ? nil : objects
    }

    private static func isJSONWhitespace(_ byte: UInt8) -> Bool {
        byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D
    }

    /// Reads and validates a specific `.ips` file using the exact same symlink, size, and
    /// DevType ownership checks enforced during launch detection.
    static func readValidatedCrashReportData(
        named basename: String,
        in directory: URL = defaultDiagnosticReportsDirectory
    ) -> Data? {
        guard isCandidateName(basename) else { return nil }
        var directoryInfo = stat()
        guard lstat(directory.path, &directoryInfo) == 0,
              (directoryInfo.st_mode & S_IFMT) == S_IFDIR
        else { return nil }

        let url = directory.appendingPathComponent(basename, isDirectory: false)
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return nil }
        guard (info.st_mode & S_IFMT) == S_IFREG else { return nil }
        guard info.st_size >= 0, info.st_size <= off_t(maximumCrashReportBytes) else { return nil }

        let fd = open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        defer { close(fd) }

        var confirmed = stat()
        guard fstat(fd, &confirmed) == 0, (confirmed.st_mode & S_IFMT) == S_IFREG else { return nil }
        guard confirmed.st_size >= 0, confirmed.st_size <= off_t(maximumCrashReportBytes) else { return nil }
        guard let data = readEntirely(fd: fd, byteCount: Int(confirmed.st_size)) else { return nil }
        guard parseCrashReport(data, basename: basename) != nil else { return nil }
        return data
    }

    static func isCandidateName(_ name: String) -> Bool {
        guard name.hasPrefix("DevType-"), name.hasSuffix(".ips") else { return false }
        let middle = name.dropFirst("DevType-".count).dropLast(".ips".count)
        guard !middle.isEmpty else { return false }
        return middle.unicodeScalars.allSatisfy(isFilenameScalar)
    }

    private static func isFilenameScalar(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar {
        case "0"..."9", "A"..."Z", "a"..."z", ".", "_", "-":
            return true
        default:
            return false
        }
    }

    /// Report facts are a closed token alphabet. A slash, tilde, `..`, or other path
    /// character drops the whole field instead of being copied or truncated.
    static func sanitizedFact(_ raw: String?, allowingPunctuation: Bool = true) -> String? {
        guard let raw else { return nil }
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, value.utf8.count <= 128, !value.contains("..") else { return nil }
        for scalar in value.unicodeScalars {
            if scalar.value < 0x20 || scalar.value == 0x7F { return nil }
            switch scalar {
            case "0"..."9", "A"..."Z", "a"..."z", ".", "_", "-":
                continue
            case " ", "(", ")", "+":
                if allowingPunctuation { continue }
                return nil
            default:
                return nil
            }
        }
        return value
    }

    private static func string(_ value: Any?) -> String? {
        value as? String
    }

    /// JSON `true`/`false` are `CFBoolean`. JSON `0` and `1` are integer `NSNumber`s
    /// that also satisfy `is Bool`, so that check would skip faulting-thread indexes 0 and 1.
    private static func int(_ value: Any?) -> Int? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else {
            return nil
        }
        return number.intValue
    }

    private static func logUnclean(_ facts: CrashFacts?) {
        guard let facts else {
            DevTypeLog.app.error("[Diagnostics] previous exit unclean (no matching crash report)")
            return
        }
        let version = facts.appVersion ?? "unknown"
        let exception = facts.exceptionType ?? "unknown"
        let queue = facts.faultingQueue ?? "unknown"
        DevTypeLog.app.error(
            "[Diagnostics] previous exit unclean version=\(version, privacy: .public) exception=\(exception, privacy: .public) queue=\(queue, privacy: .public) ips=\(facts.basename, privacy: .public)"
        )
    }

    private static func logIOFailure(_ action: String, _ error: Error) {
        DevTypeLog.app.error(
            "[Diagnostics] unclean-exit sentinel \(action, privacy: .public) failed \(DevTypeLog.errorMetadata(error), privacy: .public)"
        )
    }

    private static func posixError() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}
