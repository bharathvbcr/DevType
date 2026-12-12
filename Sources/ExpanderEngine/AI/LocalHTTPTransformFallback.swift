import Foundation

/// Buffered, non-streaming local HTTP fallback for AI text transforms when Apple Foundation
/// Models are unavailable (for example on macOS 14–25).
///
/// Reuses Voice's validated loopback transport (`LocalEndpointSecurity.data(for:maximumResponseBytes:)`,
/// `LocalCorrectionEndpointRoute.resolve(_:)`, `LocalCorrectorProbe.readiness(...)`, and the
/// Ollama / OpenAI-compatible response decoders) so all traffic stays strictly on loopback
/// hosts with redirect refusal and bounded response size.
public final class LocalHTTPTransformFallback: @unchecked Sendable {
    public static let shared = LocalHTTPTransformFallback()

    /// Default HTTP timeout for AI text transforms. Deliberately much longer than Voice's
    /// 3.0-second dictation watchdog because rewriting, translation, or code generation can
    /// take several seconds on local models.
    public static let defaultTimeout: TimeInterval = 30.0

    private static let providerID = "ai.local.http.fallback"
    private static let probeCapabilities = ["localHTTPTransform", "localInference"]

    private enum HTTPExecutionError: Error {
        case timedOut
    }

    private let endpointProvider: @Sendable () -> URL
    private let modelProvider: @Sendable () -> String
    private let timeout: TimeInterval
    private let maximumResponseBytes: Int
    private let latch = SingleFlightLatch()

    public init(
        endpointProvider: @escaping @Sendable () -> URL = { VoicePreferences.localLLMEndpoint },
        modelProvider: @escaping @Sendable () -> String = { VoicePreferences.localLLMModel },
        timeout: TimeInterval = LocalHTTPTransformFallback.defaultTimeout,
        maximumResponseBytes: Int = LocalEndpointSecurity.maximumCorrectionResponseBytes
    ) {
        self.endpointProvider = endpointProvider
        self.modelProvider = modelProvider
        self.timeout = timeout
        self.maximumResponseBytes = maximumResponseBytes
    }

    // MARK: - Readiness

    /// Builds the loopback readiness `GET` request for a configured local LLM endpoint.
    public static func probeRequest(endpoint: URL) throws -> URLRequest {
        let route = try LocalCorrectionEndpointRoute.resolve(endpoint)
        return LocalCorrectorProbe.request(for: route)
    }

    /// Probes the currently configured local loopback LLM endpoint via `LocalCorrectorProbe`.
    public func probe() async -> ProviderReadiness {
        let endpoint = endpointProvider()
        let model = modelProvider()
        return await LocalCorrectorProbe.readiness(
            endpoint: endpoint,
            providerID: Self.providerID,
            modelVersion: model,
            capabilities: Self.probeCapabilities,
            makeRequest: Self.probeRequest(endpoint:)
        )
    }

    // MARK: - Request building & decoding

    static func resolvedInstructions(
        kind: AITransformKind,
        customInstructions: String?
    ) -> String {
        guard let extra = AIActionSelection.normalized(customInstructions ?? "") else {
            return kind.instructions
        }
        return kind.instructions + "\n\nAdditional instructions:\n" + extra
    }

    /// Builds a non-streaming (`"stream": false`) JSON `POST` request for Ollama
    /// (`/api/chat`, `/api/generate`) or OpenAI-compatible (`/v1/chat/completions`) endpoints.
    /// Rejects non-loopback or unsupported-path endpoints before any network call is attempted.
    public static func buildRequest(
        kind: AITransformKind,
        input: String,
        customInstructions: String? = nil,
        endpoint: URL,
        model: String,
        timeout: TimeInterval = LocalHTTPTransformFallback.defaultTimeout
    ) throws -> URLRequest {
        let route = try LocalCorrectionEndpointRoute.resolve(endpoint)
        let systemInstruction = resolvedInstructions(
            kind: kind,
            customInstructions: customInstructions
        )
        let userPrompt = "\(kind.framing)\(input)"

        let body: [String: Any]
        switch route.api {
        case .ollamaChat:
            body = [
                "model": model,
                "messages": [
                    ["role": "system", "content": systemInstruction],
                    ["role": "user", "content": userPrompt]
                ],
                "stream": false,
                "options": [
                    "temperature": kind.temperature
                ]
            ]
        case .ollamaGenerate:
            body = [
                "model": model,
                "prompt": systemInstruction + "\n\n" + userPrompt,
                "stream": false,
                "options": [
                    "temperature": kind.temperature
                ]
            ]
        case .openAIChatCompletions:
            body = [
                "model": model,
                "messages": [
                    ["role": "system", "content": systemInstruction],
                    ["role": "user", "content": userPrompt]
                ],
                "temperature": kind.temperature,
                "stream": false
            ]
        }

        var urlRequest = URLRequest(url: route.correctionURL)
        urlRequest.httpMethod = "POST"
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        urlRequest.timeoutInterval = max(0.05, timeout)
        urlRequest.httpBody = try JSONSerialization.data(withJSONObject: body)
        return urlRequest
    }

