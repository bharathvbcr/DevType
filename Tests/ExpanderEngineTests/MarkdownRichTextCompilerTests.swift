import AppKit
import BenchmarkTestSupport
import XCTest
@testable import ExpanderEngine

final class MarkdownRichTextCompilerTests: XCTestCase {

    // MARK: - SnippetModel storage & Codable

    func testSnippetModelCompilesMarkdownOnlyWhenTheFormatSaysMarkdown() {
        // isPlainText == false predates Markdown support and expanded as plain text; without an
        // explicit contentFormat it must keep doing so.
        let legacy = SnippetModel(
            title: "Legacy",
            triggerKeyword: ";old",
            replacementText: "**Bold** and `code`",
            isPlainText: false
        )
        XCTAssertEqual(legacy.effectiveContentFormat, .plainText)
        XCTAssertFalse(legacy.isMarkdownFormatted)

        let snippet = SnippetModel(
            title: "Formatted",
            triggerKeyword: ";fmt",
            replacementText: "**Bold** and `code`",
            isPlainText: false,
            contentFormat: .markdown
        )
        XCTAssertEqual(snippet.effectiveContentFormat, .markdown)
        XCTAssertTrue(snippet.isMarkdownFormatted)

        let plain = SnippetModel(
            title: "Plain",
            triggerKeyword: ";plain",
            replacementText: "**literal**",
            isPlainText: true
        )
        XCTAssertEqual(plain.effectiveContentFormat, .plainText)
        XCTAssertFalse(plain.isMarkdownFormatted)
    }

    func testSnippetModelJSONStaysPlainTextWithoutBinaryPayloads() throws {
        let snippet = SnippetModel(
            title: "Formatted",
            triggerKeyword: ";md",
            replacementText: "See [DevType](https://devtype.app) for **details**.",
            isPlainText: false,
            contentFormat: .markdown
        )
        let data = try JSONEncoder().encode(snippet)
        let json = try XCTUnwrap(String(data: data, encoding: .utf8))

        XCTAssertTrue(json.contains("\"isPlainText\":false"))
        XCTAssertTrue(json.contains("\"contentFormat\":\"markdown\""))
        XCTAssertTrue(json.contains("See [DevType](https:\\/\\/devtype.app) for **details**."))
        XCTAssertFalse(json.contains("{\\\\rtf"))

        let decoded = try JSONDecoder().decode(SnippetModel.self, from: data)
        XCTAssertEqual(decoded.isPlainText, false)
        XCTAssertEqual(decoded.contentFormat, .markdown)
        XCTAssertEqual(decoded.replacementText, snippet.replacementText)
        XCTAssertTrue(decoded.isMarkdownFormatted)
    }

    func testSnippetModelBackwardCompatDecodesMissingContentFormat() throws {
        let legacyJSON = """
        {
          "id": "11111111-1111-1111-1111-111111111111",
          "title": "Legacy Rich",
          "triggerKeyword": ";old",
          "replacementText": "*hello*",
          "isPlainText": false
        }
        """
        let decoded = try JSONDecoder().decode(SnippetModel.self, from: Data(legacyJSON.utf8))
        XCTAssertFalse(decoded.isPlainText)
        XCTAssertNil(decoded.contentFormat)
        // A library written before Markdown support keeps expanding exactly as it did.
        XCTAssertEqual(decoded.effectiveContentFormat, .plainText)
        XCTAssertFalse(decoded.isMarkdownFormatted)
    }

    // MARK: - MarkdownRichTextCompiler

    func testCompileInlineAndListFormattingProducesHTMLRTFAndCleanPlainText() throws {
        let markdown = """
        Hi **team**, check *this* `cmd` and [docs](https://example.com).

        - First **item**
        - Second item
        """
        let compiled = MarkdownRichTextCompiler.compile(markdown)

        // Clean plain text with zero raw Markdown symbols
        XCTAssertFalse(compiled.plainText.contains("**"))
        XCTAssertFalse(compiled.plainText.contains("`"))
        XCTAssertFalse(compiled.plainText.contains("[docs]"))
        XCTAssertTrue(compiled.plainText.contains("Hi team, check this cmd and docs."))
        XCTAssertTrue(compiled.plainText.contains("• First item"))
        XCTAssertTrue(compiled.plainText.contains("• Second item"))

        // HTML output
        let html = try XCTUnwrap(String(data: compiled.html, encoding: .utf8))
        XCTAssertTrue(html.contains("<strong>team</strong>"))
        XCTAssertTrue(html.contains("<em>this</em>"))
        XCTAssertTrue(html.contains("<code>cmd</code>"))
        XCTAssertTrue(html.contains("<a href=\"https://example.com\">docs</a>"))
        XCTAssertTrue(html.contains("<ul><li>First <strong>item</strong></li><li>Second item</li></ul>"))

        // RTF output parses cleanly back into NSAttributedString
        XCTAssertFalse(compiled.rtf.isEmpty)
        let rtfAttr = try XCTUnwrap(NSAttributedString(rtf: compiled.rtf, documentAttributes: nil))
        XCTAssertTrue(rtfAttr.string.contains("Hi team"))

        // Pasteboard representations include .html, .rtf, .string
        let types = compiled.pasteboardRepresentations.map(\.0)
        XCTAssertTrue(types.contains(.html))
        XCTAssertTrue(types.contains(.rtf))
        XCTAssertTrue(types.contains(.string))
    }

    func testMacroOutputsAreEscapedSoSpecialCharactersDoNotBreakMarkdown() throws {
        let expanded = MacroRenderer.expand(
            content: "**Hello** {{clipboard}}!",
            clipboardText: "*not italic* and [not link](https://evil.test)"
        )
        XCTAssertFalse(expanded.literalRanges.isEmpty)

        let compiled = MarkdownRichTextCompiler.compile(
            expanded.text,
            literalRanges: expanded.literalRanges
        )
        let html = try XCTUnwrap(String(data: compiled.html, encoding: .utf8))
        XCTAssertTrue(html.contains("<strong>Hello</strong>"))
        XCTAssertFalse(html.contains("<em>not italic</em>"))
        XCTAssertFalse(html.contains("<a href=\"https://evil.test\">"))
        XCTAssertTrue(compiled.plainText.contains("*not italic*"))
        XCTAssertTrue(compiled.plainText.contains("[not link](https://evil.test)"))
    }

