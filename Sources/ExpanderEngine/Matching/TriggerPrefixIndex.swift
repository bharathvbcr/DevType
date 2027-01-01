import Foundation

/// Lightweight, `Sendable` candidate returned by `TriggerPrefixIndex.prefixCandidates(...)`
/// for non-activating caret-anchored inline trigger autocomplete.
///
/// Secret snippet bodies are never stored here (`previewText` is always empty when `isSecret`
/// is `true`).
public struct TriggerPrefixCandidate: Equatable, Sendable {
    public let snippetID: UUID
    public let trigger: String
    public let title: String
    public let previewText: String
    public let isExactMatch: Bool
    public let isSecret: Bool
    public let isCaseSensitive: Bool

    public init(
        snippetID: UUID,
        trigger: String,
        title: String,
        previewText: String,
        isExactMatch: Bool = false,
        isSecret: Bool = false,
        isCaseSensitive: Bool = false
    ) {
        self.snippetID = snippetID
        self.trigger = trigger
        self.title = title
        self.previewText = isSecret ? "" : previewText
        self.isExactMatch = isExactMatch
        self.isSecret = isSecret
        self.isCaseSensitive = isCaseSensitive
    }

    /// Produces a single-line, length-bounded preview string for `snippet`, with every run of
    /// whitespace and newlines shown as one space.
    /// Always returns an empty string for secret snippets so secret bodies can never appear
    /// in candidate lists, tooltips, or accessibility labels.
    public static func sanitizedPreview(for snippet: SnippetModel, limit: Int = 80) -> String {
        guard !snippet.isSecret, limit > 0 else { return "" }
        let body = snippet.replacementText
        guard !body.isEmpty else {
            if snippet.isImageSnippet { return "[Image]" }
            if snippet.isRTFDFormatted { return "[Rich Text]" }
            return ""
        }
        var out = ""
        out.reserveCapacity(min(limit + 2, 82))
        var seen = 0
        var pendingSpace = false
        for character in body {
            if character.isWhitespace {
                pendingSpace = !out.isEmpty
                continue
            }
            if seen + (pendingSpace ? 1 : 0) >= limit {
                return out + "…"
            }
            if pendingSpace {
                out.append(" ")
                seen += 1
                pendingSpace = false
            }
            out.append(character)
            seen += 1
        }
        return out
    }
}

/// Which triggers are ambiguous prefixes of longer ones, whether a buffer can still grow
/// into a longer trigger, and which enabled literal triggers match a typed partial prefix.
///
/// `AbbreviationMatcher` fires the longest trigger available *at this instant*. That is not the
/// longest trigger the user is *in the middle of typing*: after `` `slm `` the buffer holds
/// exactly `` `slm ``, so `` `slm `` fires and `` `slmabout `` can never be reached.
///
/// This index lets the engine hold a match briefly — but only when holding could actually
/// change the outcome. A trigger no longer trigger extends fires with zero added latency, which
/// is the overwhelmingly common case (in the library that motivated this, 50 of 52 triggers).
///
/// Built once per library change inside `SnippetMatchSnapshot`, never on the keystroke path.
public struct TriggerPrefixIndex: Equatable, Sendable {

    private struct ExtendedScopeFilter: Equatable, Sendable {
        let compiledScope: CompiledScopeRules?
        let includeWindowTitles: [String]
        let excludeWindowTitles: [String]
        let foldedGroupIncludeWindowTitles: [String]?
        let foldedGroupIncludeWindowTitleLayers: [FoldedWindowTitleIncludeLayer]
        let includeURLs: [String]
        let excludeURLs: [String]
        let foldedGroupIncludeURLs: [String]?
        let foldedGroupIncludeURLLayers: [[String]]

