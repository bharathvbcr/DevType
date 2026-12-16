import CryptoKit
import Foundation

extension SnippetStore {
    // MARK: - Store location switching

    /// Resolves the target `snippets.json` URL and persisted `DeviceStateKey.storeLocationPath`
    /// for a `saveSnippetsAs(toDirectory:)` call. When `directory` is already a `.devtype` package
    /// URL, writes inside it; otherwise creates `DevTypeLibrary.devtype` inside `directory`.
    /// The value written to `DeviceStateKey.storeLocationPath`: always the `snippets.json` file,
    /// including the one inside a `.devtype` package, never the package directory. Every build
    /// before packages reads this key as a JSON file path, so a downgrade keeps opening the same
    /// library instead of failing on a directory. `resolveLocation` accepts either form.
    static func persistedLocationPath(forLibraryFile libraryFile: URL) -> String {
        LibraryLocation.resolve(from: libraryFile).persistedPath
    }

    private static func packageLocation(forDirectory directory: URL) -> LibraryLocation {
        let packageURL = LibraryPackage.isPackageURL(directory)
            ? directory
            : LibraryPackage.packageURL(in: directory)
        return .package(packageURL: packageURL)
    }

    /// Writes the library as a `.devtype` package inside `directory` and switches to it. A library
    /// already there — often another Mac's, in a shared folder — is kept as a `pre-save-as` backup
    /// first; if it cannot be kept, it is not replaced and the store stays where it was.
    /// Synchronous: polls for iCloud materialization with `Thread.sleep` for up to
    /// `ubiquitousDownloadTimeout` on the calling thread. Internal so only tests and in-module
    /// callers on a background queue can reach it; the app uses the `…Async` variant. Never call
    /// it on the main thread.
    @discardableResult
    func saveSnippetsAs(toDirectory directory: URL) -> RelocationResult {
        let targetLocation = Self.packageLocation(forDirectory: directory)
        return performStagedCopyRelocation(
            to: targetLocation,
            expectsExistingLibrary: true,
            backupKind: .preSaveAs,
            persistLocationPath: targetLocation.persistedPath,
            cancellation: nil,
            materializationTimeout: Self.ubiquitousDownloadTimeout,
            materializationPollInterval: 0.05,
            imageStore: .shared,
            startUbiquitousDownload: Self.defaultStartUbiquitousDownload,
            imageStager: nil,
            afterMaterializationHook: nil,
            progress: nil
        )
    }

    /// Asynchronous counterpart to `saveSnippetsAs(toDirectory:)` that runs preflight,
    /// iCloud materialization, image staging, and commit off the main thread.
    public func saveSnippetsAsAsync(
        toDirectory directory: URL,
        cancellation: RelocationCancellationToken? = nil,
        materializationTimeout: TimeInterval = SnippetStore.relocationMaterializationTimeout,
        progress: ((RelocationStage) -> Void)? = nil,
        completion: @escaping (RelocationResult) -> Void
    ) {
        saveSnippetsAsAsync(
            toDirectory: directory,
            cancellation: cancellation,
            materializationTimeout: materializationTimeout,
            materializationPollInterval: 0.05,
            imageStore: .shared,
            startUbiquitousDownload: Self.defaultStartUbiquitousDownload,
            imageStager: nil,
            afterMaterializationHook: nil,
            progress: progress,
            completion: completion
        )
    }

    internal func saveSnippetsAsAsync(
        toDirectory directory: URL,
        cancellation: RelocationCancellationToken? = nil,
        materializationTimeout: TimeInterval = SnippetStore.relocationMaterializationTimeout,
        materializationPollInterval: TimeInterval = 0.05,
        imageStore: ImageAttachmentStore = .shared,
        richTextStore: RichTextDocumentStore = .shared,
        startUbiquitousDownload: @escaping (URL) throws -> Void = SnippetStore.defaultStartUbiquitousDownload,
        imageStager: ((URL, URL) throws -> Void)? = nil,
        afterMaterializationHook: (() -> Void)? = nil,
        progress: ((RelocationStage) -> Void)? = nil,
        completion: @escaping (RelocationResult) -> Void
    ) {
        let targetLocation = Self.packageLocation(forDirectory: directory)
        relocationQueue.async { [weak self] in
            guard let self else { return }
            let result = self.performStagedCopyRelocation(
                to: targetLocation,
                expectsExistingLibrary: true,
                backupKind: .preSaveAs,
                persistLocationPath: targetLocation.persistedPath,
                cancellation: cancellation,
                materializationTimeout: materializationTimeout,
                materializationPollInterval: materializationPollInterval,
                imageStore: imageStore,
                richTextStore: richTextStore,
                startUbiquitousDownload: startUbiquitousDownload,
                imageStager: imageStager,
                afterMaterializationHook: afterMaterializationHook,
                progress: progress
            )
            DispatchQueue.main.async {
                completion(result)
            }
        }
    }

