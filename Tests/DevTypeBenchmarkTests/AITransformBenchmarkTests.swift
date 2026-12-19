import BenchmarkTestSupport
import XCTest
@testable import ExpanderEngine

/// Live on-device AI transform latency and amplification benchmarks.
///
/// Set `DEVTYPE_BENCH=1` on macOS 26+ with Apple Intelligence available to run:
/// ```sh
/// DEVTYPE_BENCH=1 swift test -c release -Xswiftc -enable-testing -Xswiftc -DDEBUG --filter 'AITransformBenchmarkTests'
/// ```
///
/// Emits structured `DEVTYPE_BENCH_RESULT <json>` metrics for `Scripts/run-benchmarks.sh` and
/// gates each metric against committed baseline targets and regression percentages in
/// `Eval/baseline.json`.
///
/// Skips cleanly when `DEVTYPE_BENCH` is unset, `DEVTYPE_SKIP_LIVE_AI=1`, `FoundationModels` is
/// unavailable at compile time, the OS is below macOS 26, the model is unavailable, or macOS
/// defers the request for system state (`.deferredBySystem`).
final class AITransformBenchmarkTests: XCTestCase {

    private struct LatencyBaselineEntry: Decodable {
        let baselineMs: Double
        let maxRegressionPercent: Double
        let ceilingMs: Double?
        /// False for a provisional (unmeasured) baseline: only `ceilingMs` is enforced.
        var enforcesRegression = true

        private enum CodingKeys: String, CodingKey {
            case baselineMs, maxRegressionPercent, ceilingMs
        }

        init(baselineMs: Double, maxRegressionPercent: Double, ceilingMs: Double?, enforcesRegression: Bool = true) {
            self.baselineMs = baselineMs
            self.maxRegressionPercent = maxRegressionPercent
            self.ceilingMs = ceilingMs
            self.enforcesRegression = enforcesRegression
        }

        var maxAllowedMs: Double {
            let regressionCeiling = baselineMs * (1.0 + max(0.0, maxRegressionPercent) / 100.0)
            if let ceilingMs {
                return enforcesRegression ? min(regressionCeiling, ceilingMs) : ceilingMs
            }
            return regressionCeiling
        }
    }

    private struct BaselineProvenanceDocument: Decodable {
        let provisional: Bool?
    }

    private struct BaselineDocument: Decodable {
        let provenance: BaselineProvenanceDocument?
        let latencyBenchmarks: [String: LatencyBaselineEntry]?
    }

    private static let suiteName = "AITransformBenchmarkTests"

    /// Used only when Eval/baseline.json is missing or unreadable: no measured numbers back
    /// these, so they gate on main's previous absolute ceilings (15 s / 30 s / 60 s) only.
    private static let fallbackBaselines: [String: LatencyBaselineEntry] = [
        "ai_transform.single_shot_cold_ttft": LatencyBaselineEntry(
            baselineMs: 1_200.0,
            maxRegressionPercent: 35.0,
            ceilingMs: 15_000.0,
            enforcesRegression: false
        ),
        "ai_transform.single_shot_cold_total": LatencyBaselineEntry(
            baselineMs: 2_400.0,
            maxRegressionPercent: 35.0,
            ceilingMs: 30_000.0,
            enforcesRegression: false
        ),
        "ai_transform.single_shot_prewarmed_ttft": LatencyBaselineEntry(
            baselineMs: 800.0,
            maxRegressionPercent: 35.0,
            ceilingMs: 15_000.0,
            enforcesRegression: false
        ),
        "ai_transform.single_shot_prewarmed_total": LatencyBaselineEntry(
            baselineMs: 1_800.0,
            maxRegressionPercent: 35.0,
            ceilingMs: 30_000.0,
            enforcesRegression: false
        ),
        "ai_transform.multiline_proofread_total": LatencyBaselineEntry(
            baselineMs: 4_500.0,
            maxRegressionPercent: 40.0,
            ceilingMs: 60_000.0,
            enforcesRegression: false
        )
    ]

