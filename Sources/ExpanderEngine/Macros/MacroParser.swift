// Adapted from SnipKey Kit (MIT) — Copyright 2026 SnipKey contributors

import Foundation

/// Parses TextExpander-compatible macros inside snippet content.
///
/// Supported syntax (verified against real TextExpander 5 data):
///   %filltext:name=X%  %filltext:name=X:default=Y%     single-line fill-in
///   %fillarea:name=X:default=Y%                        multi-line fill-in
///   %fillpopup:name=X:default=option one:option two%   popup fill-in (inline default=)
///   %fillpopup:name=X:option one:option two:default=Y% popup fill-in (trailing default=)
///   %fillpart:name=X:default=yes% ... %fillpartend%    optional section
///   %snippet:ABBREV%                                   nested snippet
///   %clipboard                                         current clipboard text
///   %key:enter%  %key:return%  %key:tab%               key press after expansion
///   %|                                                 cursor position
///   %date:FORMAT%                                      date/time (DateFormatter pattern)
///
/// §3.5 additions (all backwards compatible — previously these were left as literal text):
///   %date:iso:+1d%   %@+1D%                            date arithmetic
///   %uuid%           %random:1-100%   %counter:name%   generated values
///   %case:upper% ... %caseend%                         case transform block
///
/// §3.6: inside a macro body, `%%` is an escaped literal `%`, so
/// `%filltext:name=D:default=50%%off%` yields the default `50%off` instead of truncating at the
/// first `%`. When a body has no unescaped terminator the parser falls back to the historical
/// first-`%` rule, so templates written against the old parser keep rendering identically.
///
/// Unknown %-sequences (e.g. URL-encoded text like %EC%B0%A8) are left as-is.
public enum MacroToken: Equatable {
    case text(String)
    case fillText(name: String, defaultValue: String, rememberLastValue: Bool = false)
    case fillArea(name: String, defaultValue: String, rememberLastValue: Bool = false)
    case fillPopup(name: String, options: [String], defaultValue: String, rememberLastValue: Bool = false)
    case fillDate(name: String, format: String, defaultValue: String, rememberLastValue: Bool = false)
    case fillPartStart(name: String, defaultOn: Bool, rememberLastValue: Bool = false)
    case fillPartEnd
    case fillCondStart(name: String, options: [String], defaultValue: String, rememberLastValue: Bool = false)
    case fillBranch(name: String)
    case fillCondEnd
    case snippet(abbreviation: String)
    case clipboard
    case selection
    case key(String)
    case cursor
    case date(format: String)
    case textExpanderDateToken(token: String, pattern: String)
    case dateOffset(spec: String)
    // §3.5 — additive cases. Existing tokens keep their exact payloads.
    case uuid(spec: String)
    case random(spec: String)
    case counter(name: String, step: Int)
    case caseStart(TextCaseTransform)
    case caseChainStart([TextCaseTransform])
    case caseEnd
    case shell(command: String)
    case script(command: String)
    case url(spec: String?)
    case app
    case appID
    case window
    case user
    case username
}

/// A parsed `MacroToken` paired with its exact UTF-16 source range in the input string.
public struct LocatedMacroToken: Equatable {
    public let token: MacroToken
    public let range: NSRange

    public init(token: MacroToken, range: NSRange) {
        self.token = token
        self.range = range
    }
}

/// A single predicate that must hold for a dependent fill-in field to be active/visible.
public enum FillFieldCondition: Equatable, Hashable, Sendable {
    /// Active when the `%fillpart:` field with `fieldID` is enabled (`value.lowercased() != "no"`).
    case partEnabled(fieldID: Int)
    /// Active when the `%fillcond:` field with `fieldID` has `branch` selected.
    case branchSelected(fieldID: Int, branch: String)

    public func isSatisfied(by values: [Int: String], defaults: [Int: String] = [:]) -> Bool {
        switch self {
        case .partEnabled(let fieldID):
            let raw = values[fieldID] ?? defaults[fieldID] ?? "yes"
            return raw.lowercased() != "no"
        case .branchSelected(let fieldID, let branch):
            let raw = values[fieldID] ?? defaults[fieldID] ?? ""
            return raw == branch
        }
    }
}

/// A fill-in field presented to the user before expansion.
public struct FillField: Identifiable, Equatable {
    public enum Kind: Equatable {
        case text
        case area
        case popup(options: [String])
        case date(format: String)
        case part // optional section toggle
        case conditional(options: [String]) // multi-branch conditional section selector
    }
    public let id: Int
    public let name: String
    public let kind: Kind
    public let defaultValue: String
    /// The authored default expression prior to dynamic macro evaluation.
    /// Matches `defaultValue` for static defaults and non-text/area fields.
    public let rawDefaultValue: String
    /// Disjunction of condition conjunctions under which this field is active/visible.
    /// Empty means the field is unconditionally visible (appears at top level at least once).
    public let visibilityPaths: [[FillFieldCondition]]
    /// True when the snippet author explicitly opted this field into remembering its last submitted value (`remember=yes`).
    public let rememberLastValue: Bool

    public init(
        id: Int,
        name: String,
        kind: Kind,
        defaultValue: String,
        rawDefaultValue: String? = nil,
        visibilityPaths: [[FillFieldCondition]] = [],
        rememberLastValue: Bool = false
    ) {
        self.id = id
        self.name = name
        self.kind = kind
        self.defaultValue = defaultValue
        self.rawDefaultValue = rawDefaultValue ?? defaultValue
        self.visibilityPaths = visibilityPaths
        self.rememberLastValue = rememberLastValue
    }

    /// True when this `.text` or `.area` field's authored default contains a dynamic macro expression.
    public var hasDynamicDefault: Bool {
        switch kind {
        case .text, .area:
            return rawDefaultValue != defaultValue || MacroRenderer.containsDynamicDefault(rawDefaultValue)
        case .date:
            return DateOffset.parse(rawDefaultValue) != nil
        case .popup, .part, .conditional:
            return false
        }
    }

    public func isVisible(for values: [Int: String], defaults: [Int: String] = [:]) -> Bool {
        guard !visibilityPaths.isEmpty else { return true }
        return visibilityPaths.contains { path in
            path.allSatisfy { $0.isSatisfied(by: values, defaults: defaults) }
        }
    }
}

/// A structured piece of a fill-in template used to render surrounding prose
/// and live inline controls in document order.
public enum FillInSegment: Equatable {
    case text(String)
    case field(FillField)
    case optionalSection(field: FillField, children: [FillInSegment])
}

/// Structured inline document model for fill-in presentation.
public struct FillInDocument: Equatable {
    public let segments: [FillInSegment]
    public let fields: [FillField]

    public init(segments: [FillInSegment], fields: [FillField]) {
        self.segments = segments
        self.fields = fields
    }

    /// Fallback document when only flat `FillField` metadata is available.
    public static func fallback(fields: [FillField]) -> FillInDocument {
        var segments: [FillInSegment] = []
        for (index, field) in fields.enumerated() {
            if index > 0 {
                segments.append(.text("\n"))
            }
            switch field.kind {
            case .part:
                segments.append(.optionalSection(field: field, children: []))
            default:
                segments.append(.field(field))
            }
        }
        return FillInDocument(segments: segments, fields: fields)
    }
}

public struct RenderResult: Equatable {
    public var text: String
    /// Number of characters (graphemes) after the cursor marker; 0 = cursor at end.
    public var cursorOffsetFromEnd: Int
    /// Key names (e.g. "enter") to press after inserting the text.
    public var trailingKeys: [String]
    public var failure: MacroRenderFailure?
    /// True when any `%key:` token appeared before trailing position (preceding text or cursor).
    public var hasInlineKey: Bool = false
}

public enum MacroParser {

    // MARK: - Parsing

    /// Keywords using the `%keyword:body%` shape.
    private static let delimitedKeywords = [
        "filltext", "fillarea", "fillpopup", "filldate", "fillpart", "fillcond", "fillbranch",
        "snippet", "key", "date",
        // §3.5
        "random", "counter", "case", "uuid",
        // Opt-in approved shell & script macros
        "shell", "script",
        // Native context macros with optional part specifier
        "url"
    ]

    /// Keywords using the bare `%keyword%` shape (no body).
    private static let bareKeywords: [(literal: String, token: MacroToken)] = [
        (literal: "%fillpartend%", token: .fillPartEnd),
        (literal: "%fillcondend%", token: .fillCondEnd),
        // §3.5
        (literal: "%caseend%", token: .caseEnd),
        (literal: "%uuid%", token: .uuid(spec: "")),
        // Native context macros
        (literal: "%url%", token: .url(spec: nil)),
        (literal: "%app%", token: .app),
        (literal: "%app_id%", token: .appID),
        (literal: "%window%", token: .window),
        (literal: "%user%", token: .user),
        (literal: "%username%", token: .username)
    ]

    public static func parse(_ content: String) -> [MacroToken] {
        parseLocated(content).map(\.token)
    }

