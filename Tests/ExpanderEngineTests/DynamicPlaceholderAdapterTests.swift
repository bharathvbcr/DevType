import AppKit
import Foundation
import XCTest
@testable import ExpanderEngine

final class DynamicPlaceholderAdapterTests: XCTestCase {

    // MARK: - Basic Cursor & Clipboard

    func testCursorAndClipboardExactTranslations() {
        let alfred = DynamicPlaceholderAdapter.adapt("Hello {clipboard}, edit {cursor}", dialect: .alfred)
        XCTAssertEqual(alfred.text, "Hello {{clipboard}}, edit {{cursor}}")
        XCTAssertFalse(alfred.hasUnadaptedDynamicPlaceholder)
        XCTAssertFalse(alfred.hasApproximatePlaceholder)
        XCTAssertTrue(alfred.hasTranslatedPlaceholders)
        XCTAssertEqual(alfred.nodes.count, 2)
        XCTAssertEqual(alfred.nodes[0].kind, .clipboard(modifier: nil))
        XCTAssertEqual(alfred.nodes[0].confidence, .exact)
        XCTAssertEqual(alfred.nodes[0].span, DynamicPlaceholderAdapter.SourceSpan(start: 6, end: 17))
        XCTAssertEqual(alfred.nodes[1].kind, .cursor)
        XCTAssertEqual(alfred.nodes[1].confidence, .exact)
    }

    func testClipboardCaseModifiersAndHistoryIndices() {
        let raycast = DynamicPlaceholderAdapter.adapt(
            "{clipboard | uppercase} {clipboard | lowercase} {clipboard | titlecase} {clipboard | snakecase} {clipboard | kebabcase} {clipboard | camelcase} {clipboard | raw}",
            dialect: .raycast
        )
        XCTAssertEqual(
            raycast.text,
            "{{upper:{{clipboard}}}} {{lower:{{clipboard}}}} {{title:{{clipboard}}}} {{snake:{{clipboard}}}} {{kebab:{{clipboard}}}} {{camel:{{clipboard}}}} {{clipboard}}"
        )
        XCTAssertFalse(raycast.hasUnadaptedDynamicPlaceholder)
        XCTAssertTrue(raycast.nodes.allSatisfy { $0.confidence == .exact })

        let alfredMods = DynamicPlaceholderAdapter.adapt(
            "{clipboard:uppercase} {clipboard:lowercase} {clipboard:capitals} {clipboard:0}",
            dialect: .alfred
        )
        XCTAssertEqual(
            alfredMods.text,
            "{{upper:{{clipboard}}}} {{lower:{{clipboard}}}} {{title:{{clipboard}}}} {{clipboard}}"
        )
        XCTAssertFalse(alfredMods.hasUnadaptedDynamicPlaceholder)

        // History index > 0 is unsupported (DevType only exposes live clipboard).
        let history = DynamicPlaceholderAdapter.adapt("Prev: {clipboard:2} and {clipboard offset=3}", dialect: .alfred)
        XCTAssertTrue(history.hasUnadaptedDynamicPlaceholder)
        XCTAssertEqual(history.unsupportedNodes.count, 2)
        XCTAssertEqual(history.text, "Prev: {clipboard:2} and {clipboard offset=3}")
    }

    // MARK: - Dates, Times, Formats, and Relative Date Math

    func testAlfredAndRaycastDateAndTimeFormats() {
        let alfred = DynamicPlaceholderAdapter.adapt(
            "{date} | {date:short} | {date:long} | {time} | {time:short} | {datetime:medium} | {isodate}",
            dialect: .alfred
        )
        XCTAssertEqual(
            alfred.text,
            "{{date}} | {{date:short}} | {{date:long}} | {{time}} | {{date:timeshort}} | {{date:datetime}} | {{date:iso}}"
        )
        XCTAssertFalse(alfred.hasUnadaptedDynamicPlaceholder)
        XCTAssertTrue(alfred.nodes.allSatisfy { $0.confidence == .exact })

        let approx = DynamicPlaceholderAdapter.adapt("Stamp: {datetime:short}", dialect: .alfred)
        XCTAssertEqual(approx.text, "Stamp: {{date:M/d/yy, h:mm a}}")
        XCTAssertEqual(approx.nodes.first?.confidence, .approximate)
        XCTAssertTrue(approx.hasApproximatePlaceholder)

        let raycast = DynamicPlaceholderAdapter.adapt(
            "{date format=\"yyyy/MM/dd\"} {time format=\"HH:mm\"}",
            dialect: .raycast
        )
        XCTAssertEqual(raycast.text, "{{date:yyyy/MM/dd}} {{date:HH:mm}}")
        XCTAssertFalse(raycast.hasUnadaptedDynamicPlaceholder)
    }

    func testRelativeDateMathForBothDialects() {
        let alfred = DynamicPlaceholderAdapter.adapt(
            "Tomorrow: {date +1d}, Last week: {date -1w:yyyy-MM-dd}, Next month: {date +2M}, Soon: {time +30m}",
            dialect: .alfred
        )
        XCTAssertEqual(
            alfred.text,
            "Tomorrow: {{date:+1d}}, Last week: {{date:yyyy-MM-dd:-1w}}, Next month: {{date:+2M}}, Soon: {{date:time:+30m}}"
        )
        XCTAssertFalse(alfred.hasUnadaptedDynamicPlaceholder)

        let raycast = DynamicPlaceholderAdapter.adapt(
            "Due {date +1d} and {date offset=\"+3d\" format=\"yyyy-MM-dd\"}",
            dialect: .raycast
        )
        XCTAssertEqual(raycast.text, "Due {{date:+1d}} and {{date:yyyy-MM-dd:+3d}}")
        XCTAssertFalse(raycast.hasUnadaptedDynamicPlaceholder)
    }

