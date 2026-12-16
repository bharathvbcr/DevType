import Foundation
import XCTest
@testable import ExpanderEngine

final class TriggerAliasesTests: XCTestCase {

    // MARK: - Model & Codable Backward Compatibility

    func testSchemaVersionUnchangedAndLegacyJSONDecodesEmptyAliases() throws {
        XCTAssertEqual(SnippetDocument.currentSchemaVersion, 3)

        let legacyJSON = """
        {
          "id": "11111111-1111-1111-1111-111111111111",
          "title": "Legacy",
          "triggerKeyword": ":legacy",
          "replacementText": "Hello"
        }
        """
        let decoded = try JSONDecoder().decode(SnippetModel.self, from: Data(legacyJSON.utf8))
        XCTAssertEqual(decoded.triggerKeyword, ":legacy")
        XCTAssertTrue(decoded.triggerAliases.isEmpty)
        XCTAssertEqual(decoded.allTriggers, [":legacy"])
    }

    func testDecodeClampsAndNormalizesHandEditedAliases() throws {
        let many = (1...25).map { "\":a\($0)\"" }.joined(separator: ",")
        let json = """
        {
          "id": "22222222-2222-2222-2222-222222222222",
          "title": "Hand edited",
          "triggerKeyword": ":base",
          "triggerAliases": [" :base ", "", ":dup", ":dup", \(many)],
          "replacementText": "Hello"
        }
        """
        let decoded = try JSONDecoder().decode(SnippetModel.self, from: Data(json.utf8))
        XCTAssertEqual(decoded.triggerAliases.count, SnippetModel.maxTriggerAliases)
        XCTAssertEqual(decoded.triggerAliases.first, ":dup")
        XCTAssertFalse(decoded.triggerAliases.contains(":base"))
        XCTAssertEqual(Set(decoded.triggerAliases).count, decoded.triggerAliases.count)

        var assigned = SnippetModel(title: "Assigned", triggerKeyword: ":x", replacementText: "x")
        assigned.triggerAliases = (1...20).map { ":x\($0)" }
        XCTAssertEqual(assigned.triggerAliases.count, SnippetModel.maxTriggerAliases)
    }

    func testEncodeOmitsEmptyTriggerAliasesAndRoundTripsNonEmptyAliases() throws {
        let plain = SnippetModel(title: "Plain", triggerKeyword: ":plain", replacementText: "Hello")
        let plainData = try JSONEncoder().encode(plain)
        let plainDict = try XCTUnwrap(JSONSerialization.jsonObject(with: plainData) as? [String: Any])
        XCTAssertNil(plainDict["triggerAliases"])

        let aliased = SnippetModel(
            title: "Sig",
            triggerKeyword: ":sig",
            triggerAliases: [":signature", ":sign"],
            replacementText: "Best regards"
        )
        let aliasedData = try JSONEncoder().encode(aliased)
        let aliasedDict = try XCTUnwrap(JSONSerialization.jsonObject(with: aliasedData) as? [String: Any])
        XCTAssertEqual(aliasedDict["triggerAliases"] as? [String], [":signature", ":sign"])

        let roundTripped = try JSONDecoder().decode(SnippetModel.self, from: aliasedData)
        XCTAssertEqual(roundTripped.triggerAliases, [":signature", ":sign"])
        XCTAssertEqual(roundTripped.allTriggers, [":sig", ":signature", ":sign"])
    }

