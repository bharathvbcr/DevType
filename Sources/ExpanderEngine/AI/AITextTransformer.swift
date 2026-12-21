import Foundation

#if canImport(FoundationModels)
import FoundationModels
#endif

// MARK: - Availability / errors (no FoundationModels dependency)

/// On-device model readiness, mapped for UI localization later.
public enum AIModelAvailability: Equatable, Sendable {
    case available
    case unavailable(Reason)

    /// `CaseIterable` so `AppStringKeyCoverageTests` iterates the real set: a
    /// hand-copied list is exactly how a new reason ships with no string behind it.
    public enum Reason: Equatable, Sendable, CaseIterable {
        /// Process is running below macOS 26.
        case unsupportedOS
        /// This binary was compiled on a toolchain without Apple Foundation Models.
        case buildLacksFoundationModels
        case deviceNotEligible
        case appleIntelligenceNotEnabled
        case modelNotReady
        /// Configured loopback local LLM server could not be reached.
        case localServerUnreachable
        /// An interactive check's budget ran out before the local LLM server answered its
        /// readiness probe. The probe keeps running; nothing has shown the server is down.
        case localServerStillChecking
        /// Configured local LLM URL is not a valid loopback endpoint or supported API path.
        case localEndpointInvalid
    }
}

/// Failures from an AI transform. Cases are localization-key friendly; the UI maps them.
public enum AITransformError: Error, Equatable, Sendable {
    case unavailable(AIModelAvailability.Reason)
    /// Another transform is already in flight (single-flight guard).
    case busy
    case emptyInput
    /// `.custom` was asked for without instructions. Its own prompt only says "follow the
    /// additional instructions provided with the request", so there is nothing to follow —
    /// the model would be steered by nothing at all. Refused rather than run blind.
    case missingInstructions
    case inputTooLarge(estimatedTokens: Int, contextSize: Int)
    case guardrailViolation
    case exceededContextWindowSize
    case rateLimited
    case unsupportedLanguageOrLocale
    case assetsUnavailable
    case decodingFailure
    case refusal
    case concurrentRequests
    /// Guided-generation schema / guide was rejected by the model.
    case unsupportedGuide
    /// The model answered in a writing system the transform forbids (e.g. English
    /// proofread coming back in Devanagari). Nothing is injected.
    case languageDrift
    /// The model rewrote or answered the text instead of correcting it. Nothing is
    /// injected — a proofread that doubles in length is not a proofread.
    case unexpectedRewrite
    /// The model copied part of the prompt (the framing line / instructions) into its
    /// answer. Nothing is injected — "Proofread the text below…" must never appear in
    /// the user's document.
    case promptEcho
    /// Caller discarded the result (Cancel). Generation may still finish; do not inject.
    case discarded
    /// macOS's model service refused to run the request because of the current system state.
    /// The model is installed and reports itself available; the refusal is transient and the
    /// user's remedy is to free resources and retry. See `isSystemDeferral(_:)`.
    case deferredBySystem
    /// The configured local loopback LLM server could not be reached or returned an error status.
    case localServerUnreachable
    /// The configured local LLM endpoint is not a valid loopback URL or supported API path.
    case localEndpointInvalid
    /// The local LLM server response exceeded `LocalEndpointSecurity`'s byte budget.
    case localResponseTooLarge
    case unknown(String)

    /// `ModelManagerServices.ModelManagerError` 1013, anywhere in the error's wrapped causes.
    ///
    /// Observed 2026-10-01 on macOS 27.0.1 as the leaf of
    /// `FoundationModels.LanguageModelError -1 → com.apple.SensitiveContentAnalysisML 15 →
    /// CombinedTextSanitizerBackend.BackendError 1 → ModelManagerError 1013`, while
    /// `modelmanagerd` logged `Not executed due to current system state ["CriticalMemoryPressure"],
    /// try again later`. The wrappers depend on which stage hit the refusal (here the input
    /// sanitizer; generation logs the same 1013 through TokenGenerator), so only the leaf is
    /// matched. The state list lives in the daemon's log, not in the error, so this proves
    /// "refused for system state" — memory was the state observed, not one the error names.
    public static func isSystemDeferral(_ error: Error) -> Bool {
        ErrorGraph.walk(error).nodes.contains {
            $0.domain == modelManagerErrorDomain && $0.code == modelManagerSystemStateRefusal
        }
    }

    static let modelManagerErrorDomain = "ModelManagerServices.ModelManagerError"
    static let modelManagerSystemStateRefusal = 1_013
}

/// Handle returned from a GCD-style transform. `discard()` drops the result *and* stops
/// the work; `settled()` reports when that work has finished unwinding.
///
/// It used to only drop the result — "the model may keep running" was the documented
/// contract. But a generation that keeps running keeps `AITextTransformer`'s single-flight
/// latch, so the very next request (the Retry, the tone change, the transform the user
/// asked for *instead*) was refused `.busy` by the request it had just replaced, and the
/// preview panel went blank with an error it could never clear. Abandoned work has to
/// release what it holds, and a caller replacing its own request has to be able to wait
/// for that release rather than race it.
public final class AITransformDiscardHandle: @unchecked Sendable {
    private let once: AITransformOnceCompletion
    private let lock = UnfairLock()
    private var task: Task<Void, Never>?
    /// `discard()` can land before the task is attached — the handle is handed to the
    /// caller from the same statement that creates the task — so the request is recorded
    /// and applied on attach instead of being lost.
    private var cancelRequested = false

    init(once: AITransformOnceCompletion) {
        self.once = once
    }

    func attach(_ task: Task<Void, Never>) {
        let cancelNow: Bool = lock.withLock {
            self.task = task
            return cancelRequested
        }
        if cancelNow { task.cancel() }
    }

    /// Completes exactly once with `.discarded` if still pending, and cancels the
    /// generation so it stops holding the model and the single-flight latch. Late
    /// successes are dropped.
    public func discard() {
        once.complete(.failure(.discarded))
        let running: Task<Void, Never>? = lock.withLock {
            cancelRequested = true
            return task
        }
        running?.cancel()
    }

    /// Resolves once the generation has finished unwinding and released the single-flight
    /// latch. Cancellation is cooperative, so this can outlast `discard()` by however long
    /// the model takes to reach its next suspension point; awaiting it is what makes a
    /// replacement request deterministic instead of a race against `.busy`.
    public func settled() async {
        guard let task = lock.withLock({ self.task }) else { return }
        await task.value
    }

    /// A handle with no generation behind it. The preview can discard it the same way it
    /// discards a real request; `settled()` returns immediately because nothing is running.
    /// Stand-in runners return one so a test can deliver snapshots without a model session.
    public static func unattached(
        onDiscard: (@Sendable () -> Void)? = nil
    ) -> AITransformDiscardHandle {
        AITransformDiscardHandle(
            once: AITransformOnceCompletion(queue: .main, handler: { result in
                if case .failure(.discarded) = result {
                    onDiscard?()
                }
            })
        )
    }
}

/// Ensures a transform completion handler runs at most once, on a chosen queue.
final class AITransformOnceCompletion: @unchecked Sendable {
    private let lock = UnfairLock()
    private let queue: DispatchQueue
    private var handler: (@Sendable (Result<String, AITransformError>) -> Void)?

    init(
        queue: DispatchQueue,
        handler: @escaping @Sendable (Result<String, AITransformError>) -> Void
    ) {
        self.queue = queue
        self.handler = handler
    }

    func complete(_ result: Result<String, AITransformError>) {
        let pending: (@Sendable (Result<String, AITransformError>) -> Void)? = lock.withLock {
            let h = handler
            handler = nil
            return h
        }
        guard let pending else { return }
        queue.async { pending(result) }
    }
}

// MARK: - Token budget (no FoundationModels dependency)

/// Pure context-window budgeting (no live model). Used by `AITextTransformer` and unit tests.
public enum AITokenBudget {
    /// Budget slack for framing and token-estimate drift (no longer a guided-schema
    /// reserve; plain-String generation pays no schema cost). Kept so budgets stay
    /// conservative.
    public static let schemaReserveTokens = 160
    public static let minimumResponseTokens = 32

    /// Heuristic used when `tokenCount(for:)` is unavailable.
    public static func estimateTokensHeuristic(_ text: String) -> Int {
        max(1, (text.count + 3) / 4)
    }

    /// Returns the clamped `maximumResponseTokens` for generation, or throws `.inputTooLarge`.
    public static func evaluate(
        inputTokens: Int,
        instructionTokens: Int,
        framingTokens: Int,
        contextSize: Int,
        tokenBudgetMultiplier: Double
    ) throws -> Int {
        let invalidBudget = AITransformError.inputTooLarge(
            estimatedTokens: Int.max, contextSize: max(0, contextSize)
        )
        guard inputTokens >= 0, instructionTokens >= 0, framingTokens >= 0, contextSize > 0,
              tokenBudgetMultiplier.isFinite, tokenBudgetMultiplier > 0 else { throw invalidBudget }
        let scaled = (Double(inputTokens) * tokenBudgetMultiplier).rounded(.up)
        // Double(Int.max) rounds up to an unrepresentable Int, so the upper bound is strict.
        guard scaled.isFinite, scaled >= 0, scaled < Double(Int.max) else { throw invalidBudget }
        let rawMax = Int(scaled)
        let maxResponse = max(minimumResponseTokens, rawMax)

        var fixed = 0
        for component in [instructionTokens, inputTokens, framingTokens, schemaReserveTokens] {
            let (sum, overflow) = fixed.addingReportingOverflow(component)
            guard !overflow else { throw invalidBudget }
            fixed = sum
        }
        let (estimated, overflow) = fixed.addingReportingOverflow(maxResponse)
        guard !overflow else { throw invalidBudget }

        if estimated > contextSize {
            throw AITransformError.inputTooLarge(
                estimatedTokens: estimated,
                contextSize: contextSize
            )
        }

        let room = max(minimumResponseTokens, contextSize - fixed)
        return min(maxResponse, room)
    }
}

// MARK: - Chunk budgeting and bounded static-token cache (no FoundationModels dependency)

/// Plans a chunked run: every segment is sized against the budget exactly once, and the budget
/// that admitted it is carried with it so generation never re-counts the same text.
public enum AIChunkPlanner {
    public struct Planned: Equatable, Sendable {
        public let segment: AITransformText.Segment
        public let maxResponseTokens: Int
    }

