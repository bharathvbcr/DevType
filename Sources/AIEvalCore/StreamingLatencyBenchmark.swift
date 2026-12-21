import ExpanderEngine
import Foundation

// MARK: - Streaming Latency & Multi-Line Amplification Benchmarks

public enum StreamingLatencyMetricID {
    public static let singleShotColdTTFT = "ai_transform.single_shot_cold_ttft"
    public static let singleShotColdTotal = "ai_transform.single_shot_cold_total"
    public static let singleShotPrewarmedTTFT = "ai_transform.single_shot_prewarmed_ttft"
    public static let singleShotPrewarmedTotal = "ai_transform.single_shot_prewarmed_total"
    public static let multiLineProofreadTotal = "ai_transform.multiline_proofread_total"
    public static let proactivePrewarmedTTFT = "ai_proactive.prewarmed_ttft"
    public static let speculativeKeystrokeCancelMs = "ai_proactive.keystroke_cancel_ms"

    public static let all: [String] = [
        singleShotColdTTFT,
        singleShotColdTotal,
        singleShotPrewarmedTTFT,
        singleShotPrewarmedTotal,
        multiLineProofreadTotal,
        proactivePrewarmedTTFT,
        speculativeKeystrokeCancelMs
    ]
}

public struct DualLanePreemptionSample: Equatable, Sendable {
    public let explicitSample: StreamingTransformSample
    public let keystrokeCancelMs: Double
    public let peakMemoryOverheadMB: Double?

    public init(
        explicitSample: StreamingTransformSample,
        keystrokeCancelMs: Double,
        peakMemoryOverheadMB: Double? = nil
    ) {
        self.explicitSample = explicitSample
        self.keystrokeCancelMs = keystrokeCancelMs
        self.peakMemoryOverheadMB = peakMemoryOverheadMB
    }
}

public struct StreamingTransformSample: Equatable, Sendable {
    public let output: String
    public let timeToFirstTokenMs: Double?
    public let totalMs: Double
    public let wasPrewarmed: Bool
    public let generationCalls: Int
    public let policyRetries: Int
    public let chunkCount: Int
    public let usedLineRepair: Bool

    public init(
        output: String,
        timeToFirstTokenMs: Double?,
        totalMs: Double,
        wasPrewarmed: Bool,
        generationCalls: Int,
        policyRetries: Int,
        chunkCount: Int,
        usedLineRepair: Bool
    ) {
        self.output = output
        self.timeToFirstTokenMs = timeToFirstTokenMs
        self.totalMs = totalMs
        self.wasPrewarmed = wasPrewarmed
        self.generationCalls = generationCalls
        self.policyRetries = policyRetries
        self.chunkCount = chunkCount
        self.usedLineRepair = usedLineRepair
    }
}

public struct StreamingLatencyMetricResult: Codable, Equatable, Sendable {
    public let id: String
    public let suite: String
    public let label: String
    public let measuredMs: Double
    public let baselineMs: Double
    public let maxRegressionPercent: Double
    public let allowedMs: Double
    public let ceilingMs: Double?
    public let regressionPercent: Double
    public let passed: Bool
    public let deferralRetries: Int
    public let generationCalls: Int?
    public let policyRetries: Int?
    public let chunkCount: Int?
    public let usedLineRepair: Bool?
    public let lineStructurePreserved: Bool?
    public let failureReason: String?

