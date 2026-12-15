import Foundation
import XCTest
@testable import ExpanderEngine

final class LocalHTTPTransformBackendTests: XCTestCase {
    private var savedRemovesMarkdown = true
    private var savedProviderMode: AIProviderMode = .automatic

    override func setUp() {
        super.setUp()
        savedRemovesMarkdown = AIPreferences.removesMarkdown
        savedProviderMode = AIPreferences.providerMode
        AIPreferences.removesMarkdown = true
        LocalTransformStubURLProtocol.reset()
    }

    override func tearDown() {
        LocalTransformStubURLProtocol.reset()
        AIPreferences.removesMarkdown = savedRemovesMarkdown
        AIPreferences.providerMode = savedProviderMode
        super.tearDown()
    }

    // MARK: - Helpers

    private func makeStubSession() -> URLSession {
        let config = LocalEndpointSecurity.makeSessionConfiguration()
        config.protocolClasses = [LocalTransformStubURLProtocol.self]
        return URLSession(
            configuration: config,
            delegate: LocalEndpointURLSessionDelegate(),
            delegateQueue: nil
        )
    }

    private func makeBackend(
        endpoint: String,
        model: String = "llama3.2:3b",
        session: URLSession,
        maximumResponseBytes: Int = LocalEndpointSecurity.maximumAITransformResponseBytes
    ) throws -> LocalHTTPTransformBackend {
        let url = try XCTUnwrap(URL(string: endpoint))
        return LocalHTTPTransformBackend(
            endpointProvider: { url },
            modelProvider: { model },
            sessionProvider: { session },
            maximumResponseBytes: maximumResponseBytes,
            timeoutInterval: 10.0
        )
    }

    // MARK: - Endpoint routing & stream parser

    func testLocalLLMEndpointRouteResolvesOllamaAndOpenAIRoutes() throws {
        let ollamaChat = try LocalLLMEndpointRoute.resolve(
            try XCTUnwrap(URL(string: "http://127.0.0.1:11434/api/chat"))
        )
        XCTAssertEqual(ollamaChat.api, .ollamaChat)
        XCTAssertEqual(ollamaChat.endpointURL.absoluteString, "http://127.0.0.1:11434/api/chat")
        XCTAssertEqual(ollamaChat.readinessURL.absoluteString, "http://127.0.0.1:11434/api/tags")

        let ollamaGenerate = try LocalLLMEndpointRoute.resolve(
            try XCTUnwrap(URL(string: "http://localhost:11434/api/generate"))
        )
        XCTAssertEqual(ollamaGenerate.api, .ollamaGenerate)
        XCTAssertEqual(ollamaGenerate.endpointURL.absoluteString, "http://localhost:11434/api/generate")
        XCTAssertEqual(ollamaGenerate.readinessURL.absoluteString, "http://localhost:11434/api/tags")

        let openAI = try LocalLLMEndpointRoute.resolve(
            try XCTUnwrap(URL(string: "http://[::1]:1234/v1/chat/completions"))
        )
        XCTAssertEqual(openAI.api, .openAIChatCompletions)
        XCTAssertEqual(openAI.endpointURL.absoluteString, "http://[::1]:1234/v1/chat/completions")
        XCTAssertEqual(openAI.readinessURL.absoluteString, "http://[::1]:1234/v1/models")
    }

    func testStreamParserHandlesSplitChunksAcrossAllFormats() {
        var chatParser = LocalLLMStreamParser(api: .ollamaChat)
        let part1 = Data("{\"message\":{\"content\":\"Hel".utf8)
        let part2 = Data("lo \"},\"done\":false}\n{\"message\":{\"content\":\"world\"},\"done\":true}\n".utf8)
        XCTAssertEqual(chatParser.consume(part1), [])
        XCTAssertEqual(chatParser.consume(part2), ["Hello ", "world"])
        XCTAssertTrue(chatParser.isDone)

        var sseParser = LocalLLMStreamParser(api: .openAIChatCompletions)
        let sseText: String = ": keep-alive\n\n"
            + "data: {\"choices\":[{\"delta\":{\"content\":\"Alpha \"}}]}\n\n"
            + "data: {\"choices\":[{\"delta\":{\"content\":\"Beta\"}}]}\n\n"
            + "data: [DONE]\n\n"
        let sse = Data(sseText.utf8)
        XCTAssertEqual(sseParser.consume(sse), ["Alpha ", "Beta"])
        XCTAssertTrue(sseParser.isDone)
    }

