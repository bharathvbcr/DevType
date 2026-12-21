import AppKit
import BenchmarkTestSupport
import Foundation
import SourceTreeTestSupport
import WebKit
import XCTest
@testable import DevTypeAppCore
@testable import ExpanderEngine

/// Benchmarks `MarkdownRichTextCompiler` for single-document compilation, large-document preview,
/// HTML preview compilation, full repository documentation corpus (`docs/**/*.md`) compilation,
/// and sandboxed `WKWebView` + Mermaid diagram rendering.
///
/// - Tier 1 tests run on every CI build without `DEVTYPE_BENCH`.
/// - Tier 2 tests require `DEVTYPE_BENCH=1` and emit `DEVTYPE_BENCH_RESULT` JSON metrics consumed
///   by `Scripts/run-benchmarks.sh` and `Scripts/check-benchmark-baseline.py`.
final class MarkdownCompilerBenchmarkTests: XCTestCase {
    private enum Ceiling {
        static let singleDocCompileMs: Double = 25
        static let largeDocPreviewMs: Double = 250
        static let largeDocPreviewHTMLMs: Double = 250
        static let docsCorpusPreviewMs: Double = 2_000
        static let docsCorpusPreviewHTMLMs: Double = 2_000
        static let webViewMermaidPreviewRenderMs: Double = 2_000
    }

    private static let singleDocSample = """
    # Weekly Release Summary

    Hi **engineering**, here is the *latest* update for `DevType` with ~~deprecated~~ notes removed and a link to [the roadmap](https://example.com/roadmap).

    ## Completed Work

    - Shipped the **sandboxed** Markdown preview for `SnippetEditorController`
    - Added *CommonMark 0.31.2* and *GFM* conformance tracking in CI
    - Verified [pasteboard delivery](https://example.com/pasteboard) stays byte-identical

    ## Next Steps

    1. Track section-by-section **conformance** deltas on every pull request
    2. Measure `MarkdownRichTextCompiler` throughput across all repository docs
    3. Expand *block-level* support without regressing typing latency

    > Performance and conformance should be measured continuously on real documents.
    """

    private static let mermaidPreviewSample = """
    # Architecture Overview

    | Stage | Owner | Mode |
    | :--- | :--- | ---: |
    | Parse | `swift-markdown` | Offline |
    | Sanitize | `DOMPurify` | Strict |
    | Render | `Mermaid` | SVG |

    ```mermaid
    graph TD
        A[Markdown Source] --> B[compilePreviewHTML]
        B --> C[DOMPurify Sanitize]
        C --> D[Mermaid SVG Render]
        D --> E[WKWebView Ready]
    ```

    Verified **offline** preview pipeline with `devtype-preview://` isolation.
    """

    private static func makeLargeDocument(sectionCount: Int) -> String {
        var sections: [String] = []
        sections.reserveCapacity(sectionCount)
        for idx in 0..<sectionCount {
            let marker = "Standard **paragraph** with `inline` code"
            sections.append("""
            ## Section \(idx + 1)

            \(marker) and a [reference link](https://example.com/section/\(idx + 1)) plus *emphasis* and ~~old~~ text.

            - Bullet one for section \(idx + 1)
            - Bullet two with **bold** details
            """)
        }
        return sections.joined(separator: "\n\n")
    }