    /// Parses `content` into `LocatedMacroToken` values paired with their exact UTF-16 `NSRange`
    /// in `content`. Preserves `U+FFFC` (`NSTextAttachment.character`) as passthrough literal text
    /// so rich-text callers can slice `NSAttributedString` ranges directly from the token stream.
    public static func parseLocated(_ content: String) -> [LocatedMacroToken] {
        var tokens: [LocatedMacroToken] = []
        var text = ""
        var textStartUTF16 = 0
        var utf16Offset = 0
        var i = content.startIndex
        var allowance = scanAllowance(for: content)
        var sawDateOffset = false

        func flushText() {
            if !text.isEmpty {
                let length = utf16Offset - textStartUTF16
                tokens.append(LocatedMacroToken(
                    token: .text(text),
                    range: NSRange(location: textStartUTF16, length: length)
                ))
                text = ""
            }
        }

        func appendLiteralChar(_ ch: Character) {
            if text.isEmpty {
                textStartUTF16 = utf16Offset
            }
            text.append(ch)
            utf16Offset += ch.utf16.count
        }

        func appendMacro(_ token: MacroToken, nextIndex: String.Index) {
            flushText()
            let length = content[i..<nextIndex].utf16.count
            tokens.append(LocatedMacroToken(
                token: token,
                range: NSRange(location: utf16Offset, length: length)
            ))
            utf16Offset += length
            i = nextIndex
        }

        while i < content.endIndex {
            let ch = content[i]
            guard ch == "%" else {
                appendLiteralChar(ch)
                i = content.index(after: i)
                continue
            }
            let rest = content[i...]
            if rest.hasPrefix("%|") {
                appendMacro(.cursor, nextIndex: content.index(i, offsetBy: 2))
                continue
            }
            if rest.hasPrefix("%clipboard"), !clipboardMatchIsGreedy(in: content, at: i) {
                appendMacro(.clipboard, nextIndex: content.index(i, offsetBy: "%clipboard".count))
                continue
            }
            if rest.hasPrefix("%selection"), !selectionMatchIsGreedy(in: content, at: i) {
                appendMacro(.selection, nextIndex: content.index(i, offsetBy: "%selection".count))
                continue
            }
            if let bare = bareKeywords.first(where: { rest.hasPrefix($0.literal) }) {
                appendMacro(bare.token, nextIndex: content.index(i, offsetBy: bare.literal.count))
                continue
            }
            if let (token, consumed) = parseDelimitedMacro(rest, allowance: &allowance) {
                if case .dateOffset = token {
                    sawDateOffset = true
                }
                appendMacro(token, nextIndex: content.index(i, offsetBy: consumed))
                continue
            }
            if let matched = matchTextExpanderDateToken(in: content, at: i) {
                appendMacro(
                    .textExpanderDateToken(token: matched.token, pattern: matched.pattern),
                    nextIndex: content.index(i, offsetBy: matched.consumed)
                )
                continue
            }
            // Not a recognized macro — keep the literal '%'.
            appendLiteralChar(ch)
            i = content.index(after: i)
        }
        flushText()

        // Preserve standalone `%@+1D%` behavior: an offset with no following TextExpander
        // strftime date token renders immediately as a localized medium date (`.date(format:)`).
        if sawDateOffset {
            var hasFollowingTEDateToken = false
            for idx in stride(from: tokens.count - 1, through: 0, by: -1) {
                switch tokens[idx].token {
                case .textExpanderDateToken:
                    hasFollowingTEDateToken = true
                case .dateOffset(let spec):
                    if !hasFollowingTEDateToken {
                        tokens[idx] = LocatedMacroToken(
                            token: .date(format: spec),
                            range: tokens[idx].range
                        )
                    }
                default:
                    break
                }
            }
        }
        return tokens
    }

    /// Matches a canonical TextExpander strftime date/time token at `start` (which must point to `%`),
    /// applying a strict O(1) URL-encoding disambiguation guard so percent-encoded hex pairs such as
    /// `%EC%B0%A8`, `%20%B0%d0`, or `%e2%80%99` remain literal text.
    static func matchTextExpanderDateToken(
        in content: String,
        at start: String.Index
    ) -> (token: String, pattern: String, consumed: Int)? {
        guard start < content.endIndex, content[start] == "%" else { return nil }
        let idx1 = content.index(after: start)
        guard idx1 < content.endIndex else { return nil }
        let ch1 = content[idx1]

        // 3-character TextExpander tokens (`%1m`, `%1d`, `%1H`, `%1I`).
        if ch1 == "1" {
            let idx2 = content.index(after: idx1)
            if idx2 < content.endIndex {
                let idx3 = content.index(after: idx2)
                let candidate = String(content[start..<idx3])
                if let pattern = DateFormatLibrary.textExpanderDatePattern(for: candidate) {
                    // `%1d` is itself a valid `%XX` hex pair; refuse it in URL/hex-escape context.
                    if candidate == "%1d",
                       isInHexEscapeOrURLContext(in: content, tokenStart: start, tokenEnd: idx3) {
                        return nil
                    }
                    return (candidate, pattern, 3)
                }
            }
        }

        // 2-character strftime tokens (`%Y`, `%m`, `%d`, `%B`, `%e`, ...).
        let idx2 = content.index(after: idx1)
        let candidate = String(content[start..<idx2])
        guard let pattern = DateFormatLibrary.textExpanderDatePattern(for: candidate) else {
            return nil
        }

        // Strict URL-encoding disambiguation: if the token's letter is an ASCII hex digit
        // (`A`, `a`, `B`, `b`, `d`, `e`) and the immediately following character is an ASCII
        // hex digit (`0-9`, `A-F`, `a-f`), this is a percent-encoded byte (e.g. `%B0`, `%A8`,
        // `%d0`, `%d9`, `%e2`), not a strftime date token.
        if isASCIIHexDigit(ch1), idx2 < content.endIndex, isASCIIHexDigit(content[idx2]) {
            return nil
        }

        return (candidate, pattern, 2)
    }

    static func isASCIIHexDigit(_ character: Character) -> Bool {
        guard let scalar = character.unicodeScalars.first,
              character.unicodeScalars.count == 1 else {
            return false
        }
        return isASCIIHexCodeUnit(UInt16(scalar.value))
    }

    static func isASCIIHexCodeUnit(_ unit: UInt16) -> Bool {
        (unit >= 48 && unit <= 57) // 0-9
            || (unit >= 65 && unit <= 70) // A-F
            || (unit >= 97 && unit <= 102) // a-f
    }

    private static func isInHexEscapeOrURLContext(
        in content: String,
        tokenStart: String.Index,
        tokenEnd: String.Index
    ) -> Bool {
        if hasPrecedingHexEscape(in: content, before: tokenStart)
            || hasFollowingHexEscape(in: content, at: tokenEnd) {
            return true
        }
        // Bounded lookbehind (at most 64 characters without whitespace) for a URL scheme (`://`).
        var cursor = tokenStart
        var steps = 0
        var slashRun = 0
        while cursor > content.startIndex, steps < 64 {
            cursor = content.index(before: cursor)
            steps += 1
            let ch = content[cursor]
            if ch.isWhitespace {
                return false
            }
            if ch == "/" {
                slashRun += 1
            } else if ch == ":", slashRun >= 2 {
                return true
            } else {
                slashRun = 0
            }
        }
        return false
    }

    private static func hasPrecedingHexEscape(in content: String, before index: String.Index) -> Bool {
        guard index > content.startIndex else { return false }
        let p1 = content.index(before: index)
        guard p1 > content.startIndex, isASCIIHexDigit(content[p1]) else { return false }
        let p2 = content.index(before: p1)
        guard p2 > content.startIndex, isASCIIHexDigit(content[p2]) else { return false }
        let p3 = content.index(before: p2)
        return content[p3] == "%"
    }

    private static func hasFollowingHexEscape(in content: String, at index: String.Index) -> Bool {
        guard index < content.endIndex, content[index] == "%" else { return false }
        let n1 = content.index(after: index)
        guard n1 < content.endIndex, isASCIIHexDigit(content[n1]) else { return false }
        let n2 = content.index(after: n1)
        return n2 < content.endIndex && isASCIIHexDigit(content[n2])
    }

    /// §3.6: `%clipboard` has no terminator, so the old prefix match was greedy —
    /// `%clipboardless` rendered as `<clipboard>less`. Refuse the match when a word character
    /// follows; that text is almost certainly not a macro.
    private static func clipboardMatchIsGreedy(in content: String, at start: String.Index) -> Bool {
        barePrefixMatchIsGreedy(in: content, at: start, prefixLength: "%clipboard".count)
    }

    private static func selectionMatchIsGreedy(in content: String, at start: String.Index) -> Bool {
        barePrefixMatchIsGreedy(in: content, at: start, prefixLength: "%selection".count)
    }

    private static func barePrefixMatchIsGreedy(
        in content: String,
        at start: String.Index,
        prefixLength: Int
    ) -> Bool {
        let after = content.index(start, offsetBy: prefixLength)
        guard after < content.endIndex else { return false }
        let next = content[after]
        return next.isLetter || next.isNumber || next == "_"
    }

    /// A macro body plus where it ended.
    private struct ScannedBody {
        /// Body text with `%%` escapes resolved to a single `%`.
        let text: String
        /// Characters consumed from the start of the macro, including the closing `%`.
        let consumed: Int
        /// Index of the closing `%` inside the scanned substring.
        let terminator: Substring.Index
    }

