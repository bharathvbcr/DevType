import AppKit
import XCTest
@testable import DevTypeAppCore

/// `XCTMemoryMetric` and `XCTCPUMetric` benchmark for `SnippetThumbnailCache` scaling and eviction.
///
/// Gated by `DEVTYPE_XCTMETRIC=1` (automatically set by `ResourceMetrics.xctestplan`).
final class ThumbnailResourceMetricBenchmarks: XCTestCase {
    private func requireXCTMetricMode() throws {
        guard ProcessInfo.processInfo.environment["DEVTYPE_XCTMETRIC"] == "1" else {
            throw XCTSkip("set DEVTYPE_XCTMETRIC=1 or run ResourceMetrics.xctestplan")
        }
    }

    private func makeSyntheticImage(size: NSSize) -> NSImage {
        let image = NSImage(size: size)
        image.lockFocus()
        NSColor.systemBlue.setFill()
        NSRect(origin: .zero, size: size).fill()
        image.unlockFocus()
        return image
    }

    func testThumbnailDecodingResourceMetrics() throws {
        try requireXCTMetricMode()
        let sourceImage = makeSyntheticImage(size: NSSize(width: 256, height: 256))
        let cache = SnippetThumbnailCache()
        let options = XCTMeasureOptions.default
        options.iterationCount = 5

        measure(metrics: [XCTMemoryMetric(), XCTCPUMetric()], options: options) {
            cache.removeAll()
            for index in 0..<60 {
                if let scaled = SnippetThumbnailCache.scaledForTesting(
                    sourceImage,
                    toEdge: SnippetThumbnailCache.thumbnailEdge
                ) {
                    cache.storeForTesting(
                        scaled,
                        path: "benchmark-\(index).png",
                        edge: SnippetThumbnailCache.thumbnailEdge
                    )
                }
            }
            XCTAssertNotNil(cache.cachedThumbnail(for: "benchmark-0.png"))
            cache.removeAll()
        }
    }
}
