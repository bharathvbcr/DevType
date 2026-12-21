import Foundation

// MARK: - Parameterized Trigger Grammar

/// Typed character class for a bounded wildcard slot inside a parameterized trigger
/// (e.g. `{num:digits}`, `{org:word}`, `{id:alnum}`, `{slug:any}`).
public enum ParameterizedSlotKind: String, CaseIterable, Equatable, Hashable, Sendable {
    /// ASCII decimal digits (`0`–`9`).
    case digits
    /// Unicode word characters (letters, numbers, or `_`), matching `AbbreviationMatcher.isWordCharacter`.
    case word
    /// Unicode alphanumeric characters (letters or numbers, no punctuation or underscore).
    case alnum
    /// Any non-whitespace, non-newline character.
    case any

    /// O(1) character predicate with zero regex engine dependency.
    public func matches(_ character: Character) -> Bool {
        switch self {
        case .digits:
            return character.isASCII && character.isNumber
        case .word:
            return AbbreviationMatcher.isWordCharacter(character)
        case .alnum:
            return character.isLetter || character.isNumber
        case .any:
            return !character.isWhitespace && !character.isNewline
        }
    }
}

/// A single named, typed placeholder slot inside a parameterized trigger.
public struct ParameterizedSlot: Equatable, Hashable, Sendable {
    public let name: String
    public let kind: ParameterizedSlotKind

    public init(name: String, kind: ParameterizedSlotKind) {
        self.name = name
        self.kind = kind
    }
}

/// Validation errors returned when parsing a parameterized trigger template.
public enum ParameterizedTriggerError: Error, Equatable, Hashable, Sendable {
    /// Literal prefix before the first `{slot:kind}` has fewer than 2 characters.
    case missingPrefix
    /// No `{name:type}` slot was found.
    case missingSlot
    /// More than `max` slots were declared.
    case tooManySlots(max: Int)
    /// Unclosed `{`, stray `}`, or nested `{` inside a placeholder.
    case unbalancedBraces
    /// Placeholder body is missing `:`, has an empty/invalid identifier name, or empty type.
    case malformedPlaceholder(String)
    /// Slot type is not one of `digits`, `word`, `alnum`, `any`.
    case unknownSlotKind(String)
    /// Two slots declared the same capture name.
    case duplicateSlotName(String)
    /// Two slots appear back-to-back with no literal separator between them.
    case adjacentSlots
}

/// Parsed representation of a structured parameterized trigger:
/// `<prefix>{<name1>:<kind1>}[<separator>{<name2>:<kind2>}][<trailingLiteral>]`.
public struct ParameterizedTriggerTemplate: Equatable, Hashable, Sendable {
    public static let minimumPrefixLength = 2
    public static let maximumSlotCount = 2

    public let rawTrigger: String
    public let prefix: String
    public let slots: [ParameterizedSlot]
    /// Non-empty literal separator between `slots[0]` and `slots[1]` when `slots.count == 2`; empty otherwise.
    public let separator: String
    /// Optional literal text following the final slot (usually empty).
    public let trailingLiteral: String

    /// Minimum character count of any matched trigger text (each slot requires at least 1 character).
    public var minimumMatchedLength: Int {
        prefix.count + slots.count + separator.count + trailingLiteral.count
    }

    public init(
        rawTrigger: String,
        prefix: String,
        slots: [ParameterizedSlot],
        separator: String = "",
        trailingLiteral: String = ""
    ) {
        self.rawTrigger = rawTrigger
        self.prefix = prefix
        self.slots = slots
        self.separator = separator
        self.trailingLiteral = trailingLiteral
    }
}

/// Strict O(n) parser for structured parameterized triggers.
public enum ParameterizedTriggerParser {
    /// Quick syntactic indicator used by editors to distinguish placeholder-bearing triggers from static triggers.
    public static func containsPlaceholderSyntax(_ trigger: String) -> Bool {
        trigger.contains("{") || trigger.contains("}")
    }

    /// True when `trigger` is a valid parameterized trigger template.
    public static func isValid(_ trigger: String) -> Bool {
        if case .success = parse(trigger) { return true }
        return false
    }

