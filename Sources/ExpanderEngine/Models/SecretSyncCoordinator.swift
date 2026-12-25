import Foundation

/// Central lifecycle coordinator for encrypted secret sync (`secrets.syncvault`).
///
/// Observes `SnippetStore` group updates, diffs secret snapshots against the last known
/// baseline, persists package-scoped durable deletion tombstones in `SupportDirectory.devType`
/// (`0600`), suppresses feedback loops from remote sync applies, resets cleanly on package
/// relocations without creating false tombstones, and serializes all manual and automatic
/// sync operations on a dedicated serial queue.
public final class SecretSyncCoordinator {
    public enum State: Equatable {
        case idle
        case syncing
        case pendingWhileLocked
        case error(SecretSyncVault.SyncError?)
    }

    public static let defaultDebounceInterval: TimeInterval = 0.3
    public static let defaultTombstoneFileName = "secret-sync-tombstones.json"

    public static let shared = SecretSyncCoordinator(store: .shared)

    // MARK: - Durable Tombstone Persistence

    /// Device-local, package-scoped tombstone store persisted in `SupportDirectory.devType`
    /// with `0600` permissions via `FilePermissions.atomicWrite`. Never written inside `.devtype`
    /// packages and never stores passphrases or secret values.
    final class TombstoneStore {
        private struct PersistedDocument: Codable, Equatable {
            var version: Int
            var packages: [String: [String: Date]]
        }

        private let fileURL: URL
        private let lock = NSLock()
        private var cache: [String: [UUID: Date]]?

        init(fileURL: URL) {
            self.fileURL = fileURL
        }

        func tombstones(for packageURL: URL) -> [UUID: Date] {
            let key = packageURL.standardizedFileURL.path
            lock.lock()
            defer { lock.unlock() }
            let all = loadUnlocked()
            return all[key] ?? [:]
        }

        func recordDeletions(_ ids: [UUID], at date: Date, for packageURL: URL) {
            guard !ids.isEmpty else { return }
            let key = packageURL.standardizedFileURL.path
            lock.lock()
            var all = loadUnlocked()
            var packageMap = all[key] ?? [:]
            var changed = false
            for id in ids {
                if let existing = packageMap[id], existing >= date {
                    continue
                }
                packageMap[id] = date
                changed = true
            }
            guard changed else {
                lock.unlock()
                return
            }
            all[key] = packageMap
            cache = all
            let snapshot = all
            lock.unlock()
            persist(snapshot)
        }

        func pruneTombstones(supersededBy secrets: [UUID: SecretModel], for packageURL: URL) {
            guard !secrets.isEmpty else { return }
            let key = packageURL.standardizedFileURL.path
            lock.lock()
            var all = loadUnlocked()
            guard var packageMap = all[key], !packageMap.isEmpty else {
                lock.unlock()
                return
            }
            var changed = false
            for (id, secret) in secrets {
                if let deletedAt = packageMap[id], secret.updatedAt >= deletedAt {
                    packageMap.removeValue(forKey: id)
                    changed = true
                }
            }
            guard changed else {
                lock.unlock()
                return
            }
            if packageMap.isEmpty {
                all.removeValue(forKey: key)
            } else {
                all[key] = packageMap
            }
            cache = all
            let snapshot = all
            lock.unlock()
            persist(snapshot)
        }

        func clearTombstones(for packageURL: URL) {
            let key = packageURL.standardizedFileURL.path
            lock.lock()
            var all = loadUnlocked()
            guard all.removeValue(forKey: key) != nil else {
                lock.unlock()
                return
            }
            cache = all
            let snapshot = all
            lock.unlock()
            persist(snapshot)
        }

        private func loadUnlocked() -> [String: [UUID: Date]] {
            if let cache { return cache }
            guard let data = try? Data(contentsOf: fileURL) else {
                cache = [:]
                return [:]
            }
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            guard let document = try? decoder.decode(PersistedDocument.self, from: data),
                  document.version == 1 else {
                cache = [:]
                return [:]
            }
            var decoded: [String: [UUID: Date]] = [:]
            for (packagePath, entries) in document.packages {
                var byID: [UUID: Date] = [:]
                for (idString, date) in entries {
                    if let uuid = UUID(uuidString: idString) {
                        byID[uuid] = date
                    }
                }
                if !byID.isEmpty {
                    decoded[packagePath] = byID
                }
            }
            cache = decoded
            return decoded
        }

