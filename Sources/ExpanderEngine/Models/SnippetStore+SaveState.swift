import CryptoKit
import Foundation

extension SnippetStore {
    // MARK: - Save state (§1.4 / §0.3)

    /// §1.4: last save that did not land, or `nil` when the last save succeeded.
    public var lastSaveFailure: SaveOutcome? {
        saveBlockLock.lock()
        defer { saveBlockLock.unlock() }
        return _lastSaveFailure
    }

    /// Advisory warning when the last save landed without a rolling backup (`.savedWithoutBackup`).
    /// Cleared on the next `.saved` write or when acknowledged by the UI.
    public var lastBackupWarning: String? {
        saveBlockLock.lock()
        defer { saveBlockLock.unlock() }
        return _lastBackupWarning
    }

    /// Aggregate cleanup debt suitable for diagnostics. No keychain account identifiers or
    /// secret values are retained here.
    public var pendingSecretCleanupCount: Int {
        saveBlockLock.lock()
        defer { saveBlockLock.unlock() }
        return _pendingSecretCleanupCount
    }

    /// Retries a failed orphan sweep against the latest committed library. The destructive work is
    /// serialized separately from mutations: securityd may stall, and no persistence/UI action may
    /// wait behind it. `SecretStore` re-evaluates this projection before each delete and publishes
    /// a per-ID claim that makes same-ID staging wait while every unrelated mutation continues.
    @discardableResult
    public func retryOrphanSecretCleanup() -> SecretStore.PurgeSummary {
        secretCleanupExecutionLock.lock()
        defer { secretCleanupExecutionLock.unlock() }
        return purgeOrphanSecrets(keepingLatest: { [weak self] in
            self?.committedLiveSecretIDs()
        })
    }

    /// Count of deleted secret values currently retained in `SecretStore` solely because a
    /// retained rolling or safety backup still references their UUID. Respects `SecretCleanupHold`
    /// so hold-protected secrets are not counted as erasable, and never holds `rmwLock`.
    public func backupRetainedDeletedSecretCount() -> Int {
        guard secretPurgeEnabled, let liveIDs = committedLiveSecretIDs() else { return 0 }
        guard case .scanned(let referencedByBackups) = backups.referencedSecretIDs() else { return 0 }
        let storedIDs = secretStore.storedSecretIDs()
        return storedIDs
            .subtracting(liveIDs)
            .intersection(referencedByBackups)
            .filter { mayPurgeOrphanSecret($0) }
            .count
    }

    /// Asynchronous counterpart to `backupRetainedDeletedSecretCount()`. Scans backups off the
    /// main thread and delivers the count on the main queue.
    public func backupRetainedDeletedSecretCountAsync(completion: @escaping (Int) -> Void) {
        backups.runOnPruneQueue { [weak self] in
            let count = self?.backupRetainedDeletedSecretCount() ?? 0
            DispatchQueue.main.async {
                completion(count)
            }
        }
    }

    /// Permanently erases deleted secret values immediately, overriding backup retention while
    /// still honoring `SecretCleanupHold` and live library references.
    @discardableResult
    public func eraseBackupRetainedDeletedSecrets() -> SecretStore.PurgeSummary {
        secretCleanupExecutionLock.lock()
        defer { secretCleanupExecutionLock.unlock() }
        return purgeOrphanSecrets(
            keepingLatest: { [weak self] in self?.committedLiveSecretIDs() },
            ignoreBackupRetention: true
        )
    }

    /// Asynchronous counterpart to `eraseBackupRetainedDeletedSecrets()`. Runs on the serial
    /// secret cleanup queue and delivers the summary on the main queue.
    public func eraseBackupRetainedDeletedSecretsAsync(
        completion: ((SecretStore.PurgeSummary) -> Void)? = nil
    ) {
        secretCleanupRetryQueue.async { [weak self] in
            guard let self else { return }
            let summary = self.eraseBackupRetainedDeletedSecrets()
            if let completion {
                DispatchQueue.main.async {
                    completion(summary)
                }
            }
        }
    }

    /// Nil is intentionally distinct from an empty library. If canonical cache state is unavailable,
    /// cleanup retains every value and a later request retries after state recovery.
    func committedLiveSecretIDs() -> Set<UUID>? {
        lock.lock()
        defer { lock.unlock() }
        guard let groups = _cachedGroups else { return nil }
        return Set(
            groups
                .flatMap(\.snippets)
                .filter(\.isSecret)
                .map(\.id)
        )
    }

    /// Metadata authorized for value reads and cleanup. Nil means current authority could not
    /// be established, never an empty collection. Refuse while another mutation owns the
    /// cache/digest pair or disk no longer matches it. Nonblocking acquisition avoids lock inversion.
    public func loadCurrentSecrets() -> [SecretModel]? {
        guard rmwLock.try() else { return nil }
        defer { rmwLock.unlock() }
        guard blockedReason() == nil, hardFailure() == nil,
              pendingConflicts().isEmpty,
              case .sha = lastKnownDigest(),
              Self.currentDigest(at: fileURL) == lastKnownDigest() else { return nil }
        lock.lock()
        let groups = _cachedGroups
        lock.unlock()
        return groups.map { SnippetDocument(groups: $0).secrets }
    }

    func confirmedLiveSecretIDsForCleanup() -> Set<UUID>? {
        loadCurrentSecrets().map { Set($0.map(\.id)) }
    }