    /// Decodes a buffered Ollama or OpenAI-compatible response by reusing Voice's decoders.
    public static func decodeResponse(
        from data: Data,
        endpoint: URL
    ) throws -> (text: String, modelStopIsComplete: Bool) {
        let route = try LocalCorrectionEndpointRoute.resolve(endpoint)
        if route.isOllamaNative {
            return try OllamaCorrector.decodeCorrectionResponse(from: data, endpoint: endpoint)
        }
        return try OpenAICompatibleCorrector.decodeCorrectionResponse(from: data, endpoint: endpoint)
    }

    /// Applies DevType's AI post-processing pipeline (`AIPromptEcho`, `AITransformText.sanitize`,
    /// `AIMarkdownStripper`, `AIRefusalProse`, script/length policies, `AIPromptLeakGuard`, and
    /// affix restoration) to a decoded buffered response.
    public static func postProcess(
        _ raw: String,
        kind: AITransformKind,
        input: String,
        originalInput: String? = nil,
        customInstructions: String? = nil,
        removesMarkdown: Bool = AIPreferences.removesMarkdown
    ) -> Result<String, AITransformError> {
        let trimmedInput = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let sourceForAffixes = originalInput ?? input
        let markdownPolicy = AIMarkdownStripper.policy(
            for: kind,
            customInstructions: customInstructions,
            enabled: removesMarkdown
        )
        let preservedConstructs: AIMarkdownConstruct = markdownPolicy == .preserve
            ? []
            : AIMarkdownStripper.constructs(in: trimmedInput)

        let unwrapped = AITransformText.sanitize(
            AIPromptEcho.stripped(
                raw,
                input: trimmedInput,
                phrases: AIPromptLeakGuard.phrases(for: kind)
            ),
            input: trimmedInput
        )
        let cleaned = AIMarkdownStripper.strip(
            unwrapped,
            policy: markdownPolicy,
            preservedConstructs: preservedConstructs
        )

        guard !cleaned.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .failure(.decodingFailure)
        }
        if AIRefusalProse.detected(output: cleaned, input: trimmedInput) {
            return .failure(.refusal)
        }
        if kind.scriptPolicy.violation(input: trimmedInput, output: cleaned) != nil {
            return .failure(.languageDrift)
        }
        if AIPromptEcho.contaminated(
            output: cleaned,
            input: trimmedInput,
            phrases: AIPromptLeakGuard.phrases(for: kind)
        ) || !AIPromptLeakGuard.injectionVerdict(payload: cleaned, exempting: trimmedInput).isClean {
            return .failure(.promptEcho)
        }
        if kind.lengthPolicy.exceeded(input: trimmedInput, output: cleaned) {
            return .failure(.unexpectedRewrite)
        }

