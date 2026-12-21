import AppKit
import Foundation
import XCTest
@testable import ExpanderEngine

final class DevTypeArchiveTests: XCTestCase {

    // MARK: - Helpers

    private func makeTempDir(_ label: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-archive-\(label)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func removeTempDir(_ dir: URL) {
        try? FileManager.default.removeItem(at: dir)
    }

    private func makePNGData(seed: UInt8) throws -> Data {
        let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: 4 + Int(seed),
            pixelsHigh: 4,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        )
        guard let rep, let pixels = rep.bitmapData else {
            throw NSError(domain: "DevTypeArchiveTests", code: 1)
        }
        let byteCount = rep.bytesPerRow * rep.pixelsHigh
        for index in 0..<byteCount {
            pixels[index] = seed
        }
        guard let png = rep.representation(using: .png, properties: [:]) else {
            throw NSError(domain: "DevTypeArchiveTests", code: 2)
        }
        return png
    }

    // MARK: - Requirement 1: SnippetModel equality & hashing

    func testSnippetModelEqualityAndHashingIncludeContentFormat() {
        let fixedID = UUID()
        let fixedDate = Date(timeIntervalSince1970: 1_700_000_000)

        let plain = SnippetModel(
            id: fixedID,
            title: "Greeting",
            triggerKeyword: ";hi",
            replacementText: "**Hello**",
            isPlainText: false,
            contentFormat: .plainText,
            createdAt: fixedDate,
            updatedAt: fixedDate
        )
        var markdown = plain
        markdown.contentFormat = .markdown

        var unspecified = plain
        unspecified.contentFormat = nil

        XCTAssertNotEqual(plain, markdown)
        XCTAssertNotEqual(plain, unspecified)
        XCTAssertNotEqual(markdown, unspecified)

        let set: Set<SnippetModel> = [plain, markdown, unspecified]
        XCTAssertEqual(set.count, 3)

        var markdownCopy = markdown
        markdownCopy.contentFormat = .markdown
        XCTAssertEqual(markdown, markdownCopy)
        XCTAssertEqual(markdown.hashValue, markdownCopy.hashValue)
    }

    // MARK: - Requirements 3, 4, 5, 6: Lossless .devtypelib round-trip

