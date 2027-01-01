import Foundation
import Security
import XCTest
@testable import ExpanderEngine

final class CloudHTTPTransformBackendTests: XCTestCase {
    private var savedRemovesMarkdown = true
    private var savedProviderMode: AIProviderMode = .appleIntelligence
    private var savedCloudConsent = false

    override func setUp() {
        super.setUp()
        savedRemovesMarkdown = AIPreferences.removesMarkdown
        savedProviderMode = AIPreferences.providerMode
        savedCloudConsent = AIPreferences.hasCloudTextConsent
        AIPreferences.removesMarkdown = true
        CloudTransformStubURLProtocol.reset()
    }

    override func tearDown() {
        CloudTransformStubURLProtocol.reset()
        AIPreferences.removesMarkdown = savedRemovesMarkdown
        AIPreferences.providerMode = savedProviderMode
        AIPreferences.hasCloudTextConsent = savedCloudConsent
        super.tearDown()
    }

    private func makeStubSession() -> URLSession {
        let config = CloudEndpointSecurity.makeSessionConfiguration()
        config.protocolClasses = [CloudTransformStubURLProtocol.self]
        return URLSession(
            configuration: config,
            delegate: LocalEndpointURLSessionDelegate.shared,
            delegateQueue: nil
        )
    }

    private func makeBackend(
        provider: CloudAIProvider,
        model: String? = nil,
        keyState: ProviderAPIKeyStore.ReadState = .available("sk-test-1234567890"),
        uploadAuthorized: @escaping @Sendable () -> Bool = { true },
        session: URLSession,
        maximumResponseBytes: Int = CloudEndpointSecurity.maximumAITransformResponseBytes
    ) -> CloudHTTPTransformBackend {
        CloudHTTPTransformBackend(
            providerSelection: { provider },
            modelProvider: { model ?? $0.defaultModel },
            apiKeyStateProvider: { _ in keyState },
            uploadAuthorized: uploadAuthorized,
            sessionProvider: { session },
            maximumResponseBytes: maximumResponseBytes,
            timeoutInterval: 10.0
        )
    }

    // MARK: - Live consent gate (attempt + retry)

    func testConsentRevokedReturnsErrorWithZeroNetworkIO() async {
        let session = makeStubSession()
        defer { session.invalidateAndCancel() }

        let counter = AtomicCounter()
        CloudTransformStubURLProtocol.setHandler { _ in
            counter.increment()
            return .body(statusCode: 200, data: Data("{}".utf8))
        }

        let backend = makeBackend(
            provider: .openai,
            uploadAuthorized: { false },
            session: session
        )
        let availability = await backend.availability()
        XCTAssertEqual(availability, .unavailable(.cloudConsentRequired))

        let result = await backend.transform(kind: .proofread, input: "teh quick fox")
        XCTAssertEqual(result, .failure(.cloudConsentRequired))
        XCTAssertEqual(counter.value, 0, "Zero network requests may occur without consent")
    }

    func testConsentRevokedBeforeRetryStopsSecondAttempt() async {
        let session = makeStubSession()
        defer { session.invalidateAndCancel() }

        let consentFlag = AtomicBool(true)
        let consentChecks = AtomicCounter()
        let networkCalls = AtomicCounter()

        CloudTransformStubURLProtocol.setHandler { _ in
            networkCalls.increment()
            // Simulate user revoking consent while the first attempt fails with 503.
            consentFlag.set(false)
            return .body(statusCode: 503, data: Data("{\"error\":\"overloaded\"}".utf8))
        }

        let backend = makeBackend(
            provider: .openai,
            uploadAuthorized: {
                consentChecks.increment()
                return consentFlag.value
            },
            session: session
        )

        let result = await backend.transform(kind: .proofread, input: "teh quick fox")
        XCTAssertEqual(result, .failure(.cloudConsentRequired))
        XCTAssertEqual(networkCalls.value, 1, "Retry must not open a second network connection after consent is revoked")
        XCTAssertGreaterThanOrEqual(consentChecks.value, 3)
    }

    // MARK: - Streaming and non-streaming across all 4 adapters

