import Foundation

/// Shared `strftime` / TextExpander date-token to UTS #35 `DateFormatter` pattern converter.
///
/// Used by both `EspansoImporter` (format strings inside date variables) and
/// `TextExpanderDateTokenTranslator` (inline tokens inside TextExpander snippet bodies).
enum StrftimeDateFormatConverter {
    struct MatchedToken: Equatable {
        let pattern: String
        let rawToken: String
        let nextIndex: String.Index
    }

    /// Standard TextExpander 3-character tokens (`%1m`, `%1d`, `%1H`, `%1I`).
    private static let textExpanderTwoCharCodes: [String: String] = [
        "1m": "M",
        "1d": "d",
        "1H": "H",
        "1I": "h"
    ]

    /// Standard TextExpander 2-character tokens (`%Y`, `%y`, `%m`, `%d`, `%e`, `%B`, `%b`,
    /// `%A`, `%a`, `%H`, `%I`, `%M`, `%S`, `%p`, `%Z`, `%z`, `%j`).
    private static let textExpanderOneCharCodes: [Character: String] = [
        "Y": "yyyy",
        "y": "yy",
        "m": "MM",
        "d": "dd",
        "e": "d",
        "B": "MMMM",
        "b": "MMM",
        "A": "EEEE",
        "a": "EEE",
        "H": "HH",
        "I": "hh",
        "M": "mm",
        "S": "ss",
        "p": "a",
        "Z": "zzz",
        "z": "Z",
        "j": "DDD"
    ]

    /// Additional POSIX/chrono `strftime` tokens supported in Espanso `date` format strings.
    private static let extraStrftimeOneCharCodes: [Character: String] = [
        "h": "MMM",
        "k": "H",
        "l": "h",
        "P": "a",
        "F": "yyyy-MM-dd",
        "T": "HH:mm:ss",
        "R": "HH:mm",
        "D": "MM/dd/yy"
    ]

    /// Matches a TextExpander 3-character date token (`%1m`, `%1d`, `%1H`, `%1I`) at `index`.
    static func matchTextExpanderThreeCharToken(
        in text: String,
        at index: String.Index
    ) -> MatchedToken? {
        guard index < text.endIndex, text[index] == "%" else { return nil }
        let first = text.index(after: index)
        guard first < text.endIndex else { return nil }
        let second = text.index(after: first)
        guard second < text.endIndex else { return nil }

        let code = String(text[first...second])
        guard let pattern = textExpanderTwoCharCodes[code] else { return nil }
        let next = text.index(after: second)
        return MatchedToken(
            pattern: pattern,
            rawToken: String(text[index..<next]),
            nextIndex: next
        )
    }

    /// Matches a TextExpander 2-character date token (`%Y`, `%m`, `%d`, ...) at `index`.
    static func matchTextExpanderTwoCharToken(
        in text: String,
        at index: String.Index
    ) -> MatchedToken? {
        guard index < text.endIndex, text[index] == "%" else { return nil }
        let codeIndex = text.index(after: index)
        guard codeIndex < text.endIndex else { return nil }
        guard let pattern = textExpanderOneCharCodes[text[codeIndex]] else { return nil }
        let next = text.index(after: codeIndex)
        return MatchedToken(
            pattern: pattern,
            rawToken: String(text[index..<next]),
            nextIndex: next
        )
    }

