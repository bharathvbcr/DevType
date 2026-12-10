import Compression
import Foundation
import XCTest
@testable import ExpanderEngine

final class SnippetMigrationImportersTests: XCTestCase {

    private var tempDir: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("DevTypeMigrationImportersTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
        try super.tearDownWithError()
    }

    // MARK: - DevType JSON

    func testDevTypeJSONRoundTripPreservesMetadataAndExcludesSecretsAndImages() throws {
        let regular = SnippetModel(
            title: "Greeting",
            label: "Formal",
            triggerKeyword: ":hi",
            replacementText: "Hello {{cursor}}!",
            isCaseSensitive: true,
            requireWordBoundary: false,
            isPlainText: true,
            enabled: false,
            tags: ["work", "intro"],
            includeApps: ["com.apple.mail"],
            excludeApps: ["com.apple.Terminal"]
        )
        let imageBearing = SnippetModel(
            title: "Logo",
            triggerKeyword: ":logo",
            replacementText: "Company Logo",
            imagePath: "/etc/passwd"
        )
        let secret = SecretModel(
            title: "API Key",
            triggerKeyword: ":apikey"
        )
        let group = SnippetGroup(
            name: "Engineering",
            symbol: "hammer.fill",
            enabled: true,
            includeApps: ["com.apple.dt.Xcode"],
            snippets: [regular, imageBearing]
        )
        let document = SnippetDocument(groups: [group], secrets: [secret])

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(document)
        let fileURL = tempDir.appendingPathComponent("library.json")
        try data.write(to: fileURL)

        XCTAssertEqual(SnippetImporter.detectKind(at: fileURL), .devTypeJSON)

        let plan = try SnippetImporter.prepareImport(from: fileURL)
        XCTAssertEqual(plan.kind, .devTypeJSON)
        XCTAssertEqual(plan.groups.count, 1)
        XCTAssertEqual(plan.groups[0].name, "Engineering")
        XCTAssertEqual(plan.groups[0].includeApps, ["com.apple.dt.Xcode"])
        XCTAssertEqual(plan.snippetCount, 2)

        let importedRegular = try XCTUnwrap(plan.groups[0].snippets.first(where: { $0.triggerKeyword == ":hi" }))
        XCTAssertEqual(importedRegular.title, "Greeting")
        XCTAssertEqual(importedRegular.label, "Formal")
        XCTAssertEqual(importedRegular.replacementText, "Hello {{cursor}}!")
        XCTAssertTrue(importedRegular.isCaseSensitive)
        XCTAssertFalse(importedRegular.requireWordBoundary)
        XCTAssertFalse(importedRegular.enabled)
        XCTAssertEqual(importedRegular.tags, ["work", "intro"])
        XCTAssertEqual(importedRegular.includeApps, ["com.apple.mail"])
        XCTAssertEqual(importedRegular.excludeApps, ["com.apple.Terminal"])

        let importedLogo = try XCTUnwrap(plan.groups[0].snippets.first(where: { $0.triggerKeyword == ":logo" }))
        XCTAssertEqual(importedLogo.imagePath, "", "Untrusted imagePath must be stripped on import.")

        XCTAssertTrue(plan.groups.flatMap(\.snippets).allSatisfy { !$0.isSecret })
        XCTAssertTrue(plan.notes.contains(.secretSnippetSkipped(1)))
        XCTAssertTrue(plan.notes.contains(.imageMatchSkipped(1)))
    }

    // MARK: - Raycast JSON