        init?(snippet: SnippetModel, compiledScope: CompiledScopeRules?) {
            let resolvedCompiled: CompiledScopeRules?
            if let compiledScope {
                resolvedCompiled = compiledScope
            } else if CompiledScopeRules.needsCompilation(for: snippet) {
                resolvedCompiled = CompiledScopeRules(snippet: snippet)
            } else {
                resolvedCompiled = nil
            }

            let hasWindowLiterals = !snippet.includeWindowTitles.isEmpty
                || !snippet.excludeWindowTitles.isEmpty
                || !(snippet.foldedGroupIncludeWindowTitles?.isEmpty ?? true)
                || snippet.foldedGroupIncludeWindowTitleLayers.contains(where: { !$0.isEmpty })
            let hasURLs = !snippet.includeURLs.isEmpty
                || !snippet.excludeURLs.isEmpty
                || !(snippet.foldedGroupIncludeURLs?.isEmpty ?? true)
                || snippet.foldedGroupIncludeURLLayers.contains(where: { !$0.isEmpty })

            guard resolvedCompiled != nil || hasWindowLiterals || hasURLs else {
                return nil
            }

            self.compiledScope = resolvedCompiled
            self.includeWindowTitles = resolvedCompiled == nil ? snippet.includeWindowTitles : []
            self.excludeWindowTitles = resolvedCompiled == nil ? snippet.excludeWindowTitles : []
            self.foldedGroupIncludeWindowTitles = resolvedCompiled == nil ? snippet.foldedGroupIncludeWindowTitles : nil
            self.foldedGroupIncludeWindowTitleLayers = resolvedCompiled == nil
                ? snippet.foldedGroupIncludeWindowTitleLayers
                : []
            self.includeURLs = snippet.includeURLs
            self.excludeURLs = snippet.excludeURLs
            self.foldedGroupIncludeURLs = snippet.foldedGroupIncludeURLs
            self.foldedGroupIncludeURLLayers = snippet.foldedGroupIncludeURLLayers
        }

