import XCTest
import Foundation
import SourceTreeTestSupport
@testable import DevTypeAppCore

private final class CueRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var beepCountValue = 0
    private var beepedOnMainThreadValue = false
    private var sleepDurationsValue: [UInt64] = []

    func recordBeep(isMainThread: Bool) {
        lock.lock()
        beepCountValue += 1
        beepedOnMainThreadValue = isMainThread
        lock.unlock()
    }

    func recordSleep(_ nanoseconds: UInt64) {
        lock.lock()
        sleepDurationsValue.append(nanoseconds)
        lock.unlock()
    }

    var beepCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return beepCountValue
    }

    var beepedOnMainThread: Bool {
        lock.lock()
        defer { lock.unlock() }
        return beepedOnMainThreadValue
    }

    var sleepDurations: [UInt64] {
        lock.lock()
        defer { lock.unlock() }
        return sleepDurationsValue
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

    func testStartCuePlaysOnMainActorAndWaitsBoundedSettlingDelayOnWiredRoute() async {
        let recorder = CueRecorder()

        await VoiceDictationController.performStartCue(
            isSoundFeedbackEnabled: { true },
            hasSharedWirelessRoute: { false },
            beep: { recorder.recordBeep(isMainThread: Thread.isMainThread) },
            sleep: { nanoseconds in recorder.recordSleep(nanoseconds) }
        )

        XCTAssertEqual(recorder.beepCount, 1)
        XCTAssertTrue(recorder.beepedOnMainThread, "NSSound.beep() must execute on MainActor")
        XCTAssertEqual(recorder.sleepDurations, [VoiceDictationController.startCueSettlingNanoseconds])
        XCTAssertLessThanOrEqual(
            VoiceDictationController.startCueSettlingNanoseconds,
            150_000_000,
            "Start cue settling delay must stay at or below 150 ms"
        )
    }

    func testStartCueSuppressesBeepAndDelayOnSharedWirelessRoute() async {
        let recorder = CueRecorder()

        await VoiceDictationController.performStartCue(
            isSoundFeedbackEnabled: { true },
            hasSharedWirelessRoute: { true },
            beep: { recorder.recordBeep(isMainThread: Thread.isMainThread) },
            sleep: { nanoseconds in recorder.recordSleep(nanoseconds) }
        )

        XCTAssertEqual(recorder.beepCount, 0, "Shared wireless route must skip start beep")
        XCTAssertTrue(recorder.sleepDurations.isEmpty, "Shared wireless route must open capture without delay")
    }

    func testStartCueSuppressesBeepAndDelayWhenSoundFeedbackIsDisabled() async {
        let recorder = CueRecorder()

        await VoiceDictationController.performStartCue(
            isSoundFeedbackEnabled: { false },
            hasSharedWirelessRoute: { false },
            beep: { recorder.recordBeep(isMainThread: Thread.isMainThread) },
            sleep: { nanoseconds in recorder.recordSleep(nanoseconds) }
        )

        XCTAssertEqual(recorder.beepCount, 0)
        XCTAssertTrue(recorder.sleepDurations.isEmpty)
    }

    func testFinishCuePlaysOnlyWhenEnabledAndNotSharedWirelessRoute() async {
        let wiredRecorder = CueRecorder()
        await VoiceDictationController.performFinishCue(
            isSoundFeedbackEnabled: { true },
            hasSharedWirelessRoute: { false },
            beep: { wiredRecorder.recordBeep(isMainThread: Thread.isMainThread) }
        )
        XCTAssertEqual(wiredRecorder.beepCount, 1)
        XCTAssertTrue(wiredRecorder.beepedOnMainThread)

        let wirelessRecorder = CueRecorder()
        await VoiceDictationController.performFinishCue(
            isSoundFeedbackEnabled: { true },
            hasSharedWirelessRoute: { true },
            beep: { wirelessRecorder.recordBeep(isMainThread: Thread.isMainThread) }
        )
        XCTAssertEqual(wirelessRecorder.beepCount, 0)

        let disabledRecorder = CueRecorder()
        await VoiceDictationController.performFinishCue(
            isSoundFeedbackEnabled: { false },
            hasSharedWirelessRoute: { false },
            beep: { disabledRecorder.recordBeep(isMainThread: Thread.isMainThread) }
        )
        XCTAssertEqual(disabledRecorder.beepCount, 0)
    }

    func testRunCoordinatorStartDoesNotInvokePostStartBeepAndInstallCallbacksWiresCueHooks() throws {
        let source = try SourceTree.text("Sources/DevTypeAppCore/VoiceDictationController.swift")
        let startRange = try XCTUnwrap(source.range(of: "private func runCoordinatorStart("))
        let finishRange = try XCTUnwrap(source.range(of: "private func finishCoordinatorSession("))
        let runCoordinatorStartBody = String(source[startRange.lowerBound..<finishRange.lowerBound])

        XCTAssertFalse(
            runCoordinatorStartBody.contains("NSSound.beep()"),
            "runCoordinatorStart must not invoke NSSound.beep() after startSession returns"
        )
        XCTAssertTrue(source.contains("setOnBeforeCaptureStart"))
        XCTAssertTrue(source.contains("setOnAfterCaptureStop"))
    }
}
