import XCTest
import ExpanderEngine
@testable import DevTypeAppCore

final class ActivityTransitionTrackerTests: XCTestCase {
    private let healthy = PermissionSnapshot(
        canListenTap: true,
        canUseAX: true,
        canPostEvents: true
    )

    func testHealthyLaunchIsQuietButPermissionRegressionsAndRecoveryAreRecorded() {
        var tracker = ActivityTransitionTracker()

        XCTAssertEqual(tracker.signals(for: status(snapshot: healthy, tapRunning: true)), [])

        let denied = PermissionSnapshot(
            canListenTap: false,
            canUseAX: true,
            canPostEvents: true
        )
        XCTAssertEqual(
            tracker.signals(for: status(snapshot: denied, tapRunning: false)),
            [.permissionState(snapshot: denied, tapRunning: false)]
        )
        XCTAssertEqual(
            tracker.signals(for: status(snapshot: denied, tapRunning: false)),
            [],
            "Polling the same state must not rewrite activity history"
        )
        XCTAssertEqual(
            tracker.signals(for: status(snapshot: healthy, tapRunning: true)),
            [.permissionState(snapshot: healthy, tapRunning: true)]
        )
    }

    func testExpansionLossIsReportedOnceAndRestoredOnlyAfterIt() {
        var tracker = ActivityTransitionTracker()
        let denied = PermissionSnapshot(canListenTap: false, canUseAX: true, canPostEvents: true)
        let healthyStatus = status(snapshot: healthy, tapRunning: true)
        let deniedStatus = status(snapshot: denied, tapRunning: false)

        XCTAssertNil(tracker.expansionLoss(for: healthyStatus, isSetupComplete: true))
        XCTAssertEqual(
            tracker.expansionLoss(for: deniedStatus, isSetupComplete: true),
            .lost([.inputMonitoring])
        )
        XCTAssertNil(tracker.expansionLoss(for: deniedStatus, isSetupComplete: true))
        XCTAssertEqual(tracker.expansionLoss(for: healthyStatus, isSetupComplete: true), .restored)
        XCTAssertNil(tracker.expansionLoss(for: healthyStatus, isSetupComplete: true))
    }

    func testExpansionIsNotReportedRestoredUntilTheTapRuns() {
        var tracker = ActivityTransitionTracker()
        let denied = PermissionSnapshot(canListenTap: true, canUseAX: false, canPostEvents: true)
        let running = status(snapshot: healthy, tapRunning: true)
        let grantedButStopped = status(snapshot: healthy, tapRunning: false)

        XCTAssertNil(tracker.expansionLoss(for: running, isSetupComplete: true))
        XCTAssertEqual(
            tracker.expansionLoss(for: status(snapshot: denied, tapRunning: false), isSetupComplete: true),
            .lost([.accessibility])
        )
        XCTAssertNil(tracker.expansionLoss(for: grantedButStopped, isSetupComplete: true))
        XCTAssertNil(tracker.expansionLoss(for: grantedButStopped, isSetupComplete: true))
        XCTAssertEqual(tracker.expansionLoss(for: running, isSetupComplete: true), .restored)
        // Pausing and resuming later is not a loss of permission.
        XCTAssertNil(tracker.expansionLoss(for: grantedButStopped, isSetupComplete: true))
        XCTAssertNil(tracker.expansionLoss(for: running, isSetupComplete: true))
    }

    func testExpansionLossIgnoresLaunchUnfinishedSetupAndPostEvents() {
        let none = PermissionSnapshot(canListenTap: false, canUseAX: false, canPostEvents: false)
        let noPostEvents = PermissionSnapshot(canListenTap: true, canUseAX: true, canPostEvents: false)

        var launch = ActivityTransitionTracker()
        XCTAssertNil(launch.expansionLoss(for: status(snapshot: none, tapRunning: false), isSetupComplete: true))
        XCTAssertNil(
            launch.expansionLoss(for: status(snapshot: healthy, tapRunning: true), isSetupComplete: true),
            "Nothing was reported lost, so nothing came back"
        )
        XCTAssertNil(launch.expansionLoss(for: status(snapshot: noPostEvents, tapRunning: true), isSetupComplete: true))

        var unfinished = ActivityTransitionTracker()
        XCTAssertNil(unfinished.expansionLoss(for: status(snapshot: healthy, tapRunning: true), isSetupComplete: false))
        XCTAssertNil(unfinished.expansionLoss(for: status(snapshot: none, tapRunning: false), isSetupComplete: false))
        XCTAssertNil(unfinished.expansionLoss(for: status(snapshot: healthy, tapRunning: true), isSetupComplete: true))
    }

    func testInjectFailureIsEdgeTriggeredAndRearmsAfterSuccess() {
        var tracker = ActivityTransitionTracker()
        _ = tracker.signals(for: status(snapshot: healthy, tapRunning: true))

        XCTAssertEqual(
            tracker.signals(for: status(snapshot: healthy, tapRunning: true, outcome: .refused("sensitive reason"))),
            [.injectionRefused]
        )
        XCTAssertEqual(
            tracker.signals(for: status(snapshot: healthy, tapRunning: true, outcome: .refused("different reason"))),
            [],
            "Free-form refusal text must not create distinct persistent events"
        )
        XCTAssertEqual(
            tracker.signals(for: status(snapshot: healthy, tapRunning: true, outcome: .succeeded)),
            []
        )
        XCTAssertEqual(
            tracker.signals(for: status(snapshot: healthy, tapRunning: true, outcome: .failedSilent)),
            [.injectionFailed]
        )
    }

    func testSecureInputRecordsOnlyTransitionsAndSkipsInitialInactiveState() {
        var tracker = ActivityTransitionTracker()

        XCTAssertNil(tracker.signalForSecureInput(active: false))
        XCTAssertEqual(tracker.signalForSecureInput(active: true), .secureInputChanged(active: true))
        XCTAssertNil(tracker.signalForSecureInput(active: true))
        XCTAssertEqual(tracker.signalForSecureInput(active: false), .secureInputChanged(active: false))
    }

    private func status(
        snapshot: PermissionSnapshot,
        tapRunning: Bool,
        outcome: PermissionCoordinator.InjectOutcome? = nil
    ) -> PermissionCoordinator.Status {
        PermissionCoordinator.Status(
            snapshot: snapshot,
            tapRunning: tapRunning,
            recommendsRelaunchForAX: false,
            lastInjectOutcome: outcome
        )
    }
}
