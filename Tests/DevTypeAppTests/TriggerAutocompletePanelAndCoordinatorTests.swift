import AppKit
import Carbon.HIToolbox
import ExpanderEngine
import XCTest
@testable import DevTypeAppCore

final class TriggerAutocompletePanelAndCoordinatorTests: XCTestCase {

    private func makeCandidate(
        trigger: String,
        title: String = "",
        preview: String = "Expanded text",
        isSecret: Bool = false
    ) -> TriggerPrefixCandidate {
        TriggerPrefixCandidate(
            snippetID: UUID(),
            trigger: trigger,
            title: title,
            previewText: isSecret ? "" : preview,
            isExactMatch: false,
            isSecret: isSecret,
            isCaseSensitive: false
        )
    }

    // MARK: - TriggerAutocompletePanel

    @MainActor
    func testPanelIsStrictlyNonActivatingAndContainsNoEditableTextFields() {
        let panel = TriggerAutocompletePanel()
        XCTAssertFalse(panel.canBecomeKey)
        XCTAssertFalse(panel.canBecomeMain)
        XCTAssertTrue(panel.ignoresMouseEvents)
        XCTAssertTrue(panel.styleMask.contains(.nonactivatingPanel))

        func assertNoEditableFields(in view: NSView) {
            if let field = view as? NSTextField {
                XCTAssertFalse(field.isEditable, "Autocomplete panel must never contain an editable NSTextField")
            }
            for subview in view.subviews {
                assertNoEditableFields(in: subview)
            }
        }
        if let contentView = panel.contentView {
            assertNoEditableFields(in: contentView)
        }
    }

    @MainActor
    func testPanelAnchorsBelowOrAboveCaretAndFallsBackWhenCaretUnavailable() {
        let panel = TriggerAutocompletePanel()
        let candidates = [
            makeCandidate(trigger: ";sig", title: "Signature"),
            makeCandidate(trigger: ";signoff", title: "Sign-off")
        ]
        let screenRect = CGRect(x: 0, y: 0, width: 1_440, height: 900)
        let screens = [
            CaretAnchorResolver.ScreenDescriptor(
                frame: screenRect,
                visibleFrame: screenRect,
                isPrimary: true
            )
        ]

        // Mid-screen caret -> anchors below caret.
        let midCaret = CGRect(x: 320, y: 500, width: 2, height: 18)
        panel.update(
            candidates: candidates,
            selectedIndex: 0,
            acceptKey: .tabOrReturn,
            showNumberShortcuts: true
        )
        panel.position(anchorRect: midCaret, screens: screens)
        XCTAssertTrue(panel.didAnchorToCaret)
        XCTAssertEqual(panel.lastPlacementEdge, .below)
        XCTAssertLessThan(panel.frame.maxY, midCaret.minY)
        XCTAssertTrue(screenRect.contains(panel.frame))

        // Near-bottom caret -> flips above caret.
        let bottomCaret = CGRect(x: 320, y: 20, width: 2, height: 18)
        panel.update(
            candidates: candidates,
            selectedIndex: 1,
            acceptKey: .tab,
            showNumberShortcuts: false
        )
        panel.position(anchorRect: bottomCaret, screens: screens)
        XCTAssertTrue(panel.didAnchorToCaret)
        XCTAssertEqual(panel.lastPlacementEdge, .above)
        XCTAssertGreaterThan(panel.frame.minY, bottomCaret.maxY)
        XCTAssertEqual(panel.selectedIndex, 1)

        // Missing caret rect -> falls back to top-center positioning without crashing.
        panel.update(
            candidates: candidates,
            selectedIndex: 0,
            acceptKey: .returnKey,
            showNumberShortcuts: true
        )
        panel.position(anchorRect: nil, screens: screens)
        XCTAssertFalse(panel.didAnchorToCaret)
        XCTAssertNil(panel.lastPlacementEdge)
    }

    @MainActor
    func testPanelSecondaryTextMasksSecrets() {
        let secret = makeCandidate(trigger: ";tok", title: "API Token", preview: "should-not-show", isSecret: true)
        XCTAssertEqual(TriggerAutocompletePanel.formattedSecondaryText(for: secret), "API Token · ••••")

        let untitledSecret = makeCandidate(trigger: ";tok", title: "", preview: "should-not-show", isSecret: true)
        XCTAssertEqual(TriggerAutocompletePanel.formattedSecondaryText(for: untitledSecret), "••••")

        let regular = makeCandidate(trigger: ";sig", title: "Signature", preview: "Best regards")
        XCTAssertEqual(TriggerAutocompletePanel.formattedSecondaryText(for: regular), "Signature — Best regards")
    }

    // MARK: - TriggerAutocompleteCoordinator

