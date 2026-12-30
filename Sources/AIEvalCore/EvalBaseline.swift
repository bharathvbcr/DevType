import ExpanderEngine
import Foundation

/// Per-kind quality gate thresholds and committed baseline reference scores.
///
/// `provisional` marks thresholds no recorded run backs yet. A threshold miss on a
/// provisional kind is reported as a gate advisory and never fails the gate; unexpected
/// `AITransformError` failures still block.
public struct KindBaseline: Codable, Equatable, Sendable {
    public let minPassRate: Double
    public let baselinePassRate: Double
    public let maxRegression: Double?
    public let minJudgeTone: Double?
    public let minJudgeFaithfulness: Double?
    public let minJudgeConciseness: Double?
    public let provisional: Bool?

    public init(
        minPassRate: Double,
        baselinePassRate: Double,
        maxRegression: Double? = nil,
        minJudgeTone: Double? = nil,
        minJudgeFaithfulness: Double? = nil,
        minJudgeConciseness: Double? = nil,
        provisional: Bool? = nil
    ) {
        self.minPassRate = minPassRate
        self.baselinePassRate = baselinePassRate
        self.maxRegression = maxRegression
        self.minJudgeTone = minJudgeTone
        self.minJudgeFaithfulness = minJudgeFaithfulness
        self.minJudgeConciseness = minJudgeConciseness
        self.provisional = provisional
    }

    /// True when threshold misses on this kind are advisory rather than blocking.
    public var isProvisional: Bool {
        provisional ?? false
    }
}

/// Required measurement provenance stamped onto `Eval/baseline.json`.
///
/// `provisional` marks numbers that were not measured on the self-hosted runner. While it is
/// set, latency gates enforce only each metric's absolute `ceilingMs`; the regression bound
/// derived from `baselineMs` applies once a measured run replaces the provisional baseline.
public struct BaselineProvenance: Codable, Equatable, Sendable {
    public let gitSHA: String
    public let measuredAtISO8601: String
    public let osVersion: String
    public let hardwareModel: String
    public let trialsPerCase: Int
    public let provisional: Bool

    public init(
        gitSHA: String,
        measuredAtISO8601: String,
        osVersion: String,
        hardwareModel: String,
        trialsPerCase: Int,
        provisional: Bool = false
    ) {
        self.gitSHA = gitSHA
        self.measuredAtISO8601 = measuredAtISO8601
        self.osVersion = osVersion
        self.hardwareModel = hardwareModel
        self.trialsPerCase = trialsPerCase
        self.provisional = provisional
    }

    private enum CodingKeys: String, CodingKey {
        case gitSHA, measuredAtISO8601, osVersion, hardwareModel, trialsPerCase, provisional
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        gitSHA = try container.decode(String.self, forKey: .gitSHA)
        measuredAtISO8601 = try container.decode(String.self, forKey: .measuredAtISO8601)
        osVersion = try container.decode(String.self, forKey: .osVersion)
        hardwareModel = try container.decode(String.self, forKey: .hardwareModel)
        trialsPerCase = try container.decode(Int.self, forKey: .trialsPerCase)
        provisional = try container.decodeIfPresent(Bool.self, forKey: .provisional) ?? false
    }
}

/// Quality and latency thresholds for non-transform AI pipelines
/// (`paletteRouting`, `voiceCorrection`, `snippetTagging`).
public struct PipelineBaseline: Codable, Equatable, Sendable {
    public let minPassRate: Double
    public let baselinePassRate: Double
    public let maxRegression: Double?
    public let maxDegradationRate: Double?
    public let baselineP50LatencyMs: Double?
    public let baselineP95LatencyMs: Double?
    public let maxLatencyRegressionPercent: Double?

