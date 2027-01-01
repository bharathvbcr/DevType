import Foundation

/// Detected snippet pack format for a remote HTTPS subscription.
public enum RemoteSubscriptionSourceKind: String, Codable, Equatable, Hashable, CaseIterable, Sendable {
    case devTypeJSON = "DevType JSON"
    case espanso = "Espanso"
    case csv = "CSV"
    case devTypeArchive = "DevType Archive"

    public var displayLabel: String {
        rawValue
    }
}

/// Periodic background refresh cadence for a remote HTTPS subscription.
public enum RemoteSubscriptionRefreshInterval: String, Codable, Equatable, Hashable, CaseIterable, Sendable {
    case manual
    case hourly
    case sixHours
    case daily
    case weekly

    /// Refresh period in seconds, or `nil` for manual-only subscriptions.
    public var timeInterval: TimeInterval? {
        switch self {
        case .manual:
            return nil
        case .hourly:
            return 3_600
        case .sixHours:
            return 21_600
        case .daily:
            return 86_400
        case .weekly:
            return 604_800
        }
    }

    public var localizationKey: String {
        switch self {
        case .manual:
            return "prefs.subscriptions.interval.manual"
        case .hourly:
            return "prefs.subscriptions.interval.hourly"
        case .sixHours:
            return "prefs.subscriptions.interval.sixHours"
        case .daily:
            return "prefs.subscriptions.interval.daily"
        case .weekly:
            return "prefs.subscriptions.interval.weekly"
        }
    }
}

/// Sync state persisted alongside each remote subscription record.
public enum RemoteSubscriptionSyncStatus: Equatable, Hashable, Sendable {
    case pending
    case synced
    case notModified
    case failed(String)

    public var isHealthy: Bool {
        switch self {
        case .synced, .notModified:
            return true
        case .pending, .failed:
            return false
        }
    }

    public var errorMessage: String? {
        if case .failed(let message) = self {
            return message
        }
        return nil
    }
}

extension RemoteSubscriptionSyncStatus: Codable {
    private enum CodingKeys: String, CodingKey {
        case kind
        case message
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try container.decode(String.self, forKey: .kind)
        switch kind {
        case "pending":
            self = .pending
        case "synced":
            self = .synced
        case "notModified":
            self = .notModified
        case "failed":
            let message = try container.decodeIfPresent(String.self, forKey: .message) ?? ""
            self = .failed(message)
        default:
            self = .pending
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .pending:
            try container.encode("pending", forKey: .kind)
        case .synced:
            try container.encode("synced", forKey: .kind)
        case .notModified:
            try container.encode("notModified", forKey: .kind)
        case .failed(let message):
            try container.encode("failed", forKey: .kind)
            try container.encode(message, forKey: .message)
        }
    }
}

/// Validation, transport, and normalization errors for remote HTTPS subscriptions.
public enum RemoteSubscriptionError: LocalizedError, Equatable, Sendable {
    case invalidURL
    case nonHTTPSURL
    case credentialedURL
    case oversizedURL
    case unsafeRedirect
    case downloadTooLarge(maxBytes: Int)
    case httpError(statusCode: Int)
    case networkFailure(String)
    case unsupportedFormat
    case malformedPayload(String)
    case emptyPack
    case resourceLimitExceeded(SnippetImporter.ResourceLimit)
    case unsafeArchiveEntry
    case subscriptionNotFound

    public var errorDescription: String? {
        let loc = LocalizationManager.shared
        switch self {
        case .invalidURL:
            return loc.s("subscription.error.invalidURL")
        case .nonHTTPSURL:
            return loc.s("subscription.error.nonHTTPS")
        case .credentialedURL:
            return loc.s("subscription.error.credentialedURL")
        case .oversizedURL:
            return loc.s("subscription.error.oversizedURL")
        case .unsafeRedirect:
            return loc.s("subscription.error.unsafeRedirect")
        case .downloadTooLarge(let maxBytes):
            let megabytes = max(1, maxBytes / (1_024 * 1_024))
            return loc.s("subscription.error.downloadTooLarge", megabytes)
        case .httpError(let statusCode):
            return loc.s("subscription.error.httpError", statusCode)
        case .networkFailure(let detail):
            return loc.s("subscription.error.networkFailure", detail)
        case .unsupportedFormat:
            return loc.s("subscription.error.unsupportedFormat")
        case .malformedPayload(let detail):
            return loc.s("subscription.error.malformedPayload", detail)
        case .emptyPack:
            return loc.s("subscription.error.emptyPack")
        case .resourceLimitExceeded:
            return loc.s("subscription.error.resourceLimitExceeded")
        case .unsafeArchiveEntry:
            return loc.s("subscription.error.unsafeArchiveEntry")
        case .subscriptionNotFound:
            return loc.s("subscription.error.notFound")
        }
    }
}

