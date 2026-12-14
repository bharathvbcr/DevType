import Compression
import Foundation
import XCTest
@testable import ExpanderEngine

final class UnifiedImportersTests: XCTestCase {

    // MARK: - Helpers

    private func makeTempDir(_ label: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-unified-import-\(label)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func removeTempDir(_ dir: URL) {
        try? FileManager.default.removeItem(at: dir)
    }

    /// Builds a valid ZIP archive in memory (stored or raw-deflated) for testing `AlfredImporter`.
    private func buildZipArchive(
        entries: [(name: String, data: Data, compress: Bool)]
    ) throws -> Data {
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
            let method: UInt16
            let payload: Data

            if entry.compress && !entry.data.isEmpty {
                method = 8
                payload = try rawDeflate(entry.data)
            } else {
                method = 0
                payload = entry.data
            }

            let localHeaderOffset = UInt32(archive.count)

            // Local File Header
            appendUInt32(0x0403_4b50, to: &archive)
            appendUInt16(20, to: &archive) // version needed
            appendUInt16(0, to: &archive)  // flags
            appendUInt16(method, to: &archive)
            appendUInt16(0, to: &archive)  // mod time
            appendUInt16(0, to: &archive)  // mod date
            appendUInt32(crc, to: &archive)
            appendUInt32(UInt32(payload.count), to: &archive)
            appendUInt32(UInt32(entry.data.count), to: &archive)
            appendUInt16(UInt16(nameData.count), to: &archive)
            appendUInt16(0, to: &archive)  // extra length
            archive.append(nameData)
            archive.append(payload)

            // Central Directory Header
            appendUInt32(0x0201_4b50, to: &centralDirectory)
            appendUInt16(20, to: &centralDirectory) // version made by
            appendUInt16(20, to: &centralDirectory) // version needed
            appendUInt16(0, to: &centralDirectory)  // flags
            appendUInt16(method, to: &centralDirectory)
            appendUInt16(0, to: &centralDirectory)  // mod time
            appendUInt16(0, to: &centralDirectory)  // mod date
            appendUInt32(crc, to: &centralDirectory)
            appendUInt32(UInt32(payload.count), to: &centralDirectory)
            appendUInt32(UInt32(entry.data.count), to: &centralDirectory)
            appendUInt16(UInt16(nameData.count), to: &centralDirectory)
            appendUInt16(0, to: &centralDirectory)  // extra length
            appendUInt16(0, to: &centralDirectory)  // comment length
            appendUInt16(0, to: &centralDirectory)  // disk start
            appendUInt16(0, to: &centralDirectory)  // internal attrs
            appendUInt32(0, to: &centralDirectory)  // external attrs
            appendUInt32(localHeaderOffset, to: &centralDirectory)
            centralDirectory.append(nameData)
        }

        let cdOffset = UInt32(archive.count)
        let cdSize = UInt32(centralDirectory.count)
        archive.append(centralDirectory)

        // End of Central Directory Record
        appendUInt32(0x0605_4b50, to: &archive)
        appendUInt16(0, to: &archive) // disk number
        appendUInt16(0, to: &archive) // cd start disk
        appendUInt16(UInt16(entries.count), to: &archive)
        appendUInt16(UInt16(entries.count), to: &archive)
        appendUInt32(cdSize, to: &archive)
        appendUInt32(cdOffset, to: &archive)
        appendUInt16(0, to: &archive) // comment length

        return archive
    }

    private func rawDeflate(_ input: Data) throws -> Data {
        let capacity = max(input.count + 64, 256)
        let dst = UnsafeMutablePointer<UInt8>.allocate(capacity: capacity)
        defer { dst.deallocate() }

        let written: Int = input.withUnsafeBytes { rawBuffer in
            guard let src = rawBuffer.bindMemory(to: UInt8.self).baseAddress else { return 0 }
            return compression_encode_buffer(dst, capacity, src, input.count, nil, COMPRESSION_ZLIB)
        }
        XCTAssertGreaterThan(written, 0, "Failed to deflate test fixture")
        return Data(bytes: dst, count: written)
    }

