import AppKit
import ExpanderEngine
import XCTest
@testable import DevTypeAppCore

@MainActor
final class AITransformFlowTests: XCTestCase {
    private var previousLanguage: AppLanguage?

    override func setUp() {
        super.setUp()
        previousLanguage = LocalizationManager.shared.language
        LocalizationManager.shared.language = .en
    }

    override func tearDown() {
        if let previousLanguage {
            LocalizationManager.shared.language = previousLanguage
        } else {
            LocalizationManager.shared.language = .system
        }
        super.tearDown()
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

    func testPresentFromHotkeyWhenAIDisabled() {
        let original = AIPreferences.isEnabled
        AIPreferences.isEnabled = false
        defer { AIPreferences.isEnabled = original }

        var modalAlertShown = false
        DevTypeAlert.presenterOverride = { _, _, _, _, _, _ in
            modalAlertShown = true
        }
        defer { DevTypeAlert.presenterOverride = nil }

        var softAlertTitle: String?
        AITransformFlow.softAlertObserver = { title, _ in
            softAlertTitle = title
        }
        defer { AITransformFlow.softAlertObserver = nil }

        AITransformFlow.presentFromHotkey { _, _, _ in }
        XCTAssertEqual(softAlertTitle, LocalizationManager.shared.s("ai.alert.disabled.title"))
        XCTAssertFalse(modalAlertShown, "Transient hotkey errors must not use blocking DevTypeAlert.present")
    }

    func testPresentFromEngineForcesPreview() {
        AITransformFlow.presentFromEngine(
            input: "test text",
            kind: .removeMarkdown,
            sourceApp: nil,
            customInstructions: nil
        ) { _, _, _ in }
    }

    func testRunDirectWithEmptyTextAlert() {
        AIPreferences.setOutputMode(.direct, for: .removeMarkdown)
        defer { AIPreferences.resetOutputMode(for: .removeMarkdown) }

        var modalAlertShown = false
        DevTypeAlert.presenterOverride = { _, _, _, _, _, _ in
            modalAlertShown = true
        }
        defer { DevTypeAlert.presenterOverride = nil }

        var softAlertTitle: String?
        AITransformFlow.softAlertObserver = { title, _ in
            softAlertTitle = title
        }
        defer { AITransformFlow.softAlertObserver = nil }

        AITransformFlow.run(
            input: "   ",
            kind: .removeMarkdown,
            sourceApp: nil,
            customInstructions: nil,
            forcePreview: false,
            replacing: nil
        ) { _, _, _ in }
        XCTAssertEqual(softAlertTitle, LocalizationManager.shared.s("ai.alert.failed.title"))
        XCTAssertFalse(modalAlertShown)
    }

    func testRunDirectFailureAlert() {
        AIPreferences.setOutputMode(.direct, for: .custom)
        defer { AIPreferences.resetOutputMode(for: .custom) }

        var modalAlertShown = false
        DevTypeAlert.presenterOverride = { _, _, _, _, _, _ in
            modalAlertShown = true
        }
        defer { DevTypeAlert.presenterOverride = nil }

        let exp = expectation(description: "soft alert shown")
        AITransformFlow.softAlertObserver = { _, _ in
            exp.fulfill()
        }
        defer { AITransformFlow.softAlertObserver = nil }

        AITransformFlow.run(
            input: "hello",
            kind: .custom,
            sourceApp: nil,
            customInstructions: nil,
            forcePreview: false,
            replacing: nil
        ) { _, _, _ in }
        waitForExpectations(timeout: 5.0)
        XCTAssertFalse(modalAlertShown)
    }

    func testSoftAlertPresentsNonBlockingToastAndAnnouncesWithoutModalAlert() {
        _ = NSApplication.shared
        let original = AIPreferences.isEnabled
        AIPreferences.isEnabled = false
        defer {
            AIPreferences.isEnabled = original
            ToastPanel.dismiss()
            DevTypeAccessibility.announcementObserver = nil
            DevTypeAlert.presenterOverride = nil
            AITransformFlow.softAlertObserver = nil
        }

        var modalAlertShown = false
        DevTypeAlert.presenterOverride = { _, _, _, _, _, _ in
            modalAlertShown = true
        }

        var announced: [String] = []
        DevTypeAccessibility.announcementObserver = { message, _ in
            announced.append(message)
        }

        AITransformFlow.presentFromHotkey { _, _, _ in }

        XCTAssertFalse(modalAlertShown, "softAlert must never call DevTypeAlert.present / NSAlert.runModal()")
        let expectedTitle = LocalizationManager.shared.s("ai.alert.disabled.title")
        let expectedMessage = LocalizationManager.shared.s("ai.alert.disabled.message")
        XCTAssertTrue(
            announced.contains { $0.contains(expectedTitle) && $0.contains(expectedMessage) },
            "Expected VoiceOver announcement containing title and message, got: \(announced)"
        )
    }
}