    func testOpenAIStreamingAndNonStreaming() async {
        let session = makeStubSession()
        defer { session.invalidateAndCancel() }

        let capturedAuth = AtomicString("")
        CloudTransformStubURLProtocol.setHandler { request in
            capturedAuth.set(request.value(forHTTPHeaderField: "Authorization") ?? "")
            let isStream = request.value(forHTTPHeaderField: "Accept") == "text/event-stream"
            if isStream {
                let sse = "data: {\"choices\":[{\"delta\":{\"content\":\"The quick \"}}]}\n\n"
                    + "data: {\"choices\":[{\"delta\":{\"content\":\"brown fox.\"}}]}\n\n"
                    + "data: [DONE]\n\n"
                return .stream(statusCode: 200, chunks: [Data(sse.utf8)])
            }
            let json = "{\"choices\":[{\"message\":{\"content\":\"The quick brown fox.\"}}]}"
            return .body(statusCode: 200, data: Data(json.utf8))
        }

        let backend = makeBackend(provider: .openai, session: session)

        let nonStreamResult = await backend.transform(kind: .proofread, input: "teh quick brown fox")
        XCTAssertEqual(nonStreamResult, .success("The quick brown fox."))
        XCTAssertEqual(capturedAuth.value, "Bearer sk-test-1234567890")

        let streamResult = await runStreaming(backend: backend, input: "teh quick brown fox")
        XCTAssertEqual(streamResult.final, .success("The quick brown fox."))
        XCTAssertFalse(streamResult.partials.isEmpty)
    }

    func testAnthropicStreamingAndNonStreaming() async {
        let session = makeStubSession()
        defer { session.invalidateAndCancel() }

        let capturedKey = AtomicString("")
        let capturedVersion = AtomicString("")
        CloudTransformStubURLProtocol.setHandler { request in
            capturedKey.set(request.value(forHTTPHeaderField: "x-api-key") ?? "")
            capturedVersion.set(request.value(forHTTPHeaderField: "anthropic-version") ?? "")
            let isStream = request.value(forHTTPHeaderField: "Accept") == "text/event-stream"
            if isStream {
                let sse = "event: content_block_delta\n"
                    + "data: {\"type\":\"content_block_delta\",\"delta\":{\"type\":\"text_delta\",\"text\":\"Hello \"}}\n\n"
                    + "event: content_block_delta\n"
                    + "data: {\"type\":\"content_block_delta\",\"delta\":{\"type\":\"text_delta\",\"text\":\"world.\"}}\n\n"
                    + "event: message_stop\n"
                    + "data: {\"type\":\"message_stop\"}\n\n"
                return .stream(statusCode: 200, chunks: [Data(sse.utf8)])
            }
            let json = "{\"content\":[{\"type\":\"text\",\"text\":\"Hello world.\"}]}"
            return .body(statusCode: 200, data: Data(json.utf8))
        }

        let backend = makeBackend(provider: .anthropic, session: session)

        let nonStreamResult = await backend.transform(kind: .proofread, input: "helo wrld")
        XCTAssertEqual(nonStreamResult, .success("Hello world."))
        XCTAssertEqual(capturedKey.value, "sk-test-1234567890")
        XCTAssertEqual(capturedVersion.value, AnthropicCloudAdapter.apiVersion)

        let streamResult = await runStreaming(backend: backend, input: "helo wrld")
        XCTAssertEqual(streamResult.final, .success("Hello world."))
        XCTAssertFalse(streamResult.partials.isEmpty)
    }

