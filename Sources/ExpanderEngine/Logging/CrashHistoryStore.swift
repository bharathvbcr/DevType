import Darwin
import Foundation

/// Sanitized local record of a single detected unclean exit.
///
/// Stores only bounded, path-free metadata and diagnostic summary lines — never raw snippet text,
/// clipboard contents, secrets, or filesystem paths.
public struct CrashIncidentRecord: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public let detectedAt: Date
    public let appVersion: String?
    public let macOSVersion: String
    public let ipsFilename: String?
    public let exceptionType: String?
    public let faultingQueue: String?
    public let summaryLines: [String]
    public var dismissedAt: Date?

    public init(
        id: UUID = UUID(),
        detectedAt: Date = Date(),
        appVersion: String? = nil,
        macOSVersion: String = ProcessInfo.processInfo.operatingSystemVersionString,
        ipsFilename: String? = nil,
        exceptionType: String? = nil,
        faultingQueue: String? = nil,
        summaryLines: [String] = ["unclean: yes"],
        dismissedAt: Date? = nil
    ) {
        self.id = id
        self.detectedAt = detectedAt
        self.appVersion = UncleanExitSentinel.sanitizedFact(appVersion)
        self.macOSVersion = CrashHistoryStore.sanitizedOSVersion(macOSVersion)
        if let ipsFilename,
           UncleanExitSentinel.isCandidateName(ipsFilename),
           let safeName = UncleanExitSentinel.sanitizedFact(ipsFilename, allowingPunctuation: false) {
            self.ipsFilename = safeName
        } else {
            self.ipsFilename = nil
        }
        self.exceptionType = UncleanExitSentinel.sanitizedFact(exceptionType)
        self.faultingQueue = UncleanExitSentinel.sanitizedFact(faultingQueue)
        self.summaryLines = CrashHistoryStore.sanitizedSummaryLines(summaryLines)
        self.dismissedAt = dismissedAt
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let id = try container.decode(UUID.self, forKey: .id)
        let detectedAt = try container.decode(Date.self, forKey: .detectedAt)
        let appVersion = try container.decodeIfPresent(String.self, forKey: .appVersion)
        let macOSVersion = try container.decodeIfPresent(String.self, forKey: .macOSVersion) ?? "unknown"
        let ipsFilename = try container.decodeIfPresent(String.self, forKey: .ipsFilename)
        let exceptionType = try container.decodeIfPresent(String.self, forKey: .exceptionType)
        let faultingQueue = try container.decodeIfPresent(String.self, forKey: .faultingQueue)
        let summaryLines = try container.decodeIfPresent([String].self, forKey: .summaryLines) ?? ["unclean: yes"]
        let dismissedAt = try container.decodeIfPresent(Date.self, forKey: .dismissedAt)

        self.init(
            id: id,
            detectedAt: detectedAt,
            appVersion: appVersion,
            macOSVersion: macOSVersion,
            ipsFilename: ipsFilename,
            exceptionType: exceptionType,
            faultingQueue: faultingQueue,
            summaryLines: summaryLines,
            dismissedAt: dismissedAt
        )
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case detectedAt
        case appVersion
        case macOSVersion
        case ipsFilename
        case exceptionType
        case faultingQueue
        case summaryLines
        case dismissedAt
    }
}

/// Persists bounded, sanitized local crash incident records under `SupportDirectory`.
///
/// Enforces count and age retention limits, refuses symlinks and oversized files, and writes
/// atomically with owner-only (`0o600`) POSIX permissions. Storage errors are logged with
/// metadata only and never throw or block app launch.
public final class CrashHistoryStore {
    public static let shared = CrashHistoryStore()

    public static let fileName = "crash-history.json"
    public static let maxRecords = 25
    public static let maxRecordAge: TimeInterval = 30 * 24 * 60 * 60
    static let maxFileBytes = 256 * 1_024
    static let maxSummaryLineCount = 16
    static let maxSummaryLineBytes = 192

    private struct StorageEnvelope: Codable {
        let schemaVersion: Int
        let records: [CrashIncidentRecord]
    }

    private let fileURL: URL
    private let maxRecords: Int
    private let maxAge: TimeInterval
    private let now: () -> Date
    private let lock = NSLock()

    public init(
        fileURL: URL = SupportDirectory.file(fileName),
        maxRecords: Int = CrashHistoryStore.maxRecords,
        maxAge: TimeInterval = CrashHistoryStore.maxRecordAge,
        now: @escaping () -> Date = Date.init
    ) {
        self.fileURL = fileURL
        self.maxRecords = max(1, maxRecords)
        self.maxAge = max(0, maxAge)
        self.now = now
    }

    /// Returns retained crash incidents sorted newest-first after applying age and count limits.
    public func records() -> [CrashIncidentRecord] {
        lock.lock()
        defer { lock.unlock() }
        let loaded = readRecordsLocked()
        return pruned(loaded, at: now())
    }

    /// Looks up a single retained crash incident by identifier.
    public func record(id: UUID) -> CrashIncidentRecord? {
        records().first { $0.id == id }
    }

