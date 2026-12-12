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

    func testCompileAllowsOnlyHTTPSHTTPAndMailtoLinks() throws {
        let allowed = [
            "https://example.com/docs",
            "http://example.com/page",
            "mailto:user@example.com",
            "HTTPS://example.com/upper"
        ]
        for urlString in allowed {
            let compiled = MarkdownRichTextCompiler.compile("[Visit](\(urlString))")
            let html = try XCTUnwrap(String(data: compiled.html, encoding: .utf8))
            XCTAssertTrue(
                html.lowercased().contains("<a href=\"\(urlString.lowercased())\">visit</a>"),
                "Expected link for \(urlString), got: \(html)"
            )
            XCTAssertEqual(compiled.plainText, "Visit")
            XCTAssertFalse(links(in: compiled.attributedString).isEmpty, "Expected .link attribute for \(urlString)")
            let rtfAttr = try XCTUnwrap(NSAttributedString(rtf: compiled.rtf, documentAttributes: nil))
            XCTAssertFalse(links(in: rtfAttr).isEmpty, "Expected RTF link for \(urlString)")
        }

        let disallowed = [
            "file:///etc/passwd",
            "smb://fileserver/share",
            "javascript:alert(1)",
            "data:text/html;base64,PHNjcmlwdD4=",
            "custom-marker:inert-test"
        ]
        for urlString in disallowed {
            let compiled = MarkdownRichTextCompiler.compile("[Click](\(urlString))")
            let html = try XCTUnwrap(String(data: compiled.html, encoding: .utf8))
            XCTAssertFalse(html.contains("<a "), "Expected no <a> tag for \(urlString), got: \(html)")
            XCTAssertFalse(html.contains("href="), "Expected no href for \(urlString), got: \(html)")
            XCTAssertEqual(compiled.plainText, "Click")
            XCTAssertTrue(links(in: compiled.attributedString).isEmpty, "Expected no .link attribute for \(urlString)")
            let rtfAttr = try XCTUnwrap(NSAttributedString(rtf: compiled.rtf, documentAttributes: nil))
            XCTAssertTrue(links(in: rtfAttr).isEmpty, "Expected no RTF link for \(urlString)")
        }
    }

    func testEscapeMarkdownStringEscapesParenthesesInLiteralRanges() throws {
        XCTAssertEqual(MarkdownRichTextCompiler.escapeMarkdownString("(hello)"), "\\(hello\\)")

        let text = "[Docs](https://example.com) and (literal)"
        let literalRange = (text as NSString).range(of: "(literal)")
        let escaped = MarkdownRichTextCompiler.escapeMarkdownLiterals(in: text, literalRanges: [literalRange])
        XCTAssertEqual(escaped, "[Docs](https://example.com) and \\(literal\\)")

        let expanded = MacroRenderer.expand(
            content: "[Open]({{clipboard}})",
            clipboardText: "https://example.com/a) [evil](https://evil.test)"
        )
        let compiled = MarkdownRichTextCompiler.compile(
            expanded.text,
            literalRanges: expanded.literalRanges
        )
        let html = try XCTUnwrap(String(data: compiled.html, encoding: .utf8))
        XCTAssertFalse(html.contains("<a href=\"https://evil.test\">"), html)
    }

    private func links(in attributed: NSAttributedString) -> [Any] {
        var found: [Any] = []
        let fullRange = NSRange(location: 0, length: attributed.length)
        attributed.enumerateAttribute(.link, in: fullRange, options: []) { value, _, _ in
            if let value {
                found.append(value)
            }
        }
        return found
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
}
