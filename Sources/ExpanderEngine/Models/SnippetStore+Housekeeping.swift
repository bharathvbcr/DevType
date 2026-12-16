import CryptoKit
import Foundation

extension SnippetStore {
    public func defaultSnippets() -> [SnippetModel] {
        return [
            SnippetModel(title: "Email Address", triggerKeyword: ":eml", replacementText: "user@devtype.app", isCaseSensitive: false, requireWordBoundary: true),
            SnippetModel(title: "Current Date", triggerKeyword: ":tdate", replacementText: "Today is {{date:yyyy-MM-dd}}", isCaseSensitive: false, requireWordBoundary: false),
            SnippetModel(title: "Greeting Template", triggerKeyword: ":hello", replacementText: "Hello, thanks for reaching out!\n\nBest regards,\nDevType Team", isCaseSensitive: false, requireWordBoundary: true),
            SnippetModel(title: "Function Signature", triggerKeyword: ":func", replacementText: "func {{cursor}}() {\n    // Implementation\n}", isCaseSensitive: false, requireWordBoundary: true)
        ]
    }

    /// Replaces snippet groups with the defaults while retaining the independent secrets under the same
    /// read-modify-write boundary as every other logical mutation. Callers receive the exact
    /// before/after pair and must not present success unless this result is `.saved`.
    @discardableResult
    public func resetToDefaults() -> GroupMutationResult {
        mutateGroups(safetyKind: .preReset) { groups in
            let secrets = SnippetDocument(groups: groups).secrets
            groups = SnippetDocument(groups: [SnippetGroup(
                name: SnippetDocument.defaultGroupName,
                snippets: defaultSnippets()
            )], secrets: secrets).transactionGroups
            return true
        }
    }

    /// Asynchronous counterpart to `resetToDefaults()`. Runs on `mutationQueue` and delivers
    /// listeners and `completion` on the main thread.
    public func resetToDefaultsAsync(
        completion: ((GroupMutationResult) -> Void)? = nil
    ) {
        mutateGroupsAsync(
            safetyKind: .preReset,
            { [weak self] groups in
                guard let self else { return false }
                let secrets = SnippetDocument(groups: groups).secrets
                groups = SnippetDocument(groups: [SnippetGroup(
                    name: SnippetDocument.defaultGroupName,
                    snippets: self.defaultSnippets()
                )], secrets: secrets).transactionGroups
                return true
            },
            completion: completion
        )
    }

    public func search(_ query: String, limit: Int? = nil) -> [SearchHit] {
        let snapshot = loadGroupsWithRevision()
        return SnippetSearch.run(
            query: query,
            in: snapshot.groups,
            includeDisabled: false,
            limit: limit,
            revision: snapshot.revision,
            libraryID: searchCacheIdentity
        )
    }

    // MARK: - Image housekeeping (§3.7)

    /// Deletes one attachment only if the latest committed library still leaves it unreferenced.
    ///
    /// Post-save cleanup cannot safely act on the editor/manager's old snapshot: another mutation
    /// may have re-used the path after that save returned. The reference check and physical
    /// deletion therefore share the store's whole-library RMW lock. A changed disk digest is
    /// deferred until external state is adopted rather than treating a stale cache as authority.
    @discardableResult
    public func deleteImageIfUnreferenced(
        _ path: String,
        deleteImage: (String) -> Bool
    ) -> ImageCleanupResult {
        guard !path.isEmpty else { return .failed }

        invokeConcurrencyProbe(\.attachmentCleanupWillAcquireMutationLock)
        rmwLock.lock()

        lock.lock()
        let current = _cachedGroups ?? loadGroupsUnlocked()
        lock.unlock()

        let isReferenced = current.lazy
            .flatMap(\.snippets)
            .contains(where: { $0.imagePath == path })
        let result: ImageCleanupResult
        if isReferenced {
            result = .retainedReferenced
        } else if Self.currentDigest(at: fileURL) != lastKnownDigest() {
            result = .deferredRemoteChange
        } else if let blocked = blockedReason() {
            result = blocked == .blockedByRemoteChange ? .deferredRemoteChange : .failed
        } else {
            result = deleteImage(path) ? .removed : .failed
        }
        rmwLock.unlock()

        if result == .deferredRemoteChange {
            externalChangeDetected()
        }
        return result
    }

