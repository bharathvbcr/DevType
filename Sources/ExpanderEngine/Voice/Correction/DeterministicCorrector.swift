import Foundation

public final class DeterministicCorrector: TranscriptCorrector, @unchecked Sendable {
    public static let providerID = "deterministic.local"
    public let descriptor: CorrectionProviderDescriptor

    /// Every pattern is compiled once. `correct` runs per final transcript, and compiling
    /// two dozen `NSRegularExpression`s each time was pure repeated work.
    private enum Rules {
        static func compile(_ pattern: String, _ options: NSRegularExpression.Options = []) -> NSRegularExpression? {
            try? NSRegularExpression(pattern: pattern, options: options)
        }

        /// Something must follow the marker to replace the retracted word. "Sorry" and "I mean"
        /// also open ordinary clauses ("I can't make it, sorry, I'm ill"), so they must not be
        /// followed by the start of a new clause.
        static let retraction = compile(
            #"\b[\w'-]+\s*(?:,|--|—)\s*(?:"#
                + #"(?:sorry|i mean)\s*(?:,|--|—)?\s*(?!(?:i|you|he|she|it|we|they|there|this|that|these|those|the|a|an"#
                + #"|but|for|about|my|your|our|can|could|please|to|if|what|when|how|why|not|no|so|is|was|because"#
                + #"|really|guys|everyone|all)\b)"#
                + #"|(?:no wait|scratch that|make that)\s*(?:,|--|—)?\s*"#
                + #")(?=\w)"#,
            .caseInsensitive
        )
        /// "uh-huh" is a word, and "10 mm" is a measurement.
        static let hesitation = compile(
            #"\b(?<!-)(?<!\d)(um|umm|uh|uhh|er|err|erm|ah|ahh|hmm|(?<!\d\s)mm|mhm)\b(?!-)[\s,]*"#
        )
        static let leading = compile(#"^(Um|Umm|Uh|Uhh|Er|Err|Erm|Ah|Ahh|Hmm|Mm|Mhm)\b(?!-)[\s,]*"#)
        /// 음 is also a syllable of ordinary words (음악, 다음), so the Korean forms count only
        /// when they stand alone.
        static let multilingual = compile(
            #"(?:(?<!\w)(?:음|으음|에엥)(?!\w)|えーと|えっと|うーん|あのー|あの〜)[\s、,]*"#
        )
        static let parenthetical = compile(
            #"\s*(?:,|--|—)\s*(?:you know|i mean|sort of|kind of)\s*(?:,|--|—)\s*"#,
            .caseInsensitive)

        static let spokenPunctuation: [(regex: NSRegularExpression, replacement: String)] = [
            (#"\s*\bperiod\b(?!\s+of\b(?!\s+(?:course|all)\b))"#, "."),
            (#"\s*\bcomma\b"#, ","),
            (#"\s*\bquestion mark\b"#, "?"),
            (#"\s*\bexclamation mark\b"#, "!"),
            (#"\s*\bcolon\b"#, ":"),
            (#"\s*\bsemicolon\b"#, ";"),
            (#"\s*\bnew line\b"#, "\n"),
            (#"\s*\bnew paragraph\b"#, "\n\n"),
            (#"\s*\bopen parenthesis\b"#, " ("),
            (#"\s*\bclose parenthesis\b"#, ") "),
            (#"\s*\bopen quote\b"#, " \""),
            (#"\s*\bclose quote\b"#, "\" ")
        ].compactMap { pattern, replacement in
            // No sentence ends on an article, so "add a comma" and "the period of notice" name
            // the thing rather than dictate the mark. A capital A is a name, as in "option A".
            let command = pattern.replacingOccurrences(of: #"\s*"#, with: #"\s*(?<!\b(?-i:a|an|the|An|The)\s{1,3})"#)
            return compile(command, .caseInsensitive).map { ($0, replacement) }
        }

        static let whitespace: [(regex: NSRegularExpression, replacement: String)] = [
            (#"[ \t]+"#, " "),
            (#"[ \t]+([.,!?:;])"#, "$1"),
            (#"\n[ \t]+"#, "\n"),
            (#"[ \t]+\n"#, "\n")
        ].compactMap { pattern, replacement in
            compile(pattern).map { ($0, replacement) }
        }

        struct CompiledDictionaryRule {
            let regex: NSRegularExpression
            let replacement: String
        }

        private static let dictionaryCacheLock = UnfairLock()
        private static let maxCachedDictionarySnapshots = 16
        private static var dictionaryRuleCache: [[String: String]: [CompiledDictionaryRule]] = [:]
        private static var dictionaryCacheOrder: [[String: String]] = []
        private static var dictionaryCompilationCount = 0

        static func compiledDictionaryRules(for replacements: [String: String]) -> [CompiledDictionaryRule] {
            if let cached = dictionaryCacheLock.withLock({ dictionaryRuleCache[replacements] }) {
                return cached
            }

            let sorted = replacements
                .filter { !$0.key.isEmpty }
                .sorted { lhs, rhs in
                    if lhs.key.count != rhs.key.count {
                        return lhs.key.count > rhs.key.count
                    }
                    return lhs.key < rhs.key
                }

            var compiled: [CompiledDictionaryRule] = []
            compiled.reserveCapacity(sorted.count)
            for (spoken, replacement) in sorted {
                let escaped = NSRegularExpression.escapedPattern(for: spoken)
                let pattern = #"(?<!\w)"# + escaped + #"(?!\w)"#
                guard let regex = compile(pattern, .caseInsensitive) else { continue }
                compiled.append(CompiledDictionaryRule(regex: regex, replacement: replacement))
            }

            return dictionaryCacheLock.withLock {
                if let existing = dictionaryRuleCache[replacements] {
                    return existing
                }
                dictionaryCompilationCount += compiled.count
                if dictionaryCacheOrder.count >= maxCachedDictionarySnapshots,
                   let evicted = dictionaryCacheOrder.first {
                    dictionaryCacheOrder.removeFirst()
                    dictionaryRuleCache.removeValue(forKey: evicted)
                }
                dictionaryRuleCache[replacements] = compiled
                dictionaryCacheOrder.append(replacements)
                return compiled
            }
        }

        static var dictionaryRegexCompilationCountForTesting: Int {
            dictionaryCacheLock.withLock { dictionaryCompilationCount }
        }

        static func clearDictionaryRegexCacheForTesting() {
            dictionaryCacheLock.withLock {
                dictionaryRuleCache.removeAll()
                dictionaryCacheOrder.removeAll()
                dictionaryCompilationCount = 0
            }
        }
    }

    static var dictionaryRegexCompilationCountForTesting: Int {
        Rules.dictionaryRegexCompilationCountForTesting
    }

    static func clearDictionaryRegexCacheForTesting() {
        Rules.clearDictionaryRegexCacheForTesting()
    }

    private static func replace(_ regex: NSRegularExpression?, in text: String, with template: String) -> String {
        guard let regex else { return text }
        return regex.stringByReplacingMatches(
            in: text, options: [],
            range: NSRange(location: 0, length: (text as NSString).length),
            withTemplate: template
        )
    }

    /// `text` without hesitation sounds ("um", "uh", "えーと").
    ///
    /// Korean 그 ("that"), 저 ("I"/"that") and 어 are all real words in normal use, and
    /// Japanese あの without the prolonged mark means "that" — stripping any of them
    /// unconditionally destroys sentences the same way stripping "like" does in
    /// English. Only forms that cannot be ordinary words are listed.
    static func removingHesitations(from text: String) -> String {
        let inline = replace(Rules.hesitation, in: text, with: "")
        // Sentence-initial hesitations are capitalised by the recognizer.
        return replace(Rules.multilingual, in: replace(Rules.leading, in: inline, with: ""), with: "")
    }

    public init() {
        self.descriptor = CorrectionProviderDescriptor(
            id: Self.providerID,
            displayName: "Deterministic Rules (Instant)",
            modelVersion: "rules-v1",
            privacyRoute: .onDeviceOnly,
            supportsStructuredOutput: false
        )
    }

    public func probe() async -> ProviderReadiness {
        let evidence = ProviderEvidence(
            providerID: descriptor.id,
            modelVersion: descriptor.modelVersion,
            probeTimestamp: Date(),
            capabilities: ["spokenPunctuation", "disfluencyRemoval", "selfCorrection", "zeroLatency"]
        )
        return .ready(evidence)
    }

    public func correct(_ request: CorrectionRequest) async throws -> CorrectionCandidate {
        let startTime = Date()
        var text = request.rawTranscript

        // 1. Spoken self-correction ("Tuesday, sorry, Thursday" → "Thursday").
        //
        // The marker must be punctuation-delimited. Without that requirement the same
        // words destroy ordinary sentences: "what I mean about the parser" loses its
        // subject, "there is no wait time" loses its verb. Punctuation is what actually
        // distinguishes a spoken retraction from the words used in a normal clause.
        if request.policy.allowFalseStartRemoval {
            text = Self.replace(Rules.retraction, in: text, with: "")
        }

        // 2. Hesitation sounds.
        //
        // Matched case-**sensitively** against their lowercase forms. "er" is a hesitation;
        // "ER" is a hospital and "Er" may open a sentence. Case is the only signal available
        // without a language model, so acronyms are preserved by construction rather than by
        // an exception list that would inevitably be incomplete.
        //
        // Multi-word discourse markers ("you know", "I mean") are deliberately absent: they
        // are filler only when set off by commas, which is handled separately below.
        if request.policy.allowDisfluencyRemoval {
            text = Self.removingHesitations(from: text)

            // Comma-delimited discourse filler: "the result, you know, was fine".
            text = Self.replace(Rules.parenthetical, in: text, with: ", ")
        }

        // 3. Spoken punctuation
        if request.policy.allowSpokenPunctuation {
            for (regex, replacement) in Rules.spokenPunctuation {
                text = Self.replace(regex, in: text, with: replacement)
            }
        }

        // 4. Clean up whitespace (preserve newlines)
        for (regex, replacement) in Rules.whitespace {
            text = Self.replace(regex, in: text, with: replacement)
        }
        text = text.trimmingCharacters(in: .whitespacesAndNewlines)

        // 5. Capitalize first letter of lines
        var formattedLines: [String] = []
        for line in text.components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if !trimmed.isEmpty {
                let capitalized = String(trimmed.prefix(1)).uppercased() + String(trimmed.dropFirst())
                formattedLines.append(capitalized)
            } else {
                formattedLines.append("")
            }
        }
        text = formattedLines.joined(separator: "\n")

        // 6. Custom dictionary substitution (skip in verbatim mode so content words remain untouched)
        if request.policy.tone != .exact, !request.vocabulary.replacements.isEmpty {
            text = Self.applyDictionaryReplacements(
                in: text,
                vocabulary: request.vocabulary,
                preserveProtectedSpans: request.policy.preserveProtectedSpans
            )
        }

        let latency = Date().timeIntervalSince(startTime) * 1000
        return CorrectionCandidate(
            text: text,
            providerID: descriptor.id,
            modelVersion: descriptor.modelVersion,
            edits: [],
            latencyMs: latency,
            promptVersion: "1.0",
            refusalDetected: false
        )
    }

    private static func applyDictionaryReplacements(
        in text: String,
        vocabulary: VocabularySnapshot,
        preserveProtectedSpans: Bool
    ) -> String {
        let rules = Rules.compiledDictionaryRules(for: vocabulary.replacements)
        guard !rules.isEmpty else { return text }

        // Recompute protected spans against the current post-cleanup text so UTF-16 ranges
        // stay aligned. Skip `.customDictionary` spans that are not yet in canonical casing
        // so case-only dictionary rules (e.g. "gemini" -> "Gemini") still apply.
        let blockedRanges: [NSRange]
        if preserveProtectedSpans {
            blockedRanges = ProtectedSpanExtractor
                .extract(from: text, dictionaryTerms: vocabulary.terms)
                .filter { span in
                    span.kind != .customDictionary || span.originalText == span.canonicalForm
                }
                .map { NSRange(location: $0.utf16RangeStart, length: $0.utf16RangeLength) }
        } else {
            blockedRanges = []
        }

        let nsText = text as NSString
        let fullRange = NSRange(location: 0, length: nsText.length)
        var claimedRanges = blockedRanges
        var pendingReplacements: [(range: NSRange, replacement: String)] = []

        for rule in rules {
            let matches = rule.regex.matches(in: text, options: [], range: fullRange)
            for match in matches {
                let range = match.range
                guard range.length > 0 else { continue }
                let overlapsBlocked = claimedRanges.contains { existing in
                    range.location < existing.location + existing.length &&
                    existing.location < range.location + range.length
                }
                if overlapsBlocked { continue }

                claimedRanges.append(range)
                pendingReplacements.append((range: range, replacement: rule.replacement))
            }
        }

        guard !pendingReplacements.isEmpty else { return text }

        let mutable = NSMutableString(string: text)
        for edit in pendingReplacements.sorted(by: { $0.range.location > $1.range.location }) {
            mutable.replaceCharacters(in: edit.range, with: edit.replacement)
        }
        return mutable as String
    }

    public func cancel(sessionID: VoiceSessionID) async {}
}
