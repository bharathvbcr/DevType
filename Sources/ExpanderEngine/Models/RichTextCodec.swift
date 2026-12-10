import AppKit
import Foundation

/// Pure-AppKit RTF / HTML / Markdown codec and HTML sanitizer for rich-text snippets.
///
/// Centralizing serialization and sanitization here ensures:
/// - `SnippetModel` stores standard RTF bytes (`richTextRTFData`) while keeping `replacementText`
///   as the plain-text fallback.
/// - `PasteboardBroker` publishes `.rtf`, `.html`, and `.string` together so rich-text apps
///   receive styling/hyperlinks and plain-text apps (terminals, code editors) consume `.string`.
/// - `EspansoImporter` converts `html:` and `markdown:` matches without invoking WebKit, so
///   external image fetches or scripts can never execute during import.
public enum RichTextCodec {

    /// Default body font used when converting imported HTML/Markdown or initializing rich text.
    public static var defaultFont: NSFont {
        NSFont.systemFont(ofSize: 13)
    }

    // MARK: - RTF

    /// Archives an `NSAttributedString` into standard RTF data (excluding inline attachments).
    public static func encodeRTF(_ attributed: NSAttributedString) -> Data? {
        guard attributed.length > 0 else { return nil }
        let sanitized = strippingAttachments(from: attributed)
        let range = NSRange(location: 0, length: sanitized.length)
        return try? sanitized.data(
            from: range,
            documentAttributes: [.documentType: NSAttributedString.DocumentType.rtf]
        )
    }

    /// Decodes RTF data back into an `NSAttributedString`.
    public static func decodeRTF(_ data: Data) -> NSAttributedString? {
        guard !data.isEmpty else { return nil }
        return NSAttributedString(rtf: data, documentAttributes: nil)
    }

    /// Encodes an `NSAttributedString` into UTF-8 HTML data suitable for `NSPasteboard.PasteboardType.html`.
    public static func encodeHTML(_ attributed: NSAttributedString) -> Data? {
        guard attributed.length > 0 else { return nil }
        let range = NSRange(location: 0, length: attributed.length)
        return try? attributed.data(
            from: range,
            documentAttributes: [
                .documentType: NSAttributedString.DocumentType.html,
                .characterEncoding: String.Encoding.utf8.rawValue
            ]
        )
    }

    /// Builds the ordered pasteboard representations for a text expansion.
    ///
    /// When `rtfData` is present and valid, publishes `.rtf`, `.html`, and `.string` so rich-text
    /// targets receive formatted text and hyperlinks while plain-text targets consume `.string`.
    /// Otherwise publishes `.string` only.
    public static func pasteboardRepresentations(
        plainText: String,
        rtfData: Data?
    ) -> [(NSPasteboard.PasteboardType, Data)] {
        let stringData = Data(plainText.utf8)
        guard let rtfData, !rtfData.isEmpty else {
            return [(.string, stringData)]
        }
        var representations: [(NSPasteboard.PasteboardType, Data)] = [
            (.rtf, rtfData)
        ]
        if let attributed = decodeRTF(rtfData), let htmlData = encodeHTML(attributed), !htmlData.isEmpty {
            representations.append((.html, htmlData))
        }
        representations.append((.string, stringData))
        return representations
    }

    /// Removes any `NSTextAttachment` attributes so inline RTFD images cannot sneak into RTF storage.
    public static func strippingAttachments(from attributed: NSAttributedString) -> NSAttributedString {
        let mutable = NSMutableAttributedString(attributedString: attributed)
        let fullRange = NSRange(location: 0, length: mutable.length)
        mutable.removeAttribute(.attachment, range: fullRange)
        return mutable
    }

    // MARK: - HTML Sanitization & Conversion (Zero-WebKit)

    private static let blockedBlockTagRegex = try? NSRegularExpression(
        pattern: "<(script|style|iframe|object|embed|svg|video|audio|noscript)\\b[^>]*>[\\s\\S]*?</\\1\\s*>",
        options: [.caseInsensitive]
    )

