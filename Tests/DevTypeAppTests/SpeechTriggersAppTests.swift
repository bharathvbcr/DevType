import AppKit
import Carbon
import ExpanderEngine
import XCTest
@testable import DevTypeAppCore

private final class RefusalSpeechBackend: SpeechSynthesizingBackend, @unchecked Sendable {
    private let lock = UnfairLock()
    private var speakCountStorage = 0
    var speakCount: Int { lock.withLock { speakCountStorage } }

    func setEventHandler(_ handler: (@Sendable (SessionGeneration, SpeechSynthesisDelegateEvent) -> Void)?) {
        _ = handler
    }

    func availableVoices() -> [SynthesisVoiceCandidate] {
        [
            SynthesisVoiceCandidate(
                identifier: "com.apple.voice.compact.en-US.Samantha",
                name: "Samantha",
                language: "en-US"
            )
        ]
    }

    func speak(
        text: String,
        voiceIdentifier: String,
        rate: Float,
        pitchMultiplier: Float,
        volume: Float,
        generation: SessionGeneration
    ) -> Bool {
        _ = (text, voiceIdentifier, rate, pitchMultiplier, volume, generation)
        lock.withLock { speakCountStorage += 1 }
        return true
    }

    func pause() -> Bool { true }
    func resume() -> Bool { true }
    @discardableResult func stopImmediately() -> Bool { true }
}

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

    // MARK: - Unified VoiceSpeechController Defaults & Menu-Bar Wiring

    func testDefaultSpeechControllersUseSharedVoiceSpeechController() {
        let delegate = AppDelegate()
        XCTAssertTrue(
            delegate.speechController === VoiceSpeechController.shared,
            "AppDelegate must default live speech playback to VoiceSpeechController.shared."
        )

        let editor = SnippetEditorController(
            existing: nil,
            draft: nil,
            groups: [SnippetGroup(name: "General")],
            currentGroupID: nil,
            loc: .shared,
            persist: { _, _ in .refused(.failed("test")) },
            onDismiss: {}
        )
        XCTAssertTrue(
            editor.speechController === VoiceSpeechController.shared,
            "SnippetEditorController must default audition playback to VoiceSpeechController.shared."
        )
    }

    func testAppDelegateSpeechObserverUpdatesMenuBarStatusAndStopsPlayback() throws {
        let speech = MockSpeechPlaybackController()
        let delegate = AppDelegate()
        delegate.speechController = speech
        delegate.rebuildMenuForTesting()
        delegate.bindSpeechController()
        defer { delegate.unbindSpeechController() }

        let stopItem = try XCTUnwrap(delegate.stopSpeakingMenuItemForTesting)
        XCTAssertFalse(delegate.isSpeaking)
        XCTAssertTrue(stopItem.isHidden)

        speech.speak("Live menu-bar speech status")
        XCTAssertTrue(delegate.isSpeaking)
        XCTAssertFalse(stopItem.isHidden, "Stop Speaking menu item must appear while speech is active.")

        delegate.stopSpeaking(nil)
        XCTAssertEqual(speech.stopCount, 1)
        XCTAssertFalse(delegate.isSpeaking)
        XCTAssertTrue(stopItem.isHidden, "Stop Speaking menu item must hide once speech stops.")

        delegate.unbindSpeechController()
        speech.speak("After unbind")
        XCTAssertFalse(delegate.isSpeaking, "Removed observer must not update AppDelegate speaking state.")
    }

    func testSnippetEditorListenButtonResetsWhenAdmissionGateRefusesPlayback() async throws {
        let backend = RefusalSpeechBackend()
        let coordinator = SpeechSynthesisCoordinator(
            backend: backend,
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { true }),
            isEnabledProvider: { true },
            preferredLanguageProvider: { "en-US" }
        )
        let hud = VoiceHUDPanel()
        defer { hud.hide() }

        let voiceSpeech = VoiceSpeechController(
            coordinator: coordinator,
            hudProvider: { hud }
        )
        let controller = SnippetEditorController(
            existing: nil,
            draft: nil,
            groups: [SnippetGroup(name: "General")],
            currentGroupID: nil,
            loc: .shared,
            speechController: voiceSpeech,
            persist: { _, _ in .refused(.failed("test")) },
            onDismiss: {}
        )
        _ = controller.view

        let listenButton = try XCTUnwrap(controller.listenButton)
        controller.replacementView.string = "Blocked by secure input"
        controller.textDidChange(Notification(name: NSText.didChangeNotification, object: controller.replacementView))

        listenButton.performClick(nil)
        XCTAssertTrue(controller.isAuditioningSpeech)

        for _ in 0..<25 where controller.isAuditioningSpeech {
            try await Task.sleep(nanoseconds: 20_000_000)
        }

        XCTAssertFalse(controller.isAuditioningSpeech, "Listen button must reset when admission gate refuses playback.")
        XCTAssertEqual(listenButton.title, LocalizationManager.shared.s("editor.listen"))
        XCTAssertEqual(backend.speakCount, 0)
    }
}