        private func persist(_ all: [String: [UUID: Date]]) {
            var encodedPackages: [String: [String: Date]] = [:]
            for (packagePath, entries) in all where !entries.isEmpty {
                var byString: [String: Date] = [:]
                for (id, date) in entries {
                    byString[id.uuidString] = date
                }
                encodedPackages[packagePath] = byString
            }
            let document = PersistedDocument(version: 1, packages: encodedPackages)
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.sortedKeys]
            do {
                let data = try encoder.encode(document)
                let parent = fileURL.deletingLastPathComponent()
                try FileManager.default.createDirectory(
                    at: parent,
                    withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700]
                )
                try FilePermissions.atomicWrite(data, to: fileURL)
            } catch {
                DevTypeLog.store.error(
                    "[SecretSync] Failed to persist durable tombstones \(DevTypeLog.errorMetadata(error), privacy: .public)"
                )
            }
        }
    }

    // MARK: - Properties

    private let store: SnippetStore
    private let tombstoneStore: TombstoneStore
    private let debounceInterval: TimeInterval
    private let iterations: Int
    private let nowProvider: () -> Date
    private let syncQueue = DispatchQueue(label: "devtype.secret-sync.coordinator", qos: .utility)

    private let stateLock = NSLock()
    private var groupListenerToken: UUID?
    private var hasBaseline = false
    private var trackedPackageURL: URL?
    private var lastKnownSecrets: [UUID: SecretModel] = [:]
    private var pendingPushWorkItem: DispatchWorkItem?
    private var pendingPushPackageURL: URL?
    private var isShuttingDown = false
    private var _state: State = .idle
    private var stateObservers: [UUID: (State) -> Void] = [:]

    /// Test hook invoked on `syncQueue` after each automatic background push finishes.
    var onBackgroundPushCompleted: ((Bool) -> Void)?

    public var state: State {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _state
    }

    public init(
        store: SnippetStore,
        tombstoneFileURL: URL = SupportDirectory.file(SecretSyncCoordinator.defaultTombstoneFileName),
        debounceInterval: TimeInterval = SecretSyncCoordinator.defaultDebounceInterval,
        iterations: Int = SecretSyncVault.defaultIterations,
        now: @escaping () -> Date = Date.init
    ) {
        self.store = store
        self.tombstoneStore = TombstoneStore(fileURL: tombstoneFileURL)
        self.debounceInterval = debounceInterval
        self.iterations = iterations
        self.nowProvider = now
    }

    deinit {
        stateLock.lock()
        let token = groupListenerToken
        groupListenerToken = nil
        pendingPushWorkItem?.cancel()
        pendingPushWorkItem = nil
        pendingPushPackageURL = nil
        stateLock.unlock()
        if let token {
            store.removeListener(token: token)
        }
    }

    // MARK: - Lifecycle

    /// Begins observing `SnippetStore` group updates. Idempotent.
    public func start() {
        stateLock.lock()
        guard groupListenerToken == nil, !isShuttingDown else {
            stateLock.unlock()
            return
        }
        stateLock.unlock()

        let token = store.addGroupListener { [weak self] groups in
            self?.handleGroupUpdate(groups)
        }

        stateLock.lock()
        if groupListenerToken == nil && !isShuttingDown {
            groupListenerToken = token
            stateLock.unlock()
        } else {
            stateLock.unlock()
            store.removeListener(token: token)
        }
    }

    /// Unregisters store observers, cancels any pending debounce timer, and synchronously
    /// drains `syncQueue` (flushing any pending unlocked push before app exit).
    public func flushAndShutdownForTermination() {
        stateLock.lock()
        isShuttingDown = true
        let token = groupListenerToken
        groupListenerToken = nil
        pendingPushWorkItem?.cancel()
        pendingPushWorkItem = nil
        let pendingPackageURL = pendingPushPackageURL
        pendingPushPackageURL = nil
        stateLock.unlock()

        if let token {
            store.removeListener(token: token)
        }

        syncQueue.sync {
            guard let packageURL = pendingPackageURL,
                  SecretSyncVault.hasSyncVault(in: packageURL),
                  SecretSyncVault.isUnlocked(for: packageURL) else {
                return
            }
            self.executePushIfUnlockedOnSyncQueue(in: packageURL)
        }
    }

    // MARK: - State Observation

    @discardableResult
    public func addStateObserver(_ observer: @escaping (State) -> Void) -> UUID {
        let token = UUID()
        stateLock.lock()
        stateObservers[token] = observer
        let current = _state
        stateLock.unlock()
        observer(current)
        return token
    }

    public func removeStateObserver(_ token: UUID) {
        stateLock.lock()
        stateObservers.removeValue(forKey: token)
        stateLock.unlock()
    }

    /// Returns the durable deletion tombstones currently persisted for `packageURL`.
    public func durableTombstones(for packageURL: URL) -> [UUID: Date] {
        tombstoneStore.tombstones(for: packageURL)
    }

    // MARK: - Serialized Manual Operations

    public func enableSync(
        in packageURL: URL,
        passphrase: String,
        secretStore: SecretStore? = nil,
        iterations: Int? = nil,
        completion: @escaping (Result<SecretSyncVault.ReconciliationResult, Error>) -> Void
    ) {
        let resolvedIterations = iterations ?? self.iterations
        cancelPendingDebouncedPush()
        syncQueue.async { [weak self] in
            guard let self else { return }
            self.publishState(.syncing)
            let tombstones = self.tombstoneStore.tombstones(for: packageURL)
            let outcome = Result<SecretSyncVault.ReconciliationResult, Error> {
                try SecretSyncVault.enableSync(
                    in: packageURL,
                    passphrase: passphrase,
                    snippetStore: self.store,
                    secretStore: secretStore,
                    iterations: resolvedIterations,
                    now: self.nowProvider(),
                    additionalTombstones: tombstones
                )
            }
            switch outcome {
            case .success:
                self.refreshBaselineFromStore(for: packageURL)
                self.publishState(.idle)
            case .failure(let error):
                self.publishState(.error(error as? SecretSyncVault.SyncError))
            }
            DispatchQueue.main.async {
                completion(outcome)
            }
        }
    }

    public func unlockAndReconcile(
        in packageURL: URL,
        passphrase: String,
        secretStore: SecretStore? = nil,
        iterations: Int? = nil,
        completion: @escaping (Result<SecretSyncVault.ReconciliationResult, Error>) -> Void
    ) {
        let resolvedIterations = iterations ?? self.iterations
        cancelPendingDebouncedPush()
        syncQueue.async { [weak self] in
            guard let self else { return }
            self.publishState(.syncing)
            let tombstones = self.tombstoneStore.tombstones(for: packageURL)
            let outcome = Result<SecretSyncVault.ReconciliationResult, Error> {
                try SecretSyncVault.reconcileFromPackage(
                    at: packageURL,
                    passphrase: passphrase,
                    snippetStore: self.store,
                    secretStore: secretStore,
                    iterations: resolvedIterations,
                    now: self.nowProvider(),
                    additionalTombstones: tombstones
                )
            }
            switch outcome {
            case .success:
                self.refreshBaselineFromStore(for: packageURL)
                self.publishState(.idle)
            case .failure(let error):
                self.publishState(.error(error as? SecretSyncVault.SyncError))
            }
            DispatchQueue.main.async {
                completion(outcome)
            }
        }
    }

    public func syncNow(
        in packageURL: URL,
        secretStore: SecretStore? = nil,
        iterations: Int? = nil,
        completion: @escaping (Result<SecretSyncVault.ReconciliationResult, Error>) -> Void
    ) {
        let resolvedIterations = iterations ?? self.iterations
        cancelPendingDebouncedPush()
        syncQueue.async { [weak self] in
            guard let self else { return }
            self.publishState(.syncing)
            let tombstones = self.tombstoneStore.tombstones(for: packageURL)
            let outcome = Result<SecretSyncVault.ReconciliationResult, Error> {
                guard let result = try SecretSyncVault.reconcileIfUnlocked(
                    in: packageURL,
                    snippetStore: self.store,
                    secretStore: secretStore,
                    iterations: resolvedIterations,
                    now: self.nowProvider(),
                    additionalTombstones: tombstones
                ) else {
                    throw SecretSyncVault.SyncError.authenticationFailed
                }
                return result
            }
            switch outcome {
            case .success:
                self.refreshBaselineFromStore(for: packageURL)
                self.publishState(.idle)
            case .failure(let error):
                self.publishState(.error(error as? SecretSyncVault.SyncError))
            }
            DispatchQueue.main.async {
                completion(outcome)
            }
        }
    }

    /// Re-encrypts the unlocked sync vault under `newPassphrase` on the sync queue, so no push or
    /// pull runs beside it. On failure the vault keeps its old passphrase.
    public func changePassphrase(
        in packageURL: URL,
        newPassphrase: String,
        secretStore: SecretStore? = nil,
        iterations: Int? = nil,
        completion: @escaping (Result<SecretSyncVault.ReconciliationResult, Error>) -> Void
    ) {
        let resolvedIterations = iterations ?? self.iterations
        cancelPendingDebouncedPush()
        syncQueue.async { [weak self] in
            guard let self else { return }
            self.publishState(.syncing)
            let tombstones = self.tombstoneStore.tombstones(for: packageURL)
            let outcome = Result<SecretSyncVault.ReconciliationResult, Error> {
                try SecretSyncVault.changePassphrase(
                    in: packageURL,
                    newPassphrase: newPassphrase,
                    snippetStore: self.store,
                    secretStore: secretStore,
                    iterations: resolvedIterations,
                    now: self.nowProvider(),
                    additionalTombstones: tombstones
                )
            }
            switch outcome {
            case .success:
                self.refreshBaselineFromStore(for: packageURL)
                self.publishState(.idle)
            case .failure(let error):
                self.publishState(.error(error as? SecretSyncVault.SyncError))
            }
            DispatchQueue.main.async {
                completion(outcome)
            }
        }
    }

    /// With `refusingUnseenChanges`, fails with `.unseenVaultChanges` and keeps a vault that
    /// another Mac changed since this one last read it.
    public func disableSync(
        in packageURL: URL,
        secretStore: SecretStore? = nil,
        refusingUnseenChanges: Bool = false,
        completion: @escaping (Result<Void, Error>) -> Void
    ) {
        let resolvedSecretStore = secretStore ?? store.secretStore
        cancelPendingDebouncedPush()
        syncQueue.async { [weak self] in
            guard let self else { return }
            self.publishState(.syncing)
            let outcome = Result<Void, Error> {
                try SecretSyncVault.disableSync(
                    in: packageURL,
                    secretStore: resolvedSecretStore,
                    refusingUnseenChanges: refusingUnseenChanges
                )
            }
            switch outcome {
            case .success:
                self.tombstoneStore.clearTombstones(for: packageURL)
                SecretBackupPreferences(defaults: self.store.deviceDefaults).forgetSyncedCopy(in: packageURL)
                self.publishState(.idle)
            case .failure(SecretSyncVault.SyncError.unseenVaultChanges):
                // Not a sync failure: nothing was touched, and the caller asks the user again.
                self.publishState(.idle)
            case .failure(let error):
                self.publishState(.error(error as? SecretSyncVault.SyncError))
            }
            DispatchQueue.main.async {
                completion(outcome)
            }
        }
    }

    // MARK: - Store Observation & Snapshot Diffing

    private func handleGroupUpdate(_ groups: [SnippetGroup]) {
        let currentPackageURL = store.activePackageURL?.standardizedFileURL
        let currentSecrets = Self.secretSnapshot(from: groups)
        let origin = store.currentGroupNotificationOrigin

        stateLock.lock()
        if isShuttingDown {
            stateLock.unlock()
            return
        }

        // First observation establishes the baseline without diffing or emitting tombstones.
        if !hasBaseline {
            hasBaseline = true
            trackedPackageURL = currentPackageURL
            lastKnownSecrets = currentSecrets
            stateLock.unlock()
            updateInitialState(for: currentPackageURL)
            return
        }

        let previousPackageURL = trackedPackageURL
        let packageChanged = previousPackageURL != currentPackageURL

        // Package relocation or active package switch: lock old package, reset baseline, zero tombstones.
        if origin == .relocation || packageChanged {
            pendingPushWorkItem?.cancel()
            pendingPushWorkItem = nil
            pendingPushPackageURL = nil
            trackedPackageURL = currentPackageURL
            lastKnownSecrets = currentSecrets
            stateLock.unlock()

            if let previousPackageURL, previousPackageURL != currentPackageURL {
                SecretSyncVault.lock(packageURL: previousPackageURL)
            }
            updateInitialState(for: currentPackageURL)
            return
        }

        // Remote sync apply, external reload, or conflict resolution: adopt snapshot without
        // emitting tombstones or scheduling a redundant push loop.
        switch origin {
        case .remoteSyncApply, .externalReload, .conflictResolution, .initial:
            lastKnownSecrets = currentSecrets
            stateLock.unlock()
            return
        case .localMutation, .relocation:
            break
        }

        // Verified local mutation on the same active package: diff against last known snapshot.
        let previousSecrets = lastKnownSecrets
        lastKnownSecrets = currentSecrets
        stateLock.unlock()

        let removedIDs = previousSecrets.keys.filter { currentSecrets[$0] == nil }
        let hasAdditionsOrEdits = currentSecrets.contains { id, model in
            previousSecrets[id] != model
        }
        guard !removedIDs.isEmpty || hasAdditionsOrEdits else {
            return
        }

        guard let packageURL = currentPackageURL else {
            return
        }

        let now = nowProvider()
        if !removedIDs.isEmpty {
            tombstoneStore.recordDeletions(removedIDs, at: now, for: packageURL)
        }
        if hasAdditionsOrEdits {
            tombstoneStore.pruneTombstones(supersededBy: currentSecrets, for: packageURL)
        }

        guard SecretSyncVault.hasSyncVault(in: packageURL) else {
            return
        }

        if SecretSyncVault.isUnlocked(for: packageURL) {
            scheduleDebouncedPush(for: packageURL)
        } else {
            publishState(.pendingWhileLocked)
        }
    }

    private func updateInitialState(for packageURL: URL?) {
        guard let packageURL,
              SecretSyncVault.hasSyncVault(in: packageURL),
              !SecretSyncVault.isUnlocked(for: packageURL),
              !tombstoneStore.tombstones(for: packageURL).isEmpty else {
            publishState(.idle)
            return
        }
        publishState(.pendingWhileLocked)
    }

    private func scheduleDebouncedPush(for packageURL: URL) {
        let workItem = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.stateLock.lock()
            let shuttingDown = self.isShuttingDown
            self.pendingPushWorkItem = nil
            self.pendingPushPackageURL = nil
            self.stateLock.unlock()
            guard !shuttingDown else { return }
            self.executePushIfUnlockedOnSyncQueue(in: packageURL)
        }

        stateLock.lock()
        guard !isShuttingDown else {
            stateLock.unlock()
            return
        }
        pendingPushWorkItem?.cancel()
        pendingPushWorkItem = workItem
        pendingPushPackageURL = packageURL
        stateLock.unlock()

        syncQueue.asyncAfter(deadline: .now() + debounceInterval, execute: workItem)
    }

    private func cancelPendingDebouncedPush() {
        stateLock.lock()
        pendingPushWorkItem?.cancel()
        pendingPushWorkItem = nil
        pendingPushPackageURL = nil
        stateLock.unlock()
    }

    private func executePushIfUnlockedOnSyncQueue(in packageURL: URL) {
        guard SecretSyncVault.hasSyncVault(in: packageURL),
              SecretSyncVault.isUnlocked(for: packageURL) else {
            onBackgroundPushCompleted?(false)
            return
        }
        publishState(.syncing)
        let tombstones = tombstoneStore.tombstones(for: packageURL)
        do {
            let pushed = try SecretSyncVault.pushLocalChangesIfUnlocked(
                in: packageURL,
                snippetStore: store,
                iterations: iterations,
                now: nowProvider(),
                additionalTombstones: tombstones
            )
            refreshBaselineFromStore(for: packageURL)
            publishState(.idle)
            onBackgroundPushCompleted?(pushed)
        } catch {
            DevTypeLog.store.error(
                "[SecretSync] Background push failed \(DevTypeLog.errorMetadata(error), privacy: .public)"
            )
            publishState(.error(error as? SecretSyncVault.SyncError))
            onBackgroundPushCompleted?(false)
        }
    }

    private func refreshBaselineFromStore(for packageURL: URL) {
        let currentSecrets = Self.secretSnapshot(from: store.loadGroups())
        stateLock.lock()
        if trackedPackageURL == packageURL.standardizedFileURL {
            lastKnownSecrets = currentSecrets
        }
        stateLock.unlock()
    }

    private func publishState(_ newState: State) {
        stateLock.lock()
        let changed = _state != newState
        _state = newState
        let observers = stateObservers
        stateLock.unlock()
        guard changed, !observers.isEmpty else { return }
        let deliver = {
            for observer in observers.values {
                observer(newState)
            }
        }
        if Thread.isMainThread {
            deliver()
        } else {
            DispatchQueue.main.async(execute: deliver)
        }
    }

    private static func secretSnapshot(from groups: [SnippetGroup]) -> [UUID: SecretModel] {
        let secrets = SnippetDocument(groups: groups).secrets
        var snapshot: [UUID: SecretModel] = [:]
        snapshot.reserveCapacity(secrets.count)
        for secret in secrets {
            snapshot[secret.id] = secret
        }
        return snapshot
    }
}
