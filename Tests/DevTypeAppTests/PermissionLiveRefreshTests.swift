import AppKit
import ExpanderEngine
import SourceTreeTestSupport
import XCTest
@testable import DevTypeAppCore

@MainActor
final class PermissionLiveRefreshTests: XCTestCase {
    private final class WeakOwnerBox {
        var controller: PermissionLiveRefreshController?
    }

    func testLiveRefreshControllerSkipsWhenHiddenAndDeduplicatesSignatures() {
        var visible = false
        var signature = "initial"
        var changeCount = 0

        let controller = PermissionLiveRefreshController(
            isVisible: { visible },
            signatureProvider: { signature },
            onSignatureChanged: { changeCount += 1 }
        )

        // Hidden window: tick is skipped even when signature has never been recorded.
        XCTAssertFalse(controller.tickForTesting())
        XCTAssertEqual(changeCount, 0)

        // Visible window: first signature triggers callback.
        visible = true
        XCTAssertTrue(controller.tickForTesting())
        XCTAssertEqual(changeCount, 1)

        // Unchanged signature: skipped without firing callback.
        XCTAssertFalse(controller.tickForTesting())
        XCTAssertEqual(changeCount, 1)

        // Out-of-band render recording suppresses redundant tick.
        signature = "rendered-externally"
        controller.recordSignature(signature)
        XCTAssertFalse(controller.tickForTesting())
        XCTAssertEqual(changeCount, 1)

        // Subsequent state transition fires callback again.
        signature = "granted"
        XCTAssertTrue(controller.tickForTesting())
        XCTAssertEqual(changeCount, 2)

        // Once hidden again, state changes are ignored until visible.
        visible = false
        signature = "revoked"
        XCTAssertFalse(controller.tickForTesting())
        XCTAssertEqual(changeCount, 2)
    }

    func testLiveRefreshControllerStartStopAndAvoidsRetainCycles() {
        weak var weakOwner: WeakOwnerBox?
        weak var weakController: PermissionLiveRefreshController?

        do {
            let owner = WeakOwnerBox()
            weakOwner = owner
            let controller = PermissionLiveRefreshController(
                isVisible: { [weak owner] in owner != nil },
                signatureProvider: { [weak owner] in owner == nil ? "gone" : "alive" },
                onSignatureChanged: { [weak owner] in _ = owner }
            )
            weakController = controller
            owner.controller = controller

            XCTAssertFalse(controller.isRunning)
            controller.start()
            XCTAssertTrue(controller.isRunning)
            controller.stop()
            XCTAssertFalse(controller.isRunning)

            // Leave running on scope exit to verify deinit invalidates cleanly with no retain cycle.
            controller.start()
            XCTAssertTrue(controller.isRunning)
        }

        XCTAssertNil(weakOwner)
        XCTAssertNil(weakController)
    }

    func testRecoveryLiveRefreshLifecycleStartsOnAppearAndStopsOnDisappear() {
        _ = NSApplication.shared
        let denied = PermissionSnapshot(canListenTap: false, canUseAX: false, canPostEvents: false)
        let controller = PermissionRecoveryController(
            permissionSnapshotProvider: { denied },
            refreshCoordinatorStatus: { _ in
                PermissionCoordinator.Status(snapshot: denied, tapRunning: false, recommendsRelaunchForAX: false)
            },
            latestCoordinatorStatusProvider: { nil }
        )
        let window = NSWindow(contentViewController: controller)
        window.isReleasedWhenClosed = false
        defer { window.orderOut(nil) }

        _ = controller.view
        XCTAssertFalse(controller.isLiveRefreshRunningForTesting)

        controller.viewDidAppear()
        XCTAssertTrue(controller.isLiveRefreshRunningForTesting)

        controller.viewDidDisappear()
        XCTAssertFalse(controller.isLiveRefreshRunningForTesting)
    }

