import XCTest
@testable import ExpanderEngine

final class FillInBuilderTests: XCTestCase {
    func testFillTextWithEmptyDefault() {
        let result = FillInBuilder.fillText(name: "first_name", defaultValue: "")
        XCTAssertEqual(result, "%filltext:name=first_name%")
    }

    func testFillTextWithDefaultValueAndSanitization() {
        let result = FillInBuilder.fillText(name: "user:name%", defaultValue: "Alice%Smith")
        XCTAssertEqual(result, "%filltext:name=username:default=Alice%%Smith%")
    }

    func testFillAreaWithEmptyDefault() {
        let result = FillInBuilder.fillArea(name: "notes", defaultValue: "")
        XCTAssertEqual(result, "%fillarea:name=notes%")
    }

    func testFillAreaWithDefaultValue() {
        let result = FillInBuilder.fillArea(name: "address", defaultValue: "123 Main St")
        XCTAssertEqual(result, "%fillarea:name=address:default=123 Main St%")
    }

    func testFillPopupWithoutDefault() {
        let result = FillInBuilder.fillPopup(name: "role", options: ["Admin", "User", "Guest"], defaultValue: "")
        XCTAssertEqual(result, "%fillpopup:name=role:Admin:User:Guest%")
    }

    func testFillPopupWithDefaultAndSanitization() {
        let result = FillInBuilder.fillPopup(name: "status:code%", options: ["opt:1%", "opt:2%"], defaultValue: "opt1%")
        XCTAssertEqual(result, "%fillpopup:name=statuscode:opt1:opt2:default=opt1%")
    }

    func testFillPopupWithEmptyOptionsFilteredOut() {
        let result = FillInBuilder.fillPopup(name: "choose", options: [":", "%", "Valid"], defaultValue: "")
        XCTAssertEqual(result, "%fillpopup:name=choose:Valid%")
    }

    func testContentIsRepresentable() {
        XCTAssertTrue(FillInBuilder.contentIsRepresentable("Hello 50% discount"))
        XCTAssertTrue(FillInBuilder.contentIsRepresentable("Double %% percent"))
        XCTAssertFalse(FillInBuilder.contentIsRepresentable("Bad %fillpartend% marker"))
        XCTAssertFalse(FillInBuilder.contentIsRepresentable("Bad %fillpart: name=x% marker"))
        XCTAssertFalse(FillInBuilder.contentIsRepresentable("Bad %case:upper% marker"))
        XCTAssertFalse(FillInBuilder.contentIsRepresentable("Bad %caseend% marker"))
    }

    func testFillPartSuccess() throws {
        let yes = try FillInBuilder.fillPart(name: "greeting", includeByDefault: true, content: "Hello World")
        XCTAssertEqual(yes, "%fillpart:name=greeting:default=yes%Hello World%fillpartend%")

        let no = try FillInBuilder.fillPart(name: "legal:footer%", includeByDefault: false, content: "All rights reserved.")
        XCTAssertEqual(no, "%fillpart:name=legalfooter:default=no%All rights reserved.%fillpartend%")
    }

    func testFillPartDefaultFlagKeepsPlaceholdersAndStripsClauseMarkers() throws {
        let token = try FillInBuilder.fillPart(
            name: "⟦Section⟧",
            defaultFlag: "⟦ye:s%⟧",
            content: "\n⟦⟧\n"
        )
        XCTAssertEqual(token, "%fillpart:name=⟦Section⟧:default=⟦yes⟧%\n⟦⟧\n%fillpartend%")
    }

    func testFillPartDefaultFlagRejectsUnrepresentableContent() {
        XCTAssertThrowsError(
            try FillInBuilder.fillPart(
                name: "nested",
                defaultFlag: "yes",
                content: "prefix %fillpartend% suffix"
            )
        ) { error in
            XCTAssertEqual(error as? FillInBuilder.BuilderError, .contentNotRepresentable)
        }
    }

    func testFillPartRejectsUnrepresentableContent() {
        XCTAssertThrowsError(
            try FillInBuilder.fillPart(name: "nested", includeByDefault: true, content: "prefix %case:upper% suffix")
        ) { error in
            XCTAssertEqual(error as? FillInBuilder.BuilderError, .contentNotRepresentable)
        }
    }

    // MARK: - Inline & trailing default= fillpopup parsing