        func appliesTo(context: ScopeMatchContext) -> Bool {
            let windowTitle = context.windowTitle
            let executablePath = context.executablePath
            let browserURL = context.browserURL

            if let compiled = compiledScope {
                if compiled.failsClosed { return false }

                if let windowTitle, !windowTitle.isEmpty {
                    if compiled.excludeWindowTitleLiterals.contains(where: {
                        ScopePatternMatcher.matchesWindowTitle(windowTitle, pattern: $0)
                    }) {
                        return false
                    }
                    if compiled.excludeWindowTitleRegexes.contains(where: {
                        ScopePatternMatcher.matchesWindowTitle(windowTitle, compiledRegex: $0)
                    }) {
                        return false
                    }
                }
                if !compiled.includeWindowTitleLiterals.isEmpty || !compiled.includeWindowTitleRegexes.isEmpty {
                    guard let windowTitle, !windowTitle.isEmpty else { return false }
                    let matchedLiteral = compiled.includeWindowTitleLiterals.contains(where: {
                        ScopePatternMatcher.matchesWindowTitle(windowTitle, pattern: $0)
                    })
                    let matchedRegex = compiled.includeWindowTitleRegexes.contains(where: {
                        ScopePatternMatcher.matchesWindowTitle(windowTitle, compiledRegex: $0)
                    })
                    guard matchedLiteral || matchedRegex else { return false }
                }
                let hasFoldedTitleLiterals = !(compiled.foldedGroupIncludeWindowTitleLiterals?.isEmpty ?? true)
                let hasFoldedTitleRegexes = !(compiled.foldedGroupIncludeWindowTitleRegexes?.isEmpty ?? true)
                if hasFoldedTitleLiterals || hasFoldedTitleRegexes {
                    guard let windowTitle, !windowTitle.isEmpty else { return false }
                    let matchedLiteral = compiled.foldedGroupIncludeWindowTitleLiterals?.contains(where: {
                        ScopePatternMatcher.matchesWindowTitle(windowTitle, pattern: $0)
                    }) ?? false
                    let matchedRegex = compiled.foldedGroupIncludeWindowTitleRegexes?.contains(where: {
                        ScopePatternMatcher.matchesWindowTitle(windowTitle, compiledRegex: $0)
                    }) ?? false
                    guard matchedLiteral || matchedRegex else { return false }
                }

                for layer in compiled.foldedGroupIncludeWindowTitleLayers
                    where !layer.literals.isEmpty || !layer.regexes.isEmpty {
                    guard let windowTitle, !windowTitle.isEmpty else { return false }
                    let matchedLiteral = layer.literals.contains(where: {
                        ScopePatternMatcher.matchesWindowTitle(windowTitle, pattern: $0)
                    })
                    let matchedRegex = layer.regexes.contains(where: {
                        ScopePatternMatcher.matchesWindowTitle(windowTitle, compiledRegex: $0)
                    })
                    guard matchedLiteral || matchedRegex else { return false }
                }

                if !compiled.excludeExecRegexes.isEmpty, let executablePath, !executablePath.isEmpty {
                    if compiled.excludeExecRegexes.contains(where: {
                        ScopePatternMatcher.matchesExecutablePath(executablePath, compiledRegex: $0)
                    }) {
                        return false
                    }
                }
                if !compiled.includeExecRegexes.isEmpty {
                    guard let executablePath, !executablePath.isEmpty else { return false }
                    guard compiled.includeExecRegexes.contains(where: {
                        ScopePatternMatcher.matchesExecutablePath(executablePath, compiledRegex: $0)
                    }) else {
                        return false
                    }
                }
                if let foldedExec = compiled.foldedGroupIncludeExecRegexes, !foldedExec.isEmpty {
                    guard let executablePath, !executablePath.isEmpty else { return false }
                    guard foldedExec.contains(where: {
                        ScopePatternMatcher.matchesExecutablePath(executablePath, compiledRegex: $0)
                    }) else {
                        return false
                    }
                }
                for layer in compiled.foldedGroupIncludeExecRegexLayers where !layer.isEmpty {
                    guard let executablePath, !executablePath.isEmpty else { return false }
                    guard layer.contains(where: {
                        ScopePatternMatcher.matchesExecutablePath(executablePath, compiledRegex: $0)
                    }) else {
                        return false
                    }
                }
            } else {
                if !excludeWindowTitles.isEmpty, let windowTitle, !windowTitle.isEmpty {
                    if excludeWindowTitles.contains(where: {
                        ScopePatternMatcher.matchesWindowTitle(windowTitle, pattern: $0)
                    }) {
                        return false
                    }
                }
                if !includeWindowTitles.isEmpty {
                    guard let windowTitle, !windowTitle.isEmpty else { return false }
                    guard includeWindowTitles.contains(where: {
                        ScopePatternMatcher.matchesWindowTitle(windowTitle, pattern: $0)
                    }) else {
                        return false
                    }
                }
                if let foldedTitles = foldedGroupIncludeWindowTitles, !foldedTitles.isEmpty {
                    guard let windowTitle, !windowTitle.isEmpty else { return false }
                    guard foldedTitles.contains(where: {
                        ScopePatternMatcher.matchesWindowTitle(windowTitle, pattern: $0)
                    }) else {
                        return false
                    }
                }
                // A layer with a regex always compiles, so only literals reach this branch.
                for layer in foldedGroupIncludeWindowTitleLayers where !layer.isEmpty {
                    guard let windowTitle, !windowTitle.isEmpty else { return false }
                    guard layer.literals.contains(where: {
                        ScopePatternMatcher.matchesWindowTitle(windowTitle, pattern: $0)
                    }) else {
                        return false
                    }
                }
            }

            if !excludeURLs.isEmpty, let browserURL, !browserURL.isEmpty {
                if excludeURLs.contains(where: { ScopePatternMatcher.matchesURL(browserURL, pattern: $0) }) {
                    return false
                }
            }
            if !includeURLs.isEmpty {
                if let browserURL, !browserURL.isEmpty {
                    guard includeURLs.contains(where: {
                        ScopePatternMatcher.matchesURL(browserURL, pattern: $0)
                    }) else {
                        return false
                    }
                } else {
                    return context.allowPendingURLVerification
                }
            }
            if let groupURLs = foldedGroupIncludeURLs, !groupURLs.isEmpty {
                if let browserURL, !browserURL.isEmpty {
                    guard groupURLs.contains(where: {
                        ScopePatternMatcher.matchesURL(browserURL, pattern: $0)
                    }) else {
                        return false
                    }
                } else {
                    return context.allowPendingURLVerification
                }
            }
            for layer in foldedGroupIncludeURLLayers where !layer.isEmpty {
                guard let browserURL, !browserURL.isEmpty else {
                    return context.allowPendingURLVerification
                }
                guard layer.contains(where: { ScopePatternMatcher.matchesURL(browserURL, pattern: $0) }) else {
                    return false
                }
            }

            return true
        }
    }

