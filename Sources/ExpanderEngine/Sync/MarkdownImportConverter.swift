import AppKit
import Foundation

/// Best-effort converters from simple HTML (Espanso `html:` matches) and RTF
/// (TextExpander `richText` snippets) into DevType's plain-string Markdown format.
public enum MarkdownImportConverter {

    /// Tags that indicate complex or unsafe HTML that cannot be faithfully represented
    /// in Markdown and should remain skipped.
    private static let unsupportedHTMLTagPattern =
        #"<\s*(script|style|table|thead|tbody|tr|td|th|iframe|img|form|input|button|svg|object|embed|video|audio|canvas)\b"#

    /// Converts simple inline/list HTML into Markdown. Returns `nil` when the HTML uses
    /// unsupported complex elements or produces empty content.
    public static func htmlToMarkdown(_ html: String) -> String? {
        let trimmed = html.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        if matchesRegex(unsupportedHTMLTagPattern, in: trimmed, options: [.caseInsensitive]) {
            return nil
        }

        var result = trimmed
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")

        // Ordered lists: convert <ol>...</ol> blocks into numbered items.
        result = replaceMatches(
            pattern: #"<ol\b[^>]*>([\s\S]*?)</ol>"#,
            in: result,
            options: [.caseInsensitive]
        ) { groups in
            let inner = groups[1]
            let items = extractListItems(from: inner)
            let lines = items.enumerated().map { "\($0.offset + 1). \($0.element)" }
            return "\n" + lines.joined(separator: "\n") + "\n"
        }

        // Unordered lists: convert <ul>...</ul> blocks into bullet items.
        result = replaceMatches(
            pattern: #"<ul\b[^>]*>([\s\S]*?)</ul>"#,
            in: result,
            options: [.caseInsensitive]
        ) { groups in
            let inner = groups[1]
            let items = extractListItems(from: inner)
            let lines = items.map { "- \($0)" }
            return "\n" + lines.joined(separator: "\n") + "\n"
        }

        // Headings h1-h3
        for level in 1...3 {
            let hashes = String(repeating: "#", count: level)
            result = replaceMatches(
                pattern: #"<h\#(level)\b[^>]*>([\s\S]*?)</h\#(level)>"#,
                in: result,
                options: [.caseInsensitive]
            ) { groups in
                let inner = groups[1].trimmingCharacters(in: .whitespacesAndNewlines)
                return "\n\(hashes) \(inner)\n"
            }
        }

        // Blockquotes
        result = replaceMatches(
            pattern: #"<blockquote\b[^>]*>([\s\S]*?)</blockquote>"#,
            in: result,
            options: [.caseInsensitive]
        ) { groups in
            let lines = groups[1]
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .split(separator: "\n", omittingEmptySubsequences: false)
                .map { "> \($0)" }
            return "\n" + lines.joined(separator: "\n") + "\n"
        }

        // Links
        let convertLink: ([String]) -> String = { groups in
            let rawHref = groups[1].trimmingCharacters(in: .whitespacesAndNewlines)
            let decodedHref = decodeHTMLEntities(rawHref)
            let label = groups[2]
            guard MarkdownLinkPolicy.isAllowed(decodedHref) else {
                return label
            }
            return "[\(label)](\(rawHref))"
        }
        result = replaceMatches(
            pattern: #"<a\b[^>]*\bhref\s*=\s*"([^"]+)"[^>]*>([\s\S]*?)</a>"#,
            in: result,
            options: [.caseInsensitive],
            transform: convertLink
        )
        result = replaceMatches(
            pattern: #"<a\b[^>]*\bhref\s*=\s*'([^']+)'[^>]*>([\s\S]*?)</a>"#,
            in: result,
            options: [.caseInsensitive],
            transform: convertLink
        )

        // Inline formatting
        result = replaceMatches(
            pattern: #"<(strong|b)\b[^>]*>([\s\S]*?)</\1>"#,
            in: result,
            options: [.caseInsensitive]
        ) { groups in
            "**\(groups[2])**"
        }
        result = replaceMatches(
            pattern: #"<(em|i)\b[^>]*>([\s\S]*?)</\1>"#,
            in: result,
            options: [.caseInsensitive]
        ) { groups in
            "*\(groups[2])*"
        }
        result = replaceMatches(
            pattern: #"<code\b[^>]*>([\s\S]*?)</code>"#,
            in: result,
            options: [.caseInsensitive]
        ) { groups in
            "`\(groups[1])`"
        }
        result = replaceMatches(
            pattern: #"<(del|s|strike)\b[^>]*>([\s\S]*?)</\1>"#,
            in: result,
            options: [.caseInsensitive]
        ) { groups in
            "~~\(groups[2])~~"
        }

        // Line breaks and paragraph/div boundaries
        result = replaceMatches(
            pattern: #"<br\s*/?>"#,
            in: result,
            options: [.caseInsensitive]
        ) { _ in "\n" }
        result = replaceMatches(
            pattern: #"</(p|div)>"#,
            in: result,
            options: [.caseInsensitive]
        ) { _ in "\n\n" }
        result = replaceMatches(
            pattern: #"<(p|div|span)\b[^>]*>|</span>"#,
            in: result,
            options: [.caseInsensitive]
        ) { _ in "" }

        // If unknown HTML tags remain, reject as complex HTML.
        if matchesRegex(#"</?[A-Za-z][A-Za-z0-9]*\b[^>]*>"#, in: result, options: []) {
            return nil
        }

        result = decodeHTMLEntities(result)
        // Normalize excessive blank lines while preserving intentional paragraph breaks.
        result = replaceMatches(pattern: #"\n{3,}"#, in: result, options: []) { _ in "\n\n" }
        result = result.trimmingCharacters(in: .whitespacesAndNewlines)
        return result.isEmpty ? nil : result
    }

    /// Best-effort conversion of RTF data (e.g. TextExpander `richText` payloads) to Markdown.
    public static func rtfToMarkdown(_ data: Data) -> String? {
        guard !data.isEmpty,
              let attributed = NSAttributedString(rtf: data, documentAttributes: nil),
              attributed.length > 0
        else {
            return nil
        }
        return attributedStringToMarkdown(attributed)
    }

    /// Converts an `NSAttributedString` into best-effort Markdown preserving bold, italic,
    /// inline code (fixed-pitch font), and links.
    public static func attributedStringToMarkdown(_ attributed: NSAttributedString) -> String? {
        let fullLength = attributed.length
        guard fullLength > 0 else { return nil }

        let nsText = attributed.string as NSString
        var output = ""
        output.reserveCapacity(fullLength + 32)

        attributed.enumerateAttributes(
            in: NSRange(location: 0, length: fullLength),
            options: []
        ) { attrs, range, _ in
            let rawSegment = nsText.substring(with: range)
            guard !rawSegment.isEmpty else { return }

            let font = attrs[.font] as? NSFont
            let traits = font.map { NSFontManager.shared.traits(of: $0) } ?? []
            let isBold = traits.contains(.boldFontMask)
            let isItalic = traits.contains(.italicFontMask)
            let isCode = traits.contains(.fixedPitchFontMask)
            let linkString: String?
            if let url = attrs[.link] as? URL, MarkdownLinkPolicy.isAllowed(url) {
                linkString = url.absoluteString
            } else if let str = attrs[.link] as? String, MarkdownLinkPolicy.isAllowed(str) {
                linkString = str.trimmingCharacters(in: .whitespacesAndNewlines)
            } else {
                linkString = nil
            }

            // Split on newlines so inline Markdown wrappers stay within each line.
            let lines = rawSegment.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
            for (idx, line) in lines.enumerated() {
                if idx > 0 { output += "\n" }
                guard !line.isEmpty else { continue }

                // Preserve leading/trailing whitespace outside formatting markers.
                let leadingSpaces = String(line.prefix(while: { $0 == " " || $0 == "\t" }))
                let afterLeading = line.dropFirst(leadingSpaces.count)
                let core = String(afterLeading.reversed().drop(while: { $0 == " " || $0 == "\t" }).reversed())
                let trailingSpaces = String(afterLeading.dropFirst(core.count))

                guard !core.isEmpty else {
                    output += line
                    continue
                }

                var formatted = core
                if isCode {
                    formatted = "`\(formatted)`"
                } else {
                    if isBold && isItalic {
                        formatted = "***\(formatted)***"
                    } else if isBold {
                        formatted = "**\(formatted)**"
                    } else if isItalic {
                        formatted = "*\(formatted)*"
                    }
                }
                if let linkString {
                    formatted = "[\(formatted)](\(linkString))"
                }
                output += leadingSpaces + formatted + trailingSpaces
            }
        }

        let trimmed = output.trimmingCharacters(in: .newlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    // MARK: - Regex & HTML helpers

    private static func extractListItems(from html: String) -> [String] {
        guard let regex = try? NSRegularExpression(
            pattern: #"<li\b[^>]*>([\s\S]*?)</li>"#,
            options: [.caseInsensitive]
        ) else {
            return []
        }
        let ns = html as NSString
        let matches = regex.matches(in: html, options: [], range: NSRange(location: 0, length: ns.length))
        return matches.compactMap { match -> String? in
            guard match.numberOfRanges >= 2 else { return nil }
            let item = ns.substring(with: match.range(at: 1)).trimmingCharacters(in: .whitespacesAndNewlines)
            return item.isEmpty ? nil : item
        }
    }

    private static func matchesRegex(
        _ pattern: String,
        in text: String,
        options: NSRegularExpression.Options
    ) -> Bool {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: options) else { return false }
        let ns = text as NSString
        return regex.firstMatch(in: text, options: [], range: NSRange(location: 0, length: ns.length)) != nil
    }

    private static func replaceMatches(
        pattern: String,
        in text: String,
        options: NSRegularExpression.Options,
        transform: ([String]) -> String
    ) -> String {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: options) else { return text }
        let ns = text as NSString
        let matches = regex.matches(in: text, options: [], range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return text }

        var result = text
        for match in matches.reversed() {
            var groups: [String] = []
            groups.reserveCapacity(match.numberOfRanges)
            for idx in 0..<match.numberOfRanges {
                let r = match.range(at: idx)
                groups.append(r.location == NSNotFound ? "" : ns.substring(with: r))
            }
            let replacement = transform(groups)
            result = (result as NSString).replacingCharacters(in: match.range, with: replacement)
        }
        return result
    }

    private static func decodeHTMLEntities(_ text: String) -> String {
        text
            .replacingOccurrences(of: "&nbsp;", with: " ")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&apos;", with: "'")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&amp;", with: "&")
    }
}
