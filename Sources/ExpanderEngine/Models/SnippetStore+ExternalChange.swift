import CryptoKit
import Foundation

extension SnippetStore {
    // MARK: - External change detection (§2.5)

    func startWatching() {
        guard let watcher else { return }
        watcher.onChange = { [weak self] in
            self?.externalChangeDetected()
        }
        watcher.start()
    }

    /// §2.5: every one of our own writes trips `DirectoryWatcher`. This used to
    /// hop straight to main and do a full-file read + SHA256 there, with no
    /// debounce. Now the event is coalesced and the digest runs on a utility queue.
    func externalChangeDetected() {
        externalStateLock.lock()
        externalChangeGeneration &+= 1
        let generation = externalChangeGeneration
        externalStateLock.unlock()

        coalesceQueue.asyncAfter(deadline: .now() + Self.externalChangeDebounce) { [weak self] in
            guard let self else { return }
            self.externalStateLock.lock()
            let isCurrent = generation == self.externalChangeGeneration
            let applying = self._isApplyingExternalState
            self.externalStateLock.unlock()
            // Reentrancy guard: an apply in flight is generating these events itself.
            guard isCurrent, !applying else { return }

            let packageURL = self.libraryLocation.packageURL
            if !self.isSecondaryMount, packageURL != nil {
                AppRuleStore.shared.reloadFromDisk()
                SyncedPreferencesStore.shared.reloadFromDisk()
            }

            let onDisk = Self.currentDigest(at: self.fileURL)
            // Self-writes update `savedDigest` before the watcher fires, so they
            // are filtered out here and never round-trip through the cache.
            if onDisk != self.lastKnownDigest() {
                // The full coordinated read + SHA256 + JSON decode runs right here on
                // the coalesce/io queue — it used to be dispatched to main, stalling
                // the UI for large libraries. `reloadFromDisk` keeps only the cache
                // swap and listener notifications on main.
                self.reloadFromDisk()
            }

            // Reconcile external `secrets.syncvault` changes strictly outside `rmwLock`
            // (after any `reloadFromDisk()` completes) so `applyLocalChanges` can call
            // `mutateGroups` without deadlocking, and only when the on-disk vault digest
            // differs from the last written or reconciled digest.
            if !self.isSecondaryMount, let packageURL, SecretSyncVault.hasExternalVaultChange(in: packageURL) {
                do {
                    _ = try SecretSyncVault.pushLocalChangesIfUnlocked(
                        in: packageURL,
                        snippetStore: self
                    )
                } catch {
                    DevTypeLog.store.error(
                        "[Store] SecretSyncVault external reconciliation failed \(DevTypeLog.errorMetadata(error), privacy: .public)"
                    )
                }
            }
        }
    }

    /// Reloads the library from disk and adopts it.
    ///
    /// Threading: the heavy work (coordinated read, SHA256, JSON decode) runs on
    /// the **calling** queue — the external-change path invokes this on
    /// `coalesceQueue` and the materialization wait on `materializeQueue`, never
    /// on main. Only listener notifications hop to main: every listener contract
    /// in this store is main-thread. State latches (`_saveBlocked`,
    /// `_hardFailure`, pending conflicts, `_lastLoadIssue`) stay synchronous so a
    /// caller that resolves conflicts and immediately re-checks sees consistent
    /// answers.
    public func reloadFromDisk() {
        _ = reloadLibraryFromDisk()
    }

