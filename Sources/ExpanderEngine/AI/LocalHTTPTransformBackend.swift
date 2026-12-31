import Foundation

/// Incremental line-buffered parser for Ollama NDJSON (`/api/chat`, `/api/generate`)
/// and OpenAI-compatible Server-Sent Events (`/v1/chat/completions`).
struct LocalLLMStreamParser: Sendable {
    let api: LocalLLMEndpointRoute.API
    private var buffer = Data()
    private(set) var isDone = false
    /// Set when the server reported an error, stopped at its token limit, or went away before it
    /// finished. The text so far is a fragment and must not be delivered as the finished answer.
    private(set) var failure: AITransformError?
    /// The server gave a reason for stopping, whether or not `[DONE]` follows.
    private(set) var sawFinishReason = false
    /// The server sends `finish_reason: null` while it generates, so it owes a final reason.
    private var owesFinishReason = false
    /// Lines of a plain JSON body, sent by a server that ignored `stream: true`.
    private var jsonBody = ""

    init(api: LocalLLMEndpointRoute.API) {
        self.api = api
    }

    mutating func consume(_ chunk: Data) -> [String] {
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

    /// Call once the body has ended. Sets `failure` when it ended before the answer did.
    mutating func finish() -> [String] {
        let remaining = buffer
        buffer.removeAll(keepingCapacity: false)
        guard !isDone else { return [] }
        let delta = parseLine(remaining)
        if failure == nil, !jsonBody.isEmpty || endedEarly {
            failure = .responseTruncated
        }
        return delta.map { [$0] } ?? []
    }

    /// Ollama always closes with `done: true`. OpenAI-compatible servers may just close, so there
    /// only one that was reporting an open `finish_reason` counts as cut off: that is also how
    /// Ollama's `/v1` route ends when its model runner dies.
    private var endedEarly: Bool {
        switch api {
        case .ollamaChat, .ollamaGenerate: return !isDone
        case .openAIChatCompletions: return !isDone && !sawFinishReason && owesFinishReason
        }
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
        guard !trimmed.isEmpty else { return nil }

        switch api {
        case .ollamaChat:
            return parseOllamaChatLine(trimmed)
        case .ollamaGenerate:
            return parseOllamaGenerateLine(trimmed)
        case .openAIChatCompletions:
            return parseOpenAISSELine(trimmed)
        }
    }

    private mutating func parseOllamaChatLine(_ line: String) -> String? {
        struct Chunk: Decodable {
            struct Message: Decodable { let content: String? }
            let message: Message?
            let done: Bool?
            let doneReason: String?
            let error: LocalLLMErrorField?

            enum CodingKeys: String, CodingKey {
                case message, done, error
                case doneReason = "done_reason"
            }
        }
        guard let data = line.data(using: .utf8),
              let chunk = try? JSONDecoder().decode(Chunk.self, from: data) else {
            if !Self.isJSON(line) { failUnreadable() }
            return nil
        }
        if let failure = LocalLLMErrorField.failure(error: chunk.error, stopReason: chunk.doneReason) {
            self.failure = failure
            isDone = true
            return nil
        }
        if chunk.done == true {
            isDone = true
        }
        guard let content = chunk.message?.content, !content.isEmpty else { return nil }
        return content
    }

    private mutating func parseOllamaGenerateLine(_ line: String) -> String? {
        struct Chunk: Decodable {
            let response: String?
            let done: Bool?
            let doneReason: String?
            let error: LocalLLMErrorField?

            enum CodingKeys: String, CodingKey {
                case response, done, error
                case doneReason = "done_reason"
            }
        }
        guard let data = line.data(using: .utf8),
              let chunk = try? JSONDecoder().decode(Chunk.self, from: data) else {
            if !Self.isJSON(line) { failUnreadable() }
            return nil
        }
        if let failure = LocalLLMErrorField.failure(error: chunk.error, stopReason: chunk.doneReason) {
            self.failure = failure
            isDone = true
            return nil
        }
        if chunk.done == true {
            isDone = true
        }
        guard let response = chunk.response, !response.isEmpty else { return nil }
        return response
    }

    private mutating func parseOpenAISSELine(_ line: String) -> String? {
        if line.hasPrefix(":") {
            return nil
        }
        let payload: String
        if line.hasPrefix("data:") {
            payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
        } else if line.hasPrefix("{") || !jsonBody.isEmpty {
            // Non-SSE JSON fallback if a server returns a single JSON object, on one line or many.
            jsonBody += line + "\n"
            guard line.hasSuffix("}"), Self.isJSON(jsonBody) else { return nil }
            payload = jsonBody
            jsonBody = ""
        } else {
            return nil
        }

        if payload == "[DONE]" {
            isDone = true
            return nil
        }

        struct SSEChunk: Decodable {
            struct Choice: Decodable {
                struct Delta: Decodable { let content: String? }
                struct Message: Decodable { let content: String? }
                let index: Int?
                let delta: Delta?
                let message: Message?
                let finishReason: String?
                let reportsFinishReason: Bool

                enum CodingKeys: String, CodingKey {
                    case index
                    case delta
                    case message
                    case finishReason = "finish_reason"
                }

                init(from decoder: Decoder) throws {
                    let container = try decoder.container(keyedBy: CodingKeys.self)
                    index = try container.decodeIfPresent(Int.self, forKey: .index)
                    delta = try container.decodeIfPresent(Delta.self, forKey: .delta)
                    message = try container.decodeIfPresent(Message.self, forKey: .message)
                    finishReason = try container.decodeIfPresent(String.self, forKey: .finishReason)
                    reportsFinishReason = container.contains(.finishReason)
                }
            }

            let choices: [Choice]?
            let error: LocalLLMErrorField?
        }

        guard let data = payload.data(using: .utf8),
              let parsed = try? JSONDecoder().decode(SSEChunk.self, from: data) else {
            // Valid JSON of another shape is an extension event and carries no answer text.
            if payload.hasPrefix("{"), !Self.isJSON(payload) { failUnreadable() }
            return nil
        }
        // One answer is requested; a second one must not be spliced into it.
        let choice = parsed.choices?.first { ($0.index ?? 0) == 0 }
        if let failure = LocalLLMErrorField.failure(error: parsed.error, stopReason: choice?.finishReason) {
            self.failure = failure
            isDone = true
            return nil
        }
        guard let choice else { return nil }
        owesFinishReason = owesFinishReason || choice.reportsFinishReason
        if let reason = choice.finishReason, !reason.isEmpty { sawFinishReason = true }
        let text = choice.delta?.content ?? choice.message?.content
        guard let text, !text.isEmpty else { return nil }
        return text
    }

    private static func isJSON(_ text: String) -> Bool {
        (try? JSONSerialization.jsonObject(with: Data(text.utf8))) != nil
    }
}

/// Presence of a non-null `error` in a response body. Servers send a string or an object, and
/// only whether one was sent matters: its prose is third-party text that must not be shown.
struct LocalLLMErrorField: Decodable, Sendable {
    init(from _: Decoder) throws {}

