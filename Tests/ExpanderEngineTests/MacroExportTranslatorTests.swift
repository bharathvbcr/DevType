@testable import ExpanderEngine
import XCTest

final class MacroExportTranslatorTests: XCTestCase {

    // MARK: - Reverse Date Format Mapping

    func testConvertDateFormatToStrftimeForEspansoAndTextExpander() {
        let isoEspanso = StrftimeDateFormatConverter.convertDateFormatToStrftime("yyyy-MM-dd", dialect: .espanso)
        XCTAssertEqual(isoEspanso.pattern, "%Y-%m-%d")
        XCTAssertTrue(isoEspanso.isExact)

        let isoTE = StrftimeDateFormatConverter.convertDateFormatToStrftime("yyyy-MM-dd", dialect: .textExpander)
        XCTAssertEqual(isoTE.pattern, "%Y-%m-%d")
        XCTAssertTrue(isoTE.isExact)

        let unpaddedTE = StrftimeDateFormatConverter.convertDateFormatToStrftime("M/d/yy h:mm a", dialect: .textExpander)
        XCTAssertEqual(unpaddedTE.pattern, "%1m/%e/%y %1I:%M %p")
        XCTAssertTrue(unpaddedTE.isExact)

        let unpaddedEspanso = StrftimeDateFormatConverter.convertDateFormatToStrftime("M/d/yy", dialect: .espanso)
        XCTAssertEqual(unpaddedEspanso.pattern, "%-m/%-d/%y")
        XCTAssertTrue(unpaddedEspanso.isExact)
        XCTAssertEqual(
            StrftimeDateFormatConverter.convertDateFormatToStrftime("H:mm h", dialect: .espanso).pattern,
            "%-H:%M %-I"
        )

        let unmapped = StrftimeDateFormatConverter.convertDateFormatToStrftime("QQQ yyyy", dialect: .espanso)
        XCTAssertFalse(unmapped.isExact)

        let preset = StrftimeDateFormatConverter.resolvePresetToUTS35("iso")
        XCTAssertEqual(preset.pattern, "yyyy-MM-dd")
        XCTAssertFalse(preset.isApproximate)

        let escaped = StrftimeDateFormatConverter.convertDateFormatToStrftime("'100%' yyyy", dialect: .espanso)
        XCTAssertEqual(escaped.pattern, "100%% %Y")
        XCTAssertTrue(escaped.isExact)
    }

    func testOffsetSecondsAndFormatting() throws {
        func offset(_ raw: String) throws -> DateOffset { try XCTUnwrap(DateOffset.parse(raw)) }

        XCTAssertEqual(StrftimeDateFormatConverter.offsetSeconds(from: try offset("+1d")).seconds, 86_400)
        XCTAssertEqual(StrftimeDateFormatConverter.offsetSeconds(from: try offset("-2h")).seconds, -7_200)
        let week = StrftimeDateFormatConverter.offsetSeconds(from: try offset("+1w"))
        XCTAssertEqual(week.seconds, 604_800)
        XCTAssertTrue(week.isExact)
        XCTAssertFalse(StrftimeDateFormatConverter.offsetSeconds(from: try offset("+1M")).isExact)
        XCTAssertEqual(StrftimeDateFormatConverter.formatDateOffset(try offset("+1d")), "+1d")
        XCTAssertEqual(StrftimeDateFormatConverter.formatDateOffset(try offset("-2w"), uppercaseUnits: true), "-2W")
    }

    // MARK: - Date-picker fill-ins

    func testDatePickerFillInIsKeptAndReportedByEveryTarget() {
        let token = "%filldate:name=Due:format=HH:mm:default=+7d%"
        let targets: [ExportMacroTarget] = [
            .espanso, .textExpander, .raycast, .alfred, .csv, .tsv, .macOSTextReplacement
        ]
        for target in targets {
            let result = MacroExportTranslator.translate("By \(token).", for: target, snippetTrigger: ";due")
            XCTAssertTrue(result.text.contains(token), "\(target): \(result.text)")
            XCTAssertEqual(
                result.losses,
                [ExportMacroLoss(kind: .fillIn, macroName: "%filldate", snippetTrigger: ";due")],
                "\(target)"
            )
        }
    }

    // MARK: - Espanso Translation

    func testEspansoTranslatesSupportedMacrosAndEmitsNativeVars() {
        let input = "Today {{date:yyyy-MM-dd:+1d}} {{clipboard}} {{random:hi|hey}} "
            + "%fillpopup:name=Pick:a:b% {{snippet:;sig}} {{cursor}}"
        let result = MacroExportTranslator.translate(input, for: .espanso, snippetTrigger: ";demo")

        XCTAssertFalse(result.hasLosses)
        XCTAssertTrue(result.text.contains("$|$"))
        XCTAssertEqual(result.espansoVars.count, 5)
        XCTAssertEqual(
            result.espansoVars[0].kind,
            .date(format: "%Y-%m-%d", offsetSeconds: 86_400, locale: nil)
        )
        XCTAssertEqual(result.espansoVars[1].kind, .clipboard)
        XCTAssertEqual(result.espansoVars[2].kind, .random(choices: ["hi", "hey"]))
        XCTAssertEqual(result.espansoVars[3].kind, .choice(values: ["a", "b"]))
        XCTAssertEqual(result.espansoVars[4].kind, .match(trigger: ";sig"))
    }

