import Foundation

/// Pure, side-effect-free normalizer that turns raw snippet text into clean spoken prose
/// for local speech synthesis.
///
/// Guarantees:
/// - Resolves nested `%snippet:...%` references via `MacroParser.resolveNested` when a
///   lookup closure is supplied.
/// - Renders macro tokens via `MacroPreview.render`, so counters are peeked without
///   advancing `MacroCounterStore`, the live pasteboard is never read, cursor (`%|`) and
///   key (`%key:...%`) tokens are omitted, dates are formatted, and fill-in defaults or
///   placeholders appear.
/// - When `isMarkdownFormatted` is `true`, strips Markdown formatting markers and link
///   URLs deterministically in pure Foundation via `AIMarkdownStripper.strip(_:policy:original:)`
///   without allocating AppKit fonts or RTF data.
/// - Never touches `SecretStore`, `BiometricGate`, or `NSPasteboard`.
public enum SnippetSpeechNormalizer {
    /// Normalizes raw snippet text into trimmed spoken prose.
    ///
    /// - Parameters:
    ///   - text: Raw snippet replacement text.
    ///   - isMarkdownFormatted: Whether the snippet is formatted as Markdown. When `false`,
    ///     literal Markdown characters such as `*`, `#`, or backticks are preserved verbatim.
    ///   - now: Reference date used when formatting `%date:...%` macros.
    ///   - nestedSnippetLookup: Optional lookup closure mapping a trigger keyword to its
    ///     replacement text for `%snippet:...%` resolution.
    /// - Returns: Trimmed spoken text, or an empty string when nothing speakable remains.
    public static func normalize(
        _ text: String,
        isMarkdownFormatted: Bool = false,
        now: Date = Date(),
        nestedSnippetLookup: ((String) -> String?)? = nil
    ) -> String {
        let resolved: String
        if let lookup = nestedSnippetLookup {
            resolved = MacroParser.resolveNested(text, lookup: lookup)
        } else {
            resolved = text
        }

        let rendered = MacroPreview.render(resolved, now: now)
        let stripped: String
        if isMarkdownFormatted {
            stripped = AIMarkdownStripper.strip(rendered, policy: .strip, original: "")
        } else {
            stripped = rendered
        }

        return stripped.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Normalizes a `SnippetModel` using its `replacementText` and `isMarkdownFormatted` flag.
    ///
    /// Callers enforcing admission rules must reject secret and image snippets before calling
    /// this method.
    public static func normalize(
        snippet: SnippetModel,
        now: Date = Date(),
        nestedSnippetLookup: ((String) -> String?)? = nil
    ) -> String {
        normalize(
            snippet.replacementText,
            isMarkdownFormatted: snippet.isMarkdownFormatted,
            now: now,
            nestedSnippetLookup: nestedSnippetLookup
        )
    }
}