    func testRaycastJSONImportMapsMacrosAndSkipsEmptyKeywords() throws {
        let json = """
        [
          {
            "name": "Email Reply",
            "text": "Hi {cursor},\\n\\nRegarding: {clipboard}",
            "keyword": "!reply"
          },
          {
            "name": "No Keyword",
            "text": "Should be skipped",
            "keyword": "   "
          }
        ]
        """
        let fileURL = tempDir.appendingPathComponent("raycast-snippets.json")
        try Data(json.utf8).write(to: fileURL)

        XCTAssertEqual(SnippetImporter.detectKind(at: fileURL), .raycastJSON)

        let plan = try SnippetImporter.prepareImport(from: fileURL)
        XCTAssertEqual(plan.kind, .raycastJSON)
        XCTAssertEqual(plan.snippetCount, 1)
        let snippet = try XCTUnwrap(plan.groups.first?.snippets.first)
        XCTAssertEqual(snippet.title, "Email Reply")
        XCTAssertEqual(snippet.triggerKeyword, "!reply")
        XCTAssertEqual(snippet.replacementText, "Hi {{cursor}},\n\nRegarding: {{clipboard}}")
        XCTAssertTrue(plan.notes.contains(.missingAbbreviationSkipped(1)))
    }

    // MARK: - CSV (DevType Round-Trip & Custom Mapping)

    func testDevTypeCSVRoundTripStripsFormulaApostropheAndImages() throws {
        let formulaTrigger = SnippetModel(
            title: "=Sum Title",
            triggerKeyword: "+sum",
            replacementText: "@team\n=SUM(A1:A5)",
            isCaseSensitive: true,
            requireWordBoundary: false,
            tags: ["math", "ops"]
        )
        let imageSnippet = SnippetModel(
            title: "Diagram",
            triggerKeyword: "-diag",
            replacementText: "Fallback text",
            imagePath: "/tmp/untrusted.png"
        )
        let groups = [SnippetGroup(name: "Finance", snippets: [formulaTrigger, imageSnippet])]
        let csvText = SnippetExporter.csv(from: groups)
        let fileURL = tempDir.appendingPathComponent("devtype-export.csv")
        try Data(csvText.utf8).write(to: fileURL)

        XCTAssertEqual(SnippetImporter.detectKind(at: fileURL), .csv)

        let preview = try SnippetImporter.previewCSV(at: fileURL)
        XCTAssertEqual(preview.detectedPreset, .devType)
        XCTAssertEqual(preview.detectedDelimiter, .comma)
        XCTAssertTrue(preview.suggestedMapping.stripFormulaApostrophe)

        let plan = try SnippetImporter.prepareImport(from: fileURL)
        XCTAssertEqual(plan.kind, .csv)
        XCTAssertEqual(plan.snippetCount, 2)

        let importedFormula = try XCTUnwrap(plan.groups.first?.snippets.first(where: { $0.triggerKeyword == "+sum" }))
        XCTAssertEqual(importedFormula.title, "=Sum Title")
        XCTAssertEqual(importedFormula.replacementText, "@team\n=SUM(A1:A5)")
        XCTAssertTrue(importedFormula.isCaseSensitive)
        XCTAssertFalse(importedFormula.requireWordBoundary)
        XCTAssertEqual(importedFormula.tags, ["math", "ops"])

        let importedImage = try XCTUnwrap(plan.groups.first?.snippets.first(where: { $0.triggerKeyword == "-diag" }))
        XCTAssertEqual(importedImage.imagePath, "")
        XCTAssertTrue(plan.notes.contains(.imageMatchSkipped(1)))
    }

