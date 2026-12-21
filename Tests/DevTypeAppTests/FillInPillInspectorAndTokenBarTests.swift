import AppKit
import ExpanderEngine
import XCTest
@testable import DevTypeAppCore

@MainActor
final class FillInPillInspectorAndTokenBarTests: XCTestCase {

    private var loc: LocalizationManager { .shared }
    private var guideWasDismissed = false

    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
        guideWasDismissed = SnippetEditorGuideView.isDismissed
        SnippetEditorGuideView.isDismissed = true
    }

    override func tearDown() {
        SnippetEditorGuideView.isDismissed = guideWasDismissed
        DevTypeAccessibility.reduceMotionOverride = nil
        DevTypeAccessibility.increaseContrastOverride = nil
        ThemeEngine.shared.resetSimulation()
        super.tearDown()
    }

    // MARK: - Helpers

    private func makeEditorHost(
        replacement: String = ""
    ) -> (FormKeyablePanel, SnippetEditorController) {
        let group = SnippetGroup(name: "General")
        let existing = replacement.isEmpty
            ? nil
            : SnippetModel(
                title: "Greeting",
                triggerKeyword: ":hi",
                replacementText: replacement
            )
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
            groups: [group],
            currentGroupID: group.id,
            loc: loc,
            persist: { _, _ in .refused(.failed("test host")) },
            onDismiss: {}
        )
        panel.contentView = controller.view
        panel.dtLockContentSize(NSSize(width: SnippetEditorSheet.panelWidth, height: SnippetEditorSheet.panelHeight))
        controller.rebuildKeyViewLoop(in: panel)
        panel.contentView?.layoutSubtreeIfNeeded()
        panel.layoutIfNeeded()
        return (panel, controller)
    }

    // MARK: - Token Bar Synchronization & Accessibility

    func testTokenBarHidesWhenEmptyAndSyncsOnEditPasteAndUndoRedo() throws {
        let (panel, controller) = makeEditorHost(replacement: "Plain body without macros")
        defer {
            controller.dismissPillInspector()
            panel.close()
        }

        XCTAssertTrue(controller.fillInTokenBarContainer.isHidden)
        XCTAssertTrue(controller.fillInTokenButtons.isEmpty)
        XCTAssertNil(controller.fillInTokenBarRow)

        let textMacro = FillInBuilder.fillText(name: "Customer Full Legal Name For Contract", defaultValue: "Ada")
        let partMacro = try FillInBuilder.fillPart(name: "Signature", includeByDefault: true, content: "Best regards")
        let inserted = "Hello \(textMacro)\n\(partMacro)"

        let tv = controller.replacementView
        let fullRange = NSRange(location: 0, length: (tv.string as NSString).length)
        XCTAssertTrue(tv.shouldChangeText(in: fullRange, replacementString: inserted))
        tv.textStorage?.replaceCharacters(in: fullRange, with: inserted)
        tv.didChangeText()

        XCTAssertFalse(controller.fillInTokenBarContainer.isHidden)
        XCTAssertNotNil(controller.fillInTokenBarRow)
        XCTAssertEqual(controller.fillInTokenButtons.count, 2)

        // Accessibility label and hint must include the untruncated field name and fill-in type.
        let firstButton = controller.fillInTokenButtons[0]
        let firstLabel = try XCTUnwrap(firstButton.accessibilityLabel())
        let firstHint = try XCTUnwrap(firstButton.accessibilityHelp())
        XCTAssertTrue(firstLabel.contains("Customer Full Legal Name For Contract"))
        XCTAssertTrue(firstLabel.contains(loc.s("fillin.inspector.text")))
        XCTAssertTrue(firstHint.contains("Customer Full Legal Name For Contract"))
        XCTAssertTrue(firstHint.contains(loc.s("fillin.inspector.text")))

        // Token buttons must be present in the editor's key-view loop.
        XCTAssertTrue(controller.keyViewLoopCoordinator.activeViews.contains(where: { $0 === firstButton }))

        // Undo removes the macros and collapses the token bar; Redo restores them.
        let undoManager = try XCTUnwrap(tv.undoManager)
        XCTAssertTrue(undoManager.canUndo)
        undoManager.undo()
        XCTAssertTrue(controller.fillInTokenBarContainer.isHidden)
        XCTAssertTrue(controller.fillInTokenButtons.isEmpty)

        XCTAssertTrue(undoManager.canRedo)
        undoManager.redo()
        XCTAssertFalse(controller.fillInTokenBarContainer.isHidden)
        XCTAssertEqual(controller.fillInTokenButtons.count, 2)
    }

    // MARK: - Modal Sub-Sheet Presentation & Focus Restoration

    func testTokenButtonOpensModalSubSheetRespectsReduceMotionAndRestoresFocusOnEscapeAndApply() throws {
        DevTypeAccessibility.reduceMotionOverride = true
        let macro = FillInBuilder.fillText(name: "Recipient", defaultValue: "Sam")
        let (panel, controller) = makeEditorHost(replacement: "Hi \(macro)!")
        defer {
            controller.dismissPillInspector()
            panel.close()
        }

        let tokenButton = try XCTUnwrap(controller.fillInTokenButtons.first)
        XCTAssertTrue(panel.makeFirstResponder(tokenButton))

        controller.fillInTokenButtonTapped(tokenButton)
        XCTAssertTrue(controller.isPillInspectorOpen)

        let inspectorPanel = try XCTUnwrap(
            NSApp.windows.compactMap { $0 as? FillInPillInspectorKeyablePanel }.first
        )
        XCTAssertEqual(inspectorPanel.animationBehavior, .none)

        // Cancel via Escape returns focus to the triggering token button.
        inspectorPanel.cancelOperation(nil)
        XCTAssertFalse(controller.isPillInspectorOpen)
        XCTAssertTrue(panel.firstResponder === tokenButton)

        // Re-open, edit field name, and Apply -> updates text and token bar and restores focus.
        controller.fillInTokenButtonTapped(tokenButton)
        XCTAssertTrue(controller.isPillInspectorOpen)
        let reopenedPanel = try XCTUnwrap(
            NSApp.windows.compactMap { $0 as? FillInPillInspectorKeyablePanel }.first
        )
        let inspectorController = try XCTUnwrap(reopenedPanel.contentViewController as? FillInPillInspectorController)
        inspectorController.nameField.stringValue = "Client"
        inspectorController.defaultField.stringValue = "Taylor"
        XCTAssertTrue(inspectorController.applyChanges())

        XCTAssertFalse(controller.isPillInspectorOpen)
        XCTAssertEqual(controller.replacementView.string, "Hi \(FillInBuilder.fillText(name: "Client", defaultValue: "Taylor"))!")
        XCTAssertEqual(controller.fillInTokenButtons.count, 1)
        XCTAssertEqual(controller.fillInTokenButtons[0].title, "Client")
        XCTAssertTrue(panel.firstResponder === controller.fillInTokenButtons[0])
    }

    // MARK: - Inspector Keyboard Navigation & Live Validation Announcements

    func testFillInPillInspectorTabsPastMultilineTextViewAndAnnouncesInvalidPartContent() {
        var announcedMessages: [String] = []
        let coordinator = VoiceOverAnnouncementCoordinator(
            coalesceInterval: 0,
            post: { message, _, _ in announcedMessages.append(message) },
            schedule: { _, block in
                block()
                return {}
            }
        )
        var didCancel = false
        let inspector = FillInPillInspectorController(
            token: .fillPart(name: "Footer", defaultOn: true, content: "Safe content"),
            loc: loc,
            announcementCoordinator: coordinator,
            onApply: { _ in },
            onCancel: { didCancel = true }
        )

        let panel = FillInPillInspectorKeyablePanel(
            contentRect: NSRect(x: 0, y: 0, width: FillInPillInspectorController.baseWidth, height: 280),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        panel.isReleasedWhenClosed = false
        panel.contentView = inspector.view
        inspector.rebuildKeyViewLoop(in: panel)
        defer { panel.close() }

        XCTAssertTrue(panel.initialFirstResponder === inspector.nameField)
        XCTAssertEqual(inspector.applyButton?.isEnabled, true)

        // Tab in multilineTextView must advance focus out of the text view instead of inserting a tab.
        XCTAssertTrue(panel.makeFirstResponder(inspector.multilineTextView))
        let handledTab = inspector.textView(
            inspector.multilineTextView,
            doCommandBy: #selector(NSResponder.insertTab(_:))
        )
        XCTAssertTrue(handledTab)
        XCTAssertEqual(inspector.multilineTextView.string, "Safe content")
        XCTAssertTrue(inspector.multilineTextView.nextKeyView === inspector.cancelButton)
        // Buttons take key focus only when macOS "Keyboard navigation" is on; otherwise AppKit
        // skips both footer buttons and wraps to the name field.
        if NSApp.isFullKeyboardAccessEnabled {
            XCTAssertTrue(panel.firstResponder === inspector.cancelButton)
        } else {
            XCTAssertNotNil(inspector.nameField.currentEditor())
            XCTAssertTrue(panel.firstResponder === inspector.nameField.currentEditor())
        }

        // Invalid %fillpart content disables Apply and posts a VoiceOver announcement.
        inspector.multilineTextView.string = "Broken %fillpartend% token"
        inspector.textDidChange(Notification(name: NSText.didChangeNotification, object: inspector.multilineTextView))

        XCTAssertEqual(inspector.applyButton?.isEnabled, false)
        XCTAssertFalse(inspector.validationLabel.isHidden)
        XCTAssertEqual(announcedMessages, [loc.s("fillin.inspector.invalidPartContent")])

        // Escape inside multilineTextView cancels the inspector cleanly.
        let handledEscape = inspector.textView(
            inspector.multilineTextView,
            doCommandBy: #selector(NSResponder.cancelOperation(_:))
        )
        XCTAssertTrue(handledEscape)
        XCTAssertTrue(didCancel)
    }

    // MARK: - ThemeEngine Scaling & IconBadgeView Accessibility

    func testFillInPillAttachmentCellAndEditorTextViewScaleWithThemeEngine() {
        let token = FillInTokenKind.fillText(name: "Full Customer Account Name Exceeding Limit", defaultValue: "")
        let cell = FillInPillAttachmentCell(token: token)
        XCTAssertEqual(cell.accessibilityRole(), .button)
        XCTAssertTrue((cell.accessibilityLabel() ?? "").contains("Full Customer Account Name Exceeding Limit"))

        defer { ThemeEngine.shared.resetSimulation() }
        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(textScale: 1.0, increaseContrast: false))
        let baseSize = cell.cellSize()

        let textView = FillInEditorTextView(frame: NSRect(x: 0, y: 0, width: 320, height: 120))
        textView.setSerializedReplacementText("Hello \(FillInBuilder.fillText(name: "Name", defaultValue: "Ada"))")
        let baseFontPointSize = (textView.defaultTypingAttributes[.font] as? NSFont)?.pointSize ?? 0

        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(textScale: 1.4, increaseContrast: true))
        let scaledSize = cell.cellSize()
        let scaledFontPointSize = (textView.defaultTypingAttributes[.font] as? NSFont)?.pointSize ?? 0

        XCTAssertGreaterThan(scaledSize.height, baseSize.height)
        XCTAssertGreaterThan(scaledSize.width, baseSize.width)
        XCTAssertGreaterThan(scaledFontPointSize, baseFontPointSize)
    }

    func testIconBadgeViewHidesDecorativeImageViewFromAccessibility() throws {
        let badge = IconBadgeView(symbol: "switch.2", tint: DevTypeTheme.accent, size: 26, pointSize: 12)
        XCTAssertFalse(badge.isAccessibilityElement())
        let imageView = try XCTUnwrap(badge.subviews.compactMap { $0 as? NSImageView }.first)
        XCTAssertFalse(imageView.isAccessibilityElement())
        XCTAssertEqual(imageView.cell?.isAccessibilityElement(), false)
    }
}