    // MARK: - Detection

    func testDetectKindClassifiesDevTypeJSONRaycastJSONCSVAndAlfred() throws {
        let dir = try makeTempDir("detect")
        defer { removeTempDir(dir) }

        let devTypeURL = dir.appendingPathComponent("library.json")
        let doc = SnippetDocument(groups: [
            SnippetGroup(name: "General", snippets: [
                SnippetModel(title: "Hi", triggerKeyword: ";hi", replacementText: "Hello")
            ])
        ])
        try JSONEncoder().encode(doc).write(to: devTypeURL)
        XCTAssertEqual(SnippetImporter.detectKind(at: devTypeURL), .devTypeJSON)

        let raycastURL = dir.appendingPathComponent("raycast.json")
        try #"[{"name":"Standup","text":"Hello {cursor}","keyword":":standup"}]"#
            .write(to: raycastURL, atomically: true, encoding: .utf8)
        XCTAssertEqual(SnippetImporter.detectKind(at: raycastURL), .raycastJSON)

        let unknownJSONURL = dir.appendingPathComponent("package.json")
        try #"{"name":"unrelated","version":"1.0.0"}"#
            .write(to: unknownJSONURL, atomically: true, encoding: .utf8)
        XCTAssertNil(SnippetImporter.detectKind(at: unknownJSONURL))

        let csvURL = dir.appendingPathComponent("snippets.csv")
        try ";hi,Hello\n".write(to: csvURL, atomically: true, encoding: .utf8)
        XCTAssertEqual(SnippetImporter.detectKind(at: csvURL), .csv)

        let alfredURL = dir.appendingPathComponent("pack.alfredsnippets")
        try Data().write(to: alfredURL)
        XCTAssertEqual(SnippetImporter.detectKind(at: alfredURL), .alfred)
    }

    // MARK: - DevType JSON

    func testDevTypeJSONRoundTripPreservesMetadataAndMergesSafely() throws {
        let dir = try makeTempDir("devtype-roundtrip")
        defer { removeTempDir(dir) }

        let exportedGroup = SnippetGroup(
            name: "Engineering",
            enabled: true,
            symbol: "terminal.fill",
            colorHex: "#DC2626",
            includeApps: ["com.apple.Terminal"],
            excludeApps: ["com.apple.Safari"],
            snippets: [
                SnippetModel(
                    title: "Git Push",
                    label: "Push Lease",
                    triggerKeyword: ":gitp",
                    replacementText: "git push --force-with-lease",
                    isCaseSensitive: true,
                    propagateCase: false,
                    requireWordBoundary: false,
                    isPlainText: true,
                    enabled: true,
                    tags: ["git", "cli"],
                    includeApps: ["com.microsoft.VSCode"],
                    excludeApps: ["com.apple.Notes"]
                )
            ]
        )

        let exportURL = dir.appendingPathComponent("devtype-export.json")
        try SnippetStore.exportLibraryData(groups: [exportedGroup]).write(to: exportURL)

        let plan = try SnippetImporter.prepareImport(from: exportURL)
        XCTAssertEqual(plan.kind, .devTypeJSON)
        XCTAssertEqual(plan.snippetCount, 1)
        XCTAssertTrue(plan.notes.isEmpty)

        let importedGroup = try XCTUnwrap(plan.groups.first)
        XCTAssertEqual(importedGroup.name, "Engineering")
        XCTAssertEqual(importedGroup.includeApps, ["com.apple.Terminal"])
        XCTAssertEqual(importedGroup.excludeApps, ["com.apple.Safari"])
        let importedSnippet = try XCTUnwrap(importedGroup.snippets.first)
        XCTAssertEqual(importedSnippet.triggerKeyword, ":gitp")
        XCTAssertEqual(importedSnippet.replacementText, "git push --force-with-lease")
        XCTAssertTrue(importedSnippet.isCaseSensitive)
        XCTAssertFalse(importedSnippet.requireWordBoundary)
        XCTAssertEqual(importedSnippet.tags, ["git", "cli"])
        XCTAssertEqual(importedSnippet.includeApps, ["com.microsoft.VSCode"])
        XCTAssertEqual(importedSnippet.excludeApps, ["com.apple.Notes"])

        // Commit into a store that already has an unrelated local group.
        let store = SnippetStore(fileURL: dir.appendingPathComponent("store.json"))
        let localGroup = SnippetGroup(name: "Personal", snippets: [
            SnippetModel(title: "Home", triggerKeyword: ";home", replacementText: "123 Main St")
        ])
        XCTAssertEqual(store.saveGroups([localGroup]), .saved)

        let (_, summary) = store.commitImport(plan, mode: .merge)
        XCTAssertEqual(summary.outcome, .saved)
        let groupsAfter = store.loadGroups()
        XCTAssertEqual(groupsAfter.count, 2)
        XCTAssertNotNil(groupsAfter.first { $0.name == "Personal" })
        XCTAssertNotNil(groupsAfter.first { $0.name == "Engineering" })
    }

