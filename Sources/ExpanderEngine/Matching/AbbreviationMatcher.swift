// Adapted from SnipKey Kit (MIT) — Copyright 2026 SnipKey contributors

import Foundation

public struct AbbreviationMatch: Equatable {
    public let snippet: SnippetModel
    /// Grapheme count for erase planning.
    public let backspaces: Int
    public let terminator: String
    /// Trigger keyword character count (without terminator).
    public let triggerLength: Int
    /// The trigger **exactly as the user typed it** (original casing, original code points).
    ///
    /// `snippet.triggerKeyword` is not a substitute: a case-insensitive snippet matches text whose
    /// casing differs, and comparing against the wrong string is how erase guards produce false
    /// negatives. This is what the injection pipeline verifies against the live field.
    public let matchedText: String
    /// Named and positional regex captures (empty for literal triggers).
    public let captures: [String: String]
    /// True when the snippet carries URL rules and matched on a cold cache miss (`browserURL == nil`),
    /// so `processingQueue` must verify the active tab URL before erasing.
    public let needsURLVerification: Bool
    /// Effective delimiter mode that produced this match (incorporating any per-app `ExpansionPolicy`
    /// override active at match time).
    public let effectiveDelimiterMode: ExpansionDelimiterMode
    /// Additional in-scope colliding candidates sharing this trigger and delimiter mode (in library
    /// order, excluding `snippet`). Empty on the common single-match path to avoid heap allocation.
    public let additionalCandidates: [SnippetModel]

    /// All in-scope matching candidates in library order, starting with the primary `snippet`.
    public var candidates: [SnippetModel] {
        additionalCandidates.isEmpty ? [snippet] : [snippet] + additionalCandidates
    }

    public init(
        snippet: SnippetModel,
        backspaces: Int,
        terminator: String,
        triggerLength: Int,
        matchedText: String = "",
        captures: [String: String] = [:],
        needsURLVerification: Bool = false,
        effectiveDelimiterMode: ExpansionDelimiterMode? = nil,
        additionalCandidates: [SnippetModel] = []
    ) {
        self.snippet = snippet
        self.backspaces = backspaces
        self.terminator = terminator
        self.triggerLength = triggerLength
        self.matchedText = matchedText.isEmpty ? snippet.triggerKeyword : matchedText
        self.captures = captures
        self.needsURLVerification = needsURLVerification
        self.effectiveDelimiterMode = effectiveDelimiterMode ?? snippet.resolvedDelimiterMode
        self.additionalCandidates = additionalCandidates
    }
}

/// Snapshot used by the expansion engine (read from the event-tap thread).
///
/// §2.1: this is an immutable value type and is now built **once** per library revision
/// (see `SnippetMatchSnapshot`), never inside the tap callback.
public struct AbbreviationMatcher {
    public let maxLength: Int
    /// trigger keyword (exact) -> snippet
    public let exact: [String: SnippetModel]
    /// lowercased trigger -> snippet, for case-insensitive snippets
    public let insensitive: [String: SnippetModel]

    /// §4.4: additional snippets sharing a trigger, in library order. Only populated for keys
    /// that actually collide, so the common library carries no extra storage.
    private let exactVariants: [String: [SnippetModel]]
    private let insensitiveVariants: [String: [SnippetModel]]
    /// True when any same-table collision bucket or exact/insensitive case-shadow overlap exists.
    /// When `false`, the hot path stays on the original single-match zero-allocation lookup.
    private let hasAnyCollisions: Bool
    /// Library-order rank by snippet ID, populated only when `hasAnyCollisions` is `true` so
    /// mixed exact + insensitive collisions preserve deterministic library order.
    private let libraryOrder: [UUID: Int]

    /// §4.4: `true` when any snippet declares `includeApps` / `excludeApps`. When `false` the
    /// matcher takes the original, allocation-identical lookup path and ignores `bundleID`.
    public let hasAppScopedSnippets: Bool

    /// §3.9: triggers longer than `matchableTriggerLimit`. The engine ring buffer and
    /// `LayoutBuffer` both cap at 64 characters, so these can *never* fire — and nothing used to
    /// say so. Surfaced through `EventTapEngine.overlongTriggerDiagnostics()`.
    public let overlongTriggers: [String]

