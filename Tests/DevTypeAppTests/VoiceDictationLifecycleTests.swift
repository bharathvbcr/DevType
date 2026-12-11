import Foundation
import XCTest
@testable import DevTypeAppCore

private final class CancelProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var _cancelledAttempts: [VoiceDictationLifecycle.Attempt] = []
    private var _hideHUDCount = 0

    var cancelledAttempts: [VoiceDictationLifecycle.Attempt] {
        lock.lock()
        defer { lock.unlock() }
        return _cancelledAttempts
    }

    var hideHUDCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return _hideHUDCount
    }

    func recordCancel(attempt: VoiceDictationLifecycle.Attempt) {
        lock.lock()
        _cancelledAttempts.append(attempt)
        lock.unlock()
    }

    func recordHideHUD() {
        lock.lock()
        _hideHUDCount += 1
        lock.unlock()
    }
}

final class VoiceDictationLifecycleTests: XCTestCase {
    func testSecondToggleCancelsAPendingPermissionAttempt() {
        var lifecycle = VoiceDictationLifecycle()

        XCTAssertEqual(lifecycle.toggle(), .begin(attempt: 1))
        XCTAssertEqual(lifecycle.toggle(), .cancelPreparation(attempt: 1))
        XCTAssertEqual(lifecycle.phase, .idle)
        XCTAssertNil(
            lifecycle.beginCoordinatorStart(attempt: 1),
            "A permission continuation from a cancelled attempt must not start recording."
        )
    }

    func testSecondToggleDuringCoordinatorStartRequestsOneOrderedStop() {
        var lifecycle = VoiceDictationLifecycle()

        XCTAssertEqual(lifecycle.toggle(), .begin(attempt: 1))
        XCTAssertEqual(lifecycle.beginCoordinatorStart(attempt: 1)?.rawValue, 1)
        XCTAssertEqual(lifecycle.toggle(), .stop(attempt: 1))
        XCTAssertEqual(lifecycle.phase, .finishing(attempt: 1))
        XCTAssertFalse(
            lifecycle.coordinatorDidStart(attempt: 1),
            "A start that finishes after Stop was requested must not reactivate the controller."
        )
        XCTAssertEqual(lifecycle.toggle(), .ignore)
    }

    func testTerminalCompletionReleasesSingleFlightForANewerGeneration() {
        var lifecycle = VoiceDictationLifecycle()

        XCTAssertEqual(lifecycle.toggle(), .begin(attempt: 1))
        XCTAssertEqual(lifecycle.beginCoordinatorStart(attempt: 1)?.rawValue, 1)
        XCTAssertTrue(lifecycle.coordinatorDidStart(attempt: 1))
        XCTAssertEqual(lifecycle.phase, .active(attempt: 1))

        lifecycle.finishCurrentSession()

        XCTAssertEqual(lifecycle.toggle(), .begin(attempt: 2))
    }

    func testLateTerminalFromAnOlderAttemptCannotClearANewerAttempt() {
        var lifecycle = VoiceDictationLifecycle()

        XCTAssertEqual(lifecycle.toggle(), .begin(attempt: 1))
        XCTAssertNotNil(lifecycle.finish(attempt: 1))
        XCTAssertEqual(lifecycle.toggle(), .begin(attempt: 2))

        XCTAssertNil(lifecycle.finish(attempt: 1))
        XCTAssertEqual(lifecycle.phase, .preparing(attempt: 2))
        XCTAssertTrue(lifecycle.isLatestAttempt(2))
        XCTAssertFalse(lifecycle.isLatestAttempt(1))
    }

    func testSupersededVoiceAICompletionCannotClaimANewerOperation() {
        var lifecycle = VoiceAITransformLifecycle()

        let first = lifecycle.begin()
        XCTAssertEqual(lifecycle.invalidate(), first)

        let second = lifecycle.begin()
        XCTAssertFalse(
            lifecycle.claimCompletion(first),
            "A stale transform must not update the HUD, restore text, or inject into a newer target."
        )
        XCTAssertTrue(lifecycle.claimCompletion(second))
        XCTAssertFalse(
            lifecycle.claimCompletion(second),
            "A provider completion must be single-consumption even if it fires twice."
        )
    }

    // MARK: - cancelActiveDictationIfNeeded

    func testCancelActiveDictationIfNeededReturnsFalseWhenIdle() {
        let probe = CancelProbe()
        let controller = VoiceDictationController.makeForTesting(
            onCancelCoordinatorSession: { probe.recordCancel(attempt: $0) },
            onHideHUD: { probe.recordHideHUD() }
        )

        XCTAssertFalse(controller.cancelActiveDictationIfNeeded())
        XCTAssertEqual(controller.lifecyclePhaseForTesting, .idle)
        XCTAssertTrue(probe.cancelledAttempts.isEmpty)
        XCTAssertEqual(probe.hideHUDCount, 0)
    }