    /// §3.6: Scans a macro body, treating `%%` as an escaped literal `%`. Falls back to the
    /// historical "first `%` wins" rule when no unescaped terminator exists, so nothing that
    /// parsed before parses differently now.
    /// Characters `scanBody` may examine across one pass over a document.
    ///
    /// A scan that finds no unescaped terminator runs to the end of the input, building the whole
    /// remainder as it goes — and the parser then restarts it at the next `%`. Text that is mostly
    /// macro-shaped markers costs one full-length scan per marker, because `%case:upper%%case:upper%`
    /// reads every adjacent `%%` as an escape and never terminates. At the importer's 100,000
    /// character replacement cap that measured roughly two seconds of synchronous work on whichever
    /// thread asked — and the snippet list renders a preview per row, the editor one per keystroke.
    ///
    /// Ordinary text is nowhere near this. A `%` only reaches `scanBody` when it already looks like
    /// `%keyword:` or `%@`, and a real body is a handful of characters, so the allowance is four
    /// times the input purely so no plausible document can reach it. Once it is spent the remaining
    /// `%` are literal text rather than the start of another full-length scan.
    static func scanAllowance(for content: String) -> Int {
        max(200_000, content.count * 4)
    }

    /// Fill-in macros and section markers that legitimately follow a fill-in body back to back,
    /// as the Fill-In Builder composes them: `%fillpart:name=P:default=yes%%fillcond:…%`,
    /// `%filltext:name=X%%fillbranch:B%`, `…%%fillcondend%`, `…%%fillpartend%`. A `%%` followed
    /// by one is a terminator and the next macro, not an escaped percent; `50%%off` still escapes.
    /// The bare `%selection` and `%clipboard` tokens follow a body the same way
    /// (`%case:upper%%selection%caseend%`): a literal `%selection` inside a body is not a thing
    /// anyone writes, while the case block around the selection is the documented composition.
    private static let sectionMarkersAfterBody = [
        "fillbranch:", "fillcond:", "fillcondend%", "fillpart:", "fillpartend%",
        "filltext:", "fillarea:", "fillpopup:", "filldate:", "selection", "clipboard", "caseend%",
        "url%", "url:", "app%", "app_id%", "window%", "user%", "username%"
    ]

    /// True when `text` (the characters after a `%%` pair) starts one of `sectionMarkersAfterBody`.
    static func sectionMarkerFollows(_ text: Substring) -> Bool {
        sectionMarkersAfterBody.contains { text.hasPrefix($0) }
    }

    /// Bare value macros that may be written, `%%`-escaped, as a field's dynamic default.
    private static let escapedDefaultMacros = [
        "selection%", "clipboard%", "url%", "url:host%", "url:path%",
        "app%", "app_id%", "window%", "user%", "username%"
    ]

    /// `…default=%%selection%` writes the bare macro as the field's dynamic default. The closing
    /// `%` is what tells this apart from an empty default that is simply followed by the token.
    private static func escapedMacroOpensDefault(body: String, following: Substring) -> Bool {
        body.hasSuffix(":default=") && escapedDefaultMacros.contains { following.hasPrefix($0) }
    }

    private static func scanBody(
        _ rest: Substring,
        from bodyStart: Substring.Index,
        allowance: inout Int,
        honorsEscapes: Bool = true
    ) -> ScannedBody? {
        var body = ""
        var index = bodyStart
        while index < rest.endIndex {
            guard allowance > 0 else { return nil }
            allowance -= 1
            let character = rest[index]
            if character == "%" {
                let next = rest.index(after: index)
                if honorsEscapes, next < rest.endIndex, rest[next] == "%",
                   !sectionMarkerFollows(rest[rest.index(after: next)...])
                   || escapedMacroOpensDefault(body: body, following: rest[rest.index(after: next)...]) {
                    body.append("%")
                    index = rest.index(after: next)
                    continue
                }
                return ScannedBody(
                    text: body,
                    consumed: rest.distance(from: rest.startIndex, to: index) + 1,
                    terminator: index
                )
            }
            body.append(character)
            index = rest.index(after: index)
        }
        // No unescaped terminator — legacy behavior. Charged too: it is a second pass over the
        // same characters, and on marker-dense input it is reached once per marker.
        guard allowance > 0 else { return nil }
        allowance -= rest.distance(from: bodyStart, to: rest.endIndex)
        guard let legacy = rest[bodyStart...].firstIndex(of: "%") else { return nil }
        return ScannedBody(
            text: String(rest[bodyStart..<legacy]),
            consumed: rest.distance(from: rest.startIndex, to: legacy) + 1,
            terminator: legacy
        )
    }

    /// Parses macros of the form %keyword:body% and returns the token plus
    /// the number of characters consumed.
    private static func parseDelimitedMacro(
        _ rest: Substring,
        allowance: inout Int
    ) -> (MacroToken, Int)? {
        // §3.5: TextExpander-style date math, `%@+1D%`.
        // Offsets never contain `%`, so `honorsEscapes` must be false: otherwise `%@+1D%%Y-%m-%d`
        // would read `%%` as an escaped percent and swallow `%Y` into the offset body.
        if rest.hasPrefix("%@") {
            let bodyStart = rest.index(rest.startIndex, offsetBy: 2)
            if let scanned = scanBody(rest, from: bodyStart, allowance: &allowance, honorsEscapes: false),
               DateOffset.parse(scanned.text) != nil {
                return (.dateOffset(spec: scanned.text), scanned.consumed)
            }
            return nil
        }
        for keyword in delimitedKeywords {
            let prefix = "%\(keyword):"
            guard rest.hasPrefix(prefix) else { continue }
            let bodyStart = rest.index(rest.startIndex, offsetBy: prefix.count)
            // A key name, conditional header, or branch label never contains `%`, and consecutive
            // macros are written back to back (`%key:tab%%key:enter%`,
            // `%fillcond:name=T:A:B%%fillbranch:A%%filltext:name=X%`). Reading `%%` as an escaped
            // percent there would swallow the next macro.
            let honorsEscapes = keyword != "key" && keyword != "fillcond" && keyword != "fillbranch"
            guard let scanned = scanBody(
                rest,
                from: bodyStart,
                allowance: &allowance,
                honorsEscapes: honorsEscapes
            ) else { return nil }
            guard let token = makeToken(keyword: keyword, body: scanned.text) else { return nil }
            return (token, scanned.consumed)
        }
        return nil
    }

    private static func makeToken(keyword: String, body: String) -> MacroToken? {
        switch keyword {
        case "snippet":
            return .snippet(abbreviation: body)
        case "key":
            // §3.6: keep the author's casing (`%key:Enter%`). `TextInjectionPipeline`'s
            // `keyCode(forTrailingKeyName:)` lower-cases at use time, so behavior is unchanged
            // while the text round-trips losslessly through `resolveNested`.
            return .key(body)
        case "date":
            return .date(format: body)
        case "uuid":
            return .uuid(spec: body)
        case "random":
            return .random(spec: body)
        case "counter":
            let spec = MacroCounterSpec.parse(body)
            return .counter(name: spec.name, step: spec.step)
        case "case":
            guard let transforms = TextCaseTransform.chain(named: body) else { return nil }
            if transforms.count == 1 {
                return .caseStart(transforms[0])
            }
            return .caseChainStart(transforms)
        case "shell":
            return .shell(command: body)
        case "script":
            return .script(command: body)
        case "url":
            let normalized = body.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if normalized.isEmpty {
                return .url(spec: nil)
            }
            if normalized == "host" || normalized == "path" {
                return .url(spec: normalized)
            }
            return nil
        case "fillpopup":
            let parsed = parseFillPopupBody(body)
            return .fillPopup(
                name: parsed.name,
                options: parsed.options,
                defaultValue: parsed.defaultValue,
                rememberLastValue: parsed.rememberLastValue
            )
        case "filldate":
            let parsed = parseFillDateBody(body)
            return .fillDate(
                name: parsed.name,
                format: parsed.format,
                defaultValue: parsed.defaultValue,
                rememberLastValue: parsed.rememberLastValue
            )
        case "fillcond":
            // Same header grammar as a popup; a header that lists only a default
            // (`name=T:default=A`) still takes its options from the `%fillbranch:` labels.
            let parsed = parseFillPopupBody(body, isConditionalHeader: true)
            return .fillCondStart(
                name: parsed.name,
                options: parsed.options,
                defaultValue: parsed.defaultValue,
                rememberLastValue: parsed.rememberLastValue
            )
        case "fillbranch":
            return .fillBranch(name: body)
        case "filltext", "fillarea", "fillpart":
            var name = ""
            var defaultValue = ""
            var rememberLastValue = false
            let beforeDefault: String
            if let clause = rangeOfDefaultClause(in: body) {
                defaultValue = String(body[clause.upperBound...])
                beforeDefault = String(body[..<clause.lowerBound])
            } else {
                beforeDefault = body
            }
            for part in beforeDefault.components(separatedBy: ":") {
                if part.hasPrefix("name=") {
                    name = String(part.dropFirst("name=".count))
                } else if part.hasPrefix("remember=") {
                    rememberLastValue = String(part.dropFirst("remember=".count)).lowercased() == "yes"
                } else if part.hasPrefix("width=") || part.hasPrefix("height=") {
                    // Sizing hints are not modeled; `resolveNested` no longer re-serializes
                    // from the token model, so they survive nesting untouched (§3.6).
                    continue
                }
            }
            switch keyword {
            case "filltext":
                return .fillText(name: name, defaultValue: defaultValue, rememberLastValue: rememberLastValue)
            case "fillarea":
                return .fillArea(name: name, defaultValue: defaultValue, rememberLastValue: rememberLastValue)
            case "fillpart":
                let on = defaultValue.lowercased() != "no"
                return .fillPartStart(name: name, defaultOn: on, rememberLastValue: rememberLastValue)
            default: return nil
            }
        default:
            return nil
        }
    }

