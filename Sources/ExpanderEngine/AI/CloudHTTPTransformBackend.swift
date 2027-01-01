import Foundation

// MARK: - Provider Adapters

/// Native direct-to-provider HTTP contract for opt-in BYOK cloud AI text transforms.
protocol CloudAIProviderAdapter: Sendable {
    var provider: CloudAIProvider { get }
    var allowedHosts: Set<String> { get }

    func buildTransformRequest(
        model: String,
        systemInstructions: String,
        userPrompt: String,
        temperature: Double,
        stream: Bool,
        apiKey: String,
        timeout: TimeInterval
    ) throws -> URLRequest

    func buildValidationRequest(
        apiKey: String,
        timeout: TimeInterval
    ) throws -> URLRequest

    func decodeNonStreamingResponse(data: Data) throws -> String
}

/// OpenAI Chat Completions adapter (`https://api.openai.com/v1/chat/completions`).
struct OpenAICloudAdapter: CloudAIProviderAdapter {
    let provider: CloudAIProvider = .openai
    var allowedHosts: Set<String> { provider.allowedHosts }

    private static let transformURL = URL(string: "https://api.openai.com/v1/chat/completions")!
    private static let validationURL = URL(string: "https://api.openai.com/v1/models")!

    func buildTransformRequest(
        model: String,
        systemInstructions: String,
        userPrompt: String,
        temperature: Double,
        stream: Bool,
        apiKey: String,
        timeout: TimeInterval
    ) throws -> URLRequest {
        let body: [String: Any] = [
            "model": model,
            "messages": [
                ["role": "system", "content": systemInstructions],
                ["role": "user", "content": userPrompt]
            ],
            "temperature": temperature,
            "stream": stream
        ]
        var request = URLRequest(url: Self.transformURL)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        if stream {
            request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        }
        request.timeoutInterval = max(1.0, timeout)
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        return request
    }

    func buildValidationRequest(apiKey: String, timeout: TimeInterval) throws -> URLRequest {
        var request = URLRequest(url: Self.validationURL)
        request.httpMethod = "GET"
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.timeoutInterval = max(1.0, timeout)
        return request
    }

    func decodeNonStreamingResponse(data: Data) throws -> String {
        try LocalHTTPTransformBackend.decodeNonStreamingResponse(
            data: data,
            api: .openAIChatCompletions
        )
    }
}

/// Anthropic Messages API adapter (`https://api.anthropic.com/v1/messages`).
struct AnthropicCloudAdapter: CloudAIProviderAdapter {
    let provider: CloudAIProvider = .anthropic
    var allowedHosts: Set<String> { provider.allowedHosts }

    static let apiVersion = "2023-06-01"
    static let defaultMaxTokens = 4_096

    /// The largest answer to ask for, below the output limit of every model still served.
    private static let maximumAnswerTokens = 32_000
    /// Room for the thinking that newer models do first, which also counts toward `max_tokens`.
    private static let thinkingAllowance = 8_192

    /// Models still served that take a `temperature` and do not think unless asked. Every newer
    /// model refuses a custom temperature, so a model that is not listed here is treated as new.
    private static let samplingModelPrefixes = [
        "claude-haiku-4-5", "claude-opus-4-5", "claude-opus-4-6", "claude-sonnet-4-6"
    ]

    static func acceptsTemperature(_ model: String) -> Bool {
        samplingModelPrefixes.contains { model.hasPrefix($0) }
    }

    /// `max_tokens` is mandatory and cuts the answer off, so a long selection has to ask for more.
    static func maxTokens(forPrompt userPrompt: String, model: String) -> Int {
        let needed = 2 * LocalHTTPTransformBackend.estimatedTokens(userPrompt)
        let answer = min(max(defaultMaxTokens, needed), maximumAnswerTokens)
        return acceptsTemperature(model) ? answer : answer + thinkingAllowance
    }

    private static let transformURL = URL(string: "https://api.anthropic.com/v1/messages")!
    private static let validationURL = URL(string: "https://api.anthropic.com/v1/models")!

    func buildTransformRequest(
        model: String,
        systemInstructions: String,
        userPrompt: String,
        temperature: Double,
        stream: Bool,
        apiKey: String,
        timeout: TimeInterval
    ) throws -> URLRequest {
        var body: [String: Any] = [
            "model": model,
            "max_tokens": Self.maxTokens(forPrompt: userPrompt, model: model),
            "system": systemInstructions,
            "messages": [
                ["role": "user", "content": userPrompt]
            ],
            "stream": stream
        ]
        if Self.acceptsTemperature(model) {
            body["temperature"] = temperature
        } else {
            // Rewriting a selection is a short task, so little thinking keeps it quick.
            body["output_config"] = ["effort": "low"]
        }
        var request = URLRequest(url: Self.transformURL)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        request.setValue(Self.apiVersion, forHTTPHeaderField: "anthropic-version")
        if stream {
            request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        }
        request.timeoutInterval = max(1.0, timeout)
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        return request
    }

    func buildValidationRequest(apiKey: String, timeout: TimeInterval) throws -> URLRequest {
        var request = URLRequest(url: Self.validationURL)
        request.httpMethod = "GET"
        request.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        request.setValue(Self.apiVersion, forHTTPHeaderField: "anthropic-version")
        request.timeoutInterval = max(1.0, timeout)
        return request
    }

