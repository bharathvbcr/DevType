import Foundation

/// Dialect-aware lexer and AST mapper that translates Alfred, Raycast, Typinator,
/// and aText dynamic placeholders into native DevType macros while recording source
/// spans and translation confidence for interactive import remediation.
public enum DynamicPlaceholderAdapter {

    public enum PlaceholderDialect: String, Equatable, Sendable {
        case alfred
        case raycast
        case typinator
        case aText
        case generic
    }

    public enum TranslationConfidence: String, Equatable, Sendable {
        case exact
        case approximate
        case unsupported
    }

    public struct SourceSpan: Equatable, Sendable {
        /// UTF-16 start offset in the original input string.
        public let start: Int
        /// UTF-16 end offset (exclusive) in the original input string.
        public let end: Int

        public init(start: Int, end: Int) {
            self.start = start
            self.end = end
        }

        public var length: Int { max(0, end - start) }

        public var nsRange: NSRange {
            NSRange(location: start, length: length)
        }
    }

    public enum ClipboardModifier: String, Equatable, Sendable {
        case uppercase
        case lowercase
        case titlecase
        case sentencecase
        case camelcase
        case snakecase
        case kebabcase
        case pascalcase
        case trim
        case percentEncoded = "percent-encoded"
        case jsonEncoded = "json-encoded"
        case raw
    }

    public enum PlaceholderNodeKind: Equatable, Sendable {
        case cursor
        case clipboard(modifier: ClipboardModifier?)
        case selection(modifier: ClipboardModifier?)
        case date(format: String?, offset: String?)
        case time(format: String?, offset: String?)
        case datetime(format: String?, offset: String?)
        case isodate(offset: String?)
        case dateComponent(String)
        case uuid(lowercase: Bool)
        case randomChoice([String])
        case snippet(trigger: String)
        case textArgument(name: String, defaultValue: String?)
        case popupArgument(name: String, options: [String], defaultValue: String?)
        case dateArgument(name: String, format: String, defaultValue: String?)
        case url
        case counter(name: String, step: Int)
        case caseTransform(transforms: [TextCaseTransform])
        case caseTransformEnd
        case conditional(name: String, branches: [String])
        case executableScript(command: String)
        case unsupported(keyword: String)
    }

    public struct PlaceholderNode: Equatable, Sendable {
        public let rawToken: String
        public let span: SourceSpan
        public let kind: PlaceholderNodeKind
        public let replacement: String
        public let confidence: TranslationConfidence
        /// Placeholders found inside this node's own body (an `{if ...}` section). Their text is
        /// already part of `replacement`, so they are reported but never applied as edits.
        public let nestedNodes: [PlaceholderNode]

        public init(
            rawToken: String,
            span: SourceSpan,
            kind: PlaceholderNodeKind,
            replacement: String,
            confidence: TranslationConfidence,
            nestedNodes: [PlaceholderNode] = []
        ) {
            self.rawToken = rawToken
            self.span = span
            self.kind = kind
            self.replacement = replacement
            self.confidence = confidence
            self.nestedNodes = nestedNodes
        }

        /// The same node with its spans moved from body offsets to offsets in the whole input.
        fileprivate func shifted(by offset: Int) -> PlaceholderNode {
            PlaceholderNode(
                rawToken: rawToken,
                span: SourceSpan(start: span.start + offset, end: span.end + offset),
                kind: kind,
                replacement: replacement,
                confidence: confidence,
                nestedNodes: nestedNodes.map { $0.shifted(by: offset) }
            )
        }
    }

    public struct Result: Equatable, Sendable {
        public let originalText: String
        public let text: String
        public let dialect: PlaceholderDialect
        public let nodes: [PlaceholderNode]

        public init(
            originalText: String,
            text: String,
            dialect: PlaceholderDialect,
            nodes: [PlaceholderNode]
        ) {
            self.originalText = originalText
            self.text = text
            self.dialect = dialect
            self.nodes = nodes
        }

        /// Every node in source order, each `{if ...}` section followed by the placeholders in it.
        public var allNodes: [PlaceholderNode] {
            nodes.flatMap { [$0] + $0.nestedNodes }
        }

        public var hasUnadaptedDynamicPlaceholder: Bool {
            allNodes.contains { $0.confidence == .unsupported }
        }

        public var hasApproximatePlaceholder: Bool {
            allNodes.contains { $0.confidence == .approximate }
        }

        public var hasTranslatedPlaceholders: Bool {
            nodes.contains { $0.confidence == .exact || $0.confidence == .approximate }
        }

        public var unsupportedNodes: [PlaceholderNode] {
            allNodes.filter { $0.confidence == .unsupported }
        }

        public var approximateNodes: [PlaceholderNode] {
            allNodes.filter { $0.confidence == .approximate }
        }

        public var referencedSnippetTriggers: [String] {
            allNodes.compactMap { node in
                if case .snippet(let trigger) = node.kind {
                    return trigger
                }
                return nil
            }
        }

        public var hasExecutableScript: Bool {
            allNodes.contains {
                if case .executableScript = $0.kind {
                    return true
                }
                return false
            }
        }
    }

    /// Known dynamic placeholder prefixes used by Raycast and Alfred.
    private static let knownDynamicPrefixes: Set<String> = [
        "date", "time", "datetime", "isodate", "uuid",
        "clipboard", "cursor", "snippet", "argument",
        "selection", "random", "day", "month", "year",
        "hour", "minute", "second", "weekday",
        "applescript", "shell", "script", "key"
    ]

    /// Adapts single-braced competitor placeholders into DevType macros using the given dialect.
    public static func adapt(
        _ input: String,
        dialect: PlaceholderDialect = .generic,
        interactiveTypinatorDateTokens: Bool = false
    ) -> Result {
        guard input.contains("{") else {
            return Result(originalText: input, text: input, dialect: dialect, nodes: [])
        }

        let chars = Array(input)
        var utf16Offsets = Array(repeating: 0, count: chars.count + 1)
        for i in 0..<chars.count {
            utf16Offsets[i + 1] = utf16Offsets[i] + String(chars[i]).utf16.count
        }

        var output = ""
        output.reserveCapacity(input.count)
        var nodes: [PlaceholderNode] = []
        var index = 0

        while index < chars.count {
            if chars[index] == "{" {
                // Typinator writes its input fields double-braced: `{{?Name}}`,
                // `{{?Name<default>}}` and `{{?Name(A|B)}}`. They are fill-ins, not DevType
                // `{{...}}` macros, so they are translated rather than copied through.
                if dialect == .typinator,
                   index + 2 < chars.count, chars[index + 1] == "{", chars[index + 2] == "?",
                   let node = parseTypinatorDoubleBracedField(
                       chars: chars,
                       openIndex: index,
                       utf16Offsets: utf16Offsets
                   ) {
                    nodes.append(node.node)
                    output.append(node.node.replacement)
                    index = node.nextIndex
                    continue
                }
                // Skip already double-braced `{{...}}` tokens verbatim.
                if index + 1 < chars.count && chars[index + 1] == "{" {
                    output.append("{")
                    output.append("{")
                    index += 2
                    continue
                }

                // Structured `{if ...}...{/if}` conditional blocks in Typinator and aText.
                if dialect == .typinator || dialect == .aText,
                   let conditional = parseConditionalBlock(
                       chars: chars,
                       openIndex: index,
                       utf16Offsets: utf16Offsets,
                       dialect: dialect
                   ) {
                    nodes.append(conditional.node)
                    output.append(conditional.node.replacement)
                    index = conditional.nextIndex
                    continue
                }

                let allowNestedBraces = (dialect == .typinator || dialect == .aText)
                    && index + 1 < chars.count
                    && chars[index + 1] == "?"
                if let closeIndex = scanTokenClose(
                    in: chars,
                    from: index + 1,
                    allowNestedBraces: allowNestedBraces
                ) {
                    let isDoubleClose = (closeIndex + 1 < chars.count && chars[closeIndex + 1] == "}")
                    if !isDoubleClose && closeIndex > index + 1 {
                        let inner = String(chars[(index + 1)..<closeIndex])
                        let rawToken = "{\(inner)}"
                        let span = SourceSpan(
                            start: utf16Offsets[index],
                            end: utf16Offsets[closeIndex + 1]
                        )
                        if let node = parseToken(
                            inner: inner,
                            rawToken: rawToken,
                            span: span,
                            dialect: dialect,
                            interactiveTypinatorDateTokens: interactiveTypinatorDateTokens
                        ) {
                            nodes.append(node)
                            output.append(node.replacement)
                            index = closeIndex + 1
                            continue
                        }
                    }
                }
            }

            output.append(chars[index])
            index += 1
        }

        return Result(originalText: input, text: output, dialect: dialect, nodes: nodes)
    }

    /// Translates competitor placeholders inside an `NSAttributedString` in place while
    /// preserving text attributes, styles, and embedded `NSTextAttachment` objects.
    public static func adapt(
        _ attributed: NSAttributedString,
        dialect: PlaceholderDialect = .generic
    ) -> (attributed: NSAttributedString, result: Result) {
        let sourceText = attributed.string
        let result = adapt(sourceText, dialect: dialect)
        let editableNodes = result.nodes.filter { $0.replacement != $0.rawToken }
        guard !editableNodes.isEmpty else {
            return (attributed, result)
        }

        let mutable = NSMutableAttributedString(attributedString: attributed)
        for node in editableNodes.reversed() {
            let nsRange = node.span.nsRange
            guard nsRange.location >= 0,
                  nsRange.location + nsRange.length <= mutable.length else {
                continue
            }
            mutable.replaceCharacters(in: nsRange, with: node.replacement)
        }
        return (mutable, result)
    }

    /// Scans from the character immediately after `{` to the matching `}` on the same line,
    /// respecting quoted attribute values (`"..."` / `'...'`) with backslash escapes.
    /// When `allowNestedBraces` is true (used for Typinator `{?...}` fill-ins), balanced
    /// nested `{...}` placeholders inside default values are included until the outer `}`.
    private static func scanTokenClose(
        in chars: [Character],
        from start: Int,
        allowNestedBraces: Bool = false
    ) -> Int? {
        var index = start
        var activeQuote: Character?
        var braceDepth = 0
        while index < chars.count {
            let c = chars[index]
            if c == "\n" || c == "\r" {
                return nil
            }
            if let quote = activeQuote {
                if c == "\\" && index + 1 < chars.count {
                    index += 2
                    continue
                }
                if c == quote {
                    activeQuote = nil
                }
                index += 1
                continue
            }
            if c == "\"" || c == "'" {
                activeQuote = c
                index += 1
                continue
            }
            if c == "{" {
                if allowNestedBraces {
                    braceDepth += 1
                    index += 1
                    continue
                }
                return nil
            }
            if c == "}" {
                if braceDepth == 0 {
                    return index
                }
                braceDepth -= 1
            }
            index += 1
        }
        return nil
    }

    // MARK: - Token Parsing

    private static func parseToken(
        inner: String,
        rawToken: String,
        span: SourceSpan,
        dialect: PlaceholderDialect,
        interactiveTypinatorDateTokens: Bool = false
    ) -> PlaceholderNode? {
        let trimmed = inner.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return nil }

        if dialect == .typinator,
           let typinatorNode = parseTypinatorToken(
               trimmed: trimmed,
               rawToken: rawToken,
               span: span,
               interactiveTypinatorDateTokens: interactiveTypinatorDateTokens
           ) {
            return typinatorNode
        }