    /// Parses `trigger` into a validated `ParameterizedTriggerTemplate` in a single linear pass.
    public static func parse(_ trigger: String) -> Result<ParameterizedTriggerTemplate, ParameterizedTriggerError> {
        let chars = Array(trigger)
        var index = 0
        var literals: [String] = []
        var slots: [ParameterizedSlot] = []
        var seenNames: Set<String> = []
        var currentLiteral = ""

        while index < chars.count {
            let c = chars[index]
            if c == "}" {
                return .failure(.unbalancedBraces)
            }
            if c == "{" {
                literals.append(currentLiteral)
                currentLiteral = ""

                index += 1
                let bodyStart = index
                var foundClose = false
                while index < chars.count {
                    if chars[index] == "{" {
                        return .failure(.unbalancedBraces)
                    }
                    if chars[index] == "}" {
                        foundClose = true
                        break
                    }
                    index += 1
                }
                guard foundClose else {
                    return .failure(.unbalancedBraces)
                }

                let body = String(chars[bodyStart..<index])
                index += 1 // consume '}'

                let slotResult = parseSlotBody(body)
                switch slotResult {
                case .failure(let error):
                    return .failure(error)
                case .success(let slot):
                    if seenNames.contains(slot.name) {
                        return .failure(.duplicateSlotName(slot.name))
                    }
                    seenNames.insert(slot.name)
                    slots.append(slot)
                    if slots.count > ParameterizedTriggerTemplate.maximumSlotCount {
                        return .failure(.tooManySlots(max: ParameterizedTriggerTemplate.maximumSlotCount))
                    }
                }
            } else {
                currentLiteral.append(c)
                index += 1
            }
        }
        literals.append(currentLiteral)

        guard !slots.isEmpty else {
            return .failure(.missingSlot)
        }

        let prefix = literals[0]
        guard prefix.count >= ParameterizedTriggerTemplate.minimumPrefixLength else {
            return .failure(.missingPrefix)
        }

        let separator: String
        let trailingLiteral: String
        if slots.count == 2 {
            separator = literals[1]
            guard !separator.isEmpty else {
                return .failure(.adjacentSlots)
            }
            trailingLiteral = literals[2]
        } else {
            separator = ""
            trailingLiteral = literals[1]
        }

        return .success(ParameterizedTriggerTemplate(
            rawTrigger: trigger,
            prefix: prefix,
            slots: slots,
            separator: separator,
            trailingLiteral: trailingLiteral
        ))
    }

    private static func parseSlotBody(_ body: String) -> Result<ParameterizedSlot, ParameterizedTriggerError> {
        let parts = body.split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false)
        guard parts.count == 2 else {
            return .failure(.malformedPlaceholder(body))
        }
        let name = String(parts[0])
        let kindRaw = String(parts[1])
        guard isValidSlotName(name), !kindRaw.isEmpty else {
            return .failure(.malformedPlaceholder(body))
        }
        guard let kind = ParameterizedSlotKind(rawValue: kindRaw) else {
            return .failure(.unknownSlotKind(kindRaw))
        }
        return .success(ParameterizedSlot(name: name, kind: kind))
    }

    static func isValidSlotName(_ name: String) -> Bool {
        guard let first = name.first, first.isASCII, first.isLetter || first == "_" else {
            return false
        }
        for c in name.dropFirst() {
            guard c.isASCII, c.isLetter || c.isNumber || c == "_" else {
                return false
            }
        }
        return true
    }
}

// MARK: - Precompiled Prefix-Indexed Matcher

/// Immutable, prefix-indexed matcher for parameterized triggers, built once inside
/// `SnippetMatchSnapshot` / `AbbreviationMatcher` so the keystroke path never recompiles templates.
///
/// Runs in strict O(n) time over the 64-character `CharacterRingBuffer` with zero regex engine
/// dependencies and zero backtracking.
public struct ParameterizedTriggerMatcher {
    private struct TwoCharKey: Hashable, Sendable {
        let first: Character
        let second: Character
    }

