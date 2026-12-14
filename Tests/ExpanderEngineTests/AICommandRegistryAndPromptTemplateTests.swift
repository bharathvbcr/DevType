import XCTest
@testable import ExpanderEngine

final class AICommandRegistryAndPromptTemplateTests: XCTestCase {
    private func makeSnippet(
        id: UUID = UUID(),
        title: String,
        trigger: String,
        body: String,
        aiTransform: String,
        enabled: Bool = true,
        isSecret: Bool = false
    ) -> SnippetModel {
        SnippetModel(
            id: id,
            title: title,
            triggerKeyword: trigger,
            replacementText: body,
            enabled: enabled,
            aiTransform: aiTransform,
            isSecret: isSecret
        )
    }

    // MARK: - AICommandRegistry

    func testSavedCommandsExcludesSecretsDisabledBlankCustomAndNonAI() {
        let validCustom = makeSnippet(
            title: "Slack Tone",
            trigger: ";slack",
            body: "Rewrite for Slack.",
            aiTransform: AITransformKind.custom.rawValue
        )
        let validBuiltIn = makeSnippet(
            title: "Strip Markdown",
            trigger: ";nomd",
            body: "",
            aiTransform: AITransformKind.removeMarkdown.rawValue
        )
        let secretAI = makeSnippet(
            title: "Secret AI",
            trigger: ";secai",
            body: "Never expose",
            aiTransform: AITransformKind.proofread.rawValue,
            isSecret: true
        )
        let disabledAI = makeSnippet(
            title: "Disabled AI",
            trigger: ";offai",
            body: "Rewrite clearly",
            aiTransform: AITransformKind.custom.rawValue,
            enabled: false
        )
        let blankCustom = makeSnippet(
            title: "Blank Custom",
            trigger: ";blank",
            body: "   \n  ",
            aiTransform: AITransformKind.custom.rawValue
        )
        let plainText = makeSnippet(
            title: "Plain",
            trigger: ";plain",
            body: "Hello world",
            aiTransform: ""
        )

        let all = [validCustom, validBuiltIn, secretAI, disabledAI, blankCustom, plainText]

        let whenModelAvailable = AICommandRegistry.savedCommands(from: all, modelAvailable: true)
        XCTAssertEqual(whenModelAvailable.map(\.id), [validCustom.id, validBuiltIn.id])

        // When the model is unavailable, only local transforms (removeMarkdown) remain eligible.
        let whenModelUnavailable = AICommandRegistry.savedCommands(from: all, modelAvailable: false)
        XCTAssertEqual(whenModelUnavailable.map(\.id), [validBuiltIn.id])
    }

    func testHotkeyTargetParsingRoundTripsBuiltInsAndSnippets() {
        let snippetID = UUID()
        let snippetTarget = AITransformHotkeyTarget.snippet(snippetID)
        XCTAssertEqual(
            AITransformHotkeyTarget.parse(snippetTarget.argumentValue),
            snippetTarget
        )

        let builtInTarget = AITransformHotkeyTarget.builtIn(.proofread)
        XCTAssertEqual(
            AITransformHotkeyTarget.parse(builtInTarget.argumentValue),
            builtInTarget
        )

        // Bare `.custom` has no instructions and must not parse as a direct hotkey target.
        XCTAssertNil(AITransformHotkeyTarget.parse(AITransformKind.custom.rawValue))
        XCTAssertNil(AITransformHotkeyTarget.parse(""))
        XCTAssertNil(AITransformHotkeyTarget.parse("snippet:not-a-uuid"))
        XCTAssertNil(AITransformHotkeyTarget.parse("unknownTransform"))
    }

    func testResolveHotkeyArgumentHandlesBuiltInValidAndStaleTargets() {
        let activeID = UUID()
        let disabledID = UUID()
        let secretID = UUID()
        let deletedID = UUID()

        let active = makeSnippet(
            id: activeID,
            title: "PR Summary",
            trigger: ";pr",
            body: "Summarize as PR notes.",
            aiTransform: AITransformKind.custom.rawValue
        )
        let disabled = makeSnippet(
            id: disabledID,
            title: "Paused",
            trigger: ";paused",
            body: "Summarize.",
            aiTransform: AITransformKind.custom.rawValue,
            enabled: false
        )
        let secret = makeSnippet(
            id: secretID,
            title: "Secret Prompt",
            trigger: ";sec",
            body: "",
            aiTransform: AITransformKind.proofread.rawValue,
            isSecret: true
        )
        let library = [active, disabled, secret]

        let builtInResult = AICommandRegistry.resolveHotkeyArgument("proofread", in: library)
        XCTAssertEqual(builtInResult, .builtIn(.proofread))
        XCTAssertFalse(builtInResult.isStale)

        let activeResult = AICommandRegistry.resolveHotkeyArgument(
            AITransformHotkeyTarget.snippet(activeID).argumentValue,
            in: library
        )
        XCTAssertEqual(activeResult, .snippet(active, .custom))
        XCTAssertFalse(activeResult.isStale)

        let disabledResult = AICommandRegistry.resolveHotkeyArgument(
            AITransformHotkeyTarget.snippet(disabledID).argumentValue,
            in: library
        )
        XCTAssertEqual(disabledResult, .missingOrDisabledSnippet(disabledID))
        XCTAssertTrue(disabledResult.isStale)

        let secretResult = AICommandRegistry.resolveHotkeyArgument(
            AITransformHotkeyTarget.snippet(secretID).argumentValue,
            in: library
        )
        XCTAssertEqual(secretResult, .missingOrDisabledSnippet(secretID))
        XCTAssertTrue(secretResult.isStale)

        let deletedResult = AICommandRegistry.resolveHotkeyArgument(
            AITransformHotkeyTarget.snippet(deletedID).argumentValue,
            in: library
        )
        XCTAssertEqual(deletedResult, .missingOrDisabledSnippet(deletedID))
        XCTAssertTrue(deletedResult.isStale)

        let invalidResult = AICommandRegistry.resolveHotkeyArgument("custom", in: library)
        XCTAssertEqual(invalidResult, .invalidReference("custom"))
        XCTAssertTrue(invalidResult.isStale)
    }