    /// Converts common Espanso/chrono and TextExpander `strftime` format strings into
    /// UTS #35 `DateFormatter` patterns.
    static func convertStrftimeToDateFormat(_ strftime: String) -> String {
        var result = ""
        var literalBuffer = ""

        func flushLiteral() {
            guard !literalBuffer.isEmpty else { return }
            let needsQuoting = literalBuffer.contains {
                ($0 >= "A" && $0 <= "Z") || ($0 >= "a" && $0 <= "z")
            }
            if needsQuoting {
                let escaped = literalBuffer.replacingOccurrences(of: "'", with: "''")
                result += "'\(escaped)'"
            } else {
                result += literalBuffer
            }
            literalBuffer = ""
        }

        var index = strftime.startIndex
        while index < strftime.endIndex {
            let ch = strftime[index]
            if ch == "%" {
                if let matched = matchTextExpanderThreeCharToken(in: strftime, at: index) {
                    flushLiteral()
                    result += matched.pattern
                    index = matched.nextIndex
                    continue
                }
                let next = strftime.index(after: index)
                guard next < strftime.endIndex else {
                    literalBuffer.append(ch)
                    break
                }
                let code = strftime[next]
                if code == "%" {
                    literalBuffer.append("%")
                    index = strftime.index(after: next)
                    continue
                }
                if let mapped = textExpanderOneCharCodes[code] ?? extraStrftimeOneCharCodes[code] {
                    flushLiteral()
                    result += mapped
                } else {
                    literalBuffer.append("%")
                    literalBuffer.append(code)
                }
                index = strftime.index(after: next)
                continue
            }
            literalBuffer.append(ch)
            index = strftime.index(after: index)
        }
        flushLiteral()
        return result
    }
}

/// Translates TextExpander `strftime` date/time tokens and stateful `%@<offset>%` prefixes
/// into native DevType `%date:<pattern>%` / `%date:<pattern>:<offset>%` macros during import.
///
/// Design invariants:
/// - Runs strictly at import time inside `TEImporter`; does not alter runtime `MacroParser`.
/// - Preserves existing DevType macros (`%filltext:...%`, `%date:...%`, `%snippet:...%`,
///   `%key:...%`, etc.) verbatim without scanning inside their bodies.
/// - Preserves URL percent-encoded hex sequences (e.g. `%EC%B0%A8`, `%20`, `%B0`, `%A8`)
///   verbatim with zero false diagnostics.
/// - Preserves standalone `%@<offset>%` tokens that have no following date tokens.
enum TextExpanderDateTokenTranslator {
    struct TextEdit: Equatable {
        let range: Range<String.Index>
        let replacement: String
    }

    struct TranslationResult: Equatable {
        let originalText: String
        let text: String
        let didTranslate: Bool
        let unsupportedTokens: [String]
        let edits: [TextEdit]
    }

    private enum Segment {
        case literal(text: String, range: Range<String.Index>)
        case preservedMacro(text: String, range: Range<String.Index>)
        case offsetPrefix(rawToken: String, offsetSpec: String, parsed: DateOffset, range: Range<String.Index>)
        case dateToken(rawToken: String, pattern: String, range: Range<String.Index>)
        case unsupportedDirective(rawToken: String, range: Range<String.Index>)
    }

    /// Delimited DevType macro keywords (kept aligned with `MacroParser`).
    private static let delimitedKeywords = [
        "filltext", "fillarea", "fillpopup", "filldate", "fillpart", "fillcond", "fillbranch",
        "snippet", "key", "date",
        "random", "counter", "case", "uuid",
        "shell", "script"
    ]

    /// Bare DevType macro literals (kept aligned with `MacroParser`).
    private static let bareMacroLiterals = [
        "%fillpartend%",
        "%fillcondend%",
        "%caseend%",
        "%uuid%"
    ]

    /// Separators that can safely be coalesced between two contiguous date tokens
    /// inside a single `%date:<pattern>%` macro.
    private static let safeSeparatorCharacters: Set<Character> = [
        "-", "/", ":", ",", " ", "."
    ]

    /// Unsupported `strftime` / TextExpander date directives that remain literal and emit a
    /// `.downgraded` (`.unsupportedPlaceholder`) diagnostic. TextExpander itself has no
    /// `%D`/`%F`/`%T`/`%R`/`%h`/`%k`/`%l`/`%P` (Espanso does; see `extraStrftimeOneCharCodes`),
    /// so in a TextExpander body they are reported rather than translated.
    private static let unsupportedStrftimeDirectives: Set<Character> = [
        "c", "x", "X", "U", "W", "V", "w", "u", "G", "g", "C", "s", "Q", "r",
        "D", "F", "T", "R", "h", "k", "l", "P"
    ]

