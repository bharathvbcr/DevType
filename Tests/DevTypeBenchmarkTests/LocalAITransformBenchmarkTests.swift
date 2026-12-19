import BenchmarkTestSupport
import Foundation
import XCTest
@testable import ExpanderEngine

/// Deterministic loopback `DEVTYPE_BENCH` benchmarks for local HTTP LLM readiness probes,
/// interactive probe fallback ceilings, and NDJSON streaming transforms on macOS 14+.
///
/// Set `DEVTYPE_BENCH=1` to run:
/// ```sh
/// DEVTYPE_BENCH=1 ./Scripts/run-benchmarks.sh --filter LocalAITransformBenchmarkTests
/// ```
///
/// Hermetic and offline: uses an in-process `URLProtocol` loopback stub and mock probe backend
/// so release CI gates catch probe-stall regressions and streaming parser overhead without
/// requiring live Ollama weights.
final class LocalAITransformBenchmarkTests: XCTestCase {
    private static let suiteName = "LocalAITransformBenchmarkTests"
    private static let interactiveFallbackCeilingMs: Double = 600.0
    private static let healthyProbeCeilingMs: Double = 100.0
    private static let loopbackStreamingTTFTCeilingMs: Double = 150.0
    private static let loopbackStreamingTotalCeilingMs: Double = 300.0

    private var savedRemovesMarkdown = true

    override func setUp() {
        super.setUp()
        savedRemovesMarkdown = AIPreferences.removesMarkdown
        AIPreferences.removesMarkdown = true
        LocalBenchStubURLProtocol.reset()
    }

    override func tearDown() {
        LocalBenchStubURLProtocol.reset()
        AIPreferences.removesMarkdown = savedRemovesMarkdown
        super.tearDown()
    }

    private func makeStubSession() -> URLSession {
        let config = LocalEndpointSecurity.makeSessionConfiguration()
        config.protocolClasses = [LocalBenchStubURLProtocol.self]
        return URLSession(
            configuration: config,
            delegate: LocalEndpointURLSessionDelegate(),
            delegateQueue: nil
        )
    }

    /// Measures `AITransformRouter.refreshedAvailability(interactiveBudget:)` against a stalled
    /// local backend and verifies the interactive fallback returns within the 400 ms budget
    /// (plus scheduling headroom) instead of blocking for the 2.0 s probe timeout.
    func testInteractiveProbeFallbackCeilingBenchmark() async throws {
        try BenchmarkGate.requireBenchMode()
        let endpoint = try XCTUnwrap(URL(string: "http://127.0.0.1:11434/api/chat"))

        let rounds = 2
        var bestMs = Double.infinity
        for _ in 0..<rounds {
            let gate = BenchProbeGate()
            let backend = StalledBenchBackend {
                await gate.wait()
                return .available
            }
            let router = AITransformRouter(
                appleBackend: nil,
                localBackend: backend,
                providerModeProvider: { .localLLM },
                endpointProvider: { endpoint },
                isEnabledProvider: { true }
            )

            let startedAt = DispatchTime.now().uptimeNanoseconds
            let result = await router.refreshedAvailability(
                interactiveBudget: AITransformRouter.defaultInteractiveProbeBudget
            )
            let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds &- startedAt) / 1_000_000.0
            XCTAssertEqual(result, .unavailable(.localServerStillChecking))
            bestMs = min(bestMs, elapsedMs)

            // Release the background probe so it finishes cleanly and populates the cache.
            await gate.release()
            let cacheDeadline = Date().addingTimeInterval(2.0)
            while router.synchronousAvailability() != .available, Date() < cacheDeadline {
                try await Task.sleep(nanoseconds: 5_000_000)
            }
            XCTAssertEqual(router.synchronousAvailability(), .available)
        }

