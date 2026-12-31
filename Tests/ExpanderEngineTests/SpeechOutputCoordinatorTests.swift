import Foundation
import XCTest
@testable import ExpanderEngine

final class SpeechOutputCoordinatorTests: XCTestCase {
    func testSingleCoordinatorMediatesOutputLeaseAcrossNeuralAndSystemEngines() async throws {
        let arbitrator = VoiceAudioArbitrator.makeTestingInstance()
        let outputCoordinator = SpeechOutputCoordinator(audioArbitrator: arbitrator)

        let systemBackend = FakeSpeechSynthesizerBackend()
        let systemCoordinator = SpeechSynthesisCoordinator(
            backend: systemBackend,
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { false }),
            audioArbitrator: arbitrator,
            outputCoordinator: outputCoordinator,
            isEnabledProvider: { true },
            preferredLanguageProvider: { "en-US" }
        )

        let neuralPlayStarted = expectation(description: "Neural playback started while holding OutputLease")
        let neuralPlayStopped = expectation(description: "Neural playback stopped when system speech superseded it")
        let neuralPlayer = BlockingSynthesisPlayer(
            onPlayStart: { neuralPlayStarted.fulfill() },
            onStop: { neuralPlayStopped.fulfill() }
        )
        let neuralProvider = StubUnifiedSynthesizer(audio: Self.makeDummyAudio())
        let registry = SynthesisProviderRegistry(providers: [neuralProvider])
        let neuralCoordinator = VoiceSynthesisCoordinator(
            registry: registry,
            player: neuralPlayer,
            safetyGate: SynthesisSafetyGate(isSecureEventInputEnabled: { false }),
            outputCoordinator: outputCoordinator
        )

        // 1. Start on-device AVSpeechSynthesizer playback and verify OutputLease ownership.
        let systemGen = try await systemCoordinator.speak("System speech first")
        let leaseActiveForSystem = await arbitrator.isOutputLeaseActive
        let coordinatorLeaseActive = await outputCoordinator.isOutputLeaseActive
        let activeLeaseGen = await outputCoordinator.activeLeaseGeneration
        XCTAssertTrue(leaseActiveForSystem)
        XCTAssertTrue(coordinatorLeaseActive)
        XCTAssertEqual(activeLeaseGen, systemGen)

        // 2. Starting local neural TTS preempts system speech and acquires OutputLease via the
        //    same SpeechOutputCoordinator without overlap.
        let neuralTask = Task {
            try await neuralCoordinator.speak(
                text: "Neural speech second",
                privacyRoute: .localNetworkOnly,
                preferredProviderID: neuralProvider.descriptor.id
            )
        }
        await fulfillment(of: [neuralPlayStarted], timeout: 10)

        let systemStateAfterNeuralStart = await systemCoordinator.currentState
        let leaseActiveForNeural = await arbitrator.isOutputLeaseActive
        XCTAssertEqual(systemStateAfterNeuralStart, .idle)
        XCTAssertTrue(leaseActiveForNeural)
        XCTAssertGreaterThanOrEqual(systemBackend.stopCount, 1)

        // 3. Starting system speech again preempts active neural playback cleanly.
        let systemGen2 = try await systemCoordinator.speak("System speech third")
        await fulfillment(of: [neuralPlayStopped], timeout: 10)

        do {
            try await neuralTask.value
            XCTFail("Expected superseded neural speak to throw CancellationError")
        } catch is CancellationError {
            // Expected.
        }

        XCTAssertGreaterThan(systemGen2, systemGen)
        let leaseStillActiveForSystem2 = await arbitrator.isOutputLeaseActive
        XCTAssertTrue(leaseStillActiveForSystem2)

