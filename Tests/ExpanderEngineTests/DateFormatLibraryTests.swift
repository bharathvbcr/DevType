import XCTest
@testable import ExpanderEngine

final class DateFormatLibraryTests: XCTestCase {

    /// 2026-08-02 15:04:05 GMT — a Sunday.
    private var fixedNow: Date {
        var components = DateComponents()
        components.calendar = Calendar(identifier: .gregorian)
        components.timeZone = TimeZone(identifier: "GMT")
        components.year = 2026
        components.month = 8
        components.day = 2
        components.hour = 15
        components.minute = 4
        components.second = 5
        return components.date!
    }

    private let posix = Locale(identifier: "en_US_POSIX")
    private var gmt: TimeZone { TimeZone(identifier: "GMT")! }

    private func format(_ spec: String) -> String {
        DateFormatLibrary.format(spec, now: fixedNow, locale: posix, timeZone: gmt)
    }

    /// DateFormatter emits narrow no-break spaces (U+202F) around AM/PM on
    /// modern macOS — normalize for stable assertions.
    private func normalized(_ string: String) -> String {
        string.replacingOccurrences(of: "\u{202F}", with: " ")
    }

    // MARK: - Pattern presets

    func testUSPreset() {
        XCTAssertEqual(format("us"), "08/02/2026")
    }

    func testUSLongPreset() {
        XCTAssertEqual(format("uslong"), "August 2, 2026")
    }

    func testISOPreset() {
        XCTAssertEqual(format("iso"), "2026-08-02")
    }

    func testEUPreset() {
        XCTAssertEqual(format("eu"), "02/08/2026")
    }

    func testTime24Preset() {
        XCTAssertEqual(format("time24"), "15:04")
    }

    func testWeekdayPreset() {
        XCTAssertEqual(format("weekday"), "Sunday")
    }

    func testMonthYearPreset() {
        XCTAssertEqual(format("monthyear"), "August 2026")
    }

    func testDayAndYearPresets() {
        XCTAssertEqual(format("day"), "02")
        XCTAssertEqual(format("year"), "2026")
    }

    // MARK: - Style presets

    func testFullPreset() {
        XCTAssertEqual(format("full"), "Sunday, August 2, 2026")
    }

    func testLongPreset() {
        XCTAssertEqual(format("long"), "August 2, 2026")
    }

    func testMediumPreset() {
        XCTAssertEqual(format("medium"), "Aug 2, 2026")
    }

    func testShortPreset() {
        XCTAssertEqual(format("short"), "8/2/26")
    }

    func testTimePresets() {
        XCTAssertEqual(normalized(format("time")), "3:04:05 PM")
        XCTAssertEqual(normalized(format("timeshort")), "3:04 PM")
    }

    func testDateTimePreset() {
        XCTAssertEqual(normalized(format("datetime")), "Aug 2, 2026 at 3:04 PM")
    }

    // MARK: - Lookup behavior

    func testPresetLookupIsCaseInsensitive() {
        XCTAssertEqual(format("US"), "08/02/2026")
        XCTAssertEqual(format("Iso"), "2026-08-02")
        XCTAssertEqual(format(" FULL "), "Sunday, August 2, 2026")
    }

    func testUnknownSpecFallsBackToRawPattern() {
        XCTAssertEqual(format("yyyy-MM-dd HH:mm"), "2026-08-02 15:04")
        XCTAssertEqual(format("EEEE"), "Sunday")
    }

    func testEveryPresetHasUniqueIDAndTitle() {
        let ids = DateFormatLibrary.presets.map(\.id)
        XCTAssertEqual(ids.count, Set(ids).count)
        for preset in DateFormatLibrary.presets {
            XCTAssertFalse(preset.title.isEmpty)
            XCTAssertEqual(DateFormatLibrary.preset(named: preset.id), preset)
        }
    }

    // MARK: - Macro pipeline integration (local calendar → tz/locale independent)

