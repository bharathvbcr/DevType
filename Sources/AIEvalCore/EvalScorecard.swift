import Foundation

public struct EvalRunMetadata: Codable, Equatable, Sendable {
    public let generatedAtISO8601: String
    public let osVersion: String
    public let gitSHA: String?
    public let gitRef: String?
    public let backend: String?
    public let model: String?

    public init(
        generatedAtISO8601: String,
        osVersion: String,
        gitSHA: String? = nil,
        gitRef: String? = nil,
        backend: String? = nil,
        model: String? = nil
    ) {
        self.generatedAtISO8601 = generatedAtISO8601
        self.osVersion = osVersion
        self.gitSHA = gitSHA
        self.gitRef = gitRef
        self.backend = backend
        self.model = model
    }

    public static func current(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        backend: String? = nil,
        model: String? = nil
    ) -> EvalRunMetadata {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        let timestamp = formatter.string(from: Date())
        let os = ProcessInfo.processInfo.operatingSystemVersionString
        let sha = environment["GITHUB_SHA"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        let ref = environment["GITHUB_REF_NAME"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        return EvalRunMetadata(
            generatedAtISO8601: timestamp,
            osVersion: os,
            gitSHA: (sha?.isEmpty == false) ? sha : nil,
            gitRef: (ref?.isEmpty == false) ? ref : nil,
            backend: backend,
            model: model
        )
    }
}

public struct EvalScorecard: Codable, Equatable, Sendable {
    public let schemaVersion: Int
    public let corpusVersion: String
    public let judgePromptVersion: String
    public let trialsPerCase: Int
    public let maxDeferralRetries: Int
    public let judgeEnabled: Bool
    public let metadata: EvalRunMetadata
    public let gate: GateVerdict
    public let kindSummaries: [KindScoreSummary]
    public let trials: [TrialOutcome]

    public init(
        schemaVersion: Int,
        corpusVersion: String,
        judgePromptVersion: String,
        trialsPerCase: Int,
        maxDeferralRetries: Int,
        judgeEnabled: Bool,
        metadata: EvalRunMetadata,
        gate: GateVerdict,
        kindSummaries: [KindScoreSummary],
        trials: [TrialOutcome]
    ) {
        self.schemaVersion = schemaVersion
        self.corpusVersion = corpusVersion
        self.judgePromptVersion = judgePromptVersion
        self.trialsPerCase = trialsPerCase
        self.maxDeferralRetries = maxDeferralRetries
        self.judgeEnabled = judgeEnabled
        self.metadata = metadata
        self.gate = gate
        self.kindSummaries = kindSummaries
        self.trials = trials
    }

    public func encodeJSON() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(self)
    }
}

/// Renders a human-readable Markdown scorecard suitable for CI artifacts and `$GITHUB_STEP_SUMMARY`.
public enum EvalScorecardMarkdown {
    public static func render(_ scorecard: EvalScorecard) -> String {
        var lines: [String] = []
        let statusBadge = scorecard.gate.passed ? "PASS" : "FAIL"
        lines.append("# DevType Live AI Evaluation Scorecard (\(statusBadge))")
        lines.append("")
        lines.append("- **Gate Verdict:** \(statusBadge)")
        lines.append("- **Corpus Version:** `\(scorecard.corpusVersion)`")
        lines.append("- **Judge Prompt Version:** `\(scorecard.judgePromptVersion)` (\(scorecard.judgeEnabled ? "enabled" : "disabled"))")
        lines.append("- **Trials Per Case:** \(scorecard.trialsPerCase) (max `deferredBySystem` retries: \(scorecard.maxDeferralRetries))")
        lines.append("- **Generated At:** `\(scorecard.metadata.generatedAtISO8601)`")
        lines.append("- **Host OS:** `\(scorecard.metadata.osVersion)`")
        if let backend = scorecard.metadata.backend {
            lines.append("- **Backend:** `\(backend)`")
        }
        if let model = scorecard.metadata.model {
            lines.append("- **Model:** `\(model)`")
        }
        if let ref = scorecard.metadata.gitRef {
            lines.append("- **Git Ref:** `\(ref)`")
        }
        if let sha = scorecard.metadata.gitSHA {
            lines.append("- **Git SHA:** `\(sha)`")
        }
        lines.append("")
        lines.append("## Per-Kind Results (\(scorecard.kindSummaries.count) kinds)")
        lines.append("")
        lines.append("| Kind | Passed | Pass Rate | Baseline | Delta | Min Gate | Judge (T/F/C) | Errors | Deferrals | Status |")
        lines.append("| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |")

        let failedKinds = Set(scorecard.gate.failures.map(\.kind))
        for summary in scorecard.kindSummaries {
            let passRateText = String(format: "%.1f%%", summary.passRate * 100.0)
            let baselineText = String(format: "%.1f%%", summary.baselinePassRate * 100.0)
            let deltaPrefix = summary.passRateDelta >= 0 ? "+" : ""
            let deltaText = String(format: "%@%.1f%%", deltaPrefix, summary.passRateDelta * 100.0)
            let minText = String(format: "%.1f%%", summary.minPassRate * 100.0)
            let judgeText: String
            if let tone = summary.averageJudgeTone,
               let faith = summary.averageJudgeFaithfulness,
               let concise = summary.averageJudgeConciseness {
                judgeText = String(format: "%.1f / %.1f / %.1f", tone, faith, concise)
            } else {
                judgeText = "-"
            }
            let status = failedKinds.contains(summary.kind) ? "FAIL" : "PASS"
            lines.append(
                "| `\(summary.kind)` | \(summary.passedTrials)/\(summary.totalTrials) | \(passRateText) | \(baselineText) | \(deltaText) | \(minText) | \(judgeText) | \(summary.unexpectedErrorCount) | \(summary.deferralRetryCount) | \(status) |"
            )
        }

        if !scorecard.gate.failures.isEmpty {
            lines.append("")
            lines.append("## Gate Failures")
            lines.append("")
            for failure in scorecard.gate.failures {
                lines.append("- **\(failure.kind):** \(failure.reason)")
            }
        }

        let failedTrials = scorecard.trials.filter { !$0.passed }
        if !failedTrials.isEmpty {
            lines.append("")
            lines.append("## Failed Trials (\(failedTrials.count))")
            lines.append("")
            for trial in failedTrials {
                var reasons: [String] = []
                if let errorName = trial.errorName {
                    reasons.append("error=\(errorName)")
                }
                if let det = trial.deterministic, !det.failedChecks.isEmpty {
                    let checkList = det.failedChecks.map { "\($0.name): \($0.detail)" }.joined(separator: "; ")
                    reasons.append("deterministic=[\(checkList)]")
                }
                if let verdict = trial.judge, !verdict.passed {
                    reasons.append("judge=(T:\(verdict.tone), F:\(verdict.faithfulness), C:\(verdict.conciseness)) \(verdict.rationale)")
                }
                let detail = reasons.isEmpty ? "failed" : reasons.joined(separator: " | ")
                lines.append("- `\(trial.caseID)` (trial \(trial.trialIndex)): \(detail)")
            }
        }

        lines.append("")
        return lines.joined(separator: "\n")
    }
}
