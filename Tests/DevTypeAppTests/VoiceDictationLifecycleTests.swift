import AppKit
@testable import ExpanderEngine
import SourceTreeTestSupport
import XCTest
@testable import DevTypeAppCore
import Foundation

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

    /// Sleep and lock interrupt a dictation; only Escape and the Cancel button throw it away.
    /// Launch cleanup keeps untranscribed audio unless it was thrown away.
    func testOnlyUserCancelRoutesDiscardTheRecording() throws {
        let hud = try SourceTree.functionBody(
            "func cancelRecording(", in: SourceTree.text("Sources/DevTypeAppCore/VoiceHUDPanel.swift")
        )
        XCTAssertTrue(hud.contains("cancelDictation(discardedByUser: true)"))

        let controller = try SourceTree.text("Sources/DevTypeAppCore/VoiceDictationController.swift")
        let escape = try SourceTree.functionBody("func cancelActiveDictationIfNeeded(", in: controller)
        XCTAssertTrue(escape.contains("discardedByUser: true"))

        let delegate = try SourceTree.text("Sources/DevTypeAppCore/AppDelegate.swift")
        XCTAssertFalse(delegate.contains("discardedByUser"))
    }

    func testAppDelegateWiresSystemLifecycleObserverAndTerminationTeardown() throws {
        let delegate = try SourceTree.text("Sources/DevTypeAppCore/AppDelegate.swift")

        let launchBody = try SourceTree.functionBody("func applicationDidFinishLaunching(", in: delegate)
        XCTAssertTrue(launchBody.contains("VoiceSystemLifecycleObserver"))
        XCTAssertTrue(launchBody.contains("VoiceDictationController.shared.cancelDictation()"))
        // speechController is VoiceSpeechController.shared in production (#150); a second direct
        // VoiceSpeechController.shared.stop() would stop the same controller twice.
        XCTAssertFalse(launchBody.contains("VoiceSpeechController.shared.stop()"))
        XCTAssertTrue(launchBody.contains("DispatchQueue.main.async"))
        XCTAssertTrue(launchBody.contains("speechSelectionGeneration &+= 1"))
        XCTAssertTrue(launchBody.contains("speechController.stop()"))
        XCTAssertTrue(launchBody.contains("stopSpeaking(nil)"))
        XCTAssertTrue(launchBody.contains("PreferencesWindowController.shared.stopSpeechPreview()"))

        let terminateBody = try SourceTree.functionBody("func applicationWillTerminate(", in: delegate)
        let invalidateRange = try XCTUnwrap(terminateBody.range(of: "voiceLifecycleObserver?.invalidate()"))
        let cancelRange = try XCTUnwrap(
            terminateBody.range(of: "VoiceDictationController.shared.cancelForTermination()")
        )
        let stopSpeechRange = try XCTUnwrap(
            terminateBody.range(of: "VoiceSpeechController.shared.stopForTermination()")
        )
        let stopPreviewRange = try XCTUnwrap(
            terminateBody.range(of: "PreferencesWindowController.shared.stopSpeechPreview()")
        )
        let stopPlaybackRange = try XCTUnwrap(
            terminateBody.range(of: "speechController.stop()")
        )
        XCTAssertLessThan(
            invalidateRange.lowerBound,
            cancelRange.lowerBound,
            "The lifecycle observer must be invalidated before termination teardown runs."
        )
        XCTAssertLessThan(
            invalidateRange.lowerBound,
            stopSpeechRange.lowerBound,
            "The lifecycle observer must be invalidated before speech termination teardown runs."
        )
        XCTAssertLessThan(
            invalidateRange.lowerBound,
            stopPreviewRange.lowerBound,
            "The lifecycle observer must be invalidated before preview stop runs."
        )
        XCTAssertLessThan(
            invalidateRange.lowerBound,
            stopPlaybackRange.lowerBound,
            "The lifecycle observer must be invalidated before playback stop runs."
        )

        let resignBody = try SourceTree.functionBody("func applicationDidResignActive(", in: delegate)
        XCTAssertFalse(
            resignBody.contains("cancelDictation")
                || resignBody.contains("cancelForTermination")
                || resignBody.contains("VoiceSpeechController")
                || resignBody.contains("speechController.stop()")
                || resignBody.contains("stopSpeechPreview()"),
            "Resigning active under .accessory policy must not cancel normal dictation or background speech playback."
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

    func testEscapeCancelOfPreparingSessionClearsTapVoiceSessionFlag() {
        let probe = CancelProbe()
        let controller = VoiceDictationController.makeForTesting(
            onCancelCoordinatorSession: { probe.recordCancel(attempt: $0) },
            onHideHUD: { probe.recordHideHUD() }
        )
        controller.mutateLifecycleForTesting { lifecycle in
            XCTAssertEqual(lifecycle.toggle(), .begin(attempt: 1))
        }
        EventTapEngine.shared.setVoiceSessionActive(true)
        defer { EventTapEngine.shared.setVoiceSessionActive(false) }

        XCTAssertTrue(controller.cancelActiveDictationIfNeeded())
        XCTAssertEqual(controller.lifecyclePhaseForTesting, .idle)
        XCTAssertFalse(
            EventTapEngine.shared.isVoiceSessionActive,
            "Escape-cancelling a preparing session must clear the tap's push-to-talk session flag."
        )
    }

    @MainActor
    func testTerminationTeardownClearsTapVoiceSessionFlag() {
        EventTapEngine.shared.setVoiceSessionActive(true)
        defer { EventTapEngine.shared.setVoiceSessionActive(false) }

        XCTAssertTrue(VoiceDictationController.shared.cancelForTermination(timeout: 1.0) { true })
        XCTAssertFalse(EventTapEngine.shared.isVoiceSessionActive)
    }

    func testControllerDoesNotInvokePostCaptureBeepDirectly() throws {
        let source = try SourceTree.text("Sources/DevTypeAppCore/VoiceDictationController.swift")
        XCTAssertFalse(
            source.contains("NSSound.beep()"),
            "Dictation sound cues must route through VoiceAudioArbitrator, not NSSound.beep() after capture starts."
        )
    }

    // MARK: - Modal preflight guard & unified start flow

    func testModalPreflightDefersHoldReleaseAndRestoresPreparingOnExit() {
        var lifecycle = VoiceDictationLifecycle()

        XCTAssertEqual(lifecycle.beginIfIdle(), 1)
        XCTAssertTrue(lifecycle.enterModalPreflight(attempt: 1))
        XCTAssertEqual(lifecycle.phase, .awaitingPreflight(attempt: 1, holdReleased: false))
        XCTAssertFalse(lifecycle.isPreparing(attempt: 1))
        XCTAssertNil(lifecycle.beginCoordinatorStart(attempt: 1))

        XCTAssertEqual(lifecycle.requestHoldRelease(), .none)
        XCTAssertEqual(lifecycle.phase, .awaitingPreflight(attempt: 1, holdReleased: true))

        XCTAssertEqual(lifecycle.exitModalPreflight(attempt: 1), true)
        XCTAssertEqual(lifecycle.phase, .preparing(attempt: 1))
        XCTAssertTrue(lifecycle.isPreparing(attempt: 1))
    }

    func testModalPreflightExitWithoutHoldReleaseReturnsFalseAndRejectsMismatchedAttempt() {
        var lifecycle = VoiceDictationLifecycle()

        XCTAssertFalse(lifecycle.enterModalPreflight(attempt: 1))
        XCTAssertEqual(lifecycle.beginIfIdle(), 1)
        XCTAssertTrue(lifecycle.enterModalPreflight(attempt: 1))
        XCTAssertNil(lifecycle.exitModalPreflight(attempt: 2))
        XCTAssertEqual(lifecycle.exitModalPreflight(attempt: 1), false)
        XCTAssertEqual(lifecycle.phase, .preparing(attempt: 1))
        XCTAssertNil(lifecycle.exitModalPreflight(attempt: 1))
    }

    func testExplicitCancelAndToggleAbortModalPreflightImmediately() {
        var lifecycle = VoiceDictationLifecycle()

        XCTAssertEqual(lifecycle.beginIfIdle(), 1)
        XCTAssertTrue(lifecycle.enterModalPreflight(attempt: 1))
        XCTAssertEqual(lifecycle.requestHoldRelease(), .none)
        XCTAssertEqual(lifecycle.toggle(), .cancelPreparation(attempt: 1))
        XCTAssertEqual(lifecycle.phase, .idle)
        XCTAssertNil(lifecycle.exitModalPreflight(attempt: 1))

        XCTAssertEqual(lifecycle.beginIfIdle(), 2)
        XCTAssertTrue(lifecycle.enterModalPreflight(attempt: 2))
        XCTAssertEqual(lifecycle.requestHoldRelease(), .none)
        XCTAssertEqual(lifecycle.requestCancel(), .cancelPreparation(attempt: 2))
        XCTAssertEqual(lifecycle.phase, .idle)
    }

    func testCancelDictationAndEscapeCancelAbortModalPreflightAndClearTapFlag() {
        let probe = CancelProbe()
        let controller = VoiceDictationController.makeForTesting(
            onCancelCoordinatorSession: { probe.recordCancel(attempt: $0) },
            onHideHUD: { probe.recordHideHUD() }
        )
        defer { EventTapEngine.shared.setVoiceSessionActive(false) }

        controller.mutateLifecycleForTesting { lifecycle in
            XCTAssertEqual(lifecycle.beginIfIdle(), 1)
            XCTAssertTrue(lifecycle.enterModalPreflight(attempt: 1))
            XCTAssertEqual(lifecycle.requestHoldRelease(), .none)
        }
        EventTapEngine.shared.setVoiceSessionActive(true)

        XCTAssertTrue(controller.cancelActiveDictationIfNeeded())
        XCTAssertEqual(controller.lifecyclePhaseForTesting, .idle)
        XCTAssertFalse(EventTapEngine.shared.isVoiceSessionActive)
        XCTAssertTrue(probe.cancelledAttempts.isEmpty)
        XCTAssertEqual(probe.hideHUDCount, 1)

        controller.mutateLifecycleForTesting { lifecycle in
            XCTAssertEqual(lifecycle.beginIfIdle(), 2)
            XCTAssertTrue(lifecycle.enterModalPreflight(attempt: 2))
        }
        EventTapEngine.shared.setVoiceSessionActive(true)

        controller.cancelDictation()
        XCTAssertEqual(controller.lifecyclePhaseForTesting, .idle)
        XCTAssertFalse(EventTapEngine.shared.isVoiceSessionActive)
    }

    @MainActor
    func testTerminationTeardownAbortsModalPreflightAndClearsTapFlag() {
        let controller = VoiceDictationController.makeForTesting()
        defer { EventTapEngine.shared.setVoiceSessionActive(false) }

        controller.mutateLifecycleForTesting { lifecycle in
            XCTAssertEqual(lifecycle.beginIfIdle(), 1)
            XCTAssertTrue(lifecycle.enterModalPreflight(attempt: 1))
        }
        EventTapEngine.shared.setVoiceSessionActive(true)

        XCTAssertTrue(controller.cancelForTermination(timeout: 1.0) { true })
        XCTAssertEqual(controller.lifecyclePhaseForTesting, .idle)
        XCTAssertFalse(EventTapEngine.shared.isVoiceSessionActive)
    }

    func testAllStartEntryPointsClearRecoveryStateAndCloseRecoveryPopover() {
        VoicePreferences.resetAllForTesting()
        VoicePreferences.transcriptionEngine = .appleSpeech
        defer {
            VoicePreferences.resetAllForTesting()
            EventTapEngine.shared.setVoiceSessionActive(false)
        }

        let startActions: [(String, (VoiceDictationController) -> Void)] = [
            ("toggleDictation", { $0.toggleDictation() }),
            ("startHoldDictation", { $0.startHoldDictation() }),
            ("startHandsFreeDictation", { $0.startHandsFreeDictation() })
        ]

        for (label, startAction) in startActions {
            let popoverCloses = LockedCounter()
            let controller = VoiceDictationController.makeForTesting(
                onCloseRecoveryPopover: { popoverCloses.increment() },
                onContinuePostConsent: { _, _, _ in }
            )
            controller.seedRecoveryStateForTesting()
            controller.mutateAITransformLifecycleForTesting { aiLifecycle in
                _ = aiLifecycle.begin()
            }

            XCTAssertTrue(controller.hasPendingRecoverableMetadataForTesting, label)
            XCTAssertTrue(controller.hasLastRetryableAICommandForTesting, label)
            XCTAssertNotNil(controller.activeAITransformOperationForTesting, label)

            startAction(controller)

            XCTAssertFalse(
                controller.hasPendingRecoverableMetadataForTesting,
                "\(label) must clear pendingRecoverableMetadata before preflight."
            )
            XCTAssertFalse(
                controller.hasLastRetryableAICommandForTesting,
                "\(label) must clear lastRetryableAICommand before preflight."
            )
            XCTAssertNil(
                controller.activeAITransformOperationForTesting,
                "\(label) must discard active AI transforms before preflight."
            )
            XCTAssertEqual(
                popoverCloses.value,
                1,
                "\(label) must close the recovery popover before preflight."
            )
            XCTAssertTrue(EventTapEngine.shared.isVoiceSessionActive, label)
            EventTapEngine.shared.setVoiceSessionActive(false)
        }
    }

    // MARK: - AppMuteStore enforcement

    private func makeIsolatedMuteStore() throws -> (AppMuteStore, URL) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-voice-mute-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let store = AppMuteStore(fileURL: directory.appendingPathComponent("muted-apps.json"))
        return (store, directory)
    }

    func testDictationStartRefusesDenylistedAppAcrossAllEntryPoints() throws {
        let (muteStore, directory) = try makeIsolatedMuteStore()
        defer {
            try? FileManager.default.removeItem(at: directory)
            EventTapEngine.shared.setVoiceSessionActive(false)
        }
        muteStore.mute("com.example.MutedApp")

        let startActions: [(String, (VoiceDictationController) -> Void)] = [
            ("toggleDictation", { $0.toggleDictation() }),
            ("startHoldDictation", { $0.startHoldDictation() }),
            ("startHandsFreeDictation", { $0.startHandsFreeDictation() })
        ]

        for (label, startAction) in startActions {
            let popoverCloses = LockedCounter()
            let mutedNotices = LockedCounter()
            let controller = VoiceDictationController.makeForTesting(
                muteStore: muteStore,
                onCloseRecoveryPopover: { popoverCloses.increment() },
                targetBundleIdentifierOverride: { _ in "com.example.MutedApp" },
                onShowMutedAppNotice: { _ in mutedNotices.increment() }
            )

            startAction(controller)

            XCTAssertEqual(controller.lifecyclePhaseForTesting, .idle, label)
            XCTAssertFalse(EventTapEngine.shared.isVoiceSessionActive, label)
            XCTAssertEqual(mutedNotices.value, 1, label)
            XCTAssertEqual(popoverCloses.value, 0, label)
        }
    }

    func testDictationStartEnforcesAllowlistIncludingNilAndEmptyBundleIDs() throws {
        let (muteStore, directory) = try makeIsolatedMuteStore()
        defer {
            try? FileManager.default.removeItem(at: directory)
            EventTapEngine.shared.setVoiceSessionActive(false)
        }
        muteStore.setMode(.allowlist)
        muteStore.unmute("com.example.AllowedApp")

        let blockedBundleIDs: [(String, String?)] = [
            ("unlisted", "com.example.UnlistedApp"),
            ("nil", nil),
            ("empty", "")
        ]

        for (label, bundleID) in blockedBundleIDs {
            let mutedNotices = LockedCounter()
            let controller = VoiceDictationController.makeForTesting(
                muteStore: muteStore,
                targetBundleIdentifierOverride: { _ in bundleID },
                onShowMutedAppNotice: { _ in mutedNotices.increment() }
            )

            controller.startHandsFreeDictation()

            XCTAssertEqual(controller.lifecyclePhaseForTesting, .idle, label)
            XCTAssertFalse(EventTapEngine.shared.isVoiceSessionActive, label)
            XCTAssertEqual(mutedNotices.value, 1, label)
        }

        let allowedNotices = LockedCounter()
        let allowedController = VoiceDictationController.makeForTesting(
            muteStore: muteStore,
            onCloseRecoveryPopover: {},
            onContinuePostConsent: { _, _, _ in },
            onShowError: { _, _ in },
            onPreflightTerminal: { _ in },
            targetBundleIdentifierOverride: { _ in "com.example.AllowedApp" },
            onShowMutedAppNotice: { _ in allowedNotices.increment() }
        )
        defer { allowedController.cancelDictation() }

        allowedController.startHandsFreeDictation()

        XCTAssertNotEqual(allowedController.lifecyclePhaseForTesting, .idle)
        XCTAssertTrue(EventTapEngine.shared.isVoiceSessionActive)
        XCTAssertEqual(allowedNotices.value, 0)
    }

    func testStartPreflightEnforcesMidSessionMuteRuleChange() throws {
        let (muteStore, directory) = try makeIsolatedMuteStore()
        defer {
            try? FileManager.default.removeItem(at: directory)
            EventTapEngine.shared.setVoiceSessionActive(false)
        }
        muteStore.mute("com.example.MutedApp")

        let mutedNotices = LockedCounter()
        let beginSessionCount = LockedCounter()
        let controller = VoiceDictationController.makeForTesting(
            muteStore: muteStore,
            onBeginSession: { _, _ in beginSessionCount.increment() },
            targetBundleIdentifierOverride: { _ in "com.example.MutedApp" },
            onShowMutedAppNotice: { _ in mutedNotices.increment() }
        )

        controller.startPreflightForTesting(mode: .handsFree, engine: .appleSpeech)

        XCTAssertEqual(controller.lifecyclePhaseForTesting, .idle)
        XCTAssertFalse(EventTapEngine.shared.isVoiceSessionActive)
        XCTAssertEqual(mutedNotices.value, 1)
        XCTAssertEqual(beginSessionCount.value, 0)
    }

    @MainActor
    func testDeliverAITextEnforcesDenylistAllowlistAndMidSessionMuteChanges() throws {
        final class LockedBundleID: @unchecked Sendable {
            private let lock = NSLock()
            private var value: String?

            init(_ initial: String?) {
                value = initial
            }

            func get() -> String? {
                lock.lock()
                defer { lock.unlock() }
                return value
            }

            func set(_ next: String?) {
                lock.lock()
                value = next
                lock.unlock()
            }
        }

        let (muteStore, directory) = try makeIsolatedMuteStore()
        defer { try? FileManager.default.removeItem(at: directory) }

        var delivered: [String] = []
        let mutedNotices = LockedCounter()
        let currentBundleID = LockedBundleID("com.example.MutedApp")
        muteStore.mute("com.example.MutedApp")

        let controller = VoiceDictationController.makeForTesting(
            muteStore: muteStore,
            targetBundleIdentifierOverride: { _ in currentBundleID.get() },
            onShowMutedAppNotice: { _ in mutedNotices.increment() },
            onPerformAITextDelivery: { text, _, _ in delivered.append(text) }
        )

        // Denylist: muted app blocked, unmuted app allowed.
        controller.deliverAIText("blocked", to: nil)
        XCTAssertTrue(delivered.isEmpty)
        XCTAssertEqual(mutedNotices.value, 1)

        currentBundleID.set("com.example.AllowedApp")
        controller.deliverAIText("allowed", to: nil)
        XCTAssertEqual(delivered, ["allowed"])
        XCTAssertEqual(mutedNotices.value, 1)

        // Allowlist: unlisted, nil, and empty bundle IDs blocked; listed app allowed.
        muteStore.setMode(.allowlist)
        muteStore.unmute("com.example.AllowedApp")

        for blocked in [Optional("com.example.Other"), nil, Optional("")] {
            currentBundleID.set(blocked)
            controller.deliverAIText("should not inject", to: nil)
        }
        XCTAssertEqual(delivered, ["allowed"])
        XCTAssertEqual(mutedNotices.value, 4)

        currentBundleID.set("com.example.AllowedApp")
        controller.deliverAIText("allowlisted", to: nil)
        XCTAssertEqual(delivered, ["allowed", "allowlisted"])
        XCTAssertEqual(mutedNotices.value, 4)

        // Mid-session mute change blocks subsequent delivery to the previously allowed app.
        muteStore.mute("com.example.AllowedApp")
        controller.deliverAIText("after mute", to: nil)
        XCTAssertEqual(delivered, ["allowed", "allowlisted"])
        XCTAssertEqual(mutedNotices.value, 5)
    }

    // MARK: - Spoken AI router delegation & undo stashing

    @MainActor
    func testSpokenAIRoutesThroughRouterAndStashesUndoOnDelivery() {
        AIUndoStore.clear()
        defer { AIUndoStore.clear() }

        let backend = SpokenAIMockBackend { input in
            "Rewritten: \(input)"
        }
        let router = AITransformRouter(
            appleBackend: nil,
            embeddedBackend: nil,
            localBackend: backend,
            providerModeProvider: { .localLLM },
            isEnabledProvider: { true }
        )

        let deliveredExp = expectation(description: "spoken AI text delivered")
        var deliveredTexts: [String] = []
        let hudProbe = LockedHUDProbe()

        let controller = VoiceDictationController.makeForTesting(
            aiTransformRouter: router,
            sourceBundleIDOverride: "com.apple.Notes",
            onUpdateVoiceAIHUD: { state in
                hudProbe.record(state)
            },
            onDeliverAITextGate: { _, operation in
                operation { true }
            },
            onInjectAIText: { text, _ in
                deliveredTexts.append(text)
                deliveredExp.fulfill()
            }
        )

        let command = VoiceAICommand(
            kind: .rewrite,
            triggerPhrase: "rewrite this",
            target: .spoken("hello world")
        )
        controller.runAITransformForTesting(command, input: "hello world")

        wait(for: [deliveredExp], timeout: 2.0)
        XCTAssertEqual(backend.recordedInputs(), ["hello world"])
        XCTAssertEqual(deliveredTexts, ["Rewritten: hello world"])
        XCTAssertTrue(hudProbe.states.contains(.success(text: "Rewritten: hello world")))

        let entry = AIUndoStore.peekEntry()?.entry
        guard case .externalApp(let originalText, let transformedText, _) = entry else {
            XCTFail("Expected externalApp AIUndoStore entry after spoken AI delivery")
            return
        }
        XCTAssertEqual(originalText, "hello world")
        XCTAssertEqual(transformedText, "Rewritten: hello world")
    }

    @MainActor
    func testSpokenAIBlockedByAppPolicySurfacesErrorAndRestoresWithoutStashingUndo() throws {
        AIUndoStore.clear()
        defer { AIUndoStore.clear() }

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("VoiceDictationBlockAI-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let rules = AppRuleStore(fileURL: dir.appendingPathComponent(LibraryPackage.appRulesFileName))
        rules.setRule(AppRule(aiEgressPolicy: .blockAI), for: "com.example.blocked")

        let backend = SpokenAIMockBackend { input in
            "Should never run: \(input)"
        }
        let router = AITransformRouter(
            appleBackend: nil,
            embeddedBackend: nil,
            localBackend: backend,
            providerModeProvider: { .localLLM },
            isEnabledProvider: { true },
            appRuleStore: rules
        )

        let restoredExp = expectation(description: "rollback text restored on policy block")
        var restoredTexts: [String] = []
        let hudProbe = LockedHUDProbe()

        let controller = VoiceDictationController.makeForTesting(
            aiTransformRouter: router,
            sourceBundleIDOverride: "com.example.blocked",
            onUpdateVoiceAIHUD: { state in
                hudProbe.record(state)
            },
            onDeliverAITextGate: { _, operation in
                operation { true }
            },
            onInjectAIText: { text, _ in
                restoredTexts.append(text)
                restoredExp.fulfill()
            }
        )

        let command = VoiceAICommand(
            kind: .proofread,
            triggerPhrase: "proofread that",
            target: .lastInsertion
        )
        controller.runAITransformForTesting(
            command,
            input: "my dictated sentence",
            restoringOnFailure: "my dictated sentence"
        )

        wait(for: [restoredExp], timeout: 2.0)
        XCTAssertTrue(backend.recordedInputs().isEmpty, "Blocked app must not reach any backend")
        XCTAssertEqual(restoredTexts, ["my dictated sentence"])
        XCTAssertNil(
            AIUndoStore.stashedOriginal(),
            "Failure rollback must not stash restored text in AIUndoStore"
        )

        let expectedMessage = VoiceDictationController.aiFailureMessage(
            .egressBlocked(.appPolicyBlocked),
            loc: .shared
        )
        let sawExpectedError = hudProbe.states.contains { state in
            if case .error(let message, _) = state {
                return message == expectedMessage
            }
            return false
        }
        XCTAssertTrue(sawExpectedError, "Expected localized appPolicyBlocked HUD error message")
    }

    /// Live typing has already put the utterance in the document. With AI switched off the
    /// command cannot run, so nothing may be erased.
    @MainActor
    func testSpokenAICommandLeavesTypedTextInPlaceWhenAIIsDisabled() async {
        setAIEnabledForTest(false)

        var edits: [VoiceReconciledEdit] = []
        let insertion = await makeTypedInsertion("rewrite: hello world") { edits.append($0) }
        let hudProbe = LockedHUDProbe()
        let controller = VoiceDictationController.makeForTesting(
            insertionService: insertion,
            onUpdateVoiceAIHUD: { hudProbe.record($0) }
        )

        let handled = await controller.interceptVoiceCommandForTesting("rewrite: hello world")

        XCTAssertTrue(handled)
        XCTAssertEqual(edits.count, 1, "Only the live write may reach the document")
        XCTAssertEqual(insertion.ownedText, "rewrite: hello world")
        XCTAssertEqual(
            hudProbe.states,
            [.error(message: LocalizationManager.shared.s("ai.alert.disabled.message"))]
        )
    }

    /// The payload of a spoken command was typed live and rolled back; a transform that is
    /// refused must put it back, just as it does for `.lastInsertion`.
    @MainActor
    func testRefusedSpokenPayloadIsRestoredAfterRollback() async throws {
        setAIEnabledForTest(true)

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("VoiceDictationRestore-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let rules = AppRuleStore(fileURL: dir.appendingPathComponent(LibraryPackage.appRulesFileName))
        rules.setRule(AppRule(aiEgressPolicy: .blockAI), for: "com.example.blocked")
        let router = AITransformRouter(
            appleBackend: nil,
            embeddedBackend: nil,
            localBackend: SpokenAIMockBackend { $0 },
            providerModeProvider: { .localLLM },
            isEnabledProvider: { true },
            appRuleStore: rules
        )

        var edits: [VoiceReconciledEdit] = []
        let insertion = await makeTypedInsertion("rewrite: hello world") { edits.append($0) }
        let restored = expectation(description: "erased text put back")
        var restoredTexts: [String] = []
        let controller = VoiceDictationController.makeForTesting(
            aiTransformRouter: router,
            sourceBundleIDOverride: "com.example.blocked",
            insertionService: insertion,
            onUpdateVoiceAIHUD: { _ in },
            onDeliverAITextGate: { _, operation in operation { true } },
            onInjectAIText: { text, _ in
                restoredTexts.append(text)
                restored.fulfill()
            }
        )

        let handled = await controller.interceptVoiceCommandForTesting("rewrite: hello world")
        await fulfillment(of: [restored], timeout: 2.0)

        XCTAssertTrue(handled)
        XCTAssertEqual(edits.last?.eraseCount, "rewrite: hello world".count)
        XCTAssertEqual(restoredTexts, ["rewrite: hello world"])
    }

    /// Sets the AI master switch for one test and puts the stored preference back afterwards.
    private func setAIEnabledForTest(_ enabled: Bool) {
        let defaults = UserDefaults.standard
        let previous = defaults.object(forKey: AIPreferences.enabledKey) as? Bool
        defaults.set(enabled, forKey: AIPreferences.enabledKey)
        addTeardownBlock {
            if let previous {
                UserDefaults.standard.set(previous, forKey: AIPreferences.enabledKey)
            } else {
                UserDefaults.standard.removeObject(forKey: AIPreferences.enabledKey)
            }
        }
    }

    /// An insertion service that has already live-typed `text`, recording every edit it submits.
    @MainActor
    private func makeTypedInsertion(
        _ text: String,
        onEdit: @escaping (VoiceReconciledEdit) -> Void
    ) async -> VoiceInsertionService {
        let insertion = VoiceInsertionService(submit: { edit, completion in
            onEdit(edit)
            completion(.succeeded)
        }, liveMode: .typeAsYouSpeak)
        insertion.beginSession()
        insertion.applyLiveSegment(SpeechSegment(segmentID: "phrase", text: text, finality: .final))
        // The service clears its in-flight write in a main-actor task; rollback declines before that.
        await Task { @MainActor in }.value
        return insertion
    }

    @MainActor
    func testRestoreDoesNotOverwriteExistingAIUndoStash() {
        AIUndoStore.clear()
        defer { AIUndoStore.clear() }

        AIUndoStore.stash("previous original", transformedText: "previous transformed")

        var injectedTexts: [String] = []
        let controller = VoiceDictationController.makeForTesting(
            onDeliverAITextGate: { _, operation in
                operation { true }
            },
            onInjectAIText: { text, _ in
                injectedTexts.append(text)
            }
        )

        controller.restoreForTesting("rolled back dictation")

        XCTAssertEqual(injectedTexts, ["rolled back dictation"])
        XCTAssertEqual(
            AIUndoStore.stashedOriginal(),
            "previous original",
            "restore(_:to:) must not overwrite the existing AIUndoStore slot"
        )
    }
}

private final class LockedHUDProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [VoiceHUDState] = []

    var states: [VoiceHUDState] {
        lock.withLock { recorded }
    }

    func record(_ state: VoiceHUDState) {
        lock.withLock { recorded.append(state) }
    }
}

private final class SpokenAIMockBackend: AITransformBackend, @unchecked Sendable {
    let backendID = "mock.spokenAI"
    private let lock = NSLock()
    private var inputs: [String] = []
    private let transformHandler: @Sendable (String) -> String

    init(transformHandler: @escaping @Sendable (String) -> String) {
        self.transformHandler = transformHandler
    }

    func availability() async -> AIModelAvailability { .available }

    func transform(
        kind _: AITransformKind,
        input: String,
        customInstructions _: String?
    ) async -> Result<String, AITransformError> {
        lock.withLock { inputs.append(input) }
        return .success(transformHandler(input))
    }

    func transformStreaming(
        kind _: AITransformKind,
        input: String,
        customInstructions _: String?,
        after _: AITransformDiscardHandle?,
        onPartial _: (@Sendable (String?) -> Void)?,
        completionQueue: DispatchQueue,
        completion: @escaping @Sendable (Result<String, AITransformError>) -> Void
    ) -> AITransformDiscardHandle {
        lock.withLock { inputs.append(input) }
        let once = AITransformOnceCompletion(queue: completionQueue, handler: completion)
        once.complete(.success(transformHandler(input)))
        return AITransformDiscardHandle(once: once)
    }

    func recordedInputs() -> [String] {
        lock.withLock { inputs }
    }
}