    func testEspansoTranslatesFillInsIntoFormVar() {
        let formInput = "Hi %filltext:name=Name:default=Alex% %fillarea:name=Notes%"
        let formResult = MacroExportTranslator.translate(formInput, for: .espanso, snippetTrigger: ";form")
        XCTAssertFalse(formResult.hasLosses)
        XCTAssertEqual(formResult.espansoVars.count, 1)
        if case .form(let layout, let fields) = formResult.espansoVars[0].kind {
            XCTAssertTrue(layout.contains("[[name]]"))
            XCTAssertTrue(layout.contains("[[notes]]"))
            XCTAssertEqual(fields.count, 2)
            XCTAssertEqual(fields[0].defaultValue, "Alex")
            XCTAssertTrue(fields[1].multiline)
        } else {
            XCTFail("Expected .form var")
        }
    }

    /// Espanso would run a `shell` or `script` variable as soon as the trigger is typed, so no
    /// target may receive one: DevType's own approval does not travel with the file.
    func testScriptMacrosStayTextForEveryTargetAndAreReported() {
        let input = "A {{shell:echo one}} B {{script:/bin/echo two}} C %shell:echo three% D %script:/bin/echo four%"
        for target in [
            ExportMacroTarget.espanso, .textExpander, .raycast, .alfred, .csv, .tsv, .macOSTextReplacement
        ] {
            let result = MacroExportTranslator.translate(input, for: target, snippetTrigger: ";sh")
            XCTAssertEqual(result.text, input, "\(target)")
            XCTAssertEqual(result.espansoVars, [], "\(target)")
            XCTAssertEqual(result.losses.map(\.kind), Array(repeating: .shellScript, count: 4), "\(target)")
            XCTAssertEqual(
                result.losses.map(\.macroName), ["{{shell}}", "{{script}}", "%shell", "%script"], "\(target)"
            )
        }
    }

    func testEspansoReportsDatesItCannotReproduce() {
        let month = MacroExportTranslator.translate("{{date:iso:+1M}}", for: .espanso, snippetTrigger: ";m")
        XCTAssertEqual(month.losses.map(\.macroName), ["{{date:+1M}}"])
        let quarter = MacroExportTranslator.translate("{{date:QQQ yyyy}}", for: .espanso, snippetTrigger: ";q")
        XCTAssertEqual(quarter.losses.map(\.macroName), ["{{date:QQQ yyyy}}"])
    }

    // MARK: - TextExpander Translation

    func testTextExpanderTranslatesCursorDateAndClipboard() {
        let input = "Date: {{date:yyyy-MM-dd}} Clip: {{clipboard}} Here: {{cursor}}"
        let result = MacroExportTranslator.translate(input, for: .textExpander, snippetTrigger: ";te")

        XCTAssertFalse(result.hasLosses)
        XCTAssertEqual(result.text, "Date: %Y-%m-%d Clip: %clipboard Here: %|")
    }

    // MARK: - Raycast & Alfred Translation

    func testRaycastTranslatesSupportedPlaceholders() {
        let input = "Hi %filltext:name=Name% {{clipboard}} {{selection}} {{uuid}} {{snippet:;sig}} {{date:iso:+1d}} {{cursor}}"
        let result = MacroExportTranslator.translate(input, for: .raycast, snippetTrigger: ";rc")

        XCTAssertFalse(result.hasLosses)
        XCTAssertEqual(
            result.text,
            "Hi {argument name=\"Name\"} {clipboard} {selection} {uuid} {snippet name=\";sig\"} {date format=\"yyyy-MM-dd\" offset=\"+1d\"} {cursor}"
        )
    }

    func testAlfredTranslatesSupportedPlaceholders() {
        let input = "{{clipboard}} {{uuid}} {{random:yes|no}} {{snippet:;sig}} {{date:yyyy-MM-dd:+1d}} {{cursor}}"
        let result = MacroExportTranslator.translate(input, for: .alfred, snippetTrigger: ";alf")

        XCTAssertFalse(result.hasLosses)
        XCTAssertEqual(
            result.text,
            "{clipboard} {random:UUID} {random:yes,no} {snippet:;sig} {date +1d:yyyy-MM-dd} {cursor}"
        )
    }

    // MARK: - Untranslatable Macros & Zero False Positives

    func testUntranslatableMacrosArePreservedVerbatimWithStructuredLosses() {
        let input = "Value: {{calc:2+2}} Count: %counter:ticket:+2% "
            + "Cond: %fillcond:name=Tier:Pro:Free%%fillbranch:Pro%Yes%fillbranch:Free%No%fillcondend%"
        let result = MacroExportTranslator.translate(input, for: .espanso, snippetTrigger: ";adv")

        XCTAssertTrue(result.hasLosses)
        XCTAssertEqual(result.text, input)
        XCTAssertEqual(result.losses.map(\.kind), [.calc, .counter, .fillConditional])
        XCTAssertEqual(result.losses.map(\.snippetTrigger), [";adv", ";adv", ";adv"])
    }

    func testPlainTextAndUnknownMustacheTagsProduceZeroLosses() {
        let plain = "Hello {{user.name}}, welcome to DevType! Price is 100%."
        for target in [
            ExportMacroTarget.espanso,
            .textExpander,
            .raycast,
            .alfred,
            .csv,
            .tsv,
            .macOSTextReplacement
        ] {
            let result = MacroExportTranslator.translate(plain, for: target, snippetTrigger: ";plain")
            XCTAssertFalse(result.hasLosses, "Unexpected loss for \(target): \(result.losses)")
            XCTAssertEqual(result.text, plain)
        }
    }
}
