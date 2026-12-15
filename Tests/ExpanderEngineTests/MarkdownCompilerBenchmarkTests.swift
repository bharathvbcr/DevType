import AppKit
import BenchmarkTestSupport
import Foundation
import SourceTreeTestSupport
import XCTest
@testable import ExpanderEngine

/// Benchmarks `MarkdownRichTextCompiler` for single-document compilation, large-document preview,
/// and full repository documentation corpus (`docs/**/*.md`) compilation.
///
/// - Tier 1 tests run on every CI build without `DEVTYPE_BENCH`.
/// - Tier 2 tests require `DEVTYPE_BENCH=1` and emit `DEVTYPE_BENCH_RESULT` JSON metrics consumed
///   by `Scripts/run-benchmarks.sh` and `Scripts/check-benchmark-baseline.py`.
final class MarkdownCompilerBenchmarkTests: XCTestCase {
    private enum Ceiling {
        static let singleDocCompileMs: Double = 25
        static let largeDocPreviewMs: Double = 250
        static let docsCorpusPreviewMs: Double = 2_000
    }

    private static let singleDocSample = """
    # Weekly Release Summary

    Hi **engineering**, here is the *latest* update for `DevType` with ~~deprecated~~ notes removed and a link to [the roadmap](https://example.com/roadmap).

    ## Completed Work

    - Shipped **incremental** Markdown preview patching for `SnippetEditorController`
    - Added *CommonMark 0.31.2* and *GFM* conformance tracking in CI
    - Verified [pasteboard delivery](https://example.com/pasteboard) stays byte-identical

    ## Next Steps

    1. Track section-by-section **conformance** deltas on every pull request
    2. Measure `MarkdownRichTextCompiler` throughput across all repository docs
    3. Expand *block-level* support without regressing typing latency

    > Performance and conformance should be measured continuously on real documents.
    """

    private static func makeLargeDocument(sectionCount: Int, editedSection: Int? = nil) -> String {
        var sections: [String] = []
        sections.reserveCapacity(sectionCount)
        for idx in 0..<sectionCount {
            let marker = (editedSection == idx) ? "EDITED **paragraph** with `updated` token" : "Standard **paragraph** with `inline` code"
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

    // MARK: - Tier 1: Always-on algorithmic checks

    func testAlgorithmicIncrementalRenderBeatsFullRenderOnSingleBlockEdit() {
        let original = Self.makeLargeDocument(sectionCount: 150)
        let edited = Self.makeLargeDocument(sectionCount: 150, editedSection: 75)
        let oldBlocks = MarkdownRichTextCompiler.parseBlockIRs(original)
        let newBlocks = MarkdownRichTextCompiler.parseBlockIRs(edited)
        let patch = MarkdownBlockDiffer.diff(oldBlocks: oldBlocks, newBlocks: newBlocks)
        XCTAssertEqual(patch.replacementBlocks.count, 1)

        let bodyFont = NSFont.systemFont(ofSize: 13)
        let textColor = NSColor.labelColor
        let pair = BenchmarkGate.interleavedThreadCPU(warmup: 1, rounds: 5, {
            _ = MarkdownRichTextCompiler.renderAttributedString(
                for: patch.replacementBlocks,
                baseFont: bodyFont,
                textColor: textColor
            )
        }, {
            _ = MarkdownRichTextCompiler.renderAttributedString(
                for: newBlocks,
                baseFont: bodyFont,
                textColor: textColor
            )
        })
        XCTAssertLessThan(
            pair.a,
            pair.b,
            "Incremental block render (\(pair.a) ms) must beat full document render (\(pair.b) ms)"
        )
    }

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
}