    /// A substituted `|` cannot split a GFM table cell, and a substituted value starting a line
    /// cannot open a heading, quote or list.
    func testEscapedMacroLiteralsGuardTablePipesAndLineStartBlockPrefixes() throws {
        let pipeExpanded = MacroRenderer.expand(
            content: "| Key | Value |\n| --- | --- |\n| note | {{clipboard}} |",
            clipboardText: "left | right"
        )
        let pipeCompiled = MarkdownRichTextCompiler.compile(
            pipeExpanded.text,
            literalRanges: pipeExpanded.literalRanges
        )
        let pipeHTML = try XCTUnwrap(String(bytes: pipeCompiled.html, encoding: .utf8))
        XCTAssertTrue(pipeHTML.contains("<td>left | right</td>"), pipeHTML)
        XCTAssertEqual(pipeCompiled.plainText, "Key\tValue\nnote\tleft | right")

        let prefixExpanded = MacroRenderer.expand(
            content: "{{clipboard}}",
            clipboardText: "# Not Heading\n> Not Quote\n- Not List\n1. Not Ordered"
        )
        let prefixCompiled = MarkdownRichTextCompiler.compile(
            prefixExpanded.text,
            literalRanges: prefixExpanded.literalRanges
        )
        let prefixHTML = try XCTUnwrap(String(bytes: prefixCompiled.html, encoding: .utf8))
        XCTAssertFalse(prefixHTML.contains("<h1>"), prefixHTML)
        XCTAssertFalse(prefixHTML.contains("<blockquote>"), prefixHTML)
        XCTAssertFalse(prefixHTML.contains("<ul>"), prefixHTML)
        XCTAssertFalse(prefixHTML.contains("<ol>"), prefixHTML)
        XCTAssertTrue(prefixCompiled.plainText.contains("# Not Heading"))
        XCTAssertTrue(prefixCompiled.plainText.contains("> Not Quote"))
        XCTAssertTrue(prefixCompiled.plainText.contains("- Not List"))
        XCTAssertTrue(prefixCompiled.plainText.contains("1. Not Ordered"))
    }

    func testEscapedMacroLiteralsCannotOpenAngleAutolinksOrInlineHTML() throws {
        let expanded = MacroRenderer.expand(
            content: "See {{clipboard}} now",
            clipboardText: "<https://evil.example/x> and <b>bold</b>"
        )
        let compiled = MarkdownRichTextCompiler.compile(expanded.text, literalRanges: expanded.literalRanges)
        let html = try XCTUnwrap(String(bytes: compiled.html, encoding: .utf8))
        XCTAssertFalse(html.contains("<a "), html)
        XCTAssertFalse(html.contains("<b>"), html)
        XCTAssertEqual(compiled.plainText, "See <https://evil.example/x> and <b>bold</b> now")
        XCTAssertEqual(
            MarkdownRichTextCompiler.escapeMarkdownString("a|b<c"),
            "a\\|b\\<c"
        )
    }

    /// A bare URL or `www.` host in a substituted value is not autolinked, while the same
    /// value used as an authored link's destination keeps its exact characters.
    func testLiteralURLsAreNotAutolinkedButAuthoredLinkDestinationsSurvive() throws {
        let bare = MacroRenderer.expand(
            content: "See {{clipboard}} now",
            clipboardText: "https://evil.test/a_b or www.evil.test"
        )
        let bareCompiled = MarkdownRichTextCompiler.compile(bare.text, literalRanges: bare.literalRanges)
        let bareHTML = try XCTUnwrap(String(data: bareCompiled.html, encoding: .utf8))
        XCTAssertFalse(bareHTML.contains("<a "), bareHTML)
        XCTAssertEqual(bareCompiled.plainText, "See https://evil.test/a_b or www.evil.test now")

        let authored = MacroRenderer.expand(
            content: "[Open]({{clipboard}})",
            clipboardText: "https://example.test/a_b"
        )
        let authoredCompiled = MarkdownRichTextCompiler.compile(
            authored.text,
            literalRanges: authored.literalRanges
        )
        let authoredHTML = try XCTUnwrap(String(data: authoredCompiled.html, encoding: .utf8))
        XCTAssertTrue(authoredHTML.contains("<a href=\"https://example.test/a_b\">Open</a>"), authoredHTML)
    }

    func testCompilationLatencyUnder15Milliseconds() {
        let typical = """
        Thanks for reaching out, **Alex**!

        Here are the next steps:
        - Run `swift test` in your workspace
        - Review the [deployment guide](https://example.com/deploy)
        - Reply if *anything* looks off
        """
        // Warm up Foundation Markdown parser once
        _ = MarkdownRichTextCompiler.compile(typical)

        let start = CFAbsoluteTimeGetCurrent()
        let output = MarkdownRichTextCompiler.compile(typical)
        let elapsedMs = (CFAbsoluteTimeGetCurrent() - start) * 1_000.0

        XCTAssertFalse(output.html.isEmpty)
        XCTAssertFalse(output.rtf.isEmpty)
        XCTAssertLessThan(elapsedMs, 15.0, "Markdown compilation took \(elapsedMs)ms (limit 15ms)")
    }

    func testCompilePlainTextAndCompilePreviewMatchFullCompileAcrossBlocksAndLiterals() {
        let richMarkdown = """
        # Release **Notes**

        ## Highlights & *Fixes*

        ### Details

        Hi **team**, check *this* `cmd`, ~~old~~, and [docs](https://example.com).
        Second line in same paragraph.

        - Unordered **one**
        * Unordered `two`

        1. Ordered *first*
        2. Ordered [second](https://devtype.app)

        > Quoted **line** with `code`
        > Second quoted line
        """

        let customFont = NSFont.systemFont(ofSize: 14)
        let customColor = NSColor.labelColor

        let fullDefault = MarkdownRichTextCompiler.compile(richMarkdown)
        let previewDefault = MarkdownRichTextCompiler.compilePreview(richMarkdown)
        let plainDefault = MarkdownRichTextCompiler.compilePlainText(richMarkdown)

        XCTAssertEqual(plainDefault, fullDefault.plainText)
        XCTAssertEqual(previewDefault.plainText, fullDefault.plainText)
        XCTAssertEqual(previewDefault.attributedString, fullDefault.attributedString)

        let fullStyled = MarkdownRichTextCompiler.compile(
            richMarkdown,
            baseFont: customFont,
            textColor: customColor
        )
        let previewStyled = MarkdownRichTextCompiler.compilePreview(
            richMarkdown,
            baseFont: customFont,
            textColor: customColor
        )
        XCTAssertEqual(previewStyled.plainText, fullStyled.plainText)
        XCTAssertEqual(previewStyled.attributedString, fullStyled.attributedString)

        // CRLF line endings and empty/whitespace-only inputs stay identical.
        let crlf = "First **line**\r\n\r\n- Bullet `item`\r\n> Quote"
        let fullCRLF = MarkdownRichTextCompiler.compile(crlf)
        let previewCRLF = MarkdownRichTextCompiler.compilePreview(crlf)
        XCTAssertEqual(MarkdownRichTextCompiler.compilePlainText(crlf), fullCRLF.plainText)
        XCTAssertEqual(previewCRLF.plainText, fullCRLF.plainText)
        XCTAssertEqual(previewCRLF.attributedString, fullCRLF.attributedString)

        for blank in ["", "   \n\t  "] {
            let fullBlank = MarkdownRichTextCompiler.compile(blank)
            let previewBlank = MarkdownRichTextCompiler.compilePreview(blank)
            XCTAssertEqual(MarkdownRichTextCompiler.compilePlainText(blank), fullBlank.plainText)
            XCTAssertEqual(previewBlank.plainText, fullBlank.plainText)
            XCTAssertEqual(previewBlank.attributedString, fullBlank.attributedString)
        }

        // Escaped macro literals stay literal in both preview-only paths.
        let expanded = MacroRenderer.expand(
            content: "**Summary**: {{clipboard}}",
            clipboardText: "*literal* `raw` [not link](https://evil.test) www.evil.test"
        )
        let fullLiteral = MarkdownRichTextCompiler.compile(
            expanded.text,
            literalRanges: expanded.literalRanges,
            baseFont: customFont,
            textColor: customColor
        )
        let previewLiteral = MarkdownRichTextCompiler.compilePreview(
            expanded.text,
            literalRanges: expanded.literalRanges,
            baseFont: customFont,
            textColor: customColor
        )
        let plainLiteral = MarkdownRichTextCompiler.compilePlainText(
            expanded.text,
            literalRanges: expanded.literalRanges
        )
        XCTAssertEqual(plainLiteral, fullLiteral.plainText)
        XCTAssertEqual(previewLiteral.plainText, fullLiteral.plainText)
        XCTAssertEqual(previewLiteral.attributedString, fullLiteral.attributedString)
    }

