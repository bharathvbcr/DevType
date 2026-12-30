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
            completionQueue: .main,
            completion: { result in
                finalResult = result
                done.fulfill()
            }
        )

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
            completionQueue: .main,
            completion: { result in
                finalResult = result
                done.fulfill()
            }
        )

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
            completionQueue: .main,
            completion: { result in
                finalResult = result
                done.fulfill()
            }
        )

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
            completionQueue: .main,
            completion: { result in
                finalResult = result
                done.fulfill()
            }
        )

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
        wait(for: [refusal], timeout: 10)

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

    // MARK: - Diagnostics telemetry

    func testRecordsTransformRunForStreamingAndNonStreamingLocalTransforms() async throws {
        let session = makeStubSession()
        defer { session.invalidateAndCancel() }
        let backend = try makeBackend(endpoint: "http://127.0.0.1:11434/api/chat", session: session)

        // 1. Streaming transform records TransformRun with non-nil TTFT and character counts.
        LocalTransformStubURLProtocol.setHandler { _ in
            .stream(
                statusCode: 200,
                chunks: [
                    Data("{\"message\":{\"content\":\"Clean \"},\"done\":false}\n".utf8),
                    Data("{\"message\":{\"content\":\"streamed text.\"},\"done\":true}\n".utf8)
                ],
                chunkDelayNanoseconds: 5_000_000
            )
        }

        let streamInput = "clen stremd txt."
        let streamStartedAt = Date()
        let streamResult: Result<String, AITransformError> = await withCheckedContinuation { continuation in
            _ = backend.transformStreaming(
                kind: .proofread,
                input: streamInput,
                customInstructions: nil,
                after: nil,
                onPartial: { _ in },
                completionQueue: .global(qos: .userInitiated),
                completion: { result in
                    continuation.resume(returning: result)
                }
            )
        }
        let streamOutput = try streamResult.get()
        XCTAssertEqual(streamOutput, "Clean streamed text.")

        let streamRun = try XCTUnwrap(
            AIDiagnosticsStore.shared.recentTransformRuns().last { run in
                run.kind == AITransformKind.proofread.rawValue
                    && run.outcome == "success"
                    && run.inputCharacters == streamInput.count
                    && run.at >= streamStartedAt
            },
            "Streaming LocalHTTPTransformBackend run must be recorded in AIDiagnosticsStore"
        )
        XCTAssertNotNil(streamRun.timeToFirstTokenMilliseconds)
        XCTAssertEqual(streamRun.generationCalls, 1)
        XCTAssertEqual(streamRun.chunkCount, 1)
        XCTAssertEqual(streamRun.outputCharacters, streamOutput.count)

        // 2. Non-streaming transform records TransformRun with nil TTFT.
        LocalTransformStubURLProtocol.setHandler { _ in
            .stream(
                statusCode: 200,
                chunks: [
                    Data("{\"message\":{\"content\":\"Clean non-streaming text.\"},\"done\":true}".utf8)
                ],
                chunkDelayNanoseconds: 0
            )
        }

        let nonStreamInput = "clen non streming txt."
        let nonStreamStartedAt = Date()
        let nonStreamResult = await backend.transform(
            kind: .rewrite,
            input: nonStreamInput,
            customInstructions: nil
        )
        let nonStreamOutput = try nonStreamResult.get()
        XCTAssertEqual(nonStreamOutput, "Clean non-streaming text.")

        let nonStreamRun = try XCTUnwrap(
            AIDiagnosticsStore.shared.recentTransformRuns().last { run in
                run.kind == AITransformKind.rewrite.rawValue
                    && run.outcome == "success"
                    && run.inputCharacters == nonStreamInput.count
                    && run.at >= nonStreamStartedAt
            },
            "Non-streaming LocalHTTPTransformBackend run must be recorded in AIDiagnosticsStore"
        )
        XCTAssertNil(nonStreamRun.timeToFirstTokenMilliseconds)
        XCTAssertEqual(nonStreamRun.generationCalls, 1)
        XCTAssertEqual(nonStreamRun.chunkCount, 1)
        XCTAssertEqual(nonStreamRun.outputCharacters, nonStreamOutput.count)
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

    // MARK: - Fragments and scaffolding

    func testStreamParserFlagsLengthStopsAndServerErrors() {
        let truncated = AITransformError.responseTruncated
        let cases: [(LocalLLMEndpointRoute.API, String, AITransformError)] = [
            (.ollamaChat, "{\"message\":{\"content\":\"\"},\"done\":true,\"done_reason\":\"length\"}\n", truncated),
            (.ollamaGenerate, "{\"error\":\"model runner stopped\"}\n", .decodingFailure),
            (.openAIChatCompletions, "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"length\"}]}\n", truncated),
            (.openAIChatCompletions, "data: {\"error\":{\"message\":\"boom\"}}\n", .decodingFailure)
        ]
        for (api, line, failure) in cases {
            var parser = LocalLLMStreamParser(api: api)
            XCTAssertEqual(parser.consume(Data(line.utf8)), [], line)
            XCTAssertEqual(parser.failure, failure, line)
        }

        var finished = LocalLLMStreamParser(api: .openAIChatCompletions)
        let ok = "data: {\"choices\":[{\"delta\":{\"content\":\"Hi\"},\"finish_reason\":\"stop\"}],\"error\":null}\n"
        XCTAssertEqual(finished.consume(Data(ok.utf8)), ["Hi"])
        XCTAssertNil(finished.failure)
    }

    func testNonStreamingLengthStopIsNotAFinishedAnswer() {
        let body = Data("{\"choices\":[{\"message\":{\"content\":\"Half an ans\"},\"finish_reason\":\"length\"}]}".utf8)
        XCTAssertThrowsError(
            try LocalHTTPTransformBackend.decodeNonStreamingResponse(data: body, api: .openAIChatCompletions)
        ) { XCTAssertEqual($0 as? AITransformError, .responseTruncated) }
    }

    private func parse(
        _ api: LocalLLMEndpointRoute.API,
        _ body: String
    ) -> (text: String, failure: AITransformError?) {
        var parser = LocalLLMStreamParser(api: api)
        let deltas = parser.consume(Data(body.utf8)) + parser.finish()
        return (deltas.joined(), parser.failure)
    }

    func testStreamCutOffBeforeTheEndIsNotAnAnswer() {
        let openHalf = #"data: {"choices":[{"delta":{"content":"Half"},"finish_reason":null}]}"# + "\n"
        let cut: [(LocalLLMEndpointRoute.API, String)] = [
            (.ollamaChat, #"{"message":{"content":"Half"},"done":false}"# + "\n"),
            (.ollamaGenerate, #"{"response":"Half","done":false}"# + "\n"),
            // How Ollama's `/v1` route ends when the model runner dies mid-answer.
            (.openAIChatCompletions, openHalf)
        ]
        for (api, body) in cut {
            XCTAssertEqual(parse(api, body).failure, .responseTruncated, body)
        }
        // Cut inside a line.
        XCTAssertNotNil(parse(.openAIChatCompletions, openHalf + #"data: {"choices":[{"delta":{"con"#).failure)
    }

    func testOpenAICompatibleStreamsMayJustClose() {
        let plain = #"data: {"choices":[{"delta":{"content":"Done."}}]}"#
        let finished = #"data: {"choices":[{"delta":{"content":"Done."},"finish_reason":null}]}"# + "\n"
            + #"data: {"choices":[{"delta":{},"finish_reason":"stop"}]}"# + "\n"
            + #"data: {"choices":[],"usage":{"total_tokens":9}}"# + "\n"
        for body in [plain, finished, "event: ping\n: comment\ndata: {\"object\":\"extension\"}\n" + plain] {
            XCTAssertNil(parse(.openAIChatCompletions, body).failure, body)
            XCTAssertEqual(parse(.openAIChatCompletions, body).text, "Done.", body)
        }
    }

    func testUnreadableLineFailsInsteadOfLeavingAHole() {
        var parser = LocalLLMStreamParser(api: .openAIChatCompletions)
        _ = parser.consume(Data("data: {\"choices\":[{\"delta\":{\"content\":\"".utf8) + Data([0xFF, 0x0A]))
        XCTAssertEqual(parser.failure, .decodingFailure)
        XCTAssertEqual(parse(.ollamaChat, "{\"message\":{\"content\":\n").failure, .decodingFailure)

        // A character split between chunks is not an unreadable line.
        let line = Data(#"{"message":{"content":"안녕 👋"},"done":true}"#.utf8) + Data([0x0A])
        var split = LocalLLMStreamParser(api: .ollamaChat)
        XCTAssertEqual(line.flatMap { split.consume(Data([$0])) }, ["안녕 👋"])
        XCTAssertNil(split.failure)
    }

    func testStreamParserReadsAPlainJSONBody() {
        let pretty = """
        {
          "choices": [
            {
              "index": 0,
              "message": { "content": "One.\\nTwo." },
              "finish_reason": "stop"
            }
          ]
        }
        """
        XCTAssertNil(parse(.openAIChatCompletions, pretty).failure)
        XCTAssertEqual(parse(.openAIChatCompletions, pretty).text, "One.\nTwo.")
        XCTAssertEqual(parse(.openAIChatCompletions, String(pretty.dropLast(3))).failure, .responseTruncated)
    }

    func testSecondChoiceIsNotSplicedIntoTheAnswer() throws {
        let sse = #"data: {"choices":[{"index":0,"delta":{"content":"A"}}]}"# + "\n"
            + #"data: {"choices":[{"index":1,"delta":{"content":"X"}}]}"# + "\n"
            + #"data: {"choices":[{"index":0,"delta":{"content":"B"}}]}"# + "\n"
        XCTAssertEqual(parse(.openAIChatCompletions, sse).text, "AB")
        let body = Data(#"{"choices":[{"index":1,"message":{"content":"X"}},{"index":0,"message":{"content":"A"}}]}"#.utf8)
        XCTAssertEqual(
            try LocalHTTPTransformBackend.decodeNonStreamingResponse(data: body, api: .openAIChatCompletions),
            "A"
        )
    }

    // MARK: - Context window

    func testContextSizeIsRequestedOnlyWhenNeededAndInSteps() throws {
        func size(_ input: String, loaded: Int? = nil) throws -> Int? {
            try LocalHTTPTransformBackend.contextSize(
                kind: .proofread,
                instructions: AITransformKind.proofread.instructions,
                input: input,
                loaded: loaded
            )
        }
        XCTAssertNil(try size("Teh quick brown fox."))
        XCTAssertNil(try size(String(repeating: "word ", count: 300)))
        XCTAssertEqual(try size(String(repeating: "word ", count: 1_500)), 8_192)
        XCTAssertEqual(try size(String(repeating: "word ", count: 4_000)), 16_384)
        XCTAssertEqual(try size(String(repeating: "word ", count: 8_000)), 32_768)
        // As many characters as the 300-word sample, but about a token each.
        XCTAssertEqual(try size(String(repeating: "안녕하세요", count: 300)), 8_192)
        XCTAssertThrowsError(try size(String(repeating: "word ", count: 30_000))) {
            guard case .inputTooLarge = $0 as? AITransformError else { return XCTFail("\($0)") }
        }
        // A server set up with a larger window keeps it: no reload, and no limit of ours.
        XCTAssertNil(try size("Teh quick brown fox.", loaded: 131_072))
        XCTAssertEqual(try size(String(repeating: "word ", count: 1_500), loaded: 131_072), 131_072)
        XCTAssertEqual(try size(String(repeating: "word ", count: 30_000), loaded: 131_072), 131_072)
        XCTAssertEqual(try size(String(repeating: "word ", count: 1_500), loaded: 4_096), 8_192)
    }

    func testLoadedOllamaWindowIsReused() async throws {
        let session = makeStubSession()
        defer { session.invalidateAndCancel() }
        let bodies = ThreadSafeArray<String>()
        LocalTransformStubURLProtocol.setHandler { request in
            let answer: String
            if request.url?.path == "/api/ps" {
                answer = #"{"models":[{"name":"other:latest","context_length":4096},"#
                    + #"{"name":"llama3.2:3b","context_length":131072}]}"#
            } else {
                bodies.append(LocalTransformStubURLProtocol.bodyText(of: request))
                answer = #"{"message":{"content":"Shorter."},"done":true}"#
            }
            return .stream(statusCode: 200, chunks: [Data(answer.utf8)], chunkDelayNanoseconds: 0)
        }
        let backend = try makeBackend(endpoint: "http://127.0.0.1:11434/api/chat", session: session)
        let huge = String(repeating: "A plain sentence here. ", count: 5_000)
        let result = await backend.transform(kind: .condense, input: huge)
        XCTAssertEqual(result, .success("Shorter. "))
        XCTAssertEqual(bodies.snapshot().count, 1)
        XCTAssertTrue(bodies.snapshot().first?.contains(#""num_ctx":131072"#) == true)
    }

    func testOllamaRequestsRefuseSilentTruncation() throws {
        for path in ["api/chat", "api/generate"] {
            let route = try LocalLLMEndpointRoute.resolve(
                try XCTUnwrap(URL(string: "http://localhost:11434/\(path)"))
            )
            for contextSize in [nil, 8_192] as [Int?] {
                let request = try LocalHTTPTransformBackend.buildRequest(
                    route: route,
                    model: "m",
                    systemInstructions: "S",
                    userPrompt: "U",
                    temperature: 0,
                    stream: false,
                    timeout: 5,
                    contextSize: contextSize
                )
                let body = try XCTUnwrap(
                    JSONSerialization.jsonObject(with: try XCTUnwrap(request.httpBody)) as? [String: Any]
                )
                XCTAssertEqual(body["truncate"] as? Bool, false)
                XCTAssertEqual(body["shift"] as? Bool, false)
                XCTAssertEqual((body["options"] as? [String: Any])?["num_ctx"] as? Int, contextSize)
            }
        }
    }

    func testFullContextErrorIsNotReportedAsAnUnreachableServer() throws {
        let response = try XCTUnwrap(HTTPURLResponse(
            url: try XCTUnwrap(URL(string: "http://localhost:8080/v1/chat/completions")),
            statusCode: 400,
            httpVersion: "HTTP/1.1",
            headerFields: nil
        ))
        for (body, expected) in [
            (#"{"error":"the input length exceeds the context length"}"#, AITransformError.exceededContextWindowSize),
            (#"{"error":{"type":"exceed_context_size_error"}}"#, .exceededContextWindowSize),
            (#"{"error":"model not found"}"#, .localServerUnreachable)
        ] {
            XCTAssertThrowsError(
                try LocalHTTPTransformBackend.validateHTTPResponse(response, body: Data(body.utf8))
            ) { XCTAssertEqual($0 as? AITransformError, expected, body) }
        }
    }

    /// The default endpoint is Ollama's `/v1` route, which cannot carry `num_ctx`.
    func testLongPromptUsesTheNativeRouteOnlyWhenOllamaServesTheEndpoint() async throws {
        let session = makeStubSession()
        defer { session.invalidateAndCancel() }
        let long = String(repeating: "A plain sentence here. ", count: 400)

        for (rootBody, expected) in [
            ("Ollama is running", ["/proxy/", "/proxy/api/ps", "/proxy/api/chat"]),
            ("<html>LM Studio</html>", ["/proxy/", "/proxy/v1/chat/completions"])
        ] {
            let paths = ThreadSafeArray<String>()
            let bodies = ThreadSafeArray<String>()
            LocalTransformStubURLProtocol.setHandler { request in
                // `URL.path` drops the trailing slash.
                let path = request.url.flatMap {
                    URLComponents(url: $0, resolvingAgainstBaseURL: false)?.path
                } ?? ""
                paths.append(path)
                bodies.append(LocalTransformStubURLProtocol.bodyText(of: request))
                let answer: String
                if path == "/proxy/" {
                    answer = rootBody
                } else if path.hasSuffix("/api/chat") {
                    answer = #"{"message":{"content":"Shorter."},"done":true}"#
                } else {
                    answer = #"{"choices":[{"message":{"content":"Shorter."},"finish_reason":"stop"}]}"#
                }
                return .stream(statusCode: 200, chunks: [Data(answer.utf8)], chunkDelayNanoseconds: 0)
            }
            let backend = try makeBackend(endpoint: "http://127.0.0.1:11434/proxy/v1/chat/completions", session: session)
            let result = await backend.transform(kind: .condense, input: long)
            XCTAssertEqual(result, .success("Shorter. "), rootBody)
            XCTAssertEqual(paths.snapshot(), expected)
            XCTAssertEqual(
                bodies.snapshot().last?.contains("num_ctx"),
                rootBody == "Ollama is running",
                rootBody
            )

            // A short prompt goes straight to the configured endpoint.
            _ = await backend.transform(kind: .condense, input: "A short sentence.")
            XCTAssertEqual(paths.snapshot(), expected + ["/proxy/v1/chat/completions"])
        }
    }

    func testOversizedPromptFailsForOllamaButIsLeftToOtherServers() async throws {
        let session = makeStubSession()
        defer { session.invalidateAndCancel() }
        let huge = String(repeating: "A plain sentence here. ", count: 8_000)
        LocalTransformStubURLProtocol.setHandler { _ in
            .stream(
                statusCode: 200,
                chunks: [Data(#"{"choices":[{"message":{"content":"Shorter."}}]}"#.utf8)],
                chunkDelayNanoseconds: 0
            )
        }
        let ollama = try makeBackend(endpoint: "http://127.0.0.1:11434/api/chat", session: session)
        let refused = await ollama.transform(kind: .proofread, input: huge)
        guard case .failure(.inputTooLarge) = refused else { return XCTFail("\(refused)") }

        let other = try makeBackend(endpoint: "http://127.0.0.1:1234/v1/chat/completions", session: session)
        let answered = await other.transform(kind: .condense, input: huge)
        XCTAssertEqual(answered, .success("Shorter. "))
    }

    func testOllamaGenerateKeepsInstructionsOutOfThePrompt() throws {
        let route = try LocalLLMEndpointRoute.resolve(
            try XCTUnwrap(URL(string: "http://localhost:11434/api/generate"))
        )
        let request = try LocalHTTPTransformBackend.buildRequest(
            route: route,
            model: "m",
            systemInstructions: "SYSTEM",
            userPrompt: "USER",
            temperature: 0,
            stream: false,
            timeout: 5
        )
        let body = try XCTUnwrap(
            JSONSerialization.jsonObject(with: try XCTUnwrap(request.httpBody)) as? [String: Any]
        )
        XCTAssertEqual(body["system"] as? String, "SYSTEM")
        XCTAssertEqual(body["prompt"] as? String, "USER")
    }

    func testPostProcessRemovesReasoningBeforeTheAnswer() throws {
        let cleaned = try LocalHTTPTransformBackend.postProcess(
            raw: "<think>The user has a typo.</think>\n\nHello world.",
            input: "helo world",
            kind: .proofread,
            markdownPolicy: .stripPreservingLayout,
            preservedConstructs: []
        )
        XCTAssertEqual(cleaned, "Hello world.")
    }
}

// MARK: - Test Support

private final class StubTransformBackend: AITransformBackend, @unchecked Sendable {
    let backendID: String
    let availabilityResult: AIModelAvailability
    let transformResult: Result<String, AITransformError>

    init(
        backendID: String,
        availabilityResult: AIModelAvailability,
        transformResult: Result<String, AITransformError>
    ) {
        self.backendID = backendID
        self.availabilityResult = availabilityResult
        self.transformResult = transformResult
    }

    func availability() async -> AIModelAvailability {
        availabilityResult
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
            return utf8Text(body)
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
        return utf8Text(data)
    }

    /// Request bodies here are JSON, so a body that is not UTF-8 fails the test rather than
    /// being decoded lossily into text an assertion might still match.
    private static func utf8Text(_ data: Data) -> String {
        guard let text = String(bytes: data, encoding: .utf8) else {
            XCTFail("stubbed request body is not valid UTF-8")
            return ""
        }
        return text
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
