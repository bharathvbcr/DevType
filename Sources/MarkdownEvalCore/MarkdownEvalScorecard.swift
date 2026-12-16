import Foundation

public struct MarkdownEvalRunMetadata: Codable, Equatable, Sendable {
    public let generatedAtISO8601: String
    public let osVersion: String
    public let gitSHA: String?
    public let gitRef: String?

    public init(
        generatedAtISO8601: String,
        osVersion: String,
        gitSHA: String? = nil,
        gitRef: String? = nil
    ) {
        self.generatedAtISO8601 = generatedAtISO8601
        self.osVersion = osVersion
        self.gitSHA = gitSHA
        self.gitRef = gitRef
    }

    public static func current(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> MarkdownEvalRunMetadata {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        let timestamp = formatter.string(from: Date())
        let os = ProcessInfo.processInfo.operatingSystemVersionString
        let sha = environment["GITHUB_SHA"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        let ref = environment["GITHUB_REF_NAME"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        return MarkdownEvalRunMetadata(
            generatedAtISO8601: timestamp,
            osVersion: os,
            gitSHA: (sha?.isEmpty == false) ? sha : nil,
            gitRef: (ref?.isEmpty == false) ? ref : nil
        )
    }
}

public struct MarkdownEvalScorecard: Codable, Equatable, Sendable {
    public let schemaVersion: Int
    public let corpusVersion: String
    public let commonMarkSpecVersion: String
    public let metadata: MarkdownEvalRunMetadata
    public let gate: MarkdownGateVerdict
    public let overall: MarkdownOverallSummary
    public let categories: [MarkdownCategorySummary]
    public let docsCorpus: MarkdownDocsCorpusSummary?

    public init(
        schemaVersion: Int,
        corpusVersion: String,
        commonMarkSpecVersion: String,
        metadata: MarkdownEvalRunMetadata,
        gate: MarkdownGateVerdict,
        overall: MarkdownOverallSummary,
        categories: [MarkdownCategorySummary],
        docsCorpus: MarkdownDocsCorpusSummary? = nil
    ) {
        self.schemaVersion = schemaVersion
        self.corpusVersion = corpusVersion
        self.commonMarkSpecVersion = commonMarkSpecVersion
        self.metadata = metadata
        self.gate = gate
        self.overall = overall
        self.categories = categories
        self.docsCorpus = docsCorpus
    }

    public func encodeJSON() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(self)
    }

    /// Generates a committed baseline snapshot from the current scorecard's observed pass rates.
    public func makeBaselineSnapshot(defaultMaxRegression: Double = 0.0) -> MarkdownEvalBaseline {
        var map: [String: MarkdownCategoryBaseline] = [:]
        for summary in categories {
            let rounded = (summary.passRate * 10_000.0).rounded(.down) / 10_000.0
            map[summary.category] = MarkdownCategoryBaseline(
                suite: summary.suite,
                minPassRate: rounded,
                baselinePassRate: rounded
            )
        }
        return MarkdownEvalBaseline(
            schemaVersion: 1,
            corpusVersion: corpusVersion,
            commonMarkSpecVersion: commonMarkSpecVersion,
            defaultMaxRegression: defaultMaxRegression,
            docsCorpusMinPassRate: 1.0,
            categories: map
        )
    }
}

/// Renders a human-readable Markdown scorecard suitable for CI artifacts and `$GITHUB_STEP_SUMMARY`.
public enum MarkdownEvalScorecardMarkdown {
    public static func render(_ scorecard: MarkdownEvalScorecard) -> String {
        var lines: [String] = []
        let statusBadge = scorecard.gate.passed ? "PASS" : "FAIL"
        lines.append("# DevType Markdown Conformance Scorecard (\(statusBadge))")
        lines.append("")
        lines.append("- **Gate Verdict:** \(statusBadge)")
        lines.append("- **CommonMark Spec Version:** `\(scorecard.commonMarkSpecVersion)`")
        lines.append("- **Corpus Version:** `\(scorecard.corpusVersion)`")
        lines.append(String(
            format: "- **Overall Conformance:** %d / %d (%.1f%%) in %.1f ms",
            scorecard.overall.passedCases,
            scorecard.overall.totalCases,
            scorecard.overall.passRate * 100.0,
            scorecard.overall.elapsedMs
        ))
        lines.append("- **Generated At:** `\(scorecard.metadata.generatedAtISO8601)`")
        lines.append("- **Host OS:** `\(scorecard.metadata.osVersion)`")
        if let ref = scorecard.metadata.gitRef {
            lines.append("- **Git Ref:** `\(ref)`")
        }
        if let sha = scorecard.metadata.gitSHA {
            lines.append("- **Git SHA:** `\(sha)`")
        }

        if let docs = scorecard.docsCorpus {
            let avgMs = docs.totalFiles > 0 ? docs.totalElapsedMs / Double(docs.totalFiles) : 0.0
            lines.append(String(
                format: "- **Docs Corpus:** %d / %d files passed (%d lines, %.1f ms total, %.2f ms/doc)",
                docs.passedFiles,
                docs.totalFiles,
                docs.totalLines,
                docs.totalElapsedMs,
                avgMs
            ))
        }

        lines.append("")
        lines.append("## Per-Category Results (\(scorecard.categories.count) categories)")
        lines.append("")
        lines.append("| Category | Suite | Passed | Pass Rate | Baseline | Delta | Min Gate | Status |")
        lines.append("| --- | --- | ---: | ---: | ---: | ---: | ---: | --- |")

        let failedCategories = Set(scorecard.gate.failures.map(\.category))
        for summary in scorecard.categories {
            let passRateText = String(format: "%.1f%%", summary.passRate * 100.0)
            let baselineText = String(format: "%.1f%%", summary.baselinePassRate * 100.0)
            let deltaPrefix = summary.passRateDelta >= 0 ? "+" : ""
            let deltaText = String(format: "%@%.1f%%", deltaPrefix, summary.passRateDelta * 100.0)
            let minText = String(format: "%.1f%%", summary.minPassRate * 100.0)
            let status = failedCategories.contains(summary.category) ? "FAIL" : "PASS"
            lines.append(
                "| \(summary.category) | `\(summary.suite)` | \(summary.passedCases)/\(summary.totalCases) | \(passRateText) | \(baselineText) | \(deltaText) | \(minText) | \(status) |"
            )
        }

        if !scorecard.gate.failures.isEmpty {
            lines.append("")
            lines.append("## Gate Failures")
            lines.append("")
            for failure in scorecard.gate.failures {
                lines.append("- **\(failure.category):** \(failure.reason)")
            }
        }

        if let docs = scorecard.docsCorpus {
            let failedDocs = docs.files.filter { !$0.passed }
            if !failedDocs.isEmpty {
                lines.append("")
                lines.append("## Failed Docs Corpus Files (\(failedDocs.count))")
                lines.append("")
                for doc in failedDocs {
                    lines.append("- `\(doc.relativePath)`: \(doc.failureReason ?? "failed")")
                }
            }
        }

        lines.append("")
        return lines.joined(separator: "\n")
    }
}
