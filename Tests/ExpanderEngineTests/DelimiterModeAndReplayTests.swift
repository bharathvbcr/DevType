import Foundation
import XCTest
@testable import ExpanderEngine

final class DelimiterModeAndReplayTests: XCTestCase {

    // MARK: - Defaults & Codable migration

    func testDefaultDelimiterModeByTriggerShape() {
        XCTAssertEqual(ExpansionDelimiterMode.defaultFor(trigger: "brb"), .keepDelimiter)
        XCTAssertEqual(ExpansionDelimiterMode.defaultFor(trigger: "omw"), .keepDelimiter)
        XCTAssertEqual(ExpansionDelimiterMode.defaultFor(trigger: ""), .keepDelimiter)
        XCTAssertEqual(ExpansionDelimiterMode.defaultFor(trigger: ";sig"), .immediate)
        XCTAssertEqual(ExpansionDelimiterMode.defaultFor(trigger: ":eml"), .immediate)
        XCTAssertEqual(ExpansionDelimiterMode.defaultFor(trigger: "`slm"), .immediate)
    }

    func testNewSnippetInitializerDefaultsToKeepDelimiterForBareWordAndImmediateForPunctuation() {
        let bare = SnippetModel(title: "BRB", triggerKeyword: "brb", replacementText: "be right back")
        XCTAssertEqual(bare.delimiterMode, .keepDelimiter)
        XCTAssertTrue(bare.requireWordBoundary)

        let punct = SnippetModel(title: "Sig", triggerKeyword: ";sig", replacementText: "Best,")
        XCTAssertEqual(punct.delimiterMode, .immediate)
        XCTAssertFalse(punct.requireWordBoundary)
    }

    func testLegacyJSONMigrationPreservesExistingBehavior() throws {
        let decoder = JSONDecoder()

        let legacyBareTrue = """
        {
          "title": "BRB",
          "triggerKeyword": "brb",
          "replacementText": "be right back",
          "requireWordBoundary": true
        }
        """.data(using: .utf8)!
        let decodedBare = try decoder.decode(SnippetModel.self, from: legacyBareTrue)
        XCTAssertEqual(decodedBare.delimiterMode, .abandonDelimiter)
        XCTAssertTrue(decodedBare.requireWordBoundary)

        let legacyPunctTrue = """
        {
          "title": "Sig",
          "triggerKeyword": ";sig",
          "replacementText": "Best,",
          "requireWordBoundary": true
        }
        """.data(using: .utf8)!
        let decodedPunct = try decoder.decode(SnippetModel.self, from: legacyPunctTrue)
        XCTAssertEqual(decodedPunct.delimiterMode, .immediate)
        XCTAssertFalse(decodedPunct.requireWordBoundary)

        let legacyBareFalse = """
        {
          "title": "Instant",
          "triggerKeyword": "brb",
          "replacementText": "be right back",
          "requireWordBoundary": false
        }
        """.data(using: .utf8)!
        let decodedInstant = try decoder.decode(SnippetModel.self, from: legacyBareFalse)
        XCTAssertEqual(decodedInstant.delimiterMode, .immediate)
        XCTAssertFalse(decodedInstant.requireWordBoundary)
    }

    func testModernJSONEncodesBothDelimiterModeAndRequireWordBoundary() throws {
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        for mode in ExpansionDelimiterMode.allCases {
            let original = SnippetModel(
                title: "Test",
                triggerKeyword: ";sig",
                replacementText: "Best,",
                delimiterMode: mode
            )
            let data = try encoder.encode(original)
            let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
            XCTAssertEqual(json["delimiterMode"] as? String, mode.rawValue)
            XCTAssertEqual(json["requireWordBoundary"] as? Bool, mode.requiresDelimiter)

            let roundTripped = try decoder.decode(SnippetModel.self, from: data)
            XCTAssertEqual(roundTripped.delimiterMode, mode)
            XCTAssertEqual(roundTripped.requireWordBoundary, mode.requiresDelimiter)
        }
    }

    // MARK: - AbbreviationMatcher

    func testPunctuationStartedTriggerObeysKeepAndAbandonDelimiterModes() {
        for mode in [ExpansionDelimiterMode.keepDelimiter, .abandonDelimiter] {
            let snippet = SnippetModel(
                title: "Sig",
                triggerKeyword: ";sig",
                replacementText: "Best regards",
                delimiterMode: mode
            )
            let matcher = AbbreviationMatcher(snippets: [snippet])

            XCTAssertNil(
                matcher.match(characters: Array(";sig")),
                "Punctuation-started trigger in \(mode) must wait for a delimiter."
            )

            let spaceMatch = matcher.match(characters: Array(";sig "))
            XCTAssertEqual(spaceMatch?.snippet.id, snippet.id)
            XCTAssertEqual(spaceMatch?.terminator, " ")

            let returnMatch = matcher.match(characters: Array(";sig\r"))
            XCTAssertEqual(returnMatch?.snippet.id, snippet.id)
            XCTAssertEqual(returnMatch?.terminator, "\r")

            let afterWordMatch = matcher.match(characters: Array("hello;sig "))
            XCTAssertEqual(afterWordMatch?.snippet.id, snippet.id)
            XCTAssertEqual(afterWordMatch?.terminator, " ")
        }
    }