    func testDevTypeArchiveLosslessRoundTripPreservesAllFieldsImagesAndGroupPolicy() throws {
        let dir = try makeTempDir("roundtrip")
        defer { removeTempDir(dir) }

        let exportImageStore = ImageAttachmentStore(
            directory: dir.appendingPathComponent("ExportImages", isDirectory: true)
        )
        let pngData = try makePNGData(seed: 17)
        let storedImageName = try exportImageStore.save(data: pngData, preferredExtension: "png")

        let policy = ExpansionPolicy(
            delimiterMode: .keepDelimiter,
            delimiterSet: .custom(" \t;")
        )

        let textSnippet = SnippetModel(
            title: "Plain Text",
            label: "Plain Label",
            triggerKeyword: ";plain",
            replacementText: "Hello {{cursor}}world",
            isCaseSensitive: true,
            propagateCase: false,
            requireWordBoundary: true,
            delimiterModeOverride: .abandonDelimiter,
            isPlainText: true,
            enabled: true,
            tags: ["greeting", "team"],
            includeApps: ["com.apple.Notes"],
            excludeApps: ["com.apple.Terminal"]
        )
        let markdownSnippet = SnippetModel(
            title: "Formatted Note",
            triggerKeyword: ";md",
            replacementText: "**Bold** and _italic_",
            isCaseSensitive: false,
            propagateCase: true,
            requireWordBoundary: true,
            isPlainText: false,
            contentFormat: .markdown,
            enabled: true,
            tags: ["docs"]
        )
        let imageOnlySnippet = SnippetModel(
            title: "Company Logo",
            triggerKeyword: ";logo",
            replacementText: "",
            imagePath: storedImageName,
            tags: ["brand"]
        )
        let aiSnippet = SnippetModel(
            title: "Polish Tone",
            triggerKeyword: ";polish",
            replacementText: "{{clipboard}}",
            includeApps: ["com.apple.mail"],
            aiTransform: "rewrite.professional"
        )

        let sourceGroup = SnippetGroup(
            name: "Migration Pack",
            enabled: true,
            symbol: "shippingbox.fill",
            colorHex: "#2563EB",
            includeApps: ["com.apple.Notes", "com.apple.mail"],
            excludeApps: ["com.apple.Safari"],
            expansionPolicy: policy,
            snippets: [textSnippet, markdownSnippet, imageOnlySnippet, aiSnippet]
        )

        let archiveData = try SnippetExporter.devTypeArchiveData(
            from: [sourceGroup],
            options: SnippetExporter.Options(imageStore: exportImageStore)
        )
        let archiveURL = dir.appendingPathComponent("migration.devtypelib")
        try archiveData.write(to: archiveURL, options: .atomic)

        XCTAssertEqual(SnippetImporter.detectKind(at: archiveURL), .devTypeArchive)

        let importImageStore = ImageAttachmentStore(
            directory: dir.appendingPathComponent("ImportImages", isDirectory: true)
        )
        let plan = try SnippetImporter.prepareImport(from: archiveURL, imageStore: importImageStore)
        XCTAssertEqual(plan.kind, .devTypeArchive)
        XCTAssertEqual(plan.snippetCount, 4)
        XCTAssertEqual(plan.imageCount, 1)
        // Preparing a plan must not touch the destination image store before commit.
        let filesBeforeCommit = (try? FileManager.default.contentsOfDirectory(atPath: importImageStore.imagesDirectory.path)) ?? []
        XCTAssertTrue(filesBeforeCommit.isEmpty)

        let destinationStore = SnippetStore(fileURL: dir.appendingPathComponent("dest-store.json"))
        XCTAssertEqual(destinationStore.saveGroups([]), .saved)

        let (_, summary) = destinationStore.commitImport(plan, mode: .merge)
        XCTAssertEqual(summary.outcome, .saved)
        XCTAssertEqual(summary.snippetsAdded, 4)

        let restoredGroups = destinationStore.loadSnippetGroups()
        XCTAssertEqual(restoredGroups.count, 1)
        let restoredGroup = try XCTUnwrap(restoredGroups.first)
        XCTAssertEqual(restoredGroup.name, "Migration Pack")
        XCTAssertEqual(restoredGroup.symbol, "shippingbox.fill")
        XCTAssertEqual(restoredGroup.colorHex, "#2563EB")
        XCTAssertEqual(restoredGroup.includeApps, ["com.apple.Notes", "com.apple.mail"])
        XCTAssertEqual(restoredGroup.excludeApps, ["com.apple.Safari"])
        XCTAssertEqual(restoredGroup.expansionPolicy, policy)

        let byTrigger = Dictionary(uniqueKeysWithValues: restoredGroup.snippets.map { ($0.triggerKeyword, $0) })

        let restoredPlain = try XCTUnwrap(byTrigger[";plain"])
        XCTAssertEqual(restoredPlain.title, "Plain Text")
        XCTAssertEqual(restoredPlain.label, "Plain Label")
        XCTAssertEqual(restoredPlain.replacementText, "Hello {{cursor}}world")
        XCTAssertTrue(restoredPlain.isCaseSensitive)
        XCTAssertEqual(restoredPlain.delimiterModeOverride, .abandonDelimiter)
        XCTAssertEqual(restoredPlain.tags, ["greeting", "team"])
        XCTAssertEqual(restoredPlain.includeApps, ["com.apple.Notes"])
        XCTAssertEqual(restoredPlain.excludeApps, ["com.apple.Terminal"])

        let restoredMarkdown = try XCTUnwrap(byTrigger[";md"])
        XCTAssertFalse(restoredMarkdown.isPlainText)
        XCTAssertEqual(restoredMarkdown.contentFormat, .markdown)
        XCTAssertTrue(restoredMarkdown.isMarkdownFormatted)
        XCTAssertTrue(restoredMarkdown.propagateCase)

        let restoredAI = try XCTUnwrap(byTrigger[";polish"])
        XCTAssertEqual(restoredAI.aiTransform, "rewrite.professional")
        XCTAssertEqual(restoredAI.includeApps, ["com.apple.mail"])

        let restoredImage = try XCTUnwrap(byTrigger[";logo"])
        XCTAssertTrue(restoredImage.isImageSnippet)
        XCTAssertFalse(restoredImage.imagePath.isEmpty)
        let restoredBytes = try Data(contentsOf: importImageStore.url(forImagePath: restoredImage.imagePath))
        XCTAssertEqual(restoredBytes, pngData)
    }

    // MARK: - Requirement 2: Merge preserves and updates aiTransform accurately

