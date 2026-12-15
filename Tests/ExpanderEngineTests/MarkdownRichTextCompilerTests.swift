import AppKit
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

        let iterations = 20

        let fullStart = CFAbsoluteTimeGetCurrent()
        for _ in 0..<iterations {
            _ = MarkdownRichTextCompiler.compile(multiParagraph)
        }
        let fullElapsedMs = (CFAbsoluteTimeGetCurrent() - fullStart) * 1_000.0

        let previewStart = CFAbsoluteTimeGetCurrent()
        for _ in 0..<iterations {
            _ = MarkdownRichTextCompiler.compilePreview(multiParagraph)
        }
        let previewElapsedMs = (CFAbsoluteTimeGetCurrent() - previewStart) * 1_000.0

        let plainStart = CFAbsoluteTimeGetCurrent()
        for _ in 0..<iterations {
            _ = MarkdownRichTextCompiler.compilePlainText(multiParagraph)
        }
        let plainElapsedMs = (CFAbsoluteTimeGetCurrent() - plainStart) * 1_000.0

        XCTAssertLessThan(
            previewElapsedMs,
            fullElapsedMs,
            "compilePreview (\(previewElapsedMs)ms) should be faster than full compile (\(fullElapsedMs)ms)"
        )
        XCTAssertLessThan(
            plainElapsedMs,
            fullElapsedMs,
            "compilePlainText (\(plainElapsedMs)ms) should be faster than full compile (\(fullElapsedMs)ms)"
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

    // MARK: - CommonMark & GFM AST constructs

    func testHeadingsH1ThroughH6RenderScaledFontsAndSemanticHTML() throws {
        let markdown = """
        # Level 1

        ## Level 2

        ### Level 3

        #### Level 4

        ##### Level 5

        ###### Level 6
        """
        let compiled = MarkdownRichTextCompiler.compile(markdown)
        let html = try XCTUnwrap(String(bytes: compiled.html, encoding: .utf8))

        for level in 1...6 {
            XCTAssertTrue(html.contains("<h\(level)>Level \(level)</h\(level)>"), html)
            XCTAssertTrue(compiled.plainText.contains("Level \(level)"))
        }

        // Verify strictly descending font sizes across H1 through H6 in NSAttributedString.
        let nsAttr = compiled.attributedString.string as NSString
        var sizes: [CGFloat] = []
        for level in 1...6 {
            let range = nsAttr.range(of: "Level \(level)")
            XCTAssertNotEqual(range.location, NSNotFound)
            let font = try XCTUnwrap(compiled.attributedString.attribute(.font, at: range.location, effectiveRange: nil) as? NSFont)
            sizes.append(font.pointSize)
        }
        for idx in 1..<sizes.count {
            XCTAssertGreaterThan(sizes[idx - 1], sizes[idx], "Expected H\(idx) (\(sizes[idx - 1])pt) > H\(idx + 1) (\(sizes[idx])pt)")
        }

        let preview = MarkdownRichTextCompiler.compilePreview(markdown)
        XCTAssertEqual(preview.plainText, compiled.plainText)
        XCTAssertEqual(preview.attributedString, compiled.attributedString)
        XCTAssertEqual(MarkdownRichTextCompiler.compilePlainText(markdown), compiled.plainText)
    }

    func testFencedIndentedAndMermaidCodeBlocksPreserveContentVerbatim() throws {
        let markdown = """
        ```bash
        # Comment should stay verbatim
        -v --flag
        echo "hello"
        ```

        ```mermaid
        graph TD
            A[Start] --> B[End]
            %% comment
        ```

            indented_code()
            # not a heading
        """
        let compiled = MarkdownRichTextCompiler.compile(markdown)
        let html = try XCTUnwrap(String(bytes: compiled.html, encoding: .utf8))

        XCTAssertTrue(html.contains("<pre><code class=\"language-bash\"># Comment should stay verbatim\n-v --flag\necho \"hello\"</code></pre>"), html)
        XCTAssertTrue(html.contains("<pre><code class=\"language-mermaid\">graph TD\n    A[Start] --&gt; B[End]\n    %% comment</code></pre>"), html)
        XCTAssertTrue(html.contains("<pre><code>indented_code()\n# not a heading</code></pre>"), html)
        XCTAssertFalse(html.contains("<h1>"), html)
        XCTAssertFalse(html.contains("<ul>"), html)

        XCTAssertTrue(compiled.plainText.contains("# Comment should stay verbatim"))
        XCTAssertTrue(compiled.plainText.contains("A[Start] --> B[End]"))
        XCTAssertTrue(compiled.plainText.contains("indented_code()"))

        let nsAttr = compiled.attributedString.string as NSString
        let mermaidRange = nsAttr.range(of: "graph TD")
        XCTAssertNotEqual(mermaidRange.location, NSNotFound)
        let codeFont = try XCTUnwrap(compiled.attributedString.attribute(.font, at: mermaidRange.location, effectiveRange: nil) as? NSFont)
        XCTAssertTrue(codeFont.fontDescriptor.symbolicTraits.contains(.monoSpace))
        XCTAssertNotNil(compiled.attributedString.attribute(.backgroundColor, at: mermaidRange.location, effectiveRange: nil))
    }

    func testGFMPipeTableRendersTextTableSemanticHTMLAndTabSeparatedPlainText() throws {
        let markdown = """
        | Name | Status | Score |
        | :--- | :---: | ---: |
        | **Alpha** | `ok` | 99 |
        | Beta | pending | 42 |
        """
        let compiled = MarkdownRichTextCompiler.compile(markdown)
        let html = try XCTUnwrap(String(bytes: compiled.html, encoding: .utf8))

        XCTAssertTrue(html.contains("<table>"), html)
        XCTAssertTrue(html.contains("<thead><tr><th style=\"text-align:left\">Name</th><th style=\"text-align:center\">Status</th><th style=\"text-align:right\">Score</th></tr></thead>"), html)
        XCTAssertTrue(html.contains("<tbody><tr><td style=\"text-align:left\"><strong>Alpha</strong></td><td style=\"text-align:center\"><code>ok</code></td><td style=\"text-align:right\">99</td></tr><tr><td style=\"text-align:left\">Beta</td><td style=\"text-align:center\">pending</td><td style=\"text-align:right\">42</td></tr></tbody></table>"), html)

        XCTAssertEqual(
            compiled.plainText,
            "Name\tStatus\tScore\nAlpha\tok\t99\nBeta\tpending\t42"
        )

        // Verify NSTextTableBlock is present in NSAttributedString.
        var foundTextTable = false
        compiled.attributedString.enumerateAttribute(
            .paragraphStyle,
            in: NSRange(location: 0, length: compiled.attributedString.length),
            options: []
        ) { value, _, stop in
            if let style = value as? NSParagraphStyle,
               style.textBlocks.contains(where: { $0 is NSTextTableBlock }) {
                foundTextTable = true
                stop.pointee = true
            }
        }
        XCTAssertTrue(foundTextTable, "Expected NSTextTableBlock in attributedString for GFM table")

        let preview = MarkdownRichTextCompiler.compilePreview(markdown)
        XCTAssertEqual(preview.plainText, compiled.plainText)
        XCTAssertEqual(preview.attributedString, compiled.attributedString)
        XCTAssertEqual(MarkdownRichTextCompiler.compilePlainText(markdown), compiled.plainText)
    }

    func testNestedListsAndGFMTaskListsPreserveDepthAndCheckboxes() throws {
        let markdown = """
        - Parent item
          - Nested bullet
            1. Deep ordered one
            2. Deep ordered two
        - [ ] Open task
        - [x] Completed task
        """
        let compiled = MarkdownRichTextCompiler.compile(markdown)
        let html = try XCTUnwrap(String(bytes: compiled.html, encoding: .utf8))

        XCTAssertTrue(html.contains("<ul><li>Parent item"), html)
        XCTAssertTrue(html.contains("<ul><li>Nested bullet"), html)
        XCTAssertTrue(html.contains("<ol><li>Deep ordered one</li><li>Deep ordered two</li></ol>"), html)
        XCTAssertTrue(html.contains("<input type=\"checkbox\" disabled> Open task"), html)
        XCTAssertTrue(html.contains("<input type=\"checkbox\" checked disabled> Completed task"), html)

        XCTAssertEqual(
            compiled.plainText,
            """
            • Parent item
              • Nested bullet
                1. Deep ordered one
                2. Deep ordered two
            [ ] Open task
            [x] Completed task
            """
        )

        let nsAttr = compiled.attributedString.string as NSString
        let nestedRange = nsAttr.range(of: "Nested bullet")
        let deepRange = nsAttr.range(of: "Deep ordered one")
        XCTAssertNotEqual(nestedRange.location, NSNotFound)
        XCTAssertNotEqual(deepRange.location, NSNotFound)
        let nestedStyle = try XCTUnwrap(compiled.attributedString.attribute(.paragraphStyle, at: nestedRange.location, effectiveRange: nil) as? NSParagraphStyle)
        let deepStyle = try XCTUnwrap(compiled.attributedString.attribute(.paragraphStyle, at: deepRange.location, effectiveRange: nil) as? NSParagraphStyle)
        XCTAssertGreaterThan(nestedStyle.firstLineHeadIndent, 0)
        XCTAssertGreaterThan(deepStyle.firstLineHeadIndent, nestedStyle.firstLineHeadIndent)
    }

    func testThematicBreaksRenderHorizontalRuleAcrossOutputs() throws {
        for rule in ["---", "***", "___"] {
            let markdown = "Before\n\n\(rule)\n\nAfter"
            let compiled = MarkdownRichTextCompiler.compile(markdown)
            let html = try XCTUnwrap(String(bytes: compiled.html, encoding: .utf8))
            XCTAssertTrue(html.contains("<p>Before</p><hr><p>After</p>"), "Failed for rule \(rule): \(html)")
            XCTAssertEqual(compiled.plainText, "Before\n\n---\n\nAfter")
            XCTAssertTrue(compiled.attributedString.string.contains("────────"))
        }
    }

    func testReferenceLinksResolveDocumentWideAndEnforceLinkPolicy() throws {
        let markdown = """
        See [DevType Docs][docs] and [Blocked Link][bad].

        [docs]: https://devtype.app/docs
        [bad]: javascript:inert
        """
        let compiled = MarkdownRichTextCompiler.compile(markdown)
        let html = try XCTUnwrap(String(bytes: compiled.html, encoding: .utf8))

        XCTAssertEqual(compiled.plainText, "See DevType Docs and Blocked Link.")
        XCTAssertTrue(html.contains("<a href=\"https://devtype.app/docs\">DevType Docs</a>"), html)
        XCTAssertFalse(html.contains("javascript:"), html)
        XCTAssertTrue(html.contains("Blocked Link"), html)

        let nsAttr = compiled.attributedString.string as NSString
        let docsRange = nsAttr.range(of: "DevType Docs")
        let blockedRange = nsAttr.range(of: "Blocked Link")
        XCTAssertNotEqual(docsRange.location, NSNotFound)
        XCTAssertNotEqual(blockedRange.location, NSNotFound)
        XCTAssertNotNil(compiled.attributedString.attribute(.link, at: docsRange.location, effectiveRange: nil))
        XCTAssertNil(compiled.attributedString.attribute(.link, at: blockedRange.location, effectiveRange: nil))
    }

    func testAutolinksAndRawHTMLAreSanitizedAndEscaped() throws {
        let safeAutolink = MarkdownRichTextCompiler.compile("Visit <https://example.com> now")
        let safeHTML = try XCTUnwrap(String(bytes: safeAutolink.html, encoding: .utf8))
        XCTAssertTrue(safeHTML.contains("<a href=\"https://example.com\">https://example.com</a>"), safeHTML)
        XCTAssertTrue(hasLinkAttribute(in: safeAutolink.attributedString))

        let unsafeAutolink = MarkdownRichTextCompiler.compile("Avoid <javascript:inert> and <file:///etc/passwd>")
        let unsafeHTML = try XCTUnwrap(String(bytes: unsafeAutolink.html, encoding: .utf8))
        XCTAssertFalse(unsafeHTML.contains("<a href"), unsafeHTML)
        XCTAssertFalse(hasLinkAttribute(in: unsafeAutolink.attributedString))
        XCTAssertTrue(unsafeAutolink.plainText.contains("javascript:inert"))

        let rawHTMLDoc = """
        <script>alert("xss")</script>

        Inline <b>raw</b> tag.
        """
        let escapedCompiled = MarkdownRichTextCompiler.compile(rawHTMLDoc)
        let escapedHTML = try XCTUnwrap(String(bytes: escapedCompiled.html, encoding: .utf8))
        XCTAssertFalse(escapedHTML.contains("<script>"), escapedHTML)
        XCTAssertFalse(escapedHTML.contains("<b>"), escapedHTML)
        XCTAssertTrue(escapedHTML.contains("&lt;script&gt;alert(\"xss\")&lt;/script&gt;"), escapedHTML)
        XCTAssertTrue(escapedHTML.contains("&lt;b&gt;raw&lt;/b&gt;"), escapedHTML)
    }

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

    func testParityAndMonotonicOffsetMapAcrossAllCommonMarkAndGFMConstructs() throws {
        let fullDoc = """
        #### Deep Heading

        ```mermaid
        graph LR
            A --> B
        ```

        | Col A | Col B |
        | --- | --- |
        | one | two |

        - Parent
          - [x] Child done
          - [ ] Child todo

        ---

        See [reference][ref].

        [ref]: https://devtype.app
        """
        let full = MarkdownRichTextCompiler.compile(fullDoc)
        let preview = MarkdownRichTextCompiler.compilePreview(fullDoc)
        let plain = MarkdownRichTextCompiler.compilePlainText(fullDoc)
        let standaloneMap = MarkdownRichTextCompiler.compileOffsetMap(fullDoc)

        XCTAssertEqual(plain, full.plainText)
        XCTAssertEqual(preview.plainText, full.plainText)
        XCTAssertEqual(preview.attributedString, full.attributedString)
        XCTAssertEqual(standaloneMap, full.offsetMap)

        // Verify strict non-decreasing monotonicity and endpoint bounds across every raw UTF-16 offset.
        let rawLen = (fullDoc as NSString).length
        let plainLen = (full.plainText as NSString).length
        var prev = 0
        for rawOffset in 0...rawLen {
            let projected = full.projectCursorOffset(rawOffset)
            XCTAssertGreaterThanOrEqual(projected, prev, "Offset map regressed at raw UTF-16 \(rawOffset)")
            XCTAssertLessThanOrEqual(projected, plainLen, "Offset map exceeded plainText length at \(rawOffset)")
            prev = projected
        }
        XCTAssertEqual(full.projectCursorOffset(rawLen), plainLen)

        // Verify exact cursor projection inside code blocks, tables, and nested task lists.
        try assertProjectedCursor(
            template: "```swift\nlet x = {{cursor}}1\n```",
            expectedPlainText: "let x = 1",
            expectedPrefixBeforeCursor: "let x = "
        )
        try assertProjectedCursor(
            template: "| A | B |\n| --- | --- |\n| one | t{{cursor}}wo |",
            expectedPlainText: "A\tB\none\ttwo",
            expectedPrefixBeforeCursor: "A\tB\none\tt"
        )
        try assertProjectedCursor(
            template: "- Parent\n  - [x] Do{{cursor}}ne",
            expectedPlainText: "• Parent\n  [x] Done",
            expectedPrefixBeforeCursor: "• Parent\n  [x] Do"
        )
    }
}
