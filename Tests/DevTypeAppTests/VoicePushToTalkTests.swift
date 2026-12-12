import AppKit
import Carbon.HIToolbox
import XCTest
import ExpanderEngine
@testable import DevTypeAppCore

@MainActor
final class VoicePushToTalkTests: XCTestCase {

    override func tearDown() {
        super.tearDown()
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

        // Speaking hides mode badge and Lock button, keeps Esc hint.
        hud.updateState(.speaking(
            text: "Hello offline speech",
            progress: SpeechSynthesisProgress(),
            voiceName: "Samantha"
        ))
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
}
