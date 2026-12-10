import XCTest
@testable import ExpanderEngine

final class DevTypeJSONImporterTests: XCTestCase {

    // MARK: - Helpers

    private func makeTempDir(_ label: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-json-import-\(label)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func removeTempDir(_ dir: URL) {
        try? FileManager.default.removeItem(at: dir)
    }

    private func writeJSON(_ data: Data, named fileName: String = "export.json", in dir: URL) throws -> URL {
        let url = dir.appendingPathComponent(fileName)
        try data.write(to: url)
        return url
    }

    // MARK: - Detection

    func testDetectKindRecognizesJSONAsDevType() throws {
        let dir = try makeTempDir("detect")
        defer { removeTempDir(dir) }
        let file = try writeJSON(Data("{}".utf8), named: "library.json", in: dir)
        XCTAssertEqual(SnippetImporter.detectKind(at: file), .devType)
    }

    // MARK: - Round-trip export -> prepare -> preview -> commit

    func testRoundTripExportAndMergePreservesMetadataTagsAppScopesAndAITransform() throws {
        let dir = try makeTempDir("roundtrip")
        defer { removeTempDir(dir) }

        let incomingSnippet = SnippetModel(
            title: "Rewrite Friendly",
            label: "Friendly",
            triggerKeyword: ";friendly",
            replacementText: "Please rewrite warmly.",
            isCaseSensitive: true,
            propagateCase: false,
            requireWordBoundary: false,
            isPlainText: true,
            enabled: true,
            tags: ["ai", "email"],
            includeApps: ["com.apple.mail"],
            excludeApps: ["com.apple.Terminal"],
            aiTransform: "rewrite.friendly"
        )
        let incomingGroup = SnippetGroup(
            name: "Engineering",
            enabled: false,
            symbol: "hammer.fill",
            colorHex: "#FF5500",
            includeApps: ["com.apple.dt.Xcode"],
            excludeApps: ["com.apple.Safari"],
            snippets: [incomingSnippet]
        )

        let exportedData = try SnippetStore.exportLibraryData(groups: [incomingGroup])
        let exportURL = try writeJSON(exportedData, in: dir)

        let plan = try SnippetImporter.prepareImport(from: exportURL)
        XCTAssertEqual(plan.kind, .devType)
        XCTAssertEqual(plan.groupCount, 1)
        XCTAssertEqual(plan.snippetCount, 1)

        let preview = SnippetStore.previewImport(plan, against: [])
        XCTAssertEqual(preview.newCount, 1)
        XCTAssertEqual(preview.updateCount, 0)
        XCTAssertEqual(preview.conflictCount, 0)

        let store = SnippetStore(fileURL: dir.appendingPathComponent("store/snippets.json"))
        let (_, summary) = store.commitImport(plan, mode: .merge)
        XCTAssertTrue(summary.outcome.didSave)
        XCTAssertEqual(summary.snippetsAdded, 1)

        let savedGroup = try XCTUnwrap(store.loadGroups().first { $0.name == "Engineering" })
        XCTAssertEqual(savedGroup.enabled, false)
        XCTAssertEqual(savedGroup.symbol, "hammer.fill")
        XCTAssertEqual(savedGroup.colorHex, "#FF5500")
        XCTAssertEqual(savedGroup.includeApps, ["com.apple.dt.Xcode"])
        XCTAssertEqual(savedGroup.excludeApps, ["com.apple.Safari"])

        let savedSnippet = try XCTUnwrap(savedGroup.snippets.first)
        XCTAssertEqual(savedSnippet.triggerKeyword, ";friendly")
        XCTAssertEqual(savedSnippet.replacementText, "Please rewrite warmly.")
        XCTAssertEqual(savedSnippet.tags, ["ai", "email"])
        XCTAssertEqual(savedSnippet.includeApps, ["com.apple.mail"])
        XCTAssertEqual(savedSnippet.excludeApps, ["com.apple.Terminal"])
        XCTAssertEqual(savedSnippet.aiTransform, "rewrite.friendly")
    }

    func testMergeUpdatesAITransformOnMatchingTrigger() throws {
        let dir = try makeTempDir("merge-ai")
        defer { removeTempDir(dir) }

        let store = SnippetStore(fileURL: dir.appendingPathComponent("store/snippets.json"))
        let existing = SnippetGroup(
            name: "General",
            snippets: [
                SnippetModel(
                    title: "Fix Grammar",
                    triggerKeyword: ";fix",
                    replacementText: "Proofread this text.",
                    aiTransform: ""
                )
            ]
        )
        XCTAssertEqual(store.saveGroups([existing]), .saved)

        let incoming = SnippetGroup(
            name: "General",
            snippets: [
                SnippetModel(
                    title: "Fix Grammar",
                    triggerKeyword: ";fix",
                    replacementText: "Proofread this text.",
                    aiTransform: "proofread"
                )
            ]
        )
        let exportURL = try writeJSON(try SnippetStore.exportLibraryData(groups: [incoming]), in: dir)
        let plan = try SnippetImporter.prepareImport(from: exportURL)
        let preview = store.previewImport(plan)
        XCTAssertEqual(preview.updateCount, 1)

        let (_, summary) = store.commitImport(plan, mode: .merge)
        XCTAssertTrue(summary.outcome.didSave)
        XCTAssertEqual(summary.snippetsUpdated, 1)

        let updated = try XCTUnwrap(
            store.loadGroups().first(where: { $0.name == "General" })?.snippets.first(where: { $0.triggerKeyword == ";fix" })
        )
        XCTAssertEqual(updated.aiTransform, "proofread")
    }

    // MARK: - Schema version & malformed JSON

    func testRejectsNewerSchemaVersion() throws {
        let dir = try makeTempDir("newer-schema")
        defer { removeTempDir(dir) }

        let futureVersion = SnippetDocument.currentSchemaVersion + 1
        let json = """
        {
          "schemaVersion": \(futureVersion),
          "groups": [],
          "secrets": []
        }
        """
        let url = try writeJSON(Data(json.utf8), in: dir)

        XCTAssertThrowsError(try SnippetImporter.prepareImport(from: url)) { error in
            XCTAssertEqual(
                error as? SnippetImporter.ImportError,
                .newerSchemaVersion(found: futureVersion, supported: SnippetDocument.currentSchemaVersion)
            )
        }
    }

    func testRejectsRandomNonDevTypeJSON() throws {
        let dir = try makeTempDir("random-json")
        defer { removeTempDir(dir) }

        let url = try writeJSON(Data(#"{"hello": "world", "items": [1, 2, 3]}"#.utf8), in: dir)

        XCTAssertThrowsError(try SnippetImporter.prepareImport(from: url)) { error in
            guard case DevTypeJSONImporter.ImportError.parseFailed = error else {
                return XCTFail("Expected DevTypeJSONImporter.ImportError.parseFailed, got \(error)")
            }
        }
    }

    // MARK: - Secrets exclusion

    func testExcludesSecretsAndEmitsSecretsExcludedNote() throws {
        let dir = try makeTempDir("secrets")
        defer { removeTempDir(dir) }

        let regular = SnippetModel(title: "Sig", triggerKeyword: ";sig", replacementText: "Best regards")
        let secret1 = SecretModel(title: "API Key")
        let secret2 = SecretModel(title: "DB Password")
        let document = SnippetDocument(
            groups: [SnippetGroup(name: "Work", snippets: [regular])],
            secrets: [secret1, secret2]
        )
        let data = try JSONEncoder().encode(document)
        let url = try writeJSON(data, in: dir)

        let plan = try SnippetImporter.prepareImport(from: url)
        XCTAssertEqual(plan.kind, .devType)
        XCTAssertEqual(plan.snippetCount, 1)
        XCTAssertTrue(plan.groups.flatMap(\.snippets).allSatisfy { !$0.isSecret })
        XCTAssertTrue(plan.notes.contains(.secretsExcluded(2)))
    }

    // MARK: - Image path validation

    func testValidatesImagePathsAndSkipsMissingImageOnlySnippets() throws {
        let dir = try makeTempDir("images")
        defer { removeTempDir(dir) }

        let imageStoreDir = dir.appendingPathComponent("Images", isDirectory: true)
        try FileManager.default.createDirectory(at: imageStoreDir, withIntermediateDirectories: true)
        let validImageName = "local-logo.png"
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: imageStoreDir.appendingPathComponent(validImageName))
        let imageStore = ImageAttachmentStore(directory: imageStoreDir)

        let validImageSnippet = SnippetModel(
            title: "Valid Image",
            triggerKeyword: ";logo",
            replacementText: "",
            imagePath: validImageName
        )
        let missingImageOnly = SnippetModel(
            title: "Other Mac Image",
            triggerKeyword: ";missing",
            replacementText: "",
            imagePath: "other-mac-file.png"
        )
        let missingImageWithText = SnippetModel(
            title: "Fallback Text",
            triggerKeyword: ";fallback",
            replacementText: "Fallback body",
            imagePath: "/Users/other-mac/Pictures/missing.png"
        )
        let data = try SnippetStore.exportLibraryData(groups: [
            SnippetGroup(name: "Media", snippets: [validImageSnippet, missingImageOnly, missingImageWithText])
        ])
        let url = try writeJSON(data, in: dir)

        let plan = try SnippetImporter.prepareImport(from: url, imageStore: imageStore)
        XCTAssertEqual(plan.snippetCount, 2)
        XCTAssertEqual(plan.imageCount, 1)
        XCTAssertTrue(plan.notes.contains(.imageMatchSkipped(1)))

        let snippets = plan.groups.flatMap(\.snippets)
        XCTAssertEqual(snippets.first(where: { $0.triggerKeyword == ";logo" })?.imagePath, validImageName)
        XCTAssertNil(snippets.first(where: { $0.triggerKeyword == ";missing" }))
        let fallback = try XCTUnwrap(snippets.first(where: { $0.triggerKeyword == ";fallback" }))
        XCTAssertEqual(fallback.imagePath, "")
        XCTAssertEqual(fallback.replacementText, "Fallback body")
    }

    // MARK: - Limits and ResourceBudget

    func testSkipsOversizedSnippetsAndEnforcesResourceBudget() throws {
        let dir = try makeTempDir("limits")
        defer { removeTempDir(dir) }

        let normal = SnippetModel(title: "OK", triggerKeyword: ";ok", replacementText: "fine")
        let oversized = SnippetModel(
            title: "Too Big",
            triggerKeyword: ";big",
            replacementText: String(repeating: "a", count: SnippetImporter.SnippetImportLimits.maxReplacementCharacters + 1)
        )
        let data = try SnippetStore.exportLibraryData(groups: [
            SnippetGroup(name: "General", snippets: [normal, oversized])
        ])
        let url = try writeJSON(data, in: dir)

        let plan = try SnippetImporter.prepareImport(from: url)
        XCTAssertEqual(plan.snippetCount, 1)
        XCTAssertEqual(plan.skippedOversized, 1)
        XCTAssertTrue(plan.notes.contains(.oversizedItemSkipped(1)))

        let tightSnippetLimits = SnippetImporter.ResourceLimits(
            maxFileCount: 10,
            maxAggregateBytes: 10 * 1024 * 1024,
            maxSnippetCount: 1
        )
        XCTAssertThrowsError(try SnippetImporter.prepareImport(from: url, limits: tightSnippetLimits)) { error in
            XCTAssertEqual(error as? SnippetImporter.ImportError, .resourceLimitExceeded(.snippetCount))
        }

        let tightByteLimits = SnippetImporter.ResourceLimits(
            maxFileCount: 10,
            maxAggregateBytes: 16,
            maxSnippetCount: 100
        )
        XCTAssertThrowsError(try SnippetImporter.prepareImport(from: url, limits: tightByteLimits)) { error in
            XCTAssertEqual(error as? SnippetImporter.ImportError, .resourceLimitExceeded(.aggregateBytes))
        }
    }
}