    @MainActor
    func testCoordinatorNavigatesAcceptsWithConfiguredKeysAndNumberShortcutsAndDismisses() {
        let lock = UnfairLock()
        var accepted: [(UUID, String)] = []
        var currentAcceptKey: TriggerAutocompleteAcceptKey = .tabOrReturn
        var numberShortcutsEnabled = true

        let coordinator = TriggerAutocompleteCoordinator(
            isSecureInputActive: { false },
            isFrontmostAppMuted: { false },
            isModalOverlayActive: { false },
            acceptKeyProvider: { currentAcceptKey },
            numberShortcutsEnabledProvider: { numberShortcutsEnabled },
            anchorResolver: { _, completion in completion(.unavailable(.noFocusedElement)) },
            screensProvider: { [] },
            presentPanel: { _ in },
            expandCandidate: { candidate, prefix, _, _ in
                lock.withLock { accepted.append((candidate.snippetID, prefix)) }
            },
            onBecameActive: {},
            installAppSwitchObserver: false
        )

        let first = makeCandidate(trigger: ";sig", title: "Signature")
        let second = makeCandidate(trigger: ";signoff", title: "Sign-off")
        let third = makeCandidate(trigger: ";site", title: "Website")
        let context = EventTapEngine.FrontmostContext(bundleID: "com.apple.Notes", processID: 123)

        // Inactive coordinator ignores all keys.
        XCTAssertEqual(
            coordinator.handleTapKeyDown(keyCode: Int64(kVK_DownArrow), flags: [], isAutorepeat: false),
            .ignore
        )

        coordinator.present(prefix: ";si", candidates: [first, second, third], context: context)
        XCTAssertTrue(coordinator.isActive)
        XCTAssertEqual(coordinator.currentSelectedIndex, 0)

        // Up/Down navigate and wrap while preserving ringBuffer (.consumeKeepBuffer).
        XCTAssertEqual(
            coordinator.handleTapKeyDown(keyCode: Int64(kVK_DownArrow), flags: [], isAutorepeat: false),
            .consumeKeepBuffer
        )
        XCTAssertEqual(coordinator.currentSelectedIndex, 1)

        XCTAssertEqual(
            coordinator.handleTapKeyDown(keyCode: Int64(kVK_UpArrow), flags: [], isAutorepeat: false),
            .consumeKeepBuffer
        )
        XCTAssertEqual(coordinator.currentSelectedIndex, 0)

        XCTAssertEqual(
            coordinator.handleTapKeyDown(keyCode: Int64(kVK_UpArrow), flags: [], isAutorepeat: false),
            .consumeKeepBuffer
        )
        XCTAssertEqual(coordinator.currentSelectedIndex, 2)

        // Tab-only mode rejects Return, accepts Tab.
        currentAcceptKey = .tab
        XCTAssertEqual(
            coordinator.handleTapKeyDown(keyCode: Int64(kVK_Return), flags: [], isAutorepeat: false),
            .ignore
        )
        XCTAssertEqual(
            coordinator.handleTapKeyDown(keyCode: Int64(kVK_Tab), flags: [], isAutorepeat: false),
            .consumeResetBuffer
        )
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02))
        XCTAssertFalse(coordinator.isActive)
        XCTAssertEqual(lock.withLock { accepted.last?.0 }, third.snippetID)
        XCTAssertEqual(lock.withLock { accepted.last?.1 }, ";si")

        // Command+2 directly accepts the second candidate when enabled.
        coordinator.present(prefix: ";si", candidates: [first, second, third], context: context)
        XCTAssertEqual(
            coordinator.handleTapKeyDown(
                keyCode: Int64(kVK_ANSI_2),
                flags: [.maskCommand],
                isAutorepeat: false
            ),
            .consumeResetBuffer
        )
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02))
        XCTAssertFalse(coordinator.isActive)
        XCTAssertEqual(lock.withLock { accepted.last?.0 }, second.snippetID)

        // Command+1 is ignored when number shortcuts are disabled.
        numberShortcutsEnabled = false
        coordinator.present(prefix: ";si", candidates: [first, second], context: context)
        XCTAssertEqual(
            coordinator.handleTapKeyDown(
                keyCode: Int64(kVK_ANSI_1),
                flags: [.maskCommand],
                isAutorepeat: false
            ),
            .ignore
        )

        // Escape dismisses without leaking to host app.
        XCTAssertEqual(
            coordinator.handleTapKeyDown(keyCode: Int64(kVK_Escape), flags: [], isAutorepeat: false),
            .consumeResetBuffer
        )
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02))
        XCTAssertFalse(coordinator.isActive)
        XCTAssertEqual(coordinator.lastDismissReason, .escapeKey)

        // Mouse down dismisses.
        coordinator.present(prefix: ";si", candidates: [first, second], context: context)
        coordinator.handleTapMouseDown()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02))
        XCTAssertFalse(coordinator.isActive)
        XCTAssertEqual(coordinator.lastDismissReason, .mouseDown)
    }

    /// Typing outruns drawing. Until the panel shows the current list, every key belongs to the app:
    /// Return still sends the message and Tab still completes the path.
    @MainActor
    func testKeysPassThroughUntilThePanelShowsTheCurrentCandidates() {
        var accepted = 0
        var pendingAnchor: ((CaretAnchorResolver.Outcome) -> Void)?
        let coordinator = TriggerAutocompleteCoordinator(
            isSecureInputActive: { false },
            isFrontmostAppMuted: { false },
            isModalOverlayActive: { false },
            acceptKeyProvider: { .tabOrReturn },
            numberShortcutsEnabledProvider: { true },
            anchorResolver: { _, completion in pendingAnchor = completion },
            screensProvider: { [] },
            presentPanel: { _ in },
            expandCandidate: { _, _, _, _ in accepted += 1 },
            onBecameActive: {},
            installAppSwitchObserver: false
        )
        let candidates = [makeCandidate(trigger: "brb"), makeCandidate(trigger: "bridge")]
        let context = EventTapEngine.FrontmostContext(bundleID: "com.apple.Notes", processID: 123)
        func assertKeysPassThrough(_ message: String) {
            for keyCode in [kVK_Return, kVK_Tab, kVK_Escape, kVK_DownArrow] {
                XCTAssertEqual(
                    coordinator.handleTapKeyDown(keyCode: Int64(keyCode), flags: [], isAutorepeat: false),
                    .ignore, message
                )
            }
            XCTAssertEqual(
                coordinator.handleTapKeyDown(
                    keyCode: Int64(kVK_ANSI_1), flags: [.maskCommand], isAutorepeat: false
                ),
                .ignore, message
            )
        }

        coordinator.handleBufferEvent(.updated(prefix: "br", candidates: candidates, context: context))
        assertKeysPassThrough("nothing is drawn yet")
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02))
        assertKeysPassThrough("the caret position is still being resolved")

        pendingAnchor?(.unavailable(.noFocusedElement))
        coordinator.handleBufferEvent(
            .updated(prefix: "bri", candidates: [candidates[1]], context: context)
        )
        assertKeysPassThrough("the panel still shows the list for the shorter prefix")

        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02))
        XCTAssertEqual(
            coordinator.handleTapKeyDown(keyCode: Int64(kVK_Return), flags: [], isAutorepeat: false),
            .consumeResetBuffer
        )
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02))
        XCTAssertEqual(accepted, 1)
    }

    func testProactiveCompletionCoordinatorIsSuppressedWhileTriggerAutocompleteIsActive() {
        let autocompleteActive = LockedValue(true)
        let contextBuilds = LockedValue(0)
        let proactive = ProactiveCompletionCoordinator(
            assembler: ProactiveCompletionContextAssembler(axPrefixReader: { _ in nil }),
            snippetsProvider: {
                contextBuilds.update { $0 += 1 }
                return []
            },
            caretBoundsProvider: { _ in nil },
            presentChip: { _, _ in XCTFail("no completion was generated") },
            dismissChip: {},
            isSuppressedByTriggerAutocomplete: { autocompleteActive.value }
        )
        // A blank tail stops an unsuppressed trigger before it reaches a model.
        let request = ProactiveCompletionScheduleRequest(
            generation: 1,
            typedTail: "",
            frontmostContext: EventTapEngine.FrontmostContext(bundleID: nil, processID: nil)
        )

        proactive.handleScheduledTrigger(request)
        XCTAssertEqual(contextBuilds.value, 0)

        autocompleteActive.update { $0 = false }
        proactive.handleScheduledTrigger(request)
        XCTAssertEqual(contextBuilds.value, 1)
    }

    @MainActor
    func testInteractiveOverlayPresentationDismissesSharedTriggerAutocomplete() {
        let shared = TriggerAutocompleteCoordinator.shared
        let candidate = makeCandidate(trigger: ";sig", title: "Signature")
        let context = EventTapEngine.FrontmostContext(bundleID: "com.apple.Notes", processID: 99)
        shared.present(prefix: ";si", candidates: [candidate], context: context)
        XCTAssertTrue(shared.isActive)

        let center = NotificationCenter()
        let activation = AppActivationPolicyCoordinator(
            currentPolicy: { .accessory },
            applyPolicy: { _ in true },
            notificationCenter: center
        )
        let overlay = InteractiveOverlayCoordinator(
            activationCoordinator: activation,
            notificationCenter: center,
            sourceAppProvider: { nil },
            suspendMatching: { reason in EventTapEngine.shared.suspendMatching(reason: reason) },
            activateApp: {},
            orderExternalOverlay: { _, _ in },
            orderInAppOverlay: { _, _ in },
            installDismissWatchers: false
        )
        let panel = overlay.makePanel(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 240),
            keyboardPolicy: .inlineSearchPalette,
            title: "Search"
        )
        let session = overlay.present(kind: .inlineSearch, panel: panel)
        XCTAssertFalse(shared.isActive, "Opening a modal interactive overlay must dismiss trigger autocomplete")
        overlay.dismiss(sessionID: session.id, kind: .inlineSearch)
    }
}

private final class LockedValue<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value

    init(_ value: Value) {
        stored = value
    }

    var value: Value {
        lock.withLock { stored }
    }

    func update(_ body: (inout Value) -> Void) {
        lock.withLock { body(&stored) }
    }
}
