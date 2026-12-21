import CryptoKit
import Foundation
import LocalLLMRuntime
import XCTest
@testable import ExpanderEngine

final class AIDualLaneExecutionTests: XCTestCase {

    // MARK: - Helpers

    private actor RecordingLaneBackend: AITransformBackend {
        nonisolated let backendID: String
        private(set) var prewarmCalls: [(lane: AITransformLane, kind: AITransformKind)] = []
        private(set) var transformCalls: [(lane: AITransformLane, kind: AITransformKind, input: String)] = []
        private(set) var cancelSpeculativeCalls = 0
        private let speculativeDelayNanoseconds: UInt64

        init(
            backendID: String = "test.recording.lane.backend",
            speculativeDelayNanoseconds: UInt64 = 0
        ) {
            self.backendID = backendID
            self.speculativeDelayNanoseconds = speculativeDelayNanoseconds
        }

        func availability() async -> AIModelAvailability {
            .available
        }

        func prewarm(
            lane: AITransformLane,
            kind: AITransformKind,
            customInstructions _: String?
        ) async {
            prewarmCalls.append((lane: lane, kind: kind))
        }

        func cancelSpeculative() async {
            cancelSpeculativeCalls += 1
        }

        nonisolated func transformStreaming(
            lane: AITransformLane,
            kind: AITransformKind,
            input: String,
            customInstructions _: String?,
            after previous: AITransformDiscardHandle?,
            onPartial _: (@Sendable (String?) -> Void)?,
            completionQueue: DispatchQueue,
            completion: @escaping @Sendable (Result<String, AITransformError>) -> Void
        ) -> AITransformDiscardHandle {
            let once = AITransformOnceCompletion(queue: completionQueue, handler: completion)
            let handle = AITransformDiscardHandle(once: once)
            let delayNs = speculativeDelayNanoseconds
            let task = Task {
                await previous?.settled()
                await self.recordTransform(lane: lane, kind: kind, input: input)
                if lane == .speculative, delayNs > 0 {
                    do {
                        try await Task.sleep(nanoseconds: delayNs)
                    } catch {
                        once.complete(.failure(.discarded))
                        return
                    }
                }
                guard !Task.isCancelled else {
                    once.complete(.failure(.discarded))
                    return
                }
                once.complete(.success("\(lane.rawValue):\(input)"))
            }
            handle.attach(task)
            return handle
        }

        private func recordTransform(lane: AITransformLane, kind: AITransformKind, input: String) {
            transformCalls.append((lane: lane, kind: kind, input: input))
        }
    }

    private final class MutableClock: @unchecked Sendable {
        private let lock = UnfairLock()
        private var currentNanoseconds: UInt64

        init(initialNanoseconds: UInt64 = 10_000_000_000) {
            self.currentNanoseconds = initialNanoseconds
        }

        func now() -> UInt64 {
            lock.withLock { currentNanoseconds }
        }

        func advance(byNanoseconds delta: UInt64) {
            lock.withLock {
                currentNanoseconds &+= delta
            }
        }
    }

    private final class DualLaneHTTPProtocol: URLProtocol {
        nonisolated(unsafe) static var handler: ((URLRequest) throws -> (HTTPURLResponse, Data))?

        override class func canInit(with _: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            guard let handler = Self.handler else {
                client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
                return
            }
            do {
                let (response, data) = try handler(request)
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: data)
                client?.urlProtocolDidFinishLoading(self)
            } catch {
                client?.urlProtocol(self, didFailWithError: error)
            }
        }

