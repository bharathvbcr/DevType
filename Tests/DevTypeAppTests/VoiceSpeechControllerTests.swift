import AppKit
import XCTest
import ExpanderEngine
@testable import DevTypeAppCore

private final class AppTestSpeechBackend: SpeechSynthesizingBackend, @unchecked Sendable {
    private let lock = UnfairLock()
    private var handler: (@Sendable (SessionGeneration, SpeechSynthesisDelegateEvent) -> Void)?
    private var speakCountStorage = 0
    private var stopCountStorage = 0
    private var spokenTextsStorage: [String] = []
    private let voicesStorage: [SynthesisVoiceCandidate]

    init(
        voices: [SynthesisVoiceCandidate] = [
            SynthesisVoiceCandidate(
                identifier: "com.apple.voice.compact.en-US.Samantha",
                name: "Samantha",
                language: "en-US"
            )
        ]
    ) {
        self.voicesStorage = voices
    }

    var speakCount: Int { lock.withLock { speakCountStorage } }
    var stopCount: Int { lock.withLock { stopCountStorage } }
    var spokenTexts: [String] { lock.withLock { spokenTextsStorage } }

    func setEventHandler(_ handler: (@Sendable (SessionGeneration, SpeechSynthesisDelegateEvent) -> Void)?) {
        lock.withLock { self.handler = handler }
    }

    func availableVoices() -> [SynthesisVoiceCandidate] {
        voicesStorage
    }

    func speak(
        text: String,
        voiceIdentifier: String,
        rate: Float,
        pitchMultiplier: Float,
        volume: Float,
        generation: SessionGeneration
    ) -> Bool {
        lock.withLock {
            speakCountStorage += 1
            spokenTextsStorage.append(text)
        }
        return true
    }

    func pause() -> Bool { true }
    func resume() -> Bool { true }

    @discardableResult
    func stopImmediately() -> Bool {
        lock.withLock { stopCountStorage += 1 }
        return true
    }

    func emit(_ event: SpeechSynthesisDelegateEvent, generation: SessionGeneration) {
        let cb = lock.withLock { handler }
        cb?(generation, event)
    }
}

@MainActor
final class VoiceSpeechControllerTests: XCTestCase {

    private func descendants(of view: NSView) -> [NSView] {
        var result: [NSView] = [view]
        for subview in view.subviews {
            result.append(contentsOf: descendants(of: subview))
        }
        return result
    }

    func testStartingDictationHandoffStopsActiveSpeechSynthesis() async {
        _ = NSApplication.shared
        let backend = AppTestSpeechBackend()
        let coordinator = SpeechSynthesisCoordinator(
            backend: backend,
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { false }),
            isEnabledProvider: { true },
            preferredLanguageProvider: { "en-US" }
        )
        let hud = VoiceHUDPanel()
        defer { hud.hide() }

        let speechController = VoiceSpeechController(
            coordinator: coordinator,
            hudProvider: { hud }
        )
        let dictationController = VoiceDictationController(speechHandoff: {
            await speechController.stopForDictationHandoff()
        })

        let speakTask = speechController.speak("Reading snippet aloud")
        await speakTask.value
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        XCTAssertTrue(speechController.isSpeaking)
        let activeState = await coordinator.currentState
        XCTAssertTrue(activeState.isActive)