    func testRaycastTimezonePreservedWithExactConfidenceAndRoundTrips() {
        let adapted = DynamicPlaceholderAdapter.adapt(
            "{date format=\"yyyy-MM-dd\" timezone=\"America/New_York\"} | {date offset=\"+1d\" timezone=\"UTC\"} | {date timezone=\"UTC+05:30\"} | {time timezone=\"Asia/Tokyo\"} | {datetime timezone=\"Europe/London\"} | {isodate timezone=\"UTC\"}",
            dialect: .raycast
        )
        XCTAssertEqual(
            adapted.text,
            "{{date:yyyy-MM-dd:tz=America/New_York}} | {{date:+1d:tz=UTC}} | {{date:tz=UTC+05:30}} | {{date:time:tz=Asia/Tokyo}} | {{date:datetime:tz=Europe/London}} | {{date:iso:tz=UTC}}"
        )
        XCTAssertFalse(adapted.hasUnadaptedDynamicPlaceholder)
        XCTAssertFalse(adapted.hasApproximatePlaceholder)
        XCTAssertTrue(adapted.nodes.allSatisfy { $0.confidence == .exact })

        // An unrecognized timezone is dropped (never interpolated) and downgrades confidence.
        let invalidTZ = DynamicPlaceholderAdapter.adapt(
            "{date format=\"yyyy-MM-dd\" timezone=\"Mars/Olympus\"}",
            dialect: .raycast
        )
        XCTAssertEqual(invalidTZ.text, "{{date:yyyy-MM-dd}}")
        XCTAssertEqual(invalidTZ.nodes.first?.confidence, .approximate)
        XCTAssertTrue(invalidTZ.hasApproximatePlaceholder)

        // A value that would smuggle another modifier in through ':' is dropped the same way.
        let smuggled = DynamicPlaceholderAdapter.adapt(
            "{date format=\"yyyy-MM-dd\" timezone=\"UTC:locale=fr_FR\"}",
            dialect: .raycast
        )
        XCTAssertEqual(smuggled.text, "{{date:yyyy-MM-dd}}")
        XCTAssertEqual(smuggled.nodes.first?.confidence, .approximate)

        // Round-trip through DynamicTemplateEngine: 2026-08-02 15:04:05 GMT is 2026-08-03 00:04:05 in Asia/Tokyo.
        let roundTrip = DynamicPlaceholderAdapter.adapt(
            "{date format=\"yyyy-MM-dd HH:mm\" timezone=\"Asia/Tokyo\"}",
            dialect: .raycast
        )
        XCTAssertEqual(roundTrip.text, "{{date:yyyy-MM-dd HH:mm:tz=Asia/Tokyo}}")
        XCTAssertEqual(roundTrip.nodes.first?.confidence, .exact)

        var components = DateComponents()
        components.calendar = Calendar(identifier: .gregorian)
        components.timeZone = TimeZone(identifier: "GMT")
        components.year = 2_026
        components.month = 8
        components.day = 2
        components.hour = 15
        components.minute = 4
        components.second = 5
        let fixedNow = components.date!
        let env = MacroEnvironment(locale: Locale(identifier: "en_US_POSIX"), timeZone: TimeZone(identifier: "GMT")!)
        let expanded = DynamicTemplateEngine.shared.resolve(roundTrip.text, currentDate: fixedNow, environment: env)
        XCTAssertEqual(expanded.text, "2026-08-03 00:04")
    }

    func testDateComponentPlaceholders() {
        let adapted = DynamicPlaceholderAdapter.adapt(
            "{year}-{month}-{day} ({weekday}) {hour}:{minute}:{second}",
            dialect: .alfred
        )
        XCTAssertEqual(
            adapted.text,
            // year/day/weekday map to DateFormatLibrary's named presets (yyyy, dd, EEEE).
            "{{date:year}}-{{date:MM}}-{{date:day}} ({{date:weekday}}) {{date:HH}}:{{date:mm}}:{{date:ss}}"
        )
        XCTAssertFalse(adapted.hasUnadaptedDynamicPlaceholder)
    }

    // MARK: - UUID & Random

    func testUUIDAndRandomPlaceholders() {
        let adapted = DynamicPlaceholderAdapter.adapt(
            "ID: {uuid} / {random:UUID} / {uuid | lowercase}",
            dialect: .raycast
        )
        XCTAssertEqual(adapted.text, "ID: {{uuid}} / {{uuid}} / {{uuid:lower}}")
        XCTAssertFalse(adapted.hasUnadaptedDynamicPlaceholder)

        let choice = DynamicPlaceholderAdapter.adapt("Pick: {random:alpha,beta,gamma}", dialect: .alfred)
        XCTAssertEqual(choice.text, "Pick: {{random:alpha|beta|gamma}}")
        XCTAssertEqual(choice.nodes.first?.confidence, .exact)
        XCTAssertFalse(choice.hasUnadaptedDynamicPlaceholder)
    }

