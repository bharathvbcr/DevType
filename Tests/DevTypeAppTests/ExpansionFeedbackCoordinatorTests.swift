import AppKit
import Carbon.HIToolbox
import ExpanderEngine
import SourceTreeTestSupport
import XCTest
@testable import DevTypeAppCore

@MainActor
final class ExpansionFeedbackCoordinatorTests: XCTestCase {
    private var savedCancelShortcut: Any?
    private var savedFocusHUDShortcut: Any?
    private var savedShortcutsDisabled: Any?
    private var savedExpansionSoundCue: Any?
    private var savedExpansionConfirmationToast: Any?
    private var savedLanguage: AppLanguage?
    private var previousAnnouncementObserver: ((String, NSAccessibilityPriorityLevel) -> Void)?

    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
        let defaults = UserDefaults.standard
        savedCancelShortcut = defaults.object(forKey: BuiltInHotkey.cancelActiveTask.defaultsKey)
        savedFocusHUDShortcut = defaults.object(forKey: BuiltInHotkey.focusActivityHUD.defaultsKey)
        savedShortcutsDisabled = defaults.object(forKey: HotkeyPreferences.shortcutsDisabledKey)
        savedExpansionSoundCue = defaults.object(forKey: ExpansionFeedbackPreferences.soundCueDefaultsKey)
        savedExpansionConfirmationToast = defaults.object(
            forKey: ExpansionFeedbackPreferences.confirmationToastDefaultsKey
        )
        defaults.removeObject(forKey: BuiltInHotkey.cancelActiveTask.defaultsKey)
        defaults.removeObject(forKey: BuiltInHotkey.focusActivityHUD.defaultsKey)
        defaults.removeObject(forKey: HotkeyPreferences.shortcutsDisabledKey)
        defaults.removeObject(forKey: ExpansionFeedbackPreferences.soundCueDefaultsKey)
        defaults.removeObject(forKey: ExpansionFeedbackPreferences.confirmationToastDefaultsKey)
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
        if let savedFocusHUDShortcut {
            defaults.set(savedFocusHUDShortcut, forKey: BuiltInHotkey.focusActivityHUD.defaultsKey)
        } else {
            defaults.removeObject(forKey: BuiltInHotkey.focusActivityHUD.defaultsKey)
        }
        if let savedShortcutsDisabled {
            defaults.set(savedShortcutsDisabled, forKey: HotkeyPreferences.shortcutsDisabledKey)
        } else {
            defaults.removeObject(forKey: HotkeyPreferences.shortcutsDisabledKey)
        }
        if let savedExpansionSoundCue {
            defaults.set(savedExpansionSoundCue, forKey: ExpansionFeedbackPreferences.soundCueDefaultsKey)
        } else {
            defaults.removeObject(forKey: ExpansionFeedbackPreferences.soundCueDefaultsKey)
        }
        if let savedExpansionConfirmationToast {
            defaults.set(
                savedExpansionConfirmationToast,
                forKey: ExpansionFeedbackPreferences.confirmationToastDefaultsKey
            )
        } else {
            defaults.removeObject(forKey: ExpansionFeedbackPreferences.confirmationToastDefaultsKey)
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
        runMainLoop(for: 0.05)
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

    // MARK: - Focus Activity HUD Hotkey, Status Menu & VoiceOver Start Hints

    func testFocusActivityHUDHotkeyPersistsRespectsDisabledAndUpdatesCatalog() {
        XCTAssertNil(BuiltInHotkey.focusActivityHUD.fallback)
        XCTAssertNil(HotkeyPreferences.focusActivityHUDShortcut)

        let shortcut = DevTypeShortcut(
            keyCode: UInt32(kVK_ANSI_F),
            carbonModifiers: UInt32(controlKey | optionKey)
        )
        HotkeyPreferences.focusActivityHUDShortcut = shortcut
        XCTAssertEqual(HotkeyPreferences.focusActivityHUDShortcut, shortcut)

        let boundCatalog = ShortcutReferenceCatalog.make(
            loc: .shared,
            inlineSearch: nil,
            aiPalette: nil,
            voice: nil,
            focusActivityHUD: shortcut
        )
        let boundEntry = boundCatalog.first {
            $0.title == LocalizationManager.shared.s("home.hotkeys.focusActivityHUD")
        }
        XCTAssertEqual(boundEntry?.keyCaps, shortcut.keyCaps)

        let manager = HotkeyManager()
        XCTAssertEqual(manager.apply(nil, to: .focusActivityHUD), noErr)
        XCTAssertNil(manager.focusActivityHUDShortcut)
        XCTAssertNil(HotkeyPreferences.focusActivityHUDShortcut)
        XCTAssertFalse(manager.isBuiltInRegistered(.focusActivityHUD))

        HotkeyPreferences.shortcutsDisabled = true
        XCTAssertEqual(manager.apply(shortcut, to: .focusActivityHUD), noErr)
        XCTAssertFalse(manager.isBuiltInRegistered(.focusActivityHUD))
        HotkeyPreferences.shortcutsDisabled = false

        HotkeyPreferences.resetFocusActivityHUDShortcut()
        XCTAssertNil(HotkeyPreferences.focusActivityHUDShortcut)

        let unboundCatalog = ShortcutReferenceCatalog.make(
            loc: .shared,
            inlineSearch: nil,
            aiPalette: nil,
            voice: nil,
            focusActivityHUD: nil
        )
        let unboundEntry = unboundCatalog.first {
            $0.title == LocalizationManager.shared.s("home.hotkeys.focusActivityHUD")
        }
        XCTAssertEqual(unboundEntry?.keyCaps, [LocalizationManager.shared.s("shortcut.none")])
    }

    func testFocusActivityHUDMenuItemVisibilityDelegationAndKeyEquivalentSync() throws {
        var canFocus = false
        var focusRequests = 0
        let delegate = AppDelegate()
        delegate.activityHUDCanFocus = { canFocus }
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
        XCTAssertEqual(item.keyEquivalent, "")

        canFocus = true
        delegate.refreshActiveOperationsMenuForTesting()
        XCTAssertFalse(item.isHidden, "Visible when a cancellable Activity HUD task is on screen")

        let shortcut = DevTypeShortcut(
            keyCode: UInt32(kVK_ANSI_F),
            carbonModifiers: UInt32(controlKey | optionKey)
        )
        delegate.hotkeyManager.focusActivityHUDShortcut = shortcut
        delegate.updateDynamicMenuItemsForTesting()
        XCTAssertEqual(item.keyEquivalent, "f")
        XCTAssertEqual(item.keyEquivalentModifierMask, [.control, .option])

        let action = try XCTUnwrap(item.action)
        XCTAssertTrue(NSApplication.shared.sendAction(action, to: item.target, from: item))
        XCTAssertEqual(focusRequests, 1)

        HotkeyPreferences.shortcutsDisabled = true
        delegate.updateDynamicMenuItemsForTesting()
        XCTAssertEqual(item.keyEquivalent, "")
        HotkeyPreferences.shortcutsDisabled = false

        canFocus = false
        delegate.refreshStatusItemUIForTesting()
        XCTAssertTrue(item.isHidden)
    }

    func testAnnounceHUDTaskStartedAppendsLocalizedGuidanceForShortcutStates() throws {
        var spoken: [(message: String, priority: NSAccessibilityPriorityLevel)] = []
        let coordinator = ExpansionFeedbackCoordinator(
            speechPoster: { message, priority in
                spoken.append((message, priority))
            }
        )
        let loc = LocalizationManager.shared
        let focusShortcut = DevTypeShortcut(
            keyCode: UInt32(kVK_ANSI_F),
            carbonModifiers: UInt32(controlKey | optionKey)
        )
        let cancelShortcut = DevTypeShortcut(
            keyCode: UInt32(kVK_ANSI_X),
            carbonModifiers: UInt32(controlKey | optionKey)
        )

        coordinator.announceHUDTaskStarted(
            "Running Proofread…",
            focusShortcut: nil,
            cancelShortcut: nil,
            shortcutsDisabled: false,
            loc: loc
        )
        XCTAssertEqual(
            spoken.last?.message,
            "Running Proofread…. \(loc.s("ax.activity.hud.startHint.menu"))"
        )
        XCTAssertEqual(spoken.last?.priority, .medium)

        coordinator.announceHUDTaskStarted(
            "Running Proofread…",
            focusShortcut: focusShortcut,
            cancelShortcut: nil,
            shortcutsDisabled: false,
            loc: loc
        )
        XCTAssertEqual(
            spoken.last?.message,
            "Running Proofread…. \(loc.s("ax.activity.hud.startHint.focus", focusShortcut.displayString))"
        )

        coordinator.announceHUDTaskStarted(
            "Running Proofread…",
            focusShortcut: nil,
            cancelShortcut: cancelShortcut,
            shortcutsDisabled: false,
            loc: loc
        )
        XCTAssertEqual(
            spoken.last?.message,
            "Running Proofread…. \(loc.s("ax.activity.hud.startHint.cancel", cancelShortcut.displayString))"
        )

        coordinator.announceHUDTaskStarted(
            "Running Proofread…",
            focusShortcut: focusShortcut,
            cancelShortcut: cancelShortcut,
            shortcutsDisabled: false,
            loc: loc
        )
        XCTAssertEqual(
            spoken.last?.message,
            "Running Proofread…. \(loc.s("ax.activity.hud.startHint.focusAndCancel", focusShortcut.displayString, cancelShortcut.displayString))"
        )

        // When shortcuts are globally disabled, fall back to the menu bar hint.
        coordinator.announceHUDTaskStarted(
            "Running Proofread…",
            focusShortcut: focusShortcut,
            cancelShortcut: cancelShortcut,
            shortcutsDisabled: true,
            loc: loc
        )
        XCTAssertEqual(
            spoken.last?.message,
            "Running Proofread…. \(loc.s("ax.activity.hud.startHint.menu"))"
        )

        // Non-cancellable tasks announce title/detail without cancel or focus guidance.
        coordinator.announceHUDTaskStarted(
            "Checking for Updates…. Connecting to release server",
            isCancellable: false,
            focusShortcut: focusShortcut,
            cancelShortcut: cancelShortcut,
            shortcutsDisabled: false,
            loc: loc
        )
        XCTAssertEqual(spoken.last?.message, "Checking for Updates…. Connecting to release server")

        // End-to-end through ActivityStatusHUDPanel: cancellable foreground task speaks hint.
        spoken.removeAll()
        HotkeyPreferences.focusActivityHUDShortcut = focusShortcut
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
                title: "Running Summarize…",
                detail: "32 words",
                showsInFloatingHUD: true,
                onCancel: {}
            )
        )
        defer { center.finish(id: opID) }

