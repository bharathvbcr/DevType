import Foundation

public enum CorrectionValidator {

    /// Case-folded words with punctuation removed. Used to decide whether two transcripts
    /// say the same thing, independent of how they are punctuated.
    static func contentWords(_ text: String) -> [String] {
        text.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
    }

    private static let refusalMarkers = [
        "as an ai", "i am an ai", "an ai", "ai model", "language model", "i cannot", "i am unable", "unable to",
        "i'm sorry", "sorry,", "cannot fulfill", "cannot transcribe",
        "here is the", "here's the", "certainly!", "sure!", "corrected text:", "transcription:"
    ]

    /// Openings of chat-template and reasoning markup. One left after sanitising means the
    /// answer is unfinished reasoning or a second turn, not a transcript.
    private static let scaffoldingMarkers = ["<|", "<think>", "<thought>", "<reasoning>", "[think]"]

    public static func validate(
        candidate: CorrectionCandidate,
        raw: RawTranscript,
        policy: CorrectionPolicy,
        protectedSpans: [ProtectedSpan]
    ) -> ValidationOutcome {
        let candidateText = candidate.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawText = raw.text.trimmingCharacters(in: .whitespacesAndNewlines)

        // A length cap, omitted reason, or other non-stop finish is not a correction.
        // Checked before the empty-body and ratio rules so a truncated body is not
        // accepted just because the deletion ratio is still under the ceiling.
        if !candidate.modelStopIsComplete {
            return .fallbackToRaw(reason: .correctionUnsupportedEdit)
        }

        // 1. Non-empty check
        if candidateText.isEmpty {
            if rawText.isEmpty {
                return .accepted(metrics: [
                    "exactMatch": 1.0,
                    "latencyMs": candidate.latencyMs,
                    "totalChunks": Double(candidate.totalChunks),
                    "fallbackChunks": Double(candidate.fallbackChunks),
                    "degradedChunks": Double(candidate.degradedChunks)
                ])
            }
            return .fallbackToRaw(reason: .correctionRefusal)
        }

        // 2. Verbatim policy is enforced, not merely requested.
        //
        // The prompt asks a model for a verbatim result, but a model that rewrites anyway
        // must not be trusted — verbatim is the one mode where a "better" transcript is
        // exactly the wrong answer. Only whitespace may differ.
        if policy.tone == .exact {
            if Self.contentWords(candidateText) != Self.contentWords(rawText) {
                return .fallbackToRaw(reason: .correctionUnsupportedEdit)
            }
            return .accepted(metrics: [
                "exactMatch": 1.0,
                "latencyMs": candidate.latencyMs,
                "totalChunks": Double(candidate.totalChunks),
                "fallbackChunks": Double(candidate.fallbackChunks),
                "degradedChunks": Double(candidate.degradedChunks)
            ])
        }

        // 3. Refusal / AI preamble / Markdown fence check
        let lower = candidateText.lowercased()
        let rawLower = rawText.lowercased()
        var cachedRawWords: [String]?
        for marker in refusalMarkers {
            guard containsWordBounded(marker, in: lower) else { continue }
            if marker.hasSuffix(":") {
                if !containsWordBounded(marker, in: rawLower) {
                    return .fallbackToRaw(reason: .correctionRefusal)
                }
            } else {
                let rawWords = cachedRawWords ?? Self.contentWords(rawText)
                cachedRawWords = rawWords
                if !containsContiguousSequence(Self.contentWords(marker), in: rawWords) {
                    return .fallbackToRaw(reason: .correctionRefusal)
                }
            }
        }
        if candidateText.contains("```") || candidateText.hasPrefix("<think>") || candidateText.contains("</think>") {
            return .fallbackToRaw(reason: .correctionRefusal)
        }

        if scaffoldingMarkers.contains(where: { lower.contains($0) && !rawLower.contains($0) }) {
            return .fallbackToRaw(reason: .correctionRefusal)
        }
        // The model quoted its instructions instead of cleaning the transcript. A clause the
        // speaker dictated themselves never counts, even when a removed "um" was in the middle of it.
        let quotesPrompt = [rawText, DeterministicCorrector.removingHesitations(from: rawText)].allSatisfy {
            AIPromptEcho.contaminated(
                output: candidateText,
                input: $0,
                phrases: CorrectionPromptBuilder.echoPhrases
            )
        }
        if quotesPrompt {
            return .fallbackToRaw(reason: .correctionHallucination)
        }

        // 4. Protected Spans Invariant Check
        if policy.preserveProtectedSpans {
            for span in protectedSpans {
                let canonical = span.canonicalForm
                if !candidateText.localizedCaseInsensitiveContains(canonical) {
                    // Check if numeric formatting changed (e.g. "100 px" vs "100px" or "$ 50" vs "$50")
                    let strippedCanonical = canonical.filter { !$0.isWhitespace }
                    let strippedCandidate = candidateText.filter { !$0.isWhitespace }
                    if !strippedCandidate.localizedCaseInsensitiveContains(strippedCanonical) {
                        return .fallbackToRaw(reason: .correctionProtectedSpanAltered)
                    }
                }
            }
        }

        // 5. Token & Length Boundaries
        let rawTokens = rawText.split(whereSeparator: \.isWhitespace)
        let candidateTokens = candidateText.split(whereSeparator: \.isWhitespace)

        // Nothing was said, so every word of the candidate is the model's own.
        if rawTokens.isEmpty {
            return .fallbackToRaw(reason: .correctionHallucination)
        }

        // Fixed rules cannot reply, and a rewriting transform changes words by design and checks
        // its own output.
        let isCleanupModel = candidate.providerID != DeterministicCorrector.providerID
            && !AITransformCorrector.isTransformProvider(candidate.providerID)
        if isCleanupModel, repliesInsteadOfCleaning(candidateText, spoken: rawText) {
            return .fallbackToRaw(reason: .correctionHallucination)
        }

        let rawCount = Double(rawTokens.count)
        let candidateCount = Double(candidateTokens.count)

        var additionRatio = max(0.0, (candidateCount - rawCount) / rawCount)
        var deletionRatio = max(0.0, (rawCount - candidateCount) / rawCount)
        // Text without spaces is one token however long it is, so it is measured in characters.
        // Hesitations are a large share of a short sentence and are meant to go.
        let spokenLength = Double(contentLength(DeterministicCorrector.removingHesitations(from: rawText)))
        if isCleanupModel, usesUnspacedScript(rawText), spokenLength >= 8 {
            let length = Double(contentLength(candidateText))
            additionRatio = max(0, length / Double(contentLength(rawText)) - 1)
            deletionRatio = max(0, 1 - length / spokenLength)
        }

        if additionRatio > policy.maxAdditionRatio {
            return .fallbackToRaw(reason: .correctionHallucination)
        }
        if deletionRatio > policy.maxDeletionRatio {
            return .fallbackToRaw(reason: .correctionUnsupportedEdit)
        }

        // 5. Accepted with metrics
        let metrics: [String: Double] = [
            "rawTokens": rawCount,
            "candidateTokens": candidateCount,
            "additionRatio": additionRatio,
            "deletionRatio": deletionRatio,
            "latencyMs": candidate.latencyMs,
            "totalChunks": Double(candidate.totalChunks),
            "fallbackChunks": Double(candidate.fallbackChunks),
            "degradedChunks": Double(candidate.degradedChunks)
        ]

        return .accepted(metrics: metrics)
    }