    /// Final character of a trigger -> the trigger lengths that end with it, descending.
    ///
    /// `match` used to try *every* length from the longest trigger down to 1, building a fresh
    /// `String` for each and a second one via `lowercased()` whenever the case-sensitive table
    /// missed. That is up to three allocations per candidate length on every keystroke, inside
    /// the CGEventTap callback — measured at 63 µs per keystroke when the longest trigger is 64
    /// characters, and paid whether or not that trigger is anywhere near the buffer.
    ///
    /// A trigger can only match at the buffer suffix if its last character is the character the
    /// user just typed. Indexing on that collapses the common keystroke — the one that completes
    /// no trigger at all — to a single failed dictionary lookup.
    private let lengthsByFinalCharacter: [Character: [Int]]
    /// Same, restricted to triggers that require a delimiter: match rule (3) looks one
    /// character further back, because the character just typed is the terminator.
    private let boundaryLengthsByFinalCharacter: [Character: [Int]]
    /// Precompiled delimiter predicates keyed by snippet ID for snippets using a non-default
    /// `DelimiterSet` (`.whitespaceOnly` or `.custom`). Empty when all snippets use `.allNonWord`,
    /// keeping the hot path allocation-free and dictionary-lookup-free in the common case.
    private let compiledDelimiterSets: [UUID: CompiledDelimiterSet]
    /// True when at least one enabled snippet uses `.custom(...)` delimiters (which may include
    /// word characters, so the boundary fast-path cannot skip word characters before lookup).
    private let hasCustomDelimiterSets: Bool
    /// Precompiled prefix-indexed matcher for structured parameterized triggers.
    public let parameterizedMatcher: ParameterizedTriggerMatcher
    /// Precompiled `LinearRegex` window-title and exec-path scope rules keyed by snippet ID.
    private let compiledScopeRules: [UUID: CompiledScopeRules]

    private struct CompiledRegexEntry {
        let snippet: SnippetModel
        let regex: LinearRegex
        let delimiterMode: ExpansionDelimiterMode
    }

    /// Precompiled linear-time regex triggers in library order, built once per snapshot.
    private let compiledRegexEntries: [CompiledRegexEntry]

    /// True when at least one valid, enabled, non-secret regex trigger is compiled in this snapshot.
    public var hasRegexTriggers: Bool { !compiledRegexEntries.isEmpty }

    /// Number of compiled regex triggers in this snapshot.
    public var compiledRegexCount: Int { compiledRegexEntries.count }

    /// Upper bound on regex triggers compiled into one snapshot. Every keystroke that misses the
    /// literal and parameterized tables runs each compiled regex over the (≤ 64-character) buffer
    /// on the `CGEventTap` thread, so the per-keystroke cost grows with this count;
    /// `AuditBenchmarkTests.testRegexTriggerKeystrokeCostAtTheSnapshotBound` pins it at the bound.
    public static let maxCompiledRegexTriggers = 32

    /// Enabled regex triggers past `maxCompiledRegexTriggers` (in library order). They never fire,
    /// and `EventTapEngine.silentNoExpandDiagnostics` names them rather than dropping them quietly.
    public let regexTriggersOverBudget: [String]

    /// Enabled regex triggers the linear engine refused (a hand-edited library can carry one the
    /// editor and importer would never write). They never fire, and diagnostics name them.
    public let uncompilableRegexTriggers: [String]

    /// Longest trigger the engine's fixed-capacity buffers can ever hold.
    /// Kept in sync with `EventTapEngine.maxBufferCapacity` / `LayoutBuffer.defaultMaxCount`.
    public static let matchableTriggerLimit = 64

    /// Keys a trigger is filed under: its final character, and the final character of its
    /// lowercased form.
    ///
    /// Both, because `lookup` folds the whole key with `lowercased()` and Unicode's default
    /// case conversion is not always character-by-character — Greek final sigma is the case
    /// that bites: `"ΑΣ".lowercased()` ends in `ς` while `"Σ".lowercased()` is `σ`. Filing
    /// under both spellings and probing with both means the fold can never lose a match; the
    /// only cost of the extra key is a dictionary lookup that would have happened anyway.
    private static func indexKeys(forTrigger trigger: String) -> [Character] {
        guard let raw = trigger.last else { return [] }
        guard let folded = trigger.lowercased().last, folded != raw else { return [raw] }
        return [raw, folded]
    }

    /// Keys to probe for a character sitting in the buffer. Mirror of `indexKeys`.
    private static func probeKeys(for character: Character) -> (Character, Character?) {
        let lowered = String(character).lowercased()
        guard lowered.count == 1, let folded = lowered.first, folded != character else {
            return (character, nil)
        }
        return (character, folded)
    }

    /// Builds both length indices. Lengths are distinct and descending so `match` can keep
    /// visiting candidates longest-first without sorting on the keystroke path.
    private static func makeLengthIndices(
        _ triggers: [(trigger: String, requiresWordBoundary: Bool)]
    ) -> (all: [Character: [Int]], boundary: [Character: [Int]]) {
        var all: [Character: Set<Int>] = [:]
        var boundary: [Character: Set<Int>] = [:]
        for entry in triggers {
            let length = entry.trigger.count
            for key in indexKeys(forTrigger: entry.trigger) {
                all[key, default: []].insert(length)
                if entry.requiresWordBoundary {
                    boundary[key, default: []].insert(length)
                }
            }
        }
        return (
            all.mapValues { $0.sorted(by: >) },
            boundary.mapValues { $0.sorted(by: >) }
        )
    }

