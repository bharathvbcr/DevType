import Foundation

/// Built-in real-time typing hygiene rule kind evaluated by `AutoCorrectionEvaluator`.
public enum AutoCorrectionRuleKind: String, Codable, Equatable, Hashable, CaseIterable, Sendable {
    /// Corrects accidental double-initial capitals (for example, `THis ` → `This `).
    case doubleInitialCapital
    /// Capitalizes the first word of a new sentence after `.`, `!`, `?`, or a line break.
    case sentenceStartCapitalization

    public var displayName: String {
        switch self {
        case .doubleInitialCapital:
            return "Double-Initial Capital Correction"
        case .sentenceStartCapitalization:
            return "Sentence-Start Capitalization"
        }
    }
}

/// Immutable configuration for `AutoCorrectionEvaluator`, stored on `SnippetMatchSnapshot`
/// so the keystroke tap callback reads one immutable reference with zero rebuilds or locks.
public struct AutoCorrectionRuleSet: Codable, Equatable, Hashable, Sendable {
    /// Default terminal and IDE bundle IDs excluded from auto-correction so prose rules never
    /// silently rewrite commands, flags, or source-code identifiers.
    public static let defaultExcludedBundleIDs: Set<String> = [
        // Dedicated terminal emulators
        "com.apple.terminal",
        "com.googlecode.iterm2",
        "com.mitchellh.ghostty",
        "net.kovidgoyal.kitty",
        "io.alacritty",
        "org.alacritty",
        "com.github.wez.wezterm",
        "dev.warp.warp-stable",
        "dev.warp.warp",
        "co.zeit.hyper",
        "org.tabby",
        "com.raphaelamorim.rio",
        "org.contourterminal.contour",
        "com.cmuxterm.app",
        // IDEs and code editors
        "com.apple.dt.xcode",
        "com.microsoft.vscode",
        "com.microsoft.vscodeinsiders",
        "com.visualstudio.code.oss",
        "com.vscodium",
        "com.todesktop.230313mzl4w4u92",
        "com.cursor.cursor",
        "com.exafunction.windsurf",
        "com.codeium.windsurf",
        "com.google.antigravity",
        "com.jetbrains.",
        "com.google.android.studio",
        "dev.zed.zed",
        "com.sublimetext.4",
        "com.sublimetext.3",
        "com.panic.nova",
        "com.barebones.bbedit"
    ]

    public static let disabled = AutoCorrectionRuleSet(
        fixDoubleInitialCapitals: false,
        capitalizeSentenceStarts: false,
        excludedBundleIDs: defaultExcludedBundleIDs
    )

    public let fixDoubleInitialCapitals: Bool
    public let capitalizeSentenceStarts: Bool
    /// Lowercased bundle IDs (or trailing-dot prefixes such as `com.jetbrains.`) where
    /// auto-correction rules are suppressed.
    public let excludedBundleIDs: Set<String>

    public init(
        fixDoubleInitialCapitals: Bool = false,
        capitalizeSentenceStarts: Bool = false,
        excludedBundleIDs: Set<String> = AutoCorrectionRuleSet.defaultExcludedBundleIDs
    ) {
        self.fixDoubleInitialCapitals = fixDoubleInitialCapitals
        self.capitalizeSentenceStarts = capitalizeSentenceStarts
        self.excludedBundleIDs = Set(
            excludedBundleIDs.compactMap { raw -> String? in
                let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                return trimmed.isEmpty ? nil : trimmed
            }
        )
    }

    public var isAnyRuleEnabled: Bool {
        fixDoubleInitialCapitals || capitalizeSentenceStarts
    }

    /// True when auto-correction must not run in `bundleID`.
    /// Dedicated terminals are always suppressed as a safety guardrail.
    public func isExcluded(bundleID: String?) -> Bool {
        guard let raw = bundleID else { return false }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        if HostCompatibilityRegistry.isTerminalBundleID(trimmed) {
            return true
        }
        let lower = HostCompatibilityRegistry.canonicalBundleID(trimmed).lowercased()
        if excludedBundleIDs.contains(lower) {
            return true
        }
        for entry in excludedBundleIDs where entry.hasSuffix(".") {
            if lower.hasPrefix(entry) {
                return true
            }
        }
        return false
    }
}

