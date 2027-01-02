import XCTest
@testable import ExpanderEngine

final class AutoCorrectionEvaluatorTests: XCTestCase {

    // MARK: - Opt-in Defaults

    func testDisabledByDefaultProducesNoMatches() {
        let evaluator = AutoCorrectionEvaluator(rules: .disabled)
        XCTAssertNil(evaluator.evaluate(characters: Array("THis "), bundleID: "com.apple.TextEdit"))
        XCTAssertNil(evaluator.evaluate(characters: Array("Hello. world "), bundleID: "com.apple.TextEdit"))
    }

    // MARK: - Double-Initial Capitals

    func testDoubleInitialCapitalFixesAccidentalShiftHold() {
        let rules = AutoCorrectionRuleSet(
            fixDoubleInitialCapitals: true,
            capitalizeSentenceStarts: false,
            excludedBundleIDs: []
        )
        let evaluator = AutoCorrectionEvaluator(rules: rules)

        let match = evaluator.evaluate(characters: Array("THis "), bundleID: "com.apple.TextEdit")
        XCTAssertNotNil(match)
        XCTAssertEqual(match?.rule, .doubleInitialCapital)
        XCTAssertEqual(match?.originalWord, "THis")
        XCTAssertEqual(match?.correctedWord, "This")
        XCTAssertEqual(match?.terminator, " ")
    }

    func testDoubleInitialCapitalWorksWithPunctuationDelimiters() {
        let rules = AutoCorrectionRuleSet(
            fixDoubleInitialCapitals: true,
            capitalizeSentenceStarts: false,
            excludedBundleIDs: []
        )
        let evaluator = AutoCorrectionEvaluator(rules: rules)

        let match = evaluator.evaluate(characters: Array("I said HEllo,"), bundleID: "com.apple.Notes")
        XCTAssertEqual(match?.originalWord, "HEllo")
        XCTAssertEqual(match?.correctedWord, "Hello")
        XCTAssertEqual(match?.terminator, ",")
    }

    func testDoubleInitialCapitalSkipsAcronymsCamelCaseAndShortWords() {
        let rules = AutoCorrectionRuleSet(
            fixDoubleInitialCapitals: true,
            capitalizeSentenceStarts: false,
            excludedBundleIDs: []
        )
        let evaluator = AutoCorrectionEvaluator(rules: rules)

        // All-uppercase acronyms
        XCTAssertNil(evaluator.evaluate(characters: Array("API "), bundleID: "com.apple.Notes"))
        XCTAssertNil(evaluator.evaluate(characters: Array("HTTP "), bundleID: "com.apple.Notes"))
        XCTAssertNil(evaluator.evaluate(characters: Array("NASA "), bundleID: "com.apple.Notes"))

        // Short words (< 3 letters)
        XCTAssertNil(evaluator.evaluate(characters: Array("OK "), bundleID: "com.apple.Notes"))
        XCTAssertNil(evaluator.evaluate(characters: Array("ID "), bundleID: "com.apple.Notes"))
        XCTAssertNil(evaluator.evaluate(characters: Array("IT "), bundleID: "com.apple.Notes"))

        // camelCase / PascalCase / mixed-case technical identifiers
        XCTAssertNil(evaluator.evaluate(characters: Array("iPhone "), bundleID: "com.apple.Notes"))
        XCTAssertNil(evaluator.evaluate(characters: Array("NSView "), bundleID: "com.apple.Notes"))
        XCTAssertNil(evaluator.evaluate(characters: Array("CGEvent "), bundleID: "com.apple.Notes"))
        XCTAssertNil(evaluator.evaluate(characters: Array("URLSession "), bundleID: "com.apple.Notes"))
        XCTAssertNil(evaluator.evaluate(characters: Array("UIKit "), bundleID: "com.apple.Notes"))

        // Already correctly capitalized or lowercase
        XCTAssertNil(evaluator.evaluate(characters: Array("This "), bundleID: "com.apple.Notes"))
        XCTAssertNil(evaluator.evaluate(characters: Array("this "), bundleID: "com.apple.Notes"))

        // Words containing digits or underscores
        XCTAssertNil(evaluator.evaluate(characters: Array("V2ray "), bundleID: "com.apple.Notes"))
        XCTAssertNil(evaluator.evaluate(characters: Array("AB_cd "), bundleID: "com.apple.Notes"))
    }

    // MARK: - Sentence-Start Capitalization

