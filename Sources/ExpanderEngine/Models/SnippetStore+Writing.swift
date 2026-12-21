import CryptoKit
import Foundation

extension SnippetStore {
    // MARK: - Writing

    /// What a write must do with the bytes it replaces.
    enum BackupRequirement {
        /// An ordinary save: copy the previous bytes into a rolling backup when they changed.
        /// Failing to copy does not stop the save; it is reported as `.savedWithoutBackup`. A file
        /// that cannot be read at all is escalated to `.required(.preOverwrite)`, because
        /// overwriting bytes nobody can read again is not a save the user asked for. The live
        /// file stays in place until the replacement commits.
        case rolling
        /// A replacement the user confirmed, or one onto a library they did not write here: the
        /// previous file must be preserved first, or nothing is written.
        case required(LibraryBackupStore.Kind)
    }

    /// A library, group or manifest file that would be larger than the store's own read bound.
    /// Writing it would leave a file every later read refuses (`OversizedLibraryRead`), so the
    /// write is refused before anything touches disk.
    struct OversizedLibraryWrite: LocalizedError, Equatable {
        let byteCount: Int
        let ceiling: Int

        /// The same localized text as `SaveOutcome.libraryTooLarge`, so a refusal that reaches the
        /// user as an error message (conflict adoption, Save As, layout conversion) reads the same
        /// as one that reaches them as a save outcome.
        var errorDescription: String? {
            SaveOutcome.libraryTooLargeMessage(byteCount: byteCount, limit: ceiling)
        }

        var saveOutcome: SaveOutcome { .libraryTooLarge(byteCount: byteCount, limit: ceiling) }
    }

    /// The write-side half of the library read bound: the same
    /// `LibraryConflictRecovery.maximumCandidateBytes` every library, group-file and snapshot read
    /// enforces. Every store write of library bytes checks here before it touches disk, so the
    /// store never writes a file it cannot read back.
    static func requireWithinReadBound(
        _ data: Data,
        ceiling: Int = LibraryConflictRecovery.maximumCandidateBytes
    ) throws {
        guard data.count <= ceiling else {
            throw OversizedLibraryWrite(byteCount: data.count, ceiling: ceiling)
        }
    }

    enum ReplaceResult {
        case written(backupURL: URL?, backupFailure: String?)
        /// The file already held exactly these bytes; nothing was written or copied.
        case unchanged
        case raceDetected
        case backupFailed(String)
        case failed(String)
        /// The replacement is over the read bound; nothing was read, backed up or written.
        case tooLarge(OversizedLibraryWrite)
    }