    func decodeNonStreamingResponse(data: Data) throws -> String {
        struct Response: Decodable {
            struct ContentBlock: Decodable {
                let type: String?
                let text: String?
            }

            let content: [ContentBlock]
            let stopReason: String?

            enum CodingKeys: String, CodingKey {
                case content
                case stopReason = "stop_reason"
            }
        }
        guard let parsed = try? JSONDecoder().decode(Response.self, from: data) else {
            throw AITransformError.decodingFailure
        }
        if let failure = LocalLLMErrorField.failure(error: nil, stopReason: parsed.stopReason) {
            throw failure
        }
        let text = parsed.content
            .filter { $0.type == nil || $0.type == "text" }
            .compactMap(\.text)
            .joined()
        guard !text.isEmpty else {
            throw AITransformError.decodingFailure
        }
        return text
    }
}

/// Google Gemini Generative Language API adapter (`https://generativelanguage.googleapis.com`).
struct GeminiCloudAdapter: CloudAIProviderAdapter {
    let provider: CloudAIProvider = .gemini
    var allowedHosts: Set<String> { provider.allowedHosts }

    private static let validationURL = URL(
        string: "https://generativelanguage.googleapis.com/v1beta/models?pageSize=1"
    )!
    private static let allowedModelCharacters = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._"
    )

    static func transformURL(for model: String, stream: Bool) throws -> URL {
        let stripped = model.hasPrefix("models/") ? String(model.dropFirst("models/".count)) : model
        let sanitized = stripped.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !sanitized.isEmpty,
              !sanitized.contains(".."),
              sanitized.unicodeScalars.allSatisfy({ allowedModelCharacters.contains($0) }) else {
            throw AITransformError.cloudProviderUnreachable
        }
        let suffix = stream ? ":streamGenerateContent?alt=sse" : ":generateContent"
        guard let url = URL(
            string: "https://generativelanguage.googleapis.com/v1beta/models/\(sanitized)\(suffix)"
        ) else {
            throw AITransformError.cloudProviderUnreachable
        }
        return url
    }

    func buildTransformRequest(
        model: String,
        systemInstructions: String,
        userPrompt: String,
        temperature: Double,
        stream: Bool,
        apiKey: String,
        timeout: TimeInterval
    ) throws -> URLRequest {
        let url = try Self.transformURL(for: model, stream: stream)
        let body: [String: Any] = [
            "systemInstruction": [
                "parts": [
                    ["text": systemInstructions]
                ]
            ],
            "contents": [
                [
                    "role": "user",
                    "parts": [
                        ["text": userPrompt]
                    ]
                ]
            ],
            "generationConfig": [
                "temperature": temperature
            ]
        ]
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
        if stream {
            request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        }
        request.timeoutInterval = max(1.0, timeout)
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        return request
    }

    func buildValidationRequest(apiKey: String, timeout: TimeInterval) throws -> URLRequest {
        var request = URLRequest(url: Self.validationURL)
        request.httpMethod = "GET"
        request.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
        request.timeoutInterval = max(1.0, timeout)
        return request
    }

    func decodeNonStreamingResponse(data: Data) throws -> String {
        let decoded = try Self.parseGeminiPayload(data)
        if decoded.safetyBlocked {
            throw AITransformError.guardrailViolation
        }
        guard !decoded.truncated else {
            throw AITransformError.responseTruncated
        }
        guard !decoded.text.isEmpty else {
            throw AITransformError.decodingFailure
        }
        return decoded.text
    }

    struct GeminiPayload {
        let text: String
        let safetyBlocked: Bool
        /// Stopped for a reason other than being finished, so the text is a fragment.
        let truncated: Bool
        /// Gemini sends a finish reason once, with the last chunk.
        let finished: Bool
    }

    static func parseGeminiPayload(_ data: Data) throws -> GeminiPayload {
        struct Response: Decodable {
            struct Candidate: Decodable {
                struct Content: Decodable {
                    struct Part: Decodable {
                        let text: String?
                        /// True for a thought summary: the model's reasoning, not its answer.
                        let thought: Bool?
                    }

                    let parts: [Part]?
                }

                let index: Int?
                let content: Content?
                let finishReason: String?
            }

            struct PromptFeedback: Decodable { let blockReason: String? }

            let candidates: [Candidate]?
            let promptFeedback: PromptFeedback?
        }

        guard let parsed = try? JSONDecoder().decode(Response.self, from: data) else {
            throw AITransformError.decodingFailure
        }
        guard let candidate = parsed.candidates?.first(where: { ($0.index ?? 0) == 0 }) else {
            // A blocked prompt gets no candidate at all, only the reason.
            return GeminiPayload(
                text: "",
                safetyBlocked: parsed.promptFeedback?.blockReason != nil,
                truncated: false,
                finished: false
            )
        }
        let blockedReasons: Set<String> = ["SAFETY", "PROHIBITED_CONTENT", "BLOCKLIST", "RECITATION", "SPII"]
        let reason = candidate.finishReason.flatMap { $0 == "FINISH_REASON_UNSPECIFIED" ? nil : $0 }
        let isBlocked = reason.map { blockedReasons.contains($0) } ?? false
        let text = (candidate.content?.parts ?? [])
            .filter { $0.thought != true }
            .compactMap(\.text)
            .joined()
        return GeminiPayload(
            text: text,
            safetyBlocked: isBlocked,
            truncated: !isBlocked && reason != nil && reason != "STOP",
            finished: reason != nil
        )
    }
}

/// OpenRouter OpenAI-compatible adapter (`https://openrouter.ai/api/v1/chat/completions`).
struct OpenRouterCloudAdapter: CloudAIProviderAdapter {
    let provider: CloudAIProvider = .openrouter
    var allowedHosts: Set<String> { provider.allowedHosts }