    // MARK: - Nested Snippet References

    func testNestedSnippetReferenceTranslation() {
        let alfred = DynamicPlaceholderAdapter.adapt("Footer: {snippet:!sig}", dialect: .alfred)
        XCTAssertEqual(alfred.text, "Footer: {{snippet:!sig}}")
        XCTAssertEqual(alfred.nodes.first?.kind, .snippet(trigger: "!sig"))
        XCTAssertEqual(alfred.nodes.first?.confidence, .exact)

        let raycast = DynamicPlaceholderAdapter.adapt("Footer: {snippet name=\"sig\"}", dialect: .raycast)
        XCTAssertEqual(raycast.text, "Footer: {{snippet:sig}}")
        XCTAssertEqual(raycast.nodes.first?.kind, .snippet(trigger: "sig"))
        XCTAssertEqual(raycast.nodes.first?.confidence, .exact)
    }

    // MARK: - Raycast Arguments (Text & Popup via FillInBuilder.fillPopup)

    func testRaycastArgumentTextAndPopupFields() {
        let textArg = DynamicPlaceholderAdapter.adapt(
            "Hi {argument name=\"Recipient\" default=\"Team\"}, see {argument}",
            dialect: .raycast
        )
        XCTAssertEqual(
            textArg.text,
            "Hi \(FillInBuilder.fillText(name: "Recipient", defaultValue: "Team")), see \(FillInBuilder.fillText(name: "Argument", defaultValue: ""))"
        )
        XCTAssertFalse(textArg.hasUnadaptedDynamicPlaceholder)
        XCTAssertEqual(textArg.nodes.count, 2)
        XCTAssertEqual(textArg.nodes[0].kind, .textArgument(name: "Recipient", defaultValue: "Team"))
        XCTAssertEqual(textArg.nodes[1].kind, .textArgument(name: "Argument", defaultValue: nil))

        let popupArg = DynamicPlaceholderAdapter.adapt(
            "Env: {argument name=\"Environment\" options=\"dev, staging, prod\" default=\"staging\"}",
            dialect: .raycast
        )
        let expectedPopup = FillInBuilder.fillPopup(
            name: "Environment",
            options: ["dev", "staging", "prod"],
            defaultValue: "staging"
        )
        XCTAssertEqual(popupArg.text, "Env: \(expectedPopup)")
        XCTAssertFalse(popupArg.hasUnadaptedDynamicPlaceholder)
        XCTAssertEqual(
            popupArg.nodes.first?.kind,
            .popupArgument(name: "Environment", options: ["dev", "staging", "prod"], defaultValue: "staging")
        )
        XCTAssertEqual(popupArg.nodes.first?.confidence, .exact)
    }

    // MARK: - Selection Placeholders

    func testSelectionPlaceholderAndCaseModifiersTranslateWithExactConfidence() {
        let plain = DynamicPlaceholderAdapter.adapt("``` {selection} ```", dialect: .raycast)
        XCTAssertEqual(plain.text, "``` {{selection}} ```")
        XCTAssertFalse(plain.hasUnadaptedDynamicPlaceholder)
        XCTAssertEqual(plain.nodes.count, 1)
        XCTAssertEqual(plain.nodes[0].kind, .selection(modifier: nil))
        XCTAssertEqual(plain.nodes[0].confidence, .exact)

        let upper = DynamicPlaceholderAdapter.adapt("{selection | uppercase}", dialect: .raycast)
        XCTAssertEqual(upper.text, "{{upper:{{selection}}}}")
        XCTAssertFalse(upper.hasUnadaptedDynamicPlaceholder)
        XCTAssertEqual(upper.nodes[0].kind, .selection(modifier: .uppercase))
        XCTAssertEqual(upper.nodes[0].confidence, .exact)

        let colonLower = DynamicPlaceholderAdapter.adapt("{selection:lowercase}", dialect: .alfred)
        XCTAssertEqual(colonLower.text, "{{lower:{{selection}}}}")
        XCTAssertEqual(colonLower.nodes[0].kind, .selection(modifier: .lowercase))
        XCTAssertEqual(colonLower.nodes[0].confidence, .exact)

        let raw = DynamicPlaceholderAdapter.adapt("{selection | raw}", dialect: .raycast)
        XCTAssertEqual(raw.text, "{{selection}}")
        XCTAssertEqual(raw.nodes[0].kind, .selection(modifier: .raw))
        XCTAssertEqual(raw.nodes[0].confidence, .exact)
    }

    func testSelectionRejectsUnknownAttributesNumericIndexAndUnknownChainedModifiers() {
        let badAttr = DynamicPlaceholderAdapter.adapt("{selection format=\"md\"}", dialect: .raycast)
        XCTAssertEqual(badAttr.text, "{selection format=\"md\"}")
        XCTAssertTrue(badAttr.hasUnadaptedDynamicPlaceholder)
        XCTAssertEqual(badAttr.unsupportedNodes.first?.kind, .unsupported(keyword: "selection"))

        let unknownChain = DynamicPlaceholderAdapter.adapt("{selection | uppercase | unknownmod}", dialect: .raycast)
        XCTAssertEqual(unknownChain.text, "{selection | uppercase | unknownmod}")
        XCTAssertTrue(unknownChain.hasUnadaptedDynamicPlaceholder)
        XCTAssertEqual(unknownChain.unsupportedNodes.first?.confidence, .unsupported)

        let numericIndex = DynamicPlaceholderAdapter.adapt("{selection:0}", dialect: .alfred)
        XCTAssertEqual(numericIndex.text, "{selection:0}")
        XCTAssertTrue(numericIndex.hasUnadaptedDynamicPlaceholder)
    }