    /// Migrates a legacy loose `DevType-snippets.json` / `snippets.json` sync folder to a sibling
    /// `DevTypeLibrary.devtype` package in the same parent folder, always preserving a `pre-save-as`
    /// backup of the legacy file before switching.
    @discardableResult
    func migrateLegacySyncFolderToPackage() -> RelocationResult {
        let targetLocation = Self.packageLocation(forDirectory: libraryLocation.rootDirectory)
        return performStagedCopyRelocation(
            to: targetLocation,
            expectsExistingLibrary: true,
            backupKind: .preSaveAs,
            persistLocationPath: targetLocation.persistedPath,
            preserveSourcePreSaveAsBackup: true,
            cancellation: nil,
            materializationTimeout: Self.ubiquitousDownloadTimeout,
            materializationPollInterval: 0.05,
            imageStore: .shared,
            startUbiquitousDownload: Self.defaultStartUbiquitousDownload,
            imageStager: nil,
            afterMaterializationHook: nil,
            progress: nil
        )
    }

    /// Asynchronous counterpart to `migrateLegacySyncFolderToPackage()`.
    public func migrateLegacySyncFolderToPackageAsync(
        cancellation: RelocationCancellationToken? = nil,
        materializationTimeout: TimeInterval = SnippetStore.relocationMaterializationTimeout,
        progress: ((RelocationStage) -> Void)? = nil,
        completion: @escaping (RelocationResult) -> Void
    ) {
        let targetLocation = Self.packageLocation(forDirectory: libraryLocation.rootDirectory)
        relocationQueue.async { [weak self] in
            guard let self else { return }
            let result = self.performStagedCopyRelocation(
                to: targetLocation,
                expectsExistingLibrary: true,
                backupKind: .preSaveAs,
                persistLocationPath: targetLocation.persistedPath,
                preserveSourcePreSaveAsBackup: true,
                cancellation: cancellation,
                materializationTimeout: materializationTimeout,
                materializationPollInterval: 0.05,
                imageStore: .shared,
                startUbiquitousDownload: Self.defaultStartUbiquitousDownload,
                imageStager: nil,
                afterMaterializationHook: nil,
                progress: progress
            )
            DispatchQueue.main.async {
                completion(result)
            }
        }
    }

    /// Adopts the library at `target`. Nothing is overwritten — the local file stays where it is —
    /// but what was on screen is kept as a `local-before-link` backup. If that copy cannot be
    /// written the link still proceeds, and `message` says so rather than leaving it unsaid.
    /// Synchronous: polls for iCloud materialization with `Thread.sleep` for up to
    /// `ubiquitousDownloadTimeout` on the calling thread. Internal so only tests and in-module
    /// callers on a background queue can reach it; the app uses the `…Async` variant. Never call
    /// it on the main thread.
    @discardableResult
    func linkToSnippets(at target: URL) -> RelocationResult {
        performStagedLinkRelocation(
            to: target,
            cancellation: nil,
            materializationTimeout: Self.ubiquitousDownloadTimeout,
            materializationPollInterval: 0.05,
            imageStore: .shared,
            startUbiquitousDownload: Self.defaultStartUbiquitousDownload,
            progress: nil
        )
    }

    /// Asynchronous counterpart to `linkToSnippets(at:)` that preflights and materializes
    /// the target file off the main thread before switching locations.
    public func linkToSnippetsAsync(
        at target: URL,
        cancellation: RelocationCancellationToken? = nil,
        materializationTimeout: TimeInterval = SnippetStore.relocationMaterializationTimeout,
        progress: ((RelocationStage) -> Void)? = nil,
        completion: @escaping (RelocationResult) -> Void
    ) {
        linkToSnippetsAsync(
            at: target,
            cancellation: cancellation,
            materializationTimeout: materializationTimeout,
            materializationPollInterval: 0.05,
            imageStore: .shared,
            startUbiquitousDownload: Self.defaultStartUbiquitousDownload,
            progress: progress,
            completion: completion
        )
    }

    internal func linkToSnippetsAsync(
        at target: URL,
        cancellation: RelocationCancellationToken? = nil,
        materializationTimeout: TimeInterval = SnippetStore.relocationMaterializationTimeout,
        materializationPollInterval: TimeInterval = 0.05,
        imageStore: ImageAttachmentStore = .shared,
        richTextStore: RichTextDocumentStore = .shared,
        startUbiquitousDownload: @escaping (URL) throws -> Void = SnippetStore.defaultStartUbiquitousDownload,
        progress: ((RelocationStage) -> Void)? = nil,
        completion: @escaping (RelocationResult) -> Void
    ) {
        relocationQueue.async { [weak self] in
            guard let self else { return }
            let result = self.performStagedLinkRelocation(
                to: target,
                cancellation: cancellation,
                materializationTimeout: materializationTimeout,
                materializationPollInterval: materializationPollInterval,
                imageStore: imageStore,
                richTextStore: richTextStore,
                startUbiquitousDownload: startUbiquitousDownload,
                progress: progress
            )
            DispatchQueue.main.async {
                completion(result)
            }
        }
    }