    public init(
        id: String,
        suite: String = "AITransformBenchmarkTests",
        label: String,
        measuredMs: Double,
        baselineMs: Double,
        maxRegressionPercent: Double,
        allowedMs: Double,
        ceilingMs: Double? = nil,
        regressionPercent: Double,
        passed: Bool,
        deferralRetries: Int = 0,
        generationCalls: Int? = nil,
        policyRetries: Int? = nil,
        chunkCount: Int? = nil,
        usedLineRepair: Bool? = nil,
        lineStructurePreserved: Bool? = nil,
        failureReason: String? = nil
    ) {
        self.id = id
        self.suite = suite
        self.label = label
        self.measuredMs = measuredMs
        self.baselineMs = baselineMs
        self.maxRegressionPercent = maxRegressionPercent
        self.allowedMs = allowedMs
        self.ceilingMs = ceilingMs
        self.regressionPercent = regressionPercent
        self.passed = passed
        self.deferralRetries = deferralRetries
        self.generationCalls = generationCalls
        self.policyRetries = policyRetries
        self.chunkCount = chunkCount
        self.usedLineRepair = usedLineRepair
        self.lineStructurePreserved = lineStructurePreserved
        self.failureReason = failureReason
    }

    /// Formats a `DEVTYPE_BENCH_RESULT <json>` line compatible with `Scripts/run-benchmarks.sh`.
    public func formatBenchResultLine() -> String {
        func rounded(_ value: Double) -> Double { (value * 1_000_000).rounded() / 1_000_000 }
        let safeMeasured = measuredMs.isFinite ? rounded(measuredMs) : 0
        var payload: [String: Any] = [
            "id": id,
            "suite": suite,
            "measured_ms": safeMeasured,
            "label": label
        ]
        let effectiveCeiling = ceilingMs.map { min($0, allowedMs) } ?? allowedMs
        if effectiveCeiling.isFinite {
            payload["ceiling_ms"] = rounded(effectiveCeiling)
        }
        guard let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]),
              let json = String(bytes: data, encoding: .utf8) else {
            return "DEVTYPE_BENCH_RESULT {\"id\":\"\(id)\",\"measured_ms\":\(safeMeasured),\"suite\":\"\(suite)\"}"
        }
        return "DEVTYPE_BENCH_RESULT \(json)"
    }
}

public protocol AIStreamingBenchmarkExecutor: Sendable {
    func runStreaming(
        kind: AITransformKind,
        input: String,
        prewarm: Bool
    ) async -> Result<StreamingTransformSample, AITransformError>

    func runDualLanePreemption(
        kind: AITransformKind,
        speculativeInput: String,
        explicitInput: String
    ) async -> Result<DualLanePreemptionSample, AITransformError>
}

public extension AIStreamingBenchmarkExecutor {
    func runDualLanePreemption(
        kind: AITransformKind,
        speculativeInput: String,
        explicitInput: String
    ) async -> Result<DualLanePreemptionSample, AITransformError> {
        let explicitResult = await runStreaming(
            kind: kind,
            input: explicitInput,
            prewarm: true
        )
        return explicitResult.map { sample in
            DualLanePreemptionSample(
                explicitSample: sample,
                keystrokeCancelMs: 0.0
            )
        }
    }
}

/// Executes streaming latency benchmarks through any `AITransformBackend` (including
/// `LocalHTTPTransformBackend` and `AITransformRouter`) using `AIDiagnosticsStore.TransformRun`
/// timing records with wall-clock fallback when a test double does not record diagnostics.
public struct BackendAIStreamingBenchmarkExecutor: AIStreamingBenchmarkExecutor {
    private let backend: any AITransformBackend

    public init(backend: any AITransformBackend) {
        self.backend = backend
    }