    func testDevTypeJSONStripsSecretsAndClearsExternalImages() throws {
        let dir = try makeTempDir("devtype-sanitize")
        defer { removeTempDir(dir) }

        let safeText = SnippetModel(title: "Safe", triggerKeyword: ";safe", replacementText: "Hello")
        let textWithExternalImage = SnippetModel(
            title: "Mixed",
            triggerKeyword: ";mixed",
            replacementText: "Keep text",
            imagePath: "/etc/passwd"
        )
        let imageOnly = SnippetModel(
            title: "ImageOnly",
            triggerKeyword: ";img",
            replacementText: "",
            imagePath: "../../secret.png"
        )
        let secret = SecretModel(title: "API Key")

        let doc = SnippetDocument(
            groups: [SnippetGroup(name: "Imported", snippets: [safeText, textWithExternalImage, imageOnly])],
            secrets: [secret]
        )
        let url = dir.appendingPathComponent("external.json")
        try JSONEncoder().encode(doc).write(to: url)

        let result = try SnippetImporter.importFrom(url)
        XCTAssertEqual(result.kind, .devTypeJSON)
        XCTAssertEqual(result.snippetCount, 2)
        XCTAssertTrue(result.notes.contains(.secretSnippetSkipped(1)))
        XCTAssertTrue(result.notes.contains(.externalImageCleared(2)))

        let snippets = result.groups.flatMap(\.snippets)
        XCTAssertTrue(snippets.allSatisfy { !$0.isSecret && $0.imagePath.isEmpty })
        XCTAssertNil(snippets.first { $0.triggerKeyword == ";img" })
        XCTAssertEqual(snippets.first { $0.triggerKeyword == ";mixed" }?.replacementText, "Keep text")
    }

    func testDevTypeJSONRejectsNewerSchemaVersion() throws {
        let dir = try makeTempDir("devtype-schema")
        defer { removeTempDir(dir) }

        let futureJSON = """
        {
          "schemaVersion": \(SnippetDocument.currentSchemaVersion + 1),
          "groups": []
        }
        """
        let url = dir.appendingPathComponent("future.json")
        try futureJSON.write(to: url, atomically: true, encoding: .utf8)

        XCTAssertThrowsError(try SnippetImporter.prepareImport(from: url)) { error in
            guard case SnippetImporter.ImportError.unsupportedSchemaVersion(let version) = error else {
                return XCTFail("Expected unsupportedSchemaVersion, got \(error)")
            }
            XCTAssertEqual(version, SnippetDocument.currentSchemaVersion + 1)
        }
    }

    func testDevTypeJSONImportsLegacyBareArray() throws {
        let dir = try makeTempDir("devtype-legacy")
        defer { removeTempDir(dir) }

        let legacy = [SnippetModel(title: "Legacy", triggerKeyword: ";old", replacementText: "Legacy body")]
        let url = dir.appendingPathComponent("legacy.json")
        try JSONEncoder().encode(legacy).write(to: url)

        XCTAssertEqual(SnippetImporter.detectKind(at: url), .devTypeJSON)
        let result = try SnippetImporter.importFrom(url)
        XCTAssertEqual(result.snippetCount, 1)
        XCTAssertEqual(result.groups.first?.snippets.first?.triggerKeyword, ";old")
    }