    func testDevTypeArchiveMergePreservesAndUpdatesAITransformAndCountsUnchanged() throws {
        let dir = try makeTempDir("merge-ai")
        defer { removeTempDir(dir) }

        let store = SnippetStore(fileURL: dir.appendingPathComponent("store.json"))
        let localKeepAI = SnippetModel(
            title: "Keep AI",
            triggerKeyword: ";keep",
            replacementText: "Same body",
            aiTransform: "rewrite.concise"
        )
        let localUpdateAI = SnippetModel(
            title: "Update AI",
            triggerKeyword: ";update",
            replacementText: "Same body",
            aiTransform: "rewrite.concise"
        )
        let localSameAI = SnippetModel(
            title: "Same AI",
            triggerKeyword: ";same",
            replacementText: "Same body",
            aiTransform: "rewrite.formal"
        )
        XCTAssertEqual(
            store.saveGroups([SnippetGroup(name: "Team", snippets: [localKeepAI, localUpdateAI, localSameAI])]),
            .saved
        )

        let incomingGroup = SnippetGroup(name: "Team", snippets: [
            SnippetModel(
                title: "Keep AI",
                triggerKeyword: ";keep",
                replacementText: "Same body",
                aiTransform: ""
            ),
            SnippetModel(
                title: "Update AI",
                triggerKeyword: ";update",
                replacementText: "Same body",
                aiTransform: "rewrite.friendly"
            ),
            SnippetModel(
                title: "Same AI",
                triggerKeyword: ";same",
                replacementText: "Same body",
                aiTransform: "rewrite.formal"
            )
        ])

        let archiveURL = dir.appendingPathComponent("team.devtypelib")
        let archiveData = try SnippetExporter.devTypeArchiveData(from: [incomingGroup])
        try archiveData.write(to: archiveURL, options: .atomic)

        let plan = try SnippetImporter.prepareImport(from: archiveURL)
        let (_, summary) = store.commitImport(plan, mode: .merge)

        XCTAssertEqual(summary.outcome, .saved)
        XCTAssertEqual(summary.snippetsAdded, 0)
        XCTAssertEqual(summary.snippetsUpdated, 1)
        XCTAssertEqual(summary.snippetsUnchanged, 2)

        let merged = Dictionary(
            uniqueKeysWithValues: store.loadSnippetGroups().flatMap(\.snippets).map { ($0.triggerKeyword, $0) }
        )
        XCTAssertEqual(merged[";keep"]?.aiTransform, "rewrite.concise")
        XCTAssertEqual(merged[";update"]?.aiTransform, "rewrite.friendly")
        XCTAssertEqual(merged[";same"]?.aiTransform, "rewrite.formal")
    }

    // MARK: - Requirement 6: Staging & rollback leave zero orphaned images

    func testDevTypeArchiveCommitFailureRollsBackStagedImages() throws {
        let dir = try makeTempDir("rollback")
        defer { removeTempDir(dir) }

        let exportImageStore = ImageAttachmentStore(
            directory: dir.appendingPathComponent("ExportImages", isDirectory: true)
        )
        let pngData = try makePNGData(seed: 23)
        let storedName = try exportImageStore.save(data: pngData, preferredExtension: "png")

        let archiveURL = dir.appendingPathComponent("images.devtypelib")
        let group = SnippetGroup(name: "Assets", snippets: [
            SnippetModel(title: "Badge", triggerKeyword: ";badge", replacementText: "", imagePath: storedName)
        ])
        let archiveData = try SnippetExporter.devTypeArchiveData(
            from: [group],
            options: SnippetExporter.Options(imageStore: exportImageStore)
        )
        try archiveData.write(to: archiveURL, options: .atomic)

        let importImageStore = ImageAttachmentStore(
            directory: dir.appendingPathComponent("ImportImages", isDirectory: true)
        )
        let plan = try SnippetImporter.prepareImport(from: archiveURL, imageStore: importImageStore)
        XCTAssertEqual(plan.imageCount, 1)

        // Make the store's target file path an unwritable directory so commit fails. Since PR #278
        // an empty directory is a valid directory-format library, so give it a visible entry that
        // is not one: the path is then neither a library file nor a library directory.
        let brokenStoreURL = dir.appendingPathComponent("unwritable-store-dir", isDirectory: true)
        try FileManager.default.createDirectory(at: brokenStoreURL, withIntermediateDirectories: true)
        try Data("not a library".utf8).write(to: brokenStoreURL.appendingPathComponent("unrelated.txt"))
        XCTAssertFalse(LibraryDirectoryFormat.isDirectoryLibrary(at: brokenStoreURL))
        let failingStore = SnippetStore(fileURL: brokenStoreURL)

        let (_, summary) = failingStore.commitImport(plan, mode: .merge)
        XCTAssertFalse(summary.outcome.didSave)

        let remaining = (try? FileManager.default.contentsOfDirectory(atPath: importImageStore.imagesDirectory.path)) ?? []
        XCTAssertTrue(remaining.isEmpty, "Failed commit left orphaned images: \(remaining)")
    }