    private static let transformURL = URL(string: "https://openrouter.ai/api/v1/chat/completions")!
    private static let validationURL = URL(string: "https://openrouter.ai/api/v1/models")!

    func buildTransformRequest(
        model: String,
        systemInstructions: String,
        userPrompt: String,
        temperature: Double,
        stream: Bool,
        apiKey: String,
        timeout: TimeInterval
    ) throws -> URLRequest {
        let body: [String: Any] = [
            "model": model,
            "messages": [
                ["role": "system", "content": systemInstructions],
                ["role": "user", "content": userPrompt]
            ],
            "temperature": temperature,
            "stream": stream
        ]
        var request = URLRequest(url: Self.transformURL)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("DevType", forHTTPHeaderField: "X-Title")
        if stream {
            request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        }
        request.timeoutInterval = max(1.0, timeout)
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        return request
    }

    func buildValidationRequest(apiKey: String, timeout: TimeInterval) throws -> URLRequest {
        var request = URLRequest(url: Self.validationURL)
        request.httpMethod = "GET"
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("DevType", forHTTPHeaderField: "X-Title")
        request.timeoutInterval = max(1.0, timeout)
        return request
    }

    func decodeNonStreamingResponse(data: Data) throws -> String {
        try LocalHTTPTransformBackend.decodeNonStreamingResponse(
            data: data,
            api: .openAIChatCompletions
        )
    }
}

// MARK: - Streaming SSE Parser

/// Incremental line-buffered SSE parser for cloud AI providers.
///
/// Reuses `LocalLLMStreamParser` (OpenAI SSE) for OpenAI and OpenRouter, and implements
/// native SSE parsing for Anthropic (`content_block_delta`) and Google Gemini (`candidates`).
struct CloudStreamParser: Sendable {
    let provider: CloudAIProvider
    private var openAIParser: LocalLLMStreamParser
    private var buffer = Data()
    private(set) var isDone = false
    private(set) var safetyBlocked = false
    /// The provider said why it stopped. Every one of them does, so a body that ends without it
    /// was cut off.
    private var sawFinishReason = false
    /// Set when the provider reported an error, hit its token limit or was cut off: the text so
    /// far is a fragment.
    private(set) var failure: AITransformError?

    init(provider: CloudAIProvider) {
        self.provider = provider
        self.openAIParser = LocalLLMStreamParser(api: .openAIChatCompletions)
    }

    mutating func consume(_ chunk: Data) -> [String] {
        switch provider {
        case .openai, .openrouter:
            let deltas = openAIParser.consume(chunk)
            isDone = openAIParser.isDone
            failure = openAIParser.failure
            return deltas
        case .anthropic, .gemini:
            guard !isDone, !chunk.isEmpty else { return [] }
            buffer.append(chunk)
            var deltas: [String] = []
            while !isDone, let newlineIndex = buffer.firstIndex(of: 0x0A) {
                let lineData = buffer[..<newlineIndex]
                buffer.removeSubrange(...newlineIndex)
                if let delta = parseLine(Data(lineData)) {
                    deltas.append(delta)
                }
            }
            return deltas
        }
    }

    /// Call once the body has ended. Sets `failure` when it ended before the answer did.
    mutating func finish() -> [String] {
        let deltas: [String]
        switch provider {
        case .openai, .openrouter:
            deltas = openAIParser.finish()
            isDone = openAIParser.isDone
            failure = openAIParser.failure
            sawFinishReason = openAIParser.sawFinishReason
        case .anthropic, .gemini:
            let remaining = buffer
            buffer.removeAll(keepingCapacity: false)
            deltas = isDone ? [] : (parseLine(remaining).map { [$0] } ?? [])
        }
        if failure == nil, !isDone, !sawFinishReason {
            failure = .responseTruncated
        }
        return deltas
    }

    /// A line that cannot be read is a hole in the answer, not something to skip.
    private mutating func failUnreadable() {
        failure = .decodingFailure
        isDone = true
    }

    private mutating func parseLine(_ rawLine: Data) -> String? {
        guard var line = String(data: rawLine, encoding: .utf8) else {
            failUnreadable()
            return nil
        }
        if line.hasSuffix("\r") {
            line.removeLast()
        }
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, !trimmed.hasPrefix(":") else { return nil }

        let payload: String
        if trimmed.hasPrefix("data:") {
            payload = trimmed.dropFirst(5).trimmingCharacters(in: .whitespaces)
        } else if trimmed.hasPrefix("{") {
            payload = trimmed
        } else {
            return nil
        }

        if payload == "[DONE]" {
            isDone = true
            return nil
        }

        guard let data = payload.data(using: .utf8) else { return nil }
        if payload.hasPrefix("{"), (try? JSONSerialization.jsonObject(with: data)) == nil {
            failUnreadable()
            return nil
        }

        switch provider {
        case .anthropic:
            return parseAnthropicEvent(data)
        case .gemini:
            return parseGeminiEvent(data)
        case .openai, .openrouter:
            return nil
        }
    }