    func testRaycastTrimEncodingAndChainedPipeModifiersTranslateWithExactConfidence() {
        let clipboardChain = DynamicPlaceholderAdapter.adapt(
            "https://example.com/search?q={clipboard | trim | percent-encoded}",
            dialect: .raycast
        )
        XCTAssertEqual(
            clipboardChain.text,
            "https://example.com/search?q={{trim | percent-encoded:{{clipboard}}}}"
        )
        XCTAssertFalse(clipboardChain.hasUnadaptedDynamicPlaceholder)
        XCTAssertFalse(clipboardChain.hasApproximatePlaceholder)
        XCTAssertEqual(clipboardChain.nodes.count, 1)
        XCTAssertEqual(clipboardChain.nodes[0].kind, .clipboard(modifier: .percentEncoded))
        XCTAssertEqual(clipboardChain.nodes[0].confidence, .exact)

        let expandedURL = MacroRenderer.expand(
            content: clipboardChain.text,
            clipboardText: "  hello world & café  "
        )
        XCTAssertEqual(expandedURL.text, "https://example.com/search?q=hello%20world%20%26%20caf%C3%A9")
        XCTAssertNil(expandedURL.failure)

        let selectionChain = DynamicPlaceholderAdapter.adapt(
            "{selection | trim | lower | json-encoded}",
            dialect: .raycast
        )
        XCTAssertEqual(selectionChain.text, "{{trim | lower | json-encoded:{{selection}}}}")
        XCTAssertFalse(selectionChain.hasUnadaptedDynamicPlaceholder)
        XCTAssertEqual(selectionChain.nodes[0].kind, .selection(modifier: .jsonEncoded))
        XCTAssertEqual(selectionChain.nodes[0].confidence, .exact)

        let expandedSelection = MacroRenderer.expand(
            content: selectionChain.text,
            clipboardText: "",
            selectedText: "  Say \"HI\"\n  "
        )
        XCTAssertEqual(expandedSelection.text, "say \\\"hi\\\"")
        XCTAssertNil(expandedSelection.failure)

        let argumentChain = DynamicPlaceholderAdapter.adapt(
            "{\"q\": \"{argument name=\"Query\" | trim | lower | json}\"}",
            dialect: .raycast
        )
        let expectedFill = FillInBuilder.fillText(name: "Query", defaultValue: "")
        XCTAssertEqual(
            argumentChain.text,
            "{\"q\": \"%case:trim | lower | json-encoded%\(expectedFill)%caseend%\"}"
        )
        XCTAssertFalse(argumentChain.hasUnadaptedDynamicPlaceholder)
        XCTAssertFalse(argumentChain.hasApproximatePlaceholder)
        XCTAssertEqual(argumentChain.nodes[0].confidence, .exact)

        let expandedArg = MacroRenderer.expand(
            content: argumentChain.text,
            fillValues: [0: "  Hello \"World\"\\n  "],
            clipboardText: ""
        )
        XCTAssertEqual(expandedArg.text, "{\"q\": \"hello \\\"world\\\"\\\\n\"}")
        XCTAssertNil(expandedArg.failure)

        // Aliases: percent-encode, urlencode, json-encode, json
        let aliases = DynamicPlaceholderAdapter.adapt(
            "{clipboard | urlencode} {selection | percent-encode} {argument name=\"A\" | json-encode}",
            dialect: .raycast
        )
        XCTAssertEqual(
            aliases.text,
            "{{percent-encoded:{{clipboard}}}} {{percent-encoded:{{selection}}}} %case:json-encoded%\(FillInBuilder.fillText(name: "A", defaultValue: ""))%caseend%"
        )
        XCTAssertTrue(aliases.nodes.allSatisfy { $0.confidence == .exact })

        // Unknown modifier fallbacks: clipboard/selection stay unsupported, argument stays approximate.
        let badClipboard = DynamicPlaceholderAdapter.adapt("{clipboard | trim | bogus}", dialect: .raycast)
        XCTAssertEqual(badClipboard.text, "{clipboard | trim | bogus}")
        XCTAssertTrue(badClipboard.hasUnadaptedDynamicPlaceholder)
        XCTAssertEqual(badClipboard.nodes.first?.confidence, .unsupported)

        let badArg = DynamicPlaceholderAdapter.adapt("{argument name=\"Query\" | trim | bogus}", dialect: .raycast)
        XCTAssertEqual(badArg.text, expectedFill)
        XCTAssertFalse(badArg.hasUnadaptedDynamicPlaceholder)
        XCTAssertTrue(badArg.hasApproximatePlaceholder)
        XCTAssertEqual(badArg.nodes.first?.confidence, .approximate)
    }

    // MARK: - Unsupported Tokens & Code Braces Safety

