import AppKit
import Foundation
import Markdown

/// Compiles macro-resolved Markdown snippet text into rich pasteboard representations
/// (`.html`, `.rtf`, `.string`) and styled `NSAttributedString` for live editor preview.
///
/// Parses normalized Markdown into a single `Markdown.Document` AST (`apple/swift-markdown` /
/// `cmark-gfm`) supporting CommonMark and GitHub Flavored Markdown (headings H1–H6, fenced and
/// indented code blocks, GFM pipe tables, nested ordered/unordered/task lists, thematic breaks,
/// blockquotes, strikethrough, inline formatting, autolinks, and document-wide reference links).
public enum MarkdownRichTextCompiler {

    /// Monotonic mapping from raw Markdown UTF-16 offsets (`0...sourceLength`) to rendered plain
    /// text UTF-16 offsets (`0...targetLength`), supporting O(1) projection and composition without
    /// inserting sentinel characters into the source text.
    public struct UTF16OffsetMap: Equatable, Sendable {
        /// `mapping[i]` is the target UTF-16 offset corresponding to source UTF-16 offset `i`.
        public let mapping: [Int]

        public init(mapping: [Int]) {
            self.mapping = mapping
        }

        public static func identity(length: Int) -> UTF16OffsetMap {
            UTF16OffsetMap(mapping: Array(0...max(0, length)))
        }

        public var sourceLength: Int {
            max(0, mapping.count - 1)
        }

        public func project(_ sourceUTF16Offset: Int) -> Int {
            guard !mapping.isEmpty else { return 0 }
            let clamped = min(max(sourceUTF16Offset, 0), mapping.count - 1)
            return mapping[clamped]
        }

        /// Composes `self` (A -> B) with `next` (B -> C) to yield (A -> C).
        public func composed(with next: UTF16OffsetMap) -> UTF16OffsetMap {
            UTF16OffsetMap(mapping: mapping.map { next.project($0) })
        }
    }

    public struct PreviewOutput {
        public let plainText: String
        public let attributedString: NSAttributedString
    }

    public struct CompiledOutput {
        public let html: Data
        public let rtf: Data
        public let plainText: String
        public let attributedString: NSAttributedString
        /// Structural raw-Markdown UTF-16 to rendered `plainText` UTF-16 offset map.
        public let offsetMap: UTF16OffsetMap

        public func projectCursorOffset(_ rawUTF16Offset: Int) -> Int {
            offsetMap.project(rawUTF16Offset)
        }

        public var pasteboardRepresentations: [(NSPasteboard.PasteboardType, Data)] {
            var reps: [(NSPasteboard.PasteboardType, Data)] = []
            if !html.isEmpty {
                reps.append((.html, html))
            }
            if !rtf.isEmpty {
                reps.append((.rtf, rtf))
            }
            reps.append((.string, Data(plainText.utf8)))
            return reps
        }

        public var richRepresentations: [(NSPasteboard.PasteboardType, Data)] {
            var reps: [(NSPasteboard.PasteboardType, Data)] = []
            if !html.isEmpty {
                reps.append((.html, html))
            }
            if !rtf.isEmpty {
                reps.append((.rtf, rtf))
            }
            return reps
        }
    }

    /// Markdown metacharacters escaped inside substituted macro values so fill-ins, clipboard
    /// contents, or generated values containing asterisks, brackets, pipes, or HTML openers
    /// cannot break surrounding template formatting or create accidental table columns.
    private static let escapableCharacters: Set<Character> = [
        "\\", "*", "_", "`", "[", "]", "(", ")", "~", "|", "<"
    ]

    /// Escapes Markdown metacharacters within `literalRanges` (UTF-16 ranges in `text`).
    /// Template-authored Markdown outside `literalRanges` is left untouched.
    public static func escapeMarkdownLiterals(in text: String, literalRanges: [NSRange]) -> String {
        escapeMarkdownLiteralsWithOffsetMap(in: text, literalRanges: literalRanges).escaped
    }

    private static func escapeMarkdownLiteralsWithOffsetMap(
        in text: String,
        literalRanges: [NSRange]
    ) -> (escaped: String, map: UTF16OffsetMap) {
        let totalLength = (text as NSString).length
        guard !text.isEmpty, !literalRanges.isEmpty else {
            return (text, .identity(length: totalLength))
        }
        let ns = text as NSString
        let allUnits = Array(text.utf16)
        let clamped = literalRanges
            .compactMap { range -> NSRange? in
                guard range.location >= 0, range.length > 0, range.location < totalLength else {
                    return nil
                }
                let safeLength = min(range.length, totalLength - range.location)
                return safeLength > 0 ? NSRange(location: range.location, length: safeLength) : nil
            }
            .sorted { $0.location < $1.location }

        guard !clamped.isEmpty else {
            return (text, .identity(length: totalLength))
        }

        // Merge overlapping/adjacent ranges so no character is escaped twice.
        var merged: [NSRange] = []
        for range in clamped {
            if let last = merged.last, range.location <= last.location + last.length {
                let end = max(last.location + last.length, range.location + range.length)
                merged[merged.count - 1] = NSRange(location: last.location, length: end - last.location)
            } else {
                merged.append(range)
            }
        }

        var output = ""
        output.reserveCapacity(text.count + merged.count * 4)
        var mapping = Array(repeating: 0, count: totalLength + 1)
        var outUTF16 = 0
        var cursor = 0
        for range in merged {
            if range.location > cursor {
                let unescapedLength = range.location - cursor
                for offset in 0..<unescapedLength {
                    mapping[cursor + offset] = outUTF16 + offset
                }
                output += ns.substring(with: NSRange(location: cursor, length: unescapedLength))
                outUTF16 += unescapedLength
            }
            let literalPiece = ns.substring(with: range)
            let chars = Array(literalPiece)
            var rawOffset = range.location
            for (index, ch) in chars.enumerated() {
                let chUTF16Len = ch.utf16.count
                let shouldEscape = escapableCharacters.contains(ch)
                    || startsAutolink(chars, at: index)
                    || isLineStartBlockPrefix(ch, atUTF16Offset: rawOffset, in: allUnits)
                if shouldEscape {
                    mapping[rawOffset] = outUTF16
                    output.append("\\")
                    outUTF16 += 1
                    for unitOffset in 1..<chUTF16Len {
                        mapping[rawOffset + unitOffset] = outUTF16 + unitOffset
                    }
                    output.append(ch)
                    outUTF16 += chUTF16Len
                } else {
                    for unitOffset in 0..<chUTF16Len {
                        mapping[rawOffset + unitOffset] = outUTF16 + unitOffset
                    }
                    output.append(ch)
                    outUTF16 += chUTF16Len
                }
                rawOffset += chUTF16Len
            }
            cursor = range.location + range.length
        }
        if cursor < totalLength {
            let tailLength = totalLength - cursor
            for offset in 0..<tailLength {
                mapping[cursor + offset] = outUTF16 + offset
            }
            output += ns.substring(with: NSRange(location: cursor, length: tailLength))
            outUTF16 += tailLength
        }
        mapping[totalLength] = outUTF16
        return (output, UTF16OffsetMap(mapping: mapping))
    }

