import AppKit
import Foundation
import XCTest
@testable import ExpanderEngine

final class RichTextAttachmentStoreTests: XCTestCase {

    private func makeTempDir(_ label: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-rtfd-\(label)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeTinyPNGData() throws -> Data {
        let image = NSImage(size: NSSize(width: 4, height: 4))
        image.lockFocus()
        NSColor.systemBlue.setFill()
        NSRect(x: 0, y: 0, width: 4, height: 4).fill()
        image.unlockFocus()
        let tiff = try XCTUnwrap(image.tiffRepresentation)
        let rep = try XCTUnwrap(NSBitmapImageRep(data: tiff))
        return try XCTUnwrap(rep.representation(using: .png, properties: [:]))
    }

    private func makeRichDocumentWithInlineImage(textBefore: String = "Hello ", textAfter: String = "!") throws -> NSAttributedString {
        let result = NSMutableAttributedString(
            string: textBefore,
            attributes: [.font: NSFont.boldSystemFont(ofSize: 14)]
        )
        let png = try makeTinyPNGData()
        let wrapper = FileWrapper(regularFileWithContents: png)
        wrapper.preferredFilename = "badge.png"
        let attachment = NSTextAttachment(fileWrapper: wrapper)
        attachment.image = NSImage(data: png)
        result.append(NSAttributedString(attachment: attachment))
        result.append(NSAttributedString(
            string: textAfter,
            attributes: [.font: NSFont.systemFont(ofSize: 14), .underlineStyle: NSUnderlineStyle.single.rawValue]
        ))
        return result
    }

    // MARK: - SnippetModel Codable & Secret Redaction

    func testSnippetModelRichTextBundlePathDefaultsAndRoundTrips() throws {
        let legacyJSON = """
        {
            "id": "\(UUID().uuidString)",
            "title": "Legacy",
            "triggerKeyword": ":legacy",
            "replacementText": "plain"
        }
        """.data(using: .utf8)!
        let decodedLegacy = try JSONDecoder().decode(SnippetModel.self, from: legacyJSON)
        XCTAssertEqual(decodedLegacy.richTextBundlePath, "")
        XCTAssertFalse(decodedLegacy.isRichTextSnippet)

        let rich = SnippetModel(
            title: "Rich",
            triggerKeyword: ":rich",
            replacementText: "Hello!",
            isPlainText: false,
            richTextBundlePath: "sample.rtfd"
        )
        XCTAssertTrue(rich.isRichTextSnippet)
        let encoded = try JSONEncoder().encode(rich)
        let decoded = try JSONDecoder().decode(SnippetModel.self, from: encoded)
        XCTAssertEqual(decoded.richTextBundlePath, "sample.rtfd")
        XCTAssertTrue(decoded.isRichTextSnippet)
    }

    func testSnippetModelSecretRedactsRichTextBundlePath() throws {
        let secret = SnippetModel(
            title: "Secret",
            triggerKeyword: ":sec",
            replacementText: "topsecret",
            isPlainText: false,
            richTextBundlePath: "leaked.rtfd",
            isSecret: true
        )
        XCTAssertEqual(secret.richTextBundlePath, "")
        XCTAssertFalse(secret.isRichTextSnippet)

        let rawSecretJSON = """
        {
            "id": "\(UUID().uuidString)",
            "title": "Secret",
            "triggerKeyword": ":sec",
            "replacementText": "",
            "isPlainText": false,
            "isSecret": true,
            "richTextBundlePath": "should-be-cleared.rtfd"
        }
        """.data(using: .utf8)!
        let decoded = try JSONDecoder().decode(SnippetModel.self, from: rawSecretJSON)
        XCTAssertEqual(decoded.richTextBundlePath, "")
        XCTAssertFalse(decoded.isRichTextSnippet)
    }

    // MARK: - RichTextAttachmentStore CRUD, Containment & Size Cap

    func testSaveLoadAndDeleteRTFDWithInlineImage() throws {
        let dir = try makeTempDir("crud")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = RichTextAttachmentStore(directory: dir)

        let original = try makeRichDocumentWithInlineImage(textBefore: "Hi ", textAfter: " team")
        let bundleName = try store.save(attributedString: original)
        XCTAssertTrue(bundleName.hasSuffix(".rtfd"))

        let loaded = try XCTUnwrap(store.loadAttributedString(path: bundleName))
        XCTAssertEqual(RichTextAttachmentStore.plainTextFallback(from: loaded), "Hi  team")

        var foundAttachment = false
        loaded.enumerateAttribute(.attachment, in: NSRange(location: 0, length: loaded.length)) { value, _, _ in
            if value is NSTextAttachment { foundAttachment = true }
        }
        XCTAssertTrue(foundAttachment)

        store.deleteBundle(path: bundleName)
        XCTAssertNil(store.loadAttributedString(path: bundleName))
    }

    func testStoreRejectsPathTraversalAndOversizedBundles() throws {
        let dir = try makeTempDir("guards")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = RichTextAttachmentStore(directory: dir)

        XCTAssertNil(store.resolvedURL(forBundlePath: "../escape.rtfd"))
        XCTAssertNil(store.resolvedURL(forBundlePath: "/etc/passwd.rtfd"))
        XCTAssertNil(store.resolvedURL(forBundlePath: "not-a-bundle.txt"))

        let previousLimit = RichTextAttachmentStore.maxRichTextBundleBytes
        RichTextAttachmentStore.maxRichTextBundleBytes = 64
        defer { RichTextAttachmentStore.maxRichTextBundleBytes = previousLimit }

        let large = NSAttributedString(string: String(repeating: "A", count: 500))
        XCTAssertThrowsError(try store.save(attributedString: large)) { error in
            guard case RichTextAttachmentStore.StoreError.oversizedBundle = error else {
                return XCTFail("Expected oversizedBundle, got \(error)")
            }
        }
    }

    func testCollectOrphansRemovesOnlyUnreferencedBundles() throws {
        let dir = try makeTempDir("orphans")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = RichTextAttachmentStore(directory: dir)

        let kept = try store.save(attributedString: NSAttributedString(string: "Keep"))
        let orphan = try store.save(attributedString: NSAttributedString(string: "Drop"))

        let removed = store.collectOrphans(referencedPaths: [kept], dryRun: false)
        XCTAssertEqual(removed, [orphan])
        XCTAssertNotNil(store.loadAttributedString(path: kept))
        XCTAssertNil(store.loadAttributedString(path: orphan))
    }

    // MARK: - MacroRenderer Attributed Expansion

    func testMacroRendererExpandsMacrosWhilePreservingInlineAttachmentsAndFormatting() throws {
        let doc = try makeRichDocumentWithInlineImage(textBefore: "Ref {{upper:ok}} ", textAfter: " {{clipboard}}")
        let result = MacroRenderer.expand(
            attributedContent: doc,
            clipboardText: "CLIP"
        )
        XCTAssertNil(result.failure)
        XCTAssertFalse(result.needsFillIn)
        XCTAssertEqual(result.plainText, "Ref OK  CLIP")

        var attachmentCount = 0
        result.attributedString.enumerateAttribute(
            .attachment,
            in: NSRange(location: 0, length: result.attributedString.length)
        ) { value, _, _ in
            if value is NSTextAttachment { attachmentCount += 1 }
        }
        XCTAssertEqual(attachmentCount, 1)
    }

    // MARK: - PasteboardBroker Multi-Representation Publication

    func testPasteboardBrokerBuildsRTFDRTFHTMLAndCleanString() throws {
        let doc = try makeRichDocumentWithInlineImage(textBefore: "Bold ", textAfter: " Done")
        let reps = try XCTUnwrap(PasteboardBroker.richTextRepresentations(from: doc))
        XCTAssertFalse(reps.rtfd.isEmpty)
        XCTAssertFalse(reps.rtf.isEmpty)
        XCTAssertFalse(reps.html.isEmpty)
        XCTAssertEqual(reps.plainText, "Bold  Done")
        XCTAssertFalse(reps.plainText.contains("\u{FFFC}"))
    }

    // MARK: - TEImporter & EspansoImporter Rich Payloads

    func testTEImporterPreservesRichTextPayloadInSidecarStore() throws {
        let teDir = try makeTempDir("te-rich")
        let richDir = try makeTempDir("te-store")
        defer {
            try? FileManager.default.removeItem(at: teDir)
            try? FileManager.default.removeItem(at: richDir)
        }
        let richStore = RichTextAttachmentStore(directory: richDir)
        let sourceDoc = NSAttributedString(
            string: "Formatted Greeting",
            attributes: [.font: NSFont.boldSystemFont(ofSize: 15)]
        )
        let rtfData = try sourceDoc.data(
            from: NSRange(location: 0, length: sourceDoc.length),
            documentAttributes: [.documentType: NSAttributedString.DocumentType.rtf]
        )

        let plist: [String: Any] = [
            "uuidString": UUID().uuidString,
            "name": "Rich Group",
            "snippetPlists": [
                [
                    "uuidString": UUID().uuidString,
                    "abbreviation": ";rich",
                    "plainText": "Formatted Greeting",
                    "rtfData": rtfData,
                    "label": "Rich",
                    "snippetType": 1,
                    "abbreviationMode": 0,
                ]
            ]
        ]
        let plistData = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try plistData.write(to: teDir.appendingPathComponent("group_1.xml"))

        let result = try TEImporter.importFolder(teDir, richTextStore: richStore)
        XCTAssertEqual(result.preservedRichTextCount, 1)
        XCTAssertEqual(result.richTextCount, 0)
        let snippet = try XCTUnwrap(result.groups.first?.snippets.first)
        XCTAssertFalse(snippet.isPlainText)
        XCTAssertTrue(snippet.richTextBundlePath.hasSuffix(".rtfd"))
        XCTAssertEqual(snippet.replacementText, "Formatted Greeting")
        XCTAssertNotNil(richStore.loadAttributedString(path: snippet.richTextBundlePath))
    }

    func testEspansoImporterPreservesHTMLAndMarkdownInSidecarStore() throws {
        let dir = try makeTempDir("espanso-rich")
        let imgDir = try makeTempDir("espanso-img")
        let richDir = try makeTempDir("espanso-rtfd")
        defer {
            try? FileManager.default.removeItem(at: dir)
            try? FileManager.default.removeItem(at: imgDir)
            try? FileManager.default.removeItem(at: richDir)
        }
        let yaml = """
        matches:
          - trigger: ":htmlsig"
            html: "<b>Hello</b> <i>World</i>"
          - trigger: ":mdsig"
            markdown: "**Bold** text"
        """
        let file = dir.appendingPathComponent("rich.yml")
        try yaml.write(to: file, atomically: true, encoding: .utf8)

        let imgStore = ImageAttachmentStore(directory: imgDir)
        let richStore = RichTextAttachmentStore(directory: richDir)
        let result = try EspansoImporter.importFrom(file, imageStore: imgStore, richTextStore: richStore)

        XCTAssertEqual(result.richTextCount, 2)
        let snippets = result.groups.flatMap(\.snippets)
        let byTrigger = Dictionary(uniqueKeysWithValues: snippets.map { ($0.triggerKeyword, $0) })

        let htmlSnippet = try XCTUnwrap(byTrigger[":htmlsig"])
        XCTAssertFalse(htmlSnippet.isPlainText)
        XCTAssertTrue(htmlSnippet.richTextBundlePath.hasSuffix(".rtfd"))
        XCTAssertNotNil(richStore.loadAttributedString(path: htmlSnippet.richTextBundlePath))

        let mdSnippet = try XCTUnwrap(byTrigger[":mdsig"])
        XCTAssertFalse(mdSnippet.isPlainText)
        XCTAssertTrue(mdSnippet.richTextBundlePath.hasSuffix(".rtfd"))
        XCTAssertEqual(mdSnippet.replacementText, "Bold text")
        XCTAssertNotNil(richStore.loadAttributedString(path: mdSnippet.richTextBundlePath))
    }

    // MARK: - CSV Export Plain-Text Guardrail

    func testCSVExportStripsAttachmentObjectReplacementCharacters() {
        let snippet = SnippetModel(
            title: "Rich",
            triggerKeyword: ":rich",
            replacementText: "Before \u{FFFC} After",
            isPlainText: false,
            richTextBundlePath: "bundle.rtfd"
        )
        let group = SnippetGroup(name: "General", snippets: [snippet])
        let csv = SnippetExporter.csv(from: [group])
        XCTAssertTrue(csv.contains("Before  After"))
        XCTAssertFalse(csv.contains("\u{FFFC}"))
        XCTAssertFalse(csv.contains("bundle.rtfd"))
    }
}
