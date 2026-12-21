import Foundation
import XCTest
@testable import ExpanderEngine

final class SearchOnlySnippetTests: XCTestCase {

    private func makeTempDir(_ prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-search-only-\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeZip(entries: [(name: String, data: Data)]) -> Data {
        var data = Data()
        var centralDirectory = Data()
        var offset: UInt32 = 0

        func appendUInt16(_ value: UInt16, to target: inout Data) {
            var le = value.littleEndian
            withUnsafeBytes(of: &le) { target.append(contentsOf: $0) }
        }
        func appendUInt32(_ value: UInt32, to target: inout Data) {
            var le = value.littleEndian
            withUnsafeBytes(of: &le) { target.append(contentsOf: $0) }
        }
        func crc32(_ bytes: Data) -> UInt32 {
            var crc: UInt32 = 0xFFFFFFFF
            for byte in bytes {
                crc ^= UInt32(byte)
                for _ in 0..<8 {
                    let mask = (crc & 1) != 0 ? UInt32(0xEDB88320) : 0
                    crc = (crc >> 1) ^ mask
                }
            }
            return ~crc
        }

        for entry in entries {
            let nameData = Data(entry.name.utf8)
            let checksum = crc32(entry.data)
            let size = UInt32(entry.data.count)

            appendUInt32(0x04034B50, to: &data)
            appendUInt16(20, to: &data)
            appendUInt16(0, to: &data)
            appendUInt16(0, to: &data)
            appendUInt16(0, to: &data)
            appendUInt16(0, to: &data)
            appendUInt32(checksum, to: &data)
            appendUInt32(size, to: &data)
            appendUInt32(size, to: &data)
            appendUInt16(UInt16(nameData.count), to: &data)
            appendUInt16(0, to: &data)
            data.append(nameData)
            data.append(entry.data)

            appendUInt32(0x02014B50, to: &centralDirectory)
            appendUInt16(20, to: &centralDirectory)
            appendUInt16(20, to: &centralDirectory)
            appendUInt16(0, to: &centralDirectory)
            appendUInt16(0, to: &centralDirectory)
            appendUInt16(0, to: &centralDirectory)
            appendUInt16(0, to: &centralDirectory)
            appendUInt32(checksum, to: &centralDirectory)
            appendUInt32(size, to: &centralDirectory)
            appendUInt32(size, to: &centralDirectory)
            appendUInt16(UInt16(nameData.count), to: &centralDirectory)
            appendUInt16(0, to: &centralDirectory)
            appendUInt16(0, to: &centralDirectory)
            appendUInt16(0, to: &centralDirectory)
            appendUInt16(0, to: &centralDirectory)
            appendUInt32(0, to: &centralDirectory)
            appendUInt32(offset, to: &centralDirectory)
            centralDirectory.append(nameData)

            offset = UInt32(data.count)
        }

        let cdOffset = UInt32(data.count)
        let cdSize = UInt32(centralDirectory.count)
        data.append(centralDirectory)

        appendUInt32(0x06054B50, to: &data)
        appendUInt16(0, to: &data)
        appendUInt16(0, to: &data)
        appendUInt16(UInt16(entries.count), to: &data)
        appendUInt16(UInt16(entries.count), to: &data)
        appendUInt32(cdSize, to: &data)
        appendUInt32(cdOffset, to: &data)
        appendUInt16(0, to: &data)
        return data
    }

    // MARK: - Command Palette & Matcher Guardrails

    func testCommandPaletteSurfacesTriggerlessSnippetsForEmptyAndTextQueries() {
        let searchOnly = SnippetModel(
            title: "Release Checklist",
            triggerKeyword: "",
            replacementText: "1. Tag release\n2. Publish notes",
            tags: ["ops"]
        )
        let disabled = SnippetModel(
            title: "Disabled Checklist",
            triggerKeyword: "",
            replacementText: "Should not appear",
            enabled: false
        )
        let groups = [SnippetGroup(name: "Templates", snippets: [searchOnly, disabled])]

        let emptyRows = CommandPaletteCatalog.buildRows(query: "", groups: groups, commandLimit: 0)
        let emptyIDs = emptyRows.compactMap { row -> UUID? in
            if case .snippet(let hit) = row { return hit.snippet.id }
            return nil
        }
        XCTAssertEqual(emptyIDs, [searchOnly.id])

        let titleRows = CommandPaletteCatalog.buildRows(query: "Checklist", groups: groups, commandLimit: 0)
        let titleIDs = titleRows.compactMap { row -> UUID? in
            if case .snippet(let hit) = row { return hit.snippet.id }
            return nil
        }
        XCTAssertEqual(titleIDs, [searchOnly.id])

        let tagRows = CommandPaletteCatalog.buildRows(query: "ops", groups: groups, commandLimit: 0)
        let tagIDs = tagRows.compactMap { row -> UUID? in
            if case .snippet(let hit) = row { return hit.snippet.id }
            return nil
        }
        XCTAssertEqual(tagIDs, [searchOnly.id])
    }

    func testTriggerlessSnippetNeverExpandsEvenInsideGroupWithAffixes() {
        let searchOnly = SnippetModel(
            title: "Search Only",
            triggerKeyword: "",
            replacementText: "Should never expand",
            requireWordBoundary: false
        )
        let group = SnippetGroup(
            name: "Affixed",
            snippets: [searchOnly],
            triggerPrefix: ";",
            triggerSuffix: "!"
        )
        let tree = SnippetGroupTree(groups: [group])
        XCTAssertEqual(tree.effectiveTrigger(for: searchOnly, in: group.id), "")

        let matcher = AbbreviationMatcher(snippets: [searchOnly])
        XCTAssertNil(matcher.match(buffer: ";!"))
        XCTAssertNil(matcher.match(buffer: "hello "))
    }

    // MARK: - Six Importers + Fallback Titles + Idempotent Merge

    func testAllSixImportersPreserveTriggerlessSnippetsDeriveFallbackTitlesAndDeduplicateOnMerge() throws {
        let dir = try makeTempDir("all-six")
        defer { try? FileManager.default.removeItem(at: dir) }

        // 1. Raycast JSON
        let raycastURL = dir.appendingPathComponent("raycast.json")
        try """
        [
          { "name": "Standup", "text": "Yesterday / Today / Blockers", "keyword": "" },
          { "name": "", "text": "Fallback Raycast Title\\nSecond line", "keyword": "" },
          { "name": "Empty", "text": "", "keyword": "" }
        ]
        """.write(to: raycastURL, atomically: true, encoding: .utf8)
        let raycastPlan = try SnippetImporter.prepareImport(from: raycastURL)
        XCTAssertEqual(raycastPlan.snippetCount, 2)
        XCTAssertEqual(raycastPlan.groups.flatMap(\.snippets).map(\.triggerKeyword), ["", ""])
        XCTAssertEqual(raycastPlan.groups.flatMap(\.snippets).map(\.title), ["Standup", "Fallback Raycast Title"])
        XCTAssertTrue(raycastPlan.diagnostics.contains { $0.reason == .missingTrigger && $0.title == "Empty" })

        // 2. Alfred (.alfredsnippets)
        let alfredZip = makeZip(entries: [
            (
                name: "s1.json",
                data: Data(#"{"alfredsnippet":{"snippet":"Alfred search template","uid":"1","name":"Alfred Template","keyword":""}}"#.utf8)
            ),
            (
                name: "s2.json",
                data: Data(#"{"alfredsnippet":{"snippet":"Fallback Alfred Title","uid":"2","name":"","keyword":""}}"#.utf8)
            ),
            (
                name: "s3.json",
                data: Data(#"{"alfredsnippet":{"snippet":"","uid":"3","name":"Empty","keyword":""}}"#.utf8)
            )
        ])
        let alfredURL = dir.appendingPathComponent("sample.alfredsnippets")
        try alfredZip.write(to: alfredURL)
        let alfredPlan = try SnippetImporter.prepareImport(from: alfredURL)
        XCTAssertEqual(alfredPlan.snippetCount, 2)
        XCTAssertEqual(Set(alfredPlan.groups.flatMap(\.snippets).map(\.title)), Set(["Alfred Template", "Fallback Alfred Title"]))
        XCTAssertTrue(alfredPlan.diagnostics.contains { $0.reason == .missingTrigger && $0.title == "Empty" })

        // 3. TextExpander (.textexpandersettings)
        let teDir = dir.appendingPathComponent("Sample.textexpandersettings", isDirectory: true)
        try FileManager.default.createDirectory(at: teDir, withIntermediateDirectories: true)
        let tePlist: [String: Any] = [
            "uuidString": UUID().uuidString,
            "name": "TE Templates",
            "snippetPlists": [
                ["uuidString": UUID().uuidString, "abbreviation": "", "plainText": "Fallback TE Title", "label": "", "snippetType": 0, "abbreviationMode": 0],
                ["uuidString": UUID().uuidString, "abbreviation": "", "plainText": "", "label": "Blank TE", "snippetType": 0, "abbreviationMode": 0]
            ]
        ]
        try PropertyListSerialization.data(fromPropertyList: tePlist, format: .xml, options: 0)
            .write(to: teDir.appendingPathComponent("group_1.xml"))
        let tePlan = try SnippetImporter.prepareImport(from: teDir)
        XCTAssertEqual(tePlan.snippetCount, 1)
        XCTAssertEqual(tePlan.groups.flatMap(\.snippets).first?.triggerKeyword, "")
        XCTAssertEqual(tePlan.groups.flatMap(\.snippets).first?.title, "Fallback TE Title")
        XCTAssertTrue(tePlan.diagnostics.contains { $0.reason == .missingTrigger && $0.title == "Blank TE" })

        // 4. Typinator (.tyset)
        let typURL = dir.appendingPathComponent("Templates.tyset")
        let typPlist: [String: Any] = [
            "name": "Typinator Templates",
            "items": [
                ["abbreviation": "", "expansion": "Fallback Typinator Title", "description": ""],
                ["abbreviation": "", "expansion": "", "description": "Blank Typ"]
            ]
        ]
        try PropertyListSerialization.data(fromPropertyList: typPlist, format: .xml, options: 0).write(to: typURL)
        let typPlan = try SnippetImporter.prepareImport(from: typURL)
        XCTAssertEqual(typPlan.snippetCount, 1)
        XCTAssertEqual(typPlan.groups.flatMap(\.snippets).first?.triggerKeyword, "")
        XCTAssertEqual(typPlan.groups.flatMap(\.snippets).first?.title, "Fallback Typinator Title")
        XCTAssertTrue(typPlan.diagnostics.contains { $0.reason == .missingTrigger && $0.title == "Blank Typ" })

        // 5. Espanso (.yml)
        let espansoURL = dir.appendingPathComponent("espanso.yml")
        try """
        matches:
          - replace: "Fallback Espanso Title"
          - regex: ""
            label: "Empty Regex Fallback"
            replace: "Regex-empty search body"
          - trigger: ""
            label: "Blank Espanso"
            replace: ""
        """.write(to: espansoURL, atomically: true, encoding: .utf8)
        let espansoPlan = try SnippetImporter.prepareImport(from: espansoURL)
        XCTAssertEqual(espansoPlan.snippetCount, 2)
        let espansoSnippets = espansoPlan.groups.flatMap(\.snippets)
        XCTAssertEqual(espansoSnippets.map(\.triggerKeyword), ["", ""])
        XCTAssertEqual(espansoSnippets.map(\.isRegexTrigger), [false, false])
        XCTAssertEqual(Set(espansoSnippets.map(\.title)), Set(["Fallback Espanso Title", "Empty Regex Fallback"]))
        XCTAssertTrue(espansoPlan.diagnostics.contains { $0.reason == .missingTrigger && $0.title == "Blank Espanso" })

        // 6. CSV
        let csvURL = dir.appendingPathComponent("templates.csv")
        try """
        keyword,snippet,name,group
        ,Fallback CSV Title,,Daily
        ,,Blank CSV,Daily
        """.write(to: csvURL, atomically: true, encoding: .utf8)
        let csvPlan = try SnippetImporter.prepareImport(from: csvURL)
        XCTAssertEqual(csvPlan.snippetCount, 1)
        XCTAssertEqual(csvPlan.groups.flatMap(\.snippets).first?.triggerKeyword, "")
        XCTAssertEqual(csvPlan.groups.flatMap(\.snippets).first?.title, "Fallback CSV Title")
        XCTAssertTrue(csvPlan.diagnostics.contains { $0.reason == .missingTrigger && $0.title == "Blank CSV" })

        // Merge idempotency: re-importing the same triggerless groups does not duplicate entries.
        let store = SnippetStore(fileURL: dir.appendingPathComponent("snippets.json"))
        // A new store seeds starter snippets; count only what the import adds.
        let seededCount = store.loadSnippets().count
        let firstMerge = store.importGroups(raycastPlan.groups, mode: .merge)
        XCTAssertEqual(firstMerge.snippetsAdded, 2)
        XCTAssertEqual(store.loadSnippets().count, seededCount + 2)

        let secondMerge = store.importGroups(raycastPlan.groups, mode: .merge)
        XCTAssertEqual(secondMerge.snippetsAdded, 0)
        XCTAssertEqual(secondMerge.snippetsUnchanged, 2)
        XCTAssertEqual(store.loadSnippets().count, seededCount + 2)
    }
}
