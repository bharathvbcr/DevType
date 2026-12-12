import Foundation

public final class OllamaCorrector: LocalHTTPCorrector, @unchecked Sendable {
    public static let probeCapabilities = ["ollamaNative", "localInference"]
    public static let nonLoopbackRefusalDetail = "Ollama refused a non-loopback endpoint"
    public static let non200StatusDetail = "Ollama returned non-200 status code"
    public let descriptor: CorrectionProviderDescriptor
    private let endpointOverride: URL?
    private let modelOverride: String?

    /// Resolved per call, not captured at construction. The registry builds providers once
    /// at launch, so a stored endpoint would pin whatever was configured then and silently
    /// ignore every later change the user makes in Preferences.
    public var endpointURL: URL { endpointOverride ?? VoicePreferences.localLLMEndpoint }
    public var modelName: String { modelOverride ?? VoicePreferences.localLLMModel }

    public init(
        endpointURL: URL? = nil,
        modelName: String? = nil
    ) {
        self.endpointOverride = endpointURL
        self.modelOverride = modelName
        self.descriptor = CorrectionProviderDescriptor(
            id: "ollama.corrector",
            displayName: "Ollama",
            modelVersion: "runtime",
            privacyRoute: .localNetworkOnly,
            supportsStructuredOutput: false
        )
    }

    public static func probeRequest(endpoint: URL) throws -> URLRequest {
        let route = try LocalCorrectionEndpointRoute.resolve(endpoint)
        guard route.isOllamaNative else {
            throw LocalCorrectionEndpointRoute.RouteError.unsupportedPath
        }
        return LocalCorrectorProbe.request(for: route)
    }

    public static func correctionRequest(
        _ request: CorrectionRequest,
        endpoint: URL,
        model: String
    ) throws -> URLRequest {
        let route = try LocalCorrectionEndpointRoute.resolve(endpoint)
        guard route.isOllamaNative else {
            throw LocalCorrectionEndpointRoute.RouteError.unsupportedPath
        }

        let systemInstruction = CorrectionPromptBuilder.systemPrompt(
            policy: request.policy,
            protectedSpans: request.protectedSpans,
            locale: request.locale,
            autoDetectLanguage: request.autoDetectLanguage
        )
        let userInstruction = CorrectionPromptBuilder.userPrompt(rawTranscript: request.rawTranscript)

        let body: [String: Any]
        switch route.api {
        case .ollamaChat:
            body = [
                "model": model,
                "messages": [
                    ["role": "system", "content": systemInstruction],
                    ["role": "user", "content": userInstruction]
                ],
                "stream": false,
                "options": [
                    "temperature": 0.0,
                    "num_predict": 1024
                ]
            ]
        case .ollamaGenerate:
            body = [
                "model": model,
                "prompt": systemInstruction + "\n\n" + userInstruction,
                "stream": false,
                "options": [
                    "temperature": 0.0,
                    "num_predict": 1024
                ]
            ]
        case .openAIChatCompletions:
            throw LocalCorrectionEndpointRoute.RouteError.unsupportedPath
        }

        return try makeJSONPostRequest(
            url: route.correctionURL,
            body: body,
            timeout: request.deadline.timeIntervalSince(Date())
        )
    }

    public static func decodeCorrectionResponse(
        from data: Data,
        endpoint: URL
    ) throws -> (text: String, modelStopIsComplete: Bool) {
        let decoded = try responseText(from: data, endpoint: endpoint)
        return (decoded.text, decoded.modelStopIsComplete)
    }

    static func responseText(from data: Data, endpoint: URL) throws -> DecodedCorrectionText {
        let route = try LocalCorrectionEndpointRoute.resolve(endpoint)
        switch route.api {
        case .ollamaChat:
            struct ChatResponse: Decodable {
                struct Message: Decodable { let content: String? }
                let message: Message?
                let done: Bool?
                let doneReason: String?

                enum CodingKeys: String, CodingKey {
                    case message
                    case done
                    case doneReason = "done_reason"
                }
            }
            let parsed = try JSONDecoder().decode(ChatResponse.self, from: data)
            let stop = CorrectionGenerationStop.classify(reason: parsed.doneReason, done: parsed.done)
            return try DecodedCorrectionText.resolve(content: parsed.message?.content, stop: stop)
        case .ollamaGenerate:
            struct GenerateResponse: Decodable {
                let response: String?
                let done: Bool?
                let doneReason: String?

                enum CodingKeys: String, CodingKey {
                    case response
                    case done
                    case doneReason = "done_reason"
                }
            }
            let parsed = try JSONDecoder().decode(GenerateResponse.self, from: data)
            let stop = CorrectionGenerationStop.classify(reason: parsed.doneReason, done: parsed.done)
            return try DecodedCorrectionText.resolve(content: parsed.response, stop: stop)
        case .openAIChatCompletions:
            throw LocalCorrectionEndpointRoute.RouteError.unsupportedPath
        }
    }
}
