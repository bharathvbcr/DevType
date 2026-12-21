import AppKit
import XCTest
@testable import ExpanderEngine

final class TextExpanderDateTokenTests: XCTestCase {

    private let utc = TimeZone(identifier: "UTC")!
    private let posix = Locale(identifier: "en_US_POSIX")
    private var tempDirs: [URL] = []

    override func tearDown() {
        for dir in tempDirs {
            try? FileManager.default.removeItem(at: dir)
        }
        tempDirs.removeAll()
        super.tearDown()
    }

    /// 2026-03-05 14:07:09 UTC (Thursday, March 5, 2026; single-digit month/day, PM hour, day 064).
    private var fixedDate: Date {
        var components = DateComponents()
        components.calendar = Calendar(identifier: .gregorian)
        components.timeZone = utc
        components.year = 2_026
        components.month = 3
        components.day = 5
        components.hour = 14
        components.minute = 7
        components.second = 9
        return components.date!
    }

    private var env: MacroEnvironment {
        var environment = MacroEnvironment.default
        environment.locale = posix
        environment.timeZone = utc
        return environment
    }

    private func render(_ template: String, now: Date? = nil) -> String {
        MacroParser.render(
            tokens: MacroParser.parse(template),
            now: now ?? fixedDate,
            environment: env
        ).text
    }

    private func makeTempDir(_ name: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-te-date-\(name)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDirs.append(dir)
        return dir
    }

    private func writeTEGroup(in dir: URL, snippets: [[String: Any]]) throws {
        let plist: [String: Any] = [
            "name": "Date Snippets",
            "uuidString": UUID().uuidString,
            "snippetPlists": snippets
        ]
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try data.write(to: dir.appendingPathComponent("group_1.xml"))
    }

    // MARK: - Canonical TextExpander strftime tokens

    func testCommonTextExpanderDateFormatsExpandAccurately() {
        XCTAssertEqual(render("%Y-%m-%d"), "2026-03-05")
        XCTAssertEqual(render("%B %e, %Y"), "March 5, 2026")
        XCTAssertEqual(render("%1m/%1d/%Y"), "3/5/2026")
        XCTAssertEqual(render("%I:%M %p"), "02:07 PM")
    }

    func testAllTwentyOneSupportedTextExpanderDateTokens() {
        XCTAssertEqual(DateFormatLibrary.textExpanderDateTokenPatterns.count, 21)
        XCTAssertEqual(render("%Y"), "2026")
        XCTAssertEqual(render("%y"), "26")
        XCTAssertEqual(render("%m"), "03")
        XCTAssertEqual(render("%1m"), "3")
        XCTAssertEqual(render("%d"), "05")
        XCTAssertEqual(render("%1d"), "5")
        XCTAssertEqual(render("%e"), "5")
        XCTAssertEqual(render("%B"), "March")
        XCTAssertEqual(render("%b"), "Mar")
        XCTAssertEqual(render("%A"), "Thursday")
        XCTAssertEqual(render("%a"), "Thu")
        XCTAssertEqual(render("%H"), "14")
        XCTAssertEqual(render("%1H"), "14")
        XCTAssertEqual(render("%I"), "02")
        XCTAssertEqual(render("%1I"), "2")
        XCTAssertEqual(render("%M"), "07")
        XCTAssertEqual(render("%S"), "09")
        XCTAssertEqual(render("%p"), "PM")
        XCTAssertEqual(render("%Z"), "GMT")
        XCTAssertEqual(render("%z"), "+0000")
        XCTAssertEqual(render("%j"), "064")
    }

    // MARK: - Stateful %@<offset>% date math

    func testStatefulDateOffsetShiftsSubsequentTextExpanderDateTokens() {
        XCTAssertEqual(render("%@+1D%%Y-%m-%d"), "2026-03-06")
        XCTAssertEqual(render("%@+1M%%B %Y"), "April 2026")
        XCTAssertEqual(render("%@-1Y%%Y-%m-%d"), "2025-03-05")
    }