    /// The coordinated replace every whole-library write goes through — saves, the forced
    /// overwrite, restore, seeding, and Save As / Stop Syncing — except keeping the local
    /// version of an iCloud conflict, which writes through `LibraryConflictRecovery` and
    /// fingerprints its bytes for the cleanup hold itself.
    ///
    /// §1.13: the digest re-check, the backup and the write happen inside one coordinated write
    /// block, so no other coordinated reader or writer (another DevType, iCloud, Finder) can land
    /// between them. The bytes read for the digest are the bytes backed up.
    func coordinatedReplace(
        at url: URL,
        with data: Data,
        expecting expectedDigest: FileDigest?,
        backup requirement: BackupRequirement
    ) -> ReplaceResult {
        // Refused before the fingerprint, the backup and the coordinated write: the live file and
        // the backup rotation stay exactly as they were.
        do {
            try Self.requireWithinReadBound(data)
        } catch let oversized as OversizedLibraryWrite {
            DevTypeLog.store.error(
                "[Store] Refusing library write over the read bound bytes=\(data.count, privacy: .public)"
            )
            return .tooLarge(oversized)
        } catch {
            return .failed(error.localizedDescription)
        }
        // Write-ahead: fingerprint the bytes as DevType's own before they can land, so a crash
        // after the write never makes this file look foreign to the cleanup hold.
        noteOwnLibraryWrite(data, at: url)
        var result: ReplaceResult = .failed("File coordination did not run")
        var coordinationError: NSError?
        let coordinator = NSFileCoordinator(filePresenter: nil)
        coordinator.coordinate(
            writingItemAt: url,
            options: [.forReplacing],
            error: &coordinationError
        ) { actualURL in
            let fm = FileManager.default
            let exists = fm.fileExists(atPath: actualURL.path)
            // Bounded like every library read: a live file over the bound is `.unreadable` here,
            // as `currentFileDigest` reports it, and is kept by link rather than read into memory.
            let onDisk = exists ? try? Self.uncoordinatedBoundedRead(at: actualURL) : nil
            if let expectedDigest {
                let digest: FileDigest = !exists
                    ? .absent
                    : onDisk.map { FileDigest.sha(Self.sha256(of: $0)) } ?? .unreadable
                guard digest == expectedDigest else {
                    result = .raceDetected
                    return
                }
            }
            if let onDisk, onDisk == data {
                result = .unchanged
                return
            }

            var backupURL: URL?
            var backupFailure: String?
            var createdBackup = false
            var revealAfterCommit = false
            let required: LibraryBackupStore.Kind?
            switch requirement {
            case .required(let kind): required = kind
            case .rolling: required = exists && onDisk == nil ? .preOverwrite : nil
            }
            if let required {
                do {
                    let preserved = try self.backups.preserve(fileAt: actualURL, bytes: onDisk, kind: required)
                    backupURL = preserved?.url
                    createdBackup = preserved?.created ?? false
                    revealAfterCommit = preserved?.revealAfterCommit ?? false
                } catch {
                    result = .backupFailed(
                        "The existing library was not replaced because a backup of it could not be saved: \(error.localizedDescription)"
                    )
                    return
                }
            } else if let onDisk, !onDisk.isEmpty {
                do {
                    let copy = try self.backups.backUp(onDisk, kind: .save)
                    backupURL = copy.url
                    if copy.created { self.backups.schedulePrune() }
                } catch {
                    backupFailure = error.localizedDescription
                }
            }

            do {
                try fm.createDirectory(at: actualURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                try data.write(to: actualURL, options: .atomic)
                // An atomic write carries the replaced file's mode over. A library that could not
                // be read would stay unreadable, so publish the replacement owner-readable.
                if exists, onDisk == nil, !fm.isReadableFile(atPath: actualURL.path) {
                    try FilePermissions.setPOSIX(actualURL, 0o600)
                }
                if revealAfterCommit, let backupURL {
                    self.backups.reveal(backupURL)
                }
                if createdBackup, let required, required.isCappedSafety {
                    self.backups.schedulePrune()
                }
                result = .written(backupURL: backupURL, backupFailure: backupFailure)
            } catch {
                if createdBackup, let backupURL, self.backupGuardsNothing(backupURL, live: actualURL, previous: onDisk) {
                    // The library is exactly as it was, so the safety copy guards nothing. When the
                    // live file changed (or cannot be re-read) the copy is kept. A hard link shares
                    // the live inode: dropping the backup name leaves the pre-overwrite bytes in place.
                    self.backups.discard(backupURL)
                }
                DevTypeLog.store.error(
                    "[Store] Failed to write library \(DevTypeLog.errorMetadata(error), privacy: .public)"
                )
                result = .failed(error.localizedDescription)
            }
        }
        if let coordinationError {
            DevTypeLog.store.error(
                "[Store] File coordination failed while writing \(DevTypeLog.errorMetadata(coordinationError), privacy: .public)"
            )
            return .failed(coordinationError.localizedDescription)
        }
        return result
    }

    /// The safety copy can be removed because the live path still holds the bytes it was taken from.
    private func backupGuardsNothing(_ backup: URL, live: URL, previous: Data?) -> Bool {
        if backups.sameInode(backup, live) { return true }
        guard let previous else { return false }
        return (try? Self.uncoordinatedBoundedRead(at: live)).map { Self.sha256(of: $0) } == Self.sha256(of: previous)
    }

    struct DiskWrite {
        let outcome: SaveOutcome
        let backupURL: URL?
    }

    /// `force` skips the save block and the digest guard, and in exchange requires a safety copy
    /// of whatever it replaces — so the forced overwrite and the first-run seed cannot reach the
    /// file without the backup step, whichever caller they come from.
    @discardableResult
    func writeGroupsToDisk(
        _ groups: [SnippetGroup],
        force: Bool = false,
        bypassHardFailure: Bool = false,
        safetyKind: LibraryBackupStore.Kind? = nil
    ) -> DiskWrite {
        // §0.3: a latched read failure refuses even forced writes. Only
        // `forceOverwriteLibrary` / conflict resolution may bypass it.
        if !bypassHardFailure, let hard = hardFailure() { return DiskWrite(outcome: hard, backupURL: nil) }
        if !force, let blocked = blockedReason() { return DiskWrite(outcome: blocked, backupURL: nil) }

        if libraryLocation.isDirectory || LibraryDirectoryFormat.isDirectoryLibrary(at: fileURL) {
            return writeDirectoryGroupsToDisk(
                groups,
                force: force,
                safetyKind: safetyKind
            )
        }

        let data: Data
        do {
            data = try Self.encodeLibrary(groups)
        } catch {
            DevTypeLog.store.error(
                "[Store] Failed to encode snippets \(DevTypeLog.errorMetadata(error), privacy: .public)"
            )
            return DiskWrite(outcome: .failed(error.localizedDescription), backupURL: nil)
        }

        let replaced = coordinatedReplace(
            at: fileURL,
            with: data,
            expecting: force ? nil : lastKnownDigest(),
            backup: force || safetyKind != nil ? .required(safetyKind ?? .preOverwrite) : .rolling
        )
        let outcome: SaveOutcome
        var backupURL: URL?
        switch replaced {
        case .raceDetected:
            saveBlockLock.lock()
            _saveBlocked = .blockedByRemoteChange
            saveBlockLock.unlock()
            return DiskWrite(outcome: .blockedByRemoteChange, backupURL: nil)
        case .backupFailed(let reason), .failed(let reason):
            return DiskWrite(outcome: .failed(reason), backupURL: nil)
        case .tooLarge(let oversized):
            return DiskWrite(outcome: oversized.saveOutcome, backupURL: nil)
        case .unchanged:
            outcome = .saved
        case .written(let url, let backupFailure):
            backupURL = url
            outcome = backupFailure.map(SaveOutcome.savedWithoutBackup) ?? .saved
        }

        setLastKnownDigest(.sha(Self.sha256(of: data)))
        saveBlockLock.lock()
        _saveBlocked = nil
        saveBlockLock.unlock()
        if safetyKind != .preRestore {
            baseSnapshots.save(groups: groups, for: fileURL)
        }
        return DiskWrite(outcome: outcome, backupURL: backupURL)
    }

    private func writeDirectoryGroupsToDisk(
        _ groups: [SnippetGroup],
        force: Bool,
        safetyKind: LibraryBackupStore.Kind?
    ) -> DiskWrite {
        let document = SnippetDocument(groups: groups)
        let snapshotData: Data
        let encodedFiles: LibraryDirectoryFormat.EncodedFiles
        do {
            // Encoded (and bounded) before the coordinated write: a file over the read bound is
            // refused before any backup is taken or any group file is rewritten.
            encodedFiles = try LibraryDirectoryFormat.encodedFiles(for: document)
            snapshotData = try Self.encodeLibrary(groups)
        } catch let oversized as OversizedLibraryWrite {
            DevTypeLog.store.error(
                "[Store] Refusing directory library write over the read bound bytes=\(oversized.byteCount, privacy: .public)"
            )
            return DiskWrite(outcome: oversized.saveOutcome, backupURL: nil)
        } catch {
            DevTypeLog.store.error(
                "[Store] Failed to encode directory snapshot \(DevTypeLog.errorMetadata(error), privacy: .public)"
            )
            return DiskWrite(outcome: .failed(error.localizedDescription), backupURL: nil)
        }

        let requirement: BackupRequirement = force || safetyKind != nil
            ? .required(safetyKind ?? .preOverwrite)
            : .rolling

        let expectedDigest = force ? nil : lastKnownDigest()
        let previousDigests = lastKnownFileDigests()
        var coordinationError: NSError?
        var outcome: SaveOutcome = .failed("File coordination did not run")
        var backupURL: URL?
        var newCompositeDigest: FileDigest?
        var newFileDigests: [String: FileDigest]?

        let coordinator = NSFileCoordinator(filePresenter: nil)
        coordinator.coordinate(
            writingItemAt: fileURL,
            options: [.forReplacing],
            error: &coordinationError
        ) { actualRoot in
            let currentScan = LibraryDirectoryFormat.scanDigests(at: actualRoot)
            if let expectedDigest, currentScan.composite != expectedDigest {
                outcome = .blockedByRemoteChange
                return
            }

            // Snapshot the previous on-disk directory library as a compact backup envelope.
            // Already inside the coordinated write of `actualRoot`: a nested coordinated read
            // of a child file deadlocks against this claim.
            let previousRead = LibraryDirectoryFormat.readDirectory(at: actualRoot, coordinated: false)
            let previousSnapshotData = previousRead.document.flatMap { try? Self.encodeLibrary($0.transactionGroups) }

            var backupFailure: String?
            switch requirement {
            case .required(let kind):
                if previousRead.directoryWasPresent {
                    do {
                        if let previousSnapshotData, !previousSnapshotData.isEmpty {
                            let copy = try self.backups.backUp(previousSnapshotData, kind: kind)
                            backupURL = copy.url
                            if copy.created, kind.isCappedSafety {
                                self.backups.schedulePrune()
                            }
                        } else {
                            let preserved = try self.backups.preserve(fileAt: actualRoot, bytes: nil, kind: kind)
                            backupURL = preserved?.url
                        }
                    } catch {
                        outcome = .failed(
                            "The existing library was not replaced because a backup of it could not be saved: \(error.localizedDescription)"
                        )
                        return
                    }
                }
            case .rolling:
                if let previousSnapshotData, !previousSnapshotData.isEmpty {
                    do {
                        let copy = try self.backups.backUp(previousSnapshotData, kind: .save)
                        backupURL = copy.url
                        if copy.created { self.backups.schedulePrune() }
                    } catch {
                        backupFailure = error.localizedDescription
                    }
                }
            }

            do {
                let writeResult = try LibraryDirectoryFormat.writeDirectory(
                    at: actualRoot,
                    encoded: encodedFiles,
                    previousDigests: previousDigests
                )
                newCompositeDigest = writeResult.compositeDigest
                newFileDigests = writeResult.fileDigests
                // Note write-ahead digest for cleanup hold using the new composite digest.
                if case .sha(let compositeHex) = writeResult.compositeDigest {
                    self.noteOwnLibraryDigest(compositeHex, at: actualRoot)
                }
                if writeResult.writtenRelativePaths.isEmpty && writeResult.removedRelativePaths.isEmpty {
                    outcome = .saved
                } else {
                    outcome = backupFailure.map(SaveOutcome.savedWithoutBackup) ?? .saved
                }
            } catch {
                DevTypeLog.store.error(
                    "[Store] Failed to write directory library \(DevTypeLog.errorMetadata(error), privacy: .public)"
                )
                outcome = .failed(error.localizedDescription)
            }
        }

        if let coordinationError {
            return DiskWrite(outcome: .failed(coordinationError.localizedDescription), backupURL: nil)
        }
        if outcome == .blockedByRemoteChange {
            saveBlockLock.lock()
            _saveBlocked = .blockedByRemoteChange
            saveBlockLock.unlock()
            return DiskWrite(outcome: .blockedByRemoteChange, backupURL: nil)
        }
        guard outcome.didSave else {
            return DiskWrite(outcome: outcome, backupURL: nil)
        }

        if let newCompositeDigest {
            setLastKnownDigest(newCompositeDigest)
        } else {
            setLastKnownDigest(.sha(Self.sha256(of: snapshotData)))
        }
        if let newFileDigests {
            setLastKnownFileDigests(newFileDigests)
        }
        saveBlockLock.lock()
        _saveBlocked = nil
        saveBlockLock.unlock()
        if safetyKind != .preRestore {
            baseSnapshots.save(groups: groups, for: fileURL)
        }
        return DiskWrite(outcome: outcome, backupURL: backupURL)
    }

    /// Migrates a monolithic `snippets.json` library into a verified per-group plain-text
    /// directory layout (`manifest.json`, `secrets.json`, `groups/*.json`).
    ///
    /// Guardrails:
    /// 1. Never deletes or overwrites the existing `snippets.json`.
    /// 2. Always takes a required `pre-migration` backup before writing the directory.
    /// 3. Stages image attachments with rollback protection before switching.
    /// 4. Reads back and verifies the written directory matches the exact document before switching.
    @discardableResult
    public func migrateToDirectoryLibrary(at destinationDirectory: URL? = nil) -> DirectoryMigrationResult {
        migrateToDirectoryLibrary(
            at: destinationDirectory,
            imageStore: .shared,
            imageStager: nil,
            verifyDirectory: LibraryDirectoryFormat.verifyDirectory
        )
    }

    @discardableResult
    internal func migrateToDirectoryLibrary(
        at destinationDirectory: URL? = nil,
        imageStore: ImageAttachmentStore,
        richTextStore: RichTextDocumentStore = .shared,
        imageStager: ((URL, URL) throws -> Void)? = nil,
        verifyDirectory: (URL, SnippetDocument) -> Bool = LibraryDirectoryFormat.verifyDirectory
    ) -> DirectoryMigrationResult {
        withRMWLock {
            if layoutMode == .directory {
                return (
                    DirectoryMigrationResult(
                        success: true,
                        directoryURL: fileURL,
                        preMigrationBackupURL: nil,
                        message: nil
                    ),
                    nil
                )
            }
            if let hard = hardFailure() {
                return (
                    DirectoryMigrationResult(
                        success: false,
                        directoryURL: nil,
                        preMigrationBackupURL: nil,
                        message: "Library is unreadable (\(hard.diagnosticLabel)); resolve read errors before migrating."
                    ),
                    nil
                )
            }
            if blockedReason() == .blockedByNewerSchema {
                return (
                    DirectoryMigrationResult(
                        success: false,
                        directoryURL: nil,
                        preMigrationBackupURL: nil,
                        message: "The current library was created by a newer version of DevType and cannot be migrated."
                    ),
                    nil
                )
            }
            if !pendingConflicts().isEmpty {
                return (
                    DirectoryMigrationResult(
                        success: false,
                        directoryURL: nil,
                        preMigrationBackupURL: nil,
                        message: "Resolve sync conflicts before migrating to the directory layout."
                    ),
                    nil
                )
            }

            let sourceLocation = libraryLocation
            let sourceFile = sourceLocation.storageURL
            let defaultParent = sourceLocation.packageURL?.deletingLastPathComponent()
                ?? sourceLocation.rootDirectory
            let targetDir = destinationDirectory
                ?? defaultParent.appendingPathComponent("DevTypeLibrary", isDirectory: true)
            let targetLocation = LibraryLocation.directory(targetDir)
            let targetDirExistedBefore = FileManager.default.fileExists(atPath: targetDir.path)

            // 1. Read and back up the existing monolithic file as `pre-migration`.
            let backupURL: URL?
            do {
                let rawBytes = FileManager.default.fileExists(atPath: sourceFile.path)
                    ? try Self.coordinatedRead(at: sourceFile)
                    : nil
                if let rawBytes, !rawBytes.isEmpty {
                    let preserved = try backups.preserve(fileAt: sourceFile, bytes: rawBytes, kind: .preMigration)
                    backupURL = preserved?.url
                } else {
                    let encoded = try Self.encodeLibrary(loadGroups())
                    backupURL = try backups.backUp(encoded, kind: .preMigration).url
                }
            } catch {
                return (
                    DirectoryMigrationResult(
                        success: false,
                        directoryURL: nil,
                        preMigrationBackupURL: nil,
                        message: "Could not create pre-migration backup: \(error.localizedDescription)"
                    ),
                    nil
                )
            }

            guard let backupURL else {
                return (
                    DirectoryMigrationResult(
                        success: false,
                        directoryURL: nil,
                        preMigrationBackupURL: nil,
                        message: "Pre-migration backup was not created."
                    ),
                    nil
                )
            }

            let cleanupEmptyTargetDir: () -> Void = {
                guard !targetDirExistedBefore else { return }
                let fm = FileManager.default
                if let remaining = try? fm.contentsOfDirectory(atPath: targetDir.path),
                   remaining.isEmpty {
                    try? fm.removeItem(at: targetDir)
                }
            }

            // 2. Stage image attachment copies with rollback protection before switching.
            let stagedImages = imageStore.stageImageMigrationWithRollback(
                from: sourceLocation.imagesDirectory,
                to: targetLocation.imagesDirectory,
                copyItem: imageStager
            )
            let imageResult = stagedImages.result
            let rollbackImages = stagedImages.rollback
            guard imageResult.succeeded else {
                cleanupEmptyTargetDir()
                let detail: String
                if let dirError = imageResult.directoryCreationError {
                    detail = "Could not prepare target Images folder: \(dirError)"
                } else if imageResult.evictedCount > 0 {
                    detail = "Some image attachments are still in iCloud and could not be downloaded: \(imageResult.failedFiles.joined(separator: ", "))"
                } else {
                    detail = "Could not copy \(imageResult.failedCount) image attachment(s): \(imageResult.failedFiles.joined(separator: ", "))"
                }
                return (
                    DirectoryMigrationResult(
                        success: false,
                        directoryURL: nil,
                        preMigrationBackupURL: backupURL,
                        message: detail
                    ),
                    nil
                )
            }

            // 2b. Stage RTFD package copies with rollback protection before switching.
            let stagedRTFD = richTextStore.stagePackageMigrationWithRollback(
                from: sourceLocation.richTextDirectory,
                to: targetLocation.richTextDirectory,
                referencedPackageNames: RichTextDocumentStore.referencedPackageNames(in: loadGroups())
            )
            let rtfdResult = stagedRTFD.result
            let rollbackRTFD = stagedRTFD.rollback
            guard rtfdResult.succeeded else {
                rollbackImages()
                cleanupEmptyTargetDir()
                let detail: String
                if let dirError = rtfdResult.directoryCreationError {
                    detail = "Could not prepare target RichText folder: \(dirError)"
                } else if rtfdResult.evictedCount > 0 {
                    detail = "Some rich-text attachments are still in iCloud and could not be downloaded: \(rtfdResult.failedPackages.joined(separator: ", "))"
                } else {
                    detail = "Could not copy \(rtfdResult.failedCount) rich-text package(s): \(rtfdResult.failedPackages.joined(separator: ", "))"
                }
                return (
                    DirectoryMigrationResult(
                        success: false,
                        directoryURL: nil,
                        preMigrationBackupURL: backupURL,
                        message: detail
                    ),
                    nil
                )
            }
            let rollbackStagedAssets: () -> Void = {
                rollbackRTFD()
                rollbackImages()
            }

            // 3. Write the new directory layout.
            lock.lock()
            let currentGroups = _cachedGroups ?? loadGroupsUnlocked()
            lock.unlock()
            let document = SnippetDocument(groups: Self.sanitizeGroups(currentGroups))

            let writeResult: LibraryDirectoryFormat.WriteResult
            do {
                writeResult = try LibraryDirectoryFormat.writeDirectory(at: targetDir, document: document)
            } catch {
                rollbackStagedAssets()
                cleanupEmptyTargetDir()
                return (
                    DirectoryMigrationResult(
                        success: false,
                        directoryURL: nil,
                        preMigrationBackupURL: backupURL,
                        message: "Could not write directory library: \(error.localizedDescription)"
                    ),
                    nil
                )
            }

            // 4. Read back and verify before switching.
            guard verifyDirectory(targetDir, document) else {
                rollbackStagedAssets()
                return (
                    DirectoryMigrationResult(
                        success: false,
                        directoryURL: nil,
                        preMigrationBackupURL: backupURL,
                        message: "Directory library verification failed; original snippets.json was left untouched."
                    ),
                    nil
                )
            }

            // 5. Persist the migrated location and switch atomically through the shared commit path.
            if case .sha(let compositeHex) = writeResult.compositeDigest {
                noteOwnLibraryDigest(compositeHex, at: targetDir)
            }
            deviceDefaults.set(targetLocation.persistedPath, forKey: DeviceStateKey.storeLocationPath)
            let (_, notify) = commitRelocationUnlocked(
                to: Location(libraryLocation: targetLocation, expectsExistingLibrary: true),
                backupURL: backupURL,
                message: nil,
                imageStore: imageStore,
                richTextStore: richTextStore,
                imageMigration: imageResult,
                migratePackageSidecars: false
            )

            DevTypeLog.store.notice(
                "[Store] Migrated library to per-group directory at \(DevTypeLog.publicPathMetadata(targetDir.path), privacy: .public)"
            )
            return (
                DirectoryMigrationResult(
                    success: true,
                    directoryURL: targetDir,
                    preMigrationBackupURL: backupURL,
                    message: nil
                ),
                notify
            )
        }
    }

    func blockedReason() -> SaveOutcome? {
        saveBlockLock.lock()
        defer { saveBlockLock.unlock() }
        return _hardFailure ?? _saveBlocked
    }

    func hardFailure() -> SaveOutcome? {
        saveBlockLock.lock()
        defer { saveBlockLock.unlock() }
        return _hardFailure
    }

    func lastKnownDigest() -> FileDigest {
        digestLock.lock()
        defer { digestLock.unlock() }
        return savedDigest
    }

    func setLastKnownDigest(_ digest: FileDigest) {
        digestLock.lock()
        savedDigest = digest
        digestLock.unlock()
    }

    func lastKnownFileDigests() -> [String: FileDigest] {
        digestLock.lock()
        defer { digestLock.unlock() }
        return savedFileDigests
    }

    func setLastKnownFileDigests(_ digests: [String: FileDigest]) {
        digestLock.lock()
        savedFileDigests = digests
        digestLock.unlock()
    }

    /// Every load from disk records its digest here, then decides the orphan-secret cleanup
    /// hold (`SnippetStore+SecretCleanupHold.swift`).
    func recordLoadedDigest(_ loaded: Loaded) {
        setLastKnownDigest(loaded.digest)
        setLastKnownFileDigests(loaded.fileDigests)
        updateCleanupHold(afterLoading: loaded)
    }

    static func sha256(of data: Data) -> String {
        hexString(of: SHA256.hash(data: data))
    }

    private static let hexDigits = Array("0123456789abcdef".utf8)

    /// Lowercase hex of a digest, built from a lookup table rather than one `String(format:)`
    /// (a varargs formatter plus a heap string) per byte.
    static func hexString<D: Sequence>(of bytes: D) -> String where D.Element == UInt8 {
        var out: [UInt8] = []
        out.reserveCapacity(64)
        for byte in bytes {
            out.append(hexDigits[Int(byte >> 4)])
            out.append(hexDigits[Int(byte & 0x0f)])
        }
        return String(decoding: out, as: UTF8.self)
    }

    /// Read through the same ceiling as a library load: a file over
    /// `LibraryConflictRecovery.maximumCandidateBytes` cannot be a library this store read or
    /// wrote, so it is `.unreadable` (never equal to a committed `.sha`) without being read. The
    /// post-prune image sweep (#246) takes this digest in the background after every save, and an
    /// unbounded read made that sweep page in a whole oversized or sparse file.
    static func currentFileDigest(at url: URL) -> FileDigest {
        guard FileManager.default.fileExists(atPath: url.path) else { return .absent }
        guard let raw = try? uncoordinatedBoundedRead(at: url),
              raw.count <= LibraryConflictRecovery.maximumCandidateBytes else { return .unreadable }
        return .sha(sha256(of: raw))
    }

    static func currentDigest(at url: URL) -> FileDigest {
        if LibraryDirectoryFormat.isDirectoryLibrary(at: url) {
            return LibraryDirectoryFormat.scanDigests(at: url).composite
        }
        return currentFileDigest(at: url)
    }
}
