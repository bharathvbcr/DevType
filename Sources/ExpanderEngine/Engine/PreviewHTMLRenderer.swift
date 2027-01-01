import cmark_gfm
import cmark_gfm_extensions
import Foundation

/// Dedicated, thread-safe HTML-only CommonMark 0.31.2 + GFM 0.29 renderer for sandboxed
/// `WKWebView` preview, independent of the pasteboard `ASTCompiler` pipeline.
///
/// Enables the five native GFM extensions (`table`, `strikethrough`, `autolink`, `tasklist`,
/// `tagfilter`) via `cmark-gfm`, then applies DevType's offline security policy directly on the
/// parsed `cmark_node` tree before HTML emission:
/// - Links whose destination fails `MarkdownLinkPolicy.isAllowed(_:)` are unwrapped to their
///   rendered children without emitting an `<a>` tag.
/// - Images are replaced with their plain-text alt text so `<img>` tags are never emitted.
/// - Raw HTML blocks and inline HTML are converted to text nodes so they are HTML-escaped rather
///   than injected or silently dropped.
/// - Fenced code blocks preserve `<pre><code class="language-...">` (including `language-mermaid`).
public enum PreviewHTMLRenderer {

    /// How a single line break inside a paragraph is emitted.
    public enum SoftBreakStyle: Sendable {
        /// `<br />`, as the pasteboard HTML does: a snippet's line breaks are content, so the
        /// preview shows the lines the paste will produce.
        case asPasted
        /// A bare newline, as the CommonMark spec prescribes. For conformance checks only; a web
        /// view collapses it to a space.
        case commonMark
    }

    /// Native GFM extensions enabled for preview rendering.
    public static let enabledExtensionNames: [String] = [
        "table",
        "strikethrough",
        "autolink",
        "tasklist",
        "tagfilter"
    ]

    /// Thread-safe one-time registration of `cmark-gfm` core syntax extensions (`dispatch_once`).
    private static let registerCoreExtensionsOnce: Void = {
        cmark_gfm_core_extensions_ensure_registered()
    }()

    /// Renders raw Markdown (normalizing `\r\n` and `\r` line endings) to sanitized preview HTML.
    public static func render(_ markdown: String, softBreaks: SoftBreakStyle = .asPasted) -> String {
        let normalized = markdown
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        return renderNormalized(normalized, softBreaks: softBreaks)
    }

    /// Renders LF-normalized Markdown (after optional macro literal escaping) to sanitized preview HTML.
    static func renderNormalized(_ normalized: String, softBreaks: SoftBreakStyle = .asPasted) -> String {
        guard !normalized.isEmpty else { return "" }

        _ = registerCoreExtensionsOnce

        guard let parser = cmark_parser_new(CMARK_OPT_DEFAULT) else {
            return ""
        }
        defer { cmark_parser_free(parser) }

        for name in enabledExtensionNames {
            if let ext = cmark_find_syntax_extension(name) {
                cmark_parser_attach_syntax_extension(parser, ext)
            }
        }

        let utf8Bytes = Array(normalized.utf8)
        utf8Bytes.withUnsafeBufferPointer { buffer in
            guard let baseAddress = buffer.baseAddress else { return }
            baseAddress.withMemoryRebound(to: CChar.self, capacity: buffer.count) { cChars in
                cmark_parser_feed(parser, cChars, buffer.count)
            }
        }

        guard let document = cmark_parser_finish(parser) else {
            return ""
        }
        defer { cmark_node_free(document) }

        sanitizeSubtree(document)

        let extensions = cmark_parser_get_syntax_extensions(parser)
        let renderOptions = softBreaks == .asPasted ? CMARK_OPT_HARDBREAKS : CMARK_OPT_DEFAULT
        guard let renderedCString = cmark_render_html(document, renderOptions, extensions) else {
            return ""
        }
        defer { free(renderedCString) }

        let rawHTML = String(cString: renderedCString)
        return normalizeTaskListInputs(rawHTML)
    }

    // MARK: - AST Security Sanitization