    func testPreviewOnlyCompilationAvoidsFullSerializationOverhead() {
        let multiParagraph = """
        # Weekly Status Update

        Hi **engineering**, here is the *latest* summary for `DevType` with ~~legacy~~ notes removed and a link to [the roadmap](https://example.com/roadmap).

        ## Completed Work

        - Shipped **preview-only** Markdown compilation for `SnippetEditorController`
        - Eliminated redundant *HTML* and *RTF* export during typing
        - Verified [pasteboard delivery](https://example.com/pasteboard) stays identical

        ## Next Steps

        1. Measure latency across **multi-paragraph** snippets
        2. Monitor `AppKit` main-thread frame times during rapid typing
        3. Review *edge cases* for live macros and empty bodies

        > Performance fixes should preserve every formatting invariant while cutting unnecessary work.
        """

        // Warm up Foundation Markdown parser and AppKit font/RTF machinery once.
        let baseline = MarkdownRichTextCompiler.compile(multiParagraph)
        let previewSample = MarkdownRichTextCompiler.compilePreview(multiParagraph)
        let plainSample = MarkdownRichTextCompiler.compilePlainText(multiParagraph)

        XCTAssertEqual(plainSample, baseline.plainText)
        XCTAssertEqual(previewSample.plainText, baseline.plainText)
        XCTAssertEqual(previewSample.attributedString, baseline.attributedString)

        // Processor time, alternating, least of five: whatever else the machine does cannot decide it.
        func fourTimes(_ compile: () -> Void) { for _ in 0..<4 { compile() } }
        let full = { fourTimes { _ = MarkdownRichTextCompiler.compile(multiParagraph) } }
        let (previewElapsedMs, fullElapsedMs) = BenchmarkGate.interleavedThreadCPU(
            { fourTimes { _ = MarkdownRichTextCompiler.compilePreview(multiParagraph) } }, full
        )
        let (plainElapsedMs, fullElapsedMsBesidePlain) = BenchmarkGate.interleavedThreadCPU(
            { fourTimes { _ = MarkdownRichTextCompiler.compilePlainText(multiParagraph) } }, full
        )

        XCTAssertLessThan(
            previewElapsedMs,
            fullElapsedMs,
            "compilePreview (\(previewElapsedMs)ms) should be faster than full compile (\(fullElapsedMs)ms)"
        )
        XCTAssertLessThan(
            plainElapsedMs,
            fullElapsedMsBesidePlain,
            "compilePlainText (\(plainElapsedMs)ms) should be faster than full compile (\(fullElapsedMsBesidePlain)ms)"
        )
    }

    // MARK: - MarkdownSyntaxHelper

    func testMarkdownSyntaxHelperWrapsSelectedText() {
        let bold = MarkdownSyntaxHelper.apply(.bold, to: "Hello world", selectedRange: NSRange(location: 6, length: 5))
        XCTAssertEqual(bold.text, "Hello **world**")
        XCTAssertEqual(bold.selectedRange, NSRange(location: 8, length: 5))

        let italic = MarkdownSyntaxHelper.apply(.italic, to: "Hello world", selectedRange: NSRange(location: 0, length: 5))
        XCTAssertEqual(italic.text, "*Hello* world")
        XCTAssertEqual(italic.selectedRange, NSRange(location: 1, length: 5))

        let code = MarkdownSyntaxHelper.apply(.inlineCode, to: "run foo", selectedRange: NSRange(location: 4, length: 3))
        XCTAssertEqual(code.text, "run `foo`")
        XCTAssertEqual(code.selectedRange, NSRange(location: 5, length: 3))

        let link = MarkdownSyntaxHelper.apply(.link, to: "visit docs", selectedRange: NSRange(location: 6, length: 4))
        XCTAssertEqual(link.text, "visit [docs](https://)")
        XCTAssertEqual(link.selectedRange, NSRange(location: 13, length: 8))

        let list = MarkdownSyntaxHelper.apply(.list, to: "one\ntwo", selectedRange: NSRange(location: 0, length: 7))
        XCTAssertEqual(list.text, "- one\n- two")
    }

    // MARK: - Importers (Espanso & TextExpander)

    func testMarkdownImportConverterSimpleAndComplexHTML() {
        let simple = "<p>Hello <b>world</b> and <a href=\"https://example.com\">link</a></p><ul><li>One</li><li>Two</li></ul>"
        let md = MarkdownImportConverter.htmlToMarkdown(simple)
        XCTAssertNotNil(md)
        XCTAssertTrue(md?.contains("**world**") == true)
        XCTAssertTrue(md?.contains("[link](https://example.com)") == true)
        XCTAssertTrue(md?.contains("- One") == true)
        XCTAssertTrue(md?.contains("- Two") == true)

        XCTAssertNil(MarkdownImportConverter.htmlToMarkdown("<table><tr><td>complex</td></tr></table>"))
        XCTAssertNil(MarkdownImportConverter.htmlToMarkdown("<script>alert(1)</script>"))
    }

    func testEspansoImporterImportsMarkdownAndSimpleHTMLAsFormatted() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("espanso-md-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let file = dir.appendingPathComponent("formatted.yml")
        try """
        matches:
          - trigger: ":md"
            markdown: "Hello **world** with `code`"
          - trigger: ":simplehtml"
            html: "Visit <a href=\\"https://devtype.app\\">DevType</a> <strong>now</strong>"
          - trigger: ":complexhtml"
            html: "<table><tr><td>cell</td></tr></table>"
          - trigger: ":plain"
            replace: "Plain **literal**"
        """.write(to: file, atomically: true, encoding: .utf8)

        let result = try EspansoImporter.importFrom(file)
        let byTrigger = Dictionary(
            uniqueKeysWithValues: result.groups.flatMap(\.snippets).map { ($0.triggerKeyword, $0) }
        )

        let md = try XCTUnwrap(byTrigger[":md"])
        XCTAssertFalse(md.isPlainText)
        XCTAssertEqual(md.contentFormat, .markdown)
        XCTAssertEqual(md.replacementText, "Hello **world** with `code`")

        let html = try XCTUnwrap(byTrigger[":simplehtml"])
        XCTAssertFalse(html.isPlainText)
        XCTAssertEqual(html.contentFormat, .markdown)
        XCTAssertTrue(html.replacementText.contains("[DevType](https://devtype.app)"))
        XCTAssertTrue(html.replacementText.contains("**now**"))

        XCTAssertNil(byTrigger[":complexhtml"])
        XCTAssertEqual(result.skippedHtml, 1)

        let plain = try XCTUnwrap(byTrigger[":plain"])
        XCTAssertTrue(plain.isPlainText)
        XCTAssertEqual(plain.replacementText, "Plain **literal**")
    }

