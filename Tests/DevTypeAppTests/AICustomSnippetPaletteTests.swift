import ExpanderEngine
import SourceTreeTestSupport
import XCTest
@testable import DevTypeAppCore

final class AICustomSnippetPaletteTests: XCTestCase {
    func testLoadItemsIncludesEnabledNonSecretAISnippetsAndRespectsModelAvailability() {
        let customSnippet = SnippetModel(
            title: "TL;DR Brief",
            triggerKeyword: ";tldr",
            replacementText: "Summarize in 3 crisp bullets",
            aiTransform: AITransformKind.custom.rawValue
        )
        let localAISnippet = SnippetModel(
            title: "Plain Prose",
            triggerKeyword: ";plain",
            replacementText: "",
            aiTransform: AITransformKind.removeMarkdown.rawValue
        )
        let disabledSnippet = SnippetModel(
            title: "Disabled AI",
            triggerKeyword: ";off",
            replacementText: "Should not appear",
            enabled: false,
            aiTransform: AITransformKind.custom.rawValue
        )
        let plainSnippet = SnippetModel(
            title: "Greeting",
            triggerKeyword: ";hi",
            replacementText: "Hello there"
        )
        let secretSnippet = SnippetModel(
            title: "Secret Token",
            triggerKeyword: ";sec",
            replacementText: "",
            isSecret: true
        )
        let disabledGroupSnippet = SnippetModel(
            title: "In Disabled Group",
            triggerKeyword: ";dg",
            replacementText: "Rewrite as haiku",
            aiTransform: AITransformKind.custom.rawValue
        )

        let groups = [
            SnippetGroup(
                name: "AI",
                enabled: true,
                snippets: [customSnippet, localAISnippet, disabledSnippet, plainSnippet, secretSnippet]
            ),
            SnippetGroup(
                name: "Paused",
                enabled: false,
                snippets: [disabledGroupSnippet]
            )
        ]

        let fullItems = AIActionPaletteItem.loadItems(modelAvailable: true, groups: groups)
        let fullCustomIDs = fullItems.compactMap { item -> UUID? in
            if case .customSnippet(let snippet) = item { return snippet.id }
            return nil
        }
        XCTAssertEqual(fullCustomIDs, [customSnippet.id, localAISnippet.id])

        let offlineItems = AIActionPaletteItem.loadItems(modelAvailable: false, groups: groups)
        let offlineCustomIDs = offlineItems.compactMap { item -> UUID? in
            if case .customSnippet(let snippet) = item { return snippet.id }
            return nil
        }
        XCTAssertEqual(offlineCustomIDs, [localAISnippet.id])
    }

    func testProjectionFiltersCustomSnippetsByTitleTriggerAndPromptText() {
        let customSnippet = SnippetModel(
            title: "Release Notes",
            triggerKeyword: ";relnotes",
            replacementText: "Convert commit list into customer-facing changelog bullets",
            aiTransform: AITransformKind.custom.rawValue
        )
        let items: [AIActionPaletteItem] = [
            .builtIn(.proofread),
            .customSnippet(customSnippet)
        ]

        XCTAssertEqual(
            AIActionPaletteProjection(actions: items, query: "release", localize: { $0 }).actions,
            [.customSnippet(customSnippet)]
        )
        XCTAssertEqual(
            AIActionPaletteProjection(actions: items, query: ";relnotes", localize: { $0 }).actions,
            [.customSnippet(customSnippet)]
        )
        XCTAssertEqual(
            AIActionPaletteProjection(actions: items, query: "changelog", localize: { $0 }).actions,
            [.customSnippet(customSnippet)]
        )
    }

    func testCustomPromptDraftPrePopulatesCustomTransformAndBody() {
        XCTAssertNil(AIActionPanel.customPromptDraft(from: "   \n  "))

        let draft = AIActionPanel.customPromptDraft(from: "  Convert to numbered action items  ")
        XCTAssertEqual(draft?.aiTransform, AITransformKind.custom.rawValue)
        XCTAssertEqual(draft?.replacementText, "Convert to numbered action items")
        XCTAssertEqual(draft?.isSecret, false)
    }

    func testCommandPaletteRoutesAISnippetsThroughRunPaletteAIAndCarriesSelection() throws {
        let hotkeys = try SourceTree.text("Sources/DevTypeAppCore/AppDelegate+Hotkeys.swift")
        XCTAssertTrue(
            hotkeys.contains("expandFromSearch(snippet, sourceApp: sourceApp, selection: selection)"),
            "handlePaletteSnippetAction must forward the captured selection into expandFromSearch."
        )

        let delivery = try SourceTree.text("Sources/DevTypeAppCore/AppDelegate+Delivery.swift")
        guard let secretGuard = delivery.range(of: "if snippet.isSecret"),
              let aiCheck = delivery.range(of: "AITransformKind.named(snippet.aiTransform)"),
              let runPaletteCall = delivery.range(of: "runPaletteAI(") else {
            return XCTFail("expandFromSearch must check AITransformKind.named after snippet.isSecret and route to runPaletteAI.")
        }
        XCTAssertLessThan(secretGuard.lowerBound, aiCheck.lowerBound)
        XCTAssertLessThan(aiCheck.lowerBound, runPaletteCall.lowerBound)
    }

    func testTypedAIPathExpandsCustomPromptMacrosBeforeGuardedErase() throws {
        let engine = try SourceTree.text("Sources/ExpanderEngine/Engine/EventTapEngine+Expansion.swift")
        guard let renderCall = engine.range(of: "AIPromptTemplateRenderer.render("),
              let eraseCall = engine.range(of: "performGuardedErase") else {
            return XCTFail("Typed AI path must render custom prompt templates before guarded erase.")
        }
        XCTAssertLessThan(renderCall.lowerBound, eraseCall.lowerBound)
    }
}
