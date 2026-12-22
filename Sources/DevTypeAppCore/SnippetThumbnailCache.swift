import AppKit
import ExpanderEngine

/// Row-sized thumbnails for image snippets, decoded once and kept.
///
/// An image snippet's row used to read `🖼 <imagePath>` — a picture glyph and a filename. Every
/// other snippet type shows its actual content: text snippets show the replacement, secrets show
/// a deliberate mask. The one type whose content is inherently visual was the one that did not
/// show it, so telling two image snippets apart meant opening both.
///
/// Decoding on demand in `tableView(_:viewFor:row:)` would put a disk read and a full image
/// decode on the scroll path — there was no image cache anywhere in the app — so thumbnails are
/// produced off the main thread, at row size, and cached.
///
/// The cache is keyed on image path plus the requested pixel size. `NSCache` evicts under memory
/// pressure on its own, which is the right policy for decoded images: a dropped thumbnail costs
/// one re-decode, and holding them all costs memory the user did not ask to spend.
final class SnippetThumbnailCache: ResourceGovernorParticipant {

    static let shared = SnippetThumbnailCache()

    /// Longest edge of a stored thumbnail, in points.
    static let thumbnailEdge: CGFloat = 32

    /// Upper bound on decoded thumbnail memory (~8 MiB for Retina 32x32 RGBA thumbnails).
    static let defaultTotalCostLimit = 8 * 1_024 * 1_024

    private let cache = NSCache<NSString, NSImage>()
    private let queue = DispatchQueue(label: "com.devtype.thumbnails", qos: .userInitiated)
    /// Paths with a decode already in flight, so a fast scroll does not queue the same work
    /// once per row that passes under the cursor.
    private var inFlight: Set<String> = []
    /// Approximate cost per cache key so diagnostics and eviction outcomes report aggregate counts
    /// and byte estimates without ever exposing image paths. Each entry remembers which image it
    /// describes, so the eviction callback for a replaced image cannot drop its successor.
    private var trackedEntries: [String: (object: ObjectIdentifier, cost: Int)] = [:]
    /// Reverse map for `NSCacheDelegate`, which hands back only the evicted object.
    private var keysByObject: [ObjectIdentifier: String] = [:]
    private let lock = NSLock()
    /// `NSCache` evicts on its own count and cost limits as well as on explicit removal; this
    /// keeps `trackedEntries` in step with every one of those, not only the ones we initiate.
    private let evictionObserver = ThumbnailEvictionObserver()

    private var materializationObserver: NSObjectProtocol?
    private var directoryObserver: NSObjectProtocol?

    init(
        countLimit: Int = 400,
        totalCostLimit: Int = SnippetThumbnailCache.defaultTotalCostLimit
    ) {
        // Bounded by count and byte cost as well as explicit ResourceGovernor eviction: a library
        // of thousands of image snippets should not hold unbounded decoded bitmaps in memory.
        cache.countLimit = max(1, countLimit)
        cache.totalCostLimit = max(1, totalCostLimit)
        evictionObserver.onEvict = { [weak self] object in
            self?.untrack(evicted: object)
        }
        cache.delegate = evictionObserver
        materializationObserver = NotificationCenter.default.addObserver(
            forName: ImageAttachmentStore.didMaterializeImageNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let self,
                  let path = notification.userInfo?["path"] as? String else { return }
            self.invalidate(path: path)
        }
        directoryObserver = NotificationCenter.default.addObserver(
            forName: ImageAttachmentStore.didChangeDirectoryNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.removeAll()
        }
    }

    deinit {
        if let materializationObserver {
            NotificationCenter.default.removeObserver(materializationObserver)
        }
        if let directoryObserver {
            NotificationCenter.default.removeObserver(directoryObserver)
        }
    }

    var countLimit: Int { cache.countLimit }
    var totalCostLimit: Int { cache.totalCostLimit }

