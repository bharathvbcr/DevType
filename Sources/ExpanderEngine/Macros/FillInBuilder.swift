// Adapted from SnipKey Kit (MIT) — Copyright 2026 SnipKey contributors

import Foundation

/// Editable model for a single fill-in macro used by the visual Fill-In Builder.
public struct FillInSpec: Equatable {
    public enum Kind: String, CaseIterable, Equatable {
        case text
        case area
        case popup
        case part
    }

    public var kind: Kind
    public var name: String
    public var defaultValue: String
    public var options: [String]
    public var includeByDefault: Bool
    public var content: String

    public init(
        kind: Kind = .text,
        name: String = "",
        defaultValue: String = "",
        options: [String] = [],
        includeByDefault: Bool = true,
        content: String = ""
    ) {
        self.kind = kind
        self.name = name
        self.defaultValue = defaultValue
        self.options = options
        self.includeByDefault = includeByDefault
        self.content = content
    }

    public func buildToken() throws -> String {
        switch kind {
        case .text:
            return FillInBuilder.fillText(name: name, defaultValue: defaultValue)
        case .area:
            return FillInBuilder.fillArea(name: name, defaultValue: defaultValue)
        case .popup:
            return FillInBuilder.fillPopup(name: name, options: options, defaultValue: defaultValue)
        case .part:
            return try FillInBuilder.fillPart(
                name: name,
                includeByDefault: includeByDefault,
                content: content
            )
        }
    }
}

/// An existing fill-in token located inside a snippet body, with its UTF-16 range and parsed fields.
public struct LocatedFillInToken: Equatable {
    public let range: NSRange
    public let spec: FillInSpec

    public init(range: NSRange, spec: FillInSpec) {
        self.range = range
        self.spec = spec
    }
}

/// Builds TextExpander fill-in macro strings from typed parameters.
public enum FillInBuilder {

    /// Failure thrown by builders whose input cannot be represented without
    /// corrupting the emitted macro.
    public enum BuilderError: Error, Equatable {
        /// The content carries a sequence that `MacroParser` reads as macro
        /// structure; see `contentIsRepresentable(_:)`.
        case contentNotRepresentable
    }

    /// Sequences `MacroParser` resolves as structure when they appear in spliced
    /// content: `%fillpartend%` and `%caseend%` would close blocks early,
    /// `%fillpart:` opens a nested section that breaks bracket matching, and a
    /// valid `%case:<transform>%` silently re-cases everything after it.
    ///
    /// Why these cannot be escaped instead of rejected: §3.6's `%%` → `%`
    /// escaping is honored by `MacroParser.scanBody` only *inside* a
    /// `%keyword:…%` body. At statement level — where fill-part content lives —
    /// there is no escape mechanism: known sequences parse as structure and
    /// unknown ones stay literal, so doubling `%` cannot neutralize them. A lone
    /// `%` (and even a literal `%%`) is therefore perfectly safe and preserved;
    /// only the structural markers above are refused.
    private static let reservedContentSequences: Set<String> = Set(reservedContentMarkers)

    /// The refused markers in display order, for UI copy that names them. Localized strings
    /// take them as a `%@` argument: a literal `%` in a table value reads as a format specifier.
    public static let reservedContentMarkers: [String] = [
        "%fillpartend%", "%fillpart:", "%case:", "%caseend%",
    ]

    /// Names and options cannot carry `:` or `%` — both are clause structure inside a
    /// `%keyword:…%` body. Stripped rather than rejected: unlike spliced fill-part content
    /// (see `contentIsRepresentable`), a mangled *name* is visible to the user in the fill-in
    /// prompt, so it reports itself.
    private static func sanitizeToken(_ token: String) -> String {
        token.filter { $0 != ":" && $0 != "%" }
    }

    /// Default values cannot carry `%` for the same reason. Also stripped, not rejected.
    private static func sanitizeDefault(_ value: String) -> String {
        value.filter { $0 != "%" }
    }