    public func runStreaming(
        kind: AITransformKind,
        input: String,
        prewarm: Bool
    ) async -> Result<StreamingTransformSample, AITransformError> {
        if prewarm {
            await backend.prewarm(kind: kind, customInstructions: nil)
        }

        let startedAt = Date()
        let startedNs = DispatchTime.now().uptimeNanoseconds
        let firstPartialTracker = FirstPartialTimestampTracker()
        let result: Result<String, AITransformError> = await withCheckedContinuation { continuation in
            _ = backend.transformStreaming(
                kind: kind,
                input: input,
                customInstructions: nil,
                after: nil,
                onPartial: { partial in
                    if let partial, !partial.isEmpty {
                        firstPartialTracker.recordIfNeeded()
                    }
                },
                completionQueue: .global(qos: .userInitiated),
                completion: { result in
                    continuation.resume(returning: result)
                }
            )
        }
        let finishedNs = DispatchTime.now().uptimeNanoseconds

        switch result {
        case .success(let output):
            if let run = AIDiagnosticsStore.shared.recentTransformRuns().last(where: { run in
                run.kind == kind.rawValue
                    && run.outcome == "success"
                    && run.inputCharacters == input.count
                    && run.at >= startedAt
            }) {
                let ttftMs = run.timeToFirstTokenMilliseconds.map(Double.init)
                    ?? firstPartialTracker.elapsedMilliseconds(since: startedNs)
                return .success(StreamingTransformSample(
                    output: output,
                    timeToFirstTokenMs: ttftMs,
                    totalMs: Double(run.elapsedMilliseconds),
                    wasPrewarmed: run.wasPrewarmed,
                    generationCalls: run.generationCalls,
                    policyRetries: run.policyRetries,
                    chunkCount: run.chunkCount,
                    usedLineRepair: run.usedLineRepair
                ))
            }

            let elapsedMs = finishedNs >= startedNs
                ? Double(finishedNs - startedNs) / 1_000_000.0
                : 0.0
            let ttftMs = firstPartialTracker.elapsedMilliseconds(since: startedNs) ?? elapsedMs
            return .success(StreamingTransformSample(
                output: output,
                timeToFirstTokenMs: ttftMs,
                totalMs: elapsedMs,
                wasPrewarmed: prewarm,
                generationCalls: 1,
                policyRetries: 0,
                chunkCount: 1,
                usedLineRepair: false
            ))
        case .failure(let error):
            return .failure(error)
        }
    }

    public func runDualLanePreemption(
        kind: AITransformKind,
        speculativeInput: String,
        explicitInput: String
    ) async -> Result<DualLanePreemptionSample, AITransformError> {
        await backend.prewarm(lane: .speculative, kind: kind, customInstructions: nil)
        await backend.prewarm(lane: .explicit, kind: kind, customInstructions: nil)

        let speculativeHandle = backend.transformStreaming(
            lane: .speculative,
            kind: kind,
            input: speculativeInput,
            customInstructions: nil,
            after: nil,
            onPartial: nil,
            completionQueue: .global(qos: .utility),
            completion: { _ in }
        )

        let cancelStartNs = DispatchTime.now().uptimeNanoseconds
        speculativeHandle.discard()
        await backend.cancelSpeculative()
        let cancelEndNs = DispatchTime.now().uptimeNanoseconds
        let cancelMs = cancelEndNs >= cancelStartNs
            ? Double(cancelEndNs - cancelStartNs) / 1_000_000.0
            : 0.0

        let explicitResult = await runStreaming(kind: kind, input: explicitInput, prewarm: false)
        return explicitResult.map { sample in
            DualLanePreemptionSample(
                explicitSample: sample,
                keystrokeCancelMs: cancelMs
            )
        }
    }
}

private final class FirstPartialTimestampTracker: @unchecked Sendable {
    private let lock = NSLock()
    private var timestampNanoseconds: UInt64?

    func recordIfNeeded(now: UInt64 = DispatchTime.now().uptimeNanoseconds) {
        lock.lock()
        defer { lock.unlock() }
        if timestampNanoseconds == nil {
            timestampNanoseconds = now
        }
    }

    func elapsedMilliseconds(since startedAtNanoseconds: UInt64) -> Double? {
        lock.lock()
        let recorded = timestampNanoseconds
        lock.unlock()
        guard let recorded, recorded >= startedAtNanoseconds else { return nil }
        return Double(recorded - startedAtNanoseconds) / 1_000_000.0
    }
}

