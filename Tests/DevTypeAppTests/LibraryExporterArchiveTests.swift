import AppKit
import ExpanderEngine
import UniformTypeIdentifiers
import XCTest
@testable import DevTypeAppCore

final class LibraryExporterArchiveTests: XCTestCase {

    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-lib-exporter-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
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
            throw NSError(domain: "LibraryExporterArchiveTests", code: 1)
        }
        let byteCount = rep.bytesPerRow * rep.pixelsHigh
        for index in 0..<byteCount {
            pixels[index] = seed
        }
        guard let png = rep.representation(using: .png, properties: [:]) else {
            throw NSError(domain: "LibraryExporterArchiveTests", code: 2)
        }
        return png
    }

    func testWriteDevTypeArchiveRoundTripsAndRefusesActiveLibraryOverwrite() throws {
        let imageStore = ImageAttachmentStore(directory: root.appendingPathComponent("Images", isDirectory: true))
        let png = try makePNGData(seed: 11)
        let storedName = try imageStore.save(data: png, preferredExtension: "png")

        let group = SnippetGroup(
            name: "Portable",
            expansionPolicy: ExpansionPolicy(delimiterMode: .keepDelimiter, delimiterSet: .whitespaceOnly),
            snippets: [
                SnippetModel(title: "Logo", triggerKeyword: ";logo", replacementText: "", imagePath: storedName)
            ]
        )

        let liveLibrary = root.appendingPathComponent("snippets.json")
        try Data("live".utf8).write(to: liveLibrary)

        XCTAssertThrowsError(
            try LibraryExporter.write(
                choice: .devTypeArchive,
                groups: [group],
                to: liveLibrary,
                protecting: liveLibrary,
                options: SnippetExporter.Options(imageStore: imageStore)
            )
        ) { error in
            XCTAssertEqual(error as? LibraryExporter.ExportError, .destinationIsActiveLibrary)
        }

        let archiveURL = root.appendingPathComponent("backup.devtypelib")
        let count = try LibraryExporter.write(
            choice: .devTypeArchive,
            groups: [group],
            to: archiveURL,
            protecting: liveLibrary,
            options: SnippetExporter.Options(imageStore: imageStore)
        )
        XCTAssertEqual(count, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: archiveURL.path))

        let importImageStore = ImageAttachmentStore(
            directory: root.appendingPathComponent("ImportedImages", isDirectory: true)
        )
        let plan = try SnippetImporter.prepareImport(from: archiveURL, imageStore: importImageStore)
        XCTAssertEqual(plan.kind, .devTypeArchive)
        XCTAssertEqual(plan.snippetCount, 1)
        XCTAssertEqual(plan.imageCount, 1)
    }

    func testWriteDevTypeArchiveWithMissingImageFailsCleanlyWithoutPartialFile() throws {
        let imageStore = ImageAttachmentStore(directory: root.appendingPathComponent("Images", isDirectory: true))
        let group = SnippetGroup(name: "Broken", snippets: [
            SnippetModel(title: "Gone", triggerKeyword: ";gone", replacementText: "", imagePath: "missing.png")
        ])

        let target = root.appendingPathComponent("broken.devtypelib")
        var caughtError: Error?
        XCTAssertThrowsError(
            try LibraryExporter.write(
                choice: .devTypeArchive,
                groups: [group],
                to: target,
                options: SnippetExporter.Options(imageStore: imageStore)
            )
        ) { error in
            caughtError = error
        }

        XCTAssertFalse(
            FileManager.default.fileExists(atPath: target.path),
            "Failed archive export must leave no partial file on disk."
        )

        let error = try XCTUnwrap(caughtError)
        let loc = LocalizationManager()
        let message = LibraryExporter.failureMessage(for: error, choice: .devTypeArchive, loc: loc)
        XCTAssertFalse(message.isEmpty)
        XCTAssertFalse(message.contains("missing.png"))
        XCTAssertFalse(message.contains(root.path))
    }

    func testLossyFormatNoticeIdentifiesOmittedFieldsAndImagesAcrossFormats() {
        let loc = LocalizationManager()

        let plainGroups = [
            SnippetGroup(name: "Plain", snippets: [
                SnippetModel(title: "Hi", triggerKeyword: ";hi", replacementText: "Hello")
            ])
        ]
        for choice in LibraryExporter.Choice.allCases {
            XCTAssertNil(
                LibraryExporter.lossyFormatNotice(for: choice, groups: plainGroups, loc: loc),
                "Expected no lossy notice for plain text library in \(choice)"
            )
        }

        let imageGroups = [
            SnippetGroup(name: "Images", snippets: [
                SnippetModel(title: "Pic", triggerKeyword: ";pic", replacementText: "", imagePath: "pic.png")
            ])
        ]
        XCTAssertNil(LibraryExporter.lossyFormatNotice(for: .devTypeArchive, groups: imageGroups, loc: loc))
        XCTAssertNotNil(LibraryExporter.lossyFormatNotice(for: .json, groups: imageGroups, loc: loc))
        XCTAssertNotNil(LibraryExporter.lossyFormatNotice(for: .espansoYAML, groups: imageGroups, loc: loc))
        XCTAssertNil(LibraryExporter.lossyFormatNotice(for: .espansoDirectory, groups: imageGroups, loc: loc))
        XCTAssertNotNil(LibraryExporter.lossyFormatNotice(for: .csv, groups: imageGroups, loc: loc))
        XCTAssertNotNil(LibraryExporter.lossyFormatNotice(for: .macOSTextReplacement, groups: imageGroups, loc: loc))

        let richGroups = [
            SnippetGroup(
                name: "Rich",
                expansionPolicy: ExpansionPolicy(delimiterMode: .keepDelimiter, delimiterSet: .whitespaceOnly),
                snippets: [
                    SnippetModel(
                        title: "AI",
                        triggerKeyword: ";ai",
                        replacementText: "**body**",
                        propagateCase: true,
                        isPlainText: false,
                        contentFormat: .markdown,
                        aiTransform: "rewrite.concise"
                    )
                ]
            )
        ]
        XCTAssertNil(LibraryExporter.lossyFormatNotice(for: .devTypeArchive, groups: richGroups, loc: loc))
        XCTAssertNil(LibraryExporter.lossyFormatNotice(for: .json, groups: richGroups, loc: loc))
        XCTAssertNotNil(LibraryExporter.lossyFormatNotice(for: .espansoYAML, groups: richGroups, loc: loc))
        XCTAssertNotNil(LibraryExporter.lossyFormatNotice(for: .espansoDirectory, groups: richGroups, loc: loc))
        XCTAssertNotNil(LibraryExporter.lossyFormatNotice(for: .csv, groups: richGroups, loc: loc))
        XCTAssertNotNil(LibraryExporter.lossyFormatNotice(for: .macOSTextReplacement, groups: richGroups, loc: loc))

        let rtfdGroups = [
            SnippetGroup(name: "RTFD", snippets: [
                SnippetModel(
                    title: "Formatted",
                    triggerKeyword: ";fmt",
                    replacementText: "Formatted",
                    isPlainText: false,
                    contentFormat: .rtfd,
                    rtfdPath: "doc.rtfd"
                )
            ])
        ]
        XCTAssertNotNil(LibraryExporter.lossyFormatNotice(for: .macOSTextReplacement, groups: rtfdGroups, loc: loc))
    }

    func testFullPackageAndZipExportIncludesEncryptedSyncVaultWhilePartialExportOmitsIt() throws {
        defer { SecretSyncVault.lock() }

        let pkg = LibraryPackage.packageURL(in: root.appendingPathComponent("Active", isDirectory: true))
        try LibraryPackage.ensurePackageStructure(at: pkg)
        let supportDir = root.appendingPathComponent("Support", isDirectory: true)
        try FileManager.default.createDirectory(at: supportDir, withIntermediateDirectories: true)
        let suiteName = "com.devtype.tests.libexporter.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let snippetA = SnippetModel(title: "Alpha", triggerKeyword: ";alpha", replacementText: "A")
        let snippetB = SnippetModel(title: "Beta", triggerKeyword: ";beta", replacementText: "B")
        let groups = [SnippetGroup(name: "General", snippets: [snippetA, snippetB])]

        let store = SnippetStore(
            location: .init(fileURL: LibraryPackage.snippetsFileURL(in: pkg), expectsExistingLibrary: false),
            deviceDefaults: defaults,
            localSupportDirectory: supportDir,
            watcherFactory: { _ in nil },
            secretStore: SecretStore(backing: InMemorySecretBackingStore())
        )
        XCTAssertEqual(store.saveGroups(groups), .saved)

        let secret = SecretModel(title: "Token", label: "prod")
        let vaultBytes = try SecretSyncVault.encrypt(
            records: [.live(secret: secret, value: "s3cr3t-value")],
            passphrase: "export-test-passphrase",
            iterations: SecretSyncVault.minimumIterations
        )
        try SecretSyncVault.writeEncryptedVault(vaultBytes, in: pkg)

        // Full-library package exports include secrets.syncvault by default (the standing
        // contract the export summary reports); unticking the save-panel checkbox omits it.
        XCTAssertEqual(try LibraryExporter.encryptedSyncVaultForExport(
            choice: .devTypePackage,
            store: store,
            restrictedTo: nil
        ), vaultBytes)
        XCTAssertEqual(try LibraryExporter.encryptedSyncVaultForExport(
            choice: .devTypePackageZip,
            store: store,
            restrictedTo: nil
        ), vaultBytes)
        XCTAssertNil(try LibraryExporter.encryptedSyncVaultForExport(
            choice: .devTypePackage,
            store: store,
            restrictedTo: nil,
            includeEncryptedSyncVault: false
        ))
        XCTAssertNil(try LibraryExporter.encryptedSyncVaultForExport(
            choice: .devTypePackageZip,
            store: store,
            restrictedTo: nil,
            includeEncryptedSyncVault: false
        ))

        // An explicit true (the checkbox left ticked) carries the vault too.
        let fullPackageVault = try LibraryExporter.encryptedSyncVaultForExport(
            choice: .devTypePackage,
            store: store,
            restrictedTo: nil,
            includeEncryptedSyncVault: true
        )
        XCTAssertEqual(fullPackageVault, vaultBytes)

        let fullZipVault = try LibraryExporter.encryptedSyncVaultForExport(
            choice: .devTypePackageZip,
            store: store,
            restrictedTo: nil,
            includeEncryptedSyncVault: true
        )
        XCTAssertEqual(fullZipVault, vaultBytes)

        // Partial and non-package exports must never carry the encrypted secret vault, even when ticked.
        let partialIDs: Set<UUID> = [snippetA.id]
        XCTAssertNil(try LibraryExporter.encryptedSyncVaultForExport(
            choice: .devTypePackage,
            store: store,
            restrictedTo: partialIDs,
            includeEncryptedSyncVault: true
        ))
        XCTAssertNil(try LibraryExporter.encryptedSyncVaultForExport(
            choice: .devTypePackageZip,
            store: store,
            restrictedTo: partialIDs,
            includeEncryptedSyncVault: true
        ))
        for nonPackageChoice in [
            LibraryExporter.Choice.devTypeArchive,
            .json,
            .espansoYAML,
            .espansoDirectory,
            .csv,
            .macOSTextReplacement
        ] {
            XCTAssertNil(try LibraryExporter.encryptedSyncVaultForExport(
                choice: nonPackageChoice,
                store: store,
                restrictedTo: nil,
                includeEncryptedSyncVault: true
            ))
            XCTAssertFalse(LibraryExporter.canOfferEncryptedSyncVault(
                choice: nonPackageChoice,
                restrictedTo: nil,
                hasActiveSyncVault: true
            ))
        }

        // Verify checkbox visibility predicate for full vs partial exports and active vault presence.
        XCTAssertTrue(LibraryExporter.canOfferEncryptedSyncVault(
            choice: .devTypePackage,
            restrictedTo: nil,
            hasActiveSyncVault: true
        ))
        XCTAssertTrue(LibraryExporter.canOfferEncryptedSyncVault(
            choice: .devTypePackageZip,
            restrictedTo: nil,
            hasActiveSyncVault: true
        ))
        XCTAssertFalse(LibraryExporter.canOfferEncryptedSyncVault(
            choice: .devTypePackage,
            restrictedTo: nil,
            hasActiveSyncVault: false
        ))
        XCTAssertFalse(LibraryExporter.canOfferEncryptedSyncVault(
            choice: .devTypePackage,
            restrictedTo: partialIDs,
            hasActiveSyncVault: true
        ))
        XCTAssertFalse(LibraryExporter.canOfferEncryptedSyncVault(
            choice: .devTypePackageZip,
            restrictedTo: partialIDs,
            hasActiveSyncVault: true
        ))

        let exportImageStore = ImageAttachmentStore(
            directory: root.appendingPathComponent("ExportImages", isDirectory: true)
        )
        let importImageStore = ImageAttachmentStore(
            directory: root.appendingPathComponent("ImportImages", isDirectory: true)
        )

        // Verify .devtype package export includes vault when provided and omits it when nil.
        let fullPkgURL = root.appendingPathComponent("Full.devtype", isDirectory: true)
        try LibraryExporter.write(
            choice: .devTypePackage,
            groups: groups,
            to: fullPkgURL,
            protecting: store.activeLocationURL,
            encryptedSyncVault: fullPackageVault,
            options: SnippetExporter.Options(imageStore: exportImageStore)
        )
        let importedFullPkg = try DevTypeJSONImporter.importPackage(fullPkgURL, imageStore: importImageStore)
        XCTAssertEqual(importedFullPkg.encryptedSyncVault, vaultBytes)

        let partialPkgURL = root.appendingPathComponent("Partial.devtype", isDirectory: true)
        try LibraryExporter.write(
            choice: .devTypePackage,
            groups: [SnippetGroup(name: "General", snippets: [snippetA])],
            to: partialPkgURL,
            protecting: store.activeLocationURL,
            encryptedSyncVault: nil,
            options: SnippetExporter.Options(imageStore: exportImageStore)
        )
        let importedPartialPkg = try DevTypeJSONImporter.importPackage(partialPkgURL, imageStore: importImageStore)
        XCTAssertNil(importedPartialPkg.encryptedSyncVault)

        // Verify .devtype.zip export includes vault when provided and omits it when nil.
        let fullZipURL = root.appendingPathComponent("Full.devtype.zip")
        try LibraryExporter.write(
            choice: .devTypePackageZip,
            groups: groups,
            to: fullZipURL,
            protecting: store.activeLocationURL,
            encryptedSyncVault: fullZipVault,
            options: SnippetExporter.Options(imageStore: exportImageStore)
        )
        let importedFullZip = try DevTypeJSONImporter.importPackageZip(fullZipURL, imageStore: importImageStore)
        XCTAssertEqual(importedFullZip.encryptedSyncVault, vaultBytes)

        let partialZipURL = root.appendingPathComponent("Partial.devtype.zip")
        try LibraryExporter.write(
            choice: .devTypePackageZip,
            groups: [SnippetGroup(name: "General", snippets: [snippetA])],
            to: partialZipURL,
            protecting: store.activeLocationURL,
            encryptedSyncVault: nil,
            options: SnippetExporter.Options(imageStore: exportImageStore)
        )
        let importedPartialZip = try DevTypeJSONImporter.importPackageZip(partialZipURL, imageStore: importImageStore)
        XCTAssertNil(importedPartialZip.encryptedSyncVault)
    }

    /// #314 embeds the encrypted `secrets.syncvault` in a full-library package export. The
    /// completion notice must say so, because a user sharing the export would not expect it.
    func testExportNoticeMentionsTheEmbeddedEncryptedSyncVault() {
        let loc = LocalizationManager()
        loc.language = .en
        let groups = [SnippetGroup(name: "G", snippets: [
            SnippetModel(title: "A", triggerKeyword: ":a", replacementText: "a")
        ])]

        let withVault = LibraryExporter.exportNotice(
            for: .devTypePackage,
            groups: groups,
            includesEncryptedSyncVault: true,
            loc: loc
        )
        XCTAssertTrue(withVault?.contains("secrets.syncvault") == true, withVault ?? "nil")
        XCTAssertNil(LibraryExporter.exportNotice(
            for: .devTypePackageZip,
            groups: groups,
            includesEncryptedSyncVault: false,
            loc: loc
        ))

        // Lossy-format notices are kept, and joined with the vault notice when both apply.
        let imageGroups = [SnippetGroup(name: "G", snippets: [
            SnippetModel(title: "Img", triggerKeyword: ":img", replacementText: "", imagePath: "a.png")
        ])]
        let csv = LibraryExporter.exportNotice(for: .csv, groups: imageGroups, includesEncryptedSyncVault: false, loc: loc)
        XCTAssertEqual(csv, LibraryExporter.lossyFormatNotice(for: .csv, groups: imageGroups, loc: loc))
        let both = LibraryExporter.exportNotice(for: .csv, groups: imageGroups, includesEncryptedSyncVault: true, loc: loc)
        XCTAssertTrue(both?.hasPrefix(csv ?? "<none>") == true)
        XCTAssertTrue(both?.contains("secrets.syncvault") == true)
    }

    func testFullPackageExportFromAPerGroupLibraryIsWrittenSingleFile() {
        let pkg = URL(fileURLWithPath: "/tmp/Library.devtype", isDirectory: true)
        XCTAssertEqual(
            LibraryExporter.exportPackageLayout(for: .package(packageURL: pkg, layout: .perGroup)),
            .monolithicFile
        )
        XCTAssertEqual(
            LibraryExporter.exportPackageLayout(for: .package(packageURL: pkg, layout: .monolithicFile)),
            .monolithicFile
        )
    }

    func testCSVExportWarnsThatTriggerAliasesAreNotCarried() {
        let groups = [SnippetGroup(name: "G", snippets: [
            SnippetModel(title: "Sig", triggerKeyword: ":sig", triggerAliases: [":signature"], replacementText: "x")
        ])]
        XCTAssertNotNil(LibraryExporter.lossyFormatNotice(for: .csv, groups: groups))
    }

    func testLossyFormatNoticeWarnsForRTFDSnippetsInNonPackageFormatsAcrossLanguages() {
        let rtfdGroups = [SnippetGroup(name: "Rich", snippets: [
            SnippetModel(
                title: "Formatted",
                triggerKeyword: ";rich",
                replacementText: "Plain fallback",
                isPlainText: false,
                contentFormat: .rtfd,
                rtfdPath: "sample.rtfd"
            )
        ])]
        let mixedGroups = [SnippetGroup(name: "Mixed", snippets: [
            SnippetModel(
                title: "Formatted",
                triggerKeyword: ";rich",
                replacementText: "Plain fallback",
                isPlainText: false,
                contentFormat: .rtfd,
                rtfdPath: "sample.rtfd"
            ),
            SnippetModel(title: "Pic", triggerKeyword: ";pic", replacementText: "", imagePath: "pic.png")
        ])]

        let loc = LocalizationManager()
        let savedLanguage = loc.language
        defer { loc.language = savedLanguage }

        for language in AppLanguage.concreteCases {
            loc.language = language

            // Lossless DevType formats return nil even when RTFD snippets are present.
            XCTAssertNil(LibraryExporter.lossyFormatNotice(for: .devTypePackage, groups: rtfdGroups, loc: loc))
            XCTAssertNil(LibraryExporter.lossyFormatNotice(for: .devTypePackageZip, groups: rtfdGroups, loc: loc))
            XCTAssertNil(LibraryExporter.lossyFormatNotice(for: .devTypeArchive, groups: rtfdGroups, loc: loc))

            // Lossy formats return non-nil localized notices.
            for lossyChoice in [
                LibraryExporter.Choice.json,
                .espansoYAML,
                .espansoDirectory,
                .csv,
                .macOSTextReplacement
            ] {
                let notice = LibraryExporter.lossyFormatNotice(for: lossyChoice, groups: rtfdGroups, loc: loc)
                XCTAssertNotNil(notice, "Expected lossy notice for \(lossyChoice) in \(language.rawValue)")
                XCTAssertFalse(notice?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
            }

            let jsonMixed = LibraryExporter.lossyFormatNotice(for: .json, groups: mixedGroups, loc: loc)
            XCTAssertNotNil(jsonMixed, "Expected combined JSON notice in \(language.rawValue)")
        }
    }

    func testWriteDevTypeArchiveWithMissingRTFDFailsCleanlyWithoutPartialFile() throws {
        let richTextStore = RichTextDocumentStore(
            directory: root.appendingPathComponent("RichText", isDirectory: true)
        )
        let group = SnippetGroup(name: "Broken", snippets: [
            SnippetModel(
                title: "Missing Rich",
                triggerKeyword: ";missing",
                replacementText: "fallback",
                isPlainText: false,
                contentFormat: .rtfd,
                rtfdPath: "missing.rtfd"
            )
        ])

        let target = root.appendingPathComponent("broken-rtfd.devtypelib")
        var caughtError: Error?
        XCTAssertThrowsError(
            try LibraryExporter.write(
                choice: .devTypeArchive,
                groups: [group],
                to: target,
                options: SnippetExporter.Options(imageStore: nil, richTextStore: richTextStore)
            )
        ) { error in
            caughtError = error
        }

        XCTAssertFalse(
            FileManager.default.fileExists(atPath: target.path),
            "Failed archive export must leave no partial file on disk."
        )

        let error = try XCTUnwrap(caughtError)
        let loc = LocalizationManager()
        let message = LibraryExporter.failureMessage(for: error, choice: .devTypeArchive, loc: loc)
        XCTAssertFalse(message.isEmpty)
        XCTAssertFalse(message.contains("missing.rtfd"))
        XCTAssertFalse(message.contains(root.path))
    }

    func testWriteMacOSTextReplacementRoundTripsAndRefusesActiveLibraryOverwrite() throws {
        XCTAssertEqual(LibraryExporter.Choice.macOSTextReplacement.fileExtension, "plist")
        XCTAssertEqual(LibraryExporter.Choice.macOSTextReplacement.suggestedFileName, "Text Substitutions.plist")
        XCTAssertEqual(LibraryExporter.Choice.macOSTextReplacement.contentType, .propertyList)

        let group = SnippetGroup(
            name: "General",
            snippets: [
                SnippetModel(
                    title: "On my way",
                    triggerKeyword: "omw",
                    triggerAliases: ["omw!"],
                    replacementText: "On my way!"
                )
            ]
        )

        let liveLibrary = root.appendingPathComponent("snippets.json")
        try Data("live".utf8).write(to: liveLibrary)

        XCTAssertThrowsError(
            try LibraryExporter.write(
                choice: .macOSTextReplacement,
                groups: [group],
                to: liveLibrary,
                protecting: liveLibrary
            )
        ) { error in
            XCTAssertEqual(error as? LibraryExporter.ExportError, .destinationIsActiveLibrary)
        }
        XCTAssertEqual(try Data(contentsOf: liveLibrary), Data("live".utf8))

        let plistURL = root.appendingPathComponent("Text Substitutions.plist")
        let count = try LibraryExporter.write(
            choice: .macOSTextReplacement,
            groups: [group],
            to: plistURL,
            protecting: liveLibrary
        )
        XCTAssertEqual(count, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: plistURL.path))

        let imported = try MacOSTextReplacementImporter.importFile(plistURL)
        XCTAssertEqual(imported.snippetCount, 2)
        let importedSnippets = imported.groups.flatMap(\.snippets)
        XCTAssertEqual(importedSnippets.map(\.triggerKeyword), ["omw", "omw!"])
        XCTAssertEqual(importedSnippets.map(\.replacementText), ["On my way!", "On my way!"])
    }

    func testCompetitorAndTSVChoicesWriteAndRoundTrip() throws {
        XCTAssertEqual(LibraryExporter.Choice.textExpander.fileExtension, "textexpander")
        XCTAssertEqual(LibraryExporter.Choice.raycastJSON.fileExtension, "json")
        XCTAssertEqual(LibraryExporter.Choice.raycastJSON.contentType, .json)
        XCTAssertEqual(LibraryExporter.Choice.alfred.fileExtension, "alfredsnippets")
        XCTAssertEqual(LibraryExporter.Choice.tsv.fileExtension, "tsv")
        XCTAssertEqual(LibraryExporter.Choice.tsv.contentType, .tabSeparatedText)

        let group = SnippetGroup(
            name: "Portable",
            snippets: [
                SnippetModel(
                    title: "Greeting",
                    triggerKeyword: ";hi",
                    replacementText: "Hello {{clipboard}} {{cursor}}"
                )
            ]
        )

        let teURL = root.appendingPathComponent("export.textexpander")
        try LibraryExporter.write(choice: .textExpander, groups: [group], to: teURL)
        XCTAssertEqual(try TEImporter.importFrom(teURL).snippetCount, 1)

        let rcURL = root.appendingPathComponent("export-raycast.json")
        try LibraryExporter.write(choice: .raycastJSON, groups: [group], to: rcURL)
        XCTAssertEqual(try RaycastJSONImporter.importFile(rcURL).snippetCount, 1)

        let alfredURL = root.appendingPathComponent("export.alfredsnippets")
        try LibraryExporter.write(choice: .alfred, groups: [group], to: alfredURL)
        XCTAssertEqual(try AlfredImporter.importArchive(alfredURL).snippetCount, 1)

        let tsvURL = root.appendingPathComponent("export.tsv")
        try LibraryExporter.write(choice: .tsv, groups: [group], to: tsvURL)
        XCTAssertEqual(try CSVImporter.importFile(tsvURL).snippetCount, 1)
    }

    func testLossyFormatNoticeDistinguishesTranslatableAndUntranslatableMacros() {
        let loc = LocalizationManager()

        let translatableGroups = [
            SnippetGroup(name: "Translatable", snippets: [
                SnippetModel(
                    title: "Today",
                    triggerKeyword: ";today",
                    replacementText: "Date: {{date:yyyy-MM-dd}} {{clipboard}} {{cursor}}"
                )
            ])
        ]
        for choice in [
            LibraryExporter.Choice.espansoYAML,
            .espansoDirectory,
            .textExpander,
            .raycastJSON,
            .alfred
        ] {
            XCTAssertNil(
                LibraryExporter.lossyFormatNotice(for: choice, groups: translatableGroups, loc: loc),
                "Expected no false-positive macro loss notice for fully translatable macros in \(choice)"
            )
        }

        let untranslatableGroups = [
            SnippetGroup(name: "Advanced", snippets: [
                SnippetModel(
                    title: "Calc",
                    triggerKeyword: ";calc",
                    replacementText: "Total: {{calc:2+2}} %counter:id=num%"
                )
            ])
        ]
        for choice in [
            LibraryExporter.Choice.espansoYAML,
            .textExpander,
            .raycastJSON,
            .alfred,
            .tsv
        ] {
            let notice = LibraryExporter.lossyFormatNotice(for: choice, groups: untranslatableGroups, loc: loc)
            XCTAssertNotNil(notice, "Expected macro loss notice for \(choice)")
            XCTAssertTrue(notice?.contains("{{calc}}") == true)
            XCTAssertTrue(notice?.contains("%counter") == true)
        }

        // No target gets a runnable script, so the notice has to name it.
        let scriptGroups = [
            SnippetGroup(name: "Scripts", snippets: [
                SnippetModel(title: "Host", triggerKeyword: ";host", replacementText: "{{shell:hostname}}")
            ])
        ]
        for choice in [
            LibraryExporter.Choice.espansoYAML, .espansoDirectory, .textExpander, .raycastJSON, .alfred, .csv, .tsv
        ] {
            let notice = LibraryExporter.lossyFormatNotice(for: choice, groups: scriptGroups, loc: loc)
            XCTAssertTrue(notice?.contains("{{shell}}") == true, "\(choice)")
        }
    }
}
