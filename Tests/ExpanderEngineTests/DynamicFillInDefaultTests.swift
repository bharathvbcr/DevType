import AppKit
import XCTest
@testable import ExpanderEngine

final class DynamicFillInDefaultTests: XCTestCase {
    private var fixedDate: Date {
        Date(timeIntervalSince1970: 1_700_000_000) // 2023-11-14T22:13:20Z
    }

    private func utcEnvironment(
        counters: MacroCounterStore = .shared,
        captures: [String: String] = [:],
        scriptResolver: ((ScriptMacroKind, String) -> Result<String, ScriptExecutionFailure>)? = nil
    ) -> MacroEnvironment {
        MacroEnvironment(
            locale: Locale(identifier: "en_US_POSIX"),
            timeZone: TimeZone(secondsFromGMT: 0) ?? .current,
            counters: counters,
            regexCaptures: captures,
            scriptResolver: scriptResolver
        )
    }

    func testExpandEvaluatesDynamicDefaultsForTextAndAreaFields() {
        let template = [
            "%filltext:name=Due:default={{date:iso:+7d}}%",
            "%filltext:name=Clip:default={{clipboard}}%",
            "%filltext:name=Sel:default={{upper:{{selection}}}}%",
            "%filltext:name=Total:default={{calc:6*7}}%",
            "%filltext:name=Ticket:default={{ticket}}%",
            "%fillarea:name=Summary:default=Date: %%date:iso:+1d%% / ID: %%uuid:short%%%"
        ].joined(separator: " | ")

        let result = MacroRenderer.expand(
            content: template,
            clipboardText: "Acme",
            selectedText: "order-42",
            now: fixedDate,
            environment: utcEnvironment(captures: ["ticket": "INC-99"])
        )

        XCTAssertTrue(result.needsFillIn)
        XCTAssertEqual(result.fillFields.count, 6)
        XCTAssertEqual(result.fillFields[0].defaultValue, "2023-11-21")
        XCTAssertEqual(result.fillFields[0].rawDefaultValue, "{{date:iso:+7d}}")
        XCTAssertEqual(result.fillFields[1].defaultValue, "Acme")
        XCTAssertEqual(result.fillFields[1].rawDefaultValue, "{{clipboard}}")
        XCTAssertEqual(result.fillFields[2].defaultValue, "ORDER-42")
        XCTAssertEqual(result.fillFields[2].rawDefaultValue, "{{upper:{{selection}}}}")
        XCTAssertEqual(result.fillFields[3].defaultValue, "42")
        XCTAssertEqual(result.fillFields[3].rawDefaultValue, "{{calc:6*7}}")
        XCTAssertEqual(result.fillFields[4].defaultValue, "INC-99")
        XCTAssertEqual(result.fillFields[4].rawDefaultValue, "{{ticket}}")
        XCTAssertTrue(result.fillFields[5].defaultValue.hasPrefix("Date: 2023-11-15 / ID: "))
        XCTAssertEqual(result.fillFields[5].defaultValue.count, "Date: 2023-11-15 / ID: ".count + 8)
        XCTAssertEqual(result.fillFields[5].rawDefaultValue, "Date: %date:iso:+1d% / ID: %uuid:short%")
    }

    func testRenderDocumentEvaluatesOmittedFieldDefaultsAndKeepsSubmittedValuesLiteral() {
        let template = "Due: %filltext:name=Due:default={{date:iso:+7d}}% / Note: %filltext:name=Note:default={{clipboard}}%"
        let result = MacroRenderer.expand(
            content: template,
            fillValues: [1: "{{calc:2+2}} {{cursor}}"],
            clipboardText: "ignored",
            now: fixedDate,
            environment: utcEnvironment()
        )

        XCTAssertEqual(result.text, "Due: 2023-11-21 / Note: {{calc:2+2}} {{cursor}}")
        XCTAssertNil(result.cursorOffset)
    }

    func testClipboardAndSelectionInsideDefaultsStayStrictlyLiteralInSinglePass() {
        let hostile = "{{calc:2+2}} {{cursor}} %|"
        let template = "A=%filltext:name=Clip:default={{clipboard}}% B=%filltext:name=Sel:default={{selection}}%"

        let probe = MacroRenderer.expand(
            content: template,
            clipboardText: hostile,
            selectedText: hostile,
            now: fixedDate,
            environment: utcEnvironment()
        )
        XCTAssertEqual(probe.fillFields[0].defaultValue, hostile)
        XCTAssertEqual(probe.fillFields[1].defaultValue, hostile)

        let expanded = MacroRenderer.expand(
            content: template,
            fillValues: [0: probe.fillFields[0].defaultValue],
            clipboardText: hostile,
            selectedText: hostile,
            now: fixedDate,
            environment: utcEnvironment()
        )
        XCTAssertEqual(expanded.text, "A=\(hostile) B=\(hostile)")
        XCTAssertNil(expanded.cursorOffset)
    }

