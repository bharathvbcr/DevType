// Adapted from SnipKey Kit (MIT) — Copyright 2026 SnipKey contributors

import Foundation

/// A revision is meaningful only inside the library that owns it. Callers without that
/// identity use a complete content fingerprint, including the metadata returned in each hit.
struct SearchLibraryStamp: Hashable {
    let value: UInt64
    let libraryID: UUID?
    let localeID: String?

    static func resolve(groups: [SnippetGroup], includeDisabled: Bool,
                        revision: UInt64?, libraryID: UUID?, locale: Locale?) -> Self {
        if let revision, let libraryID {
            return Self(value: revision, libraryID: libraryID, localeID: locale?.identifier)
        }
        return Self(value: SnippetSearch.fingerprint(of: groups, includeDisabled: includeDisabled),
                    libraryID: nil, localeID: locale?.identifier)
    }
}

/// Field a search term matched in. §4.7: `group` used to be display-only.
public enum SearchField: String, Equatable, Hashable, CaseIterable {
    case trigger
    case title
    case group
    /// A curated search term from `SnippetModel.tags`. Carries no highlight ranges: a hit
    /// belongs to one of several tags, and the highlight table is keyed by field, not by which
    /// tag matched. `evaluate` drops range-less fields, so nothing renders.
    case tag
    case content
}

/// §4.7: where a query matched, so the UI can highlight instead of showing a flat string.
///
/// `ranges` are **Character (grapheme) offsets into the original, unfolded field text**, not
/// UTF-16 offsets — the index folds diacritics and width, which can change length, so offsets are
/// mapped back through a per-character origin table. Use `SnippetSearch.utf16Ranges(_:in:)` to
/// convert for `NSAttributedString`.
public struct SearchHighlight: Equatable {
    public let field: SearchField
    public let ranges: [Range<Int>]

    public init(field: SearchField, ranges: [Range<Int>]) {
        self.field = field
        self.ranges = ranges
    }
}

public struct SearchHit: Identifiable, Equatable {
    public let snippet: SnippetModel
    public let groupID: UUID
    public let groupName: String
    public let score: Int
    /// §4.7: match ranges for highlighting. Empty when built through the legacy initializer.
    public let highlights: [SearchHighlight]
    /// True when the snippet or its group is excluded by the active `ScopeMatchContext`.
    public let isOutOfScope: Bool
    /// Composed effective trigger resolved through `SnippetGroupTree` (matches `.trigger` highlight offsets).
    public let effectiveTrigger: String
    /// All unique composed effective triggers (primary + aliases) resolved through `SnippetGroupTree`.
    public let effectiveTriggers: [String]

    public var id: UUID { snippet.id }

    public init(snippet: SnippetModel, groupID: UUID, groupName: String, score: Int) {
        self.init(
            snippet: snippet,
            groupID: groupID,
            groupName: groupName,
            score: score,
            highlights: [],
            isOutOfScope: false,
            effectiveTrigger: snippet.triggerKeyword,
            effectiveTriggers: snippet.allTriggers
        )
    }

    public init(
        snippet: SnippetModel,
        groupID: UUID,
        groupName: String,
        score: Int,
        highlights: [SearchHighlight],
        isOutOfScope: Bool = false,
        effectiveTrigger: String? = nil,
        effectiveTriggers: [String]? = nil
    ) {
        let resolvedPrimary = effectiveTrigger ?? snippet.triggerKeyword
        self.snippet = snippet
        self.groupID = groupID
        self.groupName = groupName
        self.score = score
        self.highlights = highlights
        self.isOutOfScope = isOutOfScope
        self.effectiveTrigger = resolvedPrimary
        if let effectiveTriggers {
            self.effectiveTriggers = Self.deduplicatedNonEmpty(effectiveTriggers)
        } else if effectiveTrigger == nil {
            self.effectiveTriggers = Self.deduplicatedNonEmpty(snippet.allTriggers)
        } else {
            let fallbackAliases = snippet.triggerAliases.isEmpty ? [] : Array(snippet.allTriggers.dropFirst())
            self.effectiveTriggers = Self.deduplicatedNonEmpty([resolvedPrimary] + fallbackAliases)
        }
    }

    private static func deduplicatedNonEmpty(_ triggers: [String]) -> [String] {
        var result: [String] = []
        var seen: Set<String> = []
        for trigger in triggers {
            let trimmed = trigger.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seen.insert(trimmed).inserted else { continue }
            result.append(trimmed)
        }
        return result
    }
}

// MARK: - Folded text

/// §4.7: A string folded for matching, plus the map back to original character offsets.
///
/// Folding uses `[.diacriticInsensitive, .caseInsensitive, .widthInsensitive]` so `résumé`
/// matches `resume` and full-width `ｓｉｇ` matches `sig`. Folding can change length (ligatures),
/// so the origin table exists to keep highlight ranges pointing at real characters.
struct FoldedText {
    /// Folded characters used for matching.
    let characters: [Character]
    /// `characters[i]` came from original character index `origin[i]`.
    let origin: [Int]
    let originalCount: Int

    static let foldingOptions: String.CompareOptions = [
        .diacriticInsensitive, .caseInsensitive, .widthInsensitive,
    ]

    static let empty = FoldedText(characters: [], origin: [], originalCount: 0)

    var isEmpty: Bool { characters.isEmpty }

    static func fold(_ text: String, locale: Locale?) -> FoldedText {
        guard !text.isEmpty else { return .empty }
        let folded = text.folding(options: foldingOptions, locale: locale)
        let foldedCharacters = Array(folded)
        let originalCharacters = Array(text)

        // Fast path: folding was 1:1 (true for ASCII and for every common accented Latin letter).
        if foldedCharacters.count == originalCharacters.count {
            return FoldedText(
                characters: foldedCharacters,
                origin: Array(0..<foldedCharacters.count),
                originalCount: originalCharacters.count
            )
        }

        // Slow path: rebuild character-by-character so offsets stay mappable.
        var characters: [Character] = []
        var origin: [Int] = []
        characters.reserveCapacity(foldedCharacters.count)
        origin.reserveCapacity(foldedCharacters.count)
        for (index, character) in originalCharacters.enumerated() {
            for piece in String(character).folding(options: foldingOptions, locale: locale) {
                characters.append(piece)
                origin.append(index)
            }
        }
        return FoldedText(characters: characters, origin: origin, originalCount: originalCharacters.count)
    }