        BenchmarkGate.recordMetric(
            id: "local_ai.interactive_probe_fallback",
            suite: Self.suiteName,
            measuredMs: bestMs,
            ceilingMs: Self.interactiveFallbackCeilingMs,
            label: "Local AI interactive probe fallback under 400 ms budget"
        )
        let verdict = BenchmarkGate.verdict(
            measuredMs: bestMs,
            ceilingMs: Self.interactiveFallbackCeilingMs
        )
        if !verdict.passed {
            XCTFail(String(
                format: "Interactive probe fallback %.2f ms exceeds ceiling %.0f ms",
                bestMs,
                Self.interactiveFallbackCeilingMs
            ))
        }
    }

    /// Measures healthy loopback readiness probing through `LocalHTTPTransformBackend` and
    /// `AITransformRouter.refreshedAvailability(interactiveBudget:)` to verify healthy servers
    /// resolve well below the 400 ms interactive cutoff.
    func testLoopbackHealthyProbeLatencyBenchmark() async throws {
        try BenchmarkGate.requireBenchMode()
        let endpoint = try XCTUnwrap(URL(string: "http://127.0.0.1:11434/api/chat"))
        let session = makeStubSession()
        defer { session.invalidateAndCancel() }

        LocalBenchStubURLProtocol.setHandler { request in
            XCTAssertEqual(request.url?.path, "/api/tags")
            return .stream(
                statusCode: 200,
                chunks: [Data("{\"models\":[{\"name\":\"llama3.2:3b\"}]}".utf8)],
                chunkDelayNanoseconds: 0
            )
        }

        let backend = LocalHTTPTransformBackend(
            endpointProvider: { endpoint },
            modelProvider: { "llama3.2:3b" },
            sessionProvider: { session },
            timeoutInterval: 5.0
        )
        let router = AITransformRouter(
            appleBackend: nil,
            localBackend: backend,
            providerModeProvider: { .localLLM },
            endpointProvider: { endpoint },
            isEnabledProvider: { true }
        )

        // Warm-up probe.
        let warmup = await router.refreshedAvailability(
            interactiveBudget: AITransformRouter.defaultInteractiveProbeBudget
        )
        XCTAssertEqual(warmup, .available)

        let rounds = 5
        var bestMs = Double.infinity
        for _ in 0..<rounds {
            router.invalidateLocalAvailabilityCache(warmUp: false)
            let startedAt = DispatchTime.now().uptimeNanoseconds
            let availability = await router.refreshedAvailability(
                interactiveBudget: AITransformRouter.defaultInteractiveProbeBudget
            )
            let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds &- startedAt) / 1_000_000.0
            XCTAssertEqual(availability, .available)
            bestMs = min(bestMs, elapsedMs)
        }

        BenchmarkGate.recordMetric(
            id: "local_ai.healthy_probe_roundtrip",
            suite: Self.suiteName,
            measuredMs: bestMs,
            ceilingMs: Self.healthyProbeCeilingMs,
            label: "Local AI healthy loopback readiness probe"
        )
        let verdict = BenchmarkGate.verdict(
            measuredMs: bestMs,
            ceilingMs: Self.healthyProbeCeilingMs
        )
        if !verdict.passed {
            XCTFail(String(
                format: "Healthy loopback readiness probe %.2f ms exceeds ceiling %.0f ms",
                bestMs,
                Self.healthyProbeCeilingMs
            ))
        }
    }

    /// Measures deterministic loopback Ollama NDJSON streaming TTFT and total transform duration
    /// through `LocalHTTPTransformBackend` and verifies `AIDiagnosticsStore.TransformRun` recording.
    func testLoopbackStreamingTransformTTFTAndTotalBenchmark() async throws {
        try BenchmarkGate.requireBenchMode()
        let endpoint = try XCTUnwrap(URL(string: "http://127.0.0.1:11434/api/chat"))
        let session = makeStubSession()
        defer { session.invalidateAndCancel() }

        let chunks: [Data] = [
            Data("{\"message\":{\"content\":\"Thanks for \"},\"done\":false}\n".utf8),
            Data("{\"message\":{\"content\":\"your help \"},\"done\":false}\n".utf8),
            Data("{\"message\":{\"content\":\"with the release.\"},\"done\":true}\n".utf8)
        ]
        LocalBenchStubURLProtocol.setHandler { _ in
            .stream(statusCode: 200, chunks: chunks, chunkDelayNanoseconds: 1_000_000)
        }

        let backend = LocalHTTPTransformBackend(
            endpointProvider: { endpoint },
            modelProvider: { "llama3.2:3b" },
            sessionProvider: { session },
            timeoutInterval: 10.0
        )

        let input = "thanks for you're help with teh relase."
        let rounds = 5
        var bestTTFTMs = Double.infinity
        var bestTotalMs = Double.infinity

        for round in 0..<(rounds + 1) {
            let startedAt = Date()
            let startNs = DispatchTime.now().uptimeNanoseconds
            let result: Result<String, AITransformError> = await withCheckedContinuation { continuation in
                _ = backend.transformStreaming(
                    kind: .proofread,
                    input: input,
                    customInstructions: nil,
                    after: nil,
                    onPartial: { _ in },
                    completionQueue: .global(qos: .userInitiated),
                    completion: { result in
                        continuation.resume(returning: result)
                    }
                )
            }
            let wallTotalMs = Double(DispatchTime.now().uptimeNanoseconds &- startNs) / 1_000_000.0
            let output = try result.get()
            XCTAssertEqual(output, "Thanks for your help with the release.")

            let run = try XCTUnwrap(
                AIDiagnosticsStore.shared.recentTransformRuns().last { run in
                    run.kind == AITransformKind.proofread.rawValue
                        && run.outcome == "success"
                        && run.inputCharacters == input.count
                        && run.at >= startedAt
                },
                "LocalHTTPTransformBackend must record a TransformRun for streaming transforms"
            )
            let ttftMs = try XCTUnwrap(
                run.timeToFirstTokenMilliseconds,
                "Streaming LocalHTTPTransformBackend run must record TTFT"
            )
            XCTAssertEqual(run.generationCalls, 1)
            XCTAssertEqual(run.chunkCount, 1)

            if round > 0 {
                bestTTFTMs = min(bestTTFTMs, Double(ttftMs))
                bestTotalMs = min(bestTotalMs, wallTotalMs)
            }
        }

        BenchmarkGate.recordMetric(
            id: "local_ai.loopback_streaming_ttft",
            suite: Self.suiteName,
            measuredMs: bestTTFTMs,
            ceilingMs: Self.loopbackStreamingTTFTCeilingMs,
            label: "Local AI loopback streaming TTFT"
        )
        BenchmarkGate.recordMetric(
            id: "local_ai.loopback_streaming_total",
            suite: Self.suiteName,
            measuredMs: bestTotalMs,
            ceilingMs: Self.loopbackStreamingTotalCeilingMs,
            label: "Local AI loopback streaming total duration"
        )

        let ttftVerdict = BenchmarkGate.verdict(
            measuredMs: bestTTFTMs,
            ceilingMs: Self.loopbackStreamingTTFTCeilingMs
        )
        if !ttftVerdict.passed {
            XCTFail(String(
                format: "Loopback streaming TTFT %.2f ms exceeds ceiling %.0f ms",
                bestTTFTMs,
                Self.loopbackStreamingTTFTCeilingMs
            ))
        }

        let totalVerdict = BenchmarkGate.verdict(
            measuredMs: bestTotalMs,
            ceilingMs: Self.loopbackStreamingTotalCeilingMs
        )
        if !totalVerdict.passed {
            XCTFail(String(
                format: "Loopback streaming total %.2f ms exceeds ceiling %.0f ms",
                bestTotalMs,
                Self.loopbackStreamingTotalCeilingMs
            ))
        }
    }
}