    // MARK: - Replies

    private static let questionWords: Set<String> = [
        "what", "who", "whom", "whose", "when", "where", "why", "how", "which",
        "whats", "whos", "whens", "wheres", "whys", "hows"
    ]

    private static let yesNoOpenings: Set<String> = [
        "am", "is", "are", "was", "were", "do", "does", "did", "have", "has", "had",
        "can", "could", "will", "would", "should", "may"
    ]

    private static let answerOpenings: Set<String> = [
        "yes", "yeah", "yep", "no", "nope", "sure", "certainly", "absolutely"
    ]

    /// Whether the candidate answers the speech ("What is the capital of France" becoming "The
    /// capital of France is Paris") instead of punctuating it.
    ///
    /// A cleanup keeps the speaker's words, so new ones are the evidence. Three shapes count: most
    /// of the text is new, a question lost its question word and gained something else, or a
    /// yes/no question came back opening with a "yes" or "no" nobody said. A
    /// wrong hit costs the polish and never a word, because the raw transcript is delivered.
    static func repliesInsteadOfCleaning(_ candidate: String, spoken: String) -> Bool {
        // Kana may legitimately come back as kanji, which shares no characters with it.
        guard !usesUnspacedScript(spoken) else { return false }
        let spokenRun = spoken.lowercased().filter { $0.isLetter || $0.isNumber }
        let candidateRun = candidate.lowercased().filter { $0.isLetter || $0.isNumber }
        let words = AIPromptEcho.normalized(candidate).split(separator: " ")
        guard !words.isEmpty, !spokenRun.isEmpty else { return false }

        // Compared against the run of letters so a changed word break ("every one") is not new,
        // and digits are left out because a spoken number is written as one.
        let added = words.filter { word in
            !word.contains(where: \.isNumber) && !spokenRun.contains(word)
        }
        if added.count >= 3, added.count * 2 > words.count { return true }

        let spokenWords = AIPromptEcho.normalized(spoken).split(separator: " ").map(String.init)
        guard let opening = spokenWords.first else { return false }
        if yesNoOpenings.contains(opening), let answer = words.first.map(String.init),
           answerOpenings.contains(answer), !spokenWords.contains(answer) {
            return true
        }

        guard !added.isEmpty, !candidate.contains("?"),
              questionWords.contains(opening) else { return false }
        return !candidateRun.contains(opening)
    }

