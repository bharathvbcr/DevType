import Foundation

/// Per-app mute denylist persisted under Application Support.
public final class AppMuteStore {
    public static let shared = AppMuteStore()

    private let fileURL: URL
    private let selfBundleIdentifierProvider: () -> String?
    private let lock = NSLock()
    /// Serializes disk persistence so the write order equals the mutation order.
    /// The mutation happens under `lock` and its write is *enqueued* under the
    /// same lock (the FIFO queue then makes disk order equal enqueue order), while
    /// the I/O itself runs off-lock and callers wait only until their own write
    /// has landed. See `persistSynchronized`.
    private let persistenceQueue = DispatchQueue(label: "devtype.mutestore.persist", qos: .utility)
    private var mutedBundleIDs: Set<String> = []
    private var listeners: [() -> Void] = []

    /// Test seam: replaces the disk persistence step so ordering properties can be
    /// observed without depending on real I/O timing. `nil` (the default) means
    /// production saves.
    var persistOverride: ((_ ids: Set<String>, _ fileURL: URL) -> Void)?

    public convenience init(fileURL: URL? = nil) {
        self.init(fileURL: fileURL, selfBundleIdentifierProvider: { Bundle.main.bundleIdentifier })
    }

    init(
        fileURL: URL? = nil,
        selfBundleIdentifierProvider: @escaping () -> String?
    ) {
        self.selfBundleIdentifierProvider = selfBundleIdentifierProvider
        if let fileURL {
            let parent = fileURL.deletingLastPathComponent()
            try? FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
            self.fileURL = fileURL
        } else {
            let dir = SupportDirectory.devType
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            self.fileURL = dir.appendingPathComponent("muted-apps.json")
        }
        mutedBundleIDs = Self.loadFromDisk(
            fileURL: self.fileURL,
            excludingSelfBundleID: selfBundleIdentifierProvider()
        )
    }

    public static func isSelfBundleIdentifier(
        _ bundleID: String,
        selfBundleID: String? = Bundle.main.bundleIdentifier
    ) -> Bool {
        let candidate = bundleID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !candidate.isEmpty,
              let own = selfBundleID?.trimmingCharacters(in: .whitespacesAndNewlines),
              !own.isEmpty else {
            return false
        }
        return candidate.caseInsensitiveCompare(own) == .orderedSame
    }

    private func isSelfBundleID(_ bundleID: String) -> Bool {
        Self.isSelfBundleIdentifier(bundleID, selfBundleID: selfBundleIdentifierProvider())
    }

    public func addListener(_ listener: @escaping () -> Void) {
        lock.lock()
        listeners.append(listener)
        lock.unlock()
    }

    public func isMuted(_ bundleID: String) -> Bool {
        guard !isSelfBundleID(bundleID) else { return false }
        lock.lock()
        defer { lock.unlock() }
        return mutedBundleIDs.contains(bundleID)
    }

    public func allMuted() -> [String] {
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

    @discardableResult
    public func mute(_ bundleID: String) -> Bool {
        let trimmed = bundleID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !isSelfBundleID(trimmed) else { return false }
        persistSynchronized { locked in
            locked.insert(trimmed)
        }
        // Listeners fire after the write lands, as they always have.
        return true
    }

    public func unmute(_ bundleID: String) {
        persistSynchronized { locked in
            locked.remove(bundleID)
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
        // writes only, and `fileURL` never changes after init.
        let override = persistOverride
        let url = fileURL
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
        muteFrontmost(frontmostProvider: {
            AXContextChecker.shared.frontmostApplicationBundleIdentifier()
        })
    }

    func muteFrontmost(frontmostProvider: () -> String?) -> String? {
        guard let id = frontmostProvider() else { return nil }
        let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard mute(trimmed) else { return nil }
        return trimmed
    }

    private static func loadFromDisk(
        fileURL: URL,
        excludingSelfBundleID selfBundleID: String? = Bundle.main.bundleIdentifier
    ) -> Set<String> {
        let outcome = PersistedFileLoader.load(store: "AppMuteStore", fileURL: fileURL) {
            try JSONDecoder().decode([String].self, from: $0)
        }
        return Set((outcome.value ?? []).filter {
            !$0.isEmpty && !isSelfBundleIdentifier($0, selfBundleID: selfBundleID)
        })
    }

    private static func saveToDisk(_ ids: Set<String>, fileURL: URL) {
        guard PersistedFileLoader.permitWrite(store: "AppMuteStore", fileURL: fileURL) else { return }
        do {
            let data = try JSONEncoder().encode(ids.sorted())
            try data.write(to: fileURL, options: .atomic)
        } catch {
            DevTypeLog.store.error(
                "[Store] Failed to save muted apps \(DevTypeLog.errorMetadata(error), privacy: .public)"
            )
        }
    }
}
