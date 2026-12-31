import Foundation

/// Deterministic, boundary-aware custom dictionary substitution engine shared by
/// `CorrectionPipeline` and `DeterministicCorrector`.
///
/// Compiles spoken keys longest-first into case-insensitive word-boundary regular expressions
/// and caches compiled rule sets behind an `UnfairLock` so repeated dictation sessions incur
/// zero regex recompilation.
enum CustomDictionaryApplier {
    private struct CompiledRule {
        let regex: NSRegularExpression
        let replacement: String
    }

    private static let cacheLock = UnfairLock()
    private static let maxCachedSnapshots = 16
    private static var ruleCache: [[String: String]: [CompiledRule]] = [:]
    private static var cacheOrder: [[String: String]] = []
    private static var compilationCount = 0

    static func apply(
        in text: String,
        vocabulary: VocabularySnapshot,
        preserveProtectedSpans: Bool
    ) -> String {
        guard !vocabulary.replacements.isEmpty else { return text }

        let rules = compiledRules(for: vocabulary.replacements)
        guard !rules.isEmpty else { return text }

        // Recompute protected spans against the current text so UTF-16 ranges stay aligned.
        // Skip `.customDictionary` spans that are not yet in canonical casing so case-only
        // dictionary rules (e.g. "gemini" -> "Gemini") still apply.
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

    private static func compiledRules(for replacements: [String: String]) -> [CompiledRule] {
        if let cached = cacheLock.withLock({ ruleCache[replacements] }) {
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

        var compiled: [CompiledRule] = []
        compiled.reserveCapacity(sorted.count)
        for (spoken, replacement) in sorted {
            let escaped = NSRegularExpression.escapedPattern(for: spoken)
            let pattern = #"(?<!\w)"# + escaped + #"(?!\w)"#
            guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive) else {
                continue
            }
            compiled.append(CompiledRule(regex: regex, replacement: replacement))
        }

        return cacheLock.withLock {
            if let existing = ruleCache[replacements] {
                return existing
            }
            compilationCount += compiled.count
            if cacheOrder.count >= maxCachedSnapshots,
               let evicted = cacheOrder.first {
                cacheOrder.removeFirst()
                ruleCache.removeValue(forKey: evicted)
            }
            ruleCache[replacements] = compiled
            cacheOrder.append(replacements)
            return compiled
        }
    }

    static var regexCompilationCountForTesting: Int {
        cacheLock.withLock { compilationCount }
    }

    static func clearRegexCacheForTesting() {
        cacheLock.withLock {
            ruleCache.removeAll()
            cacheOrder.removeAll()
            compilationCount = 0
        }
    }
}
