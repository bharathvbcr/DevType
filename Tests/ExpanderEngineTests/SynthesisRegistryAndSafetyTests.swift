import Foundation
import XCTest
@testable import ExpanderEngine

final class SynthesisRegistryAndSafetyTests: XCTestCase {
    func testRegistryEnforcesPrivacyRouteAndRefusesLoopbackWhenOnDeviceOnly() async {
        let localLoopback = StubSpeechSynthesizer(
            descriptor: SynthesisProviderDescriptor(
                id: SynthesisProviderRegistry.ProviderID.localNeuralTTS,
                displayName: "Local Neural TTS",
                modelVersion: "kokoro",
                privacyRoute: .localNetworkOnly
            ),
            readiness: .ready(ProviderEvidence(
                providerID: SynthesisProviderRegistry.ProviderID.localNeuralTTS,
                modelVersion: "kokoro"
            ))
        )
        let onDeviceFloor = StubSpeechSynthesizer(
            descriptor: SynthesisProviderDescriptor(
                id: SynthesisProviderRegistry.ProviderID.appleSpeechSynthesis,
                displayName: "Apple Speech Synthesis",
                modelVersion: "system",
                privacyRoute: .onDeviceOnly
            ),
            readiness: .ready(ProviderEvidence(
                providerID: SynthesisProviderRegistry.ProviderID.appleSpeechSynthesis,
                modelVersion: "system"
            ))
        )

        let registry = SynthesisProviderRegistry(providers: [localLoopback, onDeviceFloor])

        // 1. Available providers under .onDeviceOnly must exclude .localNetworkOnly
        let onDeviceAvailable = await registry.availableProviders(for: .onDeviceOnly)
        XCTAssertEqual(
            onDeviceAvailable.map(\.descriptor.id),
            [SynthesisProviderRegistry.ProviderID.appleSpeechSynthesis]
        )

        // 2. Resolving loopback provider under .onDeviceOnly must fail closed, never widen route
        let refused = await registry.resolveActiveSynthesizer(
            preferredID: SynthesisProviderRegistry.ProviderID.localNeuralTTS,
            privacyRoute: .onDeviceOnly,
            allowOnDeviceFallback: true
        )
        XCTAssertNil(refused.synthesizer)
        XCTAssertEqual(refused.failure?.stage, .synthesis)
        XCTAssertEqual(refused.failure?.code, .noReadyProvider)

        // 3. Resolving loopback provider under .localNetworkOnly succeeds
        let permitted = await registry.resolveActiveSynthesizer(
            preferredID: SynthesisProviderRegistry.ProviderID.localNeuralTTS,
            privacyRoute: .localNetworkOnly
        )
        XCTAssertEqual(
            permitted.synthesizer?.descriptor.id,
            SynthesisProviderRegistry.ProviderID.localNeuralTTS
        )
        XCTAssertNil(permitted.failure)
    }

