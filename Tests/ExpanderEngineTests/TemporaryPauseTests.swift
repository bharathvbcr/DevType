import XCTest
@testable import ExpanderEngine

final class TemporaryPauseTests: TapEventTestCase {
    private var savedUserPaused: Any?

    override func setUp() {
        savedUserPaused = UserDefaults.standard.object(forKey: ProcessIdentity.userPausedDefaultsKey)
        UserDefaults.standard.set(false, forKey: ProcessIdentity.userPausedDefaultsKey)
        super.setUp()
    }

    override func tearDown() {
        engine?.cancelTemporaryPause(resumeIfPaused: true)
        engine?.onPauseStateChanged = nil
        if let savedUserPaused {
            UserDefaults.standard.set(savedUserPaused, forKey: ProcessIdentity.userPausedDefaultsKey)
        } else {
            UserDefaults.standard.removeObject(forKey: ProcessIdentity.userPausedDefaultsKey)
        }
        super.tearDown()
    }

    func testTimedPauseAutoResumesAndNotifiesOnMainQueue() {
        let resumedExpectation = expectation(description: "timed pause auto-resumes on main queue")
        var observedModes: [TemporaryPauseMode?] = []
        engine.onPauseStateChanged = { mode in
            XCTAssertTrue(Thread.isMainThread)
            observedModes.append(mode)
            if mode == nil && observedModes.count >= 2 {
                resumedExpectation.fulfill()
            }
        }

        engine.pauseTemporarily(for: 0.08)

        XCTAssertFalse(engine.isEnabled)
        if case .timed = engine.temporaryPauseMode {
            // expected
        } else {
            XCTFail("Expected .timed temporaryPauseMode, got \(String(describing: engine.temporaryPauseMode))")
        }
        XCTAssertFalse(
            UserDefaults.standard.bool(forKey: ProcessIdentity.userPausedDefaultsKey),
            "Timed pause must not persist userPausedDefaultsKey"
        )

        wait(for: [resumedExpectation], timeout: 2.0)
        XCTAssertTrue(engine.isEnabled)
        XCTAssertNil(engine.temporaryPauseMode)
    }

    func testManualIndefinitePauseCancelsPendingTimedAutoResumeTimer() {
        engine.pauseTemporarily(for: 0.05)
        XCTAssertFalse(engine.isEnabled)

        engine.isEnabled = false
        XCTAssertNil(engine.temporaryPauseMode)
        XCTAssertTrue(UserDefaults.standard.bool(forKey: ProcessIdentity.userPausedDefaultsKey))

        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.15))
        XCTAssertFalse(
            engine.isEnabled,
            "An indefinite manual pause must cancel any pending timed auto-resume timer"
        )
        XCTAssertNil(engine.temporaryPauseMode)
    }

    func testManualResumeCancelsTemporaryPause() {
        engine.pauseTemporarily(for: 60)
        XCTAssertFalse(engine.isEnabled)
        XCTAssertNotNil(engine.temporaryPauseMode)

        engine.isEnabled = true
        XCTAssertTrue(engine.isEnabled)
        XCTAssertNil(engine.temporaryPauseMode)
        XCTAssertFalse(UserDefaults.standard.bool(forKey: ProcessIdentity.userPausedDefaultsKey))
    }

    func testTemporaryPausesDoNotPersistAcrossRelaunch() {
        UserDefaults.standard.set(false, forKey: ProcessIdentity.userPausedDefaultsKey)

        engine.pauseTemporarily(for: 60)
        XCTAssertFalse(engine.isEnabled)
        let relaunchedAfterTimed = EventTapEngine()
        XCTAssertTrue(
            relaunchedAfterTimed.isEnabled,
            "A timed pause must not leave a newly launched engine paused"
        )

        engine.pauseUntilAppSwitch()
        XCTAssertFalse(engine.isEnabled)
        let relaunchedAfterSwitch = EventTapEngine()
        XCTAssertTrue(
            relaunchedAfterSwitch.isEnabled,
            "An app-switch pause must not leave a newly launched engine paused"
        )
    }

    func testPauseUntilAppSwitchIgnoresDevTypeAndOriginThenResumesOnOtherApp() {
        setFrontmost(pid: 735, bundleID: "com.apple.Safari")
        engine.pauseUntilAppSwitch()

        XCTAssertFalse(engine.isEnabled)
        XCTAssertEqual(
            engine.temporaryPauseMode,
            .untilAppSwitch(originBundleID: "com.apple.Safari", originPID: 735)
        )

        // Opening the DevType status menu activates DevType itself and must not resume.
        engine.updateFrontmostContext(
            bundleID: ProcessIdentity.shared.bundleIdentifier,
            processID: ProcessInfo.processInfo.processIdentifier
        )
        XCTAssertFalse(engine.isEnabled)
        XCTAssertEqual(
            engine.temporaryPauseMode,
            .untilAppSwitch(originBundleID: "com.apple.Safari", originPID: 735)
        )

        // Returning to the origin app after closing the DevType menu must not resume.
        engine.updateFrontmostContext(bundleID: "com.apple.Safari", processID: 735)
        XCTAssertFalse(engine.isEnabled)
        XCTAssertEqual(
            engine.temporaryPauseMode,
            .untilAppSwitch(originBundleID: "com.apple.Safari", originPID: 735)
        )

        // Switching to a different non-DevType app resumes expansion automatically.
        engine.updateFrontmostContext(bundleID: "com.apple.Notes", processID: 901)
        XCTAssertTrue(engine.isEnabled)
        XCTAssertNil(engine.temporaryPauseMode)
    }

    func testSkipNextExpansionSuppressesSingleMatchThenResumesNormally() {
        let clearedExpectation = expectation(description: "skip-next clears after one match")
        engine.onPauseStateChanged = { mode in
            if mode == nil {
                clearedExpectation.fulfill()
            }
        }

        engine.armSkipNextExpansion()
        XCTAssertTrue(engine.isEnabled)
        XCTAssertEqual(engine.temporaryPauseMode, .skipNextExpansion)

        // First trigger match is suppressed once without arming a hold.
        type("`slm")
        XCTAssertFalse(hasHold, "Skip-next must suppress the matched trigger instead of holding or expanding")
        XCTAssertTrue(ring.isEmpty, "Skip-next must reset the buffer after consuming the trigger")
        XCTAssertNil(engine.temporaryPauseMode)
        XCTAssertEqual(engine.matchDropCounters.skipNextExpansion, 1)
        XCTAssertEqual(engine.matchDropCounters.lastReason, "skipNextExpansion")

        wait(for: [clearedExpectation], timeout: 1.0)

        // Subsequent trigger matches proceed normally (arming the ambiguous-prefix hold).
        type("`slm")
        XCTAssertTrue(hasHold, "Normal matching must resume immediately after skip-next is consumed")
    }
}
