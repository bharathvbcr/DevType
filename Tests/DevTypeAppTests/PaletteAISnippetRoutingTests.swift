import ExpanderEngine
import SourceTreeTestSupport
import XCTest
@testable import DevTypeAppCore

final class PaletteAISnippetRoutingTests: XCTestCase {
    private func sampleSelection(_ text: String = "Selected draft paragraph.") -> SelectionReader.Outcome {
        .selection(
            SelectionReader.Result(
                text: text,
                bundleID: "com.example.editor",
                isWeakAX: false
            )
        )
    }

    func testExpandFromSearchRoutesBuiltInAISnippetToPaletteAIWithoutTextInjection() {
        let delegate = AppDelegate()
        let selection = sampleSelection("Fix teh typos in this sentence.")
        let snippet = SnippetModel(
            title: "Proofread",
            triggerKeyword: ";proof",
            replacementText: "SHOULD NEVER BE PASTED",
            aiTransform: "proofread"
        )

        var capturedKind: AITransformKind?
        var capturedInstructions: String?
        var capturedSelection: SelectionReader.Outcome?
        var capturedOnStart: (() -> Void)?
        var injectedText = false

        delegate.paletteAIHandlerForTesting = { kind, instructions, _, receivedSelection, onStart in
            capturedKind = kind
            capturedInstructions = instructions
            capturedSelection = receivedSelection
            capturedOnStart = onStart
        }
        delegate.searchExpansionInjectorForTesting = { _, _, _, _ in
            injectedText = true
        }

        delegate.expandFromSearch(snippet, sourceApp: nil, selection: selection)

        XCTAssertEqual(capturedKind, .proofread)
        XCTAssertNil(capturedInstructions)
        XCTAssertEqual(capturedSelection, selection)
        XCTAssertNotNil(capturedOnStart)
        XCTAssertFalse(injectedText, "AI snippets must never fall through to MacroRenderer text injection.")
    }

    func testExpandFromSearchRoutesCustomAISnippetWithNormalizedInstructionsAndPreview() {
        let delegate = AppDelegate()
        let selection = sampleSelection("Hello world")
        let snippet = SnippetModel(
            title: "Translate to French",
            triggerKeyword: ";fr",
            replacementText: "  Translate to concise French.\n",
            aiTransform: "CUSTOM"
        )

        var capturedKind: AITransformKind?
        var capturedInstructions: String?
        var capturedSelection: SelectionReader.Outcome?
        var injectedText = false

        delegate.paletteAIHandlerForTesting = { kind, instructions, _, receivedSelection, _ in
            capturedKind = kind
            capturedInstructions = instructions
            capturedSelection = receivedSelection
        }
        delegate.searchExpansionInjectorForTesting = { _, _, _, _ in
            injectedText = true
        }

        delegate.expandFromSearch(snippet, sourceApp: nil, selection: selection)

        XCTAssertEqual(capturedKind, .custom)
        XCTAssertEqual(capturedInstructions, "Translate to concise French.")
        XCTAssertEqual(capturedSelection, selection)
        XCTAssertFalse(injectedText)

        let resolvedSelection = AIActionSelection(
            kind: capturedKind ?? .proofread,
            customInstructions: capturedInstructions
        )
        XCTAssertTrue(
            resolvedSelection.requiresPreview,
            "Custom AI snippets must force preview mode via AIActionSelection.requiresPreview."
        )
    }

    func testExpandFromSearchRefusesBlankCustomAISnippetWithoutModifyingDocument() {
        for blankBody in ["", "   \n\t  "] {
            let delegate = AppDelegate()
            let selection = sampleSelection("Keep this document untouched.")
            let snippet = SnippetModel(
                title: "Empty Custom AI",
                triggerKeyword: ";emptyai",
                replacementText: blankBody,
                aiTransform: "custom"
            )

            var refusedMessage: String?
            var invokedAI = false
            var injectedText = false

            delegate.blankCustomAIHandlerForTesting = { message, _ in
                refusedMessage = message
            }
            delegate.paletteAIHandlerForTesting = { _, _, _, _, _ in
                invokedAI = true
            }
            delegate.searchExpansionInjectorForTesting = { _, _, _, _ in
                injectedText = true
            }

            delegate.expandFromSearch(snippet, sourceApp: nil, selection: selection)

            XCTAssertEqual(refusedMessage, LocalizationManager.shared.s("ai.error.missingInstructions"))
            XCTAssertFalse(invokedAI, "Blank custom AI snippet must not invoke runPaletteAI.")
            XCTAssertFalse(injectedText, "Blank custom AI snippet must not inject text.")
        }
    }

    func testExpandFromSearchLeavesTextSnippetsOnMacroRendererPath() {
        let delegate = AppDelegate()
        let selection = sampleSelection("Unrelated selection")
        let snippet = SnippetModel(
            title: "Greeting",
            triggerKeyword: ";hi",
            replacementText: "Hello DevType"
        )

        var invokedAI = false
        var injectedSnippet: SnippetModel?
        var injectedResult: MacroExpansionResult?

        delegate.paletteAIHandlerForTesting = { _, _, _, _, _ in
            invokedAI = true
        }
        delegate.searchExpansionInjectorForTesting = { receivedSnippet, resolved, _, _ in
            injectedSnippet = receivedSnippet
            injectedResult = resolved
        }

        delegate.expandFromSearch(snippet, sourceApp: nil, selection: selection)

        XCTAssertFalse(invokedAI)
        XCTAssertEqual(injectedSnippet?.id, snippet.id)
        XCTAssertEqual(injectedResult?.text, "Hello DevType")
    }