    private struct IndexedEntry: Equatable, Sendable {
        let snippetID: UUID
        let trigger: String
        let title: String
        let previewText: String
        let isSecret: Bool
        let key: String
        let lower: String
        let caseSensitive: Bool
        let firesWithoutTerminator: Bool
        let scope: EffectiveAppScope
        let extendedScope: ExtendedScopeFilter?
    }

    /// Matcher keys of triggers that are a strict prefix of another enabled trigger once both
    /// are lowercased, **and** that fire without a terminator. Case-sensitive keys stay
    /// verbatim; case-insensitive keys are already lowercased. A trigger that waits for a
    /// terminator cannot shadow, so holding it would add latency for nothing.
    private let ambiguous: Set<String>
    /// Sorted lowercased trigger keys, retained so viable-extension and prefix-candidate queries
    /// binary search in O(log N + K) instead of linearly scanning the library per keystroke.
    private let scan: TriggerPrefixScan
    /// Same keys as a set, for exact-completion queries.
    private let completeKeys: Set<String>
    /// Longest trigger, so extension and autocomplete scans can bail early.
    public let maxKeyLength: Int
    /// True when at least one indexed literal trigger declares `includeApps` or `excludeApps`.
    /// When false, ambiguity/extension queries take the O(1)/O(log N) unscoped fast path.
    private let hasAppScopedSnippets: Bool
    /// Indexed literal-trigger entries parallel to `scan`'s caller indices.
    private let entries: [IndexedEntry]

    public init(
        snippets: [SnippetModel],
        compiledScopeRules: [UUID: CompiledScopeRules] = [:]
    ) {
        var ambiguous: Set<String> = []
        var keys: [String] = []
        var longest = 0
        var hasScoped = false

        // Fold exactly as the matcher keys: case-insensitive triggers compare lowercased.
        var entries: [IndexedEntry] = []
        // Regex and parameterized triggers are not literal keys: neither can be a prefix of
        // another trigger the way a literal one can, so neither participates in hold or
        // inline prefix autocomplete decisions.
        for snippet in snippets
            where snippet.enabled && snippet.isTypedTriggerExpandable
            && !snippet.isRegexTrigger && !snippet.isParameterizedTrigger {
            let scope = EffectiveAppScope(scoped: snippet)
            if scope.isEmpty { continue }
            if snippet.hasAppScope { hasScoped = true }
            let extendedScope = ExtendedScopeFilter(
                snippet: snippet,
                compiledScope: compiledScopeRules[snippet.id]
            )
            let preview = TriggerPrefixCandidate.sanitizedPreview(for: snippet)
            for trigger in snippet.allTriggers {
                let key = snippet.isCaseSensitive
                    ? trigger
                    : trigger.lowercased()
                let lower = key.lowercased()
                entries.append(IndexedEntry(
                    snippetID: snippet.id,
                    trigger: trigger,
                    title: snippet.title,
                    previewText: preview,
                    isSecret: snippet.isSecret,
                    key: key,
                    lower: lower,
                    caseSensitive: snippet.isCaseSensitive,
                    firesWithoutTerminator: snippet.resolvedDelimiterMode(forTrigger: trigger) == .immediate,
                    scope: scope,
                    extendedScope: extendedScope
                ))
                keys.append(key)
                longest = max(longest, key.count)
            }
        }

        // One sorted view answers every query. The nested scan this replaces was O(n²) and
        // ran synchronously on the main thread inside `EventTapEngine.snippets` on every
        // library save — 118 ms at 2,000 triggers. See `TriggerPrefixScan`.
        //
        // The scan sees one lowercased key space, the same fold `hasViableExtension` uses.
        // Matcher keys keep a case-sensitive trigger verbatim, so `;Signature`.hasPrefix(";sig")
        // is false and `Signature` sorts before `sig`. The set still stores `entry.key`.
        // Lowercased once here: both the scan and the per-keystroke extension check reuse it.
        let lowercased = entries.map(\.lower)
        let scan = TriggerPrefixScan(foldedKeys: lowercased)
        for (index, entry) in entries.enumerated() where entry.firesWithoutTerminator {
            if !hasScoped {
                if scan.hasStrictExtension(of: index) {
                    ambiguous.insert(entry.key)
                }
            } else {
                var hasOverlappingExtension = false
                scan.forEachStrictExtension(of: index) { other in
                    if entry.scope.overlaps(entries[other].scope) {
                        hasOverlappingExtension = true
                    }
                }
                if hasOverlappingExtension {
                    ambiguous.insert(entry.key)
                }
            }
        }

        self.ambiguous = ambiguous
        self.scan = scan
        self.completeKeys = Set(keys)
        self.maxKeyLength = longest
        self.hasAppScopedSnippets = hasScoped
        self.entries = entries
    }

