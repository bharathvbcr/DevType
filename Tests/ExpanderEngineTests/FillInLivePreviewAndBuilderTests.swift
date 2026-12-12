import Foundation
import XCTest
@testable import ExpanderEngine

final class FillInLivePreviewAndBuilderTests: XCTestCase {

    // MARK: - MacroRenderer.preview side-effect freedom & context reuse

    func testPreviewPeeksCountersWithoutIncrementingAcrossMultipleEdits() throws {
        let suite = "devtype.fillin.preview.counter.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let counters = MacroCounterStore(defaults: defaults)
        let env = MacroEnvironment(
            locale: Locale(identifier: "en_US_POSIX"),
            timeZone: try XCTUnwrap(TimeZone(secondsFromGMT: 0)),
            counters: counters
        )
        let context = MacroRenderContext(
            clipboardText: "CLIP",
            now: Date(timeIntervalSince1970: 0),
            environment: env
        )
        let template = "Ticket #%counter:ticket% / {{counter:ticket}} for %filltext:name=Customer:default=Ada% ({{date:yyyy}} {{clipboard}})"

        // Simulate discovery + 5 live preview edits
        let probe = MacroRenderer.expand(content: template, context: context)
        XCTAssertTrue(probe.needsFillIn)
        XCTAssertEqual(counters.value(for: "ticket"), 0)

        for name in ["Ada", "Grace", "Linus", "Ken", "Margaret"] {
            let preview = MacroRenderer.preview(
                content: template,
                fillValues: [0: name],
                context: context
            )
            XCTAssertNil(preview.failure)
            XCTAssertEqual(
                preview.text,
                "Ticket #1 / 1 for \(name) (1970 CLIP)",
                "Preview should peek the next counter value consistently without advancing it"
            )
            XCTAssertEqual(counters.value(for: "ticket"), 0)
        }

        // Final expansion increments the counter once and matches the previewed value
        let final = MacroRenderer.expand(
            content: template,
            fillValues: [0: "Margaret"],
            context: context
        )
        XCTAssertNil(final.failure)
        XCTAssertEqual(final.text, "Ticket #1 / 1 for Margaret (1970 CLIP)")
        XCTAssertEqual(counters.value(for: "ticket"), 1)
    }

    func testPreviewReusesTriggerCaseShapeAndReturnsAccurateFieldRanges() {
        let context = MacroRenderContext(clipboardText: "")
        // Grammar (MacroParser): `default=` is the last clause, and `%%` inside a macro body is an
        // escaped percent, so adjacent macros need a separator between them.
        let template = "hello %filltext:name=Name:default=world% — %fillpopup:name=Tier:free:pro:default=pro% %fillpart:name=Note:default=yes%(see %fillarea:name=Body:default=details%)%fillpartend%"
        let values: [Int: String] = [0: "alice", 1: "pro", 2: "yes", 3: "line 1\nline 2"]

        let preview = MacroRenderer.preview(
            content: template,
            fillValues: values,
            context: context,
            caseShape: .allUpper
        )
        XCTAssertNil(preview.failure)
        // The trigger's case shapes template text only; typed fill-in values stay as entered,
        // exactly as the real expansion renders them.
        XCTAssertEqual(preview.text, "HELLO alice — pro (SEE line 1\nline 2)")
        let expanded = MacroRenderer.expand(
            content: template,
            fillValues: values,
            context: context,
            caseShape: .allUpper
        )
        XCTAssertEqual(preview.text, expanded.text)

        let nsText = preview.text as NSString
        XCTAssertEqual(preview.fieldRanges[0]?.map { nsText.substring(with: $0) }, ["alice"])
        XCTAssertEqual(preview.fieldRanges[1]?.map { nsText.substring(with: $0) }, ["pro"])
        XCTAssertEqual(preview.fieldRanges[2]?.map { nsText.substring(with: $0) }, ["(SEE line 1\nline 2)"])
        XCTAssertEqual(preview.fieldRanges[3]?.map { nsText.substring(with: $0) }, ["line 1\nline 2"])
    }

