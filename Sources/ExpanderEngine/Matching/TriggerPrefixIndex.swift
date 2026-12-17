import Foundation

/// Which triggers are ambiguous prefixes of longer ones, and whether a buffer can still grow
/// into a longer trigger.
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

    private struct ScopedEntry: Equatable, Sendable {
        let key: String
        let lower: String
        let caseSensitive: Bool
        let firesWithoutTerminator: Bool
        let scope: EffectiveAppScope
    }

    /// Matcher keys of triggers that are a strict prefix of another enabled trigger once both
    /// are lowercased, **and** that fire without a terminator. Case-sensitive keys stay
    /// verbatim; case-insensitive keys are already lowercased. A trigger that waits for a
    /// terminator cannot shadow, so holding it would add latency for nothing.
    private let ambiguous: Set<String>
    /// Sorted lowercased trigger keys, retained so viable-extension queries binary search in
    /// O(log N) instead of linearly scanning the library on every held keystroke.
    private let scan: TriggerPrefixScan
    /// Same keys as a set, for exact-completion queries.
    private let completeKeys: Set<String>
    /// Longest trigger, so extension scans can bail early.
    private let maxKeyLength: Int
    /// True when at least one indexed literal trigger declares `includeApps` or `excludeApps`.
    /// When false, all queries take the O(1)/O(log N) unscoped fast path.
    private let hasAppScopedSnippets: Bool
    /// Indexed entries with effective app scopes, populated only when `hasAppScopedSnippets` is true.
    private let scopedEntries: [ScopedEntry]

    public init(snippets: [SnippetModel]) {
        var ambiguous: Set<String> = []
        var keys: [String] = []
        var longest = 0
        var hasScoped = false

        // Fold exactly as the matcher keys: case-insensitive triggers compare lowercased.
        var entries: [ScopedEntry] = []
        // Regex and parameterized triggers are not literal keys: neither can be a prefix of
        // another trigger the way a literal one can, so neither participates in hold decisions.
        for snippet in snippets
            where snippet.enabled && snippet.isTypedTriggerExpandable
            && !snippet.isRegexTrigger && !snippet.isParameterizedTrigger {
            let scope = EffectiveAppScope(scoped: snippet)
            if scope.isEmpty { continue }
            if snippet.hasAppScope { hasScoped = true }
            for trigger in snippet.allTriggers {
                let key = snippet.isCaseSensitive
                    ? trigger
                    : trigger.lowercased()
                let lower = key.lowercased()
                entries.append(ScopedEntry(
                    key: key,
                    lower: lower,
                    caseSensitive: snippet.isCaseSensitive,
                    firesWithoutTerminator: snippet.resolvedDelimiterMode(forTrigger: trigger) == .immediate,
                    scope: scope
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
        self.scopedEntries = hasScoped ? entries : []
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
        for entry in scopedEntries where entry.scope.appliesTo(bundleID: bundleID) {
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

        return scopedEntries.contains { entry in
            entry.lower.count > folded.count
                && entry.lower.hasPrefix(folded)
                && entry.scope.appliesTo(bundleID: bundleID)
        }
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

        return scopedEntries.contains { entry in
            (entry.key == text || entry.lower == lowered)
                && entry.scope.appliesTo(bundleID: bundleID)
        }
    }
}