#if canImport(FoundationModels)
@available(macOS 26.0, *)
public struct LiveAIStreamingBenchmarkExecutor: AIStreamingBenchmarkExecutor {
    public init() {}

    public func runStreaming(
        kind: AITransformKind,
        input: String,
        prewarm: Bool
    ) async -> Result<StreamingTransformSample, AITransformError> {
        let transformer = AITextTransformer()
        if prewarm {
            await transformer.prewarm(kind: kind)
        }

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
            guard let run = AIDiagnosticsStore.shared.recentTransformRuns().last(where: { run in
                run.kind == kind.rawValue
                    && run.outcome == "success"
                    && run.inputCharacters == input.count
                    && run.at >= startedAt
            }) else {
                return .failure(.unknown("Missing AIDiagnosticsStore TransformRun for \(kind.rawValue)"))
            }
            return .success(StreamingTransformSample(
                output: output,
                timeToFirstTokenMs: run.timeToFirstTokenMilliseconds.map(Double.init),
                totalMs: Double(run.elapsedMilliseconds),
                wasPrewarmed: run.wasPrewarmed,
                generationCalls: run.generationCalls,
                policyRetries: run.policyRetries,
                chunkCount: run.chunkCount,
                usedLineRepair: run.usedLineRepair
            ))
        case .failure(let error):
            return .failure(error)
        }
    }

    public func runDualLanePreemption(
        kind: AITransformKind,
        speculativeInput: String,
        explicitInput: String
    ) async -> Result<DualLanePreemptionSample, AITransformError> {
        let transformer = AITextTransformer()
        await transformer.prewarm(lane: .speculative, kind: kind)
        await transformer.prewarm(lane: .explicit, kind: kind)

        let speculativeHandle = transformer.transformStreaming(
            lane: .speculative,
            kind: kind,
            input: speculativeInput,
            onPartial: nil,
            completionQueue: .global(qos: .utility),
            completion: { _ in }
        )

        let cancelStartNs = DispatchTime.now().uptimeNanoseconds
        speculativeHandle.discard()
        await transformer.cancelSpeculative(reason: "keystroke")
        let cancelEndNs = DispatchTime.now().uptimeNanoseconds
        let cancelMs = cancelEndNs >= cancelStartNs
            ? Double(cancelEndNs - cancelStartNs) / 1_000_000.0
            : 0.0

        let startedAt = Date()
        let result: Result<String, AITransformError> = await withCheckedContinuation { continuation in
            _ = transformer.transformStreaming(
                lane: .explicit,
                kind: kind,
                input: explicitInput,
                onPartial: { _ in },
                completionQueue: .global(qos: .userInitiated),
                completion: { result in
                    continuation.resume(returning: result)
                }
            )
        }

        switch result {
        case .success(let output):
            guard let run = AIDiagnosticsStore.shared.recentTransformRuns().last(where: { run in
                run.kind == kind.rawValue
                    && run.lane == AITransformLane.explicit.rawValue
                    && run.outcome == "success"
                    && run.inputCharacters == explicitInput.count
                    && run.at >= startedAt
            }) else {
                return .failure(.unknown("Missing AIDiagnosticsStore TransformRun for \(kind.rawValue)"))
            }
            let sample = StreamingTransformSample(
                output: output,
                timeToFirstTokenMs: run.timeToFirstTokenMilliseconds.map(Double.init),
                totalMs: Double(run.elapsedMilliseconds),
                wasPrewarmed: run.wasPrewarmed,
                generationCalls: run.generationCalls,
                policyRetries: run.policyRetries,
                chunkCount: run.chunkCount,
                usedLineRepair: run.usedLineRepair
            )
            return .success(DualLanePreemptionSample(
                explicitSample: sample,
                keystrokeCancelMs: cancelMs
            ))
        case .failure(let error):
            return .failure(error)
        }
    }
}
#endif

