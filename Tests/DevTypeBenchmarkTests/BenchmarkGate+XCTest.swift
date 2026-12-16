import BenchmarkTestSupport
import XCTest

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
                file: file,
                line: line
            )
        }
        return ms
    }
}
