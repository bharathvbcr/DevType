import Foundation

/// §2.1 / §2.4: Immutable `(snippets, matcher)` pair published as a single reference.
///
/// The event-tap callback used to build a fresh `AbbreviationMatcher` on **every keystroke**
/// (~2000 dictionary inserts + ~1000 string allocations per typed character at 1000 snippets,
/// inside a CGEventTap callback that macOS disables when it runs long).
///
/// The matcher is already an immutable value type, so the whole thing is built once in the
/// `snippets` setter and swapped in as a single class reference. The callback then only has to
/// copy one pointer out from under a tiny `os_unfair_lock` instead of holding a lock across a
/// full rebuild.
public final class SnippetMatchSnapshot {
    public let snippets: [SnippetModel]
    /// Precompiled prefix-indexed matcher for structured parameterized triggers (e.g. `:pr{num:digits}`).
    public let parameterizedMatcher: ParameterizedTriggerMatcher
    public let matcher: AbbreviationMatcher
    /// Prefix ambiguity, computed here for the same reason the matcher is: the keystroke path
    /// must never rebuild it. Lets the engine hold a match only when a longer trigger could
    /// still win, so unambiguous triggers keep firing with zero added latency.
    public let prefixIndex: TriggerPrefixIndex
    /// Nested `{{snippet:…}}` resolution, built here for the same reason the matcher is: the
    /// keystroke path must never rebuild it. The hand-written scan it replaces was linear in the
    /// library *per nested reference*, inside the tap callback.
    public let nestedResolver: NestedSnippetResolver
    /// Monotonic revision so observers can detect a swap without comparing arrays.
    public let revision: UInt64
    /// Supported browsers that have at least one enabled URL-scoped snippet in this snapshot.
    /// Empty when the user has zero URL-scoped snippets, ensuring zero Apple Events calls.
    public let urlScopedBrowsers: Set<BrowserURLBridge.SupportedBrowser>

    public var hasAnyURLScopedSnippets: Bool { !urlScopedBrowsers.isEmpty }

    /// True only when this snapshot contains at least one enabled URL-scoped snippet that could
    /// apply to `bundleID` (after PWA canonicalization).
    public func requiresBrowserURLResolution(for bundleID: String?) -> Bool {
        guard let browser = BrowserURLBridge.SupportedBrowser(bundleID: bundleID) else { return false }
        return urlScopedBrowsers.contains(browser)
    }

    /// Precompiled `LinearRegex` window-title and exec-path scope rules keyed by snippet ID.
    /// Compiled once per snapshot so the `CGEventTap` keystroke path never compiles regexes.
    public let compiledScopeRules: [UUID: CompiledScopeRules]

    /// `frontmostBundleID` is read when a nested reference resolves, not when this snapshot is
    /// built. App scope must not be baked in: one snapshot serves every frontmost app. The
    /// default leaves the bundle unknown.
    public init(
        snippets: [SnippetModel],
        revision: UInt64 = 0,
        frontmostBundleID: @escaping () -> String? = { nil }
    ) {
        self.snippets = snippets
        let compiledScopes = CompiledScopeRules.buildTable(for: snippets)
        self.compiledScopeRules = compiledScopes
        let parameterized = ParameterizedTriggerMatcher(
            snippets: snippets,
            compiledScopeRules: compiledScopes
        )
        self.parameterizedMatcher = parameterized
        self.matcher = AbbreviationMatcher(
            snippets: snippets,
            parameterizedMatcher: parameterized,
            compiledScopeRules: compiledScopes
        )
        self.prefixIndex = TriggerPrefixIndex(
            snippets: snippets,
            compiledScopeRules: compiledScopes
        )
        self.nestedResolver = NestedSnippetResolver(
            snippets: snippets,
            frontmostBundleID: frontmostBundleID
        )
        self.revision = revision

        var browsers: Set<BrowserURLBridge.SupportedBrowser> = []
        for snippet in snippets where snippet.enabled && snippet.hasURLScope {
            for browser in BrowserURLBridge.SupportedBrowser.allCases
                where snippet.appliesTo(bundleID: browser.bundleID) {
                browsers.insert(browser)
            }
        }
        self.urlScopedBrowsers = browsers
    }

    /// Returns up to `limit` enabled, in-scope literal trigger candidates matching `prefix`
    /// using this snapshot's prebuilt `TriggerPrefixIndex` and `compiledScopeRules`.
    public func prefixCandidates(
        for prefix: String,
        context: ScopeMatchContext = ScopeMatchContext(),
        limit: Int = 7,
        includeExact: Bool = true
    ) -> [TriggerPrefixCandidate] {
        prefixIndex.prefixCandidates(
            for: prefix,
            context: context,
            limit: limit,
            includeExact: includeExact
        )
    }

    public static let empty = SnippetMatchSnapshot(snippets: [])
}
