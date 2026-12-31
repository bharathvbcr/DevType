import ExpanderEngine
import Foundation
import MarkdownEvalCore
import XCTest

final class MarkdownEvalCoreTests: XCTestCase {

    // MARK: - Bundled Corpora

    func testBundledCommonMarkSpecLoads652CasesAcross26Sections() throws {
        let cases = try MarkdownEvalCorpus.loadBundledCommonMarkSpec()
        XCTAssertEqual(cases.count, 652)
        let sections = Set(cases.map(\.section))
        XCTAssertEqual(sections.count, 26)
        XCTAssertTrue(sections.contains("ATX headings"))
        XCTAssertTrue(sections.contains("Paragraphs"))
        XCTAssertTrue(sections.contains("Emphasis and strong emphasis"))
        XCTAssertTrue(sections.contains("Fenced code blocks"))
    }

    func testBundledGFMAndMermaidFixturesDecodeCleanly() throws {
        let gfm = try MarkdownEvalCorpus.loadBundledGFMFixtures()
        XCTAssertEqual(gfm.schemaVersion, 1)
        XCTAssertEqual(gfm.suite, "gfm")
        XCTAssertFalse(gfm.cases.isEmpty)
        let gfmCategories = Set(gfm.cases.map(\.category))
        XCTAssertTrue(gfmCategories.contains("GFM Tables"))
        XCTAssertTrue(gfmCategories.contains("GFM Task list items"))
        XCTAssertTrue(gfmCategories.contains("GFM Strikethrough"))
        XCTAssertTrue(gfmCategories.contains("GFM Autolinks"))
        XCTAssertTrue(gfmCategories.contains("GFM Disallowed Raw HTML"))

        let mermaid = try MarkdownEvalCorpus.loadBundledMermaidFixtures()
        XCTAssertEqual(mermaid.schemaVersion, 1)
        XCTAssertEqual(mermaid.suite, "mermaid")
        XCTAssertGreaterThanOrEqual(mermaid.cases.count, 5)
    }

    /// The bundled Mermaid fixtures describe the shipped compiler: every case compiles to its
    /// expected HTML, so a fixture naming a type or HTML shape the compiler no longer has fails here
    /// rather than silently lowering the committed conformance baseline.
    func testBundledMermaidFixturesMatchTheShippedCompiler() throws {
        let mermaid = try MarkdownEvalCorpus.loadBundledMermaidFixtures()
        let scorecard = MarkdownEvalRunner.run(
            commonMarkCases: [],
            gfmCases: [],
            mermaidCases: mermaid.cases,
            baseline: MarkdownEvalBaseline(categories: [:])
        )
        XCTAssertEqual(scorecard.overall.totalCases, mermaid.cases.count)
        XCTAssertEqual(scorecard.overall.passedCases, mermaid.cases.count)
    }

    // MARK: - Baseline Validation & Scorecard Diffing