    private mutating func parseAnthropicEvent(_ data: Data) -> String? {
        struct AnthropicEvent: Decodable {
            struct Delta: Decodable {
                let type: String?
                let text: String?
                let stopReason: String?

                enum CodingKeys: String, CodingKey {
                    case type, text
                    case stopReason = "stop_reason"
                }
            }

            struct ContentBlock: Decodable {
                let type: String?
                let text: String?
            }

            let type: String?
            let delta: Delta?
            let content: [ContentBlock]?
        }

        guard let event = try? JSONDecoder().decode(AnthropicEvent.self, from: data) else {
            return nil
        }
        if event.type == "error" {
            failure = .decodingFailure
            isDone = true
            return nil
        }
        // The stop reason arrives on `message_delta`, before `message_stop`.
        if let reason = event.delta?.stopReason {
            sawFinishReason = true
            if let failure = LocalLLMErrorField.failure(error: nil, stopReason: reason) {
                self.failure = failure
                isDone = true
                return nil
            }
        }
        if event.type == "message_stop" {
            isDone = true
            return nil
        }
        if event.type == "content_block_delta",
           event.delta?.type == nil || event.delta?.type == "text_delta",
           let text = event.delta?.text,
           !text.isEmpty {
            return text
        }
        // Non-SSE JSON fallback
        if let blocks = event.content {
            let joined = blocks
                .filter { $0.type == nil || $0.type == "text" }
                .compactMap(\.text)
                .joined()
            if !joined.isEmpty {
                isDone = true
                return joined
            }
        }
        return nil
    }

    private mutating func parseGeminiEvent(_ data: Data) -> String? {
        guard let payload = try? GeminiCloudAdapter.parseGeminiPayload(data) else {
            return nil
        }
        if payload.safetyBlocked {
            safetyBlocked = true
            isDone = true
            return nil
        }
        if payload.truncated {
            failure = .responseTruncated
            isDone = true
            return nil
        }
        if payload.finished { sawFinishReason = true }
        return payload.text.isEmpty ? nil : payload.text
    }
}

// MARK: - Cloud HTTP Transform Backend