        await outputCoordinator.preemptForDictation()
        let finalSystemState = await systemCoordinator.currentState
        let finalLeaseActive = await arbitrator.isOutputLeaseActive
        XCTAssertEqual(finalSystemState, .idle)
        XCTAssertFalse(finalLeaseActive)
    }

    func testPreemptingDuringReadinessProbePreventsSynthesisAndPlayback() async throws {
        let probeStarted = expectation(description: "Readiness probe GET started")
        let probeCancelled = expectation(description: "Readiness probe GET cancelled")
        let synthesisPosts = UnifiedLockedCounter()

        let loopbackProvider = LocalNeuralTTSProvider(
            endpointURL: URL(string: "http://127.0.0.1:8880/v1/audio/speech")!,
            readinessTimeout: LocalNeuralTTSProvider.defaultReadinessTimeout,
            safetyGate: SynthesisSafetyGate(isSecureEventInputEnabled: { false }),
            transport: { request, _ in
                if request.httpMethod == "GET" {
                    probeStarted.fulfill()
                    do {
                        try await Task.sleep(nanoseconds: 2_000_000_000)
                    } catch {
                        probeCancelled.fulfill()
                        throw CancellationError()
                    }
                    let ok = HTTPURLResponse(
                        url: request.url!,
                        statusCode: 200,
                        httpVersion: "HTTP/1.1",
                        headerFields: nil
                    )!
                    return (Data("{}".utf8), ok)
                }
                synthesisPosts.increment()
                throw URLError(.cancelled)
            }
        )

        let arbitrator = VoiceAudioArbitrator.makeTestingInstance()
        let outputCoordinator = SpeechOutputCoordinator(audioArbitrator: arbitrator)
        let player = RecordingSynthesisPlayer()
        let coordinator = VoiceSynthesisCoordinator(
            registry: SynthesisProviderRegistry(providers: [loopbackProvider]),
            player: player,
            safetyGate: SynthesisSafetyGate(isSecureEventInputEnabled: { false }),
            outputCoordinator: outputCoordinator
        )

        let speakTask = Task {
            try await coordinator.speak(
                text: "Cancel during slow readiness probe",
                privacyRoute: .localNetworkOnly,
                preferredProviderID: loopbackProvider.descriptor.id
            )
        }

        await fulfillment(of: [probeStarted], timeout: 10)
        await outputCoordinator.preemptForDictation()
        await fulfillment(of: [probeCancelled], timeout: 10)

        do {
            try await speakTask.value
            XCTFail("Expected CancellationError when preempted during readiness probe")
        } catch is CancellationError {
            // Expected.
        }

        XCTAssertEqual(synthesisPosts.value, 0, "Preempted probe must never issue synthesis POST")
        XCTAssertEqual(player.playCount, 0, "Preempted probe must never reach AVAudioSynthesisPlayer.play")
        let leaseActive = await arbitrator.isOutputLeaseActive
        XCTAssertFalse(leaseActive)
    }

    func testRapidConcurrentSpeakSupersedesSlowProbeAndPlaysOnlyLatest() async throws {
        let firstProbeStarted = expectation(description: "First slow probe started")
        let probeCalls = UnifiedLockedCounter()
        let player = RecordingSynthesisPlayer()

        let provider = SlowFirstProbeSynthesizer(
            audio: Self.makeDummyAudio(),
            probeCounter: probeCalls,
            onFirstProbeStart: { firstProbeStarted.fulfill() }
        )

        let arbitrator = VoiceAudioArbitrator.makeTestingInstance()
        let outputCoordinator = SpeechOutputCoordinator(audioArbitrator: arbitrator)
        let coordinator = VoiceSynthesisCoordinator(
            registry: SynthesisProviderRegistry(providers: [provider]),
            player: player,
            safetyGate: SynthesisSafetyGate(isSecureEventInputEnabled: { false }),
            outputCoordinator: outputCoordinator
        )

        let firstTask = Task {
            try await coordinator.speak(
                text: "First stale text",
                privacyRoute: .localNetworkOnly,
                preferredProviderID: provider.descriptor.id
            )
        }
        await fulfillment(of: [firstProbeStarted], timeout: 10)

        try await coordinator.speak(
            text: "Second latest text",
            privacyRoute: .localNetworkOnly,
            preferredProviderID: provider.descriptor.id
        )

        do {
            try await firstTask.value
            XCTFail("Expected first superseded speak to throw CancellationError")
        } catch is CancellationError {
            // Expected.
        }

        XCTAssertEqual(provider.synthesizedTexts, ["Second latest text"])
        XCTAssertEqual(player.playCount, 1)
        let leaseActive = await arbitrator.isOutputLeaseActive
        XCTAssertFalse(leaseActive)
    }

    func testArbitratorCaptureLeasePreemptsActiveVoiceSynthesisPlayback() async throws {
        let playStarted = expectation(description: "Neural playback started")
        let playStopped = expectation(description: "Neural playback stopped by capture lease preemption")
        let player = BlockingSynthesisPlayer(
            onPlayStart: { playStarted.fulfill() },
            onStop: { playStopped.fulfill() }
        )
        let provider = StubUnifiedSynthesizer(audio: Self.makeDummyAudio())
        let arbitrator = VoiceAudioArbitrator.makeTestingInstance()
        let outputCoordinator = SpeechOutputCoordinator(audioArbitrator: arbitrator)
        let coordinator = VoiceSynthesisCoordinator(
            registry: SynthesisProviderRegistry(providers: [provider]),
            player: player,
            safetyGate: SynthesisSafetyGate(isSecureEventInputEnabled: { false }),
            outputCoordinator: outputCoordinator
        )

        let speakTask = Task {
            try await coordinator.speak(
                text: "Active neural playback",
                privacyRoute: .localNetworkOnly,
                preferredProviderID: provider.descriptor.id
            )
        }
        await fulfillment(of: [playStarted], timeout: 10)

        let captureLease = try await arbitrator.acquireCaptureLease(
            for: SessionGeneration(rawValue: 99),
            playStartCue: false
        )
        await fulfillment(of: [playStopped], timeout: 10)

        do {
            try await speakTask.value
            XCTFail("Expected CancellationError when capture lease preempted neural playback")
        } catch is CancellationError {
            // Expected.
        }

        let isCaptureActive = await arbitrator.isCaptureLeaseActive
        let isOutputActive = await arbitrator.isOutputLeaseActive
        XCTAssertTrue(isCaptureActive)
        XCTAssertFalse(isOutputActive)

        await arbitrator.releaseCaptureLease(captureLease)
    }

    func testFinishOutputSessionWithStaleExpectedGenerationPreservesNewerSameEngineClaimAndLease() async throws {
        let arbitrator = VoiceAudioArbitrator.makeTestingInstance()
        let outputCoordinator = SpeechOutputCoordinator(audioArbitrator: arbitrator)
        let engine = StubSpeechOutputEngine()

        let firstClaim = await outputCoordinator.claimGeneration(for: engine)
        let firstLease = try await outputCoordinator.acquireOutputLease(
            for: firstClaim.generation,
            engine: engine
        )

        // The same engine claims a newer generation and acquires its own OutputLease.
        let secondClaim = await outputCoordinator.claimGeneration(for: engine)
        XCTAssertEqual(secondClaim.previousLease, firstLease)
        await outputCoordinator.releaseOutputLease(firstLease)
        let secondLease = try await outputCoordinator.acquireOutputLease(
            for: secondClaim.generation,
            engine: engine
        )

        // A stale cleanup for the older session (even with a higher minimumGeneration) must not
        // advance generation, release the newer OutputLease, or clear activeEngine ownership.
        let staleMinimum = SessionGeneration(rawValue: secondClaim.generation.rawValue + 5)
        await outputCoordinator.finishOutputSession(
            for: engine,
            expectedGeneration: firstClaim.generation,
            minimumGeneration: staleMinimum
        )

        let generationAfterStaleFinish = await outputCoordinator.currentGeneration
        let isCurrentAfterStaleFinish = await outputCoordinator.isCurrentGeneration(secondClaim.generation)
        let hasActiveLeaseAfterStaleFinish = await outputCoordinator.hasActiveLease(for: engine)
        let arbitratorLeaseActive = await arbitrator.isOutputLeaseActive
        let activeLeaseGen = await outputCoordinator.activeLeaseGeneration

        XCTAssertEqual(generationAfterStaleFinish, secondClaim.generation)
        XCTAssertTrue(isCurrentAfterStaleFinish)
        XCTAssertTrue(hasActiveLeaseAfterStaleFinish)
        XCTAssertTrue(arbitratorLeaseActive)
        XCTAssertEqual(activeLeaseGen, secondLease.generation)

        // Dictation preemption must still find the active engine and release its OutputLease.
        await outputCoordinator.preemptForDictation()
        let leaseAfterPreempt = await arbitrator.isOutputLeaseActive
        XCTAssertEqual(engine.preemptedReasons, [.dictation])
        XCTAssertFalse(leaseAfterPreempt)
    }

    private static func makeDummyAudio() -> SynthesizedAudio {
        SynthesizedAudio(
            data: Data([0, 0, 0, 0]),
            format: .pcm16(sampleRate: 24_000, channels: 1),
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
}

private final class StubUnifiedSynthesizer: SpeechSynthesizer, @unchecked Sendable {
    let descriptor = SynthesisProviderDescriptor(
        id: SynthesisProviderRegistry.ProviderID.localNeuralTTS,
        displayName: "Local Neural TTS",
        modelVersion: "kokoro",
        privacyRoute: .localNetworkOnly
    )
    private let audio: SynthesizedAudio

    init(audio: SynthesizedAudio) {
        self.audio = audio
    }

    func probe() async -> ProviderReadiness {
        .ready(ProviderEvidence(providerID: descriptor.id, modelVersion: "kokoro"))
    }

    func availableVoices() async -> [SynthesisVoiceDescriptor] { [] }

    func synthesize(_ request: SynthesisRequest) async throws -> SynthesizedAudio {
        _ = request
        return audio
    }

    func cancel(sessionID: VoiceSessionID) async {
        _ = sessionID
    }
}

private final class SlowFirstProbeSynthesizer: SpeechSynthesizer, @unchecked Sendable {
    let descriptor = SynthesisProviderDescriptor(
        id: SynthesisProviderRegistry.ProviderID.localNeuralTTS,
        displayName: "Local Neural TTS",
        modelVersion: "kokoro",
        privacyRoute: .localNetworkOnly
    )
    private let audio: SynthesizedAudio
    private let probeCounter: UnifiedLockedCounter
    private let onFirstProbeStart: @Sendable () -> Void
    private let lock = NSLock()
    private var texts: [String] = []

    var synthesizedTexts: [String] {
        lock.lock()
        defer { lock.unlock() }
        return texts
    }

    init(
        audio: SynthesizedAudio,
        probeCounter: UnifiedLockedCounter,
        onFirstProbeStart: @escaping @Sendable () -> Void
    ) {
        self.audio = audio
        self.probeCounter = probeCounter
        self.onFirstProbeStart = onFirstProbeStart
    }

    func probe() async -> ProviderReadiness {
        let attempt = probeCounter.incrementAndGet()
        if attempt == 1 {
            onFirstProbeStart()
            do {
                try await Task.sleep(nanoseconds: 2_000_000_000)
            } catch {
                return .temporarilyUnavailable(retryAfterSeconds: nil, reason: .endpointUnreachable)
            }
        }
        return .ready(ProviderEvidence(providerID: descriptor.id, modelVersion: "kokoro"))
    }

    func availableVoices() async -> [SynthesisVoiceDescriptor] { [] }

    func synthesize(_ request: SynthesisRequest) async throws -> SynthesizedAudio {
        lock.lock()
        texts.append(request.text)
        lock.unlock()
        return audio
    }

    func cancel(sessionID: VoiceSessionID) async {
        _ = sessionID
    }
}

private final class BlockingSynthesisPlayer: SynthesisPlaybackEngine, @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Error>?
    private let onPlayStart: @Sendable () -> Void
    private let onStop: @Sendable () -> Void

    init(
        onPlayStart: @escaping @Sendable () -> Void,
        onStop: @escaping @Sendable () -> Void
    ) {
        self.onPlayStart = onPlayStart
        self.onStop = onStop
    }

    func play(_ audio: SynthesizedAudio) async throws {
        _ = audio
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                lock.lock()
                continuation = cont
                lock.unlock()
                onPlayStart()
            }
        } onCancel: {
            self.finish(with: CancellationError())
        }
    }

    func stop() async {
        finish(with: CancellationError())
    }

    private func finish(with error: Error) {
        let cont: CheckedContinuation<Void, Error>? = {
            lock.lock()
            defer { lock.unlock() }
            let current = continuation
            continuation = nil
            return current
        }()
        if let cont {
            onStop()
            cont.resume(throwing: error)
        }
    }
}

