import AppKit
import Foundation
import Markdown

/// Compiles macro-resolved Markdown snippet text into rich pasteboard representations
/// (`.html`, `.rtf`, `.string`), styled `NSAttributedString`, and sanitized HTML for live editor
/// preview using `apple/swift-markdown` (`cmark-gfm` AST).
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

    public struct PreviewHTMLOutput: Equatable, Sendable {
        public let html: String
        public let plainText: String
    }

    public struct PlainTextOutput: Equatable, Sendable {
        public let plainText: String
        /// Structural raw-Markdown UTF-16 to rendered `plainText` UTF-16 offset map.
        public let offsetMap: UTF16OffsetMap

        public func projectCursorOffset(_ rawUTF16Offset: Int) -> Int {
            offsetMap.project(rawUTF16Offset)
        }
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
    /// contents, or generated values containing asterisks/brackets cannot break surrounding
    /// template formatting.
    /// `|` keeps a substituted value from splitting GFM table cells, and `<` keeps it from
    /// opening an `<autolink>` or inline HTML under cmark-gfm.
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

    /// Escapes the `:` of `://` and the `.` of `www.` inside substituted literal ranges so bare
    /// URLs cannot be autolinked while authored link destinations such as `[Open]({{clipboard}})`
    /// keep their exact characters once unescaped by `cmark-gfm`.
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
    /// conversion, HTML, RTF, and offset-map serialization.
    public static func compilePlainText(
        _ markdown: String,
        literalRanges: [NSRange] = []
    ) -> String {
        let normalized = normalizeWithoutOffsetMap(markdown, literalRanges: literalRanges)
        guard !normalized.isEmpty else { return "" }
        let document = Document(parsing: normalized, options: [.disableSmartOpts])
        var compiler = ASTCompiler(
            normalized: normalized,
            baseFont: nil,
            textColor: nil,
            includeAttributed: false,
            includeHTML: false,
            buildOffsetMap: false
        )
        compiler.visit(document)
        return compiler.plainText
    }

    /// Compiles `markdown` to clean plain text and its structural raw-to-plain `UTF16OffsetMap`,
    /// skipping `NSAttributedString`, font conversion, HTML, and RTF serialization.
    public static func compilePlainTextWithOffsetMap(
        _ markdown: String,
        literalRanges: [NSRange] = []
    ) -> PlainTextOutput {
        let prepared = prepareWithOffsetMap(markdown, literalRanges: literalRanges)
        guard !prepared.normalized.isEmpty else {
            return PlainTextOutput(
                plainText: "",
                offsetMap: prepared.rawToNormalized.composed(with: .identity(length: 0))
            )
        }
        let document = Document(parsing: prepared.normalized, options: [.disableSmartOpts])
        var compiler = ASTCompiler(
            normalized: prepared.normalized,
            baseFont: nil,
            textColor: nil,
            includeAttributed: false,
            includeHTML: false,
            buildOffsetMap: true
        )
        compiler.visit(document)
        let normToPlain = compiler.finishOffsetMap()
        return PlainTextOutput(
            plainText: compiler.plainText,
            offsetMap: prepared.rawToNormalized.composed(with: normToPlain)
        )
    }

    /// Compiles `markdown` to sanitized semantic HTML via `PreviewHTMLRenderer` and clean plain
    /// text for sandboxed `WKWebView` preview, skipping AppKit `NSAttributedString`, RTF, and
    /// offset-map work. Single line breaks render as they paste unless `softBreaks` asks for the
    /// CommonMark spec form.
    public static func compilePreviewHTML(
        _ markdown: String,
        literalRanges: [NSRange] = [],
        softBreaks: PreviewHTMLRenderer.SoftBreakStyle = .asPasted
    ) -> PreviewHTMLOutput {
        let normalized = normalizeWithoutOffsetMap(markdown, literalRanges: literalRanges)
        guard !normalized.isEmpty else {
            return PreviewHTMLOutput(html: "", plainText: "")
        }
        let html = PreviewHTMLRenderer.renderNormalized(normalized, softBreaks: softBreaks)
        let document = Document(parsing: normalized, options: [.disableSmartOpts])
        var compiler = ASTCompiler(
            normalized: normalized,
            baseFont: nil,
            textColor: nil,
            includeAttributed: false,
            includeHTML: false,
            buildOffsetMap: false
        )
        compiler.visit(document)
        return PreviewHTMLOutput(html: html, plainText: compiler.plainText)
    }

    /// Compiles `markdown` into clean plain text and styled `NSAttributedString`, skipping HTML,
    /// RTF, and offset-map serialization.
    public static func compilePreview(
        _ markdown: String,
        literalRanges: [NSRange] = [],
        baseFont: NSFont? = nil,
        textColor: NSColor? = nil
    ) -> PreviewOutput {
        let normalized = normalizeWithoutOffsetMap(markdown, literalRanges: literalRanges)
        guard !normalized.isEmpty else {
            return PreviewOutput(plainText: "", attributedString: NSAttributedString())
        }
        let document = Document(parsing: normalized, options: [.disableSmartOpts])
        var compiler = ASTCompiler(
            normalized: normalized,
            baseFont: baseFont,
            textColor: textColor,
            includeAttributed: true,
            includeHTML: false,
            buildOffsetMap: false
        )
        compiler.visit(document)
        return PreviewOutput(
            plainText: compiler.plainText,
            attributedString: compiler.attributed
        )
    }

    /// Computes the structural raw-to-plain UTF-16 offset map for `markdown` without mutating the
    /// source text or serializing RTF/HTML.
    public static func compileOffsetMap(
        _ markdown: String,
        literalRanges: [NSRange] = []
    ) -> UTF16OffsetMap {
        let prepared = prepareWithOffsetMap(markdown, literalRanges: literalRanges)
        guard !prepared.normalized.isEmpty else {
            return prepared.rawToNormalized.composed(with: .identity(length: 0))
        }
        let document = Document(parsing: prepared.normalized, options: [.disableSmartOpts])
        var compiler = ASTCompiler(
            normalized: prepared.normalized,
            baseFont: nil,
            textColor: nil,
            includeAttributed: false,
            includeHTML: false,
            buildOffsetMap: true
        )
        compiler.visit(document)
        let normToPlain = compiler.finishOffsetMap()
        return prepared.rawToNormalized.composed(with: normToPlain)
    }

    /// Compiles `markdown` into `.html`, `.rtf`, `.string`, styled `NSAttributedString`, and
    /// `UTF16OffsetMap` cursor projection.
    public static func compile(
        _ markdown: String,
        literalRanges: [NSRange] = [],
        baseFont: NSFont? = nil,
        textColor: NSColor? = nil
    ) -> CompiledOutput {
        let prepared = prepareWithOffsetMap(markdown, literalRanges: literalRanges)
        guard !prepared.normalized.isEmpty else {
            return CompiledOutput(
                html: Data(),
                rtf: Data(),
                plainText: "",
                attributedString: NSAttributedString(),
                offsetMap: prepared.rawToNormalized.composed(with: .identity(length: 0))
            )
        }

        let document = Document(parsing: prepared.normalized, options: [.disableSmartOpts])
        var compiler = ASTCompiler(
            normalized: prepared.normalized,
            baseFont: baseFont,
            textColor: textColor,
            includeAttributed: true,
            includeHTML: true,
            buildOffsetMap: true
        )
        compiler.visit(document)
        let normToPlain = compiler.finishOffsetMap()

        let htmlData = Data(compiler.html.utf8)
        let fullRange = NSRange(location: 0, length: compiler.attributed.length)
        let rtfData = (try? compiler.attributed.data(
            from: fullRange,
            documentAttributes: [.documentType: NSAttributedString.DocumentType.rtf]
        )) ?? Data()
        let offsetMap = prepared.rawToNormalized.composed(with: normToPlain)

        return CompiledOutput(
            html: htmlData,
            rtf: rtfData,
            plainText: compiler.plainText,
            attributedString: compiler.attributed,
            offsetMap: offsetMap
        )
    }

    // MARK: - Normalization

    private static func normalizeWithoutOffsetMap(_ markdown: String, literalRanges: [NSRange]) -> String {
        let escaped = escapeMarkdownLiterals(in: markdown, literalRanges: literalRanges)
        return escaped
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
    }

    private static func prepareWithOffsetMap(
        _ markdown: String,
        literalRanges: [NSRange]
    ) -> (normalized: String, rawToNormalized: UTF16OffsetMap) {
        let (escaped, rawToEscaped) = escapeMarkdownLiteralsWithOffsetMap(in: markdown, literalRanges: literalRanges)
        let (normalized, escapedToNormalized) = normalizeLineEndingsWithOffsetMap(escaped)
        return (normalized, rawToEscaped.composed(with: escapedToNormalized))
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

    // MARK: - SourceLocation -> UTF-16 Index

    /// Converts `cmark-gfm` 1-based `(line, utf8ByteColumn)` source locations into 0-based UTF-16
    /// offsets in the normalized Markdown string.
    private struct LineByteToUTF16Index {
        private struct LineInfo {
            let utf16Start: Int
            let utf8Bytes: [UInt8]
            let byteToUTF16: [Int]
        }

        private let lines: [LineInfo]
        let totalUTF16Length: Int

        init(_ normalized: String) {
            self.totalUTF16Length = normalized.utf16.count
            let rawLines = normalized.split(separator: "\n", omittingEmptySubsequences: false)
            var built: [LineInfo] = []
            built.reserveCapacity(rawLines.count)
            var currentUTF16 = 0
            for rawLine in rawLines {
                let lineStr = String(rawLine)
                let utf8Bytes = Array(lineStr.utf8)
                var byteToUTF16 = Array(repeating: 0, count: utf8Bytes.count + 1)
                var bytePos = 0
                var utf16Pos = 0
                for scalar in lineStr.unicodeScalars {
                    let scalarUTF8Len = scalar.utf8.count
                    let scalarUTF16Len = scalar.utf16.count
                    for b in 0..<scalarUTF8Len {
                        byteToUTF16[bytePos + b] = utf16Pos
                    }
                    bytePos += scalarUTF8Len
                    utf16Pos += scalarUTF16Len
                }
                byteToUTF16[utf8Bytes.count] = utf16Pos
                built.append(LineInfo(utf16Start: currentUTF16, utf8Bytes: utf8Bytes, byteToUTF16: byteToUTF16))
                currentUTF16 += utf16Pos + 1 // +1 for "\n"
            }
            self.lines = built
        }

        func utf16Offset(for location: SourceLocation) -> Int {
            guard !lines.isEmpty else { return 0 }
            let lineIdx = location.line - 1
            if lineIdx < 0 { return 0 }
            if lineIdx >= lines.count { return totalUTF16Length }
            let info = lines[lineIdx]
            let byteCol = max(0, location.column - 1)
            let clampedCol = min(byteCol, info.utf8Bytes.count)
            return min(totalUTF16Length, info.utf16Start + info.byteToUTF16[clampedCol])
        }
    }

    // MARK: - cmark-gfm AST Visitor

    private struct ASTCompiler: MarkupWalker {
        private enum ListKind {
            case unordered
            case ordered(nextNumber: Int)
        }

        let includeAttributed: Bool
        let includeHTML: Bool
        let buildOffsetMap: Bool

        private let bodyFont: NSFont
        private let codeFont: NSFont
        private let textColor: NSColor?

        private let rawUTF16: [UInt16]
        private let lineIndex: LineByteToUTF16Index?
        private var normToPlain: [Int]
        private var rawCursor = 0
        private var plainUTF16Cursor = 0

        let attributed = NSMutableAttributedString()
        private var plainParts: [String] = []
        private var htmlParts: [String] = []

        // Inline style stack
        private var strongDepth = 0
        private var emphasisDepth = 0
        private var strikethroughDepth = 0
        private var blockquoteDepth = 0
        private var activeHeadingLevel: Int?
        private var activeLink: URL?

        // Block / list / table state
        private var listStack: [ListKind] = []
        private var tableAlignments: [Table.ColumnAlignment?] = []
        private var inTableHead = false
        private var currentTableColumn = 0

        var plainText: String { plainParts.joined() }
        var html: String { htmlParts.joined() }

        init(
            normalized: String,
            baseFont: NSFont?,
            textColor: NSColor?,
            includeAttributed: Bool,
            includeHTML: Bool,
            buildOffsetMap: Bool
        ) {
            self.includeAttributed = includeAttributed
            self.includeHTML = includeHTML
            self.buildOffsetMap = buildOffsetMap
            self.textColor = textColor
            if includeAttributed {
                let resolvedBody = baseFont ?? NSFont.systemFont(ofSize: 13)
                self.bodyFont = resolvedBody
                self.codeFont = NSFont.monospacedSystemFont(
                    ofSize: max(10, resolvedBody.pointSize - 1),
                    weight: .regular
                )
            } else {
                // Unused when includeAttributed is false; avoid AppKit font lookups on fast paths.
                self.bodyFont = NSFont.systemFont(ofSize: 13)
                self.codeFont = NSFont.systemFont(ofSize: 12)
            }
            if buildOffsetMap {
                let units = Array(normalized.utf16)
                self.rawUTF16 = units
                self.lineIndex = LineByteToUTF16Index(normalized)
                self.normToPlain = Array(repeating: 0, count: units.count + 1)
            } else {
                self.rawUTF16 = []
                self.lineIndex = nil
                self.normToPlain = []
            }
        }

        mutating func finishOffsetMap() -> UTF16OffsetMap {
            guard buildOffsetMap else { return .identity(length: 0) }
            advanceRaw(to: rawUTF16.count)
            normToPlain[rawUTF16.count] = plainUTF16Cursor
            return UTF16OffsetMap(mapping: normToPlain)
        }

        // MARK: - Block Visitors

        mutating func visitDocument(_ document: Document) {
            visitBlockChildren(of: document, fallbackNewlines: 2)
        }

        mutating func visitHeading(_ heading: Heading) {
            let level = min(max(heading.level, 1), 6)
            if includeHTML {
                htmlParts.append("<h\(level)>")
            }
            let previousHeading = activeHeadingLevel
            activeHeadingLevel = level
            descendInto(heading)
            activeHeadingLevel = previousHeading
            if let range = heading.range {
                advanceRawToEnd(of: range)
            }
            if includeHTML {
                htmlParts.append("</h\(level)>")
            }
        }

        mutating func visitParagraph(_ paragraph: Paragraph) {
            let omitPTag = isTightSingleParagraphInListItem(paragraph)
            if includeHTML, !omitPTag {
                htmlParts.append("<p>")
            }
            descendInto(paragraph)
            if let range = paragraph.range {
                advanceRawToEnd(of: range)
            }
            if includeHTML, !omitPTag {
                htmlParts.append("</p>")
            }
        }

        mutating func visitBlockQuote(_ blockQuote: BlockQuote) {
            if includeHTML {
                htmlParts.append("<blockquote>")
            }
            blockquoteDepth += 1
            visitBlockChildren(of: blockQuote, fallbackNewlines: 2)
            blockquoteDepth -= 1
            if let range = blockQuote.range {
                advanceRawToEnd(of: range)
            }
            if includeHTML {
                htmlParts.append("</blockquote>")
            }
        }

        mutating func visitUnorderedList(_ unorderedList: UnorderedList) {
            if includeHTML {
                htmlParts.append("<ul>")
            }
            listStack.append(.unordered)
            visitBlockChildren(of: unorderedList, fallbackNewlines: 1)
            listStack.removeLast()
            if let range = unorderedList.range {
                advanceRawToEnd(of: range)
            }
            if includeHTML {
                htmlParts.append("</ul>")
            }
        }

        mutating func visitOrderedList(_ orderedList: OrderedList) {
            let start = Int(orderedList.startIndex)
            if includeHTML {
                if start != 1 {
                    htmlParts.append("<ol start=\"\(start)\">")
                } else {
                    htmlParts.append("<ol>")
                }
            }
            listStack.append(.ordered(nextNumber: start))
            visitBlockChildren(of: orderedList, fallbackNewlines: 1)
            listStack.removeLast()
            if let range = orderedList.range {
                advanceRawToEnd(of: range)
            }
            if includeHTML {
                htmlParts.append("</ol>")
            }
        }

        mutating func visitListItem(_ listItem: ListItem) {
            if let range = listItem.range {
                advanceRawToStart(of: range)
            }

            let nestingDepth = max(0, listStack.count - 1)
            let indent = nestingDepth > 0 ? String(repeating: "  ", count: nestingDepth) : ""
            var marker: String
            if let currentList = listStack.last {
                switch currentList {
                case .unordered:
                    marker = "• "
                case .ordered(let number):
                    marker = "\(number). "
                    listStack[listStack.count - 1] = .ordered(nextNumber: number + 1)
                }
            } else {
                marker = "• "
            }
            // A task item keeps its list marker, so a checked item still reads as a list entry.
            if let checkbox = listItem.checkbox {
                marker += checkbox == .checked ? "[x] " : "[ ] "
            }

            let prefix = indent + marker
            emitStructuralText(prefix, font: currentBaseFont())

            if includeHTML {
                if let checkbox = listItem.checkbox {
                    if checkbox == .checked {
                        htmlParts.append("<li><input checked=\"\" disabled=\"\" type=\"checkbox\"> ")
                    } else {
                        htmlParts.append("<li><input disabled=\"\" type=\"checkbox\"> ")
                    }
                } else {
                    htmlParts.append("<li>")
                }
            }

            visitBlockChildren(of: listItem, fallbackNewlines: 1)

            if let range = listItem.range {
                advanceRawToEnd(of: range)
            }

            if includeHTML {
                htmlParts.append("</li>")
            }
        }

        mutating func visitCodeBlock(_ codeBlock: CodeBlock) {
            if let range = codeBlock.range {
                advanceRawToStart(of: range)
            }

            let normalizedCode = stripSingleTrailingNewline(codeBlock.code)
            let rawLang = codeBlock.language?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let primaryLang = rawLang.split(whereSeparator: { $0.isWhitespace }).first.map(String.init) ?? ""

            if includeHTML {
                // CommonMark 0.31.2 preserves the trailing newline inside non-empty <code> blocks
                // and uses only the first whitespace-delimited info-string token as the language,
                // while plain text and attributed strings keep `normalizedCode`.
                let escapedCode = MarkdownRichTextCompiler.escapeHTML(codeBlock.code)
                if !primaryLang.isEmpty {
                    let escapedLang = MarkdownRichTextCompiler.escapeHTMLAttribute(primaryLang)
                    htmlParts.append("<pre><code class=\"language-\(escapedLang)\">\(escapedCode)</code></pre>")
                } else {
                    htmlParts.append("<pre><code>\(escapedCode)</code></pre>")
                }
            }

            plainParts.append(normalizedCode)
            if includeAttributed {
                var attrs = MarkdownRichTextCompiler.defaultAttributes(font: codeFont, textColor: textColor)
                attrs[.backgroundColor] = NSColor.quaternaryLabelColor.withAlphaComponent(0.18)
                attributed.append(NSAttributedString(string: normalizedCode, attributes: attrs))
            }

            if buildOffsetMap {
                mapCodeBlockOffsets(normalizedCode: normalizedCode, range: codeBlock.range)
            } else {
                plainUTF16Cursor += normalizedCode.utf16.count
            }
        }

        mutating func visitThematicBreak(_ thematicBreak: ThematicBreak) {
            if let range = thematicBreak.range {
                advanceRawToStart(of: range)
            }
            if includeHTML {
                htmlParts.append("<hr />")
            }
            emitStructuralText("---", font: currentBaseFont())
            if let range = thematicBreak.range {
                advanceRawToEnd(of: range)
            }
        }

        mutating func visitHTMLBlock(_ html: HTMLBlock) {
            if let range = html.range {
                advanceRawToStart(of: range)
            }
            let text = stripSingleTrailingNewline(html.rawHTML)
            if includeHTML {
                htmlParts.append("<p>\(MarkdownRichTextCompiler.escapeHTMLAttribute(text))</p>")
            }
            plainParts.append(text)
            if includeAttributed {
                let attrs = MarkdownRichTextCompiler.defaultAttributes(font: currentBaseFont(), textColor: textColor)
                attributed.append(NSAttributedString(string: text, attributes: attrs))
            }
            if buildOffsetMap {
                mapLiteralSpan(rendered: text, range: html.range)
            } else {
                plainUTF16Cursor += text.utf16.count
            }
        }

        mutating func visitTable(_ table: Table) {
            if let range = table.range {
                advanceRawToStart(of: range)
            }
            if includeHTML {
                htmlParts.append("<table>")
            }
            let previousAlignments = tableAlignments
            tableAlignments = table.columnAlignments
            visit(table.head)
            if !table.body.isEmpty {
                emitPlainAndAttributedSeparator("\n")
                visit(table.body)
            }
            tableAlignments = previousAlignments
            if let range = table.range {
                advanceRawToEnd(of: range)
            }
            if includeHTML {
                htmlParts.append("</table>")
            }
        }

        mutating func visitTableHead(_ tableHead: Table.Head) {
            if includeHTML {
                htmlParts.append("<thead><tr>")
            }
            inTableHead = true
            currentTableColumn = 0
            strongDepth += 1
            var isFirstCell = true
            for cell in tableHead.children {
                if !isFirstCell {
                    emitStructuralText("\t", font: currentBaseFont())
                }
                isFirstCell = false
                visit(cell)
            }
            strongDepth -= 1
            inTableHead = false
            if includeHTML {
                htmlParts.append("</tr></thead>")
            }
        }

        mutating func visitTableBody(_ tableBody: Table.Body) {
            guard !tableBody.isEmpty else { return }
            if includeHTML {
                htmlParts.append("<tbody>")
            }
            var isFirstRow = true
            for row in tableBody.children {
                if !isFirstRow {
                    emitPlainAndAttributedSeparator("\n")
                }
                isFirstRow = false
                visit(row)
            }
            if includeHTML {
                htmlParts.append("</tbody>")
            }
        }

        mutating func visitTableRow(_ tableRow: Table.Row) {
            if includeHTML {
                htmlParts.append("<tr>")
            }
            currentTableColumn = 0
            var isFirstCell = true
            for cell in tableRow.children {
                if !isFirstCell {
                    emitStructuralText("\t", font: currentBaseFont())
                }
                isFirstCell = false
                visit(cell)
            }
            if includeHTML {
                htmlParts.append("</tr>")
            }
        }

        mutating func visitTableCell(_ tableCell: Table.Cell) {
            guard tableCell.colspan > 0, tableCell.rowspan > 0 else { return }
            let tag = inTableHead ? "th" : "td"
            if includeHTML {
                var openTag = "<\(tag)"
                if currentTableColumn < tableAlignments.count,
                   let alignment = tableAlignments[currentTableColumn] {
                    openTag += " align=\"\(alignmentName(alignment))\""
                }
                if tableCell.rowspan > 1 {
                    openTag += " rowspan=\"\(tableCell.rowspan)\""
                }
                if tableCell.colspan > 1 {
                    openTag += " colspan=\"\(tableCell.colspan)\""
                }
                openTag += ">"
                htmlParts.append(openTag)
            }
            currentTableColumn += 1
            descendInto(tableCell)
            if let range = tableCell.range {
                advanceRawToEnd(of: range)
            }
            if includeHTML {
                htmlParts.append("</\(tag)>")
            }
        }

        // MARK: - Inline Visitors

        mutating func visitText(_ text: Text) {
            let content = text.string
            guard !content.isEmpty else { return }

            if includeHTML {
                htmlParts.append(MarkdownRichTextCompiler.escapeHTML(content))
            }
            plainParts.append(content)

            if includeAttributed {
                appendStyledText(content, isCode: false)
            }

            if buildOffsetMap {
                mapTextOffsets(rendered: content, range: text.range)
            } else {
                plainUTF16Cursor += content.utf16.count
            }
        }

        mutating func visitStrong(_ strong: Strong) {
            if let range = strong.range {
                advanceRawToStart(of: range)
            }
            if includeHTML {
                htmlParts.append("<strong>")
            }
            strongDepth += 1
            descendInto(strong)
            strongDepth -= 1
            if let range = strong.range {
                advanceRawToEnd(of: range)
            }
            if includeHTML {
                htmlParts.append("</strong>")
            }
        }

        mutating func visitEmphasis(_ emphasis: Emphasis) {
            if let range = emphasis.range {
                advanceRawToStart(of: range)
            }
            if includeHTML {
                htmlParts.append("<em>")
            }
            emphasisDepth += 1
            descendInto(emphasis)
            emphasisDepth -= 1
            if let range = emphasis.range {
                advanceRawToEnd(of: range)
            }
            if includeHTML {
                htmlParts.append("</em>")
            }
        }

        mutating func visitStrikethrough(_ strikethrough: Strikethrough) {
            if let range = strikethrough.range {
                advanceRawToStart(of: range)
            }
            if includeHTML {
                htmlParts.append("<del>")
            }
            strikethroughDepth += 1
            descendInto(strikethrough)
            strikethroughDepth -= 1
            if let range = strikethrough.range {
                advanceRawToEnd(of: range)
            }
            if includeHTML {
                htmlParts.append("</del>")
            }
        }

        mutating func visitInlineCode(_ inlineCode: InlineCode) {
            let code = inlineCode.code
            if includeHTML {
                htmlParts.append("<code>\(MarkdownRichTextCompiler.escapeHTML(code))</code>")
            }
            plainParts.append(code)
            if includeAttributed {
                appendStyledText(code, isCode: true)
            }
            if buildOffsetMap {
                mapInlineCodeOffsets(code: code, range: inlineCode.range)
            } else {
                plainUTF16Cursor += code.utf16.count
            }
        }

        mutating func visitLink(_ link: Link) {
            if let range = link.range {
                advanceRawToStart(of: range)
            }
            let allowedURL: URL?
            if let destination = link.destination,
               MarkdownLinkPolicy.isAllowed(destination),
               let url = URL(string: destination.trimmingCharacters(in: .whitespacesAndNewlines)),
               MarkdownLinkPolicy.isAllowed(url) {
                allowedURL = url
            } else {
                allowedURL = nil
            }

            if includeHTML, let allowedURL {
                let href = MarkdownRichTextCompiler.escapeHTMLAttribute(allowedURL.absoluteString)
                if let title = link.title, !title.isEmpty {
                    let escapedTitle = MarkdownRichTextCompiler.escapeHTMLAttribute(title)
                    htmlParts.append("<a href=\"\(href)\" title=\"\(escapedTitle)\">")
                } else {
                    htmlParts.append("<a href=\"\(href)\">")
                }
            }

            let previousLink = activeLink
            if let allowedURL {
                activeLink = allowedURL
            }
            descendInto(link)
            activeLink = previousLink

            if let range = link.range {
                advanceRawToEnd(of: range)
            }
            if includeHTML, allowedURL != nil {
                htmlParts.append("</a>")
            }
        }

        mutating func visitImage(_ image: Image) {
            if let range = image.range {
                advanceRawToStart(of: range)
            }
            let altText = image.plainText
            if !altText.isEmpty {
                plainParts.append(altText)
                if includeAttributed {
                    appendStyledText(altText, isCode: false)
                }
                if includeHTML {
                    htmlParts.append(MarkdownRichTextCompiler.escapeHTML(altText))
                }
                plainUTF16Cursor += altText.utf16.count
            }
            if let range = image.range {
                advanceRawToEnd(of: range)
            }
        }

        mutating func visitInlineHTML(_ inlineHTML: InlineHTML) {
            let raw = inlineHTML.rawHTML
            if includeHTML {
                // Raw HTML is shown as text, never injected; quotes are escaped too so no
                // fragment of it can close an attribute in a consumer that re-wraps this HTML.
                htmlParts.append(MarkdownRichTextCompiler.escapeHTMLAttribute(raw))
            }
            plainParts.append(raw)
            if includeAttributed {
                appendStyledText(raw, isCode: false)
            }
            if buildOffsetMap {
                mapLiteralSpan(rendered: raw, range: inlineHTML.range)
            } else {
                plainUTF16Cursor += raw.utf16.count
            }
        }

        mutating func visitSoftBreak(_ softBreak: SoftBreak) {
            if let range = softBreak.range {
                advanceRawToStart(of: range)
            }
            if includeHTML {
                // A snippet's line breaks are content: plain text and the attributed string keep
                // the newline, so the pasteboard HTML must too. CommonMark renders a soft break as
                // a bare newline, which an HTML target collapses to a space and pastes the
                // snippet as one line; emit the hard-break form instead.
                htmlParts.append("<br />\n")
            }
            emitPlainAndAttributedSeparator("\n")
            if let range = softBreak.range {
                advanceRawToEnd(of: range)
            }
        }

        mutating func visitLineBreak(_ lineBreak: LineBreak) {
            if let range = lineBreak.range {
                advanceRawToStart(of: range)
            }
            if includeHTML {
                htmlParts.append("<br />\n")
            }
            emitPlainAndAttributedSeparator("\n")
            if let range = lineBreak.range {
                advanceRawToEnd(of: range)
            }
        }

        // MARK: - Helpers

        /// Visits block children, separating them in plain text by as many newlines as the source
        /// has line breaks between them: one for adjacent lines, two across a blank line, and so on.
        /// This keeps the line structure the pre-AST renderer preserved (`# A\n# B` stays two
        /// adjacent lines, a closing fence followed directly by text stays one line apart).
        /// `fallbackNewlines` applies only when cmark reports no source position.
        private mutating func visitBlockChildren(of parent: Markup, fallbackNewlines: Int) {
            var previous: Markup?
            for child in parent.children {
                if let previous {
                    let newlines: Int
                    if let previousEnd = contentEndLine(of: previous),
                       let nextStart = child.range?.lowerBound.line {
                        newlines = max(1, nextStart - previousEnd)
                    } else {
                        newlines = fallbackNewlines
                    }
                    emitPlainAndAttributedSeparator(String(repeating: "\n", count: newlines))
                }
                previous = child
                visit(child)
            }
        }

        /// The last source line holding content of `markup`. cmark extends a list's (and list
        /// item's) range over trailing blank lines, so containers are measured by their last
        /// descendant block instead.
        private func contentEndLine(of markup: Markup) -> Int? {
            var node = markup
            while node is ListItemContainer || node is ListItem || node is BlockQuote,
                  node.childCount > 0,
                  let last = node.child(at: node.childCount - 1) {
                node = last
            }
            return node.range?.upperBound.line ?? markup.range?.upperBound.line
        }

        private func isTightSingleParagraphInListItem(_ paragraph: Paragraph) -> Bool {
            guard let listItem = paragraph.parent as? ListItem else { return false }
            if listItem.childCount == 1 {
                return true
            }
            // Also unwrap the leading paragraph when followed directly by a nested list.
            if listItem.childCount == 2,
               paragraph.indexInParent == 0,
               let second = listItem.child(at: 1),
               second is UnorderedList || second is OrderedList {
                return true
            }
            return false
        }

        private func alignmentName(_ alignment: Table.ColumnAlignment) -> String {
            switch alignment {
            case .left:
                return "left"
            case .center:
                return "center"
            case .right:
                return "right"
            }
        }

        private func stripSingleTrailingNewline(_ text: String) -> String {
            if text.hasSuffix("\n") {
                return String(text.dropLast())
            }
            return text
        }

        private func currentBaseFont() -> NSFont {
            guard includeAttributed else { return bodyFont }
            if let level = activeHeadingLevel {
                let scale: CGFloat
                switch level {
                case 1: scale = 1.35
                case 2: scale = 1.25
                case 3: scale = 1.15
                case 4: scale = 1.08
                case 5: scale = 1.0
                default: scale = 0.92
                }
                return NSFont.systemFont(ofSize: round(bodyFont.pointSize * scale), weight: .bold)
            }
            if blockquoteDepth > 0 {
                return MarkdownRichTextCompiler.applyTraits([.italicFontMask], to: bodyFont)
            }
            return bodyFont
        }

        private mutating func emitPlainAndAttributedSeparator(_ separator: String) {
            plainParts.append(separator)
            plainUTF16Cursor += separator.utf16.count
            if includeAttributed {
                attributed.append(NSAttributedString(string: separator))
            }
        }

        private mutating func emitStructuralText(_ text: String, font: NSFont) {
            plainParts.append(text)
            plainUTF16Cursor += text.utf16.count
            if includeAttributed {
                let attrs = MarkdownRichTextCompiler.defaultAttributes(font: font, textColor: textColor)
                attributed.append(NSAttributedString(string: text, attributes: attrs))
            }
        }

        private mutating func appendStyledText(_ slice: String, isCode: Bool) {
            var runFont = isCode ? codeFont : currentBaseFont()
            var traits: NSFontTraitMask = []
            if strongDepth > 0 { traits.insert(.boldFontMask) }
            if emphasisDepth > 0 || blockquoteDepth > 0 { traits.insert(.italicFontMask) }
            if !traits.isEmpty {
                runFont = MarkdownRichTextCompiler.applyTraits(traits, to: runFont)
            }

            var attrs = MarkdownRichTextCompiler.defaultAttributes(font: runFont, textColor: textColor)
            if strikethroughDepth > 0 {
                attrs[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
            }
            if let activeLink {
                attrs[.link] = activeLink
            }
            if isCode {
                attrs[.backgroundColor] = NSColor.quaternaryLabelColor.withAlphaComponent(0.18)
            }
            attributed.append(NSAttributedString(string: slice, attributes: attrs))
        }

        // MARK: - Offset Map Projection

        private mutating func advanceRaw(to target: Int) {
            guard buildOffsetMap else { return }
            let clamped = min(max(target, rawCursor), rawUTF16.count)
            while rawCursor < clamped {
                normToPlain[rawCursor] = plainUTF16Cursor
                rawCursor += 1
            }
        }

        private mutating func advanceRawToStart(of range: SourceRange) {
            guard buildOffsetMap, let lineIndex else { return }
            let start = lineIndex.utf16Offset(for: range.lowerBound)
            advanceRaw(to: start)
        }

        private mutating func advanceRawToEnd(of range: SourceRange) {
            guard buildOffsetMap, let lineIndex else { return }
            let end = lineIndex.utf16Offset(for: range.upperBound)
            advanceRaw(to: end)
        }

        private mutating func mapTextOffsets(rendered: String, range: SourceRange?) {
            let renderedUnits = Array(rendered.utf16)
            guard let range, let lineIndex else {
                plainUTF16Cursor += renderedUnits.count
                return
            }
            let start = max(rawCursor, lineIndex.utf16Offset(for: range.lowerBound))
            let end = min(rawUTF16.count, max(start, lineIndex.utf16Offset(for: range.upperBound)))
            advanceRaw(to: start)

            if end - start == renderedUnits.count {
                for offset in 0..<renderedUnits.count {
                    normToPlain[start + offset] = plainUTF16Cursor + offset
                }
                rawCursor = end
                plainUTF16Cursor += renderedUnits.count
                return
            }

            var r = start
            var s = 0
            while s < renderedUnits.count {
                let target = renderedUnits[s]
                if r < end, rawUTF16[r] == target {
                    normToPlain[r] = plainUTF16Cursor
                    r += 1
                    plainUTF16Cursor += 1
                    s += 1
                } else if r + 1 < end,
                          rawUTF16[r] == 0x005C, // backslash escape
                          MarkdownRichTextCompiler.isASCIIPunctuation(rawUTF16[r + 1]),
                          rawUTF16[r + 1] == target {
                    normToPlain[r] = plainUTF16Cursor
                    normToPlain[r + 1] = plainUTF16Cursor
                    r += 2
                    plainUTF16Cursor += 1
                    s += 1
                } else if r < end,
                          rawUTF16[r] == 0x0026, // HTML entity
                          let entityEnd = MarkdownRichTextCompiler.findHTMLEntityEnd(
                              in: rawUTF16,
                              from: r,
                              limitEnd: end
                          ) {
                    while r < entityEnd {
                        normToPlain[r] = plainUTF16Cursor
                        r += 1
                    }
                    plainUTF16Cursor += 1
                    s += 1
                } else if r < end {
                    normToPlain[r] = plainUTF16Cursor
                    r += 1
                } else {
                    plainUTF16Cursor += 1
                    s += 1
                }
            }
            rawCursor = r
            advanceRaw(to: end)
        }

        private mutating func mapInlineCodeOffsets(code: String, range: SourceRange?) {
            let codeUnits = Array(code.utf16)
            guard let range, let lineIndex else {
                plainUTF16Cursor += codeUnits.count
                return
            }
            let start = max(rawCursor, lineIndex.utf16Offset(for: range.lowerBound))
            let end = min(rawUTF16.count, max(start, lineIndex.utf16Offset(for: range.upperBound)))
            advanceRaw(to: start)

            var r = start
            var tickCount = 0
            while r < end, rawUTF16[r] == 0x0060 {
                normToPlain[r] = plainUTF16Cursor
                r += 1
                tickCount += 1
            }

            let bodyEnd = max(r, end - tickCount)
            // CommonMark strips one leading and one trailing space if both exist.
            if bodyEnd - r == codeUnits.count + 2,
               rawUTF16[r] == 0x0020,
               rawUTF16[bodyEnd - 1] == 0x0020 {
                normToPlain[r] = plainUTF16Cursor
                r += 1
            }

            for unit in codeUnits {
                if r < bodyEnd, rawUTF16[r] == unit {
                    normToPlain[r] = plainUTF16Cursor
                    r += 1
                    plainUTF16Cursor += 1
                } else if r < bodyEnd, unit == 0x0020, rawUTF16[r] == 0x000A {
                    // CommonMark folds newlines inside inline code spans to spaces.
                    normToPlain[r] = plainUTF16Cursor
                    r += 1
                    plainUTF16Cursor += 1
                } else {
                    plainUTF16Cursor += 1
                }
            }
            rawCursor = r
            advanceRaw(to: end)
        }

        private mutating func mapCodeBlockOffsets(normalizedCode: String, range: SourceRange?) {
            let codeUnits = Array(normalizedCode.utf16)
            guard let range, let lineIndex else {
                plainUTF16Cursor += codeUnits.count
                return
            }
            let start = max(rawCursor, lineIndex.utf16Offset(for: range.lowerBound))
            let end = min(rawUTF16.count, max(start, lineIndex.utf16Offset(for: range.upperBound)))
            advanceRaw(to: start)

            var r = start
            // Skip opening fence line (``` or ~~~) if present.
            var leading = r
            while leading < end, rawUTF16[leading] == 0x0020 {
                leading += 1
            }
            if leading < end, rawUTF16[leading] == 0x0060 || rawUTF16[leading] == 0x007E {
                while r < end, rawUTF16[r] != 0x000A {
                    normToPlain[r] = plainUTF16Cursor
                    r += 1
                }
                if r < end, rawUTF16[r] == 0x000A {
                    normToPlain[r] = plainUTF16Cursor
                    r += 1
                }
            }

            var s = 0
            while s < codeUnits.count {
                if r < end, rawUTF16[r] == codeUnits[s] {
                    normToPlain[r] = plainUTF16Cursor
                    r += 1
                    plainUTF16Cursor += 1
                    s += 1
                } else if r < end {
                    normToPlain[r] = plainUTF16Cursor
                    r += 1
                } else {
                    plainUTF16Cursor += 1
                    s += 1
                }
            }
            rawCursor = r
            advanceRaw(to: end)
        }

        private mutating func mapLiteralSpan(rendered: String, range: SourceRange?) {
            let renderedUnits = Array(rendered.utf16)
            guard let range, let lineIndex else {
                plainUTF16Cursor += renderedUnits.count
                return
            }
            let start = max(rawCursor, lineIndex.utf16Offset(for: range.lowerBound))
            let end = min(rawUTF16.count, max(start, lineIndex.utf16Offset(for: range.upperBound)))
            advanceRaw(to: start)
            var r = start
            var s = 0
            while s < renderedUnits.count {
                if r < end, rawUTF16[r] == renderedUnits[s] {
                    normToPlain[r] = plainUTF16Cursor
                    r += 1
                    plainUTF16Cursor += 1
                    s += 1
                } else if r < end {
                    normToPlain[r] = plainUTF16Cursor
                    r += 1
                } else {
                    plainUTF16Cursor += 1
                    s += 1
                }
            }
            rawCursor = r
            advanceRaw(to: end)
        }
    }

    // MARK: - Formatting & Escaping Helpers

    private static func isASCIIPunctuation(_ unit: UInt16) -> Bool {
        (unit >= 0x0021 && unit <= 0x002F)
            || (unit >= 0x003A && unit <= 0x0040)
            || (unit >= 0x005B && unit <= 0x0060)
            || (unit >= 0x007B && unit <= 0x007E)
    }

    private static func findHTMLEntityEnd(in raw: [UInt16], from start: Int, limitEnd: Int) -> Int? {
        let limit = min(limitEnd, start + 12)
        guard start + 2 < limit else { return nil }
        for idx in (start + 2)..<limit {
            if raw[idx] == 0x003B { // ;
                return idx + 1
            }
            if raw[idx] == 0x0020 || raw[idx] == 0x0026 { // space or another &
                return nil
            }
        }
        return nil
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