    public init(
        snippets: [SnippetModel],
        parameterizedMatcher: ParameterizedTriggerMatcher? = nil,
        compiledScopeRules: [UUID: CompiledScopeRules]? = nil
    ) {
        let resolvedScopeRules = compiledScopeRules ?? CompiledScopeRules.buildTable(for: snippets)
        var exact: [String: SnippetModel] = [:]
        var insensitive: [String: SnippetModel] = [:]
        var exactVariants: [String: [SnippetModel]] = [:]
        var insensitiveVariants: [String: [SnippetModel]] = [:]
        var overlong: [String] = []
        var scoped = false
        var maxLen = 0
        var compiledDelimiters: [UUID: CompiledDelimiterSet] = [:]
        var hasCustomDelimiters = false
        var regexEntries: [CompiledRegexEntry] = []
        var overBudgetRegex: [String] = []
        var uncompilableRegex: [String] = []
        var literalTriggers: [(trigger: String, requiresWordBoundary: Bool)] = []
        for snippet in snippets where snippet.enabled && snippet.isTypedTriggerExpandable {
            if snippet.hasAnyScope {
                scoped = true
            }
            // Parameterized triggers are matched by `parameterizedMatcher`, never as literal keys.
            if snippet.isParameterizedTrigger {
                if snippet.triggerKeyword.count > AbbreviationMatcher.matchableTriggerLimit {
                    overlong.append(snippet.triggerKeyword)
                }
                continue
            }
            let delimiterSet = snippet.resolvedDelimiterSet
            if delimiterSet != .allNonWord {
                compiledDelimiters[snippet.id] = CompiledDelimiterSet(delimiterSet)
                if case .custom = delimiterSet { hasCustomDelimiters = true }
            }
            if snippet.isRegexTrigger {
                guard !snippet.isSecret else { continue }
                guard regexEntries.count < Self.maxCompiledRegexTriggers else {
                    overBudgetRegex.append(snippet.triggerKeyword)
                    continue
                }
                switch LinearRegex.compile(
                    pattern: snippet.triggerKeyword,
                    caseInsensitive: !snippet.isCaseSensitive
                ) {
                case .success(let compiled):
                    regexEntries.append(CompiledRegexEntry(
                        snippet: snippet,
                        regex: compiled,
                        delimiterMode: snippet.resolvedDelimiterMode
                    ))
                case .failure:
                    uncompilableRegex.append(snippet.triggerKeyword)
                }
                continue
            }
            for trigger in snippet.allTriggers {
                let length = trigger.count
                maxLen = max(maxLen, length)
                if length > AbbreviationMatcher.matchableTriggerLimit {
                    overlong.append(trigger)
                }
                literalTriggers.append((trigger, snippet.resolvedDelimiterMode(forTrigger: trigger).requiresDelimiter))
                if snippet.isCaseSensitive {
                    // First wins on exact collisions (stable earlier-list preference).
                    if exact[trigger] == nil {
                        exact[trigger] = snippet
                        exactVariants[trigger] = [snippet]
                    } else if !(exactVariants[trigger]?.contains(where: { $0.id == snippet.id }) ?? false) {
                        exactVariants[trigger, default: []].append(snippet)
                    }
                } else {
                    let key = trigger.lowercased()
                    if insensitive[key] == nil {
                        insensitive[key] = snippet
                        insensitiveVariants[key] = [snippet]
                    } else if !(insensitiveVariants[key]?.contains(where: { $0.id == snippet.id }) ?? false) {
                        insensitiveVariants[key, default: []].append(snippet)
                    }
                }
            }
        }
        self.maxLength = maxLen
        self.exact = exact
        self.insensitive = insensitive
        // Only keep the collision lists — single-entry buckets are answered from `exact` /
        // `insensitive` directly.
        let filteredExactVariants = exactVariants.filter { $0.value.count > 1 }
        let filteredInsensitiveVariants = insensitiveVariants.filter { $0.value.count > 1 }
        let hasCrossTableOverlap = exact.keys.contains { insensitive[$0.lowercased()] != nil }
        let hasCollisions = !filteredExactVariants.isEmpty
            || !filteredInsensitiveVariants.isEmpty
            || hasCrossTableOverlap
        self.exactVariants = filteredExactVariants
        self.insensitiveVariants = filteredInsensitiveVariants
        self.hasAnyCollisions = hasCollisions
        if hasCollisions {
            var order: [UUID: Int] = [:]
            order.reserveCapacity(snippets.count)
            for (index, snippet) in snippets.enumerated() where order[snippet.id] == nil {
                order[snippet.id] = index
            }
            self.libraryOrder = order
        } else {
            self.libraryOrder = [:]
        }
        self.hasAppScopedSnippets = scoped
        self.overlongTriggers = overlong
        let indices = Self.makeLengthIndices(literalTriggers)
        self.lengthsByFinalCharacter = indices.all
        self.boundaryLengthsByFinalCharacter = indices.boundary
        self.compiledDelimiterSets = compiledDelimiters
        self.hasCustomDelimiterSets = hasCustomDelimiters
        self.compiledScopeRules = resolvedScopeRules
        self.compiledRegexEntries = regexEntries
        self.regexTriggersOverBudget = overBudgetRegex
        self.uncompilableRegexTriggers = uncompilableRegex
        self.parameterizedMatcher = parameterizedMatcher ?? ParameterizedTriggerMatcher(
            snippets: snippets,
            compiledScopeRules: resolvedScopeRules
        )
    }

