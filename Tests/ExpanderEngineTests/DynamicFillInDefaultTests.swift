import Foundation
import XCTest
@testable import ExpanderEngine

final class DynamicFillInDefaultTests: XCTestCase {

    private func fixedEnvironment(counters: MacroCounterStore? = nil) throws -> MacroEnvironment {
        var env = MacroEnvironment(
            locale: Locale(identifier: "en_US_POSIX"),
            timeZone: try XCTUnwrap(TimeZone(secondsFromGMT: 0))
        )
        if let counters {
            env.counters = counters
        }
        return env
    }

    private func fixedDate() throws -> Date {
        var components = DateComponents()
        components.calendar = Calendar(identifier: .gregorian)
        components.timeZone = TimeZone(secondsFromGMT: 0)
        components.year = 2_026
        components.month = 8
        components.day = 2
        components.hour = 10
        components.minute = 30
        return try XCTUnwrap(components.date)
    }

    func testExpandEvaluatesTextAndAreaDynamicDefaultsAndPreservesRawExpression() throws {
        let env = try fixedEnvironment()
        let now = try fixedDate()
        let context = MacroRenderContext(
            clipboardText: "Acme Corp",
            selectedText: "Quoted text",
            now: now,
            environment: env
        )
        let template = [
            "Due: %filltext:name=Due:default={{date:iso:+7d}}%",
            "Client: %filltext:name=Client:default={{clipboard}}%",
            "Quote: %fillarea:name=Quote:default={{selection}} ({{calc:12+8}})%",
            "Tier: %fillpopup:name=Tier:{{date:iso}}:Pro:default={{date:iso}}%",
            "Static: %filltext:name=Static:default=Hello%"
        ].joined(separator: "\n")

        let probe = MacroRenderer.expand(content: template, context: context)
        XCTAssertTrue(probe.needsFillIn)
        XCTAssertEqual(probe.fillFields.count, 5)

        let due = probe.fillFields[0]
        XCTAssertEqual(due.defaultValue, "2026-08-09")
        XCTAssertEqual(due.rawDefaultValue, "{{date:iso:+7d}}")
        XCTAssertTrue(due.hasDynamicDefault)

        let client = probe.fillFields[1]
        XCTAssertEqual(client.defaultValue, "Acme Corp")
        XCTAssertEqual(client.rawDefaultValue, "{{clipboard}}")
        XCTAssertTrue(client.hasDynamicDefault)

        let quote = probe.fillFields[2]
        XCTAssertEqual(quote.defaultValue, "Quoted text (20)")
        XCTAssertEqual(quote.rawDefaultValue, "{{selection}} ({{calc:12+8}})")
        XCTAssertTrue(quote.hasDynamicDefault)

        // Popup defaults remain static (out of scope for dynamic evaluation).
        let tier = probe.fillFields[3]
        XCTAssertEqual(tier.defaultValue, "{{date:iso}}")
        XCTAssertEqual(tier.rawDefaultValue, "{{date:iso}}")
        XCTAssertFalse(tier.hasDynamicDefault)

        let staticField = probe.fillFields[4]
        XCTAssertEqual(staticField.defaultValue, "Hello")
        XCTAssertEqual(staticField.rawDefaultValue, "Hello")
        XCTAssertFalse(staticField.hasDynamicDefault)

        // Preview with empty fillValues uses evaluated defaults for text/area fields.
        let preview = MacroRenderer.preview(content: template, fillValues: [:], context: context)
        XCTAssertNil(preview.failure)
        XCTAssertTrue(preview.text.contains("Due: 2026-08-09"))
        XCTAssertTrue(preview.text.contains("Client: Acme Corp"))
        XCTAssertTrue(preview.text.contains("Quote: Quoted text (20)"))
    }

    func testDefaultEvaluationIsSinglePassAndPreservesLiteralProvenance() throws {
        let env = try fixedEnvironment()
        let now = try fixedDate()
        let payload = "{{calc:2+2}} %| %shell:echo pwned%"
        let context = MacroRenderContext(
            clipboardText: payload,
            selectedText: payload,
            now: now,
            environment: env
        )
        let template = "%filltext:name=Clip:default={{clipboard}}% | %filltext:name=Sel:default=%%selection%"

        let probe = MacroRenderer.expand(content: template, context: context)
        XCTAssertEqual(probe.fillFields[0].defaultValue, payload)
        XCTAssertEqual(probe.fillFields[1].defaultValue, payload)

        // User-submitted values remain literal: true even if they contain macros.
        let expanded = MacroRenderer.expand(
            content: template,
            fillValues: [0: "{{calc:9+9}} %|", 1: payload],
            context: context
        )
        XCTAssertEqual(expanded.text, "{{calc:9+9}} %| | \(payload)")
        XCTAssertNil(expanded.cursorOffset)
    }

