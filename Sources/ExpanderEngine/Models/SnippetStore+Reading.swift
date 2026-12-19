import CryptoKit
import Foundation

extension SnippetStore {
    // MARK: - Reading (§0.3 / §1.13)

    /// §0.3: `fileExists(atPath:)` returns false for an evicted iCloud item, which
    /// is how a synced library used to look "missing" and get replaced with demos.
    /// Ask iCloud to materialize it — but do **not** block the caller waiting for
    /// the bytes: this used to busy-wait up to `timeout` on the calling thread,
    /// which `init` reaches synchronously and stalled launches for the full two
    /// seconds. The bounded wait lives in `scheduleMaterializationReload()`, which
    /// polls on a utility queue and reloads when the file lands.
    ///
    /// - Returns: whether the file exists *right now*.
    @discardableResult
    static func materializeIfNeeded(_ url: URL) -> Bool {
        let fm = FileManager.default
        if fm.fileExists(atPath: url.path) { return true }

        let placeholder = url.deletingLastPathComponent()
            .appendingPathComponent(".\(url.lastPathComponent).icloud")
        let hasPlaceholder = fm.fileExists(atPath: placeholder.path)
        guard hasPlaceholder || isUbiquitousLocation(url) else { return false }

        do {
            try fm.startDownloadingUbiquitousItem(at: url)
        } catch {
            DevTypeLog.store.error(
                "[Store] startDownloadingUbiquitousItem failed \(DevTypeLog.errorMetadata(error), privacy: .public)"
            )
            return false
        }
        DevTypeLog.store.notice(
            "[Store] Requested iCloud download of \(url.lastPathComponent, privacy: .public); reload scheduled when it materializes"
        )
        return false
    }

    /// True when the library file is absent but an iCloud download has plausibly
    /// been requested for it (evicted-item placeholder present, or the path sits in
    /// a ubiquity container) — the state where waiting on a background queue can
    /// still produce a library.
    public static func isPotentiallyMaterializing(_ url: URL) -> Bool {
        let fm = FileManager.default
        if fm.fileExists(atPath: url.path) { return false }
        let placeholder = url.deletingLastPathComponent()
            .appendingPathComponent(".\(url.lastPathComponent).icloud")
        return fm.fileExists(atPath: placeholder.path) || isUbiquitousLocation(url)
    }

    /// Polls for the library file on `materializeQueue` until it appears or
    /// `ubiquitousDownloadTimeout` elapses, then reloads from disk exactly like an
    /// external change. Deduped by generation: a newer schedule supersedes the
    /// polls of every older one, so repeated calls while the file is still absent
    /// never stack waits.
    func scheduleMaterializationReload() {
        materializationLock.lock()
        materializationGeneration &+= 1
        let generation = materializationGeneration
        materializationLock.unlock()

        let deadline = Date().addingTimeInterval(max(0, Self.ubiquitousDownloadTimeout))
        let interval = 0.1
        materializeQueue.async { [weak self] in
            guard let self else { return }
            let fm = FileManager.default
            while Date() < deadline {
                if fm.fileExists(atPath: self.fileURL.path) {
                    self.reloadFromDisk()
                    return
                }
                materializationLock.lock()
                let superseded = generation != self.materializationGeneration
                materializationLock.unlock()
                if superseded { return }
                Thread.sleep(forTimeInterval: interval)
            }
            if fm.fileExists(atPath: self.fileURL.path) {
                self.reloadFromDisk()
            }
        }
    }

    /// A coordinated read that would pass `ceiling` bytes. `ceiling` is
    /// `LibraryConflictRecovery.maximumCandidateBytes` unless a test passes a smaller one.
    struct OversizedLibraryRead: LocalizedError, Equatable {
        let byteCount: Int
        let ceiling: Int

        var errorDescription: String? {
            "Library file is \(byteCount) bytes, over the \(ceiling)-byte read limit."
        }
    }

