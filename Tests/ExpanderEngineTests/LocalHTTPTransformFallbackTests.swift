import Foundation
import XCTest
@testable import ExpanderEngine

final class LocalHTTPTransformFallbackTests: XCTestCase {
    override func tearDown() {
        MockLocalTransformURLProtocol.reset()
        LocalEndpointSecurity.sessionOverride = nil
        super.tearDown()
    }

    private func installMockSession() {
        let config = LocalEndpointSecurity.makeSessionConfiguration()
        config.protocolClasses = [MockLocalTransformURLProtocol.self]
        LocalEndpointSecurity.sessionOverride = URLSession(configuration: config)
    }

    // MARK: - Request building

    func testBuildRequestForOllamaChatUsesNonStreamingJSONAndKindPrompts() throws {
        let endpoint = try XCTUnwrap(URL(string: "http://127.0.0.1:11434/api/chat"))
        let request = try LocalHTTPTransformFallback.buildRequest(
            kind: .proofread,
            input: "teh quick brown fox",
            endpoint: endpoint,
            model: "llama3.2",
            timeout: 25.0
        )

        XCTAssertEqual(request.url, endpoint)
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
        XCTAssertEqual(request.timeoutInterval, 25.0, accuracy: 0.01)

        let body = try XCTUnwrap(request.httpBody)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        XCTAssertEqual(json["model"] as? String, "llama3.2")
        XCTAssertEqual(json["stream"] as? Bool, false)

        let options = try XCTUnwrap(json["options"] as? [String: Any])
        XCTAssertEqual(try XCTUnwrap(options["temperature"] as? Double), AITransformKind.proofread.temperature, accuracy: 0.001)

        let messages = try XCTUnwrap(json["messages"] as? [[String: String]])
        XCTAssertEqual(messages.count, 2)
        XCTAssertEqual(messages[0]["role"], "system")
        XCTAssertEqual(messages[0]["content"], AITransformKind.proofread.instructions)
        XCTAssertEqual(messages[1]["role"], "user")
        XCTAssertEqual(messages[1]["content"], "\(AITransformKind.proofread.framing)teh quick brown fox")
    }

    func testBuildRequestForOllamaGenerateUsesNonStreamingPrompt() throws {
        let endpoint = try XCTUnwrap(URL(string: "http://localhost:11434/api/generate"))
        let request = try LocalHTTPTransformFallback.buildRequest(
            kind: .custom,
            input: "hello world",
            customInstructions: "Make it uppercase",
            endpoint: endpoint,
            model: "qwen2.5"
        )

        let body = try XCTUnwrap(request.httpBody)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        XCTAssertEqual(json["model"] as? String, "qwen2.5")
        XCTAssertEqual(json["stream"] as? Bool, false)

        let prompt = try XCTUnwrap(json["prompt"] as? String)
        XCTAssertTrue(prompt.contains(AITransformKind.custom.instructions))
        XCTAssertTrue(prompt.contains("Make it uppercase"))
        XCTAssertTrue(prompt.contains("\(AITransformKind.custom.framing)hello world"))
    }

    func testBuildRequestForOpenAICompatibleSetsStreamFalseAndMessages() throws {
        let endpoint = try XCTUnwrap(URL(string: "http://localhost:11434/v1/chat/completions"))
        let request = try LocalHTTPTransformFallback.buildRequest(
            kind: .rewrite,
            input: "We should ship soon.",
            endpoint: endpoint,
            model: "mistral"
        )

        let body = try XCTUnwrap(request.httpBody)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        XCTAssertEqual(json["model"] as? String, "mistral")
        XCTAssertEqual(json["stream"] as? Bool, false)
        XCTAssertEqual(try XCTUnwrap(json["temperature"] as? Double), AITransformKind.rewrite.temperature, accuracy: 0.001)

        let messages = try XCTUnwrap(json["messages"] as? [[String: String]])
        XCTAssertEqual(messages.count, 2)
        XCTAssertEqual(messages[0]["role"], "system")
        XCTAssertEqual(messages[0]["content"], AITransformKind.rewrite.instructions)
        XCTAssertEqual(messages[1]["role"], "user")
        XCTAssertEqual(messages[1]["content"], "\(AITransformKind.rewrite.framing)We should ship soon.")
    }

