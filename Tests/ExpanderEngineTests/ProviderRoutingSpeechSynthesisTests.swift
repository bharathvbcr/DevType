import CoreAudio
import Foundation
import XCTest
@testable import ExpanderEngine

final class ProviderRoutingSpeechSynthesisTests: XCTestCase {
    override func tearDown() {
        VoicePreferences.resetAllForTesting()
        super.tearDown()
    }

    func testDefaultProviderIsAppleSpeechAndRoutesToAppleBackend() async throws {
        VoicePreferences.resetAllForTesting()
        XCTAssertEqual(VoicePreferences.speechSynthesisProvider, .appleSpeech)
        XCTAssertEqual(VoicePreferences.speechSynthesisProvider.privacyRoute, .onDeviceOnly)

        let appleBackend = FakeSpeechSynthesizerBackend()
        let localPlayer = RecordingSynthesisPlayer()
        let localSynthesizer = RecordingSpeechSynthesizer(
            audio: makeTestSynthesizedAudio()
        )
        let localBackend = LocalNeuralTTSSynthesisBackend(
            registry: SynthesisProviderRegistry(providers: [localSynthesizer]),
            player: localPlayer,
            modelProvider: { "kokoro" },
            voiceProvider: { "af_heart" }
        )

        let router = ProviderRoutingSpeechSynthesisBackend(
            appleBackend: appleBackend,
            localNeuralBackend: localBackend
        )
        XCTAssertEqual(router.activeProviderDescriptor.privacyRoute, .onDeviceOnly)
        XCTAssertTrue(router.requiresAppleVoiceResolution)

        let coordinator = SpeechSynthesisCoordinator(
            backend: router,
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { false }),
            audioArbitrator: VoiceAudioArbitrator.makeTestingInstance(),
            isEnabledProvider: { true },
            preferredLanguageProvider: { "en-US" }
        )

