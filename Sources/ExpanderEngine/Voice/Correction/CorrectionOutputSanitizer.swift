import Foundation

/// Strips the wrapper a language model puts around its answer, leaving the transcript.
///
/// Replaces two near-identical implementations (`TranscriptionValidationGate.stripArtifacts`
/// and `LocalLLMCleanupClient.sanitizeOutput`) that had drifted apart — one ran the
/// reasoning-tag pass twice by calling the other, and each knew a different set of
/// preambles. This is now the only one, and every model-backed corrector runs it.
///
/// Sanitising before validation matters: `CorrectionValidator` rejects a candidate that
/// still carries a fence or a preamble, which costs the user the whole correction. Most of
/// those rejections are recoverable — the transcript is right there behind the wrapper.
/// What must stay rejected is a model that *answered* the transcript instead of cleaning
/// it, and that is a judgement the validator makes on the sanitised text.
public enum CorrectionOutputSanitizer {

    /// Reasoning blocks emitted by models that think out loud (DeepSeek R1, Qwen, …).
    private static let reasoningPatterns = [
        "<think>[\\s\\S]*?</think>",
        "<thought>[\\s\\S]*?</thought>",
        "\\[think\\][\\s\\S]*?\\[/think\\]",
        "<reasoning>[\\s\\S]*?</reasoning>"
    ]

    /// Labels a model prepends when it narrates instead of answering. Longest first, so
    /// "Here is the cleaned text:" is matched before "Transcript:".
    private static let preambles = [
        "Here is the cleaned transcript:",
        "Here's the cleaned transcript:",
        "Here is the cleaned text:",
        "Here's the cleaned text:",
        "Sure! Here is the transcript:",
        "Cleaned transcript:",
        "Cleaned:",
        "Transcript:",
        "Output:",
        "Result:",
        "CLEAN:",
        "Clean:"
    ]

    /// The next labels of the prompt (`CorrectionPromptBuilder.userPrompt`), which a model
    /// that runs past its answer writes after it.
    private static let trailingLabels = ["cleaned:", "transcript:"]

    /// Turn openers a chat template puts before the answer.
    private static let assistantHeaders = [
        "<|im_start|>assistant",
        "<|start_header_id|>assistant<|end_header_id|>",
        "<|assistant|>",
        "<start_of_turn>model"
    ]

    /// Tokens that end the answer. Whatever follows one is another turn.
    private static let endOfTurnTokens = [
        "<|im_end|>", "<|eot_id|>", "<|end_of_text|>", "<|endoftext|>", "<|end|>",
        "<end_of_turn>", "</s>"
    ]

    /// - Parameters:
    ///   - text: the model's answer.
    ///   - original: the raw transcript it was asked to clean. Markup, chat tokens and labels
    ///     the speaker's own text already carried are left alone.
    ///   - markdown: how much Markdown may be taken off. Dictation is spoken, so a
    ///     heading or a bold marker in the result came from the model, not the speaker —
    ///     but the caller still owns the decision, because the user can turn the whole
    ///     behaviour off in Preferences.
    public static func sanitize(
        _ text: String,
        original: String = "",
        markdown: AIMarkdownPolicy = .strip
    ) -> String {
        // Unwrap, then take the Markdown off once, then unwrap again.
        //
        // Once, not inside the loop: the Markdown pass is idempotent everywhere except
        // over a fence it has already opened, where a second pass would read the code it
        // freed as prose and strip the underscores out of it. Running it between two
        // fixed-point unwrap passes still gets the case that motivated putting it in the
        // loop — a model answering `**Cleaned:** "hello"`, whose label the preamble pass
        // cannot see until the asterisks are gone — without ever running it twice.
        var result = unwrapping(text.trimmingCharacters(in: .whitespacesAndNewlines), original: original)
        result = AIMarkdownStripper.strip(result, policy: markdown, original: original)
        return unwrapping(result, original: original)
    }

    /// The wrapper passes, iterated to a fixed point.
    ///
    /// Wrappers nest — a model will answer `Result: ```…``` ` or `"Cleaned: …"` — and one
    /// pass in a fixed order only unwraps the outermost layer. Iterating makes the result
    /// independent of the order the model happened to stack them in, and makes this step
    /// idempotent, which matters because the correctors and the validator both run over
    /// this text.
    ///
    /// Bounded so a pathological input cannot spin: five layers is far more than any real
    /// model emits, and text that is still wrapped after that is left as-is for the
    /// validator to reject.
    private static func unwrapping(_ text: String, original: String) -> String {
        var result = text.trimmingCharacters(in: .whitespacesAndNewlines)

        for _ in 0..<5 {
            let before = result

            for pattern in reasoningPatterns {
                result = result.replacingOccurrences(of: pattern, with: "", options: .regularExpression)
            }
            result = result.trimmingCharacters(in: .whitespacesAndNewlines)
            result = strippingChatTokens(result, original: original)
            result = strippingFence(result)
            result = strippingPreamble(result, original: original)
            result = strippingTrailingLabel(result, original: original)
            result = strippingWrappingQuotes(result, original: original)
            result = result.trimmingCharacters(in: .whitespacesAndNewlines)

            if result == before { break }
        }

        return result
    }

