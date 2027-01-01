import ExpanderEngine
import Foundation

public struct MarkdownCaseOutcome: Codable, Equatable, Sendable {
    public let id: String
    public let suite: String
    public let category: String
    public let passed: Bool
    public let detail: String?

    public init(id: String, suite: String, category: String, passed: Bool, detail: String? = nil) {
        self.id = id
        self.suite = suite
        self.category = category
        self.passed = passed
        self.detail = detail
    }
}

public struct MarkdownCategorySummary: Codable, Equatable, Sendable {
    public let category: String
    public let suite: String
    public let passedCases: Int
    public let totalCases: Int
    public let passRate: Double
    public let baselinePassRate: Double
    public let minPassRate: Double
    public let passRateDelta: Double
    public let policyExcluded: Bool

    public init(
        category: String,
        suite: String,
        passedCases: Int,
        totalCases: Int,
        baselinePassRate: Double,
        minPassRate: Double,
        policyExcluded: Bool = false
    ) {
        self.category = category
        self.suite = suite
        self.passedCases = passedCases
        self.totalCases = totalCases
        let rate = totalCases > 0 ? Double(passedCases) / Double(totalCases) : 1.0
        self.passRate = rate
        self.baselinePassRate = baselinePassRate
        self.minPassRate = minPassRate
        self.passRateDelta = rate - baselinePassRate
        self.policyExcluded = policyExcluded
    }
}

public struct MarkdownDocOutcome: Codable, Equatable, Sendable {
    public let relativePath: String
    public let lineCount: Int
    public let passed: Bool
    public let elapsedMs: Double
    public let failureReason: String?

    public init(
        relativePath: String,
        lineCount: Int,
        passed: Bool,
        elapsedMs: Double,
        failureReason: String? = nil
    ) {
        self.relativePath = relativePath
        self.lineCount = lineCount
        self.passed = passed
        self.elapsedMs = elapsedMs
        self.failureReason = failureReason
    }
}

public struct MarkdownDocsCorpusSummary: Codable, Equatable, Sendable {
    public let totalFiles: Int
    public let passedFiles: Int
    public let totalLines: Int
    public let totalElapsedMs: Double
    public let passRate: Double
    public let files: [MarkdownDocOutcome]

    public init(files: [MarkdownDocOutcome]) {
        self.files = files
        self.totalFiles = files.count
        self.passedFiles = files.filter(\.passed).count
        self.totalLines = files.reduce(0) { $0 + $1.lineCount }
        self.totalElapsedMs = files.reduce(0.0) { $0 + $1.elapsedMs }
        self.passRate = files.isEmpty ? 1.0 : Double(self.passedFiles) / Double(files.count)
    }
}

public struct MarkdownOverallSummary: Codable, Equatable, Sendable {
    public let totalCases: Int
    public let passedCases: Int
    public let failedCases: Int
    public let passRate: Double
    public let elapsedMs: Double

    public init(totalCases: Int, passedCases: Int, elapsedMs: Double) {
        self.totalCases = totalCases
        self.passedCases = passedCases
        self.failedCases = max(0, totalCases - passedCases)
        self.passRate = totalCases > 0 ? Double(passedCases) / Double(totalCases) : 1.0
        self.elapsedMs = elapsedMs
    }
}

