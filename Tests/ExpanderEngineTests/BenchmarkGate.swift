import BenchmarkTestSupport
import XCTest
@testable import ExpanderEngine

extension BenchmarkGate {
    static func requireBenchMode() throws {
        guard isBenchModeEnabled else {
            throw XCTSkip("set DEVTYPE_BENCH=1 to run benchmarks")
        }
    }

    @discardableResult
    static func assertWithin(
        _ label: String,
        metricID: String? = nil,
        suite: String = "AuditBenchmarkTests",
        ceilingMs: Double,
        warmup: Int = 1,
        runs: Int = 5,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ body: () -> Void
    ) -> Double {
        let ms = measure(warmup: warmup, runs: runs, body)
        print(String(format: "  %-46@ %8.2f ms (ceiling %.0f ms)", label as NSString, ms, ceilingMs))
        if let metricID {
            recordMetric(id: metricID, suite: suite, measuredMs: ms, ceilingMs: ceilingMs, label: label)
        }
        let result = verdict(measuredMs: ms, ceilingMs: ceilingMs)
        if !result.passed {
            XCTFail(
                String(format: "%@: min-of-%d %.2f ms exceeds ceiling %.0f ms", label, runs, ms, ceilingMs),
                file: file, line: line
            )
        }
        return ms
    }
}

/// Always runs (no `DEVTYPE_BENCH`): proves the gate can fail. A deliberately quadratic
/// reference for the "which triggers extend this one?" question, the shape `TriggerPrefixScan`
/// replaced, must be flagged by `BenchmarkGate.verdict` against a ceiling that the linear-ish
/// implementation passes. Sizes and ratios are chosen so the margin is orders of magnitude, not
/// a timing coin-flip.
final class BenchmarkGateSelfTests: XCTestCase {

    private func keys(_ count: Int) -> [String] { (0..<count).map { ";trigger\($0)" } }

    /// The pre-fix algorithm: every key against every key, folding inside the inner loop.
    private func quadraticExtensionCount(_ keys: [String]) -> Int {
        var total = 0
        for (i, key) in keys.enumerated() {
            for (j, other) in keys.enumerated() where i != j {
                if other.lowercased().hasPrefix(key) && other != key { total += 1 }
            }
        }
        return total
    }

    private func scanExtensionCount(_ keys: [String]) -> Int {
        let scan = TriggerPrefixScan(foldedKeys: keys)
        var total = 0
        for index in keys.indices { scan.forEachStrictExtension(of: index) { _ in total += 1 } }
        return total
    }

    func testGateFlagsQuadraticReferenceAndPassesScan() {
        let input = keys(1_000)
        XCTAssertEqual(quadraticExtensionCount(input), scanExtensionCount(input),
                       "reference must do the same work as the implementation it stands in for")

        let times = BenchmarkGate.interleaved(
            warmup: 1, rounds: 2,
            { _ = scanExtensionCount(input) },
            { _ = quadraticExtensionCount(input) }
        )
        // Ceiling an order of magnitude above the good implementation, with a floor so a
        // sub-millisecond scan does not make the ceiling noise-sized.
        let ceiling = max(10 * times.a, 5)
        XCTAssertTrue(BenchmarkGate.verdict(measuredMs: times.a, ceilingMs: ceiling).passed,
                      "the scan must pass its own ceiling")
        let slow = BenchmarkGate.verdict(measuredMs: times.b, ceilingMs: ceiling)
        XCTAssertFalse(slow.passed,
                       "gate failed to flag a quadratic regression: \(times.b) ms vs ceiling \(ceiling) ms")
        print(String(format: "  gate self-test: scan %.2f ms, quadratic %.2f ms, ceiling %.2f ms",
                     times.a, times.b, ceiling))
    }

    func testMeasureReturnsMinimumAndRunsWarmup() {
        var calls = 0
        var cursor: UInt64 = 0
        // Warmup is the fastest sample. Folding it into the minimum would report 0.1 ms.
        let advancesNs: [UInt64] = [100_000, 20_000_000, 30_000_000, 40_000_000]
        var index = 0
        let best = BenchmarkGate.measure(warmup: 1, runs: 3, now: { cursor }) {
            calls += 1
            cursor &+= advancesNs[index]
            index += 1
        }
        XCTAssertEqual(calls, 4)
        XCTAssertEqual(best, 20, accuracy: 0.0001, "min-of-N must ignore the warmup sample")
    }

    func testVerdictBoundary() {
        XCTAssertTrue(BenchmarkGate.verdict(measuredMs: 10, ceilingMs: 10).passed)
        XCTAssertFalse(BenchmarkGate.verdict(measuredMs: 10.01, ceilingMs: 10).passed)
    }

    func testFormatMetricLineProducesValidJSON() throws {
        let line = BenchmarkGate.formatMetricLine(
            id: "audit.p1_trigger_conflicts_2000",
            suite: "AuditBenchmarkTests",
            measuredMs: 0.88,
            ceilingMs: 25
        )
        XCTAssertTrue(line.hasPrefix(BenchmarkGate.metricLinePrefix))
        let jsonString = String(line.dropFirst(BenchmarkGate.metricLinePrefix.count))
        let data = try XCTUnwrap(jsonString.data(using: .utf8))
        let parsed = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(parsed["id"] as? String, "audit.p1_trigger_conflicts_2000")
        XCTAssertEqual(parsed["suite"] as? String, "AuditBenchmarkTests")
        XCTAssertEqual(try XCTUnwrap(parsed["measured_ms"] as? Double), 0.88, accuracy: 0.0001)
        XCTAssertEqual(try XCTUnwrap(parsed["ceiling_ms"] as? Double), 25, accuracy: 0.0001)
    }

    /// devtype-claims.json is built from these lines, so the A/B context a claim rests on
    /// (its label, the slower arm, the speedup) must survive the one recording format.
    func testFormatMetricLineCarriesClaimContext() throws {
        let line = BenchmarkGate.formatMetricLine(
            id: "ai_markdown.precomputed_constructs_30x",
            suite: "AIMarkdownStripperTests",
            measuredMs: 1.5,
            label: "AIMarkdownStripper precomputed constructs x30 snapshots",
            comparisonMs: 9,
            speedup: 6
        )
        let data = try XCTUnwrap(String(line.dropFirst(BenchmarkGate.metricLinePrefix.count)).data(using: .utf8))
        let parsed = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(parsed["label"] as? String, "AIMarkdownStripper precomputed constructs x30 snapshots")
        XCTAssertEqual(try XCTUnwrap(parsed["comparison_ms"] as? Double), 9, accuracy: 0.0001)
        XCTAssertEqual(try XCTUnwrap(parsed["speedup"] as? Double), 6, accuracy: 0.0001)
        XCTAssertNil(parsed["ceiling_ms"], "an absent ceiling must not be written as a number")

        let bare = BenchmarkGate.formatMetricLine(id: "x", suite: "S", measuredMs: 1, comparisonMs: .infinity)
        XCTAssertFalse(bare.contains("comparison_ms"), "a non-finite comparison must be dropped, not serialised")
        XCTAssertFalse(bare.contains("label"))
    }
}
