import AppKit
import XCTest
import ExpanderEngine
import SourceTreeTestSupport
@testable import DevTypeAppCore

private final class AppTestSpeechBackend: SpeechSynthesizingBackend, @unchecked Sendable {
    struct SpokenCall: Equatable, Sendable {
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
    private var spokenCallsStorage: [SpokenCall] = []

    var speakCount: Int { lock.withLock { speakCountStorage } }
    var stopCount: Int { lock.withLock { stopCountStorage } }
    var spokenCalls: [SpokenCall] { lock.withLock { spokenCallsStorage } }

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
        lock.withLock {
            speakCountStorage += 1
            spokenCallsStorage.append(SpokenCall(
                text: text,
                voiceIdentifier: voiceIdentifier,
                rate: rate,
                pitchMultiplier: pitchMultiplier,
                volume: volume
            ))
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

    func testSpeechPlaybackControllerDelegatesToVoiceSpeechControllerWithPreferencesAndAdmissionGate() async {
        _ = NSApplication.shared
        VoicePreferences.resetAllForTesting()
        defer { VoicePreferences.resetAllForTesting() }

        VoicePreferences.speechVoiceIdentifier = "com.apple.voice.compact.en-US.Samantha"
        VoicePreferences.speechRate = 0.68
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

        let voiceController = VoiceSpeechController(
            coordinator: coordinator,
            hudProvider: { hud }
        )
        let playbackController = SpeechPlaybackController(voiceSpeechController: voiceController)

        var observedOnMain: [(Bool, Bool)] = []
        let token = playbackController.addStateObserver { speaking in
            observedOnMain.append((speaking, Thread.isMainThread))
        }
        defer { playbackController.removeStateObserver(token) }

        playbackController.speak("Speak with saved preferences")
        for _ in 0..<20 {
            if !backend.spokenCalls.isEmpty { break }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        XCTAssertTrue(playbackController.isSpeaking)
        XCTAssertEqual(backend.spokenCalls.count, 1)
        XCTAssertEqual(backend.spokenCalls.first?.voiceIdentifier, "com.apple.voice.compact.en-US.Samantha")
        XCTAssertEqual(backend.spokenCalls.first?.rate ?? 0, 0.68, accuracy: 0.001)
        XCTAssertEqual(backend.spokenCalls.first?.pitchMultiplier ?? 0, 1.25, accuracy: 0.001)
        XCTAssertEqual(backend.spokenCalls.first?.volume ?? 0, 0.75, accuracy: 0.001)
        XCTAssertTrue(observedOnMain.contains(where: { $0.0 && $0.1 }))

        playbackController.stop()
        for _ in 0..<20 {
            if backend.stopCount > 0 { break }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        XCTAssertFalse(playbackController.isSpeaking)
        XCTAssertEqual(backend.stopCount, 1)
        XCTAssertTrue(observedOnMain.contains(where: { !$0.0 && $0.1 }))
    }

    func testPreferencesPreviewOnSharedCoordinatorDoesNotCorruptVoiceSpeechControllerHUD() async {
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

        let voiceController = VoiceSpeechController(
            coordinator: coordinator,
            hudProvider: { hud }
        )
        // Wire voiceController once by speaking and stopping.
        let initialTask = voiceController.speak("Live utterance")
        await initialTask.value
        await voiceController.stopForDictationHandoff()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertFalse(hud.isVisible)
        XCTAssertFalse(voiceController.isSpeaking)

        // Now run a Preferences preview on the same shared coordinator.
        let previewService = AVSpeechOutputService(
            coordinator: coordinator,
            voicesProvider: { backend.availableVoices() }
        )
        XCTAssertTrue(previewService.speak("Preferences sample phrase", configuration: .defaults))
        for _ in 0..<20 {
            if backend.spokenCalls.count >= 2 { break }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        XCTAssertFalse(voiceController.isSpeaking, "Preferences preview must not mark VoiceSpeechController active")
        XCTAssertFalse(hud.isVisible, "Preferences preview must not display VoiceHUDPanel")

        previewService.stop()
        for _ in 0..<20 {
            let state = await coordinator.currentState
            if state == .idle { break }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertFalse(previewService.isSpeaking)
    }

    func testLegacySpeechAdaptersContainNoDirectSynthesizersAndDictationHandoffCoversAllEntryPoints() throws {
        let playbackSource = try SourceTree.text("Sources/DevTypeAppCore/SpeechPlaybackController.swift")
        XCTAssertFalse(
            playbackSource.contains("NSSpeechSynthesizer"),
            "SpeechPlaybackController must not reference NSSpeechSynthesizer"
        )

        let outputSource = try SourceTree.text("Sources/ExpanderEngine/Voice/SpeechOutputService.swift")
        XCTAssertFalse(
            outputSource.contains("AVSpeechSynthesizer"),
            "AVSpeechOutputService must not instantiate AVSpeechSynthesizer directly"
        )

        let dictationSource = try SourceTree.text("Sources/DevTypeAppCore/VoiceDictationController.swift")
        let handoffCallCount = dictationSource.components(separatedBy: "performSpeechHandoff()").count - 1
        // Declaration + toggleDictation + startHoldDictation + startHandsFreeDictation
        XCTAssertGreaterThanOrEqual(
            handoffCallCount,
            4,
            "VoiceDictationController must invoke performSpeechHandoff() across toggle, hold, and hands-free entry points"
        )
    }
}
