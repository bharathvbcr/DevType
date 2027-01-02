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
            appendUInt32(0x04034B50, to: &archive)
            appendUInt16(20, to: &archive) // version needed
            appendUInt16(0, to: &archive) // flags
            appendUInt16(method, to: &archive)
            appendUInt16(0, to: &archive) // mod time
            appendUInt16(0, to: &archive) // mod date
            appendUInt32(crc, to: &archive)
            appendUInt32(UInt32(payload.count), to: &archive)
            appendUInt32(UInt32(entry.data.count), to: &archive)
            appendUInt16(UInt16(nameData.count), to: &archive)
            appendUInt16(0, to: &archive) // extra length
            archive.append(nameData)
            archive.append(payload)

            // Central Directory Header
            appendUInt32(0x02014B50, to: &centralDirectory)
            appendUInt16(20, to: &centralDirectory) // version made by
            appendUInt16(20, to: &centralDirectory) // version needed
            appendUInt16(0, to: &centralDirectory) // flags
            appendUInt16(method, to: &centralDirectory)
            appendUInt16(0, to: &centralDirectory) // mod time
            appendUInt16(0, to: &centralDirectory) // mod date
            appendUInt32(crc, to: &centralDirectory)
            appendUInt32(UInt32(payload.count), to: &centralDirectory)
            appendUInt32(UInt32(entry.data.count), to: &centralDirectory)
            appendUInt16(UInt16(nameData.count), to: &centralDirectory)
            appendUInt16(0, to: &centralDirectory) // extra length
            appendUInt16(0, to: &centralDirectory) // comment length
            appendUInt16(0, to: &centralDirectory) // disk start
            appendUInt16(0, to: &centralDirectory) // internal attrs
            appendUInt32(0, to: &centralDirectory) // external attrs
            appendUInt32(localHeaderOffset, to: &centralDirectory)
            centralDirectory.append(nameData)
        }

        let cdOffset = UInt32(archive.count)
        let cdSize = UInt32(centralDirectory.count)
        archive.append(centralDirectory)

        // End of Central Directory Record
        appendUInt32(0x06054B50, to: &archive)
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

        XCTAssertEqual(result.diagnostics.count, 3)
        XCTAssertTrue(result.diagnostics.contains {
            $0.severity == .skipped
                && $0.reason == .secretSnippetSkipped
                && $0.title == "API Key"
                && $0.trigger.isEmpty
        })
        XCTAssertTrue(result.diagnostics.contains {
            $0.severity == .downgraded
                && $0.reason == .externalImageCleared
                && $0.trigger == ";mixed"
                && $0.title == "Mixed"
                && $0.groupName == "Imported"
        })
        XCTAssertTrue(result.diagnostics.contains {
            $0.severity == .skipped
                && $0.reason == .externalImageCleared
                && $0.trigger == ";img"
                && $0.title == "ImageOnly"
                && $0.groupName == "Imported"
        })
        XCTAssertEqual(
            SnippetImporter.warningNoteItemCount(in: result.notes),
            SnippetImporter.warningNoteDiagnosticCount(in: result.diagnostics)
        )

        let report = SnippetImporter.formatMigrationReport(for: result, loc: LocalizationManager())
        XCTAssertFalse(report.contains("/etc/passwd"))
        XCTAssertFalse(report.contains("secret.png"))
        XCTAssertFalse(report.contains(dir.path))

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
            "name": "Script Helper",
            "text": "Run {applescript}",
            "keyword": ":sel"
          },
          {
            "name": "Code Block",
            "text": "func run() { return 1 }",
            "keyword": ":code"
          },
          {
            "name": "No Keyword",
            "text": "Imported as search only",
            "keyword": ""
          },
          {
            "name": "Empty Entry",
            "text": "",
            "keyword": ""
          }
        ]
        """
        let url = dir.appendingPathComponent("Raycast.json")
        try payload.write(to: url, atomically: true, encoding: .utf8)

        let plan = try SnippetImporter.prepareImport(from: url)
        XCTAssertEqual(plan.kind, .raycastJSON)
        XCTAssertEqual(plan.snippetCount, 5)
        XCTAssertEqual(plan.groups.first?.name, "Raycast")
        XCTAssertTrue(plan.notes.contains(.dynamicPlaceholderNotAdapted(1)))
        XCTAssertTrue(plan.notes.contains(.missingAbbreviationSkipped(1)))
        XCTAssertTrue(plan.diagnostics.contains { $0.trigger == ":sel" && $0.reason == .unsupportedPlaceholder })

        // #282's AST adapter owns placeholder diagnostics: translated placeholders report
        // .placeholderTranslated, and only tokens it cannot map ({applescript}) are downgraded.
        XCTAssertTrue(plan.diagnostics.contains {
            $0.trigger == ":standup"
                && $0.title == "Daily Standup"
                && $0.groupName == "Raycast"
                && $0.severity == .translated
                && $0.reason == .placeholderTranslated
        })
        XCTAssertTrue(plan.diagnostics.contains {
            $0.trigger == ":due"
                && $0.title == "Tomorrow Note"
                && $0.groupName == "Raycast"
                && $0.severity == .translated
                && $0.reason == .placeholderTranslated
        })
        XCTAssertTrue(plan.diagnostics.contains {
            $0.trigger == ":sel"
                && $0.groupName == "Raycast"
                && $0.severity == .downgraded
                && $0.sourceToken == "{applescript}"
        })
        XCTAssertTrue(plan.diagnostics.contains {
            $0.trigger.isEmpty
                && $0.title == "Empty Entry"
                && $0.groupName == "Raycast"
                && $0.severity == .skipped
                && $0.reason == .missingTrigger
        })
        XCTAssertEqual(
            SnippetImporter.warningNoteItemCount(in: plan.notes),
            SnippetImporter.warningNoteDiagnosticCount(in: plan.diagnostics)
        )

        let snippets = plan.groups.flatMap(\.snippets)
        let searchOnly = try XCTUnwrap(snippets.first { $0.title == "No Keyword" })
        XCTAssertEqual(searchOnly.triggerKeyword, "")
        XCTAssertEqual(searchOnly.replacementText, "Imported as search only")
        let standup = try XCTUnwrap(snippets.first { $0.triggerKeyword == ":standup" })
        XCTAssertEqual(standup.replacementText, "Clipboard: {{clipboard}}\nNotes: {{cursor}}")
        let due = try XCTUnwrap(snippets.first { $0.triggerKeyword == ":due" })
        XCTAssertEqual(due.replacementText, "Due {{date:+1d}} — %filltext:name=owner%")
        let code = try XCTUnwrap(snippets.first { $0.triggerKeyword == ":code" })
        XCTAssertEqual(code.replacementText, "func run() { return 1 }")
        let noKeyword = try XCTUnwrap(snippets.first { $0.title == "No Keyword" })
        XCTAssertTrue(noKeyword.triggerKeyword.isEmpty)
        XCTAssertEqual(noKeyword.invocationMode, .searchOnly)
        XCTAssertEqual(noKeyword.replacementText, "Imported as search only")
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
            "snippet": "Today is {date:short} ({applescript})",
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

        // #282's AST adapter owns placeholder diagnostics (see the Raycast test above).
        XCTAssertTrue(plan.diagnostics.contains {
            $0.trigger == "!hi;"
                && $0.title == "Greeting"
                && $0.groupName == "WorkSnippets"
                && $0.severity == .translated
                && $0.reason == .placeholderTranslated
        })
        XCTAssertTrue(plan.diagnostics.contains {
            $0.trigger == "!today;"
                && $0.title == "Date Note"
                && $0.groupName == "WorkSnippets"
                && $0.severity == .downgraded
                && $0.reason == .unsupportedPlaceholder
                && $0.sourceToken == "{applescript}"
        })
        XCTAssertEqual(
            SnippetImporter.warningNoteItemCount(in: plan.notes),
            SnippetImporter.warningNoteDiagnosticCount(in: plan.diagnostics)
        )

        let group = try XCTUnwrap(plan.groups.first)
        XCTAssertEqual(group.triggerPrefix, "!")
        XCTAssertEqual(group.triggerSuffix, ";")

        let snippets = plan.groups.flatMap(\.snippets)
        let greeting = try XCTUnwrap(snippets.first { $0.title == "Greeting" })
        XCTAssertEqual(greeting.triggerKeyword, "hi")
        XCTAssertEqual(greeting.replacementText, "Hello {{clipboard}}, {{cursor}}")
        XCTAssertTrue(greeting.enabled)

        let dateNote = try XCTUnwrap(snippets.first { $0.title == "Date Note" })
        XCTAssertEqual(dateNote.triggerKeyword, "today")
        XCTAssertEqual(dateNote.replacementText, "Today is {{date:short}} ({applescript})")
        XCTAssertFalse(dateNote.enabled)

        let expandable = SnippetStore.expandableSnippets(in: plan.groups)
        XCTAssertEqual(expandable.first { $0.id == greeting.id }?.triggerKeyword, "!hi;")
        XCTAssertEqual(expandable.first { $0.id == dateNote.id }?.triggerKeyword, "!today;")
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
        let bombPayload = Data(repeating: 0x41, count: 128 * 1_024)
        let bombZip = try buildZipArchive(entries: [
            (name: "bomb.json", data: bombPayload, compress: true)
        ])
        let bombURL = dir.appendingPathComponent("bomb.alfredsnippets")
        try bombZip.write(to: bombURL)

        let tightByteLimits = SnippetImporter.ResourceLimits(
            maxFileCount: 100,
            maxAggregateBytes: 16 * 1_024,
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
            maxAggregateBytes: 1_024 * 1_024,
            maxSnippetCount: 100
        )
        XCTAssertThrowsError(try SnippetImporter.prepareImport(from: manyURL, limits: tightFileLimits)) { error in
            XCTAssertEqual(error as? SnippetImporter.ImportError, .resourceLimitExceeded(.fileCount))
        }
    }

    func testAlfredDetectSnippetsFolderAndDetectedSources() throws {
        let fakeHome = try makeTempDir("alfred-home")
        defer { removeTempDir(fakeHome) }

        XCTAssertNil(AlfredImporter.detectSnippetsFolder(homeDirectory: fakeHome))
        XCTAssertFalse(
            SnippetImporter.detectedSources(homeDirectory: fakeHome).contains { $0.kind == .alfred }
        )

        let snippetsURL = fakeHome.appendingPathComponent(
            "Library/Application Support/Alfred/Alfred.alfredpreferences/snippets",
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: snippetsURL, withIntermediateDirectories: true)

        XCTAssertEqual(
            AlfredImporter.detectSnippetsFolder(homeDirectory: fakeHome)?.standardizedFileURL,
            snippetsURL.standardizedFileURL
        )
        let detected = SnippetImporter.detectedSources(homeDirectory: fakeHome)
        let alfredSource = try XCTUnwrap(detected.first { $0.kind == .alfred })
        XCTAssertEqual(alfredSource.url.standardizedFileURL, snippetsURL.standardizedFileURL)
    }

    func testAlfredDetectKindForFoldersBundlesAndUnrelatedJSONDirectories() throws {
        let root = try makeTempDir("alfred-detect-kind")
        defer { removeTempDir(root) }

        let sampleSnippet = Data("""
        {
          "alfredsnippet": {
            "snippet": "Hello world",
            "uid": "u1",
            "name": "Hello",
            "keyword": "hi"
          }
        }
        """.utf8)

        // .alfredpreferences without snippets/ is rejected; with snippets/ is detected.
        let emptyBundle = root.appendingPathComponent("Empty.alfredpreferences", isDirectory: true)
        try FileManager.default.createDirectory(at: emptyBundle, withIntermediateDirectories: true)
        XCTAssertNil(SnippetImporter.detectKind(at: emptyBundle))

        let bundle = root.appendingPathComponent("Alfred.alfredpreferences", isDirectory: true)
        let snippetsDir = bundle.appendingPathComponent("snippets", isDirectory: true)
        let collectionDir = snippetsDir.appendingPathComponent("Work", isDirectory: true)
        try FileManager.default.createDirectory(at: collectionDir, withIntermediateDirectories: true)
        try sampleSnippet.write(to: collectionDir.appendingPathComponent("Hello [u1].json"))

        XCTAssertEqual(SnippetImporter.detectKind(at: bundle), .alfred)
        XCTAssertEqual(SnippetImporter.detectKind(at: snippetsDir), .alfred)
        XCTAssertEqual(SnippetImporter.detectKind(at: collectionDir), .alfred)

        // Unrelated JSON folders must return nil.
        let unrelatedDir = root.appendingPathComponent("unrelated-json", isDirectory: true)
        let unrelatedSub = unrelatedDir.appendingPathComponent("nested", isDirectory: true)
        try FileManager.default.createDirectory(at: unrelatedSub, withIntermediateDirectories: true)
        try Data("{\"name\":\"demo\",\"version\":\"1.0.0\"}".utf8)
            .write(to: unrelatedDir.appendingPathComponent("package.json"))
        try Data("{\"alfredsnippet\":\"not-a-dictionary\"}".utf8)
            .write(to: unrelatedSub.appendingPathComponent("config.json"))
        XCTAssertNil(SnippetImporter.detectKind(at: unrelatedDir))

        // Symlinked Alfred JSON inside an otherwise empty folder must not be followed.
        let symlinkOnlyDir = root.appendingPathComponent("symlink-only", isDirectory: true)
        try FileManager.default.createDirectory(at: symlinkOnlyDir, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            at: symlinkOnlyDir.appendingPathComponent("linked.json"),
            withDestinationURL: collectionDir.appendingPathComponent("Hello [u1].json")
        )
        XCTAssertNil(SnippetImporter.detectKind(at: symlinkOnlyDir))
    }

    func testAlfredDirectoryImportsMultiCollectionSnippetsFolderBundleAndSingleCollection() throws {
        let root = try makeTempDir("alfred-dir-import")
        defer { removeTempDir(root) }

        let bundle = root.appendingPathComponent("Alfred.alfredpreferences", isDirectory: true)
        let snippetsDir = bundle.appendingPathComponent("snippets", isDirectory: true)
        let workDir = snippetsDir.appendingPathComponent("Work", isDirectory: true)
        let personalDir = snippetsDir.appendingPathComponent("Personal", isDirectory: true)
        let emptyDir = snippetsDir.appendingPathComponent("Empty", isDirectory: true)
        let plistOnlyDir = snippetsDir.appendingPathComponent("PlistOnly", isDirectory: true)

        for dir in [workDir, personalDir, emptyDir, plistOnlyDir] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }

        let workPlist = try PropertyListSerialization.data(
            fromPropertyList: ["snippetkeywordprefix": "!", "snippetkeywordsuffix": ";"],
            format: .xml,
            options: 0
        )
        try workPlist.write(to: workDir.appendingPathComponent("info.plist"))
        try workPlist.write(to: plistOnlyDir.appendingPathComponent("info.plist"))

        let personalPlist = try PropertyListSerialization.data(
            fromPropertyList: ["snippetkeywordprefix": ":", "snippetkeywordsuffix": ""],
            format: .xml,
            options: 0
        )
        try personalPlist.write(to: personalDir.appendingPathComponent("info.plist"))

        try Data("""
        {
          "alfredsnippet": {
            "snippet": "Hello {clipboard}, {cursor}",
            "dontautoexpand": false,
            "uid": "1",
            "name": "Greeting",
            "keyword": "hi"
          }
        }
        """.utf8).write(to: workDir.appendingPathComponent("Greeting [1].json"))

        try Data("""
        {
          "alfredsnippet": {
            "snippet": "Today is {date:short} ({applescript})",
            "dontautoexpand": true,
            "uid": "2",
            "name": "Date Note",
            "keyword": "today"
          }
        }
        """.utf8).write(to: workDir.appendingPathComponent("Date [2].json"))

        try Data("""
        {
          "alfredsnippet": {
            "snippet": "Best regards",
            "dontautoexpand": false,
            "uid": "3",
            "name": "Signature",
            "keyword": "sig"
          }
        }
        """.utf8).write(to: personalDir.appendingPathComponent("Signature [3].json"))

        for sourceURL in [snippetsDir, bundle] {
            let plan = try SnippetImporter.prepareImport(from: sourceURL)
            XCTAssertEqual(plan.kind, .alfred)
            XCTAssertEqual(plan.snippetCount, 3)
            XCTAssertEqual(plan.groups.map(\.name), ["Personal", "Work"])

            let personalGroup = try XCTUnwrap(plan.groups.first { $0.name == "Personal" })
            XCTAssertEqual(personalGroup.triggerPrefix, ":")
            XCTAssertEqual(personalGroup.triggerSuffix, "")

            let workGroup = try XCTUnwrap(plan.groups.first { $0.name == "Work" })
            XCTAssertEqual(workGroup.triggerPrefix, "!")
            XCTAssertEqual(workGroup.triggerSuffix, ";")

            let expandable = SnippetStore.expandableSnippets(in: plan.groups)
            XCTAssertEqual(Set(expandable.map(\.triggerKeyword)), [":sig", "!hi;", "!today;"])
            XCTAssertEqual(
                SnippetImporter.warningNoteItemCount(in: plan.notes),
                SnippetImporter.warningNoteDiagnosticCount(in: plan.diagnostics)
            )
        }

        // Single collection folder import
        let singlePlan = try SnippetImporter.prepareImport(from: workDir)
        XCTAssertEqual(singlePlan.kind, .alfred)
        XCTAssertEqual(singlePlan.snippetCount, 2)
        XCTAssertEqual(singlePlan.groups.map(\.name), ["Work"])
        XCTAssertEqual(singlePlan.groups.first?.triggerPrefix, "!")
        XCTAssertEqual(singlePlan.groups.first?.triggerSuffix, ";")
    }

    func testAlfredDirectorySkipsSymlinksAndResourceForksAndPreservesDiagnosticParity() throws {
        let root = try makeTempDir("alfred-dir-safety")
        defer { removeTempDir(root) }

        let externalDir = root.appendingPathComponent("external", isDirectory: true)
        let externalCollection = root.appendingPathComponent("external-collection", isDirectory: true)
        let snippetsDir = root.appendingPathComponent("snippets", isDirectory: true)
        let validCollection = snippetsDir.appendingPathComponent("Team", isDirectory: true)
        let macosxDir = validCollection.appendingPathComponent("__MACOSX", isDirectory: true)

        for dir in [externalDir, externalCollection, validCollection, macosxDir] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }

        let externalSnippetURL = externalDir.appendingPathComponent("secret.json")
        try Data("""
        {
          "alfredsnippet": {
            "snippet": "Should never be read via symlink",
            "uid": "ext1",
            "name": "External",
            "keyword": "ext"
          }
        }
        """.utf8).write(to: externalSnippetURL)

        try Data("""
        {
          "alfredsnippet": {
            "snippet": "External collection snippet",
            "uid": "ext2",
            "name": "External Col",
            "keyword": "extcol"
          }
        }
        """.utf8).write(to: externalCollection.appendingPathComponent("extcol.json"))

        // Symlinked collection inside snippets/ and symlinked JSON inside Team/
        try FileManager.default.createSymbolicLink(
            at: snippetsDir.appendingPathComponent("LinkedCollection"),
            withDestinationURL: externalCollection
        )
        try FileManager.default.createSymbolicLink(
            at: validCollection.appendingPathComponent("Linked.json"),
            withDestinationURL: externalSnippetURL
        )

        // Resource fork file and __MACOSX directory
        try Data("""
        {
          "alfredsnippet": {
            "snippet": "Resource fork ghost",
            "uid": "rf1",
            "name": "Ghost",
            "keyword": "ghost"
          }
        }
        """.utf8).write(to: validCollection.appendingPathComponent("._Ghost.json"))
        try Data("""
        {
          "alfredsnippet": {
            "snippet": "MacOSX ghost",
            "uid": "rf2",
            "name": "MacGhost",
            "keyword": "macghost"
          }
        }
        """.utf8).write(to: macosxDir.appendingPathComponent("MacGhost.json"))

        // Valid snippet, malformed JSON, empty keyword, and oversized body
        try Data("""
        {
          "alfredsnippet": {
            "snippet": "Keep {clipboard}",
            "uid": "ok1",
            "name": "Valid",
            "keyword": "ok"
          }
        }
        """.utf8).write(to: validCollection.appendingPathComponent("Valid.json"))

        try Data("{ invalid json".utf8)
            .write(to: validCollection.appendingPathComponent("Broken.json"))

        try Data("""
        {
          "alfredsnippet": {
            "snippet": "",
            "uid": "nk1",
            "name": "Missing Keyword",
            "keyword": "   "
          }
        }
        """.utf8).write(to: validCollection.appendingPathComponent("MissingKeyword.json"))

        let oversizedBody = String(
            repeating: "x",
            count: SnippetImporter.SnippetImportLimits.maxReplacementCharacters + 16
        )
        try Data("""
        {
          "alfredsnippet": {
            "snippet": "\(oversizedBody)",
            "uid": "big1",
            "name": "TooBig",
            "keyword": "big"
          }
        }
        """.utf8).write(to: validCollection.appendingPathComponent("TooBig.json"))

        let plan = try SnippetImporter.prepareImport(from: snippetsDir)
        XCTAssertEqual(plan.kind, .alfred)
        XCTAssertEqual(plan.groups.map(\.name), ["Team"])
        XCTAssertEqual(plan.snippetCount, 1)
        XCTAssertEqual(plan.groups.first?.snippets.map(\.triggerKeyword), ["ok"])

        XCTAssertTrue(plan.diagnostics.contains {
            $0.severity == .skipped && $0.reason == .malformedImportFile && $0.title == "Broken.json"
        })
        XCTAssertTrue(plan.diagnostics.contains {
            $0.severity == .skipped && $0.reason == .missingTrigger && $0.title == "Missing Keyword"
        })
        XCTAssertTrue(plan.diagnostics.contains {
            $0.severity == .skipped && $0.reason == .oversizedItem && $0.title == "TooBig"
        })
        XCTAssertEqual(
            SnippetImporter.warningNoteItemCount(in: plan.notes),
            SnippetImporter.warningNoteDiagnosticCount(in: plan.diagnostics)
        )
    }

    func testAlfredDirectoryEnforcesResourceLimits() throws {
        let root = try makeTempDir("alfred-dir-limits")
        defer { removeTempDir(root) }

        let collection = root.appendingPathComponent("Limited", isDirectory: true)
        try FileManager.default.createDirectory(at: collection, withIntermediateDirectories: true)

        for idx in 0..<5 {
            let body = String(repeating: "a", count: 512)
            let json = Data("""
            {
              "alfredsnippet": {
                "snippet": "\(body)",
                "uid": "\(idx)",
                "name": "Item \(idx)",
                "keyword": "k\(idx)"
              }
            }
            """.utf8)
            try json.write(to: collection.appendingPathComponent("item_\(idx).json"))
        }

        let tightFileLimits = SnippetImporter.ResourceLimits(
            maxFileCount: 3,
            maxAggregateBytes: 1_024 * 1_024,
            maxSnippetCount: 100
        )
        XCTAssertThrowsError(try SnippetImporter.prepareImport(from: collection, limits: tightFileLimits)) { error in
            XCTAssertEqual(error as? SnippetImporter.ImportError, .resourceLimitExceeded(.fileCount))
        }

        let tightByteLimits = SnippetImporter.ResourceLimits(
            maxFileCount: 100,
            maxAggregateBytes: 1_024,
            maxSnippetCount: 100
        )
        XCTAssertThrowsError(try SnippetImporter.prepareImport(from: collection, limits: tightByteLimits)) { error in
            XCTAssertEqual(error as? SnippetImporter.ImportError, .resourceLimitExceeded(.aggregateBytes))
        }

        let tightSnippetLimits = SnippetImporter.ResourceLimits(
            maxFileCount: 100,
            maxAggregateBytes: 1_024 * 1_024,
            maxSnippetCount: 2
        )
        XCTAssertThrowsError(try SnippetImporter.prepareImport(from: collection, limits: tightSnippetLimits)) { error in
            XCTAssertEqual(error as? SnippetImporter.ImportError, .resourceLimitExceeded(.snippetCount))
        }
    }

    // MARK: - Diagnostics & Note Parity

    func testCSVImporterEmitsDiagnosticsAcrossSchemasAndMaintainsNoteParity() throws {
        let dir = try makeTempDir("csv-diagnostics")
        defer { removeTempDir(dir) }

        let oversizedBody = String(repeating: "a", count: SnippetImporter.SnippetImportLimits.maxReplacementCharacters + 10)
        // DevType's own CSV is recognised only by its exact export header
        // (SnippetExporter.csvColumns); any other header is read as a generic CSV.
        let devTypeCSV = [
            SnippetExporter.csvColumns.joined(separator: ","),
            "Ops,;ok,Valid,,Hello,false,true,true,true,,,,",
            "Ops,,NoTrigger,,Missing trigger body,false,true,true,true,,,,",
            "Ops,,EmptyBoth,,,false,true,true,true,,,,",
            "Ops,;big,TooBig,,\(oversizedBody),false,true,true,true,,,,",
            "Ops,;mixed,MixedImage,,Keep text,false,true,true,true,/private/var/secret.png,,,",
            "Ops,;img,ImageOnly,,,false,true,true,true,/private/var/only.png,,,"
        ].joined(separator: "\n") + "\n"
        let devTypeURL = dir.appendingPathComponent("devtype.csv")
        try devTypeCSV.write(to: devTypeURL, atomically: true, encoding: .utf8)

        let devTypePlan = try SnippetImporter.prepareImport(from: devTypeURL)
        XCTAssertEqual(devTypePlan.kind, .csv)
        XCTAssertEqual(devTypePlan.snippetCount, 3)
        XCTAssertTrue(devTypePlan.notes.contains(.missingAbbreviationSkipped(1)))
        XCTAssertTrue(devTypePlan.notes.contains(.oversizedItemSkipped(1)))
        XCTAssertTrue(devTypePlan.notes.contains(.externalImageCleared(2)))
        XCTAssertTrue(devTypePlan.diagnostics.contains {
            $0.severity == .skipped && $0.reason == .missingTrigger && $0.title == "EmptyBoth"
        })
        let devTypeSearchOnly = try XCTUnwrap(
            devTypePlan.groups.flatMap(\.snippets).first { $0.title == "NoTrigger" }
        )
        XCTAssertTrue(devTypeSearchOnly.triggerKeyword.isEmpty)
        XCTAssertEqual(devTypeSearchOnly.invocationMode, .searchOnly)
        XCTAssertTrue(devTypePlan.diagnostics.contains {
            $0.severity == .skipped && $0.reason == .oversizedItem && $0.trigger == ";big"
        })
        XCTAssertTrue(devTypePlan.diagnostics.contains {
            $0.severity == .downgraded && $0.reason == .externalImageCleared && $0.trigger == ";mixed"
        })
        XCTAssertTrue(devTypePlan.diagnostics.contains {
            $0.severity == .skipped && $0.reason == .externalImageCleared && $0.trigger == ";img"
        })
        XCTAssertEqual(
            SnippetImporter.warningNoteItemCount(in: devTypePlan.notes),
            SnippetImporter.warningNoteDiagnosticCount(in: devTypePlan.diagnostics)
        )

        let report = SnippetImporter.formatMigrationReport(for: devTypePlan, loc: LocalizationManager())
        XCTAssertFalse(report.contains("/private/var/secret.png"))
        XCTAssertFalse(report.contains("/private/var/only.png"))

        // Generic CSV with missing keyword (non-empty body imports as searchOnly; empty body skips)
        let genericCSV = """
        keyword,snippet,name,group
        :ok,Hello,Greeting,Daily
        ,No keyword body,SearchOnlyRow,Daily
        ,,EmptyRow,Daily
        """
        let genericURL = dir.appendingPathComponent("generic.csv")
        try genericCSV.write(to: genericURL, atomically: true, encoding: .utf8)
        let genericPlan = try SnippetImporter.prepareImport(from: genericURL)
        XCTAssertEqual(genericPlan.snippetCount, 2)
        let genericSearchOnly = try XCTUnwrap(
            genericPlan.groups.flatMap(\.snippets).first { $0.title == "SearchOnlyRow" }
        )
        XCTAssertTrue(genericSearchOnly.triggerKeyword.isEmpty)
        XCTAssertEqual(genericSearchOnly.invocationMode, .searchOnly)
        XCTAssertTrue(genericPlan.diagnostics.contains {
            $0.severity == .skipped && $0.reason == .missingTrigger && $0.title == "EmptyRow"
        })
        XCTAssertEqual(
            SnippetImporter.warningNoteItemCount(in: genericPlan.notes),
            SnippetImporter.warningNoteDiagnosticCount(in: genericPlan.diagnostics)
        )

        // Headerless TextExpander CSV with missing trigger
        let headerlessCSV = ";ok,Hello,Valid\n,No trigger,SearchOnly\n,,Missing\n"
        let headerlessURL = dir.appendingPathComponent("TextExpander.csv")
        try headerlessCSV.write(to: headerlessURL, atomically: true, encoding: .utf8)
        let headerlessPlan = try SnippetImporter.prepareImport(from: headerlessURL)
        XCTAssertEqual(headerlessPlan.snippetCount, 2)
        let headerlessSearchOnly = try XCTUnwrap(
            headerlessPlan.groups.flatMap(\.snippets).first { $0.title == "SearchOnly" }
        )
        XCTAssertTrue(headerlessSearchOnly.triggerKeyword.isEmpty)
        XCTAssertEqual(headerlessSearchOnly.invocationMode, .searchOnly)
        XCTAssertTrue(headerlessPlan.diagnostics.contains {
            $0.severity == .skipped && $0.reason == .missingTrigger && $0.title == "Missing"
        })
        XCTAssertEqual(
            SnippetImporter.warningNoteItemCount(in: headerlessPlan.notes),
            SnippetImporter.warningNoteDiagnosticCount(in: headerlessPlan.diagnostics)
        )
    }

    func testWarningNotesStayInParityWithDiagnosticsAcrossAllFormats() throws {
        let dir = try makeTempDir("all-format-parity")
        defer { removeTempDir(dir) }

        var plans: [SnippetImporter.ImportPlan] = []

        // 1. TextExpander (.textexpandersettings)
        let teDir = dir.appendingPathComponent("Sample.textexpandersettings", isDirectory: true)
        try FileManager.default.createDirectory(at: teDir, withIntermediateDirectories: true)
        let tePlist: [String: Any] = [
            "uuidString": UUID().uuidString,
            "name": "TE Group",
            "snippetPlists": [
                [
                    "uuidString": UUID().uuidString,
                    "abbreviation": ";ok",
                    "plainText": "Hello",
                    "label": "OK",
                    "snippetType": 0,
                    "abbreviationMode": 0
                ],
                [
                    "uuidString": UUID().uuidString,
                    "abbreviation": ";rich",
                    "plainText": "Styled",
                    "label": "Rich",
                    "snippetType": 1,
                    "abbreviationMode": 0
                ]
            ]
        ]
        try PropertyListSerialization.data(fromPropertyList: tePlist, format: .xml, options: 0)
            .write(to: teDir.appendingPathComponent("group_1.xml"))
        plans.append(try SnippetImporter.prepareImport(from: teDir))

        // 2. Espanso (.yml)
        let espansoURL = dir.appendingPathComponent("espanso.yml")
        try """
        matches:
          - trigger: ":ok"
            replace: "Hello"
          - regex: ":re(?=foo)"
            replace: "Unsupported lookahead"
        """.write(to: espansoURL, atomically: true, encoding: .utf8)
        plans.append(try SnippetImporter.prepareImport(from: espansoURL))

        // 3. DevType Archive (.devtypelib)
        let archiveDoc = SnippetDocument(
            groups: [SnippetGroup(name: "Archived", snippets: [
                SnippetModel(title: "Public", triggerKeyword: ";pub", replacementText: "Hello"),
                SnippetModel(title: "Secret", triggerKeyword: ";sec", replacementText: "top-secret", isSecret: true),
                SnippetModel(title: "Mixed", triggerKeyword: ";mix", replacementText: "Text", imagePath: "/etc/secret.png")
            ])]
        )
        let archiveManifest = Data(#"{"formatVersion":1}"#.utf8)
        let archiveZip = try buildZipArchive(entries: [
            (name: "manifest.json", data: archiveManifest, compress: false),
            (name: "library.json", data: try JSONEncoder().encode(archiveDoc), compress: false)
        ])
        let archiveURL = dir.appendingPathComponent("sample.devtypelib")
        try archiveZip.write(to: archiveURL)
        plans.append(try SnippetImporter.prepareImport(from: archiveURL))

        // 4. DevType JSON
        let devTypeJSONURL = dir.appendingPathComponent("sample.json")
        try JSONEncoder().encode(archiveDoc).write(to: devTypeJSONURL)
        plans.append(try SnippetImporter.prepareImport(from: devTypeJSONURL))

        // 5. Raycast JSON
        let raycastURL = dir.appendingPathComponent("raycast.json")
        try #"[{"name":"Due","text":"{date +1d}","keyword":":due"},{"name":"NoKey","text":"","keyword":""}]"#
            .write(to: raycastURL, atomically: true, encoding: .utf8)
        plans.append(try SnippetImporter.prepareImport(from: raycastURL))

        // 6. CSV
        let csvURL = dir.appendingPathComponent("sample.csv")
        try ";ok,Hello,OK\n,,Missing\n".write(to: csvURL, atomically: true, encoding: .utf8)
        plans.append(try SnippetImporter.prepareImport(from: csvURL))

        // 7. Alfred (.alfredsnippets)
        let alfredEntry = Data(#"{"alfredsnippet":{"snippet":"Today {date:short}","uid":"1","name":"Today","keyword":"td"}}"#.utf8)
        let alfredBad = Data("{not valid json".utf8)
        let alfredZip = try buildZipArchive(entries: [
            (name: "Today [1].json", data: alfredEntry, compress: false),
            (name: "Broken [2].json", data: alfredBad, compress: false)
        ])
        let alfredURL = dir.appendingPathComponent("sample.alfredsnippets")
        try alfredZip.write(to: alfredURL)
        plans.append(try SnippetImporter.prepareImport(from: alfredURL))

        let expectedKinds: Set<SnippetImporter.SourceKind> = [
            .textExpander,
            .espanso,
            .devTypeArchive,
            .devTypeJSON,
            .raycastJSON,
            .csv,
            .alfred
        ]
        XCTAssertEqual(Set(plans.map(\.kind)), expectedKinds)
        for plan in plans {
            XCTAssertFalse(plan.diagnostics.isEmpty, "Expected diagnostics for \(plan.kind)")
            XCTAssertEqual(
                SnippetImporter.warningNoteItemCount(in: plan.notes),
                SnippetImporter.warningNoteDiagnosticCount(in: plan.diagnostics),
                "Warning note count must match warning diagnostic count for \(plan.kind)"
            )
            let report = SnippetImporter.formatMigrationReport(for: plan, loc: LocalizationManager())
            XCTAssertFalse(report.contains("top-secret"), "Secret value must never leak for \(plan.kind)")
            XCTAssertFalse(report.contains("/etc/secret.png"), "External image path must never leak for \(plan.kind)")
            XCTAssertFalse(report.contains(dir.path), "Private directory path must never leak for \(plan.kind)")
        }
    }

    func testUnsupportedPlaceholderNoteCountsSnippetsNotTokens() throws {
        let dir = try makeTempDir("unsupported-fold")
        defer { removeTempDir(dir) }

        let payload = """
        [
          { "name": "Two Tokens", "text": "A {shell:whoami} B {script:run} C {applescript}", "keyword": ":two" },
          { "name": "One Token", "text": "Wrap {applescript}", "keyword": ":one" }
        ]
        """
        let url = dir.appendingPathComponent("Raycast.json")
        try payload.write(to: url, atomically: true, encoding: .utf8)
        let plan = try SnippetImporter.prepareImport(from: url)

        let unsupported = plan.diagnostics.filter { $0.reason == .unsupportedPlaceholder }
        XCTAssertGreaterThan(unsupported.count, 2, "Fixture must yield several unsupported tokens")
        // The note says "N snippets contain dynamic placeholders", so it counts snippets.
        XCTAssertTrue(plan.notes.contains(.dynamicPlaceholderNotAdapted(2)), "\(plan.notes)")
        XCTAssertEqual(
            SnippetImporter.warningNoteItemCount(in: plan.notes),
            SnippetImporter.warningNoteDiagnosticCount(in: plan.diagnostics)
        )
    }

    // MARK: - Tabular Auto-Detection & Competitor Macro Translation

    func testTypinatorTabDelimitedTextTranslatesMacrosAndEmitsDiagnostics() throws {
        let dir = try makeTempDir("typinator-tab-txt")
        defer { removeTempDir(dir) }

        let txt = [
            ";typ\tPaste {clip} on {dd} for {?Field} {^}",
            ";approx\tNow {longtime} and wait {delay:1}"
        ].joined(separator: "\n") + "\n"
        let fileURL = dir.appendingPathComponent("TypinatorSet.txt")
        try txt.write(to: fileURL, atomically: true, encoding: .utf8)

        XCTAssertEqual(SnippetImporter.detectKind(at: fileURL), .csv)

        let plan = try SnippetImporter.prepareImport(from: fileURL)
        XCTAssertEqual(plan.kind, .csv)
        XCTAssertEqual(plan.snippetCount, 2)

        let snippets = plan.groups.flatMap(\.snippets)
        let typ = try XCTUnwrap(snippets.first { $0.triggerKeyword == ";typ" })
        XCTAssertEqual(
            typ.replacementText,
            "Paste {{clipboard}} on {{date:day}} for \(FillInBuilder.fillText(name: "Field", defaultValue: "")) {{cursor}}"
        )

        let translatedDiag = try XCTUnwrap(plan.diagnostics.first {
            $0.snippetID == typ.id && $0.severity == .translated && $0.reason == .placeholderTranslated
        })
        XCTAssertEqual(translatedDiag.beforePreview, "Paste {clip} on {dd} for {?Field} {^}")
        XCTAssertEqual(translatedDiag.afterPreview, typ.replacementText)

        let approx = try XCTUnwrap(snippets.first { $0.triggerKeyword == ";approx" })
        XCTAssertEqual(approx.replacementText, "Now {{date:h:mm:ss a z}} and wait {delay:1}")

        let approxDiag = try XCTUnwrap(plan.diagnostics.first {
            $0.snippetID == approx.id && $0.severity == .downgraded && $0.reason == .placeholderApproximate
        })
        XCTAssertEqual(approxDiag.sourceToken, "{longtime}")
        XCTAssertEqual(approxDiag.beforePreview, "Now {longtime} and wait {delay:1}")
        XCTAssertEqual(approxDiag.afterPreview, approx.replacementText)

        let unsupportedDiag = try XCTUnwrap(plan.diagnostics.first {
            $0.snippetID == approx.id && $0.severity == .downgraded && $0.reason == .unsupportedPlaceholder
        })
        XCTAssertEqual(unsupportedDiag.sourceToken, "{delay:1}")
        XCTAssertEqual(unsupportedDiag.beforePreview, "Now {longtime} and wait {delay:1}")
        XCTAssertEqual(unsupportedDiag.afterPreview, approx.replacementText)

        XCTAssertEqual(
            SnippetImporter.warningNoteItemCount(in: plan.notes),
            SnippetImporter.warningNoteDiagnosticCount(in: plan.diagnostics)
        )
    }

    func testPlainNonTabularTextFileIsRejectedWithUpdatedErrorMessage() throws {
        let dir = try makeTempDir("plain-prose-txt")
        defer { removeTempDir(dir) }

        let prose = """
        Hello, world. This is a plain text note, not a snippet table.
        It even mentions a semicolon; still just ordinary prose.
        """
        let proseURL = dir.appendingPathComponent("notes.txt")
        try prose.write(to: proseURL, atomically: true, encoding: .utf8)

        XCTAssertNil(SnippetImporter.detectKind(at: proseURL))
        XCTAssertThrowsError(try SnippetImporter.prepareImport(from: proseURL)) { error in
            guard case SnippetImporter.ImportError.unrecognizedSource = error else {
                return XCTFail("Expected unrecognizedSource, got \(error)")
            }
            let message = error.localizedDescription
            XCTAssertTrue(message.contains(".tsv"), "Error description should mention .tsv: \(message)")
            XCTAssertTrue(
                message.contains("tab-delimited .txt"),
                "Error description should mention tab-delimited .txt: \(message)"
            )
        }

        // Indented prose with a leading tab on one line must also be rejected.
        let indentedProse = "\tIndented first paragraph.\nSecond line without tabs.\n"
        let indentedURL = dir.appendingPathComponent("indented.txt")
        try indentedProse.write(to: indentedURL, atomically: true, encoding: .utf8)
        XCTAssertNil(SnippetImporter.detectKind(at: indentedURL))

        // Resource budget enforcement during .txt sniffing.
        let tabularURL = dir.appendingPathComponent("budget.txt")
        try ";a\tHello world\n".write(to: tabularURL, atomically: true, encoding: .utf8)
        let tinyLimits = SnippetImporter.ResourceLimits(
            maxFileCount: 10,
            maxAggregateBytes: 4,
            maxSnippetCount: 10
        )
        XCTAssertThrowsError(try SnippetImporter.prepareImport(from: tabularURL, limits: tinyLimits)) { error in
            XCTAssertEqual(error as? SnippetImporter.ImportError, .resourceLimitExceeded(.aggregateBytes))
        }
    }

    func testSemicolonDelimitedCSVsAndTextExpanderTokensTranslateCleanly() throws {
        let dir = try makeTempDir("semicolon-csv")
        defer { removeTempDir(dir) }

        // 2-column headerless semicolon CSV with commas inside replacement cells
        let twoColCSV = """
        :today;Today, %Y-%m-%d
        :tmrw;Tomorrow, %@+1D%%Y-%m-%d (week %V)
        """
        let twoColURL = dir.appendingPathComponent("eu-two-col.csv")
        try twoColCSV.write(to: twoColURL, atomically: true, encoding: .utf8)

        let twoColPlan = try SnippetImporter.prepareImport(from: twoColURL)
        XCTAssertEqual(twoColPlan.kind, .csv)
        XCTAssertEqual(twoColPlan.snippetCount, 2)

        let twoColSnippets = twoColPlan.groups.flatMap(\.snippets)
        let today = try XCTUnwrap(twoColSnippets.first { $0.triggerKeyword == ":today" })
        XCTAssertEqual(today.replacementText, "Today, %date:yyyy-MM-dd%")

        let tmrw = try XCTUnwrap(twoColSnippets.first { $0.triggerKeyword == ":tmrw" })
        XCTAssertEqual(tmrw.replacementText, "Tomorrow, %date:yyyy-MM-dd:+1D% (week %V)")

        let unsupported = try XCTUnwrap(twoColPlan.diagnostics.first {
            $0.snippetID == tmrw.id && $0.severity == .downgraded && $0.reason == .unsupportedPlaceholder
        })
        XCTAssertEqual(unsupported.sourceToken, "%V")
        XCTAssertEqual(unsupported.beforePreview, "Tomorrow, %@+1D%%Y-%m-%d (week %V)")
        XCTAssertEqual(unsupported.afterPreview, tmrw.replacementText)
        XCTAssertTrue(twoColPlan.diagnostics.contains {
            $0.snippetID == tmrw.id && $0.severity == .translated && $0.reason == .placeholderTranslated
        })
        XCTAssertEqual(
            SnippetImporter.warningNoteItemCount(in: twoColPlan.notes),
            SnippetImporter.warningNoteDiagnosticCount(in: twoColPlan.diagnostics)
        )

        // 3-column headerless semicolon CSV
        let threeColCSV = """
        :addr;123 Main St, Suite 4;Work Address
        :greet;Hello, world!;Greeting
        """
        let threeColURL = dir.appendingPathComponent("eu-three-col.csv")
        try threeColCSV.write(to: threeColURL, atomically: true, encoding: .utf8)

        let threeColPlan = try SnippetImporter.prepareImport(from: threeColURL)
        XCTAssertEqual(threeColPlan.snippetCount, 2)
        let addr = try XCTUnwrap(threeColPlan.groups.flatMap(\.snippets).first { $0.triggerKeyword == ":addr" })
        XCTAssertEqual(addr.replacementText, "123 Main St, Suite 4")
        XCTAssertEqual(addr.label, "Work Address")

        // Headered semicolon CSV with ordinary code braces (JSON & Swift closures)
        let headeredCSV = """
        trigger;replacement;label;group
        :json;{"name": "Alex", "items": [1, 2]};JSON Template;Code
        :swift;items.map { $0.uppercased() };Swift Closure;Code
        """
        let headeredURL = dir.appendingPathComponent("eu-headered.csv")
        try headeredCSV.write(to: headeredURL, atomically: true, encoding: .utf8)

        let headeredPlan = try SnippetImporter.prepareImport(from: headeredURL)
        XCTAssertEqual(headeredPlan.snippetCount, 2)
        let codeGroup = try XCTUnwrap(headeredPlan.groups.first { $0.name == "Code" })
        let jsonSnippet = try XCTUnwrap(codeGroup.snippets.first { $0.triggerKeyword == ":json" })
        XCTAssertEqual(jsonSnippet.replacementText, "{\"name\": \"Alex\", \"items\": [1, 2]}")
        let swiftSnippet = try XCTUnwrap(codeGroup.snippets.first { $0.triggerKeyword == ":swift" })
        XCTAssertEqual(swiftSnippet.replacementText, "items.map { $0.uppercased() }")
        XCTAssertTrue(headeredPlan.diagnostics.isEmpty, "Ordinary code braces must not emit placeholder diagnostics")
    }
}
