import XCTest
@testable import ExpanderEngine

/// Which snippet a shared trigger expands, for every pairing of delimiter and case rules.
///
/// With the conflict picker off the answers are v1.6.1's: case-sensitive before case-insensitive,
/// then library order, and the winner's delimiter rule decides when it fires. With the picker on,
/// every snippet whose rule fires at the keystroke is a candidate.
final class TriggerDuplicateOrderTests: XCTestCase {

    private struct Fired: Equatable, CustomStringConvertible {
        let typed: String
        let candidates: [String]
        var description: String { "\(candidates) at \"\(typed)\"" }
    }

    private func snippet(
        _ name: String,
        _ mode: ExpansionDelimiterMode,
        caseSensitive: Bool = false,
        trigger: String = "go",
        delimiters: DelimiterSet? = nil
    ) -> SnippetModel {
        var model = SnippetModel(
            title: name,
            triggerKeyword: trigger,
            replacementText: name,
            isCaseSensitive: caseSensitive,
            delimiterModeOverride: mode
        )
        if let delimiters {
            model.foldedExpansionPolicy = ExpansionPolicy(delimiterMode: mode, delimiterSet: delimiters)
        }
        return model
    }

    /// Types `text` one character at a time and stops at the first match, as the engine does: a
    /// fired trigger is erased, so later characters cannot reach it.
    private func firstFiring(_ library: [SnippetModel], typing text: String, picker: Bool) -> Fired? {
        let matcher = AbbreviationMatcher(snippets: library)
        var buffer: [Character] = []
        for character in text {
            buffer.append(character)
            if let match = matcher.match(
                characters: buffer,
                scopeContext: ScopeMatchContext(bundleID: "com.apple.Notes"),
                picksConflicts: { picker }
            ) {
                return Fired(typed: String(buffer), candidates: match.candidates.map(\.title))
            }
        }
        return nil
    }

    private func assertFires(
        _ library: [SnippetModel],
        typing text: String = "go ",
        off: Fired?,
        on: Fired?,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let offResult = firstFiring(library, typing: text, picker: false)
        // With the picker off only the first candidate expands; the rest serve URL fallback.
        XCTAssertEqual(offResult?.typed, off?.typed, "picker off", file: file, line: line)
        XCTAssertEqual(offResult?.candidates.first, off?.candidates.first, "picker off", file: file, line: line)
        XCTAssertEqual(firstFiring(library, typing: text, picker: true), on, "picker on", file: file, line: line)
    }

    func testImmediatePairFiresTheEarlierSnippet() {
        let a = snippet("A", .immediate), b = snippet("B", .immediate)
        assertFires([a, b], off: Fired(typed: "go", candidates: ["A"]), on: Fired(typed: "go", candidates: ["A", "B"]))
        assertFires([b, a], off: Fired(typed: "go", candidates: ["B"]), on: Fired(typed: "go", candidates: ["B", "A"]))
    }

    func testEarlierImmediateBeatsLaterBoundary() {
        let immediate = snippet("I", .immediate), boundary = snippet("B", .keepDelimiter)
        let fired = Fired(typed: "go", candidates: ["I"])
        assertFires([immediate, boundary], off: fired, on: fired)
    }

    func testEarlierBoundaryIsNotPreemptedByLaterImmediateWhenPickerIsOff() {
        let boundary = snippet("B", .keepDelimiter), immediate = snippet("I", .immediate)
        assertFires(
            [boundary, immediate],
            off: Fired(typed: "go ", candidates: ["B"]),
            on: Fired(typed: "go", candidates: ["I"])
        )
    }

    func testBoundaryPairFiresTheEarlierSnippetOnTheDelimiter() {
        let a = snippet("A", .keepDelimiter), b = snippet("B", .abandonDelimiter)
        assertFires([a, b], off: Fired(typed: "go ", candidates: ["A"]), on: Fired(typed: "go ", candidates: ["A", "B"]))
        assertFires([b, a], off: Fired(typed: "go ", candidates: ["B"]), on: Fired(typed: "go ", candidates: ["B", "A"]))
    }

    func testEarlierNarrowDelimiterSetKeepsOtherDelimitersFromReachingTheLaterSnippet() {
        let narrow = snippet("W", .keepDelimiter, delimiters: .whitespaceOnly)
        let wide = snippet("N", .keepDelimiter)
        assertFires([narrow, wide], typing: "go.", off: nil, on: Fired(typed: "go.", candidates: ["N"]))
        assertFires(
            [narrow, wide],
            off: Fired(typed: "go ", candidates: ["W"]),
            on: Fired(typed: "go ", candidates: ["W", "N"])
        )
    }

    func testCaseSensitiveWinsOverCaseInsensitiveInEitherLibraryOrderWhenPickerIsOff() {
        let sensitive = snippet("S", .immediate, caseSensitive: true)
        let insensitive = snippet("C", .immediate)
        assertFires(
            [sensitive, insensitive],
            off: Fired(typed: "go", candidates: ["S"]),
            on: Fired(typed: "go", candidates: ["S", "C"])
        )
        assertFires(
            [insensitive, sensitive],
            off: Fired(typed: "go", candidates: ["S"]),
            on: Fired(typed: "go", candidates: ["C", "S"])
        )
        // Another casing only ever reaches the case-insensitive snippet.
        let other = Fired(typed: "GO", candidates: ["C"])
        assertFires([insensitive, sensitive], typing: "GO ", off: other, on: other)
    }

    func testCaseSensitiveBoundaryIsNotPreemptedByCaseInsensitiveImmediateWhenPickerIsOff() {
        let sensitive = snippet("S", .keepDelimiter, caseSensitive: true)
        let insensitive = snippet("C", .immediate)
        for library in [[sensitive, insensitive], [insensitive, sensitive]] {
            assertFires(
                library,
                off: Fired(typed: "go ", candidates: ["S"]),
                on: Fired(typed: "go", candidates: ["C"])
            )
        }
    }

    func testAppScopedEarlierSnippetOnlyDecidesWhereItApplies() {
        var scoped = snippet("T", .keepDelimiter)
        scoped.includeApps = ["com.apple.Terminal"]
        let immediate = snippet("I", .immediate)
        let fired = Fired(typed: "go", candidates: ["I"])
        assertFires([scoped, immediate], off: fired, on: fired)
    }

    /// The tap callback reaches the matcher through `findMatch`, which must pass the preference on.
    func testEngineFindMatchFollowsThePickerPreference() {
        let engine = EventTapEngine()
        engine.snippets = [snippet("B", .keepDelimiter), snippet("I", .immediate)]

        engine.triggerConflictPickerEnabledProvider = { false }
        XCTAssertNil(engine.findMatch(in: "go"))
        XCTAssertEqual(engine.findMatch(in: "go ")?.snippet.title, "B")

        // Enabled with nothing to show it is still off: no picker would appear.
        engine.triggerConflictPickerEnabledProvider = { true }
        XCTAssertNil(engine.findMatch(in: "go"))

        engine.presentTriggerConflictPicker = { _, _, _, completion in completion(nil, false) }
        XCTAssertEqual(engine.findMatch(in: "go")?.snippet.title, "I")
    }
}