/// Result produced by `AutoCorrectionEvaluator` when a rule triggers on a word boundary.
public struct AutoCorrectionMatch: Equatable, Sendable {
    public let rule: AutoCorrectionRuleKind
    /// Exact word currently in the target field before the swallowed terminator.
    public let originalWord: String
    /// Replacement word to inject in place of `originalWord`.
    public let correctedWord: String
    /// Word-boundary delimiter typed by the user (swallowed and re-appended via `.keepDelimiter`).
    public let terminator: String

    public init(
        rule: AutoCorrectionRuleKind,
        originalWord: String,
        correctedWord: String,
        terminator: String
    ) {
        self.rule = rule
        self.originalWord = originalWord
        self.correctedWord = correctedWord
        self.terminator = terminator
    }

    /// Builds a synthetic `SnippetMatch` that routes through `InjectionPlanner`, `ErasePlan`,
    /// and `ExpansionUndoPolicy` so Backspace undo restores `originalWord + terminator`.
    public func makeSnippetMatch() -> SnippetMatch {
        let snippet = SnippetModel(
            title: rule.displayName,
            triggerKeyword: originalWord,
            replacementText: correctedWord,
            isCaseSensitive: true,
            requireWordBoundary: true,
            delimiterModeOverride: .keepDelimiter,
            isPlainText: true,
            enabled: true
        )
        return SnippetMatch(
            snippet: snippet,
            triggerLength: originalWord.count,
            terminator: terminator,
            source: .composed,
            eraseCount: originalWord.utf16.count,
            fieldText: originalWord,
            effectiveDelimiterMode: .keepDelimiter
        )
    }
}

/// Pure, lock-free real-time auto-correction evaluator stored on `SnippetMatchSnapshot`.
///
/// Designed for the `CGEventTap` hot path: when no rule is enabled or the latest keystroke is not
/// a word-boundary delimiter, `evaluate(...)` returns `nil` immediately with zero heap allocations.
public struct AutoCorrectionEvaluator: Equatable, Sendable {
    public let rules: AutoCorrectionRuleSet

    public static let disabled = AutoCorrectionEvaluator(rules: .disabled)

    /// Common SI units and pluralized two-letter acronyms that legitimately start with two
    /// capitals followed by a single lowercase letter.
    private static let doubleCapitalExceptions: Set<String> = [
        "MHz", "GHz", "THz", "PHz", "EHz", "ZHz",
        "CDs", "IDs", "PRs", "TVs", "PCs", "IPs", "OSs", "OKs", "DJs", "MDs", "RNs", "VPs"
    ]

    /// Common abbreviations (lowercased, without trailing period) after which a `.` + space
    /// does not start a new sentence.
    private static let sentenceAbbreviations: Set<String> = [
        "e.g", "i.e", "etc", "vs", "v", "cf", "al",
        "mr", "mrs", "ms", "dr", "prof", "rev", "sr", "jr", "st", "hon", "gen", "col", "lt", "sgt",
        "inc", "ltd", "corp", "co", "dept", "est", "approx", "fig", "no", "vol", "pp", "ed", "ch",
        "ave", "blvd", "rd", "ln", "ct", "pl", "apt", "ste",
        "jan", "feb", "mar", "apr", "jun", "jul", "aug", "sep", "sept", "oct", "nov", "dec",
        "mon", "tue", "tues", "wed", "thu", "thur", "thurs", "fri", "sat", "sun",
        "a.m", "p.m", "u.s", "u.k", "u.s.a", "ph.d", "m.d"
    ]

    public init(rules: AutoCorrectionRuleSet = .disabled) {
        self.rules = rules
    }

