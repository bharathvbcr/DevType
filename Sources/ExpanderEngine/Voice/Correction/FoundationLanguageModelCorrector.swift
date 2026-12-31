import Foundation

#if canImport(FoundationModels)
import FoundationModels
#endif

/// Transcript cleanup on Apple's on-device `SystemLanguageModel` (macOS 26+).
///
/// Fully local: the transcript never leaves the machine, which is why this corrector is
/// permitted under the strictest privacy route. Bounded by the request deadline and
/// falling back to the deterministic corrector whenever the model is unavailable,
/// declines, or runs long — a correction is an enhancement, never a prerequisite for
/// delivering the user's words.
public final class FoundationLanguageModelCorrector: TranscriptCorrector, @unchecked Sendable {

    /// The on-device model's context window, in tokens, shared between the instructions,
    /// the prompt and the response.
    ///
    /// Dictation runs straight into this: a few minutes of continuous speech is thousands
    /// of tokens, and the model must also fit its answer — roughly as long as the input —
    /// in the same window. Sending an over-long transcript throws
    /// `.exceededContextWindowSize` and the session cannot answer at all, so a long
    /// dictation would silently lose cleanup entirely.
    ///
    /// Newer SDKs expose `SystemLanguageModel.contextSize` and `tokenCount(for:)` for an
    /// exact measurement. This uses a deliberately conservative character estimate instead
    /// so the budget holds on every OS version the app supports; the cost of
    /// over-estimating is one extra chunk, and the cost of under-estimating is a failed
    /// correction.
    public static let contextWindowTokens = 4096

    /// Characters per token, rounded down hard. English averages nearer four; three keeps
    /// the estimate above the true count for punctuation-dense dictation.
    private static let charactersPerToken = 3

    /// Headroom for the chat template and any tokeniser disagreement.
    private static let safetyMarginTokens = 256

    /// Injectable per-chunk responder seam so deterministic tests can exercise latency
    /// measurement, chunk splitting, and fallback accounting without live model assets.
    typealias ChunkResponder = @Sendable (
        _ instructions: String,
        _ transcript: String,
        _ deadline: Date
    ) async -> String?

    struct ChunkedResult: Equatable, Sendable {
        let text: String
        let totalChunks: Int
        let fallbackChunks: Int
    }

    public let descriptor: CorrectionProviderDescriptor
    private let fallback = DeterministicCorrector()
    private let chunkResponder: ChunkResponder?
    private let chunkBudgetOverride: Int?
    private static let responseLatch = SingleFlightLatch()

    public convenience init() {
        self.init(chunkResponder: nil, chunkBudgetOverride: nil)
    }

    init(chunkResponder: ChunkResponder?, chunkBudgetOverride: Int? = nil) {
        self.chunkResponder = chunkResponder
        self.chunkBudgetOverride = chunkBudgetOverride
        self.descriptor = CorrectionProviderDescriptor(
            id: "apple.foundation-models",
            displayName: "Apple Intelligence (On-Device)",
            modelVersion: "system-language-model",
            privacyRoute: .onDeviceOnly,
            supportsStructuredOutput: false
        )
    }

