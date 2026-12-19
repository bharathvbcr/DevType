import Foundation
import XCTest
@testable import ExpanderEngine

final class TapRecoveryAndHostHardeningTests: XCTestCase {
    private func seedBufferAndUndo(on engine: EventTapEngine) {
        engine.lock.lock()
        engine.ringBuffer.append(contentsOf: ":sig")
        engine.lock.unlock()
        engine.pipeline.recordUndoExpansion(
            .init(
                erasePlan: ErasePlan(text: ":sig"),
                injectedText: "Best regards",
                triggerText: ":sig",
                bundleID: "com.apple.TextEdit"
            ),
            target: .init(pid: 1_234, element: nil, range: nil)
        )
    }

    func testHandleTapDisabledClearsRingBufferAndLastExpansion() {
        let engine = EventTapEngine()
        seedBufferAndUndo(on: engine)

        engine.lock.lock()
        XCTAssertFalse(engine.ringBuffer.isEmpty)
        engine.lock.unlock()
        XCTAssertNotNil(engine.pipeline.lastExpansion)

        engine.handleTapDisabled(reason: .timeout)

        engine.lock.lock()
        XCTAssertTrue(engine.ringBuffer.isEmpty, "handleTapDisabled must clear stale typing buffer")
        engine.lock.unlock()
        XCTAssertNil(engine.pipeline.lastExpansion, "handleTapDisabled must clear stale undo state")
    }

    func testCheckTapHealthClearsStateAndRetriesWithBackoffAfterTransientStartFailure() {
        let engine = EventTapEngine()
        var clock = Date(timeIntervalSinceReferenceDate: 1_000_000)
        engine.now = { clock }

        var attempts = 0
        var shouldSucceed = false
        var permissionsBlocked = false
        engine.permissionsBlockTapForTesting = { permissionsBlocked }
        engine.tapStartAttemptForTesting = {
            attempts += 1
            if shouldSucceed {
                engine.lock.lock()
                engine._isTapRunning = true
                engine._wantsTapRunning = true
                engine.lock.unlock()
                return true
            }
            engine.lock.lock()
            engine._isTapRunning = false
            engine.lock.unlock()
            return false
        }

        // Simulate desired tap running after a transient start() failure: `_wantsTapRunning` stays
        // true while `_isTapRunning` is false and `_eventTapPort` is nil.
        engine.lock.lock()
        engine._isEnabled = true
        engine._wantsTapRunning = true
        engine._isTapRunning = false
        engine.lock.unlock()
        seedBufferAndUndo(on: engine)

        // First health tick retries immediately and clears stale buffer/undo state.
        engine.checkTapHealth()
        XCTAssertEqual(attempts, 1)
        XCTAssertTrue(engine.wantsTapRunning)
        XCTAssertFalse(engine.isTapRunning)
        engine.lock.lock()
        XCTAssertTrue(engine.ringBuffer.isEmpty, "checkTapHealth must clear stale typing buffer")
        engine.lock.unlock()
        XCTAssertNil(engine.pipeline.lastExpansion, "checkTapHealth must clear stale undo state")

        // Immediate follow-up tick inside initial backoff does not hammer start().
        clock += 1.0
        engine.checkTapHealth()
        XCTAssertEqual(attempts, 1, "backoff must throttle immediate retries")
        XCTAssertTrue(engine.wantsTapRunning)

        // Once initial backoff elapses, health monitor retries again.
        clock += EventTapEngine.tapReinstallInitialBackoff
        engine.checkTapHealth()
        XCTAssertEqual(attempts, 2)
        XCTAssertTrue(engine.wantsTapRunning)

        // Backoff doubles after second failure.
        clock += EventTapEngine.tapReinstallInitialBackoff
        engine.checkTapHealth()
        XCTAssertEqual(attempts, 2, "second failure must double backoff")

        // After doubled backoff, retry succeeds and recovers live state.
        shouldSucceed = true
        clock += EventTapEngine.tapReinstallInitialBackoff
        engine.checkTapHealth()
        XCTAssertEqual(attempts, 3)
        XCTAssertTrue(engine.wantsTapRunning)
        XCTAssertTrue(engine.isTapRunning)

        // If permissions later block the tap, health monitor clears `_wantsTapRunning` and stops.
        engine.lock.lock()
        engine._isTapRunning = false
        engine.lock.unlock()
        permissionsBlocked = true
        engine.checkTapHealth()
        XCTAssertEqual(attempts, 3)
        XCTAssertFalse(engine.wantsTapRunning)
        XCTAssertFalse(engine.isTapRunning)
    }

    func testOrgAlacrittyIsRecognizedAsTerminalAndSecureFieldRolesIncludeTextArea() {
        XCTAssertTrue(AXContextChecker.shared.isTerminalBundleID("org.alacritty"))
        XCTAssertTrue(AXContextChecker.shared.isTerminalBundleID("io.alacritty"))
        XCTAssertTrue(AXContextChecker.secureFieldRoles.contains("AXSecureTextField"))
        XCTAssertTrue(AXContextChecker.secureFieldRoles.contains("AXSecureTextArea"))
    }

    func testPasteboardBrokerArmsStallExtensionViaAppProbeWhenBaselineIsNil() {
        var probedPIDs: [pid_t] = []
        var responsiveEnv = PasteboardBroker.Environment()
        responsiveEnv.appRespondedAtPaste = { pid in
            probedPIDs.append(pid)
            return true
        }
        let responsiveBroker = PasteboardBroker(
            hid: HIDKeyPoster.shared,
            verifier: DeliveryVerifier.shared,
            timing: InjectTimingStore(),
            policyStore: AppInjectionPolicyStore(),
            now: InputClock.monotonicNow,
            environment: responsiveEnv
        )

        // AX-unreadable host (`baseline == nil`) that answers app-level AX arms stall extension.
        XCTAssertTrue(
            responsiveBroker.resolveHostRespondedAtPaste(baselinePresent: false, targetPID: 4_242)
        )
        XCTAssertEqual(probedPIDs, [4_242])

        // When baseline already succeeded, no extra app probe is needed.
        XCTAssertTrue(
            responsiveBroker.resolveHostRespondedAtPaste(baselinePresent: true, targetPID: 4_242)
        )
        XCTAssertEqual(probedPIDs, [4_242])

        // Invalid or nil PID stays disarmed without probing.
        XCTAssertFalse(
            responsiveBroker.resolveHostRespondedAtPaste(baselinePresent: false, targetPID: nil)
        )
        XCTAssertFalse(
            responsiveBroker.resolveHostRespondedAtPaste(baselinePresent: false, targetPID: 0)
        )

        // Unresponsive app stays disarmed.
        var silentEnv = PasteboardBroker.Environment()
        silentEnv.appRespondedAtPaste = { _ in false }
        let silentBroker = PasteboardBroker(
            hid: HIDKeyPoster.shared,
            verifier: DeliveryVerifier.shared,
            timing: InjectTimingStore(),
            policyStore: AppInjectionPolicyStore(),
            now: InputClock.monotonicNow,
            environment: silentEnv
        )
        XCTAssertFalse(
            silentBroker.resolveHostRespondedAtPaste(baselinePresent: false, targetPID: 4_242)
        )
    }
}
