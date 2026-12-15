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
    case fillText(name: String, defaultValue: String)
    case fillArea(name: String, defaultValue: String)
    case fillPopup(name: String, options: [String], defaultValue: String)
    case fillPartStart(name: String, defaultOn: Bool)
    case fillPartEnd
    case snippet(abbreviation: String)
    case clipboard
    case key(String)
    case cursor
    case date(format: String)
    // §3.5 — additive cases. Existing tokens keep their exact payloads.
    case uuid(spec: String)
    case random(spec: String)
    case counter(name: String, step: Int)
    case caseStart(TextCaseTransform)
    case caseEnd
    case shell(command: String)
    case script(command: String)
}

/// A fill-in field presented to the user before expansion.
public struct FillField: Identifiable, Equatable {
    public enum Kind: Equatable {
        case text
        case area
        case popup(options: [String])
        case part // optional section toggle
    }
    public let id: Int
    public let name: String
    public let kind: Kind
    public let defaultValue: String

    public init(id: Int, name: String, kind: Kind, defaultValue: String) {
        self.id = id
        self.name = name
        self.kind = kind
        self.defaultValue = defaultValue
    }
}

public struct RenderResult: Equatable {
    public var text: String
    /// Number of characters (graphemes) after the cursor marker; 0 = cursor at end.
    public var cursorOffsetFromEnd: Int
    /// Key names (e.g. "enter") to press after inserting the text.
    public var trailingKeys: [String]
    public var failure: MacroRenderFailure? = nil
    /// True when any `%key:` token appeared before trailing position (preceding text or cursor).
    public var hasInlineKey: Bool = false
}

public enum MacroParser {

    // MARK: - Parsing

    /// Keywords using the `%keyword:body%` shape.
    private static let delimitedKeywords = [
        "filltext", "fillarea", "fillpopup", "fillpart", "snippet", "key", "date",
        // §3.5
        "random", "counter", "case", "uuid",
        // Opt-in approved shell & script macros
        "shell", "script",
    ]

    /// Keywords using the bare `%keyword%` shape (no body).
    private static let bareKeywords: [(literal: String, token: MacroToken)] = [
        (literal: "%fillpartend%", token: .fillPartEnd),
        // §3.5
        (literal: "%caseend%", token: .caseEnd),
        (literal: "%uuid%", token: .uuid(spec: "")),
    ]

    public static func parse(_ content: String) -> [MacroToken] {
        var tokens: [MacroToken] = []
        var text = ""
        var i = content.startIndex
        var allowance = scanAllowance(for: content)

        func flushText() {
            if !text.isEmpty { tokens.append(.text(text)); text = "" }
        }

        while i < content.endIndex {
            guard content[i] == "%" else {
                text.append(content[i])
                i = content.index(after: i)
                continue
            }
            let rest = content[i...]
            if rest.hasPrefix("%|") {
                flushText()
                tokens.append(.cursor)
                i = content.index(i, offsetBy: 2)
                continue
            }
            if rest.hasPrefix("%clipboard"), !clipboardMatchIsGreedy(in: content, at: i) {
                flushText()
                tokens.append(.clipboard)
                i = content.index(i, offsetBy: "%clipboard".count)
                continue
            }
            if let bare = bareKeywords.first(where: { rest.hasPrefix($0.literal) }) {
                flushText()
                tokens.append(bare.token)
                i = content.index(i, offsetBy: bare.literal.count)
                continue
            }
            if let (token, consumed) = parseDelimitedMacro(rest, allowance: &allowance) {
                flushText()
                tokens.append(token)
                i = content.index(i, offsetBy: consumed)
                continue
            }
            // Not a recognized macro — keep the literal '%'.
            text.append(content[i])
            i = content.index(after: i)
        }
        flushText()
        return tokens
    }

