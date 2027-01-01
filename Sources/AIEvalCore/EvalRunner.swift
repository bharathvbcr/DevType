import ExpanderEngine
import Foundation

/// Captures the transform result together with optional routing metadata and `AIDiagnosticsStore.TransformRun`
/// timing/amplification data so scorecards can report aggregate TTFT, latency, retries, and fallbacks.
public struct AITransformExecutionOutcome: Equatable, Sendable {
    public let result: Result<String, AITransformError>
    public let routeMetadata: AITransformRouteMetadata?
    public let transformRun: AIDiagnosticsStore.TransformRun?

    public init(
        result: Result<String, AITransformError>,
        routeMetadata: AITransformRouteMetadata? = nil,
        transformRun: AIDiagnosticsStore.TransformRun? = nil
    ) {
        self.result = result
        self.routeMetadata = routeMetadata
        self.transformRun = transformRun
    }
}

/// Abstracts AI transform execution so `EvalRunner` is backend-agnostic and unit-testable on macOS 14+.
public protocol AITransformExecutor: Sendable {
    func transform(
        kind: AITransformKind,
        input: String,
        customInstructions: String?
    ) async -> Result<String, AITransformError>

    func transformWithDiagnostics(
        kind: AITransformKind,
        input: String,
        customInstructions: String?
    ) async -> AITransformExecutionOutcome
}

public extension AITransformExecutor {
    func transform(kind: AITransformKind, input: String) async -> Result<String, AITransformError> {
        await transform(kind: kind, input: input, customInstructions: nil)
    }

    func transformWithDiagnostics(
        kind: AITransformKind,
        input: String,
        customInstructions: String?
    ) async -> AITransformExecutionOutcome {
        let result = await transform(kind: kind, input: input, customInstructions: customInstructions)
        return AITransformExecutionOutcome(result: result)
    }
}

