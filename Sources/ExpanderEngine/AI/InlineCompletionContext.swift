import Foundation

/// Grounding and budgeting helpers for `.complete` inline continuations.
///
/// Builds concise, privacy-safe additional instructions from the user's local snippet library
/// (`SnippetMatchSnapshot`) and active app context (`ScopeMatchContext`). Secrets, image
/// snippets, disabled snippets, and AI-transform snippets are strictly excluded so sensitive
/// data never enters a model prompt.
public enum InlineCompletionContext {
    /// Hard response-token ceiling for `.complete` so inline suggestions stay short and fast.
    public static let maxResponseTokens = 96

    /// Maximum number of local snippets attached as grounding examples.
    public static let defaultMaxSnippets = 3

    /// Maximum characters included per snippet body in the grounding block.
    public static let maxSnippetBodyCharacters = 140

    /// Maximum number of completion candidates surfaced in the inline popover.
    public static let maxCandidates = 3

    /// Builds optional grounding instructions from local snippets relevant to `caretPrefix`
    /// and the active `scopeContext`. Returns `nil` when no context or snippets apply.
    public static func buildGroundingInstructions(
        caretPrefix: String,
        snapshot: SnippetMatchSnapshot,
        scopeContext: ScopeMatchContext,
        maxSnippets: Int = defaultMaxSnippets
    ) -> String? {
        var sections: [String] = []

        if let bundleID = scopeContext.bundleID?.trimmingCharacters(in: .whitespacesAndNewlines),
           !bundleID.isEmpty {
            sections.append("Active app bundle ID: \(bundleID)")
        }

        let grounded = selectRelevantSnippets(
            caretPrefix: caretPrefix,
            snippets: snapshot.snippets,
            scopeContext: scopeContext,
            limit: max(0, maxSnippets)
        )
        if !grounded.isEmpty {
            let lines = grounded.map { snippet -> String in
                let body = compactedSnippetBody(snippet.replacementText)
                let label = snippet.displayTitle.isEmpty ? snippet.triggerKeyword : snippet.displayTitle
                return "- \(label): \(body)"
            }
            sections.append(
                "Relevant local snippets (use their terminology or phrasing only when natural):\n"
                    + lines.joined(separator: "\n")
            )
        }

        guard !sections.isEmpty else { return nil }
        return sections.joined(separator: "\n\n")
    }

    /// Selects up to `limit` enabled, non-secret, non-image, non-AI snippets in scope that
    /// best match the trailing tokens of `caretPrefix`.
    public static func selectRelevantSnippets(
        caretPrefix: String,
        snippets: [SnippetModel],
        scopeContext: ScopeMatchContext,
        limit: Int = defaultMaxSnippets
    ) -> [SnippetModel] {
        guard limit > 0 else { return [] }
        let queryTokens = extractTokens(from: String(caretPrefix.suffix(120)))
        guard !queryTokens.isEmpty else { return [] }

        var scored: [(snippet: SnippetModel, score: Int)] = []
        for snippet in snippets {
            guard isGroundingEligible(snippet),
                  snippet.appliesTo(context: scopeContext) else {
                continue
            }
            let score = relevanceScore(snippet: snippet, queryTokens: queryTokens)
            if score > 0 {
                scored.append((snippet, score))
            }
        }

        scored.sort { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            if lhs.snippet.usageCount != rhs.snippet.usageCount {
                return lhs.snippet.usageCount > rhs.snippet.usageCount
            }
            return lhs.snippet.triggerKeyword < rhs.snippet.triggerKeyword
        }
        return scored.prefix(limit).map(\.snippet)
    }

    static func isGroundingEligible(_ snippet: SnippetModel) -> Bool {
        guard snippet.enabled,
              !snippet.isSecret,
              !snippet.isImageSnippet,
              !snippet.isAITransformSnippet else {
            return false
        }
        let body = snippet.replacementText.trimmingCharacters(in: .whitespacesAndNewlines)
        return !body.isEmpty
    }

    private static func relevanceScore(snippet: SnippetModel, queryTokens: [String]) -> Int {
        let haystack = [
            snippet.triggerKeyword,
            snippet.title,
            snippet.replacementText
        ].joined(separator: " ").lowercased()

        var score = 0
        for token in queryTokens {
            if snippet.triggerKeyword.lowercased().contains(token) {
                score += 4
            } else if snippet.title.lowercased().contains(token) {
                score += 3
            } else if haystack.contains(token) {
                score += 1
            }
        }
        return score
    }