    public init(maxLength: Int, exact: [String: SnippetModel], insensitive: [String: SnippetModel]) {
        let isScoped: (SnippetModel) -> Bool = { snippet in
            snippet.hasAnyScope
        }
        let scopedExact = exact.values.contains(where: isScoped)
        let scopedInsensitive = insensitive.values.contains(where: isScoped)

        let limit = AbbreviationMatcher.matchableTriggerLimit
        var overlong: [String] = []
        var compiledDelimiters: [UUID: CompiledDelimiterSet] = [:]
        var hasCustomDelimiters = false
        for snippet in exact.values {
            if snippet.triggerKeyword.count > limit {
                overlong.append(snippet.triggerKeyword)
            }
            let delimiterSet = snippet.resolvedDelimiterSet
            if delimiterSet != .allNonWord {
                compiledDelimiters[snippet.id] = CompiledDelimiterSet(delimiterSet)
                if case .custom = delimiterSet { hasCustomDelimiters = true }
            }
        }
        for snippet in insensitive.values {
            if snippet.triggerKeyword.count > limit {
                overlong.append(snippet.triggerKeyword)
            }
            let delimiterSet = snippet.resolvedDelimiterSet
            if delimiterSet != .allNonWord {
                compiledDelimiters[snippet.id] = CompiledDelimiterSet(delimiterSet)
                if case .custom = delimiterSet { hasCustomDelimiters = true }
            }
        }

        self.maxLength = maxLength
        self.exact = exact
        self.insensitive = insensitive
        self.exactVariants = [:]
        self.insensitiveVariants = [:]
        self.hasAnyCollisions = exact.keys.contains { insensitive[$0.lowercased()] != nil }
        self.libraryOrder = [:]
        self.hasAppScopedSnippets = scopedExact || scopedInsensitive
        self.overlongTriggers = overlong
        // This initializer is handed the tables directly, so the trigger a snippet is filed
        // under is the dictionary key rather than `snippet.triggerKeyword` — they can differ
        // (the insensitive table is keyed lowercased), and the index has to cover both or a
        // hand-built matcher would silently stop matching.
        var triggers: [(trigger: String, requiresWordBoundary: Bool)] = []
        for (key, snippet) in exact {
            let needsDelimiter = snippet.resolvedDelimiterMode(forTrigger: key).requiresDelimiter
            triggers.append((key, needsDelimiter))
            if key != snippet.triggerKeyword {
                triggers.append((snippet.triggerKeyword, snippet.resolvedDelimiterMode.requiresDelimiter))
            }
        }
        for (key, snippet) in insensitive {
            let needsDelimiter = snippet.resolvedDelimiterMode(forTrigger: key).requiresDelimiter
            triggers.append((key, needsDelimiter))
            if key != snippet.triggerKeyword {
                triggers.append((snippet.triggerKeyword, snippet.resolvedDelimiterMode.requiresDelimiter))
            }
        }
        let indices = Self.makeLengthIndices(triggers)
        self.lengthsByFinalCharacter = indices.all
        self.boundaryLengthsByFinalCharacter = indices.boundary
        self.compiledDelimiterSets = compiledDelimiters
        self.hasCustomDelimiterSets = hasCustomDelimiters
        self.compiledScopeRules = CompiledScopeRules.buildTable(
            for: Array(exact.values) + Array(insensitive.values)
        )
        self.compiledRegexEntries = []
        self.regexTriggersOverBudget = []
        self.uncompilableRegexTriggers = []
        self.parameterizedMatcher = .empty
    }

    /// Evaluates whether `character` is a valid trailing delimiter for `snippet` without allocating.
    /// An active per-app `ExpansionPolicy` override takes precedence over snippet and group defaults.
    private func isDelimiter(
        _ character: Character,
        for snippet: SnippetModel,
        override compiledOverride: CompiledDelimiterSet? = nil
    ) -> Bool {
        if let compiledOverride {
            return compiledOverride.contains(character)
        }
        if compiledDelimiterSets.isEmpty {
            return !Self.isWordCharacter(character)
        }
        if let compiled = compiledDelimiterSets[snippet.id] {
            return compiled.contains(character)
        }
        return !Self.isWordCharacter(character)
    }

    /// Unicode word character: letter, number, or underscore.
    public static func isWordCharacter(_ c: Character) -> Bool {
        c.isLetter || c.isNumber || c == "_"
    }

    /// §2.3: single lookup taking an already-built key.
    ///
    /// The old signature took `([Character], Range<Int>)` and was called with the *identical*
    /// range two or three times per loop iteration, allocating a fresh `String` plus a fresh
    /// `lowercased()` copy every time — up to 6 allocations × 64 iterations per keystroke.
    /// Callers now build the key once per iteration and the lowercase copy is only made when the
    /// case-sensitive table misses.
    private func lookup(_ key: String, scopeContext: ScopeMatchContext) -> SnippetModel? {
        guard hasAppScopedSnippets else {
            if let snippet = exact[key] { return snippet }
            return insensitive[key.lowercased()]
        }
        return lookupAppScoped(key, scopeContext: scopeContext)
    }