        override func stopLoading() {}
    }

    private final class SlowTokenEmbeddedEngine: LocalLLMRuntimeEngine, @unchecked Sendable {
        private let lock = UnfairLock()
        private var loaded = false
        private var modelPath: String?
        private var ctxSize = 4_096
        private var generateCallCount = 0

        func isLibraryAvailable() -> Bool { true }

        func isLoaded() async -> Bool {
            lock.withLock { loaded }
        }

        func loadedModelPath() async -> String? {
            lock.withLock { modelPath }
        }

        func contextSize() async -> Int {
            lock.withLock { ctxSize }
        }

        func loadModel(at path: URL, contextSize: Int) async throws {
            lock.withLock {
                loaded = true
                modelPath = path.path
                ctxSize = contextSize
            }
        }

        func unloadModel() async {
            lock.withLock {
                loaded = false
                modelPath = nil
            }
        }

        func generate(
            prompt _: String,
            config _: LocalLLMGenerationConfig,
            onToken: @escaping @Sendable (String) -> Void
        ) async throws -> String {
            let callIndex: Int = lock.withLock {
                generateCallCount += 1
                return generateCallCount
            }
            if callIndex == 1 {
                var out = ""
                for step in 0..<200 {
                    try Task.checkCancellation()
                    let piece = "spec-\(step) "
                    out += piece
                    onToken(piece)
                    try await Task.sleep(nanoseconds: 5_000_000)
                }
                return out
            }
            onToken("explicit-ok")
            return "explicit-ok"
        }
    }

    private func makeInstalledStorage(in directory: URL) throws -> (LocalModelStorageManager, CuratedLocalModel) {
        let payload = Data("GGUF-dual-lane-unit-tests".utf8)
        let digest = SHA256.hash(data: payload).map { String(format: "%02x", $0) }.joined()
        let url = try XCTUnwrap(URL(string: "https://huggingface.co/test/model/resolve/rev/model.gguf"))
        let model = CuratedLocalModel(
            id: "dual-lane-test-3b",
            displayName: "Dual Lane Test 3B",
            quantization: "Q4_K_M",
            parameterSummary: "3B",
            recommendedRAMGB: 8,
            byteCount: Int64(payload.count),
            contextSize: 4_096,
            downloadURL: url,
            sha256: digest,
            filename: "dual-lane-test-3b.gguf",
            isRecommended: true
        )
        let fileURL = directory.appendingPathComponent(model.filename)
        try payload.write(to: fileURL)
        let storage = LocalModelStorageManager(catalog: [model], modelsDirectory: directory)
        return (storage, model)
    }

    // MARK: - Apple Foundation Models Lane Isolation & Memory Pressure

    #if canImport(FoundationModels)
    @available(macOS 26.0, *)
    func testAppleTransformerIsolatesExplicitAndSpeculativeLanes() async {
        let transformer = AITextTransformer(observeMemoryPressure: false)

        let specAcquired = await transformer.testingAcquireFlight(lane: .speculative)
        XCTAssertTrue(specAcquired)

        // An active speculative flight must NOT block an explicit user request.
        let explicitAcquired = await transformer.testingAcquireFlight(lane: .explicit)
        XCTAssertTrue(explicitAcquired)

        // A second explicit request while one is in flight is still rejected as busy.
        let secondExplicit = await transformer.testingAcquireFlight(lane: .explicit)
        XCTAssertFalse(secondExplicit)

        await transformer.testingReleaseFlight(lane: .explicit)
        await transformer.testingReleaseFlight(lane: .speculative)
    }

    @available(macOS 26.0, *)
    func testAppleTransformerMemoryPressureEvictsSpeculativeWarmSession() async {
        let store = AIDiagnosticsStore.shared
        store.reset()

        let transformer = AITextTransformer(observeMemoryPressure: false)
        await transformer.handleMemoryPressure(source: "memoryPressureWarning")

        let hasSpecWarm = await transformer.testingHasWarmSession(lane: .speculative)
        XCTAssertFalse(hasSpecWarm)

        let evictions = store.recentMemoryPressureEvictions()
        XCTAssertTrue(
            evictions.contains {
                $0.lane == AITransformLane.speculative.rawValue && $0.source == "memoryPressureWarning"
            }
        )
    }
    #endif

    // MARK: - LocalHTTPTransformBackend Dual-Lane Preemption

    func testLocalHTTPBackendExplicitStartsImmediatelyWhileCancellingSpeculative() async {
        AIDiagnosticsStore.shared.reset()
        let endpoint = URL(string: "http://127.0.0.1:11434/api/chat")!
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [DualLaneHTTPProtocol.self]
        let session = URLSession(configuration: config)

        let requestLock = UnfairLock()
        var requestCount = 0
        DualLaneHTTPProtocol.handler = { request in
            let idx: Int = requestLock.withLock {
                requestCount += 1
                return requestCount
            }
            if idx == 1 {
                // Slow speculative request so explicit arrives while speculative is active.
                Thread.sleep(forTimeInterval: 0.15)
            }
            let payload = #"{"message":{"content":"Fixed text."},"done":true}"#
            let response = HTTPURLResponse(
                url: request.url ?? endpoint,
                statusCode: 200,
                httpVersion: nil,
                headerFields: ["Content-Type": "application/json"]
            )!
            return (response, Data(payload.utf8))
        }
        defer { DualLaneHTTPProtocol.handler = nil }

        let backend = LocalHTTPTransformBackend(
            endpointProvider: { endpoint },
            modelProvider: { "llama3.2" },
            session: session
        )

        let speculativeDone = expectation(description: "speculative settled")
        var speculativeResult: Result<String, AITransformError>?
        let speculativeHandle = backend.transformStreaming(
            lane: .speculative,
            kind: .proofread,
            input: "teh speculative draft",
            customInstructions: nil,
            after: nil,
            onPartial: nil,
            completionQueue: .global(qos: .utility)
        ) { result in
            speculativeResult = result
            speculativeDone.fulfill()
        }

        // Immediately start an explicit transform while speculative is in flight.
        let explicitDone = expectation(description: "explicit completed")
        var explicitResult: Result<String, AITransformError>?
        _ = backend.transformStreaming(
            lane: .explicit,
            kind: .proofread,
            input: "teh explicit text",
            customInstructions: nil,
            after: nil,
            onPartial: nil,
            completionQueue: .global(qos: .userInitiated)
        ) { result in
            explicitResult = result
            explicitDone.fulfill()
        }

        await fulfillment(of: [explicitDone, speculativeDone], timeout: 5.0)
        await speculativeHandle.settled()

        switch explicitResult {
        case .success(let text):
            XCTAssertEqual(text, "Fixed text.")
        case .failure(let error):
            XCTFail("Explicit request must not fail with .busy or error: \(error)")
        case nil:
            XCTFail("Expected explicit result")
        }

        if case .failure(.busy) = speculativeResult {
            XCTFail("Speculative lane must never report .busy")
        }

        let runs = AIDiagnosticsStore.shared.recentTransformRuns()
        XCTAssertTrue(runs.contains { $0.lane == AITransformLane.explicit.rawValue && $0.outcome == "success" })
    }

    // MARK: - EmbeddedLocalLLMBackend Priority Preemption

    func testEmbeddedBackendPreemptsSpeculativeAtTokenBoundaryForExplicit() async throws {
        AIDiagnosticsStore.shared.reset()
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-dual-lane-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let (storage, model) = try makeInstalledStorage(in: tempDir)
        let engine = SlowTokenEmbeddedEngine()
        let backend = EmbeddedLocalLLMBackend(
            storage: storage,
            engine: engine,
            idleTimeoutProvider: { 60.0 },
            selectedModelIDProvider: { model.id },
            observeMemoryPressure: false
        )

        let speculativeStarted = expectation(description: "speculative emitted first token")
        speculativeStarted.assertForOverFulfill = false
        let speculativeDone = expectation(description: "speculative aborted")
        var speculativeResult: Result<String, AITransformError>?

        let speculativeHandle = backend.transformStreaming(
            lane: .speculative,
            kind: .proofread,
            input: "speculative draft text",
            customInstructions: nil,
            after: nil,
            onPartial: { partial in
                if let partial, !partial.isEmpty {
                    speculativeStarted.fulfill()
                }
            },
            completionQueue: .global(qos: .utility)
        ) { result in
            speculativeResult = result
            speculativeDone.fulfill()
        }

        await fulfillment(of: [speculativeStarted], timeout: 3.0)

        let explicitDone = expectation(description: "explicit succeeded after preempting speculative")
        var explicitResult: Result<String, AITransformError>?
        _ = backend.transformStreaming(
            lane: .explicit,
            kind: .proofread,
            input: "explicit user text",
            customInstructions: nil,
            after: nil,
            onPartial: nil,
            completionQueue: .global(qos: .userInitiated)
        ) { result in
            explicitResult = result
            explicitDone.fulfill()
        }

        await fulfillment(of: [speculativeDone, explicitDone], timeout: 5.0)
        await speculativeHandle.settled()

        switch speculativeResult {
        case .failure(.discarded):
            break
        default:
            XCTFail("Expected speculative run to be discarded on preemption, got \(String(describing: speculativeResult))")
        }

        switch explicitResult {
        case .success(let output):
            XCTAssertEqual(output, "explicit-ok")
        default:
            XCTFail("Expected explicit run to succeed after preempting speculative, got \(String(describing: explicitResult))")
        }

        let cancellations = AIDiagnosticsStore.shared.recentSpeculativeCancellations()
        XCTAssertTrue(
            cancellations.contains { $0.backendID == backend.backendID && $0.reason == "explicitPreempt" }
        )
    }

    // MARK: - Router Throttling, Eligibility & Keystroke Cancellation

    func testRouterThrottlesSpeculativePrewarmToOneSecondWindowAndIsolatesExplicitPrewarm() async {
        let clock = MutableClock(initialNanoseconds: 5_000_000_000)
        let backend = RecordingLaneBackend()
        let router = AITransformRouter(
            appleBackend: backend,
            providerModeProvider: { .appleIntelligence },
            isEnabledProvider: { true },
            nowNanosecondsProvider: { clock.now() }
        )

        // First speculative prewarm fires.
        await router.prewarm(lane: .speculative, kind: .proofread)
        // Second call within 1-second window is throttled.
        clock.advance(byNanoseconds: 500_000_000)
        await router.prewarm(lane: .speculative, kind: .proofread)
        // Explicit prewarm is NOT throttled and passes `.explicit` lane.
        await router.prewarm(lane: .explicit, kind: .rewrite)
        // After 1 second elapses, speculative prewarm fires again.
        clock.advance(byNanoseconds: 600_000_000)
        await router.prewarm(lane: .speculative, kind: .proofread)

        let calls = await backend.prewarmCalls
        XCTAssertEqual(calls.count, 3)
        XCTAssertEqual(calls[0].lane, .speculative)
        XCTAssertEqual(calls[1].lane, .explicit)
        XCTAssertEqual(calls[1].kind, .rewrite)
        XCTAssertEqual(calls[2].lane, .speculative)
    }

    func testRouterSpeculativePrewarmRespectsEnablementSecureInputAndMuteFlags() async {
        let backend = RecordingLaneBackend()
        let routerDisabled = AITransformRouter(
            appleBackend: backend,
            providerModeProvider: { .appleIntelligence },
            isEnabledProvider: { false }
        )
        routerDisabled.prewarmSpeculativeIfEligible(kind: .proofread, isSecureInput: false, isMuted: false)

        let routerEnabled = AITransformRouter(
            appleBackend: backend,
            providerModeProvider: { .appleIntelligence },
            isEnabledProvider: { true }
        )
        routerEnabled.prewarmSpeculativeIfEligible(kind: .proofread, isSecureInput: true, isMuted: false)
        routerEnabled.prewarmSpeculativeIfEligible(kind: .proofread, isSecureInput: false, isMuted: true)

        try? await Task.sleep(nanoseconds: 50_000_000)
        let calls = await backend.prewarmCalls
        XCTAssertTrue(calls.isEmpty, "Speculative prewarm must not fire when disabled, secure, or muted")
    }

    func testRouterKeystrokeCancelsActiveSpeculativeTaskWithoutBlocking() async {
        AIDiagnosticsStore.shared.reset()
        let backend = RecordingLaneBackend(speculativeDelayNanoseconds: 5_000_000_000)
        let router = AITransformRouter(
            appleBackend: backend,
            providerModeProvider: { .appleIntelligence },
            isEnabledProvider: { true }
        )

        let done = expectation(description: "speculative cancelled by keystroke")
        var outcome: Result<String, AITransformError>?
        let handle = router.transformStreaming(
            lane: .speculative,
            kind: .proofread,
            input: "in-flight speculative text",
            onPartial: nil,
            completionQueue: .global(qos: .utility)
        ) { result in
            outcome = result
            done.fulfill()
        }

        // Synchronous, non-blocking keystroke cancellation.
        router.cancelSpeculativeOnKeystroke(reason: "keystroke")

        await fulfillment(of: [done], timeout: 2.0)
        await handle.settled()

        if case .failure(.discarded) = outcome {
            // Expected.
        } else {
            XCTFail("Expected .discarded after keystroke cancel, got \(String(describing: outcome))")
        }

        let cancellations = AIDiagnosticsStore.shared.recentSpeculativeCancellations()
        XCTAssertTrue(cancellations.contains { $0.reason == "keystroke" })
    }

    // MARK: - Diagnostics Content-Free Per-Lane Telemetry

    func testDiagnosticsStoreRecordsLaneCancellationsAndEvictionsWithoutUserText() {
        let store = AIDiagnosticsStore()
        let secret = "super-secret-draft-text"

        store.recordTransformRun(
            AIDiagnosticsStore.TransformRun(
                kind: "proofread",
                outcome: "discarded",
                elapsedMilliseconds: 18,
                lane: "speculative",
                inputCharacters: secret.count,
                outputCharacters: 0
            )
        )
        store.recordTransformRun(
            AIDiagnosticsStore.TransformRun(
                kind: "proofread",
                outcome: "success",
                elapsedMilliseconds: 240,
                timeToFirstTokenMilliseconds: 80,
                lane: "invalid/\(secret)",
                inputCharacters: secret.count,
                outputCharacters: 20
            )
        )
        store.recordSpeculativeCancellation(
            AIDiagnosticsStore.SpeculativeCancellation(
                reason: "keystroke",
                latencyMilliseconds: 2,
                backendID: "devtype.ai.router"
            )
        )
        store.recordMemoryPressureEviction(
            AIDiagnosticsStore.MemoryPressureEviction(
                source: "memoryPressureWarning",
                lane: "speculative",
                backendID: "apple.foundationModels"
            )
        )

        let runs = store.recentTransformRuns()
        XCTAssertEqual(runs.count, 2)
        XCTAssertEqual(runs[0].lane, "speculative")
        XCTAssertEqual(runs[1].lane, "explicit", "Unknown lane labels must sanitize to 'explicit'")

        let iso = ISO8601DateFormatter()
        let report = store.diagnosticLines(
            enabled: true,
            availability: "available",
            localeNote: nil,
            iso: iso
        ).joined(separator: "\n")

        XCTAssertFalse(report.contains(secret))
        XCTAssertTrue(report.contains("lane=explicit"))
        XCTAssertTrue(report.contains("Speculative cancellations: 1"))
        XCTAssertTrue(report.contains("Speculative memory evictions: 1"))

        store.reset()
        XCTAssertTrue(store.recentSpeculativeCancellations().isEmpty)
        XCTAssertTrue(store.recentMemoryPressureEvictions().isEmpty)
    }
}
