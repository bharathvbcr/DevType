import Foundation
import XCTest
@testable import ExpanderEngine

final class FillDateTests: XCTestCase {
    private static let fixedNow: Date = {
        var components = DateComponents()
        components.calendar = Calendar(identifier: .gregorian)
        components.timeZone = TimeZone(secondsFromGMT: 0)
        components.year = 2_026
        components.month = 3
        components.day = 15
        components.hour = 9
        components.minute = 30
        components.second = 0
        return components.date!
    }()

    private static let utcTimeZone = TimeZone(secondsFromGMT: 0)!
    private static let posixLocale = Locale(identifier: "en_US_POSIX")

    // MARK: - Parsing & Literal Round-Trip

    func testParseFillDateWithPresetOffsetAndRemember() {
        let raw = "%filldate:name=Due:format=iso:remember=yes:default=+7d%"
        let tokens = MacroParser.parse(raw)
        XCTAssertEqual(
            tokens,
            [.fillDate(name: "Due", format: "iso", defaultValue: "+7d", rememberLastValue: true)]
        )
        XCTAssertEqual(MacroParser.literal(of: tokens[0]), raw)
        XCTAssertTrue(MacroParser.hasFillIns(tokens))

        let fields = MacroParser.fillFields(in: tokens)
        XCTAssertEqual(fields.count, 1)
        XCTAssertEqual(fields[0].name, "Due")
        XCTAssertEqual(fields[0].kind, .date(format: "iso"))
        XCTAssertEqual(fields[0].defaultValue, "+7d")
        XCTAssertTrue(fields[0].rememberLastValue)
        XCTAssertTrue(fields[0].hasDynamicDefault)
    }

    func testParseFillDateSupportsCustomFormatContainingColons() {
        let raw = "%filldate:name=Meeting:format=yyyy-MM-dd HH:mm:ss:default=2026-06-15%"
        let tokens = MacroParser.parse(raw)
        XCTAssertEqual(
            tokens,
            [.fillDate(name: "Meeting", format: "yyyy-MM-dd HH:mm:ss", defaultValue: "2026-06-15", rememberLastValue: false)]
        )
        XCTAssertEqual(MacroParser.literal(of: tokens[0]), raw)

        let timeOnly = "%filldate:name=Reminder:format=HH:mm:remember=yes%"
        XCTAssertEqual(
            MacroParser.parse(timeOnly),
            [.fillDate(name: "Reminder", format: "HH:mm", defaultValue: "", rememberLastValue: true)]
        )
        XCTAssertTrue(DateFormatLibrary.includesTimeComponent(format: "yyyy-MM-dd HH:mm:ss"))
        XCTAssertTrue(DateFormatLibrary.includesTimeComponent(format: "HH:mm"))
        XCTAssertFalse(DateFormatLibrary.includesTimeComponent(format: "iso"))
        XCTAssertFalse(DateFormatLibrary.includesTimeComponent(format: "yyyy-MM-dd"))
    }

    func testParseFillDateDefaultsToIsoFormatWhenOmitted() {
        let tokens = MacroParser.parse("%filldate:name=Start%")
        XCTAssertEqual(
            tokens,
            [.fillDate(name: "Start", format: DateFormatLibrary.defaultFillDateFormat, defaultValue: "", rememberLastValue: false)]
        )
        XCTAssertEqual(
            MacroParser.literal(of: tokens[0]),
            "%filldate:name=Start:format=iso%"
        )
    }

    // MARK: - DateOffset & DateFormatLibrary Resolution

    func testResolveAndFormatFillDateWithRelativeOffsetAndISODefault() {
        let plus7 = DateFormatLibrary.resolveFillDate(
            defaultSpec: "+7d",
            format: "iso",
            now: Self.fixedNow,
            locale: Self.posixLocale,
            timeZone: Self.utcTimeZone
        )
        XCTAssertEqual(
            DateFormatLibrary.formatFillDate(plus7, format: "iso", locale: Self.posixLocale, timeZone: Self.utcTimeZone),
            "2026-03-22"
        )

        let minus1Month = DateFormatLibrary.resolveFillDate(
            defaultSpec: "-1M",
            format: "iso",
            now: Self.fixedNow,
            locale: Self.posixLocale,
            timeZone: Self.utcTimeZone
        )
        XCTAssertEqual(
            DateFormatLibrary.formatFillDate(minus1Month, format: "iso", locale: Self.posixLocale, timeZone: Self.utcTimeZone),
            "2026-02-15"
        )

        let explicitISO = DateFormatLibrary.resolveFillDate(
            defaultSpec: "2026-12-31",
            format: "yyyy/MM/dd",
            now: Self.fixedNow,
            locale: Self.posixLocale,
            timeZone: Self.utcTimeZone
        )
        XCTAssertEqual(
            DateFormatLibrary.formatFillDate(explicitISO, format: "yyyy/MM/dd", locale: Self.posixLocale, timeZone: Self.utcTimeZone),
            "2026/12/31"
        )

        let parsedBack = DateFormatLibrary.parseFillDateString(
            "2026/12/31",
            format: "yyyy/MM/dd",
            locale: Self.posixLocale,
            timeZone: Self.utcTimeZone
        )
        XCTAssertNotNil(parsedBack)
        if let parsedBack {
            XCTAssertEqual(
                DateFormatLibrary.formatFillDate(parsedBack, format: "iso", locale: Self.posixLocale, timeZone: Self.utcTimeZone),
                "2026-12-31"
            )
        }
    }