    /// Evaluates the trailing ring-buffer characters for an auto-correction match.
    ///
    /// - Parameters:
    ///   - characters: Current keystroke ring buffer, ending with the just-typed character.
    ///   - bundleID: Cached frontmost application bundle ID.
    ///   - isTerminal: Cached terminal verdict from `FrontmostContext`.
    /// - Returns: An `AutoCorrectionMatch` when a rule triggers on the trailing word boundary,
    ///   or `nil` otherwise.
    public func evaluate(
        characters: [Character],
        bundleID: String? = nil,
        isTerminal: Bool = false
    ) -> AutoCorrectionMatch? {
        // Fast zero-allocation exits on the CGEventTap hot path.
        guard rules.isAnyRuleEnabled else { return nil }
        guard !isTerminal else { return nil }
        let count = characters.count
        guard count >= 2 else { return nil }

        let lastChar = characters[count - 1]
        guard Self.isWordDelimiter(lastChar) else { return nil }
        guard !rules.isExcluded(bundleID: bundleID) else { return nil }

        // Locate the contiguous non-whitespace token immediately preceding `lastChar`.
        let wordEnd = count - 1
        var wordStart = wordEnd
        while wordStart > 0 && !Self.isTokenBoundary(characters[wordStart - 1]) {
            wordStart -= 1
        }
        let wordLength = wordEnd - wordStart
        guard wordLength >= 1 else { return nil }

        // Rule 1: Double-initial capital correction (e.g. `THis ` → `This `).
        if rules.fixDoubleInitialCapitals,
           let match = evaluateDoubleInitialCapital(
               characters: characters,
               wordStart: wordStart,
               wordEnd: wordEnd,
               terminator: lastChar
           ) {
            return match
        }

        // Rule 2: Sentence-start capitalization (e.g. `hello. world ` → `World `).
        if rules.capitalizeSentenceStarts,
           let match = evaluateSentenceStart(
               characters: characters,
               wordStart: wordStart,
               wordEnd: wordEnd,
               terminator: lastChar
           ) {
            return match
        }

        return nil
    }

    // MARK: - Rule 1: Double-Initial Capital

    private func evaluateDoubleInitialCapital(
        characters: [Character],
        wordStart: Int,
        wordEnd: Int,
        terminator: Character
    ) -> AutoCorrectionMatch? {
        let length = wordEnd - wordStart
        // Skip words shorter than three letters (e.g., `OK`, `ID`, `US`, `TH`).
        guard length >= 3 else { return nil }

        let c0 = characters[wordStart]
        let c1 = characters[wordStart + 1]
        let c2 = characters[wordStart + 2]

        // Must begin with two uppercase letters followed by a lowercase letter.
        // This immediately skips single-initial capitals (`This`), all-uppercase acronyms (`USA`),
        // and lowercase-leading camelCase (`iOS`, `iPhone`).
        guard c0.isLetter, c0.isUppercase,
              c1.isLetter, c1.isUppercase,
              c2.isLetter, c2.isLowercase else {
            return nil
        }

        // Every remaining character must be a lowercase letter. This skips camelCase/PascalCase
        // identifiers (`THisIsCamel`, `NSString`, `UIKit`), digits (`ABc1`), and paths/URLs.
        var idx = wordStart + 3
        while idx < wordEnd {
            let ch = characters[idx]
            guard ch.isLetter, ch.isLowercase else { return nil }
            idx += 1
        }

        let originalWord = String(characters[wordStart..<wordEnd])
        guard !Self.doubleCapitalExceptions.contains(originalWord) else {
            return nil
        }

        let correctedWord = String(c0) + String(c1).lowercased() + String(characters[(wordStart + 2)..<wordEnd])
        guard correctedWord != originalWord else { return nil }

        return AutoCorrectionMatch(
            rule: .doubleInitialCapital,
            originalWord: originalWord,
            correctedWord: correctedWord,
            terminator: String(terminator)
        )
    }

    // MARK: - Rule 2: Sentence-Start Capitalization