    /// Copies the library back to the local default file and switches to it. A local library
    /// already there is kept as a `pre-stop-sync` backup first, or it is not replaced.
    /// Synchronous: polls for iCloud materialization with `Thread.sleep` for up to
    /// `ubiquitousDownloadTimeout` on the calling thread. Internal so only tests and in-module
    /// callers on a background queue can reach it; the app uses the `…Async` variant. Never call
    /// it on the main thread.
    @discardableResult
    func stopSyncing() -> RelocationResult {
        performStagedCopyRelocation(
            to: .monolithicFile(localDefaultURL),
            expectsExistingLibrary: false,
            backupKind: .preStopSync,
            persistLocationPath: nil,
            cancellation: nil,
            materializationTimeout: Self.ubiquitousDownloadTimeout,
            materializationPollInterval: 0.05,
            imageStore: .shared,
            startUbiquitousDownload: Self.defaultStartUbiquitousDownload,
            imageStager: nil,
            afterMaterializationHook: nil,
            progress: nil
        )
    }

    /// Asynchronous counterpart to `stopSyncing()` that runs preflight, iCloud materialization,
    /// image staging, and commit off the main thread.
    public func stopSyncingAsync(
        cancellation: RelocationCancellationToken? = nil,
        materializationTimeout: TimeInterval = SnippetStore.relocationMaterializationTimeout,
        progress: ((RelocationStage) -> Void)? = nil,
        completion: @escaping (RelocationResult) -> Void
    ) {
        stopSyncingAsync(
            cancellation: cancellation,
            materializationTimeout: materializationTimeout,
            materializationPollInterval: 0.05,
            imageStore: .shared,
            startUbiquitousDownload: Self.defaultStartUbiquitousDownload,
            imageStager: nil,
            afterMaterializationHook: nil,
            progress: progress,
            completion: completion
        )
    }

    internal func stopSyncingAsync(
        cancellation: RelocationCancellationToken? = nil,
        materializationTimeout: TimeInterval = SnippetStore.relocationMaterializationTimeout,
        materializationPollInterval: TimeInterval = 0.05,
        imageStore: ImageAttachmentStore = .shared,
        richTextStore: RichTextDocumentStore = .shared,
        startUbiquitousDownload: @escaping (URL) throws -> Void = SnippetStore.defaultStartUbiquitousDownload,
        imageStager: ((URL, URL) throws -> Void)? = nil,
        afterMaterializationHook: (() -> Void)? = nil,
        progress: ((RelocationStage) -> Void)? = nil,
        completion: @escaping (RelocationResult) -> Void
    ) {
        relocationQueue.async { [weak self] in
            guard let self else { return }
            let result = self.performStagedCopyRelocation(
                to: .monolithicFile(self.localDefaultURL),
                expectsExistingLibrary: false,
                backupKind: .preStopSync,
                persistLocationPath: nil,
                cancellation: cancellation,
                materializationTimeout: materializationTimeout,
                materializationPollInterval: materializationPollInterval,
                imageStore: imageStore,
                richTextStore: richTextStore,
                startUbiquitousDownload: startUbiquitousDownload,
                imageStager: imageStager,
                afterMaterializationHook: afterMaterializationHook,
                progress: progress
            )
            DispatchQueue.main.async {
                completion(result)
            }
        }
    }

    // MARK: - Staged relocation coordinator

    private static func defaultStartUbiquitousDownload(_ url: URL) throws {
        try FileManager.default.startDownloadingUbiquitousItem(at: url)
    }

    private struct PreflightSnapshot {
        let sourceLocation: LibraryLocation
        let sourceDigest: FileDigest
        let sourceWasEvicted: Bool
    }

    private enum PreflightOutcome {
        case ready(PreflightSnapshot)
        case blocked(RelocationResult)
    }

    private enum MaterializationOutcome {
        case ready
        case cancelled
        case timedOut(pendingFiles: [String])
    }

    private enum RelocationWrite {
        case success(backupURL: URL?)
        case failure(String)
    }

    private func reportProgress(
        _ stage: RelocationStage,
        to handler: ((RelocationStage) -> Void)?
    ) {
        guard let handler else { return }
        if Thread.isMainThread {
            handler(stage)
        } else {
            DispatchQueue.main.async {
                handler(stage)
            }
        }
    }