/// Evaluates `MarkdownRichTextCompiler` against CommonMark 0.31.2, GFM extensions, Mermaid
/// fixtures, and repository `docs/**/*.md` files.
public enum MarkdownEvalRunner {
    /// Normalizes inter-tag whitespace and outer newlines so structural HTML equality is not
    /// skewed by pretty-printing newlines between adjacent tags.
    public static func normalizeHTML(_ html: String) -> String {
        let trimmed = html
            .replacingOccurrences(of: "\r\n", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        var result = ""
        result.reserveCapacity(trimmed.count)
        let chars = Array(trimmed)
        var i = 0
        while i < chars.count {
            if chars[i] == ">" {
                result.append(">")
                var j = i + 1
                var sawNewline = false
                while j < chars.count, chars[j] == "\n" || chars[j] == " " || chars[j] == "\t" {
                    if chars[j] == "\n" {
                        sawNewline = true
                    }
                    j += 1
                }
                if sawNewline, j < chars.count, chars[j] == "<" {
                    i = j
                    continue
                }
            } else {
                result.append(chars[i])
            }
            i += 1
        }
        return result
    }

    private static let anchorHrefRegex = try? NSRegularExpression(
        pattern: #"<a\b[^>]*\bhref="([^"]*)""#,
        options: [.caseInsensitive]
    )

    /// Returns `true` when `expectedHTML` contains an anchor whose `href` would be rejected by
    /// `MarkdownLinkPolicy` (relative, scheme-relative, or unlisted URI scheme).
    public static func expectedHTMLContainsDisallowedLinkScheme(_ expectedHTML: String) -> Bool {
        guard let regex = anchorHrefRegex else { return false }
        let nsHTML = expectedHTML as NSString
        let range = NSRange(location: 0, length: nsHTML.length)
        let matches = regex.matches(in: expectedHTML, options: [], range: range)
        for match in matches where match.numberOfRanges > 1 {
            let rawHref = nsHTML.substring(with: match.range(at: 1))
                .replacingOccurrences(of: "&amp;", with: "&")
            if !MarkdownLinkPolicy.isAllowed(rawHref) {
                return true
            }
        }
        return false
    }

    /// Counts `<pre><code class="language-mermaid">` blocks emitted by `compilePreviewHTML`,
    /// matching the `pre > code.language-mermaid` selector used by `preview.js`.
    public static func countMermaidCodeBlocks(inHTML html: String) -> Int {
        let marker = #"<pre><code class="language-mermaid">"#
        var count = 0
        var searchStart = html.startIndex
        while let range = html.range(of: marker, range: searchStart..<html.endIndex) {
            count += 1
            searchStart = range.upperBound
        }
        return count
    }

    public static func run(
        commonMarkCases: [CommonMarkSpecCase],
        gfmSpecCases: [CommonMarkSpecCase] = [],
        gfmCases: [MarkdownExtensionCase],
        mermaidCases: [MarkdownExtensionCase],
        docsFiles: [MarkdownDocsFile]? = nil,
        baseline: MarkdownEvalBaseline,
        categoryFilter: String? = nil,
        metadata: MarkdownEvalRunMetadata = .current(),
        mermaidWebView: MarkdownMermaidWebViewSummary? = nil,
        docsMermaidVerifier: ((MarkdownDocsFile, String, Int) -> [String])? = nil
    ) -> MarkdownEvalScorecard {
        let startNs = DispatchTime.now().uptimeNanoseconds

        var outcomesByCategory: [String: (suite: String, outcomes: [MarkdownCaseOutcome])] = [:]
        var cmRawTotal = 0
        var cmRawPassed = 0
        var cmExcluded = 0
        var cmPolicyAdjustedTotal = 0
        var cmPolicyAdjustedPassed = 0
        var gfmRawTotal = 0
        var gfmRawPassed = 0
        var gfmExcluded = 0
        var gfmPolicyAdjustedTotal = 0
        var gfmPolicyAdjustedPassed = 0

        func appendOutcome(_ outcome: MarkdownCaseOutcome) {
            if let filter = categoryFilter, outcome.category.caseInsensitiveCompare(filter) != .orderedSame {
                return
            }
            var entry = outcomesByCategory[outcome.category] ?? (suite: outcome.suite, outcomes: [])
            entry.outcomes.append(outcome)
            outcomesByCategory[outcome.category] = entry
        }

        for specCase in commonMarkCases {
            if let filter = categoryFilter, specCase.section.caseInsensitiveCompare(filter) != .orderedSame {
                continue
            }
            let preview = MarkdownRichTextCompiler.compilePreviewHTML(specCase.markdown, softBreaks: .commonMark)
            let actualHTML = normalizeHTML(preview.html)
            let expectedHTML = normalizeHTML(specCase.html)
            let passed = actualHTML == expectedHTML
            let detail = passed ? nil : "example #\(specCase.example): HTML mismatch"
            appendOutcome(MarkdownCaseOutcome(
                id: "commonmark.\(specCase.example)",
                suite: "commonmark",
                category: specCase.section,
                passed: passed,
                detail: detail
            ))

            cmRawTotal += 1
            if passed {
                cmRawPassed += 1
            }
            let isExcluded = baseline.isCategoryExcludedByPolicy(specCase.section)
                || (baseline.excludesDisallowedLinkSchemes
                    && expectedHTMLContainsDisallowedLinkScheme(specCase.html))
            if isExcluded {
                cmExcluded += 1
            } else {
                cmPolicyAdjustedTotal += 1
                if passed {
                    cmPolicyAdjustedPassed += 1
                }
            }
        }

        for specCase in gfmSpecCases {
            if let filter = categoryFilter, specCase.section.caseInsensitiveCompare(filter) != .orderedSame {
                continue
            }
            let preview = MarkdownRichTextCompiler.compilePreviewHTML(specCase.markdown, softBreaks: .commonMark)
            let actualHTML = normalizeHTML(preview.html)
            let expectedHTML = normalizeHTML(specCase.html)
            let passed = actualHTML == expectedHTML
            let detail = passed ? nil : "gfm example #\(specCase.example): HTML mismatch"
            appendOutcome(MarkdownCaseOutcome(
                id: "gfm-spec.\(specCase.example)",
                suite: "gfm-spec",
                category: specCase.section,
                passed: passed,
                detail: detail
            ))

            gfmRawTotal += 1
            if passed {
                gfmRawPassed += 1
            }
            let isExcluded = baseline.isCategoryExcludedByPolicy(specCase.section)
                || (baseline.excludesDisallowedLinkSchemes
                    && expectedHTMLContainsDisallowedLinkScheme(specCase.html))
            if isExcluded {
                gfmExcluded += 1
            } else {
                gfmPolicyAdjustedTotal += 1
                if passed {
                    gfmPolicyAdjustedPassed += 1
                }
            }
        }

        for extCase in gfmCases {
            appendOutcome(evaluateExtensionCase(extCase, suite: "gfm"))
        }

        for mermaidCase in mermaidCases {
            appendOutcome(evaluateExtensionCase(mermaidCase, suite: "mermaid"))
        }

        var categorySummaries: [MarkdownCategorySummary] = []
        var totalCases = 0
        var passedCases = 0

        for category in outcomesByCategory.keys.sorted() {
            guard let entry = outcomesByCategory[category] else { continue }
            let passed = entry.outcomes.filter(\.passed).count
            let total = entry.outcomes.count
            totalCases += total
            passedCases += passed
            let rule = baseline.threshold(for: category, suite: entry.suite)
            let policyExcluded = (entry.suite == "commonmark" || entry.suite == "gfm-spec")
                && baseline.isCategoryExcludedByPolicy(category)
            categorySummaries.append(MarkdownCategorySummary(
                category: category,
                suite: entry.suite,
                passedCases: passed,
                totalCases: total,
                baselinePassRate: rule.baselinePassRate,
                minPassRate: rule.minPassRate,
                policyExcluded: policyExcluded
            ))
        }

        let commonMarkSummary: MarkdownCommonMarkSummary? = cmRawTotal > 0
            ? MarkdownCommonMarkSummary(
                rawTotalCases: cmRawTotal,
                rawPassedCases: cmRawPassed,
                excludedCases: cmExcluded,
                policyAdjustedTotalCases: cmPolicyAdjustedTotal,
                policyAdjustedPassedCases: cmPolicyAdjustedPassed,
                appliedExclusions: baseline.policyExclusions
            )
            : nil

        let gfmSpecSummary: MarkdownCommonMarkSummary? = gfmRawTotal > 0
            ? MarkdownCommonMarkSummary(
                rawTotalCases: gfmRawTotal,
                rawPassedCases: gfmRawPassed,
                excludedCases: gfmExcluded,
                policyAdjustedTotalCases: gfmPolicyAdjustedTotal,
                policyAdjustedPassedCases: gfmPolicyAdjustedPassed,
                appliedExclusions: baseline.policyExclusions
            )
            : nil

        let docsSummary: MarkdownDocsCorpusSummary?
        if let docsFiles {
            let docOutcomes = docsFiles.map { file in
                evaluateDocsFile(file, docsMermaidVerifier: docsMermaidVerifier)
            }
            docsSummary = MarkdownDocsCorpusSummary(files: docOutcomes)
        } else {
            docsSummary = nil
        }

        let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds &- startNs) / 1_000_000.0
        let overall = MarkdownOverallSummary(
            totalCases: totalCases,
            passedCases: passedCases,
            elapsedMs: elapsedMs
        )
        let gate = MarkdownEvalGateEvaluator.evaluate(
            categories: categorySummaries,
            docsCorpus: docsSummary,
            baseline: baseline,
            mermaidWebView: mermaidWebView
        )

        return MarkdownEvalScorecard(
            schemaVersion: MarkdownEvalBaseline.currentSchemaVersion,
            corpusVersion: MarkdownEvalCorpus.corpusVersion,
            commonMarkSpecVersion: MarkdownEvalCorpus.commonMarkSpecVersion,
            gfmSpecVersion: gfmRawTotal > 0 ? MarkdownEvalCorpus.gfmSpecVersion : nil,
            metadata: metadata,
            gate: gate,
            overall: overall,
            categories: categorySummaries,
            docsCorpus: docsSummary,
            commonMark: commonMarkSummary,
            gfmSpec: gfmSpecSummary,
            mermaidWebView: mermaidWebView
        )
    }

