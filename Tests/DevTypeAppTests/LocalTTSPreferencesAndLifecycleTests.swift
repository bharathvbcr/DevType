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
                "prefs.voice.localTTS.card",
                "prefs.voice.localTTS.hint",
                "prefs.voice.localTTS.endpointLabel",
                "prefs.voice.localTTS.modelLabel",
                "prefs.voice.localTTS.voiceLabel",
                "prefs.voice.localTTS.checkReadiness",
                "prefs.voice.localTTS.endpointInvalid.title",
                "prefs.voice.localTTS.endpointInvalid.message",
                "prefs.voice.localTTS.privacyNote"
            ] {
                XCTAssertNotNil(table[key], "Missing key \(key) in \(language.rawValue)")
            }
        }
    }

    func testStartingDictationImmediatelyCancelsInFlightSynthesis() async {
        let cancelled = expectation(description: "In-flight synthesis cancelled when dictation started")
        let synthStarted = expectation(description: "Synthesis started")

        let slowSynthesizer = HangingSynthesizer(
            onStart: { synthStarted.fulfill() },
            onCancel: { cancelled.fulfill() }
        )
        let registry = SynthesisProviderRegistry(providers: [slowSynthesizer])
        let synthesisCoordinator = VoiceSynthesisCoordinator(
            registry: registry,
            player: NoOpSynthesisPlayer(),
            safetyGate: SynthesisSafetyGate(isSecureEventInputEnabled: { false })
        )

        let controller = VoiceDictationController(
            synthesisCoordinator: synthesisCoordinator,
            skipsHardwareDictationStartForTesting: true
        )
        let readTask = controller.readAloud(
            text: "Read this snippet aloud",
            privacyRoute: .localNetworkOnly,
            preferredProviderID: slowSynthesizer.descriptor.id
        )

        await fulfillment(of: [synthStarted], timeout: 2.0)

        // Starting dictation immediately cancels in-flight synthesis before recording.
        controller.toggleDictation(sourceApp: nil)

        await fulfillment(of: [cancelled], timeout: 2.0)
        await readTask.value
        controller.cancelDictation()
    }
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
