import Foundation

/// Facade combining nested snippet resolution, side-effect-free speech macro rendering,
/// and speech-oriented Markdown stripping into one deterministic pipeline.
public struct SnippetSpeechRenderer: Sendable {
    public let macroRenderer: SpeechMacroRenderer
    public let markdownRenderer: SpeechMarkdownRenderer

    public init(
        macroRenderer: SpeechMacroRenderer = SpeechMacroRenderer(),
        markdownRenderer: SpeechMarkdownRenderer = SpeechMarkdownRenderer()
    ) {
        self.macroRenderer = macroRenderer
        self.markdownRenderer = markdownRenderer
    }

    /// Renders raw snippet content into natural, prosody-friendly spoken text.
    ///
    /// Order of operations:
    /// 1. Resolve `%snippet:...%` and `{{snippet:...}}` references through `NestedSnippetResolver` when `snippetLookup` is provided.
    /// 2. Render macro tokens without side effects through `SpeechMacroRenderer`.
    /// 3. Strip Markdown formatting and list bullet prefixes through `SpeechMarkdownRenderer` when `isMarkdownFormatted` is `true`.
    /// 4. Trim surrounding whitespace and newlines (returning `""` when nothing speakable remains).
    public func render(
        content: String,
        isMarkdownFormatted: Bool = false,
        snippetLookup: ((String) -> String?)? = nil,
        now: Date = Date()
    ) -> String {
        renderWithinLimits(
            content: content,
            isMarkdownFormatted: isMarkdownFormatted,
            snippetLookup: snippetLookup,
            now: now
        ) ?? ""
    }

    /// `render(content:...)`, but `nil` when the resolved content exceeds the macro template
    /// size or work limit (see `SpeechMacroRenderer.renderWithinLimits`).
    public func renderWithinLimits(
        content: String,
        isMarkdownFormatted: Bool = false,
        snippetLookup: ((String) -> String?)? = nil,
        now: Date = Date()
    ) -> String? {
        let resolved: String
        if let snippetLookup {
            resolved = NestedSnippetResolver.resolve(content, lookup: snippetLookup)
        } else {
            resolved = content
        }
        guard let macroRendered = macroRenderer.renderWithinLimits(resolved, now: now) else {
            return nil
        }
        let speechText = isMarkdownFormatted
            ? markdownRenderer.render(macroRendered)
            : macroRendered
        return speechText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Renders a `SnippetModel` into spoken text.
    ///
    /// Fail-closed: returns `""` for secret snippets (`isSecret == true`) and image snippets
    /// (`isImageSnippet == true`) without invoking `snippetLookup`.
    public func render(
        snippet: SnippetModel,
        snippetLookup: ((String) -> String?)? = nil,
        now: Date = Date()
    ) -> String {
        guard !snippet.isSecret, !snippet.isImageSnippet else {
            return ""
        }
        return render(
            content: snippet.replacementText,
            isMarkdownFormatted: snippet.isMarkdownFormatted,
            snippetLookup: snippetLookup,
            now: now
        )
    }

    /// Builds a fail-closed lookup closure over `SnippetStore.shared` that never resolves
    /// secret or image snippets.
    public static func sharedStoreLookup() -> @Sendable (String) -> String? {
        { abbreviation in
            SnippetStore.shared.allSnippets.first(where: {
                $0.triggerKeyword == abbreviation && !$0.isSecret && !$0.isImageSnippet
            })?.replacementText
        }
    }
}