    func testPunctuationStartedTriggerInImmediateModeStillFiresImmediately() {
        let snippet = SnippetModel(
            title: "Sig",
            triggerKeyword: ";sig",
            replacementText: "Best regards",
            delimiterMode: .immediate
        )
        let matcher = AbbreviationMatcher(snippets: [snippet])
        let match = matcher.match(characters: Array(";sig"))
        XCTAssertEqual(match?.snippet.id, snippet.id)
        XCTAssertEqual(match?.terminator, "")
    }

    func testBareWordKeepDelimiterWaitsForTerminatorAndReturnsIt() {
        let snippet = SnippetModel(
            title: "BRB",
            triggerKeyword: "brb",
            replacementText: "be right back",
            delimiterMode: .keepDelimiter
        )
        let matcher = AbbreviationMatcher(snippets: [snippet])

        XCTAssertNil(matcher.match(characters: Array("brb")))
        XCTAssertNil(matcher.match(characters: Array("xbrb ")))

        let matched = matcher.match(characters: Array("brb "))
        XCTAssertEqual(matched?.snippet.id, snippet.id)
        XCTAssertEqual(matched?.terminator, " ")
    }

    // MARK: - Prefix Shadow & TriggerPrefixIndex

    func testPunctuationStartedDelimiterTriggerDoesNotPrefixShadowLongerTrigger() {
        let shortKeep = SnippetModel(
            title: "Short",
            triggerKeyword: ";a",
            replacementText: "alpha",
            delimiterMode: .keepDelimiter
        )
        let shortAbandon = SnippetModel(
            title: "Short",
            triggerKeyword: ";b",
            replacementText: "beta",
            delimiterMode: .abandonDelimiter
        )
        let longerA = SnippetModel(
            title: "Long A",
            triggerKeyword: ";ab",
            replacementText: "alpha beta",
            delimiterMode: .immediate
        )
        let longerB = SnippetModel(
            title: "Long B",
            triggerKeyword: ";bc",
            replacementText: "beta gamma",
            delimiterMode: .immediate
        )

        let conflicts = SnippetStore.triggerConflicts(
            in: [SnippetGroup(name: "G", snippets: [shortKeep, longerA, shortAbandon, longerB])]
        ).filter { $0.kind == .prefixShadow }
        XCTAssertTrue(conflicts.isEmpty)

        let index = TriggerPrefixIndex(snippets: [shortKeep, longerA, shortAbandon, longerB])
        XCTAssertFalse(index.isAmbiguous(trigger: ";a", caseSensitive: false))
        XCTAssertFalse(index.isAmbiguous(trigger: ";b", caseSensitive: false))
        XCTAssertFalse(index.hasAnyAmbiguity)

        let immediateShort = SnippetModel(
            title: "Immediate Short",
            triggerKeyword: ";a",
            replacementText: "alpha",
            delimiterMode: .immediate
        )
        let immediateIndex = TriggerPrefixIndex(snippets: [immediateShort, longerA])
        XCTAssertTrue(immediateIndex.isAmbiguous(trigger: ";a", caseSensitive: false))
        XCTAssertTrue(immediateIndex.hasAnyAmbiguity)
    }

    // MARK: - DelimiterReplayPlan

    func testDelimiterReplayPlanAppendsPrintableDelimiterWithoutCursorOrTrailingKeys() {
        let swallowedSpace = SwallowedKey.swallowed(unicode: " ", keyCode: 49, flags: [])
        let plan = DelimiterReplayPlan.plan(
            delimiterMode: .keepDelimiter,
            terminator: " ",
            swallowed: swallowedSpace,
            textUTF16Length: 13,
            cursorOffset: nil,
            trailingKeys: []
        )
        XCTAssertEqual(plan, .appendToText(" "))

        let swallowedComma = SwallowedKey.swallowed(unicode: ",", keyCode: 43, flags: [])
        let commaPlan = DelimiterReplayPlan.plan(
            delimiterMode: .keepDelimiter,
            terminator: ",",
            swallowed: swallowedComma,
            textUTF16Length: 13,
            cursorOffset: 13,
            trailingKeys: []
        )
        XCTAssertEqual(commaPlan, .appendToText(","))
    }

