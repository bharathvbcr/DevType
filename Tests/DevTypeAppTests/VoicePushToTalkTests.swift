import AppKit
import Carbon.HIToolbox
import XCTest
import ExpanderEngine
@testable import DevTypeAppCore

private final class LockedTestCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    func increment() {
        lock.lock()
        count += 1
        lock.unlock()
    }

    var value: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }
}

@MainActor
final class VoicePushToTalkTests: XCTestCase {

    override func tearDown() {
        super.tearDown()
        DevTypeAlert.presenterOverride = nil
        EventTapEngine.shared.setVoiceSessionActive(false)
        HotkeyPreferences.resetVoiceShortcut()
        HotkeyPreferences.resetInlineSearchShortcut()
        VoicePreferences.resetAllForTesting()
    }

    func testModifierOnlyShortcutCodableAndDisplay() throws {
        let shortcut = DevTypeShortcut.modifierOnly(.rightOption)
        XCTAssertTrue(shortcut.isModifierOnly)
        XCTAssertTrue(shortcut.isValidForVoice)
        XCTAssertFalse(shortcut.hasModifier, "Modifier-only bindings must have zero Carbon modifier flags")
        XCTAssertEqual(shortcut.displayString, "Right ⌥")
        XCTAssertEqual(shortcut.menuKeyEquivalent, "")
        XCTAssertEqual(shortcut.menuModifierFlags, [])

        let data = try JSONEncoder().encode(shortcut)
        let decoded = try JSONDecoder().decode(DevTypeShortcut.self, from: data)
        XCTAssertEqual(decoded, shortcut)
        XCTAssertEqual(decoded.modifierOnly, .rightOption)
    }

    func testLegacyCarbonShortcutDecodesWithoutModifierOnlyField() throws {
        let json = #"{"keyCode":2,"carbonModifiers":6400}"#
        let decoded = try JSONDecoder().decode(DevTypeShortcut.self, from: Data(json.utf8))
        XCTAssertNil(decoded.modifierOnly)
        XCTAssertFalse(decoded.isModifierOnly)
        XCTAssertTrue(decoded.hasModifier)
        XCTAssertTrue(decoded.isValidForVoice)
    }

    func testHotkeyPreferencesAllowsModifierOnlyForVoiceOnly() {
        let fnShortcut = DevTypeShortcut.modifierOnly(.fn)
        HotkeyPreferences.voiceShortcut = fnShortcut
        XCTAssertEqual(HotkeyPreferences.voiceShortcut, fnShortcut)

        // Non-voice shortcuts still ignore modifier-only bindings.
        let originalInline = HotkeyPreferences.inlineSearchShortcut
        HotkeyPreferences.inlineSearchShortcut = fnShortcut
        XCTAssertEqual(HotkeyPreferences.inlineSearchShortcut, originalInline)
    }

    func testVoiceDictationLifecycleBeginIfIdle() {
        var lifecycle = VoiceDictationLifecycle()
        XCTAssertEqual(lifecycle.beginIfIdle(), 1)
        XCTAssertNil(lifecycle.beginIfIdle())
        XCTAssertEqual(lifecycle.requestStop(), .cancelPreparation(attempt: 1))
        XCTAssertEqual(lifecycle.beginIfIdle(), 2)
        _ = lifecycle.beginCoordinatorStart(attempt: 2)
        lifecycle.coordinatorDidStart(attempt: 2)
        XCTAssertEqual(lifecycle.requestStop(), .stop(attempt: 2))
        lifecycle.finish(attempt: 2)
        XCTAssertEqual(lifecycle.beginIfIdle(), 3)
    }

    func testVoiceHUDPanelModeBadgeLockButtonEscHintAndCancelSize() {
        _ = NSApplication.shared
        let hud = VoiceHUDPanel(clipboardWriter: { _ in true })
        defer { hud.hide() }

        XCTAssertFalse(hud.canBecomeKey, "VoiceHUDPanel must remain non-activating")
        XCTAssertFalse(hud.canBecomeMain, "VoiceHUDPanel must remain non-activating")

        // Hold capture shows mode badge, Lock button, and Esc hint.
        hud.updateState(.listening(modelName: "Apple Speech", mode: .hold))
        XCTAssertEqual(hud.currentDictationMode, .hold)
        XCTAssertFalse(hud.modeBadgeViewForTesting.isHidden)
        XCTAssertFalse(hud.lockButtonForTesting.isHidden)
        XCTAssertFalse(hud.escHintBadgeForTesting.isHidden)
        XCTAssertEqual(hud.lockButtonForTesting.accessibilityRole(), .button)

        // Locking into Hands-Free hides Lock button while keeping mode badge and Esc hint.
        hud.updateDictationMode(.handsFree)
        XCTAssertEqual(hud.currentDictationMode, .handsFree)
        XCTAssertFalse(hud.modeBadgeViewForTesting.isHidden)
        XCTAssertTrue(hud.lockButtonForTesting.isHidden)
        XCTAssertFalse(hud.escHintBadgeForTesting.isHidden)

        // Transcribing hides mode badge and Lock button, keeps Esc hint.
        hud.updateState(.transcribing(modelName: "Apple Speech"))
        XCTAssertTrue(hud.modeBadgeViewForTesting.isHidden)
        XCTAssertTrue(hud.lockButtonForTesting.isHidden)
        XCTAssertFalse(hud.escHintBadgeForTesting.isHidden)

        // Terminal state hides mode badge, Lock button, and Esc hint.
        hud.updateState(.success(text: "Hello"))
        XCTAssertTrue(hud.modeBadgeViewForTesting.isHidden)
        XCTAssertTrue(hud.lockButtonForTesting.isHidden)
        XCTAssertTrue(hud.escHintBadgeForTesting.isHidden)

        // Cancel button is 22x22pt.
        let cancelSize = hud.cancelButtonForTesting.fittingSize
        XCTAssertGreaterThanOrEqual(cancelSize.width, 22)
        XCTAssertGreaterThanOrEqual(cancelSize.height, 22)
    }