    private static func sanitizeSubtree(_ parent: UnsafeMutablePointer<cmark_node>) {
        var child = cmark_node_first_child(parent)
        while let current = child {
            let next = cmark_node_next(current)
            switch cmark_node_get_type(current) {
            case CMARK_NODE_LINK:
                sanitizeSubtree(current)
                let destination = cmark_node_get_url(current).map { String(cString: $0) } ?? ""
                if !MarkdownLinkPolicy.isAllowed(escapedDestination(destination)) {
                    unwrapNode(current)
                }

            case CMARK_NODE_IMAGE:
                let altText = extractPlainText(from: current)
                if !altText.isEmpty, let textNode = cmark_node_new(CMARK_NODE_TEXT) {
                    cmark_node_set_literal(textNode, altText)
                    cmark_node_insert_before(current, textNode)
                }
                cmark_node_unlink(current)
                cmark_node_free(current)

            case CMARK_NODE_HTML_INLINE:
                let raw = cmark_node_get_literal(current).map { String(cString: $0) } ?? ""
                if let textNode = cmark_node_new(CMARK_NODE_TEXT) {
                    cmark_node_set_literal(textNode, raw)
                    cmark_node_insert_before(current, textNode)
                }
                cmark_node_unlink(current)
                cmark_node_free(current)

            case CMARK_NODE_HTML_BLOCK:
                var raw = cmark_node_get_literal(current).map { String(cString: $0) } ?? ""
                if raw.hasSuffix("\n") {
                    raw.removeLast()
                }
                if let paragraphNode = cmark_node_new(CMARK_NODE_PARAGRAPH),
                   let textNode = cmark_node_new(CMARK_NODE_TEXT) {
                    cmark_node_set_literal(textNode, raw)
                    cmark_node_append_child(paragraphNode, textNode)
                    cmark_node_insert_before(current, paragraphNode)
                }
                cmark_node_unlink(current)
                cmark_node_free(current)

            default:
                sanitizeSubtree(current)
            }
            child = next
        }
    }

    /// Bytes `cmark_render_html` writes into an `href` without percent-escaping them.
    private static let unescapedHrefBytes = Set(
        "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.+!*'(),%#@?=;:/&$~".utf8
    )

    /// The destination as `cmark_render_html` will write it. The policy has to judge this form:
    /// whether `URL(string:)` accepts an unescaped byte in a host differs between macOS versions.
    private static func escapedDestination(_ destination: String) -> String {
        destination.utf8.reduce(into: "") { escaped, byte in
            if unescapedHrefBytes.contains(byte) {
                escaped.unicodeScalars.append(Unicode.Scalar(byte))
            } else {
                escaped += String(format: "%%%02X", byte)
            }
        }
    }

    private static func unwrapNode(_ node: UnsafeMutablePointer<cmark_node>) {
        var grandchild = cmark_node_first_child(node)
        while let current = grandchild {
            let next = cmark_node_next(current)
            cmark_node_insert_before(node, current)
            grandchild = next
        }
        cmark_node_unlink(node)
        cmark_node_free(node)
    }

    private static func extractPlainText(from node: UnsafeMutablePointer<cmark_node>) -> String {
        var parts: [String] = []
        var child = cmark_node_first_child(node)
        while let current = child {
            switch cmark_node_get_type(current) {
            case CMARK_NODE_TEXT, CMARK_NODE_CODE, CMARK_NODE_HTML_INLINE:
                if let literal = cmark_node_get_literal(current) {
                    parts.append(String(cString: literal))
                }
            case CMARK_NODE_SOFTBREAK, CMARK_NODE_LINEBREAK:
                parts.append("\n")
            default:
                parts.append(extractPlainText(from: current))
            }
            child = cmark_node_next(current)
        }
        return parts.joined()
    }

    /// Normalizes `cmark-gfm`'s XHTML-ordered tasklist `<input>` tags to the canonical GFM 0.29
    /// spec attribute order (`<input [checked=""] disabled="" type="checkbox">`).
    private static func normalizeTaskListInputs(_ html: String) -> String {
        guard html.contains("<input type=\"checkbox\"") else {
            return html
        }
        return html
            .replacingOccurrences(
                of: #"<input type="checkbox" checked="" disabled="" />"#,
                with: #"<input checked="" disabled="" type="checkbox">"#
            )
            .replacingOccurrences(
                of: #"<input type="checkbox" disabled="" />"#,
                with: #"<input disabled="" type="checkbox">"#
            )
    }
}