        return .success(AITransformText.restoringAffixes(of: sourceForAffixes, to: cleaned))
    }

    // MARK: - Execution

    /// GCD / discard-handle entry point used by `AITransformFlow` direct mode and
    /// `AIPreviewPanel`. Calling `discard()` cancels the in-flight `Task` and underlying
    /// `URLSessionDataTask` so stale text can never be delivered.
    public func transform(
        kind: AITransformKind,
        input: String,
        customInstructions: String? = nil,
        after previous: AITransformDiscardHandle? = nil,
        completionQueue: DispatchQueue = .main,
        completion: @escaping @Sendable (Result<String, AITransformError>) -> Void
    ) -> AITransformDiscardHandle {
        let once = AITransformOnceCompletion(queue: completionQueue, handler: completion)
        let handle = AITransformDiscardHandle(once: once)
        let task = Task {
            await previous?.settled()
            guard !Task.isCancelled else {
                once.complete(.failure(.discarded))
                return
            }
            let result = await self.transform(
                kind: kind,
                input: input,
                customInstructions: customInstructions
            )
            guard !Task.isCancelled else {
                once.complete(.failure(.discarded))
                return
            }
            once.complete(result)
        }
        handle.attach(task)
        return handle
    }

    /// Async entry point for buffered local HTTP transforms.
    public func transform(
        kind: AITransformKind,
        input: String,
        customInstructions: String? = nil
    ) async -> Result<String, AITransformError> {
        guard !Task.isCancelled else {
            return .failure(.discarded)
        }

        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return .failure(.emptyInput)
        }

        if let local = AILocalTransform.run(kind: kind, input: input) {
            if case .success = local {
                AIDiagnosticsStore.shared.recordSuccess(kind: kind.rawValue)
            }
            return local
        }

        if kind == .custom, AIActionSelection.normalized(customInstructions ?? "") == nil {
            return .failure(.missingInstructions)
        }

        guard await latch.acquire() else {
            return .failure(.busy)
        }

        let result = await executeTransform(
            kind: kind,
            trimmedInput: trimmed,
            originalInput: input,
            customInstructions: customInstructions
        )
        await latch.release()
        return result
    }

    private func executeTransform(
        kind: AITransformKind,
        trimmedInput: String,
        originalInput: String,
        customInstructions: String?
    ) async -> Result<String, AITransformError> {
        let endpoint = endpointProvider()
        let model = modelProvider()

        let urlRequest: URLRequest
        do {
            urlRequest = try Self.buildRequest(
                kind: kind,
                input: trimmedInput,
                customInstructions: customInstructions,
                endpoint: endpoint,
                model: model,
                timeout: timeout
            )
        } catch {
            AIDiagnosticsStore.shared.recordFailure(
                kind: kind.rawValue,
                error: "localLLMInvalidEndpoint",
                detail: "endpoint rejected before network call"
            )
            return .failure(.unavailable(.localLLMUnreachable))
        }

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await executeBoundedHTTP(
                urlRequest,
                timeout: timeout,
                maximumResponseBytes: maximumResponseBytes
            )
        } catch is CancellationError {
            return .failure(.discarded)
        } catch HTTPExecutionError.timedOut {
            AIDiagnosticsStore.shared.recordFailure(
                kind: kind.rawValue,
                error: "localLLMTimeout",
                detail: "local HTTP transform timed out"
            )
            return .failure(.unknown("Local LLM request timed out"))
        } catch {
            if Task.isCancelled {
                return .failure(.discarded)
            }
            let redacted = AIPromptLeakGuard.redact(
                error.localizedDescription,
                sources: [trimmedInput, kind.framing, kind.instructions]
            )
            DevTypeLog.store.error(
                "[AI] local HTTP fallback failed kind=\(kind.rawValue, privacy: .public) \(DevTypeLog.errorMetadata(error), privacy: .public)"
            )
            AIDiagnosticsStore.shared.recordFailure(
                kind: kind.rawValue,
                error: "localLLMUnreachable",
                detail: redacted
            )
            return .failure(.unavailable(.localLLMUnreachable))
        }

        if Task.isCancelled {
            return .failure(.discarded)
        }

        guard let http = response as? HTTPURLResponse else {
            return .failure(.decodingFailure)
        }
        if http.statusCode == 429 {
            return .failure(.rateLimited)
        }
        guard (200...299).contains(http.statusCode) else {
            AIDiagnosticsStore.shared.recordFailure(
                kind: kind.rawValue,
                error: "localLLMHTTPStatus",
                detail: "HTTP \(http.statusCode)"
            )
            return .failure(.unavailable(.localLLMUnreachable))
        }

        let decoded: (text: String, modelStopIsComplete: Bool)
        do {
            decoded = try Self.decodeResponse(from: data, endpoint: endpoint)
        } catch {
            AIDiagnosticsStore.shared.recordFailure(
                kind: kind.rawValue,
                error: "localLLMDecoding",
                detail: "could not decode local LLM response"
            )
            return .failure(.decodingFailure)
        }

        guard decoded.modelStopIsComplete else {
            AIDiagnosticsStore.shared.recordFailure(
                kind: kind.rawValue,
                error: "localLLMIncompleteStop",
                detail: "local LLM stopped before completing response"
            )
            return .failure(.decodingFailure)
        }

        let processed = Self.postProcess(
            decoded.text,
            kind: kind,
            input: trimmedInput,
            originalInput: originalInput,
            customInstructions: customInstructions
        )
        switch processed {
        case .success:
            AIDiagnosticsStore.shared.recordSuccess(kind: kind.rawValue)
        case .failure(let error):
            AIDiagnosticsStore.shared.recordFailure(
                kind: kind.rawValue,
                error: error.localizationKey,
                detail: "local HTTP post-processing rejected output"
            )
        }
        return processed
    }

    private func executeBoundedHTTP(
        _ request: URLRequest,
        timeout: TimeInterval,
        maximumResponseBytes: Int
    ) async throws -> (Data, URLResponse) {
        let clampedTimeout = max(0.05, timeout)
        return try await withThrowingTaskGroup(of: (Data, URLResponse).self) { group in
            group.addTask {
                try await LocalEndpointSecurity.data(
                    for: request,
                    maximumResponseBytes: maximumResponseBytes
                )
            }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(clampedTimeout * 1_000_000_000))
                throw HTTPExecutionError.timedOut
            }
            guard let first = try await group.next() else {
                group.cancelAll()
                throw CancellationError()
            }
            group.cancelAll()
            return first
        }
    }
}