    func testCustomCSVMappingSupportsHeaderlessSemicolonTabAndQuotedRFC4180() throws {
        let semicolonCSV = """
        Team;":addr";"123 ""Main"" St\nSuite 4";Office Address
        Personal;":sig";"Best regards,\nAlex";Signature
        """
        let semicolonURL = tempDir.appendingPathComponent("custom.csv")
        try Data(semicolonCSV.utf8).write(to: semicolonURL)

        let sample = try SnippetImporter.previewCSV(at: semicolonURL)
        XCTAssertEqual(sample.detectedDelimiter, .semicolon)
        XCTAssertEqual(sample.columnCount, 4)

        let mapping = SnippetImporter.CSVMapping(
            triggerColumn: 1,
            replacementColumn: 2,
            titleColumn: 3,
            groupColumn: 0,
            delimiter: .semicolon,
            hasHeaderRow: false
        )
        let plan = try SnippetImporter.prepareImport(from: semicolonURL, csvMapping: mapping)
        XCTAssertEqual(plan.kind, .csv)
        XCTAssertEqual(plan.groups.count, 2)
        XCTAssertEqual(plan.snippetCount, 2)

        let teamGroup = try XCTUnwrap(plan.groups.first(where: { $0.name == "Team" }))
        let addr = try XCTUnwrap(teamGroup.snippets.first)
        XCTAssertEqual(addr.triggerKeyword, ":addr")
        XCTAssertEqual(addr.replacementText, "123 \"Main\" St\nSuite 4")
        XCTAssertEqual(addr.title, "Office Address")

        // Tab-delimited TSV with header row.
        let tsv = "Abbreviation\tExpansion\n;ty\tThank you!\n"
        let tsvURL = tempDir.appendingPathComponent("snippets.tsv")
        try Data(tsv.utf8).write(to: tsvURL)
        XCTAssertEqual(SnippetImporter.detectKind(at: tsvURL), .csv)

        let tsvPlan = try SnippetImporter.prepareImport(from: tsvURL)
        XCTAssertEqual(tsvPlan.snippetCount, 1)
        XCTAssertEqual(tsvPlan.groups.first?.snippets.first?.triggerKeyword, ";ty")
        XCTAssertEqual(tsvPlan.groups.first?.snippets.first?.replacementText, "Thank you!")
    }

    func testCSVRejectsInvalidMapping() throws {
        let url = tempDir.appendingPathComponent("two-col.csv")
        try Data("trigger,body\n;a,Alpha\n".utf8).write(to: url)

        let invalid = SnippetImporter.CSVMapping(triggerColumn: 0, replacementColumn: 0)
        XCTAssertFalse(invalid.isValid)
        XCTAssertThrowsError(try SnippetImporter.prepareImport(from: url, csvMapping: invalid)) { error in
            XCTAssertEqual(error as? CSVImporter.ImportError, .invalidMapping)
        }
    }

    // MARK: - Alfred .alfredsnippets ZIP Archive

