import Foundation

/// Evaluation context passed into `AppScoped` and matchers.
///
/// Built from `EventTapEngine.FrontmostContext` on the keystroke path with zero AppKit/AX/AE calls.
public struct ScopeMatchContext: Equatable, Hashable, Sendable {
    public var bundleID: String?
    public var windowTitle: String?
    public var browserURL: String?
    /// True only when `browserURL` is currently `nil` on a supported browser whose Automation
    /// permission has not been denied, allowing a URL-scoped candidate to defer verification
    /// to `processingQueue`.
    public var allowPendingURLVerification: Bool

    public init(
        bundleID: String? = nil,
        windowTitle: String? = nil,
        browserURL: String? = nil,
        allowPendingURLVerification: Bool = false
    ) {
        self.bundleID = bundleID
        self.windowTitle = windowTitle
        self.browserURL = browserURL
        self.allowPendingURLVerification = allowPendingURLVerification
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

    /// Matches a window title against a rule (case-insensitive).
    /// Patterns containing `*` or `?` match as glob wildcards; plain strings match as substrings.
    public static func matchesWindowTitle(_ title: String, pattern: String) -> Bool {
        let trimmedPattern = pattern.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedPattern.isEmpty else { return false }
        let loweredTitle = title.lowercased()
        let loweredPattern = trimmedPattern.lowercased()
        if loweredPattern.contains("*") || loweredPattern.contains("?") {
            return matchesGlob(text: loweredTitle, pattern: loweredPattern)
        }
        return loweredTitle.contains(loweredPattern)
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
