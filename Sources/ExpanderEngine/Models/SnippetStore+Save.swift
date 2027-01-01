import CryptoKit
import Foundation

extension SnippetStore {
    /// Classifies whole-library mutations inside `commitGroupsSerialized` so destructive writes
    /// cannot silently fall back to best-effort rolling backups.
    enum LibraryMutationPolicy {
        static func backupRequirement(
            before: [SnippetGroup]?,
            after: [SnippetGroup],
            explicitSafetyKind: LibraryBackupStore.Kind?
        ) -> BackupRequirement {
            if let explicitSafetyKind {
                return .required(explicitSafetyKind)
            }
            guard let before else { return .rolling }

            let beforeUserGroups = before.filter { $0.id != SnippetDocument.secretGroupID }
            let afterUserGroups = after.filter { $0.id != SnippetDocument.secretGroupID }

            let afterGroupIDs = Set(afterUserGroups.map(\.id))
            let afterGroupNames = Set(afterUserGroups.map(\.name))
            let deletedAnyGroup = beforeUserGroups.contains {
                !afterGroupIDs.contains($0.id) && !afterGroupNames.contains($0.name)
            }
            if deletedAnyGroup {
                return .required(.preBulkDelete)
            }

            let beforeSnippetCount = beforeUserGroups.reduce(0) { $0 + $1.snippets.count }
            let afterSnippetCount = afterUserGroups.reduce(0) { $0 + $1.snippets.count }
            if beforeSnippetCount - afterSnippetCount >= 2 {
                return .required(.preBulkDelete)
            }

            return .rolling
        }
    }

    struct SerializedCommit {
        let write: DiskWrite
        let notify: (() -> Void)?
    }

    func deliverListenersOnMain(_ work: @escaping () -> Void) {
        if Thread.isMainThread {
            work()
        } else {
            DispatchQueue.main.async(execute: work)
        }
    }

    func withRMWLock<T>(_ body: () -> (T, (() -> Void)?)) -> T {
        rmwLock.lock()
        let (value, notify) = body()
        rmwLock.unlock()
        if let notify {
            deliverListenersOnMain(notify)
        }
        return value
    }

    /// `@discardableResult` because most callers genuinely cannot act on a failed save, but the
    /// outcome is now *available*: `saveGroups` and `importGroups` both report theirs, and this
    /// one silently dropped it, so a caller that wanted to check had no way to.
    @discardableResult
    public func saveSnippets(_ snippets: [SnippetModel]) -> SaveOutcome {
        // Same RMW serialization as `importGroups`: read baseline, merge, save.
        withRMWLock {
            lock.lock()
            let existing = _cachedGroups ?? loadGroupsUnlocked()
            lock.unlock()

            let replacement = SnippetDocument(snippets: Self.sanitize(snippets))
            let sanitized = replacement.groups.flatMap(\.snippets)
            var updated = SnippetDocument(groups: existing).groups

            if updated.isEmpty {
                updated = [SnippetGroup(name: SnippetDocument.defaultGroupName, snippets: sanitized)]
            } else if updated.count == 1 {
                updated[0].snippets = sanitized
            } else {
                var byID: [UUID: SnippetModel] = [:]
                for snippet in sanitized { byID[snippet.id] = snippet }
                let keepIDs = Set(sanitized.map(\.id))
                var placed = Set<UUID>()
                for gi in updated.indices {
                    for si in updated[gi].snippets.indices {
                        let id = updated[gi].snippets[si].id
                        if let replacement = byID[id] {
                            updated[gi].snippets[si] = replacement
                            placed.insert(id)
                        }
                    }
                    updated[gi].snippets.removeAll { !keepIDs.contains($0.id) }
                }
                let orphans = sanitized.filter { !placed.contains($0.id) }
                if !orphans.isEmpty {
                    if let generalIndex = updated.firstIndex(where: { $0.name == SnippetDocument.defaultGroupName }) {
                        updated[generalIndex].snippets.append(contentsOf: orphans)
                    } else {
                        updated.insert(SnippetGroup(name: SnippetDocument.defaultGroupName, snippets: orphans), at: 0)
                    }
                }
            }

            // `rmwLock` is already held for this whole read-modify-write; the public
            // `saveGroups` would try to re-acquire it and deadlock.
            let commit = saveGroupsSerialized(SnippetDocument(groups: updated, secrets: replacement.secrets).transactionGroups)
            return (commit.write.outcome, commit.notify)
        }
    }