    /// True when `content` can be spliced verbatim into a `%fillpart` section
    /// without being reinterpreted as macro structure. Ordinary percent signs
    /// (`"50% off"`) are representable; structural markers are not.
    ///
    /// Check this before calling `fillPart(name:includeByDefault:content:)` when
    /// the content comes from user typing and you want to show an inline warning
    /// instead of catching the error.
    public static func contentIsRepresentable(_ content: String) -> Bool {
        reservedContentSequences.allSatisfy { !content.contains($0) }
    }

    public static func fillText(name: String, defaultValue: String) -> String {
        let n = sanitizeToken(name)
        let d = sanitizeDefault(defaultValue)
        return d.isEmpty ? "%filltext:name=\(n)%" : "%filltext:name=\(n):default=\(d)%"
    }

    public static func fillArea(name: String, defaultValue: String) -> String {
        let n = sanitizeToken(name)
        let d = sanitizeDefault(defaultValue)
        return d.isEmpty ? "%fillarea:name=\(n)%" : "%fillarea:name=\(n):default=\(d)%"
    }

    public static func fillPopup(name: String, options: [String], defaultValue: String) -> String {
        let n = sanitizeToken(name)
        let opts = options.map(sanitizeToken).filter { !$0.isEmpty }
        let d = sanitizeDefault(defaultValue)
        var body = "name=\(n)"
        for o in opts { body += ":\(o)" }
        if !d.isEmpty { body += ":default=\(d)" }
        return "%fillpopup:\(body)%"
    }

    /// Wraps `content` in a toggleable `%fillpart` section.
    ///
    /// - Throws: `BuilderError.contentNotRepresentable` when `content` contains a
    ///   structural marker (`%fillpartend%`, `%fillpart:`, `%case:`,
    ///   `%caseend%`). Splicing such content used to emit a macro that parses
    ///   with extra/shifted section boundaries or an open case block; since
    ///   statement-level text has no `%%` escape (see
    ///   `reservedContentSequences`), rejection is the only safe contract.
    public static func fillPart(
        name: String,
        includeByDefault: Bool,
        content: String
    ) throws -> String {
        try fillPart(
            name: name,
            defaultFlag: includeByDefault ? "yes" : "no",
            content: content
        )
    }

    /// `defaultFlag` is the literal `default=` clause. The palette passes a placeholder
    /// (`⟦yes⟧`) here; the boolean overload passes `yes` or `no`. Colons and percent
    /// signs are stripped because both are clause structure, same as a fill-in name.
    public static func fillPart(
        name: String,
        defaultFlag: String,
        content: String
    ) throws -> String {
        guard contentIsRepresentable(content) else {
            throw BuilderError.contentNotRepresentable
        }
        let n = sanitizeToken(name)
        let flag = sanitizeToken(defaultFlag)
        return "%fillpart:name=\(n):default=\(flag)%\(content)%fillpartend%"
    }

    // MARK: - Token locating for visual editing