    private static func isAlphanumeric(_ character: Character) -> Bool {
        character.isLetter || character.isNumber
    }

    /// Returns `true` when `marker` appears in `text` without alphanumeric characters touching
    /// any alphanumeric leading or trailing edge of `marker`.
    private static func containsWordBounded(_ marker: String, in text: String) -> Bool {
        guard let firstChar = marker.first, let lastChar = marker.last else { return false }
        let checkLeading = isAlphanumeric(firstChar)
        let checkTrailing = isAlphanumeric(lastChar)

        var searchStart = text.startIndex
        while searchStart < text.endIndex,
              let range = text.range(of: marker, range: searchStart..<text.endIndex) {
            let leadingOK = !checkLeading
                || range.lowerBound == text.startIndex
                || !isAlphanumeric(text[text.index(before: range.lowerBound)])
            let trailingOK = !checkTrailing
                || range.upperBound == text.endIndex
                || !isAlphanumeric(text[range.upperBound])
            if leadingOK && trailingOK {
                return true
            }
            searchStart = text.index(after: range.lowerBound)
        }
        return false
    }

    private static func containsContiguousSequence(_ needle: [String], in haystack: [String]) -> Bool {
        guard !needle.isEmpty, needle.count <= haystack.count else { return false }
        let lastStart = haystack.count - needle.count
        for start in 0...lastStart where haystack[start..<(start + needle.count)].elementsEqual(needle) {
            return true
        }
        return false
    }

    private static func contentLength(_ text: String) -> Int {
        text.reduce(into: 0) { count, character in
            if character.isLetter || character.isNumber { count += 1 }
        }
    }

    /// Han and kana. Korean separates words with spaces.
    private static func usesUnspacedScript(_ text: String) -> Bool {
        text.unicodeScalars.contains { (0x3040...0x30FF).contains($0.value) || (0x4E00...0x9FFF).contains($0.value) }
    }
}