    private struct CompiledTrigger {
        let snippet: SnippetModel
        let template: ParameterizedTriggerTemplate
        let prefixChars: [Character]
        let prefixLowercased: [Character]
        let separatorChars: [Character]
        let separatorLowercased: [Character]
        let trailingChars: [Character]
        let trailingLowercased: [Character]
        let compiledDelimiterSet: CompiledDelimiterSet?
        let originalIndex: Int

        var isCaseSensitive: Bool { snippet.isCaseSensitive }
        var minimumMatchedLength: Int { template.minimumMatchedLength }
    }

    /// Upper bound on parameterized triggers compiled into one snapshot. Every delimiter-terminated
    /// keystroke (or every keystroke when custom delimiters are present) that misses the literal
    /// table scans the (≤ 64-character) buffer against compiled buckets on the `CGEventTap` thread,
    /// so the per-keystroke worst-case cost grows with this count;
    /// `AuditBenchmarkTests.testParameterizedTriggerKeystrokeCostAtTheSnapshotBound` pins it at the bound.
    public static let maxCompiledParameterizedTriggers = 128

    /// Enabled parameterized triggers past `maxCompiledParameterizedTriggers` (in library order).
    /// They never fire, and `EventTapEngine.silentNoExpandDiagnostics` names them rather than
    /// dropping them quietly.
    public let parameterizedTriggersOverBudget: [String]

    private let bucketsByTwoCharPrefix: [TwoCharKey: [CompiledTrigger]]
    private let compiledScopeRules: [UUID: CompiledScopeRules]
    private let hasCustomDelimiterSets: Bool
    public let count: Int
    // swiftlint:disable:next empty_count - `count` is a stored Int here, not a collection with `isEmpty`.
    public var isEmpty: Bool { count == 0 }

    public static let empty = ParameterizedTriggerMatcher(snippets: [])

    public init(
        snippets: [SnippetModel],
        compiledScopeRules: [UUID: CompiledScopeRules]? = nil
    ) {
        self.compiledScopeRules = compiledScopeRules ?? CompiledScopeRules.buildTable(for: snippets)
        var buckets: [TwoCharKey: [CompiledTrigger]] = [:]
        var hasCustomDelimiters = false
        var total = 0
        var overBudget: [String] = []

        for (index, snippet) in snippets.enumerated()
            where snippet.enabled
            && snippet.isTypedTriggerExpandable
            && snippet.isParameterizedTrigger
            && snippet.resolvedDelimiterMode.requiresDelimiter {
            guard case .success(let template) = ParameterizedTriggerParser.parse(snippet.triggerKeyword) else {
                continue
            }
            let prefixChars = Array(template.prefix)
            guard prefixChars.count >= ParameterizedTriggerTemplate.minimumPrefixLength else {
                continue
            }
            // Only triggers that would compile count against the budget: an invalid or
            // short-prefix trigger past the cap is skipped as invalid, never reported as over budget.
            guard total < Self.maxCompiledParameterizedTriggers else {
                overBudget.append(snippet.triggerKeyword)
                continue
            }
            let prefixLower = prefixChars.map(Self.foldedCharacter)
            let sepChars = Array(template.separator)
            let sepLower = sepChars.map(Self.foldedCharacter)
            let trailChars = Array(template.trailingLiteral)
            let trailLower = trailChars.map(Self.foldedCharacter)

            let delimiterSet = snippet.resolvedDelimiterSet
            let compiledDelimiter: CompiledDelimiterSet?
            if delimiterSet != .allNonWord {
                compiledDelimiter = CompiledDelimiterSet(delimiterSet)
                if case .custom = delimiterSet {
                    hasCustomDelimiters = true
                }
            } else {
                compiledDelimiter = nil
            }

            let compiled = CompiledTrigger(
                snippet: snippet,
                template: template,
                prefixChars: prefixChars,
                prefixLowercased: prefixLower,
                separatorChars: sepChars,
                separatorLowercased: sepLower,
                trailingChars: trailChars,
                trailingLowercased: trailLower,
                compiledDelimiterSet: compiledDelimiter,
                originalIndex: index
            )
            let key = TwoCharKey(first: prefixLower[0], second: prefixLower[1])
            buckets[key, default: []].append(compiled)
            total += 1
        }

        // Order each bucket deterministically: longest literal prefix first, exact-case before
        // case-insensitive, then library order for ties.
        for key in buckets.keys {
            buckets[key]?.sort { lhs, rhs in
                if lhs.prefixChars.count != rhs.prefixChars.count {
                    return lhs.prefixChars.count > rhs.prefixChars.count
                }
                if lhs.isCaseSensitive != rhs.isCaseSensitive {
                    return lhs.isCaseSensitive && !rhs.isCaseSensitive
                }
                return lhs.originalIndex < rhs.originalIndex
            }
        }

        self.bucketsByTwoCharPrefix = buckets
        self.hasCustomDelimiterSets = hasCustomDelimiters
        self.count = total
        self.parameterizedTriggersOverBudget = overBudget
    }

