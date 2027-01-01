import Foundation

/// Evaluation context passed into `AppScoped` and matchers.
///
/// Built from `EventTapEngine.FrontmostContext` on the keystroke path with zero AppKit/AX/AE calls.
public struct ScopeMatchContext: Equatable, Hashable, Sendable {
    public var bundleID: String?
    public var windowTitle: String?
    public var browserURL: String?
    /// Cached executable path of the frontmost app (read on main thread during app activation).
    public var executablePath: String?
    /// True only when `browserURL` is currently `nil` on a supported browser whose Automation
    /// permission has not been denied, allowing a URL-scoped candidate to defer verification
    /// to `processingQueue`.
    public var allowPendingURLVerification: Bool
    /// Optional per-app trigger/delimiter policy override cached from `AppRuleStore`.
    public var expansionPolicyOverride: ExpansionPolicy?
    /// Precompiled delimiter set for `expansionPolicyOverride`, cached off the `CGEventTap` thread.
    public var compiledDelimiterSetOverride: CompiledDelimiterSet?

    public init(
        bundleID: String? = nil,
        windowTitle: String? = nil,
        browserURL: String? = nil,
        executablePath: String? = nil,
        allowPendingURLVerification: Bool = false,
        expansionPolicyOverride: ExpansionPolicy? = nil,
        compiledDelimiterSetOverride: CompiledDelimiterSet? = nil
    ) {
        self.bundleID = bundleID
        self.windowTitle = windowTitle
        self.browserURL = browserURL
        self.executablePath = executablePath
        self.allowPendingURLVerification = allowPendingURLVerification
        self.expansionPolicyOverride = expansionPolicyOverride
        self.compiledDelimiterSetOverride = compiledDelimiterSetOverride
            ?? expansionPolicyOverride.map { CompiledDelimiterSet($0.delimiterSet) }
    }
}

/// Effective app-level scope for conflict detection and prefix-debounce overlap checks.
public struct EffectiveAppScope: Equatable, Sendable {
    /// Canonical lowercased bundle IDs required (empty = any app).
    public let includeApps: Set<String>
    /// Canonical lowercased bundle IDs blocked.
    public let excludeApps: Set<String>

    public init(includeApps: [String], excludeApps: [String]) {
        self.includeApps = Set(includeApps.compactMap(ScopePatternMatcher.normalizedBundleRule))
        self.excludeApps = Set(excludeApps.compactMap(ScopePatternMatcher.normalizedBundleRule))
    }

    public init<S: AppScoped>(scoped: S) {
        self.init(includeApps: scoped.includeApps, excludeApps: scoped.excludeApps)
    }

    /// True when no app can ever satisfy this scope (every included app is also excluded).
    public var isEmpty: Bool {
        !includeApps.isEmpty && includeApps.subtracting(excludeApps).isEmpty
    }

    /// True when this scope matches the given bundle ID (with PWA canonicalization).
    public func appliesTo(bundleID: String?) -> Bool {
        guard let bundleID, !bundleID.isEmpty else { return includeApps.isEmpty }
        let rawLower = bundleID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let canonicalLower = AXWriteCapabilityStore.canonicalBundleID(bundleID).lowercased()
        if excludeApps.contains(rawLower) || excludeApps.contains(canonicalLower) {
            return false
        }
        if includeApps.isEmpty { return true }
        return includeApps.contains(rawLower) || includeApps.contains(canonicalLower)
    }

    /// True when there exists at least one macOS bundle ID accepted by both `self` and `other`.
    public func overlaps(_ other: EffectiveAppScope) -> Bool {
        if isEmpty || other.isEmpty { return false }
        let combinedExcludes = excludeApps.union(other.excludeApps)
        switch (includeApps.isEmpty, other.includeApps.isEmpty) {
        case (true, true):
            // Both allow all apps except finite exclude sets; infinitely many apps remain.
            return true
        case (false, true):
            return !includeApps.subtracting(combinedExcludes).isEmpty
        case (true, false):
            return !other.includeApps.subtracting(combinedExcludes).isEmpty
        case (false, false):
            return !includeApps.intersection(other.includeApps).subtracting(combinedExcludes).isEmpty
        }
    }
}

/// Pure, deterministic pattern matching for bundle IDs, window titles, and browser URLs.
public enum ScopePatternMatcher {
    /// Normalizes a bundle ID rule for canonical comparison.
    public static func normalizedBundleRule(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return AXWriteCapabilityStore.canonicalBundleID(trimmed).lowercased()
    }