private final class RecordingSynthesisPlayer: SynthesisPlaybackEngine, @unchecked Sendable {
    private let lock = NSLock()
    private var plays = 0
    private var stops = 0

    var playCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return plays
    }

    var stopCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return stops
    }

    func play(_ audio: SynthesizedAudio) async throws {
        _ = audio
        lock.lock()
        plays += 1
        lock.unlock()
    }

    func stop() async {
        lock.lock()
        stops += 1
        lock.unlock()
    }
}

private final class UnifiedLockedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    var value: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }

    func increment() {
        lock.lock()
        count += 1
        lock.unlock()
    }

    func incrementAndGet() -> Int {
        lock.lock()
        defer { lock.unlock() }
        count += 1
        return count
    }
}

private final class StubSpeechOutputEngine: SpeechOutputEngine, @unchecked Sendable {
    private let lock = NSLock()
    private var reasons: [SpeechOutputPreemptionReason] = []

    var preemptedReasons: [SpeechOutputPreemptionReason] {
        lock.lock()
        defer { lock.unlock() }
        return reasons
    }

    func preemptSpeechOutput(
        upTo maxGeneration: SessionGeneration?,
        reason: SpeechOutputPreemptionReason
    ) async {
        _ = maxGeneration
        lock.lock()
        reasons.append(reason)
        lock.unlock()
    }
}
