import AppKit
import XCTest
import ExpanderEngine
@testable import DevTypeAppCore

private final class AppTestSpeechBackend: SpeechSynthesizingBackend, @unchecked Sendable {
    private let lock = UnfairLock()
    private var handler: (@Sendable (SessionGeneration, SpeechSynthesisDelegateEvent) -> Void)?
    private var speakCountStorage = 0
    private var stopCountStorage = 0

    var speakCount: Int { lock.withLock { speakCountStorage } }
    var stopCount: Int { lock.withLock { stopCountStorage } }

    func setEventHandler(_ handler: (@Sendable (SessionGeneration, SpeechSynthesisDelegateEvent) -> Void)?) {
        lock.withLock { self.handler = handler }
    }

    func availableVoices() -> [SynthesisVoiceCandidate] {
        [
            SynthesisVoiceCandidate(
                identifier: "com.apple.voice.compact.en-US.Samantha",
                name: "Samantha",
                language: "en-US"
            )
        ]
    }

    func speak(
        text: String,
        voiceIdentifier: String,
        rate: Float,
        pitchMultiplier: Float,
        volume: Float,
        generation: SessionGeneration
    ) -> Bool {
        lock.withLock { speakCountStorage += 1 }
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

private final class WeakDictationControllerBox: @unchecked Sendable {
    weak var controller: VoiceDictationController?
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

    func testSpeechPlaybackControllingObserversReceiveMainThreadStateTransitions() async {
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

        playback.speak("Speak through protocol conformance")
        RunLoop.main.run(until: Date().addingTimeInterval(0.08))
        XCTAssertTrue(playback.isSpeaking)
        XCTAssertEqual(observedStates, [true])

        let gen = await coordinator.currentGeneration
        await coordinator.handleDelegateEvent(.didFinish, generation: gen)
        RunLoop.main.run(until: Date().addingTimeInterval(0.08))

        XCTAssertFalse(playback.isSpeaking)
        XCTAssertEqual(observedStates, [true, false])
        XCTAssertTrue(allOnMainThread)

        playback.removeStateObserver(token)
        playback.speak("After removing observer")
        RunLoop.main.run(until: Date().addingTimeInterval(0.08))
        XCTAssertEqual(observedStates, [true, false])

        await speechController.stopForDictationHandoff()
    }

    func testPreviewSynthesizerSuppressesHUDAndStopsActiveLiveSpeech() async {
        _ = NSApplication.shared
        let appleVoice = SynthesisVoiceCandidate(
            identifier: "com.apple.voice.compact.en-US.Samantha",
            name: "Samantha",
            language: "en-US"
        )
        let thirdPartyVoice = SynthesisVoiceCandidate(
            identifier: "com.thirdparty.voice.Remote",
            name: "Remote",
            language: "en-US",
            isThirdPartyAudioUnitExtension: true
        )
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

        let liveTask = speechController.speak("Live speech showing HUD")
        await liveTask.value
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertTrue(hud.isVisible)

        let preview = speechController.makePreviewSynthesizer(
            availableVoicesProvider: { [appleVoice, thirdPartyVoice] }
        )
        XCTAssertEqual(preview.availableVoices().map(\.identifier), [appleVoice.identifier])

        let started = preview.speak(
            "Preferences preview sample",
            configuration: SpeechOutputConfiguration(voiceIdentifier: appleVoice.identifier)
        )
        XCTAssertTrue(started)
        RunLoop.main.run(until: Date().addingTimeInterval(0.08))

        XCTAssertFalse(hud.isVisible, "Preferences preview must suppress VoiceHUDPanel and hide any prior live HUD")
        XCTAssertEqual(backend.stopCount, 1, "Preview must stop active live speech on the shared coordinator")
        XCTAssertEqual(backend.speakCount, 2)

        preview.stop()
        RunLoop.main.run(until: Date().addingTimeInterval(0.08))
        XCTAssertFalse(preview.isSpeaking)
        let state = await coordinator.currentState
        XCTAssertEqual(state, .idle)
    }

    func testHoldAndHandsFreeDictationInvokeSpeechHandoff() async {
        _ = NSApplication.shared
        defer { EventTapEngine.shared.setVoiceSessionActive(false) }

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

        // Hold dictation trigger must stop active speech via handoff.
        let holdBox = WeakDictationControllerBox()
        let holdExpectation = expectation(description: "hold dictation runs speech handoff")
        let holdDictation = VoiceDictationController(speechHandoff: {
            await speechController.stopForDictationHandoff()
            holdBox.controller?.cancelDictation()
            holdExpectation.fulfill()
        })
        holdBox.controller = holdDictation

        let firstSpeak = speechController.speak("Speaking before hold dictation")
        await firstSpeak.value
        XCTAssertTrue(speechController.isSpeaking)

        holdDictation.startHoldDictation()
        await fulfillment(of: [holdExpectation], timeout: 2.0)
        XCTAssertFalse(speechController.isSpeaking)
        let holdState = await coordinator.currentState
        XCTAssertEqual(holdState, .idle)

        // Hands-free dictation trigger must stop active speech via handoff.
        let handsFreeBox = WeakDictationControllerBox()
        let handsFreeExpectation = expectation(description: "hands-free dictation runs speech handoff")
        let handsFreeDictation = VoiceDictationController(speechHandoff: {
            await speechController.stopForDictationHandoff()
            handsFreeBox.controller?.cancelDictation()
            handsFreeExpectation.fulfill()
        })
        handsFreeBox.controller = handsFreeDictation

        let secondSpeak = speechController.speak("Speaking before hands-free dictation")
        await secondSpeak.value
        XCTAssertTrue(speechController.isSpeaking)

        handsFreeDictation.startHandsFreeDictation()
        await fulfillment(of: [handsFreeExpectation], timeout: 2.0)
        XCTAssertFalse(speechController.isSpeaking)
        let handsFreeState = await coordinator.currentState
        XCTAssertEqual(handsFreeState, .idle)
    }
}