public struct StreamingLatencyBenchmarkRunner {
    public static let singleShotInput = "Can you send me teh report by tommorow morning? its urgent."
    public static let multiLineInput = "first paragrah has a typo.\n\n\nsecond one to.\nand a third line here"

    private let executor: any AIStreamingBenchmarkExecutor
    private let sleep: @Sendable (UInt64) async -> Void

    public init(
        executor: any AIStreamingBenchmarkExecutor,
        sleep: @escaping @Sendable (UInt64) async -> Void = { nanoseconds in
            guard nanoseconds > 0 else { return }
            try? await Task.sleep(nanoseconds: nanoseconds)
        }
    ) {
        self.executor = executor
        self.sleep = sleep
    }

    public func run(
        baseline: EvalBaseline,
        singleShotRounds: Int = 3,
        multiLineRounds: Int = 2,
        proactiveRounds: Int = 2,
        maxDeferralRetries: Int = 3,
        deferralBackoffNanoseconds: UInt64 = 1_500_000_000
    ) async -> [StreamingLatencyMetricResult] {
        var results: [StreamingLatencyMetricResult] = []

        // 1. Cold vs Prewarmed single-shot streaming TTFT and total latency.
        var bestColdTTFTMs = Double.infinity
        var bestColdTotalMs = Double.infinity
        var bestWarmTTFTMs = Double.infinity
        var bestWarmTotalMs = Double.infinity
        var coldDeferrals = 0
        var warmDeferrals = 0
        var coldFailure: String?
        var warmFailure: String?

        for _ in 0..<max(1, singleShotRounds) {
            let (coldResult, coldRetries) = await executeWithRetries(
                kind: .proofread,
                input: Self.singleShotInput,
                prewarm: false,
                maxRetries: maxDeferralRetries,
                backoffNanoseconds: deferralBackoffNanoseconds
            )
            coldDeferrals += coldRetries
            switch coldResult {
            case .success(let sample):
                if let ttft = sample.timeToFirstTokenMs {
                    bestColdTTFTMs = min(bestColdTTFTMs, ttft)
                } else {
                    coldFailure = "Cold streaming transform did not record TTFT"
                }
                bestColdTotalMs = min(bestColdTotalMs, sample.totalMs)
            case .failure(let error):
                coldFailure = "Cold streaming transform failed: \(EvalRunner.errorLabel(error))"
            }

            let (warmResult, warmRetries) = await executeWithRetries(
                kind: .proofread,
                input: Self.singleShotInput,
                prewarm: true,
                maxRetries: maxDeferralRetries,
                backoffNanoseconds: deferralBackoffNanoseconds
            )
            warmDeferrals += warmRetries
            switch warmResult {
            case .success(let sample):
                if let ttft = sample.timeToFirstTokenMs {
                    bestWarmTTFTMs = min(bestWarmTTFTMs, ttft)
                } else {
                    warmFailure = "Prewarmed streaming transform did not record TTFT"
                }
                bestWarmTotalMs = min(bestWarmTotalMs, sample.totalMs)
            case .failure(let error):
                warmFailure = "Prewarmed streaming transform failed: \(EvalRunner.errorLabel(error))"
            }
        }

        results.append(Self.evaluateMetric(
            id: StreamingLatencyMetricID.singleShotColdTTFT,
            label: "AI single-shot cold streaming TTFT",
            measuredMs: bestColdTTFTMs.isFinite ? bestColdTTFTMs : 0,
            rule: baseline.latencyThreshold(for: StreamingLatencyMetricID.singleShotColdTTFT),
            enforceRegression: baseline.enforcesLatencyRegression,
            deferralRetries: coldDeferrals,
            executionFailure: coldFailure ?? (bestColdTTFTMs.isFinite ? nil : "No cold TTFT sample recorded")
        ))
        results.append(Self.evaluateMetric(
            id: StreamingLatencyMetricID.singleShotColdTotal,
            label: "AI single-shot cold streaming total",
            measuredMs: bestColdTotalMs.isFinite ? bestColdTotalMs : 0,
            rule: baseline.latencyThreshold(for: StreamingLatencyMetricID.singleShotColdTotal),
            enforceRegression: baseline.enforcesLatencyRegression,
            deferralRetries: coldDeferrals,
            executionFailure: coldFailure ?? (bestColdTotalMs.isFinite ? nil : "No cold total sample recorded")
        ))
        results.append(Self.evaluateMetric(
            id: StreamingLatencyMetricID.singleShotPrewarmedTTFT,
            label: "AI single-shot prewarmed streaming TTFT",
            measuredMs: bestWarmTTFTMs.isFinite ? bestWarmTTFTMs : 0,
            rule: baseline.latencyThreshold(for: StreamingLatencyMetricID.singleShotPrewarmedTTFT),
            enforceRegression: baseline.enforcesLatencyRegression,
            deferralRetries: warmDeferrals,
            executionFailure: warmFailure ?? (bestWarmTTFTMs.isFinite ? nil : "No prewarmed TTFT sample recorded")
        ))
        results.append(Self.evaluateMetric(
            id: StreamingLatencyMetricID.singleShotPrewarmedTotal,
            label: "AI single-shot prewarmed streaming total",
            measuredMs: bestWarmTotalMs.isFinite ? bestWarmTotalMs : 0,
            rule: baseline.latencyThreshold(for: StreamingLatencyMetricID.singleShotPrewarmedTotal),
            enforceRegression: baseline.enforcesLatencyRegression,
            deferralRetries: warmDeferrals,
            executionFailure: warmFailure ?? (bestWarmTotalMs.isFinite ? nil : "No prewarmed total sample recorded")
        ))

        // 2. Multi-line proofread latency & 1+N line-repair amplification.
        var bestMultiMs = Double.infinity
        var observedMulti: StreamingTransformSample?
        var multiDeferrals = 0
        var multiFailure: String?
        var lineStructurePreserved = true

        for _ in 0..<max(1, multiLineRounds) {
            let (multiResult, retries) = await executeWithRetries(
                kind: .proofread,
                input: Self.multiLineInput,
                prewarm: false,
                maxRetries: maxDeferralRetries,
                backoffNanoseconds: deferralBackoffNanoseconds
            )
            multiDeferrals += retries
            switch multiResult {
            case .success(let sample):
                let preserved = AITransformText.preservesLineStructure(input: Self.multiLineInput, output: sample.output)
                if !preserved {
                    lineStructurePreserved = false
                    multiFailure = "Multi-line proofread did not preserve line structure"
                }
                if sample.totalMs < bestMultiMs {
                    bestMultiMs = sample.totalMs
                    observedMulti = sample
                }
            case .failure(let error):
                multiFailure = "Multi-line proofread failed: \(EvalRunner.errorLabel(error))"
            }
        }

        let multiRule = baseline.latencyThreshold(for: StreamingLatencyMetricID.multiLineProofreadTotal)
        var amplificationFailure = multiFailure
        if amplificationFailure == nil,
           let sample = observedMulti,
           let maxCalls = multiRule.maxGenerationCalls,
           sample.generationCalls > maxCalls {
            amplificationFailure = "Generation calls (\(sample.generationCalls)) exceeded max amplification cap (\(maxCalls))"
        }

        results.append(Self.evaluateMetric(
            id: StreamingLatencyMetricID.multiLineProofreadTotal,
            label: "AI multi-line proofread total & amplification",
            measuredMs: bestMultiMs.isFinite ? bestMultiMs : 0,
            rule: multiRule,
            enforceRegression: baseline.enforcesLatencyRegression,
            deferralRetries: multiDeferrals,
            generationCalls: observedMulti?.generationCalls,
            policyRetries: observedMulti?.policyRetries,
            chunkCount: observedMulti?.chunkCount,
            usedLineRepair: observedMulti?.usedLineRepair,
            lineStructurePreserved: observedMulti != nil ? lineStructurePreserved : nil,
            executionFailure: amplificationFailure ?? (bestMultiMs.isFinite ? nil : "No multi-line sample recorded")
        ))

        // 3. Proactive dual-lane prewarmed TTFT, keystroke cancellation latency, and memory gate.
        var bestProactiveTTFTMs = Double.infinity
        var bestKeystrokeCancelMs = Double.infinity
        var peakMemoryOverheadMB: Double?
        var proactiveDeferrals = 0
        var proactiveFailure: String?

        for _ in 0..<max(1, proactiveRounds) {
            let (preemptResult, retries) = await executeDualLanePreemptionWithRetries(
                kind: .proofread,
                speculativeInput: Self.singleShotInput,
                explicitInput: Self.singleShotInput,
                maxRetries: maxDeferralRetries,
                backoffNanoseconds: deferralBackoffNanoseconds
            )
            proactiveDeferrals += retries
            switch preemptResult {
            case .success(let sample):
                if let ttft = sample.explicitSample.timeToFirstTokenMs {
                    bestProactiveTTFTMs = min(bestProactiveTTFTMs, ttft)
                } else {
                    proactiveFailure = "Proactive prewarmed transform did not record TTFT"
                }
                bestKeystrokeCancelMs = min(bestKeystrokeCancelMs, sample.keystrokeCancelMs)
                if let memoryMB = sample.peakMemoryOverheadMB {
                    peakMemoryOverheadMB = max(peakMemoryOverheadMB ?? 0, memoryMB)
                }
            case .failure(let error):
                proactiveFailure = "Dual-lane preemption failed: \(EvalRunner.errorLabel(error))"
            }
        }

        let proactiveTTFTRule = baseline.latencyThreshold(for: StreamingLatencyMetricID.proactivePrewarmedTTFT)
        var proactiveTTFTFailure = proactiveFailure
        if proactiveTTFTFailure == nil,
           let maxMemoryMB = proactiveTTFTRule.maxMemoryOverheadMB,
           let observedMemoryMB = peakMemoryOverheadMB,
           observedMemoryMB > maxMemoryMB {
            proactiveTTFTFailure = String(
                format: "Dual-session memory overhead %.1f MB exceeded ceiling %.1f MB",
                observedMemoryMB,
                maxMemoryMB
            )
        }

        results.append(Self.evaluateMetric(
            id: StreamingLatencyMetricID.proactivePrewarmedTTFT,
            label: "AI proactive prewarmed streaming TTFT",
            measuredMs: bestProactiveTTFTMs.isFinite ? bestProactiveTTFTMs : 0,
            rule: proactiveTTFTRule,
            enforceRegression: baseline.enforcesLatencyRegression,
            deferralRetries: proactiveDeferrals,
            executionFailure: proactiveTTFTFailure
                ?? (bestProactiveTTFTMs.isFinite ? nil : "No proactive prewarmed TTFT sample recorded")
        ))
        results.append(Self.evaluateMetric(
            id: StreamingLatencyMetricID.speculativeKeystrokeCancelMs,
            label: "AI speculative keystroke cancellation latency",
            measuredMs: bestKeystrokeCancelMs.isFinite ? bestKeystrokeCancelMs : 0,
            rule: baseline.latencyThreshold(for: StreamingLatencyMetricID.speculativeKeystrokeCancelMs),
            enforceRegression: baseline.enforcesLatencyRegression,
            deferralRetries: proactiveDeferrals,
            executionFailure: proactiveFailure
                ?? (bestKeystrokeCancelMs.isFinite ? nil : "No keystroke cancellation sample recorded")
        ))

        return results
    }

