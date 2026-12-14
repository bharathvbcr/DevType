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
    /// and byte estimates without ever exposing image paths.
    private var trackedCosts: [String: Int] = [:]
    private let lock = NSLock()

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

    private func key(_ path: String, edge: CGFloat) -> NSString {
        "\(path)@\(Int(edge))" as NSString
    }

    /// A cached thumbnail, if one is already decoded. Never touches the disk.
    func cachedThumbnail(for path: String, edge: CGFloat = SnippetThumbnailCache.thumbnailEdge) -> NSImage? {
        guard !path.isEmpty else { return nil }
        return cache.object(forKey: key(path, edge: edge))
    }

    /// Cached thumbnail if present; otherwise decodes off the main thread and calls `completion`
    /// on the main thread when it lands.
    ///
    /// `completion` is not called when the decode fails or when one is already in flight for
    /// this path — the caller has already drawn its placeholder and has nothing to undo.
    func thumbnail(
        for path: String,
        edge: CGFloat = SnippetThumbnailCache.thumbnailEdge,
        completion: @escaping (NSImage) -> Void
    ) -> NSImage? {
        guard !path.isEmpty else { return nil }
        if let hit = cache.object(forKey: key(path, edge: edge)) { return hit }

        lock.lock()
        let alreadyRunning = !inFlight.insert(path).inserted
        lock.unlock()
        guard !alreadyRunning else { return nil }

        queue.async { [weak self] in
            guard let self else { return }
            let thumbnail = ImageAttachmentStore.shared.loadImage(path: path)
                .flatMap { Self.scaled($0, toEdge: edge) }

            self.lock.lock()
            self.inFlight.remove(path)
            self.lock.unlock()

            guard let thumbnail else { return }
            let cacheKey = self.key(path, edge: edge)
            let cost = Self.estimatedBitmapBytes(for: thumbnail)
            self.cache.setObject(thumbnail, forKey: cacheKey, cost: cost)
            self.lock.lock()
            self.trackedCosts[cacheKey as String] = cost
            self.lock.unlock()
            DispatchQueue.main.async { completion(thumbnail) }
        }
        return nil
    }

    /// Drops a path's thumbnails. Call when the underlying image is replaced or deleted.
    func invalidate(path: String) {
        guard !path.isEmpty else { return }
        // Only the sizes this app actually asks for; there is one.
        let cacheKey = key(path, edge: Self.thumbnailEdge)
        cache.removeObject(forKey: cacheKey)
        lock.lock()
        trackedCosts.removeValue(forKey: cacheKey as String)
        lock.unlock()
    }

    func removeAll() {
        cache.removeAllObjects()
        lock.lock()
        trackedCosts.removeAll()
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
            let count = trackedCosts.count
            let bytes = trackedCosts.values.reduce(0) { Saturating.adding($0, $1) }
            trackedCosts.removeAll()
            lock.unlock()
            cache.removeAllObjects()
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
        let count = trackedCosts.count
        let bytes = trackedCosts.values.reduce(0) { Saturating.adding($0, $1) }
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
    func storeForTesting(_ image: NSImage, path: String, edge: CGFloat) {
        let cacheKey = key(path, edge: edge)
        let cost = Self.estimatedBitmapBytes(for: image)
        cache.setObject(image, forKey: cacheKey, cost: cost)
        lock.lock()
        trackedCosts[cacheKey as String] = cost
        lock.unlock()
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