    /// §4.4: same precedence as the fast path (exact before insensitive), but a snippet that does
    /// not apply to the frontmost app / window title / browser URL is skipped rather than shadowing
    /// the ones that do.
    private func lookupAppScoped(_ key: String, scopeContext: ScopeMatchContext) -> SnippetModel? {
        if let variants = exactVariants[key] {
            if let hit = variants.first(where: { $0.appliesTo(context: scopeContext, compiledScope: compiledScopeRules[$0.id]) }) {
                return hit
            }
        } else if let snippet = exact[key],
                  snippet.appliesTo(context: scopeContext, compiledScope: compiledScopeRules[snippet.id]) {
            return snippet
        }

        let lowered = key.lowercased()
        if let variants = insensitiveVariants[lowered] {
            if let hit = variants.first(where: { $0.appliesTo(context: scopeContext, compiledScope: compiledScopeRules[$0.id]) }) {
                return hit
            }
        } else if let snippet = insensitive[lowered],
                  snippet.appliesTo(context: scopeContext, compiledScope: compiledScopeRules[snippet.id]) {
            return snippet
        }
        return nil
    }

    /// Multi-candidate lookup used only when `hasAnyCollisions` is `true`. Collects every in-scope
    /// snippet from `exactVariants`, `exact`, `insensitiveVariants`, and `insensitive` satisfying
    /// `matchesRule`, deduplicated by `snippet.id` in library order.
    private func lookupAll(
        _ key: String,
        scopeContext: ScopeMatchContext,
        matchesRule: (SnippetModel) -> Bool
    ) -> [SnippetModel] {
        var found: [SnippetModel] = []
        var seenIDs: Set<UUID> = []
        var hadExact = false
        var hadInsensitive = false

        func consider(_ snippet: SnippetModel, fromExact: Bool) {
            guard !seenIDs.contains(snippet.id) else { return }
            if hasAppScopedSnippets,
               !snippet.appliesTo(context: scopeContext, compiledScope: compiledScopeRules[snippet.id]) {
                return
            }
            guard matchesRule(snippet) else { return }
            seenIDs.insert(snippet.id)
            found.append(snippet)
            if fromExact {
                hadExact = true
            } else {
                hadInsensitive = true
            }
        }

        if !exactVariants.isEmpty, let variants = exactVariants[key] {
            for snippet in variants {
                consider(snippet, fromExact: true)
            }
        } else if let snippet = exact[key] {
            consider(snippet, fromExact: true)
        }

        let lowered = key.lowercased()
        if !insensitiveVariants.isEmpty, let variants = insensitiveVariants[lowered] {
            for snippet in variants {
                consider(snippet, fromExact: false)
            }
        } else if let snippet = insensitive[lowered] {
            consider(snippet, fromExact: false)
        }

        if hadExact, hadInsensitive, found.count > 1, !libraryOrder.isEmpty {
            found.sort { lhs, rhs in
                (libraryOrder[lhs.id] ?? Int.max) < (libraryOrder[rhs.id] ?? Int.max)
            }
        }
        return found
    }

    /// The snippets sharing `key` that fire under this keystroke's rule, primary first.
    ///
    /// With the conflict picker off, the snippet `lookup` answers for `key` (case-sensitive before
    /// case-insensitive, then library order) decides alone, as it did before the picker existed: if its
    /// delimiter rule does not fire here, a duplicate with another rule does not fire in its place.
    /// The rest stay in the list so a failed URL verification can still fall back to them.
    /// `picksConflicts` is only asked when the two answers differ.
    private func collisionHits(
        _ key: String,
        scopeContext: ScopeMatchContext,
        picksConflicts: () -> Bool,
        fires: (SnippetModel) -> Bool
    ) -> [SnippetModel] {
        let hits = lookupAll(key, scopeContext: scopeContext, matchesRule: fires)
        guard let first = hits.first else { return hits }
        let owner = lookup(key, scopeContext: scopeContext)
        if owner?.id == first.id || picksConflicts() { return hits }
        guard let owner, fires(owner) else { return [] }
        return [owner] + hits.filter { $0.id != owner.id }
    }

    /// Trigger lengths worth testing when a trigger would end at `character`, descending and
    /// capped at `atMost`.
    ///
    /// Returns the stored slice directly when nothing needs dropping, so the overwhelmingly
    /// common keystroke — one that ends no trigger at all — costs one or two dictionary
    /// lookups and no allocation.
    private func candidateLengths(
        endingAt character: Character,
        in index: [Character: [Int]],
        atMost limit: Int
    ) -> [Int] {
        guard limit > 0 else { return [] }
        let (raw, folded) = Self.probeKeys(for: character)
        let primary = index[raw]
        let secondary = folded.flatMap { index[$0] }

        func capped(_ lengths: [Int]) -> ArraySlice<Int> {
            // Descending, so everything too long sits at the front.
            var start = lengths.startIndex
            while start < lengths.endIndex && lengths[start] > limit { start += 1 }
            return lengths[start...]
        }

        switch (primary, secondary) {
        case (nil, nil):
            return []
        case let (lengths?, nil), let (nil, lengths?):
            let slice = capped(lengths)
            return slice.count == lengths.count ? lengths : Array(slice)
        case let (first?, second?):
            // Two spellings of the same final character (Greek final sigma and friends). Merge
            // descending and drop duplicates so the caller still sees each length once.
            var merged: [Int] = []
            merged.reserveCapacity(first.count + second.count)
            var i = capped(first).startIndex, j = capped(second).startIndex
            while i < first.endIndex || j < second.endIndex {
                let a = i < first.endIndex ? first[i] : Int.min
                let b = j < second.endIndex ? second[j] : Int.min
                let next = Swift.max(a, b)
                if a == next { i += 1 }
                if b == next { j += 1 }
                merged.append(next)
            }
            return merged
        }
    }

