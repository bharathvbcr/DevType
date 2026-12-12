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

    // MARK: - Unified VoiceSpeechController Admission Gate Enforcement

    private final class TriggerTestSpeechBackend: SpeechSynthesizingBackend, @unchecked Sendable {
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
            lock.withLock { speakCountStorage += 1 }
            return true
        }

        func pause() -> Bool { true }
        func resume() -> Bool { true }

        @discardableResult
        func stopImmediately() -> Bool { true }
    }

    private func waitUntil(timeout: TimeInterval = 0.5, condition: () -> Bool) {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
    }

    func testToggleSpeakSelectionRefusesOversizedAndSecureInputThroughAdmissionGate() {
        let oversizedText = String(repeating: "a", count: SpeechSynthesisAdmissionGate.defaultMaximumUTF8Bytes + 1)

        // 1. Oversized selection (> 32 KiB UTF-8)
        let oversizedBackend = TriggerTestSpeechBackend()
        let oversizedCoordinator = SpeechSynthesisCoordinator(
            backend: oversizedBackend,
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { false }),
            isEnabledProvider: { true },
            preferredLanguageProvider: { "en-US" }
        )
        let oversizedHUD = VoiceHUDPanel()
        defer { oversizedHUD.hide() }

        let delegate = AppDelegate()
        delegate.speechController = VoiceSpeechPlaybackAdapter(
            controller: VoiceSpeechController(
                coordinator: oversizedCoordinator,
                hudProvider: { oversizedHUD }
            )
        )
        delegate.readSpeechSelection = { completion in
            completion(.selection(SelectionReader.Result(
                text: oversizedText,
                bundleID: "com.apple.TextEdit",
                isWeakAX: false
            )))
        }

        delegate.toggleSpeakSelection(nil)
        let expectedOversizedMessage = LocalizationManager.shared.s("voice.error.synthesisInputTooLarge")
        waitUntil { (oversizedHUD.accessibilityValue() as? String) == expectedOversizedMessage }

        XCTAssertEqual(oversizedBackend.speakCount, 0)
        XCTAssertEqual(oversizedHUD.accessibilityValue() as? String, expectedOversizedMessage)

        // 2. Active Secure Event Input
        let secureBackend = TriggerTestSpeechBackend()
        let secureCoordinator = SpeechSynthesisCoordinator(
            backend: secureBackend,
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { true }),
            isEnabledProvider: { true },
            preferredLanguageProvider: { "en-US" }
        )
        let secureHUD = VoiceHUDPanel()
        defer { secureHUD.hide() }

        delegate.speechController = VoiceSpeechPlaybackAdapter(
            controller: VoiceSpeechController(
                coordinator: secureCoordinator,
                hudProvider: { secureHUD }
            )
        )
        delegate.readSpeechSelection = { completion in
            completion(.selection(SelectionReader.Result(
                text: "Sensitive password input",
                bundleID: "com.apple.TextEdit",
                isWeakAX: false
            )))
        }

        delegate.toggleSpeakSelection(nil)
        let expectedSecureMessage = LocalizationManager.shared.s("voice.error.synthesisSecureInput")
        waitUntil { (secureHUD.accessibilityValue() as? String) == expectedSecureMessage }

        XCTAssertEqual(secureBackend.speakCount, 0)
        XCTAssertEqual(secureHUD.accessibilityValue() as? String, expectedSecureMessage)
    }

    func testPaletteSpeakSelectionRefusesOversizedAndSecureInputThroughAdmissionGate() {
        let oversizedText = String(repeating: "b", count: SpeechSynthesisAdmissionGate.defaultMaximumUTF8Bytes + 1)

        // 1. Oversized selection (> 32 KiB UTF-8)
        let oversizedBackend = TriggerTestSpeechBackend()
        let oversizedCoordinator = SpeechSynthesisCoordinator(
            backend: oversizedBackend,
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { false }),
            isEnabledProvider: { true },
            preferredLanguageProvider: { "en-US" }
        )
        let oversizedHUD = VoiceHUDPanel()
        defer { oversizedHUD.hide() }

        let delegate = AppDelegate()
        delegate.speechController = VoiceSpeechPlaybackAdapter(
            controller: VoiceSpeechController(
                coordinator: oversizedCoordinator,
                hudProvider: { oversizedHUD }
            )
        )
        delegate.runPaletteSpeakSelection(
            sourceApp: nil,
            selection: .selection(SelectionReader.Result(
                text: oversizedText,
                bundleID: "com.apple.TextEdit",
                isWeakAX: false
            ))
        )

        let expectedOversizedMessage = LocalizationManager.shared.s("voice.error.synthesisInputTooLarge")
        waitUntil { (oversizedHUD.accessibilityValue() as? String) == expectedOversizedMessage }

        XCTAssertEqual(oversizedBackend.speakCount, 0)
        XCTAssertEqual(oversizedHUD.accessibilityValue() as? String, expectedOversizedMessage)

        // 2. Active Secure Event Input
        let secureBackend = TriggerTestSpeechBackend()
        let secureCoordinator = SpeechSynthesisCoordinator(
            backend: secureBackend,
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { true }),
            isEnabledProvider: { true },
            preferredLanguageProvider: { "en-US" }
        )
        let secureHUD = VoiceHUDPanel()
        defer { secureHUD.hide() }

        delegate.speechController = VoiceSpeechPlaybackAdapter(
            controller: VoiceSpeechController(
                coordinator: secureCoordinator,
                hudProvider: { secureHUD }
            )
        )
        delegate.runPaletteSpeakSelection(
            sourceApp: nil,
            selection: .selection(SelectionReader.Result(
                text: "Sensitive palette text",
                bundleID: "com.apple.TextEdit",
                isWeakAX: false
            ))
        )

        let expectedSecureMessage = LocalizationManager.shared.s("voice.error.synthesisSecureInput")
        waitUntil { (secureHUD.accessibilityValue() as? String) == expectedSecureMessage }

        XCTAssertEqual(secureBackend.speakCount, 0)
        XCTAssertEqual(secureHUD.accessibilityValue() as? String, expectedSecureMessage)
    }

    func testSnippetEditorAuditionRefusesOversizedAndSecureInputAndResetsButtonState() throws {
        let oversizedText = String(repeating: "c", count: SpeechSynthesisAdmissionGate.defaultMaximumUTF8Bytes + 1)

        // 1. Oversized snippet body (> 32 KiB UTF-8)
        let oversizedBackend = TriggerTestSpeechBackend()
        let oversizedCoordinator = SpeechSynthesisCoordinator(
            backend: oversizedBackend,
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { false }),
            isEnabledProvider: { true },
            preferredLanguageProvider: { "en-US" }
        )
        let oversizedHUD = VoiceHUDPanel()
        defer { oversizedHUD.hide() }

        let oversizedEditor = SnippetEditorController(
            existing: nil,
            draft: nil,
            groups: [SnippetGroup(name: "General")],
            currentGroupID: nil,
            loc: .shared,
            speechController: VoiceSpeechPlaybackAdapter(
                controller: VoiceSpeechController(
                    coordinator: oversizedCoordinator,
                    hudProvider: { oversizedHUD }
                )
            ),
            persist: { _, _ in .refused(.failed("test")) },
            onDismiss: {}
        )
        _ = oversizedEditor.view
        oversizedEditor.replacementView.string = oversizedText
        oversizedEditor.toggleAuditionSpeech(nil)

        let expectedOversizedMessage = LocalizationManager.shared.s("voice.error.synthesisInputTooLarge")
        waitUntil {
            !oversizedEditor.isAuditioningSpeech
                && (oversizedHUD.accessibilityValue() as? String) == expectedOversizedMessage
        }

        XCTAssertEqual(oversizedBackend.speakCount, 0)
        XCTAssertFalse(oversizedEditor.isAuditioningSpeech)
        XCTAssertEqual(try XCTUnwrap(oversizedEditor.listenButton).title, LocalizationManager.shared.s("editor.listen"))
        XCTAssertEqual(oversizedHUD.accessibilityValue() as? String, expectedOversizedMessage)

        // 2. Active Secure Event Input
        let secureBackend = TriggerTestSpeechBackend()
        let secureCoordinator = SpeechSynthesisCoordinator(
            backend: secureBackend,
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { true }),
            isEnabledProvider: { true },
            preferredLanguageProvider: { "en-US" }
        )
        let secureHUD = VoiceHUDPanel()
        defer { secureHUD.hide() }

        let secureEditor = SnippetEditorController(
            existing: nil,
            draft: nil,
            groups: [SnippetGroup(name: "General")],
            currentGroupID: nil,
            loc: .shared,
            speechController: VoiceSpeechPlaybackAdapter(
                controller: VoiceSpeechController(
                    coordinator: secureCoordinator,
                    hudProvider: { secureHUD }
                )
            ),
            persist: { _, _ in .refused(.failed("test")) },
            onDismiss: {}
        )
        _ = secureEditor.view
        secureEditor.replacementView.string = "Audition body during secure input"
        secureEditor.toggleAuditionSpeech(nil)

        let expectedSecureMessage = LocalizationManager.shared.s("voice.error.synthesisSecureInput")
        waitUntil {
            !secureEditor.isAuditioningSpeech
                && (secureHUD.accessibilityValue() as? String) == expectedSecureMessage
        }

        XCTAssertEqual(secureBackend.speakCount, 0)
        XCTAssertFalse(secureEditor.isAuditioningSpeech)
        XCTAssertEqual(try XCTUnwrap(secureEditor.listenButton).title, LocalizationManager.shared.s("editor.listen"))
        XCTAssertEqual(secureHUD.accessibilityValue() as? String, expectedSecureMessage)
    }
}
