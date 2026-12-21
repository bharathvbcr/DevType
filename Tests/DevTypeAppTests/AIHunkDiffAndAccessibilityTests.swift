import AppKit
import Carbon.HIToolbox
import ExpanderEngine
import XCTest
@testable import DevTypeAppCore

@MainActor
final class AIHunkDiffAndAccessibilityTests: XCTestCase {
    private var previousLanguage: AppLanguage = .system

    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
        previousLanguage = LocalizationManager.shared.language
        LocalizationManager.shared.language = .en
        AIPreviewPanel.close()
        AIActionPanel.close()
        ToastPanel.dismiss()
        AIUndoStore.clear()
        DevTypeAccessibility.announcementObserverForTesting = nil
    }

    override func tearDown() {
        DevTypeAccessibility.announcementObserverForTesting = nil
        AIUndoStore.clear()
        AIPreviewPanel.close()
        AIActionPanel.close()
        ToastPanel.dismiss()
        LocalizationManager.shared.language = previousLanguage
        super.tearDown()
    }

    private func descendants(of view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap { descendants(of: $0) }
    }

    /// Runs the main loop until an async delivery lands, then one more turn for its focus work.
    private func spin(until delivered: () -> Bool) {
        let deadline = Date().addingTimeInterval(3)
        while !delivered(), Date() < deadline {
            spin(0.01)
        }
        spin(0.05)
    }

    private func spin(_ seconds: TimeInterval) {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
    }

    private func openFormKeyablePanel() throws -> FormKeyablePanel {
        try XCTUnwrap(
            NSApp.windows
                .compactMap { $0 as? FormKeyablePanel }
                .first { $0.isVisible && $0.canBecomeKey && ($0.contentView is GlassContainerView || $0.contentView is AdaptivePanelContainer) }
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

    // MARK: - FloatingPanelAccessibilityCoordinator

    func testCoordinatorAssignsTitleAndHandsFocusWhenAsyncContentAppearsWithoutOverridingManualNavigation() {
        let panel = FormKeyablePanel(
            contentRect: NSRect(x: 0, y: 0, width: 420, height: 240),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 420, height: 240))
        let tonePopup = NSPopUpButton(frame: NSRect(x: 10, y: 180, width: 100, height: 26), pullsDown: false)
        tonePopup.addItem(withTitle: "Default")
        let cancelButton = NSButton(title: "Cancel", target: nil, action: nil)
        cancelButton.frame = NSRect(x: 10, y: 10, width: 80, height: 28)
        let resultView = NSTextView(frame: NSRect(x: 10, y: 50, width: 380, height: 120))
        resultView.isEditable = false
        resultView.isSelectable = true
        resultView.isHidden = true

        root.addSubview(tonePopup)
        root.addSubview(resultView)
        root.addSubview(cancelButton)
        panel.contentView = root
        defer { panel.close() }

        let coordinator = FloatingPanelAccessibilityCoordinator()
        coordinator.updateTitle("Rewrite", on: panel)
        XCTAssertEqual(panel.accessibilityTitle(), "Rewrite")

        coordinator.updateKeyViewLoop(
            sections: [[tonePopup], [resultView], [cancelButton]],
            in: panel,
            preferredInitialFirstResponder: resultView
        )
        coordinator.applyInitialFocus(in: panel)
        XCTAssertTrue(panel.firstResponder === tonePopup, "Fallback focus must land on tonePopup while result is hidden")

        // Case 1: user stays on fallback tonePopup -> completion hands focus to resultView.
        resultView.isHidden = false
        coordinator.updateKeyViewLoop(
            sections: [[tonePopup], [resultView], [cancelButton]],
            in: panel,
            preferredInitialFirstResponder: resultView
        )
        XCTAssertTrue(panel.firstResponder === resultView, "Async completion must hand focus from tonePopup to resultView")

        // Case 2: user manually moves to cancelButton during loading -> completion preserves focus.
        resultView.isHidden = true
        coordinator.updateKeyViewLoop(
            sections: [[tonePopup], [resultView], [cancelButton]],
            in: panel,
            preferredInitialFirstResponder: resultView
        )
        XCTAssertTrue(panel.firstResponder === tonePopup)
        XCTAssertTrue(panel.makeFirstResponder(cancelButton))

        resultView.isHidden = false
        coordinator.updateKeyViewLoop(
            sections: [[tonePopup], [resultView], [cancelButton]],
            in: panel,
            preferredInitialFirstResponder: resultView
        )
        XCTAssertTrue(
            panel.firstResponder === cancelButton,
            "Async completion must not override manual user navigation performed while loading"
        )
    }

    func testPreviewPanelAsyncCompletionHandsFocusFromTonePopupToResultView() throws {
        let loc = LocalizationManager.shared
        var deliverCompletion: (@Sendable (Result<String, AITransformError>) -> Void)?

        AIPreviewPanel.present(
            input: "Original input text",
            kind: .rewrite,
            sourceApp: nil,
            // The tone menu exists only in the full layout; a short input opens compact.
            layoutMode: .expanded,
            onReplace: { _, _ in },
            generationRunner: { _, _, _, _, _, _, completion in
                deliverCompletion = completion
                return AITransformDiscardHandle.unattached()
            }
        )

        let panel = try openFormKeyablePanel()
        XCTAssertEqual(panel.accessibilityTitle(), loc.s(AITransformKind.rewrite.localizationKey))
        XCTAssertTrue(panel.firstResponder is NSPopUpButton, "During async loading, focus starts on tonePopup")

        try XCTUnwrap(deliverCompletion)(.success("Updated output text"))
        spin(until: { AIPreviewPanel.activeResultTextForTesting == "Updated output text" })

        XCTAssertTrue(
            panel.firstResponder is NSTextView,
            "When async generation completes without manual navigation, focus must hand off to the result view"
        )
    }

    func testCompactPreviewKeepsFocusOnAVisibleControlAndHandsItToTheResult() throws {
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

        let panel = try openFormKeyablePanel()
        XCTAssertEqual(AIPreviewPanel.activeLayoutModeForTesting, .compact)
        let loadingFocus = try XCTUnwrap(panel.firstResponder as? NSView)
        XCTAssertFalse(loadingFocus.isHiddenOrHasHiddenAncestor, "Focus must not sit on a hidden control")

        try XCTUnwrap(deliverCompletion)(.success("Updated output text"))
        spin(until: { AIPreviewPanel.activeResultTextForTesting == "Updated output text" })

        XCTAssertTrue(panel.firstResponder is NSTextView, "Focus must hand off to the result view")
    }

    func testPreviewPanelAsyncCompletionPreservesManualNavigationToCancelButton() throws {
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

        let panel = try openFormKeyablePanel()
        let cancelButton = try button(action: "cancelTapped", in: panel)
        XCTAssertTrue(panel.makeFirstResponder(cancelButton))

        try XCTUnwrap(deliverCompletion)(.success("Updated output text"))
        spin(0.05)

        XCTAssertTrue(
            panel.firstResponder === cancelButton,
            "Async completion must preserve focus when the user manually navigated during loading"
        )
    }

    // MARK: - AIPreviewDiffListView keyboard navigation, KeyViewLoopCoordinator, and announcements

    func testDiffListViewNavigatesHunksPreservesPreviewShortcutsAndAnnouncesEachHunk() throws {
        let loc = LocalizationManager.shared
        var announcements: [(String, NSAccessibilityPriorityLevel)] = []
        var copied: [String] = []
        var replaced: [String] = []

        AIPreviewPanel.present(
            input: "The quick brown fox jumps over the lazy dog",
            kind: .rewrite,
            sourceApp: nil,
            clipboardWriter: { text in
                copied.append(text)
                return true
            },
            onReplace: { text, _ in
                replaced.append(text)
            },
            generationRunner: { _, _, _, _, _, _, completion in
                completion(.success("The fast red fox leaps over the sleepy dog"))
                return AITransformDiscardHandle.unattached()
            },
            onAnnouncement: { message, priority in
                announcements.append((message, priority))
            }
        )

        spin(0.05)
        let panel = try openFormKeyablePanel()
        let content = try XCTUnwrap(panel.contentView)
        let diffButton = try button(action: "diffTapped", in: panel)
        // The stubbed result is delivered through DispatchQueue.main.async; on a busy host it
        // is not always applied inside the 50 ms spin, and Diff stays disabled until it is.
        let resultDeadline = Date().addingTimeInterval(5)
        while !diffButton.isEnabled && Date() < resultDeadline { spin(0.01) }
        XCTAssertTrue(diffButton.isEnabled, "the stubbed result never reached the preview panel")
        diffButton.performClick(nil)
        content.layoutSubtreeIfNeeded()

        let diffList = try XCTUnwrap(
            descendants(of: content)
                .compactMap { $0 as? AIPreviewDiffListView }
                .first { !$0.isHiddenOrHasHiddenAncestor }
        )
        XCTAssertEqual(diffList.hunks.count, 3)
        XCTAssertEqual(diffList.selectedHunkIndex, 0)

        // Row cells use dtApplyAccessibility to expose hunk index, removed text, and added text.
        diffList.tableView.layoutSubtreeIfNeeded()
        let firstCell = try XCTUnwrap(diffList.tableView.view(atColumn: 0, row: 0, makeIfNecessary: true))
        XCTAssertTrue(firstCell.isAccessibilityElement())
        XCTAssertEqual(firstCell.accessibilityRole(), .row)
        XCTAssertEqual(
            firstCell.accessibilityLabel(),
            AIPreviewWordDiff.accessibilityDescription(for: diffList.hunks[0], loc: loc)
        )

        // Focus diffList.tableView and verify it participates in KeyViewLoopCoordinator.
        XCTAssertTrue(panel.makeFirstResponder(diffList.tableView))
        XCTAssertNotNil(diffList.tableView.nextKeyView)

        // Step down and back up between hunks and verify clear VoiceOver announcements.
        announcements.removeAll()
        XCTAssertTrue(diffList.moveSelection(delta: 1))
        XCTAssertEqual(diffList.selectedHunkIndex, 1)
        XCTAssertEqual(
            announcements.last?.0,
            AIPreviewWordDiff.accessibilityDescription(for: diffList.hunks[1], loc: loc)
        )

        XCTAssertTrue(diffList.moveSelection(delta: -1))
        XCTAssertEqual(diffList.selectedHunkIndex, 0)
        XCTAssertEqual(
            announcements.last?.0,
            AIPreviewWordDiff.accessibilityDescription(for: diffList.hunks[0], loc: loc)
        )

        // ModalSheetKeyboardPolicy.aiPreview shortcuts must still work while diffList.tableView has focus.
        let copyEvent = try keyEvent(
            keyCode: UInt16(kVK_ANSI_C),
            characters: "c",
            modifiers: .command,
            windowNumber: panel.windowNumber
        )
        XCTAssertTrue(panel.performKeyEquivalent(with: copyEvent))
        XCTAssertEqual(copied, ["The fast red fox leaps over the sleepy dog"])

        let returnEvent = try keyEvent(
            keyCode: UInt16(kVK_Return),
            characters: "\r",
            windowNumber: panel.windowNumber
        )
        XCTAssertTrue(panel.performKeyEquivalent(with: returnEvent))
        XCTAssertEqual(replaced, ["The fast red fox leaps over the sleepy dog"])
    }

    // MARK: - CapsuleButton, spinner label, and Copied toast confirmation

    func testCapsuleButtonKeepsCleanAccessibilityLabelAndMapsShortcutHintToHelp() {
        let button = CapsuleButton(
            title: "Replace",
            shortcutHint: "↩",
            symbol: "checkmark",
            style: .primary
        )
        XCTAssertEqual(button.title, "Replace")
        XCTAssertEqual(button.accessibilityLabel(), "Replace")
        XCTAssertEqual(button.accessibilityHelp(), "↩")
        XCTAssertFalse(button.accessibilityLabel()?.contains("↩") ?? true)

        button.shortcutHint = nil
        XCTAssertNil(button.accessibilityHelp())
    }

    func testPreviewPanelFooterButtonsPrimarySpinnerAndCopyConfirmationAreAccessible() throws {
        let loc = LocalizationManager.shared
        var announcements: [(String, NSAccessibilityPriorityLevel)] = []
        var observedGlobalAnnouncements: [String] = []
        DevTypeAccessibility.announcementObserverForTesting = { message, _ in
            observedGlobalAnnouncements.append(message)
        }

        AIPreviewPanel.present(
            input: "**bold**",
            kind: .removeMarkdown,
            sourceApp: nil,
            clipboardWriter: { _ in true },
            onReplace: { _, _ in },
            onAnnouncement: { message, priority in
                announcements.append((message, priority))
            }
        )

        let panel = try openFormKeyablePanel()
        let views = descendants(of: try XCTUnwrap(panel.contentView))

        // Primary spinner must be labeled with ai.preview.waiting.
        let primarySpinner = try XCTUnwrap(
            views.compactMap { $0 as? NSProgressIndicator }
                .first { $0.identifier?.rawValue != "ai.preview.streamingIndicator" }
        )
        XCTAssertEqual(primarySpinner.accessibilityLabel(), loc.s("ai.preview.waiting"))

        // Footer CapsuleButtons must omit shortcut glyphs from accessibilityLabel and map them to help.
        let cancelButton = try XCTUnwrap(try button(action: "cancelTapped", in: panel) as? CapsuleButton)
        XCTAssertEqual(cancelButton.accessibilityLabel(), loc.s("common.cancel"))
        XCTAssertEqual(cancelButton.accessibilityHelp(), "⎋")

        let retryButton = try XCTUnwrap(try button(action: "retryTapped", in: panel) as? CapsuleButton)
        XCTAssertEqual(retryButton.accessibilityLabel(), loc.s("common.retry"))
        XCTAssertEqual(retryButton.accessibilityHelp(), "⌘R")

        let copyButton = try XCTUnwrap(try button(action: "copyTapped", in: panel) as? CapsuleButton)
        XCTAssertEqual(copyButton.accessibilityLabel(), loc.s("ai.preview.copy"))
        XCTAssertEqual(copyButton.accessibilityHelp(), "⌘C")

        let replaceAndCopyButton = try XCTUnwrap(try button(action: "replaceAndCopyTapped", in: panel) as? CapsuleButton)
        XCTAssertEqual(replaceAndCopyButton.accessibilityLabel(), loc.s("ai.preview.replaceAndCopy"))
        XCTAssertEqual(replaceAndCopyButton.accessibilityHelp(), "⌥↩")

        let replaceButton = try XCTUnwrap(try button(action: "replaceTapped", in: panel) as? CapsuleButton)
        XCTAssertEqual(replaceButton.accessibilityLabel(), loc.s("ai.preview.replace"))
        XCTAssertEqual(replaceButton.accessibilityHelp(), "↩")

        // copyTapped announces localized "Copied" confirmation.
        copyButton.performClick(nil)
        XCTAssertEqual(announcements.last?.0, loc.s("ai.preview.copied"))
        XCTAssertTrue(observedGlobalAnnouncements.contains(loc.s("ai.preview.copied")))
    }

    // MARK: - AIActionPanel title, persistent field labels, unavailable help, and empty-state hint

    func testActionPanelExposesTitlePersistentFieldLabelsUnavailableHelpAndEmptyHint() throws {
        let loc = LocalizationManager.shared
        AIActionPanel.present(
            input: "Selected text",
            source: .live,
            loc: loc,
            modelUnavailable: .appleIntelligenceNotEnabled,
            onPick: { _, _ in }
        )

        spin(0.05)
        let panel = try openFormKeyablePanel()
        XCTAssertEqual(panel.accessibilityTitle(), loc.s("ai.palette.title"))

        let views = descendants(of: try XCTUnwrap(panel.contentView))
        let searchField = try XCTUnwrap(views.compactMap { $0 as? NSSearchField }.first)
        XCTAssertEqual(searchField.accessibilityLabel(), loc.s("ai.panel.searchLabel"))
        let expectedReason = AITransformFlow.localizedAvailability(.appleIntelligenceNotEnabled, loc: loc)
        XCTAssertEqual(searchField.accessibilityHelp(), expectedReason)

        let customField = try XCTUnwrap(
            views.compactMap { $0 as? NSTextField }
                .first { !($0 is NSSearchField) && $0.placeholderString == loc.s("ai.palette.customUnavailable") }
        )
        XCTAssertEqual(customField.accessibilityLabel(), loc.s("ai.panel.customPromptLabel"))
        XCTAssertTrue(customField.accessibilityHelp()?.contains(loc.s("ai.palette.customUnavailable")) ?? false)
        XCTAssertTrue(customField.accessibilityHelp()?.contains(expectedReason) ?? false)

        let emptyState = try XCTUnwrap(
            views.first {
                $0.accessibilityRole() == .group
                    && ($0.accessibilityLabel()?.contains(loc.s("ai.palette.empty")) ?? false)
            }
        )
        XCTAssertTrue(
            emptyState.accessibilityLabel()?.contains(loc.s("ai.palette.emptyHint")) ?? false,
            "emptyState accessibilityLabel must expose ai.palette.emptyHint alongside ai.palette.empty"
        )
        XCTAssertEqual(emptyState.accessibilityHelp(), loc.s("ai.palette.emptyHint"))
    }

    // MARK: - Spoken performUndoLastAI feedback

    func testPerformUndoLastAIEmitsSpokenConfirmationForRestoredAndEmptyStacks() {
        let loc = LocalizationManager.shared
        var announcements: [String] = []
        DevTypeAccessibility.announcementObserverForTesting = { message, _ in
            announcements.append(message)
        }
        // Restoring with no source app refuses delivery and records that refusal process-wide,
        // which turns every later AppDelegate's status menu to "needs attention". Leave the
        // shared coordinator and the announcement hook as this test found them.
        let priorOutcome = PermissionCoordinator.shared.lastRecordedInjectOutcome
        addTeardownBlock {
            DevTypeAccessibility.announcementObserverForTesting = nil
            if priorOutcome == nil {
                PermissionCoordinator.shared.clearLastInjectOutcome()
            }
        }

        let appDelegate = AppDelegate()

        // Empty undo stack announces ai.undo.empty.
        appDelegate.performUndoLastAI(sourceApp: nil)
        XCTAssertTrue(
            announcements.contains(loc.s("ai.undo.empty")),
            "Empty undo stack must emit localized spoken feedback"
        )

        // Failed external undo (missing source app) preserves AIUndoStore and must not announce restored.
        announcements.removeAll()
        AIUndoStore.stash("Original sentence before AI rewrite", transformedText: "Rewritten sentence")
        appDelegate.performUndoLastAI(sourceApp: nil)
        XCTAssertFalse(
            announcements.contains(loc.s("ai.undo.restored")),
            "Failed external undo delivery must not emit restored confirmation"
        )
        XCTAssertTrue(AIUndoStore.hasUndo, "Failed external undo must preserve AIUndoStore")

        // Confirmed undo (in-app editor) consumes AIUndoStore and announces ai.undo.restored.
        announcements.removeAll()
        AIUndoStore.stashInAppEditor("Original sentence before AI rewrite") {}
        appDelegate.performUndoLastAI(sourceApp: nil)
        // A toast is spoken when it is shown, and this one queues behind the previous outcome.
        let deadline = Date().addingTimeInterval(8)
        while !announcements.contains(loc.s("ai.undo.restored")), Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
        XCTAssertTrue(
            announcements.contains(loc.s("ai.undo.restored")),
            "Restoring from AI undo stack must emit localized spoken feedback"
        )
        XCTAssertFalse(AIUndoStore.hasUndo)
    }
}