    /// Finds the longest trigger at the buffer suffix that satisfies firing rules.
    ///
    /// §2.3: this is the real implementation. It takes `[Character]` so the event-tap callback can
    /// hand over its ring buffer contents directly instead of building a `String` that this
    /// method would immediately convert back with `Array(buffer)`.
    ///
    /// §4.4: `bundleID` is the cached frontmost app. `nil` means "unknown", which only matches
    /// snippets that are not restricted to a specific app list.
    public func match(characters chars: [Character], bundleID: String? = nil) -> AbbreviationMatch? {
        match(characters: chars, scopeContext: ScopeMatchContext(bundleID: bundleID))
    }

    /// Finds the longest trigger at the buffer suffix that satisfies firing rules and `scopeContext`
    /// (bundle ID, window title, and browser URL).
    ///
    /// `picksConflicts` says whether the runtime conflict picker is on; it chooses how snippets
    /// sharing a trigger are resolved (see `collisionHits`).
    public func match(
        characters chars: [Character],
        scopeContext: ScopeMatchContext,
        picksConflicts: () -> Bool = { true }
    ) -> AbbreviationMatch? {
        guard !chars.isEmpty,
              maxLength > 0 || !parameterizedMatcher.isEmpty || !compiledRegexEntries.isEmpty
        else { return nil }
        let n = chars.count
        let policyOverride = scopeContext.expansionPolicyOverride
        let compiledOverrideDelimiterSet = scopeContext.compiledDelimiterSetOverride
            ?? policyOverride.map { CompiledDelimiterSet($0.delimiterSet) }
        let overrideHasCustomDelimiters: Bool
        if case .custom? = policyOverride?.delimiterSet {
            overrideHasCustomDelimiters = true
        } else {
            overrideHasCustomDelimiters = false
        }

        if maxLength > 0 {
            let upper = min(maxLength, n)

            // Only lengths whose trigger could end at the buffer's last character are worth a
            // `String`. Rules (1) and (2) end the trigger on the character just typed; rule (3)
            // treats that character as the terminator and ends the trigger one earlier.
            let suffixLengths: [Int]
            if let policyOverride, policyOverride.delimiterMode.requiresDelimiter {
                suffixLengths = []
            } else {
                suffixLengths = candidateLengths(
                    endingAt: chars[n - 1],
                    in: lengthsByFinalCharacter,
                    atMost: upper
                )
            }
            let boundaryLengths: [Int]
            if n >= 2 {
                if let policyOverride {
                    if policyOverride.delimiterMode.requiresDelimiter {
                        // A per-app override can require a delimiter even for triggers normally
                        // `.immediate`, so probe all trigger lengths rather than only those
                        // statically requiring a delimiter.
                        boundaryLengths = candidateLengths(
                            endingAt: chars[n - 2],
                            in: lengthsByFinalCharacter,
                            atMost: min(maxLength, n - 1)
                        )
                    } else {
                        boundaryLengths = []
                    }
                } else {
                    boundaryLengths = candidateLengths(
                        endingAt: chars[n - 2],
                        in: boundaryLengthsByFinalCharacter,
                        atMost: min(maxLength, n - 1)
                    )
                }
            } else {
                boundaryLengths = []
            }

            // Merge both descending lists so candidates are still visited longest-first — a rule (3)
            // match of length L must keep beating a rule (1)/(2) match of length L-1, exactly as it
            // did when a single loop walked every length.
            var suffixCursor = 0
            var boundaryCursor = 0
            while suffixCursor < suffixLengths.count || boundaryCursor < boundaryLengths.count {
                let suffixCandidate = suffixCursor < suffixLengths.count ? suffixLengths[suffixCursor] : Int.min
                let boundaryCandidate = boundaryCursor < boundaryLengths.count ? boundaryLengths[boundaryCursor] : Int.min
                let len = Swift.max(suffixCandidate, boundaryCandidate)
                let trySuffix = suffixCandidate == len
                let tryBoundary = boundaryCandidate == len
                if trySuffix { suffixCursor += 1 }
                if tryBoundary { boundaryCursor += 1 }

                let start = n - len
                // (1) Immediate mode (bare-word or punctuation-started) — fire as soon as trigger ends.
                if trySuffix {
                    let suffixKey = String(chars[start..<n])
                    if hasAnyCollisions {
                        let hits = collisionHits(
                            suffixKey, scopeContext: scopeContext, picksConflicts: picksConflicts
                        ) { snippet in
                            let effectiveMode = policyOverride?.delimiterMode
                                ?? snippet.resolvedDelimiterMode(forTrigger: suffixKey)
                            return effectiveMode == .immediate
                        }
                        if let primary = hits.first {
                            let effectiveMode = policyOverride?.delimiterMode
                                ?? primary.resolvedDelimiterMode(forTrigger: suffixKey)
                            let needsURL = hits.contains {
                                $0.requiresDeferredURLVerification(for: scopeContext)
                            }
                            return AbbreviationMatch(
                                snippet: primary,
                                backspaces: len,
                                terminator: "",
                                triggerLength: len,
                                matchedText: suffixKey,
                                needsURLVerification: needsURL,
                                effectiveDelimiterMode: effectiveMode,
                                additionalCandidates: hits.count > 1 ? Array(hits.dropFirst()) : []
                            )
                        }
                    } else if let snippet = lookup(suffixKey, scopeContext: scopeContext) {
                        let effectiveMode = policyOverride?.delimiterMode
                            ?? snippet.resolvedDelimiterMode(forTrigger: suffixKey)
                        if effectiveMode == .immediate {
                            return AbbreviationMatch(
                                snippet: snippet,
                                backspaces: len,
                                terminator: "",
                                triggerLength: len,
                                matchedText: suffixKey,
                                needsURLVerification: snippet.requiresDeferredURLVerification(for: scopeContext),
                                effectiveDelimiterMode: effectiveMode
                            )
                        }
                    }
                }

                // (2) Delimiter mode (.keepDelimiter / .abandonDelimiter) for both bare-word and
                // punctuation-started triggers → [<left-boundary>]<trigger><delimiter>.
                // Bare-word triggers require a left non-word boundary (or start of buffer);
                // punctuation-started triggers already carry their own leading boundary.
                let abbrevEnd = n - 1
                let abbrevStart = abbrevEnd - len
                if tryBoundary, abbrevStart >= 0 {
                    let startsWithWord = Self.isWordCharacter(chars[abbrevStart])
                    let leftBoundaryOK = !startsWithWord
                        || abbrevStart == 0
                        || !Self.isWordCharacter(chars[abbrevStart - 1])
                    let trailingChar = chars[abbrevEnd]
                    if leftBoundaryOK,
                       hasCustomDelimiterSets || overrideHasCustomDelimiters || !Self.isWordCharacter(trailingChar) {
                        let innerKey = String(chars[abbrevStart..<abbrevEnd])
                        if hasAnyCollisions {
                            let hits = collisionHits(
                                innerKey, scopeContext: scopeContext, picksConflicts: picksConflicts
                            ) { snippet in
                                let effectiveMode = policyOverride?.delimiterMode
                                    ?? snippet.resolvedDelimiterMode(forTrigger: innerKey)
                                return effectiveMode.requiresDelimiter
                                    && isDelimiter(trailingChar, for: snippet, override: compiledOverrideDelimiterSet)
                            }
                            if let primary = hits.first {
                                let effectiveMode = policyOverride?.delimiterMode
                                    ?? primary.resolvedDelimiterMode(forTrigger: innerKey)
                                let terminator = String(trailingChar)
                                let needsURL = hits.contains {
                                    $0.requiresDeferredURLVerification(for: scopeContext)
                                }
                                return AbbreviationMatch(
                                    snippet: primary,
                                    backspaces: len + terminator.count,
                                    terminator: terminator,
                                    triggerLength: len,
                                    matchedText: innerKey,
                                    needsURLVerification: needsURL,
                                    effectiveDelimiterMode: effectiveMode,
                                    additionalCandidates: hits.count > 1 ? Array(hits.dropFirst()) : []
                                )
                            }
                        } else if let snippet = lookup(innerKey, scopeContext: scopeContext) {
                            let effectiveMode = policyOverride?.delimiterMode
                                ?? snippet.resolvedDelimiterMode(forTrigger: innerKey)
                            if effectiveMode.requiresDelimiter,
                               isDelimiter(trailingChar, for: snippet, override: compiledOverrideDelimiterSet) {
                                let terminator = String(trailingChar)
                                return AbbreviationMatch(
                                    snippet: snippet,
                                    backspaces: len + terminator.count,
                                    terminator: terminator,
                                    triggerLength: len,
                                    matchedText: innerKey,
                                    needsURLVerification: snippet.requiresDeferredURLVerification(for: scopeContext),
                                    effectiveDelimiterMode: effectiveMode
                                )
                            }
                        }
                    }
                }
            }
        }

        // (3) Structured parameterized triggers — always delimiter-terminated and prefix-indexed.
        if !parameterizedMatcher.isEmpty,
           let parameterized = parameterizedMatcher.match(characters: chars, scopeContext: scopeContext) {
            return parameterized
        }
        // (4) Linear-time regex triggers, in library order, only after every structured form missed.
        if !compiledRegexEntries.isEmpty {
            return matchRegex(
                characters: chars,
                scopeContext: scopeContext,
                compiledOverrideDelimiterSet: compiledOverrideDelimiterSet
            )
        }
        return nil
    }

