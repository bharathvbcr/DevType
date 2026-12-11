import AppKit
import ExpanderEngine
import SourceTreeTestSupport
import XCTest
@testable import DevTypeAppCore

private final class LockedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    func increment() {
        lock.lock()
        count += 1
        lock.unlock()
    }

    var value: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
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

    func testSystemLifecycleObserverCancelsOnSleepDisplaySleepUserSwitchAndScreenLock() {
        let workspaceCenter = NotificationCenter()
        let distributedCenter = NotificationCenter()
        let cancelCount = LockedCounter()

        let observer = VoiceSystemLifecycleObserver(
            workspaceCenter: workspaceCenter,
            distributedCenter: distributedCenter
        ) {
            cancelCount.increment()
        }
        defer { observer.invalidate() }

        workspaceCenter.post(name: NSWorkspace.willSleepNotification, object: nil)
        XCTAssertEqual(cancelCount.value, 1)

        workspaceCenter.post(name: NSWorkspace.screensDidSleepNotification, object: nil)
        XCTAssertEqual(cancelCount.value, 2)

        workspaceCenter.post(name: NSWorkspace.sessionDidResignActiveNotification, object: nil)
        XCTAssertEqual(cancelCount.value, 3)

        distributedCenter.post(name: Notification.Name("com.apple.screenIsLocked"), object: nil)
        XCTAssertEqual(cancelCount.value, 4)
    }

    func testSystemLifecycleObserverInvalidateStopsDelivery() {
        let workspaceCenter = NotificationCenter()
        let distributedCenter = NotificationCenter()
        let cancelCount = LockedCounter()

        let observer = VoiceSystemLifecycleObserver(
            workspaceCenter: workspaceCenter,
            distributedCenter: distributedCenter
        ) {
            cancelCount.increment()
        }

        workspaceCenter.post(name: NSWorkspace.willSleepNotification, object: nil)
        XCTAssertEqual(cancelCount.value, 1)

        observer.invalidate()
        observer.invalidate()

        workspaceCenter.post(name: NSWorkspace.willSleepNotification, object: nil)
        workspaceCenter.post(name: NSWorkspace.screensDidSleepNotification, object: nil)
        workspaceCenter.post(name: NSWorkspace.sessionDidResignActiveNotification, object: nil)
        distributedCenter.post(name: VoiceSystemLifecycleObserver.screenIsLockedNotification, object: nil)

        XCTAssertEqual(
            cancelCount.value,
            1,
            "Invalidating the lifecycle observer must stop all further notifications."
        )
    }

    func testSystemLifecycleObserverDeinitRemovesObservers() {
        let workspaceCenter = NotificationCenter()
        let distributedCenter = NotificationCenter()
        let cancelCount = LockedCounter()

        var observer: VoiceSystemLifecycleObserver? = VoiceSystemLifecycleObserver(
            workspaceCenter: workspaceCenter,
            distributedCenter: distributedCenter
        ) {
            cancelCount.increment()
        }

        workspaceCenter.post(name: NSWorkspace.willSleepNotification, object: nil)
        XCTAssertEqual(cancelCount.value, 1)

        observer = nil
        _ = observer

        workspaceCenter.post(name: NSWorkspace.willSleepNotification, object: nil)
        distributedCenter.post(name: VoiceSystemLifecycleObserver.screenIsLockedNotification, object: nil)
        XCTAssertEqual(cancelCount.value, 1)
    }

    @MainActor
    func testTerminationTeardownCompletesWithoutDeadlockingMainThread() {
        XCTAssertTrue(
            VoiceDictationController.shared.cancelForTermination(
                timeout: DurableVoiceCapture.drainJoinTimeout
            ),
            "Termination teardown must finish without deadlocking the main thread."
        )
    }

    @MainActor
    func testTerminationTeardownWaitsForCoordinatorAndRespectsTimeout() {
        let coordinatorCalls = LockedCounter()
        let completed = VoiceDictationController.shared.cancelForTermination(timeout: 1.0) {
            coordinatorCalls.increment()
            return true
        }
        XCTAssertTrue(completed)
        XCTAssertEqual(coordinatorCalls.value, 1)

        let timedOutResult = VoiceDictationController.shared.cancelForTermination(timeout: 0.05) {
            try? await Task.sleep(nanoseconds: 500_000_000)
            return false
        }
        XCTAssertFalse(
            timedOutResult,
            "Termination teardown must remain bounded instead of hanging indefinitely."
        )
    }

    func testAppDelegateWiresSystemLifecycleObserverAndTerminationTeardown() throws {
        let delegate = try SourceTree.text("Sources/DevTypeAppCore/AppDelegate.swift")

        let launchBody = try SourceTree.functionBody("func applicationDidFinishLaunching(", in: delegate)
        XCTAssertTrue(launchBody.contains("VoiceSystemLifecycleObserver"))
        XCTAssertTrue(launchBody.contains("VoiceDictationController.shared.cancelDictation()"))

        let terminateBody = try SourceTree.functionBody("func applicationWillTerminate(", in: delegate)
        let invalidateRange = try XCTUnwrap(terminateBody.range(of: "voiceLifecycleObserver?.invalidate()"))
        let cancelRange = try XCTUnwrap(
            terminateBody.range(of: "VoiceDictationController.shared.cancelForTermination()")
        )
        XCTAssertLessThan(
            invalidateRange.lowerBound,
            cancelRange.lowerBound,
            "The lifecycle observer must be invalidated before termination teardown runs."
        )

        let resignBody = try SourceTree.functionBody("func applicationDidResignActive(", in: delegate)
        XCTAssertFalse(
            resignBody.contains("cancelDictation") || resignBody.contains("cancelForTermination"),
            "Resigning active under .accessory policy must not cancel normal dictation into other apps."
        )
    }
}
