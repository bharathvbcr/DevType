import AppKit
import Carbon
import CoreAudio
import ExpanderEngine
import XCTest
@testable import DevTypeAppCore

private final class TriggerStaticOutputInspector: OutputDeviceInspecting, @unchecked Sendable {
    func defaultOutputDevice() -> AudioObjectID? { 10 }
    func transportType(of device: AudioObjectID) -> UInt32? {
        _ = device
        return kAudioDeviceTransportTypeBuiltIn
    }

    func currentOutputRoute() -> AudioDeviceRoute {
        AudioDeviceRoute(deviceID: 10, transportType: kAudioDeviceTransportTypeBuiltIn)
    }

    func startObservingDefaultOutputChanges(_ onChange: @escaping @Sendable (AudioDeviceRoute) -> Void) {
        _ = onChange
    }

    func stopObservingDefaultOutputChanges() {}
}

private struct TriggerNoOpCuePlayer: VoiceSoundCuePlaying {
    func play(_ cue: VoiceSoundCue) async {
        _ = cue
    }
}

private func makeTriggerTestingArbitrator() -> VoiceAudioArbitrator {
    VoiceAudioArbitrator(
        outputInspector: TriggerStaticOutputInspector(),
        readInputRoute: {
            AudioDeviceRoute(deviceID: 11, transportType: kAudioDeviceTransportTypeBuiltIn)
        },
        soundPlayer: TriggerNoOpCuePlayer(),
        startCueSettlingNanoseconds: 0
    )
}

private final class TriggerTestSpeechBackend: SpeechSynthesizingBackend, @unchecked Sendable {
    private let lock = UnfairLock()
    private var count = 0
    var speakCount: Int { lock.withLock { count } }
    func setEventHandler(_ handler: (@Sendable (SessionGeneration, UInt64, SpeechSynthesisDelegateEvent) -> Void)?) {}
    func availableVoices() -> [SynthesisVoiceCandidate] {
        [SynthesisVoiceCandidate(identifier: "com.apple.voice.compact.en-US.Samantha", name: "Samantha", language: "en-US")]
    }

    func speak(
        text: String,
        voiceIdentifier: String,
        rate: Float,
        pitchMultiplier: Float,
        volume: Float,
        generation: SessionGeneration
    ) -> Bool {
        lock.withLock { count += 1 }
        return true
    }

    func pause() -> Bool { true }
    func resume() -> Bool { true }
    func stopImmediately() -> Bool { true }
}

