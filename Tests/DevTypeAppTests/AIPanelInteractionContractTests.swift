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
        InlineSearchPanel.close()
        ToastPanel.dismiss()
    }

    override func tearDown() {
        AIPreviewPanel.close()
        AIActionPanel.close()
        InlineSearchPanel.close()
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

    private func walkKeyViewLoop(from start: NSView, limit: Int = 32) -> [NSView] {
        var visited: [NSView] = []
        var seen = Set<ObjectIdentifier>()
        var cursor: NSView? = start
        while let current = cursor, visited.count < limit {
            let id = ObjectIdentifier(current)
            if seen.contains(id) {
                break
            }
            seen.insert(id)
            visited.append(current)
            cursor = current.nextKeyView
        }
        return visited
    }

    private func assertClosedKeyViewLoop(_ views: [NSView], file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertFalse(views.isEmpty, "Key-view loop must not be empty", file: file, line: line)
        for index in views.indices {
            let expectedNext = views[(index + 1) % views.count]
            XCTAssertTrue(
                views[index].nextKeyView === expectedNext,
                "Expected view at index \(index) to link to index \((index + 1) % views.count)",
                file: file,
                line: line
            )
        }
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
            UInt16(kVK_ANSI_KeypadEnter)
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

    // MARK: - KeyViewLoopCoordinator generalization and focus recovery

    func testKeyViewLoopCoordinatorAcceptsAnyNSPanelAndRecoversHiddenOrDisabledFocus() {
        let panel = KeyablePanel(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 180),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 180))
        panel.contentView = root

        let first = NSButton(title: "First", target: nil, action: nil)
        let middle = NSButton(title: "Middle", target: nil, action: nil)
        let last = NSButton(title: "Last", target: nil, action: nil)
        for control in [first, middle, last] {
            root.addSubview(control)
        }

        let coordinator = KeyViewLoopCoordinator()
        let active = coordinator.update(
            sections: [[first], [middle], [last]],
            in: panel,
            preferredInitialFirstResponder: first
        )
        XCTAssertEqual(active.count, 3)
        XCTAssertFalse(panel.autorecalculatesKeyViewLoop)
        XCTAssertTrue(panel.initialFirstResponder === first)
        assertClosedKeyViewLoop(active)

        panel.makeFirstResponder(middle)
        middle.isHidden = true
        let afterHide = coordinator.apply(to: panel, preferredInitialFirstResponder: first)
        XCTAssertEqual(afterHide.count, 2)
        XCTAssertNil(middle.nextKeyView)
        assertClosedKeyViewLoop(afterHide)

        let recoveredFromHidden = coordinator.recoverFocusIfNeeded(in: panel)
        XCTAssertTrue(recoveredFromHidden === first)
        XCTAssertTrue(panel.firstResponder === first)

        panel.makeFirstResponder(last)
        last.isEnabled = false
        let afterDisable = coordinator.apply(to: panel, preferredInitialFirstResponder: first)
        XCTAssertEqual(afterDisable.count, 1)
        XCTAssertNil(last.nextKeyView)
        assertClosedKeyViewLoop(afterDisable)

        let recoveredFromDisabled = coordinator.recoverFocusIfNeeded(in: panel)
        XCTAssertTrue(recoveredFromDisabled === first)
        XCTAssertTrue(panel.firstResponder === first)

        panel.close()
    }

    // MARK: - Expanded FloatingPanelKeyRouter contracts

    func testFocusedButtonOrPopupRecognizesButtonPopupAndSegmentedControl() {
        let button = NSButton(title: "Action", target: nil, action: nil)
        let popup = NSPopUpButton(frame: .zero, pullsDown: false)
        let segmented = NSSegmentedControl(labels: ["Unified", "Split"], trackingMode: .selectOne, target: nil, action: nil)
        let field = NSTextField(frame: .zero)

        XCTAssertTrue(FloatingPanelKeyRouter.isFocusedButtonOrPopup(button))
        XCTAssertTrue(FloatingPanelKeyRouter.isFocusedButtonOrPopup(popup))
        XCTAssertTrue(FloatingPanelKeyRouter.isFocusedButtonOrPopup(segmented))
        XCTAssertFalse(FloatingPanelKeyRouter.isFocusedButtonOrPopup(field))
        XCTAssertFalse(FloatingPanelKeyRouter.isFocusedButtonOrPopup(nil))
    }

    func testActionPanelKeyRouterBlocksBareDigitsWhileEditingAndDefersEscapeDuringIME() {
        for digit in 1...9 {
            XCTAssertEqual(
                FloatingPanelKeyRouter.actionPanelAction(
                    keyCode: UInt16(kVK_ANSI_1),
                    charactersIgnoringModifiers: "\(digit)",
                    modifierFlags: [],
                    filteredActionCount: 9,
                    isEditingSearchField: true,
                    isEditingInstructionField: false,
                    hasMarkedText: false,
                    isSaveSelectionButtonFocused: false
                ),
                .passThrough
            )
            XCTAssertEqual(
                FloatingPanelKeyRouter.actionPanelAction(
                    keyCode: UInt16(kVK_ANSI_1),
                    charactersIgnoringModifiers: "\(digit)",
                    modifierFlags: [],
                    filteredActionCount: 9,
                    isEditingSearchField: false,
                    isEditingInstructionField: true,
                    hasMarkedText: false,
                    isSaveSelectionButtonFocused: false
                ),
                .passThrough
            )
            XCTAssertEqual(
                FloatingPanelKeyRouter.actionPanelAction(
                    keyCode: UInt16(kVK_ANSI_1),
                    charactersIgnoringModifiers: "\(digit)",
                    modifierFlags: .command,
                    filteredActionCount: 9,
                    isEditingSearchField: true,
                    isEditingInstructionField: false,
                    hasMarkedText: false,
                    isSaveSelectionButtonFocused: false
                ),
                .quickPick(digit - 1)
            )
            XCTAssertEqual(
                FloatingPanelKeyRouter.actionPanelAction(
                    keyCode: UInt16(kVK_ANSI_1),
                    charactersIgnoringModifiers: "\(digit)",
                    modifierFlags: .command,
                    filteredActionCount: 9,
                    isEditingSearchField: false,
                    isEditingInstructionField: true,
                    hasMarkedText: false,
                    isSaveSelectionButtonFocused: false
                ),
                .quickPick(digit - 1)
            )
        }

        XCTAssertEqual(
            FloatingPanelKeyRouter.actionPanelAction(
                keyCode: UInt16(kVK_Escape),
                charactersIgnoringModifiers: nil,
                modifierFlags: [],
                filteredActionCount: 5,
                isEditingSearchField: true,
                isEditingInstructionField: false,
                hasMarkedText: true,
                isSaveSelectionButtonFocused: false
            ),
            .passThrough
        )
        XCTAssertEqual(
            FloatingPanelKeyRouter.actionPanelAction(
                keyCode: UInt16(kVK_Escape),
                charactersIgnoringModifiers: nil,
                modifierFlags: [],
                filteredActionCount: 5,
                isEditingSearchField: true,
                isEditingInstructionField: false,
                hasMarkedText: false,
                isSaveSelectionButtonFocused: false
            ),
            .cancel
        )
    }

    func testInlineSearchKeyRouterEnforcesIMEGuardsActionsButtonAndPopoverConsumption() {
        let allActions: [InlineSearchPanel.SnippetAction] = [.expand, .copy, .edit, .duplicate, .delete]

        for keyCode in [
            UInt16(kVK_UpArrow),
            UInt16(kVK_DownArrow),
            UInt16(kVK_Escape),
            UInt16(kVK_Return),
            UInt16(kVK_ANSI_KeypadEnter)
        ] {
            XCTAssertEqual(
                FloatingPanelKeyRouter.inlineSearchAction(
                    keyCode: keyCode,
                    modifierFlags: [],
                    isActionPopoverOpen: false,
                    hasSelectedSnippet: true,
                    availableSnippetActions: allActions,
                    hasMarkedText: true,
                    isActionsButtonFocused: false
                ),
                .passThrough
            )
        }

        for returnKey in [UInt16(kVK_Return), UInt16(kVK_ANSI_KeypadEnter)] {
            XCTAssertEqual(
                FloatingPanelKeyRouter.inlineSearchAction(
                    keyCode: returnKey,
                    modifierFlags: [],
                    isActionPopoverOpen: false,
                    hasSelectedSnippet: true,
                    availableSnippetActions: allActions,
                    hasMarkedText: false,
                    isActionsButtonFocused: true
                ),
                .activateActionsButton
            )
            XCTAssertEqual(
                FloatingPanelKeyRouter.inlineSearchAction(
                    keyCode: returnKey,
                    modifierFlags: [],
                    isActionPopoverOpen: false,
                    hasSelectedSnippet: true,
                    availableSnippetActions: allActions,
                    hasMarkedText: false,
                    isActionsButtonFocused: false
                ),
                .confirmSelection
            )
        }

        XCTAssertEqual(
            FloatingPanelKeyRouter.inlineSearchAction(
                keyCode: UInt16(kVK_ANSI_K),
                modifierFlags: [.command, .capsLock],
                isActionPopoverOpen: false,
                hasSelectedSnippet: true,
                availableSnippetActions: allActions,
                hasMarkedText: false,
                isActionsButtonFocused: false
            ),
            .toggleActionPopover
        )
        XCTAssertEqual(
            FloatingPanelKeyRouter.inlineSearchAction(
                keyCode: UInt16(kVK_ANSI_2),
                modifierFlags: [.command, .capsLock],
                isActionPopoverOpen: false,
                hasSelectedSnippet: true,
                availableSnippetActions: allActions,
                hasMarkedText: false,
                isActionsButtonFocused: false
            ),
            .jumpToIndex(1)
        )
        XCTAssertEqual(
            FloatingPanelKeyRouter.inlineSearchAction(
                keyCode: UInt16(kVK_ANSI_E),
                modifierFlags: .command,
                isActionPopoverOpen: false,
                hasSelectedSnippet: true,
                availableSnippetActions: allActions,
                hasMarkedText: false,
                isActionsButtonFocused: false
            ),
            .commitSnippetAction(.edit)
        )

        // Open popover routes menu navigation and consumes unhandled typing keys.
        XCTAssertEqual(
            FloatingPanelKeyRouter.inlineSearchAction(
                keyCode: UInt16(kVK_UpArrow),
                modifierFlags: [],
                isActionPopoverOpen: true,
                hasSelectedSnippet: true,
                availableSnippetActions: allActions,
                hasMarkedText: false,
                isActionsButtonFocused: false
            ),
            .movePopoverSelection(-1)
        )
        XCTAssertEqual(
            FloatingPanelKeyRouter.inlineSearchAction(
                keyCode: UInt16(kVK_DownArrow),
                modifierFlags: [],
                isActionPopoverOpen: true,
                hasSelectedSnippet: true,
                availableSnippetActions: allActions,
                hasMarkedText: false,
                isActionsButtonFocused: false
            ),
            .movePopoverSelection(1)
        )
        XCTAssertEqual(
            FloatingPanelKeyRouter.inlineSearchAction(
                keyCode: UInt16(kVK_Escape),
                modifierFlags: [],
                isActionPopoverOpen: true,
                hasSelectedSnippet: true,
                availableSnippetActions: allActions,
                hasMarkedText: false,
                isActionsButtonFocused: false
            ),
            .closeActionPopover
        )
        XCTAssertEqual(
            FloatingPanelKeyRouter.inlineSearchAction(
                keyCode: UInt16(kVK_Return),
                modifierFlags: [],
                isActionPopoverOpen: true,
                hasSelectedSnippet: true,
                availableSnippetActions: allActions,
                hasMarkedText: false,
                isActionsButtonFocused: false
            ),
            .confirmPopoverSelection
        )
        XCTAssertEqual(
            FloatingPanelKeyRouter.inlineSearchAction(
                keyCode: UInt16(kVK_Delete),
                modifierFlags: .command,
                isActionPopoverOpen: true,
                hasSelectedSnippet: true,
                availableSnippetActions: allActions,
                hasMarkedText: false,
                isActionsButtonFocused: false
            ),
            .commitSnippetAction(.delete)
        )
        for leakedKey in [UInt16(kVK_ANSI_A), UInt16(kVK_ANSI_1), UInt16(kVK_Space)] {
            XCTAssertEqual(
                FloatingPanelKeyRouter.inlineSearchAction(
                    keyCode: leakedKey,
                    modifierFlags: [],
                    isActionPopoverOpen: true,
                    hasSelectedSnippet: true,
                    availableSnippetActions: allActions,
                    hasMarkedText: false,
                    isActionsButtonFocused: false
                ),
                .consume
            )
        }
    }

    // MARK: - Panel focus loops, async preview focus, and VoiceOver/AX integration

    func testPreviewPanelAsyncGenerationFocusesVisibleControlAndBuildsClosedKeyViewLoop() throws {
        var deliverCompletion: (@Sendable (Result<String, AITransformError>) -> Void)?

        AIPreviewPanel.present(
            input: "Original input text",
            kind: .rewrite,
            sourceApp: nil,
            onReplace: { _, _ in },
            generationRunner: { _, _, _, _, _, _, completion in
                deliverCompletion = completion
                return AITransformDiscardHandle.unattached()
            }
        )

        let panel = try openKeyablePanel()
        XCTAssertFalse(panel.autorecalculatesKeyViewLoop)

        let initialResponder = try XCTUnwrap(panel.firstResponder as? NSView)
        XCTAssertFalse(initialResponder.isHiddenOrHasHiddenAncestor)
        XCTAssertFalse(initialResponder is NSTextView)

        let waitingStart = try XCTUnwrap(panel.initialFirstResponder)
        let waitingLoop = walkKeyViewLoop(from: waitingStart)
        assertClosedKeyViewLoop(waitingLoop)
        for view in waitingLoop {
            XCTAssertFalse(view.isHiddenOrHasHiddenAncestor)
        }

        try XCTUnwrap(deliverCompletion)(.success("Updated output text"))
        spin(0.05)

        XCTAssertTrue(panel.firstResponder is NSTextView)
        let readyStart = try XCTUnwrap(panel.initialFirstResponder)
        let readyLoop = walkKeyViewLoop(from: readyStart)
        assertClosedKeyViewLoop(readyLoop)
        XCTAssertTrue(readyLoop.contains(where: { $0 is NSTextView }))

        let diffButton = try button(action: "diffTapped", in: panel)
        diffButton.performClick(nil)
        let views = descendants(of: try XCTUnwrap(panel.contentView))
        let diffModeControl = try XCTUnwrap(views.compactMap { $0 as? NSSegmentedControl }.first)
        let diffLoop = walkKeyViewLoop(from: try XCTUnwrap(panel.initialFirstResponder))
        assertClosedKeyViewLoop(diffLoop)
        XCTAssertTrue(diffLoop.contains(where: { $0 === diffModeControl }))

        panel.makeFirstResponder(diffModeControl)
        XCTAssertTrue(FloatingPanelKeyRouter.isFocusedButtonOrPopup(panel.firstResponder))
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
                isActivableControlFocused: FloatingPanelKeyRouter.isFocusedButtonOrPopup(panel.firstResponder)
            ),
            .activateFocusedControl
        )
    }

    func testActionPanelBuildsClosedKeyViewLoopAndPostsCoalescedVoiceOverAnnouncements() throws {
        let loc = LocalizationManager.shared
        var announcements: [(String, NSAccessibilityPriorityLevel)] = []

        AIActionPanel.present(
            input: "Some selected text",
            source: .live,
            loc: loc,
            modelUnavailable: nil,
            onPick: { _, _ in },
            onAnnouncement: { message, priority in
                announcements.append((message, priority))
            }
        )

        spin(0.05)
        let panel = try openKeyablePanel()
        XCTAssertFalse(panel.autorecalculatesKeyViewLoop)

        let content = try XCTUnwrap(panel.contentView)
        let views = descendants(of: content)
        let searchField = try XCTUnwrap(views.compactMap { $0 as? NSSearchField }.first)
        let loop = walkKeyViewLoop(from: searchField)
        assertClosedKeyViewLoop(loop)
        XCTAssertTrue(loop.contains(where: { $0 === searchField }))

        searchField.stringValue = loc.s(AITransformKind.proofread.localizationKey)
        searchField.delegate?.controlTextDidChange?(
            Notification(name: NSControl.textDidChangeNotification, object: searchField)
        )
        spin(0.35)
        XCTAssertFalse(announcements.isEmpty)
        let tableView = try XCTUnwrap(views.compactMap { $0 as? NSTableView }.first)
        XCTAssertEqual(
            announcements.last?.0,
            VoiceOverAnnouncementCoordinator.resultsCountMessage(tableView.numberOfRows, localization: loc)
        )

        announcements.removeAll()
        searchField.stringValue = "zzzz-unmatched-ai-action-query"
        searchField.delegate?.controlTextDidChange?(
            Notification(name: NSControl.textDidChangeNotification, object: searchField)
        )
        spin(0.35)
        XCTAssertTrue(
            announcements.last?.0.contains(loc.s("ai.palette.empty")) == true,
            "Expected empty-state VoiceOver announcement"
        )
    }

    func testInlineSearchPanelBuildsClosedKeyViewLoopAndExposesPopoverAccessibilityStates() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let suite = "DevType.InlineSearchAXTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }

        let snippet = SnippetModel(
            title: "Greeting Snippet",
            triggerKeyword: ";hello",
            replacementText: "Hello world",
            updatedAt: Date()
        )
        let file = directory.appendingPathComponent("snippets.json")
        try JSONEncoder().encode(SnippetDocument(snippets: [snippet])).write(to: file)
        let store = SnippetStore(
            location: .init(fileURL: file, expectsExistingLibrary: true),
            deviceDefaults: defaults,
            localSupportDirectory: directory,
            secretStore: SecretStore(backing: InMemorySecretBackingStore())
        )

        let loc = LocalizationManager.shared
        InlineSearchPanel.open(store: store, loc: loc, mode: .insert) { _, _, _ in }

        let deadline = Date().addingTimeInterval(SelectionReader.readBudgetSeconds + 2)
        while !InlineSearchPanel.isOpen, Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        XCTAssertTrue(InlineSearchPanel.isOpen)
        spin(0.2)

        let panel = try XCTUnwrap(
            NSApp.windows
                .compactMap { $0 as? NSPanel }
                .first { $0.isVisible && $0.canBecomeKey && $0.contentView is AdaptivePanelContainer }
        )
        XCTAssertFalse(panel.autorecalculatesKeyViewLoop)

        let views = descendants(of: try XCTUnwrap(panel.contentView))
        let searchField = try XCTUnwrap(
            views.compactMap { $0 as? NSTextField }.first { $0.isEditable }
        )
        searchField.stringValue = ";hello"
        searchField.delegate?.controlTextDidChange?(
            Notification(name: NSControl.textDidChangeNotification, object: searchField)
        )
        spin(0.05)

        let actionsButton = try XCTUnwrap(
            views.compactMap { $0 as? NSButton }
                .first { $0.action == NSSelectorFromString("toggleActionPopover") }
        )
        XCTAssertFalse(actionsButton.isHidden)
        let loop = walkKeyViewLoop(from: searchField)
        assertClosedKeyViewLoop(loop)
        XCTAssertTrue(loop.contains(where: { $0 === actionsButton }))
        XCTAssertFalse(actionsButton.isAccessibilityExpanded())

        actionsButton.performClick(nil)
        XCTAssertTrue(actionsButton.isAccessibilityExpanded())

        let updatedViews = descendants(of: try XCTUnwrap(panel.contentView))
        let menuView = try XCTUnwrap(updatedViews.first { $0.accessibilityRole() == .menu })
        XCTAssertEqual(menuView.accessibilityLabel(), loc.s("search.hint.actions"))

        let menuItems = updatedViews.filter { $0.accessibilityRole() == .menuItem }
        XCTAssertFalse(menuItems.isEmpty)
        XCTAssertTrue(menuItems[0].isAccessibilitySelected())
        for item in menuItems.dropFirst() {
            XCTAssertFalse(item.isAccessibilitySelected())
        }

        actionsButton.performClick(nil)
        XCTAssertFalse(actionsButton.isAccessibilityExpanded())
    }
}
