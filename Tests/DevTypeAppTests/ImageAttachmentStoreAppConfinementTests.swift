import AppKit
import XCTest
import ExpanderEngine
@testable import DevTypeAppCore

final class ImageAttachmentStoreAppConfinementTests: XCTestCase {
    private func makeTempDir(_ label: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-app-confinement-\(label)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makePNGData() throws -> Data {
        let rep = try XCTUnwrap(NSBitmapImageRep(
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
        return try XCTUnwrap(rep.representation(using: .png, properties: [:]))
    }

    func testSnippetEditTransactionLeavesOutsideFileUntouchedWhenDirectorySymlinkUsed() throws {
        let root = try makeTempDir("edit-tx")
        defer { try? FileManager.default.removeItem(at: root) }

        let imagesDir = root.appendingPathComponent("Images", isDirectory: true)
        let outsideDir = root.appendingPathComponent("outside", isDirectory: true)
        try FileManager.default.createDirectory(at: imagesDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outsideDir, withIntermediateDirectories: true)

        let png = try makePNGData()
        let outsideFile = outsideDir.appendingPathComponent("target.png")
        try png.write(to: outsideFile, options: .atomic)

        try FileManager.default.createSymbolicLink(
            at: imagesDir.appendingPathComponent("sub"),
            withDestinationURL: outsideDir
        )

        let imageStore = ImageAttachmentStore(directory: imagesDir)
        let secretStore = SecretStore(backing: InMemorySecretBackingStore())
        let resources = SnippetEditResourceAccess.using(secretStore: secretStore, imageStore: imageStore)
        let transaction = SnippetEditTransaction(resources: resources)

        let existing = SnippetModel(
            title: "Malicious",
            triggerKeyword: ":evil",
            replacementText: "",
            imagePath: "sub/target.png"
        )
        var updated = existing
        updated.imagePath = ""
        updated.replacementText = "plain text"

        var rolledBack = false
        let outcome = transaction.save(
            snippet: updated,
            existing: existing,
            pickedImageURL: nil,
            secretIntent: .remove,
            groupID: nil,
            persist: { _, _ in
                SnippetEditorPersistenceReceipt(
                    outcome: .saved,
                    rollback: {
                        rolledBack = true
                        return .saved
                    },
                    finalize: {}
                )
            }
        )

        XCTAssertEqual(outcome, .failed(.commitCleanup))
        XCTAssertTrue(rolledBack)
        XCTAssertTrue(FileManager.default.fileExists(atPath: outsideFile.path))
        XCTAssertEqual(try Data(contentsOf: outsideFile), png)
    }

    @MainActor
    func testDuplicateImageAttachmentThrowsUnreadableImageForAbsoluteAndSymlinkedPaths() throws {
        let root = try makeTempDir("duplicate")
        defer { try? FileManager.default.removeItem(at: root) }

        let imagesDir = root.appendingPathComponent("Images", isDirectory: true)
        let outsideDir = root.appendingPathComponent("outside", isDirectory: true)
        try FileManager.default.createDirectory(at: imagesDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outsideDir, withIntermediateDirectories: true)

        let png = try makePNGData()
        let outsideFile = outsideDir.appendingPathComponent("secret.png")
        try png.write(to: outsideFile, options: .atomic)

        try FileManager.default.createSymbolicLink(
            at: imagesDir.appendingPathComponent("leaf.png"),
            withDestinationURL: outsideFile
        )
        try FileManager.default.createSymbolicLink(
            at: imagesDir.appendingPathComponent("sub"),
            withDestinationURL: outsideDir
        )

        let imageStore = ImageAttachmentStore(directory: imagesDir)
        let controller = SnippetManagerViewController()

        for attackPath in [outsideFile.path, "../outside/secret.png", "leaf.png", "sub/secret.png"] {
            XCTAssertThrowsError(try controller.duplicateImageAttachment(attackPath, imageStore: imageStore)) { error in
                guard case ImageAttachmentStore.StoreError.unreadableImage = error else {
                    return XCTFail("Expected unreadableImage for \(attackPath), got \(error)")
                }
                XCTAssertFalse(
                    error.localizedDescription.contains(outsideDir.path),
                    "Error description leaked absolute path for \(attackPath)"
                )
            }
        }

        // Valid managed image inside Images/ still duplicates cleanly.
        let validName = try imageStore.save(data: png, preferredExtension: "png")
        let duplicatedName = try controller.duplicateImageAttachment(validName, imageStore: imageStore)
        XCTAssertNotEqual(duplicatedName, validName)
        XCTAssertNotNil(imageStore.loadImage(path: duplicatedName))
    }
}
