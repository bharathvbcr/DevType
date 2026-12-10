import Foundation
import XCTest
@testable import ExpanderEngine

final class DevTypeJSONImporterTests: XCTestCase {
    private func makeTemporaryDirectory(_ label: String) throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("DevTypeJSONImport-\(label)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private func makeStore(in directory: URL, name: String) -> SnippetStore {
        SnippetStore(fileURL: directory.appendingPathComponent("\(name)-snippets.json"))
    }

    func testDetectKindRecognizesDevTypeJSONFiles() throws {
        let directory = try makeTemporaryDirectory("detect")
        defer { try? FileManager.default.removeItem(at: directory) }

        let jsonURL = directory.appendingPathComponent("library.json")
        try "{}".write(to: jsonURL, atomically: true, encoding: .utf8)

        XCTAssertEqual(SnippetImporter.detectKind(at: jsonURL), .devType)
    }

    func testRoundTripExportImportPreservesGroupsSnippetsAndAITransform() throws {
        let directory = try makeTemporaryDirectory("roundtrip")
        defer { try? FileManager.default.removeItem(at: directory) }

        let exportedGroups = [
            SnippetGroup(
                name: "Engineering",
                symbol: "terminal",
                snippets: [
                    SnippetModel(
                        title: "PR Template",
                        triggerKeyword: ":pr",
                        replacementText: "## Summary\n- ",
                        tags: ["git", "review"],
                        includeApps: ["com.apple.dt.Xcode"],
                        aiTransform: "Summarize the git diff concisely."
                    ),
                    SnippetModel(
                        title: "LGTM",
                        triggerKeyword: ":lgtm",
                        replacementText: "Looks good to me!"
                    )
                ]
            ),
            SnippetGroup(
                name: "Support",
                symbol: "bubble.left",
                snippets: [
                    SnippetModel(
                        title: "Greeting",
                        triggerKeyword: ":hi",
                        replacementText: "Hello there!"
                    )
                ]
            )
        ]

        let exportData = try SnippetStore.exportLibraryData(groups: exportedGroups)
        let sourceURL = directory.appendingPathComponent("devtype-export.json")
        try exportData.write(to: sourceURL, options: .atomic)

        let imageStore = ImageAttachmentStore(directory: directory.appendingPathComponent("Images", isDirectory: true))
        let plan = try SnippetImporter.prepareImport(from: sourceURL, imageStore: imageStore)
        XCTAssertEqual(plan.kind, .devType)
        XCTAssertEqual(plan.groupCount, 2)
        XCTAssertEqual(plan.snippetCount, 3)
        XCTAssertTrue(plan.notes.isEmpty)

        let store = makeStore(in: directory, name: "roundtrip")
        XCTAssertEqual(store.saveGroups([]), .saved)
        let (_, summary) = store.commitImport(plan, mode: .merge)
        XCTAssertEqual(summary.outcome, .saved)
        XCTAssertEqual(summary.snippetsAdded, 3)

        let loaded = store.loadGroups()
        let engineering = try XCTUnwrap(loaded.first(where: { $0.name == "Engineering" }))
        let prSnippet = try XCTUnwrap(engineering.snippets.first(where: { $0.triggerKeyword == ":pr" }))
        XCTAssertEqual(prSnippet.title, "PR Template")
        XCTAssertEqual(prSnippet.tags, ["git", "review"])
        XCTAssertEqual(prSnippet.includeApps, ["com.apple.dt.Xcode"])
        XCTAssertEqual(prSnippet.aiTransform, "Summarize the git diff concisely.")
    }

    func testNewerSchemaVersionFailsClosed() throws {
        let directory = try makeTemporaryDirectory("schema")
        defer { try? FileManager.default.removeItem(at: directory) }

        let futureVersion = SnippetDocument.currentSchemaVersion + 5
        let json = """
        {
          "schemaVersion": \(futureVersion),
          "groups": []
        }
        """
        let sourceURL = directory.appendingPathComponent("future.json")
        try json.write(to: sourceURL, atomically: true, encoding: .utf8)

        XCTAssertThrowsError(try SnippetImporter.prepareImport(from: sourceURL)) { error in
            XCTAssertEqual(
                error as? DevTypeJSONImporter.ImportError,
                .newerSchemaVersion(futureVersion)
            )
        }
    }

