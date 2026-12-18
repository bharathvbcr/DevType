import AppKit
import Carbon.HIToolbox
import ExpanderEngine
import SourceTreeTestSupport
import XCTest
@testable import DevTypeAppCore

@MainActor
final class ExpansionFeedbackCoordinatorTests: XCTestCase {
    private var savedCancelShortcut: Any?
    private var savedShortcutsDisabled: Any?
    private var savedLanguage: AppLanguage?
    private var previousAnnouncementObserver: ((String, NSAccessibilityPriorityLevel) -> Void)?

    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
        let defaults = UserDefaults.standard
        savedCancelShortcut = defaults.object(forKey: BuiltInHotkey.cancelActiveTask.defaultsKey)
        savedShortcutsDisabled = defaults.object(forKey: HotkeyPreferences.shortcutsDisabledKey)
        defaults.removeObject(forKey: BuiltInHotkey.cancelActiveTask.defaultsKey)
        defaults.removeObject(forKey: HotkeyPreferences.shortcutsDisabledKey)
        savedLanguage = LocalizationManager.shared.language
        LocalizationManager.shared.language = .en
        previousAnnouncementObserver = DevTypeAccessibility.announcementObserverForTesting
        ToastPanel.dismiss()
        ExpansionFeedbackCoordinator.shared.resetStateForTesting()
    }

    override func tearDown() {
        ToastPanel.dismiss()
        ExpansionFeedbackCoordinator.shared.resetStateForTesting()
        DevTypeAccessibility.announcementObserverForTesting = previousAnnouncementObserver
        let defaults = UserDefaults.standard
        if let savedCancelShortcut {
            defaults.set(savedCancelShortcut, forKey: BuiltInHotkey.cancelActiveTask.defaultsKey)
        } else {
            defaults.removeObject(forKey: BuiltInHotkey.cancelActiveTask.defaultsKey)
        }
        if let savedShortcutsDisabled {
            defaults.set(savedShortcutsDisabled, forKey: HotkeyPreferences.shortcutsDisabledKey)
        } else {
            defaults.removeObject(forKey: HotkeyPreferences.shortcutsDisabledKey)
        }
        if let savedLanguage {
            LocalizationManager.shared.language = savedLanguage
        }
        super.tearDown()
    }

    // MARK: - Toast Presentation Speech & Panel Accessibility

    func testQueuedToastStaysSilentUntilPresentedAndDroppedQueuedToastNeverSpeaks() {
        var observed: [(message: String, priority: NSAccessibilityPriorityLevel)] = []
        DevTypeAccessibility.announcementObserverForTesting = { message, priority in
            observed.append((message, priority))
        }

        ToastPanel.show("First toast", tone: .info, preempt: false)
        XCTAssertEqual(observed.count, 1)
        XCTAssertEqual(observed[0].message, "First toast")
        XCTAssertEqual(observed[0].priority, .medium)

        // Second toast is queued behind the first toast's minimum visibility window and must not speak yet.
        ToastPanel.show("Queued toast", tone: .info, preempt: false)
        XCTAssertEqual(observed.count, 1)

        // Preempting drops the queued toast so it never speaks.
        ToastPanel.show("Urgent error", tone: .error, preempt: true)
        XCTAssertEqual(observed.count, 2)
        XCTAssertEqual(observed[1].message, "Urgent error")
        XCTAssertEqual(observed[1].priority, .high)
        XCTAssertFalse(observed.contains { $0.message == "Queued toast" })

        // Dismissing a queued toast also ensures it never speaks.
        ToastPanel.show("Queued then dismissed", tone: .warning, preempt: false)
        XCTAssertEqual(observed.count, 2)
        ToastPanel.dismiss()
        XCTAssertEqual(observed.count, 2)
        XCTAssertFalse(observed.contains { $0.message == "Queued then dismissed" })
    }

    func testToastPanelNonActivatingPanelSetsLocalizedAccessibilityTitleAndLabel() throws {
        let message = "Snippet expanded"
        let detail = "Press ⌘Z to undo"
        ToastPanel.show(message, detail: detail, tone: .success, preempt: true)

        let toast = try XCTUnwrap(visibleToast(containing: message))
        XCTAssertFalse(toast.canBecomeKey)
        XCTAssertFalse(toast.canBecomeMain)
        XCTAssertEqual(
            toast.accessibilityTitle(),
            LocalizationManager.shared.s("ax.toast.panel.title")
        )
        XCTAssertEqual(
            toast.accessibilityLabel(),
            ToastPanel.spokenText(message, detail: detail)
        )
    }

    // MARK: - Delivery Outcome Dispatch (.postedUnverified & Secret Safety)

    func testHandleDeliveryOutcomeAnnouncesPostedUnverifiedWithoutRecordingUsage() {
        var posted: [(message: String, priority: NSAccessibilityPriorityLevel)] = []
        let announcer = ExpansionAccessibilityAnnouncer(
            coordinator: VoiceOverAnnouncementCoordinator(
                coalesceInterval: 0,
                post: { message, priority, _ in
                    posted.append((message, priority))
                },
                schedule: { _, block in
                    block()
                    return {}
                }
            ),
            verbosityProvider: { .all }
        )
        let coordinator = ExpansionFeedbackCoordinator(
            announcer: announcer
        )

        let secretSnippet = SnippetModel(
            title: "Prod AWS Token",
            triggerKeyword: ";aws",
            replacementText: "AKIA-TOP-SECRET-VALUE",
            isSecret: true
        )

        var usageRecorded = 0
        XCTAssertFalse(PermissionCoordinator.InjectOutcome.postedUnverified.isConfirmedSuccess)
        coordinator.handleDeliveryOutcome(.postedUnverified, snippet: secretSnippet) {
            usageRecorded += 1
        }
        XCTAssertEqual(usageRecorded, 0, ".postedUnverified must not record snippet usage.")
        XCTAssertEqual(posted.count, 1)
        XCTAssertEqual(posted[0].priority, .medium)
        XCTAssertEqual(
            posted[0].message,
            LocalizationManager.shared.s("ax.announce.expansion.secretPostedUnverified")
        )
        XCTAssertFalse(posted[0].message.contains("Prod AWS Token"))
        XCTAssertFalse(posted[0].message.contains(";aws"))
        XCTAssertFalse(posted[0].message.contains("AKIA-TOP-SECRET-VALUE"))

        let titledSnippet = SnippetModel(
            title: "Greeting",
            triggerKeyword: ";hi",
            replacementText: "Hello sensitive body"
        )
        coordinator.handleDeliveryOutcome(.postedUnverified, snippet: titledSnippet) {
            usageRecorded += 1
        }
        XCTAssertEqual(usageRecorded, 0)
        XCTAssertEqual(posted.count, 2)
        XCTAssertEqual(posted[1].priority, .medium)
        XCTAssertEqual(
            posted[1].message,
            LocalizationManager.shared.s("ax.announce.expansion.postedUnverifiedWithTitle", "Greeting")
        )
        XCTAssertFalse(posted[1].message.contains("Hello sensitive body"))

        let untitledSnippet = SnippetModel(
            title: "   ",
            triggerKeyword: ";u",
            replacementText: "Body"
        )
        coordinator.handleDeliveryOutcome(.postedUnverified, snippet: untitledSnippet) {
            usageRecorded += 1
        }
        XCTAssertEqual(usageRecorded, 0)
        XCTAssertEqual(posted.count, 3)
        XCTAssertEqual(
            posted[2].message,
            LocalizationManager.shared.s("ax.announce.expansion.postedUnverified")
        )

        coordinator.handleDeliveryOutcome(.succeeded, snippet: titledSnippet) {
            usageRecorded += 1
        }
        coordinator.handleDeliveryOutcome(.degradedAXOnly, snippet: titledSnippet) {
            usageRecorded += 1
        }
        XCTAssertEqual(usageRecorded, 2)

        coordinator.handleDeliveryOutcome(.refused("focus changed"), snippet: titledSnippet) {
            usageRecorded += 1
        }
        coordinator.handleDeliveryOutcome(.failedSilent, snippet: titledSnippet) {
            usageRecorded += 1
        }
        XCTAssertEqual(usageRecorded, 2)
        XCTAssertEqual(posted.last?.priority, .high)
    }

    // MARK: - Error Toast Preemption & Secret Auth Failure Routing

    func testPresentErrorToastEnforcesErrorTonePreemptAndHighPriority() throws {
        var capturedTone: ToastPanel.Tone?
        var capturedPreempt: Bool?
        var capturedAnnounce: Bool?
        let spyCoordinator = ExpansionFeedbackCoordinator(
            toastPresenter: { _, _, _, tone, _, preempt, announce in
                capturedTone = tone
                capturedPreempt = preempt
                capturedAnnounce = announce
            }
        )

        spyCoordinator.presentErrorToast("Authentication failed", detail: "Try again")
        XCTAssertEqual(capturedTone, .error)
        XCTAssertEqual(capturedPreempt, true)
        XCTAssertEqual(capturedAnnounce, true)

        // End-to-end through ToastPanel + DevTypeAccessibility: preempts live toast and uses .high priority.
        var observed: [(message: String, priority: NSAccessibilityPriorityLevel)] = []
        DevTypeAccessibility.announcementObserverForTesting = { message, priority in
            observed.append((message, priority))
        }
        ToastPanel.show("Background info", tone: .info, preempt: false)
        ExpansionFeedbackCoordinator.shared.presentErrorToast("Touch ID failed", detail: "Cancelled")
        XCTAssertEqual(observed.count, 2)
        XCTAssertEqual(observed[1].message, "Touch ID failed. Cancelled")
        XCTAssertEqual(observed[1].priority, .high)

        // Source contract: secret authentication failure in AppDelegate+Delivery routes through presentErrorToast.
        let deliverySource = try SourceTree.text("Sources/DevTypeAppCore/AppDelegate+Delivery.swift")
        let authArm = try XCTUnwrap(
            deliverySource.components(separatedBy: "case .failure(.authenticationFailed").dropFirst().first
        )
        let authBody = authArm.components(separatedBy: "case .").first ?? ""
        XCTAssertTrue(authBody.contains("feedbackCoordinator.presentErrorToast("))
    }

    // MARK: - Cross-Surface HUD / Toast Collision Window

    func testHUDCompletionSpeechSuppressedDuringToastCollisionWindow() {
        var now = Date(timeIntervalSince1970: 1_000)
        var spoken: [(message: String, priority: NSAccessibilityPriorityLevel)] = []
        let coordinator = ExpansionFeedbackCoordinator(
            speechPoster: { message, priority in
                spoken.append((message, priority))
            },
            clock: { now },
            hudToastCollisionWindow: 0.35
        )

        coordinator.announceToast(
            message: "AI transform applied",
            detail: nil,
            tone: .success,
            preempt: false,
            observers: []
        )
        XCTAssertEqual(spoken.count, 1)

        // Inside the collision window: HUD completion announcement is suppressed.
        now = now.addingTimeInterval(0.10)
        coordinator.announceHUDTaskCompleted("AI transform finished")
        XCTAssertEqual(spoken.count, 1)

        // Outside the collision window: HUD completion announcement is spoken normally.
        now = now.addingTimeInterval(0.40)
        coordinator.announceHUDTaskCompleted("AI transform finished")
        XCTAssertEqual(spoken.count, 2)
        XCTAssertEqual(spoken[1].message, "AI transform finished")
        XCTAssertEqual(spoken[1].priority, .medium)
    }

    // MARK: - Global Carbon Cancel Shortcut & Escape Precedence

    func testCancelActiveTaskHotkeyPersistsRespectsDisabledAndCancelsWithoutEventTap() throws {
        XCTAssertEqual(BuiltInHotkey.cancelActiveTask.fallback, .cancelActiveTaskDefault)
        XCTAssertEqual(HotkeyPreferences.cancelActiveTaskShortcut, .cancelActiveTaskDefault)
        XCTAssertEqual(
            DevTypeShortcut.cancelActiveTaskDefault.carbonModifiers,
            UInt32(controlKey | optionKey | cmdKey)
        )
        XCTAssertFalse([
            DevTypeShortcut.inlineSearchDefault,
            DevTypeShortcut.aiPaletteDefault,
            DevTypeShortcut.voiceDefault,
            DevTypeShortcut.speakSelectionDefault
        ].contains(DevTypeShortcut.cancelActiveTaskDefault))

        let shortcut = DevTypeShortcut(
            keyCode: UInt32(kVK_ANSI_K),
            carbonModifiers: UInt32(cmdKey | optionKey)
        )
        HotkeyPreferences.cancelActiveTaskShortcut = shortcut
        XCTAssertEqual(HotkeyPreferences.cancelActiveTaskShortcut, shortcut)

        // Explicitly clearing stores the unbound sentinel and keeps the shortcut nil across reads.
        let manager = HotkeyManager()
        XCTAssertEqual(manager.apply(nil, to: .cancelActiveTask), noErr)
        XCTAssertNil(manager.cancelActiveTaskShortcut)
        XCTAssertNotNil(UserDefaults.standard.data(forKey: BuiltInHotkey.cancelActiveTask.defaultsKey))
        XCTAssertNil(HotkeyPreferences.cancelActiveTaskShortcut)
        XCTAssertFalse(manager.isBuiltInRegistered(.cancelActiveTask))

        // Respects HotkeyPreferences.shortcutsDisabled.
        HotkeyPreferences.shortcutsDisabled = true
        XCTAssertEqual(manager.apply(shortcut, to: .cancelActiveTask), noErr)
        XCTAssertFalse(manager.isBuiltInRegistered(.cancelActiveTask))
        HotkeyPreferences.shortcutsDisabled = false

        HotkeyPreferences.resetCancelActiveTaskShortcut()
        XCTAssertEqual(HotkeyPreferences.cancelActiveTaskShortcut, .cancelActiveTaskDefault)

        // Cancelling topmost active HUD task works without starting EventTapEngine.
        let center = AsyncOperationCenter()
        var cancelledIDs: [UUID] = []
        let firstID = try XCTUnwrap(
            center.begin(
                kind: .aiTransform,
                title: "First Task",
                showsInFloatingHUD: true,
                singleFlight: false,
                onCancel: { cancelledIDs.append(UUID()) }
            )
        )
        var secondCancelled = false
        let secondID = try XCTUnwrap(
            center.begin(
                kind: .aiTransform,
                title: "Second Task",
                showsInFloatingHUD: true,
                singleFlight: false,
                onCancel: { secondCancelled = true }
            )
        )
        XCTAssertTrue(
            ExpansionFeedbackCoordinator.shared.handleCancelActiveTaskHotkey(operationCenter: center)
        )
        XCTAssertTrue(secondCancelled || !cancelledIDs.isEmpty)
        center.finish(id: firstID)
        center.finish(id: secondID)
        XCTAssertFalse(
            ExpansionFeedbackCoordinator.shared.handleCancelActiveTaskHotkey(operationCenter: center)
        )
    }

    func testHandleEscapeKeyPrecedenceDictationSpeechThenHUD() throws {
        let center = AsyncOperationCenter()
        var hudCancelled = false
        let opID = try XCTUnwrap(
            center.begin(
                kind: .aiTransform,
                title: "Running AI…",
                showsInFloatingHUD: true,
                onCancel: { hudCancelled = true }
            )
        )
        defer { center.finish(id: opID) }

        let coordinator = ExpansionFeedbackCoordinator()

        // Dictation takes precedence over speech.
        var speechAsked = false
        XCTAssertTrue(
            coordinator.handleEscapeKey(
                dictationCanceller: { true },
                speechCanceller: { speechAsked = true; return true }
            )
        )
        XCTAssertFalse(speechAsked, "Escape that cancelled dictation must not also stop speech")
        XCTAssertFalse(hudCancelled)

        // Speech is next.
        XCTAssertTrue(
            coordinator.handleEscapeKey(
                dictationCanceller: { false },
                speechCanceller: { true }
            )
        )
        XCTAssertFalse(hudCancelled)

        // The global event tap never claims Escape for a HUD task: returning true would
        // swallow Escape in every app whenever a cancellable task is running. HUD tasks are
        // cancelled by the HUD's local monitor, the cancelActiveTask hotkey and opt-in focus.
        XCTAssertFalse(
            coordinator.handleEscapeKey(
                dictationCanceller: { false },
                speechCanceller: { false }
            )
        )
        XCTAssertFalse(hudCancelled)
        XCTAssertTrue(center.foregroundOperations.contains { $0.id == opID && $0.isCancellable })

        // Off the main thread (where the event tap delivers Escape) the HUD task is not claimed either.
        let offMain = expectation(description: "off-main Escape")
        var offMainResult = true
        DispatchQueue.global().async {
            offMainResult = coordinator.handleEscapeKey(
                dictationCanceller: { false },
                speechCanceller: { false }
            )
            offMain.fulfill()
        }
        wait(for: [offMain], timeout: 5)
        XCTAssertFalse(offMainResult)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertFalse(hudCancelled)
    }

    // MARK: - ActivityStatusHUDPanel Opt-In Keyboard Focus & Key-View Loop

    func testActivityStatusHUDPanelOptInKeyboardFocusAndCancelLoop() throws {
        let center = AsyncOperationCenter()
        let coordinator = ExpansionFeedbackCoordinator()
        let panel = ActivityStatusHUDPanel(
            operationCenter: center,
            feedbackCoordinator: coordinator
        )
        defer { panel.orderOut(nil) }

        // No cancellable tasks: focus is refused and panel remains non-key / non-main.
        XCTAssertFalse(coordinator.focusActivityHUDForKeyboardInteraction(panel))
        XCTAssertFalse(panel.canBecomeKey)
        XCTAssertFalse(panel.canBecomeMain)

        let firstID = try XCTUnwrap(
            center.begin(
                kind: .aiTransform,
                title: "Task One",
                showsInFloatingHUD: true,
                singleFlight: false,
                onCancel: {}
            )
        )
        let secondID = try XCTUnwrap(
            center.begin(
                kind: .aiTransform,
                title: "Task Two",
                showsInFloatingHUD: true,
                singleFlight: false,
                onCancel: {}
            )
        )
        defer {
            center.finish(id: firstID)
            center.finish(id: secondID)
        }

        // Before opt-in focus, panel stays non-activating.
        XCTAssertFalse(panel.canBecomeKey)
        XCTAssertFalse(panel.canBecomeMain)

        XCTAssertTrue(coordinator.focusActivityHUDForKeyboardInteraction(panel))
        XCTAssertTrue(panel.canBecomeKey)
        XCTAssertFalse(panel.canBecomeMain)

        let buttons = panel.focusableCancelButtonsForTesting
        XCTAssertEqual(buttons.count, 2)
        XCTAssertTrue(buttons[0].nextKeyView === buttons[1])
        XCTAssertTrue(buttons[1].nextKeyView === buttons[0])

        // Resigning key immediately drops opt-in key eligibility.
        panel.resignKey()
        XCTAssertFalse(panel.canBecomeKey)
        XCTAssertFalse(panel.canBecomeMain)
    }

    func testReleasingOptInFocusGivesUpKeyStatusAndKeepsTheHUDShowing() throws {
        let center = AsyncOperationCenter()
        let coordinator = ExpansionFeedbackCoordinator()
        let panel = ActivityStatusHUDPanel(
            operationCenter: center,
            feedbackCoordinator: coordinator,
            frontmostApplicationProvider: { nil },
            appActivator: { _ in }
        )
        defer { panel.orderOut(nil) }

        let cancellableID = try XCTUnwrap(
            center.begin(kind: .aiTransform, title: "Cancellable", showsInFloatingHUD: true, onCancel: {})
        )
        let pinnedID = try XCTUnwrap(
            center.begin(kind: .updateCheck, title: "Not cancellable", showsInFloatingHUD: true)
        )
        defer { center.finish(id: pinnedID) }

        XCTAssertTrue(coordinator.focusActivityHUDForKeyboardInteraction(panel))
        guard panel.isKeyWindow else {
            center.finish(id: cancellableID)
            throw XCTSkip("this test host cannot make a non-activating panel key")
        }

        // The last Cancel button goes away while another operation keeps the HUD up: the
        // key-view loop is empty, so the panel must actually stop being key.
        center.finish(id: cancellableID)
        XCTAssertFalse(panel.canBecomeKey)
        XCTAssertFalse(panel.isKeyWindow, "releasing opt-in focus must move key status off the HUD")
        XCTAssertTrue(panel.isVisible, "the HUD still shows the remaining operation")
    }

    func testFocusActivityHUDMenuItemVisibilityAndAction() throws {
        var focusable = false
        var focusRequests = 0
        let delegate = AppDelegate()
        delegate.activityHUDIsFocusable = { focusable }
        delegate.activityHUDKeyboardFocuser = {
            focusRequests += 1
            return true
        }
        delegate.rebuildMenuForTesting()

        let item = try XCTUnwrap(delegate.focusActivityHUDMenuItemForTesting)
        XCTAssertEqual(item.title, LocalizationManager.shared.s("menu.focusActivityHUD"))
        XCTAssertTrue(item.isHidden, "Hidden when no cancellable Activity HUD task is visible")
        XCTAssertEqual(item.action, #selector(AppDelegate.focusActivityHUD(_:)))
        XCTAssertTrue(item.target === delegate)

        focusable = true
        delegate.refreshStatusItemUIForTesting()
        XCTAssertFalse(item.isHidden, "Visible when Activity HUD has a cancellable task")

        let action = try XCTUnwrap(item.action)
        XCTAssertTrue(NSApplication.shared.sendAction(action, to: item.target, from: item))
        XCTAssertEqual(focusRequests, 1)

        focusable = false
        delegate.refreshStatusItemUIForTesting()
        XCTAssertTrue(item.isHidden)
    }

    func testActivityStatusHUDPanelCanFocusRequiresVisibleCancellableOperation() throws {
        let center = AsyncOperationCenter()
        let coordinator = ExpansionFeedbackCoordinator()
        let panel = ActivityStatusHUDPanel(
            operationCenter: center,
            feedbackCoordinator: coordinator
        )
        defer { panel.orderOut(nil) }

        XCTAssertFalse(panel.canFocusForKeyboardInteraction)

        let nonCancellableID = try XCTUnwrap(
            center.begin(
                kind: .updateCheck,
                title: "Checking for Updates…",
                showsInFloatingHUD: true
            )
        )
        defer { center.finish(id: nonCancellableID) }
        XCTAssertFalse(panel.canFocusForKeyboardInteraction)

        let cancellableID = try XCTUnwrap(
            center.begin(
                kind: .aiTransform,
                title: "Running Proofread…",
                showsInFloatingHUD: true,
                onCancel: {}
            )
        )
        XCTAssertTrue(panel.canFocusForKeyboardInteraction)

        center.finish(id: cancellableID)
        XCTAssertFalse(panel.canFocusForKeyboardInteraction)
    }

    func testAnnounceHUDTaskStartedAppendsCancelShortcutOrMenuBarFallback() throws {
        let loc = LocalizationManager.shared
        var spoken: [(message: String, priority: NSAccessibilityPriorityLevel)] = []
        let coordinator = ExpansionFeedbackCoordinator(
            speechPoster: { message, priority in
                spoken.append((message, priority))
            }
        )

        // Default bound shortcut is spoken on task start.
        coordinator.announceHUDTaskStarted("Running Proofread…")
        XCTAssertEqual(spoken.count, 1)
        XCTAssertEqual(
            spoken[0].message,
            "Running Proofread…. \(loc.s("ax.activity.hud.cancelHint.shortcut", DevTypeShortcut.cancelActiveTaskDefault.displayString))"
        )
        XCTAssertEqual(spoken[0].priority, .medium)

        // Explicit unbind falls back to menu-bar guidance.
        HotkeyPreferences.cancelActiveTaskShortcut = nil
        coordinator.announceHUDTaskStarted("Running Proofread…")
        XCTAssertEqual(spoken.count, 2)
        XCTAssertEqual(
            spoken[1].message,
            "Running Proofread…. \(loc.s("ax.activity.hud.cancelHint.menuBar"))"
        )

        // Global shortcuts disabled also falls back to menu-bar guidance even when bound.
        HotkeyPreferences.resetCancelActiveTaskShortcut()
        HotkeyPreferences.shortcutsDisabled = true
        coordinator.announceHUDTaskStarted("Running Proofread…")
        XCTAssertEqual(spoken.count, 3)
        XCTAssertEqual(
            spoken[2].message,
            "Running Proofread…. \(loc.s("ax.activity.hud.cancelHint.menuBar"))"
        )
        HotkeyPreferences.shortcutsDisabled = false

        // Non-cancellable tasks omit the cancel hint.
        coordinator.announceHUDTaskStarted("Checking for Updates…", isCancellable: false)
        XCTAssertEqual(spoken.count, 4)
        XCTAssertEqual(spoken[3].message, "Checking for Updates…")

        // End-to-end through ActivityStatusHUDPanel.apply(operations:).
        spoken.removeAll()
        let center = AsyncOperationCenter()
        let panel = ActivityStatusHUDPanel(
            operationCenter: center,
            loc: loc,
            feedbackCoordinator: coordinator
        )
        defer { panel.orderOut(nil) }

        let opID = try XCTUnwrap(
            center.begin(
                kind: .aiTransform,
                title: "Running Proofread…",
                showsInFloatingHUD: true,
                onCancel: {}
            )
        )
        defer { center.finish(id: opID) }
        XCTAssertEqual(spoken.count, 1)
        XCTAssertTrue(spoken[0].message.contains(DevTypeShortcut.cancelActiveTaskDefault.displayString))
    }

    // MARK: - Preferences UI & Localization Parity

    func testHotkeysPreferencesViewControllerExposesCancelActiveTaskControl() {
        let controller = HotkeysPreferencesViewController()
        _ = controller.view

        XCTAssertNotNil(controller.cancelActiveTaskRecorder)
        XCTAssertNotNil(controller.clearCancelActiveTaskButton)
        XCTAssertEqual(controller.cancelActiveTaskRecorder?.shortcut, .cancelActiveTaskDefault)
        XCTAssertEqual(controller.clearCancelActiveTaskButton?.isEnabled, true)
    }

    func testAllCoordinatorLocalizationKeysExistAcrossAllLanguages() {
        let keys = [
            "home.hotkeys.cancelActiveTask",
            "menu.focusActivityHUD",
            "ax.activity.hud.cancelHint.shortcut",
            "ax.activity.hud.cancelHint.menuBar",
            "ax.toast.panel.title",
            "ax.announce.expansion.postedUnverified",
            "ax.announce.expansion.postedUnverifiedWithTitle",
            "ax.announce.expansion.secretPostedUnverified",
            "prefs.hotkeys.cancelActiveTask",
            "prefs.hotkeys.cancelActiveTask.hint"
        ]
        for language in AppLanguage.concreteCases {
            let table = LocalizationManager.stringTable(for: language)
            for key in keys {
                XCTAssertFalse(table[key]?.isEmpty ?? true, "Missing \(key) in \(language)")
            }
        }
    }

    // MARK: - Helpers

    private func visibleToast(containing text: String) -> NSPanel? {
        for window in NSApp.windows {
            guard let panel = window as? NSPanel, panel.isVisible else { continue }
            if let root = panel.contentView,
               descendants(of: root)
                .compactMap({ $0 as? NSTextField })
                .contains(where: { $0.stringValue == text }) {
                return panel
            }
        }
        return nil
    }

    private func descendants(of view: NSView) -> [NSView] {
        view.subviews + view.subviews.flatMap { descendants(of: $0) }
    }
}
