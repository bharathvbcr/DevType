import AppKit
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
        super.tearDown()
    }

    private final class MockSpeechPlaybackController: SpeechPlaybackControlling {
        private(set) var isSpeaking = false
        private(set) var isPaused = false
        private(set) var spokenTexts: [String] = []
        private(set) var togglePauseCount = 0
        private(set) var stopCount = 0
        private var observers: [UUID: (Bool) -> Void] = [:]

        func speak(_ text: String) {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            spokenTexts.append(trimmed)
            isPaused = false
            setSpeaking(true)
        }

        func togglePause() {
            guard isSpeaking else { return }
            togglePauseCount += 1
            isPaused.toggle()
        }

        func stop() {
            stopCount += 1
            isPaused = false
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
            isPaused = false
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

    func testCommandPaletteTogglePauseSpeakingTogglesPlaybackPauseAndResume() throws {
        let speech = MockSpeechPlaybackController()
        speech.speak("Long passage for command palette pause")
        XCTAssertTrue(speech.isSpeaking)
        XCTAssertFalse(speech.isPaused)

        let delegate = AppDelegate()
        delegate.speechController = speech
        delegate.rebuildMenuForTesting()
        delegate.setSpeakingStatus(
            true,
            isPaused: false,
            onTogglePause: { speech.togglePause() },
            onStop: { speech.stop() }
        )

        let command = try XCTUnwrap(
            CommandPaletteCatalog.commands.first { $0.id == "speech.togglePause" }
        )

        delegate.handlePaletteCommand(
            command,
            insertText: "",
            sourceApp: nil,
            selection: .failure(.noFocusedElement)
        )
        XCTAssertEqual(speech.togglePauseCount, 1)
        XCTAssertTrue(speech.isPaused)
        XCTAssertEqual(
            delegate.pauseResumeSpeakingMenuItemForTesting?.title,
            LocalizationManager.shared.s("menu.resumeSpeaking")
        )

        delegate.handlePaletteCommand(
            command,
            insertText: "",
            sourceApp: nil,
            selection: .failure(.noFocusedElement)
        )
        XCTAssertEqual(speech.togglePauseCount, 2)
        XCTAssertFalse(speech.isPaused)
        XCTAssertEqual(
            delegate.pauseResumeSpeakingMenuItemForTesting?.title,
            LocalizationManager.shared.s("menu.pauseSpeaking")
        )
    }

    func testMenuBarPauseResumeSpeakingMenuItemTracksPlaybackAndPauseState() throws {
        let loc = LocalizationManager.shared
        let delegate = AppDelegate()
        delegate.rebuildMenuForTesting()

        let pauseResumeItem = try XCTUnwrap(delegate.pauseResumeSpeakingMenuItemForTesting)
        let stopItem = try XCTUnwrap(delegate.stopSpeakingMenuItemForTesting)
        XCTAssertTrue(pauseResumeItem.isHidden, "Pause/Resume item must be hidden when idle")
        XCTAssertTrue(stopItem.isHidden, "Stop item must be hidden when idle")

        var toggleCount = 0
        var stopCount = 0
        delegate.setSpeakingStatus(
            true,
            isPaused: false,
            onTogglePause: { toggleCount += 1 },
            onStop: { stopCount += 1 }
        )
        XCTAssertFalse(pauseResumeItem.isHidden)
        XCTAssertFalse(stopItem.isHidden)
        XCTAssertEqual(pauseResumeItem.title, loc.s("menu.pauseSpeaking"))

        delegate.togglePauseSpeaking(nil)
        XCTAssertEqual(toggleCount, 1)
        XCTAssertFalse(pauseResumeItem.isHidden)
        XCTAssertEqual(pauseResumeItem.title, loc.s("menu.resumeSpeaking"))

        delegate.togglePauseSpeaking(nil)
        XCTAssertEqual(toggleCount, 2)
        XCTAssertEqual(pauseResumeItem.title, loc.s("menu.pauseSpeaking"))

        delegate.stopSpeaking(nil)
        XCTAssertEqual(stopCount, 1)
        XCTAssertTrue(pauseResumeItem.isHidden)
        XCTAssertTrue(stopItem.isHidden)
    }
}