    /// Why the answer so far is only a fragment, or `nil` while nothing went wrong. Reasons that
    /// are not known to cut an answer short pass, because servers invent their own.
    static func failure(error: LocalLLMErrorField?, stopReason: String?) -> AITransformError? {
        if error != nil { return .decodingFailure }
        if CorrectionGenerationStop.classify(reason: stopReason) == .length { return .responseTruncated }
        switch stopReason?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "max_tokens", "model_length", "model_context_window_exceeded": return .responseTruncated
        case "content_filter", "refusal": return .refusal
        case "error": return .decodingFailure
        default: return nil
        }
    }
}

/// Streaming local HTTP LLM backend supporting Ollama (`/api/chat`, `/api/generate`)
/// and OpenAI-compatible (`/v1/chat/completions`) servers on macOS 14+.
///
/// Every request is validated through `LocalEndpointSecurity` (exact loopback host,
/// redirect refusal, bounded response byte budget, and cooperative task cancellation).
public actor LocalHTTPTransformBackend: AITransformBackend {
    public static let shared = LocalHTTPTransformBackend()

    public nonisolated let backendID = "local.http"
    public nonisolated var executionLocality: AITransformBackendLocality { .verifiedLocal }
    public nonisolated let dataLocality: AIDataLocality = .onDevice

    private let endpointProvider: @Sendable () -> URL
    private let modelProvider: @Sendable () -> String
    private let sessionProvider: (@Sendable () -> URLSession?)?
    private let maximumResponseBytes: Int
    private let timeoutInterval: TimeInterval
    private var inFlight = false
    private var repeats = AIRepeatTracker()

    public init(
        endpointProvider: @escaping @Sendable () -> URL = { VoicePreferences.localLLMEndpoint },
        modelProvider: @escaping @Sendable () -> String = { AIPreferences.effectiveLocalModel },
        maximumResponseBytes: Int = LocalEndpointSecurity.maximumAITransformResponseBytes,
        timeoutInterval: TimeInterval = 60.0
    ) {
        self.endpointProvider = endpointProvider
        self.modelProvider = modelProvider
        self.sessionProvider = nil
        self.maximumResponseBytes = maximumResponseBytes
        self.timeoutInterval = timeoutInterval
    }

    /// Internal initializer allowing tests to inject a `URLProtocol`-backed `URLSession`.
    init(
        endpointProvider: @escaping @Sendable () -> URL,
        modelProvider: @escaping @Sendable () -> String,
        sessionProvider: @escaping @Sendable () -> URLSession?,
        maximumResponseBytes: Int = LocalEndpointSecurity.maximumAITransformResponseBytes,
        timeoutInterval: TimeInterval = 60.0
    ) {
        self.endpointProvider = endpointProvider
        self.modelProvider = modelProvider
        self.sessionProvider = sessionProvider
        self.maximumResponseBytes = maximumResponseBytes
        self.timeoutInterval = timeoutInterval
    }

    public func availability() async -> AIModelAvailability {
        let probeStartedAt = DispatchTime.now().uptimeNanoseconds
        let endpoint = endpointProvider()
        let route: LocalLLMEndpointRoute
        do {
            route = try LocalLLMEndpointRoute.resolve(endpoint)
        } catch {
            logAvailabilityProbe(outcome: "invalidEndpoint", startedAtNanoseconds: probeStartedAt)
            return .unavailable(.localEndpointInvalid)
        }

        var request = URLRequest(url: route.readinessURL)
        request.httpMethod = "GET"
        request.timeoutInterval = 2.0

        do {
            let (_, response) = try await fetchData(
                for: request,
                maximumResponseBytes: LocalEndpointSecurity.maximumReadinessResponseBytes
            )
            guard let http = response as? HTTPURLResponse,
                  (200...299).contains(http.statusCode) else {
                logAvailabilityProbe(outcome: "unavailable", startedAtNanoseconds: probeStartedAt)
                return .unavailable(.localServerUnreachable)
            }
            logAvailabilityProbe(outcome: "available", startedAtNanoseconds: probeStartedAt)
            return .available
        } catch let violation as LocalEndpointSecurity.Violation {
            switch violation {
            case .unsupportedScheme, .credentialsNotAllowed, .nonLoopbackHost, .invalidPort, .missingURL:
                logAvailabilityProbe(outcome: "invalidEndpoint", startedAtNanoseconds: probeStartedAt)
                return .unavailable(.localEndpointInvalid)
            case .invalidResponseURL, .invalidResponseLimit, .responseTooLarge:
                logAvailabilityProbe(outcome: "unavailable", startedAtNanoseconds: probeStartedAt)
                return .unavailable(.localServerUnreachable)
            }
        } catch {
            logAvailabilityProbe(outcome: "unavailable", startedAtNanoseconds: probeStartedAt)
            return .unavailable(.localServerUnreachable)
        }
    }

    private func logAvailabilityProbe(outcome: String, startedAtNanoseconds: UInt64) {
        let now = DispatchTime.now().uptimeNanoseconds
        let elapsedMs = now >= startedAtNanoseconds ? Int((now - startedAtNanoseconds) / 1_000_000) : 0
        DevTypeLog.store.debug(
            "[AI] local readiness probe outcome=\(outcome, privacy: .public) elapsedMs=\(elapsedMs, privacy: .public)"
        )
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
            intentContext: nil,
            after: previous,
            onPartial: nil,
            completionQueue: completionQueue,
            completion: completion
        )
    }

    public nonisolated func transform(
        kind: AITransformKind,
        input: String,
        customInstructions: String? = nil,
        intentContext: AppIntentContext?,
        after previous: AITransformDiscardHandle? = nil,
        completionQueue: DispatchQueue = .main,
        completion: @escaping @Sendable (Result<String, AITransformError>) -> Void
    ) -> AITransformDiscardHandle {
        transformStreaming(
            kind: kind,
            input: input,
            customInstructions: customInstructions,
            intentContext: intentContext,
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
        transformStreaming(
            kind: kind,
            input: input,
            customInstructions: customInstructions,
            writingContext: nil,
            intentContext: nil,
            styleContext: nil,
            after: previous,
            onPartial: onPartial,
            completionQueue: completionQueue,
            completion: completion
        )
    }

    public nonisolated func transformStreaming(
        kind: AITransformKind,
        input: String,
        customInstructions: String? = nil,
        writingContext: AIWritingContext?,
        intentContext: AppIntentContext?,
        styleContext: String?,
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
                writingContext: writingContext,
                intentContext: intentContext,
                styleContext: styleContext,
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
        await transform(
            kind: kind,
            input: input,
            customInstructions: customInstructions,
            intentContext: nil
        )
    }

    public func transform(
        kind: AITransformKind,
        input: String,
        customInstructions: String? = nil,
        intentContext: AppIntentContext?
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
                    writingContext: nil,
                    intentContext: intentContext,
                    styleContext: nil,
                    streamPartials: false,
                    onPartial: { _ in },
                    once: once
                )
            }
        }
    }

    public func transform(
        kind: AITransformKind,
        input: String,
        customInstructions: String? = nil,
        styleContext: String?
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
                    writingContext: nil,
                    intentContext: nil,
                    styleContext: styleContext,
                    streamPartials: false,
                    onPartial: { _ in },
                    once: once
                )
            }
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
            outcome = Self.outcomeLabel(for: error)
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
            "[AI] local transform run kind=\(kind.rawValue, privacy: .public) outcome=\(outcome, privacy: .public) elapsedMs=\(elapsedMs, privacy: .public) ttftMs=\(ttftLabel, privacy: .public) calls=\(metrics.generationCalls, privacy: .public) chunks=\(metrics.chunkCount, privacy: .public) inChars=\(metrics.inputCharacters, privacy: .public) outChars=\(outputCharacters, privacy: .public)"
        )
        once.complete(result)
    }

    private func runTransform(
        kind: AITransformKind,
        input: String,
        customInstructions: String?,
        writingContext: AIWritingContext? = nil,
        intentContext: AppIntentContext? = nil,
        styleContext: String? = nil,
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

        let endpoint = endpointProvider()
        let model = modelProvider().trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveModel = model.isEmpty ? VoicePreferences.localLLMModel : model

        let route: LocalLLMEndpointRoute
        do {
            route = try LocalLLMEndpointRoute.resolve(endpoint)
        } catch {
            recordFailure(kind: kind, error: "localEndpointInvalid", detail: "invalid loopback endpoint or path")
            finishTransform(kind: kind, result: .failure(.localEndpointInvalid), metrics: metrics, once: once)
            return
        }

        let instructions = Self.resolvedInstructions(
            kind: kind,
            customInstructions: customInstructions,
            writingContext: writingContext,
            intentContext: intentContext,
            styleContext: styleContext
        )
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
        let temperature = Self.resolvedTemperature(kind: kind, attempt: attempt)
        let userPrompt = "\(kind.framing)\(trimmed)"
        let firstTokenTracker = FirstTokenTracker()

        do {
            try Task.checkCancellation()
            var requestRoute = route
            var contextSize: Int?
            let demand = Result {
                try Self.contextSize(kind: kind, instructions: instructions, input: trimmed)
            }
            if case .success(nil) = demand {
                // Fits whatever the server loaded.
            } else {
                // Only Ollama truncates in silence, and only its native API can ask for more. Other
                // servers refuse a prompt that does not fit, and some hold far more than any
                // limit assumed here, so theirs is sent as it is.
                if !route.isOllamaNative, let native = await ollamaChatRoute(behind: route) {
                    requestRoute = native
                }
                try Task.checkCancellation()
                if requestRoute.isOllamaNative {
                    let loaded = await loadedContextSize(of: effectiveModel, on: requestRoute)
                    try Task.checkCancellation()
                    contextSize = try Self.contextSize(
                        kind: kind,
                        instructions: instructions,
                        input: trimmed,
                        loaded: loaded
                    )
                }
            }
            let request = try Self.buildRequest(
                route: requestRoute,
                model: effectiveModel,
                systemInstructions: instructions,
                userPrompt: userPrompt,
                temperature: temperature,
                stream: streamPartials,
                timeout: timeoutInterval,
                contextSize: contextSize
            )

            metrics.generationCalls = 1
            metrics.chunkCount = 1

            let raw: String
            if streamPartials {
                raw = try await executeStreaming(
                    request: request,
                    route: requestRoute,
                    screen: AIStreamedPartialScreen(
                        kind: kind,
                        input: trimmed,
                        markdownPolicy: markdownPolicy,
                        preservedConstructs: preservedConstructs
                    ),
                    firstTokenTracker: firstTokenTracker,
                    onPartial: onPartial
                )
            } else {
                raw = try await executeNonStreaming(
                    request: request,
                    route: requestRoute
                )
            }

            metrics.timeToFirstTokenMilliseconds = firstTokenTracker.elapsedMilliseconds(
                since: metrics.startedAtNanoseconds
            )

            try Task.checkCancellation()

            let cleaned = try Self.postProcess(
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
                    sources: [trimmed, kind.framing, instructions]
                )
                recordFailure(kind: kind, error: Self.diagnosticLabel(for: mapped), detail: redacted)
            }
            finishTransform(kind: kind, result: .failure(mapped), metrics: metrics, once: once)
        }
    }

    private func executeStreaming(
        request: URLRequest,
        route: LocalLLMEndpointRoute,
        screen: AIStreamedPartialScreen,
        firstTokenTracker: FirstTokenTracker,
        onPartial: @escaping @Sendable (String?) -> Void
    ) async throws -> String {
        let (chunks, response) = try await openStream(
            for: request,
            maximumResponseBytes: maximumResponseBytes
        )
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            var body = Data()
            do {
                for try await chunk in chunks { body.append(chunk) }
            } catch {
                // The status alone already says that the request failed.
            }
            try Task.checkCancellation()
            try Self.validateHTTPResponse(response, body: body)
        }
        try Self.validateHTTPResponse(response)

        var parser = LocalLLMStreamParser(api: route.api)
        var accumulated = ""

        for try await chunk in chunks {
            try Task.checkCancellation()
            let deltas = parser.consume(chunk)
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
        if let failure = parser.failure { throw failure }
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
        route: LocalLLMEndpointRoute
    ) async throws -> String {
        let (data, response) = try await fetchData(
            for: request,
            maximumResponseBytes: maximumResponseBytes
        )
        try Self.validateHTTPResponse(response, body: data)
        return try Self.decodeNonStreamingResponse(data: data, api: route.api)
    }

    /// The native chat route of the Ollama server behind an OpenAI-compatible endpoint, or `nil`
    /// when something else is serving it.
    private func ollamaChatRoute(behind route: LocalLLMEndpointRoute) async -> LocalLLMEndpointRoute? {
        guard let endpoints = Self.ollamaEndpoints(behind: route) else { return nil }
        var request = URLRequest(url: endpoints.root)
        request.timeoutInterval = 2.0
        let reply = try? await fetchData(
            for: request,
            maximumResponseBytes: LocalEndpointSecurity.maximumReadinessResponseBytes
        )
        guard let reply, (reply.1 as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        let text = String(data: reply.0, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text == "Ollama is running" else { return nil }
        return try? LocalLLMEndpointRoute.resolve(endpoints.chat)
    }

    /// The window Ollama loaded `model` with, `nil` when it is not loaded or an older server does
    /// not say.
    private func loadedContextSize(of model: String, on route: LocalLLMEndpointRoute) async -> Int? {
        struct Running: Decodable {
            struct Model: Decodable {
                let name: String?
                let contextLength: Int?

                enum CodingKeys: String, CodingKey {
                    case name
                    case contextLength = "context_length"
                }
            }

            let models: [Model]?
        }
        // `…/api/chat` and `…/api/generate` both sit beside `…/api/ps`.
        var request = URLRequest(
            url: route.endpointURL.deletingLastPathComponent().appendingPathComponent("ps")
        )
        request.timeoutInterval = 2.0
        let reply = try? await fetchData(
            for: request,
            maximumResponseBytes: LocalEndpointSecurity.maximumReadinessResponseBytes
        )
        guard let reply, (reply.1 as? HTTPURLResponse)?.statusCode == 200,
              let running = try? JSONDecoder().decode(Running.self, from: reply.0) else { return nil }
        return running.models?.first { $0.name == model || $0.name == model + ":latest" }?.contextLength
    }

    private func fetchData(
        for request: URLRequest,
        maximumResponseBytes: Int
    ) async throws -> (Data, URLResponse) {
        if let injected = sessionProvider?() {
            return try await LocalEndpointSecurity.data(
                for: request,
                maximumResponseBytes: maximumResponseBytes,
                using: injected
            )
        }
        return try await LocalEndpointSecurity.data(
            for: request,
            maximumResponseBytes: maximumResponseBytes
        )
    }

    private func openStream(
        for request: URLRequest,
        maximumResponseBytes: Int
    ) async throws -> (AsyncThrowingStream<Data, Error>, URLResponse) {
        if let injected = sessionProvider?() {
            return try await LocalEndpointSecurity.stream(
                for: request,
                maximumResponseBytes: maximumResponseBytes,
                using: injected
            )
        }
        return try await LocalEndpointSecurity.stream(
            for: request,
            maximumResponseBytes: maximumResponseBytes
        )
    }

    private func recordFailure(kind: AITransformKind, error: String, detail: String) {
        DevTypeLog.store.error(
            "[AI] local transform failed kind=\(kind.rawValue, privacy: .public) error=\(error, privacy: .public) detailChars=\(detail.count, privacy: .public)"
        )
        AIDiagnosticsStore.shared.recordFailure(
            kind: kind.rawValue,
            error: error,
            detail: detail
        )
    }

    // MARK: - Context window

    /// Ollama's smallest default. A prompt that fits it needs no `num_ctx`, and so no reload.
    static let safeDefaultContextSize = 2_048
    /// Beyond this a model that runs on a Mac spends more memory on the window than on itself.
    static let maximumContextSize = 32_768
    /// Kept free for a reasoning model, whose thinking shares the window with its answer.
    private static let reasoningReserveTokens = 2_048

    /// The heuristic counts characters, but scripts outside ASCII take about a token per character.
    static func estimatedTokens(_ text: String) -> Int {
        let wideBytes = text.utf8.reduce(0) { $0 + ($1 >= 0x80 ? 1 : 0) }
        return AITokenBudget.estimateTokensHeuristic(text) + wideBytes / 2
    }

    /// The `num_ctx` this request needs, `nil` when Ollama's default is enough. Few, coarse steps,
    /// because every change reloads the model. For the same reason a window that is already
    /// `loaded` and large enough is asked for again, whatever its size: leaving `num_ctx` out would
    /// make Ollama go back to its default.
    ///
    /// - Throws: `.inputTooLarge` when no allowed window holds the prompt and its answer.
    static func contextSize(
        kind: AITransformKind,
        instructions: String,
        input: String,
        loaded: Int? = nil
    ) throws -> Int? {
        let inputTokens = estimatedTokens(input)
        let instructionTokens = estimatedTokens(instructions)
        let framingTokens = estimatedTokens(kind.framing)
        func requireFit(_ size: Int) throws {
            _ = try AITokenBudget.evaluate(
                inputTokens: inputTokens,
                instructionTokens: instructionTokens,
                framingTokens: framingTokens,
                contextSize: size,
                tokenBudgetMultiplier: kind.tokenBudgetMultiplier
            )
        }
        if (try? requireFit(safeDefaultContextSize)) != nil { return nil }
        if let loaded, (try? requireFit(loaded - reasoningReserveTokens)) != nil { return loaded }
        for size in [8_192, 16_384] where (try? requireFit(size - reasoningReserveTokens)) != nil {
            return size
        }
        try requireFit(maximumContextSize - reasoningReserveTokens)
        return maximumContextSize
    }

    /// Where Ollama would answer if it serves this `…/v1/chat/completions` endpoint.
    static func ollamaEndpoints(behind route: LocalLLMEndpointRoute) -> (root: URL, chat: URL)? {
        guard route.api == .openAIChatCompletions,
              var components = URLComponents(url: route.endpointURL, resolvingAgainstBaseURL: false) else {
            return nil
        }
        let prefix = components.percentEncodedPath
            .split(separator: "/", omittingEmptySubsequences: true)
            .dropLast(3)
            .map { "/" + $0 }
            .joined()
        components.percentEncodedPath = prefix + "/"
        guard let root = components.url else { return nil }
        components.percentEncodedPath = prefix + "/api/chat"
        guard let chat = components.url else { return nil }
        return (root, chat)
    }

    // MARK: - Pure request building & post-processing

    static func resolvedInstructions(
        kind: AITransformKind,
        customInstructions: String?,
        writingContext: AIWritingContext? = nil,
        intentContext: AppIntentContext? = nil,
        styleContext: String? = nil
    ) -> String {
        if kind == .toTable {
            let base = kind.instructions
                + "\n\nFormat the output as a GitHub-flavored Markdown pipe table (with a header row, a | --- | separator row, and one row per record). Return ONLY the Markdown table — no code fences, preamble, or commentary."
            guard let extra = AIActionSelection.normalized(customInstructions ?? "") else {
                return base
            }
            return base + "\n\nAdditional instructions:\n" + extra
        }
        return AITransformPipeline.resolvedInstructions(
            kind: kind,
            customInstructions: customInstructions,
            writingContext: writingContext,
            intentContext: intentContext,
            styleContext: styleContext
        )
    }

    static func resolvedTemperature(kind: AITransformKind, attempt: Int) -> Double {
        if kind.isDeterministic && attempt == 0 {
            return 0.0
        }
        if kind.isDeterministic && attempt > 0 {
            return min(1.0, kind.temperature + 0.3)
        }
        return kind.temperature
    }

    static func buildRequest(
        route: LocalLLMEndpointRoute,
        model: String,
        systemInstructions: String,
        userPrompt: String,
        temperature: Double,
        stream: Bool,
        timeout: TimeInterval,
        contextSize: Int? = nil
    ) throws -> URLRequest {
        var ollamaOptions: [String: Any] = ["temperature": temperature]
        if let contextSize { ollamaOptions["num_ctx"] = contextSize }
        let body: [String: Any]
        switch route.api {
        case .ollamaChat:
            body = [
                "model": model,
                "messages": [
                    ["role": "system", "content": systemInstructions],
                    ["role": "user", "content": userPrompt]
                ],
                "stream": stream,
                // Report a full window instead of dropping the start of the prompt. Servers too
                // old to know these fields ignore them.
                "truncate": false,
                "shift": false,
                "options": ollamaOptions
            ]
        case .ollamaGenerate:
            body = [
                "model": model,
                // Separate fields: merged into one prompt, the instructions become part of the
                // text the model continues.
                "system": systemInstructions,
                "prompt": userPrompt,
                "stream": stream,
                "truncate": false,
                "shift": false,
                "options": ollamaOptions
            ]
        case .openAIChatCompletions:
            body = [
                "model": model,
                "messages": [
                    ["role": "system", "content": systemInstructions],
                    ["role": "user", "content": userPrompt]
                ],
                "temperature": temperature,
                "stream": stream
            ]
        }

        var request = URLRequest(url: route.endpointURL)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if stream, route.api == .openAIChatCompletions {
            request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        }
        request.timeoutInterval = max(1.0, timeout)
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        return request
    }

    static func validateHTTPResponse(_ response: URLResponse, body: Data = Data()) throws {
        guard let http = response as? HTTPURLResponse else {
            throw AITransformError.localServerUnreachable
        }
        if http.statusCode == 429 {
            throw AITransformError.rateLimited
        }
        guard (200...299).contains(http.statusCode) else {
            throw reportsFullContext(body)
                ? AITransformError.exceededContextWindowSize
                : AITransformError.localServerUnreachable
        }
    }

    /// Whether an error body says the prompt did not fit, in the words Ollama, llama.cpp, LM Studio
    /// and vLLM use. Classifies only: the text itself is never shown.
    private static func reportsFullContext(_ body: Data) -> Bool {
        guard let text = String(data: body.prefix(8_192), encoding: .utf8)?.lowercased() else { return false }
        return ["context length", "context size", "context window", "context_length", "context_size"]
            .contains { text.contains($0) }
    }

    static func decodeNonStreamingResponse(
        data: Data,
        api: LocalLLMEndpointRoute.API
    ) throws -> String {
        switch api {
        case .ollamaChat:
            struct Response: Decodable {
                struct Message: Decodable { let content: String? }
                let message: Message?
                let done: Bool?
                let doneReason: String?

                enum CodingKeys: String, CodingKey {
                    case message, done
                    case doneReason = "done_reason"
                }
            }
            guard let parsed = try? JSONDecoder().decode(Response.self, from: data) else {
                throw AITransformError.decodingFailure
            }
            if let failure = LocalLLMErrorField.failure(error: nil, stopReason: parsed.doneReason) {
                throw failure
            }
            guard parsed.done != false else { throw AITransformError.responseTruncated }
            guard let content = parsed.message?.content else {
                throw AITransformError.decodingFailure
            }
            return content
        case .ollamaGenerate:
            struct Response: Decodable {
                let response: String?
                let done: Bool?
                let doneReason: String?

                enum CodingKeys: String, CodingKey {
                    case response, done
                    case doneReason = "done_reason"
                }
            }
            guard let parsed = try? JSONDecoder().decode(Response.self, from: data) else {
                throw AITransformError.decodingFailure
            }
            if let failure = LocalLLMErrorField.failure(error: nil, stopReason: parsed.doneReason) {
                throw failure
            }
            guard parsed.done != false else { throw AITransformError.responseTruncated }
            guard let content = parsed.response else {
                throw AITransformError.decodingFailure
            }
            return content
        case .openAIChatCompletions:
            struct Response: Decodable {
                struct Choice: Decodable {
                    struct Message: Decodable { let content: String? }
                    let index: Int?
                    let message: Message?
                    let finishReason: String?

                    enum CodingKeys: String, CodingKey {
                        case index, message
                        case finishReason = "finish_reason"
                    }
                }

                let choices: [Choice]
            }
            guard let parsed = try? JSONDecoder().decode(Response.self, from: data) else {
                throw AITransformError.decodingFailure
            }
            let choice = parsed.choices.first { ($0.index ?? 0) == 0 }
            if let failure = LocalLLMErrorField.failure(error: nil, stopReason: choice?.finishReason) {
                throw failure
            }
            guard let content = choice?.message?.content else {
                throw AITransformError.decodingFailure
            }
            return content
        }
    }

    static func postProcess(
        raw: String,
        input: String,
        kind: AITransformKind,
        markdownPolicy: AIMarkdownPolicy,
        preservedConstructs: AIMarkdownConstruct
    ) throws -> String {
        let strippedEcho = AIPromptEcho.stripped(
            AIModelScaffolding.stripped(raw, input: input, kind: kind),
            input: input,
            phrases: AIPromptLeakGuard.phrases(for: kind)
        )
        var unwrapped = AITransformText.sanitize(strippedEcho, input: input)

        if kind == .toTable {
            unwrapped = normalizeTableOutput(unwrapped)
        }

        let cleaned = AIMarkdownStripper.strip(
            unwrapped,
            policy: markdownPolicy,
            preservedConstructs: preservedConstructs
        )
        guard !cleaned.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw AITransformError.decodingFailure
        }
        if AIRefusalProse.detected(output: cleaned, input: input) {
            throw AITransformError.refusal
        }
        if AIPromptEcho.contaminated(
            output: cleaned,
            input: input,
            phrases: AIPromptLeakGuard.phrases(for: kind)
        ) {
            throw AITransformError.promptEcho
        }
        if kind.scriptPolicy.violation(input: input, output: cleaned) != nil {
            throw AITransformError.languageDrift
        }
        if kind.lengthPolicy.exceeded(input: input, output: cleaned) {
            throw AITransformError.unexpectedRewrite
        }
        return cleaned
    }

    /// Normalizes `.toTable` output from local models. If the model returned a structured
    /// `{ "columns": [...], "rows": [[...]] }` JSON object, renders it through `AITableFormat`.
    /// If it returned a Markdown pipe table, validates and normalizes cells via `AITableFormat`.
    static func normalizeTableOutput(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("{"), let data = trimmed.data(using: .utf8) {
            struct JSONTable: Decodable {
                let columns: [String]
                let rows: [[String]]
            }
            if let decoded = try? JSONDecoder().decode(JSONTable.self, from: data),
               let rendered = AITableFormat.markdown(columns: decoded.columns, rows: decoded.rows) {
                return rendered
            }
        }

        // Attempt to parse pipe-delimited Markdown table rows and normalize through AITableFormat.
        let lines = trimmed
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        guard lines.count >= 3,
              lines[0].contains("|"),
              isMarkdownTableRuleLine(lines[1]) else {
            return trimmed
        }

        let headers = parsePipeCells(lines[0])
        let rows = lines.dropFirst(2)
            .filter { $0.contains("|") && !isMarkdownTableRuleLine($0) }
            .map(parsePipeCells)
        return AITableFormat.markdown(columns: headers, rows: rows) ?? trimmed
    }

    private static func isMarkdownTableRuleLine(_ line: String) -> Bool {
        let stripped = line.replacingOccurrences(of: "|", with: "")
            .replacingOccurrences(of: "-", with: "")
            .replacingOccurrences(of: ":", with: "")
            .trimmingCharacters(in: .whitespaces)
        return stripped.isEmpty && line.contains("-")
    }

    private static func parsePipeCells(_ line: String) -> [String] {
        var working = line.trimmingCharacters(in: .whitespaces)
        if working.hasPrefix("|") { working.removeFirst() }
        if working.hasSuffix("|") { working.removeLast() }
        return working
            .split(separator: "|", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
    }

    static func mapError(_ error: Error) -> AITransformError {
        if error is CancellationError {
            return .discarded
        }
        if let urlError = error as? URLError, urlError.code == .cancelled {
            return .discarded
        }
        if let aiError = error as? AITransformError {
            return aiError
        }
        if let violation = error as? LocalEndpointSecurity.Violation {
            switch violation {
            case .responseTooLarge:
                return .localResponseTooLarge
            case .unsupportedScheme, .credentialsNotAllowed, .nonLoopbackHost, .invalidPort, .missingURL:
                return .localEndpointInvalid
            case .invalidResponseURL, .invalidResponseLimit:
                return .localServerUnreachable
            }
        }
        if error is LocalLLMEndpointRoute.RouteError {
            return .localEndpointInvalid
        }
        return .localServerUnreachable
    }

    private static func outcomeLabel(for error: AITransformError) -> String {
        switch error {
        case .unavailable: return "unavailable"
        case .busy: return "busy"
        case .emptyInput: return "emptyInput"
        case .missingInstructions: return "missingInstructions"
        case .inputTooLarge: return "inputTooLarge"
        case .guardrailViolation: return "guardrailViolation"
        case .exceededContextWindowSize: return "exceededContextWindowSize"
        case .rateLimited: return "rateLimited"
        case .unsupportedLanguageOrLocale: return "unsupportedLanguageOrLocale"
        case .assetsUnavailable: return "assetsUnavailable"
        case .decodingFailure: return "decodingFailure"
        case .responseTruncated: return "responseTruncated"
        case .refusal: return "refusal"
        case .concurrentRequests: return "concurrentRequests"
        case .unsupportedGuide: return "unsupportedGuide"
        case .languageDrift: return "languageDrift"
        case .unexpectedRewrite: return "unexpectedRewrite"
        case .promptEcho: return "promptEcho"
        case .discarded: return "discarded"
        case .deferredBySystem: return "deferredBySystem"
        case .localServerUnreachable: return "localServerUnreachable"
        case .localEndpointInvalid: return "localEndpointInvalid"
        case .localResponseTooLarge: return "localResponseTooLarge"
        case .cloudConsentRequired: return "cloudConsentRequired"
        case .cloudAPIKeyMissing: return "cloudAPIKeyMissing"
        case .cloudKeychainUnavailable: return "cloudKeychainUnavailable"
        case .cloudAuthenticationFailed: return "cloudAuthenticationFailed"
        case .cloudQuotaExhausted: return "cloudQuotaExhausted"
        case .cloudRequestTimedOut: return "cloudRequestTimedOut"
        case .cloudProviderUnreachable: return "cloudProviderUnreachable"
        case .cloudResponseTooLarge: return "cloudResponseTooLarge"
        case .egressBlocked(let reason): return "egressBlocked.\(reason.rawValue)"
        case .unknown: return "unknown"
        }
    }

    private static func diagnosticLabel(for error: AITransformError) -> String {
        switch error {
        case .inputTooLarge: return "inputTooLarge"
        case .exceededContextWindowSize: return "exceededContextWindowSize"
        case .localServerUnreachable: return "localServerUnreachable"
        case .localEndpointInvalid: return "localEndpointInvalid"
        case .localResponseTooLarge: return "localResponseTooLarge"
        case .decodingFailure: return "decodingFailure"
        case .responseTruncated: return "responseTruncated"
        case .refusal: return "refusalProse"
        case .promptEcho: return "promptEcho"
        case .languageDrift: return "languageDrift"
        case .unexpectedRewrite: return "unexpectedRewrite"
        case .rateLimited: return "rateLimited"
        default: return "unknown"
        }
    }
}