        _ = try await coordinator.speak("Hello Apple Speech", privacyRoute: .onDeviceOnly)
        XCTAssertEqual(appleBackend.spokenCalls.count, 1)
        XCTAssertEqual(appleBackend.spokenCalls.first?.text, "Hello Apple Speech")
        XCTAssertEqual(localSynthesizer.receivedRequests.count, 0)
    }

    func testSwitchingToLocalNeuralTTSRoutesThroughLoopbackBackendWithRateAndVolumeMapping() async throws {
        VoicePreferences.speechSynthesisProvider = .localNeuralTTS
        XCTAssertEqual(VoicePreferences.speechSynthesisProvider.privacyRoute, .localNetworkOnly)

        let appleBackend = FakeSpeechSynthesizerBackend()
        let localPlayer = RecordingSynthesisPlayer()
        let localSynthesizer = RecordingSpeechSynthesizer(
            audio: makeTestSynthesizedAudio()
        )
        let localBackend = LocalNeuralTTSSynthesisBackend(
            registry: SynthesisProviderRegistry(providers: [localSynthesizer]),
            player: localPlayer,
            modelProvider: { "kokoro-v1" },
            voiceProvider: { "af_sky" }
        )
        let router = ProviderRoutingSpeechSynthesisBackend(
            appleBackend: appleBackend,
            localNeuralBackend: localBackend
        )
        XCTAssertEqual(router.activeProviderDescriptor.privacyRoute, .localNetworkOnly)
        XCTAssertFalse(router.requiresAppleVoiceResolution)

        let finishedExpectation = expectation(description: "Utterance finishes cleanly")
        let coordinator = SpeechSynthesisCoordinator(
            backend: router,
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { false }),
            audioArbitrator: VoiceAudioArbitrator.makeTestingInstance(),
            isEnabledProvider: { true }
        )
        let utteranceID = UUID()
        await coordinator.registerUtteranceObserver(for: utteranceID) { state in
            if state == .finished {
                finishedExpectation.fulfill()
            }
        }

        let rawRate = SpeechRatePreset.fast.rawRate
        let expectedSpeed = Double(SpeechRatePreset.multiplier(forRawRate: rawRate))
        _ = try await coordinator.speak(
            "Hello Local Neural TTS",
            rate: rawRate,
            volume: 0.65,
            privacyRoute: .localNetworkOnly,
            utteranceID: utteranceID
        )

        await fulfillment(of: [finishedExpectation], timeout: 10)

        XCTAssertEqual(appleBackend.spokenCalls.count, 0)
        XCTAssertEqual(localSynthesizer.receivedRequests.count, 1)
        let request = try XCTUnwrap(localSynthesizer.receivedRequests.first)
        XCTAssertEqual(request.text, "Hello Local Neural TTS")
        XCTAssertEqual(request.voiceID, "af_sky")
        XCTAssertEqual(request.model, "kokoro-v1")
        XCTAssertEqual(request.speed, expectedSpeed, accuracy: 0.001)
        XCTAssertEqual(localPlayer.playedVolumes.count, 1)
        XCTAssertEqual(localPlayer.playedVolumes.first ?? -1, 0.65, accuracy: 0.001)

        let finalState = await coordinator.currentState
        XCTAssertEqual(finalState, .idle)
    }

    func testLocalNeuralTTSRefusedFailClosedWhenCallerRequestsOnDeviceOnly() async {
        VoicePreferences.speechSynthesisProvider = .localNeuralTTS

        let localSynthesizer = RecordingSpeechSynthesizer(
            audio: makeTestSynthesizedAudio()
        )
        let localBackend = LocalNeuralTTSSynthesisBackend(
            registry: SynthesisProviderRegistry(providers: [localSynthesizer]),
            player: RecordingSynthesisPlayer(),
            modelProvider: { "kokoro" },
            voiceProvider: { "af_heart" }
        )
        let router = ProviderRoutingSpeechSynthesisBackend(
            appleBackend: FakeSpeechSynthesizerBackend(),
            localNeuralBackend: localBackend
        )
        let coordinator = SpeechSynthesisCoordinator(
            backend: router,
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { false }),
            audioArbitrator: VoiceAudioArbitrator.makeTestingInstance(),
            isEnabledProvider: { true }
        )

        do {
            _ = try await coordinator.speak("Must not leave device", privacyRoute: .onDeviceOnly)
            XCTFail("Expected privacyRouteDenied when caller requires .onDeviceOnly")
        } catch let failure as SpeechSynthesisFailure {
            XCTAssertEqual(failure, .privacyRouteDenied)
        } catch {
            XCTFail("Expected SpeechSynthesisFailure.privacyRouteDenied, got \(error)")
        }
        XCTAssertEqual(localSynthesizer.receivedRequests.count, 0)
    }

    func testPauseAndResumeForwardToLocalNeuralTTSPlayerAndUpdateCoordinatorState() async throws {
        VoicePreferences.speechSynthesisProvider = .localNeuralTTS

        let playStarted = expectation(description: "Playback started")
        let localPlayer = RecordingSynthesisPlayer(
            autoComplete: false,
            onPlay: { playStarted.fulfill() }
        )
        let localSynthesizer = RecordingSpeechSynthesizer(
            audio: makeTestSynthesizedAudio()
        )
        let localBackend = LocalNeuralTTSSynthesisBackend(
            registry: SynthesisProviderRegistry(providers: [localSynthesizer]),
            player: localPlayer,
            modelProvider: { "kokoro" },
            voiceProvider: { "af_heart" }
        )
        let router = ProviderRoutingSpeechSynthesisBackend(
            appleBackend: FakeSpeechSynthesizerBackend(),
            localNeuralBackend: localBackend
        )

        let pausedExpectation = expectation(description: "Coordinator transitioned to paused")
        let resumedExpectation = expectation(description: "Coordinator transitioned back to speaking")
        let coordinator = SpeechSynthesisCoordinator(
            backend: router,
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { false }),
            audioArbitrator: VoiceAudioArbitrator.makeTestingInstance(),
            isEnabledProvider: { true }
        )
        let hasPaused = RoutingLockedFlag()
        _ = await coordinator.addStateChangeObserver { state, _ in
            if case .paused = state {
                hasPaused.set(true)
                pausedExpectation.fulfill()
            } else if case .speaking = state, hasPaused.value {
                resumedExpectation.fulfill()
            }
        }

        _ = try await coordinator.speak("Pause and resume test", privacyRoute: .localNetworkOnly)
        await fulfillment(of: [playStarted], timeout: 10)

        let paused = await coordinator.pause()
        XCTAssertTrue(paused)
        await fulfillment(of: [pausedExpectation], timeout: 10)
        XCTAssertEqual(localPlayer.pauseCount, 1)

        let resumed = await coordinator.resume()
        XCTAssertTrue(resumed)
        await fulfillment(of: [resumedExpectation], timeout: 10)
        XCTAssertEqual(localPlayer.resumeCount, 1)

        await coordinator.stop()
    }

    func testUnreachableLocalTTSServerEmitsLocalTTSUnavailableFailureAndReturnsToIdle() async throws {
        VoicePreferences.speechSynthesisProvider = .localNeuralTTS

        let failingSynthesizer = FailingSpeechSynthesizer(
            failure: VoiceFailure(
                stage: .synthesis,
                code: .endpointUnreachable,
                providerID: SynthesisProviderRegistry.ProviderID.localNeuralTTS
            )
        )
        let localBackend = LocalNeuralTTSSynthesisBackend(
            registry: SynthesisProviderRegistry(providers: [failingSynthesizer]),
            player: RecordingSynthesisPlayer(),
            modelProvider: { "kokoro" },
            voiceProvider: { "af_heart" }
        )
        let router = ProviderRoutingSpeechSynthesisBackend(
            appleBackend: FakeSpeechSynthesizerBackend(),
            localNeuralBackend: localBackend
        )
        let coordinator = SpeechSynthesisCoordinator(
            backend: router,
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { false }),
            audioArbitrator: VoiceAudioArbitrator.makeTestingInstance(),
            isEnabledProvider: { true }
        )

        let failureExpectation = expectation(description: "Playback failure reported")
        let receivedFailure = RoutingLockedBox<SpeechSynthesisFailure>()
        await coordinator.setOnPlaybackFailure { failure in
            receivedFailure.set(failure)
            failureExpectation.fulfill()
        }

        _ = try await coordinator.speak("Server is offline", privacyRoute: .localNetworkOnly)
        await fulfillment(of: [failureExpectation], timeout: 10)

        XCTAssertEqual(receivedFailure.value, .localTTSUnavailable)
        let finalState = await coordinator.currentState
        XCTAssertEqual(finalState, .idle)
    }

    func testDictationPreemptionStopsInFlightLocalNeuralTTSHTTPFetchAndPlayback() async throws {
        VoicePreferences.speechSynthesisProvider = .localNeuralTTS

        let requestStarted = expectation(description: "Loopback synthesis started")
        let requestCancelled = expectation(description: "Loopback synthesis cancelled")
        let hangingSynthesizer = HangingTestSpeechSynthesizer(
            onStart: { requestStarted.fulfill() },
            onCancel: { requestCancelled.fulfill() }
        )
        let localPlayer = RecordingSynthesisPlayer(autoComplete: false)
        let localBackend = LocalNeuralTTSSynthesisBackend(
            registry: SynthesisProviderRegistry(providers: [hangingSynthesizer]),
            player: localPlayer,
            modelProvider: { "kokoro" },
            voiceProvider: { "af_heart" }
        )
        let router = ProviderRoutingSpeechSynthesisBackend(
            appleBackend: FakeSpeechSynthesizerBackend(),
            localNeuralBackend: localBackend
        )
        let arbitrator = VoiceAudioArbitrator.makeTestingInstance()
        let coordinator = SpeechSynthesisCoordinator(
            backend: router,
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { false }),
            audioArbitrator: arbitrator,
            isEnabledProvider: { true }
        )

        _ = try await coordinator.speak("Preempt me for dictation", privacyRoute: .localNetworkOnly)
        await fulfillment(of: [requestStarted], timeout: 10)

        await arbitrator.preemptActiveOutput(reason: "dictation")
        await fulfillment(of: [requestCancelled], timeout: 10)

        let finalState = await coordinator.currentState
        XCTAssertEqual(finalState, .idle)
        XCTAssertGreaterThanOrEqual(localPlayer.stopCount, 1)
    }

    func testSwitchingProviderStopsPreviousActiveBackend() async throws {
        VoicePreferences.speechSynthesisProvider = .appleSpeech

        let appleBackend = FakeSpeechSynthesizerBackend()
        let localSynthesizer = RecordingSpeechSynthesizer(
            audio: makeTestSynthesizedAudio()
        )
        let localBackend = LocalNeuralTTSSynthesisBackend(
            registry: SynthesisProviderRegistry(providers: [localSynthesizer]),
            player: RecordingSynthesisPlayer(),
            modelProvider: { "kokoro" },
            voiceProvider: { "af_heart" }
        )
        let router = ProviderRoutingSpeechSynthesisBackend(
            appleBackend: appleBackend,
            localNeuralBackend: localBackend
        )
        let coordinator = SpeechSynthesisCoordinator(
            backend: router,
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { false }),
            audioArbitrator: VoiceAudioArbitrator.makeTestingInstance(),
            isEnabledProvider: { true },
            preferredLanguageProvider: { "en-US" }
        )

        _ = try await coordinator.speak("First on Apple", privacyRoute: .onDeviceOnly)
        XCTAssertEqual(appleBackend.spokenCalls.count, 1)

        VoicePreferences.speechSynthesisProvider = .localNeuralTTS
        _ = try await coordinator.speak("Second on Local Neural", privacyRoute: .localNetworkOnly)
        XCTAssertGreaterThanOrEqual(appleBackend.stopCount, 1)
    }

    func testMidUtteranceProviderSwitchFromAppleToLocalNeuralStaysPinnedAcrossRouteRecovery() async throws {
        VoicePreferences.speechSynthesisProvider = .appleSpeech

        let builtIn = AudioDeviceRoute(deviceID: 10, transportType: kAudioDeviceTransportTypeBuiltIn)
        let bluetooth = AudioDeviceRoute(deviceID: 20, transportType: kAudioDeviceTransportTypeBluetooth)
        let inspector = RoutingMockOutputDeviceInspector(route: builtIn)
        let arbitrator = makeRoutingArbitrator(inspector: inspector)
        let appleBackend = FakeSpeechSynthesizerBackend()
        let localSynthesizer = RecordingSpeechSynthesizer(
            audio: makeTestSynthesizedAudio()
        )
        let localBackend = LocalNeuralTTSSynthesisBackend(
            registry: SynthesisProviderRegistry(providers: [localSynthesizer]),
            player: RecordingSynthesisPlayer(),
            modelProvider: { "kokoro" },
            voiceProvider: { "af_heart" }
        )
        let router = ProviderRoutingSpeechSynthesisBackend(
            appleBackend: appleBackend,
            localNeuralBackend: localBackend
        )
        let coordinator = SpeechSynthesisCoordinator(
            backend: router,
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { false }),
            audioArbitrator: arbitrator,
            isEnabledProvider: { true },
            preferredLanguageProvider: { "en-US" },
            routeRecoveryDebounceNanoseconds: 10_000_000,
            maximumRouteRecoveryAttempts: 3
        )

        let gen1 = try await coordinator.speak("Hello world from Apple speech", privacyRoute: .onDeviceOnly)
        XCTAssertEqual(appleBackend.spokenCalls.count, 1)
        XCTAssertEqual(localSynthesizer.receivedRequests.count, 0)
        await coordinator.handleDelegateEvent(.willSpeak(utf16Location: 6, utf16Length: 5), generation: gen1)

        // Switch provider preference mid-utterance before immediate route recovery.
        VoicePreferences.speechSynthesisProvider = .localNeuralTTS
        inspector.emitRouteChange(bluetooth)

        let immediateDeadline = Date().addingTimeInterval(10)
        while appleBackend.spokenCalls.count < 2 && Date() < immediateDeadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }

        XCTAssertEqual(appleBackend.spokenCalls.count, 2)
        XCTAssertEqual(appleBackend.spokenCalls[1].text, "world from Apple speech")
        XCTAssertEqual(appleBackend.spokenCalls[1].voiceIdentifier, appleBackend.spokenCalls[0].voiceIdentifier)
        XCTAssertEqual(localSynthesizer.receivedRequests.count, 0)

        let stateAfterImmediate = await coordinator.currentState
        guard case .speaking(let recoveredGen, _) = stateAfterImmediate else {
            return XCTFail("Expected .speaking after immediate route recovery, got \(stateAfterImmediate)")
        }

        // Deferred route recovery while paused must also remain pinned to Apple Speech.
        let paused = await coordinator.pause()
        XCTAssertTrue(paused)
        await coordinator.handleDelegateEvent(.didPause, generation: recoveredGen)
        inspector.emitRouteChange(builtIn)

        let deferredDeadline = Date().addingTimeInterval(10)
        while appleBackend.routeResetCount < 2 && Date() < deferredDeadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }

        let resumed = await coordinator.resume()
        XCTAssertTrue(resumed)
        XCTAssertEqual(appleBackend.spokenCalls.count, 3)
        XCTAssertEqual(appleBackend.spokenCalls[2].voiceIdentifier, appleBackend.spokenCalls[0].voiceIdentifier)
        XCTAssertEqual(localSynthesizer.receivedRequests.count, 0)

        await coordinator.stop()

        // A new utterance after stopping must honor the updated Local Neural TTS preference.
        _ = try await coordinator.speak("Fresh local utterance", privacyRoute: .localNetworkOnly)
        let localDeadline = Date().addingTimeInterval(10)
        while localSynthesizer.receivedRequests.count < 1 && Date() < localDeadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(localSynthesizer.receivedRequests.count, 1)
        XCTAssertEqual(localSynthesizer.receivedRequests.first?.text, "Fresh local utterance")
    }

    func testMidUtteranceProviderSwitchFromLocalNeuralToAppleStaysPinnedAcrossRouteRecovery() async throws {
        VoicePreferences.speechSynthesisProvider = .localNeuralTTS

        let builtIn = AudioDeviceRoute(deviceID: 10, transportType: kAudioDeviceTransportTypeBuiltIn)
        let bluetooth = AudioDeviceRoute(deviceID: 20, transportType: kAudioDeviceTransportTypeBluetooth)
        let inspector = RoutingMockOutputDeviceInspector(route: builtIn)
        let arbitrator = makeRoutingArbitrator(inspector: inspector)
        let appleBackend = FakeSpeechSynthesizerBackend()
        let playCounter = RoutingLockedCounter()
        let localPlayer = RecordingSynthesisPlayer(
            autoComplete: false,
            onPlay: { playCounter.increment() }
        )
        let localSynthesizer = RecordingSpeechSynthesizer(
            audio: makeTestSynthesizedAudio()
        )
        let localBackend = LocalNeuralTTSSynthesisBackend(
            registry: SynthesisProviderRegistry(providers: [localSynthesizer]),
            player: localPlayer,
            modelProvider: { "kokoro" },
            voiceProvider: { "af_heart" }
        )
        let router = ProviderRoutingSpeechSynthesisBackend(
            appleBackend: appleBackend,
            localNeuralBackend: localBackend
        )
        let coordinator = SpeechSynthesisCoordinator(
            backend: router,
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { false }),
            audioArbitrator: arbitrator,
            isEnabledProvider: { true },
            preferredLanguageProvider: { "en-US" },
            routeRecoveryDebounceNanoseconds: 10_000_000,
            maximumRouteRecoveryAttempts: 3
        )

        _ = try await coordinator.speak(
            "Hello world from local neural",
            voiceIdentifier: "af_sky",
            privacyRoute: .localNetworkOnly
        )
        let firstPlayDeadline = Date().addingTimeInterval(10)
        while playCounter.value < 1 && Date() < firstPlayDeadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(localSynthesizer.receivedRequests.count, 1)
        XCTAssertEqual(appleBackend.spokenCalls.count, 0)

        // Switch preference to Apple Speech mid-utterance and trigger route recovery.
        VoicePreferences.speechSynthesisProvider = .appleSpeech
        inspector.emitRouteChange(bluetooth)

        let recoveryDeadline = Date().addingTimeInterval(10)
        while playCounter.value < 2 && Date() < recoveryDeadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }

        XCTAssertEqual(appleBackend.spokenCalls.count, 0)
        XCTAssertEqual(localSynthesizer.receivedRequests.count, 2)
        XCTAssertEqual(localSynthesizer.receivedRequests[1].voiceID, "af_sky")
        XCTAssertEqual(localSynthesizer.receivedRequests[1].text, "Hello world from local neural")

        await coordinator.stop()
    }

    func testPinnedUnknownProviderIDFailsClosed() {
        let appleBackend = FakeSpeechSynthesizerBackend()
        let localSynthesizer = RecordingSpeechSynthesizer(
            audio: makeTestSynthesizedAudio()
        )
        let localBackend = LocalNeuralTTSSynthesisBackend(
            registry: SynthesisProviderRegistry(providers: [localSynthesizer]),
            player: RecordingSynthesisPlayer(),
            modelProvider: { "kokoro" },
            voiceProvider: { "af_heart" }
        )
        let router = ProviderRoutingSpeechSynthesisBackend(
            appleBackend: appleBackend,
            localNeuralBackend: localBackend
        )

        let started = router.speak(
            text: "Must fail closed",
            voiceIdentifier: "com.apple.voice.compact.en-US.Samantha",
            rate: 0.5,
            pitchMultiplier: 1.0,
            volume: 1.0,
            privacyRoute: .localNetworkOnly,
            providerID: "unknown.provider",
            generation: SessionGeneration(rawValue: 1)
        )

        XCTAssertFalse(started)
        XCTAssertEqual(appleBackend.spokenCalls.count, 0)
        XCTAssertEqual(localSynthesizer.receivedRequests.count, 0)
    }
}