    func testSentenceStartCapitalizesAfterSentenceEndingPunctuationAndSpace() {
        let rules = AutoCorrectionRuleSet(
            fixDoubleInitialCapitals: false,
            capitalizeSentenceStarts: true,
            excludedBundleIDs: []
        )
        let evaluator = AutoCorrectionEvaluator(rules: rules)

        let afterPeriod = evaluator.evaluate(characters: Array("Done. next "), bundleID: "com.apple.Notes")
        XCTAssertEqual(afterPeriod?.rule, .sentenceStartCapitalization)
        XCTAssertEqual(afterPeriod?.originalWord, "next")
        XCTAssertEqual(afterPeriod?.correctedWord, "Next")
        XCTAssertEqual(afterPeriod?.terminator, " ")

        let afterExclamation = evaluator.evaluate(characters: Array("Great! let "), bundleID: "com.apple.Notes")
        XCTAssertEqual(afterExclamation?.originalWord, "let")
        XCTAssertEqual(afterExclamation?.correctedWord, "Let")

        let afterQuestion = evaluator.evaluate(characters: Array("Ready? yes "), bundleID: "com.apple.Notes")
        XCTAssertEqual(afterQuestion?.originalWord, "yes")
        XCTAssertEqual(afterQuestion?.correctedWord, "Yes")
    }

    func testSentenceStartCapitalizesAfterLineBreak() {
        let rules = AutoCorrectionRuleSet(
            fixDoubleInitialCapitals: false,
            capitalizeSentenceStarts: true,
            excludedBundleIDs: []
        )
        let evaluator = AutoCorrectionEvaluator(rules: rules)

        let afterNewline = evaluator.evaluate(characters: Array("First line\nsecond "), bundleID: "com.apple.Notes")
        XCTAssertEqual(afterNewline?.rule, .sentenceStartCapitalization)
        XCTAssertEqual(afterNewline?.originalWord, "second")
        XCTAssertEqual(afterNewline?.correctedWord, "Second")
    }

    func testSentenceStartSkipsAbbreviationsURLsAndFileExtensions() {
        let rules = AutoCorrectionRuleSet(
            fixDoubleInitialCapitals: false,
            capitalizeSentenceStarts: true,
            excludedBundleIDs: []
        )
        let evaluator = AutoCorrectionEvaluator(rules: rules)

        // Common abbreviations
        XCTAssertNil(evaluator.evaluate(characters: Array("Use e.g. this "), bundleID: "com.apple.Notes"))
        XCTAssertNil(evaluator.evaluate(characters: Array("That is i.e. fine "), bundleID: "com.apple.Notes"))
        XCTAssertNil(evaluator.evaluate(characters: Array("Ask Dr. smith "), bundleID: "com.apple.Notes"))
        XCTAssertNil(evaluator.evaluate(characters: Array("See Mr. jones "), bundleID: "com.apple.Notes"))
        XCTAssertNil(evaluator.evaluate(characters: Array("Read vs. that "), bundleID: "com.apple.Notes"))

        // URLs / domains / file extensions
        XCTAssertNil(evaluator.evaluate(characters: Array("Visit https://example.com "), bundleID: "com.apple.Notes"))
        XCTAssertNil(evaluator.evaluate(characters: Array("Open www.apple.com "), bundleID: "com.apple.Notes"))
        XCTAssertNil(evaluator.evaluate(characters: Array("Edit main.swift "), bundleID: "com.apple.Notes"))
        XCTAssertNil(evaluator.evaluate(characters: Array("See foo.bar "), bundleID: "com.apple.Notes"))

        // Already capitalized
        XCTAssertNil(evaluator.evaluate(characters: Array("Done. Next "), bundleID: "com.apple.Notes"))

        // Mid-sentence word
        XCTAssertNil(evaluator.evaluate(characters: Array("Hello world "), bundleID: "com.apple.Notes"))
    }

    // MARK: - App Exclusions

    func testDefaultExclusionsSkipTerminalsAndIDEs() {
        let rules = AutoCorrectionRuleSet(
            fixDoubleInitialCapitals: true,
            capitalizeSentenceStarts: true,
            excludedBundleIDs: AutoCorrectionRuleSet.defaultExcludedBundleIDs
        )
        let evaluator = AutoCorrectionEvaluator(rules: rules)

        XCTAssertNil(evaluator.evaluate(characters: Array("THis "), bundleID: "com.apple.Terminal"))
        XCTAssertNil(evaluator.evaluate(characters: Array("THis "), bundleID: "com.googlecode.iterm2"))
        XCTAssertNil(evaluator.evaluate(characters: Array("THis "), bundleID: "com.apple.dt.Xcode"))
        XCTAssertNil(evaluator.evaluate(characters: Array("THis "), bundleID: "com.microsoft.VSCode"))
        XCTAssertNil(evaluator.evaluate(characters: Array("THis "), bundleID: "com.jetbrains.intellij"))
        XCTAssertNil(evaluator.evaluate(characters: Array("THis "), bundleID: "com.mitchellh.ghostty"))
        XCTAssertNil(evaluator.evaluate(characters: Array("THis "), bundleID: "com.apple.Notes", isTerminal: true))

        // Prose app is allowed
        XCTAssertNotNil(evaluator.evaluate(characters: Array("THis "), bundleID: "com.apple.Notes"))
    }

