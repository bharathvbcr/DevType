import XCTest
@testable import ExpanderEngine

/// Group-inherited case-matching defaults, per-snippet overrides, runtime folding,
/// matcher/case-propagation integration, importer preservation, and Codable round-trips.
final class GroupCaseModeTests: XCTestCase {

    // MARK: - CaseMatchingMode & Codable round-trips

    func testCaseMatchingModeMapsBooleansConsistently() {
        XCTAssertTrue(CaseMatchingMode.caseSensitive.isCaseSensitive)
        XCTAssertFalse(CaseMatchingMode.caseSensitive.propagateCase)

        XCTAssertFalse(CaseMatchingMode.ignoreCase.isCaseSensitive)
        XCTAssertFalse(CaseMatchingMode.ignoreCase.propagateCase)

        XCTAssertFalse(CaseMatchingMode.adaptToCase.isCaseSensitive)
        XCTAssertTrue(CaseMatchingMode.adaptToCase.propagateCase)

        XCTAssertEqual(CaseMatchingMode(isCaseSensitive: true, propagateCase: false), .caseSensitive)
        XCTAssertEqual(CaseMatchingMode(isCaseSensitive: true, propagateCase: true), .caseSensitive)
        XCTAssertEqual(CaseMatchingMode(isCaseSensitive: false, propagateCase: false), .ignoreCase)
        XCTAssertEqual(CaseMatchingMode(isCaseSensitive: false, propagateCase: true), .adaptToCase)
    }

    func testLegacyJSONDecodesWithoutCaseModeAndEncodesDowngradeFlags() throws {
        let legacyJSON = """
        {
          "id": "11111111-1111-1111-1111-111111111111",
          "name": "Legacy Case Group",
          "enabled": true,
          "snippets": [
            {
              "id": "22222222-2222-2222-2222-222222222222",
              "title": "Greeting",
              "triggerKeyword": "hi",
              "replacementText": "hello there",
              "isCaseSensitive": false,
              "propagateCase": true,
              "requireWordBoundary": true,
              "isPlainText": true,
              "enabled": true
            }
          ]
        }
        """
        let decoded = try JSONDecoder().decode(SnippetGroup.self, from: Data(legacyJSON.utf8))
        XCTAssertNil(decoded.caseMode)
        XCTAssertEqual(decoded.snippets.count, 1)
        XCTAssertNil(decoded.snippets[0].caseModeOverride)
        XCTAssertFalse(decoded.snippets[0].isCaseSensitive)
        XCTAssertTrue(decoded.snippets[0].propagateCase)
        XCTAssertEqual(decoded.snippets[0].resolvedCaseMode, .adaptToCase)

        // Round-trip a group with an explicit caseMode and a per-snippet caseModeOverride.
        var modern = decoded
        modern.caseMode = .ignoreCase
        modern.snippets[0].caseModeOverride = .caseSensitive

        let encoded = try JSONEncoder().encode(modern)
        let roundTripped = try JSONDecoder().decode(SnippetGroup.self, from: encoded)
        XCTAssertEqual(roundTripped.caseMode, .ignoreCase)
        XCTAssertEqual(roundTripped.snippets[0].caseModeOverride, .caseSensitive)
        XCTAssertTrue(roundTripped.snippets[0].isCaseSensitive)
        XCTAssertFalse(roundTripped.snippets[0].propagateCase)

        // Downgrade compatibility: encoded JSON writes isCaseSensitive/propagateCase from resolved mode.
        let jsonObject = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        let snippetsArray = try XCTUnwrap(jsonObject["snippets"] as? [[String: Any]])
        XCTAssertEqual(snippetsArray[0]["isCaseSensitive"] as? Bool, true)
        XCTAssertEqual(snippetsArray[0]["propagateCase"] as? Bool, false)
        XCTAssertEqual(snippetsArray[0]["caseModeOverride"] as? String, "caseSensitive")
    }

    func testFoldedGroupCaseModeDoesNotAffectSnippetEqualityOrHashing() {
        let base = SnippetModel(title: "Sig", triggerKeyword: "sig", replacementText: "regards")
        var folded = base
        folded.foldedGroupCaseMode = .adaptToCase

        XCTAssertEqual(base, folded)
        XCTAssertEqual(base.hashValue, folded.hashValue)
    }

    // MARK: - Folding & inheritance

