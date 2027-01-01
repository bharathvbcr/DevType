import ExpanderEngine
import Foundation

/// A single sanitized wire-format response entry recorded for offline SSE replay.
public struct CloudReplayEntry: Codable, Equatable, Sendable {
    public let id: String
    public let kind: String
    /// Substring matched against the outgoing HTTP request body (after pre-egress redaction).
    public let matchSubstring: String
    public let statusCode: Int
    public let contentType: String
    /// Ordered wire-format SSE chunks emitted when `stream == true`.
    public let sseChunks: [String]
    /// Wire-format JSON body emitted when `stream == false`.
    public let nonStreamingBody: String

    public init(
        id: String,
        kind: String,
        matchSubstring: String,
        statusCode: Int = 200,
        contentType: String = "text/event-stream",
        sseChunks: [String],
        nonStreamingBody: String
    ) {
        self.id = id
        self.kind = kind
        self.matchSubstring = matchSubstring
        self.statusCode = statusCode
        self.contentType = contentType
        self.sseChunks = sseChunks
        self.nonStreamingBody = nonStreamingBody
    }
}

/// Sanitized SSE replay cassette capturing realistic wire-format responses for one cloud provider.
public struct CloudReplayCassette: Codable, Equatable, Sendable {
    public let schemaVersion: Int
    public let provider: String
    public let model: String
    public let sanitized: Bool
    public let recordedAt: String
    public let entries: [CloudReplayEntry]

    public init(
        schemaVersion: Int = 1,
        provider: String,
        model: String,
        sanitized: Bool = true,
        recordedAt: String,
        entries: [CloudReplayEntry]
    ) {
        self.schemaVersion = schemaVersion
        self.provider = provider
        self.model = model
        self.sanitized = sanitized
        self.recordedAt = recordedAt
        self.entries = entries
    }

    public var cloudProvider: CloudAIProvider? {
        CloudAIProvider(rawValue: provider.lowercased())
    }

    public static func load(from url: URL) throws -> CloudReplayCassette {
        let data = try Data(contentsOf: url)
        return try JSONDecoder().decode(CloudReplayCassette.self, from: data)
    }

    /// Loads a cassette for `provider` from an explicit directory (`<dir>/<provider>.cassette.json`)
    /// or from the bundled `AIEvalCore/Resources/CloudCassettes` fixtures.
    public static func load(
        for provider: CloudAIProvider,
        directory: URL? = nil
    ) throws -> CloudReplayCassette {
        let filename = "\(provider.rawValue).cassette"
        if let directory {
            let fileURL = directory.appendingPathComponent("\(filename).json")
            return try load(from: fileURL)
        }
        if let url = Bundle.module.url(
            forResource: filename,
            withExtension: "json",
            subdirectory: "Resources/CloudCassettes"
        ) ?? Bundle.module.url(
            forResource: filename,
            withExtension: "json",
            subdirectory: "CloudCassettes"
        ) ?? Bundle.module.url(forResource: filename, withExtension: "json") {
            return try load(from: url)
        }
        throw CloudReplayCassetteError.missingBundledCassette(provider.rawValue)
    }

    /// Loads all four bundled provider cassettes (OpenAI, Anthropic, Google Gemini, OpenRouter).
    public static func loadAllBundled() throws -> [CloudAIProvider: CloudReplayCassette] {
        var result: [CloudAIProvider: CloudReplayCassette] = [:]
        for provider in CloudAIProvider.allCases {
            result[provider] = try load(for: provider)
        }
        return result
    }
}

public enum CloudReplayCassetteError: Error, LocalizedError, Equatable, Sendable {
    case missingBundledCassette(String)
    case unsupportedSchemaVersion(Int)
    case invalidProvider(String)
    case unsanitizedCassette(String)
    case emptyCassette(String)
    case secretDetected(entryID: String, reason: String)
    case rawPIIDetected(entryID: String, redactedCount: Int)

    public var errorDescription: String? {
        switch self {
        case .missingBundledCassette(let provider):
            return "Bundled cloud replay cassette not found for provider '\(provider)'."
        case .unsupportedSchemaVersion(let version):
            return "Unsupported cloud replay cassette schemaVersion: \(version)."
        case .invalidProvider(let provider):
            return "Unknown cloud provider in cassette: '\(provider)'."
        case .unsanitizedCassette(let provider):
            return "Cloud replay cassette for '\(provider)' is not marked sanitized=true."
        case .emptyCassette(let provider):
            return "Cloud replay cassette for '\(provider)' contains no entries."
        case .secretDetected(let entryID, let reason):
            return "Cloud replay cassette entry '\(entryID)' failed secret hygiene check: \(reason)."
        case .rawPIIDetected(let entryID, let count):
            return "Cloud replay cassette entry '\(entryID)' contains \(count) unredacted PII token(s)."
        }
    }
}

/// Validates that replay cassettes are strictly scrubbed of API keys, account tokens, and raw PII.
public enum CloudCassetteSanitizer {
    private static let forbiddenHeaderMarkers = [
        "Bearer sk-",
        "x-api-key:",
        "x-goog-api-key:"
    ]