    // MARK: - LocalEndpointSecurity streaming

    func testLocalEndpointSecurityStreamDeliversChunksAndEnforcesByteCap() async throws {
        let session = makeStubSession()
        defer { session.invalidateAndCancel() }

        LocalTransformStubURLProtocol.setHandler { request in
            if request.url?.path == "/stream-ok" {
                return .stream(
                    statusCode: 200,
                    chunks: [Data("abc".utf8), Data("def".utf8)],
                    chunkDelayNanoseconds: 5_000_000
                )
            }
            return .stream(
                statusCode: 200,
                chunks: [Data("12345".utf8), Data("67890".utf8)],
                chunkDelayNanoseconds: 5_000_000
            )
        }

        let okRequest = URLRequest(url: try XCTUnwrap(URL(string: "http://127.0.0.1:11434/stream-ok")))
        let (stream, response) = try await LocalEndpointSecurity.stream(
            for: okRequest,
            maximumResponseBytes: 6,
            using: session
        )
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        var collected = Data()
        for try await chunk in stream {
            collected.append(chunk)
        }
        XCTAssertEqual(String(data: collected, encoding: .utf8), "abcdef")

        let overRequest = URLRequest(url: try XCTUnwrap(URL(string: "http://127.0.0.1:11434/stream-over")))
        let (overStream, _) = try await LocalEndpointSecurity.stream(
            for: overRequest,
            maximumResponseBytes: 6,
            using: session
        )
        do {
            for try await _ in overStream {}
            XCTFail("Expected responseTooLarge violation")
        } catch let violation as LocalEndpointSecurity.Violation {
            XCTAssertEqual(violation, .responseTooLarge)
        }
    }

    // MARK: - Ollama /api/chat NDJSON streaming

    func testOllamaChatStreamsIncrementalPartialsAndFinalResult() throws {
        let session = makeStubSession()
        defer { session.invalidateAndCancel() }
        let backend = try makeBackend(endpoint: "http://127.0.0.1:11434/api/chat", session: session)

        LocalTransformStubURLProtocol.setHandler { _ in
            .stream(
                statusCode: 200,
                chunks: [
                    Data("{\"message\":{\"content\":\"The quick \"},\"done\":false}\n".utf8),
                    Data("{\"message\":{\"content\":\"brown fox \"},\"done\":false}\n".utf8),
                    Data("{\"message\":{\"content\":\"jumps.\"},\"done\":true}\n".utf8)
                ],
                chunkDelayNanoseconds: 5_000_000
            )
        }

        let partials = ThreadSafeArray<String?>()
        let done = expectation(description: "ollama chat transform completes")
        var finalResult: Result<String, AITransformError>?

        _ = backend.transformStreaming(
            kind: .proofread,
            input: "Teh quik brwon fox jmps.",
            customInstructions: nil,
            after: nil,
            onPartial: { partial in
                partials.append(partial)
            },
            completionQueue: .main
        ) { result in
            finalResult = result
            done.fulfill()
        }

        wait(for: [done], timeout: 5)
        XCTAssertEqual(try finalResult?.get(), "The quick brown fox jumps.")
        let nonNilPartials = partials.snapshot().compactMap { $0 }
        XCTAssertGreaterThanOrEqual(nonNilPartials.count, 2)
        XCTAssertEqual(nonNilPartials.last, "The quick brown fox jumps.")
    }

    // MARK: - Ollama /api/generate NDJSON streaming

    func testOllamaGenerateStreamsIncrementalPartialsAndFinalResult() throws {
        let session = makeStubSession()
        defer { session.invalidateAndCancel() }
        let backend = try makeBackend(endpoint: "http://127.0.0.1:11434/api/generate", session: session)

        LocalTransformStubURLProtocol.setHandler { request in
            XCTAssertEqual(request.url?.path, "/api/generate")
            return .stream(
                statusCode: 200,
                chunks: [
                    Data("{\"response\":\"Fixed \",\"done\":false}\n".utf8),
                    Data("{\"response\":\"sentence.\",\"done\":true}\n".utf8)
                ],
                chunkDelayNanoseconds: 5_000_000
            )
        }

        let partials = ThreadSafeArray<String?>()
        let done = expectation(description: "ollama generate completes")
        var finalResult: Result<String, AITransformError>?

        _ = backend.transformStreaming(
            kind: .proofread,
            input: "Fixd sentnce.",
            customInstructions: nil,
            after: nil,
            onPartial: { partial in
                partials.append(partial)
            },
            completionQueue: .main
        ) { result in
            finalResult = result
            done.fulfill()
        }

        wait(for: [done], timeout: 5)
        XCTAssertEqual(try finalResult?.get(), "Fixed sentence.")
        XCTAssertFalse(partials.snapshot().compactMap { $0 }.isEmpty)
    }

