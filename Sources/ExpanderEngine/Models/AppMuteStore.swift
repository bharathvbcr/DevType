import Foundation

/// Per-app mute denylist persisted under Application Support.
public final class AppMuteStore {
    public static let shared = AppMuteStore(ruleStore: .shared)

    private let backingRuleStore: AppRuleStore?
    private let explicitFileURL: URL?
    /// Where `muted-apps.json` lives whenever the library is not a `.devtype` package: the
    /// Application Support directory every earlier build used. A loose synced `.json` library
    /// never takes the mute list with it, so an upgrade keeps reading the user's existing file.
    private let localDirectory: URL
    private var adoptedDirectory: URL?
    private let lock = NSLock()
    /// Serializes disk persistence so the write order equals the mutation order.
    /// The mutation happens under `lock` and its write is *enqueued* under the
    /// same lock (the FIFO queue then makes disk order equal enqueue order), while
    /// the I/O itself runs off-lock and callers wait only until their own write
    /// has landed. See `persistSynchronized`.
    private let persistenceQueue = DispatchQueue(label: "devtype.mutestore.persist", qos: .utility)
    private var mutedBundleIDs: Set<String> = []
    private var listeners: [() -> Void] = []
    private var watcher: StoreWatching?

    /// Test seam: replaces the disk persistence step so ordering properties can be
    /// observed without depending on real I/O timing. `nil` (the default) means
    /// production saves.
    var persistOverride: ((_ ids: Set<String>, _ fileURL: URL) -> Void)?

    /// Test seam: supplies DevType's own bundle identifier for self-exclusion checks.
    var selfBundleIdentifierProvider: () -> String? = { Bundle.main.bundleIdentifier }

    /// Test seam: supplies the live frontmost application's bundle identifier for `muteFrontmost()`.
    var frontmostBundleIdentifierProvider: () -> String? = {
        AXContextChecker.shared.frontmostApplicationBundleIdentifier()
    }

    /// True when this facade delegates all reads and writes to an `AppRuleStore`.
    var isBackedByRuleStore: Bool { backingRuleStore != nil }

    /// Creates a compatibility facade backed by `ruleStore`.
    public init(ruleStore: AppRuleStore) {
        self.backingRuleStore = ruleStore
        self.explicitFileURL = nil
        self.localDirectory = SupportDirectory.devType
    }

