import Foundation
import XCTest
@testable import ExpanderEngine

final class HierarchicalGroupAffixesTests: XCTestCase {

    // MARK: - Requirement 1: Codable Backward Compatibility & Default Omission

    func testLegacyV3JSONWithoutAffixesOrIgnoreFlagDecodesDefaults() throws {
        let json = """
        {
          "schemaVersion": 3,
          "secrets": [],
          "groups": [
            {
              "id": "11111111-1111-1111-1111-111111111111",
              "name": "Legacy",
              "snippets": [
                {
                  "id": "22222222-2222-2222-2222-222222222222",
                  "title": "Select",
                  "triggerKeyword": "sel",
                  "replacementText": "SELECT * FROM "
                }
              ]
            }
          ]
        }
        """
        let data = try XCTUnwrap(json.data(using: .utf8))
        let doc = try JSONDecoder().decode(SnippetDocument.self, from: data)
        XCTAssertEqual(doc.schemaVersion, 3)
        XCTAssertEqual(doc.groups.count, 1)
        XCTAssertEqual(doc.groups[0].triggerPrefix, "")
        XCTAssertEqual(doc.groups[0].triggerSuffix, "")
        XCTAssertFalse(doc.groups[0].snippets[0].ignoreGroupAffixes)
    }

    func testDefaultAffixesAndIgnoreFlagAreOmittedOnEncode() throws {
        let group = SnippetGroup(
            name: "Plain",
            snippets: [
                SnippetModel(title: "Hi", triggerKeyword: ";hi", replacementText: "Hello")
            ]
        )
        let data = try JSONEncoder().encode(group)
        let jsonString = try XCTUnwrap(String(bytes: data, encoding: .utf8))
        XCTAssertFalse(jsonString.contains("triggerPrefix"))
        XCTAssertFalse(jsonString.contains("triggerSuffix"))
        XCTAssertFalse(jsonString.contains("ignoreGroupAffixes"))
    }

    func testNonDefaultAffixesAndIgnoreFlagRoundTripThroughCodable() throws {
        let group = SnippetGroup(
            name: "Work",
            snippets: [
                SnippetModel(
                    title: "Signature",
                    triggerKeyword: "mysig",
                    replacementText: "Best regards",
                    ignoreGroupAffixes: true
                )
            ],
            triggerPrefix: ":w.",
            triggerSuffix: ";"
        )
        let data = try JSONEncoder().encode(SnippetDocument(groups: [group]))
        let decoded = try JSONDecoder().decode(SnippetDocument.self, from: data)
        XCTAssertEqual(decoded.schemaVersion, 3)
        XCTAssertEqual(decoded.groups[0].triggerPrefix, ":w.")
        XCTAssertEqual(decoded.groups[0].triggerSuffix, ";")
        XCTAssertTrue(decoded.groups[0].snippets[0].ignoreGroupAffixes)
    }

    // MARK: - Requirement 2: Tree Composition & Cycle Safety

    func testResolvedAffixesComposePrefixesOuterToInnerAndSuffixesInnerToOuter() {
        let root = SnippetGroup(name: "Work", triggerPrefix: ":w.", triggerSuffix: "!")
        let child = SnippetGroup(
            name: "SQL",
            parentID: root.id,
            triggerPrefix: "sql.",
            triggerSuffix: ";"
        )
        let grandchild = SnippetGroup(
            name: "Postgres",
            parentID: child.id,
            triggerPrefix: "pg.",
            triggerSuffix: "_"
        )

        let tree = SnippetGroupTree(groups: [root, child, grandchild])
        let rootAffixes = tree.resolvedAffixes(for: root.id)
        XCTAssertEqual(rootAffixes.prefix, ":w.")
        XCTAssertEqual(rootAffixes.suffix, "!")

        let childAffixes = tree.resolvedAffixes(for: child.id)
        XCTAssertEqual(childAffixes.prefix, ":w.sql.")
        XCTAssertEqual(childAffixes.suffix, ";!")

        let grandchildAffixes = tree.resolvedAffixes(for: grandchild.id)
        XCTAssertEqual(grandchildAffixes.prefix, ":w.sql.pg.")
        XCTAssertEqual(grandchildAffixes.suffix, "_;!")

        let inherited = tree.inheritedAffixes(for: child.id)
        XCTAssertEqual(inherited.prefix, ":w.")
        XCTAssertEqual(inherited.suffix, "!")
    }