    func testMultipleStatefulDateOffsetsInOneSnippet() {
        // Stacked offsets accumulate.
        XCTAssertEqual(render("%@+1M%%@+2D%%Y-%m-%d"), "2026-04-07")

        // Multiple shifts across a single snippet.
        let template = "Today: %Y-%m-%d, Tomorrow: %@+1D%%Y-%m-%d, Next week: %@+6D%%Y-%m-%d, Reset: %@-7D%%Y-%m-%d"
        XCTAssertEqual(
            render(template),
            "Today: 2026-03-05, Tomorrow: 2026-03-06, Next week: 2026-03-12, Reset: 2026-03-05"
        )
    }

    func testDateOffsetInsideInactiveFillPartDoesNotAffectSubsequentDates() {
        let template = "%fillpart:name=Shift:default=no%%@+5D%%fillpartend%%Y-%m-%d"
        XCTAssertEqual(render(template), "2026-03-05")
    }

    // MARK: - Backwards compatibility

    func testStandaloneDateOffsetPreservesMediumDateOutput() {
        let tokens = MacroParser.parse("%@+1D%")
        XCTAssertEqual(tokens, [.date(format: "+1D")])

        let expected = DateFormatLibrary.format("+1D", now: fixedDate, locale: posix, timeZone: utc)
        XCTAssertEqual(render("%@+1D%"), expected)
    }

    func testTrailingDateOffsetWithoutFollowingStrftimeTokensStaysStandalone() {
        let expectedTomorrow = DateFormatLibrary.format("+1D", now: fixedDate, locale: posix, timeZone: utc)
        XCTAssertEqual(render("%Y-%m-%d / %@+1D%"), "2026-03-05 / \(expectedTomorrow)")
    }

    func testExistingDevTypeDateAndMustacheDateMacrosRemainUnchanged() {
        XCTAssertEqual(render("%date:iso%"), "2026-03-05")
        XCTAssertEqual(render("%date:iso:+1d%"), "2026-03-06")
        let expanded = MacroRenderer.expand(
            content: "{{date:iso:+1d}} / %date:yyyy-MM-dd%",
            now: fixedDate,
            environment: env
        )
        XCTAssertEqual(expanded.text, "2026-03-06 / 2026-03-05")
    }

    // MARK: - Strict URL-encoding disambiguation

    func testURLEncodedPercentSequencesRemainUntouched() {
        let samples = [
            "%EC%B0%A8",
            "%20%B0%d0",
            "https://example.com/search?q=%EC%B0%A8&k=%d0%b0%e2%80%99",
            "https://example.com/a%a8/b%d9/c%e2/d%B0",
            "%20%1d%3F",
            "https://example.com/path/%1d/item"
        ]
        for sample in samples {
            XCTAssertEqual(
                MacroParser.parse(sample),
                [.text(sample)],
                "URL-encoded input must stay literal: \(sample)"
            )
            XCTAssertEqual(render(sample), sample)
        }
    }

    func testValidDateTokensInsideURLStillExpand() {
        XCTAssertEqual(
            render("https://example.com/reports/%Y-%m-%d"),
            "https://example.com/reports/2026-03-05"
        )
    }

    // MARK: - Token serialization & inline key helpers

    func testLiteralSerializationAndInlineKeyClassification() {
        XCTAssertEqual(
            MacroParser.literal(of: .textExpanderDateToken(token: "%Y", pattern: "yyyy")),
            "%Y"
        )
        XCTAssertEqual(MacroParser.literal(of: .dateOffset(spec: "+1D")), "%@+1D%")

        XCTAssertTrue(MacroParser.hasInlineKey(in: MacroParser.parse("%key:tab%%@+1D%%Y")))
        XCTAssertFalse(MacroParser.hasInlineKey(in: MacroParser.parse("%@+1D%%Y-%m-%d%key:enter%")))
    }

    // MARK: - MacroPreview and SpeechMacroRenderer parity

    func testMacroPreviewAndSpeechMacroRendererMatchMacroParserOutput() {
        let speechRenderer = SpeechMacroRenderer(
            labels: SpeechMacroRenderer.Labels(),
            locale: posix,
            timeZone: utc
        )
        let templates = [
            "%Y-%m-%d",
            "%B %e, %Y",
            "%1m/%1d/%Y",
            "%I:%M %p",
            "%@+1D%%Y-%m-%d",
            "%@+1M%%B %Y",
            "Start %Y-%m-%d, next %@+1D%%Y-%m-%d, later %@+2D%%Y-%m-%d",
            "%@+1D%",
            "%EC%B0%A8",
            "%20%B0%d0"
        ]

        for template in templates {
            let expected = render(template)
            let preview = MacroPreview.render(template, now: fixedDate, locale: posix, timeZone: utc)
            let speech = speechRenderer.render(template, now: fixedDate)
            XCTAssertEqual(preview, expected, "MacroPreview mismatch for \(template)")
            XCTAssertEqual(speech, expected, "SpeechMacroRenderer mismatch for \(template)")
        }
    }

