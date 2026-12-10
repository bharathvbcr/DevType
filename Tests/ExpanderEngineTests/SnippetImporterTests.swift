import XCTest
@testable import ExpanderEngine

final class SnippetImporterTests: XCTestCase {

    private var espansoMatchDir: URL {
        Bundle.module.resourceURL!
            .appendingPathComponent("Fixtures/espanso/match", isDirectory: true)
    }

    // MARK: - Helpers

    private func makeTempDir(_ label: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-import-\(label)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func removeTempDir(_ dir: URL) {
        try? FileManager.default.removeItem(at: dir)
    }

    /// Writes a minimal TextExpander group plist (group_1.xml) into `dir`.
    private func writeTEGroupFile(to dir: URL, fileName: String = "group_1.xml") throws {
        let plist: [String: Any] = [
            "uuidString": UUID().uuidString,
            "name": "Test Group",
            "snippetPlists": [
                [
                    "uuidString": UUID().uuidString,
                    "abbreviation": ";sig",
                    "plainText": "Best regards",
                    "label": "Signature",
                    "snippetType": 0,
                    "abbreviationMode": 0,
                    "creationDate": Date(),
                    "modificationDate": Date()
                ]
            ]
        ]
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try data.write(to: dir.appendingPathComponent(fileName))
    }

    // MARK: - detectKind

    func testDetectKindTextExpanderByBundleExtension() throws {
        let dir = try makeTempDir("te-ext")
            .appendingPathComponent("Settings.textexpandersettings", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { removeTempDir(dir) }
        XCTAssertEqual(SnippetImporter.detectKind(at: dir), .textExpander)
    }

    func testDetectKindTextExpanderByGroupFiles() throws {
        let dir = try makeTempDir("te-group")
        defer { removeTempDir(dir) }
        try writeTEGroupFile(to: dir)
        XCTAssertEqual(SnippetImporter.detectKind(at: dir), .textExpander)
    }

    func testDetectKindEspansoByYAMLFile() throws {
        let file = espansoMatchDir.appendingPathComponent("base.yml")
        XCTAssertEqual(SnippetImporter.detectKind(at: file), .espanso)
    }

    func testDetectKindEspansoByRootWithMatchDir() throws {
        let dir = try makeTempDir("espanso-root")
        defer { removeTempDir(dir) }
        try FileManager.default.createDirectory(
            at: dir.appendingPathComponent("match", isDirectory: true),
            withIntermediateDirectories: true
        )
        XCTAssertEqual(SnippetImporter.detectKind(at: dir), .espanso)
    }

    func testDetectKindEspansoByYAMLChildren() {
        XCTAssertEqual(SnippetImporter.detectKind(at: espansoMatchDir), .espanso)
    }

    func testDetectKindUnrecognized() throws {
        let dir = try makeTempDir("empty")
        defer { removeTempDir(dir) }
        XCTAssertNil(SnippetImporter.detectKind(at: dir))
        XCTAssertNil(SnippetImporter.detectKind(at: dir.appendingPathComponent("missing")))
    }

    // MARK: - importFrom

    func testImportFromTextExpanderFolder() throws {
        let dir = try makeTempDir("te-import")
        defer { removeTempDir(dir) }
        try writeTEGroupFile(to: dir)

        let result = try SnippetImporter.importFrom(dir)
        XCTAssertEqual(result.kind, .textExpander)
        XCTAssertEqual(result.snippetCount, 1)
        XCTAssertEqual(result.imageCount, 0)
        XCTAssertEqual(result.groups.count, 1)
        XCTAssertEqual(result.groups[0].name, "Test Group")
        XCTAssertEqual(result.groups[0].snippets.first?.triggerKeyword, ";sig")
    }

    func testImportFromTextExpanderPreservesAdaptToCase() throws {
        let dir = try makeTempDir("te-case-modes")
        defer { removeTempDir(dir) }

        let plist: [String: Any] = [
            "uuidString": UUID().uuidString,
            "name": "Case Modes",
            "snippetPlists": [
                [
                    "uuidString": UUID().uuidString,
                    "abbreviation": ";exact",
                    "plainText": "exact match",
                    "label": "Case Sensitive",
                    "snippetType": 0,
                    "abbreviationMode": 0,
                    "creationDate": Date(),
                    "modificationDate": Date()
                ],
                [
                    "uuidString": UUID().uuidString,
                    "abbreviation": ";adapt",
                    "plainText": "adapted text",
                    "label": "Adapt To Case",
                    "snippetType": 0,
                    "abbreviationMode": 1,
                    "creationDate": Date(),
                    "modificationDate": Date()
                ],
                [
                    "uuidString": UUID().uuidString,
                    "abbreviation": ";ignore",
                    "plainText": "ignored case",
                    "label": "Ignore Case",
                    "snippetType": 0,
                    "abbreviationMode": 2,
                    "creationDate": Date(),
                    "modificationDate": Date()
                ]
            ]
        ]
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try data.write(to: dir.appendingPathComponent("group_1.xml"))

        let result = try SnippetImporter.importFrom(dir)
        let snippetsByTrigger = Dictionary(
            uniqueKeysWithValues: result.groups[0].snippets.map { ($0.triggerKeyword, $0) }
        )

        let exact = try XCTUnwrap(snippetsByTrigger[";exact"])
        XCTAssertTrue(exact.isCaseSensitive)
        XCTAssertFalse(exact.propagateCase)

        let adapt = try XCTUnwrap(snippetsByTrigger[";adapt"])
        XCTAssertFalse(adapt.isCaseSensitive)
        XCTAssertTrue(adapt.propagateCase)

        let ignore = try XCTUnwrap(snippetsByTrigger[";ignore"])
        XCTAssertFalse(ignore.isCaseSensitive)
        XCTAssertFalse(ignore.propagateCase)
    }

    func testImportFromEspansoEmitsCategorizedSkipNotes() throws {
        let dir = try makeTempDir("espanso-categorized-skips")
        defer { removeTempDir(dir) }
        let store = ImageAttachmentStore(directory: try makeTempDir("img-store-skips"))
        defer { removeTempDir(store.imagesDirectory) }

        let yaml = """
        matches:
          - trigger: ":ok"
            replace: "Static replacement"
          - trigger: ":form"
            form: "Hello [[name]]"
          - trigger: ":var"
            replace: "Value: {{custom}}"
            vars:
              - name: custom
                type: echo
                params:
                  echo: "hi"
          - trigger: ":unresolvable"
            replace: "Hello {{unknown_var}}"
          - regex: ":re(?P<num>\\\\d+)"
            replace: "Regex"
          - trigger: ":html"
            html: "<b>Bold</b>"
          - trigger: ""
            replace: "Missing trigger"
        """
        let file = dir.appendingPathComponent("mixed.yml")
        try yaml.write(to: file, atomically: true, encoding: .utf8)

        let result = try SnippetImporter.importFrom(file, imageStore: store)
        XCTAssertEqual(result.snippetCount, 1)
        XCTAssertEqual(
            result.notes,
            [
                .skippedForm(1),
                .skippedVars(2),
                .skippedRegex(1),
                .skippedHtml(1),
                .skippedInvalidOrUnsafe(1)
            ]
        )

        let plan = try SnippetImporter.prepareImport(from: file, imageStore: store)
        XCTAssertEqual(plan.notes, result.notes)
    }

    func testImportFromEspansoMatchDir() throws {
        let store = ImageAttachmentStore(directory: try makeTempDir("img-store"))
        defer { removeTempDir(store.imagesDirectory) }

        let result = try SnippetImporter.importFrom(espansoMatchDir, imageStore: store)
        XCTAssertEqual(result.kind, .espanso)
        XCTAssertGreaterThan(result.snippetCount, 0)
        XCTAssertEqual(result.imageCount, 0)
        XCTAssertFalse(result.groups.isEmpty)
        XCTAssertFalse(result.notes.isEmpty) // vars-skips produce a note
    }

    func testImportFromSingleYAMLFile() throws {
        let store = ImageAttachmentStore(directory: try makeTempDir("img-store"))
        defer { removeTempDir(store.imagesDirectory) }

        let file = espansoMatchDir.appendingPathComponent("base.yml")
        let result = try SnippetImporter.importFrom(file, imageStore: store)
        XCTAssertEqual(result.kind, .espanso)
        XCTAssertEqual(result.groups.count, 1)
        XCTAssertEqual(result.groups[0].name, "base")
    }

    func testImportFromUnrecognizedThrows() throws {
        let dir = try makeTempDir("empty")
        defer { removeTempDir(dir) }
        XCTAssertThrowsError(try SnippetImporter.importFrom(dir)) { error in
            guard case SnippetImporter.ImportError.unrecognizedSource = error else {
                return XCTFail("expected unrecognizedSource, got \(error)")
            }
        }
    }

    func testImportFromMissingPathThrows() throws {
        let missing = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-missing-\(UUID().uuidString)")
        XCTAssertThrowsError(try SnippetImporter.importFrom(missing)) { error in
            guard case SnippetImporter.ImportError.pathNotFound = error else {
                return XCTFail("expected pathNotFound, got \(error)")
            }
        }
    }

    // MARK: - Store integration

    func testStoreImportSnippetsMergesGroups() throws {
        let teDir = try makeTempDir("te-store")
        defer { removeTempDir(teDir) }
        try writeTEGroupFile(to: teDir)

        let storeFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-store-\(UUID().uuidString)/snippets.json")
        let store = SnippetStore(fileURL: storeFile)
        defer { removeTempDir(storeFile.deletingLastPathComponent()) }

        let result = try store.importSnippets(from: teDir)
        XCTAssertEqual(result.kind, .textExpander)
        let imported = store.loadGroups().first { $0.name == "Test Group" }
        XCTAssertEqual(imported?.snippets.count, 1)
    }
}
