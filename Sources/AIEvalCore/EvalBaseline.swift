import ExpanderEngine
import Foundation

/// Per-kind quality gate thresholds and committed baseline reference scores.
public struct KindBaseline: Codable, Equatable, Sendable {
    public let minPassRate: Double
    public let baselinePassRate: Double
    public let maxRegression: Double?
    public let minJudgeTone: Double?
    public let minJudgeFaithfulness: Double?
    public let minJudgeConciseness: Double?

    public init(
        minPassRate: Double,
        baselinePassRate: Double,
        maxRegression: Double? = nil,
        minJudgeTone: Double? = nil,
        minJudgeFaithfulness: Double? = nil,
        minJudgeConciseness: Double? = nil
    ) {
        self.minPassRate = minPassRate
        self.baselinePassRate = baselinePassRate
        self.maxRegression = maxRegression
        self.minJudgeTone = minJudgeTone
        self.minJudgeFaithfulness = minJudgeFaithfulness
        self.minJudgeConciseness = minJudgeConciseness
    }
}

/// Committed baseline file (`Eval/baseline.json`) used to enforce regression gates.
public struct EvalBaseline: Codable, Equatable, Sendable {
    public let schemaVersion: Int
    public let corpusVersion: String
    public let judgePromptVersion: String
    public let defaultTrials: Int
    public let maxDeferralRetries: Int
    public let defaultMaxRegression: Double
    public let kinds: [String: KindBaseline]

    public init(
        schemaVersion: Int = 1,
        corpusVersion: String = "1.0.0",
        judgePromptVersion: String = JudgePrompt.version,
        defaultTrials: Int = 3,
        maxDeferralRetries: Int = 3,
        defaultMaxRegression: Double = 0.1,
        kinds: [String: KindBaseline]
    ) {
        self.schemaVersion = schemaVersion
        self.corpusVersion = corpusVersion
        self.judgePromptVersion = judgePromptVersion
        self.defaultTrials = defaultTrials
        self.maxDeferralRetries = maxDeferralRetries
        self.defaultMaxRegression = defaultMaxRegression
        self.kinds = kinds
    }

    public static func load(from url: URL) throws -> EvalBaseline {
        let data = try Data(contentsOf: url)
        return try JSONDecoder().decode(EvalBaseline.self, from: data)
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
        return EvalBaseline(kinds: map)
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

    /// Validates that every built-in model-backed kind has a baseline entry and strict kinds require 100%.
    public func validate() throws {
        guard schemaVersion == 1 else {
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
    }
}

public enum EvalBaselineError: Error, LocalizedError, Equatable, Sendable {
    case unsupportedSchemaVersion(Int)
    case missingKinds([String])
    case strictObjectiveThresholdTooLow(kind: String, minPassRate: Double)

    public var errorDescription: String? {
        switch self {
        case .unsupportedSchemaVersion(let version):
            return "Unsupported baseline schemaVersion: \(version)."
        case .missingKinds(let missing):
            return "Baseline is missing model-backed kinds: \(missing.joined(separator: ", "))."
        case .strictObjectiveThresholdTooLow(let kind, let rate):
            return "Strict objective kind '\(kind)' must require minPassRate 1.0, found \(rate)."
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

    public init(failures: [GateFailure]) {
        self.failures = failures
        self.passed = failures.isEmpty
    }
}

/// Evaluates per-kind summaries against absolute thresholds, baseline regression limits,
/// judge subscore floors, and unexpected `AITransformError` counts.
public enum EvalGateEvaluator {
    private static let epsilon = 1e-9

    public static func evaluate(
        summaries: [KindScoreSummary],
        baseline: EvalBaseline,
        judgeEnabled: Bool
    ) -> GateVerdict {
        var failures: [GateFailure] = []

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

            if summary.passRate + epsilon < rule.minPassRate {
                failures.append(GateFailure(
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
                failures.append(GateFailure(
                    kind: summary.kind,
                    reason: String(
                        format: "Pass rate %.1f%% regressed beyond allowed drop from baseline %.1f%% (floor %.1f%%)",
                        summary.passRate * 100.0,
                        rule.baselinePassRate * 100.0,
                        regressionFloor * 100.0
                    )
                ))
            }

            if judgeEnabled, EvalCorpus.subjectiveKinds.contains(kind) {
                if let minTone = rule.minJudgeTone, let avgTone = summary.averageJudgeTone, avgTone + epsilon < minTone {
                    failures.append(GateFailure(
                        kind: summary.kind,
                        reason: String(format: "Average judge tone %.2f below floor %.2f", avgTone, minTone)
                    ))
                }
                if let minFaithfulness = rule.minJudgeFaithfulness,
                   let avgFaithfulness = summary.averageJudgeFaithfulness,
                   avgFaithfulness + epsilon < minFaithfulness {
                    failures.append(GateFailure(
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
                    failures.append(GateFailure(
                        kind: summary.kind,
                        reason: String(
                            format: "Average judge conciseness %.2f below floor %.2f",
                            avgConciseness,
                            minConciseness
                        )
                    ))
                }
            }
        }

        return GateVerdict(failures: failures)
    }
}
