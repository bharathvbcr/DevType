/// Static ReDoS safety validation, normalization, and Swift `Regex` compilation for regex triggers.
///
/// Regex triggers are validated and compiled once per library revision inside `SnippetMatchSnapshot`
/// (and live in `SnippetEditorSheet` / `EspansoImporter`), never on the `CGEventTap` callback thread.
public enum RegexTriggerValidationError: Error, Equatable, Sendable {
    /// Pattern is empty or whitespace-only.
    case emptyPattern
    /// Pattern exceeds `RegexTriggerValidator.maxPatternLength`.
    case patternTooLong(limit: Int)
    /// Pattern contains nested quantifiers (e.g. `(a+)+`, `([a-z]+)*`) that risk catastrophic backtracking.
    case nestedQuantifier
    /// Pattern contains a backreference (`\1`–`\9`, `\k<...>`, `\g{...}`), which is NP-complete to match.
    case backreferenceNotAllowed
    /// Pattern contains a lookahead or lookbehind assertion (`(?=`, `(?!`, `(?<=`, `(?<!`).
    case lookaroundNotAllowed
    /// Group nesting exceeds `RegexTriggerValidator.maxGroupNestingDepth`.
    case nestingTooDeep(limit: Int)
    /// Explicit repetition bound `{m,n}` exceeds `RegexTriggerValidator.maxQuantifierBound`.
    case quantifierBoundTooLarge(limit: Int)
    /// Pattern failed native Swift `Regex` compilation.
    case invalidSyntax
}

public enum RegexTriggerValidator {
    /// Maximum allowed length of a regex trigger pattern in characters.
    public static let maxPatternLength = 256
    /// Maximum allowed parenthesized group nesting depth.
    public static let maxGroupNestingDepth = 16
    /// Maximum allowed `{m,n}` repetition bound (matches `CharacterRingBuffer` 64-character window).
    public static let maxQuantifierBound = 64

    /// Normalizes Python/Rust-style named capture groups `(?P<name>...)` to Swift-native `(?<name>...)`
    /// while leaving escaped sequences and character classes untouched.
    public static func normalizePattern(_ pattern: String) -> String {
        guard pattern.contains("(?P<") else { return pattern }
        let chars = Array(pattern)
        var output = ""
        output.reserveCapacity(pattern.count)
        var i = 0
        var inCharClass = false

        while i < chars.count {
            let ch = chars[i]
            if ch == "\\" {
                output.append(ch)
                if i + 1 < chars.count {
                    output.append(chars[i + 1])
                    i += 2
                } else {
                    i += 1
                }
                continue
            }
            if inCharClass {
                output.append(ch)
                if ch == "]" { inCharClass = false }
                i += 1
                continue
            }
            if ch == "[" {
                inCharClass = true
                output.append(ch)
                i += 1
                continue
            }
            if ch == "(",
               i + 3 < chars.count,
               chars[i + 1] == "?",
               chars[i + 2] == "P",
               chars[i + 3] == "<" {
                output.append("(?<")
                i += 4
                continue
            }
            output.append(ch)
            i += 1
        }
        return output
    }

    /// Extracts all declared named capture group identifiers (`(?<name>...)` or `(?P<name>...)`)
    /// outside escapes and character classes.
    public static func captureGroupNames(in pattern: String) -> Set<String> {
        let normalized = normalizePattern(pattern)
        guard normalized.contains("(?<") else { return [] }
        let chars = Array(normalized)
        var names: Set<String> = []
        var i = 0
        var inCharClass = false

        while i < chars.count {
            let ch = chars[i]
            if ch == "\\" {
                i += (i + 1 < chars.count) ? 2 : 1
                continue
            }
            if inCharClass {
                if ch == "]" { inCharClass = false }
                i += 1
                continue
            }
            if ch == "[" {
                inCharClass = true
                i += 1
                continue
            }
            if ch == "(",
               i + 2 < chars.count,
               chars[i + 1] == "?",
               chars[i + 2] == "<" {
                // Distinguish named capture `(?<name>...)` from lookbehind `(?<=` / `(?<!`.
                let nameStart = i + 3
                if nameStart < chars.count, chars[nameStart] != "=", chars[nameStart] != "!" {
                    var j = nameStart
                    while j < chars.count, chars[j] != ">" {
                        j += 1
                    }
                    if j < chars.count, j > nameStart {
                        let candidate = String(chars[nameStart..<j])
                        if isValidCaptureName(candidate) {
                            names.insert(candidate)
                        }
                        i = j + 1
                        continue
                    }
                }
            }
            i += 1
        }
        return names
    }

    /// Validates a regex trigger pattern statically for ReDoS hazards and compiles it with Swift `Regex`.
    /// Returns the normalized pattern on success.
    public static func validate(_ pattern: String) -> Result<String, RegexTriggerValidationError> {
        let normalized = normalizePattern(pattern)
        switch compile(normalized, isCaseSensitive: true) {
        case .success:
            return .success(normalized)
        case .failure(let error):
            return .failure(error)
        }
    }

