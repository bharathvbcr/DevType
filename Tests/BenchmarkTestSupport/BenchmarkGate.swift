import Foundation

/// Canonical timing, growth-curve, and structured metric primitives for DevType benchmarks.
///
/// Two-tier model:
/// - **Tier 1 (always-on in CI `test`)**: Hardware-independent algorithmic checks using
///   `growthMinimums` (thread CPU time via `CLOCK_THREAD_CPUTIME_ID`) or `interleavedThreadCPU`
///   (interleaved A/B ratios). These run with `DEVTYPE_BENCH` unset and do not flake on shared VMs.
/// - **Tier 2 (release benchmark gate, `DEVTYPE_BENCH=1`)**: Absolute release-mode timings emitted
///   as `DEVTYPE_BENCH_RESULT <json>` lines via `recordMetric`, parsed by `Scripts/run-benchmarks.sh`
///   and compared against `docs/benchmarks/release-baseline.json` by
///   `Scripts/check-benchmark-baseline.py`.
///
/// This module intentionally imports only `Foundation` (not `XCTest`) so `swift build` and
/// `swift build -c release` compile cleanly without XCTest framework search paths. Each test target
/// adds its tiny `XCTest` bridge (`requireBenchMode`, `assertWithin`).
public enum BenchmarkGate {

    public struct Verdict: Equatable {
        public let measuredMs: Double
        public let ceilingMs: Double
        public var passed: Bool { measuredMs <= ceilingMs }

        public init(measuredMs: Double, ceilingMs: Double) {
            self.measuredMs = measuredMs
            self.ceilingMs = ceilingMs
        }
    }

    public static let metricLinePrefix = "DEVTYPE_BENCH_RESULT "

    public static var isBenchModeEnabled: Bool {
        ProcessInfo.processInfo.environment["DEVTYPE_BENCH"] == "1"
    }

    private static func elapsedMs(
        now: () -> UInt64 = { DispatchTime.now().uptimeNanoseconds },
        _ body: () -> Void
    ) -> Double {
        let start = now()
        body()
        return Double(now() &- start) / 1_000_000
    }