    private func key(_ path: String, directory: URL?, edge: CGFloat) -> NSString {
        if let dirPath = directory?.standardizedFileURL.path {
            return "\(dirPath)/\(path)@\(Int(edge))" as NSString
        }
        return "\(path)@\(Int(edge))" as NSString
    }

    private func inFlightKey(_ path: String, directory: URL?) -> String {
        if let dirPath = directory?.standardizedFileURL.path {
            return "\(dirPath)/\(path)"
        }
        return path
    }

    /// A cached thumbnail, if one is already decoded. Never touches the disk.
    func cachedThumbnail(
        for path: String,
        in directory: URL? = nil,
        edge: CGFloat = SnippetThumbnailCache.thumbnailEdge
    ) -> NSImage? {
        guard !path.isEmpty else { return nil }
        return cache.object(forKey: key(path, directory: directory, edge: edge))
    }

    /// Cached thumbnail if present; otherwise decodes off the main thread and calls `completion`
    /// on the main thread when it lands.
    ///
    /// `completion` is not called when the decode fails or when one is already in flight for
    /// this path — the caller has already drawn its placeholder and has nothing to undo.
    func thumbnail(
        for path: String,
        in directory: URL? = nil,
        edge: CGFloat = SnippetThumbnailCache.thumbnailEdge,
        completion: @escaping (NSImage) -> Void
    ) -> NSImage? {
        guard !path.isEmpty else { return nil }
        let cacheKey = key(path, directory: directory, edge: edge)
        if let hit = cache.object(forKey: cacheKey) { return hit }

        let flightKey = inFlightKey(path, directory: directory)
        lock.lock()
        let alreadyRunning = !inFlight.insert(flightKey).inserted
        lock.unlock()
        guard !alreadyRunning else { return nil }

        queue.async { [weak self] in
            guard let self else { return }
            let thumbnail = ImageAttachmentStore.shared.loadImage(path: path, in: directory)
                .flatMap { Self.scaled($0, toEdge: edge) }

            self.lock.lock()
            self.inFlight.remove(flightKey)
            self.lock.unlock()

            guard let thumbnail else { return }
            self.store(thumbnail, forKey: cacheKey)
            DispatchQueue.main.async { completion(thumbnail) }
        }
        return nil
    }

    /// Drops a path's thumbnails. Call when the underlying image is replaced or deleted.
    func invalidate(path: String, in directory: URL? = nil) {
        guard !path.isEmpty else { return }
        // Only the sizes this app actually asks for; there is one.
        // The delegate drops the tracked entry; the lock is not held across NSCache calls,
        // which call back into `untrack(evicted:)` synchronously.
        cache.removeObject(forKey: key(path, directory: directory, edge: Self.thumbnailEdge))
    }

    func removeAll() {
        cache.removeAllObjects()
        clearTracking()
    }

    /// Records the entry before inserting it, so an insert that NSCache evicts at once (cost
    /// over the limit) or one that replaces an older image under the same key stays accurate.
    private func store(_ image: NSImage, forKey cacheKey: NSString) {
        let cost = Self.estimatedBitmapBytes(for: image)
        let identity = ObjectIdentifier(image)
        lock.lock()
        trackedEntries[cacheKey as String] = (identity, cost)
        keysByObject[identity] = cacheKey as String
        lock.unlock()
        cache.setObject(image, forKey: cacheKey, cost: cost)
    }

    private func untrack(evicted object: AnyObject) {
        let identity = ObjectIdentifier(object)
        lock.lock()
        defer { lock.unlock() }
        guard let cacheKey = keysByObject.removeValue(forKey: identity) else { return }
        if trackedEntries[cacheKey]?.object == identity {
            trackedEntries.removeValue(forKey: cacheKey)
        }
    }

    private func clearTracking() {
        lock.lock()
        trackedEntries.removeAll()
        keysByObject.removeAll()
        lock.unlock()
    }

    // MARK: - Resource Governance

    var resourceParticipantName: String { "SnippetThumbnailCache" }