    /// §3.7: deletes stored images referenced by neither the live library nor any retained
    /// backup, but only when the store has verified authority over the current on-disk library.
    ///
    /// Unreadable, corrupt, evicted, blank, or conflicted libraries return
    /// `.refusedUnhealthy` without touching the image store. A changed disk digest (or a save
    /// blocked by a remote change) returns `.deferredRemoteChange` and schedules an external
    /// reload after releasing `rmwLock`. Any retained backup that cannot be scanned returns
    /// `.refusedUnreadableBackup`, so an attachment a backup still needs is never deleted.
    /// Files referenced only by retained backups are kept and reported as protected.
    @discardableResult
    public func collectOrphanedImagesChecked(
        dryRun: Bool = false,
        imageStore: ImageAttachmentStore = .shared
    ) -> OrphanImageCleanupResult {
        collectOrphanedImagesChecked(dryRun: dryRun, imageStore: imageStore, modifiedBefore: nil)
    }

    /// How old an unreferenced attachment must be before the automatic post-prune sweep may
    /// collect it. The editor writes a picked image into `Images/` before the library commit that
    /// references it (and may wait on a Keychain prompt in between), so a sweep triggered by an
    /// unrelated save must not treat a just-staged file as an orphan.
    static let deferredImageCollectionGracePeriod: TimeInterval = 15 * 60

    /// The automatic sweep `LibraryBackupStore.onDidPrune` runs: the same gates as the manual
    /// cleanup, restricted to files older than `deferredImageCollectionGracePeriod`.
    @discardableResult
    func collectDeferredOrphanedImages(
        imageStore: ImageAttachmentStore = .shared,
        now: Date = Date()
    ) -> OrphanImageCleanupResult {
        collectOrphanedImagesChecked(
            dryRun: false,
            imageStore: imageStore,
            modifiedBefore: now.addingTimeInterval(-Self.deferredImageCollectionGracePeriod)
        )
    }

    private func collectOrphanedImagesChecked(
        dryRun: Bool,
        imageStore: ImageAttachmentStore,
        modifiedBefore cutoff: Date?
    ) -> OrphanImageCleanupResult {
        // Phase 1 runs without `rmwLock`. Decoding every retained backup and listing the image
        // directory can take a while, and this sweep runs after every backup prune, i.e. right
        // after ordinary saves; holding the mutation lock across it made every non-blocking
        // authority check (`loadCurrentSecrets`, the orphan-secret purge) fail while it ran.
        // Phase 2 takes the lock only when there is something to delete, and deletes only if
        // the library is still exactly the one phase 1 measured.
        let groups = loadGroups()
        let knownDigest = lastKnownDigest()
        let candidates: OrphanImageCleanupResult
        var backupPaths: Set<String> = []
        var livePaths: Set<String> = []
        switch orphanImageCollectionGate(knownDigest: knownDigest) {
        case .refuse(let refusal, let notify):
            if notify { externalChangeDetected() }
            return refusal
        case .proceed:
            switch backups.referencedImagePaths() {
            case .failedUnreadableBackup:
                return .refusedUnreadableBackup
            case .failedUnsupportedBackup:
                return .refusedUnsupportedBackup
            case .scanned(let paths):
                backupPaths = paths
                livePaths = Set(groups.flatMap(\.snippets).map(\.imagePath).filter { !$0.isEmpty })
                candidates = .completed(imageStore.collectOrphans(
                    liveReferencedPaths: livePaths,
                    backupReferencedPaths: backupPaths,
                    dryRun: true,
                    modifiedBefore: cutoff
                ))
            }
        }
        guard !dryRun, case .completed(let preview) = candidates, !preview.removed.isEmpty else {
            return candidates
        }

        rmwLock.lock()
        let result: OrphanImageCleanupResult
        var shouldNotifyExternalChange = false
        if lastKnownDigest() != knownDigest {
            // A commit landed since phase 1; its own prune schedules the next sweep.
            result = .deferredRemoteChange
        } else {
            switch orphanImageCollectionGate(knownDigest: knownDigest) {
            case .refuse(let refusal, let notify):
                result = refusal
                shouldNotifyExternalChange = notify
            case .proceed:
                result = .completed(imageStore.collectOrphans(
                    liveReferencedPaths: livePaths,
                    backupReferencedPaths: backupPaths,
                    dryRun: false,
                    modifiedBefore: cutoff
                ))
            }
        }
        rmwLock.unlock()

        if shouldNotifyExternalChange {
            externalChangeDetected()
        }
        return result
    }