    // MARK: - Raycast JSON

    func testRaycastJSONAdaptsMacrosSkipsEmptyKeywordsAndRecordsDynamicPlaceholders() throws {
        let dir = try makeTempDir("raycast")
        defer { removeTempDir(dir) }

        let payload = """
        [
          {
            "name": "Daily Standup",
            "text": "Clipboard: {clipboard}\\nNotes: {cursor}",
            "keyword": ":standup"
          },
          {
            "name": "Tomorrow Note",
            "text": "Due {date +1d} — {argument name=\\"owner\\"}",
            "keyword": ":due"
          },
          {
            "name": "Selection Helper",
            "text": "Wrap {selection}",
            "keyword": ":sel"
          },
          {
            "name": "Code Block",
            "text": "func run() { return 1 }",
            "keyword": ":code"
          },
          {
            "name": "No Keyword",
            "text": "Should be skipped",
            "keyword": ""
          }
        ]
        """
        let url = dir.appendingPathComponent("Raycast.json")
        try payload.write(to: url, atomically: true, encoding: .utf8)

        let plan = try SnippetImporter.prepareImport(from: url)
        XCTAssertEqual(plan.kind, .raycastJSON)
        XCTAssertEqual(plan.snippetCount, 4)
        XCTAssertEqual(plan.groups.first?.name, "Raycast")
        XCTAssertTrue(plan.notes.contains(.dynamicPlaceholderNotAdapted(1)))
        XCTAssertTrue(plan.notes.contains(.missingAbbreviationSkipped(1)))
        XCTAssertTrue(plan.diagnostics.contains { $0.trigger == ":sel" && $0.reason == .unsupportedPlaceholder })

        let snippets = plan.groups.flatMap(\.snippets)
        let standup = try XCTUnwrap(snippets.first { $0.triggerKeyword == ":standup" })
        XCTAssertEqual(standup.replacementText, "Clipboard: {{clipboard}}\nNotes: {{cursor}}")
        let due = try XCTUnwrap(snippets.first { $0.triggerKeyword == ":due" })
        XCTAssertEqual(due.replacementText, "Due {{date:+1d}} — %filltext:name=owner%")
        let code = try XCTUnwrap(snippets.first { $0.triggerKeyword == ":code" })
        XCTAssertEqual(code.replacementText, "func run() { return 1 }")
    }

    // MARK: - CSV

    func testDevTypeCSVRoundTripUnescapesFormulaGuardsAndMultilineFields() throws {
        let dir = try makeTempDir("csv-roundtrip")
        defer { removeTempDir(dir) }

        let original = SnippetGroup(
            name: "Ops",
            snippets: [
                SnippetModel(
                    title: "=Formula Title",
                    label: "+Label",
                    triggerKeyword: "-dash",
                    replacementText: "Line 1, \"quoted\"\n-Line 2",
                    isCaseSensitive: true,
                    requireWordBoundary: false,
                    isPlainText: true,
                    enabled: false,
                    tags: ["ops", "runbook"],
                    includeApps: ["com.apple.Terminal"],
                    excludeApps: ["com.apple.Safari"]
                )
            ]
        )

        let csvText = SnippetExporter.csv(from: [original], options: .init(includeDisabled: true))
        let url = dir.appendingPathComponent("export.csv")
        try csvText.write(to: url, atomically: true, encoding: .utf8)

        let result = try SnippetImporter.importFrom(url)
        XCTAssertEqual(result.kind, .csv)
        XCTAssertEqual(result.snippetCount, 1)

        let snippet = try XCTUnwrap(result.groups.first?.snippets.first)
        XCTAssertEqual(result.groups.first?.name, "Ops")
        XCTAssertEqual(snippet.title, "=Formula Title")
        XCTAssertEqual(snippet.label, "+Label")
        XCTAssertEqual(snippet.triggerKeyword, "-dash")
        XCTAssertEqual(snippet.replacementText, "Line 1, \"quoted\"\n-Line 2")
        XCTAssertTrue(snippet.isCaseSensitive)
        XCTAssertFalse(snippet.requireWordBoundary)
        XCTAssertFalse(snippet.enabled)
        XCTAssertEqual(snippet.tags, ["ops", "runbook"])
        XCTAssertEqual(snippet.includeApps, ["com.apple.Terminal"])
        XCTAssertEqual(snippet.excludeApps, ["com.apple.Safari"])
    }