    /// Commits `groups` as the whole library. The sanitize → write → cache-commit
    /// sequence runs under `rmwLock`, so it cannot interleave with the
    /// read-modify-write mutations (`importGroups`, `saveSnippets`): a save whose
    /// payload was computed from a stale snapshot can still lose to a later logical writer. The
    /// potentially unbounded secret cleanup is scheduled after commit and re-checks the latest
    /// canonical cache around each deletion; it never extends this mutation lock across securityd.
    @discardableResult
    public func saveGroups(_ groups: [SnippetGroup]) -> SaveOutcome {
        withRMWLock {
            let commit = saveGroupsSerialized(groups)
            return (commit.write.outcome, commit.notify)
        }
    }

    /// Applies a logical mutation to the latest in-process library while holding the same lock
    /// used by imports, conflict resolution, and direct saves. Long-lived controllers must use
    /// this instead of loading a snapshot and later handing that whole snapshot to `saveGroups`,
    /// which can overwrite another successful in-process mutation even though disk digests match.
    ///
    /// Return `false` from `mutation` when the user-visible target or another required precondition
    /// no longer exists. That is a stale action (`rejected`), not an unchanged successful edit.
    @discardableResult
    public func mutateGroups(
        _ mutation: (inout [SnippetGroup]) -> Bool
    ) -> GroupMutationResult {
        mutateGroups(safetyKind: nil, mutation)
    }

    /// Mutates only this store's own primary groups, ignoring any attached secondary mounts.
    @discardableResult
    func mutatePrimaryGroupsOnly(
        safetyKind: LibraryBackupStore.Kind? = nil,
        origin: GroupChangeOrigin = .localMutation,
        _ mutation: (inout [SnippetGroup]) -> Bool
    ) -> GroupMutationResult {
        withRMWLock {
            lock.lock()
            let before = _cachedGroups ?? loadGroupsUnlocked()
            lock.unlock()
            invokeConcurrencyProbe(\.mutationDidRead)

            var after = before
            guard mutation(&after) else { return (.rejected(current: before), nil) }
            guard after != before else { return (.unchanged(current: before), nil) }

            let sanitized = Self.sanitizeGroups(after)
            let commit = commitGroupsSerialized(
                sanitized,
                safetyKind: safetyKind,
                bypassLatch: false,
                origin: origin
            )
            guard commit.write.outcome.didSave else {
                return (.refused(commit.write.outcome), commit.notify)
            }
            return (.saved(before: before, after: sanitized), commit.notify)
        }
    }