    /// Unsupported TextExpander 3-character directives (`%1M`, `%1S`, `%1h`); the supported
    /// ones (`%1m`, `%1d`, `%1H`, `%1I`) are matched earlier as date tokens.
    private static let unsupportedOnePrefixedDirectives: Set<Character> = ["M", "S", "h"]

    /// Characters allowed inside a POSIX/GNU strftime flag prefix (`%-m`, `%_d`, `%0m`).
    private static let strftimeFlagModifiers: Set<Character> = ["-", "_", "0"]

    /// Maximum length of a `%@<offset>%` body before treating it as plain text.
    private static let maxOffsetBodyLength = 48

    static func translate(_ text: String) -> TranslationResult {
        guard text.contains("%") else {
            return TranslationResult(
                originalText: text,
                text: text,
                didTranslate: false,
                unsupportedTokens: [],
                edits: []
            )
        }

        let segments = tokenize(text)
        let statefulOffsetIndices = resolveStatefulOffsets(in: segments)

        var output = ""
        output.reserveCapacity(text.count)
        var edits: [TextEdit] = []
        var unsupportedTokens: [String] = []
        var activeOffset: String?
        var didTranslate = false

        var segmentIndex = 0
        while segmentIndex < segments.count {
            switch segments[segmentIndex] {
            case .literal(let literal, _):
                output += literal
                segmentIndex += 1

            case .preservedMacro(let raw, _):
                output += raw
                segmentIndex += 1

            case .unsupportedDirective(let rawToken, _):
                output += rawToken
                unsupportedTokens.append(rawToken)
                segmentIndex += 1

            case .offsetPrefix(let rawToken, let offsetSpec, let parsed, let range):
                if statefulOffsetIndices.contains(segmentIndex) {
                    activeOffset = parsed.isZero ? nil : offsetSpec
                    edits.append(TextEdit(range: range, replacement: ""))
                } else {
                    output += rawToken
                }
                segmentIndex += 1

            case .dateToken(_, let firstPattern, let firstRange):
                var pattern = firstPattern
                var runEnd = firstRange.upperBound
                var cursor = segmentIndex + 1

                while cursor < segments.count {
                    if case .dateToken(_, let nextPattern, let nextRange) = segments[cursor] {
                        pattern += nextPattern
                        runEnd = nextRange.upperBound
                        cursor += 1
                        continue
                    }
                    if case .literal(let sep, _) = segments[cursor],
                       isSafeSeparator(sep),
                       cursor + 1 < segments.count,
                       case .dateToken(_, let nextPattern, let nextRange) = segments[cursor + 1] {
                        pattern += sep
                        pattern += nextPattern
                        runEnd = nextRange.upperBound
                        cursor += 2
                        continue
                    }
                    break
                }

                let macro: String
                if let offset = activeOffset {
                    macro = "%date:\(pattern):\(offset)%"
                } else {
                    macro = "%date:\(pattern)%"
                }
                output += macro
                edits.append(TextEdit(range: firstRange.lowerBound..<runEnd, replacement: macro))
                didTranslate = true
                segmentIndex = cursor
            }
        }

        return TranslationResult(
            originalText: text,
            text: output,
            didTranslate: didTranslate,
            unsupportedTokens: unsupportedTokens,
            edits: edits
        )
    }