    // MARK: - Security & error handling

    func testDevTypeArchiveExcludesSecretsAndRejectsMissingOrOutOfStoreImages() throws {
        let dir = try makeTempDir("security")
        defer { removeTempDir(dir) }

        let imageStore = ImageAttachmentStore(
            directory: dir.appendingPathComponent("Images", isDirectory: true)
        )

        // Secret snippets must never enter the archive even if passed directly.
        let secret = SnippetModel(
            title: "Secret Token",
            triggerKeyword: ";sec",
            replacementText: "should-never-appear",
            isSecret: true
        )
        let normal = SnippetModel(title: "Public", triggerKeyword: ";pub", replacementText: "Hello")
        let archiveData = try SnippetExporter.devTypeArchiveData(
            from: [SnippetGroup(name: "Mixed", snippets: [secret, normal])],
            options: SnippetExporter.Options(imageStore: imageStore)
        )
        let archiveURL = dir.appendingPathComponent("no-secrets.devtypelib")
        try archiveData.write(to: archiveURL, options: .atomic)

        let plan = try SnippetImporter.prepareImport(from: archiveURL, imageStore: imageStore)
        XCTAssertEqual(plan.snippetCount, 1)
        XCTAssertEqual(plan.groups.first?.snippets.map(\.triggerKeyword), [";pub"])

        // Missing image fails with imageUnavailable.
        let missingImageGroup = SnippetGroup(name: "Broken", snippets: [
            SnippetModel(title: "Missing", triggerKeyword: ";missing", replacementText: "", imagePath: "does-not-exist.png")
        ])
        XCTAssertThrowsError(
            try SnippetExporter.devTypeArchiveData(
                from: [missingImageGroup],
                options: SnippetExporter.Options(imageStore: imageStore)
            )
        ) { error in
            guard case SnippetExporter.ExportError.imageUnavailable(";missing") = error else {
                XCTFail("Expected imageUnavailable, got \(error)")
                return
            }
        }

        // Out-of-store path fails with imageUnavailable.
        let outsideFile = dir.appendingPathComponent("outside.png")
        try makePNGData(seed: 5).write(to: outsideFile)
        let outOfStoreGroup = SnippetGroup(name: "Escape", snippets: [
            SnippetModel(title: "Escape", triggerKeyword: ";esc", replacementText: "", imagePath: outsideFile.path)
        ])
        XCTAssertThrowsError(
            try SnippetExporter.devTypeArchiveData(
                from: [outOfStoreGroup],
                options: SnippetExporter.Options(imageStore: imageStore)
            )
        ) { error in
            guard case SnippetExporter.ExportError.imageUnavailable(";esc") = error else {
                XCTFail("Expected imageUnavailable, got \(error)")
                return
            }
        }
    }

    func testDevTypeArchiveImportEnforcesResourceBudget() throws {
        let dir = try makeTempDir("budget")
        defer { removeTempDir(dir) }

        let group = SnippetGroup(name: "Many", snippets: [
            SnippetModel(title: "One", triggerKeyword: ";one", replacementText: "1"),
            SnippetModel(title: "Two", triggerKeyword: ";two", replacementText: "2"),
            SnippetModel(title: "Three", triggerKeyword: ";three", replacementText: "3")
        ])
        let archiveURL = dir.appendingPathComponent("many.devtypelib")
        try SnippetExporter.devTypeArchiveData(from: [group]).write(to: archiveURL, options: .atomic)

        let tightLimits = SnippetImporter.ResourceLimits(
            maxFileCount: 10,
            maxAggregateBytes: 1_024 * 1_024,
            maxSnippetCount: 2
        )
        XCTAssertThrowsError(try SnippetImporter.prepareImport(from: archiveURL, limits: tightLimits)) { error in
            XCTAssertEqual(error as? SnippetImporter.ImportError, .resourceLimitExceeded(.snippetCount))
        }
    }

    // MARK: - Requirement 8: Espanso YAML markdown & propagate_case parity

