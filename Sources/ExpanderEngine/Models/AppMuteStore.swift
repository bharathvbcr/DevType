import Foundation

/// Global app-filtering mode for `AppMuteStore`.
public enum AppMuteFilterMode: String, Codable, CaseIterable, Equatable, Sendable {
    /// Expand in all apps except those listed (default; persisted as a plain `[String]` array).
    case denylist
    /// Expand only in listed apps; all unlisted apps are treated as muted.
    case allowlist
}

/// Portable snapshot persisted as `muted-apps.json` inside Application Support or a `.devtype`
/// package. While in default `.denylist` mode, `AppMuteStore.encodeSnapshot(_:)` writes a plain
/// `[String]` JSON array so older installs continue reading denylists without disruption.
public struct AppMuteSnapshot: Codable, Equatable, Sendable {
    public var mode: AppMuteFilterMode
    public var bundleIDs: [String]

    public init(mode: AppMuteFilterMode = .denylist, bundleIDs: [String] = []) {
        self.mode = mode
        self.bundleIDs = bundleIDs
    }

    private enum CodingKeys: String, CodingKey {
        case mode
        case bundleIDs
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        mode = try container.decodeIfPresent(AppMuteFilterMode.self, forKey: .mode) ?? .denylist
        bundleIDs = try container.decodeIfPresent([String].self, forKey: .bundleIDs) ?? []
    }
}

