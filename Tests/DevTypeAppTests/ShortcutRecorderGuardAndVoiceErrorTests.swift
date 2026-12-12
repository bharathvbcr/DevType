import AppKit
import Carbon.HIToolbox
import ExpanderEngine
import XCTest
@testable import DevTypeAppCore

/// Verifies built-in shortcut recorders refuse bare Delete/ForwardDelete clearing,
/// the draft macro recorder still allows clearing, Voice Preferences surfaces Carbon
/// registration failures inline, and all five recorders preserve distinct VoiceOver labels.
@MainActor
final class ShortcutRecorderGuardAndVoiceErrorTests: XCTestCase {
    private var savedLanguage: AppLanguage = .en
    private var savedVoiceShortcut: Data?
    private var hostWindow: NSWindow?

    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
        savedLanguage = LocalizationManager.shared.language
        LocalizationManager.shared.language = .en
        savedVoiceShortcut = UserDefaults.standard.data(forKey: BuiltInHotkey.voiceDictation.defaultsKey)
        XCTAssertNil(
            HotkeyBindingApply.commitApplyHook,
            "commitApplyHook must be nil at the start of each test"
        )
        XCTAssertNil(
            DevTypeAlert.presenterOverride,
            "DevTypeAlert.presenterOverride must be nil at the start of each test"
        )
    }

    override func tearDown() {
        HotkeyBindingApply.commitApplyHook = nil
        DevTypeAlert.presenterOverride = nil
        if let savedVoiceShortcut {
            UserDefaults.standard.set(savedVoiceShortcut, forKey: BuiltInHotkey.voiceDictation.defaultsKey)
        } else {
            UserDefaults.standard.removeObject(forKey: BuiltInHotkey.voiceDictation.defaultsKey)
        }
        LocalizationManager.shared.language = savedLanguage
        hostWindow?.close()
        hostWindow = nil
        super.tearDown()
    }

    private func descendants(of view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap { descendants(of: $0) }
    }

    private func makeKeyDown(
        keyCode: Int,
        modifiers: NSEvent.ModifierFlags = [],
        characters: String = ""
    ) throws -> NSEvent {
        try XCTUnwrap(
            NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: modifiers,
                timestamp: 0,
                windowNumber: 0,
                context: nil,
                characters: characters,
                charactersIgnoringModifiers: characters,
                isARepeat: false,
                keyCode: UInt16(keyCode)
            )
        )
    }

    private func hostInWindow(_ controller: NSViewController) -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 480),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.contentViewController = controller
        hostWindow = window
        return window
    }

    func testNonClearableRecorderPreservesShortcutOnDeleteAndForwardDelete() throws {
        let loc = LocalizationManager.shared
        let initial = DevTypeShortcut.inlineSearchDefault
        let recorder = ShortcutRecorderView(
            shortcut: initial,
            accessibilityLabel: loc.s("prefs.hotkeys.inlineSearch")
        )
        XCTAssertFalse(recorder.allowsClearing)

        var onChangeCalls = 0
        recorder.onChange = { _ in onChangeCalls += 1 }

        for keyCode in [kVK_Delete, kVK_ForwardDelete] {
            XCTAssertTrue(recorder.accessibilityPerformPress())
            XCTAssertTrue(recorder.isRecording)

            recorder.keyDown(with: try makeKeyDown(keyCode: keyCode))

            XCTAssertFalse(recorder.isRecording, "Delete should exit recording mode")
            XCTAssertEqual(recorder.shortcut, initial, "Built-in recorder must preserve its active shortcut")
            XCTAssertEqual(onChangeCalls, 0, "Non-clearable recorder must not invoke onChange on Delete")
            XCTAssertEqual(recorder.accessibilityValue() as? String, initial.displayString)
        }
    }

    func testClearableRecorderClearsShortcutOnDeleteAndForwardDelete() throws {
        let loc = LocalizationManager.shared
        let initial = DevTypeShortcut(keyCode: UInt32(kVK_ANSI_K), carbonModifiers: UInt32(cmdKey | shiftKey))
        let recorder = ShortcutRecorderView(
            shortcut: initial,
            accessibilityLabel: loc.s("prefs.hotkeys.macros.shortcut"),
            allowsClearing: true
        )
        XCTAssertTrue(recorder.allowsClearing)

        var received: [DevTypeShortcut?] = []
        recorder.onChange = { received.append($0) }

        for (index, keyCode) in [kVK_Delete, kVK_ForwardDelete].enumerated() {
            recorder.setShortcut(initial)
            XCTAssertTrue(recorder.accessibilityPerformPress())
            XCTAssertTrue(recorder.isRecording)

            recorder.keyDown(with: try makeKeyDown(keyCode: keyCode))

            XCTAssertFalse(recorder.isRecording)
            XCTAssertNil(recorder.shortcut)
            XCTAssertEqual(received.count, index + 1)
            XCTAssertNil(received.last ?? initial)
            XCTAssertEqual(recorder.accessibilityValue() as? String, loc.s("shortcut.none"))
        }
    }

    func testPreferencesRecordersOnlyAllowClearingOnDraftMacroRecorder() throws {
        let hotkeys = HotkeysPreferencesViewController()
        let ai = AIPreferencesViewController(featureAvailable: true)
        let voice = VoicePreferencesViewController()

        let hotkeysRecorders = descendants(of: hotkeys.view).compactMap { $0 as? ShortcutRecorderView }
        let aiRecorders = descendants(of: ai.view).compactMap { $0 as? ShortcutRecorderView }
        let voiceRecorders = descendants(of: voice.view).compactMap { $0 as? ShortcutRecorderView }

        XCTAssertEqual(hotkeysRecorders.count, 3)
        XCTAssertEqual(aiRecorders.count, 1)
        XCTAssertEqual(voiceRecorders.count, 1)

        let builtInRecorders = [hotkeysRecorders[0], hotkeysRecorders[1], aiRecorders[0], voiceRecorders[0]]
        for recorder in builtInRecorders {
            XCTAssertFalse(recorder.allowsClearing)
            let before = try XCTUnwrap(recorder.shortcut)
            var changeCount = 0
            recorder.onChange = { _ in changeCount += 1 }
            XCTAssertTrue(recorder.accessibilityPerformPress())
            recorder.keyDown(with: try makeKeyDown(keyCode: kVK_Delete))
            XCTAssertFalse(recorder.isRecording)
            XCTAssertEqual(recorder.shortcut, before)
            XCTAssertEqual(changeCount, 0)
        }

        let macroRecorder = hotkeysRecorders[2]
        XCTAssertTrue(macroRecorder.allowsClearing)
        let draft = DevTypeShortcut(keyCode: UInt32(kVK_ANSI_K), carbonModifiers: UInt32(cmdKey | optionKey))
        macroRecorder.setShortcut(draft)
        XCTAssertEqual(macroRecorder.shortcut, draft)
        XCTAssertTrue(macroRecorder.accessibilityPerformPress())
        macroRecorder.keyDown(with: try makeKeyDown(keyCode: kVK_Delete))
        XCTAssertFalse(macroRecorder.isRecording)
        XCTAssertNil(macroRecorder.shortcut)
    }

    func testVoicePreferencesRebindSurfacesCarbonRegistrationFailureAlert() throws {
        let loc = LocalizationManager.shared
        let voice = VoicePreferencesViewController()
        let window = hostInWindow(voice)
        voice.hotkeyManager = HotkeyManager()

        let chord = DevTypeShortcut(keyCode: UInt32(kVK_ANSI_K), carbonModifiers: UInt32(cmdKey | shiftKey))
        let refusedStatus: OSStatus = -9878
        var hookCalls: [(DevTypeShortcut, BuiltInHotkey)] = []
        var capturedAlerts: [(title: String, message: String, style: NSAlert.Style, window: NSWindow?)] = []

        HotkeyBindingApply.commitApplyHook = { shortcut, kind in
            hookCalls.append((shortcut, kind))
            return refusedStatus
        }
        DevTypeAlert.presenterOverride = { title, message, style, _, alertWindow, _ in
            capturedAlerts.append((title, message, style, alertWindow))
        }

        let recorder = try XCTUnwrap(voice.voiceShortcutRecorder)
        recorder.onChange?(chord)

        XCTAssertEqual(hookCalls.count, 1)
        XCTAssertEqual(hookCalls.first?.0, chord)
        XCTAssertEqual(hookCalls.first?.1, .voiceDictation)

        XCTAssertEqual(capturedAlerts.count, 1)
        let alert = try XCTUnwrap(capturedAlerts.first)
        XCTAssertEqual(alert.title, loc.s("prefs.hotkeys.failed.title"))
        XCTAssertEqual(
            alert.message,
            loc.s("prefs.hotkeys.failed.message", chord.displayString, Int(refusedStatus))
        )
        XCTAssertEqual(alert.style, .warning)
        XCTAssertTrue(alert.window === window)
    }

    func testVoicePreferencesResetSurfacesCarbonRegistrationFailureAlert() throws {
        let loc = LocalizationManager.shared
        let voice = VoicePreferencesViewController()
        let window = hostInWindow(voice)
        voice.hotkeyManager = HotkeyManager()
        HotkeyPreferences.voiceShortcut = .modifierOnly(.rightOption)

        let refusedStatus: OSStatus = -9878
        var hookCalls: [(DevTypeShortcut, BuiltInHotkey)] = []
        var capturedAlerts: [(title: String, message: String, style: NSAlert.Style, window: NSWindow?)] = []

        HotkeyBindingApply.commitApplyHook = { shortcut, kind in
            hookCalls.append((shortcut, kind))
            return refusedStatus
        }
        DevTypeAlert.presenterOverride = { title, message, style, _, alertWindow, _ in
            capturedAlerts.append((title, message, style, alertWindow))
        }

        let resetTitle = loc.s("prefs.voice.hotkey.reset")
        let resetButton = try XCTUnwrap(
            descendants(of: voice.view)
                .compactMap { $0 as? CapsuleButton }
                .first { $0.title == resetTitle }
        )
        resetButton.performClick(nil)

        XCTAssertEqual(hookCalls.count, 1)
        XCTAssertEqual(hookCalls.first?.0, .voiceDefault)
        XCTAssertEqual(hookCalls.first?.1, .voiceDictation)

        XCTAssertEqual(capturedAlerts.count, 1)
        let alert = try XCTUnwrap(capturedAlerts.first)
        XCTAssertEqual(alert.title, loc.s("prefs.hotkeys.failed.title"))
        XCTAssertEqual(
            alert.message,
            loc.s("prefs.hotkeys.failed.message", DevTypeShortcut.voiceDefault.displayString, Int(refusedStatus))
        )
        XCTAssertEqual(alert.style, .warning)
        XCTAssertTrue(alert.window === window)
    }

    func testVoicePreferencesModifierOnlyShortcutDoesNotTriggerCarbonAlert() throws {
        let voice = VoicePreferencesViewController()
        _ = hostInWindow(voice)
        voice.hotkeyManager = HotkeyManager()

        let modifierShortcut = DevTypeShortcut.modifierOnly(.rightOption)
        var hookCalls: [(DevTypeShortcut, BuiltInHotkey)] = []

        HotkeyBindingApply.commitApplyHook = { shortcut, kind in
            hookCalls.append((shortcut, kind))
            return noErr
        }
        DevTypeAlert.presenterOverride = { _, _, _, _, _, _ in
            XCTFail("Single-modifier voice shortcut must not present a Carbon failure alert")
        }

        let recorder = try XCTUnwrap(voice.voiceShortcutRecorder)
        recorder.onChange?(modifierShortcut)

        XCTAssertEqual(hookCalls.count, 1)
        XCTAssertEqual(hookCalls.first?.0, modifierShortcut)
        XCTAssertEqual(hookCalls.first?.1, .voiceDictation)
    }

    func testAllFivePreferencesRecordersPreserveDistinctVoiceOverLabelsAcrossStateChanges() throws {
        let hotkeys = HotkeysPreferencesViewController()
        let ai = AIPreferencesViewController(featureAvailable: true)
        let voice = VoicePreferencesViewController()

        let controllers: [NSViewController] = [hotkeys, ai, voice]
        let recorders = controllers.flatMap { controller in
            descendants(of: controller.view).compactMap { $0 as? ShortcutRecorderView }
        }

        XCTAssertEqual(recorders.count, 5)
        let initialLabels = recorders.compactMap { $0.accessibilityLabel() }.filter { !$0.isEmpty }
        XCTAssertEqual(initialLabels.count, 5)
        XCTAssertEqual(Set(initialLabels).count, 5)

        let recordedChord = DevTypeShortcut(
            keyCode: UInt32(kVK_ANSI_K),
            carbonModifiers: UInt32(cmdKey | shiftKey)
        )

        for recorder in recorders {
            recorder.onChange = nil
            let expectedLabel = try XCTUnwrap(recorder.accessibilityLabel())

            XCTAssertTrue(recorder.accessibilityPerformPress())
            XCTAssertTrue(recorder.isRecording)
            XCTAssertEqual(recorder.accessibilityLabel(), expectedLabel)

            recorder.keyDown(with: try makeKeyDown(keyCode: kVK_Delete))
            XCTAssertFalse(recorder.isRecording)
            XCTAssertEqual(recorder.accessibilityLabel(), expectedLabel)

            XCTAssertTrue(recorder.accessibilityPerformPress())
            recorder.keyDown(
                with: try makeKeyDown(
                    keyCode: kVK_ANSI_K,
                    modifiers: [.command, .shift],
                    characters: "k"
                )
            )
            XCTAssertFalse(recorder.isRecording)
            XCTAssertEqual(recorder.shortcut, recordedChord)
            XCTAssertEqual(recorder.accessibilityLabel(), expectedLabel)
        }
    }
}
