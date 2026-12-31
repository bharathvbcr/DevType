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

/// Raw and policy-adjusted CommonMark conformance totals.
public struct MarkdownCommonMarkSummary: Codable, Equatable, Sendable {
    public let rawTotalCases: Int
    public let rawPassedCases: Int
    public let rawPassRate: Double
    public let excludedCases: Int
    public let policyAdjustedTotalCases: Int
    public let policyAdjustedPassedCases: Int
    public let policyAdjustedPassRate: Double
    public let appliedExclusions: [MarkdownPolicyExclusion]

    public init(
        rawTotalCases: Int,
        rawPassedCases: Int,
        excludedCases: Int,
        policyAdjustedTotalCases: Int,
        policyAdjustedPassedCases: Int,
        appliedExclusions: [MarkdownPolicyExclusion]
    ) {
        self.rawTotalCases = rawTotalCases
        self.rawPassedCases = rawPassedCases
        self.rawPassRate = rawTotalCases > 0 ? Double(rawPassedCases) / Double(rawTotalCases) : 1.0
        self.excludedCases = excludedCases
        self.policyAdjustedTotalCases = policyAdjustedTotalCases
        self.policyAdjustedPassedCases = policyAdjustedPassedCases
        self.policyAdjustedPassRate = policyAdjustedTotalCases > 0
            ? Double(policyAdjustedPassedCases) / Double(policyAdjustedTotalCases)
            : 1.0
        self.appliedExclusions = appliedExclusions
    }
}

/// Outcome for a single Mermaid diagram or malformed fallback evaluated inside `WKWebView`.
public struct MarkdownMermaidDiagramOutcome: Codable, Equatable, Sendable {
    public let id: String
    public let title: String
    public let expectedFallback: Bool
    public let passed: Bool
    public let renderedSVG: Bool
    public let renderedFallback: Bool
    public let domPurifyClean: Bool
    public let renderLatencyMs: Double
    public let detail: String?

    public init(
        id: String,
        title: String,
        expectedFallback: Bool,
        passed: Bool,
        renderedSVG: Bool,
        renderedFallback: Bool,
        domPurifyClean: Bool,
        renderLatencyMs: Double,
        detail: String? = nil
    ) {
        self.id = id
        self.title = title
        self.expectedFallback = expectedFallback
        self.passed = passed
        self.renderedSVG = renderedSVG
        self.renderedFallback = renderedFallback
        self.domPurifyClean = domPurifyClean
        self.renderLatencyMs = renderLatencyMs
        self.detail = detail
    }
}

/// Aggregate `WKWebView` Mermaid SVG and malformed fallback verification summary.
public struct MarkdownMermaidWebViewSummary: Codable, Equatable, Sendable {
    public let totalCases: Int
    public let passedCases: Int
    public let validDiagramCases: Int
    public let validDiagramPassed: Int
    public let malformedFallbackCases: Int
    public let malformedFallbackPassed: Int
    public let domPurifyPassedCases: Int
    public let passRate: Double
    public let totalElapsedMs: Double
    public let diagrams: [MarkdownMermaidDiagramOutcome]

    public init(diagrams: [MarkdownMermaidDiagramOutcome], totalElapsedMs: Double? = nil) {
        self.diagrams = diagrams
        self.totalCases = diagrams.count
        self.passedCases = diagrams.filter(\.passed).count
        let valid = diagrams.filter { !$0.expectedFallback }
        let malformed = diagrams.filter(\.expectedFallback)
        self.validDiagramCases = valid.count
        self.validDiagramPassed = valid.filter(\.passed).count
        self.malformedFallbackCases = malformed.count
        self.malformedFallbackPassed = malformed.filter(\.passed).count
        self.domPurifyPassedCases = diagrams.filter(\.domPurifyClean).count
        self.passRate = diagrams.isEmpty ? 1.0 : Double(self.passedCases) / Double(diagrams.count)
        self.totalElapsedMs = totalElapsedMs ?? diagrams.reduce(0.0) { $0 + $1.renderLatencyMs }
    }
}

public struct MarkdownEvalScorecard: Codable, Equatable, Sendable {
    public let schemaVersion: Int
    public let corpusVersion: String
    public let commonMarkSpecVersion: String
    public let gfmSpecVersion: String?
    public let metadata: MarkdownEvalRunMetadata
    public let gate: MarkdownGateVerdict
    public let overall: MarkdownOverallSummary
    public let commonMark: MarkdownCommonMarkSummary?
    public let gfmSpec: MarkdownCommonMarkSummary?
    public let categories: [MarkdownCategorySummary]
    public let docsCorpus: MarkdownDocsCorpusSummary?
    public let mermaidWebView: MarkdownMermaidWebViewSummary?

    public init(
        schemaVersion: Int,
        corpusVersion: String,
        commonMarkSpecVersion: String,
        gfmSpecVersion: String? = nil,
        metadata: MarkdownEvalRunMetadata,
        gate: MarkdownGateVerdict,
        overall: MarkdownOverallSummary,
        categories: [MarkdownCategorySummary],
        docsCorpus: MarkdownDocsCorpusSummary? = nil,
        commonMark: MarkdownCommonMarkSummary? = nil,
        gfmSpec: MarkdownCommonMarkSummary? = nil,
        mermaidWebView: MarkdownMermaidWebViewSummary? = nil
    ) {
        self.schemaVersion = schemaVersion
        self.corpusVersion = corpusVersion
        self.commonMarkSpecVersion = commonMarkSpecVersion
        self.gfmSpecVersion = gfmSpecVersion
        self.metadata = metadata
        self.gate = gate
        self.overall = overall
        self.commonMark = commonMark
        self.gfmSpec = gfmSpec
        self.categories = categories
        self.docsCorpus = docsCorpus
        self.mermaidWebView = mermaidWebView
    }