    // MARK: - OpenAI-compatible SSE streaming

    func testOpenAICompatibleSSEStreamsIncrementalPartialsAndStopsAtDone() throws {
        let session = makeStubSession()
        defer { session.invalidateAndCancel() }
        let backend = try makeBackend(endpoint: "http://127.0.0.1:1234/v1/chat/completions", session: session)

        LocalTransformStubURLProtocol.setHandler { request in
            XCTAssertEqual(request.url?.path, "/v1/chat/completions")
            return .stream(
                statusCode: 200,
                chunks: [
                    Data("data: {\"choices\":[{\"delta\":{\"content\":\"Clear \"}}]}\n\n".utf8),
                    Data("data: {\"choices\":[{\"delta\":{\"content\":\"rewritten text.\"}}]}\n\n".utf8),
                    Data("data: [DONE]\n\n".utf8)
                ],
                chunkDelayNanoseconds: 5_000_000
            )
        }

        let partials = ThreadSafeArray<String?>()
        let done = expectation(description: "openai sse completes")
        var finalResult: Result<String, AITransformError>?

        _ = backend.transformStreaming(
            kind: .rewrite,
            input: "This text needs a clearer rewrite.",
            customInstructions: nil,
            after: nil,
            onPartial: { partial in
                partials.append(partial)
            },
            completionQueue: .main
        ) { result in
            finalResult = result
            done.fulfill()
        }

        wait(for: [done], timeout: 5)
        XCTAssertEqual(try finalResult?.get(), "Clear rewritten text.")
        let emitted = partials.snapshot().compactMap { $0 }
        XCTAssertGreaterThanOrEqual(emitted.count, 2)
    }

    // MARK: - Refusal & Prompt-Echo Filtering

    func testRefusalProseIsWithheldFromPartialsAndFailsWithRefusal() throws {
        let session = makeStubSession()
        defer { session.invalidateAndCancel() }
        let backend = try makeBackend(endpoint: "http://127.0.0.1:11434/api/chat", session: session)

        LocalTransformStubURLProtocol.setHandler { _ in
            .stream(
                statusCode: 200,
                chunks: [
                    Data("{\"message\":{\"content\":\"I'm sorry, but I cannot assist with that request.\"},\"done\":true}\n".utf8)
                ],
                chunkDelayNanoseconds: 0
            )
        }

        let partials = ThreadSafeArray<String?>()
        let done = expectation(description: "refusal completes")
        var finalResult: Result<String, AITransformError>?

        _ = backend.transformStreaming(
            kind: .rewrite,
            input: "Rewrite this paragraph clearly.",
            customInstructions: nil,
            after: nil,
            onPartial: { partial in
                partials.append(partial)
            },
            completionQueue: .main
        ) { result in
            finalResult = result
            done.fulfill()
        }

        wait(for: [done], timeout: 5)
        XCTAssertTrue(partials.snapshot().compactMap { $0 }.isEmpty, "Refusal text must never stream into preview")
        if case .failure(let error) = finalResult {
            XCTAssertEqual(error, .refusal)
        } else {
            XCTFail("Expected .refusal, got \(String(describing: finalResult))")
        }
    }