    func testResolvedAffixesBreaksMalformedParentCyclesSafely() {
        let idA = UUID()
        let idB = UUID()
        let groupA = SnippetGroup(id: idA, name: "A", parentID: idB, triggerPrefix: "a.")
        let groupB = SnippetGroup(id: idB, name: "B", parentID: idA, triggerPrefix: "b.")

        let tree = SnippetGroupTree(groups: [groupA, groupB])
        let affixesA = tree.resolvedAffixes(for: idA)
        let affixesB = tree.resolvedAffixes(for: idB)
        XCTAssertFalse(affixesA.prefix.isEmpty)
        XCTAssertFalse(affixesB.prefix.isEmpty)
        XCTAssertLessThanOrEqual(affixesA.prefix.count, 4)
        XCTAssertLessThanOrEqual(affixesB.prefix.count, 4)
    }

    // MARK: - Requirement 3: expandableSnippets Folding & Guardrails

    func testExpandableSnippetsFoldsNestedAffixesAndHonorsOptOutAndGuardrails() {
        let normal = SnippetModel(title: "Select", triggerKeyword: "sel", replacementText: "SELECT ")
        let optOut = SnippetModel(
            title: "Sig",
            triggerKeyword: "mysig",
            replacementText: "Cheers",
            ignoreGroupAffixes: true
        )
        let regex = SnippetModel(
            title: "Issue",
            triggerKeyword: "GH-(\\d+)",
            replacementText: "https://example.com/{{1}}",
            isRegexTrigger: true
        )
        let empty = SnippetModel(title: "Empty", triggerKeyword: "", replacementText: "No trigger")
        let secret = SnippetModel(
            title: "Token",
            triggerKeyword: "tok",
            replacementText: "",
            isSecret: true
        )

        let root = SnippetGroup(name: "Work", triggerPrefix: ":w.")
        let child = SnippetGroup(
            name: "SQL",
            snippets: [normal, optOut, regex, empty, secret],
            parentID: root.id,
            triggerPrefix: "sql."
        )

        let expanded = SnippetStore.expandableSnippets(in: [root, child])
        XCTAssertEqual(expanded.first { $0.id == normal.id }?.triggerKeyword, ":w.sql.sel")
        XCTAssertEqual(expanded.first { $0.id == optOut.id }?.triggerKeyword, "mysig")
        XCTAssertEqual(expanded.first { $0.id == regex.id }?.triggerKeyword, "GH-(\\d+)")
        XCTAssertEqual(expanded.first { $0.id == empty.id }?.triggerKeyword, "")
        XCTAssertEqual(expanded.first { $0.id == secret.id }?.triggerKeyword, "tok")
    }

    // MARK: - Requirement 4: Trigger Conflicts & Reparenting