    func testTextExpanderHeaderlessAndGenericCSVImport() throws {
        let dir = try makeTempDir("csv-te-generic")
        defer { removeTempDir(dir) }

        // TextExpander 6+ headerless 3-column CSV with multiline & doubled quotes
        let teCSV = """
        ;sig,"Best regards,\n""Team DevType""\",Work Signature\r
        ;addr,"123 Main St, Suite 4",Office\r
        """
        let teURL = dir.appendingPathComponent("TextExpander.csv")
        try teCSV.write(to: teURL, atomically: true, encoding: .utf8)

        let teResult = try SnippetImporter.importFrom(teURL)
        XCTAssertEqual(teResult.kind, .csv)
        XCTAssertEqual(teResult.snippetCount, 2)
        XCTAssertEqual(teResult.groups.first?.name, "TextExpander")
        XCTAssertEqual(teResult.groups.first?.snippets[0].triggerKeyword, ";sig")
        XCTAssertEqual(teResult.groups.first?.snippets[0].replacementText, "Best regards,\n\"Team DevType\"")
        XCTAssertEqual(teResult.groups.first?.snippets[0].label, "Work Signature")

        // Generic headered CSV
        let genericCSV = """
        keyword,snippet,name,group
        :gm,Good morning!,Greeting,Daily
        :brb,Be right back,Away,Chat
        """
        let genericURL = dir.appendingPathComponent("generic.csv")
        try genericCSV.write(to: genericURL, atomically: true, encoding: .utf8)

        let genericResult = try SnippetImporter.importFrom(genericURL)
        XCTAssertEqual(genericResult.snippetCount, 2)
        XCTAssertEqual(genericResult.groups.map(\.name), ["Daily", "Chat"])
    }

    func testCSVRejectsUnclosedQuotes() throws {
        let dir = try makeTempDir("csv-malformed")
        defer { removeTempDir(dir) }

        let url = dir.appendingPathComponent("broken.csv")
        try ";sig,\"unterminated quote\n".write(to: url, atomically: true, encoding: .utf8)

        XCTAssertThrowsError(try SnippetImporter.prepareImport(from: url)) { error in
            guard case SnippetImporter.ImportError.malformedSource = error else {
                return XCTFail("Expected malformedSource, got \(error)")
            }
        }
    }

    // MARK: - Alfred .alfredsnippets

    func testAlfredArchiveImportsDeflatedAndStoredEntriesWithPlistPrefixSuffix() throws {
        let dir = try makeTempDir("alfred")
        defer { removeTempDir(dir) }

        let plist: [String: Any] = [
            "snippetkeywordprefix": "!",
            "snippetkeywordsuffix": ";"
        ]
        let plistData = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)

        let snippet1 = Data("""
        {
          "alfredsnippet": {
            "snippet": "Hello {clipboard}, {cursor}",
            "dontautoexpand": false,
            "uid": "1",
            "name": "Greeting",
            "keyword": "hi"
          }
        }
        """.utf8)
        let snippet2 = Data("""
        {
          "alfredsnippet": {
            "snippet": "Today is {date:short} ({selection})",
            "dontautoexpand": true,
            "uid": "2",
            "name": "Date Note",
            "keyword": "today"
          }
        }
        """.utf8)