    /// Parses a `%fillpopup:` (or `%fillcond:` header) body. `default=` may appear inline
    /// (`name=X:default=A:B`) or trailing (`name=X:A:B:default=A`); the first non-empty one
    /// wins, and it is also an option at the position it was written (TextExpander's popup
    /// semantics). Because `:` separates options, a default never contains one.
    ///
    /// A conditional header may list no options at all (`name=T:default=A`) and take them from
    /// the `%fillbranch:` labels that follow. With `isConditionalHeader`, a header whose only
    /// option-like part is its default therefore lists no options, so branch inference still runs.
    static func parseFillPopupBody(
        _ body: String,
        isConditionalHeader: Bool = false
    ) -> (name: String, options: [String], defaultValue: String, rememberLastValue: Bool) {
        var name = ""
        var defaultValue = ""
        var rememberLastValue = false
        var options: [String] = []
        var seenOptions: Set<String> = []
        var listsExplicitOptions = false

        for part in popupBodyParts(body) {
            if part.hasPrefix("name=") {
                name = String(part.dropFirst("name=".count))
            } else if part.hasPrefix("remember=") {
                rememberLastValue = String(part.dropFirst("remember=".count)).lowercased() == "yes"
            } else if part.hasPrefix("width=") || part.hasPrefix("height=") {
                // Sizing hints are not modeled; `resolveNested` no longer re-serializes
                // from the token model, so they survive nesting untouched (§3.6).
                continue
            } else if part.hasPrefix("default=") {
                let value = String(part.dropFirst("default=".count))
                guard !value.isEmpty else { continue }
                if defaultValue.isEmpty {
                    defaultValue = value
                }
                if seenOptions.insert(value).inserted {
                    options.append(value)
                }
            } else if !part.isEmpty {
                listsExplicitOptions = true
                if seenOptions.insert(part).inserted {
                    options.append(part)
                }
            }
        }

        if isConditionalHeader, !listsExplicitOptions {
            options = []
        }
        return (name, options, defaultValue, rememberLastValue)
    }

    /// Splits a popup body on `:`, except inside a `{{…}}` tag (`{{date:iso}}` is one value).
    /// Unbalanced braces are ordinary text, so such a body splits on every `:` as before.
    private static func popupBodyParts(_ body: String) -> [String] {
        var parts: [String] = []
        var open = 0
        for piece in body.components(separatedBy: ":") {
            if open > 0 {
                parts[parts.count - 1] += ":" + piece
            } else {
                parts.append(piece)
            }
            open = max(0, open + piece.components(separatedBy: "{{").count - piece.components(separatedBy: "}}").count)
        }
        return open > 0 ? body.components(separatedBy: ":") : parts
    }

    private static func rangeOfDefaultClause(in body: String) -> Range<String.Index>? {
        let token = "default="
        if body.hasPrefix(token) {
            return body.startIndex..<body.index(body.startIndex, offsetBy: token.count)
        }
        return body.range(of: ":" + token)
    }

    private static let fillDateClausePrefixes = [
        "name=", "format=", "default=", "remember=", "width=", "height="
    ]

    /// Parses a `%filldate:...%` body while preserving colons inside custom `format=` patterns
    /// (such as `HH:mm` or `yyyy-MM-dd HH:mm:ss`) and ISO datetime `default=` values.
    /// Splits only on `:` immediately followed by a recognized clause key.
    static func parseFillDateBody(
        _ body: String
    ) -> (name: String, format: String, defaultValue: String, rememberLastValue: Bool) {
        var name = ""
        var format = ""
        var defaultValue = ""
        var rememberLastValue = false

        var clauses: [String] = []
        var clauseStart = body.startIndex
        var cursor = body.startIndex
        while cursor < body.endIndex {
            if body[cursor] == ":" {
                let afterColon = body.index(after: cursor)
                let remainder = body[afterColon...]
                if fillDateClausePrefixes.contains(where: { remainder.hasPrefix($0) }) {
                    clauses.append(String(body[clauseStart..<cursor]))
                    clauseStart = afterColon
                }
            }
            cursor = body.index(after: cursor)
        }
        clauses.append(String(body[clauseStart..<body.endIndex]))

        for clause in clauses {
            if clause.hasPrefix("name=") {
                name = String(clause.dropFirst("name=".count))
            } else if clause.hasPrefix("format=") {
                format = String(clause.dropFirst("format=".count))
            } else if clause.hasPrefix("default=") {
                defaultValue = String(clause.dropFirst("default=".count))
            } else if clause.hasPrefix("remember=") {
                rememberLastValue = String(clause.dropFirst("remember=".count)).lowercased() == "yes"
            } else if clause.hasPrefix("width=") || clause.hasPrefix("height=") {
                continue
            }
        }

        let trimmedFormat = format.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedFormat = trimmedFormat.isEmpty ? DateFormatLibrary.defaultFillDateFormat : trimmedFormat
        return (name, resolvedFormat, defaultValue, rememberLastValue)
    }

    // MARK: - Nested snippets

    /// Aggregate work bounds for one nested-snippet resolution pass.
    ///
    /// The per-level depth cap (10) bounds recursion *depth*, but not *fan-out*:
    /// a library where each snippet references ten others costs 10ᴸ leaf
    /// expansions for L levels, so an ordinary-looking chain could hang the event
    /// tap (or exhaust memory) when a single trigger is typed. This budget caps
    /// total resolutions and total produced output per pass; once exhausted,
    /// remaining references are emitted literally — the same fail-safe behavior as
    /// an unresolved reference or depth-cap exhaustion.
    public final class NestedSnippetBudget {
        /// Total `%snippet:` / `{{snippet:}}` substitutions one pass may perform.
        public static let defaultMaxResolutions = 10_000
        /// Hard ceiling on UTF-16 output produced by substitutions in one pass.
        public static let defaultMaxOutputUTF16Count = 2_000_000

        public let maxResolutions: Int
        public let maxOutputUTF16Count: Int
        private(set) var resolutionsPerformed = 0
        private(set) var outputUTF16Count = 0

        public init(
            maxResolutions: Int = NestedSnippetBudget.defaultMaxResolutions,
            maxOutputUTF16Count: Int = NestedSnippetBudget.defaultMaxOutputUTF16Count
        ) {
            self.maxResolutions = max(1, maxResolutions)
            self.maxOutputUTF16Count = max(1, maxOutputUTF16Count)
        }

        var canResolveMore: Bool {
            resolutionsPerformed < maxResolutions && outputUTF16Count < maxOutputUTF16Count
        }

        func recordResolution(producedUTF16Count: Int) {
            resolutionsPerformed += 1
            outputUTF16Count += max(0, producedUTF16Count)
        }
    }

    /// Resolves `%snippet:ABBREV%` references **in place**.
    ///
    /// §3.6: the previous implementation re-parsed the whole string into tokens and rebuilt it
    /// through `literal(of:)`, so any snippet that referenced another permanently lost fill-in
    /// `width=` / `height=` clauses and had `%key:Enter%` normalized to `%key:enter%`. Now
    /// everything outside a `%snippet:` macro is copied verbatim and only the reference itself is
    /// substituted, which makes the transform lossless by construction.
    ///
    /// Pass `budget` explicitly when this call is part of a larger resolution (e.g. the mustache
    /// engine resolving one reference of many) so aggregate work stays bounded across the whole
    /// expansion; the default creates a fresh budget per top-level call.
    public static func resolveNested(
        _ content: String,
        lookup: (String) -> String?,
        depth: Int = 0,
        budget: NestedSnippetBudget = NestedSnippetBudget()
    ) -> String {
        guard depth < 10, content.contains("%snippet:"), budget.canResolveMore else { return content }

        let marker = "%snippet:"
        var result = ""
        var i = content.startIndex
        // Same unterminated-scan exposure as `parse`: `%snippet:a%%snippet:a%…` reads as one body
        // running to the end, restarted at every marker. `NestedSnippetBudget` bounds how much
        // text resolution may *produce*; this bounds how much it may *read* getting there.
        var allowance = scanAllowance(for: content)

        while i < content.endIndex {
            guard content[i] == "%" else {
                result.append(content[i])
                i = content.index(after: i)
                continue
            }
            let rest = content[i...]
            guard rest.hasPrefix(marker) else {
                result.append(content[i])
                i = content.index(after: i)
                continue
            }
            let bodyStart = rest.index(rest.startIndex, offsetBy: marker.count)
            guard let scanned = scanBody(rest, from: bodyStart, allowance: &allowance) else {
                result.append(content[i])
                i = content.index(after: i)
                continue
            }
            if let nested = lookup(scanned.text), budget.canResolveMore {
                let expanded = resolveNested(nested, lookup: lookup, depth: depth + 1, budget: budget)
                budget.recordResolution(producedUTF16Count: expanded.utf16.count)
                result += expanded
            } else {
                // Unresolved or over-budget: emit the original source text byte-for-byte.
                result += String(rest[rest.startIndex...scanned.terminator])
            }
            i = content.index(i, offsetBy: scanned.consumed)
        }
        return result
    }