    /// Coalesces launch, activation, and manual retries onto one bounded worker. While a pass is
    /// stalled in securityd, any number of new requests sets one trailing-pass bit rather than
    /// enqueueing one global job apiece. Callbacks run on the cleanup queue after the coalesced
    /// work is complete.
    public func requestOrphanSecretCleanupRetry(
        completion: ((SecretStore.PurgeSummary) -> Void)? = nil
    ) {
        secretCleanupRetryStateLock.lock()
        if let completion { secretCleanupRetryCompletions.append(completion) }
        if secretCleanupRetryRunning {
            secretCleanupRetryNeedsTrailingPass = true
            secretCleanupRetryStateLock.unlock()
            return
        }
        secretCleanupRetryRunning = true
        secretCleanupRetryStateLock.unlock()

        secretCleanupRetryQueue.async { [weak self] in
            self?.runRequestedOrphanSecretCleanup()
        }
    }

    private func runRequestedOrphanSecretCleanup() {
        while true {
            invokeConcurrencyProbe(\.secretCleanupRetryDidBeginPass)
            let summary = retryOrphanSecretCleanup()

            secretCleanupRetryStateLock.lock()
            if secretCleanupRetryNeedsTrailingPass {
                secretCleanupRetryNeedsTrailingPass = false
                secretCleanupRetryStateLock.unlock()
                continue
            }
            secretCleanupRetryRunning = false
            let completions = secretCleanupRetryCompletions
            secretCleanupRetryCompletions.removeAll()
            secretCleanupRetryStateLock.unlock()

            for completion in completions { completion(summary) }
            return
        }
    }

    /// §1.4: clears the surfaced failure after the UI has shown it. Does not
    /// unblock saving — that is `clearLibraryReadFailure()` / a clean reload.
    public func acknowledgeSaveFailure() {
        publishSaveFailure(nil)
    }

    /// Clears the advisory rolling-backup warning after the user dismisses it.
    public func acknowledgeBackupWarning() {
        publishBackupWarning(nil)
    }

    /// §0.3: true while the library on disk could not be read; every save is refused.
    public var isLibraryReadFailed: Bool {
        saveBlockLock.lock()
        defer { saveBlockLock.unlock() }
        return _hardFailure != nil
    }

    public var libraryReadFailureReason: String? {
        saveBlockLock.lock()
        defer { saveBlockLock.unlock() }
        if case .failed(let reason)? = _hardFailure { return reason }
        return nil
    }

    /// §0.3: user-driven recovery — stop refusing saves. The next save replaces whatever is on
    /// disk, so callers must confirm first. That save still keeps a copy: readable bytes go to a
    /// rolling backup, and a file that cannot be read is preserved as a safety copy or not
    /// replaced at all.
    public func clearLibraryReadFailure() {
        saveBlockLock.lock()
        _hardFailure = nil
        _saveBlocked = nil
        saveBlockLock.unlock()
        publishSaveFailure(nil)
    }

    /// §0.3: the single deliberate escape hatch that bypasses the hard-fail latch
    /// and the digest guard. Nothing on the load path may call this.
    ///
    /// The file it replaces is kept first, as a `pre-overwrite` backup of its raw bytes — or,
    /// when they cannot be read, a hard link (or a copy, when a link is impossible) in the backup
    /// directory. The live path is not renamed aside, so a crash before the overwrite commits
    /// still leaves the pre-overwrite bytes there. When no backup can be made nothing is written:
    /// the result is `.failed`, the read-failure latch stays set, and the original file is
    /// untouched. The keep happens in `writeGroupsToDisk(force:)`, so no caller can reach the
    /// forced write without it.
    @discardableResult
    public func forceOverwriteLibrary(with groups: [SnippetGroup]) -> OverwriteResult {
        let sanitized = Self.sanitizeGroups(groups)
        let write = writeGroupsToDisk(sanitized, force: true, bypassHardFailure: true)
        guard write.outcome.didSave else {
            publishSaveFailure(write.outcome)
            return OverwriteResult(outcome: write.outcome, backupURL: nil)
        }
        saveBlockLock.lock()
        _hardFailure = nil
        saveBlockLock.unlock()

        lock.lock()
        _cachedGroups = sanitized
        let snippetListeners = listeners
        let groupListenersCopy = groupListeners
        lock.unlock()

        let failureNotify = recordSaveFailureNotification(nil)
        let flat = sanitized.flatMap(\.snippets)
        deliverListenersOnMain { [weak self] in
            failureNotify?()
            for listener in snippetListeners.values { listener(flat) }
            if let self {
                self.notifyGroupListeners(groupListenersCopy, groups: sanitized, origin: .localMutation)
            } else {
                for listener in groupListenersCopy.values { listener(sanitized) }
            }
        }
        return OverwriteResult(outcome: write.outcome, backupURL: write.backupURL)
    }

    func recordSaveFailureNotification(_ outcome: SaveOutcome?) -> (() -> Void)? {
        saveBlockLock.lock()
        let changed = _lastSaveFailure != outcome
        _lastSaveFailure = outcome
        saveBlockLock.unlock()
        guard changed else { return nil }

        lock.lock()
        let observers = saveFailureListeners
        lock.unlock()
        guard !observers.isEmpty else { return nil }
        return {
            for observer in observers.values { observer(outcome) }
        }
    }

    func publishSaveFailure(_ outcome: SaveOutcome?) {
        guard let notify = recordSaveFailureNotification(outcome) else { return }
        deliverListenersOnMain(notify)
    }

    func recordBackupWarningNotification(_ reason: String?) -> (() -> Void)? {
        saveBlockLock.lock()
        let changed = _lastBackupWarning != reason
        _lastBackupWarning = reason
        saveBlockLock.unlock()
        guard changed else { return nil }

        lock.lock()
        let observers = backupWarningListeners
        lock.unlock()
        guard !observers.isEmpty else { return nil }
        return {
            for observer in observers.values { observer(reason) }
        }
    }

    func publishBackupWarning(_ reason: String?) {
        guard let notify = recordBackupWarningNotification(reason) else { return }
        deliverListenersOnMain(notify)
    }
}