    func testTriggerConflictsDetectComposedCollisionsAndUpdateOnReparenting() {
        let sel = SnippetModel(title: "Select", triggerKeyword: "sel", replacementText: "SELECT ")
        // Opted out of Personal's ":p." prefix, so its literal trigger is ":p.sql.sel"; without the
        // opt-out it would compose to ":p.:p.sql.sel" and never collide.
        let colliding = SnippetModel(
            title: "Direct",
            triggerKeyword: ":p.sql.sel",
            replacementText: "OTHER",
            ignoreGroupAffixes: true
        )

        let work = SnippetGroup(name: "Work", triggerPrefix: ":w.")
        let personal = SnippetGroup(name: "Personal", snippets: [colliding], triggerPrefix: ":p.")
        let sql = SnippetGroup(name: "SQL", snippets: [sel], parentID: work.id, triggerPrefix: "sql.")

        var groups = [work, personal, sql]
        XCTAssertTrue(SnippetStore.triggerConflicts(in: groups).isEmpty)

        // Reparent SQL under Personal -> effective trigger becomes ":p.sql.sel", colliding with `colliding`.
        XCTAssertTrue(SnippetGroupTree.reparenting(sql.id, toParent: personal.id, in: &groups))
        let conflicts = SnippetStore.triggerConflicts(in: groups)
        XCTAssertEqual(conflicts.count, 1)
        XCTAssertEqual(conflicts[0].kind, .duplicateTrigger)
        XCTAssertEqual(conflicts[0].trigger, ":p.sql.sel")
    }

    // MARK: - Requirement 5: SnippetSearch Indexing

    func testSnippetSearchIndexesComposedEffectiveTriggers() {
        let sel = SnippetModel(title: "Select", triggerKeyword: "sel", replacementText: "SELECT * FROM ")
        let work = SnippetGroup(name: "Work", triggerPrefix: ":w.")
        let sql = SnippetGroup(name: "SQL", snippets: [sel], parentID: work.id, triggerPrefix: "sql.")

        let index = SnippetSearch.makeIndex(for: [work, sql])
        let hits = SnippetSearch.run(query: ":w.sql.sel", index: index)
        XCTAssertEqual(hits.count, 1)
        XCTAssertEqual(hits[0].snippet.id, sel.id)
        XCTAssertEqual(hits[0].effectiveTrigger, ":w.sql.sel")
    }

    // MARK: - Requirement 6: Subtree Matchable Trigger Limit

    func testTriggersExceedingMatchableLimitChecksEntireDescendantSubtree() {
        let longKeyword = String(repeating: "a", count: 60)
        let leafSnippet = SnippetModel(title: "Long", triggerKeyword: longKeyword, replacementText: "x")
        let root = SnippetGroup(name: "Root", triggerPrefix: ":work.")
        let mid = SnippetGroup(name: "Mid", parentID: root.id, triggerPrefix: "sql.")
        let leaf = SnippetGroup(name: "Leaf", snippets: [leafSnippet], parentID: mid.id)

        let tree = SnippetGroupTree(groups: [root, mid, leaf])
        let violations = tree.triggersExceedingMatchableLimit(inSubtreeOf: root.id)
        XCTAssertEqual(violations.count, 1)
        XCTAssertEqual(violations[0].snippet.id, leafSnippet.id)
        XCTAssertEqual(violations[0].effectiveTrigger.count, 70)
    }

    // MARK: - Requirement 7: TEImporter & SnippetExporter

    func testTEImporterPopulatesGroupTriggerPrefixAndSuffix() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-te-affix-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let groupUUID = UUID().uuidString
        let plist: [String: Any] = [
            "name": "SQL",
            "uuidString": groupUUID,
            "abbreviationPrefix": ":sql.",
            "abbreviationSuffix": ";",
            "snippetPlists": [
                [
                    "abbreviation": "sel",
                    "label": "Select",
                    "plainText": "SELECT * FROM ",
                    "snippetType": 0,
                    "abbreviationMode": 0
                ]
            ]
        ]
        let plistData = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try plistData.write(to: dir.appendingPathComponent("group_\(groupUUID).xml"))