    /// Best-effort re-serialization of a single token.
    ///
    /// §3.6: no longer used by `resolveNested` (it was the source of the sizing/casing loss).
    /// Kept public for editors and diagnostics that need a canonical macro string.
    public static func literal(of token: MacroToken) -> String {
        switch token {
        case .text(let s): return s
        case .fillText(let n, let d, let remember):
            var body = "name=\(n)"
            if remember { body += ":remember=yes" }
            if !d.isEmpty { body += ":default=\(d)" }
            return "%filltext:\(body)%"
        case .fillArea(let n, let d, let remember):
            var body = "name=\(n)"
            if remember { body += ":remember=yes" }
            if !d.isEmpty { body += ":default=\(d)" }
            return "%fillarea:\(body)%"
        case .fillPopup(let n, let opts, let d, let remember):
            var body = "name=\(n)"
            if remember { body += ":remember=yes" }
            for o in opts { body += ":\(o)" }
            if !d.isEmpty { body += ":default=\(d)" }
            return "%fillpopup:\(body)%"
        case .fillDate(let n, let f, let d, let remember):
            let trimmedFormat = f.trimmingCharacters(in: .whitespacesAndNewlines)
            let effectiveFormat = trimmedFormat.isEmpty ? DateFormatLibrary.defaultFillDateFormat : trimmedFormat
            var body = "name=\(n):format=\(effectiveFormat)"
            if remember { body += ":remember=yes" }
            if !d.isEmpty { body += ":default=\(d)" }
            return "%filldate:\(body)%"
        case .fillPartStart(let n, let on, let remember):
            var body = "name=\(n)"
            if remember { body += ":remember=yes" }
            body += ":default=\(on ? "yes" : "no")"
            return "%fillpart:\(body)%"
        case .fillPartEnd: return "%fillpartend%"
        case .fillCondStart(let n, let opts, let d, let remember):
            var body = "name=\(n)"
            if remember { body += ":remember=yes" }
            for o in opts { body += ":\(o)" }
            if !d.isEmpty { body += ":default=\(d)" }
            return "%fillcond:\(body)%"
        case .fillBranch(let name): return "%fillbranch:\(name)%"
        case .fillCondEnd: return "%fillcondend%"
        case .snippet(let a): return "%snippet:\(a)%"
        case .clipboard: return "%clipboard"
        case .selection: return "%selection"
        case .key(let k): return "%key:\(k)%"
        case .cursor: return "%|"
        case .date(let f): return "%date:\(f)%"
        case .textExpanderDateToken(let token, _): return token
        case .dateOffset(let spec): return "%@\(spec)%"
        case .uuid(let spec): return spec.isEmpty ? "%uuid%" : "%uuid:\(spec)%"
        case .random(let spec): return "%random:\(spec)%"
        case .counter(let name, let step):
            return step == 1 ? "%counter:\(name)%" : "%counter:\(name):\(step > 0 ? "+" : "")\(step)%"
        case .caseStart(let transform): return "%case:\(transform.rawValue)%"
        case .caseChainStart(let transforms):
            return "%case:\(transforms.map(\.rawValue).joined(separator: " | "))%"
        case .caseEnd: return "%caseend%"
        case .shell(let command): return "%shell:\(command)%"
        case .script(let command): return "%script:\(command)%"
        case .url(let spec):
            if let spec, !spec.isEmpty {
                return "%url:\(spec)%"
            }
            return "%url%"
        case .app: return "%app%"
        case .appID: return "%app_id%"
        case .window: return "%window%"
        case .user: return "%user%"
        case .username: return "%username%"
        }
    }

    // MARK: - Fill-in fields

    /// Repeated fill-ins share one field only when both the name and the kind (text, area, popup,
    /// part) agree; repeated popups still share the first one's options, as #147 intends. A name
    /// reused with another kind is a different question for the user: collapsing it let the first
    /// occurrence win, so a popup reusing a text field's name lost its options.
    enum FillFieldKindClass: Hashable {
        case text, area, popup, date, part, conditional

        init(_ kind: FillField.Kind) {
            switch kind {
            case .text: self = .text
            case .area: self = .area
            case .popup: self = .popup
            case .date: self = .date
            case .part: self = .part
            case .conditional: self = .conditional
            }
        }
    }

    struct FillFieldKey: Hashable {
        let kind: FillFieldKindClass
        let name: String
    }

    struct FillFieldPlan {
        let fields: [FillField]
        /// Maps each fill-in token index in `tokens` to its canonical `FillField.id`.
        let tokenFieldIDs: [Int: Int]
        /// Dependency condition paths per canonical `FillField.id` (empty = unconditional).
        let fieldVisibilityPaths: [Int: [[FillFieldCondition]]]
    }

    private enum PlanScopeFrame {
        case part(fieldID: Int)
        case cond(fieldID: Int, currentBranch: String?)

        var condition: FillFieldCondition? {
            switch self {
            case .part(let fieldID):
                return .partEnabled(fieldID: fieldID)
            case .cond(let fieldID, let branch):
                guard let branch else { return nil }
                return .branchSelected(fieldID: fieldID, branch: branch)
            }
        }

        var isPart: Bool {
            if case .part = self { return true }
            return false
        }

        var isCond: Bool {
            if case .cond = self { return true }
            return false
        }
    }

    /// Collects direct `%fillbranch:` names for each `.fillCondStart` token index so headers that
    /// omit explicit options still expose every declared branch in declaration order.
    private static func inferredBranchOptionsByCondIndex(in tokens: [MacroToken]) -> [Int: [String]] {
        var result: [Int: [String]] = [:]
        var openCondIndices: [Int] = []
        for (index, token) in tokens.enumerated() {
            switch token {
            case .fillCondStart:
                openCondIndices.append(index)
            case .fillBranch(let name):
                if let condIndex = openCondIndices.last, !name.isEmpty {
                    var list = result[condIndex] ?? []
                    if !list.contains(name) {
                        list.append(name)
                        result[condIndex] = list
                    }
                }
            case .fillCondEnd:
                _ = openCondIndices.popLast()
            default:
                break
            }
        }
        return result
    }

    static func fillFieldPlan(in tokens: [MacroToken]) -> FillFieldPlan {
        struct DraftField {
            let id: Int
            let name: String
            let kind: FillField.Kind
            let defaultValue: String
            var rememberLastValue: Bool
            var unconditional = false
            var paths: [[FillFieldCondition]] = []
        }

        var drafts: [DraftField] = []
        var tokenFieldIDs: [Int: Int] = [:]
        var canonicalIDByKey: [FillFieldKey: Int] = [:]
        var scopeStack: [PlanScopeFrame] = []
        let inferredBranches = inferredBranchOptionsByCondIndex(in: tokens)

        func currentVisibilityPath() -> [FillFieldCondition]? {
            var path: [FillFieldCondition] = []
            for frame in scopeStack {
                switch frame {
                case .part(let fieldID):
                    path.append(.partEnabled(fieldID: fieldID))
                case .cond(let fieldID, let branch):
                    // Tokens between `%fillcond:...%` and its first `%fillbranch:` never render.
                    guard let branch else { return nil }
                    path.append(.branchSelected(fieldID: fieldID, branch: branch))
                }
            }
            return path
        }

        func recordOccurrence(fieldID: Int, path: [FillFieldCondition]?) {
            guard let path else { return }
            if path.isEmpty {
                drafts[fieldID].unconditional = true
                drafts[fieldID].paths = []
            } else if !drafts[fieldID].unconditional {
                if !drafts[fieldID].paths.contains(path) {
                    drafts[fieldID].paths.append(path)
                }
            }
        }

        for (index, token) in tokens.enumerated() {
            switch token {
            case .fillPartEnd:
                if let idx = scopeStack.lastIndex(where: \.isPart) {
                    scopeStack.removeSubrange(idx...)
                }
                continue
            case .fillBranch(let name):
                if let last = scopeStack.last, case .cond(let fieldID, _) = last {
                    scopeStack[scopeStack.count - 1] = .cond(fieldID: fieldID, currentBranch: name)
                }
                continue
            case .fillCondEnd:
                if let idx = scopeStack.lastIndex(where: \.isCond) {
                    scopeStack.removeSubrange(idx...)
                }
                continue
            default:
                break
            }

            let descriptor: (name: String, kind: FillField.Kind, defaultValue: String, rememberLastValue: Bool)
            switch token {
            case .fillText(let name, let def, let remember):
                descriptor = (name, .text, def, remember)
            case .fillArea(let name, let def, let remember):
                descriptor = (name, .area, def, remember)
            case .fillPopup(let name, let options, let def, let remember):
                descriptor = (name, .popup(options: options), def, remember)
            case .fillDate(let name, let format, let def, let remember):
                descriptor = (name, .date(format: format), def, remember)
            case .fillPartStart(let name, let on, let remember):
                descriptor = (name, .part, on ? "yes" : "no", remember)
            case .fillCondStart(let name, let options, let def, let remember):
                let resolvedOptions = options.isEmpty ? (inferredBranches[index] ?? []) : options
                descriptor = (name, .conditional(options: resolvedOptions), def, remember)
            default:
                continue
            }

            let path = currentVisibilityPath()
            let trimmedName = descriptor.name.trimmingCharacters(in: .whitespacesAndNewlines)
            let fieldID: Int
            if !trimmedName.isEmpty {
                let key = FillFieldKey(kind: FillFieldKindClass(descriptor.kind), name: trimmedName)
                if let existingID = canonicalIDByKey[key] {
                    fieldID = existingID
                    drafts[existingID].rememberLastValue = drafts[existingID].rememberLastValue || descriptor.rememberLastValue
                    tokenFieldIDs[index] = existingID
                } else {
                    fieldID = drafts.count
                    drafts.append(DraftField(
                        id: fieldID,
                        name: descriptor.name,
                        kind: descriptor.kind,
                        defaultValue: descriptor.defaultValue,
                        rememberLastValue: descriptor.rememberLastValue
                    ))
                    canonicalIDByKey[key] = fieldID
                    tokenFieldIDs[index] = fieldID
                }
            } else {
                fieldID = drafts.count
                drafts.append(DraftField(
                    id: fieldID,
                    name: descriptor.name,
                    kind: descriptor.kind,
                    defaultValue: descriptor.defaultValue,
                    rememberLastValue: descriptor.rememberLastValue
                ))
                tokenFieldIDs[index] = fieldID
            }

            recordOccurrence(fieldID: fieldID, path: path)

            switch token {
            case .fillPartStart:
                scopeStack.append(.part(fieldID: fieldID))
            case .fillCondStart:
                scopeStack.append(.cond(fieldID: fieldID, currentBranch: nil))
            default:
                break
            }
        }

        var fields: [FillField] = []
        var visibilityMap: [Int: [[FillFieldCondition]]] = [:]
        fields.reserveCapacity(drafts.count)
        for draft in drafts {
            let paths = draft.unconditional ? [] : draft.paths
            fields.append(FillField(
                id: draft.id,
                name: draft.name,
                kind: draft.kind,
                defaultValue: draft.defaultValue,
                visibilityPaths: paths,
                rememberLastValue: draft.rememberLastValue
            ))
            visibilityMap[draft.id] = paths
        }

        return FillFieldPlan(
            fields: fields,
            tokenFieldIDs: tokenFieldIDs,
            fieldVisibilityPaths: visibilityMap
        )
    }

