import AppKit
import XCTest
@testable import ExpanderEngine

final class ImageAttachmentStoreConfinementTests: XCTestCase {
    private func makeTempDir(_ label: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-confinement-\(label)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func oneByOneImage() throws -> NSImage {
        let pixels = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: 1,
            pixelsHigh: 1,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 4,
            bitsPerPixel: 32
        ))
        let image = NSImage(size: NSSize(width: 1, height: 1))
        image.addRepresentation(pixels)
        return image
    }

    func testResolvedURLRejectsAbsoluteTraversalBackslashNullAndSymlinks() throws {
        let root = try makeTempDir("resolve")
        defer { try? FileManager.default.removeItem(at: root) }

        let imagesDir = root.appendingPathComponent("Images", isDirectory: true)
        let outsideDir = root.appendingPathComponent("outside", isDirectory: true)
        try FileManager.default.createDirectory(at: imagesDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outsideDir, withIntermediateDirectories: true)

        let png = try TestPNG.makePNGData()
        let outsideFile = outsideDir.appendingPathComponent("target.png")
        try png.write(to: outsideFile, options: .atomic)

        let insideFile = imagesDir.appendingPathComponent("valid.png")
        try png.write(to: insideFile, options: .atomic)

        // Leaf symlink pointing outside Images/
        let leafEscape = imagesDir.appendingPathComponent("leaf-escape.png")
        try FileManager.default.createSymbolicLink(at: leafEscape, withDestinationURL: outsideFile)

        // Leaf symlink pointing to another file inside Images/
        let leafInternal = imagesDir.appendingPathComponent("leaf-internal.png")
        try FileManager.default.createSymbolicLink(at: leafInternal, withDestinationURL: insideFile)

        // Intermediate directory symlink pointing outside Images/
        let dirSymlink = imagesDir.appendingPathComponent("sub")
        try FileManager.default.createSymbolicLink(at: dirSymlink, withDestinationURL: outsideDir)

        // Non-regular file (directory) inside Images/
        let folderNamedPng = imagesDir.appendingPathComponent("folder.png", isDirectory: true)
        try FileManager.default.createDirectory(at: folderNamedPng, withIntermediateDirectories: true)

        let store = ImageAttachmentStore(directory: imagesDir)

        let rejectedPaths = [
            "",
            "/tmp/outside.png",
            outsideFile.path,
            "\\outside.png",
            "sub\\target.png",
            "bad\0.png",
            "../outside/target.png",
            "sub/../outside/target.png",
            "..",
            ".",
            "./",
            "valid.png/",
            "leaf-escape.png",
            "leaf-internal.png",
            "sub/target.png",
            "folder.png",
        ]

        for rejected in rejectedPaths {
            XCTAssertNil(store.resolvedURL(forImagePath: rejected), "Expected nil for \(rejected)")
            XCTAssertEqual(
                store.url(forImagePath: rejected).lastPathComponent,
                ".devtype-invalid-image-path",
                "Expected placeholder URL for \(rejected)"
            )
            XCTAssertNil(store.loadImage(path: rejected), "Expected loadImage nil for \(rejected)")
        }

        // Valid regular file inside Images/ still resolves and loads normally.
        XCTAssertNotNil(store.resolvedURL(forImagePath: "valid.png"))
        XCTAssertNotNil(store.loadImage(path: "valid.png"))
    }

    func testDeleteImageReportingResultLeavesOutsideFilesUntouchedForSymlinksAndTraversals() throws {
        let root = try makeTempDir("delete")
        defer { try? FileManager.default.removeItem(at: root) }

        let imagesDir = root.appendingPathComponent("Images", isDirectory: true)
        let outsideDir = root.appendingPathComponent("outside", isDirectory: true)
        try FileManager.default.createDirectory(at: imagesDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outsideDir, withIntermediateDirectories: true)

        let png = try TestPNG.makePNGData()
        let outsideFile = outsideDir.appendingPathComponent("target.png")
        try png.write(to: outsideFile, options: .atomic)

        let leafSymlink = imagesDir.appendingPathComponent("leaf.png")
        try FileManager.default.createSymbolicLink(at: leafSymlink, withDestinationURL: outsideFile)

        let dirSymlink = imagesDir.appendingPathComponent("sub")
        try FileManager.default.createSymbolicLink(at: dirSymlink, withDestinationURL: outsideDir)

        let store = ImageAttachmentStore(directory: imagesDir)

        XCTAssertEqual(store.deleteImageReportingResult(path: outsideFile.path), .failed)
        XCTAssertEqual(store.deleteImageReportingResult(path: "../outside/target.png"), .failed)
        XCTAssertEqual(store.deleteImageReportingResult(path: "leaf.png"), .failed)
        XCTAssertEqual(store.deleteImageReportingResult(path: "sub/target.png"), .failed)

        XCTAssertTrue(FileManager.default.fileExists(atPath: outsideFile.path))
        XCTAssertEqual(try Data(contentsOf: outsideFile), png)

        // Regular managed file inside Images/ is deleted cleanly.
        let managedName = try store.save(data: png, preferredExtension: "png")
        let managedURL = try XCTUnwrap(store.resolvedURL(forImagePath: managedName))
        XCTAssertEqual(store.deleteImageReportingResult(path: managedName), .removed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: managedURL.path))
    }

    func testPasteboardBrokerRejectsSymlinkAndDirectorySymlinkPaths() throws {
        let root = try makeTempDir("paste")
        defer { try? FileManager.default.removeItem(at: root) }

        let imagesDir = root.appendingPathComponent("Images", isDirectory: true)
        let outsideDir = root.appendingPathComponent("outside", isDirectory: true)
        try FileManager.default.createDirectory(at: imagesDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outsideDir, withIntermediateDirectories: true)

        let secretBytes = Data("secret-outside-png-bytes".utf8)
        let outsideFile = outsideDir.appendingPathComponent("target.png")
        try secretBytes.write(to: outsideFile, options: .atomic)

        try FileManager.default.createSymbolicLink(
            at: imagesDir.appendingPathComponent("leaf.png"),
            withDestinationURL: outsideFile
        )
        try FileManager.default.createSymbolicLink(
            at: imagesDir.appendingPathComponent("sub"),
            withDestinationURL: outsideDir
        )

        let store = ImageAttachmentStore(directory: imagesDir)
        let broker = PasteboardBroker()
        let fallbackImage = try oneByOneImage()

        for attackPath in [outsideFile.path, "../outside/target.png", "leaf.png", "sub/target.png"] {
            let result = broker.expansionImageRepresentations(
                image: fallbackImage,
                imagePath: attackPath,
                imageStore: store
            )
            XCTAssertFalse(
                result.items.contains { $0.1 == secretBytes },
                "PasteboardBroker leaked outside bytes for \(attackPath)"
            )
            XCTAssertEqual(result.items.map(\.0), [.tiff, .png], "Expected fallback for \(attackPath)")
        }
    }
}