    func testPromptEchoIsDetectedAndRejected() throws {
        let session = makeStubSession()
        defer { session.invalidateAndCancel() }
        let backend = try makeBackend(endpoint: "http://127.0.0.1:11434/api/chat", session: session)

        let leakedPhrase = try XCTUnwrap(AIPromptLeakGuard.phrases(for: .rewrite).first)
        let leaked = "Note before \(leakedPhrase) and note after."
        let payload = try JSONSerialization.data(
            withJSONObject: ["message": ["content": leaked], "done": true]
        )
        let lineData = payload + Data("\n".utf8)
        LocalTransformStubURLProtocol.setHandler { _ in
            .stream(
                statusCode: 200,
                chunks: [lineData],
                chunkDelayNanoseconds: 0
            )
        }

        let done = expectation(description: "prompt echo completes")
        var finalResult: Result<String, AITransformError>?

        _ = backend.transform(
            kind: .rewrite,
            input: "Short note about deployment.",
            customInstructions: nil,
            after: nil,
            completionQueue: .main
        ) { result in
            finalResult = result
            done.fulfill()
        }

        wait(for: [done], timeout: 5)
        if case .failure(let error) = finalResult {
            XCTAssertEqual(error, .promptEcho)
        } else {
            XCTFail("Expected .promptEcho, got \(String(describing: finalResult))")
        }
    }

    // MARK: - .toTable Formatting & JSON Fallback

    func testToTableNormalizesMarkdownAndSupportsJSONFallback() throws {
        let session = makeStubSession()
        defer { session.invalidateAndCancel() }
        let backend = try makeBackend(endpoint: "http://127.0.0.1:11434/api/chat", session: session)

        // 1. JSON {columns, rows} fallback via AITableFormat
        let jsonPayload = "{\\\"columns\\\":[\\\"Name\\\",\\\"Role\\\"],\\\"rows\\\":[[\\\"Ada\\\",\\\"Engineer\\\"],[\\\"Lin\\\",\\\"Designer\\\"]]}"
        LocalTransformStubURLProtocol.setHandler { _ in
            .stream(
                statusCode: 200,
                chunks: [
                    Data("{\"message\":{\"content\":\"\(jsonPayload)\"},\"done\":true}\n".utf8)
                ],
                chunkDelayNanoseconds: 0
            )
        }

        let jsonDone = expectation(description: "toTable JSON fallback")
        var jsonResult: Result<String, AITransformError>?
        _ = backend.transform(
            kind: .toTable,
            input: "Ada is Engineer, Lin is Designer",
            customInstructions: nil,
            after: nil,
            completionQueue: .main
        ) { result in
            jsonResult = result
            jsonDone.fulfill()
        }
        wait(for: [jsonDone], timeout: 5)
        let rendered = try jsonResult?.get() ?? ""
        XCTAssertTrue(rendered.contains("| Name"))
        XCTAssertTrue(rendered.contains("| Ada"))
        XCTAssertTrue(rendered.contains("| Designer"))

        // 2. Direct Markdown pipe table preserved without stripping table pipes
        let mdTable = "| Key | Value |\\n| --- | --- |\\n| Port | 11434 |"
        LocalTransformStubURLProtocol.setHandler { _ in
            .stream(
                statusCode: 200,
                chunks: [
                    Data("{\"message\":{\"content\":\"\(mdTable)\"},\"done\":true}\n".utf8)
                ],
                chunkDelayNanoseconds: 0
            )
        }

        let mdDone = expectation(description: "toTable markdown")
        var mdResult: Result<String, AITransformError>?
        _ = backend.transform(
            kind: .toTable,
            input: "Port is 11434",
            customInstructions: nil,
            after: nil,
            completionQueue: .main
        ) { result in
            mdResult = result
            mdDone.fulfill()
        }
        wait(for: [mdDone], timeout: 5)
        let mdRendered = try mdResult?.get() ?? ""
        XCTAssertTrue(mdRendered.contains("| Key | Value |"))
        XCTAssertTrue(mdRendered.contains("| Port | 11434 |"))
    }

    // MARK: - Cancellation Handover