    @discardableResult
    func mutateGroups(
        safetyKind: LibraryBackupStore.Kind?,
        origin: GroupChangeOrigin = .localMutation,
        _ mutation: (inout [SnippetGroup]) -> Bool
    ) -> GroupMutationResult {
        let coordinator = _mountCoordinator
        let subscriptionManager = _remoteSubscriptionManager
        guard coordinator != nil || subscriptionManager != nil else {
            return mutatePrimaryGroupsOnly(safetyKind: safetyKind, origin: origin, mutation)
        }
        return withRMWLock {
            lock.lock()
            let primaryBefore = _cachedGroups ?? loadGroupsUnlocked()
            lock.unlock()
            let mountedBefore = Self.secondaryGroups(
                mountCoordinator: coordinator,
                subscriptionManager: subscriptionManager
            )
            let before = primaryBefore + mountedBefore
            invokeConcurrencyProbe(\.mutationDidRead)

            var after = before
            guard mutation(&after) else { return (.rejected(current: before), nil) }
            guard after != before else { return (.unchanged(current: before), nil) }

            let primaryAfter = after.filter { $0.mountOrigin == nil }
            var mountedBeforeByID: [UUID: [SnippetGroup]] = [:]
            var mountOrder: [UUID] = []
            for group in mountedBefore {
                if let mountID = group.mountID {
                    if mountedBeforeByID[mountID] == nil {
                        mountOrder.append(mountID)
                    }
                    mountedBeforeByID[mountID, default: []].append(group)
                }
            }
            var mountedAfterByID: [UUID: [SnippetGroup]] = [:]
            for group in after {
                if let mountID = group.mountID {
                    if mountedBeforeByID[mountID] == nil && mountedAfterByID[mountID] == nil {
                        mountOrder.append(mountID)
                    }
                    mountedAfterByID[mountID, default: []].append(group)
                }
            }

            var mountWrites: [(store: SnippetStore, groups: [SnippetGroup])] = []
            for mountID in mountOrder {
                let mBefore = mountedBeforeByID[mountID] ?? []
                let mAfter = mountedAfterByID[mountID] ?? []
                guard mAfter != mBefore else { continue }

                if let subscriptionName = subscriptionManager?.subscriptionDisplayName(for: mountID) {
                    return (
                        .refused(.failed(LocalizationManager.shared.s(
                            "mount.error.readOnly",
                            subscriptionName
                        ))),
                        nil
                    )
                }

                guard let entry = coordinator?.mountEntry(for: mountID) else {
                    if let readOnlyOrigin = (mBefore.first ?? mAfter.first)?.mountOrigin,
                       readOnlyOrigin.isReadOnly {
                        return (
                            .refused(.failed(LocalizationManager.shared.s(
                                "mount.error.readOnly",
                                readOnlyOrigin.mountDisplayName
                            ))),
                            nil
                        )
                    }
                    return (
                        .refused(.failed(LocalizationManager.shared.s("mount.error.unavailable", ""))),
                        nil
                    )
                }
                if !entry.record.isEnabled || entry.record.accessMode == .readOnly {
                    return (
                        .refused(.failed(LocalizationManager.shared.s(
                            "mount.error.readOnly",
                            entry.record.displayName
                        ))),
                        nil
                    )
                }
                guard let mountStore = entry.store else {
                    return (
                        .refused(.failed(LocalizationManager.shared.s(
                            "mount.error.unavailable",
                            entry.record.displayName
                        ))),
                        nil
                    )
                }
                if mAfter.flatMap(\.snippets).contains(where: \.isSecret) {
                    return (
                        .refused(.failed(LocalizationManager.shared.s("mount.error.secretsNotAllowed"))),
                        nil
                    )
                }
                mountWrites.append((store: mountStore, groups: mAfter))
            }

            let primaryChanged = primaryAfter != primaryBefore
            var primaryNotify: (() -> Void)?
            var committedPrimary = primaryBefore

            if primaryChanged {
                let sanitizedPrimary = Self.sanitizeGroups(primaryAfter)
                let commit = commitGroupsSerialized(
                    sanitizedPrimary,
                    safetyKind: safetyKind,
                    bypassLatch: false,
                    origin: origin
                )
                guard commit.write.outcome.didSave else {
                    return (.refused(commit.write.outcome), commit.notify)
                }
                committedPrimary = sanitizedPrimary
                primaryNotify = commit.notify
            }

            for write in mountWrites {
                let outcome = write.store.saveGroups(write.groups)
                guard outcome.didSave else {
                    return (.refused(outcome), primaryNotify)
                }
            }

            let mergedAfter = committedPrimary + Self.secondaryGroups(
                mountCoordinator: coordinator,
                subscriptionManager: subscriptionManager
            )
            return (.saved(before: before, after: mergedAfter), primaryNotify)
        }
    }

    /// Asynchronous counterpart to `mutateGroups(_:)`. Executes the read-modify-write and disk
    /// persistence on `mutationQueue` (off the main thread), releases `rmwLock` before notifying
    /// store listeners, and delivers listeners and `completion` on the main thread.
    public func mutateGroupsAsync(
        _ mutation: @escaping (inout [SnippetGroup]) -> Bool,
        completion: ((GroupMutationResult) -> Void)? = nil
    ) {
        mutateGroupsAsync(safetyKind: nil, mutation, completion: completion)
    }