    /// True when this trigger is a strict prefix of a longer one active in `bundleID`, so firing
    /// it immediately would make that longer trigger unreachable.
    public func isAmbiguous(trigger: String, caseSensitive: Bool, bundleID: String? = nil) -> Bool {
        let key = caseSensitive ? trigger : trigger.lowercased()
        guard ambiguous.contains(key) else { return false }
        guard hasAppScopedSnippets, let bundleID, !bundleID.isEmpty else { return true }

        let folded = key.lowercased()
        var hasMatchingShort = false
        var hasMatchingLonger = false
        for entry in entries where entry.scope.appliesTo(bundleID: bundleID) {
            if entry.firesWithoutTerminator,
               entry.caseSensitive == caseSensitive,
               entry.key == key {
                hasMatchingShort = true
            } else if entry.lower.count > folded.count, entry.lower.hasPrefix(folded) {
                hasMatchingLonger = true
            }
            if hasMatchingShort && hasMatchingLonger {
                return true
            }
        }
        return false
    }

    public var hasAnyAmbiguity: Bool { !ambiguous.isEmpty }

    /// True when at least one trigger active in `bundleID` *strictly* extends `text` — i.e. the
    /// user could still be mid-way through typing a longer trigger, so a held match should keep waiting.
    ///
    /// Compares case-insensitively: a case-sensitive trigger may still be the thing being typed,
    /// and waiting a moment longer is cheaper than firing the wrong trigger.
    public func hasViableExtension(after text: String, bundleID: String? = nil) -> Bool {
        guard !text.isEmpty, text.count < maxKeyLength else { return false }
        let folded = text.lowercased()
        guard scan.hasStrictExtension(ofPrefix: folded) else { return false }
        guard hasAppScopedSnippets, let bundleID, !bundleID.isEmpty else { return true }

        var found = false
        scan.forEachMatch(forPrefix: folded, includeExact: false) { index in
            if entries[index].scope.appliesTo(bundleID: bundleID) {
                found = true
                return false
            }
            return true
        }
        return found
    }

    /// True when `text` **is** an enabled trigger active in `bundleID`, in full.
    ///
    /// The companion question to `hasViableExtension`, and the one it deliberately does not
    /// answer: `hasViableExtension` counts only *strictly longer* triggers, so text that has
    /// just spelled out a longer trigger exactly reads as a dead end. A held shorter trigger
    /// that fires on that answer fabricates `shorter + suffix` over text the user visibly typed
    /// as the longer trigger (`` `slm `` + `l` over `` `slml ``). Matches the same generous
    /// case folding as the extension scan: a false positive merely keeps a hold waiting, while
    /// a false negative fires the wrong trigger.
    public func isCompleteTrigger(_ text: String, bundleID: String? = nil) -> Bool {
        guard !text.isEmpty else { return false }
        let lowered = text.lowercased()
        guard completeKeys.contains(text) || completeKeys.contains(lowered) else { return false }
        guard hasAppScopedSnippets, let bundleID, !bundleID.isEmpty else { return true }

        return entries.contains { entry in
            (entry.key == text || entry.lower == lowered)
                && entry.scope.appliesTo(bundleID: bundleID)
        }
    }