    private static func extractTokens(from text: String) -> [String] {
        let separators = CharacterSet.alphanumerics.inverted
        let raw = text.lowercased().components(separatedBy: separators)
        var seen: Set<String> = []
        var tokens: [String] = []
        for part in raw where part.count >= 3 {
            if seen.insert(part).inserted {
                tokens.append(part)
            }
        }
        return Array(tokens.suffix(8))
    }

    private static func compactedSnippetBody(_ text: String) -> String {
        let singleLine = text
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if singleLine.count <= maxSnippetBodyCharacters {
            return singleLine
        }
        return String(singleLine.prefix(maxSnippetBodyCharacters)) + "…"
    }
}

/// Parses raw `.complete` model output into 1–3 safe, deduplicated continuation candidates.
public enum InlineCompletionCandidates {
    /// Splits model output into up to `maxCandidates` clean continuations, removing accidental
    /// list prefixes/wrapping quotes, trimming duplicated caret-prefix echoes, and filtering
    /// every candidate through `AIPromptLeakGuard.injectionVerdict`.
    public static func parse(
        _ rawOutput: String,
        caretPrefix: String,
        maxCandidates: Int = InlineCompletionContext.maxCandidates
    ) -> [String] {
        guard maxCandidates > 0 else { return [] }
        let normalized = rawOutput
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return [] }

        let rawSegments = splitSegments(normalized)
        var seen: Set<String> = []
        var results: [String] = []

        for segment in rawSegments {
            guard results.count < maxCandidates else { break }
            let cleaned = cleanCandidate(segment, caretPrefix: caretPrefix)
            guard !cleaned.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                continue
            }
            if case .refuse = AIPromptLeakGuard.injectionVerdict(
                payload: cleaned,
                exempting: caretPrefix
            ) {
                continue
            }
            let dedupeKey = cleaned.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if seen.insert(dedupeKey).inserted {
                results.append(cleaned)
            }
        }

        return results
    }

    private static func splitSegments(_ text: String) -> [String] {
        let lines = text.components(separatedBy: "\n")
        let hasSeparator = lines.contains {
            $0.trimmingCharacters(in: .whitespaces) == "---"
        }
        if hasSeparator {
            var buckets: [String] = []
            var current: [String] = []
            for line in lines {
                if line.trimmingCharacters(in: .whitespaces) == "---" {
                    let joined = current.joined(separator: "\n")
                    if !joined.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        buckets.append(joined)
                    }
                    current = []
                } else {
                    current.append(line)
                }
            }
            let trailing = current.joined(separator: "\n")
            if !trailing.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                buckets.append(trailing)
            }
            return buckets
        }

        let nonEmptyLines = lines.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        if nonEmptyLines.count > 1, nonEmptyLines.count <= 3 {
            let looksNumberedOrBulleted = nonEmptyLines.allSatisfy { line in
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                return trimmed.hasPrefix("- ")
                    || trimmed.hasPrefix("* ")
                    || trimmed.hasPrefix("1.")
                    || trimmed.hasPrefix("2.")
                    || trimmed.hasPrefix("3.")
                    || trimmed.hasPrefix("1)")
                    || trimmed.hasPrefix("2)")
                    || trimmed.hasPrefix("3)")
            }
            if looksNumberedOrBulleted {
                return nonEmptyLines
            }
        }

        return [text]
    }

    private static func cleanCandidate(_ raw: String, caretPrefix: String) -> String {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)

        // Strip accidental list prefix ("1. ", "2) ", "- ", "* ")
        for prefix in ["1. ", "2. ", "3. ", "1) ", "2) ", "3) ", "- ", "* "] {
            if text.hasPrefix(prefix) {
                text = String(text.dropFirst(prefix.count))
                break
            }
        }

        // Strip matching wrapping quotes if the model quoted its suggestion.
        if text.count >= 2,
           (text.hasPrefix("\"") && text.hasSuffix("\""))
           || (text.hasPrefix("'") && text.hasSuffix("'")) {
            text = String(text.dropFirst().dropLast())
        }

        // If the model echoed the tail of the caret prefix, trim the duplicated prefix so
        // insertion at the caret does not repeat what the user already typed.
        let trimmedPrefix = caretPrefix.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedPrefix.isEmpty, text.hasPrefix(trimmedPrefix) {
            text = String(text.dropFirst(trimmedPrefix.count))
        }

        return text
    }
}