    private func preflightHealthLocked() -> RelocationResult? {
        if let hard = hardFailure() {
            let reason: String
            if case .failed(let message) = hard {
                reason = message
            } else {
                reason = "The current library could not be read."
            }
            return RelocationResult(
                success: false,
                backupURL: nil,
                message: reason,
                activeLocation: fileURL,
                failureKind: .healthBlocked
            )
        }
        if blockedReason() == .blockedByNewerSchema {
            return RelocationResult(
                success: false,
                backupURL: nil,
                message: "The current library was created by a newer version of DevType and cannot be relocated.",
                activeLocation: fileURL,
                failureKind: .newerSchema
            )
        }
        let conflicts = pendingConflicts()
        let liveConflicts = conflicts.isEmpty ? unresolvedConflicts() : conflicts
        if !liveConflicts.isEmpty {
            return RelocationResult(
                success: false,
                backupURL: nil,
                message: "Resolve iCloud library conflicts before moving or stopping sync.",
                activeLocation: fileURL,
                failureKind: .unresolvedConflicts
            )
        }
        return nil
    }

    private func preflightCopyRelocation() -> PreflightOutcome {
        rmwLock.lock()
        defer { rmwLock.unlock() }
        if let blocked = preflightHealthLocked() {
            return .blocked(blocked)
        }
        let sourceLocation = libraryLocation
        let evicted = Self.isPotentiallyMaterializing(sourceLocation.storageURL)
        return .ready(PreflightSnapshot(
            sourceLocation: sourceLocation,
            sourceDigest: lastKnownDigest(),
            sourceWasEvicted: evicted
        ))
    }

    private func materializeURLs(
        _ urls: [URL],
        cancellation: RelocationCancellationToken?,
        timeout: TimeInterval,
        pollInterval: TimeInterval,
        startUbiquitousDownload: (URL) throws -> Void,
        progress: ((RelocationStage) -> Void)?
    ) -> MaterializationOutcome {
        guard !urls.isEmpty else { return .ready }
        if cancellation?.isCancelled == true { return .cancelled }

        let fm = FileManager.default
        var pending = urls.filter { !fm.fileExists(atPath: $0.path) }
        guard !pending.isEmpty else { return .ready }

        let total = pending.count
        reportProgress(.materializing(pendingCount: pending.count, totalCount: total), to: progress)

        for url in pending {
            if cancellation?.isCancelled == true { return .cancelled }
            do {
                try startUbiquitousDownload(url)
            } catch {
                DevTypeLog.store.error(
                    "[Store] startDownloadingUbiquitousItem failed during relocation \(DevTypeLog.errorMetadata(error), privacy: .public)"
                )
            }
        }

        let deadline = Date().addingTimeInterval(max(0, timeout))
        let sleepInterval = max(0.01, pollInterval)
        var lastReportedPending = pending.count

        while !pending.isEmpty {
            if cancellation?.isCancelled == true { return .cancelled }
            pending = pending.filter { !fm.fileExists(atPath: $0.path) }
            if pending.isEmpty { return .ready }
            if pending.count != lastReportedPending {
                lastReportedPending = pending.count
                reportProgress(.materializing(pendingCount: pending.count, totalCount: total), to: progress)
            }
            if Date() >= deadline {
                return .timedOut(pendingFiles: pending.map(\.lastPathComponent))
            }
            Thread.sleep(forTimeInterval: sleepInterval)
        }
        return .ready
    }