    func testGateEvaluatorPassesWhenAtOrAboveBaselineAndFailsOnRegression() {
        let baseline = MarkdownEvalBaseline(
            defaultMaxRegression: 0.05,
            docsCorpusMinPassRate: 1.0,
            categories: [
                "ATX headings": MarkdownCategoryBaseline(
                    suite: "commonmark",
                    minPassRate: 0.4,
                    baselinePassRate: 0.5,
                    maxRegression: 0.05
                ),
                "GFM Strikethrough": MarkdownCategoryBaseline(
                    suite: "gfm",
                    minPassRate: 1.0,
                    baselinePassRate: 1.0,
                    maxRegression: 0.0
                )
            ]
        )

        let passingSummaries = [
            MarkdownCategorySummary(
                category: "ATX headings",
                suite: "commonmark",
                passedCases: 9,
                totalCases: 18,
                baselinePassRate: 0.5,
                minPassRate: 0.4
            ),
            MarkdownCategorySummary(
                category: "GFM Strikethrough",
                suite: "gfm",
                passedCases: 2,
                totalCases: 2,
                baselinePassRate: 1.0,
                minPassRate: 1.0
            )
        ]
        let passingDocs = MarkdownDocsCorpusSummary(files: [
            MarkdownDocOutcome(relativePath: "README.md", lineCount: 20, passed: true, elapsedMs: 1.2)
        ])

        let passVerdict = MarkdownEvalGateEvaluator.evaluate(
            categories: passingSummaries,
            docsCorpus: passingDocs,
            baseline: baseline
        )
        XCTAssertTrue(passVerdict.passed)
        XCTAssertTrue(passVerdict.failures.isEmpty)

        // Drop ATX headings from 50% to 40% (10% drop > 5% maxRegression) and fail a doc.
        let regressedSummaries = [
            MarkdownCategorySummary(
                category: "ATX headings",
                suite: "commonmark",
                passedCases: 7,
                totalCases: 18,
                baselinePassRate: 0.5,
                minPassRate: 0.4
            ),
            MarkdownCategorySummary(
                category: "GFM Strikethrough",
                suite: "gfm",
                passedCases: 1,
                totalCases: 2,
                baselinePassRate: 1.0,
                minPassRate: 1.0
            )
        ]
        let failingDocs = MarkdownDocsCorpusSummary(files: [
            MarkdownDocOutcome(
                relativePath: "BROKEN.md",
                lineCount: 10,
                passed: false,
                elapsedMs: 0.5,
                failureReason: "compilePreview plainText diverged from compile"
            )
        ])

        let failVerdict = MarkdownEvalGateEvaluator.evaluate(
            categories: regressedSummaries,
            docsCorpus: failingDocs,
            baseline: baseline
        )
        XCTAssertFalse(failVerdict.passed)
        XCTAssertTrue(failVerdict.failures.contains { $0.category == "ATX headings" })
        XCTAssertTrue(failVerdict.failures.contains { $0.category == "GFM Strikethrough" })
        XCTAssertTrue(failVerdict.failures.contains { $0.category == "docs_corpus" })
    }

    func testBaselineValidationRejectsInvalidSchemaOrBounds() throws {
        let badSchema = MarkdownEvalBaseline(schemaVersion: 3, categories: [:])
        XCTAssertThrowsError(try badSchema.validate())

        let validV2 = MarkdownEvalBaseline(
            schemaVersion: 2,
            policyExclusions: MarkdownEvalBaseline.defaultPolicyExclusions,
            categories: [:]
        )
        try validV2.validate()

        let missingCategory = MarkdownEvalBaseline(
            schemaVersion: 2,
            policyExclusions: [
                MarkdownPolicyExclusion(id: "bad.cat", kind: .category, category: nil, reason: "Missing category")
            ],
            categories: [:]
        )
        XCTAssertThrowsError(try missingCategory.validate())

        let badBounds = MarkdownEvalBaseline(
            categories: [
                "Paragraphs": MarkdownCategoryBaseline(suite: "commonmark", minPassRate: 1.5, baselinePassRate: 0.5)
            ]
        )
        XCTAssertThrowsError(try badBounds.validate())
    }

    func testPolicyAdjustedCommonMarkExcludesSecurityRulesAndMermaidWebViewGateFailsOnError() throws {
        let specCases = [
            CommonMarkSpecCase(
                markdown: "# Hello",
                html: "<h1>Hello</h1>\n",
                example: 1,
                startLine: 1,
                endLine: 2,
                section: "ATX headings"
            ),
            CommonMarkSpecCase(
                markdown: "<div>raw</div>",
                html: "<div>raw</div>\n",
                example: 2,
                startLine: 3,
                endLine: 4,
                section: "HTML blocks"
            ),
            CommonMarkSpecCase(
                markdown: "[rel](/relative)",
                html: "<p><a href=\"/relative\">rel</a></p>\n",
                example: 3,
                startLine: 5,
                endLine: 6,
                section: "Links"
            )
        ]

        let baseline = MarkdownEvalBaseline(
            schemaVersion: 2,
            policyExclusions: MarkdownEvalBaseline.defaultPolicyExclusions,
            categories: [:]
        )

        let failingWebView = MarkdownMermaidWebViewSummary(diagrams: [
            MarkdownMermaidDiagramOutcome(
                id: "mermaid.flowchart",
                title: "Flowchart",
                expectedFallback: false,
                passed: true,
                renderedSVG: true,
                renderedFallback: false,
                domPurifyClean: true,
                renderLatencyMs: 12.5
            ),
            MarkdownMermaidDiagramOutcome(
                id: "mermaid.er",
                title: "ER",
                expectedFallback: false,
                passed: false,
                renderedSVG: false,
                renderedFallback: true,
                domPurifyClean: true,
                renderLatencyMs: 8.2,
                detail: "Expected 1 non-empty Mermaid SVG, found 0"
            )
        ])

        let scorecard = MarkdownEvalRunner.run(
            commonMarkCases: specCases,
            gfmCases: [],
            mermaidCases: [],
            baseline: baseline,
            mermaidWebView: failingWebView
        )

        let cm = try XCTUnwrap(scorecard.commonMark)
        XCTAssertEqual(cm.rawTotalCases, 3)
        XCTAssertEqual(cm.rawPassedCases, 1)
        XCTAssertEqual(cm.excludedCases, 2)
        XCTAssertEqual(cm.policyAdjustedTotalCases, 1)
        XCTAssertEqual(cm.policyAdjustedPassedCases, 1)
        XCTAssertEqual(cm.policyAdjustedPassRate, 1.0, accuracy: 1e-9)

        XCTAssertFalse(scorecard.gate.passed)
        XCTAssertTrue(scorecard.gate.failures.contains { $0.category == "mermaid_webview.mermaid.er" })

        let rendered = MarkdownEvalScorecardMarkdown.render(scorecard)
        XCTAssertTrue(rendered.contains("CommonMark Policy-Adjusted:"))
        XCTAssertTrue(rendered.contains("Mermaid WKWebView Verification"))
        XCTAssertTrue(rendered.contains("Policy Exclusions"))
    }

