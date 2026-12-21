import Foundation
import XCTest
@testable import ExpanderEngine

final class MacroTransformChainTests: XCTestCase {

    // MARK: - Single Transform Semantics & Aliases

    func testTrimPercentEncodedAndJsonEncodedAliases() {
        XCTAssertEqual(TextCaseTransform.named("trim"), .trim)
        XCTAssertEqual(TextCaseTransform.named("  TRIM  "), .trim)

        for alias in ["percent-encoded", "percent-encode", "PERCENT-ENCODED", "urlencode", "URLENCODE", "url-encode"] {
            XCTAssertEqual(TextCaseTransform.named(alias), .percentEncoded, "alias: \(alias)")
        }

        for alias in ["json-encoded", "json-encode", "JSON-ENCODED", "json", "JSON"] {
            XCTAssertEqual(TextCaseTransform.named(alias), .jsonEncoded, "alias: \(alias)")
        }

        XCTAssertEqual(
            TextCaseTransform.chain(named: "trim | lower | percent-encoded"),
            [.trim, .lower, .percentEncoded]
        )
        XCTAssertEqual(
            TextCaseTransform.chain(named: "TRIM|JSON"),
            [.trim, .jsonEncoded]
        )
        XCTAssertNil(TextCaseTransform.chain(named: ""))
        XCTAssertNil(TextCaseTransform.chain(named: "trim |"))
        XCTAssertNil(TextCaseTransform.chain(named: "| trim"))
        XCTAssertNil(TextCaseTransform.chain(named: "trim | unknown"))
    }

    func testTrimTransformCoversWhitespaceNewlinesAndUnicode() {
        XCTAssertEqual(TextCaseTransform.trim.apply(to: "  hello world  "), "hello world")
        XCTAssertEqual(TextCaseTransform.trim.apply(to: "\r\n\t hello \n world \t\r\n"), "hello \n world")
        XCTAssertEqual(TextCaseTransform.trim.apply(to: "   \t\n  "), "")
        XCTAssertEqual(TextCaseTransform.trim.apply(to: ""), "")
        XCTAssertEqual(TextCaseTransform.trim.apply(to: "\u{00A0}  café 😀  \n"), "café 😀")
    }

    func testPercentEncodedUsesRFC3986UnreservedCharacters() {
        let unreserved = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"
        XCTAssertEqual(TextCaseTransform.percentEncoded.apply(to: unreserved), unreserved)
        XCTAssertEqual(TextCaseTransform.percentEncoded.apply(to: "hello world"), "hello%20world")
        XCTAssertEqual(
            TextCaseTransform.percentEncoded.apply(to: "a/b?c=1&d=2+3#frag%"),
            "a%2Fb%3Fc%3D1%26d%3D2%2B3%23frag%25"
        )
        XCTAssertEqual(TextCaseTransform.percentEncoded.apply(to: "café"), "caf%C3%A9")
        XCTAssertEqual(TextCaseTransform.percentEncoded.apply(to: "😀"), "%F0%9F%98%80")
        XCTAssertEqual(TextCaseTransform.percentEncoded.apply(to: "line1\nline2"), "line1%0Aline2")
    }

    func testJsonEncodedEscapesStringContentWithoutOuterQuotes() {
        XCTAssertEqual(
            TextCaseTransform.jsonEncoded.apply(to: "He said \"hello\"\\world"),
            "He said \\\"hello\\\"\\\\world"
        )
        XCTAssertEqual(
            TextCaseTransform.jsonEncoded.apply(to: "a\nb\rc\td\u{0008}e\u{000C}f"),
            "a\\nb\\rc\\td\\be\\ff"
        )
        XCTAssertEqual(
            TextCaseTransform.jsonEncoded.apply(to: "\u{0000}\u{0001}\u{001F}"),
            "\\u0000\\u0001\\u001f"
        )
        // Forward slash and non-ASCII Unicode stay unescaped, and no outer quotes are added.
        XCTAssertEqual(
            TextCaseTransform.jsonEncoded.apply(to: "https://example.com/café 😀"),
            "https://example.com/café 😀"
        )
    }

    // MARK: - Ordered Chains in Mustache & Block Syntax