    /// Maps folded ranges back to original character ranges, merging anything that becomes
    /// adjacent after mapping.
    func originalRanges(_ ranges: [Range<Int>]) -> [Range<Int>] {
        var mapped: [Range<Int>] = []
        for range in ranges {
            guard range.lowerBound >= 0, range.upperBound <= origin.count, !range.isEmpty else { continue }
            let lower = origin[range.lowerBound]
            let upper = origin[range.upperBound - 1] + 1
            guard lower < upper else { continue }
            if let last = mapped.last, last.upperBound >= lower {
                mapped[mapped.count - 1] = last.lowerBound..<Swift.max(last.upperBound, upper)
            } else {
                mapped.append(lower..<upper)
            }
        }
        return mapped
    }
}

// MARK: - Index

/// §2.8: Precomputed, normalized search fields.
///
/// The old scorer called `lowercased()` on the trigger, the title **and the full
/// `replacementText`** for every snippet on every keystroke — roughly 500 KB of allocation per
/// typed character at 1000 snippets. The index is built once per library revision and reused.
public struct SnippetSearchIndex {

    /// Cap on how much snippet body is indexed. Body matches are the weakest signal and a
    /// 100 KB snippet should not cost 100 KB of folding on every library change.
    public static let maxIndexedBodyCharacters = 2_000

    struct TriggerVariant {
        let effectiveTrigger: String
        let trigger: FoldedText
        /// Trigger with leading sigils (`:`, `~`, `;`) removed, so `sig` finds `:sig`.
        let bareTrigger: FoldedText
        /// Offset of `bareTrigger` inside the original trigger, for highlight mapping.
        let bareTriggerOffset: Int
    }

    struct Entry {
        let snippet: SnippetModel
        let groupID: UUID
        let groupName: String
        let groupEnabled: Bool
        let effectiveTrigger: String

        let trigger: FoldedText
        /// Trigger with leading sigils (`:`, `~`, `;`) removed, so `sig` finds `:sig`.
        let bareTrigger: FoldedText
        /// Offset of `bareTrigger` inside the original trigger, for highlight mapping.
        let bareTriggerOffset: Int
        /// All effective triggers for this snippet (primary first, followed by aliases), folded
        /// onto this single entry so Quick Search returns at most one hit per snippet UUID.
        let triggerVariants: [TriggerVariant]
        let title: FoldedText
        let group: FoldedText
        /// Folded `SnippetModel.tags`. Both interchange formats DevType speaks call these
        /// search terms — Espanso imports `search_terms:` into them and `SnippetExporter`
        /// writes them back out under that name — so searching them is what the field is for.
        let tags: [FoldedText]
        let body: FoldedText

        /// Folded indices where a word starts in `title`, and the initials at those positions.
        let titleWordStarts: [Int]
        let titleInitials: [Character]
    }

    let entries: [Entry]
    let stamp: SearchLibraryStamp
    /// Separates caller-owned indices too, including differently folded locales.
    let cacheID: UUID
    /// Cheap content fingerprint; the cached index is rebuilt when this changes.
    /// Identifies the library this index was built from. Either a `SnippetStore` revision
    /// (cheap, exact) or a content fingerprint (for callers holding groups from nowhere in
    /// particular) — `stampIsRevision` says which, so the two numbering schemes can never be
    /// mistaken for each other in a cache key.
    public let fingerprint: UInt64
    public let stampIsRevision: Bool
    public let includesDisabled: Bool

    public var count: Int { entries.count }
}

// MARK: - Search

public enum SnippetSearch {

    public enum QueryIssue: Error, Equatable {
        case tooLong
        case tooManyTerms
        case incompleteFilter

        public func message(loc: LocalizationManager = .shared) -> String {
            switch self {
            case .tooLong: return loc.s("search.issue.tooLong")
            case .tooManyTerms: return loc.s("search.issue.tooManyTerms", SnippetSearch.maximumQueryTerms)
            case .incompleteFilter: return loc.s("search.issue.incompleteFilter")
            }
        }
    }

    /// Uses the same parser as matching so presentation cannot approve a partial query.
    public static func queryIssue(for query: String) -> QueryIssue? {
        if case .failure(let issue) = tokenize(query) { return issue }
        return nil
    }

    // MARK: Cached index (§2.8)

    private static let cacheLock = UnfairLock()
    /// One slot per `includeDisabled` value. A single slot meant two callers that disagreed
    /// about disabled snippets — the palette and the manager — evicted each other and paid a
    /// full rebuild on every alternation.
    private static var cachedIndices: [Bool: SnippetSearchIndex] = [:]

    private struct QueryCacheKey: Hashable {
        let query: String
        let indexID: UUID
        let limit: Int?
        /// Non-nil only for personalised results. The caller vouches that this revision names
        /// the state its boost closure reads, so a changed revision is a different key.
        var boostRevision: UInt64?
        /// Names whose state `boostRevision` counts, so two callers that happen to share a
        /// revision number can never share a ranking.
        var boostSource: ObjectIdentifier?
    }

    /// What the last full or narrowed scan matched, so a query that only extends it can
    /// re-evaluate those entries instead of the whole index. One slot: typing is sequential,
    /// and the slot holds at most one index's worth of integers.
    private struct NarrowingSlot {
        let indexID: UUID
        let terms: [QueryTerm]
        let entryIndices: [Int]
    }

    private static var narrowingSlot: NarrowingSlot?

    private static var queryCache: [QueryCacheKey: [SearchHit]] = [:]
    /// FIFO order as a ring: the previous `Array` was drained with `removeFirst()`, an O(n)
    /// memmove on every eviction.
    private static var queryCacheKeys: [QueryCacheKey?] = []
    private static var queryCacheHead = 0
    private static let maxQueryCacheEntries = 128

    /// Hash every returned field; equal-length edits and delivery-policy changes matter too.
    /// Store-backed callers avoid this work by supplying both identity and revision.
    public static func fingerprint(of groups: [SnippetGroup], includeDisabled: Bool) -> UInt64 {
        #if DEBUG
        fingerprintCallLock.lock()
        fingerprintCallCountForTesting += 1
        fingerprintCallLock.unlock()
        #endif
        var hasher = Hasher()
        hasher.combine(includeDisabled)
        hasher.combine(groups)
        return UInt64(bitPattern: Int64(hasher.finalize()))
    }

