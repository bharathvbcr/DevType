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
/// Skips cleanly when `DEVTYPE_BENCH` is unset, `DEVTYPE_SKIP_LIVE_AI=1`, `FoundationModels` is
/// unavailable at compile time, the OS is below macOS 26, the model is unavailable, or macOS
/// defers the request for system state (`.deferredBySystem`).
final class AITransformBenchmarkTests: XCTestCase {

    /// Generous release-build ceilings (~10x expected single-shot latency on Apple Silicon)
    /// to catch severe prefill/retry regressions without flaking on thermal variance.
    private static let singleShotTTFTCeilingMs: Double = 15_000
    private static let singleShotTotalCeilingMs: Double = 30_000
    private static let multiLineTotalCeilingMs: Double = 60_000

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
                completionQueue: .global(qos: .userInitiated)
            ) { result in
                continuation.resume(returning: result)
            }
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

        print(String(
            format: "  AI single-shot cold      ttft %7.1f ms  total %7.1f ms (ceilings %.0f / %.0f ms)",
            bestColdTTFTMs,
            bestColdTotalMs,
            Self.singleShotTTFTCeilingMs,
            Self.singleShotTotalCeilingMs
        ))
        print(String(
            format: "  AI single-shot prewarmed ttft %7.1f ms  total %7.1f ms (ceilings %.0f / %.0f ms)",
            bestPrewarmedTTFTMs,
            bestPrewarmedTotalMs,
            Self.singleShotTTFTCeilingMs,
            Self.singleShotTotalCeilingMs
        ))

        let coldTTFTVerdict = BenchmarkGate.verdict(
            measuredMs: bestColdTTFTMs,
            ceilingMs: Self.singleShotTTFTCeilingMs
        )
        if !coldTTFTVerdict.passed {
            XCTFail(String(
                format: "Cold single-shot TTFT %.1f ms exceeds ceiling %.0f ms",
                bestColdTTFTMs,
                Self.singleShotTTFTCeilingMs
            ))
        }

        let coldTotalVerdict = BenchmarkGate.verdict(
            measuredMs: bestColdTotalMs,
            ceilingMs: Self.singleShotTotalCeilingMs
        )
        if !coldTotalVerdict.passed {
            XCTFail(String(
                format: "Cold single-shot total %.1f ms exceeds ceiling %.0f ms",
                bestColdTotalMs,
                Self.singleShotTotalCeilingMs
            ))
        }

        let warmTTFTVerdict = BenchmarkGate.verdict(
            measuredMs: bestPrewarmedTTFTMs,
            ceilingMs: Self.singleShotTTFTCeilingMs
        )
        if !warmTTFTVerdict.passed {
            XCTFail(String(
                format: "Prewarmed single-shot TTFT %.1f ms exceeds ceiling %.0f ms",
                bestPrewarmedTTFTMs,
                Self.singleShotTTFTCeilingMs
            ))
        }

        let warmTotalVerdict = BenchmarkGate.verdict(
            measuredMs: bestPrewarmedTotalMs,
            ceilingMs: Self.singleShotTotalCeilingMs
        )
        if !warmTotalVerdict.passed {
            XCTFail(String(
                format: "Prewarmed single-shot total %.1f ms exceeds ceiling %.0f ms",
                bestPrewarmedTotalMs,
                Self.singleShotTotalCeilingMs
            ))
        }
        #endif
    }

    /// Measures multi-line proofread latency and 1+N line-repair / retry amplification via
    /// `AIDiagnosticsStore.shared.recentTransformRuns()`.
    func testMultiLineProofreadAmplificationBenchmark() async throws {
        try requireBenchAndLiveModel()
        #if canImport(FoundationModels)
        guard #available(macOS 26.0, *) else { return }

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
            format: "  AI multi-line proofread  total %7.1f ms  calls=%d retries=%d chunks=%d lineRepair=%@ (ceiling %.0f ms)",
            bestTotalMs,
            run.generationCalls,
            run.policyRetries,
            run.chunkCount,
            lineRepairLabel,
            Self.multiLineTotalCeilingMs
        ))

        let verdict = BenchmarkGate.verdict(
            measuredMs: bestTotalMs,
            ceilingMs: Self.multiLineTotalCeilingMs
        )
        if !verdict.passed {
            XCTFail(String(
                format: "Multi-line proofread %.1f ms exceeds ceiling %.0f ms",
                bestTotalMs,
                Self.multiLineTotalCeilingMs
            ))
        }
        #endif
    }
}