    /// Escapes every Markdown metacharacter in `value`: the whole string is one literal range, so
    /// the escaping rule has a single owner (`escapeMarkdownLiteralsWithOffsetMap`).
    public static func escapeMarkdownString(_ value: String) -> String {
        let length = (value as NSString).length
        guard length > 0 else { return value }
        return escapeMarkdownLiteralsWithOffsetMap(
            in: value,
            literalRanges: [NSRange(location: 0, length: length)]
        ).escaped
    }

    /// Guards bare `scheme://…` and `www.…` sequences inside substituted macro values so autolink
    /// detectors cannot turn clipboard URLs into live links, while CommonMark unescapes `\:` and
    /// `\.` so literal text and authored link destinations like `[Open]({{clipboard}})` preserve
    /// their exact characters.
    private static func startsAutolink(_ chars: [Character], at index: Int) -> Bool {
        switch chars[index] {
        case ":":
            return index + 2 < chars.count && chars[index + 1] == "/" && chars[index + 2] == "/"
        case ".":
            guard index >= 3 else { return false }
            let prefix = String(chars[(index - 3)..<index]).lowercased()
            let boundary = index == 3 || !(chars[index - 4].isLetter || chars[index - 4].isNumber)
            return prefix == "www" && boundary
        default:
            return false
        }
    }

    /// Returns `true` when `ch` at `utf16Offset` in `allUnits` would trigger a Markdown block-level
    /// construct at the start of a line (ATX heading `#`, blockquote `>`, list/thematic-break
    /// `-`/`+`, setext heading `=`, or ordered-list marker `1.`).
    private static func isLineStartBlockPrefix(
        _ ch: Character,
        atUTF16Offset utf16Offset: Int,
        in allUnits: [UInt16]
    ) -> Bool {
        switch ch {
        case "#", ">", "-", "+", "=":
            var pos = utf16Offset
            while pos > 0, allUnits[pos - 1] == 0x0020 || allUnits[pos - 1] == 0x0009 {
                pos -= 1
            }
            return pos == 0 || allUnits[pos - 1] == 0x000A || allUnits[pos - 1] == 0x000D

        case ".":
            var pos = utf16Offset
            var digitCount = 0
            while pos > 0, allUnits[pos - 1] >= 0x0030, allUnits[pos - 1] <= 0x0039 {
                pos -= 1
                digitCount += 1
            }
            guard digitCount >= 1, digitCount <= 9 else { return false }
            while pos > 0, allUnits[pos - 1] == 0x0020 || allUnits[pos - 1] == 0x0009 {
                pos -= 1
            }
            return pos == 0 || allUnits[pos - 1] == 0x000A || allUnits[pos - 1] == 0x000D

        default:
            return false
        }
    }

    // MARK: - Compilation

    /// Compiles `markdown` to clean plain text only, skipping `NSAttributedString`, font
    /// conversion, HTML, and RTF serialization.
    public static func compilePlainText(
        _ markdown: String,
        literalRanges: [NSRange] = []
    ) -> String {
        let prepared = escapeMarkdownLiterals(in: markdown, literalRanges: literalRanges)
        let normalized = normalizeLineEndings(prepared)
        guard !normalized.isEmpty else { return "" }
        let document = Markdown.Document(
            parsing: normalized,
            options: [.disableSmartOpts, .disableSourcePosOpts]
        )
        var compiler = ASTCompiler(
            normalized: normalized,
            mode: .plainTextOnly,
            baseFont: nil,
            textColor: nil
        )
        compiler.visit(document)
        return compiler.finishPlainText()
    }

    /// Compiles `markdown` into clean plain text and styled `NSAttributedString` for live editor
    /// preview, skipping HTML and RTF serialization.
    public static func compilePreview(
        _ markdown: String,
        literalRanges: [NSRange] = [],
        baseFont: NSFont? = nil,
        textColor: NSColor? = nil
    ) -> PreviewOutput {
        let prepared = escapeMarkdownLiterals(in: markdown, literalRanges: literalRanges)
        let normalized = normalizeLineEndings(prepared)
        guard !normalized.isEmpty else {
            return PreviewOutput(plainText: "", attributedString: NSAttributedString())
        }
        let document = Markdown.Document(
            parsing: normalized,
            options: [.disableSmartOpts, .disableSourcePosOpts]
        )
        var compiler = ASTCompiler(
            normalized: normalized,
            mode: .preview,
            baseFont: baseFont,
            textColor: textColor
        )
        compiler.visit(document)
        let result = compiler.finish()
        return PreviewOutput(
            plainText: result.plainText,
            attributedString: result.attributed
        )
    }

    /// Computes the structural raw-to-plain UTF-16 offset map for `markdown` without mutating the
    /// source text or serializing RTF/HTML.
    public static func compileOffsetMap(
        _ markdown: String,
        literalRanges: [NSRange] = []
    ) -> UTF16OffsetMap {
        let (escaped, rawToEscaped) = escapeMarkdownLiteralsWithOffsetMap(in: markdown, literalRanges: literalRanges)
        let (normalized, escapedToNormalized) = normalizeLineEndingsWithOffsetMap(escaped)
        let rawToNormalized = rawToEscaped.composed(with: escapedToNormalized)
        guard !normalized.isEmpty else {
            return rawToNormalized.composed(with: .identity(length: 0))
        }
        let document = Markdown.Document(parsing: normalized, options: [.disableSmartOpts])
        var compiler = ASTCompiler(
            normalized: normalized,
            mode: .offsetMapOnly,
            baseFont: nil,
            textColor: nil
        )
        compiler.visit(document)
        let normToPlain = compiler.finishOffsetMap()
        return rawToNormalized.composed(with: normToPlain)
    }

    /// Compiles `markdown` into `.html`, `.rtf`, `.string`, and styled `NSAttributedString`.
    ///
    /// - Parameters:
    ///   - markdown: Macro-resolved Markdown source text.
    ///   - literalRanges: Optional UTF-16 ranges in `markdown` that came from substituted macro
    ///     values; Markdown metacharacters inside these ranges are escaped before parsing.
    ///   - baseFont: Base body font (defaults to system font 13pt for pasteboard export).
    ///   - textColor: Optional foreground color (defaults to `.textColor` for preview or nil for pasteboard).
    public static func compile(
        _ markdown: String,
        literalRanges: [NSRange] = [],
        baseFont: NSFont? = nil,
        textColor: NSColor? = nil
    ) -> CompiledOutput {
        let (escaped, rawToEscaped) = escapeMarkdownLiteralsWithOffsetMap(in: markdown, literalRanges: literalRanges)
        let (normalized, escapedToNormalized) = normalizeLineEndingsWithOffsetMap(escaped)
        let rawToNormalized = rawToEscaped.composed(with: escapedToNormalized)

        guard !normalized.isEmpty else {
            return CompiledOutput(
                html: Data(),
                rtf: Data(),
                plainText: "",
                attributedString: NSAttributedString(),
                offsetMap: rawToNormalized.composed(with: .identity(length: 0))
            )
        }

        let document = Markdown.Document(parsing: normalized, options: [.disableSmartOpts])
        var compiler = ASTCompiler(
            normalized: normalized,
            mode: .full,
            baseFont: baseFont,
            textColor: textColor
        )
        compiler.visit(document)
        let rendered = compiler.finish()

        let htmlData = Data(rendered.html.utf8)
        let fullRange = NSRange(location: 0, length: rendered.attributed.length)
        let rtfData = (try? rendered.attributed.data(
            from: fullRange,
            documentAttributes: [.documentType: NSAttributedString.DocumentType.rtf]
        )) ?? Data()

        let offsetMap = rawToNormalized.composed(
            with: rendered.normalizedToPlain ?? .identity(length: normalized.utf16.count)
        )

        return CompiledOutput(
            html: htmlData,
            rtf: rtfData,
            plainText: rendered.plainText,
            attributedString: rendered.attributed,
            offsetMap: offsetMap
        )
    }