    public init(
        minPassRate: Double,
        baselinePassRate: Double,
        maxRegression: Double? = nil,
        maxDegradationRate: Double? = nil,
        baselineP50LatencyMs: Double? = nil,
        baselineP95LatencyMs: Double? = nil,
        maxLatencyRegressionPercent: Double? = nil
    ) {
        self.minPassRate = minPassRate
        self.baselinePassRate = baselinePassRate
        self.maxRegression = maxRegression
        self.maxDegradationRate = maxDegradationRate
        self.baselineP50LatencyMs = baselineP50LatencyMs
        self.baselineP95LatencyMs = baselineP95LatencyMs
        self.maxLatencyRegressionPercent = maxLatencyRegressionPercent
    }
}

/// Baseline target and regression percentage for streaming latency & multi-line amplification benchmarks.
public struct LatencyBenchmarkBaseline: Codable, Equatable, Sendable {
    public let baselineMs: Double
    public let maxRegressionPercent: Double
    public let ceilingMs: Double?
    public let maxGenerationCalls: Int?

    public init(
        baselineMs: Double,
        maxRegressionPercent: Double,
        ceilingMs: Double? = nil,
        maxGenerationCalls: Int? = nil
    ) {
        self.baselineMs = baselineMs
        self.maxRegressionPercent = maxRegressionPercent
        self.ceilingMs = ceilingMs
        self.maxGenerationCalls = maxGenerationCalls
    }
}

/// Quality threshold for `[[DT_*]]` PII placeholder preservation on cloud providers.
public struct PlaceholderIntegrityBaseline: Codable, Equatable, Sendable {
    public let minPassRate: Double
    public let baselinePassRate: Double
    public let maxRegression: Double?

    public init(
        minPassRate: Double = 1.0,
        baselinePassRate: Double = 1.0,
        maxRegression: Double? = 0.0
    ) {
        self.minPassRate = minPassRate
        self.baselinePassRate = baselinePassRate
        self.maxRegression = maxRegression
    }
}

/// Committed baseline file (`Eval/baseline.json`) used to enforce regression gates across
/// all 23 transforms, 3 non-transform pipelines, and streaming latency benchmarks.
public struct EvalBaseline: Codable, Equatable, Sendable {
    public let schemaVersion: Int
    public let corpusVersion: String
    public let judgePromptVersion: String
    public let defaultTrials: Int
    public let maxDeferralRetries: Int
    public let defaultMaxRegression: Double
    public let provenance: BaselineProvenance?
    public let kinds: [String: KindBaseline]
    public let pipelines: [String: PipelineBaseline]?
    public let latencyBenchmarks: [String: LatencyBenchmarkBaseline]?
    public let placeholderIntegrity: PlaceholderIntegrityBaseline?

    public init(
        schemaVersion: Int = 2,
        corpusVersion: String = "2.0.0",
        judgePromptVersion: String = JudgePrompt.version,
        defaultTrials: Int = 3,
        maxDeferralRetries: Int = 3,
        defaultMaxRegression: Double = 0.1,
        provenance: BaselineProvenance? = nil,
        kinds: [String: KindBaseline],
        pipelines: [String: PipelineBaseline]? = nil,
        latencyBenchmarks: [String: LatencyBenchmarkBaseline]? = nil,
        placeholderIntegrity: PlaceholderIntegrityBaseline? = nil
    ) {
        self.schemaVersion = schemaVersion
        self.corpusVersion = corpusVersion
        self.judgePromptVersion = judgePromptVersion
        self.defaultTrials = defaultTrials
        self.maxDeferralRetries = maxDeferralRetries
        self.defaultMaxRegression = defaultMaxRegression
        self.provenance = provenance
        self.kinds = kinds
        self.pipelines = pipelines
        self.latencyBenchmarks = latencyBenchmarks
        self.placeholderIntegrity = placeholderIntegrity
    }

    public static func load(from url: URL) throws -> EvalBaseline {
        let data = try Data(contentsOf: url)
        return try JSONDecoder().decode(EvalBaseline.self, from: data)
    }

