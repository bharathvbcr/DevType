import Foundation

/// Bounded surrounding writing context metadata (text immediately around the caret and/or
/// sanitized active browser URL) that accompanies an AI transform request. Request metadata
/// only: `AITransformPipeline.resolvedInstructions` never writes it into the prompt.
public struct AIWritingContext: Equatable, Sendable {
    public static let maxPreCaretCharacters = SelectionReader.defaultCaretPreCharacters
    public static let maxPostCaretCharacters = SelectionReader.defaultCaretPostCharacters
    public static let maxBrowserURLCharacters = 256

    public let preCaretText: String?
    public let postCaretText: String?
    public let browserURL: String?
    public let appBundleID: String?

    public init(
        preCaretText: String? = nil,
        postCaretText: String? = nil,
        browserURL: String? = nil,
        appBundleID: String? = nil
    ) {
        self.preCaretText = Self.boundedPreCaret(preCaretText)
        self.postCaretText = Self.boundedPostCaret(postCaretText)
        self.browserURL = Self.sanitizedBrowserURL(browserURL)
        self.appBundleID = Self.normalizedIdentifier(appBundleID)
    }

    public init(
        caretContext: SelectionReader.CaretContext?,
        browserURL: String?
    ) {
        self.init(
            preCaretText: caretContext?.preCaretText,
            postCaretText: caretContext?.postCaretText,
            browserURL: browserURL,
            appBundleID: caretContext?.bundleID
        )
    }

    public var isEmpty: Bool {
        preCaretText == nil && postCaretText == nil && browserURL == nil && appBundleID == nil
    }

    /// Strips credentials, query parameters, and fragments from a browser URL and bounds its length.
    public static func sanitizedBrowserURL(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty,
              var components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = components.host,
              !host.isEmpty else {
            return nil
        }
        components.user = nil
        components.password = nil
        components.query = nil
        components.fragment = nil
        guard let sanitized = components.string, !sanitized.isEmpty else {
            return nil
        }
        if sanitized.count > maxBrowserURLCharacters {
            return String(sanitized.prefix(maxBrowserURLCharacters))
        }
        return sanitized
    }

    private static func boundedPreCaret(_ raw: String?) -> String? {
        guard let raw, !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        if raw.count > maxPreCaretCharacters {
            return String(raw.suffix(maxPreCaretCharacters))
        }
        return raw
    }

    private static func boundedPostCaret(_ raw: String?) -> String? {
        guard let raw, !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        if raw.count > maxPostCaretCharacters {
            return String(raw.prefix(maxPostCaretCharacters))
        }
        return raw
    }

    private static func normalizedIdentifier(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }
}

/// Shared macOS 14+ text transform pipeline reused across `EmbeddedLocalLLMBackend`
/// and `LocalHTTPTransformBackend` so every backend shares the same prompt framing,
/// token budgeting, paragraph/line chunking, echo/leak defense, refusal screening,
/// and Markdown stripping guarantees as `AITextTransformer`.
public enum AITransformPipeline {
    /// Content-free execution metrics collected during a single `AITransformPipeline.execute` run.
    public struct ExecutionMetrics: Equatable, Sendable {
        public let timeToFirstTokenMilliseconds: Int?
        public let generationCalls: Int
        public let policyRetries: Int
        public let chunkCount: Int
        public let usedLineRepair: Bool

        public init(
            timeToFirstTokenMilliseconds: Int? = nil,
            generationCalls: Int = 0,
            policyRetries: Int = 0,
            chunkCount: Int = 0,
            usedLineRepair: Bool = false
        ) {
            self.timeToFirstTokenMilliseconds = timeToFirstTokenMilliseconds
            self.generationCalls = max(0, generationCalls)
            self.policyRetries = max(0, policyRetries)
            self.chunkCount = max(0, chunkCount)
            self.usedLineRepair = usedLineRepair
        }
    }

    /// Parameters passed to a concrete inference engine for a single generation call.
    public struct GenerationRequest: Sendable, Equatable {
        public let kind: AITransformKind
        public let systemInstructions: String
        public let userPrompt: String
        public let temperature: Double
        public let maxResponseTokens: Int
        public let attempt: Int
        public let streamPartials: Bool
        public let intentContext: AppIntentContext?

        public init(
            kind: AITransformKind,
            systemInstructions: String,
            userPrompt: String,
            temperature: Double,
            maxResponseTokens: Int,
            attempt: Int,
            streamPartials: Bool,
            intentContext: AppIntentContext? = nil
        ) {
            self.kind = kind
            self.systemInstructions = systemInstructions
            self.userPrompt = userPrompt
            self.temperature = temperature
            self.maxResponseTokens = maxResponseTokens
            self.attempt = attempt
            self.streamPartials = streamPartials
            self.intentContext = intentContext
        }
    }