/// Validates and normalizes remote subscription URLs.
///
/// Only `https://` URLs with a non-empty host and no embedded credentials are accepted.
/// Local file paths, plaintext HTTP, and user/password URLs are rejected.
public enum RemoteSubscriptionURLValidator {
    public static let maxURLCharacters = 2_048

    public static func validate(_ raw: String) -> Result<URL, RemoteSubscriptionError> {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return .failure(.invalidURL)
        }
        guard trimmed.count <= maxURLCharacters else {
            return .failure(.oversizedURL)
        }
        if trimmed.hasPrefix("/") || trimmed.hasPrefix("~") {
            return .failure(.nonHTTPSURL)
        }
        guard let components = URLComponents(string: trimmed) else {
            return .failure(.invalidURL)
        }
        guard let scheme = components.scheme?.lowercased(), !scheme.isEmpty else {
            return .failure(.nonHTTPSURL)
        }
        guard scheme == "https" else {
            return .failure(.nonHTTPSURL)
        }
        if components.user != nil || components.password != nil {
            return .failure(.credentialedURL)
        }
        guard let host = components.host, !host.isEmpty else {
            return .failure(.invalidURL)
        }
        var normalized = components
        normalized.scheme = "https"
        normalized.host = host.lowercased()
        guard let url = normalized.url else {
            return .failure(.invalidURL)
        }
        return .success(url)
    }

    public static func defaultDisplayName(for url: URL) -> String {
        let candidate = url.deletingPathExtension().lastPathComponent
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !candidate.isEmpty, candidate != "/" {
            return candidate
        }
        return url.host ?? url.absoluteString
    }
}

/// Device-local configuration and sync metadata record for one remote HTTPS subscription.
///
/// Persisted in `SupportDirectory.devType/remote-subscriptions.json`, completely separate
/// from `mounted-libraries.json`.
public struct RemoteSubscriptionRecord: Codable, Identifiable, Equatable, Hashable, Sendable {
    public let id: UUID
    public var urlString: String
    public var displayName: String
    public var sourceKind: RemoteSubscriptionSourceKind?
    public var etag: String?
    public var lastModified: String?
    public var refreshInterval: RemoteSubscriptionRefreshInterval
    public var isEnabled: Bool
    public var syncStatus: RemoteSubscriptionSyncStatus
    public var lastAttemptAt: Date?
    public var lastSyncedAt: Date?
    public var lastError: String?

    public init(
        id: UUID = UUID(),
        urlString: String,
        displayName: String? = nil,
        sourceKind: RemoteSubscriptionSourceKind? = nil,
        etag: String? = nil,
        lastModified: String? = nil,
        refreshInterval: RemoteSubscriptionRefreshInterval = .daily,
        isEnabled: Bool = true,
        syncStatus: RemoteSubscriptionSyncStatus = .pending,
        lastAttemptAt: Date? = nil,
        lastSyncedAt: Date? = nil,
        lastError: String? = nil
    ) {
        self.id = id
        self.urlString = urlString
        let trimmed = displayName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !trimmed.isEmpty {
            self.displayName = trimmed
        } else if let parsed = URL(string: urlString) {
            self.displayName = RemoteSubscriptionURLValidator.defaultDisplayName(for: parsed)
        } else {
            self.displayName = urlString
        }
        self.sourceKind = sourceKind
        self.etag = etag
        self.lastModified = lastModified
        self.refreshInterval = refreshInterval
        self.isEnabled = isEnabled
        self.syncStatus = syncStatus
        self.lastAttemptAt = lastAttemptAt
        self.lastSyncedAt = lastSyncedAt
        self.lastError = lastError
    }

    public var url: URL? {
        URL(string: urlString)
    }

