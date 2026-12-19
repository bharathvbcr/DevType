import AppKit
@testable import ExpanderEngine
import XCTest

final class TextExpanderDateTokenTranslationTests: XCTestCase {
    private var tempDirectories: [URL] = []

    override func tearDown() {
        for dir in tempDirectories {
            try? FileManager.default.removeItem(at: dir)
        }
        tempDirectories.removeAll()
        super.tearDown()
    }

    // MARK: - Helpers

    private func makeTempDir(_ prefix: String = "te-date-tokens") throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDirectories.append(dir)
        return dir
    }

    private func writeTEGroup(
        in dir: URL,
        name: String = "Date Snippets",
        snippets: [[String: Any]]
    ) throws {
        let plist: [String: Any] = [
            "uuidString": UUID().uuidString,
            "name": name,
            "snippetPlists": snippets
        ]
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try data.write(to: dir.appendingPathComponent("group_1.xml"))
    }

    private func makeFixedDate(
        year: Int = 2_026,
        month: Int = 6,
        day: Int = 5,
        hour: Int = 9,
        minute: Int = 5,
        second: Int = 7
    ) throws -> (date: Date, env: MacroEnvironment) {
        let utc = try XCTUnwrap(TimeZone(secondsFromGMT: 0))
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = utc
        let components = DateComponents(
            timeZone: utc,
            year: year,
            month: month,
            day: day,
            hour: hour,
            minute: minute,
            second: second
        )
        let date = try XCTUnwrap(calendar.date(from: components))
        let env = MacroEnvironment(locale: Locale(identifier: "en_US_POSIX"), timeZone: utc)
        return (date, env)
    }

    private func makePNGData(width: Int = 8, height: Int = 8) throws -> Data {
        let rep = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: width,
            pixelsHigh: height,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSColor.systemBlue.setFill()
        NSRect(x: 0, y: 0, width: width, height: height).fill()
        NSGraphicsContext.restoreGraphicsState()
        return try XCTUnwrap(rep.representation(using: .png, properties: [:]))
    }

    // MARK: - Standard Plain-Text Date & Time Tokens

    func testPlainTextStandardDateAndTimeTokensTranslateAndRender() throws {
        let dir = try makeTempDir()
        try writeTEGroup(in: dir, snippets: [
            [
                "abbreviation": ";iso",
                "label": "ISO Date",
                "plainText": "%Y-%m-%d",
                "snippetType": TEImporter.TESnippetType.plainText.rawValue
            ],
            [
                "abbreviation": ";long",
                "label": "Long Date",
                "plainText": "%B %e, %Y",
                "snippetType": TEImporter.TESnippetType.plainText.rawValue
            ],
            [
                "abbreviation": ";short",
                "label": "Short Date",
                "plainText": "%1m/%1d/%Y",
                "snippetType": TEImporter.TESnippetType.plainText.rawValue
            ],
            [
                "abbreviation": ";time",
                "label": "12h Time",
                "plainText": "%I:%M %p",
                "snippetType": TEImporter.TESnippetType.plainText.rawValue
            ],
            [
                "abbreviation": ";all",
                "label": "Extended Tokens",
                "plainText": "%A, %a %b %y %H:%M:%S %1H:%1I %j %Z %z",
                "snippetType": TEImporter.TESnippetType.plainText.rawValue
            ]
        ])

        let result = try TEImporter.importFolder(dir)
        let byTrigger = Dictionary(
            uniqueKeysWithValues: (result.groups.first?.snippets ?? []).map { ($0.triggerKeyword, $0) }
        )

        let iso = try XCTUnwrap(byTrigger[";iso"])
        let long = try XCTUnwrap(byTrigger[";long"])
        let short = try XCTUnwrap(byTrigger[";short"])
        let time = try XCTUnwrap(byTrigger[";time"])
        let all = try XCTUnwrap(byTrigger[";all"])

        XCTAssertEqual(iso.replacementText, "%date:yyyy-MM-dd%")
        XCTAssertEqual(long.replacementText, "%date:MMMM d, yyyy%")
        XCTAssertEqual(short.replacementText, "%date:M/d/yyyy%")
        XCTAssertEqual(time.replacementText, "%date:hh:mm a%")
        XCTAssertEqual(all.replacementText, "%date:EEEE, EEE MMM yy HH:mm:ss H:h DDD zzz Z%")

        let (fixedDate, env) = try makeFixedDate()
        XCTAssertEqual(
            MacroParser.render(tokens: MacroParser.parse(iso.replacementText), now: fixedDate, environment: env).text,
            "2026-06-05"
        )
        XCTAssertEqual(
            MacroParser.render(tokens: MacroParser.parse(long.replacementText), now: fixedDate, environment: env).text,
            "June 5, 2026"
        )
        XCTAssertEqual(
            MacroParser.render(tokens: MacroParser.parse(short.replacementText), now: fixedDate, environment: env).text,
            "6/5/2026"
        )
        XCTAssertEqual(
            MacroParser.render(tokens: MacroParser.parse(time.replacementText), now: fixedDate, environment: env).text,
            "09:05 AM"
        )

        // Verify MacroPreview also renders translated macros without literal tokens.
        let isoPreview = MacroPreview.render(iso.replacementText, now: fixedDate)
        XCTAssertEqual(isoPreview, DateFormatLibrary.format("yyyy-MM-dd", now: fixedDate))
        XCTAssertFalse(isoPreview.contains("%"))

        let translatedDiagnostics = result.diagnostics.filter {
            $0.severity == .translated && $0.reason == .placeholderTranslated
        }
        XCTAssertEqual(translatedDiagnostics.count, 5)
    }

    // MARK: - Stateful Date-Math Offsets

    func testStatefulDateOffsetPrefixAttachesToFollowingDateTokens() throws {
        let dir = try makeTempDir()
        try writeTEGroup(in: dir, snippets: [
            [
                "abbreviation": ";tmrw",
                "label": "Tomorrow ISO",
                "plainText": "%@+1D%%Y-%m-%d",
                "snippetType": TEImporter.TESnippetType.plainText.rawValue
            ],
            [
                "abbreviation": ";lastwk",
                "label": "Last Week",
                "plainText": "%@-7D%%B %e, %Y",
                "snippetType": TEImporter.TESnippetType.plainText.rawValue
            ]
        ])

        let result = try TEImporter.importFolder(dir)
        let byTrigger = Dictionary(
            uniqueKeysWithValues: (result.groups.first?.snippets ?? []).map { ($0.triggerKeyword, $0) }
        )

        let tmrw = try XCTUnwrap(byTrigger[";tmrw"])
        let lastwk = try XCTUnwrap(byTrigger[";lastwk"])
        XCTAssertEqual(tmrw.replacementText, "%date:yyyy-MM-dd:+1D%")
        XCTAssertEqual(lastwk.replacementText, "%date:MMMM d, yyyy:-7D%")

        let (fixedDate, env) = try makeFixedDate(year: 2_026, month: 6, day: 15)
        let tmrwRendered = MacroParser.render(
            tokens: MacroParser.parse(tmrw.replacementText),
            now: fixedDate,
            environment: env
        ).text
        XCTAssertEqual(tmrwRendered, "2026-06-16")
        XCTAssertFalse(tmrwRendered.contains("%Y"))

        let lastwkRendered = MacroParser.render(
            tokens: MacroParser.parse(lastwk.replacementText),
            now: fixedDate,
            environment: env
        ).text
        XCTAssertEqual(lastwkRendered, "June 8, 2026")
    }

    func testMultipleOffsetsInOneSnippetShiftEachSegmentIndependently() throws {
        let dir = try makeTempDir()
        try writeTEGroup(in: dir, snippets: [
            [
                "abbreviation": ";range",
                "label": "Date Range",
                "plainText": "Start: %@+1D%%Y-%m-%d, End: %@+7D%%Y-%m-%d",
                "snippetType": TEImporter.TESnippetType.plainText.rawValue
            ],
            [
                "abbreviation": ";reset",
                "label": "Offset Reset",
                "plainText": "Tomorrow: %@+1D%%Y-%m-%d, Today: %@+0D%%Y-%m-%d",
                "snippetType": TEImporter.TESnippetType.plainText.rawValue
            ],
            [
                "abbreviation": ";replace",
                "label": "Adjacent Offset Replacement",
                "plainText": "%@+1D%%@+3D%%Y-%m-%d",
                "snippetType": TEImporter.TESnippetType.plainText.rawValue
            ]
        ])

        let result = try TEImporter.importFolder(dir)
        let byTrigger = Dictionary(
            uniqueKeysWithValues: (result.groups.first?.snippets ?? []).map { ($0.triggerKeyword, $0) }
        )

        let range = try XCTUnwrap(byTrigger[";range"])
        let reset = try XCTUnwrap(byTrigger[";reset"])
        let replace = try XCTUnwrap(byTrigger[";replace"])

        XCTAssertEqual(range.replacementText, "Start: %date:yyyy-MM-dd:+1D%, End: %date:yyyy-MM-dd:+7D%")
        XCTAssertEqual(reset.replacementText, "Tomorrow: %date:yyyy-MM-dd:+1D%, Today: %date:yyyy-MM-dd%")
        XCTAssertEqual(replace.replacementText, "%date:yyyy-MM-dd:+3D%")

        let (fixedDate, env) = try makeFixedDate(year: 2_026, month: 6, day: 15)
        XCTAssertEqual(
            MacroParser.render(tokens: MacroParser.parse(range.replacementText), now: fixedDate, environment: env).text,
            "Start: 2026-06-16, End: 2026-06-22"
        )
        XCTAssertEqual(
            MacroParser.render(tokens: MacroParser.parse(reset.replacementText), now: fixedDate, environment: env).text,
            "Tomorrow: 2026-06-16, Today: 2026-06-15"
        )
        XCTAssertEqual(
            MacroParser.render(tokens: MacroParser.parse(replace.replacementText), now: fixedDate, environment: env).text,
            "2026-06-18"
        )
    }

    func testStandaloneOffsetWithoutFollowingDateTokensIsPreserved() throws {
        let dir = try makeTempDir()
        try writeTEGroup(in: dir, snippets: [
            [
                "abbreviation": ";standalone",
                "label": "Standalone Offset",
                "plainText": "Due %@+1D%",
                "snippetType": TEImporter.TESnippetType.plainText.rawValue
            ],
            [
                "abbreviation": ";mixed",
                "label": "Stateful Then Standalone",
                "plainText": "Start: %@+1D%%Y-%m-%d, Follow-up: %@+3D%",
                "snippetType": TEImporter.TESnippetType.plainText.rawValue
            ]
        ])

        let result = try TEImporter.importFolder(dir)
        let byTrigger = Dictionary(
            uniqueKeysWithValues: (result.groups.first?.snippets ?? []).map { ($0.triggerKeyword, $0) }
        )

        XCTAssertEqual(byTrigger[";standalone"]?.replacementText, "Due %@+1D%")
        XCTAssertEqual(
            byTrigger[";mixed"]?.replacementText,
            "Start: %date:yyyy-MM-dd:+1D%, Follow-up: %@+3D%"
        )

        XCTAssertFalse(result.diagnostics.contains { $0.trigger == ";standalone" })
    }

    // MARK: - URL-Encoding & Existing DevType Macros

    func testURLEncodedHexSequencesRemainUnchangedWithNoFalseDiagnostics() throws {
        let dir = try makeTempDir()
        let urlBody = "https://example.com/search?q=%EC%B0%A8&space=%20&slash=%2F&bytes=%B0%A8"
        try writeTEGroup(in: dir, snippets: [
            [
                "abbreviation": ";url",
                "label": "Encoded URL",
                "plainText": urlBody,
                "snippetType": TEImporter.TESnippetType.plainText.rawValue
            ],
            [
                "abbreviation": ";pct",
                "label": "Percentages",
                "plainText": "Save 50% off or 100%",
                "snippetType": TEImporter.TESnippetType.plainText.rawValue
            ]
        ])

        let result = try TEImporter.importFolder(dir)
        let byTrigger = Dictionary(
            uniqueKeysWithValues: (result.groups.first?.snippets ?? []).map { ($0.triggerKeyword, $0) }
        )

        XCTAssertEqual(byTrigger[";url"]?.replacementText, urlBody)
        XCTAssertEqual(byTrigger[";pct"]?.replacementText, "Save 50% off or 100%")
        XCTAssertTrue(result.diagnostics.isEmpty)
    }

    func testExistingDevTypeMacrosArePreservedVerbatim() throws {
        let dir = try makeTempDir()
        let nativeBody = "%filltext:name=Rate:default=50%%off% %date:yyyy-MM-dd% %snippet:sig% %key:enter%"
        let mixedBody = "Hi %filltext:name=Name%, today is %Y-%m-%d."
        try writeTEGroup(in: dir, snippets: [
            [
                "abbreviation": ";native",
                "label": "Native Macros",
                "plainText": nativeBody,
                "snippetType": TEImporter.TESnippetType.plainText.rawValue
            ],
            [
                "abbreviation": ";mixed",
                "label": "Mixed Macros",
                "plainText": mixedBody,
                "snippetType": TEImporter.TESnippetType.plainText.rawValue
            ]
        ])

        let result = try TEImporter.importFolder(dir)
        let byTrigger = Dictionary(
            uniqueKeysWithValues: (result.groups.first?.snippets ?? []).map { ($0.triggerKeyword, $0) }
        )

        XCTAssertEqual(byTrigger[";native"]?.replacementText, nativeBody)
        XCTAssertEqual(byTrigger[";mixed"]?.replacementText, "Hi %filltext:name=Name%, today is %date:yyyy-MM-dd%.")
        XCTAssertFalse(result.diagnostics.contains { $0.trigger == ";native" })
        XCTAssertTrue(result.diagnostics.contains {
            $0.trigger == ";mixed" && $0.severity == .translated && $0.reason == .placeholderTranslated
        })
    }

    // MARK: - Unsupported Directives & Preview Workbench Diagnostics

    func testUnsupportedDateDirectiveEmitsDowngradedDiagnosticInImportPreview() throws {
        let dir = try makeTempDir()
        try writeTEGroup(in: dir, snippets: [
            [
                "abbreviation": ";week",
                "label": "Week Number",
                "plainText": "Week %W of %Y",
                "snippetType": TEImporter.TESnippetType.plainText.rawValue
            ],
            [
                "abbreviation": ";badoffset",
                "label": "Bad Offset",
                "plainText": "%@+1Q%%Y-%m-%d",
                "snippetType": TEImporter.TESnippetType.plainText.rawValue
            ]
        ])

        let plan = try SnippetImporter.prepareImport(from: dir)
        let byTrigger = Dictionary(
            uniqueKeysWithValues: (plan.result.groups.first?.snippets ?? []).map { ($0.triggerKeyword, $0) }
        )

        XCTAssertEqual(byTrigger[";week"]?.replacementText, "Week %W of %date:yyyy%")
        XCTAssertEqual(byTrigger[";badoffset"]?.replacementText, "%@+1Q%%date:yyyy-MM-dd%")

        XCTAssertTrue(plan.result.diagnostics.contains {
            $0.trigger == ";week"
                && $0.severity == .downgraded
                && $0.reason == .unsupportedPlaceholder
                && $0.sourceToken == "%W"
        })
        XCTAssertTrue(plan.result.diagnostics.contains {
            $0.trigger == ";week"
                && $0.severity == .translated
                && $0.reason == .placeholderTranslated
        })
        XCTAssertTrue(plan.result.diagnostics.contains {
            $0.trigger == ";badoffset"
                && $0.severity == .downgraded
                && $0.reason == .unsupportedPlaceholder
                && $0.sourceToken == "%@+1Q%"
        })
    }

    // MARK: - Rich Text (RTF Markdown, Plain-Text Fallback, and RTFD Styling Preservation)

    func testRichTextMarkdownAndPlainTextFallbackTranslateDateTokens() throws {
        let dir = try makeTempDir()
        let boldFont = NSFontManager.shared.convert(NSFont.systemFont(ofSize: 13), toHaveTrait: .boldFontMask)
        let attr = NSMutableAttributedString(string: "Date: ", attributes: [.font: NSFont.systemFont(ofSize: 13)])
        attr.append(NSAttributedString(string: "%Y-%m-%d", attributes: [.font: boldFont]))
        let rtfData = try attr.data(
            from: NSRange(location: 0, length: attr.length),
            documentAttributes: [.documentType: NSAttributedString.DocumentType.rtf]
        )

        try writeTEGroup(in: dir, snippets: [
            [
                "abbreviation": ";richmd",
                "label": "Rich Markdown",
                "plainText": "Date: %Y-%m-%d",
                "richText": rtfData,
                "snippetType": TEImporter.TESnippetType.richText.rawValue
            ],
            [
                "abbreviation": ";richfallback",
                "label": "Rich Fallback",
                "plainText": "Fallback %B %e, %Y",
                "snippetType": TEImporter.TESnippetType.richText.rawValue
            ]
        ])

        let result = try TEImporter.importFolder(dir)
        let byTrigger = Dictionary(
            uniqueKeysWithValues: (result.groups.first?.snippets ?? []).map { ($0.triggerKeyword, $0) }
        )

        let richMD = try XCTUnwrap(byTrigger[";richmd"])
        XCTAssertEqual(richMD.contentFormat, .markdown)
        XCTAssertTrue(richMD.replacementText.contains("**%date:yyyy-MM-dd%**"))

        let richFallback = try XCTUnwrap(byTrigger[";richfallback"])
        XCTAssertEqual(richFallback.contentFormat, .markdown)
        XCTAssertEqual(richFallback.replacementText, "Fallback %date:MMMM d, yyyy%")

        XCTAssertTrue(result.diagnostics.contains {
            $0.trigger == ";richmd" && $0.severity == .translated && $0.reason == .placeholderTranslated
        })
        XCTAssertTrue(result.diagnostics.contains {
            $0.trigger == ";richfallback" && $0.severity == .translated && $0.reason == .placeholderTranslated
        })
    }

    func testRTFDTranslationPreservesStylingRangesAndAttachments() throws {
        let teFolder = try makeTempDir("te-rtfd-date")
        let rtfdDir = try makeTempDir("te-rtfd-store")
        let richTextStore = RichTextDocumentStore(directory: rtfdDir)

        let regularFont = NSFont.systemFont(ofSize: 13)
        let boldFont = NSFontManager.shared.convert(regularFont, toHaveTrait: .boldFontMask)

        let png = try makePNGData()
        let attachment = NSTextAttachment()
        attachment.fileWrapper = FileWrapper(regularFileWithContents: png)
        attachment.fileWrapper?.preferredFilename = "badge.png"

        let doc = NSMutableAttributedString(string: "Due: ", attributes: [.font: regularFont])
        doc.append(NSAttributedString(string: "%@+1D%%Y-%m-%d", attributes: [.font: boldFont]))
        doc.append(NSAttributedString(string: " ", attributes: [.font: regularFont]))
        doc.append(NSAttributedString(attachment: attachment))

        let rtfdData = try doc.data(
            from: NSRange(location: 0, length: doc.length),
            documentAttributes: [.documentType: NSAttributedString.DocumentType.rtfd]
        )

        try writeTEGroup(in: teFolder, snippets: [
            [
                "abbreviation": ";rtfddate",
                "label": "Styled Due Date",
                "plainText": "Due: %@+1D%%Y-%m-%d",
                "richText": rtfdData,
                "snippetType": TEImporter.TESnippetType.richText.rawValue
            ]
        ])

        let result = try TEImporter.importFolder(teFolder, richTextStore: richTextStore)
        let snippet = try XCTUnwrap(result.groups.first?.snippets.first)
        XCTAssertEqual(snippet.contentFormat, .rtfd)
        XCTAssertEqual(snippet.replacementText, "Due: %date:yyyy-MM-dd:+1D% ")

        let loaded = try XCTUnwrap(richTextStore.loadAttributedString(path: snippet.rtfdPath))
        XCTAssertTrue(loaded.string.contains("%date:yyyy-MM-dd:+1D%"))

        let nsText = loaded.string as NSString
        let macroRange = nsText.range(of: "%date:yyyy-MM-dd:+1D%")
        XCTAssertNotEqual(macroRange.location, NSNotFound)
        let macroFont = loaded.attribute(.font, at: macroRange.location, effectiveRange: nil) as? NSFont
        XCTAssertTrue(macroFont?.fontDescriptor.symbolicTraits.contains(.bold) ?? false)

        var attachmentCount = 0
        loaded.enumerateAttribute(
            .attachment,
            in: NSRange(location: 0, length: loaded.length),
            options: []
        ) { value, _, _ in
            if value is NSTextAttachment {
                attachmentCount += 1
            }
        }
        XCTAssertEqual(attachmentCount, 1)
    }

    // MARK: - Oversized Check & Shared Strftime Helper

    func testOversizedLimitStillAppliesAfterDateTokenExpansion() throws {
        let dir = try makeTempDir()
        // 20,000 copies of "%Y" = 40,000 chars raw, expands to "%date:yyyy%" runs or
        // separated tokens exceeding 100,000 chars after translation.
        let rawBody = String(repeating: "%Y\n", count: 10_000)
        XCTAssertLessThan(rawBody.count, SnippetImporter.SnippetImportLimits.maxReplacementCharacters)

        try writeTEGroup(in: dir, snippets: [
            [
                "abbreviation": ";huge",
                "label": "Huge Date Body",
                "plainText": rawBody,
                "snippetType": TEImporter.TESnippetType.plainText.rawValue
            ]
        ])

        let result = try TEImporter.importFolder(dir)
        XCTAssertEqual(result.snippetCount, 0)
        XCTAssertEqual(result.skippedOversized, 1)
        XCTAssertTrue(result.diagnostics.contains {
            $0.trigger == ";huge" && $0.severity == .skipped && $0.reason == .oversizedItem
        })
    }

    /// #463 diagnosed these TextExpander directives as unsupported; with #467's translator as the
    /// only importer emitter they must still be flagged, left literal, and not translated.
    func testDirectivesOutsideTheTextExpanderTableAreFlaggedUnsupportedAndLeftLiteral() {
        let text = "a %1M b %1S c %1h d %D e %F f %T g %R h %h i %k j %l k %P"
        let result = TextExpanderDateTokenTranslator.translate(text)
        XCTAssertEqual(result.text, text)
        XCTAssertFalse(result.didTranslate)
        XCTAssertEqual(
            Set(result.unsupportedTokens),
            ["%1M", "%1S", "%1h", "%D", "%F", "%T", "%R", "%h", "%k", "%l", "%P"]
        )

        // Supported 3-character tokens and URL-encoded hex bytes are unaffected.
        let supported = TextExpanderDateTokenTranslator.translate("%1m/%1d %1H:%M")
        XCTAssertTrue(supported.unsupportedTokens.isEmpty)
        XCTAssertTrue(supported.didTranslate)
        let encoded = TextExpanderDateTokenTranslator.translate("https://example.com/%DE%AD/%FF%1A")
        XCTAssertTrue(encoded.unsupportedTokens.isEmpty, "\(encoded.unsupportedTokens)")
    }

    func testSharedStrftimeConverterSupportsEspansoAndTextExpanderTokens() {
        XCTAssertEqual(EspansoImporter.convertStrftimeToDateFormat("%Y-%m-%d"), "yyyy-MM-dd")
        XCTAssertEqual(EspansoImporter.convertStrftimeToDateFormat("%1m/%1d/%Y"), "M/d/yyyy")
        XCTAssertEqual(EspansoImporter.convertStrftimeToDateFormat("%1H:%M %1I:%S %p"), "H:mm h:ss a")
        XCTAssertEqual(EspansoImporter.convertStrftimeToDateFormat("%F %T %%"), "yyyy-MM-dd HH:mm:ss %")
        XCTAssertEqual(EspansoImporter.convertStrftimeToDateFormat("Year %Y"), "'Year 'yyyy")
    }
}
