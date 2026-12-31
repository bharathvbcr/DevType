import Foundation
#if os(macOS)
import Darwin
#endif

public struct EvalRunMetadata: Codable, Equatable, Sendable {
    public let generatedAtISO8601: String
    public let osVersion: String
    public let hardwareModel: String?
    public let gitSHA: String?
    public let gitRef: String?
    public let backend: String?
    public let model: String?

    public init(
        generatedAtISO8601: String,
        osVersion: String,
        hardwareModel: String? = nil,
        gitSHA: String? = nil,
        gitRef: String? = nil,
        backend: String? = nil,
        model: String? = nil
    ) {
        self.generatedAtISO8601 = generatedAtISO8601
        self.osVersion = osVersion
        self.hardwareModel = hardwareModel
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
        let hwModel = Self.detectHardwareModel()
        let sha = environment["GITHUB_SHA"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        let ref = environment["GITHUB_REF_NAME"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        return EvalRunMetadata(
            generatedAtISO8601: timestamp,
            osVersion: os,
            hardwareModel: hwModel,
            gitSHA: (sha?.isEmpty == false) ? sha : nil,
            gitRef: (ref?.isEmpty == false) ? ref : nil,
            backend: backend,
            model: model
        )
    }

    private static func detectHardwareModel() -> String? {
        #if os(macOS)
        var size = 0
        guard sysctlbyname("hw.model", nil, &size, nil, 0) == 0, size > 1 else {
            return nil
        }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctlbyname("hw.model", &buffer, &size, nil, 0) == 0 else {
            return nil
        }
        let trimmed = buffer.prefix { $0 != 0 }
        let model = String(bytes: trimmed, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (model?.isEmpty == false) ? model : nil
        #else
        return nil
        #endif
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
    public let pipelineSummaries: [PipelineScoreSummary]
    public let latencyBenchmarks: [StreamingLatencyMetricResult]
    public let placeholderIntegrity: PlaceholderIntegritySummary?
    public let cloudDiagnostics: CloudDiagnosticsSummary?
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
        pipelineSummaries: [PipelineScoreSummary] = [],
        latencyBenchmarks: [StreamingLatencyMetricResult] = [],
        placeholderIntegrity: PlaceholderIntegritySummary? = nil,
        cloudDiagnostics: CloudDiagnosticsSummary? = nil,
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
        self.pipelineSummaries = pipelineSummaries
        self.latencyBenchmarks = latencyBenchmarks
        self.placeholderIntegrity = placeholderIntegrity
        self.cloudDiagnostics = cloudDiagnostics
        self.trials = trials
    }

    public func encodeJSON() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(self)
    }
}

/// Renders a human-readable Markdown scorecard suitable for CI artifacts, drift issues, and `$GITHUB_STEP_SUMMARY`.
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
        if let hardwareModel = scorecard.metadata.hardwareModel {
            lines.append("- **Hardware Model:** `\(hardwareModel)`")
        }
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
        let advisoryKinds = Set(scorecard.gate.advisories.map(\.kind))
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
            let status = failedKinds.contains(summary.kind)
                ? "FAIL"
                : (advisoryKinds.contains(summary.kind) ? "ADVISORY" : "PASS")
            lines.append(
                "| `\(summary.kind)` | \(summary.passedTrials)/\(summary.totalTrials) | \(passRateText) | \(baselineText) | \(deltaText) | \(minText) | \(judgeText) | \(summary.unexpectedErrorCount) | \(summary.deferralRetryCount) | \(status) |"
            )
        }

        if !scorecard.pipelineSummaries.isEmpty {
            lines.append("")
            lines.append("## Non-Transform AI Pipelines (\(scorecard.pipelineSummaries.count) pipelines)")
            lines.append("")
            lines.append("| Pipeline | Passed | Pass Rate | Baseline | Delta | Degraded | p50 (ms) | p95 (ms) | Deferrals | Status |")
            lines.append("| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |")
            for pipeline in scorecard.pipelineSummaries {
                let passRateText = String(format: "%.1f%%", pipeline.passRate * 100.0)
                let baselineText = String(format: "%.1f%%", pipeline.baselinePassRate * 100.0)
                let deltaPrefix = pipeline.passRateDelta >= 0 ? "+" : ""
                let deltaText = String(format: "%@%.1f%%", deltaPrefix, pipeline.passRateDelta * 100.0)
                let degText = String(format: "%.1f%%", pipeline.degradationRate * 100.0)
                let p50Text = String(format: "%.1f", pipeline.p50LatencyMs)
                let p95Text = String(format: "%.1f", pipeline.p95LatencyMs)
                let status = failedKinds.contains(pipeline.feature) ? "FAIL" : "PASS"
                lines.append(
                    "| `\(pipeline.feature)` | \(pipeline.passedCases)/\(pipeline.totalCases) | \(passRateText) | \(baselineText) | \(deltaText) | \(degText) | \(p50Text) | \(p95Text) | \(pipeline.deferralRetryCount) | \(status) |"
                )
            }
        }

