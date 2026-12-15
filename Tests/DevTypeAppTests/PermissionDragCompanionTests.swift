import AppKit
import Carbon.HIToolbox
import ExpanderEngine
import SourceTreeTestSupport
import XCTest
@testable import DevTypeAppCore

@MainActor
final class PermissionDragCompanionTests: XCTestCase {
    private var previousLanguageValue: Any?
    private var previousSharedLanguage: AppLanguage = .system

    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
        previousLanguageValue = LanguageDefaultsFixture.current()
        previousSharedLanguage = LocalizationManager.shared.language
    }

    override func tearDown() {
        DevTypeFocusRing.fullKeyboardAccessOverride = nil
        DevTypeFocusRing.keyWindowOverride = nil
        LocalizationManager.shared.language = previousSharedLanguage
        LanguageDefaultsFixture.restore(previousLanguageValue)
        super.tearDown()
    }

    private func makeKeyEvent(
        keyCode: Int,
        characters: String = "",
        modifiers: NSEvent.ModifierFlags = []
    ) throws -> NSEvent {
        try XCTUnwrap(
            NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: modifiers,
                timestamp: 0,
                windowNumber: 0,
                context: nil,
                characters: characters,
                charactersIgnoringModifiers: characters,
                isARepeat: false,
                keyCode: UInt16(keyCode)
            )
        )
    }

    func testEligibilityMatchesMissingAccessibilityAndInputMonitoringOnly() {
        let noneGranted = PermissionSnapshot(
            canListenTap: false,
            canUseAX: false,
            canPostEvents: false
        )
        let axGrantedOnly = PermissionSnapshot(
            canListenTap: false,
            canUseAX: true,
            canPostEvents: false
        )
        let listenGrantedOnly = PermissionSnapshot(
            canListenTap: true,
            canUseAX: false,
            canPostEvents: false
        )

        XCTAssertTrue(PermissionDragCompanionController.isEligible(kind: .accessibility, snapshot: noneGranted))
        XCTAssertTrue(PermissionDragCompanionController.isEligible(kind: .inputMonitoring, snapshot: noneGranted))
        XCTAssertFalse(PermissionDragCompanionController.isEligible(kind: .postEvent, snapshot: noneGranted))
        XCTAssertFalse(PermissionDragCompanionController.isEligible(kind: .microphone, snapshot: noneGranted))
        XCTAssertFalse(PermissionDragCompanionController.isEligible(kind: .speechRecognition, snapshot: noneGranted))

        XCTAssertFalse(PermissionDragCompanionController.isEligible(kind: .accessibility, snapshot: axGrantedOnly))
        XCTAssertTrue(PermissionDragCompanionController.isEligible(kind: .inputMonitoring, snapshot: axGrantedOnly))

        XCTAssertTrue(PermissionDragCompanionController.isEligible(kind: .accessibility, snapshot: listenGrantedOnly))
        XCTAssertFalse(PermissionDragCompanionController.isEligible(kind: .inputMonitoring, snapshot: listenGrantedOnly))
    }

    func testAnchoredDrawerStartsHiddenAndExposesFocusableKeyboardFirstActions() {
        LocalizationManager.shared.language = .en
        let bundleURL = URL(fileURLWithPath: "/Applications/DevType.app")
        var revealedURLs: [URL] = []
        var copiedURLs: [URL] = []
        let controller = PermissionDragCompanionController(
            probe: {
                PermissionSnapshot(canListenTap: false, canUseAX: false, canPostEvents: false)
            },
            isPackagedProvider: { true },
            bundleURLProvider: { bundleURL },
            revealInFinder: { revealedURLs.append($0) },
            copyAppPath: { copiedURLs.append($0) },
            pollInterval: 0,
            autoDismissDelay: 0
        )
        defer { controller.dismiss() }

        XCTAssertFalse(controller.isVisible)
        XCTAssertTrue(controller.drawerView.isHidden)
        XCTAssertEqual(controller.titleTextForTesting, "")
        XCTAssertEqual(controller.instructionTextForTesting, "")

        controller.show(for: .accessibility)
        XCTAssertTrue(controller.isVisible)
        XCTAssertFalse(controller.drawerView.isHidden)
        XCTAssertTrue(controller.draggableViewForTesting.acceptsFirstResponder)

        controller.copyPathButtonForTesting.performClick(nil)
        XCTAssertEqual(copiedURLs, [bundleURL])
        XCTAssertEqual(
            controller.copyPathButtonForTesting.title,
            LocalizationManager.shared.s("permission.dragCompanion.copiedAppPath")
        )

        controller.revealButtonForTesting.performClick(nil)
        XCTAssertEqual(revealedURLs, [bundleURL])
    }

    func testDoesNotShowWhenTargetPermissionAlreadyGrantedOrUnsupportedKind() {
        let controller = PermissionDragCompanionController(
            probe: {
                PermissionSnapshot(canListenTap: true, canUseAX: true, canPostEvents: false)
            },
            isPackagedProvider: { true },
            pollInterval: 0,
            autoDismissDelay: 0
        )
        defer { controller.dismiss() }

        controller.show(for: .accessibility)
        XCTAssertFalse(controller.isVisible)

        controller.show(for: .inputMonitoring)
        XCTAssertFalse(controller.isVisible)

        controller.show(for: .postEvent)
        XCTAssertFalse(controller.isVisible)
    }

    func testPollingDetectsGrantUpdatesStatusAndAutoDismisses() {
        var currentSnapshot = PermissionSnapshot(
            canListenTap: false,
            canUseAX: false,
            canPostEvents: false
        )
        let controller = PermissionDragCompanionController(
            probe: { currentSnapshot },
            isPackagedProvider: { true },
            bundleURLProvider: { URL(fileURLWithPath: "/Applications/DevType.app") },
            revealInFinder: { _ in },
            pollInterval: 0,
            autoDismissDelay: 0
        )
        defer { controller.dismiss() }

        controller.show(for: .inputMonitoring)
        XCTAssertTrue(controller.isVisible)
        XCTAssertFalse(controller.isGrantedForTesting)

        // Still missing: panel stays open.
        controller.pollPermissionsOnce()
        XCTAssertTrue(controller.isVisible)
        XCTAssertFalse(controller.isGrantedForTesting)

        // Turning Input Monitoring on triggers callback and auto-dismiss (delay == 0 dismisses synchronously).
        currentSnapshot = PermissionSnapshot(
            canListenTap: true,
            canUseAX: false,
            canPostEvents: false
        )
        controller.pollPermissionsOnce()
        XCTAssertFalse(controller.isVisible)
    }

    func testPollingInvokesOnPermissionGrantedCallbackWithKindAndSnapshot() {
        var currentSnapshot = PermissionSnapshot(
            canListenTap: false,
            canUseAX: false,
            canPostEvents: false
        )
        var grantedEvents: [(PermissionKind, PermissionSnapshot)] = []
        let controller = PermissionDragCompanionController(
            probe: { currentSnapshot },
            isPackagedProvider: { true },
            bundleURLProvider: { URL(fileURLWithPath: "/Applications/DevType.app") },
            revealInFinder: { _ in },
            pollInterval: 0,
            autoDismissDelay: 0,
            onPermissionGranted: { kind, snapshot in
                grantedEvents.append((kind, snapshot))
            }
        )
        defer { controller.dismiss() }

        controller.show(for: .accessibility)
        controller.pollPermissionsOnce()
        XCTAssertTrue(grantedEvents.isEmpty)

        let grantedSnapshot = PermissionSnapshot(
            canListenTap: false,
            canUseAX: true,
            canPostEvents: false
        )
        currentSnapshot = grantedSnapshot
        controller.pollPermissionsOnce()

        XCTAssertEqual(grantedEvents.count, 1)
        XCTAssertEqual(grantedEvents.first?.0, .accessibility)
        XCTAssertEqual(grantedEvents.first?.1, grantedSnapshot)
    }

    func testCloseButtonDismissesPanelCleanly() {
        let controller = PermissionDragCompanionController(
            probe: {
                PermissionSnapshot(canListenTap: false, canUseAX: false, canPostEvents: false)
            },
            isPackagedProvider: { true },
            pollInterval: 0,
            autoDismissDelay: 0
        )
        defer { controller.dismiss() }

        controller.show(for: .accessibility)
        XCTAssertTrue(controller.isVisible)

        controller.closeButtonForTesting.performClick(nil)
        XCTAssertFalse(controller.isVisible)
        XCTAssertTrue(controller.drawerView.isHidden)
        XCTAssertEqual(controller.titleTextForTesting, "")
        XCTAssertEqual(controller.instructionTextForTesting, "")
    }

    func testUnpackagedStateDisablesDraggingShowsGuidanceAndRevealsInFinder() {
        LocalizationManager.shared.language = .en
        let fakeBinaryURL = URL(fileURLWithPath: "/tmp/build/DevType")
        var revealedURLs: [URL] = []

        let controller = PermissionDragCompanionController(
            probe: {
                PermissionSnapshot(canListenTap: false, canUseAX: false, canPostEvents: false)
            },
            isPackagedProvider: { false },
            bundleURLProvider: { fakeBinaryURL },
            revealInFinder: { revealedURLs.append($0) },
            pollInterval: 0,
            autoDismissDelay: 0
        )
        defer { controller.dismiss() }

        controller.show(for: .accessibility)
        XCTAssertTrue(controller.isVisible)
        XCTAssertFalse(controller.draggableViewForTesting.isDraggingEnabled)
        XCTAssertTrue(
            controller.instructionTextForTesting.contains("/Applications"),
            "Unpackaged guidance should tell the user to install in /Applications"
        )
        XCTAssertEqual(
            controller.statusTextForTesting,
            LocalizationManager.shared.s("permission.dragCompanion.status.unpackaged")
        )

        controller.revealButtonForTesting.performClick(nil)
        XCTAssertEqual(revealedURLs, [fakeBinaryURL])
    }

    func testRelocatedAppBundlesDisableDraggingShowInstallWarningAndRevealInFinder() {
        LocalizationManager.shared.language = .en
        let relocatedPaths = [
            "/Volumes/DevType/DevType.app",
            "/Users/tester/Downloads/DevType.app",
            "/Users/tester/DevType/.build/DevType.app"
        ]

        for path in relocatedPaths {
            let relocatedURL = URL(fileURLWithPath: path)
            var revealedURLs: [URL] = []
            let controller = PermissionDragCompanionController(
                probe: {
                    PermissionSnapshot(canListenTap: false, canUseAX: false, canPostEvents: false)
                },
                isPackagedProvider: { true },
                bundleURLProvider: { relocatedURL },
                revealInFinder: { revealedURLs.append($0) },
                pollInterval: 0,
                autoDismissDelay: 0
            )
            defer { controller.dismiss() }

            controller.show(for: .accessibility)
            XCTAssertTrue(controller.isVisible, "Expected helper visible for \(path)")
            XCTAssertEqual(controller.bundleStateForTesting, .relocatedAppBundle)
            XCTAssertFalse(
                controller.draggableViewForTesting.isDraggingEnabled,
                "Dragging must be disabled for relocated bundle \(path)"
            )
            XCTAssertEqual(
                controller.instructionTextForTesting,
                LocalizationManager.shared.s("permission.dragCompanion.relocated.instruction")
            )
            XCTAssertEqual(
                controller.statusTextForTesting,
                LocalizationManager.shared.s("permission.dragCompanion.status.relocated")
            )
            XCTAssertEqual(
                controller.dragHelpForTesting,
                LocalizationManager.shared.s("permission.dragCompanion.relocated.dragHelp")
            )

            controller.revealButtonForTesting.performClick(nil)
            XCTAssertEqual(revealedURLs, [relocatedURL])
        }
    }

    func testPreferredApplicationsInstallEnablesDraggingAndCarriesCanonicalURL() {
        let canonicalURL = URL(fileURLWithPath: "/Applications/DevType.app")
        let controller = PermissionDragCompanionController(
            probe: {
                PermissionSnapshot(canListenTap: false, canUseAX: false, canPostEvents: false)
            },
            isPackagedProvider: { true },
            bundleURLProvider: { canonicalURL },
            revealInFinder: { _ in },
            pollInterval: 0,
            autoDismissDelay: 0
        )
        defer { controller.dismiss() }

        controller.show(for: .accessibility)
        XCTAssertTrue(controller.isVisible)
        XCTAssertEqual(controller.bundleStateForTesting, .installedAtPreferredPath)
        XCTAssertTrue(controller.draggableViewForTesting.isDraggingEnabled)

        let item = controller.draggableViewForTesting.makeDraggingItem()
        let draggedURL = (item.item as? URL) ?? (item.item as? NSURL).map { $0 as URL }
        XCTAssertEqual(draggedURL, canonicalURL)
    }

    func testDraggableAppBundleViewCarriesFileURLPasteboardItem() {
        let bundleURL = URL(fileURLWithPath: "/Applications/DevType.app")
        let view = DraggableAppBundleView(bundleURL: bundleURL, isDraggingEnabled: true)

        XCTAssertTrue(view.acceptsFirstMouse(for: nil))
        XCTAssertTrue(view.acceptsFirstResponder)
        XCTAssertFalse(view.mouseDownCanMoveWindow)

        let item = view.makeDraggingItem()
        let draggedURL = (item.item as? URL) ?? (item.item as? NSURL).map { $0 as URL }
        XCTAssertEqual(draggedURL, bundleURL)
    }

    func testDraggableAppBundleViewFocusRingKeyboardAndVoiceOverActions() throws {
        let bundleURL = URL(fileURLWithPath: "/Applications/DevType.app")
        var activatedURLs: [URL] = []
        var copiedURLs: [URL] = []

        let view = DraggableAppBundleView(bundleURL: bundleURL, isDraggingEnabled: true)
        view.onActivate = { activatedURLs.append($0) }
        view.onCopyPath = { copiedURLs.append($0) }
        view.updateAccessibility(
            label: "Add DevType to Accessibility",
            help: "Drag or press Space",
            revealActionTitle: "Reveal in Finder",
            copyPathActionTitle: "Copy App Path"
        )

        XCTAssertTrue(view.acceptsFirstResponder)
        XCTAssertEqual(view.accessibilityRole(), .button)

        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 220, height: 140),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        defer { panel.close() }
        panel.contentView = view

        DevTypeFocusRing.fullKeyboardAccessOverride = true
        DevTypeFocusRing.keyWindowOverride = true
        XCTAssertTrue(panel.makeFirstResponder(view))
        XCTAssertTrue(view.isShowingFocusRing)

        // Space, Return, and Keypad Enter activate the non-drag action; modified Return does not.
        view.keyDown(with: try makeKeyEvent(keyCode: kVK_Space, characters: " "))
        view.keyDown(with: try makeKeyEvent(keyCode: kVK_Return, characters: "\r"))
        view.keyDown(with: try makeKeyEvent(keyCode: kVK_ANSI_KeypadEnter, characters: "\r", modifiers: [.numericPad]))
        view.keyDown(with: try makeKeyEvent(keyCode: kVK_Return, characters: "\r", modifiers: [.command]))
        XCTAssertEqual(activatedURLs, [bundleURL, bundleURL, bundleURL])

        // VoiceOver press and custom actions trigger Reveal in Finder and Copy App Path.
        XCTAssertTrue(view.accessibilityPerformPress())
        XCTAssertEqual(activatedURLs.count, 4)

        let customActions = try XCTUnwrap(view.accessibilityCustomActions())
        XCTAssertEqual(customActions.map(\.name), ["Reveal in Finder", "Copy App Path"])
        XCTAssertEqual(customActions[0].handler?(), true)
        XCTAssertEqual(customActions[1].handler?(), true)
        XCTAssertEqual(activatedURLs.count, 5)
        XCTAssertEqual(copiedURLs, [bundleURL])

        // Disabling dragging removes first-responder eligibility.
        view.isDraggingEnabled = false
        XCTAssertFalse(view.acceptsFirstResponder)
    }

    func testVoiceOverAnnouncementsRouteThroughCoordinatorAndDeduplicate() {
        LocalizationManager.shared.language = .en
        var announced: [String] = []
        let coordinator = VoiceOverAnnouncementCoordinator(
            coalesceInterval: 0,
            post: { message, _, _ in announced.append(message) }
        )
        var currentSnapshot = PermissionSnapshot(
            canListenTap: false,
            canUseAX: false,
            canPostEvents: false
        )

        let controller = PermissionDragCompanionController(
            probe: { currentSnapshot },
            isPackagedProvider: { true },
            bundleURLProvider: { URL(fileURLWithPath: "/Applications/DevType.app") },
            revealInFinder: { _ in },
            pollInterval: 0,
            autoDismissDelay: 10,
            announcementCoordinator: coordinator
        )
        defer { controller.dismiss() }

        controller.show(for: .accessibility)
        XCTAssertEqual(announced, [LocalizationManager.shared.s("permission.dragCompanion.title.accessibility")])

        // Repeated show with the same title is deduplicated by VoiceOverAnnouncementCoordinator.
        controller.show(for: .accessibility)
        XCTAssertEqual(announced.count, 1)

        // Transitioning to granted announces the granted status.
        currentSnapshot = PermissionSnapshot(
            canListenTap: false,
            canUseAX: true,
            canPostEvents: false
        )
        controller.pollPermissionsOnce()
        XCTAssertEqual(
            announced,
            [
                LocalizationManager.shared.s("permission.dragCompanion.title.accessibility"),
                LocalizationManager.shared.s("permission.dragCompanion.status.granted.accessibility")
            ]
        )

        // Dismiss clears history so a new session announces the title again.
        controller.dismiss()
        currentSnapshot = PermissionSnapshot(
            canListenTap: false,
            canUseAX: false,
            canPostEvents: false
        )
        controller.show(for: .accessibility)
        XCTAssertEqual(announced.count, 3)
        XCTAssertEqual(announced.last, LocalizationManager.shared.s("permission.dragCompanion.title.accessibility"))
    }

    func testLocalizationKeysExistAndRefreshLiveAcrossLanguages() {
        let keys = [
            "permission.dragCompanion.title.accessibility",
            "permission.dragCompanion.title.inputMonitoring",
            "permission.dragCompanion.instruction.accessibility",
            "permission.dragCompanion.instruction.inputMonitoring",
            "permission.dragCompanion.unpackaged.instruction",
            "permission.dragCompanion.relocated.instruction",
            "permission.dragCompanion.status.waiting.accessibility",
            "permission.dragCompanion.status.waiting.inputMonitoring",
            "permission.dragCompanion.status.granted.accessibility",
            "permission.dragCompanion.status.granted.inputMonitoring",
            "permission.dragCompanion.status.unpackaged",
            "permission.dragCompanion.status.relocated",
            "permission.dragCompanion.granted.instruction",
            "permission.dragCompanion.revealInFinder",
            "permission.dragCompanion.copyAppPath",
            "permission.dragCompanion.copiedAppPath",
            "permission.dragCompanion.close",
            "permission.dragCompanion.dragHelp",
            "permission.dragCompanion.relocated.dragHelp",
            "permission.dragCompanion.ax.panel"
        ]
        for language in AppLanguage.concreteCases {
            let table = LocalizationManager.stringTable(for: language)
            for key in keys {
                let value = table[key]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                XCTAssertFalse(value.isEmpty, "[\(language.rawValue)] missing or empty key \(key)")
            }
        }

        LocalizationManager.shared.language = .en
        let controller = PermissionDragCompanionController(
            probe: {
                PermissionSnapshot(canListenTap: false, canUseAX: false, canPostEvents: false)
            },
            isPackagedProvider: { true },
            bundleURLProvider: { URL(fileURLWithPath: "/Users/tester/Downloads/DevType.app") },
            pollInterval: 0,
            autoDismissDelay: 0
        )
        defer { controller.dismiss() }

        controller.show(for: .accessibility)
        let englishTitle = controller.titleTextForTesting
        let englishRelocatedInstruction = controller.instructionTextForTesting
        XCTAssertEqual(
            controller.draggableViewForTesting.accessibilityCustomActions()?.map(\.name),
            [
                LocalizationManager.shared.s("permission.dragCompanion.revealInFinder"),
                LocalizationManager.shared.s("permission.dragCompanion.copyAppPath")
            ]
        )

        LocalizationManager.shared.language = .ja
        controller.refreshLocalization()
        let japaneseTitle = controller.titleTextForTesting
        XCTAssertNotEqual(japaneseTitle, englishTitle)
        XCTAssertEqual(
            japaneseTitle,
            LocalizationManager.shared.s("permission.dragCompanion.title.accessibility")
        )
        XCTAssertNotEqual(controller.instructionTextForTesting, englishRelocatedInstruction)
        XCTAssertEqual(
            controller.instructionTextForTesting,
            LocalizationManager.shared.s("permission.dragCompanion.relocated.instruction")
        )
        XCTAssertEqual(
            controller.statusTextForTesting,
            LocalizationManager.shared.s("permission.dragCompanion.status.relocated")
        )
        XCTAssertEqual(
            controller.dragHelpForTesting,
            LocalizationManager.shared.s("permission.dragCompanion.relocated.dragHelp")
        )
        XCTAssertEqual(
            controller.draggableViewForTesting.accessibilityCustomActions()?.map(\.name),
            [
                LocalizationManager.shared.s("permission.dragCompanion.revealInFinder"),
                LocalizationManager.shared.s("permission.dragCompanion.copyAppPath")
            ]
        )

        LocalizationManager.shared.language = .ko
        controller.refreshLocalization()
        XCTAssertEqual(
            controller.titleTextForTesting,
            LocalizationManager.shared.s("permission.dragCompanion.title.accessibility")
        )
        XCTAssertEqual(
            controller.instructionTextForTesting,
            LocalizationManager.shared.s("permission.dragCompanion.relocated.instruction")
        )
        XCTAssertEqual(
            controller.statusTextForTesting,
            LocalizationManager.shared.s("permission.dragCompanion.status.relocated")
        )
        XCTAssertEqual(
            controller.dragHelpForTesting,
            LocalizationManager.shared.s("permission.dragCompanion.relocated.dragHelp")
        )
        XCTAssertEqual(
            controller.draggableViewForTesting.accessibilityCustomActions()?.map(\.name),
            [
                LocalizationManager.shared.s("permission.dragCompanion.revealInFinder"),
                LocalizationManager.shared.s("permission.dragCompanion.copyAppPath")
            ]
        )
    }

    func testOnboardingRequestShowsDragHelperOnSystemSettingsActivationAndSettle() {
        var snapshot = PermissionSnapshot(canListenTap: false, canUseAX: false, canPostEvents: false)
        var requestedKinds: [PermissionKind] = []
        let companion = PermissionDragCompanionController(
            probe: { snapshot },
            isPackagedProvider: { true },
            bundleURLProvider: { URL(fileURLWithPath: "/Applications/DevType.app") },
            revealInFinder: { _ in },
            pollInterval: 0,
            autoDismissDelay: 0
        )
        let controller = PermissionOnboardingController(
            permissionSnapshotProvider: { snapshot },
            requestPermissionHandler: { requestedKinds.append($0) },
            dragCompanion: companion,
            workspaceNotificationCenter: NotificationCenter(),
            requestSettleInterval: 0.02,
            onFinished: { _ in }
        )
        _ = controller.view
        defer { controller.viewDidDisappear() }

        // Step 2: Input Monitoring Request observes System Settings and shows helper on activation or settle.
        controller.setStepForTesting(.inputMonitoring)
        controller.primaryButtonForTesting?.performClick(nil)
        XCTAssertEqual(requestedKinds, [.inputMonitoring])
        XCTAssertTrue(controller.isObservingSystemSettingsActivationForTesting)

        controller.handleActivatedApplication(bundleIdentifier: "com.apple.systempreferences")
        XCTAssertTrue(companion.isVisible)

        companion.dismiss()
        XCTAssertFalse(companion.isVisible)

        let imSettleExpectation = expectation(description: "Input Monitoring settle shows drag helper")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) {
            imSettleExpectation.fulfill()
        }
        wait(for: [imSettleExpectation], timeout: 1.0)
        XCTAssertTrue(companion.isVisible)

        // Step change stops observing and dismisses helper.
        controller.setStepForTesting(.accessibilityAndPost)
        XCTAssertFalse(controller.isObservingSystemSettingsActivationForTesting)
        XCTAssertFalse(companion.isVisible)

        // Step 3: Accessibility Request shows helper on System Settings activation, then clears on grant.
        controller.primaryButtonForTesting?.performClick(nil)
        XCTAssertEqual(requestedKinds, [.inputMonitoring, .accessibility])
        XCTAssertTrue(controller.isObservingSystemSettingsActivationForTesting)

        controller.handleActivatedApplication(bundleIdentifier: "com.apple.systempreferences")
        XCTAssertTrue(companion.isVisible)

        snapshot = PermissionSnapshot(canListenTap: false, canUseAX: true, canPostEvents: false)
        controller.renderForTesting()
        XCTAssertFalse(controller.isObservingSystemSettingsActivationForTesting)
        XCTAssertFalse(companion.isVisible)
    }

    func testRecoveryRequestShowsDragHelperOnSystemSettingsActivationAndSettleAndCleansUp() {
        var snapshot = PermissionSnapshot(canListenTap: false, canUseAX: false, canPostEvents: false)
        var requestedKinds: [PermissionKind] = []
        let companion = PermissionDragCompanionController(
            probe: { snapshot },
            isPackagedProvider: { true },
            bundleURLProvider: { URL(fileURLWithPath: "/Applications/DevType.app") },
            revealInFinder: { _ in },
            pollInterval: 0,
            autoDismissDelay: 0
        )
        // Recovery renders from coordinator status (#259), so the injected status follows the
        // same snapshot the request seam and companion read.
        let status = {
            PermissionCoordinator.Status(snapshot: snapshot, tapRunning: false, recommendsRelaunchForAX: false)
        }
        let controller = PermissionRecoveryController(
            permissionSnapshotProvider: { snapshot },
            requestHandler: { requestedKinds.append($0) },
            dragCompanion: companion,
            workspaceNotificationCenter: NotificationCenter(),
            requestSettleInterval: 0.02,
            refreshCoordinatorStatus: { _ in status() },
            latestCoordinatorStatusProvider: { status() }
        )
        _ = controller.view
        defer { controller.viewDidDisappear() }

        // Accessibility Request shows helper on System Settings activation and after settle if still missing.
        controller.accessibilityRequestButtonForTesting?.performClick(nil)
        XCTAssertEqual(requestedKinds, [.accessibility])
        XCTAssertTrue(controller.isObservingSystemSettingsActivationForTesting)

        controller.handleActivatedApplication(bundleIdentifier: "com.apple.systempreferences")
        XCTAssertTrue(companion.isVisible)

        companion.dismiss()
        XCTAssertFalse(companion.isVisible)

        let axSettleExpectation = expectation(description: "Recovery Accessibility settle shows drag helper")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) {
            axSettleExpectation.fulfill()
        }
        wait(for: [axSettleExpectation], timeout: 1.0)
        XCTAssertTrue(companion.isVisible)

        // Granting Accessibility stops observing and dismisses helper.
        snapshot = PermissionSnapshot(canListenTap: false, canUseAX: true, canPostEvents: false)
        controller.refreshPermissionsForTesting()
        XCTAssertFalse(controller.isObservingSystemSettingsActivationForTesting)
        XCTAssertFalse(companion.isVisible)

        // Input Monitoring Request shows helper and cleans up on window close (viewDidDisappear).
        controller.inputMonitoringRequestButtonForTesting?.performClick(nil)
        XCTAssertEqual(requestedKinds, [.accessibility, .inputMonitoring])
        XCTAssertTrue(controller.isObservingSystemSettingsActivationForTesting)

        controller.handleActivatedApplication(bundleIdentifier: "com.apple.systempreferences")
        XCTAssertTrue(companion.isVisible)

        controller.viewDidDisappear()
        XCTAssertFalse(controller.isObservingSystemSettingsActivationForTesting)
        XCTAssertFalse(companion.isVisible)

        // Refresh UI state so Post Events button is enabled again after viewDidDisappear cleared requestInFlight.
        controller.refreshPermissionsForTesting()

        // Post Events remains ineligible for the drag helper.
        controller.postEventRequestButtonForTesting?.performClick(nil)
        XCTAssertEqual(requestedKinds, [.accessibility, .inputMonitoring, .postEvent])
        XCTAssertFalse(controller.isObservingSystemSettingsActivationForTesting)

        let postSettleExpectation = expectation(description: "Post Events settle never shows drag helper")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) {
            postSettleExpectation.fulfill()
        }
        wait(for: [postSettleExpectation], timeout: 1.0)
        XCTAssertFalse(companion.isVisible)
    }

    func testCompanionSourceContractUsesAnchoredDrawerAndIntegratesWithControllers() throws {
        let companion = try SourceTree.text("Sources/DevTypeAppCore/PermissionDragCompanionController.swift")
        XCTAssertFalse(companion.contains("nonactivatingPanel"))
        XCTAssertFalse(companion.contains("override var canBecomeKey: Bool { false }"))
        XCTAssertFalse(companion.contains("CompanionPanel"))
        XCTAssertTrue(companion.contains("VoiceOverAnnouncementCoordinator"))
        XCTAssertFalse(companion.contains("makeKeyAndOrderFront"))
        XCTAssertFalse(companion.contains("NSApp.activate"))

        let onboarding = try SourceTree.text("Sources/DevTypeAppCore/PermissionOnboardingController.swift")
        XCTAssertTrue(onboarding.contains("dragCompanion.drawerView"))
        XCTAssertTrue(onboarding.contains("dragCompanion.show(for: kind"))
        XCTAssertTrue(onboarding.contains("dragCompanion.dismiss()"))
        XCTAssertTrue(onboarding.contains("dragCompanion.refreshLocalization()"))

        let recovery = try SourceTree.text("Sources/DevTypeAppCore/PermissionRecoveryController.swift")
        XCTAssertTrue(recovery.contains("dragCompanion.drawerView"))
        XCTAssertTrue(recovery.contains("dragCompanion.show(for: kind"))
        XCTAssertTrue(recovery.contains("dragCompanion.dismiss()"))
        XCTAssertTrue(recovery.contains("dragCompanion.refreshLocalization()"))
    }

    func testControllersBuildTheDefaultCompanionFromTheInjectedSnapshot() {
        _ = NSApplication.shared
        // Exactly one of the two states disagrees with whatever live TCC reports for the test
        // runner, so a default companion that probes live TCC fails one of these rows.
        for granted in [true, false] {
            let snapshot = PermissionSnapshot(canListenTap: granted, canUseAX: granted, canPostEvents: granted)
            let onboarding = PermissionOnboardingController(
                permissionSnapshotProvider: { snapshot },
                onFinished: { _ in }
            )
            let recovery = PermissionRecoveryController(permissionSnapshotProvider: { snapshot })
            for (name, companion) in [
                ("onboarding", onboarding.dragCompanionForTesting),
                ("recovery", recovery.dragCompanionForTesting)
            ] {
                companion.show(for: .accessibility)
                XCTAssertEqual(
                    companion.isVisible,
                    !granted,
                    "\(name) companion must follow the injected snapshot (granted=\(granted))"
                )
                companion.dismiss()
            }
        }
    }
}