    func testEspansoYAMLExportEmitsMarkdownAndPropagateCaseAndRoundTrips() throws {
        let dir = try makeTempDir("espanso-markdown-case")
        defer { removeTempDir(dir) }

        let snippet = SnippetModel(
            title: "Greeting",
            triggerKeyword: "greet",
            replacementText: "**hello** there",
            isCaseSensitive: false,
            propagateCase: true,
            requireWordBoundary: true,
            isPlainText: false,
            contentFormat: .markdown
        )
        let group = SnippetGroup(name: "Writing", snippets: [snippet])

        let yaml = try SnippetExporter.espansoYAML(from: [group])
        XCTAssertTrue(yaml.contains("markdown:"), "Expected markdown: key in Espanso YAML:\n\(yaml)")
        XCTAssertFalse(yaml.contains("replace:"), "Markdown match should emit markdown: instead of replace:\n\(yaml)")
        XCTAssertTrue(yaml.contains("propagate_case: true"), "Expected propagate_case: true in Espanso YAML:\n\(yaml)")

        let yamlURL = dir.appendingPathComponent("writing.yml")
        try yaml.write(to: yamlURL, atomically: true, encoding: .utf8)

        let imported = try EspansoImporter.importFrom(yamlURL)
        let roundTripped = try XCTUnwrap(imported.groups.flatMap(\.snippets).first { $0.triggerKeyword == "greet" })
        XCTAssertTrue(roundTripped.isMarkdownFormatted)
        XCTAssertEqual(roundTripped.contentFormat, .markdown)
        XCTAssertFalse(roundTripped.isPlainText)
        XCTAssertTrue(roundTripped.propagateCase)
        XCTAssertEqual(roundTripped.replacementText, "**hello** there")
    }

    // MARK: - RTFD Rich Text in .devtypelib Archives

    private func makeStyledDocumentWithAttachment(
        prefix: String,
        suffix: String,
        pngData: Data
    ) -> NSAttributedString {
        let doc = NSMutableAttributedString()
        let boldFont = NSFont.boldSystemFont(ofSize: 15)
        doc.append(NSAttributedString(
            string: prefix,
            attributes: [.font: boldFont, .foregroundColor: NSColor.systemRed]
        ))
        let wrapper = FileWrapper(regularFileWithContents: pngData)
        wrapper.preferredFilename = "badge.png"
        doc.append(NSAttributedString(attachment: NSTextAttachment(fileWrapper: wrapper)))
        doc.append(NSAttributedString(string: suffix))
        return doc
    }

    private func countAttachments(in attributed: NSAttributedString) -> Int {
        var count = 0
        let range = NSRange(location: 0, length: attributed.length)
        attributed.enumerateAttribute(.attachment, in: range, options: []) { value, _, _ in
            if value is NSTextAttachment { count += 1 }
        }
        return count
    }