    func testGroupCaseModeFoldsIntoInheritingSnippetsAndRespectsOverrides() {
        let inheriting = SnippetModel(
            title: "Sig",
            triggerKeyword: "sig",
            replacementText: "best regards",
            isCaseSensitive: true
        )
        let overridden = SnippetModel(
            title: "Exact",
            triggerKeyword: "API",
            replacementText: "Application Programming Interface",
            caseModeOverride: .caseSensitive
        )
        var group = SnippetGroup(
            name: "Email",
            caseMode: .adaptToCase,
            snippets: [inheriting, overridden]
        )

        let first = SnippetStore.expandableSnippets(in: [group])
        XCTAssertEqual(first.count, 2)
        XCTAssertEqual(first[0].foldedGroupCaseMode, .adaptToCase)
        XCTAssertFalse(first[0].isCaseSensitive)
        XCTAssertTrue(first[0].propagateCase)
        XCTAssertEqual(first[0].resolvedCaseMode, .adaptToCase)

        XCTAssertEqual(first[1].foldedGroupCaseMode, .adaptToCase)
        XCTAssertTrue(first[1].isCaseSensitive)
        XCTAssertFalse(first[1].propagateCase)
        XCTAssertEqual(first[1].resolvedCaseMode, .caseSensitive)

        // Updating the group default propagates live to inheriting snippets without altering overrides.
        group.caseMode = .ignoreCase
        let updated = SnippetStore.expandableSnippets(in: [group])
        XCTAssertFalse(updated[0].isCaseSensitive)
        XCTAssertFalse(updated[0].propagateCase)
        XCTAssertTrue(updated[1].isCaseSensitive)
        XCTAssertFalse(updated[1].propagateCase)
    }

    func testUnconfiguredGroupPreservesLegacyPerSnippetCaseFlags() {
        let sensitive = SnippetModel(
            title: "Exact",
            triggerKeyword: ":Hi",
            replacementText: "Hi",
            isCaseSensitive: true,
            propagateCase: false
        )
        let adaptive = SnippetModel(
            title: "Adapt",
            triggerKeyword: "btw",
            replacementText: "by the way",
            isCaseSensitive: false,
            propagateCase: true
        )
        let group = SnippetGroup(name: "Legacy", caseMode: nil, snippets: [sensitive, adaptive])

        let folded = SnippetStore.expandableSnippets(in: [group])
        XCTAssertNil(folded[0].foldedGroupCaseMode)
        XCTAssertTrue(folded[0].isCaseSensitive)
        XCTAssertFalse(folded[0].propagateCase)

        XCTAssertNil(folded[1].foldedGroupCaseMode)
        XCTAssertFalse(folded[1].isCaseSensitive)
        XCTAssertTrue(folded[1].propagateCase)
    }

    func testMovingInheritingSnippetBetweenGroupsUpdatesEffectiveCaseModeLive() {
        let snippet = SnippetModel(
            title: "Greet",
            triggerKeyword: "hi",
            replacementText: "hello"
        )
        let sensitiveGroup = SnippetGroup(name: "Code", caseMode: .caseSensitive, snippets: [snippet])
        let adaptGroup = SnippetGroup(name: "Prose", caseMode: .adaptToCase, snippets: [])

        let beforeMove = SnippetStore.expandableSnippets(in: [sensitiveGroup, adaptGroup])
        XCTAssertTrue(beforeMove[0].effectiveIsCaseSensitive)
        XCTAssertFalse(beforeMove[0].effectivePropagateCase)

        let movedSensitive = SnippetGroup(id: sensitiveGroup.id, name: "Code", caseMode: .caseSensitive, snippets: [])
        let movedAdapt = SnippetGroup(id: adaptGroup.id, name: "Prose", caseMode: .adaptToCase, snippets: [snippet])
        let afterMove = SnippetStore.expandableSnippets(in: [movedSensitive, movedAdapt])
        XCTAssertFalse(afterMove[0].effectiveIsCaseSensitive)
        XCTAssertTrue(afterMove[0].effectivePropagateCase)
    }

    func testRegexAndSecretSnippetsRespectFoldedEffectiveIsCaseSensitive() {
        let regex = SnippetModel(
            title: "Issue",
            triggerKeyword: "bug-([0-9]+)",
            replacementText: "Issue #$1",
            isCaseSensitive: false,
            isRegexTrigger: true
        )
        let secret = SnippetModel(
            title: "Token",
            triggerKeyword: ":tok",
            replacementText: "",
            isCaseSensitive: false,
            isSecret: true
        )
        let group = SnippetGroup(name: "Strict", caseMode: .caseSensitive, snippets: [regex, secret])
        let folded = SnippetStore.expandableSnippets(in: [group])

        XCTAssertTrue(folded[0].effectiveIsCaseSensitive)
        XCTAssertTrue(folded[0].isCaseSensitive)
        XCTAssertTrue(folded[1].effectiveIsCaseSensitive)
        XCTAssertTrue(folded[1].isCaseSensitive)

        let matcher = AbbreviationMatcher(snippets: folded)
        XCTAssertNotNil(matcher.match(characters: Array("bug-42 ")))
        XCTAssertNil(matcher.match(characters: Array("BUG-42 ")))
    }

    // MARK: - AbbreviationMatcher & TriggerCaseShape integration

