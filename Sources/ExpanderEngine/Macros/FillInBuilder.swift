// Adapted from SnipKey Kit (MIT) — Copyright 2026 SnipKey contributors

import Foundation

/// A single named branch inside a conditional fill-in section (`%fillcond:` ... `%fillcondend%`).
public struct FillInBranch: Equatable {
    public var label: String
    public var content: String

    public init(label: String, content: String = "") {
        self.label = label
        self.content = content
    }
}

/// Editable model for a single fill-in macro used by the visual Fill-In Builder.
public struct FillInSpec: Equatable {
    public enum Kind: String, CaseIterable, Equatable {
        case text
        case area
        case popup
        case part
        case conditional
        case date
    }

    public var kind: Kind
    public var name: String
    public var defaultValue: String
    public var options: [String]
    public var includeByDefault: Bool
    public var content: String
    public var branches: [FillInBranch]
    public var rememberLastValue: Bool
    public var dateFormat: String

    public init(
        kind: Kind = .text,
        name: String = "",
        defaultValue: String = "",
        options: [String] = [],
        includeByDefault: Bool = true,
        content: String = "",
        branches: [FillInBranch] = [],
        rememberLastValue: Bool = false,
        dateFormat: String = DateFormatLibrary.defaultFillDateFormat
    ) {
        self.kind = kind
        self.name = name
        self.defaultValue = defaultValue
        self.options = options
        self.includeByDefault = includeByDefault
        self.content = content
        self.branches = branches
        self.rememberLastValue = rememberLastValue
        self.dateFormat = dateFormat
    }

