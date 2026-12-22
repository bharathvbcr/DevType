import Foundation
import XCTest
@testable import ExpanderEngine

final class SnippetInvocationModeTests: XCTestCase {
    private var tempDirectories: [URL] = []

    override func tearDown() {
        for directory in tempDirectories {
            try? FileManager.default.removeItem(at: directory)
        }
        tempDirectories.removeAll()
        super.tearDown()
    }

    private func makeTempDir(_ name: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("DevTypeInvocationMode-\(name)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDirectories.append(dir)
        return dir
    }

    private func buildStoredZip(entries: [(name: String, data: Data)]) -> Data {
        var archive = Data()
        var centralDirectory = Data()

        func appendUInt16(_ value: UInt16, to target: inout Data) {
            var le = value.littleEndian
            withUnsafeBytes(of: &le) { target.append(contentsOf: $0) }
        }

        func appendUInt32(_ value: UInt32, to target: inout Data) {
            var le = value.littleEndian
            withUnsafeBytes(of: &le) { target.append(contentsOf: $0) }
        }

        for entry in entries {
            let nameData = Data(entry.name.utf8)
            let crc = InMemoryZipReader.crc32(of: entry.data)
            let localHeaderOffset = UInt32(archive.count)

            appendUInt32(0x04034B50, to: &archive)
            appendUInt16(20, to: &archive)
            appendUInt16(0, to: &archive)
            appendUInt16(0, to: &archive)
            appendUInt16(0, to: &archive)
            appendUInt16(0, to: &archive)
            appendUInt32(crc, to: &archive)
            appendUInt32(UInt32(entry.data.count), to: &archive)
            appendUInt32(UInt32(entry.data.count), to: &archive)
            appendUInt16(UInt16(nameData.count), to: &archive)
            appendUInt16(0, to: &archive)
            archive.append(nameData)
            archive.append(entry.data)

            appendUInt32(0x02014B50, to: &centralDirectory)
            appendUInt16(20, to: &centralDirectory)
            appendUInt16(20, to: &centralDirectory)
            appendUInt16(0, to: &centralDirectory)
            appendUInt16(0, to: &centralDirectory)
            appendUInt16(0, to: &centralDirectory)
            appendUInt16(0, to: &centralDirectory)
            appendUInt32(crc, to: &centralDirectory)
            appendUInt32(UInt32(entry.data.count), to: &centralDirectory)
            appendUInt32(UInt32(entry.data.count), to: &centralDirectory)
            appendUInt16(UInt16(nameData.count), to: &centralDirectory)
            appendUInt16(0, to: &centralDirectory)
            appendUInt16(0, to: &centralDirectory)
            appendUInt16(0, to: &centralDirectory)
            appendUInt16(0, to: &centralDirectory)
            appendUInt32(0, to: &centralDirectory)
            appendUInt32(localHeaderOffset, to: &centralDirectory)
            centralDirectory.append(nameData)
        }

        let cdOffset = UInt32(archive.count)
        let cdSize = UInt32(centralDirectory.count)
        archive.append(centralDirectory)

        appendUInt32(0x06054B50, to: &archive)
        appendUInt16(0, to: &archive)
        appendUInt16(0, to: &archive)
        appendUInt16(UInt16(entries.count), to: &archive)
        appendUInt16(UInt16(entries.count), to: &archive)
        appendUInt32(cdSize, to: &archive)
        appendUInt32(cdOffset, to: &archive)
        appendUInt16(0, to: &archive)

        return archive
    }

    // MARK: - Model & Codable Backward Compatibility

    func testInvocationModeCodableRoundTripOmissionAndBackwardCompatDecode() throws {
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        let typedSnippet = SnippetModel(
            title: "Greeting",
            triggerKeyword: ";hi",
            replacementText: "Hello"
        )
        XCTAssertEqual(typedSnippet.invocationMode, .typedAndSearch)
        XCTAssertTrue(typedSnippet.isTypedTriggerExpandable)

        let typedData = try encoder.encode(typedSnippet)
        let typedJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: typedData) as? [String: Any])
        XCTAssertNil(typedJSON["invocationMode"], "Default .typedAndSearch must be omitted on encode for downgrade compatibility")

