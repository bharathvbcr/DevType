import AppKit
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

    // MARK: - TextExpander pictures & group app rules

    private func writeTEGroupPlist(
        to dir: URL,
        fileName: String,
        name: String,
        extraGroupFields: [String: Any] = [:],
        snippets: [[String: Any]]
    ) throws {
        var plist: [String: Any] = [
            "uuidString": UUID().uuidString,
            "name": name,
            "snippetPlists": snippets
        ]
        for (key, value) in extraGroupFields {
            plist[key] = value
        }
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try data.write(to: dir.appendingPathComponent(fileName))
    }

    func testTextExpanderPicturePreviewStagingAndCommitMaterialization() throws {
        let teDir = try makeTempDir("te-picture-stage")
        defer { removeTempDir(teDir) }
        let imageStoreDir = try makeTempDir("te-picture-store")
        defer { removeTempDir(imageStoreDir) }
        let imageStore = ImageAttachmentStore(directory: imageStoreDir)

        let pngData = try TestPNG.makePNGData()
        try writeTEGroupPlist(
            to: teDir,
            fileName: "group_1.xml",
            name: "Pictures",
            snippets: [
                [
                    "uuidString": UUID().uuidString,
                    "abbreviation": ";logo",
                    "plainText": "",
                    "label": "Company Logo",
                    "snippetType": TEImporter.TESnippetType.picture.rawValue,
                    "pictureData": pngData,
                    "abbreviationMode": 0
                ]
            ]
        )

        let plan = try SnippetImporter.prepareImport(from: teDir, imageStore: imageStore)
        XCTAssertEqual(plan.kind, .textExpander)
        XCTAssertEqual(plan.snippetCount, 1)
        XCTAssertEqual(plan.imageCount, 1)
        XCTAssertTrue(plan.notes.contains(.imageMatchImported(1)))
        XCTAssertTrue(plan.diagnostics.isEmpty)

        let previewSnippet = try XCTUnwrap(plan.groups.first?.snippets.first)
        XCTAssertTrue(previewSnippet.isImageSnippet)
        XCTAssertTrue(previewSnippet.imagePath.hasPrefix("devtype-import-stage:"))
        let filesBeforeCommit = (try? FileManager.default.contentsOfDirectory(atPath: imageStoreDir.path)) ?? []
        XCTAssertTrue(filesBeforeCommit.isEmpty, "Preview staging must not write files to ImageAttachmentStore")

        let storeFile = try makeTempDir("te-picture-library").appendingPathComponent("snippets.json")
        defer { removeTempDir(storeFile.deletingLastPathComponent()) }
        let store = SnippetStore(fileURL: storeFile)

        let (committedResult, summary) = store.commitImport(plan, mode: .merge)
        XCTAssertTrue(summary.outcome.didSave)
        XCTAssertEqual(committedResult.imageCount, 1)

        let storedSnippet = try XCTUnwrap(store.loadGroups().first { $0.name == "Pictures" }?.snippets.first)
        XCTAssertTrue(storedSnippet.isImageSnippet)
        XCTAssertFalse(storedSnippet.imagePath.hasPrefix("devtype-import-stage:"))
        XCTAssertTrue(storedSnippet.imagePath.hasSuffix(".png"))

        let storedURL = imageStore.url(forImagePath: storedSnippet.imagePath)
        XCTAssertTrue(FileManager.default.fileExists(atPath: storedURL.path))
        XCTAssertEqual(try Data(contentsOf: storedURL), pngData)
    }

    func testTextExpanderDirectImportMaterializesPictureAttachments() throws {
        let teDir = try makeTempDir("te-picture-direct")
        defer { removeTempDir(teDir) }
        let imageStoreDir = try makeTempDir("te-picture-direct-store")
        defer { removeTempDir(imageStoreDir) }
        let imageStore = ImageAttachmentStore(directory: imageStoreDir)

        let pngData = try TestPNG.makePNGData()
        try writeTEGroupPlist(
            to: teDir,
            fileName: "group_1.xml",
            name: "Direct Pictures",
            snippets: [
                [
                    "uuidString": UUID().uuidString,
                    "abbreviation": ";badge",
                    "plainText": "",
                    "label": "Badge",
                    "snippetType": TEImporter.TESnippetType.picture.rawValue,
                    "imageData": pngData,
                    "abbreviationMode": 0
                ]
            ]
        )

        let result = try TEImporter.importFolder(teDir, imageStore: imageStore)
        XCTAssertEqual(result.snippetCount, 1)
        XCTAssertEqual(result.imageCount, 1)
        XCTAssertEqual(result.richTextCount, 0)
        XCTAssertTrue(result.stagedAttachments.isEmpty)

        let snippet = try XCTUnwrap(result.groups.first?.snippets.first)
        XCTAssertFalse(snippet.imagePath.isEmpty)
        XCTAssertFalse(snippet.imagePath.hasPrefix("devtype-import-stage:"))
        XCTAssertEqual(try Data(contentsOf: imageStore.url(forImagePath: snippet.imagePath)), pngData)
    }

    func testTextExpanderCorruptMissingAndOversizedPicturesEmitDiagnosticsWithoutAbortingGroup() throws {
        let teDir = try makeTempDir("te-picture-invalid")
        defer { removeTempDir(teDir) }
        let imageStoreDir = try makeTempDir("te-picture-invalid-store")
        defer { removeTempDir(imageStoreDir) }
        let imageStore = ImageAttachmentStore(directory: imageStoreDir)

        let pngData = try TestPNG.makePNGData()
        try writeTEGroupPlist(
            to: teDir,
            fileName: "group_1.xml",
            name: "Mixed Group",
            snippets: [
                [
                    "uuidString": UUID().uuidString,
                    "abbreviation": ";ok",
                    "plainText": "Still imported",
                    "label": "Valid Text",
                    "snippetType": TEImporter.TESnippetType.plainText.rawValue,
                    "abbreviationMode": 0
                ],
                [
                    "uuidString": UUID().uuidString,
                    "abbreviation": ";corrupt",
                    "plainText": "",
                    "label": "Corrupt Picture",
                    "snippetType": TEImporter.TESnippetType.picture.rawValue,
                    "pictureData": Data("not-a-valid-image".utf8),
                    "abbreviationMode": 0
                ],
                [
                    "uuidString": UUID().uuidString,
                    "abbreviation": ";missing",
                    "plainText": "",
                    "label": "Missing Picture",
                    "snippetType": TEImporter.TESnippetType.picture.rawValue,
                    "abbreviationMode": 0
                ],
                [
                    "uuidString": UUID().uuidString,
                    "abbreviation": ";oversized",
                    "plainText": "",
                    "label": "Oversized Picture",
                    "snippetType": TEImporter.TESnippetType.picture.rawValue,
                    "pictureData": pngData,
                    "abbreviationMode": 0
                ]
            ]
        )

        let savedLimit = ImageAttachmentStore.maxImportedImageBytes
        ImageAttachmentStore.maxImportedImageBytes = 16
        defer { ImageAttachmentStore.maxImportedImageBytes = savedLimit }

        let richTextDir = try makeTempDir("te-picture-invalid-rich")
        defer { removeTempDir(richTextDir) }
        let result = try SnippetImporter.importFrom(
            teDir,
            imageStore: imageStore,
            richTextStore: RichTextDocumentStore(directory: richTextDir)
        )
        // A picture that is not importable as an image is never dropped: with no RTFD payload
        // to fall back to, it keeps main's plain-text downgrade (and its diagnostic).
        XCTAssertEqual(result.snippetCount, 4)
        XCTAssertEqual(result.imageCount, 0)
        XCTAssertEqual(
            Set(result.groups.first?.snippets.map(\.triggerKeyword) ?? []),
            Set([";ok", ";corrupt", ";missing", ";oversized"])
        )
        XCTAssertTrue(result.groups.first?.snippets.allSatisfy { $0.imagePath.isEmpty } ?? false)
        XCTAssertFalse(result.diagnostics.contains { $0.severity == .skipped })

        let downgradedTriggers = result.diagnostics
            .filter { $0.severity == .downgraded && $0.reason == .richTextDowngraded }
            .map(\.trigger)
        XCTAssertEqual(Set(downgradedTriggers), Set([";corrupt", ";missing", ";oversized"]))

        let writtenFiles = (try? FileManager.default.contentsOfDirectory(atPath: imageStoreDir.path)) ?? []
        XCTAssertTrue(writtenFiles.isEmpty)
    }

    func testTextExpanderRTFDPictureFallsThroughToRichTextInsteadOfBeingSkipped() throws {
        let teDir = try makeTempDir("te-picture-rtfd")
        defer { removeTempDir(teDir) }
        let imageStoreDir = try makeTempDir("te-picture-rtfd-images")
        defer { removeTempDir(imageStoreDir) }
        let richTextDir = try makeTempDir("te-picture-rtfd-rich")
        defer { removeTempDir(richTextDir) }

        // TextExpander stores pictures as RTFD in `richText`, not as raw image bytes.
        let attachment = NSTextAttachment()
        attachment.fileWrapper = FileWrapper(regularFileWithContents: try TestPNG.makePNGData())
        attachment.fileWrapper?.preferredFilename = "picture.png"
        let document = NSMutableAttributedString(attachment: attachment)
        let rtfd = try XCTUnwrap(document.rtfd(
            from: NSRange(location: 0, length: document.length),
            documentAttributes: [:]
        ))
        try writeTEGroupPlist(
            to: teDir,
            fileName: "group_1.xml",
            name: "Pictures",
            snippets: [[
                "uuidString": UUID().uuidString,
                "abbreviation": ";logo",
                "plainText": "",
                "label": "Logo",
                "snippetType": TEImporter.TESnippetType.picture.rawValue,
                "richText": rtfd,
                "abbreviationMode": 0
            ]]
        )

        let result = try SnippetImporter.importFrom(
            teDir,
            imageStore: ImageAttachmentStore(directory: imageStoreDir),
            richTextStore: RichTextDocumentStore(directory: richTextDir)
        )
        XCTAssertEqual(result.snippetCount, 1)
        XCTAssertFalse(result.diagnostics.contains { $0.severity == .skipped })
        let snippet = try XCTUnwrap(result.groups.first?.snippets.first)
        XCTAssertEqual(snippet.triggerKeyword, ";logo")
        XCTAssertEqual(snippet.contentFormat, .rtfd)
        XCTAssertFalse(snippet.rtfdPath.isEmpty)
    }

    func testTextExpanderGroupAppScopeRulesParsing() throws {
        let teDir = try makeTempDir("te-app-scope")
        defer { removeTempDir(teDir) }
        let imageStoreDir = try makeTempDir("te-app-scope-store")
        defer { removeTempDir(imageStoreDir) }
        let imageStore = ImageAttachmentStore(directory: imageStoreDir)

        try writeTEGroupPlist(
            to: teDir,
            fileName: "group_1.xml",
            name: "Allowed Group",
            extraGroupFields: [
                "expandInMode": TEImporter.TEAppScopeMode.onlyListedApplications.rawValue,
                "bundleIDs": ["  com.apple.Safari ", "com.apple.dt.Xcode", "com.apple.Safari", "   "]
            ],
            snippets: [
                [
                    "uuidString": UUID().uuidString,
                    "abbreviation": ";inc",
                    "plainText": "Included",
                    "snippetType": TEImporter.TESnippetType.plainText.rawValue,
                    "abbreviationMode": 0
                ]
            ]
        )

        try writeTEGroupPlist(
            to: teDir,
            fileName: "group_2.xml",
            name: "Excluded Group",
            extraGroupFields: [
                "expandInMode": TEImporter.TEAppScopeMode.allExceptListedApplications.rawValue,
                "expandInApplications": ["com.apple.Terminal", " com.apple.Terminal\n", "com.apple.Notes"]
            ],
            snippets: [
                [
                    "uuidString": UUID().uuidString,
                    "abbreviation": ";exc",
                    "plainText": "Excluded",
                    "snippetType": TEImporter.TESnippetType.plainText.rawValue,
                    "abbreviationMode": 0
                ]
            ]
        )

        try writeTEGroupPlist(
            to: teDir,
            fileName: "group_3.xml",
            name: "All Apps Group",
            extraGroupFields: [
                "expandInMode": TEImporter.TEAppScopeMode.allApplications.rawValue,
                "bundleIDs": ["com.stale.IgnoredApp"]
            ],
            snippets: [
                [
                    "uuidString": UUID().uuidString,
                    "abbreviation": ";all",
                    "plainText": "Everywhere",
                    "snippetType": TEImporter.TESnippetType.plainText.rawValue,
                    "abbreviationMode": 0
                ]
            ]
        )

        let directResult = try TEImporter.importFolder(teDir, imageStore: imageStore)
        XCTAssertEqual(directResult.appScopedCount, 2)

        let unifiedResult = try SnippetImporter.importFrom(teDir, imageStore: imageStore)
        XCTAssertTrue(unifiedResult.notes.contains(.appScopePreserved(2)))

        let allowedGroup = try XCTUnwrap(unifiedResult.groups.first { $0.name == "Allowed Group" })
        XCTAssertEqual(allowedGroup.includeApps, ["com.apple.Safari", "com.apple.dt.Xcode"])
        XCTAssertTrue(allowedGroup.excludeApps.isEmpty)

        let excludedGroup = try XCTUnwrap(unifiedResult.groups.first { $0.name == "Excluded Group" })
        XCTAssertTrue(excludedGroup.includeApps.isEmpty)
        XCTAssertEqual(excludedGroup.excludeApps, ["com.apple.Terminal", "com.apple.Notes"])

        let allAppsGroup = try XCTUnwrap(unifiedResult.groups.first { $0.name == "All Apps Group" })
        XCTAssertTrue(allAppsGroup.includeApps.isEmpty)
        XCTAssertTrue(allAppsGroup.excludeApps.isEmpty)
    }

    func testTextExpanderPreservesPlainTextRichTextAndScriptImports() throws {
        let teDir = try makeTempDir("te-baseline-types")
        defer { removeTempDir(teDir) }
        let imageStoreDir = try makeTempDir("te-baseline-store")
        defer { removeTempDir(imageStoreDir) }
        let imageStore = ImageAttachmentStore(directory: imageStoreDir)

        try writeTEGroupPlist(
            to: teDir,
            fileName: "group_1.xml",
            name: "Baseline",
            snippets: [
                [
                    "uuidString": UUID().uuidString,
                    "abbreviation": ";plain",
                    "plainText": "Hello world",
                    "label": "Plain",
                    "snippetType": TEImporter.TESnippetType.plainText.rawValue,
                    "abbreviationMode": 0
                ],
                [
                    "uuidString": UUID().uuidString,
                    "abbreviation": ";rich",
                    "plainText": "Formatted fallback",
                    "label": "Rich",
                    "snippetType": TEImporter.TESnippetType.richText.rawValue,
                    "abbreviationMode": 0
                ],
                [
                    "uuidString": UUID().uuidString,
                    "abbreviation": ";sh",
                    "plainText": "echo hi",
                    "label": "Shell",
                    "snippetType": TEImporter.TESnippetType.script.rawValue,
                    "abbreviationMode": 0
                ]
            ]
        )

        let result = try SnippetImporter.importFrom(teDir, imageStore: imageStore)
        XCTAssertEqual(result.snippetCount, 3)
        XCTAssertEqual(result.imageCount, 0)

        let snippets = try XCTUnwrap(result.groups.first?.snippets)
        let plain = try XCTUnwrap(snippets.first { $0.triggerKeyword == ";plain" })
        XCTAssertEqual(plain.replacementText, "Hello world")
        XCTAssertTrue(plain.isPlainText)
        XCTAssertTrue(plain.imagePath.isEmpty)

        let rich = try XCTUnwrap(snippets.first { $0.triggerKeyword == ";rich" })
        XCTAssertEqual(rich.replacementText, "Formatted fallback")
        XCTAssertFalse(rich.isPlainText)
        XCTAssertEqual(rich.contentFormat, .markdown)

        let script = try XCTUnwrap(snippets.first { $0.triggerKeyword == ";sh" })
        XCTAssertEqual(script.replacementText, "{{script:echo hi}}")
        XCTAssertTrue(script.isPlainText)

        XCTAssertTrue(result.diagnostics.contains { $0.trigger == ";rich" && $0.reason == .richTextDowngraded })
        XCTAssertTrue(result.diagnostics.contains { $0.trigger == ";sh" && $0.reason == .executableRequiresApproval })
    }

    // MARK: - Standalone .textexpander group files

    func testDetectKindStandaloneTextExpanderFileAndFolder() throws {
        let dir = try makeTempDir("te-standalone-detect")
        defer { removeTempDir(dir) }

        let file = dir.appendingPathComponent("Team.textexpander")
        try writeTEGroupPlist(
            to: dir,
            fileName: "Team.textexpander",
            name: "Team",
            snippets: [
                [
                    "uuidString": UUID().uuidString,
                    "abbreviation": ";hi",
                    "plainText": "Hello team",
                    "label": "Greeting",
                    "snippetType": TEImporter.TESnippetType.plainText.rawValue,
                    "abbreviationMode": 0
                ]
            ]
        )

        XCTAssertEqual(SnippetImporter.detectKind(at: file), .textExpander)
        XCTAssertEqual(SnippetImporter.detectKind(at: dir), .textExpander)
    }

    func testImportStandaloneTextExpanderFileWithSnippetPlists() throws {
        let dir = try makeTempDir("te-standalone-plists")
        defer { removeTempDir(dir) }

        let expectedUUID = UUID()
        let plist: [String: Any] = [
            "uuidString": expectedUUID.uuidString,
            "name": "Work",
            "enabled": false,
            "expandAfterMode": TEImporter.TEExpandAfterMode.delimiter.rawValue,
            "expandInMode": TEImporter.TEAppScopeMode.onlyListedApplications.rawValue,
            "bundleIDs": ["com.apple.Safari"],
            "abbreviationPrefix": ";;",
            "abbreviationSuffix": "!",
            "snippetPlists": [
                [
                    "uuidString": UUID().uuidString,
                    "abbreviation": "sig",
                    "plainText": "Best regards",
                    "label": "Signature",
                    "snippetType": TEImporter.TESnippetType.plainText.rawValue,
                    "abbreviationMode": TEImporter.TEAbbreviationMode.caseSensitive.rawValue
                ],
                [
                    "uuidString": UUID().uuidString,
                    "abbreviation": "addr",
                    "plainText": "123 Main St",
                    "label": "Address",
                    "snippetType": TEImporter.TESnippetType.plainText.rawValue,
                    "abbreviationMode": TEImporter.TEAbbreviationMode.ignoreCase.rawValue
                ]
            ]
        ]
        let file = dir.appendingPathComponent("Work.textexpander")
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try data.write(to: file)

        let result = try SnippetImporter.importFrom(file)
        XCTAssertEqual(result.kind, .textExpander)
        XCTAssertEqual(result.snippetCount, 2)
        XCTAssertEqual(result.groups.count, 1)

        let group = try XCTUnwrap(result.groups.first)
        XCTAssertEqual(group.id, expectedUUID)
        XCTAssertEqual(group.name, "Work")
        XCTAssertFalse(group.enabled)
        XCTAssertEqual(group.includeApps, ["com.apple.Safari"])
        XCTAssertTrue(group.excludeApps.isEmpty)
        XCTAssertEqual(group.triggerPrefix, ";;")
        XCTAssertEqual(group.triggerSuffix, "!")
        XCTAssertEqual(group.expansionPolicy?.delimiterMode, .keepDelimiter)
        XCTAssertTrue(result.notes.contains(.disabledGroupPreserved(1)))
        XCTAssertTrue(result.notes.contains(.appScopePreserved(1)))
        XCTAssertTrue(result.notes.contains(.wordBoundaryPreserved(2)))

        let sig = try XCTUnwrap(group.snippets.first { $0.triggerKeyword == "sig" })
        XCTAssertEqual(sig.replacementText, "Best regards")
        XCTAssertTrue(sig.isCaseSensitive)

        let addr = try XCTUnwrap(group.snippets.first { $0.triggerKeyword == "addr" })
        XCTAssertEqual(addr.replacementText, "123 Main St")
        XCTAssertFalse(addr.isCaseSensitive)
    }

    func testImportStandaloneTextExpanderFileWithSnippetsTE2AndFallbacks() throws {
        let dir = try makeTempDir("te-standalone-te2")
        defer { removeTempDir(dir) }

        let expectedUUID = UUID()
        let groupInfoPlist: [String: Any] = [
            "groupInfo": [
                "groupName": "Legacy Group",
                "uuidString": expectedUUID.uuidString
            ],
            "snippetsTE2": [
                [
                    "uuidString": UUID().uuidString,
                    "abbreviation": ";te2",
                    "plainText": "Legacy snippet",
                    "label": "TE2",
                    "snippetType": TEImporter.TESnippetType.plainText.rawValue,
                    "abbreviationMode": 0
                ]
            ]
        ]
        let groupInfoFile = dir.appendingPathComponent("Exported.textexpander")
        let groupInfoData = try PropertyListSerialization.data(
            fromPropertyList: groupInfoPlist,
            format: .xml,
            options: 0
        )
        try groupInfoData.write(to: groupInfoFile)

        let groupInfoResult = try SnippetImporter.importFrom(groupInfoFile)
        XCTAssertEqual(groupInfoResult.kind, .textExpander)
        XCTAssertEqual(groupInfoResult.snippetCount, 1)
        let legacyGroup = try XCTUnwrap(groupInfoResult.groups.first)
        XCTAssertEqual(legacyGroup.id, expectedUUID)
        XCTAssertEqual(legacyGroup.name, "Legacy Group")
        XCTAssertEqual(legacyGroup.snippets.first?.triggerKeyword, ";te2")

        let stemFallbackPlist: [String: Any] = [
            "snippetsTE2": [
                [
                    "abbreviation": ";mail",
                    "plainText": "Thanks for reaching out!",
                    "label": "Reply",
                    "snippetType": TEImporter.TESnippetType.plainText.rawValue
                ]
            ]
        ]
        let stemFile = dir.appendingPathComponent("Email Templates.textexpander")
        let stemData = try PropertyListSerialization.data(
            fromPropertyList: stemFallbackPlist,
            format: .xml,
            options: 0
        )
        try stemData.write(to: stemFile)

        let stemResult = try SnippetImporter.importFrom(stemFile)
        XCTAssertEqual(stemResult.kind, .textExpander)
        XCTAssertEqual(stemResult.snippetCount, 1)
        let stemGroup = try XCTUnwrap(stemResult.groups.first)
        XCTAssertEqual(stemGroup.name, "Email Templates")
        XCTAssertEqual(stemGroup.snippets.first?.triggerKeyword, ";mail")
    }

    func testPrepareImportBatchOfMultipleStandaloneTextExpanderFiles() throws {
        let dir = try makeTempDir("te-standalone-batch")
        defer { removeTempDir(dir) }

        try writeTEGroupPlist(
            to: dir,
            fileName: "Alpha.textexpander",
            name: "Alpha",
            snippets: [
                [
                    "uuidString": UUID().uuidString,
                    "abbreviation": ";a",
                    "plainText": "Alpha value",
                    "label": "Alpha",
                    "snippetType": TEImporter.TESnippetType.plainText.rawValue,
                    "abbreviationMode": 0
                ]
            ]
        )

        let betaPlist: [String: Any] = [
            "snippetsTE2": [
                [
                    "uuidString": UUID().uuidString,
                    "abbreviation": ";b",
                    "plainText": "Beta value",
                    "label": "Beta",
                    "snippetType": TEImporter.TESnippetType.plainText.rawValue,
                    "abbreviationMode": 0
                ]
            ]
        ]
        let betaFile = dir.appendingPathComponent("Beta.textexpander")
        let betaData = try PropertyListSerialization.data(fromPropertyList: betaPlist, format: .xml, options: 0)
        try betaData.write(to: betaFile)

        let alphaFile = dir.appendingPathComponent("Alpha.textexpander")
        let plan = try SnippetImporter.prepareImport(from: [alphaFile, betaFile])
        XCTAssertTrue(plan.isBatchImport)
        XCTAssertEqual(plan.kind, .textExpander)
        XCTAssertEqual(plan.snippetCount, 2)
        XCTAssertEqual(plan.groups.count, 2)
        XCTAssertEqual(Set(plan.groups.map(\.name)), ["Alpha", "Beta"])

        let folderResult = try SnippetImporter.importFrom(dir)
        XCTAssertEqual(folderResult.kind, .textExpander)
        XCTAssertEqual(folderResult.snippetCount, 2)
        XCTAssertEqual(folderResult.groups.count, 2)
    }

    func testImportStandaloneTextExpanderMalformedAndOversizedErrors() throws {
        let dir = try makeTempDir("te-standalone-errors")
        defer { removeTempDir(dir) }

        let corruptFile = dir.appendingPathComponent("Corrupt.textexpander")
        try Data("not a valid plist".utf8).write(to: corruptFile)
        XCTAssertThrowsError(try SnippetImporter.prepareImport(from: corruptFile)) { error in
            guard case SnippetImporter.ImportError.malformedSource = error else {
                return XCTFail("expected malformedSource for corrupt plist, got \(error)")
            }
        }

        let arrayFile = dir.appendingPathComponent("ArrayRoot.textexpander")
        let arrayData = try PropertyListSerialization.data(
            fromPropertyList: ["not", "a", "dictionary"],
            format: .xml,
            options: 0
        )
        try arrayData.write(to: arrayFile)
        XCTAssertThrowsError(try SnippetImporter.prepareImport(from: arrayFile)) { error in
            guard case SnippetImporter.ImportError.malformedSource = error else {
                return XCTFail("expected malformedSource for non-dictionary plist, got \(error)")
            }
        }

        let validFile = dir.appendingPathComponent("Oversized.textexpander")
        try writeTEGroupPlist(
            to: dir,
            fileName: "Oversized.textexpander",
            name: "Oversized",
            snippets: [
                [
                    "uuidString": UUID().uuidString,
                    "abbreviation": ";big",
                    "plainText": "Payload larger than sixteen bytes",
                    "label": "Big",
                    "snippetType": TEImporter.TESnippetType.plainText.rawValue,
                    "abbreviationMode": 0
                ]
            ]
        )
        let tightLimits = SnippetImporter.ResourceLimits(
            maxFileCount: 10,
            maxAggregateBytes: 16,
            maxSnippetCount: 100
        )
        XCTAssertThrowsError(try SnippetImporter.prepareImport(from: validFile, limits: tightLimits)) { error in
            guard case SnippetImporter.ImportError.resourceLimitExceeded(.aggregateBytes) = error else {
                return XCTFail("expected resourceLimitExceeded(.aggregateBytes), got \(error)")
            }
        }
    }
}
