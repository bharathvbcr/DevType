import Foundation

/// Transport security boundary for opt-in direct-to-provider cloud AI requests.
///
/// Separate from `LocalEndpointSecurity` (which remains strictly locked to loopback hosts):
/// requires HTTPS, enforces a fixed host allowlist per adapter, refuses URL credentials and
/// HTTP redirects via an ephemeral `URLSession` backed by `LocalEndpointURLSessionDelegate.shared`,
/// disables cookies/disk caching/credential storage, and enforces a hard 2 MiB response byte cap.
public enum CloudEndpointSecurity {
    public enum Violation: Error, Equatable, Sendable {
        case unsupportedScheme
        case credentialsNotAllowed
        case disallowedHost
        case invalidPort
        case missingURL
        case invalidResponseURL
        case invalidResponseLimit
        case responseTooLarge
    }

    /// Maximum response size for cloud AI transforms (2 MiB, matching `LocalEndpointSecurity`).
    public static let maximumAITransformResponseBytes = LocalEndpointSecurity.maximumAITransformResponseBytes

    /// Maximum response size for API key validation probes (64 KiB).
    public static let maximumValidationResponseBytes = 64 * 1_024

    /// Validates that `endpoint` is an absolute HTTPS URL whose host is in `allowedHosts`,
    /// with no embedded URL credentials and a valid port (if specified).
    @discardableResult
    public static func validated(_ endpoint: URL, allowedHosts: Set<String>) throws -> URL {
        guard endpoint.baseURL == nil,
              let components = URLComponents(url: endpoint, resolvingAgainstBaseURL: false),
              let scheme = components.scheme?.lowercased(),
              let host = components.host?.lowercased(),
              !host.isEmpty else {
            throw Violation.disallowedHost
        }
        guard scheme == "https" else {
            throw Violation.unsupportedScheme
        }
        guard components.user == nil, components.password == nil else {
            throw Violation.credentialsNotAllowed
        }
        let normalizedAllowed = Set(allowedHosts.map { $0.lowercased() })
        guard normalizedAllowed.contains(host) else {
            throw Violation.disallowedHost
        }
        if let port = components.port, !(1...65_535).contains(port) {
            throw Violation.invalidPort
        }
        return endpoint
    }

    public static func isValid(_ endpoint: URL, allowedHosts: Set<String>) -> Bool {
        (try? validated(endpoint, allowedHosts: allowedHosts)) != nil
    }

    /// Executes a non-streaming HTTPS request against an allowlisted cloud host with redirect
    /// refusal, cooperative cancellation, and a hard byte budget.
    public static func data(
        for request: URLRequest,
        allowedHosts: Set<String>,
        maximumResponseBytes: Int = maximumAITransformResponseBytes
    ) async throws -> (Data, URLResponse) {
        try await data(
            for: request,
            allowedHosts: allowedHosts,
            maximumResponseBytes: maximumResponseBytes,
            using: session
        )
    }

    /// Session injection for deterministic `URLProtocol` tests.
    static func data(
        for request: URLRequest,
        allowedHosts: Set<String>,
        maximumResponseBytes: Int,
        using session: URLSession
    ) async throws -> (Data, URLResponse) {
        guard let requestURL = request.url else { throw Violation.missingURL }
        try validated(requestURL, allowedHosts: allowedHosts)
        guard maximumResponseBytes > 0 else { throw Violation.invalidResponseLimit }

        let transport = openTransport(for: session)
        defer { transport.close() }

        let task = transport.session.dataTask(with: request)
        let reader = LocalEndpointChunkReader(
            limit: maximumResponseBytes,
            validateResponseURL: { url in
                _ = try CloudEndpointSecurity.validated(url, allowedHosts: allowedHosts)
            },
            invalidResponseURLError: Violation.invalidResponseURL,
            responseTooLargeError: Violation.responseTooLarge
        )
        transport.delegate.attach(reader, to: task)
        defer { transport.delegate.detach(task) }

        return try await withTaskCancellationHandler {
            task.resume()
            do {
                let response = try await reader.response()
                var data = Data()
                data.reserveCapacity(min(maximumResponseBytes, 16 * 1_024))
                while let chunk = try await reader.nextChunk() {
                    if Task.isCancelled {
                        task.cancel()
                        throw CancellationError()
                    }
                    let room = maximumResponseBytes - data.count
                    guard chunk.count <= room else {
                        task.cancel()
                        throw Violation.responseTooLarge
                    }
                    data.append(chunk)
                }
                try Task.checkCancellation()
                return (data, response)
            } catch {
                task.cancel()
                if Task.isCancelled {
                    throw CancellationError()
                }
                throw error
            }
        } onCancel: {
            task.cancel()
        }
    }