    private static func loadLatencyBaselines() -> [String: LatencyBaselineEntry] {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let baselineURL = repoRoot.appendingPathComponent("Eval/baseline.json")
        guard let data = try? Data(contentsOf: baselineURL),
              let doc = try? JSONDecoder().decode(BaselineDocument.self, from: data),
              let configured = doc.latencyBenchmarks,
              !configured.isEmpty else {
            return fallbackBaselines
        }
        guard doc.provenance?.provisional == true else { return configured }
        return configured.mapValues { entry in
            LatencyBaselineEntry(
                baselineMs: entry.baselineMs,
                maxRegressionPercent: entry.maxRegressionPercent,
                ceilingMs: entry.ceilingMs,
                enforcesRegression: false
            )
        }
    }

    private static func baselineEntry(
        for metricID: String,
        in baselines: [String: LatencyBaselineEntry]
    ) -> LatencyBaselineEntry {
        baselines[metricID] ?? fallbackBaselines[metricID] ?? LatencyBaselineEntry(
            baselineMs: 1_500.0,
            maxRegressionPercent: 35.0,
            ceilingMs: 60_000.0,
            enforcesRegression: false
        )
    }

    private func requireBenchAndLiveModel() throws {
        try BenchmarkGate.requireBenchMode()
        if ProcessInfo.processInfo.environment["DEVTYPE_SKIP_LIVE_AI"] == "1" {
            throw XCTSkip("live model tests disabled by DEVTYPE_SKIP_LIVE_AI=1")
        }
        #if canImport(FoundationModels)
        guard #available(macOS 26.0, *) else { throw XCTSkip("needs macOS 26+") }
        guard case .available = AITextTransformSupport.availability else {
            throw XCTSkip("model unavailable: \(AITextTransformSupport.availability)")
        }
        #else
        throw XCTSkip("FoundationModels unavailable at compile time")
        #endif
    }

    #if canImport(FoundationModels)

    @available(macOS 26.0, *)
    private func runStreamingTransform(
        transformer: AITextTransformer,
        kind: AITransformKind,
        input: String
    ) async throws -> (output: String, run: AIDiagnosticsStore.TransformRun) {
        // `AIDiagnosticsStore.shared` is process-global: never reset it here (another test may
        // be recording into it), and pick this call's run by what identifies it rather than by
        // `.last`, which a concurrent transform can overtake.
        let startedAt = Date()
        let result: Result<String, AITransformError> = await withCheckedContinuation { continuation in
            _ = transformer.transformStreaming(
                kind: kind,
                input: input,
                onPartial: { _ in },
                completionQueue: .global(qos: .userInitiated),
                completion: { result in
                    continuation.resume(returning: result)
                }
            )
        }
        switch result {
        case .success(let output):
            let run = try XCTUnwrap(
                AIDiagnosticsStore.shared.recentTransformRuns().last { run in
                    run.kind == kind.rawValue
                        && run.outcome == "success"
                        && run.inputCharacters == input.count
                        && run.at >= startedAt
                },
                "Expected AITextTransformer to record a TransformRun for \(kind.rawValue)"
            )
            return (output, run)
        case .failure(.deferredBySystem):
            throw XCTSkip("macOS deferred the model request for system state (e.g. memory pressure)")
        case .failure(let error):
            XCTFail("AI transform benchmark failed for \(kind.rawValue): \(error)")
            throw error
        }
    }

    #endif

