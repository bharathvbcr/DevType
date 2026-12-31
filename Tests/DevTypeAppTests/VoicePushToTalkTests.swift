import AppKit
import Carbon.HIToolbox
import XCTest
import ExpanderEngine
@testable import DevTypeAppCore

private final class PostConsentProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var _events: [(attempt: VoiceDictationLifecycle.Attempt, mode: DictationMode, engine: TranscriptionEngine)] = []

    var events: [(attempt: VoiceDictationLifecycle.Attempt, mode: DictationMode, engine: TranscriptionEngine)] {
        lock.lock()
        defer { lock.unlock() }
        return _events
    }

    func record(attempt: VoiceDictationLifecycle.Attempt, mode: DictationMode, engine: TranscriptionEngine) {
        lock.lock()
        _events.append((attempt, mode, engine))
        lock.unlock()
    }
}

@MainActor
final class VoicePushToTalkTests: XCTestCase {

    /// Spins the main run loop until `condition` holds (bounded), so work the start path hops
    /// onto after `performSpeechHandoff()` can land.
    private func waitForPreflight(timeout: TimeInterval = 5, _ condition: () -> Bool) {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        XCTAssertTrue(condition(), "dictation preflight did not start within \(timeout)s")
    }

    override func tearDown() {
        super.tearDown()
        HotkeyPreferences.resetVoiceShortcut()
        HotkeyPreferences.resetInlineSearchShortcut()
        VoicePreferences.resetAllForTesting()
    }

    func testModifierOnlyShortcutCodableAndDisplay() throws {
        let shortcut = DevTypeShortcut.modifierOnly(.rightOption)
        XCTAssertTrue(shortcut.isModifierOnly)
        XCTAssertTrue(shortcut.isValidForVoice)
        XCTAssertFalse(shortcut.hasModifier, "Modifier-only bindings must have zero Carbon modifier flags")
        XCTAssertEqual(shortcut.displayString, "Right ⌥")
        XCTAssertEqual(shortcut.menuKeyEquivalent, "")
        XCTAssertEqual(shortcut.menuModifierFlags, [])

        let data = try JSONEncoder().encode(shortcut)
        let decoded = try JSONDecoder().decode(DevTypeShortcut.self, from: data)
        XCTAssertEqual(decoded, shortcut)
        XCTAssertEqual(decoded.modifierOnly, .rightOption)
    }

    func testLegacyCarbonShortcutDecodesWithoutModifierOnlyField() throws {
        let json = #"{"keyCode":2,"carbonModifiers":6400}"#
        let decoded = try JSONDecoder().decode(DevTypeShortcut.self, from: Data(json.utf8))
        XCTAssertNil(decoded.modifierOnly)
        XCTAssertFalse(decoded.isModifierOnly)
        XCTAssertTrue(decoded.hasModifier)
        XCTAssertTrue(decoded.isValidForVoice)
    }

    func testHotkeyPreferencesAllowsModifierOnlyForVoiceOnly() {
        let fnShortcut = DevTypeShortcut.modifierOnly(.fn)
        HotkeyPreferences.voiceShortcut = fnShortcut
        XCTAssertEqual(HotkeyPreferences.voiceShortcut, fnShortcut)

        // Non-voice shortcuts still ignore modifier-only bindings.
        let originalInline = HotkeyPreferences.inlineSearchShortcut
        HotkeyPreferences.inlineSearchShortcut = fnShortcut
        XCTAssertEqual(HotkeyPreferences.inlineSearchShortcut, originalInline)
    }

    func testVoiceDictationLifecycleBeginIfIdle() {
        var lifecycle = VoiceDictationLifecycle()
        XCTAssertEqual(lifecycle.beginIfIdle(), 1)
        XCTAssertNil(lifecycle.beginIfIdle())
        XCTAssertEqual(lifecycle.requestStop(), .cancelPreparation(attempt: 1))
        XCTAssertEqual(lifecycle.beginIfIdle(), 2)
        _ = lifecycle.beginCoordinatorStart(attempt: 2)
        lifecycle.coordinatorDidStart(attempt: 2)
        XCTAssertEqual(lifecycle.requestStop(), .stop(attempt: 2))
        lifecycle.finish(attempt: 2)
        XCTAssertEqual(lifecycle.beginIfIdle(), 3)
    }

