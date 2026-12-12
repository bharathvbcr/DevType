import AppKit
import Carbon.HIToolbox
import ExpanderEngine
import XCTest
@testable import DevTypeAppCore

@MainActor
final class AIPanelAccessibilityAndAlertTests: XCTestCase {
    private var previousLanguage: AppLanguage = .system

    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
        previousLanguage = LocalizationManager.shared.language
        LocalizationManager.shared.language = .en
        AIPreviewPanel.close()
        AIActionPanel.close()
        DevTypeNonModalAlert.closeAllForTesting()
        DevTypeAlert.presenterOverride = nil
    }

    override func tearDown() {
        AIPreviewPanel.close()
        AIActionPanel.close()
        DevTypeNonModalAlert.closeAllForTesting()
        DevTypeAlert.presenterOverride = nil
        LocalizationManager.shared.language = previousLanguage
        super.tearDown()
    }

    // MARK: - Helpers

    private func descendants(of view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap { descendants(of: $0) }
    }

    private func openGlassPanel() throws -> NSPanel {
        try XCTUnwrap(
            NSApp.windows
                .compactMap { $0 as? NSPanel }
                .first { $0.isVisible && $0.canBecomeKey && $0.contentView is GlassContainerView }
        )
    }

    private func keyEvent(
        window: NSWindow,
        keyCode: Int,
        characters: String = "",
        charactersIgnoringModifiers: String = "",
        modifiers: NSEvent.ModifierFlags = []
    ) throws -> NSEvent {
        try XCTUnwrap(
            NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: modifiers,
                timestamp: 0,
                windowNumber: window.windowNumber,
                context: nil,
                characters: characters,
                charactersIgnoringModifiers: charactersIgnoringModifiers,
                isARepeat: false,
                keyCode: UInt16(keyCode)
            )
        )
    }

    private func drainMainQueue() {
        RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.05))
    }

    // MARK: - AIPreviewPanel

    func testPreviewPanelAssignsInitialFirstResponderOnOpen() throws {
        AIPreviewPanel.present(
            input: "**hello**",
            kind: .removeMarkdown,
            sourceApp: nil,
            clipboardWriter: { _ in true },
            onReplace: { _, _ in }
        )

        let panel = try openGlassPanel()
        let content = try XCTUnwrap(panel.contentView)
        let textView = try XCTUnwrap(descendants(of: content).compactMap { $0 as? NSTextView }.first)

        XCTAssertTrue(panel.initialFirstResponder === textView)
        XCTAssertTrue(panel.firstResponder === textView)
    }

    func testPreviewPanelKeepsCompactStreamingIndicatorVisibleDuringPartialAndHidesOnCompletion() throws {
        var emitPartial: (@Sendable (String?) -> Void)?
        var emitCompletion: (@Sendable (Result<String, AITransformError>) -> Void)?

        AIPreviewPanel.present(
            input: "draft sentence",
            kind: .rewrite,
            sourceApp: nil,
            clipboardWriter: { _ in true },
            onReplace: { _, _ in },
            generationRunner: { _, _, _, _, onPartial, _, completion in
                emitPartial = onPartial
                emitCompletion = completion
                return AITransformDiscardHandle.unattached()
            }
        )

        let panel = try openGlassPanel()
        let content = try XCTUnwrap(panel.contentView)
        let indicators = descendants(of: content).compactMap { $0 as? NSProgressIndicator }
        XCTAssertEqual(indicators.count, 2, "Expected initial prefill spinner plus compact streaming indicator")

        let primarySpinner = indicators[0]
        let streamingSpinner = indicators[1]
        XCTAssertFalse(primarySpinner.isHidden)
        XCTAssertTrue(streamingSpinner.isHidden)

        emitPartial?("Polished")
        drainMainQueue()

        XCTAssertTrue(primarySpinner.isHidden)
        XCTAssertFalse(streamingSpinner.isHidden, "Compact streaming indicator must stay visible during showPartial")

        emitCompletion?(.success("Polished sentence."))
        drainMainQueue()

        XCTAssertTrue(primarySpinner.isHidden)
        XCTAssertTrue(streamingSpinner.isHidden, "Compact streaming indicator must hide on completion")
    }

    func testPreviewPanelKeyMonitorHandlesCapsLockFocusedButtonsAndSelectedCopy() throws {
        var copiedTexts: [String] = []
        var replacedTexts: [String] = []

        AIPreviewPanel.present(
            input: "# Heading\n\n**bold** body",
            kind: .removeMarkdown,
            sourceApp: nil,
            clipboardWriter: { text in
                copiedTexts.append(text)
                return true
            },
            onReplace: { text, _ in
                replacedTexts.append(text)
            }
        )

        let panel = try openGlassPanel()
        let content = try XCTUnwrap(panel.contentView)
        let views = descendants(of: content)
        let textView = try XCTUnwrap(views.compactMap { $0 as? NSTextView }.first)
        let diffButton = try XCTUnwrap(views.compactMap { $0 as? NSButton }.first {
            $0.action == NSSelectorFromString("diffTapped")
        })

        // 1. Caps Lock + ⌘C copies the full result when nothing is selected in textView.
        textView.setSelectedRange(NSRange(location: 0, length: 0))
        let capsCmdC = try keyEvent(
            window: panel,
            keyCode: kVK_ANSI_C,
            characters: "C",
            charactersIgnoringModifiers: "C",
            modifiers: [.command, .capsLock]
        )
        XCTAssertNil(AIPreviewPanel.handleKeyEventForTesting(capsCmdC))
        XCTAssertEqual(copiedTexts, ["Heading\n\nbold body"])

        // 2. ⌘C passes through to textView when the user has selected text inside it.
        panel.makeFirstResponder(textView)
        textView.setSelectedRange(NSRange(location: 0, length: 7))
        let selectedCmdC = try keyEvent(
            window: panel,
            keyCode: kVK_ANSI_C,
            characters: "c",
            charactersIgnoringModifiers: "c",
            modifiers: [.command]
        )
        XCTAssertNotNil(AIPreviewPanel.handleKeyEventForTesting(selectedCmdC))
        XCTAssertEqual(copiedTexts.count, 1)

        // 3. Return honors a focused button instead of firing Replace.
        panel.makeFirstResponder(diffButton)
        let focusedButtonReturn = try keyEvent(
            window: panel,
            keyCode: kVK_Return,
            characters: "\r",
            charactersIgnoringModifiers: "\r",
            modifiers: [.capsLock]
        )
        XCTAssertNil(AIPreviewPanel.handleKeyEventForTesting(focusedButtonReturn))
        XCTAssertTrue(replacedTexts.isEmpty)
        XCTAssertEqual(diffButton.title, LocalizationManager.shared.s("ai.preview.result"))

        // 4. Return with Caps Lock on textView activates Replace.
        panel.makeFirstResponder(textView)
        let capsReturn = try keyEvent(
            window: panel,
            keyCode: kVK_Return,
            characters: "\r",
            charactersIgnoringModifiers: "\r",
            modifiers: [.capsLock]
        )
        XCTAssertNil(AIPreviewPanel.handleKeyEventForTesting(capsReturn))
        XCTAssertEqual(replacedTexts, ["Heading\n\nbold body"])
    }

    // MARK: - AIActionPanel

    func testActionPanelDisplaysAvailabilityReasonFocusRingsAndAccessibleRows() throws {
        let loc = LocalizationManager.shared
        AIActionPanel.present(
            input: "hello world",
            source: .live,
            loc: loc,
            modelUnavailable: .appleIntelligenceNotEnabled,
            onPick: { _, _ in }
        )

        let panel = try openGlassPanel()
        let content = try XCTUnwrap(panel.contentView)
        content.layoutSubtreeIfNeeded()
        let views = descendants(of: content)

        let expectedReason = AITransformFlow.localizedAvailability(.appleIntelligenceNotEnabled, loc: loc)
        let labels = views.compactMap { $0 as? NSTextField }.map(\.stringValue)
        XCTAssertTrue(labels.contains(expectedReason), "Expected specific availability reason in header")

        let searchField = try XCTUnwrap(views.compactMap { $0 as? NSSearchField }.first)
        XCTAssertEqual(searchField.focusRingType, .default)

        let customField = try XCTUnwrap(views.compactMap { $0 as? NSTextField }.first {
            !($0 is NSSearchField) && $0.isEditable
        })
        XCTAssertEqual(customField.focusRingType, .default)

        let tableView = try XCTUnwrap(views.compactMap { $0 as? NSTableView }.first)
        let rowView = try XCTUnwrap(
            tableView.delegate?.tableView?(tableView, viewFor: tableView.tableColumns.first, row: 0)
        )
        XCTAssertTrue(rowView.isAccessibilityElement())
        XCTAssertEqual(rowView.accessibilityRole(), .row)
        XCTAssertFalse((rowView.accessibilityLabel() ?? "").isEmpty)
        for child in descendants(of: rowView).dropFirst() {
            XCTAssertFalse(child.isAccessibilityElement(), "Row subviews must be hidden from AX")
        }
    }

    func testActionPanelKeyMonitorHandlesCapsLockIMEAndSaveSelectionButton() throws {
        let loc = LocalizationManager.shared
        var picked: AIActionSelection?

        AIActionPanel.present(
            input: "hello world",
            source: .live,
            loc: loc,
            modelUnavailable: nil,
            onPick: { selection, _ in picked = selection }
        )

        let panel = try openGlassPanel()
        let content = try XCTUnwrap(panel.contentView)
        content.layoutSubtreeIfNeeded()
        let views = descendants(of: content)
        let searchField = try XCTUnwrap(views.compactMap { $0 as? NSSearchField }.first)
        let tableView = try XCTUnwrap(views.compactMap { $0 as? NSTableView }.first)
        let saveButton = try XCTUnwrap(views.compactMap { $0 as? NSButton }.first {
            $0.title == loc.s("ai.palette.saveSelection")
        })

        // 1. Caps Lock + Down Arrow navigates the table.
        let capsDown = try keyEvent(
            window: panel,
            keyCode: kVK_DownArrow,
            modifiers: [.capsLock]
        )
        XCTAssertNil(AIActionPanel.handleKeyEventForTesting(capsDown))
        XCTAssertEqual(tableView.selectedRow, 1)

        // 2. Active IME marked text passes Return through without confirming an action.
        panel.makeFirstResponder(searchField)
        if let editor = searchField.currentEditor() as? NSTextView {
            editor.setMarkedText(
                "かん",
                selectedRange: NSRange(location: 2, length: 0),
                replacementRange: NSRange(location: NSNotFound, length: 0)
            )
            let imeReturn = try keyEvent(
                window: panel,
                keyCode: kVK_Return,
                characters: "\r",
                charactersIgnoringModifiers: "\r",
                modifiers: []
            )
            XCTAssertNotNil(AIActionPanel.handleKeyEventForTesting(imeReturn))
            XCTAssertNil(picked)
            editor.unmarkText()
        }

        // 3. Return is not intercepted when saveSelectionButton holds focus.
        panel.makeFirstResponder(saveButton)
        let saveButtonReturn = try keyEvent(
            window: panel,
            keyCode: kVK_Return,
            characters: "\r",
            charactersIgnoringModifiers: "\r",
            modifiers: []
        )
        XCTAssertNotNil(AIActionPanel.handleKeyEventForTesting(saveButtonReturn))
        XCTAssertNil(picked)

        // 4. Return with Caps Lock on searchField confirms the highlighted action.
        panel.makeFirstResponder(searchField)
        let capsReturn = try keyEvent(
            window: panel,
            keyCode: kVK_Return,
            characters: "\r",
            charactersIgnoringModifiers: "\r",
            modifiers: [.capsLock]
        )
        XCTAssertNil(AIActionPanel.handleKeyEventForTesting(capsReturn))
        XCTAssertNotNil(picked)
    }

    // MARK: - Non-modal DevTypeAlert

    func testNonBlockingAlertShowsFullMultiLineMessageAndDismissesWithEscapeAndReturn() throws {
        let longMessage = """
            Secure Input is active, so macOS blocks reading the selection.
            A password field somewhere still has the keyboard — click into a normal text field and try again.
            This third line verifies that long recovery steps are never truncated at two lines.
            """

        var dismissedIndex: Int?
        DevTypeAlert.present(
            title: "Selection Unavailable",
            message: longMessage,
            style: .informational,
            buttons: ["OK"],
            nonBlocking: true
        ) { index in
            dismissedIndex = index
        }

        XCTAssertEqual(DevTypeNonModalAlert.activeAlerts.count, 1)
        let alert = try XCTUnwrap(DevTypeNonModalAlert.activeAlerts.first)
        let content = try XCTUnwrap(alert.panel.contentView)
        let messageLabel = try XCTUnwrap(descendants(of: content).compactMap { $0 as? NSTextField }.first {
            $0.stringValue == longMessage
        })
        XCTAssertEqual(messageLabel.maximumNumberOfLines, 0)

        let escapeEvent = try keyEvent(
            window: alert.panel,
            keyCode: kVK_Escape,
            characters: "\u{1b}",
            charactersIgnoringModifiers: "\u{1b}"
        )
        XCTAssertTrue(alert.panel.performKeyEquivalent(with: escapeEvent))
        XCTAssertTrue(DevTypeNonModalAlert.activeAlerts.isEmpty)
        XCTAssertEqual(dismissedIndex, 0)

        dismissedIndex = nil
        DevTypeAlert.present(
            title: "Selection Unavailable",
            message: longMessage,
            style: .warning,
            buttons: ["OK"],
            nonBlocking: true
        ) { index in
            dismissedIndex = index
        }

        let secondAlert = try XCTUnwrap(DevTypeNonModalAlert.activeAlerts.first)
        let returnEvent = try keyEvent(
            window: secondAlert.panel,
            keyCode: kVK_Return,
            characters: "\r",
            charactersIgnoringModifiers: "\r",
            modifiers: [.capsLock]
        )
        XCTAssertTrue(secondAlert.panel.performKeyEquivalent(with: returnEvent))
        XCTAssertTrue(DevTypeNonModalAlert.activeAlerts.isEmpty)
        XCTAssertEqual(dismissedIndex, 0)
    }
}