    /// Validates and compiles a suffix-anchored `Regex<AnyRegexOutput>` for matching against the
    /// 64-character `CharacterRingBuffer`.
    public static func compile(
        _ pattern: String,
        isCaseSensitive: Bool
    ) -> Result<Regex<AnyRegexOutput>, RegexTriggerValidationError> {
        let normalized = normalizePattern(pattern)
        if let staticError = staticSafetyError(in: normalized) {
            return .failure(staticError)
        }
        let anchored = "(?:\(normalized))\\z"
        do {
            let compiled = try Regex(anchored)
            return .success(isCaseSensitive ? compiled : compiled.ignoresCase())
        } catch {
            return .failure(.invalidSyntax)
        }
    }

    // MARK: - Static ReDoS scanner

    private struct GroupFrame {
        /// True when any atom or child group inside this group carries a variable or repeating quantifier
        /// (`+`, `*`, `?`, `{m,}`, `{m,n}` with `m != n` or `n > 1`, `{m}` with `m > 1`).
        var hasVariableOrRepeatingQuantifier = false
    }

    private enum QuantifierKind {
        /// Can repeat more than once (`+`, `*`, `{m,}`, `{m,n}` with `n > 1`, `{m}` with `m > 1`).
        case repeating
        /// Optional or single (`?`, `{0,1}`, `{1}`, `{0}`).
        case nonRepeating(isVariable: Bool)
    }

    private static func staticSafetyError(in pattern: String) -> RegexTriggerValidationError? {
        guard !pattern.isEmpty else { return .emptyPattern }
        if pattern.count > maxPatternLength {
            return .patternTooLong(limit: maxPatternLength)
        }

        let chars = Array(pattern)
        var i = 0
        var inCharClass = false
        var charClassAtStart = false
        var groupStack: [GroupFrame] = [GroupFrame()]
        // When the most recently completed atom was a parenthesized group, records whether it
        // contained a variable or repeating quantifier.
        var lastAtomWasQuantifiedGroup = false

        while i < chars.count {
            let ch = chars[i]

            if inCharClass {
                if ch == "\\" {
                    i += (i + 1 < chars.count) ? 2 : 1
                    charClassAtStart = false
                    continue
                }
                if ch == "]", !charClassAtStart {
                    inCharClass = false
                    i += 1
                    continue
                }
                charClassAtStart = false
                i += 1
                continue
            }

            if ch == "\\" {
                lastAtomWasQuantifiedGroup = false
                guard i + 1 < chars.count else {
                    return .invalidSyntax
                }
                let next = chars[i + 1]
                // Reject numbered backreferences \1..\9 and named/relative backreferences \k, \g.
                if next >= "1", next <= "9" {
                    return .backreferenceNotAllowed
                }
                if next == "k" || next == "g" {
                    if i + 2 < chars.count {
                        let marker = chars[i + 2]
                        if marker == "<" || marker == "'" || marker == "{" || (marker >= "0" && marker <= "9") || marker == "-" {
                            return .backreferenceNotAllowed
                        }
                    }
                }
                i += 2
                continue
            }

            if ch == "[" {
                lastAtomWasQuantifiedGroup = false
                inCharClass = true
                i += 1
                if i < chars.count, chars[i] == "^" {
                    i += 1
                }
                // A leading `]` immediately after `[` or `[^` is a literal character inside the class.
                charClassAtStart = true
                continue
            }

            if ch == "(" {
                lastAtomWasQuantifiedGroup = false
                // Check for lookarounds: `(?=`, `(?!`, `(?<=`, `(?<!`.
                if i + 2 < chars.count, chars[i + 1] == "?" {
                    let c2 = chars[i + 2]
                    if c2 == "=" || c2 == "!" {
                        return .lookaroundNotAllowed
                    }
                    if c2 == "<", i + 3 < chars.count {
                        let c3 = chars[i + 3]
                        if c3 == "=" || c3 == "!" {
                            return .lookaroundNotAllowed
                        }
                    }
                }
                // Check group nesting depth (groupStack[0] is the root frame).
                if groupStack.count > maxGroupNestingDepth {
                    return .nestingTooDeep(limit: maxGroupNestingDepth)
                }
                groupStack.append(GroupFrame())
                i += 1
                // Skip group header tokens so `?` in `(?:...)` or `(?<name>...)` is not misread as a quantifier.
                if i < chars.count, chars[i] == "?" {
                    i += 1
                    if i < chars.count, chars[i] == "<" {
                        i += 1
                        while i < chars.count, chars[i] != ">" {
                            i += 1
                        }
                        if i < chars.count, chars[i] == ">" {
                            i += 1
                        }
                    } else if i < chars.count, chars[i] == ":" || chars[i] == ">" {
                        i += 1
                    } else {
                        // Inline flags like `(?i)` or `(?i:...)`: advance past flag letters/hyphens.
                        while i < chars.count, chars[i].isLetter || chars[i] == "-" {
                            i += 1
                        }
                        if i < chars.count, chars[i] == ":" {
                            i += 1
                        }
                    }
                }
                continue
            }

            if ch == ")" {
                guard groupStack.count > 1 else {
                    return .invalidSyntax
                }
                let closed = groupStack.removeLast()
                lastAtomWasQuantifiedGroup = closed.hasVariableOrRepeatingQuantifier
                if closed.hasVariableOrRepeatingQuantifier {
                    groupStack[groupStack.count - 1].hasVariableOrRepeatingQuantifier = true
                }
                i += 1
                continue
            }

            if ch == "*" || ch == "+" || ch == "?" {
                let kind: QuantifierKind = (ch == "?") ? .nonRepeating(isVariable: true) : .repeating
                if case .repeating = kind, lastAtomWasQuantifiedGroup {
                    return .nestedQuantifier
                }
                groupStack[groupStack.count - 1].hasVariableOrRepeatingQuantifier = true
                lastAtomWasQuantifiedGroup = false
                i += 1
                // Consume optional lazy (`?`) or possessive (`+`) modifier.
                if i < chars.count, chars[i] == "?" || chars[i] == "+" {
                    i += 1
                }
                continue
            }

            if ch == "{", let parsed = parseBraceQuantifier(chars, from: i) {
                switch parsed {
                case .boundTooLarge:
                    return .quantifierBoundTooLarge(limit: maxQuantifierBound)
                case .quantifier(let kind, let nextIndex):
                    switch kind {
                    case .repeating:
                        if lastAtomWasQuantifiedGroup {
                            return .nestedQuantifier
                        }
                        groupStack[groupStack.count - 1].hasVariableOrRepeatingQuantifier = true
                    case .nonRepeating(let isVariable):
                        if isVariable {
                            groupStack[groupStack.count - 1].hasVariableOrRepeatingQuantifier = true
                        }
                    }
                    lastAtomWasQuantifiedGroup = false
                    i = nextIndex
                    // Consume optional lazy (`?`) or possessive (`+`) modifier.
                    if i < chars.count, chars[i] == "?" || chars[i] == "+" {
                        i += 1
                    }
                    continue
                }
            }

            lastAtomWasQuantifiedGroup = false
            i += 1
        }

        return nil
    }