    public static func evaluateMetric(
        id: String,
        label: String,
        measuredMs: Double,
        rule: LatencyBenchmarkBaseline,
        enforceRegression: Bool = true,
        deferralRetries: Int = 0,
        generationCalls: Int? = nil,
        policyRetries: Int? = nil,
        chunkCount: Int? = nil,
        usedLineRepair: Bool? = nil,
        lineStructurePreserved: Bool? = nil,
        executionFailure: String? = nil
    ) -> StreamingLatencyMetricResult {
        let allowedFromRegression = rule.baselineMs * (1.0 + rule.maxRegressionPercent / 100.0)
        let allowedMs: Double
        if let ceiling = rule.ceilingMs {
            // A provisional (unmeasured) baseline gates on the absolute ceiling only.
            allowedMs = enforceRegression ? min(allowedFromRegression, ceiling) : ceiling
        } else {
            allowedMs = allowedFromRegression
        }
        let regressionPercent = rule.baselineMs > 0
            ? ((measuredMs - rule.baselineMs) / rule.baselineMs) * 100.0
            : 0.0

        var failureReason = executionFailure
        if failureReason == nil {
            if let ceiling = rule.ceilingMs, measuredMs > ceiling {
                failureReason = String(
                    format: "Measured %.1f ms exceeded ceiling %.1f ms",
                    measuredMs,
                    ceiling
                )
            } else if measuredMs > allowedMs {
                failureReason = String(
                    format: "Regressed +%.1f%% vs baseline %.1f ms (measured %.1f ms > allowed %.1f ms, max +%.0f%%)",
                    regressionPercent,
                    rule.baselineMs,
                    measuredMs,
                    allowedMs,
                    rule.maxRegressionPercent
                )
            }
        }

        return StreamingLatencyMetricResult(
            id: id,
            label: label,
            measuredMs: measuredMs,
            baselineMs: rule.baselineMs,
            maxRegressionPercent: rule.maxRegressionPercent,
            allowedMs: allowedMs,
            ceilingMs: rule.ceilingMs,
            regressionPercent: regressionPercent,
            passed: failureReason == nil,
            deferralRetries: deferralRetries,
            generationCalls: generationCalls,
            policyRetries: policyRetries,
            chunkCount: chunkCount,
            usedLineRepair: usedLineRepair,
            lineStructurePreserved: lineStructurePreserved,
            failureReason: failureReason
        )
    }