private func makeTestSynthesizedAudio() -> SynthesizedAudio {
    SynthesizedAudio(
        data: Data([0, 0, 0, 0]),
        format: .wav,
        sampleRate: 24_000,
        channelCount: 1,
        bitsPerSample: 16,
        isFloatPCM: false,
        pcmDataRange: 0..<4,
        frameCount: 2,
        providerID: SynthesisProviderRegistry.ProviderID.localNeuralTTS,
        modelVersion: "kokoro",
        voiceID: "af_heart"
    )
}

private final class RecordingSpeechSynthesizer: SpeechSynthesizer, @unchecked Sendable {
    let descriptor = SynthesisProviderDescriptor(
        id: SynthesisProviderRegistry.ProviderID.localNeuralTTS,
        displayName: "Local Neural TTS",
        modelVersion: "kokoro",
        privacyRoute: .localNetworkOnly
    )
    private let lock = UnfairLock()
    private var requests: [SynthesisRequest] = []
    private let audio: SynthesizedAudio

    init(audio: SynthesizedAudio) {
        self.audio = audio
    }

    var receivedRequests: [SynthesisRequest] {
        lock.withLock { requests }
    }

    func probe() async -> ProviderReadiness {
        .ready(ProviderEvidence(providerID: descriptor.id, modelVersion: descriptor.modelVersion))
    }