    func testExpandFromSearchKeepsSecretGuardBeforeAIRouting() {
        let delegate = AppDelegate()
        let selection = sampleSelection("Selected text")
        let secretWithAI = SnippetModel(
            title: "Secret Token",
            triggerKeyword: ";sec",
            replacementText: "",
            aiTransform: "proofread",
            isSecret: true
        )

        var handledSecret = false
        var invokedAI = false
        var injectedText = false

        delegate.secretSearchHandlerForTesting = { _, _ in
            handledSecret = true
        }
        delegate.paletteAIHandlerForTesting = { _, _, _, _, _ in
            invokedAI = true
        }
        delegate.searchExpansionInjectorForTesting = { _, _, _, _ in
            injectedText = true
        }

        delegate.expandFromSearch(secretWithAI, sourceApp: nil, selection: selection)

        XCTAssertTrue(handledSecret, "Secret snippets must enter the snippet.isSecret branch first.")
        XCTAssertFalse(invokedAI, "Secret snippets must never reach runPaletteAI or AITransformFlow.")
        XCTAssertFalse(injectedText)
    }

    func testHandlePaletteSnippetActionForwardsSelectionIntoAIPath() {
        let delegate = AppDelegate()
        let selection = sampleSelection("Captured before palette opened")
        let snippet = SnippetModel(
            title: "Condense",
            triggerKeyword: ";short",
            replacementText: "",
            aiTransform: "condense"
        )

        var capturedKind: AITransformKind?
        var capturedSelection: SelectionReader.Outcome?

        delegate.paletteAIHandlerForTesting = { kind, _, _, receivedSelection, _ in
            capturedKind = kind
            capturedSelection = receivedSelection
        }

        delegate.handlePaletteSnippetAction(
            snippet,
            action: .expand,
            sourceApp: nil,
            selection: selection
        )

        XCTAssertEqual(capturedKind, .condense)
        XCTAssertEqual(capturedSelection, selection)
    }

    func testAISnippetOnStartIncrementsUsageCount() {
        let delegate = AppDelegate()
        let snippet = SnippetModel(
            title: "Rewrite",
            triggerKeyword: ";rw",
            replacementText: "",
            aiTransform: "rewrite"
        )
        let beforeCount = SnippetStore.shared.usageCount(forSnippetID: snippet.id)

        var capturedOnStart: (() -> Void)?
        delegate.paletteAIHandlerForTesting = { _, _, _, _, onStart in
            capturedOnStart = onStart
        }

        delegate.expandFromSearch(snippet, sourceApp: nil, selection: sampleSelection())
        XCTAssertEqual(
            SnippetStore.shared.usageCount(forSnippetID: snippet.id),
            beforeCount,
            "Usage count should increment when the AI transform starts, not before."
        )

        capturedOnStart?()

        XCTAssertEqual(
            SnippetStore.shared.usageCount(forSnippetID: snippet.id),
            beforeCount + 1,
            "Starting the AI transform must increment usage count for Command Palette ranking."
        )
    }

    func testPaletteAISnippetRoutingSourceContract() throws {
        let appDelegate = try SourceTree.text("Sources/DevTypeAppCore/AppDelegate.swift")

        let toggleBody = try SourceTree.functionBody("func toggleInlineSearch(", in: appDelegate)
        XCTAssertTrue(
            toggleBody.contains("handlePaletteSnippetAction("),
            "toggleInlineSearch must dispatch .snippet picks through handlePaletteSnippetAction."
        )
        XCTAssertTrue(
            toggleBody.contains("selection: selection"),
            "toggleInlineSearch must forward the captured selection on .snippet picks."
        )

        let expandBody = try SourceTree.functionBody("func expandFromSearch(", in: appDelegate)
        guard let secretRange = expandBody.range(of: "if snippet.isSecret"),
              let aiParseRange = expandBody.range(of: "AITransformKind.named(snippet.aiTransform)"),
              let runAIRange = expandBody.range(of: "runPaletteAI("),
              let macroRange = expandBody.range(of: "MacroRenderer.expand(") else {
            return XCTFail("expandFromSearch is missing one of its required routing guards.")
        }
        XCTAssertLessThan(
            secretRange.lowerBound,
            aiParseRange.lowerBound,
            "Secret guard must run before AI transform routing."
        )
        XCTAssertLessThan(
            aiParseRange.lowerBound,
            runAIRange.lowerBound,
            "AI transform parsing must precede runPaletteAI."
        )
        XCTAssertLessThan(
            runAIRange.lowerBound,
            macroRange.lowerBound,
            "AI snippets must return into runPaletteAI before MacroRenderer.expand."
        )
    }
}
