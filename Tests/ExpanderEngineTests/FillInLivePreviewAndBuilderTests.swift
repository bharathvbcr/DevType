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

    // MARK: - Deduplicated named fill-in fields

    func testRepeatedNamedValueFieldsDeduplicateAndRenderAllOccurrences() {
        let context = MacroRenderContext(clipboardText: "")
        let template = "Hi %filltext:name=Customer:default=Ada% (%filltext:name= Customer :default=Ignored%). Plan: %fillpopup:name=Tier:free:pro% / %fillpopup:name=Tier:other%. Notes: %fillarea:name=Notes:default=First% | %fillarea:name=Notes:default=Second%."
        let probe = MacroRenderer.expand(content: template, context: context)

        XCTAssertTrue(probe.needsFillIn)
        XCTAssertEqual(
            probe.fillFields,
            [
                FillField(id: 0, name: "Customer", kind: .text, defaultValue: "Ada"),
                FillField(id: 1, name: "Tier", kind: .popup(options: ["free", "pro"]), defaultValue: ""),
                FillField(id: 2, name: "Notes", kind: .area, defaultValue: "First")
            ]
        )

        // Default values fall back to each canonical first-occurrence default.
        let defaultPreview = MacroRenderer.preview(content: template, fillValues: [:], context: context)
        XCTAssertNil(defaultPreview.failure)
        XCTAssertEqual(defaultPreview.text, "Hi Ada (Ada). Plan: free / free. Notes: First | First.")

        let values: [Int: String] = [0: "Grace", 1: "pro", 2: "Line 1\nLine 2"]
        let preview = MacroRenderer.preview(content: template, fillValues: values, context: context)
        let expanded = MacroRenderer.expand(content: template, fillValues: values, context: context)
        XCTAssertNil(preview.failure)
        XCTAssertEqual(preview.text, "Hi Grace (Grace). Plan: pro / pro. Notes: Line 1\nLine 2 | Line 1\nLine 2.")
        XCTAssertEqual(expanded.text, preview.text)

        let nsText = preview.text as NSString
        XCTAssertEqual(preview.fieldRanges[0]?.map { nsText.substring(with: $0) }, ["Grace", "Grace"])
        XCTAssertEqual(preview.fieldRanges[1]?.map { nsText.substring(with: $0) }, ["pro", "pro"])
        XCTAssertEqual(preview.fieldRanges[2]?.map { nsText.substring(with: $0) }, ["Line 1\nLine 2", "Line 1\nLine 2"])
    }

    func testRepeatedNamedPartFieldsShareOneToggleAndStaySeparateFromValueFields() {
        let context = MacroRenderContext(clipboardText: "")
        let template = "Title: %filltext:name=Footer:default=Hello% %fillpart:name=Footer:default=yes%[Part A]%fillpartend% %fillpart:name=Footer:default=no%[Part B]%fillpartend%"
        let probe = MacroRenderer.expand(content: template, context: context)

        XCTAssertEqual(
            probe.fillFields,
            [
                FillField(id: 0, name: "Footer", kind: .text, defaultValue: "Hello"),
                FillField(id: 1, name: "Footer", kind: .part, defaultValue: "yes")
            ]
        )

        let defaultPreview = MacroRenderer.preview(content: template, fillValues: [:], context: context)
        XCTAssertEqual(defaultPreview.text, "Title: Hello [Part A] [Part B]")
        let defaultNS = defaultPreview.text as NSString
        XCTAssertEqual(defaultPreview.fieldRanges[0]?.map { defaultNS.substring(with: $0) }, ["Hello"])
        XCTAssertEqual(defaultPreview.fieldRanges[1]?.map { defaultNS.substring(with: $0) }, ["[Part A]", "[Part B]"])

        let disabled = MacroRenderer.preview(content: template, fillValues: [0: "Updated", 1: "no"], context: context)
        XCTAssertEqual(disabled.text, "Title: Updated  ")
        let disabledNS = disabled.text as NSString
        XCTAssertEqual(disabled.fieldRanges[0]?.map { disabledNS.substring(with: $0) }, ["Updated"])
        XCTAssertNil(disabled.fieldRanges[1])
    }

    func testUnnamedFillFieldsRemainUnlinkedWithDistinctIDs() {
        let context = MacroRenderContext(clipboardText: "")
        let template = "%filltext:default=A% / %filltext:name=   :default=B% / %filltext:default=C%"
        let probe = MacroRenderer.expand(content: template, context: context)

        XCTAssertEqual(probe.fillFields.map(\.id), [0, 1, 2])
        let preview = MacroRenderer.preview(
            content: template,
            fillValues: [0: "One", 1: "Two", 2: "Three"],
            context: context
        )
        XCTAssertEqual(preview.text, "One / Two / Three")
        let nsText = preview.text as NSString
        XCTAssertEqual(preview.fieldRanges[0]?.map { nsText.substring(with: $0) }, ["One"])
        XCTAssertEqual(preview.fieldRanges[1]?.map { nsText.substring(with: $0) }, ["Two"])
        XCTAssertEqual(preview.fieldRanges[2]?.map { nsText.substring(with: $0) }, ["Three"])
    }

    func testRepeatedFieldWithFirstOccurrenceInsideDisabledPartStillResolvesCanonicalID() {
        let context = MacroRenderContext(clipboardText: "")
        let template = "%fillpart:name=Intro:default=no%Hi %filltext:name=Name:default=Ada%! %fillpartend%Thanks, %filltext:name=Name%!"
        let probe = MacroRenderer.expand(content: template, context: context)

        XCTAssertEqual(
            probe.fillFields,
            [
                FillField(id: 0, name: "Intro", kind: .part, defaultValue: "no"),
                FillField(id: 1, name: "Name", kind: .text, defaultValue: "Ada")
            ]
        )

        let defaultWhenSkipped = MacroRenderer.preview(content: template, fillValues: [0: "no"], context: context)
        XCTAssertEqual(defaultWhenSkipped.text, "Thanks, Ada!")
        let defaultNS = defaultWhenSkipped.text as NSString
        XCTAssertEqual(defaultWhenSkipped.fieldRanges[1]?.map { defaultNS.substring(with: $0) }, ["Ada"])

        let customWhenSkipped = MacroRenderer.preview(content: template, fillValues: [0: "no", 1: "Grace"], context: context)
        XCTAssertEqual(customWhenSkipped.text, "Thanks, Grace!")
        let customNS = customWhenSkipped.text as NSString
        XCTAssertEqual(customWhenSkipped.fieldRanges[1]?.map { customNS.substring(with: $0) }, ["Grace"])

        let enabled = MacroRenderer.expand(content: template, fillValues: [0: "yes", 1: "Grace"], context: context)
        XCTAssertEqual(enabled.text, "Hi Grace! Thanks, Grace!")
    }

    func testEspansoImportedFormWithRepeatedFieldDeduplicatesToSingleInput() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-espanso-dedup-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }

        let yaml = """
        matches:
          - trigger: ":repeat"
            label: "Repeated Form Field"
            form: |
              Hello [[name]], welcome back [[name]]!
            form_fields:
              name:
                default: "Ada"
        """
        try yaml.write(to: dir.appendingPathComponent("forms.yml"), atomically: true, encoding: .utf8)

        let imported = try EspansoImporter.importFrom(dir)
        let snippet = try XCTUnwrap(imported.groups.flatMap(\.snippets).first { $0.triggerKeyword == ":repeat" })

        let context = MacroRenderContext(clipboardText: "")
        let probe = MacroRenderer.expand(content: snippet.replacementText, context: context)
        XCTAssertTrue(probe.needsFillIn)
        XCTAssertEqual(
            probe.fillFields,
            [FillField(id: 0, name: "name", kind: .text, defaultValue: "Ada")]
        )

        let preview = MacroRenderer.preview(
            content: snippet.replacementText,
            fillValues: [0: "Grace"],
            context: context
        )
        let expanded = MacroRenderer.expand(
            content: snippet.replacementText,
            fillValues: [0: "Grace"],
            context: context
        )
        XCTAssertEqual(preview.text.trimmingCharacters(in: .whitespacesAndNewlines), "Hello Grace, welcome back Grace!")
        XCTAssertEqual(expanded.text, preview.text)
        let nsText = preview.text as NSString
        XCTAssertEqual(preview.fieldRanges[0]?.map { nsText.substring(with: $0) }, ["Grace", "Grace"])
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

    /// #147 shares one field between repeated fill-ins with the same name. Keyed on the name alone
    /// within text/area/popup, a later popup reusing a text field's name was folded into the text
    /// field: its options vanished and it rendered the typed text. Same name and same kind still
    /// share a field; a different kind gets its own.
    func testFillInNameReusedWithAnotherKindKeepsItsOwnField() {
        let context = MacroRenderContext(clipboardText: "")
        let template = "%filltext:name=Tier:default=x% / %fillpopup:name=Tier:free:pro:default=pro% / %filltext:name=Tier:default=y%"
        let fields = MacroParser.fillFields(in: MacroParser.parse(template))
        XCTAssertEqual(fields.count, 2)
        XCTAssertEqual(fields.map(\.kind), [.text, .popup(options: ["free", "pro"])])

        let expanded = MacroRenderer.expand(
            content: template,
            fillValues: [0: "typed", 1: "free"],
            context: context
        )
        XCTAssertNil(expanded.failure)
        XCTAssertEqual(expanded.text, "typed / free / typed")
    }

    func testLocateTokenParsesInlineDefaultFillPopupsAndRoundTripsWithoutDuplicates() throws {
        let samples: [(token: String, expected: FillInSpec, canonical: String)] = [
            (
                "%fillpopup:name=When:default=today:tomorrow:next week%",
                FillInSpec(kind: .popup, name: "When", defaultValue: "today", options: ["today", "tomorrow", "next week"]),
                "%fillpopup:name=When:today:tomorrow:next week:default=today%"
            ),
            (
                "%fillpopup:name=When:yesterday:default=today:tomorrow%",
                FillInSpec(kind: .popup, name: "When", defaultValue: "today", options: ["yesterday", "today", "tomorrow"]),
                "%fillpopup:name=When:yesterday:today:tomorrow:default=today%"
            ),
            (
                "%fillpopup:default=today:tomorrow%",
                FillInSpec(kind: .popup, name: "", defaultValue: "today", options: ["today", "tomorrow"]),
                "%fillpopup:name=:today:tomorrow:default=today%"
            )
        ]

        for sample in samples {
            let body = "Ship \(sample.token)!"
            let prefixLen = ("Ship " as NSString).length
            let tokenLen = (sample.token as NSString).length

            let located = try XCTUnwrap(
                FillInBuilder.locateToken(in: body, caretUTF16: prefixLen + tokenLen / 2),
                "Expected to locate \(sample.token)"
            )
            XCTAssertEqual(located.range, NSRange(location: prefixLen, length: tokenLen))
            XCTAssertEqual(located.spec, sample.expected)
            let rebuilt = try located.spec.buildToken()
            XCTAssertEqual(rebuilt, sample.canonical)
            XCTAssertEqual(
                MacroParser.parse(rebuilt),
                [.fillPopup(name: sample.expected.name, options: sample.expected.options, defaultValue: sample.expected.defaultValue)]
            )
        }
    }

    func testTEImporterRoundTripsInlineDefaultFillPopupSnippet() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-te-inline-popup-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }

        let plist: [String: Any] = [
            "name": "TextExpander Popups",
            "uuidString": UUID().uuidString,
            "snippetPlists": [
                [
                    "uuidString": UUID().uuidString,
                    "abbreviation": ";ship",
                    "plainText": "Shipping %fillpopup:name=When:yesterday:default=today:tomorrow%.",
                    "label": "Shipping ETA",
                    "snippetType": 0,
                    "abbreviationMode": 0,
                    "creationDate": Date(),
                    "modificationDate": Date()
                ]
            ]
        ]
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try data.write(to: dir.appendingPathComponent("group_1.xml"))

        let imported = try TEImporter.importFolder(dir)
        let snippet = try XCTUnwrap(imported.groups.flatMap(\.snippets).first { $0.triggerKeyword == ";ship" })
        let context = MacroRenderContext(clipboardText: "")

        let probe = MacroRenderer.expand(content: snippet.replacementText, context: context)
        XCTAssertTrue(probe.needsFillIn)
        XCTAssertEqual(
            probe.fillFields,
            [FillField(id: 0, name: "When", kind: .popup(options: ["yesterday", "today", "tomorrow"]), defaultValue: "today")]
        )

        let defaultPreview = MacroRenderer.preview(content: snippet.replacementText, fillValues: [:], context: context)
        XCTAssertNil(defaultPreview.failure)
        XCTAssertEqual(defaultPreview.text, "Shipping today.")

        let expanded = MacroRenderer.expand(content: snippet.replacementText, fillValues: [0: "tomorrow"], context: context)
        XCTAssertNil(expanded.failure)
        XCTAssertEqual(expanded.text, "Shipping tomorrow.")
    }
}
