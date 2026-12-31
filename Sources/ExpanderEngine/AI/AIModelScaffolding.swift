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
        ("[think]", "[/think]"),
        ("<|channel>", "<channel|>")
    ]

    /// Headers a template writes before the assistant's turn. Removed from the start only.
    private static let turnHeaders = [
        "<|begin_of_text|>", "<bos>",
        "<|start_header_id|>assistant<|end_header_id|>",
        "<|im_start|>assistant", "<|im_sep|>",
        "<start_of_turn>model", "<|turn>model",
        "<|assistant|>", "<|message|>", "[/INST]",
        "<｜begin▁of▁sentence｜>", "<｜Assistant｜>",
        "<|START_OF_TURN_TOKEN|>", "<|CHATBOT_TOKEN|>", "<|START_RESPONSE|>"
    ]

    /// Tokens that end a turn or open the next one. Whatever follows is another turn.
    private static let turnBoundaries = [
        "<|im_end|>", "<|im_start|>", "<|eot_id|>", "<|eom_id|>", "<|start_header_id|>",
        "<|end_of_text|>", "<|endoftext|>", "<|end|>", "<end_of_turn>", "<start_of_turn>",
        "<|turn>", "<turn|>", "<eos>", "<|user|>", "<|system|>", "<|observation|>",
        "<|start|>", "<|channel|>", "<|message|>", "<|return|>", "<|call|>",
        "<|assistant|>", "<|im_sep|>", "[INST]", "[/INST]",
        "<｜end▁of▁sentence｜>", "<｜User｜>",
        "<|END_OF_TURN_TOKEN|>", "<|END_RESPONSE|>"
    ]

    /// Tags a model wraps its whole answer in.
    private static let answerTags = [
        "answer", "final_answer", "output", "response", "result", "corrected_text"
    ]

    /// gpt-oss "harmony" writes reasoning and answer as separate channels.
    private static let harmonyChannel = "<|channel|>"
    private static let harmonyMessage = "<|message|>"
    /// What is left between the channels when a server drops the control tokens but keeps the
    /// channel and role names. No language has this word.
    private static let bareHarmonyAnswer = "assistantfinal"

    /// Headings `AITransformPipeline.resolvedInstructions` and `WritingStyleMemoryStore`
    /// write around per-request values. The values vary, so the whole line goes.
    static let promptSectionLabels = [
        "Local writing style preferences:", "Tone for this app:", "Preferred terms:"
    ]

    /// The answer without scaffolding. Empty when the model never got past its reasoning,
    /// which callers already treat as a failed generation.
    public static func stripped(_ text: String, input: String, kind: AITransformKind) -> String {
        // Models nest these in any order, so removing one may uncover another.
        var out = text
        var previousCount: Int
        repeat {
            previousCount = out.utf8.count
            out = harmonyAnswer(in: out, input: input)
            out = strippingTurnHeaders(out, input: input)
            out = strippingReasoning(out, input: input)
            out = cuttingAtTurnBoundary(out, input: input)
            if kind.mayComeWrapped { out = strippingAnswerTag(out, input: input) }
            // Without a style section in the prompt, such a line is the answer's own.
            if kind.acceptsStyleContext { out = strippingSectionLabels(out, input: input) }
            out = AILeadIn.stripped(out, input: input, kind: kind)
        } while out.utf8.count < previousCount
        return out
    }

    /// `stripped` for a snapshot that is still growing: also holds back a marker that has
    /// only half arrived, so "<thi" or "<|im_en" never flashes in the preview.
    static func strippedPartial(_ text: String, input: String, kind: AITransformKind) -> String {
        let out = stripped(text, input: input, kind: kind)
        let body = out.drop(while: \.isWhitespace)
        let leading = body.prefix(48).lowercased()
        if leading.isEmpty { return "" }
        if leading.hasPrefix("<") || leading.hasPrefix("[") {
            let openings = reasoningTags.map(\.open) + turnHeaders + [harmonyChannel]
                + (kind.mayComeWrapped ? answerTags.map { "<\($0)>" } : [])
            if openings.contains(where: { $0.lowercased().hasPrefix(leading) && !input.contains($0) }) {
                return ""
            }
        }
        // "analysisThe user wants": a word cannot continue with a capital, so this is a channel
        // name run into the reasoning. If it is not, the finished answer still shows it.
        if "analysis".hasPrefix(body.prefix(8)), body.dropFirst(8).first?.isUppercase != false,
           !input.contains("analysis") {
            return ""
        }
        if AILeadIn.mayBeArriving(in: out, input: input, kind: kind) { return "" }

        guard let start = out.lastIndex(where: { $0 == "<" || $0 == "[" }) else { return out }
        let tail = out[start...]
        var markers = turnBoundaries + turnHeaders + ["</s>"]
        if kind.mayComeWrapped { markers += answerTags.map { "</\($0)>" } }
        guard markers.contains(where: { $0.hasPrefix(tail) && !input.contains($0) }) else { return out }
        return String(out[..<start])
    }

    /// The final channel of a harmony reply, or nothing while only its reasoning has arrived.
    private static func harmonyAnswer(in text: String, input: String) -> String {
        if text.utf8.contains(0x3C), text.contains(harmonyChannel), !input.contains(harmonyChannel) {
            let answer = text.range(of: harmonyChannel + "final", options: .backwards)
            if let answer, let message = text[answer.upperBound...].range(of: harmonyMessage) {
                return String(text[message.upperBound...].drop(while: \.isWhitespace))
            }
            let body = text.drop(while: \.isWhitespace)
            if body.hasPrefix(harmonyChannel) || body.hasPrefix("<|start|>") { return "" }
        }
        if text.drop(while: \.isWhitespace).hasPrefix("analysis"),
           let marker = text.range(of: bareHarmonyAnswer, options: .backwards),
           !input.contains(bareHarmonyAnswer) {
            return String(text[marker.upperBound...].drop(while: \.isWhitespace))
        }
        return text
    }

    /// Unwraps an answer that is one tag from end to end, or whose closing tag has not come.
    private static func strippingAnswerTag(_ text: String, input: String) -> String {
        let body = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard body.hasPrefix("<") else { return text }
        for tag in answerTags {
            let open = "<\(tag)>", close = "</\(tag)>"
            // `<Result id="1">` in the selection makes the element the author's too.
            guard body.hasPrefix(open), input.range(of: "<\(tag)", options: .caseInsensitive) == nil,
                  input.range(of: "</\(tag)", options: .caseInsensitive) == nil else { continue }
            var inner = body.dropFirst(open.count)
            if inner.hasSuffix(close) { inner = inner.dropLast(close.count) }
            guard !inner.contains(close), !inner.contains(open) else { return text }
            return inner.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return text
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
        guard text.contains("<") || text.contains("[") else { return text }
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
        let text = strippingSentencePieceTokens(text, input: input)
        // One pass over the bytes: this runs on every streamed snapshot.
        for (start, byte) in zip(text.utf8.indices, text.utf8) where byte == 0x3C || byte == 0x5B {
            let rest = text[start...]
            if turnBoundaries.contains(where: { rest.hasPrefix($0) && !input.contains($0) }) {
                return String(text[..<start])
            }
        }
        return text
    }

    /// `<s>` and `</s>` are also strikethrough in HTML, so only an unpaired one is a token.
    private static func strippingSentencePieceTokens(_ text: String, input: String) -> String {
        guard text.utf8.contains(0x3C) else { return text }
        let opens = text.contains("<s>"), closes = text.contains("</s>")
        guard opens != closes, !input.contains("<s>"), !input.contains("</s>") else { return text }
        if closes, let end = text.range(of: "</s>") { return String(text[..<end.lowerBound]) }
        let body = text.drop(while: \.isWhitespace)
        return body.hasPrefix("<s>") ? String(body.dropFirst(3).drop(while: \.isWhitespace)) : text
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

private extension AITransformKind {
    /// Whether an `<output>…</output>` around the whole answer is taken for the model's wrapper.
    /// Code may be exactly that element, and a custom or enhanced prompt may ask for the tag.
    var mayComeWrapped: Bool {
        switch self {
        case .custom, .promptEnhance, .fixCode, .generateDocstring, .generateUnitTests, .toMarkdown:
            return false
        default:
            return true
        }
    }
}

/// Finds a line such as "Here is the corrected text:" above the answer.
///
/// That is also a line people write, so all of it must hold: the first line is nothing but the
/// announcement and its colon, in words that name this very transform; the answer follows on
/// the next line; and the selection neither opens with a line ending in a colon nor has the words.
enum AILeadIn {
    private static let maximumLength = 80

    static func stripped(_ text: String, input: String, kind: AITransformKind) -> String {
        let body = text.drop(while: \.isWhitespace)
        guard let end = body.prefix(maximumLength + 1).firstIndex(where: \.isNewline) else { return text }
        let line = body[..<end]
        guard isAnnouncement(line),
              let label = labels(for: kind).first(where: { opening(line).hasSuffix($0) }),
              announcements[kind]?.contains(opening(line)) == true,
              isAbsent(label, from: input, kind: kind) else { return text }
        let answer = body[end...].drop(while: \.isWhitespace)
        return answer.isEmpty ? text : String(answer)
    }

    /// Whether a growing answer may still turn out to open with such a line.
    static func mayBeArriving(in text: String, input: String, kind: AITransformKind) -> Bool {
        let body = text.drop(while: \.isWhitespace)
        let head = body.prefix(maximumLength + 1)
        let end = head.firstIndex(where: \.isNewline) ?? head.endIndex
        guard body[end...].allSatisfy(\.isWhitespace),
              labels(for: kind).contains(where: { isAbsent($0, from: input, kind: kind) }) else { return false }
        let line = opening(body[..<end])
        guard !line.isEmpty else { return body.allSatisfy { $0 == "*" || $0 == "_" } }
        if end < body.endIndex || body.last == ":" {
            return isAnnouncement(body[..<end]) && announcements[kind]?.contains(line) == true
        }
        return announcements[kind]?.contains { $0.hasPrefix(line) } == true
    }

    private static func opening(_ line: Substring) -> String {
        AIPromptEcho.normalized(String(line))
    }

    /// Ends in a colon, whatever emphasis the model put around it.
    private static func isAnnouncement(_ line: Substring) -> Bool {
        line.last { !$0.isWhitespace && $0 != "*" && $0 != "_" } == ":"
    }

    private static func isAbsent(_ label: String, from input: String, kind: AITransformKind) -> Bool {
        let first = input.drop(while: \.isWhitespace).prefix { !$0.isNewline }
        let marks: Set<Character> = [":", "：", "﹕"]
        switch kind {
        case .translate, .translateTelugu, .translateHindi:
            // The words cannot be compared across languages, so any colon there is a heading.
            return !first.contains(where: marks.contains)
        default:
            return first.last { !$0.isWhitespace && $0 != "*" && $0 != "_" }.map(marks.contains) != true
                && !AIPromptEcho.normalized(input).contains(label)
        }
    }

    private static let announcements: [AITransformKind: Set<String>] = {
        var found: [AITransformKind: Set<String>] = [:]
        for kind in AITransformKind.allCases {
            var lines = Set<String>()
            for label in labels(for: kind) {
                for start in ["", "here is ", "heres ", "here are ", "this is "] {
                    for article in ["", "the ", "your ", "a ", "an "] {
                        lines.insert(start + article + label)
                        guard !start.isEmpty else { continue }
                        for opener in ["sure ", "certainly ", "of course ", "okay ", "ok ", "absolutely "] {
                            lines.insert(opener + start + article + label)
                        }
                    }
                }
            }
            found[kind] = lines
        }
        return found
    }()

    /// What each transform calls its own answer. Bare nouns such as "text" are left out.
    private static func labels(for kind: AITransformKind) -> [String] {
        func versions(_ adjectives: [String]) -> [String] {
            adjectives.flatMap { ["\($0) text", "\($0) version", "\($0) version of the text", "\($0) version of your text"] }
        }
        switch kind {
        case .proofread: return versions(["corrected", "proofread", "edited", "fixed"])
        case .rewrite: return versions(["rewritten", "revised", "improved"])
        case .paraphrase: return versions(["paraphrased", "rewritten"])
        case .expand: return versions(["expanded"])
        case .condense: return versions(["condensed", "shortened", "shorter"])
        case .mergeRewrite: return versions(["merged", "combined"])
        case .formal: return versions(["formal", "professional", "rewritten", "revised"])
        case .friendly: return versions(["friendly", "friendlier", "rewritten", "revised"])
        case .bulletize: return ["bullet list", "bulleted list", "bullet point list", "concise bullet list"]
        case .translate: return versions(["translated"]) + ["translation", "english translation"]
        case .translateTelugu:
            return versions(["translated"]) + ["translation", "telugu translation", "romanized telugu translation"]
        case .translateHindi:
            return versions(["translated"]) + ["translation", "hindi translation", "romanized hindi translation"]
        case .toMarkdown: return versions(["formatted"]) + ["formatted markdown"]
        case .fixCode: return ["corrected code", "fixed code"]
        case .toJson: return ["json output", "formatted json", "valid json"]
        case .generateUnitTests: return ["unit tests"]
        case .sqlQuery: return ["sql query", "optimized sql query"]
        case .gitCommitMessage: return ["commit message", "git commit message", "conventional commit message"]
        case .explainCode, .explainRegex, .generateDocstring, .promptEnhance, .custom, .toTable, .removeMarkdown:
            return []
        }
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
        phrases = AIPromptEcho.unauthored(AIPromptLeakGuard.phrases(for: kind), input: input)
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
