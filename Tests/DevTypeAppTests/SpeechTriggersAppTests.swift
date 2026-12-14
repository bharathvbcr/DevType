import AppKit
import Carbon
import ExpanderEngine
import XCTest
@testable import DevTypeAppCore

@MainActor
final class SpeechTriggersAppTests: XCTestCase {
    private var savedSpeakSelectionDefault: Any?
    private var savedPauseResumeDefault: Any?

    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
        savedSpeakSelectionDefault = UserDefaults.standard.object(forKey: HotkeyPreferences.speakSelectionKey)
        savedPauseResumeDefault = UserDefaults.standard.object(forKey: HotkeyPreferences.pauseResumeSpeechKey)
    }

    override func tearDown() {
        if let saved = savedSpeakSelectionDefault {
            UserDefaults.standard.set(saved, forKey: HotkeyPreferences.speakSelectionKey)
        } else {
            UserDefaults.standard.removeObject(forKey: HotkeyPreferences.speakSelectionKey)
        }
        if let saved = savedPauseResumeDefault {
            UserDefaults.standard.set(saved, forKey: HotkeyPreferences.pauseResumeSpeechKey)
        } else {
            UserDefaults.standard.removeObject(forKey: HotkeyPreferences.pauseResumeSpeechKey)
        }
        super.tearDown()
    }

    private final class MockSpeechPlaybackController: SpeechPlaybackControlling {
        private(set) var isSpeaking = false
        private(set) var isPaused = false
        private(set) var spokenTexts: [String] = []
        private(set) var stopCount = 0
        private(set) var togglePauseCount = 0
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
            if !speaking { isPaused = false }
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

    // MARK: - Pause / Resume Speech Hotkey, Menu, Catalog, and Preferences

    func testPauseResumeSpeechHotkeyUnboundByDefaultPersistsAndClears() {
        HotkeyPreferences.resetPauseResumeSpeechShortcut()
        XCTAssertNil(HotkeyPreferences.pauseResumeSpeechShortcut)

        let custom = DevTypeShortcut(
            keyCode: UInt32(kVK_ANSI_P),
            carbonModifiers: UInt32(cmdKey | optionKey)
        )
        HotkeyPreferences.pauseResumeSpeechShortcut = custom
        XCTAssertEqual(HotkeyPreferences.pauseResumeSpeechShortcut, custom)

        HotkeyPreferences.pauseResumeSpeechShortcut = nil
        XCTAssertNil(HotkeyPreferences.pauseResumeSpeechShortcut)

        // BuiltInHotkey.pauseResumeSpeech allows nil clearing via HotkeyBindingApply.commit.
        HotkeyPreferences.pauseResumeSpeechShortcut = custom
        var didReload = false
        HotkeyBindingApply.commit(nil, kind: .pauseResumeSpeech, manager: nil) {
            didReload = true
        }
        XCTAssertTrue(didReload)
        XCTAssertNil(HotkeyPreferences.pauseResumeSpeechShortcut)
    }

    func testHotkeyManagerTracksAndClearsPauseResumeSpeechShortcut() {
        HotkeyPreferences.resetPauseResumeSpeechShortcut()
        let manager = HotkeyManager()
        XCTAssertNil(manager.pauseResumeSpeechShortcut)

        let custom = DevTypeShortcut(
            keyCode: UInt32(kVK_ANSI_P),
            carbonModifiers: UInt32(controlKey | optionKey)
        )
        _ = manager.apply(custom, to: .pauseResumeSpeech)
        XCTAssertEqual(manager.pauseResumeSpeechShortcut, custom)

        manager.clear(.pauseResumeSpeech)
        XCTAssertNil(manager.pauseResumeSpeechShortcut)
    }

    func testShortcutReferenceCatalogIncludesPauseResumeSpeechBoundAndUnbound() {
        LocalizationManager.shared.language = .en
        let loc = LocalizationManager.shared
        let search = DevTypeShortcut(keyCode: UInt32(kVK_ANSI_S), carbonModifiers: UInt32(controlKey))
        let ai = DevTypeShortcut(keyCode: UInt32(kVK_ANSI_A), carbonModifiers: UInt32(optionKey))
        let voice = DevTypeShortcut(keyCode: UInt32(kVK_F9), carbonModifiers: UInt32(cmdKey))
        let speak = DevTypeShortcut(keyCode: UInt32(kVK_ANSI_S), carbonModifiers: UInt32(cmdKey | optionKey))

        let unboundEntries = ShortcutReferenceCatalog.make(
            loc: loc,
            inlineSearch: search,
            aiPalette: ai,
            voice: voice,
            speakSelection: speak,
            pauseResumeSpeech: nil
        )
        XCTAssertEqual(unboundEntries[4].title, loc.s("home.hotkeys.pauseResumeSpeech"))
        XCTAssertEqual(unboundEntries[4].keyCaps, [loc.s("shortcut.none")])
        XCTAssertNil(unboundEntries[4].note)

        let pause = DevTypeShortcut(keyCode: UInt32(kVK_ANSI_P), carbonModifiers: UInt32(cmdKey | optionKey))
        let boundEntries = ShortcutReferenceCatalog.make(
            loc: loc,
            inlineSearch: search,
            aiPalette: ai,
            voice: voice,
            speakSelection: speak,
            pauseResumeSpeech: pause
        )
        XCTAssertEqual(boundEntries[4].title, loc.s("home.hotkeys.pauseResumeSpeech"))
        XCTAssertEqual(boundEntries[4].keyCaps, pause.keyCaps)
        XCTAssertNil(boundEntries[4].note)
    }

    func testAppDelegatePauseResumeMenuItemSyncAndTogglePause() throws {
        LocalizationManager.shared.language = .en
        let loc = LocalizationManager.shared
        let speech = MockSpeechPlaybackController()
        let delegate = AppDelegate()
        delegate.speechController = speech
        delegate.rebuildMenuForTesting()

        let pauseItem = try XCTUnwrap(delegate.pauseResumeSpeakingMenuItemForTesting)
        XCTAssertTrue(pauseItem.isHidden, "Pause/Resume menu item must be hidden when idle")

        speech.speak("Reading long paragraph")
        delegate.setSpeakingStatus(true, isPaused: false, onStop: { speech.stop() }, onTogglePause: {
            speech.togglePause()
            delegate.setSpeakingStatus(
                speech.isSpeaking,
                isPaused: speech.isPaused,
                onStop: { speech.stop() }
            )
        })
        XCTAssertFalse(pauseItem.isHidden)
        XCTAssertEqual(pauseItem.title, loc.s("menu.pauseSpeaking"))

        delegate.togglePauseSpeaking(nil)
        XCTAssertEqual(speech.togglePauseCount, 1)
        XCTAssertTrue(speech.isPaused)
        XCTAssertEqual(pauseItem.title, loc.s("menu.resumeSpeaking"))

        delegate.togglePauseSpeaking(nil)
        XCTAssertEqual(speech.togglePauseCount, 2)
        XCTAssertFalse(speech.isPaused)
        XCTAssertEqual(pauseItem.title, loc.s("menu.pauseSpeaking"))

        delegate.stopSpeaking(nil)
        XCTAssertTrue(pauseItem.isHidden)
        XCTAssertFalse(speech.isSpeaking)
    }

    func testHotkeysPreferencesPauseResumeCardRecorderClearAndKeyViewLoop() throws {
        LocalizationManager.shared.language = .en
        let loc = LocalizationManager.shared
        HotkeyPreferences.resetPauseResumeSpeechShortcut()

        let controller = HotkeysPreferencesViewController()
        controller.hotkeyManager = nil
        let root = controller.view

        func descendants(of view: NSView) -> [NSView] {
            var all: [NSView] = [view]
            for sub in view.subviews {
                all.append(contentsOf: descendants(of: sub))
            }
            return all
        }

        let allViews = descendants(of: root)
        let pauseRecorder = try XCTUnwrap(
            allViews.compactMap { $0 as? ShortcutRecorderView }
                .first { $0.accessibilityLabel() == loc.s("prefs.hotkeys.pauseResumeSpeech") }
        )
        let clearButton = try XCTUnwrap(
            allViews.compactMap { $0 as? CapsuleButton }
                .first { $0.title == loc.s("shortcut.clear") }
        )

        XCTAssertNil(pauseRecorder.shortcut)
        XCTAssertFalse(clearButton.isEnabled, "Clear button must be disabled when shortcut is unbound")

        let custom = DevTypeShortcut(
            keyCode: UInt32(kVK_ANSI_P),
            carbonModifiers: UInt32(cmdKey | optionKey)
        )
        HotkeyPreferences.pauseResumeSpeechShortcut = custom
        controller.reload()

        XCTAssertEqual(pauseRecorder.shortcut, custom)
        XCTAssertTrue(clearButton.isEnabled, "Clear button must enable when shortcut is bound")

        clearButton.performClick(nil)
        XCTAssertNil(HotkeyPreferences.pauseResumeSpeechShortcut)
        XCTAssertNil(pauseRecorder.shortcut)
        XCTAssertFalse(clearButton.isEnabled)
    }
}