    public static var defaultPipelineBaselines: [String: PipelineBaseline] {
        [
            "paletteRouting": PipelineBaseline(
                minPassRate: 0.75,
                baselinePassRate: 0.83,
                maxRegression: 0.10,
                maxDegradationRate: 0.25,
                baselineP50LatencyMs: 650.0,
                baselineP95LatencyMs: 1_800.0,
                maxLatencyRegressionPercent: 35.0
            ),
            "voiceCorrection": PipelineBaseline(
                minPassRate: 0.80,
                baselinePassRate: 0.88,
                maxRegression: 0.10,
                maxDegradationRate: 0.20,
                baselineP50LatencyMs: 750.0,
                baselineP95LatencyMs: 2_400.0,
                maxLatencyRegressionPercent: 35.0
            ),
            "snippetTagging": PipelineBaseline(
                minPassRate: 0.75,
                baselinePassRate: 0.89,
                maxRegression: 0.12,
                maxDegradationRate: 0.20,
                baselineP50LatencyMs: 420.0,
                baselineP95LatencyMs: 1_200.0,
                maxLatencyRegressionPercent: 35.0
            )
        ]
    }

    public static var defaultLatencyBaselines: [String: LatencyBenchmarkBaseline] {
        [
            StreamingLatencyMetricID.singleShotColdTTFT: LatencyBenchmarkBaseline(
                baselineMs: 650.0,
                maxRegressionPercent: 35.0,
                ceilingMs: 2_500.0
            ),
            StreamingLatencyMetricID.singleShotColdTotal: LatencyBenchmarkBaseline(
                baselineMs: 1_450.0,
                maxRegressionPercent: 35.0,
                ceilingMs: 5_000.0
            ),
            StreamingLatencyMetricID.singleShotPrewarmedTTFT: LatencyBenchmarkBaseline(
                baselineMs: 280.0,
                maxRegressionPercent: 35.0,
                ceilingMs: 1_200.0
            ),
            StreamingLatencyMetricID.singleShotPrewarmedTotal: LatencyBenchmarkBaseline(
                baselineMs: 950.0,
                maxRegressionPercent: 35.0,
                ceilingMs: 3_500.0
            ),
            StreamingLatencyMetricID.multiLineProofreadTotal: LatencyBenchmarkBaseline(
                baselineMs: 2_600.0,
                maxRegressionPercent: 35.0,
                ceilingMs: 8_000.0,
                maxGenerationCalls: 6
            ),
            StreamingLatencyMetricID.proactivePrewarmedTTFT: LatencyBenchmarkBaseline(
                baselineMs: 250.0,
                maxRegressionPercent: 35.0,
                ceilingMs: 1_200.0
            ),
            StreamingLatencyMetricID.speculativeKeystrokeCancelMs: LatencyBenchmarkBaseline(
                baselineMs: 25.0,
                maxRegressionPercent: 50.0,
                ceilingMs: 150.0
            )
        ]
    }

    /// Fallback baseline when no file path is passed (enforces 100% on strict objective kinds).
    public static var strictDefault: EvalBaseline {
        var map: [String: KindBaseline] = [:]
        for kind in EvalCorpus.allModelBackedKinds {
            if EvalCorpus.strictObjectiveKinds.contains(kind) {
                map[kind.rawValue] = KindBaseline(
                    minPassRate: 1.0,
                    baselinePassRate: 1.0,
                    maxRegression: 0.0
                )
            } else if EvalCorpus.subjectiveKinds.contains(kind) {
                map[kind.rawValue] = KindBaseline(
                    minPassRate: 0.8,
                    baselinePassRate: 0.9,
                    maxRegression: 0.1,
                    minJudgeTone: 3.5,
                    minJudgeFaithfulness: 4.0,
                    minJudgeConciseness: 3.5
                )
            } else {
                map[kind.rawValue] = KindBaseline(
                    minPassRate: 0.8,
                    baselinePassRate: 0.9,
                    maxRegression: 0.1
                )
            }
        }
        // Provisional: no recorded run has measured the custom-instruction cases yet, so
        // these thresholds are advisory until a measured baseline replaces them.
        map[AITransformKind.custom.rawValue] = KindBaseline(
            minPassRate: 0.8,
            baselinePassRate: 0.9,
            maxRegression: 0.1,
            minJudgeTone: 3.5,
            minJudgeFaithfulness: 4.0,
            minJudgeConciseness: 3.5,
            provisional: true
        )
        return EvalBaseline(
            schemaVersion: 2,
            corpusVersion: "2.0.0",
            provenance: BaselineProvenance(
                gitSHA: "0000000000000000000000000000000000000000",
                measuredAtISO8601: "2026-12-15T00:00:00Z",
                osVersion: "macOS 26.0",
                hardwareModel: "Apple Silicon",
                trialsPerCase: 3
            ),
            kinds: map,
            pipelines: defaultPipelineBaselines,
            latencyBenchmarks: defaultLatencyBaselines
        )
    }