    /// Matches a frontmost `bundleID` against a stored rule, supporting PWA canonicalization:
    /// - A rule naming a host browser (e.g. `com.google.Chrome`) matches both Chrome and Chrome PWAs
    ///   (`com.google.Chrome.app.<32>`), and `com.apple.Safari` matches Safari Web Apps.
    /// - A rule naming a specific PWA bundle ID matches only that exact PWA (case-insensitively).
    /// - A rule equal to the bundle ID (case-insensitively) always matches, before any trimming:
    ///   a frontmost bundle of only spaces is a real bundle, and a rule naming it literally still
    ///   matches it (as `AppScoped.appliesTo` did before rules were trimmed).
    public static func matchesBundleID(_ bundleID: String, rule: String) -> Bool {
        if !rule.isEmpty, bundleID.caseInsensitiveCompare(rule) == .orderedSame {
            return true
        }
        let trimmedRule = rule.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedRule.isEmpty else { return false }
        if bundleID.caseInsensitiveCompare(trimmedRule) == .orderedSame {
            return true
        }
        let canonical = AXWriteCapabilityStore.canonicalBundleID(bundleID)
        return canonical.caseInsensitiveCompare(trimmedRule) == .orderedSame
    }

    /// Explicit prefix marking a window-title pattern as a `LinearRegex` pattern inside
    /// `includeWindowTitles` / `excludeWindowTitles`.
    public static let regexPrefix = "regex:"

    /// Extracts the underlying regex source when `pattern` uses the explicit `regex:` prefix.
    public static func extractRegexPattern(from pattern: String) -> String? {
        let trimmed = pattern.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.lowercased().hasPrefix(regexPrefix) else { return nil }
        let body = String(trimmed.dropFirst(regexPrefix.count))
        return body.isEmpty ? nil : body
    }

    /// Matches a window title against a rule (case-insensitive).
    /// Patterns prefixed with `regex:` are evaluated using `LinearRegex` (zero backtracking).
    /// Patterns containing `*` or `?` match as glob wildcards; plain strings match as substrings.
    public static func matchesWindowTitle(_ title: String, pattern: String) -> Bool {
        let trimmedPattern = pattern.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedPattern.isEmpty else { return false }
        if let regexSource = extractRegexPattern(from: trimmedPattern) {
            return matchesWindowTitleRegex(title, pattern: regexSource)
        }
        let loweredTitle = title.lowercased()
        let loweredPattern = trimmedPattern.lowercased()
        if loweredPattern.contains("*") || loweredPattern.contains("?") {
            return matchesGlob(text: loweredTitle, pattern: loweredPattern)
        }
        return loweredTitle.contains(loweredPattern)
    }

    /// Evaluates a precompiled `LinearRegex` against a window title in guaranteed linear time.
    public static func matchesWindowTitle(_ title: String, compiledRegex: LinearRegex) -> Bool {
        compiledRegex.firstMatch(in: title) != nil
    }

    /// Compiles and evaluates a `LinearRegex` pattern against a window title (case-insensitive).
    /// On the `CGEventTap` keystroke path, callers must use precompiled `CompiledScopeRules`
    /// built once in `SnippetMatchSnapshot` rather than compiling per keystroke.
    public static func matchesWindowTitleRegex(_ title: String, pattern: String) -> Bool {
        guard !pattern.isEmpty,
              case .success(let regex) = LinearRegex.compile(pattern: pattern, caseInsensitive: true) else {
            return false
        }
        return matchesWindowTitle(title, compiledRegex: regex)
    }

    /// Evaluates a precompiled `LinearRegex` against a frontmost app executable path.
    public static func matchesExecutablePath(_ executablePath: String, compiledRegex: LinearRegex) -> Bool {
        compiledRegex.firstMatch(in: executablePath) != nil
    }

    /// Compiles and evaluates a `LinearRegex` pattern against an executable path (case-insensitive).
    public static func matchesExecutablePath(_ executablePath: String, pattern: String) -> Bool {
        guard !pattern.isEmpty,
              case .success(let regex) = LinearRegex.compile(pattern: pattern, caseInsensitive: true) else {
            return false
        }
        return matchesExecutablePath(executablePath, compiledRegex: regex)
    }

