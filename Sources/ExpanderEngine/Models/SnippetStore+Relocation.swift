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

    private static func packageLocation(
        forDirectory directory: URL,
        layout: LibraryLocation.PackageLayout = .monolithicFile
    ) -> LibraryLocation {
        let packageURL = LibraryPackage.isPackageURL(directory)
            ? directory
            : LibraryPackage.packageURL(in: directory)
        return .package(packageURL: packageURL, layout: layout)
    }

    /// Writes the library as a `.devtype` package inside `directory` and switches to it. A library
    /// already there — often another Mac's, in a shared folder — is kept as a `pre-save-as` backup
    /// first; if it cannot be kept, it is not replaced and the store stays where it was.
    /// Synchronous: polls for iCloud materialization with `Thread.sleep` for up to
    /// `ubiquitousDownloadTimeout` on the calling thread. Internal so only tests and in-module
    /// callers on a background queue can reach it; the app uses the `…Async` variant. Never call
    /// it on the main thread.
    @discardableResult
    func saveSnippetsAs(
        toDirectory directory: URL,
        layout: LibraryLocation.PackageLayout = .monolithicFile
    ) -> RelocationResult {
        let targetLocation = Self.packageLocation(forDirectory: directory, layout: layout)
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

    /// Asynchronous counterpart to `saveSnippetsAs(toDirectory:layout:)` that runs preflight,
    /// iCloud materialization, image staging, and commit off the main thread.
    public func saveSnippetsAsAsync(
        toDirectory directory: URL,
        layout: LibraryLocation.PackageLayout = .monolithicFile,
        cancellation: RelocationCancellationToken? = nil,
        materializationTimeout: TimeInterval = SnippetStore.relocationMaterializationTimeout,
        progress: ((RelocationStage) -> Void)? = nil,
        completion: @escaping (RelocationResult) -> Void
    ) {
        saveSnippetsAsAsync(
            toDirectory: directory,
            layout: layout,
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
        layout: LibraryLocation.PackageLayout = .monolithicFile,
        cancellation: RelocationCancellationToken? = nil,
        materializationTimeout: TimeInterval = SnippetStore.relocationMaterializationTimeout,
        materializationPollInterval: TimeInterval = 0.05,
        imageStore: ImageAttachmentStore = .shared,
        richTextStore: RichTextDocumentStore = .shared,
        startUbiquitousDownload: @escaping (URL) throws -> Void = SnippetStore.defaultStartUbiquitousDownload,
        imageStager: ((URL, URL) throws -> Void)? = nil,
        afterMaterializationHook: (() -> Void)? = nil,
        beforeCommitHook: (() -> Void)? = nil,
        progress: ((RelocationStage) -> Void)? = nil,
        completion: @escaping (RelocationResult) -> Void
    ) {
        let targetLocation = Self.packageLocation(forDirectory: directory, layout: layout)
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
                beforeCommitHook: beforeCommitHook,
                progress: progress
            )
            DispatchQueue.main.async {
                completion(result)
            }
        }
    }

    /// Converts an active `.devtype` package in place between single-file (`snippets.json`) and
    /// per-group (`manifest.json` + `groups/*.json`) layouts. Always takes a `pre-migration` backup
    /// first, verifies the written layout, removes the old layout files so both never coexist, and
    /// preserves `Images/` and all package sidecars (`muted-apps.json`, `preferences.json`,
    /// `injection-policies.json`, `secrets.syncvault`) in place.
    @discardableResult
    func convertPackageLayout(
        to targetLayout: LibraryLocation.PackageLayout,
        imageStore: ImageAttachmentStore = .shared
    ) -> RelocationResult {
        withRMWLock {
            guard case .package(let packageURL, let currentLayout) = libraryLocation else {
                return (
                    RelocationResult(
                        success: false,
                        backupURL: nil,
                        message: "Only .devtype packages support in-place layout conversion.",
                        activeLocation: fileURL,
                        failureKind: .writeFailed
                    ),
                    nil
                )
            }
            if currentLayout == targetLayout {
                return (
                    RelocationResult(
                        success: true,
                        backupURL: nil,
                        message: nil,
                        activeLocation: fileURL,
                        failureKind: nil
                    ),
                    nil
                )
            }
            if let blocked = preflightHealthLocked() {
                return (blocked, nil)
            }

            lock.lock()
            let cachedGroups = _cachedGroups
            let currentGroups = cachedGroups ?? loadGroupsUnlocked()
            lock.unlock()

            // A per-group package is converted from what is on disk, never from the cache: the
            // backup and the new `snippets.json` must hold the library the files hold. If disk and
            // cache disagree (a sync landed, a file is unreadable) the user has not seen that
            // library yet, so refuse rather than pick one silently.
            var sourceGroups = currentGroups
            if currentLayout == .perGroup {
                let onDisk = LibraryDirectoryFormat.readDirectory(at: packageURL)
                guard let diskDocument = onDisk.document, !onDisk.hasPartialOrUnreadableFiles else {
                    return (
                        RelocationResult(
                            success: false,
                            backupURL: nil,
                            message: "The per-group library could not be read completely, so its layout was not changed.",
                            activeLocation: fileURL,
                            failureKind: .writeFailed
                        ),
                        nil
                    )
                }
                if let cachedGroups,
                   Self.sanitizeGroups(diskDocument.transactionGroups) != Self.sanitizeGroups(cachedGroups) {
                    return (
                        RelocationResult(
                            success: false,
                            backupURL: nil,
                            message: "The library changed on disk since it was loaded. Reload it, then change the layout.",
                            activeLocation: fileURL,
                            failureKind: .writeFailed
                        ),
                        nil
                    )
                }
                sourceGroups = diskDocument.transactionGroups
            }
            let sanitized = Self.sanitizeGroups(sourceGroups)
            let document = SnippetDocument(groups: sanitized)

            // 1. Always take a required `pre-migration` backup before modifying the package.
            let backupURL: URL?
            do {
                switch currentLayout {
                case .monolithicFile:
                    let snippetsURL = LibraryPackage.snippetsFileURL(in: packageURL)
                    let rawBytes = FileManager.default.fileExists(atPath: snippetsURL.path)
                        ? try Self.coordinatedRead(at: snippetsURL)
                        : nil
                    if let rawBytes, !rawBytes.isEmpty {
                        backupURL = try backups.preserve(fileAt: snippetsURL, bytes: rawBytes, kind: .preMigration)?.url
                    } else {
                        let encoded = try Self.encodeLibrary(sanitized)
                        backupURL = try backups.backUp(encoded, kind: .preMigration).url
                    }
                case .perGroup:
                    let encoded = try Self.encodeLibrary(sanitized)
                    backupURL = try backups.backUp(encoded, kind: .preMigration).url
                }
            } catch {
                return (
                    RelocationResult(
                        success: false,
                        backupURL: nil,
                        message: "Could not create pre-migration backup: \(error.localizedDescription)",
                        activeLocation: fileURL,
                        failureKind: .writeFailed
                    ),
                    nil
                )
            }

            guard let backupURL else {
                return (
                    RelocationResult(
                        success: false,
                        backupURL: nil,
                        message: "Pre-migration backup was not created.",
                        activeLocation: fileURL,
                        failureKind: .writeFailed
                    ),
                    nil
                )
            }

            // 2. Write and verify the target layout inside the package, then remove the old layout
            //    files so `snippets.json` and `manifest.json` never coexist as competing sources.
            let targetLocation = LibraryLocation.package(packageURL: packageURL, layout: targetLayout)
            var coordinationError: NSError?
            var conversionError: String?
            let coordinator = NSFileCoordinator(filePresenter: nil)
            coordinator.coordinate(
                writingItemAt: packageURL,
                options: [.forReplacing],
                error: &coordinationError
            ) { actualPackageURL in
                let fm = FileManager.default
                switch targetLayout {
                case .perGroup:
                    do {
                        let writeResult = try LibraryDirectoryFormat.writeDirectory(
                            at: actualPackageURL,
                            document: document
                        )
                        guard LibraryDirectoryFormat.verifyDirectory(
                            at: actualPackageURL,
                            expected: document,
                            coordinated: false
                        ) else {
                            Self.removePerGroupLayoutFiles(in: actualPackageURL)
                            conversionError = "Per-group package verification failed; snippets.json was left untouched."
                            return
                        }
                        let snippetsURL = LibraryPackage.snippetsFileURL(in: actualPackageURL)
                        if fm.fileExists(atPath: snippetsURL.path) {
                            do {
                                try fm.removeItem(at: snippetsURL)
                            } catch {
                                Self.removePerGroupLayoutFiles(in: actualPackageURL)
                                conversionError = "Could not remove legacy snippets.json after conversion: \(error.localizedDescription)"
                                return
                            }
                        }
                        if case .sha(let compositeHex) = writeResult.compositeDigest {
                            self.noteOwnLibraryDigest(compositeHex, at: actualPackageURL)
                        }
                    } catch {
                        Self.removePerGroupLayoutFiles(in: actualPackageURL)
                        conversionError = "Could not write per-group package layout: \(error.localizedDescription)"
                    }

                case .monolithicFile:
                    let snippetsURL = LibraryPackage.snippetsFileURL(in: actualPackageURL)
                    let snippetsExistedBefore = fm.fileExists(atPath: snippetsURL.path)
                    do {
                        let encoded = try Self.encodeLibrary(sanitized)
                        // A single-file library over the read bound could never be read back:
                        // refuse before `snippets.json` is created or replaced.
                        try Self.requireWithinReadBound(encoded)
                        try encoded.write(to: snippetsURL, options: .atomic)
                        let readBack = try Self.uncoordinatedBoundedRead(at: snippetsURL)
                        let decoded = try Self.decodeDocument(from: readBack)
                        guard decoded.groups == document.groups, decoded.secrets == document.secrets else {
                            if !snippetsExistedBefore { try? fm.removeItem(at: snippetsURL) }
                            conversionError = "Single-file package verification failed; per-group files were left untouched."
                            return
                        }
                        do {
                            try Self.removePerGroupLayoutFilesThrowing(in: actualPackageURL)
                        } catch {
                            if !snippetsExistedBefore { try? fm.removeItem(at: snippetsURL) }
                            conversionError = "Could not remove per-group files after conversion: \(error.localizedDescription)"
                            return
                        }
                        self.noteOwnLibraryWrite(encoded, at: snippetsURL)
                    } catch {
                        if !snippetsExistedBefore { try? fm.removeItem(at: snippetsURL) }
                        conversionError = "Could not write single-file package layout: \(error.localizedDescription)"
                    }
                }
            }

            if let coordinationError {
                return (
                    RelocationResult(
                        success: false,
                        backupURL: backupURL,
                        message: coordinationError.localizedDescription,
                        activeLocation: fileURL,
                        failureKind: .writeFailed
                    ),
                    nil
                )
            }
            if let conversionError {
                return (
                    RelocationResult(
                        success: false,
                        backupURL: backupURL,
                        message: conversionError,
                        activeLocation: fileURL,
                        failureKind: .writeFailed
                    ),
                    nil
                )
            }

            if expectsExistingLibrary {
                deviceDefaults.set(targetLocation.persistedPath, forKey: DeviceStateKey.storeLocationPath)
            }
            return commitRelocationUnlocked(
                to: Location(libraryLocation: targetLocation, expectsExistingLibrary: expectsExistingLibrary),
                backupURL: backupURL,
                message: nil,
                imageStore: imageStore,
                imageMigration: nil,
                migratePackageSidecars: false
            )
        }
    }

    /// Asynchronous counterpart to `convertPackageLayout(to:)` that runs on `relocationQueue`
    /// and delivers progress and completion on the main thread.
    public func convertPackageLayoutAsync(
        to targetLayout: LibraryLocation.PackageLayout,
        cancellation: RelocationCancellationToken? = nil,
        progress: ((RelocationStage) -> Void)? = nil,
        completion: @escaping (RelocationResult) -> Void
    ) {
        relocationQueue.async { [weak self] in
            guard let self else { return }
            self.reportProgress(.preflight, to: progress)
            if cancellation?.isCancelled == true {
                let cancelled = RelocationResult(
                    success: false,
                    backupURL: nil,
                    message: "Library conversion was cancelled.",
                    activeLocation: self.fileURL,
                    failureKind: .cancelled
                )
                DispatchQueue.main.async { completion(cancelled) }
                return
            }
            self.reportProgress(.committing, to: progress)
            let result = self.convertPackageLayout(to: targetLayout)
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

    private enum SecretSyncVaultStageOutcome {
        /// `rollback` puts the destination vault back and returns the failure when it could not.
        case staged(
            migrated: Bool,
            removedStale: Bool,
            stagedDigest: Data?,
            rollback: () -> SecretSyncVaultRestoreFailure?
        )
        case failed(message: String, failureKind: RelocationFailureKind)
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
        beforeCommitHook: (() -> Void)? = nil,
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
        let sourcePackageURL = snapshot.sourceLocation.packageURL
        let targetPackageURL = targetLocation.packageURL
        let shouldStageSecretSyncVault: Bool
        if let targetPackageURL {
            shouldStageSecretSyncVault =
                sourcePackageURL?.standardizedFileURL != targetPackageURL.standardizedFileURL
        } else {
            shouldStageSecretSyncVault = false
        }

        var evictedItems: [URL] = []
        if snapshot.sourceWasEvicted {
            evictedItems.append(sourceFileURL)
        }
        evictedItems.append(contentsOf: imageStore.evictedImageURLs(in: sourceImagesDir))
        evictedItems.append(contentsOf: richTextStore.evictedPackageURLs(in: sourceRichTextDir))
        if shouldStageSecretSyncVault,
           let sourcePackageURL,
           SecretSyncVault.hasEvictedPlaceholder(in: sourcePackageURL) {
            evictedItems.append(SecretSyncVault.vaultURL(in: sourcePackageURL))
        }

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
            to: targetRichTextDir,
            referencedPackageNames: RichTextDocumentStore.referencedPackageNames(in: materializedGroups ?? {
                lock.lock()
                defer { lock.unlock() }
                return _cachedGroups ?? loadGroupsUnlocked()
            }())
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
        var rollbackVault: () -> SecretSyncVaultRestoreFailure? = { nil }
        var migratedSecretSyncVault = false
        var removedStaleSecretSyncVault = false
        var stagedSecretSyncVaultDigest: Data?
        if shouldStageSecretSyncVault, let targetPackageURL {
            switch stageSecretSyncVaultMigrationWithRollback(
                from: sourcePackageURL,
                to: targetPackageURL,
                backupKind: backupKind
            ) {
            case .staged(let migrated, let removedStale, let stagedDigest, let rollback):
                migratedSecretSyncVault = migrated
                removedStaleSecretSyncVault = removedStale
                stagedSecretSyncVaultDigest = stagedDigest
                rollbackVault = rollback
            case .failed(let message, let failureKind):
                rollbackRTFD()
                rollbackImages()
                return RelocationResult(
                    success: false,
                    backupURL: nil,
                    message: message,
                    activeLocation: sourceFileURL,
                    failureKind: failureKind,
                    imageMigration: imageResult
                )
            }
        }
        // Every staged asset is rolled back even when the vault restore fails; that failure is
        // returned so each failed result below can carry it to the caller.
        let rollbackStagedAssets: () -> SecretSyncVaultRestoreFailure? = {
            let vaultRestoreFailure = rollbackVault()
            rollbackRTFD()
            rollbackImages()
            return vaultRestoreFailure
        }

        beforeCommitHook?()

        reportProgress(.committing, to: progress)
        return withRMWLock {
            if cancellation?.isCancelled == true {
                let vaultRestoreFailure = rollbackStagedAssets()
                return (
                    RelocationResult(
                        success: false,
                        backupURL: nil,
                        message: "Library relocation was cancelled.",
                        activeLocation: fileURL,
                        failureKind: .cancelled,
                        secretSyncVaultRestoreFailure: vaultRestoreFailure
                    ),
                    nil
                )
            }

            if let blocked = preflightHealthLocked() {
                let vaultRestoreFailure = rollbackStagedAssets()
                return (blocked.attachingSecretSyncVaultRestoreFailure(vaultRestoreFailure), nil)
            }

            // Re-verify location and source digest under rmwLock to catch concurrent edits.
            guard libraryLocation == snapshot.sourceLocation else {
                let vaultRestoreFailure = rollbackStagedAssets()
                return (
                    RelocationResult(
                        success: false,
                        backupURL: nil,
                        message: "The library location changed while relocation was in progress.",
                        activeLocation: fileURL,
                        failureKind: .concurrentModification,
                        secretSyncVaultRestoreFailure: vaultRestoreFailure
                    ),
                    nil
                )
            }
            let liveDigest = Self.currentDigest(at: sourceFileURL)
            if snapshot.sourceWasEvicted {
                guard liveDigest == expectedDigest else {
                    let vaultRestoreFailure = rollbackStagedAssets()
                    return (
                        RelocationResult(
                            success: false,
                            backupURL: nil,
                            message: "The library changed while iCloud files were downloading. Try again.",
                            activeLocation: fileURL,
                            failureKind: .concurrentModification,
                            secretSyncVaultRestoreFailure: vaultRestoreFailure
                        ),
                        nil
                    )
                }
            } else {
                guard lastKnownDigest() == expectedDigest, liveDigest == expectedDigest else {
                    let vaultRestoreFailure = rollbackStagedAssets()
                    return (
                        RelocationResult(
                            success: false,
                            backupURL: nil,
                            message: "The library changed while relocation was in progress. Try again.",
                            activeLocation: fileURL,
                            failureKind: .concurrentModification,
                            secretSyncVaultRestoreFailure: vaultRestoreFailure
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

            switch replaceForRelocation(groups: groupsToWrite, at: targetLocation, kind: backupKind) {
            case .failure(let message):
                let vaultRestoreFailure = rollbackStagedAssets()
                return (
                    RelocationResult(
                        success: false,
                        backupURL: nil,
                        message: message,
                        activeLocation: fileURL,
                        failureKind: .writeFailed,
                        secretSyncVaultRestoreFailure: vaultRestoreFailure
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
                        let vaultRestoreFailure = rollbackStagedAssets()
                        return (
                            RelocationResult(
                                success: false,
                                backupURL: nil,
                                message: "Could not back up the legacy library before migrating: \(error.localizedDescription)",
                                activeLocation: fileURL,
                                failureKind: .writeFailed,
                                secretSyncVaultRestoreFailure: vaultRestoreFailure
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
                    migratePackageSidecars: true,
                    stagedSecretSyncVaultDigest: stagedSecretSyncVaultDigest,
                    migratedSecretSyncVault: migratedSecretSyncVault,
                    removedStaleSecretSyncVault: removedStaleSecretSyncVault
                )
            }
        }
    }

    private func stageSecretSyncVaultMigrationWithRollback(
        from sourcePackageURL: URL?,
        to targetPackageURL: URL,
        backupKind: LibraryBackupStore.Kind
    ) -> SecretSyncVaultStageOutcome {
        let sourceVaultBytes: Data?
        if let sourcePackageURL {
            if SecretSyncVault.hasSyncVault(in: sourcePackageURL) {
                do {
                    sourceVaultBytes = try SecretSyncVault.readEncryptedVault(in: sourcePackageURL)
                } catch {
                    DevTypeLog.store.error(
                        "[Store] Could not read source secret sync vault for relocation \(DevTypeLog.errorMetadata(error), privacy: .public)"
                    )
                    return .failed(
                        message: "Could not read encrypted secret sync vault from the current library.",
                        failureKind: .writeFailed
                    )
                }
            } else if SecretSyncVault.hasEvictedPlaceholder(in: sourcePackageURL) {
                return .failed(
                    message: "The encrypted secret sync vault is still in iCloud and could not be downloaded.",
                    failureKind: .materializationTimedOut(pendingFiles: [SecretSyncVault.fileName])
                )
            } else {
                sourceVaultBytes = nil
            }
        } else {
            sourceVaultBytes = nil
        }

        let targetHadVault = SecretSyncVault.hasSyncVault(in: targetPackageURL)
        if sourceVaultBytes == nil && !targetHadVault {
            return .staged(migrated: false, removedStale: false, stagedDigest: nil, rollback: { nil })
        }

        let targetVaultURL = SecretSyncVault.vaultURL(in: targetPackageURL)
        var existingTargetBytes: Data?
        var vaultBackupURL: URL?
        if targetHadVault {
            existingTargetBytes = try? SecretSyncVault.readEncryptedVault(in: targetPackageURL)
            do {
                vaultBackupURL = try backups.backUpSecretSyncVault(
                    at: targetVaultURL,
                    bytes: existingTargetBytes,
                    kind: backupKind
                )
            } catch {
                return .failed(
                    message: "The existing secret sync vault was not replaced because a backup of it could not be saved: \(error.localizedDescription)",
                    failureKind: .writeFailed
                )
            }
        }

        // Puts the destination vault back through the same coordinated, atomic writer the move
        // used. The backup is discarded only once that worked; on failure it is kept, the
        // destination is locked so no session trusts what is now there, and the caller is told.
        let restoreTargetVault: () -> SecretSyncVaultRestoreFailure? = { [backups] in
            do {
                if let vaultBackupURL {
                    let previousBytes = try existingTargetBytes ?? LibraryPackage.coordinatedReadMember(
                        at: vaultBackupURL,
                        maxBytes: SecretSyncVault.maximumVaultBytes
                    )
                    try SecretSyncVault.writeEncryptedVault(previousBytes, in: targetPackageURL)
                } else {
                    try SecretSyncVault.removeVaultFile(in: targetPackageURL)
                }
            } catch {
                SecretSyncVault.lock(packageURL: targetPackageURL)
                DevTypeLog.store.error(
                    "[Store] Could not restore the destination secret sync vault after a failed relocation; kept backup=\(vaultBackupURL?.lastPathComponent ?? "none", privacy: .public) \(DevTypeLog.errorMetadata(error), privacy: .public)"
                )
                return SecretSyncVaultRestoreFailure(vaultURL: targetVaultURL, backupURL: vaultBackupURL)
            }
            if let vaultBackupURL {
                backups.discard(vaultBackupURL)
            }
            return nil
        }

        if let sourceVaultBytes {
            do {
                try SecretSyncVault.writeEncryptedVault(sourceVaultBytes, in: targetPackageURL)
            } catch {
                // The atomic write left the destination vault as it was, so its backup is spare.
                if let vaultBackupURL {
                    backups.discard(vaultBackupURL)
                }
                DevTypeLog.store.error(
                    "[Store] Could not stage secret sync vault at destination \(DevTypeLog.errorMetadata(error), privacy: .public)"
                )
                return .failed(
                    message: "Could not copy encrypted secret sync vault to the new location.",
                    failureKind: .writeFailed
                )
            }
            return .staged(
                migrated: true,
                removedStale: false,
                stagedDigest: SecretSyncVault.sha256Digest(of: sourceVaultBytes),
                rollback: restoreTargetVault
            )
        }

        do {
            try SecretSyncVault.removeVaultFile(in: targetPackageURL)
        } catch {
            // The stale vault is still in place, so its backup is spare.
            if let vaultBackupURL {
                backups.discard(vaultBackupURL)
            }
            DevTypeLog.store.error(
                "[Store] Could not remove stale destination secret sync vault \(DevTypeLog.errorMetadata(error), privacy: .public)"
            )
            return .failed(
                message: "Could not remove the previous secret sync vault at the destination.",
                failureKind: .writeFailed
            )
        }
        return .staged(migrated: false, removedStale: true, stagedDigest: nil, rollback: restoreTargetVault)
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

    /// Writes `groups` over `targetLocation` through the canonical coordinated replace (or
    /// coordinated per-group directory write), with a required safety copy of anything non-empty
    /// or unreadable already there. Ensures `.devtype` packages never retain both `snippets.json`
    /// and `manifest.json` after replacement.
    private func replaceForRelocation(
        groups: [SnippetGroup],
        at targetLocation: LibraryLocation,
        kind: LibraryBackupStore.Kind
    ) -> RelocationWrite {
        if targetLocation.isDirectory {
            return replaceDirectoryForRelocation(
                groups: groups,
                at: targetLocation,
                kind: kind
            )
        }

        let target = targetLocation.storageURL
        let raw: Data
        do {
            raw = try Self.encodeLibrary(groups)
        } catch {
            DevTypeLog.store.error(
                "[Store] Could not encode the library for relocation \(DevTypeLog.errorMetadata(error), privacy: .public)"
            )
            return .failure("Could not encode library.")
        }

        // If replacing an existing per-group `.devtype` package with a monolithic one, preserve a
        // safety backup of the existing per-group library first before writing `snippets.json`.
        var priorPerGroupBackup: URL?
        if let packageURL = targetLocation.packageURL,
           LibraryDirectoryFormat.hasPerGroupMarkers(at: packageURL) {
            let existingRead = LibraryDirectoryFormat.readDirectory(at: packageURL)
            if existingRead.directoryWasPresent {
                do {
                    if let existingDoc = existingRead.document {
                        let existingBytes = try Self.encodeLibrary(existingDoc.transactionGroups)
                        priorPerGroupBackup = try backups.backUp(existingBytes, kind: kind).url
                    } else {
                        priorPerGroupBackup = try backups.preserve(fileAt: packageURL, bytes: nil, kind: kind)?.url
                    }
                } catch {
                    return .failure(
                        "The existing library was not replaced because a backup of it could not be saved: \(error.localizedDescription)"
                    )
                }
            }
        }

        switch coordinatedReplace(at: target, with: raw, expecting: nil, backup: .required(kind)) {
        case .written(let backupURL, _):
            if let packageURL = targetLocation.packageURL {
                Self.removePerGroupLayoutFiles(in: packageURL)
            }
            return .success(backupURL: backupURL ?? priorPerGroupBackup)
        case .unchanged:
            if let packageURL = targetLocation.packageURL {
                Self.removePerGroupLayoutFiles(in: packageURL)
            }
            return .success(backupURL: priorPerGroupBackup)
        case .backupFailed(let message), .failed(let message):
            return .failure(message)
        case .tooLarge(let oversized):
            return .failure(oversized.localizedDescription)
        case .raceDetected:
            // Unreachable without an expected digest; refuse rather than assume.
            return .failure("The destination changed while it was being written.")
        }
    }

    private func replaceDirectoryForRelocation(
        groups: [SnippetGroup],
        at targetLocation: LibraryLocation,
        kind: LibraryBackupStore.Kind
    ) -> RelocationWrite {
        let targetRoot = targetLocation.storageURL
        let sanitized = Self.sanitizeGroups(groups)
        let document = SnippetDocument(groups: sanitized)

        var coordinationError: NSError?
        var outcome: RelocationWrite = .failure("File coordination did not run")
        let coordinator = NSFileCoordinator(filePresenter: nil)
        coordinator.coordinate(
            writingItemAt: targetRoot,
            options: [.forReplacing],
            error: &coordinationError
        ) { actualRoot in
            let fm = FileManager.default
            var backupURL: URL?

            // Back up any existing library (either monolithic `snippets.json` or per-group files).
            let existingSnippetsURL = targetLocation.isPackage
                ? LibraryPackage.snippetsFileURL(in: actualRoot)
                : nil
            if let existingSnippetsURL, fm.fileExists(atPath: existingSnippetsURL.path) {
                do {
                    // Bounded: an over-bound file is preserved by link, not read whole.
                    let onDisk = try? Self.uncoordinatedBoundedRead(at: existingSnippetsURL)
                    let preserved = try self.backups.preserve(
                        fileAt: existingSnippetsURL,
                        bytes: onDisk,
                        kind: kind
                    )
                    backupURL = preserved?.url
                } catch {
                    outcome = .failure(
                        "The existing library was not replaced because a backup of it could not be saved: \(error.localizedDescription)"
                    )
                    return
                }
            } else if LibraryDirectoryFormat.hasPerGroupMarkers(at: actualRoot) {
                let existingRead = LibraryDirectoryFormat.readDirectory(at: actualRoot, coordinated: false)
                if existingRead.directoryWasPresent {
                    do {
                        if let existingDoc = existingRead.document {
                            let existingBytes = try Self.encodeLibrary(existingDoc.transactionGroups)
                            let copy = try self.backups.backUp(existingBytes, kind: kind)
                            backupURL = copy.url
                            if copy.created, kind.isCappedSafety {
                                self.backups.schedulePrune()
                            }
                        } else {
                            let preserved = try self.backups.preserve(fileAt: actualRoot, bytes: nil, kind: kind)
                            backupURL = preserved?.url
                        }
                    } catch {
                        outcome = .failure(
                            "The existing library was not replaced because a backup of it could not be saved: \(error.localizedDescription)"
                        )
                        return
                    }
                }
            }

            do {
                let writeResult = try LibraryDirectoryFormat.writeDirectory(at: actualRoot, document: document)
                guard LibraryDirectoryFormat.verifyDirectory(
                    at: actualRoot,
                    expected: document,
                    coordinated: false
                ) else {
                    outcome = .failure("Could not verify written per-group library.")
                    return
                }
                if let existingSnippetsURL, fm.fileExists(atPath: existingSnippetsURL.path) {
                    try fm.removeItem(at: existingSnippetsURL)
                }
                if case .sha(let compositeHex) = writeResult.compositeDigest {
                    self.noteOwnLibraryDigest(compositeHex, at: actualRoot)
                }
                outcome = .success(backupURL: backupURL)
            } catch {
                DevTypeLog.store.error(
                    "[Store] Failed to write per-group library for relocation \(DevTypeLog.errorMetadata(error), privacy: .public)"
                )
                outcome = .failure(error.localizedDescription)
            }
        }
        if let coordinationError {
            return .failure(coordinationError.localizedDescription)
        }
        return outcome
    }

    private static func removePerGroupLayoutFiles(in root: URL) {
        try? removePerGroupLayoutFilesThrowing(in: root)
    }

    /// Retires the per-group files after `snippets.json` was written and verified. `manifest.json`
    /// is unlinked first: from that instant `LibraryLocation.packageLayout` reads the package as
    /// single-file, so a crash part-way leaves a complete `snippets.json` in charge. It throws only
    /// while the manifest is still there. After that the rest are inert copies, and throwing would
    /// make a conversion roll back the `snippets.json` that is now the library.
    static func removePerGroupLayoutFilesThrowing(in root: URL) throws {
        let fm = FileManager.default
        let manifest = LibraryDirectoryFormat.manifestURL(in: root)
        if fm.fileExists(atPath: manifest.path) {
            try fm.removeItem(at: manifest)
        }
        let leftovers = [
            LibraryDirectoryFormat.secretsURL(in: root),
            LibraryDirectoryFormat.groupsDirectoryURL(in: root)
        ]
        for url in leftovers where fm.fileExists(atPath: url.path) {
            do {
                try fm.removeItem(at: url)
            } catch {
                DevTypeLog.store.error(
                    "[Store] Left a retired per-group file behind \(DevTypeLog.errorMetadata(error), privacy: .public)"
                )
            }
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
        migratePackageSidecars: Bool,
        stagedSecretSyncVaultDigest: Data? = nil,
        migratedSecretSyncVault: Bool = false,
        removedStaleSecretSyncVault: Bool = false
    ) -> (RelocationResult, (() -> Void)?) {
        watcher?.stop()
        let previousFile = fileURL
        let previousPackageURL = libraryLocation.packageURL
        libraryLocation = location.libraryLocation
        expectsExistingLibrary = location.expectsExistingLibrary
        // Invalidate any stale base snapshots for both the previous and target paths before
        // loading the relocated library. A clean load below records a fresh base snapshot.
        baseSnapshots.invalidate(for: previousFile)
        baseSnapshots.invalidate(for: fileURL)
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
        var didTransferUnlockedSecretSyncVault = false
        if let previousPackageURL,
           previousPackageURL.standardizedFileURL != libraryLocation.packageURL?.standardizedFileURL {
            if migratePackageSidecars,
               let newPackageURL = libraryLocation.packageURL,
               let stagedDigest = stagedSecretSyncVaultDigest {
                didTransferUnlockedSecretSyncVault = SecretSyncVault.transferUnlockedSession(
                    from: previousPackageURL,
                    to: newPackageURL,
                    expectedDigest: stagedDigest,
                    secretStore: secretStore
                )
            } else {
                SecretSyncVault.lock(packageURL: previousPackageURL)
            }
        }
        // Only a `.devtype` package carries the mute list, preferences, and delivery rules. Any other
        // target (a loose synced `.json`, a per-group directory, or the local default) leaves them in
        // Application Support.
        if let packageURL = libraryLocation.packageURL {
            appRuleStore?.adoptLibraryDirectory(packageURL, migrateExisting: migratePackageSidecars)
            if !muteStore.isBackedByRuleStore {
                muteStore.adoptLibraryDirectory(packageURL, migrateExisting: migratePackageSidecars)
            }
            preferencesStore.adoptLibraryDirectory(packageURL, migrateExisting: migratePackageSidecars)
            if !injectionPolicyStore.isBackedByRuleStore {
                injectionPolicyStore.adoptLibraryDirectory(packageURL, migrateExisting: migratePackageSidecars)
            }
            if migratePackageSidecars {
                if migratedSecretSyncVault, let previousPackageURL {
                    SecretBackupPreferences(defaults: deviceDefaults)
                        .moveSyncedCopy(from: previousPackageURL, to: packageURL)
                }
                if migratedSecretSyncVault && !didTransferUnlockedSecretSyncVault {
                    SecretSyncVault.lock(packageURL: packageURL)
                    if let previousPackageURL,
                       previousPackageURL.standardizedFileURL != packageURL.standardizedFileURL {
                        SecretSyncVault.migrateTombstones(
                            from: previousPackageURL,
                            to: packageURL,
                            secretStore: secretStore
                        )
                    }
                } else if removedStaleSecretSyncVault {
                    SecretSyncVault.clearPendingTombstones(for: packageURL, secretStore: secretStore)
                }
            }
        } else {
            appRuleStore?.releaseLibraryPackage()
            if !muteStore.isBackedByRuleStore {
                muteStore.releaseLibraryPackage()
            }
            preferencesStore.releaseLibraryPackage()
            if !injectionPolicyStore.isBackedByRuleStore {
                injectionPolicyStore.releaseLibraryPackage()
            }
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
        let notify: () -> Void = { [weak self] in
            for listener in snippetListeners.values { listener(flat) }
            if let self {
                self.notifyGroupListeners(groupListenersCopy, groups: groups, origin: .relocation)
            } else {
                for listener in groupListenersCopy.values { listener(groups) }
            }
        }
        let result = RelocationResult(
            success: true,
            backupURL: backupURL,
            message: message,
            activeLocation: fileURL,
            failureKind: nil,
            imageMigration: imageMigration,
            hasLockedSecretSyncVault: hasLockedSecretSyncVault,
            secretSyncVaultRemainedUnlocked: didTransferUnlockedSecretSyncVault,
            secretSyncVaultMigrated: migratedSecretSyncVault && hasLockedSecretSyncVault
        )
        return (result, notify)
    }
}

private extension SnippetStore.RelocationResult {
    /// This failed result, also carrying the rollback's vault restore failure when there was one.
    func attachingSecretSyncVaultRestoreFailure(
        _ failure: SnippetStore.SecretSyncVaultRestoreFailure?
    ) -> Self {
        guard let failure else { return self }
        return Self(
            success: success,
            backupURL: backupURL,
            message: message,
            activeLocation: activeLocation,
            failureKind: failureKind,
            imageMigration: imageMigration,
            hasLockedSecretSyncVault: hasLockedSecretSyncVault,
            secretSyncVaultRemainedUnlocked: secretSyncVaultRemainedUnlocked,
            secretSyncVaultMigrated: secretSyncVaultMigrated,
            secretSyncVaultRestoreFailure: failure
        )
    }
}