    public func buildToken() throws -> String {
        switch kind {
        case .text:
            return FillInBuilder.fillText(
                name: name,
                defaultValue: defaultValue,
                rememberLastValue: rememberLastValue
            )
        case .area:
            return FillInBuilder.fillArea(
                name: name,
                defaultValue: defaultValue,
                rememberLastValue: rememberLastValue
            )
        case .popup:
            return FillInBuilder.fillPopup(
                name: name,
                options: options,
                defaultValue: defaultValue,
                rememberLastValue: rememberLastValue
            )
        case .part:
            return try FillInBuilder.fillPart(
                name: name,
                includeByDefault: includeByDefault,
                content: content,
                rememberLastValue: rememberLastValue
            )
        case .conditional:
            return try FillInBuilder.fillConditional(
                name: name,
                branches: branches,
                defaultBranch: defaultValue,
                rememberLastValue: rememberLastValue
            )
        case .date:
            return FillInBuilder.fillDate(
                name: name,
                format: dateFormat,
                defaultValue: defaultValue,
                rememberLastValue: rememberLastValue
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
        "%fillpartend%", "%fillpart:", "%fillcondend%", "%fillcond:", "%fillbranch:", "%case:", "%caseend%"
    ]

    /// Names and options cannot carry `:` or `%` — both are clause structure inside a
    /// `%keyword:…%` body. Stripped rather than rejected: unlike spliced fill-part content
    /// (see `contentIsRepresentable`), a mangled *name* is visible to the user in the fill-in
    /// prompt, so it reports itself.
    private static func sanitizeToken(_ token: String) -> String {
        token.filter { $0 != ":" && $0 != "%" }
    }

    /// Default values inside `%keyword:...%` bodies escape `%` as `%%` so literal percent signs
    /// and TextExpander dynamic macros round-trip safely through `MacroParser.scanBody`.
    private static func sanitizeDefault(_ value: String) -> String {
        value.replacingOccurrences(of: "%", with: "%%")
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

    public static func fillText(
        name: String,
        defaultValue: String,
        rememberLastValue: Bool = false
    ) -> String {
        let n = sanitizeToken(name)
        let d = sanitizeDefault(defaultValue)
        var body = "name=\(n)"
        if rememberLastValue { body += ":remember=yes" }
        if !d.isEmpty { body += ":default=\(d)" }
        return "%filltext:\(body)%"
    }

    public static func fillArea(
        name: String,
        defaultValue: String,
        rememberLastValue: Bool = false
    ) -> String {
        let n = sanitizeToken(name)
        let d = sanitizeDefault(defaultValue)
        var body = "name=\(n)"
        if rememberLastValue { body += ":remember=yes" }
        if !d.isEmpty { body += ":default=\(d)" }
        return "%fillarea:\(body)%"
    }

    public static func fillPopup(
        name: String,
        options: [String],
        defaultValue: String,
        rememberLastValue: Bool = false
    ) -> String {
        let n = sanitizeToken(name)
        let opts = options.map(sanitizeToken).filter { !$0.isEmpty }
        // A popup default is one of its options, so `:` is clause structure here too: the
        // parser would read `default=a:b` as default `a` plus an extra option `b`.
        let d = sanitizeToken(defaultValue)
        var body = "name=\(n)"
        if rememberLastValue { body += ":remember=yes" }
        for o in opts { body += ":\(o)" }
        if !d.isEmpty { body += ":default=\(d)" }
        return "%fillpopup:\(body)%"
    }

    /// Builds an interactive date-picker fill-in macro (`%filldate:name=...:format=...%`).
    /// Preserves colons inside custom `DateFormatter` patterns (such as `HH:mm`) while escaping `%`.
    public static func fillDate(
        name: String,
        format: String = DateFormatLibrary.defaultFillDateFormat,
        defaultValue: String = "",
        rememberLastValue: Bool = false
    ) -> String {
        let n = sanitizeToken(name)
        let trimmedFormat = format.trimmingCharacters(in: .whitespacesAndNewlines)
        let f = sanitizeDefault(trimmedFormat.isEmpty ? DateFormatLibrary.defaultFillDateFormat : trimmedFormat)
        let d = sanitizeDefault(defaultValue)
        var body = "name=\(n):format=\(f)"
        if rememberLastValue { body += ":remember=yes" }
        if !d.isEmpty { body += ":default=\(d)" }
        return "%filldate:\(body)%"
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
        content: String,
        rememberLastValue: Bool = false
    ) throws -> String {
        try fillPart(
            name: name,
            defaultFlag: includeByDefault ? "yes" : "no",
            content: content,
            rememberLastValue: rememberLastValue
        )
    }

    /// `defaultFlag` is the literal `default=` clause. The palette passes a placeholder
    /// (`⟦yes⟧`) here; the boolean overload passes `yes` or `no`. Colons and percent
    /// signs are stripped because both are clause structure, same as a fill-in name.
    public static func fillPart(
        name: String,
        defaultFlag: String,
        content: String,
        rememberLastValue: Bool = false
    ) throws -> String {
        guard contentIsRepresentable(content) else {
            throw BuilderError.contentNotRepresentable
        }
        let n = sanitizeToken(name)
        let flag = sanitizeToken(defaultFlag)
        var header = "name=\(n)"
        if rememberLastValue { header += ":remember=yes" }
        header += ":default=\(flag)"
        return "%fillpart:\(header)%\(content)%fillpartend%"
    }

    /// Builds a multi-branch conditional section (`%fillcond:...%` ... `%fillbranch:...%` ... `%fillcondend%`).
    ///
    /// - Throws: `BuilderError.contentNotRepresentable` when any branch's `content` contains
    ///   a structural marker from `reservedContentMarkers`.
    public static func fillConditional(
        name: String,
        branches: [FillInBranch],
        defaultBranch: String = "",
        rememberLastValue: Bool = false
    ) throws -> String {
        var sanitizedBranches: [FillInBranch] = []
        for branch in branches {
            guard contentIsRepresentable(branch.content) else {
                throw BuilderError.contentNotRepresentable
            }
            let label = sanitizeToken(branch.label)
            guard !label.isEmpty else { continue }
            sanitizedBranches.append(FillInBranch(label: label, content: branch.content))
        }
        let n = sanitizeToken(name)
        var header = "name=\(n)"
        if rememberLastValue { header += ":remember=yes" }
        for branch in sanitizedBranches {
            header += ":\(branch.label)"
        }
        // Names a branch label, which is sanitized the same way.
        let defaultLabel = sanitizeToken(defaultBranch)
        if !defaultLabel.isEmpty {
            header += ":default=\(defaultLabel)"
        }
        var result = "%fillcond:\(header)%"
        for branch in sanitizedBranches {
            result += "%fillbranch:\(branch.label)%\(branch.content)"
        }
        result += "%fillcondend%"
        return result
    }

    // MARK: - Token locating for visual editing

    /// Locates the innermost fill-in macro token containing `caretUTF16` (inclusive of boundaries)
    /// and returns its UTF-16 range and parsed `FillInSpec` so the Fill-In Builder can pre-populate
    /// and replace that exact token on save.
    public static func locateToken(in text: String, caretUTF16: Int) -> LocatedFillInToken? {
        guard caretUTF16 >= 0, caretUTF16 <= text.utf16.count else { return nil }

        let fillKeywords = ["filltext", "fillarea", "fillpopup", "filldate", "fillpart", "fillcond", "fillbranch"]
        let partEndLiteral = "%fillpartend%"
        let condEndLiteral = "%fillcondend%"
        var candidates: [LocatedFillInToken] = []
        var openParts: [(
            start: String.Index,
            headerEnd: String.Index,
            name: String,
            includeByDefault: Bool,
            rememberLastValue: Bool
        )] = []
        var openConds: [(
            start: String.Index,
            headerEnd: String.Index,
            name: String,
            defaultValue: String,
            options: [String],
            rememberLastValue: Bool,
            branches: [(label: String, bodyStart: String.Index, bodyEnd: String.Index?)]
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
                        content: content,
                        rememberLastValue: open.rememberLastValue
                    )
                    candidates.append(LocatedFillInToken(range: range, spec: spec))
                }
                i = endIndex
                continue
            }
            if rest.hasPrefix(condEndLiteral) {
                let endIndex = text.index(i, offsetBy: condEndLiteral.count)
                if var open = openConds.popLast() {
                    if !open.branches.isEmpty, open.branches[open.branches.count - 1].bodyEnd == nil {
                        open.branches[open.branches.count - 1].bodyEnd = i
                    }
                    let extractedBranches = open.branches.map { branch in
                        let bodyEnd = branch.bodyEnd ?? i
                        return FillInBranch(
                            label: branch.label,
                            content: String(text[branch.bodyStart..<bodyEnd])
                        )
                    }
                    let range = NSRange(open.start..<endIndex, in: text)
                    let spec = FillInSpec(
                        kind: .conditional,
                        name: open.name,
                        defaultValue: open.defaultValue,
                        options: open.options,
                        branches: extractedBranches,
                        rememberLastValue: open.rememberLastValue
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
                let honorsEscapes = keyword != "fillcond" && keyword != "fillbranch"
                guard let (body, afterClose) = scanFillBody(
                    in: text,
                    from: bodyStart,
                    allowance: &allowance,
                    honorsEscapes: honorsEscapes
                ) else {
                    break
                }
                switch keyword {
                case "filltext":
                    let parsed = parseFillBody(body)
                    let range = NSRange(i..<afterClose, in: text)
                    candidates.append(LocatedFillInToken(
                        range: range,
                        spec: FillInSpec(
                            kind: .text,
                            name: parsed.name,
                            defaultValue: parsed.defaultValue,
                            rememberLastValue: parsed.rememberLastValue
                        )
                    ))
                case "fillarea":
                    let parsed = parseFillBody(body)
                    let range = NSRange(i..<afterClose, in: text)
                    candidates.append(LocatedFillInToken(
                        range: range,
                        spec: FillInSpec(
                            kind: .area,
                            name: parsed.name,
                            defaultValue: parsed.defaultValue,
                            rememberLastValue: parsed.rememberLastValue
                        )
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
                            options: parsed.options,
                            rememberLastValue: parsed.rememberLastValue
                        )
                    ))
                case "filldate":
                    let parsed = MacroParser.parseFillDateBody(body)
                    let range = NSRange(i..<afterClose, in: text)
                    candidates.append(LocatedFillInToken(
                        range: range,
                        spec: FillInSpec(
                            kind: .date,
                            name: parsed.name,
                            defaultValue: parsed.defaultValue,
                            rememberLastValue: parsed.rememberLastValue,
                            dateFormat: parsed.format
                        )
                    ))
                case "fillpart":
                    let parsed = parseFillBody(body)
                    let on = parsed.defaultValue.lowercased() != "no"
                    openParts.append((
                        start: i,
                        headerEnd: afterClose,
                        name: parsed.name,
                        includeByDefault: on,
                        rememberLastValue: parsed.rememberLastValue
                    ))
                case "fillcond":
                    let parsed = MacroParser.parseFillPopupBody(body, isConditionalHeader: true)
                    openConds.append((
                        start: i,
                        headerEnd: afterClose,
                        name: parsed.name,
                        defaultValue: parsed.defaultValue,
                        options: parsed.options,
                        rememberLastValue: parsed.rememberLastValue,
                        branches: []
                    ))
                case "fillbranch":
                    if !openConds.isEmpty {
                        let condIdx = openConds.count - 1
                        if !openConds[condIdx].branches.isEmpty {
                            let lastBranchIdx = openConds[condIdx].branches.count - 1
                            if openConds[condIdx].branches[lastBranchIdx].bodyEnd == nil {
                                openConds[condIdx].branches[lastBranchIdx].bodyEnd = i
                            }
                        }
                        openConds[condIdx].branches.append((label: body, bodyStart: afterClose, bodyEnd: nil))
                    }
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
                content: "",
                rememberLastValue: open.rememberLastValue
            )
            candidates.append(LocatedFillInToken(range: range, spec: spec))
        }

        // Unclosed `%fillcond:...%` header: editable without swallowing the rest of the snippet.
        for open in openConds {
            let range = NSRange(open.start..<open.headerEnd, in: text)
            let spec = FillInSpec(
                kind: .conditional,
                name: open.name,
                defaultValue: open.defaultValue,
                options: open.options,
                branches: open.options.map { FillInBranch(label: $0) },
                rememberLastValue: open.rememberLastValue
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
        allowance: inout Int,
        honorsEscapes: Bool = true
    ) -> (body: String, afterClose: String.Index)? {
        var body = ""
        var index = bodyStart
        while index < text.endIndex {
            guard allowance > 0 else { return nil }
            allowance -= 1
            let character = text[index]
            if character == "%" {
                let next = text.index(after: index)
                if honorsEscapes, next < text.endIndex, text[next] == "%",
                   !MacroParser.sectionMarkerFollows(text[text.index(after: next)...]) {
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

    private static func parseFillBody(_ body: String) -> (name: String, defaultValue: String, rememberLastValue: Bool) {
        var name = ""
        var defaultValue = ""
        var rememberLastValue = false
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
            } else if part.hasPrefix("remember=") {
                rememberLastValue = String(part.dropFirst("remember=".count)).lowercased() == "yes"
            } else if part.hasPrefix("width=") || part.hasPrefix("height=") {
                continue
            }
        }
        return (name, defaultValue, rememberLastValue)
    }
}