    func testAliasNormalizationDeduplicatesTrimsCapsAndClearsForDisallowedModes() {
        let normalized = SnippetModel(
            title: "Norm",
            triggerKeyword: ":sig",
            triggerAliases: ["  ", ":sig", " :signature ", ":signature", ":sign"],
            replacementText: "Hi"
        )
        XCTAssertEqual(normalized.triggerAliases, [":signature", ":sign"])

        let manyAliases = (1...25).map { ":a\($0)" }
        let capped = SnippetModel(
            title: "Cap",
            triggerKeyword: ":base",
            triggerAliases: manyAliases,
            replacementText: "Hi"
        )
        XCTAssertEqual(capped.triggerAliases.count, SnippetModel.maxTriggerAliases)

        let secret = SnippetModel(
            title: "Secret",
            triggerKeyword: ":sec",
            triggerAliases: [":secret"],
            replacementText: "",
            isSecret: true
        )
        XCTAssertTrue(secret.triggerAliases.isEmpty)

        let regex = SnippetModel(
            title: "Regex",
            triggerKeyword: ":id(\\d+)",
            triggerAliases: [":alt"],
            replacementText: "{{1}}",
            isRegexTrigger: true
        )
        XCTAssertTrue(regex.triggerAliases.isEmpty)

        let parameterized = SnippetModel(
            title: "Param",
            triggerKeyword: ":pr{num:digits}",
            triggerAliases: [":pull"],
            replacementText: "#{{num}}",
            isParameterizedTrigger: true
        )
        XCTAssertTrue(parameterized.triggerAliases.isEmpty)
    }

    // MARK: - Group Affix Folding & Unfolding

    func testExpandableSnippetsFoldsAndUnfoldsGroupAffixesAcrossPrimaryAndAliases() {
        let snippet = SnippetModel(
            title: "Signature",
            triggerKeyword: "sig",
            triggerAliases: ["signature", "sign"],
            replacementText: "Best regards"
        )
        let parent = SnippetGroup(name: "Work", triggerPrefix: ":w.")
        let child = SnippetGroup(
            name: "Email",
            snippets: [snippet],
            parentID: parent.id,
            triggerPrefix: "mail.",
            triggerSuffix: ";"
        )

        let expandable = SnippetStore.expandableSnippets(in: [parent, child])
        XCTAssertEqual(expandable.count, 1)
        XCTAssertEqual(expandable[0].triggerKeyword, ":w.mail.sig;")
        XCTAssertEqual(expandable[0].triggerAliases, [":w.mail.signature;", ":w.mail.sign;"])
        XCTAssertEqual(
            expandable[0].allTriggers,
            [":w.mail.sig;", ":w.mail.signature;", ":w.mail.sign;"]
        )

        let unfolded = expandable[0].unfoldingGroupAffixes
        XCTAssertEqual(unfolded.triggerKeyword, "sig")
        XCTAssertEqual(unfolded.triggerAliases, ["signature", "sign"])
        XCTAssertNil(unfolded.foldedGroupAffixes)
    }

    // MARK: - Espanso Import & Export Round-Trip

    func testEspansoTriggersBeyondTheAliasCapAreReportedNotSilentlyDropped() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-aliases-cap-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let triggers = (0...(SnippetModel.maxTriggerAliases + 2)).map { "\":t\($0)\"" }.joined(separator: ", ")
        let yaml = """
        matches:
          - triggers: [\(triggers)]
            replace: "Many"
        """
        let inputURL = tempDir.appendingPathComponent("many.yml")
        try Data(yaml.utf8).write(to: inputURL)