    /// Evaluates parameterized triggers on delimiter completion against `chars` (bounded by the
    /// 64-character ring buffer). Honors `CompiledDelimiterSet`, left word boundaries, and `AppScoped`.
    public func match(characters chars: [Character], bundleID: String? = nil) -> AbbreviationMatch? {
        match(characters: chars, scopeContext: ScopeMatchContext(bundleID: bundleID))
    }

    public func match(characters chars: [Character], scopeContext: ScopeMatchContext) -> AbbreviationMatch? {
        // Minimum possible match: 2-char prefix + 1-char slot + 1-char trailing delimiter = 4 chars.
        let n = chars.count
        guard !isEmpty, n >= 4 else { return nil }

        let trailingChar = chars[n - 1]
        let overridePolicy = scopeContext.expansionPolicyOverride
        let compiledOverrideDelimiterSet = scopeContext.compiledDelimiterSetOverride
            ?? overridePolicy.map { CompiledDelimiterSet($0.delimiterSet) }
        let overrideHasCustomDelimiters: Bool
        if case .custom? = overridePolicy?.delimiterSet {
            overrideHasCustomDelimiters = true
        } else {
            overrideHasCustomDelimiters = false
        }
        if !hasCustomDelimiterSets && !overrideHasCustomDelimiters && AbbreviationMatcher.isWordCharacter(trailingChar) {
            return nil
        }

        let abbrevEnd = n - 1
        let maxStart = abbrevEnd - 3 // leaves at least 2 prefix chars + 1 slot char

        // Scan earliest start first so the longest matching trigger wins.
        var start = 0
        while start <= maxStart {
            let key = TwoCharKey(
                first: Self.foldedCharacter(chars[start]),
                second: Self.foldedCharacter(chars[start + 1])
            )
            if let candidates = bucketsByTwoCharPrefix[key] {
                let startsWithWord = AbbreviationMatcher.isWordCharacter(chars[start])
                let leftBoundaryOK = !startsWithWord
                    || start == 0
                    || !AbbreviationMatcher.isWordCharacter(chars[start - 1])

                if leftBoundaryOK {
                    for compiled in candidates {
                        guard compiled.snippet.appliesTo(
                            context: scopeContext,
                            compiledScope: compiledScopeRules[compiled.snippet.id]
                        ) else { continue }
                        let delimiterOK: Bool
                        if let compiledOverrideDelimiterSet {
                            delimiterOK = compiledOverrideDelimiterSet.contains(trailingChar)
                        } else {
                            delimiterOK = Self.isDelimiter(trailingChar, for: compiled)
                        }
                        guard delimiterOK else { continue }
                        if let captured = Self.evaluate(compiled, in: chars, start: start, end: abbrevEnd) {
                            let matchedText = String(chars[start..<abbrevEnd])
                            let terminator = String(trailingChar)
                            let effectiveMode = overridePolicy?.delimiterMode ?? compiled.snippet.resolvedDelimiterMode
                            return AbbreviationMatch(
                                snippet: compiled.snippet,
                                backspaces: matchedText.count + terminator.count,
                                terminator: terminator,
                                triggerLength: matchedText.count,
                                matchedText: matchedText,
                                captures: captured,
                                needsURLVerification: compiled.snippet.requiresDeferredURLVerification(for: scopeContext),
                                effectiveDelimiterMode: effectiveMode
                            )
                        }
                    }
                }
            }
            start += 1
        }
        return nil
    }

