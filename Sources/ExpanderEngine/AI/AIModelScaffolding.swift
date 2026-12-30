import Foundation

/// Removes text a model emits *around* its answer that was never part of the answer:
/// reasoning blocks, chat-template control tokens, and the headings DevType itself puts
/// around per-request prompt sections.
///
/// None of this is the user's text, and none of it is caught by `AIPromptEcho` (which knows
/// static prompt sentences) or by the script and length policies (reasoning is ordinary
/// prose in the user's own language). Left alone it is typed into the document.
///
/// Every rule yields to the author: a marker the selection already contains is content.
public enum AIModelScaffolding {
    private static let reasoningTags: [(open: String, close: String)] = [
        ("<think>", "</think>"),
        ("<thinking>", "</thinking>"),
        ("<thought>", "</thought>"),
        ("<reasoning>", "</reasoning>"),
        ("[think]", "[/think]")
    ]

    /// Headers a template writes before the assistant's turn. Removed from the start only.
    private static let turnHeaders = [
        "<|start_header_id|>assistant<|end_header_id|>",
        "<|im_start|>assistant",
        "<start_of_turn>model"
    ]

    /// Tokens that end a turn or open the next one. Whatever follows is another turn.
    private static let turnBoundaries = [
        "<|im_end|>", "<|im_start|>", "<|eot_id|>", "<|eom_id|>", "<|start_header_id|>",
        "<|end_of_text|>", "<|endoftext|>", "<|end|>", "<end_of_turn>", "<start_of_turn>"
    ]

    /// Headings `AITransformPipeline.resolvedInstructions` and `WritingStyleMemoryStore`
    /// write around per-request values. The values vary, so the whole line goes.
    static let promptSectionLabels = [
        "Local writing style preferences:", "Tone for this app:", "Preferred terms:"
    ]

    /// The answer without scaffolding. Empty when the model never got past its reasoning,
    /// which callers already treat as a failed generation.
    public static func stripped(_ text: String, input: String, kind: AITransformKind) -> String {
        // A turn header can precede a reasoning block or follow one, so removing either may
        // uncover the other.
        var out = text
        var previousCount: Int
        repeat {
            previousCount = out.utf8.count
            out = strippingTurnHeaders(out, input: input)
            out = strippingReasoning(out, input: input)
        } while out.utf8.count < previousCount
        out = cuttingAtTurnBoundary(out, input: input)
        // Without a style section in the prompt, a line that looks like one is the answer's own.
        return kind.acceptsStyleContext ? strippingSectionLabels(out, input: input) : out
    }

    /// `stripped` for a snapshot that is still growing: also holds back a marker that has
    /// only half arrived, so "<thi" or "<|im_en" never flashes in the preview.
    static func strippedPartial(_ text: String, input: String, kind: AITransformKind) -> String {
        let out = stripped(text, input: input, kind: kind)
        let leading = out.drop(while: \.isWhitespace).prefix(12).lowercased()
        if leading.isEmpty { return "" }
        if leading.count < 12, reasoningTags.contains(where: { $0.open.hasPrefix(leading) }),
           !input.lowercased().contains(leading) {
            return ""
        }
        guard let start = out.lastIndex(of: "<") else { return out }
        let tail = out[start...]
        guard tail.count >= 2, tail.hasPrefix("<|") || tail.hasPrefix("<s") || tail.hasPrefix("<e"),
              (turnBoundaries + turnHeaders).contains(where: { $0.hasPrefix(tail) && !input.contains($0) }) else {
            return out
        }
        return String(out[..<start])
    }

    private static func strippingReasoning(_ text: String, input: String) -> String {
        guard text.contains("<") || text.contains("[") else { return text }
        let active = reasoningTags.filter {
            input.range(of: $0.open, options: .caseInsensitive) == nil
                && input.range(of: $0.close, options: .caseInsensitive) == nil
        }
        var out = text
        var removed = true
        while removed {
            removed = false
            let body = out.drop(while: \.isWhitespace)
            for tag in active {
                guard body.range(of: tag.open, options: [.caseInsensitive, .anchored]) != nil else { continue }
                guard let close = body.range(of: tag.close, options: .caseInsensitive) else { return "" }
                out = String(body[close.upperBound...].drop(while: \.isWhitespace))
                removed = true
                break
            }
        }
        // Some templates open the block in the prompt, so only its close reaches the reply.
        for tag in active {
            guard let close = out.range(of: tag.close, options: .caseInsensitive),
                  out.range(of: tag.open, options: .caseInsensitive) == nil else { continue }
            out = String(out[close.upperBound...].drop(while: \.isWhitespace))
        }
        return out
    }

