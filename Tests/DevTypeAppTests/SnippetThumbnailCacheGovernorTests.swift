import AppKit
import ExpanderEngine
import XCTest
@testable import DevTypeAppCore

final class SnippetThumbnailCacheGovernorTests: XCTestCase {
    func testThumbnailCacheConfiguresTotalCostLimitAndEvictsUnderMemoryPressure() {
        let cache = SnippetThumbnailCache()
        XCTAssertEqual(cache.totalCostLimit, SnippetThumbnailCache.defaultTotalCostLimit)
        XCTAssertGreaterThan(cache.totalCostLimit, 0)

        let governor = ResourceGovernor()
        let token = cache.registerWithResourceGovernor(governor)
        defer { governor.unregister(token) }

        let image = NSImage(size: NSSize(width: 32, height: 32))
        cache.storeForTesting(image, path: "/Users/alice/private/photo-a.png", edge: SnippetThumbnailCache.thumbnailEdge)
        cache.storeForTesting(image, path: "/Users/alice/private/photo-b.png", edge: SnippetThumbnailCache.thumbnailEdge)

        XCTAssertNotNil(cache.cachedThumbnail(for: "/Users/alice/private/photo-a.png"))
        let metricsBefore = cache.resourceMetricsSnapshot()
        XCTAssertEqual(metricsBefore.itemCount, 2)
        XCTAssertGreaterThan(metricsBefore.estimatedBytes, 0)
        XCTAssertFalse(metricsBefore.state.contains("alice"))
        XCTAssertFalse(metricsBefore.state.contains("photo-a"))

        let warningOutcomes = governor.simulateMemoryPressure(.warning)
        XCTAssertEqual(warningOutcomes.count, 1)
        XCTAssertEqual(warningOutcomes[0].participantName, "SnippetThumbnailCache")
        XCTAssertEqual(warningOutcomes[0].evictedItems, 2)
        XCTAssertGreaterThan(warningOutcomes[0].reclaimedBytesEstimate, 0)
        XCTAssertNil(cache.cachedThumbnail(for: "/Users/alice/private/photo-a.png"))
        XCTAssertEqual(cache.resourceMetricsSnapshot().itemCount, 0)

        // Repopulate and verify critical pressure also evicts cleanly.
        cache.storeForTesting(image, path: "/Users/alice/private/photo-c.png", edge: SnippetThumbnailCache.thumbnailEdge)
        XCTAssertNotNil(cache.cachedThumbnail(for: "/Users/alice/private/photo-c.png"))

        let criticalOutcomes = governor.simulateMemoryPressure(.critical)
        XCTAssertEqual(criticalOutcomes.count, 1)
        XCTAssertEqual(criticalOutcomes[0].evictedItems, 1)
        XCTAssertNil(cache.cachedThumbnail(for: "/Users/alice/private/photo-c.png"))
    }

    func testMetricsFollowNSCacheLimitEvictionsAndReplacements() {
        // NSCache evicts on its own count limit; the tracked map must not keep those entries.
        let cache = SnippetThumbnailCache(countLimit: 2)
        for index in 0..<6 {
            cache.storeForTesting(
                NSImage(size: NSSize(width: 32, height: 32)),
                path: "/tmp/thumb-\(index).png",
                edge: SnippetThumbnailCache.thumbnailEdge
            )
        }
        let metrics = cache.resourceMetricsSnapshot()
        XCTAssertLessThanOrEqual(metrics.itemCount, 2, "metrics must not over-report evicted thumbnails")

        // Replacing an image under the same key keeps exactly one tracked entry for it.
        let replaced = SnippetThumbnailCache(countLimit: 10)
        let path = "/tmp/thumb-replaced.png"
        replaced.storeForTesting(NSImage(size: NSSize(width: 32, height: 32)), path: path, edge: SnippetThumbnailCache.thumbnailEdge)
        replaced.storeForTesting(NSImage(size: NSSize(width: 16, height: 16)), path: path, edge: SnippetThumbnailCache.thumbnailEdge)
        XCTAssertNotNil(replaced.cachedThumbnail(for: path))
        XCTAssertEqual(replaced.resourceMetricsSnapshot().itemCount, 1)

        replaced.invalidate(path: path)
        XCTAssertEqual(replaced.resourceMetricsSnapshot().itemCount, 0)
    }
}