    /// Translates TextExpander date tokens inside an `NSAttributedString` while preserving
    /// styling attributes and embedded `NSTextAttachment` ranges.
    static func translate(
        _ attributed: NSAttributedString
    ) -> (attributed: NSAttributedString, result: TranslationResult) {
        let sourceText = attributed.string
        let result = translate(sourceText)
        guard !result.edits.isEmpty else {
            return (attributed, result)
        }

        let mutable = NSMutableAttributedString(attributedString: attributed)
        for edit in result.edits.reversed() {
            let nsRange = NSRange(edit.range, in: sourceText)
            mutable.replaceCharacters(in: nsRange, with: edit.replacement)
        }
        return (mutable, result)
    }

    // MARK: - Tokenization

    private static func tokenize(_ text: String) -> [Segment] {
        var segments: [Segment] = []
        var literalStart: String.Index?
        var allowance = MacroParser.scanAllowance(for: text)

        func flushLiteral(upTo end: String.Index) {
            guard let start = literalStart else { return }
            if start < end {
                segments.append(.literal(text: String(text[start..<end]), range: start..<end))
            }
            literalStart = nil
        }

        var index = text.startIndex
        while index < text.endIndex {
            guard text[index] == "%" else {
                if literalStart == nil { literalStart = index }
                index = text.index(after: index)
                continue
            }

            // 1. Preserve existing DevType macros verbatim.
            if let nextIndex = matchPreservedDevTypeMacro(in: text, at: index, allowance: &allowance) {
                flushLiteral(upTo: index)
                segments.append(.preservedMacro(
                    text: String(text[index..<nextIndex]),
                    range: index..<nextIndex
                ))
                index = nextIndex
                continue
            }

            // 2. Stateful `%@<offset>%` prefix (or invalid `%@<bad>%` directive).
            if let offsetMatch = matchOffsetDirective(in: text, at: index) {
                flushLiteral(upTo: index)
                switch offsetMatch {
                case .valid(let rawToken, let offsetSpec, let parsed, let nextIndex):
                    segments.append(.offsetPrefix(
                        rawToken: rawToken,
                        offsetSpec: offsetSpec,
                        parsed: parsed,
                        range: index..<nextIndex
                    ))
                    index = nextIndex
                case .unsupported(let rawToken, let nextIndex):
                    segments.append(.unsupportedDirective(
                        rawToken: rawToken,
                        range: index..<nextIndex
                    ))
                    index = nextIndex
                }
                continue
            }

            // 3. TextExpander 3-character tokens (`%1m`, `%1d`, `%1H`, `%1I`).
            // Checked before `%<hex><hex>` so `%1d` is recognized as 1-digit day.
            if let matched = StrftimeDateFormatConverter.matchTextExpanderThreeCharToken(
                in: text,
                at: index
            ) {
                flushLiteral(upTo: index)
                segments.append(.dateToken(
                    rawToken: matched.rawToken,
                    pattern: matched.pattern,
                    range: index..<matched.nextIndex
                ))
                index = matched.nextIndex
                continue
            }

            // 4. Preserve URL percent-encoded hex sequences (`%EC`, `%B0`, `%A8`, `%20`, ...).
            if let hexEnd = matchPercentEncodedHexByte(in: text, at: index) {
                if literalStart == nil { literalStart = index }
                index = hexEnd
                continue
            }

            // 5. TextExpander 2-character tokens (`%Y`, `%m`, `%d`, `%B`, `%e`, ...).
            if let matched = StrftimeDateFormatConverter.matchTextExpanderTwoCharToken(
                in: text,
                at: index
            ) {
                flushLiteral(upTo: index)
                segments.append(.dateToken(
                    rawToken: matched.rawToken,
                    pattern: matched.pattern,
                    range: index..<matched.nextIndex
                ))
                index = matched.nextIndex
                continue
            }

            // 6. Unsupported strftime directives (e.g. `%W`, `%U`, `%V`, `%s`, `%c`, `%-m`).
            if let unsupportedEnd = matchUnsupportedDirective(in: text, at: index) {
                flushLiteral(upTo: index)
                segments.append(.unsupportedDirective(
                    rawToken: String(text[index..<unsupportedEnd]),
                    range: index..<unsupportedEnd
                ))
                index = unsupportedEnd
                continue
            }

            // 7. Plain literal `%` (e.g. `50% off`, `100%`).
            if literalStart == nil { literalStart = index }
            index = text.index(after: index)
        }

        flushLiteral(upTo: text.endIndex)
        return segments
    }