        if dialect == .aText,
           let aTextNode = parseATextToken(trimmed: trimmed, rawToken: rawToken, span: span) {
            return aTextNode
        }

        guard let (keyword, remainder) = extractLeadingKeyword(trimmed) else {
            return nil
        }

        switch keyword {
        case "cursor":
            guard remainder.isEmpty else {
                return unsupportedNode(keyword: keyword, rawToken: rawToken, span: span)
            }
            return PlaceholderNode(
                rawToken: rawToken,
                span: span,
                kind: .cursor,
                replacement: "{{cursor}}",
                confidence: .exact
            )

        case "clipboard":
            return parseClipboard(
                remainder: remainder,
                rawToken: rawToken,
                span: span,
                dialect: dialect
            )

        case "selection":
            return parseSelection(
                remainder: remainder,
                rawToken: rawToken,
                span: span,
                dialect: dialect
            )

        case "date":
            return parseTemporal(
                kind: .date,
                remainder: remainder,
                rawToken: rawToken,
                span: span,
                dialect: dialect
            )

        case "time":
            return parseTemporal(
                kind: .time,
                remainder: remainder,
                rawToken: rawToken,
                span: span,
                dialect: dialect
            )

        case "datetime":
            return parseTemporal(
                kind: .datetime,
                remainder: remainder,
                rawToken: rawToken,
                span: span,
                dialect: dialect
            )

        case "isodate":
            return parseTemporal(
                kind: .isodate,
                remainder: remainder,
                rawToken: rawToken,
                span: span,
                dialect: dialect
            )

        case "year", "month", "day", "weekday", "hour", "minute", "second":
            return parseDateComponent(
                keyword: keyword,
                remainder: remainder,
                rawToken: rawToken,
                span: span,
                dialect: dialect
            )

        case "uuid":
            return parseUUID(
                remainder: remainder,
                rawToken: rawToken,
                span: span
            )

        case "random":
            return parseRandom(
                remainder: remainder,
                rawToken: rawToken,
                span: span
            )

        case "snippet":
            return parseSnippetReference(
                remainder: remainder,
                rawToken: rawToken,
                span: span,
                dialect: dialect
            )

        case "argument":
            return parseArgument(
                remainder: remainder,
                rawToken: rawToken,
                span: span
            )

        default:
            return unsupportedNode(keyword: keyword, rawToken: rawToken, span: span)
        }
    }

    /// Extracts a known leading ASCII keyword followed by either end-of-string or a valid
    /// placeholder delimiter (` `, `:`, `+`, `-`, `=`, `|`).
    private static func extractLeadingKeyword(_ text: String) -> (keyword: String, remainder: String)? {
        var keyword = ""
        var index = text.startIndex
        while index < text.endIndex {
            let scalar = text[index].unicodeScalars.first
            if let value = scalar?.value,
               (value >= 65 && value <= 90) || (value >= 97 && value <= 122),
               text[index].unicodeScalars.count == 1 {
                keyword.append(text[index])
                index = text.index(after: index)
            } else {
                break
            }
        }
        let lowerKeyword = keyword.lowercased()
        guard !lowerKeyword.isEmpty, knownDynamicPrefixes.contains(lowerKeyword) else {
            return nil
        }
        if index == text.endIndex {
            return (lowerKeyword, "")
        }
        let delimiter = text[index]
        guard delimiter == " " || delimiter == ":" || delimiter == "+" || delimiter == "-"
            || delimiter == "=" || delimiter == "|" else {
            return nil
        }
        return (lowerKeyword, String(text[index...]))
    }

    private static func unsupportedNode(
        keyword: String,
        rawToken: String,
        span: SourceSpan
    ) -> PlaceholderNode {
        PlaceholderNode(
            rawToken: rawToken,
            span: span,
            kind: .unsupported(keyword: keyword),
            replacement: rawToken,
            confidence: .unsupported
        )
    }

    // MARK: - aText Dialect

    private static let aTextUnsupportedKeywords: Set<String> = [
        "delay", "pause", "wait", "key", "hotkey", "shortcut",
        "mouse", "click", "file", "url", "env", "var", "variable",
        "set", "repeat", "loop", "javascript", "python", "perl"
    ]

    private static let aTextInlineScriptKeywords: [String] = [
        "shell", "script", "bash", "sh", "applescript", "osascript"
    ]

    private static let conditionalControlKeywords: Set<String> = [
        "if", "else", "elseif", "elif"
    ]

    private static func parseATextToken(
        trimmed: String,
        rawToken: String,
        span: SourceSpan
    ) -> PlaceholderNode? {
        // Cursor placement: `{|}` or `{^}`
        if trimmed == "|" || trimmed == "^" {
            return PlaceholderNode(
                rawToken: rawToken,
                span: span,
                kind: .cursor,
                replacement: "{{cursor}}",
                confidence: .exact
            )
        }

        // Fill-in shorthand: `{?Name}`, `{?Name=Default}`, `{?Name|Opt1|*Opt2}`
        if trimmed.hasPrefix("?") {
            let body = String(trimmed.dropFirst()).trimmingCharacters(in: .whitespaces)
            return parseTypinatorFillIn(body: body, rawToken: rawToken, span: span, dialect: .aText)
        }

        // Closing block tags (`{/case}`, `{/if}`) must be checked before the `{/...}` script prefix.
        if let closingNode = parseClosingBlockTag(trimmed: trimmed, rawToken: rawToken, span: span) {
            return closingNode
        }

        // External script invocation sigil: `{/ScriptName}` or `{/ScriptName arg}`
        if trimmed.hasPrefix("/") {
            return parseExternalScriptToken(trimmed: trimmed, rawToken: rawToken, span: span)
        }

        // Counter sigil: `{#name}`, `{#name+N}`, `{#name-N}` (comments/assignments stay unsupported)
        if trimmed.hasPrefix("#") {
            return parseCounterSigil(trimmed: trimmed, rawToken: rawToken, span: span)
        }

        // Nested snippet include: `{include:abbrev}` or `{include abbrev}`
        if let remainder = stripLeadingKeyword("include", from: trimmed) {
            return parseSnippetReference(
                remainder: remainder,
                rawToken: rawToken,
                span: span,
                dialect: .aText
            )
        }

        // Persistent counter: `{counter}`, `{counter:name}`, `{counter:name:+N}`
        if let remainder = stripLeadingKeyword("counter", from: trimmed) {
            return parseCounterKeyword(remainder: remainder, rawToken: rawToken, span: span)
        }

        // Case transform block opener: `{case:upper}`, `{case:trim | lower}`
        if let remainder = stripLeadingKeyword("case", from: trimmed) {
            return parseCaseTransform(remainder: remainder, rawToken: rawToken, span: span)
        }

        // Unmatched or malformed conditional tags stay unsupported literal text.
        if matchLeadingKeyword(in: conditionalControlKeywords, from: trimmed) != nil {
            return unsupportedNode(keyword: "if", rawToken: rawToken, span: span)
        }

        // Inline executable script tokens: `{shell:...}`, `{script:...}`, `{applescript:...}`, etc.
        for keyword in aTextInlineScriptKeywords {
            if let remainder = stripLeadingKeyword(keyword, from: trimmed) {
                return parseInlineScriptKeyword(
                    keyword: keyword,
                    remainder: remainder,
                    rawToken: rawToken,
                    span: span
                )
            }
        }

        // Explicit aText fill-in / field / input / popup forms:
        // `{field:Name}`, `{field:Name=Default}`, `{fillin:Name|Opt1|*Opt2}`,
        // `{input:Name=Default}`, `{popup:Name|Opt1|*Opt2}`, `{choice:Name|Opt1|*Opt2}`.
        for keyword in ["field", "fillin", "input"] {
            if let remainder = stripLeadingKeyword(keyword, from: trimmed) {
                return parseATextFillIn(
                    keyword: keyword,
                    remainder: remainder,
                    rawToken: rawToken,
                    span: span
                )
            }
        }
        for keyword in ["popup", "choice"] {
            if let remainder = stripLeadingKeyword(keyword, from: trimmed) {
                return parseATextPopup(
                    keyword: keyword,
                    remainder: remainder,
                    rawToken: rawToken,
                    span: span
                )
            }
        }

        // Clipboard and selection shorthands: `{clip}`, `{clip:upper}`, `{sel}`, `{sel:lower}`
        if let remainder = stripLeadingKeyword("clip", from: trimmed) {
            return parseClipboard(
                remainder: remainder,
                rawToken: rawToken,
                span: span,
                dialect: .aText
            )
        }
        if let remainder = stripLeadingKeyword("sel", from: trimmed) {
            return parseSelection(
                remainder: remainder,
                rawToken: rawToken,
                span: span,
                dialect: .aText
            )
        }

        // Named date/time presets: `{shortdate}`, `{longdate}`, `{shorttime}`, `{longtime}`, `{ddate}`
        if let presetNode = parseTypinatorNamedTemporal(trimmed: trimmed, rawToken: rawToken, span: span) {
            return presetNode
        }

        // Case-sensitive date/time component tokens: `{YYYY}`, `{MM}`, `{DD+7}`, `{HH}`, `{mm}`, `{ss}`
        if let componentNode = parseTypinatorDateToken(trimmed: trimmed, rawToken: rawToken, span: span) {
            return componentNode
        }

        // Known aText-specific unsupported keywords (key, delay, file, env, etc.)
        if let unsupportedKeyword = matchLeadingKeyword(in: aTextUnsupportedKeywords, from: trimmed) {
            return unsupportedNode(keyword: unsupportedKeyword, rawToken: rawToken, span: span)
        }

        return nil
    }

    private static func parseATextFillIn(
        keyword: String,
        remainder: String,
        rawToken: String,
        span: SourceSpan
    ) -> PlaceholderNode {
        let trimmed = remainder.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty {
            let replacement = FillInBuilder.fillText(name: "Field", defaultValue: "")
            return PlaceholderNode(
                rawToken: rawToken,
                span: span,
                kind: .textArgument(name: "Field", defaultValue: nil),
                replacement: replacement,
                confidence: .exact
            )
        }

        if trimmed.hasPrefix(":") {
            let body = String(trimmed.dropFirst()).trimmingCharacters(in: .whitespaces)
            return parseTypinatorFillIn(body: body, rawToken: rawToken, span: span, dialect: .aText)
        }

        let attrs = parseAttributes(trimmed)
        if !attrs.isEmpty {
            return parseArgument(remainder: remainder, rawToken: rawToken, span: span)
        }

        return unsupportedNode(keyword: keyword, rawToken: rawToken, span: span)
    }

    private static func parseATextPopup(
        keyword: String,
        remainder: String,
        rawToken: String,
        span: SourceSpan
    ) -> PlaceholderNode {
        let trimmed = remainder.trimmingCharacters(in: .whitespaces)
        guard trimmed.hasPrefix(":") else {
            let attrs = parseAttributes(trimmed)
            if !attrs.isEmpty {
                return parseArgument(remainder: remainder, rawToken: rawToken, span: span)
            }
            return unsupportedNode(keyword: keyword, rawToken: rawToken, span: span)
        }
        let body = String(trimmed.dropFirst()).trimmingCharacters(in: .whitespaces)
        guard !body.isEmpty else {
            return unsupportedNode(keyword: keyword, rawToken: rawToken, span: span)
        }
        if body.contains("|") {
            return parseTypinatorFillIn(body: body, rawToken: rawToken, span: span, dialect: .aText)
        }
        let options = body.components(separatedBy: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        guard !options.isEmpty else {
            return unsupportedNode(keyword: keyword, rawToken: rawToken, span: span)
        }
        let parsed = parseTypinatorPopupOptions(options)
        guard !parsed.options.isEmpty else {
            return unsupportedNode(keyword: keyword, rawToken: rawToken, span: span)
        }
        let replacement = FillInBuilder.fillPopup(
            name: "Choice",
            options: parsed.options,
            defaultValue: parsed.defaultValue ?? ""
        )
        return PlaceholderNode(
            rawToken: rawToken,
            span: span,
            kind: .popupArgument(name: "Choice", options: parsed.options, defaultValue: parsed.defaultValue),
            replacement: replacement,
            confidence: .exact
        )
    }

    // MARK: - Typinator Dialect

    private static let typinatorUnsupportedKeywords: Set<String> = [
        "delay", "mouse", "file", "set"
    ]

    private static func parseTypinatorToken(
        trimmed: String,
        rawToken: String,
        span: SourceSpan,
        interactiveTypinatorDateTokens: Bool = false
    ) -> PlaceholderNode? {
        // Cursor placement: `{^}`
        if trimmed == "^" {
            return PlaceholderNode(
                rawToken: rawToken,
                span: span,
                kind: .cursor,
                replacement: "{{cursor}}",
                confidence: .exact
            )
        }

        // Interactive fill-in / popup: `{?Name}`, `{?Name=Default}`, `{?Name|Opt1|*Opt2}`
        if trimmed.hasPrefix("?") {
            let body = String(trimmed.dropFirst()).trimmingCharacters(in: .whitespaces)
            return parseTypinatorFillIn(body: body, rawToken: rawToken, span: span)
        }

        // Closing block tags (`{/case}`, `{/if}`) must be checked before the `{/...}` script prefix.
        if let closingNode = parseClosingBlockTag(trimmed: trimmed, rawToken: rawToken, span: span) {
            return closingNode
        }

        // External script invocation: `{/ScriptName}` or `{/ScriptName arg}`
        if trimmed.hasPrefix("/") {
            return parseExternalScriptToken(trimmed: trimmed, rawToken: rawToken, span: span)
        }

        // Counters (`{#name}`, `{#name+N}`, `{#name-N}`); comments and assignments stay unsupported.
        if trimmed.hasPrefix("#") {
            return parseCounterSigil(trimmed: trimmed, rawToken: rawToken, span: span)
        }

        // Nested snippet include: `{include:abbrev}` or `{include abbrev}`
        if let remainder = stripLeadingKeyword("include", from: trimmed) {
            return parseSnippetReference(
                remainder: remainder,
                rawToken: rawToken,
                span: span,
                dialect: .typinator
            )
        }

        // Case transform block opener: `{case:upper}`, `{case:trim | lower}`
        if let remainder = stripLeadingKeyword("case", from: trimmed) {
            return parseCaseTransform(remainder: remainder, rawToken: rawToken, span: span)
        }

        // Unmatched or malformed conditional tags stay unsupported literal text.
        if matchLeadingKeyword(in: conditionalControlKeywords, from: trimmed) != nil {
            return unsupportedNode(keyword: "if", rawToken: rawToken, span: span)
        }

        // Typinator active browser URL: `{url}`
        if trimmed.lowercased() == "url" {
            return PlaceholderNode(
                rawToken: rawToken,
                span: span,
                kind: .url,
                replacement: "{{url}}",
                confidence: .exact
            )
        }

        // Typinator clipboard shorthand: `{clip}`, `{clip:upper}`, `{clip | lower}`
        if let remainder = stripLeadingKeyword("clip", from: trimmed) {
            return parseClipboard(
                remainder: remainder,
                rawToken: rawToken,
                span: span,
                dialect: .typinator
            )
        }

        // Typinator named date/time presets: `{shortdate}`, `{longdate}`, `{shorttime}`, `{longtime}`, `{ddate}`
        if let presetNode = parseTypinatorNamedTemporal(
            trimmed: trimmed,
            rawToken: rawToken,
            span: span,
            interactiveTypinatorDateTokens: interactiveTypinatorDateTokens
        ) {
            return presetNode
        }

        // Typinator date/time component tokens: `{YYYY}`, `{MM}`, `{DD+7}`, `{HH}`, `{mm}`, `{ss}`, etc.
        if let componentNode = parseTypinatorDateToken(trimmed: trimmed, rawToken: rawToken, span: span) {
            return componentNode
        }

        // Typinator-specific unsupported keywords (delay, mouse, file, set)
        if let unsupportedKeyword = matchLeadingKeyword(in: typinatorUnsupportedKeywords, from: trimmed) {
            return unsupportedNode(keyword: unsupportedKeyword, rawToken: rawToken, span: span)
        }

        return nil
    }

    // MARK: - Typinator & aText Counters, Case, Scripts, and Conditionals

    private static func parseClosingBlockTag(
        trimmed: String,
        rawToken: String,
        span: SourceSpan
    ) -> PlaceholderNode? {
        let lower = trimmed.lowercased()
        if lower == "/case" {
            return PlaceholderNode(
                rawToken: rawToken,
                span: span,
                kind: .caseTransformEnd,
                replacement: "%caseend%",
                confidence: .exact
            )
        }
        if lower == "/if" {
            return unsupportedNode(keyword: "if", rawToken: rawToken, span: span)
        }
        return nil
    }

    private static func parseExternalScriptToken(
        trimmed: String,
        rawToken: String,
        span: SourceSpan
    ) -> PlaceholderNode {
        let body = String(trimmed.dropFirst()).trimmingCharacters(in: .whitespaces)
        guard !body.isEmpty else {
            return unsupportedNode(keyword: "script", rawToken: rawToken, span: span)
        }
        let replacement = TEImporter.makeExecutableMacroToken(command: body)
        return PlaceholderNode(
            rawToken: rawToken,
            span: span,
            kind: .executableScript(command: body),
            replacement: replacement,
            confidence: .approximate
        )
    }

    private static func parseInlineScriptKeyword(
        keyword: String,
        remainder: String,
        rawToken: String,
        span: SourceSpan
    ) -> PlaceholderNode {
        var trimmed = remainder.trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix(":") {
            trimmed = String(trimmed.dropFirst()).trimmingCharacters(in: .whitespaces)
        }
        guard !trimmed.isEmpty else {
            return unsupportedNode(keyword: keyword, rawToken: rawToken, span: span)
        }
        let command: String
        if keyword == "applescript" || keyword == "osascript" {
            command = "applescript:\(trimmed)"
        } else {
            command = trimmed
        }
        let replacement = TEImporter.makeExecutableMacroToken(command: command)
        return PlaceholderNode(
            rawToken: rawToken,
            span: span,
            kind: .executableScript(command: command),
            replacement: replacement,
            confidence: .exact
        )
    }

    private static func parseCounterSigil(
        trimmed: String,
        rawToken: String,
        span: SourceSpan
    ) -> PlaceholderNode {
        let body = String(trimmed.dropFirst())
        return parseCounterSpec(body, fallbackKeyword: "variable", rawToken: rawToken, span: span)
    }

    private static func parseCounterKeyword(
        remainder: String,
        rawToken: String,
        span: SourceSpan
    ) -> PlaceholderNode {
        let trimmed = remainder.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty {
            return PlaceholderNode(
                rawToken: rawToken,
                span: span,
                kind: .counter(name: "default", step: 1),
                replacement: "{{counter:default}}",
                confidence: .exact
            )
        }
        if trimmed.hasPrefix(":") {
            let body = String(trimmed.dropFirst()).trimmingCharacters(in: .whitespaces)
            return parseCounterSpec(body, fallbackKeyword: "counter", rawToken: rawToken, span: span)
        }
        let attrs = parseAttributes(trimmed)
        if let name = attrs["name"]?.trimmingCharacters(in: .whitespaces), !name.isEmpty {
            if let stepAttr = attrs["step"]?.trimmingCharacters(in: .whitespaces), !stepAttr.isEmpty {
                let signed = (stepAttr.hasPrefix("+") || stepAttr.hasPrefix("-")) ? stepAttr : "+\(stepAttr)"
                return parseCounterSpec("\(name):\(signed)", fallbackKeyword: "counter", rawToken: rawToken, span: span)
            }
            return parseCounterSpec(name, fallbackKeyword: "counter", rawToken: rawToken, span: span)
        }
        return parseCounterSpec(trimmed, fallbackKeyword: "counter", rawToken: rawToken, span: span)
    }

    private static func parseCounterSpec(
        _ body: String,
        fallbackKeyword: String,
        rawToken: String,
        span: SourceSpan
    ) -> PlaceholderNode {
        guard !body.isEmpty,
              !body.contains(where: { $0.isWhitespace }),
              !body.contains("="),
              !body.contains("{"),
              !body.contains("}") else {
            return unsupportedNode(keyword: fallbackKeyword, rawToken: rawToken, span: span)
        }

        let namePart: String
        let explicitStep: Int?

        if let colonIndex = body.lastIndex(of: ":") {
            namePart = String(body[..<colonIndex])
            let offsetPart = String(body[body.index(after: colonIndex)...])
            guard let parsedStep = parseSignedCounterOffset(offsetPart) else {
                return unsupportedNode(keyword: fallbackKeyword, rawToken: rawToken, span: span)
            }
            explicitStep = parsedStep
        } else if let split = splitTrailingCounterOffset(body) {
            namePart = split.name
            explicitStep = split.step
        } else {
            namePart = body
            explicitStep = nil
        }

        guard isValidCounterIdentifier(namePart), namePart.lowercased() != "set" else {
            return unsupportedNode(keyword: fallbackKeyword, rawToken: rawToken, span: span)
        }

        if let rawStep = explicitStep {
            let clamped = min(max(rawStep, -MacroCounterSpec.maxStepMagnitude), MacroCounterSpec.maxStepMagnitude)
            let formattedOffset = clamped >= 0 ? "+\(clamped)" : "\(clamped)"
            return PlaceholderNode(
                rawToken: rawToken,
                span: span,
                kind: .counter(name: namePart, step: clamped),
                replacement: "{{counter:\(namePart):\(formattedOffset)}}",
                confidence: .exact
            )
        }

        return PlaceholderNode(
            rawToken: rawToken,
            span: span,
            kind: .counter(name: namePart, step: 1),
            replacement: "{{counter:\(namePart)}}",
            confidence: .exact
        )
    }

    private static func parseSignedCounterOffset(_ text: String) -> Int? {
        guard text.hasPrefix("+") || text.hasPrefix("-") else { return nil }
        let digits = text.dropFirst()
        guard !digits.isEmpty, digits.allSatisfy({ $0.isASCII && $0.isNumber }) else {
            return nil
        }
        return Int(text)
    }

    private static func splitTrailingCounterOffset(_ body: String) -> (name: String, step: Int)? {
        var digitStart = body.endIndex
        while digitStart > body.startIndex {
            let prev = body.index(before: digitStart)
            if body[prev].isASCII, body[prev].isNumber {
                digitStart = prev
            } else {
                break
            }
        }
        guard digitStart < body.endIndex, digitStart > body.startIndex else { return nil }
        let signIndex = body.index(before: digitStart)
        let sign = body[signIndex]
        guard sign == "+" || sign == "-", signIndex > body.startIndex else { return nil }
        let name = String(body[..<signIndex])
        let offsetText = String(body[signIndex...])
        guard let step = Int(offsetText) else { return nil }
        return (name, step)
    }

    private static func isValidCounterIdentifier(_ name: String) -> Bool {
        guard let first = name.first,
              first.isASCII,
              first.isLetter || first == "_" else {
            return false
        }
        return name.allSatisfy { char in
            char.isASCII && (char.isLetter || char.isNumber || char == "_" || char == "-" || char == ".")
        }
    }

    private static func parseCaseTransform(
        remainder: String,
        rawToken: String,
        span: SourceSpan
    ) -> PlaceholderNode {
        var spec = remainder.trimmingCharacters(in: .whitespaces)
        if spec.hasPrefix(":") {
            spec = String(spec.dropFirst()).trimmingCharacters(in: .whitespaces)
        }
        guard let transforms = TextCaseTransform.chain(named: spec) else {
            return unsupportedNode(keyword: "case", rawToken: rawToken, span: span)
        }
        let canonical = transforms.map(\.rawValue).joined(separator: " | ")
        return PlaceholderNode(
            rawToken: rawToken,
            span: span,
            kind: .caseTransform(transforms: transforms),
            replacement: "%case:\(canonical)%",
            confidence: .exact
        )
    }

    private enum ConditionalTagKind {
        case openIf(condition: String)
        case elseIf(condition: String)
        case elseBranch
        case closeIf
    }

    private static func classifyConditionalTag(_ trimmed: String) -> ConditionalTagKind? {
        let lower = trimmed.lowercased()
        if lower == "/if" {
            return .closeIf
        }
        if lower == "else" {
            return .elseBranch
        }
        if let remainder = stripLeadingKeyword("if", from: trimmed) {
            if let condition = extractConditionalCondition(from: remainder) {
                return .openIf(condition: condition)
            }
            return nil
        }
        for keyword in ["elseif", "elif"] {
            if let remainder = stripLeadingKeyword(keyword, from: trimmed),
               let condition = extractConditionalCondition(from: remainder) {
                return .elseIf(condition: condition)
            }
        }
        if let remainder = stripLeadingKeyword("else", from: trimmed) {
            let afterElse = remainder.trimmingCharacters(in: .whitespaces)
            if let ifRemainder = stripLeadingKeyword("if", from: afterElse),
               let condition = extractConditionalCondition(from: ifRemainder) {
                return .elseIf(condition: condition)
            }
        }
        return nil
    }

    private static func extractConditionalCondition(from remainder: String) -> String? {
        var trimmed = remainder.trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix(":") {
            trimmed = String(trimmed.dropFirst()).trimmingCharacters(in: .whitespaces)
        }
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func sanitizeConditionalLabel(_ raw: String, fallback: String) -> String {
        let cleaned = raw
            .replacingOccurrences(of: ":", with: "")
            .replacingOccurrences(of: "%", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? fallback : cleaned
    }

    /// Translates one `{if ...}...{/if}` block. A block that contains another `{if ...}` is
    /// refused before its body is adapted: fill-in sections cannot nest, and adapting the inner
    /// block only to discard it would double the work at every nesting level.
    private static func parseConditionalBlock(
        chars: [Character],
        openIndex: Int,
        utf16Offsets: [Int],
        dialect: PlaceholderDialect
    ) -> (node: PlaceholderNode, nextIndex: Int)? {
        guard let openClose = scanTokenClose(in: chars, from: openIndex + 1, allowNestedBraces: true),
              openClose > openIndex + 1,
              !(openClose + 1 < chars.count && chars[openClose + 1] == "}") else {
            return nil
        }

        let openInner = String(chars[(openIndex + 1)..<openClose]).trimmingCharacters(in: .whitespaces)
        guard case .openIf(let initialCondition) = classifyConditionalTag(openInner) else {
            return nil
        }

        var branches: [(label: String, rawBody: String, start: Int)] = []
        var currentLabel = initialCondition
        var currentBodyStart = openClose + 1
        var sawElse = false
        var cursor = openClose + 1

        while cursor < chars.count {
            if chars[cursor] == "{" {
                if cursor + 1 < chars.count && chars[cursor + 1] == "{" {
                    cursor += 2
                    continue
                }
                if let tagClose = scanTokenClose(in: chars, from: cursor + 1, allowNestedBraces: true),
                   tagClose > cursor + 1,
                   !(tagClose + 1 < chars.count && chars[tagClose + 1] == "}") {
                    let tagInner = String(chars[(cursor + 1)..<tagClose]).trimmingCharacters(in: .whitespaces)
                    if let tagKind = classifyConditionalTag(tagInner) {
                        switch tagKind {
                        case .openIf:
                            return nil
                        case .elseIf(let nextCondition):
                            guard !sawElse else { return nil }
                            let body = String(chars[currentBodyStart..<cursor])
                            branches.append((label: currentLabel, rawBody: body, start: currentBodyStart))
                            currentLabel = nextCondition
                            currentBodyStart = tagClose + 1
                            cursor = tagClose + 1
                            continue
                        case .elseBranch:
                            guard !sawElse else { return nil }
                            let body = String(chars[currentBodyStart..<cursor])
                            branches.append((label: currentLabel, rawBody: body, start: currentBodyStart))
                            currentLabel = "Else"
                            currentBodyStart = tagClose + 1
                            sawElse = true
                            cursor = tagClose + 1
                            continue
                        case .closeIf:
                            let body = String(chars[currentBodyStart..<cursor])
                            branches.append((label: currentLabel, rawBody: body, start: currentBodyStart))
                            let endIndex = tagClose + 1
                            let rawToken = String(chars[openIndex..<endIndex])
                            let span = SourceSpan(
                                start: utf16Offsets[openIndex],
                                end: utf16Offsets[endIndex]
                            )
                            let fieldName = sanitizeConditionalLabel(initialCondition, fallback: "Condition")
                            if branches.count == 1 {
                                let adaptedBody = adapt(branches[0].rawBody, dialect: dialect)
                                guard let replacement = try? FillInBuilder.fillPart(
                                    name: fieldName,
                                    defaultFlag: "yes",
                                    content: adaptedBody.text
                                ) else {
                                    return nil
                                }
                                let node = PlaceholderNode(
                                    rawToken: rawToken,
                                    span: span,
                                    kind: .conditional(name: fieldName, branches: [fieldName]),
                                    replacement: replacement,
                                    confidence: .approximate,
                                    nestedNodes: adaptedBody.nodes.map {
                                        $0.shifted(by: utf16Offsets[branches[0].start])
                                    }
                                )
                                return (node, endIndex)
                            }

                            var usedLabels: Set<String> = []
                            var builtBranches: [FillInBranch] = []
                            var branchLabels: [String] = []
                            var nestedNodes: [PlaceholderNode] = []
                            for (idx, branch) in branches.enumerated() {
                                let fallback = idx == 0 ? "Condition" : "Branch \(idx + 1)"
                                var label = sanitizeConditionalLabel(branch.label, fallback: fallback)
                                if usedLabels.contains(label) {
                                    var suffix = 2
                                    while usedLabels.contains("\(label) \(suffix)") {
                                        suffix += 1
                                    }
                                    label = "\(label) \(suffix)"
                                }
                                usedLabels.insert(label)
                                let adaptedBody = adapt(branch.rawBody, dialect: dialect)
                                nestedNodes += adaptedBody.nodes.map { $0.shifted(by: utf16Offsets[branch.start]) }
                                builtBranches.append(FillInBranch(label: label, content: adaptedBody.text))
                                branchLabels.append(label)
                            }

                            guard builtBranches.count >= 2,
                                  let replacement = try? FillInBuilder.fillConditional(
                                      name: fieldName,
                                      branches: builtBranches,
                                      defaultBranch: branchLabels[0]
                                  ) else {
                                return nil
                            }
                            let node = PlaceholderNode(
                                rawToken: rawToken,
                                span: span,
                                kind: .conditional(name: fieldName, branches: branchLabels),
                                replacement: replacement,
                                confidence: .approximate,
                                nestedNodes: nestedNodes
                            )
                            return (node, endIndex)
                        }
                    }
                }
            }
            cursor += 1
        }

        return nil
    }

    /// `{{?Name}}`, `{{?Name<default>}}`, `{{?Name(A|*B)}}` → the single-brace forms
    /// `parseTypinatorFillIn` already understands (`Name`, `Name=default`, `Name|A|*B`).
    private static func parseTypinatorDoubleBracedField(
        chars: [Character],
        openIndex: Int,
        utf16Offsets: [Int]
    ) -> (node: PlaceholderNode, nextIndex: Int)? {
        var close = openIndex + 3
        var nestedBraceDepth = 0
        while close + 1 < chars.count {
            let c = chars[close]
            if c == "\n" || c == "\r" { return nil }
            if c == "{" {
                nestedBraceDepth += 1
                close += 1
                continue
            }
            if c == "}" {
                if nestedBraceDepth > 0 {
                    nestedBraceDepth -= 1
                    close += 1
                    continue
                }
                if chars[close + 1] == "}" { break }
            }
            close += 1
        }
        guard close + 1 < chars.count, nestedBraceDepth == 0 else { return nil }
        let body = String(chars[(openIndex + 3)..<close]).trimmingCharacters(in: .whitespaces)
        let rawToken = String(chars[openIndex...(close + 1)])
        let span = SourceSpan(start: utf16Offsets[openIndex], end: utf16Offsets[close + 2])

        var translated = body
        if body.hasSuffix(">"), let open = body.firstIndex(of: "<") {
            let name = body[..<open].trimmingCharacters(in: .whitespaces)
            let defaultValue = body[body.index(after: open)..<body.index(before: body.endIndex)]
            translated = name.isEmpty ? String(defaultValue) : "\(name)=\(defaultValue)"
        } else if body.hasSuffix(")"), let open = body.firstIndex(of: "("), open != body.startIndex {
            let name = body[..<open].trimmingCharacters(in: .whitespaces)
            let options = body[body.index(after: open)..<body.index(before: body.endIndex)]
            translated = "\(name)|\(options)"
        }
        return (parseTypinatorFillIn(body: translated, rawToken: rawToken, span: span), close + 2)
    }

    private static func parseTypinatorFillIn(
        body: String,
        rawToken: String,
        span: SourceSpan,
        dialect: PlaceholderDialect = .typinator
    ) -> PlaceholderNode {
        if body.isEmpty {
            let replacement = FillInBuilder.fillText(name: "Input", defaultValue: "")
            return PlaceholderNode(
                rawToken: rawToken,
                span: span,
                kind: .textArgument(name: "Input", defaultValue: nil),
                replacement: replacement,
                confidence: .exact
            )
        }

        // Unnamed popup syntax: `{?(Option A|Option B|*Option C)}`
        if body.hasPrefix("("), body.hasSuffix(")"), body.count >= 2 {
            let inner = String(body.dropFirst().dropLast())
            let parsed = parseTypinatorPopupOptions(inner.components(separatedBy: "|"))
            if !parsed.options.isEmpty {
                let replacement = FillInBuilder.fillPopup(
                    name: "Choice",
                    options: parsed.options,
                    defaultValue: parsed.defaultValue ?? ""
                )
                return PlaceholderNode(
                    rawToken: rawToken,
                    span: span,
                    kind: .popupArgument(name: "Choice", options: parsed.options, defaultValue: parsed.defaultValue),
                    replacement: replacement,
                    confidence: .exact
                )
            }
        }

        // Named popup syntax: `{?Name|Opt1|Opt2}`, `{?Name|Opt1|*Opt2}`, `{?Name=Opt2|Opt1|Opt2}`
        if body.contains("|") {
            let parts = body.components(separatedBy: "|")
            let header = (parts.first ?? "").trimmingCharacters(in: .whitespaces)
            let rawOptions = Array(parts.dropFirst())
            var name = header
            var headerDefault: String?
            if let eqIndex = header.firstIndex(of: "=") {
                name = String(header[..<eqIndex]).trimmingCharacters(in: .whitespaces)
                let rhs = String(header[header.index(after: eqIndex)...]).trimmingCharacters(in: .whitespaces)
                if !rhs.isEmpty {
                    headerDefault = rhs
                }
            }
            let resolvedName = name.isEmpty ? "Choice" : name
            let parsed = parseTypinatorPopupOptions(rawOptions)
            if !parsed.options.isEmpty {
                let resolvedDefault = parsed.defaultValue ?? headerDefault
                let replacement = FillInBuilder.fillPopup(
                    name: resolvedName,
                    options: parsed.options,
                    defaultValue: resolvedDefault ?? ""
                )
                return PlaceholderNode(
                    rawToken: rawToken,
                    span: span,
                    kind: .popupArgument(name: resolvedName, options: parsed.options, defaultValue: resolvedDefault),
                    replacement: replacement,
                    confidence: .exact
                )
            }
            return unsupportedNode(keyword: "fillin", rawToken: rawToken, span: span)
        }

        // Interactive date fill-in syntax: `{?date}`, `{?date:iso}`, `{?Due:date:us=+7d}`,
        // `{?Due<date:+7d>}`, `{{?Due<date:+7d>}}`.
        if let dateNode = parseTypinatorDateFillIn(body: body, rawToken: rawToken, span: span) {
            return dateNode
        }

        // Text fill-in: `{?Name}` or `{?Name=Default}`
        if let eqIndex = body.firstIndex(of: "=") {
            let rawName = String(body[..<eqIndex]).trimmingCharacters(in: .whitespaces)
            let rawDefault = String(body[body.index(after: eqIndex)...]).trimmingCharacters(in: .whitespaces)
            let resolvedName = rawName.isEmpty ? "Input" : rawName
            let defaultValue: String?
            if rawDefault.isEmpty {
                defaultValue = nil
            } else if rawDefault.contains("{"), !rawDefault.contains("{?") {
                defaultValue = adapt(rawDefault, dialect: dialect).text
            } else {
                defaultValue = rawDefault
            }
            let replacement = FillInBuilder.fillText(name: resolvedName, defaultValue: defaultValue ?? "")
            return PlaceholderNode(
                rawToken: rawToken,
                span: span,
                kind: .textArgument(name: resolvedName, defaultValue: defaultValue),
                replacement: replacement,
                confidence: .exact
            )
        }

        let replacement = FillInBuilder.fillText(name: body, defaultValue: "")
        return PlaceholderNode(
            rawToken: rawToken,
            span: span,
            kind: .textArgument(name: body, defaultValue: nil),
            replacement: replacement,
            confidence: .exact
        )
    }

    private static func parseTypinatorDateFillIn(
        body: String,
        rawToken: String,
        span: SourceSpan
    ) -> PlaceholderNode? {
        let trimmed = body.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return nil }

        // Form 1: `{?date}`, `{?date:FORMAT}`, `{?date=+7d}`, `{?date:FORMAT=+7d}`
        if let spec = stripTypinatorDateKeyword(from: trimmed) {
            let (format, defaultValue) = parseTypinatorDateFillSpec(spec)
            return makeDateArgumentNode(
                name: "Date",
                format: format,
                defaultValue: defaultValue,
                rawToken: rawToken,
                span: span
            )
        }

        // Single-brace `{?Name<date:FORMAT:+7d>}`; the double-brace form reaches Form 3 instead.
        if trimmed.hasSuffix(">"), let open = trimmed.firstIndex(of: "<"), open != trimmed.startIndex {
            let rawName = String(trimmed[..<open]).trimmingCharacters(in: .whitespaces)
            let inner = String(trimmed[trimmed.index(after: open)...].dropLast()).trimmingCharacters(in: .whitespaces)
            if !rawName.isEmpty, let spec = stripTypinatorDateKeyword(from: inner) {
                let (format, defaultValue) = parseTypinatorDateFillSpec(spec)
                return makeDateArgumentNode(
                    name: rawName,
                    format: format,
                    defaultValue: defaultValue,
                    rawToken: rawToken,
                    span: span
                )
            }
        }

        // Form 2: `{?Name:date}`, `{?Name:date:FORMAT}`, `{?Name:date=+7d}`, `{?Name:date:FORMAT=+7d}`
        if let colonIndex = trimmed.firstIndex(of: ":") {
            let rawName = String(trimmed[..<colonIndex]).trimmingCharacters(in: .whitespaces)
            let afterColon = String(trimmed[trimmed.index(after: colonIndex)...]).trimmingCharacters(in: .whitespaces)
            if !rawName.isEmpty, !rawName.contains("="),
               let spec = stripTypinatorDateKeyword(from: afterColon) {
                let (format, defaultValue) = parseTypinatorDateFillSpec(spec)
                return makeDateArgumentNode(
                    name: rawName,
                    format: format,
                    defaultValue: defaultValue,
                    rawToken: rawToken,
                    span: span
                )
            }
        }

        // Form 3: `{?Name=date...}` (including `{{?Name<date:...>}}`). `{?Name={shortdate}}` stays a
        // text field whose default is a date, so the person can still type anything into it.
        if let eqIndex = trimmed.firstIndex(of: "=") {
            let rawName = String(trimmed[..<eqIndex]).trimmingCharacters(in: .whitespaces)
            let rawDefault = String(trimmed[trimmed.index(after: eqIndex)...]).trimmingCharacters(in: .whitespaces)
            let resolvedName = rawName.isEmpty ? "Date" : rawName

            if let spec = stripTypinatorDateKeyword(from: rawDefault) {
                let (format, defaultValue) = parseTypinatorDateFillSpec(spec)
                return makeDateArgumentNode(
                    name: resolvedName,
                    format: format,
                    defaultValue: defaultValue,
                    rawToken: rawToken,
                    span: span
                )
            }
        }

        return nil
    }

    private static func stripTypinatorDateKeyword(from text: String) -> String? {
        let lower = text.lowercased()
        guard lower.hasPrefix("date") else { return nil }
        let remainder = String(text.dropFirst(4))
        guard remainder.isEmpty || remainder.hasPrefix(":") || remainder.hasPrefix("=") else {
            return nil
        }
        return remainder
    }

    private static func parseTypinatorDateFillSpec(_ spec: String) -> (format: String, defaultValue: String?) {
        let trimmed = spec.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else {
            return (DateFormatLibrary.defaultFillDateFormat, nil)
        }

        var working = trimmed
        if working.hasPrefix(":") {
            working = String(working.dropFirst()).trimmingCharacters(in: .whitespaces)
        }

        if working.hasPrefix("=") {
            let rhs = String(working.dropFirst()).trimmingCharacters(in: .whitespaces)
            let normalized = normalizeDateOffset(rhs) ?? (rhs.isEmpty ? nil : rhs)
            return (DateFormatLibrary.defaultFillDateFormat, normalized)
        }

        if let eqIndex = working.firstIndex(of: "=") {
            let rawFormat = String(working[..<eqIndex]).trimmingCharacters(in: .whitespaces)
            let rawDefault = String(working[working.index(after: eqIndex)...]).trimmingCharacters(in: .whitespaces)
            let format = rawFormat.isEmpty ? DateFormatLibrary.defaultFillDateFormat : rawFormat
            let normalized = normalizeDateOffset(rawDefault) ?? (rawDefault.isEmpty ? nil : rawDefault)
            return (format, normalized)
        }

        // Handle `{?date:+7d}` where the single modifier after `:` is an offset rather than a format.
        if let offset = normalizeDateOffset(working) {
            return (DateFormatLibrary.defaultFillDateFormat, offset)
        }

        // Handle `{?date:iso:+7d}` where a trailing `:offset` follows the format.
        if let lastColon = working.lastIndex(of: ":") {
            let tail = String(working[working.index(after: lastColon)...]).trimmingCharacters(in: .whitespaces)
            if let offset = normalizeDateOffset(tail) {
                let rawFormat = String(working[..<lastColon]).trimmingCharacters(in: .whitespaces)
                let format = rawFormat.isEmpty ? DateFormatLibrary.defaultFillDateFormat : rawFormat
                return (format, offset)
            }
        }

        return (working.isEmpty ? DateFormatLibrary.defaultFillDateFormat : working, nil)
    }

    private static func makeDateArgumentNode(
        name: String,
        format: String,
        defaultValue: String?,
        rawToken: String,
        span: SourceSpan
    ) -> PlaceholderNode {
        let resolvedFormat = format.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? DateFormatLibrary.defaultFillDateFormat
            : format.trimmingCharacters(in: .whitespacesAndNewlines)
        let replacement = FillInBuilder.fillDate(
            name: name,
            format: resolvedFormat,
            defaultValue: defaultValue ?? ""
        )
        return PlaceholderNode(
            rawToken: rawToken,
            span: span,
            kind: .dateArgument(name: name, format: resolvedFormat, defaultValue: defaultValue),
            replacement: replacement,
            confidence: .exact
        )
    }

    private static func parseTypinatorPopupOptions(_ rawOptions: [String]) -> (options: [String], defaultValue: String?) {
        var options: [String] = []
        var defaultValue: String?
        for raw in rawOptions {
            var option = raw.trimmingCharacters(in: .whitespaces)
            guard !option.isEmpty else { continue }
            if option.hasPrefix("*") {
                option = String(option.dropFirst()).trimmingCharacters(in: .whitespaces)
                if !option.isEmpty && defaultValue == nil {
                    defaultValue = option
                }
            }
            if !option.isEmpty {
                options.append(option)
            }
        }
        return (options, defaultValue)
    }

    private static func parseTypinatorNamedTemporal(
        trimmed: String,
        rawToken: String,
        span: SourceSpan,
        interactiveTypinatorDateTokens: Bool = false
    ) -> PlaceholderNode? {
        let presets: [(keyword: String, kind: TemporalKind, format: String)] = [
            ("shortdate", .date, "short"),
            ("ddate", .date, "short"),
            ("longdate", .date, "long"),
            ("shorttime", .time, "short"),
            ("longtime", .time, "long")
        ]
        for entry in presets {
            guard let remainder = stripLeadingKeyword(entry.keyword, from: trimmed) else { continue }
            let trimmedRemainder = remainder.trimmingCharacters(in: .whitespaces)
            var normalizedOffset: String?
            if !trimmedRemainder.isEmpty {
                guard let parsed = normalizeDateOffset(trimmedRemainder) else {
                    return unsupportedNode(keyword: entry.keyword, rawToken: rawToken, span: span)
                }
                normalizedOffset = parsed
            }
            if entry.keyword == "ddate", interactiveTypinatorDateTokens {
                return makeDateArgumentNode(
                    name: "Date",
                    format: entry.format,
                    defaultValue: normalizedOffset,
                    rawToken: rawToken,
                    span: span
                )
            }
            return buildTemporalNode(
                kind: entry.kind,
                format: entry.format,
                offset: normalizedOffset,
                timezone: nil,
                rawToken: rawToken,
                span: span
            )
        }
        return nil
    }

    private static func parseTypinatorDateToken(
        trimmed: String,
        rawToken: String,
        span: SourceSpan
    ) -> PlaceholderNode? {
        // Extract leading ASCII letters (case-sensitive for Typinator tokens like `MM` vs `mm`, `DD`, `YYYY`).
        var token = ""
        var index = trimmed.startIndex
        while index < trimmed.endIndex {
            let scalar = trimmed[index].unicodeScalars.first
            if let value = scalar?.value,
               (value >= 65 && value <= 90) || (value >= 97 && value <= 122),
               trimmed[index].unicodeScalars.count == 1 {
                token.append(trimmed[index])
                index = trimmed.index(after: index)
            } else {
                break
            }
        }
        guard !token.isEmpty else { return nil }

        let mapping: (preset: String, defaultUnit: Character?, component: String)?
        switch token {
        case "YYYY": mapping = ("year", "y", "year")
        case "YY": mapping = ("yy", "y", "year")
        case "MM": mapping = ("MM", "M", "month")
        case "M": mapping = ("M", "M", "month")
        case "Month": mapping = ("MMMM", "M", "month")
        case "Mon": mapping = ("MMM", "M", "month")
        case "DD": mapping = ("day", "d", "day")
        case "D": mapping = ("d", "d", "day")
        case "Weekday": mapping = ("weekday", "d", "weekday")
        case "Wday": mapping = ("EEE", "d", "weekday")
        case "HH": mapping = ("HH", "h", "hour")
        case "H": mapping = ("H", "h", "hour")
        case "hh": mapping = ("hh", "h", "hour")
        case "h": mapping = ("h", "h", "hour")
        case "mm": mapping = ("mm", "m", "minute")
        case "m": mapping = ("m", "m", "minute")
        case "ss": mapping = ("ss", "s", "second")
        case "s": mapping = ("s", "s", "second")
        case "AM", "PM", "am", "pm": mapping = ("a", nil, "ampm")
        default: mapping = nil
        }

        guard let resolved = mapping else { return nil }

        let remainder = String(trimmed[index...]).trimmingCharacters(in: .whitespaces)
        if remainder.isEmpty {
            return PlaceholderNode(
                rawToken: rawToken,
                span: span,
                kind: .dateComponent(resolved.component),
                replacement: "{{date:\(resolved.preset)}}",
                confidence: .exact
            )
        }

        // Only allow `+` or `-` offset suffix on Typinator date tokens.
        guard remainder.hasPrefix("+") || remainder.hasPrefix("-") else {
            return nil
        }

        var normalizedOffset: String?
        if let parsed = normalizeDateOffset(remainder) {
            normalizedOffset = parsed
        } else if let defaultUnit = resolved.defaultUnit {
            let sign = remainder.first ?? "+"
            let digits = String(remainder.dropFirst()).trimmingCharacters(in: .whitespaces)
            if !digits.isEmpty, digits.count <= 6, digits.allSatisfy({ $0.isNumber && $0.isASCII }) {
                let candidate = "\(sign)\(digits)\(defaultUnit)"
                if DateOffset.parse(candidate) != nil {
                    normalizedOffset = candidate
                }
            }
        }

        guard let offset = normalizedOffset else {
            return unsupportedNode(keyword: resolved.component, rawToken: rawToken, span: span)
        }

        return PlaceholderNode(
            rawToken: rawToken,
            span: span,
            kind: .dateComponent(resolved.component),
            replacement: "{{date:\(resolved.preset):\(offset)}}",
            confidence: .exact
        )
    }

    private static func stripLeadingKeyword(_ target: String, from text: String) -> String? {
        var keyword = ""
        var index = text.startIndex
        while index < text.endIndex {
            let scalar = text[index].unicodeScalars.first
            if let value = scalar?.value,
               (value >= 65 && value <= 90) || (value >= 97 && value <= 122),
               text[index].unicodeScalars.count == 1 {
                keyword.append(text[index])
                index = text.index(after: index)
            } else {
                break
            }
        }
        guard keyword.lowercased() == target else { return nil }
        if index == text.endIndex {
            return ""
        }
        let delimiter = text[index]
        guard delimiter == " " || delimiter == ":" || delimiter == "+" || delimiter == "-"
            || delimiter == "=" || delimiter == "|" else {
            return nil
        }
        return String(text[index...])
    }

    private static func matchLeadingKeyword(in candidates: Set<String>, from text: String) -> String? {
        var keyword = ""
        var index = text.startIndex
        while index < text.endIndex {
            let scalar = text[index].unicodeScalars.first
            if let value = scalar?.value,
               (value >= 65 && value <= 90) || (value >= 97 && value <= 122),
               text[index].unicodeScalars.count == 1 {
                keyword.append(text[index])
                index = text.index(after: index)
            } else {
                break
            }
        }
        let lower = keyword.lowercased()
        guard !lower.isEmpty, candidates.contains(lower) else { return nil }
        if index == text.endIndex {
            return lower
        }
        let delimiter = text[index]
        guard delimiter == " " || delimiter == ":" || delimiter == "+" || delimiter == "-"
            || delimiter == "=" || delimiter == "|" else {
            return nil
        }
        return lower
    }

    // MARK: - Clipboard

    private static func parseClipboard(
        remainder: String,
        rawToken: String,
        span: SourceSpan,
        dialect: PlaceholderDialect
    ) -> PlaceholderNode {
        let trimmed = remainder.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty {
            return PlaceholderNode(
                rawToken: rawToken,
                span: span,
                kind: .clipboard(modifier: nil),
                replacement: "{{clipboard}}",
                confidence: .exact
            )
        }

        // Alfred `:modifier` or `:index` syntax (e.g. `{clipboard:uppercase}`, `{clipboard:0}`, `{clipboard:1}`)
        if trimmed.hasPrefix(":") {
            let spec = String(trimmed.dropFirst()).trimmingCharacters(in: .whitespaces).lowercased()
            if spec == "0" {
                return PlaceholderNode(
                    rawToken: rawToken,
                    span: span,
                    kind: .clipboard(modifier: nil),
                    replacement: "{{clipboard}}",
                    confidence: .exact
                )
            }
            if let modifier = clipboardModifier(named: spec) {
                return PlaceholderNode(
                    rawToken: rawToken,
                    span: span,
                    kind: .clipboard(modifier: modifier),
                    replacement: clipboardReplacement(for: modifier),
                    confidence: .exact
                )
            }
            return unsupportedNode(keyword: "clipboard", rawToken: rawToken, span: span)
        }

        // Raycast pipe modifiers (`{clipboard | uppercase}`) and optional attributes (`offset=0`)
        let (attrPart, pipeModifiers) = splitPipeModifiers(trimmed)
        let attrs = parseAttributes(attrPart)

        if let offsetValue = attrs["offset"] {
            let normalizedOffset = offsetValue.trimmingCharacters(in: .whitespaces)
            guard normalizedOffset == "0" else {
                return unsupportedNode(keyword: "clipboard", rawToken: rawToken, span: span)
            }
        } else if !attrPart.isEmpty && attrs.isEmpty {
            return unsupportedNode(keyword: "clipboard", rawToken: rawToken, span: span)
        }

        // Reject unsupported Raycast attributes (e.g. anything other than offset=0)
        for key in attrs.keys where key != "offset" {
            return unsupportedNode(keyword: "clipboard", rawToken: rawToken, span: span)
        }

        if pipeModifiers.isEmpty {
            return PlaceholderNode(
                rawToken: rawToken,
                span: span,
                kind: .clipboard(modifier: nil),
                replacement: "{{clipboard}}",
                confidence: .exact
            )
        }

        // Support single and chained recognized modifiers (any unrecognized modifier stays unsupported)
        if let modifiers = resolveModifiers(pipeModifiers) {
            return PlaceholderNode(
                rawToken: rawToken,
                span: span,
                kind: .clipboard(modifier: modifiers.last),
                replacement: clipboardReplacement(for: modifiers),
                confidence: .exact
            )
        }

        // Handle dialect-specific fallback cleanly
        _ = dialect
        return unsupportedNode(keyword: "clipboard", rawToken: rawToken, span: span)
    }

    private static func clipboardModifier(named raw: String) -> ClipboardModifier? {
        switch raw.trimmingCharacters(in: .whitespaces).lowercased() {
        case "upper", "uppercase", "uc":
            return .uppercase
        case "lower", "lowercase", "lc":
            return .lowercase
        case "title", "titlecase", "capitalize", "capitals":
            return .titlecase
        case "sentence", "sentencecase":
            return .sentencecase
        case "camel", "camelcase":
            return .camelcase
        case "snake", "snakecase", "snake_case":
            return .snakecase
        case "kebab", "kebabcase", "kebab-case":
            return .kebabcase
        case "pascal", "pascalcase":
            return .pascalcase
        case "trim":
            return .trim
        case "percent-encoded", "percent-encode", "percentencoded", "percentencode",
             "urlencode", "url-encode", "url-encoded":
            return .percentEncoded
        case "json-encoded", "json-encode", "jsonencoded", "jsonencode", "json":
            return .jsonEncoded
        case "raw":
            return .raw
        default:
            return nil
        }
    }

    private static func resolveModifiers(_ rawModifiers: [String]) -> [ClipboardModifier]? {
        guard !rawModifiers.isEmpty else { return nil }
        var resolved: [ClipboardModifier] = []
        resolved.reserveCapacity(rawModifiers.count)
        for raw in rawModifiers {
            guard let modifier = clipboardModifier(named: raw) else { return nil }
            resolved.append(modifier)
        }
        return resolved
    }

    private static func textTransform(for modifier: ClipboardModifier) -> TextCaseTransform? {
        switch modifier {
        case .uppercase: return .upper
        case .lowercase: return .lower
        case .titlecase: return .title
        case .sentencecase: return .sentence
        case .camelcase: return .camel
        case .snakecase: return .snake
        case .kebabcase: return .kebab
        case .pascalcase: return .pascal
        case .trim: return .trim
        case .percentEncoded: return .percentEncoded
        case .jsonEncoded: return .jsonEncoded
        case .raw: return nil
        }
    }

    private static func clipboardReplacement(for modifier: ClipboardModifier) -> String {
        clipboardReplacement(for: [modifier])
    }

    private static func clipboardReplacement(for modifiers: [ClipboardModifier]) -> String {
        let transforms = modifiers.compactMap(textTransform(for:))
        guard !transforms.isEmpty else { return "{{clipboard}}" }
        let spec = transforms.map(\.rawValue).joined(separator: " | ")
        return "{{\(spec):{{clipboard}}}}"
    }

    // MARK: - Selection

    private static func parseSelection(
        remainder: String,
        rawToken: String,
        span: SourceSpan,
        dialect: PlaceholderDialect
    ) -> PlaceholderNode {
        let trimmed = remainder.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty {
            return PlaceholderNode(
                rawToken: rawToken,
                span: span,
                kind: .selection(modifier: nil),
                replacement: "{{selection}}",
                confidence: .exact
            )
        }

        // Colon modifier syntax (e.g. `{selection:uppercase}`, `{selection:raw}`)
        if trimmed.hasPrefix(":") {
            let spec = String(trimmed.dropFirst()).trimmingCharacters(in: .whitespaces).lowercased()
            if let modifier = clipboardModifier(named: spec) {
                return PlaceholderNode(
                    rawToken: rawToken,
                    span: span,
                    kind: .selection(modifier: modifier),
                    replacement: selectionReplacement(for: modifier),
                    confidence: .exact
                )
            }
            return unsupportedNode(keyword: "selection", rawToken: rawToken, span: span)
        }

        // Raycast pipe modifiers (`{selection | uppercase}`, `{selection | trim | percent-encoded}`);
        // reject unknown attributes or any unrecognized modifier in the chain.
        let (attrPart, pipeModifiers) = splitPipeModifiers(trimmed)
        guard attrPart.isEmpty else {
            return unsupportedNode(keyword: "selection", rawToken: rawToken, span: span)
        }

        if pipeModifiers.isEmpty {
            return PlaceholderNode(
                rawToken: rawToken,
                span: span,
                kind: .selection(modifier: nil),
                replacement: "{{selection}}",
                confidence: .exact
            )
        }

        if let modifiers = resolveModifiers(pipeModifiers) {
            return PlaceholderNode(
                rawToken: rawToken,
                span: span,
                kind: .selection(modifier: modifiers.last),
                replacement: selectionReplacement(for: modifiers),
                confidence: .exact
            )
        }

        _ = dialect
        return unsupportedNode(keyword: "selection", rawToken: rawToken, span: span)
    }

    private static func selectionReplacement(for modifier: ClipboardModifier) -> String {
        selectionReplacement(for: [modifier])
    }

    private static func selectionReplacement(for modifiers: [ClipboardModifier]) -> String {
        let transforms = modifiers.compactMap(textTransform(for:))
        guard !transforms.isEmpty else { return "{{selection}}" }
        let spec = transforms.map(\.rawValue).joined(separator: " | ")
        return "{{\(spec):{{selection}}}}"
    }

    // MARK: - Date / Time / Datetime / Relative Offsets

    private enum TemporalKind {
        case date
        case time
        case datetime
        case isodate
    }

    private static func parseTemporal(
        kind: TemporalKind,
        remainder: String,
        rawToken: String,
        span: SourceSpan,
        dialect: PlaceholderDialect
    ) -> PlaceholderNode {
        let trimmed = remainder.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty {
            return buildTemporalNode(
                kind: kind,
                format: nil,
                offset: nil,
                timezone: nil,
                rawToken: rawToken,
                span: span
            )
        }

        let (bodyPart, pipeModifiers) = splitPipeModifiers(trimmed)
        if !pipeModifiers.isEmpty {
            return unsupportedNode(keyword: temporalKeyword(kind), rawToken: rawToken, span: span)
        }

        // Check for Raycast-style key="value" attributes (e.g. `format="yyyy-MM-dd" offset="+1d"`)
        let attrs = parseAttributes(bodyPart)
        if !attrs.isEmpty {
            let allowedKeys: Set<String> = ["format", "offset", "timezone"]
            guard attrs.keys.allSatisfy({ allowedKeys.contains($0) }) else {
                return unsupportedNode(keyword: temporalKeyword(kind), rawToken: rawToken, span: span)
            }
            let formatSpec = attrs["format"]?.trimmingCharacters(in: .whitespaces)
            var normalizedOffset: String?
            if let rawOffset = attrs["offset"] {
                guard let parsed = normalizeDateOffset(rawOffset) else {
                    return unsupportedNode(keyword: temporalKeyword(kind), rawToken: rawToken, span: span)
                }
                normalizedOffset = parsed
            }
            // An unresolvable or unsafe timezone is dropped, never interpolated into the macro,
            // and the node is marked approximate (it will expand in the local zone).
            let timezone = attrs["timezone"].flatMap(DateFormatLibrary.importableTimeZoneModifier)
            let hasInvalidTimezone = attrs["timezone"] != nil && timezone == nil
            return buildTemporalNode(
                kind: kind,
                format: formatSpec?.isEmpty == true ? nil : formatSpec,
                offset: normalizedOffset,
                timezone: timezone,
                hasInvalidTimezone: hasInvalidTimezone,
                rawToken: rawToken,
                span: span
            )
        }

        // Alfred & Raycast shorthand syntax:
        // `{date:short}`, `{date:yyyy-MM-dd}`, `{date +1d}`, `{date +1d:short}`, `{date +1y -3M:yyyy-MM-dd}`
        let colonSplit = splitOffsetAndFormat(bodyPart)
        let offsetPart = colonSplit.offsetPart.trimmingCharacters(in: .whitespaces)
        let formatPart = colonSplit.formatPart?.trimmingCharacters(in: .whitespaces)

        var normalizedOffset: String?
        if !offsetPart.isEmpty {
            guard let parsed = normalizeDateOffset(offsetPart) else {
                return unsupportedNode(keyword: temporalKeyword(kind), rawToken: rawToken, span: span)
            }
            normalizedOffset = parsed
        }

        _ = dialect
        return buildTemporalNode(
            kind: kind,
            format: formatPart?.isEmpty == true ? nil : formatPart,
            offset: normalizedOffset,
            timezone: nil,
            rawToken: rawToken,
            span: span
        )
    }

    private static func temporalKeyword(_ kind: TemporalKind) -> String {
        switch kind {
        case .date: return "date"
        case .time: return "time"
        case .datetime: return "datetime"
        case .isodate: return "isodate"
        }
    }

    /// Splits a shorthand temporal body like `+1d:yyyy-MM-dd` or `:HH:mm` into offset and format parts.
    /// Notice that formats like `HH:mm` contain colons, so we split on the FIRST colon.
    private static func splitOffsetAndFormat(_ body: String) -> (offsetPart: String, formatPart: String?) {
        if let firstColon = body.firstIndex(of: ":") {
            let before = String(body[..<firstColon])
            let after = String(body[body.index(after: firstColon)...])
            return (before, after)
        }
        return (body, nil)
    }

    private static func buildTemporalNode(
        kind: TemporalKind,
        format: String?,
        offset: String?,
        timezone rawTimezone: String?,
        hasInvalidTimezone: Bool = false,
        rawToken: String,
        span: SourceSpan
    ) -> PlaceholderNode {
        // Validated again here so no caller can interpolate an unchecked value into the macro.
        let timezone = rawTimezone.flatMap(DateFormatLibrary.importableTimeZoneModifier)
        let droppedTimezone = hasInvalidTimezone || (rawTimezone != nil && timezone == nil)
        var confidence: TranslationConfidence = droppedTimezone ? .approximate : .exact

        let mappedFormat: String?
        switch kind {
        case .date:
            if let format {
                let lower = format.lowercased()
                switch lower {
                case "short", "medium", "long", "full", "iso", "us", "eu", "uslong":
                    mappedFormat = lower
                default:
                    mappedFormat = format
                }
            } else {
                mappedFormat = nil
            }

        case .time:
            if let format {
                switch format.lowercased() {
                case "short":
                    mappedFormat = "timeshort"
                case "medium":
                    mappedFormat = "time"
                case "long":
                    mappedFormat = "h:mm:ss a z"
                    confidence = .approximate
                case "full":
                    mappedFormat = "h:mm:ss a zzzz"
                    confidence = .approximate
                default:
                    mappedFormat = format
                }
            } else {
                mappedFormat = (offset != nil || timezone != nil) ? "time" : nil
            }

        case .datetime:
            if let format {
                switch format.lowercased() {
                case "medium":
                    mappedFormat = "datetime"
                case "short":
                    mappedFormat = "M/d/yy, h:mm a"
                    confidence = .approximate
                case "long":
                    mappedFormat = "MMMM d, yyyy 'at' h:mm:ss a"
                    confidence = .approximate
                case "full":
                    mappedFormat = "EEEE, MMMM d, yyyy 'at' h:mm:ss a z"
                    confidence = .approximate
                default:
                    mappedFormat = format
                }
            } else {
                mappedFormat = "datetime"
            }

        case .isodate:
            mappedFormat = format ?? "iso"
        }

        let replacement: String
        if kind == .time && mappedFormat == nil && offset == nil && timezone == nil {
            replacement = "{{time}}"
        } else {
            var specParts: [String] = []
            if let fmt = mappedFormat {
                specParts.append(fmt)
            }
            if let off = offset {
                specParts.append(off)
            }
            if let tz = timezone {
                specParts.append("tz=\(tz)")
            }
            if specParts.isEmpty {
                replacement = "{{date}}"
            } else {
                replacement = "{{date:\(specParts.joined(separator: ":"))}}"
            }
        }

        let nodeKind: PlaceholderNodeKind
        switch kind {
        case .date: nodeKind = .date(format: mappedFormat, offset: offset)
        case .time: nodeKind = .time(format: mappedFormat, offset: offset)
        case .datetime: nodeKind = .datetime(format: mappedFormat, offset: offset)
        case .isodate: nodeKind = .isodate(offset: offset)
        }

        return PlaceholderNode(
            rawToken: rawToken,
            span: span,
            kind: nodeKind,
            replacement: replacement,
            confidence: confidence
        )
    }

    /// Normalizes Alfred/Raycast relative date offsets (e.g. `+1d`, `-2w`, `+1y -3M`, `+2 days`, `-1 month`)
    /// into DevType's `DateOffset` format (`+1d`, `-2w`, `+1y-3M`, `+2d`, `-1M`).
    public static func normalizeDateOffset(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        // Fast path: already valid DevType DateOffset syntax.
        if DateOffset.parse(trimmed) != nil {
            return trimmed
        }

        var normalized = ""
        let chars = Array(trimmed)
        var index = 0

        while index < chars.count {
            while index < chars.count && chars[index].isWhitespace {
                index += 1
            }
            if index >= chars.count { break }

            let sign = chars[index]
            guard sign == "+" || sign == "-" else { return nil }
            index += 1

            while index < chars.count && chars[index].isWhitespace {
                index += 1
            }

            var digits = ""
            while index < chars.count, chars[index].isNumber, chars[index].isASCII {
                digits.append(chars[index])
                index += 1
            }
            guard !digits.isEmpty, digits.count <= 6 else { return nil }

            while index < chars.count && chars[index].isWhitespace {
                index += 1
            }

            var unitWord = ""
            while index < chars.count, chars[index].isLetter {
                unitWord.append(chars[index])
                index += 1
            }
            guard let unitChar = mapOffsetUnit(unitWord) else { return nil }
            normalized.append(sign)
            normalized.append(digits)
            normalized.append(unitChar)
        }

        guard !normalized.isEmpty, DateOffset.parse(normalized) != nil else {
            return nil
        }
        return normalized
    }

    private static func mapOffsetUnit(_ raw: String) -> Character? {
        // Exact single-character case-sensitive units first (`M` = month, `m` = minute)
        if raw.count == 1, let single = raw.first {
            switch single {
            case "y", "Y": return "y"
            case "M": return "M"
            case "w", "W": return "w"
            case "d", "D": return "d"
            case "h", "H": return "h"
            case "m": return "m"
            case "s", "S": return "s"
            default: return nil
            }
        }
        switch raw.lowercased() {
        case "year", "years", "yr", "yrs": return "y"
        case "month", "months", "mo", "mos": return "M"
        case "week", "weeks", "wk", "wks": return "w"
        case "day", "days": return "d"
        case "hour", "hours", "hr", "hrs": return "h"
        case "minute", "minutes", "min", "mins": return "m"
        case "second", "seconds", "sec", "secs": return "s"
        default: return nil
        }
    }

    // MARK: - Date Components

    private static func parseDateComponent(
        keyword: String,
        remainder: String,
        rawToken: String,
        span: SourceSpan,
        dialect: PlaceholderDialect
    ) -> PlaceholderNode {
        let trimmed = remainder.trimmingCharacters(in: .whitespaces)
        var normalizedOffset: String?
        if !trimmed.isEmpty {
            let attrs = parseAttributes(trimmed)
            if let rawOffset = attrs["offset"], attrs.count == 1 {
                guard let parsed = normalizeDateOffset(rawOffset) else {
                    return unsupportedNode(keyword: keyword, rawToken: rawToken, span: span)
                }
                normalizedOffset = parsed
            } else if let parsed = normalizeDateOffset(trimmed) {
                normalizedOffset = parsed
            } else {
                return unsupportedNode(keyword: keyword, rawToken: rawToken, span: span)
            }
        }

        let preset: String
        switch keyword {
        case "year": preset = "year"
        case "month": preset = "MM"
        case "day": preset = (dialect == .raycast) ? "weekday" : "day"
        case "weekday": preset = "weekday"
        case "hour": preset = "HH"
        case "minute": preset = "mm"
        case "second": preset = "ss"
        default:
            return unsupportedNode(keyword: keyword, rawToken: rawToken, span: span)
        }

        let replacement = normalizedOffset.map { "{{date:\(preset):\($0)}}" } ?? "{{date:\(preset)}}"
        return PlaceholderNode(
            rawToken: rawToken,
            span: span,
            kind: .dateComponent(keyword),
            replacement: replacement,
            confidence: .exact
        )
    }

    // MARK: - UUID & Random

    private static func parseUUID(
        remainder: String,
        rawToken: String,
        span: SourceSpan
    ) -> PlaceholderNode {
        let trimmed = remainder.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty {
            return PlaceholderNode(
                rawToken: rawToken,
                span: span,
                kind: .uuid(lowercase: false),
                replacement: "{{uuid}}",
                confidence: .exact
            )
        }

        let (attrPart, pipeModifiers) = splitPipeModifiers(trimmed)
        if attrPart.isEmpty && pipeModifiers.count == 1 {
            switch pipeModifiers[0].lowercased() {
            case "lowercase", "lower":
                return PlaceholderNode(
                    rawToken: rawToken,
                    span: span,
                    kind: .uuid(lowercase: true),
                    replacement: "{{uuid:lower}}",
                    confidence: .exact
                )
            case "uppercase", "upper":
                return PlaceholderNode(
                    rawToken: rawToken,
                    span: span,
                    kind: .uuid(lowercase: false),
                    replacement: "{{uuid}}",
                    confidence: .exact
                )
            default:
                return unsupportedNode(keyword: "uuid", rawToken: rawToken, span: span)
            }
        }
        return unsupportedNode(keyword: "uuid", rawToken: rawToken, span: span)
    }

    private static func parseRandom(
        remainder: String,
        rawToken: String,
        span: SourceSpan
    ) -> PlaceholderNode {
        let trimmed = remainder.trimmingCharacters(in: .whitespaces)
        guard trimmed.hasPrefix(":") else {
            return unsupportedNode(keyword: "random", rawToken: rawToken, span: span)
        }
        let spec = String(trimmed.dropFirst()).trimmingCharacters(in: .whitespaces)
        guard !spec.isEmpty else {
            return unsupportedNode(keyword: "random", rawToken: rawToken, span: span)
        }

        if spec.lowercased() == "uuid" {
            return PlaceholderNode(
                rawToken: rawToken,
                span: span,
                kind: .uuid(lowercase: false),
                replacement: "{{uuid}}",
                confidence: .exact
            )
        }

        // Alfred `{random:red, green, blue}` choice list -> `{{random:red|green|blue}}`
        if spec.contains(",") {
            let choices = spec.components(separatedBy: ",")
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
            if !choices.isEmpty {
                let joined = choices.joined(separator: "|")
                return PlaceholderNode(
                    rawToken: rawToken,
                    span: span,
                    kind: .randomChoice(choices),
                    replacement: "{{random:\(joined)}}",
                    confidence: .exact
                )
            }
        }

        return unsupportedNode(keyword: "random", rawToken: rawToken, span: span)
    }

    // MARK: - Nested Snippet Reference

    private static func parseSnippetReference(
        remainder: String,
        rawToken: String,
        span: SourceSpan,
        dialect: PlaceholderDialect
    ) -> PlaceholderNode {
        let trimmed = remainder.trimmingCharacters(in: .whitespaces)
        var target: String?

        if trimmed.hasPrefix(":") {
            let rawTarget = stripMatchingQuotes(String(trimmed.dropFirst()).trimmingCharacters(in: .whitespaces))
            if !rawTarget.isEmpty {
                target = rawTarget
            }
        } else {
            let attrs = parseAttributes(trimmed)
            if let name = attrs["name"]?.trimmingCharacters(in: .whitespaces), !name.isEmpty {
                target = name
            } else if dialect == .typinator || dialect == .aText, !trimmed.isEmpty {
                let rawTarget = stripMatchingQuotes(trimmed)
                if !rawTarget.isEmpty {
                    target = rawTarget
                }
            }
        }

        guard let trigger = target, !trigger.contains("{"), !trigger.contains("}") else {
            return unsupportedNode(keyword: "snippet", rawToken: rawToken, span: span)
        }

        return PlaceholderNode(
            rawToken: rawToken,
            span: span,
            kind: .snippet(trigger: trigger),
            replacement: "{{snippet:\(trigger)}}",
            confidence: .exact
        )
    }

    private static func stripMatchingQuotes(_ value: String) -> String {
        guard value.count >= 2,
              let first = value.first,
              let last = value.last,
              (first == "\"" && last == "\"") || (first == "'" && last == "'") else {
            return value
        }
        return String(value.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces)
    }

    // MARK: - Raycast Arguments (Text & Popup Fill-Ins)

    private static func parseArgument(
        remainder: String,
        rawToken: String,
        span: SourceSpan
    ) -> PlaceholderNode {
        let trimmed = remainder.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty {
            let replacement = FillInBuilder.fillText(name: "Argument", defaultValue: "")
            return PlaceholderNode(
                rawToken: rawToken,
                span: span,
                kind: .textArgument(name: "Argument", defaultValue: nil),
                replacement: replacement,
                confidence: .exact
            )
        }

        let (attrPart, pipeModifiers) = splitPipeModifiers(trimmed)
        let attrs = parseAttributes(attrPart)
        guard !attrs.isEmpty || attrPart.isEmpty else {
            return unsupportedNode(keyword: "argument", rawToken: rawToken, span: span)
        }

        let name = attrs["name"]?.trimmingCharacters(in: .whitespaces).nonEmptyOr("Argument") ?? "Argument"
        let defaultValue = attrs["default"]?.trimmingCharacters(in: .whitespaces)

        let baseReplacement: String
        let nodeKind: PlaceholderNodeKind

        if let rawOptions = attrs["options"] {
            let options = rawOptions.components(separatedBy: ",")
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
            guard !options.isEmpty else {
                return unsupportedNode(keyword: "argument", rawToken: rawToken, span: span)
            }
            baseReplacement = FillInBuilder.fillPopup(
                name: name,
                options: options,
                defaultValue: defaultValue ?? ""
            )
            nodeKind = .popupArgument(name: name, options: options, defaultValue: defaultValue)
        } else {
            baseReplacement = FillInBuilder.fillText(
                name: name,
                defaultValue: defaultValue ?? ""
            )
            nodeKind = .textArgument(name: name, defaultValue: defaultValue)
        }

        // Apply supported case pipe modifier if present, otherwise flag approximate/unsupported.
        if pipeModifiers.isEmpty {
            return PlaceholderNode(
                rawToken: rawToken,
                span: span,
                kind: nodeKind,
                replacement: baseReplacement,
                confidence: .exact
            )
        }

        if let modifiers = resolveModifiers(pipeModifiers) {
            let transforms = modifiers.compactMap(textTransform(for:))
            let wrapped: String
            if transforms.isEmpty {
                wrapped = baseReplacement
            } else {
                let spec = transforms.map(\.rawValue).joined(separator: " | ")
                wrapped = "%case:\(spec)%\(baseReplacement)%caseend%"
            }
            return PlaceholderNode(
                rawToken: rawToken,
                span: span,
                kind: nodeKind,
                replacement: wrapped,
                confidence: .exact
            )
        }

        // Unrecognized pipe modifier: fill-in works, transform is approximate.
        return PlaceholderNode(
            rawToken: rawToken,
            span: span,
            kind: nodeKind,
            replacement: baseReplacement,
            confidence: .approximate
        )
    }

    // MARK: - Attribute & Pipe Helpers

    /// Splits `body | mod1 | mod2` outside quotes.
    private static func splitPipeModifiers(_ text: String) -> (body: String, modifiers: [String]) {
        var segments: [String] = []
        var current = ""
        var activeQuote: Character?
        let chars = Array(text)
        var index = 0

        while index < chars.count {
            let c = chars[index]
            if let quote = activeQuote {
                if c == "\\" && index + 1 < chars.count {
                    current.append(c)
                    current.append(chars[index + 1])
                    index += 2
                    continue
                }
                if c == quote {
                    activeQuote = nil
                }
                current.append(c)
                index += 1
                continue
            }
            if c == "\"" || c == "'" {
                activeQuote = c
                current.append(c)
                index += 1
                continue
            }
            if c == "|" {
                segments.append(current.trimmingCharacters(in: .whitespaces))
                current = ""
                index += 1
                continue
            }
            current.append(c)
            index += 1
        }
        segments.append(current.trimmingCharacters(in: .whitespaces))

        let body = segments.first ?? ""
        let modifiers = Array(segments.dropFirst()).filter { !$0.isEmpty }
        return (body, modifiers)
    }

    /// Parses `key="value"` / `key='value'` / `key=value` pairs.
    private static func parseAttributes(_ text: String) -> [String: String] {
        var result: [String: String] = [:]
        let chars = Array(text)
        var index = 0

        while index < chars.count {
            while index < chars.count && chars[index].isWhitespace {
                index += 1
            }
            if index >= chars.count { break }

            var key = ""
            while index < chars.count, chars[index].isLetter || chars[index].isNumber || chars[index] == "_" || chars[index] == "-" {
                key.append(chars[index])
                index += 1
            }
            guard !key.isEmpty, index < chars.count, chars[index] == "=" else {
                return [:]
            }
            index += 1 // consume '='

            guard index < chars.count else { return [:] }
            var value = ""
            if chars[index] == "\"" || chars[index] == "'" {
                let quote = chars[index]
                index += 1
                var closed = false
                while index < chars.count {
                    let c = chars[index]
                    if c == "\\" && index + 1 < chars.count {
                        value.append(chars[index + 1])
                        index += 2
                        continue
                    }
                    if c == quote {
                        closed = true
                        index += 1
                        break
                    }
                    value.append(c)
                    index += 1
                }
                guard closed else { return [:] }
            } else {
                while index < chars.count && !chars[index].isWhitespace {
                    value.append(chars[index])
                    index += 1
                }
            }

            result[key.lowercased()] = value
        }

        return result
    }
}

private extension String {
    func nonEmptyOr(_ fallback: String) -> String {
        isEmpty ? fallback : self
    }
}