    func testVoiceHUDPanelModeBadgeLockButtonEscHintAndCancelSize() {
        _ = NSApplication.shared
        var isEscapeTapAvailable = true
        let hud = VoiceHUDPanel(
            clipboardWriter: { _ in true },
            isEscapeTapAvailableProvider: { isEscapeTapAvailable }
        )
        defer { hud.hide() }

        XCTAssertFalse(hud.canBecomeKey, "VoiceHUDPanel must remain non-activating")
        XCTAssertFalse(hud.canBecomeMain, "VoiceHUDPanel must remain non-activating")

        // Hold capture shows mode badge, Lock button, and Esc hint.
        hud.updateState(.listening(modelName: "Apple Speech", mode: .hold))
        XCTAssertEqual(hud.currentDictationMode, .hold)
        XCTAssertEqual(hud.currentModelNameForTesting, "Apple Speech")
        XCTAssertFalse(hud.modeBadgeViewForTesting.isHidden)
        XCTAssertFalse(hud.lockButtonForTesting.isHidden)
        XCTAssertFalse(hud.escHintBadgeForTesting.isHidden)
        XCTAssertTrue(hud.voiceNameLabelForTesting.isHidden)
        XCTAssertEqual(hud.lockButtonForTesting.accessibilityRole(), .button)

        // Locking into Hands-Free hides Lock button while keeping mode badge and Esc hint.
        hud.updateDictationMode(.handsFree)
        XCTAssertEqual(hud.currentDictationMode, .handsFree)
        XCTAssertFalse(hud.modeBadgeViewForTesting.isHidden)
        XCTAssertTrue(hud.lockButtonForTesting.isHidden)
        XCTAssertFalse(hud.escHintBadgeForTesting.isHidden)

        // Transcribing hides mode badge and Lock button, keeps Esc hint.
        hud.updateState(.transcribing(modelName: "Apple Speech"))
        XCTAssertTrue(hud.modeBadgeViewForTesting.isHidden)
        XCTAssertTrue(hud.lockButtonForTesting.isHidden)
        XCTAssertFalse(hud.escHintBadgeForTesting.isHidden)
        XCTAssertTrue(hud.voiceNameLabelForTesting.isHidden)

        // Speaking hides mode badge and Lock button, shows voiceNameLabel without mutating
        // currentModelName or stateLabel, and shows Esc hint when the event tap is running.
        hud.updateState(.speaking(
            text: "Hello offline speech",
            progress: SpeechSynthesisProgress(),
            voiceName: "Samantha"
        ))
        XCTAssertTrue(hud.modeBadgeViewForTesting.isHidden)
        XCTAssertTrue(hud.lockButtonForTesting.isHidden)
        XCTAssertFalse(hud.escHintBadgeForTesting.isHidden)
        XCTAssertFalse(hud.voiceNameLabelForTesting.isHidden)
        XCTAssertEqual(hud.voiceNameLabelForTesting.stringValue, "Samantha")
        XCTAssertEqual(hud.currentModelNameForTesting, "Apple Speech")
        XCTAssertEqual(hud.stateLabelForTesting.stringValue, LocalizationManager.shared.s("voice.hud.status.speaking"))

        // Speaking with unavailable Escape tap hides Esc hint while unfocused.
        isEscapeTapAvailable = false
        hud.updateState(.speaking(
            text: "Hello offline speech",
            progress: SpeechSynthesisProgress(),
            voiceName: ""
        ))
        XCTAssertTrue(hud.escHintBadgeForTesting.isHidden)
        XCTAssertTrue(hud.voiceNameLabelForTesting.isHidden)

        // Terminal state hides mode badge, Lock button, voiceNameLabel, and Esc hint.
        hud.updateState(.success(text: "Hello"))
        XCTAssertTrue(hud.modeBadgeViewForTesting.isHidden)
        XCTAssertTrue(hud.lockButtonForTesting.isHidden)
        XCTAssertTrue(hud.voiceNameLabelForTesting.isHidden)
        XCTAssertTrue(hud.escHintBadgeForTesting.isHidden)

        // Cancel button is 22x22pt.
        let cancelSize = hud.cancelButtonForTesting.fittingSize
        XCTAssertGreaterThanOrEqual(cancelSize.width, 22)
        XCTAssertGreaterThanOrEqual(cancelSize.height, 22)
    }