    func mutateGroupsAsync(
        safetyKind: LibraryBackupStore.Kind?,
        _ mutation: @escaping (inout [SnippetGroup]) -> Bool,
        completion: ((GroupMutationResult) -> Void)? = nil
    ) {
        mutationQueue.async { [weak self] in
            guard let self else { return }
            let result = self.mutateGroups(safetyKind: safetyKind, mutation)
            if let completion {
                DispatchQueue.main.async {
                    completion(result)
                }
            }
        }
    }

    /// Replaces the whole library only when it is still exactly the state an earlier operation
    /// committed. This is the safe model-only undo/rollback primitive: if any other writer landed
    /// in between, refusing preserves that newer work instead of reverting it incidentally.
    @discardableResult
    public func replaceGroups(
        ifCurrent expected: [SnippetGroup],
        with replacement: [SnippetGroup]
    ) -> GroupMutationResult {
        mutateGroups { current in
            guard current == expected else { return false }
            current = replacement
            return true
        }
    }

    /// Asynchronous counterpart to `replaceGroups(ifCurrent:with:)`. Runs on `mutationQueue`
    /// and delivers store listeners and `completion` on the main thread.
    public func replaceGroupsAsync(
        ifCurrent expected: [SnippetGroup],
        with replacement: [SnippetGroup],
        completion: ((GroupMutationResult) -> Void)? = nil
    ) {
        mutateGroupsAsync(
            { current in
                guard current == expected else { return false }
                current = replacement
                return true
            },
            completion: completion
        )
    }

    /// Body of `saveGroups`. The caller must already hold `rmwLock`: either the
    /// public wrapper above, or one of the RMW mutations that reached here after
    /// their own merge. (`rmwLock` is a plain `NSLock` — non-reentrant — which is
    /// why these call sites use this entry point directly.)
    ///
    /// §1.4: the cache is committed and listeners fire **only** when the bytes
    /// actually reached disk. Previously the cache was updated first and every
    /// listener fired unconditionally, so the UI reported success for writes that
    /// were refused by `blockedReason()` or the digest guard — and every edit was
    /// lost at quit.
    func saveGroupsSerialized(_ groups: [SnippetGroup]) -> SerializedCommit {
        commitGroupsSerialized(groups, safetyKind: nil, bypassLatch: false)
    }