    func testUnsupportedTokensPreserveLiteralAndRecordSpan() {
        let input = "Selected: {shell:whoami} and {applescript:return 1}"
        let adapted = DynamicPlaceholderAdapter.adapt(input, dialect: .raycast)
        XCTAssertEqual(adapted.text, input)
        XCTAssertTrue(adapted.hasUnadaptedDynamicPlaceholder)
        XCTAssertEqual(adapted.unsupportedNodes.count, 2)
        XCTAssertEqual(adapted.unsupportedNodes[0].rawToken, "{shell:whoami}")
        XCTAssertEqual(adapted.unsupportedNodes[0].span, DynamicPlaceholderAdapter.SourceSpan(start: 10, end: 24))
        XCTAssertEqual(adapted.unsupportedNodes[1].rawToken, "{applescript:return 1}")
    }

    func testCodeBracesAndExistingDoubleBraceMacrosAreUntouched() {
        let code = "func run() { return {{date}} + 1 } // {notAKeyword}"
        let adapted = DynamicPlaceholderAdapter.adapt(code, dialect: .raycast)
        XCTAssertEqual(adapted.text, code)
        XCTAssertTrue(adapted.nodes.isEmpty)
        XCTAssertFalse(adapted.hasUnadaptedDynamicPlaceholder)
    }

    // MARK: - Typinator Dialect

    /// Typinator's input fields are double-braced. Fixtures are synthetic (written from the
    /// reviewer's description of the syntax, not taken from a real Typinator export).
    func testTypinatorDoubleBracedInputFieldsBecomeFillIns() {
        let adapted = DynamicPlaceholderAdapter.adapt(
            "Hi {{?Name}}, from {{?City<Paris>}} via {{?Mode(Car|*Train)}} and {{date}}",
            dialect: .typinator
        )
        let expected = "Hi \(FillInBuilder.fillText(name: "Name", defaultValue: "")), "
            + "from \(FillInBuilder.fillText(name: "City", defaultValue: "Paris")) "
            + "via \(FillInBuilder.fillPopup(name: "Mode", options: ["Car", "Train"], defaultValue: "Train")) "
            + "and {{date}}"
        XCTAssertEqual(adapted.text, expected)
        XCTAssertEqual(adapted.nodes.map(\.rawToken), ["{{?Name}}", "{{?City<Paris>}}", "{{?Mode(Car|*Train)}}"])

        // Other dialects keep `{{?...}}` verbatim.
        XCTAssertEqual(DynamicPlaceholderAdapter.adapt("{{?Name}}", dialect: .alfred).text, "{{?Name}}")
    }

    func testTypinatorCursorClipboardDateAndFillInMacros() {
        let basic = DynamicPlaceholderAdapter.adapt(
            "Paste {clip} ({clip:upper}) on {YYYY}-{MM}-{DD+7} at {HH}:{mm} {^}",
            dialect: .typinator
        )
        XCTAssertEqual(
            basic.text,
            "Paste {{clipboard}} ({{upper:{{clipboard}}}}) on {{date:year}}-{{date:MM}}-{{date:day:+7d}} at {{date:HH}}:{{date:mm}} {{cursor}}"
        )
        XCTAssertFalse(basic.hasUnadaptedDynamicPlaceholder)
        XCTAssertFalse(basic.hasApproximatePlaceholder)
        XCTAssertTrue(basic.nodes.allSatisfy { $0.confidence == .exact })

        let fillIns = DynamicPlaceholderAdapter.adapt(
            "Hi {?Name=Alex}, env={?Env|dev|*staging|prod}, pick={?(A|B)}, bare={?}",
            dialect: .typinator
        )
        let expectedText = "Hi \(FillInBuilder.fillText(name: "Name", defaultValue: "Alex")), "
            + "env=\(FillInBuilder.fillPopup(name: "Env", options: ["dev", "staging", "prod"], defaultValue: "staging")), "
            + "pick=\(FillInBuilder.fillPopup(name: "Choice", options: ["A", "B"], defaultValue: "")), "
            + "bare=\(FillInBuilder.fillText(name: "Input", defaultValue: ""))"
        XCTAssertEqual(fillIns.text, expectedText)
        XCTAssertFalse(fillIns.hasUnadaptedDynamicPlaceholder)

        let temporal = DynamicPlaceholderAdapter.adapt(
            "{shortdate} / {longdate} / {shorttime} / {longtime}",
            dialect: .typinator
        )
        XCTAssertEqual(
            temporal.text,
            "{{date:short}} / {{date:long}} / {{date:timeshort}} / {{date:h:mm:ss a z}}"
        )
        XCTAssertTrue(temporal.hasApproximatePlaceholder)
        XCTAssertEqual(temporal.approximateNodes.map(\.rawToken), ["{longtime}"])

        let unsupported = DynamicPlaceholderAdapter.adapt(
            "Wait {delay:1} assign {#set x=1} badcase {case:bogus} bare {if} keep {notAMacro}",
            dialect: .typinator
        )
        XCTAssertEqual(
            unsupported.text,
            "Wait {delay:1} assign {#set x=1} badcase {case:bogus} bare {if} keep {notAMacro}"
        )
        XCTAssertTrue(unsupported.hasUnadaptedDynamicPlaceholder)
        XCTAssertEqual(
            unsupported.unsupportedNodes.map(\.rawToken),
            ["{delay:1}", "{#set x=1}", "{case:bogus}", "{if}"]
        )

        // Typinator-only sigils must stay untouched in other dialects.
        let otherDialect = DynamicPlaceholderAdapter.adapt(
            "Keep {^} {?Name} {#counter} {/MyScript} {include:sig} {case:upper}x{/case} {if a}b{/if}",
            dialect: .alfred
        )
        XCTAssertEqual(
            otherDialect.text,
            "Keep {^} {?Name} {#counter} {/MyScript} {include:sig} {case:upper}x{/case} {if a}b{/if}"
        )
        XCTAssertTrue(otherDialect.nodes.isEmpty)
    }