    func testGeminiHoldReleaseDuringCloudConsentPromotesToHandsFreeAndStartsOnConfirm() {
        VoicePreferences.transcriptionEngine = .gemini
        VoicePreferences.hasCloudAudioConsent = false
        defer {
            DevTypeAlert.presenterOverride = nil
            EventTapEngine.shared.setVoiceSessionActive(false)
        }

        var capturedHandler: ((Int) -> Void)?
        DevTypeAlert.presenterOverride = { _, _, _, _, _, handler in
            capturedHandler = handler
        }

        let probe = PostConsentProbe()
        let controller = VoiceDictationController.makeForTesting(
            onCloseRecoveryPopover: {},
            onContinuePostConsent: { attempt, mode, engine in
                probe.record(attempt: attempt, mode: mode, engine: engine)
            }
        )

        controller.startHoldDictation()
        // Preflight runs after the awaited speech handoff (main's #150 ordering), so the
        // consent prompt appears asynchronously.
        waitForPreflight { capturedHandler != nil }
        XCTAssertEqual(controller.lifecyclePhaseForTesting, .awaitingPreflight(attempt: 1, holdReleased: false))
        XCTAssertEqual(controller.activeDictationModeForTesting, .hold)
        XCTAssertTrue(EventTapEngine.shared.isVoiceSessionActive)
        XCTAssertNotNil(capturedHandler)

        // Releasing the held key while the consent prompt is open must NOT cancel the attempt.
        controller.releaseHoldDictation()
        XCTAssertEqual(controller.lifecyclePhaseForTesting, .awaitingPreflight(attempt: 1, holdReleased: true))
        XCTAssertTrue(EventTapEngine.shared.isVoiceSessionActive)
        XCTAssertFalse(VoicePreferences.hasCloudAudioConsent)

        // Clicking Allow & Start persists consent, promotes to hands-free, and continues preflight.
        capturedHandler?(0)

        XCTAssertTrue(VoicePreferences.hasCloudAudioConsent)
        XCTAssertEqual(controller.activeDictationModeForTesting, .handsFree)
        XCTAssertEqual(controller.lifecyclePhaseForTesting, .preparing(attempt: 1))
        let recorded = probe.events
        XCTAssertEqual(recorded.count, 1)
        XCTAssertEqual(recorded.first?.attempt, 1)
        XCTAssertEqual(recorded.first?.mode, .handsFree)
        XCTAssertEqual(recorded.first?.engine, .gemini)
    }

    func testGeminiCloudConsentCancelResetsLifecycleAndClearsTapFlag() {
        VoicePreferences.transcriptionEngine = .gemini
        VoicePreferences.hasCloudAudioConsent = false
        defer {
            DevTypeAlert.presenterOverride = nil
            EventTapEngine.shared.setVoiceSessionActive(false)
        }

        var capturedHandler: ((Int) -> Void)?
        DevTypeAlert.presenterOverride = { _, _, _, _, _, handler in
            capturedHandler = handler
        }

        let probe = PostConsentProbe()
        let controller = VoiceDictationController.makeForTesting(
            onCloseRecoveryPopover: {},
            onContinuePostConsent: { attempt, mode, engine in
                probe.record(attempt: attempt, mode: mode, engine: engine)
            }
        )

        controller.startHoldDictation()
        // Preflight runs after the awaited speech handoff (main's #150 ordering), so the
        // consent prompt appears asynchronously.
        waitForPreflight { capturedHandler != nil }
        controller.releaseHoldDictation()
        XCTAssertEqual(controller.lifecyclePhaseForTesting, .awaitingPreflight(attempt: 1, holdReleased: true))

        // Clicking Cancel aborts modal preflight without persisting consent.
        capturedHandler?(1)

        XCTAssertEqual(controller.lifecyclePhaseForTesting, .idle)
        XCTAssertFalse(EventTapEngine.shared.isVoiceSessionActive)
        XCTAssertFalse(VoicePreferences.hasCloudAudioConsent)
        XCTAssertTrue(probe.events.isEmpty)
    }