    /// Resolves the canonical system instructions for a transform kind, optional app-intent
    /// context, optional bounded local-only writing style summary, and optional user custom
    /// prompt. User `customInstructions` always stay after default intent steering.
    ///
    /// `writingContext` is accepted but never written into the prompt. It holds the user's own
    /// surrounding text and page URL; small models copied those into their answers, and no
    /// output check can tell copied prose from a legitimate result. `AppIntentContext` already
    /// tells the model what kind of surface it is writing for.
    public static func resolvedInstructions(
        kind: AITransformKind,
        customInstructions: String?,
        writingContext _: AIWritingContext? = nil,
        intentContext: AppIntentContext? = nil,
        styleContext: String? = nil
    ) -> String {
        var resolved = kind.instructions
        if kind.acceptsIntentSteering,
           let steering = intentContext?.profile.aiSteeringPrompt,
           !steering.isEmpty {
            resolved += "\n\nContext: " + steering
        }
        if kind.acceptsStyleContext, let boundedStyle = boundedStyleInstructions(styleContext) {
            resolved += "\n\nLocal writing style preferences:\n" + boundedStyle
        }
        if let extra = AIActionSelection.normalized(customInstructions ?? "") {
            resolved += "\n\nAdditional instructions:\n" + extra
        }
        return resolved
    }

