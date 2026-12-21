import XCTest
@testable import ExpanderEngine

final class FillInRememberTests: XCTestCase {

    func testParseRememberClauseOnFillTextAndDefaultOptIn() {
        let rememberedTokens = MacroParser.parse("%filltext:name=Customer:remember=yes:default=Acme%")
        XCTAssertEqual(
            rememberedTokens,
            [.fillText(name: "Customer", defaultValue: "Acme", rememberLastValue: true)]
        )
        let rememberedFields = MacroParser.fillFields(in: rememberedTokens)
        XCTAssertEqual(rememberedFields.count, 1)
        XCTAssertEqual(rememberedFields[0].name, "Customer")
        XCTAssertEqual(rememberedFields[0].defaultValue, "Acme")
        XCTAssertTrue(rememberedFields[0].rememberLastValue)

        let defaultTokens = MacroParser.parse("%filltext:name=Customer:default=Acme%")
        XCTAssertEqual(
            defaultTokens,
            [.fillText(name: "Customer", defaultValue: "Acme", rememberLastValue: false)]
        )
        let defaultFields = MacroParser.fillFields(in: defaultTokens)
        XCTAssertEqual(defaultFields.count, 1)
        XCTAssertFalse(defaultFields[0].rememberLastValue)

        let explicitNoTokens = MacroParser.parse("%filltext:name=Customer:remember=no:default=Acme%")
        XCTAssertFalse(MacroParser.fillFields(in: explicitNoTokens)[0].rememberLastValue)
    }

    func testParseRememberClauseOnAllFillInTokenKinds() {
        let template = [
            "%filltext:name=Customer:remember=yes:default=Acme%",
            "%fillarea:name=Notes:remember=yes:default=Line 1%",
            "%fillpopup:name=Product:remember=yes:Core:Pro:default=Pro%",
            "%fillpart:name=Signature:remember=yes:default=yes%Thanks%fillpartend%",
            "%fillcond:name=Tone:remember=yes:Casual:Formal:default=Casual%%fillbranch:Casual%Hi%fillbranch:Formal%Hello%fillcondend%"
        ].joined(separator: "\n")

        let tokens = MacroParser.parse(template)
        let fields = MacroParser.fillFields(in: tokens)
        XCTAssertEqual(fields.count, 5)
        XCTAssertTrue(fields.allSatisfy(\.rememberLastValue))

        // Popup options must not include "remember=yes".
        if case .popup(let options) = fields[2].kind {
            XCTAssertEqual(options, ["Core", "Pro"])
        } else {
            XCTFail("Expected popup field")
        }
        XCTAssertEqual(fields[2].defaultValue, "Pro")

        // Conditional options must not include "remember=yes".
        if case .conditional(let options) = fields[4].kind {
            XCTAssertEqual(options, ["Casual", "Formal"])
        } else {
            XCTFail("Expected conditional field")
        }
        XCTAssertEqual(fields[4].defaultValue, "Casual")
    }

    func testFillInBuilderAndLocateTokenRoundTripRememberFlag() throws {
        let specs: [FillInSpec] = [
            FillInSpec(kind: .text, name: "Customer", defaultValue: "Acme", rememberLastValue: true),
            FillInSpec(kind: .area, name: "Summary", defaultValue: "Details", rememberLastValue: true),
            FillInSpec(kind: .popup, name: "Product", defaultValue: "Pro", options: ["Core", "Pro"], rememberLastValue: true),
            FillInSpec(kind: .part, name: "Footer", includeByDefault: true, content: "Best", rememberLastValue: true),
            FillInSpec(
                kind: .conditional,
                name: "Tone",
                defaultValue: "Formal",
                options: ["Casual", "Formal"],
                branches: [
                    FillInBranch(label: "Casual", content: "Hey"),
                    FillInBranch(label: "Formal", content: "Dear")
                ],
                rememberLastValue: true
            )
        ]

        for spec in specs {
            let built = try spec.buildToken()
            XCTAssertTrue(built.contains(":remember=yes"), "Expected remember=yes in \(built)")
            let located = try XCTUnwrap(FillInBuilder.locateToken(in: built, caretUTF16: 1))
            XCTAssertEqual(located.spec, spec)
            XCTAssertEqual(try located.spec.buildToken(), built)
        }

        // Omitting rememberLastValue keeps the legacy token format unchanged.
        let legacyText = try FillInSpec(kind: .text, name: "Ticket", defaultValue: "").buildToken()
        XCTAssertEqual(legacyText, "%filltext:name=Ticket%")
        let locatedLegacy = try XCTUnwrap(FillInBuilder.locateToken(in: legacyText, caretUTF16: 1))
        XCTAssertFalse(locatedLegacy.spec.rememberLastValue)
    }

    func testMacroParserLiteralPreservesRememberFlag() {
        XCTAssertEqual(
            MacroParser.literal(of: .fillText(name: "Customer", defaultValue: "Acme", rememberLastValue: true)),
            "%filltext:name=Customer:remember=yes:default=Acme%"
        )
        XCTAssertEqual(
            MacroParser.literal(of: .fillText(name: "Customer", defaultValue: "Acme")),
            "%filltext:name=Customer:default=Acme%"
        )
        XCTAssertEqual(
            MacroParser.literal(of: .fillPartStart(name: "Footer", defaultOn: true, rememberLastValue: true)),
            "%fillpart:name=Footer:remember=yes:default=yes%"
        )
    }

    func testMacroRendererPreservesRememberLastValueOnDynamicDefaultFields() {
        let template = "Client: %filltext:name=Customer:remember=yes:default={{clipboard}}%"
        let result = MacroRenderer.expand(
            content: template,
            clipboardText: "FreshClip"
        )
        XCTAssertTrue(result.needsFillIn)
        XCTAssertEqual(result.fillFields.count, 1)
        XCTAssertEqual(result.fillFields[0].defaultValue, "FreshClip")
        XCTAssertEqual(result.fillFields[0].rawDefaultValue, "{{clipboard}}")
        XCTAssertTrue(result.fillFields[0].hasDynamicDefault)
        XCTAssertTrue(result.fillFields[0].rememberLastValue)
    }
}