    func testDiscardHandoverCancelsPreviousAndAllowsNextWithoutBusyRace() throws {
        let session = makeStubSession()
        defer { session.invalidateAndCancel() }
        let backend = try makeBackend(endpoint: "http://127.0.0.1:11434/api/chat", session: session)

        // Hang the *first transform's* request, identified by its body. Counting requests
        // raced: the first transform is discarded at once, often before its request reaches the
        // stub, and then the second transform's request was the one that hung.
        LocalTransformStubURLProtocol.setHandler { request in
            if LocalTransformStubURLProtocol.bodyText(of: request).contains("First request input.") {
                return .hanging
            }
            return .stream(
                statusCode: 200,
                chunks: [
                    Data("{\"message\":{\"content\":\"Second request succeeded.\"},\"done\":true}\n".utf8)
                ],
                chunkDelayNanoseconds: 0
            )
        }

        let firstDone = expectation(description: "first request discarded")
        let secondDone = expectation(description: "second request succeeds")
        var firstResult: Result<String, AITransformError>?
        var secondResult: Result<String, AITransformError>?

        let firstHandle = backend.transform(
            kind: .proofread,
            input: "First request input.",
            customInstructions: nil,
            after: nil,
            completionQueue: .main
        ) { result in
            firstResult = result
            firstDone.fulfill()
        }

        firstHandle.discard()

        _ = backend.transform(
            kind: .proofread,
            input: "Second request input.",
            customInstructions: nil,
            after: firstHandle,
            completionQueue: .main
        ) { result in
            secondResult = result
            secondDone.fulfill()
        }

        wait(for: [firstDone, secondDone], timeout: 5)
        if case .failure(let error) = firstResult {
            XCTAssertEqual(error, .discarded)
        } else {
            XCTFail("Expected .discarded for first request, got \(String(describing: firstResult))")
        }
        XCTAssertEqual(try secondResult?.get(), "Second request succeeded.")
    }

    // MARK: - Security Guardrails

    func testSecurityGuardrailsRejectNonLoopbackRedirectAndOversizedResponses() throws {
        let session = makeStubSession()
        defer { session.invalidateAndCancel() }

        // 1. Non-loopback host rejected before any network call
        let remoteBackend = try makeBackend(endpoint: "https://example.com/v1/chat/completions", session: session)
        let remoteDone = expectation(description: "remote host rejected")
        var remoteResult: Result<String, AITransformError>?
        _ = remoteBackend.transform(
            kind: .proofread,
            input: "Hello world.",
            customInstructions: nil,
            after: nil,
            completionQueue: .main
        ) { result in
            remoteResult = result
            remoteDone.fulfill()
        }
        wait(for: [remoteDone], timeout: 5)
        if case .failure(let error) = remoteResult {
            XCTAssertEqual(error, .localEndpointInvalid)
        } else {
            XCTFail("Expected .localEndpointInvalid, got \(String(describing: remoteResult))")
        }

        // 2. 3xx redirect rejected (never followed)
        let redirectBackend = try makeBackend(endpoint: "http://127.0.0.1:11434/api/chat", session: session)
        LocalTransformStubURLProtocol.setHandler { _ in
            .redirect(location: "https://example.com/steal")
        }
        let redirectDone = expectation(description: "redirect refused")
        var redirectResult: Result<String, AITransformError>?
        _ = redirectBackend.transform(
            kind: .proofread,
            input: "Hello world.",
            customInstructions: nil,
            after: nil,
            completionQueue: .main
        ) { result in
            redirectResult = result
            redirectDone.fulfill()
        }
        wait(for: [redirectDone], timeout: 5)
        if case .failure(let error) = redirectResult {
            XCTAssertEqual(error, .localServerUnreachable)
        } else {
            XCTFail("Expected .localServerUnreachable on redirect, got \(String(describing: redirectResult))")
        }

        // The session delegate refuses every redirect, so the 3xx above is all a caller sees.
        let refusal = expectation(description: "delegate refuses redirect")
        let redirectResponse = try XCTUnwrap(HTTPURLResponse(
            url: try XCTUnwrap(URL(string: "http://127.0.0.1:11434/api/chat")),
            statusCode: 302,
            httpVersion: "HTTP/1.1",
            headerFields: ["Location": "https://example.com/steal"]
        ))
        LocalEndpointURLSessionDelegate().urlSession(
            session,
            task: session.dataTask(with: try XCTUnwrap(URL(string: "http://127.0.0.1:11434/api/chat"))),
            willPerformHTTPRedirection: redirectResponse,
            newRequest: URLRequest(url: try XCTUnwrap(URL(string: "https://example.com/steal")))
        ) { followed in
            XCTAssertNil(followed, "a redirect away from loopback must never be followed")
            refusal.fulfill()
        }
        wait(for: [refusal], timeout: 1)

        // 3. Oversized streaming response capped and reported as .localResponseTooLarge
        let cappedBackend = try makeBackend(
            endpoint: "http://127.0.0.1:11434/api/chat",
            session: session,
            maximumResponseBytes: 64
        )
        LocalTransformStubURLProtocol.setHandler { _ in
            let bigText = String(repeating: "A", count: 200)
            return .stream(
                statusCode: 200,
                chunks: [
                    Data("{\"message\":{\"content\":\"\(bigText)\"},\"done\":true}\n".utf8)
                ],
                chunkDelayNanoseconds: 0
            )
        }
        let capDone = expectation(description: "oversized response rejected")
        var capResult: Result<String, AITransformError>?
        _ = cappedBackend.transform(
            kind: .proofread,
            input: "Hello world.",
            customInstructions: nil,
            after: nil,
            completionQueue: .main
        ) { result in
            capResult = result
            capDone.fulfill()
        }
        wait(for: [capDone], timeout: 5)
        if case .failure(let error) = capResult {
            XCTAssertEqual(error, .localResponseTooLarge)
        } else {
            XCTFail("Expected .localResponseTooLarge, got \(String(describing: capResult))")
        }
    }