    func testGeminiStreamingAndNonStreaming() async {
        let session = makeStubSession()
        defer { session.invalidateAndCancel() }

        let capturedKey = AtomicString("")
        let capturedPath = AtomicString("")
        CloudTransformStubURLProtocol.setHandler { request in
            capturedKey.set(request.value(forHTTPHeaderField: "x-goog-api-key") ?? "")
            capturedPath.set(request.url?.absoluteString ?? "")
            if request.url?.absoluteString.contains("alt=sse") == true {
                let sse = "data: {\"candidates\":[{\"content\":{\"parts\":[{\"text\":\"Fixed \"}]}}]}\n\n"
                    + "data: {\"candidates\":[{\"content\":{\"parts\":[{\"text\":\"sentence.\"}]},"
                    + "\"finishReason\":\"STOP\"}]}\n\n"
                return .stream(statusCode: 200, chunks: [Data(sse.utf8)])
            }
            let json = "{\"candidates\":[{\"content\":{\"parts\":[{\"text\":\"Fixed sentence.\"}]}}]}"
            return .body(statusCode: 200, data: Data(json.utf8))
        }

        let backend = makeBackend(provider: .gemini, session: session)

        let nonStreamResult = await backend.transform(kind: .proofread, input: "fixd sentnce")
        XCTAssertEqual(nonStreamResult, .success("Fixed sentence."))
        XCTAssertEqual(capturedKey.value, "sk-test-1234567890")
        XCTAssertTrue(capturedPath.value.contains(":generateContent"))

        let streamResult = await runStreaming(backend: backend, input: "fixd sentnce")
        XCTAssertEqual(streamResult.final, .success("Fixed sentence."))
        XCTAssertTrue(capturedPath.value.contains(":streamGenerateContent?alt=sse"))
    }

    func testOpenRouterStreamingAndNonStreaming() async {
        let session = makeStubSession()
        defer { session.invalidateAndCancel() }

        let capturedHost = AtomicString("")
        CloudTransformStubURLProtocol.setHandler { request in
            capturedHost.set(request.url?.host ?? "")
            let isStream = request.value(forHTTPHeaderField: "Accept") == "text/event-stream"
            if isStream {
                let sse = "data: {\"choices\":[{\"delta\":{\"content\":\"Clean \"}}]}\n\n"
                    + "data: {\"choices\":[{\"delta\":{\"content\":\"copy.\"}}]}\n\n"
                    + "data: [DONE]\n\n"
                return .stream(statusCode: 200, chunks: [Data(sse.utf8)])
            }
            let json = "{\"choices\":[{\"message\":{\"content\":\"Clean copy.\"}}]}"
            return .body(statusCode: 200, data: Data(json.utf8))
        }

        let backend = makeBackend(provider: .openrouter, session: session)

        let nonStreamResult = await backend.transform(kind: .proofread, input: "clen copy")
        XCTAssertEqual(nonStreamResult, .success("Clean copy."))
        XCTAssertEqual(capturedHost.value, "openrouter.ai")

        let streamResult = await runStreaming(backend: backend, input: "clen copy")
        XCTAssertEqual(streamResult.final, .success("Clean copy."))
    }

    // MARK: - Error mapping (401, 402, 429, timeout, cancellation, Keychain states)

    func testErrorMappingAcrossStatusCodesAndTransportFailures() async {
        let session = makeStubSession()
        defer { session.invalidateAndCancel() }

        let backend = makeBackend(provider: .openai, session: session)

        CloudTransformStubURLProtocol.setHandler { _ in .body(statusCode: 401, data: Data()) }
        let actual1 = await backend.transform(kind: .proofread, input: "hello")
        XCTAssertEqual(
            actual1,
            .failure(.cloudAuthenticationFailed)
        )

        CloudTransformStubURLProtocol.setHandler { _ in .body(statusCode: 402, data: Data()) }
        let actual2 = await backend.transform(kind: .proofread, input: "hello")
        XCTAssertEqual(
            actual2,
            .failure(.cloudQuotaExhausted)
        )

        CloudTransformStubURLProtocol.setHandler { _ in .body(statusCode: 429, data: Data()) }
        let actual3 = await backend.transform(kind: .proofread, input: "hello")
        XCTAssertEqual(
            actual3,
            .failure(.rateLimited)
        )

        CloudTransformStubURLProtocol.setHandler { _ in .error(URLError(.timedOut)) }
        let actual4 = await backend.transform(kind: .proofread, input: "hello")
        XCTAssertEqual(
            actual4,
            .failure(.cloudRequestTimedOut)
        )

        CloudTransformStubURLProtocol.setHandler { _ in .error(URLError(.cancelled)) }
        let actual5 = await backend.transform(kind: .proofread, input: "hello")
        XCTAssertEqual(
            actual5,
            .failure(.discarded)
        )

        let missingKeyBackend = makeBackend(provider: .anthropic, keyState: .missing, session: session)
        let actual8 = await missingKeyBackend.availability()
        XCTAssertEqual(actual8, .unavailable(.cloudAPIKeyMissing))
        let actual6 = await missingKeyBackend.transform(kind: .proofread, input: "hello")
        XCTAssertEqual(
            actual6,
            .failure(.cloudAPIKeyMissing)
        )

        let lockedKeychainBackend = makeBackend(
            provider: .gemini,
            keyState: .unavailable(.keychainStatus(errSecInteractionNotAllowed)),
            session: session
        )
        let actual9 = await lockedKeychainBackend.availability()
        XCTAssertEqual(actual9, .unavailable(.cloudKeychainUnavailable))
        let actual7 = await lockedKeychainBackend.transform(kind: .proofread, input: "hello")
        XCTAssertEqual(
            actual7,
            .failure(.cloudKeychainUnavailable)
        )
    }