    func testTypinatorCountersIncludesCaseConditionalsAndInlineScripts() throws {
        // Counters: bare, positive step, negative step, hyphenated name, and non-counter edge cases.
        let counters = DynamicPlaceholderAdapter.adapt(
            "Inv {#invoice} step {#invoice+5} dec {#my-counter-2} comment {# note} set {#set a=1}",
            dialect: .typinator
        )
        XCTAssertEqual(
            counters.text,
            "Inv {{counter:invoice}} step {{counter:invoice:+5}} dec {{counter:my-counter:-2}} comment {# note} set {#set a=1}"
        )
        XCTAssertEqual(counters.unsupportedNodes.map(\.rawToken), ["{# note}", "{#set a=1}"])
        XCTAssertEqual(
            counters.nodes.prefix(3).map(\.kind),
            [
                .counter(name: "invoice", step: 1),
                .counter(name: "invoice", step: 5),
                .counter(name: "my-counter", step: -2)
            ]
        )
        XCTAssertTrue(counters.nodes.prefix(3).allSatisfy { $0.confidence == .exact })

        // Includes: colon and space-separated forms.
        let includes = DynamicPlaceholderAdapter.adapt(
            "Header {include:hdr} Footer {include sig}",
            dialect: .typinator
        )
        XCTAssertEqual(includes.text, "Header {{snippet:hdr}} Footer {{snippet:sig}}")
        XCTAssertEqual(includes.referencedSnippetTriggers, ["hdr", "sig"])
        XCTAssertFalse(includes.hasUnadaptedDynamicPlaceholder)
        XCTAssertTrue(includes.nodes.allSatisfy { $0.confidence == .exact })

        // Case transforms: single transform, pipe chain, and closing {/case} (must not match {/Script}).
        let caseBlock = DynamicPlaceholderAdapter.adapt(
            "{case:upper}hello {clip}{/case} / {case:trim | lower}World{/case}",
            dialect: .typinator
        )
        XCTAssertEqual(
            caseBlock.text,
            "%case:upper%hello {{clipboard}}%caseend% / %case:trim | lower%World%caseend%"
        )
        XCTAssertFalse(caseBlock.hasUnadaptedDynamicPlaceholder)
        XCTAssertFalse(caseBlock.hasExecutableScript)
        XCTAssertTrue(caseBlock.nodes.allSatisfy { $0.confidence == .exact })

        // Inline external script tokens: {/ScriptName} and {/ScriptName arg} -> approximate.
        let scripts = DynamicPlaceholderAdapter.adapt(
            "Run {/MyScript} and {/FormatDate iso}",
            dialect: .typinator
        )
        XCTAssertEqual(scripts.text, "Run {{script:MyScript}} and {{script:FormatDate iso}}")
        XCTAssertTrue(scripts.hasExecutableScript)
        XCTAssertTrue(scripts.hasApproximatePlaceholder)
        XCTAssertFalse(scripts.hasUnadaptedDynamicPlaceholder)
        XCTAssertEqual(
            scripts.nodes.map(\.kind),
            [
                .executableScript(command: "MyScript"),
                .executableScript(command: "FormatDate iso")
            ]
        )

        // Conditionals: single-branch %fillpart: and multi-branch %fillcond:, plus malformed/unclosed.
        let singleCond = DynamicPlaceholderAdapter.adapt(
            "Hi {if vip}VIP {clip}{/if}!",
            dialect: .typinator
        )
        let expectedSingle = try FillInBuilder.fillPart(name: "vip", defaultFlag: "yes", content: "VIP {{clipboard}}")
        XCTAssertEqual(singleCond.text, "Hi \(expectedSingle)!")
        XCTAssertTrue(singleCond.hasApproximatePlaceholder)
        XCTAssertFalse(singleCond.hasUnadaptedDynamicPlaceholder)
        XCTAssertEqual(singleCond.nodes.first?.kind, .conditional(name: "vip", branches: ["vip"]))

        let branchCond = DynamicPlaceholderAdapter.adapt(
            "{if formal}Dear Sir{elseif friendly}Hey{else}Hello{/if}",
            dialect: .typinator
        )
        let expectedBranch = try FillInBuilder.fillConditional(
            name: "formal",
            branches: [
                FillInBranch(label: "formal", content: "Dear Sir"),
                FillInBranch(label: "friendly", content: "Hey"),
                FillInBranch(label: "Else", content: "Hello")
            ],
            defaultBranch: "formal"
        )
        XCTAssertEqual(branchCond.text, expectedBranch)
        XCTAssertTrue(branchCond.hasApproximatePlaceholder)
        XCTAssertFalse(branchCond.hasUnadaptedDynamicPlaceholder)

        // An unclosed {if} and a {/if} with no opener before it stay unsupported and never match {/Script}.
        let malformedCond = DynamicPlaceholderAdapter.adapt(
            "Stray {/if} and broken {if open}no close",
            dialect: .typinator
        )
        XCTAssertEqual(malformedCond.text, "Stray {/if} and broken {if open}no close")
        XCTAssertFalse(malformedCond.hasExecutableScript)
        XCTAssertEqual(malformedCond.unsupportedNodes.map(\.rawToken), ["{/if}", "{if open}"])
    }

