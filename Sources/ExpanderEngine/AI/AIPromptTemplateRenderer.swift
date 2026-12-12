import Foundation

/// First-pass preparation result for a custom AI prompt template.
public enum AIPromptTemplatePreparation {
    case ready(String)
    case needsFillIn(fields: [FillField], context: MacroRenderContext)
    case empty
    case failed(MacroRenderFailure)
}

/// Second-pass resolution result after fill-in values have been supplied.
public enum AIPromptTemplateResolution: Equatable {
    case ready(String)
    case empty
    case failed(MacroRenderFailure)
}

/// Shared macro expansion pipeline for custom AI prompt instructions.
///
/// Expands safe DevType macros (`{{clipboard}}`, date tags, nested non-secret snippets, and
/// fill-in fields) identically across typed triggers, `AIActionPanel`, the Command Palette, and
/// direct global AI hotkeys. Callers supply a `NestedSnippetResolver.lookup` (which always
/// excludes secrets and disabled snippets).
public enum AIPromptTemplateRenderer {
    /// Runs the first expansion pass over `template`.
    public static func prepare(
        template: String,
        lookup: @escaping (String) -> String? = { _ in nil },
        clipboardText: String? = nil,
        now: Date = Date(),
        context: MacroRenderContext? = nil
    ) -> AIPromptTemplatePreparation {
        let renderContext = context ?? MacroRenderContext(
            clipboardText: clipboardText ?? "",
            now: now
        )
        let expanded = MacroRenderer.expand(
            content: template,
            fillValues: [:],
            lookup: lookup,
            clipboardText: clipboardText,
            now: now,
            context: renderContext
        )
        if let failure = expanded.failure {
            return .failed(failure)
        }
        if expanded.needsFillIn {
            return .needsFillIn(fields: expanded.fillFields, context: renderContext)
        }
        guard let normalized = AIActionSelection.normalized(expanded.text) else {
            return .empty
        }
        return .ready(normalized)
    }

    /// Produces a live fill-in preview for `FillInPanel`.
    public static func preview(
        template: String,
        fillValues: [Int: String],
        lookup: @escaping (String) -> String? = { _ in nil },
        clipboardText: String? = nil,
        context: MacroRenderContext
    ) -> FillInPreview {
        MacroRenderer.preview(
            content: template,
            fillValues: fillValues,
            lookup: lookup,
            clipboardText: clipboardText,
            context: context
        )
    }

    /// Runs the second expansion pass with user-supplied fill-in values.
    public static func resolve(
        template: String,
        fillValues: [Int: String],
        lookup: @escaping (String) -> String? = { _ in nil },
        clipboardText: String? = nil,
        context: MacroRenderContext
    ) -> AIPromptTemplateResolution {
        let expanded = MacroRenderer.expand(
            content: template,
            fillValues: fillValues,
            lookup: lookup,
            clipboardText: clipboardText,
            now: context.now,
            context: context
        )
        if let failure = expanded.failure {
            return .failed(failure)
        }
        guard let normalized = AIActionSelection.normalized(expanded.text) else {
            return .empty
        }
        return .ready(normalized)
    }
}