    // MARK: - Line Ending Normalization

    private static func normalizeLineEndings(_ text: String) -> String {
        guard text.utf16.contains(0x000D) else { return text }
        return text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
    }

    private static func normalizeLineEndingsWithOffsetMap(
        _ text: String
    ) -> (normalized: String, map: UTF16OffsetMap) {
        let units = Array(text.utf16)
        guard !units.isEmpty else {
            return (text, .identity(length: 0))
        }
        var outUnits: [UInt16] = []
        outUnits.reserveCapacity(units.count)
        var mapping = Array(repeating: 0, count: units.count + 1)
        var i = 0
        while i < units.count {
            mapping[i] = outUnits.count
            if units[i] == 0x000D {
                if i + 1 < units.count, units[i + 1] == 0x000A {
                    outUnits.append(0x000A)
                    mapping[i + 1] = outUnits.count
                    i += 2
                } else {
                    outUnits.append(0x000A)
                    i += 1
                }
            } else {
                outUnits.append(units[i])
                i += 1
            }
        }
        mapping[units.count] = outUnits.count
        let normalized = String(decoding: outUnits, as: UTF16.self)
        return (normalized, UTF16OffsetMap(mapping: mapping))
    }

    // MARK: - SourceRange -> UTF-16 Index Table

    /// Precomputed table converting `swift-markdown` 1-based `(line, utf8Column)` source locations
    /// into 0-based UTF-16 code unit offsets in the normalized Markdown string.
    private struct SourceUTF16Index {
        let rawUnits: [UInt16]
        private let lineStartUTF16: [Int]
        private let lineUTF8ToUTF16: [[Int]]

        init(normalized: String) {
            self.rawUnits = Array(normalized.utf16)
            var starts: [Int] = [0]
            var tables: [[Int]] = []
            var currentTable: [Int] = [0]
            var lineUTF16 = 0
            var totalUTF16 = 0

            for scalar in normalized.unicodeScalars {
                let utf8Len = scalar.utf8.count
                let utf16Len = scalar.utf16.count
                if scalar == "\n" {
                    // End current line before '\n' and start the next line after '\n'.
                    currentTable.append(lineUTF16 + 1)
                    tables.append(currentTable)
                    totalUTF16 += 1
                    starts.append(totalUTF16)
                    currentTable = [0]
                    lineUTF16 = 0
                } else {
                    // Map intermediate UTF-8 continuation bytes to the scalar's start UTF-16 offset
                    // and the byte after the scalar to `lineUTF16 + utf16Len`.
                    if utf8Len > 1 {
                        for _ in 1..<utf8Len {
                            currentTable.append(lineUTF16)
                        }
                    }
                    lineUTF16 += utf16Len
                    totalUTF16 += utf16Len
                    currentTable.append(lineUTF16)
                }
            }
            tables.append(currentTable)
            self.lineStartUTF16 = starts
            self.lineUTF8ToUTF16 = tables
        }

        func utf16Offset(for location: SourceLocation) -> Int {
            guard !lineStartUTF16.isEmpty else { return 0 }
            let lineIdx = max(0, min(location.line - 1, lineStartUTF16.count - 1))
            let table = lineUTF8ToUTF16[lineIdx]
            let utf8Col = max(0, min(location.column - 1, table.count - 1))
            return min(rawUnits.count, lineStartUTF16[lineIdx] + table[utf8Col])
        }
    }

    // MARK: - Unified AST Compiler

    private enum CompileMode {
        case plainTextOnly
        case preview
        case offsetMapOnly
        case full

        var buildAttributed: Bool {
            self == .preview || self == .full
        }

        var buildHTML: Bool {
            self == .full
        }

        var buildOffsetMap: Bool {
            self == .offsetMapOnly || self == .full
        }
    }

    private struct RenderResult {
        let attributed: NSAttributedString
        let plainText: String
        let html: String
        let normalizedToPlain: UTF16OffsetMap?
    }

    private struct ListFrame {
        enum Kind {
            case unordered
            case ordered
        }

        let kind: Kind
        var nextNumber: Int
        var itemIndex: Int = 0
    }

    private struct InlineStyle {
        var isStrong: Bool = false
        var isEmphasis: Bool = false
        var isStrikethrough: Bool = false
        var link: URL?
    }

    private struct ASTCompiler: MarkupWalker {
        private let mode: CompileMode
        private let bodyFont: NSFont
        private let codeFont: NSFont
        private let textColor: NSColor?

        private var plainParts: [String] = []
        private var plainOffset: Int = 0
        private let attributed: NSMutableAttributedString
        private var htmlParts: [String] = []

        private let sourceIndex: SourceUTF16Index?
        private var normToPlain: [Int]
        private var mappedRawUpTo: Int = 0

        private var currentBaseFont: NSFont
        private var currentParagraphStyle: NSParagraphStyle?
        private var inlineStyle = InlineStyle()
        private var listStack: [ListFrame] = []
        private var hasEmittedTopLevelBlock = false
        private var previousBlockWasTable = false

        init(
            normalized: String,
            mode: CompileMode,
            baseFont: NSFont?,
            textColor: NSColor?
        ) {
            self.mode = mode
            let resolvedBody = baseFont ?? NSFont.systemFont(ofSize: 13)
            self.bodyFont = resolvedBody
            self.codeFont = NSFont.monospacedSystemFont(
                ofSize: max(10, resolvedBody.pointSize - 1),
                weight: .regular
            )
            self.textColor = textColor
            self.currentBaseFont = resolvedBody
            self.attributed = NSMutableAttributedString()
            if mode.buildOffsetMap {
                let idx = SourceUTF16Index(normalized: normalized)
                self.sourceIndex = idx
                self.normToPlain = Array(repeating: 0, count: idx.rawUnits.count + 1)
            } else {
                self.sourceIndex = nil
                self.normToPlain = []
            }
        }

        func finishPlainText() -> String {
            plainParts.joined()
        }

        mutating func finishOffsetMap() -> UTF16OffsetMap {
            finalizeOffsetMap()
            return UTF16OffsetMap(mapping: normToPlain)
        }