    func testOrderedTransformChainsEvaluateStrictlyLeftToRight() {
        let env = MacroEnvironment(locale: Locale(identifier: "en_US_POSIX"))

        // trim -> lower -> percent-encoded strips spaces before encoding
        let trimmedThenEncoded = DynamicTemplateEngine.shared.resolve(
            "{{trim | lower | percent-encoded:  Hello World  }}",
            environment: env
        )
        XCTAssertEqual(trimmedThenEncoded.text, "hello%20world")
        XCTAssertNil(trimmedThenEncoded.failure)

        // percent-encoded -> trim encodes leading/trailing spaces into %20, so trim is a no-op
        let encodedThenTrimmed = DynamicTemplateEngine.shared.resolve(
            "{{percent-encoded | trim:  Hi  }}",
            environment: env
        )
        XCTAssertEqual(encodedThenTrimmed.text, "%20%20Hi%20%20")
        XCTAssertNil(encodedThenTrimmed.failure)

        // Block syntax with fill-in and chain
        let blockResult = MacroRenderer.expand(
            content: "%case:trim | lower | json-encoded%%filltext:name=Msg%%caseend%",
            fillValues: [0: "  Line \"1\"\nLine 2  "],
            clipboardText: "",
            environment: env
        )
        XCTAssertEqual(blockResult.text, "line \\\"1\\\"\\nline 2")
        XCTAssertNil(blockResult.failure)

        // Mustache alias syntax
        let aliasResult = DynamicTemplateEngine.shared.resolve(
            "{{urlencode:a & b}} / {{json:a\"b}}",
            environment: env
        )
        XCTAssertEqual(aliasResult.text, "a%20%26%20b / a\\\"b")
    }

    func testParsersPreserveSingleCasesAndEmitChainCasesForMultipleModifiers() {
        XCTAssertEqual(
            MacroParser.parse("%case:trim%  hi  %caseend%"),
            [.caseStart(.trim), .text("  hi  "), .caseEnd]
        )
        XCTAssertEqual(
            MacroParser.parse("%case:trim | lower | percent-encoded%x%caseend%"),
            [.caseChainStart([.trim, .lower, .percentEncoded]), .text("x"), .caseEnd]
        )
        XCTAssertEqual(
            MacroParser.literal(of: .caseChainStart([.trim, .percentEncoded])),
            "%case:trim | percent-encoded%"
        )
        XCTAssertFalse(MacroParser.placesContentAfterKey(.caseChainStart([.trim, .upper])))

        XCTAssertEqual(
            MustacheTagParser.parse(body: "trim | lower:  Hi  ", bodyRange: NSRange(location: 2, length: 19)),
            .transformChain([.trim, .lower], innerRange: NSRange(location: 15, length: 6))
        )
        XCTAssertEqual(
            MustacheTagParser.parse(body: "trim | unknown:hi"),
            .unknown(name: "trim | unknown", spec: "hi")
        )
    }

    // MARK: - UTF-16 Cursor, Key Anchor, and Field Range Mapping