    static func canonicalDefaultValue(for field: FillField) -> String {
        switch field.kind {
        case .text, .area, .date, .part:
            return field.defaultValue
        case .popup(let options), .conditional(let options):
            if !field.defaultValue.isEmpty, options.isEmpty || options.contains(field.defaultValue) {
                return field.defaultValue
            }
            return field.defaultValue.isEmpty ? (options.first ?? "") : field.defaultValue
        }
    }

    public static func fillFields(in tokens: [MacroToken]) -> [FillField] {
        fillFieldPlan(in: tokens).fields
    }

    public static func hasFillIns(_ tokens: [MacroToken]) -> Bool {
        tokens.contains { token in
            switch token {
            case .fillText, .fillArea, .fillPopup, .fillDate, .fillPartStart, .fillCondStart: return true
            default: return false
            }
        }
    }

    /// The one owner of "this token puts content (or the caret) where a `%key:` would no
    /// longer be trailing". Decided by the token's kind, never by what it rendered to: a
    /// `%clipboard%` or a fill field after a key is inline whether or not it happens to be empty
    /// this time, so the import diagnostic and the runtime refusal cannot disagree on it.
    static func placesContentAfterKey(_ token: MacroToken) -> Bool {
        switch token {
        case .text(let s):
            return !s.isEmpty
        case .fillText, .fillArea, .fillPopup, .fillDate, .snippet, .clipboard, .selection,
             .cursor, .date, .textExpanderDateToken, .uuid, .random, .counter, .shell, .script,
             .url, .app, .appID, .window, .user, .username:
            return true
        case .key, .dateOffset, .fillPartStart, .fillPartEnd, .fillCondStart, .fillBranch, .fillCondEnd,
             .caseStart, .caseChainStart, .caseEnd:
            return false
        }
    }

    /// Returns `true` when any `.key` token precedes a content-producing token in `tokens`.
    /// Keys appearing only at the end of the token stream (followed at most by other `.key`
    /// tokens or structural markers) are trailing and return `false`.
    ///
    /// Static, so it cannot know which optional fill parts the user will switch off: content
    /// inside a `%fillpart%` counts here, while the render path (`renderDocument`) skips a part
    /// that is off. The import diagnostic is therefore a superset of runtime refusals, never
    /// a subset. Every other token is judged by `placesContentAfterKey` on both paths.
    public static func hasInlineKey(in tokens: [MacroToken]) -> Bool {
        var sawKey = false
        for token in tokens {
            if case .key = token {
                sawKey = true
            } else if sawKey, placesContentAfterKey(token) {
                return true
            }
        }
        return false
    }

    // MARK: - Active-branch script & fill-in extraction

    /// Shared block-stack state machine for `%fillpart:`, `%fillcond:`, and `%fillbranch:`
    /// evaluation across plain-text (`renderDocument`, `activeScriptCommands`) and rich-text
    /// (`RTFDRichTextCompiler`) renderers.
    struct BlockStack {
        enum Frame {
            case part(fieldID: Int, start: Int, active: Bool)
            case cond(fieldID: Int, selectedBranch: String, start: Int, parentActive: Bool, branchActive: Bool)

            var isEmitting: Bool {
                switch self {
                case .part(_, _, let active):
                    return active
                case .cond(_, _, _, _, let branchActive):
                    return branchActive
                }
            }

            var isPart: Bool {
                if case .part = self { return true }
                return false
            }

            var isCond: Bool {
                if case .cond = self { return true }
                return false
            }
        }

        private(set) var frames: [Frame] = []

        var isEmitting: Bool {
            frames.last?.isEmitting ?? true
        }

        /// Processes a block-control token (`fillPartStart`, `fillPartEnd`, `fillCondStart`,
        /// `fillBranch`, `fillCondEnd`). Returns `true` when `token` was consumed as a
        /// block-control token and `false` otherwise.
        mutating func handle(
            token: MacroToken,
            tokenIndex: Int,
            fieldPlan: FillFieldPlan,
            fillValues: [Int: String],
            currentOffset: Int = 0,
            onCloseFrame: ((Int, Int) -> Void)? = nil
        ) -> Bool {
            switch token {
            case .fillPartEnd:
                if let idx = frames.lastIndex(where: \.isPart) {
                    while frames.count > idx {
                        let frame = frames.removeLast()
                        emitIfActive(frame, to: onCloseFrame)
                    }
                }
                return true
            case .fillPartStart:
                guard let canonicalID = fieldPlan.tokenFieldIDs[tokenIndex] else { return true }
                let parentActive = isEmitting
                if !parentActive {
                    // Inside an already-skipped block: track nesting without re-evaluating fill values.
                    frames.append(.part(fieldID: canonicalID, start: currentOffset, active: false))
                } else {
                    let value = fillValues[canonicalID]
                        ?? MacroParser.canonicalDefaultValue(for: fieldPlan.fields[canonicalID])
                    let active = value.lowercased() != "no"
                    frames.append(.part(fieldID: canonicalID, start: currentOffset, active: active))
                }
                return true
            case .fillCondStart:
                guard let canonicalID = fieldPlan.tokenFieldIDs[tokenIndex] else { return true }
                let parentActive = isEmitting
                if !parentActive {
                    frames.append(.cond(
                        fieldID: canonicalID,
                        selectedBranch: "",
                        start: currentOffset,
                        parentActive: false,
                        branchActive: false
                    ))
                } else {
                    let value = fillValues[canonicalID]
                        ?? MacroParser.canonicalDefaultValue(for: fieldPlan.fields[canonicalID])
                    frames.append(.cond(
                        fieldID: canonicalID,
                        selectedBranch: value,
                        start: currentOffset,
                        parentActive: true,
                        branchActive: false
                    ))
                }
                return true
            case .fillBranch(let branchName):
                if let last = frames.last,
                   case .cond(let fieldID, let selectedBranch, let start, let parentActive, let wasBranchActive) = last {
                    if wasBranchActive {
                        onCloseFrame?(fieldID, start)
                    }
                    let nowActive = parentActive && branchName == selectedBranch
                    frames[frames.count - 1] = .cond(
                        fieldID: fieldID,
                        selectedBranch: selectedBranch,
                        start: currentOffset,
                        parentActive: parentActive,
                        branchActive: nowActive
                    )
                }
                return true
            case .fillCondEnd:
                if let idx = frames.lastIndex(where: \.isCond) {
                    while frames.count > idx {
                        let frame = frames.removeLast()
                        emitIfActive(frame, to: onCloseFrame)
                    }
                }
                return true
            default:
                return false
            }
        }

        mutating func closeAll(onCloseFrame: ((Int, Int) -> Void)? = nil) {
            while let frame = frames.popLast() {
                emitIfActive(frame, to: onCloseFrame)
            }
        }

        private func emitIfActive(_ frame: Frame, to onCloseFrame: ((Int, Int) -> Void)?) {
            switch frame {
            case .part(let fieldID, let start, let active):
                if active { onCloseFrame?(fieldID, start) }
            case .cond(let fieldID, _, let start, _, let branchActive):
                if branchActive { onCloseFrame?(fieldID, start) }
            }
        }
    }