        XCTAssertEqual(spoken.count, 1)
        XCTAssertEqual(
            spoken[0].message,
            "Running Summarize…. 32 words. \(loc.s("ax.activity.hud.startHint.focusAndCancel", focusShortcut.displayString, DevTypeShortcut.cancelActiveTaskDefault.displayString))"
        )
        XCTAssertTrue(panel.hasFocusableCancellableOperation)
    }

    func testFocusActivityHUDMenuItemVisibilityAndAction() throws {
        var focusable = false
        var focusRequests = 0
        let delegate = AppDelegate()
        delegate.activityHUDCanFocus = { focusable }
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

        XCTAssertFalse(panel.hasFocusableCancellableOperation)

        let nonCancellableID = try XCTUnwrap(
            center.begin(
                kind: .updateCheck,
                title: "Checking for Updates…",
                showsInFloatingHUD: true
            )
        )
        defer { center.finish(id: nonCancellableID) }
        XCTAssertFalse(panel.hasFocusableCancellableOperation)

        let cancellableID = try XCTUnwrap(
            center.begin(
                kind: .aiTransform,
                title: "Running Proofread…",
                showsInFloatingHUD: true,
                onCancel: {}
            )
        )
        XCTAssertTrue(panel.hasFocusableCancellableOperation)

        center.finish(id: cancellableID)
        XCTAssertFalse(panel.hasFocusableCancellableOperation)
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
            "Running Proofread…. \(loc.s("ax.activity.hud.startHint.cancel", DevTypeShortcut.cancelActiveTaskDefault.displayString))"
        )
        XCTAssertEqual(spoken[0].priority, .medium)

        // Explicit unbind falls back to menu-bar guidance.
        HotkeyPreferences.cancelActiveTaskShortcut = nil
        coordinator.announceHUDTaskStarted("Running Proofread…")
        XCTAssertEqual(spoken.count, 2)
        XCTAssertEqual(
            spoken[1].message,
            "Running Proofread…. \(loc.s("ax.activity.hud.startHint.menu"))"
        )

        // Global shortcuts disabled also falls back to menu-bar guidance even when bound.
        HotkeyPreferences.resetCancelActiveTaskShortcut()
        HotkeyPreferences.shortcutsDisabled = true
        coordinator.announceHUDTaskStarted("Running Proofread…")
        XCTAssertEqual(spoken.count, 3)
        XCTAssertEqual(
            spoken[2].message,
            "Running Proofread…. \(loc.s("ax.activity.hud.startHint.menu"))"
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

    // MARK: - Opt-In Expansion Sound & Confirmation Toast

    func testExpansionFeedbackPreferencesDefaultOffAndPersist() throws {
        let suiteName = "devtype.tests.expansionFeedback.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        XCTAssertEqual(ExpansionFeedbackPreferences.soundCue(defaults: defaults), .off)
        XCTAssertFalse(ExpansionFeedbackPreferences.confirmationToastEnabled(defaults: defaults))

        // Invalid persisted value falls back safely to .off.
        defaults.set("nonexistent-sound", forKey: ExpansionFeedbackPreferences.soundCueDefaultsKey)
        XCTAssertEqual(ExpansionFeedbackPreferences.soundCue(defaults: defaults), .off)

        ExpansionFeedbackPreferences.setSoundCue(.glass, defaults: defaults)
        ExpansionFeedbackPreferences.setConfirmationToastEnabled(true, defaults: defaults)
        XCTAssertEqual(ExpansionFeedbackPreferences.soundCue(defaults: defaults), .glass)
        XCTAssertTrue(ExpansionFeedbackPreferences.confirmationToastEnabled(defaults: defaults))

        ExpansionFeedbackPreferences.setSoundCue(.off, defaults: defaults)
        ExpansionFeedbackPreferences.setConfirmationToastEnabled(false, defaults: defaults)
        XCTAssertEqual(ExpansionFeedbackPreferences.soundCue(defaults: defaults), .off)
        XCTAssertFalse(ExpansionFeedbackPreferences.confirmationToastEnabled(defaults: defaults))
    }

    func testNotifyExpansionSucceededDispatchesSoundAndToastWhenEnabled() throws {
        struct CapturedToast {
            let message: String
            let detail: String?
            let symbol: String
            let tone: ToastPanel.Tone
            let duration: TimeInterval?
            let preempt: Bool
            let announce: Bool
        }

        var selectedCue: ExpansionSoundCue = .off
        var toastEnabled = false
        var playedCues: [ExpansionSoundCue] = []
        var presentedToasts: [CapturedToast] = []

        let coordinator = ExpansionFeedbackCoordinator(
            toastPresenter: { message, detail, symbol, tone, duration, preempt, announce in
                presentedToasts.append(
                    CapturedToast(
                        message: message,
                        detail: detail,
                        symbol: symbol,
                        tone: tone,
                        duration: duration,
                        preempt: preempt,
                        announce: announce
                    )
                )
            },
            soundPlayer: { cue in
                playedCues.append(cue)
            },
            soundCueProvider: { selectedCue },
            confirmationToastEnabledProvider: { toastEnabled }
        )

        let snippet = SnippetModel(
            title: "Greeting",
            triggerKeyword: ";hi",
            replacementText: "Hello world"
        )

        // Default off: neither sound nor toast fires.
        coordinator.notifyExpansionSucceeded(snippet)
        XCTAssertTrue(playedCues.isEmpty)
        XCTAssertTrue(presentedToasts.isEmpty)

        // Sound only.
        selectedCue = .tink
        coordinator.notifyExpansionSucceeded(snippet)
        XCTAssertEqual(playedCues, [.tink])
        XCTAssertTrue(presentedToasts.isEmpty)

        // Sound and confirmation toast.
        selectedCue = .pop
        toastEnabled = true
        coordinator.notifyExpansionSucceeded(snippet)
        XCTAssertEqual(playedCues, [.tink, .pop])
        XCTAssertEqual(presentedToasts.count, 1)
        let toast = try XCTUnwrap(presentedToasts.first)
        XCTAssertEqual(
            toast.message,
            ExpansionAccessibilityAnnouncer.expansionSucceededMessage(for: snippet)
        )
        XCTAssertNil(toast.detail)
        XCTAssertEqual(toast.symbol, "checkmark.circle.fill")
        XCTAssertEqual(toast.tone, .success)
        XCTAssertEqual(toast.duration, ExpansionFeedbackCoordinator.expansionConfirmationToastDuration)
        XCTAssertFalse(toast.preempt)
        XCTAssertFalse(toast.announce)

        // playSoundCue ignores .off and dispatches active cues.
        coordinator.playSoundCue(.off)
        coordinator.playSoundCue(.systemBeep)
        XCTAssertEqual(playedCues, [.tink, .pop, .systemBeep])

        // Live event-tap path in AppDelegate+Hotkeys wires notifyExpansionSucceeded.
        let hotkeysSource = try SourceTree.text("Sources/DevTypeAppCore/AppDelegate+Hotkeys.swift")
        let succeededArm = try XCTUnwrap(
            hotkeysSource.components(separatedBy: "onExpansionSucceeded = {").dropFirst().first
        )
        let succeededBody = succeededArm.components(separatedBy: "onExpansionRefused = {").first ?? ""
        XCTAssertTrue(succeededBody.contains("feedbackCoordinator.notifyExpansionSucceeded(snippet)"))
    }

    func testNotifyExpansionSucceededRedactsSecretSnippetAndAvoidsVoiceOverDoubleSpeech() throws {
        var presentedMessages: [(message: String, tone: ToastPanel.Tone, preempt: Bool, announce: Bool)] = []
        let coordinator = ExpansionFeedbackCoordinator(
            toastPresenter: { message, _, _, tone, _, preempt, announce in
                presentedMessages.append((message, tone, preempt, announce))
            },
            soundPlayer: { _ in },
            soundCueProvider: { .off },
            confirmationToastEnabledProvider: { true }
        )

        let secretSnippet = SnippetModel(
            title: "Prod Stripe Key",
            triggerKeyword: ";stripe",
            replacementText: "sk_live_SUPER_SECRET_VALUE",
            isSecret: true
        )

        coordinator.notifyExpansionSucceeded(secretSnippet)
        XCTAssertEqual(presentedMessages.count, 1)
        let captured = try XCTUnwrap(presentedMessages.first)
        XCTAssertEqual(
            captured.message,
            ExpansionAccessibilityAnnouncer.expansionSucceededMessage(for: secretSnippet)
        )
        XCTAssertEqual(captured.message, LocalizationManager.shared.s("ax.announce.expansion.secretSucceeded"))
        XCTAssertFalse(captured.message.contains("Prod Stripe Key"))
        XCTAssertFalse(captured.message.contains(";stripe"))
        XCTAssertFalse(captured.message.contains("sk_live_SUPER_SECRET_VALUE"))
        XCTAssertEqual(captured.tone, .success)
        XCTAssertFalse(captured.preempt, "Confirmation toasts must not preempt higher-priority error alerts")
        XCTAssertFalse(captured.announce, "Confirmation toasts must not double-speak in VoiceOver")

        // End-to-end through ToastPanel: announce: false emits no duplicate DevTypeAccessibility speech.
        var observedSpeech: [(message: String, priority: NSAccessibilityPriorityLevel)] = []
        DevTypeAccessibility.announcementObserverForTesting = { message, priority in
            observedSpeech.append((message, priority))
        }
        let realToastCoordinator = ExpansionFeedbackCoordinator(
            soundPlayer: { _ in },
            soundCueProvider: { .off },
            confirmationToastEnabledProvider: { true }
        )
        realToastCoordinator.notifyExpansionSucceeded(secretSnippet)
        XCTAssertTrue(observedSpeech.isEmpty)
    }

    func testHandleDeliveryOutcomeTriggersSuccessCuesOnlyOnConfirmedSuccess() {
        var playedCues: [ExpansionSoundCue] = []
        var toastMessages: [String] = []
        let coordinator = ExpansionFeedbackCoordinator(
            announcer: ExpansionAccessibilityAnnouncer(
                coordinator: VoiceOverAnnouncementCoordinator(
                    coalesceInterval: 0,
                    post: { _, _, _ in },
                    schedule: { _, block in
                        block()
                        return {}
                    }
                ),
                verbosityProvider: { .off }
            ),
            toastPresenter: { message, _, _, _, _, _, _ in
                toastMessages.append(message)
            },
            soundPlayer: { cue in
                playedCues.append(cue)
            },
            soundCueProvider: { .purr },
            confirmationToastEnabledProvider: { true }
        )

        let snippet = SnippetModel(
            title: "Signature",
            triggerKeyword: ";sig",
            replacementText: "Best regards"
        )

        coordinator.handleDeliveryOutcome(.postedUnverified, snippet: snippet)
        coordinator.handleDeliveryOutcome(.refused("focus moved"), snippet: snippet)
        coordinator.handleDeliveryOutcome(.failedSilent, snippet: snippet)
        XCTAssertTrue(playedCues.isEmpty)
        XCTAssertTrue(toastMessages.isEmpty)

        coordinator.handleDeliveryOutcome(.succeeded, snippet: snippet)
        coordinator.handleDeliveryOutcome(.degradedAXOnly, snippet: snippet)
        XCTAssertEqual(playedCues, [.purr, .purr])
        XCTAssertEqual(toastMessages.count, 2)
    }

    func testGeneralPreferencesViewControllerExposesExpansionCueControlsAndSyncsReload() throws {
        var previewedCues: [ExpansionSoundCue] = []
        let spyCoordinator = ExpansionFeedbackCoordinator(
            soundPlayer: { cue in
                previewedCues.append(cue)
            }
        )
        let controller = GeneralPreferencesViewController(feedbackCoordinator: spyCoordinator)
        _ = controller.view

        let soundPopup = controller.expansionSoundPopupForTesting
        let toastSwitch = controller.expansionToastSwitchForTesting

        XCTAssertEqual(soundPopup.numberOfItems, ExpansionSoundCue.allCases.count)
        XCTAssertEqual(soundPopup.selectedItem?.representedObject as? String, ExpansionSoundCue.off.rawValue)
        XCTAssertEqual(toastSwitch.state, .off)

        // Selecting a cue updates preferences and plays a live preview through the coordinator.
        let glassIndex = try XCTUnwrap(ExpansionSoundCue.allCases.firstIndex(of: .glass))
        soundPopup.selectItem(at: glassIndex)
        let soundAction = try XCTUnwrap(soundPopup.action)
        XCTAssertTrue(NSApplication.shared.sendAction(soundAction, to: soundPopup.target, from: soundPopup))
        XCTAssertEqual(ExpansionFeedbackPreferences.soundCue, .glass)
        XCTAssertEqual(previewedCues, [.glass])

        // Toggling the confirmation toast switch persists the preference.
        toastSwitch.state = .on
        let toastAction = try XCTUnwrap(toastSwitch.action)
        XCTAssertTrue(NSApplication.shared.sendAction(toastAction, to: toastSwitch.target, from: toastSwitch))
        XCTAssertTrue(ExpansionFeedbackPreferences.confirmationToastEnabled)

        // reload() reflects external preference changes.
        ExpansionFeedbackPreferences.soundCue = .tink
        ExpansionFeedbackPreferences.confirmationToastEnabled = false
        controller.reload()
        XCTAssertEqual(soundPopup.selectedItem?.representedObject as? String, ExpansionSoundCue.tink.rawValue)
        XCTAssertEqual(toastSwitch.state, .off)
    }

    // MARK: - Preferences UI & Localization Parity

    func testHotkeysPreferencesViewControllerExposesCancelActiveTaskControl() {
        let controller = HotkeysPreferencesViewController()
        _ = controller.view

        XCTAssertNotNil(controller.cancelActiveTaskRecorder)
        XCTAssertNotNil(controller.clearCancelActiveTaskButton)
        XCTAssertEqual(controller.cancelActiveTaskRecorder?.shortcut, .cancelActiveTaskDefault)
        XCTAssertEqual(controller.clearCancelActiveTaskButton?.isEnabled, true)

        XCTAssertNotNil(controller.focusActivityHUDRecorder)
        XCTAssertNotNil(controller.clearFocusActivityHUDButton)
        XCTAssertNil(controller.focusActivityHUDRecorder?.shortcut)
        XCTAssertEqual(controller.clearFocusActivityHUDButton?.isEnabled, false)
    }

    func testAllCoordinatorLocalizationKeysExistAcrossAllLanguages() {
        let keys = [
            "home.hotkeys.cancelActiveTask",
            "home.hotkeys.focusActivityHUD",
            "menu.focusActivityHUD",
            "ax.activity.hud.startHint.focusAndCancel",
            "ax.activity.hud.startHint.focus",
            "ax.activity.hud.startHint.cancel",
            "ax.activity.hud.startHint.menu",
            "ax.toast.panel.title",
            "ax.announce.expansion.postedUnverified",
            "ax.announce.expansion.postedUnverifiedWithTitle",
            "ax.announce.expansion.secretPostedUnverified",
            "prefs.general.expansionSound",
            "prefs.general.expansionSound.hint",
            "prefs.general.expansionSound.off",
            "prefs.general.expansionSound.tink",
            "prefs.general.expansionSound.pop",
            "prefs.general.expansionSound.purr",
            "prefs.general.expansionSound.glass",
            "prefs.general.expansionSound.systemBeep",
            "prefs.general.expansionToast",
            "prefs.general.expansionToast.hint",
            "prefs.hotkeys.cancelActiveTask",
            "prefs.hotkeys.cancelActiveTask.hint",
            "prefs.hotkeys.focusActivityHUD",
            "prefs.hotkeys.focusActivityHUD.hint"
        ]
        for language in AppLanguage.concreteCases {
            let table = LocalizationManager.stringTable(for: language)
            for key in keys {
                XCTAssertFalse(table[key]?.isEmpty ?? true, "Missing \(key) in \(language)")
            }
            let cancelHint = table["prefs.hotkeys.cancelActiveTask.hint"] ?? ""
            XCTAssertTrue(
                cancelHint.contains("Escape") && cancelHint.contains("DevType"),
                "prefs.hotkeys.cancelActiveTask.hint in \(language) should clarify Escape scope"
            )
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
