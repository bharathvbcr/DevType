import AppKit
import XCTest
import ExpanderEngine
@testable import DevTypeAppCore

private final class AppTestSpeechBackend: SpeechSynthesizingBackend, @unchecked Sendable {
    struct SpokenRequest: Equatable {
        let text: String
        let voiceIdentifier: String
        let rate: Float
        let pitchMultiplier: Float
        let volume: Float
    }

    private let lock = UnfairLock()
    private var handler: (@Sendable (SessionGeneration, SpeechSynthesisDelegateEvent) -> Void)?
    private var speakCountStorage = 0
    private var stopCountStorage = 0
    private var lastRequestStorage: SpokenRequest?

    var speakCount: Int { lock.withLock { speakCountStorage } }
    var stopCount: Int { lock.withLock { stopCountStorage } }
    var lastRequest: SpokenRequest? { lock.withLock { lastRequestStorage } }

    func setEventHandler(_ handler: (@Sendable (SessionGeneration, SpeechSynthesisDelegateEvent) -> Void)?) {
        lock.withLock { self.handler = handler }
    }

    func availableVoices() -> [SynthesisVoiceCandidate] {
        [
            SynthesisVoiceCandidate(
                identifier: "com.apple.voice.compact.en-US.Samantha",
                name: "Samantha",
                language: "en-US"
            ),
            SynthesisVoiceCandidate(
                identifier: "com.apple.voice.compact.en-US.Alex",
                name: "Alex",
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
        lock.withLock {
            speakCountStorage += 1
            lastRequestStorage = SpokenRequest(
                text: text,
                voiceIdentifier: voiceIdentifier,
                rate: rate,
                pitchMultiplier: pitchMultiplier,
                volume: volume
            )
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

    func testSpeechPlaybackControllingNotifiesStateObserversOnMainThread() async {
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
        let controlling: SpeechPlaybackControlling = speechController

        var events: [(speaking: Bool, onMain: Bool)] = []
        let token = controlling.addStateObserver { speaking in
            events.append((speaking: speaking, onMain: Thread.isMainThread))
        }

        controlling.speak("Observe speech playback state")
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))

        XCTAssertTrue(controlling.isSpeaking)
        XCTAssertTrue(hud.isVisible)
        XCTAssertEqual(events.map(\.speaking), [true])
        XCTAssertTrue(events.allSatisfy(\.onMain))

        controlling.stop()
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))

        XCTAssertFalse(controlling.isSpeaking)
        XCTAssertFalse(hud.isVisible)
        XCTAssertEqual(events.map(\.speaking), [true, false])
        XCTAssertTrue(events.allSatisfy(\.onMain))

        // Removing the observer stops further callbacks.
        controlling.removeStateObserver(token)
        let countAfterRemoval = events.count
        controlling.speak("No observer notification expected")
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        controlling.stop()
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        XCTAssertEqual(events.count, countAfterRemoval)
    }

    func testSpeechPlaybackControllingAppliesSavedVoicePreferences() async throws {
        _ = NSApplication.shared
        let savedVoice = VoicePreferences.speechVoiceIdentifier
        let savedRate = UserDefaults.standard.object(forKey: VoicePreferences.speechRateKey)
        let savedPitch = UserDefaults.standard.object(forKey: VoicePreferences.speechPitchKey)
        let savedVolume = UserDefaults.standard.object(forKey: VoicePreferences.speechVolumeKey)
        defer {
            VoicePreferences.speechVoiceIdentifier = savedVoice
            if let savedRate {
                UserDefaults.standard.set(savedRate, forKey: VoicePreferences.speechRateKey)
            } else {
                UserDefaults.standard.removeObject(forKey: VoicePreferences.speechRateKey)
            }
            if let savedPitch {
                UserDefaults.standard.set(savedPitch, forKey: VoicePreferences.speechPitchKey)
            } else {
                UserDefaults.standard.removeObject(forKey: VoicePreferences.speechPitchKey)
            }
            if let savedVolume {
                UserDefaults.standard.set(savedVolume, forKey: VoicePreferences.speechVolumeKey)
            } else {
                UserDefaults.standard.removeObject(forKey: VoicePreferences.speechVolumeKey)
            }
        }

        VoicePreferences.speechVoiceIdentifier = "com.apple.voice.compact.en-US.Alex"
        VoicePreferences.speechRate = 0.62
        VoicePreferences.speechPitch = 1.25
        VoicePreferences.speechVolume = 0.75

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
        let controlling: SpeechPlaybackControlling = speechController

        controlling.speak("Respect saved preferences")
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))

        let request = try XCTUnwrap(backend.lastRequest)
        XCTAssertEqual(request.text, "Respect saved preferences")
        XCTAssertEqual(request.voiceIdentifier, "com.apple.voice.compact.en-US.Alex")
        XCTAssertEqual(request.rate, 0.62, accuracy: 0.001)
        XCTAssertEqual(request.pitchMultiplier, 1.25, accuracy: 0.001)
        XCTAssertEqual(request.volume, 0.75, accuracy: 0.001)

        controlling.stop()
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
    }

    func testSecureInputRefusalNotifiesObserversFalseAndShowsErrorNotice() async {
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
        var observed: [(speaking: Bool, onMain: Bool)] = []
        let token = speechController.addStateObserver { speaking in
            observed.append((speaking: speaking, onMain: Thread.isMainThread))
        }
        defer { speechController.removeStateObserver(token) }

        let task = speechController.speak("Sensitive password field")
        await task.value
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        XCTAssertEqual(backend.speakCount, 0)
        XCTAssertFalse(speechController.isSpeaking)
        XCTAssertEqual(observed.map(\.speaking), [false])
        XCTAssertTrue(observed.allSatisfy(\.onMain))
        XCTAssertEqual(
            hud.accessibilityValue() as? String,
            LocalizationManager.shared.s("voice.error.synthesisSecureInput")
        )
    }
}