    /// `safetyKind` makes the write keep whatever it replaces as that kind of backup, or not
    /// happen. `bypassLatch` additionally skips the save latch and digest guard; it is only for
    /// user-confirmed recovery, and clears the read-failure latch when the write lands.
    func commitGroupsSerialized(
        _ groups: [SnippetGroup],
        safetyKind: LibraryBackupStore.Kind?,
        bypassLatch: Bool,
        origin: GroupChangeOrigin = .localMutation
    ) -> SerializedCommit {
        let sanitized = Self.sanitizeGroups(groups)
        if isSecondaryMount && sanitized.flatMap(\.snippets).contains(where: \.isSecret) {
            let failure = SaveOutcome.failed(LocalizationManager.shared.s("mount.error.secretsNotAllowed"))
            return SerializedCommit(
                write: DiskWrite(outcome: failure, backupURL: nil),
                notify: recordSaveFailureNotification(failure)
            )
        }
        let liveSecretIDs = Set(
            sanitized
                .flatMap(\.snippets)
                .filter(\.isSecret)
                .map(\.id)
        )
        // Install the whole commit's protection in one brief critical section. This method already
        // runs under `rmwLock`, so it must never wait for securityd: an uncoordinated same-ID
        // re-reference that intersects an irreversible delete fails closed, releasing `rmwLock`
        // for unrelated mutations. The editor's staged-secret transaction acquires its blocking
        // per-ID lease before entering this method, so its publication reaches this fast path only
        // after the old delete has finished and the replacement value has been stored.
        let secretCommitLease = secretPurgeEnabled
            ? secretStore.tryProtectFromOrphanPurge(liveSecretIDs)
            : nil
        if secretPurgeEnabled, secretCommitLease == nil {
            let failure = SaveOutcome.failed(
                "A referenced secret is still being removed; retry after cleanup finishes."
            )
            return SerializedCommit(
                write: DiskWrite(outcome: failure, backupURL: nil),
                notify: recordSaveFailureNotification(failure)
            )
        }
        defer { secretCommitLease?.end() }

        var newlyReferencedIDs: Set<UUID> = []
        if secretPurgeEnabled {
            // A latched library never committed a cache; recovery then treats every secret the
            // restored library references as new, so each must still have a stored value.
            guard let previouslyLiveSecretIDs = committedLiveSecretIDs() ?? (bypassLatch ? [] : nil) else {
                let failure = SaveOutcome.failed("Secret state is unavailable; the library was not changed.")
                return SerializedCommit(
                    write: DiskWrite(outcome: failure, backupURL: nil),
                    notify: recordSaveFailureNotification(failure)
                )
            }
            newlyReferencedIDs = liveSecretIDs.subtracting(previouslyLiveSecretIDs)
            guard newlyReferencedIDs.allSatisfy({ secretStore.hasSecret(for: $0) }) else {
                let failure = SaveOutcome.failed(
                    "A newly referenced secret has no stored value; the library was not changed."
                )
                return SerializedCommit(
                    write: DiskWrite(outcome: failure, backupURL: nil),
                    notify: recordSaveFailureNotification(failure)
                )
            }
        }

        lock.lock()
        let beforeGroups = _cachedGroups
        lock.unlock()

        let effectiveSafetyKind: LibraryBackupStore.Kind?
        switch LibraryMutationPolicy.backupRequirement(
            before: beforeGroups,
            after: sanitized,
            explicitSafetyKind: safetyKind
        ) {
        case .rolling:
            effectiveSafetyKind = nil
        case .required(let kind):
            effectiveSafetyKind = kind
        }

        let write = writeGroupsToDisk(
            sanitized,
            force: bypassLatch,
            bypassHardFailure: bypassLatch,
            safetyKind: effectiveSafetyKind
        )
        let outcome = write.outcome

        guard outcome.didSave else {
            DevTypeLog.store.error(
                "[Store] Save did not land outcome=\(outcome.diagnosticLabel, privacy: .public)"
            )
            return SerializedCommit(
                write: write,
                notify: recordSaveFailureNotification(outcome)
            )
        }
        if bypassLatch {
            saveBlockLock.lock()
            _hardFailure = nil
            saveBlockLock.unlock()
        }
        // Only an ordinary save. A restore (or any write that keeps a safety backup) brings back
        // secrets that predate the cleanup hold, and those stay protected until a real load.
        if safetyKind == nil, !bypassLatch {
            noteSecretsIntroducedDuringHold(newlyReferencedIDs)
        }

        lock.lock()
        _cachedGroups = sanitized
        let snippetListeners = listeners
        let groupListenersCopy = groupListeners
        lock.unlock()

        let failureNotify = recordSaveFailureNotification(nil)
        let backupWarning: String?
        if case .savedWithoutBackup(let reason) = outcome {
            backupWarning = reason
        } else {
            backupWarning = nil
        }
        let backupWarningNotify = recordBackupWarningNotification(backupWarning)
        let merged = sanitized + Self.secondaryGroups(
            mountCoordinator: _mountCoordinator,
            subscriptionManager: _remoteSubscriptionManager
        )
        let flat = merged.flatMap(\.snippets)

        // Only after bytes, cache, and deterministic notifications have committed. Keychain and
        // encrypted-archive operations may stall; enqueueing is bounded and coalesced, while the
        // worker re-reads the canonical live secret IDs immediately around each deletion.
        if secretPurgeEnabled {
            requestOrphanSecretCleanupRetry()
        }
        let notify: () -> Void = { [weak self] in
            failureNotify?()
            backupWarningNotify?()
            for listener in snippetListeners.values { listener(flat) }
            if let self {
                self.notifyGroupListeners(groupListenersCopy, groups: merged, origin: origin)
            } else {
                for listener in groupListenersCopy.values { listener(merged) }
            }
        }
        return SerializedCommit(write: write, notify: notify)
    }

