import AppKit
import ExpanderEngine
import SourceTreeTestSupport
import XCTest
@testable import DevTypeAppCore

@MainActor
final class AITransformFlowTests: XCTestCase {
    private var previousLanguage: AppLanguage?

    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
        previousLanguage = LocalizationManager.shared.language
        LocalizationManager.shared.language = .en
        ToastPanel.dismiss()
        AIActionPanel.close()
        AIPreviewPanel.close()
    }

    override func tearDown() {
        ToastPanel.dismiss()
        AIActionPanel.close()
        AIPreviewPanel.close()
        if let previousLanguage {
            LocalizationManager.shared.language = previousLanguage
        } else {
            LocalizationManager.shared.language = .system
        }
        super.tearDown()
    }

    private func descendants(of view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap { descendants(of: $0) }
    }

    private func visibleToast(message: String) -> NSPanel? {
        NSApp.windows.compactMap { $0 as? NSPanel }.first { panel in
            guard panel.isVisible, let content = panel.contentView else { return false }
            return descendants(of: content)
                .compactMap { $0 as? NSTextField }
                .contains { $0.stringValue == message }
        }
    }

    /// ⌘C in many editors copies the current line when nothing is selected.
    func testClipboardCapturesAreAlwaysPreviewed() {
        let picked = AIActionSelection(kind: .proofread)
        XCTAssertTrue(AITransformFlow.forcesPreview(picked: picked, source: .clipboard))
        XCTAssertFalse(AITransformFlow.forcesPreview(picked: picked, source: .live))
        XCTAssertTrue(
            AITransformFlow.forcesPreview(
                picked: AIActionSelection(kind: .custom, customInstructions: "Shorten"),
                source: .live
            )
        )
    }

    func testLocalizedAvailabilityMapsReasonsToLocalizedStrings() {
        let loc = LocalizationManager.shared

        XCTAssertEqual(
            AITransformFlow.localizedAvailability(.unsupportedOS, loc: loc),
            loc.s("ai.availability.unsupportedOS")
        )
        XCTAssertEqual(
            AITransformFlow.localizedAvailability(.buildLacksFoundationModels, loc: loc),
            loc.s("ai.availability.buildLacksFoundationModels")
        )
        XCTAssertEqual(
            AITransformFlow.localizedAvailability(.deviceNotEligible, loc: loc),
            loc.s("ai.availability.deviceNotEligible")
        )
        XCTAssertEqual(
            AITransformFlow.localizedAvailability(.appleIntelligenceNotEnabled, loc: loc),
            loc.s("ai.availability.notEnabled")
        )
        XCTAssertEqual(
            AITransformFlow.localizedAvailability(.modelNotReady, loc: loc),
            loc.s("ai.availability.modelNotReady")
        )
    }

    func testLocalizedErrorMapsErrorsToLocalizedStrings() {
        let loc = LocalizationManager.shared

        XCTAssertEqual(
            AITransformFlow.localizedError(.unavailable(.unsupportedOS), loc: loc),
            loc.s("ai.availability.unsupportedOS")
        )
        XCTAssertEqual(
            AITransformFlow.localizedError(.busy, loc: loc),
            loc.s("ai.error.busy")
        )
        XCTAssertEqual(
            AITransformFlow.localizedError(.emptyInput, loc: loc),
            loc.s("ai.error.emptyInput")
        )
        XCTAssertEqual(
            AITransformFlow.localizedError(.missingInstructions, loc: loc),
            loc.s("ai.error.missingInstructions")
        )
        XCTAssertEqual(
            AITransformFlow.localizedError(.inputTooLarge(estimatedTokens: 123, contextSize: 45), loc: loc),
            loc.s("ai.error.inputTooLarge", 123, 45)
        )
        XCTAssertEqual(
            AITransformFlow.localizedError(.guardrailViolation, loc: loc),
            loc.s("ai.error.guardrail")
        )
        XCTAssertEqual(
            AITransformFlow.localizedError(.exceededContextWindowSize, loc: loc),
            loc.s("ai.error.contextWindow")
        )
        XCTAssertEqual(
            AITransformFlow.localizedError(.rateLimited, loc: loc),
            loc.s("ai.error.rateLimited")
        )
        XCTAssertEqual(
            AITransformFlow.localizedError(.unsupportedLanguageOrLocale, loc: loc),
            loc.s("ai.error.language")
        )
        XCTAssertEqual(
            AITransformFlow.localizedError(.assetsUnavailable, loc: loc),
            loc.s("ai.error.assets")
        )
        XCTAssertEqual(
            AITransformFlow.localizedError(.decodingFailure, loc: loc),
            loc.s("ai.error.decoding")
        )
        XCTAssertEqual(
            AITransformFlow.localizedError(.refusal, loc: loc),
            loc.s("ai.error.refusal")
        )
        XCTAssertEqual(
            AITransformFlow.localizedError(.concurrentRequests, loc: loc),
            loc.s("ai.error.busy")
        )
        XCTAssertEqual(
            AITransformFlow.localizedError(.unsupportedGuide, loc: loc),
            loc.s("ai.error.unsupportedGuide")
        )
        XCTAssertEqual(
            AITransformFlow.localizedError(.languageDrift, loc: loc),
            loc.s("ai.error.languageDrift")
        )
        XCTAssertEqual(
            AITransformFlow.localizedError(.unexpectedRewrite, loc: loc),
            loc.s("ai.error.unexpectedRewrite")
        )
        XCTAssertEqual(
            AITransformFlow.localizedError(.promptEcho, loc: loc),
            loc.s("ai.error.promptEcho")
        )
        XCTAssertEqual(
            AITransformFlow.localizedError(.discarded, loc: loc),
            loc.s("ai.error.discarded")
        )
        XCTAssertEqual(
            AITransformFlow.localizedError(.unknown("prompt copied"), loc: loc),
            loc.s("ai.error.unknown", "prompt copied")
        )
        XCTAssertEqual(
            AITransformFlow.localizedError(.unknown(""), loc: loc),
            loc.s("ai.error.unknown", "—")
        )
        XCTAssertEqual(
            AITransformFlow.localizedError(.deferredBySystem, loc: loc),
            loc.s("ai.error.deferredBySystem")
        )
    }

    /// The memory-pressure refusal must read as itself, not as the framework's raw
    /// "SensitiveContentAnalysisML error 15" through `.unknown`.
    func testDeferredBySystemTellsTheUserWhatToDo() {
        let message = AITransformFlow.localizedError(.deferredBySystem, loc: LocalizationManager.shared)
        XCTAssertTrue(message.contains("memory"), message)
        XCTAssertTrue(message.contains("try again"), message)
        XCTAssertFalse(message.contains("ai.error."), "raw key rendered: \(message)")
    }

    /// Spoken AI failures map all actionable errors through `AITransformFlow.localizedError(_:loc:)`
    /// and classify transient errors as retryable for the recovery popover.
    func testVoiceHUDMapsActionableAIErrorsAndClassifiesRetryableCases() {
        let loc = LocalizationManager.shared
        let actionable: [AITransformError] = [
            .deferredBySystem,
            .rateLimited,
            .guardrailViolation,
            .busy,
            .concurrentRequests,
            .inputTooLarge(estimatedTokens: 200, contextSize: 100),
            .unknown("x")
        ]
        for error in actionable {
            XCTAssertEqual(
                VoiceDictationController.aiFailureMessage(error, loc: loc),
                AITransformFlow.localizedError(error, loc: loc)
            )
        }
        XCTAssertEqual(
            VoiceDictationController.aiFailureMessage(.discarded, loc: loc),
            loc.s("voice.ai.failed")
        )

        XCTAssertTrue(VoiceDictationController.isRetryableAIError(.rateLimited))
        XCTAssertTrue(VoiceDictationController.isRetryableAIError(.deferredBySystem))
        XCTAssertTrue(VoiceDictationController.isRetryableAIError(.busy))
        XCTAssertTrue(VoiceDictationController.isRetryableAIError(.concurrentRequests))
        XCTAssertFalse(VoiceDictationController.isRetryableAIError(.guardrailViolation))
        XCTAssertFalse(VoiceDictationController.isRetryableAIError(.emptyInput))
        XCTAssertFalse(VoiceDictationController.isRetryableAIError(.unavailable(.unsupportedOS)))
    }

    func testRunUsesLocalTransformOnDirectMode() {
        AIUndoStore.clear()
        AIPreferences.setOutputMode(.direct, for: .removeMarkdown)
        defer {
            AIPreferences.resetOutputMode(for: .removeMarkdown)
            AIUndoStore.clear()
        }

        let input = "**hello**"
        var injected: String?
        var replaced: SelectionReplacement?
        AITransformFlow.run(
            input: input,
            kind: .removeMarkdown,
            sourceApp: nil,
            customInstructions: nil,
            forcePreview: false,
            replacing: SelectionReplacement(original: input),
            onInject: { text, _, replacing in
                injected = text
                replaced = replacing
            }
        )

        XCTAssertEqual(injected, "hello")
        XCTAssertTrue(AIUndoStore.hasUndo)
        XCTAssertEqual(AIUndoStore.stashedOriginal(), input)
        // The selection the result must overwrite reaches delivery with it. Without it the
        // pipeline cannot tell a lost selection from a live one, and pastes beside the original.
        XCTAssertEqual(replaced?.original, input)
        XCTAssertEqual(replaced?.requiresEvidence, true)
    }

    func testOnlyAClipboardCaptureDeliversWithoutRequiringEvidence() {
        let live = SelectionReader.Result(text: "hi", bundleID: "com.apple.MobileSMS", isWeakAX: true, source: .live)
        let cached = SelectionReader.Result(text: "hi", bundleID: "com.apple.MobileSMS", isWeakAX: true, source: .cached)
        let copied = SelectionReader.Result(text: "hi", bundleID: "com.example", isWeakAX: true, source: .clipboard)
        XCTAssertEqual(live.replacement?.requiresEvidence, true)
        XCTAssertEqual(cached.replacement?.requiresEvidence, true)
        XCTAssertEqual(copied.replacement?.requiresEvidence, false)
    }

    func testPresentFromHotkeyWhenAIDisabled() throws {
        let original = AIPreferences.isEnabled
        AIPreferences.isEnabled = false
        defer { AIPreferences.isEnabled = original }

        DevTypeAlert.presenterOverride = { _, _, _, _, _, _ in
            XCTFail("Transient AI hotkey errors must use ToastPanel instead of modal DevTypeAlert")
        }
        defer { DevTypeAlert.presenterOverride = nil }

        AITransformFlow.presentFromHotkey { _, _, _ in }

        let loc = LocalizationManager.shared
        let toast = try XCTUnwrap(visibleToast(message: loc.s("ai.alert.disabled.title")))
        XCTAssertFalse(toast.canBecomeKey)
        XCTAssertFalse(toast.canBecomeMain)
        let labels = descendants(of: try XCTUnwrap(toast.contentView))
            .compactMap { $0 as? NSTextField }
            .map(\.stringValue)
        XCTAssertTrue(labels.contains(loc.s("ai.alert.disabled.message")))
    }

    func testPresentFromSandboxOpensActionPanelByDefaultWhenUnset() {
        // An earlier test's "AI Is Off" toast may still be fading out (ToastPanel.dismiss
        // animates); the assertion below is about this call, so start from a clear screen.
        let loc = LocalizationManager.shared
        let deadline = Date().addingTimeInterval(10)
        while visibleToast(message: loc.s("ai.alert.disabled.title")) != nil, Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        }
        XCTAssertNil(
            visibleToast(message: loc.s("ai.alert.disabled.title")),
            "precondition: no earlier AI-off toast still on screen"
        )
        let saved = UserDefaults.standard.object(forKey: AIPreferences.enabledKey)
        UserDefaults.standard.removeObject(forKey: AIPreferences.enabledKey)
        defer {
            AIActionPanel.close()
            if let saved {
                UserDefaults.standard.set(saved, forKey: AIPreferences.enabledKey)
            } else {
                UserDefaults.standard.removeObject(forKey: AIPreferences.enabledKey)
            }
            SelectionMonitor.shared.syncWithPreferences()
        }

        AITransformFlow.presentFromSandbox(input: "**hello** sandbox") { _ in }

        // Without a ready Apple Intelligence model the picker opens after a bounded availability
        // probe instead of synchronously.
        let openDeadline = Date().addingTimeInterval(AITransformRouter.defaultInteractiveProbeBudget + 5)
        while !AIActionPanel.isOpen, Date() < openDeadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        }
        XCTAssertTrue(AIActionPanel.isOpen, "Fresh installs must open AIActionPanel from Home sandbox without an AI Is Off block")
        XCTAssertNil(visibleToast(message: loc.s("ai.alert.disabled.title")))
    }

    func testPresentFromSandboxWhenAIDisabledShowsToastPanel() throws {
        let original = AIPreferences.isEnabled
        AIPreferences.isEnabled = false
        defer {
            AIActionPanel.close()
            AIPreferences.isEnabled = original
        }

        DevTypeAlert.presenterOverride = { _, _, _, _, _, _ in
            XCTFail("Transient AI sandbox errors must use ToastPanel instead of modal DevTypeAlert")
        }
        defer { DevTypeAlert.presenterOverride = nil }

        AITransformFlow.presentFromSandbox(input: "**hello** sandbox") { _ in }

        let loc = LocalizationManager.shared
        XCTAssertFalse(AIActionPanel.isOpen)
        let toast = try XCTUnwrap(visibleToast(message: loc.s("ai.alert.disabled.title")))
        XCTAssertFalse(toast.canBecomeKey)
        XCTAssertFalse(toast.canBecomeMain)
        let labels = descendants(of: try XCTUnwrap(toast.contentView))
            .compactMap { $0 as? NSTextField }
            .map(\.stringValue)
        XCTAssertTrue(labels.contains(loc.s("ai.alert.disabled.message")))
    }

    func testPresentFromEngineForcesPreview() {
        AITransformFlow.presentFromEngine(
            input: "test text",
            kind: .removeMarkdown,
            sourceApp: nil,
            customInstructions: nil
        ) { _, _, _ in }
    }

    func testRunDirectWithEmptyTextAlert() throws {
        AIPreferences.setOutputMode(.direct, for: .removeMarkdown)
        defer { AIPreferences.resetOutputMode(for: .removeMarkdown) }

        DevTypeAlert.presenterOverride = { _, _, _, _, _, _ in
            XCTFail("Transient direct-mode errors must use ToastPanel instead of modal DevTypeAlert")
        }
        defer { DevTypeAlert.presenterOverride = nil }

        AITransformFlow.run(
            input: "   ",
            kind: .removeMarkdown,
            sourceApp: nil,
            customInstructions: nil,
            forcePreview: false,
            replacing: nil
        ) { _, _, _ in }

        let loc = LocalizationManager.shared
        let toast = try XCTUnwrap(visibleToast(message: loc.s("ai.alert.failed.title")))
        XCTAssertFalse(toast.canBecomeKey)
        XCTAssertFalse(toast.canBecomeMain)
    }

    func testRunDirectFailureAlert() throws {
        AIPreferences.setOutputMode(.direct, for: .custom)
        defer { AIPreferences.resetOutputMode(for: .custom) }

        DevTypeAlert.presenterOverride = { _, _, _, _, _, _ in
            XCTFail("Transient direct-mode failures must use ToastPanel instead of modal DevTypeAlert")
        }
        defer { DevTypeAlert.presenterOverride = nil }

        AITransformFlow.run(
            input: "hello",
            kind: .custom,
            sourceApp: nil,
            customInstructions: nil,
            forcePreview: false,
            replacing: nil
        ) { _, _, _ in }

        let loc = LocalizationManager.shared
        let expectedTitles = [
            loc.s("ai.alert.failed.title"),
            loc.s("ai.alert.unavailable.title")
        ]
        let deadline = Date().addingTimeInterval(5.0)
        var foundToast: NSPanel?
        while Date() < deadline {
            foundToast = expectedTitles.compactMap { visibleToast(message: $0) }.first
            if foundToast != nil { break }
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.02))
        }

        let toast = try XCTUnwrap(foundToast, "Expected non-blocking toast for direct failure")
        XCTAssertFalse(toast.canBecomeKey)
        XCTAssertFalse(toast.canBecomeMain)
    }

    // MARK: - Shared AI Snippet Resolution & Execution Routing

    func testResolveSnippetMatchesTypedExpansionContract() {
        let plain = SnippetModel(title: "Sig", triggerKeyword: ";sig", replacementText: "Best")
        XCTAssertEqual(AITransformFlow.resolveSnippet(plain), .notAITransform)

        let builtIn = SnippetModel(
            title: "Proofread",
            triggerKeyword: ":fix",
            replacementText: "",
            aiTransform: AITransformKind.proofread.rawValue
        )
        XCTAssertEqual(
            AITransformFlow.resolveSnippet(builtIn),
            .ready(AIActionSelection(kind: .proofread, customInstructions: nil))
        )

        // Legacy built-in AI snippets carrying instructional replacementText must never treat it
        // as custom instructions.
        let legacyBuiltIn = SnippetModel(
            title: "Proofread",
            triggerKeyword: ":fix",
            replacementText: "Select text, then type this trigger.",
            aiTransform: "PROOFREAD"
        )
        XCTAssertEqual(
            AITransformFlow.resolveSnippet(legacyBuiltIn),
            .ready(AIActionSelection(kind: .proofread, customInstructions: nil))
        )

        let custom = SnippetModel(
            title: "Haiku",
            triggerKeyword: ":hk",
            replacementText: "  Rewrite as a haiku  ",
            aiTransform: AITransformKind.custom.rawValue
        )
        XCTAssertEqual(
            AITransformFlow.resolveSnippet(custom),
            .ready(AIActionSelection(kind: .custom, customInstructions: "Rewrite as a haiku"))
        )

        let blankCustom = SnippetModel(
            title: "Blank Custom",
            triggerKeyword: ":bc",
            replacementText: "   \n ",
            aiTransform: AITransformKind.custom.rawValue
        )
        XCTAssertEqual(AITransformFlow.resolveSnippet(blankCustom), .missingCustomInstructions)

        let unknown = SnippetModel(
            title: "Unknown",
            triggerKeyword: ":unk",
            replacementText: "Should never paste",
            aiTransform: "doesnotexist"
        )
        XCTAssertEqual(AITransformFlow.resolveSnippet(unknown), .unknownKind("doesnotexist"))
    }

    func testPresentFromSnippetCommandPaletteRunsLocalTransformOnCapturedSelection() {
        let originalEnabled = AIPreferences.isEnabled
        AIPreferences.isEnabled = true
        AIPreferences.setOutputMode(.direct, for: .removeMarkdown)
        AIUndoStore.clear()
        defer {
            AIPreferences.isEnabled = originalEnabled
            AIPreferences.resetOutputMode(for: .removeMarkdown)
            AIUndoStore.clear()
        }

        // Legacy instructional replacementText must never be pasted when the AI snippet runs.
        let snippet = SnippetModel(
            title: "Remove Markdown",
            triggerKeyword: ":md",
            replacementText: "Select text, then type this trigger.",
            aiTransform: AITransformKind.removeMarkdown.rawValue
        )
        let captured = SelectionReader.Result(
            text: "**bold** text",
            bundleID: "com.apple.TextEdit",
            isWeakAX: false,
            source: .live
        )

        var injectedText: String?
        var injectedReplacement: SelectionReplacement?
        AITransformFlow.presentFromSnippet(
            snippet,
            sourceApp: nil,
            selectionSource: .captured(.selection(captured)),
            onInject: { text, _, replacing in
                injectedText = text
                injectedReplacement = replacing
            }
        )

        XCTAssertEqual(injectedText, "bold text")
        XCTAssertEqual(injectedReplacement?.original, "**bold** text")
    }

    func testPresentFromSnippetRecentMenuReadsLiveSelectionAndRunsTransform() {
        let originalEnabled = AIPreferences.isEnabled
        AIPreferences.isEnabled = true
        AIPreferences.setOutputMode(.direct, for: .removeMarkdown)
        AIUndoStore.clear()
        defer {
            AIPreferences.isEnabled = originalEnabled
            AIPreferences.resetOutputMode(for: .removeMarkdown)
            AIUndoStore.clear()
        }

        let snippet = SnippetModel(
            title: "Remove Markdown",
            triggerKeyword: ":md",
            replacementText: "",
            aiTransform: AITransformKind.removeMarkdown.rawValue
        )
        let liveSelection = SelectionReader.Result(
            text: "_italic_ phrase",
            bundleID: "com.apple.TextEdit",
            isWeakAX: false,
            source: .live
        )

        var didReadLive = false
        var injectedText: String?
        AITransformFlow.presentFromSnippet(
            snippet,
            sourceApp: nil,
            selectionSource: .readLive,
            isOwnProcess: { _ in false },
            readLiveSelection: { completion in
                didReadLive = true
                completion(.selection(liveSelection))
            },
            onInject: { text, _, _ in
                injectedText = text
            }
        )

        XCTAssertTrue(didReadLive)
        XCTAssertEqual(injectedText, "italic phrase")
    }

    func testPresentFromSnippetRespectsAIDisabledAndBlankCustomInstructions() {
        let originalEnabled = AIPreferences.isEnabled
        defer { AIPreferences.isEnabled = originalEnabled }

        DevTypeAlert.presenterOverride = { _, _, _, _, _, _ in
            XCTFail("Snippet AI refusals must use ToastPanel instead of modal DevTypeAlert")
        }
        defer { DevTypeAlert.presenterOverride = nil }

        let loc = LocalizationManager.shared
        let captured = SelectionReader.Result(
            text: "Hello",
            bundleID: "com.apple.TextEdit",
            isWeakAX: false,
            source: .live
        )

        // Disabled AI gate blocks execution.
        AIPreferences.isEnabled = false
        let builtIn = SnippetModel(
            title: "Remove Markdown",
            triggerKeyword: ":md",
            replacementText: "Must never paste",
            aiTransform: AITransformKind.removeMarkdown.rawValue
        )
        var injectedCount = 0
        AITransformFlow.presentFromSnippet(
            builtIn,
            sourceApp: nil,
            selectionSource: .captured(.selection(captured)),
            onInject: { _, _, _ in injectedCount += 1 }
        )
        XCTAssertEqual(injectedCount, 0)
        XCTAssertNotNil(visibleToast(message: loc.s("ai.alert.disabled.title")))

        // Blank custom instructions are refused without pasting.
        ToastPanel.dismiss()
        AIPreferences.isEnabled = true
        let blankCustom = SnippetModel(
            title: "Custom",
            triggerKeyword: ":ai",
            replacementText: "   ",
            aiTransform: AITransformKind.custom.rawValue
        )
        AITransformFlow.presentFromSnippet(
            blankCustom,
            sourceApp: nil,
            selectionSource: .captured(.selection(captured)),
            onInject: { _, _, _ in injectedCount += 1 }
        )
        XCTAssertEqual(injectedCount, 0)
        XCTAssertNotNil(visibleToast(message: loc.s("ai.alert.failed.title")))
    }

    func testAppDelegatePaletteAndRecentRoutesAISnippetsToAITransformFlow() {
        let originalEnabled = AIPreferences.isEnabled
        AIPreferences.isEnabled = false
        defer { AIPreferences.isEnabled = originalEnabled }

        let loc = LocalizationManager.shared
        let delegate = AppDelegate()
        let aiSnippet = SnippetModel(
            title: "Proofread",
            triggerKeyword: ":fix",
            replacementText: "Legacy prompt text that must never be pasted",
            aiTransform: AITransformKind.proofread.rawValue
        )
        let captured = SelectionReader.Result(
            text: "Teh quick brown fox",
            bundleID: "com.apple.TextEdit",
            isWeakAX: false,
            source: .live
        )

        // Command Palette path forwards captured selection into AITransformFlow (hits AI disabled gate).
        delegate.handlePaletteSnippetAction(
            aiSnippet,
            action: .expand,
            sourceApp: nil,
            selection: .selection(captured)
        )
        XCTAssertNotNil(
            visibleToast(message: loc.s("ai.alert.disabled.title")),
            "Command Palette AI snippet launch must route through AITransformFlow"
        )

        // Recent Snippets path (selection == nil) also routes through AITransformFlow.
        ToastPanel.dismiss()
        delegate.expandFromSearch(aiSnippet, sourceApp: nil)
        XCTAssertNotNil(
            visibleToast(message: loc.s("ai.alert.disabled.title")),
            "Recent Snippets AI launch must route through AITransformFlow"
        )
    }

    // MARK: - Integration: one prompt coordinator (#165 + #239)

    func testFreeFormCustomInstructionsReachTheModelVerbatim() {
        // Text typed into AIActionPanel's custom field or the Home sandbox is not a template:
        // {{clipboard}} must not pull clipboard contents into the model request.
        var sentInstructions: String??
        AITransformFlow.resolvePromptAndRun(
            input: "Hello",
            picked: AIActionSelection(kind: .custom, customInstructions: "Mention {{clipboard}} and {{snippet:;sig}}"),
            sourceApp: nil,
            forcePreview: false,
            replacing: nil,
            nestedSnippetLookup: { _ in "Expanded" },
            clipboardText: "SECRET-CLIPBOARD",
            runStep: { instructions, _ in sentInstructions = .some(instructions) },
            onInject: { _, _, _ in }
        )
        XCTAssertEqual(sentInstructions, .some("Mention {{clipboard}} and {{snippet:;sig}}"))
    }

    func testSavedCustomSnippetPromptIsTemplateExpanded() {
        var sentInstructions: String??
        AITransformFlow.resolvePromptAndRun(
            input: "Hello",
            picked: AIActionSelection(
                kind: .custom,
                customInstructions: "Mention {{clipboard}}",
                snippetID: UUID(),
                snippetTitle: "Saved"
            ),
            sourceApp: nil,
            forcePreview: false,
            replacing: nil,
            nestedSnippetLookup: { _ in nil },
            clipboardText: "RFC-42",
            runStep: { instructions, _ in sentInstructions = .some(instructions) },
            onInject: { _, _, _ in }
        )
        XCTAssertEqual(sentInstructions, .some("Mention RFC-42"))
    }

    func testSnippetUsageIsRecordedOnlyWhenAResultIsDelivered() {
        let snippetID = UUID()
        var used: [UUID] = []
        var deliver: AITransformFlow.Inject?
        var injected: [String] = []
        AITransformFlow.resolvePromptAndRun(
            input: "Hello",
            picked: AIActionSelection(kind: .proofread, snippetID: snippetID, snippetTitle: "Fix"),
            sourceApp: nil,
            forcePreview: false,
            replacing: nil,
            nestedSnippetLookup: { _ in nil },
            clipboardText: nil,
            onSnippetUsed: { used.append($0) },
            runStep: { _, onInject in deliver = onInject },
            onInject: { text, _, _ in injected.append(text) }
        )
        XCTAssertEqual(used, [], "A run that has not delivered (cancelled preview, failed model) is not a use")
        deliver?("Fixed", nil, nil)
        XCTAssertEqual(used, [snippetID])
        XCTAssertEqual(injected, ["Fixed"])
    }

    func testPresentFromSnippetExpandsSavedCustomPromptTemplates() {
        let originalEnabled = AIPreferences.isEnabled
        AIPreferences.isEnabled = true
        defer { AIPreferences.isEnabled = originalEnabled }

        let snippet = SnippetModel(
            title: "Sign off",
            triggerKeyword: ":sign",
            replacementText: "Rewrite and end with {{snippet:;sig}}",
            aiTransform: AITransformKind.custom.rawValue
        )
        let captured = SelectionReader.Result(
            text: "Hello",
            bundleID: "com.apple.TextEdit",
            isWeakAX: false,
            source: .live
        )
        var sentInstructions: String??
        AITransformFlow.presentFromSnippet(
            snippet,
            sourceApp: nil,
            selectionSource: .captured(.selection(captured)),
            nestedSnippetLookup: { { name in name == ";sig" ? "Best, Sam" : nil } },
            modelAvailability: { .available },
            runStep: { instructions, _ in sentInstructions = .some(instructions) },
            onInject: { _, _, _ in }
        )
        XCTAssertEqual(sentInstructions, .some("Rewrite and end with Best, Sam"))
    }

    func testPresentFromDirectHotkeyFallsBackToAsyncProbeOnColdCache() async throws {
        let originalEnabled = AIPreferences.isEnabled
        AIPreferences.isEnabled = true
        defer { AIPreferences.isEnabled = originalEnabled }

        let loc = LocalizationManager.shared
        let liveSelection = SelectionReader.Result(
            text: "Hello world",
            bundleID: "com.apple.TextEdit",
            isWeakAX: false,
            source: .live
        )

        var ranTransform = false
        AITransformFlow.presentFromDirectHotkey(
            selection: AIActionSelection(kind: .proofread),
            loc: loc,
            isOwnProcess: { _ in false },
            readLiveSelection: { completion in
                completion(.selection(liveSelection))
            },
            modelAvailability: { .unavailable(.localServerUnreachable) },
            probeModelAvailability: { .available },
            runStep: { _, _ in ranTransform = true },
            onInject: { _, _, _ in }
        )

        let deadline = Date().addingTimeInterval(10)
        while !ranTransform, Date() < deadline {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertTrue(
            ranTransform,
            "Direct hotkey must await live async availability probe instead of failing on cold cache"
        )
        XCTAssertNil(visibleToast(message: loc.s("ai.alert.unavailable.title")))

        // When the live async probe confirms unavailability, show the unavailable toast.
        ToastPanel.dismiss()
        var ranWhenOffline = false
        AITransformFlow.presentFromDirectHotkey(
            selection: AIActionSelection(kind: .proofread),
            loc: loc,
            isOwnProcess: { _ in false },
            readLiveSelection: { completion in
                completion(.selection(liveSelection))
            },
            modelAvailability: { .unavailable(.localServerUnreachable) },
            probeModelAvailability: { .unavailable(.localServerUnreachable) },
            runStep: { _, _ in ranWhenOffline = true },
            onInject: { _, _, _ in }
        )

        let offlineDeadline = Date().addingTimeInterval(10)
        while visibleToast(message: loc.s("ai.alert.unavailable.title")) == nil, Date() < offlineDeadline {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertFalse(ranWhenOffline)
        XCTAssertNotNil(visibleToast(message: loc.s("ai.alert.unavailable.title")))
    }

    func testPresentFromSnippetFallsBackToAsyncProbeOnColdCache() async throws {
        let originalEnabled = AIPreferences.isEnabled
        AIPreferences.isEnabled = true
        defer { AIPreferences.isEnabled = originalEnabled }

        let loc = LocalizationManager.shared
        let snippet = SnippetModel(
            title: "Proofread",
            triggerKeyword: ":fix",
            replacementText: "",
            aiTransform: AITransformKind.proofread.rawValue
        )
        let captured = SelectionReader.Result(
            text: "Teh quick brown fox",
            bundleID: "com.apple.TextEdit",
            isWeakAX: false,
            source: .live
        )

        var ranTransform = false
        AITransformFlow.presentFromSnippet(
            snippet,
            sourceApp: nil,
            selectionSource: .captured(.selection(captured)),
            loc: loc,
            modelAvailability: { .unavailable(.localServerUnreachable) },
            probeModelAvailability: { .available },
            runStep: { _, _ in ranTransform = true },
            onInject: { _, _, _ in }
        )

        let deadline = Date().addingTimeInterval(10)
        while !ranTransform, Date() < deadline {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertTrue(
            ranTransform,
            "Saved AI snippet must await live async availability probe instead of failing on cold cache"
        )
        XCTAssertNil(visibleToast(message: loc.s("ai.alert.unavailable.title")))

        // When the live async probe confirms unavailability, show the unavailable toast.
        ToastPanel.dismiss()
        var ranWhenOffline = false
        AITransformFlow.presentFromSnippet(
            snippet,
            sourceApp: nil,
            selectionSource: .captured(.selection(captured)),
            loc: loc,
            modelAvailability: { .unavailable(.localServerUnreachable) },
            probeModelAvailability: { .unavailable(.localServerUnreachable) },
            runStep: { _, _ in ranWhenOffline = true },
            onInject: { _, _, _ in }
        )

        let offlineDeadline = Date().addingTimeInterval(10)
        while visibleToast(message: loc.s("ai.alert.unavailable.title")) == nil, Date() < offlineDeadline {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertFalse(ranWhenOffline)
        XCTAssertNotNil(visibleToast(message: loc.s("ai.alert.unavailable.title")))
    }

    /// Every user-initiated availability fallback asks the router for a fresh probe. The plain
    /// `availability()` honours a recent `.unavailable` for five seconds, so a server the user
    /// just started would still read as unreachable.
    func testUserInitiatedAvailabilityFallbacksBypassTheUnavailableCache() throws {
        let files = [
            "Sources/DevTypeAppCore/AITransformFlow.swift",
            "Sources/DevTypeAppCore/AIPreviewPanel.swift",
            "Sources/DevTypeAppCore/AppDelegate+Palette.swift",
            "Sources/DevTypeAppCore/Preferences/AIPreferencesViewController.swift"
        ]
        for path in files {
            let source = try SourceTree.text(path)
            XCTAssertFalse(
                source.contains("AITransformRouter.shared.availability()"),
                "\(path) must use refreshedAvailability for a user-initiated probe"
            )
            XCTAssertTrue(source.contains("AITransformRouter.shared.refreshedAvailability("), path)
        }
        let flowSource = try SourceTree.text("Sources/DevTypeAppCore/AITransformFlow.swift")
        XCTAssertTrue(
            flowSource.contains("interactiveBudget: AITransformRouter.defaultInteractiveProbeBudget"),
            "Interactive hotkey, snippet, and sandbox flows must bound probe waiting"
        )
        let prefsSource = try SourceTree.text("Sources/DevTypeAppCore/Preferences/AIPreferencesViewController.swift")
        XCTAssertTrue(
            prefsSource.contains("AITransformRouter.shared.refreshedAvailability()"),
            "Preferences explicit Refresh must keep the full unbounded readiness probe timeout"
        )
    }

    // Ported from #296 (closed in favour of #298): a superseded hotkey or snippet trigger must
    // drop its pending async availability probe instead of running the stale transform.

    func testPresentFromDirectHotkeyDropsStaleProbeWhenSuperseded() {
        let originalEnabled = AIPreferences.isEnabled
        AIPreferences.isEnabled = true
        defer { AIPreferences.isEnabled = originalEnabled }

        let captured = SelectionReader.Result(
            text: "Hello",
            bundleID: "com.apple.TextEdit",
            isWeakAX: false,
            source: .live
        )
        let firstProbeGate = StaleProbeAvailabilityGate()
        var firstRunCount = 0
        var secondRunCount = 0

        AITransformFlow.presentFromDirectHotkey(
            selection: AIActionSelection(kind: .proofread),
            isOwnProcess: { _ in false },
            readLiveSelection: { $0(.selection(captured)) },
            modelAvailability: { .unavailable(.localServerUnreachable) },
            probeModelAvailability: { await firstProbeGate.wait() },
            runStep: { _, _ in firstRunCount += 1 },
            onInject: { _, _, _ in }
        )

        // A second hotkey supersedes the first while its async probe is still pending.
        AITransformFlow.presentFromDirectHotkey(
            selection: AIActionSelection(kind: .proofread),
            isOwnProcess: { _ in false },
            readLiveSelection: { $0(.selection(captured)) },
            modelAvailability: { .available },
            probeModelAvailability: { .available },
            runStep: { _, _ in secondRunCount += 1 },
            onInject: { _, _, _ in }
        )
        Task { await firstProbeGate.resolve(with: .available) }
        let settleDeadline = Date().addingTimeInterval(0.15)
        while Date() < settleDeadline {
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
        XCTAssertEqual(secondRunCount, 1)
        XCTAssertEqual(firstRunCount, 0, "A superseded direct-hotkey probe must be dropped")
    }

    func testPresentFromSnippetDropsStaleProbeWhenSuperseded() {
        let originalEnabled = AIPreferences.isEnabled
        AIPreferences.isEnabled = true
        defer { AIPreferences.isEnabled = originalEnabled }

        let snippet1 = SnippetModel(
            title: "Proofread",
            triggerKeyword: ":fix",
            replacementText: "",
            aiTransform: AITransformKind.proofread.rawValue
        )
        let snippet2 = SnippetModel(
            title: "Proofread again",
            triggerKeyword: ":fix2",
            replacementText: "",
            aiTransform: AITransformKind.proofread.rawValue
        )
        let captured = SelectionReader.Result(
            text: "Hello world",
            bundleID: "com.apple.TextEdit",
            isWeakAX: false,
            source: .live
        )
        let firstProbeGate = StaleProbeAvailabilityGate()
        var firstRuns = 0
        var secondRuns = 0

        AITransformFlow.presentFromSnippet(
            snippet1,
            sourceApp: nil,
            selectionSource: .captured(.selection(captured)),
            modelAvailability: { .unavailable(.localServerUnreachable) },
            probeModelAvailability: { await firstProbeGate.wait() },
            runStep: { _, _ in firstRuns += 1 },
            onInject: { _, _, _ in }
        )

        // A second snippet trigger interrupts the first while its async probe is pending.
        AITransformFlow.presentFromSnippet(
            snippet2,
            sourceApp: nil,
            selectionSource: .captured(.selection(captured)),
            modelAvailability: { .available },
            probeModelAvailability: { .available },
            runStep: { _, _ in secondRuns += 1 },
            onInject: { _, _, _ in }
        )
        Task { await firstProbeGate.resolve(with: .available) }
        let settleDeadline = Date().addingTimeInterval(0.15)
        while Date() < settleDeadline {
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
        XCTAssertEqual(secondRuns, 1)
        XCTAssertEqual(firstRuns, 0, "A superseded saved-snippet probe must be dropped")
    }

    func testResolvePromptAndRunForwardsAboveWindowAndInvokesOnCancelWhenFillInCancels() throws {
        let hostWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 420, height: 320),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        hostWindow.level = .modalPanel
        // Swift owns this window; AppKit's default release-on-close would free it a second
        // time when the test's autorelease pool drains (signal 11 under XCTMemoryChecker).
        hostWindow.isReleasedWhenClosed = false
        defer {
            FillInPanel.dismissFromOutsideInteraction()
            hostWindow.close()
        }

        let picked = AIActionSelection(
            kind: .custom,
            customInstructions: "Rewrite for %filltext:name=Audience%",
            snippetID: UUID(),
            snippetTitle: "Audience Rewrite"
        )
        var cancelCount = 0
        var injectCount = 0

        AITransformFlow.resolvePromptAndRun(
            input: "Hello world",
            picked: picked,
            sourceApp: nil,
            forcePreview: true,
            replacing: nil,
            nestedSnippetLookup: { _ in nil },
            clipboardText: nil,
            aboveWindow: hostWindow,
            onCancel: { cancelCount += 1 },
            onInject: { _, _, _ in injectCount += 1 }
        )

        let fillPanel = try XCTUnwrap(
            NSApp.windows
                .compactMap { $0 as? FormKeyablePanel }
                .first { $0.isVisible && $0.keyboardPolicy == .form }
        )
        XCTAssertGreaterThan(
            fillPanel.level.rawValue,
            hostWindow.level.rawValue,
            "FillInPanel presented from sandbox must sit strictly above aboveWindow"
        )
        XCTAssertTrue(fillPanel.worksWhenModal)

        FillInPanel.dismissFromOutsideInteraction()
        XCTAssertEqual(cancelCount, 1, "Cancelling FillInPanel must invoke onCancel")
        XCTAssertEqual(injectCount, 0)
    }

    // MARK: - Immutable sourcePID binding across window switches

    private func twoOtherRunningApplications() throws -> (NSRunningApplication, NSRunningApplication) {
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let others = NSWorkspace.shared.runningApplications.filter {
            $0.processIdentifier != ownPID && $0.processIdentifier > 0 && !$0.isTerminated
        }
        guard others.count >= 2 else {
            throw XCTSkip("Needs two other running applications to model cross-app PID binding")
        }
        return (others[0], others[1])
    }

    func testPresentFromHotkeyBindsActionPanelToSelectionSourcePID() throws {
        let (appA, _) = try twoOtherRunningApplications()
        let originalEnabled = AIPreferences.isEnabled
        AIPreferences.isEnabled = true
        defer {
            AIActionPanel.close()
            AIPreferences.isEnabled = originalEnabled
        }

        let captured = SelectionReader.Result(
            text: "selected in app A",
            bundleID: appA.bundleIdentifier,
            isWeakAX: false,
            source: .live,
            sourcePID: appA.processIdentifier
        )

        AITransformFlow.presentFromHotkey(
            isOwnProcess: { _ in false },
            readLiveSelection: { completion in
                completion(.selection(captured))
            },
            modelAvailability: { .available },
            resolveRunningApp: { pid in
                pid == appA.processIdentifier ? appA : nil
            },
            onInject: { _, _, _ in }
        )

        let deadline = Date().addingTimeInterval(5)
        while !AIActionPanel.isOpen, Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        }
        XCTAssertTrue(AIActionPanel.isOpen)
        XCTAssertEqual(
            InteractiveOverlayCoordinator.shared.activeSession?.sourceApp?.processIdentifier,
            appA.processIdentifier,
            "AIActionPanel session must bind to selection.sourcePID instead of post-wait frontmost app"
        )
    }

    func testPresentFromHotkeyFailsClosedWhenSelectionOwnerQuit() {
        let originalEnabled = AIPreferences.isEnabled
        AIPreferences.isEnabled = true
        defer {
            AIActionPanel.close()
            AIPreferences.isEnabled = originalEnabled
        }

        let captured = SelectionReader.Result(
            text: "orphaned selection",
            bundleID: "com.example.GoneApp",
            isWeakAX: false,
            source: .live,
            sourcePID: 999_999
        )

        AITransformFlow.presentFromHotkey(
            isOwnProcess: { _ in false },
            readLiveSelection: { completion in
                completion(.selection(captured))
            },
            modelAvailability: { .available },
            resolveRunningApp: { _ in nil },
            onInject: { _, _, _ in }
        )

        XCTAssertFalse(AIActionPanel.isOpen, "Must not open AIActionPanel against a foreign app when sourcePID is gone")
        XCTAssertNotNil(
            visibleToast(message: LocalizationManager.shared.s("ai.alert.failed.title")),
            "Must surface a non-destructive toast when the selection-owning process is missing"
        )
    }

    func testPresentFromDirectHotkeyBindsDeliveryToSelectionSourcePID() throws {
        let (_, appB) = try twoOtherRunningApplications()
        let originalEnabled = AIPreferences.isEnabled
        AIPreferences.isEnabled = true
        AIPreferences.setOutputMode(.direct, for: .removeMarkdown)
        AIUndoStore.clear()
        defer {
            AIPreferences.isEnabled = originalEnabled
            AIPreferences.resetOutputMode(for: .removeMarkdown)
            AIUndoStore.clear()
        }

        let selection = SelectionReader.Result(
            text: "**hello**",
            bundleID: appB.bundleIdentifier,
            isWeakAX: false,
            source: .live,
            sourcePID: appB.processIdentifier
        )

        var deliveredApp: NSRunningApplication?
        var deliveredReplacement: SelectionReplacement?
        AITransformFlow.presentFromDirectHotkey(
            selection: AIActionSelection(kind: .removeMarkdown),
            isOwnProcess: { _ in false },
            readLiveSelection: { completion in
                completion(.selection(selection))
            },
            modelAvailability: { .available },
            resolveRunningApp: { pid in
                pid == appB.processIdentifier ? appB : nil
            },
            onInject: { _, sourceApp, replacing in
                deliveredApp = sourceApp
                deliveredReplacement = replacing
            }
        )

        let deadline = Date().addingTimeInterval(5)
        while deliveredApp == nil, Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        }
        XCTAssertEqual(deliveredApp?.processIdentifier, appB.processIdentifier)
        XCTAssertEqual(deliveredReplacement?.sourcePID, appB.processIdentifier)
    }

    func testPresentFromSnippetLiveReadBindsDeliveryToSelectionSourcePID() throws {
        let (appA, appB) = try twoOtherRunningApplications()
        let originalEnabled = AIPreferences.isEnabled
        AIPreferences.isEnabled = true
        AIPreferences.setOutputMode(.direct, for: .removeMarkdown)
        AIUndoStore.clear()
        defer {
            AIPreferences.isEnabled = originalEnabled
            AIPreferences.resetOutputMode(for: .removeMarkdown)
            AIUndoStore.clear()
        }

        let snippet = SnippetModel(
            title: "Remove Markdown",
            triggerKeyword: ":md",
            replacementText: "",
            aiTransform: AITransformKind.removeMarkdown.rawValue
        )
        let selectionFromAppB = SelectionReader.Result(
            text: "_italic_",
            bundleID: appB.bundleIdentifier,
            isWeakAX: false,
            source: .live,
            sourcePID: appB.processIdentifier
        )

        var deliveredApp: NSRunningApplication?
        var deliveredReplacement: SelectionReplacement?
        AITransformFlow.presentFromSnippet(
            snippet,
            sourceApp: appA,
            selectionSource: .readLive,
            isOwnProcess: { _ in false },
            readLiveSelection: { completion in
                completion(.selection(selectionFromAppB))
            },
            modelAvailability: { .available },
            resolveRunningApp: { pid in
                if pid == appB.processIdentifier { return appB }
                if pid == appA.processIdentifier { return appA }
                return nil
            },
            onInject: { _, sourceApp, replacing in
                deliveredApp = sourceApp
                deliveredReplacement = replacing
            }
        )

        let deadline = Date().addingTimeInterval(5)
        while deliveredApp == nil, Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        }
        XCTAssertEqual(
            deliveredApp?.processIdentifier,
            appB.processIdentifier,
            "Live snippet flow must bind delivery to selection.sourcePID rather than pre-probe appA"
        )
        XCTAssertEqual(deliveredReplacement?.sourcePID, appB.processIdentifier)
    }

    func testPresentFromSnippetRetryAfterFocusRefusesMismatchedSelectionPID() throws {
        let (appA, appB) = try twoOtherRunningApplications()
        let originalEnabled = AIPreferences.isEnabled
        AIPreferences.isEnabled = true
        AIPreferences.setOutputMode(.direct, for: .removeMarkdown)
        defer {
            AIPreferences.isEnabled = originalEnabled
            AIPreferences.resetOutputMode(for: .removeMarkdown)
        }

        let snippet = SnippetModel(
            title: "Remove Markdown",
            triggerKeyword: ":md",
            replacementText: "",
            aiTransform: AITransformKind.removeMarkdown.rawValue
        )
        let foreignSelection = SelectionReader.Result(
            text: "**foreign**",
            bundleID: appB.bundleIdentifier,
            isWeakAX: false,
            source: .live,
            sourcePID: appB.processIdentifier
        )

        var injectedCount = 0
        AITransformFlow.presentFromSnippet(
            snippet,
            sourceApp: appA,
            selectionSource: .captured(.failure(.noFocusedElement)),
            isOwnProcess: { _ in false },
            readLiveSelection: { completion in
                completion(.selection(foreignSelection))
            },
            modelAvailability: { .available },
            frontmostPID: { appA.processIdentifier },
            onInject: { _, _, _ in injectedCount += 1 }
        )

        XCTAssertEqual(
            injectedCount,
            0,
            "retrySnippetSelectionAfterFocus must refuse delivery when re-read selection belongs to another PID"
        )
        XCTAssertNotNil(
            visibleToast(message: LocalizationManager.shared.s("ai.alert.failed.title")),
            "PID mismatch in retrySnippetSelectionAfterFocus must show a non-destructive toast"
        )
    }
}

private actor StaleProbeAvailabilityGate {
    private var resolved: AIModelAvailability?
    private var waiters: [CheckedContinuation<AIModelAvailability, Never>] = []

    func wait() async -> AIModelAvailability {
        if let resolved {
            return resolved
        }
        return await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    func resolve(with availability: AIModelAvailability) {
        resolved = availability
        let pending = waiters
        waiters.removeAll()
        for continuation in pending {
            continuation.resume(returning: availability)
        }
    }
}