    /// Caps any injected style summary to a fixed token and character budget so small local
    /// models never truncate user text.
    public static func boundedStyleInstructions(
        _ rawStyleContext: String?,
        maxTokens: Int = WritingStyleMemoryStore.defaultPromptTokenBudget,
        maxCharacters: Int = WritingStyleMemoryStore.maximumPromptCharacters
    ) -> String? {
        guard let rawStyleContext else { return nil }
        let trimmed = rawStyleContext.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, maxTokens > 0, maxCharacters > 0 else { return nil }
        var candidate = trimmed.count > maxCharacters
            ? String(trimmed.prefix(maxCharacters)).trimmingCharacters(in: .whitespacesAndNewlines)
            : trimmed
        while !candidate.isEmpty && AITokenBudget.estimateTokensHeuristic(candidate) > maxTokens {
            let nextLength = max(0, candidate.count - 16)
            candidate = String(candidate.prefix(nextLength)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return candidate.isEmpty ? nil : candidate
    }

    /// Formats a chat-style prompt for raw completion engines using ChatML delimiters
    /// (Qwen 2.5 Instruct fallback when a GGUF file lacks embedded chat template metadata).
    public static func formatChatMLPrompt(
        systemInstructions: String,
        userPrompt: String
    ) -> String {
        "<|im_start|>system\n\(systemInstructions)<|im_end|>\n"
            + "<|im_start|>user\n\(userPrompt)<|im_end|>\n"
            + "<|im_start|>assistant\n"
    }

    /// Formats a chat-style prompt using Llama 3 / 3.2 Instruct header delimiters
    /// as a fallback when a GGUF file lacks embedded chat template metadata.
    public static func formatLlama3Prompt(
        systemInstructions: String,
        userPrompt: String
    ) -> String {
        "<|begin_of_text|><|start_header_id|>system<|end_header_id|>\n\n"
            + "\(systemInstructions)<|eot_id|>"
            + "<|start_header_id|>user<|end_header_id|>\n\n"
            + "\(userPrompt)<|eot_id|>"
            + "<|start_header_id|>assistant<|end_header_id|>\n\n"
    }

    /// Executes a complete transform using a backend-supplied raw generator closure,
    /// applying `AITokenBudget`, `AIChunkPlanner`, `AIPromptLeakGuard`, `AIRefusalProse`,
    /// `AIMarkdownStripper`, and line/script/length guards.
    public static func execute(
        kind: AITransformKind,
        input: String,
        customInstructions: String?,
        writingContext: AIWritingContext? = nil,
        intentContext: AppIntentContext? = nil,
        styleContext: String? = nil,
        contextSize: Int,
        attempt: Int,
        streamPartials: Bool,
        onPartial: (@Sendable (String?) -> Void)?,
        onMetrics: (@Sendable (ExecutionMetrics) -> Void)? = nil,
        generateRaw: @escaping @Sendable (
            GenerationRequest,
            @escaping @Sendable (String) -> Void
        ) async throws -> String
    ) async -> Result<String, AITransformError> {
        let tracker = PipelineMetricsTracker()
        defer {
            onMetrics?(tracker.snapshot())
        }

        if let local = AILocalTransform.run(kind: kind, input: input) {
            return local
        }

        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return .failure(.emptyInput)
        }
        if kind == .custom, AIActionSelection.normalized(customInstructions ?? "") == nil {
            return .failure(.missingInstructions)
        }

        let instructions = resolvedInstructions(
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
        let emitPartial: @Sendable (String?) -> Void = { text in
            if text != nil {
                tracker.recordFirstTokenIfNeeded()
            }
            onPartial?(text)
        }

        var chunkGranularity: AITransformText.Granularity = .automatic

        do {
            try Task.checkCancellation()
            let maxResponseTokens = try evaluateBudget(
                kind: kind,
                instructions: instructions,
                input: trimmed,
                contextSize: contextSize
            )
            tracker.setChunkCount(1)
            let text = try await generateValidated(
                kind: kind,
                instructions: instructions,
                input: trimmed,
                intentContext: intentContext,
                markdownPolicy: markdownPolicy,
                maxResponseTokens: maxResponseTokens,
                attempt: attempt,
                streamPartials: streamPartials,
                onPartial: emitPartial,
                tracker: tracker,
                generateRaw: generateRaw
            )
            if kind.preservesLineStructure,
               kind.isChunkSafe,
               AITransformText.segments(trimmed, granularity: .line).count > 1,
               !AITransformText.preservesLineStructure(input: trimmed, output: text) {
                DevTypeLog.store.debug(
                    "[AI] line structure lost kind=\(kind.rawValue, privacy: .public) — repairing per line"
                )
                tracker.markUsedLineRepair()
                chunkGranularity = .line
            } else {
                AIDiagnosticsStore.shared.recordSuccess(kind: kind.rawValue)
                return .success(AITransformText.restoringAffixes(of: input, to: text))
            }
        } catch let error as AITransformError {
            if case .inputTooLarge = error, kind.isChunkSafe {
                // Fall through to chunking below.
            } else {
                return .failure(error)
            }
        } catch is CancellationError {
            return .failure(.discarded)
        } catch {
            return .failure(mapError(error, kind: kind, input: trimmed, intentContext: intentContext))
        }

        // Chunked execution for chunk-safe transforms that exceed single-shot budget or lost line breaks.
        do {
            let planned = try await AIChunkPlanner.plan(
                AITransformText.segments(trimmed, granularity: chunkGranularity)
            ) { body in
                try evaluateBudget(
                    kind: kind,
                    instructions: instructions,
                    input: body,
                    contextSize: contextSize
                )
            }
            let chunks = planned.map(\.segment)
            guard chunks.count > 1 else {
                let estimated = AITokenBudget.estimateTokensHeuristic(trimmed)
                return .failure(.inputTooLarge(estimatedTokens: estimated, contextSize: contextSize))
            }
            tracker.setChunkCount(chunks.count)

            var pieces: [String] = []
            pieces.reserveCapacity(chunks.count)
            var assembled = ""
            for (index, plan) in planned.enumerated() {
                try Task.checkCancellation()
                let piece = try await generateChunk(
                    kind: kind,
                    instructions: instructions,
                    body: plan.segment.body,
                    intentContext: intentContext,
                    markdownPolicy: markdownPolicy,
                    maxResponseTokens: plan.maxResponseTokens,
                    attempt: attempt,
                    tracker: tracker,
                    generateRaw: generateRaw
                )
                pieces.append(piece)
                assembled = AITransformText.joined(Array(chunks.prefix(pieces.count)), bodies: pieces)
                if streamPartials {
                    let progress = assembled + (index + 1 < chunks.count ? "…" : "")
                    emitPartial(progress)
                }
            }

            if AIPromptEcho.contaminated(
                output: assembled,
                input: trimmed,
                phrases: AIPromptLeakGuard.phrases(for: kind)
            ) {
                recordViolation(
                    "promptEcho",
                    detail: "assembled chunks still contain prompt framing",
                    kind: kind,
                    attempt: attempt
                )
                return .failure(.promptEcho)
            }

            AIDiagnosticsStore.shared.recordSuccess(kind: kind.rawValue)
            return .success(AITransformText.restoringAffixes(of: input, to: assembled))
        } catch let error as AITransformError {
            return .failure(error)
        } catch is CancellationError {
            return .failure(.discarded)
        } catch {
            return .failure(mapError(error, kind: kind, input: trimmed, intentContext: intentContext))
        }
    }

    // MARK: - Helpers

    private static func evaluateBudget(
        kind: AITransformKind,
        instructions: String,
        input: String,
        contextSize: Int
    ) throws -> Int {
        let instructionTokens = AITokenBudget.estimateTokensHeuristic(instructions)
        let framingTokens = AITokenBudget.estimateTokensHeuristic(kind.framing)
        let inputTokens = AITokenBudget.estimateTokensHeuristic(input)
        return try AITokenBudget.evaluate(
            inputTokens: inputTokens,
            instructionTokens: instructionTokens,
            framingTokens: framingTokens,
            contextSize: contextSize,
            tokenBudgetMultiplier: kind.tokenBudgetMultiplier
        )
    }

    /// One chunk of a chunked run. A chunk can hold several lines, and the model flattens those
    /// as readily as it flattens a whole selection, so they get the same line-by-line repair.
    private static func generateChunk(
        kind: AITransformKind,
        instructions: String,
        body: String,
        intentContext: AppIntentContext?,
        markdownPolicy: AIMarkdownPolicy,
        maxResponseTokens: Int,
        attempt: Int,
        tracker: PipelineMetricsTracker,
        generateRaw: @escaping @Sendable (
            GenerationRequest,
            @escaping @Sendable (String) -> Void
        ) async throws -> String
    ) async throws -> String {
        guard AITransformText.hasTransformableText(body) else { return body }
        let piece = try await generateValidated(
            kind: kind,
            instructions: instructions,
            input: body,
            intentContext: intentContext,
            markdownPolicy: markdownPolicy,
            maxResponseTokens: maxResponseTokens,
            attempt: attempt,
            streamPartials: false,
            onPartial: { _ in },
            tracker: tracker,
            generateRaw: generateRaw
        )
        let lines = AITransformText.segments(body, granularity: .line)
        guard kind.preservesLineStructure, lines.count > 1,
              !AITransformText.preservesLineStructure(input: body, output: piece) else {
            return piece
        }
        tracker.markUsedLineRepair()
        var bodies: [String] = []
        for line in lines {
            // A line is its own only line, so this never repairs twice.
            bodies.append(try await generateChunk(
                kind: kind,
                instructions: instructions,
                body: line.body,
                intentContext: intentContext,
                markdownPolicy: markdownPolicy,
                maxResponseTokens: maxResponseTokens,
                attempt: attempt,
                tracker: tracker,
                generateRaw: generateRaw
            ))
        }
        return AITransformText.joined(lines, bodies: bodies)
    }

    private static func generateValidated(
        kind: AITransformKind,
        instructions: String,
        input: String,
        intentContext: AppIntentContext?,
        markdownPolicy: AIMarkdownPolicy,
        maxResponseTokens: Int,
        attempt: Int,
        streamPartials: Bool,
        onPartial: @escaping @Sendable (String?) -> Void,
        tracker: PipelineMetricsTracker,
        generateRaw: @escaping @Sendable (
            GenerationRequest,
            @escaping @Sendable (String) -> Void
        ) async throws -> String
    ) async throws -> String {
        let preservedConstructs: AIMarkdownConstruct = markdownPolicy == .preserve
            ? []
            : AIMarkdownStripper.constructs(in: input)
        let userPrompt = "\(kind.framing)\(input)"
        var lastFailure = AITransformError.languageDrift

        for extraAttempt in 0...1 {
            try Task.checkCancellation()
            if extraAttempt > 0 {
                tracker.incrementPolicyRetries()
            }
            tracker.incrementGenerationCalls()
            let currentAttempt = attempt + extraAttempt
            let temperature = currentAttempt > 0
                ? max(kind.temperature, 0.35)
                : kind.temperature
            let request = GenerationRequest(
                kind: kind,
                systemInstructions: instructions,
                userPrompt: userPrompt,
                temperature: temperature,
                maxResponseTokens: maxResponseTokens,
                attempt: currentAttempt,
                streamPartials: streamPartials,
                intentContext: intentContext
            )

            let screen = AIStreamedPartialScreen(
                kind: kind,
                input: input,
                markdownPolicy: markdownPolicy,
                preservedConstructs: preservedConstructs
            )
            let raw = try await generateRaw(request) { cumulative in
                guard streamPartials else { return }
                onPartial(screen.publishable(cumulative))
            }

            try Task.checkCancellation()

            let unwrapped = AITransformText.sanitize(
                AIPromptEcho.stripped(
                    AIModelScaffolding.stripped(raw, input: input, kind: kind),
                    input: input,
                    phrases: AIPromptLeakGuard.phrases(for: kind)
                ),
                input: input
            )
            let cleaned = AIMarkdownStripper.strip(
                unwrapped,
                policy: markdownPolicy,
                preservedConstructs: preservedConstructs
            )

            guard !cleaned.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                recordViolation("emptyOutput", detail: "model returned no text", kind: kind, attempt: extraAttempt)
                throw AITransformError.decodingFailure
            }

            if AIRefusalProse.detected(output: cleaned, input: input) {
                recordViolation(
                    "refusalProse",
                    detail: "local model returned refusal prose",
                    kind: kind,
                    attempt: extraAttempt
                )
                throw AITransformError.refusal
            }

            if let script = kind.scriptPolicy.violation(input: input, output: cleaned) {
                lastFailure = .languageDrift
                recordViolation("languageDrift", detail: "answered in \(script)", kind: kind, attempt: extraAttempt)
                continue
            }

            if AIPromptEcho.contaminated(
                output: cleaned,
                input: input,
                phrases: AIPromptLeakGuard.phrases(for: kind)
            ) {
                lastFailure = .promptEcho
                recordViolation(
                    "promptEcho",
                    detail: "answer still contains prompt framing",
                    kind: kind,
                    attempt: extraAttempt
                )
                continue
            }

            if kind.lengthPolicy.exceeded(input: input, output: cleaned) {
                lastFailure = .unexpectedRewrite
                recordViolation(
                    "unexpectedRewrite",
                    detail: "\(input.count) chars in, \(cleaned.count) out",
                    kind: kind,
                    attempt: extraAttempt
                )
                continue
            }

            // Whitespace around the answer is the model's. The caller restores the author's, and
            // between chunks it would add to the author's own separators.
            return cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        throw lastFailure
    }

    private static func recordViolation(
        _ violation: String,
        detail: String,
        kind: AITransformKind,
        attempt: Int
    ) {
        DevTypeLog.store.error(
            "[AI] \(violation, privacy: .public) kind=\(kind.rawValue, privacy: .public) detailChars=\(detail.count, privacy: .public) attempt=\(attempt, privacy: .public)"
        )
        AIDiagnosticsStore.shared.recordFailure(
            kind: kind.rawValue,
            error: violation,
            detail: detail
        )
    }

    private static func mapError(
        _ error: Error,
        kind: AITransformKind,
        input: String,
        intentContext: AppIntentContext?
    ) -> AITransformError {
        if error is CancellationError {
            return .discarded
        }
        if let aiError = error as? AITransformError {
            return aiError
        }
        var sources = [input, kind.framing, kind.instructions]
        if let steering = intentContext?.profile.aiSteeringPrompt {
            sources.append(steering)
        }
        let redacted = AIPromptLeakGuard.redact(
            error.localizedDescription,
            sources: sources
        )
        DevTypeLog.store.error(
            "[AI] local transform failed kind=\(kind.rawValue, privacy: .public) \(DevTypeLog.errorMetadata(error), privacy: .public)"
        )
        AIDiagnosticsStore.shared.recordFailure(
            kind: kind.rawValue,
            error: "unknown",
            detail: redacted
        )
        return .unknown(redacted)
    }
}

private final class PipelineMetricsTracker: @unchecked Sendable {
    private let lock = UnfairLock()
    private let startedAtNs = DispatchTime.now().uptimeNanoseconds
    private var firstTokenNs: UInt64?
    private var generationCalls = 0
    private var policyRetries = 0
    private var chunkCount = 0
    private var usedLineRepair = false

    func recordFirstTokenIfNeeded(now: UInt64 = DispatchTime.now().uptimeNanoseconds) {
        lock.withLock {
            if firstTokenNs == nil {
                firstTokenNs = now
            }
        }
    }

    func incrementGenerationCalls() {
        lock.withLock { generationCalls += 1 }
    }

    func incrementPolicyRetries() {
        lock.withLock { policyRetries += 1 }
    }

    func setChunkCount(_ count: Int) {
        lock.withLock { chunkCount = max(0, count) }
    }

    func markUsedLineRepair() {
        lock.withLock { usedLineRepair = true }
    }

    func snapshot() -> AITransformPipeline.ExecutionMetrics {
        lock.withLock {
            let ttftMs: Int?
            if let firstTokenNs, firstTokenNs >= startedAtNs {
                ttftMs = Int((firstTokenNs - startedAtNs) / 1_000_000)
            } else {
                ttftMs = nil
            }
            return AITransformPipeline.ExecutionMetrics(
                timeToFirstTokenMilliseconds: ttftMs,
                generationCalls: generationCalls,
                policyRetries: policyRetries,
                chunkCount: chunkCount,
                usedLineRepair: usedLineRepair
            )
        }
    }
}
