import AppKit
import CoreAudio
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

    // MARK: - SpeechPlaybackController Arbitration & Route Recovery

    private final class MockAppOutputDeviceInspector: OutputDeviceInspecting, @unchecked Sendable {
        private let lock = NSLock()
        private var route: AudioDeviceRoute
        private var onChange: (@Sendable (AudioDeviceRoute) -> Void)?

        init(route: AudioDeviceRoute) {
            self.route = route
        }

        func defaultOutputDevice() -> AudioObjectID? {
            lock.withLock { route.deviceID }
        }

        func transportType(of device: AudioObjectID) -> UInt32? {
            lock.withLock { route.deviceID == device ? route.transportType : nil }
        }

        func currentOutputRoute() -> AudioDeviceRoute {
            lock.withLock { route }
        }

        func startObservingDefaultOutputChanges(
            _ onChange: @escaping @Sendable (AudioDeviceRoute) -> Void
        ) {
            lock.withLock { self.onChange = onChange }
        }

        func stopObservingDefaultOutputChanges() {
            lock.withLock { self.onChange = nil }
        }

        func emitRouteChange(_ newRoute: AudioDeviceRoute) {
            let callback: (@Sendable (AudioDeviceRoute) -> Void)? = lock.withLock {
                route = newRoute
                return onChange
            }
            callback?(newRoute)
        }
    }

    private struct SilentAppCuePlayer: VoiceSoundCuePlaying {
        func play(_ cue: VoiceSoundCue) async {
            _ = cue
        }
    }

    private final class FakePlaybackSynthesizer: SpeechPlaybackSynthesizing {
        var isSpeaking = false
        var onDidFinish: ((Bool) -> Void)?
        private(set) var spokenTexts: [String] = []
        private(set) var stopCount = 0

        func startSpeaking(_ text: String) -> Bool {
            spokenTexts.append(text)
            isSpeaking = true
            return true
        }

        func stopSpeaking() {
            stopCount += 1
            let wasSpeaking = isSpeaking
            isSpeaking = false
            if wasSpeaking {
                onDidFinish?(false)
            }
        }

        func simulateFinish() {
            guard isSpeaking else { return }
            isSpeaking = false
            onDidFinish?(true)
        }
    }

    func testSpeechPlaybackControllerStopsOnDictationPreemptionAndRecoversOnRouteChange() async throws {
        let inspector = MockAppOutputDeviceInspector(
            route: AudioDeviceRoute(deviceID: 10, transportType: kAudioDeviceTransportTypeBuiltIn)
        )
        let arbitrator = VoiceAudioArbitrator(
            outputInspector: inspector,
            readInputRoute: {
                AudioDeviceRoute(deviceID: 11, transportType: kAudioDeviceTransportTypeBuiltIn)
            },
            soundPlayer: SilentAppCuePlayer(),
            startCueSettlingNanoseconds: 0
        )
        let fakeSynth = FakePlaybackSynthesizer()
        let controller = SpeechPlaybackController(
            synthesizer: fakeSynth,
            audioArbitrator: arbitrator
        )

        var observedStates: [Bool] = []
        let observerToken = controller.addStateObserver { observedStates.append($0) }
        defer { controller.removeStateObserver(observerToken) }

        controller.speak("Audition snippet body")

        let acquireDeadline = Date().addingTimeInterval(2)
        while fakeSynth.spokenTexts.isEmpty && Date() < acquireDeadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(fakeSynth.spokenTexts, ["Audition snippet body"])
        XCTAssertTrue(controller.isSpeaking)
        let leaseActive = await arbitrator.isOutputLeaseActive
        XCTAssertTrue(leaseActive)

        // Route change to Bluetooth restarts playback on the new device while keeping isSpeaking true.
        inspector.emitRouteChange(
            AudioDeviceRoute(deviceID: 91, transportType: kAudioDeviceTransportTypeBluetooth)
        )
        let restartDeadline = Date().addingTimeInterval(2)
        while fakeSynth.spokenTexts.count < 2 && Date() < restartDeadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(fakeSynth.spokenTexts, ["Audition snippet body", "Audition snippet body"])
        XCTAssertTrue(controller.isSpeaking)

        // Dictation capture lease preempts SpeechPlaybackController immediately.
        let captureLease = try await arbitrator.acquireCaptureLease(
            for: SessionGeneration(rawValue: 1),
            playStartCue: false
        )
        RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        XCTAssertFalse(controller.isSpeaking)
        XCTAssertFalse(fakeSynth.isSpeaking)
        let leaseAfterPreempt = await arbitrator.isOutputLeaseActive
        XCTAssertFalse(leaseAfterPreempt)
        XCTAssertEqual(observedStates.last, false)
        await arbitrator.releaseCaptureLease(captureLease)

        // Route change with no output device stops playback cleanly and releases the lease.
        controller.speak("Second audition")
        let secondDeadline = Date().addingTimeInterval(2)
        while fakeSynth.spokenTexts.count < 3 && Date() < secondDeadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        inspector.emitRouteChange(AudioDeviceRoute(deviceID: nil, transportType: nil))
        let stopDeadline = Date().addingTimeInterval(2)
        while controller.isSpeaking && Date() < stopDeadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertFalse(controller.isSpeaking)
        let leaseAfterNoDevice = await arbitrator.isOutputLeaseActive
        XCTAssertFalse(leaseAfterNoDevice)

        // Rapid stop-then-speak guarded by monotonic playback token must not leak a lease.
        controller.speak("Transient audition")
        controller.stop()
        controller.speak("Final audition")
        let finalDeadline = Date().addingTimeInterval(2)
        while fakeSynth.spokenTexts.last != "Final audition" && Date() < finalDeadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        fakeSynth.simulateFinish()
        let releaseDeadline = Date().addingTimeInterval(2)
        while await arbitrator.isOutputLeaseActive && Date() < releaseDeadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let leaseAfterFinish = await arbitrator.isOutputLeaseActive
        XCTAssertFalse(leaseAfterFinish)
    }

    func testAllDictationStartEntryPointsTriggerOutputPreemption() async throws {
        let inspector = MockAppOutputDeviceInspector(
            route: AudioDeviceRoute(deviceID: 10, transportType: kAudioDeviceTransportTypeBuiltIn)
        )
        let arbitrator = VoiceAudioArbitrator(
            outputInspector: inspector,
            readInputRoute: {
                AudioDeviceRoute(deviceID: 11, transportType: kAudioDeviceTransportTypeBuiltIn)
            },
            soundPlayer: SilentAppCuePlayer(),
            startCueSettlingNanoseconds: 0
        )

        let entryPoints: [(name: String, invoke: (VoiceDictationController) -> Void)] = [
            ("toggleDictation", { $0.toggleDictation() }),
            ("startHoldDictation", { $0.startHoldDictation() }),
            ("startHandsFreeDictation", { $0.startHandsFreeDictation() })
        ]

        for entryPoint in entryPoints {
            let fakeSynth = FakePlaybackSynthesizer()
            let playback = SpeechPlaybackController(
                synthesizer: fakeSynth,
                audioArbitrator: arbitrator
            )
            playback.speak("Active playback for \(entryPoint.name)")
            let acquireDeadline = Date().addingTimeInterval(2)
            while fakeSynth.spokenTexts.isEmpty && Date() < acquireDeadline {
                RunLoop.main.run(until: Date().addingTimeInterval(0.01))
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            let activeBeforeDictation = await arbitrator.isOutputLeaseActive
            XCTAssertTrue(activeBeforeDictation, "\(entryPoint.name): expected active output lease")

            let dictationController = VoiceDictationController.makeForTesting(
                onStartDictation: { _ in },
                speechHandoff: {
                    await arbitrator.preemptActiveOutput(reason: "dictation")
                }
            )
            entryPoint.invoke(dictationController)

            let preemptDeadline = Date().addingTimeInterval(2)
            while await arbitrator.isOutputLeaseActive && Date() < preemptDeadline {
                RunLoop.main.run(until: Date().addingTimeInterval(0.01))
                try await Task.sleep(nanoseconds: 10_000_000)
            }

            let activeAfterDictation = await arbitrator.isOutputLeaseActive
            XCTAssertFalse(
                activeAfterDictation,
                "\(entryPoint.name) must preempt active output lease before capture starts"
            )
            XCTAssertFalse(
                playback.isSpeaking,
                "\(entryPoint.name) must stop active SpeechPlaybackController playback"
            )
        }
    }
}