    public func threshold(for kind: AITransformKind) -> KindBaseline {
        if let configured = kinds[kind.rawValue] {
            return configured
        }
        if EvalCorpus.strictObjectiveKinds.contains(kind) {
            return KindBaseline(minPassRate: 1.0, baselinePassRate: 1.0, maxRegression: 0.0)
        }
        return KindBaseline(minPassRate: 0.8, baselinePassRate: 0.9, maxRegression: defaultMaxRegression)
    }

    public func pipelineThreshold(
        for feature: String,
        fallbackMinPassRate: Double = 0.75
    ) -> PipelineBaseline {
        if let configured = pipelines?[feature] {
            return configured
        }
        if let builtIn = Self.defaultPipelineBaselines[feature] {
            return builtIn
        }
        return PipelineBaseline(
            minPassRate: fallbackMinPassRate,
            baselinePassRate: fallbackMinPassRate,
            maxRegression: defaultMaxRegression
        )
    }

    public var placeholderIntegrityThreshold: PlaceholderIntegrityBaseline {
        placeholderIntegrity ?? PlaceholderIntegrityBaseline(
            minPassRate: 1.0,
            baselinePassRate: 1.0,
            maxRegression: 0.0
        )
    }

    /// False while `provenance.provisional` is set: unmeasured baselines gate latency on
    /// `ceilingMs` only, never on a regression bound computed from an unmeasured `baselineMs`.
    public var enforcesLatencyRegression: Bool {
        !(provenance?.provisional ?? false)
    }

    public func latencyThreshold(for metricID: String) -> LatencyBenchmarkBaseline {
        if let configured = latencyBenchmarks?[metricID] {
            return configured
        }
        if let builtIn = Self.defaultLatencyBaselines[metricID] {
            return builtIn
        }
        return LatencyBenchmarkBaseline(baselineMs: 1_500.0, maxRegressionPercent: 35.0, ceilingMs: 5_000.0)
    }

    /// Validates that every built-in model-backed kind has a baseline entry, strict kinds require 100%,
    /// and schema v2 baselines include valid provenance, all 3 non-transform pipelines, and all 5 latency metrics.
    public func validate() throws {
        guard schemaVersion == 1 || schemaVersion == 2 else {
            throw EvalBaselineError.unsupportedSchemaVersion(schemaVersion)
        }
        let missing = EvalCorpus.allModelBackedKinds
            .map(\.rawValue)
            .filter { kinds[$0] == nil }
            .sorted()
        if !missing.isEmpty {
            throw EvalBaselineError.missingKinds(missing)
        }
        for kind in EvalCorpus.strictObjectiveKinds {
            if let entry = kinds[kind.rawValue], entry.minPassRate < 1.0 {
                throw EvalBaselineError.strictObjectiveThresholdTooLow(
                    kind: kind.rawValue,
                    minPassRate: entry.minPassRate
                )
            }
        }

        if schemaVersion >= 2 {
            guard let provenance else {
                throw EvalBaselineError.missingProvenance
            }
            try Self.validateProvenance(provenance)

            let configuredPipelines = pipelines ?? [:]
            let missingPipelines = NonTransformEvalRunner.allPipelineFeatures
                .filter { configuredPipelines[$0] == nil }
                .sorted()
            if !missingPipelines.isEmpty {
                throw EvalBaselineError.missingPipelines(missingPipelines)
            }

            let configuredLatency = latencyBenchmarks ?? [:]
            let missingLatency = StreamingLatencyMetricID.all
                .filter { configuredLatency[$0] == nil }
                .sorted()
            if !missingLatency.isEmpty {
                throw EvalBaselineError.missingLatencyBenchmarks(missingLatency)
            }
            for (metricID, rule) in configuredLatency {
                guard rule.baselineMs > 0, rule.maxRegressionPercent >= 0 else {
                    throw EvalBaselineError.invalidLatencyBaseline(metricID)
                }
            }
        }
    }

