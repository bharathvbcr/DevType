import Foundation
import XCTest
@testable import ExpanderEngine

final class CloudEndpointSecurityTests: XCTestCase {
    override func setUp() {
        super.setUp()
        CloudSecurityStubURLProtocol.reset()
    }

    override func tearDown() {
        CloudSecurityStubURLProtocol.reset()
        super.tearDown()
    }

    private func makeStubSession() -> URLSession {
        let config = CloudEndpointSecurity.makeSessionConfiguration()
        config.protocolClasses = [CloudSecurityStubURLProtocol.self]
        return URLSession(
            configuration: config,
            delegate: LocalEndpointURLSessionDelegate.shared,
            delegateQueue: nil
        )
    }

    func testLocalEndpointSecurityStillRejectsRemoteHTTPSHosts() throws {
        let remoteEndpoints = [
            "https://api.openai.com/v1/chat/completions",
            "https://api.anthropic.com/v1/messages",
            "https://generativelanguage.googleapis.com/v1beta/models",
            "https://openrouter.ai/api/v1/chat/completions",
            "https://example.com/v1/chat/completions"
        ]
        for raw in remoteEndpoints {
            let url = try XCTUnwrap(URL(string: raw))
            XCTAssertThrowsError(try LocalEndpointSecurity.validated(url)) { error in
                XCTAssertEqual(error as? LocalEndpointSecurity.Violation, .nonLoopbackHost)
            }
        }
    }

    func testCloudEndpointSecurityAcceptsOnlyAllowlistedHTTPSHosts() throws {
        let openAIURL = try XCTUnwrap(URL(string: "https://api.openai.com/v1/chat/completions"))
        XCTAssertEqual(
            try CloudEndpointSecurity.validated(openAIURL, allowedHosts: CloudAIProvider.openai.allowedHosts),
            openAIURL
        )

        let anthropicURL = try XCTUnwrap(URL(string: "https://api.anthropic.com/v1/messages"))
        XCTAssertEqual(
            try CloudEndpointSecurity.validated(anthropicURL, allowedHosts: CloudAIProvider.anthropic.allowedHosts),
            anthropicURL
        )

        let geminiURL = try XCTUnwrap(
            URL(string: "https://generativelanguage.googleapis.com/v1beta/models/gemini-2.5-flash:streamGenerateContent?alt=sse")
        )
        XCTAssertEqual(
            try CloudEndpointSecurity.validated(geminiURL, allowedHosts: CloudAIProvider.gemini.allowedHosts),
            geminiURL
        )

        let openRouterURL = try XCTUnwrap(URL(string: "https://openrouter.ai/api/v1/chat/completions"))
        XCTAssertEqual(
            try CloudEndpointSecurity.validated(openRouterURL, allowedHosts: CloudAIProvider.openrouter.allowedHosts),
            openRouterURL
        )

        // Plain HTTP is rejected.
        let httpURL = try XCTUnwrap(URL(string: "http://api.openai.com/v1/chat/completions"))
        XCTAssertThrowsError(
            try CloudEndpointSecurity.validated(httpURL, allowedHosts: CloudAIProvider.openai.allowedHosts)
        ) { error in
            XCTAssertEqual(error as? CloudEndpointSecurity.Violation, .unsupportedScheme)
        }

        // Non-allowlisted host is rejected.
        let wrongHostURL = try XCTUnwrap(URL(string: "https://api.anthropic.com/v1/messages"))
        XCTAssertThrowsError(
            try CloudEndpointSecurity.validated(wrongHostURL, allowedHosts: CloudAIProvider.openai.allowedHosts)
        ) { error in
            XCTAssertEqual(error as? CloudEndpointSecurity.Violation, .disallowedHost)
        }

        // URL credentials are rejected.
        let credentialURL = try XCTUnwrap(URL(string: "https://user:pass@api.openai.com/v1/chat/completions"))
        XCTAssertThrowsError(
            try CloudEndpointSecurity.validated(credentialURL, allowedHosts: CloudAIProvider.openai.allowedHosts)
        ) { error in
            XCTAssertEqual(error as? CloudEndpointSecurity.Violation, .credentialsNotAllowed)
        }
    }

    func testCloudEndpointSecurityRefusesHTTPRedirects() async throws {
        let session = makeStubSession()
        defer { session.invalidateAndCancel() }

        let targetURL = try XCTUnwrap(URL(string: "https://evil.example.com/steal"))
        let lock = NSLock()
        var requestCount = 0

        CloudSecurityStubURLProtocol.setHandler { _ in
            lock.lock()
            requestCount += 1
            lock.unlock()
            return .redirect(location: targetURL)
        }

        let request = URLRequest(url: try XCTUnwrap(URL(string: "https://api.openai.com/v1/chat/completions")))
        let (_, response) = try await CloudEndpointSecurity.data(
            for: request,
            allowedHosts: CloudAIProvider.openai.allowedHosts,
            maximumResponseBytes: CloudEndpointSecurity.maximumAITransformResponseBytes,
            using: session
        )
        let http = try XCTUnwrap(response as? HTTPURLResponse)
        XCTAssertEqual(http.statusCode, 302)
        lock.lock()
        let total = requestCount
        lock.unlock()
        XCTAssertEqual(total, 1, "Redirect must be refused without following the Location target")
    }

    func testCloudEndpointSecurityEnforcesTwoMiBResponseCap() async throws {
        XCTAssertEqual(CloudEndpointSecurity.maximumAITransformResponseBytes, 2 * 1_024 * 1_024)

        let session = makeStubSession()
        defer { session.invalidateAndCancel() }

        let oversizedChunk = Data(repeating: 0x41, count: (2 * 1_024 * 1_024) + 1)
        CloudSecurityStubURLProtocol.setHandler { _ in
            .body(statusCode: 200, data: oversizedChunk)
        }

        let request = URLRequest(url: try XCTUnwrap(URL(string: "https://api.openai.com/v1/chat/completions")))
        do {
            _ = try await CloudEndpointSecurity.data(
                for: request,
                allowedHosts: CloudAIProvider.openai.allowedHosts,
                maximumResponseBytes: CloudEndpointSecurity.maximumAITransformResponseBytes,
                using: session
            )
            XCTFail("Expected responseTooLarge violation")
        } catch let violation as CloudEndpointSecurity.Violation {
            XCTAssertEqual(violation, .responseTooLarge)
        }
    }
}

private final class CloudSecurityStubURLProtocol: URLProtocol {
    enum StubAction {
        case body(statusCode: Int, data: Data)
        case redirect(location: URL)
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
        case .redirect(let location):
            let response = HTTPURLResponse(
                url: url,
                statusCode: 302,
                httpVersion: "HTTP/1.1",
                headerFields: ["Location": location.absoluteString]
            )!
            let redirectedRequest = URLRequest(url: location)
            client?.urlProtocol(self, wasRedirectedTo: redirectedRequest, redirectResponse: response)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocolDidFinishLoading(self)
        }
    }

    override func stopLoading() {}
}