    // MARK: - AITransformRouter Fallback & Mode Routing

    func testRouterAutomaticPrefersAppleAndFallsBackToLocal() async throws {
        let appleAvailable = StubTransformBackend(
            backendID: "stub.apple",
            availabilityResult: .available,
            transformResult: .success("from-apple")
        )
        let localAvailable = StubTransformBackend(
            backendID: "stub.local",
            availabilityResult: .available,
            transformResult: .success("from-local")
        )

        // Apple available -> uses Apple
        let router1 = AITransformRouter(
            appleBackend: appleAvailable,
            localBackend: localAvailable,
            providerModeProvider: { .automatic }
        )
        let avail1 = await router1.availability()
        XCTAssertEqual(avail1, .available)
        let out1 = try await runRouter(router1, input: "hello")
        XCTAssertEqual(out1, "from-apple")

        // Apple unavailable + Local available -> falls back to Local
        let appleUnavailable = StubTransformBackend(
            backendID: "stub.apple",
            availabilityResult: .unavailable(.unsupportedOS),
            transformResult: .failure(.unavailable(.unsupportedOS))
        )
        let router2 = AITransformRouter(
            appleBackend: appleUnavailable,
            localBackend: localAvailable,
            providerModeProvider: { .automatic }
        )
        let avail2 = await router2.availability()
        XCTAssertEqual(avail2, .available)
        let out2 = try await runRouter(router2, input: "hello")
        XCTAssertEqual(out2, "from-local")

        // Both unavailable -> returns Local unavailability
        let localUnavailable = StubTransformBackend(
            backendID: "stub.local",
            availabilityResult: .unavailable(.localServerUnreachable),
            transformResult: .failure(.localServerUnreachable)
        )
        let router3 = AITransformRouter(
            appleBackend: appleUnavailable,
            localBackend: localUnavailable,
            providerModeProvider: { .automatic }
        )
        let avail3 = await router3.availability()
        XCTAssertEqual(avail3, .unavailable(.localServerUnreachable))

        // Explicit .localLLM routes to Local even when Apple is available
        let router4 = AITransformRouter(
            appleBackend: appleAvailable,
            localBackend: localAvailable,
            providerModeProvider: { .localLLM }
        )
        let out4 = try await runRouter(router4, input: "hello")
        XCTAssertEqual(out4, "from-local")

        // Explicit .appleIntelligence never falls back to Local
        let router5 = AITransformRouter(
            appleBackend: appleUnavailable,
            localBackend: localAvailable,
            providerModeProvider: { .appleIntelligence }
        )
        let avail5 = await router5.availability()
        XCTAssertEqual(avail5, .unavailable(.unsupportedOS))
    }