    // MARK: - RTFDRichTextCompiler

    func testRTFDRichTextCompilerSupportsTextExpanderDateTokensAndStatefulOffsets() {
        for token in DateFormatLibrary.textExpanderDateTokenPatterns.keys {
            XCTAssertTrue(
                RTFDRichTextCompiler.isRecognizedPercentMacro(token),
                "RTFDRichTextCompiler must recognize \(token)"
            )
        }
        XCTAssertTrue(RTFDRichTextCompiler.isRecognizedPercentMacro("%@+1D%"))

        let bold = NSFont.boldSystemFont(ofSize: 14)
        let attributed = NSMutableAttributedString(
            string: "Due: %@+1D%%Y-%m-%d (%EC%B0%A8)",
            attributes: [.font: bold]
        )
        let compiled = RTFDRichTextCompiler.compile(
            attributedString: attributed,
            now: fixedDate,
            environment: env
        )
        XCTAssertEqual(compiled.plainText, "Due: 2026-03-06 (%EC%B0%A8)")

        let standalone = NSAttributedString(string: "Tomorrow: %@+1D%", attributes: [.font: bold])
        let standaloneCompiled = RTFDRichTextCompiler.compile(
            attributedString: standalone,
            now: fixedDate,
            environment: env
        )
        let expectedMedium = DateFormatLibrary.format("+1D", now: fixedDate, locale: posix, timeZone: utc)
        XCTAssertEqual(standaloneCompiled.plainText, "Tomorrow: \(expectedMedium)")
    }

    // MARK: - TEImporter diagnostics

    func testTEImporterEmitsDowngradedDiagnosticsOnlyForUnsupportedDateDirectives() throws {
        let dir = try makeTempDir("diagnostics")
        try writeTEGroup(in: dir, snippets: [
            [
                "uuidString": UUID().uuidString,
                "abbreviation": ";supported",
                "plainText": "%@+1D%%Y-%m-%d %B %e, %Y %1m/%1d/%Y %I:%M %p",
                "label": "Supported Dates",
                "snippetType": 0,
                "abbreviationMode": 0,
                "creationDate": fixedDate,
                "modificationDate": fixedDate
            ],
            [
                "uuidString": UUID().uuidString,
                "abbreviation": ";url",
                "plainText": "https://example.com/%EC%B0%A8/%C3%A9/%F0%9F%98%80",
                "label": "Encoded URL",
                "snippetType": 0,
                "abbreviationMode": 0,
                "creationDate": fixedDate,
                "modificationDate": fixedDate
            ],
            [
                "uuidString": UUID().uuidString,
                "abbreviation": ";unsupported",
                "plainText": "Week %W date %x iso %F math %@+1Q%%Y-%m-%d",
                "label": "Unsupported Date Directives",
                "snippetType": 0,
                "abbreviationMode": 0,
                "creationDate": fixedDate,
                "modificationDate": fixedDate
            ]
        ])

        let result = try TEImporter.importFolder(dir)
        XCTAssertEqual(result.snippetCount, 3)

        XCTAssertFalse(result.diagnostics.contains {
            $0.trigger == ";supported" && $0.reason == .unsupportedPlaceholder
        })
        XCTAssertFalse(result.diagnostics.contains {
            $0.trigger == ";url" && $0.reason == .unsupportedPlaceholder
        })

        let unsupported = result.diagnostics.filter {
            $0.trigger == ";unsupported"
                && $0.severity == .downgraded
                && $0.reason == .unsupportedPlaceholder
        }
        let tokens = Set(unsupported.compactMap(\.sourceToken))
        XCTAssertEqual(tokens, ["%W", "%x", "%F", "%@+1Q%"])
    }
}