    public func encodeJSON() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(self)
    }

    /// Generates a committed schema v2 baseline snapshot from the current scorecard's observed pass rates.
    public func makeBaselineSnapshot(
        defaultMaxRegression: Double = 0.0,
        policyExclusions: [MarkdownPolicyExclusion]? = nil
    ) -> MarkdownEvalBaseline {
        var map: [String: MarkdownCategoryBaseline] = [:]
        for summary in categories {
            let rounded = (summary.passRate * 10_000.0).rounded(.down) / 10_000.0
            map[summary.category] = MarkdownCategoryBaseline(
                suite: summary.suite,
                minPassRate: rounded,
                baselinePassRate: rounded
            )
        }
        let resolvedExclusions = policyExclusions
            ?? commonMark?.appliedExclusions
            ?? MarkdownEvalBaseline.defaultPolicyExclusions
        return MarkdownEvalBaseline(
            schemaVersion: MarkdownEvalBaseline.currentSchemaVersion,
            corpusVersion: corpusVersion,
            commonMarkSpecVersion: commonMarkSpecVersion,
            defaultMaxRegression: defaultMaxRegression,
            docsCorpusMinPassRate: 1.0,
            policyExclusions: resolvedExclusions,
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
        if let gfmVersion = scorecard.gfmSpecVersion {
            lines.append("- **GFM Spec Version:** `\(gfmVersion)`")
        }
        lines.append("- **Corpus Version:** `\(scorecard.corpusVersion)`")
        lines.append(String(
            format: "- **Overall Conformance:** %d / %d (%.1f%%) in %.1f ms",
            scorecard.overall.passedCases,
            scorecard.overall.totalCases,
            scorecard.overall.passRate * 100.0,
            scorecard.overall.elapsedMs
        ))
        if let cm = scorecard.commonMark {
            lines.append(String(
                format: "- **CommonMark Raw:** %d / %d (%.1f%%)",
                cm.rawPassedCases,
                cm.rawTotalCases,
                cm.rawPassRate * 100.0
            ))
            lines.append(String(
                format: "- **CommonMark Policy-Adjusted:** %d / %d (%.1f%%, %d security-excluded)",
                cm.policyAdjustedPassedCases,
                cm.policyAdjustedTotalCases,
                cm.policyAdjustedPassRate * 100.0,
                cm.excludedCases
            ))
        }
        if let gfm = scorecard.gfmSpec {
            lines.append(String(
                format: "- **GFM Spec Raw:** %d / %d (%.1f%%)",
                gfm.rawPassedCases,
                gfm.rawTotalCases,
                gfm.rawPassRate * 100.0
            ))
            lines.append(String(
                format: "- **GFM Spec Policy-Adjusted:** %d / %d (%.1f%%, %d security-excluded)",
                gfm.policyAdjustedPassedCases,
                gfm.policyAdjustedTotalCases,
                gfm.policyAdjustedPassRate * 100.0,
                gfm.excludedCases
            ))
        }
        if let webView = scorecard.mermaidWebView {
            lines.append(String(
                format: "- **Mermaid WKWebView:** %d / %d passed (%.1f%%; %d/%d SVG, %d/%d fallback, %d/%d DOMPurify clean, %.1f ms total)",
                webView.passedCases,
                webView.totalCases,
                webView.passRate * 100.0,
                webView.validDiagramPassed,
                webView.validDiagramCases,
                webView.malformedFallbackPassed,
                webView.malformedFallbackCases,
                webView.domPurifyPassedCases,
                webView.totalCases,
                webView.totalElapsedMs
            ))
        }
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
            let status: String
            if failedCategories.contains(summary.category) {
                status = "FAIL"
            } else if summary.policyExcluded {
                status = "POLICY"
            } else {
                status = "PASS"
            }
            lines.append(
                "| \(summary.category) | `\(summary.suite)` | \(summary.passedCases)/\(summary.totalCases) | \(passRateText) | \(baselineText) | \(deltaText) | \(minText) | \(status) |"
            )
        }

        if let webView = scorecard.mermaidWebView {
            lines.append("")
            lines.append("## Mermaid WKWebView Verification (\(webView.passedCases)/\(webView.totalCases) passed)")
            lines.append("")
            lines.append("| Fixture | Mode | Render | DOMPurify | Latency (ms) | Status |")
            lines.append("| --- | --- | --- | --- | ---: | --- |")
            for diagram in webView.diagrams {
                let mode = diagram.expectedFallback ? "Fallback" : "SVG"
                let renderStatus: String
                if diagram.expectedFallback {
                    renderStatus = diagram.renderedFallback ? "Fallback" : "Missing"
                } else {
                    renderStatus = diagram.renderedSVG ? "SVG" : "Missing"
                }
                let purifyStatus = diagram.domPurifyClean ? "Clean" : "UNSAFE"
                let latencyText = String(format: "%.1f", diagram.renderLatencyMs)
                let status = diagram.passed ? "PASS" : "FAIL"
                lines.append(
                    "| `\(diagram.id)` | \(mode) | \(renderStatus) | \(purifyStatus) | \(latencyText) | \(status) |"
                )
            }
        }

        if let cm = scorecard.commonMark, !cm.appliedExclusions.isEmpty {
            lines.append("")
            lines.append("## Policy Exclusions (\(cm.appliedExclusions.count) rules, \(cm.excludedCases) cases)")
            lines.append("")
            for exclusion in cm.appliedExclusions {
                let scope = exclusion.category ?? exclusion.kind.rawValue
                lines.append("- **`\(exclusion.id)`** (\(scope)): \(exclusion.reason)")
            }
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