        mutating func finish() -> RenderResult {
            if mode.buildOffsetMap {
                finalizeOffsetMap()
            }
            return RenderResult(
                attributed: attributed,
                plainText: plainParts.joined(),
                html: mode.buildHTML ? htmlParts.joined() : "",
                normalizedToPlain: mode.buildOffsetMap ? UTF16OffsetMap(mapping: normToPlain) : nil
            )
        }

        private mutating func finalizeOffsetMap() {
            guard mode.buildOffsetMap, let sourceIndex else { return }
            let totalRaw = sourceIndex.rawUnits.count
            if mappedRawUpTo <= totalRaw {
                for pos in mappedRawUpTo...totalRaw {
                    normToPlain[pos] = plainOffset
                }
            }
            mappedRawUpTo = totalRaw + 1
        }

        // MARK: - Block visitors

        mutating func visitDocument(_ document: Document) {
            for child in document.children {
                if hasEmittedTopLevelBlock {
                    appendBlockSeparator(afterTable: previousBlockWasTable)
                }
                previousBlockWasTable = child is Table
                hasEmittedTopLevelBlock = true
                visit(child)
            }
        }

        mutating func visitParagraph(_ paragraph: Paragraph) {
            if mode.buildHTML {
                htmlParts.append("<p>")
            }
            descendInto(paragraph)
            if mode.buildHTML {
                htmlParts.append("</p>")
            }
        }

        mutating func visitHeading(_ heading: Heading) {
            let level = max(1, min(6, heading.level))
            let savedFont = currentBaseFont
            if mode.buildAttributed {
                currentBaseFont = Self.headingFont(level: level, bodyFont: bodyFont)
            }
            if mode.buildHTML {
                htmlParts.append("<h\(level)>")
            }
            descendInto(heading)
            if mode.buildHTML {
                htmlParts.append("</h\(level)>")
            }
            currentBaseFont = savedFont
        }

        mutating func visitCodeBlock(_ codeBlock: CodeBlock) {
            var code = codeBlock.code
            if code.hasSuffix("\n") {
                code.removeLast()
            }

            let plainStart = plainOffset
            if !code.isEmpty {
                plainParts.append(code)
                plainOffset += code.utf16.count
            }

            if mode.buildOffsetMap, let range = codeBlock.range {
                recordCodeBlockMapping(range: range, emitted: code, plainStart: plainStart)
            }

            if mode.buildAttributed {
                var attrs = Self.defaultAttributes(font: codeFont, textColor: textColor)
                attrs[.backgroundColor] = NSColor.quaternaryLabelColor.withAlphaComponent(0.18)
                let style = NSMutableParagraphStyle()
                style.firstLineHeadIndent = 10
                style.headIndent = 10
                attrs[.paragraphStyle] = style
                attributed.append(NSAttributedString(string: code, attributes: attrs))
            }

            if mode.buildHTML {
                let rawLanguage = codeBlock.language?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .split(whereSeparator: { $0.isWhitespace })
                    .first
                    .map(String.init)
                let escapedCode = Self.escapeHTML(code)
                if let lang = rawLanguage, !lang.isEmpty {
                    htmlParts.append("<pre><code class=\"language-\(Self.escapeHTMLAttribute(lang))\">\(escapedCode)</code></pre>")
                } else {
                    htmlParts.append("<pre><code>\(escapedCode)</code></pre>")
                }
            }
        }

        mutating func visitBlockQuote(_ blockQuote: BlockQuote) {
            let savedFont = currentBaseFont
            if mode.buildAttributed {
                currentBaseFont = Self.applyTraits([.italicFontMask], to: currentBaseFont)
            }
            if mode.buildHTML {
                htmlParts.append("<blockquote>")
            }
            var emittedChild = false
            for child in blockQuote.children {
                if emittedChild {
                    appendBlockSeparator(afterTable: false)
                }
                emittedChild = true
                visit(child)
            }
            if mode.buildHTML {
                htmlParts.append("</blockquote>")
            }
            currentBaseFont = savedFont
        }

        mutating func visitUnorderedList(_ unorderedList: UnorderedList) {
            listStack.append(ListFrame(kind: .unordered, nextNumber: 1))
            if mode.buildHTML {
                htmlParts.append("<ul>")
            }
            descendInto(unorderedList)
            if mode.buildHTML {
                htmlParts.append("</ul>")
            }
            listStack.removeLast()
        }

        mutating func visitOrderedList(_ orderedList: OrderedList) {
            let start = Int(orderedList.startIndex)
            listStack.append(ListFrame(kind: .ordered, nextNumber: start))
            if mode.buildHTML {
                if start == 1 {
                    htmlParts.append("<ol>")
                } else {
                    htmlParts.append("<ol start=\"\(start)\">")
                }
            }
            descendInto(orderedList)
            if mode.buildHTML {
                htmlParts.append("</ol>")
            }
            listStack.removeLast()
        }

        mutating func visitListItem(_ listItem: ListItem) {
            let depth = max(0, listStack.count - 1)
            let isFirstItem: Bool
            let markerNumber: Int
            let listKind: ListFrame.Kind

            if !listStack.isEmpty {
                let idx = listStack.count - 1
                isFirstItem = listStack[idx].itemIndex == 0
                markerNumber = listStack[idx].nextNumber
                listKind = listStack[idx].kind
                listStack[idx].itemIndex += 1
                listStack[idx].nextNumber += 1
            } else {
                isFirstItem = true
                markerNumber = 1
                listKind = .unordered
            }

            if !isFirstItem {
                appendLineSeparator()
            }

            let plainIndent = depth > 0 ? String(repeating: "  ", count: depth) : ""
            let plainMarker: String
            let attrMarker: String
            if let checkbox = listItem.checkbox {
                switch checkbox {
                case .checked:
                    plainMarker = "[x] "
                    attrMarker = "☑ "
                case .unchecked:
                    plainMarker = "[ ] "
                    attrMarker = "☐ "
                }
            } else {
                switch listKind {
                case .unordered:
                    plainMarker = "• "
                    attrMarker = "• "
                case .ordered:
                    plainMarker = "\(markerNumber). "
                    attrMarker = "\(markerNumber). "
                }
            }

            let plainPrefix = plainIndent + plainMarker
            plainParts.append(plainPrefix)
            plainOffset += plainPrefix.utf16.count

            let savedStyle = currentParagraphStyle
            if mode.buildAttributed {
                if depth > 0 {
                    let style = NSMutableParagraphStyle()
                    style.firstLineHeadIndent = CGFloat(depth) * 18
                    style.headIndent = CGFloat(depth) * 18 + 14
                    currentParagraphStyle = style
                } else {
                    currentParagraphStyle = nil
                }
                var prefixAttrs = Self.defaultAttributes(font: currentBaseFont, textColor: textColor)
                if let currentParagraphStyle {
                    prefixAttrs[.paragraphStyle] = currentParagraphStyle
                }
                attributed.append(NSAttributedString(string: attrMarker, attributes: prefixAttrs))
            }

            if mode.buildHTML {
                htmlParts.append("<li>")
                if let checkbox = listItem.checkbox {
                    switch checkbox {
                    case .checked:
                        htmlParts.append("<input type=\"checkbox\" checked disabled> ")
                    case .unchecked:
                        htmlParts.append("<input type=\"checkbox\" disabled> ")
                    }
                }
            }

            for (childIndex, child) in listItem.children.enumerated() {
                if childIndex == 0, let firstParagraph = child as? Paragraph {
                    // Tight single-paragraph list items emit inline children directly inside `<li>`.
                    descendInto(firstParagraph)
                } else {
                    appendLineSeparator()
                    let savedForNested = currentParagraphStyle
                    currentParagraphStyle = nil
                    visit(child)
                    currentParagraphStyle = savedForNested
                }
            }

            if mode.buildHTML {
                htmlParts.append("</li>")
            }
            currentParagraphStyle = savedStyle
        }