        let decodedTyped = try decoder.decode(SnippetModel.self, from: typedData)
        XCTAssertEqual(decodedTyped.invocationMode, .typedAndSearch)
        XCTAssertEqual(decodedTyped, typedSnippet)

        let searchOnlySnippet = SnippetModel(
            title: "Runbook",
            triggerKeyword: "",
            replacementText: "Check logs",
            invocationMode: .searchOnly
        )
        XCTAssertFalse(searchOnlySnippet.isTypedTriggerExpandable)

        let searchOnlyData = try encoder.encode(searchOnlySnippet)
        let searchOnlyJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: searchOnlyData) as? [String: Any])
        XCTAssertEqual(searchOnlyJSON["invocationMode"] as? String, "searchOnly")

        let decodedSearchOnly = try decoder.decode(SnippetModel.self, from: searchOnlyData)
        XCTAssertEqual(decodedSearchOnly.invocationMode, .searchOnly)
        XCTAssertEqual(decodedSearchOnly, searchOnlySnippet)

        // Hand-edited JSON where isSecret is true must never become typed-trigger expandable
        // regardless of invocationMode.
        let handEditedSecretJSON = """
        {
          "id": "\(UUID().uuidString)",
          "title": "API Token",
          "triggerKeyword": ";tok",
          "replacementText": "",
          "isSecret": true,
          "invocationMode": "typedAndSearch"
        }
        """
        let decodedSecret = try decoder.decode(SnippetModel.self, from: Data(handEditedSecretJSON.utf8))
        XCTAssertTrue(decodedSecret.isSecret)
        XCTAssertFalse(decodedSecret.isTypedTriggerExpandable)

        // Empty trigger in .typedAndSearch is also not typed-trigger expandable.
        let emptyTyped = SnippetModel(title: "Empty", triggerKeyword: "", replacementText: "Body")
        XCTAssertFalse(emptyTyped.isTypedTriggerExpandable)

        // Non-empty retained trigger in .searchOnly is never typed-trigger expandable.
        let dormantSearchOnly = SnippetModel(
            title: "Dormant",
            triggerKeyword: ";dormant",
            replacementText: "Body",
            invocationMode: .searchOnly
        )
        XCTAssertFalse(dormantSearchOnly.isTypedTriggerExpandable)
    }

    // MARK: - Matcher, Prefix Index, Parameterized, Group Affixes

    func testSearchOnlySnippetsNeverFireInMatchersPrefixIndexOrAffixComposition() {
        let dormantLiteral = SnippetModel(
            title: "Dormant Literal",
            triggerKeyword: ";sig",
            replacementText: "Should not fire",
            invocationMode: .searchOnly
        )
        var dormantRegex = SnippetModel(
            title: "Dormant Regex",
            triggerKeyword: #":re\d+"#,
            replacementText: "Should not fire",
            invocationMode: .searchOnly
        )
        dormantRegex.isRegexTrigger = true

        let dormantParameterized = SnippetModel(
            title: "Dormant Param",
            triggerKeyword: ":pr{num:digits}",
            replacementText: "PR {{num}}",
            isParameterizedTrigger: true,
            invocationMode: .searchOnly
        )
        let activeLiteral = SnippetModel(
            title: "Active Literal",
            triggerKeyword: ";ok",
            replacementText: "Works"
        )

        let allSnippets = [dormantLiteral, dormantRegex, dormantParameterized, activeLiteral]

        let parameterizedMatcher = ParameterizedTriggerMatcher(snippets: allSnippets)
        XCTAssertTrue(parameterizedMatcher.isEmpty)
        XCTAssertNil(parameterizedMatcher.match(characters: Array(":pr123 ")))

        let matcher = AbbreviationMatcher(snippets: allSnippets, parameterizedMatcher: parameterizedMatcher)
        XCTAssertNil(matcher.match(buffer: ";sig "))
        XCTAssertNil(matcher.match(buffer: ":re42 "))
        XCTAssertNil(matcher.match(buffer: ":pr123 "))
        // A punctuation-started trigger fires on its last character, before any space.
        XCTAssertNil(matcher.match(buffer: ";sig"))
        XCTAssertEqual(matcher.match(buffer: ";ok")?.snippet.id, activeLiteral.id)

        let prefixIndex = TriggerPrefixIndex(snippets: allSnippets)
        XCTAssertFalse(prefixIndex.hasViableExtension(after: ";si"))
        XCTAssertTrue(prefixIndex.hasViableExtension(after: ";o"))

        let prefixedGroup = SnippetGroup(
            name: "Work",
            snippets: [dormantLiteral, activeLiteral],
            triggerPrefix: ":w.",
            triggerSuffix: "!"
        )
        let tree = SnippetGroupTree(groups: [prefixedGroup])
        XCTAssertEqual(tree.effectiveTrigger(for: dormantLiteral, in: prefixedGroup.id), ";sig")
        XCTAssertEqual(tree.effectiveTriggers(for: dormantLiteral, in: prefixedGroup.id), [";sig"])
        XCTAssertEqual(tree.effectiveTrigger(for: activeLiteral, in: prefixedGroup.id), ":w.;ok!")
    }

    // MARK: - Command Palette Catalog

    func testCommandPaletteIncludesEnabledSearchOnlySnippetsInDefaultAndQueryViews() {
        let enabledSearchOnly = SnippetModel(
            title: "Incident Checklist",
            triggerKeyword: "",
            replacementText: "1. Triage\n2. Mitigate",
            invocationMode: .searchOnly
        )
        let disabledSearchOnly = SnippetModel(
            title: "Disabled Checklist",
            triggerKeyword: "",
            replacementText: "Hidden body",
            enabled: false,
            invocationMode: .searchOnly
        )
        let group = SnippetGroup(name: "Ops", snippets: [enabledSearchOnly, disabledSearchOnly])
        let runtime = PaletteRuntimeContext()

        let defaultRows = CommandPaletteCatalog.buildRows(
            query: "",
            groups: [group],
            runtime: runtime
        )
        let defaultSnippetIDs: [UUID] = defaultRows.compactMap { row in
            if case .snippet(let hit) = row { return hit.snippet.id }
            return nil
        }
        XCTAssertTrue(defaultSnippetIDs.contains(enabledSearchOnly.id))
        XCTAssertFalse(defaultSnippetIDs.contains(disabledSearchOnly.id))

        let queryRows = CommandPaletteCatalog.buildRows(
            query: "incident",
            groups: [group],
            runtime: runtime
        )
        let querySnippetIDs: [UUID] = queryRows.compactMap { row in
            if case .snippet(let hit) = row { return hit.snippet.id }
            return nil
        }
        XCTAssertTrue(querySnippetIDs.contains(enabledSearchOnly.id))
        XCTAssertFalse(querySnippetIDs.contains(disabledSearchOnly.id))
    }

    // MARK: - Importers (All Six Formats)

    func testAllSixImportersImportTriggerlessNonEmptyItemsAsSearchOnlyAndSkipEmptyBoth() throws {
        let dir = try makeTempDir("all-importers")

        // 1. Raycast JSON
        let raycastURL = dir.appendingPathComponent("raycast.json")
        try """
        [
          {"name": "Search Note", "text": "Body from Raycast", "keyword": ""},
          {"name": "Empty Raycast", "text": "", "keyword": ""}
        ]
        """.write(to: raycastURL, atomically: true, encoding: .utf8)
        let raycastPlan = try SnippetImporter.prepareImport(from: raycastURL)
        XCTAssertEqual(raycastPlan.snippetCount, 1)
        let raycastSnippet = try XCTUnwrap(raycastPlan.groups.flatMap(\.snippets).first)
        XCTAssertTrue(raycastSnippet.triggerKeyword.isEmpty)
        XCTAssertEqual(raycastSnippet.invocationMode, .searchOnly)
        XCTAssertEqual(raycastSnippet.replacementText, "Body from Raycast")
        XCTAssertTrue(raycastPlan.diagnostics.contains { $0.reason == .missingTrigger && $0.severity == .skipped })

        // 2. Alfred (.alfredsnippets)
        let alfredKeep = Data(
            #"{"alfredsnippet":{"snippet":"Body from Alfred","uid":"1","name":"Alfred Note","keyword":""}}"#.utf8
        )
        let alfredSkip = Data(
            #"{"alfredsnippet":{"snippet":"","uid":"2","name":"Empty Alfred","keyword":""}}"#.utf8
        )
        let alfredURL = dir.appendingPathComponent("sample.alfredsnippets")
        try buildStoredZip(entries: [
            (name: "Alfred Note [1].json", data: alfredKeep),
            (name: "Empty Alfred [2].json", data: alfredSkip)
        ]).write(to: alfredURL)
        let alfredPlan = try SnippetImporter.prepareImport(from: alfredURL)
        XCTAssertEqual(alfredPlan.snippetCount, 1)
        let alfredSnippet = try XCTUnwrap(alfredPlan.groups.flatMap(\.snippets).first)
        XCTAssertTrue(alfredSnippet.triggerKeyword.isEmpty)
        XCTAssertEqual(alfredSnippet.invocationMode, .searchOnly)
        XCTAssertEqual(alfredSnippet.replacementText, "Body from Alfred")
        XCTAssertTrue(alfredPlan.diagnostics.contains { $0.reason == .missingTrigger && $0.severity == .skipped })

        // 3. TextExpander (.textexpandersettings)
        let teDir = dir.appendingPathComponent("Sample.textexpandersettings", isDirectory: true)
        try FileManager.default.createDirectory(at: teDir, withIntermediateDirectories: true)
        let tePlist: [String: Any] = [
            "uuidString": UUID().uuidString,
            "name": "TE Group",
            "snippetPlists": [
                [
                    "uuidString": UUID().uuidString,
                    "abbreviation": "",
                    "plainText": "Body from TE",
                    "label": "TE Note",
                    "snippetType": 0,
                    "abbreviationMode": 0
                ],
                [
                    "uuidString": UUID().uuidString,
                    "abbreviation": "",
                    "plainText": "",
                    "label": "Empty TE",
                    "snippetType": 0,
                    "abbreviationMode": 0
                ]
            ]
        ]
        try PropertyListSerialization.data(fromPropertyList: tePlist, format: .xml, options: 0)
            .write(to: teDir.appendingPathComponent("group_1.xml"))
        let tePlan = try SnippetImporter.prepareImport(from: teDir)
        XCTAssertEqual(tePlan.snippetCount, 1)
        let teSnippet = try XCTUnwrap(tePlan.groups.flatMap(\.snippets).first)
        XCTAssertTrue(teSnippet.triggerKeyword.isEmpty)
        XCTAssertEqual(teSnippet.invocationMode, .searchOnly)
        XCTAssertEqual(teSnippet.replacementText, "Body from TE")
        XCTAssertTrue(tePlan.diagnostics.contains { $0.reason == .missingTrigger && $0.severity == .skipped })

        // 4. Typinator (.tyset)
        let typinatorURL = dir.appendingPathComponent("Sample.tyset")
        let typinatorDict: [String: Any] = [
            "name": "Typinator Group",
            "items": [
                ["abbreviation": "", "expansion": "Body from Typinator", "description": "Typinator Note"],
                ["abbreviation": "", "expansion": "", "description": "Empty Typinator"]
            ]
        ]
        try PropertyListSerialization.data(fromPropertyList: typinatorDict, format: .xml, options: 0)
            .write(to: typinatorURL)
        let typinatorPlan = try SnippetImporter.prepareImport(from: typinatorURL)
        XCTAssertEqual(typinatorPlan.snippetCount, 1)
        let typinatorSnippet = try XCTUnwrap(typinatorPlan.groups.flatMap(\.snippets).first)
        XCTAssertTrue(typinatorSnippet.triggerKeyword.isEmpty)
        XCTAssertEqual(typinatorSnippet.invocationMode, .searchOnly)
        XCTAssertEqual(typinatorSnippet.replacementText, "Body from Typinator")
        XCTAssertTrue(typinatorPlan.diagnostics.contains { $0.reason == .missingTrigger && $0.severity == .skipped })

        // 5. Espanso (.yml)
        let espansoURL = dir.appendingPathComponent("espanso.yml")
        try """
        matches:
          - trigger: ""
            replace: "Body from Espanso"
            label: "Espanso Note"
          - trigger: ""
            replace: ""
            label: "Empty Espanso"
        """.write(to: espansoURL, atomically: true, encoding: .utf8)
        let espansoPlan = try SnippetImporter.prepareImport(from: espansoURL)
        XCTAssertEqual(espansoPlan.snippetCount, 1)
        let espansoSnippet = try XCTUnwrap(espansoPlan.groups.flatMap(\.snippets).first)
        XCTAssertTrue(espansoSnippet.triggerKeyword.isEmpty)
        XCTAssertEqual(espansoSnippet.invocationMode, .searchOnly)
        XCTAssertEqual(espansoSnippet.replacementText, "Body from Espanso")
        XCTAssertTrue(espansoPlan.diagnostics.contains { $0.reason == .missingTrigger && $0.severity == .skipped })

        // 6. CSV (generic)
        let csvURL = dir.appendingPathComponent("snippets.csv")
        try """
        keyword,snippet,name,group
        ,Body from CSV,CSV Note,General
        ,,Empty CSV,General
        """.write(to: csvURL, atomically: true, encoding: .utf8)
        let csvPlan = try SnippetImporter.prepareImport(from: csvURL)
        XCTAssertEqual(csvPlan.snippetCount, 1)
        let csvSnippet = try XCTUnwrap(csvPlan.groups.flatMap(\.snippets).first)
        XCTAssertTrue(csvSnippet.triggerKeyword.isEmpty)
        XCTAssertEqual(csvSnippet.invocationMode, .searchOnly)
        XCTAssertEqual(csvSnippet.replacementText, "Body from CSV")
        XCTAssertTrue(csvPlan.diagnostics.contains { $0.reason == .missingTrigger && $0.severity == .skipped })
    }

    // MARK: - Merge Deduplication for Triggerless Search Only Snippets

    func testMergeImportDeduplicatesTriggerlessSearchOnlySnippetsOnRepeatImport() throws {
        let dir = try makeTempDir("merge-dedupe")
        let storeURL = dir.appendingPathComponent("library.json")
        let store = SnippetStore(fileURL: storeURL)

        let firstBatch = [
            SnippetGroup(
                name: "Raycast",
                snippets: [
                    SnippetModel(
                        title: "Incident Template",
                        triggerKeyword: "",
                        replacementText: "Impact:\nRoot cause:",
                        invocationMode: .searchOnly
                    ),
                    SnippetModel(
                        title: "Postmortem Template",
                        triggerKeyword: "",
                        replacementText: "Timeline:\nAction items:",
                        invocationMode: .searchOnly
                    )
                ]
            )
        ]

        let firstSummary = store.importGroups(firstBatch, mode: .merge)
        XCTAssertEqual(firstSummary.snippetsAdded, 2)

        // Repeat import with fresh UUIDs and whitespace/case differences in title must deduplicate.
        let secondBatch = [
            SnippetGroup(
                name: "Raycast",
                snippets: [
                    SnippetModel(
                        title: "  incident template  ",
                        triggerKeyword: "",
                        replacementText: "Impact:\nRoot cause:",
                        invocationMode: .searchOnly
                    ),
                    SnippetModel(
                        title: "Postmortem Template",
                        triggerKeyword: "",
                        replacementText: "Timeline:\nAction items:",
                        invocationMode: .searchOnly
                    )
                ]
            )
        ]

        let secondSummary = store.importGroups(secondBatch, mode: .merge)
        XCTAssertEqual(secondSummary.snippetsAdded, 0)
        let loaded = store.loadGroups().first { $0.name == "Raycast" }
        XCTAssertEqual(loaded?.snippets.count, 2)
    }
}