    // MARK: - Steps

    /// Removes a leading assistant header, then cuts at the first end-of-turn token. In that
    /// order, because a template can put both in front of the answer.
    private static func strippingChatTokens(_ text: String, original: String) -> String {
        var result = text
        for header in assistantHeaders where result.hasPrefix(header) && !original.contains(header) {
            result = String(result.dropFirst(header.count))
        }
        let cut = endOfTurnTokens
            .filter { !original.contains($0) }
            .compactMap { result.range(of: $0)?.lowerBound }
            .min()
        if let cut { result = String(result[..<cut]) }
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Removes a prompt label left after the answer. Only where a new line or sentence starts,
    /// so "Here is the transcript:" keeps its last word.
    private static func strippingTrailingLabel(_ text: String, original: String) -> String {
        let spoken = original
            .trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ".,!?…")))
            .lowercased()
        for label in trailingLabels where text.lowercased().hasSuffix(label) {
            // A heading the speaker dictated, written or spoken ("transcript colon"), is content.
            guard !spoken.hasSuffix(label), !spoken.hasSuffix(label.dropLast() + " colon") else { continue }
            let body = text.dropLast(label.count)
            guard let last = body.last(where: { $0 != " " }), last.isNewline || ".!?…".contains(last) else { continue }
            return body.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return text
    }

    /// Removes a surrounding ``` fence, with or without a language tag.
    private static func strippingFence(_ text: String) -> String {
        var result = text
        guard result.hasPrefix("```") else { return result }

        if let firstNewline = result.firstIndex(of: "\n") {
            result = String(result[result.index(after: firstNewline)...])
        } else {
            result = String(result.dropFirst(3))
        }

        if let closing = result.range(of: "```", options: .backwards) {
            result = String(result[..<closing.lowerBound])
        }
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Removes one leading label, case-insensitively.
    private static func strippingPreamble(_ text: String, original: String) -> String {
        for preamble in preambles where text.lowercased().hasPrefix(preamble.lowercased()) {
            let body = String(text.dropFirst(preamble.count))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            // "Result colon shipped" is a heading the speaker dictated. It is the model's label
            // only when the speaker's own opening words follow it.
            let label = words(preamble), spoken = words(original), answer = words(body)
            let opening = " " + spoken.prefix(label.count + 1).joined(separator: " ") + " "
            guard spoken.starts(with: label), !answer.starts(with: label),
                  !(" " + answer.joined(separator: " ") + " ").contains(opening) else { return body }
            return text
        }
        return text
    }

    private static func words(_ text: String) -> [Substring] {
        AIPromptEcho.normalized(text).split(separator: " ")
    }

    /// Removes quotes wrapping the whole answer — but only when they wrap it. A transcript
    /// that legitimately opens and closes with quoted speech keeps them.
    private static func strippingWrappingQuotes(_ text: String, original: String) -> String {
        guard text.count >= 2 else { return text }

        let pairs: [(Character, Character)] = [("\"", "\""), ("'", "'"), ("“", "”"), ("‘", "’")]
        // Quotes the recognizer wrote, or the speaker spoke ("open quote hello close quote").
        let spoken = original.trimmingCharacters(in: .whitespacesAndNewlines)
        if let opening = spoken.first, pairs.contains(where: { $0.0 == opening }) { return text }
        // "Quote the release notes" is an ordinary verb, so a bare "quote" needs its closing word.
        let said = words(spoken)
        if said.starts(with: ["open", "quote"]) { return text }
        if said.first == "quote", said.dropFirst().contains("unquote") || said.dropFirst().last == "quote" {
            return text
        }

        guard let first = text.first, let last = text.last,
              pairs.contains(where: { $0.0 == first && $0.1 == last }) else { return text }

        let inner = String(text.dropFirst().dropLast())
        // If the interior still contains the same quote, the outer pair was part of the
        // sentence rather than a wrapper.
        guard !inner.contains(first) else { return text }
        return inner
    }
}