    // MARK: - Offset Resolution

    /// Determines which `.offsetPrefix` segments act as stateful prefixes for later date tokens.
    ///
    /// A `%@<offset>%` is stateful if:
    /// - A `.dateToken` appears after it before the next `.offsetPrefix`, OR
    /// - It is directly adjacent to a subsequent stateful `.offsetPrefix` (which replaces it).
    ///
    /// Otherwise, it is a standalone `%@<offset>%` and is preserved verbatim.
    private static func resolveStatefulOffsets(in segments: [Segment]) -> Set<Int> {
        var stateful: Set<Int> = []
        for idx in segments.indices {
            guard case .offsetPrefix = segments[idx] else { continue }
            var cursor = idx + 1
            var foundDate = false
            var sawOnlyAdjacentOffsets = true
            while cursor < segments.count {
                switch segments[cursor] {
                case .dateToken:
                    foundDate = true
                case .offsetPrefix:
                    if !sawOnlyAdjacentOffsets {
                        cursor = segments.count
                        continue
                    }
                case .literal, .preservedMacro, .unsupportedDirective:
                    sawOnlyAdjacentOffsets = false
                }
                if foundDate {
                    stateful.insert(idx)
                    break
                }
                cursor += 1
            }
        }
        return stateful
    }

    // MARK: - Matchers

    private static func isSafeSeparator(_ text: String) -> Bool {
        !text.isEmpty && text.allSatisfy { safeSeparatorCharacters.contains($0) }
    }

    private static func isASCIIHexDigit(_ ch: Character) -> Bool {
        guard let scalar = ch.unicodeScalars.first, ch.unicodeScalars.count == 1 else {
            return false
        }
        switch scalar.value {
        case 0x30...0x39, 0x41...0x46, 0x61...0x66:
            return true
        default:
            return false
        }
    }

    private static func matchPercentEncodedHexByte(
        in text: String,
        at index: String.Index
    ) -> String.Index? {
        let first = text.index(after: index)
        guard first < text.endIndex, isASCIIHexDigit(text[first]) else { return nil }
        let second = text.index(after: first)
        guard second < text.endIndex, isASCIIHexDigit(text[second]) else { return nil }
        return text.index(after: second)
    }

    private enum OffsetDirectiveMatch {
        case valid(rawToken: String, offsetSpec: String, parsed: DateOffset, nextIndex: String.Index)
        case unsupported(rawToken: String, nextIndex: String.Index)
    }

    private static func matchOffsetDirective(
        in text: String,
        at index: String.Index
    ) -> OffsetDirectiveMatch? {
        let rest = text[index...]
        guard rest.hasPrefix("%@") else { return nil }
        let bodyStart = text.index(index, offsetBy: 2)
        var cursor = bodyStart
        var scanned = 0
        while cursor < text.endIndex, scanned <= maxOffsetBodyLength {
            let ch = text[cursor]
            if ch == "%" {
                let rawBody = String(text[bodyStart..<cursor])
                let trimmed = rawBody.trimmingCharacters(in: .whitespacesAndNewlines)
                let nextIndex = text.index(after: cursor)
                let rawToken = String(text[index..<nextIndex])
                if let parsed = DateOffset.parse(trimmed) {
                    return .valid(
                        rawToken: rawToken,
                        offsetSpec: trimmed,
                        parsed: parsed,
                        nextIndex: nextIndex
                    )
                }
                if !trimmed.isEmpty,
                   !rawBody.contains(where: { $0.isWhitespace || $0.isNewline }) {
                    return .unsupported(rawToken: rawToken, nextIndex: nextIndex)
                }
                return nil
            }
            if ch.isNewline {
                return nil
            }
            cursor = text.index(after: cursor)
            scanned += 1
        }
        return nil
    }