    func testParseFillPopupInlineDefaultInFirstMiddleAndLastPositions() {
        XCTAssertEqual(
            MacroParser.parse("%fillpopup:name=When:default=today:tomorrow:next week%"),
            [.fillPopup(name: "When", options: ["today", "tomorrow", "next week"], defaultValue: "today")]
        )
        XCTAssertEqual(
            MacroParser.parse("%fillpopup:name=When:yesterday:default=today:tomorrow%"),
            [.fillPopup(name: "When", options: ["yesterday", "today", "tomorrow"], defaultValue: "today")]
        )
        XCTAssertEqual(
            MacroParser.parse("%fillpopup:name=When:yesterday:tomorrow:default=today%"),
            [.fillPopup(name: "When", options: ["yesterday", "tomorrow", "today"], defaultValue: "today")]
        )
    }

    func testParseFillPopupUnnamedStartingWithDefault() {
        XCTAssertEqual(
            MacroParser.parse("%fillpopup:default=today:tomorrow%"),
            [.fillPopup(name: "", options: ["today", "tomorrow"], defaultValue: "today")]
        )
    }

    func testParseFillPopupLegacyTrailingDefaultAvoidsDuplicates() {
        let token = FillInBuilder.fillPopup(name: "Tier", options: ["free", "pro"], defaultValue: "pro")
        XCTAssertEqual(token, "%fillpopup:name=Tier:free:pro:default=pro%")
        XCTAssertEqual(
            MacroParser.parse(token),
            [.fillPopup(name: "Tier", options: ["free", "pro"], defaultValue: "pro")]
        )
        XCTAssertEqual(
            MacroParser.literal(of: .fillPopup(name: "Tier", options: ["free", "pro"], defaultValue: "pro")),
            "%fillpopup:name=Tier:free:pro:default=pro%"
        )
    }

    func testParseFillPopupMultipleAndEmptyDefaultSegmentsAndSizingHints() {
        XCTAssertEqual(
            MacroParser.parse("%fillpopup:name=When:width=120:height=40:default=:default=today:tomorrow:default=next week:today%"),
            [.fillPopup(name: "When", options: ["today", "tomorrow", "next week"], defaultValue: "today")]
        )
        XCTAssertEqual(
            MacroParser.parse("%fillpopup:name=Tier:free:pro:default=%"),
            [.fillPopup(name: "Tier", options: ["free", "pro"], defaultValue: "")]
        )
    }

    func testFillTextDefaultStillPreservesColons() {
        XCTAssertEqual(
            MacroParser.parse("%filltext:name=URL:default=https://example.com:8080%"),
            [.fillText(name: "URL", defaultValue: "https://example.com:8080")]
        )
    }

    func testPreviewAndSpeechRendererRespectInlineFillPopupDefault() {
        let template = "Meet %fillpopup:name=When:yesterday:default=today:tomorrow%."
        XCTAssertEqual(MacroPreview.render(template), "Meet today.")
        XCTAssertEqual(SpeechMacroRenderer(labels: .init()).render(template), "Meet today.")
    }

    // MARK: - #312 behaviour changes, pinned (round 17 integration)

    /// #312: a trailing `default=` that names no listed option now also becomes an option, so
    /// the popup can actually offer its own default (TextExpander shows the default as a choice).
    func testTrailingDefaultThatIsNotListedJoinsTheOptions() {
        XCTAssertEqual(
            MacroParser.parse("%fillpopup:name=Size:S:M:default=L%"),
            [.fillPopup(name: "Size", options: ["S", "M", "L"], defaultValue: "L")]
        )
    }

    /// #312: `:` separates popup options, so a default written with one is split rather than
    /// read whole: `default=x:y` is default `x` with a further option `y`.
    func testPopupDefaultContainingAColonIsSplitIntoOptions() {
        XCTAssertEqual(
            MacroParser.parse("%fillpopup:name=T:a:default=x:y%"),
            [.fillPopup(name: "T", options: ["a", "x", "y"], defaultValue: "x")]
        )
    }

    /// The builder strips `:` from a popup default the same way it does from options, so what
    /// it writes reads back with the same default and no invented option.
    func testBuiltPopupWithAColonInItsDefaultRoundTrips() {
        let token = FillInBuilder.fillPopup(name: "Port", options: ["80", "8080"], defaultValue: "80:80")
        XCTAssertEqual(
            MacroParser.parse(token),
            [.fillPopup(name: "Port", options: ["80", "8080"], defaultValue: "8080")]
        )
    }