        let result = try TEImporter.importFolder(dir)
        XCTAssertEqual(result.groups.count, 1)
        XCTAssertEqual(result.groups[0].triggerPrefix, ":sql.")
        XCTAssertEqual(result.groups[0].triggerSuffix, ";")
        XCTAssertEqual(result.groups[0].snippets[0].triggerKeyword, "sel")
        XCTAssertEqual(SnippetStore.expandableSnippets(in: result.groups)[0].triggerKeyword, ":sql.sel;")
    }

    func testSnippetExporterEmitsComposedEffectiveTriggersForEspansoAndCSV() throws {
        let sel = SnippetModel(title: "Select", triggerKeyword: "sel", replacementText: "SELECT * FROM ")
        let optOut = SnippetModel(
            title: "Sig",
            triggerKeyword: "mysig",
            replacementText: "Best",
            ignoreGroupAffixes: true
        )
        let work = SnippetGroup(name: "Work", triggerPrefix: ":w.")
        let sql = SnippetGroup(name: "SQL", snippets: [sel, optOut], parentID: work.id, triggerPrefix: "sql.")

        let yaml = try SnippetExporter.espansoYAML(from: [work, sql])
        XCTAssertTrue(yaml.contains(":w.sql.sel"))
        XCTAssertTrue(yaml.contains("mysig"))

        let directoryDoc = try SnippetExporter.espansoDirectoryDocument(from: [work, sql])
        let sqlFile = try XCTUnwrap(directoryDoc.files.first { $0.fileName == "sql.yml" })
        XCTAssertTrue(sqlFile.contents.contains(":w.sql.sel"))

        let csv = SnippetExporter.csv(from: [work, sql])
        XCTAssertTrue(csv.contains(":w.sql.sel"))
        XCTAssertTrue(csv.contains(",mysig,"))
    }

    // MARK: - Affixed matcher copies never persist their composed trigger

    func testEncodingAnAffixedMatcherCopyWritesTheStoredTrigger() throws {
        let sel = SnippetModel(title: "Select", triggerKeyword: "sel", replacementText: "SELECT ")
        let work = SnippetGroup(name: "Work", snippets: [sel], triggerPrefix: ":w.")
        let affixed = try XCTUnwrap(SnippetStore.expandableSnippets(in: [work]).first)
        XCTAssertEqual(affixed.triggerKeyword, ":w.sel")

        let decoded = try JSONDecoder().decode(SnippetModel.self, from: JSONEncoder().encode(affixed))
        XCTAssertEqual(decoded.triggerKeyword, "sel")
        XCTAssertEqual(SnippetDocument(groups: [SnippetGroup(name: "Work", snippets: [affixed])])
            .groups.first?.snippets.first?.triggerKeyword, "sel")

        // A trigger edited after folding is the user's new trigger, not a composed one.
        var edited = affixed
        edited.triggerKeyword = "upd"
        XCTAssertEqual(edited.unfoldingGroupAffixes.triggerKeyword, "upd")
    }

    func testSavingTheFlatMatcherListBackDoesNotDoubleTheGroupPrefix() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("DevTypeAffixRoundTrip-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("snippets.json")

        let sel = SnippetModel(title: "Select", triggerKeyword: "sel", replacementText: "SELECT ")
        let work = SnippetGroup(name: "Work", triggerPrefix: ":w.")
        let sql = SnippetGroup(name: "SQL", snippets: [sel], parentID: work.id, triggerPrefix: "sql.")
        let store = SnippetStore(fileURL: url)
        XCTAssertTrue(store.saveGroups([work, sql]).didSave)

        // Twice: each save of a composed copy used to add the prefix once more.
        for _ in 0..<2 {
            let flat = SnippetStore.expandableSnippets(in: store.loadGroups())
            XCTAssertEqual(flat.first { $0.id == sel.id }?.triggerKeyword, ":w.sql.sel")
            XCTAssertTrue(store.saveSnippets(flat).didSave)
        }

        let stored = store.loadGroups().flatMap(\.snippets).first { $0.id == sel.id }
        XCTAssertEqual(stored?.triggerKeyword, "sel")
        let reloaded = SnippetStore(fileURL: url).loadGroups()
        XCTAssertEqual(reloaded.flatMap(\.snippets).first { $0.id == sel.id }?.triggerKeyword, "sel")
        XCTAssertEqual(
            SnippetStore.expandableSnippets(in: reloaded).first { $0.id == sel.id }?.triggerKeyword,
            ":w.sql.sel"
        )
    }
}