    private static func matchUnsupportedDirective(
        in text: String,
        at index: String.Index
    ) -> String.Index? {
        let first = text.index(after: index)
        guard first < text.endIndex else { return nil }
        let firstChar = text[first]

        // Flagged strftime directives such as `%-m`, `%_d`, `%0m`.
        if strftimeFlagModifiers.contains(firstChar) {
            let second = text.index(after: first)
            if second < text.endIndex {
                let letter = text[second]
                if letter.isASCII && letter.isLetter {
                    return text.index(after: second)
                }
            }
            return nil
        }

        if firstChar == "1" {
            let second = text.index(after: first)
            if second < text.endIndex, unsupportedOnePrefixedDirectives.contains(text[second]) {
                return text.index(after: second)
            }
            return nil
        }

        if unsupportedStrftimeDirectives.contains(firstChar) {
            return text.index(after: first)
        }
        return nil
    }

    private static func matchPreservedDevTypeMacro(
        in text: String,
        at index: String.Index,
        allowance: inout Int
    ) -> String.Index? {
        let rest = text[index...]

        if rest.hasPrefix("%|") {
            return text.index(index, offsetBy: 2)
        }
        if rest.hasPrefix("%clipboard"),
           !barePrefixMatchIsGreedy(in: text, at: index, prefixLength: "%clipboard".count) {
            return text.index(index, offsetBy: "%clipboard".count)
        }
        if rest.hasPrefix("%selection"),
           !barePrefixMatchIsGreedy(in: text, at: index, prefixLength: "%selection".count) {
            return text.index(index, offsetBy: "%selection".count)
        }
        for literal in bareMacroLiterals where rest.hasPrefix(literal) {
            return text.index(index, offsetBy: literal.count)
        }

        for keyword in delimitedKeywords {
            let prefix = "%\(keyword):"
            guard rest.hasPrefix(prefix) else { continue }
            let bodyStart = text.index(index, offsetBy: prefix.count)
            let honorsEscapes = keyword != "key" && keyword != "fillcond" && keyword != "fillbranch"
            guard let endIndex = scanDelimitedMacroEnd(
                in: rest,
                from: bodyStart,
                allowance: &allowance,
                honorsEscapes: honorsEscapes
            ) else {
                return nil
            }
            return endIndex
        }
        return nil
    }

    private static func barePrefixMatchIsGreedy(
        in text: String,
        at start: String.Index,
        prefixLength: Int
    ) -> Bool {
        let after = text.index(start, offsetBy: prefixLength)
        guard after < text.endIndex else { return false }
        let next = text[after]
        return next.isLetter || next.isNumber || next == "_"
    }

    private static func scanDelimitedMacroEnd(
        in rest: Substring,
        from bodyStart: Substring.Index,
        allowance: inout Int,
        honorsEscapes: Bool
    ) -> String.Index? {
        var cursor = bodyStart
        while cursor < rest.endIndex {
            guard allowance > 0 else { return nil }
            allowance -= 1
            if rest[cursor] == "%" {
                let next = rest.index(after: cursor)
                if honorsEscapes, next < rest.endIndex, rest[next] == "%",
                   !MacroParser.sectionMarkerFollows(rest[rest.index(after: next)...]) {
                    cursor = rest.index(after: next)
                    continue
                }
                return next
            }
            cursor = rest.index(after: cursor)
        }
        guard allowance > 0 else { return nil }
        allowance -= rest.distance(from: bodyStart, to: rest.endIndex)
        guard let legacy = rest[bodyStart...].firstIndex(of: "%") else { return nil }
        return rest.index(after: legacy)
    }
}