    private static func validateProvenance(_ provenance: BaselineProvenance) throws {
        if provenance.gitSHA.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw EvalBaselineError.invalidProvenance("gitSHA must not be empty")
        }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        if formatter.date(from: provenance.measuredAtISO8601) == nil {
            throw EvalBaselineError.invalidProvenance("measuredAtISO8601 must be a valid ISO-8601 timestamp")
        }
        if provenance.osVersion.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw EvalBaselineError.invalidProvenance("osVersion must not be empty")
        }
        if provenance.hardwareModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw EvalBaselineError.invalidProvenance("hardwareModel must not be empty")
        }
        if provenance.trialsPerCase < 1 {
            throw EvalBaselineError.invalidProvenance("trialsPerCase must be >= 1")
        }
    }
}

public enum EvalBaselineError: Error, LocalizedError, Equatable, Sendable {
    case unsupportedSchemaVersion(Int)
    case missingKinds([String])
    case strictObjectiveThresholdTooLow(kind: String, minPassRate: Double)
    case missingProvenance
    case invalidProvenance(String)
    case missingPipelines([String])
    case missingLatencyBenchmarks([String])
    case invalidLatencyBaseline(String)

    public var errorDescription: String? {
        switch self {
        case .unsupportedSchemaVersion(let version):
            return "Unsupported baseline schemaVersion: \(version)."
        case .missingKinds(let missing):
            return "Baseline is missing model-backed kinds: \(missing.joined(separator: ", "))."
        case .strictObjectiveThresholdTooLow(let kind, let rate):
            return "Strict objective kind '\(kind)' must require minPassRate 1.0, found \(rate)."
        case .missingProvenance:
            return "Baseline schemaVersion 2 requires provenance metadata."
        case .invalidProvenance(let reason):
            return "Invalid baseline provenance: \(reason)."
        case .missingPipelines(let missing):
            return "Baseline is missing non-transform pipelines: \(missing.joined(separator: ", "))."
        case .missingLatencyBenchmarks(let missing):
            return "Baseline is missing latency benchmarks: \(missing.joined(separator: ", "))."
        case .invalidLatencyBaseline(let metricID):
            return "Invalid latency baseline thresholds for '\(metricID)'."
        }
    }
}

public struct GateFailure: Codable, Equatable, Sendable {
    public let kind: String
    public let reason: String

    public init(kind: String, reason: String) {
        self.kind = kind
        self.reason = reason
    }
}

public struct GateVerdict: Codable, Equatable, Sendable {
    public let passed: Bool
    public let failures: [GateFailure]
    /// Threshold misses on provisional (unmeasured) kinds: reported, never blocking.
    public let advisories: [GateFailure]

    public init(failures: [GateFailure], advisories: [GateFailure] = []) {
        self.failures = failures
        self.advisories = advisories
        self.passed = failures.isEmpty
    }

    private enum CodingKeys: String, CodingKey {
        case passed, failures, advisories
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        failures = try container.decode([GateFailure].self, forKey: .failures)
        advisories = try container.decodeIfPresent([GateFailure].self, forKey: .advisories) ?? []
        passed = try container.decode(Bool.self, forKey: .passed)
    }
}

/// Evaluates per-kind summaries, non-transform pipeline summaries, and streaming latency
/// benchmarks against absolute thresholds, baseline regression limits, judge subscore floors,
/// and unexpected `AITransformError` counts.
public enum EvalGateEvaluator {
    private static let epsilon = 1e-9