    // MARK: - Runner, Docs Corpus, Scorecard JSON & Markdown

    func testRunnerEvaluatesCasesAndDocsCorpusAndRendersScorecard() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("md-eval-docs-\(UUID().uuidString)", isDirectory: true)
        let nestedDir = dir.appendingPathComponent("releases", isDirectory: true)
        try FileManager.default.createDirectory(at: nestedDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        try "# Guide\n\nHello **world** with `code`.\n".write(
            to: dir.appendingPathComponent("GUIDE.md"),
            atomically: true,
            encoding: .utf8
        )
        try "## v1.0\n\n- Shipped *feature*\n- Verified [link](https://example.com)\n".write(
            to: nestedDir.appendingPathComponent("v1.0.md"),
            atomically: true,
            encoding: .utf8
        )

        let docsFiles = try MarkdownEvalCorpus.discoverDocsFiles(in: dir)
        XCTAssertEqual(docsFiles.map(\.relativePath), ["GUIDE.md", "releases/v1.0.md"])

        let specCases = [
            CommonMarkSpecCase(
                markdown: "# Hello",
                html: "<h1>Hello</h1>\n",
                example: 1,
                startLine: 1,
                endLine: 2,
                section: "ATX headings"
            )
        ]
        let gfmCases = [
            MarkdownExtensionCase(
                id: "gfm.strike",
                category: "GFM Strikethrough",
                title: "Strikethrough",
                markdown: "~~gone~~",
                expectedHTML: "<p><del>gone</del></p>"
            )
        ]

        let baseline = MarkdownEvalBaseline(
            categories: [
                "ATX headings": MarkdownCategoryBaseline(suite: "commonmark", minPassRate: 1.0, baselinePassRate: 1.0),
                "GFM Strikethrough": MarkdownCategoryBaseline(suite: "gfm", minPassRate: 1.0, baselinePassRate: 1.0)
            ]
        )

        let scorecard = MarkdownEvalRunner.run(
            commonMarkCases: specCases,
            gfmCases: gfmCases,
            mermaidCases: [],
            docsFiles: docsFiles,
            baseline: baseline
        )

        XCTAssertTrue(scorecard.gate.passed)
        XCTAssertEqual(scorecard.overall.totalCases, 2)
        XCTAssertEqual(scorecard.overall.passedCases, 2)
        XCTAssertEqual(scorecard.docsCorpus?.totalFiles, 2)
        XCTAssertEqual(scorecard.docsCorpus?.passedFiles, 2)

        // JSON round-trip
        let jsonData = try scorecard.encodeJSON()
        let decoded = try JSONDecoder().decode(MarkdownEvalScorecard.self, from: jsonData)
        XCTAssertEqual(decoded, scorecard)

        // Baseline snapshot generation
        let snapshot = scorecard.makeBaselineSnapshot()
        try snapshot.validate()
        XCTAssertEqual(snapshot.categories["ATX headings"]?.baselinePassRate, 1.0)

        // Markdown rendering
        let markdown = MarkdownEvalScorecardMarkdown.render(scorecard)
        XCTAssertTrue(markdown.contains("# DevType Markdown Conformance Scorecard (PASS)"))
        XCTAssertTrue(markdown.contains("ATX headings"))
        XCTAssertTrue(markdown.contains("GFM Strikethrough"))
        XCTAssertTrue(markdown.contains("Docs Corpus:"))
    }