    func testMalformedOrUnrelatedJSONThrowsParseFailed() throws {
        let directory = try makeTemporaryDirectory("malformed")
        defer { try? FileManager.default.removeItem(at: directory) }

        let malformedURL = directory.appendingPathComponent("broken.json")
        try "{not valid json".write(to: malformedURL, atomically: true, encoding: .utf8)

        XCTAssertThrowsError(try SnippetImporter.prepareImport(from: malformedURL)) { error in
            XCTAssertEqual(
                error as? DevTypeJSONImporter.ImportError,
                .parseFailed(malformedURL.path)
            )
        }

        let unrelatedURL = directory.appendingPathComponent("unrelated.json")
        try "{\"hello\": \"world\"}".write(to: unrelatedURL, atomically: true, encoding: .utf8)

        XCTAssertThrowsError(try SnippetImporter.prepareImport(from: unrelatedURL)) { error in
            XCTAssertEqual(
                error as? DevTypeJSONImporter.ImportError,
                .parseFailed(unrelatedURL.path)
            )
        }
    }

    func testSecretsAreExcludedFromImportPlanAndEmitNote() throws {
        let directory = try makeTemporaryDirectory("secrets")
        defer { try? FileManager.default.removeItem(at: directory) }

        let document = SnippetDocument(
            groups: [
                SnippetGroup(
                    name: "General",
                    snippets: [
                        SnippetModel(
                            title: "Public",
                            triggerKeyword: ":pub",
                            replacementText: "hello"
                        )
                    ]
                )
            ],
            secrets: [
                SecretModel(title: "API Key", label: "prod"),
                SecretModel(title: "DB Password", label: "staging")
            ]
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(document)
        let sourceURL = directory.appendingPathComponent("with-secrets.json")
        try data.write(to: sourceURL, options: .atomic)

        let plan = try SnippetImporter.prepareImport(from: sourceURL)
        XCTAssertEqual(plan.snippetCount, 1)
        XCTAssertEqual(plan.groups.flatMap(\.snippets).map(\.triggerKeyword), [":pub"])
        XCTAssertTrue(plan.groups.flatMap(\.snippets).allSatisfy { !$0.isSecret })
        XCTAssertTrue(plan.notes.contains(.secretsExcluded(2)))
    }

    func testMissingLocalImagesAreValidatedAndValidImagesArePreserved() throws {
        let directory = try makeTemporaryDirectory("images")
        defer { try? FileManager.default.removeItem(at: directory) }

        let imagesDir = directory.appendingPathComponent("Images", isDirectory: true)
        try FileManager.default.createDirectory(at: imagesDir, withIntermediateDirectories: true)
        let validImageName = "valid.png"
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: imagesDir.appendingPathComponent(validImageName))
        let imageStore = ImageAttachmentStore(directory: imagesDir)

        let document = SnippetDocument(
            groups: [
                SnippetGroup(
                    name: "Assets",
                    snippets: [
                        SnippetModel(
                            title: "Valid Image",
                            triggerKeyword: ":imgok",
                            replacementText: "",
                            imagePath: validImageName
                        ),
                        SnippetModel(
                            title: "Missing Image Only",
                            triggerKeyword: ":imgmissing",
                            replacementText: "",
                            imagePath: "nonexistent.png"
                        ),
                        SnippetModel(
                            title: "Text Plus Missing Image",
                            triggerKeyword: ":imgtext",
                            replacementText: "fallback body",
                            imagePath: "also-missing.png"
                        )
                    ]
                )
            ]
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let sourceURL = directory.appendingPathComponent("images.json")
        try encoder.encode(document).write(to: sourceURL, options: .atomic)

        let plan = try SnippetImporter.prepareImport(from: sourceURL, imageStore: imageStore)
        XCTAssertEqual(plan.snippetCount, 2)
        XCTAssertEqual(plan.imageCount, 1)
        XCTAssertTrue(plan.notes.contains(.missingImageSkipped(2)))

        let snippets = plan.groups.flatMap(\.snippets)
        XCTAssertEqual(snippets.first(where: { $0.triggerKeyword == ":imgok" })?.imagePath, validImageName)
        XCTAssertNil(snippets.first(where: { $0.triggerKeyword == ":imgmissing" }))
        let fallback = try XCTUnwrap(snippets.first(where: { $0.triggerKeyword == ":imgtext" }))
        XCTAssertEqual(fallback.imagePath, "")
        XCTAssertEqual(fallback.replacementText, "fallback body")
    }

    func testOversizedSnippetIsSkippedWithNote() throws {
        let directory = try makeTemporaryDirectory("oversized")
        defer { try? FileManager.default.removeItem(at: directory) }

        let hugeBody = String(repeating: "x", count: SnippetImporter.SnippetImportLimits.maxReplacementCharacters + 10)
        let document = SnippetDocument(
            groups: [
                SnippetGroup(
                    name: "General",
                    snippets: [
                        SnippetModel(title: "Normal", triggerKeyword: ":ok", replacementText: "fine"),
                        SnippetModel(title: "Huge", triggerKeyword: ":huge", replacementText: hugeBody)
                    ]
                )
            ]
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let sourceURL = directory.appendingPathComponent("oversized.json")
        try encoder.encode(document).write(to: sourceURL, options: .atomic)

        let plan = try SnippetImporter.prepareImport(from: sourceURL)
        XCTAssertEqual(plan.snippetCount, 1)
        XCTAssertEqual(plan.groups.flatMap(\.snippets).map(\.triggerKeyword), [":ok"])
        XCTAssertTrue(plan.notes.contains(.oversizedItemSkipped(1)))
    }

    func testMergePreservesAndDetectsAITransformChanges() throws {
        let directory = try makeTemporaryDirectory("aitransform")
        defer { try? FileManager.default.removeItem(at: directory) }

        let store = makeStore(in: directory, name: "aitransform")
        let existing = [
            SnippetGroup(
                name: "AI",
                snippets: [
                    SnippetModel(
                        title: "Polish",
                        triggerKeyword: ":polish",
                        replacementText: "Draft",
                        aiTransform: "Fix grammar."
                    )
                ]
            )
        ]
        XCTAssertEqual(store.saveGroups(existing), .saved)

        // Identical import -> unchanged.
        let sameURL = directory.appendingPathComponent("same.json")
        try SnippetStore.exportLibraryData(groups: existing).write(to: sameURL, options: .atomic)
        let samePlan = try SnippetImporter.prepareImport(from: sameURL)
        let (_, sameSummary) = store.commitImport(samePlan, mode: .merge)
        XCTAssertEqual(sameSummary.snippetsUnchanged, 1)
        XCTAssertEqual(sameSummary.snippetsUpdated, 0)

        // Updated aiTransform -> updated and persisted.
        var modified = existing
        modified[0].snippets[0].aiTransform = "Rewrite concisely for executives."
        let updatedURL = directory.appendingPathComponent("updated.json")
        try SnippetStore.exportLibraryData(groups: modified).write(to: updatedURL, options: .atomic)
        let updatedPlan = try SnippetImporter.prepareImport(from: updatedURL)
        let (_, updatedSummary) = store.commitImport(updatedPlan, mode: .merge)
        XCTAssertEqual(updatedSummary.snippetsUpdated, 1)
        XCTAssertEqual(updatedSummary.snippetsUnchanged, 0)

        let saved = try XCTUnwrap(store.loadGroups().first?.snippets.first)
        XCTAssertEqual(saved.aiTransform, "Rewrite concisely for executives.")
    }

    func testFilteredImportPlanCommitsOnlySelectedSubsetWithoutReReadingDisk() throws {
        let directory = try makeTemporaryDirectory("filtered")
        defer { try? FileManager.default.removeItem(at: directory) }

        let keepSnippet = SnippetModel(title: "Keep", triggerKeyword: ":keep", replacementText: "kept")
        let dropSnippet = SnippetModel(title: "Drop", triggerKeyword: ":drop", replacementText: "dropped")
        let dropGroupSnippet = SnippetModel(title: "Drop Group", triggerKeyword: ":dropgrp", replacementText: "gone")

        let sourceURL = directory.appendingPathComponent("subset.json")
        try SnippetStore.exportLibraryData(groups: [
            SnippetGroup(name: "Work", snippets: [keepSnippet, dropSnippet]),
            SnippetGroup(name: "Personal", snippets: [dropGroupSnippet])
        ]).write(to: sourceURL, options: .atomic)

        let plan = try SnippetImporter.prepareImport(from: sourceURL)
        // Remove source file before filtering and committing to prove single-parse in-memory filtering.
        try FileManager.default.removeItem(at: sourceURL)

        let filtered = plan.filtered(selectedSnippetIDs: [keepSnippet.id])
        XCTAssertEqual(filtered.kind, .devType)
        XCTAssertEqual(filtered.groupCount, 1)
        XCTAssertEqual(filtered.snippetCount, 1)
        XCTAssertEqual(filtered.groups.first?.name, "Work")
        XCTAssertEqual(filtered.groups.first?.snippets.map(\.id), [keepSnippet.id])

        let store = makeStore(in: directory, name: "filtered")
        XCTAssertEqual(store.saveGroups([]), .saved)
        let (_, summary) = store.commitImport(filtered, mode: .merge)
        XCTAssertEqual(summary.outcome, .saved)
        XCTAssertEqual(summary.snippetsAdded, 1)

        let committed = store.loadGroups()
        XCTAssertEqual(committed.map(\.name), ["Work"])
        XCTAssertEqual(committed.flatMap(\.snippets).map(\.triggerKeyword), [":keep"])
    }
}