    /// Persists a new sanitized crash incident, pruning expired and excess entries.
    /// Returns `false` if the store cannot be written; never throws.
    @discardableResult
    public func record(_ incident: CrashIncidentRecord) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        var existing = readRecordsLocked()
        existing.removeAll { $0.id == incident.id }
        existing.append(incident)
        let retained = pruned(existing, at: now())
        return writeRecordsLocked(retained)
    }

    /// Marks an incident as prompted/dismissed so the Crash Reporter never re-prompts for it.
    @discardableResult
    public func markPrompted(id: UUID, at date: Date? = nil) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        var existing = readRecordsLocked()
        guard let index = existing.firstIndex(where: { $0.id == id }) else {
            return false
        }
        if existing[index].dismissedAt == nil {
            existing[index].dismissedAt = date ?? now()
        }
        let retained = pruned(existing, at: now())
        return writeRecordsLocked(retained)
    }

    /// Prunes expired and excess records on disk when the store file exists.
    @discardableResult
    public func prune() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        var info = stat()
        guard lstat(fileURL.path, &info) == 0 else {
            return errno == ENOENT
        }
        guard (info.st_mode & S_IFMT) == S_IFREG else {
            return false
        }
        let existing = readRecordsLocked()
        let retained = pruned(existing, at: now())
        return writeRecordsLocked(retained)
    }

    // MARK: - Sanitization

    static func sanitizedOSVersion(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count <= 128, !trimmed.contains("..") else {
            return "unknown"
        }
        for scalar in trimmed.unicodeScalars {
            if scalar.value < 0x20 || scalar.value == 0x7F {
                return "unknown"
            }
            switch scalar {
            case "0"..."9", "A"..."Z", "a"..."z", " ", ".", "_", "-", "(", ")", ":":
                continue
            default:
                return "unknown"
            }
        }
        return trimmed
    }

    static func sanitizedSummaryLines(_ rawLines: [String]) -> [String] {
        var result: [String] = []
        result.reserveCapacity(min(rawLines.count, maxSummaryLineCount))
        for raw in rawLines {
            guard result.count < maxSummaryLineCount else { break }
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty,
                  trimmed.utf8.count <= maxSummaryLineBytes,
                  !trimmed.contains(".."),
                  !trimmed.contains("/") else {
                continue
            }
            let valid = trimmed.unicodeScalars.allSatisfy { scalar in
                if scalar.value < 0x20 || scalar.value == 0x7F { return false }
                switch scalar {
                case "0"..."9", "A"..."Z", "a"..."z", " ", ".", "_", "-", ":", "(", ")", "+":
                    return true
                default:
                    return false
                }
            }
            if valid {
                result.append(trimmed)
            }
        }
        return result.isEmpty ? ["unclean: yes"] : result
    }

    // MARK: - Retention & IO

    private func pruned(_ records: [CrashIncidentRecord], at referenceDate: Date) -> [CrashIncidentRecord] {
        let cutoff = referenceDate.addingTimeInterval(-maxAge)
        var seen = Set<UUID>()
        var filtered: [CrashIncidentRecord] = []
        filtered.reserveCapacity(min(records.count, maxRecords))
        for record in records where record.detectedAt >= cutoff {
            if seen.insert(record.id).inserted {
                filtered.append(record)
            }
        }
        filtered.sort { lhs, rhs in
            if lhs.detectedAt != rhs.detectedAt {
                return lhs.detectedAt > rhs.detectedAt
            }
            return lhs.id.uuidString > rhs.id.uuidString
        }
        if filtered.count > maxRecords {
            return Array(filtered.prefix(maxRecords))
        }
        return filtered
    }

    private func readRecordsLocked() -> [CrashIncidentRecord] {
        var info = stat()
        if lstat(fileURL.path, &info) != 0 {
            if errno != ENOENT {
                logIOFailure("stat", POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO))
            }
            return []
        }
        guard (info.st_mode & S_IFMT) == S_IFREG else {
            logIOFailure("read-nonregular", POSIXError(.ELOOP))
            return []
        }
        guard info.st_size >= 0, info.st_size <= off_t(Self.maxFileBytes) else {
            logIOFailure("read-oversized", POSIXError(.EFBIG))
            return []
        }

        let fd = open(fileURL.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else {
            logIOFailure("open", POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO))
            return []
        }
        defer { close(fd) }

        var confirmed = stat()
        guard fstat(fd, &confirmed) == 0, (confirmed.st_mode & S_IFMT) == S_IFREG else {
            logIOFailure("fstat", POSIXError(.ELOOP))
            return []
        }
        guard confirmed.st_size >= 0, confirmed.st_size <= off_t(Self.maxFileBytes) else {
            logIOFailure("fstat-oversized", POSIXError(.EFBIG))
            return []
        }
        guard let data = readEntirely(fd: fd, byteCount: Int(confirmed.st_size)) else {
            logIOFailure("read", POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO))
            return []
        }
        guard !data.isEmpty else { return [] }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        do {
            let envelope = try decoder.decode(StorageEnvelope.self, from: data)
            return envelope.records
        } catch {
            logIOFailure("decode", error)
            return []
        }
    }

    private func writeRecordsLocked(_ records: [CrashIncidentRecord]) -> Bool {
        let parent = fileURL.deletingLastPathComponent()
        var isDirectory: ObjCBool = false
        let parentExists = FileManager.default.fileExists(atPath: parent.path, isDirectory: &isDirectory)
        if parentExists && !isDirectory.boolValue {
            logIOFailure("write-parent", POSIXError(.ENOTDIR))
            return false
        }

        var existingInfo = stat()
        if lstat(fileURL.path, &existingInfo) == 0,
           (existingInfo.st_mode & S_IFMT) != S_IFREG {
            logIOFailure("write-nonregular", POSIXError(.ELOOP))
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
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let payload = try encoder.encode(StorageEnvelope(schemaVersion: 1, records: records))
            try FilePermissions.atomicWrite(payload, to: fileURL)
            return true
        } catch {
            logIOFailure("write", error)
            return false
        }
    }

    private func readEntirely(fd: Int32, byteCount: Int) -> Data? {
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

    private func logIOFailure(_ action: String, _ error: Error) {
        DevTypeLog.app.error(
            "[Diagnostics] crash history store \(action, privacy: .public) failed \(DevTypeLog.errorMetadata(error), privacy: .public)"
        )
    }
}