    func testPlaceholdersInsideConditionalKeepTheirDiagnosticsAndSourceSpans() {
        let single = DynamicPlaceholderAdapter.adapt("é {if vip}{key:Return} {clip}{/if}", dialect: .aText)
        XCTAssertEqual(single.nodes.count, 1, "A conditional is still one edit over its whole block")
        XCTAssertEqual(single.unsupportedNodes.map(\.rawToken), ["{key:Return}"])
        XCTAssertEqual(
            (single.originalText as NSString).substring(with: single.unsupportedNodes[0].span.nsRange),
            "{key:Return}"
        )

        let source = "{if a}{include:sig}{elseif b}{/Helper}{else}{delay:1}{/if}"
        let branched = DynamicPlaceholderAdapter.adapt(source, dialect: .typinator)
        XCTAssertEqual(branched.nodes.count, 1)
        XCTAssertEqual(branched.referencedSnippetTriggers, ["sig"])
        XCTAssertTrue(branched.hasExecutableScript)
        XCTAssertEqual(branched.approximateNodes.map(\.rawToken), [source, "{/Helper}"])
        XCTAssertEqual(branched.unsupportedNodes.map(\.rawToken), ["{delay:1}"])
        for node in branched.allNodes {
            XCTAssertEqual((source as NSString).substring(with: node.span.nsRange), node.rawToken)
        }

        // The attributed path applies only the outer edit.
        let (attributed, _) = DynamicPlaceholderAdapter.adapt(NSAttributedString(string: source), dialect: .typinator)
        XCTAssertEqual(attributed.string, branched.text)
    }

    func testDeeplyNestedConditionalsAdaptInBoundedTime() throws {
        // Adapting each level twice would need 2^2000 passes here, so completing is the assertion.
        let depth = 2_000
        let input = String(repeating: "{if a}", count: depth) + "x" + String(repeating: "{/if}", count: depth)
        for dialect in [DynamicPlaceholderAdapter.PlaceholderDialect.typinator, .aText] {
            let result = DynamicPlaceholderAdapter.adapt(input, dialect: dialect)
            let inner = try FillInBuilder.fillPart(name: "a", defaultFlag: "yes", content: "x")
            XCTAssertEqual(
                result.text,
                String(repeating: "{if a}", count: depth - 1) + inner + String(repeating: "{/if}", count: depth - 1)
            )
            XCTAssertEqual(result.unsupportedNodes.count, 2 * (depth - 1), "Refused outer tags are reported")
        }
    }

    func testAttributedStringAdaptationPreservesStylesAndAttachments() throws {
        let boldFont = NSFont.boldSystemFont(ofSize: 13)
        let italicFont = NSFont.systemFont(ofSize: 13)
        let source = NSMutableAttributedString(
            string: "Hello {?Name=Alex} ",
            attributes: [.font: boldFont, .foregroundColor: NSColor.systemRed]
        )

        let attachment = NSTextAttachment()
        let wrapper = FileWrapper(regularFileWithContents: try TestPNG.makePNGData())
        wrapper.preferredFilename = "icon.png"
        attachment.fileWrapper = wrapper
        source.append(NSAttributedString(attachment: attachment))

        source.append(NSAttributedString(
            string: " on {YYYY} from {clip} via {/CustomScript} wait {delay:1}",
            attributes: [.font: italicFont, .foregroundColor: NSColor.systemBlue]
        ))

        let (adaptedAttributed, result) = DynamicPlaceholderAdapter.adapt(source, dialect: .typinator)
        let expectedFillIn = FillInBuilder.fillText(name: "Name", defaultValue: "Alex")
        XCTAssertTrue(adaptedAttributed.string.contains("Hello \(expectedFillIn) "))
        XCTAssertTrue(adaptedAttributed.string.contains(" on {{date:year}} from {{clipboard}} via {{script:CustomScript}} wait {delay:1}"))
        XCTAssertTrue(result.hasTranslatedPlaceholders)
        XCTAssertTrue(result.hasExecutableScript)
        XCTAssertEqual(result.approximateNodes.map(\.rawToken), ["{/CustomScript}"])
        XCTAssertEqual(result.unsupportedNodes.map(\.rawToken), ["{delay:1}"])

        // Leading run preserves bold font and red color.
        let leadingColor = adaptedAttributed.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor
        XCTAssertEqual(leadingColor, NSColor.systemRed)
        let leadingFont = adaptedAttributed.attribute(.font, at: 0, effectiveRange: nil) as? NSFont
        XCTAssertEqual(leadingFont, boldFont)

        // Trailing run preserves blue color.
        let trailingColor = adaptedAttributed.attribute(
            .foregroundColor,
            at: adaptedAttributed.length - 1,
            effectiveRange: nil
        ) as? NSColor
        XCTAssertEqual(trailingColor, NSColor.systemBlue)

        // Inline NSTextAttachment remains intact.
        var attachmentCount = 0
        adaptedAttributed.enumerateAttribute(
            .attachment,
            in: NSRange(location: 0, length: adaptedAttributed.length),
            options: []
        ) { value, _, _ in
            if value is NSTextAttachment { attachmentCount += 1 }
        }
        XCTAssertEqual(attachmentCount, 1)
    }