/// Direct-to-provider opt-in cloud AI text-transform backend for macOS 14+.
///
/// Enforces:
/// - Live `uploadAuthorized()` consent evaluation immediately before every network attempt and retry.
/// - Typed Keychain credential lookup via `ProviderAPIKeyStore` (preserving `.missing` vs `.unavailable`).
/// - HTTPS-only allowlisted host validation, redirect refusal, and 2 MiB response byte cap via
///   `CloudEndpointSecurity`.
/// - Shared DevType post-processing (markdown stripping, prompt-echo checks, refusal/script/length
///   policies) and single-flight cancellation.
public actor CloudHTTPTransformBackend: AITransformBackend {
    public static let shared = CloudHTTPTransformBackend()

    public nonisolated let backendID = "cloud.http"
    public nonisolated let dataLocality: AIDataLocality = .cloud

    private let providerSelection: @Sendable () -> CloudAIProvider
    private let modelProvider: @Sendable (CloudAIProvider) -> String
    private let apiKeyStateProvider: @Sendable (CloudAIProvider) -> ProviderAPIKeyStore.ReadState
    private let uploadAuthorized: @Sendable () -> Bool
    private let sessionProvider: (@Sendable () -> URLSession?)?
    private let maximumResponseBytes: Int
    private let timeoutInterval: TimeInterval
    private var inFlight = false
    private var repeats = AIRepeatTracker()

    public init(
        providerSelection: @escaping @Sendable () -> CloudAIProvider = { AIPreferences.cloudProvider },
        modelProvider: @escaping @Sendable (CloudAIProvider) -> String = { AIPreferences.effectiveCloudModel(for: $0) },
        apiKeyStateProvider: @escaping @Sendable (CloudAIProvider) -> ProviderAPIKeyStore.ReadState = { provider in
            ProviderAPIKeyStore.readState(
                serviceName: provider.keychainServiceName,
                accountName: provider.keychainAccountName
            )
        },
        uploadAuthorized: @escaping @Sendable () -> Bool = { AIPreferences.hasCloudTextConsent },
        maximumResponseBytes: Int = CloudEndpointSecurity.maximumAITransformResponseBytes,
        timeoutInterval: TimeInterval = 60.0
    ) {
        self.providerSelection = providerSelection
        self.modelProvider = modelProvider
        self.apiKeyStateProvider = apiKeyStateProvider
        self.uploadAuthorized = uploadAuthorized
        self.sessionProvider = nil
        self.maximumResponseBytes = maximumResponseBytes
        self.timeoutInterval = timeoutInterval
    }

    /// Public initializer allowing deterministic `URLProtocol`-backed `URLSession` injection
    /// for offline SSE cassette replay in `AIEvalHarness` and unit/benchmark tests.
    public init(
        providerSelection: @escaping @Sendable () -> CloudAIProvider,
        modelProvider: @escaping @Sendable (CloudAIProvider) -> String,
        apiKeyStateProvider: @escaping @Sendable (CloudAIProvider) -> ProviderAPIKeyStore.ReadState,
        uploadAuthorized: @escaping @Sendable () -> Bool,
        sessionProvider: @escaping @Sendable () -> URLSession?,
        maximumResponseBytes: Int = CloudEndpointSecurity.maximumAITransformResponseBytes,
        timeoutInterval: TimeInterval = 60.0
    ) {
        self.providerSelection = providerSelection
        self.modelProvider = modelProvider
        self.apiKeyStateProvider = apiKeyStateProvider
        self.uploadAuthorized = uploadAuthorized
        self.sessionProvider = sessionProvider
        self.maximumResponseBytes = maximumResponseBytes
        self.timeoutInterval = timeoutInterval
    }

    static func adapter(for provider: CloudAIProvider) -> any CloudAIProviderAdapter {
        switch provider {
        case .openai: return OpenAICloudAdapter()
        case .anthropic: return AnthropicCloudAdapter()
        case .gemini: return GeminiCloudAdapter()
        case .openrouter: return OpenRouterCloudAdapter()
        }
    }

    /// Synchronous availability evaluation based on live consent and Keychain read state.
    public nonisolated func synchronousAvailability() -> AIModelAvailability {
        guard uploadAuthorized() else {
            return .unavailable(.cloudConsentRequired)
        }
        let provider = providerSelection()
        switch apiKeyStateProvider(provider) {
        case .available(let key):
            return key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? .unavailable(.cloudAPIKeyMissing)
                : .available
        case .missing:
            return .unavailable(.cloudAPIKeyMissing)
        case .unavailable:
            return .unavailable(.cloudKeychainUnavailable)
        }
    }

    public func availability() async -> AIModelAvailability {
        synchronousAvailability()
    }

    public nonisolated func transform(
        kind: AITransformKind,
        input: String,
        customInstructions: String? = nil,
        after previous: AITransformDiscardHandle? = nil,
        completionQueue: DispatchQueue = .main,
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

    public nonisolated func transformStreaming(
        kind: AITransformKind,
        input: String,
        customInstructions: String? = nil,
        after previous: AITransformDiscardHandle? = nil,
        onPartial: (@Sendable (String?) -> Void)?,
        completionQueue: DispatchQueue = .main,
        completion: @escaping @Sendable (Result<String, AITransformError>) -> Void
    ) -> AITransformDiscardHandle {
        let once = AITransformOnceCompletion(queue: completionQueue, handler: completion)
        let handle = AITransformDiscardHandle(once: once)
        let partialQueue = completionQueue
        let task = Task {
            await previous?.settled()
            guard !Task.isCancelled else {
                once.complete(.failure(.discarded))
                return
            }
            await self.runTransform(
                kind: kind,
                input: input,
                customInstructions: customInstructions,
                streamPartials: onPartial != nil,
                onPartial: { text in
                    guard let onPartial else { return }
                    partialQueue.async { onPartial(text) }
                },
                once: once
            )
        }
        handle.attach(task)
        return handle
    }

    public func transform(
        kind: AITransformKind,
        input: String,
        customInstructions: String? = nil
    ) async -> Result<String, AITransformError> {
        await withCheckedContinuation { continuation in
            let once = AITransformOnceCompletion(queue: .global(qos: .userInitiated)) { result in
                continuation.resume(returning: result)
            }
            Task {
                await self.runTransform(
                    kind: kind,
                    input: input,
                    customInstructions: customInstructions,
                    streamPartials: false,
                    onPartial: { _ in },
                    once: once
                )
            }
        }
    }

    // MARK: - API Key Validation

    /// Validates an API key directly against the selected provider's models endpoint.
    /// Does not require `hasCloudTextConsent` because no user text is uploaded — only a
    /// user-initiated key verification probe from Preferences.
    public func validateAPIKeyDetailed(
        _ key: String,
        for provider: CloudAIProvider
    ) async -> APIKeyValidationResult {
        let trimmedKey = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedKey.isEmpty else {
            return .invalidKey(reason: "API key cannot be empty")
        }
        if trimmedKey.contains(" ") || trimmedKey.count < 10 {
            return .invalidKey(reason: "Invalid API key format")
        }

        let adapter = Self.adapter(for: provider)
        do {
            let request = try adapter.buildValidationRequest(apiKey: trimmedKey, timeout: 6.0)
            let (_, response) = try await fetchData(
                for: request,
                allowedHosts: adapter.allowedHosts,
                maximumResponseBytes: CloudEndpointSecurity.maximumValidationResponseBytes
            )
            guard let http = response as? HTTPURLResponse else {
                return .networkError(reason: "Invalid server response")
            }
            switch http.statusCode {
            case 200...299:
                return .valid(modelName: provider.defaultModel)
            case 400, 401, 403:
                return .invalidKey(reason: "API key is invalid or unauthorized")
            case 429:
                return .rateLimited
            case 402:
                return .quotaExhausted
            default:
                return .networkError(reason: "HTTP status \(http.statusCode)")
            }
        } catch CloudEndpointSecurity.Violation.responseTooLarge {
            return .networkError(reason: "Validation response exceeded the safe size limit")
        } catch is CancellationError {
            return .networkError(reason: "Validation was cancelled")
        } catch let error as URLError {
            if error.code == .timedOut {
                return .networkError(reason: "Request timed out")
            }
            if error.code == .notConnectedToInternet || error.code == .networkConnectionLost {
                return .networkError(reason: "No internet connection")
            }
            return .networkError(reason: "Network request failed (code \(error.code.rawValue))")
        } catch {
            return .networkError(reason: "Validation request failed")
        }
    }

    // MARK: - Execution

    private struct TransformMetrics {
        let startedAtNanoseconds: UInt64 = DispatchTime.now().uptimeNanoseconds
        let inputCharacters: Int
        var timeToFirstTokenMilliseconds: Int?
        var generationCalls = 0
        var chunkCount = 0

        func elapsedMilliseconds(
            now: UInt64 = DispatchTime.now().uptimeNanoseconds
        ) -> Int {
            guard now >= startedAtNanoseconds else { return 0 }
            return Int((now - startedAtNanoseconds) / 1_000_000)
        }
    }

    private final class FirstTokenTracker: @unchecked Sendable {
        private let lock = UnfairLock()
        private var timestampNanoseconds: UInt64?

        func recordIfNeeded(now: UInt64 = DispatchTime.now().uptimeNanoseconds) {
            lock.withLock {
                if timestampNanoseconds == nil {
                    timestampNanoseconds = now
                }
            }
        }

        func elapsedMilliseconds(since startedAtNanoseconds: UInt64) -> Int? {
            let recorded = lock.withLock { timestampNanoseconds }
            guard let recorded, recorded >= startedAtNanoseconds else { return nil }
            return Int((recorded - startedAtNanoseconds) / 1_000_000)
        }
    }

    private struct TransientRetryError: Error {
        let underlying: Error
    }

    private func runTransform(
        kind: AITransformKind,
        input: String,
        customInstructions: String?,
        streamPartials: Bool,
        onPartial: @escaping @Sendable (String?) -> Void,
        once: AITransformOnceCompletion
    ) async {
        var metrics = TransformMetrics(inputCharacters: input.count)

        guard !Task.isCancelled else {
            finishTransform(kind: kind, result: .failure(.discarded), metrics: metrics, once: once)
            return
        }

        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            finishTransform(kind: kind, result: .failure(.emptyInput), metrics: metrics, once: once)
            return
        }

        if let local = AILocalTransform.run(kind: kind, input: input) {
            if case .success(let text) = local {
                AIDiagnosticsStore.shared.recordSuccess(kind: kind.rawValue)
                onPartial(text)
            }
            finishTransform(kind: kind, result: local, metrics: metrics, once: once)
            return
        }

        if kind == .custom, AIActionSelection.normalized(customInstructions ?? "") == nil {
            finishTransform(kind: kind, result: .failure(.missingInstructions), metrics: metrics, once: once)
            return
        }

        guard !inFlight else {
            finishTransform(kind: kind, result: .failure(.busy), metrics: metrics, once: once)
            return
        }

        inFlight = true
        defer { inFlight = false }

        // Fail closed before reading Keychain or constructing any request if consent is off.
        guard uploadAuthorized() else {
            recordFailure(kind: kind, error: "cloudConsentRequired", detail: "")
            finishTransform(kind: kind, result: .failure(.cloudConsentRequired), metrics: metrics, once: once)
            return
        }

        let provider = providerSelection()
        let apiKey: String
        switch apiKeyStateProvider(provider) {
        case .available(let storedKey):
            let cleanedKey = storedKey.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleanedKey.isEmpty else {
                recordFailure(kind: kind, error: "cloudAPIKeyMissing", detail: "")
                finishTransform(kind: kind, result: .failure(.cloudAPIKeyMissing), metrics: metrics, once: once)
                return
            }
            apiKey = cleanedKey
        case .missing:
            recordFailure(kind: kind, error: "cloudAPIKeyMissing", detail: "")
            finishTransform(kind: kind, result: .failure(.cloudAPIKeyMissing), metrics: metrics, once: once)
            return
        case .unavailable:
            recordFailure(kind: kind, error: "cloudKeychainUnavailable", detail: "")
            finishTransform(kind: kind, result: .failure(.cloudKeychainUnavailable), metrics: metrics, once: once)
            return
        }

        let adapter = Self.adapter(for: provider)
        let rawModel = modelProvider(provider).trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveModel = rawModel.isEmpty ? provider.defaultModel : rawModel

        var instructions = LocalHTTPTransformBackend.resolvedInstructions(
            kind: kind,
            customInstructions: customInstructions
        )
        if PreEgressPrivacyGuard.containsPlaceholder(trimmed) {
            instructions += "\n\n" + PreEgressPrivacyGuard.placeholderInstruction
        }
        let markdownPolicy = AIMarkdownStripper.policy(
            for: kind,
            customInstructions: customInstructions,
            enabled: AIPreferences.removesMarkdown
        )
        let preservedConstructs: AIMarkdownConstruct = markdownPolicy == .preserve
            ? []
            : AIMarkdownStripper.constructs(in: trimmed)

        let attempt = repeats.attempt(
            for: kind.rawValue + "\u{1f}" + instructions + "\u{1f}" + trimmed
        )
        let temperature = LocalHTTPTransformBackend.resolvedTemperature(kind: kind, attempt: attempt)
        let userPrompt = "\(kind.framing)\(trimmed)"
        let firstTokenTracker = FirstTokenTracker()

        do {
            try Task.checkCancellation()
            let request = try adapter.buildTransformRequest(
                model: effectiveModel,
                systemInstructions: instructions,
                userPrompt: userPrompt,
                temperature: temperature,
                stream: streamPartials,
                apiKey: apiKey,
                timeout: timeoutInterval
            )

            metrics.chunkCount = 1

            let raw = try await executeWithRetry(
                request: request,
                adapter: adapter,
                kind: kind,
                input: trimmed,
                streamPartials: streamPartials,
                markdownPolicy: markdownPolicy,
                preservedConstructs: preservedConstructs,
                firstTokenTracker: firstTokenTracker,
                metrics: &metrics,
                onPartial: onPartial
            )

            metrics.timeToFirstTokenMilliseconds = firstTokenTracker.elapsedMilliseconds(
                since: metrics.startedAtNanoseconds
            )

            try Task.checkCancellation()

            let cleaned = try LocalHTTPTransformBackend.postProcess(
                raw: raw,
                input: trimmed,
                kind: kind,
                markdownPolicy: markdownPolicy,
                preservedConstructs: preservedConstructs
            )
            AIDiagnosticsStore.shared.recordSuccess(kind: kind.rawValue)
            let restored = AITransformText.restoringAffixes(of: input, to: cleaned)
            finishTransform(kind: kind, result: .success(restored), metrics: metrics, once: once)
        } catch let aiError as AITransformError {
            metrics.timeToFirstTokenMilliseconds = firstTokenTracker.elapsedMilliseconds(
                since: metrics.startedAtNanoseconds
            )
            if aiError != .discarded {
                recordFailure(kind: kind, error: Self.diagnosticLabel(for: aiError), detail: "")
            }
            finishTransform(kind: kind, result: .failure(aiError), metrics: metrics, once: once)
        } catch {
            metrics.timeToFirstTokenMilliseconds = firstTokenTracker.elapsedMilliseconds(
                since: metrics.startedAtNanoseconds
            )
            let mapped = Self.mapError(error)
            if mapped != .discarded {
                let redacted = AIPromptLeakGuard.redact(
                    error.localizedDescription,
                    sources: [trimmed, kind.framing, instructions, apiKey]
                )
                recordFailure(kind: kind, error: Self.diagnosticLabel(for: mapped), detail: redacted)
            }
            finishTransform(kind: kind, result: .failure(mapped), metrics: metrics, once: once)
        }
    }

    private func executeWithRetry(
        request: URLRequest,
        adapter: any CloudAIProviderAdapter,
        kind: AITransformKind,
        input: String,
        streamPartials: Bool,
        markdownPolicy: AIMarkdownPolicy,
        preservedConstructs: AIMarkdownConstruct,
        firstTokenTracker: FirstTokenTracker,
        metrics: inout TransformMetrics,
        onPartial: @escaping @Sendable (String?) -> Void
    ) async throws -> String {
        for attemptIndex in 0...1 {
            // Consent is mutable: evaluate immediately before every network attempt and retry,
            // mirroring GeminiTranscriptionClient.
            try Task.checkCancellation()
            let authorized = uploadAuthorized()
            try Task.checkCancellation()
            guard authorized else {
                throw AITransformError.cloudConsentRequired
            }

            metrics.generationCalls += 1

            do {
                if streamPartials {
                    return try await executeStreaming(
                        request: request,
                        adapter: adapter,
                        screen: AIStreamedPartialScreen(
                            kind: kind,
                            input: input,
                            markdownPolicy: markdownPolicy,
                            preservedConstructs: preservedConstructs
                        ),
                        firstTokenTracker: firstTokenTracker,
                        onPartial: onPartial
                    )
                } else {
                    return try await executeNonStreaming(
                        request: request,
                        adapter: adapter
                    )
                }
            } catch let retryable as TransientRetryError {
                if attemptIndex == 0, !Task.isCancelled {
                    continue
                }
                throw Self.mapError(retryable.underlying)
            } catch let urlError as URLError where Self.isTransientURLError(urlError) {
                if attemptIndex == 0, !Task.isCancelled {
                    continue
                }
                throw Self.mapError(urlError)
            }
        }
        throw AITransformError.cloudProviderUnreachable
    }

    private func executeStreaming(
        request: URLRequest,
        adapter: any CloudAIProviderAdapter,
        screen: AIStreamedPartialScreen,
        firstTokenTracker: FirstTokenTracker,
        onPartial: @escaping @Sendable (String?) -> Void
    ) async throws -> String {
        let (chunks, response) = try await openStream(
            for: request,
            allowedHosts: adapter.allowedHosts,
            maximumResponseBytes: maximumResponseBytes
        )
        try Self.validateHTTPResponse(response)

        var parser = CloudStreamParser(provider: adapter.provider)
        var accumulated = ""

        for try await chunk in chunks {
            try Task.checkCancellation()
            let deltas = parser.consume(chunk)
            if parser.safetyBlocked {
                throw AITransformError.guardrailViolation
            }
            if !deltas.isEmpty {
                for delta in deltas {
                    accumulated.append(delta)
                }
                if let shown = screen.publishable(accumulated) {
                    firstTokenTracker.recordIfNeeded()
                    onPartial(shown)
                } else {
                    onPartial(nil)
                }
            }
            // After the text that came with it: some failures leave the partial usable.
            if let failure = parser.failure { throw failure }
            if parser.isDone { break }
        }

        let trailing = parser.finish()
        if parser.safetyBlocked {
            throw AITransformError.guardrailViolation
        }
        if let failure = parser.failure {
            throw failure
        }
        if !trailing.isEmpty {
            for delta in trailing {
                accumulated.append(delta)
            }
            if let shown = screen.publishable(accumulated) {
                firstTokenTracker.recordIfNeeded()
                onPartial(shown)
            } else {
                onPartial(nil)
            }
        }

        return accumulated
    }

    private func executeNonStreaming(
        request: URLRequest,
        adapter: any CloudAIProviderAdapter
    ) async throws -> String {
        let (data, response) = try await fetchData(
            for: request,
            allowedHosts: adapter.allowedHosts,
            maximumResponseBytes: maximumResponseBytes
        )
        try Self.validateHTTPResponse(response)
        return try adapter.decodeNonStreamingResponse(data: data)
    }

    private func fetchData(
        for request: URLRequest,
        allowedHosts: Set<String>,
        maximumResponseBytes: Int
    ) async throws -> (Data, URLResponse) {
        if let injected = sessionProvider?() {
            return try await CloudEndpointSecurity.data(
                for: request,
                allowedHosts: allowedHosts,
                maximumResponseBytes: maximumResponseBytes,
                using: injected
            )
        }
        return try await CloudEndpointSecurity.data(
            for: request,
            allowedHosts: allowedHosts,
            maximumResponseBytes: maximumResponseBytes
        )
    }

    private func openStream(
        for request: URLRequest,
        allowedHosts: Set<String>,
        maximumResponseBytes: Int
    ) async throws -> (AsyncThrowingStream<Data, Error>, URLResponse) {
        if let injected = sessionProvider?() {
            return try await CloudEndpointSecurity.stream(
                for: request,
                allowedHosts: allowedHosts,
                maximumResponseBytes: maximumResponseBytes,
                using: injected
            )
        }
        return try await CloudEndpointSecurity.stream(
            for: request,
            allowedHosts: allowedHosts,
            maximumResponseBytes: maximumResponseBytes
        )
    }

    // MARK: - Error Mapping & Diagnostics

    static func validateHTTPResponse(_ response: URLResponse) throws {
        guard let http = response as? HTTPURLResponse else {
            throw AITransformError.cloudProviderUnreachable
        }
        switch http.statusCode {
        case 200...299:
            return
        case 401, 403:
            throw AITransformError.cloudAuthenticationFailed
        case 402:
            throw AITransformError.cloudQuotaExhausted
        case 429:
            throw AITransformError.rateLimited
        case 500...599:
            throw TransientRetryError(underlying: URLError(.badServerResponse))
        default:
            throw AITransformError.cloudProviderUnreachable
        }
    }

    private static func isTransientURLError(_ error: URLError) -> Bool {
        switch error.code {
        case .networkConnectionLost, .badServerResponse, .cannotConnectToHost:
            return true
        default:
            return false
        }
    }

    static func mapError(_ error: Error) -> AITransformError {
        if error is CancellationError {
            return .discarded
        }
        if let urlError = error as? URLError {
            if urlError.code == .cancelled {
                return .discarded
            }
            if urlError.code == .timedOut {
                return .cloudRequestTimedOut
            }
            return .cloudProviderUnreachable
        }
        if let aiError = error as? AITransformError {
            return aiError
        }
        if let violation = error as? CloudEndpointSecurity.Violation {
            switch violation {
            case .responseTooLarge:
                return .cloudResponseTooLarge
            case .unsupportedScheme, .credentialsNotAllowed, .disallowedHost,
                 .invalidPort, .missingURL, .invalidResponseURL, .invalidResponseLimit:
                return .cloudProviderUnreachable
            }
        }
        return .cloudProviderUnreachable
    }

    private func finishTransform(
        kind: AITransformKind,
        result: Result<String, AITransformError>,
        metrics: TransformMetrics,
        once: AITransformOnceCompletion
    ) {
        let elapsedMs = metrics.elapsedMilliseconds()
        let outcome: String
        let outputCharacters: Int
        switch result {
        case .success(let text):
            outcome = "success"
            outputCharacters = text.count
        case .failure(let error):
            outcome = Self.diagnosticLabel(for: error)
            outputCharacters = 0
        }
        let run = AIDiagnosticsStore.TransformRun(
            kind: kind.rawValue,
            outcome: outcome,
            elapsedMilliseconds: elapsedMs,
            timeToFirstTokenMilliseconds: metrics.timeToFirstTokenMilliseconds,
            generationCalls: metrics.generationCalls,
            policyRetries: 0,
            chunkCount: metrics.chunkCount,
            usedLineRepair: false,
            wasPrewarmed: false,
            inputCharacters: metrics.inputCharacters,
            outputCharacters: outputCharacters
        )
        AIDiagnosticsStore.shared.recordTransformRun(run)
        let ttftLabel = metrics.timeToFirstTokenMilliseconds.map(String.init) ?? "none"
        DevTypeLog.store.debug(
            "[AI] cloud transform run kind=\(kind.rawValue, privacy: .public) outcome=\(outcome, privacy: .public) elapsedMs=\(elapsedMs, privacy: .public) ttftMs=\(ttftLabel, privacy: .public) calls=\(metrics.generationCalls, privacy: .public) chunks=\(metrics.chunkCount, privacy: .public) inChars=\(metrics.inputCharacters, privacy: .public) outChars=\(outputCharacters, privacy: .public)"
        )
        once.complete(result)
    }

    private func recordFailure(kind: AITransformKind, error: String, detail: String) {
        DevTypeLog.store.error(
            "[AI] cloud transform failed kind=\(kind.rawValue, privacy: .public) error=\(error, privacy: .public) detailChars=\(detail.count, privacy: .public)"
        )
        AIDiagnosticsStore.shared.recordFailure(
            kind: kind.rawValue,
            error: error,
            detail: detail
        )
    }

    private static func diagnosticLabel(for error: AITransformError) -> String {
        switch error {
        case .cloudConsentRequired: return "cloudConsentRequired"
        case .cloudAPIKeyMissing: return "cloudAPIKeyMissing"
        case .cloudKeychainUnavailable: return "cloudKeychainUnavailable"
        case .cloudAuthenticationFailed: return "cloudAuthenticationFailed"
        case .cloudQuotaExhausted: return "cloudQuotaExhausted"
        case .cloudRequestTimedOut: return "cloudRequestTimedOut"
        case .cloudProviderUnreachable: return "cloudProviderUnreachable"
        case .cloudResponseTooLarge: return "cloudResponseTooLarge"
        case .decodingFailure: return "decodingFailure"
        case .responseTruncated: return "responseTruncated"
        case .refusal: return "refusalProse"
        case .guardrailViolation: return "guardrailViolation"
        case .promptEcho: return "promptEcho"
        case .languageDrift: return "languageDrift"
        case .unexpectedRewrite: return "unexpectedRewrite"
        case .rateLimited: return "rateLimited"
        case .busy: return "busy"
        case .discarded: return "discarded"
        case .emptyInput: return "emptyInput"
        case .missingInstructions: return "missingInstructions"
        default: return "unknown"
        }
    }
}