    private static let blockedVoidTagRegex = try? NSRegularExpression(
        pattern: "<(img|link|meta|source|script|style|iframe|object|embed|svg|video|audio|base|form|input|button)\\b[^>]*>",
        options: [.caseInsensitive]
    )

    private static let eventHandlerAttrRegex = try? NSRegularExpression(
        pattern: "\\s+on[a-z]+\\s*=\\s*(\"[^\"]*\"|'[^']*'|[^\\s>]+)",
        options: [.caseInsensitive]
    )

    private static let javascriptURLRegex = try? NSRegularExpression(
        pattern: "(href|src)\\s*=\\s*(\"\\s*javascript:[^\"]*\"|'\\s*javascript:[^']*'|javascript:[^\\s>]+)",
        options: [.caseInsensitive]
    )

    private static let cssURLRegex = try? NSRegularExpression(
        pattern: "url\\s*\\([^)]*\\)",
        options: [.caseInsensitive]
    )

    private static let htmlTagRegex = try? NSRegularExpression(
        pattern: "<(/?)([a-zA-Z0-9]+)([^>]*)>",
        options: []
    )

    /// Strips active content, external resource loaders, event handlers, and `javascript:` URLs
    /// from an HTML payload before parsing.
    public static func sanitizeHTML(_ html: String) -> String {
        var result = html
        func replace(_ regex: NSRegularExpression?, with template: String) {
            guard let regex else { return }
            let range = NSRange(location: 0, length: (result as NSString).length)
            result = regex.stringByReplacingMatches(in: result, options: [], range: range, withTemplate: template)
        }
        replace(blockedBlockTagRegex, with: "")
        replace(blockedVoidTagRegex, with: "")
        replace(eventHandlerAttrRegex, with: "")
        replace(javascriptURLRegex, with: "")
        replace(cssURLRegex, with: "")
        return result
    }