    /// §1.13: coordinated read so we never observe a half-written or
    /// mid-sync file. A file the filesystem reports as larger than `maximumBytes`
    /// is refused before the bytes are allocated. The read itself also stops at
    /// `maximumBytes`, so a file that grows during the read cannot be copied whole
    /// into a `.corrupted` safety backup.
    static func coordinatedRead(
        at url: URL,
        maximumBytes: Int = LibraryConflictRecovery.maximumCandidateBytes,
        statedByteCount: ((URL) -> Int?)? = nil
    ) throws -> Data {
        var result: Data?
        var readError: Error?
        var coordinationError: NSError?
        let coordinator = NSFileCoordinator(filePresenter: nil)
        coordinator.coordinate(readingItemAt: url, options: [], error: &coordinationError) { actualURL in
            do {
                result = try readBounded(at: actualURL, maximumBytes: maximumBytes, statedByteCount: statedByteCount)
            } catch {
                readError = error
            }
        }
        if let coordinationError { throw coordinationError }
        if let readError { throw readError }
        guard let result else { throw CocoaError(.fileReadUnknown) }
        return result
    }

    /// The same bounded read without file coordination. Only for a caller that already holds a
    /// coordinated access to an ancestor (the directory writer): a second coordinator's read
    /// of a child item waits on that ancestor's write claim, which is this thread, forever.
    static func uncoordinatedBoundedRead(
        at url: URL,
        maximumBytes: Int = LibraryConflictRecovery.maximumCandidateBytes
    ) throws -> Data {
        try readBounded(at: url, maximumBytes: maximumBytes, statedByteCount: nil)
    }

    /// When `statedByteCount` is set it replaces the filesystem size. A nil size
    /// from that closure, or a filesystem that reports none, still caps the read.
    ///
    /// The filesystem size comes from `fstat` on the descriptor being read, never from
    /// `URL.resourceValues`. Those values are cached on the `NSURL` object, which the store
    /// shares with whoever handed it the library URL: a background digest read used to cache
    /// the size there, so a later read (the store's or its caller's) through the same object
    /// saw the size from before the file changed. `fstat` describes the file actually opened.
    private static func readBounded(
        at url: URL,
        maximumBytes: Int,
        statedByteCount: ((URL) -> Int?)?
    ) throws -> Data {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let stated: Int?
        if let statedByteCount {
            stated = statedByteCount(url)
        } else {
            stated = openedFileSize(of: handle)
        }
        if let stated, stated > maximumBytes {
            throw OversizedLibraryRead(byteCount: stated, ceiling: maximumBytes)
        }

        var data = Data()
        if let stated, stated > 0, stated <= maximumBytes {
            data.reserveCapacity(stated)
        }
        // One byte past the ceiling distinguishes "exactly the ceiling" from
        // "grew past it" without reading the rest of the file.
        let probe = maximumBytes == Int.max ? maximumBytes : maximumBytes + 1
        while data.count < probe {
            let room = probe - data.count
            // 64 KiB is the read chunk, not a second ceiling.
            guard let chunk = try handle.read(upToCount: min(65_536, room)), !chunk.isEmpty else { break }
            data.append(chunk)
        }
        guard data.count <= maximumBytes else {
            throw OversizedLibraryRead(byteCount: data.count, ceiling: maximumBytes)
        }
        return data
    }

    /// Size of the regular file behind `handle`, or `nil` when `fstat` fails or the descriptor
    /// is not a regular file (the read loop still caps those).
    private static func openedFileSize(of handle: FileHandle) -> Int? {
        var status = stat()
        guard fstat(handle.fileDescriptor, &status) == 0,
              (status.st_mode & S_IFMT) == S_IFREG,
              status.st_size >= 0 else {
            return nil
        }
        return Int(exactly: status.st_size)
    }