    func testEscapeDuringGeminiCloudConsentCancelsPreflightAndIgnoresLateConfirm() {
        VoicePreferences.transcriptionEngine = .gemini
        VoicePreferences.hasCloudAudioConsent = false
        defer {
            DevTypeAlert.presenterOverride = nil
            EventTapEngine.shared.setVoiceSessionActive(false)
        }

        var capturedHandler: ((Int) -> Void)?
        DevTypeAlert.presenterOverride = { _, _, _, _, _, handler in
            capturedHandler = handler
        }

        let probe = PostConsentProbe()
        let controller = VoiceDictationController.makeForTesting(
            onHideHUD: {},
            onCloseRecoveryPopover: {},
            onContinuePostConsent: { attempt, mode, engine in
                probe.record(attempt: attempt, mode: mode, engine: engine)
            }
        )

        controller.startHoldDictation()
        // Preflight runs after the awaited speech handoff (main's #150 ordering), so the
        // consent prompt appears asynchronously.
        waitForPreflight { capturedHandler != nil }
        XCTAssertEqual(controller.lifecyclePhaseForTesting, .awaitingPreflight(attempt: 1, holdReleased: false))

        XCTAssertTrue(controller.cancelActiveDictationIfNeeded())
        XCTAssertEqual(controller.lifecyclePhaseForTesting, .idle)
        XCTAssertFalse(EventTapEngine.shared.isVoiceSessionActive)

        // A stale confirm arriving after Escape cancellation must neither persist consent nor start capture.
        capturedHandler?(0)

        XCTAssertFalse(VoicePreferences.hasCloudAudioConsent)
        XCTAssertEqual(controller.lifecyclePhaseForTesting, .idle)
        XCTAssertTrue(probe.events.isEmpty)
    }

    func testLockInHandsFreeRespectsPreparingStartingAndFinishingPhases() {
        _ = NSApplication.shared
        defer {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            VoiceHUDPanel.shared.hide()
            EventTapEngine.shared.setVoiceSessionActive(false)
        }

        // During `.preparing`, `lockInHandsFree()` promotes `activeDictationMode` locally without
        // faulting, and a subsequent `.capturing(.hold)` phase callback must not regress it.
        let preparingController = VoiceDictationController.makeForTesting(
            onCloseRecoveryPopover: {},
            skipsHardwareDictationStartForTesting: true
        )
        preparingController.startHoldDictation()
        XCTAssertEqual(preparingController.lifecyclePhaseForTesting, .preparing(attempt: 1))
        XCTAssertEqual(preparingController.activeDictationModeForTesting, .hold)

        preparingController.lockInHandsFree()
        XCTAssertEqual(preparingController.lifecyclePhaseForTesting, .preparing(attempt: 1))
        XCTAssertEqual(preparingController.activeDictationModeForTesting, .handsFree)

        preparingController.handlePhaseForTesting(.capturing(mode: .hold), attempt: 1)
        XCTAssertEqual(
            preparingController.activeDictationModeForTesting,
            .handsFree,
            "A `.capturing(.hold)` phase update must not overwrite an already locked `.handsFree` mode."
        )

        // During `.starting`, `lockInHandsFree()` promotes `activeDictationMode` to `.handsFree`.
        let startingController = VoiceDictationController.makeForTesting(
            onCloseRecoveryPopover: {},
            skipsHardwareDictationStartForTesting: true
        )
        startingController.startHoldDictation()
        startingController.mutateLifecycleForTesting { lifecycle in
            _ = lifecycle.beginCoordinatorStart(attempt: 1)
        }
        XCTAssertEqual(startingController.lifecyclePhaseForTesting, .starting(attempt: 1))
        XCTAssertEqual(startingController.activeDictationModeForTesting, .hold)

        startingController.lockInHandsFree()
        XCTAssertEqual(startingController.lifecyclePhaseForTesting, .starting(attempt: 1))
        XCTAssertEqual(startingController.activeDictationModeForTesting, .handsFree)

        // During `.finishing`, `lockInHandsFree()` must be ignored.
        let finishingController = VoiceDictationController.makeForTesting(
            onCloseRecoveryPopover: {},
            skipsHardwareDictationStartForTesting: true
        )
        finishingController.startHoldDictation()
        finishingController.mutateLifecycleForTesting { lifecycle in
            _ = lifecycle.beginCoordinatorStart(attempt: 1)
            _ = lifecycle.requestStop()
        }
        XCTAssertEqual(finishingController.lifecyclePhaseForTesting, .finishing(attempt: 1))
        XCTAssertEqual(finishingController.activeDictationModeForTesting, .hold)

        finishingController.lockInHandsFree()
        XCTAssertEqual(finishingController.lifecyclePhaseForTesting, .finishing(attempt: 1))
        XCTAssertEqual(
            finishingController.activeDictationModeForTesting,
            .hold,
            "Lock requests must be ignored while the session is finishing."
        )
    }
}
