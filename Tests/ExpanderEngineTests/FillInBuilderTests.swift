import XCTest
@testable import ExpanderEngine

final class FillInBuilderTests: XCTestCase {
    func testFillTextWithEmptyDefault() {
        let result = FillInBuilder.fillText(name: "first_name", defaultValue: "")
        XCTAssertEqual(result, "%filltext:name=first_name%")
    }

    func testFillTextWithDefaultValueAndSanitization() {
        let result = FillInBuilder.fillText(name: "user:name%", defaultValue: "Alice%Smith")
        XCTAssertEqual(result, "%filltext:name=username:default=AliceSmith%")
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
}