    /// §3.6: `%clipboard` has no terminator, so the old prefix match was greedy —
    /// `%clipboardless` rendered as `<clipboard>less`. Refuse the match when a word character
    /// follows; that text is almost certainly not a macro.
    private static func clipboardMatchIsGreedy(in content: String, at start: String.Index) -> Bool {
        let after = content.index(start, offsetBy: "%clipboard".count)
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
                if honorsEscapes, next < rest.endIndex, rest[next] == "%" {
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
        if rest.hasPrefix("%@") {
            let bodyStart = rest.index(rest.startIndex, offsetBy: 2)
            if let scanned = scanBody(rest, from: bodyStart, allowance: &allowance),
               DateOffset.parse(scanned.text) != nil {
                return (.date(format: scanned.text), scanned.consumed)
            }
            return nil
        }
        for keyword in delimitedKeywords {
            let prefix = "%\(keyword):"
            guard rest.hasPrefix(prefix) else { continue }
            let bodyStart = rest.index(rest.startIndex, offsetBy: prefix.count)
            // A key name never contains `%`, and TextExpander writes consecutive macros back to
            // back (`%key:tab%%key:enter%`, `%key:tab%%clipboard%`). Reading `%%` as an
            // escaped percent there swallowed the next macro into the key name.
            guard let scanned = scanBody(
                rest,
                from: bodyStart,
                allowance: &allowance,
                honorsEscapes: keyword != "key"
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
            guard let transform = TextCaseTransform.named(body) else { return nil }
            return .caseStart(transform)
        case "shell":
            return .shell(command: body)
        case "script":
            return .script(command: body)
        case "fillpopup":
            let parsed = parseFillPopupBody(body)
            return .fillPopup(name: parsed.name, options: parsed.options, defaultValue: parsed.defaultValue)
        case "filltext", "fillarea", "fillpart":
            var name = ""
            var defaultValue = ""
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
                } else if part.hasPrefix("width=") || part.hasPrefix("height=") {
                    // Sizing hints are not modeled; `resolveNested` no longer re-serializes
                    // from the token model, so they survive nesting untouched (§3.6).
                    continue
                }
            }
            switch keyword {
            case "filltext": return .fillText(name: name, defaultValue: defaultValue)
            case "fillarea": return .fillArea(name: name, defaultValue: defaultValue)
            case "fillpart":
                let on = defaultValue.lowercased() != "no"
                return .fillPartStart(name: name, defaultOn: on)
            default: return nil
            }
        default:
            return nil
        }
    }

    static func parseFillPopupBody(
        _ body: String
    ) -> (name: String, options: [String], defaultValue: String) {
        var name = ""
        var defaultValue = ""
        var options: [String] = []
        var seenOptions: Set<String> = []

        for part in body.components(separatedBy: ":") {
            if part.hasPrefix("name=") {
                name = String(part.dropFirst("name=".count))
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
            } else if !part.isEmpty, seenOptions.insert(part).inserted {
                options.append(part)
            }
        }

        return (name, options, defaultValue)
    }

