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

    func testSnippetEditorListenNormalizesMarkdownAndPreservesPlainText() throws {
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

        // Plain Text is ON by default — literal Markdown markers must stay intact.
        XCTAssertTrue(controller.plainChip.isOn)
        controller.replacementView.string = "Use **asterisks** and `ticks` literally"
        controller.textDidChange(Notification(name: NSText.didChangeNotification, object: controller.replacementView))
        listenButton.performClick(nil)
        XCTAssertEqual(speech.spokenTexts.last, "Use **asterisks** and `ticks` literally")
        controller.stopAuditionSpeechIfNeeded()

        // Toggle Plain Text OFF (Markdown mode) — formatting markers and link URLs must be stripped.
        controller.chipTapped(controller.plainChip)
        XCTAssertFalse(controller.plainChip.isOn)
        controller.replacementView.string = "# Heading\n\n**Bold** and [Docs](https://example.com) with `code`"
        controller.textDidChange(Notification(name: NSText.didChangeNotification, object: controller.replacementView))
        listenButton.performClick(nil)
        XCTAssertEqual(speech.spokenTexts.last, "Heading\n\nBold and Docs with code")
        controller.stopAuditionSpeechIfNeeded()
    }

    func testSnippetEditorListenExpandsMacrosResolvesNestedAndDisablesForControlOnly() throws {
        let speech = MockSpeechPlaybackController()
        let controller = SnippetEditorController(
            existing: nil,
            draft: nil,
            groups: [SnippetGroup(name: "General")],
            currentGroupID: nil,
            loc: .shared,
            speechController: speech,
            nestedSnippetLookup: { abbreviation in
                abbreviation == ";sig" ? "Signed **DevType**" : nil
            },
            persist: { _, _ in .refused(.failed("test")) },
            onDismiss: {}
        )
        _ = controller.view

        let listenButton = try XCTUnwrap(controller.listenButton)

        // Control-only macros normalize to empty text, so Listen stays disabled and does not speak.
        controller.replacementView.string = "  %| %key:enter%  "
        controller.textDidChange(Notification(name: NSText.didChangeNotification, object: controller.replacementView))
        XCTAssertFalse(listenButton.isEnabled, "Listen pill must stay disabled when normalized text is empty.")
        controller.toggleAuditionSpeech(nil)
        XCTAssertTrue(speech.spokenTexts.isEmpty)
        XCTAssertFalse(controller.isAuditioningSpeech)

        // Markdown mode with nested snippet, date, fill-in default, and control macros.
        controller.chipTapped(controller.plainChip)
        XCTAssertFalse(controller.plainChip.isOn)
        let expectedDate = DateFormatLibrary.format("yyyy-MM-dd")
        controller.replacementView.string = "Hi %filltext:name=Name:default=Ada% on %date:yyyy-MM-dd% — %snippet:;sig%%|%key:enter%"
        controller.textDidChange(Notification(name: NSText.didChangeNotification, object: controller.replacementView))
        XCTAssertTrue(listenButton.isEnabled)

        listenButton.performClick(nil)
        XCTAssertEqual(speech.spokenTexts, ["Hi Ada on \(expectedDate) — Signed DevType"])
        controller.stopAuditionSpeechIfNeeded()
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
}