    func testDirectExecutionResolutionSkipsProbeAndEnforcesPrivacyRouteFailClosed() async {
        let probeCounter = SafetyLockedCounter()
        let localLoopback = ProbeCountingSynthesizer(
            descriptor: SynthesisProviderDescriptor(
                id: SynthesisProviderRegistry.ProviderID.localNeuralTTS,
                displayName: "Local Neural TTS",
                modelVersion: "kokoro",
                privacyRoute: .localNetworkOnly
            ),
            readiness: .temporarilyUnavailable(retryAfterSeconds: 5.0, reason: .endpointUnreachable),
            probeCounter: probeCounter
        )
        let onDeviceFloor = ProbeCountingSynthesizer(
            descriptor: SynthesisProviderDescriptor(
                id: SynthesisProviderRegistry.ProviderID.appleSpeechSynthesis,
                displayName: "Apple Speech Synthesis",
                modelVersion: "system",
                privacyRoute: .onDeviceOnly
            ),
            readiness: .ready(ProviderEvidence(
                providerID: SynthesisProviderRegistry.ProviderID.appleSpeechSynthesis,
                modelVersion: "system"
            )),
            probeCounter: probeCounter
        )
        let registry = SynthesisProviderRegistry(providers: [localLoopback, onDeviceFloor])

        // 1. Direct execution resolves loopback provider without calling probe()
        let direct = await registry.resolveSynthesizerForExecution(
            preferredID: SynthesisProviderRegistry.ProviderID.localNeuralTTS,
            privacyRoute: .localNetworkOnly,
            allowOnDeviceFallback: false
        )
        XCTAssertEqual(direct.synthesizer?.descriptor.id, SynthesisProviderRegistry.ProviderID.localNeuralTTS)
        XCTAssertNil(direct.failure)
        XCTAssertEqual(probeCounter.value, 0, "Hot-path execution resolution must never call probe()")

        // 2. Direct execution still fails closed when caller requires .onDeviceOnly
        let refused = await registry.resolveSynthesizerForExecution(
            preferredID: SynthesisProviderRegistry.ProviderID.localNeuralTTS,
            privacyRoute: .onDeviceOnly,
            allowOnDeviceFallback: true
        )
        XCTAssertNil(refused.synthesizer)
        XCTAssertEqual(refused.failure?.code, .noReadyProvider)
        XCTAssertEqual(refused.failure?.userAction, .retryWithOtherProvider)
        XCTAssertEqual(probeCounter.value, 0)

        // 3. Direct execution refuses unregistered providers
        let missing = await registry.resolveSynthesizerForExecution(
            preferredID: "missing.provider",
            privacyRoute: .localNetworkOnly,
            allowOnDeviceFallback: true
        )
        XCTAssertNil(missing.synthesizer)
        XCTAssertEqual(missing.failure?.code, .noReadyProvider)
        XCTAssertEqual(probeCounter.value, 0)
    }

    func testLocalNeuralBackendRefusesActiveSecureEventInputBeforeChunkingOrHTTP() async {
        let transportCalls = SafetyLockedCounter()
        let secureGate = SynthesisSafetyGate(isSecureEventInputEnabled: { true })
        let loopbackProvider = LocalNeuralTTSProvider(
            endpointURL: URL(string: "http://127.0.0.1:8880/v1/audio/speech")!,
            safetyGate: secureGate,
            transport: { _, _ in
                transportCalls.increment()
                throw URLError(.badServerResponse)
            }
        )
        let backend = LocalNeuralTTSSynthesisBackend(
            registry: SynthesisProviderRegistry(providers: [loopbackProvider]),
            player: StubSynthesisPlayer(),
            safetyGate: secureGate,
            modelProvider: { "kokoro" },
            voiceProvider: { "af_heart" }
        )

        let failedExpectation = expectation(description: "Secure input refusal emitted")
        let capturedFailure = SafetyLockedBox<SpeechSynthesisFailure>()
        backend.setEventHandler { _, _, event in
            if case .didFail(let failure) = event {
                capturedFailure.set(failure)
                failedExpectation.fulfill()
            }
        }

        let started = backend.speak(
            text: "First sentence. Second sentence.",
            voiceIdentifier: "",
            rate: 0.5,
            pitchMultiplier: 1.0,
            volume: 1.0,
            privacyRoute: .localNetworkOnly,
            generation: SessionGeneration(rawValue: 1)
        )
        XCTAssertTrue(started)
        await fulfillment(of: [failedExpectation], timeout: 10)
        XCTAssertEqual(capturedFailure.value, .secureInputActive)
        XCTAssertEqual(transportCalls.value, 0, "Secure Event Input must block before any HTTP request")
    }

    func testSecretModelAndSecretSnippetAreRefusedBeforeLoopbackRequest() async {
        let transportCalls = SafetyLockedCounter()
        let loopbackProvider = LocalNeuralTTSProvider(
            endpointURL: URL(string: "http://127.0.0.1:8880/v1/audio/speech")!,
            safetyGate: SynthesisSafetyGate(isSecureEventInputEnabled: { false }),
            transport: { _, _ in
                transportCalls.increment()
                throw URLError(.badServerResponse)
            }
        )
        let registry = SynthesisProviderRegistry(providers: [loopbackProvider])
        let player = StubSynthesisPlayer()
        let backend = LocalNeuralTTSSynthesisBackend(
            registry: registry,
            player: player,
            modelProvider: { "kokoro" },
            voiceProvider: { "af_heart" }
        )
        let coordinator = SpeechSynthesisCoordinator(
            backend: backend,
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { false }),
            audioArbitrator: VoiceAudioArbitrator.makeTestingInstance(),
            isEnabledProvider: { true }
        )

