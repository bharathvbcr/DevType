import AppKit
import ExpanderEngine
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

        let loc = LocalizationManager.shared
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
}