// MARK: - Benchmark Support

private final class StalledBenchBackend: AITransformBackend, @unchecked Sendable {
    let backendID = "bench.local.stalled"
    private let probeHandler: @Sendable () async -> AIModelAvailability

    init(probeHandler: @escaping @Sendable () async -> AIModelAvailability) {
        self.probeHandler = probeHandler
    }

    func availability() async -> AIModelAvailability {
        await probeHandler()
    }

    func prewarm(kind _: AITransformKind, customInstructions _: String?) async {}

    func transform(
        kind _: AITransformKind,
        input: String,
        customInstructions _: String?
    ) async -> Result<String, AITransformError> {
        .success(input)
    }

    func transformStreaming(
        kind _: AITransformKind,
        input: String,
        customInstructions _: String?,
        after previous: AITransformDiscardHandle?,
        onPartial _: (@Sendable (String?) -> Void)?,
        completionQueue: DispatchQueue,
        completion: @escaping @Sendable (Result<String, AITransformError>) -> Void
    ) -> AITransformDiscardHandle {
        let once = AITransformOnceCompletion(queue: completionQueue, handler: completion)
        let handle = AITransformDiscardHandle(once: once)
        let task = Task {
            await previous?.settled()
            once.complete(.success(input))
        }
        handle.attach(task)
        return handle
    }
}

private actor BenchProbeGate {
    private var released = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if released { return }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    func release() {
        released = true
        let pending = waiters
        waiters.removeAll()
        for waiter in pending {
            waiter.resume()
        }
    }
}

private final class LocalBenchStubURLProtocol: URLProtocol {
    enum StubResponse: Sendable {
        case stream(statusCode: Int, chunks: [Data], chunkDelayNanoseconds: UInt64)
    }

    private static let lock = NSLock()
    private static var handler: (@Sendable (URLRequest) -> StubResponse)?
    private var deliveryTask: Task<Void, Never>?

    static func setHandler(_ newHandler: @escaping @Sendable (URLRequest) -> StubResponse) {
        lock.lock()
        handler = newHandler
        lock.unlock()
    }

    static func reset() {
        lock.lock()
        handler = nil
        lock.unlock()
    }

    override static func canInit(with request: URLRequest) -> Bool { true }
    override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lock.lock()
        let currentHandler = Self.handler
        Self.lock.unlock()

        guard let url = request.url, let stub = currentHandler?(request) else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
            return
        }

        switch stub {
        case .stream(let statusCode, let chunks, let delay):
            guard let response = HTTPURLResponse(
                url: url,
                statusCode: statusCode,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/x-ndjson"]
            ) else {
                client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
                return
            }
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            deliveryTask = Task { [weak self] in
                guard let self else { return }
                for chunk in chunks {
                    if Task.isCancelled { return }
                    self.client?.urlProtocol(self, didLoad: chunk)
                    if delay > 0 {
                        try? await Task.sleep(nanoseconds: delay)
                    }
                }
                if !Task.isCancelled {
                    self.client?.urlProtocolDidFinishLoading(self)
                }
            }
        }
    }

    override func stopLoading() {
        deliveryTask?.cancel()
        deliveryTask = nil
    }
}