    func testCancelActiveDictationIfNeededCancelsPreparingPhase() {
        let probe = CancelProbe()
        let controller = VoiceDictationController.makeForTesting(
            onCancelCoordinatorSession: { probe.recordCancel(attempt: $0) },
            onHideHUD: { probe.recordHideHUD() }
        )

        controller.mutateLifecycleForTesting { lifecycle in
            XCTAssertEqual(lifecycle.toggle(), .begin(attempt: 1))
        }
        XCTAssertEqual(controller.lifecyclePhaseForTesting, .preparing(attempt: 1))

        XCTAssertTrue(controller.cancelActiveDictationIfNeeded())
        XCTAssertEqual(controller.lifecyclePhaseForTesting, .idle)
        XCTAssertTrue(probe.cancelledAttempts.isEmpty)
        XCTAssertEqual(probe.hideHUDCount, 1)
        XCTAssertFalse(controller.cancelActiveDictationIfNeeded())
    }

    func testCancelActiveDictationIfNeededCancelsStartingPhase() {
        let probe = CancelProbe()
        let controller = VoiceDictationController.makeForTesting(
            onCancelCoordinatorSession: { probe.recordCancel(attempt: $0) },
            onHideHUD: { probe.recordHideHUD() }
        )

        controller.mutateLifecycleForTesting { lifecycle in
            XCTAssertEqual(lifecycle.toggle(), .begin(attempt: 1))
            XCTAssertNotNil(lifecycle.beginCoordinatorStart(attempt: 1))
        }
        XCTAssertEqual(controller.lifecyclePhaseForTesting, .starting(attempt: 1))

        XCTAssertTrue(controller.cancelActiveDictationIfNeeded())
        XCTAssertEqual(controller.lifecyclePhaseForTesting, .finishing(attempt: 1))
        XCTAssertEqual(probe.cancelledAttempts, [1])
        XCTAssertEqual(probe.hideHUDCount, 0)
    }

    func testCancelActiveDictationIfNeededCancelsActivePhase() {
        let probe = CancelProbe()
        let controller = VoiceDictationController.makeForTesting(
            onCancelCoordinatorSession: { probe.recordCancel(attempt: $0) },
            onHideHUD: { probe.recordHideHUD() }
        )

        controller.mutateLifecycleForTesting { lifecycle in
            XCTAssertEqual(lifecycle.toggle(), .begin(attempt: 1))
            XCTAssertNotNil(lifecycle.beginCoordinatorStart(attempt: 1))
            XCTAssertTrue(lifecycle.coordinatorDidStart(attempt: 1))
        }
        XCTAssertEqual(controller.lifecyclePhaseForTesting, .active(attempt: 1))

        XCTAssertTrue(controller.cancelActiveDictationIfNeeded())
        XCTAssertEqual(controller.lifecyclePhaseForTesting, .finishing(attempt: 1))
        XCTAssertEqual(probe.cancelledAttempts, [1])
        XCTAssertEqual(probe.hideHUDCount, 0)
    }

    func testCancelActiveDictationIfNeededEscalatesFinishingPhase() {
        let probe = CancelProbe()
        let controller = VoiceDictationController.makeForTesting(
            onCancelCoordinatorSession: { probe.recordCancel(attempt: $0) },
            onHideHUD: { probe.recordHideHUD() }
        )

        controller.mutateLifecycleForTesting { lifecycle in
            XCTAssertEqual(lifecycle.toggle(), .begin(attempt: 1))
            XCTAssertNotNil(lifecycle.beginCoordinatorStart(attempt: 1))
            XCTAssertTrue(lifecycle.coordinatorDidStart(attempt: 1))
            XCTAssertEqual(lifecycle.toggle(), .stop(attempt: 1))
        }
        XCTAssertEqual(controller.lifecyclePhaseForTesting, .finishing(attempt: 1))

        XCTAssertTrue(controller.cancelActiveDictationIfNeeded())
        XCTAssertEqual(controller.lifecyclePhaseForTesting, .finishing(attempt: 1))
        XCTAssertEqual(probe.cancelledAttempts, [1])
        XCTAssertEqual(probe.hideHUDCount, 0)
    }

    func testCancelActiveDictationIfNeededCancelsActiveAITransformWhenSessionIsIdle() {
        let probe = CancelProbe()
        let controller = VoiceDictationController.makeForTesting(
            onCancelCoordinatorSession: { probe.recordCancel(attempt: $0) },
            onHideHUD: { probe.recordHideHUD() }
        )

        controller.mutateAITransformLifecycleForTesting { aiLifecycle in
            _ = aiLifecycle.begin()
        }
        XCTAssertEqual(controller.lifecyclePhaseForTesting, .idle)
        XCTAssertNotNil(controller.activeAITransformOperationForTesting)

        XCTAssertTrue(controller.cancelActiveDictationIfNeeded())
        XCTAssertNil(controller.activeAITransformOperationForTesting)
        XCTAssertTrue(probe.cancelledAttempts.isEmpty)
        XCTAssertEqual(probe.hideHUDCount, 1)
        XCTAssertFalse(
            controller.cancelActiveDictationIfNeeded(),
            "Once the active AI transform is discarded, Escape must pass through again."
        )
    }
}