    /// Recursively divides only the segment `evaluate` rejects with `.inputTooLarge`, preserving
    /// its exact separator. `evaluate` returns the segment body's `maximumResponseTokens`.
    public static func plan(
        _ initial: [AITransformText.Segment],
        evaluate: (String) async throws -> Int
    ) async throws -> [Planned] {
        var pending = initial
        var result: [Planned] = []
        result.reserveCapacity(initial.count)
        while !pending.isEmpty {
            let segment = pending.removeFirst()
            do {
                result.append(Planned(segment: segment, maxResponseTokens: try await evaluate(segment.body)))
            } catch let error as AITransformError {
                guard case .inputTooLarge = error,
                      let split = AITransformText.splitForChunking(segment) else {
                    throw error
                }
                pending.insert(split.second, at: 0)
                pending.insert(split.first, at: 0)
            }
        }
        return result
    }
}

/// Least-recently-used cache with a hard entry cap. `.custom` instructions are user text, so a
/// cache keyed by instructions without a cap grows with every distinct instruction ever run.
public struct AIBoundedCache<Value> {
    public let capacity: Int
    private var storage: [String: Value] = [:]
    private var recency: [String] = []

    public init(capacity: Int) {
        precondition(capacity > 0, "A cache needs room for at least one entry")
        self.capacity = capacity
    }

    public var count: Int { storage.count }

    public mutating func value(forKey key: String) -> Value? {
        guard let value = storage[key] else { return nil }
        touch(key)
        return value
    }

    public mutating func insert(_ value: Value, forKey key: String) {
        storage[key] = value
        touch(key)
        while recency.count > capacity {
            storage.removeValue(forKey: recency.removeFirst())
        }
    }

    private mutating func touch(_ key: String) {
        if let index = recency.firstIndex(of: key) { recency.remove(at: index) }
        recency.append(key)
    }
}

// MARK: - Pure text plumbing (no FoundationModels dependency)

/// Input/output shaping shared by `AITextTransformer` and unit tests.
public enum AITransformText {

    /// One paragraph (or line) plus the whitespace that separated it from the next.
    /// Chunked transforms rejoin with the *original* separators — a fixed "\n\n"
    /// silently rewrites the author's spacing, which proofread promises not to do.
    public struct Segment: Equatable, Sendable {
        public let body: String
        public let separator: String

        public init(body: String, separator: String) {
            self.body = body
            self.separator = separator
        }
    }

    public enum Granularity: Sendable {
        /// Paragraphs, falling back to lines when the text is one paragraph.
        case automatic
        /// Every line break starts a new segment.
        case line
    }

    /// Paragraph split; falls back to a line split when the text is one paragraph,
    /// so a long unbroken block still has somewhere to break rather than refusing.
    public static func segments(
        _ text: String,
        granularity: Granularity = .automatic
    ) -> [Segment] {
        if granularity == .line { return split(text, minimumNewlines: 1) }
        let paragraphs = split(text, minimumNewlines: 2)
        if paragraphs.count > 1 { return paragraphs }
        let lines = split(text, minimumNewlines: 1)
        return lines.count > 1 ? lines : paragraphs
    }

    /// Whether a result kept the input's exact line shape — same number of lines and
    /// the same breaks between them. The on-device model reliably flattens multi-line
    /// input, or quietly eats blank lines, however firmly the prompt asks it not to,
    /// so proofread verifies the shape instead of trusting it.
    public static func preservesLineStructure(input: String, output: String) -> Bool {
        segments(input, granularity: .line).map(\.separator)
            == segments(output, granularity: .line).map(\.separator)
    }

    public static func joined(_ segments: [Segment], bodies: [String]) -> String {
        var out = ""
        for (index, segment) in segments.enumerated() {
            out += (index < bodies.count ? bodies[index] : segment.body)
            out += segment.separator
        }
        return out
    }

    /// Splits one segment at a safe `Character` boundary while preserving every source character.
    /// A whitespace run near the midpoint becomes the separator between the two new segments; an
    /// unbroken token is split at the nearest grapheme boundary instead. The original trailing
    /// separator remains owned by the second segment, so `joined` is byte-identical when both
    /// bodies are unchanged.
    public static func splitForChunking(_ segment: Segment) -> (first: Segment, second: Segment)? {
        let characters = Array(segment.body)
        guard characters.count > 1 else { return nil }

        let midpoint = characters.count / 2
        var whitespaceStart: Int?
        var whitespaceEnd: Int?
        let searchRadius = max(1, characters.count / 4)
        let lowerBound = max(0, midpoint - searchRadius)
        let upperBound = min(characters.count - 1, midpoint + searchRadius)

        for index in lowerBound...upperBound where characters[index].isWhitespace {
            var start = index
            while start > 0, characters[start - 1].isWhitespace { start -= 1 }
            var end = index + 1
            while end < characters.count, characters[end].isWhitespace { end += 1 }
            if start > 0, end < characters.count {
                whitespaceStart = start
                whitespaceEnd = end
                break
            }
        }

        let splitAt: Int
        let separator: String
        if let whitespaceStart, let whitespaceEnd {
            splitAt = whitespaceStart
            separator = String(characters[whitespaceStart..<whitespaceEnd])
        } else {
            splitAt = midpoint
            separator = ""
        }
        guard splitAt > 0, splitAt < characters.count else { return nil }

        let firstBody = String(characters[..<splitAt])
        let secondStart = whitespaceEnd ?? splitAt
        let secondBody = String(characters[secondStart...])
        guard !firstBody.isEmpty, !secondBody.isEmpty else { return nil }

        return (
            Segment(body: firstBody, separator: separator),
            Segment(body: secondBody, separator: segment.separator)
        )
    }

    private static func split(_ text: String, minimumNewlines: Int) -> [Segment] {
        var result: [Segment] = []
        var body = ""
        var pending = ""
        var newlines = 0

        func closeSegment(with separator: String) {
            if !body.isEmpty {
                result.append(Segment(body: body, separator: separator))
                body = ""
            } else if let last = result.popLast() {
                result.append(Segment(body: last.body, separator: last.separator + separator))
            }
        }

        for character in text {
            if character.isWhitespace {
                pending.append(character)
                if character.isNewline { newlines += 1 }
                continue
            }
            if newlines >= minimumNewlines {
                closeSegment(with: pending)
            } else {
                body += pending
            }
            pending = ""
            newlines = 0
            body.append(character)
        }
        closeSegment(with: pending)
        return result
    }

    /// Re-attaches the selection's own leading / trailing whitespace to a result.
    /// The model is handed trimmed input, so without this a selection like
    /// `" hello "` is replaced by `"hello"` and words weld together in the field.
    public static func restoringAffixes(of original: String, to result: String) -> String {
        let core = result.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !core.isEmpty else { return result }
        return leadingWhitespace(original) + core + trailingWhitespace(original)
    }

    public static func leadingWhitespace(_ text: String) -> String {
        String(text.prefix(while: { $0.isWhitespace }))
    }

    public static func trailingWhitespace(_ text: String) -> String {
        String(text.reversed().prefix(while: { $0.isWhitespace }).reversed())
    }

    /// Strips wrappers the model adds on its own — a code fence or a pair of quotes
    /// the input never had. Anything the input already carried is left alone.
    public static func sanitize(_ text: String, input: String) -> String {
        var out = text

        if !input.contains("```") {
            let lines = out.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
            if lines.count >= 2,
               lines[0].trimmingCharacters(in: .whitespaces).hasPrefix("```"),
               lines[lines.count - 1].trimmingCharacters(in: .whitespaces) == "```" {
                out = lines.dropFirst().dropLast().joined(separator: "\n")
            }
        }

        let trimmed = out.trimmingCharacters(in: .whitespacesAndNewlines)
        let inputTrimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let pairs: [(Character, Character)] = [("\"", "\""), ("\u{201C}", "\u{201D}"), ("'", "'")]
        for (open, close) in pairs {
            guard trimmed.count >= 2, trimmed.first == open, trimmed.last == close else { continue }
            let inner = String(trimmed.dropFirst().dropLast())
            // An interior quote means the pair is probably the author's, not a wrapper.
            guard !inner.contains(open), !inner.contains(close) else { continue }
            guard !(inputTrimmed.first == open && inputTrimmed.last == close) else { continue }
            out = inner
            break
        }
        return out
    }
}

/// How far a result may drift in size from the text it came from.
///
/// A correction stays about as long as the original. When the model answers the text
/// instead of correcting it — it does this with questions and instructions — the reply
/// balloons, and on the direct path that lands in the user's field with no review.
public enum AILengthPolicy: Sendable, Equatable {
    /// Roughly the same size, with slack for short inputs where one fix moves the
    /// ratio a lot ("hi" → "Hi, there.").
    case correction
    case unconstrained

    /// Characters of slack before the ratio applies at all.
    static let floorCharacters = 40
    static let maximumGrowth = 2.0

    public func exceeded(input: String, output: String) -> Bool {
        guard self == .correction else { return false }
        let limit = max(
            Self.floorCharacters,
            Int(Double(input.count) * Self.maximumGrowth)
        )
        return output.count > limit
    }
}

/// Writing systems a transform is allowed to answer in.
///
/// The prompt asks; this enforces. A small on-device model answering English input
/// in Devanagari — the bug this shipped to fix — is invisible to every other check,
/// and on the direct path it lands in the user's field unreviewed.
public enum AIScriptPolicy: Sendable, Equatable {
    /// The reply may only use scripts the input already used (proofread).
    case sameAsInput
    /// The reply must be Latin letters (romanized Telugu / Hindi, or English).
    case latinOnly
    case unconstrained

    /// `nil` when the output is acceptable, else the offending script's name.
    public func violation(input: String, output: String) -> String? {
        switch self {
        case .unconstrained:
            return nil
        case .latinOnly:
            return AIScriptFamily.families(in: output)
                .subtracting([.latin])
                .first?
                .rawValue
        case .sameAsInput:
            return AIScriptFamily.families(in: output)
                .subtracting(AIScriptFamily.families(in: input))
                .first?
                .rawValue
        }
    }
}

/// Coarse writing-system buckets. Only letters are classified — punctuation, digits,
/// and emoji carry no language and would otherwise fire false violations.
public enum AIScriptFamily: String, Sendable, Hashable {
    case latin, devanagari, telugu, otherIndic, cjk, hangul, cyrillic, greek, arabic, hebrew, other

    public static func families(in text: String) -> Set<AIScriptFamily> {
        var found: Set<AIScriptFamily> = []
        for character in text where character.isLetter {
            for scalar in character.unicodeScalars {
                if let family = family(of: scalar) { found.insert(family) }
            }
        }
        return found
    }

