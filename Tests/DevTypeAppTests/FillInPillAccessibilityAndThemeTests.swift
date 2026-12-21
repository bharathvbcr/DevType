import AppKit
import ExpanderEngine
import XCTest
@testable import DevTypeAppCore

@MainActor
final class FillInPillAccessibilityAndThemeTests: XCTestCase {

    private var loc: LocalizationManager { .shared }
    private var guideWasDismissed = false

    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
        guideWasDismissed = SnippetEditorGuideView.isDismissed
        SnippetEditorGuideView.isDismissed = true
        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(textScale: 1.0, increaseContrast: false))
    }

    override func tearDown() {
        SnippetEditorGuideView.isDismissed = guideWasDismissed
        DevTypeAccessibility.reduceMotionOverride = nil
        DevTypeAccessibility.increaseContrastOverride = nil
        ThemeEngine.shared.resetSimulation()
        super.tearDown()
    }

    // MARK: - Helpers

    private func makeKeyEvent(
        characters: String,
        modifiers: NSEvent.ModifierFlags = [],
        keyCode: UInt16 = 0
    ) throws -> NSEvent {
        try XCTUnwrap(
            NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: modifiers,
                timestamp: 0,
                windowNumber: 0,
                context: nil,
                characters: characters,
                charactersIgnoringModifiers: characters,
                isARepeat: false,
                keyCode: keyCode
            )
        )
    }

    private func makeHostWindow(contentView: NSView, appearance: NSAppearance.Name = .darkAqua) -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 520, height: 690),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: appearance)
        window.contentView = contentView
        return window
    }

    private func makeSnippetEditor(
        replacementText: String
    ) -> (FormKeyablePanel, SnippetEditorController) {
        let panel = FormKeyablePanel(
            contentRect: NSRect(x: 0, y: 0, width: SnippetEditorSheet.panelWidth, height: SnippetEditorSheet.panelHeight),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        panel.isReleasedWhenClosed = false
        let existing = SnippetModel(
            title: "Greeting",
            triggerKeyword: ";hi",
            replacementText: replacementText
        )
        let group = SnippetGroup(name: "General")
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

    private func assertClosedLoop(
        _ expected: [NSView],
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertFalse(expected.isEmpty, "loop must not be empty", file: file, line: line)
        for index in expected.indices {
            let next = expected[(index + 1) % expected.count]
            XCTAssertTrue(
                expected[index].nextKeyView === next,
                "expected \(Swift.type(of: expected[index])).nextKeyView to be \(Swift.type(of: next)) at index \(index)",
                file: file,
                line: line
            )
        }
    }

    // MARK: - Requirement 1 & 8: Pill VoiceOver Semantics & IconBadgeView

    func testPillAttachmentCellExposesButtonRoleUntruncatedNameTypeValueAndHelp() {
        let longName = "CustomerAccountIdentifierPrimary"
        let token = FillInTokenKind.fillText(name: longName, defaultValue: "ACME-01")
        let cell = FillInPillAttachmentCell(token: token, loc: loc)

        // Visual label truncates at 24 characters, while VoiceOver receives the full name.
        XCTAssertTrue(token.displayLabel.hasSuffix("…"))
        XCTAssertEqual(token.fullDisplayName, longName)

        XCTAssertTrue(cell.isAccessibilityElement())
        XCTAssertEqual(cell.accessibilityRole(), .button)
        let label = cell.accessibilityLabel() ?? ""
        XCTAssertTrue(label.contains(longName), "VoiceOver label must include untruncated field name")
        XCTAssertTrue(label.contains(loc.s("fillin.inspector.text")), "VoiceOver label must include macro type")
        XCTAssertEqual(cell.accessibilityValue() as? String, "ACME-01")
        XCTAssertEqual(cell.accessibilityHelp(), loc.s("fillin.pill.accessibilityHelp"))
    }

    func testIconBadgeViewHidesDecorativeImageViewFromVoiceOver() throws {
        let inspector = FillInPillInspectorController(
            token: .fillText(name: "Name", defaultValue: ""),
            loc: loc,
            onApply: { _ in },
            onCancel: {}
        )
        _ = inspector.view
        let badge = try XCTUnwrap(inspector.headerBadge)
        XCTAssertFalse(badge.isAccessibilityElement())
        let imageViews = badge.subviews.compactMap { $0 as? NSImageView }
        XCTAssertEqual(imageViews.count, 1)
        XCTAssertFalse(imageViews[0].isAccessibilityElement())
        XCTAssertFalse(imageViews[0].cell?.isAccessibilityElement() ?? true)
    }

    // MARK: - Requirement 2: Keyboard Shortcut, Context Menu, and VoiceOver Press

    func testFillInEditorTextViewOpensInspectorViaShortcutContextMenuAndAccessibilityPress() throws {
        let textView = FillInEditorTextView(frame: NSRect(x: 0, y: 0, width: 320, height: 120))
        let raw = "Hello %filltext:name=Recipient:default=World%!"
        textView.setSerializedReplacementText(raw)
        XCTAssertEqual(textView.serializedReplacementText, raw)

        var openedTokens: [FillInTokenKind] = []
        textView.onPillClicked = { attachment, _, _ in
            openedTokens.append(attachment.token)
        }

        // Caret touching pill + ⌘⇧E shortcut
        textView.setSelectedRange(NSRange(location: 6, length: 0))
        let shortcut = try makeKeyEvent(characters: "e", modifiers: [.command, .shift])
        XCTAssertTrue(textView.performKeyEquivalent(with: shortcut))
        XCTAssertEqual(openedTokens.count, 1)

        // Context menu includes "Edit Fill-In Field" and invokes the inspector
        let mouseEvent = try XCTUnwrap(
            NSEvent.mouseEvent(
                with: .rightMouseDown,
                location: .zero,
                modifierFlags: [],
                timestamp: 0,
                windowNumber: 0,
                context: nil,
                eventNumber: 0,
                clickCount: 1,
                pressure: 1
            )
        )
        let menu = try XCTUnwrap(textView.menu(for: mouseEvent))
        let editItem = try XCTUnwrap(menu.items.first { $0.title == loc.s("fillin.builder.editTitle") })
        XCTAssertNotNil(editItem.action)
        _ = textView.perform(editItem.action, with: editItem)
        XCTAssertEqual(openedTokens.count, 2)

        // VoiceOver accessibilityPerformPress on the attachment cell opens the inspector
        let storage = try XCTUnwrap(textView.textStorage)
        let attachment = try XCTUnwrap(
            storage.attribute(.attachment, at: 6, effectiveRange: nil) as? FillInTokenAttachment
        )
        let cell = try XCTUnwrap(attachment.pillCell)
        XCTAssertTrue(cell.accessibilityPerformPress())
        XCTAssertEqual(openedTokens.count, 3)

        // Lossless serialization remains intact
        XCTAssertEqual(textView.serializedReplacementText, raw)
    }

    func testSnippetEditorReplacementViewShortcutOpensPillInspectorAtCaret() throws {
        let raw = "Hi %filltext:name=Recipient:default=Friend%"
        let (panel, controller) = makeSnippetEditor(replacementText: raw)
        defer { panel.close() }

        XCTAssertTrue(panel.makeFirstResponder(controller.replacementView))
        controller.replacementView.setSelectedRange(NSRange(location: 8, length: 0))

        let shortcut = try makeKeyEvent(characters: "e", modifiers: [.command, .shift])
        XCTAssertTrue(controller.replacementView.performKeyEquivalent(with: shortcut))
        XCTAssertNotNil(controller.activePillPopover)
        XCTAssertTrue(controller.activePillPopover?.contentViewController is FillInPillInspectorController)
    }

    // MARK: - Requirement 3 & 4: KeyViewLoopCoordinator, Initial Responder, Tab, and Escape

    func testInspectorBuildsClosedKeyViewLoopAndSetsNameFieldInitialFirstResponder() throws {
        let inspector = FillInPillInspectorController(
            token: .fillPart(name: "Footer", defaultOn: true, content: "Thanks"),
            loc: loc,
            onApply: { _ in },
            onCancel: {}
        )
        let window = makeHostWindow(contentView: inspector.view)
        defer { window.close() }

        inspector.focusInitialField()

        let cancel = try XCTUnwrap(inspector.cancelButton)
        let apply = try XCTUnwrap(inspector.applyButton)
        let expected: [NSView] = [
            inspector.nameField,
            inspector.includeByDefaultSwitch,
            inspector.multilineTextView,
            cancel,
            apply
        ]
        assertClosedLoop(expected)
        XCTAssertFalse(window.autorecalculatesKeyViewLoop)
        XCTAssertTrue(window.initialFirstResponder === inspector.nameField)
        let focused = KeyViewLoopCoordinator.resolvedFocusedView(in: window)
        XCTAssertTrue(focused === inspector.nameField)
    }

    func testInspectorMultilineTabMovesFocusWithoutInsertingTabAndEscapeCancels() {
        var cancelCount = 0
        let inspector = FillInPillInspectorController(
            token: .fillArea(name: "Notes", defaultValue: "Initial"),
            loc: loc,
            onApply: { _ in },
            onCancel: { cancelCount += 1 }
        )
        let window = makeHostWindow(contentView: inspector.view)
        defer { window.close() }

        inspector.focusInitialField()
        XCTAssertTrue(window.makeFirstResponder(inspector.multilineTextView))

        // Tab exits multilineTextView to cancelButton without inserting a literal tab.
        let tabHandled = inspector.textView(
            inspector.multilineTextView,
            doCommandBy: #selector(NSResponder.insertTab(_:))
        )
        XCTAssertTrue(tabHandled)
        XCTAssertEqual(inspector.multilineTextView.string, "Initial")
        XCTAssertTrue(KeyViewLoopCoordinator.resolvedFocusedView(in: window) === inspector.cancelButton)

        // Shift-Tab moves back to multilineTextView.
        let backtabHandled = inspector.textView(
            inspector.multilineTextView,
            doCommandBy: #selector(NSResponder.insertBacktab(_:))
        )
        XCTAssertTrue(backtabHandled)

        // Escape inside multilineTextView cancels the popover.
        let escapeInTextView = inspector.textView(
            inspector.multilineTextView,
            doCommandBy: #selector(NSResponder.cancelOperation(_:))
        )
        XCTAssertTrue(escapeInTextView)
        XCTAssertEqual(cancelCount, 1)

        // Escape inside nameField cancels the popover.
        let escapeInField = inspector.control(
            inspector.nameField,
            textView: inspector.multilineTextView,
            doCommandBy: #selector(NSResponder.cancelOperation(_:))
        )
        XCTAssertTrue(escapeInField)
        XCTAssertEqual(cancelCount, 2)

        // Escape at the controller responder level cancels the popover.
        inspector.cancelOperation(nil)
        XCTAssertEqual(cancelCount, 3)
    }

    // MARK: - Requirement 5: Live Validation & VoiceOver Announcement

    func testFillPartValidationDisablesApplyAndAnnouncesOnceViaVoiceOverCoordinator() throws {
        var announced: [(String, NSAccessibilityPriorityLevel)] = []
        let coordinator = VoiceOverAnnouncementCoordinator(
            coalesceInterval: 0,
            post: { message, priority, _ in
                announced.append((message, priority))
            }
        )
        let inspector = FillInPillInspectorController(
            token: .fillPart(name: "Legal", defaultOn: true, content: "Valid text"),
            loc: loc,
            validationAnnouncementCoordinator: coordinator,
            onApply: { _ in },
            onCancel: {}
        )
        _ = inspector.view
        let apply = try XCTUnwrap(inspector.applyButton)
        XCTAssertTrue(apply.isEnabled)
        XCTAssertTrue(inspector.validationLabel.isHidden)
        XCTAssertTrue(announced.isEmpty)

        // Enter unsupported nested %fillpartend% content
        inspector.multilineTextView.string = "Bad %fillpartend% content"
        inspector.textDidChange(Notification(name: NSText.didChangeNotification, object: inspector.multilineTextView))

        XCTAssertFalse(apply.isEnabled)
        XCTAssertFalse(inspector.validationLabel.isHidden)
        XCTAssertEqual(inspector.validationLabel.stringValue, loc.s("fillin.inspector.invalidPartContent"))
        XCTAssertEqual(announced.count, 1)
        XCTAssertEqual(announced[0].0, loc.s("fillin.inspector.invalidPartContent"))
        XCTAssertEqual(announced[0].1, .high)

        // Subsequent invalid keystrokes are deduplicated and do not spam VoiceOver.
        inspector.multilineTextView.string = "Still bad %fillpartend% content"
        inspector.textDidChange(Notification(name: NSText.didChangeNotification, object: inspector.multilineTextView))
        XCTAssertEqual(announced.count, 1)

        // Fixing content re-enables Apply and clears validation feedback.
        inspector.multilineTextView.string = "Clean content"
        inspector.textDidChange(Notification(name: NSText.didChangeNotification, object: inspector.multilineTextView))
        XCTAssertTrue(apply.isEnabled)
        XCTAssertTrue(inspector.validationLabel.isHidden)
    }

    // MARK: - Requirement 6: NSPopoverDelegate Focus Restoration & Reduce Motion

    func testPresentPillInspectorRestoresFocusToReplacementViewAndRespectsReduceMotion() throws {
        DevTypeAccessibility.reduceMotionOverride = true
        let raw = "Hello %filltext:name=Name:default=Alex%"
        let (panel, controller) = makeSnippetEditor(replacementText: raw)
        defer { panel.close() }

        XCTAssertTrue(panel.makeFirstResponder(controller.replacementView))
        controller.replacementView.setSelectedRange(NSRange(location: 10, length: 0))
        XCTAssertTrue(controller.presentFillInPillInspectorAtCaret())

        let popover = try XCTUnwrap(controller.activePillPopover)
        XCTAssertTrue(popover.delegate === controller)
        XCTAssertFalse(popover.animates, "NSPopover.animates must stay bound to !DevTypeAccessibility.reduceMotion")

        // Move focus away from replacementView to simulate popover taking focus, then close via delegate.
        XCTAssertTrue(panel.makeFirstResponder(controller.titleField))
        controller.popoverDidClose(Notification(name: NSPopover.didCloseNotification, object: popover))
        XCTAssertNil(controller.activePillPopover)
        XCTAssertTrue(panel.firstResponder === controller.replacementView)

        // Cancel path also restores focus to replacementView.
        XCTAssertTrue(controller.presentFillInPillInspectorAtCaret())
        let secondPopover = try XCTUnwrap(controller.activePillPopover)
        let inspector = try XCTUnwrap(secondPopover.contentViewController as? FillInPillInspectorController)
        XCTAssertTrue(panel.makeFirstResponder(controller.titleField))
        inspector.cancelOperation(nil)
        XCTAssertNil(controller.activePillPopover)
        XCTAssertTrue(panel.firstResponder === controller.replacementView)
    }

    // MARK: - Requirement 7: ThemeReactive Scaling, Light Mode, and Increase Contrast

    func testPillAttachmentCellReactsToDynamicTypeAndIncreaseContrast() {
        let cell = FillInPillAttachmentCell(
            token: .fillText(name: "Recipient", defaultValue: "Alex"),
            loc: loc
        )
        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(textScale: 1.0, increaseContrast: false))
        let baseFontSize = cell.pillFont.pointSize
        let baseSize = cell.cellSize()
        let baseBorder = cell.pillBorderWidth

        XCTAssertEqual(baseBorder, 1.0, accuracy: 0.001)

        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(textScale: 1.5, increaseContrast: true))
        let scaledFontSize = cell.pillFont.pointSize
        let scaledSize = cell.cellSize()
        let highContrastBorder = cell.pillBorderWidth

        XCTAssertGreaterThan(scaledFontSize, baseFontSize)
        XCTAssertGreaterThan(scaledSize.width, baseSize.width)
        XCTAssertGreaterThan(scaledSize.height, baseSize.height)
        XCTAssertEqual(highContrastBorder, 1.5, accuracy: 0.001)
    }

    func testInspectorReactsToDynamicTypeLightModeAndIncreaseContrast() throws {
        let inspector = FillInPillInspectorController(
            token: .fillArea(name: "Summary", defaultValue: "Notes"),
            loc: loc,
            onApply: { _ in },
            onCancel: {}
        )
        let window = makeHostWindow(contentView: inspector.view, appearance: .aqua)
        defer { window.close() }

        let box = try XCTUnwrap(inspector.multilineBoxContainer)
        let titleLabel = try XCTUnwrap(inspector.headerTitleLabel)

        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(textScale: 1.0, increaseContrast: false))
        window.contentView?.layoutSubtreeIfNeeded()
        let baseTitleSize = titleLabel.font?.pointSize ?? 0
        let baseMultilineSize = inspector.multilineTextView.font?.pointSize ?? 0
        XCTAssertEqual(box.layer?.borderWidth ?? 0, 1.0, accuracy: 0.001)

        // Verify Light Mode surface resolves to DevTypeTheme.editorWellBackground (light, not hardcoded dark black).
        var resolvedLightColor: NSColor?
        box.dtPerformWithEffectiveAppearance {
            resolvedLightColor = DevTypeTheme.editorWellBackground.usingColorSpace(.sRGB)
        }
        let lightColor = try XCTUnwrap(resolvedLightColor)
        XCTAssertGreaterThan(lightColor.redComponent, 0.7, "Light Mode multiline well must be a light surface")
        XCTAssertGreaterThan(lightColor.greenComponent, 0.7)
        XCTAssertGreaterThan(lightColor.blueComponent, 0.7)

        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(textScale: 1.5, increaseContrast: true))
        window.contentView?.layoutSubtreeIfNeeded()
        let scaledTitleSize = titleLabel.font?.pointSize ?? 0
        let scaledMultilineSize = inspector.multilineTextView.font?.pointSize ?? 0

        XCTAssertGreaterThan(scaledTitleSize, baseTitleSize)
        XCTAssertGreaterThan(scaledMultilineSize, baseMultilineSize)
        XCTAssertEqual(box.layer?.borderWidth ?? 0, 1.5, accuracy: 0.001)

        // Width and multiline height stay bounded for laptop screens at maximum text scale.
        XCTAssertLessThanOrEqual(
            FillInPillInspectorController.scaledInspectorWidth(for: ThemeSnapshot(textScale: 1.5)),
            FillInPillInspectorController.maxWidth
        )
        XCTAssertLessThanOrEqual(
            FillInPillInspectorController.scaledMultilineHeight(base: 76, for: ThemeSnapshot(textScale: 1.5)),
            FillInPillInspectorController.maxMultilineHeight
        )
    }
}