    // MARK: - AIActionSelection

    func testActionSelectionForSnippetRejectsSecretsDisabledAndBlankCustom() {
        let valid = makeSnippet(
            title: "Tone",
            trigger: ";tone",
            body: "  Make it friendly  ",
            aiTransform: AITransformKind.custom.rawValue
        )
        let selection = AIActionSelection.forSnippet(valid)
        XCTAssertEqual(selection?.kind, .custom)
        XCTAssertEqual(selection?.customInstructions, "Make it friendly")
        XCTAssertEqual(selection?.snippetID, valid.id)
        XCTAssertEqual(selection?.snippetTitle, "Tone")

        let secret = makeSnippet(
            title: "Secret",
            trigger: ";sec",
            body: "",
            aiTransform: AITransformKind.proofread.rawValue,
            isSecret: true
        )
        XCTAssertNil(AIActionSelection.forSnippet(secret))

        let disabled = makeSnippet(
            title: "Off",
            trigger: ";off",
            body: "Do stuff",
            aiTransform: AITransformKind.custom.rawValue,
            enabled: false
        )
        XCTAssertNil(AIActionSelection.forSnippet(disabled))

        let blankCustom = makeSnippet(
            title: "Blank",
            trigger: ";blank",
            body: "   ",
            aiTransform: AITransformKind.custom.rawValue
        )
        XCTAssertNil(AIActionSelection.forSnippet(blankCustom))
    }

    func testConfirmingReturnWithHighlightedSavedSelection() {
        let snippet = makeSnippet(
            title: "Exec Summary",
            trigger: ";exec",
            body: "Write an executive summary.",
            aiTransform: AITransformKind.custom.rawValue
        )
        let highlighted = AIActionSelection.forSnippet(snippet)

        let pickedRow = AIActionSelection.confirmingReturn(
            instructionFieldText: "",
            isEditingInstructionField: false,
            highlightedSelection: highlighted
        )
        XCTAssertEqual(pickedRow, highlighted)

        let typedWins = AIActionSelection.confirmingReturn(
            instructionFieldText: "Translate to Spanish",
            isEditingInstructionField: true,
            highlightedSelection: highlighted
        )
        XCTAssertEqual(typedWins?.kind, .custom)
        XCTAssertEqual(typedWins?.customInstructions, "Translate to Spanish")
        XCTAssertNil(typedWins?.snippetID)
    }

    // MARK: - AIPromptTemplateRenderer

    func testPromptTemplateRendererExpandsClipboardDateAndNonSecretNestedSnippet() {
        let publicSnippet = makeSnippet(
            title: "Voice Guide",
            trigger: ";voice",
            body: "concise engineering tone",
            aiTransform: ""
        )
        let secretSnippet = makeSnippet(
            title: "API Key",
            trigger: ";apikey",
            body: "",
            aiTransform: "",
            isSecret: true
        )
        let resolver = NestedSnippetResolver(snippets: [publicSnippet, secretSnippet])
        let fixedDate = Date(timeIntervalSince1970: 1_735_689_600) // 2025-01-01T00:00:00Z

        let template = "Rewrite in {{snippet:;voice}} referencing {{clipboard}} and {{snippet:;apikey}} on {{date:yyyy}}."
        let prep = AIPromptTemplateRenderer.prepare(
            template: template,
            lookup: resolver.lookup,
            clipboardText: "RFC-42",
            now: fixedDate
        )

        guard case .ready(let rendered) = prep else {
            return XCTFail("Expected .ready, got \(prep)")
        }
        XCTAssertTrue(rendered.contains("concise engineering tone"), rendered)
        XCTAssertTrue(rendered.contains("RFC-42"), rendered)
        // Secret snippet trigger must remain unresolved (never pulled from Keychain).
        XCTAssertTrue(rendered.contains("{{snippet:;apikey}}"), rendered)
    }

    func testPromptTemplateRendererDetectsAndResolvesFillIns() {
        // DevType's fill-in syntax (`MacroParser`); there is no `{{fill:…}}` form.
        let template = "Rewrite for %filltext:name=Audience% in %filltext:name=Tone% tone."
        let prep = AIPromptTemplateRenderer.prepare(template: template)

        guard case .needsFillIn(let fields, let context) = prep else {
            return XCTFail("Expected .needsFillIn, got \(prep)")
        }
        XCTAssertEqual(fields.count, 2)

        let resolved = AIPromptTemplateRenderer.resolve(
            template: template,
            fillValues: [0: "executives", 1: "crisp"],
            context: context
        )
        XCTAssertEqual(resolved, .ready("Rewrite for executives in crisp tone."))
    }

    func testPromptTemplateRendererReturnsEmptyWhenExpandedPromptIsWhitespace() {
        let prep = AIPromptTemplateRenderer.prepare(
            template: "   {{clipboard}}  ",
            clipboardText: "   "
        )
        guard case .empty = prep else {
            return XCTFail("Expected .empty, got \(prep)")
        }
    }
}