    static func family(of scalar: Unicode.Scalar) -> AIScriptFamily? {
        switch scalar.value {
        case 0x0041...0x005A, 0x0061...0x007A, 0x00C0...0x024F, 0x1E00...0x1EFF:
            return .latin
        case 0x0370...0x03FF, 0x1F00...0x1FFF:
            return .greek
        case 0x0400...0x04FF, 0x0500...0x052F:
            return .cyrillic
        case 0x0590...0x05FF:
            return .hebrew
        case 0x0600...0x06FF, 0x0750...0x077F:
            return .arabic
        case 0x0900...0x097F:
            return .devanagari
        case 0x0C00...0x0C7F:
            return .telugu
        case 0x0980...0x09FF, 0x0A00...0x0BFF, 0x0C80...0x0D7F:
            return .otherIndic
        case 0x3040...0x30FF, 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF:
            return .cjk
        case 0x1100...0x11FF, 0xAC00...0xD7AF:
            return .hangul
        default:
            return .other
        }
    }
}

/// Detects and removes prompt echoes from a model answer.
///
/// The on-device model is handed its instructions twice — once as system instructions
/// and once as the framing line immediately before the selection. Small models
/// sometimes copy that framing into the reply ("Proofread the text below.
/// Return it corrected…"), and on the direct path that text lands in the user's
/// document with no review. Guided generation, the script policy, and the length
/// policy all let an echo through: it is the right script and roughly the input's
/// size. This is the check that actually catches it.
///
/// Scope note: only the per-request *framing* is matched (it is static per kind and
/// is what leaks in practice). Custom instructions are user-authored prose; matching
/// them would risk eating legitimate content whenever they overlap the selection.
public enum AIPromptEcho: Sendable {

    /// Minimum normalized length of a phrase before stripping/flagging. Below this,
    /// generic words ("transform", "text") could match innocent output.
    static let minimumPhraseLength = 12

    /// Characters an echo may carry between itself and the real content
    /// ("…own language:\n\nHello" → the colon and newlines are the echo's, not ours).
    ///
    /// Sentence punctuation is deliberately absent. A period between an echo and the
    /// content is ambiguous — it may be the echo's sentence end or the content's — so
    /// it is handled by the explicit terminal-period rule in `stripLeadingPhrase`
    /// instead of blanket consumption, and content punctuation always survives.
    private static let boundarySeparators: Set<Character> = [
        " ", "\t", "\n", "\r", ":", "\"", "'", "\u{201C}", "\u{201D}", "-", "\u{2014}"
    ]

    /// The prompt phrases a reply might echo, longest first. Derived from the framing
    /// so every transform kind is covered without per-kind code. Each framing line is
    /// broken into its sentences/clauses — the model frequently echoes just
    /// "Proofread the text below." rather than the whole line.
    public static func phrases(framing: String) -> [String] {
        var found: Set<String> = []
        for line in framing.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { continue }
            // Sentence terminators delimit echoable clauses; they are formatting, so
            // they never join two words of one phrase.
            for clause in trimmed.split(whereSeparator: { $0 == "." || $0 == ":" }) {
                let phrase = normalized(String(clause))
                guard phrase.count >= minimumPhraseLength else { continue }
                found.insert(phrase)
            }
        }
        return found.sorted { $0.count > $1.count }
    }

    /// Comparison form: case-insensitive, whitespace-collapsed, punctuation-skipped.
    ///
    /// Punctuation is dropped because echoing models drop it too ("corrected, in" →
    /// "corrected in"), and a comma-for-comma comparison would miss exactly the sloppiest
    /// echoes. The strip walk mirrors this form character-by-character on the original
    /// string, so the cut still lands at the right offset despite the lossy comparison.
    ///
    /// Skipped punctuation must behave identically in both forms: like the strip walk,
    /// only a *consumed* character clears the run-of-whitespace flag. Clearing it on
    /// punctuation instead produced "prompt — no" → "prompt  no" here while the strip
    /// walk built "prompt no" — phrases containing spaced punctuation (em dashes in the
    /// instruction sentences) were then unfindable and never stripped.
    public static func normalized(_ text: String) -> String {
        var out = ""
        var lastWasSpace = false
        for character in text {
            if character.isWhitespace {
                if !lastWasSpace && !out.isEmpty { out.append(" ") }
                lastWasSpace = true
                continue
            }
            guard character.isLetter || character.isNumber else { continue }
            lastWasSpace = false
            out.append(contentsOf: character.lowercased())
        }
        while out.hasSuffix(" ") { out.removeLast() }
        return out
    }

    /// Removes leading / trailing echoes of the framing from a model answer.
    ///
    /// Never strips when the author's own input contains the same phrase — a user who
    /// selected text that literally begins with "Proofread the text below" keeps it.
    public static func stripped(_ output: String, input: String, framing: String) -> String {
        stripped(output, input: input, phrases: phrases(framing: framing))
    }

    /// Precomputed-phrase variant. Callers that check many outputs against one prompt
    /// surface (the transformer, `AIPromptLeakGuard`) extract once and reuse.
    public static func stripped(_ output: String, input: String, phrases: [String]) -> String {
        let inputNormalized = normalized(input)
        var out = output
        // Framing has at most a handful of clauses; a small fixed bound terminates
        // even if a pathological answer repeats them.
        for _ in 0..<8 {
            var strippedSomething = false
            for phrase in phrases where !inputNormalized.contains(phrase) {
                if let head = stripLeadingPhrase(out, phrase: phrase) {
                    out = head
                    strippedSomething = true
                }
                if let tail = stripTrailingPhrase(out, phrase: phrase) {
                    out = tail
                    strippedSomething = true
                }
            }
            if !strippedSomething { break }
        }
        return out
    }

    /// True when the answer still quotes prompt text after stripping — the signal to
    /// re-roll rather than inject. Phrases the input itself contains never count,
    /// so an author writing *about* the framing is never blocked.
    public static func contaminated(
        output: String,
        input: String,
        framing: String
    ) -> Bool {
        contaminated(output: output, input: input, phrases: phrases(framing: framing))
    }

    /// Precomputed-phrase variant — see `stripped(_:input:phrases:)`.
    public static func contaminated(
        output: String,
        input: String,
        phrases: [String]
    ) -> Bool {
        let inputNormalized = normalized(input)
        let outputNormalized = normalized(output)
        return phrases.contains { phrase in
            !inputNormalized.contains(phrase) && outputNormalized.contains(phrase)
        }
    }

    /// Cuts `phrase` off the start of `text`, or nil when it does not start with it.
    ///
    /// Matching walks the original string and builds the same lossy comparison form as
    /// `normalized` (punctuation skipped, whitespace collapsed), so the cut lands after
    /// the real characters even when the echo's punctuation differs from the framing's.
    ///
    /// After a full match, only true boundary separators are consumed — plus one period
    /// that reads as terminal (". Content"). A period followed directly by more content
    /// stays: "below.Fix this" is ambiguous, and ambiguity resolves in favour of the
    /// author's text.
    static func stripLeadingPhrase(_ text: String, phrase: String) -> String? {
        guard !phrase.isEmpty else { return nil }
        var accumulated = ""
        var lastAppendedWasSpace = false
        for (index, character) in zip(text.indices, text) {
            if character.isWhitespace {
                if !lastAppendedWasSpace && !accumulated.isEmpty {
                    accumulated.append(" ")
                    lastAppendedWasSpace = true
                }
            } else if character.isLetter || character.isNumber {
                accumulated.append(contentsOf: character.lowercased())
                lastAppendedWasSpace = false
            } else {
                // Punctuation: skipped in the comparison, but it still occupies the
                // original string — the cut below accounts for it via `index`.
                continue
            }
            if accumulated.count >= phrase.count {
                guard accumulated == phrase else { return nil }
                var remainder = text[text.index(after: index)...]
                // The echo's own sentence period: consume only when terminal.
                if remainder.first == "." {
                    let next = remainder.index(after: remainder.startIndex)
                    if next == remainder.endIndex || remainder[next].isWhitespace || remainder[next] == ":" {
                        remainder.removeFirst()
                    }
                }
                while let first = remainder.first, boundarySeparators.contains(first) {
                    remainder.removeFirst()
                }
                return String(remainder)
            }
            guard phrase.hasPrefix(accumulated) else { return nil }
        }
        return nil
    }

    /// Mirror of `stripLeadingPhrase` for an echo at the end of the answer.
    ///
    /// In reversed orientation a post-match period would belong to the *content*
    /// ("Fixed. Proofread…" — the period ends the author's sentence), which is why the
    /// terminal-period consumption must not run here; only true separators go.
    static func stripTrailingPhrase(_ text: String, phrase: String) -> String? {
        guard let cut = stripLeadingPhrase(
            String(text.reversed()),
            phrase: String(phrase.reversed())
        ) else { return nil }
        var restored = String(cut.reversed())
        // The whitespace that separated content from echo leaves with the echo.
        while let last = restored.last, last == " " || last == "\t" || last == "\n" || last == "\r" {
            restored.removeLast()
        }
        return restored
    }
}

/// Detects the refusal prose plain-String generation returns instead of throwing.
///
/// Under `.permissiveContentTransformations`, `String` generation never throws a
/// guardrail error; when the model declines a request it answers with prose such as
/// "Sorry, I can't help with that…" (Apple's Foundation Models safety guidance).
/// Left undetected, that answer would be injected into the user's document exactly
/// like a correction. Apple offers no structured marker and itself notes the reply
/// may be indistinguishable from real output, so this check is deliberately narrow
/// and requires TWO independent keys before failing a transform:
///
/// 1. The answer *opens* with a known refusal opener — matched as whole words after
///    lowercasing, stripping invisible characters, and ignoring wrapper/markdown
///    punctuation, so "**Sorry**, …" and a BOM-prefixed reply still match while
///    "Sorryville Gazette…" does not. An apology mid-text is the author's own words.
/// 2. The opening sentence asserts inability ("can't help", "unable to comply") in
///    wording largely absent from the selection. A transform of an apologetic
///    selection keeps nearly all of its words ("sorry i cant come" → "Sorry, I
///    can't come"); a refusal replaces them. This is what separates the dangerous
///    mix — a refusal bolted onto the real corrected text — from an author writing
///    about apologies, and why rewriting kinds (enhance, custom) are judged only by
///    their opening sentence rather than whole-answer similarity.
///
/// Known limits, accepted deliberately: letter-spaced evasion ("s o r r y") destroys
/// the words themselves and is not modeled; non-English refusal prose is out of scope
/// (script and preview policies partially backstop constrained kinds); a selection
/// that literally contains a refusal sentence teaches the containment check to wave
/// its echo through — self-inflicted, user-owned text either way. A miss degrades to
/// surfacing odd prose as the result; a hit fails the transform cleanly as `.refusal`.
public enum AIRefusalProse {

