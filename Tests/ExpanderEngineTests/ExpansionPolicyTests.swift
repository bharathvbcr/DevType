import XCTest
@testable import ExpanderEngine

/// Group-inherited expansion policies, custom delimiter sets, kept-delimiter planning,
/// importer mapping, and backward-compatible JSON persistence.
final class ExpansionPolicyTests: XCTestCase {

    // MARK: - Policy folding & inheritance

    func testGroupPolicyFoldsIntoInheritingSnippetsAndPropagatesOnGroupEdit() {
        let inheriting = SnippetModel(
            title: "API",
            triggerKeyword: ":api",
            replacementText: "https://api.example.com/v1"
        )
        let overridden = SnippetModel(
            title: "Instant",
            triggerKeyword: ":now",
            replacementText: "NOW",
            delimiterModeOverride: .immediate
        )
        var group = SnippetGroup(
            name: "Code Snippets",
            expansionPolicy: ExpansionPolicy(delimiterMode: .keepDelimiter, delimiterSet: .whitespaceOnly),
            snippets: [inheriting, overridden]
        )

        let first = SnippetStore.expandableSnippets(in: [group])
        XCTAssertEqual(first.count, 2)
        XCTAssertEqual(first[0].resolvedDelimiterMode, .keepDelimiter)
        XCTAssertEqual(first[0].resolvedDelimiterSet, .whitespaceOnly)
        XCTAssertEqual(first[1].resolvedDelimiterMode, .immediate)
        XCTAssertEqual(first[1].resolvedDelimiterSet, .whitespaceOnly)

        // Changing the group policy propagates to inheriting snippets without altering overrides.
        group.expansionPolicy = ExpansionPolicy(delimiterMode: .abandonDelimiter, delimiterSet: .custom(",;"))
        let updated = SnippetStore.expandableSnippets(in: [group])
        XCTAssertEqual(updated[0].resolvedDelimiterMode, .abandonDelimiter)
        XCTAssertEqual(updated[0].resolvedDelimiterSet, .custom(",;"))
        XCTAssertEqual(updated[1].resolvedDelimiterMode, .immediate)
        XCTAssertEqual(updated[1].resolvedDelimiterSet, .custom(",;"))
    }

    func testUnconfiguredGroupPreservesLegacyPunctuationAndWordDefaults() {
        let punct = SnippetModel(title: "Sig", triggerKeyword: ":sig", replacementText: "Best,", requireWordBoundary: true)
        let bare = SnippetModel(title: "Word", triggerKeyword: "brb", replacementText: "be right back", requireWordBoundary: true)
        let bareInstant = SnippetModel(title: "Instant", triggerKeyword: "omg", replacementText: "oh my", requireWordBoundary: false)
        let group = SnippetGroup(name: "Legacy", snippets: [punct, bare, bareInstant])

        let folded = SnippetStore.expandableSnippets(in: [group])
        XCTAssertEqual(folded[0].resolvedDelimiterMode, .immediate)
        // Before group policies, a word-boundary match swallowed its terminator (the matcher's
        // erase covers it and nothing re-inserts it), which is `.abandonDelimiter`.
        XCTAssertEqual(folded[1].resolvedDelimiterMode, .abandonDelimiter)
        XCTAssertEqual(folded[2].resolvedDelimiterMode, .immediate)
        XCTAssertEqual(folded[0].resolvedDelimiterSet, .allNonWord)
    }

    // MARK: - Matcher & custom delimiter sets

    func testWhitespaceOnlyDelimiterSetIgnoresDotsAndSlashesForPunctuationTriggers() {
        let snippet = SnippetModel(
            title: "API",
            triggerKeyword: ":api",
            replacementText: "https://api.example.com/v1"
        )
        let group = SnippetGroup(
            name: "Code",
            expansionPolicy: ExpansionPolicy(delimiterMode: .keepDelimiter, delimiterSet: .whitespaceOnly),
            snippets: [snippet]
        )
        let matcher = AbbreviationMatcher(snippets: SnippetStore.expandableSnippets(in: [group]))

        // Punctuation trigger must wait for a delimiter under group policy (not fire immediately).
        XCTAssertNil(matcher.match(characters: Array(":api")))
        // Dot and slash are not whitespace, so method chains / paths do not trigger expansion.
        XCTAssertNil(matcher.match(characters: Array(":api.")))
        XCTAssertNil(matcher.match(characters: Array(":api/")))

        // Space, tab, and newline are whitespace delimiters.
        let spaceMatch = matcher.match(characters: Array(":api "))
        XCTAssertEqual(spaceMatch?.snippet.triggerKeyword, ":api")
        XCTAssertEqual(spaceMatch?.terminator, " ")

        let tabMatch = matcher.match(characters: Array(":api\t"))
        XCTAssertEqual(tabMatch?.terminator, "\t")

        let newlineMatch = matcher.match(characters: Array(":api\n"))
        XCTAssertEqual(newlineMatch?.terminator, "\n")
    }