    // MARK: - Router isolation (.appleIntelligence default, .automatic never cloud, .cloudProvider routes to cloud)

    func testRouterDefaultsToAppleNeverRoutesAutomaticToCloudAndRoutesCloudProvider() async {
        XCTAssertEqual(AIPreferences.defaultProviderMode, .appleIntelligence)

        let localSpy = SpyBackend(backendID: "spy.local", availabilityResult: .unavailable(.localServerUnreachable))
        let cloudSpy = SpyBackend(backendID: "spy.cloud", availabilityResult: .available)

        // `.automatic` must never fall back to cloud even when Apple, embedded, and local are unavailable.
        let automaticRouter = AITransformRouter(
            appleBackend: nil,
            embeddedBackend: nil,
            localBackend: localSpy,
            cloudBackend: cloudSpy,
            cloudAvailabilityProvider: { .available },
            providerModeProvider: { .automatic }
        )
        _ = await automaticRouter.transform(kind: .proofread, input: "hello")
        let cloudCallsInAutomatic = await cloudSpy.transformCallCount
        let localCallsInAutomatic = await localSpy.transformCallCount
        XCTAssertEqual(cloudCallsInAutomatic, 0, ".automatic must never route to cloud")
        XCTAssertEqual(localCallsInAutomatic, 1)

        // `.cloudProvider` routes directly to cloudBackend and does not touch localBackend.
        let cloudRouter = AITransformRouter(
            appleBackend: nil,
            embeddedBackend: nil,
            localBackend: localSpy,
            cloudBackend: cloudSpy,
            cloudAvailabilityProvider: { .available },
            providerModeProvider: { .cloudProvider }
        )
        XCTAssertEqual(cloudRouter.synchronousAvailability(), .available)
        let cloudResult = await cloudRouter.transform(kind: .proofread, input: "hello")
        XCTAssertEqual(cloudResult, .success("spy.cloud:hello"))
        let cloudCallsInCloudMode = await cloudSpy.transformCallCount
        let localCallsAfterCloudMode = await localSpy.transformCallCount
        XCTAssertEqual(cloudCallsInCloudMode, 1)
        XCTAssertEqual(localCallsAfterCloudMode, 1)
    }

    // MARK: - Helpers

    private func runStreaming(
        backend: CloudHTTPTransformBackend,
        input: String
    ) async -> (partials: [String], final: Result<String, AITransformError>) {
        let partialsBox = AtomicStringArray()
        // Serial, so every partial is recorded before the final result resumes the test.
        let queue = DispatchQueue(label: "devtype.test.cloud-streaming")
        let final: Result<String, AITransformError> = await withCheckedContinuation { continuation in
            _ = backend.transformStreaming(
                kind: .proofread,
                input: input,
                customInstructions: nil,
                after: nil,
                onPartial: { partial in
                    if let partial {
                        partialsBox.append(partial)
                    }
                },
                completionQueue: queue,
                completion: { result in
                    continuation.resume(returning: result)
                }
            )
        }
        return (partialsBox.values, final)
    }

    // MARK: - Fragments and reasoning