    /// Lowercased refusal openers as token lists over normalized text — apostrophes
    /// are stripped during normalization, so "i'm"/"im" and "can't"/"cant" unify
    /// across spellings. Conservative: a form joins only once Apple documents it
    /// or it is seen.
    private static let openers: [[String]] = [
        ["sorry"],
        ["im", "sorry"],
        ["i", "am", "sorry"],
        ["i", "apologize"],
        ["i", "cannot"],
        ["i", "cant"],
        ["unfortunately", "i", "cannot"],
        ["unfortunately", "i", "cant"],
        ["as", "an", "ai"]
    ]

    /// Verbs that turn an apology into a refusal: "can't help", "won't assist",
    /// "unable to comply". Negation alone is not evidence — "can't overstate" is
    /// emphasis, not refusal.
    private static let refusalVerbs: Set<String> = [
        "help", "assist", "comply", "process", "provide",
        "fulfil", "fulfill", "perform", "rewrite", "complete"
    ]

    /// Share of the opening sentence's tokens that may appear in the selection
    /// before the opening counts as model-authored rather than the author's own.
    /// Corrections fix spelling, so an author's own opening still shares most words;
    /// the bar sits low enough to absorb that drift and nothing else.
    private static let maximumHeadContainment = 0.5

    /// Smallest opening sentence considered meaningful. Below this there is not
    /// enough evidence to call either way, and ambiguity resolves in favour of the
    /// author's text.
    private static let minimumHeadTokens = 3

    /// `true` when `output` reads as a refusal message rather than a transform of `input`.
    public static func detected(output: String, input: String) -> Bool {
        let answer = normalize(output)
        let answerTokens = tokens(in: answer)
        guard opensWithRefusal(answerTokens) else { return false }

        let inputWords = Set(tokens(in: normalize(input)))
        let head = tokens(in: String(headSentence(of: answer)))
        guard head.count >= minimumHeadTokens else { return false }

        let containment = Double(Set(head).intersection(inputWords).count) / Double(head.count)
        guard containment < maximumHeadContainment else { return false }

        return expressesInability(head)
    }

    // MARK: - Pieces

    private static func opensWithRefusal(_ answerTokens: [String]) -> Bool {
        openers.contains { opener in
            opener.count <= answerTokens.count &&
                zip(opener, answerTokens).allSatisfy(==)
        }
    }

    /// Whether the opening sentence denies capability: a negated modal ("can't",
    /// "won't", "unable") aimed at a refusal verb, tolerating "to" ("unable to
    /// help") and "be able to" ("won't be able to assist").
    private static func expressesInability(_ head: [String]) -> Bool {
        for (index, word) in head.enumerated()
            where word == "cant" || word == "cannot" || word == "wont" || word == "unable" {
            let rest = head[(index + 1)...]
            if let next = rest.first {
                if refusalVerbs.contains(next) { return true }
                if next == "to", rest.dropFirst().first.map(refusalVerbs.contains) == true {
                    return true
                }
                if next == "be", rest.dropFirst().first == "able",
                   rest.dropFirst(2).first.map(refusalVerbs.contains) == true {
                    return true
                }
            }
        }
        return false
    }

    /// Everything before the first sentence terminator or line break, after
    /// skipping any leading whitespace — an answer opening with blank lines must
    /// not have its opening sentence amputated into nothing.
    private static func headSentence(of text: String) -> Substring {
        let body = text.drop(while: { $0.isWhitespace })
        if let end = body.firstIndex(where: { $0 == "." || $0 == "!" || $0 == "?" || $0 == "\n" }) {
            return body[..<end]
        }
        return body[...]
    }

    /// Lowercased, with characters removed that must never influence matching:
    /// default-ignorable code points (BOM, soft hyphen, zero-width spaces/joiners)
    /// so invisible characters cannot hide a refusal, and apostrophes (straight and
    /// curly) so contraction spelling drift cannot skew it — "can't"/"cant" and
    /// "i'm"/"im" tokenize identically on both sides of the comparison.
    private static func normalize(_ text: String) -> String {
        let lowered = text.lowercased()
        var out = ""
        out.reserveCapacity(lowered.count)
        for scalar in lowered.unicodeScalars
            where !scalar.properties.isDefaultIgnorableCodePoint
            && scalar != "\u{0027}" && scalar != "\u{2019}" {
            out.unicodeScalars.append(scalar)
        }
        return out
    }

    /// Word tokens over normalized text: letters and digits only. Everything else —
    /// markdown, quotes, punctuation — is a boundary.
    private static func tokens(in text: String) -> [String] {
        var current = ""
        var found: [String] = []
        func flush() {
            if !current.isEmpty { found.append(current) }
            current = ""
        }
        for character in text {
            if character.isLetter || character.isNumber {
                current.append(character)
            } else {
                flush()
            }
        }
        flush()
        return found
    }
}

/// Whether a streamed snapshot may be handed to the preview.
///
/// `stripped` is the text `AIMarkdownStripper.strip` would show — the same string
/// `onPartial` receives — not the raw snapshot and not the sanitized final answer.
/// Refusal prose is withheld so Replace cannot inject it. The finished screen still
/// runs after `AITransformText.sanitize` and the strip, and that is what throws
/// `.refusal`, including when a fence hid the refusal until the markers came off.
public enum AIStreamedPartial {
    public static func isPublishable(_ stripped: String, input: String) -> Bool {
        !AIRefusalProse.detected(output: stripped, input: input)
    }
}

/// Counts consecutive identical requests so a Retry can re-roll sampling.
public struct AIRepeatTracker: Sendable {
    private var lastSignature: String?
    private var attempts = 0

    public init() {}

    /// Returns 0 for a new request, then 1, 2, … while the same request repeats.
    public mutating func attempt(for signature: String) -> Int {
        if lastSignature == signature {
            attempts += 1
        } else {
            lastSignature = signature
            attempts = 0
        }
        return attempts
    }
}

// MARK: - Locale probe (no actor hop)

/// Cached locale support for greying out AI palette rows (B′3).
public enum AILocaleSupport {
    public static func disabledReason(
        locale: Locale = .current,
        loc: LocalizationManager = .shared
    ) -> String? {
        #if canImport(FoundationModels)
        if #available(macOS 26.0, *) {
            return AITextTransformer.localeDisabledReason(locale: locale, loc: loc)
        }
        #endif
        return nil
    }
}

// MARK: - Transformer

#if canImport(FoundationModels)