    func testCustomDelimiterSetMatchesOnlySpecifiedCharactersIncludingNonASCII() {
        let snippet = SnippetModel(
            title: "Addr",
            triggerKeyword: "addr",
            replacementText: "123 Main St"
        )
        let group = SnippetGroup(
            name: "Custom",
            expansionPolicy: ExpansionPolicy(delimiterMode: .abandonDelimiter, delimiterSet: .custom(",;「")),
            snippets: [snippet]
        )
        let matcher = AbbreviationMatcher(snippets: SnippetStore.expandableSnippets(in: [group]))

        XCTAssertNil(matcher.match(characters: Array("addr")))
        XCTAssertNil(matcher.match(characters: Array("addr ")))
        XCTAssertNil(matcher.match(characters: Array("addr.")))

        XCTAssertEqual(matcher.match(characters: Array("addr,"))?.terminator, ",")
        XCTAssertEqual(matcher.match(characters: Array("addr;"))?.terminator, ";")
        XCTAssertEqual(matcher.match(characters: Array("addr「"))?.terminator, "「")
    }

    func testCompiledDelimiterSetClassifiesASCIIAndNonASCIICharacters() {
        let allNonWord = CompiledDelimiterSet(.allNonWord)
        XCTAssertTrue(allNonWord.contains(" "))
        XCTAssertTrue(allNonWord.contains("."))
        XCTAssertFalse(allNonWord.contains("a"))
        XCTAssertFalse(allNonWord.contains("9"))

        let whitespaceOnly = CompiledDelimiterSet(.whitespaceOnly)
        XCTAssertTrue(whitespaceOnly.contains(" "))
        XCTAssertTrue(whitespaceOnly.contains("\t"))
        XCTAssertTrue(whitespaceOnly.contains("\n"))
        XCTAssertFalse(whitespaceOnly.contains("."))
        XCTAssertFalse(whitespaceOnly.contains("/"))

        let custom = CompiledDelimiterSet(.custom(".;"))
        XCTAssertTrue(custom.contains("."))
        XCTAssertTrue(custom.contains(";"))
        XCTAssertFalse(custom.contains(" "))
    }

    // MARK: - TriggerPrefixIndex & TriggerConflicts

    func testDelimiterWaitingPunctuationTriggerDoesNotShadowLongerPrefix() {
        let short = SnippetModel(title: "API", triggerKeyword: ":api", replacementText: "https://api.example.com")
        let long = SnippetModel(title: "API v2", triggerKeyword: ":apiv2", replacementText: "https://api.example.com/v2")
        let group = SnippetGroup(
            name: "Code",
            expansionPolicy: ExpansionPolicy(delimiterMode: .keepDelimiter, delimiterSet: .whitespaceOnly),
            snippets: [short, long]
        )

        let conflicts = SnippetStore.triggerConflicts(in: [group]).filter { $0.kind == .prefixShadow }
        XCTAssertTrue(conflicts.isEmpty, "A trigger waiting on a delimiter cannot shadow a longer prefix.")

        let folded = SnippetStore.expandableSnippets(in: [group])
        let index = TriggerPrefixIndex(snippets: folded)
        XCTAssertFalse(index.isAmbiguous(trigger: ":api", caseSensitive: false))
    }

