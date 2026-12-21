import AppKit
import CoreAudio
import Foundation
import XCTest
import ExpanderEngine
@testable import DevTypeAppCore

final class LocalTTSPreferencesAndLifecycleTests: XCTestCase {
    override func tearDown() {
        VoicePreferences.resetAllForTesting()
        super.tearDown()
    }

    func testPreferencesEndpointValidationAcceptsLoopbackAndRejectsRemoteOrCredentials() {
        // Valid loopback spellings
        let valid = [
            "http://127.0.0.1:8880/v1/audio/speech",
            "http://localhost:8880/v1/audio/speech",
            "http://[::1]:8880/v1/audio/speech",
            "https://127.0.0.1:8443/v1/audio/speech"
        ]
        for raw in valid {
            let saved = VoicePreferencesViewController.validateAndSaveLocalTTSEndpoint(raw)
            XCTAssertEqual(saved?.absoluteString, raw, "Loopback URL \(raw) should be accepted")
            XCTAssertEqual(VoicePreferences.localTTSEndpoint.absoluteString, raw)
        }

        let lastGood = VoicePreferences.localTTSEndpoint

        // Rejected endpoints must not overwrite the saved loopback URL
        let rejected = [
            "",
            "   ",
            "https://api.openai.com/v1/audio/speech",
            "http://192.168.1.25:8880/v1/audio/speech",
            "http://user:pass@127.0.0.1:8880/v1/audio/speech",
            "file:///tmp/speech.wav"
        ]
        for raw in rejected {
            XCTAssertNil(
                VoicePreferencesViewController.validateAndSaveLocalTTSEndpoint(raw),
                "Non-loopback or credentialed URL \(raw) must be rejected"
            )
            XCTAssertEqual(VoicePreferences.localTTSEndpoint, lastGood)
        }
    }

    func testReadinessDisplayStatesResolveAndLocalizeInAllLanguages() {
        XCTAssertEqual(LocalTTSReadinessDisplayState.resolve(nil), .idle)
        XCTAssertEqual(
            LocalTTSReadinessDisplayState.resolve(.ready(ProviderEvidence(
                providerID: SynthesisProviderRegistry.ProviderID.localNeuralTTS,
                modelVersion: "kokoro"
            ))),
            .ready
        )
        XCTAssertEqual(
            LocalTTSReadinessDisplayState.resolve(.requiresConfiguration(.invalidEndpointFormat)),
            .invalidEndpoint
        )
        XCTAssertEqual(
            LocalTTSReadinessDisplayState.resolve(
                .temporarilyUnavailable(retryAfterSeconds: 5.0, reason: .endpointUnreachable)
            ),
            .unreachable
        )

        for language in AppLanguage.concreteCases {
            let table = LocalizationManager.stringTable(for: language)
            for state in LocalTTSReadinessDisplayState.allCases {
                XCTAssertNotNil(
                    table[state.statusKey],
                    "Missing key \(state.statusKey) in \(language.rawValue)"
                )
            }
            for key in [
                "prefs.voice.speech.provider",
                "prefs.voice.speech.provider.appleSpeech",
                "prefs.voice.speech.provider.localNeuralTTS",
                "prefs.voice.localTTS.card",
                "prefs.voice.localTTS.useForReadAloud",
                "prefs.voice.localTTS.hint",
                "prefs.voice.localTTS.endpointLabel",
                "prefs.voice.localTTS.modelLabel",
                "prefs.voice.localTTS.voiceLabel",
                "prefs.voice.localTTS.checkReadiness",
                "prefs.voice.localTTS.endpointInvalid.title",
                "prefs.voice.localTTS.endpointInvalid.message",
                "prefs.voice.localTTS.privacyNote",
                "voice.error.localTTSUnavailable"
            ] {
                XCTAssertNotNil(table[key], "Missing key \(key) in \(language.rawValue)")
            }
        }
    }

    func testStartingDictationImmediatelyCancelsInFlightSynthesis() async {
        VoicePreferences.speechSynthesisProvider = .localNeuralTTS
        let cancelled = expectation(description: "In-flight synthesis cancelled when dictation started")
        let synthStarted = expectation(description: "Synthesis started")

        let slowSynthesizer = HangingSynthesizer(
            onStart: { synthStarted.fulfill() },
            onCancel: { cancelled.fulfill() }
        )
        let registry = SynthesisProviderRegistry(providers: [slowSynthesizer])
        let localBackend = LocalNeuralTTSSynthesisBackend(
            registry: registry,
            player: NoOpSynthesisPlayer(),
            voiceProvider: { "af_heart" },
            modelProvider: { "kokoro" }
        )
        let router = ProviderRoutingSpeechSynthesisBackend(
            localNeuralBackend: localBackend
        )
        let arbitrator = makeLocalTTSTestingArbitrator()
        let synthesisCoordinator = SpeechSynthesisCoordinator(
            backend: router,
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { false }),
            audioArbitrator: arbitrator,
            isEnabledProvider: { true }
        )
        let speechController = VoiceSpeechController(
            coordinator: synthesisCoordinator,
            hudProvider: { nil },
            isEnabledProvider: { true },
            privacyRouteProvider: { .localNetworkOnly }
        )
        let dictationController = VoiceDictationController(
            audioArbitrator: arbitrator,
            speechHandoff: {
                await speechController.stopForDictationHandoff()
            }
        )

        let readTask = speechController.speak("Read this snippet aloud")
        await readTask.value
        await fulfillment(of: [synthStarted], timeout: 2.0)

        // Starting dictation immediately cancels in-flight synthesis before recording.
        await dictationController.performSpeechHandoff()