    func availableVoices() async -> [SynthesisVoiceDescriptor] { [] }

    func synthesize(_ request: SynthesisRequest) async throws -> SynthesizedAudio {
        lock.withLock { requests.append(request) }
        return audio
    }

    func cancel(sessionID: VoiceSessionID) async {
        _ = sessionID
    }
}

private final class FailingSpeechSynthesizer: SpeechSynthesizer, @unchecked Sendable {
    let descriptor = SynthesisProviderDescriptor(
        id: SynthesisProviderRegistry.ProviderID.localNeuralTTS,
        displayName: "Local Neural TTS",
        modelVersion: "kokoro",
        privacyRoute: .localNetworkOnly
    )
    private let failure: VoiceFailure

    init(failure: VoiceFailure) {
        self.failure = failure
    }

    func probe() async -> ProviderReadiness {
        .ready(ProviderEvidence(providerID: descriptor.id, modelVersion: descriptor.modelVersion))
    }

    func availableVoices() async -> [SynthesisVoiceDescriptor] { [] }

    func synthesize(_ request: SynthesisRequest) async throws -> SynthesizedAudio {
        _ = request
        throw failure
    }

    func cancel(sessionID: VoiceSessionID) async {
        _ = sessionID
    }
}

private final class HangingTestSpeechSynthesizer: SpeechSynthesizer, @unchecked Sendable {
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
        .ready(ProviderEvidence(providerID: descriptor.id, modelVersion: descriptor.modelVersion))
    }

    func availableVoices() async -> [SynthesisVoiceDescriptor] { [] }

    func synthesize(_ request: SynthesisRequest) async throws -> SynthesizedAudio {
        _ = request
        onStart()
        do {
            try await Task.sleep(nanoseconds: 5_000_000_000)
        } catch {
            onCancel()
            throw CancellationError()
        }
        throw CancellationError()
    }

    func cancel(sessionID: VoiceSessionID) async {
        _ = sessionID
    }
}