    /// Thread CPU time elapsed while running `body`, in milliseconds.
    public static func threadCPUMilliseconds(_ body: () -> Void) -> Double {
        let start = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        body()
        return Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) &- start) / 1_000_000
    }

    /// Minimum of `runs` timed executions after `warmup` untimed ones (wall-clock ms).
    ///
    /// `now` is the clock. Tests pass a counter so a loaded machine cannot turn a one
    /// millisecond sleep into a failure of the min-of-N rule.
    public static func measure(
        warmup: Int = 1,
        runs: Int = 5,
        now: @escaping () -> UInt64 = { DispatchTime.now().uptimeNanoseconds },
        _ body: () -> Void
    ) -> Double {
        precondition(runs > 0 && warmup >= 0, "runs must be positive")
        for _ in 0..<warmup { body() }
        var best = Double.infinity
        for _ in 0..<runs { best = min(best, elapsedMs(now: now, body)) }
        return best
    }

    /// Alternating A/B minimums in wall-clock milliseconds.
    public static func interleaved(
        warmup: Int = 1,
        rounds: Int = 5,
        _ a: () -> Void,
        _ b: () -> Void
    ) -> (a: Double, b: Double) {
        interleaved(warmup: warmup, rounds: rounds, reset: {}, a, b)
    }

    /// Alternating A/B minimums in wall-clock milliseconds, invoking `reset` before each arm.
    public static func interleaved(
        warmup: Int = 1,
        rounds: Int = 5,
        reset: () -> Void,
        _ a: () -> Void,
        _ b: () -> Void
    ) -> (a: Double, b: Double) {
        precondition(rounds > 0 && warmup >= 0, "rounds must be positive")
        for _ in 0..<warmup {
            reset()
            a()
            reset()
            b()
        }
        var bestA = Double.infinity
        var bestB = Double.infinity
        for _ in 0..<rounds {
            reset()
            bestA = min(bestA, elapsedMs(a))
            reset()
            bestB = min(bestB, elapsedMs(b))
        }
        return (bestA, bestB)
    }

    /// Alternating A/B minimums measured with `CLOCK_THREAD_CPUTIME_ID` (milliseconds).
    ///
    /// Designed for always-on CI checks: thread CPU time ignores preemption by other processes
    /// on shared runners, and interleaving cancels thermal or core-type drift.
    public static func interleavedThreadCPU(
        warmup: Int = 1,
        rounds: Int = 5,
        reset: () -> Void = {},
        _ a: () -> Void,
        _ b: () -> Void
    ) -> (a: Double, b: Double) {
        precondition(rounds > 0 && warmup >= 0, "rounds must be positive")
        for _ in 0..<warmup {
            reset()
            a()
            reset()
            b()
        }
        var bestA = Double.infinity
        var bestB = Double.infinity
        for _ in 0..<rounds {
            reset()
            bestA = min(bestA, threadCPUMilliseconds(a))
            reset()
            bestB = min(bestB, threadCPUMilliseconds(b))
        }
        return (bestA, bestB)
    }

    /// What a scaled-up input costs next to the base one, for tests that pin a growth curve
    /// rather than an absolute time. Returns each size's least thread CPU time in seconds,
    /// so the caller asserts on `scaled / base`.
    ///
    /// The clock is the thread's CPU time (`CLOCK_THREAD_CPUTIME_ID`), not elapsed wall time:
    /// a full suite on a loaded machine deschedules the test and pages it in from swap, and
    /// wall-clock charged that to whichever size it landed on. Each size is still measured
    /// `rounds` times, interleaved, keeping the least, because CPU time alone does not even
    /// out which core the thread ran on or what it was contending with. The base reading is
    /// floored at `floorSeconds` (default 0.5 ms) so timer resolution cannot dominate the ratio.
    public static func growthMinimums<Input>(
        rounds: Int = 7,
        warmup: Int = 1,
        floorSeconds: Double = 0.0_005,
        base: Input,
        scaled: Input,
        _ run: (Input) -> Void
    ) -> (base: Double, scaled: Double) {
        precondition(rounds > 0 && warmup >= 0, "rounds must be positive")
        precondition(floorSeconds > 0, "floorSeconds must be positive")
        func seconds(_ input: Input) -> Double {
            let started = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
            run(input)
            return Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) &- started) / 1_000_000_000
        }

        for _ in 0..<warmup {
            run(base)
            run(scaled)
        }
        var bestBase = Double.infinity
        var bestScaled = Double.infinity
        for _ in 0..<rounds {
            bestBase = min(bestBase, seconds(base))
            bestScaled = min(bestScaled, seconds(scaled))
        }
        return (max(bestBase, floorSeconds), bestScaled)
    }

    public static func verdict(measuredMs: Double, ceilingMs: Double) -> Verdict {
        Verdict(measuredMs: measuredMs, ceilingMs: ceilingMs)
    }

    /// Formats a machine-readable JSON metric line for `Scripts/run-benchmarks.sh`.
    ///
    /// This is the one benchmark recording format. `run-benchmarks.sh` folds these lines into its
    /// JSON report, `check-benchmark-baseline.py` gates on it, and `emit-devtype-claims.py`
    /// publishes it as `docs/benchmarks/devtype-claims.json`. `label` is the human-readable
    /// claim; `comparisonMs` and `speedup` carry the slower arm of an interleaved A/B pair.
    public static func formatMetricLine(
        id: String,
        suite: String,
        measuredMs: Double,
        ceilingMs: Double? = nil,
        label: String? = nil,
        comparisonMs: Double? = nil,
        speedup: Double? = nil
    ) -> String {
        func rounded(_ value: Double) -> Double { (value * 1_000_000).rounded() / 1_000_000 }
        let safeMeasured = measuredMs.isFinite ? rounded(measuredMs) : 0
        var payload: [String: Any] = [
            "id": id,
            "suite": suite,
            "measured_ms": safeMeasured
        ]
        if let ceilingMs, ceilingMs.isFinite {
            payload["ceiling_ms"] = rounded(ceilingMs)
        }
        if let label, !label.isEmpty {
            payload["label"] = label
        }
        if let comparisonMs, comparisonMs.isFinite {
            payload["comparison_ms"] = rounded(comparisonMs)
        }
        if let speedup, speedup.isFinite {
            payload["speedup"] = rounded(speedup)
        }
        guard let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]),
              let json = String(data: data, encoding: .utf8) else {
            return "\(metricLinePrefix){\"id\":\"\(id)\",\"measured_ms\":\(safeMeasured),\"suite\":\"\(suite)\"}"
        }
        return "\(metricLinePrefix)\(json)"
    }

    /// Prints a structured `DEVTYPE_BENCH_RESULT <json>` line consumed by `Scripts/run-benchmarks.sh`.
    public static func recordMetric(
        id: String,
        suite: String,
        measuredMs: Double,
        ceilingMs: Double? = nil,
        label: String? = nil,
        comparisonMs: Double? = nil,
        speedup: Double? = nil
    ) {
        // XCTest reports on stderr. Buffered stdout that fills mid-line is written in two pieces
        // with a "Test Case" line between them, and the parser rejects the broken JSON.
        fflush(stdout)
        defer { fflush(stdout) }
        print(formatMetricLine(
            id: id,
            suite: suite,
            measuredMs: measuredMs,
            ceilingMs: ceilingMs,
            label: label,
            comparisonMs: comparisonMs,
            speedup: speedup
        ))
    }
}
