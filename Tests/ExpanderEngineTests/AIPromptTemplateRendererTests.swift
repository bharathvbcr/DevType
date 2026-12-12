import XCTest
@testable import ExpanderEngine

final class AIPromptTemplateRendererTests: XCTestCase {
    func testExpandsClipboardMacroAndNormalizesResult() {
        let outcome = AIPromptTemplateRenderer.render(
            template: "  Translate into {{clipboard}} with crisp phrasing.  ",
            clipboardText: "Portuguese"
        )
        XCTAssertEqual(outcome, .ready("Translate into Portuguese with crisp phrasing."))
    }

    func testExpandsNestedNonSecretSnippetAndExcludesSecretSnippets() {
        let safeSnippet = SnippetModel(
            title: "Voice Guide",
            triggerKeyword: ";voice",
            replacementText: "concise executive tone"
        )
        let secretSnippet = SnippetModel(
            title: "API Key",
            triggerKeyword: ";apikey",
            replacementText: "super-secret-token",
            isSecret: true
        )
        let resolver = NestedSnippetResolver(snippets: [safeSnippet, secretSnippet])

        let safeOutcome = AIPromptTemplateRenderer.render(
            template: "Rewrite using {{snippet:;voice}}.",
            lookup: resolver.lookup
        )
        XCTAssertEqual(safeOutcome, .ready("Rewrite using concise executive tone."))

        let secretOutcome = AIPromptTemplateRenderer.render(
            template: "Use key {{snippet:;apikey}}.",
            lookup: resolver.lookup
        )
        if case .ready(let rendered) = secretOutcome {
            XCTAssertFalse(rendered.contains("super-secret-token"))
        } else {
            XCTFail("Expected safe fallback rendering without leaking secret, got \(secretOutcome)")
        }
    }

    func testDetectsFillInAndRendersSecondPassWithSameContext() {
        let template = "Rewrite for %filltext:name=Audience% using {{clipboard}}"
        let context = MacroRenderContext(clipboardText: "bullet points")

        let firstPass = AIPromptTemplateRenderer.render(
            template: template,
            clipboardText: "bullet points",
            context: context
        )
        guard case .needsFillIn(let fields) = firstPass else {
            return XCTFail("Expected .needsFillIn, got \(firstPass)")
        }
        XCTAssertEqual(fields.count, 1)

        let secondPass = AIPromptTemplateRenderer.render(
            template: template,
            fillValues: [fields[0].id: "engineers"],
            clipboardText: "bullet points",
            context: context
        )
        XCTAssertEqual(secondPass, .ready("Rewrite for engineers using bullet points"))
    }

    func testRefusesBlankAndEmptyExpandedPrompts() {
        XCTAssertEqual(
            AIPromptTemplateRenderer.render(template: "   \n\t  "),
            .emptyInstructions
        )
        XCTAssertEqual(
            AIPromptTemplateRenderer.render(template: "{{clipboard}}", clipboardText: "   "),
            .emptyInstructions
        )
    }

    func testConfirmingReturnSupportsCustomSnippetSelectionAndPreservesPreviewRequirement() {
        let savedSelection = AIActionSelection(
            kind: .custom,
            customInstructions: "Summarize in 3 bullets",
            snippetTitle: "Executive Summary"
        )
        let picked = AIActionSelection.confirmingReturn(
            instructionFieldText: "",
            isEditingInstructionField: false,
            highlightedSelection: savedSelection
        )
        XCTAssertEqual(picked, savedSelection)
        XCTAssertTrue(picked?.requiresPreview == true)

        let typedOverride = AIActionSelection.confirmingReturn(
            instructionFieldText: "Make it formal",
            isEditingInstructionField: true,
            highlightedSelection: savedSelection
        )
        XCTAssertEqual(typedOverride?.kind, .custom)
        XCTAssertEqual(typedOverride?.customInstructions, "Make it formal")
        XCTAssertTrue(typedOverride?.requiresPreview == true)
    }
}