    private enum OrphanImageCollectionGate {
        case proceed
        case refuse(OrphanImageCleanupResult, notifyExternalChange: Bool)
    }

    /// The health gates both phases of the orphan-image sweep apply. Not gated on
    /// `isSecretCleanupHeld`: that hold is persisted and only lifts when a document DevType did
    /// not write is loaded, so it stays on for good for a library DevType created on this Mac.
    /// The states it stands for are refused here anyway: a blank file latches a save block
    /// (#237) and a missing or evicted one has no `.sha` digest.
    private func orphanImageCollectionGate(knownDigest: FileDigest) -> OrphanImageCollectionGate {
        if hardFailure() != nil || !pendingConflicts().isEmpty {
            return .refuse(.refusedUnhealthy, notifyExternalChange: false)
        }
        if let blocked = blockedReason() {
            return blocked == .blockedByRemoteChange
                ? .refuse(.deferredRemoteChange, notifyExternalChange: true)
                : .refuse(.refusedUnhealthy, notifyExternalChange: false)
        }
        guard case .sha = knownDigest else { return .refuse(.refusedUnhealthy, notifyExternalChange: false) }
        if Self.currentDigest(at: fileURL) != knownDigest {
            return .refuse(.deferredRemoteChange, notifyExternalChange: true)
        }
        return .proceed
    }

    /// §3.7: thin adapter over `collectOrphanedImagesChecked`. Returns the file names removed
    /// (or that would be removed when `dryRun` is true), or `[]` when cleanup was refused or
    /// deferred.
    @discardableResult
    public func collectOrphanedImages(dryRun: Bool = false) -> [String] {
        switch collectOrphanedImagesChecked(dryRun: dryRun) {
        case .completed(let report): return report.removed
        case .deferredRemoteChange, .refusedUnhealthy, .refusedUnreadableBackup, .refusedUnsupportedBackup:
            return []
        }
    }

    /// Runs the checked, backup-aware orphan image collection off the main thread on
    /// `LibraryBackupStore`'s `pruneQueue` and delivers the result on the main thread.
    public func collectOrphanedImagesAsync(
        dryRun: Bool = false,
        imageStore: ImageAttachmentStore = .shared,
        completion: @escaping (OrphanImageCleanupResult) -> Void
    ) {
        backups.runOnPruneQueue { [weak self] in
            guard let self else { return }
            let result = self.collectOrphanedImagesChecked(dryRun: dryRun, imageStore: imageStore)
            DispatchQueue.main.async {
                completion(result)
            }
        }
    }

    // MARK: - RTFD package housekeeping

    /// Outcome of checked, backup-aware orphan `.rtfd` package collection.
    public enum OrphanRTFDCleanupResult: Equatable {
        case completed(RichTextDocumentStore.OrphanCollectionReport)
        case deferredRemoteChange
        case refusedUnhealthy
        case refusedUnreadableBackup
        case refusedUnsupportedBackup
    }

    /// Deletes one `.rtfd` package only if the latest committed library still leaves it
    /// unreferenced, sharing the store's whole-library RMW lock.
    @discardableResult
    public func deleteRTFDIfUnreferenced(
        _ path: String,
        deleteRTFD: (String) -> Bool
    ) -> ImageCleanupResult {
        guard !path.isEmpty else { return .failed }

        invokeConcurrencyProbe(\.attachmentCleanupWillAcquireMutationLock)
        rmwLock.lock()

        lock.lock()
        let current = _cachedGroups ?? loadGroupsUnlocked()
        lock.unlock()

        let isReferenced = current.lazy
            .flatMap(\.snippets)
            .contains(where: { $0.rtfdPath == path })
        let result: ImageCleanupResult
        if isReferenced {
            result = .retainedReferenced
        } else if Self.currentDigest(at: fileURL) != lastKnownDigest() {
            result = .deferredRemoteChange
        } else if let blocked = blockedReason() {
            result = blocked == .blockedByRemoteChange ? .deferredRemoteChange : .failed
        } else {
            result = deleteRTFD(path) ? .removed : .failed
        }
        rmwLock.unlock()

        if result == .deferredRemoteChange {
            externalChangeDetected()
        }
        return result
    }