    func testPickerDateKeepsTheResolvedDefaultWhenTheFormatHasNoYear() {
        // 2026-03-15 is a Sunday.
        func pickerDate(_ value: String, _ format: String, _ defaultSpec: String) -> String {
            let date = DateFormatLibrary.fillDatePickerDate(
                for: value,
                format: format,
                defaultSpec: defaultSpec,
                now: Self.fixedNow,
                locale: Self.posixLocale,
                timeZone: Self.utcTimeZone
            )
            return DateFormatLibrary.formatFillDate(
                date, format: "yyyy-MM-dd HH:mm", locale: Self.posixLocale, timeZone: Self.utcTimeZone
            )
        }

        // Still the default: the date behind the text, not the first date the text could mean.
        XCTAssertEqual(pickerDate("Sunday", "weekday", "+7d"), "2026-03-22 09:30")
        XCTAssertEqual(pickerDate("April 15", "MMMM d", "+1M"), "2026-04-15 09:30")

        // A remembered choice: the next matching day from now, never the year 2000.
        XCTAssertEqual(pickerDate("Tuesday", "weekday", "+7d"), "2026-03-17 09:30")
        XCTAssertEqual(pickerDate("March 1", "MMMM d", ""), "2027-03-01 09:30")
        XCTAssertEqual(pickerDate("February 29", "MMMM d", ""), "2028-02-29 09:30")
        XCTAssertEqual(pickerDate("18:45", "HH:mm", ""), "2026-03-15 18:45")

        // A format with a year parses back exactly.
        XCTAssertEqual(pickerDate("2024/12/31", "yyyy/MM/dd", "+7d"), "2024-12-31 00:00")
    }

    func testUnreadableFillDateDefaultIsReportedAndFallsBackToNow() {
        XCTAssertNil(DateFormatLibrary.parseFillDateDefault("-1mo", format: "iso", now: Self.fixedNow))
        XCTAssertNil(DateFormatLibrary.parseFillDateDefault("  ", format: "iso", now: Self.fixedNow))
        XCTAssertNotNil(DateFormatLibrary.parseFillDateDefault("-1M", format: "iso", now: Self.fixedNow))
        XCTAssertEqual(
            DateFormatLibrary.resolveFillDate(defaultSpec: "-1mo", format: "iso", now: Self.fixedNow),
            Self.fixedNow
        )
    }

    func testTextExpanderDateTranslationLeavesFillDatePatternsAlone() {
        let macro = "%filldate:name=Due:format=yyyy-MM-dd%"
        XCTAssertEqual(TextExpanderDateTokenTranslator.translate("\(macro) %Y").text.prefix(macro.count), macro[...])
    }

    // MARK: - Rendering, Preview & Speech

    func testRendererExpandsAndPreviewsFillDateWithDefaultsAndOverrides() {
        let template = "Invoice due on %filldate:name=Due:format=iso:default=+7d%."
        let environment = MacroEnvironment(locale: Self.posixLocale, timeZone: Self.utcTimeZone)
        let context = MacroRenderContext(clipboardText: "", now: Self.fixedNow, environment: environment)

        let probe = MacroRenderer.expand(content: template, context: context)
        XCTAssertTrue(probe.needsFillIn)
        XCTAssertEqual(probe.fillFields.count, 1)
        XCTAssertEqual(probe.fillFields[0].kind, .date(format: "iso"))
        XCTAssertEqual(probe.fillFields[0].defaultValue, "2026-03-22")
        XCTAssertEqual(probe.fillFields[0].rawDefaultValue, "+7d")

        let defaultPreview = MacroRenderer.preview(content: template, fillValues: [:], context: context)
        XCTAssertEqual(defaultPreview.text, "Invoice due on 2026-03-22.")

        let overridden = MacroRenderer.expand(content: template, fillValues: [0: "2026-04-01"], context: context)
        XCTAssertEqual(overridden.text, "Invoice due on 2026-04-01.")
        XCTAssertTrue(overridden.needsFillIn, "The flag says the template has fill-ins, answered or not")

        let previewSummary = MacroPreview.render(
            template,
            now: Self.fixedNow,
            locale: Self.posixLocale,
            timeZone: Self.utcTimeZone
        )
        XCTAssertEqual(previewSummary, "Invoice due on 2026-03-22.")
    }