    private func performStagedCopyRelocation(
        to targetLocation: LibraryLocation,
        expectsExistingLibrary targetExpectsExisting: Bool,
        backupKind: LibraryBackupStore.Kind,
        persistLocationPath: String?,
        preserveSourcePreSaveAsBackup: Bool = false,
        cancellation: RelocationCancellationToken?,
        materializationTimeout: TimeInterval,
        materializationPollInterval: TimeInterval,
        imageStore: ImageAttachmentStore,
        richTextStore: RichTextDocumentStore = .shared,
        startUbiquitousDownload: (URL) throws -> Void,
        imageStager: ((URL, URL) throws -> Void)?,
        afterMaterializationHook: (() -> Void)?,
        progress: ((RelocationStage) -> Void)?
    ) -> RelocationResult {
        reportProgress(.preflight, to: progress)
        if cancellation?.isCancelled == true {
            return RelocationResult(
                success: false,
                backupURL: nil,
                message: "Library relocation was cancelled.",
                activeLocation: fileURL,
                failureKind: .cancelled
            )
        }

        let snapshot: PreflightSnapshot
        switch preflightCopyRelocation() {
        case .blocked(let failure):
            return failure
        case .ready(let preflight):
            snapshot = preflight
        }

        let sourceFileURL = snapshot.sourceLocation.storageURL
        let sourceImagesDir = snapshot.sourceLocation.imagesDirectory
        let targetImagesDir = targetLocation.imagesDirectory
        let sourceRichTextDir = snapshot.sourceLocation.richTextDirectory
        let targetRichTextDir = targetLocation.richTextDirectory

        var evictedItems: [URL] = []
        if snapshot.sourceWasEvicted {
            evictedItems.append(sourceFileURL)
        }
        evictedItems.append(contentsOf: imageStore.evictedImageURLs(in: sourceImagesDir))
        evictedItems.append(contentsOf: richTextStore.evictedPackageURLs(in: sourceRichTextDir))

        switch materializeURLs(
            evictedItems,
            cancellation: cancellation,
            timeout: materializationTimeout,
            pollInterval: materializationPollInterval,
            startUbiquitousDownload: startUbiquitousDownload,
            progress: progress
        ) {
        case .ready:
            break
        case .cancelled:
            return RelocationResult(
                success: false,
                backupURL: nil,
                message: "Library relocation was cancelled.",
                activeLocation: sourceFileURL,
                failureKind: .cancelled
            )
        case .timedOut(let pendingFiles):
            let summary = pendingFiles.joined(separator: ", ")
            return RelocationResult(
                success: false,
                backupURL: nil,
                message: "Timed out waiting for iCloud to download: \(summary)",
                activeLocation: sourceFileURL,
                failureKind: .materializationTimedOut(pendingFiles: pendingFiles)
            )
        }

        afterMaterializationHook?()

        if cancellation?.isCancelled == true {
            return RelocationResult(
                success: false,
                backupURL: nil,
                message: "Library relocation was cancelled.",
                activeLocation: sourceFileURL,
                failureKind: .cancelled
            )
        }

        // If the source library file was evicted at preflight and just materialized,
        // read and verify it off-lock before staging images or committing.
        var materializedGroups: [SnippetGroup]?
        var expectedDigest = snapshot.sourceDigest
        if snapshot.sourceWasEvicted {
            let loaded = Self.loadFrom(
                Location(libraryLocation: snapshot.sourceLocation, expectsExistingLibrary: true),
                backups: backups
            )
            if let hard = loaded.hardFailure {
                let reason: String
                if case .failed(let message) = hard {
                    reason = message
                } else {
                    reason = "The materialized library could not be read."
                }
                return RelocationResult(
                    success: false,
                    backupURL: nil,
                    message: reason,
                    activeLocation: sourceFileURL,
                    failureKind: .healthBlocked
                )
            }
            if loaded.blocked == .blockedByNewerSchema {
                return RelocationResult(
                    success: false,
                    backupURL: nil,
                    message: "The current library was created by a newer version of DevType and cannot be relocated.",
                    activeLocation: sourceFileURL,
                    failureKind: .newerSchema
                )
            }
            if !loaded.conflicts.isEmpty {
                return RelocationResult(
                    success: false,
                    backupURL: nil,
                    message: "Resolve iCloud library conflicts before moving or stopping sync.",
                    activeLocation: sourceFileURL,
                    failureKind: .unresolvedConflicts
                )
            }
            guard loaded.fileWasPresent, loaded.decodeSucceeded else {
                return RelocationResult(
                    success: false,
                    backupURL: nil,
                    message: "The library file did not finish downloading from iCloud.",
                    activeLocation: sourceFileURL,
                    failureKind: .materializationTimedOut(pendingFiles: [sourceFileURL.lastPathComponent])
                )
            }
            materializedGroups = loaded.groups
            expectedDigest = loaded.digest
        }

        if let packageURL = targetLocation.packageURL {
            do {
                try LibraryPackage.ensurePackageStructure(at: packageURL)
            } catch {
                return RelocationResult(
                    success: false,
                    backupURL: nil,
                    message: "Could not create library package: \(error.localizedDescription)",
                    activeLocation: sourceFileURL,
                    failureKind: .writeFailed
                )
            }
        }

        // Stage image copies before mutating DeviceStateKey.storeLocationPath or writing the target library.
        reportProgress(.stagingImages(copiedCount: 0, totalCount: 0), to: progress)
        let stagedImages = imageStore.stageImageMigrationWithRollback(
            from: sourceImagesDir,
            to: targetImagesDir,
            copyItem: imageStager
        )
        let imageResult = stagedImages.result
        let rollbackImages = stagedImages.rollback
        guard imageResult.succeeded else {
            let detail: String
            if let dirError = imageResult.directoryCreationError {
                detail = "Could not prepare target Images folder: \(dirError)"
            } else if imageResult.evictedCount > 0 {
                detail = "Some image attachments are still in iCloud and could not be downloaded: \(imageResult.failedFiles.joined(separator: ", "))"
            } else {
                detail = "Could not copy \(imageResult.failedCount) image attachment(s): \(imageResult.failedFiles.joined(separator: ", "))"
            }
            return RelocationResult(
                success: false,
                backupURL: nil,
                message: detail,
                activeLocation: sourceFileURL,
                failureKind: .imageMigrationFailed(imageResult),
                imageMigration: imageResult
            )
        }
        if imageResult.copiedCount > 0 {
            reportProgress(
                .stagingImages(copiedCount: imageResult.copiedCount, totalCount: imageResult.copiedCount),
                to: progress
            )
        }

        let stagedRTFD = richTextStore.stagePackageMigrationWithRollback(
            from: sourceRichTextDir,
            to: targetRichTextDir
        )
        let rtfdResult = stagedRTFD.result
        let rollbackRTFD = stagedRTFD.rollback
        guard rtfdResult.succeeded else {
            rollbackImages()
            let detail: String
            if let dirError = rtfdResult.directoryCreationError {
                detail = "Could not prepare target RichText folder: \(dirError)"
            } else if rtfdResult.evictedCount > 0 {
                detail = "Some rich-text attachments are still in iCloud and could not be downloaded: \(rtfdResult.failedPackages.joined(separator: ", "))"
            } else {
                detail = "Could not copy \(rtfdResult.failedCount) rich-text package(s): \(rtfdResult.failedPackages.joined(separator: ", "))"
            }
            return RelocationResult(
                success: false,
                backupURL: nil,
                message: detail,
                activeLocation: sourceFileURL,
                failureKind: .writeFailed,
                imageMigration: imageResult
            )
        }
        let rollbackStagedAssets: () -> Void = {
            rollbackRTFD()
            rollbackImages()
        }

        reportProgress(.committing, to: progress)
        return withRMWLock {
            if cancellation?.isCancelled == true {
                rollbackStagedAssets()
                return (
                    RelocationResult(
                        success: false,
                        backupURL: nil,
                        message: "Library relocation was cancelled.",
                        activeLocation: fileURL,
                        failureKind: .cancelled
                    ),
                    nil
                )
            }

            if let blocked = preflightHealthLocked() {
                rollbackStagedAssets()
                return (blocked, nil)
            }

            // Re-verify location and source digest under rmwLock to catch concurrent edits.
            guard libraryLocation == snapshot.sourceLocation else {
                rollbackStagedAssets()
                return (
                    RelocationResult(
                        success: false,
                        backupURL: nil,
                        message: "The library location changed while relocation was in progress.",
                        activeLocation: fileURL,
                        failureKind: .concurrentModification
                    ),
                    nil
                )
            }
            let liveDigest = Self.currentDigest(at: sourceFileURL)
            if snapshot.sourceWasEvicted {
                guard liveDigest == expectedDigest else {
                    rollbackStagedAssets()
                    return (
                        RelocationResult(
                            success: false,
                            backupURL: nil,
                            message: "The library changed while iCloud files were downloading. Try again.",
                            activeLocation: fileURL,
                            failureKind: .concurrentModification
                        ),
                        nil
                    )
                }
            } else {
                guard lastKnownDigest() == expectedDigest, liveDigest == expectedDigest else {
                    rollbackStagedAssets()
                    return (
                        RelocationResult(
                            success: false,
                            backupURL: nil,
                            message: "The library changed while relocation was in progress. Try again.",
                            activeLocation: fileURL,
                            failureKind: .concurrentModification
                        ),
                        nil
                    )
                }
            }

            let groupsToWrite: [SnippetGroup]
            if let materializedGroups {
                groupsToWrite = materializedGroups
            } else {
                lock.lock()
                groupsToWrite = _cachedGroups ?? loadGroupsUnlocked()
                lock.unlock()
            }

            switch replaceForRelocation(groups: groupsToWrite, at: targetLocation.storageURL, kind: backupKind) {
            case .failure(let message):
                rollbackStagedAssets()
                return (
                    RelocationResult(
                        success: false,
                        backupURL: nil,
                        message: message,
                        activeLocation: fileURL,
                        failureKind: .writeFailed
                    ),
                    nil
                )
            case .success(let targetBackup):
                var effectiveBackup = targetBackup
                if preserveSourcePreSaveAsBackup && effectiveBackup == nil {
                    do {
                        let sourceBytes = try Self.encodeLibrary(groupsToWrite)
                        effectiveBackup = try backups.backUp(sourceBytes, kind: .preSaveAs).url
                    } catch {
                        rollbackStagedAssets()
                        return (
                            RelocationResult(
                                success: false,
                                backupURL: nil,
                                message: "Could not back up the legacy library before migrating: \(error.localizedDescription)",
                                activeLocation: fileURL,
                                failureKind: .writeFailed
                            ),
                            nil
                        )
                    }
                }
                if let persistLocationPath {
                    deviceDefaults.set(persistLocationPath, forKey: DeviceStateKey.storeLocationPath)
                } else {
                    deviceDefaults.removeObject(forKey: DeviceStateKey.storeLocationPath)
                }
                return commitRelocationUnlocked(
                    to: Location(libraryLocation: targetLocation, expectsExistingLibrary: targetExpectsExisting),
                    backupURL: effectiveBackup,
                    message: nil,
                    imageStore: imageStore,
                    richTextStore: richTextStore,
                    imageMigration: imageResult,
                    migratePackageSidecars: true
                )
            }
        }
    }