    func testHTMLNormalizationCollapsesInterTagNewlines() {
        let a = "<ul>\n<li>one</li>\n<li>two</li>\n</ul>\n"
        let b = "<ul><li>one</li><li>two</li></ul>"
        XCTAssertEqual(MarkdownEvalRunner.normalizeHTML(a), b)
    }

    // MARK: - CLI Options

    func testCLIOptionsParsesFlagsAndRejectsUnknownArguments() throws {
        let parsed = try MarkdownEvalCLIOptions.parse([
            "--baseline", "Eval/markdown-baseline.json",
            "--docs-dir", "docs",
            "--json-out", "/tmp/report.json",
            "--markdown-out", "/tmp/report.md",
            "--category", "ATX headings",
            "--write-baseline", "/tmp/base.json",
            "--verify-mermaid-webview"
        ])
        XCTAssertEqual(parsed.baselinePath, "Eval/markdown-baseline.json")
        XCTAssertEqual(parsed.docsDirectoryPath, "docs")
        XCTAssertEqual(parsed.jsonOutPath, "/tmp/report.json")
        XCTAssertEqual(parsed.markdownOutPath, "/tmp/report.md")
        XCTAssertEqual(parsed.categoryFilter, "ATX headings")
        XCTAssertEqual(parsed.writeBaselinePath, "/tmp/base.json")
        XCTAssertTrue(parsed.verifyMermaidWebView)
        XCTAssertFalse(parsed.showHelp)

        let help = try MarkdownEvalCLIOptions.parse(["--help"])
        XCTAssertTrue(help.showHelp)

        let multiDocs = try MarkdownEvalCLIOptions.parse([
            "--docs-dir", "docs",
            "--docs-dir", "Eval/external-docs"
        ])
        XCTAssertEqual(multiDocs.docsDirectoryPaths, ["docs", "Eval/external-docs"])
        XCTAssertEqual(multiDocs.docsDirectoryPath, "docs")

        XCTAssertThrowsError(try MarkdownEvalCLIOptions.parse(["--unknown"]))
        XCTAssertThrowsError(try MarkdownEvalCLIOptions.parse(["--baseline"]))
    }

    func testDiscoverDocsFilesAcrossMultipleDirectoriesPrefixesCorpusLabels() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("md-eval-multi-\(UUID().uuidString)", isDirectory: true)
        let docsDir = root.appendingPathComponent("docs", isDirectory: true)
        let externalDir = root.appendingPathComponent("external-docs", isDirectory: true)
        try FileManager.default.createDirectory(at: docsDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: externalDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        try "# Internal\n".write(
            to: docsDir.appendingPathComponent("README.md"),
            atomically: true,
            encoding: .utf8
        )
        try "# External\n".write(
            to: externalDir.appendingPathComponent("README.md"),
            atomically: true,
            encoding: .utf8
        )

        let combined = try MarkdownEvalCorpus.discoverDocsFiles(in: [docsDir, externalDir])
        XCTAssertEqual(combined.map(\.relativePath), ["docs/README.md", "external-docs/README.md"])
    }