    /// Converts an HTML string into an `NSAttributedString` without invoking WebKit.
    ///
    /// Always runs `sanitizeHTML` first so scripts, external images, stylesheets, and iframes are
    /// stripped before parsing. Supports bold, italic, underline, strikethrough, code, headings,
    /// paragraphs, line breaks, lists, hyperlinks (`http://`, `https://`, `mailto:`), and inline
    /// `style` color/font-size/font-weight/font-style/text-decoration declarations.
    public static func attributedString(fromSanitizedHTML rawHTML: String) -> NSAttributedString? {
        let html = sanitizeHTML(rawHTML)
        guard let tagRegex = htmlTagRegex else { return nil }

        let nsHTML = html as NSString
        let matches = tagRegex.matches(in: html, options: [], range: NSRange(location: 0, length: nsHTML.length))

        struct StyleFrame {
            let tag: String
            var isBold: Bool
            var isItalic: Bool
            var isUnderline: Bool
            var isStrikethrough: Bool
            var isCode: Bool
            var fontSize: CGFloat
            var textColor: NSColor?
            var linkURL: URL?
        }

        let baseSize = defaultFont.pointSize
        var stack: [StyleFrame] = [
            StyleFrame(
                tag: "root",
                isBold: false,
                isItalic: false,
                isUnderline: false,
                isStrikethrough: false,
                isCode: false,
                fontSize: baseSize,
                textColor: nil,
                linkURL: nil
            )
        ]

        let output = NSMutableAttributedString()
        var cursor = 0

        func currentAttributes() -> [NSAttributedString.Key: Any] {
            let top = stack.last!
            var font: NSFont
            if top.isCode {
                font = NSFont.monospacedSystemFont(ofSize: top.fontSize, weight: top.isBold ? .bold : .regular)
            } else {
                font = NSFont.systemFont(ofSize: top.fontSize, weight: top.isBold ? .bold : .regular)
            }
            if top.isItalic {
                font = NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask)
            }
            var attrs: [NSAttributedString.Key: Any] = [.font: font]
            if let color = top.textColor {
                attrs[.foregroundColor] = color
            }
            if top.isUnderline {
                attrs[.underlineStyle] = NSUnderlineStyle.single.rawValue
            }
            if top.isStrikethrough {
                attrs[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
            }
            if let link = top.linkURL {
                attrs[.link] = link
            }
            return attrs
        }

        func appendText(_ raw: String) {
            let decoded = decodeHTMLEntities(raw)
            guard !decoded.isEmpty else { return }
            output.append(NSAttributedString(string: decoded, attributes: currentAttributes()))
        }

        for match in matches {
            let tagRange = match.range
            if tagRange.location > cursor {
                let textSlice = nsHTML.substring(with: NSRange(location: cursor, length: tagRange.location - cursor))
                appendText(textSlice)
            }
            cursor = tagRange.location + tagRange.length

            let isClosing = nsHTML.substring(with: match.range(at: 1)) == "/"
            let tagName = nsHTML.substring(with: match.range(at: 2)).lowercased()
            let attrString = nsHTML.substring(with: match.range(at: 3))

            if isClosing {
                if ["p", "div", "h1", "h2", "h3", "h4", "h5", "h6", "li", "blockquote"].contains(tagName) {
                    if output.length > 0 && !output.string.hasSuffix("\n") {
                        output.append(NSAttributedString(string: "\n", attributes: currentAttributes()))
                    }
                }
                if let idx = stack.lastIndex(where: { $0.tag == tagName }), idx > 0 {
                    stack.removeSubrange(idx...)
                }
                continue
            }

            if tagName == "br" {
                output.append(NSAttributedString(string: "\n", attributes: currentAttributes()))
                continue
            }

            if tagName == "li" {
                if output.length > 0 && !output.string.hasSuffix("\n") {
                    output.append(NSAttributedString(string: "\n", attributes: currentAttributes()))
                }
                output.append(NSAttributedString(string: "• ", attributes: currentAttributes()))
            }

            let isSelfClosing = attrString.trimmingCharacters(in: .whitespaces).hasSuffix("/")
            if isSelfClosing { continue }

            var frame = stack.last!
            frame = StyleFrame(
                tag: tagName,
                isBold: frame.isBold,
                isItalic: frame.isItalic,
                isUnderline: frame.isUnderline,
                isStrikethrough: frame.isStrikethrough,
                isCode: frame.isCode,
                fontSize: frame.fontSize,
                textColor: frame.textColor,
                linkURL: frame.linkURL
            )

            switch tagName {
            case "b", "strong":
                frame.isBold = true
            case "i", "em":
                frame.isItalic = true
            case "u", "ins":
                frame.isUnderline = true
            case "s", "strike", "del":
                frame.isStrikethrough = true
            case "code", "pre", "kbd":
                frame.isCode = true
            case "h1":
                frame.isBold = true; frame.fontSize = 22
            case "h2":
                frame.isBold = true; frame.fontSize = 18
            case "h3":
                frame.isBold = true; frame.fontSize = 15
            case "h4", "h5", "h6":
                frame.isBold = true; frame.fontSize = 14
            case "a":
                if let href = extractHTMLAttribute("href", from: attrString),
                   let url = safeLinkURL(from: href) {
                    frame.linkURL = url
                }
            default:
                break
            }

            if let style = extractHTMLAttribute("style", from: attrString) {
                applyInlineCSS(style, to: &frame.isBold, isItalic: &frame.isItalic, isUnderline: &frame.isUnderline, fontSize: &frame.fontSize, textColor: &frame.textColor)
            }

            stack.append(frame)
        }

        if cursor < nsHTML.length {
            appendText(nsHTML.substring(from: cursor))
        }

        // Trim a single trailing newline introduced by a closing block tag like </p>.
        if output.string.hasSuffix("\n") && !rawHTML.hasSuffix("\n") {
            output.deleteCharacters(in: NSRange(location: output.length - 1, length: 1))
        }

        return output.length > 0 ? output : nil
    }

