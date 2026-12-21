import AppKit
import ExpanderEngine
import XCTest
@testable import DevTypeAppCore

@MainActor
final class TriggerConflictPickerPanelTests: XCTestCase {

    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
    }

    private func descendants(of view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap { descendants(of: $0) }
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

    // MARK: - Overlay coordinator lifecycle

    func testConflictPickerOverlayKindAcquiresAndReleasesHoldAndSuspension() {
        let center = NotificationCenter()
        let activationCoordinator = AppActivationPolicyCoordinator(
            currentPolicy: { .accessory },
            applyPolicy: { _ in true },
            notificationCenter: center
        )
        var suspendedReasons: [String] = []
        var externalOrders: [String] = []
        var activateAppCalls = 0

        let coordinator = InteractiveOverlayCoordinator(
            activationCoordinator: activationCoordinator,
            notificationCenter: center,
            sourceAppProvider: { nil },
            suspendMatching: { reason in
                suspendedReasons.append(reason)
                return EventTapEngine.shared.suspendMatching(reason: reason)
            },
            activateApp: { activateAppCalls += 1 },
            orderExternalOverlay: { _, context in externalOrders.append(context) },
            orderInAppOverlay: { _, _ in },
            installDismissWatchers: false
        )

        let panel = coordinator.makePanel(
            contentRect: NSRect(x: 0, y: 0, width: TriggerConflictPickerPanel.panelWidth, height: 220),
            keyboardPolicy: .conflictPicker,
            title: "Choose Snippet"
        )
        let session = coordinator.present(kind: .conflictPicker, panel: panel)

        XCTAssertTrue(panel.styleMask.contains(.nonactivatingPanel))
        XCTAssertEqual(activateAppCalls, 0)
        XCTAssertEqual(externalOrders, ["ConflictPicker"])
        XCTAssertEqual(suspendedReasons, ["TriggerConflictPickerPanel"])
        XCTAssertTrue(activationCoordinator.hasActiveOverlayHold)
        XCTAssertTrue(EventTapEngine.shared.matchingSuspended)

        coordinator.dismiss(sessionID: session.id, kind: .conflictPicker)
        XCTAssertFalse(activationCoordinator.hasActiveOverlayHold)
        XCTAssertFalse(EventTapEngine.shared.matchingSuspended)
    }

    // MARK: - Keyboard-only selection and zero editable text fields

    func testPickerContainsNoEditableTextFieldAndSupportsDigitsArrowsReturnAndEscape() throws {
        let first = SnippetModel(title: "Work Sig", triggerKeyword: ";sig", replacementText: "Best, Alex")
        let second = SnippetModel(title: "Personal Sig", triggerKeyword: ";sig", replacementText: "Cheers, Alex")
        let third = SnippetModel(title: "Short Sig", triggerKeyword: ";sig", replacementText: "—A")

        var selected: [UUID] = []
        var cancelCount = 0

        let controller = TriggerConflictPickerController(
            triggerText: ";sig",
            candidates: [first, second, third],
            groupNamesBySnippetID: [first.id: "Work", second.id: "Personal"],
            onSelect: { selected.append($0.id) },
            onCancel: { cancelCount += 1 }
        )
        let panel = InteractiveOverlayCoordinator.shared.makePanel(
            contentRect: NSRect(x: 0, y: 0, width: TriggerConflictPickerPanel.panelWidth, height: 240),
            keyboardPolicy: .conflictPicker,
            title: "Choose Snippet"
        )
        panel.contentView = controller.view
        panel.submitHandler = { controller.confirmSelection() }
        panel.cancelHandler = { controller.cancelSelection() }
        panel.moveSelectionHandler = { controller.moveSelection(by: $0) }
        panel.shortcutHandler = { shortcut, _ in controller.handleShortcut(shortcut) }
        panel.isEditingTextFieldHandler = { false }
        controller.view.layoutSubtreeIfNeeded()

        // No editable NSTextField may exist in the view hierarchy (avoids field editor & remote text UI).
        let editableFields = descendants(of: controller.view).compactMap { $0 as? NSTextField }.filter(\.isEditable)
        XCTAssertTrue(editableFields.isEmpty, "Conflict picker must contain no editable NSTextField")

        // Arrow down moves selection from 0 -> 1, Return commits candidate 2.
        let downEvent = try keyEvent(keyCode: 125, characters: String(UnicodeScalar(NSDownArrowFunctionKey)!))
        XCTAssertTrue(panel.performKeyEquivalent(with: downEvent))
        XCTAssertEqual(controller.selectedIndex, 1)

        let returnEvent = try keyEvent(keyCode: 36, characters: "\r")
        XCTAssertTrue(panel.performKeyEquivalent(with: returnEvent))
        XCTAssertEqual(selected, [second.id])

        // Bare digit "3" selects the 3rd candidate immediately.
        let digit3 = try keyEvent(keyCode: 20, characters: "3")
        XCTAssertTrue(panel.performKeyEquivalent(with: digit3))
        XCTAssertEqual(selected, [second.id, third.id])

        // Command-1 selects the 1st candidate immediately.
        let cmd1 = try keyEvent(keyCode: 18, characters: "1", modifiers: .command)
        XCTAssertTrue(panel.performKeyEquivalent(with: cmd1))
        XCTAssertEqual(selected, [second.id, third.id, first.id])

        // Escape cancels cleanly.
        let escEvent = try keyEvent(keyCode: 53, characters: "\u{1B}")
        XCTAssertTrue(panel.performKeyEquivalent(with: escEvent))
        XCTAssertEqual(cancelCount, 1)
    }

    // MARK: - Secret masking & VoiceOver labels

    func testSecretSnippetPreviewAndAccessibilityLabelNeverExposePlaintext() {
        var secret = SnippetModel(
            title: "Prod API Key",
            triggerKeyword: ";key",
            replacementText: "sk-live-SUPER-SECRET-TOKEN-9999"
        )
        secret.isSecret = true

        let preview = TriggerConflictPickerController.previewText(for: secret)
        XCTAssertFalse(preview.contains("SUPER-SECRET"), "Secret preview must never expose plaintext")
        XCTAssertTrue(preview.contains(secret.maskedReplacement))

        let axLabel = TriggerConflictPickerController.rowAccessibilityLabel(
            for: secret,
            groupName: "Secrets",
            shortcutNumber: 2
        )
        XCTAssertFalse(axLabel.contains("SUPER-SECRET"), "VoiceOver label must never expose secret plaintext")
        XCTAssertTrue(axLabel.contains("Prod API Key"))
        XCTAssertTrue(axLabel.contains("Secrets"))
    }
}