    /// A conditional header that lists only its default still takes its options from the
    /// `%fillbranch:` labels, and an inline default in a header that does list options is one
    /// of them at the position it was written.
    func testConditionalHeaderInlineDefaultIsABranchOption() {
        let tokens = MacroParser.parse(
            "%fillcond:name=Tone:default=Casual:Formal%%fillbranch:Formal%Dear%fillbranch:Casual%Hi%fillcondend%"
        )
        XCTAssertEqual(tokens.first, .fillCondStart(name: "Tone", options: ["Casual", "Formal"], defaultValue: "Casual"))
        XCTAssertEqual(
            MacroParser.parse("%fillcond:name=Tone:default=Casual%%fillbranch:Formal%Dear%fillcondend%").first,
            .fillCondStart(name: "Tone", options: [], defaultValue: "Casual")
        )
    }

    /// Fill-in macros written back to back (as the Fill-In Builder composes sections) stay two
    /// macros: `%%` before a fill keyword or section marker is a terminator, not an escape.
    func testBackToBackFillInsAreNotReadAsAnEscapedPercent() {
        XCTAssertEqual(
            MacroParser.parse("%filltext:name=A%%filltext:name=B%"),
            [.fillText(name: "A", defaultValue: ""), .fillText(name: "B", defaultValue: "")]
        )
        XCTAssertEqual(
            MacroParser.parse("%fillpart:name=P:default=yes%%filltext:name=X:default=1%%fillpartend%"),
            [.fillPartStart(name: "P", defaultOn: true), .fillText(name: "X", defaultValue: "1"), .fillPartEnd]
        )
        // An ordinary escaped percent is unchanged.
        XCTAssertEqual(
            MacroParser.parse("%filltext:name=D:default=50%%off%"),
            [.fillText(name: "D", defaultValue: "50%off")]
        )
    }

    /// A built conditional whose default label carried a `:` reads back with that same label
    /// as its default instead of a truncated one plus a phantom branch option.
    func testBuiltConditionalDefaultWithAColonRoundTrips() throws {
        let token = try FillInBuilder.fillConditional(
            name: "Mode",
            branches: [FillInBranch(label: "a:b", content: "one"), FillInBranch(label: "c", content: "two")],
            defaultBranch: "a:b"
        )
        XCTAssertEqual(
            MacroParser.parse(token).first,
            .fillCondStart(name: "Mode", options: ["ab", "c"], defaultValue: "ab")
        )
    }

    func testFillTextAndFillAreaRoundTripDynamicMustacheAndPercentDefaults() throws {
        let textToken = FillInBuilder.fillText(name: "Due", defaultValue: "{{date:iso:+7d}} (50% off)")
        XCTAssertEqual(textToken, "%filltext:name=Due:default={{date:iso:+7d}} (50%% off)%")
        XCTAssertEqual(
            MacroParser.parse(textToken),
            [.fillText(name: "Due", defaultValue: "{{date:iso:+7d}} (50% off)")]
        )
        let locatedText = try XCTUnwrap(FillInBuilder.locateToken(in: "Prefix \(textToken) suffix", caretUTF16: 12))
        XCTAssertEqual(locatedText.spec.kind, .text)
        XCTAssertEqual(locatedText.spec.name, "Due")
        XCTAssertEqual(locatedText.spec.defaultValue, "{{date:iso:+7d}} (50% off)")

        let areaToken = FillInBuilder.fillArea(name: "Notes", defaultValue: "Rate: 100%\nDate: {{date:iso:+7d}}")
        XCTAssertEqual(areaToken, "%fillarea:name=Notes:default=Rate: 100%%\nDate: {{date:iso:+7d}}%")
        XCTAssertEqual(
            MacroParser.parse(areaToken),
            [.fillArea(name: "Notes", defaultValue: "Rate: 100%\nDate: {{date:iso:+7d}}")]
        )
        let locatedArea = try XCTUnwrap(FillInBuilder.locateToken(in: areaToken, caretUTF16: 5))
        XCTAssertEqual(locatedArea.spec.kind, .area)
        XCTAssertEqual(locatedArea.spec.name, "Notes")
        XCTAssertEqual(locatedArea.spec.defaultValue, "Rate: 100%\nDate: {{date:iso:+7d}}")
    }
}