    /// Matches a browser URL against a URL scope pattern (case-insensitive).
    ///
    /// Rules:
    /// - If the pattern omits a scheme (`http://` / `https://`), the URL's scheme is stripped first.
    /// - If the pattern contains `*` or `?`, it is evaluated as a glob wildcard (where `*` matches
    ///   any sequence of characters, including `/`, so `github.com/*/pull/*` matches
    ///   `https://github.com/org/repo/pull/123`).
    /// - If the pattern has no wildcards:
    ///   - A host-only pattern (e.g. `mail.google.com`) matches that exact host (with or without
    ///     a port/path/query/fragment), never `evil-mail.google.com` or `mail.google.com.evil.com`.
    ///   - A host+path pattern (e.g. `github.com/org/repo/pull`) matches the exact URL or a
    ///     boundary-delimited sub-path (`/`, `?`, `#`), never `github.com/org/repo/pull-requests`.
    public static func matchesURL(_ urlString: String, pattern: String) -> Bool {
        let trimmedPattern = pattern.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedURL = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedPattern.isEmpty, !trimmedURL.isEmpty else { return false }

        let loweredPattern = trimmedPattern.lowercased()
        let loweredURL = trimmedURL.lowercased()

        let patternHasScheme = hasExplicitScheme(loweredPattern)
        let comparableURL = patternHasScheme ? loweredURL : stripScheme(loweredURL)
        let comparablePattern = stripTrailingSlash(loweredPattern)

        if comparablePattern.contains("*") || comparablePattern.contains("?") {
            let normalizedURL = stripTrailingSlash(comparableURL)
            if matchesGlob(text: normalizedURL, pattern: comparablePattern) {
                return true
            }
            // Allow host-only wildcard like `*.github.com` to match URLs with paths.
            if !comparablePattern.contains("/") {
                let host = extractHost(fromSchemeStripped: stripScheme(loweredURL))
                return matchesGlob(text: host, pattern: comparablePattern)
            }
            return false
        }

        let normalizedURL = stripTrailingSlash(comparableURL)
        if normalizedURL == comparablePattern {
            return true
        }
        guard normalizedURL.hasPrefix(comparablePattern) else { return false }
        let nextIndex = normalizedURL.index(normalizedURL.startIndex, offsetBy: comparablePattern.count)
        let nextChar = normalizedURL[nextIndex]
        return nextChar == "/" || nextChar == "?" || nextChar == "#" || nextChar == ":"
    }

    /// Linear-time iterative glob matcher (`*` matches 0+ characters, `?` matches 1 character).
    /// Never recurses and cannot suffer exponential backtracking.
    public static func matchesGlob(text: String, pattern: String) -> Bool {
        let t = Array(text)
        let p = Array(pattern)
        var ti = 0
        var pi = 0
        var starIndex = -1
        var matchIndex = 0

        while ti < t.count {
            if pi < p.count, p[pi] == "?" || p[pi] == t[ti] {
                ti += 1
                pi += 1
            } else if pi < p.count, p[pi] == "*" {
                starIndex = pi
                matchIndex = ti
                pi += 1
            } else if starIndex != -1 {
                pi = starIndex + 1
                matchIndex += 1
                ti = matchIndex
            } else {
                return false
            }
        }
        while pi < p.count, p[pi] == "*" {
            pi += 1
        }
        return pi == p.count
    }

    private static func hasExplicitScheme(_ value: String) -> Bool {
        guard let range = value.range(of: "://") else { return false }
        let scheme = value[..<range.lowerBound]
        return !scheme.isEmpty && scheme.allSatisfy { $0.isLetter || $0.isNumber || $0 == "+" || $0 == "-" || $0 == "." }
    }

    private static func stripScheme(_ value: String) -> String {
        guard let range = value.range(of: "://") else { return value }
        return String(value[range.upperBound...])
    }

    private static func stripTrailingSlash(_ value: String) -> String {
        var result = value
        while result.count > 1, result.hasSuffix("/"), !result.hasSuffix("://") {
            result.removeLast()
        }
        return result
    }

    private static func extractHost(fromSchemeStripped value: String) -> String {
        let end = value.firstIndex(where: { $0 == "/" || $0 == "?" || $0 == "#" || $0 == ":" }) ?? value.endIndex
        return String(value[..<end])
    }
}