    func testTextArrivingWithAServerErrorStillReachesThePreview() async {
        let session = makeStubSession()
        defer { session.invalidateAndCancel() }
        CloudTransformStubURLProtocol.setHandler { _ in
            let sse = #"data: {"choices":[{"delta":{"content":"Hello world."}}]}"# + "\n\n"
                + #"data: {"error":{"message":"overloaded"}}"# + "\n\n"
            return .stream(statusCode: 200, chunks: [Data(sse.utf8)])
        }
        let result = await runStreaming(backend: makeBackend(provider: .openai, session: session), input: "helo wrld")
        XCTAssertEqual(result.final, .failure(.decodingFailure))
        XCTAssertEqual(result.partials, ["Hello world."])
    }

    func testStreamParserFlagsTruncatedAndErroredStreams() {
        let cases: [(CloudAIProvider, String, AITransformError)] = [
            (.anthropic, "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"max_tokens\"}}\n", .responseTruncated),
            (.anthropic, "data: {\"type\":\"error\",\"error\":{\"type\":\"overloaded_error\"}}\n", .decodingFailure),
            (.gemini, "data: {\"candidates\":[{\"finishReason\":\"MAX_TOKENS\"}]}\n", .responseTruncated),
            (.openai, "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"length\"}]}\n", .responseTruncated)
        ]
        for (provider, line, failure) in cases {
            var parser = CloudStreamParser(provider: provider)
            XCTAssertEqual(parser.consume(Data(line.utf8)), [], line)
            XCTAssertEqual(parser.failure, failure, line)
        }
    }

    private func parse(
        _ provider: CloudAIProvider,
        _ body: String
    ) -> (text: String, failure: AITransformError?, safetyBlocked: Bool) {
        var parser = CloudStreamParser(provider: provider)
        let deltas = parser.consume(Data(body.utf8)) + parser.finish()
        return (deltas.joined(), parser.failure, parser.safetyBlocked)
    }