    func testAlfredArchiveImportSupportsStoreAndDeflateWithPrefixSuffixAndMacros() throws {
        let plistXML = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
            <key>snippetkeywordprefix</key>
            <string>;</string>
            <key>snippetkeywordsuffix</key>
            <string>!</string>
        </dict>
        </plist>
        """
        let snippetA = """
        {"alfredsnippet":{"snippet":"Dear {cursor},\\nCopied: {clipboard}","uid":"1","name":"Letter","keyword":"ltr","dontautoexpand":false}}
        """
        let snippetB = """
        {"alfredsnippet":{"snippet":"Disabled snippet","uid":"2","name":"Paused","keyword":"off","dontautoexpand":true}}
        """
        let archiveData = try makeZipArchive(entries: [
            (name: "info.plist", data: Data(plistXML.utf8), deflate: false),
            (name: "Letter [1].json", data: Data(snippetA.utf8), deflate: true),
            (name: "Paused [2].json", data: Data(snippetB.utf8), deflate: false),
            (name: "__MACOSX/._Letter [1].json", data: Data([0x00, 0x05, 0x16]), deflate: false)
        ])

        let archiveURL = tempDir.appendingPathComponent("Team Pack.alfredsnippets")
        try archiveData.write(to: archiveURL)

        XCTAssertEqual(SnippetImporter.detectKind(at: archiveURL), .alfred)

        let plan = try SnippetImporter.prepareImport(from: archiveURL)
        XCTAssertEqual(plan.kind, .alfred)
        XCTAssertEqual(plan.groups.count, 1)
        XCTAssertEqual(plan.groups[0].name, "Team Pack")
        XCTAssertEqual(plan.snippetCount, 2)

        let letter = try XCTUnwrap(plan.groups[0].snippets.first(where: { $0.title == "Letter" }))
        XCTAssertEqual(letter.triggerKeyword, ";ltr!")
        XCTAssertEqual(letter.replacementText, "Dear {{cursor}},\nCopied: {{clipboard}}")
        XCTAssertTrue(letter.enabled)

        let paused = try XCTUnwrap(plan.groups[0].snippets.first(where: { $0.title == "Paused" }))
        XCTAssertEqual(paused.triggerKeyword, ";off!")
        XCTAssertFalse(paused.enabled)
    }

    func testAlfredArchiveRejectsZipSlipAndZipBomb() throws {
        // Zip-slip path traversal
        let traversalZip = try makeZipArchive(entries: [
            (name: "../evil.json", data: Data("{}".utf8), deflate: false)
        ])
        let traversalURL = tempDir.appendingPathComponent("traversal.alfredsnippets")
        try traversalZip.write(to: traversalURL)

        XCTAssertThrowsError(try AlfredImporter.importArchive(traversalURL)) { error in
            XCTAssertEqual(error as? AlfredImporter.ImportError, .unsafeArchivePath(traversalURL.path))
        }

        // Zip-bomb: highly compressible payload exceeding tight maxAggregateBytes
        let hugePayload = Data(repeating: UInt8(ascii: "A"), count: 128 * 1024)
        let bombZip = try makeZipArchive(entries: [
            (name: "bomb.json", data: hugePayload, deflate: true)
        ])
        let bombURL = tempDir.appendingPathComponent("bomb.alfredsnippets")
        try bombZip.write(to: bombURL)

        let tightLimits = SnippetImporter.ResourceLimits(
            maxFileCount: 10,
            maxAggregateBytes: 16 * 1024,
            maxSnippetCount: 100
        )
        XCTAssertThrowsError(try AlfredImporter.importArchive(bombURL, limits: tightLimits)) { error in
            XCTAssertEqual(error as? SnippetImporter.ImportError, .resourceLimitExceeded(.aggregateBytes))
        }
    }

    // MARK: - Adversarial Resource Limits

    func testResourceLimitsEnforcedAcrossNewImporters() throws {
        let twoSnippetsLimit = SnippetImporter.ResourceLimits(
            maxFileCount: 10,
            maxAggregateBytes: 1024 * 1024,
            maxSnippetCount: 1
        )

        // Raycast JSON exceeding snippet count
        let raycastJSON = """
        [
          {"name":"One","text":"1","keyword":";1"},
          {"name":"Two","text":"2","keyword":";2"}
        ]
        """
        let raycastURL = tempDir.appendingPathComponent("raycast-limit.json")
        try Data(raycastJSON.utf8).write(to: raycastURL)
        XCTAssertThrowsError(try SnippetImporter.prepareImport(from: raycastURL, limits: twoSnippetsLimit)) { error in
            XCTAssertEqual(error as? SnippetImporter.ImportError, .resourceLimitExceeded(.snippetCount))
        }

        // CSV exceeding snippet count
        let csvURL = tempDir.appendingPathComponent("csv-limit.csv")
        try Data("trigger,replacement\n;1,One\n;2,Two\n".utf8).write(to: csvURL)
        XCTAssertThrowsError(try SnippetImporter.prepareImport(from: csvURL, limits: twoSnippetsLimit)) { error in
            XCTAssertEqual(error as? SnippetImporter.ImportError, .resourceLimitExceeded(.snippetCount))
        }

        // DevType JSON exceeding snippet count
        let doc = SnippetDocument(groups: [
            SnippetGroup(name: "G", snippets: [
                SnippetModel(title: "1", triggerKeyword: ";1", replacementText: "One"),
                SnippetModel(title: "2", triggerKeyword: ";2", replacementText: "Two")
            ])
        ])
        let devTypeURL = tempDir.appendingPathComponent("devtype-limit.json")
        try JSONEncoder().encode(doc).write(to: devTypeURL)
        XCTAssertThrowsError(try SnippetImporter.prepareImport(from: devTypeURL, limits: twoSnippetsLimit)) { error in
            XCTAssertEqual(error as? SnippetImporter.ImportError, .resourceLimitExceeded(.snippetCount))
        }
    }

    // MARK: - In-Memory ZIP Fixture Builder

    private func makeZipArchive(
        entries: [(name: String, data: Data, deflate: Bool)]
    ) throws -> Data {
        var archive = Data()
        var centralDirectory = Data()

        for entry in entries {
            let nameData = Data(entry.name.utf8)
            let localOffset = UInt32(archive.count)
            let method: UInt16 = entry.deflate ? 8 : 0
            let payload: Data = entry.deflate ? try deflateRaw(entry.data) : entry.data

            // Local file header
            appendUInt32LE(&archive, 0x04034b50)
            appendUInt16LE(&archive, 20)
            appendUInt16LE(&archive, 0)
            appendUInt16LE(&archive, method)
            appendUInt16LE(&archive, 0)
            appendUInt16LE(&archive, 0)
            appendUInt32LE(&archive, 0) // CRC-32 unused by reader
            appendUInt32LE(&archive, UInt32(payload.count))
            appendUInt32LE(&archive, UInt32(entry.data.count))
            appendUInt16LE(&archive, UInt16(nameData.count))
            appendUInt16LE(&archive, 0)
            archive.append(nameData)
            archive.append(payload)

            // Central directory header
            appendUInt32LE(&centralDirectory, 0x02014b50)
            appendUInt16LE(&centralDirectory, 20)
            appendUInt16LE(&centralDirectory, 20)
            appendUInt16LE(&centralDirectory, 0)
            appendUInt16LE(&centralDirectory, method)
            appendUInt16LE(&centralDirectory, 0)
            appendUInt16LE(&centralDirectory, 0)
            appendUInt32LE(&centralDirectory, 0)
            appendUInt32LE(&centralDirectory, UInt32(payload.count))
            appendUInt32LE(&centralDirectory, UInt32(entry.data.count))
            appendUInt16LE(&centralDirectory, UInt16(nameData.count))
            appendUInt16LE(&centralDirectory, 0)
            appendUInt16LE(&centralDirectory, 0)
            appendUInt16LE(&centralDirectory, 0)
            appendUInt16LE(&centralDirectory, 0)
            appendUInt32LE(&centralDirectory, 0)
            appendUInt32LE(&centralDirectory, localOffset)
            centralDirectory.append(nameData)
        }

        let cdOffset = UInt32(archive.count)
        let cdSize = UInt32(centralDirectory.count)
        archive.append(centralDirectory)

        // End of central directory record
        appendUInt32LE(&archive, 0x06054b50)
        appendUInt16LE(&archive, 0)
        appendUInt16LE(&archive, 0)
        appendUInt16LE(&archive, UInt16(entries.count))
        appendUInt16LE(&archive, UInt16(entries.count))
        appendUInt32LE(&archive, cdSize)
        appendUInt32LE(&archive, cdOffset)
        appendUInt16LE(&archive, 0)

        return archive
    }

    private func deflateRaw(_ input: Data) throws -> Data {
        if input.isEmpty { return Data() }
        let dstCapacity = max(64, input.count + 64)
        var dstBuffer = [UInt8](repeating: 0, count: dstCapacity)
        let compressedSize: Int = input.withUnsafeBytes { rawSrc in
            guard let srcPtr = rawSrc.bindMemory(to: UInt8.self).baseAddress else { return 0 }
            return dstBuffer.withUnsafeMutableBufferPointer { dstPtr in
                compression_encode_buffer(
                    dstPtr.baseAddress!,
                    dstCapacity,
                    srcPtr,
                    input.count,
                    nil,
                    COMPRESSION_ZLIB
                )
            }
        }
        XCTAssertGreaterThan(compressedSize, 0)
        return Data(dstBuffer.prefix(compressedSize))
    }

    private func appendUInt16LE(_ data: inout Data, _ value: UInt16) {
        data.append(UInt8(value & 0xFF))
        data.append(UInt8((value >> 8) & 0xFF))
    }

    private func appendUInt32LE(_ data: inout Data, _ value: UInt32) {
        data.append(UInt8(value & 0xFF))
        data.append(UInt8((value >> 8) & 0xFF))
        data.append(UInt8((value >> 16) & 0xFF))
        data.append(UInt8((value >> 24) & 0xFF))
    }
}