    func testPreviewOmitsFieldRangeWhenOptionalPartIsDisabled() {
        let context = MacroRenderContext(clipboardText: "")
        let template = "Intro%fillpart:name=Footer:default=yes%\nFooter text%fillpartend%"

        let enabled = MacroRenderer.preview(content: template, fillValues: [0: "yes"], context: context)
        XCTAssertEqual(enabled.text, "Intro\nFooter text")
        XCTAssertEqual(enabled.fieldRanges[0]?.count, 1)

        let disabled = MacroRenderer.preview(content: template, fillValues: [0: "no"], context: context)
        XCTAssertEqual(disabled.text, "Intro")
        XCTAssertNil(disabled.fieldRanges[0])
    }

    // MARK: - FillInBuilder.locateToken & FillInSpec round-trip

    func testLocateTokenParsesAllFourFillInKindsAndRoundTrips() throws {
        let textToken = FillInBuilder.fillText(name: "First Name", defaultValue: "Ada")
        let areaToken = FillInBuilder.fillArea(name: "Summary", defaultValue: "Line 1\nLine 2")
        let popupToken = FillInBuilder.fillPopup(name: "Status", options: ["Open", "Closed"], defaultValue: "Closed")
        let partToken = try FillInBuilder.fillPart(name: "Signature", includeByDefault: false, content: "Best regards")

        let samples: [(String, FillInSpec)] = [
            (textToken, FillInSpec(kind: .text, name: "First Name", defaultValue: "Ada")),
            (areaToken, FillInSpec(kind: .area, name: "Summary", defaultValue: "Line 1\nLine 2")),
            (popupToken, FillInSpec(kind: .popup, name: "Status", defaultValue: "Closed", options: ["Open", "Closed"])),
            (partToken, FillInSpec(kind: .part, name: "Signature", includeByDefault: false, content: "Best regards")),
        ]

        for (token, expectedSpec) in samples {
            let body = "Prefix \(token) Suffix"
            let prefixLen = ("Prefix " as NSString).length
            let tokenLen = (token as NSString).length
            let midCaret = prefixLen + max(1, tokenLen / 2)

            let located = try XCTUnwrap(
                FillInBuilder.locateToken(in: body, caretUTF16: midCaret),
                "Expected to locate \(token)"
            )
            XCTAssertEqual(located.range, NSRange(location: prefixLen, length: tokenLen))
            XCTAssertEqual(located.spec, expectedSpec)
            XCTAssertEqual(try located.spec.buildToken(), token)

            // Caret outside token returns nil
            XCTAssertNil(FillInBuilder.locateToken(in: body, caretUTF16: 0))
            XCTAssertNil(FillInBuilder.locateToken(in: body, caretUTF16: (body as NSString).length))
        }
    }

    func testLocateTokenPrefersInnermostFillInNestedInsideFillPart() throws {
        let inner = "%filltext:name=Name:default=Ada%"
        let part = "%fillpart:name=Greeting:default=yes%Hi \(inner)!%fillpartend%"
        let body = "Start \(part) End"

        let nsBody = body as NSString
        let innerRange = nsBody.range(of: inner)
        let partRange = nsBody.range(of: part)

        // Caret inside inner %filltext% selects inner token
        let locatedInner = try XCTUnwrap(
            FillInBuilder.locateToken(in: body, caretUTF16: innerRange.location + 4)
        )
        XCTAssertEqual(locatedInner.range, innerRange)
        XCTAssertEqual(locatedInner.spec.kind, .text)
        XCTAssertEqual(locatedInner.spec.name, "Name")
        XCTAssertEqual(locatedInner.spec.defaultValue, "Ada")

        // Caret in outer %fillpart% header selects the whole part token
        let locatedOuter = try XCTUnwrap(
            FillInBuilder.locateToken(in: body, caretUTF16: partRange.location + 5)
        )
        XCTAssertEqual(locatedOuter.range, partRange)
        XCTAssertEqual(locatedOuter.spec.kind, .part)
        XCTAssertEqual(locatedOuter.spec.name, "Greeting")
        XCTAssertEqual(locatedOuter.spec.includeByDefault, true)
        XCTAssertEqual(locatedOuter.spec.content, "Hi \(inner)!")
    }

    func testFillInSpecBuildTokenThrowsForUnrepresentablePartContent() {
        let invalid = FillInSpec(
            kind: .part,
            name: "Bad",
            includeByDefault: true,
            content: "Before %fillpartend% after"
        )
        XCTAssertFalse(FillInBuilder.contentIsRepresentable(invalid.content))
        XCTAssertThrowsError(try invalid.buildToken()) { error in
            XCTAssertEqual(error as? FillInBuilder.BuilderError, .contentNotRepresentable)
        }
    }
}