        // 1. SecretModel refusal
        let secret = SecretModel(title: "Production API Key")
        do {
            _ = try await coordinator.speak(secret: secret)
            XCTFail("SecretModel must always be refused")
        } catch let failure as SpeechSynthesisFailure {
            XCTAssertEqual(failure, .secretRefused)
        } catch {
            XCTFail("Expected SpeechSynthesisFailure, got \(error)")
        }

        // 2. SnippetModel with isSecret == true refusal
        let secretSnippet = SnippetModel(
            title: "DB Password",
            triggerKeyword: ";dbpw",
            replacementText: "ignored",
            isSecret: true
        )
        do {
            _ = try await coordinator.speak(snippet: secretSnippet, privacyRoute: .localNetworkOnly)
            XCTFail("Secret snippet must always be refused before loopback request")
        } catch let failure as SpeechSynthesisFailure {
            XCTAssertEqual(failure, .secretRefused)
        } catch {
            XCTFail("Expected SpeechSynthesisFailure, got \(error)")
        }

        XCTAssertEqual(transportCalls.value, 0, "No loopback request may ever be built for secrets")
    }

    func testActiveSecureEventInputIsRefusedBeforeLoopbackRequest() async {
        let transportCalls = SafetyLockedCounter()
        let secureGate = SynthesisSafetyGate(isSecureEventInputEnabled: { true })
        let loopbackProvider = LocalNeuralTTSProvider(
            endpointURL: URL(string: "http://127.0.0.1:8880/v1/audio/speech")!,
            safetyGate: secureGate,
            transport: { _, _ in
                transportCalls.increment()
                throw URLError(.badServerResponse)
            }
        )

        do {
            _ = try await loopbackProvider.synthesize(SynthesisRequest(text: "Normal snippet"))
            XCTFail("Active Secure Event Input must refuse synthesis before HTTP request")
        } catch let failure as VoiceFailure {
            XCTAssertEqual(failure.stage, .synthesis)
            XCTAssertEqual(failure.code, .secureInputActive)
        } catch {
            XCTFail("Expected VoiceFailure, got \(error)")
        }
        XCTAssertEqual(transportCalls.value, 0)
    }

    /// `speak` used to start its task before recording the request as current. A task that ran first
    /// took itself for a stale one and stopped, so nothing was heard and nothing was reported.
    func testEveryAcceptedRequestReportsAnOutcomeHoweverSoonItsTaskRuns() async {
        let backend = LocalNeuralTTSSynthesisBackend(
            registry: SynthesisProviderRegistry(providers: []),
            player: StubSynthesisPlayer(),
            modelProvider: { "kokoro" },
            voiceProvider: { "af_heart" }
        )
        let (outcomes, report) = AsyncStream<SessionGeneration>.makeStream()
        backend.setEventHandler { generation, _, _ in report.yield(generation) }

        var silent = 0
        for value in 1...Self.startRaceAttempts {
            let generation = SessionGeneration(rawValue: UInt64(value))
            XCTAssertTrue(backend.speak(
                text: "Hello", voiceIdentifier: "", rate: 0.5, pitchMultiplier: 1, volume: 1,
                privacyRoute: .localNetworkOnly, generation: generation
            ))
            let timeout = Task {
                try await Task.sleep(nanoseconds: 2_000_000_000)
                report.yield(SessionGeneration(rawValue: 0))
            }
            for await reported in outcomes {
                if reported.rawValue == 0 { silent += 1 }
                if reported.rawValue == 0 || reported == generation { break }
            }
            timeout.cancel()
            if silent > 0 { break }
        }
        XCTAssertEqual(silent, 0, "an accepted request ended without an outcome")
    }

    private static let startRaceAttempts = 3_000

    func testCancelActiveSynthesisAbortsInFlightHTTPRequestAndStopsPlayback() async {
        let requestStarted = expectation(description: "Synthesis HTTP request started")
        let requestCancelled = expectation(description: "Synthesis HTTP request cancelled")
        let getRequests = SafetyLockedCounter()

        let loopbackProvider = LocalNeuralTTSProvider(
            endpointURL: URL(string: "http://127.0.0.1:8880/v1/audio/speech")!,
            safetyGate: SynthesisSafetyGate(isSecureEventInputEnabled: { false }),
            transport: { request, _ in
                if request.httpMethod == "GET" {
                    getRequests.increment()
                    let notFound = HTTPURLResponse(
                        url: request.url!,
                        statusCode: 404,
                        httpVersion: "HTTP/1.1",
                        headerFields: nil
                    )!
                    return (Data(), notFound)
                }
                requestStarted.fulfill()
                do {
                    try await Task.sleep(nanoseconds: 5_000_000_000)
                } catch {
                    requestCancelled.fulfill()
                    throw CancellationError()
                }
                throw URLError(.timedOut)
            }
        )

        let registry = SynthesisProviderRegistry(providers: [loopbackProvider])
        let player = StubSynthesisPlayer()
        let backend = LocalNeuralTTSSynthesisBackend(
            registry: registry,
            player: player,
            safetyGate: SynthesisSafetyGate(isSecureEventInputEnabled: { false }),
            modelProvider: { "kokoro" },
            voiceProvider: { "af_heart" }
        )
        let coordinator = SpeechSynthesisCoordinator(
            backend: backend,
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { false }),
            audioArbitrator: VoiceAudioArbitrator.makeTestingInstance(),
            isEnabledProvider: { true }
        )

        _ = try? await coordinator.speak(
            "Cancel me when dictation starts",
            privacyRoute: .localNetworkOnly
        )

        await fulfillment(of: [requestStarted], timeout: 10)
        await coordinator.stop()
        await fulfillment(of: [requestCancelled], timeout: 10)
        XCTAssertEqual(getRequests.value, 0, "Hot-path synthesis must send zero GET /v1/models probes")
        XCTAssertGreaterThanOrEqual(player.stopCount, 1)
    }
}