    /// Same instant expressed in the *current* calendar, so rendered date fields
    /// are 2026-08-02 regardless of the test machine's time zone.
    private var localNow: Date {
        var components = DateComponents()
        components.year = 2026
        components.month = 8
        components.day = 2
        components.hour = 15
        components.minute = 4
        return Calendar.current.date(from: components)!
    }

    func testTEMacroRendersPresetName() {
        let tokens = MacroParser.parse("Date: %date:us%")
        let result = MacroParser.render(tokens: tokens, now: localNow)
        XCTAssertEqual(result.text, "Date: 08/02/2026")
    }

    func testTEMacroRawPatternStillWorks() {
        let tokens = MacroParser.parse("%date:yyyy-MM-dd%")
        let result = MacroParser.render(tokens: tokens, now: localNow)
        XCTAssertEqual(result.text, "2026-08-02")
    }

    func testMustacheDateTagRendersPresetName() {
        let result = DynamicTemplateEngine.shared.resolve("Today: {{date:iso}}", currentDate: localNow)
        XCTAssertEqual(result.text, "Today: 2026-08-02")
    }

    func testMacroPreviewRendersPresetName() {
        XCTAssertEqual(MacroPreview.render("%date:us%", now: localNow), "08/02/2026")
    }

    // MARK: - Per-macro tz= and locale= modifiers

    func testParseSpecExtractsTimezoneLocaleAndOffsetModifiers() {
        XCTAssertEqual(
            DateFormatLibrary.parseSpec("iso:tz=America/New_York"),
            ParsedDateSpec(format: "iso", timeZoneIdentifier: "America/New_York")
        )
        XCTAssertEqual(
            DateFormatLibrary.parseSpec("full:locale=fr_FR"),
            ParsedDateSpec(format: "full", localeIdentifier: "fr_FR")
        )
        XCTAssertEqual(
            DateFormatLibrary.parseSpec("iso:+1d:tz=Asia/Tokyo:locale=ja_JP"),
            ParsedDateSpec(
                format: "iso",
                offset: DateOffset(days: 1),
                timeZoneIdentifier: "Asia/Tokyo",
                localeIdentifier: "ja_JP"
            )
        )
        XCTAssertEqual(
            DateFormatLibrary.parseSpec("full:locale=fr_FR:tz=UTC:+1d"),
            ParsedDateSpec(
                format: "full",
                offset: DateOffset(days: 1),
                timeZoneIdentifier: "UTC",
                localeIdentifier: "fr_FR"
            )
        )
        XCTAssertEqual(
            DateFormatLibrary.parseSpec("HH:mm:ss:tz=UTC+05:30"),
            ParsedDateSpec(format: "HH:mm:ss", timeZoneIdentifier: "UTC+05:30")
        )
        XCTAssertEqual(
            DateFormatLibrary.parseSpec("HH:mm:ss:tz=GMT-04:00:locale=de_DE"),
            ParsedDateSpec(format: "HH:mm:ss", timeZoneIdentifier: "GMT-04:00", localeIdentifier: "de_DE")
        )
        XCTAssertEqual(
            DateFormatLibrary.parseSpec("tz=UTC"),
            ParsedDateSpec(format: "", timeZoneIdentifier: "UTC")
        )
        XCTAssertEqual(
            DateFormatLibrary.parseSpec("tz=UTC+05:30"),
            ParsedDateSpec(format: "", timeZoneIdentifier: "UTC+05:30")
        )
        XCTAssertEqual(
            DateFormatLibrary.parseSpec("locale=fr_FR"),
            ParsedDateSpec(format: "", localeIdentifier: "fr_FR")
        )
        XCTAssertEqual(
            DateFormatLibrary.parseSpec("HH:mm:ss"),
            ParsedDateSpec(format: "HH:mm:ss")
        )
    }

