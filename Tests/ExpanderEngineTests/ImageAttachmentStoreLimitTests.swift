import AppKit
import Darwin
import ImageIO
import XCTest
@testable import ExpanderEngine

// Image payload-bomb hardening: `ImageAttachmentStore` import/copy paths used
// to accept arbitrarily large files. The source of an import can be dictated
// by an untrusted Espanso `image_path`, so the store stats the source first and
// refuses anything above `maxImportedImageBytes` — before decoding or copying.

final class ImageAttachmentStoreLimitTests: XCTestCase {

    private var originalCap: Int {
        ImageAttachmentStore.maxImportedImageBytes
    }

    private func makeTempDir(_ label: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-imglimit-\(label)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// Rewrites only the PNG IHDR dimensions and its CRC. The encoded payload
    /// stays tiny, reproducing a decompression bomb without allocating the
    /// claimed bitmap in the test process.
    private func makePNGData(claimingWidth width: UInt32, height: UInt32) throws -> Data {
        var bytes = [UInt8](try TestPNG.makePNGData())
        guard bytes.count >= 33, Array(bytes[12 ..< 16]) == Array("IHDR".utf8) else {
            throw NSError(domain: "tests", code: 2, userInfo: [NSLocalizedDescriptionKey: "Unexpected PNG layout"])
        }

        func writeBigEndian(_ value: UInt32, at offset: Int) {
            bytes[offset] = UInt8((value >> 24) & 0xFF)
            bytes[offset + 1] = UInt8((value >> 16) & 0xFF)
            bytes[offset + 2] = UInt8((value >> 8) & 0xFF)
            bytes[offset + 3] = UInt8(value & 0xFF)
        }

        writeBigEndian(width, at: 16)
        writeBigEndian(height, at: 20)
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in bytes[12 ..< 29] {
            crc ^= UInt32(byte)
            for _ in 0 ..< 8 {
                crc = (crc >> 1) ^ ((crc & 1) == 1 ? 0xEDB8_8320 : 0)
            }
        }
        writeBigEndian(crc ^ 0xFFFF_FFFF, at: 29)
        return Data(bytes)
    }

    private func makeJPEGData() throws -> Data {
        let rep = NSBitmapImageRep(data: try TestPNG.makePNGData())
        guard let data = rep?.representation(using: .jpeg, properties: [.compressionFactor: 0.8]) else {
            throw NSError(domain: "tests", code: 3, userInfo: [NSLocalizedDescriptionKey: "JPEG encode failed"])
        }
        return data
    }

    private func makeMultiFrameTIFFData(frameSizes: [(width: Int, height: Int)]) throws -> Data {
        let output = NSMutableData()
        guard !frameSizes.isEmpty,
              let destination = CGImageDestinationCreateWithData(
                  output,
                  "public.tiff" as CFString,
                  frameSizes.count,
                  nil
              ) else {
            throw NSError(domain: "tests", code: 4, userInfo: [NSLocalizedDescriptionKey: "TIFF destination failed"])
        }

        for size in frameSizes {
            guard let rep = NSBitmapImageRep(
                bitmapDataPlanes: nil,
                pixelsWide: size.width,
                pixelsHigh: size.height,
                bitsPerSample: 8,
                samplesPerPixel: 4,
                hasAlpha: true,
                isPlanar: false,
                colorSpaceName: .deviceRGB,
                bytesPerRow: 0,
                bitsPerPixel: 0
            ), let image = rep.cgImage else {
                throw NSError(domain: "tests", code: 5, userInfo: [NSLocalizedDescriptionKey: "TIFF frame failed"])
            }
            CGImageDestinationAddImage(destination, image, nil)
        }

        guard CGImageDestinationFinalize(destination) else {
            throw NSError(domain: "tests", code: 6, userInfo: [NSLocalizedDescriptionKey: "TIFF finalize failed"])
        }
        return output as Data
    }

    func testMetadataRejectsOversizedLaterFrameForFileAndRawDataPaths() throws {
        let originalPixelCap = ImageAttachmentStore.maxImportedImagePixels
        defer { ImageAttachmentStore.maxImportedImagePixels = originalPixelCap }
        ImageAttachmentStore.maxImportedImagePixels = 16

        let data = try makeMultiFrameTIFFData(frameSizes: [
            (width: 4, height: 4),
            (width: 5, height: 4),
        ])
        let sourceDir = try makeTempDir("multiframe-src")
        defer { try? FileManager.default.removeItem(at: sourceDir) }
        let source = sourceDir.appendingPathComponent("later-frame-bomb.tiff")
        try data.write(to: source)

        let storeDir = try makeTempDir("multiframe-store")
        defer { try? FileManager.default.removeItem(at: storeDir) }
        let store = ImageAttachmentStore(directory: storeDir)

        XCTAssertThrowsError(try store.importImage(from: source)) { error in
            XCTAssertEqual(error as? ImageAttachmentStore.StoreError, .oversizedImageDimensions)
        }
        XCTAssertThrowsError(try store.save(data: data, preferredExtension: "tiff")) { error in
            XCTAssertEqual(error as? ImageAttachmentStore.StoreError, .oversizedImageDimensions)
        }
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: storeDir.path).isEmpty)
    }

    func testMetadataRejectsExcessiveFrameCountBeforeAppKitDecode() throws {
        let data = try makeMultiFrameTIFFData(
            frameSizes: Array(
                repeating: (width: 1, height: 1),
                count: ImageAttachmentStore.maxImportedImageFrameCount + 1
            )
        )
        let storeDir = try makeTempDir("frame-count-store")
        defer { try? FileManager.default.removeItem(at: storeDir) }
        let store = ImageAttachmentStore(directory: storeDir)

        XCTAssertThrowsError(try store.save(data: data, preferredExtension: "tiff")) { error in
            XCTAssertEqual(error as? ImageAttachmentStore.StoreError, .oversizedImageDimensions)
        }
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: storeDir.path).isEmpty)
    }

    func testMetadataBoundsAggregateFramePixelsAndPreservesInBudgetTIFF() throws {
        let originalPixelCap = ImageAttachmentStore.maxImportedImagePixels
        defer { ImageAttachmentStore.maxImportedImagePixels = originalPixelCap }
        ImageAttachmentStore.maxImportedImagePixels = 16

        let overBudget = try makeMultiFrameTIFFData(frameSizes: [
            (width: 4, height: 4),
            (width: 4, height: 4),
            (width: 4, height: 4),
        ])
        let storeDir = try makeTempDir("aggregate-frame-store")
        defer { try? FileManager.default.removeItem(at: storeDir) }
        let store = ImageAttachmentStore(directory: storeDir)

        XCTAssertEqual(ImageAttachmentStore.maxImportedImageAggregatePixels, 32)
        XCTAssertThrowsError(try store.save(data: overBudget, preferredExtension: "tiff")) { error in
            XCTAssertEqual(error as? ImageAttachmentStore.StoreError, .oversizedImageDimensions)
        }
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: storeDir.path).isEmpty)

        let atBudget = try makeMultiFrameTIFFData(frameSizes: [
            (width: 4, height: 4),
            (width: 4, height: 4),
        ])
        let stored = try store.save(data: atBudget, preferredExtension: "tiff")
        XCTAssertNotNil(store.loadImage(path: stored))
    }

    func testMetadataRejectsTinyFilesClaimingExcessiveDecodedDimensionsOrPixels() throws {
        let originalPixelCap = ImageAttachmentStore.maxImportedImagePixels
        defer { ImageAttachmentStore.maxImportedImagePixels = originalPixelCap }
        let sourceDir = try makeTempDir("dimension-src")
        defer { try? FileManager.default.removeItem(at: sourceDir) }
        let store = ImageAttachmentStore(directory: try makeTempDir("dimension-store"))
        defer { try? FileManager.default.removeItem(at: store.imagesDirectory) }

        let tooWide = sourceDir.appendingPathComponent("too-wide.png")
        try makePNGData(
            claimingWidth: UInt32(ImageAttachmentStore.maxImportedImageDimension + 1),
            height: 1
        ).write(to: tooWide)
        XCTAssertThrowsError(try store.importImage(from: tooWide)) { error in
            XCTAssertEqual(error as? ImageAttachmentStore.StoreError, .oversizedImageDimensions)
        }

        let tooManyPixels = sourceDir.appendingPathComponent("too-many-pixels.png")
        ImageAttachmentStore.maxImportedImagePixels = 15
        try TestPNG.makePNGData().write(to: tooManyPixels)
        XCTAssertThrowsError(try store.importImage(from: tooManyPixels)) { error in
            XCTAssertEqual(error as? ImageAttachmentStore.StoreError, .oversizedImageDimensions)
        }
    }

    func testMetadataGatePreservesNormalPNGAndJPEGImports() throws {
        let sourceDir = try makeTempDir("normal-format-src")
        defer { try? FileManager.default.removeItem(at: sourceDir) }
        let storeDir = try makeTempDir("normal-format-store")
        defer { try? FileManager.default.removeItem(at: storeDir) }
        let store = ImageAttachmentStore(directory: storeDir)

        let fixtures: [(String, Data)] = [
            ("normal.png", try TestPNG.makePNGData()),
            ("normal.jpg", try makeJPEGData()),
        ]
        for (name, data) in fixtures {
            let source = sourceDir.appendingPathComponent(name)
            try data.write(to: source)
            let stored = try store.importImage(from: source)
            XCTAssertNotNil(store.loadImage(path: stored), name)
        }
    }

    func testImportImageRefusesSourcesAboveTheCap() throws {
        let cap = originalCap
        defer { ImageAttachmentStore.maxImportedImageBytes = cap }

        let storeDir = try makeTempDir("store")
        defer { try? FileManager.default.removeItem(at: storeDir) }
        let sourceDir = try makeTempDir("src")
        defer { try? FileManager.default.removeItem(at: sourceDir) }

        let pngURL = sourceDir.appendingPathComponent("tiny.png")
        try TestPNG.makePNGData().write(to: pngURL)

        let store = ImageAttachmentStore(directory: storeDir)

        // Refusal path (cap lowered so a small real PNG trips it).
        ImageAttachmentStore.maxImportedImageBytes = 10
        XCTAssertThrowsError(try store.importImage(from: pngURL)) { error in
            guard case ImageAttachmentStore.StoreError.oversizedImage = error else {
                return XCTFail("expected oversizedImage, got \(error)")
            }
        }
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: storeDir.path).isEmpty,
                      "nothing may be written for a refused image")

        // Success path once the ceiling is restored.
        ImageAttachmentStore.maxImportedImageBytes = cap
        let storedName = try store.importImage(from: pngURL)
        XCTAssertTrue(storedName.hasSuffix(".png"))
        XCTAssertNotNil(store.loadImage(path: storedName))
    }

    func testSaveRefusesPayloadsAboveTheCap() throws {
        let cap = originalCap
        defer { ImageAttachmentStore.maxImportedImageBytes = cap }

        let storeDir = try makeTempDir("store")
        defer { try? FileManager.default.removeItem(at: storeDir) }
        let store = ImageAttachmentStore(directory: storeDir)

        let png = try TestPNG.makePNGData()
        ImageAttachmentStore.maxImportedImageBytes = 10
        XCTAssertThrowsError(try store.save(data: png)) { error in
            guard case ImageAttachmentStore.StoreError.oversizedImage = error else {
                return XCTFail("expected oversizedImage, got \(error)")
            }
        }
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: storeDir.path).isEmpty)

        ImageAttachmentStore.maxImportedImageBytes = cap
        XCTAssertNotNil(store.loadImage(path: try store.save(data: png)))
    }

    /// End to end through the importer: an over-cap `image_path` counts as a
    /// skipped image instead of ballooning the attachment store.
    func testEspansoOverSizeImagePathIsSkipped() throws {
        let cap = originalCap
        defer { ImageAttachmentStore.maxImportedImageBytes = cap }

        let root = try makeTempDir("espanso")
        defer { try? FileManager.default.removeItem(at: root) }
        let storeDir = try makeTempDir("store")
        defer { try? FileManager.default.removeItem(at: storeDir) }

        let pngURL = root.appendingPathComponent("pic.png")
        try TestPNG.makePNGData().write(to: pngURL)
        try """
        matches:
          - trigger: ":big"
            image_path: "pic.png"
          - trigger: ":ok"
            replace: "text still imports"
        """.write(to: root.appendingPathComponent("base.yml"), atomically: true, encoding: .utf8)

        let store = ImageAttachmentStore(directory: storeDir)

        ImageAttachmentStore.maxImportedImageBytes = 10
        let result = try EspansoImporter.importFrom(root, imageStore: store)

        XCTAssertEqual(result.imageCount, 0)
        XCTAssertEqual(result.skippedImage, 1)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: storeDir.path).isEmpty)
        let snippet = result.groups.flatMap(\.snippets).first { $0.triggerKeyword == ":ok" }
        XCTAssertNotNil(snippet, "the rest of the batch must survive an oversized image")

        ImageAttachmentStore.maxImportedImageBytes = cap
        let normalResult = try EspansoImporter.importFrom(root, imageStore: store)
        XCTAssertEqual(normalResult.imageCount, 1, "under the default cap the image imports")
    }

    // One ImageIO walk and one NSImage decode per accepted payload.
    private final class AttachmentValidationCounter {
        private(set) var metadata = 0
        private(set) var decodes = 0

        func inspectMetadata(_ data: Data, _ source: String) throws {
            metadata += 1
            try ImageAttachmentStore.validateDecodedImageSize(data, sourceDescription: source)
        }

        func decode(_ data: Data) -> NSImage? {
            decodes += 1
            return NSImage(data: data)
        }
    }

    /// Names recorded from worker queues. The lock is per instance so two stores
    /// cannot publish into each other's results.
    private final class LockedStrings {
        private let lock = NSLock()
        private var values: [String] = []

        func append(_ value: String) {
            lock.lock()
            values.append(value)
            lock.unlock()
        }

        func snapshot() -> [String] {
            lock.lock()
            defer { lock.unlock() }
            return values
        }
    }

    func testImportImageValidatesAndDecodesOnce() throws {
        let sourceDir = try makeTempDir("once-src")
        defer { try? FileManager.default.removeItem(at: sourceDir) }
        let storeDir = try makeTempDir("once-store")
        defer { try? FileManager.default.removeItem(at: storeDir) }
        let store = ImageAttachmentStore(directory: storeDir)

        let png = try TestPNG.makePNGData()
        let pngURL = sourceDir.appendingPathComponent("tiny.png")
        try png.write(to: pngURL)

        let first = AttachmentValidationCounter()
        let stored = try store.importImage(
            from: pngURL,
            inspectMetadata: first.inspectMetadata,
            decode: first.decode
        )
        XCTAssertEqual(first.metadata, 1)
        XCTAssertEqual(first.decodes, 1)
        let written = try Data(contentsOf: store.url(forImagePath: stored))
        XCTAssertEqual(written, png)
        XCTAssertNotNil(store.loadImage(path: stored))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: storeDir.path).count, 1)

        let second = AttachmentValidationCounter()
        let storedAgain = try store.importImage(
            from: pngURL,
            inspectMetadata: second.inspectMetadata,
            decode: second.decode
        )
        XCTAssertEqual(second.metadata, 1)
        XCTAssertEqual(second.decodes, 1)
        XCTAssertNotEqual(storedAgain, stored)
        XCTAssertEqual(try Data(contentsOf: store.url(forImagePath: storedAgain)), png)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: storeDir.path).count, 2)
    }

    func testPrepareThenSavePreparedValidatesAndDecodesOnce() throws {
        let sourceDir = try makeTempDir("prepared-src")
        defer { try? FileManager.default.removeItem(at: sourceDir) }
        let storeDir = try makeTempDir("prepared-store")
        defer { try? FileManager.default.removeItem(at: storeDir) }
        let store = ImageAttachmentStore(directory: storeDir)

        let png = try TestPNG.makePNGData()
        let pngURL = sourceDir.appendingPathComponent("tiny.png")
        try png.write(to: pngURL)

        let counter = AttachmentValidationCounter()
        let prepared = try store.prepareImage(
            from: pngURL,
            inspectMetadata: counter.inspectMetadata,
            decode: counter.decode
        )
        let stored = try store.save(prepared: prepared)
        XCTAssertEqual(counter.metadata, 1)
        XCTAssertEqual(counter.decodes, 1)
        XCTAssertEqual(try Data(contentsOf: store.url(forImagePath: stored)), prepared.data)
        XCTAssertEqual(prepared.data, png)
        XCTAssertNotNil(store.loadImage(path: stored))
    }

    func testSavePreparedRefusesWhenCapDropsAfterPrepareWithoutDecodingAgain() throws {
        let cap = ImageAttachmentStore.maxImportedImageBytes
        defer { ImageAttachmentStore.maxImportedImageBytes = cap }

        let sourceDir = try makeTempDir("prepared-cap-src")
        defer { try? FileManager.default.removeItem(at: sourceDir) }
        let storeDir = try makeTempDir("prepared-cap-store")
        defer { try? FileManager.default.removeItem(at: storeDir) }
        let store = ImageAttachmentStore(directory: storeDir)
        let png = try TestPNG.makePNGData()
        let pngURL = sourceDir.appendingPathComponent("tiny.png")
        try png.write(to: pngURL)

        let counter = AttachmentValidationCounter()
        let prepared = try store.prepareImage(
            from: pngURL,
            inspectMetadata: counter.inspectMetadata,
            decode: counter.decode
        )
        let stored = try store.save(prepared: prepared)
        let storedURL = store.url(forImagePath: stored)
        let storedBytes = try Data(contentsOf: storedURL)
        XCTAssertEqual(storedBytes, prepared.data)
        XCTAssertEqual(prepared.data, png)
        XCTAssertEqual(counter.metadata, 1)
        XCTAssertEqual(counter.decodes, 1)

        ImageAttachmentStore.maxImportedImageBytes = prepared.data.count - 1
        XCTAssertThrowsError(try store.save(prepared: prepared)) { error in
            XCTAssertEqual(
                error as? ImageAttachmentStore.StoreError,
                .oversizedImage("\(prepared.data.count) bytes")
            )
        }
        XCTAssertEqual(counter.metadata, 1, "dropping the cap must not inspect again")
        XCTAssertEqual(counter.decodes, 1, "dropping the cap must not decode again")
        XCTAssertEqual(try Data(contentsOf: storedURL), storedBytes)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: storeDir.path), [stored])
    }

    func testSaveDataValidatesAndDecodesOnce() throws {
        let storeDir = try makeTempDir("save-once")
        defer { try? FileManager.default.removeItem(at: storeDir) }
        let store = ImageAttachmentStore(directory: storeDir)
        let png = try TestPNG.makePNGData()
        let counter = AttachmentValidationCounter()

        let stored = try store.save(
            data: png,
            inspectMetadata: counter.inspectMetadata,
            decode: counter.decode
        )
        XCTAssertEqual(counter.metadata, 1)
        XCTAssertEqual(counter.decodes, 1)
        XCTAssertEqual(try Data(contentsOf: store.url(forImagePath: stored)), png)
        XCTAssertNotNil(store.loadImage(path: stored))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: storeDir.path).count, 1)
    }

    func testSaveDataAboveLoweredCapSkipsMetadataDecodeAndWrite() throws {
        let cap = ImageAttachmentStore.maxImportedImageBytes
        defer { ImageAttachmentStore.maxImportedImageBytes = cap }

        let storeDir = try makeTempDir("save-cap")
        defer { try? FileManager.default.removeItem(at: storeDir) }
        let store = ImageAttachmentStore(directory: storeDir)
        let png = try TestPNG.makePNGData()
        let counter = AttachmentValidationCounter()

        ImageAttachmentStore.maxImportedImageBytes = 10
        XCTAssertThrowsError(try store.save(
            data: png,
            inspectMetadata: counter.inspectMetadata,
            decode: counter.decode
        )) { error in
            guard case ImageAttachmentStore.StoreError.oversizedImage = error else {
                return XCTFail("expected oversizedImage, got \(error)")
            }
        }
        XCTAssertEqual(counter.metadata, 0)
        XCTAssertEqual(counter.decodes, 0)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: storeDir.path).isEmpty)
    }

    func testImportImageAboveLoweredCapSkipsMetadataDecodeAndWrite() throws {
        let cap = ImageAttachmentStore.maxImportedImageBytes
        defer { ImageAttachmentStore.maxImportedImageBytes = cap }

        let sourceDir = try makeTempDir("import-cap-src")
        defer { try? FileManager.default.removeItem(at: sourceDir) }
        let storeDir = try makeTempDir("import-cap-store")
        defer { try? FileManager.default.removeItem(at: storeDir) }
        let pngURL = sourceDir.appendingPathComponent("tiny.png")
        try TestPNG.makePNGData().write(to: pngURL)

        let store = ImageAttachmentStore(directory: storeDir)
        let counter = AttachmentValidationCounter()
        ImageAttachmentStore.maxImportedImageBytes = 10
        XCTAssertThrowsError(try store.importImage(
            from: pngURL,
            inspectMetadata: counter.inspectMetadata,
            decode: counter.decode
        )) { error in
            guard case ImageAttachmentStore.StoreError.oversizedImage = error else {
                return XCTFail("expected oversizedImage, got \(error)")
            }
        }
        XCTAssertEqual(counter.metadata, 0)
        XCTAssertEqual(counter.decodes, 0)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: storeDir.path).isEmpty)
    }

    func testUnsupportedExtensionSkipsMetadataAndDecode() throws {
        let sourceDir = try makeTempDir("bad-ext-src")
        defer { try? FileManager.default.removeItem(at: sourceDir) }
        let storeDir = try makeTempDir("bad-ext-store")
        defer { try? FileManager.default.removeItem(at: storeDir) }
        let store = ImageAttachmentStore(directory: storeDir)
        let png = try TestPNG.makePNGData()

        for ext in ["exe", "txt"] {
            let counter = AttachmentValidationCounter()
            XCTAssertThrowsError(try store.save(
                data: png,
                preferredExtension: ext,
                inspectMetadata: counter.inspectMetadata,
                decode: counter.decode
            )) { error in
                XCTAssertEqual(
                    error as? ImageAttachmentStore.StoreError,
                    .unsupportedImageType(ext)
                )
            }
            XCTAssertEqual(counter.metadata, 0, ext)
            XCTAssertEqual(counter.decodes, 0, ext)

            let source = sourceDir.appendingPathComponent("payload.\(ext)")
            let prepareCounter = AttachmentValidationCounter()
            XCTAssertThrowsError(try store.prepareImage(
                from: source,
                inspectMetadata: prepareCounter.inspectMetadata,
                decode: prepareCounter.decode
            )) { error in
                XCTAssertEqual(
                    error as? ImageAttachmentStore.StoreError,
                    .unsupportedImageType(ext)
                )
            }
            XCTAssertEqual(prepareCounter.metadata, 0, ext)
            XCTAssertEqual(prepareCounter.decodes, 0, ext)
        }
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: storeDir.path).isEmpty)
    }

    func testMetadataRejectionSkipsDecodeAndWrite() throws {
        let sourceDir = try makeTempDir("meta-fail-src")
        defer { try? FileManager.default.removeItem(at: sourceDir) }
        let storeDir = try makeTempDir("meta-fail-store")
        defer { try? FileManager.default.removeItem(at: storeDir) }
        let store = ImageAttachmentStore(directory: storeDir)
        let png = try TestPNG.makePNGData()
        let pngURL = sourceDir.appendingPathComponent("tiny.png")
        try png.write(to: pngURL)

        var saveDecodes = 0
        XCTAssertThrowsError(try store.save(
            data: png,
            inspectMetadata: { _, _ in
                throw ImageAttachmentStore.StoreError.oversizedImageDimensions
            },
            decode: { data in
                saveDecodes += 1
                return NSImage(data: data)
            }
        )) { error in
            XCTAssertEqual(error as? ImageAttachmentStore.StoreError, .oversizedImageDimensions)
        }
        XCTAssertEqual(saveDecodes, 0)

        var importDecodes = 0
        XCTAssertThrowsError(try store.importImage(
            from: pngURL,
            inspectMetadata: { _, _ in
                throw ImageAttachmentStore.StoreError.oversizedImageDimensions
            },
            decode: { data in
                importDecodes += 1
                return NSImage(data: data)
            }
        )) { error in
            XCTAssertEqual(error as? ImageAttachmentStore.StoreError, .oversizedImageDimensions)
        }
        XCTAssertEqual(importDecodes, 0)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: storeDir.path).isEmpty)
    }

    func testNilDecodeThrowsUnreadableImageAfterMetadataAndWritesNothing() throws {
        let sourceDir = try makeTempDir("nil-decode-src")
        defer { try? FileManager.default.removeItem(at: sourceDir) }
        let storeDir = try makeTempDir("nil-decode-store")
        defer { try? FileManager.default.removeItem(at: storeDir) }
        let store = ImageAttachmentStore(directory: storeDir)
        let png = try TestPNG.makePNGData()
        let pngURL = sourceDir.appendingPathComponent("tiny.png")
        try png.write(to: pngURL)

        let saveCounter = AttachmentValidationCounter()
        var saveDecodes = 0
        XCTAssertThrowsError(try store.save(
            data: png,
            inspectMetadata: saveCounter.inspectMetadata,
            decode: { _ in
                XCTAssertEqual(saveCounter.metadata, 1)
                saveDecodes += 1
                return nil
            }
        )) { error in
            XCTAssertEqual(
                error as? ImageAttachmentStore.StoreError,
                .unreadableImage("\(png.count) bytes")
            )
        }
        XCTAssertEqual(saveCounter.metadata, 1)
        XCTAssertEqual(saveDecodes, 1)

        let importCounter = AttachmentValidationCounter()
        var importDecodes = 0
        XCTAssertThrowsError(try store.importImage(
            from: pngURL,
            inspectMetadata: importCounter.inspectMetadata,
            decode: { _ in
                XCTAssertEqual(importCounter.metadata, 1)
                importDecodes += 1
                return nil
            }
        )) { error in
            XCTAssertEqual(
                error as? ImageAttachmentStore.StoreError,
                .unreadableImage(pngURL.path)
            )
        }
        XCTAssertEqual(importCounter.metadata, 1)
        XCTAssertEqual(importDecodes, 1)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: storeDir.path).isEmpty)
    }

    func testJPEGImportImageCountsOneMetadataAndOneDecodeAndStoresSourceBytes() throws {
        let sourceDir = try makeTempDir("jpeg-once-src")
        defer { try? FileManager.default.removeItem(at: sourceDir) }
        let storeDir = try makeTempDir("jpeg-once-store")
        defer { try? FileManager.default.removeItem(at: storeDir) }
        let store = ImageAttachmentStore(directory: storeDir)

        let jpeg = try makeJPEGData()
        let source = sourceDir.appendingPathComponent("photo.jpg")
        try jpeg.write(to: source)

        let counter = AttachmentValidationCounter()
        let stored = try store.importImage(
            from: source,
            inspectMetadata: counter.inspectMetadata,
            decode: counter.decode
        )
        XCTAssertEqual(counter.metadata, 1)
        XCTAssertEqual(counter.decodes, 1)
        XCTAssertTrue(stored.hasSuffix(".jpg"))
        XCTAssertEqual(try Data(contentsOf: store.url(forImagePath: stored)), jpeg)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: storeDir.path).count, 1)
    }

    func testMixedCasePNGExtensionCountsOneEachAndStoresLowercasePNGName() throws {
        let sourceDir = try makeTempDir("mixed-png-src")
        defer { try? FileManager.default.removeItem(at: sourceDir) }
        let storeDir = try makeTempDir("mixed-png-store")
        defer { try? FileManager.default.removeItem(at: storeDir) }
        let store = ImageAttachmentStore(directory: storeDir)

        let png = try TestPNG.makePNGData()
        let source = sourceDir.appendingPathComponent("photo.PNG")
        try png.write(to: source)
        XCTAssertEqual(source.pathExtension, "PNG")

        let counter = AttachmentValidationCounter()
        let stored = try store.importImage(
            from: source,
            inspectMetadata: counter.inspectMetadata,
            decode: counter.decode
        )
        XCTAssertEqual(counter.metadata, 1)
        XCTAssertEqual(counter.decodes, 1)
        XCTAssertTrue(stored.hasSuffix(".png"))
        XCTAssertFalse(stored.hasSuffix(".PNG"))
        XCTAssertEqual(try Data(contentsOf: store.url(forImagePath: stored)), png)
    }

    func testSaveDataWithJPGExtensionCountsOneEachAndStoresLowercaseJPGName() throws {
        let storeDir = try makeTempDir("jpg-ext-store")
        defer { try? FileManager.default.removeItem(at: storeDir) }
        let store = ImageAttachmentStore(directory: storeDir)
        let jpeg = try makeJPEGData()
        let counter = AttachmentValidationCounter()

        let stored = try store.save(
            data: jpeg,
            preferredExtension: "JPG",
            inspectMetadata: counter.inspectMetadata,
            decode: counter.decode
        )
        XCTAssertEqual(counter.metadata, 1)
        XCTAssertEqual(counter.decodes, 1)
        XCTAssertTrue(stored.hasSuffix(".jpg"))
        XCTAssertFalse(stored.hasSuffix(".JPG"))
        XCTAssertFalse(stored.hasSuffix(".jpeg"))
        XCTAssertEqual(try Data(contentsOf: store.url(forImagePath: stored)), jpeg)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: storeDir.path).count, 1)
    }

    func testEmptyDataSaveInspectsMetadataOnceSkipsDecodeAndWritesNothing() throws {
        let storeDir = try makeTempDir("empty-data-store")
        defer { try? FileManager.default.removeItem(at: storeDir) }
        let store = ImageAttachmentStore(directory: storeDir)
        let counter = AttachmentValidationCounter()

        XCTAssertThrowsError(try store.save(
            data: Data(),
            inspectMetadata: counter.inspectMetadata,
            decode: counter.decode
        )) { error in
            XCTAssertEqual(
                error as? ImageAttachmentStore.StoreError,
                .unreadableImage("0 bytes")
            )
        }
        XCTAssertEqual(counter.metadata, 1)
        XCTAssertEqual(counter.decodes, 0)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: storeDir.path).isEmpty)
    }

    func testPrepareImageRejectsDirectoryWithoutMetadataOrDecode() throws {
        let sourceDir = try makeTempDir("dir-payload-src")
        defer { try? FileManager.default.removeItem(at: sourceDir) }
        let storeDir = try makeTempDir("dir-payload-store")
        defer { try? FileManager.default.removeItem(at: storeDir) }
        let store = ImageAttachmentStore(directory: storeDir)

        let folder = sourceDir.appendingPathComponent("not-a-file.png", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        XCTAssertEqual(folder.pathExtension.lowercased(), "png")

        let counter = AttachmentValidationCounter()
        XCTAssertThrowsError(try store.prepareImage(
            from: folder,
            inspectMetadata: counter.inspectMetadata,
            decode: counter.decode
        )) { error in
            XCTAssertEqual(
                error as? ImageAttachmentStore.StoreError,
                .unreadableImage(folder.path)
            )
        }
        XCTAssertEqual(counter.metadata, 0)
        XCTAssertEqual(counter.decodes, 0)

        let importCounter = AttachmentValidationCounter()
        XCTAssertThrowsError(try store.importImage(
            from: folder,
            inspectMetadata: importCounter.inspectMetadata,
            decode: importCounter.decode
        )) { error in
            XCTAssertEqual(
                error as? ImageAttachmentStore.StoreError,
                .unreadableImage(folder.path)
            )
        }
        XCTAssertEqual(importCounter.metadata, 0)
        XCTAssertEqual(importCounter.decodes, 0)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: storeDir.path).isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.path))
    }

    func testExactByteCapAcceptsAndCapPlusOneRefusesWithoutInspection() throws {
        let cap = ImageAttachmentStore.maxImportedImageBytes
        defer { ImageAttachmentStore.maxImportedImageBytes = cap }

        let sourceDir = try makeTempDir("exact-cap-src")
        defer { try? FileManager.default.removeItem(at: sourceDir) }
        let storeDir = try makeTempDir("exact-cap-store")
        defer { try? FileManager.default.removeItem(at: storeDir) }
        let store = ImageAttachmentStore(directory: storeDir)

        let png = try TestPNG.makePNGData()
        XCTAssertGreaterThan(png.count, 1)
        ImageAttachmentStore.maxImportedImageBytes = png.count

        let exactURL = sourceDir.appendingPathComponent("exact.png")
        try png.write(to: exactURL)

        let saveCounter = AttachmentValidationCounter()
        let saved = try store.save(
            data: png,
            inspectMetadata: saveCounter.inspectMetadata,
            decode: saveCounter.decode
        )
        XCTAssertEqual(saveCounter.metadata, 1)
        XCTAssertEqual(saveCounter.decodes, 1)
        XCTAssertEqual(try Data(contentsOf: store.url(forImagePath: saved)), png)

        let importCounter = AttachmentValidationCounter()
        let imported = try store.importImage(
            from: exactURL,
            inspectMetadata: importCounter.inspectMetadata,
            decode: importCounter.decode
        )
        XCTAssertEqual(importCounter.metadata, 1)
        XCTAssertEqual(importCounter.decodes, 1)
        XCTAssertEqual(try Data(contentsOf: store.url(forImagePath: imported)), png)

        let over = png + Data([0x00])
        XCTAssertEqual(over.count, ImageAttachmentStore.maxImportedImageBytes + 1)
        let overURL = sourceDir.appendingPathComponent("over.png")
        try over.write(to: overURL)
        let beforeRefusal = try FileManager.default.contentsOfDirectory(atPath: storeDir.path)

        let saveOver = AttachmentValidationCounter()
        XCTAssertThrowsError(try store.save(
            data: over,
            inspectMetadata: saveOver.inspectMetadata,
            decode: saveOver.decode
        )) { error in
            XCTAssertEqual(
                error as? ImageAttachmentStore.StoreError,
                .oversizedImage("\(over.count) bytes")
            )
        }
        XCTAssertEqual(saveOver.metadata, 0)
        XCTAssertEqual(saveOver.decodes, 0)

        let importOver = AttachmentValidationCounter()
        XCTAssertThrowsError(try store.importImage(
            from: overURL,
            inspectMetadata: importOver.inspectMetadata,
            decode: importOver.decode
        )) { error in
            XCTAssertEqual(
                error as? ImageAttachmentStore.StoreError,
                .oversizedImage(overURL.path)
            )
        }
        XCTAssertEqual(importOver.metadata, 0)
        XCTAssertEqual(importOver.decodes, 0)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: storeDir.path), beforeRefusal)
        XCTAssertEqual(try Data(contentsOf: store.url(forImagePath: saved)), png)
        XCTAssertEqual(try Data(contentsOf: store.url(forImagePath: imported)), png)
    }

    func testSecondSavePreparedDoesNotReinspectAndWritesIdenticalBytes() throws {
        let sourceDir = try makeTempDir("prepared-twice-src")
        defer { try? FileManager.default.removeItem(at: sourceDir) }
        let storeDir = try makeTempDir("prepared-twice-store")
        defer { try? FileManager.default.removeItem(at: storeDir) }
        let store = ImageAttachmentStore(directory: storeDir)

        let png = try TestPNG.makePNGData()
        let source = sourceDir.appendingPathComponent("tiny.png")
        try png.write(to: source)

        let counter = AttachmentValidationCounter()
        let prepared = try store.prepareImage(
            from: source,
            inspectMetadata: counter.inspectMetadata,
            decode: counter.decode
        )
        XCTAssertEqual(counter.metadata, 1)
        XCTAssertEqual(counter.decodes, 1)

        let first = try store.save(prepared: prepared)
        XCTAssertEqual(counter.metadata, 1)
        XCTAssertEqual(counter.decodes, 1)
        let second = try store.save(prepared: prepared)
        XCTAssertEqual(counter.metadata, 1)
        XCTAssertEqual(counter.decodes, 1)
        XCTAssertNotEqual(first, second)
        XCTAssertEqual(try Data(contentsOf: store.url(forImagePath: first)), prepared.data)
        XCTAssertEqual(try Data(contentsOf: store.url(forImagePath: second)), prepared.data)
        XCTAssertEqual(prepared.data, png)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: storeDir.path).count, 2)
    }

    func testConcurrentStoresDoNotCrossValidationCounts() throws {
        let iterations = 8
        XCTAssertLessThan(iterations, 16)

        let sourceDir = try makeTempDir("concurrent-src")
        defer { try? FileManager.default.removeItem(at: sourceDir) }
        let storeDirA = try makeTempDir("concurrent-a")
        defer { try? FileManager.default.removeItem(at: storeDirA) }
        let storeDirB = try makeTempDir("concurrent-b")
        defer { try? FileManager.default.removeItem(at: storeDirB) }

        let png = try TestPNG.makePNGData()
        let jpeg = try makeJPEGData()
        XCTAssertNotEqual(png, jpeg)
        let pngURL = sourceDir.appendingPathComponent("a.png")
        let jpegURL = sourceDir.appendingPathComponent("b.jpg")
        try png.write(to: pngURL)
        try jpeg.write(to: jpegURL)

        let storeA = ImageAttachmentStore(directory: storeDirA)
        let storeB = ImageAttachmentStore(directory: storeDirB)
        let counterA = AttachmentValidationCounter()
        let counterB = AttachmentValidationCounter()
        let namesA = LockedStrings()
        let namesB = LockedStrings()
        let errors = LockedStrings()

        let group = DispatchGroup()
        let queueA = DispatchQueue(label: "image-attachment-store-a")
        let queueB = DispatchQueue(label: "image-attachment-store-b")
        for _ in 0 ..< iterations {
            group.enter()
            queueA.async {
                defer { group.leave() }
                do {
                    let name = try storeA.importImage(
                        from: pngURL,
                        inspectMetadata: counterA.inspectMetadata,
                        decode: counterA.decode
                    )
                    namesA.append(name)
                } catch {
                    errors.append("A: \(error)")
                }
            }
            group.enter()
            queueB.async {
                defer { group.leave() }
                do {
                    let name = try storeB.importImage(
                        from: jpegURL,
                        inspectMetadata: counterB.inspectMetadata,
                        decode: counterB.decode
                    )
                    namesB.append(name)
                } catch {
                    errors.append("B: \(error)")
                }
            }
        }

        // Spins the main run loop so an AppKit decode hop cannot deadlock the group.
        let done = expectation(description: "concurrent imports finished")
        group.notify(queue: .main) {
            done.fulfill()
        }
        wait(for: [done], timeout: 60)

        XCTAssertEqual(errors.snapshot(), [])
        XCTAssertEqual(counterA.metadata, iterations)
        XCTAssertEqual(counterA.decodes, iterations)
        XCTAssertEqual(counterB.metadata, iterations)
        XCTAssertEqual(counterB.decodes, iterations)

        let storedA = namesA.snapshot()
        let storedB = namesB.snapshot()
        XCTAssertEqual(storedA.count, iterations)
        XCTAssertEqual(storedB.count, iterations)
        XCTAssertEqual(Set(storedA).count, iterations)
        XCTAssertEqual(Set(storedB).count, iterations)
        for name in storedA {
            XCTAssertEqual(try Data(contentsOf: storeA.url(forImagePath: name)), png)
        }
        for name in storedB {
            XCTAssertEqual(try Data(contentsOf: storeB.url(forImagePath: name)), jpeg)
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: storeDirA.path).count, iterations)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: storeDirB.path).count, iterations)
    }

    func testLoadImageRejectsFilesAboveByteCapAndLoadsValidImages() throws {
        let cap = ImageAttachmentStore.maxImportedImageBytes
        defer { ImageAttachmentStore.maxImportedImageBytes = cap }

        let storeDir = try makeTempDir("load-cap-store")
        defer { try? FileManager.default.removeItem(at: storeDir) }
        let legacyDir = try makeTempDir("load-cap-legacy")
        defer { try? FileManager.default.removeItem(at: legacyDir) }
        let store = ImageAttachmentStore(directory: storeDir)

        let png = try TestPNG.makePNGData()
        let storedURL = storeDir.appendingPathComponent("stored.png")
        try png.write(to: storedURL)
        let legacyURL = legacyDir.appendingPathComponent("legacy.png")
        try png.write(to: legacyURL)

        // Files at or under the cap load normally via relative name, legacy absolute path, and URL.
        ImageAttachmentStore.maxImportedImageBytes = png.count
        XCTAssertNotNil(store.loadImage(path: "stored.png"))
        XCTAssertNotNil(store.loadImage(path: legacyURL.path))
        XCTAssertNotNil(store.loadImage(at: storedURL))

        // Lowering the cap below the file size rejects loads before metadata inspection or decode.
        ImageAttachmentStore.maxImportedImageBytes = png.count - 1
        XCTAssertNil(store.loadImage(path: "stored.png"))
        XCTAssertNil(store.loadImage(path: legacyURL.path))
        XCTAssertNil(store.loadImage(at: storedURL))

        let counter = AttachmentValidationCounter()
        XCTAssertNil(ImageAttachmentStore.loadBoundedImage(
            at: storedURL,
            inspectMetadata: counter.inspectMetadata,
            decode: counter.decode
        ))
        XCTAssertEqual(counter.metadata, 0)
        XCTAssertEqual(counter.decodes, 0)
    }

    func testLoadImageRejectsPNGExceedingDimensionOrPixelLimitsBeforeDecode() throws {
        let originalPixelCap = ImageAttachmentStore.maxImportedImagePixels
        defer { ImageAttachmentStore.maxImportedImagePixels = originalPixelCap }

        let storeDir = try makeTempDir("load-dim-store")
        defer { try? FileManager.default.removeItem(at: storeDir) }
        let store = ImageAttachmentStore(directory: storeDir)

        let tooWideURL = storeDir.appendingPathComponent("too-wide.png")
        try makePNGData(
            claimingWidth: UInt32(ImageAttachmentStore.maxImportedImageDimension + 1),
            height: 1
        ).write(to: tooWideURL)

        XCTAssertNil(store.loadImage(path: "too-wide.png"))
        XCTAssertNil(store.loadImage(at: tooWideURL))
        let wideCounter = AttachmentValidationCounter()
        XCTAssertNil(ImageAttachmentStore.loadBoundedImage(
            at: tooWideURL,
            inspectMetadata: wideCounter.inspectMetadata,
            decode: wideCounter.decode
        ))
        XCTAssertEqual(wideCounter.metadata, 1)
        XCTAssertEqual(wideCounter.decodes, 0)

        let validURL = storeDir.appendingPathComponent("normal.png")
        try TestPNG.makePNGData().write(to: validURL)

        ImageAttachmentStore.maxImportedImagePixels = 15
        XCTAssertNil(store.loadImage(path: "normal.png"))
        XCTAssertNil(store.loadImage(at: validURL))
        let pixelCounter = AttachmentValidationCounter()
        XCTAssertNil(ImageAttachmentStore.loadBoundedImage(
            at: validURL,
            inspectMetadata: pixelCounter.inspectMetadata,
            decode: pixelCounter.decode
        ))
        XCTAssertEqual(pixelCounter.metadata, 1)
        XCTAssertEqual(pixelCounter.decodes, 0)

        ImageAttachmentStore.maxImportedImagePixels = originalPixelCap
        XCTAssertNotNil(store.loadImage(path: "normal.png"))
    }

    func testLoadImageRejectsMultiFrameTIFFExceedingFrameCountOrAggregatePixels() throws {
        let originalPixelCap = ImageAttachmentStore.maxImportedImagePixels
        defer { ImageAttachmentStore.maxImportedImagePixels = originalPixelCap }

        let storeDir = try makeTempDir("load-tiff-store")
        defer { try? FileManager.default.removeItem(at: storeDir) }
        let store = ImageAttachmentStore(directory: storeDir)

        let tooManyFrames = try makeMultiFrameTIFFData(
            frameSizes: Array(
                repeating: (width: 1, height: 1),
                count: ImageAttachmentStore.maxImportedImageFrameCount + 1
            )
        )
        let tooManyFramesURL = storeDir.appendingPathComponent("many-frames.tiff")
        try tooManyFrames.write(to: tooManyFramesURL)

        XCTAssertNil(store.loadImage(path: "many-frames.tiff"))
        let frameCounter = AttachmentValidationCounter()
        XCTAssertNil(ImageAttachmentStore.loadBoundedImage(
            at: tooManyFramesURL,
            inspectMetadata: frameCounter.inspectMetadata,
            decode: frameCounter.decode
        ))
        XCTAssertEqual(frameCounter.metadata, 1)
        XCTAssertEqual(frameCounter.decodes, 0)

        ImageAttachmentStore.maxImportedImagePixels = 16
        XCTAssertEqual(ImageAttachmentStore.maxImportedImageAggregatePixels, 32)

        let overAggregate = try makeMultiFrameTIFFData(frameSizes: [
            (width: 4, height: 4),
            (width: 4, height: 4),
            (width: 4, height: 4),
        ])
        let overAggregateURL = storeDir.appendingPathComponent("over-aggregate.tiff")
        try overAggregate.write(to: overAggregateURL)
        XCTAssertNil(store.loadImage(path: "over-aggregate.tiff"))
        let aggregateCounter = AttachmentValidationCounter()
        XCTAssertNil(ImageAttachmentStore.loadBoundedImage(
            at: overAggregateURL,
            inspectMetadata: aggregateCounter.inspectMetadata,
            decode: aggregateCounter.decode
        ))
        XCTAssertEqual(aggregateCounter.metadata, 1)
        XCTAssertEqual(aggregateCounter.decodes, 0)

        let inBudget = try makeMultiFrameTIFFData(frameSizes: [
            (width: 4, height: 4),
            (width: 4, height: 4),
        ])
        let inBudgetURL = storeDir.appendingPathComponent("in-budget.tiff")
        try inBudget.write(to: inBudgetURL)
        XCTAssertNotNil(store.loadImage(path: "in-budget.tiff"))
    }

    func testLoadImageRejectsSymlinksFIFOsAndDirectories() throws {
        let storeDir = try makeTempDir("load-special-store")
        defer { try? FileManager.default.removeItem(at: storeDir) }
        let externalDir = try makeTempDir("load-special-ext")
        defer { try? FileManager.default.removeItem(at: externalDir) }
        let store = ImageAttachmentStore(directory: storeDir)

        let validURL = externalDir.appendingPathComponent("valid.png")
        try TestPNG.makePNGData().write(to: validURL)

        let symlinkURL = storeDir.appendingPathComponent("link.png")
        try FileManager.default.createSymbolicLink(at: symlinkURL, withDestinationURL: validURL)
        XCTAssertNil(store.loadImage(path: "link.png"))
        XCTAssertNil(store.loadImage(at: symlinkURL))
        let symlinkCounter = AttachmentValidationCounter()
        XCTAssertNil(ImageAttachmentStore.loadBoundedImage(
            at: symlinkURL,
            inspectMetadata: symlinkCounter.inspectMetadata,
            decode: symlinkCounter.decode
        ))
        XCTAssertEqual(symlinkCounter.metadata, 0)
        XCTAssertEqual(symlinkCounter.decodes, 0)

        let fifoURL = storeDir.appendingPathComponent("pipe.png")
        let mkfifoResult = fifoURL.path.withCString { mkfifo($0, S_IRUSR | S_IWUSR) }
        XCTAssertEqual(mkfifoResult, 0, "mkfifo failed with errno \(errno)")
        XCTAssertNil(store.loadImage(path: "pipe.png"))
        XCTAssertNil(store.loadImage(at: fifoURL))
        let fifoCounter = AttachmentValidationCounter()
        XCTAssertNil(ImageAttachmentStore.loadBoundedImage(
            at: fifoURL,
            inspectMetadata: fifoCounter.inspectMetadata,
            decode: fifoCounter.decode
        ))
        XCTAssertEqual(fifoCounter.metadata, 0)
        XCTAssertEqual(fifoCounter.decodes, 0)

        let dirURL = storeDir.appendingPathComponent("folder.png", isDirectory: true)
        try FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)
        XCTAssertNil(store.loadImage(path: "folder.png"))
        XCTAssertNil(store.loadImage(at: dirURL))

        // Direct regular file via legacy absolute path still loads normally.
        XCTAssertNotNil(store.loadImage(path: validURL.path))
    }

    func testAdoptLibraryLocationReportsCopiedAndEvictedAndRequestsDownloads() throws {
        let sourceRoot = try makeTempDir("migrate-src")
        defer { try? FileManager.default.removeItem(at: sourceRoot) }
        let sourceImages = sourceRoot.appendingPathComponent("Images", isDirectory: true)
        try FileManager.default.createDirectory(at: sourceImages, withIntermediateDirectories: true)

        let png = try TestPNG.makePNGData()
        let materializedSource = sourceImages.appendingPathComponent("local.png")
        try png.write(to: materializedSource)
        try Data("evicted".utf8).write(to: sourceImages.appendingPathComponent(".cloud-only.png.icloud"))
        try Data("ignored".utf8).write(to: sourceImages.appendingPathComponent(".DS_Store"))

        let targetRoot = try makeTempDir("migrate-dst")
        defer { try? FileManager.default.removeItem(at: targetRoot) }
        let targetLibrary = targetRoot.appendingPathComponent("DevType-snippets.json")

        let requestedDownloads = LockedStrings()
        let store = ImageAttachmentStore.makeForTesting(
            directory: nil,
            startDownloadingUbiquitousItemAtURL: { url in
                requestedDownloads.append(url.standardizedFileURL.path)
            }
        )

        let result = store.adoptLibraryLocation(targetLibrary, migratingFrom: sourceImages)

        XCTAssertEqual(
            result,
            ImageAttachmentStore.ImageMigrationResult(
                copiedCount: 1,
                evictedCount: 1,
                failedCount: 0,
                directoryCreationError: nil
            )
        )
        XCTAssertTrue(result.hasWarnings)
        XCTAssertEqual(
            requestedDownloads.snapshot(),
            [sourceImages.appendingPathComponent("cloud-only.png").standardizedFileURL.path]
        )

        let targetImages = targetRoot.appendingPathComponent("Images", isDirectory: true)
        XCTAssertEqual(try Data(contentsOf: targetImages.appendingPathComponent("local.png")), png)
        XCTAssertTrue(FileManager.default.fileExists(atPath: materializedSource.path),
                      "migration must copy rather than move so the original folder stays intact")
        XCTAssertFalse(FileManager.default.fileExists(atPath: targetImages.appendingPathComponent(".DS_Store").path))
    }

    func testAdoptLibraryLocationReportsDirectoryCreationAndCopyFailures() throws {
        let sourceRoot = try makeTempDir("migrate-err-src")
        defer { try? FileManager.default.removeItem(at: sourceRoot) }
        let sourceImages = sourceRoot.appendingPathComponent("Images", isDirectory: true)
        try FileManager.default.createDirectory(at: sourceImages, withIntermediateDirectories: true)

        let png = try TestPNG.makePNGData()
        try png.write(to: sourceImages.appendingPathComponent("local.png"))
        try Data("evicted".utf8).write(to: sourceImages.appendingPathComponent(".evicted.png.icloud"))

        // Case 1: target Images path is occupied by a regular file so directory creation fails.
        let blockedRoot = try makeTempDir("migrate-err-dir")
        defer { try? FileManager.default.removeItem(at: blockedRoot) }
        try Data("not-a-directory".utf8).write(to: blockedRoot.appendingPathComponent("Images"))
        let blockedLibrary = blockedRoot.appendingPathComponent("DevType-snippets.json")

        let dirFailDownloads = LockedStrings()
        let dirFailStore = ImageAttachmentStore.makeForTesting(
            directory: nil,
            startDownloadingUbiquitousItemAtURL: { url in
                dirFailDownloads.append(url.lastPathComponent)
            }
        )
        let dirFailResult = dirFailStore.adoptLibraryLocation(blockedLibrary, migratingFrom: sourceImages)

        XCTAssertEqual(dirFailResult.copiedCount, 0)
        XCTAssertEqual(dirFailResult.evictedCount, 1)
        XCTAssertEqual(dirFailResult.failedCount, 1)
        XCTAssertNotNil(dirFailResult.directoryCreationError)
        XCTAssertTrue(dirFailResult.hasWarnings)
        XCTAssertEqual(dirFailDownloads.snapshot(), ["evicted.png"])

        // Case 2: target Images directory exists but is unwritable so copyItem fails.
        let readOnlyRoot = try makeTempDir("migrate-err-copy")
        let readOnlyImages = readOnlyRoot.appendingPathComponent("Images", isDirectory: true)
        try FileManager.default.createDirectory(at: readOnlyImages, withIntermediateDirectories: true)
        defer {
            try? FilePermissions.setPOSIX(readOnlyImages, 0o700)
            try? FileManager.default.removeItem(at: readOnlyRoot)
        }
        try FilePermissions.setPOSIX(readOnlyImages, 0o500)
        if FileManager.default.isWritableFile(atPath: readOnlyImages.path) {
            throw XCTSkip("this process can write to a mode-500 directory")
        }

        let copyFailDownloads = LockedStrings()
        let copyFailStore = ImageAttachmentStore.makeForTesting(
            directory: nil,
            startDownloadingUbiquitousItemAtURL: { url in
                copyFailDownloads.append(url.lastPathComponent)
            }
        )
        let copyFailLibrary = readOnlyRoot.appendingPathComponent("DevType-snippets.json")
        let copyFailResult = copyFailStore.adoptLibraryLocation(copyFailLibrary, migratingFrom: sourceImages)

        XCTAssertEqual(
            copyFailResult,
            ImageAttachmentStore.ImageMigrationResult(
                copiedCount: 0,
                evictedCount: 1,
                failedCount: 1,
                directoryCreationError: nil
            )
        )
        XCTAssertTrue(copyFailResult.hasWarnings)
        XCTAssertEqual(copyFailDownloads.snapshot(), ["evicted.png"])
    }

    func testLoadImageTriggersAsyncDownloadForEvictedPlaceholderAndKeepsSecurityChecks() throws {
        let cap = ImageAttachmentStore.maxImportedImageBytes
        defer { ImageAttachmentStore.maxImportedImageBytes = cap }

        let storeDir = try makeTempDir("load-icloud-store")
        defer { try? FileManager.default.removeItem(at: storeDir) }
        let externalDir = try makeTempDir("load-icloud-ext")
        defer { try? FileManager.default.removeItem(at: externalDir) }

        try Data("placeholder".utf8).write(to: storeDir.appendingPathComponent(".evicted.png.icloud"))

        let downloadExpectation = expectation(description: "evicted image download requested")
        let requestedDownloads = LockedStrings()
        let store = ImageAttachmentStore.makeForTesting(
            directory: storeDir,
            startDownloadingUbiquitousItemAtURL: { url in
                requestedDownloads.append(url.lastPathComponent)
                downloadExpectation.fulfill()
            }
        )

        XCTAssertNil(store.loadImage(path: "evicted.png"))
        wait(for: [downloadExpectation], timeout: 5.0)
        XCTAssertEqual(requestedDownloads.snapshot(), ["evicted.png"])

        // Symlinks, FIFOs, and oversized files must remain rejected without triggering downloads.
        let strictStore = ImageAttachmentStore.makeForTesting(
            directory: storeDir,
            startDownloadingUbiquitousItemAtURL: { url in
                XCTFail("Unexpected download request for \(url.lastPathComponent)")
            }
        )

        let png = try TestPNG.makePNGData()
        let externalValid = externalDir.appendingPathComponent("external.png")
        try png.write(to: externalValid)

        let symlinkURL = storeDir.appendingPathComponent("link.png")
        try FileManager.default.createSymbolicLink(at: symlinkURL, withDestinationURL: externalValid)
        XCTAssertNil(strictStore.loadImage(path: "link.png"))

        let fifoURL = storeDir.appendingPathComponent("pipe.png")
        let mkfifoResult = fifoURL.path.withCString { mkfifo($0, S_IRUSR | S_IWUSR) }
        XCTAssertEqual(mkfifoResult, 0, "mkfifo failed with errno \(errno)")
        XCTAssertNil(strictStore.loadImage(path: "pipe.png"))

        let oversizedURL = storeDir.appendingPathComponent("big.png")
        try png.write(to: oversizedURL)
        ImageAttachmentStore.maxImportedImageBytes = png.count - 1
        XCTAssertNil(strictStore.loadImage(path: "big.png"))
    }
}