    /// Streams body chunks incrementally from an allowlisted HTTPS cloud host while enforcing
    /// redirect refusal, cooperative `Task` cancellation, and a hard byte budget.
    public static func stream(
        for request: URLRequest,
        allowedHosts: Set<String>,
        maximumResponseBytes: Int = maximumAITransformResponseBytes
    ) async throws -> (AsyncThrowingStream<Data, Error>, URLResponse) {
        try await stream(
            for: request,
            allowedHosts: allowedHosts,
            maximumResponseBytes: maximumResponseBytes,
            using: session
        )
    }

    /// Session injection for deterministic `URLProtocol` streaming tests.
    static func stream(
        for request: URLRequest,
        allowedHosts: Set<String>,
        maximumResponseBytes: Int,
        using session: URLSession
    ) async throws -> (AsyncThrowingStream<Data, Error>, URLResponse) {
        guard let requestURL = request.url else { throw Violation.missingURL }
        try validated(requestURL, allowedHosts: allowedHosts)
        guard maximumResponseBytes > 0 else { throw Violation.invalidResponseLimit }

        let transport = openTransport(for: session)
        let task = transport.session.dataTask(with: request)
        let reader = LocalEndpointChunkReader(
            limit: maximumResponseBytes,
            validateResponseURL: { url in
                _ = try CloudEndpointSecurity.validated(url, allowedHosts: allowedHosts)
            },
            invalidResponseURLError: Violation.invalidResponseURL,
            responseTooLargeError: Violation.responseTooLarge
        )
        transport.delegate.attach(reader, to: task)

        let cleanup = LocalEndpointStreamCleanup(task: task, reader: reader, transport: transport)

        let response: URLResponse
        do {
            response = try await withTaskCancellationHandler {
                task.resume()
                do {
                    return try await reader.response()
                } catch {
                    cleanup.cancelAndFinish()
                    if Task.isCancelled {
                        throw CancellationError()
                    }
                    throw error
                }
            } onCancel: {
                cleanup.cancel()
            }
        } catch {
            cleanup.cancelAndFinish()
            throw error
        }

        let chunks = AsyncThrowingStream<Data, Error> { continuation in
            let producer = Task {
                var totalBytes = 0
                defer { cleanup.finish() }
                do {
                    while let chunk = try await reader.nextChunk() {
                        if Task.isCancelled {
                            cleanup.cancel()
                            continuation.finish(throwing: CancellationError())
                            return
                        }
                        let room = maximumResponseBytes - totalBytes
                        guard chunk.count <= room else {
                            cleanup.cancel()
                            continuation.finish(throwing: Violation.responseTooLarge)
                            return
                        }
                        totalBytes += chunk.count
                        continuation.yield(chunk)
                    }
                    if Task.isCancelled {
                        cleanup.cancel()
                        continuation.finish(throwing: CancellationError())
                        return
                    }
                    continuation.finish()
                } catch {
                    cleanup.cancel()
                    if Task.isCancelled {
                        continuation.finish(throwing: CancellationError())
                    } else {
                        continuation.finish(throwing: error)
                    }
                }
            }
            continuation.onTermination = { _ in
                producer.cancel()
                cleanup.cancelAndFinish()
            }
        }

        return (chunks, response)
    }

    private static func openTransport(for session: URLSession) -> LocalEndpointTransport {
        if let delegate = session.delegate as? LocalEndpointURLSessionDelegate {
            return LocalEndpointTransport(session: session, delegate: delegate, ownsSession: false)
        }
        let delegate = LocalEndpointURLSessionDelegate.shared
        let owned = URLSession(
            configuration: session.configuration,
            delegate: delegate,
            delegateQueue: nil
        )
        return LocalEndpointTransport(session: owned, delegate: delegate, ownsSession: true)
    }

    /// Creates an ephemeral `URLSession` with redirect refusal and custom `URLProtocol` classes
    /// for deterministic offline SSE cassette replay and unit/benchmark tests.
    public static func makeSession(protocolClasses: [AnyClass]) -> URLSession {
        let configuration = makeSessionConfiguration()
        configuration.protocolClasses = protocolClasses
        return URLSession(
            configuration: configuration,
            delegate: LocalEndpointURLSessionDelegate.shared,
            delegateQueue: nil
        )
    }

    static func makeSessionConfiguration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.waitsForConnectivity = false
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.urlCache = nil
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        return configuration
    }

    private static let session: URLSession = URLSession(
        configuration: makeSessionConfiguration(),
        delegate: LocalEndpointURLSessionDelegate.shared,
        delegateQueue: nil
    )
}
