import AppKit
import ExpanderEngine
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import DevTypeAppCore

@MainActor
final class SnippetEditorComposerToolbarTests: XCTestCase {

    private var loc: LocalizationManager {
        let manager = LocalizationManager()
        manager.language = .en
        return manager
    }

    private var guideWasDismissed = false

    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
        guideWasDismissed = SnippetEditorGuideView.isDismissed
        SnippetEditorGuideView.isDismissed = true
        ThemeEngine.shared.resetSimulation()
    }

    override func tearDown() {
        ThemeEngine.shared.resetSimulation()
        SnippetEditorGuideView.isDismissed = guideWasDismissed
        super.tearDown()
    }

    // MARK: - Helpers

    private func makeController(
        existing: SnippetModel? = nil,
        loc: LocalizationManager? = nil,
        announcement: @escaping (String) -> Void = { _ in },
        persist: @escaping (SnippetModel, UUID?) -> SnippetEditorPersistenceReceipt = { _, _ in
            .refused(.failed("test host"))
        }
    ) -> (FormKeyablePanel, SnippetEditorController) {
        let resolvedLoc = loc ?? self.loc
        let groups = [SnippetGroup(name: "General")]
        let panel = FormKeyablePanel(
            contentRect: NSRect(x: 0, y: 0, width: SnippetEditorSheet.panelWidth, height: SnippetEditorSheet.panelHeight),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        panel.isReleasedWhenClosed = false
        let controller = SnippetEditorController(
            existing: existing,
            draft: nil,
            groups: groups,
            currentGroupID: groups.first?.id,
            loc: resolvedLoc,
            announcement: announcement,
            persist: persist,
            onDismiss: {}
        )
        panel.contentView = controller.view
        panel.dtLockContentSize(NSSize(width: SnippetEditorSheet.panelWidth, height: SnippetEditorSheet.panelHeight))
        controller.rebuildKeyViewLoop(in: panel)
        panel.contentView?.layoutSubtreeIfNeeded()
        panel.layoutIfNeeded()
        return (panel, controller)
    }

    private func makePNGData(width: Int = 8, height: Int = 8) throws -> Data {
        let rep = try XCTUnwrap(
            NSBitmapImageRep(
                bitmapDataPlanes: nil,
                pixelsWide: width,
                pixelsHigh: height,
                bitsPerSample: 8,
                samplesPerPixel: 4,
                hasAlpha: true,
                isPlanar: false,
                colorSpaceName: .deviceRGB,
                bytesPerRow: 0,
                bitsPerPixel: 0
            )
        )
        rep.setColor(.systemRed, atX: 0, y: 0)
        return try XCTUnwrap(rep.representation(using: .png, properties: [:]))
    }

    private func makeTempDir(_ label: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-toolbar-\(label)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: url)
        }
        return url
    }

    // MARK: - Toolbar Roles, Native Controls & Theme Scaling

    func testBothComposerToolbarsExposeToolbarRoleLabelsAndScaleWithThemeSnapshot() throws {
        // The size lock stops at the screen's edge, so give it room for the full 1.5x sheet.
        WindowContentSizeLock.visibleFrameOverride = NSRect(x: 0, y: 0, width: 1_440, height: 1_200)
        defer { WindowContentSizeLock.visibleFrameOverride = nil }
        let loc = self.loc
        let (panel, controller) = makeController(loc: loc)
        defer { panel.close() }

        let richBar = try XCTUnwrap(controller.richTextBar)
        let mdBar = try XCTUnwrap(controller.markdownBar)

        XCTAssertEqual(richBar.accessibilityRole(), .toolbar)
        XCTAssertEqual(richBar.accessibilityLabel(), loc.s("ax.editor.richtext.toolbar"))
        XCTAssertEqual(mdBar.accessibilityRole(), .toolbar)
        XCTAssertEqual(mdBar.accessibilityLabel(), loc.s("ax.editor.markdown.toolbar"))

        // Switch to Rich Text mode and verify toolbar expands and scales to 1.5x within fixed 520x690 frame.
        controller.chipTapped(controller.richTextChip)
        XCTAssertFalse(richBar.isHidden)
        XCTAssertEqual(richBar.heightConstraint.constant, 28, accuracy: 0.5)

        let styleControl = try XCTUnwrap(controller.richTextStyleControl)
        XCTAssertEqual(styleControl.trackingMode, .selectAny)
        XCTAssertEqual(styleControl.segmentCount, 3)
        XCTAssertEqual(styleControl.accessibilityLabel(), loc.s("ax.editor.richtext.styleGroup"))
        XCTAssertEqual(styleControl.toolTip(forSegment: RichTextStyleSegment.bold.rawValue), loc.s("editor.richtext.bold"))
        XCTAssertEqual(styleControl.toolTip(forSegment: RichTextStyleSegment.italic.rawValue), loc.s("editor.richtext.italic"))
        XCTAssertEqual(styleControl.toolTip(forSegment: RichTextStyleSegment.underline.rawValue), loc.s("editor.richtext.underline"))
        XCTAssertEqual(
            styleControl.image(forSegment: RichTextStyleSegment.bold.rawValue)?.accessibilityDescription,
            loc.s("editor.richtext.bold")
        )
        XCTAssertEqual(
            styleControl.image(forSegment: RichTextStyleSegment.italic.rawValue)?.accessibilityDescription,
            loc.s("editor.richtext.italic")
        )
        XCTAssertEqual(
            styleControl.image(forSegment: RichTextStyleSegment.underline.rawValue)?.accessibilityDescription,
            loc.s("editor.richtext.underline")
        )

        XCTAssertEqual(controller.richTextFormatButtons.count, 4)
        XCTAssertEqual(controller.markdownFormatButtons.count, 5)
        let firstRichButton = try XCTUnwrap(controller.richTextFormatButtons.first as? ComposerToolbarButton)
        let baseSymbolSize = firstRichButton.appliedSymbolPointSize
        let baseIntrinsic = firstRichButton.intrinsicContentSize

        // The sheet is clamped to the screen and scrolls, so give it one with room for 1.5×.
        WindowContentSizeLock.visibleFrameOverride = NSRect(x: 0, y: 0, width: 2_560, height: 1_600)
        defer { WindowContentSizeLock.visibleFrameOverride = nil }
        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(textScale: 1.5, increaseContrast: true))
        panel.contentView?.layoutSubtreeIfNeeded()
        panel.layoutIfNeeded()

        XCTAssertGreaterThan(richBar.heightConstraint.constant, 28)
        XCTAssertGreaterThan(firstRichButton.appliedSymbolPointSize, baseSymbolSize)
        XCTAssertGreaterThan(firstRichButton.intrinsicContentSize.width, baseIntrinsic.width)
        // The sheet's content-size lock scales with text size (`dtLockContentSize`).
        XCTAssertEqual(panel.frame.width, SnippetEditorSheet.panelWidth * 1.5, accuracy: 0.5)
        XCTAssertEqual(panel.frame.height, SnippetEditorSheet.panelHeight * 1.5, accuracy: 0.5)
    }

    // MARK: - Segmented Control Sync & VoiceOver Announcements

    func testRichTextStyleControlSyncsWithCaretSelectionAndPostsAnnouncements() throws {
        let loc = self.loc
        var announcements: [String] = []
        let (panel, controller) = makeController(loc: loc, announcement: { announcements.append($0) })
        defer { panel.close() }

        controller.chipTapped(controller.richTextChip)
        let styleControl = try XCTUnwrap(controller.richTextStyleControl)

        // Initially no styles active.
        XCTAssertFalse(styleControl.isSelected(forSegment: RichTextStyleSegment.bold.rawValue))
        XCTAssertFalse(styleControl.isSelected(forSegment: RichTextStyleSegment.italic.rawValue))
        XCTAssertFalse(styleControl.isSelected(forSegment: RichTextStyleSegment.underline.rawValue))

        // Populate text with mixed styling: "Bold" (0..<4) and "Plain" (5..<10).
        let baseFont = DevTypeTheme.font(.body)
        let boldFont = NSFontManager.shared.convert(baseFont, toHaveTrait: .boldFontMask)
        let mixed = NSMutableAttributedString(string: "Bold Plain", attributes: [.font: baseFont])
        mixed.addAttributes(
            [.font: boldFont, .underlineStyle: NSUnderlineStyle.single.rawValue],
            range: NSRange(location: 0, length: 4)
        )
        controller.applyLoadedRTFDDocument(mixed)

        // Move selection onto "Bold" -> Bold and Underline segments select automatically.
        controller.replacementView.setSelectedRange(NSRange(location: 0, length: 4))
        controller.textViewDidChangeSelection(Notification(name: NSTextView.didChangeSelectionNotification, object: controller.replacementView))
        XCTAssertTrue(styleControl.isSelected(forSegment: RichTextStyleSegment.bold.rawValue))
        XCTAssertFalse(styleControl.isSelected(forSegment: RichTextStyleSegment.italic.rawValue))
        XCTAssertTrue(styleControl.isSelected(forSegment: RichTextStyleSegment.underline.rawValue))

        // Move selection onto "Plain" -> segments deselect automatically.
        controller.replacementView.setSelectedRange(NSRange(location: 5, length: 5))
        controller.textViewDidChangeSelection(Notification(name: NSTextView.didChangeSelectionNotification, object: controller.replacementView))
        XCTAssertFalse(styleControl.isSelected(forSegment: RichTextStyleSegment.bold.rawValue))
        XCTAssertFalse(styleControl.isSelected(forSegment: RichTextStyleSegment.italic.rawValue))
        XCTAssertFalse(styleControl.isSelected(forSegment: RichTextStyleSegment.underline.rawValue))

        // Toggle Italic via segmented control action -> updates segment and announces.
        announcements.removeAll()
        styleControl.selectedSegment = RichTextStyleSegment.italic.rawValue
        controller.richTextStyleSegmentChanged(styleControl)
        XCTAssertTrue(styleControl.isSelected(forSegment: RichTextStyleSegment.italic.rawValue))
        XCTAssertTrue(announcements.contains(loc.s("ax.announce.editor.richtext.styleOn", loc.s("editor.richtext.italic"))))

        // Toggle Italic off -> updates segment and announces off.
        controller.applyRichTextItalic(nil)
        XCTAssertFalse(styleControl.isSelected(forSegment: RichTextStyleSegment.italic.rawValue))
        XCTAssertTrue(announcements.contains(loc.s("ax.announce.editor.richtext.styleOff", loc.s("editor.richtext.italic"))))

        // Toggle font size -> announces updated point size.
        announcements.removeAll()
        controller.applyRichTextLargerFont(nil)
        XCTAssertFalse(announcements.isEmpty)
    }

    // MARK: - Inline Image Alt Text Accessory & Persistence

    func testAltTextAccessoryPreFillsFromFilenameAndPreservesManualEdit() {
        let loc = self.loc
        let accessory = InlineImageAltTextAccessoryController(loc: loc)

        let url1 = URL(fileURLWithPath: "/tmp/system_architecture-diagram.png")
        accessory.updateSuggestedAltText(for: url1)
        XCTAssertEqual(accessory.altText, "system architecture diagram")

        // Manual user edit must not be overwritten when selection changes.
        accessory.altTextField.stringValue = "Custom diagram of sync pipeline"
        accessory.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: accessory.altTextField))
        accessory.updateSuggestedAltText(for: URL(fileURLWithPath: "/tmp/other_image.png"))
        XCTAssertEqual(accessory.altText, "Custom diagram of sync pipeline")
    }

    func testInlineImageAltTextPersistsAcrossRTFDRoundTripAndFallsBackWhenBlank() throws {
        let loc = self.loc
        let (panel, controller) = makeController(loc: loc)
        defer { panel.close() }

        controller.chipTapped(controller.richTextChip)
        let png = try makePNGData()

        // 1. Custom alt text is assigned onto attachment.image.accessibilityDescription.
        XCTAssertTrue(
            controller.embedValidatedImageData(
                png,
                filename: "IMG_4021.png",
                altText: "Release architecture diagram",
                replacing: NSRange(location: 0, length: 0)
            )
        )
        // 2. Blank alt text (e.g. paste/drop) receives a localized non-empty filename fallback.
        XCTAssertTrue(
            controller.embedValidatedImageData(
                try makePNGData(width: 9, height: 7),
                filename: "team_photo.png",
                altText: nil,
                replacing: NSRange(location: controller.replacementView.attributedString().length, length: 0)
            )
        )

        let snapshot = controller.currentRTFDDocumentSnapshot()
        let storeDir = try makeTempDir("alt-roundtrip")
        let store = RichTextDocumentStore(directory: storeDir)
        let savedPath = try store.save(attributedString: snapshot)
        let reloaded = try XCTUnwrap(store.loadAttributedString(path: savedPath))

        controller.applyLoadedRTFDDocument(reloaded)

        var descriptions: [String] = []
        let loadedAttr = controller.replacementView.attributedString()
        loadedAttr.enumerateAttribute(
            .attachment,
            in: NSRange(location: 0, length: loadedAttr.length),
            options: []
        ) { value, _, _ in
            if let attachment = value as? NSTextAttachment,
               let desc = attachment.image?.accessibilityDescription {
                descriptions.append(desc)
            }
        }

        XCTAssertEqual(descriptions.count, 2)
        XCTAssertEqual(descriptions[0], "Release architecture diagram")
        XCTAssertEqual(descriptions[1], loc.s("ax.editor.richtext.imageFallback", "team photo"))
    }

    /// Inline images must be stored as the bytes the user inserted: not re-encoded on insert,
    /// save, reload or a later save.
    func testInlineImagesKeepTheirBytesExtensionAndAltTextThroughSaveAndReload() throws {
        let loc = self.loc
        let (panel, controller) = makeController(loc: loc)
        defer { panel.close() }
        controller.chipTapped(controller.richTextChip)

        let inserted: [(name: String, data: Data, alt: String)] = [
            ("photo.jpg", try makeImageData(.jpeg), "A photo"),
            ("diagram.png", try makeImageData(.png), "A diagram"),
            ("spinner.gif", try makeImageData(.gif, frames: 3), "A spinner")
        ]
        for image in inserted {
            XCTAssertTrue(
                controller.embedValidatedImageData(
                    image.data,
                    filename: image.name,
                    altText: image.alt,
                    replacing: NSRange(location: controller.replacementView.attributedString().length, length: 0)
                )
            )
        }

        let store = RichTextDocumentStore(directory: try makeTempDir("bytes-roundtrip"))
        var document = controller.currentRTFDDocumentSnapshot()
        for pass in 1...3 {
            let path = try store.save(attributedString: document)
            let entries = try store.exportEntries(forRTFDPath: path)
            for image in inserted {
                XCTAssertEqual(entries[image.name], image.data, "save \(pass) changed \(image.name): \(entries.keys.sorted())")
            }
            controller.applyLoadedRTFDDocument(try XCTUnwrap(store.loadAttributedString(path: path)))
            document = controller.currentRTFDDocumentSnapshot()
            XCTAssertEqual(altTexts(in: document), inserted.map(\.alt), "alt text after reload \(pass)")
        }
    }

    /// An RTFD payload copied from another app carries no alt text; adding the fallback
    /// description must not re-encode its image.
    func testPastedRTFDImageKeepsItsBytes() throws {
        let (panel, controller) = makeController(loc: loc)
        defer { panel.close() }
        controller.chipTapped(controller.richTextChip)

        let jpeg = try makeImageData(.jpeg)
        let wrapper = FileWrapper(regularFileWithContents: jpeg)
        wrapper.preferredFilename = "pasted.jpg"
        let source = NSAttributedString(attachment: NSTextAttachment(fileWrapper: wrapper))
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        pasteboard.declareTypes([.rtfd], owner: nil)
        pasteboard.setData(
            try XCTUnwrap(source.rtfd(from: NSRange(location: 0, length: source.length), documentAttributes: [:])),
            forType: .rtfd
        )
        XCTAssertTrue(controller.handleRichTextPaste(from: pasteboard, at: NSRange(location: 0, length: 0)))

        let store = RichTextDocumentStore(directory: try makeTempDir("paste-bytes"))
        let path = try store.save(attributedString: controller.currentRTFDDocumentSnapshot())
        XCTAssertEqual(try store.exportEntries(forRTFDPath: path)["pasted.jpg"], jpeg)
    }

    private func makeImageData(_ type: UTType, frames: Int = 1) throws -> Data {
        let output = NSMutableData()
        let destination = try XCTUnwrap(
            CGImageDestinationCreateWithData(output, type.identifier as CFString, frames, nil)
        )
        let context = try XCTUnwrap(
            CGContext(
                data: nil, width: 16, height: 16, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )
        )
        // Metadata that a re-encode would drop.
        let properties = [kCGImagePropertyPNGDictionary: [kCGImagePropertyPNGDescription: "original"]] as CFDictionary
        for frame in 0..<frames {
            context.setFillColor(CGColor(red: CGFloat(frame + 1) / CGFloat(frames + 1), green: 0.3, blue: 0.5, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: 16, height: 16))
            CGImageDestinationAddImage(destination, try XCTUnwrap(context.makeImage()), properties)
        }
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return output as Data
    }

    private func altTexts(in document: NSAttributedString) -> [String] {
        var result: [String] = []
        document.enumerateAttribute(.attachment, in: NSRange(location: 0, length: document.length)) { value, _, _ in
            if let description = (value as? NSTextAttachment)?.image?.accessibilityDescription {
                result.append(description)
            }
        }
        return result
    }

    // MARK: - Save-Lock & Key-View Loop

    func testSaveLockDisablesRichTextChipAndAllNativeToolbarControlsAndRestoresOnFailure() throws {
        let loc = self.loc
        let (panel, controller) = makeController(loc: loc)
        defer { panel.close() }

        // Enable Rich Text mode and verify segmented control + buttons enter the key-view loop.
        controller.chipTapped(controller.richTextChip)
        let styleControl = try XCTUnwrap(controller.richTextStyleControl)
        XCTAssertTrue(controller.activeKeyViews.contains(where: { $0 === styleControl }))
        for button in controller.richTextFormatButtons {
            XCTAssertTrue(controller.activeKeyViews.contains(where: { $0 === button }))
        }

        // Enter saving state via reducer -> all toolbar controls and richTextChip must be disabled.
        controller.dispatch(.triggerEvaluated(.valid))
        controller.dispatch(
            .submitAttempted(
                triggerValidation: .valid,
                hasImage: false,
                replacement: "Hello",
                aiTransformKind: nil
            )
        )
        XCTAssertTrue(controller.isSaving)
        XCTAssertFalse(controller.richTextChip.isEnabled)
        XCTAssertFalse(styleControl.isEnabled)
        for button in controller.richTextFormatButtons {
            XCTAssertFalse(button.isEnabled)
        }
        for button in controller.markdownFormatButtons {
            XCTAssertFalse(button.isEnabled)
        }

        // Save failure restores all controls.
        controller.dispatch(.saveFailed("Disk error"))
        XCTAssertFalse(controller.isSaving)
        XCTAssertTrue(controller.richTextChip.isEnabled)
        XCTAssertTrue(styleControl.isEnabled)
        for button in controller.richTextFormatButtons {
            XCTAssertTrue(button.isEnabled)
        }
        for button in controller.markdownFormatButtons {
            XCTAssertTrue(button.isEnabled)
        }
    }
}
