import Foundation

/// Access policy for a mounted secondary folder, package, or JSON library.
public enum MountedLibraryAccessMode: String, Codable, Equatable, Hashable, CaseIterable, Sendable {
    /// Subscribed mode: snippets expand and appear in Quick Search, but local edits are blocked.
    case readOnly
    /// Shared mode: edits to groups in this mount write back to the mounted folder.
    case readWrite

    public var isReadOnly: Bool { self == .readOnly }
}

/// Device-local configuration record for one mounted secondary library.
///
/// Persisted only on this Mac (never written into `SnippetGroup` JSON or synced sidecars).
public struct MountedLibraryRecord: Codable, Identifiable, Equatable, Hashable, Sendable {
    public let id: UUID
    /// Persisted filesystem path resolved via `LibraryLocation.resolve(from:)`.
    public var path: String
    /// User-visible label shown in the sidebar and Library Settings.
    public var displayName: String
    /// Read-only subscribed vs read-write shared access.
    public var accessMode: MountedLibraryAccessMode
    /// Whether this mount is currently active for expansion, search, and display.
    public var isEnabled: Bool

    public init(
        id: UUID = UUID(),
        path: String,
        displayName: String? = nil,
        accessMode: MountedLibraryAccessMode = .readOnly,
        isEnabled: Bool = true
    ) {
        self.id = id
        self.path = path
        let fallbackName = URL(fileURLWithPath: path)
            .deletingPathExtension()
            .lastPathComponent
        let trimmed = displayName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        self.displayName = trimmed.isEmpty
            ? (fallbackName.isEmpty ? path : fallbackName)
            : trimmed
        self.accessMode = accessMode
        self.isEnabled = isEnabled
    }

    public init(
        id: UUID = UUID(),
        url: URL,
        displayName: String? = nil,
        accessMode: MountedLibraryAccessMode = .readOnly,
        isEnabled: Bool = true
    ) {
        self.init(
            id: id,
            path: url.standardizedFileURL.path,
            displayName: displayName,
            accessMode: accessMode,
            isEnabled: isEnabled
        )
    }

    public var url: URL {
        URL(fileURLWithPath: path)
    }

    /// Resolves the persisted path into a typed `LibraryLocation` (`.package`, `.directory`, or `.monolithicFile`).
    public var resolvedLocation: LibraryLocation {
        LibraryLocation.resolve(from: url)
    }

    public var standardizedPath: String {
        url.standardizedFileURL.path
    }
}

/// Device-local registry of mounted secondary shared and subscribed folders.
///
/// Stored in `SupportDirectory.devType` (`mounted-libraries.json`) so machine-local paths
/// never leak into synced snippet files or personal library sidecars.
public final class MountedLibraryRegistry {
    public static let defaultFileName = "mounted-libraries.json"

    public static let shared = MountedLibraryRegistry()

    private struct Envelope: Codable, Equatable {
        static let currentVersion = 1
        var version: Int = currentVersion
        var mounts: [MountedLibraryRecord]
    }

    private let lock = NSLock()
    public let fileURL: URL
    private var cachedRecords: [MountedLibraryRecord]

    public init(fileURL: URL = SupportDirectory.file(MountedLibraryRegistry.defaultFileName)) {
        self.fileURL = fileURL
        self.cachedRecords = Self.loadRecords(from: fileURL)
    }

    /// Returns all registered mounts in deterministic display order.
    public func records() -> [MountedLibraryRecord] {
        lock.lock()
        defer { lock.unlock() }
        return cachedRecords
    }

    /// Looks up a registered mount by its stable identifier.
    public func record(id: UUID) -> MountedLibraryRecord? {
        lock.lock()
        defer { lock.unlock() }
        return cachedRecords.first { $0.id == id }
    }

    /// Looks up a registered mount matching a normalized filesystem path.
    public func record(forURL url: URL) -> MountedLibraryRecord? {
        let normalized = url.standardizedFileURL.path
        lock.lock()
        defer { lock.unlock() }
        return cachedRecords.first { $0.standardizedPath == normalized }
    }

    /// Adds a new mount record if its normalized path is not already registered.
    /// Returns the stored record (or the existing record if already registered).
    @discardableResult
    public func add(_ record: MountedLibraryRecord) throws -> (record: MountedLibraryRecord, inserted: Bool) {
        lock.lock()
        defer { lock.unlock() }
        if let existing = cachedRecords.first(where: { $0.standardizedPath == record.standardizedPath }) {
            return (existing, false)
        }
        var updated = cachedRecords
        updated.append(record)
        try persistUnlocked(updated)
        cachedRecords = updated
        return (record, true)
    }

    /// Updates an existing mount record (access mode, display name, enabled state, or path).
    @discardableResult
    public func update(_ record: MountedLibraryRecord) throws -> Bool {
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

    /// Removes a mount record by ID. Returns the removed record when found.
    @discardableResult
    public func remove(id: UUID) throws -> MountedLibraryRecord? {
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

    private func persistUnlocked(_ records: [MountedLibraryRecord]) throws {
        let fm = FileManager.default
        let directory = fileURL.deletingLastPathComponent()
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(Envelope(mounts: records))
        try data.write(to: fileURL, options: .atomic)
    }

    private static func loadRecords(from fileURL: URL) -> [MountedLibraryRecord] {
        guard FileManager.default.fileExists(atPath: fileURL.path),
              let data = try? Data(contentsOf: fileURL),
              !data.isEmpty else {
            return []
        }
        let decoder = JSONDecoder()
        if let envelope = try? decoder.decode(Envelope.self, from: data) {
            return envelope.mounts
        }
        if let bare = try? decoder.decode([MountedLibraryRecord].self, from: data) {
            return bare
        }
        return []
    }
}