    func testTEImporterConvertsRichTextRTFToMarkdown() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("te-rtf-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let boldFont = NSFontManager.shared.convert(NSFont.systemFont(ofSize: 13), toHaveTrait: .boldFontMask)
        let attr = NSMutableAttributedString(string: "Hello ", attributes: [.font: NSFont.systemFont(ofSize: 13)])
        attr.append(NSAttributedString(string: "bold", attributes: [.font: boldFont]))
        let rtfData = try attr.data(
            from: NSRange(location: 0, length: attr.length),
            documentAttributes: [.documentType: NSAttributedString.DocumentType.rtf]
        )

        let plist: [String: Any] = [
            "name": "Rich Group",
            "uuidString": UUID().uuidString,
            "snippetPlists": [
                [
                    "abbreviation": ";terich",
                    "label": "TE Rich",
                    "plainText": "Hello bold",
                    "richText": rtfData,
                    "snippetType": 1,
                    "abbreviationMode": 0
                ]
            ]
        ]
        let plistData = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try plistData.write(to: dir.appendingPathComponent("group_1.xml"))

        let result = try TEImporter.importFolder(dir)
        let snippet = try XCTUnwrap(result.groups.first?.snippets.first)
        XCTAssertFalse(snippet.isPlainText)
        XCTAssertEqual(snippet.contentFormat, .markdown)
        XCTAssertTrue(snippet.replacementText.contains("**bold**"))
    }

    // MARK: - URI scheme allowlisting

    private func hasLinkAttribute(in attributed: NSAttributedString) -> Bool {
        var found = false
        attributed.enumerateAttribute(
            .link,
            in: NSRange(location: 0, length: attributed.length),
            options: []
        ) { value, _, stop in
            if value != nil {
                found = true
                stop.pointee = true
            }
        }
        return found
    }

    func testMarkdownLinkPolicyAllowsOnlySafeSchemes() throws {
        let allowed = [
            "https://example.com/path",
            "HTTPS://EXAMPLE.COM/path",
            "http://example.com",
            "HTTP://example.com",
            "mailto:user@example.com",
            "MAILTO:user@example.com"
        ]
        for raw in allowed {
            XCTAssertTrue(MarkdownLinkPolicy.isAllowed(raw), "Expected allowed string: \(raw)")
            let url = try XCTUnwrap(URL(string: raw))
            XCTAssertTrue(MarkdownLinkPolicy.isAllowed(url), "Expected allowed URL: \(raw)")
            XCTAssertTrue(MarkdownLinkPolicy.isAllowed(link: url))
            XCTAssertTrue(MarkdownLinkPolicy.isAllowed(link: raw))
        }

        let disallowed = [
            "file:///System/Applications/Calculator.app",
            "smb://server/share",
            "javascript:inert",
            "data:text/html,hi",
            "custom-marker:inert-test",
            "//example.com/scheme-relative",
            "/relative/path",
            "",
            "   "
        ]
        for raw in disallowed {
            XCTAssertFalse(MarkdownLinkPolicy.isAllowed(raw), "Expected blocked string: \(raw)")
            XCTAssertFalse(MarkdownLinkPolicy.isAllowed(link: raw))
            if let url = URL(string: raw) {
                XCTAssertFalse(MarkdownLinkPolicy.isAllowed(url), "Expected blocked URL: \(raw)")
                XCTAssertFalse(MarkdownLinkPolicy.isAllowed(link: url))
            }
        }
        XCTAssertFalse(MarkdownLinkPolicy.isAllowed(link: 42))
    }

    func testCompileBlocksDisallowedURISchemesAcrossHTMLRTFAndAttributedString() throws {
        let disallowedTargets = [
            "file:///System/Applications/Calculator.app",
            "smb://server/share",
            "javascript:inert",
            "data:text/html,hi",
            "custom-marker:inert-test",
            "//example.com/scheme-relative"
        ]
        for target in disallowedTargets {
            let compiled = MarkdownRichTextCompiler.compile("[Check](\(target))")
            XCTAssertEqual(compiled.plainText, "Check", "Unexpected plainText for \(target)")
            XCTAssertFalse(
                hasLinkAttribute(in: compiled.attributedString),
                "Expected no .link attribute for \(target)"
            )
            let html = try XCTUnwrap(String(data: compiled.html, encoding: .utf8))
            XCTAssertFalse(html.contains("<a href"), "Expected no <a> tag for \(target): \(html)")

            let rtfAttr = try XCTUnwrap(NSAttributedString(rtf: compiled.rtf, documentAttributes: nil))
            XCTAssertFalse(hasLinkAttribute(in: rtfAttr), "Expected no .link in RTF for \(target)")
        }

        let allowedTargets = [
            "https://example.com/docs",
            "http://example.com/docs",
            "mailto:user@example.com"
        ]
        for target in allowedTargets {
            let compiled = MarkdownRichTextCompiler.compile("[Check](\(target))")
            XCTAssertEqual(compiled.plainText, "Check")
            XCTAssertTrue(hasLinkAttribute(in: compiled.attributedString), "Expected .link for \(target)")
            let html = try XCTUnwrap(String(data: compiled.html, encoding: .utf8))
            XCTAssertTrue(html.contains("<a href=\"\(target)\">Check</a>"), "Expected <a> for \(target): \(html)")
        }
    }