    public func probe() async -> ProviderReadiness {
        #if canImport(FoundationModels)
        if #available(macOS 26.0, *) {
            // Availability is a runtime property — Apple Intelligence can be switched off,
            // still downloading, or unsupported on this hardware. Report what is actually
            // true now, not what the OS version implies.
            let model = SystemLanguageModel(useCase: .general)
            switch model.availability {
            case .available:
                return .ready(ProviderEvidence(
                    providerID: descriptor.id,
                    modelVersion: descriptor.modelVersion,
                    probeTimestamp: Date(),
                    capabilities: ["appleIntelligence", "systemLanguageModel", "onDevicePrivate"]
                ))
            case .unavailable(let reason):
                return .temporarilyUnavailable(
                    retryAfterSeconds: nil,
                    reason: Self.failureCode(for: String(describing: reason))
                )
            @unknown default:
                return .incompatible(reason: .modelNotFound)
            }
        }
        #endif
        return .incompatible(reason: .modelNotFound)
    }

    public func correct(_ request: CorrectionRequest) async throws -> CorrectionCandidate {
        try Task.checkCancellation()
        let startNs = DispatchTime.now().uptimeNanoseconds

        if let responder = chunkResponder {
            if let result = await correctWithinContextWindow(request, responder: responder) {
                try Task.checkCancellation()
                let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds - startNs) / 1_000_000.0
                return CorrectionCandidate(
                    text: result.text,
                    providerID: descriptor.id,
                    modelVersion: descriptor.modelVersion,
                    latencyMs: elapsedMs,
                    promptVersion: CorrectionPromptBuilder.version,
                    refusalDetected: false,
                    totalChunks: result.totalChunks,
                    fallbackChunks: result.fallbackChunks
                )
            }
        } else {
            #if canImport(FoundationModels)
            if #available(macOS 26.0, *) {
                if let result = await correctWithinContextWindow(request, responder: { [self] instructions, transcript, deadline in
                    await self.respond(instructions: instructions, transcript: transcript, deadline: deadline)
                }) {
                    try Task.checkCancellation()
                    let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds - startNs) / 1_000_000.0
                    return CorrectionCandidate(
                        text: result.text,
                        providerID: descriptor.id,
                        modelVersion: descriptor.modelVersion,
                        latencyMs: elapsedMs,
                        promptVersion: CorrectionPromptBuilder.version,
                        refusalDetected: false,
                        totalChunks: result.totalChunks,
                        fallbackChunks: result.fallbackChunks
                    )
                }
            }
            #endif
        }

        // Model unavailable, declined, or over deadline — deterministic rules still run so
        // the user gets punctuation and capitalisation rather than a raw transcript.
        try Task.checkCancellation()
        return try await fallback.correct(request)
    }

    public func cancel(sessionID: VoiceSessionID) async {}

    // MARK: - Context window

    /// Conservative token estimate for a piece of text.
    static func estimatedTokens(_ text: String) -> Int {
        max(1, (text.count + charactersPerToken - 1) / charactersPerToken)
    }

    /// How many tokens of transcript one request may carry.
    ///
    /// The response is budgeted at the same size as the input, because a cleanup answer is
    /// about as long as what it cleans. Halving what remains after the instructions is what
    /// keeps a request from being accepted and then truncated mid-answer.
    static func inputTokenBudget(instructions: String) -> Int {
        let available = contextWindowTokens
            - estimatedTokens(instructions)
            - safetyMarginTokens
        return max(64, available / 2)
    }

    /// Splits a transcript into pieces that each fit the budget, preferring sentence
    /// boundaries so a chunk is never cut mid-clause — the model needs a whole sentence to
    /// punctuate it correctly.
    static func chunk(_ text: String, budgetTokens: Int) -> [String] {
        let safeBudgetTokens = max(1, budgetTokens)
        guard estimatedTokens(text) > safeBudgetTokens else { return [text] }

        let budgetCharacters = max(1, safeBudgetTokens * charactersPerToken)
        var chunks: [String] = []
        var current = ""

        for sentence in sentences(in: text) {
            // A single sentence longer than the budget (dictation without punctuation is
            // exactly this) is split on word or grapheme boundaries rather than dropped. The
            // helper uses Character offsets throughout; String.Index values from a temporary
            // prefix must never be reused against the original String.
            let sentencePieces = splitOversized(sentence, maxCharacters: budgetCharacters)
            for (index, piece) in sentencePieces.enumerated() {
                if index < sentencePieces.count - 1 {
                    if !current.isEmpty {
                        chunks.append(current)
                        current = ""
                    }
                    chunks.append(piece)
                    continue
                }

                if current.isEmpty {
                    current = piece
                } else if current.count + 1 + piece.count <= budgetCharacters {
                    current = joined([current, piece])
                } else {
                    chunks.append(current)
                    current = piece
                }
            }
        }

        if !current.trimmingCharacters(in: .whitespaces).isEmpty {
            chunks.append(current)
        }
        return chunks.isEmpty ? [text] : chunks
    }

    /// Puts chunks back together with a space, except where neither side's script uses one.
    static func joined(_ pieces: [String]) -> String {
        func isUnspaced(_ character: Character?) -> Bool {
            guard let scalar = character?.unicodeScalars.first else { return false }
            // CJK punctuation, kana, Han, and full-width forms.
            return (0x3001...0x30FF).contains(scalar.value)
                || (0x4E00...0x9FFF).contains(scalar.value)
                || (0xFF01...0xFF60).contains(scalar.value)
        }
        return pieces.reduce(into: "") { result, piece in
            if !result.isEmpty, !piece.isEmpty, !(isUnspaced(result.last) && isUnspaced(piece.first)) {
                result += " "
            }
            result += piece
        }
    }

    /// Splits an oversized sentence without ever returning an empty piece or dropping a
    /// grapheme. Whitespace at a cut is consumed as a separator because the caller rejoins
    /// corrected chunks with a single space, matching the existing sentence normalisation.
    private static func splitOversized(_ text: String, maxCharacters: Int) -> [String] {
        let characters = Array(text)
        guard characters.count > maxCharacters else { return [text] }

        var pieces: [String] = []
        var start = 0
        while start < characters.count {
            let hardEnd = min(start + maxCharacters, characters.count)
            var end = hardEnd

            if hardEnd < characters.count {
                var candidate = hardEnd
                while candidate > start, !characters[candidate - 1].isWhitespace {
                    candidate -= 1
                }
                if candidate > start {
                    end = candidate
                }
            }

            // A positive maxCharacters guarantees progress even when the window has no
            // whitespace. Include no trailing separator in the piece; consume it below.
            if end == start {
                end = hardEnd
            }
            pieces.append(String(characters[start..<end]))
            start = end
            while start < characters.count, characters[start].isWhitespace {
                start += 1
            }
        }
        return pieces
    }

    private static func sentences(in text: String) -> [String] {
        var result: [String] = []
        var current = ""
        for (index, character) in zip(text.indices, text) {
            current.append(character)
            // The mark inside "3.5" or "example.com" ends nothing, and a cut there would come
            // back as "3. 5".
            let next = text.index(after: index)
            let endsWord = next == text.endIndex || text[next].isWhitespace
            if (".!?".contains(character) && endsWord) || "。！？".contains(character) {
                let trimmed = current.trimmingCharacters(in: .whitespaces)
                if !trimmed.isEmpty { result.append(trimmed) }
                current = ""
            }
        }
        let trimmed = current.trimmingCharacters(in: .whitespaces)
        if !trimmed.isEmpty { result.append(trimmed) }
        return result.isEmpty ? [text] : result
    }

    // MARK: - Model

    /// Corrects the transcript, splitting it across sessions when it will not fit the
    /// context window. Each chunk gets a fresh session so context does not accumulate.
    private func correctWithinContextWindow(
        _ request: CorrectionRequest,
        responder: ChunkResponder
    ) async -> ChunkedResult? {
        let instructions = CorrectionPromptBuilder.systemPrompt(
            policy: request.policy,
            protectedSpans: request.protectedSpans,
            locale: request.locale,
            dictationLanguage: request.dictationLanguage
        )
        let budget = chunkBudgetOverride ?? Self.inputTokenBudget(instructions: instructions)
        let chunks = Self.chunk(request.rawTranscript, budgetTokens: budget)

        if chunks.count > 1 {
            DevTypeLog.app.info(
                "[Voice] transcript exceeds the on-device context window; correcting in \(chunks.count) chunks"
            )
        }

        var corrected: [String] = []
        var fallbackChunks = 0
        for chunk in chunks {
            guard !Task.isCancelled else { return nil }
            guard request.deadline.timeIntervalSinceNow > 0.2 else {
                // Out of time. Anything not yet corrected is returned as spoken rather than
                // dropped, so a slow model costs polish and never words.
                let remaining = chunks.count - corrected.count
                fallbackChunks += remaining
                corrected.append(contentsOf: chunks.dropFirst(corrected.count))
                break
            }
            // The full-span prompt above only sizes the budget, as its upper bound.
            let chunkInstructions = chunks.count == 1 ? instructions : CorrectionPromptBuilder.systemPrompt(
                policy: request.policy,
                protectedSpans: CorrectionPromptBuilder.spans(request.protectedSpans, mentionedIn: chunk),
                locale: request.locale,
                dictationLanguage: request.dictationLanguage
            )
            guard let piece = await responder(chunkInstructions, chunk, request.deadline),
                  !CorrectionValidator.repliesInsteadOfCleaning(piece, spoken: chunk),
                  !CorrectionPromptBuilder.introducesForeignSpan(output: piece, chunk: chunk, spans: request.protectedSpans)
            else {
                fallbackChunks += 1
                corrected.append(chunk)   // this chunk stays as spoken
                continue
            }
            corrected.append(piece)
        }

        let joined = Self.joined(corrected).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !joined.isEmpty else { return nil }
        return ChunkedResult(
            text: joined,
            totalChunks: chunks.count,
            fallbackChunks: fallbackChunks
        )
    }

    #if canImport(FoundationModels)

    @available(macOS 26.0, *)
    private func respond(to request: CorrectionRequest) async -> String? {
        await respond(
            instructions: CorrectionPromptBuilder.systemPrompt(
                policy: request.policy,
                protectedSpans: request.protectedSpans,
                locale: request.locale,
                dictationLanguage: request.dictationLanguage
            ),
            transcript: request.rawTranscript,
            deadline: request.deadline
        )
    }

    @available(macOS 26.0, *)
    private func respond(instructions: String, transcript: String, deadline: Date) async -> String? {
        let budget = deadline.timeIntervalSinceNow
        guard budget.isFinite, budget > 0.2, !Task.isCancelled else { return nil }

        let prompt = CorrectionPromptBuilder.userPrompt(rawTranscript: transcript)

        do {
            let first: String? = try await Self.responseLatch.run(timeout: budget) {
                let model = SystemLanguageModel(
                    useCase: .general,
                    guardrails: .permissiveContentTransformations
                )
                guard case .available = model.availability else { return nil }
                let session = LanguageModelSession(model: model, instructions: instructions)
                let response = try await session.respond(to: Prompt(prompt))
                return response.content
            }
            guard let first else { return nil }

            let cleaned = CorrectionOutputSanitizer.sanitize(
                first,
                original: transcript,
                markdown: AIPreferences.voiceMarkdownPolicy
            )
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return cleaned.isEmpty ? nil : cleaned
        } catch {
            DevTypeLog.app.info("[Voice] Apple Intelligence correction unavailable: \(DevTypeLog.errorMetadata(error), privacy: .public)")
            return nil
        }
    }

    private static func failureCode(for reason: String) -> FailureCode {
        let lower = reason.lowercased()
        if lower.contains("download") || lower.contains("notready") { return .modelNotFound }
        if lower.contains("devicenoteligible") || lower.contains("eligible") { return .modelLoadFailed }
        return .modelNotFound
    }
    #endif
}