    private func executeWithRetries(
        kind: AITransformKind,
        input: String,
        prewarm: Bool,
        maxRetries: Int,
        backoffNanoseconds: UInt64
    ) async -> (Result<StreamingTransformSample, AITransformError>, Int) {
        var retries = 0
        var lastResult: Result<StreamingTransformSample, AITransformError> = .failure(.deferredBySystem)
        let limit = max(0, maxRetries)
        for attempt in 0...limit {
            let result = await executor.runStreaming(kind: kind, input: input, prewarm: prewarm)
            if case .failure(.deferredBySystem) = result, attempt < limit {
                retries += 1
                await sleep(backoffNanoseconds)
                continue
            }
            lastResult = result
            break
        }
        return (lastResult, retries)
    }

    private func executeDualLanePreemptionWithRetries(
        kind: AITransformKind,
        speculativeInput: String,
        explicitInput: String,
        maxRetries: Int,
        backoffNanoseconds: UInt64
    ) async -> (Result<DualLanePreemptionSample, AITransformError>, Int) {
        var retries = 0
        var lastResult: Result<DualLanePreemptionSample, AITransformError> = .failure(.deferredBySystem)
        let limit = max(0, maxRetries)
        for attempt in 0...limit {
            let result = await executor.runDualLanePreemption(
                kind: kind,
                speculativeInput: speculativeInput,
                explicitInput: explicitInput
            )
            if case .failure(.deferredBySystem) = result, attempt < limit {
                retries += 1
                await sleep(backoffNanoseconds)
                continue
            }
            lastResult = result
            break
        }
        return (lastResult, retries)
    }
}