    private func performStagedLinkRelocation(
        to rawTarget: URL,
        cancellation: RelocationCancellationToken?,
        materializationTimeout: TimeInterval,
        materializationPollInterval: TimeInterval,
        imageStore: ImageAttachmentStore,
        richTextStore: RichTextDocumentStore = .shared,
        startUbiquitousDownload: (URL) throws -> Void,
        progress: ((RelocationStage) -> Void)?
    ) -> RelocationResult {
        let targetLocation = LibraryLocation.resolve(from: rawTarget)
        let target = targetLocation.storageURL
        let persistedPath = targetLocation.persistedPath
        reportProgress(.preflight, to: progress)
        if cancellation?.isCancelled == true {
            return RelocationResult(
                success: false,
                backupURL: nil,
                message: "Library relocation was cancelled.",
                activeLocation: fileURL,
                failureKind: .cancelled
            )
        }

        if Self.isPotentiallyMaterializing(target) {
            switch materializeURLs(
                [target],
                cancellation: cancellation,
                timeout: materializationTimeout,
                pollInterval: materializationPollInterval,
                startUbiquitousDownload: startUbiquitousDownload,
                progress: progress
            ) {
            case .ready:
                break
            case .cancelled:
                return RelocationResult(
                    success: false,
                    backupURL: nil,
                    message: "Library relocation was cancelled.",
                    activeLocation: fileURL,
                    failureKind: .cancelled
                )
            case .timedOut(let pendingFiles):
                return RelocationResult(
                    success: false,
                    backupURL: nil,
                    message: "Timed out waiting for iCloud to download: \(pendingFiles.joined(separator: ", "))",
                    activeLocation: fileURL,
                    failureKind: .materializationTimedOut(pendingFiles: pendingFiles)
                )
            }
        }

        if cancellation?.isCancelled == true {
            return RelocationResult(
                success: false,
                backupURL: nil,
                message: "Library relocation was cancelled.",
                activeLocation: fileURL,
                failureKind: .cancelled
            )
        }

        // Preflight the target library off-lock so an unreadable or corrupted file fails closed
        // before DeviceStateKey.storeLocationPath or active store state is mutated.
        let targetLoaded = Self.loadFrom(
            Location(libraryLocation: targetLocation, expectsExistingLibrary: true),
            backups: backups
        )
        guard targetLoaded.fileWasPresent else {
            return RelocationResult(
                success: false,
                backupURL: nil,
                message: "The selected library file could not be found or downloaded.",
                activeLocation: fileURL,
                failureKind: .targetUnreadable
            )
        }
        if let hard = targetLoaded.hardFailure {
            let reason: String
            if case .failed(let message) = hard {
                reason = message
            } else {
                reason = "The selected library file is unreadable or corrupted."
            }
            return RelocationResult(
                success: false,
                backupURL: nil,
                message: reason,
                activeLocation: fileURL,
                failureKind: .targetUnreadable
            )
        }

        reportProgress(.committing, to: progress)
        return withRMWLock {
            if cancellation?.isCancelled == true {
                return (
                    RelocationResult(
                        success: false,
                        backupURL: nil,
                        message: "Library relocation was cancelled.",
                        activeLocation: fileURL,
                        failureKind: .cancelled
                    ),
                    nil
                )
            }

            var localBackup: URL?
            var message: String?
            do {
                lock.lock()
                let currentGroups = _cachedGroups ?? loadGroupsUnlocked()
                lock.unlock()
                localBackup = try backups.backUp(Self.encodeLibrary(currentGroups), kind: .localBeforeLink).url
            } catch {
                DevTypeLog.store.error(
                    "[Store] No local backup before linking \(DevTypeLog.errorMetadata(error), privacy: .public)"
                )
                // Shown verbatim in the success alert, so it is localized here.
                message = LocalizationManager.shared.s(
                    "prefs.snippets.library.done.noLocalBackup",
                    error.localizedDescription
                )
            }
            deviceDefaults.set(persistedPath, forKey: DeviceStateKey.storeLocationPath)
            return commitRelocationUnlocked(
                to: Location(libraryLocation: targetLocation, expectsExistingLibrary: true),
                backupURL: localBackup,
                message: message,
                imageStore: imageStore,
                richTextStore: richTextStore,
                imageMigration: nil,
                migratePackageSidecars: false
            )
        }
    }