    func testHoldReleaseDuringCloudConsentPersistsConsentWithoutStartingCapture() {
        _ = NSApplication.shared
        defer {
            RunLoop.main.run(until: Date())
            VoiceHUDPanel.shared.hide()
        }
        VoicePreferences.transcriptionEngine = .gemini
        VoicePreferences.hasCloudAudioConsent = false

        var alertCount = 0
        var pendingHandler: ((Int) -> Void)?
        DevTypeAlert.presenterOverride = { _, _, _, _, _, handler in
            alertCount += 1
            pendingHandler = handler
        }

        let keyChecks = LockedTestCounter()
        let controller = VoiceDictationController.makeForTesting(
            geminiKeyReadState: {
                keyChecks.increment()
                return .missing
            }
        )

        // First hold start opens the Gemini cloud consent alert and waits in .preparing.
        controller.startHoldDictation()
        XCTAssertEqual(alertCount, 1)
        XCTAssertEqual(controller.lifecyclePhaseForTesting, .preparing(attempt: 1))
        XCTAssertEqual(keyChecks.value, 0)
        XCTAssertNotNil(pendingHandler)

        // Releasing the held trigger while the modal alert is open cancels preparation to .idle.
        controller.releaseHoldDictation()
        XCTAssertEqual(controller.lifecyclePhaseForTesting, .idle)
        XCTAssertFalse(EventTapEngine.shared.isVoiceSessionActive)

        // Clicking Allow & Start persists consent without resuming capture for the released hold.
        pendingHandler?(0)
        pendingHandler = nil
        XCTAssertTrue(
            VoicePreferences.hasCloudAudioConsent,
            "Confirming the cloud consent alert after releasing a held trigger must still persist consent."
        )
        XCTAssertEqual(controller.lifecyclePhaseForTesting, .idle)
        XCTAssertEqual(
            keyChecks.value,
            0,
            "A released hold attempt must not resume preflight or start capture after key release."
        )

        // A subsequent hold start skips the consent alert and proceeds directly to API key checks.
        controller.startHoldDictation()
        XCTAssertEqual(alertCount, 1)
        XCTAssertEqual(keyChecks.value, 1)
    }

    func testStartHoldAndHandsFreeClearRecoveryStateBeforePreflight() async {
        _ = NSApplication.shared
        VoicePreferences.transcriptionEngine = .gemini
        VoicePreferences.hasCloudAudioConsent = false
        DevTypeAlert.presenterOverride = { _, _, _, _, _, _ in }

        let holdPopoverClosed = expectation(description: "hold start closes recovery popover")
        let holdController = VoiceDictationController.makeForTesting(
            onCloseRecoveryPopover: { holdPopoverClosed.fulfill() }
        )
        holdController.seedRecoveryStateForTesting()
        holdController.mutateAITransformLifecycleForTesting { _ = $0.begin() }
        XCTAssertTrue(holdController.hasPendingRecoverableMetadataForTesting)
        XCTAssertTrue(holdController.hasLastRetryableAICommandForTesting)
        XCTAssertNotNil(holdController.activeAITransformOperationForTesting)

        holdController.startHoldDictation()
        XCTAssertEqual(holdController.lifecyclePhaseForTesting, .preparing(attempt: 1))
        XCTAssertFalse(holdController.hasPendingRecoverableMetadataForTesting)
        XCTAssertFalse(holdController.hasLastRetryableAICommandForTesting)
        XCTAssertNil(holdController.activeAITransformOperationForTesting)
        XCTAssertTrue(EventTapEngine.shared.isVoiceSessionActive)
        await fulfillment(of: [holdPopoverClosed], timeout: 1.0)
        holdController.releaseHoldDictation()

        let handsFreePopoverClosed = expectation(description: "hands-free start closes recovery popover")
        let handsFreeController = VoiceDictationController.makeForTesting(
            onCloseRecoveryPopover: { handsFreePopoverClosed.fulfill() }
        )
        handsFreeController.seedRecoveryStateForTesting()
        handsFreeController.mutateAITransformLifecycleForTesting { _ = $0.begin() }
        XCTAssertTrue(handsFreeController.hasPendingRecoverableMetadataForTesting)
        XCTAssertTrue(handsFreeController.hasLastRetryableAICommandForTesting)
        XCTAssertNotNil(handsFreeController.activeAITransformOperationForTesting)

        handsFreeController.startHandsFreeDictation()
        XCTAssertEqual(handsFreeController.lifecyclePhaseForTesting, .preparing(attempt: 1))
        XCTAssertFalse(handsFreeController.hasPendingRecoverableMetadataForTesting)
        XCTAssertFalse(handsFreeController.hasLastRetryableAICommandForTesting)
        XCTAssertNil(handsFreeController.activeAITransformOperationForTesting)
        XCTAssertTrue(EventTapEngine.shared.isVoiceSessionActive)
        await fulfillment(of: [handsFreePopoverClosed], timeout: 1.0)
        handsFreeController.stopHandsFreeDictation()
    }
}
