import AppKit
import XCTest
@testable import ExpanderEngine

final class MarkdownRichTextCompilerTests: XCTestCase {

    // MARK: - SnippetModel storage & Codable

    func testSnippetModelCompilesMarkdownOnlyWhenTheFormatSaysMarkdown() throws {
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
        let elapsedMs = (CFAbsoluteTimeGetCurrent() - start) * 1000.0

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
        let fullElapsedMs = (CFAbsoluteTimeGetCurrent() - fullStart) * 1000.0

        let previewStart = CFAbsoluteTimeGetCurrent()
        for _ in 0..<iterations {
            _ = MarkdownRichTextCompiler.compilePreview(multiParagraph)
        }
        let previewElapsedMs = (CFAbsoluteTimeGetCurrent() - previewStart) * 1000.0

        let plainStart = CFAbsoluteTimeGetCurrent()
        for _ in 0..<iterations {
            _ = MarkdownRichTextCompiler.compilePlainText(multiParagraph)
        }
        let plainElapsedMs = (CFAbsoluteTimeGetCurrent() - plainStart) * 1000.0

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

    // MARK: - Pure-Swift Block IR & Incremental Preview Patching

    func testBlockIRMatchesFullCompileAcrossAllBlockTypes() {
        let sample = """
        # Title **Bold**

        ## Sub *Italic*

        Paragraph line one with `code`, ~~strike~~, and [link](https://devtype.app).
        Paragraph line two.

        - Bullet **one**
        - Bullet two

        1. First *ordered*
        2. Second ordered

        > Quote line one
        > Quote line two
        """
        let font = NSFont.systemFont(ofSize: 14)
        let color = NSColor.labelColor

        let full = MarkdownRichTextCompiler.compile(sample, baseFont: font, textColor: color)
        let documentIR = MarkdownRichTextCompiler.parseDocumentIR(sample)
        let rendered = MarkdownRichTextCompiler.renderPreview(from: documentIR, baseFont: font, textColor: color)

        XCTAssertEqual(documentIR.plainText, full.plainText)
        XCTAssertEqual(rendered.plainText, full.plainText)
        XCTAssertEqual(rendered.attributedString, full.attributedString)
    }

    @MainActor
    func testIncrementalBlockPatchingMatchesFreshCompileAcrossAllEdits() async {
        let font = NSFont.systemFont(ofSize: 13)
        let color = NSColor.labelColor
        let actor = MarkdownIncrementalPreviewActor()
        let storage = NSTextStorage()

        let sequence: [String] = [
            // Initial multi-block document
            "# Heading\n\nAlpha **one**\n\n- Item A\n- Item B\n\n> Quote",
            // No-op edit (identical content)
            "# Heading\n\nAlpha **one**\n\n- Item A\n- Item B\n\n> Quote",
            // Middle paragraph edit
            "# Heading\n\nAlpha **updated**\n\n- Item A\n- Item B\n\n> Quote",
            // Insert block at start
            "Intro paragraph\n\n# Heading\n\nAlpha **updated**\n\n- Item A\n- Item B\n\n> Quote",
            // Insert block at end
            "Intro paragraph\n\n# Heading\n\nAlpha **updated**\n\n- Item A\n- Item B\n\n> Quote\n\nFooter line",
            // Delete block from start
            "# Heading\n\nAlpha **updated**\n\n- Item A\n- Item B\n\n> Quote\n\nFooter line",
            // Delete block from middle
            "# Heading\n\n- Item A\n- Item B\n\n> Quote\n\nFooter line",
            // Delete block from end
            "# Heading\n\n- Item A\n- Item B\n\n> Quote",
            // Clear to empty
            "",
            // Rebuild from empty
            "Single *line*"
        ]

        var revision: UInt64 = 0
        for (step, markdown) in sequence.enumerated() {
            revision += 1
            let update = await actor.compileIncremental(markdown: markdown, revision: revision)
            guard let update else {
                XCTFail("Expected non-nil update at step \(step)")
                continue
            }
            let outcome = MarkdownRichTextCompiler.applyPreviewPatch(
                update,
                to: storage,
                baseFont: font,
                textColor: color
            )
            if step == 1 {
                XCTAssertEqual(outcome, .noOp, "Identical document must be a no-op")
            } else {
                XCTAssertEqual(outcome, .patchedIncrementally, "Expected incremental patch at step \(step)")
            }

            let fresh = MarkdownRichTextCompiler.compilePreview(markdown, baseFont: font, textColor: color)
            XCTAssertEqual(storage.string, fresh.plainText, "Plain text mismatch at step \(step)")
            XCTAssertEqual(
                NSAttributedString(attributedString: storage),
                fresh.attributedString,
                "Attributed string mismatch at step \(step)"
            )
        }
    }

    @MainActor
    func testIncrementalPreviewActorCachesUnchangedBlocksAndDropsStaleRevisions() async {
        let actor = MarkdownIncrementalPreviewActor()
        let sections = (0..<120).map { idx in
            "## Section \(idx)\n\nParagraph \(idx) with **bold** text."
        }
        let doc1 = sections.joined(separator: "\n\n")

        let first = await actor.compileIncremental(markdown: doc1, revision: 1)
        XCTAssertNotNil(first)
        XCTAssertEqual(first?.revision, 1)

        var editedSections = sections
        editedSections[60] = "## Section 60\n\nParagraph 60 with **edited** text."
        let doc2 = editedSections.joined(separator: "\n\n")

        let second = await actor.compileIncremental(markdown: doc2, revision: 2)
        XCTAssertNotNil(second)
        XCTAssertEqual(second?.changedBlockCount, 1)
        XCTAssertGreaterThan(second?.reusedBlockCount ?? 0, 200)

        // Older revision must be rejected without mutating cached state.
        let stale = await actor.compileIncremental(markdown: "stale content", revision: 1)
        XCTAssertNil(stale)

        // Verify storage patch matches fresh compile on the 120-section document.
        let storage = NSTextStorage()
        if let first {
            _ = MarkdownRichTextCompiler.applyPreviewPatch(first, to: storage)
        }
        if let second {
            let outcome = MarkdownRichTextCompiler.applyPreviewPatch(second, to: storage)
            XCTAssertEqual(outcome, .patchedIncrementally)
        }
        let fresh = MarkdownRichTextCompiler.compilePreview(doc2)
        XCTAssertEqual(storage.string, fresh.plainText)
        XCTAssertEqual(NSAttributedString(attributedString: storage), fresh.attributedString)
    }
}