    /// Extracts only the `%shell:`, `%script:`, and mustache `{{shell:}}` / `{{script:}}`
    /// commands that lie inside active `%fillcond:` branches and enabled `%fillpart:` sections
    /// for `fillValues`. Commands in unselected branches or disabled parts are skipped.
    public static func activeScriptCommands(
        in content: String,
        fillValues: [Int: String] = [:]
    ) -> [ScriptCommandDescriptor] {
        activeScriptCommands(in: parse(content), fillValues: fillValues)
    }

    public static func activeScriptCommands(
        in tokens: [MacroToken],
        fillValues: [Int: String] = [:]
    ) -> [ScriptCommandDescriptor] {
        guard tokens.count <= MacroDocument.maximumOperations else { return [] }
        let fieldPlan = fillFieldPlan(in: tokens)
        var blockStack = BlockStack()
        var commands: [ScriptCommandDescriptor] = []
        var textBuffer = ""

        func flushMustacheScripts() {
            guard !textBuffer.isEmpty else { return }
            let segment = textBuffer
            textBuffer = ""
            guard segment.contains("{{shell:") || segment.contains("{{script:") else { return }
            var document = MacroDocument(segment)
            document.compileMustacheTags()
            guard document.failure == nil else { return }
            let sortedOps = document.operations.sorted { lhs, rhs in
                if lhs.range.location != rhs.range.location {
                    return lhs.range.location < rhs.range.location
                }
                return lhs.range.length < rhs.range.length
            }
            let ns = document.text as NSString
            for op in sortedOps {
                guard case .tag = op.kind, op.range.length >= 4 else { continue }
                let bodyRange = NSRange(location: op.range.location + 2, length: op.range.length - 4)
                let body = ns.substring(with: bodyRange)
                guard let colon = body.firstIndex(of: ":") else { continue }
                let name = String(body[..<colon])
                let spec = String(body[body.index(after: colon)...])
                switch name {
                case "shell":
                    commands.append(ScriptCommandDescriptor(kind: .shell, command: spec, syntax: .mustache))
                case "script":
                    commands.append(ScriptCommandDescriptor(kind: .script, command: spec, syntax: .mustache))
                default:
                    break
                }
            }
        }

        for (tokenIndex, token) in tokens.enumerated() {
            switch token {
            case .fillPartEnd, .fillPartStart, .fillCondStart, .fillBranch, .fillCondEnd:
                flushMustacheScripts()
                _ = blockStack.handle(
                    token: token,
                    tokenIndex: tokenIndex,
                    fieldPlan: fieldPlan,
                    fillValues: fillValues
                )
                continue
            default:
                break
            }

            guard blockStack.isEmitting else { continue }

            switch token {
            case .text(let s):
                textBuffer += s
            case .shell(let command):
                flushMustacheScripts()
                commands.append(ScriptCommandDescriptor(kind: .shell, command: command, syntax: .textExpander))
            case .script(let command):
                flushMustacheScripts()
                commands.append(ScriptCommandDescriptor(kind: .script, command: command, syntax: .textExpander))
            default:
                flushMustacheScripts()
            }
        }
        flushMustacheScripts()
        return commands
    }

    /// Returns the currently visible (active-branch) fill-in values keyed by trimmed field name.
    /// Hidden fields from unselected conditional branches or disabled `%fillpart:` sections are excluded.
    public static func activeFillInputs(
        in content: String,
        fillValues: [Int: String] = [:]
    ) -> [String: String] {
        activeFillInputs(in: parse(content), fillValues: fillValues)
    }

    public static func activeFillInputs(
        in tokens: [MacroToken],
        fillValues: [Int: String] = [:]
    ) -> [String: String] {
        let plan = fillFieldPlan(in: tokens)
        var defaults: [Int: String] = [:]
        defaults.reserveCapacity(plan.fields.count)
        for field in plan.fields {
            defaults[field.id] = canonicalDefaultValue(for: field)
        }
        var inputs: [String: String] = [:]
        for field in plan.fields {
            guard field.isVisible(for: fillValues, defaults: defaults) else { continue }
            let trimmedName = field.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedName.isEmpty else { continue }
            inputs[trimmedName] = fillValues[field.id] ?? defaults[field.id] ?? ""
        }
        return inputs
    }

    // MARK: - Rendering

    public static func render(
        tokens: [MacroToken],
        fillValues: [Int: String] = [:],
        clipboard: @autoclosure () -> String = "",
        selectedText: String = "",
        now: Date = Date()
    ) -> RenderResult {
        render(
            tokens: tokens,
            fillValues: fillValues,
            clipboard: clipboard(),
            selectedText: selectedText,
            now: now,
            environment: .default
        )
    }

    /// §3.5: rendering with injectable locale / counter / random collaborators.
    public static func render(
        tokens: [MacroToken],
        fillValues: [Int: String] = [:],
        clipboard: @autoclosure () -> String = "",
        selectedText: String = "",
        now: Date = Date(),
        environment: MacroEnvironment
    ) -> RenderResult {
        let prepared = renderDocument(
            tokens: tokens,
            fillValues: fillValues,
            clipboard: clipboard(),
            selectedText: selectedText,
            now: now,
            environment: environment
        )
        let document = DynamicTemplateEngine.shared.render(prepared.document, currentDate: now, clipboardText: "",
                                                           selectedText: selectedText,
                                                           environment: environment, resolveMustache: false)
        if let failure = document.failure {
            return RenderResult(text: "", cursorOffsetFromEnd: 0, trailingKeys: [], failure: failure)
        }
        let offset = document.cursors.min().map {
            document.text.count - (document.text as NSString).substring(to: $0).count
        } ?? 0
        return RenderResult(text: document.failure == nil ? document.text : "", cursorOffsetFromEnd: offset,
                            trailingKeys: document.orderedKeyNames(), failure: document.failure,
                            hasInlineKey: prepared.hasInlineKey)
    }

    static func renderDocument(
        tokens: [MacroToken],
        fillValues: [Int: String],
        evaluatedDefaults: [Int: String] = [:],
        clipboard: String,
        selectedText: String = "",
        now: Date,
        environment: MacroEnvironment
    ) -> (document: MacroDocument, trailingKeys: [String], hasInlineKey: Bool) {
        var out = MacroDocument()
        guard tokens.count <= MacroDocument.maximumOperations else {
            out.failure = .workLimit
            return (out, [], false)
        }
        let fieldPlan = fillFieldPlan(in: tokens)
        var sawKey = false
        var hasInlineKey = false
        var blockStack = BlockStack()
        var volatileOccurrence = 0
        var effectiveDate = now
        // Keep case spans, cursor anchors, and key anchors in the same UTF-16 document through both syntaxes.
        var caseStack: [(transforms: [TextCaseTransform], start: Int)] = []

        for (tokenIndex, token) in tokens.enumerated() {
            guard out.failure == nil else { break }
            if blockStack.handle(
                token: token,
                tokenIndex: tokenIndex,
                fieldPlan: fieldPlan,
                fillValues: fillValues,
                currentOffset: out.length,
                onCloseFrame: { fieldID, start in
                    out.addFieldRange(fieldID: fieldID, from: start)
                }
            ) {
                continue
            }
            guard blockStack.isEmitting else {
                continue
            }
            if sawKey, placesContentAfterKey(token) {
                hasInlineKey = true
            }
            switch token {
            case .text(let s):
                out.append(s)
            case .fillText, .fillArea:
                guard let canonicalID = fieldPlan.tokenFieldIDs[tokenIndex] else { break }
                let value = fillValues[canonicalID]
                    ?? evaluatedDefaults[canonicalID]
                    ?? canonicalDefaultValue(for: fieldPlan.fields[canonicalID])
                out.append(value, literal: true, fieldID: canonicalID)
            case .fillPopup:
                guard let canonicalID = fieldPlan.tokenFieldIDs[tokenIndex] else { break }
                let value = fillValues[canonicalID] ?? canonicalDefaultValue(for: fieldPlan.fields[canonicalID])
                out.append(value, literal: true, fieldID: canonicalID)
            case .fillDate(_, let format, _, _):
                guard let canonicalID = fieldPlan.tokenFieldIDs[tokenIndex] else { break }
                let value: String
                if let provided = fillValues[canonicalID] {
                    value = provided
                } else if let evaluated = evaluatedDefaults[canonicalID] {
                    value = evaluated
                } else {
                    let rawDefault = fieldPlan.fields[canonicalID].defaultValue
                    let date = DateFormatLibrary.resolveFillDate(
                        defaultSpec: rawDefault,
                        format: format,
                        now: now,
                        locale: environment.locale,
                        timeZone: environment.timeZone
                    )
                    value = DateFormatLibrary.formatFillDate(
                        date,
                        format: format,
                        locale: environment.locale,
                        timeZone: environment.timeZone
                    )
                }
                out.append(value, literal: true, fieldID: canonicalID)
            case .snippet(let abbrev):
                out.append("%snippet:\(abbrev)%", literal: true)
            case .clipboard:
                out.append(clipboard, literal: true)
            case .selection:
                out.append(selectedText, literal: true)
            case .key(let k):
                out.key(k)
                sawKey = true
            case .cursor:
                out.cursor()
            case .date(let format):
                // Named presets (us, full, iso, …), raw DateFormatter patterns, and `:+1d`
                // offsets (§3.5).
                out.append(DateFormatLibrary.format(
                    format,
                    now: now,
                    locale: environment.locale,
                    timeZone: environment.timeZone
                ), literal: true)
            case .textExpanderDateToken(_, let pattern):
                out.append(DateFormatLibrary.formatter(
                    pattern: pattern,
                    locale: environment.locale,
                    timeZone: environment.timeZone
                ).string(from: effectiveDate), literal: true)
            case .dateOffset(let spec):
                if let offset = DateOffset.parse(spec) {
                    effectiveDate = offset.apply(
                        to: effectiveDate,
                        calendar: DateFormatLibrary.arithmeticCalendar(
                            locale: environment.locale,
                            timeZone: environment.timeZone
                        )
                    )
                }
            case .uuid(let spec):
                out.append(environment.uuidValue(spec: spec, syntax: "te", occurrence: volatileOccurrence), literal: true)
                volatileOccurrence += 1
            case .random(let spec):
                out.append(environment.randomValue(spec: spec, syntax: "te", occurrence: volatileOccurrence), literal: true)
                volatileOccurrence += 1
            case .counter(let name, let step):
                out.append(environment.counterValue(name: name, step: step), literal: true)
            case .caseStart(let transform):
                caseStack.append((transforms: [transform], start: out.length))
            case .caseChainStart(let transforms):
                caseStack.append((transforms: transforms, start: out.length))
            case .caseEnd:
                guard let open = caseStack.popLast() else { break }
                out.addCase(open.transforms, from: open.start)
            case .shell(let command):
                guard let resolver = environment.scriptResolver else {
                    if environment.rendersScriptPlaceholders {
                        out.append("%shell:\(command)%", literal: true)
                    } else {
                        out.failure = .scriptExecutionFailed
                    }
                    break
                }
                switch resolver(.shell, command) {
                case .success(let output):
                    out.append(output, literal: true)
                case .failure:
                    out.failure = .scriptExecutionFailed
                }
            case .script(let command):
                guard let resolver = environment.scriptResolver else {
                    if environment.rendersScriptPlaceholders {
                        out.append("%script:\(command)%", literal: true)
                    } else {
                        out.failure = .scriptExecutionFailed
                    }
                    break
                }
                switch resolver(.script, command) {
                case .success(let output):
                    out.append(output, literal: true)
                case .failure:
                    out.failure = .scriptExecutionFailed
                }
            case .url(let spec):
                out.append(environment.contextSnapshot.urlValue(spec: spec), literal: true)
            case .app:
                out.append(environment.contextSnapshot.appName ?? "", literal: true)
            case .appID:
                out.append(environment.contextSnapshot.appBundleID ?? "", literal: true)
            case .window:
                out.append(environment.contextSnapshot.windowTitle ?? "", literal: true)
            case .user:
                out.append(environment.contextSnapshot.userFullName ?? "", literal: true)
            case .username:
                out.append(environment.contextSnapshot.userShortName ?? "", literal: true)
            case .fillPartStart, .fillPartEnd, .fillCondStart, .fillBranch, .fillCondEnd:
                break
            }
        }

        // Preserve the existing unbalanced-block convention: transform the remaining body.
        while let open = caseStack.popLast() { out.addCase(open.transforms, from: open.start) }
        blockStack.closeAll { fieldID, start in
            out.addFieldRange(fieldID: fieldID, from: start)
        }
        return (out, out.orderedKeyNames(), hasInlineKey)
    }

