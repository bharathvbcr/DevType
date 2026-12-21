import Foundation

/// Typed rejection reason when a proactive completion candidate fails validation or leak checks.
public enum ProactiveCompletionRejection: String, Error, Sendable, Equatable {
    case empty
    case promptLeak
    case repeatsPrefix
}

/// Dedicated predictive completion contract kept alongside `AITransformKind` so the 24 built-in
/// reactive transforms and `AIPromptLeakGuard`'s global corpus remain completely untouched.
public enum ProactiveCompletionContract {
    /// Maximum length in characters accepted for a proactive completion chip.
    public static let maximumCharacters = 160
    /// Maximum number of sentences allowed in a proactive completion chip.
    public static let maximumSentences = 2

    /// Deterministic system instructions for on-device predictive completion.
    public static let systemInstructions = """
    You are an inline predictive text completion engine. Continue the user's text naturally \
    from the exact cursor position. Output ONLY the continuation text to append — never repeat \
    the prefix, never add quotation marks, commentary, or explanations, and keep the continuation \
    brief (at most one or two short sentences).
    """

    /// Normalized phrases unique to the proactive completion prompt framing, checked alongside
    /// `AIPromptLeakGuard.injectionVerdict` so leaked instructions can never reach a target field.
    public static let promptLeakPhrases: [String] = [
        "inline predictive text completion engine",
        "continue the user's text naturally",
        "output only the continuation text",
        "never repeat the prefix",
        "grounding snippets",
        "recent phrases",
        "typing prefix"
    ].map(AIPromptEcho.normalized)

    /// Builds a bounded, structured prompt combining app metadata, local grounding hints,
    /// and the current typing prefix.
    public static func promptFraming(context: ProactiveCompletionContext) -> String {
        var sections: [String] = []

        var appMeta: [String] = []
        if let bundleID = context.bundleID, !bundleID.isEmpty {
            appMeta.append("app=\(bundleID)")
        }
        if let title = context.windowTitle, !title.isEmpty {
            appMeta.append("window=\(String(title.prefix(80)))")
        }
        if let url = context.browserURL, !url.isEmpty {
            appMeta.append("url=\(String(url.prefix(120)))")
        }
        if !appMeta.isEmpty {
            sections.append("Context: \(appMeta.joined(separator: " | "))")
        }

        if !context.snippetHints.isEmpty {
            let lines = context.snippetHints.map { hint in
                "- \(hint.trigger): \(hint.body)"
            }
            sections.append("Grounding snippets:\n\(lines.joined(separator: "\n"))")
        }

        if !context.repetitionHints.isEmpty {
            let lines = context.repetitionHints.map { "- \($0)" }
            sections.append("Recent phrases:\n\(lines.joined(separator: "\n"))")
        }

        sections.append("Typing prefix:\n\(context.effectivePrefix)")
        return sections.joined(separator: "\n\n")
    }

    /// Returns `true` only when `text` passes both `AIPromptLeakGuard.injectionVerdict`
    /// and proactive-completion-specific `AIPromptEcho` checks.
    public static func isCleanOfPromptLeak(_ text: String, exempting prefix: String = "") -> Bool {
        guard AIPromptLeakGuard.injectionVerdict(payload: text, exempting: prefix).isClean else {
            return false
        }
        return !AIPromptEcho.contaminated(
            output: text,
            input: prefix,
            phrases: promptLeakPhrases
        )
    }

    /// Normalizes a raw model continuation: strips wrapping quotes/newlines, trims any echoed
    /// prefix overlap, enforces sentence and character bounds, and rejects leaked prompts.
    public static func sanitizeAndValidate(
        _ raw: String,
        prefix: String
    ) -> Result<String, ProactiveCompletionRejection> {
        var cleaned = raw.trimmingCharacters(in: .newlines)
        cleaned = stripWrappingQuotesIfBalanced(cleaned)
        cleaned = stripPrefixOverlap(cleaned, prefix: prefix)

        guard !cleaned.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .failure(.empty)
        }

        if !isCleanOfPromptLeak(cleaned, exempting: prefix) {
            return .failure(.promptLeak)
        }

        let trimmedPrefix = prefix.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedCandidate = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedPrefix.isEmpty,
           trimmedCandidate.caseInsensitiveCompare(trimmedPrefix) == .orderedSame {
            return .failure(.repeatsPrefix)
        }

        let bounded = truncateToLimits(
            cleaned,
            maxSentences: maximumSentences,
            maxCharacters: maximumCharacters
        )
        guard !bounded.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .failure(.empty)
        }
        return .success(bounded)
    }

    /// Splits the next word chunk from a completion suggestion for `Option+Right` word-by-word
    /// acceptance. Leading whitespace and a single trailing space (when another word follows)
    /// are kept with the accepted chunk so sequential word accepts read naturally.
    public static func nextWordChunk(from suggestion: String) -> (accepted: String, remaining: String) {
        guard !suggestion.isEmpty else { return ("", "") }

        var index = suggestion.startIndex
        while index < suggestion.endIndex, suggestion[index].isWhitespace {
            index = suggestion.index(after: index)
        }
        while index < suggestion.endIndex, !suggestion[index].isWhitespace {
            index = suggestion.index(after: index)
        }
        if index < suggestion.endIndex, suggestion[index] == " " {
            index = suggestion.index(after: index)
        }

        let accepted = String(suggestion[..<index])
        let remaining = String(suggestion[index...])
        return (accepted, remaining)
    }

    // MARK: - Private helpers

    private static func stripWrappingQuotesIfBalanced(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 2 else { return text }
        if (trimmed.hasPrefix("\"") && trimmed.hasSuffix("\""))
            || (trimmed.hasPrefix("“") && trimmed.hasSuffix("”")) {
            return String(trimmed.dropFirst().dropLast())
        }
        return text
    }

    private static func stripPrefixOverlap(_ candidate: String, prefix: String) -> String {
        guard !prefix.isEmpty, !candidate.isEmpty else { return candidate }
        if candidate.hasPrefix(prefix) {
            return String(candidate.dropFirst(prefix.count))
        }
        // Check trailing suffix of `prefix` (up to 64 chars) matching leading prefix of `candidate`.
        let maxCheck = min(64, min(prefix.count, candidate.count))
        let prefixTail = String(prefix.suffix(maxCheck))
        for overlap in stride(from: maxCheck, through: 4, by: -1) {
            let suffixSlice = String(prefixTail.suffix(overlap))
            if candidate.hasPrefix(suffixSlice) {
                return String(candidate.dropFirst(overlap))
            }
        }
        return candidate
    }

    private static func truncateToLimits(
        _ text: String,
        maxSentences: Int,
        maxCharacters: Int
    ) -> String {
        var result = ""
        var sentenceCount = 0
        var index = text.startIndex
        while index < text.endIndex {
            let char = text[index]
            if result.count >= maxCharacters {
                break
            }
            result.append(char)
            if char == "." || char == "!" || char == "?" {
                let nextIndex = text.index(after: index)
                if nextIndex == text.endIndex || text[nextIndex].isWhitespace {
                    sentenceCount += 1
                    if sentenceCount >= maxSentences {
                        break
                    }
                }
            }
            index = text.index(after: index)
        }

        // If we truncated mid-word at `maxCharacters`, backtrack to the last whitespace boundary.
        if index < text.endIndex, result.count >= maxCharacters,
           !text[index].isWhitespace,
           let lastSpace = result.lastIndex(where: \.isWhitespace) {
            let backtracked = String(result[..<lastSpace])
            if !backtracked.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return backtracked
            }
        }
        return result
    }
}