    public init(fileURL: URL? = nil, localDirectory: URL = SupportDirectory.devType) {
        self.backingRuleStore = nil
        self.localDirectory = localDirectory
        if let fileURL {
            let parent = fileURL.deletingLastPathComponent()
            try? FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
            self.explicitFileURL = fileURL
        } else {
            self.explicitFileURL = nil
        }
        let initialURL = resolvedFileURL()
        if explicitFileURL == nil {
            try? FileManager.default.createDirectory(
                at: initialURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
        }
        mutedBundleIDs = Self.loadFromDisk(fileURL: initialURL)
    }

    public var activeFileURL: URL {
        if let backingRuleStore { return backingRuleStore.activeFileURL }
        return resolvedFileURL()
    }

    /// The active library's `.devtype` package when there is one, otherwise `localDirectory`.
    private func defaultDirectory() -> URL {
        if let active = SnippetStore.activeLibraryDirectory, LibraryPackage.isPackageURL(active) {
            return active
        }
        return localDirectory
    }

    /// True while the list is read from and written to a `.devtype` package.
    public var isFollowingLibraryPackage: Bool {
        if let backingRuleStore { return backingRuleStore.isFollowingLibraryPackage }
        return explicitFileURL == nil && LibraryPackage.isPackageURL(resolvedFileURL().deletingLastPathComponent())
    }

    private func resolvedFileURL() -> URL {
        lock.lock()
        let pinned = explicitFileURL
        let adopted = adoptedDirectory
        lock.unlock()

        if let pinned { return pinned }
        if let adopted {
            return adopted.appendingPathComponent(LibraryPackage.mutedAppsFileName)
        }
        return defaultDirectory().appendingPathComponent(LibraryPackage.mutedAppsFileName)
    }

    /// The library left its `.devtype` package (Stop Syncing, or a link to a loose `.json`).
    /// The mute list returns to `localDirectory`, carrying the package's current list there so
    /// mutes made while syncing are kept. A store that was not following a package is untouched.
    public func releaseLibraryPackage() {
        if let backingRuleStore {
            backingRuleStore.releaseLibraryPackage()
            return
        }
        guard isFollowingLibraryPackage else { return }
        adoptLibraryDirectory(localDirectory, migrateExisting: true)
    }

    /// Switches the active mute store to `directory` (typically a `.devtype` package or the
    /// default local support directory). Pinned test instances ignore relocation.
    ///
    /// - Parameters:
    ///   - directory: Target directory containing `muted-apps.json`.
    ///   - migrateExisting: When `true` (Move / Stop Syncing), writes the current in-memory set
    ///     into `directory/muted-apps.json` if absent or when overwriting. When `false` (Link),
    ///     adopts whatever `directory/muted-apps.json` holds on disk.
    public func adoptLibraryDirectory(_ directory: URL, migrateExisting: Bool = true) {
        if let backingRuleStore {
            backingRuleStore.adoptLibraryDirectory(directory, migrateExisting: migrateExisting)
            return
        }
        lock.lock()
        guard explicitFileURL == nil else {
            lock.unlock()
            return
        }
        let targetURL = directory.appendingPathComponent(LibraryPackage.mutedAppsFileName)
        adoptedDirectory = directory
        let currentSnapshot = mutedBundleIDs
        let currentListeners = listeners
        let override = persistOverride
        lock.unlock()

        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        if migrateExisting {
            let written = DispatchSemaphore(value: 0)
            persistenceQueue.async {
                if let override {
                    override(currentSnapshot, targetURL)
                } else {
                    Self.saveToDisk(currentSnapshot, fileURL: targetURL)
                }
                written.signal()
            }
            _ = written.wait(timeout: .now() + Self.persistTimeout)
        } else {
            let loaded = Self.loadFromDisk(fileURL: targetURL)
            lock.lock()
            mutedBundleIDs = loaded
            lock.unlock()
        }

        restartWatcherIfNeeded(for: directory)
        currentListeners.forEach { $0() }
    }

    /// Replaces the entire muted-apps list (used when importing a `.devtype` package backup).
    public func replaceAll(_ bundleIDs: [String]) {
        if let backingRuleStore {
            backingRuleStore.replaceMutedApps(bundleIDs)
            return
        }
        let sanitized = Set(
            bundleIDs
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty && !isSelfBundleIdentifier($0) }
        )
        persistSynchronized { locked in
            locked = sanitized
        }
    }

    /// Merges imported muted bundle identifiers into the existing muted-apps list without
    /// wiping existing local entries. Trims whitespace, filters empty strings and DevType's
    /// own bundle identifier, and deduplicates case-insensitively.
    ///
    /// - Returns: The number of newly added bundle identifiers.
    @discardableResult
    public func merge(_ bundleIDs: [String]) -> Int {
        if let backingRuleStore {
            return backingRuleStore.mergeMutedApps(bundleIDs)
        }
        let sanitized = bundleIDs
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && !isSelfBundleIdentifier($0) }
        guard !sanitized.isEmpty else { return 0 }

