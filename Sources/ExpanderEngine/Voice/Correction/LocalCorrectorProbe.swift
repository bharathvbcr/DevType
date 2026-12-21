import Foundation

/// Readiness probing shared by the two local HTTP correctors.
///
/// `OllamaCorrector.probe()` and `OpenAICompatibleCorrector.probe()` were the largest
/// structural clone in the engine (286 parse nodes) and differed in exactly one value: the
/// capability strings recorded on the evidence. The endpoint validation, the bounded read,
/// the status-code check and both failure classifications were identical.
///
/// Keeping this in one place matters more than the line count: an unreachable local
/// endpoint must report `temporarilyUnavailable` (retry, keep the preference) while a
/// malformed one must report `requiresConfiguration` (stop, the user has to fix it). Two
/// copies is two chances to get that distinction wrong.
/// A local HTTP corrector sharing the `LocalCorrectorProbe` readiness loop, the
/// `correct(_:)` execution pipeline, no-op `cancel(sessionID:)`, and JSON `POST` setup.
/// Concrete types supply endpoint-specific diagnostics, request building, and response decoding.
public protocol LocalHTTPCorrector: TranscriptCorrector {
    var endpointURL: URL { get }
    var modelName: String { get }
    static var probeCapabilities: [String] { get }
    static var nonLoopbackRefusalDetail: String { get }
    static var non200StatusDetail: String { get }
    static func probeRequest(endpoint: URL) throws -> URLRequest
    static func correctionRequest(
        _ request: CorrectionRequest,
        endpoint: URL,
        model: String
    ) throws -> URLRequest
    static func decodeCorrectionResponse(
        from data: Data,
        endpoint: URL
    ) throws -> (text: String, modelStopIsComplete: Bool)
}

extension LocalHTTPCorrector {
    public func probe() async -> ProviderReadiness {
        await LocalCorrectorProbe.readiness(
            endpoint: endpointURL,
            providerID: descriptor.id,
            modelVersion: modelName,
            capabilities: Self.probeCapabilities,
            makeRequest: Self.probeRequest(endpoint:)
        )
    }

    public func correct(_ request: CorrectionRequest) async throws -> CorrectionCandidate {
        let endpoint = endpointURL
        guard LocalEndpointSecurity.isValid(endpoint) else {
            throw VoiceFailure(
                stage: .correction,
                code: .endpointUnreachable,
                providerID: descriptor.id,
                retryClass: .afterUserAction,
                artifactState: .durable,
                userAction: .configureEndpoint,
                redactedDetail: Self.nonLoopbackRefusalDetail
            )
        }
        let startTime = Date()
        let urlRequest = try Self.correctionRequest(request, endpoint: endpoint, model: modelName)

        let (data, response) = try await LocalEndpointSecurity.data(
            for: urlRequest,
            maximumResponseBytes: LocalEndpointSecurity.maximumCorrectionResponseBytes
        )
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            throw VoiceFailure(
                stage: .correction,
                code: .endpointUnreachable,
                providerID: descriptor.id,
                redactedDetail: Self.non200StatusDetail
            )
        }

        let decoded = try Self.decodeCorrectionResponse(from: data, endpoint: endpoint)
        var cleaned = decoded.text
            .trimmingCharacters(in: .whitespacesAndNewlines)

        // Strip enclosing quotes if model added them
        if cleaned.hasPrefix("\"") && cleaned.hasSuffix("\"") && cleaned.count >= 2 {
            cleaned = String(cleaned.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
        }

        let latency = Date().timeIntervalSince(startTime) * 1_000
        return CorrectionCandidate(
            text: CorrectionOutputSanitizer.sanitize(
                cleaned,
                original: request.rawTranscript,
                markdown: AIPreferences.voiceMarkdownPolicy
            ),
            providerID: descriptor.id,
            modelVersion: descriptor.modelVersion,
            edits: [],
            latencyMs: latency,
            promptVersion: CorrectionPromptBuilder.version,
            refusalDetected: false,
            modelStopIsComplete: decoded.modelStopIsComplete
        )
    }

    public func cancel(sessionID: VoiceSessionID) async {}

    static func makeJSONPostRequest(
        url: URL,
        body: [String: Any],
        timeout: TimeInterval
    ) throws -> URLRequest {
        var urlRequest = URLRequest(url: url)
        urlRequest.httpMethod = "POST"
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        urlRequest.timeoutInterval = max(1.0, timeout)
        urlRequest.httpBody = try JSONSerialization.data(withJSONObject: body)
        return urlRequest
    }
}

enum LocalCorrectorProbe {
    /// Seconds before a readiness retry is worth attempting. A local server that is
    /// starting up is back within seconds; polling faster just burns the main actor.
    static let retryAfterSeconds: Double = 5.0

    static func readiness(
        endpoint: URL,
        providerID: String,
        modelVersion: String,
        capabilities: [String],
        makeRequest: (URL) throws -> URLRequest
    ) async -> ProviderReadiness {
        guard LocalEndpointSecurity.isValid(endpoint) else {
            return .requiresConfiguration(.invalidEndpointFormat)
        }
        do {
            let request = try makeRequest(endpoint)
            let (_, response) = try await LocalEndpointSecurity.data(
                for: request,
                maximumResponseBytes: LocalEndpointSecurity.maximumReadinessResponseBytes
            )
            guard let http = response as? HTTPURLResponse,
                  (200...299).contains(http.statusCode) else {
                return .temporarilyUnavailable(
                    retryAfterSeconds: retryAfterSeconds, reason: .endpointUnreachable
                )
            }
            return .ready(ProviderEvidence(
                providerID: providerID,
                modelVersion: modelVersion,
                probeTimestamp: Date(),
                capabilities: capabilities
            ))
        } catch {
            return .temporarilyUnavailable(
                retryAfterSeconds: retryAfterSeconds, reason: .endpointUnreachable
            )
        }
    }

    /// The readiness `GET` for a route, once the caller has checked the route is the shape
    /// it serves. Two seconds: a local server either answers immediately or is not running,
    /// and a dictation must not stall on finding out.
    static func request(for route: LocalCorrectionEndpointRoute) -> URLRequest {
        var request = URLRequest(url: route.readinessURL)
        request.httpMethod = "GET"
        request.timeoutInterval = 2.0
        return request
    }
}