@MainActor
final class SpeechTriggersAppTests: XCTestCase {
    private var savedSpeakSelectionDefault: Any?
    private var savedPauseResumeDefault: Any?
    private var savedSpeechEnabledDefault: Any?

    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
        savedSpeakSelectionDefault = UserDefaults.standard.object(forKey: HotkeyPreferences.speakSelectionKey)
        savedPauseResumeDefault = UserDefaults.standard.object(forKey: HotkeyPreferences.pauseResumeSpeechKey)
        savedSpeechEnabledDefault = UserDefaults.standard.object(forKey: VoicePreferences.ttsEnabledKey)
        UserDefaults.standard.removeObject(forKey: VoicePreferences.ttsEnabledKey)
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
        if let saved = savedSpeechEnabledDefault {
            UserDefaults.standard.set(saved, forKey: VoicePreferences.ttsEnabledKey)
        } else {
            UserDefaults.standard.removeObject(forKey: VoicePreferences.ttsEnabledKey)
        }
        super.tearDown()
    }

    private final class MockSpeechPlaybackController: SpeechPlaybackControlling {
        var isSpeechSynthesisEnabledOverride: Bool?
        var isSpeechSynthesisEnabled: Bool {
            isSpeechSynthesisEnabledOverride ?? VoicePreferences.isSpeechSynthesisEnabled
        }

        private(set) var playbackState: SpeechPlaybackState = .idle
        private(set) var spokenTexts: [String] = []
        private(set) var stopCount = 0
        private(set) var togglePauseCount = 0
        private var observers: [UUID: (SpeechPlaybackState) -> Void] = [:]
        private var activeHandle: SpeechPlaybackHandle?

        func speak(_ text: String) {
            _ = speakHandle(text)
        }

        @discardableResult
        func speakHandle(_ text: String) -> SpeechPlaybackHandle {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                let failed = SpeechPlaybackHandle(displayText: text, suppressHUD: false)
                failed.transition(to: .failed(.emptyText))
                return failed
            }
            if let previous = activeHandle {
                previous.transition(to: .preempted)
            }
            let handle = SpeechPlaybackHandle(
                displayText: trimmed,
                suppressHUD: false,
                stopHandler: { [weak self] target in
                    guard let self, self.activeHandle === target else { return }
                    self.activeHandle = nil
                    target.transition(to: .finished)
                    self.stopCount += 1
                    self.setPlaybackState(.idle)
                }
            )
            activeHandle = handle
            spokenTexts.append(trimmed)
            handle.transition(to: .speaking)
            setPlaybackState(.speaking)
            return handle
        }

        private(set) var spokenSelections: [SelectionReader.Result] = []
        var onSpeakSelection: ((SelectionReader.Result) -> Void)?

        func speak(selection: SelectionReader.Result) {
            spokenSelections.append(selection)
            speak(selection.text)
            onSpeakSelection?(selection)
        }

        func togglePause() {
            guard playbackState.isActive else { return }
            togglePauseCount += 1
            setPlaybackState(playbackState == .paused ? .speaking : .paused)
        }

        func stop() {
            stopCount += 1
            let current = activeHandle
            activeHandle = nil
            current?.transition(to: .finished)
            setPlaybackState(.idle)
        }

        @discardableResult
        func addStateObserver(_ observer: @escaping (SpeechPlaybackState) -> Void) -> UUID {
            let token = UUID()
            observers[token] = observer
            return token
        }

        func removeStateObserver(_ token: UUID) {
            observers.removeValue(forKey: token)
        }

        func simulateFinishedSpeaking() {
            let current = activeHandle
            activeHandle = nil
            current?.transition(to: .finished)
            setPlaybackState(.idle)
        }

        var observerCount: Int { observers.count }

        private func setPlaybackState(_ newState: SpeechPlaybackState) {
            guard playbackState != newState else { return }
            playbackState = newState
            for observer in observers.values {
                observer(newState)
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

    func testAppDelegateAndSnippetEditorDefaultToVoiceSpeechControllerShared() {
        let delegate = AppDelegate()
        XCTAssertTrue(delegate.speechController === VoiceSpeechController.shared)

        let editor = SnippetEditorController(
            existing: nil,
            draft: nil,
            groups: [SnippetGroup(name: "General")],
            currentGroupID: nil,
            loc: .shared,
            persist: { _, _ in .refused(.failed("test")) },
            onDismiss: {}
        )
        XCTAssertTrue(editor.speechController === VoiceSpeechController.shared)
    }

    func testSnippetEditorAuditionThroughVoiceSpeechControllerRefusesSecureInputAndResetsButton() throws {
        let backend = TriggerTestSpeechBackend()
        let coordinator = SpeechSynthesisCoordinator(
            backend: backend,
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { true }),
            audioArbitrator: makeTriggerTestingArbitrator(),
            isEnabledProvider: { true },
            preferredLanguageProvider: { "en-US" }
        )
        let hud = VoiceHUDPanel()
        defer { hud.hide() }
        let speechController = VoiceSpeechController(
            coordinator: coordinator,
            hudProvider: { hud }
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

        editor.replacementView.string = "Sensitive snippet body"
        editor.textDidChange(Notification(name: NSText.didChangeNotification, object: editor.replacementView))
        listenButton.performClick(nil)
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))

        XCTAssertEqual(backend.speakCount, 0)
        XCTAssertFalse(editor.isAuditioningSpeech)
        XCTAssertEqual(listenButton.title, LocalizationManager.shared.s("editor.listen"))
    }

    // MARK: - Speech Macro & Markdown Rendering Pipeline

    func testSnippetEditorListenAuditionsRenderedMacrosMarkdownAndNestedSnippets() throws {
        let speech = MockSpeechPlaybackController()
        let controller = SnippetEditorController(
            existing: nil,
            draft: nil,
            groups: [SnippetGroup(name: "General")],
            currentGroupID: nil,
            loc: .shared,
            speechController: speech,
            speechSnippetLookup: { abbrev in
                abbrev == "sig" ? "Best regards, **DevType**" : nil
            },
            persist: { _, _ in .refused(.failed("test")) },
            onDismiss: {}
        )
        _ = controller.view

        let listenButton = try XCTUnwrap(controller.listenButton)
        controller.plainChip?.isOn = false
        controller.replacementView.string = "# Hello %filltext:name=Customer%\n\n- Check %clipboard\n- Visit [Docs](https://devtype.app)\n\n%snippet:sig%%|"
        controller.textDidChange(Notification(name: NSText.didChangeNotification, object: controller.replacementView))

        XCTAssertTrue(listenButton.isEnabled)
        listenButton.performClick(nil)

        let clipboardLabel = LocalizationManager.shared.s("voice.speech.macro.clipboard")
        XCTAssertEqual(
            speech.spokenTexts,
            ["Hello Customer\nCheck \(clipboardLabel)\nVisit Docs\nBest regards, DevType"]
        )
    }

    func testSnippetEditorDisablesListenWhenSpokenOutputIsEmpty() throws {
        let speech = MockSpeechPlaybackController()
        let controller = SnippetEditorController(
            existing: nil,
            draft: nil,
            groups: [SnippetGroup(name: "General")],
            currentGroupID: nil,
            loc: .shared,
            speechController: speech,
            speechSnippetLookup: { _ in nil },
            persist: { _, _ in .refused(.failed("test")) },
            onDismiss: {}
        )
        _ = controller.view

        let listenButton = try XCTUnwrap(controller.listenButton)

        // Non-spoken tokens only (`%|` and `%key:...%`) must render empty and disable Listen.
        controller.replacementView.string = "%|%key:enter%"
        controller.textDidChange(Notification(name: NSText.didChangeNotification, object: controller.replacementView))
        XCTAssertFalse(listenButton.isEnabled)
        controller.toggleAuditionSpeech(nil)
        XCTAssertTrue(speech.spokenTexts.isEmpty)
        XCTAssertFalse(controller.isAuditioningSpeech)

        // Formatting-only Markdown (`---`) must also render empty and disable Listen in Markdown mode.
        controller.plainChip?.isOn = false
        controller.replacementView.string = "---"
        controller.textDidChange(Notification(name: NSText.didChangeNotification, object: controller.replacementView))
        XCTAssertFalse(listenButton.isEnabled)
        controller.toggleAuditionSpeech(nil)
        XCTAssertTrue(speech.spokenTexts.isEmpty)
        XCTAssertFalse(controller.isAuditioningSpeech)
    }

    func testVoiceSpeechControllerSpeakSnippetAlignsHUDActiveTextWithRenderedSpeech() async {
        final class CapturingSpeechBackend: SpeechSynthesizingBackend, @unchecked Sendable {
            private let lock = UnfairLock()
            private var spokenStorage: [String] = []
            var spokenTexts: [String] { lock.withLock { spokenStorage } }

            func setEventHandler(_ handler: (@Sendable (SessionGeneration, UInt64, SpeechSynthesisDelegateEvent) -> Void)?) {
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
                _ = (voiceIdentifier, rate, pitchMultiplier, volume, generation)
                lock.withLock { spokenStorage.append(text) }
                return true
            }

            func pause() -> Bool { true }
            func resume() -> Bool { true }
            func stopImmediately() -> Bool { true }
        }

        let backend = CapturingSpeechBackend()
        let coordinator = SpeechSynthesisCoordinator(
            backend: backend,
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { false }),
            audioArbitrator: makeTriggerTestingArbitrator(),
            speechRenderer: SnippetSpeechRenderer(
                macroRenderer: SpeechMacroRenderer(
                    labels: SpeechMacroRenderer.Labels(clipboard: "clipboard", uuid: "UUID", random: "random value")
                )
            ),
            snippetLookup: { abbrev in
                abbrev == "sig" ? "Thanks, **Team**" : nil
            },
            isEnabledProvider: { true },
            preferredLanguageProvider: { "en-US" }
        )
        let hud = VoiceHUDPanel()
        defer { hud.hide() }

        let speechController = VoiceSpeechController(
            coordinator: coordinator,
            hudProvider: { hud }
        )

        let snippet = SnippetModel(
            title: "Markdown Reply",
            triggerKeyword: ";md",
            replacementText: "# Hello %filltext:name=Customer%\n\n- Check %clipboard\n\n%snippet:sig%",
            isPlainText: false,
            contentFormat: .markdown
        )

        let expected = "Hello Customer\nCheck clipboard\nThanks, Team"
        let task = speechController.speak(snippet: snippet)
        await task.value
        let gen = await coordinator.currentGeneration
        await coordinator.handleDelegateEvent(.willSpeak(utf16Location: 6, utf16Length: 8), generation: gen)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        XCTAssertEqual(backend.spokenTexts, [expected])
        XCTAssertEqual(hud.accessibilityValue() as? String, expected)
    }

    func testToggleSpeakSelectionRefusesConcealedSelectionAndShowsErrorToast() {
        let speech = MockSpeechPlaybackController()
        var shownToasts: [(message: String, symbol: String)] = []
        let toastShown = expectation(description: "Concealed selection toast shown")

        let delegate = AppDelegate()
        delegate.speechController = speech
        delegate.speechAdmissionGate = SpeechSynthesisAdmissionGate(isSecureContext: { false })
        delegate.speakSelectionToastPresenter = { message, symbol in
            shownToasts.append((message: message, symbol: symbol))
            toastShown.fulfill()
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
        wait(for: [toastShown], timeout: 2.0)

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
        let toastShown = expectation(description: "Palette retry concealed selection toast shown")
        let sourceApp = NSRunningApplication.current

        let delegate = AppDelegate()
        delegate.speechController = speech
        delegate.speechAdmissionGate = SpeechSynthesisAdmissionGate(isSecureContext: { false })
        delegate.frontmostPIDProvider = { sourceApp.processIdentifier }
        delegate.speakSelectionToastPresenter = { message, symbol in
            shownToasts.append((message: message, symbol: symbol))
            toastShown.fulfill()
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
        wait(for: [toastShown], timeout: 2.0)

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
        let toastShown = expectation(description: "Concealed palette selection toast shown")
        let spokeAllowed = expectation(description: "Allowed palette selection spoken")

        let delegate = AppDelegate()
        delegate.speechController = speech
        delegate.speechAdmissionGate = SpeechSynthesisAdmissionGate(isSecureContext: { false })
        delegate.speakSelectionToastPresenter = { message, symbol in
            shownToasts.append((message: message, symbol: symbol))
            toastShown.fulfill()
        }
        speech.onSpeakSelection = { _ in
            spokeAllowed.fulfill()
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
        wait(for: [toastShown], timeout: 2.0)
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
        wait(for: [spokeAllowed], timeout: 2.0)
        XCTAssertEqual(speech.spokenTexts, ["Normal selection text"])
        XCTAssertEqual(shownToasts.count, 1)
    }

    func testEscapeKeyWiringPassesThroughWhenDictationAndSpeechAreIdle() throws {
        // #154's escape chain, adapted to #150: `SpeechPlaybackController` is gone and
        // `AppDelegate.speechController` is `VoiceSpeechController.shared`, so the chain is
        // dictation, then `VoiceSpeechController.cancelActiveSpeechIfNeeded()`. Cancelling active
        // speech is covered in VoiceSpeechControllerTests against an injected coordinator.
        let savedOnExpansionSucceeded = EventTapEngine.shared.onExpansionSucceeded
        let savedPresentFillIn = EventTapEngine.shared.presentFillIn
        let savedPresentAITransform = EventTapEngine.shared.presentAITransform
        let savedPresentAITransformHint = EventTapEngine.shared.presentAITransformHint
        let savedOnEscapeKey = EventTapEngine.shared.onEscapeKey
        defer {
            EventTapEngine.shared.onExpansionSucceeded = savedOnExpansionSucceeded
            EventTapEngine.shared.presentFillIn = savedPresentFillIn
            EventTapEngine.shared.presentAITransform = savedPresentAITransform
            EventTapEngine.shared.presentAITransformHint = savedPresentAITransformHint
            EventTapEngine.shared.onEscapeKey = savedOnEscapeKey
        }

        let delegate = AppDelegate()
        delegate.wireExpansionUsage()

        let onEscapeKey = try XCTUnwrap(EventTapEngine.shared.onEscapeKey)
        XCTAssertFalse(VoiceSpeechController.shared.isSpeaking)
        XCTAssertFalse(onEscapeKey(), "Escape must pass through when dictation and speech are idle")
        XCTAssertFalse(onEscapeKey(), "A second Escape must pass through as well")
    }

    func testBindSpeechControllerDrivesMenuBarSpeakingStatusAndStopsThroughTheController() throws {
        let speech = MockSpeechPlaybackController()
        let delegate = AppDelegate()
        delegate.speechController = speech
        delegate.rebuildMenuForTesting()
        delegate.bindSpeechController()

        let stopMenuItem = try XCTUnwrap(delegate.stopSpeakingMenuItemForTesting)
        XCTAssertFalse(delegate.isSpeaking)
        XCTAssertTrue(stopMenuItem.isHidden)

        speech.speak("Menu bar speaking status check")
        XCTAssertTrue(delegate.isSpeaking)
        XCTAssertFalse(stopMenuItem.isHidden)

        delegate.stopSpeaking(nil)
        XCTAssertEqual(speech.stopCount, 1)
        XCTAssertFalse(delegate.isSpeaking)
        XCTAssertTrue(stopMenuItem.isHidden)

        // Playback ending on its own (not via the menu) clears the status too.
        speech.speak("Second utterance")
        XCTAssertTrue(delegate.isSpeaking)
        speech.stop()
        XCTAssertFalse(delegate.isSpeaking)
    }

    func testBindSpeechControllerSyncsAlreadyActivePlaybackAndRebindingDoesNotDoubleRegister() {
        let speech = MockSpeechPlaybackController()
        speech.speak("Already speaking before launch finished")
        let delegate = AppDelegate()
        delegate.speechController = speech
        delegate.rebuildMenuForTesting()

        delegate.bindSpeechController()
        XCTAssertTrue(delegate.isSpeaking, "The initial sync must reflect playback already in progress")

        delegate.bindSpeechController()
        XCTAssertEqual(speech.observerCount, 1, "Rebinding must replace, not add, the observer")
    }

    func testBindSpeechControllerSyncsPausedPlaybackAndRoutesMenuPauseResumeThroughTheController() throws {
        LocalizationManager.shared.language = .en
        let loc = LocalizationManager.shared
        let speech = MockSpeechPlaybackController()
        speech.speak("Paused before the menu bar was bound")
        speech.togglePause()
        XCTAssertTrue(speech.isPaused)

        let delegate = AppDelegate()
        delegate.speechController = speech
        delegate.rebuildMenuForTesting()
        delegate.bindSpeechController()

        let pauseItem = try XCTUnwrap(delegate.pauseResumeSpeakingMenuItemForTesting)
        XCTAssertFalse(pauseItem.isHidden)
        XCTAssertEqual(pauseItem.title, loc.s("menu.resumeSpeaking"), "The initial sync must carry the paused state")

        delegate.togglePauseSpeaking(nil)
        XCTAssertEqual(speech.togglePauseCount, 2, "Menu Resume must reach the bound controller")
        XCTAssertFalse(speech.isPaused)
        XCTAssertEqual(pauseItem.title, loc.s("menu.pauseSpeaking"))

        delegate.stopSpeaking(nil)
        XCTAssertEqual(speech.stopCount, 1, "Menu Stop must reach the bound controller")
        XCTAssertTrue(pauseItem.isHidden)
    }

    func testCommandPaletteTogglePauseSpeakingReachesTheBoundController() throws {
        // #202's palette test, adapted to #217: the handlers come from bindSpeechController, not
        // from a hand-built setSpeakingStatus call.
        LocalizationManager.shared.language = .en
        let speech = MockSpeechPlaybackController()
        let delegate = AppDelegate()
        delegate.speechController = speech
        delegate.rebuildMenuForTesting()
        delegate.bindSpeechController()
        speech.speak("Long passage for command palette pause")

        let command = try XCTUnwrap(
            CommandPaletteCatalog.commands.first { $0.id == "speech.togglePause" }
        )
        delegate.handlePaletteCommand(command, insertText: "", sourceApp: nil, selection: .failure(.noFocusedElement))
        XCTAssertEqual(speech.togglePauseCount, 1)
        XCTAssertTrue(speech.isPaused)
        XCTAssertEqual(
            delegate.pauseResumeSpeakingMenuItemForTesting?.title,
            LocalizationManager.shared.s("menu.resumeSpeaking")
        )

        delegate.handlePaletteCommand(command, insertText: "", sourceApp: nil, selection: .failure(.noFocusedElement))
        XCTAssertEqual(speech.togglePauseCount, 2)
        XCTAssertFalse(speech.isPaused)
        XCTAssertEqual(
            delegate.pauseResumeSpeakingMenuItemForTesting?.title,
            LocalizationManager.shared.s("menu.pauseSpeaking")
        )
    }

    func testPostBindHUDPauseSyncsMenuBarAndMenuResumeDoesNotInvertLabel() throws {
        LocalizationManager.shared.language = .en
        let loc = LocalizationManager.shared
        let speech = MockSpeechPlaybackController()
        let delegate = AppDelegate()
        delegate.speechController = speech
        delegate.rebuildMenuForTesting()
        delegate.bindSpeechController()

        let pauseItem = try XCTUnwrap(delegate.pauseResumeSpeakingMenuItemForTesting)
        speech.speak("Spoken passage paused from the Voice HUD")
        XCTAssertEqual(delegate.speechPlaybackState, .speaking)
        XCTAssertEqual(pauseItem.title, loc.s("menu.pauseSpeaking"))

        // Pausing directly on the controller (as the Voice HUD does) must sync the menu bar.
        speech.togglePause()
        XCTAssertEqual(delegate.speechPlaybackState, .paused)
        XCTAssertEqual(pauseItem.title, loc.s("menu.resumeSpeaking"))

        // Resuming from the menu bar must not invert the label.
        delegate.togglePauseSpeaking(nil)
        XCTAssertEqual(speech.togglePauseCount, 2)
        XCTAssertEqual(delegate.speechPlaybackState, .speaking)
        XCTAssertEqual(pauseItem.title, loc.s("menu.pauseSpeaking"))

        // Toggling from the Command Palette stays in lockstep with the controller and menu bar.
        let command = try XCTUnwrap(
            CommandPaletteCatalog.commands.first { $0.id == "speech.togglePause" }
        )
        delegate.handlePaletteCommand(command, insertText: "", sourceApp: nil, selection: .failure(.noFocusedElement))
        XCTAssertEqual(delegate.speechPlaybackState, .paused)
        XCTAssertEqual(pauseItem.title, loc.s("menu.resumeSpeaking"))

        delegate.stopSpeaking(nil)
        XCTAssertEqual(delegate.speechPlaybackState, .idle)
        XCTAssertTrue(pauseItem.isHidden)
    }

    func testAdmittedSpeakSelectionIsHandedToTheControllerAsASelectionForCoordinatorEnforcement() {
        let speech = MockSpeechPlaybackController()
        let delegate = AppDelegate()
        delegate.speechController = speech
        delegate.speechAdmissionGate = SpeechSynthesisAdmissionGate(isSecureContext: { false })
        delegate.speakSelectionToastPresenter = { _, _ in }

        let allowed = SelectionReader.Result(
            text: "Normal selection text",
            bundleID: "com.example.editor",
            isWeakAX: true,
            source: .clipboard,
            via: .clipboardCopy,
            clipboardPrivacyMarkers: [.transient]
        )
        delegate.speakSelectionReader = { completion in completion(.selection(allowed)) }

        let firstSpoken = expectation(description: "Hotkey selection spoken")
        speech.onSpeakSelection = { _ in firstSpoken.fulfill() }
        delegate.toggleSpeakSelection(nil)
        wait(for: [firstSpoken], timeout: 2.0)

        let secondSpoken = expectation(description: "Palette selection spoken")
        speech.onSpeakSelection = { _ in secondSpoken.fulfill() }
        delegate.runPaletteSpeakSelection(sourceApp: nil, selection: .selection(allowed))
        wait(for: [secondSpoken], timeout: 2.0)

        XCTAssertEqual(
            speech.spokenSelections,
            [allowed, allowed],
            "Hotkey and palette Speak Selection must pass the selection itself, so the coordinator's speak(selection:) re-checks its privacy markers"
        )
    }

    func testToggleSpeakSelectionAllowsClipboardFallbackAndCancelsStaleAsyncValidation() {
        final class ValidationProbeState: @unchecked Sendable {
            private let lock = UnfairLock()
            private var invocationCount = 0
            private var offMainFlags: [Bool] = []
            let firstEntered = DispatchSemaphore(value: 0)
            let releaseFirst = DispatchSemaphore(value: 0)
            let firstFinished = DispatchSemaphore(value: 0)

            func recordAndGetInvocation(isOffMain: Bool) -> Int {
                lock.withLock {
                    invocationCount += 1
                    offMainFlags.append(isOffMain)
                    return invocationCount
                }
            }

            var allInvocationsOffMain: Bool {
                lock.withLock { !offMainFlags.isEmpty && offMainFlags.allSatisfy { $0 } }
            }
        }

        let probe = ValidationProbeState()
        let speech = MockSpeechPlaybackController()
        var shownToasts: [(message: String, symbol: String)] = []

        let delegate = AppDelegate()
        delegate.speechController = speech
        delegate.speakSelectionToastPresenter = { message, symbol in
            shownToasts.append((message: message, symbol: symbol))
        }
        delegate.speechAdmissionGate = SpeechSynthesisAdmissionGate(
            isSecureContext: {
                let invocation = probe.recordAndGetInvocation(isOffMain: !Thread.isMainThread)
                if invocation == 1 {
                    probe.firstEntered.signal()
                    _ = probe.releaseFirst.wait(timeout: .now() + 2.0)
                    probe.firstFinished.signal()
                }
                return SpeechSynthesisAdmissionGate.isLiveSecureContext(
                    secureEventInputEnabled: { false },
                    focusedElementSecure: {
                        AXContextChecker.isFocusedElementSecureForSpeechPolicy(
                            axTrusted: true,
                            focusedElementAvailable: true,
                            role: "AXTextArea",
                            subrole: nil
                        )
                    }
                )
            }
        )

        let staleSelection = SelectionReader.Result(
            text: "Stale clipboard fallback",
            bundleID: "com.example.custom",
            isWeakAX: true,
            source: .clipboard,
            via: .clipboardCopy,
            clipboardPrivacyMarkers: [.transient]
        )
        let latestSelection = SelectionReader.Result(
            text: "Latest clipboard fallback",
            bundleID: "com.example.custom",
            isWeakAX: true,
            source: .clipboard,
            via: .clipboardCopy,
            clipboardPrivacyMarkers: [.transient]
        )

        var currentSelection = staleSelection
        delegate.speakSelectionReader = { completion in
            completion(.selection(currentSelection))
        }

        // First trigger enters off-main gate validation and pauses there.
        delegate.toggleSpeakSelection(nil)
        XCTAssertEqual(
            probe.firstEntered.wait(timeout: .now() + 2.0),
            .success,
            "First gate validation should run asynchronously off the main thread"
        )

        // Second trigger advances speechSelectionGeneration while the first validation is still in flight.
        let latestSpoken = expectation(description: "Latest clipboard fallback selection spoken")
        speech.onSpeakSelection = { selection in
            if selection == latestSelection {
                latestSpoken.fulfill()
            }
        }
        currentSelection = latestSelection
        delegate.toggleSpeakSelection(nil)
        wait(for: [latestSpoken], timeout: 2.0)

        // Release the stale validation and drain the main queue so its completion block executes.
        probe.releaseFirst.signal()
        XCTAssertEqual(probe.firstFinished.wait(timeout: .now() + 2.0), .success)

        let mainDrained = expectation(description: "Main queue drained after stale validation")
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.05) {
            DispatchQueue.main.async {
                mainDrained.fulfill()
            }
        }
        wait(for: [mainDrained], timeout: 2.0)

        XCTAssertTrue(
            probe.allInvocationsOffMain,
            "Speech selection gate validation must execute off the main thread"
        )
        XCTAssertEqual(
            speech.spokenSelections,
            [latestSelection],
            "Stale validation result must be discarded while the latest clipboard fallback selection plays"
        )
        XCTAssertTrue(shownToasts.isEmpty)
    }

    func testToggleSpeakSelectionSpeaksClipboardFallbackWhenAccessibilityUntrusted() {
        let speech = MockSpeechPlaybackController()
        var shownToasts: [(message: String, symbol: String)] = []
        let spoken = expectation(description: "Clipboard fallback selection spoken without AX trust")

        let delegate = AppDelegate()
        delegate.speechController = speech
        delegate.speechAdmissionGate = SpeechSynthesisAdmissionGate(
            isSecureEventInputEnabled: { false },
            externalAXFocusStatus: { _ in .accessibilityUntrusted }
        )
        delegate.speakSelectionToastPresenter = { message, symbol in
            shownToasts.append((message: message, symbol: symbol))
        }
        speech.onSpeakSelection = { _ in
            spoken.fulfill()
        }

        let clipboardSelection = SelectionReader.Result(
            text: "Rescued non-AX selection",
            bundleID: "com.example.nonax",
            isWeakAX: true,
            source: .clipboard,
            via: .clipboardCopy,
            clipboardPrivacyMarkers: [.transient]
        )
        delegate.speakSelectionReader = { completion in
            completion(.selection(clipboardSelection))
        }

        delegate.toggleSpeakSelection(nil)
        wait(for: [spoken], timeout: 2.0)

        XCTAssertEqual(speech.spokenSelections, [clipboardSelection])
        XCTAssertTrue(shownToasts.isEmpty, "Clipboard fallback must not trigger a secure-input toast")
    }

    func testToggleSpeakSelectionLiveAXUntrustedShowsAccessibilityToastInsteadOfSecureInput() {
        let speech = MockSpeechPlaybackController()
        var shownToasts: [(message: String, symbol: String)] = []
        let toastShown = expectation(description: "Accessibility untrusted toast shown")

        let delegate = AppDelegate()
        delegate.speechController = speech
        delegate.speechAdmissionGate = SpeechSynthesisAdmissionGate(
            isSecureEventInputEnabled: { false },
            externalAXFocusStatus: { _ in .accessibilityUntrusted }
        )
        delegate.speakSelectionToastPresenter = { message, symbol in
            shownToasts.append((message: message, symbol: symbol))
            toastShown.fulfill()
        }

        let liveSelection = SelectionReader.Result(
            text: "Live AX selection",
            bundleID: "com.example.editor",
            isWeakAX: false,
            source: .live,
            via: .selectedText
        )
        delegate.speakSelectionReader = { completion in
            completion(.selection(liveSelection))
        }

        delegate.toggleSpeakSelection(nil)
        wait(for: [toastShown], timeout: 2.0)

        XCTAssertTrue(speech.spokenSelections.isEmpty)
        XCTAssertEqual(shownToasts.count, 1)
        let loc = LocalizationManager.shared
        XCTAssertEqual(shownToasts.first?.message, loc.s("ai.selection.fail.axUntrusted"))
        XCTAssertNotEqual(shownToasts.first?.message, loc.s("voice.error.synthesisSecureInput"))
        XCTAssertEqual(shownToasts.first?.symbol, "exclamationmark.triangle.fill")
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

    func testUnusableStoredPauseResumeShortcutFailsLoudlyInsteadOfVanishing() throws {
        let saved = HotkeyPreferences.invalidStoredShortcutWithoutDefault
        defer { HotkeyPreferences.invalidStoredShortcutWithoutDefault = saved }
        var reported: [String] = []
        HotkeyPreferences.invalidStoredShortcutWithoutDefault = { reported.append($0) }

        // A modifier-less key is not a usable global hotkey, and Pause/Resume Speech has no default.
        let modifierless = DevTypeShortcut(keyCode: UInt32(kVK_ANSI_P), carbonModifiers: 0)
        UserDefaults.standard.set(
            try JSONEncoder().encode(modifierless),
            forKey: HotkeyPreferences.pauseResumeSpeechKey
        )
        XCTAssertNil(HotkeyPreferences.pauseResumeSpeechShortcut)
        XCTAssertEqual(reported, [HotkeyPreferences.pauseResumeSpeechKey])

        UserDefaults.standard.set(Data("not a shortcut".utf8), forKey: HotkeyPreferences.pauseResumeSpeechKey)
        XCTAssertNil(HotkeyPreferences.pauseResumeSpeechShortcut)
        XCTAssertEqual(reported.count, 2)

        // Deliberately unbound and never-set are not failures.
        HotkeyPreferences.pauseResumeSpeechShortcut = nil
        XCTAssertNil(HotkeyPreferences.pauseResumeSpeechShortcut)
        HotkeyPreferences.resetPauseResumeSpeechShortcut()
        XCTAssertNil(HotkeyPreferences.pauseResumeSpeechShortcut)
        XCTAssertEqual(reported.count, 2)

        // A hotkey with a default keeps recovering to it quietly.
        let savedSpeak = UserDefaults.standard.object(forKey: HotkeyPreferences.speakSelectionKey)
        defer {
            if let savedSpeak {
                UserDefaults.standard.set(savedSpeak, forKey: HotkeyPreferences.speakSelectionKey)
            } else {
                UserDefaults.standard.removeObject(forKey: HotkeyPreferences.speakSelectionKey)
            }
        }
        UserDefaults.standard.set(try JSONEncoder().encode(modifierless), forKey: HotkeyPreferences.speakSelectionKey)
        XCTAssertEqual(HotkeyPreferences.shortcut(for: .speakSelection), .speakSelectionDefault)
        XCTAssertEqual(reported.count, 2)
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
        delegate.setSpeakingStatus(.speaking, onStop: { speech.stop() }, onTogglePause: {
            speech.togglePause()
            delegate.setSpeakingStatus(
                speech.playbackState,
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

    func testToggleSpeakSelectionWhenDisabledSkipsSelectionReaderAndShowsDisabledToast() {
        let speech = MockSpeechPlaybackController()
        var readerCallCount = 0
        var shownToasts: [(message: String, symbol: String)] = []

        let delegate = AppDelegate()
        delegate.speechController = speech
        delegate.speakSelectionReader = { _ in
            readerCallCount += 1
        }
        delegate.speakSelectionToastPresenter = { message, symbol in
            shownToasts.append((message: message, symbol: symbol))
        }

        VoicePreferences.isSpeechSynthesisEnabled = false
        delegate.toggleSpeakSelection(nil)

        XCTAssertEqual(readerCallCount, 0, "Disabled Read Aloud must never invoke speakSelectionReader")
        XCTAssertTrue(speech.spokenTexts.isEmpty)
        XCTAssertEqual(shownToasts.count, 1)
        XCTAssertEqual(
            shownToasts.first?.message,
            LocalizationManager.shared.s(SpeechSynthesisFailure.disabled.localizationKey)
        )
        XCTAssertEqual(shownToasts.first?.symbol, "exclamationmark.triangle.fill")
    }

    func testPaletteSpeakSelectionAndFocusRetryWhenDisabledSkipReaderAndShowDisabledToast() {
        let speech = MockSpeechPlaybackController()
        var readerCallCount = 0
        var shownToasts: [(message: String, symbol: String)] = []
        let sourceApp = NSRunningApplication.current

        let delegate = AppDelegate()
        delegate.speechController = speech
        delegate.frontmostPIDProvider = { sourceApp.processIdentifier }
        delegate.speakSelectionReader = { _ in
            readerCallCount += 1
        }
        delegate.speakSelectionToastPresenter = { message, symbol in
            shownToasts.append((message: message, symbol: symbol))
        }

        VoicePreferences.isSpeechSynthesisEnabled = false

        let selection = SelectionReader.Result(
            text: "Should not be spoken",
            bundleID: "com.example.editor",
            isWeakAX: false,
            source: .live,
            via: .selectedText
        )
        delegate.runPaletteSpeakSelection(sourceApp: nil, selection: .selection(selection))
        delegate.retryPaletteSpeechSelectionAfterFocus(sourceApp: sourceApp)

        XCTAssertEqual(readerCallCount, 0, "Disabled Command Palette Speak Selection must never call speakSelectionReader")
        XCTAssertTrue(speech.spokenTexts.isEmpty)
        XCTAssertEqual(shownToasts.count, 2)
        XCTAssertEqual(
            shownToasts[0].message,
            LocalizationManager.shared.s(SpeechSynthesisFailure.disabled.localizationKey)
        )
        XCTAssertEqual(
            shownToasts[1].message,
            LocalizationManager.shared.s(SpeechSynthesisFailure.disabled.localizationKey)
        )

        // If playback is still active when disabled, palette trigger stops it instead of speaking.
        speech.speak("Residual utterance")
        delegate.runPaletteSpeakSelection(sourceApp: nil, selection: .selection(selection))
        XCTAssertEqual(speech.stopCount, 1)
        XCTAssertFalse(speech.isSpeaking)
    }

    func testStatusMenuSpeakSelectionItemTracksReadAloudEnabledSetting() throws {
        let speech = MockSpeechPlaybackController()
        let delegate = AppDelegate()
        delegate.speechController = speech
        delegate.rebuildMenuForTesting()
        delegate.bindSpeechController()

        let speakItem = try XCTUnwrap(delegate.speakSelectionMenuItem)
        XCTAssertTrue(speakItem.isEnabled)

        VoicePreferences.isSpeechSynthesisEnabled = false
        XCTAssertFalse(speakItem.isEnabled)

        VoicePreferences.isSpeechSynthesisEnabled = true
        XCTAssertTrue(speakItem.isEnabled)
    }

    func testStatusMenuKeepsAutoValidationAndValidatesSpeakSelectionAgainstReadAloud() throws {
        let speech = MockSpeechPlaybackController()
        let delegate = AppDelegate()
        delegate.speechController = speech
        delegate.rebuildMenuForTesting()

        let speakItem = try XCTUnwrap(delegate.speakSelectionMenuItem)
        let menu = try XCTUnwrap(speakItem.menu)
        XCTAssertTrue(
            menu.autoenablesItems,
            "Gating one item must not switch off AppKit validation for every status-menu item"
        )

        speech.isSpeechSynthesisEnabledOverride = false
        XCTAssertFalse(delegate.validateMenuItem(speakItem))
        menu.update()
        XCTAssertFalse(speakItem.isEnabled, "Opening the menu while Read Aloud is off must leave Speak Selection disabled")

        speech.isSpeechSynthesisEnabledOverride = true
        XCTAssertTrue(delegate.validateMenuItem(speakItem))
        menu.update()
        XCTAssertTrue(speakItem.isEnabled)
    }

    func testSnippetEditorListenButtonTracksReadAloudSettingAndRefusesAuditionWhenDisabled() throws {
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
        controller.replacementView.string = "Snippet audition text"
        controller.textDidChange(Notification(name: NSText.didChangeNotification, object: controller.replacementView))
        XCTAssertTrue(listenButton.isEnabled)

        listenButton.performClick(nil)
        XCTAssertTrue(controller.isAuditioningSpeech)
        XCTAssertEqual(speech.spokenTexts.count, 1)

        // Turning Read Aloud off immediately clears auditioning state and disables Listen.
        VoicePreferences.isSpeechSynthesisEnabled = false
        XCTAssertFalse(controller.isAuditioningSpeech)
        XCTAssertFalse(listenButton.isEnabled)
        XCTAssertEqual(listenButton.title, LocalizationManager.shared.s("editor.listen"))

        // Attempting to trigger audition while disabled refuses to start speech.
        controller.toggleAuditionSpeech(nil)
        XCTAssertEqual(speech.spokenTexts.count, 1)
        XCTAssertFalse(controller.isAuditioningSpeech)
        XCTAssertFalse(listenButton.isEnabled)

        // Turning Read Aloud back on with non-empty text re-enables Listen.
        VoicePreferences.isSpeechSynthesisEnabled = true
        XCTAssertTrue(listenButton.isEnabled)
    }

    func testSnippetEditorAuditionPreemptionResetsListenButtonAndDismissalNeverStopsLiveSpeech() async throws {
        let backend = TriggerTestSpeechBackend()
        let coordinator = SpeechSynthesisCoordinator(
            backend: backend,
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { false }),
            audioArbitrator: makeTriggerTestingArbitrator(),
            isEnabledProvider: { true },
            preferredLanguageProvider: { "en-US" }
        )
        let hud = VoiceHUDPanel()
        defer { hud.hide() }

        let speechController = VoiceSpeechController(
            coordinator: coordinator,
            hudProvider: { hud }
        )

        var editor: SnippetEditorController? = SnippetEditorController(
            existing: nil,
            draft: nil,
            groups: [SnippetGroup(name: "General")],
            currentGroupID: nil,
            loc: .shared,
            speechController: speechController,
            persist: { _, _ in .refused(.failed("test")) },
            onDismiss: {}
        )
        _ = editor?.view
        let listenButton = try XCTUnwrap(editor?.listenButton)

        editor?.replacementView.string = "Snippet audition sample"
        if let textView = editor?.replacementView {
            editor?.textDidChange(Notification(name: NSText.didChangeNotification, object: textView))
        }
        listenButton.performClick(nil)
        try await Task.sleep(nanoseconds: 80_000_000)

        XCTAssertEqual(editor?.isAuditioningSpeech, true)
        XCTAssertEqual(listenButton.title, LocalizationManager.shared.s("editor.listen.stop"))

        // Live speech from another surface preempts the snippet audition handle immediately.
        let liveHandle = speechController.startPlayback("Live speech replacing audition")
        await liveHandle.startupTask.value
        try await Task.sleep(nanoseconds: 80_000_000)

        XCTAssertEqual(liveHandle.state, .speaking)
        XCTAssertEqual(
            editor?.isAuditioningSpeech,
            false,
            "Preempting a snippet audition must transition its handle to .preempted immediately"
        )
        XCTAssertEqual(listenButton.title, LocalizationManager.shared.s("editor.listen"))
        XCTAssertTrue(hud.isVisible)
        XCTAssertEqual(hud.accessibilityValue() as? String, "Live speech replacing audition")

        // Stopping or dismissing/deallocating the preempted editor sheet must not stop live speech.
        editor?.stopAuditionSpeechIfNeeded()
        editor = nil
        try await Task.sleep(nanoseconds: 80_000_000)

        XCTAssertEqual(liveHandle.state, .speaking)
        XCTAssertTrue(speechController.isSpeaking)
        XCTAssertTrue(hud.isVisible)
        let coordState = await coordinator.currentState
        XCTAssertTrue(coordState.isActive)

        await speechController.stopForDictationHandoff()
    }

    func testInlineSearchControllerRefreshesLiveSpeechStateAndTearsDownObservers() throws {
        LocalizationManager.shared.language = .en
        CommandPaletteCatalog.invalidateCache()
        CommandUsageStatsStore.shared.resetAll()
        defer {
            CommandPaletteCatalog.invalidateCache()
            CommandUsageStatsStore.shared.resetAll()
        }

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-palette-speech-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = SnippetStore(fileURL: tempDir.appendingPathComponent("snippets.json"))
        let speech = MockSpeechPlaybackController()
        let controller = InlineSearchController(
            store: store,
            loc: .shared,
            mode: .insert,
            context: .selection,
            speechController: speech,
            onPick: { _ in },
            onCancel: {}
        )
        _ = controller.view
        controller.viewDidAppear()

        XCTAssertEqual(speech.observerCount, 1)

        func commandHits() -> [PaletteCommandHit] {
            controller.displayedRowsForTesting.compactMap { row in
                if case .command(let hit) = row { return hit }
                return nil
            }
        }

        // Idle playback hides pause/stop controls.
        XCTAssertFalse(commandHits().contains { $0.command.id == "speech.togglePause" || $0.command.id == "speech.stop" })

        // Active playback promotes pause/stop to the top of empty-query suggestions.
        speech.speak("Live palette refresh test")
        XCTAssertEqual(commandHits().first?.command.id, "speech.togglePause")
        XCTAssertEqual(commandHits().dropFirst().first?.command.id, "speech.stop")

        // Finishing playback while open removes pause/stop automatically.
        speech.simulateFinishedSpeaking()
        XCTAssertFalse(commandHits().contains { $0.command.id == "speech.togglePause" || $0.command.id == "speech.stop" })

        // Searching "speak" while Read Aloud toggles off shows disabled state with localized reason.
        controller.searchField.stringValue = "speak"
        controller.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: controller.searchField))
        XCTAssertNil(commandHits().first { $0.command.id == "speech.speak" }?.disabledReason)

        VoicePreferences.isSpeechSynthesisEnabled = false
        let disabledSpeak = try XCTUnwrap(commandHits().first { $0.command.id == "speech.speak" })
        XCTAssertEqual(disabledSpeak.disabledReason, LocalizationManager.shared.s("palette.speech.disabled"))

        // Tearing down the view unsubscribes from speechController observers.
        controller.viewWillDisappear()
        XCTAssertEqual(speech.observerCount, 0)
    }

    func testPaletteSpeechControlsGuardIdlePlaybackFromRecordingUsage() throws {
        CommandUsageStatsStore.shared.resetAll()
        defer { CommandUsageStatsStore.shared.resetAll() }

        let speech = MockSpeechPlaybackController()
        let delegate = AppDelegate()
        delegate.speechController = speech
        delegate.rebuildMenuForTesting()
        delegate.bindSpeechController()

        let pauseCommand = try XCTUnwrap(
            CommandPaletteCatalog.commands.first { $0.id == "speech.togglePause" }
        )
        let stopCommand = try XCTUnwrap(
            CommandPaletteCatalog.commands.first { $0.id == "speech.stop" }
        )

        // Dispatching while idle in insert or copy mode must not invoke controller or record usage.
        delegate.handlePaletteCommand(pauseCommand, insertText: "", sourceApp: nil, selection: .failure(.noFocusedElement))
        delegate.handlePaletteCommand(stopCommand, insertText: "", sourceApp: nil, selection: .failure(.noFocusedElement))
        delegate.handleCopyPaletteCommand(pauseCommand, insertText: "", sourceApp: nil, selection: .failure(.noFocusedElement))
        delegate.handleCopyPaletteCommand(stopCommand, insertText: "", sourceApp: nil, selection: .failure(.noFocusedElement))

        XCTAssertEqual(speech.togglePauseCount, 0)
        XCTAssertEqual(speech.stopCount, 0)
        XCTAssertEqual(CommandUsageStatsStore.shared.rankBoost(for: "speech.togglePause"), 0)
        XCTAssertEqual(CommandUsageStatsStore.shared.rankBoost(for: "speech.stop"), 0)

        // When playback is active, dispatching controls playback and records usage.
        speech.speak("Active playback for usage guard test")
        delegate.handlePaletteCommand(pauseCommand, insertText: "", sourceApp: nil, selection: .failure(.noFocusedElement))
        XCTAssertEqual(speech.togglePauseCount, 1)
        XCTAssertGreaterThan(CommandUsageStatsStore.shared.rankBoost(for: "speech.togglePause"), 0)

        delegate.handleCopyPaletteCommand(stopCommand, insertText: "", sourceApp: nil, selection: .failure(.noFocusedElement))
        XCTAssertEqual(speech.stopCount, 1)
        XCTAssertGreaterThan(CommandUsageStatsStore.shared.rankBoost(for: "speech.stop"), 0)
    }
}