    func testRecoveryLiveRefreshUpdatesUIOnGrantAndRevocationAndSkipsUnchangedTicks() {
        _ = NSApplication.shared
        var snapshot = PermissionSnapshot(canListenTap: false, canUseAX: false, canPostEvents: false)
        var tapRunning = false
        var statusChangedCount = 0

        let controller = PermissionRecoveryController(
            permissionSnapshotProvider: { snapshot },
            onStatusChanged: { statusChangedCount += 1 },
            refreshCoordinatorStatus: { _ in
                PermissionCoordinator.Status(snapshot: snapshot, tapRunning: tapRunning, recommendsRelaunchForAX: false)
            },
            latestCoordinatorStatusProvider: { nil }
        )
        let window = NSWindow(contentViewController: controller)
        window.isReleasedWhenClosed = false
        PermissionRecoveryWindowLayout.apply(to: window)
        window.contentView?.layoutSubtreeIfNeeded()
        controller.view.layoutSubtreeIfNeeded()

        let loc = LocalizationManager.shared
        let baselineCount = statusChangedCount

        // Unchanged tick is skipped without invoking onStatusChanged.
        XCTAssertFalse(controller.handleLiveRefreshTickForTesting())
        XCTAssertEqual(statusChangedCount, baselineCount)

        // Background grant updates all capability status labels and triggers onStatusChanged.
        snapshot = PermissionSnapshot(canListenTap: true, canUseAX: true, canPostEvents: true)
        tapRunning = true
        XCTAssertTrue(controller.handleLiveRefreshTickForTesting())
        XCTAssertEqual(statusChangedCount, baselineCount + 1)
        XCTAssertEqual(controller.accessibilityStatusTextForTesting, loc.s("recovery.status.granted"))
        XCTAssertEqual(controller.inputMonitoringStatusTextForTesting, loc.s("recovery.status.granted"))
        XCTAssertEqual(controller.postEventStatusTextForTesting, loc.s("recovery.status.granted"))

        // Second tick while fully granted is deduplicated.
        XCTAssertFalse(controller.handleLiveRefreshTickForTesting())
        XCTAssertEqual(statusChangedCount, baselineCount + 1)

        // Revocation after full grant is detected and reflected immediately.
        snapshot = PermissionSnapshot(canListenTap: false, canUseAX: true, canPostEvents: true)
        tapRunning = false
        XCTAssertTrue(controller.handleLiveRefreshTickForTesting())
        XCTAssertEqual(statusChangedCount, baselineCount + 2)
        XCTAssertEqual(controller.inputMonitoringStatusTextForTesting, loc.s("recovery.status.missing"))
        XCTAssertEqual(controller.relaunchButtonForTesting?.title, loc.s("recovery.relaunch"))
        XCTAssertEqual(controller.relaunchButtonForTesting?.buttonStyle, CapsuleButton.Style.secondary)
    }

    func testRecoveryLiveRefreshAndActivationClearFallbackHintWhenGranted() {
        _ = NSApplication.shared
        var snapshot = PermissionSnapshot(canListenTap: false, canUseAX: false, canPostEvents: false)

        let controller = PermissionRecoveryController(
            permissionSnapshotProvider: { snapshot },
            refreshCoordinatorStatus: { _ in
                PermissionCoordinator.Status(snapshot: snapshot, tapRunning: false, recommendsRelaunchForAX: false)
            },
            latestCoordinatorStatusProvider: { nil }
        )
        let window = NSWindow(contentViewController: controller)
        window.isReleasedWhenClosed = false
        PermissionRecoveryWindowLayout.apply(to: window)
        window.contentView?.layoutSubtreeIfNeeded()
        controller.view.layoutSubtreeIfNeeded()

        // Show fallback hint targeting Accessibility.
        controller.showSettingsFallbackForTesting(
            kind: .accessibility,
            text: "Enable Accessibility in System Settings"
        )
        XCTAssertFalse(controller.settingsFallbackLabelForTesting.isHidden)

        // Granting an unrelated capability keeps the Accessibility fallback hint visible.
        snapshot = PermissionSnapshot(canListenTap: true, canUseAX: false, canPostEvents: false)
        XCTAssertTrue(controller.handleLiveRefreshTickForTesting())
        XCTAssertFalse(controller.settingsFallbackLabelForTesting.isHidden)

        // Granting the targeted capability clears and hides the fallback hint.
        snapshot = PermissionSnapshot(canListenTap: true, canUseAX: true, canPostEvents: false)
        XCTAssertTrue(controller.handleLiveRefreshTickForTesting())
        XCTAssertTrue(controller.settingsFallbackLabelForTesting.isHidden)
        XCTAssertTrue(controller.settingsFallbackLabelForTesting.stringValue.isEmpty)

        // Activation refresh also clears and hides the fallback hint when all capabilities are granted.
        controller.showSettingsFallbackForTesting(
            kind: .postEvent,
            text: "Enable Post Events in System Settings"
        )
        XCTAssertFalse(controller.settingsFallbackLabelForTesting.isHidden)

        snapshot = PermissionSnapshot(canListenTap: true, canUseAX: true, canPostEvents: true)
        controller.refreshFromAppActivation()
        XCTAssertTrue(controller.settingsFallbackLabelForTesting.isHidden)
        XCTAssertTrue(controller.settingsFallbackLabelForTesting.stringValue.isEmpty)
    }