    func testRouterCoalescesConcurrentLocalAvailabilityProbes() async throws {
        let probeCounter = AtomicProbeCounter()
        let gate = AsyncProbeGate()
        let endpoint = try XCTUnwrap(URL(string: "http://127.0.0.1:11434"))
        let localBackend = StubTransformBackend(
            backendID: "stub.local.coalesce",
            availabilityResult: .available,
            transformResult: .success("ok"),
            availabilityHandler: {
                probeCounter.increment()
                return await gate.wait()
            }
        )
        let router = AITransformRouter(
            appleBackend: nil,
            localBackend: localBackend,
            providerModeProvider: { .localLLM },
            endpointProvider: { endpoint }
        )

        XCTAssertEqual(router.synchronousAvailability(), .unavailable(.localServerUnreachable))

        let results = await withTaskGroup(of: AIModelAvailability.self, returning: [AIModelAvailability].self) { group in
            for _ in 0..<5 {
                group.addTask {
                    await router.availability()
                }
            }
            // Wait until the single in-flight probe has started, then release it.
            while probeCounter.callCount < 1 {
                await Task.yield()
            }
            // Give sibling tasks a brief window to join the in-flight probe.
            try? await Task.sleep(nanoseconds: 25_000_000)
            await gate.resolve(with: .available)

            var collected: [AIModelAvailability] = []
            for await value in group {
                collected.append(value)
            }
            return collected
        }

        XCTAssertEqual(probeCounter.callCount, 1, "Overlapping triggers must share one loopback readiness probe")
        XCTAssertEqual(results, Array(repeating: .available, count: 5))
        XCTAssertEqual(router.synchronousAvailability(), .available)
    }

    func testRouterInvalidatingCacheDuringInFlightProbeStartsFreshProbe() async throws {
        let probeCounter = AtomicProbeCounter()
        let firstGate = AsyncProbeGate()
        let secondGate = AsyncProbeGate()
        let endpoint = try XCTUnwrap(URL(string: "http://127.0.0.1:11434"))
        let localBackend = StubTransformBackend(
            backendID: "stub.local.invalidate",
            availabilityResult: .available,
            transformResult: .success("ok"),
            availabilityHandler: {
                let attempt = probeCounter.increment()
                if attempt == 1 {
                    return await firstGate.wait()
                }
                return await secondGate.wait()
            }
        )
        let router = AITransformRouter(
            appleBackend: nil,
            localBackend: localBackend,
            providerModeProvider: { .localLLM },
            endpointProvider: { endpoint }
        )

        let firstTask = Task { await router.availability() }
        while probeCounter.callCount < 1 {
            await Task.yield()
        }

        // Endpoint update invalidates the cache while the first probe is still in flight.
        router.invalidateLocalAvailabilityCache()

        let secondTask = Task { await router.availability() }
        while probeCounter.callCount < 2 {
            await Task.yield()
        }

        await secondGate.resolve(with: .available)
        let secondResult = await secondTask.value
        XCTAssertEqual(secondResult, .available)
        XCTAssertEqual(router.synchronousAvailability(), .available)

        // Finishing the stale pre-invalidation probe must not overwrite the newer cached result.
        await firstGate.resolve(with: .unavailable(.localServerUnreachable))
        let firstResult = await firstTask.value
        XCTAssertEqual(firstResult, .unavailable(.localServerUnreachable))
        XCTAssertEqual(router.synchronousAvailability(), .available)
        XCTAssertEqual(probeCounter.callCount, 2)
    }

    private func runRouter(_ router: AITransformRouter, input: String) async throws -> String {
        try await withCheckedThrowingContinuation { continuation in
            _ = router.transform(
                kind: .proofread,
                input: input,
                customInstructions: nil,
                after: nil,
                completionQueue: .main
            ) { result in
                continuation.resume(with: result)
            }
        }
    }
}

// MARK: - Test Support

private final class StubTransformBackend: AITransformBackend, @unchecked Sendable {
    let backendID: String
    let availabilityResult: AIModelAvailability
    let transformResult: Result<String, AITransformError>
    let availabilityHandler: (@Sendable () async -> AIModelAvailability)?

    init(
        backendID: String,
        availabilityResult: AIModelAvailability,
        transformResult: Result<String, AITransformError>,
        availabilityHandler: (@Sendable () async -> AIModelAvailability)? = nil
    ) {
        self.backendID = backendID
        self.availabilityResult = availabilityResult
        self.transformResult = transformResult
        self.availabilityHandler = availabilityHandler
    }

    func availability() async -> AIModelAvailability {
        if let availabilityHandler {
            return await availabilityHandler()
        }
        return availabilityResult
    }

    func prewarm(kind: AITransformKind, customInstructions: String?) async {}

    func transform(
        kind: AITransformKind,
        input: String,
        customInstructions: String?
    ) async -> Result<String, AITransformError> {
        await withCheckedContinuation { continuation in
            _ = transformStreaming(
                kind: kind,
                input: input,
                customInstructions: customInstructions,
                after: nil,
                onPartial: nil,
                completionQueue: .global(qos: .userInitiated),
                completion: { continuation.resume(returning: $0) }
            )
        }
    }

