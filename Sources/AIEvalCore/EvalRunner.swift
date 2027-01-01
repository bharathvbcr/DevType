import ExpanderEngine
import Foundation

/// Abstracts AI transform execution so `EvalRunner` is backend-agnostic and unit-testable on macOS 14+.
public protocol AITransformExecutor: Sendable {
    func transform(
        kind: AITransformKind,
        input: String,
        customInstructions: String?
    ) async -> Result<String, AITransformError>
}

public extension AITransformExecutor {
    func transform(kind: AITransformKind, input: String) async -> Result<String, AITransformError> {
        await transform(kind: kind, input: input, customInstructions: nil)
    }
}

/// Executes evaluation transforms through any `AITransformBackend` (including
/// `LocalHTTPTransformBackend` and `AITransformRouter`) on macOS 14+.
public struct BackendAITransformExecutor: AITransformExecutor {
    private let backend: any AITransformBackend

    public init(backend: any AITransformBackend) {
        self.backend = backend
    }

    public func transform(
        kind: AITransformKind,
        input: String,
        customInstructions: String? = nil
    ) async -> Result<String, AITransformError> {
        await backend.transform(kind: kind, input: input, customInstructions: customInstructions)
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

public struct EvalRunnerConfiguration: Equatable, Sendable {
    public let trials: Int
    public let maxDeferralRetries: Int
    public let deferralBackoffNanoseconds: UInt64
    public let judgeEnabled: Bool
    public let kindFilter: AITransformKind?

    public init(
        trials: Int = 3,
        maxDeferralRetries: Int = 3,
        deferralBackoffNanoseconds: UInt64 = 1_500_000_000,
        judgeEnabled: Bool = true,
        kindFilter: AITransformKind? = nil
    ) {
        self.trials = max(1, trials)
        self.maxDeferralRetries = max(0, maxDeferralRetries)
        self.deferralBackoffNanoseconds = deferralBackoffNanoseconds
        self.judgeEnabled = judgeEnabled
        self.kindFilter = kindFilter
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
        judge: JudgeVerdict?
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
        metadata: EvalRunMetadata = EvalRunMetadata.current()
    ) async throws -> EvalScorecard {
        try corpus.validate(requireAllKinds: configuration.kindFilter == nil)
        let selectedCases = corpus.filtered(kind: configuration.kindFilter)
        var outcomes: [TrialOutcome] = []
        outcomes.reserveCapacity(selectedCases.count * configuration.trials)

        for evalCase in selectedCases {
            guard let kind = evalCase.transformKind else { continue }
            for trialIndex in 1...configuration.trials {
                let outcome = await runSingleTrial(
                    evalCase: evalCase,
                    kind: kind,
                    trialIndex: trialIndex,
                    configuration: configuration
                )
                outcomes.append(outcome)
            }
        }

        let summaries = Self.summarize(
            outcomes: outcomes,
            selectedCases: selectedCases,
            baseline: baseline
        )
        let gate = EvalGateEvaluator.evaluate(
            summaries: summaries,
            pipelineSummaries: pipelineSummaries,
            latencyBenchmarks: latencyBenchmarks,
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
            trials: outcomes
        )
    }

    private func runSingleTrial(
        evalCase: EvalCase,
        kind: AITransformKind,
        trialIndex: Int,
        configuration: EvalRunnerConfiguration
    ) async -> TrialOutcome {
        let start = Date()
        var deferralRetries = 0
        var transformResult: Result<String, AITransformError> = .failure(.deferredBySystem)

        for attempt in 0...configuration.maxDeferralRetries {
            let result = await executor.transform(
                kind: kind,
                input: evalCase.input,
                customInstructions: evalCase.customInstructions
            )
            if case .failure(.deferredBySystem) = result, attempt < configuration.maxDeferralRetries {
                deferralRetries += 1
                await sleep(configuration.deferralBackoffNanoseconds)
                continue
            }
            transformResult = result
            break
        }

        switch transformResult {
        case .failure(let error):
            let elapsed = Int(Date().timeIntervalSince(start) * 1_000.0)
            return TrialOutcome(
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
                judge: nil
            )

        case .success(let output):
            // Deterministic structural & content rubrics always execute first.
            let deterministic = DeterministicGrader.grade(evalCase: evalCase, output: output)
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
                    if case .failure(.deferredBySystem) = result, attempt < configuration.maxDeferralRetries {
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
                return TrialOutcome(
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
                    judge: nil
                )
            } else if let judgeVerdict {
                trialPassed = deterministic.passed && judgeVerdict.passed
            } else {
                trialPassed = deterministic.passed
            }

            return TrialOutcome(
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
                judge: judgeVerdict
            )
        }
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