    /// Evaluates compiled linear-time regex triggers in library order after literal triggers miss.
    /// Enforces `AppScoped`, `resolvedDelimiterMode`, and `CompiledDelimiterSet` filtering.
    private func matchRegex(
        characters chars: [Character],
        scopeContext: ScopeMatchContext,
        compiledOverrideDelimiterSet: CompiledDelimiterSet? = nil
    ) -> AbbreviationMatch? {
        let n = chars.count
        let overrideMode = scopeContext.expansionPolicyOverride?.delimiterMode
        for entry in compiledRegexEntries {
            guard entry.snippet.appliesTo(context: scopeContext, compiledScope: compiledScopeRules[entry.snippet.id]) else { continue }
            let needsURLVerification = entry.snippet.requiresDeferredURLVerification(for: scopeContext)
            let effectiveMode = overrideMode ?? entry.delimiterMode
            if effectiveMode == .immediate {
                if let hit = entry.regex.matchSuffix(in: chars, endIndex: n) {
                    let len = hit.endIndex - hit.startIndex
                    return AbbreviationMatch(
                        snippet: entry.snippet,
                        backspaces: len,
                        terminator: "",
                        triggerLength: len,
                        matchedText: hit.matchedText,
                        captures: hit.captures,
                        needsURLVerification: needsURLVerification,
                        effectiveDelimiterMode: effectiveMode
                    )
                }
            } else {
                guard n >= 2 else { continue }
                let trailingChar = chars[n - 1]
                guard isDelimiter(trailingChar, for: entry.snippet, override: compiledOverrideDelimiterSet) else { continue }
                // The left word boundary depends only on where a match starts, so it filters start
                // positions inside the single PikeVM pass: a refused earliest start no longer hides
                // a later admissible one (e.g. "pre#12" still finds "#12" for `(?:re)?#\d+`).
                let hit = entry.regex.matchSuffix(in: chars, endIndex: n - 1) { start in
                    !Self.isWordCharacter(chars[start])
                        || start == 0
                        || !Self.isWordCharacter(chars[start - 1])
                }
                if let hit {
                    let len = hit.endIndex - hit.startIndex
                    let terminator = String(trailingChar)
                    return AbbreviationMatch(
                        snippet: entry.snippet,
                        backspaces: len + terminator.count,
                        terminator: terminator,
                        triggerLength: len,
                        matchedText: hit.matchedText,
                        captures: hit.captures,
                        needsURLVerification: needsURLVerification,
                        effectiveDelimiterMode: effectiveMode
                    )
                }
            }
        }
        return nil
    }

