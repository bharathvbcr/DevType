import AppKit
import ExpanderEngine
import XCTest
@testable import DevTypeAppCore

@MainActor
final class AppIntentActionPanelTests: XCTestCase {
    private var previousLanguage: AppLanguage = .system

    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
        previousLanguage = LocalizationManager.shared.language
        LocalizationManager.shared.language = .en
        AIPreviewPanel.close()
        AIActionPanel.close()
    }

    override func tearDown() {
        AIPreviewPanel.close()
        AIActionPanel.close()
        LocalizationManager.shared.language = previousLanguage
        super.tearDown()
    }

    func testAIClientIntentPrioritizesPromptEnhanceFirst() {
        let context = AppIntentContext(
            bundleID: "com.anthropic.claudefordesktop",
            browserURL: nil,
            profile: .aiClient,
            source: .bundleID
        )

        AIActionPanel.present(
            input: "make a rust parser",
            source: .live,
            savedCommands: [],
            intentContext: context,
            onPick: { _, _ in }
        )

        let builtInKinds = AIActionPanel.activePaletteItemsForTesting.compactMap { item -> AITransformKind? in
            if case .builtIn(let kind) = item { return kind }
            return nil
        }
        XCTAssertEqual(builtInKinds.first, .promptEnhance)
        XCTAssertEqual(
            Array(builtInKinds.prefix(AppIntentProfile.aiClient.prioritizedActions.count)),
            AppIntentProfile.aiClient.prioritizedActions
        )
    }

    func testCodeIntentPrioritizesCodeTransformsFirst() {
        let context = AppIntentContext(
            bundleID: "com.apple.dt.Xcode",
            browserURL: nil,
            profile: .code,
            source: .bundleID
        )

        AIActionPanel.present(
            input: "func foo() {}",
            source: .live,
            savedCommands: [],
            intentContext: context,
            onPick: { _, _ in }
        )

        let builtInKinds = AIActionPanel.activePaletteItemsForTesting.compactMap { item -> AITransformKind? in
            if case .builtIn(let kind) = item { return kind }
            return nil
        }
        XCTAssertEqual(builtInKinds.first, .fixCode)
        XCTAssertEqual(
            Array(builtInKinds.prefix(AppIntentProfile.code.prioritizedActions.count)),
            AppIntentProfile.code.prioritizedActions
        )
    }

    func testEmailIntentPrioritizesEmailTransformsFirst() {
        let context = AppIntentContext(
            bundleID: "com.apple.mail",
            browserURL: nil,
            profile: .email,
            source: .bundleID
        )

        AIActionPanel.present(
            input: "hi can we move the meeting",
            source: .live,
            savedCommands: [],
            intentContext: context,
            onPick: { _, _ in }
        )

        let builtInKinds = AIActionPanel.activePaletteItemsForTesting.compactMap { item -> AITransformKind? in
            if case .builtIn(let kind) = item { return kind }
            return nil
        }
        XCTAssertEqual(builtInKinds.first, .formal)
        XCTAssertEqual(
            Array(builtInKinds.prefix(AppIntentProfile.email.prioritizedActions.count)),
            AppIntentProfile.email.prioritizedActions
        )
    }

    func testActionOrderOverrideTakesPrecedenceOverIntentProfile() {
        let context = AppIntentContext(
            bundleID: "com.apple.mail",
            browserURL: nil,
            profile: .email,
            source: .bundleID
        )

        AIActionPanel.present(
            input: "hello world",
            source: .live,
            savedCommands: [],
            intentContext: context,
            actionOrderOverride: [.bulletize, .condense],
            onPick: { _, _ in }
        )

        let builtInKinds = AIActionPanel.activePaletteItemsForTesting.compactMap { item -> AITransformKind? in
            if case .builtIn(let kind) = item { return kind }
            return nil
        }
        XCTAssertEqual(Array(builtInKinds.prefix(2)), [.bulletize, .condense])
    }

    func testSavedCommandsRemainPinnedAheadOfIntentRankedBuiltIns() {
        let saved = SnippetModel(
            title: "My Prompt",
            triggerKeyword: ";mp",
            replacementText: "Turn into an executive summary",
            isCaseSensitive: false,
            aiTransform: AITransformKind.custom.rawValue,
            isSecret: false
        )
        let context = AppIntentContext(
            bundleID: "com.anthropic.claudefordesktop",
            browserURL: nil,
            profile: .aiClient,
            source: .bundleID
        )

        AIActionPanel.present(
            input: "draft text",
            source: .live,
            savedCommands: [saved],
            intentContext: context,
            onPick: { _, _ in }
        )

        let items = AIActionPanel.activePaletteItemsForTesting
        XCTAssertEqual(items.first, .savedSnippet(saved))
        XCTAssertEqual(items.dropFirst().first, .builtIn(.promptEnhance))
    }

    func testModelUnavailableExcludesModelActionsEvenWhenPrioritizedByIntent() {
        let context = AppIntentContext(
            bundleID: "com.apple.dt.Xcode",
            browserURL: nil,
            profile: .code,
            source: .bundleID
        )

        AIActionPanel.present(
            input: "# Heading",
            source: .live,
            modelUnavailable: .modelNotReady,
            savedCommands: [],
            intentContext: context,
            actionOrderOverride: [.fixCode, .removeMarkdown],
            onPick: { _, _ in }
        )

        let builtInKinds = AIActionPanel.activePaletteItemsForTesting.compactMap { item -> AITransformKind? in
            if case .builtIn(let kind) = item { return kind }
            return nil
        }
        XCTAssertTrue(builtInKinds.allSatisfy { !$0.requiresModel })
        XCTAssertEqual(builtInKinds.first, .removeMarkdown)
    }

    func testResolveIntentContextNilSourceAppFallsBackToNeutral() async {
        let sync = AITransformFlow.resolveIntentContextSyncIfPossible(for: nil)
        XCTAssertEqual(sync, .neutral)

        let resolved = await AITransformFlow.resolveIntentContext(for: nil)
        XCTAssertEqual(resolved, .neutral)
    }
}