    func testDefaultTimeoutExceedsVoiceDictationWatchdog() {
        XCTAssertGreaterThan(LocalHTTPTransformFallback.defaultTimeout, 3.0)
    }

    // MARK: - Loopback security

    func testNonLoopbackEndpointIsRejectedBeforeAnyNetworkCall() async throws {
        installMockSession()
        let remote = try XCTUnwrap(URL(string: "https://example.com/v1/chat/completions"))
        MockLocalTransformURLProtocol.setHandler { _ in
            XCTFail("Non-loopback endpoint must be rejected before any network call is sent")
            throw URLError(.cannotConnectToHost)
        }

        let fallback = LocalHTTPTransformFallback(
            endpointProvider: { remote },
            modelProvider: { "llama3.2" }
        )
        let result = await fallback.transform(kind: .rewrite, input: "hello")
        XCTAssertEqual(result, .failure(.unavailable(.localLLMUnreachable)))
        XCTAssertEqual(MockLocalTransformURLProtocol.requestCount, 0)
    }

    // MARK: - Response decoding & finish reasons

    func testDecodeResponseHandlesOllamaAndOpenAICompatiblePayloads() throws {
        let ollamaChat = try XCTUnwrap(URL(string: "http://127.0.0.1:11434/api/chat"))
        let chatData = Data(#"{"message":{"content":"Fixed text."},"done":true,"done_reason":"stop"}"#.utf8)
        let chatDecoded = try LocalHTTPTransformFallback.decodeResponse(from: chatData, endpoint: ollamaChat)
        XCTAssertEqual(chatDecoded.text, "Fixed text.")
        XCTAssertTrue(chatDecoded.modelStopIsComplete)

        let ollamaGenerate = try XCTUnwrap(URL(string: "http://127.0.0.1:11434/api/generate"))
        let generateData = Data(#"{"response":"Generated text.","done":true,"done_reason":"stop"}"#.utf8)
        let generateDecoded = try LocalHTTPTransformFallback.decodeResponse(from: generateData, endpoint: ollamaGenerate)
        XCTAssertEqual(generateDecoded.text, "Generated text.")
        XCTAssertTrue(generateDecoded.modelStopIsComplete)

        let openAI = try XCTUnwrap(URL(string: "http://127.0.0.1:11434/v1/chat/completions"))
        let openAIData = Data(#"{"choices":[{"message":{"content":"Rewritten text."},"finish_reason":"stop"}]}"#.utf8)
        let openAIDecoded = try LocalHTTPTransformFallback.decodeResponse(from: openAIData, endpoint: openAI)
        XCTAssertEqual(openAIDecoded.text, "Rewritten text.")
        XCTAssertTrue(openAIDecoded.modelStopIsComplete)
    }

    func testTransformRejectsIncompleteFinishReasonForOllamaAndOpenAI() async throws {
        installMockSession()

        let openAIEndpoint = try XCTUnwrap(URL(string: "http://127.0.0.1:11434/v1/chat/completions"))
        MockLocalTransformURLProtocol.setHandler { request in
            let response = try XCTUnwrap(HTTPURLResponse(
                url: try XCTUnwrap(request.url),
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            ))
            let body = Data(#"{"choices":[{"message":{"content":"Truncated"},"finish_reason":"length"}]}"#.utf8)
            return (response, body)
        }
        let openAIFallback = LocalHTTPTransformFallback(
            endpointProvider: { openAIEndpoint },
            modelProvider: { "llama3.2" }
        )
        let openAIResult = await openAIFallback.transform(kind: .rewrite, input: "Original sentence.")
        XCTAssertEqual(openAIResult, .failure(.decodingFailure))

        let ollamaEndpoint = try XCTUnwrap(URL(string: "http://127.0.0.1:11434/api/chat"))
        MockLocalTransformURLProtocol.setHandler { request in
            let response = try XCTUnwrap(HTTPURLResponse(
                url: try XCTUnwrap(request.url),
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            ))
            let body = Data(#"{"message":{"content":"Truncated"},"done":false,"done_reason":"length"}"#.utf8)
            return (response, body)
        }
        let ollamaFallback = LocalHTTPTransformFallback(
            endpointProvider: { ollamaEndpoint },
            modelProvider: { "llama3.2" }
        )
        let ollamaResult = await ollamaFallback.transform(kind: .rewrite, input: "Original sentence.")
        XCTAssertEqual(ollamaResult, .failure(.decodingFailure))
    }

    // MARK: - Post-processing: sanitize, refusal, prompt leak, markdown

    func testTransformSanitizesWrappersStripsMarkdownAndRestoresAffixes() async throws {
        installMockSession()
        let endpoint = try XCTUnwrap(URL(string: "http://127.0.0.1:11434/v1/chat/completions"))
        MockLocalTransformURLProtocol.setHandler { request in
            let response = try XCTUnwrap(HTTPURLResponse(
                url: try XCTUnwrap(request.url),
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            ))
            let body = Data(#"{"choices":[{"message":{"content":"\"**Clean** output.\""},"finish_reason":"stop"}]}"#.utf8)
            return (response, body)
        }

        let previousRemovesMarkdown = AIPreferences.removesMarkdown
        AIPreferences.removesMarkdown = true
        defer { AIPreferences.removesMarkdown = previousRemovesMarkdown }

        let fallback = LocalHTTPTransformFallback(
            endpointProvider: { endpoint },
            modelProvider: { "llama3.2" }
        )
        let result = await fallback.transform(kind: .rewrite, input: "  messy input.  ")
        XCTAssertEqual(result, .success("  Clean output.  "))
    }

    func testTransformFiltersRefusalProse() async throws {
        installMockSession()
        let endpoint = try XCTUnwrap(URL(string: "http://127.0.0.1:11434/api/chat"))
        MockLocalTransformURLProtocol.setHandler { request in
            let response = try XCTUnwrap(HTTPURLResponse(
                url: try XCTUnwrap(request.url),
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            ))
            let body = Data(#"{"message":{"content":"I'm sorry, I can't assist with that request."},"done":true,"done_reason":"stop"}"#.utf8)
            return (response, body)
        }

        let fallback = LocalHTTPTransformFallback(
            endpointProvider: { endpoint },
            modelProvider: { "llama3.2" }
        )
        let result = await fallback.transform(kind: .rewrite, input: "Rewrite this note.")
        XCTAssertEqual(result, .failure(.refusal))
    }

    func testPostProcessRejectsPromptEcho() {
        let leaked = "Return only the corrected text — no commentary, labels, or quotes. Fixed text."
        let result = LocalHTTPTransformFallback.postProcess(
            leaked,
            kind: .proofread,
            input: "fixd text"
        )
        XCTAssertEqual(result, .failure(.promptEcho))
    }

    // MARK: - Timeout & cancellation

    func testTimeoutCancelsInFlightRequestAndReturnsFailure() async throws {
        installMockSession()
        let endpoint = try XCTUnwrap(URL(string: "http://127.0.0.1:11434/v1/chat/completions"))
        MockLocalTransformURLProtocol.setHangForever(true)

        let fallback = LocalHTTPTransformFallback(
            endpointProvider: { endpoint },
            modelProvider: { "llama3.2" },
            timeout: 0.15
        )
        let result = await fallback.transform(kind: .rewrite, input: "Hello world.")
        switch result {
        case .failure(.unknown(let detail)):
            XCTAssertTrue(detail.lowercased().contains("timed out"))
        default:
            XCTFail("Expected timeout failure, got \(result)")
        }
        XCTAssertGreaterThanOrEqual(MockLocalTransformURLProtocol.stopCount, 1)
    }

    func testDiscardHandleCancelsInFlightHTTPRequestAndDeliversDiscarded() async throws {
        installMockSession()
        let endpoint = try XCTUnwrap(URL(string: "http://127.0.0.1:11434/api/chat"))
        let started = expectation(description: "request started")
        MockLocalTransformURLProtocol.setHangForever(true, onStart: {
            started.fulfill()
        })

        let fallback = LocalHTTPTransformFallback(
            endpointProvider: { endpoint },
            modelProvider: { "llama3.2" },
            timeout: 10.0
        )

        final class ResultBox: @unchecked Sendable {
            private let lock = NSLock()
            private var stored: Result<String, AITransformError>?

            func set(_ value: Result<String, AITransformError>) {
                lock.lock()
                stored = value
                lock.unlock()
            }

            func get() -> Result<String, AITransformError>? {
                lock.lock()
                defer { lock.unlock() }
                return stored
            }
        }

        let finished = expectation(description: "discard completion")
        let resultBox = ResultBox()
        let handle = fallback.transform(
            kind: .rewrite,
            input: "Cancel me.",
            completionQueue: .main
        ) { result in
            resultBox.set(result)
            finished.fulfill()
        }

        await fulfillment(of: [started], timeout: 2.0)
        handle.discard()
        await handle.settled()
        await fulfillment(of: [finished], timeout: 2.0)

        XCTAssertEqual(resultBox.get(), .failure(.discarded))
        XCTAssertGreaterThanOrEqual(MockLocalTransformURLProtocol.stopCount, 1)
    }

    // MARK: - Readiness probe

    func testProbeReportsReadyUnreachableAndInvalidConfiguration() async throws {
        installMockSession()

        let endpoint = try XCTUnwrap(URL(string: "http://127.0.0.1:11434/v1/chat/completions"))
        MockLocalTransformURLProtocol.setHandler { request in
            XCTAssertEqual(request.httpMethod, "GET")
            XCTAssertEqual(request.url?.path, "/v1/models")
            let response = try XCTUnwrap(HTTPURLResponse(
                url: try XCTUnwrap(request.url),
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: nil
            ))
            return (response, Data(#"{"data":[]}"#.utf8))
        }
        let readyFallback = LocalHTTPTransformFallback(
            endpointProvider: { endpoint },
            modelProvider: { "llama3.2" }
        )
        let ready = await readyFallback.probe()
        XCTAssertTrue(ready.isReady)

        MockLocalTransformURLProtocol.setHandler { request in
            let response = try XCTUnwrap(HTTPURLResponse(
                url: try XCTUnwrap(request.url),
                statusCode: 503,
                httpVersion: "HTTP/1.1",
                headerFields: nil
            ))
            return (response, Data())
        }
        let unreachable = await readyFallback.probe()
        XCTAssertFalse(unreachable.isReady)

        let remote = try XCTUnwrap(URL(string: "https://example.com/v1/chat/completions"))
        let invalidFallback = LocalHTTPTransformFallback(
            endpointProvider: { remote },
            modelProvider: { "llama3.2" }
        )
        let invalid = await invalidFallback.probe()
        XCTAssertEqual(invalid, .requiresConfiguration(.invalidEndpointFormat))
    }
}

private final class MockLocalTransformURLProtocol: URLProtocol {
    typealias Handler = @Sendable (URLRequest) throws -> (HTTPURLResponse, Data)

    private static let lock = NSLock()
    private static var handler: Handler?
    private static var hangForever = false
    private static var onStart: (@Sendable () -> Void)?
    private static var _requestCount = 0
    private static var _stopCount = 0

    static var requestCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return _requestCount
    }

    static var stopCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return _stopCount
    }

    static func reset() {
        lock.lock()
        handler = nil
        hangForever = false
        onStart = nil
        _requestCount = 0
        _stopCount = 0
        lock.unlock()
    }

    static func setHandler(_ newHandler: @escaping Handler) {
        lock.lock()
        handler = newHandler
        hangForever = false
        onStart = nil
        _requestCount = 0
        _stopCount = 0
        lock.unlock()
    }

    static func setHangForever(_ value: Bool, onStart callback: (@Sendable () -> Void)? = nil) {
        lock.lock()
        handler = nil
        hangForever = value
        onStart = callback
        _requestCount = 0
        _stopCount = 0
        lock.unlock()
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let currentHandler: Handler?
        let shouldHang: Bool
        let startCallback: (@Sendable () -> Void)?
        Self.lock.lock()
        Self._requestCount += 1
        currentHandler = Self.handler
        shouldHang = Self.hangForever
        startCallback = Self.onStart
        Self.lock.unlock()

        startCallback?()
        if shouldHang {
            return
        }

        guard let currentHandler else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
            return
        }

        do {
            let (response, data) = try currentHandler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            if !data.isEmpty {
                client?.urlProtocol(self, didLoad: data)
            }
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {
        Self.lock.lock()
        Self._stopCount += 1
        Self.lock.unlock()
    }
}