    /// Upper bound on the orphan-secret passes one cleanup request runs while passes keep deferring.
    static let maxDeferredSecretCleanupPasses = 3

    /// Drop keychain entries for snippets that no longer exist.
    ///
    /// Guarded by `secretPurgeEnabled` because a store instance built over a *partial* library —
    /// the importers' scratch stores, and every test that saves two snippets to a temp directory —
    /// would otherwise read "these are all the snippets that exist" and delete the real library's
    /// secrets. Only the shared store, which owns the whole library, is allowed to purge.
    ///
    /// A blank `snippets.json` loads as an empty library, and a missing local one is seeded with
    /// the default snippets. Neither references any secret, and neither is evidence the secrets
    /// are orphans: a truncated sync, a deleted file or a lost library location look the same,
    /// and a deleted keychain value cannot come back from a library backup. While the cleanup
    /// hold is on (`recordLoadedDigest`), only secrets that an ordinary save during the hold
    /// newly referenced may be purged; every other stored secret is retained (not deferred, so
    /// nothing shows as pending). A save does not lift the hold; only a load that decodes a real
    /// document does.
    ///
    /// `mayPurgeOrphanSecret` is asked at selection and again inside the conditional delete, so
    /// a blank or missing-file load landing mid-pass still protects what it should.
    @discardableResult
    func purgeOrphanSecrets(
        keepingLatest latestLiveIDs: () -> Set<UUID>?,
        ignoreBackupRetention: Bool = false
    ) -> SecretStore.PurgeSummary {
        guard secretPurgeEnabled else { return .init() }
        var summary = SecretStore.PurgeSummary()
        var passes = 0
        // The confirmation inside each delete runs under the secret backing's lock, so it may only
        // *try* `rmwLock` (a save holding it can be waiting on that backing) and defers when the
        // lock is busy. Since the deferred image sweep runs under `rmwLock` after every backup
        // prune, a pass that starts just after a save routinely finds it held and defers deletions
        // that are otherwise authorised. Wait for the holder here, where no backing lock is held,
        // and retry — bounded, and only while a pass deferred something. A deferral for missing
        // authority (no cache, unobserved external write) just repeats and stays pending.
        repeat {
            if passes > 0 {
                rmwLock.lock()
                rmwLock.unlock()
            }
            // Scan retained backups outside `rmwLock` and outside `SecretStore` locks so backup
            // file reads never block UI mutations or secret staging.
            let backupSnapshot: (generation: UInt64, result: LibraryBackupStore.BackupSecretScanResult)? =
                ignoreBackupRetention ? nil : backups.referencedSecretIDsWithGeneration()
            summary = secretStore.purgeOrphans(
                keepingLatest: latestLiveIDs,
                confirmingLatest: { [weak self] in self?.confirmedLiveSecretIDsForCleanup() },
                mayDelete: { [weak self] id in
                    guard let self, self.mayPurgeOrphanSecret(id) else { return false }
                    guard let backupSnapshot else { return true }
                    guard self.backups.currentSecretIndexGeneration == backupSnapshot.generation else {
                        return false
                    }
                    guard case .scanned(let referencedByBackups) = backupSnapshot.result else {
                        return false
                    }
                    return !referencedByBackups.contains(id)
                }
            )
            passes += 1
        } while summary.deferred > 0 && passes < Self.maxDeferredSecretCleanupPasses
        saveBlockLock.lock()
        _pendingSecretCleanupCount = summary.pending
        saveBlockLock.unlock()
        if summary.removed > 0 {
            DevTypeLog.store.info(
                "[Store] purged \(summary.removed, privacy: .public) orphaned secret(s) from the keychain"
            )
        }
        if summary.pending > 0 {
            // Aggregate counts only. Never log the stable keychain account UUID, snippet title,
            // trigger, or value while surfacing a failed destructive cleanup.
            DevTypeLog.store.error(
                "[Store] orphaned secret cleanup incomplete attempted=\(summary.attempted, privacy: .public) removed=\(summary.removed, privacy: .public) failed=\(summary.failed, privacy: .public) deferred=\(summary.deferred, privacy: .public)"
            )
        }
        return summary
    }
}