        var addedCount = 0
        persistSynchronized { locked in
            for bundleID in sanitized where !locked.contains(where: { $0.caseInsensitiveCompare(bundleID) == .orderedSame }) {
                locked.insert(bundleID)
                addedCount += 1
            }
        }
        return addedCount
    }

    /// Reloads `muted-apps.json` from disk through `NSFileCoordinator` and notifies listeners
    /// if the set changed (for example after another Mac synced changes to the `.devtype` package).
    public func reloadFromDisk() {
        if let backingRuleStore {
            backingRuleStore.reloadFromDisk()
            return
        }
        let url = resolvedFileURL()
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        let loaded = Self.loadFromDisk(fileURL: url)
        lock.lock()
        let changed = loaded != mutedBundleIDs
        if changed {
            mutedBundleIDs = loaded
        }
        let currentListeners = listeners
        lock.unlock()
        if changed {
            if Thread.isMainThread {
                currentListeners.forEach { $0() }
            } else {
                DispatchQueue.main.async {
                    currentListeners.forEach { $0() }
                }
            }
        }
    }

    private func restartWatcherIfNeeded(for directory: URL) {
        lock.lock()
        watcher?.stop()
        if LibraryPackage.isPackageURL(directory) {
            let newWatcher = DirectoryWatcher(directoryURL: directory)
            newWatcher.onChange = { [weak self] in
                self?.reloadFromDisk()
            }
            newWatcher.start()
            watcher = newWatcher
        } else {
            watcher = nil
        }
        lock.unlock()
    }

    public func addListener(_ listener: @escaping () -> Void) {
        if let backingRuleStore {
            backingRuleStore.addListener(listener)
            return
        }
        lock.lock()
        listeners.append(listener)
        lock.unlock()
    }

    public func isSelfBundleIdentifier(_ bundleID: String) -> Bool {
        if let backingRuleStore {
            return backingRuleStore.isSelfBundleIdentifier(bundleID)
        }
        let trimmed = bundleID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let selfID = selfBundleIdentifierProvider()?
                  .trimmingCharacters(in: .whitespacesAndNewlines),
              !selfID.isEmpty else {
            return false
        }
        return trimmed.caseInsensitiveCompare(selfID) == .orderedSame
    }

    public func isMuted(_ bundleID: String) -> Bool {
        if let backingRuleStore {
            return backingRuleStore.isBlocked(bundleID)
        }
        guard !bundleID.isEmpty, !isSelfBundleIdentifier(bundleID) else { return false }
        lock.lock()
        defer { lock.unlock() }
        if mutedBundleIDs.contains(bundleID) { return true }
        return mutedBundleIDs.contains { $0.caseInsensitiveCompare(bundleID) == .orderedSame }
    }

    public func allMuted() -> [String] {
        if let backingRuleStore {
            return backingRuleStore.mutedBundleIDs()
        }
        lock.lock()
        defer { lock.unlock() }
        return mutedBundleIDs.sorted()
    }

    /// Bounded diagnostic view of the mute set. Production reports need the complete observed
    /// count, but copying and sorting every persisted identifier lets a hostile/imported file make
    /// report construction allocate in proportion to the whole set. Select only the stable
    /// lexicographic prefix while locked, then sort that bounded subset.
    func mutedIdentifierProjection(
        limit: Int
    ) -> (identifiers: [String], observedCount: Int) {
        if let backingRuleStore {
            return backingRuleStore.mutedIdentifierProjection(limit: limit)
        }
        let resolvedLimit = max(0, limit)
        var retained: [String] = []
        retained.reserveCapacity(min(resolvedLimit, 64))
        var observedCount = 0

        lock.lock()
        for identifier in mutedBundleIDs {
            if observedCount < Int.max { observedCount += 1 }
            guard resolvedLimit > 0 else { continue }
            if retained.count < resolvedLimit {
                retained.append(identifier)
                continue
            }
            guard let greatestIndex = retained.indices.max(by: {
                retained[$0] < retained[$1]
            }), identifier < retained[greatestIndex] else { continue }
            retained[greatestIndex] = identifier
        }
        lock.unlock()

        retained.sort()
        return (retained, observedCount)
    }

    public func mute(_ bundleID: String) {
        if let backingRuleStore {
            backingRuleStore.setEnabled(false, for: bundleID)
            return
        }
        let trimmed = bundleID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !isSelfBundleIdentifier(trimmed) else { return }
        persistSynchronized { locked in
            if !locked.contains(where: { $0.caseInsensitiveCompare(trimmed) == .orderedSame }) {
                locked.insert(trimmed)
            }
        }
        // Listeners fire after the write lands, as they always have.
    }

    public func unmute(_ bundleID: String) {
        if let backingRuleStore {
            backingRuleStore.setEnabled(true, for: bundleID)
            return
        }
        let trimmed = bundleID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        persistSynchronized { locked in
            locked = locked.filter { $0.caseInsensitiveCompare(trimmed) != .orderedSame }
        }
    }

    /// Applies one mutation under `lock`, persists the resulting set on
    /// `persistenceQueue`, and returns only once that write has landed.
    ///
    /// The enqueue happens while `lock` is held, so queue order equals mutation
    /// order and the FIFO queue makes disk order equal queue order — last write
    /// wins. Before this, the write ran unlocked on whatever thread called in,
    /// so two writers could persist out of order and an older snapshot could win
    /// the file. The caller waits outside the lock for the queued write: the
    /// historical contract is that `mute`/`unmute` return with the file already
    /// updated (a fresh instance reads back what was just written), and the
    /// payloads are tiny, so the wait is the cost the old synchronous write paid
    /// anyway — just off the lock and correctly ordered.
    /// Ceiling on the synchronous wait for a mute write. Generous for a payload measured in
    /// bytes: this exists to convert a hang into a logged degradation, not to police latency.
    static let persistTimeout: TimeInterval = 2.0

    private func persistSynchronized(_ mutate: (inout Set<String>) -> Void) {
        let written = DispatchSemaphore(value: 0)
        lock.lock()
        mutate(&mutedBundleIDs)
        let snapshot = mutedBundleIDs
        let currentListeners = listeners
        // Snapshot both by value: an override swapped in later applies to later
        // writes only, and the resolved URL matches the active package at enqueue time.
        let override = persistOverride
        let url: URL
        if let pinned = explicitFileURL {
            url = pinned
        } else if let adopted = adoptedDirectory {
            url = adopted.appendingPathComponent(LibraryPackage.mutedAppsFileName)
        } else {
            url = defaultDirectory().appendingPathComponent(LibraryPackage.mutedAppsFileName)
        }
        persistenceQueue.async {
            if let override {
                override(snapshot, url)
            } else {
                Self.saveToDisk(snapshot, fileURL: url)
            }
            written.signal()
        }
        lock.unlock()
        // Bounded, for the same reason §1.3 bounded the inject queue's `group.wait()`: this is
        // reached from menu actions on the main thread, and an untimed wait turns one stalled
        // write — a full disk, a network-mounted home directory, a wedged persist override —
        // into a permanently beachballed app with nothing in the log. The mutation is already
        // live in memory, so on timeout the mute still takes effect and the listeners still
        // fire; only the on-disk copy is late, and the next write supersedes it.
        if written.wait(timeout: .now() + Self.persistTimeout) == .timedOut {
            DevTypeLog.app.error(
                "[Mute] persist did not land within \(Self.persistTimeout, privacy: .public)s — the in-memory change stands, the file is behind"
            )
        }
        currentListeners.forEach { $0() }
    }

    public func muteFrontmost() -> String? {
        guard let id = frontmostBundleIdentifierProvider()?
            .trimmingCharacters(in: .whitespacesAndNewlines),
            !id.isEmpty,
            !isSelfBundleIdentifier(id) else {
            return nil
        }
        mute(id)
        return id
    }

    private static func loadFromDisk(fileURL: URL) -> Set<String> {
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            return []
        }
        if let data = try? LibraryPackage.coordinatedReadMember(
            at: fileURL,
            maxBytes: LibraryPackage.maxSidecarBytes
        ), let decoded = try? JSONDecoder().decode([String].self, from: data) {
            return Set(decoded.filter { !$0.isEmpty })
        }
        let outcome = PersistedFileLoader.load(store: "AppMuteStore", fileURL: fileURL) {
            try JSONDecoder().decode([String].self, from: $0)
        }
        return Set((outcome.value ?? []).filter { !$0.isEmpty })
    }

    private static func saveToDisk(_ ids: Set<String>, fileURL: URL) {
        guard PersistedFileLoader.permitWrite(store: "AppMuteStore", fileURL: fileURL) else { return }
        do {
            let data = try JSONEncoder().encode(ids.sorted())
            try LibraryPackage.coordinatedWriteMember(data, to: fileURL)
        } catch {
            DevTypeLog.store.error(
                "[Store] Failed to save muted apps \(DevTypeLog.errorMetadata(error), privacy: .public)"
            )
        }
    }
}