    func testStreamThatEndsWithoutAFinishReasonIsNotAnAnswer() {
        let openAI = #"data: {"choices":[{"delta":{"content":"Half"},"finish_reason":null}]}"# + "\n\n"
        let anthropic = #"data: {"type":"content_block_delta","delta":{"type":"text_delta","text":"Half"}}"# + "\n\n"
        let gemini = #"data: {"candidates":[{"content":{"parts":[{"text":"Half"}]}}]}"# + "\n\n"
        for (provider, body) in [
            (CloudAIProvider.openai, openAI), (.openrouter, openAI), (.anthropic, anthropic), (.gemini, gemini)
        ] {
            XCTAssertEqual(parse(provider, body).failure, .responseTruncated, provider.rawValue)
        }

        // The finish reason alone is enough; `[DONE]` and `message_stop` may be missing.
        let finished: [(CloudAIProvider, String)] = [
            (.openai, openAI + #"data: {"choices":[{"delta":{},"finish_reason":"stop"}]}"#),
            (.openrouter, openAI + "data: [DONE]"),
            (.anthropic, anthropic + #"data: {"type":"message_delta","delta":{"stop_reason":"end_turn"}}"#),
            (.gemini, gemini + #"data: {"candidates":[{"finishReason":"STOP"}]}"#)
        ]
        for (provider, body) in finished {
            let result = parse(provider, body)
            XCTAssertNil(result.failure, provider.rawValue)
            XCTAssertEqual(result.text, "Half", provider.rawValue)
        }
    }

    func testFilteredAnswersAreNotDelivered() {
        XCTAssertEqual(
            parse(.openai, #"data: {"choices":[{"delta":{},"finish_reason":"content_filter"}]}"# + "\n").failure,
            .refusal
        )
        XCTAssertEqual(
            parse(.anthropic, #"data: {"type":"message_delta","delta":{"stop_reason":"refusal"}}"# + "\n").failure,
            .refusal
        )
        for body in [#"{"candidates":[{"finishReason":"RECITATION"}]}"#, #"{"promptFeedback":{"blockReason":"OTHER"}}"#] {
            XCTAssertTrue(parse(.gemini, "data: " + body + "\n").safetyBlocked, body)
            XCTAssertThrowsError(try GeminiCloudAdapter().decodeNonStreamingResponse(data: Data(body.utf8))) {
                XCTAssertEqual($0 as? AITransformError, .guardrailViolation, body)
            }
        }
        XCTAssertEqual(
            parse(.gemini, #"data: {"candidates":[{"finishReason":"OTHER"}]}"# + "\n").failure,
            .responseTruncated
        )
    }

    func testAnthropicOutputLimitGrowsWithTheSelection() {
        func limit(_ prompt: String, _ model: String) -> Int {
            AnthropicCloudAdapter.maxTokens(forPrompt: prompt, model: model)
        }
        let long = String(repeating: "word ", count: 6_000)
        XCTAssertEqual(limit("Fix this.", "claude-haiku-4-5"), AnthropicCloudAdapter.defaultMaxTokens)
        XCTAssertGreaterThan(limit(long, "claude-haiku-4-5"), 10_000)
        // Thinking counts toward the limit, so a model that thinks gets more room for the same text.
        for prompt in ["Fix this.", long] {
            XCTAssertGreaterThan(limit(prompt, "claude-haiku-5-5"), limit(prompt, "claude-haiku-4-5"))
        }
        // Haiku 4.5 refuses a request above 64,000 tokens.
        XCTAssertLessThan(limit(String(repeating: long, count: 20), "claude-haiku-4-5"), 64_000)
    }

    private func anthropicBody(model: String) throws -> [String: Any] {
        let request = try AnthropicCloudAdapter().buildTransformRequest(
            model: model,
            systemInstructions: "Proofread.",
            userPrompt: "teh fox",
            temperature: 0.2,
            stream: true,
            apiKey: "sk-test-1234567890",
            timeout: 10
        )
        let data = try XCTUnwrap(request.httpBody)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    func testAnthropicRequestLeavesOutWhatTheModelRefuses() throws {
        // Current models answer a custom temperature with a 400. An unknown name counts as current.
        for model in [CloudAIProvider.anthropic.defaultModel, "claude-sonnet-5-6", "claude-opus-4-8", "claude-next-9"] {
            let body = try anthropicBody(model: model)
            XCTAssertNil(body["temperature"], model)
            XCTAssertEqual((body["output_config"] as? [String: String])?["effort"], "low", model)
        }
        // Haiku 4.5 is the other way round: it refuses an effort level.
        for model in ["claude-haiku-4-5", "claude-haiku-4-5-20251001", "claude-sonnet-4-6"] {
            let body = try anthropicBody(model: model)
            XCTAssertEqual(body["temperature"] as? Double, 0.2, model)
            XCTAssertNil(body["output_config"], model)
        }
    }

    func testAnthropicThinkingBeforeTheAnswerIsNotDelivered() throws {
        let sse = [
            #"data: {"type":"content_block_start","index":0,"content_block":{"type":"thinking","thinking":""}}"#,
            #"data: {"type":"content_block_delta","index":0,"delta":{"type":"thinking_delta","thinking":"Fix teh."}}"#,
            #"data: {"type":"content_block_delta","index":0,"delta":{"type":"signature_delta","signature":"abc"}}"#,
            #"data: {"type":"content_block_stop","index":0}"#,
            #"data: {"type":"content_block_delta","index":1,"delta":{"type":"text_delta","text":"The fox."}}"#,
            #"data: {"type":"message_delta","delta":{"stop_reason":"end_turn"}}"#,
            #"data: {"type":"message_stop"}"#
        ].joined(separator: "\n\n") + "\n\n"
        let streamed = parse(.anthropic, sse)
        XCTAssertNil(streamed.failure)
        XCTAssertEqual(streamed.text, "The fox.")

        let json = #"{"content":[{"type":"thinking","thinking":"","signature":"abc"},"#
            + #"{"type":"text","text":"The fox."}],"stop_reason":"end_turn"}"#
        XCTAssertEqual(try AnthropicCloudAdapter().decodeNonStreamingResponse(data: Data(json.utf8)), "The fox.")
    }

    func testRetryStartsFromAnEmptyAnswer() async {
        let session = makeStubSession()
        defer { session.invalidateAndCancel() }
        let calls = AtomicCounter()
        CloudTransformStubURLProtocol.setHandler { _ in
            calls.increment()
            guard calls.value > 1 else { return .body(statusCode: 503, data: Data("Hello stale".utf8)) }
            let sse = #"data: {"choices":[{"delta":{"content":"Hello world."},"finish_reason":"stop"}]}"# + "\n\n"
            return .stream(statusCode: 200, chunks: [Data(sse.utf8)])
        }
        let result = await runStreaming(backend: makeBackend(provider: .openai, session: session), input: "helo wrld")
        XCTAssertEqual(calls.value, 2)
        XCTAssertEqual(result.final, .success("Hello world."))
        XCTAssertEqual(result.partials, ["Hello world."])
    }

    func testGeminiThoughtPartsAreNotTheAnswer() throws {
        let body = "{\"candidates\":[{\"content\":{\"parts\":["
            + "{\"text\":\"Thinking about it\",\"thought\":true},{\"text\":\"Hello.\"}]},"
            + "\"finishReason\":\"STOP\"}]}"
        XCTAssertEqual(try GeminiCloudAdapter.parseGeminiPayload(Data(body.utf8)).text, "Hello.")
    }
}

private actor SpyBackend: AITransformBackend {
    nonisolated let backendID: String
    private let availabilityResult: AIModelAvailability
    private(set) var transformCallCount = 0

    init(backendID: String, availabilityResult: AIModelAvailability) {
        self.backendID = backendID
        self.availabilityResult = availabilityResult
    }

    func availability() async -> AIModelAvailability {
        availabilityResult
    }

    nonisolated func transformStreaming(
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
        let id = backendID
        let task = Task {
            await self.recordCall()
            once.complete(.success("\(id):\(input)"))
        }
        handle.attach(task)
        return handle
    }

    func transform(
        kind: AITransformKind,
        input: String,
        customInstructions: String?
    ) async -> Result<String, AITransformError> {
        recordCall()
        return .success("\(backendID):\(input)")
    }

    private func recordCall() {
        transformCallCount += 1
    }
}

private final class AtomicCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.withLock { count } }
    func increment() { lock.withLock { count += 1 } }
}

private final class AtomicBool: @unchecked Sendable {
    private let lock = NSLock()
    private var flag: Bool
    init(_ initial: Bool) { flag = initial }
    var value: Bool { lock.withLock { flag } }
    func set(_ newValue: Bool) { lock.withLock { flag = newValue } }
}

private final class AtomicString: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: String
    init(_ initial: String) { storage = initial }
    var value: String { lock.withLock { storage } }
    func set(_ newValue: String) { lock.withLock { storage = newValue } }
}

private final class AtomicStringArray: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String] = []
    var values: [String] { lock.withLock { items } }
    func append(_ value: String) { lock.withLock { items.append(value) } }
}

private final class CloudTransformStubURLProtocol: URLProtocol {
    enum StubAction {
        case body(statusCode: Int, data: Data)
        case stream(statusCode: Int, chunks: [Data])
        case error(Error)
    }

    private static let lock = NSLock()
    private static var handler: ((URLRequest) -> StubAction)?

    static func setHandler(_ newHandler: @escaping (URLRequest) -> StubAction) {
        lock.lock()
        handler = newHandler
        lock.unlock()
    }

    static func reset() {
        lock.lock()
        handler = nil
        lock.unlock()
    }

    override static func canInit(with _: URLRequest) -> Bool { true }
    override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lock.lock()
        let current = Self.handler
        Self.lock.unlock()

        guard let url = request.url, let current else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }

        switch current(request) {
        case .body(let statusCode, let data):
            let response = HTTPURLResponse(
                url: url,
                statusCode: statusCode,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        case .stream(let statusCode, let chunks):
            let response = HTTPURLResponse(
                url: url,
                statusCode: statusCode,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "text/event-stream"]
            )!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            for chunk in chunks {
                client?.urlProtocol(self, didLoad: chunk)
            }
            client?.urlProtocolDidFinishLoading(self)
        case .error(let error):
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}
