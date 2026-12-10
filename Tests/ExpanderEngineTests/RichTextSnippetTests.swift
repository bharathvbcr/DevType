import AppKit
import XCTest
@testable import ExpanderEngine

final class RichTextSnippetTests: XCTestCase {

    // MARK: - Helpers

    private func sampleStyledSignature() -> NSAttributedString {
        let result = NSMutableAttributedString()
        let boldFont = NSFontManager.shared.convert(NSFont.systemFont(ofSize: 14), toHaveTrait: .boldFontMask)
        let italicFont = NSFontManager.shared.convert(NSFont.systemFont(ofSize: 12), toHaveTrait: .italicFontMask)
        result.append(NSAttributedString(string: "Alex Rivera", attributes: [
            .font: boldFont,
            .foregroundColor: NSColor.systemBlue
        ]))
        result.append(NSAttributedString(string: "\n"))
        result.append(NSAttributedString(string: "Staff Engineer", attributes: [
            .font: italicFont,
            .underlineStyle: NSUnderlineStyle.single.rawValue
        ]))
        result.append(NSAttributedString(string: " — "))
        result.append(NSAttributedString(string: "Website", attributes: [
            .font: NSFont.systemFont(ofSize: 12),
            .link: URL(string: "https://example.com")!
        ]))
        return result
    }

    // MARK: - Requirement 1: SnippetModel & Secret Redaction

    func testSnippetModelRichTextCodableRoundTrip() throws {
        let styled = sampleStyledSignature()
        let rtfData = try XCTUnwrap(RichTextCodec.encodeRTF(styled))
        let original = SnippetModel(
            title: "Signature",
            triggerKeyword: ";sig",
            replacementText: styled.string,
            isPlainText: false,
            richTextRTFData: rtfData
        )
        XCTAssertTrue(original.hasRichText)

        let encoded = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(SnippetModel.self, from: encoded)
        XCTAssertEqual(decoded.replacementText, styled.string)
        XCTAssertFalse(decoded.isPlainText)
        XCTAssertEqual(decoded.richTextRTFData, rtfData)
        XCTAssertTrue(decoded.hasRichText)
    }

    func testSnippetModelLegacyJSONDecodesWithoutRichTextField() throws {
        let legacyJSON = """
        {
          "id": "00000000-0000-0000-0000-000000000001",
          "title": "Legacy",
          "triggerKeyword": ";old",
          "replacementText": "Hello"
        }
        """.data(using: .utf8)!
        let decoded = try JSONDecoder().decode(SnippetModel.self, from: legacyJSON)
        XCTAssertEqual(decoded.replacementText, "Hello")
        XCTAssertTrue(decoded.isPlainText)
        XCTAssertNil(decoded.richTextRTFData)
        XCTAssertFalse(decoded.hasRichText)
    }

    func testSecretSnippetRedactsRichTextInMemoryOnEncodeAndOnDecode() throws {
        let rtfData = try XCTUnwrap(RichTextCodec.encodeRTF(sampleStyledSignature()))
        let secret = SnippetModel(
            title: "Token",
            triggerKeyword: ";tok",
            replacementText: "super-secret",
            isPlainText: false,
            richTextRTFData: rtfData,
            isSecret: true
        )
        XCTAssertEqual(secret.replacementText, "")
        XCTAssertNil(secret.richTextRTFData)
        XCTAssertFalse(secret.hasRichText)

        // Mutating in-memory before encoding must still redact on disk.
        var mutated = secret
        mutated.richTextRTFData = rtfData
        let encoded = try JSONEncoder().encode(mutated)
        let rawJSON = String(data: encoded, encoding: .utf8) ?? ""
        XCTAssertFalse(rawJSON.contains("richTextRTFData"))

        // Hand-crafted JSON with isSecret=true and richTextRTFData must decode with nil.
        let crafted = """
        {
          "id": "00000000-0000-0000-0000-000000000002",
          "title": "Crafted",
          "triggerKeyword": ";sec",
          "replacementText": "leaked",
          "isPlainText": false,
          "richTextRTFData": "\(rtfData.base64EncodedString())",
          "isSecret": true
        }
        """.data(using: .utf8)!
        let decoded = try JSONDecoder().decode(SnippetModel.self, from: crafted)
        XCTAssertEqual(decoded.replacementText, "")
        XCTAssertNil(decoded.richTextRTFData)
    }

    // MARK: - Requirement 6: Attributed Macro Expansion

