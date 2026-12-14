import AppKit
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
        LocalizationManager.shared.language = previousSharedLanguage
        LanguageDefaultsFixture.restore(previousLanguageValue)
        super.tearDown()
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

    func testPanelUsesNonActivatingFloatingFlagsAndNeverTakesFocus() {
        let controller = PermissionDragCompanionController(
            probe: {
                PermissionSnapshot(canListenTap: false, canUseAX: false, canPostEvents: false)
            },
            isPackagedProvider: { true },
            bundleURLProvider: { URL(fileURLWithPath: "/Applications/DevType.app") },
            revealInFinder: { _ in },
            pollInterval: 0,
            autoDismissDelay: 0
        )
        defer { controller.dismiss() }

        controller.show(for: .accessibility)
        XCTAssertTrue(controller.isVisible)

        guard let panel = controller.panelForTesting else {
            return XCTFail("Expected companion panel to be created when Accessibility is missing")
        }
        XCTAssertTrue(panel.styleMask.contains(.nonactivatingPanel))
        XCTAssertEqual(panel.level, .floating)
        XCTAssertFalse(panel.canBecomeKey)
        XCTAssertFalse(panel.canBecomeMain)
        XCTAssertFalse(panel.hidesOnDeactivate)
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

        // Turning Input Monitoring on triggers auto-dismiss (delay == 0 dismisses synchronously).
        currentSnapshot = PermissionSnapshot(
            canListenTap: true,
            canUseAX: false,
            canPostEvents: false
        )
        controller.pollPermissionsOnce()
        XCTAssertFalse(controller.isVisible)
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

        controller.closeButtonForTesting?.performClick(nil)
        XCTAssertFalse(controller.isVisible)
        XCTAssertNil(controller.panelForTesting)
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
        XCTAssertEqual(controller.draggableViewForTesting?.isDraggingEnabled, false)
        XCTAssertTrue(
            controller.instructionTextForTesting.contains("/Applications"),
            "Unpackaged guidance should tell the user to install in /Applications"
        )
        XCTAssertEqual(
            controller.statusTextForTesting,
            LocalizationManager.shared.s("permission.dragCompanion.status.unpackaged")
        )

        controller.revealButtonForTesting?.performClick(nil)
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
            XCTAssertEqual(
                controller.draggableViewForTesting?.isDraggingEnabled,
                false,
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

            controller.revealButtonForTesting?.performClick(nil)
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
        XCTAssertEqual(controller.draggableViewForTesting?.isDraggingEnabled, true)

        guard let draggable = controller.draggableViewForTesting else {
            return XCTFail("Expected DraggableAppBundleView to exist")
        }
        let item = draggable.makeDraggingItem()
        let draggedURL = (item.item as? URL) ?? (item.item as? NSURL).map { $0 as URL }
        XCTAssertEqual(draggedURL, canonicalURL)
    }

    func testDraggableAppBundleViewCarriesFileURLPasteboardItem() {
        let bundleURL = URL(fileURLWithPath: "/Applications/DevType.app")
        let view = DraggableAppBundleView(bundleURL: bundleURL, isDraggingEnabled: true)

        XCTAssertTrue(view.acceptsFirstMouse(for: nil))
        XCTAssertFalse(view.mouseDownCanMoveWindow)

        let item = view.makeDraggingItem()
        let draggedURL = (item.item as? URL) ?? (item.item as? NSURL).map { $0 as URL }
        XCTAssertEqual(draggedURL, bundleURL)
    }

    func testFrameOriginClampsSafelyInsideVisibleFrame() {
        let panelSize = NSSize(width: 300, height: 320)

        let standardFrame = NSRect(x: 0, y: 0, width: 1440, height: 900)
        let standardOrigin = PermissionDragCompanionController.frameOrigin(
            panelSize: panelSize,
            visibleFrame: standardFrame
        )
        let standardRect = NSRect(origin: standardOrigin, size: panelSize)
        XCTAssertTrue(standardFrame.contains(standardRect))

        let compactFrame = NSRect(x: 0, y: 0, width: 340, height: 360)
        let compactOrigin = PermissionDragCompanionController.frameOrigin(
            panelSize: panelSize,
            visibleFrame: compactFrame
        )
        let compactRect = NSRect(origin: compactOrigin, size: panelSize)
        XCTAssertTrue(compactFrame.contains(compactRect))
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
        let controller = PermissionRecoveryController(
            permissionSnapshotProvider: { snapshot },
            requestHandler: { requestedKinds.append($0) },
            dragCompanion: companion,
            workspaceNotificationCenter: NotificationCenter(),
            requestSettleInterval: 0.02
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

    func testCompanionSourceContractNeverStealsFocusAndIntegratesWithControllers() throws {
        let companion = try SourceTree.text("Sources/DevTypeAppCore/PermissionDragCompanionController.swift")
        XCTAssertTrue(companion.contains("override var canBecomeKey: Bool { false }"))
        XCTAssertTrue(companion.contains("override var canBecomeMain: Bool { false }"))
        XCTAssertTrue(companion.contains("DTOrderFrontRegardlessCatchingException"))
        XCTAssertTrue(companion.contains("WindowOrdering.logCaught"))
        XCTAssertFalse(companion.contains("makeKeyAndOrderFront"))
        XCTAssertFalse(companion.contains("NSApp.activate"))

        let onboarding = try SourceTree.text("Sources/DevTypeAppCore/PermissionOnboardingController.swift")
        XCTAssertTrue(onboarding.contains("dragCompanion.show(for: kind)"))
        XCTAssertTrue(onboarding.contains("dragCompanion.dismiss()"))
        XCTAssertTrue(onboarding.contains("dragCompanion.refreshLocalization()"))

        let recovery = try SourceTree.text("Sources/DevTypeAppCore/PermissionRecoveryController.swift")
        XCTAssertTrue(recovery.contains("dragCompanion.show(for: kind)"))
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