/// Global per-app filter list (denylist or allowlist) persisted under Application Support or
/// inside an active `.devtype` package.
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
    private var filterMode: AppMuteFilterMode = .denylist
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

    /// The rule store holding site and window rules, when this facade is backed by one.
    var contextRuleStore: AppRuleStore? { backingRuleStore }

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
        let loaded = Self.loadFromDisk(fileURL: initialURL)
        filterMode = loaded.mode
        mutedBundleIDs = Set(loaded.bundleIDs)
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
        let currentSnapshot = AppMuteSnapshot(mode: filterMode, bundleIDs: mutedBundleIDs.sorted())
        let currentIDs = mutedBundleIDs
        let currentListeners = listeners
        let override = persistOverride
        lock.unlock()

        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        if migrateExisting {
            let written = DispatchSemaphore(value: 0)
            persistenceQueue.async {
                if let override {
                    override(currentIDs, targetURL)
                } else {
                    Self.saveToDisk(currentSnapshot, fileURL: targetURL)
                }
                written.signal()
            }
            _ = written.wait(timeout: .now() + Self.persistTimeout)
        } else {
            let loaded = Self.loadFromDisk(fileURL: targetURL)
            lock.lock()
            filterMode = loaded.mode
            mutedBundleIDs = Set(loaded.bundleIDs)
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
        persistSynchronized { _, locked in
            locked = sanitized
        }
    }

    /// Replaces both the filter mode and listed bundle IDs (used when restoring a `.devtype`
    /// package snapshot).
    public func replaceAll(_ snapshot: AppMuteSnapshot) {
        if let backingRuleStore {
            backingRuleStore.setFilterMode(snapshot.mode == .allowlist ? .onlyListed : .allExcept)
            backingRuleStore.replaceMutedApps(snapshot.bundleIDs)
            return
        }
        let sanitized = Set(
            snapshot.bundleIDs
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty && !isSelfBundleIdentifier($0) }
        )
        persistSynchronized { mode, locked in
            mode = snapshot.mode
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
        persistSynchronized { _, locked in
            for bundleID in sanitized where !locked.contains(where: { $0.caseInsensitiveCompare(bundleID) == .orderedSame }) {
                locked.insert(bundleID)
                addedCount += 1
            }
        }
        return addedCount
    }

    /// Reloads `muted-apps.json` from disk through `NSFileCoordinator` and notifies listeners
    /// if the mode or set changed (for example after another Mac synced changes to the `.devtype` package).
    public func reloadFromDisk() {
        if let backingRuleStore {
            backingRuleStore.reloadFromDisk()
            return
        }
        let url = resolvedFileURL()
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        let loaded = Self.loadFromDisk(fileURL: url)
        let loadedSet = Set(loaded.bundleIDs)
        lock.lock()
        let changed = loaded.mode != filterMode || loadedSet != mutedBundleIDs
        if changed {
            filterMode = loaded.mode
            mutedBundleIDs = loadedSet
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

    public var mode: AppMuteFilterMode {
        if let backingRuleStore {
            return backingRuleStore.filterMode() == .onlyListed ? .allowlist : .denylist
        }
        lock.lock()
        defer { lock.unlock() }
        return filterMode
    }

    public func setMode(_ newMode: AppMuteFilterMode) {
        if let backingRuleStore {
            backingRuleStore.setFilterMode(newMode == .allowlist ? .onlyListed : .allExcept)
            return
        }
        persistSynchronized { mode, _ in
            mode = newMode
        }
    }

    public func currentSnapshot() -> AppMuteSnapshot {
        if let backingRuleStore {
            let currentMode: AppMuteFilterMode = backingRuleStore.filterMode() == .onlyListed
                ? .allowlist
                : .denylist
            let listedIDs: [String]
            switch currentMode {
            case .denylist:
                listedIDs = backingRuleStore.mutedBundleIDs()
            case .allowlist:
                listedIDs = backingRuleStore.allRules()
                    .filter { $0.rule.enabled }
                    .map(\.bundleID)
                    .sorted()
            }
            return AppMuteSnapshot(mode: currentMode, bundleIDs: listedIDs)
        }
        lock.lock()
        defer { lock.unlock() }
        return AppMuteSnapshot(mode: filterMode, bundleIDs: mutedBundleIDs.sorted())
    }

    public func isListed(_ bundleID: String) -> Bool {
        if let backingRuleStore {
            guard !bundleID.isEmpty, !backingRuleStore.isSelfBundleIdentifier(bundleID) else {
                return false
            }
            guard let rule = backingRuleStore.rule(for: bundleID) else { return false }
            return backingRuleStore.filterMode() == .onlyListed ? rule.enabled : !rule.enabled
        }
        guard !bundleID.isEmpty, !isSelfBundleIdentifier(bundleID) else { return false }
        lock.lock()
        defer { lock.unlock() }
        if mutedBundleIDs.contains(bundleID) { return true }
        return mutedBundleIDs.contains { $0.caseInsensitiveCompare(bundleID) == .orderedSame }
    }

    public func isMuted(_ bundleID: String?) -> Bool {
        isMuted(bundleID ?? "")
    }

    public func isMuted(_ bundleID: String) -> Bool {
        if let backingRuleStore {
            if bundleID.isEmpty {
                return backingRuleStore.filterMode() == .onlyListed
            }
            return backingRuleStore.isBlocked(bundleID)
        }
        guard !isSelfBundleIdentifier(bundleID) else { return false }
        lock.lock()
        defer { lock.unlock() }
        if bundleID.isEmpty {
            return filterMode == .allowlist
        }
        let listed = mutedBundleIDs.contains(bundleID)
            || mutedBundleIDs.contains { $0.caseInsensitiveCompare(bundleID) == .orderedSame }
        switch filterMode {
        case .denylist:
            return listed
        case .allowlist:
            return !listed
        }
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

    /// Adds `bundleID` directly to the persisted app list (muted list in `.denylist` mode,
    /// allowed list in `.allowlist` mode).
    public func addListed(_ bundleID: String) {
        if let backingRuleStore {
            backingRuleStore.setEnabled(backingRuleStore.filterMode() == .onlyListed, for: bundleID)
            return
        }
        let trimmed = bundleID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !isSelfBundleIdentifier(trimmed) else { return }
        persistSynchronized { _, locked in
            if !locked.contains(where: { $0.caseInsensitiveCompare(trimmed) == .orderedSame }) {
                locked.insert(trimmed)
            }
        }
    }

    /// Removes `bundleID` directly from the persisted app list.
    public func removeListed(_ bundleID: String) {
        if let backingRuleStore {
            backingRuleStore.setEnabled(backingRuleStore.filterMode() != .onlyListed, for: bundleID)
            return
        }
        let trimmed = bundleID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        persistSynchronized { _, locked in
            locked = locked.filter { $0.caseInsensitiveCompare(trimmed) != .orderedSame }
        }
    }

    /// Blocks expansion in `bundleID` according to the active filter mode: inserts into the list
    /// in `.denylist` mode, or removes from the allowed list in `.allowlist` mode.
    public func mute(_ bundleID: String) {
        if let backingRuleStore {
            backingRuleStore.setEnabled(false, for: bundleID)
            return
        }
        let trimmed = bundleID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !isSelfBundleIdentifier(trimmed) else { return }
        persistSynchronized { mode, locked in
            switch mode {
            case .denylist:
                if !locked.contains(where: { $0.caseInsensitiveCompare(trimmed) == .orderedSame }) {
                    locked.insert(trimmed)
                }
            case .allowlist:
                locked = locked.filter { $0.caseInsensitiveCompare(trimmed) != .orderedSame }
            }
        }
        // Listeners fire after the write lands, as they always have.
    }

    /// Allows expansion in `bundleID` according to the active filter mode: removes from the list
    /// in `.denylist` mode, or inserts into the allowed list in `.allowlist` mode.
    public func unmute(_ bundleID: String) {
        if let backingRuleStore {
            backingRuleStore.setEnabled(true, for: bundleID)
            return
        }
        let trimmed = bundleID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !isSelfBundleIdentifier(trimmed) else { return }
        persistSynchronized { mode, locked in
            switch mode {
            case .denylist:
                locked = locked.filter { $0.caseInsensitiveCompare(trimmed) != .orderedSame }
            case .allowlist:
                if !locked.contains(where: { $0.caseInsensitiveCompare(trimmed) == .orderedSame }) {
                    locked.insert(trimmed)
                }
            }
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

    private func persistSynchronized(_ mutate: (inout AppMuteFilterMode, inout Set<String>) -> Void) {
        let written = DispatchSemaphore(value: 0)
        lock.lock()
        mutate(&filterMode, &mutedBundleIDs)
        let snapshotIDs = mutedBundleIDs
        let snapshot = AppMuteSnapshot(mode: filterMode, bundleIDs: mutedBundleIDs.sorted())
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
                override(snapshotIDs, url)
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

    /// Encodes `snapshot` for `muted-apps.json`. Writes a plain `[String]` array while in default
    /// `.denylist` mode so older DevType installs continue reading denylists without disruption,
    /// and a structured `AppMuteSnapshot` object in `.allowlist` mode.
    public static func encodeSnapshot(_ snapshot: AppMuteSnapshot) throws -> Data {
        let normalized = Array(
            Set(
                snapshot.bundleIDs
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
            )
        ).sorted()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        switch snapshot.mode {
        case .denylist:
            return try encoder.encode(normalized)
        case .allowlist:
            return try encoder.encode(AppMuteSnapshot(mode: .allowlist, bundleIDs: normalized))
        }
    }

    /// Decodes either a legacy `[String]` JSON array (defaulting to `.denylist`) or a structured
    /// `AppMuteSnapshot` object.
    public static func decodeSnapshot(from data: Data) throws -> AppMuteSnapshot {
        let decoder = JSONDecoder()
        if let legacy = try? decoder.decode([String].self, from: data) {
            let cleaned = legacy
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            return AppMuteSnapshot(mode: .denylist, bundleIDs: cleaned)
        }
        let structured = try decoder.decode(AppMuteSnapshot.self, from: data)
        let cleaned = structured.bundleIDs
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        return AppMuteSnapshot(mode: structured.mode, bundleIDs: cleaned)
    }

    private static func loadFromDisk(fileURL: URL) -> AppMuteSnapshot {
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            return AppMuteSnapshot()
        }
        if let data = try? LibraryPackage.coordinatedReadMember(
            at: fileURL,
            maxBytes: LibraryPackage.maxSidecarBytes
        ), let decoded = try? decodeSnapshot(from: data) {
            return decoded
        }
        let outcome = PersistedFileLoader.load(store: "AppMuteStore", fileURL: fileURL) {
            try decodeSnapshot(from: $0)
        }
        return outcome.value ?? AppMuteSnapshot()
    }

    private static func saveToDisk(_ snapshot: AppMuteSnapshot, fileURL: URL) {
        guard PersistedFileLoader.permitWrite(store: "AppMuteStore", fileURL: fileURL) else { return }
        do {
            let data = try encodeSnapshot(snapshot)
            try LibraryPackage.coordinatedWriteMember(data, to: fileURL)
        } catch {
            DevTypeLog.store.error(
                "[Store] Failed to save muted apps \(DevTypeLog.errorMetadata(error), privacy: .public)"
            )
        }
    }
}
