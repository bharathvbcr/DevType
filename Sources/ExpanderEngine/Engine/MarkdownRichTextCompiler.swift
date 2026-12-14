import AppKit
import Foundation

/// Compiles macro-resolved Markdown snippet text into rich pasteboard representations
/// (`.html`, `.rtf`, `.string`) and styled `NSAttributedString` for live editor preview.
///
/// Uses Foundation's native `AttributedString(markdown:options:)` for inline parsing (bold,
/// italic, links, inline code, strikethrough) combined with lightweight block parsing (unordered
/// and ordered lists, headings, blockquotes, paragraphs) and AppKit RTF export.
public enum MarkdownRichTextCompiler {

    public struct PreviewOutput {
        public let plainText: String
        public let attributedString: NSAttributedString
    }

    public struct CompiledOutput {
        public let html: Data
        public let rtf: Data
        public let plainText: String
        public let attributedString: NSAttributedString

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
        guard !text.isEmpty, !literalRanges.isEmpty else { return text }
        let ns = text as NSString
        let totalLength = ns.length
        let clamped = literalRanges
            .compactMap { range -> NSRange? in
                guard range.location >= 0, range.length > 0, range.location < totalLength else {
                    return nil
                }
                let safeLength = min(range.length, totalLength - range.location)
                return safeLength > 0 ? NSRange(location: range.location, length: safeLength) : nil
            }
            .sorted { $0.location < $1.location }

        guard !clamped.isEmpty else { return text }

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
        var cursor = 0
        for range in merged {
            if range.location > cursor {
                output += ns.substring(with: NSRange(location: cursor, length: range.location - cursor))
            }
            let literalPiece = ns.substring(with: range)
            output += escapeMarkdownString(literalPiece)
            cursor = range.location + range.length
        }
        if cursor < totalLength {
            output += ns.substring(with: NSRange(location: cursor, length: totalLength - cursor))
        }
        return output
    }