    /// Locates the innermost fill-in macro token containing `caretUTF16` (inclusive of boundaries)
    /// and returns its UTF-16 range and parsed `FillInSpec` so the Fill-In Builder can pre-populate
    /// and replace that exact token on save.
    public static func locateToken(in text: String, caretUTF16: Int) -> LocatedFillInToken? {
        guard caretUTF16 >= 0, caretUTF16 <= text.utf16.count else { return nil }

        let fillKeywords = ["filltext", "fillarea", "fillpopup", "fillpart"]
        let partEndLiteral = "%fillpartend%"
        var candidates: [LocatedFillInToken] = []
        var openParts: [(
            start: String.Index,
            headerEnd: String.Index,
            name: String,
            includeByDefault: Bool
        )] = []

        var i = text.startIndex
        var allowance = MacroParser.scanAllowance(for: text)

        while i < text.endIndex {
            guard text[i] == "%" else {
                i = text.index(after: i)
                continue
            }
            let rest = text[i...]
            if rest.hasPrefix(partEndLiteral) {
                let endIndex = text.index(i, offsetBy: partEndLiteral.count)
                if let open = openParts.popLast() {
                    let content = String(text[open.headerEnd..<i])
                    let range = NSRange(open.start..<endIndex, in: text)
                    let spec = FillInSpec(
                        kind: .part,
                        name: open.name,
                        includeByDefault: open.includeByDefault,
                        content: content
                    )
                    candidates.append(LocatedFillInToken(range: range, spec: spec))
                }
                i = endIndex
                continue
            }

            var matched = false
            for keyword in fillKeywords {
                let prefix = "%\(keyword):"
                guard rest.hasPrefix(prefix) else { continue }
                let bodyStart = text.index(i, offsetBy: prefix.count)
                guard let (body, afterClose) = scanFillBody(in: text, from: bodyStart, allowance: &allowance) else {
                    break
                }
                switch keyword {
                case "filltext":
                    let parsed = parseFillBody(body)
                    let range = NSRange(i..<afterClose, in: text)
                    candidates.append(LocatedFillInToken(
                        range: range,
                        spec: FillInSpec(kind: .text, name: parsed.name, defaultValue: parsed.defaultValue)
                    ))
                case "fillarea":
                    let parsed = parseFillBody(body)
                    let range = NSRange(i..<afterClose, in: text)
                    candidates.append(LocatedFillInToken(
                        range: range,
                        spec: FillInSpec(kind: .area, name: parsed.name, defaultValue: parsed.defaultValue)
                    ))
                case "fillpopup":
                    let parsed = MacroParser.parseFillPopupBody(body)
                    let range = NSRange(i..<afterClose, in: text)
                    candidates.append(LocatedFillInToken(
                        range: range,
                        spec: FillInSpec(
                            kind: .popup,
                            name: parsed.name,
                            defaultValue: parsed.defaultValue,
                            options: parsed.options
                        )
                    ))
                case "fillpart":
                    let parsed = parseFillBody(body)
                    let on = parsed.defaultValue.lowercased() != "no"
                    openParts.append((start: i, headerEnd: afterClose, name: parsed.name, includeByDefault: on))
                default:
                    break
                }
                i = afterClose
                matched = true
                break
            }
            if !matched {
                i = text.index(after: i)
            }
        }

        // Unclosed `%fillpart:...%` header: still editable without swallowing the rest of the snippet.
        for open in openParts {
            let range = NSRange(open.start..<open.headerEnd, in: text)
            let spec = FillInSpec(
                kind: .part,
                name: open.name,
                includeByDefault: open.includeByDefault,
                content: ""
            )
            candidates.append(LocatedFillInToken(range: range, spec: spec))
        }

        return candidates
            .filter { caretUTF16 >= $0.range.location && caretUTF16 <= $0.range.location + $0.range.length }
            .min { $0.range.length < $1.range.length }
    }

    private static func scanFillBody(
        in text: String,
        from bodyStart: String.Index,
        allowance: inout Int
    ) -> (body: String, afterClose: String.Index)? {
        var body = ""
        var index = bodyStart
        while index < text.endIndex {
            guard allowance > 0 else { return nil }
            allowance -= 1
            let character = text[index]
            if character == "%" {
                let next = text.index(after: index)
                if next < text.endIndex, text[next] == "%" {
                    body.append("%")
                    index = text.index(after: next)
                    continue
                }
                return (body, next)
            }
            body.append(character)
            index = text.index(after: index)
        }
        guard allowance > 0 else { return nil }
        allowance -= text.distance(from: bodyStart, to: text.endIndex)
        guard let legacy = text[bodyStart...].firstIndex(of: "%") else { return nil }
        return (String(text[bodyStart..<legacy]), text.index(after: legacy))
    }

    private static func parseFillBody(_ body: String) -> (name: String, defaultValue: String) {
        var name = ""
        var defaultValue = ""
        let beforeDefault: String
        let token = "default="
        if body.hasPrefix(token) {
            defaultValue = String(body.dropFirst(token.count))
            beforeDefault = ""
        } else if let clause = body.range(of: ":" + token) {
            defaultValue = String(body[clause.upperBound...])
            beforeDefault = String(body[..<clause.lowerBound])
        } else {
            beforeDefault = body
        }
        for part in beforeDefault.components(separatedBy: ":") {
            if part.hasPrefix("name=") {
                name = String(part.dropFirst("name=".count))
            } else if part.hasPrefix("width=") || part.hasPrefix("height=") {
                continue
            }
        }
        return (name, defaultValue)
    }
}
