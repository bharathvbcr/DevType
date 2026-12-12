import AppKit
import Carbon.HIToolbox
import ExpanderEngine
import XCTest
@testable import DevTypeAppCore

@MainActor
final class AIPanelInteractionContractTests: XCTestCase {
    private final class MarkedTextStubView: NSTextView {
        var simulatedHasMarkedText = false

        override func hasMarkedText() -> Bool {
            simulatedHasMarkedText
        }
    }

    private var previousLanguage: AppLanguage = .system

    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
        previousLanguage = LocalizationManager.shared.language
        LocalizationManager.shared.language = .en
        AIPreviewPanel.close()
        AIActionPanel.close()
        ToastPanel.dismiss()
    }

    override func tearDown() {
        AIPreviewPanel.close()
        AIActionPanel.close()
        ToastPanel.dismiss()
        LocalizationManager.shared.language = previousLanguage
        super.tearDown()
    }

    private func descendants(of view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap { descendants(of: $0) }
    }

    private func spin(_ seconds: TimeInterval) {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
    }

    private func openKeyablePanel() throws -> NSPanel {
        try XCTUnwrap(
            NSApp.windows
                .compactMap { $0 as? NSPanel }
                .first { $0.isVisible && $0.canBecomeKey && $0.contentView is GlassContainerView }
        )
    }

    private func button(action selector: String, in panel: NSPanel) throws -> NSButton {
        let views = descendants(of: try XCTUnwrap(panel.contentView))
        return try XCTUnwrap(
            views.compactMap { $0 as? NSButton }
                .first { $0.action == NSSelectorFromString(selector) }
        )
    }

    private func keyEvent(
        keyCode: UInt16,
        characters: String,
        modifiers: NSEvent.ModifierFlags = [],
        windowNumber: Int = 0
    ) throws -> NSEvent {
        try XCTUnwrap(
            NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: modifiers,
                timestamp: 0,
                windowNumber: windowNumber,
                context: nil,
                characters: characters,
                charactersIgnoringModifiers: characters,
                isARepeat: false,
                keyCode: keyCode
            )
        )
    }

    // MARK: - Shared key router

    func testSharedKeyRouterIgnoresCapsLockAcrossPreviewAndActionPanels() {
        XCTAssertEqual(
            FloatingPanelKeyRouter.normalizedModifiers([.command, .capsLock, .numericPad]),
            .command
        )
        XCTAssertTrue(
            FloatingPanelKeyRouter.normalizedModifiers([.capsLock, .function]).isEmpty
        )

        XCTAssertEqual(
            FloatingPanelKeyRouter.previewAction(
                keyCode: UInt16(kVK_ANSI_R),
                charactersIgnoringModifiers: "R",
                modifierFlags: [.command, .capsLock],
                isRetryEnabled: true,
                isCopyEnabled: true,
                isReplaceAndCopyEnabled: true,
                isReplaceEnabled: true,
                hasTextSelection: false,
                isActivableControlFocused: false
            ),
            .retry
        )
        XCTAssertEqual(
            FloatingPanelKeyRouter.previewAction(
                keyCode: UInt16(kVK_ANSI_C),
                charactersIgnoringModifiers: "C",
                modifierFlags: [.command, .capsLock],
                isRetryEnabled: true,
                isCopyEnabled: true,
                isReplaceAndCopyEnabled: true,
                isReplaceEnabled: true,
                hasTextSelection: false,
                isActivableControlFocused: false
            ),
            .copyAll
        )
        XCTAssertEqual(
            FloatingPanelKeyRouter.previewAction(
                keyCode: UInt16(kVK_Return),
                charactersIgnoringModifiers: "\r",
                modifierFlags: [.capsLock],
                isRetryEnabled: true,
                isCopyEnabled: true,
                isReplaceAndCopyEnabled: true,
                isReplaceEnabled: true,
                hasTextSelection: false,
                isActivableControlFocused: false
            ),
            .replace([])
        )
        XCTAssertEqual(
            FloatingPanelKeyRouter.previewAction(
                keyCode: UInt16(kVK_ANSI_KeypadEnter),
                charactersIgnoringModifiers: "\r",
                modifierFlags: [.option, .capsLock, .numericPad],
                isRetryEnabled: true,
                isCopyEnabled: true,
                isReplaceAndCopyEnabled: true,
                isReplaceEnabled: true,
                hasTextSelection: false,
                isActivableControlFocused: false
            ),
            .replaceAndCopy(.option)
        )
        XCTAssertEqual(
            FloatingPanelKeyRouter.actionPanelAction(
                keyCode: UInt16(kVK_Return),
                charactersIgnoringModifiers: "\r",
                modifierFlags: [.capsLock],
                filteredActionCount: 5,
                isEditingInstructionField: false,
                hasMarkedText: false,
                isSaveSelectionButtonFocused: false
            ),
            .confirmReturn
        )
        XCTAssertEqual(
            FloatingPanelKeyRouter.actionPanelAction(
                keyCode: UInt16(kVK_ANSI_2),
                charactersIgnoringModifiers: "2",
                modifierFlags: [.capsLock],
                filteredActionCount: 5,
                isEditingInstructionField: false,
                hasMarkedText: false,
                isSaveSelectionButtonFocused: false
            ),
            .quickPick(1)
        )
    }

    func testPreviewKeyRouterRespectsFocusedButtonsAndTextViewSelection() {
        XCTAssertEqual(
            FloatingPanelKeyRouter.previewAction(
                keyCode: UInt16(kVK_Return),
                charactersIgnoringModifiers: "\r",
                modifierFlags: [],
                isRetryEnabled: true,
                isCopyEnabled: true,
                isReplaceAndCopyEnabled: true,
                isReplaceEnabled: true,
                hasTextSelection: false,
                isActivableControlFocused: true
            ),
            .activateFocusedControl
        )
        XCTAssertEqual(
            FloatingPanelKeyRouter.previewAction(
                keyCode: UInt16(kVK_ANSI_C),
                charactersIgnoringModifiers: "c",
                modifierFlags: .command,
                isRetryEnabled: true,
                isCopyEnabled: true,
                isReplaceAndCopyEnabled: true,
                isReplaceEnabled: true,
                hasTextSelection: true,
                isActivableControlFocused: false
            ),
            .passThrough
        )
        XCTAssertEqual(
            FloatingPanelKeyRouter.previewAction(
                keyCode: UInt16(kVK_ANSI_C),
                charactersIgnoringModifiers: "c",
                modifierFlags: .command,
                isRetryEnabled: true,
                isCopyEnabled: true,
                isReplaceAndCopyEnabled: true,
                isReplaceEnabled: true,
                hasTextSelection: false,
                isActivableControlFocused: false
            ),
            .copyAll
        )
    }

    func testActionPanelKeyRouterRespectsIMEMarkedTextAndFocusedSaveSelectionButton() {
        for keyCode in [
            UInt16(kVK_UpArrow),
            UInt16(kVK_DownArrow),
            UInt16(kVK_Return),
            UInt16(kVK_ANSI_KeypadEnter),
            UInt16(kVK_Escape)
        ] {
            XCTAssertEqual(
                FloatingPanelKeyRouter.actionPanelAction(
                    keyCode: keyCode,
                    charactersIgnoringModifiers: nil,
                    modifierFlags: [],
                    filteredActionCount: 5,
                    isEditingInstructionField: false,
                    hasMarkedText: true,
                    isSaveSelectionButtonFocused: false
                ),
                .passThrough
            )
        }
        XCTAssertEqual(
            FloatingPanelKeyRouter.actionPanelAction(
                keyCode: UInt16(kVK_ANSI_1),
                charactersIgnoringModifiers: "1",
                modifierFlags: [],
                filteredActionCount: 5,
                isEditingInstructionField: false,
                hasMarkedText: true,
                isSaveSelectionButtonFocused: false
            ),
            .passThrough
        )
        XCTAssertEqual(
            FloatingPanelKeyRouter.actionPanelAction(
                keyCode: UInt16(kVK_ANSI_1),
                charactersIgnoringModifiers: "1",
                modifierFlags: .command,
                filteredActionCount: 5,
                isEditingInstructionField: false,
                isEditingSearchField: true,
                hasMarkedText: true,
                isSaveSelectionButtonFocused: false
            ),
            .passThrough
        )
        XCTAssertEqual(
            FloatingPanelKeyRouter.actionPanelAction(
                keyCode: UInt16(kVK_ANSI_1),
                charactersIgnoringModifiers: "1",
                modifierFlags: [],
                filteredActionCount: 5,
                isEditingInstructionField: false,
                isEditingSearchField: true,
                hasMarkedText: false,
                isSaveSelectionButtonFocused: false
            ),
            .passThrough
        )
        XCTAssertEqual(
            FloatingPanelKeyRouter.actionPanelAction(
                keyCode: UInt16(kVK_ANSI_1),
                charactersIgnoringModifiers: "1",
                modifierFlags: .command,
                filteredActionCount: 5,
                isEditingInstructionField: false,
                isEditingSearchField: true,
                hasMarkedText: false,
                isSaveSelectionButtonFocused: false
            ),
            .quickPick(0)
        )
        XCTAssertEqual(
            FloatingPanelKeyRouter.actionPanelAction(
                keyCode: UInt16(kVK_Return),
                charactersIgnoringModifiers: "\r",
                modifierFlags: [],
                filteredActionCount: 5,
                isEditingInstructionField: false,
                hasMarkedText: false,
                isSaveSelectionButtonFocused: true
            ),
            .activateSaveSelection
        )
    }

    // MARK: - AIPreviewPanel focus, streaming indicator, and VoiceOver announcements

    func testPreviewPanelSetsInitialFirstResponderOnOpen() throws {
        AIPreviewPanel.present(
            input: "**bold**",
            kind: .removeMarkdown,
            sourceApp: nil,
            onReplace: { _, _ in }
        )

        let panel = try openKeyablePanel()
        XCTAssertNotNil(panel.firstResponder)
        XCTAssertTrue(panel.firstResponder is NSTextView)
    }

    func testPreviewPanelKeepsStreamingIndicatorVisibleAfterFirstPartialAndHidesOnCompletion() throws {
        var deliverPartial: (@Sendable (String?) -> Void)?
        var deliverCompletion: (@Sendable (Result<String, AITransformError>) -> Void)?

        AIPreviewPanel.present(
            input: "Original input text",
            kind: .rewrite,
            sourceApp: nil,
            onReplace: { _, _ in },
            generationRunner: { _, _, _, _, onPartial, _, completion in
                deliverPartial = onPartial
                deliverCompletion = completion
                return AITransformDiscardHandle.unattached()
            }
        )

        let panel = try openKeyablePanel()
        let views = descendants(of: try XCTUnwrap(panel.contentView))
        let indicators = views.compactMap { $0 as? NSProgressIndicator }
        let primarySpinner = try XCTUnwrap(indicators.first)
        let streamingIndicator = try XCTUnwrap(
            indicators.first { $0.identifier?.rawValue == "ai.preview.streamingIndicator" }
        )

        XCTAssertFalse(primarySpinner.isHidden)
        XCTAssertTrue(streamingIndicator.isHidden)

        try XCTUnwrap(deliverPartial)("First streamed chunk")
        spin(0.05)

        XCTAssertTrue(primarySpinner.isHidden)
        XCTAssertFalse(streamingIndicator.isHidden)

        try XCTUnwrap(deliverCompletion)(.success("First streamed chunk complete"))
        spin(0.05)

        XCTAssertTrue(primarySpinner.isHidden)
        XCTAssertTrue(streamingIndicator.isHidden)
        XCTAssertTrue(try button(action: "retryTapped", in: panel).isEnabled)
    }

    func testPreviewPanelPostsVoiceOverAnnouncementsForLifecycleAndDiffToggle() throws {
        let loc = LocalizationManager.shared
        var announcements: [(String, NSAccessibilityPriorityLevel)] = []
        var deliverCompletion: (@Sendable (Result<String, AITransformError>) -> Void)?

        AIPreviewPanel.present(
            input: "Original input text",
            kind: .rewrite,
            sourceApp: nil,
            onReplace: { _, _ in },
            generationRunner: { _, _, _, _, _, _, completion in
                deliverCompletion = completion
                return AITransformDiscardHandle.unattached()
            },
            onAnnouncement: { message, priority in
                announcements.append((message, priority))
            }
        )

        XCTAssertEqual(
            announcements.last?.0,
            loc.s("ai.preview.announce.started", loc.s(AITransformKind.rewrite.localizationKey))
        )

        let panel = try openKeyablePanel()
        try XCTUnwrap(deliverCompletion)(.success("Updated output text"))
        spin(0.05)

        XCTAssertEqual(
            announcements.last?.0,
            loc.s("ai.preview.announce.completed", loc.s(AITransformKind.rewrite.localizationKey))
        )

        let diffButton = try button(action: "diffTapped", in: panel)
        diffButton.performClick(nil)
        XCTAssertEqual(announcements.last?.0, loc.s("ai.preview.announce.showingDiff"))

        diffButton.performClick(nil)
        XCTAssertEqual(announcements.last?.0, loc.s("ai.preview.announce.showingResult"))

        // Error and refusal announce with .high priority.
        announcements.removeAll()
        AIPreviewPanel.present(
            input: "Original input text",
            kind: .rewrite,
            sourceApp: nil,
            onReplace: { _, _ in },
            generationRunner: { _, _, _, _, _, _, completion in
                deliverCompletion = completion
                return AITransformDiscardHandle.unattached()
            },
            onAnnouncement: { message, priority in
                announcements.append((message, priority))
            }
        )
        try XCTUnwrap(deliverCompletion)(.failure(.rateLimited))
        spin(0.05)
        XCTAssertEqual(announcements.last?.0, AITransformFlow.localizedError(.rateLimited, loc: loc))
        XCTAssertEqual(announcements.last?.1, .high)

        announcements.removeAll()
        AIPreviewPanel.present(
            input: "Original input text",
            kind: .rewrite,
            sourceApp: nil,
            onReplace: { _, _ in },
            generationRunner: { _, _, _, _, _, _, completion in
                deliverCompletion = completion
                return AITransformDiscardHandle.unattached()
            },
            onAnnouncement: { message, priority in
                announcements.append((message, priority))
            }
        )
        try XCTUnwrap(deliverCompletion)(.failure(.refusal))
        spin(0.05)
        XCTAssertEqual(announcements.last?.0, AITransformFlow.localizedError(.refusal, loc: loc))
        XCTAssertEqual(announcements.last?.1, .high)
    }

    // MARK: - AIActionPanel availability, focus rings, and row accessibility

    func testActionPanelShowsSpecificAvailabilityReasonDefaultFocusRingsAndGroupedRowAccessibility() throws {
        let loc = LocalizationManager.shared
        AIActionPanel.present(
            input: "Some selected text",
            source: .live,
            loc: loc,
            modelUnavailable: .appleIntelligenceNotEnabled,
            onPick: { _, _ in }
        )

        spin(0.05)
        let panel = try openKeyablePanel()
        let content = try XCTUnwrap(panel.contentView)
        content.layoutSubtreeIfNeeded()
        let views = descendants(of: content)

        let expectedReason = AITransformFlow.localizedAvailability(.appleIntelligenceNotEnabled, loc: loc)
        let labels = views.compactMap { $0 as? NSTextField }.map(\.stringValue)
        XCTAssertTrue(
            labels.contains(expectedReason),
            "AIActionPanel must display the specific availability reason"
        )

        let searchField = try XCTUnwrap(views.compactMap { $0 as? NSSearchField }.first)
        XCTAssertEqual(searchField.focusRingType, .default)

        let customField = try XCTUnwrap(
            views.compactMap { $0 as? NSTextField }
                .first { !($0 is NSSearchField) && $0.placeholderString == loc.s("ai.palette.customUnavailable") }
        )
        XCTAssertEqual(customField.focusRingType, .default)

        let tableView = try XCTUnwrap(views.compactMap { $0 as? NSTableView }.first)
        XCTAssertGreaterThan(tableView.numberOfRows, 0)
        tableView.layoutSubtreeIfNeeded()
        let cell = try XCTUnwrap(tableView.view(atColumn: 0, row: 0, makeIfNecessary: true))
        XCTAssertTrue(cell.isAccessibilityElement())
        XCTAssertEqual(cell.accessibilityRole(), .row)
        XCTAssertFalse((cell.accessibilityLabel() ?? "").isEmpty)
        for subview in descendants(of: cell).dropFirst() {
            XCTAssertFalse(
                subview.isAccessibilityElement(),
                "Row descendants must be hidden from AX so VoiceOver reads one grouped row"
            )
        }
    }

    func testActionPanelUsesFormKeyablePanelAllowsDigitsInSearchFieldAndDefersIMEMarkedText() throws {
        let loc = LocalizationManager.shared
        var picked: [AIActionSelection] = []
        var cancelCount = 0

        AIActionPanel.present(
            input: "Some selected text",
            source: .live,
            loc: loc,
            modelUnavailable: .appleIntelligenceNotEnabled,
            onPick: { selection, _ in picked.append(selection) },
            onCancel: { cancelCount += 1 }
        )

        spin(0.05)
        let panel = try XCTUnwrap(try openKeyablePanel() as? AIActionKeyablePanel)
        XCTAssertEqual(panel.keyboardPolicy, .palette)

        let content = try XCTUnwrap(panel.contentView)
        let views = descendants(of: content)
        let labels = views.compactMap { $0 as? NSTextField }.map(\.stringValue)
        XCTAssertTrue(labels.contains("⌘1-9"), "Footer hint must advertise ⌘1-9 quick-pick")

        let searchField = try XCTUnwrap(views.compactMap { $0 as? NSSearchField }.first)
        XCTAssertTrue(panel.makeFirstResponder(searchField))
        XCTAssertNotNil(searchField.currentEditor())

        // Bare digits must pass through to the focused search field rather than triggering quick-pick.
        XCTAssertFalse(
            panel.performKeyEquivalent(with: try keyEvent(keyCode: UInt16(kVK_ANSI_1), characters: "1"))
        )
        XCTAssertTrue(picked.isEmpty)
        XCTAssertTrue(AIActionPanel.isOpen)

        // Active IME marked text must defer Escape, Return, Keypad Enter, and digits to the field editor.
        let stub = MarkedTextStubView(frame: NSRect(x: 0, y: 0, width: 120, height: 24))
        stub.isEditable = true
        stub.simulatedHasMarkedText = true
        content.addSubview(stub)
        defer { stub.removeFromSuperview() }
        XCTAssertTrue(panel.makeFirstResponder(stub))

        for event in [
            try keyEvent(keyCode: UInt16(kVK_Escape), characters: "\u{1b}"),
            try keyEvent(keyCode: UInt16(kVK_Return), characters: "\r"),
            try keyEvent(keyCode: UInt16(kVK_ANSI_KeypadEnter), characters: "\r"),
            try keyEvent(keyCode: UInt16(kVK_ANSI_1), characters: "1"),
            try keyEvent(keyCode: UInt16(kVK_ANSI_1), characters: "1", modifiers: .command)
        ] {
            XCTAssertFalse(panel.performKeyEquivalent(with: event))
        }
        XCTAssertEqual(cancelCount, 0)
        XCTAssertTrue(picked.isEmpty)
        XCTAssertTrue(AIActionPanel.isOpen)

        // With no marked text, ⌘1 triggers quick-pick even while searchField is focused.
        XCTAssertTrue(panel.makeFirstResponder(searchField))
        XCTAssertTrue(
            panel.performKeyEquivalent(
                with: try keyEvent(keyCode: UInt16(kVK_ANSI_1), characters: "1", modifiers: .command)
            )
        )
        XCTAssertEqual(picked.count, 1)
        XCTAssertFalse(AIActionPanel.isOpen)
    }

    func testActionPanelRoutesReturnForFocusedSaveSelectionButtonAndTableView() throws {
        let loc = LocalizationManager.shared
        var picked: [AIActionSelection] = []
        var cancelCount = 0

        AIActionPanel.present(
            input: "Selected text to save",
            source: .live,
            loc: loc,
            modelUnavailable: .appleIntelligenceNotEnabled,
            onPick: { selection, _ in picked.append(selection) },
            onCancel: { cancelCount += 1 }
        )

        spin(0.05)
        let firstPanel = try XCTUnwrap(try openKeyablePanel() as? AIActionKeyablePanel)
        let saveButton = try button(action: "saveSelectionAsSnippet", in: firstPanel)
        XCTAssertTrue(firstPanel.makeFirstResponder(saveButton))
        XCTAssertTrue(
            firstPanel.performKeyEquivalent(with: try keyEvent(keyCode: UInt16(kVK_Return), characters: "\r"))
        )
        XCTAssertTrue(picked.isEmpty, "Return on focused saveSelectionButton must activate the button, not pick an AI action")
        XCTAssertEqual(cancelCount, 0)
        XCTAssertFalse(AIActionPanel.isOpen)

        AIActionPanel.present(
            input: "Selected text to transform",
            source: .live,
            loc: loc,
            modelUnavailable: .appleIntelligenceNotEnabled,
            onPick: { selection, _ in picked.append(selection) },
            onCancel: { cancelCount += 1 }
        )

        spin(0.05)
        let secondPanel = try XCTUnwrap(try openKeyablePanel() as? AIActionKeyablePanel)
        let views = descendants(of: try XCTUnwrap(secondPanel.contentView))
        let tableView = try XCTUnwrap(views.compactMap { $0 as? NSTableView }.first)
        XCTAssertTrue(secondPanel.makeFirstResponder(tableView))
        XCTAssertTrue(
            secondPanel.performKeyEquivalent(with: try keyEvent(keyCode: UInt16(kVK_Return), characters: "\r"))
        )
        XCTAssertEqual(picked.count, 1)
        XCTAssertFalse(AIActionPanel.isOpen)
    }
}