        mutating func visitThematicBreak(_ thematicBreak: ThematicBreak) {
            let plainStart = plainOffset
            let plainDivider = "---"
            plainParts.append(plainDivider)
            plainOffset += plainDivider.utf16.count

            if mode.buildOffsetMap, let range = thematicBreak.range {
                recordAtomicNodeMapping(range: range, plainStart: plainStart, plainEnd: plainOffset)
            }

            if mode.buildAttributed {
                let dividerColor = textColor?.withAlphaComponent(0.45) ?? NSColor.secondaryLabelColor
                let attrs: [NSAttributedString.Key: Any] = [
                    .font: bodyFont,
                    .foregroundColor: dividerColor
                ]
                attributed.append(NSAttributedString(string: "────────", attributes: attrs))
            }

            if mode.buildHTML {
                htmlParts.append("<hr>")
            }
        }

        mutating func visitTable(_ table: Table) {
            let columnCount = max(1, table.maxColumnCount)
            let alignments = table.columnAlignments

            let textTable: NSTextTable?
            if mode.buildAttributed {
                let tbl = NSTextTable()
                tbl.numberOfColumns = columnCount
                tbl.collapsesBorders = true
                tbl.hidesEmptyCells = false
                textTable = tbl
            } else {
                textTable = nil
            }

            if mode.buildHTML {
                htmlParts.append("<table>")
            }

            // Header row (row 0)
            let headerCells = Array(table.head.cells)
            if !headerCells.isEmpty {
                if mode.buildHTML {
                    htmlParts.append("<thead><tr>")
                }
                renderTableRow(
                    cells: headerCells,
                    rowIndex: 0,
                    isHeader: true,
                    alignments: alignments,
                    textTable: textTable
                )
                if mode.buildHTML {
                    htmlParts.append("</tr></thead>")
                }
            }

            // Body rows (rows 1...)
            let bodyRows = Array(table.body.rows)
            if mode.buildHTML {
                htmlParts.append("<tbody>")
            }
            for (bodyIdx, row) in bodyRows.enumerated() {
                if !headerCells.isEmpty || bodyIdx > 0 {
                    plainParts.append("\n")
                    plainOffset += 1
                }
                if mode.buildHTML {
                    htmlParts.append("<tr>")
                }
                renderTableRow(
                    cells: Array(row.cells),
                    rowIndex: bodyIdx + (headerCells.isEmpty ? 0 : 1),
                    isHeader: false,
                    alignments: alignments,
                    textTable: textTable
                )
                if mode.buildHTML {
                    htmlParts.append("</tr>")
                }
            }
            if mode.buildHTML {
                htmlParts.append("</tbody></table>")
            }
        }

        private mutating func renderTableRow(
            cells: [Table.Cell],
            rowIndex: Int,
            isHeader: Bool,
            alignments: [Table.ColumnAlignment?],
            textTable: NSTextTable?
        ) {
            var emittedPlainCell = false
            for (colIndex, cell) in cells.enumerated() {
                // cmark-gfm marks cells covered by a previous colspan/rowspan with 0.
                guard cell.colspan > 0, cell.rowspan > 0 else { continue }

                if emittedPlainCell {
                    plainParts.append("\t")
                    plainOffset += 1
                }
                emittedPlainCell = true

                let alignment: Table.ColumnAlignment? = colIndex < alignments.count ? alignments[colIndex] : nil

                let savedFont = currentBaseFont
                let savedStyle = currentParagraphStyle

                if mode.buildAttributed, let textTable {
                    let block = NSTextTableBlock(
                        table: textTable,
                        startingRow: rowIndex,
                        rowSpan: max(1, Int(cell.rowspan)),
                        startingColumn: colIndex,
                        columnSpan: max(1, Int(cell.colspan))
                    )
                    block.setWidth(1, type: .absoluteValueType, for: .border)
                    block.setBorderColor(NSColor.separatorColor)
                    block.setWidth(6, type: .absoluteValueType, for: .padding, edge: .minX)
                    block.setWidth(6, type: .absoluteValueType, for: .padding, edge: .maxX)
                    block.setWidth(3, type: .absoluteValueType, for: .padding, edge: .minY)
                    block.setWidth(3, type: .absoluteValueType, for: .padding, edge: .maxY)
                    if isHeader {
                        block.backgroundColor = NSColor.quaternaryLabelColor.withAlphaComponent(0.12)
                    }
                    let cellStyle = NSMutableParagraphStyle()
                    cellStyle.textBlocks = [block]
                    cellStyle.alignment = Self.nsTextAlignment(for: alignment)
                    currentParagraphStyle = cellStyle
                    if isHeader {
                        currentBaseFont = Self.applyTraits([.boldFontMask], to: bodyFont)
                    } else {
                        currentBaseFont = bodyFont
                    }
                }

                if mode.buildHTML {
                    let tag = isHeader ? "th" : "td"
                    var openTag = "<\(tag)"
                    if let alignment {
                        let alignName: String
                        switch alignment {
                        case .left: alignName = "left"
                        case .center: alignName = "center"
                        case .right: alignName = "right"
                        }
                        openTag += " style=\"text-align:\(alignName)\""
                    }
                    if cell.colspan > 1 {
                        openTag += " colspan=\"\(cell.colspan)\""
                    }
                    if cell.rowspan > 1 {
                        openTag += " rowspan=\"\(cell.rowspan)\""
                    }
                    openTag += ">"
                    htmlParts.append(openTag)
                }

                descendInto(cell)

                if mode.buildAttributed, let cellStyle = currentParagraphStyle {
                    // AppKit requires every NSTextTableBlock cell to end with a newline carrying
                    // that cell's paragraphStyle so table cell boundaries are preserved.
                    var termAttrs = Self.defaultAttributes(font: currentBaseFont, textColor: textColor)
                    termAttrs[.paragraphStyle] = cellStyle
                    attributed.append(NSAttributedString(string: "\n", attributes: termAttrs))
                }

                if mode.buildHTML {
                    htmlParts.append(isHeader ? "</th>" : "</td>")
                }

                currentBaseFont = savedFont
                currentParagraphStyle = savedStyle
            }
        }