    func testCustomExcludedBundleIDCaseInsensitive() {
        let rules = AutoCorrectionRuleSet(
            fixDoubleInitialCapitals: true,
            capitalizeSentenceStarts: true,
            excludedBundleIDs: ["com.example.CustomApp"]
        )
        let evaluator = AutoCorrectionEvaluator(rules: rules)
        XCTAssertNil(evaluator.evaluate(characters: Array("THis "), bundleID: "COM.EXAMPLE.CUSTOMAPP"))
    }

    // MARK: - SnippetMatch, ErasePlan & Undo Compatibility

    func testAutoCorrectionMatchProducesUndoEligibleSnippetMatchAndErasePlan() {
        let rules = AutoCorrectionRuleSet(
            fixDoubleInitialCapitals: true,
            capitalizeSentenceStarts: false,
            excludedBundleIDs: []
        )
        let evaluator = AutoCorrectionEvaluator(rules: rules)
        guard let match = evaluator.evaluate(characters: Array("THis "), bundleID: "com.apple.Notes") else {
            XCTFail("Expected auto-correction match")
            return
        }

        let snippetMatch = match.makeSnippetMatch()
        XCTAssertEqual(snippetMatch.snippet.triggerKeyword, "THis")
        XCTAssertEqual(snippetMatch.snippet.replacementText, "This")
        XCTAssertEqual(snippetMatch.snippet.delimiterModeOverride, .keepDelimiter)
        XCTAssertEqual(snippetMatch.terminator, " ")

        let erasePlan = ErasePlan(text: match.originalWord, caseInsensitive: false)
        XCTAssertEqual(erasePlan.utf16Count, 4)
        XCTAssertEqual(erasePlan.backspaceCount, 4)
        XCTAssertTrue(
            ExpansionUndoPolicy.undoPointAllowed(
                trailingKeys: [],
                cursorOffset: nil,
                totalUTF16: (match.correctedWord + match.terminator).utf16.count
            )
        )
    }

    // MARK: - Preferences Persistence

    func testAutoCorrectionPreferencesDefaultsAndRoundTrip() throws {
        let suiteName = "AutoCorrectionPreferencesTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        XCTAssertFalse(AutoCorrectionPreferences.isFixDoubleInitialCapitalsEnabled(defaults: defaults))
        XCTAssertFalse(AutoCorrectionPreferences.isCapitalizeSentenceStartsEnabled(defaults: defaults))
        XCTAssertEqual(
            AutoCorrectionPreferences.excludedBundleIDs(defaults: defaults),
            AutoCorrectionRuleSet.defaultExcludedBundleIDs
        )

        AutoCorrectionPreferences.setFixDoubleInitialCapitalsEnabled(true, defaults: defaults)
        AutoCorrectionPreferences.setCapitalizeSentenceStartsEnabled(true, defaults: defaults)
        AutoCorrectionPreferences.addExcludedBundleID("com.example.Writer", defaults: defaults)

        let ruleSet = AutoCorrectionPreferences.currentRuleSet(defaults: defaults)
        XCTAssertTrue(ruleSet.fixDoubleInitialCapitals)
        XCTAssertTrue(ruleSet.capitalizeSentenceStarts)
        XCTAssertTrue(ruleSet.isExcluded(bundleID: "com.example.writer"))

        AutoCorrectionPreferences.removeExcludedBundleID("com.example.Writer", defaults: defaults)
        XCTAssertFalse(
            AutoCorrectionPreferences.currentRuleSet(defaults: defaults)
                .isExcluded(bundleID: "com.example.writer")
        )

        AutoCorrectionPreferences.resetExcludedBundleIDsToDefault(defaults: defaults)
        XCTAssertEqual(
            AutoCorrectionPreferences.excludedBundleIDs(defaults: defaults),
            AutoCorrectionRuleSet.defaultExcludedBundleIDs
        )
    }

    // MARK: - Snapshot Immutability

    func testSnippetMatchSnapshotCarriesImmutableAutoCorrectionEvaluator() {
        let rules = AutoCorrectionRuleSet(
            fixDoubleInitialCapitals: true,
            capitalizeSentenceStarts: true,
            excludedBundleIDs: []
        )
        let snapshot = SnippetMatchSnapshot(
            snippets: [],
            autoCorrectionRules: rules
        )
        XCTAssertEqual(snapshot.autoCorrectionEvaluator.rules, rules)
        XCTAssertEqual(
            snapshot.autoCorrectionEvaluator.evaluate(
                characters: Array("THis "),
                bundleID: "com.apple.Notes"
            )?.correctedWord,
            "This"
        )
    }
}