    private func evaluateSentenceStart(
        characters: [Character],
        wordStart: Int,
        wordEnd: Int,
        terminator: Character
    ) -> AutoCorrectionMatch? {
        let firstChar = characters[wordStart]
        guard firstChar.isLetter, firstChar.isLowercase else { return nil }

        // Ensure the candidate word is a pure prose word (letters + optional internal apostrophe
        // such as `don't` or `it's`). Rejects URLs (`example.com`, `https://...`), file extensions
        // (`foo.txt`), version numbers (`v1.2`), snake_case (`foo_bar`), and camelCase (`iPhone`).
        var idx = wordStart + 1
        while idx < wordEnd {
            let ch = characters[idx]
            if ch.isLetter {
                // Any uppercase letter inside the word signals camelCase/brand (e.g. `iPhone`, `eBay`).
                guard ch.isLowercase else { return nil }
            } else if ch == "'" || ch == "\u{2019}" {
                // Apostrophe allowed only inside the word (not trailing).
                guard idx + 1 < wordEnd else { return nil }
            } else {
                return nil
            }
            idx += 1
        }

        // If the word itself ends with `.`, skip single-letter initials (`e.`, `i.`) and known
        // abbreviations (`dr.`, `etc.`, `vs.`) so `hello. e.g.` is not capitalized on `.`.
        if terminator == "." {
            let wordLen = wordEnd - wordStart
            if wordLen == 1 {
                return nil
            }
            let lowerWord = String(characters[wordStart..<wordEnd]).lowercased()
            if Self.sentenceAbbreviations.contains(lowerWord) {
                return nil
            }
        }

        // Inspect what precedes `wordStart`.
        var scan = wordStart
        var horizontalSpaces = 0
        while scan > 0 && Self.isHorizontalSpace(characters[scan - 1]) {
            scan -= 1
            horizontalSpaces += 1
        }

        guard scan > 0 else { return nil }
        let preceding = characters[scan - 1]

        if preceding == "\n" || preceding == "\r" {
            // Line break (optionally followed by horizontal spaces) starts a new sentence.
        } else if preceding == "!" || preceding == "?" {
            // Require at least one space after `!` or `?` so tokens like `foo?bar` are skipped.
            guard horizontalSpaces >= 1 else { return nil }
        } else if preceding == "." {
            // Require at least one space after `.` so `v1.2`, `example.com`, `foo.txt` are skipped.
            guard horizontalSpaces >= 1 else { return nil }
            guard !Self.isNonSentencePeriod(characters: characters, periodIndex: scan - 1) else {
                return nil
            }
        } else {
            return nil
        }

        let originalWord = String(characters[wordStart..<wordEnd])
        let upperFirst = String(firstChar).uppercased()
        let correctedWord = upperFirst + String(characters[(wordStart + 1)..<wordEnd])
        guard correctedWord != originalWord else { return nil }

        return AutoCorrectionMatch(
            rule: .sentenceStartCapitalization,
            originalWord: originalWord,
            correctedWord: correctedWord,
            terminator: String(terminator)
        )
    }

    /// True when the period at `periodIndex` is part of an ellipsis (`...`), abbreviation
    /// (`e.g.`, `i.e.`, `Dr.`, `Mr.`), single-letter initial (`J.`), or number/version (`1.`).
    private static func isNonSentencePeriod(characters: [Character], periodIndex: Int) -> Bool {
        guard periodIndex > 0 else { return true }
        let before = characters[periodIndex - 1]

        // Ellipsis (`..` / `...`) or standalone period after whitespace.
        if before == "." || isTokenBoundary(before) {
            return true
        }

        // Extract the preceding token ending at `periodIndex - 1`.
        var tokenStart = periodIndex
        while tokenStart > 0 && !isTokenBoundary(characters[tokenStart - 1]) {
            tokenStart -= 1
        }
        let tokenLength = periodIndex - tokenStart
        guard tokenLength >= 1 else { return true }

        // Single-letter initial (e.g. `J. `, `e. `) or dotted abbreviation ending with `.x.` (e.g. `e.g.`, `i.e.`, `a.m.`).
        if tokenLength == 1, characters[tokenStart].isLetter {
            return true
        }
        if tokenLength >= 3,
           characters[periodIndex - 1].isLetter,
           characters[periodIndex - 2] == "." {
            return true
        }

        let token = String(characters[tokenStart..<periodIndex]).lowercased()
        if sentenceAbbreviations.contains(token) {
            return true
        }
        return false
    }

    // MARK: - Character Classification

    private static func isWordDelimiter(_ ch: Character) -> Bool {
        switch ch {
        case " ", "\t", "\n", "\r", ",", ".", "!", "?", ";", ":", ")", "]", "}":
            return true
        default:
            return false
        }
    }

    private static func isHorizontalSpace(_ ch: Character) -> Bool {
        ch == " " || ch == "\t"
    }

    private static func isTokenBoundary(_ ch: Character) -> Bool {
        switch ch {
        case " ", "\t", "\n", "\r", "(", "[", "{", "\"", "\u{201C}", "\u{2018}":
            return true
        default:
            return false
        }
    }
}
