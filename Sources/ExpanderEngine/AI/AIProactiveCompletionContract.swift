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
    brief (at most one or two short sentences). The text you receive is everything typed so far, \
    up to the cursor: do not transform, correct, or answer it.
    """

    /// Heads the metadata, snippet, and phrase section of the instructions.
    static let referenceHeading = "Background for this completion (reference only, never output any of it as is):"

    /// Normalized phrases unique to the proactive completion prompt framing, checked alongside
    /// `AIPromptLeakGuard.injectionVerdict` so leaked instructions can never reach a target field.
    public static let promptLeakPhrases: [String] = [
        "inline predictive text completion engine",
        "continue the user's text naturally",
        "output only the continuation text",
        "never repeat the prefix",
        "grounding snippets",
        "recent phrases",
        "the text you receive is everything typed so far",
        "background for this completion",
        "reference only, never output any of it"
    ].map(AIPromptEcho.normalized)

    /// The system instructions for one request: the contract plus app metadata and local
    /// grounding hints. The typed prefix is not part of them; it is the request's input, so a
    /// backend's echo checks compare against the user's own text and nothing else.
    public static func instructions(context: ProactiveCompletionContext) -> String {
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

        guard !sections.isEmpty else { return systemInstructions }
        return ([systemInstructions, referenceHeading] + sections).joined(separator: "\n\n")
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

    /// `sanitizeAndValidate(_:prefix:)`, preceded by a check for the request's own reference
    /// section, whose content the static phrase list cannot know.
    public static func sanitizeAndValidate(
        _ raw: String,
        context: ProactiveCompletionContext
    ) -> Result<String, ProactiveCompletionRejection> {
        guard !leaksReferenceSection(raw, context: context) else {
            return .failure(.promptLeak)
        }
        return sanitizeAndValidate(raw, prefix: context.effectivePrefix)
    }

    /// Normalizes a raw model continuation: strips wrapping quotes/newlines, trims any echoed
    /// prefix overlap, enforces sentence and character bounds, and rejects leaked prompts.
    ///
    /// The result starts with a space when one is needed to separate it from `prefix`.
    public static func sanitizeAndValidate(
        _ raw: String,
        prefix: String
    ) -> Result<String, ProactiveCompletionRejection> {
        let unquoted = stripWrappingQuotesIfBalanced(raw)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let remainder = strippingPrefixOverlap(unquoted, prefix: prefix)
        let continuation = remainder.trimmingCharacters(in: .whitespacesAndNewlines)

        guard !continuation.isEmpty else {
            return .failure(.empty)
        }

        if !isCleanOfPromptLeak(continuation, exempting: prefix) {
            return .failure(.promptLeak)
        }

        if repeatsPrefix(continuation, prefix: prefix) {
            return .failure(.repeatsPrefix)
        }

        let needsSpace: Bool
        if prefix.last?.isWhitespace ?? true {
            needsSpace = false
        } else if remainder.count < unquoted.count {
            // What followed the echoed text says whether the last word was finished.
            needsSpace = remainder.first?.isWhitespace ?? false
        } else {
            needsSpace = separatorIsMissing(between: prefix, and: continuation)
        }
        let cleaned = needsSpace ? " " + continuation : continuation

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

    /// Shortest echo of the end of the prefix that is cut from a candidate.
    private static let minimumOverlap = 4
    /// A run this long that already occurs in the prefix is a repeat, not a continuation.
    private static let minimumRepeat = 24

    /// Lowercased with whitespace runs collapsed, plus, per unit, the index after it in `text`.
    private static func comparisonForm(_ text: String) -> (units: [String], ends: [String.Index]) {
        var units: [String] = []
        var ends: [String.Index] = []
        for index in text.indices {
            let end = text.index(after: index)
            let unit = text[index].isWhitespace ? " " : text[index].lowercased()
            if unit == " ", units.last == " " {
                ends[ends.count - 1] = end
            } else {
                units.append(unit)
                ends.append(end)
            }
        }
        return (units, ends)
    }

    /// Cuts the longest run that both ends `prefix` and starts `candidate`, ignoring case and
    /// whitespace width. The prefix is compared without its trailing space, because backends trim
    /// theirs, so a separator the model wrote is still at the start of the remainder.
    private static func strippingPrefixOverlap(_ candidate: String, prefix: String) -> String {
        let typedText = prefix.trimmingCharacters(in: .whitespacesAndNewlines)
        let typed = comparisonForm(typedText).units
        let (units, ends) = comparisonForm(candidate)
        guard !typed.isEmpty, !units.isEmpty else { return candidate }
        let lastWordIsComplete = prefix.last?.isWhitespace ?? false

        for overlap in stride(from: min(typed.count, units.count), through: 1, by: -1) {
            let isWholePrefix = overlap == typed.count
            guard overlap >= minimumOverlap || isWholePrefix else { break }
            guard typed.suffix(overlap).elementsEqual(units.prefix(overlap)) else { continue }
            // A short match inside a word is coincidence ("that " before "thatched").
            if overlap < minimumRepeat {
                let startsMidWord = !isWholePrefix
                    && isSpacedWordUnit(typed[typed.count - overlap - 1])
                    && isSpacedWordUnit(units[0])
                let endsMidWord = overlap < units.count
                    && isSpacedWordUnit(units[overlap - 1])
                    && isSpacedWordUnit(units[overlap])
                // "Hel" before "Hello" finishes the word; "We" before "went" starts another.
                let finishesTypedWord = isWholePrefix && overlap >= 3 && candidate.hasPrefix(typedText)
                let isTooShort = overlap < minimumOverlap && !finishesTypedWord
                if startsMidWord || (endsMidWord && (lastWordIsComplete || isTooShort)) {
                    continue
                }
            }
            return String(candidate[ends[overlap - 1]...])
        }
        return candidate
    }

    private static func repeatsPrefix(_ continuation: String, prefix: String) -> Bool {
        let typed = comparisonForm(prefix.trimmingCharacters(in: .whitespacesAndNewlines)).units.joined()
        let units = comparisonForm(continuation).units
        if units.joined() == typed { return true }
        return units.count >= minimumRepeat && typed.contains(units.prefix(minimumRepeat).joined())
    }

    /// Whether a word would weld onto the end of `prefix`. The model never sees the prefix's
    /// trailing whitespace, so a missing leading space in its answer carries no information.
    private static func separatorIsMissing(between prefix: String, and continuation: String) -> Bool {
        guard let last = prefix.last, let first = continuation.first, isSpacedWordCharacter(first) else {
            return false
        }
        // "at 5:" + "30" and "3." + "14" are one number.
        if ".:".contains(last), first.isNumber, prefix.dropLast().last?.isNumber == true { return false }
        if isSpacedWordCharacter(last) || ".,!?;:)]}”’…%".contains(last) { return true }
        // A straight quote closes only when it follows text.
        if last == "\"" || last == "'" {
            return prefix.dropLast().last.map { !$0.isWhitespace } ?? false
        }
        return false
    }

    private static func isSpacedWordUnit(_ unit: String) -> Bool {
        unit.first.map(isSpacedWordCharacter) ?? false
    }

    /// A letter or digit of a script that puts spaces between words.
    private static func isSpacedWordCharacter(_ character: Character) -> Bool {
        guard character.isLetter || character.isNumber, let scalar = character.unicodeScalars.first else {
            return false
        }
        switch scalar.value {
        case 0x0E00...0x0EFF, 0x1000...0x109F, 0x1780...0x17FF: // Thai, Lao, Burmese, Khmer
            return false
        default:
            return AIScriptFamily.family(of: scalar) != .cjk
        }
    }

    /// Whether `raw` quotes the reference section of its own instructions.
    ///
    /// A snippet body, a recent phrase, or a window title on its own is allowed: suggesting them
    /// is what the section is for. Only the section's rendering, and identifiers nobody types,
    /// count as leaks.
    private static func leaksReferenceSection(_ raw: String, context: ProactiveCompletionContext) -> Bool {
        let output = comparisonForm(raw.trimmingCharacters(in: .whitespacesAndNewlines)).units.joined()
        let typed = comparisonForm(context.effectivePrefix).units.joined()

        var markers: [String] = []
        if let bundleID = context.bundleID, !bundleID.isEmpty {
            markers.append("app=\(bundleID)")
            if bundleID.contains(".") { markers.append(bundleID) }
        }
        if let title = context.windowTitle, !title.isEmpty {
            markers.append("window=\(title.prefix(12))")
        }
        if let url = context.browserURL, !url.isEmpty {
            markers.append("url=\(url.prefix(12))")
            markers.append(String(url.prefix(120)))
        }
        for hint in context.snippetHints where !hint.trigger.isEmpty && !hint.body.isEmpty {
            markers.append("\(hint.trigger): \(hint.body.prefix(12))")
        }

        return markers.contains { marker in
            let needle = comparisonForm(marker).units.joined()
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return output.contains(needle) && !typed.contains(needle)
        }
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
