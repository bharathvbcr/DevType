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

    func testOversizedInputRefusalShowsHUDNoticeAndNotifiesObserversWithoutInvokingSynthesizer() async {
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
        var observedStates: [Bool] = []
        let token = speechController.addStateObserver { observedStates.append($0) }
        defer { speechController.removeStateObserver(token) }

        let oversized = String(repeating: "a", count: SpeechSynthesisAdmissionGate.defaultMaximumUTF8Bytes + 1)
        let task = speechController.speak(oversized)
        await task.value
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        XCTAssertEqual(backend.speakCount, 0)
        XCTAssertFalse(speechController.isSpeaking)
        XCTAssertEqual(observedStates.last, false)
        XCTAssertEqual(
            hud.accessibilityValue() as? String,
            LocalizationManager.shared.s("voice.error.synthesisInputTooLarge")
        )
    }

    func testSecureInputRefusalShowsHUDNoticeAndNotifiesObserversWithoutInvokingSynthesizer() async {
        _ = NSApplication.shared
        let backend = AppTestSpeechBackend()
        let coordinator = SpeechSynthesisCoordinator(
            backend: backend,
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { true }),
            isEnabledProvider: { true },
            preferredLanguageProvider: { "en-US" }
        )
        let hud = VoiceHUDPanel()
        defer { hud.hide() }

        let speechController = VoiceSpeechController(
            coordinator: coordinator,
            hudProvider: { hud }
        )
        var observedStates: [Bool] = []
        let token = speechController.addStateObserver { observedStates.append($0) }
        defer { speechController.removeStateObserver(token) }

        let task = speechController.speak("Sensitive selection")
        await task.value
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        XCTAssertEqual(backend.speakCount, 0)
        XCTAssertFalse(speechController.isSpeaking)
        XCTAssertEqual(observedStates.last, false)
        XCTAssertEqual(
            hud.accessibilityValue() as? String,
            LocalizationManager.shared.s("voice.error.synthesisSecureInput")
        )
    }

    func testStateObserversReceiveStartCompletionAndDictationHandoffTransitions() async {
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
        var observedStates: [Bool] = []
        let token = speechController.addStateObserver { observedStates.append($0) }
        defer { speechController.removeStateObserver(token) }

        let firstTask = speechController.speak("First utterance")
        await firstTask.value
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(observedStates, [true])

        let firstGen = await coordinator.currentGeneration
        await coordinator.handleDelegateEvent(.didFinish, generation: firstGen)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(observedStates, [true, false])

        let secondTask = speechController.speak("Second utterance")
        await secondTask.value
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(observedStates, [true, false, true])

        await speechController.stopForDictationHandoff()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(observedStates, [true, false, true, false])
    }
}
