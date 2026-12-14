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

private final class AlertHandlerBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _handler: ((Int) -> Void)?

    var handler: ((Int) -> Void)? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _handler
        }
        set {
            lock.lock()
            _handler = newValue
            lock.unlock()
        }
    }
}

@MainActor
final class VoicePushToTalkTests: XCTestCase {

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
        let hud = VoiceHUDPanel(clipboardWriter: { _ in true })
        defer { hud.hide() }

        XCTAssertFalse(hud.canBecomeKey, "VoiceHUDPanel must remain non-activating")
        XCTAssertFalse(hud.canBecomeMain, "VoiceHUDPanel must remain non-activating")

        // Hold capture shows mode badge, Lock button, and Esc hint.
        hud.updateState(.listening(modelName: "Apple Speech", mode: .hold))
        XCTAssertEqual(hud.currentDictationMode, .hold)
        XCTAssertFalse(hud.modeBadgeViewForTesting.isHidden)
        XCTAssertFalse(hud.lockButtonForTesting.isHidden)
        XCTAssertFalse(hud.escHintBadgeForTesting.isHidden)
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

        // Speaking hides mode badge and Lock button, keeps Esc hint.
        hud.updateState(.speaking(
            text: "Hello offline speech",
            progress: SpeechSynthesisProgress(),
            voiceName: "Samantha"
        ))
        XCTAssertTrue(hud.modeBadgeViewForTesting.isHidden)
        XCTAssertTrue(hud.lockButtonForTesting.isHidden)
        XCTAssertFalse(hud.escHintBadgeForTesting.isHidden)

        // Terminal state hides mode badge, Lock button, and Esc hint.
        hud.updateState(.success(text: "Hello"))
        XCTAssertTrue(hud.modeBadgeViewForTesting.isHidden)
        XCTAssertTrue(hud.lockButtonForTesting.isHidden)
        XCTAssertTrue(hud.escHintBadgeForTesting.isHidden)

        // Cancel button is 22x22pt.
        let cancelSize = hud.cancelButtonForTesting.fittingSize
        XCTAssertGreaterThanOrEqual(cancelSize.width, 22)
        XCTAssertGreaterThanOrEqual(cancelSize.height, 22)
    }

    func testGeminiHoldReleaseDuringCloudConsentPromotesToHandsFreeAndStartsOnConfirm() async {
        VoicePreferences.transcriptionEngine = .gemini
        VoicePreferences.hasCloudAudioConsent = false
        defer {
            DevTypeAlert.presenterOverride = nil
            EventTapEngine.shared.setVoiceSessionActive(false)
        }

        let alertPresented = expectation(description: "cloud consent alert presented")
        let handlerBox = AlertHandlerBox()
        DevTypeAlert.presenterOverride = { _, _, _, _, _, handler in
            handlerBox.handler = handler
            alertPresented.fulfill()
        }

        let probe = PostConsentProbe()
        let controller = VoiceDictationController.makeForTesting(
            onCloseRecoveryPopover: {},
            onContinuePostConsent: { attempt, mode, engine in
                probe.record(attempt: attempt, mode: mode, engine: engine)
            }
        )

        controller.startHoldDictation()
        await fulfillment(of: [alertPresented], timeout: 2.0)
        XCTAssertEqual(controller.lifecyclePhaseForTesting, .awaitingPreflight(attempt: 1, holdReleased: false))
        XCTAssertEqual(controller.activeDictationModeForTesting, .hold)
        XCTAssertTrue(EventTapEngine.shared.isVoiceSessionActive)
        XCTAssertNotNil(handlerBox.handler)

        // Releasing the held key while the consent prompt is open must NOT cancel the attempt.
        controller.releaseHoldDictation()
        XCTAssertEqual(controller.lifecyclePhaseForTesting, .awaitingPreflight(attempt: 1, holdReleased: true))
        XCTAssertTrue(EventTapEngine.shared.isVoiceSessionActive)
        XCTAssertFalse(VoicePreferences.hasCloudAudioConsent)

        // Clicking Allow & Start persists consent, promotes to hands-free, and continues preflight.
        handlerBox.handler?(0)

        XCTAssertTrue(VoicePreferences.hasCloudAudioConsent)
        XCTAssertEqual(controller.activeDictationModeForTesting, .handsFree)
        XCTAssertEqual(controller.lifecyclePhaseForTesting, .preparing(attempt: 1))
        let recorded = probe.events
        XCTAssertEqual(recorded.count, 1)
        XCTAssertEqual(recorded.first?.attempt, 1)
        XCTAssertEqual(recorded.first?.mode, .handsFree)
        XCTAssertEqual(recorded.first?.engine, .gemini)
    }

    func testGeminiCloudConsentCancelResetsLifecycleAndClearsTapFlag() async {
        VoicePreferences.transcriptionEngine = .gemini
        VoicePreferences.hasCloudAudioConsent = false
        defer {
            DevTypeAlert.presenterOverride = nil
            EventTapEngine.shared.setVoiceSessionActive(false)
        }

        let alertPresented = expectation(description: "cloud consent alert presented")
        let handlerBox = AlertHandlerBox()
        DevTypeAlert.presenterOverride = { _, _, _, _, _, handler in
            handlerBox.handler = handler
            alertPresented.fulfill()
        }

        let probe = PostConsentProbe()
        let controller = VoiceDictationController.makeForTesting(
            onCloseRecoveryPopover: {},
            onContinuePostConsent: { attempt, mode, engine in
                probe.record(attempt: attempt, mode: mode, engine: engine)
            }
        )

        controller.startHoldDictation()
        await fulfillment(of: [alertPresented], timeout: 2.0)
        controller.releaseHoldDictation()
        XCTAssertEqual(controller.lifecyclePhaseForTesting, .awaitingPreflight(attempt: 1, holdReleased: true))

        // Clicking Cancel aborts modal preflight without persisting consent.
        handlerBox.handler?(1)

        XCTAssertEqual(controller.lifecyclePhaseForTesting, .idle)
        XCTAssertFalse(EventTapEngine.shared.isVoiceSessionActive)
        XCTAssertFalse(VoicePreferences.hasCloudAudioConsent)
        XCTAssertTrue(probe.events.isEmpty)
    }

    func testEscapeDuringGeminiCloudConsentCancelsPreflightAndIgnoresLateConfirm() async {
        VoicePreferences.transcriptionEngine = .gemini
        VoicePreferences.hasCloudAudioConsent = false
        defer {
            DevTypeAlert.presenterOverride = nil
            EventTapEngine.shared.setVoiceSessionActive(false)
        }

        let alertPresented = expectation(description: "cloud consent alert presented")
        let handlerBox = AlertHandlerBox()
        DevTypeAlert.presenterOverride = { _, _, _, _, _, handler in
            handlerBox.handler = handler
            alertPresented.fulfill()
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
        await fulfillment(of: [alertPresented], timeout: 2.0)
        XCTAssertEqual(controller.lifecyclePhaseForTesting, .awaitingPreflight(attempt: 1, holdReleased: false))

        XCTAssertTrue(controller.cancelActiveDictationIfNeeded())
        XCTAssertEqual(controller.lifecyclePhaseForTesting, .idle)
        XCTAssertFalse(EventTapEngine.shared.isVoiceSessionActive)

        // A stale confirm arriving after Escape cancellation must neither persist consent nor start capture.
        handlerBox.handler?(0)

        XCTAssertFalse(VoicePreferences.hasCloudAudioConsent)
        XCTAssertEqual(controller.lifecyclePhaseForTesting, .idle)
        XCTAssertTrue(probe.events.isEmpty)
    }
}