    func testEditorConflictCheckInheritsTheTargetGroupsPolicy() {
        let long = SnippetModel(title: "API v2", triggerKeyword: ":apiv2", replacementText: "https://api.example.com/v2")
        let waiting = SnippetGroup(
            name: "Code",
            expansionPolicy: ExpansionPolicy(delimiterMode: .keepDelimiter, delimiterSet: .whitespaceOnly),
            snippets: [long]
        )
        let legacy = SnippetGroup(name: "General", snippets: [])
        let groups = [legacy, waiting]
        let candidate = SnippetModel(title: "API", triggerKeyword: ":api", replacementText: "https://api.example.com")

        // Saved into the waiting group, ":api" waits for a delimiter and cannot shadow ":apiv2".
        XCTAssertNil(SnippetStore.triggerConflict(for: candidate, in: groups, groupID: waiting.id))
        // Saved into a group without a policy, the punctuation-started trigger fires immediately.
        XCTAssertEqual(
            SnippetStore.triggerConflict(for: candidate, in: groups, groupID: legacy.id)?.kind,
            .prefixShadow
        )

        // The single-candidate check agrees with the whole-library scan in both placements.
        for target in [legacy.id, waiting.id] {
            var library = groups
            let index = library.firstIndex { $0.id == target }!
            library[index].snippets.append(candidate)
            let scanned = SnippetStore.triggerConflicts(in: library)
                .first { $0.snippetIDs.contains(candidate.id) }
            XCTAssertEqual(
                SnippetStore.triggerConflict(for: candidate, in: groups, groupID: target)?.kind,
                scanned?.kind
            )
        }

        // A disabled target group keeps the candidate out of the matcher altogether.
        var disabled = legacy
        disabled.enabled = false
        XCTAssertNil(SnippetStore.triggerConflict(for: candidate, in: [disabled, waiting], groupID: disabled.id))
    }

    // MARK: - Kept-delimiter re-insertion & undo policy

    func testKeptDelimiterActionPlansAtomicAppendOrSwallowedReplay() {
        let spaceKey = SwallowedKey(didSwallow: true, unicode: " ", keyCode: 49, flags: [])
        let returnKey = SwallowedKey(didSwallow: true, unicode: "\r", keyCode: 36, flags: [])
        let tabKey = SwallowedKey(didSwallow: true, unicode: "\t", keyCode: 48, flags: [])

        // Immediate and abandon modes never re-insert.
        XCTAssertEqual(
            TextInjectionPipeline.KeptDelimiterAction.plan(
                mode: .immediate, terminator: " ", swallowed: spaceKey, cursorOffset: nil, totalUTF16Length: 10
            ),
            .none
        )
        XCTAssertEqual(
            TextInjectionPipeline.KeptDelimiterAction.plan(
                mode: .abandonDelimiter, terminator: " ", swallowed: spaceKey, cursorOffset: nil, totalUTF16Length: 10
            ),
            .none
        )

        // Printable delimiter without mid-text cursor appends atomically (single-step undo preserved).
        XCTAssertEqual(
            TextInjectionPipeline.KeptDelimiterAction.plan(
                mode: .keepDelimiter, terminator: " ", swallowed: spaceKey, cursorOffset: nil, totalUTF16Length: 10
            ),
            .appendText(" ")
        )
        XCTAssertTrue(ExpansionUndoPolicy.undoPointAllowed(trailingKeys: [], cursorOffset: nil, totalUTF16: 11))

        // Return, Tab, and mid-text cursor offset replay the swallowed key after delivery.
        XCTAssertEqual(
            TextInjectionPipeline.KeptDelimiterAction.plan(
                mode: .keepDelimiter, terminator: "\r", swallowed: returnKey, cursorOffset: nil, totalUTF16Length: 10
            ),
            .replaySwallowedKey
        )
        XCTAssertEqual(
            TextInjectionPipeline.KeptDelimiterAction.plan(
                mode: .keepDelimiter, terminator: "\t", swallowed: tabKey, cursorOffset: nil, totalUTF16Length: 10
            ),
            .replaySwallowedKey
        )
        XCTAssertEqual(
            TextInjectionPipeline.KeptDelimiterAction.plan(
                mode: .keepDelimiter, terminator: " ", swallowed: spaceKey, cursorOffset: 4, totalUTF16Length: 10
            ),
            .replaySwallowedKey
        )
    }

    // MARK: - Importers