    /// Writes `groups` over `target` through the canonical coordinated replace, with
    /// a required safety copy of anything non-empty or unreadable already there.
    private func replaceForRelocation(
        groups: [SnippetGroup],
        at target: URL,
        kind: LibraryBackupStore.Kind
    ) -> RelocationWrite {
        let raw: Data
        do {
            raw = try Self.encodeLibrary(groups)
        } catch {
            DevTypeLog.store.error(
                "[Store] Could not encode the library for relocation \(DevTypeLog.errorMetadata(error), privacy: .public)"
            )
            return .failure("Could not encode library.")
        }
        switch coordinatedReplace(at: target, with: raw, expecting: nil, backup: .required(kind)) {
        case .written(let backupURL, _):
            return .success(backupURL: backupURL)
        case .unchanged:
            return .success(backupURL: nil)
        case .backupFailed(let message), .failed(let message):
            return .failure(message)
        case .raceDetected:
            // Unreachable without an expected digest; refuse rather than assume.
            return .failure("The destination changed while it was being written.")
        }
    }

    /// Commits a verified location switch while `rmwLock` is held and returns listener
    /// delivery work to run after `rmwLock` is released.
    internal func commitRelocationUnlocked(
        to location: Location,
        backupURL: URL?,
        message: String?,
        imageStore: ImageAttachmentStore,
        richTextStore: RichTextDocumentStore = .shared,
        imageMigration: ImageAttachmentStore.ImageMigrationResult?,
        migratePackageSidecars: Bool
    ) -> (RelocationResult, (() -> Void)?) {
        watcher?.stop()
        let previousFile = fileURL
        let previousPackageURL = libraryLocation.packageURL
        libraryLocation = location.libraryLocation
        expectsExistingLibrary = location.expectsExistingLibrary
        // The hold follows the library. The load below then decides it: DevType's own Save As /
        // Stop Syncing write keeps it; linking to a library DevType did not write lifts it.
        moveCleanupHoldRecord(from: previousFile)
        Self.setActiveLibraryDirectory(libraryLocation.rootDirectory)
        lock.lock()
        _cachedGroups = nil
        lock.unlock()
        // §0.3: a relocation is a fresh start; do not carry a previous file's
        // read failure over to the new location.
        saveBlockLock.lock()
        _hardFailure = nil
        _saveBlocked = nil
        saveBlockLock.unlock()

        lock.lock()
        // Only a library actually decoded from the new location may become the cache. A blank
        // target has no hard failure but is not an empty library (#237): leave the cache nil.
        let (groups, trustworthy) = loadGroupsUnlockedReportingTrust()
        if trustworthy && hardFailure() == nil {
            _cachedGroups = groups
        }
        let snippetListeners = listeners
        let groupListenersCopy = groupListeners
        lock.unlock()

        // §3.7: images and RTFD packages were already staged before commit (or live beside the linked library).
        // Switch the active directories without duplicating the migration pass.
        imageStore.adoptLibraryLocation(libraryLocation, migratingFrom: nil, migrate: false)
        richTextStore.adoptLibraryLocation(libraryLocation, migratingFrom: nil, migrate: false)
        if let previousPackageURL {
            SecretSyncVault.lock(packageURL: previousPackageURL)
        }
        // Only a `.devtype` package carries the mute list, preferences, and delivery rules. Any other
        // target (a loose synced `.json`, a per-group directory, or the local default) leaves them in
        // Application Support.
        if let packageURL = libraryLocation.packageURL {
            muteStore.adoptLibraryDirectory(packageURL, migrateExisting: migratePackageSidecars)
            preferencesStore.adoptLibraryDirectory(packageURL, migrateExisting: migratePackageSidecars)
            injectionPolicyStore.adoptLibraryDirectory(packageURL, migrateExisting: migratePackageSidecars)
        } else {
            muteStore.releaseLibraryPackage()
            preferencesStore.releaseLibraryPackage()
            injectionPolicyStore.releaseLibraryPackage()
        }
        let hasLockedSecretSyncVault: Bool
        if let newPackageURL = libraryLocation.packageURL,
           SecretSyncVault.hasSyncVault(in: newPackageURL),
           !SecretSyncVault.isUnlocked(for: newPackageURL) {
            hasLockedSecretSyncVault = true
        } else {
            hasLockedSecretSyncVault = false
        }
        if libraryLocation.packageURL != nil, trustworthy, hardFailure() == nil {
            imageStore.prefetchReferencedImages(in: groups)
            richTextStore.prefetchReferencedPackages(in: groups)
        }

        watcher = watcherFactory(fileURL)
        startWatching()

        let flat = groups.flatMap(\.snippets)
        let notify: () -> Void = {
            for listener in snippetListeners.values { listener(flat) }
            for listener in groupListenersCopy.values { listener(groups) }
        }
        let result = RelocationResult(
            success: true,
            backupURL: backupURL,
            message: message,
            activeLocation: fileURL,
            failureKind: nil,
            imageMigration: imageMigration,
            hasLockedSecretSyncVault: hasLockedSecretSyncVault
        )
        return (result, notify)
    }
}
