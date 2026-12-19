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

    /// Resolves `abbreviation` against `snippets` using nested snippet eligibility and
    /// case-folding rules while staying fail-closed for secret and image snippets.
    ///
    /// Only enabled, non-secret, non-image, non-regex snippets are eligible. An exact
    /// `triggerKeyword` match in library order takes precedence over the first eligible
    /// case-insensitive (`isCaseSensitive == false`) fallback.
    public static func lookupSnippet(
        abbreviation: String,
        in snippets: [SnippetModel]
    ) -> String? {
        let foldedAbbreviation = abbreviation.lowercased()
        var foldedFallback: String?

        for snippet in snippets {
            guard !snippet.isSecret, !snippet.isImageSnippet, snippet.enabled, !snippet.isRegexTrigger else {
                continue
            }
            if snippet.triggerKeyword == abbreviation {
                return snippet.replacementText
            }
            if foldedFallback == nil,
               !snippet.isCaseSensitive,
               snippet.triggerKeyword.lowercased() == foldedAbbreviation {
                foldedFallback = snippet.replacementText
            }
        }

        return foldedFallback
    }

    /// Builds a fail-closed lookup closure over `SnippetStore.shared` that excludes secret,
    /// image, disabled, and regex-trigger snippets and applies case-insensitive fallback when
    /// `isCaseSensitive` is `false`.
    public static func sharedStoreLookup() -> @Sendable (String) -> String? {
        { abbreviation in
            Self.lookupSnippet(abbreviation: abbreviation, in: SnippetStore.shared.allSnippets)
        }
    }
}