    /// Deletes stored `.rtfd` packages referenced by neither the live library nor any retained
    /// backup, subject to the same health and authority gates as orphan image collection.
    @discardableResult
    public func collectOrphanedRTFDPackagesChecked(
        dryRun: Bool = false,
        richTextStore: RichTextDocumentStore = .shared
    ) -> OrphanRTFDCleanupResult {
        collectOrphanedRTFDPackagesChecked(dryRun: dryRun, richTextStore: richTextStore, modifiedBefore: nil)
    }

    @discardableResult
    func collectDeferredOrphanedRTFDPackages(
        richTextStore: RichTextDocumentStore = .shared,
        now: Date = Date()
    ) -> OrphanRTFDCleanupResult {
        collectOrphanedRTFDPackagesChecked(
            dryRun: false,
            richTextStore: richTextStore,
            modifiedBefore: now.addingTimeInterval(-Self.deferredImageCollectionGracePeriod)
        )
    }

    private func collectOrphanedRTFDPackagesChecked(
        dryRun: Bool,
        richTextStore: RichTextDocumentStore,
        modifiedBefore cutoff: Date?
    ) -> OrphanRTFDCleanupResult {
        let groups = loadGroups()
        let knownDigest = lastKnownDigest()
        let candidates: OrphanRTFDCleanupResult
        var backupPaths: Set<String> = []
        var livePaths: Set<String> = []
        switch orphanImageCollectionGate(knownDigest: knownDigest) {
        case .refuse(let refusal, let notify):
            if notify { externalChangeDetected() }
            return mapOrphanRefusal(refusal)
        case .proceed:
            switch backups.referencedRTFDPaths() {
            case .failedUnreadableBackup:
                return .refusedUnreadableBackup
            case .failedUnsupportedBackup:
                return .refusedUnsupportedBackup
            case .scanned(let paths):
                backupPaths = paths
                livePaths = Set(groups.flatMap(\.snippets).map(\.rtfdPath).filter { !$0.isEmpty })
                candidates = .completed(richTextStore.collectOrphans(
                    liveReferencedPaths: livePaths,
                    backupReferencedPaths: backupPaths,
                    dryRun: true,
                    modifiedBefore: cutoff
                ))
            }
        }
        guard !dryRun, case .completed(let preview) = candidates, !preview.removed.isEmpty else {
            return candidates
        }

        rmwLock.lock()
        let result: OrphanRTFDCleanupResult
        var shouldNotifyExternalChange = false
        if lastKnownDigest() != knownDigest {
            result = .deferredRemoteChange
        } else {
            switch orphanImageCollectionGate(knownDigest: knownDigest) {
            case .refuse(let refusal, let notify):
                result = mapOrphanRefusal(refusal)
                shouldNotifyExternalChange = notify
            case .proceed:
                result = .completed(richTextStore.collectOrphans(
                    liveReferencedPaths: livePaths,
                    backupReferencedPaths: backupPaths,
                    dryRun: false,
                    modifiedBefore: cutoff
                ))
            }
        }
        rmwLock.unlock()

        if shouldNotifyExternalChange {
            externalChangeDetected()
        }
        return result
    }

    private func mapOrphanRefusal(_ refusal: OrphanImageCleanupResult) -> OrphanRTFDCleanupResult {
        switch refusal {
        case .completed:
            return .refusedUnhealthy
        case .deferredRemoteChange:
            return .deferredRemoteChange
        case .refusedUnhealthy:
            return .refusedUnhealthy
        case .refusedUnreadableBackup:
            return .refusedUnreadableBackup
        case .refusedUnsupportedBackup:
            return .refusedUnsupportedBackup
        }
    }
}