    // MARK: - aText Dialect

    func testATextDateClipboardCursorFillInAndUnsupportedVariables() {
        let basic = DynamicPlaceholderAdapter.adapt(
            "Paste {clip} ({clipboard:upper}) on {YYYY}-{MM}-{DD+7} at {HH}:{mm} {|}",
            dialect: .aText
        )
        XCTAssertEqual(
            basic.text,
            "Paste {{clipboard}} ({{upper:{{clipboard}}}}) on {{date:year}}-{{date:MM}}-{{date:day:+7d}} at {{date:HH}}:{{date:mm}} {{cursor}}"
        )
        XCTAssertFalse(basic.hasUnadaptedDynamicPlaceholder)
        XCTAssertFalse(basic.hasApproximatePlaceholder)
        XCTAssertTrue(basic.nodes.allSatisfy { $0.confidence == .exact })

        let fillIns = DynamicPlaceholderAdapter.adapt(
            "Hi {field:Name=Alex}, env={fillin:Env|dev|*staging|prod}, pick={popup:A,*B}, input={input:Role}",
            dialect: .aText
        )
        let expectedFillIns = "Hi \(FillInBuilder.fillText(name: "Name", defaultValue: "Alex")), "
            + "env=\(FillInBuilder.fillPopup(name: "Env", options: ["dev", "staging", "prod"], defaultValue: "staging")), "
            + "pick=\(FillInBuilder.fillPopup(name: "Choice", options: ["A", "B"], defaultValue: "B")), "
            + "input=\(FillInBuilder.fillText(name: "Role", defaultValue: ""))"
        XCTAssertEqual(fillIns.text, expectedFillIns)
        XCTAssertFalse(fillIns.hasUnadaptedDynamicPlaceholder)

        let unsupported = DynamicPlaceholderAdapter.adapt(
            "Run {python:print(1)} press {key:Return} wait {delay:1} env {env:USER} keep {notAMacro}",
            dialect: .aText
        )
        XCTAssertEqual(
            unsupported.text,
            "Run {python:print(1)} press {key:Return} wait {delay:1} env {env:USER} keep {notAMacro}"
        )
        XCTAssertTrue(unsupported.hasUnadaptedDynamicPlaceholder)
        XCTAssertEqual(
            unsupported.unsupportedNodes.map(\.rawToken),
            ["{python:print(1)}", "{key:Return}", "{delay:1}", "{env:USER}"]
        )

        // aText-only `{|}` cursor sigil stays untouched in non-aText dialects.
        let otherDialect = DynamicPlaceholderAdapter.adapt("Keep {|} and {field:Name}", dialect: .alfred)
        XCTAssertEqual(otherDialect.text, "Keep {|} and {field:Name}")
        XCTAssertTrue(otherDialect.nodes.isEmpty)
    }

    func testATextCountersIncludesCaseConditionalsAndInlineScripts() throws {
        let counters = DynamicPlaceholderAdapter.adapt(
            "A={counter} B={counter:ticket} C={counter:ticket:+3} D={#seq-1} E={#set k=v}",
            dialect: .aText
        )
        XCTAssertEqual(
            counters.text,
            "A={{counter:default}} B={{counter:ticket}} C={{counter:ticket:+3}} D={{counter:seq:-1}} E={#set k=v}"
        )
        XCTAssertEqual(counters.unsupportedNodes.map(\.rawToken), ["{#set k=v}"])

        let includesAndCase = DynamicPlaceholderAdapter.adapt(
            "{case:title}{include:greeting}{/case} {include sig}",
            dialect: .aText
        )
        XCTAssertEqual(
            includesAndCase.text,
            "%case:title%{{snippet:greeting}}%caseend% {{snippet:sig}}"
        )
        XCTAssertEqual(includesAndCase.referencedSnippetTriggers, ["greeting", "sig"])
        XCTAssertFalse(includesAndCase.hasExecutableScript)
        XCTAssertFalse(includesAndCase.hasUnadaptedDynamicPlaceholder)

        let scripts = DynamicPlaceholderAdapter.adapt(
            "Sh={shell:echo hi} AS={applescript:beep} Ext={/CustomScript}",
            dialect: .aText
        )
        XCTAssertEqual(
            scripts.text,
            "Sh={{script:echo hi}} AS={{script:applescript:beep}} Ext={{script:CustomScript}}"
        )
        XCTAssertTrue(scripts.hasExecutableScript)
        XCTAssertFalse(scripts.hasUnadaptedDynamicPlaceholder)
        XCTAssertEqual(scripts.approximateNodes.map(\.rawToken), ["{/CustomScript}"])

        let cond = DynamicPlaceholderAdapter.adapt(
            "{if morning}Good morning{else}Good afternoon{/if}",
            dialect: .aText
        )
        let expectedCond = try FillInBuilder.fillConditional(
            name: "morning",
            branches: [
                FillInBranch(label: "morning", content: "Good morning"),
                FillInBranch(label: "Else", content: "Good afternoon")
            ],
            defaultBranch: "morning"
        )
        XCTAssertEqual(cond.text, expectedCond)
        XCTAssertTrue(cond.hasApproximatePlaceholder)
        XCTAssertFalse(cond.hasUnadaptedDynamicPlaceholder)
    }
}