private final class RecordingSynthesisPlayer: SynthesisPlaybackEngine, @unchecked Sendable {
    private let lock = UnfairLock()
    private let autoComplete: Bool
    private let onPlay: (@Sendable () -> Void)?
    private var volumes: [Float] = []
    private var pauses = 0
    private var resumes = 0
    private var stops = 0
    private var isPlayingStorage = false
    private var isPausedStorage = false
    private var activeContinuation: CheckedContinuation<Void, Error>?

    init(autoComplete: Bool = true, onPlay: (@Sendable () -> Void)? = nil) {
        self.autoComplete = autoComplete
        self.onPlay = onPlay
    }

    var playedVolumes: [Float] { lock.withLock { volumes } }
    var pauseCount: Int { lock.withLock { pauses } }
    var resumeCount: Int { lock.withLock { resumes } }
    var stopCount: Int { lock.withLock { stops } }

    func play(_ audio: SynthesizedAudio) async throws {
        try await play(audio, volume: 1.0, onCompletion: nil)
    }

    func play(
        _ audio: SynthesizedAudio,
        volume: Float,
        onCompletion: (@Sendable (Error?) -> Void)?
    ) async throws {
        _ = audio
        lock.withLock {
            volumes.append(volume)
            isPlayingStorage = true
            isPausedStorage = false
        }
        onPlay?()
        if autoComplete {
            lock.withLock {
                isPlayingStorage = false
                isPausedStorage = false
            }
            onCompletion?(nil)
            return
        }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                lock.withLock {
                    activeContinuation = continuation
                }
            }
        } onCancel: {
            self.stopImmediately()
        }
        onCompletion?(nil)
    }

    func pause() -> Bool {
        lock.withLock {
            guard isPlayingStorage, !isPausedStorage else { return false }
            isPausedStorage = true
            pauses += 1
            return true
        }
    }

    func resume() -> Bool {
        lock.withLock {
            guard isPlayingStorage, isPausedStorage else { return false }
            isPausedStorage = false
            resumes += 1
            return true
        }
    }

    func setVolume(_ volume: Float) {
        _ = volume
    }

    func stop() async {
        stopImmediately()
    }

    func stopImmediately() {
        let continuation: CheckedContinuation<Void, Error>? = lock.withLock {
            stops += 1
            isPlayingStorage = false
            isPausedStorage = false
            let current = activeContinuation
            activeContinuation = nil
            return current
        }
        continuation?.resume(throwing: CancellationError())
    }
}