    /// Strict O(L) evaluation with zero backtracking for 1-slot and 2-slot templates.
    private static func evaluate(
        _ compiled: CompiledTrigger,
        in chars: [Character],
        start: Int,
        end: Int
    ) -> [String: String]? {
        let spanLength = end - start
        guard spanLength >= compiled.minimumMatchedLength else { return nil }

        // 1. Verify literal prefix.
        let prefixLen = compiled.prefixChars.count
        if !matchesLiteral(
            chars: chars,
            at: start,
            exact: compiled.prefixChars,
            lowercased: compiled.prefixLowercased,
            caseSensitive: compiled.isCaseSensitive
        ) {
            return nil
        }

        // 2. Verify optional trailing literal.
        let trailingLen = compiled.trailingChars.count
        let slotRegionEnd = end - trailingLen
        if trailingLen > 0, !matchesLiteral(
            chars: chars,
            at: slotRegionEnd,
            exact: compiled.trailingChars,
            lowercased: compiled.trailingLowercased,
            caseSensitive: compiled.isCaseSensitive
        ) {
            return nil
        }

        let slotRegionStart = start + prefixLen
        guard slotRegionStart < slotRegionEnd else { return nil }

        let slots = compiled.template.slots
        if slots.count == 1 {
            let slot = slots[0]
            for index in slotRegionStart..<slotRegionEnd where !slot.kind.matches(chars[index]) {
                return nil
            }
            return [slot.name: String(chars[slotRegionStart..<slotRegionEnd])]
        }

        // 2-slot template with non-empty literal separator:
        // Backward pass computes the earliest index from which slot2 matches through slotRegionEnd,
        // then forward pass scans slot1 once — mathematically guaranteed O(L) with zero backtracking.
        let slot1 = slots[0]
        let slot2 = slots[1]
        let sepLen = compiled.separatorChars.count
        guard slotRegionEnd - slotRegionStart >= sepLen + 2 else { return nil }

        var slot2ValidFrom = slotRegionEnd
        while slot2ValidFrom > slotRegionStart && slot2.kind.matches(chars[slot2ValidFrom - 1]) {
            slot2ValidFrom -= 1
        }
        // Slot 2 must match at least 1 character at the end of the region.
        guard slot2ValidFrom < slotRegionEnd else { return nil }

        let latestSepStart = slotRegionEnd - sepLen - 1
        var sepStart = slotRegionStart
        while sepStart <= latestSepStart {
            if sepStart > slotRegionStart,
               sepStart + sepLen >= slot2ValidFrom,
               matchesLiteral(
                   chars: chars,
                   at: sepStart,
                   exact: compiled.separatorChars,
                   lowercased: compiled.separatorLowercased,
                   caseSensitive: compiled.isCaseSensitive
               ) {
                let firstValue = String(chars[slotRegionStart..<sepStart])
                let secondValue = String(chars[(sepStart + sepLen)..<slotRegionEnd])
                return [slot1.name: firstValue, slot2.name: secondValue]
            }
            if !slot1.kind.matches(chars[sepStart]) {
                return nil
            }
            sepStart += 1
        }

        return nil
    }

    private static func matchesLiteral(
        chars: [Character],
        at offset: Int,
        exact: [Character],
        lowercased: [Character],
        caseSensitive: Bool
    ) -> Bool {
        if caseSensitive {
            for i in 0..<exact.count where chars[offset + i] != exact[i] {
                return false
            }
        } else {
            for i in 0..<lowercased.count where foldedCharacter(chars[offset + i]) != lowercased[i] {
                return false
            }
        }
        return true
    }

    private static func isDelimiter(_ character: Character, for compiled: CompiledTrigger) -> Bool {
        if let custom = compiled.compiledDelimiterSet {
            return custom.contains(character)
        }
        return !AbbreviationMatcher.isWordCharacter(character)
    }

    /// Allocation-free ASCII folding with Unicode fallback.
    private static func foldedCharacter(_ character: Character) -> Character {
        if let ascii = character.asciiValue {
            if ascii >= 65 && ascii <= 90 {
                return Character(UnicodeScalar(ascii + 32))
            }
            return character
        }
        let lowered = String(character).lowercased()
        return lowered.first ?? character
    }
}