        mutating func visitHTMLBlock(_ html: HTMLBlock) {
            var raw = html.rawHTML
            if raw.hasSuffix("\n") {
                raw.removeLast()
            }
            let plainStart = plainOffset
            if !raw.isEmpty {
                plainParts.append(raw)
                plainOffset += raw.utf16.count
            }
            if mode.buildOffsetMap, let range = html.range {
                recordLiteralLeafMapping(range: range, emitted: raw, plainStart: plainStart)
            }
            if mode.buildAttributed {
                var attrs = Self.defaultAttributes(font: currentBaseFont, textColor: textColor)
                if let currentParagraphStyle {
                    attrs[.paragraphStyle] = currentParagraphStyle
                }
                attributed.append(NSAttributedString(string: raw, attributes: attrs))
            }
            if mode.buildHTML {
                // Never emit raw user HTML into pasteboard `.html` output.
                htmlParts.append("<p>\(Self.escapeHTML(raw))</p>")
            }
        }

        // MARK: - Inline visitors

        mutating func visitText(_ text: Text) {
            let content = text.string
            guard !content.isEmpty else { return }

            let plainStart = plainOffset
            plainParts.append(content)
            plainOffset += content.utf16.count

            if mode.buildOffsetMap, let range = text.range {
                recordLiteralLeafMapping(range: range, emitted: content, plainStart: plainStart)
            }

            if mode.buildAttributed {
                appendStyledText(content, isCode: false)
            }
            if mode.buildHTML {
                htmlParts.append(Self.escapeHTML(content))
            }
        }

        mutating func visitInlineCode(_ inlineCode: InlineCode) {
            let code = inlineCode.code
            guard !code.isEmpty else { return }

            let plainStart = plainOffset
            plainParts.append(code)
            plainOffset += code.utf16.count

            if mode.buildOffsetMap, let range = inlineCode.range {
                recordInlineCodeMapping(range: range, emitted: code, plainStart: plainStart)
            }

            if mode.buildAttributed {
                appendStyledText(code, isCode: true)
            }
            if mode.buildHTML {
                htmlParts.append("<code>\(Self.escapeHTML(code))</code>")
            }
        }

        mutating func visitInlineHTML(_ inlineHTML: InlineHTML) {
            let raw = inlineHTML.rawHTML
            guard !raw.isEmpty else { return }

            let plainStart = plainOffset
            plainParts.append(raw)
            plainOffset += raw.utf16.count

            if mode.buildOffsetMap, let range = inlineHTML.range {
                recordLiteralLeafMapping(range: range, emitted: raw, plainStart: plainStart)
            }

            if mode.buildAttributed {
                appendStyledText(raw, isCode: false)
            }
            if mode.buildHTML {
                // Never emit raw inline HTML into pasteboard `.html` output.
                htmlParts.append(Self.escapeHTML(raw))
            }
        }

        mutating func visitStrong(_ strong: Strong) {
            let previous = inlineStyle.isStrong
            inlineStyle.isStrong = true
            if mode.buildHTML {
                htmlParts.append("<strong>")
            }
            descendInto(strong)
            if mode.buildHTML {
                htmlParts.append("</strong>")
            }
            inlineStyle.isStrong = previous
        }

        mutating func visitEmphasis(_ emphasis: Emphasis) {
            let previous = inlineStyle.isEmphasis
            inlineStyle.isEmphasis = true
            if mode.buildHTML {
                htmlParts.append("<em>")
            }
            descendInto(emphasis)
            if mode.buildHTML {
                htmlParts.append("</em>")
            }
            inlineStyle.isEmphasis = previous
        }

        mutating func visitStrikethrough(_ strikethrough: Strikethrough) {
            let previous = inlineStyle.isStrikethrough
            inlineStyle.isStrikethrough = true
            if mode.buildHTML {
                htmlParts.append("<del>")
            }
            descendInto(strikethrough)
            if mode.buildHTML {
                htmlParts.append("</del>")
            }
            inlineStyle.isStrikethrough = previous
        }

        mutating func visitLink(_ link: Link) {
            let allowedURL: URL? = link.destination.flatMap { rawDest in
                let trimmed = rawDest.trimmingCharacters(in: .whitespacesAndNewlines)
                guard MarkdownLinkPolicy.isAllowed(trimmed) else { return nil }
                return URL(string: trimmed)
            }
            let previous = inlineStyle.link
            inlineStyle.link = allowedURL
            if mode.buildHTML, let allowedURL {
                htmlParts.append("<a href=\"\(Self.escapeHTMLAttribute(allowedURL.absoluteString))\">")
            }
            descendInto(link)
            if mode.buildHTML, allowedURL != nil {
                htmlParts.append("</a>")
            }
            inlineStyle.link = previous
        }

        mutating func visitImage(_ image: Image) {
            // Render alt text safely without embedding external image URLs.
            descendInto(image)
        }

        mutating func visitSoftBreak(_ softBreak: SoftBreak) {
            let plainStart = plainOffset
            plainParts.append("\n")
            plainOffset += 1

            if mode.buildOffsetMap, let range = softBreak.range {
                recordAtomicNodeMapping(range: range, plainStart: plainStart, plainEnd: plainOffset)
            }
            if mode.buildAttributed {
                appendNewlineToAttributed()
            }
            if mode.buildHTML {
                htmlParts.append("<br>")
            }
        }

        mutating func visitLineBreak(_ lineBreak: LineBreak) {
            let plainStart = plainOffset
            plainParts.append("\n")
            plainOffset += 1

            if mode.buildOffsetMap, let range = lineBreak.range {
                recordAtomicNodeMapping(range: range, plainStart: plainStart, plainEnd: plainOffset)
            }
            if mode.buildAttributed {
                appendNewlineToAttributed()
            }
            if mode.buildHTML {
                htmlParts.append("<br>")
            }
        }

        // MARK: - Attributed & Separator Helpers

        private mutating func appendBlockSeparator(afterTable: Bool) {
            plainParts.append("\n\n")
            plainOffset += 2
            if mode.buildAttributed {
                let separator = afterTable ? "\n" : "\n\n"
                let attrs = Self.defaultAttributes(font: bodyFont, textColor: textColor)
                attributed.append(NSAttributedString(string: separator, attributes: attrs))
            }
        }

        private mutating func appendLineSeparator() {
            plainParts.append("\n")
            plainOffset += 1
            if mode.buildAttributed {
                appendNewlineToAttributed()
            }
        }

        private func appendNewlineToAttributed() {
            var attrs = Self.defaultAttributes(font: currentBaseFont, textColor: textColor)
            if let currentParagraphStyle {
                attrs[.paragraphStyle] = currentParagraphStyle
            }
            attributed.append(NSAttributedString(string: "\n", attributes: attrs))
        }