        let zipData = try buildZipArchive(entries: [
            (name: "info.plist", data: plistData, compress: false),
            (name: "Greeting [1].json", data: snippet1, compress: true),
            (name: "Date [2].json", data: snippet2, compress: false)
        ])

        let url = dir.appendingPathComponent("WorkSnippets.alfredsnippets")
        try zipData.write(to: url)

        let plan = try SnippetImporter.prepareImport(from: url)
        XCTAssertEqual(plan.kind, .alfred)
        XCTAssertEqual(plan.snippetCount, 2)
        XCTAssertEqual(plan.groups.first?.name, "WorkSnippets")
        XCTAssertTrue(plan.notes.contains(.dynamicPlaceholderNotAdapted(1)))
        XCTAssertTrue(plan.diagnostics.contains { $0.trigger == "!today;" && $0.reason == .unsupportedPlaceholder })

        let snippets = plan.groups.flatMap(\.snippets)
        let greeting = try XCTUnwrap(snippets.first { $0.title == "Greeting" })
        XCTAssertEqual(greeting.triggerKeyword, "!hi;")
        XCTAssertEqual(greeting.replacementText, "Hello {{clipboard}}, {{cursor}}")
        XCTAssertTrue(greeting.enabled)

        let dateNote = try XCTUnwrap(snippets.first { $0.title == "Date Note" })
        XCTAssertEqual(dateNote.triggerKeyword, "!today;")
        XCTAssertEqual(dateNote.replacementText, "Today is {{date:short}} ({selection})")
        XCTAssertFalse(dateNote.enabled)
    }

    func testAlfredArchiveRejectsPathTraversalEntries() throws {
        let dir = try makeTempDir("alfred-traversal")
        defer { removeTempDir(dir) }

        let malicious = Data("{}".utf8)
        let zipData = try buildZipArchive(entries: [
            (name: "../escape.json", data: malicious, compress: false)
        ])
        let url = dir.appendingPathComponent("evil.alfredsnippets")
        try zipData.write(to: url)

        XCTAssertThrowsError(try SnippetImporter.prepareImport(from: url)) { error in
            XCTAssertEqual(error as? SnippetImporter.ImportError, .unsafeArchiveEntry)
        }
    }

    func testAlfredArchiveEnforcesResourceBudgetOnZipBombAndEntryCount() throws {
        let dir = try makeTempDir("alfred-limits")
        defer { removeTempDir(dir) }

        // Zip bomb: 128 KB of zeroes deflates to < 300 bytes, exceeding a 16 KB byte budget.
        let bombPayload = Data(repeating: 0x41, count: 128 * 1024)
        let bombZip = try buildZipArchive(entries: [
            (name: "bomb.json", data: bombPayload, compress: true)
        ])
        let bombURL = dir.appendingPathComponent("bomb.alfredsnippets")
        try bombZip.write(to: bombURL)

        let tightByteLimits = SnippetImporter.ResourceLimits(
            maxFileCount: 100,
            maxAggregateBytes: 16 * 1024,
            maxSnippetCount: 100
        )
        XCTAssertThrowsError(try SnippetImporter.prepareImport(from: bombURL, limits: tightByteLimits)) { error in
            XCTAssertEqual(error as? SnippetImporter.ImportError, .resourceLimitExceeded(.aggregateBytes))
        }

        // Entry-count limit
        let manyEntries = (0..<5).map { idx in
            (name: "entry_\(idx).json", data: Data("{}".utf8), compress: false)
        }
        let manyZip = try buildZipArchive(entries: manyEntries)
        let manyURL = dir.appendingPathComponent("many.alfredsnippets")
        try manyZip.write(to: manyURL)

        let tightFileLimits = SnippetImporter.ResourceLimits(
            maxFileCount: 3,
            maxAggregateBytes: 1024 * 1024,
            maxSnippetCount: 100
        )
        XCTAssertThrowsError(try SnippetImporter.prepareImport(from: manyURL, limits: tightFileLimits)) { error in
            XCTAssertEqual(error as? SnippetImporter.ImportError, .resourceLimitExceeded(.fileCount))
        }
    }
}