    public static func evaluate(
        summaries: [KindScoreSummary],
        pipelineSummaries: [PipelineScoreSummary] = [],
        latencyBenchmarks: [StreamingLatencyMetricResult] = [],
        placeholderIntegrity: PlaceholderIntegritySummary? = nil,
        baseline: EvalBaseline,
        judgeEnabled: Bool
    ) -> GateVerdict {
        var failures: [GateFailure] = []
        var advisories: [GateFailure] = []

        for summary in summaries {
            guard let kind = AITransformKind.named(summary.kind) else {
                failures.append(GateFailure(
                    kind: summary.kind,
                    reason: "Unknown AITransformKind '\(summary.kind)'"
                ))
                continue
            }

            let rule = baseline.threshold(for: kind)

            if summary.unexpectedErrorCount > 0 {
                failures.append(GateFailure(
                    kind: summary.kind,
                    reason: "Encountered \(summary.unexpectedErrorCount) unexpected AITransformError failure(s)"
                ))
            }

            var thresholdMisses: [GateFailure] = []

            if summary.passRate + epsilon < rule.minPassRate {
                thresholdMisses.append(GateFailure(
                    kind: summary.kind,
                    reason: String(
                        format: "Pass rate %.1f%% dropped below minimum threshold %.1f%%",
                        summary.passRate * 100.0,
                        rule.minPassRate * 100.0
                    )
                ))
            }

            let allowedDrop = rule.maxRegression ?? baseline.defaultMaxRegression
            let regressionFloor = max(0.0, rule.baselinePassRate - allowedDrop)
            if summary.passRate + epsilon < regressionFloor {
                thresholdMisses.append(GateFailure(
                    kind: summary.kind,
                    reason: String(
                        format: "Pass rate %.1f%% regressed beyond allowed drop from baseline %.1f%% (floor %.1f%%)",
                        summary.passRate * 100.0,
                        rule.baselinePassRate * 100.0,
                        regressionFloor * 100.0
                    )
                ))
            }

            if judgeEnabled, EvalCorpus.subjectiveKinds.contains(kind) || kind == .custom {
                if let minTone = rule.minJudgeTone, let avgTone = summary.averageJudgeTone, avgTone + epsilon < minTone {
                    thresholdMisses.append(GateFailure(
                        kind: summary.kind,
                        reason: String(format: "Average judge tone %.2f below floor %.2f", avgTone, minTone)
                    ))
                }
                if let minFaithfulness = rule.minJudgeFaithfulness,
                   let avgFaithfulness = summary.averageJudgeFaithfulness,
                   avgFaithfulness + epsilon < minFaithfulness {
                    thresholdMisses.append(GateFailure(
                        kind: summary.kind,
                        reason: String(
                            format: "Average judge faithfulness %.2f below floor %.2f",
                            avgFaithfulness,
                            minFaithfulness
                        )
                    ))
                }
                if let minConciseness = rule.minJudgeConciseness,
                   let avgConciseness = summary.averageJudgeConciseness,
                   avgConciseness + epsilon < minConciseness {
                    thresholdMisses.append(GateFailure(
                        kind: summary.kind,
                        reason: String(
                            format: "Average judge conciseness %.2f below floor %.2f",
                            avgConciseness,
                            minConciseness
                        )
                    ))
                }
            }

            if rule.isProvisional {
                advisories.append(contentsOf: thresholdMisses.map {
                    GateFailure(kind: $0.kind, reason: "Provisional threshold (advisory): \($0.reason)")
                })
            } else {
                failures.append(contentsOf: thresholdMisses)
            }
        }

        for pipeline in pipelineSummaries {
            let rule = baseline.pipelineThreshold(for: pipeline.feature)
            if pipeline.passRate + epsilon < rule.minPassRate {
                failures.append(GateFailure(
                    kind: pipeline.feature,
                    reason: String(
                        format: "Pass rate %.1f%% dropped below minimum threshold %.1f%%",
                        pipeline.passRate * 100.0,
                        rule.minPassRate * 100.0
                    )
                ))
            }
            let allowedDrop = rule.maxRegression ?? baseline.defaultMaxRegression
            let regressionFloor = max(0.0, rule.baselinePassRate - allowedDrop)
            if pipeline.passRate + epsilon < regressionFloor {
                failures.append(GateFailure(
                    kind: pipeline.feature,
                    reason: String(
                        format: "Pass rate %.1f%% regressed beyond allowed drop from baseline %.1f%% (floor %.1f%%)",
                        pipeline.passRate * 100.0,
                        rule.baselinePassRate * 100.0,
                        regressionFloor * 100.0
                    )
                ))
            }
            if let maxDegradation = rule.maxDegradationRate,
               pipeline.degradationRate > maxDegradation + epsilon {
                failures.append(GateFailure(
                    kind: pipeline.feature,
                    reason: String(
                        format: "Degradation rate %.1f%% exceeded ceiling %.1f%%",
                        pipeline.degradationRate * 100.0,
                        maxDegradation * 100.0
                    )
                ))
            }
            let maxLatencyPct = rule.maxLatencyRegressionPercent ?? 35.0
            if let baseP50 = rule.baselineP50LatencyMs, baseP50 > 0 {
                let allowedP50 = baseP50 * (1.0 + maxLatencyPct / 100.0)
                if pipeline.p50LatencyMs > allowedP50 + epsilon {
                    failures.append(GateFailure(
                        kind: pipeline.feature,
                        reason: String(
                            format: "p50 latency %.1f ms regressed beyond allowed %.1f ms (baseline %.1f ms + %.0f%%)",
                            pipeline.p50LatencyMs,
                            allowedP50,
                            baseP50,
                            maxLatencyPct
                        )
                    ))
                }
            }
            if let baseP95 = rule.baselineP95LatencyMs, baseP95 > 0 {
                let allowedP95 = baseP95 * (1.0 + maxLatencyPct / 100.0)
                if pipeline.p95LatencyMs > allowedP95 + epsilon {
                    failures.append(GateFailure(
                        kind: pipeline.feature,
                        reason: String(
                            format: "p95 latency %.1f ms regressed beyond allowed %.1f ms (baseline %.1f ms + %.0f%%)",
                            pipeline.p95LatencyMs,
                            allowedP95,
                            baseP95,
                            maxLatencyPct
                        )
                    ))
                }
            }
        }

        for metric in latencyBenchmarks where !metric.passed {
            failures.append(GateFailure(
                kind: metric.id,
                reason: metric.failureReason ?? "Latency benchmark failed baseline gate"
            ))
        }

        if let pii = placeholderIntegrity, pii.totalTrials > 0 {
            let rule = baseline.placeholderIntegrityThreshold
            if pii.warningCount > 0 {
                failures.append(GateFailure(
                    kind: "pii_placeholder_integrity",
                    reason: "Detected \(pii.warningCount) placeholderIntegrityWarning occurrence(s) across \(pii.totalTrials) trial(s)"
                ))
            }
            if pii.passRate + epsilon < rule.minPassRate {
                failures.append(GateFailure(
                    kind: "pii_placeholder_integrity",
                    reason: String(
                        format: "Placeholder preservation rate %.1f%% dropped below minimum threshold %.1f%%",
                        pii.passRate * 100.0,
                        rule.minPassRate * 100.0
                    )
                ))
            }
            let allowedDrop = rule.maxRegression ?? baseline.defaultMaxRegression
            let regressionFloor = max(0.0, rule.baselinePassRate - allowedDrop)
            if pii.passRate + epsilon < regressionFloor {
                failures.append(GateFailure(
                    kind: "pii_placeholder_integrity",
                    reason: String(
                        format: "Placeholder preservation rate %.1f%% regressed beyond baseline %.1f%% (floor %.1f%%)",
                        pii.passRate * 100.0,
                        rule.baselinePassRate * 100.0,
                        regressionFloor * 100.0
                    )
                ))
            }
        }

        return GateVerdict(failures: failures, advisories: advisories)
    }
}