        // Dictation handoff must stop active speech before opening the microphone.
        await dictationController.performSpeechHandoff()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        XCTAssertFalse(speechController.isSpeaking)
        let stoppedState = await coordinator.currentState
        XCTAssertEqual(stoppedState, .idle)
        XCTAssertEqual(backend.stopCount, 1)
        XCTAssertFalse(hud.isVisible, "HUD must dismiss cleanly after dictation handoff stops playback")
    }

    func testVoiceHUDPanelUpdatesWithSpeakingProgressAndDismissesOnCompletion() async {
        _ = NSApplication.shared
        let backend = AppTestSpeechBackend()
        let coordinator = SpeechSynthesisCoordinator(
            backend: backend,
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { false }),
            isEnabledProvider: { true },
            preferredLanguageProvider: { "en-US" }
        )
        let hud = VoiceHUDPanel()
        defer { hud.hide() }

        let speechController = VoiceSpeechController(
            coordinator: coordinator,
            hudProvider: { hud }
        )

        let text = "Hello offline speech"
        let speakTask = speechController.speak(text)
        await speakTask.value
        let gen = await coordinator.currentGeneration
        await coordinator.handleDelegateEvent(.willSpeak(utf16Location: 6, utf16Length: 7), generation: gen)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        XCTAssertTrue(hud.isVisible)
        let loc = LocalizationManager.shared
        XCTAssertEqual(hud.accessibilityLabel(), loc.s("voice.hud.status.speaking"))
        XCTAssertEqual(hud.accessibilityValue() as? String, text)

        let buttons = descendants(of: hud.contentView!).compactMap { $0 as? NSButton }
        let cancelBtn = buttons.first { $0.action == NSSelectorFromString("cancelRecording") }
        XCTAssertEqual(cancelBtn?.toolTip, loc.s("voice.hud.stopSpeaking"))

        // Completion dismisses the HUD cleanly.
        await coordinator.handleDelegateEvent(.didFinish, generation: gen)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        XCTAssertFalse(speechController.isSpeaking)
        XCTAssertFalse(hud.isVisible, "HUD must dismiss cleanly when speech playback completes")
    }

    func testVoiceHUDPanelCancelButtonStopsActiveSpeechAndDismisses() async throws {
        _ = NSApplication.shared
        let backend = AppTestSpeechBackend()
        let coordinator = SpeechSynthesisCoordinator(
            backend: backend,
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { false }),
            isEnabledProvider: { true },
            preferredLanguageProvider: { "en-US" }
        )
        let hud = VoiceHUDPanel()
        defer { hud.hide() }

        let speechController = VoiceSpeechController(
            coordinator: coordinator,
            hudProvider: { hud }
        )

        let speakTask = speechController.speak("Cancel me right away")
        await speakTask.value
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertTrue(hud.isVisible)

        let cancelBtn = try XCTUnwrap(
            descendants(of: try XCTUnwrap(hud.contentView))
                .compactMap { $0 as? NSButton }
                .first { $0.action == NSSelectorFromString("cancelRecording") }
        )
        cancelBtn.performClick(nil)
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))

        XCTAssertFalse(hud.isVisible)
        let state = await coordinator.currentState
        XCTAssertEqual(state, .idle)
        XCTAssertEqual(backend.stopCount, 1)
    }

    func testSecretSnippetRefusalShowsErrorNoticeWithoutInvokingSynthesizer() async {
        _ = NSApplication.shared
        let backend = AppTestSpeechBackend()
        let coordinator = SpeechSynthesisCoordinator(
            backend: backend,
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { false }),
            isEnabledProvider: { true },
            preferredLanguageProvider: { "en-US" }
        )
        let hud = VoiceHUDPanel()
        defer { hud.hide() }

        let speechController = VoiceSpeechController(
            coordinator: coordinator,
            hudProvider: { hud }
        )

        let secretSnippet = SnippetModel(
            title: "API Secret",
            triggerKeyword: ";sec",
            replacementText: "never-spoken",
            isSecret: true
        )
        let task = speechController.speak(snippet: secretSnippet)
        await task.value
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        XCTAssertEqual(backend.speakCount, 0)
        XCTAssertFalse(speechController.isSpeaking)
        XCTAssertEqual(
            hud.accessibilityValue() as? String,
            LocalizationManager.shared.s("voice.error.synthesisSecretRefused")
        )
    }

    func testSpeechPlaybackControllingConformanceNotifiesObserversOnMainThread() async {
        _ = NSApplication.shared
        let backend = AppTestSpeechBackend()
        let coordinator = SpeechSynthesisCoordinator(
            backend: backend,
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { false }),
            isEnabledProvider: { true },
            preferredLanguageProvider: { "en-US" }
        )
        let hud = VoiceHUDPanel()
        defer { hud.hide() }

        let speechController = VoiceSpeechController(
            coordinator: coordinator,
            hudProvider: { hud }
        )
        let playback: SpeechPlaybackControlling = speechController

        var observedStates: [Bool] = []
        var allOnMainThread = true
        let token = playback.addStateObserver { isSpeaking in
            allOnMainThread = allOnMainThread && Thread.isMainThread
            observedStates.append(isSpeaking)
        }

        playback.speak("Observe state transitions")
        RunLoop.main.run(until: Date().addingTimeInterval(0.08))

        XCTAssertTrue(playback.isSpeaking)
        XCTAssertEqual(observedStates, [true])
        XCTAssertTrue(allOnMainThread)

        let gen = await coordinator.currentGeneration
        await coordinator.handleDelegateEvent(.didFinish, generation: gen)
        RunLoop.main.run(until: Date().addingTimeInterval(0.08))

        XCTAssertFalse(playback.isSpeaking)
        XCTAssertEqual(observedStates, [true, false])
        XCTAssertTrue(allOnMainThread)

        playback.removeStateObserver(token)
        let speakTask = speechController.speak("After observer removal")
        await speakTask.value
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(observedStates, [true, false])
    }

    func testPreferencesPreviewStopsActiveTriggerSpeechWithoutShowingHUDAndYieldsToDictation() async throws {
        _ = NSApplication.shared
        VoicePreferences.resetAllForTesting()
        defer { VoicePreferences.resetAllForTesting() }
        let backend = AppTestSpeechBackend(voices: [
            SynthesisVoiceCandidate(
                identifier: "com.apple.voice.compact.ja-JP.Kyoko",
                name: "Kyoko",
                language: "ja-JP"
            ),
            SynthesisVoiceCandidate(
                identifier: "com.thirdparty.voice.CloudVoice",
                name: "CloudVoice",
                language: "en-US",
                isThirdPartyAudioUnitExtension: true
            ),
            SynthesisVoiceCandidate(
                identifier: "com.apple.voice.compact.en-US.Samantha",
                name: "Samantha",
                language: "en-US"
            )
        ])
        let coordinator = SpeechSynthesisCoordinator(
            backend: backend,
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { false }),
            isEnabledProvider: { true },
            preferredLanguageProvider: { "en-US" }
        )
        let hud = VoiceHUDPanel()
        defer { hud.hide() }

        let speechController = VoiceSpeechController(
            coordinator: coordinator,
            hudProvider: { hud }
        )
        let previewService = VoiceSpeechPreviewService(
            controller: speechController,
            coordinator: coordinator
        )

        // Voice enumeration enforces OnDeviceVoiceFilter and deterministic alphabetical order.
        let listedVoices = previewService.availableVoices()
        XCTAssertEqual(
            listedVoices.map(\.identifier),
            [
                "com.apple.voice.compact.ja-JP.Kyoko",
                "com.apple.voice.compact.en-US.Samantha"
            ]
        )

        let prefsVC = VoicePreferencesViewController(speechSynthesizer: previewService)
        _ = prefsVC.view
        prefsVC.reload()
        let previewButton = try XCTUnwrap(prefsVC.voiceSpeechPreviewButton)
        let loc = LocalizationManager.shared

        // Start trigger speech first (shows HUD).
        let triggerTask = speechController.speak("Active selection speech")
        await triggerTask.value
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertTrue(speechController.isSpeaking)
        XCTAssertTrue(hud.isVisible)
        XCTAssertFalse(previewService.isSpeaking)
        XCTAssertEqual(previewButton.title, loc.s("prefs.voice.speech.preview"))

        // Clicking Preview stops trigger speech and plays the sample without showing VoiceHUDPanel.
        prefsVC.voiceSpeechPreviewButtonTapped()
        RunLoop.main.run(until: Date().addingTimeInterval(0.08))

        XCTAssertEqual(backend.stopCount, 1, "Preview must stop active trigger playback first")
        XCTAssertEqual(backend.speakCount, 2)
        XCTAssertEqual(backend.spokenTexts.last, loc.s("prefs.voice.speech.samplePhrase"))
        XCTAssertTrue(previewService.isSpeaking)
        XCTAssertTrue(speechController.isSpeaking)
        XCTAssertFalse(hud.isVisible, "VoiceHUDPanel must not appear over Preferences during preview")
        XCTAssertEqual(previewButton.title, loc.s("prefs.voice.speech.stopPreview"))

        // Dictation handoff stops the active Preferences preview and resets the Preview button.
        let dictationController = VoiceDictationController(speechHandoff: {
            await speechController.stopForDictationHandoff()
        })
        await dictationController.performSpeechHandoff()
        RunLoop.main.run(until: Date().addingTimeInterval(0.08))

        XCTAssertFalse(speechController.isSpeaking)
        XCTAssertFalse(previewService.isSpeaking)
        XCTAssertFalse(hud.isVisible)
        XCTAssertEqual(previewButton.title, loc.s("prefs.voice.speech.preview"))
    }

    func testPreviewStopDoesNotInterruptUnrelatedTriggerPlayback() async {
        _ = NSApplication.shared
        let backend = AppTestSpeechBackend()
        let coordinator = SpeechSynthesisCoordinator(
            backend: backend,
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { false }),
            isEnabledProvider: { true },
            preferredLanguageProvider: { "en-US" }
        )
        let hud = VoiceHUDPanel()
        defer { hud.hide() }

        let speechController = VoiceSpeechController(
            coordinator: coordinator,
            hudProvider: { hud }
        )
        let previewService = VoiceSpeechPreviewService(
            controller: speechController,
            coordinator: coordinator
        )

        let triggerTask = speechController.speak("Background selection speech")
        await triggerTask.value
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertTrue(speechController.isSpeaking)

        // Closing Preferences or switching tabs when no preview is active must not stop trigger speech.
        previewService.stop()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        XCTAssertTrue(speechController.isSpeaking)
        XCTAssertEqual(backend.stopCount, 0)
    }
}