    func testRepeatedFillDateFieldDeduplicatesAndAppliesSingleValueToAllOccurrences() {
        let template = "Due %filldate:name=Due:format=iso:default=+7d% (reminder: %filldate:name=Due:format=iso:default=+7d%)."
        let environment = MacroEnvironment(locale: Self.posixLocale, timeZone: Self.utcTimeZone)
        let context = MacroRenderContext(clipboardText: "", now: Self.fixedNow, environment: environment)

        let probe = MacroRenderer.expand(content: template, context: context)
        XCTAssertEqual(probe.fillFields.count, 1)

        let expanded = MacroRenderer.expand(content: template, fillValues: [0: "2026-05-01"], context: context)
        XCTAssertEqual(expanded.text, "Due 2026-05-01 (reminder: 2026-05-01).")
    }

    func testSpeechMacroRendererFormatsFillDateDefault() {
        let template = "Schedule for %filldate:name=Due:format=iso:default=+7d%"
        let renderer = SpeechMacroRenderer(locale: Self.posixLocale, timeZone: Self.utcTimeZone)
        let spoken = renderer.render(template, now: Self.fixedNow)
        XCTAssertEqual(spoken, "Schedule for 2026-03-22")
    }

    // MARK: - FillInBuilder & LocateToken Round-Trip

    func testFillInBuilderFillDateAndLocateTokenRoundTrip() throws {
        let built = FillInBuilder.fillDate(
            name: "Deadline",
            format: "yyyy-MM-dd HH:mm",
            defaultValue: "+7d",
            rememberLastValue: true
        )
        XCTAssertEqual(built, "%filldate:name=Deadline:format=yyyy-MM-dd HH:mm:remember=yes:default=+7d%")

        let located = try XCTUnwrap(FillInBuilder.locateToken(in: built, caretUTF16: 6))
        XCTAssertEqual(located.spec.kind, .date)
        XCTAssertEqual(located.spec.name, "Deadline")
        XCTAssertEqual(located.spec.dateFormat, "yyyy-MM-dd HH:mm")
        XCTAssertEqual(located.spec.defaultValue, "+7d")
        XCTAssertTrue(located.spec.rememberLastValue)
        XCTAssertEqual(try located.spec.buildToken(), built)
    }

    // MARK: - Macro Catalog

    func testMacroCatalogExposesFillDateDescriptor() {
        let descriptors = CommandPaletteCatalog.macros(in: .fillIns)
        let dateDescriptor = descriptors.first { $0.id == "fill.date" }
        XCTAssertNotNil(dateDescriptor)
        XCTAssertEqual(dateDescriptor?.token, "%filldate:name=Date:format=iso%")
    }

    // MARK: - DynamicPlaceholderAdapter (Typinator)

    func testTypinatorInteractiveDateFillInsMapToFillDateWhileStaticDDateStaysStaticByDefault() {
        let interactive = DynamicPlaceholderAdapter.adapt(
            "Due {?Due Date:date} and follow-up {?FollowUp<date:long:+7d>}",
            dialect: .typinator
        )
        XCTAssertEqual(
            interactive.text,
            "Due %filldate:name=Due Date:format=iso% and follow-up %filldate:name=FollowUp:format=long:default=+7d%"
        )
        XCTAssertEqual(interactive.nodes.count, 2)
        XCTAssertEqual(
            interactive.nodes[0].kind,
            .dateArgument(name: "Due Date", format: "iso", defaultValue: nil)
        )
        XCTAssertEqual(
            interactive.nodes[1].kind,
            .dateArgument(name: "FollowUp", format: "long", defaultValue: "+7d")
        )

        // Default static behavior for {ddate} is preserved.
        let staticDDate = DynamicPlaceholderAdapter.adapt("Today is {ddate}", dialect: .typinator)
        XCTAssertEqual(staticDDate.text, "Today is {{date:short}}")

        // Explicit opt-in maps {ddate} to interactive %filldate:.
        let interactiveDDate = DynamicPlaceholderAdapter.adapt(
            "Today is {ddate}",
            dialect: .typinator,
            interactiveTypinatorDateTokens: true
        )
        XCTAssertEqual(interactiveDDate.text, "Today is %filldate:name=Date:format=short%")
        XCTAssertEqual(
            interactiveDDate.nodes.first?.kind,
            .dateArgument(name: "Date", format: "short", defaultValue: nil)
        )
    }

    // MARK: - Backwards Compatibility

    func testExistingFillInMacrosRemainUnchanged() {
        let template = "%filltext:name=A:default=x% %fillarea:name=B% %fillpopup:name=C:One:Two:default=One% %fillpart:name=D:default=yes%body%fillpartend%"
        let fields = MacroParser.fillFields(in: MacroParser.parse(template))
        XCTAssertEqual(fields.count, 4)
        XCTAssertEqual(fields[0].kind, .text)
        XCTAssertEqual(fields[1].kind, .area)
        XCTAssertEqual(fields[2].kind, .popup(options: ["One", "Two"]))
        XCTAssertEqual(fields[3].kind, .part)
    }
}