    private static func loadDocsCorpus() throws -> [String] {
        let docsRoot = SourceTree.root.appendingPathComponent("docs", isDirectory: true)
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: docsRoot,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }
        var urls: [URL] = []
        for case let url as URL in enumerator where url.pathExtension.lowercased() == "md" {
            urls.append(url)
        }
        urls.sort { $0.path < $1.path }
        return try urls.map { try String(contentsOf: $0, encoding: .utf8) }
    }

    @MainActor
    private func waitForPreviewReady(
        in webView: WKWebView,
        timeout: TimeInterval = 10.0
    ) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            var state: String?
            var completed = false
            webView.evaluateJavaScript("document.documentElement.dataset.renderState || ''") { result, _ in
                state = result as? String
                completed = true
            }
            while !completed && Date() < deadline {
                RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.002))
            }
            if state == "ready" {
                return true
            }
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.005))
        }
        return false
    }

    @MainActor
    private func evaluateJSString(_ script: String, in webView: WKWebView, timeout: TimeInterval = 5.0) -> String? {
        let deadline = Date().addingTimeInterval(timeout)
        var value: String?
        var completed = false
        webView.evaluateJavaScript(script) { result, _ in
            value = result as? String
            completed = true
        }
        while !completed && Date() < deadline {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.002))
        }
        return value
    }

    // MARK: - Tier 1: Always-on algorithmic checks

    func testAlgorithmicCompilePreviewScalesSubQuadratically() {
        let base = Self.makeLargeDocument(sectionCount: 25)
        let scaled = Self.makeLargeDocument(sectionCount: 100)
        let growth = BenchmarkGate.growthMinimums(rounds: 5, base: base, scaled: scaled) { doc in
            _ = MarkdownRichTextCompiler.compilePreview(doc)
        }
        let ratio = growth.scaled / growth.base
        XCTAssertLessThan(
            ratio,
            10.0,
            "4x document size must scale sub-quadratically for compilePreview (\(growth.base)s -> \(growth.scaled)s, ratio \(ratio)x)"
        )
    }

    func testAlgorithmicCompilePreviewHTMLScalesSubQuadratically() {
        let base = Self.makeLargeDocument(sectionCount: 25)
        let scaled = Self.makeLargeDocument(sectionCount: 100)
        let growth = BenchmarkGate.growthMinimums(rounds: 5, base: base, scaled: scaled) { doc in
            _ = MarkdownRichTextCompiler.compilePreviewHTML(doc)
        }
        let ratio = growth.scaled / growth.base
        XCTAssertLessThan(
            ratio,
            10.0,
            "4x document size must scale sub-quadratically for compilePreviewHTML (\(growth.base)s -> \(growth.scaled)s, ratio \(ratio)x)"
        )
    }

    // MARK: - Tier 2: Release benchmark gate (DEVTYPE_BENCH=1)

    func testBenchSingleDocumentCompile() throws {
        try BenchmarkGate.requireBenchMode()
        BenchmarkGate.assertWithin(
            "Markdown single-doc full compile (HTML+RTF+map)",
            metricID: "markdown.single_doc_compile",
            suite: "MarkdownCompilerBenchmarkTests",
            ceilingMs: Ceiling.singleDocCompileMs,
            warmup: 1,
            runs: 5
        ) {
            let output = MarkdownRichTextCompiler.compile(Self.singleDocSample)
            XCTAssertFalse(output.html.isEmpty)
            XCTAssertFalse(output.rtf.isEmpty)
        }
    }

    func testBenchLargeDocumentPreview() throws {
        try BenchmarkGate.requireBenchMode()
        let largeDoc = Self.makeLargeDocument(sectionCount: 150)
        BenchmarkGate.assertWithin(
            "Markdown large-doc preview (~1000 lines)",
            metricID: "markdown.large_doc_preview",
            suite: "MarkdownCompilerBenchmarkTests",
            ceilingMs: Ceiling.largeDocPreviewMs,
            warmup: 1,
            runs: 5
        ) {
            let preview = MarkdownRichTextCompiler.compilePreview(largeDoc)
            XCTAssertFalse(preview.plainText.isEmpty)
        }
    }

    func testBenchLargeDocumentPreviewHTML() throws {
        try BenchmarkGate.requireBenchMode()
        let largeDoc = Self.makeLargeDocument(sectionCount: 150)
        BenchmarkGate.assertWithin(
            "Markdown large-doc preview HTML (~1000 lines)",
            metricID: "markdown.large_doc_preview_html",
            suite: "MarkdownCompilerBenchmarkTests",
            ceilingMs: Ceiling.largeDocPreviewHTMLMs,
            warmup: 1,
            runs: 5
        ) {
            let preview = MarkdownRichTextCompiler.compilePreviewHTML(largeDoc)
            XCTAssertFalse(preview.html.isEmpty)
            XCTAssertFalse(preview.plainText.isEmpty)
        }
    }

    func testBenchDocsCorpusPreview() throws {
        try BenchmarkGate.requireBenchMode()
        let docs = try Self.loadDocsCorpus()
        XCTAssertGreaterThanOrEqual(docs.count, 40, "Expected all repository docs/**/*.md files")
        BenchmarkGate.assertWithin(
            "Markdown full docs corpus preview (\(docs.count) files)",
            metricID: "markdown.docs_corpus_preview_41",
            suite: "MarkdownCompilerBenchmarkTests",
            ceilingMs: Ceiling.docsCorpusPreviewMs,
            warmup: 1,
            runs: 3
        ) {
            var totalChars = 0
            for doc in docs {
                totalChars += MarkdownRichTextCompiler.compilePreview(doc).plainText.count
            }
            XCTAssertGreaterThan(totalChars, 0)
        }
    }

    func testBenchDocsCorpusPreviewHTML() throws {
        try BenchmarkGate.requireBenchMode()
        let docs = try Self.loadDocsCorpus()
        XCTAssertGreaterThanOrEqual(docs.count, 40, "Expected all repository docs/**/*.md files")
        BenchmarkGate.assertWithin(
            "Markdown full docs corpus preview HTML (\(docs.count) files)",
            metricID: "markdown.docs_corpus_preview_html_42",
            suite: "MarkdownCompilerBenchmarkTests",
            ceilingMs: Ceiling.docsCorpusPreviewHTMLMs,
            warmup: 1,
            runs: 3
        ) {
            var totalHTMLChars = 0
            for doc in docs {
                let preview = MarkdownRichTextCompiler.compilePreviewHTML(doc)
                totalHTMLChars += preview.html.count
            }
            XCTAssertGreaterThan(totalHTMLChars, 0)
        }
    }

    @MainActor
    func testBenchWebViewMermaidPreviewRender() throws {
        try BenchmarkGate.requireBenchMode()
        _ = NSApplication.shared

        let controller = MarkdownPreviewWebController()
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 480, height: 360),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        // A programmatic NSWindow defaults to isReleasedWhenClosed = true: close() would release
        // it once more than ARC expects, and the test's autorelease pool pop then crashes.
        window.isReleasedWhenClosed = false
        controller.containerView.isHidden = false
        controller.containerView.frame = NSRect(x: 0, y: 0, width: 480, height: 360)
        window.contentView = controller.containerView
        defer {
            controller.tearDown()
            window.close()
        }

        let preview = MarkdownRichTextCompiler.compilePreviewHTML(Self.mermaidPreviewSample)
        XCTAssertFalse(preview.html.isEmpty)

        BenchmarkGate.assertWithin(
            "Markdown WKWebView + Mermaid preview render",
            metricID: "markdown.webview_mermaid_preview_render",
            suite: "MarkdownCompilerBenchmarkTests",
            ceilingMs: Ceiling.webViewMermaidPreviewRenderMs,
            warmup: 1,
            runs: 3
        ) {
            MainActor.assumeIsolated {
                controller.update(
                    html: preview.html,
                    plainText: preview.plainText,
                    isDarkMode: true,
                    fontSize: 13
                )
                guard let webView = controller.webView else {
                    XCTFail("Expected MarkdownPreviewWebController to materialize WKWebView")
                    return
                }
                XCTAssertTrue(
                    self.waitForPreviewReady(in: webView),
                    "Timed out waiting for WKWebView markdown preview renderState == 'ready'"
                )
            }
        }

        let webView = try XCTUnwrap(controller.webView)
        let renderedCount = evaluateJSString(
            "document.documentElement.dataset.mermaidRenderedCount || '0'",
            in: webView
        )
        let errorCount = evaluateJSString(
            "document.documentElement.dataset.mermaidErrorCount || ''",
            in: webView
        )
        XCTAssertEqual(renderedCount, "1")
        XCTAssertEqual(errorCount, "0")
    }
}