    func testSideEffectingAndRecursiveMacrosAreExcludedFromDefaults() throws {
        let suite = "devtype.filldefault.safety.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let counters = MacroCounterStore(defaults: defaults)

        var scriptInvocations = 0
        let env = utcEnvironment(counters: counters) { _, _ in
            scriptInvocations += 1
            return .success("EXECUTED")
        }

        let template = [
            "%filltext:name=Shell:default=%%shell:echo hi%%%",
            "%filltext:name=Script:default={{script:echo hi}}%",
            "%filltext:name=Nested:default={{snippet:sig}}%",
            "%filltext:name=Counter:default={{counter:invoice}}%",
            "%filltext:name=Anchors:default=ab{{cursor}}cd%%key:enter%%ef%"
        ].joined(separator: " ")

        let result = MacroRenderer.expand(
            content: template,
            lookup: { trigger in trigger == "sig" ? "EXPANDED_SNIPPET" : nil },
            clipboardText: "",
            now: fixedDate,
            environment: env
        )

        XCTAssertEqual(scriptInvocations, 0)
        XCTAssertEqual(counters.value(for: "invoice"), 0)
        XCTAssertEqual(result.fillFields[0].defaultValue, "%shell:echo hi%")
        XCTAssertEqual(result.fillFields[1].defaultValue, "{{script:echo hi}}")
        XCTAssertEqual(result.fillFields[2].defaultValue, "{{snippet:sig}}")
        XCTAssertEqual(result.fillFields[3].defaultValue, "1")
        XCTAssertEqual(result.fillFields[4].defaultValue, "abcdef")
    }

    func testPopupPartAndConditionalDefaultsRemainStatic() {
        let template = [
            "%fillpopup:name=When:default={{date:iso}}:{{clipboard}}%",
            "%fillpart:name=Opt:default=yes%body%fillpartend%",
            "%fillcond:name=Mode:default={{date:iso}}%%fillbranch:{{date:iso}}%ok%fillcondend%"
        ].joined(separator: " ")

        let result = MacroRenderer.expand(
            content: template,
            clipboardText: "ClipValue",
            now: fixedDate,
            environment: utcEnvironment()
        )
        XCTAssertEqual(result.fillFields[0].defaultValue, "{{date:iso}}")
        XCTAssertEqual(result.fillFields[1].defaultValue, "yes")
        XCTAssertEqual(result.fillFields[2].defaultValue, "{{date:iso}}")
    }

    func testReferencesSelectionDetectsSelectionInsideFillInDefaults() {
        XCTAssertTrue(MacroRenderer.referencesSelection("%filltext:name=Quote:default={{selection}}%"))
        XCTAssertTrue(MacroRenderer.referencesSelection("%fillarea:name=Quote:default={{upper:{{selection}}}}%"))
        XCTAssertFalse(MacroRenderer.referencesSelection("%filltext:name=Quote:default={{clipboard}}%"))
        XCTAssertFalse(
            MacroRenderer.referencesSelection(
                "%filltext:name=Quote:default={{selection}}%",
                captures: ["selection": "captured"]
            )
        )
    }

    func testRTFDRichTextCompilerPreservesRawDefaultValueAcrossRenumbering() {
        let attributed = NSMutableAttributedString(string: "A: %filltext:name=First:default={{date:iso}}%\n")
        attributed.append(NSAttributedString(attachment: NSTextAttachment()))
        attributed.append(NSAttributedString(string: "\nB: %filltext:name=Second:default={{date:iso:+7d}}%"))

        let compiled = RTFDRichTextCompiler.compile(
            attributedString: attributed,
            clipboardText: "",
            now: fixedDate,
            environment: utcEnvironment()
        )

        XCTAssertEqual(compiled.fillFields.count, 2)
        XCTAssertEqual(compiled.fillFields[0].id, 0)
        XCTAssertEqual(compiled.fillFields[0].defaultValue, "2023-11-14")
        XCTAssertEqual(compiled.fillFields[0].rawDefaultValue, "{{date:iso}}")
        XCTAssertEqual(compiled.fillFields[1].id, 1)
        XCTAssertEqual(compiled.fillFields[1].defaultValue, "2023-11-21")
        XCTAssertEqual(compiled.fillFields[1].rawDefaultValue, "{{date:iso:+7d}}")
    }
}