    func testDefaultEvaluationExcludesUnsafeMacrosAndDoesNotMutateCounters() throws {
        let suite = "devtype.dynamic.default.counter.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let counters = MacroCounterStore(defaults: defaults)
        var scriptInvocations = 0
        var env = try fixedEnvironment(counters: counters)
        env.scriptResolver = { _, _ in
            scriptInvocations += 1
            return .success("SHOULD_NOT_RUN")
        }
        let context = MacroRenderContext(clipboardText: "CLIP", now: try fixedDate(), environment: env)

        let unsafeDefault = [
            "%shell:echo hi%",
            "%script:run%",
            "{{shell:echo hi}}",
            "{{script:run}}",
            "%snippet:sig%",
            "{{snippet:sig}}",
            "%key:enter%",
            "%|",
            "{{cursor}}",
            "%filltext:name=Nested:default=X%",
            "{{counter:invoice}}",
            "%counter:invoice%"
        ].joined(separator: " ")

        let evaluated = MacroRenderer.evaluateDefaultValue(unsafeDefault, context: context)
        XCTAssertEqual(scriptInvocations, 0)
        XCTAssertEqual(counters.value(for: "invoice"), 0)
        XCTAssertTrue(evaluated.contains("%shell:echo hi%"))
        XCTAssertTrue(evaluated.contains("%script:run%"))
        XCTAssertTrue(evaluated.contains("{{shell:echo hi}}"))
        XCTAssertTrue(evaluated.contains("{{script:run}}"))
        XCTAssertTrue(evaluated.contains("%snippet:sig%"))
        XCTAssertTrue(evaluated.contains("{{snippet:sig}}"))
        XCTAssertTrue(evaluated.contains("%key:enter%"))
        XCTAssertTrue(evaluated.contains("%|"))
        XCTAssertTrue(evaluated.contains("{{cursor}}"))
        XCTAssertTrue(evaluated.contains("%filltext:name=Nested:default=X%"))
        XCTAssertTrue(evaluated.hasSuffix("1 1"))
    }

    func testEveryEscapedBareMacroIsReadAsTheFieldDefault() {
        for macro in ["selection", "clipboard", "url", "url:host", "app", "app_id", "window", "user", "username"] {
            let fields = MacroParser.fillFields(in: MacroParser.parse("%filltext:name=F:default=%%\(macro)%"))
            XCTAssertEqual(fields.first?.rawDefaultValue, "%\(macro)", macro)
        }
    }

    func testReferencesSelectionDetectsSelectionInsideFillInDefaults() {
        XCTAssertTrue(MacroRenderer.referencesSelection("Quote: %filltext:name=Q:default={{selection}}%"))
        XCTAssertTrue(MacroRenderer.referencesSelection("Quote: %fillarea:name=Q:default=%%selection%"))
        XCTAssertFalse(MacroRenderer.referencesSelection("Due: %filltext:name=D:default={{date:iso}}%"))
        XCTAssertTrue(MacroRenderer.referencesClipboard("Quote: %filltext:name=Q:default=%%clipboard%"))
    }

    func testTypinatorImportTranslatesSingleAndDoubleBracedDynamicDefaults() throws {
        let singleBrace = DynamicPlaceholderAdapter.adapt("Due: {?Due={shortdate}}", dialect: .typinator)
        XCTAssertEqual(singleBrace.text, "Due: %filltext:name=Due:default={{date:short}}%")
        XCTAssertFalse(singleBrace.hasUnadaptedDynamicPlaceholder)

        let doubleBrace = DynamicPlaceholderAdapter.adapt("Client: {{?Client<{clip}>}}", dialect: .typinator)
        XCTAssertEqual(doubleBrace.text, "Client: %filltext:name=Client:default={{clipboard}}%")
        XCTAssertFalse(doubleBrace.hasUnadaptedDynamicPlaceholder)

        // End-to-end expansion evaluates the imported dynamic default.
        let context = MacroRenderContext(
            clipboardText: "Initech",
            now: try fixedDate(),
            environment: try fixedEnvironment()
        )
        let probe = MacroRenderer.expand(content: doubleBrace.text, context: context)
        XCTAssertTrue(probe.needsFillIn)
        XCTAssertEqual(probe.fillFields.first?.defaultValue, "Initech")
        XCTAssertEqual(probe.fillFields.first?.rawDefaultValue, "{{clipboard}}")
        XCTAssertEqual(probe.fillFields.first?.hasDynamicDefault, true)
    }
}
