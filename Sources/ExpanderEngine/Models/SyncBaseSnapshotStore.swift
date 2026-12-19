import CryptoKit
import Foundation

/// Device-local store of the last cleanly synced `SnippetDocument` per library path.
///
/// Snapshots live strictly under Application Support (`<support>/SyncBaseSnapshots`, next to
/// `LibraryBackupStore`) and are never written inside synced library folders. Each snapshot is
/// keyed by the SHA-256 hash of the library's canonical path so relocating or switching libraries
/// never reuses another library's common ancestor.
///
/// Snapshots store only encoded `SnippetDocument` bytes — secret metadata only, never secret
/// values (those live exclusively in `SecretStore`).
public final class SyncBaseSnapshotStore {
    public let directory: URL
    private let lock = NSLock()
    private let fileManager = FileManager.default

    private static let prefix = "base-"
    private static let suffix = ".json"

    public init(directory: URL) {
        self.directory = directory
    }

    /// Deterministic SHA-256 key derived from the canonical library path.
    public static func pathKey(for libraryURL: URL) -> String {
        let canonical = libraryURL.standardizedFileURL.resolvingSymlinksInPath().path
        return SnippetStore.sha256(of: Data(canonical.utf8))
    }

    /// Snapshot file URL for `libraryURL` inside this device-local store.
    public func snapshotURL(for libraryURL: URL) -> URL {
        directory.appendingPathComponent(Self.prefix + Self.pathKey(for: libraryURL) + Self.suffix)
    }

    /// Atomically persists `document` as the common base ancestor for `libraryURL`.
    /// Secret values are never encoded (only `SnippetDocument` metadata).
    @discardableResult
    public func save(_ document: SnippetDocument, for libraryURL: URL) -> Bool {
        let data: Data
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            data = try encoder.encode(document)
        } catch {
            DevTypeLog.store.error(
                "[SyncBase] Could not encode base snapshot \(DevTypeLog.errorMetadata(error), privacy: .public)"
            )
            invalidate(for: libraryURL)
            return false
        }
        guard saveEncodedData(data, for: libraryURL) else {
            // The library moved on but its ancestor could not be recorded. The previous snapshot
            // now describes an older library, and a three-way merge against it would read every
            // change since as a conflict or an edit on one side. No snapshot (a two-way merge) is
            // the safe fallback.
            invalidate(for: libraryURL)
            return false
        }
        return true
    }

    /// Convenience wrapper saving sanitized transaction groups as a `SnippetDocument` snapshot.
    @discardableResult
    public func save(groups: [SnippetGroup], for libraryURL: URL) -> Bool {
        save(SnippetDocument(groups: groups), for: libraryURL)
    }

    /// Loads the stored base snapshot for `libraryURL`, or `nil` when absent, unreadable,
    /// oversized, or written by a newer schema version.
    public func load(for libraryURL: URL) -> SnippetDocument? {
        let url = snapshotURL(for: libraryURL)
        lock.lock()
        defer { lock.unlock() }
        guard fileManager.fileExists(atPath: url.path) else { return nil }
        do {
            let data = try LibraryConflictRecovery.boundedRead(url)
            let document = try SnippetStore.decodeDocument(from: data)
            guard document.schemaVersion <= SnippetDocument.currentSchemaVersion else {
                DevTypeLog.store.notice(
                    "[SyncBase] Ignoring base snapshot with newer schema version \(document.schemaVersion, privacy: .public)"
                )
                return nil
            }
            return document
        } catch {
            DevTypeLog.store.error(
                "[SyncBase] Could not load base snapshot \(DevTypeLog.errorMetadata(error), privacy: .public)"
            )
            return nil
        }
    }

    /// Removes any stored base snapshot for `libraryURL` so a stale ancestor cannot affect
    /// a future merge after library relocation, sync-folder switch, or backup restore.
    public func invalidate(for libraryURL: URL) {
        let url = snapshotURL(for: libraryURL)
        lock.lock()
        defer { lock.unlock() }
        guard fileManager.fileExists(atPath: url.path) else { return }
        do {
            try fileManager.removeItem(at: url)
        } catch {
            DevTypeLog.store.error(
                "[SyncBase] Could not remove base snapshot \(DevTypeLog.errorMetadata(error), privacy: .public)"
            )
        }
    }

    private func saveEncodedData(_ data: Data, for libraryURL: URL) -> Bool {
        guard data.count <= LibraryConflictRecovery.maximumCandidateBytes else {
            DevTypeLog.store.notice(
                "[SyncBase] Skipping oversized base snapshot bytes=\(data.count, privacy: .public)"
            )
            return false
        }
        let url = snapshotURL(for: libraryURL)
        lock.lock()
        defer { lock.unlock() }
        do {
            try fileManager.createDirectory(
                at: directory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            try FilePermissions.atomicWrite(data, to: url)
            return true
        } catch {
            DevTypeLog.store.error(
                "[SyncBase] Could not write base snapshot \(DevTypeLog.errorMetadata(error), privacy: .public)"
            )
            return false
        }
    }
}