/// Precompiled `LinearRegex` scope rules for one `SnippetModel`, built once when
/// `SnippetMatchSnapshot` is constructed so the `CGEventTap` keystroke path never compiles regexes.
public struct CompiledScopeRules: Equatable, Sendable {
    public struct CompiledWindowTitleLayer: Equatable, Sendable {
        public let literals: [String]
        public let regexes: [LinearRegex]

        public init(literals: [String], regexes: [LinearRegex]) {
            self.literals = literals
            self.regexes = regexes
        }
    }

    public let includeWindowTitleRegexes: [LinearRegex]
    public let excludeWindowTitleRegexes: [LinearRegex]
    public let foldedGroupIncludeWindowTitleRegexes: [LinearRegex]?
    public let includeWindowTitleLiterals: [String]
    public let excludeWindowTitleLiterals: [String]
    public let foldedGroupIncludeWindowTitleLiterals: [String]?
    public let foldedGroupIncludeWindowTitleLayers: [CompiledWindowTitleLayer]
    public let includeExecRegexes: [LinearRegex]
    public let excludeExecRegexes: [LinearRegex]
    public let foldedGroupIncludeExecRegexes: [LinearRegex]?
    public let foldedGroupIncludeExecRegexLayers: [[LinearRegex]]
    /// True when a non-empty required include-regex list had zero valid compiled patterns,
    /// forcing evaluation to fail closed rather than treating the rule as unrestricted.
    public let failsClosed: Bool

    public init(snippet: SnippetModel) {
        var incTitleLiterals: [String] = []
        var incTitleRegexSources: [String] = snippet.includeWindowTitleRegexes
        for raw in snippet.includeWindowTitles {
            if let regexSource = ScopePatternMatcher.extractRegexPattern(from: raw) {
                incTitleRegexSources.append(regexSource)
            } else {
                incTitleLiterals.append(raw)
            }
        }

        var excTitleLiterals: [String] = []
        var excTitleRegexSources: [String] = snippet.excludeWindowTitleRegexes
        for raw in snippet.excludeWindowTitles {
            if let regexSource = ScopePatternMatcher.extractRegexPattern(from: raw) {
                excTitleRegexSources.append(regexSource)
            } else {
                excTitleLiterals.append(raw)
            }
        }

        var foldedIncTitleLiterals: [String]?
        var foldedIncTitleRegexSources: [String]?
        if let foldedTitles = snippet.foldedGroupIncludeWindowTitles {
            var literals: [String] = []
            var regexes: [String] = []
            for raw in foldedTitles {
                if let regexSource = ScopePatternMatcher.extractRegexPattern(from: raw) {
                    regexes.append(regexSource)
                } else {
                    literals.append(raw)
                }
            }
            if !literals.isEmpty { foldedIncTitleLiterals = literals }
            if !regexes.isEmpty { foldedIncTitleRegexSources = regexes }
        }
        if let foldedRegexes = snippet.foldedGroupIncludeWindowTitleRegexes, !foldedRegexes.isEmpty {
            foldedIncTitleRegexSources = (foldedIncTitleRegexSources ?? []) + foldedRegexes
        }

        var compiledTitleLayers: [CompiledWindowTitleLayer] = []
        var titleLayerFailedClosed = false
        for layer in snippet.foldedGroupIncludeWindowTitleLayers where !layer.isEmpty {
            var literals: [String] = []
            var regexSources: [String] = layer.regexes
            for raw in layer.literals {
                if let regexSource = ScopePatternMatcher.extractRegexPattern(from: raw) {
                    regexSources.append(regexSource)
                } else {
                    literals.append(raw)
                }
            }
            let compiledLayerRegexes = Self.compileAll(regexSources)
            if !regexSources.isEmpty && compiledLayerRegexes.isEmpty && literals.isEmpty {
                titleLayerFailedClosed = true
            }
            compiledTitleLayers.append(CompiledWindowTitleLayer(
                literals: literals,
                regexes: compiledLayerRegexes
            ))
        }

        var compiledExecLayers: [[LinearRegex]] = []
        var execLayerFailedClosed = false
        for layer in snippet.foldedGroupIncludeExecPatternLayers where !layer.isEmpty {
            let compiledLayer = Self.compileAll(layer)
            if compiledLayer.isEmpty {
                execLayerFailedClosed = true
            }
            compiledExecLayers.append(compiledLayer)
        }

        let compiledIncTitles = Self.compileAll(incTitleRegexSources)
        let compiledExcTitles = Self.compileAll(excTitleRegexSources)
        let compiledFoldedIncTitles = foldedIncTitleRegexSources.map(Self.compileAll)
        let compiledIncExec = Self.compileAll(snippet.includeExecPatterns)
        let compiledExcExec = Self.compileAll(snippet.excludeExecPatterns)
        let compiledFoldedIncExec = snippet.foldedGroupIncludeExecPatterns.map(Self.compileAll)

        let titleIncludeFailedClosed = !incTitleRegexSources.isEmpty && compiledIncTitles.isEmpty && incTitleLiterals.isEmpty
        let foldedTitleFailedClosed = (foldedIncTitleRegexSources?.isEmpty == false)
            && (compiledFoldedIncTitles?.isEmpty ?? true)
            && (foldedIncTitleLiterals?.isEmpty ?? true)
        let execIncludeFailedClosed = !snippet.includeExecPatterns.isEmpty && compiledIncExec.isEmpty
        let foldedExecFailedClosed = (snippet.foldedGroupIncludeExecPatterns?.isEmpty == false)
            && (compiledFoldedIncExec?.isEmpty ?? true)

        self.includeWindowTitleRegexes = compiledIncTitles
        self.excludeWindowTitleRegexes = compiledExcTitles
        self.foldedGroupIncludeWindowTitleRegexes = compiledFoldedIncTitles
        self.includeWindowTitleLiterals = incTitleLiterals
        self.excludeWindowTitleLiterals = excTitleLiterals
        self.foldedGroupIncludeWindowTitleLiterals = foldedIncTitleLiterals
        self.foldedGroupIncludeWindowTitleLayers = compiledTitleLayers
        self.includeExecRegexes = compiledIncExec
        self.excludeExecRegexes = compiledExcExec
        self.foldedGroupIncludeExecRegexes = compiledFoldedIncExec
        self.foldedGroupIncludeExecRegexLayers = compiledExecLayers
        self.failsClosed = titleIncludeFailedClosed
            || foldedTitleFailedClosed
            || titleLayerFailedClosed
            || execIncludeFailedClosed
            || foldedExecFailedClosed
            || execLayerFailedClosed
    }