    public static func escapeMarkdownString(_ value: String) -> String {
        guard !value.isEmpty else { return value }
        let chars = Array(value)
        var escaped = ""
        escaped.reserveCapacity(value.count)
        for (index, ch) in chars.enumerated() {
            if escapableCharacters.contains(ch) || startsAutolink(chars, at: index) {
                escaped.append("\\")
            }
            escaped.append(ch)
        }
        return escaped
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

    /// Compiles `markdown` into clean plain text and styled `NSAttributedString` for live editor
    /// preview, skipping HTML and RTF serialization.
    public static func compilePreview(
        _ markdown: String,
        literalRanges: [NSRange] = [],
        baseFont: NSFont? = nil,
        textColor: NSColor? = nil
    ) -> PreviewOutput {
        let blocks = preparedBlocks(for: markdown, literalRanges: literalRanges)
        let rendered = renderStyledBlocks(
            blocks,
            baseFont: baseFont,
            textColor: textColor,
            includeHTML: false
        )
        return PreviewOutput(
            plainText: rendered.plainText,
            attributedString: rendered.attributed
        )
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
        let blocks = preparedBlocks(for: markdown, literalRanges: literalRanges)
        let rendered = renderStyledBlocks(
            blocks,
            baseFont: baseFont,
            textColor: textColor,
            includeHTML: true
        )
        let htmlData = Data(rendered.html.utf8)

        let fullRange = NSRange(location: 0, length: rendered.attributed.length)
        let rtfData = (try? rendered.attributed.data(
            from: fullRange,
            documentAttributes: [.documentType: NSAttributedString.DocumentType.rtf]
        )) ?? Data()

        return CompiledOutput(
            html: htmlData,
            rtf: rtfData,
            plainText: rendered.plainText,
            attributedString: rendered.attributed
        )
    }

    private struct RenderedBlocks {
        let attributed: NSAttributedString
        let plainText: String
        let html: String
    }

    private static func preparedBlocks(for markdown: String, literalRanges: [NSRange]) -> [Block] {
        let prepared = escapeMarkdownLiterals(in: markdown, literalRanges: literalRanges)
        let normalized = prepared
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        return parseBlocks(normalized)
    }

    private static func renderStyledBlocks(
        _ blocks: [Block],
        baseFont: NSFont?,
        textColor: NSColor?,
        includeHTML: Bool
    ) -> RenderedBlocks {
        let bodyFont = baseFont ?? NSFont.systemFont(ofSize: 13)
        let codeFont = NSFont.monospacedSystemFont(ofSize: max(10, bodyFont.pointSize - 1), weight: .regular)

        let attributed = NSMutableAttributedString()
        var htmlParts: [String] = []
        var plainParts: [String] = []

        for (index, block) in blocks.enumerated() {
            if index > 0 {
                attributed.append(NSAttributedString(string: "\n"))
                plainParts.append("\n")
            }

            switch block {
            case .paragraph(let lines):
                var paraHTML: [String] = []
                for (lineIdx, line) in lines.enumerated() {
                    if lineIdx > 0 {
                        attributed.append(NSAttributedString(string: "\n"))
                        plainParts.append("\n")
                    }
                    let inline = renderInline(
                        line,
                        baseFont: bodyFont,
                        codeFont: codeFont,
                        textColor: textColor,
                        includeHTML: includeHTML
                    )
                    attributed.append(inline.attributed)
                    plainParts.append(inline.plain)
                    if includeHTML {
                        paraHTML.append(inline.html)
                    }
                }
                if includeHTML {
                    htmlParts.append("<p>\(paraHTML.joined(separator: "<br>"))</p>")
                }

            case .heading(let level, let content):
                let scale: CGFloat = level == 1 ? 1.35 : (level == 2 ? 1.2 : 1.1)
                let headingFont = NSFont.systemFont(ofSize: round(bodyFont.pointSize * scale), weight: .bold)
                let inline = renderInline(
                    content,
                    baseFont: headingFont,
                    codeFont: codeFont,
                    textColor: textColor,
                    includeHTML: includeHTML
                )
                attributed.append(inline.attributed)
                plainParts.append(inline.plain)
                if includeHTML {
                    htmlParts.append("<h\(level)>\(inline.html)</h\(level)>")
                }

            case .unorderedList(let items):
                var itemHTMLs: [String] = []
                for (itemIdx, item) in items.enumerated() {
                    if itemIdx > 0 {
                        attributed.append(NSAttributedString(string: "\n"))
                        plainParts.append("\n")
                    }
                    let bulletAttrs = defaultAttributes(font: bodyFont, textColor: textColor)
                    attributed.append(NSAttributedString(string: "• ", attributes: bulletAttrs))
                    let inline = renderInline(
                        item,
                        baseFont: bodyFont,
                        codeFont: codeFont,
                        textColor: textColor,
                        includeHTML: includeHTML
                    )
                    attributed.append(inline.attributed)
                    plainParts.append("• " + inline.plain)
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
                    }
                    let prefix = "\(item.number). "
                    let prefixAttrs = defaultAttributes(font: bodyFont, textColor: textColor)
                    attributed.append(NSAttributedString(string: prefix, attributes: prefixAttrs))
                    let inline = renderInline(
                        item.text,
                        baseFont: bodyFont,
                        codeFont: codeFont,
                        textColor: textColor,
                        includeHTML: includeHTML
                    )
                    attributed.append(inline.attributed)
                    plainParts.append(prefix + inline.plain)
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
                    }
                    let inline = renderInline(
                        line,
                        baseFont: quoteFont,
                        codeFont: codeFont,
                        textColor: textColor,
                        includeHTML: includeHTML
                    )
                    attributed.append(inline.attributed)
                    plainParts.append(inline.plain)
                    if includeHTML {
                        quoteHTML.append(inline.html)
                    }
                }
                if includeHTML {
                    htmlParts.append("<blockquote><p>\(quoteHTML.joined(separator: "<br>"))</p></blockquote>")
                }

            case .blankLine:
                break
            }
        }

        return RenderedBlocks(
            attributed: attributed,
            plainText: plainParts.joined(),
            html: includeHTML ? htmlParts.joined() : ""
        )
    }

    // MARK: - Block parser

    private struct OrderedItem {
        let number: Int
        let text: String
    }

    private enum Block {
        case paragraph([String])
        case heading(Int, String)
        case unorderedList([String])
        case orderedList([OrderedItem])
        case blockquote([String])
        case blankLine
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
        includeHTML: Bool
    ) -> RenderedInline {
        guard let parsed = parseInlineMarkdown(line) else {
            let fallbackAttrs = defaultAttributes(font: baseFont, textColor: textColor)
            return RenderedInline(
                attributed: NSAttributedString(string: line, attributes: fallbackAttrs),
                html: includeHTML ? escapeHTML(line) : "",
                plain: line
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

        return RenderedInline(attributed: attributed, html: html, plain: plain)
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
