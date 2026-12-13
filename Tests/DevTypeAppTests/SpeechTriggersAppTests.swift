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

    func testToggleSpeakSelectionRefusesConcealedSelectionAndShowsErrorToast() {
        let speech = MockSpeechPlaybackController()
        var shownToasts: [(message: String, symbol: String)] = []

        let delegate = AppDelegate()
        delegate.speechController = speech
        delegate.speechAdmissionGate = SpeechSynthesisAdmissionGate(isSecureContext: { false })
        delegate.speakSelectionToastPresenter = { message, symbol in
            shownToasts.append((message: message, symbol: symbol))
        }
        delegate.speakSelectionReader = { completion in
            completion(.selection(SelectionReader.Result(
                text: "super-secret-password",
                bundleID: "com.example.vault",
                isWeakAX: true,
                source: .clipboard,
                via: .clipboardCopy,
                clipboardPrivacyMarkers: [.concealed]
            )))
        }

        delegate.toggleSpeakSelection(nil)

        XCTAssertTrue(speech.spokenTexts.isEmpty, "Concealed selection must never reach speechController.speak")
        XCTAssertEqual(shownToasts.count, 1)
        XCTAssertEqual(
            shownToasts.first?.message,
            LocalizationManager.shared.s("voice.error.synthesisSecretRefused")
        )
        XCTAssertEqual(shownToasts.first?.symbol, "exclamationmark.triangle.fill")
    }

    func testRetryPaletteSpeechSelectionAfterFocusRefusesConcealedSelectionAndShowsErrorToast() {
        let speech = MockSpeechPlaybackController()
        var shownToasts: [(message: String, symbol: String)] = []
        let sourceApp = NSRunningApplication.current

        let delegate = AppDelegate()
        delegate.speechController = speech
        delegate.speechAdmissionGate = SpeechSynthesisAdmissionGate(isSecureContext: { false })
        delegate.frontmostPIDProvider = { sourceApp.processIdentifier }
        delegate.speakSelectionToastPresenter = { message, symbol in
            shownToasts.append((message: message, symbol: symbol))
        }
        delegate.speakSelectionReader = { completion in
            completion(.selection(SelectionReader.Result(
                text: "palette-secret-value",
                bundleID: "com.example.vault",
                isWeakAX: true,
                source: .clipboard,
                via: .clipboardCopy,
                clipboardPrivacyMarkers: [.concealed]
            )))
        }

        delegate.retryPaletteSpeechSelectionAfterFocus(sourceApp: sourceApp)

        XCTAssertTrue(speech.spokenTexts.isEmpty, "Concealed selection must never reach speechController.speak")
        XCTAssertEqual(shownToasts.count, 1)
        XCTAssertEqual(
            shownToasts.first?.message,
            LocalizationManager.shared.s("voice.error.synthesisSecretRefused")
        )
        XCTAssertEqual(shownToasts.first?.symbol, "exclamationmark.triangle.fill")
    }

    func testRunPaletteSpeakSelectionRefusesConcealedAndAdmitsNonConcealedSelection() {
        let speech = MockSpeechPlaybackController()
        var shownToasts: [(message: String, symbol: String)] = []

        let delegate = AppDelegate()
        delegate.speechController = speech
        delegate.speechAdmissionGate = SpeechSynthesisAdmissionGate(isSecureContext: { false })
        delegate.speakSelectionToastPresenter = { message, symbol in
            shownToasts.append((message: message, symbol: symbol))
        }

        let concealed = SelectionReader.Result(
            text: "secret-from-palette",
            bundleID: "com.example.vault",
            isWeakAX: true,
            source: .clipboard,
            via: .clipboardCopy,
            clipboardPrivacyMarkers: [.concealed]
        )
        delegate.runPaletteSpeakSelection(sourceApp: nil, selection: .selection(concealed))
        XCTAssertTrue(speech.spokenTexts.isEmpty)
        XCTAssertEqual(shownToasts.count, 1)
        XCTAssertEqual(
            shownToasts.first?.message,
            LocalizationManager.shared.s("voice.error.synthesisSecretRefused")
        )

        let allowed = SelectionReader.Result(
            text: "Normal selection text",
            bundleID: "com.example.editor",
            isWeakAX: true,
            source: .clipboard,
            via: .clipboardCopy,
            clipboardPrivacyMarkers: [.transient]
        )
        delegate.runPaletteSpeakSelection(sourceApp: nil, selection: .selection(allowed))
        XCTAssertEqual(speech.spokenTexts, ["Normal selection text"])
        XCTAssertEqual(shownToasts.count, 1)
    }
}