        private func appendStyledText(_ slice: String, isCode: Bool) {
            var runFont = isCode ? codeFont : currentBaseFont
            var traits: NSFontTraitMask = []
            if inlineStyle.isStrong { traits.insert(.boldFontMask) }
            if inlineStyle.isEmphasis { traits.insert(.italicFontMask) }
            if !traits.isEmpty {
                runFont = Self.applyTraits(traits, to: runFont)
            }

            var attrs = Self.defaultAttributes(font: runFont, textColor: textColor)
            if let currentParagraphStyle {
                attrs[.paragraphStyle] = currentParagraphStyle
            }
            if inlineStyle.isStrikethrough {
                attrs[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
            }
            if let link = inlineStyle.link {
                attrs[.link] = link
            }
            if isCode {
                attrs[.backgroundColor] = NSColor.quaternaryLabelColor.withAlphaComponent(0.18)
            }
            attributed.append(NSAttributedString(string: slice, attributes: attrs))
        }

        // MARK: - Monotonic SourceRange Offset Mapping

        private mutating func fillRawGap(upTo target: Int, with plainPos: Int) {
            let clamped = min(target, normToPlain.count - 1)
            while mappedRawUpTo < clamped {
                normToPlain[mappedRawUpTo] = plainPos
                mappedRawUpTo += 1
            }
        }

        private mutating func recordAtomicNodeMapping(range: SourceRange, plainStart: Int, plainEnd: Int) {
            guard let sourceIndex else { return }
            let rawStart = sourceIndex.utf16Offset(for: range.lowerBound)
            let rawEnd = sourceIndex.utf16Offset(for: range.upperBound)
            let start = max(rawStart, mappedRawUpTo)
            let end = max(start, min(rawEnd, sourceIndex.rawUnits.count))
            fillRawGap(upTo: start, with: plainStart)
            if start < end {
                normToPlain[start] = plainStart
                mappedRawUpTo = start + 1
                fillRawGap(upTo: end, with: plainEnd)
            }
        }

        private mutating func recordLiteralLeafMapping(range: SourceRange, emitted: String, plainStart: Int) {
            guard let sourceIndex else { return }
            let rawUnits = sourceIndex.rawUnits
            let rawStart = sourceIndex.utf16Offset(for: range.lowerBound)
            let rawEnd = sourceIndex.utf16Offset(for: range.upperBound)
            let start = max(rawStart, mappedRawUpTo)
            let end = max(start, min(rawEnd, rawUnits.count))

            fillRawGap(upTo: start, with: plainStart)

            let emittedUnits = Array(emitted.utf16)
            var r = start
            var p = 0

            while r < end, p < emittedUnits.count {
                let target = emittedUnits[p]
                if rawUnits[r] == target {
                    normToPlain[r] = plainStart + p
                    r += 1
                    p += 1
                } else if r + 1 < end,
                          rawUnits[r] == 0x005C,
                          Self.isASCIIPunctuation(rawUnits[r + 1]),
                          rawUnits[r + 1] == target {
                    normToPlain[r] = plainStart + p
                    normToPlain[r + 1] = plainStart + p
                    r += 2
                    p += 1
                } else if rawUnits[r] == 0x0026,
                          let entityEnd = Self.findHTMLEntityEnd(in: rawUnits, from: r, limit: end) {
                    while r < entityEnd {
                        normToPlain[r] = plainStart + p
                        r += 1
                    }
                    p += 1
                } else {
                    normToPlain[r] = plainStart + p
                    r += 1
                }
            }
            while r < end {
                normToPlain[r] = plainStart + emittedUnits.count
                r += 1
            }
            mappedRawUpTo = max(mappedRawUpTo, end)
        }

        private mutating func recordInlineCodeMapping(range: SourceRange, emitted: String, plainStart: Int) {
            guard let sourceIndex else { return }
            let rawUnits = sourceIndex.rawUnits
            let rawStart = sourceIndex.utf16Offset(for: range.lowerBound)
            let rawEnd = sourceIndex.utf16Offset(for: range.upperBound)
            let start = max(rawStart, mappedRawUpTo)
            let end = max(start, min(rawEnd, rawUnits.count))

            fillRawGap(upTo: start, with: plainStart)

            var r = start
            var tickCount = 0
            while r < end, rawUnits[r] == 0x0060 {
                normToPlain[r] = plainStart
                r += 1
                tickCount += 1
            }

            var bodyEnd = max(r, end - tickCount)
            let emittedUnits = Array(emitted.utf16)
            // CommonMark strips one leading and one trailing space if both exist.
            if bodyEnd - r == emittedUnits.count + 2,
               rawUnits[r] == 0x0020,
               rawUnits[bodyEnd - 1] == 0x0020 {
                normToPlain[r] = plainStart
                r += 1
                bodyEnd -= 1
            }

            var p = 0
            while r < bodyEnd, p < emittedUnits.count {
                normToPlain[r] = plainStart + p
                if rawUnits[r] == emittedUnits[p] || (rawUnits[r] == 0x000A && emittedUnits[p] == 0x0020) {
                    p += 1
                }
                r += 1
            }
            while r < end {
                normToPlain[r] = plainStart + emittedUnits.count
                r += 1
            }
            mappedRawUpTo = max(mappedRawUpTo, end)
        }

        private mutating func recordCodeBlockMapping(range: SourceRange, emitted: String, plainStart: Int) {
            guard let sourceIndex else { return }
            let rawUnits = sourceIndex.rawUnits
            let rawStart = sourceIndex.utf16Offset(for: range.lowerBound)
            let rawEnd = sourceIndex.utf16Offset(for: range.upperBound)
            let start = max(rawStart, mappedRawUpTo)
            let end = max(start, min(rawEnd, rawUnits.count))

            fillRawGap(upTo: start, with: plainStart)

            var r = start
            // Skip opening fence line (``` or ~~~) if this is a fenced code block.
            var probe = r
            var fenceIndent = 0
            while probe < end, rawUnits[probe] == 0x0020 {
                probe += 1
                fenceIndent += 1
            }
            let isFenced = probe + 2 < end
                && ((rawUnits[probe] == 0x0060 && rawUnits[probe + 1] == 0x0060 && rawUnits[probe + 2] == 0x0060)
                    || (rawUnits[probe] == 0x007E && rawUnits[probe + 1] == 0x007E && rawUnits[probe + 2] == 0x007E))

            if isFenced {
                while r < end, rawUnits[r] != 0x000A {
                    normToPlain[r] = plainStart
                    r += 1
                }
                if r < end, rawUnits[r] == 0x000A {
                    normToPlain[r] = plainStart
                    r += 1
                }
            }

            let emittedUnits = Array(emitted.utf16)
            var p = 0
            var atLineStart = true
            while r < end, p < emittedUnits.count {
                if atLineStart {
                    atLineStart = false
                    if isFenced {
                        var skipped = 0
                        while skipped < fenceIndent, r < end, rawUnits[r] == 0x0020 {
                            normToPlain[r] = plainStart + p
                            r += 1
                            skipped += 1
                        }
                    } else {
                        // Indented code block strips up to 4 spaces or 1 tab per line.
                        if r < end, rawUnits[r] == 0x0009 {
                            normToPlain[r] = plainStart + p
                            r += 1
                        } else {
                            var skipped = 0
                            while skipped < 4, r < end, rawUnits[r] == 0x0020 {
                                normToPlain[r] = plainStart + p
                                r += 1
                                skipped += 1
                            }
                        }
                    }
                    continue
                }

                normToPlain[r] = plainStart + p
                if rawUnits[r] == emittedUnits[p] {
                    if rawUnits[r] == 0x000A {
                        atLineStart = true
                    }
                    p += 1
                } else if rawUnits[r] == 0x000A {
                    atLineStart = true
                }
                r += 1
            }

            while r < end {
                normToPlain[r] = plainStart + emittedUnits.count
                r += 1
            }
            mappedRawUpTo = max(mappedRawUpTo, end)
        }

        // MARK: - Formatting & Escaping Utilities

        private static func headingFont(level: Int, bodyFont: NSFont) -> NSFont {
            let scale: CGFloat
            let weight: NSFont.Weight
            switch level {
            case 1:
                scale = 1.50
                weight = .bold
            case 2:
                scale = 1.35
                weight = .bold
            case 3:
                scale = 1.20
                weight = .bold
            case 4:
                scale = 1.10
                weight = .bold
            case 5:
                scale = 1.00
                weight = .bold
            default:
                scale = 0.92
                weight = .semibold
            }
            return NSFont.systemFont(ofSize: max(10, round(bodyFont.pointSize * scale)), weight: weight)
        }

        private static func nsTextAlignment(for alignment: Table.ColumnAlignment?) -> NSTextAlignment {
            switch alignment {
            case .left:
                return .left
            case .center:
                return .center
            case .right:
                return .right
            case nil:
                return .natural
            }
        }

        private static func defaultAttributes(font: NSFont, textColor: NSColor?) -> [NSAttributedString.Key: Any] {
            var attrs: [NSAttributedString.Key: Any] = [.font: font]
            if let textColor {
                attrs[.foregroundColor] = textColor
            }
            return attrs
        }

        private static func applyTraits(_ traits: NSFontTraitMask, to font: NSFont) -> NSFont {
            NSFontManager.shared.convert(font, toHaveTrait: traits)
        }

        private static func isASCIIPunctuation(_ unit: UInt16) -> Bool {
            (unit >= 0x0021 && unit <= 0x002F)
                || (unit >= 0x003A && unit <= 0x0040)
                || (unit >= 0x005B && unit <= 0x0060)
                || (unit >= 0x007B && unit <= 0x007E)
        }

        private static func findHTMLEntityEnd(in raw: [UInt16], from start: Int, limit end: Int) -> Int? {
            let maxEnd = min(end, start + 12)
            guard start + 2 < maxEnd else { return nil }
            for idx in (start + 2)..<maxEnd {
                if raw[idx] == 0x003B { // ;
                    return idx + 1
                }
                if raw[idx] == 0x0020 || raw[idx] == 0x0026 {
                    return nil
                }
            }
            return nil
        }

        private static func escapeHTML(_ text: String) -> String {
            text
                .replacingOccurrences(of: "&", with: "&amp;")
                .replacingOccurrences(of: "<", with: "&lt;")
                .replacingOccurrences(of: ">", with: "&gt;")
        }

        private static func escapeHTMLAttribute(_ text: String) -> String {
            escapeHTML(text)
                .replacingOccurrences(of: "\"", with: "&quot;")
                .replacingOccurrences(of: "'", with: "&#39;")
        }
    }
}

// MARK: - Editor Markdown syntax helper

public enum MarkdownFormatAction: Equatable, Sendable {
    case bold
    case italic
    case link
    case inlineCode
    case list
}

/// Pure selection-wrapping helper for the SnippetEditorSheet Markdown toolbar.
public enum MarkdownSyntaxHelper {