    // MARK: - Markdown Conversion

    /// Converts a Markdown string into an `NSAttributedString` with AppKit font, link, and heading attributes.
    public static func attributedString(fromMarkdown markdown: String) -> NSAttributedString? {
        guard !markdown.isEmpty else { return nil }
        let lines = markdown.components(separatedBy: "\n")
        let result = NSMutableAttributedString()

        for (index, rawLine) in lines.enumerated() {
            if index > 0 {
                result.append(NSAttributedString(string: "\n", attributes: [.font: defaultFont]))
            }
            var line = rawLine
            var headingSize: CGFloat? = nil
            if line.hasPrefix("### ") {
                line = String(line.dropFirst(4))
                headingSize = 15
            } else if line.hasPrefix("## ") {
                line = String(line.dropFirst(3))
                headingSize = 18
            } else if line.hasPrefix("# ") {
                line = String(line.dropFirst(2))
                headingSize = 22
            }

            let baseFont = headingSize.map { NSFont.systemFont(ofSize: $0, weight: .bold) } ?? defaultFont
            if let parsed = try? AttributedString(
                markdown: line,
                options: AttributedString.MarkdownParsingOptions(
                    interpretedSyntax: .inlineOnlyPreservingWhitespace
                )
            ) {
                let nsLine = convertFoundationAttributedString(parsed, baseFont: baseFont, isHeading: headingSize != nil)
                result.append(nsLine)
            } else {
                result.append(NSAttributedString(string: line, attributes: [.font: baseFont]))
            }
        }

        return result.length > 0 ? result : nil
    }

    private static func convertFoundationAttributedString(
        _ source: AttributedString,
        baseFont: NSFont,
        isHeading: Bool
    ) -> NSAttributedString {
        let output = NSMutableAttributedString()
        for run in source.runs {
            let slice = String(source[run.range].characters)
            guard !slice.isEmpty else { continue }

            let intent = run.inlinePresentationIntent ?? []
            let isBold = isHeading || intent.contains(.stronglyEmphasized)
            let isItalic = intent.contains(.emphasized)
            let isCode = intent.contains(.code)
            let isStrike = intent.contains(.strikethrough)

            var font: NSFont
            if isCode {
                font = NSFont.monospacedSystemFont(ofSize: baseFont.pointSize, weight: isBold ? .bold : .regular)
            } else {
                font = NSFont.systemFont(ofSize: baseFont.pointSize, weight: isBold ? .bold : .regular)
            }
            if isItalic {
                font = NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask)
            }

            var attrs: [NSAttributedString.Key: Any] = [.font: font]
            if isStrike {
                attrs[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
            }
            if let url = run.link, isSafeLinkScheme(url) {
                attrs[.link] = url
            }
            output.append(NSAttributedString(string: slice, attributes: attrs))
        }
        return output
    }

    // MARK: - Helpers

    /// Accepts only safe hyperlink schemes (`http`, `https`, `mailto`).
    public static func safeLinkURL(from raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let url = URL(string: trimmed), isSafeLinkScheme(url) else {
            return nil
        }
        return url
    }

    private static func isSafeLinkScheme(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased() else { return false }
        return scheme == "http" || scheme == "https" || scheme == "mailto"
    }

