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

    // MARK: - SpeechPlaybackController Admission Gate & Voice Filter

    private final class StubSpeechSynthesizer: SpeechSynthesizing {
        var voices: [SpeechVoiceDescriptor] = [
            SpeechVoiceDescriptor(
                identifier: "com.apple.voice.compact.en-US.Samantha",
                name: "Samantha",
                language: "en-US"
            )
        ]
        var shouldSucceedSpeak = true
        private(set) var isSpeaking = false
        var onSpeakingStateChanged: ((Bool) -> Void)?
        private(set) var spokenCalls: [(text: String, configuration: SpeechOutputConfiguration)] = []
        private(set) var stopCount = 0

        func availableVoices() -> [SpeechVoiceDescriptor] {
            voices
        }

        @discardableResult
        func speak(_ text: String, configuration: SpeechOutputConfiguration) -> Bool {
            spokenCalls.append((text: text, configuration: configuration))
            guard shouldSucceedSpeak else {
                return false
            }
            isSpeaking = true
            onSpeakingStateChanged?(true)
            return true
        }

        func stop() {
            stopCount += 1
            let wasSpeaking = isSpeaking
            isSpeaking = false
            if wasSpeaking {
                onSpeakingStateChanged?(false)
            }
        }

        func simulateFinish() {
            guard isSpeaking else { return }
            isSpeaking = false
            onSpeakingStateChanged?(false)
        }
    }

    func testSpeechPlaybackControllerRefusesOversizedInputExceeding32KiB() {
        let synthesizer = StubSpeechSynthesizer()
        var refusals: [SpeechSynthesisFailure] = []
        var observedStates: [Bool] = []
        let controller = SpeechPlaybackController(
            synthesizer: synthesizer,
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { false }),
            isSpeechSynthesisEnabled: { true },
            configurationProvider: { .defaults },
            refusalNotifier: { refusals.append($0) }
        )
        _ = controller.addStateObserver { observedStates.append($0) }

        let oversized = String(repeating: "a", count: SpeechSynthesisAdmissionGate.defaultMaximumUTF8Bytes + 1)
        controller.speak(oversized)

        XCTAssertTrue(synthesizer.spokenCalls.isEmpty)
        XCTAssertFalse(controller.isSpeaking)
        XCTAssertEqual(
            refusals,
            [
                .exceedsByteLimit(
                    byteCount: SpeechSynthesisAdmissionGate.defaultMaximumUTF8Bytes + 1,
                    limit: SpeechSynthesisAdmissionGate.defaultMaximumUTF8Bytes
                )
            ]
        )
        XCTAssertEqual(observedStates, [false])
    }

    func testSpeechPlaybackControllerRefusesPlaybackWhenSecureInputIsActive() {
        let synthesizer = StubSpeechSynthesizer()
        var refusals: [SpeechSynthesisFailure] = []
        var observedStates: [Bool] = []
        let controller = SpeechPlaybackController(
            synthesizer: synthesizer,
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { true }),
            isSpeechSynthesisEnabled: { true },
            configurationProvider: { .defaults },
            refusalNotifier: { refusals.append($0) }
        )
        _ = controller.addStateObserver { observedStates.append($0) }

        controller.speak("Sensitive password field text")

        XCTAssertTrue(synthesizer.spokenCalls.isEmpty)
        XCTAssertFalse(controller.isSpeaking)
        XCTAssertEqual(refusals, [.secureInputActive])
        XCTAssertEqual(observedStates, [false])
    }

    func testSpeechPlaybackControllerHonorsDisabledSpeechSynthesisPreference() {
        let synthesizer = StubSpeechSynthesizer()
        var refusals: [SpeechSynthesisFailure] = []
        var observedStates: [Bool] = []
        let controller = SpeechPlaybackController(
            synthesizer: synthesizer,
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { false }),
            isSpeechSynthesisEnabled: { false },
            configurationProvider: { .defaults },
            refusalNotifier: { refusals.append($0) }
        )
        _ = controller.addStateObserver { observedStates.append($0) }

        controller.speak("Hello DevType")

        XCTAssertTrue(synthesizer.spokenCalls.isEmpty)
        XCTAssertFalse(controller.isSpeaking)
        XCTAssertEqual(refusals, [.disabled])
        XCTAssertEqual(observedStates, [false])
    }

    func testSpeechPlaybackControllerFailsClosedWhenSynthesizerRejectsVoiceAndResetsSnippetEditor() throws {
        let synthesizer = StubSpeechSynthesizer()
        synthesizer.shouldSucceedSpeak = false
        var refusals: [SpeechSynthesisFailure] = []
        let speechController = SpeechPlaybackController(
            synthesizer: synthesizer,
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { false }),
            isSpeechSynthesisEnabled: { true },
            configurationProvider: {
                SpeechOutputConfiguration(voiceIdentifier: "com.example.thirdparty.Voice")
            },
            refusalNotifier: { refusals.append($0) }
        )

        let editor = SnippetEditorController(
            existing: nil,
            draft: nil,
            groups: [SnippetGroup(name: "General")],
            currentGroupID: nil,
            loc: .shared,
            speechController: speechController,
            persist: { _, _ in .refused(.failed("test")) },
            onDismiss: {}
        )
        _ = editor.view

        let listenButton = try XCTUnwrap(editor.listenButton)
        editor.replacementView.string = "Audition with blocked voice"
        editor.textDidChange(Notification(name: NSText.didChangeNotification, object: editor.replacementView))

        listenButton.performClick(nil)

        XCTAssertFalse(speechController.isSpeaking)
        XCTAssertFalse(editor.isAuditioningSpeech, "Listen button state must reset when playback is refused.")
        XCTAssertEqual(listenButton.title, LocalizationManager.shared.s("editor.listen"))
        XCTAssertEqual(refusals, [.voiceNotPermitted])
    }

    func testSpeechPlaybackControllerSpeaksAdmittedTextWithCurrentConfigurationAndFinishes() {
        let synthesizer = StubSpeechSynthesizer()
        var refusals: [SpeechSynthesisFailure] = []
        var observedStates: [Bool] = []
        let expectedConfig = SpeechOutputConfiguration(
            voiceIdentifier: "com.apple.voice.compact.en-US.Samantha",
            rate: 0.65,
            pitch: 1.2,
            volume: 0.9
        )
        let controller = SpeechPlaybackController(
            synthesizer: synthesizer,
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { false }),
            isSpeechSynthesisEnabled: { true },
            configurationProvider: { expectedConfig },
            refusalNotifier: { refusals.append($0) }
        )
        _ = controller.addStateObserver { observedStates.append($0) }

        controller.speak("Hello permitted playback")

        XCTAssertTrue(refusals.isEmpty)
        XCTAssertTrue(controller.isSpeaking)
        XCTAssertEqual(synthesizer.spokenCalls.count, 1)
        XCTAssertEqual(synthesizer.spokenCalls[0].text, "Hello permitted playback")
        XCTAssertEqual(synthesizer.spokenCalls[0].configuration, expectedConfig)
        XCTAssertEqual(observedStates, [true])

        synthesizer.simulateFinish()

        XCTAssertFalse(controller.isSpeaking)
        XCTAssertEqual(observedStates, [true, false])
    }

    func testDictationHandoffStopsSpeechPlaybackController() async {
        let synthesizer = StubSpeechSynthesizer()
        let controller = SpeechPlaybackController(
            synthesizer: synthesizer,
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { false }),
            isSpeechSynthesisEnabled: { true },
            configurationProvider: { .defaults },
            refusalNotifier: { _ in }
        )

        controller.speak("Reading before dictation starts")
        XCTAssertTrue(controller.isSpeaking)

        let dictationController = VoiceDictationController(speechHandoff: {
            await MainActor.run {
                controller.stop()
            }
        })
        await dictationController.performSpeechHandoff()

        XCTAssertFalse(controller.isSpeaking)
        XCTAssertEqual(synthesizer.stopCount, 1)
    }
}