    /// Builds a normalized index. Callers that hold a library for a while can keep this and pass
    /// it to `run(query:index:limit:boost:)`; `run(query:in:…)` caches one internally.
    /// - Parameter revision: a `SnippetStore.libraryRevision`, when the caller has one. Supplying
    ///   it replaces the content fingerprint — which hashes every group and snippet — with a
    ///   counter comparison.
    public static func makeIndex(
        for groups: [SnippetGroup],
        includeDisabled: Bool = true,
        locale: Locale? = Locale.current,
        revision: UInt64? = nil,
        libraryID: UUID? = nil
    ) -> SnippetSearchIndex {
        makeIndex(
            for: groups,
            includeDisabled: includeDisabled,
            locale: locale,
            stamp: SearchLibraryStamp.resolve(groups: groups, includeDisabled: includeDisabled,
                                             revision: revision, libraryID: libraryID, locale: locale)
        )
    }

    /// Builds with a stamp the caller has already resolved.
    ///
    /// `index(for:)` computes the stamp to check the cache and would otherwise pay for a second
    /// identical content hash whenever the cache missed — the exact cost this whole path exists
    /// to avoid, just moved one line down.
    private static func makeIndex(
        for groups: [SnippetGroup],
        includeDisabled: Bool,
        locale: Locale?,
        stamp: SearchLibraryStamp
    ) -> SnippetSearchIndex {
        let tree = SnippetGroupTree(groups: groups)
        var entries: [SnippetSearchIndex.Entry] = []
        for group in groups {
            let effectiveGroupEnabled = tree.resolvedRules(for: group.id)?.effectiveEnabled ?? group.enabled
            let groupFolded = FoldedText.fold(group.name, locale: locale)
            for snippet in group.snippets {
                if !includeDisabled && !(snippet.enabled && effectiveGroupEnabled) { continue }

                let resolvedTriggers = tree.effectiveTriggers(for: snippet, in: group.id)
                let effectiveList = resolvedTriggers.isEmpty
                    ? [tree.effectiveTrigger(for: snippet, in: group.id)]
                    : resolvedTriggers
                let variants = effectiveList.map { makeTriggerVariant($0, locale: locale) }
                let primary = variants[0]
                let title = snippet.displayTitle
                let titleFolded = FoldedText.fold(title, locale: locale)
                let wordStarts = wordStartIndices(in: titleFolded.characters)
                let body = indexedBodyText(snippet.replacementText)

                entries.append(SnippetSearchIndex.Entry(
                    snippet: snippet,
                    groupID: group.id,
                    groupName: group.name,
                    groupEnabled: effectiveGroupEnabled,
                    effectiveTrigger: primary.effectiveTrigger,
                    trigger: primary.trigger,
                    bareTrigger: primary.bareTrigger,
                    bareTriggerOffset: primary.bareTriggerOffset,
                    triggerVariants: variants,
                    title: titleFolded,
                    group: groupFolded,
                    tags: snippet.tags.map { FoldedText.fold($0, locale: locale) },
                    body: FoldedText.fold(body, locale: locale),
                    titleWordStarts: wordStarts,
                    titleInitials: wordStarts.map { titleFolded.characters[$0] }
                ))
            }
        }
        return SnippetSearchIndex(
            entries: entries,
            stamp: stamp,
            cacheID: UUID(),
            fingerprint: stamp.value,
            stampIsRevision: stamp.libraryID != nil,
            includesDisabled: includeDisabled
        )
    }

    private static func index(
        for groups: [SnippetGroup],
        includeDisabled: Bool,
        revision: UInt64?,
        libraryID: UUID?
    ) -> SnippetSearchIndex {
        // A revision comparison is O(1); the fingerprint hashes every snippet's id, trigger,
        // title, tags and timestamp — 627 µs at 2,000 snippets, paid on every keystroke to
        // discover the library had not changed.
        let stamp = SearchLibraryStamp.resolve(groups: groups, includeDisabled: includeDisabled,
                                              revision: revision, libraryID: libraryID, locale: .current)

        cacheLock.lock()
        if let cached = cachedIndices[includeDisabled],
           cached.stamp == stamp {
            cacheLock.unlock()
            return cached
        }
        cacheLock.unlock()

        let fresh = makeIndex(
            for: groups,
            includeDisabled: includeDisabled,
            locale: Locale.current,
            stamp: stamp
        )
        cacheLock.lock()
        cachedIndices[includeDisabled] = fresh
        // Results computed against the library we just replaced can never be served again —
        // their key no longer matches any live index — but nothing used to remove them, so
        // they sat pinning `SnippetModel` copies (replacement text included) until FIFO
        // eviction pushed them out 128 queries later.
        pruneQueryCacheLocked()
        cacheLock.unlock()
        return fresh
    }

    /// Drops query results whose stamp belongs to no live index. Caller holds `cacheLock`.
    private static func pruneQueryCacheLocked() {
        let live = Set(cachedIndices.values.map(\.cacheID))
        if let slot = narrowingSlot, !live.contains(slot.indexID) { narrowingSlot = nil }
        guard !queryCache.isEmpty else { return }
        queryCache = queryCache.filter { key, _ in
            live.contains(key.indexID)
        }
        // Rebuild the eviction ring from the survivors, oldest first.
        var survivors: [QueryCacheKey?] = []
        survivors.reserveCapacity(queryCache.count)
        var seen: Set<QueryCacheKey> = []
        for slot in queryCacheHead..<queryCacheKeys.count {
            guard let key = queryCacheKeys[slot], queryCache[key] != nil else { continue }
            // A key re-inserted after an earlier eviction can appear twice; keep the newest.
            if seen.insert(key).inserted { survivors.append(key) }
        }
        queryCacheKeys = survivors
        queryCacheHead = 0
    }

    #if DEBUG
    private static let fingerprintCallLock = UnfairLock()
    /// How many times the whole-library content hash has been computed. Debug-only, so a caller
    /// that supplies a revision can be proven not to pay it.
    private static var fingerprintCallCountForTesting = 0

    static func resetFingerprintCountForTesting() {
        fingerprintCallLock.lock()
        fingerprintCallCountForTesting = 0
        fingerprintCallLock.unlock()
    }

    static var fingerprintCountForTesting: Int {
        fingerprintCallLock.lock()
        defer { fingerprintCallLock.unlock() }
        return fingerprintCallCountForTesting
    }

    private static var evaluationCallCountForTesting = 0

    /// How many index entries have been scored. A query that narrows the previous one must
    /// score only that query's hits, not the library.
    static var evaluationCountForTesting: Int {
        fingerprintCallLock.lock()
        defer { fingerprintCallLock.unlock() }
        return evaluationCallCountForTesting
    }