    func testDevTypeArchiveRoundTripsRTFDWithInlineImageAndStagesBeforeCommit() throws {
        let dir = try makeTempDir("rtfd-roundtrip")
        defer { removeTempDir(dir) }

        let exportRichTextStore = RichTextDocumentStore(
            directory: dir.appendingPathComponent("ExportRichText", isDirectory: true)
        )
        let pngData = try makePNGData(seed: 31)
        let styled = makeStyledDocumentWithAttachment(prefix: "Hello ", suffix: " team", pngData: pngData)
        let exportedRTFDPath = try exportRichTextStore.save(attributedString: styled)

        let richSnippet = SnippetModel(
            title: "Rich Greeting",
            triggerKeyword: ";rich",
            replacementText: "Hello  team",
            isPlainText: false,
            contentFormat: .rtfd,
            rtfdPath: exportedRTFDPath
        )
        let group = SnippetGroup(name: "Rich", snippets: [richSnippet])

        let archiveData = try SnippetExporter.devTypeArchiveData(
            from: [group],
            options: SnippetExporter.Options(imageStore: nil, richTextStore: exportRichTextStore)
        )
        let archiveURL = dir.appendingPathComponent("rich.devtypelib")
        try archiveData.write(to: archiveURL, options: .atomic)

        // Verify ZIP entries include RichText/<name>.rtfd/TXT.rtf and the inline attachment.
        let zipEntries = try InMemoryZipReader.readEntries(
            from: archiveData,
            sourcePath: archiveURL.path,
            budget: SnippetImporter.ResourceBudget(limits: .production)
        )
        let richPrefix = "\(LibraryPackage.richTextDirectoryName)/\(exportedRTFDPath)/"
        let richMemberNames = zipEntries.map(\.name).filter { $0.hasPrefix(richPrefix) }
        XCTAssertTrue(richMemberNames.contains("\(richPrefix)\(RichTextDocumentStore.rtfBodyFileName)"))
        XCTAssertGreaterThanOrEqual(richMemberNames.count, 2)

        // Preparing an import plan must not write any RTFD bundle to disk (preview cancellation safety).
        let importRichTextStore = RichTextDocumentStore(
            directory: dir.appendingPathComponent("ImportRichText", isDirectory: true)
        )
        let plan = try SnippetImporter.prepareImport(
            from: archiveURL,
            richTextStore: importRichTextStore
        )
        XCTAssertEqual(plan.kind, .devTypeArchive)
        XCTAssertEqual(plan.snippetCount, 1)
        XCTAssertFalse(plan.diagnostics.contains { $0.reason == .richTextDowngraded })
        let filesBeforeCommit = (try? FileManager.default.contentsOfDirectory(
            atPath: importRichTextStore.richTextDirectory.path
        )) ?? []
        XCTAssertTrue(filesBeforeCommit.isEmpty, "Preview must not write RTFD bundles before commit")

        // Committing materializes the bundle and restores full rich-text content.
        let destinationStore = SnippetStore(fileURL: dir.appendingPathComponent("dest-store.json"))
        XCTAssertEqual(destinationStore.saveGroups([]), .saved)
        let (_, summary) = destinationStore.commitImport(plan, mode: .merge)
        XCTAssertEqual(summary.outcome, .saved)
        XCTAssertEqual(summary.snippetsAdded, 1)

        let restored = try XCTUnwrap(destinationStore.loadSnippetGroups().first?.snippets.first)
        XCTAssertTrue(restored.isRTFDFormatted)
        XCTAssertEqual(restored.contentFormat, .rtfd)
        XCTAssertFalse(restored.rtfdPath.isEmpty)
        XCTAssertTrue(importRichTextStore.packageExists(path: restored.rtfdPath))

        let loaded = try XCTUnwrap(importRichTextStore.loadAttributedString(path: restored.rtfdPath))
        XCTAssertEqual(countAttachments(in: loaded), 1)
        let compiled = RTFDRichTextCompiler.compile(attributedString: loaded)
        XCTAssertEqual(compiled.plainText, "Hello  team")
        XCTAssertFalse(compiled.rtfd.isEmpty)
    }

    func testDevTypeArchiveDeduplicatesSharedRTFDReferencesOnExportAndImport() throws {
        let dir = try makeTempDir("rtfd-dedupe")
        defer { removeTempDir(dir) }

        let exportRichTextStore = RichTextDocumentStore(
            directory: dir.appendingPathComponent("ExportRichText", isDirectory: true)
        )
        let pngData = try makePNGData(seed: 13)
        let styled = makeStyledDocumentWithAttachment(prefix: "Shared ", suffix: "Doc", pngData: pngData)
        let sharedPath = try exportRichTextStore.save(attributedString: styled)

        let first = SnippetModel(
            title: "First",
            triggerKeyword: ";first",
            replacementText: "Shared Doc",
            isPlainText: false,
            contentFormat: .rtfd,
            rtfdPath: sharedPath
        )
        let second = SnippetModel(
            title: "Second",
            triggerKeyword: ";second",
            replacementText: "Shared Doc",
            isPlainText: false,
            contentFormat: .rtfd,
            rtfdPath: sharedPath
        )

        let archiveData = try SnippetExporter.devTypeArchiveData(
            from: [SnippetGroup(name: "Dupes", snippets: [first, second])],
            options: SnippetExporter.Options(imageStore: nil, richTextStore: exportRichTextStore)
        )
        let archiveURL = dir.appendingPathComponent("dupes.devtypelib")
        try archiveData.write(to: archiveURL, options: .atomic)

        let zipEntries = try InMemoryZipReader.readEntries(
            from: archiveData,
            sourcePath: archiveURL.path,
            budget: SnippetImporter.ResourceBudget(limits: .production)
        )
        let rtfBodyEntries = zipEntries.filter {
            $0.name == "\(LibraryPackage.richTextDirectoryName)/\(sharedPath)/\(RichTextDocumentStore.rtfBodyFileName)"
        }
        XCTAssertEqual(rtfBodyEntries.count, 1, "Shared RTFD package should be written once")

        let importRichTextStore = RichTextDocumentStore(
            directory: dir.appendingPathComponent("ImportRichText", isDirectory: true)
        )
        let plan = try SnippetImporter.prepareImport(from: archiveURL, richTextStore: importRichTextStore)
        let destinationStore = SnippetStore(fileURL: dir.appendingPathComponent("dest.json"))
        XCTAssertEqual(destinationStore.saveGroups([]), .saved)
        let (_, summary) = destinationStore.commitImport(plan, mode: .merge)
        XCTAssertEqual(summary.outcome, .saved)

        let restoredSnippets = destinationStore.loadSnippetGroups().flatMap(\.snippets)
        XCTAssertEqual(restoredSnippets.count, 2)
        XCTAssertEqual(restoredSnippets[0].rtfdPath, restoredSnippets[1].rtfdPath)
        let materializedBundles = try FileManager.default.contentsOfDirectory(
            atPath: importRichTextStore.richTextDirectory.path
        )
        XCTAssertEqual(materializedBundles.count, 1, "Shared RTFD package should materialize once on import")
    }

