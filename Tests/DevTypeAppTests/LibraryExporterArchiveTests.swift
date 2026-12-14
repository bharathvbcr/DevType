import AppKit
import ExpanderEngine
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
    }
}