    /// Renders parsed macro tokens into ordered inline segments for the fill-in canvas
    /// without advancing persistent counters.
    ///
    /// Field IDs are assigned in the exact same order as `fillFields(in:)` and
    /// `renderDocument(tokens:fillValues:clipboard:now:environment:)`.
    public static func renderFillInSegments(
        tokens: [MacroToken],
        clipboard: String = "",
        selectedText: String = "",
        now: Date = Date(),
        environment: MacroEnvironment = .default
    ) -> [FillInSegment] {
        guard tokens.count <= MacroDocument.maximumOperations else { return [] }

        var rootSegments: [FillInSegment] = []
        var sectionStack: [(field: FillField, segments: [FillInSegment])] = []
        var caseStack: [[TextCaseTransform]] = []
        let fieldPlan = fillFieldPlan(in: tokens)
        var volatileOccurrence = 0

        func appendSegment(_ segment: FillInSegment) {
            if !sectionStack.isEmpty {
                sectionStack[sectionStack.count - 1].segments.append(segment)
            } else {
                rootSegments.append(segment)
            }
        }

        func appendText(_ raw: String, applyCase: Bool = true) {
            guard !raw.isEmpty else { return }
            let shaped: String
            if applyCase, !caseStack.isEmpty {
                shaped = caseStack.reversed().joined().reduce(raw) { partial, transform in
                    transform.apply(to: partial, locale: environment.locale)
                }
            } else {
                shaped = raw
            }
            guard !shaped.isEmpty else { return }
            if !sectionStack.isEmpty {
                let lastIdx = sectionStack.count - 1
                if case .text(let existing) = sectionStack[lastIdx].segments.last {
                    sectionStack[lastIdx].segments[sectionStack[lastIdx].segments.count - 1] = .text(existing + shaped)
                } else {
                    sectionStack[lastIdx].segments.append(.text(shaped))
                }
            } else {
                if case .text(let existing) = rootSegments.last {
                    rootSegments[rootSegments.count - 1] = .text(existing + shaped)
                } else {
                    rootSegments.append(.text(shaped))
                }
            }
        }

        for (tokenIndex, token) in tokens.enumerated() {
            // Only fill-in openers are in the plan; every other token ignores this.
            let fieldID = fieldPlan.tokenFieldIDs[tokenIndex] ?? 0
            switch token {
            case .text(let s):
                appendText(s)
            case .fillText(let name, let def, let remember):
                appendSegment(.field(FillField(id: fieldID, name: name, kind: .text, defaultValue: def, rememberLastValue: remember)))
            case .fillArea(let name, let def, let remember):
                appendSegment(.field(FillField(id: fieldID, name: name, kind: .area, defaultValue: def, rememberLastValue: remember)))
            case .fillPopup(let name, let options, let def, let remember):
                appendSegment(.field(FillField(id: fieldID, name: name, kind: .popup(options: options), defaultValue: def, rememberLastValue: remember)))
            case .fillDate(let name, let format, let def, let remember):
                appendSegment(.field(FillField(id: fieldID, name: name, kind: .date(format: format), defaultValue: def, rememberLastValue: remember)))
            case .fillPartStart(let name, let defaultOn, let remember):
                let field = FillField(id: fieldID, name: name, kind: .part, defaultValue: defaultOn ? "yes" : "no", rememberLastValue: remember)
                sectionStack.append((field: field, segments: []))
            case .fillPartEnd:
                if let closed = sectionStack.popLast() {
                    appendSegment(.optionalSection(field: closed.field, children: closed.segments))
                }
            case .fillCondStart(let name, let options, let def, let remember):
                let field = FillField(id: fieldID, name: name, kind: .popup(options: options), defaultValue: def, rememberLastValue: remember)
                appendSegment(.field(field))
            case .fillBranch, .fillCondEnd:
                break
            case .snippet(let abbrev):
                appendText("%snippet:\(abbrev)%", applyCase: false)
            case .clipboard:
                appendText(clipboard)
            case .selection:
                appendText(selectedText)
            case .key, .cursor:
                break
            case .date(let format):
                let formatted = DateFormatLibrary.format(
                    format,
                    now: now,
                    locale: environment.locale,
                    timeZone: environment.timeZone
                )
                appendText(formatted)
            case .textExpanderDateToken(_, let pattern):
                let formatted = DateFormatLibrary.format(
                    pattern,
                    now: now,
                    locale: environment.locale,
                    timeZone: environment.timeZone
                )
                appendText(formatted)
            case .dateOffset:
                appendText(MacroParser.literal(of: token), applyCase: false)
            case .uuid(let spec):
                appendText(environment.uuidValue(spec: spec, syntax: "te", occurrence: volatileOccurrence))
                volatileOccurrence += 1
            case .random(let spec):
                appendText(environment.randomValue(spec: spec, syntax: "te", occurrence: volatileOccurrence))
                volatileOccurrence += 1
            case .counter(let name, let step):
                // Peek only — rendering the fill-in canvas must never advance persistent counters.
                let current = environment.counters.value(for: name)
                let (sum, overflow) = current.addingReportingOverflow(step)
                let preview = overflow ? (step > 0 ? Int.max : Int.min) : sum
                appendText(String(preview))
            case .caseStart(let transform):
                caseStack.append([transform])
            case .caseChainStart(let transforms):
                caseStack.append(transforms)
            case .caseEnd:
                _ = caseStack.popLast()
            case .shell, .script:
                appendText(MacroParser.literal(of: token), applyCase: false)
            case .url(let spec):
                appendText(environment.contextSnapshot.urlValue(spec: spec))
            case .app:
                appendText(environment.contextSnapshot.appName ?? "")
            case .appID:
                appendText(environment.contextSnapshot.appBundleID ?? "")
            case .window:
                appendText(environment.contextSnapshot.windowTitle ?? "")
            case .user:
                appendText(environment.contextSnapshot.userFullName ?? "")
            case .username:
                appendText(environment.contextSnapshot.userShortName ?? "")
            }
        }

        // Close any unbalanced %fillpart sections so their fields remain accessible.
        while let unclosed = sectionStack.popLast() {
            appendSegment(.optionalSection(field: unclosed.field, children: unclosed.segments))
        }

        return rootSegments
    }
}