        await fulfillment(of: [cancelled], timeout: 2.0)
        let finalState = await synthesisCoordinator.currentState
        XCTAssertEqual(finalState, .idle)
    }

    @MainActor
    func testVoicePreferencesProviderSelectorPersistsAndSyncsBothControls() {
        VoicePreferences.resetAllForTesting()
        let vc = VoicePreferencesViewController()
        vc.loadView()
        vc.reload()

        XCTAssertEqual(VoicePreferences.speechSynthesisProvider, .appleSpeech)
        XCTAssertEqual(vc.voiceSpeechProviderControl.selectedSegment, 0)
        XCTAssertEqual(vc.localTTSUseProviderSwitch.state, .off)

        vc.voiceSpeechProviderControl.selectedSegment = 1
        vc.voiceSpeechProviderControlChanged(vc.voiceSpeechProviderControl)
        XCTAssertEqual(VoicePreferences.speechSynthesisProvider, .localNeuralTTS)
        XCTAssertEqual(vc.localTTSUseProviderSwitch.state, .on)

        vc.localTTSUseProviderSwitch.state = .off
        vc.localTTSUseProviderSwitchChanged(vc.localTTSUseProviderSwitch)
        XCTAssertEqual(VoicePreferences.speechSynthesisProvider, .appleSpeech)
        XCTAssertEqual(vc.voiceSpeechProviderControl.selectedSegment, 0)
    }

    @MainActor
    func testStopForTerminationCancelsInFlightLocalNeuralTTS() async {
        VoicePreferences.speechSynthesisProvider = .localNeuralTTS
        let cancelled = expectation(description: "In-flight synthesis cancelled on termination")
        let synthStarted = expectation(description: "Synthesis started")

        let slowSynthesizer = HangingSynthesizer(
            onStart: { synthStarted.fulfill() },
            onCancel: { cancelled.fulfill() }
        )
        let localBackend = LocalNeuralTTSSynthesisBackend(
            registry: SynthesisProviderRegistry(providers: [slowSynthesizer]),
            player: NoOpSynthesisPlayer(),
            voiceProvider: { "af_heart" },
            modelProvider: { "kokoro" }
        )
        let synthesisCoordinator = SpeechSynthesisCoordinator(
            backend: ProviderRoutingSpeechSynthesisBackend(localNeuralBackend: localBackend),
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { false }),
            audioArbitrator: makeLocalTTSTestingArbitrator(),
            isEnabledProvider: { true }
        )
        let speechController = VoiceSpeechController(
            coordinator: synthesisCoordinator,
            hudProvider: { nil },
            isEnabledProvider: { true },
            privacyRouteProvider: { .localNetworkOnly }
        )

        let readTask = speechController.speak("Terminate while fetching")
        await readTask.value
        await fulfillment(of: [synthStarted], timeout: 2.0)

        let completed = speechController.stopForTermination(timeout: 2.0)
        XCTAssertTrue(completed)
        await fulfillment(of: [cancelled], timeout: 2.0)
    }
}

private final class LocalTTSTestingOutputInspector: OutputDeviceInspecting, @unchecked Sendable {
    func defaultOutputDevice() -> AudioObjectID? { 10 }
    func transportType(of device: AudioObjectID) -> UInt32? {
        _ = device
        return kAudioDeviceTransportTypeBuiltIn
    }
    func currentOutputRoute() -> AudioDeviceRoute {
        AudioDeviceRoute(deviceID: 10, transportType: kAudioDeviceTransportTypeBuiltIn)
    }
    func startObservingDefaultOutputChanges(_ onChange: @escaping @Sendable (AudioDeviceRoute) -> Void) {
        _ = onChange
    }
    func stopObservingDefaultOutputChanges() {}
}

private struct LocalTTSTestingCuePlayer: VoiceSoundCuePlaying {
    func play(_ cue: VoiceSoundCue) async {
        _ = cue
    }
}

private func makeLocalTTSTestingArbitrator() -> VoiceAudioArbitrator {
    VoiceAudioArbitrator(
        outputInspector: LocalTTSTestingOutputInspector(),
        readInputRoute: {
            AudioDeviceRoute(deviceID: 11, transportType: kAudioDeviceTransportTypeBuiltIn)
        },
        soundPlayer: LocalTTSTestingCuePlayer(),
        startCueSettlingNanoseconds: 0
    )
}

private final class HangingSynthesizer: SpeechSynthesizer, @unchecked Sendable {
    let descriptor = SynthesisProviderDescriptor(
        id: SynthesisProviderRegistry.ProviderID.localNeuralTTS,
        displayName: "Local Neural TTS",
        modelVersion: "kokoro",
        privacyRoute: .localNetworkOnly
    )
    private let onStart: @Sendable () -> Void
    private let onCancel: @Sendable () -> Void

    init(
        onStart: @escaping @Sendable () -> Void,
        onCancel: @escaping @Sendable () -> Void
    ) {
        self.onStart = onStart
        self.onCancel = onCancel
    }

    func probe() async -> ProviderReadiness {
        .ready(ProviderEvidence(providerID: descriptor.id, modelVersion: "kokoro"))
    }

    func availableVoices() async -> [SynthesisVoiceDescriptor] { [] }

    func synthesize(_ request: SynthesisRequest) async throws -> SynthesizedAudio {
        onStart()
        do {
            try await Task.sleep(nanoseconds: 5_000_000_000)
        } catch {
            onCancel()
            throw CancellationError()
        }
        throw CancellationError()
    }

    func cancel(sessionID: VoiceSessionID) async {}
}

private final class NoOpSynthesisPlayer: SynthesisPlaybackEngine, @unchecked Sendable {
    func play(_ audio: SynthesizedAudio) async throws {}
    func stop() async {}
}