    private static func strippingTurnHeaders(_ text: String, input: String) -> String {
        guard text.contains("<") else { return text }
        var out = text
        for header in turnHeaders where !input.contains(header) {
            let body = out.drop(while: \.isWhitespace)
            if body.hasPrefix(header) {
                out = String(body.dropFirst(header.count).drop(while: \.isWhitespace))
            }
        }
        return out
    }

    private static func cuttingAtTurnBoundary(_ text: String, input: String) -> String {
        guard text.contains("<") else { return text }
        var out = text
        for token in turnBoundaries where !input.contains(token) {
            if let range = out.range(of: token) {
                out = String(out[..<range.lowerBound])
            }
        }
        return out
    }

    private static func strippingSectionLabels(_ text: String, input: String) -> String {
        let active = promptSectionLabels.filter { text.contains($0) && !input.contains($0) }
        guard !active.isEmpty else { return text }
        return text
            .split(separator: "\n", omittingEmptySubsequences: false)
            .filter { line in
                let body = line.drop(while: \.isWhitespace)
                return !active.contains { body.hasPrefix($0) }
            }
            .joined(separator: "\n")
    }
}

/// Decides, snapshot by snapshot, what one streaming generation may show in the preview.
///
/// The finished answer goes through every policy, but the preview shows — and can hand to
/// Replace — text from before that. This applies the same policies to a growing snapshot, so
/// what the finished answer would be rejected for is never on screen in the first place.
///
/// A rejection is sticky: later text cannot make an echoed prompt or a wrong script right.
/// Only the newly arrived tail is scanned, so a long stream stays linear. One instance per
/// generation; `@unchecked Sendable` because the lock guards all mutable state.
final class AIStreamedPartialScreen: @unchecked Sendable {
    private let kind: AITransformKind
    private let input: String
    private let markdownPolicy: AIMarkdownPolicy
    private let preservedConstructs: AIMarkdownConstruct
    private let phrases: [String]
    /// Raw bytes re-scanned before the new text, so a phrase split across snapshots is seen.
    private let overlap: Int
    private let lock = UnfairLock()
    private var scannedBytes = 0
    private var rejected = false

    init(
        kind: AITransformKind,
        input: String,
        markdownPolicy: AIMarkdownPolicy,
        preservedConstructs: AIMarkdownConstruct
    ) {
        self.kind = kind
        self.input = input
        self.markdownPolicy = markdownPolicy
        self.preservedConstructs = preservedConstructs
        let normalizedInput = AIPromptEcho.normalized(input)
        phrases = AIPromptLeakGuard.phrases(for: kind).filter { !normalizedInput.contains($0) }
        // Doubled: the raw text carries punctuation and line breaks the phrase does not.
        overlap = 2 * (phrases.map(\.utf8.count).max() ?? 0) + 64
    }

    /// Text to show for this cumulative snapshot, or `nil` to leave the preview as it is.
    func publishable(_ cumulative: String) -> String? {
        lock.withLock {
            guard !rejected else { return nil }
            var body = AIModelScaffolding.strippedPartial(cumulative, input: input, kind: kind)
            // An echo arrives a sentence at a time, so the one just removed may uncover the next.
            var strippedEcho = false
            while let rest = phrases.lazy
                .compactMap({ AIPromptEcho.stripLeadingPhrase(body, phrase: $0) })
                .first {
                body = rest
                strippedEcho = true
            }
            guard !body.isEmpty else { return nil }

            // Still possibly the opening of an echoed prompt sentence: wait for more. Once one
            // sentence was echoed, the next is likely, so even a short opening waits.
            if body.utf8.count <= overlap {
                let opening = AIPromptEcho.normalized(body)
                if strippedEcho || opening.count >= AIPromptEcho.minimumPhraseLength,
                   phrases.contains(where: { $0.hasPrefix(opening) }) {
                    return nil
                }
            }

            let size = body.utf8.count
            let fresh = size - min(scannedBytes, size) + overlap
            let tail = fresh >= size ? body : String(body[body.utf8.index(body.endIndex, offsetBy: -fresh)...])
            scannedBytes = size
            if AIPromptEcho.contaminated(outputWords: AIPromptEcho.wordForm(tail), activePhrases: phrases)
                || kind.scriptPolicy.violation(input: input, output: tail) != nil
                || kind.lengthPolicy.exceeded(input: input, output: body) {
                rejected = true
                return nil
            }

            let shown = AIMarkdownStripper.strip(
                body,
                policy: markdownPolicy,
                preservedConstructs: preservedConstructs
            )
            return AIStreamedPartial.isPublishable(shown, input: input) ? shown : nil
        }
    }
}
