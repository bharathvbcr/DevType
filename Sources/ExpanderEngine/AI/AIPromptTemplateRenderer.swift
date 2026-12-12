import Foundation

/// Expands DevType macros inside custom AI prompt templates (`snippet.replacementText`)
/// before they are normalized and sent to `AITransformFlow`.
///
/// Reuses `MacroRenderer.expand` / `MacroRenderer.preview` with a caller-supplied nested-snippet
/// lookup (which excludes secret snippets) and a frozen `MacroRenderContext` so multi-pass
/// fill-in rendering sees a consistent clipboard and timestamp.
public enum AIPromptTemplateRenderer {
    public enum Outcome: Equatable {
        /// Prompt expanded and normalized to non-empty instructions ready for `AITransformFlow`.
        case ready(String)
        /// Prompt contains fill-in placeholders that must be collected from the user first.
        case needsFillIn([FillField])
        /// Macro rendering failed (size limit, cycle, or invalid expression).
        case failure(MacroRenderFailure)
        /// Prompt expanded to empty or whitespace-only text and must not be sent to `.custom`.
        case emptyInstructions
    }

    public static func render(
        template: String,
        fillValues: [Int: String] = [:],
        lookup: @escaping (String) -> String? = { _ in nil },
        clipboardText: String? = nil,
        context: MacroRenderContext? = nil,
        caseShape: TriggerCaseShape = .asWritten
    ) -> Outcome {
        let resolved = MacroRenderer.expand(
            content: template,
            fillValues: fillValues,
            lookup: lookup,
            clipboardText: clipboardText,
            context: context,
            caseShape: caseShape
        )
        if let failure = resolved.failure {
            return .failure(failure)
        }
        if resolved.needsFillIn && fillValues.isEmpty {
            return .needsFillIn(resolved.fillFields)
        }
        guard let normalized = AIActionSelection.normalized(resolved.text) else {
            return .emptyInstructions
        }
        return .ready(normalized)
    }

    public static func preview(
        template: String,
        fillValues: [Int: String] = [:],
        lookup: @escaping (String) -> String? = { _ in nil },
        clipboardText: String? = nil,
        context: MacroRenderContext? = nil,
        caseShape: TriggerCaseShape = .asWritten
    ) -> FillInPreview {
        MacroRenderer.preview(
            content: template,
            fillValues: fillValues,
            lookup: lookup,
            clipboardText: clipboardText,
            context: context,
            caseShape: caseShape
        )
    }
}