    private static func rangeOfDefaultClause(in body: String) -> Range<String.Index>? {
        let token = "default="
        if body.hasPrefix(token) {
            return body.startIndex..<body.index(body.startIndex, offsetBy: token.count)
        }
        return body.range(of: ":" + token)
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
        case .fillText(let n, let d): return d.isEmpty ? "%filltext:name=\(n)%" : "%filltext:name=\(n):default=\(d)%"
        case .fillArea(let n, let d): return d.isEmpty ? "%fillarea:name=\(n)%" : "%fillarea:name=\(n):default=\(d)%"
        case .fillPopup(let n, let opts, let d):
            var body = "name=\(n)"
            for o in opts { body += ":\(o)" }
            if !d.isEmpty { body += ":default=\(d)" }
            return "%fillpopup:\(body)%"
        case .fillPartStart(let n, let on): return "%fillpart:name=\(n):default=\(on ? "yes" : "no")%"
        case .fillPartEnd: return "%fillpartend%"
        case .snippet(let a): return "%snippet:\(a)%"
        case .clipboard: return "%clipboard"
        case .key(let k): return "%key:\(k)%"
        case .cursor: return "%|"
        case .date(let f): return "%date:\(f)%"
        case .uuid(let spec): return spec.isEmpty ? "%uuid%" : "%uuid:\(spec)%"
        case .random(let spec): return "%random:\(spec)%"
        case .counter(let name, let step):
            return step == 1 ? "%counter:\(name)%" : "%counter:\(name):\(step > 0 ? "+" : "")\(step)%"
        case .caseStart(let transform): return "%case:\(transform.rawValue)%"
        case .caseEnd: return "%caseend%"
        case .shell(let command): return "%shell:\(command)%"
        case .script(let command): return "%script:\(command)%"
        }
    }

    // MARK: - Fill-in fields

    /// Repeated fill-ins share one field only when both the name and the kind (text, area, popup,
    /// part) agree; repeated popups still share the first one's options, as #147 intends. A name
    /// reused with another kind is a different question for the user: collapsing it let the first
    /// occurrence win, so a popup reusing a text field's name lost its options.
    private enum FillFieldKindClass: Hashable {
        case text, area, popup, part

        init(_ kind: FillField.Kind) {
            switch kind {
            case .text: self = .text
            case .area: self = .area
            case .popup: self = .popup
            case .part: self = .part
            }
        }
    }

    private struct FillFieldKey: Hashable {
        let kind: FillFieldKindClass
        let name: String
    }

    struct FillFieldPlan {
        let fields: [FillField]
        /// Maps each fill-in token index in `tokens` to its canonical `FillField.id`.
        let tokenFieldIDs: [Int: Int]
    }

    static func fillFieldPlan(in tokens: [MacroToken]) -> FillFieldPlan {
        var fields: [FillField] = []
        var tokenFieldIDs: [Int: Int] = [:]
        var canonicalIDByKey: [FillFieldKey: Int] = [:]

        for (index, token) in tokens.enumerated() {
            let descriptor: (name: String, kind: FillField.Kind, defaultValue: String)
            switch token {
            case .fillText(let name, let def):
                descriptor = (name, .text, def)
            case .fillArea(let name, let def):
                descriptor = (name, .area, def)
            case .fillPopup(let name, let options, let def):
                descriptor = (name, .popup(options: options), def)
            case .fillPartStart(let name, let on):
                descriptor = (name, .part, on ? "yes" : "no")
            default:
                continue
            }

            let trimmedName = descriptor.name.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedName.isEmpty {
                let key = FillFieldKey(kind: FillFieldKindClass(descriptor.kind), name: trimmedName)
                if let existingID = canonicalIDByKey[key] {
                    tokenFieldIDs[index] = existingID
                    continue
                }
                let id = fields.count
                fields.append(FillField(
                    id: id,
                    name: descriptor.name,
                    kind: descriptor.kind,
                    defaultValue: descriptor.defaultValue
                ))
                canonicalIDByKey[key] = id
                tokenFieldIDs[index] = id
            } else {
                let id = fields.count
                fields.append(FillField(
                    id: id,
                    name: descriptor.name,
                    kind: descriptor.kind,
                    defaultValue: descriptor.defaultValue
                ))
                tokenFieldIDs[index] = id
            }
        }

        return FillFieldPlan(fields: fields, tokenFieldIDs: tokenFieldIDs)
    }

    private static func canonicalDefaultValue(for field: FillField) -> String {
        switch field.kind {
        case .text, .area, .part:
            return field.defaultValue
        case .popup(let options):
            return field.defaultValue.isEmpty ? (options.first ?? "") : field.defaultValue
        }
    }

    public static func fillFields(in tokens: [MacroToken]) -> [FillField] {
        fillFieldPlan(in: tokens).fields
    }

    public static func hasFillIns(_ tokens: [MacroToken]) -> Bool {
        tokens.contains { token in
            switch token {
            case .fillText, .fillArea, .fillPopup, .fillPartStart: return true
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
        case .fillText, .fillArea, .fillPopup, .snippet, .clipboard,
             .cursor, .date, .uuid, .random, .counter, .shell, .script:
            return true
        case .key, .fillPartStart, .fillPartEnd, .caseStart, .caseEnd:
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

    // MARK: - Rendering

    public static func render(
        tokens: [MacroToken],
        fillValues: [Int: String] = [:],
        clipboard: @autoclosure () -> String = "",
        now: Date = Date()
    ) -> RenderResult {
        render(tokens: tokens, fillValues: fillValues, clipboard: clipboard(), now: now, environment: .default)
    }

    /// §3.5: rendering with injectable locale / counter / random collaborators.
    public static func render(
        tokens: [MacroToken],
        fillValues: [Int: String] = [:],
        clipboard: @autoclosure () -> String = "",
        now: Date = Date(),
        environment: MacroEnvironment
    ) -> RenderResult {
        let prepared = renderDocument(tokens: tokens, fillValues: fillValues, clipboard: clipboard(), now: now, environment: environment)
        let document = DynamicTemplateEngine.shared.render(prepared.document, currentDate: now, clipboardText: "",
                                                           environment: environment, resolveMustache: false)
        if let failure = document.failure {
            return RenderResult(text: "", cursorOffsetFromEnd: 0, trailingKeys: [], failure: failure)
        }
        let offset = document.cursors.min().map {
            document.text.count - (document.text as NSString).substring(to: $0).count
        } ?? 0
        return RenderResult(text: document.failure == nil ? document.text : "", cursorOffsetFromEnd: offset,
                            trailingKeys: prepared.trailingKeys, failure: document.failure,
                            hasInlineKey: prepared.hasInlineKey)
    }

    static func renderDocument(
        tokens: [MacroToken], fillValues: [Int: String], clipboard: String, now: Date,
        environment: MacroEnvironment
    ) -> (document: MacroDocument, trailingKeys: [String], hasInlineKey: Bool) {
        var out = MacroDocument()
        guard tokens.count <= MacroDocument.maximumOperations else {
            out.failure = .workLimit
            return (out, [], false)
        }
        let fieldPlan = fillFieldPlan(in: tokens)
        var trailingKeys: [String] = []
        var sawKey = false
        var hasInlineKey = false
        var skipDepth = 0
        var activePartStack: [(fieldID: Int, start: Int)] = []
        var volatileOccurrence = 0
        // Keep case spans and cursor anchors in the same UTF-16 document through both syntaxes.
        var caseStack: [(transform: TextCaseTransform, start: Int)] = []

        for (tokenIndex, token) in tokens.enumerated() {
            guard out.failure == nil else { break }
            if case .fillPartEnd = token {
                if skipDepth > 0 {
                    skipDepth -= 1
                } else if let openPart = activePartStack.popLast() {
                    out.addFieldRange(fieldID: openPart.fieldID, from: openPart.start)
                }
                continue
            }
            if case .fillPartStart = token {
                guard let canonicalID = fieldPlan.tokenFieldIDs[tokenIndex] else { continue }
                if skipDepth > 0 {
                    // Inside an already-skipped block: track nesting depth but
                    // don't re-evaluate fill values.
                    skipDepth += 1
                } else {
                    let value = fillValues[canonicalID] ?? canonicalDefaultValue(for: fieldPlan.fields[canonicalID])
                    if value.lowercased() == "no" {
                        skipDepth = 1
                    } else {
                        activePartStack.append((fieldID: canonicalID, start: out.length))
                    }
                }
                continue
            }
            if skipDepth > 0 {
                continue
            }
            if sawKey, placesContentAfterKey(token) {
                hasInlineKey = true
            }
            switch token {
            case .text(let s):
                out.append(s)
            case .fillText, .fillArea, .fillPopup:
                guard let canonicalID = fieldPlan.tokenFieldIDs[tokenIndex] else { break }
                let value = fillValues[canonicalID] ?? canonicalDefaultValue(for: fieldPlan.fields[canonicalID])
                out.append(value, literal: true, fieldID: canonicalID)
            case .snippet(let abbrev):
                out.append("%snippet:\(abbrev)%", literal: true)
            case .clipboard:
                out.append(clipboard, literal: true)
            case .key(let k):
                trailingKeys.append(k)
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
            case .uuid(let spec):
                out.append(environment.uuidValue(spec: spec, syntax: "te", occurrence: volatileOccurrence), literal: true)
                volatileOccurrence += 1
            case .random(let spec):
                out.append(environment.randomValue(spec: spec, syntax: "te", occurrence: volatileOccurrence), literal: true)
                volatileOccurrence += 1
            case .counter(let name, let step):
                out.append(environment.counterValue(name: name, step: step), literal: true)
            case .caseStart(let transform):
                caseStack.append((transform: transform, start: out.length))
            case .caseEnd:
                guard let open = caseStack.popLast() else { break }
                out.addCase(open.transform, from: open.start)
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
            case .fillPartStart, .fillPartEnd:
                break
            }
        }

        // Preserve the existing unbalanced-block convention: transform the remaining body.
        while let open = caseStack.popLast() { out.addCase(open.transform, from: open.start) }
        while let openPart = activePartStack.popLast() { out.addFieldRange(fieldID: openPart.fieldID, from: openPart.start) }
        return (out, trailingKeys, hasInlineKey)
    }
}