private final class EvalLockedBox<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value

    init(_ initialValue: Value) {
        value = initialValue
    }

    func set(_ newValue: Value) {
        lock.lock()
        value = newValue
        lock.unlock()
    }

    func get() -> Value {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

/// Executes evaluation transforms through any `AITransformBackend` (including
/// `LocalHTTPTransformBackend`, `CloudHTTPTransformBackend`, and `AITransformRouter`) on macOS 14+.
public struct BackendAITransformExecutor: AITransformExecutor {
    private let backend: any AITransformBackend
    private let diagnosticsStore: AIDiagnosticsStore
    private let preferStreaming: Bool

    public init(
        backend: any AITransformBackend,
        diagnosticsStore: AIDiagnosticsStore = .shared,
        preferStreaming: Bool = false
    ) {
        self.backend = backend
        self.diagnosticsStore = diagnosticsStore
        self.preferStreaming = preferStreaming
    }

    public func transform(
        kind: AITransformKind,
        input: String,
        customInstructions: String? = nil
    ) async -> Result<String, AITransformError> {
        let outcome = await transformWithDiagnostics(
            kind: kind,
            input: input,
            customInstructions: customInstructions
        )
        return outcome.result
    }

    public func transformWithDiagnostics(
        kind: AITransformKind,
        input: String,
        customInstructions: String? = nil
    ) async -> AITransformExecutionOutcome {
        let startedAt = Date()
        let startedNs = DispatchTime.now().uptimeNanoseconds
        let metadataBox = EvalLockedBox<AITransformRouteMetadata?>(nil)
        let firstPartialNsBox = EvalLockedBox<UInt64?>(nil)

        let onPartial: (@Sendable (String?) -> Void)?
        if preferStreaming {
            onPartial = { partial in
                guard let partial, !partial.isEmpty else { return }
                if firstPartialNsBox.get() == nil {
                    firstPartialNsBox.set(DispatchTime.now().uptimeNanoseconds)
                }
            }
        } else {
            onPartial = nil
        }

        let result: Result<String, AITransformError>
        if let router = backend as? AITransformRouter {
            // The router delivers metadata and completion as separate async blocks. A serial queue keeps
            // their order, so a placeholder warning is always recorded before the result is read.
            let callbackQueue = DispatchQueue(label: "com.devtype.ai-eval.router-callbacks", qos: .userInitiated)
            result = await withCheckedContinuation { continuation in
                _ = router.transformStreaming(
                    kind: kind,
                    input: input,
                    customInstructions: customInstructions,
                    onMetadata: { metadata in
                        metadataBox.set(metadata)
                    },
                    onPartial: onPartial,
                    completionQueue: callbackQueue,
                    completion: { outcome in
                        continuation.resume(returning: outcome)
                    }
                )
            }
        } else if preferStreaming {
            result = await withCheckedContinuation { continuation in
                _ = backend.transformStreaming(
                    kind: kind,
                    input: input,
                    customInstructions: customInstructions,
                    after: nil,
                    onPartial: onPartial,
                    completionQueue: .global(qos: .userInitiated),
                    completion: { outcome in
                        continuation.resume(returning: outcome)
                    }
                )
            }
        } else {
            result = await backend.transform(kind: kind, input: input, customInstructions: customInstructions)
        }

        let finishedNs = DispatchTime.now().uptimeNanoseconds
        let matchedRun = diagnosticsStore.recentTransformRuns().reversed().first { run in
            run.kind == kind.rawValue && run.at >= startedAt
        }
        let resolvedRun: AIDiagnosticsStore.TransformRun?
        if let matchedRun {
            resolvedRun = matchedRun
        } else if preferStreaming {
            let elapsedMs = finishedNs >= startedNs
                ? Int((finishedNs - startedNs) / 1_000_000)
                : 0
            let ttftMs: Int?
            if let firstNs = firstPartialNsBox.get(), firstNs >= startedNs {
                ttftMs = Int((firstNs - startedNs) / 1_000_000)
            } else {
                ttftMs = nil
            }
            let outcomeLabel: String
            let outputChars: Int
            switch result {
            case .success(let output):
                outcomeLabel = "success"
                outputChars = output.count
            case .failure(let error):
                outcomeLabel = EvalRunner.errorLabel(error)
                outputChars = 0
            }
            resolvedRun = AIDiagnosticsStore.TransformRun(
                at: Date(),
                kind: kind.rawValue,
                outcome: outcomeLabel,
                elapsedMilliseconds: elapsedMs,
                timeToFirstTokenMilliseconds: ttftMs,
                generationCalls: 1,
                policyRetries: 0,
                chunkCount: 1,
                usedLineRepair: false,
                wasPrewarmed: false,
                inputCharacters: input.count,
                outputCharacters: outputChars
            )
        } else {
            resolvedRun = nil
        }

        return AITransformExecutionOutcome(
            result: result,
            routeMetadata: metadataBox.get(),
            transformRun: resolvedRun
        )
    }
}

#if canImport(FoundationModels)
@available(macOS 26.0, *)
public struct LiveAITransformExecutor: AITransformExecutor {
    private let transformer: AITextTransformer

    public init(transformer: AITextTransformer = AITextTransformer()) {
        self.transformer = transformer
    }

    public func transform(
        kind: AITransformKind,
        input: String,
        customInstructions: String? = nil
    ) async -> Result<String, AITransformError> {
        await transformer.transform(kind: kind, input: input, customInstructions: customInstructions)
    }
}
#endif

public enum EvalRunnerBudgetError: Error, LocalizedError, Equatable, Sendable {
    case requestBudgetExceeded(executed: Int, maxRequests: Int)
    case tokenBudgetExceeded(estimatedTokens: Int, maxTokensBudget: Int)

    public var errorDescription: String? {
        switch self {
        case .requestBudgetExceeded(let executed, let maxRequests):
            return "Evaluation request budget exceeded: request \(executed) exceeds maxRequests=\(maxRequests)."
        case .tokenBudgetExceeded(let estimatedTokens, let maxTokensBudget):
            return "Evaluation token budget exceeded: estimated \(estimatedTokens) tokens exceeds maxTokensBudget=\(maxTokensBudget)."
        }
    }
}

public struct EvalRunnerConfiguration: Equatable, Sendable {
    public let trials: Int
    public let maxDeferralRetries: Int
    public let deferralBackoffNanoseconds: UInt64
    public let judgeEnabled: Bool
    public let kindFilter: AITransformKind?
    public let maxRequests: Int?
    public let maxTokensBudget: Int?

    public init(
        trials: Int = 3,
        maxDeferralRetries: Int = 3,
        deferralBackoffNanoseconds: UInt64 = 1_500_000_000,
        judgeEnabled: Bool = true,
        kindFilter: AITransformKind? = nil,
        maxRequests: Int? = nil,
        maxTokensBudget: Int? = nil
    ) {
        self.trials = max(1, trials)
        self.maxDeferralRetries = max(0, maxDeferralRetries)
        self.deferralBackoffNanoseconds = deferralBackoffNanoseconds
        self.judgeEnabled = judgeEnabled
        self.kindFilter = kindFilter
        self.maxRequests = maxRequests.map { max(1, $0) }
        self.maxTokensBudget = maxTokensBudget.map { max(1, $0) }
    }
}

public struct LatencyDistribution: Codable, Equatable, Sendable {
    public let sampleCount: Int
    public let p50Ms: Double
    public let p95Ms: Double
    public let meanMs: Double
    public let maxMs: Double

    public init(
        sampleCount: Int,
        p50Ms: Double,
        p95Ms: Double,
        meanMs: Double,
        maxMs: Double
    ) {
        self.sampleCount = sampleCount
        self.p50Ms = p50Ms
        self.p95Ms = p95Ms
        self.meanMs = meanMs
        self.maxMs = maxMs
    }

    public static func compute(from samples: [Double]) -> LatencyDistribution? {
        guard !samples.isEmpty else { return nil }
        let sorted = samples.sorted()
        let count = sorted.count
        let sum = sorted.reduce(0.0, +)
        let mean = sum / Double(count)
        let p50 = percentile(sorted, p: 0.50)
        let p95 = percentile(sorted, p: 0.95)
        let maxVal = sorted.last ?? 0.0
        return LatencyDistribution(
            sampleCount: count,
            p50Ms: p50,
            p95Ms: p95,
            meanMs: mean,
            maxMs: maxVal
        )
    }

    private static func percentile(_ sorted: [Double], p: Double) -> Double {
        guard !sorted.isEmpty else { return 0.0 }
        let index = Int(ceil(Double(sorted.count) * p)) - 1
        let clamped = max(0, min(sorted.count - 1, index))
        return sorted[clamped]
    }
}

public struct PlaceholderIntegritySummary: Codable, Equatable, Sendable {
    public let totalTrials: Int
    public let passedTrials: Int
    public let passRate: Double
    public let warningCount: Int
    public let unexpectedErrorCount: Int
    public let deferralRetryCount: Int

    public init(
        totalTrials: Int,
        passedTrials: Int,
        passRate: Double,
        warningCount: Int,
        unexpectedErrorCount: Int,
        deferralRetryCount: Int
    ) {
        self.totalTrials = totalTrials
        self.passedTrials = passedTrials
        self.passRate = passRate
        self.warningCount = warningCount
        self.unexpectedErrorCount = unexpectedErrorCount
        self.deferralRetryCount = deferralRetryCount
    }
}

public struct CloudDiagnosticsSummary: Codable, Equatable, Sendable {
    public let totalRequests: Int
    public let estimatedTokens: Int
    public let totalDeferralRetries: Int
    public let totalPolicyRetries: Int
    public let totalGenerationCalls: Int
    public let fallbackToOnDeviceCount: Int
    public let placeholderIntegrityWarningCount: Int
    public let ttftMilliseconds: LatencyDistribution?
    public let totalLatencyMilliseconds: LatencyDistribution?
    public let outcomeCounts: [String: Int]

    public init(
        totalRequests: Int,
        estimatedTokens: Int,
        totalDeferralRetries: Int,
        totalPolicyRetries: Int,
        totalGenerationCalls: Int,
        fallbackToOnDeviceCount: Int,
        placeholderIntegrityWarningCount: Int,
        ttftMilliseconds: LatencyDistribution?,
        totalLatencyMilliseconds: LatencyDistribution?,
        outcomeCounts: [String: Int]
    ) {
        self.totalRequests = totalRequests
        self.estimatedTokens = estimatedTokens
        self.totalDeferralRetries = totalDeferralRetries
        self.totalPolicyRetries = totalPolicyRetries
        self.totalGenerationCalls = totalGenerationCalls
        self.fallbackToOnDeviceCount = fallbackToOnDeviceCount
        self.placeholderIntegrityWarningCount = placeholderIntegrityWarningCount
        self.ttftMilliseconds = ttftMilliseconds
        self.totalLatencyMilliseconds = totalLatencyMilliseconds
        self.outcomeCounts = outcomeCounts
    }
}

public struct TrialOutcome: Codable, Equatable, Sendable {
    public let caseID: String
    public let kind: String
    public let trialIndex: Int
    public let passed: Bool
    public let output: String?
    public let errorName: String?
    public let unexpectedError: Bool
    public let deferralRetries: Int
    public let latencyMilliseconds: Int
    public let deterministic: DeterministicGrade?
    public let judge: JudgeVerdict?
    public let placeholderIntegrityWarning: Bool?
    public let didFallbackToOnDevice: Bool?
    public let ttftMilliseconds: Int?

    public init(
        caseID: String,
        kind: String,
        trialIndex: Int,
        passed: Bool,
        output: String?,
        errorName: String?,
        unexpectedError: Bool,
        deferralRetries: Int,
        latencyMilliseconds: Int,
        deterministic: DeterministicGrade?,
        judge: JudgeVerdict?,
        placeholderIntegrityWarning: Bool? = nil,
        didFallbackToOnDevice: Bool? = nil,
        ttftMilliseconds: Int? = nil
    ) {
        self.caseID = caseID
        self.kind = kind
        self.trialIndex = trialIndex
        self.passed = passed
        self.output = output
        self.errorName = errorName
        self.unexpectedError = unexpectedError
        self.deferralRetries = deferralRetries
        self.latencyMilliseconds = latencyMilliseconds
        self.deterministic = deterministic
        self.judge = judge
        self.placeholderIntegrityWarning = placeholderIntegrityWarning
        self.didFallbackToOnDevice = didFallbackToOnDevice
        self.ttftMilliseconds = ttftMilliseconds
    }
}

public struct KindScoreSummary: Codable, Equatable, Sendable {
    public let kind: String
    public let totalTrials: Int
    public let passedTrials: Int
    public let passRate: Double
    public let baselinePassRate: Double
    public let passRateDelta: Double
    public let minPassRate: Double
    public let unexpectedErrorCount: Int
    public let deferralRetryCount: Int
    public let averageJudgeTone: Double?
    public let averageJudgeFaithfulness: Double?
    public let averageJudgeConciseness: Double?
    public let isSubjective: Bool

    public init(
        kind: String,
        totalTrials: Int,
        passedTrials: Int,
        passRate: Double,
        baselinePassRate: Double,
        passRateDelta: Double,
        minPassRate: Double,
        unexpectedErrorCount: Int,
        deferralRetryCount: Int,
        averageJudgeTone: Double?,
        averageJudgeFaithfulness: Double?,
        averageJudgeConciseness: Double?,
        isSubjective: Bool
    ) {
        self.kind = kind
        self.totalTrials = totalTrials
        self.passedTrials = passedTrials
        self.passRate = passRate
        self.baselinePassRate = baselinePassRate
        self.passRateDelta = passRateDelta
        self.minPassRate = minPassRate
        self.unexpectedErrorCount = unexpectedErrorCount
        self.deferralRetryCount = deferralRetryCount
        self.averageJudgeTone = averageJudgeTone
        self.averageJudgeFaithfulness = averageJudgeFaithfulness
        self.averageJudgeConciseness = averageJudgeConciseness
        self.isSubjective = isSubjective
    }
}

/// Executes multi-trial evaluations with automatic `deferredBySystem` retry ceilings and hybrid grading.
public struct EvalRunner {
    private let executor: any AITransformExecutor
    private let judge: (any AISubjectiveJudge)?
    private let sleep: @Sendable (UInt64) async -> Void

    public init(
        executor: any AITransformExecutor,
        judge: (any AISubjectiveJudge)? = nil,
        sleep: @escaping @Sendable (UInt64) async -> Void = { nanoseconds in
            guard nanoseconds > 0 else { return }
            try? await Task.sleep(nanoseconds: nanoseconds)
        }
    ) {
        self.executor = executor
        self.judge = judge
        self.sleep = sleep
    }

    public func run(
        corpus: EvalCorpus,
        baseline: EvalBaseline,
        configuration: EvalRunnerConfiguration,
        pipelineSummaries: [PipelineScoreSummary] = [],
        latencyBenchmarks: [StreamingLatencyMetricResult] = [],
        piiCorpus: EvalCorpus? = nil,
        metadata: EvalRunMetadata = EvalRunMetadata.current()
    ) async throws -> EvalScorecard {
        try corpus.validate(requireAllKinds: configuration.kindFilter == nil)
        if let piiCorpus {
            try piiCorpus.validate(requireAllKinds: false)
        }

        let selectedCases = corpus.filtered(kind: configuration.kindFilter)
        var outcomes: [TrialOutcome] = []
        outcomes.reserveCapacity(selectedCases.count * configuration.trials)
        var capturedRuns: [AIDiagnosticsStore.TransformRun] = []
        var requestCounter = 0
        var estimatedTokenCounter = 0

        for evalCase in selectedCases {
            guard let kind = evalCase.transformKind else { continue }
            for trialIndex in 1...configuration.trials {
                let (outcome, run) = try await runSingleTrial(
                    evalCase: evalCase,
                    kind: kind,
                    trialIndex: trialIndex,
                    configuration: configuration,
                    requestCounter: &requestCounter,
                    estimatedTokenCounter: &estimatedTokenCounter
                )
                outcomes.append(outcome)
                if let run {
                    capturedRuns.append(run)
                }
            }
        }

        var piiOutcomes: [TrialOutcome] = []
        if let piiCorpus {
            let selectedPIICases = piiCorpus.filtered(kind: configuration.kindFilter)
            piiOutcomes.reserveCapacity(selectedPIICases.count * configuration.trials)
            for evalCase in selectedPIICases {
                guard let kind = evalCase.transformKind else { continue }
                for trialIndex in 1...configuration.trials {
                    let (outcome, run) = try await runSingleTrial(
                        evalCase: evalCase,
                        kind: kind,
                        trialIndex: trialIndex,
                        configuration: configuration,
                        requestCounter: &requestCounter,
                        estimatedTokenCounter: &estimatedTokenCounter
                    )
                    piiOutcomes.append(outcome)
                    if let run {
                        capturedRuns.append(run)
                    }
                }
            }
        }

        let allTrials = outcomes + piiOutcomes
        let placeholderSummary = piiOutcomes.isEmpty
            ? nil
            : Self.summarizePlaceholderIntegrity(outcomes: piiOutcomes)
        let shouldEmitCloudDiagnostics = !capturedRuns.isEmpty
            || placeholderSummary != nil
            || allTrials.contains { $0.ttftMilliseconds != nil || $0.didFallbackToOnDevice != nil || $0.placeholderIntegrityWarning != nil }
            || (metadata.backend?.hasPrefix("cloud") == true)
        let cloudDiagnostics = shouldEmitCloudDiagnostics
            ? Self.summarizeCloudDiagnostics(
                trials: allTrials,
                runs: capturedRuns,
                totalRequests: requestCounter,
                estimatedTokens: estimatedTokenCounter
            )
            : nil

        let summaries = Self.summarize(
            outcomes: outcomes,
            selectedCases: selectedCases,
            baseline: baseline
        )
        let gate = EvalGateEvaluator.evaluate(
            summaries: summaries,
            pipelineSummaries: pipelineSummaries,
            latencyBenchmarks: latencyBenchmarks,
            placeholderIntegrity: placeholderSummary,
            baseline: baseline,
            judgeEnabled: configuration.judgeEnabled && judge != nil
        )

        return EvalScorecard(
            schemaVersion: 2,
            corpusVersion: corpus.corpusVersion,
            judgePromptVersion: JudgePrompt.version,
            trialsPerCase: configuration.trials,
            maxDeferralRetries: configuration.maxDeferralRetries,
            judgeEnabled: configuration.judgeEnabled && judge != nil,
            metadata: metadata,
            gate: gate,
            kindSummaries: summaries,
            pipelineSummaries: pipelineSummaries,
            latencyBenchmarks: latencyBenchmarks,
            placeholderIntegrity: placeholderSummary,
            cloudDiagnostics: cloudDiagnostics,
            trials: allTrials
        )
    }

    private func runSingleTrial(
        evalCase: EvalCase,
        kind: AITransformKind,
        trialIndex: Int,
        configuration: EvalRunnerConfiguration,
        requestCounter: inout Int,
        estimatedTokenCounter: inout Int
    ) async throws -> (TrialOutcome, AIDiagnosticsStore.TransformRun?) {
        let start = Date()
        var deferralRetries = 0
        var executionOutcome = AITransformExecutionOutcome(result: .failure(.deferredBySystem))
        let estimatedInputTokens = Self.estimateTokenCount(
            evalCase.input,
            customInstructions: evalCase.customInstructions
        )

        for attempt in 0...configuration.maxDeferralRetries {
            requestCounter += 1
            if let maxRequests = configuration.maxRequests, requestCounter > maxRequests {
                throw EvalRunnerBudgetError.requestBudgetExceeded(
                    executed: requestCounter,
                    maxRequests: maxRequests
                )
            }
            estimatedTokenCounter += estimatedInputTokens
            if let maxTokensBudget = configuration.maxTokensBudget, estimatedTokenCounter > maxTokensBudget {
                throw EvalRunnerBudgetError.tokenBudgetExceeded(
                    estimatedTokens: estimatedTokenCounter,
                    maxTokensBudget: maxTokensBudget
                )
            }

            let outcome = await executor.transformWithDiagnostics(
                kind: kind,
                input: evalCase.input,
                customInstructions: evalCase.customInstructions
            )
            // The backend can retry a transient HTTP failure on its own; each of those calls is billed too.
            let internalRetries = max(0, (outcome.transformRun?.generationCalls ?? 1) - 1)
            requestCounter += internalRetries
            estimatedTokenCounter += internalRetries * estimatedInputTokens
            if let maxRequests = configuration.maxRequests, requestCounter > maxRequests {
                throw EvalRunnerBudgetError.requestBudgetExceeded(
                    executed: requestCounter,
                    maxRequests: maxRequests
                )
            }
            if case .success(let output) = outcome.result {
                estimatedTokenCounter += Self.estimateTokenCount(output, customInstructions: nil)
                if let maxTokensBudget = configuration.maxTokensBudget, estimatedTokenCounter > maxTokensBudget {
                    throw EvalRunnerBudgetError.tokenBudgetExceeded(
                        estimatedTokens: estimatedTokenCounter,
                        maxTokensBudget: maxTokensBudget
                    )
                }
            }
            if case .failure(let error) = outcome.result,
               Self.isSoftRetryableError(error),
               attempt < configuration.maxDeferralRetries {
                deferralRetries += 1
                await sleep(configuration.deferralBackoffNanoseconds)
                continue
            }
            executionOutcome = outcome
            break
        }

        let routeMetadata = executionOutcome.routeMetadata
        let transformRun = executionOutcome.transformRun

        switch executionOutcome.result {
        case .failure(let error):
            let elapsed = Int(Date().timeIntervalSince(start) * 1_000.0)
            let trial = TrialOutcome(
                caseID: evalCase.id,
                kind: evalCase.kind,
                trialIndex: trialIndex,
                passed: false,
                output: nil,
                errorName: Self.errorLabel(error),
                unexpectedError: true,
                deferralRetries: deferralRetries,
                latencyMilliseconds: max(0, elapsed),
                deterministic: nil,
                judge: nil,
                placeholderIntegrityWarning: routeMetadata?.placeholderIntegrityWarning,
                didFallbackToOnDevice: routeMetadata?.didFallbackToOnDevice,
                ttftMilliseconds: transformRun?.timeToFirstTokenMilliseconds
            )
            return (trial, transformRun)

        case .success(let output):
            // Deterministic structural & content rubrics always execute first.
            let deterministic = DeterministicGrader.grade(
                evalCase: evalCase,
                output: output,
                routeMetadata: routeMetadata
            )
            var judgeVerdict: JudgeVerdict?
            var judgeError: AITransformError?

            if deterministic.passed,
               configuration.judgeEnabled,
               let activeJudge = judge,
               let criteria = evalCase.judgeCriteria,
               JudgeGrader.shouldJudge(kind: kind, criteria: criteria) {
                var judgeResult: Result<JudgeVerdict, AITransformError> = .failure(.deferredBySystem)
                for attempt in 0...configuration.maxDeferralRetries {
                    let result = await activeJudge.grade(
                        kind: kind,
                        input: evalCase.input,
                        output: output,
                        criteria: criteria,
                        customInstructions: evalCase.customInstructions
                    )
                    if case .failure(let error) = result,
                       Self.isSoftRetryableError(error),
                       attempt < configuration.maxDeferralRetries {
                        deferralRetries += 1
                        await sleep(configuration.deferralBackoffNanoseconds)
                        continue
                    }
                    judgeResult = result
                    break
                }
                switch judgeResult {
                case .success(let verdict):
                    judgeVerdict = verdict
                case .failure(let error):
                    judgeError = error
                }
            }

            let elapsed = Int(Date().timeIntervalSince(start) * 1_000.0)
            let trialPassed: Bool
            if let judgeError {
                let trial = TrialOutcome(
                    caseID: evalCase.id,
                    kind: evalCase.kind,
                    trialIndex: trialIndex,
                    passed: false,
                    output: output,
                    errorName: "judge:\(Self.errorLabel(judgeError))",
                    unexpectedError: true,
                    deferralRetries: deferralRetries,
                    latencyMilliseconds: max(0, elapsed),
                    deterministic: deterministic,
                    judge: nil,
                    placeholderIntegrityWarning: routeMetadata?.placeholderIntegrityWarning,
                    didFallbackToOnDevice: routeMetadata?.didFallbackToOnDevice,
                    ttftMilliseconds: transformRun?.timeToFirstTokenMilliseconds
                )
                return (trial, transformRun)
            } else if let judgeVerdict {
                trialPassed = deterministic.passed && judgeVerdict.passed
            } else {
                trialPassed = deterministic.passed
            }

            let trial = TrialOutcome(
                caseID: evalCase.id,
                kind: evalCase.kind,
                trialIndex: trialIndex,
                passed: trialPassed,
                output: output,
                errorName: nil,
                unexpectedError: false,
                deferralRetries: deferralRetries,
                latencyMilliseconds: max(0, elapsed),
                deterministic: deterministic,
                judge: judgeVerdict,
                placeholderIntegrityWarning: routeMetadata?.placeholderIntegrityWarning,
                didFallbackToOnDevice: routeMetadata?.didFallbackToOnDevice,
                ttftMilliseconds: transformRun?.timeToFirstTokenMilliseconds
            )
            return (trial, transformRun)
        }
    }

    private static func isSoftRetryableError(_ error: AITransformError) -> Bool {
        switch error {
        case .deferredBySystem, .rateLimited, .cloudProviderUnreachable, .cloudRequestTimedOut:
            return true
        default:
            return false
        }
    }

    private static func estimateTokenCount(_ text: String, customInstructions: String?) -> Int {
        let totalChars = text.count + (customInstructions?.count ?? 0)
        // Conservative ~4 characters per token estimate plus fixed prompt framing overhead.
        return max(1, (totalChars + 3) / 4 + 32)
    }

    private static func summarizePlaceholderIntegrity(
        outcomes: [TrialOutcome]
    ) -> PlaceholderIntegritySummary {
        let total = outcomes.count
        let passed = outcomes.filter(\.passed).count
        let passRate = total > 0 ? Double(passed) / Double(total) : 0.0
        let warnings = outcomes.filter { $0.placeholderIntegrityWarning == true }.count
        let unexpectedErrors = outcomes.filter(\.unexpectedError).count
        let deferrals = outcomes.reduce(0) { $0 + $1.deferralRetries }
        return PlaceholderIntegritySummary(
            totalTrials: total,
            passedTrials: passed,
            passRate: passRate,
            warningCount: warnings,
            unexpectedErrorCount: unexpectedErrors,
            deferralRetryCount: deferrals
        )
    }

    public static func summarizeCloudDiagnostics(
        trials: [TrialOutcome],
        runs: [AIDiagnosticsStore.TransformRun],
        totalRequests: Int,
        estimatedTokens: Int
    ) -> CloudDiagnosticsSummary {
        let totalDeferralRetries = trials.reduce(0) { $0 + $1.deferralRetries }
        let totalPolicyRetries = runs.reduce(0) { $0 + $1.policyRetries }
        let totalGenerationCalls = runs.isEmpty
            ? totalRequests
            : runs.reduce(0) { $0 + max(1, $1.generationCalls) }
        let fallbackCount = trials.filter { $0.didFallbackToOnDevice == true }.count
        let warningCount = trials.filter { $0.placeholderIntegrityWarning == true }.count

        let ttftSamples: [Double]
        if !runs.isEmpty {
            ttftSamples = runs.compactMap { $0.timeToFirstTokenMilliseconds.map(Double.init) }
        } else {
            ttftSamples = trials.compactMap { $0.ttftMilliseconds.map(Double.init) }
        }

        let totalLatencySamples: [Double]
        if !runs.isEmpty {
            totalLatencySamples = runs.map { Double($0.elapsedMilliseconds) }
        } else {
            totalLatencySamples = trials.map { Double($0.latencyMilliseconds) }
        }

        var outcomeCounts: [String: Int] = [:]
        if !runs.isEmpty {
            for run in runs {
                outcomeCounts[run.outcome, default: 0] += 1
            }
        } else {
            for trial in trials {
                let key = trial.errorName ?? "success"
                outcomeCounts[key, default: 0] += 1
            }
        }

        return CloudDiagnosticsSummary(
            totalRequests: totalRequests,
            estimatedTokens: estimatedTokens,
            totalDeferralRetries: totalDeferralRetries,
            totalPolicyRetries: totalPolicyRetries,
            totalGenerationCalls: totalGenerationCalls,
            fallbackToOnDeviceCount: fallbackCount,
            placeholderIntegrityWarningCount: warningCount,
            ttftMilliseconds: LatencyDistribution.compute(from: ttftSamples),
            totalLatencyMilliseconds: LatencyDistribution.compute(from: totalLatencySamples),
            outcomeCounts: outcomeCounts
        )
    }

    private static func summarize(
        outcomes: [TrialOutcome],
        selectedCases: [EvalCase],
        baseline: EvalBaseline
    ) -> [KindScoreSummary] {
        var orderedKinds: [AITransformKind] = []
        var seen = Set<AITransformKind>()
        for evalCase in selectedCases {
            guard let kind = evalCase.transformKind, seen.insert(kind).inserted else { continue }
            orderedKinds.append(kind)
        }

        return orderedKinds.map { kind in
            let kindOutcomes = outcomes.filter { $0.kind == kind.rawValue }
            let total = kindOutcomes.count
            let passed = kindOutcomes.filter(\.passed).count
            let passRate = total > 0 ? Double(passed) / Double(total) : 0.0
            let rule = baseline.threshold(for: kind)
            let unexpectedErrors = kindOutcomes.filter(\.unexpectedError).count
            let deferrals = kindOutcomes.reduce(0) { $0 + $1.deferralRetries }
            let judgeVerdicts = kindOutcomes.compactMap(\.judge)

            let avgTone: Double?
            let avgFaithfulness: Double?
            let avgConciseness: Double?
            if judgeVerdicts.isEmpty {
                avgTone = nil
                avgFaithfulness = nil
                avgConciseness = nil
            } else {
                let count = Double(judgeVerdicts.count)
                avgTone = Double(judgeVerdicts.reduce(0) { $0 + $1.tone }) / count
                avgFaithfulness = Double(judgeVerdicts.reduce(0) { $0 + $1.faithfulness }) / count
                avgConciseness = Double(judgeVerdicts.reduce(0) { $0 + $1.conciseness }) / count
            }

            return KindScoreSummary(
                kind: kind.rawValue,
                totalTrials: total,
                passedTrials: passed,
                passRate: passRate,
                baselinePassRate: rule.baselinePassRate,
                passRateDelta: passRate - rule.baselinePassRate,
                minPassRate: rule.minPassRate,
                unexpectedErrorCount: unexpectedErrors,
                deferralRetryCount: deferrals,
                averageJudgeTone: avgTone,
                averageJudgeFaithfulness: avgFaithfulness,
                averageJudgeConciseness: avgConciseness,
                isSubjective: EvalCorpus.subjectiveKinds.contains(kind)
                    || selectedCases.contains { $0.transformKind == kind && $0.judgeCriteria != nil }
            )
        }
    }

    public static func errorLabel(_ error: AITransformError) -> String {
        switch error {
        case .unavailable(let reason): return "unavailable(\(reason))"
        case .busy: return "busy"
        case .emptyInput: return "emptyInput"
        case .missingInstructions: return "missingInstructions"
        case .inputTooLarge(let est, let ctx): return "inputTooLarge(\(est)/\(ctx))"
        case .guardrailViolation: return "guardrailViolation"
        case .exceededContextWindowSize: return "exceededContextWindowSize"
        case .rateLimited: return "rateLimited"
        case .unsupportedLanguageOrLocale: return "unsupportedLanguageOrLocale"
        case .assetsUnavailable: return "assetsUnavailable"
        case .decodingFailure: return "decodingFailure"
        case .responseTruncated: return "responseTruncated"
        case .refusal: return "refusal"
        case .concurrentRequests: return "concurrentRequests"
        case .unsupportedGuide: return "unsupportedGuide"
        case .languageDrift: return "languageDrift"
        case .unexpectedRewrite: return "unexpectedRewrite"
        case .promptEcho: return "promptEcho"
        case .discarded: return "discarded"
        case .deferredBySystem: return "deferredBySystem"
        case .localServerUnreachable: return "localServerUnreachable"
        case .localEndpointInvalid: return "localEndpointInvalid"
        case .localResponseTooLarge: return "localResponseTooLarge"
        case .cloudConsentRequired: return "cloudConsentRequired"
        case .cloudAPIKeyMissing: return "cloudAPIKeyMissing"
        case .cloudKeychainUnavailable: return "cloudKeychainUnavailable"
        case .cloudAuthenticationFailed: return "cloudAuthenticationFailed"
        case .cloudQuotaExhausted: return "cloudQuotaExhausted"
        case .cloudRequestTimedOut: return "cloudRequestTimedOut"
        case .cloudProviderUnreachable: return "cloudProviderUnreachable"
        case .cloudResponseTooLarge: return "cloudResponseTooLarge"
        case .egressBlocked(let reason): return "egressBlocked(\(reason.rawValue))"
        case .unknown(let message): return "unknown(\(message))"
        }
    }
}