    func testMacroRendererExpandRichTextInheritsSurroundingAttributes() throws {
        let boldFont = NSFontManager.shared.convert(NSFont.systemFont(ofSize: 15), toHaveTrait: .boldFontMask)
        let italicFont = NSFontManager.shared.convert(NSFont.systemFont(ofSize: 12), toHaveTrait: .italicFontMask)
        let template = NSMutableAttributedString()
        template.append(NSAttributedString(string: "Hi ", attributes: [.font: NSFont.systemFont(ofSize: 13)]))
        template.append(NSAttributedString(string: "%filltext:name=Name%", attributes: [
            .font: boldFont,
            .foregroundColor: NSColor.systemRed
        ]))
        template.append(NSAttributedString(string: " on ", attributes: [.font: NSFont.systemFont(ofSize: 13)]))
        template.append(NSAttributedString(string: "{{date:yyyy-MM-dd}}", attributes: [
            .font: italicFont
        ]))

        let rtfData = try XCTUnwrap(RichTextCodec.encodeRTF(template))
        let fixedDate = Date(timeIntervalSince1970: 1_700_000_000) // 2023-11-14 UTC

        let firstPass = MacroRenderer.expandRichText(
            rtfData: rtfData,
            fallbackText: template.string,
            now: fixedDate
        )
        XCTAssertTrue(firstPass.needsFillIn)
        XCTAssertEqual(firstPass.fillFields.count, 1)

        let expanded = MacroRenderer.expandRichText(
            rtfData: rtfData,
            fallbackText: template.string,
            fillValues: [0: "Bharath"],
            now: fixedDate
        )
        XCTAssertNil(expanded.failure)
        XCTAssertFalse(expanded.needsFillIn)
        XCTAssertTrue(expanded.text.hasPrefix("Hi Bharath on "))

        let outRTF = try XCTUnwrap(expanded.richTextRTFData)
        let decoded = try XCTUnwrap(RichTextCodec.decodeRTF(outRTF))
        let nsOut = decoded.string as NSString

        let nameRange = nsOut.range(of: "Bharath")
        XCTAssertNotEqual(nameRange.location, NSNotFound)
        let nameFont = try XCTUnwrap(decoded.attribute(.font, at: nameRange.location, effectiveRange: nil) as? NSFont)
        XCTAssertTrue(NSFontManager.shared.traitsOfFont(nameFont).contains(.boldFontMask))

        let dateLocation = nsOut.range(of: " on ").upperBound
        XCTAssertLessThan(dateLocation, decoded.length)
        let dateFont = try XCTUnwrap(decoded.attribute(.font, at: dateLocation, effectiveRange: nil) as? NSFont)
        XCTAssertTrue(NSFontManager.shared.traitsOfFont(dateFont).contains(.italicFontMask))
    }

    // MARK: - Requirement 7: Multi-Representation Clipboard Payloads

    func testPasteboardRepresentationsRichVsPlain() throws {
        let styled = sampleStyledSignature()
        let rtfData = try XCTUnwrap(RichTextCodec.encodeRTF(styled))

        let richReps = RichTextCodec.pasteboardRepresentations(plainText: styled.string, rtfData: rtfData)
        let richTypes = richReps.map(\.0)
        XCTAssertTrue(richTypes.contains(.rtf))
        XCTAssertTrue(richTypes.contains(.html))
        XCTAssertTrue(richTypes.contains(.string))

        let plainReps = RichTextCodec.pasteboardRepresentations(plainText: styled.string, rtfData: nil)
        XCTAssertEqual(plainReps.map(\.0), [.string])
    }

    // MARK: - Requirement 8: HTML Sanitization, Markdown, TEImporter & EspansoImporter

    func testHTMLSanitizationStripsScriptsExternalImagesAndEventHandlers() throws {
        let hostileHTML = """
        <script>alert('xss')</script>
        <img src="https://evil.example/track.png" onerror="fetch('https://evil.example')">
        <iframe src="https://evil.example/frame"></iframe>
        <p onclick="evil()"><strong style="color:#ff0000; background:url(https://evil.example/bg.png)">Safe Bold</strong>
        and <a href="javascript:alert(1)">BadLink</a>
        and <a href="https://devtype.app">DevType</a></p>
        """
        let sanitized = RichTextCodec.sanitizeHTML(hostileHTML)
        XCTAssertFalse(sanitized.lowercased().contains("<script"))
        XCTAssertFalse(sanitized.lowercased().contains("<img"))
        XCTAssertFalse(sanitized.lowercased().contains("<iframe"))
        XCTAssertFalse(sanitized.lowercased().contains("onclick"))
        XCTAssertFalse(sanitized.lowercased().contains("javascript:"))
        XCTAssertFalse(sanitized.lowercased().contains("url("))

        let attributed = try XCTUnwrap(RichTextCodec.attributedString(fromSanitizedHTML: hostileHTML))
        XCTAssertTrue(attributed.string.contains("Safe Bold"))
        XCTAssertTrue(attributed.string.contains("DevType"))
        XCTAssertFalse(attributed.string.contains("alert"))

        let ns = attributed.string as NSString
        let boldRange = ns.range(of: "Safe Bold")
        let boldFont = try XCTUnwrap(attributed.attribute(.font, at: boldRange.location, effectiveRange: nil) as? NSFont)
        XCTAssertTrue(NSFontManager.shared.traitsOfFont(boldFont).contains(.boldFontMask))

        let linkRange = ns.range(of: "DevType")
        let linkURL = attributed.attribute(.link, at: linkRange.location, effectiveRange: nil) as? URL
        XCTAssertEqual(linkURL?.absoluteString, "https://devtype.app")

        let badLinkRange = ns.range(of: "BadLink")
        XCTAssertNil(attributed.attribute(.link, at: badLinkRange.location, effectiveRange: nil))
    }