    public var normalizedURLKey: String {
        switch RemoteSubscriptionURLValidator.validate(urlString) {
        case .success(let validated):
            return validated.absoluteString
        case .failure:
            return urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }
}

/// Device-local registry of remote HTTPS snippet subscriptions.
///
/// Stored in `SupportDirectory.devType` (`remote-subscriptions.json`) so remote subscription
/// configuration and HTTP validators remain strictly isolated from local mounts and synced libraries.
public final class RemoteSubscriptionRegistry {
    public static let defaultFileName = "remote-subscriptions.json"

    public static let shared = RemoteSubscriptionRegistry()

    private struct Envelope: Codable, Equatable {
        static let currentVersion = 1
        var version: Int = currentVersion
        var subscriptions: [RemoteSubscriptionRecord]
    }

    private let lock = NSLock()
    public let fileURL: URL
    private var cachedRecords: [RemoteSubscriptionRecord]

    public init(fileURL: URL = SupportDirectory.file(RemoteSubscriptionRegistry.defaultFileName)) {
        self.fileURL = fileURL
        self.cachedRecords = Self.loadRecords(from: fileURL)
    }

    /// Returns all registered remote subscriptions in deterministic display order.
    public func records() -> [RemoteSubscriptionRecord] {
        lock.lock()
        defer { lock.unlock() }
        return cachedRecords
    }

    /// Looks up a registered subscription by its stable identifier.
    public func record(id: UUID) -> RemoteSubscriptionRecord? {
        lock.lock()
        defer { lock.unlock() }
        return cachedRecords.first { $0.id == id }
    }

    /// Looks up a registered subscription matching a normalized HTTPS URL.
    public func record(forURL url: URL) -> RemoteSubscriptionRecord? {
        let key = url.absoluteString
        lock.lock()
        defer { lock.unlock() }
        return cachedRecords.first { $0.normalizedURLKey == key }
    }

    /// Adds a new subscription record if its normalized URL is not already registered.
    /// Returns the stored record (or the existing record if already registered).
    @discardableResult
    public func add(_ record: RemoteSubscriptionRecord) throws -> (record: RemoteSubscriptionRecord, inserted: Bool) {
        lock.lock()
        defer { lock.unlock() }
        if let existing = cachedRecords.first(where: { $0.normalizedURLKey == record.normalizedURLKey }) {
            return (existing, false)
        }
        var updated = cachedRecords
        updated.append(record)
        try persistUnlocked(updated)
        cachedRecords = updated
        return (record, true)
    }

    /// Updates an existing subscription record.
    @discardableResult
    public func update(_ record: RemoteSubscriptionRecord) throws -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let index = cachedRecords.firstIndex(where: { $0.id == record.id }) else {
            return false
        }
        var updated = cachedRecords
        updated[index] = record
        try persistUnlocked(updated)
        cachedRecords = updated
        return true
    }

    /// Removes a subscription record by ID. Returns the removed record when found.
    @discardableResult
    public func remove(id: UUID) throws -> RemoteSubscriptionRecord? {
        lock.lock()
        defer { lock.unlock() }
        guard let index = cachedRecords.firstIndex(where: { $0.id == id }) else {
            return nil
        }
        var updated = cachedRecords
        let removed = updated.remove(at: index)
        try persistUnlocked(updated)
        cachedRecords = updated
        return removed
    }

    /// Reloads the registry from disk (useful for tests or external resets).
    public func reload() {
        let loaded = Self.loadRecords(from: fileURL)
        lock.lock()
        cachedRecords = loaded
        lock.unlock()
    }

    private func persistUnlocked(_ records: [RemoteSubscriptionRecord]) throws {
        let fm = FileManager.default
        let directory = fileURL.deletingLastPathComponent()
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(Envelope(subscriptions: records))
        try data.write(to: fileURL, options: .atomic)
    }

    private static func loadRecords(from fileURL: URL) -> [RemoteSubscriptionRecord] {
        guard FileManager.default.fileExists(atPath: fileURL.path),
              let data = try? Data(contentsOf: fileURL),
              !data.isEmpty else {
            return []
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let envelope = try? decoder.decode(Envelope.self, from: data) {
            return envelope.subscriptions
        }
        if let bare = try? decoder.decode([RemoteSubscriptionRecord].self, from: data) {
            return bare
        }
        return []
    }
}