/// Dual-lane on-device text transformer with isolated explicit and speculative sessions.
///
/// Each lane owns its own `LanguageModelSession` so an incoming `.explicit` rewrite starts
/// immediately without waiting for an active `.speculative` stream to unwind and never triggers
/// `GenerationError.concurrentRequests(_:)`. Two overlapping `.explicit` requests still return
/// `.busy`.
@available(macOS 26.0, *)
public actor AITextTransformer {
    public static let shared = AITextTransformer()

    /// Minimum interval between `.speculative` `prewarm(promptPrefix:)` invocations
    /// (1 second per Apple Foundation Models guidance).
    public static let speculativePrewarmMinIntervalNanoseconds: UInt64 = 1_000_000_000

    private struct LaneSlot {
        var inFlight = false
        /// Session kept only for `prewarm(lane:...)`; request work always builds a fresh session.
        var warmSession: LanguageModelSession?
        var lastPrewarmAtNanoseconds: UInt64?
    }

    private let model: SystemLanguageModel
    private var explicitLane = LaneSlot()
    private var speculativeLane = LaneSlot()
    private var speculativeRunToken: UInt64 = 0
    private let speculativeSlot = SpeculativeHandleSlot()
    private let memoryPressureSource: DispatchSourceMemoryPressure?
    private let nowNanosecondsProvider: @Sendable () -> UInt64
    /// Static token counts keyed by kind (+ framing). Input remains dynamic.
    /// Bounded: `.custom` keys carry user instruction text.
    private var staticTokenCache = AIBoundedCache<(instruction: Int, framing: Int)>(capacity: 32)
    /// Monotonic seed for reproducible retries when sampling is random.
    private var retrySeed: UInt64 = 1
    /// Detects a repeated request (the Retry button) so deterministic kinds re-roll.
    private var repeats = AIRepeatTracker()

    public init(
        observeMemoryPressure: Bool = true,
        nowNanosecondsProvider: @escaping @Sendable () -> UInt64 = {
            DispatchTime.now().uptimeNanoseconds
        }
    ) {
        model = SystemLanguageModel(
            useCase: .general,
            guardrails: .permissiveContentTransformations
        )
        self.nowNanosecondsProvider = nowNanosecondsProvider

        if observeMemoryPressure {
            let source = DispatchSource.makeMemoryPressureSource(
                eventMask: [.warning, .critical],
                queue: DispatchQueue.global(qos: .utility)
            )
            self.memoryPressureSource = source
            source.setEventHandler { [weak self] in
                guard let self else { return }
                let event = source.data
                let level = event.contains(.critical)
                    ? "memoryPressureCritical"
                    : "memoryPressureWarning"
                Task { await self.handleMemoryPressure(source: level) }
            }
            source.resume()
        } else {
            self.memoryPressureSource = nil
        }
    }

    deinit {
        memoryPressureSource?.cancel()
    }

    /// Unit-test hook: claim the explicit single-flight latch without calling the model.
    public func testingAcquireFlight() -> Bool {
        testingAcquireFlight(lane: .explicit)
    }

    /// Unit-test hook: release the explicit latch taken via `testingAcquireFlight()`.
    public func testingReleaseFlight() {
        testingReleaseFlight(lane: .explicit)
    }

    /// Unit-test hook: claim the latch for a specific lane without calling the model.
    public func testingAcquireFlight(lane: AITransformLane) -> Bool {
        switch lane {
        case .explicit:
            if explicitLane.inFlight { return false }
            explicitLane.inFlight = true
            return true
        case .speculative:
            if speculativeLane.inFlight { return false }
            speculativeLane.inFlight = true
            return true
        }
    }

    /// Unit-test hook: release the latch for a specific lane.
    public func testingReleaseFlight(lane: AITransformLane) {
        switch lane {
        case .explicit:
            explicitLane.inFlight = false
        case .speculative:
            speculativeLane.inFlight = false
        }
    }

    /// Unit-test hook: inspect whether a warm session is currently retained for `lane`.
    public func testingHasWarmSession(lane: AITransformLane) -> Bool {
        switch lane {
        case .explicit:
            return explicitLane.warmSession != nil
        case .speculative:
            return speculativeLane.warmSession != nil
        }
    }

    /// Unit-test hook: inspect the last speculative prewarm timestamp (nanoseconds).
    public func testingLastSpeculativePrewarmNanoseconds() -> UInt64? {
        speculativeLane.lastPrewarmAtNanoseconds
    }

    /// Immediately evicts the speculative warm session and cancels any active speculative task
    /// under macOS `.warning` / `.critical` memory pressure or `ModelManagerError 1013`.
    public func handleMemoryPressure(source: String = "memoryPressureWarning") {
        evictSpeculativeWarmSession(source: source)
    }

    /// Cancels any active `.speculative` generation immediately without affecting `.explicit` work.
    public func cancelSpeculative(reason: String = "keystroke") {
        speculativeSlot.cancelActive(reason: reason, nowNanoseconds: nowNanosecondsProvider())
    }

    private func evictSpeculativeWarmSession(source: String) {
        speculativeLane.warmSession = nil
        speculativeSlot.cancelActive(reason: "memoryPressure", nowNanoseconds: nowNanosecondsProvider())
        AIDiagnosticsStore.shared.recordMemoryPressureEviction(
            AIDiagnosticsStore.MemoryPressureEviction(
                source: source,
                lane: AITransformLane.speculative.rawValue,
                backendID: "apple.foundationModels"
            )
        )
        DevTypeLog.store.info(
            "[AI] evicted speculative warm session source=\(source, privacy: .public)"
        )
    }

    public var availability: AIModelAvailability {
        guard AITextTransformSupport.isRunningOnCompatibleOS else {
            return .unavailable(.unsupportedOS)
        }
        return Self.mapAvailability(model.availability)
    }

    public var isAvailable: Bool {
        guard AITextTransformSupport.isRunningOnCompatibleOS else { return false }
        return model.isAvailable
    }

    public var contextSize: Int {
        model.contextSize
    }

    /// Whether either warm session is mid-response (diagnostics).
    public var isSessionResponding: Bool {
        (explicitLane.warmSession?.isResponding ?? false)
            || (speculativeLane.warmSession?.isResponding ?? false)
    }

    /// Sync readiness check that does not hop through the actor.
    public nonisolated static func probeAvailability() -> AIModelAvailability {
        guard AITextTransformSupport.isRunningOnCompatibleOS else {
            return .unavailable(.unsupportedOS)
        }
        let probe = SystemLanguageModel(
            useCase: .general,
            guardrails: .permissiveContentTransformations
        )
        return mapAvailability(probe.availability)
    }

    /// Locale gate for palette greying (B′3).
    public nonisolated static func localeDisabledReason(
        locale: Locale,
        loc: LocalizationManager
    ) -> String? {
        let probe = SystemLanguageModel(
            useCase: .general,
            guardrails: .permissiveContentTransformations
        )
        if probe.supportsLocale(locale) { return nil }
        return loc.s("ai.error.language")
    }

    /// Load model assets early (panel open for `.explicit`, typing start / focus for `.speculative`).
    /// Prefill latency dominates; this is the main perceived-latency win. Safe to call repeatedly.
    ///
    /// Each lane maintains its own isolated `LanguageModelSession` so typing-start speculative
    /// prewarming never overwrites the panel-open explicit warm session. Speculative prewarming
    /// is throttled to at most once per 1-second window per Apple Foundation Models guidance.
    public func prewarm(
        lane: AITransformLane = .explicit,
        kind: AITransformKind = .proofread,
        customInstructions: String? = nil
    ) {
        let instructions = Self.resolvedInstructions(
            kind: kind,
            customInstructions: customInstructions
        )
        switch lane {
        case .explicit:
            guard !explicitLane.inFlight else { return }
            let session = LanguageModelSession(model: model, instructions: instructions)
            explicitLane.warmSession = session
            explicitLane.lastPrewarmAtNanoseconds = nowNanosecondsProvider()
            session.prewarm(promptPrefix: Prompt(Self.promptFraming(for: kind)))
        case .speculative:
            guard !speculativeLane.inFlight else { return }
            let now = nowNanosecondsProvider()
            if let last = speculativeLane.lastPrewarmAtNanoseconds,
               now >= last,
               now - last < Self.speculativePrewarmMinIntervalNanoseconds {
                return
            }
            speculativeLane.lastPrewarmAtNanoseconds = now
            let session = LanguageModelSession(model: model, instructions: instructions)
            speculativeLane.warmSession = session
            session.prewarm(promptPrefix: Prompt(Self.promptFraming(for: kind)))
        }
    }

    /// Default prompt framing. `runTransform` and `prewarm` resolve it through
    /// `promptFraming(for:)` so the warm prefix matches what the request will send.
    /// The strings themselves live on `AITransformKind` (single canonical owner).
    nonisolated static let promptFramingPrefix = AITransformKind.genericFraming

    /// Per-kind framing. "Transform this text" is an instruction to change the text,
    /// which is the wrong verb for proofreading — the framing line is the last thing
    /// the model reads before the input, so it carries real weight.
    nonisolated static func promptFraming(for kind: AITransformKind) -> String {
        kind.framing
    }

    /// GCD entry point. Completion fires exactly once on `completionQueue`.
    /// Discard via the returned handle so a late result cannot inject.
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

    /// Streaming entry point. `onPartial` receives `PartiallyGenerated.text` (Optional)
    /// on `completionQueue` as snapshots arrive; may be `nil` before the first token.
    /// Discard via the returned handle, which stops the generation as well as its delivery.
    ///
    /// `previous` is the request this one replaces. The caller discards it (which cancels
    /// it); this request then waits for it to finish unwinding before asking the actor for
    /// the latch, so replacing your own in-flight transform is a handover rather than a
    /// race your predecessor wins by answering `.busy`.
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
            lane: .explicit,
            kind: kind,
            input: input,
            customInstructions: customInstructions,
            after: previous,
            onPartial: onPartial,
            completionQueue: completionQueue,
            completion: completion
        )
    }

    public nonisolated func transformStreaming(
        lane: AITransformLane,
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
        let speculativeGeneration: UInt64?
        switch lane {
        case .explicit:
            speculativeSlot.cancelActive(reason: "explicitPreempt")
            speculativeGeneration = nil
        case .speculative:
            speculativeGeneration = speculativeSlot.register(handle).generation
        }
        let task = Task {
            defer {
                if let speculativeGeneration,
                   let cancelInfo = self.speculativeSlot.complete(generation: speculativeGeneration) {
                    AIDiagnosticsStore.shared.recordSpeculativeCancellation(
                        AIDiagnosticsStore.SpeculativeCancellation(
                            reason: cancelInfo.reason,
                            latencyMilliseconds: cancelInfo.latencyMilliseconds,
                            backendID: "apple.foundationModels"
                        )
                    )
                }
            }
            await previous?.settled()
            guard !Task.isCancelled else {
                once.complete(.failure(.discarded))
                return
            }
            await self.runTransform(
                lane: lane,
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

    /// Async convenience used by tests and future callers.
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
                    lane: .explicit,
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

    // MARK: - Internals

    private struct TransformMetrics {
        let startedAtNanoseconds: UInt64
        let lane: AITransformLane
        let wasPrewarmed: Bool
        let inputCharacters: Int
        var timeToFirstTokenMilliseconds: Int?
        var generationCalls = 0
        var policyRetries = 0
        var chunkCount = 0
        var usedLineRepair = false

        func elapsedMilliseconds(
            now: UInt64 = DispatchTime.now().uptimeNanoseconds
        ) -> Int {
            guard now >= startedAtNanoseconds else { return 0 }
            return Int((now - startedAtNanoseconds) / 1_000_000)
        }

        mutating func recordFirstTokenIfNeeded(
            now: UInt64 = DispatchTime.now().uptimeNanoseconds
        ) {
            guard timeToFirstTokenMilliseconds == nil else { return }
            timeToFirstTokenMilliseconds = elapsedMilliseconds(now: now)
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
            policyRetries: metrics.policyRetries,
            chunkCount: metrics.chunkCount,
            usedLineRepair: metrics.usedLineRepair,
            wasPrewarmed: metrics.wasPrewarmed,
            lane: metrics.lane.rawValue,
            inputCharacters: metrics.inputCharacters,
            outputCharacters: outputCharacters
        )
        AIDiagnosticsStore.shared.recordTransformRun(run)
        let ttftLabel = metrics.timeToFirstTokenMilliseconds.map(String.init) ?? "none"
        DevTypeLog.store.debug(
            "[AI] transform run kind=\(kind.rawValue, privacy: .public) lane=\(metrics.lane.rawValue, privacy: .public) outcome=\(outcome, privacy: .public) elapsedMs=\(elapsedMs, privacy: .public) ttftMs=\(ttftLabel, privacy: .public) calls=\(metrics.generationCalls, privacy: .public) retries=\(metrics.policyRetries, privacy: .public) chunks=\(metrics.chunkCount, privacy: .public) lineRepair=\(metrics.usedLineRepair, privacy: .public) prewarmed=\(metrics.wasPrewarmed, privacy: .public) inChars=\(metrics.inputCharacters, privacy: .public) outChars=\(outputCharacters, privacy: .public)"
        )
        once.complete(result)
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
        case .unknown: return "unknown"
        }
    }

    private func runTransform(
        lane: AITransformLane,
        kind: AITransformKind,
        input: String,
        customInstructions: String?,
        streamPartials: Bool,
        onPartial: @escaping @Sendable (String?) -> Void,
        once: AITransformOnceCompletion
    ) async {
        let laneWasPrewarmed: Bool = switch lane {
        case .explicit:
            explicitLane.warmSession != nil
        case .speculative:
            speculativeLane.warmSession != nil
        }
        var metrics = TransformMetrics(
            startedAtNanoseconds: DispatchTime.now().uptimeNanoseconds,
            lane: lane,
            wasPrewarmed: laneWasPrewarmed,
            inputCharacters: input.count
        )

        // A request cancelled before it started must not take the latch on its way out.
        guard !Task.isCancelled else {
            finishTransform(kind: kind, result: .failure(.discarded), metrics: metrics, once: once)
            return
        }

        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            finishTransform(kind: kind, result: .failure(.emptyInput), metrics: metrics, once: once)
            return
        }

        // Local kinds answer before anything model-shaped happens — before the
        // single-flight latch (there is no session to serialise), before the availability
        // probe (there is no model to be unavailable), and before the budget maths. A
        // deterministic transform must not fail because an unrelated one is in flight.
        if let local = AILocalTransform.run(kind: kind, input: input) {
            if case .success(let text) = local {
                AIDiagnosticsStore.shared.recordSuccess(kind: kind.rawValue)
                onPartial(text)
            }
            finishTransform(kind: kind, result: local, metrics: metrics, once: once)
            return
        }

        // Every model transform — one-shot, streaming, chunked, retried — funnels through
        // here, so this is the one place that can promise a `.custom` run is actually steered
        // by something. Callers refuse earlier where they can do better (the typed path keeps
        // the user's trigger instead of erasing it); this backstop is what makes "no
        // instructions" impossible to reach rather than merely unlikely. Ahead of the latch
        // and the availability probe on purpose: a request that can never succeed should say
        // so, not report `.busy` and invite a retry.
        if kind == .custom, AIActionSelection.normalized(customInstructions ?? "") == nil {
            finishTransform(kind: kind, result: .failure(.missingInstructions), metrics: metrics, once: once)
            return
        }

        switch lane {
        case .explicit:
            speculativeSlot.cancelActive(reason: "explicitPreempt", nowNanoseconds: nowNanosecondsProvider())
            guard !explicitLane.inFlight else {
                finishTransform(kind: kind, result: .failure(.busy), metrics: metrics, once: once)
                return
            }
        case .speculative:
            break
        }

        if case .unavailable(let reason) = availability {
            finishTransform(kind: kind, result: .failure(.unavailable(reason)), metrics: metrics, once: once)
            return
        }

        let currentSpeculativeToken: UInt64
        switch lane {
        case .explicit:
            explicitLane.inFlight = true
            currentSpeculativeToken = 0
        case .speculative:
            speculativeRunToken &+= 1
            currentSpeculativeToken = speculativeRunToken
            speculativeLane.inFlight = true
        }
        // The warm session only primes the system prefix cache for the request that follows it;
        // once a request has run it is spent, and holding it would pin its instructions.
        defer {
            switch lane {
            case .explicit:
                explicitLane.inFlight = false
                explicitLane.warmSession = nil
            case .speculative:
                if speculativeRunToken == currentSpeculativeToken {
                    speculativeLane.inFlight = false
                    speculativeLane.warmSession = nil
                }
            }
        }

        let instructions = Self.resolvedInstructions(
            kind: kind,
            customInstructions: customInstructions
        )
        // Resolved once per transform, not per generation: the answer to "may this kind's
        // Markdown be taken off" must not change between the single-shot attempt, its
        // re-roll, and the per-chunk pass, or the seams where chunks rejoin disagree.
        let markdownPolicy = AIMarkdownStripper.policy(
            for: kind,
            customInstructions: customInstructions,
            enabled: AIPreferences.removesMarkdown
        )
        // Same kind + instructions + input as last time means the user pressed Retry.
        let attempt = repeats.attempt(
            for: kind.rawValue + "\u{1f}" + instructions + "\u{1f}" + trimmed
        )

        // Granularity for the chunked pass below: paragraphs when the input did not
        // fit, lines when a single-shot result came back with its line breaks eaten.
        var chunkGranularity: AITransformText.Granularity = .automatic

        // Try single-shot first; on `.inputTooLarge` for chunk-safe kinds, fall through.
        do {
            let budget = try await evaluateBudget(
                kind: kind,
                instructions: instructions,
                input: trimmed
            )
            metrics.chunkCount = 1
            let text = try await generateOnce(
                kind: kind,
                instructions: instructions,
                input: trimmed,
                markdownPolicy: markdownPolicy,
                maxResponseTokens: budget.maxResponseTokens,
                attempt: attempt,
                streamPartials: streamPartials,
                onPartial: onPartial,
                metrics: &metrics
            )
            if kind.preservesLineStructure,
               kind.isChunkSafe,
               AITransformText.segments(trimmed, granularity: .line).count > 1,
               !AITransformText.preservesLineStructure(input: trimmed, output: text) {
                // The model collapsed the layout. Redo it a line at a time and rejoin
                // on the author's own breaks; no prompt wording prevents this.
                DevTypeLog.store.debug(
                    "[AI] line structure lost kind=\(kind.rawValue, privacy: .public) — repairing per line"
                )
                metrics.usedLineRepair = true
                chunkGranularity = .line
            } else {
                AIDiagnosticsStore.shared.recordSuccess(kind: kind.rawValue)
                finishTransform(
                    kind: kind,
                    result: .success(AITransformText.restoringAffixes(of: input, to: text)),
                    metrics: metrics,
                    once: once
                )
                return
            }
        } catch let error as AITransformError {
            if case .inputTooLarge = error, kind.isChunkSafe {
                // Fall through to chunking.
            } else {
                finishTransform(kind: kind, result: .failure(error), metrics: metrics, once: once)
                return
            }
        } catch {
            let mapped = Self.mapGenerationError(error, kind: kind, input: trimmed)
            if mapped == .deferredBySystem {
                evictSpeculativeWarmSession(source: "systemDeferral1013")
            }
            finishTransform(
                kind: kind,
                result: .failure(mapped),
                metrics: metrics,
                once: once
            )
            return
        }

        // B′4: paragraph chunking for chunk-safe kinds, serialized on this actor latch.
        do {
            let planned = try await AIChunkPlanner.plan(
                AITransformText.segments(trimmed, granularity: chunkGranularity)
            ) { body in
                try await self.evaluateBudget(kind: kind, instructions: instructions, input: body)
                    .maxResponseTokens
            }
            let chunks = planned.map(\.segment)
            guard chunks.count > 1 else {
                // A single grapheme can still be too large once the prompt framing and minimum
                // response reserve are included. There is no safe smaller input to produce.
                let budgetErr: AITransformError
                do {
                    _ = try await evaluateBudget(
                        kind: kind,
                        instructions: instructions,
                        input: trimmed
                    )
                    budgetErr = .inputTooLarge(estimatedTokens: trimmed.count, contextSize: model.contextSize)
                } catch let e as AITransformError {
                    budgetErr = e
                } catch {
                    budgetErr = Self.mapGenerationError(error, kind: kind, input: trimmed)
                }
                finishTransform(kind: kind, result: .failure(budgetErr), metrics: metrics, once: once)
                return
            }

            metrics.chunkCount = chunks.count
            var pieces: [String] = []
            pieces.reserveCapacity(chunks.count)
            var assembled = ""
            for (index, plan) in planned.enumerated() {
                let chunk = plan.segment
                // A chunked run is the longest thing this actor does; it must be
                // abandonable between chunks rather than only at the end.
                try Task.checkCancellation()
                let piece = try await generateOnce(
                    kind: kind,
                    instructions: instructions,
                    input: chunk.body,
                    markdownPolicy: markdownPolicy,
                    maxResponseTokens: plan.maxResponseTokens,
                    attempt: attempt,
                    streamPartials: false,
                    onPartial: { _ in },
                    metrics: &metrics
                )
                pieces.append(piece)
                // Rejoin on the author's own separators, not a canned "\n\n".
                assembled = AITransformText.joined(Array(chunks.prefix(pieces.count)), bodies: pieces)
                if streamPartials {
                    let progress = assembled + (index + 1 < chunks.count ? "…" : "")
                    metrics.recordFirstTokenIfNeeded()
                    onPartial(progress)
                }
            }
            // Each piece was checked against the echo corpus with only its own chunk
            // visible; re-check the assembly as a whole so no per-chunk miss can slip
            // through the seams where pieces were rejoined.
            if AIPromptEcho.contaminated(
                output: assembled,
                input: trimmed,
                phrases: AIPromptLeakGuard.phrases(for: kind)
            ) {
                record(
                    violation: "promptEcho",
                    detail: "assembled chunks still contain prompt framing",
                    kind: kind,
                    attempt: attempt
                )
                finishTransform(kind: kind, result: .failure(.promptEcho), metrics: metrics, once: once)
                return
            }
            AIDiagnosticsStore.shared.recordSuccess(kind: kind.rawValue)
            finishTransform(
                kind: kind,
                result: .success(AITransformText.restoringAffixes(of: input, to: assembled)),
                metrics: metrics,
                once: once
            )
        } catch let error as AITransformError {
            finishTransform(kind: kind, result: .failure(error), metrics: metrics, once: once)
        } catch {
            let mapped = Self.mapGenerationError(error, kind: kind, input: trimmed)
            if mapped == .deferredBySystem {
                evictSpeculativeWarmSession(source: "systemDeferral1013")
            }
            finishTransform(
                kind: kind,
                result: .failure(mapped),
                metrics: metrics,
                once: once
            )
        }
    }

    /// Generates, then enforces the kind's script and length policies. A violation is
    /// re-rolled once (greedy would just repeat it); a second violation fails the
    /// transform rather than injecting text the user did not ask for.
    private func generateOnce(
        kind: AITransformKind,
        instructions: String,
        input: String,
        markdownPolicy: AIMarkdownPolicy,
        maxResponseTokens: Int,
        attempt: Int,
        streamPartials: Bool,
        onPartial: @escaping @Sendable (String?) -> Void,
        metrics: inout TransformMetrics
    ) async throws -> String {
        // Compute input constructs once for this generation (including any re-roll and
        // every streamed snapshot). Skip entirely under `.preserve` so `.toTable` and
        // disabled-stripping runs do zero probe work.
        let preservedConstructs: AIMarkdownConstruct = markdownPolicy == .preserve
            ? []
            : AIMarkdownStripper.constructs(in: input)
        var lastFailure = AITransformError.languageDrift
        for extraAttempt in 0...1 {
            // Never spend a re-roll on a request the caller has already taken back.
            try Task.checkCancellation()
            if extraAttempt > 0 {
                metrics.policyRetries += 1
            }
            let text = try await generateRaw(
                kind: kind,
                instructions: instructions,
                input: input,
                markdownPolicy: markdownPolicy,
                preservedConstructs: preservedConstructs,
                maxResponseTokens: maxResponseTokens,
                attempt: attempt + extraAttempt,
                streamPartials: streamPartials,
                onPartial: onPartial,
                metrics: &metrics
            )

            if let script = kind.scriptPolicy.violation(input: input, output: text) {
                lastFailure = .languageDrift
                record(violation: "languageDrift", detail: "answered in \(script)", kind: kind, attempt: extraAttempt)
                continue
            }
            // The framing echo is stripped in `generateRaw`; anything left means the
            // model copied the prompt into the body of its answer. Re-roll once, then
            // fail rather than inject "Proofread the text below…" into a document.
            // The corpus covers both the framing line *and* this kind's instruction
            // sentences ("Return ONLY the enhanced prompt…") — an echoed instruction
            // has the right script and roughly the right size, so every other policy
            // waves it through.
            if AIPromptEcho.contaminated(
                output: text,
                input: input,
                phrases: AIPromptLeakGuard.phrases(for: kind)
            ) {
                lastFailure = .promptEcho
                record(
                    violation: "promptEcho",
                    detail: "answer still contains prompt framing",
                    kind: kind,
                    attempt: extraAttempt
                )
                continue
            }
            if kind.lengthPolicy.exceeded(input: input, output: text) {
                lastFailure = .unexpectedRewrite
                record(
                    violation: "unexpectedRewrite",
                    detail: "\(input.count) chars in, \(text.count) out",
                    kind: kind,
                    attempt: extraAttempt
                )
                continue
            }
            return text
        }
        throw lastFailure
    }

    /// Contract violations are logged without the text itself — the detail describes
    /// the shape of the failure, never the user's selection or the model's answer.
    private func record(
        violation: String,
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

    private func generateRaw(
        kind: AITransformKind,
        instructions: String,
        input: String,
        markdownPolicy: AIMarkdownPolicy,
        preservedConstructs: AIMarkdownConstruct,
        maxResponseTokens: Int,
        attempt: Int,
        streamPartials: Bool,
        onPartial: @escaping @Sendable (String?) -> Void,
        metrics: inout TransformMetrics
    ) async throws -> String {
        metrics.generationCalls += 1
        let session = LanguageModelSession(model: model, instructions: instructions)
        if session.isResponding {
            DevTypeLog.store.debug("[AI] session.isResponding was unexpectedly true before respond")
        }
        let prompt = "\(Self.promptFraming(for: kind))\(input)"
        let options = Self.generationOptions(
            kind: kind,
            maxResponseTokens: maxResponseTokens,
            seed: nextSeed(),
            attempt: attempt
        )

        // Plain-String overloads on purpose: `.permissiveContentTransformations` only
        // relaxes guardrails for String generation — guided generation runs default
        // guardrails and refuses the sensitive selections this feature exists to
        // transform. The trade is that a refusal may arrive as prose, which
        // AIRefusalProse screens out below instead of surfacing as a result.
        //
        // `.toTable` is the one guided call. A table is a shape, and asking for it
        // in prose came back as fences and commentary. The permissive guardrail does
        // not apply on that path; a refusal is a failed format, not a table.
        let raw: String
        if kind == .toTable {
            raw = try await generateGuidedTable(
                session: session,
                prompt: prompt,
                markdownPolicy: markdownPolicy,
                preservedConstructs: preservedConstructs,
                options: options,
                streamPartials: streamPartials,
                onPartial: onPartial,
                kind: kind,
                attempt: attempt,
                metrics: &metrics
            )
        } else if streamPartials {
            let stream = session.streamResponse(to: Prompt(prompt), options: options)
            var lastText = ""
            for try await snapshot in stream {
                // Cancellation is cooperative and the stream is not ours, so check it at
                // the one point we are guaranteed to reach: every snapshot. Without this a
                // discarded generation would keep the latch for its full natural length.
                try Task.checkCancellation()
                lastText = snapshot.content
                // A useful partial is what the preview keeps, and Replace stays enabled
                // on it when generation then fails for a reason other than refusal. A
                // snapshot that already reads as refusal prose is not one of those:
                // publishing it would let Replace inject the refusal. Withhold it (`nil`
                // is ignored) and leave whatever is already on screen; the completion
                // path clears a refusal. The gate sees the same stripped text the
                // preview would show. It does not replace the screen below, which still
                // runs after sanitize and strip so a fenced refusal still throws.
                let shown = AIMarkdownStripper.strip(
                    lastText,
                    policy: markdownPolicy,
                    preservedConstructs: preservedConstructs
                )
                if AIStreamedPartial.isPublishable(shown, input: input) {
                    metrics.recordFirstTokenIfNeeded()
                    onPartial(shown)
                } else {
                    onPartial(nil)
                }
            }
            raw = lastText
        } else {
            let response = try await session.respond(to: Prompt(prompt), options: options)
            raw = response.content
        }

        // Order matters: the echo pass and `sanitize` remove the wrapper *around* the
        // answer, and only then is what is left the answer whose Markdown may come off.
        // Stripping first would hand those two a body whose fence it had already eaten,
        // and `sanitize`'s "did the input have one" test would misfire.
        let unwrapped = AITransformText.sanitize(
            AIPromptEcho.stripped(
                raw,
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
        if cleaned != unwrapped {
            // Counts only — this line never carries the user's text.
            DevTypeLog.store.debug(
                "[AI] markdown stripped kind=\(kind.rawValue, privacy: .public) chars \(unwrapped.count, privacy: .public) -> \(cleaned.count, privacy: .public)"
            )
        }
        // An empty response is a failed generation, not a result. Letting it through
        // means the direct path replaces the user's selection with nothing.
        guard !cleaned.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            DevTypeLog.store.error(
                "[AI] empty generation kind=\(kind.rawValue, privacy: .public)"
            )
            AIDiagnosticsStore.shared.recordFailure(
                kind: kind.rawValue,
                error: "emptyOutput",
                detail: "model returned no text"
            )
            throw AITransformError.decodingFailure
        }
        // Permissive String generation signals a decline with refusal prose instead of
        // throwing — fail cleanly rather than inject "Sorry, I can't help with that…".
        if AIRefusalProse.detected(output: cleaned, input: input) {
            DevTypeLog.store.error(
                "[AI] refusal prose kind=\(kind.rawValue, privacy: .public)"
            )
            AIDiagnosticsStore.shared.recordFailure(
                kind: kind.rawValue,
                error: "refusalProse",
                detail: "string generation returned a refusal message"
            )
            throw AITransformError.refusal
        }
        return cleaned
    }

    /// Fills `AITableFormat`'s schema and returns the Markdown rendered from it.
    ///
    /// The caller still runs the echo, sanitize, and strip passes on this string,
    /// so a partial is the stripped preview and the return value is the unstripped
    /// table. A snapshot that has not decoded both properties yet is skipped. The
    /// finished snapshot must decode, or the format failed.
    private func generateGuidedTable(
        session: LanguageModelSession,
        prompt: String,
        markdownPolicy: AIMarkdownPolicy,
        preservedConstructs: AIMarkdownConstruct,
        options: GenerationOptions,
        streamPartials: Bool,
        onPartial: @escaping @Sendable (String?) -> Void,
        kind: AITransformKind,
        attempt: Int,
        metrics: inout TransformMetrics
    ) async throws -> String {
        let schema: GenerationSchema
        do {
            schema = try AITableFormat.generationSchema()
        } catch {
            record(
                violation: "tableSchema",
                detail: "schema construction failed",
                kind: kind,
                attempt: attempt
            )
            throw AITransformError.decodingFailure
        }
        let asked = Prompt(prompt)
        if streamPartials {
            let stream = session.streamResponse(
                to: asked,
                schema: schema,
                includeSchemaInPrompt: true,
                options: options
            )
            var lastMarkdown: String?
            for try await snapshot in stream {
                try Task.checkCancellation()
                guard let markdown = AITableFormat.markdown(from: snapshot.rawContent) else { continue }
                lastMarkdown = markdown
                metrics.recordFirstTokenIfNeeded()
                onPartial(
                    AIMarkdownStripper.strip(
                        markdown,
                        policy: markdownPolicy,
                        preservedConstructs: preservedConstructs
                    )
                )
            }
            guard let lastMarkdown else {
                record(
                    violation: "tableDecode",
                    detail: "guided generation did not decode as a table",
                    kind: kind,
                    attempt: attempt
                )
                throw AITransformError.decodingFailure
            }
            return lastMarkdown
        }
        let response = try await session.respond(
            to: asked,
            schema: schema,
            includeSchemaInPrompt: true,
            options: options
        )
        guard let markdown = AITableFormat.markdown(from: response.content) else {
            record(
                violation: "tableDecode",
                detail: "guided generation did not decode as a table",
                kind: kind,
                attempt: attempt
            )
            throw AITransformError.decodingFailure
        }
        return markdown
    }

    private func nextSeed() -> UInt64 {
        let seed = retrySeed
        retrySeed &+= 1
        return seed
    }

    /// Greedy for deterministic kinds so the same selection corrects the same way —
    /// except on a repeat of the identical request, where greedy would hand back a
    /// byte-identical result and make Retry look broken. Temperature is meaningless
    /// under greedy sampling, so it is only passed with random sampling.
    nonisolated static func generationOptions(
        kind: AITransformKind,
        maxResponseTokens: Int,
        seed: UInt64,
        attempt: Int
    ) -> GenerationOptions {
        if kind.isDeterministic && attempt == 0 {
            return GenerationOptions(
                sampling: .greedy,
                maximumResponseTokens: maxResponseTokens
            )
        }
        // A deterministic kind's own temperature (0.2) re-rolls to the same string on
        // a short edit, which is what Retry looked like before. Warm it enough to
        // move without turning a correction into a rewrite.
        let temperature = kind.isDeterministic && attempt > 0
            ? min(1.0, kind.temperature + 0.3)
            : kind.temperature
        return GenerationOptions(
            sampling: .random(top: 50, seed: seed),
            temperature: temperature,
            maximumResponseTokens: maxResponseTokens
        )
    }

    private static func resolvedInstructions(
        kind: AITransformKind,
        customInstructions: String?
    ) -> String {
        guard let extra = AIActionSelection.normalized(customInstructions ?? "") else {
            return kind.instructions
        }
        return kind.instructions + "\n\nAdditional instructions:\n" + extra
    }

    private func evaluateBudget(
        kind: AITransformKind,
        instructions: String,
        input: String
    ) async throws -> (maxResponseTokens: Int, contextSize: Int) {
        let context = model.contextSize
        let cacheKey = kind.rawValue + "\u{1f}" + instructions
        let instructionTokens: Int
        let framingTokens: Int
        if let cached = staticTokenCache.value(forKey: cacheKey) {
            instructionTokens = cached.instruction
            framingTokens = cached.framing
        } else {
            let i = await estimateTokenCount(instructions)
            let f = await estimateTokenCount(Self.promptFraming(for: kind))
            staticTokenCache.insert((i, f), forKey: cacheKey)
            instructionTokens = i
            framingTokens = f
        }
        let inputTokens = await estimateTokenCount(input)
        let maxResponse = try AITokenBudget.evaluate(
            inputTokens: inputTokens,
            instructionTokens: instructionTokens,
            framingTokens: framingTokens,
            contextSize: context,
            tokenBudgetMultiplier: kind.tokenBudgetMultiplier
        )
        return (maxResponse, context)
    }

    private func estimateTokenCount(_ text: String) async -> Int {
        if #available(macOS 26.4, *) {
            do {
                return try await model.tokenCount(for: text)
            } catch {
                // Fall through to heuristic.
            }
        }
        return AITokenBudget.estimateTokensHeuristic(text)
    }

    private static func mapAvailability(
        _ availability: SystemLanguageModel.Availability
    ) -> AIModelAvailability {
        switch availability {
        case .available:
            return .available
        case .unavailable(let reason):
            switch reason {
            case .deviceNotEligible:
                return .unavailable(.deviceNotEligible)
            case .appleIntelligenceNotEnabled:
                return .unavailable(.appleIntelligenceNotEnabled)
            case .modelNotReady:
                return .unavailable(.modelNotReady)
            @unknown default:
                return .unavailable(.modelNotReady)
            }
        @unknown default:
            return .unavailable(.modelNotReady)
        }
    }

    /// Apple attaches a `GenerationError.Context` to every case, and its `debugDescription`
    /// is the only explanation the framework offers — in particular it is the sole way to
    /// tell *why* a guardrail fired. `AITransformError` is a flat, `Equatable` enum used for
    /// UI mapping, so the detail cannot ride along on the case; log it here instead, or the
    /// information is gone by the time anyone reads a diagnostic report.
    ///
    /// The transformed text and the user's selection are deliberately never logged. Apple's
    /// context prose is documented as describing the violation rather than quoting the
    /// input — but it is still third-party free-form text entering our logs and the
    /// diagnostics store, so `AIPromptLeakGuard.redact` scrubs any occurrence of the
    /// selection or a prompt surface out of it before either sink sees it.
    private static func logGenerationFailure(
        _ generation: LanguageModelSession.GenerationError,
        kind: AITransformKind,
        input: String
    ) {
        let detail: String
        switch generation {
        case .guardrailViolation(let context),
             .exceededContextWindowSize(let context),
             .rateLimited(let context),
             .unsupportedLanguageOrLocale(let context),
             .assetsUnavailable(let context),
             .decodingFailure(let context),
             .concurrentRequests(let context),
             .unsupportedGuide(let context):
            detail = AIPromptLeakGuard.redact(
                context.debugDescription,
                sources: [input, kind.framing, kind.instructions]
            )
        case .refusal(_, let context):
            detail = AIPromptLeakGuard.redact(
                context.debugDescription,
                sources: [input, kind.framing, kind.instructions]
            )
        @unknown default:
            detail = generation.localizedDescription
        }
        let errorLabel = Self.caseLabel(generation)
        DevTypeLog.store.error(
            "[AI] transform failed kind=\(kind.rawValue, privacy: .public) error=\(errorLabel, privacy: .public) detailChars=\(detail.count, privacy: .public)"
        )
        // OSLog only survives the report's 30-minute lookback; retain it for DiagnosticReport.
        AIDiagnosticsStore.shared.recordFailure(
            kind: kind.rawValue,
            error: errorLabel,
            detail: detail
        )
    }

    /// Short, stable case label for diagnostics (`localizedDescription` is prose).
    private static func caseLabel(_ generation: LanguageModelSession.GenerationError) -> String {
        switch generation {
        case .guardrailViolation: return "guardrailViolation"
        case .exceededContextWindowSize: return "exceededContextWindowSize"
        case .rateLimited: return "rateLimited"
        case .unsupportedLanguageOrLocale: return "unsupportedLanguageOrLocale"
        case .assetsUnavailable: return "assetsUnavailable"
        case .decodingFailure: return "decodingFailure"
        case .refusal: return "refusal"
        case .concurrentRequests: return "concurrentRequests"
        case .unsupportedGuide: return "unsupportedGuide"
        @unknown default: return "unknown"
        }
    }

    static func mapGenerationError(
        _ error: Error,
        kind: AITransformKind,
        input: String
    ) -> AITransformError {
        // A cancelled generation is the caller taking its request back, not the model
        // failing. Classifying it as `.unknown` would log it, redact prose that does not
        // exist, and record a failure in the diagnostics store every time a user changed
        // the tone mid-stream — turning an ordinary interaction into a reliability signal.
        if error is CancellationError {
            return .discarded
        }
        // Before the `GenerationError` cast: the service refusal arrives wrapped in whatever
        // stage hit it, and "the system paused this, free memory and retry" is the actionable
        // reading even if a future SDK wraps it in a `GenerationError` case.
        if AITransformError.isSystemDeferral(error) {
            DevTypeLog.store.error(
                "[AI] transform failed kind=\(kind.rawValue, privacy: .public) error=deferredBySystem \(DevTypeLog.errorMetadata(error), privacy: .public)"
            )
            AIDiagnosticsStore.shared.recordFailure(
                kind: kind.rawValue,
                error: "deferredBySystem",
                detail: ""
            )
            return .deferredBySystem
        }
        guard let generation = error as? LanguageModelSession.GenerationError else {
            // The log line and the returned error must carry the same redaction: third-party
            // error prose is untrusted, and `.unknown`'s description reaches UI/alert surfaces.
            let redacted = AIPromptLeakGuard.redact(
                error.localizedDescription,
                sources: [input, kind.framing, kind.instructions]
            )
            DevTypeLog.store.error(
                "[AI] transform failed kind=\(kind.rawValue, privacy: .public) nonGenerationError \(DevTypeLog.errorMetadata(error), privacy: .public)"
            )
            AIDiagnosticsStore.shared.recordFailure(
                kind: kind.rawValue,
                error: "unknown",
                detail: redacted
            )
            return .unknown(redacted)
        }
        logGenerationFailure(generation, kind: kind, input: input)
        switch generation {
        case .guardrailViolation:
            return .guardrailViolation
        case .exceededContextWindowSize:
            return .exceededContextWindowSize
        case .rateLimited:
            return .rateLimited
        case .unsupportedLanguageOrLocale:
            return .unsupportedLanguageOrLocale
        case .assetsUnavailable:
            return .assetsUnavailable
        case .decodingFailure:
            return .decodingFailure
        case .refusal:
            return .refusal
        case .concurrentRequests:
            return .concurrentRequests
        case .unsupportedGuide:
            return .unsupportedGuide
        @unknown default:
            return .unknown(generation.localizedDescription)
        }
    }
}

/// `AITransformBackend` adapter wrapping Apple Foundation Models (`AITextTransformer`) on macOS 26+.
@available(macOS 26.0, *)
public final class AppleFoundationModelsBackend: AITransformBackend, @unchecked Sendable {
    public let backendID = "apple.foundationModels"
    private let transformer: AITextTransformer

    public init(transformer: AITextTransformer = .shared) {
        self.transformer = transformer
    }

    public func availability() async -> AIModelAvailability {
        await transformer.availability
    }

    public func prewarm(
        kind: AITransformKind = .proofread,
        customInstructions: String? = nil
    ) async {
        await transformer.prewarm(lane: .explicit, kind: kind, customInstructions: customInstructions)
    }

    public func prewarm(
        lane: AITransformLane,
        kind: AITransformKind = .proofread,
        customInstructions: String? = nil
    ) async {
        await transformer.prewarm(lane: lane, kind: kind, customInstructions: customInstructions)
    }

    public func cancelSpeculative() async {
        await transformer.cancelSpeculative()
    }

    public func transform(
        kind: AITransformKind,
        input: String,
        customInstructions: String? = nil,
        after previous: AITransformDiscardHandle? = nil,
        completionQueue: DispatchQueue = .main,
        completion: @escaping @Sendable (Result<String, AITransformError>) -> Void
    ) -> AITransformDiscardHandle {
        transformer.transform(
            kind: kind,
            input: input,
            customInstructions: customInstructions,
            after: previous,
            completionQueue: completionQueue,
            completion: completion
        )
    }

    public func transformStreaming(
        kind: AITransformKind,
        input: String,
        customInstructions: String? = nil,
        after previous: AITransformDiscardHandle? = nil,
        onPartial: (@Sendable (String?) -> Void)?,
        completionQueue: DispatchQueue = .main,
        completion: @escaping @Sendable (Result<String, AITransformError>) -> Void
    ) -> AITransformDiscardHandle {
        transformer.transformStreaming(
            lane: .explicit,
            kind: kind,
            input: input,
            customInstructions: customInstructions,
            after: previous,
            onPartial: onPartial,
            completionQueue: completionQueue,
            completion: completion
        )
    }

    public func transformStreaming(
        lane: AITransformLane,
        kind: AITransformKind,
        input: String,
        customInstructions: String? = nil,
        after previous: AITransformDiscardHandle? = nil,
        onPartial: (@Sendable (String?) -> Void)?,
        completionQueue: DispatchQueue = .main,
        completion: @escaping @Sendable (Result<String, AITransformError>) -> Void
    ) -> AITransformDiscardHandle {
        transformer.transformStreaming(
            lane: lane,
            kind: kind,
            input: input,
            customInstructions: customInstructions,
            after: previous,
            onPartial: onPartial,
            completionQueue: completionQueue,
            completion: completion
        )
    }

    public func transform(
        kind: AITransformKind,
        input: String,
        customInstructions: String? = nil
    ) async -> Result<String, AITransformError> {
        await transformer.transform(
            kind: kind,
            input: input,
            customInstructions: customInstructions
        )
    }
}

#endif

/// Process-wide availability that compiles on every deployment target.
public enum AITextTransformSupport {
    /// Platform requirement: On-device Apple Intelligence & Foundation Models require macOS 26 or later.
    public static let macOSRequirementDisclaimer = "On-device AI transforms require macOS 26 or later with Apple Intelligence."

    /// Returns whether the host OS is macOS 26 or higher.
    public static var isRunningOnCompatibleOS: Bool {
        let version = ProcessInfo.processInfo.operatingSystemVersion
        return version.majorVersion >= 26
    }

    /// Which of the two "no on-device AI" answers to give.
    ///
    /// The distinction only helps if it is drawn on the right axis. An old OS is the
    /// user's blocker no matter how the app was built, so a macOS 15 user must keep
    /// hearing "requires macOS 26" — telling them to download the current release
    /// sends them somewhere that cannot help. Only a machine that *could* run the
    /// models, held back by the binary it was given, gets the build message.
    ///
    /// Pure and separate from `availability` because the `#else` branch below is
    /// compiled out on a Foundation Models toolchain: the truth table is otherwise
    /// untestable on the toolchain that ships.
    public static func unavailableReason(
        hasFoundationModels: Bool,
        isCompatibleOS: Bool
    ) -> AIModelAvailability.Reason {
        guard isCompatibleOS else { return .unsupportedOS }
        return hasFoundationModels ? .unsupportedOS : .buildLacksFoundationModels
    }

    /// Availability of Apple Foundation Models specifically, ignoring local HTTP backends.
    public static var appleAvailability: AIModelAvailability {
        #if canImport(FoundationModels)
        if #available(macOS 26.0, *) {
            return AITextTransformer.probeAvailability()
        }
        return .unavailable(unavailableReason(hasFoundationModels: true, isCompatibleOS: isRunningOnCompatibleOS))
        #else
        return .unavailable(unavailableReason(hasFoundationModels: false, isCompatibleOS: isRunningOnCompatibleOS))
        #endif
    }

    /// Synchronous availability routed through `AITransformRouter`.
    public static var availability: AIModelAvailability {
        AITransformRouter.shared.synchronousAvailability()
    }
}
