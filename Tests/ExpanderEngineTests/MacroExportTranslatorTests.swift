@testable import ExpanderEngine
import XCTest

final class MacroExportTranslatorTests: XCTestCase {

    // MARK: - Reverse Date Format Mapping

    func testConvertDateFormatToStrftimeForEspansoAndTextExpander() {
        let isoEspanso = StrftimeDateFormatConverter.convertDateFormatToStrftime("yyyy-MM-dd", dialect: .espanso)
        XCTAssertEqual(isoEspanso.pattern, "%Y-%m-%d")
        XCTAssertFalse(isoEspanso.hadUnmappedTokens)

        let isoTE = StrftimeDateFormatConverter.convertDateFormatToStrftime("yyyy-MM-dd", dialect: .textExpander)
        XCTAssertEqual(isoTE.pattern, "%Y-%m-%d")
        XCTAssertFalse(isoTE.hadUnmappedTokens)

        let unpaddedTE = StrftimeDateFormatConverter.convertDateFormatToStrftime("M/d/yy h:mm a", dialect: .textExpander)
        XCTAssertEqual(unpaddedTE.pattern, "%1m/%e/%y %1I:%M %p")
        XCTAssertFalse(unpaddedTE.hadUnmappedTokens)

        let unpaddedEspanso = StrftimeDateFormatConverter.convertDateFormatToStrftime("M/d/yy", dialect: .espanso)
        XCTAssertEqual(unpaddedEspanso.pattern, "%-m/%-d/%y")
        XCTAssertFalse(unpaddedEspanso.hadUnmappedTokens)

        let preset = StrftimeDateFormatConverter.resolvePresetToUTS35("iso")
        XCTAssertEqual(preset, "yyyy-MM-dd")

        let escaped = StrftimeDateFormatConverter.convertDateFormatToStrftime("'100%' yyyy", dialect: .espanso)
        XCTAssertEqual(escaped.pattern, "100%% %Y")
        XCTAssertFalse(escaped.hadUnmappedTokens)
    }

    func testOffsetSecondsAndFormatting() {
        XCTAssertEqual(StrftimeDateFormatConverter.offsetSeconds(from: "+1d"), 86_400)
        XCTAssertEqual(StrftimeDateFormatConverter.offsetSeconds(from: "-2h"), -7_200)
        XCTAssertEqual(StrftimeDateFormatConverter.offsetSeconds(from: "+1w"), 604_800)
        XCTAssertEqual(StrftimeDateFormatConverter.formatDateOffset("+1d", uppercaseUnits: false), "+1d")
        XCTAssertEqual(StrftimeDateFormatConverter.formatDateOffset("-2w", uppercaseUnits: true), "-2W")
    }

    // MARK: - Espanso Translation

    func testEspansoTranslatesSupportedMacrosAndEmitsNativeVars() {
        let input = "Today {{date:yyyy-MM-dd|+1d}} {{clipboard}} {{random:hi|hey}} {{choice:a|b}} {{snippet:;sig}} {{cursor}}"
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

    func testEspansoTranslatesFillInsIntoFormVarAndShellScriptDeterministically() {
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

        let shellResult = MacroExportTranslator.translate(
            "Out: {{shell:echo should-not-run}}",
            for: .espanso,
            snippetTrigger: ";sh"
        )
        XCTAssertFalse(shellResult.hasLosses)
        XCTAssertEqual(shellResult.espansoVars.first?.kind, .shell(cmd: "echo should-not-run"))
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
        let input = "Hi %filltext:name=Name% {{clipboard}} {{selection}} {{uuid}} {{snippet:;sig}} {{date:iso|+1d}} {{cursor}}"
        let result = MacroExportTranslator.translate(input, for: .raycast, snippetTrigger: ";rc")

        XCTAssertFalse(result.hasLosses)
        XCTAssertEqual(
            result.text,
            "Hi {argument name=\"Name\"} {clipboard} {selection} {uuid} {snippet name=\";sig\"} {date offset=\"+1d\"} {cursor}"
        )
    }

    func testAlfredTranslatesSupportedPlaceholders() {
        let input = "{{clipboard}} {{uuid}} {{random:yes|no}} {{snippet:;sig}} {{date:yyyy-MM-dd|+1d}} {{cursor}}"
        let result = MacroExportTranslator.translate(input, for: .alfred, snippetTrigger: ";alf")

        XCTAssertFalse(result.hasLosses)
        XCTAssertEqual(
            result.text,
            "{clipboard} {uuid} {random:yes,no} {snippet:;sig} {date +1d:yyyy-MM-dd} {cursor}"
        )
    }

    // MARK: - Untranslatable Macros & Zero False Positives

    func testUntranslatableMacrosArePreservedVerbatimWithStructuredLosses() {
        let input = "Value: {{calc:2+2}} Count: %counter:id=ticket% Cond: %fillcond:flag=ok:yes=Y:no=N%"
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