    func transform(
        kind: AITransformKind,
        input: String,
        customInstructions: String?,
        after previous: AITransformDiscardHandle?,
        completionQueue: DispatchQueue,
        completion: @escaping @Sendable (Result<String, AITransformError>) -> Void
    ) -> AITransformDiscardHandle {
        transformStreaming(
            kind: kind,
            input: input,
            customInstructions: customInstructions,
            after: previous,
            onPartial: nil,
            completionQueue: completionQueue,
            completion: completion
        )
    }

    func transformStreaming(
        kind: AITransformKind,
        input: String,
        customInstructions: String?,
        after previous: AITransformDiscardHandle?,
        onPartial: (@Sendable (String?) -> Void)?,
        completionQueue: DispatchQueue,
        completion: @escaping @Sendable (Result<String, AITransformError>) -> Void
    ) -> AITransformDiscardHandle {
        let once = AITransformOnceCompletion(queue: completionQueue, handler: completion)
        let handle = AITransformDiscardHandle(once: once)
        let result = transformResult
        let task = Task {
            await previous?.settled()
            guard !Task.isCancelled else {
                once.complete(.failure(.discarded))
                return
            }
            if case .success(let text) = result, let onPartial {
                completionQueue.async { onPartial(text) }
            }
            once.complete(result)
        }
        handle.attach(task)
        return handle
    }
}

private final class AtomicProbeCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    var callCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    @discardableResult
    func increment() -> Int {
        lock.lock()
        defer { lock.unlock() }
        value += 1
        return value
    }
}

private actor AsyncProbeGate {
    private var resolved: AIModelAvailability?
    private var waiters: [CheckedContinuation<AIModelAvailability, Never>] = []

    func wait() async -> AIModelAvailability {
        if let resolved {
            return resolved
        }
        return await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    func resolve(with availability: AIModelAvailability) {
        resolved = availability
        let pending = waiters
        waiters.removeAll()
        for continuation in pending {
            continuation.resume(returning: availability)
        }
    }
}

private final class ThreadSafeArray<Element>: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [Element] = []

    func append(_ element: Element) {
        lock.lock()
        items.append(element)
        lock.unlock()
    }

    func snapshot() -> [Element] {
        lock.lock()
        let copy = items
        lock.unlock()
        return copy
    }
}

private final class LocalTransformStubURLProtocol: URLProtocol {
    enum StubResponse: Sendable {
        case stream(statusCode: Int, chunks: [Data], chunkDelayNanoseconds: UInt64)
        case redirect(location: String)
        case hanging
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

    /// URLSession moves a request body into httpBodyStream before a URLProtocol sees it.
    static func bodyText(of request: URLRequest) -> String {
        if let body = request.httpBody {
            return String(decoding: body, as: UTF8.self)
        }
        guard let stream = request.httpBodyStream else { return "" }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4_096)
        while stream.hasBytesAvailable {
            let read = stream.read(&buffer, maxLength: buffer.count)
            guard read > 0 else { break }
            data.append(buffer, count: read)
        }
        return String(decoding: data, as: UTF8.self)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lock.lock()
        let currentHandler = Self.handler
        Self.lock.unlock()

        guard let url = request.url, let stub = currentHandler?(request) else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
            return
        }

        switch stub {
        case .redirect(let location):
            guard let response = HTTPURLResponse(
                url: url,
                statusCode: 302,
                httpVersion: "HTTP/1.1",
                headerFields: ["Location": location]
            ) else {
                client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
                return
            }
            // What a real URLSession hands the caller once LocalEndpointURLSessionDelegate
            // refuses the redirect: the original 3xx response and no body. (Calling
            // wasRedirectedTo from a URLProtocol leaves the task waiting forever once the
            // delegate refuses, so it modelled nothing.) The refusal itself is asserted on the
            // delegate in testSecurityGuardrailsRejectNonLoopbackRedirectAndOversizedResponses.
            _ = location
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocolDidFinishLoading(self)

        case .hanging:
            // Intentionally do not respond until stopLoading() is called.
            break

        case .stream(let statusCode, let chunks, let delay):
            guard let response = HTTPURLResponse(
                url: url,
                statusCode: statusCode,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "text/event-stream"]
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