    func testDelimiterReplayPlanReplaysControlKeysAndCursorOrTrailingKeySnippetsViaHID() {
        let swallowedReturn = SwallowedKey.swallowed(unicode: "\r", keyCode: 36, flags: [])
        XCTAssertEqual(
            DelimiterReplayPlan.plan(
                delimiterMode: .keepDelimiter,
                terminator: "\r",
                swallowed: swallowedReturn,
                textUTF16Length: 10,
                cursorOffset: nil,
                trailingKeys: []
            ),
            .replaySwallowedKey
        )

        let swallowedTab = SwallowedKey.swallowed(unicode: "\t", keyCode: 48, flags: [])
        XCTAssertEqual(
            DelimiterReplayPlan.plan(
                delimiterMode: .keepDelimiter,
                terminator: "\t",
                swallowed: swallowedTab,
                textUTF16Length: 10,
                cursorOffset: nil,
                trailingKeys: []
            ),
            .replaySwallowedKey
        )

        let swallowedSpace = SwallowedKey.swallowed(unicode: " ", keyCode: 49, flags: [])
        XCTAssertEqual(
            DelimiterReplayPlan.plan(
                delimiterMode: .keepDelimiter,
                terminator: " ",
                swallowed: swallowedSpace,
                textUTF16Length: 10,
                cursorOffset: 4,
                trailingKeys: []
            ),
            .replaySwallowedKey
        )

        XCTAssertEqual(
            DelimiterReplayPlan.plan(
                delimiterMode: .keepDelimiter,
                terminator: " ",
                swallowed: swallowedSpace,
                textUTF16Length: 10,
                cursorOffset: nil,
                trailingKeys: ["return"]
            ),
            .replaySwallowedKey
        )

        XCTAssertEqual(
            DelimiterReplayPlan.plan(
                delimiterMode: .keepDelimiter,
                terminator: " ",
                swallowed: swallowedSpace,
                textUTF16Length: 0,
                cursorOffset: nil,
                trailingKeys: [],
                isImageSnippet: true
            ),
            .replaySwallowedKey
        )
    }

    func testDelimiterReplayPlanReturnsNoneForImmediateAbandonOrMissingTerminator() {
        let swallowedSpace = SwallowedKey.swallowed(unicode: " ", keyCode: 49, flags: [])
        XCTAssertEqual(
            DelimiterReplayPlan.plan(
                delimiterMode: .immediate,
                terminator: " ",
                swallowed: swallowedSpace,
                textUTF16Length: 5,
                cursorOffset: nil,
                trailingKeys: []
            ),
            .none
        )
        XCTAssertEqual(
            DelimiterReplayPlan.plan(
                delimiterMode: .abandonDelimiter,
                terminator: " ",
                swallowed: swallowedSpace,
                textUTF16Length: 5,
                cursorOffset: nil,
                trailingKeys: []
            ),
            .none
        )
        XCTAssertEqual(
            DelimiterReplayPlan.plan(
                delimiterMode: .keepDelimiter,
                terminator: "",
                swallowed: .notSwallowed,
                textUTF16Length: 5,
                cursorOffset: nil,
                trailingKeys: []
            ),
            .none
        )
    }

    // MARK: - Importers & Exporter

    func testTEExpandAfterModeMapsAllThreeModes() {
        XCTAssertEqual(TEImporter.TEExpandAfterMode(rawPlistValue: 0), .anyCharacter)
        XCTAssertEqual(TEImporter.TEExpandAfterMode(rawPlistValue: 0).delimiterMode, .immediate)
        XCTAssertFalse(TEImporter.TEExpandAfterMode(rawPlistValue: 0).requiresWordBoundary)

        XCTAssertEqual(TEImporter.TEExpandAfterMode(rawPlistValue: 1), .delimiter)
        XCTAssertEqual(TEImporter.TEExpandAfterMode(rawPlistValue: 1).delimiterMode, .keepDelimiter)
        XCTAssertTrue(TEImporter.TEExpandAfterMode(rawPlistValue: 1).requiresWordBoundary)

        XCTAssertEqual(TEImporter.TEExpandAfterMode(rawPlistValue: 2), .abandonDelimiter)
        XCTAssertEqual(TEImporter.TEExpandAfterMode(rawPlistValue: 2).delimiterMode, .abandonDelimiter)
        XCTAssertTrue(TEImporter.TEExpandAfterMode(rawPlistValue: 2).requiresWordBoundary)
    }

    func testEspansoImporterMapsWordToKeepDelimiterAndExporterPreservesWordFlag() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-delimiter-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let yamlURL = tmpDir.appendingPathComponent("base.yml")
        let yaml = """
        matches:
          - trigger: "brb"
            replace: "be right back"
            word: true
          - trigger: ";sig"
            replace: "Best regards"
        """
        try yaml.write(to: yamlURL, atomically: true, encoding: .utf8)

        let imported = try EspansoImporter.importFrom(yamlURL)
        let snippets = imported.groups.flatMap(\.snippets)
        let brb = try XCTUnwrap(snippets.first { $0.triggerKeyword == "brb" })
        let sig = try XCTUnwrap(snippets.first { $0.triggerKeyword == ";sig" })

        XCTAssertEqual(brb.delimiterMode, .keepDelimiter)
        XCTAssertEqual(sig.delimiterMode, .immediate)

        let exported = try SnippetExporter.espansoYAML(from: imported.groups)
        XCTAssertTrue(exported.contains("word: true"))
    }
}