    func testDevTypeArchiveExportFailsClosedForMissingUnsafeOrSecretRTFD() throws {
        let dir = try makeTempDir("rtfd-fail-closed")
        defer { removeTempDir(dir) }

        let richTextStore = RichTextDocumentStore(
            directory: dir.appendingPathComponent("RichText", isDirectory: true)
        )

        // Missing RTFD bundle fails closed with richTextUnavailable.
        let missingSnippet = SnippetModel(
            title: "Missing Rich",
            triggerKeyword: ";missingrich",
            replacementText: "fallback",
            isPlainText: false,
            contentFormat: .rtfd,
            rtfdPath: "\(UUID().uuidString).rtfd"
        )
        XCTAssertThrowsError(
            try SnippetExporter.devTypeArchiveData(
                from: [SnippetGroup(name: "Broken", snippets: [missingSnippet])],
                options: SnippetExporter.Options(imageStore: nil, richTextStore: richTextStore)
            )
        ) { error in
            guard case SnippetExporter.ExportError.richTextUnavailable(";missingrich") = error else {
                XCTFail("Expected richTextUnavailable, got \(error)")
                return
            }
        }

        // Unsafe traversal rtfdPath fails closed with richTextUnavailable.
        let unsafeSnippet = SnippetModel(
            title: "Unsafe Rich",
            triggerKeyword: ";unsaferich",
            replacementText: "fallback",
            isPlainText: false,
            contentFormat: .rtfd,
            rtfdPath: "../escape.rtfd"
        )
        XCTAssertThrowsError(
            try SnippetExporter.devTypeArchiveData(
                from: [SnippetGroup(name: "Escape", snippets: [unsafeSnippet])],
                options: SnippetExporter.Options(imageStore: nil, richTextStore: richTextStore)
            )
        ) { error in
            guard case SnippetExporter.ExportError.richTextUnavailable(";unsaferich") = error else {
                XCTFail("Expected richTextUnavailable, got \(error)")
                return
            }
        }

        // Secret snippet with RTFD metadata must still be excluded without failing export.
        let secretRTFD = SnippetModel(
            title: "Secret Rich",
            triggerKeyword: ";secrich",
            replacementText: "secret",
            isPlainText: false,
            contentFormat: .rtfd,
            rtfdPath: "missing-secret.rtfd",
            isSecret: true
        )
        let plain = SnippetModel(title: "Public", triggerKeyword: ";pub", replacementText: "Hello")
        let archiveData = try SnippetExporter.devTypeArchiveData(
            from: [SnippetGroup(name: "Mixed", snippets: [secretRTFD, plain])],
            options: SnippetExporter.Options(imageStore: nil, richTextStore: richTextStore)
        )
        let archiveURL = dir.appendingPathComponent("secret-rtfd.devtypelib")
        try archiveData.write(to: archiveURL, options: .atomic)
        let plan = try SnippetImporter.prepareImport(from: archiveURL, richTextStore: richTextStore)
        XCTAssertEqual(plan.snippetCount, 1)
        XCTAssertEqual(plan.groups.first?.snippets.map(\.triggerKeyword), [";pub"])
    }

