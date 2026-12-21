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

    private func assertClosedKeyViewLoop(startingAt initial: NSView) {
        var visited: [ObjectIdentifier] = []
        var current: NSView? = initial
        while let view = current {
            let id = ObjectIdentifier(view)
            if visited.contains(id) {
                XCTAssertEqual(id, ObjectIdentifier(initial), "Key-view loop must close back to initial view")
                break
            }
            XCTAssertFalse(view.isHiddenOrHasHiddenAncestor, "Key-view loop must exclude hidden views")
            if let control = view as? NSControl {
                XCTAssertTrue(control.isEnabled, "Key-view loop must exclude disabled controls")
            }
            visited.append(id)
            current = view.nextKeyView
            XCTAssertLessThan(visited.count, 64, "Key-view loop must terminate")
        }
        XCTAssertGreaterThan(visited.count, 1, "Key-view loop should include multiple visible controls")
    }

    // MARK: - Unified ModalSheetKeyboardPolicy floating-panel contracts

    func testUnifiedPolicyIgnoresCapsLockAndNumericPadAcrossFloatingPanels() throws {
        XCTAssertEqual(
            ModalSheetKeyboardPolicy.normalizedModifiers([.command, .capsLock, .numericPad]),
            .command
        )
        XCTAssertTrue(
            ModalSheetKeyboardPolicy.normalizedModifiers([.capsLock, .function]).isEmpty
        )

        let panel = FormKeyablePanel(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 200),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )

        var triggeredShortcuts: [ModalSheetShortcut] = []
        var submittedCount = 0
        let previewHandlers = ModalSheetKeyboardHandlers(
            submitWithEvent: { _ in
                submittedCount += 1
                return true
            },
            shortcut: { shortcut, _ in
                triggeredShortcuts.append(shortcut)
                return true
            }
        )

        XCTAssertEqual(
            ModalSheetKeyboardPolicy.aiPreview.resolveKeyEquivalent(
                try keyEvent(keyCode: UInt16(kVK_ANSI_R), characters: "R", modifiers: [.command, .capsLock]),
                in: panel,
                handlers: previewHandlers
            ),
            .handled
        )
        XCTAssertEqual(
            ModalSheetKeyboardPolicy.aiPreview.resolveKeyEquivalent(
                try keyEvent(keyCode: UInt16(kVK_ANSI_C), characters: "C", modifiers: [.command, .capsLock]),
                in: panel,
                handlers: previewHandlers
            ),
            .handled
        )
        XCTAssertEqual(
            ModalSheetKeyboardPolicy.aiPreview.resolveKeyEquivalent(
                try keyEvent(keyCode: UInt16(kVK_Return), characters: "\r", modifiers: [.capsLock]),
                in: panel,
                handlers: previewHandlers
            ),
            .handled
        )
        XCTAssertEqual(
            ModalSheetKeyboardPolicy.aiPreview.resolveKeyEquivalent(
                try keyEvent(
                    keyCode: UInt16(kVK_ANSI_KeypadEnter),
                    characters: "\r",
                    modifiers: [.option, .capsLock, .numericPad]
                ),
                in: panel,
                handlers: previewHandlers
            ),
            .handled
        )
        XCTAssertEqual(triggeredShortcuts, [.retry, .copyAll, .replaceAndCopy])
        XCTAssertEqual(submittedCount, 1)

        var actionShortcuts: [ModalSheetShortcut] = []
        var actionSubmits = 0
        let actionHandlers = ModalSheetKeyboardHandlers(
            submit: { actionSubmits += 1 },
            shortcut: { shortcut, _ in
                actionShortcuts.append(shortcut)
                return true
            },
            isEditingTextField: { false }
        )
        XCTAssertEqual(
            ModalSheetKeyboardPolicy.aiActionPalette.resolveKeyEquivalent(
                try keyEvent(keyCode: UInt16(kVK_Return), characters: "\r", modifiers: [.capsLock]),
                in: panel,
                handlers: actionHandlers
            ),
            .handled
        )
        XCTAssertEqual(
            ModalSheetKeyboardPolicy.aiActionPalette.resolveKeyEquivalent(
                try keyEvent(keyCode: UInt16(kVK_ANSI_2), characters: "2", modifiers: [.capsLock]),
                in: panel,
                handlers: actionHandlers
            ),
            .handled
        )
        XCTAssertEqual(actionSubmits, 1)
        XCTAssertEqual(actionShortcuts, [.quickPick(1)])
    }

    func testPreviewPolicyRespectsActivableControlsIncludingSegmentedControlAndPopup() throws {
        let panel = FormKeyablePanel(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 200),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 200))
        let segmented = NSSegmentedControl(labels: ["Unified", "Split"], trackingMode: .selectOne, target: nil, action: nil)
        let popup = NSPopUpButton(frame: .zero, pullsDown: false)
        popup.addItem(withTitle: "Default")
        let button = NSButton(title: "Diff", target: nil, action: nil)
        container.addSubview(segmented)
        container.addSubview(popup)
        container.addSubview(button)
        panel.contentView = container

        XCTAssertTrue(ModalSheetKeyboardPolicy.isActivableControl(segmented))
        XCTAssertTrue(ModalSheetKeyboardPolicy.isActivableControl(popup))
        XCTAssertTrue(ModalSheetKeyboardPolicy.isActivableControl(button))

        var submitCount = 0
        var activatedControls: [NSControl] = []
        let handlers = ModalSheetKeyboardHandlers(
            submitWithEvent: { _ in
                submitCount += 1
                return true
            },
            willActivateControl: { control, _ in
                activatedControls.append(control)
            }
        )

        let plainReturn = try keyEvent(keyCode: UInt16(kVK_Return), characters: "\r")

        panel.makeFirstResponder(segmented)
        XCTAssertEqual(
            ModalSheetKeyboardPolicy.aiPreview.resolveKeyEquivalent(plainReturn, in: panel, handlers: handlers),
            .deferToTextInput
        )
        XCTAssertEqual(submitCount, 0)

        panel.makeFirstResponder(popup)
        XCTAssertEqual(
            ModalSheetKeyboardPolicy.aiPreview.resolveKeyEquivalent(plainReturn, in: panel, handlers: handlers),
            .deferToTextInput
        )
        XCTAssertEqual(submitCount, 0)

        panel.makeFirstResponder(button)
        XCTAssertEqual(
            ModalSheetKeyboardPolicy.aiPreview.resolveKeyEquivalent(plainReturn, in: panel, handlers: handlers),
            .handled
        )
        XCTAssertEqual(submitCount, 0)
        XCTAssertEqual(activatedControls.count, 1)
        XCTAssertTrue(activatedControls.first === button)
    }

    func testActionPalettePolicyRespectsIMEMarkedTextAndRestrictsBareDigitsWhileEditing() throws {
        let panel = FormKeyablePanel(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 200),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        let textView = MarkedTextStubView(frame: NSRect(x: 0, y: 0, width: 300, height: 120))
        textView.isEditable = true
        textView.simulatedHasMarkedText = true
        panel.contentView = textView
        panel.makeFirstResponder(textView)

        var picked: [Int] = []
        var moves: [Int] = []
        var submits = 0
        var cancels = 0
        let handlers = ModalSheetKeyboardHandlers(
            submit: { submits += 1 },
            cancel: { cancels += 1 },
            shortcut: { shortcut, _ in
                if case .quickPick(let idx) = shortcut {
                    picked.append(idx)
                    return true
                }
                return false
            },
            moveSelection: { delta in
                moves.append(delta)
                return true
            },
            isEditingTextField: { true }
        )

        for (code, chars) in [
            (UInt16(kVK_UpArrow), ""),
            (UInt16(kVK_DownArrow), ""),
            (UInt16(kVK_Return), "\r"),
            (UInt16(kVK_ANSI_KeypadEnter), "\r"),
            (UInt16(kVK_Escape), "\u{1b}"),
            (UInt16(kVK_ANSI_1), "1")
        ] {
            XCTAssertEqual(
                ModalSheetKeyboardPolicy.aiActionPalette.resolveKeyEquivalent(
                    try keyEvent(keyCode: code, characters: chars),
                    in: panel,
                    handlers: handlers
                ),
                .deferToTextInput
            )
        }
        XCTAssertTrue(picked.isEmpty)
        XCTAssertTrue(moves.isEmpty)
        XCTAssertEqual(submits, 0)
        XCTAssertEqual(cancels, 0)

        // Without marked text, bare digits must still pass through while editing searchField/customField,
        // whereas Command+1..9 still quick-picks.
        textView.simulatedHasMarkedText = false
        XCTAssertEqual(
            ModalSheetKeyboardPolicy.aiActionPalette.resolveKeyEquivalent(
                try keyEvent(keyCode: UInt16(kVK_ANSI_3), characters: "3"),
                in: panel,
                handlers: handlers
            ),
            .passthrough
        )
        XCTAssertTrue(picked.isEmpty)

        XCTAssertEqual(
            ModalSheetKeyboardPolicy.aiActionPalette.resolveKeyEquivalent(
                try keyEvent(keyCode: UInt16(kVK_ANSI_3), characters: "3", modifiers: .command),
                in: panel,
                handlers: handlers
            ),
            .handled
        )
        XCTAssertEqual(picked, [2])
    }

    /// Ported from #223's removed FloatingPanelKeyRouter test: with a text selection in the
    /// result, ⌘C belongs to the text system (copy the selection), not to "copy all".
    func testPreviewCommandCWithActiveTextSelectionPassesThroughAndCopiesAllOtherwise() throws {
        AIPreviewPanel.present(
            input: "**bold text**",
            kind: .removeMarkdown,
            sourceApp: nil,
            onReplace: { _, _ in }
        )
        let panel = try openFormKeyablePanel()
        spin(0.05)
        let copyButton = try button(action: "copyTapped", in: panel)
        XCTAssertTrue(copyButton.isEnabled, "A finished local transform must enable Copy")
        let resultView = try XCTUnwrap(
            descendants(of: try XCTUnwrap(panel.contentView))
                .compactMap { $0 as? NSTextView }
                .first { !$0.isHiddenOrHasHiddenAncestor && !$0.string.isEmpty }
        )
        XCTAssertTrue(panel.makeFirstResponder(resultView))
        let commandC = try keyEvent(
            keyCode: UInt16(kVK_ANSI_C),
            characters: "c",
            modifiers: .command,
            windowNumber: panel.windowNumber
        )
        let handler = try XCTUnwrap(panel.shortcutHandler)

        let pasteboard = NSPasteboard.general
        let savedString = pasteboard.string(forType: .string)
        defer {
            pasteboard.clearContents()
            if let savedString { pasteboard.setString(savedString, forType: .string) }
        }
        let sentinel = "sentinel-\(UUID().uuidString)"
        pasteboard.clearContents()
        pasteboard.setString(sentinel, forType: .string)

        resultView.setSelectedRange(NSRange(location: 0, length: 4))
        XCTAssertFalse(
            handler(.copyAll, commandC),
            "⌘C with an active text selection must pass through to the text system"
        )
        XCTAssertEqual(pasteboard.string(forType: .string), sentinel, "Declining ⌘C must not copy anything")

        resultView.setSelectedRange(NSRange(location: 0, length: 0))
        XCTAssertTrue(handler(.copyAll, commandC), "⌘C without a selection must copy the whole result")
        spin(0.05)
        XCTAssertNotEqual(pasteboard.string(forType: .string), sentinel)
    }

    /// #223's FormKeyablePanel resolves the keyboard policy in both performKeyEquivalent and
    /// keyDown. A key the policy handles must still run its handler exactly once when it is
    /// delivered through AppKit's full event path.
    func testFormKeyablePanelRunsAHandledShortcutOncePerKeyEvent() throws {
        let panel = FormKeyablePanel(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 200),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        panel.keyboardPolicy = .aiActionPalette
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 200))
        let table = NSTableView(frame: NSRect(x: 0, y: 0, width: 320, height: 160))
        root.addSubview(table)
        panel.contentView = root
        var picks: [Int] = []
        panel.shortcutHandler = { shortcut, _ in
            guard case .quickPick(let index) = shortcut else { return false }
            picks.append(index)
            return true
        }
        defer { panel.close() }
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
        XCTAssertTrue(panel.makeFirstResponder(table))

        let digit = try keyEvent(keyCode: UInt16(kVK_ANSI_3), characters: "3", windowNumber: panel.windowNumber)
        NSApp.sendEvent(digit)
        spin(0.02)
        XCTAssertEqual(picks, [2], "A bare digit with the table focused must quick-pick exactly once")
    }

    // MARK: - AIPreviewPanel focus, key-view loop, streaming indicator, and VoiceOver announcements

    func testPreviewPanelSetsInitialFirstResponderOnOpen() throws {
        AIPreviewPanel.present(
            input: "**bold**",
            kind: .removeMarkdown,
            sourceApp: nil,
            onReplace: { _, _ in }
        )

        let panel = try openFormKeyablePanel()
        XCTAssertEqual(panel.keyboardPolicy, .aiPreview)
        XCTAssertFalse(panel.autorecalculatesKeyViewLoop)
        XCTAssertNotNil(panel.firstResponder)
        XCTAssertTrue(panel.firstResponder is NSTextView)
        if let initial = panel.initialFirstResponder {
            assertClosedKeyViewLoop(startingAt: initial)
        } else {
            XCTFail("Expected initialFirstResponder to be set by KeyViewLoopCoordinator")
        }
    }

    func testPreviewPanelFocusesVisibleControlDuringAsyncGenerationAndDiffModeReturnDoesNotReplace() throws {
        var deliverCompletion: (@Sendable (Result<String, AITransformError>) -> Void)?
        var replaceCount = 0

        AIPreviewPanel.present(
            input: "Original input text",
            kind: .rewrite,
            sourceApp: nil,
            onReplace: { _, _ in replaceCount += 1 },
            generationRunner: { _, _, _, _, _, _, completion in
                deliverCompletion = completion
                return AITransformDiscardHandle.unattached()
            }
        )

        let panel = try openFormKeyablePanel()
        let firstResponderView = try XCTUnwrap(panel.firstResponder as? NSView)
        XCTAssertFalse(
            firstResponderView.isHiddenOrHasHiddenAncestor,
            "Opening AIPreviewPanel during async generation must focus a visible control, not hidden textView"
        )
        assertClosedKeyViewLoop(startingAt: try XCTUnwrap(panel.initialFirstResponder))

        try XCTUnwrap(deliverCompletion)(.success("Updated output text"))
        spin(0.05)

        let diffButton = try button(action: "diffTapped", in: panel)
        diffButton.performClick(nil)

        let views = descendants(of: try XCTUnwrap(panel.contentView))
        let diffModeControl = try XCTUnwrap(views.compactMap { $0 as? NSSegmentedControl }.first)
        XCTAssertFalse(diffModeControl.isHiddenOrHasHiddenAncestor)
        XCTAssertTrue(panel.makeFirstResponder(diffModeControl))

        let handled = panel.performKeyEquivalent(with: try keyEvent(keyCode: UInt16(kVK_Return), characters: "\r"))
        XCTAssertFalse(handled, "Return on focused diffModeControl must defer natively instead of triggering Replace")
        XCTAssertEqual(replaceCount, 0)
        XCTAssertTrue(AIPreviewPanel.isOpen)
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

        let panel = try openFormKeyablePanel()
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

        let panel = try openFormKeyablePanel()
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

    // MARK: - AIActionPanel availability, key-view loop, digit guard, and VoiceOver announcements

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
        let panel = try openFormKeyablePanel()
        XCTAssertEqual(panel.keyboardPolicy, .aiActionPalette)
        XCTAssertFalse(panel.autorecalculatesKeyViewLoop)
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
        assertClosedKeyViewLoop(startingAt: searchField)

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

    func testActionPanelDoesNotQuickPickDigitsWhileEditingSearchFieldAndPostsVoiceOverAnnouncements() throws {
        let loc = LocalizationManager.shared
        var pickedActions: [AIActionSelection] = []
        var announcements: [String] = []

        AIActionPanel.present(
            input: "Some selected text",
            source: .live,
            loc: loc,
            onPick: { selection, _ in pickedActions.append(selection) },
            onAnnouncement: { message, _ in announcements.append(message) }
        )

        spin(0.05)
        let panel = try openFormKeyablePanel()
        let views = descendants(of: try XCTUnwrap(panel.contentView))
        let searchField = try XCTUnwrap(views.compactMap { $0 as? NSSearchField }.first)
        XCTAssertTrue(panel.makeFirstResponder(searchField))

        // Bare digit while searchField has an active field editor must NOT fire quick-pick.
        XCTAssertFalse(
            panel.performKeyEquivalent(with: try keyEvent(keyCode: UInt16(kVK_ANSI_1), characters: "1"))
        )
        XCTAssertTrue(pickedActions.isEmpty)
        XCTAssertTrue(AIActionPanel.isOpen)

        // Filtering posts coalesced result count and empty-state announcements.
        searchField.stringValue = "zzzz-no-match-1234"
        NotificationCenter.default.post(name: NSControl.textDidChangeNotification, object: searchField)
        spin(0.35)
        XCTAssertTrue(
            announcements.contains { $0.contains(loc.s("ai.palette.empty")) },
            "Empty filter state must post a VoiceOver announcement"
        )

        announcements.removeAll()
        searchField.stringValue = "proof"
        NotificationCenter.default.post(name: NSControl.textDidChangeNotification, object: searchField)
        spin(0.35)
        XCTAssertFalse(
            announcements.isEmpty,
            "Matching filter results must post a VoiceOver result-count announcement"
        )
    }

    func testActionPanelRendersCommandDigitHintsCleanPlaceholderAndBoundedFooter() throws {
        let loc = LocalizationManager.shared
        AIActionPanel.present(
            input: "Some selected text",
            source: .live,
            loc: loc,
            onPick: { _, _ in }
        )

        spin(0.05)
        let panel = try openFormKeyablePanel()
        let content = try XCTUnwrap(panel.contentView)
        content.layoutSubtreeIfNeeded()
        let views = descendants(of: content)

        // Footer keycap advertises ⌘1–9 (not bare 1-9), uses concise Run copy,
        // truncates labels at the tail, and stays within the panel's trailing margin.
        let keyCaps = views.compactMap { $0 as? KeyCapView }
        let footerQuickCap = try XCTUnwrap(
            keyCaps.first { $0.text == "⌘1–9" },
            "Footer must advertise ⌘1–9 quick-pick hint"
        )
        XCTAssertFalse(
            keyCaps.contains { $0.text == "1-9" },
            "Footer must not advertise bare 1-9 keycap"
        )

        let footerRow = try XCTUnwrap(
            views.compactMap { $0 as? AdaptiveFlowRow }
                .first { $0.identifier == NSUserInterfaceItemIdentifier("ai.palette.footerRow") }
        )
        XCTAssertEqual(footerRow.contentCompressionResistancePriority(for: .horizontal), .defaultLow)
        let footerLabels = descendants(of: footerRow).compactMap { $0 as? NSTextField }
        XCTAssertTrue(
            footerLabels.contains { $0.stringValue == loc.s("search.hint.expand") },
            "Footer must use concise search.hint.expand label"
        )
        XCTAssertFalse(
            footerLabels.contains { $0.stringValue == loc.s("ai.palette.hint.pick") },
            "Footer must not embed verbose ai.palette.hint.pick copy"
        )
        // Keycap glyphs never truncate (they resist compression); the hint text beside them does.
        let capLabels = descendants(of: footerRow)
            .compactMap { $0 as? KeyCapView }
            .flatMap { descendants(of: $0).compactMap { $0 as? NSTextField } }
        XCTAssertEqual(capLabels.count, 3)
        let hintLabels = footerLabels.filter { label in !capLabels.contains { $0 === label } }
        XCTAssertEqual(hintLabels.count, 3)
        for label in hintLabels {
            XCTAssertEqual(label.lineBreakMode, .byTruncatingTail)
        }
        let footerSuperview = try XCTUnwrap(footerRow.superview)
        footerSuperview.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(footerRow.frame.width, 0)
        XCTAssertLessThanOrEqual(
            footerRow.frame.maxX,
            footerSuperview.bounds.maxX - 16 + 0.5,
            "footerRow must stay within the panel trailing margin"
        )

        // Custom instruction field shows clean ai.panel.customPrompt placeholder
        // while retaining ai.palette.hint.pick in VoiceOver help.
        let customField = try XCTUnwrap(
            views.compactMap { $0 as? NSTextField }
                .first { !($0 is NSSearchField) && $0.accessibilityLabel() == loc.s("ai.panel.customPromptLabel") }
        )
        XCTAssertEqual(customField.placeholderString, loc.s("ai.panel.customPrompt"))
        XCTAssertEqual(customField.accessibilityHelp(), loc.s("ai.palette.hint.pick"))

        // First row displays ⌘1 keycap and announces Command-digit shortcut in VoiceOver help.
        let tableView = try XCTUnwrap(views.compactMap { $0 as? NSTableView }.first)
        XCTAssertGreaterThan(tableView.numberOfRows, 0)
        tableView.layoutSubtreeIfNeeded()
        let firstRowCell = try XCTUnwrap(tableView.view(atColumn: 0, row: 0, makeIfNecessary: true))
        let firstRowKeyCap = try XCTUnwrap(descendants(of: firstRowCell).compactMap { $0 as? KeyCapView }.first)
        XCTAssertFalse(firstRowKeyCap.isHidden)
        XCTAssertEqual(firstRowKeyCap.text, "⌘1")
        XCTAssertEqual(firstRowCell.accessibilityHelp(), loc.s("ai.palette.row.axHelp", "⌘1"))

        // Rows beyond index 8 hide the shortcut badge and fall back to axHelpNoShortcut.
        if tableView.numberOfRows > 9 {
            let tenthRowCell = try XCTUnwrap(tableView.view(atColumn: 0, row: 9, makeIfNecessary: true))
            let tenthRowKeyCap = try XCTUnwrap(descendants(of: tenthRowCell).compactMap { $0 as? KeyCapView }.first)
            XCTAssertTrue(tenthRowKeyCap.isHidden)
            XCTAssertEqual(tenthRowCell.accessibilityHelp(), loc.s("ai.palette.row.axHelpNoShortcut"))
        }
    }

    func testActionPanelIsResizableScalesMinimumAt15xPersistsSizeAndPreservesShortcuts() throws {
        let suiteName = "com.devtype.tests.aiActionPanelResize.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let savedTextScale = DevTypeAccessibility.textScaleOverride
        let savedVisibleFrame = WindowContentSizeLock.visibleFrameOverride
        defer {
            AIActionPanel.close()
            AIActionPanel.sizeDefaultsForTesting = nil
            defaults.removePersistentDomain(forName: suiteName)
            WindowContentSizeLock.visibleFrameOverride = savedVisibleFrame
            DevTypeAccessibility.textScaleOverride = savedTextScale
            ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(textScale: savedTextScale ?? 1.0))
        }

        AIActionPanel.sizeDefaultsForTesting = defaults
        WindowContentSizeLock.visibleFrameOverride = NSRect(x: 0, y: 0, width: 1_600, height: 1_000)
        DevTypeAccessibility.textScaleOverride = 1.5
        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(textScale: 1.5))

        var picked: [AIActionSelection] = []
        var cancelCount = 0
        AIActionPanel.present(
            input: "Selected paragraph for resizing test",
            source: .live,
            onPick: { selection, _ in picked.append(selection) },
            onCancel: { cancelCount += 1 }
        )

        spin(0.05)
        let panel = try openFormKeyablePanel()
        XCTAssertTrue(panel.styleMask.contains(.resizable), "AIActionPanel must enable .resizable")
        XCTAssertEqual(panel.keyboardPolicy, .aiActionPalette)

        let expectedMinWidth = ceil(AIActionPanel.baseMinimumContentSize.width * 1.5)
        let expectedMinHeight = ceil(AIActionPanel.baseMinimumContentSize.height * 1.5)
        XCTAssertEqual(panel.contentMinSize.width, expectedMinWidth, accuracy: 1.0)
        XCTAssertEqual(panel.contentMinSize.height, expectedMinHeight, accuracy: 1.0)
        XCTAssertGreaterThanOrEqual(panel.contentLayoutRect.width, expectedMinWidth - 1.0)
        XCTAssertGreaterThanOrEqual(panel.contentLayoutRect.height, expectedMinHeight - 1.0)

        // Simulate user drag-resizing larger and verify persistence across presentations.
        let resized = NSSize(width: expectedMinWidth + 120, height: expectedMinHeight + 90)
        panel.setContentSize(resized)
        NotificationCenter.default.post(name: NSWindow.didResizeNotification, object: panel)
        spin(0.05)

        let content = try XCTUnwrap(panel.contentView)
        content.layoutSubtreeIfNeeded()
        let footerRow = try XCTUnwrap(
            descendants(of: content).compactMap { $0 as? AdaptiveFlowRow }
                .first { $0.identifier == NSUserInterfaceItemIdentifier("ai.palette.footerRow") }
        )
        XCTAssertTrue(content.bounds.contains(footerRow.frame), "Footer hints must remain visible after resize")

        // Cmd+1 shortcut still works while .resizable is enabled.
        let cmd1 = try keyEvent(
            keyCode: UInt16(kVK_ANSI_1),
            characters: "1",
            modifiers: .command,
            windowNumber: panel.windowNumber
        )
        XCTAssertTrue(panel.performKeyEquivalent(with: cmd1))
        XCTAssertEqual(picked.count, 1)
        XCTAssertFalse(AIActionPanel.isOpen)

        // Re-opening restores persisted dimensions and still handles Escape.
        AIActionPanel.present(
            input: "Selected paragraph for resizing test",
            source: .live,
            onPick: { selection, _ in picked.append(selection) },
            onCancel: { cancelCount += 1 }
        )
        spin(0.05)
        let reopened = try openFormKeyablePanel()
        XCTAssertEqual(reopened.contentLayoutRect.width, resized.width, accuracy: 1.0)
        XCTAssertEqual(reopened.contentLayoutRect.height, resized.height, accuracy: 1.0)

        let escape = try keyEvent(
            keyCode: UInt16(kVK_Escape),
            characters: "\u{1b}",
            windowNumber: reopened.windowNumber
        )
        XCTAssertTrue(reopened.performKeyEquivalent(with: escape))
        XCTAssertEqual(cancelCount, 1)
        XCTAssertFalse(AIActionPanel.isOpen)
    }

    func testActionPanelArrowNavigationKeepsSearchFocusAndPostsSelectionAccessibilityNotifications() throws {
        var postedNotifications: [(Any, NSAccessibility.Notification)] = []
        DevTypeAccessibility.accessibilityNotificationObserverForTesting = { element, notification in
            postedNotifications.append((element, notification))
        }
        defer {
            DevTypeAccessibility.accessibilityNotificationObserverForTesting = nil
            AIActionPanel.close()
        }

        AIActionPanel.present(
            input: "Sample text for navigation",
            source: .live,
            onPick: { _, _ in }
        )

        spin(0.05)
        let panel = try openFormKeyablePanel()
        let views = descendants(of: try XCTUnwrap(panel.contentView))
        let searchField = try XCTUnwrap(views.compactMap { $0 as? NSSearchField }.first)
        let tableView = try XCTUnwrap(views.compactMap { $0 as? NSTableView }.first)
        XCTAssertGreaterThan(tableView.numberOfRows, 1)
        XCTAssertTrue(panel.makeFirstResponder(searchField))

        postedNotifications.removeAll()
        let moveHandler = try XCTUnwrap(panel.moveSelectionHandler)
        XCTAssertTrue(moveHandler(1))

        XCTAssertEqual(tableView.selectedRow, 1)
        XCTAssertNotNil(
            searchField.currentEditor(),
            "searchField must remain first responder during arrow navigation"
        )
        XCTAssertTrue(
            postedNotifications.contains { element, notification in
                (element as? NSTableView) === tableView && notification == .selectedRowsChanged
            },
            "Arrow navigation must post .selectedRowsChanged on the action table"
        )
        XCTAssertTrue(
            postedNotifications.contains { element, notification in
                guard notification == .focusedUIElementChanged,
                      let view = element as? NSView else {
                    return false
                }
                return view.accessibilityRole() == .row && !(view.accessibilityLabel() ?? "").isEmpty
            },
            "Arrow navigation must post .focusedUIElementChanged for the newly selected row cell"
        )
    }

    // MARK: - InlineSearchPanel popover Return activation, key trapping, and AX attributes

    func testInlineSearchPanelActionsButtonReturnOpensPopoverTrapsKeysAndExposesAXStates() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-inline-search-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = SnippetStore(fileURL: tempDir.appendingPathComponent("snippets.json"))
        _ = store.saveGroups([
            SnippetGroup(
                name: "General",
                snippets: [
                    SnippetModel(title: "Greeting", triggerKeyword: ":hi", replacementText: "Hello!")
                ]
            )
        ])

        var picks: [InlineSearchPanel.Pick] = []
        InlineSearchPanel.open(store: store, mode: .insert) { pick, _, _ in
            picks.append(pick)
        }
        let deadline = Date().addingTimeInterval(SelectionReader.readBudgetSeconds + 2)
        while !InlineSearchPanel.isOpen, Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        spin(0.05)

        let panel = try openFormKeyablePanel()
        XCTAssertEqual(panel.keyboardPolicy, .inlineSearchPalette)
        XCTAssertFalse(panel.autorecalculatesKeyViewLoop)

        let views = descendants(of: try XCTUnwrap(panel.contentView))
        let searchField = try XCTUnwrap(
            views.compactMap { $0 as? NSTextField }.first { $0.isEditable }
        )
        // With an empty query the command section leads the list (ties keep the canonical
        // commands-first order), so the first selectable row is a command and the snippet
        // actions button stays hidden. Search for the snippet so it is the selected row.
        searchField.stringValue = "Greeting"
        let searchDelegate = try XCTUnwrap(searchField.delegate as? NSControlTextEditingDelegate)
        searchDelegate.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: searchField))
        spin(0.05)

        let actionsButton = try button(action: "toggleActionPopover", in: panel)
        XCTAssertFalse(actionsButton.isHidden)
        XCTAssertFalse(actionsButton.isAccessibilityExpanded())
        assertClosedKeyViewLoop(startingAt: searchField)

        // Pressing Return on focused actionsButton opens actionPopover instead of committing snippet.
        XCTAssertTrue(panel.makeFirstResponder(actionsButton))
        XCTAssertTrue(panel.performKeyEquivalent(with: try keyEvent(keyCode: UInt16(kVK_Return), characters: "\r")))
        XCTAssertTrue(picks.isEmpty, "Return on focused actionsButton must open popover, not expand snippet")
        XCTAssertTrue(actionsButton.isAccessibilityExpanded())

        let popover = try XCTUnwrap(
            descendants(of: try XCTUnwrap(panel.contentView)).first { $0.accessibilityRole() == .menu }
        )
        XCTAssertFalse(popover.isHidden)
        XCTAssertFalse((popover.accessibilityLabel() ?? "").isEmpty)

        let menuItems = descendants(of: popover).filter { $0.accessibilityRole() == .menuItem }
        guard menuItems.count >= 2 else {
            return XCTFail("Expected at least two action rows in the popover, found \(menuItems.count)")
        }
        XCTAssertTrue(menuItems[0].isAccessibilitySelected())
        XCTAssertFalse(menuItems[1].isAccessibilitySelected())

        // Unhandled keys must be trapped while popover is open and must not reach searchField.
        let queryBefore = searchField.stringValue
        XCTAssertTrue(panel.performKeyEquivalent(with: try keyEvent(keyCode: UInt16(kVK_ANSI_A), characters: "a")))
        XCTAssertEqual(searchField.stringValue, queryBefore)

        // Down arrow moves selection inside popover and updates AX selected states.
        XCTAssertTrue(panel.performKeyEquivalent(with: try keyEvent(keyCode: UInt16(kVK_DownArrow), characters: "")))
        XCTAssertFalse(menuItems[0].isAccessibilitySelected())
        XCTAssertTrue(menuItems[1].isAccessibilitySelected())

        // Escape closes popover without dismissing the panel.
        XCTAssertTrue(panel.performKeyEquivalent(with: try keyEvent(keyCode: UInt16(kVK_Escape), characters: "\u{1b}")))
        XCTAssertTrue(popover.isHidden)
        XCTAssertFalse(actionsButton.isAccessibilityExpanded())
        XCTAssertTrue(InlineSearchPanel.isOpen)
    }

    // MARK: - Presentation state machine, Diff shortcuts, failure recovery, and sandbox undo

    func testPreviewPanelDiffShortcutsToggleDiffAndSwitchModesAndExposeHints() throws {
        let loc = LocalizationManager.shared
        AIPreviewPanel.present(
            input: "**bold** text",
            kind: .removeMarkdown,
            sourceApp: nil,
            onReplace: { _, _ in }
        )

        let panel = try openFormKeyablePanel()
        spin(0.05)
        let content = try XCTUnwrap(panel.contentView)
        let views = descendants(of: content)

        let diffButton = try XCTUnwrap(try button(action: "diffTapped", in: panel) as? CapsuleButton)
        XCTAssertTrue(diffButton.isEnabled)
        XCTAssertEqual(diffButton.shortcutHint, "⌘D")

        let diffModeControl = try XCTUnwrap(views.compactMap { $0 as? NSSegmentedControl }.first)
        XCTAssertEqual(diffModeControl.accessibilityHelp(), "⇧⌘D")

        let diffListView = try XCTUnwrap(views.compactMap { $0 as? AIPreviewDiffListView }.first)
        XCTAssertTrue(diffListView.isHidden)

        // ⌘D enters Unified Diff mode.
        let cmdD = try keyEvent(
            keyCode: UInt16(kVK_ANSI_D),
            characters: "d",
            modifiers: .command,
            windowNumber: panel.windowNumber
        )
        XCTAssertTrue(panel.performKeyEquivalent(with: cmdD))
        XCTAssertFalse(diffListView.isHidden)
        XCTAssertFalse(diffModeControl.isHiddenOrHasHiddenAncestor)
        XCTAssertEqual(diffModeControl.selectedSegment, 0)
        XCTAssertEqual(diffButton.title, loc.s("ai.preview.result"))

        // ⇧⌘D switches from Unified to Split diff mode.
        let shiftCmdD = try keyEvent(
            keyCode: UInt16(kVK_ANSI_D),
            characters: "D",
            modifiers: [.command, .shift],
            windowNumber: panel.windowNumber
        )
        XCTAssertTrue(panel.performKeyEquivalent(with: shiftCmdD))
        XCTAssertTrue(diffListView.isHidden)
        XCTAssertEqual(diffModeControl.selectedSegment, 1)

        // ⇧⌘D switches back to Unified diff mode.
        XCTAssertTrue(panel.performKeyEquivalent(with: shiftCmdD))
        XCTAssertFalse(diffListView.isHidden)
        XCTAssertEqual(diffModeControl.selectedSegment, 0)

        // ⌘D returns to plain result view.
        XCTAssertTrue(panel.performKeyEquivalent(with: cmdD))
        XCTAssertTrue(diffListView.isHidden)
        XCTAssertTrue(diffModeControl.isHiddenOrHasHiddenAncestor)
        XCTAssertEqual(diffButton.title, loc.s("ai.preview.diff"))

        // Non-diffable result (unchanged text) gates both ⌘D and ⇧⌘D.
        AIPreviewPanel.present(
            input: "plain text",
            kind: .removeMarkdown,
            sourceApp: nil,
            onReplace: { _, _ in }
        )
        let unchangedPanel = try openFormKeyablePanel()
        spin(0.05)
        XCTAssertFalse(try button(action: "diffTapped", in: unchangedPanel).isEnabled)
        XCTAssertFalse(
            unchangedPanel.performKeyEquivalent(
                with: try keyEvent(
                    keyCode: UInt16(kVK_ANSI_D),
                    characters: "d",
                    modifiers: .command,
                    windowNumber: unchangedPanel.windowNumber
                )
            )
        )
        XCTAssertFalse(
            unchangedPanel.performKeyEquivalent(
                with: try keyEvent(
                    keyCode: UInt16(kVK_ANSI_D),
                    characters: "D",
                    modifiers: [.command, .shift],
                    windowNumber: unchangedPanel.windowNumber
                )
            )
        )
    }

    func testPreviewPanelEmptyFailureShowsCenteredFailureViewAndFocusesRetryButton() throws {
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

        let panel = try openFormKeyablePanel()
        let content = try XCTUnwrap(panel.contentView)
        let retryButton = try button(action: "retryTapped", in: panel)
        let failureView = try XCTUnwrap(
            descendants(of: content).first { $0.identifier?.rawValue == "ai.preview.failureView" }
        )
        XCTAssertTrue(failureView.isHidden)

        // Transition .loading -> .emptyFailure must show centered failureView and focus retryButton.
        try XCTUnwrap(deliverCompletion)(.failure(.rateLimited))
        spin(until: { !failureView.isHidden })

        XCTAssertFalse(failureView.isHidden)
        XCTAssertTrue(retryButton.isEnabled)
        XCTAssertFalse(try button(action: "replaceTapped", in: panel).isEnabled)
        XCTAssertTrue(
            panel.firstResponder === retryButton,
            "Empty failure must hand focus directly to retryButton"
        )

        // Transition .streaming -> .refusal (.emptyFailure) must also focus retryButton.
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
        let refusalPanel = try openFormKeyablePanel()
        let refusalContent = try XCTUnwrap(refusalPanel.contentView)
        let refusalRetry = try button(action: "retryTapped", in: refusalPanel)
        let refusalFailureView = try XCTUnwrap(
            descendants(of: refusalContent).first { $0.identifier?.rawValue == "ai.preview.failureView" }
        )

        try XCTUnwrap(deliverPartial)("Streamed chunk")
        spin(0.05)
        XCTAssertTrue(refusalFailureView.isHidden)

        try XCTUnwrap(deliverCompletion)(.failure(.refusal))
        spin(until: { !refusalFailureView.isHidden })
        XCTAssertFalse(refusalFailureView.isHidden)
        XCTAssertTrue(
            refusalPanel.firstResponder === refusalRetry,
            "Refusal clearing streamed output must hand focus to retryButton"
        )
    }

    func testPreviewPanelPartialFailureKeepsScrollViewVisibleAboveCompactErrorLabel() throws {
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

        let panel = try openFormKeyablePanel()
        let content = try XCTUnwrap(panel.contentView)
        let views = descendants(of: content)
        let failureView = try XCTUnwrap(
            views.first { $0.identifier?.rawValue == "ai.preview.failureView" }
        )
        let resultTextView = try XCTUnwrap(views.compactMap { $0 as? NSTextView }.first)

        try XCTUnwrap(deliverPartial)("Partial rewrite")
        spin(0.05)
        try XCTUnwrap(deliverCompletion)(.failure(.rateLimited))
        spin(0.05)

        XCTAssertTrue(failureView.isHidden, "Partial failure must not show centered empty-failure view")
        XCTAssertFalse(
            resultTextView.enclosingScrollView?.isHidden ?? true,
            "Partial failure must keep scrollView visible"
        )
        let expectedMessage = AITransformFlow.localizedError(.rateLimited, loc: LocalizationManager.shared)
        let visibleErrorLabels = descendants(of: content)
            .compactMap { $0 as? NSTextField }
            .filter { !$0.isHidden && $0.stringValue == expectedMessage }
        XCTAssertEqual(visibleErrorLabels.count, 1)
        XCTAssertTrue(try button(action: "replaceTapped", in: panel).isEnabled)
        XCTAssertTrue(try button(action: "retryTapped", in: panel).isEnabled)
    }

    func testAISandboxSheetSupportsCommandZAndMenuBarUndoAndClearsOnClose() {
        AIUndoStore.clear()
        AISandboxSheet.dismiss()
        defer {
            AISandboxSheet.dismiss()
            AIUndoStore.clear()
        }

        let originalText = "**bold** sample"
        let transformedText = "bold sample"

        weak var weakSheet: AISandboxSheet?
        autoreleasepool {
            AISandboxSheet.present(
                from: nil,
                initialText: originalText,
                readinessText: "Ready",
                isAIEnabled: true,
                launchTransform: { _, _, onComplete, _ in
                    onComplete(transformedText)
                }
            )
            let sheet = AISandboxSheet.activeControllerForTesting
            weakSheet = sheet
            XCTAssertNotNil(sheet)
            guard let sheet else { return }

            // 1. Accepting a transform registers an NSTextView undo action for ⌘Z.
            sheet.tryTransformTapped()
            XCTAssertEqual(sheet.editorTextView.string, transformedText)
            XCTAssertTrue(sheet.editorTextView.undoManager?.canUndo == true)
            sheet.editorTextView.undoManager?.undo()
            XCTAssertEqual(sheet.editorTextView.string, originalText)

            // 2. Accepting via AIPreviewPanel with .inAppEditor stashes an in-app undo entry
            //    that AppDelegate.performUndoLastAI executes while the sandbox stays open.
            sheet.tryTransformTapped()
            XCTAssertEqual(sheet.editorTextView.string, transformedText)

            AIPreviewPanel.present(
                input: originalText,
                kind: .removeMarkdown,
                sourceApp: nil,
                deliveryContext: .inAppEditor(undoAction: { [weak sheet] in
                    sheet?.undoLastTransformFromMenu()
                }),
                onReplace: { _, _ in }
            )
            let previewPanel = NSApp.windows
                .compactMap { $0 as? FormKeyablePanel }
                .first { $0.isVisible && $0.keyboardPolicy == .aiPreview }
            XCTAssertNotNil(previewPanel)
            if let previewPanel {
                spin(0.05)
                if let replaceBtn = try? button(action: "replaceTapped", in: previewPanel) {
                    replaceBtn.performClick(nil)
                }
            }
            XCTAssertTrue(AIUndoStore.hasUndo)

            let appDelegate = AppDelegate()
            appDelegate.performUndoLastAI(sourceApp: nil)
            XCTAssertEqual(sheet.editorTextView.string, originalText)
            XCTAssertFalse(AIUndoStore.hasUndo)

            // 3. Dismissing AISandboxSheet clears any registered in-app undo entry.
            AIUndoStore.stashInAppEditor(originalText, undoAction: { [weak sheet] in
                sheet?.undoLastTransformFromMenu()
            })
            XCTAssertTrue(AIUndoStore.hasUndo)
            AISandboxSheet.dismiss()
            XCTAssertFalse(AIUndoStore.hasUndo)
            // Let the dismissal's queued main-run-loop work (window close, focus hand-off,
            // announcements) finish; a leak is a retain that survives it, not one pending in it.
            spin(0.1)
        }
        XCTAssertNil(weakSheet, "Closing AISandboxSheet must not retain the controller via AIUndoStore")
    }

    /// "Undo Last AI" from the menu bar must revert the sandbox transform, never an unrelated
    /// action that happens to sit on the window's undo stack.
    func testAISandboxMenuUndoUsesTheEditorsOwnUndoManager() throws {
        AIUndoStore.clear()
        AISandboxSheet.dismiss()
        defer {
            AISandboxSheet.dismiss()
            AIUndoStore.clear()
        }

        final class UnrelatedUndoMarker {
            var fired = false
        }

        let originalText = "**bold** sample"
        let transformedText = "bold sample"
        AISandboxSheet.present(
            from: nil,
            initialText: originalText,
            readinessText: "Ready",
            isAIEnabled: true,
            launchTransform: { _, _, onComplete, _ in
                onComplete(transformedText)
            }
        )
        let sheet = try XCTUnwrap(AISandboxSheet.activeControllerForTesting)
        let window = try XCTUnwrap(sheet.view.window)
        let windowUndoManager = try XCTUnwrap(window.undoManager)

        sheet.tryTransformTapped()
        XCTAssertEqual(sheet.editorTextView.string, transformedText)
        XCTAssertFalse(
            sheet.editorTextView.undoManager === windowUndoManager,
            "the sandbox editor must not share the window's undo stack"
        )

        let marker = UnrelatedUndoMarker()
        windowUndoManager.registerUndo(withTarget: marker) { $0.fired = true }

        sheet.undoLastTransformFromMenu()
        XCTAssertEqual(sheet.editorTextView.string, originalText)
        XCTAssertFalse(marker.fired, "menu undo popped an unrelated window undo action")
        windowUndoManager.removeAllActions(withTarget: marker)
    }
}