    func testLiteralRangesEscapeParenthesesAndBlockUnsafeLinkInjection() throws {
        XCTAssertEqual(MarkdownRichTextCompiler.escapeMarkdownString("a(b)c"), #"a\(b\)c"#)

        let jsExpanded = MacroRenderer.expand(
            content: "[Open]({{clipboard}})",
            clipboardText: "javascript:inert"
        )
        let jsCompiled = MarkdownRichTextCompiler.compile(
            jsExpanded.text,
            literalRanges: jsExpanded.literalRanges
        )
        let jsHTML = try XCTUnwrap(String(data: jsCompiled.html, encoding: .utf8))
        XCTAssertEqual(jsCompiled.plainText, "Open")
        XCTAssertFalse(jsHTML.contains("<a href"), jsHTML)
        XCTAssertFalse(hasLinkAttribute(in: jsCompiled.attributedString))
        let jsRTF = try XCTUnwrap(NSAttributedString(rtf: jsCompiled.rtf, documentAttributes: nil))
        XCTAssertFalse(hasLinkAttribute(in: jsRTF))

        let breakoutExpanded = MacroRenderer.expand(
            content: "[Open]({{clipboard}})",
            clipboardText: "https://example.test/) [Injected](https://evil.test"
        )
        let breakoutCompiled = MarkdownRichTextCompiler.compile(
            breakoutExpanded.text,
            literalRanges: breakoutExpanded.literalRanges
        )
        let breakoutHTML = try XCTUnwrap(String(data: breakoutCompiled.html, encoding: .utf8))
        XCTAssertFalse(breakoutHTML.contains("<a href"), breakoutHTML)
        XCTAssertFalse(hasLinkAttribute(in: breakoutCompiled.attributedString))
        let breakoutRTF = try XCTUnwrap(NSAttributedString(rtf: breakoutCompiled.rtf, documentAttributes: nil))
        XCTAssertFalse(hasLinkAttribute(in: breakoutRTF))
    }

    func testMarkdownImportConverterEnforcesURISchemeAllowlist() throws {
        let allowed = [
            "https://example.com/path",
            "http://example.com/path",
            "mailto:user@example.com"
        ]
        for target in allowed {
            let doubleQuoted = MarkdownImportConverter.htmlToMarkdown("<a href=\"\(target)\">Check</a>")
            XCTAssertEqual(doubleQuoted, "[Check](\(target))")
            let singleQuoted = MarkdownImportConverter.htmlToMarkdown("<a href='\(target)'>Check</a>")
            XCTAssertEqual(singleQuoted, "[Check](\(target))")

            let url = try XCTUnwrap(URL(string: target))
            let urlAttr = NSAttributedString(string: "Check", attributes: [.link: url])
            XCTAssertEqual(MarkdownImportConverter.attributedStringToMarkdown(urlAttr), "[Check](\(target))")

            let strAttr = NSAttributedString(string: "Check", attributes: [.link: target])
            XCTAssertEqual(MarkdownImportConverter.attributedStringToMarkdown(strAttr), "[Check](\(target))")
        }

        let disallowed = [
            "file:///System/Applications/Calculator.app",
            "smb://server/share",
            "javascript:inert",
            "data:text/html,hi",
            "custom-marker:inert-test",
            "//example.com/scheme-relative"
        ]
        for target in disallowed {
            let doubleQuoted = MarkdownImportConverter.htmlToMarkdown("<a href=\"\(target)\">Check</a>")
            XCTAssertEqual(doubleQuoted, "Check", "Expected stripped HTML double-quoted link for \(target)")
            let singleQuoted = MarkdownImportConverter.htmlToMarkdown("<a href='\(target)'>Check</a>")
            XCTAssertEqual(singleQuoted, "Check", "Expected stripped HTML single-quoted link for \(target)")

            let strAttr = NSAttributedString(string: "Check", attributes: [.link: target])
            XCTAssertEqual(
                MarkdownImportConverter.attributedStringToMarkdown(strAttr),
                "Check",
                "Expected stripped NSAttributedString string link for \(target)"
            )
            if let url = URL(string: target) {
                let urlAttr = NSAttributedString(string: "Check", attributes: [.link: url])
                XCTAssertEqual(
                    MarkdownImportConverter.attributedStringToMarkdown(urlAttr),
                    "Check",
                    "Expected stripped NSAttributedString URL link for \(target)"
                )
            }
        }
    }

    // MARK: - Structural UTF-16 offset map

    private func assertProjectedCursor(
        template: String,
        clipboardText: String? = nil,
        expectedPlainText: String,
        expectedPrefixBeforeCursor: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        let expanded = MacroRenderer.expand(content: template, clipboardText: clipboardText)
        let rawCursor = try XCTUnwrap(expanded.cursorOffset, "Template must contain {{cursor}}", file: file, line: line)
        let compiled = MarkdownRichTextCompiler.compile(expanded.text, literalRanges: expanded.literalRanges)
        XCTAssertEqual(compiled.plainText, expectedPlainText, file: file, line: line)

        let projected = compiled.projectCursorOffset(rawCursor)
        let nsPlain = compiled.plainText as NSString
        XCTAssertGreaterThanOrEqual(projected, 0, file: file, line: line)
        XCTAssertLessThanOrEqual(projected, nsPlain.length, file: file, line: line)
        XCTAssertEqual(
            nsPlain.substring(to: projected),
            expectedPrefixBeforeCursor,
            "Projected offset \(projected) landed at wrong position in '\(compiled.plainText)'",
            file: file,
            line: line
        )
        // Standalone compileOffsetMap must match compile().offsetMap exactly.
        XCTAssertEqual(
            MarkdownRichTextCompiler.compileOffsetMap(expanded.text, literalRanges: expanded.literalRanges),
            compiled.offsetMap,
            file: file,
            line: line
        )
    }

    func testOffsetMapProjectsCursorAcrossBoldItalicCodeAndStrikethrough() throws {
        try assertProjectedCursor(
            template: "Hi **{{cursor}}team**!",
            expectedPlainText: "Hi team!",
            expectedPrefixBeforeCursor: "Hi "
        )
        try assertProjectedCursor(
            template: "Hi **te{{cursor}}am**!",
            expectedPlainText: "Hi team!",
            expectedPrefixBeforeCursor: "Hi te"
        )
        try assertProjectedCursor(
            template: "Hi **team{{cursor}}**!",
            expectedPlainText: "Hi team!",
            expectedPrefixBeforeCursor: "Hi team"
        )
        try assertProjectedCursor(
            template: "Hi **team**{{cursor}}!",
            expectedPlainText: "Hi team!",
            expectedPrefixBeforeCursor: "Hi team"
        )
        try assertProjectedCursor(
            template: "Use *it{{cursor}}alic* and ~~strike~~",
            expectedPlainText: "Use italic and strike",
            expectedPrefixBeforeCursor: "Use it"
        )
        try assertProjectedCursor(
            template: "Use *italic* and ~~st{{cursor}}rike~~",
            expectedPlainText: "Use italic and strike",
            expectedPrefixBeforeCursor: "Use italic and st"
        )
        try assertProjectedCursor(
            template: "Run `swift {{cursor}}test` now",
            expectedPlainText: "Run swift test now",
            expectedPrefixBeforeCursor: "Run swift "
        )
        try assertProjectedCursor(
            template: "Run `` `cmd` `` {{cursor}}now",
            expectedPlainText: "Run `cmd` now",
            expectedPrefixBeforeCursor: "Run `cmd` "
        )
    }

    func testOffsetMapProjectsCursorAcrossLinksWithoutMatchingDestinationURL() throws {
        // Destination URL contains the same word "now" that follows the link.
        try assertProjectedCursor(
            template: "See [docs](https://now.example.com/now) {{cursor}}now",
            expectedPlainText: "See docs now",
            expectedPrefixBeforeCursor: "See docs "
        )
        try assertProjectedCursor(
            template: "See [do{{cursor}}cs](https://example.com) now",
            expectedPlainText: "See docs now",
            expectedPrefixBeforeCursor: "See do"
        )
        try assertProjectedCursor(
            template: "See [**bold** {{cursor}}docs](https://example.com) now",
            expectedPlainText: "See bold docs now",
            expectedPrefixBeforeCursor: "See bold "
        )
    }

    func testOffsetMapProjectsCursorAcrossHeadingsListsBlockquotesAndCRLF() throws {
        try assertProjectedCursor(
            template: "## Release {{cursor}}**Notes**",
            expectedPlainText: "Release Notes",
            expectedPrefixBeforeCursor: "Release "
        )
        try assertProjectedCursor(
            template: "- First item\n- {{cursor}}**Second** item",
            expectedPlainText: "• First item\n• Second item",
            expectedPrefixBeforeCursor: "• First item\n• "
        )
        try assertProjectedCursor(
            template: "1. First\n2. Sec{{cursor}}ond",
            expectedPlainText: "1. First\n2. Second",
            expectedPrefixBeforeCursor: "1. First\n2. Sec"
        )
        try assertProjectedCursor(
            template: "> Quoted **te{{cursor}}xt**\r\n> Next line",
            expectedPlainText: "Quoted text\nNext line",
            expectedPrefixBeforeCursor: "Quoted te"
        )
        try assertProjectedCursor(
            template: "Line 1\r\n**🎉{{cursor}}** done",
            expectedPlainText: "Line 1\n🎉 done",
            expectedPrefixBeforeCursor: "Line 1\n🎉"
        )
    }

    func testOffsetMapProjectsCursorAcrossEscapedLiteralRanges() throws {
        try assertProjectedCursor(
            template: "**Hello** {{clipboard}} {{cursor}}world",
            clipboardText: "*not italic* and [not link](https://evil.test)",
            expectedPlainText: "Hello *not italic* and [not link](https://evil.test) world",
            expectedPrefixBeforeCursor: "Hello *not italic* and [not link](https://evil.test) "
        )
        try assertProjectedCursor(
            template: "See {{clipboard}} {{cursor}}now",
            clipboardText: "https://example.test/a_b",
            expectedPlainText: "See https://example.test/a_b now",
            expectedPrefixBeforeCursor: "See https://example.test/a_b "
        )
    }

    func testEscapeMarkdownStringMatchesTheLiteralRangeEscaperOverTheWholeString() {
        let samples = [
            "", "plain", "*bold* _it_ `code` [x](y) ~s~ \\",
            "see https://example.com and www.example.com", "awww.example.com", "emoji 👍🏽 *star*",
            "a:b c.d ://", "www."
        ]
        for sample in samples {
            let length = (sample as NSString).length
            let viaRanges = MarkdownRichTextCompiler.escapeMarkdownLiterals(
                in: sample,
                literalRanges: length > 0 ? [NSRange(location: 0, length: length)] : []
            )
            XCTAssertEqual(MarkdownRichTextCompiler.escapeMarkdownString(sample), viaRanges, sample)
        }
    }

    // MARK: - CommonMark / GFM AST coverage (`apple/swift-markdown`)

    func testHeadingsH1ThroughH6CompileWithSemanticHTMLAndPlainText() throws {
        let source = """
        # Level 1
        ## Level 2
        ### Level 3
        #### Level 4
        ##### Level 5
        ###### Level 6
        """
        let compiled = MarkdownRichTextCompiler.compile(source)
        let html = try XCTUnwrap(String(data: compiled.html, encoding: .utf8))

        XCTAssertEqual(
            compiled.plainText,
            "Level 1\nLevel 2\nLevel 3\nLevel 4\nLevel 5\nLevel 6"
        )
        for level in 1...6 {
            XCTAssertTrue(
                html.contains("<h\(level)>Level \(level)</h\(level)>"),
                "Expected <h\(level)> in HTML: \(html)"
            )
        }
    }

    /// Plain text keeps the source's line gaps between blocks, as the line-based renderer did:
    /// adjacent lines stay one newline apart and each blank line adds one, in every compile path.
    func testPlainTextKeepsTheSourceLineGapsBetweenBlocksInEveryCompilePath() {
        let source = "# Title\n\nBody\n- item\n- [x] done\n\n\nEnd\n\n> quote"
        let expected = "Title\n\nBody\n• item\n• [x] done\n\n\nEnd\n\nquote"
        XCTAssertEqual(MarkdownRichTextCompiler.compile(source).plainText, expected)
        XCTAssertEqual(MarkdownRichTextCompiler.compilePlainText(source), expected)
        XCTAssertEqual(MarkdownRichTextCompiler.compilePreviewHTML(source).plainText, expected)
        XCTAssertEqual(MarkdownRichTextCompiler.compilePreview(source).plainText, expected)
    }

    func testFencedCodeBlocksAndMermaidStayCleanCodeInPasteboardAndHTML() throws {
        let source = """
        ```swift
        let answer = 42
        ```

        ```mermaid
        graph TD
            A[Start] --> B[End]
        ```
        """
        let compiled = MarkdownRichTextCompiler.compile(source)
        let html = try XCTUnwrap(String(data: compiled.html, encoding: .utf8))

        XCTAssertTrue(compiled.plainText.contains("let answer = 42"))
        XCTAssertTrue(compiled.plainText.contains("graph TD"))
        XCTAssertTrue(compiled.plainText.contains("A[Start] --> B[End]"))
        XCTAssertTrue(html.contains("<pre><code class=\"language-swift\">let answer = 42\n</code></pre>"), html)
        XCTAssertTrue(html.contains("<pre><code class=\"language-mermaid\">graph TD\n    A[Start] --&gt; B[End]\n</code></pre>"), html)
        // Pasteboard HTML must never embed rasterized PNG data URIs for Mermaid diagrams.
        XCTAssertFalse(html.contains("data:image/png"), html)
        XCTAssertFalse(html.contains("<img"), html)
    }

    func testGFMTablesWithAlignmentCompileAcrossHTMLAndPlainText() throws {
        let source = """
        | Column A | Column B | Column C |
        | :--- | :---: | ---: |
        | Left | **Center** | `Right` |
        """
        let compiled = MarkdownRichTextCompiler.compile(source)
        let html = try XCTUnwrap(String(data: compiled.html, encoding: .utf8))

        XCTAssertTrue(compiled.plainText.contains("Column A\tColumn B\tColumn C"))
        XCTAssertTrue(compiled.plainText.contains("Left\tCenter\tRight"))
        XCTAssertTrue(html.contains("<table>"), html)
        XCTAssertTrue(html.contains("<thead>"), html)
        XCTAssertTrue(html.contains("<th align=\"left\">Column A</th>"), html)
        XCTAssertTrue(html.contains("<th align=\"center\">Column B</th>"), html)
        XCTAssertTrue(html.contains("<th align=\"right\">Column C</th>"), html)
        XCTAssertTrue(html.contains("<td align=\"center\"><strong>Center</strong></td>"), html)
        XCTAssertTrue(html.contains("<td align=\"right\"><code>Right</code></td>"), html)
    }

    func testNestedListsAndTaskListsCompileProperly() throws {
        let source = """
        - Parent
          - Child A
          - Child B
        - [x] Done task
        - [ ] Open task

        3. Third item
        4. Fourth item
        """
        let compiled = MarkdownRichTextCompiler.compile(source)
        let html = try XCTUnwrap(String(data: compiled.html, encoding: .utf8))

        XCTAssertTrue(compiled.plainText.contains("• Parent"))
        XCTAssertTrue(compiled.plainText.contains("  • Child A"))
        XCTAssertTrue(compiled.plainText.contains("  • Child B"))
        XCTAssertTrue(compiled.plainText.contains("[x] Done task"))
        XCTAssertTrue(compiled.plainText.contains("[ ] Open task"))
        XCTAssertTrue(compiled.plainText.contains("3. Third item"))
        XCTAssertTrue(compiled.plainText.contains("4. Fourth item"))

        XCTAssertTrue(html.contains("<ul>"), html)
        XCTAssertTrue(html.contains("<ol start=\"3\">"), html)
        XCTAssertTrue(html.contains("<li><input checked=\"\" disabled=\"\" type=\"checkbox\"> Done task</li>"), html)
        XCTAssertTrue(html.contains("<li><input disabled=\"\" type=\"checkbox\"> Open task</li>"), html)
    }

    func testThematicBreaksAndReferenceLinksCompileWithAllowlist() throws {
        let source = """
        Intro with [Safe Ref][docs] and [Blocked Ref][bad].

        ---

        After break.

        [docs]: https://example.com/docs
        [bad]: javascript:alert(1)
        """
        let compiled = MarkdownRichTextCompiler.compile(source)
        let html = try XCTUnwrap(String(data: compiled.html, encoding: .utf8))

        XCTAssertTrue(compiled.plainText.contains("Intro with Safe Ref and Blocked Ref."))
        XCTAssertTrue(compiled.plainText.contains("After break."))
        XCTAssertTrue(html.contains("<hr />"), html)
        XCTAssertTrue(html.contains("<a href=\"https://example.com/docs\">Safe Ref</a>"), html)
        XCTAssertFalse(html.contains("javascript:"), html)
        XCTAssertTrue(html.contains("Blocked Ref"), html)
    }

    func testRawHTMLBlockAndInlineHTMLAreEscapedAndNeverInjected() throws {
        let source = """
        <script>alert('block')</script>

        Hello <img src=x onerror=alert(1)> <b>inline</b> world
        """
        let compiled = MarkdownRichTextCompiler.compile(source)
        let html = try XCTUnwrap(String(data: compiled.html, encoding: .utf8))

        XCTAssertFalse(html.contains("<script>"), html)
        XCTAssertFalse(html.contains("<img "), html)
        XCTAssertTrue(html.contains("&lt;script&gt;alert(&#39;block&#39;)&lt;/script&gt;"), html)
        XCTAssertTrue(html.contains("&lt;img src=x onerror=alert(1)&gt;"), html)
    }

    func testCompilePreviewHTMLMatchesCompilePlainTextAndPreservesMermaid() {
        let source = """
        ## Diagram

        ```mermaid
        flowchart LR
            A --> B
        ```
        """
        let preview = MarkdownRichTextCompiler.compilePreviewHTML(source)
        let plain = MarkdownRichTextCompiler.compilePlainText(source)

        XCTAssertEqual(preview.plainText, plain)
        XCTAssertTrue(preview.html.contains("<h2>Diagram</h2>"))
        XCTAssertTrue(preview.html.contains("<pre><code class=\"language-mermaid\">flowchart LR\n    A --&gt; B\n</code></pre>"))
    }

    func testSoftLineBreaksStayVisibleInPasteboardHTML() throws {
        // A rich-text target collapses a bare newline inside <p> to a space, so a multi-line
        // snippet would paste as one line while its plain-text flavor kept the line breaks.
        let compiled = MarkdownRichTextCompiler.compile("Dear team,\nthe build is green.\nThanks")
        let html = try XCTUnwrap(String(data: compiled.html, encoding: .utf8))
        XCTAssertEqual(html, "<p>Dear team,<br />\nthe build is green.<br />\nThanks</p>")
        XCTAssertEqual(compiled.plainText, "Dear team,\nthe build is green.\nThanks")
        XCTAssertEqual(compiled.attributedString.string, compiled.plainText)
    }

    func testCommonMarkHTMLFixesForInfoStringsLinkTitlesSoftAndHardBreaks() throws {
        let infoSource = "```swift startline=3 extra\nlet x = 1\n```"
        let infoHTML = try XCTUnwrap(String(data: MarkdownRichTextCompiler.compile(infoSource).html, encoding: .utf8))
        XCTAssertTrue(infoHTML.contains("<pre><code class=\"language-swift\">let x = 1\n</code></pre>"), infoHTML)

        let linkSource = "[DevType](https://devtype.app \"Docs & Guide\")"
        let linkHTML = try XCTUnwrap(String(data: MarkdownRichTextCompiler.compile(linkSource).html, encoding: .utf8))
        XCTAssertTrue(
            linkHTML.contains("<a href=\"https://devtype.app\" title=\"Docs &amp; Guide\">DevType</a>"),
            linkHTML
        )

        // Soft breaks deliberately diverge from CommonMark's bare newline: see
        // testSoftLineBreaksStayVisibleInPasteboardHTML.
        let softBreakHTML = try XCTUnwrap(String(data: MarkdownRichTextCompiler.compile("foo\nbaz").html, encoding: .utf8))
        XCTAssertEqual(softBreakHTML, "<p>foo<br />\nbaz</p>")

        let hardBreakHTML = try XCTUnwrap(String(data: MarkdownRichTextCompiler.compile("foo  \nbaz").html, encoding: .utf8))
        XCTAssertEqual(hardBreakHTML, "<p>foo<br />\nbaz</p>")
    }

    func testOffsetMapProjectsCursorAcrossFencedCodeTablesTaskListsAndReferenceLinks() throws {
        try assertProjectedCursor(
            template: "See [Ref][r] {{cursor}}tail\n\n[r]: https://example.com",
            expectedPlainText: "See Ref tail",
            expectedPrefixBeforeCursor: "See Ref "
        )
        try assertProjectedCursor(
            template: "- [x] Done {{cursor}}item",
            expectedPlainText: "• [x] Done item",
            expectedPrefixBeforeCursor: "• [x] Done "
        )
        try assertProjectedCursor(
            template: "```swift\nlet x = 1\n```\n{{cursor}}after",
            expectedPlainText: "let x = 1\nafter",
            expectedPrefixBeforeCursor: "let x = 1\n"
        )
    }

    // MARK: - PreviewHTMLRenderer & Pipeline Contract Tests

    /// The preview has to show the lines the paste will produce. The spec's bare newline, which a
    /// web view collapses to a space, is available to the conformance runner on request.
    func testPreviewLinkPolicyJudgesTheDestinationAsWritten() {
        XCTAssertEqual(
            PreviewHTMLRenderer.render("<https://foo.bar.`baz>`"),
            "<p><a href=\"https://foo.bar.%60baz\">https://foo.bar.`baz</a>`</p>\n"
        )
        for source in ["[a](<java script:x>)", "[a](\u{1}javascript:x)", "[a](//evil.example)", "[a](%6Aavascript:x)"] {
            XCTAssertFalse(PreviewHTMLRenderer.render(source).contains("<a "), source)
        }
    }

    func testPreviewHTMLKeepsSingleLineBreaksLikePasteboard() throws {
        for source in ["Best regards,\nAlex\nDevType", "- one\n  two", "> a\n> **b**\nc", "foo  \nbar\\\nbaz"] {
            let compiled = MarkdownRichTextCompiler.compile(source)
            let pasteboardHTML = try XCTUnwrap(String(data: compiled.html, encoding: .utf8))
            let previewHTML = MarkdownRichTextCompiler.compilePreviewHTML(source).html
            let pastedBreaks = pasteboardHTML.components(separatedBy: "<br />").count - 1

            XCTAssertGreaterThan(pastedBreaks, 0, source)
            XCTAssertEqual(previewHTML.components(separatedBy: "<br />").count - 1, pastedBreaks, previewHTML)
        }
    }

    func testPreviewHTMLRendererOffersCommonMarkSoftBreaksForConformanceChecks() throws {
        let source = "foo\nbaz"
        let preview = MarkdownRichTextCompiler.compilePreviewHTML(source, softBreaks: .commonMark)
        let compiled = MarkdownRichTextCompiler.compile(source)
        let pasteboardHTML = try XCTUnwrap(String(data: compiled.html, encoding: .utf8))

        XCTAssertEqual(preview.html.trimmingCharacters(in: .whitespacesAndNewlines), "<p>foo\nbaz</p>")
        XCTAssertEqual(pasteboardHTML, "<p>foo<br />\nbaz</p>")
        XCTAssertEqual(preview.plainText, compiled.plainText)
    }

    func testPreviewHTMLRendererSupportsNativeGFMAutolinksNestedTaskListsAndTables() {
        let source = """
        Visit https://devtype.app or www.example.org or team@example.com.

        - [x] Parent task
          - [ ] Child task
        """
        let preview = MarkdownRichTextCompiler.compilePreviewHTML(source)

        XCTAssertTrue(preview.html.contains("<a href=\"https://devtype.app\">https://devtype.app</a>"), preview.html)
        XCTAssertTrue(preview.html.contains("<a href=\"http://www.example.org\">www.example.org</a>"), preview.html)
        XCTAssertTrue(preview.html.contains("<a href=\"mailto:team@example.com\">team@example.com</a>"), preview.html)
        XCTAssertTrue(preview.html.contains("<input checked=\"\" disabled=\"\" type=\"checkbox\"> Parent task"), preview.html)
        XCTAssertTrue(preview.html.contains("<input disabled=\"\" type=\"checkbox\"> Child task"), preview.html)
    }

    func testPreviewHTMLAndPasteboardEnforceIdenticalSecurityAndMermaidContracts() throws {
        let source = """
        <script>alert(1)</script>

        Inline <iframe src="evil.html"></iframe> and ![Offline Logo](https://example.com/logo.png).

        Links: [OK](https://devtype.app), [JS](javascript:alert(1)), [File](file:///etc/passwd), [FTP](ftp://files.example.com), [Rel](/relative), [Proto](//evil.example.com).

        ```mermaid
        flowchart TD
            A[Start] --> B[End]
        ```
        """
        let preview = MarkdownRichTextCompiler.compilePreviewHTML(source)
        let compiled = MarkdownRichTextCompiler.compile(source)
        let pasteboardHTML = try XCTUnwrap(String(data: compiled.html, encoding: .utf8))

        XCTAssertEqual(preview.plainText, compiled.plainText)

        for (label, html) in [("preview", preview.html), ("pasteboard", pasteboardHTML)] {
            XCTAssertFalse(html.contains("<script>"), "\(label) must escape raw <script>")
            XCTAssertFalse(html.contains("<iframe"), "\(label) must escape raw <iframe>")
            XCTAssertFalse(html.contains("<img"), "\(label) must never emit <img> tags")
            XCTAssertTrue(html.contains("Offline Logo"), "\(label) must preserve image alt text")
            XCTAssertTrue(html.contains("<a href=\"https://devtype.app\">OK</a>"), "\(label) must keep allowlisted https link")
            XCTAssertFalse(html.contains("javascript:"), "\(label) must strip javascript: scheme")
            XCTAssertFalse(html.contains("file://"), "\(label) must strip file:// scheme")
            XCTAssertFalse(html.contains("ftp://"), "\(label) must strip ftp:// scheme")
            XCTAssertFalse(html.contains("href=\"/relative\""), "\(label) must strip relative links")
            XCTAssertFalse(html.contains("href=\"//evil.example.com\""), "\(label) must strip scheme-relative links")
            XCTAssertTrue(
                html.contains("<pre><code class=\"language-mermaid\">flowchart TD\n    A[Start] --&gt; B[End]\n</code></pre>"),
                "\(label) must preserve Mermaid fenced code block"
            )
        }
    }

    func testCompilePreviewHTMLLiteralRangesPreventAutolinkingSubstitutedURLs() {
        let substituted = "https://untrusted.example.com"
        let source = "Clipboard: \(substituted)"
        let range = NSRange(location: ("Clipboard: " as NSString).length, length: (substituted as NSString).length)
        let preview = MarkdownRichTextCompiler.compilePreviewHTML(source, literalRanges: [range])

        XCTAssertFalse(preview.html.contains("<a "), preview.html)
        XCTAssertTrue(preview.html.contains("https://untrusted.example.com"), preview.html)
        XCTAssertEqual(preview.plainText, "Clipboard: https://untrusted.example.com")
    }

    func testPreviewHTMLRendererIsThreadSafeOffMainThread() {
        let group = DispatchGroup()
        let queue = DispatchQueue(label: "devtype.preview.renderer.concurrent", attributes: .concurrent)
        let lock = NSLock()
        var failures: [String] = []

        for index in 0..<24 {
            group.enter()
            queue.async {
                defer { group.leave() }
                let markdown = "Item \(index): https://devtype.app/\(index)\nLine 2\n\n- [x] Done \(index)"
                let preview = MarkdownRichTextCompiler.compilePreviewHTML(markdown)
                if !preview.html.contains("<a href=\"https://devtype.app/\(index)\">https://devtype.app/\(index)</a>")
                    || !preview.html.contains("</a><br />\nLine 2</p>") {
                    lock.lock()
                    failures.append("Unexpected HTML for index \(index): \(preview.html)")
                    lock.unlock()
                }
            }
        }

        XCTAssertEqual(group.wait(timeout: .now() + 10.0), .success)
        XCTAssertTrue(failures.isEmpty, failures.joined(separator: "\n"))
    }
}