    func testDocsMermaidVerifierAndEmptyWebViewSummaryFailGate() {
        let docWithMermaid = MarkdownDocsFile(
            relativePath: "docs/ARCHITECTURE.md",
            content: "# Architecture\n\n```mermaid\nflowchart TD\n    A --> B\n```\n"
        )
        let docWithoutMermaid = MarkdownDocsFile(
            relativePath: "docs/PLAIN.md",
            content: "# Plain\n\nJust text.\n"
        )

        var verifiedPaths: [String] = []
        var verifiedCounts: [Int] = []
        let failingScorecard = MarkdownEvalRunner.run(
            commonMarkCases: [],
            gfmCases: [],
            mermaidCases: [],
            docsFiles: [docWithMermaid, docWithoutMermaid],
            baseline: MarkdownEvalBaseline(docsCorpusMinPassRate: 1.0, categories: [:]),
            docsMermaidVerifier: { file, html, blockCount in
                verifiedPaths.append(file.relativePath)
                verifiedCounts.append(blockCount)
                XCTAssertTrue(html.contains(#"<pre><code class="language-mermaid">"#))
                return ["Unexpected .mermaid-fallback in doc (1)"]
            }
        )

        XCTAssertEqual(verifiedPaths, ["docs/ARCHITECTURE.md"])
        XCTAssertEqual(verifiedCounts, [1])
        XCTAssertEqual(failingScorecard.docsCorpus?.totalFiles, 2)
        XCTAssertEqual(failingScorecard.docsCorpus?.passedFiles, 1)
        XCTAssertFalse(failingScorecard.gate.passed)
        XCTAssertTrue(failingScorecard.gate.failures.contains { $0.category == "docs_corpus" })

        let emptyWebViewVerdict = MarkdownEvalGateEvaluator.evaluate(
            categories: [],
            docsCorpus: nil,
            baseline: MarkdownEvalBaseline(categories: [:]),
            mermaidWebView: MarkdownMermaidWebViewSummary(diagrams: [])
        )
        XCTAssertFalse(emptyWebViewVerdict.passed)
        XCTAssertTrue(emptyWebViewVerdict.failures.contains { $0.category == "mermaid_webview" })
    }

    func testBundledGFMSpecLoads24CasesAcross5ExtensionSections() throws {
        let cases = try MarkdownEvalCorpus.loadBundledGFMSpec()
        XCTAssertEqual(cases.count, 24)
        let sections = Set(cases.map(\.section))
        XCTAssertEqual(sections, [
            "Tables (extension)",
            "Task list items (extension)",
            "Strikethrough (extension)",
            "Autolinks (extension)",
            "Disallowed Raw HTML (extension)"
        ])
    }

    func testRunnerEvaluatesGFMSpecAndCommonMarkSoftBreaksViaPreviewHTML() throws {
        let commonMarkCases = try MarkdownEvalCorpus.loadBundledCommonMarkSpec()
        let gfmSpecCases = try MarkdownEvalCorpus.loadBundledGFMSpec()
        let gfmFixtures = try MarkdownEvalCorpus.loadBundledGFMFixtures()
        let baseline = MarkdownEvalBaseline(
            schemaVersion: 2,
            policyExclusions: MarkdownEvalBaseline.defaultPolicyExclusions,
            categories: [:]
        )

        let scorecard = MarkdownEvalRunner.run(
            commonMarkCases: commonMarkCases.filter { $0.section == "Soft line breaks" },
            gfmSpecCases: gfmSpecCases,
            gfmCases: gfmFixtures.cases,
            mermaidCases: [],
            baseline: baseline
        )

        let softBreaks = try XCTUnwrap(scorecard.categories.first { $0.category == "Soft line breaks" })
        XCTAssertEqual(softBreaks.passRate, 1.0, accuracy: 1e-9)

        let gfmAutolinksFixture = try XCTUnwrap(scorecard.categories.first { $0.category == "GFM Autolinks" })
        XCTAssertEqual(gfmAutolinksFixture.passRate, 1.0, accuracy: 1e-9)

        let gfmSummary = try XCTUnwrap(scorecard.gfmSpec)
        XCTAssertEqual(scorecard.gfmSpecVersion, MarkdownEvalCorpus.gfmSpecVersion)
        XCTAssertEqual(gfmSummary.rawTotalCases, 24)
        XCTAssertEqual(gfmSummary.excludedCases, 2)
        XCTAssertEqual(gfmSummary.policyAdjustedTotalCases, 22)
        XCTAssertEqual(gfmSummary.policyAdjustedPassedCases, 22)
        XCTAssertEqual(gfmSummary.policyAdjustedPassRate, 1.0, accuracy: 1e-9)

        let rendered = MarkdownEvalScorecardMarkdown.render(scorecard)
        XCTAssertTrue(rendered.contains("GFM Spec Version:"))
        XCTAssertTrue(rendered.contains("GFM Spec Policy-Adjusted:"))
    }
}