    /// Compares cold versus prewarmed single-shot streaming TTFT and total duration using
    /// `AIDiagnosticsStore.shared.recentTransformRuns()`.
    func testColdVersusPrewarmedSingleShotStreamingLatency() async throws {
        try requireBenchAndLiveModel()
        #if canImport(FoundationModels)
        guard #available(macOS 26.0, *) else { return }

        let baselines = Self.loadLatencyBaselines()
        let coldTTFTBaseline = Self.baselineEntry(for: "ai_transform.single_shot_cold_ttft", in: baselines)
        let coldTotalBaseline = Self.baselineEntry(for: "ai_transform.single_shot_cold_total", in: baselines)
        let warmTTFTBaseline = Self.baselineEntry(for: "ai_transform.single_shot_prewarmed_ttft", in: baselines)
        let warmTotalBaseline = Self.baselineEntry(for: "ai_transform.single_shot_prewarmed_total", in: baselines)

        let input = "Can you send me teh report by tommorow morning? its urgent."
        let rounds = 3
        var bestColdTTFTMs = Double.infinity
        var bestColdTotalMs = Double.infinity
        var bestPrewarmedTTFTMs = Double.infinity
        var bestPrewarmedTotalMs = Double.infinity

        for _ in 0..<rounds {
            let coldTransformer = AITextTransformer()
            let cold = try await runStreamingTransform(
                transformer: coldTransformer,
                kind: .proofread,
                input: input
            )
            XCTAssertFalse(cold.run.wasPrewarmed)
            let coldTTFT = try XCTUnwrap(
                cold.run.timeToFirstTokenMilliseconds,
                "Streaming transform should record TTFT on first publishable snapshot"
            )
            bestColdTTFTMs = min(bestColdTTFTMs, Double(coldTTFT))
            bestColdTotalMs = min(bestColdTotalMs, Double(cold.run.elapsedMilliseconds))

            let warmTransformer = AITextTransformer()
            await warmTransformer.prewarm(kind: .proofread)
            let warm = try await runStreamingTransform(
                transformer: warmTransformer,
                kind: .proofread,
                input: input
            )
            XCTAssertTrue(warm.run.wasPrewarmed)
            let warmTTFT = try XCTUnwrap(
                warm.run.timeToFirstTokenMilliseconds,
                "Prewarmed streaming transform should record TTFT on first publishable snapshot"
            )
            bestPrewarmedTTFTMs = min(bestPrewarmedTTFTMs, Double(warmTTFT))
            bestPrewarmedTotalMs = min(bestPrewarmedTotalMs, Double(warm.run.elapsedMilliseconds))
        }

        BenchmarkGate.recordMetric(
            id: "ai_transform.single_shot_cold_ttft",
            suite: Self.suiteName,
            measuredMs: bestColdTTFTMs,
            ceilingMs: coldTTFTBaseline.maxAllowedMs,
            label: "AI single-shot cold TTFT"
        )
        BenchmarkGate.recordMetric(
            id: "ai_transform.single_shot_cold_total",
            suite: Self.suiteName,
            measuredMs: bestColdTotalMs,
            ceilingMs: coldTotalBaseline.maxAllowedMs,
            label: "AI single-shot cold total"
        )
        BenchmarkGate.recordMetric(
            id: "ai_transform.single_shot_prewarmed_ttft",
            suite: Self.suiteName,
            measuredMs: bestPrewarmedTTFTMs,
            ceilingMs: warmTTFTBaseline.maxAllowedMs,
            label: "AI single-shot prewarmed TTFT",
            comparisonMs: bestColdTTFTMs,
            speedup: bestPrewarmedTTFTMs > 0 ? bestColdTTFTMs / bestPrewarmedTTFTMs : nil
        )
        BenchmarkGate.recordMetric(
            id: "ai_transform.single_shot_prewarmed_total",
            suite: Self.suiteName,
            measuredMs: bestPrewarmedTotalMs,
            ceilingMs: warmTotalBaseline.maxAllowedMs,
            label: "AI single-shot prewarmed total",
            comparisonMs: bestColdTotalMs,
            speedup: bestPrewarmedTotalMs > 0 ? bestColdTotalMs / bestPrewarmedTotalMs : nil
        )

        assertWithinBaseline(
            name: "Cold single-shot TTFT",
            measuredMs: bestColdTTFTMs,
            baseline: coldTTFTBaseline
        )
        assertWithinBaseline(
            name: "Cold single-shot total",
            measuredMs: bestColdTotalMs,
            baseline: coldTotalBaseline
        )
        assertWithinBaseline(
            name: "Prewarmed single-shot TTFT",
            measuredMs: bestPrewarmedTTFTMs,
            baseline: warmTTFTBaseline
        )
        assertWithinBaseline(
            name: "Prewarmed single-shot total",
            measuredMs: bestPrewarmedTotalMs,
            baseline: warmTotalBaseline
        )
        #endif
    }