    func testOnboardingLiveRefreshLifecycleStartsOnAppearAndStopsOnDisappear() {
        _ = NSApplication.shared
        let denied = PermissionSnapshot(canListenTap: false, canUseAX: false, canPostEvents: false)
        let controller = PermissionOnboardingController(
            permissionSnapshotProvider: { denied },
            onFinished: { _ in }
        )
        let window = NSWindow(contentViewController: controller)
        window.isReleasedWhenClosed = false
        defer { window.orderOut(nil) }

        _ = controller.view
        XCTAssertFalse(controller.isLiveRefreshRunningForTesting)

        controller.viewDidAppear()
        XCTAssertTrue(controller.isLiveRefreshRunningForTesting)

        controller.viewDidDisappear()
        XCTAssertFalse(controller.isLiveRefreshRunningForTesting)
    }

    func testAppActivationSkipsClosedRecoveryAndOnboardingWindows() {
        _ = NSApplication.shared
        var snapshot = PermissionSnapshot(canListenTap: false, canUseAX: false, canPostEvents: false)
        var recoveryStatusChangedCount = 0

        let recovery = PermissionRecoveryController(
            permissionSnapshotProvider: { snapshot },
            onStatusChanged: { recoveryStatusChangedCount += 1 },
            refreshCoordinatorStatus: { _ in
                PermissionCoordinator.Status(snapshot: snapshot, tapRunning: false, recommendsRelaunchForAX: false)
            },
            latestCoordinatorStatusProvider: { nil }
        )
        let recoveryWindow = NSWindow(contentViewController: recovery)
        recoveryWindow.isReleasedWhenClosed = false
        _ = recovery.view

        let onboarding = PermissionOnboardingController(
            permissionSnapshotProvider: { snapshot },
            onFinished: { _ in }
        )
        let onboardingWindow = NSWindow(contentViewController: onboarding)
        onboardingWindow.isReleasedWhenClosed = false
        _ = onboarding.view
        onboarding.setStepForTesting(.inputMonitoring)

        let delegate = AppDelegate()
        delegate.permissionWindowController = NSWindowController(window: recoveryWindow)
        delegate.onboardingWindowController = NSWindowController(window: onboardingWindow)

        let recoveryCountBeforeActivation = recoveryStatusChangedCount
        snapshot = PermissionSnapshot(canListenTap: true, canUseAX: true, canPostEvents: true)

        XCTAssertFalse(delegate.isPermissionRecoveryVisible)
        XCTAssertFalse(delegate.isOnboardingVisible)

        delegate.applicationDidBecomeActive(Notification(name: NSApplication.didBecomeActiveNotification))

        XCTAssertEqual(recoveryStatusChangedCount, recoveryCountBeforeActivation)
        XCTAssertEqual(onboarding.currentStepForTesting, .inputMonitoring)
    }

    func testSourceContractsEnforceSharedLiveRefreshAndActivationGuards() throws {
        let delegate = try SourceTree.text("Sources/DevTypeAppCore/AppDelegate.swift")
        let activationBody = try SourceTree.functionBody(
            "public func applicationDidBecomeActive(_ notification: Notification)",
            in: delegate
        )
        XCTAssertTrue(activationBody.contains("isPermissionRecoveryVisible"))
        XCTAssertTrue(activationBody.contains("isOnboardingVisible"))

        let recovery = try SourceTree.text("Sources/DevTypeAppCore/PermissionRecoveryController.swift")
        XCTAssertTrue(recovery.contains("PermissionLiveRefreshController"))
        let liveTick = try SourceTree.functionBody(
            "private func handleLiveRefreshSignatureChange()",
            in: recovery
        )
        XCTAssertTrue(liveTick.contains("refreshPermissions(presentTapFailureAlert: false)"))

        let onboarding = try SourceTree.text("Sources/DevTypeAppCore/PermissionOnboardingController.swift")
        XCTAssertTrue(onboarding.contains("PermissionLiveRefreshController"))
        XCTAssertFalse(onboarding.contains("liveRefreshTimer"))
    }

    /// Only a noted request lets the coordinator recommend a relaunch, so each place that asks must
    /// note the result. The live requests prompt for real, so this reads the source instead.
    func testEveryRequestSurfaceTellsTheCoordinatorTheResult() throws {
        for file in [
            "PermissionRecoveryController.swift",
            "PermissionOnboardingController.swift",
            "Preferences/PermissionsPreferencesViewController.swift"
        ] {
            let source = try SourceTree.text("Sources/DevTypeAppCore/\(file)")
            XCTAssertTrue(source.contains("noteAccessibilityRequestResult("), file)
            XCTAssertTrue(source.contains("noteListenRequestResult("), file)
        }
    }
}