    private enum BraceQuantifierParseResult {
        case quantifier(QuantifierKind, nextIndex: Int)
        case boundTooLarge
    }

    /// Parses `{m}`, `{m,}`, or `{m,n}` starting at `start` (where `chars[start] == "{"`).
    /// Returns `nil` when `{` does not introduce a valid repetition quantifier (treated as literal).
    private static func parseBraceQuantifier(
        _ chars: [Character],
        from start: Int
    ) -> BraceQuantifierParseResult? {
        var j = start + 1
        var minVal = 0
        var hasMinDigits = false
        while j < chars.count, let digit = chars[j].wholeNumberValue, chars[j].isASCII {
            hasMinDigits = true
            minVal = min(maxQuantifierBound + 1, minVal * 10 + digit)
            j += 1
        }
        guard hasMinDigits, j < chars.count else { return nil }

        if chars[j] == "}" {
            if minVal > maxQuantifierBound { return .boundTooLarge }
            let kind: QuantifierKind = minVal > 1 ? .repeating : .nonRepeating(isVariable: false)
            return .quantifier(kind, nextIndex: j + 1)
        }

        guard chars[j] == "," else { return nil }
        j += 1

        var maxVal = 0
        var hasMaxDigits = false
        while j < chars.count, let digit = chars[j].wholeNumberValue, chars[j].isASCII {
            hasMaxDigits = true
            maxVal = min(maxQuantifierBound + 1, maxVal * 10 + digit)
            j += 1
        }
        guard j < chars.count, chars[j] == "}" else { return nil }

        if minVal > maxQuantifierBound { return .boundTooLarge }
        if !hasMaxDigits {
            // `{m,}` — unbounded repetition.
            return .quantifier(.repeating, nextIndex: j + 1)
        }
        if maxVal > maxQuantifierBound { return .boundTooLarge }
        let kind: QuantifierKind = maxVal > 1
            ? .repeating
            : .nonRepeating(isVariable: minVal != maxVal)
        return .quantifier(kind, nextIndex: j + 1)
    }

    private static func isValidCaptureName(_ name: String) -> Bool {
        guard let first = name.first, first.isLetter || first == "_" else { return false }
        return name.allSatisfy { $0.isLetter || $0.isNumber || $0 == "_" }
    }
}