    func testTEImporterPreservesRichTextRTFPayload() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-te-rich-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let styled = sampleStyledSignature()
        let rtfData = try XCTUnwrap(RichTextCodec.encodeRTF(styled))

        let plist: [String: Any] = [
            "uuidString": UUID().uuidString,
            "name": "Rich Group",
            "snippetPlists": [
                [
                    "uuidString": UUID().uuidString,
                    "abbreviation": ";richsig",
                    "plainText": styled.string,
                    "richText": rtfData,
                    "label": "Rich Signature",
                    "snippetType": 1,
                    "abbreviationMode": 0,
                    "creationDate": Date(),
                    "modificationDate": Date()
                ],
                [
                    "uuidString": UUID().uuidString,
                    "abbreviation": ";downgraded",
                    "plainText": "Fallback only",
                    "label": "Missing RTF",
                    "snippetType": 1,
                    "abbreviationMode": 0,
                    "creationDate": Date(),
                    "modificationDate": Date()
                ]
            ]
        ]
        let plistData = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try plistData.write(to: dir.appendingPathComponent("group_1.xml"))

        let result = try TEImporter.importFrom(dir)
        XCTAssertEqual(result.snippetCount, 2)
        XCTAssertEqual(result.richTextCount, 1) // Only the missing-RTF snippet was downgraded

        let snippets = try XCTUnwrap(result.groups.first?.snippets)
        let rich = try XCTUnwrap(snippets.first { $0.triggerKeyword == ";richsig" })
        XCTAssertFalse(rich.isPlainText)
        XCTAssertTrue(rich.hasRichText)
        XCTAssertEqual(rich.replacementText, styled.string)
        XCTAssertNotNil(rich.richTextRTFData)

        let downgraded = try XCTUnwrap(snippets.first { $0.triggerKeyword == ";downgraded" })
        XCTAssertTrue(downgraded.isPlainText)
        XCTAssertNil(downgraded.richTextRTFData)
    }

    func testEspansoImporterImportsHTMLAndMarkdownAsRichRTF() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-espanso-rich-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let yaml = """
        matches:
          - trigger: ":htmlsig"
            html: "<script>bad()</script><b>Alex</b> — <a href=\\"https://example.com\\">Site</a>"
          - trigger: ":mdsig"
            markdown: "**Hello** *World* [Docs](https://devtype.app)"
        """
        let file = dir.appendingPathComponent("rich.yml")
        try yaml.write(to: file, atomically: true, encoding: .utf8)

        let result = try EspansoImporter.importFrom(file)
        let snippets = try XCTUnwrap(result.groups.first?.snippets)

        let htmlSnippet = try XCTUnwrap(snippets.first { $0.triggerKeyword == ":htmlsig" })
        XCTAssertFalse(htmlSnippet.isPlainText)
        XCTAssertTrue(htmlSnippet.hasRichText)
        XCTAssertFalse(htmlSnippet.replacementText.contains("bad()"))
        XCTAssertTrue(htmlSnippet.replacementText.contains("Alex"))
        let decodedHTML = try XCTUnwrap(htmlSnippet.richTextRTFData.flatMap(RichTextCodec.decodeRTF))
        let htmlLinkRange = (decodedHTML.string as NSString).range(of: "Site")
        XCTAssertEqual(
            (decodedHTML.attribute(.link, at: htmlLinkRange.location, effectiveRange: nil) as? URL)?.absoluteString,
            "https://example.com"
        )

        let mdSnippet = try XCTUnwrap(snippets.first { $0.triggerKeyword == ":mdsig" })
        XCTAssertFalse(mdSnippet.isPlainText)
        XCTAssertTrue(mdSnippet.hasRichText)
        XCTAssertTrue(mdSnippet.replacementText.contains("Hello"))
        let decodedMD = try XCTUnwrap(mdSnippet.richTextRTFData.flatMap(RichTextCodec.decodeRTF))
        let mdBoldRange = (decodedMD.string as NSString).range(of: "Hello")
        let mdBoldFont = try XCTUnwrap(decodedMD.attribute(.font, at: mdBoldRange.location, effectiveRange: nil) as? NSFont)
        XCTAssertTrue(NSFontManager.shared.traitsOfFont(mdBoldFont).contains(.boldFontMask))
    }
}