    static func resetEvaluationCountForTesting() {
        fingerprintCallLock.lock()
        evaluationCallCountForTesting = 0
        fingerprintCallLock.unlock()
    }
    #endif

    /// Live query-cache entry count. Test seam for the pruning and bounding rules.
    static var cachedQueryCountForTesting: Int {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        return queryCache.count
    }

    /// Backing size of the eviction ring, which must not grow without bound.
    static var queryCacheRingSizeForTesting: Int {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        return queryCacheKeys.count
    }

    /// Drops the cached index. Only needed by tests and by "the library moved" handling.
    public static func invalidateIndexCache() {
        cacheLock.lock()
        cachedIndices.removeAll(keepingCapacity: false)
        queryCache.removeAll(keepingCapacity: false)
        queryCacheKeys.removeAll(keepingCapacity: false)
        queryCacheHead = 0
        narrowingSlot = nil
        cacheLock.unlock()
    }

    // MARK: Resource Governance

    /// Registers `SnippetSearch`'s static index and query caches with `ResourceGovernor`.
    @discardableResult
    public static func registerWithResourceGovernor(_ governor: ResourceGovernor = .shared) -> UUID {
        governor.register(
            name: "SnippetSearch",
            onPressure: { level in handleMemoryPressure(level) },
            metrics: { resourceCacheMetrics() }
        )
    }

    /// Drops folded search indices, query-result cache, and narrowing state on memory pressure.
    public static func handleMemoryPressure(
        _ level: ResourceGovernor.MemoryPressureLevel
    ) -> ResourceGovernor.EvictionOutcome {
        guard level != .normal else {
            return ResourceGovernor.EvictionOutcome(
                participantName: "SnippetSearch",
                evictedItems: 0,
                reclaimedBytesEstimate: 0,
                skippedReason: "normal"
            )
        }

        let (evictedCount, reclaimedBytes): (Int, Int) = cacheLock.withLock {
            let indexCount = cachedIndices.count
            let queryCount = queryCache.count
            let narrowingCount = narrowingSlot == nil ? 0 : 1
            let estimated = estimateCacheBytesLocked()
            cachedIndices.removeAll(keepingCapacity: false)
            queryCache.removeAll(keepingCapacity: false)
            queryCacheKeys.removeAll(keepingCapacity: false)
            queryCacheHead = 0
            narrowingSlot = nil
            return (indexCount + queryCount + narrowingCount, estimated)
        }

        return ResourceGovernor.EvictionOutcome(
            participantName: "SnippetSearch",
            evictedItems: evictedCount,
            reclaimedBytesEstimate: reclaimedBytes,
            skippedReason: evictedCount == 0 ? "already-empty" : nil
        )
    }

    /// Privacy-safe aggregate metrics for `SnippetSearch` caches (counts only, zero snippet text).
    public static func resourceCacheMetrics() -> ResourceGovernor.ParticipantMetrics {
        cacheLock.withLock {
            let indexCount = cachedIndices.count
            let indexedEntries = cachedIndices.values.reduce(0) { $0 + $1.count }
            let queryCount = queryCache.count
            let estimatedBytes = estimateCacheBytesLocked()
            let state = "indices=\(indexCount) entries=\(indexedEntries) queries=\(queryCount)"
            return ResourceGovernor.ParticipantMetrics(
                name: "SnippetSearch",
                itemCount: indexCount + queryCount,
                estimatedBytes: estimatedBytes,
                state: state
            )
        }
    }

    /// Rough byte estimate for folded character/origin arrays and cached query hits. Caller holds `cacheLock`.
    private static func estimateCacheBytesLocked() -> Int {
        var bytes = 0
        for index in cachedIndices.values {
            for entry in index.entries {
                let charCount = entry.trigger.characters.count
                    + entry.bareTrigger.characters.count
                    + entry.title.characters.count
                    + entry.group.characters.count
                    + entry.body.characters.count
                    + entry.tags.reduce(0) { $0 + $1.characters.count }
                // Each FoldedText stores [Character] (~16 B) + [Int] (8 B) per character.
                bytes = Saturating.adding(bytes, charCount * 24)
            }
        }
        bytes = Saturating.adding(bytes, queryCache.count * 256)
        if let slot = narrowingSlot {
            bytes = Saturating.adding(bytes, slot.entryIndices.count * MemoryLayout<Int>.stride)
        }
        return bytes
    }

    // MARK: Entry points

    /// Existing entry point, unchanged signature.
    public static func run(
        query: String,
        in groups: [SnippetGroup],
        includeDisabled: Bool = true,
        limit: Int? = nil,
        revision: UInt64? = nil,
        libraryID: UUID? = nil
    ) -> [SearchHit] {
        run(
            query: query,
            in: groups,
            includeDisabled: includeDisabled,
            limit: limit,
            boost: nil,
            revision: revision,
            libraryID: libraryID
        )
    }

    /// §4.5/§4.7: ranked search with an optional usage boost.
    ///
    /// `boost` keeps `SnippetSearch` independent of `SnippetStore` / `UsageStatsStore` — pass
    /// `UsageStatsStore.shared.rankBoost(for:)` (or `SnippetStore.usageCount(forSnippetID:)`
    /// scaled) from the call site. The boost is additive and small by design, so a frequently
    /// used snippet re-orders ties without ever outranking an exact trigger match.
    public static func run(
        query: String,
        in groups: [SnippetGroup],
        includeDisabled: Bool = true,
        limit: Int? = nil,
        boost: ((UUID) -> Int)?,
        boostRevision: UInt64? = nil,
        boostSource: ObjectIdentifier? = nil,
        revision: UInt64? = nil,
        libraryID: UUID? = nil
    ) -> [SearchHit] {
        run(
            query: query,
            index: index(for: groups, includeDisabled: includeDisabled, revision: revision, libraryID: libraryID),
            limit: limit,
            boost: boost,
            boostRevision: boostRevision,
            boostSource: boostSource
        )
    }

    /// Searches a caller-owned index.
    ///
    /// Personalised results are cached only when the caller supplies both `boostRevision` and
    /// `boostSource`: together they vouch that the boost closure's output is a pure function of
    /// that object's state at that revision. A revision alone cannot — another caller's closure
    /// may carry the same number over different counts.
    public static func run(
        query: String,
        index: SnippetSearchIndex,
        limit: Int? = nil,
        boost: ((UUID) -> Int)? = nil,
        boostRevision: UInt64? = nil,
        boostSource: ObjectIdentifier? = nil
    ) -> [SearchHit] {
        if let limit, limit <= 0 { return [] }
        // Same bound `tokenize` enforces, checked first so a cached answer for the trimmed text
        // can never be served for a raw query that is itself over the limit.
        guard query.utf8.count <= maximumQueryUTF8Bytes else { return [] }
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }

        if let boost {
            // Cache lexical work independently of personalization. A closure's identity and
            // state cannot be inferred, so personalised results are cached only when the caller
            // names the object the closure reads and that object's revision.
            let boostedKey: QueryCacheKey? = {
                guard let boostRevision, let boostSource else { return nil }
                return QueryCacheKey(query: trimmed, indexID: index.cacheID, limit: limit,
                                     boostRevision: boostRevision, boostSource: boostSource)
            }()
            if let boostedKey, let cached = cachedResult(for: boostedKey) { return cached }
            let base = run(query: trimmed, index: index, limit: nil)
            let result = ranked(base.map { hit in
                SearchHit(
                    snippet: hit.snippet,
                    groupID: hit.groupID,
                    groupName: hit.groupName,
                    score: Saturating.adding(hit.score, max(0, boost(hit.id))),
                    highlights: hit.highlights,
                    isOutOfScope: hit.isOutOfScope,
                    effectiveTrigger: hit.effectiveTrigger,
                    effectiveTriggers: hit.effectiveTriggers
                )
            }, limit: limit)
            if let boostedKey { storeResult(result, for: boostedKey) }
            return result
        }

        let cacheKey = QueryCacheKey(query: trimmed, indexID: index.cacheID, limit: limit, boostRevision: nil, boostSource: nil)
        if let cached = cachedResult(for: cacheKey) { return cached }

        // Tokenize the text the cache is keyed on. Raw text differs from it inside an unclosed
        // quote (`"i ` is the literal "i "), so tokenizing `query` let `"i ` be served the
        // cached answer for `"i`, and made boosted and unboosted runs disagree.
        guard case .success(let terms) = tokenize(trimmed, locale: index.stamp.localeID.map { Locale(identifier: $0) }) else { return [] }
        guard !terms.isEmpty else { return [] }

        cacheLock.lock()
        let slot = narrowingSlot
        cacheLock.unlock()
        let candidates: [Int]?
        if let slot, slot.indexID == index.cacheID, isNarrowing(slot.terms, to: terms) {
            candidates = slot.entryIndices
        } else {
            candidates = nil
        }

        var hits: [SearchHit] = []
        var matched: [Int] = []
        var evaluated = 0
        func consider(_ position: Int) {
            evaluated += 1
            let entry = index.entries[position]
            guard let evaluation = evaluate(entry: entry, terms: terms) else { return }
            matched.append(position)
            hits.append(SearchHit(
                snippet: entry.snippet,
                groupID: entry.groupID,
                groupName: entry.groupName,
                score: evaluation.score,
                highlights: evaluation.highlights,
                effectiveTrigger: evaluation.matchedTrigger ?? entry.effectiveTrigger,
                effectiveTriggers: entry.triggerVariants.map(\.effectiveTrigger)
            ))
        }
        if let candidates {
            for position in candidates { consider(position) }
        } else {
            for position in index.entries.indices { consider(position) }
        }
        #if DEBUG
        fingerprintCallLock.lock()
        evaluationCallCountForTesting += evaluated
        fingerprintCallLock.unlock()
        #endif