    /// Serialized, disk-authoritative reload that bypasses `_cachedGroups`, validates all
    /// group files on disk, clears failure latches ONLY after valid decoding, and reports
    /// per-file failures accurately when any file cannot be read or decoded.
    @discardableResult
    public func reloadLibraryFromDisk() -> ReloadResult {
        externalStateLock.lock()
        if _isApplyingExternalState {
            externalStateLock.unlock()
            lock.lock()
            let current = _cachedGroups ?? []
            lock.unlock()
            return .reloaded(groups: current)
        }
        _isApplyingExternalState = true
        externalStateLock.unlock()
        defer {
            externalStateLock.lock()
            _isApplyingExternalState = false
            externalStateLock.unlock()
        }

        // A reload is another whole-library writer: advancing the remembered digest and cache
        // while a mutation is paused after reading would let that stale mutation pass its digest
        // guard and overwrite the just-adopted external bytes. Share the complete RMW boundary.
        invokeConcurrencyProbe(\.externalReloadWillAcquireMutationLock)
        rmwLock.lock()
        defer { rmwLock.unlock() }

        let loaded = Self.loadFrom(
            Location(libraryLocation: libraryLocation, expectsExistingLibrary: expectsExistingLibrary),
            backups: backups
        )
        recordLoadedDigest(loaded)
        let conflictsChanged = storePendingConflicts(loaded.conflicts)
        if conflictsChanged {
            // §1.13: includes the clearing of a previously reported conflict.
            DispatchQueue.main.async { [weak self] in self?.notifyConflictListeners() }
        }
        if let issue = loaded.loadIssue {
            lock.lock()
            _lastLoadIssue = issue
            lock.unlock()
        }

        // §1.13: sync provider left more than one candidate. Do not pick a winner behind
        // the user's back — block saving and let the UI resolve it.
        if !loaded.conflicts.isEmpty {
            DevTypeLog.store.error(
                "[Store] \(loaded.conflicts.count, privacy: .public) unresolved sync conflict version(s) for \(self.fileURL.lastPathComponent, privacy: .public); cache left untouched"
            )
            saveBlockLock.lock()
            _saveBlocked = .blockedByRemoteChange
            saveBlockLock.unlock()
            DispatchQueue.main.async { [weak self] in
                self?.publishSaveFailure(.blockedByRemoteChange)
            }
            return .conflicted(versions: loaded.conflicts)
        }

        if let hard = loaded.hardFailure {
            // §0.3: never replace a good in-memory library with a bad file.
            saveBlockLock.lock()
            _hardFailure = hard
            _saveBlocked = hard
            saveBlockLock.unlock()
            DispatchQueue.main.async { [weak self] in
                self?.publishSaveFailure(hard)
            }
            let reason: String
            if case .failed(let message) = hard {
                reason = message
            } else {
                reason = hard.diagnosticLabel
            }
            return .failed(reason: reason, failedFiles: loaded.failedFiles)
        }

        guard loaded.decodeSucceeded else {
            // File vanished (deleted/evicted mid-flight) or is blank. Keep the cache — and if
            // this looks like an evicted iCloud item, arm the background wait that
            // reloads when it materializes again.
            saveBlockLock.lock()
            _saveBlocked = loaded.blocked
            saveBlockLock.unlock()
            if loaded.isBlank, let failureNotify = recordSaveFailureNotification(loaded.blocked) {
                DispatchQueue.main.async { [weak self] in
                    guard self != nil else { return }
                    failureNotify()
                }
            }
            if Self.isPotentiallyMaterializing(fileURL) {
                scheduleMaterializationReload()
            }
            if loaded.isBlank {
                return .empty
            }
            let reason = loaded.blocked.map { outcome -> String in
                if case .failed(let message) = outcome { return message }
                return outcome.diagnosticLabel
            } ?? "Library not available at \(fileURL.path)"
            return .failed(reason: reason, failedFiles: loaded.failedFiles)
        }

        saveBlockLock.lock()
        _saveBlocked = loaded.blocked
        _hardFailure = nil
        saveBlockLock.unlock()
        let failureNotify = recordSaveFailureNotification(loaded.blocked)

        let reloadedGroups = isSecondaryMount ? Self.stripSecrets(from: loaded.groups) : loaded.groups

        lock.lock()
        _cachedGroups = reloadedGroups
        let snippetListeners = listeners
        let groupListenersCopy = groupListeners
        lock.unlock()
        if loaded.blocked == nil {
            baseSnapshots.save(groups: reloadedGroups, for: fileURL)
        }
        invokeConcurrencyProbe(\.externalReloadDidAdopt)

        if !isSecondaryMount, libraryLocation.packageURL != nil {
            ImageAttachmentStore.shared.prefetchReferencedImages(in: reloadedGroups)
            RichTextDocumentStore.shared.prefetchReferencedPackages(in: reloadedGroups)
        }

        let merged = reloadedGroups + Self.secondaryGroups(
            mountCoordinator: _mountCoordinator,
            subscriptionManager: _remoteSubscriptionManager
        )
        let flat = Self.expandableSnippets(in: merged)
        // `self` is only needed to prove the store is still alive — all listener tables were
        // already copied out above, so nothing here reads through it.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            failureNotify?()
            for listener in snippetListeners.values { listener(flat) }
            self.notifyGroupListeners(groupListenersCopy, groups: merged, origin: .externalReload)
        }
        return .reloaded(groups: merged)
    }

    /// Fires the conflict listeners with `pendingConflicts()`. Must NOT be called
    /// while any lock is held (it reads the listener table).
    func notifyConflictListeners() {
        lock.lock()
        let observers = conflictListeners
        lock.unlock()
        let conflicts = pendingConflicts()
        for observer in observers.values { observer(conflicts) }
    }
}