    func testTEImporterPopulatesGroupExpansionPolicyAndPerSnippetOverrides() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let groupPlist: [String: Any] = [
            "uuidString": UUID().uuidString,
            "name": "TE Delimited",
            "expandAfterMode": 2,
            "snippetPlists": [
                [
                    "uuidString": UUID().uuidString,
                    "abbreviation": "inher",
                    "plainText": "Inherited Abandon",
                    "label": "Inherited",
                    "snippetType": 0,
                    "abbreviationMode": 0
                ],
                [
                    "uuidString": UUID().uuidString,
                    "abbreviation": "over",
                    "plainText": "Overridden Keep",
                    "label": "Overridden",
                    "snippetType": 0,
                    "abbreviationMode": 0,
                    "expandAfterMode": 1
                ]
            ]
        ]
        let plistData = try PropertyListSerialization.data(fromPropertyList: groupPlist, format: .xml, options: 0)
        try plistData.write(to: tempDir.appendingPathComponent("group_1.xml"))

        let result = try TEImporter.importFolder(tempDir)
        XCTAssertEqual(result.groups.count, 1)
        let importedGroup = try XCTUnwrap(result.groups.first)
        XCTAssertEqual(
            importedGroup.expansionPolicy,
            ExpansionPolicy(delimiterMode: .abandonDelimiter, delimiterSet: .allNonWord)
        )
        XCTAssertEqual(importedGroup.snippets.count, 2)
        XCTAssertNil(importedGroup.snippets[0].delimiterModeOverride)
        XCTAssertEqual(importedGroup.snippets[1].delimiterModeOverride, .keepDelimiter)
    }

    func testEspansoImporterMapsWordBoundaryFlagsToKeepDelimiterOverride() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let yaml = """
        matches:
          - trigger: "btw"
            replace: "by the way"
            word: true
          - trigger: ":sig"
            replace: "Regards"
        """
        let matchFile = tempDir.appendingPathComponent("base.yml")
        try yaml.write(to: matchFile, atomically: true, encoding: .utf8)

        let result = try EspansoImporter.importFrom(matchFile)
        let snippets = result.groups.flatMap(\.snippets)
        XCTAssertEqual(snippets.count, 2)
        XCTAssertEqual(snippets[0].delimiterModeOverride, .keepDelimiter)
        XCTAssertTrue(snippets[0].requireWordBoundary)
        XCTAssertNil(snippets[1].delimiterModeOverride)
        XCTAssertFalse(snippets[1].requireWordBoundary)
    }

    // MARK: - Backward-compatible JSON Codable

    func testLegacyJSONDecodesWithoutPolicyFieldsAndEncodesDowngradeRequireWordBoundary() throws {
        let legacyJSON = """
        {
          "id": "11111111-1111-1111-1111-111111111111",
          "name": "Legacy Group",
          "enabled": true,
          "snippets": [
            {
              "id": "22222222-2222-2222-2222-222222222222",
              "title": "Hello",
              "triggerKeyword": "hi",
              "replacementText": "Hello there",
              "isCaseSensitive": false,
              "requireWordBoundary": true,
              "isPlainText": true,
              "enabled": true
            }
          ]
        }
        """
        let decoded = try JSONDecoder().decode(SnippetGroup.self, from: Data(legacyJSON.utf8))
        XCTAssertNil(decoded.expansionPolicy)
        XCTAssertEqual(decoded.snippets.count, 1)
        XCTAssertNil(decoded.snippets[0].delimiterModeOverride)
        XCTAssertTrue(decoded.snippets[0].requireWordBoundary)

        // Round-trip a group with an explicit policy and snippet override.
        var modern = decoded
        modern.expansionPolicy = ExpansionPolicy(delimiterMode: .keepDelimiter, delimiterSet: .custom(".,"))
        modern.snippets[0].delimiterModeOverride = .abandonDelimiter
        modern.snippets[0].requireWordBoundary = true

        let encoded = try JSONEncoder().encode(modern)
        let roundTripped = try JSONDecoder().decode(SnippetGroup.self, from: encoded)
        XCTAssertEqual(roundTripped.expansionPolicy, modern.expansionPolicy)
        XCTAssertEqual(roundTripped.snippets[0].delimiterModeOverride, .abandonDelimiter)
        XCTAssertTrue(roundTripped.snippets[0].requireWordBoundary)

        // Ensure `requireWordBoundary` is still written to JSON for older DevType versions.
        let jsonString = try XCTUnwrap(String(data: encoded, encoding: .utf8))
        XCTAssertTrue(jsonString.contains("\"requireWordBoundary\""))
    }
}