    private static func evaluateExtensionCase(
        _ item: MarkdownExtensionCase,
        suite: String
    ) -> MarkdownCaseOutcome {
        let preview = MarkdownRichTextCompiler.compilePreviewHTML(item.markdown, softBreaks: .commonMark)
        let rawHTML = preview.html
        let actualHTML = normalizeHTML(rawHTML)
        let expectedHTML = normalizeHTML(item.expectedHTML)

        var reasons: [String] = []
        if actualHTML != expectedHTML {
            reasons.append("HTML mismatch")
        }
        if let forbidden = item.forbiddenHTMLSubstrings {
            for token in forbidden where rawHTML.contains(token) {
                reasons.append("forbidden HTML '\(token)' present")
            }
        }
        if let requiredPlain = item.requiredPlainSubstrings {
            for token in requiredPlain where !preview.plainText.contains(token) {
                reasons.append("missing plainText '\(token)'")
            }
        }
        return MarkdownCaseOutcome(
            id: item.id,
            suite: suite,
            category: item.category,
            passed: reasons.isEmpty,
            detail: reasons.isEmpty ? nil : reasons.joined(separator: "; ")
        )
    }

    private static func evaluateDocsFile(
        _ file: MarkdownDocsFile,
        docsMermaidVerifier: ((MarkdownDocsFile, String, Int) -> [String])? = nil
    ) -> MarkdownDocOutcome {
        let startNs = DispatchTime.now().uptimeNanoseconds
        let compiled = MarkdownRichTextCompiler.compile(file.content)
        let preview = MarkdownRichTextCompiler.compilePreview(file.content)
        let previewHTML = MarkdownRichTextCompiler.compilePreviewHTML(file.content)
        let plainOnly = MarkdownRichTextCompiler.compilePlainText(file.content)

        var failures: [String] = []
        let trimmed = file.content.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            if compiled.plainText.isEmpty {
                failures.append("compiled plainText is empty")
            }
            if compiled.html.isEmpty {
                failures.append("compiled HTML is empty")
            }
            if compiled.rtf.isEmpty {
                failures.append("compiled RTF is empty")
            }
            if previewHTML.html.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                failures.append("compilePreviewHTML HTML is empty")
            }
        }
        if preview.plainText != compiled.plainText {
            failures.append("compilePreview plainText diverged from compile")
        }
        if previewHTML.plainText != compiled.plainText {
            failures.append("compilePreviewHTML plainText diverged from compile")
        }
        if plainOnly != compiled.plainText {
            failures.append("compilePlainText diverged from compile")
        }
        let expectedSourceLen = (file.content as NSString).length
        if compiled.offsetMap.sourceLength != expectedSourceLen {
            failures.append("offsetMap sourceLength mismatch")
        } else if !isMonotonicOffsetMap(compiled.offsetMap, targetLength: compiled.plainText.utf16.count) {
            failures.append("offsetMap non-monotonic or out of bounds")
        }

        let mermaidBlockCount = countMermaidCodeBlocks(inHTML: previewHTML.html)
        if mermaidBlockCount > 0, let docsMermaidVerifier {
            failures.append(contentsOf: docsMermaidVerifier(file, previewHTML.html, mermaidBlockCount))
        }

        let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds &- startNs) / 1_000_000.0
        return MarkdownDocOutcome(
            relativePath: file.relativePath,
            lineCount: file.lineCount,
            passed: failures.isEmpty,
            elapsedMs: elapsedMs,
            failureReason: failures.isEmpty ? nil : failures.joined(separator: "; ")
        )
    }

    private static func isMonotonicOffsetMap(
        _ map: MarkdownRichTextCompiler.UTF16OffsetMap,
        targetLength: Int
    ) -> Bool {
        let values = map.mapping
        guard !values.isEmpty else { return targetLength == 0 }
        guard values[0] >= 0, values[values.count - 1] == targetLength else { return false }
        for idx in 1..<values.count where values[idx] < values[idx - 1] || values[idx] > targetLength {
            return false
        }
        return true
    }
}
