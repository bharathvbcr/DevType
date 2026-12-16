import BenchmarkTestSupport
import XCTest
@testable import ExpanderEngine

final class AIMarkdownStripperBenchmarkTests: XCTestCase {
    /// Streaming transforms strip dozens of partial snapshots against one unchanged source.
    /// Precomputing `constructs(in:)` once must be substantially faster than re-probing
    /// `original` on every snapshot while producing identical output.
    func testPrecomputedConstructsSpeedsUpRepeatedSnapshotsOnLargeInput() throws {
        try BenchmarkGate.requireBenchMode()

        let largeInput = String(
            repeating: "The quick brown fox jumps over the lazy dog in plain prose.\n",
            count: 150
        )
        let snapshots = (1...30).map { index in
            "## Summary \(index)\n\nThe **quick** brown fox _jumps_ over `code`."
        }

        let precomputedOnce = AIMarkdownStripper.constructs(in: largeInput)
        let precomputedResults = snapshots.map {
            AIMarkdownStripper.strip($0, policy: .strip, preservedConstructs: precomputedOnce)
        }
        let repeatedResults = snapshots.map {
            AIMarkdownStripper.strip($0, policy: .strip, original: largeInput)
        }
        XCTAssertEqual(precomputedResults, repeatedResults)

        let times = BenchmarkGate.interleaved(
            warmup: 1,
            rounds: 3,
            {
                let preserved = AIMarkdownStripper.constructs(in: largeInput)
                for snapshot in snapshots {
                    _ = AIMarkdownStripper.strip(snapshot, policy: .strip, preservedConstructs: preserved)
                }
            },
            {
                for snapshot in snapshots {
                    _ = AIMarkdownStripper.strip(snapshot, policy: .strip, original: largeInput)
                }
            }
        )

        let speedup = times.b / max(times.a, 0.001)
        BenchmarkGate.recordMetric(
            id: "ai_markdown.precomputed_constructs_30x",
            suite: "AIMarkdownStripperTests",
            measuredMs: times.a,
            label: "AIMarkdownStripper precomputed constructs x30 snapshots",
            comparisonMs: times.b,
            speedup: speedup
        )
        XCTAssertGreaterThan(
            speedup,
            4.0,
            String(
                format: "Precomputed constructs should be >4x faster across %d snapshots (precomputed %.2f ms vs repeated %.2f ms, %.1fx)",
                snapshots.count,
                times.a,
                times.b,
                speedup
            )
        )
    }
}