    func testDevTypeArchiveImportDowngradesLegacyArchiveWithMissingOrNestedRTFD() throws {
        let dir = try makeTempDir("rtfd-downgrade")
        defer { removeTempDir(dir) }

        let danglingSnippet = SnippetModel(
            title: "Legacy Rich",
            triggerKeyword: ";legacyrich",
            replacementText: "Plain fallback text",
            isPlainText: false,
            contentFormat: .rtfd,
            rtfdPath: "missing-bundle.rtfd"
        )
        let nestedSnippet = SnippetModel(
            title: "Nested Rich",
            triggerKeyword: ";nestedrich",
            replacementText: "Nested fallback text",
            isPlainText: false,
            contentFormat: .rtfd,
            rtfdPath: "nested-bundle.rtfd"
        )
        let libraryJSON = try SnippetStore.exportLibraryData(
            groups: [SnippetGroup(name: "Legacy", snippets: [danglingSnippet, nestedSnippet])]
        )
        let archiveData = try InMemoryZipWriter.writeArchive(entries: [
            InMemoryZipWriter.Entry(
                name: SnippetExporter.devTypeArchiveLibraryFileName,
                data: libraryJSON,
                compress: true
            ),
            InMemoryZipWriter.Entry(
                name: "\(LibraryPackage.richTextDirectoryName)/nested-bundle.rtfd/sub/evil.png",
                data: try makePNGData(seed: 7),
                compress: false
            )
        ])
        let archiveURL = dir.appendingPathComponent("legacy.devtypelib")
        try archiveData.write(to: archiveURL, options: .atomic)

        let importRichTextStore = RichTextDocumentStore(
            directory: dir.appendingPathComponent("ImportRichText", isDirectory: true)
        )
        let plan = try SnippetImporter.prepareImport(from: archiveURL, richTextStore: importRichTextStore)
        XCTAssertEqual(plan.snippetCount, 2)
        let downgradedDiags = plan.diagnostics.filter {
            $0.severity == .downgraded && $0.reason == .richTextDowngraded
        }
        XCTAssertEqual(downgradedDiags.count, 2)
        XCTAssertTrue(plan.notes.contains(.richTextDowngraded(2)))

        let snippets = plan.groups.flatMap(\.snippets)
        for snippet in snippets {
            XCTAssertEqual(snippet.rtfdPath, "")
            XCTAssertNil(snippet.contentFormat)
            XCTAssertFalse(snippet.isRTFDFormatted)
        }
        XCTAssertEqual(snippets.first { $0.triggerKeyword == ";legacyrich" }?.replacementText, "Plain fallback text")
        XCTAssertEqual(snippets.first { $0.triggerKeyword == ";nestedrich" }?.replacementText, "Nested fallback text")
    }

    func testDevTypeArchiveCommitFailureRollsBackStagedRTFDBundles() throws {
        let dir = try makeTempDir("rtfd-rollback")
        defer { removeTempDir(dir) }

        let exportRichTextStore = RichTextDocumentStore(
            directory: dir.appendingPathComponent("ExportRichText", isDirectory: true)
        )
        let pngData = try makePNGData(seed: 19)
        let styled = makeStyledDocumentWithAttachment(prefix: "Roll ", suffix: "back", pngData: pngData)
        let path = try exportRichTextStore.save(attributedString: styled)

        let archiveURL = dir.appendingPathComponent("rtfd-rollback.devtypelib")
        let group = SnippetGroup(name: "Rich", snippets: [
            SnippetModel(
                title: "Rich",
                triggerKeyword: ";roll",
                replacementText: "Roll back",
                isPlainText: false,
                contentFormat: .rtfd,
                rtfdPath: path
            )
        ])
        try SnippetExporter.devTypeArchiveData(
            from: [group],
            options: SnippetExporter.Options(imageStore: nil, richTextStore: exportRichTextStore)
        ).write(to: archiveURL, options: .atomic)

        let importRichTextStore = RichTextDocumentStore(
            directory: dir.appendingPathComponent("ImportRichText", isDirectory: true)
        )
        let plan = try SnippetImporter.prepareImport(from: archiveURL, richTextStore: importRichTextStore)

        let brokenStoreURL = dir.appendingPathComponent("unwritable-rtfd-store-dir", isDirectory: true)
        try FileManager.default.createDirectory(at: brokenStoreURL, withIntermediateDirectories: true)
        try Data("not a library".utf8).write(to: brokenStoreURL.appendingPathComponent("unrelated.txt"))
        let failingStore = SnippetStore(fileURL: brokenStoreURL)

        let (_, summary) = failingStore.commitImport(plan, mode: .merge)
        XCTAssertFalse(summary.outcome.didSave)

        let remaining = (try? FileManager.default.contentsOfDirectory(
            atPath: importRichTextStore.richTextDirectory.path
        )) ?? []
        XCTAssertTrue(remaining.isEmpty, "Failed commit left orphaned RTFD bundles: \(remaining)")
    }
}
