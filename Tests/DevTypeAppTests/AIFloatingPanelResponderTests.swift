import AppKit
import ExpanderEngine
import XCTest
@testable import DevTypeAppCore

@MainActor
final class AIFloatingPanelResponderTests: XCTestCase {
    private var previousLanguage: AppLanguage = .system

    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
        previousLanguage = LocalizationManager.shared.language
        LocalizationManager.shared.language = .en
        AIPreviewPanel.close()
        AIActionPanel.close()
        ToastPanel.dismiss()
        DevTypeAccessibility.announcementObserver = nil
    }

    override func tearDown() {
        AIPreviewPanel.close()
        AIActionPanel.close()
        ToastPanel.dismiss()
        DevTypeAccessibility.announcementObserver = nil
        LocalizationManager.shared.language = previousLanguage
        super.tearDown()
    }

    // MARK: - Source contracts

    func testAIPanelsDoNotRegisterLocalKeyDownMonitors() throws {
        let preview = try SourceTree.text("Sources/DevTypeAppCore/AIPreviewPanel.swift")
        let action = try SourceTree.text("Sources/DevTypeAppCore/AIActionPanel.swift")
        let flow = try SourceTree.text("Sources/DevTypeAppCore/AITransformFlow.swift")

        XCTAssertFalse(
            preview.contains("addLocalMonitorForEvents(matching: .keyDown)"),
            "AIPreviewPanel must route shortcuts through AIFloatingPanel instead of a local keyDown monitor"
        )
        XCTAssertFalse(
            action.contains("addLocalMonitorForEvents(matching: .keyDown)"),
            "AIActionPanel must route shortcuts through AIFloatingPanel and control(_:textView:doCommandBy:)"
        )
        XCTAssertFalse(
            flow.contains("DevTypeAlert.present("),
            "AITransformFlow.softAlert must not fall back to blocking windowless DevTypeAlert.present"
        )
    }

    // MARK: - AIFloatingPanel unit tests

    func testAIFloatingPanelMasksCapsLockAndRespectsIMEComposition() throws {
        let panel = AIFloatingPanel(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 180),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 180))
        let textView = NSTextView(frame: NSRect(x: 0, y: 0, width: 280, height: 100))
        textView.isEditable = true
        root.addSubview(textView)
        panel.contentView = root

        var observedModifiers: NSEvent.ModifierFlags?
        var cancelled = false
        panel.keyEquivalentHandler = { _, significant in
            observedModifiers = significant
            return true
        }
        panel.cancelHandler = {
            cancelled = true
        }

        // Caps Lock + Command must mask down to `.command`.
        let capsCmdR = try keyEvent(
            panel: panel,
            keyCode: 15,
            characters: "R",
            charactersIgnoringModifiers: "R",
            modifiers: [.command, .capsLock]
        )
        XCTAssertTrue(panel.performKeyEquivalent(with: capsCmdR))
        XCTAssertEqual(observedModifiers, .command)

        // Active IME composition (`hasMarkedText()`) must bypass panel shortcut interception.
        observedModifiers = nil
        XCTAssertTrue(panel.makeFirstResponder(textView))
        textView.setMarkedText(
            "にほ",
            selectedRange: NSRange(location: 2, length: 0),
            replacementRange: NSRange(location: NSNotFound, length: 0)
        )
        XCTAssertTrue(textView.hasMarkedText())

        let returnDuringIME = try keyEvent(
            panel: panel,
            keyCode: 36,
            characters: "\r",
            charactersIgnoringModifiers: "\r",
            modifiers: []
        )
        _ = panel.performKeyEquivalent(with: returnDuringIME)
        XCTAssertNil(observedModifiers, "Active IME composition must not invoke keyEquivalentHandler")

        // cancelOperation(_:) routes to cancelHandler.
        panel.cancelOperation(nil)
        XCTAssertTrue(cancelled)
    }

    // MARK: - AIPreviewPanel responder, streaming, and VoiceOver tests

    func testAIPreviewPanelKeyViewLoopCapsLockShortcutsPartialCopyAndFocusedButtonReturn() throws {
        var replaced: [String] = []
        var copied: [String] = []
        var deliverCompletion: (@Sendable (Result<String, AITransformError>) -> Void)?
        var generationStarts = 0

        AIPreviewPanel.present(
            input: "original sentence",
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
                generationStarts += 1
                deliverCompletion = completion
                return AITransformDiscardHandle.unattached()
            }
        )

        let panel = try activeAIFloatingPanel()
        let content = try XCTUnwrap(panel.contentView)
        let views = descendants(of: content)
        let popups = views.compactMap { $0 as? NSPopUpButton }
        let textView = try XCTUnwrap(views.compactMap { $0 as? NSTextView }.first)
        let diffButton = try XCTUnwrap(button(in: views, action: "diffTapped"))
        let retryButton = try XCTUnwrap(button(in: views, action: "retryTapped"))
        let copyButton = try XCTUnwrap(button(in: views, action: "copyTapped"))
        let cancelButton = try XCTUnwrap(button(in: views, action: "cancelTapped"))
        let replaceAndCopyButton = try XCTUnwrap(button(in: views, action: "replaceAndCopyTapped"))
        let replaceButton = try XCTUnwrap(button(in: views, action: "replaceTapped"))

        // Initial first responder and complete cyclic key view loop.
        XCTAssertTrue(panel.initialFirstResponder === popups.first)
        XCTAssertTrue(popups[0].nextKeyView === popups[1])
        XCTAssertTrue(popups[1].nextKeyView === textView)
        XCTAssertTrue(textView.nextKeyView === diffButton)
        XCTAssertTrue(diffButton.nextKeyView === retryButton)
        XCTAssertTrue(retryButton.nextKeyView === copyButton)
        XCTAssertTrue(copyButton.nextKeyView === cancelButton)
        XCTAssertTrue(cancelButton.nextKeyView === replaceAndCopyButton)
        XCTAssertTrue(replaceAndCopyButton.nextKeyView === replaceButton)
        XCTAssertTrue(replaceButton.nextKeyView === popups[0])

        // Finish generation so action buttons become enabled.
        try XCTUnwrap(deliverCompletion)(.success("rewritten text result"))
        spinUntil { replaceButton.isEnabled }
        XCTAssertEqual(textView.string, "rewritten text result")

        // Partial textView selection + ⌘C copies only the selection instead of invoking full Copy.
        XCTAssertTrue(panel.makeFirstResponder(textView))
        textView.setSelectedRange(NSRange(location: 0, length: 9))
        let cmdC = try keyEvent(
            panel: panel,
            keyCode: 8,
            characters: "C",
            charactersIgnoringModifiers: "C",
            modifiers: [.command, .capsLock]
        )
        XCTAssertTrue(panel.performKeyEquivalent(with: cmdC))
        XCTAssertTrue(copied.isEmpty, "Partial selection ⌘C must use NSTextView copy instead of full-result copyTapped")
        XCTAssertEqual(NSPasteboard.general.string(forType: .string), "rewritten")

        // Clearing selection + ⌘C (with Caps Lock) falls back to full Copy.
        textView.setSelectedRange(NSRange(location: 0, length: 0))
        XCTAssertTrue(panel.performKeyEquivalent(with: cmdC))
        XCTAssertEqual(copied, ["rewritten text result"])

        // Focused diffButton + Return toggles diff instead of triggering Replace.
        XCTAssertTrue(panel.makeFirstResponder(diffButton))
        let plainReturn = try keyEvent(
            panel: panel,
            keyCode: 36,
            characters: "\r",
            charactersIgnoringModifiers: "\r",
            modifiers: [.capsLock]
        )
        XCTAssertTrue(panel.performKeyEquivalent(with: plainReturn))
        XCTAssertTrue(replaced.isEmpty, "Return on focused Diff button must not trigger Replace")
        XCTAssertEqual(diffButton.title, LocalizationManager.shared.s("ai.preview.result"))

        // ⌘R under Caps Lock triggers Retry.
        let cmdR = try keyEvent(
            panel: panel,
            keyCode: 15,
            characters: "R",
            charactersIgnoringModifiers: "R",
            modifiers: [.command, .capsLock]
        )
        XCTAssertTrue(panel.performKeyEquivalent(with: cmdR))
        XCTAssertEqual(generationStarts, 2)

        // Complete retry and verify fallback Return (from popup focus) triggers Replace.
        try XCTUnwrap(deliverCompletion)(.success("final rewritten result"))
        spinUntil { replaceButton.isEnabled }
        XCTAssertTrue(panel.makeFirstResponder(popups[0]))
        XCTAssertTrue(panel.performKeyEquivalent(with: plainReturn))
        XCTAssertEqual(replaced, ["final rewritten result"])
    }

    func testAIPreviewPanelStreamingStripAndVoiceOverAnnouncements() throws {
        var announced: [(String, NSAccessibilityPriorityLevel)] = []
        DevTypeAccessibility.announcementObserver = { message, priority in
            announced.append((message, priority))
        }

        var deliverPartial: (@Sendable (String?) -> Void)?
        var deliverCompletion: (@Sendable (Result<String, AITransformError>) -> Void)?

        AIPreviewPanel.present(
            input: "Original text here.",
            kind: .rewrite,
            sourceApp: nil,
            clipboardWriter: { _ in true },
            onReplace: { _, _ in },
            generationRunner: { _, _, _, _, onPartial, _, completion in
                deliverPartial = onPartial
                deliverCompletion = completion
                return AITransformDiscardHandle.unattached()
            }
        )

        let loc = LocalizationManager.shared
        let expectedStart = loc.s("ai.preview.announce.started", loc.s(AITransformKind.rewrite.localizationKey))
        XCTAssertTrue(announced.contains { $0.0 == expectedStart }, "Expected start announcement, got: \(announced)")

        let panel = try activeAIFloatingPanel()
        let views = descendants(of: try XCTUnwrap(panel.contentView))
        let streamingStrip = try XCTUnwrap(views.first {
            $0.accessibilityLabel() == loc.s("ai.preview.streaming")
        })
        let diffButton = try XCTUnwrap(button(in: views, action: "diffTapped"))
        let retryButton = try XCTUnwrap(button(in: views, action: "retryTapped"))

        XCTAssertTrue(streamingStrip.isHidden, "Streaming strip should stay hidden during initial prefill")

        // Streaming partial shows the streaming status strip.
        try XCTUnwrap(deliverPartial)("Updated text")
        spinUntil { !streamingStrip.isHidden }
        XCTAssertFalse(streamingStrip.isHidden, "Streaming strip must remain visible during showPartial")

        // Completion hides the streaming strip and announces completion.
        try XCTUnwrap(deliverCompletion)(.success("Updated text here."))
        spinUntil { retryButton.isEnabled }
        XCTAssertTrue(streamingStrip.isHidden, "Streaming strip must hide in stopPresentingWork()")
        let expectedComplete = loc.s("ai.preview.announce.completed", loc.s(AITransformKind.rewrite.localizationKey))
        XCTAssertTrue(announced.contains { $0.0 == expectedComplete }, "Expected completion announcement")

        // Toggling diff announces both diffShown and resultShown.
        diffButton.performClick(nil)
        XCTAssertTrue(announced.contains { $0.0 == loc.s("ai.preview.announce.diffShown") })
        diffButton.performClick(nil)
        XCTAssertTrue(announced.contains { $0.0 == loc.s("ai.preview.announce.resultShown") })

        // Refusal announces localized refusal at high priority.
        retryButton.performClick(nil)
        try XCTUnwrap(deliverCompletion)(.failure(.refusal))
        spinUntil { retryButton.isEnabled }
        XCTAssertTrue(announced.contains { $0.0 == loc.s("ai.error.refusal") && $0.1 == .high })
    }

    // MARK: - AIActionPanel responder, focus ring, availability, and row accessibility tests

    func testAIActionPanelFocusRingsAvailabilityReasonKeyLoopAndRowAccessibility() throws {
        var picked: AIActionSelection?
        var cancelled = false

        AIActionPanel.present(
            input: "Selected sample text",
            source: .live,
            modelUnavailable: .appleIntelligenceNotEnabled,
            onPick: { selection, _ in picked = selection },
            onCancel: { cancelled = true }
        )

        let panel = try activeAIFloatingPanel()
        let content = try XCTUnwrap(panel.contentView)
        let views = descendants(of: content)
        let searchField = try XCTUnwrap(views.compactMap { $0 as? NSSearchField }.first)
        let customField = try XCTUnwrap(views.compactMap { $0 as? NSTextField }.first {
            !($0 is NSSearchField) && $0.isEditable
        })
        let tableView = try XCTUnwrap(views.compactMap { $0 as? NSTableView }.first)
        let labels = views.compactMap { $0 as? NSTextField }.map(\.stringValue)

        // Default focus rings restored on both fields.
        XCTAssertNotEqual(searchField.focusRingType, .none)
        XCTAssertNotEqual(customField.focusRingType, .none)

        // Specific AIModelAvailability.Reason text is surfaced in the subtitle.
        let expectedReason = AITransformFlow.localizedAvailability(.appleIntelligenceNotEnabled, loc: .shared)
        XCTAssertTrue(
            labels.contains { $0.contains(expectedReason) },
            "Expected subtitle to surface '\(expectedReason)', got: \(labels)"
        )

        // Initial first responder and key view loop.
        XCTAssertTrue(panel.initialFirstResponder === searchField)
        XCTAssertTrue(searchField.nextKeyView === tableView)

        // Collapsed row accessibility on AIActionRowView.
        tableView.reloadData()
        let rowView = try XCTUnwrap(tableView.delegate?.tableView?(tableView, viewFor: nil, row: 0))
        XCTAssertTrue(rowView.isAccessibilityElement())
        XCTAssertEqual(rowView.accessibilityRole(), .row)
        XCTAssertFalse((rowView.accessibilityLabel() ?? "").isEmpty)
        XCTAssertFalse((rowView.accessibilityHelp() ?? "").isEmpty)
        for subview in rowView.subviews {
            XCTAssertFalse(subview.isAccessibilityElement(), "Row subviews must be hidden from AX")
        }

        // Delegate command routing: moveDown, moveUp, cancelOperation.
        let delegate = try XCTUnwrap(searchField.delegate)
        let dummyEditor = NSTextView()
        if tableView.numberOfRows > 1 {
            if tableView.selectedRow < 0 {
                tableView.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
            }
            XCTAssertEqual(
                delegate.control?(searchField, textView: dummyEditor, doCommandBy: #selector(NSResponder.moveDown(_:))),
                true
            )
            XCTAssertEqual(tableView.selectedRow, 1)
            XCTAssertEqual(
                delegate.control?(searchField, textView: dummyEditor, doCommandBy: #selector(NSResponder.moveUp(_:))),
                true
            )
            XCTAssertEqual(tableView.selectedRow, 0)
        }

        // 1-9 quick pick under Caps Lock picks first action.
        let quickOne = try keyEvent(
            panel: panel,
            keyCode: 18,
            characters: "1",
            charactersIgnoringModifiers: "1",
            modifiers: [.capsLock]
        )
        XCTAssertTrue(panel.performKeyEquivalent(with: quickOne))
        XCTAssertNotNil(picked)
        XCTAssertFalse(cancelled)
    }

    func testAIActionPanelCustomFieldAllowsDigitsAndCommandQuickPickStillWorks() throws {
        var picked: AIActionSelection?
        var cancelled = false

        AIActionPanel.present(
            input: "Selected sample text",
            source: .live,
            modelUnavailable: nil,
            onPick: { selection, _ in picked = selection },
            onCancel: { cancelled = true }
        )

        let panel = try activeAIFloatingPanel()
        let views = descendants(of: try XCTUnwrap(panel.contentView))
        let customField = try XCTUnwrap(views.compactMap { $0 as? NSTextField }.first {
            !($0 is NSSearchField) && $0.isEditable
        })

        // Focus customField so its field editor is active (`currentEditor() != nil`).
        XCTAssertTrue(panel.makeFirstResponder(customField))
        XCTAssertNotNil(customField.currentEditor())

        // Plain digit "3" must NOT fire quick pick while composing instructions.
        let plainThree = try keyEvent(
            panel: panel,
            keyCode: 20,
            characters: "3",
            charactersIgnoringModifiers: "3",
            modifiers: []
        )
        XCTAssertFalse(panel.performKeyEquivalent(with: plainThree))
        XCTAssertNil(picked)

        // ⌘1 from customField DOES fire quick pick (even with Caps Lock).
        let cmdOne = try keyEvent(
            panel: panel,
            keyCode: 18,
            characters: "1",
            charactersIgnoringModifiers: "1",
            modifiers: [.command, .capsLock]
        )
        XCTAssertTrue(panel.performKeyEquivalent(with: cmdOne))
        XCTAssertNotNil(picked)
        XCTAssertFalse(cancelled)
    }

    // MARK: - Helpers

    private func activeAIFloatingPanel() throws -> AIFloatingPanel {
        try XCTUnwrap(
            NSApp.windows.compactMap { $0 as? AIFloatingPanel }
                .first { $0.isVisible && $0.contentView is GlassContainerView }
        )
    }

    private func descendants(of view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap { descendants(of: $0) }
    }

    private func button(in views: [NSView], action: String) -> NSButton? {
        views.compactMap { $0 as? NSButton }
            .first { $0.action == NSSelectorFromString(action) }
    }

    private func keyEvent(
        panel: NSWindow,
        keyCode: UInt16,
        characters: String,
        charactersIgnoringModifiers: String,
        modifiers: NSEvent.ModifierFlags
    ) throws -> NSEvent {
        try XCTUnwrap(
            NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: modifiers,
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: panel.windowNumber,
                context: nil,
                characters: characters,
                charactersIgnoringModifiers: charactersIgnoringModifiers,
                isARepeat: false,
                keyCode: keyCode
            )
        )
    }

    private func spinUntil(timeout: TimeInterval = 2.0, condition: () -> Bool) {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return }
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.02))
        }
    }
}