    public static func needsCompilation(for snippet: SnippetModel) -> Bool {
        if !snippet.includeWindowTitleRegexes.isEmpty
            || !snippet.excludeWindowTitleRegexes.isEmpty
            || !(snippet.foldedGroupIncludeWindowTitleRegexes?.isEmpty ?? true)
            || snippet.foldedGroupIncludeWindowTitleLayers.contains(where: { !$0.regexes.isEmpty })
            || !snippet.includeExecPatterns.isEmpty
            || !snippet.excludeExecPatterns.isEmpty
            || !(snippet.foldedGroupIncludeExecPatterns?.isEmpty ?? true)
            || snippet.foldedGroupIncludeExecPatternLayers.contains(where: { !$0.isEmpty }) {
            return true
        }
        return snippet.includeWindowTitles.contains(where: { ScopePatternMatcher.extractRegexPattern(from: $0) != nil })
            || snippet.excludeWindowTitles.contains(where: { ScopePatternMatcher.extractRegexPattern(from: $0) != nil })
            || (snippet.foldedGroupIncludeWindowTitles?.contains(where: { ScopePatternMatcher.extractRegexPattern(from: $0) != nil }) ?? false)
            || snippet.foldedGroupIncludeWindowTitleLayers.contains(where: { layer in
                layer.literals.contains(where: { ScopePatternMatcher.extractRegexPattern(from: $0) != nil })
            })
    }

    public static func buildTable(for snippets: [SnippetModel]) -> [UUID: CompiledScopeRules] {
        var table: [UUID: CompiledScopeRules] = [:]
        for snippet in snippets where snippet.enabled && !snippet.isSecret && needsCompilation(for: snippet) {
            table[snippet.id] = CompiledScopeRules(snippet: snippet)
        }
        return table
    }

    private static func compileAll(_ patterns: [String]) -> [LinearRegex] {
        patterns.compactMap { raw in
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty,
                  case .success(let regex) = LinearRegex.compile(pattern: trimmed, caseInsensitive: true) else {
                return nil
            }
            return regex
        }
    }
}