    private static func extractHTMLAttribute(_ name: String, from attrs: String) -> String? {
        let pattern = "(?:^|\\s)\(NSRegularExpression.escapedPattern(for: name))\\s*=\\s*(?:\"([^\"]*)\"|'([^']*)'|([^\\s>]+))"
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return nil
        }
        let ns = attrs as NSString
        guard let match = regex.firstMatch(in: attrs, options: [], range: NSRange(location: 0, length: ns.length)) else {
            return nil
        }
        for idx in 1...3 {
            let r = match.range(at: idx)
            if r.location != NSNotFound {
                return decodeHTMLEntities(ns.substring(with: r))
            }
        }
        return nil
    }

    private static func applyInlineCSS(
        _ style: String,
        to isBold: inout Bool,
        isItalic: inout Bool,
        isUnderline: inout Bool,
        fontSize: inout CGFloat,
        textColor: inout NSColor?
    ) {
        for decl in style.split(separator: ";") {
            let parts = decl.split(separator: ":", maxSplits: 1)
            guard parts.count == 2 else { continue }
            let prop = parts[0].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let val = parts[1].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            switch prop {
            case "font-weight":
                if val == "bold" || val == "bolder" || (Int(val) ?? 0) >= 600 {
                    isBold = true
                }
            case "font-style":
                if val == "italic" || val == "oblique" {
                    isItalic = true
                }
            case "text-decoration", "text-decoration-line":
                if val.contains("underline") {
                    isUnderline = true
                }
            case "font-size":
                let digits = val.replacingOccurrences(of: "px", with: "")
                    .replacingOccurrences(of: "pt", with: "")
                    .trimmingCharacters(in: .whitespaces)
                if let parsed = Double(digits), parsed >= 8, parsed <= 72 {
                    fontSize = CGFloat(parsed)
                }
            case "color":
                if let color = parseCSSColor(val) {
                    textColor = color
                }
            default:
                break
            }
        }
    }

    private static func parseCSSColor(_ value: String) -> NSColor? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if trimmed.hasPrefix("#") {
            let hex = String(trimmed.dropFirst())
            if hex.count == 6, let rgb = UInt32(hex, radix: 16) {
                let r = CGFloat((rgb >> 16) & 0xFF) / 255.0
                let g = CGFloat((rgb >> 8) & 0xFF) / 255.0
                let b = CGFloat(rgb & 0xFF) / 255.0
                return NSColor(srgbRed: r, green: g, blue: b, alpha: 1.0)
            }
            if hex.count == 3, let rgb = UInt32(hex, radix: 16) {
                let r = CGFloat(((rgb >> 8) & 0xF) * 17) / 255.0
                let g = CGFloat(((rgb >> 4) & 0xF) * 17) / 255.0
                let b = CGFloat((rgb & 0xF) * 17) / 255.0
                return NSColor(srgbRed: r, green: g, blue: b, alpha: 1.0)
            }
        }
        switch trimmed {
        case "red": return .systemRed
        case "blue": return .systemBlue
        case "green": return .systemGreen
        case "orange": return .systemOrange
        case "purple": return .systemPurple
        case "gray", "grey": return .systemGray
        case "black": return .black
        case "white": return .white
        default: return nil
        }
    }

    private static func decodeHTMLEntities(_ text: String) -> String {
        guard text.contains("&") else { return text }
        var out = text
            .replacingOccurrences(of: "&nbsp;", with: "\u{00A0}")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&apos;", with: "'")
            .replacingOccurrences(of: "&amp;", with: "&")

        // Numeric entities: &#x1F600; or &#123;
        if let regex = try? NSRegularExpression(pattern: "&#(x?)([0-9a-fA-F]+);", options: []) {
            let ns = out as NSString
            let matches = regex.matches(in: out, options: [], range: NSRange(location: 0, length: ns.length)).reversed()
            for match in matches {
                let isHex = !ns.substring(with: match.range(at: 1)).isEmpty
                let digits = ns.substring(with: match.range(at: 2))
                if let code = UInt32(digits, radix: isHex ? 16 : 10), let scalar = UnicodeScalar(code) {
                    if let swiftRange = Range(match.range, in: out) {
                        out.replaceSubrange(swiftRange, with: String(scalar))
                    }
                }
            }
        }
        return out
    }
}
