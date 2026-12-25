import AppKit
import ExpanderEngine
import XCTest
@testable import DevTypeAppCore

@MainActor
final class PermissionResetFlowTests: XCTestCase {
    private var alerts: [(message: String, answer: ((Int) -> Void)?)] = []
    private var resets: [Set<PermissionKind>] = []
    private var answerReset: ((PermissionResetService.Outcome) -> Void)?
    private var relaunches = 0
    private var tapStops = 0
    private var relaunchSucceeds = true

    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
        alerts = []
        resets = []
        answerReset = nil
        relaunches = 0
        tapStops = 0
        relaunchSucceeds = true
        DevTypeAlert.presenterOverride = { [weak self] _, message, _, _, _, handler in
            self?.alerts.append((message, handler))
        }
    }

    override func tearDown() {
        DevTypeAlert.presenterOverride = nil
        super.tearDown()
    }

    private var handler: PermissionResetFlow.Handler {
        { [weak self] kinds, completion in
            self?.resets.append(kinds)
            self?.answerReset = completion
        }
    }

    private func makeFlow() -> PermissionResetFlow {
        PermissionResetFlow(
            handler: handler,
            stopEventTap: { [weak self] in self?.tapStops += 1 },
            relaunch: { [weak self] in
                self?.relaunches += 1
                return self?.relaunchSucceeds ?? false
            }
        )
    }

    func testNothingHappensUntilTheUserConfirms() throws {
        let flow = makeFlow()
        flow.start(kinds: [.accessibility, .postEvent], window: nil)

        XCTAssertEqual(alerts.count, 1)
        let loc = LocalizationManager.shared
        XCTAssertTrue(alerts[0].message.contains(loc.s("recovery.cap.accessibility")))
        XCTAssertTrue(alerts[0].message.contains(loc.s("recovery.cap.postEvents")))
        XCTAssertTrue(resets.isEmpty)
        XCTAssertEqual(tapStops, 0)

        // Cancel is the second button.
        try XCTUnwrap(alerts[0].answer)(1)
        XCTAssertTrue(resets.isEmpty)
        XCTAssertEqual(relaunches, 0)
    }

    func testConfirmedResetStopsTheTapThenRelaunches() throws {
        let flow = makeFlow()
        flow.start(kinds: [.inputMonitoring], window: nil)
        try XCTUnwrap(alerts.first?.answer)(0)

        XCTAssertEqual(tapStops, 1)
        XCTAssertEqual(resets, [[.inputMonitoring]])
        XCTAssertTrue(flow.isRunning)
        XCTAssertEqual(relaunches, 0)

        // A second click while it runs does nothing.
        flow.start(kinds: [.inputMonitoring], window: nil)
        XCTAssertEqual(alerts.count, 1)

        try XCTUnwrap(answerReset)(.init(succeeded: [.inputMonitoring], failed: []))
        XCTAssertFalse(flow.isRunning)
        XCTAssertEqual(relaunches, 1)
    }

    func testAnyFailureNamesThePermissionAndDoesNotRelaunch() throws {
        let flow = makeFlow()
        var failures: [String] = []
        flow.onFailure = { failures.append($0) }
        flow.start(kinds: [.inputMonitoring, .accessibility], window: nil)
        try XCTUnwrap(alerts.first?.answer)(0)
        try XCTUnwrap(answerReset)(.init(succeeded: [.inputMonitoring], failed: [.accessibility]))

        let loc = LocalizationManager.shared
        XCTAssertEqual(relaunches, 0)
        XCTAssertEqual(failures, [loc.s("permission.reset.failed", loc.s("recovery.cap.accessibility"))])
    }

    func testFailedRelaunchIsReported() throws {
        relaunchSucceeds = false
        let flow = makeFlow()
        var failures: [String] = []
        flow.onFailure = { failures.append($0) }
        flow.start(kinds: [.postEvent], window: nil)
        try XCTUnwrap(alerts.first?.answer)(0)
        XCTAssertEqual(tapStops, 0, "Post Events does not back the tap")
        try XCTUnwrap(answerReset)(.init(succeeded: [.postEvent], failed: []))
        XCTAssertEqual(failures, [LocalizationManager.shared.s("recovery.relaunchFailed")])
    }

    // MARK: - Permission Recovery

    private func makeRecovery(
        snapshot: PermissionSnapshot,
        isEnabled: Bool = true
    ) -> PermissionRecoveryController {
        let status = PermissionCoordinator.Status(
            snapshot: snapshot,
            tapRunning: false,
            recommendsRelaunchForAX: false,
            lastInjectOutcome: nil
        )
        return PermissionRecoveryController(
            permissionSnapshotProvider: { snapshot },
            voiceStatusProvider: { VoicePermissionStatus(microphone: .notDetermined, speechRecognition: .notDetermined) },
            voiceRequestHandler: { _ in },
            bundlePathProvider: { ProcessIdentity.preferredInstalledAppPath },
            siblingPathsProvider: { [] },
            refreshCoordinatorStatus: { _ in status },
            latestCoordinatorStatusProvider: { status },
            engineStateProvider: {
                .init(isEnabled: isEnabled, isSecureInputActive: false, hasAttemptedTapStart: true)
            },
            relaunchHandler: { [weak self] in
                self?.relaunches += 1
                return true
            },
            resetHandler: handler,
            stopEventTap: { [weak self] in self?.tapStops += 1 }
        )
    }

    func testRecoveryOffersResetForAFailedTapAndShowsTheFailure() throws {
        let controller = makeRecovery(
            snapshot: PermissionSnapshot(canListenTap: true, canUseAX: true, canPostEvents: true)
        )
        controller.loadViewIfNeeded()
        let button = controller.resetButtonForTesting
        XCTAssertFalse(button.isHiddenOrHasHiddenAncestor)

        button.performClick(nil)
        try XCTUnwrap(alerts.last?.answer)(0)
        XCTAssertEqual(resets, [[.inputMonitoring, .accessibility]])
        XCTAssertFalse(button.isEnabled)

        try XCTUnwrap(answerReset)(.init(succeeded: [], failed: [.inputMonitoring]))
        let loc = LocalizationManager.shared
        XCTAssertEqual(
            controller.guidanceTextForTesting,
            loc.s("permission.reset.failed", loc.s("recovery.cap.inputMonitoring"))
        )
        XCTAssertTrue(button.isEnabled)
        XCTAssertEqual(relaunches, 0)
    }

    func testRecoveryDoesNotOfferToClearWorkingGrantsOfAPausedEngine() {
        let controller = makeRecovery(
            snapshot: PermissionSnapshot(canListenTap: true, canUseAX: true, canPostEvents: true),
            isEnabled: false
        )
        controller.loadViewIfNeeded()
        XCTAssertTrue(controller.resetButtonForTesting.isHidden)
    }

    // MARK: - Setup

    /// A new user's first refusal is not a stale record. One that outlasts a trip to System
    /// Settings may be.
    func testSetupOffersResetOnlyWithSignsOfAStaleRecord() throws {
        let suite = "com.devtype.tests.reset.setup.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var snapshot = PermissionSnapshot(canListenTap: false, canUseAX: true, canPostEvents: true)
        let controller = PermissionOnboardingController(
            defaults: defaults,
            permissionSnapshotProvider: { snapshot },
            isTapRunningProvider: { false },
            openSettingsHandler: { _ in },
            requestPermissionHandler: { _ in },
            bundleURLProvider: { URL(fileURLWithPath: "/Applications/DevType.app", isDirectory: true) },
            bundleInstallStateProvider: { .installedAtPreferredPath },
            siblingPathsProvider: { [] },
            isApplicationActiveProvider: { true },
            requestSettleInterval: 0.02,
            refreshCoordinator: { _ in },
            isVoiceOverEnabledProvider: { false },
            voiceShortcutProvider: { nil },
            resetHandler: handler,
            stopEventTap: { [weak self] in self?.tapStops += 1 },
            onFinished: { _ in }
        )
        let window = NSWindow(contentViewController: controller)
        window.isReleasedWhenClosed = false
        controller.setStepForTesting(.inputMonitoring)
        XCTAssertTrue(controller.resetButtonForTesting.isHidden)

        controller.permissionActionBarForTesting.onRequest?(.inputMonitoring)
        XCTAssertTrue(controller.resetButtonForTesting.isHidden, "still waiting for the answer")
        let settled = expectation(description: "request settled")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { settled.fulfill() }
        wait(for: [settled], timeout: 10)
        XCTAssertTrue(controller.resetButtonForTesting.isHidden, "a first refusal is no evidence")
        XCTAssertFalse(controller.troubleshootingResetButtonForTesting.isHidden)

        controller.permissionActionBarForTesting.onOpenSettings?(.inputMonitoring)
        XCTAssertTrue(controller.resetButtonForTesting.isHidden, "still in System Settings")
        controller.refreshFromAppActivation()
        XCTAssertFalse(controller.resetButtonForTesting.isHidden)
        XCTAssertTrue(controller.troubleshootingResetButtonForTesting.isHidden)

        controller.resetButtonForTesting.performClick(nil)
        try XCTUnwrap(alerts.last?.answer)(0)
        XCTAssertEqual(resets, [[.inputMonitoring]])

        snapshot = PermissionSnapshot(canListenTap: true, canUseAX: true, canPostEvents: true)
        controller.renderForTesting()
        XCTAssertTrue(controller.resetButtonForTesting.isHidden)
        XCTAssertTrue(controller.troubleshootingResetButtonForTesting.isHidden)
    }

    func testARelaunchThatChangedNothingCountsAsASign() throws {
        let suite = "com.devtype.tests.reset.relaunched.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        ProcessIdentity.markRelaunchedToApply([.inputMonitoring], defaults: defaults)
        let controller = PermissionOnboardingController(
            defaults: defaults,
            permissionSnapshotProvider: {
                PermissionSnapshot(canListenTap: false, canUseAX: false, canPostEvents: false)
            },
            isTapRunningProvider: { false },
            openSettingsHandler: { _ in },
            bundleInstallStateProvider: { .installedAtPreferredPath },
            siblingPathsProvider: { [] },
            refreshCoordinator: { _ in },
            resetHandler: handler,
            stopEventTap: {},
            onFinished: { _ in }
        )
        _ = controller.view
        controller.setStepForTesting(.inputMonitoring)
        XCTAssertFalse(controller.resetButtonForTesting.isHidden)
        controller.setStepForTesting(.accessibilityAndPost)
        XCTAssertTrue(controller.resetButtonForTesting.isHidden, "Accessibility was not part of it")

        // macOS quits and reopens DevType itself while the user is in System Settings.
        controller.noteTermination()
        XCTAssertEqual(ProcessIdentity.consumeRelaunchedToApply(defaults: defaults), [], "nobody went there")
        controller.permissionActionBarForTesting.onOpenSettings?(.accessibility)
        controller.noteTermination()
        XCTAssertEqual(ProcessIdentity.consumeRelaunchedToApply(defaults: defaults), [.accessibility])
    }
}
