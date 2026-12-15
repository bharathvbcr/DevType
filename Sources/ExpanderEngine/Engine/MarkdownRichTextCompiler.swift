import AppKit
import Foundation

/// Compiles macro-resolved Markdown snippet text into rich pasteboard representations
/// (`.html`, `.rtf`, `.string`) and styled `NSAttributedString` for live editor preview.
///
/// Uses Foundation's native `AttributedString(markdown:options:)` for inline parsing (bold,
/// italic, links, inline code, strikethrough) combined with lightweight block parsing (unordered
/// and ordered lists, headings, blockquotes, paragraphs) and AppKit RTF export.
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
    /// contents, or generated values containing asterisks/brackets cannot break surrounding
    /// template formatting.
    private static let escapableCharacters: Set<Character> = [
        "\\", "*", "_", "`", "[", "]", "(", ")", "~"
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
                if escapableCharacters.contains(ch) || startsAutolink(chars, at: index) {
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

    /// Foundation's Markdown parser turns a bare `scheme://…` or `www.…` into a link (GFM
    /// autolinks), so a URL in the clipboard or a fill-in value would become a live link in the
    /// pasted rich text. Escaping the `:` of `://` and the `.` of `www.` stops both triggers
    /// while the parser still unescapes them, so the literal text and an authored link
    /// destination such as `[Open]({{clipboard}})` keep their exact characters. Only those two
    /// positions are escaped, so ordinary colons and periods stay untouched.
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

    // MARK: - Compilation

    /// Compiles `markdown` to clean plain text only, skipping `NSAttributedString`, font
    /// conversion, HTML, and RTF serialization.
    public static func compilePlainText(
        _ markdown: String,
        literalRanges: [NSRange] = []
    ) -> String {
        let blocks = preparedBlocks(for: markdown, literalRanges: literalRanges)
        var plainParts: [String] = []

        for (index, block) in blocks.enumerated() {
            if index > 0 {
                plainParts.append("\n")
            }

            switch block {
            case .paragraph(let lines):
                for (lineIdx, line) in lines.enumerated() {
                    if lineIdx > 0 {
                        plainParts.append("\n")
                    }
                    plainParts.append(renderInlinePlain(line))
                }

            case .heading(_, let content):
                plainParts.append(renderInlinePlain(content))

            case .unorderedList(let items):
                for (itemIdx, item) in items.enumerated() {
                    if itemIdx > 0 {
                        plainParts.append("\n")
                    }
                    plainParts.append("• " + renderInlinePlain(item))
                }

            case .orderedList(let items):
                for (itemIdx, item) in items.enumerated() {
                    if itemIdx > 0 {
                        plainParts.append("\n")
                    }
                    plainParts.append("\(item.number). " + renderInlinePlain(item.text))
                }

            case .blockquote(let lines):
                for (lineIdx, line) in lines.enumerated() {
                    if lineIdx > 0 {
                        plainParts.append("\n")
                    }
                    plainParts.append(renderInlinePlain(line))
                }

            case .blankLine:
                break
            }
        }

        return plainParts.joined()
    }

    /// Parses `markdown` into a pure-Swift `Sendable` block intermediate representation (IR)
    /// without touching AppKit fonts or colors. Safe to invoke on a background actor.
    public static func parseBlockIRs(
        _ markdown: String,
        literalRanges: [NSRange] = []
    ) -> [MarkdownBlockIR] {
        let blocks = preparedBlocks(for: markdown, literalRanges: literalRanges)
        return blocks.map { block in
            switch block {
            case .paragraph(let lines):
                return MarkdownBlockIR(kind: .paragraph(lines.map(parseInlineLineIR)))
            case .heading(let level, let content):
                return MarkdownBlockIR(kind: .heading(level: level, line: parseInlineLineIR(content)))
            case .unorderedList(let items):
                return MarkdownBlockIR(kind: .unorderedList(items.map(parseInlineLineIR)))
            case .orderedList(let items):
                return MarkdownBlockIR(kind: .orderedList(items.map {
                    MarkdownOrderedListItemIR(number: $0.number, line: parseInlineLineIR($0.text))
                }))
            case .blockquote(let lines):
                return MarkdownBlockIR(kind: .blockquote(lines.map(parseInlineLineIR)))
            case .blankLine:
                return MarkdownBlockIR(kind: .blankLine)
            }
        }
    }

    /// Parses `markdown` into a complete `Sendable` `MarkdownDocumentIR`.
    public static func parseDocumentIR(
        _ markdown: String,
        literalRanges: [NSRange] = []
    ) -> MarkdownDocumentIR {
        MarkdownDocumentIR(blocks: parseBlockIRs(markdown, literalRanges: literalRanges))
    }

    /// Renders a single `MarkdownBlockIR` into a styled `NSAttributedString` using AppKit fonts/colors.
    public static func renderAttributedString(
        for block: MarkdownBlockIR,
        baseFont: NSFont? = nil,
        textColor: NSColor? = nil
    ) -> NSAttributedString {
        let bodyFont = baseFont ?? NSFont.systemFont(ofSize: 13)
        let codeFont = NSFont.monospacedSystemFont(ofSize: max(10, bodyFont.pointSize - 1), weight: .regular)
        let attributed = NSMutableAttributedString()
        appendRenderedBlockIR(
            block,
            bodyFont: bodyFont,
            codeFont: codeFont,
            textColor: textColor,
            to: attributed
        )
        return attributed
    }

    /// Renders a sequence of `MarkdownBlockIR` values joined by `\n` into a styled `NSAttributedString`.
    public static func renderAttributedString(
        for blocks: [MarkdownBlockIR],
        baseFont: NSFont? = nil,
        textColor: NSColor? = nil
    ) -> NSAttributedString {
        let bodyFont = baseFont ?? NSFont.systemFont(ofSize: 13)
        let codeFont = NSFont.monospacedSystemFont(ofSize: max(10, bodyFont.pointSize - 1), weight: .regular)
        let attributed = NSMutableAttributedString()
        for (index, block) in blocks.enumerated() {
            if index > 0 {
                attributed.append(NSAttributedString(string: "\n"))
            }
            appendRenderedBlockIR(
                block,
                bodyFont: bodyFont,
                codeFont: codeFont,
                textColor: textColor,
                to: attributed
            )
        }
        return attributed
    }

    /// Renders a pre-parsed `MarkdownDocumentIR` into a `PreviewOutput` on the caller's thread.
    public static func renderPreview(
        from document: MarkdownDocumentIR,
        baseFont: NSFont? = nil,
        textColor: NSColor? = nil
    ) -> PreviewOutput {
        PreviewOutput(
            plainText: document.plainText,
            attributedString: renderAttributedString(
                for: document.blocks,
                baseFont: baseFont,
                textColor: textColor
            )
        )
    }

    /// Applies an incremental `MarkdownIncrementalUpdate` to `textStorage` on `@MainActor`,
    /// re-rendering only the changed blocks inside a single `beginEditing()`/`endEditing()` batch.
    /// Falls back to full replacement if `textStorage.length` has diverged from the cached snapshot.
    @MainActor
    @discardableResult
    public static func applyPreviewPatch(
        _ update: MarkdownIncrementalUpdate,
        to textStorage: NSTextStorage,
        baseFont: NSFont? = nil,
        textColor: NSColor? = nil
    ) -> MarkdownPatchOutcome {
        let patch = update.patch
        if textStorage.length != patch.expectedPreviousUTF16Length {
            let full = renderAttributedString(
                for: update.document.blocks,
                baseFont: baseFont,
                textColor: textColor
            )
            textStorage.setAttributedString(full)
            return .replacedFullDocument
        }

        if patch.isNoOp {
            return .noOp
        }

        let rangeEnd = patch.utf16Range.location + patch.utf16Range.length
        guard patch.utf16Range.location >= 0, rangeEnd <= textStorage.length else {
            let full = renderAttributedString(
                for: update.document.blocks,
                baseFont: baseFont,
                textColor: textColor
            )
            textStorage.setAttributedString(full)
            return .replacedFullDocument
        }

        let replacement = NSMutableAttributedString()
        if patch.leadingNewline {
            replacement.append(NSAttributedString(string: "\n"))
        }
        if !patch.replacementBlocks.isEmpty {
            replacement.append(
                renderAttributedString(
                    for: patch.replacementBlocks,
                    baseFont: baseFont,
                    textColor: textColor
                )
            )
        }
        if patch.trailingNewline {
            replacement.append(NSAttributedString(string: "\n"))
        }

        textStorage.beginEditing()
        textStorage.replaceCharacters(in: patch.utf16Range, with: replacement)
        textStorage.endEditing()
        return .patchedIncrementally
    }

    /// Compiles `markdown` into clean plain text and styled `NSAttributedString` for live editor
    /// preview, skipping HTML and RTF serialization.
    public static func compilePreview(
        _ markdown: String,
        literalRanges: [NSRange] = [],
        baseFont: NSFont? = nil,
        textColor: NSColor? = nil
    ) -> PreviewOutput {
        let document = parseDocumentIR(markdown, literalRanges: literalRanges)
        return renderPreview(from: document, baseFont: baseFont, textColor: textColor)
    }

    /// Computes the structural raw-to-plain UTF-16 offset map for `markdown` without mutating the
    /// source text or serializing RTF/HTML.
    public static func compileOffsetMap(
        _ markdown: String,
        literalRanges: [NSRange] = []
    ) -> UTF16OffsetMap {
        let prepared = preparedDocument(for: markdown, literalRanges: literalRanges)
        let normToPlain = buildNormalizedToPlainOffsetMap(prepared: prepared)
        return prepared.rawToNormalized.composed(with: normToPlain)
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
        let prepared = preparedDocument(for: markdown, literalRanges: literalRanges)
        let rendered = renderStyledBlocks(
            prepared.blocks,
            normalizedUTF16Length: prepared.normalizedUTF16Length,
            baseFont: baseFont,
            textColor: textColor,
            includeHTML: true,
            buildOffsetMap: true
        )
        let htmlData = Data(rendered.html.utf8)

        let fullRange = NSRange(location: 0, length: rendered.attributed.length)
        let rtfData = (try? rendered.attributed.data(
            from: fullRange,
            documentAttributes: [.documentType: NSAttributedString.DocumentType.rtf]
        )) ?? Data()

        let offsetMap = prepared.rawToNormalized.composed(
            with: rendered.normalizedToPlain ?? .identity(length: prepared.normalizedUTF16Length)
        )

        return CompiledOutput(
            html: htmlData,
            rtf: rtfData,
            plainText: rendered.plainText,
            attributedString: rendered.attributed,
            offsetMap: offsetMap
        )
    }

    private struct RenderedBlocks {
        let attributed: NSAttributedString
        let plainText: String
        let html: String
        let normalizedToPlain: UTF16OffsetMap?
    }

    private struct PreparedDocument {
        let blocks: [LocatedBlock]
        let normalizedUTF16Length: Int
        let rawToNormalized: UTF16OffsetMap
    }

    private static func preparedBlocks(for markdown: String, literalRanges: [NSRange]) -> [Block] {
        let prepared = escapeMarkdownLiterals(in: markdown, literalRanges: literalRanges)
        let normalized = prepared
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        return parseBlocks(normalized)
    }

    private static func preparedDocument(for markdown: String, literalRanges: [NSRange]) -> PreparedDocument {
        let (escaped, rawToEscaped) = escapeMarkdownLiteralsWithOffsetMap(in: markdown, literalRanges: literalRanges)
        let (normalized, escapedToNormalized) = normalizeLineEndingsWithOffsetMap(escaped)
        let blocks = parseLocatedBlocks(normalized)
        return PreparedDocument(
            blocks: blocks,
            normalizedUTF16Length: normalized.utf16.count,
            rawToNormalized: rawToEscaped.composed(with: escapedToNormalized)
        )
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

    private static func buildNormalizedToPlainOffsetMap(prepared: PreparedDocument) -> UTF16OffsetMap {
        var normToPlain = Array(repeating: 0, count: prepared.normalizedUTF16Length + 1)
        var plainOffset = 0

        for (index, block) in prepared.blocks.enumerated() {
            if index > 0 {
                plainOffset += 1
            }
            switch block {
            case .paragraph(let lines):
                for (lineIdx, line) in lines.enumerated() {
                    if lineIdx > 0 { plainOffset += 1 }
                    plainOffset = recordInlineLineMapping(
                        line: line,
                        prefixUTF16Length: 0,
                        plainOffset: plainOffset,
                        normToPlain: &normToPlain
                    )
                }

            case .heading(_, let line):
                plainOffset = recordInlineLineMapping(
                    line: line,
                    prefixUTF16Length: 0,
                    plainOffset: plainOffset,
                    normToPlain: &normToPlain
                )

            case .unorderedList(let items):
                for (itemIdx, item) in items.enumerated() {
                    if itemIdx > 0 { plainOffset += 1 }
                    plainOffset = recordInlineLineMapping(
                        line: item,
                        prefixUTF16Length: 2, // "• "
                        plainOffset: plainOffset,
                        normToPlain: &normToPlain
                    )
                }

            case .orderedList(let items):
                for (itemIdx, item) in items.enumerated() {
                    if itemIdx > 0 { plainOffset += 1 }
                    let prefixLen = "\(item.number). ".utf16.count
                    plainOffset = recordInlineLineMapping(
                        line: item.line,
                        prefixUTF16Length: prefixLen,
                        plainOffset: plainOffset,
                        normToPlain: &normToPlain
                    )
                }

            case .blockquote(let lines):
                for (lineIdx, line) in lines.enumerated() {
                    if lineIdx > 0 { plainOffset += 1 }
                    plainOffset = recordInlineLineMapping(
                        line: line,
                        prefixUTF16Length: 0,
                        plainOffset: plainOffset,
                        normToPlain: &normToPlain
                    )
                }

            case .blankLine(let lineStart, let lineEnd):
                for pos in lineStart...lineEnd where pos < normToPlain.count {
                    normToPlain[pos] = plainOffset
                }
            }
        }

        normToPlain[prepared.normalizedUTF16Length] = plainOffset
        return UTF16OffsetMap(mapping: normToPlain)
    }

    private static func recordInlineLineMapping(
        line: LocatedLine,
        prefixUTF16Length: Int,
        plainOffset: Int,
        normToPlain: inout [Int]
    ) -> Int {
        let parsed = parseInlineMarkdown(line.content)
        let inlineMap: [Int]
        let renderedUTF16Len: Int
        if let parsed {
            inlineMap = buildInlineUTF16Map(rawLine: line.content, parsed: parsed)
            renderedUTF16Len = String(parsed.characters).utf16.count
        } else {
            let len = line.content.utf16.count
            inlineMap = Array(0...len)
            renderedUTF16Len = len
        }
        return applyLineMapping(
            line: line,
            prefixUTF16Length: prefixUTF16Length,
            inlineMap: inlineMap,
            renderedUTF16Len: renderedUTF16Len,
            plainOffset: plainOffset,
            normToPlain: &normToPlain
        )
    }

    private static func applyLineMapping(
        line: LocatedLine,
        prefixUTF16Length: Int,
        inlineMap: [Int],
        renderedUTF16Len: Int,
        plainOffset: Int,
        normToPlain: inout [Int]
    ) -> Int {
        let contentPlainStart = plainOffset + prefixUTF16Length
        if line.lineStart < line.contentStart {
            if line.lineStart < normToPlain.count {
                normToPlain[line.lineStart] = plainOffset
            }
            if line.lineStart + 1 < line.contentStart {
                for pos in (line.lineStart + 1)..<line.contentStart where pos < normToPlain.count {
                    normToPlain[pos] = contentPlainStart
                }
            }
        }
        let contentLen = line.contentEnd - line.contentStart
        for offset in 0...contentLen {
            let normPos = line.contentStart + offset
            guard normPos < normToPlain.count else { break }
            let mapped = offset < inlineMap.count ? inlineMap[offset] : renderedUTF16Len
            normToPlain[normPos] = contentPlainStart + mapped
        }
        let linePlainEnd = contentPlainStart + renderedUTF16Len
        if line.contentEnd < line.lineEnd {
            for pos in (line.contentEnd + 1)...line.lineEnd where pos < normToPlain.count {
                normToPlain[pos] = linePlainEnd
            }
        }
        return linePlainEnd
    }

    private static func parseInlineLineIR(_ line: String) -> MarkdownInlineLineIR {
        guard let parsed = parseInlineMarkdown(line) else {
            let runs = line.isEmpty ? [] : [MarkdownInlineRun(text: line)]
            return MarkdownInlineLineIR(rawContent: line, plainText: line, runs: runs)
        }

        var runs: [MarkdownInlineRun] = []
        var plain = ""
        for run in parsed.runs {
            let slice = String(parsed[run.range].characters)
            guard !slice.isEmpty else { continue }
            plain += slice

            let intent = run.inlinePresentationIntent ?? []
            let link = run.link.flatMap { MarkdownLinkPolicy.isAllowed($0) ? $0 : nil }
            runs.append(
                MarkdownInlineRun(
                    text: slice,
                    isCode: intent.contains(.code),
                    isStrong: intent.contains(.stronglyEmphasized),
                    isEmphasized: intent.contains(.emphasized),
                    isStrikethrough: intent.contains(.strikethrough),
                    link: link
                )
            )
        }
        return MarkdownInlineLineIR(rawContent: line, plainText: plain, runs: runs)
    }

    private static func appendRenderedBlockIR(
        _ block: MarkdownBlockIR,
        bodyFont: NSFont,
        codeFont: NSFont,
        textColor: NSColor?,
        to attributed: NSMutableAttributedString
    ) {
        switch block.kind {
        case .paragraph(let lines):
            for (lineIdx, line) in lines.enumerated() {
                if lineIdx > 0 {
                    attributed.append(NSAttributedString(string: "\n"))
                }
                appendRenderedLineIR(
                    line,
                    baseFont: bodyFont,
                    codeFont: codeFont,
                    textColor: textColor,
                    to: attributed
                )
            }

        case .heading(let level, let line):
            let scale: CGFloat = level == 1 ? 1.35 : (level == 2 ? 1.2 : 1.1)
            let headingFont = NSFont.systemFont(ofSize: round(bodyFont.pointSize * scale), weight: .bold)
            appendRenderedLineIR(
                line,
                baseFont: headingFont,
                codeFont: codeFont,
                textColor: textColor,
                to: attributed
            )

        case .unorderedList(let items):
            let bulletAttrs = defaultAttributes(font: bodyFont, textColor: textColor)
            for (itemIdx, item) in items.enumerated() {
                if itemIdx > 0 {
                    attributed.append(NSAttributedString(string: "\n"))
                }
                attributed.append(NSAttributedString(string: "• ", attributes: bulletAttrs))
                appendRenderedLineIR(
                    item,
                    baseFont: bodyFont,
                    codeFont: codeFont,
                    textColor: textColor,
                    to: attributed
                )
            }

        case .orderedList(let items):
            let prefixAttrs = defaultAttributes(font: bodyFont, textColor: textColor)
            for (itemIdx, item) in items.enumerated() {
                if itemIdx > 0 {
                    attributed.append(NSAttributedString(string: "\n"))
                }
                let prefix = "\(item.number). "
                attributed.append(NSAttributedString(string: prefix, attributes: prefixAttrs))
                appendRenderedLineIR(
                    item.line,
                    baseFont: bodyFont,
                    codeFont: codeFont,
                    textColor: textColor,
                    to: attributed
                )
            }

        case .blockquote(let lines):
            let quoteFont = applyTraits([.italicFontMask], to: bodyFont)
            for (lineIdx, line) in lines.enumerated() {
                if lineIdx > 0 {
                    attributed.append(NSAttributedString(string: "\n"))
                }
                appendRenderedLineIR(
                    line,
                    baseFont: quoteFont,
                    codeFont: codeFont,
                    textColor: textColor,
                    to: attributed
                )
            }

        case .blankLine:
            break
        }
    }

    private static func appendRenderedLineIR(
        _ line: MarkdownInlineLineIR,
        baseFont: NSFont,
        codeFont: NSFont,
        textColor: NSColor?,
        to attributed: NSMutableAttributedString
    ) {
        for run in line.runs {
            var intent: InlinePresentationIntent = []
            if run.isCode { intent.insert(.code) }
            if run.isStrong { intent.insert(.stronglyEmphasized) }
            if run.isEmphasized { intent.insert(.emphasized) }
            if run.isStrikethrough { intent.insert(.strikethrough) }
            appendStyledRun(
                slice: run.text,
                intent: intent,
                link: run.link,
                baseFont: baseFont,
                codeFont: codeFont,
                textColor: textColor,
                to: attributed
            )
        }
    }

    private static func renderStyledBlocks(
        _ blocks: [LocatedBlock],
        normalizedUTF16Length: Int,
        baseFont: NSFont?,
        textColor: NSColor?,
        includeHTML: Bool,
        buildOffsetMap: Bool
    ) -> RenderedBlocks {
        let bodyFont = baseFont ?? NSFont.systemFont(ofSize: 13)
        let codeFont = NSFont.monospacedSystemFont(ofSize: max(10, bodyFont.pointSize - 1), weight: .regular)

        let attributed = NSMutableAttributedString()
        var htmlParts: [String] = []
        var plainParts: [String] = []
        var normToPlain = buildOffsetMap ? Array(repeating: 0, count: normalizedUTF16Length + 1) : []
        var plainOffset = 0

        for (index, block) in blocks.enumerated() {
            if index > 0 {
                attributed.append(NSAttributedString(string: "\n"))
                plainParts.append("\n")
                plainOffset += 1
            }

            switch block {
            case .paragraph(let lines):
                var paraHTML: [String] = []
                for (lineIdx, line) in lines.enumerated() {
                    if lineIdx > 0 {
                        attributed.append(NSAttributedString(string: "\n"))
                        plainParts.append("\n")
                        plainOffset += 1
                    }
                    let inline = renderInline(
                        line.content,
                        baseFont: bodyFont,
                        codeFont: codeFont,
                        textColor: textColor,
                        includeHTML: includeHTML,
                        buildOffsetMap: buildOffsetMap
                    )
                    attributed.append(inline.attributed)
                    plainParts.append(inline.plain)
                    if buildOffsetMap {
                        plainOffset = applyLineMapping(
                            line: line,
                            prefixUTF16Length: 0,
                            inlineMap: inline.inlineOffsetMap,
                            renderedUTF16Len: inline.plain.utf16.count,
                            plainOffset: plainOffset,
                            normToPlain: &normToPlain
                        )
                    }
                    if includeHTML {
                        paraHTML.append(inline.html)
                    }
                }
                if includeHTML {
                    htmlParts.append("<p>\(paraHTML.joined(separator: "<br>"))</p>")
                }

            case .heading(let level, let line):
                let scale: CGFloat = level == 1 ? 1.35 : (level == 2 ? 1.2 : 1.1)
                let headingFont = NSFont.systemFont(ofSize: round(bodyFont.pointSize * scale), weight: .bold)
                let inline = renderInline(
                    line.content,
                    baseFont: headingFont,
                    codeFont: codeFont,
                    textColor: textColor,
                    includeHTML: includeHTML,
                    buildOffsetMap: buildOffsetMap
                )
                attributed.append(inline.attributed)
                plainParts.append(inline.plain)
                if buildOffsetMap {
                    plainOffset = applyLineMapping(
                        line: line,
                        prefixUTF16Length: 0,
                        inlineMap: inline.inlineOffsetMap,
                        renderedUTF16Len: inline.plain.utf16.count,
                        plainOffset: plainOffset,
                        normToPlain: &normToPlain
                    )
                }
                if includeHTML {
                    htmlParts.append("<h\(level)>\(inline.html)</h\(level)>")
                }

            case .unorderedList(let items):
                var itemHTMLs: [String] = []
                for (itemIdx, item) in items.enumerated() {
                    if itemIdx > 0 {
                        attributed.append(NSAttributedString(string: "\n"))
                        plainParts.append("\n")
                        plainOffset += 1
                    }
                    let bulletAttrs = defaultAttributes(font: bodyFont, textColor: textColor)
                    attributed.append(NSAttributedString(string: "• ", attributes: bulletAttrs))
                    let inline = renderInline(
                        item.content,
                        baseFont: bodyFont,
                        codeFont: codeFont,
                        textColor: textColor,
                        includeHTML: includeHTML,
                        buildOffsetMap: buildOffsetMap
                    )
                    attributed.append(inline.attributed)
                    plainParts.append("• " + inline.plain)
                    if buildOffsetMap {
                        plainOffset = applyLineMapping(
                            line: item,
                            prefixUTF16Length: 2,
                            inlineMap: inline.inlineOffsetMap,
                            renderedUTF16Len: inline.plain.utf16.count,
                            plainOffset: plainOffset,
                            normToPlain: &normToPlain
                        )
                    }
                    if includeHTML {
                        itemHTMLs.append("<li>\(inline.html)</li>")
                    }
                }
                if includeHTML {
                    htmlParts.append("<ul>\(itemHTMLs.joined())</ul>")
                }

            case .orderedList(let items):
                var itemHTMLs: [String] = []
                for (itemIdx, item) in items.enumerated() {
                    if itemIdx > 0 {
                        attributed.append(NSAttributedString(string: "\n"))
                        plainParts.append("\n")
                        plainOffset += 1
                    }
                    let prefix = "\(item.number). "
                    let prefixAttrs = defaultAttributes(font: bodyFont, textColor: textColor)
                    attributed.append(NSAttributedString(string: prefix, attributes: prefixAttrs))
                    let inline = renderInline(
                        item.line.content,
                        baseFont: bodyFont,
                        codeFont: codeFont,
                        textColor: textColor,
                        includeHTML: includeHTML,
                        buildOffsetMap: buildOffsetMap
                    )
                    attributed.append(inline.attributed)
                    plainParts.append(prefix + inline.plain)
                    if buildOffsetMap {
                        plainOffset = applyLineMapping(
                            line: item.line,
                            prefixUTF16Length: prefix.utf16.count,
                            inlineMap: inline.inlineOffsetMap,
                            renderedUTF16Len: inline.plain.utf16.count,
                            plainOffset: plainOffset,
                            normToPlain: &normToPlain
                        )
                    }
                    if includeHTML {
                        itemHTMLs.append("<li>\(inline.html)</li>")
                    }
                }
                if includeHTML {
                    htmlParts.append("<ol>\(itemHTMLs.joined())</ol>")
                }

            case .blockquote(let lines):
                var quoteHTML: [String] = []
                let quoteFont = applyTraits([.italicFontMask], to: bodyFont)
                for (lineIdx, line) in lines.enumerated() {
                    if lineIdx > 0 {
                        attributed.append(NSAttributedString(string: "\n"))
                        plainParts.append("\n")
                        plainOffset += 1
                    }
                    let inline = renderInline(
                        line.content,
                        baseFont: quoteFont,
                        codeFont: codeFont,
                        textColor: textColor,
                        includeHTML: includeHTML,
                        buildOffsetMap: buildOffsetMap
                    )
                    attributed.append(inline.attributed)
                    plainParts.append(inline.plain)
                    if buildOffsetMap {
                        plainOffset = applyLineMapping(
                            line: line,
                            prefixUTF16Length: 0,
                            inlineMap: inline.inlineOffsetMap,
                            renderedUTF16Len: inline.plain.utf16.count,
                            plainOffset: plainOffset,
                            normToPlain: &normToPlain
                        )
                    }
                    if includeHTML {
                        quoteHTML.append(inline.html)
                    }
                }
                if includeHTML {
                    htmlParts.append("<blockquote><p>\(quoteHTML.joined(separator: "<br>"))</p></blockquote>")
                }

            case .blankLine(let lineStart, let lineEnd):
                if buildOffsetMap {
                    for pos in lineStart...lineEnd where pos < normToPlain.count {
                        normToPlain[pos] = plainOffset
                    }
                }
            }
        }

        if buildOffsetMap {
            normToPlain[normalizedUTF16Length] = plainOffset
        }

        return RenderedBlocks(
            attributed: attributed,
            plainText: plainParts.joined(),
            html: includeHTML ? htmlParts.joined() : "",
            normalizedToPlain: buildOffsetMap ? UTF16OffsetMap(mapping: normToPlain) : nil
        )
    }

    // MARK: - Block parser

    private struct OrderedItem {
        let number: Int
        let text: String
    }

    private struct LocatedLine {
        let content: String
        let lineStart: Int
        let contentStart: Int
        let contentEnd: Int
        let lineEnd: Int
    }

    private struct LocatedOrderedItem {
        let number: Int
        let line: LocatedLine
    }

    private enum LocatedBlock {
        case paragraph([LocatedLine])
        case heading(Int, LocatedLine)
        case unorderedList([LocatedLine])
        case orderedList([LocatedOrderedItem])
        case blockquote([LocatedLine])
        case blankLine(lineStart: Int, lineEnd: Int)
    }

    private enum Block {
        case paragraph([String])
        case heading(Int, String)
        case unorderedList([String])
        case orderedList([OrderedItem])
        case blockquote([String])
        case blankLine
    }

    private static func splitLinesWithUTF16Spans(_ text: String) -> [(line: String, start: Int, end: Int)] {
        guard !text.isEmpty else { return [] }
        let rawLines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var result: [(String, Int, Int)] = []
        result.reserveCapacity(rawLines.count)
        var offset = 0
        for rawLine in rawLines {
            let len = rawLine.utf16.count
            result.append((rawLine, offset, offset + len))
            offset += len + 1
        }
        return result
    }

    private static func parseLocatedBlocks(_ text: String) -> [LocatedBlock] {
        guard !text.isEmpty else { return [] }
        let lines = splitLinesWithUTF16Spans(text)
        var blocks: [LocatedBlock] = []
        var index = 0

        while index < lines.count {
            let entry = lines[index]
            let line = entry.line
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            if trimmed.isEmpty {
                blocks.append(.blankLine(lineStart: entry.start, lineEnd: entry.end))
                index += 1
                continue
            }

            if let heading = parseLocatedHeading(line, lineStart: entry.start, lineEnd: entry.end) {
                blocks.append(.heading(heading.level, heading.line))
                index += 1
                continue
            }

            if let firstItem = parseLocatedUnorderedListItem(line, lineStart: entry.start, lineEnd: entry.end) {
                var items = [firstItem]
                index += 1
                while index < lines.count,
                      let nextItem = parseLocatedUnorderedListItem(
                          lines[index].line, lineStart: lines[index].start, lineEnd: lines[index].end
                      ) {
                    items.append(nextItem)
                    index += 1
                }
                blocks.append(.unorderedList(items))
                continue
            }

            if let firstOrdered = parseLocatedOrderedListItem(line, lineStart: entry.start, lineEnd: entry.end) {
                var items = [firstOrdered]
                index += 1
                while index < lines.count,
                      let nextOrdered = parseLocatedOrderedListItem(
                          lines[index].line, lineStart: lines[index].start, lineEnd: lines[index].end
                      ) {
                    items.append(nextOrdered)
                    index += 1
                }
                blocks.append(.orderedList(items))
                continue
            }

            if let firstQuote = parseLocatedBlockquoteLine(line, lineStart: entry.start, lineEnd: entry.end) {
                var quoteLines = [firstQuote]
                index += 1
                while index < lines.count,
                      let nextQuote = parseLocatedBlockquoteLine(
                          lines[index].line, lineStart: lines[index].start, lineEnd: lines[index].end
                      ) {
                    quoteLines.append(nextQuote)
                    index += 1
                }
                blocks.append(.blockquote(quoteLines))
                continue
            }

            var paraLines = [LocatedLine(
                content: line,
                lineStart: entry.start,
                contentStart: entry.start,
                contentEnd: entry.end,
                lineEnd: entry.end
            )]
            index += 1
            while index < lines.count {
                let nextEntry = lines[index]
                let candidate = nextEntry.line
                if candidate.trimmingCharacters(in: .whitespaces).isEmpty
                    || parseHeading(candidate) != nil
                    || parseUnorderedListItem(candidate) != nil
                    || parseOrderedListItem(candidate) != nil
                    || parseBlockquoteLine(candidate) != nil {
                    break
                }
                paraLines.append(LocatedLine(
                    content: candidate,
                    lineStart: nextEntry.start,
                    contentStart: nextEntry.start,
                    contentEnd: nextEntry.end,
                    lineEnd: nextEntry.end
                ))
                index += 1
            }
            blocks.append(.paragraph(paraLines))
        }

        return blocks
    }

    private static func parseLocatedHeading(
        _ line: String,
        lineStart: Int,
        lineEnd: Int
    ) -> (level: Int, line: LocatedLine)? {
        let trimmed = line.drop(while: { $0 == " " })
        var hashes = 0
        var idx = trimmed.startIndex
        while idx < trimmed.endIndex, trimmed[idx] == "#", hashes < 3 {
            hashes += 1
            idx = trimmed.index(after: idx)
        }
        guard hashes > 0, idx < trimmed.endIndex, trimmed[idx] == " " else { return nil }
        let afterSpace = trimmed[trimmed.index(after: idx)...]
        let withoutLeadingWS = afterSpace.drop(while: { $0.isWhitespace })
        let content = String(afterSpace).trimmingCharacters(in: .whitespaces)
        let prefixUTF16 = line[..<withoutLeadingWS.startIndex].utf16.count
        let contentStart = min(lineEnd, lineStart + prefixUTF16)
        let contentEnd = min(lineEnd, contentStart + content.utf16.count)
        return (
            hashes,
            LocatedLine(
                content: content,
                lineStart: lineStart,
                contentStart: contentStart,
                contentEnd: contentEnd,
                lineEnd: lineEnd
            )
        )
    }

    private static func parseLocatedUnorderedListItem(
        _ line: String,
        lineStart: Int,
        lineEnd: Int
    ) -> LocatedLine? {
        guard let content = parseUnorderedListItem(line) else { return nil }
        let prefixUTF16 = line.utf16.count - content.utf16.count
        return LocatedLine(
            content: content,
            lineStart: lineStart,
            contentStart: lineStart + prefixUTF16,
            contentEnd: lineEnd,
            lineEnd: lineEnd
        )
    }

    private static func parseLocatedOrderedListItem(
        _ line: String,
        lineStart: Int,
        lineEnd: Int
    ) -> LocatedOrderedItem? {
        guard let item = parseOrderedListItem(line) else { return nil }
        let prefixUTF16 = line.utf16.count - item.text.utf16.count
        return LocatedOrderedItem(
            number: item.number,
            line: LocatedLine(
                content: item.text,
                lineStart: lineStart,
                contentStart: lineStart + prefixUTF16,
                contentEnd: lineEnd,
                lineEnd: lineEnd
            )
        )
    }

    private static func parseLocatedBlockquoteLine(
        _ line: String,
        lineStart: Int,
        lineEnd: Int
    ) -> LocatedLine? {
        guard let content = parseBlockquoteLine(line) else { return nil }
        let prefixUTF16 = line.utf16.count - content.utf16.count
        return LocatedLine(
            content: content,
            lineStart: lineStart,
            contentStart: lineStart + prefixUTF16,
            contentEnd: lineEnd,
            lineEnd: lineEnd
        )
    }

    private static func parseBlocks(_ text: String) -> [Block] {
        guard !text.isEmpty else { return [] }
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var blocks: [Block] = []
        var index = 0

        while index < lines.count {
            let line = lines[index]
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            if trimmed.isEmpty {
                blocks.append(.blankLine)
                index += 1
                continue
            }

            if let heading = parseHeading(line) {
                blocks.append(.heading(heading.level, heading.content))
                index += 1
                continue
            }

            if let firstItem = parseUnorderedListItem(line) {
                var items = [firstItem]
                index += 1
                while index < lines.count, let nextItem = parseUnorderedListItem(lines[index]) {
                    items.append(nextItem)
                    index += 1
                }
                blocks.append(.unorderedList(items))
                continue
            }

            if let firstOrdered = parseOrderedListItem(line) {
                var items = [firstOrdered]
                index += 1
                while index < lines.count, let nextOrdered = parseOrderedListItem(lines[index]) {
                    items.append(nextOrdered)
                    index += 1
                }
                blocks.append(.orderedList(items))
                continue
            }

            if let firstQuote = parseBlockquoteLine(line) {
                var quoteLines = [firstQuote]
                index += 1
                while index < lines.count, let nextQuote = parseBlockquoteLine(lines[index]) {
                    quoteLines.append(nextQuote)
                    index += 1
                }
                blocks.append(.blockquote(quoteLines))
                continue
            }

            var paraLines = [line]
            index += 1
            while index < lines.count {
                let candidate = lines[index]
                if candidate.trimmingCharacters(in: .whitespaces).isEmpty
                    || parseHeading(candidate) != nil
                    || parseUnorderedListItem(candidate) != nil
                    || parseOrderedListItem(candidate) != nil
                    || parseBlockquoteLine(candidate) != nil
                {
                    break
                }
                paraLines.append(candidate)
                index += 1
            }
            blocks.append(.paragraph(paraLines))
        }

        return blocks
    }

    private static func parseHeading(_ line: String) -> (level: Int, content: String)? {
        let trimmed = line.drop(while: { $0 == " " })
        var hashes = 0
        var idx = trimmed.startIndex
        while idx < trimmed.endIndex, trimmed[idx] == "#", hashes < 3 {
            hashes += 1
            idx = trimmed.index(after: idx)
        }
        guard hashes > 0, idx < trimmed.endIndex, trimmed[idx] == " " else { return nil }
        let content = String(trimmed[trimmed.index(after: idx)...]).trimmingCharacters(in: .whitespaces)
        return (hashes, content)
    }

    private static func parseUnorderedListItem(_ line: String) -> String? {
        let trimmed = line.drop(while: { $0 == " " || $0 == "\t" })
        guard let first = trimmed.first, first == "-" || first == "*" || first == "+" else {
            return nil
        }
        let afterMarker = trimmed.dropFirst()
        guard afterMarker.first == " " || afterMarker.first == "\t" else { return nil }
        return String(afterMarker.dropFirst())
    }

    private static func parseOrderedListItem(_ line: String) -> OrderedItem? {
        let trimmed = line.drop(while: { $0 == " " || $0 == "\t" })
        var digits = ""
        var idx = trimmed.startIndex
        while idx < trimmed.endIndex, trimmed[idx].isASCII, trimmed[idx].isNumber {
            digits.append(trimmed[idx])
            idx = trimmed.index(after: idx)
        }
        guard !digits.isEmpty, let number = Int(digits), idx < trimmed.endIndex, trimmed[idx] == "." else {
            return nil
        }
        let afterDot = trimmed.index(after: idx)
        guard afterDot < trimmed.endIndex, trimmed[afterDot] == " " || trimmed[afterDot] == "\t" else {
            return nil
        }
        let content = String(trimmed[trimmed.index(after: afterDot)...])
        return OrderedItem(number: number, text: content)
    }

    private static func parseBlockquoteLine(_ line: String) -> String? {
        let trimmed = line.drop(while: { $0 == " " })
        guard trimmed.first == ">" else { return nil }
        let rest = trimmed.dropFirst()
        if rest.first == " " {
            return String(rest.dropFirst())
        }
        return String(rest)
    }

    // MARK: - Inline parser (Foundation AttributedString)

    private static let inlineMarkdownOptions = AttributedString.MarkdownParsingOptions(
        allowsExtendedAttributes: false,
        interpretedSyntax: .inlineOnlyPreservingWhitespace,
        failurePolicy: .returnPartiallyParsedIfPossible
    )

    private struct RenderedInline {
        let attributed: NSAttributedString
        let html: String
        let plain: String
        let inlineOffsetMap: [Int]
    }

    private static func parseInlineMarkdown(_ line: String) -> AttributedString? {
        try? AttributedString(markdown: line, options: inlineMarkdownOptions)
    }

    private static func renderInlinePlain(_ line: String) -> String {
        guard let parsed = parseInlineMarkdown(line) else { return line }
        return String(parsed.characters)
    }

    private static func renderInline(
        _ line: String,
        baseFont: NSFont,
        codeFont: NSFont,
        textColor: NSColor?,
        includeHTML: Bool,
        buildOffsetMap: Bool = false
    ) -> RenderedInline {
        guard let parsed = parseInlineMarkdown(line) else {
            let fallbackAttrs = defaultAttributes(font: baseFont, textColor: textColor)
            let fallbackMap = buildOffsetMap ? Array(0...line.utf16.count) : []
            return RenderedInline(
                attributed: NSAttributedString(string: line, attributes: fallbackAttrs),
                html: includeHTML ? escapeHTML(line) : "",
                plain: line,
                inlineOffsetMap: fallbackMap
            )
        }

        let attributed = NSMutableAttributedString()
        var html = ""
        var plain = ""

        for run in parsed.runs {
            let slice = String(parsed[run.range].characters)
            guard !slice.isEmpty else { continue }
            plain += slice

            let intent = run.inlinePresentationIntent ?? []
            let link = run.link.flatMap { MarkdownLinkPolicy.isAllowed($0) ? $0 : nil }

            appendStyledRun(
                slice: slice,
                intent: intent,
                link: link,
                baseFont: baseFont,
                codeFont: codeFont,
                textColor: textColor,
                to: attributed
            )

            if includeHTML {
                html += renderHTMLRun(slice: slice, intent: intent, link: link)
            }
        }

        let offsetMap = buildOffsetMap ? buildInlineUTF16Map(rawLine: line, parsed: parsed) : []
        return RenderedInline(attributed: attributed, html: html, plain: plain, inlineOffsetMap: offsetMap)
    }

    /// Structurally aligns Foundation's parsed inline `AttributedString.runs` against the raw
    /// Markdown line in UTF-16 code units, without mutating the source text with sentinels.
    private static func buildInlineUTF16Map(rawLine: String, parsed: AttributedString) -> [Int] {
        let raw = Array(rawLine.utf16)
        var map = Array(repeating: 0, count: raw.count + 1)
        var r = 0
        var p = 0

        struct ParsedRun {
            let units: [UInt16]
            let isCode: Bool
            let link: URL?
        }

        let runs: [ParsedRun] = parsed.runs.compactMap { run in
            let slice = String(parsed[run.range].characters)
            guard !slice.isEmpty else { return nil }
            let intent = run.inlinePresentationIntent ?? []
            return ParsedRun(
                units: Array(slice.utf16),
                isCode: intent.contains(.code),
                link: run.link
            )
        }

        func advanceRaw(to target: Int) {
            let clamped = min(target, raw.count)
            while r < clamped {
                map[r] = p
                r += 1
            }
        }

        for (runIdx, run) in runs.enumerated() {
            let slice = run.units
            let nextLink = runIdx + 1 < runs.count ? runs[runIdx + 1].link : nil
            let exitingLink = run.link != nil && run.link != nextLink

            if run.isCode {
                // Skip any formatting/link opening delimiters before the code span's backticks.
                while r < raw.count, raw[r] != 0x0060, isInlineSyntaxDelimiter(raw[r]) {
                    map[r] = p
                    r += 1
                }
                if r < raw.count, raw[r] == 0x0060 {
                    var tickCount = 0
                    while r < raw.count, raw[r] == 0x0060 {
                        map[r] = p
                        r += 1
                        tickCount += 1
                    }
                    let codeBodyStart = r
                    let codeBodyEnd = findClosingBackticks(in: raw, from: codeBodyStart, count: tickCount) ?? raw.count
                    // CommonMark strips one leading and one trailing space if both exist and the
                    // span is not all spaces.
                    if codeBodyEnd - codeBodyStart == slice.count + 2,
                       raw[codeBodyStart] == 0x0020,
                       raw[codeBodyEnd - 1] == 0x0020 {
                        map[r] = p
                        r += 1
                    }
                    for unit in slice {
                        if r < codeBodyEnd, raw[r] == unit {
                            map[r] = p
                            r += 1
                            p += 1
                        } else {
                            p += 1
                        }
                    }
                    advanceRaw(to: min(raw.count, codeBodyEnd + tickCount))
                } else {
                    for unit in slice {
                        if r < raw.count, raw[r] == unit {
                            map[r] = p
                            r += 1
                            p += 1
                        } else {
                            p += 1
                        }
                    }
                }
            } else {
                var s = 0
                while s < slice.count {
                    let target = slice[s]
                    if r < raw.count, raw[r] == target {
                        map[r] = p
                        r += 1
                        p += 1
                        s += 1
                    } else if r + 1 < raw.count,
                              raw[r] == 0x005C,
                              isASCIIPunctuation(raw[r + 1]),
                              raw[r + 1] == target {
                        map[r] = p
                        r += 1
                        map[r] = p
                        r += 1
                        p += 1
                        s += 1
                    } else if r < raw.count,
                              raw[r] == 0x0026,
                              let entityEnd = findHTMLEntityEnd(in: raw, from: r) {
                        advanceRaw(to: entityEnd)
                        p += 1
                        s += 1
                    } else if r < raw.count, isInlineSyntaxDelimiter(raw[r]) {
                        map[r] = p
                        r += 1
                    } else if let ahead = findUnitAhead(target, in: raw, from: r, limit: 32) {
                        advanceRaw(to: ahead)
                        map[r] = p
                        r += 1
                        p += 1
                        s += 1
                    } else {
                        p += 1
                        s += 1
                    }
                }
            }

            if exitingLink {
                if let destEnd = findLinkDestinationEnd(in: raw, from: r) {
                    advanceRaw(to: destEnd)
                } else if r < raw.count, raw[r] == 0x003E {
                    // Closing `>` of an `<https://...>` autolink.
                    map[r] = p
                    r += 1
                }
            }
        }

        advanceRaw(to: raw.count)
        map[raw.count] = p
        return map
    }

    private static func isInlineSyntaxDelimiter(_ unit: UInt16) -> Bool {
        switch unit {
        case 0x002A, // *
             0x005F, // _
             0x007E, // ~
             0x005B, // [
             0x005D, // ]
             0x003C, // <
             0x003E, // >
             0x005C, // \
             0x0060: // `
            return true
        default:
            return false
        }
    }

    private static func isASCIIPunctuation(_ unit: UInt16) -> Bool {
        (unit >= 0x0021 && unit <= 0x002F)
            || (unit >= 0x003A && unit <= 0x0040)
            || (unit >= 0x005B && unit <= 0x0060)
            || (unit >= 0x007B && unit <= 0x007E)
    }

    private static func findClosingBackticks(in raw: [UInt16], from start: Int, count: Int) -> Int? {
        var i = start
        while i < raw.count {
            if raw[i] == 0x0060 {
                let runStart = i
                while i < raw.count, raw[i] == 0x0060 {
                    i += 1
                }
                if i - runStart == count {
                    return runStart
                }
            } else {
                i += 1
            }
        }
        return nil
    }

    private static func findHTMLEntityEnd(in raw: [UInt16], from start: Int) -> Int? {
        let limit = min(raw.count, start + 12)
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

    private static func findUnitAhead(_ target: UInt16, in raw: [UInt16], from start: Int, limit: Int) -> Int? {
        let end = min(raw.count, start + limit)
        var i = start
        while i < end {
            if raw[i] == target {
                return i
            }
            i += 1
        }
        return nil
    }

    /// If `raw[start...]` has optional closing emphasis delimiters (`*`, `_`, `~`) followed by
    /// `](destination)`, returns the UTF-16 index immediately after the matching closing `)`.
    private static func findLinkDestinationEnd(in raw: [UInt16], from start: Int) -> Int? {
        var i = start
        while i < raw.count, raw[i] == 0x002A || raw[i] == 0x005F || raw[i] == 0x007E {
            i += 1
        }
        guard i + 1 < raw.count, raw[i] == 0x005D, raw[i + 1] == 0x0028 else {
            return nil
        }
        i += 2 // skip `](`
        var depth = 1
        while i < raw.count, depth > 0 {
            if raw[i] == 0x005C, i + 1 < raw.count {
                i += 2
                continue
            }
            if raw[i] == 0x0028 {
                depth += 1
            } else if raw[i] == 0x0029 {
                depth -= 1
            }
            i += 1
        }
        return depth == 0 ? i : nil
    }

    private static func appendStyledRun(
        slice: String,
        intent: InlinePresentationIntent,
        link: URL?,
        baseFont: NSFont,
        codeFont: NSFont,
        textColor: NSColor?,
        to attributed: NSMutableAttributedString
    ) {
        let isCode = intent.contains(.code)
        let isStrong = intent.contains(.stronglyEmphasized)
        let isEmph = intent.contains(.emphasized)
        let isStrike = intent.contains(.strikethrough)

        var runFont = isCode ? codeFont : baseFont
        var traits: NSFontTraitMask = []
        if isStrong { traits.insert(.boldFontMask) }
        if isEmph { traits.insert(.italicFontMask) }
        if !traits.isEmpty {
            runFont = applyTraits(traits, to: runFont)
        }

        var attrs = defaultAttributes(font: runFont, textColor: textColor)
        if isStrike {
            attrs[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
        }
        if let link {
            attrs[.link] = link
        }
        if isCode {
            attrs[.backgroundColor] = NSColor.quaternaryLabelColor.withAlphaComponent(0.18)
        }
        attributed.append(NSAttributedString(string: slice, attributes: attrs))
    }

    private static func renderHTMLRun(
        slice: String,
        intent: InlinePresentationIntent,
        link: URL?
    ) -> String {
        var pieceHTML = escapeHTML(slice)
        if intent.contains(.code) {
            pieceHTML = "<code>\(pieceHTML)</code>"
        }
        if intent.contains(.strikethrough) {
            pieceHTML = "<del>\(pieceHTML)</del>"
        }
        if intent.contains(.emphasized) {
            pieceHTML = "<em>\(pieceHTML)</em>"
        }
        if intent.contains(.stronglyEmphasized) {
            pieceHTML = "<strong>\(pieceHTML)</strong>"
        }
        if let link {
            let href = escapeHTMLAttribute(link.absoluteString)
            pieceHTML = "<a href=\"\(href)\">\(pieceHTML)</a>"
        }
        return pieceHTML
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
