import AppKit
import AVFoundation
import Carbon
import ExpanderEngine
import XCTest
@testable import DevTypeAppCore

@MainActor
final class SpeechTriggersAppTests: XCTestCase {
    private var savedSpeakSelectionDefault: Any?

    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
        savedSpeakSelectionDefault = UserDefaults.standard.object(forKey: HotkeyPreferences.speakSelectionKey)
    }

    override func tearDown() {
        if let saved = savedSpeakSelectionDefault {
            UserDefaults.standard.set(saved, forKey: HotkeyPreferences.speakSelectionKey)
        } else {
            UserDefaults.standard.removeObject(forKey: HotkeyPreferences.speakSelectionKey)
        }
        VoicePreferences.resetSpeechOutputDefaults()
        super.tearDown()
    }

    private final class MockSpeechPlaybackController: SpeechPlaybackControlling {
        private(set) var isSpeaking = false
        private(set) var spokenTexts: [String] = []
        private(set) var stopCount = 0
        private var observers: [UUID: (Bool) -> Void] = [:]

        func speak(_ text: String) {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            spokenTexts.append(trimmed)
            setSpeaking(true)
        }

        func stop() {
            stopCount += 1
            setSpeaking(false)
        }

        @discardableResult
        func addStateObserver(_ observer: @escaping (Bool) -> Void) -> UUID {
            let token = UUID()
            observers[token] = observer
            return token
        }

        func removeStateObserver(_ token: UUID) {
            observers.removeValue(forKey: token)
        }

        func simulateFinishedSpeaking() {
            setSpeaking(false)
        }

        private func setSpeaking(_ speaking: Bool) {
            guard isSpeaking != speaking else { return }
            isSpeaking = speaking
            for observer in observers.values {
                observer(speaking)
            }
        }
    }

    // MARK: - Hotkey Preferences & Catalog

    func testSpeakSelectionHotkeyDefaultsPersistAndReset() {
        HotkeyPreferences.resetSpeakSelectionShortcut()
        XCTAssertEqual(HotkeyPreferences.speakSelectionShortcut, DevTypeShortcut.speakSelectionDefault)

        let custom = DevTypeShortcut(
            keyCode: UInt32(kVK_ANSI_R),
            carbonModifiers: UInt32(cmdKey | optionKey)
        )
        HotkeyPreferences.speakSelectionShortcut = custom
        XCTAssertEqual(HotkeyPreferences.speakSelectionShortcut, custom)

        HotkeyPreferences.resetSpeakSelectionShortcut()
        XCTAssertEqual(HotkeyPreferences.speakSelectionShortcut, DevTypeShortcut.speakSelectionDefault)
    }

    func testHotkeyManagerTracksSpeakSelectionShortcut() {
        let manager = HotkeyManager()
        let custom = DevTypeShortcut(
            keyCode: UInt32(kVK_ANSI_T),
            carbonModifiers: UInt32(controlKey | optionKey)
        )
        _ = manager.apply(custom, to: .speakSelection)
        XCTAssertEqual(manager.speakSelectionShortcut, custom)
    }

    func testShortcutReferenceCatalogIncludesSpeakSelection() {
        let search = DevTypeShortcut(keyCode: UInt32(kVK_ANSI_S), carbonModifiers: UInt32(controlKey))
        let ai = DevTypeShortcut(keyCode: UInt32(kVK_ANSI_A), carbonModifiers: UInt32(optionKey))
        let voice = DevTypeShortcut(keyCode: UInt32(kVK_F9), carbonModifiers: UInt32(cmdKey))
        let speak = DevTypeShortcut(keyCode: UInt32(kVK_ANSI_S), carbonModifiers: UInt32(cmdKey | optionKey))

        let entries = ShortcutReferenceCatalog.make(
            loc: .shared,
            inlineSearch: search,
            aiPalette: ai,
            voice: voice,
            speakSelection: speak
        )

        XCTAssertGreaterThanOrEqual(entries.count, 4)
        XCTAssertEqual(entries[3].keyCaps, speak.keyCaps)
    }

    // MARK: - Snippet Editor Audio Preview Pill

    func testSnippetEditorListenPillAuditionsAndStopsOnDismiss() throws {
        let speech = MockSpeechPlaybackController()
        let controller = SnippetEditorController(
            existing: nil,
            draft: nil,
            groups: [SnippetGroup(name: "General")],
            currentGroupID: nil,
            loc: .shared,
            speechController: speech,
            persist: { _, _ in .refused(.failed("test")) },
            onDismiss: {}
        )
        _ = controller.view

        let listenButton = try XCTUnwrap(controller.listenButton)
        XCTAssertFalse(listenButton.isEnabled, "Listen pill must be disabled when replacement body is blank.")

        controller.replacementView.string = "Hello DevType speech audition"
        controller.textDidChange(Notification(name: NSText.didChangeNotification, object: controller.replacementView))
        XCTAssertTrue(listenButton.isEnabled, "Listen pill must enable once replacement body is non-blank.")

        // Start audition
        listenButton.performClick(nil)
        XCTAssertEqual(speech.spokenTexts, ["Hello DevType speech audition"])
        XCTAssertTrue(controller.isAuditioningSpeech)
        XCTAssertEqual(listenButton.title, LocalizationManager.shared.s("editor.listen.stop"))

        // Stop audition via second click
        listenButton.performClick(nil)
        XCTAssertEqual(speech.stopCount, 1)
        XCTAssertFalse(controller.isAuditioningSpeech)
        XCTAssertEqual(listenButton.title, LocalizationManager.shared.s("editor.listen"))

        // Start again and finish naturally
        listenButton.performClick(nil)
        XCTAssertTrue(controller.isAuditioningSpeech)
        speech.simulateFinishedSpeaking()
        XCTAssertFalse(controller.isAuditioningSpeech)
        XCTAssertEqual(listenButton.title, LocalizationManager.shared.s("editor.listen"))

        // Start again and dismiss sheet
        listenButton.performClick(nil)
        XCTAssertTrue(controller.isAuditioningSpeech)
        controller.stopAuditionSpeechIfNeeded()
        XCTAssertEqual(speech.stopCount, 2)
        XCTAssertFalse(controller.isAuditioningSpeech)
    }

    // MARK: - AppDelegate Focus-Preserving Toggle

    func testToggleSpeakSelectionStopsImmediatelyWhenAlreadySpeaking() {
        let speech = MockSpeechPlaybackController()
        speech.speak("Currently reading aloud")
        XCTAssertTrue(speech.isSpeaking)

        let delegate = AppDelegate()
        delegate.speechController = speech

        delegate.toggleSpeakSelection(nil)
        XCTAssertEqual(speech.stopCount, 1)
        XCTAssertFalse(speech.isSpeaking)
    }

    // MARK: - AVSpeechSynthesizer Preferences, HUD, Menu Bar, and Dictation Handoff

    func testSpeechPlaybackControllerAppliesVoicePreferencesAndFallbackVoice() throws {
        let voices = AVSpeechSynthesisVoice.speechVoices()
        let selectedVoice = voices.first

        VoicePreferences.speechVoiceIdentifier = selectedVoice?.identifier
        VoicePreferences.speechRate = 0.62
        VoicePreferences.speechPitch = 1.25
        VoicePreferences.speechVolume = 0.75

        var capturedUtterances: [AVSpeechUtterance] = []
        let controller = SpeechPlaybackController(
            hudProvider: { nil },
            speakUtteranceAction: { utterance in
                capturedUtterances.append(utterance)
            },
            stopSynthesizerAction: {}
        )

        controller.speak("Applying saved speech preferences")
        let utterance = try XCTUnwrap(capturedUtterances.last)
        XCTAssertEqual(utterance.speechString, "Applying saved speech preferences")
        XCTAssertEqual(utterance.rate, VoicePreferences.clampSpeechRate(0.62), accuracy: 0.001)
        XCTAssertEqual(utterance.pitchMultiplier, VoicePreferences.clampSpeechPitch(1.25), accuracy: 0.001)
        XCTAssertEqual(utterance.volume, VoicePreferences.clampSpeechVolume(0.75), accuracy: 0.001)
        if let selectedVoice {
            XCTAssertEqual(utterance.voice?.identifier, selectedVoice.identifier)
        }

        // Unavailable saved voice identifier falls back cleanly without crashing.
        VoicePreferences.speechVoiceIdentifier = "com.devtype.nonexistent.voice"
        let fallback = SpeechPlaybackController.resolveVoice(
            for: VoicePreferences.speechVoiceIdentifier,
            availableVoices: voices
        )
        if !voices.isEmpty {
            XCTAssertNotNil(fallback)
            XCTAssertNotEqual(fallback?.identifier, "com.devtype.nonexistent.voice")
        }
    }

    func testSpeechPlaybackControllerDrivesVoiceHUDPanelProgressAndStopButton() throws {
        let hud = VoiceHUDPanel()
        defer { hud.hide() }

        var capturedUtterances: [AVSpeechUtterance] = []
        var stopCalls = 0
        let controller = SpeechPlaybackController(
            hudProvider: { hud },
            speakUtteranceAction: { utterance in
                capturedUtterances.append(utterance)
            },
            stopSynthesizerAction: {
                stopCalls += 1
            }
        )

        let text = "Hello AVSpeechSynthesizer HUD"
        controller.speak(text)
        let firstUtterance = try XCTUnwrap(capturedUtterances.last)
        XCTAssertTrue(controller.isSpeaking)
        XCTAssertTrue(hud.isVisible)
        XCTAssertEqual(hud.accessibilityLabel(), LocalizationManager.shared.s("voice.hud.status.speaking"))
        XCTAssertEqual(hud.accessibilityValue() as? String, text)

        // Progress delegate updates the HUD on the main thread.
        controller.speechSynthesizer(
            AVSpeechSynthesizer(),
            willSpeakRangeOfSpeechString: NSRange(location: 6, length: 19),
            utterance: firstUtterance
        )
        XCTAssertTrue(hud.isVisible)

        // Preempting with a second utterance ignores stale didCancel for the first utterance.
        controller.speak("Second utterance")
        XCTAssertEqual(capturedUtterances.count, 2)
        XCTAssertEqual(stopCalls, 1)
        controller.speechSynthesizer(AVSpeechSynthesizer(), didCancel: firstUtterance)
        XCTAssertTrue(controller.isSpeaking)
        XCTAssertTrue(hud.isVisible)

        // Clicking the HUD stop button invokes onStopSpeaking and stops playback.
        let contentView = try XCTUnwrap(hud.contentView)
        var queue: [NSView] = [contentView]
        var cancelButton: NSButton?
        while !queue.isEmpty {
            let view = queue.removeFirst()
            if let button = view as? NSButton, button.action == NSSelectorFromString("cancelRecording") {
                cancelButton = button
                break
            }
            queue.append(contentsOf: view.subviews)
        }
        try XCTUnwrap(cancelButton).performClick(nil)

        XCTAssertFalse(controller.isSpeaking)
        XCTAssertFalse(hud.isVisible)
        XCTAssertEqual(stopCalls, 2)

        // Natural didFinish also clears speaking state and dismisses the HUD.
        controller.speak("Finish naturally")
        let thirdUtterance = try XCTUnwrap(capturedUtterances.last)
        XCTAssertTrue(controller.isSpeaking)
        XCTAssertTrue(hud.isVisible)
        controller.speechSynthesizer(AVSpeechSynthesizer(), didFinish: thirdUtterance)
        XCTAssertFalse(controller.isSpeaking)
        XCTAssertFalse(hud.isVisible)
    }

    func testAppDelegateObserverUpdatesSpeakingStatusAndStopMenuItem() throws {
        let speech = MockSpeechPlaybackController()
        let delegate = AppDelegate()
        delegate.speechController = speech
        delegate.rebuildMenuForTesting()
        delegate.bindSpeechController()

        let stopItem = try XCTUnwrap(delegate.stopSpeakingMenuItemForTesting)
        XCTAssertTrue(stopItem.isHidden)
        XCTAssertFalse(delegate.isSpeaking)

        speech.speak("Menu bar indicator active")
        XCTAssertTrue(delegate.isSpeaking)
        XCTAssertFalse(stopItem.isHidden)

        delegate.stopSpeaking(nil)
        XCTAssertEqual(speech.stopCount, 1)
        XCTAssertFalse(delegate.isSpeaking)
        XCTAssertTrue(stopItem.isHidden)
    }

    func testDictationHandoffStopsActiveSpeechPlaybackController() async {
        let hud = VoiceHUDPanel()
        defer { hud.hide() }

        var stopCalls = 0
        let controller = SpeechPlaybackController(
            hudProvider: { hud },
            speakUtteranceAction: { _ in },
            stopSynthesizerAction: { stopCalls += 1 }
        )
        let dictation = VoiceDictationController(speechHandoff: {
            await controller.stopForDictationHandoff()
        })

        controller.speak("Speaking before dictation starts")
        XCTAssertTrue(controller.isSpeaking)
        XCTAssertTrue(hud.isVisible)

        await dictation.performSpeechHandoff()

        XCTAssertFalse(controller.isSpeaking)
        XCTAssertFalse(hud.isVisible)
        XCTAssertEqual(stopCalls, 1)
    }
}