    @discardableResult
    func registerWithResourceGovernor(_ governor: ResourceGovernor = .shared) -> UUID {
        governor.register(self)
    }

    func handleMemoryPressure(
        _ level: ResourceGovernor.MemoryPressureLevel
    ) -> ResourceGovernor.EvictionOutcome {
        guard level != .normal else {
            return ResourceGovernor.EvictionOutcome(
                participantName: resourceParticipantName,
                evictedItems: 0,
                reclaimedBytesEstimate: 0,
                skippedReason: "normal"
            )
        }
        let (evictedCount, reclaimedBytes): (Int, Int) = {
            lock.lock()
            let count = trackedEntries.count
            let bytes = trackedEntries.values.reduce(0) { Saturating.adding($0, $1.cost) }
            lock.unlock()
            cache.removeAllObjects()
            clearTracking()
            return (count, bytes)
        }()
        return ResourceGovernor.EvictionOutcome(
            participantName: resourceParticipantName,
            evictedItems: evictedCount,
            reclaimedBytesEstimate: reclaimedBytes,
            skippedReason: evictedCount == 0 ? "already-empty" : nil
        )
    }

    func resourceMetricsSnapshot() -> ResourceGovernor.ParticipantMetrics {
        lock.lock()
        let count = trackedEntries.count
        let bytes = trackedEntries.values.reduce(0) { Saturating.adding($0, $1.cost) }
        let inFlightCount = inFlight.count
        lock.unlock()
        return ResourceGovernor.ParticipantMetrics(
            name: resourceParticipantName,
            itemCount: count,
            estimatedBytes: bytes,
            state: "inFlight=\(inFlightCount) limit=\(cache.countLimit)"
        )
    }

    /// Test seam for the scaling rule, which has no other entry point that avoids the disk.
    static func scaledForTesting(_ image: NSImage, toEdge edge: CGFloat) -> NSImage? {
        scaled(image, toEdge: edge)
    }

    /// Test seam: seeds the cache without decoding a file.
    func storeForTesting(_ image: NSImage, path: String, in directory: URL? = nil, edge: CGFloat) {
        store(image, forKey: key(path, directory: directory, edge: edge))
    }

    private static func estimatedBitmapBytes(for image: NSImage) -> Int {
        // Account for 2x Retina backing (4x pixel area) at 4 bytes per RGBA pixel.
        let width = max(1, Int(image.size.width.rounded(.up)))
        let height = max(1, Int(image.size.height.rounded(.up)))
        return max(1, width * height * 4 * 4)
    }

    /// Aspect-preserving downscale onto a square canvas, so rows line up regardless of the
    /// source image's proportions.
    private static func scaled(_ image: NSImage, toEdge edge: CGFloat) -> NSImage? {
        let size = image.size
        guard size.width > 0, size.height > 0 else { return nil }
        let scale = min(edge / size.width, edge / size.height, 1)
        let target = NSSize(width: (size.width * scale).rounded(), height: (size.height * scale).rounded())
        guard target.width >= 1, target.height >= 1 else { return nil }

        let thumbnail = NSImage(size: target)
        thumbnail.lockFocus()
        NSGraphicsContext.current?.imageInterpolation = .high
        image.draw(
            in: NSRect(origin: .zero, size: target),
            from: NSRect(origin: .zero, size: size),
            operation: .copy,
            fraction: 1
        )
        thumbnail.unlockFocus()
        return thumbnail
    }
}

/// `NSCacheDelegate` needs an `NSObject`; `SnippetThumbnailCache` is a plain class, so this
/// forwards each eviction (limit-driven or explicit) to it.
private final class ThumbnailEvictionObserver: NSObject, NSCacheDelegate {
    var onEvict: ((AnyObject) -> Void)?

    func cache(_ cache: NSCache<AnyObject, AnyObject>, willEvictObject obj: Any) {
        onEvict?(obj as AnyObject)
    }
}