    public struct EditResult: Equatable {
        public let text: String
        public let selectedRange: NSRange

        public init(text: String, selectedRange: NSRange) {
            self.text = text
            self.selectedRange = selectedRange
        }
    }

    public static func apply(
        _ action: MarkdownFormatAction,
        to text: String,
        selectedRange: NSRange
    ) -> EditResult {
        let ns = text as NSString
        let safeLocation = max(0, min(selectedRange.location, ns.length))
        let safeLength = max(0, min(selectedRange.length, ns.length - safeLocation))
        let safeRange = NSRange(location: safeLocation, length: safeLength)
        let selected = ns.substring(with: safeRange)

        switch action {
        case .bold:
            return wrap(ns: ns, range: safeRange, selected: selected, prefix: "**", suffix: "**", placeholder: "bold")
        case .italic:
            return wrap(ns: ns, range: safeRange, selected: selected, prefix: "*", suffix: "*", placeholder: "italic")
        case .inlineCode:
            return wrap(ns: ns, range: safeRange, selected: selected, prefix: "`", suffix: "`", placeholder: "code")
        case .link:
            if selected.isEmpty {
                let inserted = "[link text](https://)"
                let updated = ns.replacingCharacters(in: safeRange, with: inserted)
                // Select "link text" so the user can type immediately.
                return EditResult(text: updated, selectedRange: NSRange(location: safeLocation + 1, length: 9))
            } else {
                let urlPlaceholder = "https://"
                let inserted = "[\(selected)](\(urlPlaceholder))"
                let updated = ns.replacingCharacters(in: safeRange, with: inserted)
                // Select the URL placeholder so the user can paste/type the destination URL.
                let urlOffset = safeLocation + 1 + (selected as NSString).length + 2
                return EditResult(
                    text: updated,
                    selectedRange: NSRange(location: urlOffset, length: (urlPlaceholder as NSString).length)
                )
            }
        case .list:
            if selected.isEmpty {
                let lineRange = ns.lineRange(for: safeRange)
                let line = ns.substring(with: lineRange)
                if line.hasPrefix("- ") {
                    return EditResult(text: text, selectedRange: safeRange)
                }
                let updated = ns.replacingCharacters(in: NSRange(location: lineRange.location, length: 0), with: "- ")
                return EditResult(
                    text: updated,
                    selectedRange: NSRange(location: safeLocation + 2, length: 0)
                )
            } else {
                let lines = selected.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
                let prefixed = lines.map { line -> String in
                    line.hasPrefix("- ") ? line : "- \(line)"
                }.joined(separator: "\n")
                let updated = ns.replacingCharacters(in: safeRange, with: prefixed)
                return EditResult(
                    text: updated,
                    selectedRange: NSRange(location: safeLocation, length: (prefixed as NSString).length)
                )
            }
        }
    }

    private static func wrap(
        ns: NSString,
        range: NSRange,
        selected: String,
        prefix: String,
        suffix: String,
        placeholder: String
    ) -> EditResult {
        let prefixLen = (prefix as NSString).length
        if selected.isEmpty {
            let inserted = "\(prefix)\(placeholder)\(suffix)"
            let updated = ns.replacingCharacters(in: range, with: inserted)
            return EditResult(
                text: updated,
                selectedRange: NSRange(location: range.location + prefixLen, length: (placeholder as NSString).length)
            )
        } else {
            let inserted = "\(prefix)\(selected)\(suffix)"
            let updated = ns.replacingCharacters(in: range, with: inserted)
            return EditResult(
                text: updated,
                selectedRange: NSRange(location: range.location + prefixLen, length: (selected as NSString).length)
            )
        }
    }
}
