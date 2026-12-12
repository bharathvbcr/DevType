import AppKit
import Carbon.HIToolbox
import ExpanderEngine
import XCTest
@testable import DevTypeAppCore

@MainActor
final class AIPanelInteractionContractTests: XCTestCase {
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
                isEditingTextField: false,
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
                isEditingTextField: false,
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
            UInt16(kVK_Escape),
            UInt16(kVK_Return),
            UInt16(kVK_ANSI_KeypadEnter)
        ] {
            XCTAssertEqual(
                FloatingPanelKeyRouter.actionPanelAction(
                    keyCode: keyCode,
                    charactersIgnoringModifiers: nil,
                    modifierFlags: [],
                    filteredActionCount: 5,
                    isEditingTextField: false,
                    hasMarkedText: true,
                    isSaveSelectionButtonFocused: false
                ),
                .passThrough
            )
        }
        XCTAssertEqual(
            FloatingPanelKeyRouter.actionPanelAction(
                keyCode: UInt16(kVK_Escape),
                charactersIgnoringModifiers: "\u{1B}",
                modifierFlags: [],
                filteredActionCount: 5,
                isEditingTextField: false,
                hasMarkedText: false,
                isSaveSelectionButtonFocused: false
            ),
            .cancel
        )
        XCTAssertEqual(
            FloatingPanelKeyRouter.actionPanelAction(
                keyCode: UInt16(kVK_ANSI_1),
                charactersIgnoringModifiers: "1",
                modifierFlags: [],
                filteredActionCount: 5,
                isEditingTextField: false,
                hasMarkedText: true,
                isSaveSelectionButtonFocused: false
            ),
            .passThrough
        )
        XCTAssertEqual(
            FloatingPanelKeyRouter.actionPanelAction(
                keyCode: UInt16(kVK_Return),
                charactersIgnoringModifiers: "\r",
                modifierFlags: [],
                filteredActionCount: 5,
                isEditingTextField: false,
                hasMarkedText: false,
                isSaveSelectionButtonFocused: true
            ),
            .activateSaveSelection
        )
    }

    func testActionPanelKeyRouterPassesThroughBareDigitsWhileEditingTextFieldAndKeepsCommandQuickPick() {
        let digitKeys: [(UInt16, String, Int)] = [
            (UInt16(kVK_ANSI_1), "1", 0),
            (UInt16(kVK_ANSI_2), "2", 1),
            (UInt16(kVK_ANSI_3), "3", 2),
            (UInt16(kVK_ANSI_4), "4", 3),
            (UInt16(kVK_ANSI_5), "5", 4),
            (UInt16(kVK_ANSI_6), "6", 5),
            (UInt16(kVK_ANSI_7), "7", 6),
            (UInt16(kVK_ANSI_8), "8", 7),
            (UInt16(kVK_ANSI_9), "9", 8)
        ]

        for (keyCode, digit, expectedIndex) in digitKeys {
            XCTAssertEqual(
                FloatingPanelKeyRouter.actionPanelAction(
                    keyCode: keyCode,
                    charactersIgnoringModifiers: digit,
                    modifierFlags: [],
                    filteredActionCount: 9,
                    isEditingTextField: true,
                    hasMarkedText: false,
                    isSaveSelectionButtonFocused: false
                ),
                .passThrough
            )
            XCTAssertEqual(
                FloatingPanelKeyRouter.actionPanelAction(
                    keyCode: keyCode,
                    charactersIgnoringModifiers: digit,
                    modifierFlags: .command,
                    filteredActionCount: 9,
                    isEditingTextField: true,
                    hasMarkedText: false,
                    isSaveSelectionButtonFocused: false
                ),
                .quickPick(expectedIndex)
            )
            XCTAssertEqual(
                FloatingPanelKeyRouter.actionPanelAction(
                    keyCode: keyCode,
                    charactersIgnoringModifiers: digit,
                    modifierFlags: [],
                    filteredActionCount: 9,
                    isEditingTextField: false,
                    hasMarkedText: false,
                    isSaveSelectionButtonFocused: false
                ),
                .quickPick(expectedIndex)
            )
        }
    }

    func testInlineSearchKeyRouterPassesThroughNavigationConfirmAndEscapeDuringIMEComposition() {
        for keyCode in [
            UInt16(kVK_UpArrow),
            UInt16(kVK_DownArrow),
            UInt16(kVK_Escape),
            UInt16(kVK_Return),
            UInt16(kVK_ANSI_KeypadEnter)
        ] {
            XCTAssertTrue(
                FloatingPanelKeyRouter.shouldPassThroughInlineSearchKeyForIME(
                    keyCode: keyCode,
                    hasMarkedText: true
                )
            )
            XCTAssertFalse(
                FloatingPanelKeyRouter.shouldPassThroughInlineSearchKeyForIME(
                    keyCode: keyCode,
                    hasMarkedText: false
                )
            )
        }

        XCTAssertFalse(
            FloatingPanelKeyRouter.shouldPassThroughInlineSearchKeyForIME(
                keyCode: UInt16(kVK_ANSI_E),
                hasMarkedText: true
            )
        )
        XCTAssertFalse(
            FloatingPanelKeyRouter.shouldPassThroughInlineSearchKeyForIME(
                keyCode: UInt16(kVK_ANSI_1),
                hasMarkedText: true
            )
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

    func testActionPanelAllowsTypingBareDigitsInFocusedSearchFieldAndKeepsCommandQuickPick() throws {
        var picked: [AIActionSelection] = []
        AIActionPanel.present(
            input: "Some selected text",
            source: .live,
            loc: LocalizationManager.shared,
            modelUnavailable: .appleIntelligenceNotEnabled,
            onPick: { selection, _ in
                picked.append(selection)
            }
        )

        spin(0.05)
        let panel = try openKeyablePanel()
        let content = try XCTUnwrap(panel.contentView)
        let searchField = try XCTUnwrap(
            descendants(of: content).compactMap { $0 as? NSSearchField }.first
        )
        panel.makeFirstResponder(searchField)
        XCTAssertNotNil(searchField.currentEditor())

        let bareDigitEvent = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: panel.windowNumber,
            context: nil,
            characters: "1",
            charactersIgnoringModifiers: "1",
            isARepeat: false,
            keyCode: UInt16(kVK_ANSI_1)
        ))
        NSApp.sendEvent(bareDigitEvent)

        XCTAssertTrue(picked.isEmpty, "Bare digit in focused searchField must not trigger quick-pick")
        XCTAssertTrue(AIActionPanel.isOpen)

        let commandDigitEvent = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: .command,
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: panel.windowNumber,
            context: nil,
            characters: "1",
            charactersIgnoringModifiers: "1",
            isARepeat: false,
            keyCode: UInt16(kVK_ANSI_1)
        ))
        NSApp.sendEvent(commandDigitEvent)

        XCTAssertEqual(picked.count, 1, "Command-1 must still trigger quick-pick while searchField is focused")
        XCTAssertFalse(AIActionPanel.isOpen)
    }
}
