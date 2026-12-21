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
            voiceProvider: { "af_heart" },
            modelProvider: { "kokoro" }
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
            voiceProvider: { "af_sky" },
            modelProvider: { "kokoro-v1" }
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

        await fulfillment(of: [finishedExpectation], timeout: 2.0)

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
            voiceProvider: { "af_heart" },
            modelProvider: { "kokoro" }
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
            voiceProvider: { "af_heart" },
            modelProvider: { "kokoro" }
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
        await fulfillment(of: [playStarted], timeout: 2.0)

        let paused = await coordinator.pause()
        XCTAssertTrue(paused)
        await fulfillment(of: [pausedExpectation], timeout: 2.0)
        XCTAssertEqual(localPlayer.pauseCount, 1)

        let resumed = await coordinator.resume()
        XCTAssertTrue(resumed)
        await fulfillment(of: [resumedExpectation], timeout: 2.0)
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
            voiceProvider: { "af_heart" },
            modelProvider: { "kokoro" }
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
        await fulfillment(of: [failureExpectation], timeout: 2.0)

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
            voiceProvider: { "af_heart" },
            modelProvider: { "kokoro" }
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
        await fulfillment(of: [requestStarted], timeout: 2.0)

        await arbitrator.preemptActiveOutput(reason: "dictation")
        await fulfillment(of: [requestCancelled], timeout: 2.0)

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
            voiceProvider: { "af_heart" },
            modelProvider: { "kokoro" }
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