    /// The file's modification date as the filesystem reports it now (`stat`, following a
    /// symlink as `contentModificationDate` does), or `nil` when the path cannot be stat'd.
    ///
    /// Same rule as the `fstat` size above: library, group, conflict and snapshot metadata the
    /// store orders, compares or dedupes by is never read through `URL.resourceValues`. Those
    /// values are cached on the `NSURL` object, and the store shares its library URL with
    /// whoever handed it over, so a date read earlier through that object survives the file
    /// changing.
    static func currentModificationDate(at url: URL) -> Date? {
        var status = stat()
        let result = url.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { return -1 }
            return stat(path, &status)
        }
        guard result == 0 else { return nil }
        let stamp = status.st_mtimespec
        return Date(timeIntervalSince1970: TimeInterval(stamp.tv_sec) + TimeInterval(stamp.tv_nsec) / 1_000_000_000)
    }

    static func loadFrom(
        _ location: Location,
        backups: LibraryBackupStore,
        maximumBytes: Int = LibraryConflictRecovery.maximumCandidateBytes,
        statedByteCount: ((URL) -> Int?)? = nil
    ) -> Loaded {
        var loaded = loadFromLocation(
            location,
            backups: backups,
            maximumBytes: maximumBytes,
            statedByteCount: statedByteCount
        )
        // An interrupted layout switch (or a sync from a Mac on the other layout) can leave both
        // `snippets.json` and `manifest.json` in one package. Read one, but never write over
        // either until the user resolves which is the library.
        if let packageURL = location.libraryLocation.packageURL,
           LibraryLocation.packageHasBothLayouts(at: packageURL),
           loaded.blocked == nil {
            loaded.blocked = .failed(
                "This .devtype package contains both snippets.json and manifest.json. "
                    + "Remove the layout you do not want before saving."
            )
        }
        return loaded
    }

    private static func loadFromLocation(
        _ location: Location,
        backups: LibraryBackupStore,
        maximumBytes: Int,
        statedByteCount: ((URL) -> Int?)?
    ) -> Loaded {
        if location.libraryLocation.isDirectory || LibraryDirectoryFormat.isDirectoryLibrary(at: location.fileURL) {
            return loadFromDirectory(location, maximumBytes: maximumBytes)
        }
        var out = Loaded()
        let url = location.fileURL

        guard materializeIfNeeded(url) else {
            if location.expectsExistingLibrary {
                out.blocked = .failed("Library not available at configured location")
            }
            return out
        }
        out.fileWasPresent = true
        out.conflicts = unresolvedConflicts(at: url)
        if !out.conflicts.isEmpty {
            out.loadIssue = .conflicted(path: url.path, versionCount: out.conflicts.count)
        }

        let raw: Data
        do {
            raw = try coordinatedRead(at: url, maximumBytes: maximumBytes, statedByteCount: statedByteCount)
        } catch {
            DevTypeLog.store.error(
                "[Store] Failed to read snippets \(DevTypeLog.errorMetadata(error), privacy: .public)"
            )
            out.digest = .unreadable
            out.failedFiles = [url.lastPathComponent]
            out.hasUnreadableOrPartialFiles = true
            out.loadIssue = .unreadable(path: url.path, reason: error.localizedDescription)
            out.hardFailure = .failed("Could not read \(url.path): \(error.localizedDescription)")
            return out
        }

        out.digest = .sha(sha256(of: raw))

        if isBlankLibraryPayload(raw) {
            // An empty file is never a reason to write demo snippets or allow
            // ordinary saves to overwrite it. Surface it as `.emptyFile` (not a
            // hard failure, so the empty-file alert stays distinct from readBlocked),
            // block ordinary saves, keep any existing in-memory cache intact on
            // reload, and hold orphan-secret cleanup until a load reads a real document.
            out.loadIssue = out.loadIssue ?? .emptyFile(path: url.path)
            out.decodeSucceeded = false
            out.blocked = .failed("Library file at \(url.path) is empty")
            out.isBlank = true
            return out
        }

        do {
            let document = try decodeDocument(from: raw)
            out.groups = document.transactionGroups
            out.decodeSucceeded = true
            if document.schemaVersion > SnippetDocument.currentSchemaVersion {
                out.blocked = .blockedByNewerSchema
            }
        } catch {
            DevTypeLog.store.error(
                "[Store] Failed to decode snippets \(DevTypeLog.errorMetadata(error), privacy: .public)"
            )
            out.failedFiles = [url.lastPathComponent]
            out.hasUnreadableOrPartialFiles = true
            // §0.3: timestamped and never overwritten (the old single `.bak` was deleted by
            // the next failed load). Identical bytes from a repeated failed load reuse the
            // existing copy rather than adding one per watcher event.
            if let backupURL = try? backups.backUp(raw, kind: .corrupted).url {
                out.loadIssue = .corrupted(backupURL: backupURL)
            } else {
                out.loadIssue = .unreadable(path: url.path, reason: error.localizedDescription)
            }
            out.hardFailure = .failed("Could not decode \(url.path): \(error.localizedDescription)")
        }
        return out
    }

    private static func loadFromDirectory(
        _ location: Location,
        maximumBytes: Int
    ) -> Loaded {
        var out = Loaded()
        let root = location.fileURL
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: root.path, isDirectory: &isDir), isDir.boolValue else {
            if location.expectsExistingLibrary {
                out.blocked = .failed("Library directory not available at configured location")
            }
            return out
        }

        out.conflicts = unresolvedConflicts(at: root)
        if !out.conflicts.isEmpty {
            out.loadIssue = .conflicted(path: root.path, versionCount: out.conflicts.count)
        }

        let read = LibraryDirectoryFormat.readDirectory(at: root, maximumBytes: maximumBytes)
        out.fileWasPresent = read.directoryWasPresent
        out.fileDigests = read.fileDigests
        out.digest = read.compositeDigest
        out.hasUnreadableOrPartialFiles = read.hasPartialOrUnreadableFiles
        out.failedFiles = read.failures.map(\.relativePath)

        guard read.directoryWasPresent else {
            if location.expectsExistingLibrary {
                out.blocked = .failed("Library directory at \(root.path) is empty")
            }
            return out
        }

        if !read.failures.isEmpty {
            let summary = read.failures
                .map { "\($0.relativePath): \($0.reason)" }
                .joined(separator: "\n")
            DevTypeLog.store.error(
                "[Store] Directory library read failed for \(read.failures.count, privacy: .public) file(s)"
            )
            out.loadIssue = out.loadIssue ?? .unreadable(path: root.path, reason: summary)
            out.hardFailure = .failed("Could not read library directory \(root.path):\n\(summary)")
            return out
        }

        guard let document = read.document else {
            out.hasUnreadableOrPartialFiles = true
            out.loadIssue = out.loadIssue ?? .unreadable(path: root.path, reason: "Library directory decoded no document.")
            out.hardFailure = .failed("Could not decode library directory \(root.path)")
            return out
        }

        out.groups = document.transactionGroups
        out.decodeSucceeded = true
        if document.schemaVersion > SnippetDocument.currentSchemaVersion {
            out.blocked = .blockedByNewerSchema
        }
        return out
    }

    /// Zero bytes, or only Unicode whitespace plus U+FEFF. A `{` or `[` after JSON
    /// whitespace is a real document, including one that decodes to no snippets.
    /// `String(data:encoding:)` drops only a leading BOM, so U+FEFF is removed explicitly
    /// before the whitespace trim; otherwise a BOM between spaces is "broken JSON".
    /// (From audit/ft-d612c083-blank-library 774b3c6; the outcome stays an empty library.)
    static func isBlankLibraryPayload(_ raw: Data) -> Bool {
        if raw.isEmpty { return true }
        if let first = firstNonWhitespaceByte(in: raw),
           first == UInt8(ascii: "{") || first == UInt8(ascii: "[") {
            return false
        }
        guard let text = String(data: raw, encoding: .utf8) else { return false }
        let withoutBOM = text.unicodeScalars.filter { $0.value != 0xFEFF }
        return String(String.UnicodeScalarView(withoutBOM))
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .isEmpty
    }
}