    /// String-based shim kept for existing callers and tests. Prefer `match(characters:)` on the
    /// keystroke path — this allocates an extra `[Character]` copy.
    public func match(buffer: String) -> AbbreviationMatch? {
        match(characters: Array(buffer), bundleID: nil)
    }

    /// String-based shim with §4.4 app scoping.
    public func match(buffer: String, bundleID: String?) -> AbbreviationMatch? {
        match(characters: Array(buffer), bundleID: bundleID)
    }
}

// MARK: - Case propagation

/// Enhancement plan 1.4: the case a typed trigger asks the expansion to take (`sig` / `Sig` /
/// `SIG` → as written / first letter upper / all upper).
///
/// The rule is Espanso's `calculate_casing_style` (espanso/src/cli/worker/engine/process/
/// middleware/render/mod.rs), so an imported `propagate_case: true` match behaves as it did there:
/// only the first two letters of the trigger as typed are read, and anything that is not a letter
/// (the `:` of `:sig`, digits) is skipped.
///
/// * first two letters upper → `.allUpper`;
/// * first letter upper, second lower → `.firstUpper`;
/// * exactly one letter, upper → `.allUpper` (Espanso's default `uppercase_style`);
/// * first letter lower — including mixed triggers such as `sIG` — or no letter at all →
///   `.asWritten`.
public enum TriggerCaseShape: Equatable {
    case asWritten
    case firstUpper
    case allUpper

    public static func of(typedTrigger: String) -> TriggerCaseShape {
        var letters = typedTrigger.lazy.filter(\.isLetter).makeIterator()
        guard let first = letters.next(), first.isUppercase else { return .asWritten }
        guard let second = letters.next() else { return .allUpper }
        return second.isUppercase ? .allUpper : .firstUpper
    }

    /// The shape an expansion takes. Only a case-insensitive snippet that opted in propagates: a
    /// case-sensitive trigger matches one spelling, so its case carries no request. A match whose
    /// trigger cannot be reconstructed (physical Hangul) keeps the text as written.
    public static func forExpansion(of snippet: SnippetModel, typedTrigger: String?) -> TriggerCaseShape {
        guard snippet.propagateCase, !snippet.isCaseSensitive, let typedTrigger else { return .asWritten }
        return of(typedTrigger: typedTrigger)
    }
}