        let imported = try EspansoImporter.importFrom(inputURL)
        let snippet = try XCTUnwrap(imported.groups.first?.snippets.first)
        XCTAssertEqual(snippet.triggerAliases.count, SnippetModel.maxTriggerAliases)
        XCTAssertTrue(imported.diagnostics.contains { $0.reason == .triggerAliasesDropped && $0.severity == .downgraded })
    }

    func testEspansoMultiTriggerImportSingleModelAndBudgetAndExportRoundTrip() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-aliases-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let yaml = """
        matches:
          - triggers: [":sig", ":signature", ":sign"]
            replace: "Best regards"
            label: "Email Signature"
          - trigger: ":single"
            replace: "Only one"
        """
        let inputURL = tempDir.appendingPathComponent("aliases.yml")
        try Data(yaml.utf8).write(to: inputURL)

        let imported = try EspansoImporter.importFrom(inputURL)
        XCTAssertEqual(imported.groups.count, 1)
        XCTAssertEqual(imported.groups[0].snippets.count, 2)
        XCTAssertEqual(imported.snippetCount, 2)

        let sig = try XCTUnwrap(imported.groups[0].snippets.first { $0.triggerKeyword == ":sig" })
        XCTAssertEqual(sig.triggerAliases, [":signature", ":sign"])
        XCTAssertEqual(sig.replacementText, "Best regards")

        let exportedYAML = try SnippetExporter.espansoYAML(from: imported.groups)
        XCTAssertTrue(exportedYAML.contains("triggers:"))
        XCTAssertTrue(exportedYAML.contains(":sig"))
        XCTAssertTrue(exportedYAML.contains(":signature"))
        XCTAssertTrue(exportedYAML.contains(":sign"))
        // Single-trigger matches keep the scalar `trigger:` key (quoting is the YAML emitter's choice).
        XCTAssertTrue(exportedYAML.contains("trigger: "))

        let exportedURL = tempDir.appendingPathComponent("roundtrip.yml")
        try Data(exportedYAML.utf8).write(to: exportedURL)
        let reimported = try EspansoImporter.importFrom(exportedURL)
        let roundTrippedSig = try XCTUnwrap(
            reimported.groups.flatMap(\.snippets).first { $0.triggerKeyword == ":sig" }
        )
        XCTAssertEqual(roundTrippedSig.triggerAliases, [":signature", ":sign"])
        XCTAssertEqual(roundTrippedSig.replacementText, "Best regards")
        let single = try XCTUnwrap(reimported.groups.flatMap(\.snippets).first { $0.triggerKeyword == ":single" })
        XCTAssertTrue(single.triggerAliases.isEmpty)
    }

    // MARK: - Matching & Per-Trigger Delimiter Resolution

    func testAbbreviationMatcherMatchesAliasesWithCorrectEraseLengthAndPerTriggerDelimiterMode() {
        let snippet = SnippetModel(
            title: "Greeting",
            triggerKeyword: ":hi",
            triggerAliases: ["hello", ":hey"],
            replacementText: "Hello there!",
            isCaseSensitive: false,
            requireWordBoundary: true
        )
        let matcher = AbbreviationMatcher(snippets: [snippet])

        // Punctuation primary ":hi" fires immediately.
        let primaryMatch = matcher.match(buffer: ":hi")
        XCTAssertEqual(primaryMatch?.snippet.id, snippet.id)
        XCTAssertEqual(primaryMatch?.matchedText, ":hi")
        XCTAssertEqual(primaryMatch?.backspaces, 3)

        // Punctuation alias ":hey" fires immediately with its own erase length.
        let punctAliasMatch = matcher.match(buffer: ":hey")
        XCTAssertEqual(punctAliasMatch?.snippet.id, snippet.id)
        XCTAssertEqual(punctAliasMatch?.matchedText, ":hey")
        XCTAssertEqual(punctAliasMatch?.backspaces, 4)

        // Word alias "hello" requires a delimiter under legacy mode even though primary is ":hi".
        XCTAssertNil(matcher.match(buffer: "hello"))
        let wordAliasMatch = matcher.match(buffer: "hello ")
        XCTAssertEqual(wordAliasMatch?.snippet.id, snippet.id)
        XCTAssertEqual(wordAliasMatch?.matchedText, "hello")
        XCTAssertEqual(wordAliasMatch?.terminator, " ")
        XCTAssertEqual(wordAliasMatch?.backspaces, 6)
    }

    func testTriggerPrefixIndexIndexesAliasesWithPerTriggerImmediateMode() {
        let aliased = SnippetModel(
            title: "Mail",
            triggerKeyword: ":eml",
            triggerAliases: [":email", "mail"],
            replacementText: "user@example.com",
            requireWordBoundary: true
        )
        let longer = SnippetModel(
            title: "Email Work",
            triggerKeyword: ":emailwork",
            replacementText: "work@example.com"
        )
        let index = TriggerPrefixIndex(snippets: [aliased, longer])

        XCTAssertTrue(index.isCompleteTrigger(":email"))
        XCTAssertTrue(index.isAmbiguous(trigger: ":email", caseSensitive: false))
        XCTAssertTrue(index.hasViableExtension(after: ":email"))
        XCTAssertFalse(index.isAmbiguous(trigger: "mail", caseSensitive: false))
    }

    // MARK: - Search Deduplication & Usage Stats Aggregation

    func testSearchReturnsSingleHitPerSnippetWithMatchedAliasHighlightAndSharedUsageBoost() {
        let tempFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-usage-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: tempFile) }

        let stats = UsageStatsStore(fileURL: tempFile, flushInterval: 60)
        let snippet = SnippetModel(
            title: "Email Signature",
            triggerKeyword: ":sig",
            triggerAliases: [":signature", ":signoff"],
            replacementText: "Best regards"
        )
        let competitor = SnippetModel(
            title: "Signoff Note",
            triggerKeyword: ":signnote",
            replacementText: "Note"
        )
        let groups = [SnippetGroup(name: "General", snippets: [snippet, competitor])]

        // Expansions from primary and aliases all record under snippet.id.
        stats.recordUsage(for: snippet.id)
        stats.recordUsage(for: snippet.id)
        stats.recordUsage(for: snippet.id)
        XCTAssertEqual(stats.usageCount(for: snippet.id), 3)
        XCTAssertGreaterThan(stats.rankBoost(for: snippet.id), 0)

        let hits = SnippetSearch.run(
            query: ":signature",
            in: groups,
            boost: { stats.rankBoost(for: $0) }
        )
        XCTAssertEqual(hits.count, 1)
        XCTAssertEqual(hits[0].snippet.id, snippet.id)
        XCTAssertEqual(hits[0].effectiveTrigger, ":signature")

        let triggerHighlight = hits[0].highlights.first { $0.field == .trigger }
        XCTAssertEqual(triggerHighlight?.ranges, [0..<":signature".count])

        // Query matching both primary and alias still returns exactly one hit for this snippet.
        let sharedPrefixHits = SnippetSearch.run(
            query: ":sig",
            in: groups,
            boost: { stats.rankBoost(for: $0) }
        )
        let matchingIDs = sharedPrefixHits.filter { $0.snippet.id == snippet.id }
        XCTAssertEqual(matchingIDs.count, 1)
    }

    // MARK: - Conflict Detection (Cross-Snippet & Intra-Snippet)

    func testTriggerConflictsDetectCrossSnippetAndIntraSnippetAliasCollisions() {
        let primary = SnippetModel(
            title: "Signature",
            triggerKeyword: ":sig",
            triggerAliases: [":signature"],
            replacementText: "Best regards"
        )
        let other = SnippetModel(
            title: "Other",
            triggerKeyword: ":signature",
            replacementText: "Conflict"
        )
        let groups = [SnippetGroup(name: "General", snippets: [primary, other])]

        let conflicts = SnippetStore.triggerConflicts(in: groups)
        XCTAssertTrue(conflicts.contains { $0.kind == .duplicateTrigger && $0.trigger == ":signature" })

        // Intra-snippet prefix shadow: ":a" shadows sibling alias ":ab".
        let selfShadow = SnippetModel(
            title: "Self Shadow",
            triggerKeyword: ":a",
            triggerAliases: [":ab"],
            replacementText: "Test"
        )
        let selfShadowConflict = SnippetStore.triggerConflict(
            for: selfShadow,
            excludingID: nil,
            in: [SnippetGroup(name: "General")],
            groupID: nil
        )
        XCTAssertEqual(selfShadowConflict?.kind, .prefixShadow)
        XCTAssertEqual(selfShadowConflict?.trigger, ":a")

        // Cross-snippet case shadow against an existing alias.
        let caseCandidate = SnippetModel(
            title: "Upper Sig",
            triggerKeyword: ":SIGNATURE",
            replacementText: "Upper",
            isCaseSensitive: true
        )
        let caseConflict = SnippetStore.triggerConflict(
            for: caseCandidate,
            excludingID: nil,
            in: [SnippetGroup(name: "General", snippets: [primary])],
            groupID: nil
        )
        XCTAssertEqual(caseConflict?.kind, .caseShadow)
    }
}