    /// Returns up to `limit` enabled, in-scope literal trigger candidates matching `prefix`
    /// in O(log N + K) time via `TriggerPrefixScan`.
    ///
    /// Filters by `EffectiveAppScope` and precompiled `CompiledScopeRules` / window-title /
    /// URL / executable-path rules for `context`. Case-sensitive triggers require an exact
    /// case-preserving prefix match; case-insensitive triggers match lowercased.
    public func prefixCandidates(
        for prefix: String,
        context: ScopeMatchContext = ScopeMatchContext(),
        limit: Int = 7,
        includeExact: Bool = true
    ) -> [TriggerPrefixCandidate] {
        guard limit > 0, !prefix.isEmpty, prefix.count <= maxKeyLength else { return [] }
        let folded = prefix.lowercased()
        var results: [TriggerPrefixCandidate] = []
        results.reserveCapacity(min(limit, 8))
        var seenSnippetIDs: Set<UUID> = []

        scan.forEachMatch(forPrefix: folded, includeExact: includeExact) { index in
            let entry = entries[index]
            if entry.caseSensitive {
                guard entry.key.hasPrefix(prefix) else { return true }
            }
            guard !seenSnippetIDs.contains(entry.snippetID) else { return true }
            guard entry.scope.appliesTo(bundleID: context.bundleID) else { return true }
            if let extendedScope = entry.extendedScope, !extendedScope.appliesTo(context: context) {
                return true
            }

            let isExact = entry.caseSensitive
                ? (entry.key == prefix)
                : (entry.lower == folded)
            seenSnippetIDs.insert(entry.snippetID)
            results.append(TriggerPrefixCandidate(
                snippetID: entry.snippetID,
                trigger: entry.trigger,
                title: entry.title,
                previewText: entry.previewText,
                isExactMatch: isExact,
                isSecret: entry.isSecret,
                isCaseSensitive: entry.caseSensitive
            ))
            return results.count < limit
        }

        return results
    }

    /// Extracts candidate trailing prefixes from `characters` (most specific first) for live
    /// trigger autocomplete lookup.
    ///
    /// Returns the trailing non-whitespace segment when its length is in `minLength...maxLength`,
    /// plus a shorter punctuation-started suffix (for example `;git` inside `(;git`) when a
    /// non-alphanumeric trigger sigil follows another non-whitespace character.
    public static func candidatePrefixes(
        from characters: [Character],
        minLength: Int,
        maxLength: Int
    ) -> [String] {
        let clampedMin = max(1, minLength)
        guard !characters.isEmpty, maxLength >= clampedMin else { return [] }

        var tokenStart = characters.count
        let lowerBound = max(0, characters.count - maxLength)
        while tokenStart > lowerBound {
            let candidate = characters[tokenStart - 1]
            if candidate.isWhitespace || candidate.isNewline {
                break
            }
            tokenStart -= 1
        }

        let tokenCount = characters.count - tokenStart
        guard tokenCount >= clampedMin else { return [] }

        let fullToken = String(characters[tokenStart..<characters.count])
        var prefixes: [String] = [fullToken]

        // If the user typed a trigger right after punctuation (e.g. `(;git` or `"@sig`),
        // also offer the suffix starting at the last non-alphanumeric sigil within the token.
        var sigilIndex = characters.count - clampedMin
        while sigilIndex > tokenStart {
            let ch = characters[sigilIndex]
            if !ch.isLetter && !ch.isNumber {
                let suffix = String(characters[sigilIndex..<characters.count])
                if suffix != fullToken {
                    prefixes.append(suffix)
                }
                break
            }
            sigilIndex -= 1
        }

        return prefixes
    }
}