    public static func validate(_ cassette: CloudReplayCassette) throws {
        guard cassette.schemaVersion == 1 else {
            throw CloudReplayCassetteError.unsupportedSchemaVersion(cassette.schemaVersion)
        }
        guard cassette.cloudProvider != nil else {
            throw CloudReplayCassetteError.invalidProvider(cassette.provider)
        }
        guard cassette.sanitized else {
            throw CloudReplayCassetteError.unsanitizedCassette(cassette.provider)
        }
        guard !cassette.entries.isEmpty else {
            throw CloudReplayCassetteError.emptyCassette(cassette.provider)
        }

        let cleanLedger = RecentSecretFingerprintLedger()
        for entry in cassette.entries {
            let surfaces = [entry.matchSubstring, entry.nonStreamingBody] + entry.sseChunks
            for surface in surfaces {
                for marker in forbiddenHeaderMarkers where surface.contains(marker) {
                    throw CloudReplayCassetteError.secretDetected(
                        entryID: entry.id,
                        reason: "forbidden credential marker '\(marker)'"
                    )
                }
                switch PreEgressPrivacyGuard.evaluate(input: surface, ledger: cleanLedger) {
                case .blocked(let reason):
                    throw CloudReplayCassetteError.secretDetected(
                        entryID: entry.id,
                        reason: reason.rawValue
                    )
                case .allowed(let context):
                    if context.redactedCount > 0 {
                        throw CloudReplayCassetteError.rawPIIDetected(
                            entryID: entry.id,
                            redactedCount: context.redactedCount
                        )
                    }
                }
            }
        }
    }
}

/// Thread-safe in-memory store backing `CloudCassetteReplayURLProtocol`.
public final class CloudCassetteReplayStore: @unchecked Sendable {
    public static let shared = CloudCassetteReplayStore()

    private let lock = NSLock()
    private var cassettesByHost: [String: CloudReplayCassette] = [:]
    private var requestCount = 0

    public init() {}

    public func install(_ cassettes: [CloudReplayCassette]) {
        lock.lock()
        cassettesByHost.removeAll()
        requestCount = 0
        for cassette in cassettes {
            guard let provider = cassette.cloudProvider else { continue }
            for host in provider.allowedHosts {
                cassettesByHost[host.lowercased()] = cassette
            }
        }
        lock.unlock()
    }

    public func reset() {
        lock.lock()
        cassettesByHost.removeAll()
        requestCount = 0
        lock.unlock()
    }

    public func recordedRequestCount() -> Int {
        lock.lock()
        let count = requestCount
        lock.unlock()
        return count
    }

    func match(request: URLRequest) -> (entry: CloudReplayEntry, isStreaming: Bool)? {
        guard let url = request.url, let host = url.host?.lowercased() else {
            return nil
        }
        let bodyString = Self.extractBodyText(from: request)
        let isStreaming = request.value(forHTTPHeaderField: "Accept") == "text/event-stream"
            || (url.query?.contains("alt=sse") == true)

        lock.lock()
        requestCount += 1
        let cassette = cassettesByHost[host]
        lock.unlock()

        guard let cassette else { return nil }

        // Match longest specific `matchSubstring` first so multi-PII entries beat shorter prefixes.
        let sortedEntries = cassette.entries.sorted { lhs, rhs in
            if lhs.matchSubstring.count != rhs.matchSubstring.count {
                return lhs.matchSubstring.count > rhs.matchSubstring.count
            }
            return lhs.id < rhs.id
        }
        for entry in sortedEntries where !entry.matchSubstring.isEmpty {
            if bodyString.contains(entry.matchSubstring) {
                return (entry, isStreaming)
            }
        }
        if let fallback = cassette.entries.first(where: { $0.matchSubstring.isEmpty }) {
            return (fallback, isStreaming)
        }
        return nil
    }

    private static func extractBodyText(from request: URLRequest) -> String {
        if let data = request.httpBody, let text = String(data: data, encoding: .utf8) {
            return text
        }
        guard let stream = request.httpBodyStream else { return "" }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4_096)
        while stream.hasBytesAvailable {
            let readCount = stream.read(&buffer, maxLength: buffer.count)
            if readCount <= 0 { break }
            data.append(buffer, count: readCount)
        }
        return String(data: data, encoding: .utf8) ?? ""
    }
}

/// Fail-closed `URLProtocol` that replays sanitized SSE cassettes offline without live network I/O.
public final class CloudCassetteReplayURLProtocol: URLProtocol {
    override public static func canInit(with _: URLRequest) -> Bool {
        true
    }

    override public static func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override public func startLoading() {
        guard let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        guard let matched = CloudCassetteReplayStore.shared.match(request: request) else {
            // Fail closed: never allow an unmatched replay request to reach the network.
            let headers = ["Content-Type": "application/json"]
            if let response = HTTPURLResponse(
                url: url,
                statusCode: 404,
                httpVersion: "HTTP/1.1",
                headerFields: headers
            ) {
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(
                    self,
                    didLoad: Data("{\"error\":\"no matching replay cassette entry\"}".utf8)
                )
                client?.urlProtocolDidFinishLoading(self)
            } else {
                client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
            }
            return
        }

        let contentType = matched.isStreaming ? matched.entry.contentType : "application/json"
        guard let response = HTTPURLResponse(
            url: url,
            statusCode: matched.entry.statusCode,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": contentType]
        ) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }

        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if matched.isStreaming {
            for chunk in matched.entry.sseChunks {
                client?.urlProtocol(self, didLoad: Data(chunk.utf8))
            }
        } else {
            client?.urlProtocol(self, didLoad: Data(matched.entry.nonStreamingBody.utf8))
        }
        client?.urlProtocolDidFinishLoading(self)
    }

    override public func stopLoading() {}
}