    func testAbbreviationMatcherAndTriggerCaseShapeUseFoldedGroupCaseMode() throws {
        let snippet = SnippetModel(
            title: "Signature",
            triggerKeyword: "sig",
            replacementText: "best regards",
            isCaseSensitive: true
        )
        let group = SnippetGroup(
            name: "Email",
            expansionPolicy: ExpansionPolicy(delimiterMode: .keepDelimiter, delimiterSet: .allNonWord),
            caseMode: .adaptToCase,
            snippets: [snippet]
        )
        let matcher = AbbreviationMatcher(snippets: SnippetStore.expandableSnippets(in: [group]))

        let match = matcher.match(characters: Array("SIG "))
        let matched = try XCTUnwrap(match)
        XCTAssertEqual(
            TriggerCaseShape.forExpansion(of: matched.snippet, typedTrigger: matched.matchedText),
            .allUpper
        )
    }

    // MARK: - Importer group case mode preservation

    func testTEImporterPreservesGroupCaseModeAndPerSnippetOverrides() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let groupPlist: [String: Any] = [
            "uuidString": UUID().uuidString,
            "name": "TE Prose",
            "abbreviationMode": TEImporter.TEAbbreviationMode.adaptToCase.rawValue,
            "snippetPlists": [
                [
                    "uuidString": UUID().uuidString,
                    "abbreviation": "btw",
                    "plainText": "by the way",
                    "label": "BTW",
                    "snippetType": 0,
                    "abbreviationMode": TEImporter.TEAbbreviationMode.adaptToCase.rawValue
                ],
                [
                    "uuidString": UUID().uuidString,
                    "abbreviation": "ID",
                    "plainText": "Identifier",
                    "label": "ID",
                    "snippetType": 0,
                    "abbreviationMode": TEImporter.TEAbbreviationMode.caseSensitive.rawValue
                ]
            ]
        ]
        let plistData = try PropertyListSerialization.data(fromPropertyList: groupPlist, format: .xml, options: 0)
        try plistData.write(to: tempDir.appendingPathComponent("group_1.xml"))

        let result = try TEImporter.importFolder(tempDir)
        let group = try XCTUnwrap(result.groups.first)
        XCTAssertEqual(group.caseMode, .adaptToCase)
        XCTAssertNil(group.snippets[0].caseModeOverride)
        XCTAssertFalse(group.snippets[0].isCaseSensitive)
        XCTAssertTrue(group.snippets[0].propagateCase)
        XCTAssertEqual(group.snippets[1].caseModeOverride, .caseSensitive)
        XCTAssertTrue(group.snippets[1].isCaseSensitive)
        XCTAssertFalse(group.snippets[1].propagateCase)
    }

    func testTEImporterInfersUniformSnippetCaseModeIntoGroupDefault() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let groupPlist: [String: Any] = [
            "uuidString": UUID().uuidString,
            "name": "Uniform Ignore",
            "snippetPlists": [
                [
                    "uuidString": UUID().uuidString,
                    "abbreviation": "omw",
                    "plainText": "on my way",
                    "label": "OMW",
                    "snippetType": 0,
                    "abbreviationMode": TEImporter.TEAbbreviationMode.ignoreCase.rawValue
                ],
                [
                    "uuidString": UUID().uuidString,
                    "abbreviation": "brb",
                    "plainText": "be right back",
                    "label": "BRB",
                    "snippetType": 0,
                    "abbreviationMode": TEImporter.TEAbbreviationMode.ignoreCase.rawValue
                ]
            ]
        ]
        let plistData = try PropertyListSerialization.data(fromPropertyList: groupPlist, format: .xml, options: 0)
        try plistData.write(to: tempDir.appendingPathComponent("group_1.xml"))

        let result = try TEImporter.importFolder(tempDir)
        let group = try XCTUnwrap(result.groups.first)
        XCTAssertEqual(group.caseMode, .ignoreCase)
        XCTAssertNil(group.snippets[0].caseModeOverride)
        XCTAssertNil(group.snippets[1].caseModeOverride)
    }

    func testTypinatorImporterStoresSetCaseOnGroupAndOverridesOnlyDifferingItems() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let setDict: [String: Any] = [
            "name": "Typinator Set",
            "caseMode": "adaptCase",
            "items": [
                [
                    "abbreviation": "sig",
                    "expansion": "best regards"
                ],
                [
                    "abbreviation": "API",
                    "expansion": "API",
                    "caseSensitive": true
                ]
            ]
        ]
        let tysetURL = tempDir.appendingPathComponent("TypinatorSet.tyset")
        let plistData = try PropertyListSerialization.data(fromPropertyList: setDict, format: .xml, options: 0)
        try plistData.write(to: tysetURL)

        let plan = try SnippetImporter.prepareImport(from: tysetURL)
        let group = try XCTUnwrap(plan.groups.first)
        XCTAssertEqual(group.caseMode, .adaptToCase)

        let sig = try XCTUnwrap(group.snippets.first { $0.triggerKeyword == "sig" })
        XCTAssertNil(sig.caseModeOverride)
        XCTAssertFalse(sig.isCaseSensitive)
        XCTAssertTrue(sig.propagateCase)

        let api = try XCTUnwrap(group.snippets.first { $0.triggerKeyword == "API" })
        XCTAssertEqual(api.caseModeOverride, .caseSensitive)
        XCTAssertTrue(api.isCaseSensitive)
        XCTAssertFalse(api.propagateCase)
    }
}