    /// Measures multi-line proofread latency and 1+N line-repair / retry amplification via
    /// `AIDiagnosticsStore.shared.recentTransformRuns()`.
    func testMultiLineProofreadAmplificationBenchmark() async throws {
        try requireBenchAndLiveModel()
        #if canImport(FoundationModels)
        guard #available(macOS 26.0, *) else { return }

        let baselines = Self.loadLatencyBaselines()
        let multiLineBaseline = Self.baselineEntry(for: "ai_transform.multiline_proofread_total", in: baselines)

        let input = "first paragrah has a typo.\n\n\nsecond one to.\nand a third line here"
        let rounds = 2
        var bestTotalMs = Double.infinity
        var observedRun: AIDiagnosticsStore.TransformRun?

        for _ in 0..<rounds {
            let transformer = AITextTransformer()
            let sample = try await runStreamingTransform(
                transformer: transformer,
                kind: .proofread,
                input: input
            )
            XCTAssertTrue(
                AITransformText.preservesLineStructure(input: input, output: sample.output),
                "Multi-line proofread must preserve line structure"
            )
            XCTAssertGreaterThanOrEqual(sample.run.generationCalls, 1)
            if sample.run.usedLineRepair {
                XCTAssertGreaterThan(sample.run.chunkCount, 1)
                XCTAssertGreaterThan(sample.run.generationCalls, 1)
            }
            if Double(sample.run.elapsedMilliseconds) < bestTotalMs {
                bestTotalMs = Double(sample.run.elapsedMilliseconds)
                observedRun = sample.run
            }
        }

        let run = try XCTUnwrap(observedRun)
        let lineRepairLabel: NSString = run.usedLineRepair ? "true" : "false"
        print(String(
            format: "  AI multi-line proofread  total %7.1f ms  calls=%d retries=%d chunks=%d lineRepair=%@ (baseline %.0f ms +%.0f%%)",
            bestTotalMs,
            run.generationCalls,
            run.policyRetries,
            run.chunkCount,
            lineRepairLabel,
            multiLineBaseline.baselineMs,
            multiLineBaseline.maxRegressionPercent
        ))

        BenchmarkGate.recordMetric(
            id: "ai_transform.multiline_proofread_total",
            suite: Self.suiteName,
            measuredMs: bestTotalMs,
            ceilingMs: multiLineBaseline.maxAllowedMs,
            label: "AI multi-line proofread total"
        )

        assertWithinBaseline(
            name: "Multi-line proofread",
            measuredMs: bestTotalMs,
            baseline: multiLineBaseline
        )
        #endif
    }

    private func assertWithinBaseline(
        name: String,
        measuredMs: Double,
        baseline: LatencyBaselineEntry
    ) {
        let verdict = BenchmarkGate.verdict(
            measuredMs: measuredMs,
            ceilingMs: baseline.maxAllowedMs
        )
        if !verdict.passed {
            XCTFail(String(
                format: "%@ %.1f ms exceeds baseline ceiling %.1f ms (baseline %.1f ms + %.0f%%)",
                name,
                measuredMs,
                baseline.maxAllowedMs,
                baseline.baselineMs,
                baseline.maxRegressionPercent
            ))
        }
    }
}