private final class RoutingLockedFlag: @unchecked Sendable {
    private let lock = UnfairLock()
    private var flag = false

    var value: Bool { lock.withLock { flag } }
    func set(_ newValue: Bool) { lock.withLock { flag = newValue } }
}

private final class RoutingLockedBox<T: Sendable>: @unchecked Sendable {
    private let lock = UnfairLock()
    private var storage: T?

    var value: T? { lock.withLock { storage } }
    func set(_ newValue: T) { lock.withLock { storage = newValue } }
}

private final class RoutingLockedCounter: @unchecked Sendable {
    private let lock = UnfairLock()
    private var count = 0

    var value: Int { lock.withLock { count } }
    func increment() { lock.withLock { count += 1 } }
}

private struct RoutingNoOpCuePlayer: VoiceSoundCuePlaying {
    func play(_ cue: VoiceSoundCue) async {
        _ = cue
    }
}

private final class RoutingMockOutputDeviceInspector: OutputDeviceInspecting, @unchecked Sendable {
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

    func startObservingDefaultOutputChanges(_ onChange: @escaping @Sendable (AudioDeviceRoute) -> Void) {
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

private func makeRoutingArbitrator(
    inspector: RoutingMockOutputDeviceInspector
) -> VoiceAudioArbitrator {
    VoiceAudioArbitrator(
        outputInspector: inspector,
        readInputRoute: {
            AudioDeviceRoute(deviceID: 11, transportType: kAudioDeviceTransportTypeBuiltIn)
        },
        soundPlayer: RoutingNoOpCuePlayer(),
        diagnosticsRecorder: .shared,
        startCueSettlingNanoseconds: 0
    )
}