private final class ProbeCountingSynthesizer: SpeechSynthesizer, @unchecked Sendable {
    let descriptor: SynthesisProviderDescriptor
    let readiness: ProviderReadiness
    let probeCounter: SafetyLockedCounter

    init(
        descriptor: SynthesisProviderDescriptor,
        readiness: ProviderReadiness,
        probeCounter: SafetyLockedCounter
    ) {
        self.descriptor = descriptor
        self.readiness = readiness
        self.probeCounter = probeCounter
    }

    func probe() async -> ProviderReadiness {
        probeCounter.increment()
        return readiness
    }

    func availableVoices() async -> [SynthesisVoiceDescriptor] { [] }

    func synthesize(_ request: SynthesisRequest) async throws -> SynthesizedAudio {
        _ = request
        throw VoiceFailure(stage: .synthesis, code: .noReadyProvider, providerID: descriptor.id)
    }

    func cancel(sessionID: VoiceSessionID) async {
        _ = sessionID
    }
}

private final class SafetyLockedBox<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: T?

    var value: T? {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }

    func set(_ newValue: T) {
        lock.lock()
        storage = newValue
        lock.unlock()
    }
}

private final class StubSpeechSynthesizer: SpeechSynthesizer, @unchecked Sendable {
    let descriptor: SynthesisProviderDescriptor
    let readiness: ProviderReadiness

    init(descriptor: SynthesisProviderDescriptor, readiness: ProviderReadiness) {
        self.descriptor = descriptor
        self.readiness = readiness
    }

    func probe() async -> ProviderReadiness { readiness }
    func availableVoices() async -> [SynthesisVoiceDescriptor] { [] }
    func synthesize(_ request: SynthesisRequest) async throws -> SynthesizedAudio {
        throw VoiceFailure(stage: .synthesis, code: .noReadyProvider, providerID: descriptor.id)
    }

    func cancel(sessionID: VoiceSessionID) async {}
}

private final class StubSynthesisPlayer: SynthesisPlaybackEngine, @unchecked Sendable {
    private let lock = NSLock()
    private var stops = 0

    var stopCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return stops
    }

    func play(_ audio: SynthesizedAudio) async throws {}
    func stop() async {
        stopImmediately()
    }

    func stopImmediately() {
        lock.lock()
        stops += 1
        lock.unlock()
    }
}

private final class SafetyLockedCounter: @unchecked Sendable {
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
}