        let result = ranked(hits, limit: limit)
        cacheLock.lock()
        narrowingSlot = NarrowingSlot(indexID: index.cacheID, terms: terms, entryIndices: matched)
        cacheLock.unlock()
        storeResult(result, for: cacheKey)
        return result
    }

    /// True when every entry that matches `new` is guaranteed to have matched `old`.
    ///
    /// Holds for AND-ed positive terms where each old term is a prefix of the new term at the
    /// same position (more terms only add constraints): every matcher tier is a prefix, substring
    /// or subsequence test, and a longer needle satisfying one implies the shorter needle does.
    /// Exclusions and `is:` states run the other way or ignore the text, so they never narrow.
    private static func isNarrowing(_ old: [QueryTerm], to new: [QueryTerm]) -> Bool {
        guard !old.isEmpty, new.count >= old.count else { return false }
        guard old.allSatisfy({ !$0.excluded && $0.state == nil }),
              new.allSatisfy({ !$0.excluded && $0.state == nil }) else { return false }
        for (previous, next) in zip(old, new) {
            guard previous.field == next.field, previous.literal == next.literal,
                  next.text.starts(with: previous.text) else { return false }
        }
        return true
    }

    private static func cachedResult(for key: QueryCacheKey) -> [SearchHit]? {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        return queryCache[key]
    }

    private static func storeResult(_ result: [SearchHit], for cacheKey: QueryCacheKey) {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        if queryCache[cacheKey] != nil { return }
        if queryCache.count >= maxQueryCacheEntries {
            // Walk forward past keys a prune already dropped until one real eviction lands.
            while queryCacheHead < queryCacheKeys.count {
                let candidate = queryCacheKeys[queryCacheHead]
                queryCacheKeys[queryCacheHead] = nil
                queryCacheHead += 1
                if let candidate, queryCache.removeValue(forKey: candidate) != nil { break }
            }
            // Reclaim the consumed prefix once it dominates the buffer, so the ring cannot
            // grow without bound. Amortised to one compaction per `maxQueryCacheEntries`
            // insertions rather than an O(n) memmove on every eviction.
            if queryCacheHead >= maxQueryCacheEntries {
                queryCacheKeys.removeFirst(queryCacheHead)
                queryCacheHead = 0
            }
        }
        queryCache[cacheKey] = result
        queryCacheKeys.append(cacheKey)
    }

    /// Same order as comparing `uuidString`s (fixed-width uppercase hex, so lexicographic order
    /// is byte order) without allocating two strings per comparison.
    private static func uuidPrecedes(_ lhs: UUID, _ rhs: UUID) -> Bool {
        withUnsafeBytes(of: lhs.uuid) { a in
            withUnsafeBytes(of: rhs.uuid) { b in a.lexicographicallyPrecedes(b) }
        }
    }

    private static func ranked(_ hits: [SearchHit], limit: Int?) -> [SearchHit] {
        // `String.count` walks graphemes; take each trigger's length once instead of up to four
        // times per comparison. The ordering is unchanged.
        let keyed = hits.map { (hit: $0, triggerLength: $0.snippet.triggerKeyword.count) }
        let hits = keyed.sorted { lhs, rhs in
            let a = lhs.hit, b = rhs.hit
            if a.score != b.score { return a.score > b.score }
            if lhs.triggerLength != rhs.triggerLength {
                return lhs.triggerLength < rhs.triggerLength
            }
            // Identical triggers are `.orderedSame` by definition; skip the locale-aware compare.
            if a.snippet.triggerKeyword != b.snippet.triggerKeyword {
                let order = a.snippet.triggerKeyword.localizedCaseInsensitiveCompare(b.snippet.triggerKeyword)
                if order != .orderedSame { return order == .orderedAscending }
            }
            if a.id != b.id { return uuidPrecedes(a.id, b.id) }
            return uuidPrecedes(a.groupID, b.groupID)
        }.map { $0.hit }

        let result: [SearchHit]
        if let limit, hits.count > limit {
            result = Array(hits.prefix(limit))
        } else {
            result = hits
        }

        return result
    }

    /// Body text as searched — capped at `maxIndexedBodyCharacters` exactly like
    /// `makeIndex`, so the legacy shim and the index path agree on huge snippets:
    /// same matches, same scores, and no unbounded folding work per call.
    private static func indexedBodyText(_ body: String) -> String {
        String(body.prefix(SnippetSearchIndex.maxIndexedBodyCharacters))
    }

    private static func makeTriggerVariant(
        _ trigger: String,
        locale: Locale?
    ) -> SnippetSearchIndex.TriggerVariant {
        let sigilCount = leadingSigilCount(of: trigger)
        let bare = String(trigger.dropFirst(sigilCount))
        return SnippetSearchIndex.TriggerVariant(
            effectiveTrigger: trigger,
            trigger: FoldedText.fold(trigger, locale: locale),
            bareTrigger: FoldedText.fold(bare, locale: locale),
            bareTriggerOffset: sigilCount
        )
    }

    /// Legacy single-snippet scorer, kept as a shim. Returns `nil` when the snippet does not
    /// match at all.
    public static func score(snippet: SnippetModel, needle: String, groupName: String = "", groupEnabled: Bool = true) -> Int? {
        guard case .success(let terms) = tokenize(needle) else { return nil }
        guard !terms.isEmpty else { return nil }
        let rawTriggers = snippet.allTriggers
        let triggerList = rawTriggers.isEmpty ? [snippet.triggerKeyword] : rawTriggers
        let variants = triggerList.map { makeTriggerVariant($0, locale: Locale.current) }
        let primary = variants[0]
        let entry = SnippetSearchIndex.Entry(
            snippet: snippet,
            groupID: UUID(),
            groupName: groupName,
            groupEnabled: groupEnabled,
            effectiveTrigger: primary.effectiveTrigger,
            trigger: primary.trigger,
            bareTrigger: primary.bareTrigger,
            bareTriggerOffset: primary.bareTriggerOffset,
            triggerVariants: variants,
            title: FoldedText.fold(snippet.displayTitle, locale: Locale.current),
            group: FoldedText.fold(groupName, locale: Locale.current),
            tags: snippet.tags.map { FoldedText.fold($0, locale: Locale.current) },
            body: FoldedText.fold(indexedBodyText(snippet.replacementText), locale: Locale.current),
            titleWordStarts: [],
            titleInitials: []
        )
        return evaluate(entry: entry, terms: terms)?.score
    }

    /// Converts highlight ranges (character offsets) to `NSRange`s for `NSAttributedString`.
    public static func utf16Ranges(_ ranges: [Range<Int>], in text: String) -> [NSRange] {
        guard !ranges.isEmpty else { return [] }
        let characters = Array(text)
        var result: [NSRange] = []
        for range in ranges {
            guard range.lowerBound >= 0, range.upperBound <= characters.count, !range.isEmpty else { continue }
            let prefix = String(characters[0..<range.lowerBound])
            let slice = String(characters[range.lowerBound..<range.upperBound])
            result.append(NSRange(location: prefix.utf16.count, length: slice.utf16.count))
        }
        return result
    }

    // MARK: Scoring

    private struct Evaluation {
        var score: Int
        var highlights: [SearchHighlight]
        var matchedTrigger: String?
    }

    /// Multi-term queries are AND: every term must match somewhere. The reported score is the
    /// average per-term score, so "email work" stays comparable to "email".
    private static func evaluate(entry: SnippetSearchIndex.Entry, terms: [QueryTerm]) -> Evaluation? {
        var total = 0
        var positiveCount = 0
        var highlightsByField: [SearchField: [Range<Int>]] = [:]
        var matchedTrigger: String?
        var bestTriggerScore = Int.min

        for term in terms {
            let match = match(entry: entry, term: term)
            if term.excluded {
                if match != nil { return nil }
                continue
            }
            guard let best = match else { return nil }
            positiveCount += 1
            total += best.score
            if best.field == .trigger {
                let candidateTrigger = best.matchedTrigger ?? entry.effectiveTrigger
                if matchedTrigger == nil || matchedTrigger == candidateTrigger {
                    matchedTrigger = candidateTrigger
                    bestTriggerScore = max(bestTriggerScore, best.score)
                    highlightsByField[.trigger, default: []].append(contentsOf: best.ranges)
                } else if best.score > bestTriggerScore {
                    matchedTrigger = candidateTrigger
                    bestTriggerScore = best.score
                    highlightsByField[.trigger] = best.ranges
                }
            } else {
                highlightsByField[best.field, default: []].append(contentsOf: best.ranges)
            }
        }

        let highlights = SearchField.allCases.compactMap { field -> SearchHighlight? in
            guard let ranges = highlightsByField[field], !ranges.isEmpty else { return nil }
            return SearchHighlight(field: field, ranges: mergeRanges(ranges))
        }
        return Evaluation(
            score: positiveCount == 0 ? 0 : total / positiveCount,
            highlights: highlights,
            matchedTrigger: matchedTrigger
        )
    }

    private struct QueryTerm {
        let text: [Character]
        let field: SearchField?
        let state: String?
        let literal: Bool
        let excluded: Bool
    }

    private static func match(entry: SnippetSearchIndex.Entry, term: QueryTerm) -> FieldMatch? {
        if let state = term.state {
            let matches: Bool
            switch state {
            case "enabled": matches = entry.snippet.enabled && entry.groupEnabled
            case "disabled": matches = !entry.snippet.enabled || !entry.groupEnabled
            case "secret": matches = entry.snippet.isSecret
            case "image": matches = entry.snippet.isImageSnippet
            case "ai": matches = !entry.snippet.aiTransform.isEmpty
            case "text": matches = !entry.snippet.isSecret && !entry.snippet.isImageSnippet && entry.snippet.aiTransform.isEmpty
            default: matches = false
            }
            return matches ? FieldMatch(score: 0, field: .tag, ranges: []) : nil
        }
        if !term.literal && term.field == nil && !term.excluded {
            return bestMatch(entry: entry, term: term.text)
        }
        // Explicit filters and exclusions are literal, never fuzzy. A negative term should
        // not unexpectedly remove a row merely because its letters form a subsequence.
        if term.field == nil || term.field == .trigger {
            for variant in entry.triggerVariants {
                if let range = firstOccurrence(of: term.text, in: variant.trigger.characters) {
                    return FieldMatch(
                        score: 1_000,
                        field: .trigger,
                        ranges: variant.trigger.originalRanges([range]),
                        matchedTrigger: variant.effectiveTrigger
                    )
                }
            }
        }
        let fields: [(SearchField, FoldedText)] = [
            (.title, entry.title), (.group, entry.group), (.content, entry.body)
        ]
        for (field, text) in fields where term.field == nil || term.field == field {
            if let range = firstOccurrence(of: term.text, in: text.characters) {
                return FieldMatch(score: 600, field: field, ranges: text.originalRanges([range]))
            }
        }
        if term.field == nil || term.field == .tag,
           entry.tags.contains(where: { firstOccurrence(of: term.text, in: $0.characters) != nil }) {
            return FieldMatch(score: 600, field: .tag, ranges: [])
        }
        return nil
    }

    private struct FieldMatch {
        let score: Int
        let field: SearchField
        let ranges: [Range<Int>]
        var matchedTrigger: String?
    }

    private static func bestDirectTriggerMatch(
        variants: [SnippetSearchIndex.TriggerVariant],
        term: [Character]
    ) -> FieldMatch? {
        var best: FieldMatch?
        for variant in variants {
            var candidate: FieldMatch?
            if !variant.trigger.isEmpty {
                let haystack = variant.trigger.characters
                if haystack == term {
                    candidate = FieldMatch(
                        score: 1000,
                        field: .trigger,
                        ranges: [0..<variant.trigger.originalCount],
                        matchedTrigger: variant.effectiveTrigger
                    )
                } else if haystack.starts(with: term) {
                    candidate = FieldMatch(
                        score: 900,
                        field: .trigger,
                        ranges: variant.trigger.originalRanges([0..<term.count]),
                        matchedTrigger: variant.effectiveTrigger
                    )
                }
            }
            if candidate == nil, !variant.bareTrigger.isEmpty {
                let bare = variant.bareTrigger.characters
                let offset = variant.bareTriggerOffset
                if bare == term {
                    candidate = FieldMatch(
                        score: 980,
                        field: .trigger,
                        ranges: [offset..<(offset + variant.bareTrigger.originalCount)],
                        matchedTrigger: variant.effectiveTrigger
                    )
                } else if bare.starts(with: term) {
                    let mapped = variant.bareTrigger.originalRanges([0..<term.count])
                    candidate = FieldMatch(
                        score: 880,
                        field: .trigger,
                        ranges: shift(mapped, by: offset),
                        matchedTrigger: variant.effectiveTrigger
                    )
                }
            }
            if candidate == nil, let range = firstOccurrence(of: term, in: variant.trigger.characters) {
                candidate = FieldMatch(
                    score: 700,
                    field: .trigger,
                    ranges: variant.trigger.originalRanges([range]),
                    matchedTrigger: variant.effectiveTrigger
                )
            }
            if let candidate {
                if let current = best {
                    if candidate.score > current.score {
                        best = candidate
                    }
                } else {
                    best = candidate
                }
                if candidate.score == 1000 { break }
            }
        }
        return best
    }

    private static func bestMatch(entry: SnippetSearchIndex.Entry, term: [Character]) -> FieldMatch? {
        // 1. Trigger (primary and aliases) — the strongest signal, exact-first.
        if let triggerMatch = bestDirectTriggerMatch(variants: entry.triggerVariants, term: term) {
            return triggerMatch
        }

        // 2. Title (label / name).
        if !entry.title.isEmpty {
            if entry.title.characters.starts(with: term) {
                return FieldMatch(score: 620, field: .title, ranges: entry.title.originalRanges([0..<term.count]))
            }
            if let range = firstOccurrence(of: term, in: entry.title.characters) {
                return FieldMatch(score: 500, field: .title, ranges: entry.title.originalRanges([range]))
            }
            // Acronym: "cw" finds "Clear Warnings" (Alfred / Raycast style).
            if term.count >= 2, entry.titleInitials.starts(with: term) {
                let ranges = entry.titleWordStarts.prefix(term.count).map { $0..<($0 + 1) }
                return FieldMatch(score: 470, field: .title, ranges: entry.title.originalRanges(Array(ranges)))
            }
        }

        // 3. Tags. Above the group name because a tag is a deliberate statement about this
        // one snippet, where a group is an organisational bucket its neighbours share.
        for tag in entry.tags where !tag.isEmpty {
            let characters = tag.characters
            if characters == term {
                return FieldMatch(score: 560, field: .tag, ranges: [])
            }
            if characters.starts(with: term) {
                return FieldMatch(score: 520, field: .tag, ranges: [])
            }
        }
        for tag in entry.tags where !tag.isEmpty {
            if firstOccurrence(of: term, in: tag.characters) != nil {
                return FieldMatch(score: 440, field: .tag, ranges: [])
            }
        }

        // 4. Group name — §4.7: previously display-only.
        if !entry.group.isEmpty {
            if entry.group.characters.starts(with: term) {
                return FieldMatch(score: 420, field: .group, ranges: entry.group.originalRanges([0..<term.count]))
            }
            if let range = firstOccurrence(of: term, in: entry.group.characters) {
                return FieldMatch(score: 380, field: .group, ranges: entry.group.originalRanges([range]))
            }
        }

        // 5. Fuzzy subsequence on the trigger (primary and aliases) — `sgn` finds `:signature`.
        var bestFuzzyTrigger: FieldMatch?
        for variant in entry.triggerVariants {
            if let fuzzy = subsequenceMatch(term: term, in: variant.trigger.characters) {
                let candidate = FieldMatch(
                    score: 300 + fuzzy.bonus,
                    field: .trigger,
                    ranges: variant.trigger.originalRanges(fuzzy.ranges),
                    matchedTrigger: variant.effectiveTrigger
                )
                if let current = bestFuzzyTrigger {
                    if candidate.score > current.score {
                        bestFuzzyTrigger = candidate
                    }
                } else {
                    bestFuzzyTrigger = candidate
                }
            }
        }
        if let bestFuzzyTrigger {
            return bestFuzzyTrigger
        }
        if let fuzzy = subsequenceMatch(term: term, in: entry.title.characters) {
            return FieldMatch(
                score: 240 + fuzzy.bonus,
                field: .title,
                ranges: entry.title.originalRanges(fuzzy.ranges)
            )
        }

        // 6. Body, last and weakest.
        if let range = firstOccurrence(of: term, in: entry.body.characters) {
            return FieldMatch(score: 200, field: .content, ranges: entry.body.originalRanges([range]))
        }
        return nil
    }

    // MARK: Matching primitives

    /// Splits a query into folded terms. Whitespace separates AND-ed terms (§4.7).
    /// Most terms one query contributes. Every term is scanned against every indexed field of
    /// every snippet, so an unbounded term count makes a paste into the search field a
    /// library-sized amount of work on the keystroke path.
    static let maximumQueryTerms = 12

    public static let maximumQueryUTF8Bytes = 4_096

    private static func tokenize(_ query: String, locale: Locale? = .current) -> Result<[QueryTerm], QueryIssue> {
        // Reject overflow without decoding a partial scalar or dropping trailing constraints.
        guard query.utf8.prefix(maximumQueryUTF8Bytes + 1).count <= maximumQueryUTF8Bytes else {
            return .failure(.tooLong)
        }
        let characters = Array(query)
        var terms: [QueryTerm] = []
        var index = 0
        while index < characters.count {
            if characters[index].isWhitespace { index += 1; continue }
            let allowsExclusion = characters[index] == "-"
            let startsQuoted = characters[index] == "\"" || (allowsExclusion && index + 1 < characters.count && characters[index + 1] == "\"")
            var token = ""
            var quoted = false
            var hadQuote = false
            while index < characters.count {
                let character = characters[index]
                if character.isWhitespace && !quoted { break }
                if character == "\\", index + 1 < characters.count,
                   characters[index + 1] == "\"" || characters[index + 1] == "\\" {
                    index += 1
                    token.append(characters[index])
                } else if character == "\"" {
                    quoted.toggle()
                    hadQuote = true
                } else {
                    token.append(character)
                }
                index += 1
            }
            // A lone hyphen remains searchable; a leading hyphen on a term excludes it.
            let excluded = allowsExclusion && token.hasPrefix("-") && token.count > 1
            if excluded { token.removeFirst() }
            var field: SearchField?
            var state: String?
            if !startsQuoted, let colon = token.firstIndex(of: ":") {
                let name = String(token[..<colon]).lowercased()
                let value = String(token[token.index(after: colon)...])
                if name == "is" { state = value.lowercased(); token = value }
                else if let known = SearchField(rawValue: name) { field = known; token = value }
            }
            let folded = FoldedText.fold(token, locale: locale).characters
            // Neither a positive nor a negative incomplete filter may widen the result set.
            if folded.isEmpty {
                if state != nil || field != nil { return .failure(.incompleteFilter) }
                continue
            }
            guard terms.count < maximumQueryTerms else { return .failure(.tooManyTerms) }
            terms.append(QueryTerm(text: folded, field: field, state: state,
                                   literal: hadQuote, excluded: excluded))
        }
        return .success(terms)
    }

    private static func firstOccurrence(of needle: [Character], in haystack: [Character]) -> Range<Int>? {
        guard !needle.isEmpty, needle.count <= haystack.count else { return nil }
        let last = haystack.count - needle.count
        var start = 0
        while start <= last {
            var offset = 0
            while offset < needle.count, haystack[start + offset] == needle[offset] {
                offset += 1
            }
            if offset == needle.count { return start..<(start + needle.count) }
            start += 1
        }
        return nil
    }

    /// Greedy left-to-right subsequence match with adjacency / word-start bonuses.
    private static func subsequenceMatch(
        term: [Character],
        in haystack: [Character]
    ) -> (ranges: [Range<Int>], bonus: Int)? {
        guard term.count >= 2, !haystack.isEmpty, term.count <= haystack.count else { return nil }
        var ranges: [Range<Int>] = []
        var cursor = 0
        var bonus = 0
        var previous = -2

        for character in term {
            var found = -1
            var probe = cursor
            while probe < haystack.count {
                if haystack[probe] == character {
                    found = probe
                    break
                }
                probe += 1
            }
            guard found >= 0 else { return nil }

            if found == previous + 1 { bonus += 8 }
            if found == 0 {
                bonus += 12
            } else if !haystack[found - 1].isLetter && !haystack[found - 1].isNumber {
                bonus += 10
            }

            if let last = ranges.last, last.upperBound == found {
                ranges[ranges.count - 1] = last.lowerBound..<(found + 1)
            } else {
                ranges.append(found..<(found + 1))
            }
            previous = found
            cursor = found + 1
        }

        guard let first = ranges.first, let last = ranges.last else { return nil }
        let span = last.upperBound - first.lowerBound
        let tightness = Swift.max(0, 30 - (span - term.count))
        return (ranges, Swift.min(bonus + tightness, 60))
    }

    private static func wordStartIndices(in characters: [Character]) -> [Int] {
        var starts: [Int] = []
        var previousWasSeparator = true
        for (index, character) in characters.enumerated() {
            let isWord = character.isLetter || character.isNumber
            if isWord && previousWasSeparator { starts.append(index) }
            previousWasSeparator = !isWord
        }
        return starts
    }

    private static func leadingSigilCount(of trigger: String) -> Int {
        var count = 0
        for character in trigger {
            if character.isLetter || character.isNumber { break }
            count += 1
        }
        return count
    }

    private static func shift(_ ranges: [Range<Int>], by offset: Int) -> [Range<Int>] {
        ranges.map { ($0.lowerBound + offset)..<($0.upperBound + offset) }
    }

    private static func mergeRanges(_ ranges: [Range<Int>]) -> [Range<Int>] {
        let sorted = ranges.sorted { $0.lowerBound < $1.lowerBound }
        var merged: [Range<Int>] = []
        for range in sorted {
            if let last = merged.last, range.lowerBound <= last.upperBound {
                merged[merged.count - 1] = last.lowerBound..<Swift.max(last.upperBound, range.upperBound)
            } else {
                merged.append(range)
            }
        }
        return merged
    }
}