    func testCursorKeyAndFieldRangeMappingAcrossTrimAndEncodingTransforms() {
        let env = MacroEnvironment(locale: Locale(identifier: "en_US_POSIX"))

        // Trim shrinks leading/trailing whitespace around cursor
        let trimmedCursor = MacroRenderer.expand(
            content: "prefix %case:trim%  ab%|cd  %caseend% suffix",
            clipboardText: "",
            environment: env
        )
        XCTAssertEqual(trimmedCursor.text, "prefix abcd suffix")
        XCTAssertEqual(trimmedCursor.cursorOffset, "prefix ab".utf16.count)
        XCTAssertNil(trimmedCursor.failure)

        // Cursor inside leading trimmed whitespace clamps cleanly to the start of trimmed content
        let leadingTrimCursor = MacroRenderer.expand(
            content: "x%case:trim% %| hello %caseend%y",
            clipboardText: "",
            environment: env
        )
        XCTAssertEqual(leadingTrimCursor.text, "xhelloy")
        XCTAssertEqual(leadingTrimCursor.cursorOffset, "x".utf16.count)
        XCTAssertNil(leadingTrimCursor.failure)

        // All-whitespace trim with cursor stays in bounds
        let emptyTrimCursor = MacroRenderer.expand(
            content: "[%case:trim% %| %caseend%]",
            clipboardText: "",
            environment: env
        )
        XCTAssertEqual(emptyTrimCursor.text, "[]")
        XCTAssertEqual(emptyTrimCursor.cursorOffset, 1)
        XCTAssertNil(emptyTrimCursor.failure)

        // Percent-encoding expands spaces and emoji before cursor
        let encodedCursor = DynamicTemplateEngine.shared.resolve(
            "{{percent-encoded:a 😀{{cursor}}b}}",
            environment: env
        )
        XCTAssertEqual(encodedCursor.text, "a%20%F0%9F%98%80b")
        XCTAssertEqual(encodedCursor.cursorOffset, "a%20%F0%9F%98%80".utf16.count)
        XCTAssertNil(encodedCursor.failure)

        // JSON-encoding expands quotes and newlines before cursor in a chain
        let chainedCursor = MacroRenderer.expand(
            content: "%case:trim | json-encoded%  \"hi\"\n%|end  %caseend%",
            clipboardText: "",
            environment: env
        )
        XCTAssertEqual(chainedCursor.text, "\\\"hi\\\"\\nend")
        XCTAssertEqual(chainedCursor.cursorOffset, "\\\"hi\\\"\\n".utf16.count)
        XCTAssertNil(chainedCursor.failure)

        // Key anchor inside transformed block maps accurately
        let keyMapped = MacroRenderer.expand(
            content: "%case:trim | percent-encoded%  a b%key:tab%c  %caseend%",
            clipboardText: "",
            environment: env
        )
        XCTAssertEqual(keyMapped.text, "a%20bc")
        XCTAssertEqual(keyMapped.segments, [
            .text("a%20b", literalRanges: [NSRange(location: 0, length: 5)]),
            .key("tab"),
            .text("c", literalRanges: [NSRange(location: 0, length: 1)])
        ])
        XCTAssertNil(keyMapped.failure)

        // Fill-in field ranges map accurately across trim + percent-encoded
        let preview = MacroRenderer.preview(
            content: "q=%case:trim | percent-encoded%  %filltext:name=Term%  %caseend%",
            fillValues: [0: "a b"],
            environment: env
        )
        XCTAssertEqual(preview.text, "q=a%20b")
        XCTAssertEqual(preview.fieldRanges[0], [NSRange(location: 2, length: 5)])
        XCTAssertNil(preview.failure)
    }

    // MARK: - Preview, Speech, Limits, and Macro Palette

    func testPreviewAndSpeechRenderNewTransformsAndChainsConsistently() {
        let preview = MacroPreview.render("%case:trim | lower | percent-encoded%  Hello World  %caseend%")
        XCTAssertEqual(preview, "hello%20world")

        let speech = SpeechMacroRenderer(
            labels: SpeechMacroRenderer.Labels(),
            locale: Locale(identifier: "en_US_POSIX")
        )
        XCTAssertEqual(
            speech.render("%case:trim | lower | json-encoded%  Say \"Hi\"  %caseend%"),
            "say \\\"hi\\\""
        )
        XCTAssertEqual(
            speech.render("{{trim | percent-encoded:  a b  }}"),
            "a%20b"
        )
    }

    func testPreviewRemainsBoundedOnLargeChainedTransform() {
        let large = String(repeating: "a ", count: 60_000)
        let template = "%case:trim | upper | percent-encoded%\(large)%caseend%"
        let rendered = MacroPreview.render(template)
        XCTAssertFalse(rendered.isEmpty)
    }

    func testPaletteExposesTrimPercentEncodedAndJsonEncoded() throws {
        for transform in [TextCaseTransform.trim, .percentEncoded, .jsonEncoded] {
            let teEntry = try XCTUnwrap(
                PaletteMacroTable.all.first { $0.id == "case.te.\(transform.rawValue)" }
            )
            let mustacheEntry = try XCTUnwrap(
                PaletteMacroTable.all.first { $0.id == "case.mustache.\(transform.rawValue)" }
            )
            XCTAssertEqual(teEntry.category, .textTransforms)
            XCTAssertEqual(mustacheEntry.category, .textTransforms)
            XCTAssertFalse(teEntry.example.isEmpty)
            XCTAssertFalse(mustacheEntry.example.isEmpty)
        }

        let trimMustache = try XCTUnwrap(PaletteMacroTable.all.first { $0.id == "case.mustache.trim" })
        XCTAssertEqual(trimMustache.example, "sample text")

        let percentMustache = try XCTUnwrap(PaletteMacroTable.all.first { $0.id == "case.mustache.percent-encoded" })
        XCTAssertEqual(percentMustache.example, "sample%20text")

        let jsonMustache = try XCTUnwrap(PaletteMacroTable.all.first { $0.id == "case.mustache.json-encoded" })
        XCTAssertEqual(jsonMustache.example, "say \\\"hi\\\"")
    }
}