        if !scorecard.latencyBenchmarks.isEmpty {
            lines.append("")
            lines.append("## Streaming Latency & Amplification Benchmarks (\(scorecard.latencyBenchmarks.count) metrics)")
            lines.append("")
            lines.append("| Metric | Measured (ms) | Baseline (ms) | Allowed (ms) | Delta | Deferrals | Amplification | Status |")
            lines.append("| --- | --- | --- | --- | --- | --- | --- | --- |")
            for metric in scorecard.latencyBenchmarks {
                let measuredText = String(format: "%.1f", metric.measuredMs)
                let baselineText = String(format: "%.1f", metric.baselineMs)
                let allowedText = String(format: "%.1f", metric.allowedMs)
                let deltaPrefix = metric.regressionPercent >= 0 ? "+" : ""
                let deltaText = String(format: "%@%.1f%%", deltaPrefix, metric.regressionPercent)
                let ampText: String
                if let calls = metric.generationCalls {
                    let retries = metric.policyRetries ?? 0
                    let chunks = metric.chunkCount ?? 1
                    let repair = (metric.usedLineRepair == true) ? "yes" : "no"
                    ampText = "calls=\(calls) retries=\(retries) chunks=\(chunks) repair=\(repair)"
                } else {
                    ampText = "-"
                }
                let status = metric.passed ? "PASS" : "FAIL"
                lines.append(
                    "| `\(metric.id)` | \(measuredText) | \(baselineText) | \(allowedText) | \(deltaText) | \(metric.deferralRetries) | \(ampText) | \(status) |"
                )
            }
        }

        if let pii = scorecard.placeholderIntegrity {
            lines.append("")
            lines.append("## PII Placeholder Integrity")
            lines.append("")
            let passRateText = String(format: "%.1f%%", pii.passRate * 100.0)
            let status = failedKinds.contains(EvalGateEvaluator.placeholderIntegrityKind) ? "FAIL" : "PASS"
            lines.append("| Passed | Pass Rate | Integrity Warnings | Unexpected Errors | Retries | Status |")
            lines.append("| --- | --- | --- | --- | --- | --- |")
            lines.append(
                "| \(pii.passedTrials)/\(pii.totalTrials) | \(passRateText) | \(pii.warningCount) | \(pii.unexpectedErrorCount) | \(pii.deferralRetryCount) | \(status) |"
            )
        }

        if let cloud = scorecard.cloudDiagnostics {
            lines.append("")
            lines.append("## Cloud Diagnostics & Latency Summary")
            lines.append("")
            lines.append("- **Total Requests:** \(cloud.totalRequests) (estimated tokens: \(cloud.estimatedTokens))")
            lines.append("- **Generation Calls:** \(cloud.totalGenerationCalls)")
            lines.append("- **Soft Retries:** \(cloud.totalDeferralRetries) | **Policy Retries:** \(cloud.totalPolicyRetries)")
            lines.append("- **On-Device Fallbacks:** \(cloud.fallbackToOnDeviceCount)")
            lines.append("- **Placeholder Integrity Warnings:** \(cloud.placeholderIntegrityWarningCount)")
            if let ttft = cloud.ttftMilliseconds {
                lines.append(
                    String(
                        format: "- **TTFT (ms):** p50=%.1f | p95=%.1f | mean=%.1f | max=%.1f (n=%d)",
                        ttft.p50Ms,
                        ttft.p95Ms,
                        ttft.meanMs,
                        ttft.maxMs,
                        ttft.sampleCount
                    )
                )
            }
            if let total = cloud.totalLatencyMilliseconds {
                lines.append(
                    String(
                        format: "- **Total Latency (ms):** p50=%.1f | p95=%.1f | mean=%.1f | max=%.1f (n=%d)",
                        total.p50Ms,
                        total.p95Ms,
                        total.meanMs,
                        total.maxMs,
                        total.sampleCount
                    )
                )
            }
            if !cloud.outcomeCounts.isEmpty {
                let ordered = cloud.outcomeCounts
                    .sorted { $0.key < $1.key }
                    .map { "`\($0.key)`: \($0.value)" }
                    .joined(separator: ", ")
                lines.append("- **Outcomes:** \(ordered)")
            }
        }

        if !scorecard.gate.failures.isEmpty {
            lines.append("")
            lines.append("## Gate Failures")
            lines.append("")
            for failure in scorecard.gate.failures {
                lines.append("- **\(failure.kind):** \(failure.reason)")
            }
        }

        if !scorecard.gate.advisories.isEmpty {
            lines.append("")
            lines.append("## Gate Advisories (provisional thresholds, non-blocking)")
            lines.append("")
            for advisory in scorecard.gate.advisories {
                lines.append("- **\(advisory.kind):** \(advisory.reason)")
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