    func testTimezoneModifierOverridesEnvironment() {
        // fixedNow is 2026-08-02 15:04:05 GMT.
        XCTAssertEqual(format("HH:mm:ss:tz=America/New_York"), "11:04:05")
        XCTAssertEqual(format("HH:mm:ss:tz=Asia/Tokyo"), "00:04:05")
        XCTAssertEqual(format("iso:tz=Asia/Tokyo"), "2026-08-03")
        XCTAssertEqual(format("HH:mm:ss:tz=JST"), "00:04:05")
        XCTAssertEqual(format("HH:mm:ss:tz=UTC+05:30"), "20:34:05")
        XCTAssertEqual(format("HH:mm:ss:tz=GMT-04:00"), "11:04:05")
        XCTAssertEqual(format("HH:mm:ss:tz=+0530"), "20:34:05")
        XCTAssertEqual(format("HH:mm:ss:tz=Z"), "15:04:05")
    }

    func testLocaleModifierOverridesEnvironment() {
        XCTAssertEqual(format("weekday:locale=fr_FR"), "dimanche")
        XCTAssertEqual(format("weekday:locale=fr-FR"), "dimanche")
        XCTAssertEqual(format("weekday:locale=de_DE"), "Sonntag")
        XCTAssertEqual(format("monthyear:locale=fr_FR"), "août 2026")
    }

    func testModifierOnlySpecsFallBackToMediumPreset() {
        // 2026-08-02 15:04:05 GMT is 2026-08-03 00:04:05 in Asia/Tokyo.
        XCTAssertEqual(format("tz=Asia/Tokyo"), "Aug 3, 2026")
        XCTAssertEqual(format("tz=UTC+05:30"), "Aug 2, 2026")
        XCTAssertEqual(
            format("locale=fr_FR"),
            DateFormatLibrary.format("medium", now: fixedNow, locale: Locale(identifier: "fr_FR"), timeZone: gmt)
        )
    }

    func testDSTOffsetArithmeticUsesOverriddenTimeZone() {
        // 2026-03-07 14:30:00 EST == 2026-03-07 19:30:00 GMT.
        // US DST spring-forward occurs on 2026-03-08 02:00 in America/New_York (23-hour day).
        // Applying +1d in America/New_York must preserve the 14:30 wall-clock time on 2026-03-08,
        // whereas applying +1d in the caller's GMT environment would yield 15:30 EDT.
        var components = DateComponents()
        components.calendar = Calendar(identifier: .gregorian)
        components.timeZone = gmt
        components.year = 2_026
        components.month = 3
        components.day = 7
        components.hour = 19
        components.minute = 30
        components.second = 0
        let beforeDST = components.date!

        let rendered = DateFormatLibrary.format(
            "yyyy-MM-dd HH:mm:+1d:tz=America/New_York",
            now: beforeDST,
            locale: posix,
            timeZone: gmt
        )
        XCTAssertEqual(rendered, "2026-03-08 14:30")
    }

    func testInvalidTimezoneAndLocaleFallBackToCallerEnvironment() {
        XCTAssertEqual(format("HH:mm:ss:tz=Invalid/Zone"), "15:04:05")
        XCTAssertEqual(format("weekday:locale=xx_INVALID"), "Sunday")
        XCTAssertEqual(format("tz=Invalid/Zone"), "Aug 2, 2026")
        XCTAssertEqual(format("locale=xx_INVALID"), "Aug 2, 2026")
    }

    func testColonPatternsPreservedWithAndWithoutModifiers() {
        XCTAssertEqual(format("HH:mm:ss"), "15:04:05")
        XCTAssertEqual(format("HH:mm:ss:+1h:tz=UTC+05:30"), "21:34:05")
    }

    func testMustacheAndTEMacrosSupportTimezoneAndLocaleModifiers() {
        let env = MacroEnvironment(locale: posix, timeZone: gmt)

        let mustache = DynamicTemplateEngine.shared.resolve(
            "{{date:HH:mm:ss:tz=UTC+05:30}} ({{date:weekday:locale=fr_FR}})",
            currentDate: fixedNow,
            environment: env
        )
        XCTAssertEqual(mustache.text, "20:34:05 (dimanche)")

        let tokens = MacroParser.parse("%date:HH:mm:ss:tz=UTC+05:30% (%date:weekday:locale=de_DE%)")
        let te = MacroParser.render(tokens: tokens, now: fixedNow, environment: env)
        XCTAssertEqual(te.text, "20:34:05 (Sonntag)")
    }
}
