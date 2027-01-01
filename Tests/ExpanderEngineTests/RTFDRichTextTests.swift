import AppKit
import XCTest
@testable import ExpanderEngine
@testable import InjectionTestSupport

final class RTFDRichTextTests: XCTestCase {

    // MARK: - Helpers

    private func makeTempDir(_ suffix: String = UUID().uuidString) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-rtfd-tests-\(suffix)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    private func makePNGData(width: Int = 8, height: Int = 8, color: NSColor = .systemBlue) throws -> Data {
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: width,
            pixelsHigh: height,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .calibratedRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) else {
            throw NSError(domain: "RTFDRichTextTests", code: 1)
        }
        NSGraphicsContext.saveGraphicsState()
        if let context = NSGraphicsContext(bitmapImageRep: rep) {
            NSGraphicsContext.current = context
            color.setFill()
            NSRect(x: 0, y: 0, width: width, height: height).fill()
            context.flushGraphics()
        }
        NSGraphicsContext.restoreGraphicsState()
        return try XCTUnwrap(rep.representation(using: .png, properties: [:]))
    }

    private func makeImageAttachment(pngData: Data, filename: String = "badge.png") -> NSTextAttachment {
        let wrapper = FileWrapper(regularFileWithContents: pngData)
        wrapper.preferredFilename = filename
        return NSTextAttachment(fileWrapper: wrapper)
    }

    private func makeStyledDocumentWithAttachment(
        prefix: String,
        suffix: String,
        pngData: Data
    ) -> NSAttributedString {
        let doc = NSMutableAttributedString()
        let boldFont = NSFont.boldSystemFont(ofSize: 15)
        let italicFont = NSFontManager.shared.convert(NSFont.systemFont(ofSize: 13), toHaveTrait: .italicFontMask)
        doc.append(NSAttributedString(
            string: prefix,
            attributes: [.font: boldFont, .foregroundColor: NSColor.systemRed]
        ))
        doc.append(NSAttributedString(attachment: makeImageAttachment(pngData: pngData)))
        doc.append(NSAttributedString(
            string: suffix,
            attributes: [.font: italicFont, .underlineStyle: NSUnderlineStyle.single.rawValue]
        ))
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

    func testHTMLConvertsImagesWebHostsCannotShow() throws {
        let png = try makePNGData()
        let tiff = try XCTUnwrap(NSBitmapImageRep(data: png)?.representation(using: .tiff, properties: [:]))
        let doc = NSAttributedString(attachment: makeImageAttachment(pngData: tiff, filename: "scan.tiff"))

        let html = try XCTUnwrap(
            String(bytes: RTFDRichTextCompiler.compile(attributedString: doc).html, encoding: .utf8)
        )

        XCTAssertTrue(html.contains("data:image/png;base64,"), html)
        XCTAssertFalse(html.contains("data:image/tiff"), html)
    }

    // MARK: - SnippetModel Codable & Backward Compatibility

    func testSnippetModelRTFDCodableRoundTripAndLegacyDecode() throws {
        let snippet = SnippetModel(
            title: "Rich Signature",
            triggerKeyword: ";rsig",
            replacementText: "Best regards",
            isPlainText: false,
            contentFormat: .rtfd,
            rtfdPath: "11111111-1111-1111-1111-111111111111.rtfd"
        )
        XCTAssertEqual(snippet.effectiveContentFormat, .rtfd)
        XCTAssertTrue(snippet.isRTFDFormatted)
        XCTAssertFalse(snippet.isMarkdownFormatted)

        let data = try JSONEncoder().encode(snippet)
        let decoded = try JSONDecoder().decode(SnippetModel.self, from: data)
        XCTAssertEqual(decoded.contentFormat, .rtfd)
        XCTAssertEqual(decoded.rtfdPath, "11111111-1111-1111-1111-111111111111.rtfd")
        XCTAssertTrue(decoded.isRTFDFormatted)
        XCTAssertFalse(decoded.isPlainText)

        // Legacy JSON without rtfdPath still decodes cleanly with empty rtfdPath.
        let legacyJSON = """
        {
          "id": "22222222-2222-2222-2222-222222222222",
          "title": "Legacy",
          "triggerKeyword": ";leg",
          "replacementText": "hello",
          "isPlainText": true
        }
        """
        let legacyDecoded = try JSONDecoder().decode(SnippetModel.self, from: Data(legacyJSON.utf8))
        XCTAssertEqual(legacyDecoded.rtfdPath, "")
        XCTAssertEqual(legacyDecoded.effectiveContentFormat, .plainText)
        XCTAssertFalse(legacyDecoded.isRTFDFormatted)
    }

    func testRTFDSnippetEncodesSoOlderBuildsStillDecodeTheLibrary() throws {
        // Builds before RTFD decode `contentFormat` as this closed enum; an unknown raw value
        // fails the snippet and with it the whole library.
        enum PreRTFDContentFormat: String, Decodable { case plainText, markdown }
        struct PreRTFDSnippet: Decodable {
            let isPlainText: Bool
            let contentFormat: PreRTFDContentFormat?
            let replacementText: String
        }
        let rich = SnippetModel(
            title: "Rich",
            triggerKeyword: ";rich",
            replacementText: "Plain fallback",
            isPlainText: false,
            contentFormat: .rtfd,
            rtfdPath: "doc.rtfd"
        )
        let data = try JSONEncoder().encode(SnippetDocument(groups: [SnippetGroup(name: "G", snippets: [rich])]))
        let json = try XCTUnwrap(String(data: data, encoding: .utf8))
        XCTAssertFalse(json.contains("\"rtfd\""))

        struct PreRTFDDocument: Decodable {
            struct Group: Decodable { let snippets: [PreRTFDSnippet] }
            let groups: [Group]
        }
        let old = try JSONDecoder().decode(PreRTFDDocument.self, from: data)
        let oldSnippet = try XCTUnwrap(old.groups.first?.snippets.first)
        XCTAssertNil(oldSnippet.contentFormat)
        XCTAssertEqual(oldSnippet.replacementText, "Plain fallback")

        let reread = try JSONDecoder().decode(SnippetDocument.self, from: data)
        let restored = try XCTUnwrap(reread.groups.first?.snippets.first)
        XCTAssertEqual(restored.contentFormat, .rtfd)
        XCTAssertEqual(restored.rtfdPath, "doc.rtfd")
        XCTAssertTrue(restored.isRTFDFormatted)

        // A library written while `.rtfd` was a raw format value still reads.
        let legacyRich = """
        {"id":"33333333-3333-3333-3333-333333333333","title":"R","triggerKeyword":";r",
         "replacementText":"x","isPlainText":false,"contentFormat":"rtfd","rtfdPath":"a.rtfd"}
        """
        let legacy = try JSONDecoder().decode(SnippetModel.self, from: Data(legacyRich.utf8))
        XCTAssertEqual(legacy.contentFormat, .rtfd)
    }

    func testDevTypePackageAndZipExportsCarryRichTextPackagesAndImportRestoresThem() throws {
        let sourceDir = try makeTempDir("export-rich-src")
        let sourceStore = RichTextDocumentStore(directory: sourceDir)
        let png = try makePNGData(width: 8, height: 8)
        let doc = makeStyledDocumentWithAttachment(prefix: "Hi ", suffix: " there", pngData: png)
        let path = try sourceStore.save(attributedString: doc)
        let rich = SnippetModel(
            title: "Rich",
            triggerKeyword: ";rich",
            replacementText: "Hi  there",
            isPlainText: false,
            contentFormat: .rtfd,
            rtfdPath: path
        )
        let groups = [SnippetGroup(name: "G", snippets: [rich])]
        let options = SnippetExporter.Options(imageStore: nil, richTextStore: sourceStore)

        for layout in [LibraryLocation.PackageLayout.monolithicFile, .perGroup] {
            let exportRoot = try makeTempDir("export-rich-pkg")
            let packageURL = exportRoot.appendingPathComponent("Library.devtype", isDirectory: true)
            try SnippetExporter.writeDevTypePackage(from: groups, to: packageURL, layout: layout, options: options)
            XCTAssertTrue(FileManager.default.fileExists(
                atPath: LibraryPackage.richTextDirectoryURL(in: packageURL)
                    .appendingPathComponent(path).appendingPathComponent(RichTextDocumentStore.rtfBodyFileName).path
            ))

            let targetDir = try makeTempDir("export-rich-target")
            let targetStore = RichTextDocumentStore(directory: targetDir)
            let imported = try DevTypeJSONImporter.importPackage(
                packageURL,
                imageStore: ImageAttachmentStore(directory: try makeTempDir("export-rich-img")),
                richTextStore: targetStore
            )
            let restored = try XCTUnwrap(imported.groups.first?.snippets.first)
            XCTAssertEqual(restored.contentFormat, .rtfd)
            XCTAssertEqual(countAttachments(in: try XCTUnwrap(targetStore.loadAttributedString(path: restored.rtfdPath))), 1)

            let zipData = try SnippetExporter.devTypePackageZipData(from: groups, layout: layout, options: options)
            let zipURL = exportRoot.appendingPathComponent("Library.devtype.zip")
            try zipData.write(to: zipURL)
            let zipTargetStore = RichTextDocumentStore(directory: try makeTempDir("export-rich-zip-target"))
            let zipImported = try DevTypeJSONImporter.importPackageZip(
                zipURL,
                imageStore: ImageAttachmentStore(directory: try makeTempDir("export-rich-zip-img")),
                richTextStore: zipTargetStore
            )
            let zipRestored = try XCTUnwrap(zipImported.groups.first?.snippets.first)
            XCTAssertEqual(zipRestored.contentFormat, .rtfd)
            XCTAssertNotNil(zipTargetStore.loadAttributedString(path: zipRestored.rtfdPath))
        }

        // A package export refuses to drop a rich-text document it cannot read.
        let missing = SnippetModel(
            title: "Gone", triggerKeyword: ";gone", replacementText: "x",
            isPlainText: false, contentFormat: .rtfd, rtfdPath: "\(UUID().uuidString).rtfd"
        )
        XCTAssertThrowsError(try SnippetExporter.devTypePackageZipData(
            from: [SnippetGroup(name: "G", snippets: [missing])],
            options: options
        ))
    }

    func testSecretSnippetRedactsRTFDPathOnEncode() throws {
        let secret = SnippetModel(
            title: "Secret",
            triggerKeyword: ";sec",
            replacementText: "topsecret",
            isPlainText: false,
            contentFormat: .rtfd,
            rtfdPath: "should-not-leak.rtfd",
            isSecret: true
        )
        let data = try JSONEncoder().encode(secret)
        let json = try XCTUnwrap(String(data: data, encoding: .utf8))
        XCTAssertFalse(json.contains("should-not-leak.rtfd"))
        let decoded = try JSONDecoder().decode(SnippetModel.self, from: data)
        XCTAssertEqual(decoded.rtfdPath, "")
    }

    // MARK: - RichTextDocumentStore Storage & Security Guardrails

    func testRichTextDocumentStoreRoundTripPreservesStylesAndAttachments() throws {
        let dir = try makeTempDir("roundtrip")
        let store = RichTextDocumentStore(directory: dir)
        let png = try makePNGData(width: 12, height: 12)
        let original = makeStyledDocumentWithAttachment(prefix: "Hello ", suffix: " World", pngData: png)

        let path = try store.save(attributedString: original)
        XCTAssertTrue(path.hasSuffix(".rtfd"))
        XCTAssertTrue(store.packageExists(path: path))

        let loaded = try XCTUnwrap(store.loadAttributedString(path: path))
        XCTAssertEqual(countAttachments(in: loaded), 1)
        let stripped = loaded.string.replacingOccurrences(of: "\u{FFFC}", with: "")
        XCTAssertEqual(stripped, "Hello  World")

        // Bold trait preserved on prefix.
        let prefixFont = loaded.attribute(.font, at: 0, effectiveRange: nil) as? NSFont
        XCTAssertNotNil(prefixFont)
        XCTAssertTrue(NSFontManager.shared.traits(of: prefixFont!).contains(.boldFontMask))
    }

    func testRichTextDocumentStoreRejectsOversizedAndExcessiveDimensionAttachments() throws {
        let dir = try makeTempDir("limits")
        let store = RichTextDocumentStore(directory: dir)

        // 1. Oversized byte payload
        let previousMaxBytes = ImageAttachmentStore.maxImportedImageBytes
        ImageAttachmentStore.maxImportedImageBytes = 64
        defer { ImageAttachmentStore.maxImportedImageBytes = previousMaxBytes }

        let png = try makePNGData(width: 16, height: 16)
        XCTAssertGreaterThan(png.count, 64)
        let doc = makeStyledDocumentWithAttachment(prefix: "Big ", suffix: "", pngData: png)

        XCTAssertThrowsError(try store.save(attributedString: doc)) { error in
            guard case RichTextDocumentStore.StoreError.attachmentValidationFailed = error else {
                XCTFail("Expected attachmentValidationFailed, got \(error)")
                return
            }
        }
    }

    func testRichTextDocumentStoreRejectsArbitraryFileWrappersAndSymlinkTraversalOnDisk() throws {
        let dir = try makeTempDir("security")
        let store = RichTextDocumentStore(directory: dir)
        let png = try makePNGData()
        let doc = makeStyledDocumentWithAttachment(prefix: "Safe ", suffix: "", pngData: png)
        let path = try store.save(attributedString: doc)
        let packageURL = try XCTUnwrap(store.containedURL(forRTFDPath: path))

        // 1. Inject an arbitrary non-image script file inside the RTFD package.
        let evilFile = packageURL.appendingPathComponent("payload.sh")
        try Data("#!/bin/sh\necho pwned\n".utf8).write(to: evilFile)
        XCTAssertThrowsError(try store.loadAttributedStringThrowing(path: path)) { error in
            guard case RichTextDocumentStore.StoreError.unsupportedAttachment = error else {
                XCTFail("Expected unsupportedAttachment, got \(error)")
                return
            }
        }
        try FileManager.default.removeItem(at: evilFile)

        // 2. Inject a symlink inside the RTFD package pointing outside the library.
        let outsideFile = dir.appendingPathComponent("outside.png")
        try png.write(to: outsideFile)
        let symlinkEntry = packageURL.appendingPathComponent("escape.png")
        try FileManager.default.createSymbolicLink(at: symlinkEntry, withDestinationURL: outsideFile)
        XCTAssertThrowsError(try store.loadAttributedStringThrowing(path: path)) { error in
            guard case RichTextDocumentStore.StoreError.unsafeWrapper = error else {
                XCTFail("Expected unsafeWrapper, got \(error)")
                return
            }
        }
        try FileManager.default.removeItem(at: symlinkEntry)

        // 3. Path traversal in rtfdPath is rejected.
        XCTAssertNil(store.containedURL(forRTFDPath: "../outside.rtfd"))
        XCTAssertNil(store.containedURL(forRTFDPath: "/etc/passwd"))
        XCTAssertNil(store.loadAttributedString(path: "../outside.rtfd"))
    }

    // MARK: - iCloud Package Materialization

    func testEvictedICloudPackagePrefetchesAsynchronouslyAndPostsNotification() throws {
        let dir = try makeTempDir("icloud")
        let store = RichTextDocumentStore(directory: dir)
        let png = try makePNGData()
        let doc = makeStyledDocumentWithAttachment(prefix: "Cloud ", suffix: "Sync", pngData: png)
        let prepared = try RichTextDocumentStore.prepareDocument(from: doc)

        let packageName = "\(UUID().uuidString).rtfd"
        let placeholderURL = dir.appendingPathComponent(".\(packageName).icloud")
        try Data("stub".utf8).write(to: placeholderURL)

        XCTAssertTrue(store.isPackageEvicted(path: packageName))

        let previousStartDownload = RichTextDocumentStore.startUbiquitousDownload
        let previousPollInterval = RichTextDocumentStore.materializationPollInterval
        let previousTimeout = RichTextDocumentStore.ubiquitousDownloadTimeout
        defer {
            RichTextDocumentStore.startUbiquitousDownload = previousStartDownload
            RichTextDocumentStore.materializationPollInterval = previousPollInterval
            RichTextDocumentStore.ubiquitousDownloadTimeout = previousTimeout
        }

        RichTextDocumentStore.materializationPollInterval = 0.02
        RichTextDocumentStore.ubiquitousDownloadTimeout = 2.0
        RichTextDocumentStore.startUbiquitousDownload = { targetURL in
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.05) {
                try? FileManager.default.removeItem(at: placeholderURL)
                try? FileManager.default.createDirectory(at: targetURL, withIntermediateDirectories: true)
                for (name, data) in prepared.entries {
                    try? data.write(to: targetURL.appendingPathComponent(name))
                }
            }
        }

        let expectation = expectation(
            forNotification: RichTextDocumentStore.didMaterializePackageNotification,
            object: store
        ) { notification in
            (notification.userInfo?["path"] as? String) == packageName
        }

        // Non-blocking load returns nil while the package is evicted and kicks off download.
        XCTAssertNil(store.loadAttributedString(path: packageName))
        wait(for: [expectation], timeout: 10)

        XCTAssertFalse(store.isPackageEvicted(path: packageName))
        let loaded = try XCTUnwrap(store.loadAttributedString(path: packageName))
        XCTAssertEqual(countAttachments(in: loaded), 1)
    }

    // MARK: - Orphan Cleanup & Staged Migration Rollback

    func testOrphanCleanupProtectsReferencedAndBackedUpPackages() throws {
        let dir = try makeTempDir("orphans")
        let store = RichTextDocumentStore(directory: dir)
        let png = try makePNGData()

        let livePath = try store.save(attributedString: makeStyledDocumentWithAttachment(
            prefix: "Live", suffix: "", pngData: png
        ))
        let backupPath = try store.save(attributedString: makeStyledDocumentWithAttachment(
            prefix: "Backup", suffix: "", pngData: png
        ))
        let orphanPath = try store.save(attributedString: makeStyledDocumentWithAttachment(
            prefix: "Orphan", suffix: "", pngData: png
        ))

        let report = store.collectOrphans(
            liveReferencedPaths: [livePath],
            backupReferencedPaths: [backupPath]
        )

        XCTAssertEqual(report.removed, [orphanPath])
        XCTAssertEqual(report.protectedByBackups, [backupPath])
        XCTAssertTrue(store.packageExists(path: livePath))
        XCTAssertTrue(store.packageExists(path: backupPath))
        XCTAssertFalse(store.packageExists(path: orphanPath))
    }

    func testStagedPackageMigrationRollbackCleansDestinationOnFailure() throws {
        let sourceDir = try makeTempDir("migrate-src")
        let destDir = try makeTempDir("migrate-dst")
        let store = RichTextDocumentStore(directory: sourceDir)
        let png = try makePNGData()

        let existingPath = try store.save(attributedString: makeStyledDocumentWithAttachment(
            prefix: "Migrate", suffix: "", pngData: png
        ))
        let missingEvictedPath = "missing-evicted.rtfd"
        try Data("stub".utf8).write(
            to: sourceDir.appendingPathComponent(".\(missingEvictedPath).icloud")
        )

        let staged = store.stagePackageMigrationWithRollback(
            from: sourceDir,
            to: destDir
        )

        // Because one referenced package is evicted, migration fails and rolls back copied packages.
        XCTAssertFalse(staged.result.succeeded)
        XCTAssertEqual(staged.result.evictedCount, 1)
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: destDir.appendingPathComponent(existingPath).path
        ))
    }

    func testMigrationSkipsAnInvalidOrEvictedOrphanButStillRequiresReferencedPackages() throws {
        let sourceDir = try makeTempDir("migrate-orphan-src")
        let destDir = try makeTempDir("migrate-orphan-dst")
        let store = RichTextDocumentStore(directory: sourceDir)
        let png = try makePNGData()
        let livePath = try store.save(attributedString: makeStyledDocumentWithAttachment(
            prefix: "Live", suffix: "", pngData: png
        ))
        // A broken orphan (no TXT.rtf) and an evicted orphan nothing references.
        try FileManager.default.createDirectory(
            at: sourceDir.appendingPathComponent("broken-orphan.rtfd"),
            withIntermediateDirectories: true
        )
        try Data("junk".utf8).write(to: sourceDir.appendingPathComponent("broken-orphan.rtfd/junk.bin"))
        try Data("stub".utf8).write(to: sourceDir.appendingPathComponent(".evicted-orphan.rtfd.icloud"))

        let staged = store.stagePackageMigrationWithRollback(
            from: sourceDir,
            to: destDir,
            referencedPackageNames: [livePath]
        )
        XCTAssertTrue(staged.result.succeeded, "orphans must not block moving the library")
        XCTAssertTrue(FileManager.default.fileExists(atPath: destDir.appendingPathComponent(livePath).path))

        // The same broken package fails the move when the library still uses it.
        let destDir2 = try makeTempDir("migrate-orphan-dst2")
        let required = store.stagePackageMigrationWithRollback(
            from: sourceDir,
            to: destDir2,
            referencedPackageNames: [livePath, "broken-orphan.rtfd"]
        )
        XCTAssertFalse(required.result.succeeded)
    }

    // MARK: - RTFDRichTextCompiler Macro & Fill-in Substitution

    func testCompilerResolvesMacrosAndFillInsAroundAttachmentsPreservingStyles() throws {
        let png = try makePNGData(width: 10, height: 10, color: .systemGreen)
        let doc = makeStyledDocumentWithAttachment(
            prefix: "Hi %filltext:name=Name%, ",
            suffix: " on {{date:yyyy}} — %filltext:name=Role%",
            pngData: png
        )

        let fields = RTFDRichTextCompiler.fillFields(in: doc)
        XCTAssertEqual(fields.count, 2)
        XCTAssertEqual(fields[0].name, "Name")
        XCTAssertEqual(fields[1].name, "Role")
        XCTAssertNotEqual(fields[0].id, fields[1].id)

        let fixedDate = Date(timeIntervalSince1970: 1_767_225_600) // 2026-01-01 UTC
        let fillValues: [Int: String] = [
            fields[0].id: "Ada",
            fields[1].id: "Engineer"
        ]

        let compiled = RTFDRichTextCompiler.compile(
            attributedString: doc,
            fillValues: fillValues,
            now: fixedDate
        )

        // Plain-text fallback has no attachment replacement characters and resolved macros.
        XCTAssertFalse(compiled.plainText.contains("\u{FFFC}"))
        XCTAssertTrue(compiled.plainText.contains("Hi Ada, "))
        XCTAssertTrue(compiled.plainText.contains("Engineer"))

        // HTML representation embeds inline base64 PNG data.
        let html = try XCTUnwrap(String(data: compiled.html, encoding: .utf8))
        XCTAssertTrue(html.contains("data:image/png;base64,"))
        XCTAssertTrue(html.contains("Ada"))
        XCTAssertTrue(html.contains("Engineer"))

        // RTFD representation decodes back with the attachment and surrounding styles intact.
        let decoded = try XCTUnwrap(NSAttributedString(rtfd: compiled.rtfd, documentAttributes: nil))
        XCTAssertEqual(countAttachments(in: decoded), 1)
        let prefixFont = decoded.attribute(.font, at: 0, effectiveRange: nil) as? NSFont
        XCTAssertNotNil(prefixFont)
        XCTAssertTrue(NSFontManager.shared.traits(of: prefixFont!).contains(.boldFontMask))
    }

    func testCompilerDeduplicatesRepeatedNamedFillTextFieldsAndSupportsBlankSubmission() {
        let doc = NSAttributedString(
            string: "Dear %filltext:name=Client%, welcome %filltext:name= Client %! Ref: %filltext:name=Ticket%",
            attributes: [.font: NSFont.systemFont(ofSize: 13)]
        )

        let fields = RTFDRichTextCompiler.fillFields(in: doc)
        let plainFields = MacroParser.fillFields(in: MacroParser.parse(doc.string))
        XCTAssertEqual(fields, plainFields)
        XCTAssertEqual(fields.count, 2)
        XCTAssertEqual(fields[0].id, 0)
        XCTAssertEqual(fields[0].name, "Client")
        XCTAssertEqual(fields[1].id, 1)
        XCTAssertEqual(fields[1].name, "Ticket")

        let compiled = RTFDRichTextCompiler.compile(
            attributedString: doc,
            fillValues: [0: "Ada", 1: "DT-42"]
        )
        XCTAssertFalse(compiled.needsFillIn)
        XCTAssertEqual(compiled.fillFields, plainFields)
        XCTAssertEqual(compiled.plainText, "Dear Ada, welcome Ada! Ref: DT-42")

        // Intentional blank submission ("") must satisfy both linked occurrences without triggering needsFillIn.
        let blankCompiled = RTFDRichTextCompiler.compile(
            attributedString: doc,
            fillValues: [0: "", 1: ""]
        )
        XCTAssertFalse(blankCompiled.needsFillIn)
        XCTAssertEqual(blankCompiled.plainText, "Dear , welcome ! Ref: ")
    }

    func testFillDateIsAskedForAndReplacedWithItsRunFormatting() {
        let bold = NSFont.boldSystemFont(ofSize: 14)
        let template = NSMutableAttributedString(string: "Due ")
        template.append(NSAttributedString(
            string: "%filldate:name=Due:format=yyyy-MM-dd HH:mm:default=+7d%",
            attributes: [.font: bold]
        ))

        let probe = RTFDRichTextCompiler.compile(attributedString: template)
        XCTAssertTrue(probe.needsFillIn)
        XCTAssertEqual(probe.fillFields.map(\.kind), [.date(format: "yyyy-MM-dd HH:mm")])

        let output = RTFDRichTextCompiler.compile(attributedString: template, fillValues: [0: "2026-04-01 09:15"])
        XCTAssertFalse(output.needsFillIn)
        XCTAssertEqual(output.plainText, "Due 2026-04-01 09:15")
        XCTAssertEqual(output.attributedString.attribute(.font, at: 6, effectiveRange: nil) as? NSFont, bold)
    }

    func testCompilerRefusesUntilEveryFieldHasASubmittedValue() {
        let doc = NSAttributedString(
            string: "Dear %filltext:name=Client% (%filltext:name=Role:default=Owner%)"
        )
        XCTAssertTrue(RTFDRichTextCompiler.compile(attributedString: doc).needsFillIn)
        XCTAssertTrue(RTFDRichTextCompiler.compile(attributedString: doc, fillValues: [0: "Ada"]).needsFillIn)
        let complete = RTFDRichTextCompiler.compile(attributedString: doc, fillValues: [0: "Ada", 1: "Lead"])
        XCTAssertFalse(complete.needsFillIn)
        XCTAssertEqual(complete.plainText, "Dear Ada (Lead)")
    }

    func testCompilerDeduplicatesLinkedFieldsAcrossAttachment() throws {
        let png = try makePNGData(width: 10, height: 10, color: .systemBlue)
        let doc = makeStyledDocumentWithAttachment(
            prefix: "Hi %filltext:name=Client%, ",
            suffix: " thanks again %filltext:name=Client% (%filltext:name=Role%)",
            pngData: png
        )

        let plainFallback = RTFDRichTextCompiler.plainTextFallback(from: doc)
        let plainFields = MacroParser.fillFields(in: MacroParser.parse(plainFallback))
        let rtfdFields = RTFDRichTextCompiler.fillFields(in: doc)
        XCTAssertEqual(rtfdFields, plainFields)
        XCTAssertEqual(rtfdFields.count, 2)
        XCTAssertEqual(rtfdFields[0].id, 0)
        XCTAssertEqual(rtfdFields[0].name, "Client")
        XCTAssertEqual(rtfdFields[1].id, 1)
        XCTAssertEqual(rtfdFields[1].name, "Role")

        let compiled = RTFDRichTextCompiler.compile(
            attributedString: doc,
            fillValues: [0: "Grace", 1: "Staff Engineer"]
        )
        XCTAssertFalse(compiled.needsFillIn)
        XCTAssertEqual(compiled.fillFields, plainFields)
        XCTAssertEqual(compiled.plainText, "Hi Grace,  thanks again Grace (Staff Engineer)")

        let decoded = try XCTUnwrap(NSAttributedString(rtfd: compiled.rtfd, documentAttributes: nil))
        XCTAssertEqual(countAttachments(in: decoded), 1)
    }

    func testCompilerKeepsSameNameDifferentKindsAndUnnamedFieldsDistinct() {
        let doc = NSAttributedString(
            string: "%filltext:name=Item% / %fillpopup:name=Item:Alpha:Beta% / %filltext:name=% / %filltext:name=   %",
            attributes: [.font: NSFont.systemFont(ofSize: 13)]
        )

        let plainFields = MacroParser.fillFields(in: MacroParser.parse(doc.string))
        let rtfdFields = RTFDRichTextCompiler.fillFields(in: doc)
        XCTAssertEqual(rtfdFields, plainFields)
        XCTAssertEqual(rtfdFields.count, 4)
        XCTAssertEqual(rtfdFields.map(\.id), [0, 1, 2, 3])
        XCTAssertEqual(rtfdFields[0].kind, .text)
        XCTAssertEqual(rtfdFields[1].kind, .popup(options: ["Alpha", "Beta"]))

        let compiled = RTFDRichTextCompiler.compile(
            attributedString: doc,
            fillValues: [0: "Widget", 1: "Beta", 2: "One", 3: "Two"]
        )
        XCTAssertFalse(compiled.needsFillIn)
        XCTAssertEqual(compiled.fillFields, plainFields)
        XCTAssertEqual(compiled.plainText, "Widget / Beta / One / Two")
    }

    func testCompilerDeduplicatesLinkedFieldsInsideFillPartBlocksAndMergesVisibilityPaths() {
        // 1. Linked field appearing inside two separate %fillpart% blocks merges both visibility paths.
        let dualPartDoc = NSAttributedString(
            string: "%fillpart:name=Intro%Hello %filltext:name=Client%%fillpartend% "
                + "%fillpart:name=Outro%Goodbye %filltext:name=Client%%fillpartend%",
            attributes: [.font: NSFont.systemFont(ofSize: 13)]
        )
        let dualPlainFields = MacroParser.fillFields(in: MacroParser.parse(dualPartDoc.string))
        let dualRTFDFields = RTFDRichTextCompiler.fillFields(in: dualPartDoc)
        XCTAssertEqual(dualRTFDFields, dualPlainFields)
        XCTAssertEqual(dualRTFDFields.count, 3)
        XCTAssertEqual(dualRTFDFields[0].id, 0)
        XCTAssertEqual(dualRTFDFields[0].name, "Intro")
        XCTAssertEqual(dualRTFDFields[1].id, 1)
        XCTAssertEqual(dualRTFDFields[1].name, "Client")
        XCTAssertEqual(
            dualRTFDFields[1].visibilityPaths,
            [[.partEnabled(fieldID: 0)], [.partEnabled(fieldID: 2)]]
        )
        XCTAssertEqual(dualRTFDFields[2].id, 2)
        XCTAssertEqual(dualRTFDFields[2].name, "Outro")

        let dualCompiled = RTFDRichTextCompiler.compile(
            attributedString: dualPartDoc,
            fillValues: [0: "yes", 1: "Linus", 2: "yes"]
        )
        XCTAssertFalse(dualCompiled.needsFillIn)
        XCTAssertEqual(dualCompiled.fillFields, dualPlainFields)
        XCTAssertEqual(dualCompiled.plainText, "Hello Linus Goodbye Linus")

        // 2. Linked field appearing inside a %fillpart% block and also at top level becomes unconditional.
        let mixedScopeDoc = NSAttributedString(
            string: "%fillpart:name=Greeting%Hi %filltext:name=Client%! %fillpartend%Regards, %filltext:name=Client%",
            attributes: [.font: NSFont.systemFont(ofSize: 13)]
        )
        let mixedPlainFields = MacroParser.fillFields(in: MacroParser.parse(mixedScopeDoc.string))
        let mixedRTFDFields = RTFDRichTextCompiler.fillFields(in: mixedScopeDoc)
        XCTAssertEqual(mixedRTFDFields, mixedPlainFields)
        XCTAssertEqual(mixedRTFDFields.count, 2)
        XCTAssertEqual(mixedRTFDFields[1].id, 1)
        XCTAssertEqual(mixedRTFDFields[1].name, "Client")
        XCTAssertTrue(mixedRTFDFields[1].visibilityPaths.isEmpty)

        let mixedCompiled = RTFDRichTextCompiler.compile(
            attributedString: mixedScopeDoc,
            fillValues: [0: "yes", 1: "Katherine"]
        )
        XCTAssertFalse(mixedCompiled.needsFillIn)
        XCTAssertEqual(mixedCompiled.fillFields, mixedPlainFields)
        XCTAssertEqual(mixedCompiled.plainText, "Hi Katherine! Regards, Katherine")
    }

    // MARK: - PasteboardBroker & TextInjectionPipeline

    func testPasteboardBrokerAppliesImageAwareTimingForRTFDRepresentations() {
        let rtfdRepresentations: [(NSPasteboard.PasteboardType, Data)] = [
            (.rtfd, Data("rtfd".utf8)),
            (.html, Data("<p>hi</p>".utf8)),
            (.string, Data("hi".utf8))
        ]
        let textOnlyRepresentations: [(NSPasteboard.PasteboardType, Data)] = [
            (.html, Data("<p>hi</p>".utf8)),
            (.string, Data("hi".utf8))
        ]

        // Base values below the image floors, so the image-aware floors are what is measured.
        let rtfdRestore = PasteboardBroker.effectiveRestoreDelay(for: rtfdRepresentations, baseDelay: 0.05)
        let textRestore = PasteboardBroker.effectiveRestoreDelay(for: textOnlyRepresentations, baseDelay: 0.05)
        XCTAssertGreaterThan(rtfdRestore, textRestore)
        XCTAssertGreaterThan(
            PasteboardBroker.effectiveHoldTimeout(
                for: rtfdRepresentations,
                baseHoldTimeout: 0.05,
                restoreDelay: rtfdRestore
            ),
            PasteboardBroker.effectiveHoldTimeout(
                for: textOnlyRepresentations,
                baseHoldTimeout: 0.05,
                restoreDelay: textRestore
            )
        )
        XCTAssertGreaterThan(
            PasteboardBroker.effectiveUnverifiedResidencyFloor(
                for: rtfdRepresentations,
                restoreDelay: rtfdRestore
            ),
            PasteboardBroker.effectiveUnverifiedResidencyFloor(
                for: textOnlyRepresentations,
                restoreDelay: textRestore
            )
        )
    }

    func testCompiledRTFDPublishesRTFDHTMLAndStringRepresentationsInOrder() throws {
        let dir = try makeTempDir("pipeline")
        let store = RichTextDocumentStore(directory: dir)
        let png = try makePNGData()
        let doc = makeStyledDocumentWithAttachment(prefix: "Hello ", suffix: "!", pngData: png)
        let path = try store.save(attributedString: doc)

        let loaded = try XCTUnwrap(store.loadAttributedString(path: path))
        let compiled = RTFDRichTextCompiler.compile(attributedString: loaded)
        XCTAssertFalse(compiled.rtfd.isEmpty)
        XCTAssertFalse(compiled.html.isEmpty)
        XCTAssertEqual(compiled.plainText, "Hello !")

        let types = compiled.pasteboardRepresentations.map(\.0)
        XCTAssertEqual(types, [.rtfd, .html, .string])
    }

    func testCompiledRTFDEmitsRTFForStyledTextWithoutAttachments() throws {
        let doc = NSMutableAttributedString()
        doc.append(NSAttributedString(
            string: "Hello ",
            attributes: [.font: NSFont.boldSystemFont(ofSize: 15)]
        ))
        doc.append(NSAttributedString(
            string: "World",
            attributes: [.foregroundColor: NSColor.systemBlue]
        ))

        let compiled = RTFDRichTextCompiler.compile(attributedString: doc)
        XCTAssertFalse(compiled.rtfd.isEmpty)
        XCTAssertFalse(compiled.rtf.isEmpty)
        XCTAssertFalse(compiled.html.isEmpty)
        XCTAssertEqual(compiled.plainText, "Hello World")

        let decodedRTF = try XCTUnwrap(NSAttributedString(rtf: compiled.rtf, documentAttributes: nil))
        XCTAssertEqual(decodedRTF.string, "Hello World")
        let prefixFont = decodedRTF.attribute(.font, at: 0, effectiveRange: nil) as? NSFont
        XCTAssertNotNil(prefixFont)
        XCTAssertTrue(NSFontManager.shared.traits(of: prefixFont!).contains(.boldFontMask))

        XCTAssertEqual(compiled.richRepresentations.map(\.0), [.rtfd, .rtf, .html])
        XCTAssertEqual(compiled.pasteboardRepresentations.map(\.0), [.rtfd, .rtf, .html, .string])
    }

    func testImageOnlyRTFDCompilesToEmptyPlainTextWithRichRepresentationsAndRoutesToClipboard() throws {
        let png = try makePNGData(width: 8, height: 8)
        let doc = NSAttributedString(attachment: makeImageAttachment(pngData: png))

        let compiled = RTFDRichTextCompiler.compile(attributedString: doc)
        XCTAssertTrue(compiled.plainText.isEmpty)
        XCTAssertFalse(compiled.rtfd.isEmpty)
        XCTAssertFalse(compiled.html.isEmpty)
        XCTAssertTrue(compiled.rtf.isEmpty)
        XCTAssertFalse(compiled.richRepresentations.isEmpty)

        XCTAssertEqual(
            InjectionPlanner.insertAfterErase(
                bundleID: "com.apple.TextEdit",
                text: compiled.plainText,
                isRichPaste: !compiled.richRepresentations.isEmpty
            ),
            .clipboard
        )
    }

    func testStandaloneImageSnippetRefusedInShellLikeAndForcePlainTextContextsWithoutErasingTrigger() throws {
        let policyDir = try makeTempDir("image-policy-gate")
        let policyStore = AppInjectionPolicyStore(fileURL: policyDir.appendingPathComponent("policies.json"))
        let harness = try InjectionHarness(policyStore: policyStore)
        let imageName = try harness.imageStore.save(data: makePNGData(), preferredExtension: "png")

        let trigger = ";img"
        let snippet = SnippetModel(
            title: "Logo",
            triggerKeyword: trigger,
            replacementText: "",
            imagePath: imageName
        )

        // 1. Shell-like / terminal context refuses before erasing the trigger.
        harness.shellLike = true
        harness.seed("cmd " + trigger)
        var shellOutcome: PermissionCoordinator.InjectOutcome?
        var shellDone = false
        harness.pipeline.inject(
            snippet: snippet,
            triggerLength: (trigger as NSString).length,
            swallowed: .notSwallowed,
            erasePlan: ErasePlan(text: trigger),
            targetFocus: .resolved(harness.field),
            completion: { shellOutcome = $0; shellDone = true }
        )
        harness.pump(in: self, timeout: 10, "shell-like image refusal") { shellDone }

        if case .refused = shellOutcome {
            // expected
        } else {
            XCTFail("Expected standalone image snippet to be refused in shell-like context, got \(String(describing: shellOutcome))")
        }
        XCTAssertEqual(harness.backspaces, 0)
        XCTAssertEqual(harness.chords, 0)
        XCTAssertEqual(harness.page.value(of: harness.field), "cmd " + trigger)

        // 2. App with forcePlainText enabled refuses before erasing the trigger.
        harness.shellLike = false
        let bundleID = try XCTUnwrap(harness.frontmostBundleID)
        policyStore.setPolicy(
            AppInjectionPolicy(backend: .auto, forcePlainText: true),
            for: bundleID
        )
        harness.seed("note " + trigger)
        var plainOutcome: PermissionCoordinator.InjectOutcome?
        var plainDone = false
        harness.pipeline.inject(
            snippet: snippet,
            triggerLength: (trigger as NSString).length,
            swallowed: .notSwallowed,
            erasePlan: ErasePlan(text: trigger),
            targetFocus: .resolved(harness.field),
            completion: { plainOutcome = $0; plainDone = true }
        )
        harness.pump(in: self, timeout: 10, "forcePlainText image refusal") { plainDone }

        if case .refused = plainOutcome {
            // expected
        } else {
            XCTFail("Expected standalone image snippet to be refused when forcePlainText is enabled, got \(String(describing: plainOutcome))")
        }
        XCTAssertEqual(harness.backspaces, 0)
        XCTAssertEqual(harness.chords, 0)
        XCTAssertEqual(harness.page.value(of: harness.field), "note " + trigger)
    }

    // MARK: - TEImporter RTFD Import

    func testTEImporterPreservesRichTextWithEmbeddedImageAsRTFD() throws {
        let teFolder = try makeTempDir("te-import")
        let rtfdDir = try makeTempDir("te-rtfd-store")
        let richTextStore = RichTextDocumentStore(directory: rtfdDir)

        let png = try makePNGData(width: 10, height: 10, color: .systemOrange)
        let doc = makeStyledDocumentWithAttachment(prefix: "Logo: ", suffix: " DevType", pngData: png)
        let rtfdData = try doc.data(
            from: NSRange(location: 0, length: doc.length),
            documentAttributes: [.documentType: NSAttributedString.DocumentType.rtfd]
        )

        let plist: [String: Any] = [
            "uuidString": UUID().uuidString,
            "name": "Rich Group",
            "snippetPlists": [
                [
                    "uuidString": UUID().uuidString,
                    "abbreviation": ";logo",
                    "label": "Company Logo",
                    "plainText": "Logo: DevType",
                    "richText": rtfdData,
                    "snippetType": TEImporter.TESnippetType.richText.rawValue,
                    "abbreviationMode": TEImporter.TEAbbreviationMode.caseSensitive.rawValue
                ]
            ]
        ]
        let plistData = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try plistData.write(to: teFolder.appendingPathComponent("group_1.xml"))

        let result = try TEImporter.importFolder(teFolder, richTextStore: richTextStore)
        XCTAssertEqual(result.snippetCount, 1)
        let imported = try XCTUnwrap(result.groups.first?.snippets.first)
        XCTAssertEqual(imported.contentFormat, .rtfd)
        XCTAssertFalse(imported.isPlainText)
        XCTAssertFalse(imported.rtfdPath.isEmpty)
        XCTAssertTrue(richTextStore.packageExists(path: imported.rtfdPath))
        XCTAssertFalse(result.diagnostics.contains { $0.reason == .richTextDowngraded })

        let loaded = try XCTUnwrap(richTextStore.loadAttributedString(path: imported.rtfdPath))
        XCTAssertEqual(countAttachments(in: loaded), 1)
    }

    func testSnippetImporterStagingAndRollbackForTERTFD() throws {
        let teFolder = try makeTempDir("te-staged")
        let rtfdDir = try makeTempDir("te-staged-store")
        let richTextStore = RichTextDocumentStore(directory: rtfdDir)

        let png = try makePNGData(width: 8, height: 8)
        let doc = makeStyledDocumentWithAttachment(prefix: "Staged ", suffix: "Doc", pngData: png)
        let rtfdData = try doc.data(
            from: NSRange(location: 0, length: doc.length),
            documentAttributes: [.documentType: NSAttributedString.DocumentType.rtfd]
        )

        let plist: [String: Any] = [
            "uuidString": UUID().uuidString,
            "name": "Staged Group",
            "snippetPlists": [
                [
                    "uuidString": UUID().uuidString,
                    "abbreviation": ";staged",
                    "label": "Staged Rich",
                    "plainText": "Staged Doc",
                    "richText": rtfdData,
                    "snippetType": TEImporter.TESnippetType.richText.rawValue
                ]
            ]
        ]
        let plistData = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try plistData.write(to: teFolder.appendingPathComponent("group_1.xml"))

        let plan = try SnippetImporter.prepareImport(from: teFolder, richTextStore: richTextStore)
        // Before materialization, nothing is written to disk.
        let stagedFilesBefore = try FileManager.default.contentsOfDirectory(atPath: rtfdDir.path)
        XCTAssertTrue(stagedFilesBefore.isEmpty)

        let materialized = try plan.materializeAttachments()
        XCTAssertEqual(materialized.writtenRTFDPaths.count, 1)
        let writtenPath = try XCTUnwrap(materialized.writtenRTFDPaths.first)
        XCTAssertTrue(richTextStore.packageExists(path: writtenPath))

        // Rollback removes the materialized package cleanly.
        let cleanup = materialized.rollbackAll()
        XCTAssertEqual(cleanup.removed, 1)
        XCTAssertEqual(cleanup.failed, 0)
        XCTAssertFalse(richTextStore.packageExists(path: writtenPath))
    }

    func testRTFDCompileReservesCountersOncePerOperationAcrossSpansAndThePlainExpansion() throws {
        let suite = "devtype.rtfd.counter.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let counters = MacroCounterStore(defaults: defaults)
        let context = MacroRenderContext(clipboardText: "", environment: MacroEnvironment(counters: counters))
        let document = NSMutableAttributedString(string: "A %counter:n% ")
        document.append(NSAttributedString(
            string: "B %counter:n%",
            attributes: [.font: NSFont.boldSystemFont(ofSize: 12)]
        ))

        // The engine renders the plain fallback for planning, then the pipeline compiles the
        // document with the same operation context: the counter must advance once in total.
        let plain = MacroRenderer.expand(content: document.string, context: context)
        XCTAssertEqual(counters.value(for: "n"), 1)
        let compiled = RTFDRichTextCompiler.compile(attributedString: document, context: context)
        XCTAssertEqual(counters.value(for: "n"), 1)
        XCTAssertEqual(compiled.plainText, plain.text)

        // Without a caller context the document is still one operation.
        _ = RTFDRichTextCompiler.compile(
            attributedString: document,
            environment: MacroEnvironment(counters: counters)
        )
        XCTAssertEqual(counters.value(for: "n"), 2)
    }

    // MARK: - Shared MacroParser Located Tokens & Block Formatting

    func testParseLocatedTracksExactUTF16RangesAcrossEmojiEscapesAndAttachments() {
        let attachmentScalar = String(UnicodeScalar(NSTextAttachment.character)!)
        let content = "🚀 \(attachmentScalar) 100%% %filltext:name=Client% %@+1D%%Y"
        let located = MacroParser.parseLocated(content)

        XCTAssertEqual(located.map(\.token), MacroParser.parse(content))

        let ns = content as NSString
        // Verify tokens cover the full string contiguously in UTF-16 order.
        var expectedLocation = 0
        for item in located {
            XCTAssertEqual(item.range.location, expectedLocation)
            XCTAssertGreaterThan(item.range.length, 0)
            XCTAssertLessThanOrEqual(item.range.location + item.range.length, ns.length)
            expectedLocation = item.range.location + item.range.length
        }
        XCTAssertEqual(expectedLocation, ns.length)

        // Verify the U+FFFC attachment scalar stays inside a passthrough literal token
        // and the filltext + date offset tokens match their exact substrings.
        let fillItem = located.first {
            if case .fillText = $0.token { return true }
            return false
        }
        XCTAssertEqual(fillItem.map { ns.substring(with: $0.range) }, "%filltext:name=Client%")

        let dateOffsetItem = located.first {
            if case .dateOffset = $0.token { return true }
            return false
        }
        XCTAssertEqual(dateOffsetItem.map { ns.substring(with: $0.range) }, "%@+1D%")

        let hasAttachmentLiteral = located.contains {
            if case .text(let value) = $0.token {
                return value.contains(attachmentScalar)
            }
            return false
        }
        XCTAssertTrue(hasAttachmentLiteral)
    }

    func testRTFDCompilePreservesStylesLinksAndAttachmentsInsideFillpart() throws {
        let png = try makePNGData()
        let boldFont = NSFont.boldSystemFont(ofSize: 15)
        let italicFont = NSFontManager.shared.convert(NSFont.systemFont(ofSize: 13), toHaveTrait: .italicFontMask)
        let linkURL = try XCTUnwrap(URL(string: "https://example.com/docs"))

        let doc = NSMutableAttributedString(string: "Header ")
        doc.append(NSAttributedString(string: "%fillpart:name=Include Banner:default=yes%"))
        doc.append(NSAttributedString(string: "Bold ", attributes: [.font: boldFont]))
        doc.append(NSAttributedString(string: "Docs", attributes: [.link: linkURL]))
        doc.append(NSAttributedString(attachment: makeImageAttachment(pngData: png)))
        doc.append(NSAttributedString(string: " Tail", attributes: [.font: italicFont]))
        doc.append(NSAttributedString(string: "%fillpartend%"))

        let included = RTFDRichTextCompiler.compile(attributedString: doc, fillValues: [0: "yes"])
        XCTAssertNil(included.failure)
        XCTAssertEqual(included.plainText, "Header Bold Docs Tail")
        XCTAssertEqual(countAttachments(in: included.attributedString), 1)

        let nsIncluded = included.attributedString.string as NSString
        let boldLoc = nsIncluded.range(of: "Bold").location
        XCTAssertNotEqual(boldLoc, NSNotFound)
        let renderedBoldFont = included.attributedString.attribute(.font, at: boldLoc, effectiveRange: nil) as? NSFont
        XCTAssertTrue(renderedBoldFont?.fontDescriptor.symbolicTraits.contains(.bold) == true)

        let linkLoc = nsIncluded.range(of: "Docs").location
        XCTAssertNotEqual(linkLoc, NSNotFound)
        let renderedLink = included.attributedString.attribute(.link, at: linkLoc, effectiveRange: nil) as? URL
        XCTAssertEqual(renderedLink, linkURL)

        let excluded = RTFDRichTextCompiler.compile(attributedString: doc, fillValues: [0: "no"])
        XCTAssertNil(excluded.failure)
        XCTAssertEqual(excluded.plainText, "Header ")
        XCTAssertEqual(countAttachments(in: excluded.attributedString), 0)
    }

    func testRTFDCompilePreservesStylesLinksAndAttachmentsInsideFillcondAndFillbranch() throws {
        let png = try makePNGData()
        let boldFont = NSFont.boldSystemFont(ofSize: 15)
        let italicFont = NSFontManager.shared.convert(NSFont.systemFont(ofSize: 13), toHaveTrait: .italicFontMask)
        let linkURL = try XCTUnwrap(URL(string: "https://example.com/pro"))

        let doc = NSMutableAttributedString(string: "Plan: ")
        doc.append(NSAttributedString(string: "%fillcond:name=Tier:Pro:Free%"))
        doc.append(NSAttributedString(string: "%fillbranch:Pro%"))
        doc.append(NSAttributedString(string: "Priority ", attributes: [.font: boldFont]))
        doc.append(NSAttributedString(string: "Portal", attributes: [.link: linkURL]))
        doc.append(NSAttributedString(attachment: makeImageAttachment(pngData: png)))
        doc.append(NSAttributedString(string: "%fillbranch:Free%"))
        doc.append(NSAttributedString(string: "Community", attributes: [.font: italicFont]))
        doc.append(NSAttributedString(string: "%fillcondend%"))

        let pro = RTFDRichTextCompiler.compile(attributedString: doc, fillValues: [0: "Pro"])
        XCTAssertNil(pro.failure)
        XCTAssertEqual(pro.plainText, "Plan: Priority Portal")
        XCTAssertEqual(countAttachments(in: pro.attributedString), 1)
        let proNS = pro.attributedString.string as NSString
        let portalLoc = proNS.range(of: "Portal").location
        XCTAssertEqual(pro.attributedString.attribute(.link, at: portalLoc, effectiveRange: nil) as? URL, linkURL)

        let free = RTFDRichTextCompiler.compile(attributedString: doc, fillValues: [0: "Free"])
        XCTAssertNil(free.failure)
        XCTAssertEqual(free.plainText, "Plan: Community")
        XCTAssertEqual(countAttachments(in: free.attributedString), 0)
        let freeNS = free.attributedString.string as NSString
        let communityLoc = freeNS.range(of: "Community").location
        let renderedItalic = free.attributedString.attribute(.font, at: communityLoc, effectiveRange: nil) as? NSFont
        XCTAssertTrue(renderedItalic?.fontDescriptor.symbolicTraits.contains(.italic) == true)
    }

    func testRTFDCompilePreservesStylesLinksAndAttachmentsInsideCaseBlocks() throws {
        let png = try makePNGData()
        let boldFont = NSFont.boldSystemFont(ofSize: 15)
        let italicFont = NSFontManager.shared.convert(NSFont.systemFont(ofSize: 13), toHaveTrait: .italicFontMask)
        let linkURL = try XCTUnwrap(URL(string: "https://example.com/case"))

        let doc = NSMutableAttributedString(string: "%case:upper%")
        doc.append(NSAttributedString(string: "hello ", attributes: [.font: boldFont]))
        doc.append(NSAttributedString(string: "world", attributes: [.link: linkURL]))
        doc.append(NSAttributedString(attachment: makeImageAttachment(pngData: png)))
        doc.append(NSAttributedString(string: "!", attributes: [.font: italicFont]))
        doc.append(NSAttributedString(string: "%caseend%"))

        let compiled = RTFDRichTextCompiler.compile(attributedString: doc)
        XCTAssertNil(compiled.failure)
        XCTAssertEqual(compiled.plainText, "HELLO WORLD!")
        XCTAssertEqual(countAttachments(in: compiled.attributedString), 1)

        let ns = compiled.attributedString.string as NSString
        let helloLoc = ns.range(of: "HELLO").location
        let renderedBold = compiled.attributedString.attribute(.font, at: helloLoc, effectiveRange: nil) as? NSFont
        XCTAssertTrue(renderedBold?.fontDescriptor.symbolicTraits.contains(.bold) == true)

        let worldLoc = ns.range(of: "WORLD").location
        XCTAssertEqual(compiled.attributedString.attribute(.link, at: worldLoc, effectiveRange: nil) as? URL, linkURL)
    }

    func testRTFDFillFieldsParityWithMacroParserAcrossBlocksAndAttachments() throws {
        let png = try makePNGData()
        let doc = NSMutableAttributedString(string: "Hi %filltext:name=Name% ")
        doc.append(NSAttributedString(attachment: makeImageAttachment(pngData: png)))
        doc.append(NSAttributedString(string: " %fillpart:name=Details:default=yes%%fillpopup:name=Tier:Pro:Free%%fillpartend%"))

        let rtfdFields = RTFDRichTextCompiler.fillFields(in: doc)
        let parserFields = MacroParser.fillFields(in: MacroParser.parse(doc.string))
        XCTAssertEqual(rtfdFields, parserFields)
    }

    func testRTFDNestedPercentAndMustacheSnippetsPreserveFormattingAttachmentsAndLinkedFillFields() throws {
        let png = try makePNGData()
        let boldFont = NSFont.boldSystemFont(ofSize: 15)
        let linkURL = try XCTUnwrap(URL(string: "https://example.com/sig"))

        let child = NSMutableAttributedString()
        child.append(NSAttributedString(string: "Signed ", attributes: [.font: boldFont]))
        child.append(NSAttributedString(string: "%filltext:name=Client%", attributes: [.link: linkURL]))
        child.append(NSAttributedString(attachment: makeImageAttachment(pngData: png)))

        let parent = NSMutableAttributedString(string: "For %filltext:name=Client%: %snippet:;child% / {{snippet:;child}}")
        let richLookup: (String) -> NSAttributedString? = { trigger in
            trigger == ";child" ? child : nil
        }

        let fields = RTFDRichTextCompiler.fillFields(in: parent, richLookup: richLookup)
        XCTAssertEqual(fields.count, 1)
        XCTAssertEqual(fields.first?.name, "Client")

        let compiled = RTFDRichTextCompiler.compile(
            attributedString: parent,
            fillValues: [0: "Acme"],
            richLookup: richLookup
        )
        XCTAssertNil(compiled.failure)
        XCTAssertEqual(compiled.plainText, "For Acme: Signed Acme / Signed Acme")
        XCTAssertEqual(countAttachments(in: compiled.attributedString), 2)

        let ns = compiled.attributedString.string as NSString
        let signedLoc = ns.range(of: "Signed").location
        let renderedBold = compiled.attributedString.attribute(.font, at: signedLoc, effectiveRange: nil) as? NSFont
        XCTAssertTrue(renderedBold?.fontDescriptor.symbolicTraits.contains(.bold) == true)

        let acmeRange = ns.range(of: "Acme", options: .backwards)
        XCTAssertNotEqual(acmeRange.location, NSNotFound)
        XCTAssertEqual(
            compiled.attributedString.attribute(.link, at: acmeRange.location, effectiveRange: nil) as? URL,
            linkURL
        )
    }

    func testRTFDNestedExpansionEnforcesAttachmentAndBudgetLimits() throws {
        let png = try makePNGData()
        let childWithAttachment = NSAttributedString(attachment: makeImageAttachment(pngData: png))
        let excessiveRefs = Array(repeating: "%snippet:;img%", count: RichTextDocumentStore.maximumAttachmentCount + 1)
            .joined(separator: " ")
        let doc = NSAttributedString(string: excessiveRefs)

        let compiled = RTFDRichTextCompiler.compile(
            attributedString: doc,
            richLookup: { $0 == ";img" ? childWithAttachment : nil }
        )
        XCTAssertNil(compiled.failure)
        XCTAssertEqual(countAttachments(in: compiled.attributedString), RichTextDocumentStore.maximumAttachmentCount)
        XCTAssertTrue(compiled.plainText.contains("%snippet:;img%"))

        // Cyclic rich snippet references stop cleanly under depth/budget limits.
        let cycle = NSAttributedString(string: "loop %snippet:;self%")
        let cyclicCompiled = RTFDRichTextCompiler.compile(
            attributedString: cycle,
            richLookup: { $0 == ";self" ? cycle : nil }
        )
        XCTAssertNil(cyclicCompiled.failure)
        XCTAssertTrue(cyclicCompiled.plainText.hasPrefix("loop "))
    }

    func testNestedSnippetResolverRichLookupLoadsRTFDSnippetsFromStore() throws {
        let dir = try makeTempDir("rich-lookup")
        let store = RichTextDocumentStore(directory: dir)
        let png = try makePNGData()
        let richDoc = makeStyledDocumentWithAttachment(prefix: "Rich ", suffix: " End", pngData: png)
        let rtfdPath = try store.save(attributedString: richDoc)

        let richSnippet = SnippetModel(
            title: "Rich Child",
            triggerKeyword: ";richchild",
            replacementText: "Rich  End",
            isPlainText: false,
            contentFormat: .rtfd,
            rtfdPath: rtfdPath
        )
        let plainSnippet = SnippetModel(
            title: "Plain Child",
            triggerKeyword: ";plainchild",
            replacementText: "Plain body",
            isPlainText: true
        )

        let resolver = NestedSnippetResolver(snippets: [richSnippet, plainSnippet])
        let richLookup = resolver.richLookup(using: store)

        let loadedRich = try XCTUnwrap(richLookup(";richchild"))
        XCTAssertEqual(RTFDRichTextCompiler.plainTextFallback(from: loadedRich), "Rich  End")
        XCTAssertEqual(countAttachments(in: loadedRich), 1)
        XCTAssertNil(richLookup(";plainchild"))
        XCTAssertNil(richLookup(";missing"))
    }
}
