import AppKit
import CoreAudio
import ExpanderEngine
import XCTest
@testable import DevTypeAppCore

private final class PreviewStaticOutputInspector: OutputDeviceInspecting, @unchecked Sendable {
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

private struct PreviewNoOpCuePlayer: VoiceSoundCuePlaying {
    func play(_ cue: VoiceSoundCue) async {
        _ = cue
    }
}

private func makePreviewTestingArbitrator() -> VoiceAudioArbitrator {
    VoiceAudioArbitrator(
        outputInspector: PreviewStaticOutputInspector(),
        readInputRoute: {
            AudioDeviceRoute(deviceID: 11, transportType: kAudioDeviceTransportTypeBuiltIn)
        },
        soundPlayer: PreviewNoOpCuePlayer(),
        startCueSettlingNanoseconds: 0
    )
}

private final class PreviewTestSpeechBackend: SpeechSynthesizingBackend, @unchecked Sendable {
    private let lock = UnfairLock()
    private var speakCountStorage = 0
    private var stopCountStorage = 0
    var speakCount: Int { lock.withLock { speakCountStorage } }
    var stopCount: Int { lock.withLock { stopCountStorage } }
    func setEventHandler(_ handler: (@Sendable (SessionGeneration, UInt64, SpeechSynthesisDelegateEvent) -> Void)?) {}
    func availableVoices() -> [SynthesisVoiceCandidate] {
        [
            SynthesisVoiceCandidate(identifier: "com.apple.voice.compact.en-US.Samantha", name: "Samantha", language: "en-US")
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
    func stopImmediately() -> Bool {
        lock.withLock { stopCountStorage += 1 }
        return true
    }
}

private final class MockSpeechSynthesizer: SpeechSynthesizing {
    var voices: [SpeechVoiceDescriptor]
    private(set) var isSpeaking: Bool = false
    var onSpeakingStateChanged: ((Bool) -> Void)?
    var onLifecycleStateChanged: ((SpeechUtteranceLifecycleState) -> Void)?

    private(set) var spokenUtterances: [(text: String, configuration: SpeechOutputConfiguration)] = []
    private(set) var stopCallCount = 0

    init(voices: [SpeechVoiceDescriptor] = [
        SpeechVoiceDescriptor(identifier: "com.apple.voice.en-US.Samantha", name: "Samantha", language: "en-US"),
        SpeechVoiceDescriptor(identifier: "com.apple.voice.ja-JP.Kyoko", name: "Kyoko", language: "ja-JP")
    ]) {
        self.voices = voices
    }

    func availableVoices() -> [SpeechVoiceDescriptor] {
        voices
    }

    @discardableResult
    func speak(_ text: String, configuration: SpeechOutputConfiguration) -> Bool {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        spokenUtterances.append((text: text, configuration: configuration))
        isSpeaking = true
        onSpeakingStateChanged?(true)
        onLifecycleStateChanged?(.speaking)
        return true
    }

    func stop() {
        stopCallCount += 1
        let wasSpeaking = isSpeaking
        isSpeaking = false
        if wasSpeaking {
            onSpeakingStateChanged?(false)
            onLifecycleStateChanged?(.finished)
        }
    }

    func simulateFinish() {
        guard isSpeaking else { return }
        isSpeaking = false
        onSpeakingStateChanged?(false)
        onLifecycleStateChanged?(.finished)
    }

    func simulateLifecycleState(_ state: SpeechUtteranceLifecycleState) {
        isSpeaking = state.isActive
        onSpeakingStateChanged?(state.isActive)
        onLifecycleStateChanged?(state)
    }
}

@MainActor
final class VoiceSpeechOutputPreferencesTests: XCTestCase {
    private var savedLanguage: Any?

    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
        savedLanguage = LanguageDefaultsFixture.current()
        LocalizationManager.shared.language = .en
        VoicePreferences.resetAllForTesting()
    }

    override func tearDown() {
        VoicePreferences.resetAllForTesting()
        LanguageDefaultsFixture.restore(savedLanguage)
        super.tearDown()
    }

    func testVoicePopupDisplaysMissingSyncedVoiceAndFallsBackToSystemDefaultOnPreview() {
        VoicePreferences.speechVoiceIdentifier = "com.apple.voice.removed.Ghost"
        let mock = MockSpeechSynthesizer()
        let controller = VoicePreferencesViewController(speechSynthesizer: mock)
        _ = controller.view
        controller.reload()

        XCTAssertEqual(
            controller.voiceSpeechVoicePopup.selectedItem?.representedObject as? UnavailableSpeechVoiceMarker,
            UnavailableSpeechVoiceMarker(identifier: "com.apple.voice.removed.Ghost")
        )
        XCTAssertFalse(controller.voiceSpeechUnavailableContainer.isHidden)
        XCTAssertTrue(controller.voiceSpeechLocalOverrideContainer.isHidden)

        controller.voiceSpeechPreviewButtonTapped()

        XCTAssertEqual(mock.spokenUtterances.count, 1)
        XCTAssertNil(mock.spokenUtterances[0].configuration.voiceIdentifier)
        XCTAssertTrue(mock.isSpeaking)
    }

    func testReloadKeepsTheStoredVoiceWhileTheVoiceListIsTransientlyEmpty() {
        let samantha = SpeechVoiceDescriptor(
            identifier: "com.apple.voice.compact.en-US.Samantha",
            name: "Samantha",
            language: "en-US"
        )
        let kyoko = SpeechVoiceDescriptor(
            identifier: "com.apple.voice.compact.ja-JP.Kyoko",
            name: "Kyoko",
            language: "ja-JP"
        )
        VoicePreferences.speechVoiceIdentifier = samantha.identifier
        // AVSpeechSynthesisVoice.speechVoices() can come back empty while voice assets load.
        let mock = MockSpeechSynthesizer(voices: [])
        let controller = VoicePreferencesViewController(speechSynthesizer: mock)
        _ = controller.view
        controller.reload()

        XCTAssertEqual(controller.voiceSpeechVoicePopup.indexOfSelectedItem, 0)
        XCTAssertEqual(
            VoicePreferences.speechVoiceIdentifier,
            samantha.identifier,
            "Opening Preferences while the voice list is empty must not erase the chosen voice"
        )

        mock.voices = [samantha, kyoko]
        controller.reload()
        XCTAssertEqual(
            controller.voiceSpeechVoicePopup.selectedItem?.representedObject as? String,
            samantha.identifier
        )
    }

    func testVoiceSelectionAndSlidersPersistClampedValuesAndUpdateReadouts() {
        let mock = MockSpeechSynthesizer()
        let controller = VoicePreferencesViewController(speechSynthesizer: mock)
        _ = controller.view
        controller.reload()

        controller.voiceSpeechVoicePopup.selectItem(at: 2)
        controller.voiceSpeechVoicePopupChanged(controller.voiceSpeechVoicePopup)
        XCTAssertEqual(VoicePreferences.speechVoiceIdentifier, "com.apple.voice.ja-JP.Kyoko")

        controller.voiceSpeechRateSlider.doubleValue = 0.75
        controller.voiceSpeechRateSliderChanged(controller.voiceSpeechRateSlider)
        XCTAssertEqual(VoicePreferences.speechRate, 0.75, accuracy: 0.001)
        XCTAssertEqual(controller.voiceSpeechRateValueLabel.stringValue, "1.50x")
        XCTAssertEqual(controller.voiceSpeechRateSlider.accessibilityValueDescription(), "1.50x")
        XCTAssertEqual(controller.voiceSpeechRatePresetsControl.selectedSegment, 3)

        controller.voiceSpeechPitchSlider.doubleValue = 1.5
        controller.voiceSpeechPitchSliderChanged(controller.voiceSpeechPitchSlider)
        XCTAssertEqual(VoicePreferences.speechPitch, 1.5, accuracy: 0.001)
        XCTAssertEqual(controller.voiceSpeechPitchValueLabel.stringValue, "1.50x")
        XCTAssertEqual(controller.voiceSpeechPitchSlider.accessibilityValueDescription(), "1.50x")

        controller.voiceSpeechVolumeSlider.doubleValue = 0.4
        controller.voiceSpeechVolumeSliderChanged(controller.voiceSpeechVolumeSlider)
        XCTAssertEqual(VoicePreferences.speechVolume, 0.4, accuracy: 0.001)
        XCTAssertEqual(controller.voiceSpeechVolumeValueLabel.stringValue, "40%")
        XCTAssertEqual(controller.voiceSpeechVolumeSlider.accessibilityValueDescription(), "40%")

        // Reopening Preferences restores the persisted selections.
        let reopened = VoicePreferencesViewController(speechSynthesizer: mock)
        _ = reopened.view
        reopened.reload()
        XCTAssertEqual(reopened.voiceSpeechVoicePopup.indexOfSelectedItem, 2)
        XCTAssertEqual(reopened.voiceSpeechRateSlider.doubleValue, 0.75, accuracy: 0.001)
        XCTAssertEqual(reopened.voiceSpeechRateSlider.accessibilityValueDescription(), "1.50x")
        XCTAssertEqual(reopened.voiceSpeechPitchSlider.doubleValue, 1.5, accuracy: 0.001)
        XCTAssertEqual(reopened.voiceSpeechPitchSlider.accessibilityValueDescription(), "1.50x")
        XCTAssertEqual(reopened.voiceSpeechVolumeSlider.doubleValue, 0.4, accuracy: 0.001)
        XCTAssertEqual(reopened.voiceSpeechVolumeSlider.accessibilityValueDescription(), "40%")
    }

    func testPreviewButtonTogglesPlayStopAndResetsOnCompletion() throws {
        let mock = MockSpeechSynthesizer()
        let controller = VoicePreferencesViewController(speechSynthesizer: mock)
        _ = controller.view
        controller.reload()

        let previewButton = try XCTUnwrap(controller.voiceSpeechPreviewButton)
        let loc = LocalizationManager.shared

        XCTAssertEqual(previewButton.title, loc.s("prefs.voice.speech.preview"))

        controller.voiceSpeechPreviewButtonTapped()
        XCTAssertTrue(mock.isSpeaking)
        XCTAssertEqual(previewButton.title, loc.s("prefs.voice.speech.stopPreview"))
        XCTAssertEqual(mock.spokenUtterances.last?.text, loc.s("prefs.voice.speech.samplePhrase"))
        XCTAssertFalse(
            controller.blocksLocalizationReplacement,
            "Active speech preview must not block live localization replacement."
        )

        // Clicking again stops playback immediately.
        controller.voiceSpeechPreviewButtonTapped()
        XCTAssertFalse(mock.isSpeaking)
        XCTAssertEqual(previewButton.title, loc.s("prefs.voice.speech.preview"))

        // Starting again and letting playback finish naturally resets the button title.
        controller.voiceSpeechPreviewButtonTapped()
        XCTAssertEqual(previewButton.title, loc.s("prefs.voice.speech.stopPreview"))
        mock.simulateFinish()
        XCTAssertEqual(previewButton.title, loc.s("prefs.voice.speech.preview"))
    }

    func testResetToDefaultsStopsPreviewAndRestoresFactoryCadence() throws {
        VoicePreferences.speechVoiceIdentifier = "com.apple.voice.en-US.Samantha"
        VoicePreferences.speechRate = 0.85
        VoicePreferences.speechPitch = 1.6
        VoicePreferences.speechVolume = 0.25

        let mock = MockSpeechSynthesizer()
        let controller = VoicePreferencesViewController(speechSynthesizer: mock)
        _ = controller.view
        controller.reload()

        controller.voiceSpeechPreviewButtonTapped()
        XCTAssertTrue(mock.isSpeaking)

        controller.voiceSpeechResetButtonTapped()

        XCTAssertFalse(mock.isSpeaking)
        XCTAssertNil(VoicePreferences.speechVoiceIdentifier)
        XCTAssertEqual(VoicePreferences.speechRate, VoicePreferences.defaultSpeechRate, accuracy: 0.001)
        XCTAssertEqual(VoicePreferences.speechPitch, VoicePreferences.defaultSpeechPitch, accuracy: 0.001)
        XCTAssertEqual(VoicePreferences.speechVolume, VoicePreferences.defaultSpeechVolume, accuracy: 0.001)
        XCTAssertEqual(controller.voiceSpeechVoicePopup.indexOfSelectedItem, 0)
        XCTAssertEqual(
            try XCTUnwrap(controller.voiceSpeechPreviewButton).title,
            LocalizationManager.shared.s("prefs.voice.speech.preview")
        )
    }

    func testRetireLiveOperationsAndDeinitStopActiveSpeechPreview() {
        let mock = MockSpeechSynthesizer()
        var controller: VoicePreferencesViewController? = VoicePreferencesViewController(
            speechSynthesizer: mock
        )
        _ = controller?.view
        controller?.reload()

        controller?.voiceSpeechPreviewButtonTapped()
        XCTAssertTrue(mock.isSpeaking)

        controller?.retireLiveOperations()
        XCTAssertFalse(mock.isSpeaking)
        XCTAssertEqual(
            controller?.voiceSpeechPreviewButton?.title,
            LocalizationManager.shared.s("prefs.voice.speech.preview")
        )

        controller?.voiceSpeechPreviewButtonTapped()
        XCTAssertTrue(mock.isSpeaking)
        let stopCountBeforeDeinit = mock.stopCallCount

        controller = nil
        XCTAssertFalse(mock.isSpeaking)
        XCTAssertGreaterThan(mock.stopCallCount, stopCountBeforeDeinit)
    }

    func testSwitchingAwayFromVoiceTabAndLocalizationReplacementStopSpeechPreview() throws {
        let mock = MockSpeechSynthesizer()
        let host = PreferencesViewController(hotkeyManager: nil, speechSynthesizer: mock)
        _ = host.view
        host.select(.voice)

        let voice = try XCTUnwrap(host.children.compactMap { $0 as? VoicePreferencesViewController }.first)
        voice.voiceSpeechPreviewButtonTapped()
        XCTAssertTrue(mock.isSpeaking)

        host.select(.general)
        XCTAssertFalse(mock.isSpeaking)

        host.select(.voice)
        voice.voiceSpeechPreviewButtonTapped()
        XCTAssertTrue(mock.isSpeaking)
        XCTAssertFalse(host.blocksLocalizationReplacement)

        host.prepareForLocalizationReplacement()
        XCTAssertFalse(mock.isSpeaking)
    }

    func testPreferencesWindowControllerStopSpeechPreviewDoesNotLoadUnopenedWindow() {
        let mock = MockSpeechSynthesizer()
        var preferencesBuilt = 0
        let windowController = PreferencesWindowController(speechSynthesizerFactory: {
            preferencesBuilt += 1
            return mock
        })

        windowController.stopSpeechPreview()

        // isWindowLoaded is already true for a nibless NSWindowController before any window
        // exists, so it cannot detect a load; building the Preferences pane is what loading
        // the window would do, and that is what the factory sees.
        XCTAssertEqual(
            preferencesBuilt,
            0,
            "Stopping speech preview must not load an unopened Preferences window."
        )
        XCTAssertNil(windowController.visibleWindow)
        XCTAssertEqual(mock.stopCallCount, 0)
    }

    func testPreferencesWindowControllerStopSpeechPreviewStopsActivePreviewAndResetsButton() throws {
        let mock = MockSpeechSynthesizer()
        let windowController = PreferencesWindowController(speechSynthesizerFactory: { mock })
        defer { windowController.window?.close() }

        windowController.show(tab: .voice, hotkeyManager: nil)

        let host = try XCTUnwrap(windowController.window?.contentViewController as? PreferencesViewController)
        let voice = try XCTUnwrap(host.children.compactMap { $0 as? VoicePreferencesViewController }.first)
        let previewButton = try XCTUnwrap(voice.voiceSpeechPreviewButton)
        let loc = LocalizationManager.shared

        voice.voiceSpeechPreviewButtonTapped()
        XCTAssertTrue(mock.isSpeaking)
        XCTAssertEqual(previewButton.title, loc.s("prefs.voice.speech.stopPreview"))

        let stopCountBefore = mock.stopCallCount
        windowController.stopSpeechPreview()

        XCTAssertFalse(mock.isSpeaking)
        XCTAssertGreaterThan(mock.stopCallCount, stopCountBefore)
        XCTAssertEqual(previewButton.title, loc.s("prefs.voice.speech.preview"))
    }

    func testSpeechOutputControlsHaveExplicitAccessibilityLabels() throws {
        let mock = MockSpeechSynthesizer()
        let controller = VoicePreferencesViewController(speechSynthesizer: mock)
        _ = controller.view
        controller.reload()

        XCTAssertEqual(
            controller.voiceSpeechEnabledSwitch.accessibilityLabel(),
            LocalizationManager.shared.s("prefs.voice.speech.enable")
        )
        XCTAssertEqual(
            controller.voiceSpeechVoicePopup.accessibilityLabel(),
            LocalizationManager.shared.s("prefs.voice.speech.voice")
        )
        XCTAssertEqual(
            controller.voiceSpeechScopeControl.accessibilityLabel(),
            LocalizationManager.shared.s("prefs.voice.speech.scope")
        )
        XCTAssertEqual(
            controller.voiceSpeechAutoDetectLanguageSwitch.accessibilityLabel(),
            LocalizationManager.shared.s("prefs.voice.speech.autoDetectLanguage")
        )
        XCTAssertEqual(
            controller.voiceSpeechRatePresetsControl.accessibilityLabel(),
            LocalizationManager.shared.s("prefs.voice.speech.ratePresets")
        )
        XCTAssertEqual(
            controller.voiceSpeechRateSlider.accessibilityLabel(),
            LocalizationManager.shared.s("prefs.voice.speech.rate")
        )
        XCTAssertEqual(controller.voiceSpeechRateSlider.accessibilityValueDescription(), "1.00x")
        XCTAssertEqual(
            controller.voiceSpeechPitchSlider.accessibilityLabel(),
            LocalizationManager.shared.s("prefs.voice.speech.pitch")
        )
        XCTAssertEqual(controller.voiceSpeechPitchSlider.accessibilityValueDescription(), "1.00x")
        XCTAssertEqual(
            controller.voiceSpeechVolumeSlider.accessibilityLabel(),
            LocalizationManager.shared.s("prefs.voice.speech.volume")
        )
        XCTAssertEqual(controller.voiceSpeechVolumeSlider.accessibilityValueDescription(), "100%")
        XCTAssertEqual(
            try XCTUnwrap(controller.voiceSpeechPreviewButton).accessibilityLabel(),
            LocalizationManager.shared.s("prefs.voice.speech.preview")
        )
        XCTAssertEqual(
            try XCTUnwrap(controller.voiceSpeechResetButton).accessibilityLabel(),
            LocalizationManager.shared.s("prefs.voice.speech.reset")
        )
    }

    func testSpeechSliderAccessibilityValueDescriptionsTrackPresetsSlidersAndReset() {
        let mock = MockSpeechSynthesizer()
        let controller = VoicePreferencesViewController(speechSynthesizer: mock)
        _ = controller.view
        controller.reload()

        controller.voiceSpeechRatePresetsControl.selectedSegment = 2
        controller.voiceSpeechRatePresetChanged(controller.voiceSpeechRatePresetsControl)
        XCTAssertEqual(controller.voiceSpeechRateSlider.accessibilityValueDescription(), "1.25x")

        controller.voiceSpeechRateSlider.doubleValue = Double(SpeechRatePreset.rawRate(forMultiplier: 1.35))
        controller.voiceSpeechRateSliderChanged(controller.voiceSpeechRateSlider)
        XCTAssertEqual(controller.voiceSpeechRateSlider.accessibilityValueDescription(), "1.35x")

        controller.voiceSpeechPitchSlider.doubleValue = 1.25
        controller.voiceSpeechPitchSliderChanged(controller.voiceSpeechPitchSlider)
        XCTAssertEqual(controller.voiceSpeechPitchSlider.accessibilityValueDescription(), "1.25x")

        controller.voiceSpeechVolumeSlider.doubleValue = 0.65
        controller.voiceSpeechVolumeSliderChanged(controller.voiceSpeechVolumeSlider)
        XCTAssertEqual(controller.voiceSpeechVolumeSlider.accessibilityValueDescription(), "65%")

        controller.voiceSpeechResetButtonTapped()
        XCTAssertEqual(controller.voiceSpeechRateSlider.accessibilityValueDescription(), "1.00x")
        XCTAssertEqual(controller.voiceSpeechPitchSlider.accessibilityValueDescription(), "1.00x")
        XCTAssertEqual(controller.voiceSpeechVolumeSlider.accessibilityValueDescription(), "100%")
    }

    func testIdleSpeechPreferenceEditsPersistWithoutStartingPreview() async throws {
        let mock = MockSpeechSynthesizer()
        let controller = VoicePreferencesViewController(
            speechSynthesizer: mock,
            speechPreviewDebounceDelay: 0.02
        )
        _ = controller.view
        controller.reload()

        controller.voiceSpeechVoicePopup.selectItem(at: 2)
        controller.voiceSpeechVoicePopupChanged(controller.voiceSpeechVoicePopup)

        controller.voiceSpeechRatePresetsControl.selectedSegment = 2
        controller.voiceSpeechRatePresetChanged(controller.voiceSpeechRatePresetsControl)

        controller.voiceSpeechRateSlider.doubleValue = 0.75
        controller.voiceSpeechRateSliderChanged(controller.voiceSpeechRateSlider)

        controller.voiceSpeechPitchSlider.doubleValue = 1.35
        controller.voiceSpeechPitchSliderChanged(controller.voiceSpeechPitchSlider)

        controller.voiceSpeechVolumeSlider.doubleValue = 0.5
        controller.voiceSpeechVolumeSliderChanged(controller.voiceSpeechVolumeSlider)

        try await Task.sleep(nanoseconds: 80_000_000)

        XCTAssertTrue(mock.spokenUtterances.isEmpty)
        XCTAssertFalse(mock.isSpeaking)
        XCTAssertEqual(VoicePreferences.speechVoiceIdentifier, "com.apple.voice.ja-JP.Kyoko")
        XCTAssertEqual(VoicePreferences.speechRate, 0.75, accuracy: 0.001)
        XCTAssertEqual(VoicePreferences.speechPitch, 1.35, accuracy: 0.001)
        XCTAssertEqual(VoicePreferences.speechVolume, 0.5, accuracy: 0.001)
    }

    func testVoicePopupAndRatePresetImmediatelyRestartActivePreview() throws {
        let mock = MockSpeechSynthesizer()
        let controller = VoicePreferencesViewController(
            speechSynthesizer: mock,
            speechPreviewDebounceDelay: 0.05
        )
        _ = controller.view
        controller.reload()

        controller.voiceSpeechPreviewButtonTapped()
        XCTAssertEqual(mock.spokenUtterances.count, 1)
        XCTAssertNil(mock.spokenUtterances.last?.configuration.voiceIdentifier)

        // Switching to an explicit voice restarts immediately with that voice.
        controller.voiceSpeechVoicePopup.selectItem(at: 2)
        controller.voiceSpeechVoicePopupChanged(controller.voiceSpeechVoicePopup)
        XCTAssertEqual(mock.spokenUtterances.count, 2)
        XCTAssertEqual(
            mock.spokenUtterances.last?.configuration.voiceIdentifier,
            "com.apple.voice.ja-JP.Kyoko"
        )

        // Selecting a disallowed voice resets to System Default and restarts with nil.
        controller.voiceSpeechVoicePopup.addItem(withTitle: "CloudVoice")
        controller.voiceSpeechVoicePopup.lastItem?.representedObject = "com.thirdparty.CloudVoice"
        controller.voiceSpeechVoicePopup.selectItem(at: controller.voiceSpeechVoicePopup.numberOfItems - 1)
        controller.voiceSpeechVoicePopupChanged(controller.voiceSpeechVoicePopup)
        XCTAssertEqual(controller.voiceSpeechVoicePopup.indexOfSelectedItem, 0)
        XCTAssertNil(VoicePreferences.speechVoiceIdentifier)
        XCTAssertEqual(mock.spokenUtterances.count, 3)
        XCTAssertNil(mock.spokenUtterances.last?.configuration.voiceIdentifier)

        // Selecting a rate preset restarts immediately with the preset rate.
        controller.voiceSpeechRatePresetsControl.selectedSegment = 2
        controller.voiceSpeechRatePresetChanged(controller.voiceSpeechRatePresetsControl)
        XCTAssertEqual(mock.spokenUtterances.count, 4)
        XCTAssertEqual(
            try XCTUnwrap(mock.spokenUtterances.last).configuration.rate,
            SpeechRatePreset.fast.rawRate,
            accuracy: 0.001
        )
    }

    func testSliderChangesDebounceAndRestartActivePreviewWithLatestValues() async throws {
        let mock = MockSpeechSynthesizer()
        let controller = VoicePreferencesViewController(
            speechSynthesizer: mock,
            speechPreviewDebounceDelay: 0.03
        )
        _ = controller.view
        controller.reload()

        controller.voiceSpeechPreviewButtonTapped()
        XCTAssertEqual(mock.spokenUtterances.count, 1)

        controller.voiceSpeechRateSlider.doubleValue = 0.625
        controller.voiceSpeechRateSliderChanged(controller.voiceSpeechRateSlider)
        controller.voiceSpeechRateSlider.doubleValue = 0.75
        controller.voiceSpeechRateSliderChanged(controller.voiceSpeechRateSlider)
        controller.voiceSpeechPitchSlider.doubleValue = 1.4
        controller.voiceSpeechPitchSliderChanged(controller.voiceSpeechPitchSlider)
        controller.voiceSpeechVolumeSlider.doubleValue = 0.55
        controller.voiceSpeechVolumeSliderChanged(controller.voiceSpeechVolumeSlider)

        // Rapid slider drags are coalesced until the debounce interval elapses.
        XCTAssertEqual(mock.spokenUtterances.count, 1)

        try await Task.sleep(nanoseconds: 100_000_000)

        XCTAssertEqual(mock.spokenUtterances.count, 2)
        let restarted = try XCTUnwrap(mock.spokenUtterances.last)
        XCTAssertEqual(restarted.configuration.rate, 0.75, accuracy: 0.001)
        XCTAssertEqual(restarted.configuration.pitch, 1.4, accuracy: 0.001)
        XCTAssertEqual(restarted.configuration.volume, 0.55, accuracy: 0.001)
    }

    func testPendingSliderPreviewRestartCancelsOnStopDisableResetRetireFinishAndDeinit() async throws {
        let mock = MockSpeechSynthesizer()
        var controller: VoicePreferencesViewController? = VoicePreferencesViewController(
            speechSynthesizer: mock,
            speechPreviewDebounceDelay: 0.03
        )
        _ = controller?.view
        controller?.reload()

        // 1. Stop cancels a queued slider restart.
        controller?.voiceSpeechPreviewButtonTapped()
        XCTAssertEqual(mock.spokenUtterances.count, 1)
        controller?.voiceSpeechRateSlider.doubleValue = 0.75
        if let slider = controller?.voiceSpeechRateSlider {
            controller?.voiceSpeechRateSliderChanged(slider)
        }
        controller?.stopSpeechPreview()
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(mock.spokenUtterances.count, 1)
        XCTAssertFalse(mock.isSpeaking)

        // 2. Disabling Read Aloud cancels a queued slider restart.
        controller?.voiceSpeechPreviewButtonTapped()
        XCTAssertEqual(mock.spokenUtterances.count, 2)
        controller?.voiceSpeechPitchSlider.doubleValue = 1.4
        if let slider = controller?.voiceSpeechPitchSlider {
            controller?.voiceSpeechPitchSliderChanged(slider)
        }
        controller?.voiceSpeechEnabledSwitch.state = .off
        if let toggle = controller?.voiceSpeechEnabledSwitch {
            controller?.voiceSpeechEnabledSwitchChanged(toggle)
        }
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(mock.spokenUtterances.count, 2)
        XCTAssertFalse(mock.isSpeaking)

        // Re-enable Read Aloud for remaining scenarios.
        controller?.voiceSpeechEnabledSwitch.state = .on
        if let toggle = controller?.voiceSpeechEnabledSwitch {
            controller?.voiceSpeechEnabledSwitchChanged(toggle)
        }

        // 3. Reset cancels a queued slider restart.
        controller?.voiceSpeechPreviewButtonTapped()
        XCTAssertEqual(mock.spokenUtterances.count, 3)
        controller?.voiceSpeechVolumeSlider.doubleValue = 0.4
        if let slider = controller?.voiceSpeechVolumeSlider {
            controller?.voiceSpeechVolumeSliderChanged(slider)
        }
        controller?.voiceSpeechResetButtonTapped()
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(mock.spokenUtterances.count, 3)
        XCTAssertFalse(mock.isSpeaking)

        // 4. Retiring live operations (tab switch / window close) cancels a queued slider restart.
        controller?.voiceSpeechPreviewButtonTapped()
        XCTAssertEqual(mock.spokenUtterances.count, 4)
        controller?.voiceSpeechRateSlider.doubleValue = 0.625
        if let slider = controller?.voiceSpeechRateSlider {
            controller?.voiceSpeechRateSliderChanged(slider)
        }
        controller?.retireLiveOperations()
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(mock.spokenUtterances.count, 4)
        XCTAssertFalse(mock.isSpeaking)

        // 5. Natural playback completion before the debounce ends skips the restart.
        controller?.voiceSpeechPreviewButtonTapped()
        XCTAssertEqual(mock.spokenUtterances.count, 5)
        controller?.voiceSpeechPitchSlider.doubleValue = 1.25
        if let slider = controller?.voiceSpeechPitchSlider {
            controller?.voiceSpeechPitchSliderChanged(slider)
        }
        mock.simulateFinish()
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(mock.spokenUtterances.count, 5)
        XCTAssertFalse(mock.isSpeaking)

        // 6. Deinit cancels a queued slider restart.
        controller?.voiceSpeechPreviewButtonTapped()
        XCTAssertEqual(mock.spokenUtterances.count, 6)
        controller?.voiceSpeechVolumeSlider.doubleValue = 0.6
        if let slider = controller?.voiceSpeechVolumeSlider {
            controller?.voiceSpeechVolumeSliderChanged(slider)
        }
        controller = nil
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(mock.spokenUtterances.count, 6)
        XCTAssertFalse(mock.isSpeaking)
    }

    func testRatePresetSegmentsSyncWithSliderAndCustomDragClearsPresetSelection() {
        let mock = MockSpeechSynthesizer()
        let controller = VoicePreferencesViewController(speechSynthesizer: mock)
        _ = controller.view
        controller.reload()

        // Default 0.5 raw rate anchors at 1.00x (segment 1) with midpoint tick marks.
        XCTAssertEqual(controller.voiceSpeechRatePresetsControl.selectedSegment, 1)
        XCTAssertEqual(controller.voiceSpeechRateValueLabel.stringValue, "1.00x")
        XCTAssertEqual(controller.voiceSpeechRateSlider.numberOfTickMarks, 5)
        XCTAssertFalse(controller.voiceSpeechRateSlider.allowsTickMarkValuesOnly)

        let expectedBySegment: [(Int, SpeechRatePreset, String)] = [
            (0, .slow, "0.75x"),
            (1, .normal, "1.00x"),
            (2, .fast, "1.25x"),
            (3, .faster, "1.50x")
        ]
        for (segment, preset, expectedReadout) in expectedBySegment {
            controller.voiceSpeechRatePresetsControl.selectedSegment = segment
            controller.voiceSpeechRatePresetChanged(controller.voiceSpeechRatePresetsControl)

            XCTAssertEqual(VoicePreferences.speechRate, preset.rawRate, accuracy: 0.001)
            XCTAssertEqual(controller.voiceSpeechRateSlider.doubleValue, Double(preset.rawRate), accuracy: 0.001)
            XCTAssertEqual(controller.voiceSpeechRateValueLabel.stringValue, expectedReadout)
            XCTAssertEqual(controller.voiceSpeechRatePresetsControl.selectedSegment, segment)
        }

        // Dragging to a non-preset value formats in %.2fx and clears the preset segment.
        let customRaw = SpeechRatePreset.rawRate(forMultiplier: 1.35)
        controller.voiceSpeechRateSlider.doubleValue = Double(customRaw)
        controller.voiceSpeechRateSliderChanged(controller.voiceSpeechRateSlider)

        XCTAssertEqual(VoicePreferences.speechRate, customRaw, accuracy: 0.001)
        XCTAssertEqual(controller.voiceSpeechRateValueLabel.stringValue, "1.35x")
        XCTAssertEqual(controller.voiceSpeechRatePresetsControl.selectedSegment, -1)
    }

    func testReadAloudHeaderSwitchCollapsesControlsStopsPreviewAndRestoresSavedState() throws {
        VoicePreferences.speechVoiceIdentifier = "com.apple.voice.ja-JP.Kyoko"
        VoicePreferences.speechRate = SpeechRatePreset.fast.rawRate
        VoicePreferences.speechPitch = 1.2
        VoicePreferences.speechVolume = 0.6

        let mock = MockSpeechSynthesizer()
        let controller = VoicePreferencesViewController(speechSynthesizer: mock)
        _ = controller.view
        controller.reload()

        let loc = LocalizationManager.shared
        let statusPill = try XCTUnwrap(controller.voiceSpeechStatusPill)

        XCTAssertEqual(controller.voiceSpeechEnabledSwitch.state, .on)
        XCTAssertEqual(statusPill.accessibilityValue() as? String, loc.s("prefs.voice.speech.status.enabled"))
        XCTAssertFalse(controller.speechControlsContainer.isHidden)
        XCTAssertTrue(controller.speechDisabledNoticeLabel.isHidden)

        // Start a preview, then disable Read Aloud from the header switch.
        controller.voiceSpeechPreviewButtonTapped()
        XCTAssertTrue(mock.isSpeaking)

        controller.voiceSpeechEnabledSwitch.state = .off
        controller.voiceSpeechEnabledSwitchChanged(controller.voiceSpeechEnabledSwitch)

        XCTAssertFalse(mock.isSpeaking)
        XCTAssertFalse(VoicePreferences.isSpeechSynthesisEnabled)
        XCTAssertFalse(UserDefaults.standard.bool(forKey: VoicePreferences.ttsEnabledKey))
        XCTAssertTrue(controller.speechControlsContainer.isHidden)
        XCTAssertFalse(controller.speechDisabledNoticeLabel.isHidden)
        XCTAssertEqual(statusPill.accessibilityValue() as? String, loc.s("prefs.voice.speech.status.disabled"))

        // Re-enabling persists true, expands controls, and preserves previously saved settings.
        controller.voiceSpeechEnabledSwitch.state = .on
        controller.voiceSpeechEnabledSwitchChanged(controller.voiceSpeechEnabledSwitch)

        XCTAssertTrue(VoicePreferences.isSpeechSynthesisEnabled)
        XCTAssertTrue(UserDefaults.standard.bool(forKey: VoicePreferences.ttsEnabledKey))
        XCTAssertFalse(controller.speechControlsContainer.isHidden)
        XCTAssertTrue(controller.speechDisabledNoticeLabel.isHidden)
        XCTAssertEqual(statusPill.accessibilityValue() as? String, loc.s("prefs.voice.speech.status.enabled"))
        XCTAssertEqual(controller.voiceSpeechVoicePopup.indexOfSelectedItem, 2)
        XCTAssertEqual(controller.voiceSpeechRateValueLabel.stringValue, "1.25x")
        XCTAssertEqual(controller.voiceSpeechRatePresetsControl.selectedSegment, 2)
    }

    func testSpeechOutputLocalizationKeysExistAcrossEnglishJapaneseAndKorean() {
        let expectedKeys = [
            "prefs.tab.voice.subtitle",
            "prefs.voice.speech.card",
            "prefs.voice.speech.enable",
            "prefs.voice.speech.status.enabled",
            "prefs.voice.speech.status.disabled",
            "prefs.voice.speech.disabledNotice",
            "prefs.voice.speech.hint",
            "prefs.voice.speech.voice",
            "prefs.voice.speech.voice.systemDefault",
            "prefs.voice.speech.voice.unavailableItem",
            "prefs.voice.speech.scope",
            "prefs.voice.speech.scope.allMacs",
            "prefs.voice.speech.scope.thisMacOnly",
            "prefs.voice.speech.unavailable.notice",
            "prefs.voice.speech.unavailable.localNotice",
            "prefs.voice.speech.unavailable.useLocalDefault",
            "prefs.voice.speech.unavailable.switchAllMacs",
            "prefs.voice.speech.localOverride.notice",
            "prefs.voice.speech.localOverride.noticeWithSynced",
            "prefs.voice.speech.localOverride.clear",
            "prefs.voice.speech.section.novelty",
            "prefs.voice.speech.quality.enhanced",
            "prefs.voice.speech.quality.premium",
            "prefs.voice.speech.autoDetectLanguage",
            "prefs.voice.speech.autoDetectLanguage.hint",
            "prefs.voice.speech.rate",
            "prefs.voice.speech.ratePresets",
            "prefs.voice.speech.pitch",
            "prefs.voice.speech.volume",
            "prefs.voice.speech.preview",
            "prefs.voice.speech.stopPreview",
            "prefs.voice.speech.reset",
            "prefs.voice.speech.samplePhrase"
        ]

        for language in AppLanguage.concreteCases {
            let table = LocalizationManager.stringTable(for: language)
            for key in expectedKeys {
                let value = table[key]
                XCTAssertNotNil(value, "\(language.rawValue) is missing \(key)")
                XCTAssertFalse(
                    value?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true,
                    "\(language.rawValue) has empty value for \(key)"
                )
            }
        }
    }

    func testVoicePopupFiltersOutThirdPartyVoices() {
        let mock = MockSpeechSynthesizer(voices: [
            SpeechVoiceDescriptor(identifier: "com.apple.voice.en-US.Samantha", name: "Samantha", language: "en-US"),
            SpeechVoiceDescriptor(identifier: "com.thirdparty.voice.CloudVoice", name: "CloudVoice", language: "en-US"),
            SpeechVoiceDescriptor(identifier: "com.apple.voice.ja-JP.Kyoko", name: "Kyoko", language: "ja-JP")
        ])
        let controller = VoicePreferencesViewController(speechSynthesizer: mock)
        _ = controller.view
        controller.reload()

        XCTAssertEqual(
            controller.voiceSpeechAvailableVoices.map(\.identifier),
            ["com.apple.voice.en-US.Samantha", "com.apple.voice.ja-JP.Kyoko"]
        )
        XCTAssertEqual(controller.voiceSpeechVoicePopup.numberOfItems, 3)
    }

    func testCoordinatorBackedPreviewStopsActiveLiveSpeechWithoutShowingHUD() async throws {
        let backend = PreviewTestSpeechBackend()
        let coordinator = SpeechSynthesisCoordinator(
            backend: backend,
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { false }),
            audioArbitrator: makePreviewTestingArbitrator(),
            isEnabledProvider: { true },
            preferredLanguageProvider: { "en-US" }
        )
        let hud = VoiceHUDPanel()
        defer { hud.hide() }

        let speechController = VoiceSpeechController(
            coordinator: coordinator,
            hudProvider: { hud }
        )
        let liveTask = speechController.speak("Live utterance before preview")
        await liveTask.value
        // Suspend rather than RunLoop.main.run: inside an async @MainActor test a nested run loop
        // drains neither main-queue blocks nor main-actor jobs, so HUD updates never land.
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertTrue(hud.isVisible)

        let previewSynth = speechController.makePreviewSynthesizer(
            availableVoicesProvider: { backend.availableVoices() }
        )
        let controller = VoicePreferencesViewController(speechSynthesizer: previewSynth)
        _ = controller.view
        controller.reload()

        controller.voiceSpeechPreviewButtonTapped()
        try await Task.sleep(nanoseconds: 80_000_000)

        XCTAssertFalse(hud.isVisible)
        XCTAssertEqual(backend.stopCount, 1)
        XCTAssertEqual(backend.speakCount, 2)
        XCTAssertEqual(
            try XCTUnwrap(controller.voiceSpeechPreviewButton).title,
            LocalizationManager.shared.s("prefs.voice.speech.stopPreview")
        )

        controller.stopSpeechPreview()
        try await Task.sleep(nanoseconds: 80_000_000)
    }

    func testVoicePopupFiltersOutThirdPartyVoicesAndResetsLegacyThirdPartyPreference() {
        UserDefaults.standard.set(
            "com.thirdparty.CloudVoice",
            forKey: VoicePreferences.ttsVoiceIdentifierKey
        )

        let mock = MockSpeechSynthesizer(voices: [
            SpeechVoiceDescriptor(identifier: "com.apple.voice.en-US.Samantha", name: "Samantha", language: "en-US"),
            SpeechVoiceDescriptor(identifier: "com.thirdparty.CloudVoice", name: "CloudVoice", language: "en-US"),
            SpeechVoiceDescriptor(identifier: "com.apple.", name: "Malformed", language: "en-US"),
            SpeechVoiceDescriptor(identifier: "com.apple.voice.ja-JP.Kyoko", name: "Kyoko", language: "ja-JP")
        ])
        let controller = VoicePreferencesViewController(speechSynthesizer: mock)
        _ = controller.view
        controller.reload()

        let popupIdentifiers = controller.voiceSpeechVoicePopup.itemArray.compactMap {
            $0.representedObject as? String
        }
        XCTAssertEqual(
            popupIdentifiers,
            ["com.apple.voice.en-US.Samantha", "com.apple.voice.ja-JP.Kyoko"]
        )
        XCTAssertEqual(controller.voiceSpeechVoicePopup.indexOfSelectedItem, 0)
        XCTAssertNil(controller.voiceSpeechVoicePopup.selectedItem?.representedObject)
        XCTAssertNil(VoicePreferences.speechVoiceIdentifier)
        XCTAssertNil(UserDefaults.standard.object(forKey: VoicePreferences.ttsVoiceIdentifierKey))

        controller.voiceSpeechPreviewButtonTapped()
        XCTAssertEqual(mock.spokenUtterances.count, 1)
        XCTAssertNil(mock.spokenUtterances[0].configuration.voiceIdentifier)
    }

    func testVoicePopupChangedRejectsNonPermittedIdentifierAndResetsToSystemDefault() {
        let mock = MockSpeechSynthesizer()
        let controller = VoicePreferencesViewController(speechSynthesizer: mock)
        _ = controller.view
        controller.reload()

        controller.voiceSpeechVoicePopup.selectItem(at: 1)
        controller.voiceSpeechVoicePopupChanged(controller.voiceSpeechVoicePopup)
        XCTAssertEqual(VoicePreferences.speechVoiceIdentifier, "com.apple.voice.en-US.Samantha")

        // Simulate a stale or injected non-permitted menu item.
        controller.voiceSpeechVoicePopup.addItem(withTitle: "CloudVoice")
        controller.voiceSpeechVoicePopup.lastItem?.representedObject = "com.thirdparty.CloudVoice"
        controller.voiceSpeechVoicePopup.selectItem(at: controller.voiceSpeechVoicePopup.numberOfItems - 1)
        controller.voiceSpeechVoicePopupChanged(controller.voiceSpeechVoicePopup)

        XCTAssertNil(VoicePreferences.speechVoiceIdentifier)
        XCTAssertNil(UserDefaults.standard.object(forKey: VoicePreferences.ttsVoiceIdentifierKey))
        XCTAssertEqual(controller.voiceSpeechVoicePopup.indexOfSelectedItem, 0)
    }

    func testVoicePopupFiltersNonAppleVoicesAndSortsAdmittedVoicesByQualityWithLabels() {
        let mock = MockSpeechSynthesizer(voices: [
            SpeechVoiceDescriptor(
                identifier: "com.example.thirdparty.Alice",
                name: "Alice Cloud",
                language: "en-US",
                quality: 3
            ),
            SpeechVoiceDescriptor(
                identifier: "com.apple.voice.compact.en-US.Samantha",
                name: "Samantha",
                language: "en-US",
                quality: 1
            ),
            SpeechVoiceDescriptor(
                identifier: "com.apple.voice.enhanced.en-US.Zoe",
                name: "Zoe",
                language: "en-US",
                quality: 2
            ),
            SpeechVoiceDescriptor(
                identifier: "com.apple.voice.premium.en-US.Ava",
                name: "Ava",
                language: "en-US",
                quality: 3
            )
        ])

        let controller = VoicePreferencesViewController(speechSynthesizer: mock)
        _ = controller.view
        controller.reload()

        // Item 0 is System Default; remaining items are admitted Apple voices sorted by quality desc.
        XCTAssertEqual(controller.voiceSpeechVoicePopup.numberOfItems, 4)
        XCTAssertEqual(
            controller.voiceSpeechAvailableVoices.map(\.identifier),
            [
                "com.apple.voice.premium.en-US.Ava",
                "com.apple.voice.enhanced.en-US.Zoe",
                "com.apple.voice.compact.en-US.Samantha"
            ]
        )

        let loc = LocalizationManager.shared
        XCTAssertTrue(
            controller.voiceSpeechVoicePopup.itemTitle(at: 1)
                .contains(loc.s("prefs.voice.speech.quality.premium"))
        )
        XCTAssertTrue(
            controller.voiceSpeechVoicePopup.itemTitle(at: 2)
                .contains(loc.s("prefs.voice.speech.quality.enhanced"))
        )
        XCTAssertFalse(
            controller.voiceSpeechVoicePopup.itemTitle(at: 3)
                .contains(loc.s("prefs.voice.speech.quality.enhanced"))
        )
    }

    func testReloadPreservesUninstalledAppleVoicePreferenceButRejectsThirdPartyVoice() {
        let mock = MockSpeechSynthesizer()
        let controller = VoicePreferencesViewController(speechSynthesizer: mock)
        _ = controller.view

        var notificationCount = 0
        let observer = NotificationCenter.default.addObserver(
            forName: .devTypePreferencesChanged,
            object: nil,
            queue: nil
        ) { _ in
            notificationCount += 1
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        // An uninstalled synced Apple voice displays the missing-voice state in the UI and falls
        // back to System Default on preview without clearing UserDefaults or triggering a sync write-back.
        VoicePreferences.speechVoiceIdentifier = "com.apple.voice.enhanced.en-US.Removed"
        controller.reload()
        XCTAssertEqual(VoicePreferences.speechVoiceIdentifier, "com.apple.voice.enhanced.en-US.Removed")
        XCTAssertEqual(
            controller.voiceSpeechVoicePopup.selectedItem?.representedObject as? UnavailableSpeechVoiceMarker,
            UnavailableSpeechVoiceMarker(identifier: "com.apple.voice.enhanced.en-US.Removed")
        )
        XCTAssertFalse(controller.voiceSpeechUnavailableContainer.isHidden)
        XCTAssertTrue(controller.voiceSpeechLocalOverrideContainer.isHidden)
        XCTAssertEqual(notificationCount, 0)

        controller.voiceSpeechPreviewButtonTapped()
        XCTAssertEqual(mock.spokenUtterances.count, 1)
        XCTAssertNil(mock.spokenUtterances.first?.configuration.voiceIdentifier)
        XCTAssertEqual(VoicePreferences.speechVoiceIdentifier, "com.apple.voice.enhanced.en-US.Removed")
        XCTAssertEqual(notificationCount, 0)
        controller.stopSpeechPreview()

        // A third-party identifier never reaches the store: #155's sanitizing setter refuses it
        // (and its getter drops a legacy one), so the preview speaks System Default rather than
        // the third-party voice.
        VoicePreferences.speechVoiceIdentifier = "com.example.thirdparty.Voice"
        XCTAssertNil(UserDefaults.standard.object(forKey: VoicePreferences.speechVoiceIdentifierKey))
        controller.reload()
        XCTAssertNil(VoicePreferences.speechVoiceIdentifier)
        XCTAssertEqual(controller.voiceSpeechVoicePopup.indexOfSelectedItem, 0)
        XCTAssertTrue(controller.voiceSpeechUnavailableContainer.isHidden)

        controller.voiceSpeechPreviewButtonTapped()
        XCTAssertEqual(mock.spokenUtterances.count, 2)
        XCTAssertNil(mock.spokenUtterances.last?.configuration.voiceIdentifier)
    }

    func testSpeechOutputHandlersAndResetPostPreferencesChangedAndDeferContinuousSliderDrags() {
        let mock = MockSpeechSynthesizer()
        let controller = VoicePreferencesViewController(speechSynthesizer: mock)
        _ = controller.view
        controller.reload()

        var postCount = 0
        let observer = NotificationCenter.default.addObserver(
            forName: .devTypePreferencesChanged,
            object: nil,
            queue: nil
        ) { _ in
            postCount += 1
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        controller.voiceSpeechEnabledSwitch.state = .off
        controller.voiceSpeechEnabledSwitchChanged(controller.voiceSpeechEnabledSwitch)
        XCTAssertEqual(postCount, 1)

        controller.voiceSpeechEnabledSwitch.state = .on
        controller.voiceSpeechEnabledSwitchChanged(controller.voiceSpeechEnabledSwitch)
        XCTAssertEqual(postCount, 2)

        controller.voiceSpeechVoicePopup.selectItem(at: 1)
        controller.voiceSpeechVoicePopupChanged(controller.voiceSpeechVoicePopup)
        XCTAssertEqual(postCount, 3)

        controller.voiceSpeechAutoDetectLanguageSwitch.state = .off
        controller.voiceSpeechAutoDetectLanguageChanged()
        XCTAssertEqual(postCount, 4)

        controller.voiceSpeechRatePresetsControl.selectedSegment = 2
        controller.voiceSpeechRatePresetChanged(controller.voiceSpeechRatePresetsControl)
        XCTAssertEqual(postCount, 5)

        // Programmatic / non-drag slider events post immediately.
        controller.voiceSpeechRateSlider.doubleValue = 0.65
        controller.voiceSpeechRateSliderChanged(controller.voiceSpeechRateSlider)
        XCTAssertEqual(postCount, 6)

        controller.voiceSpeechPitchSlider.doubleValue = 1.25
        controller.voiceSpeechPitchSliderChanged(controller.voiceSpeechPitchSlider)
        XCTAssertEqual(postCount, 7)

        controller.voiceSpeechVolumeSlider.doubleValue = 0.5
        controller.voiceSpeechVolumeSliderChanged(controller.voiceSpeechVolumeSlider)
        XCTAssertEqual(postCount, 8)

        // Continuous mouse drag events must not post until drag completion (.leftMouseUp).
        controller.notifySpeechSliderPreferenceChanged(eventType: .leftMouseDown)
        controller.notifySpeechSliderPreferenceChanged(eventType: .leftMouseDragged)
        XCTAssertEqual(postCount, 8)
        controller.notifySpeechSliderPreferenceChanged(eventType: .leftMouseUp)
        XCTAssertEqual(postCount, 9)

        controller.voiceSpeechResetButtonTapped()
        XCTAssertEqual(postCount, 10)
    }

    func testSyncedPreferencesStoreUpdateRefreshesOpenSpeechControlsAndCleansUpOnDeinit() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-voice-sync-ui-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = SyncedPreferencesStore(defaults: .standard, localDirectory: tempDir)
        let mock = MockSpeechSynthesizer()
        var controller: VoicePreferencesViewController? = VoicePreferencesViewController(
            speechSynthesizer: mock,
            syncedPreferencesStore: store
        )
        _ = controller?.view
        controller?.reload()

        store.applySnapshot(
            SyncedPreferencesSnapshot(
                speechSynthesisEnabled: false,
                speechVoiceIdentifier: "com.apple.voice.ja-JP.Kyoko",
                speechAutoDetectLanguage: false,
                speechRate: 0.75,
                speechPitch: 1.4,
                speechVolume: 0.35
            ),
            persistToDisk: false
        )

        XCTAssertEqual(controller?.voiceSpeechEnabledSwitch.state, .off)
        XCTAssertEqual(controller?.voiceSpeechVoicePopup.indexOfSelectedItem, 2)
        XCTAssertEqual(controller?.voiceSpeechAutoDetectLanguageSwitch.state, .off)
        XCTAssertEqual(controller?.voiceSpeechRateValueLabel.stringValue, "1.50x")
        XCTAssertEqual(controller?.voiceSpeechPitchValueLabel.stringValue, "1.40x")
        XCTAssertEqual(controller?.voiceSpeechVolumeValueLabel.stringValue, "35%")

        // Releasing the controller removes its listener cleanly.
        controller = nil
        store.applySnapshot(SyncedPreferencesSnapshot(speechSynthesisEnabled: true), persistToDisk: false)
        XCTAssertTrue(VoicePreferences.isSpeechSynthesisEnabled)
    }

    func testAutoDetectLanguageTogglePersistsAcrossReloadsAndResetsToDefault() {
        let mock = MockSpeechSynthesizer()
        let controller = VoicePreferencesViewController(speechSynthesizer: mock)
        _ = controller.view
        controller.reload()

        XCTAssertEqual(controller.voiceSpeechAutoDetectLanguageSwitch.state, .on)
        XCTAssertTrue(VoicePreferences.isAutoDetectSpeechLanguageEnabled)

        controller.voiceSpeechAutoDetectLanguageSwitch.state = .off
        controller.voiceSpeechAutoDetectLanguageChanged()
        XCTAssertFalse(VoicePreferences.isAutoDetectSpeechLanguageEnabled)

        let reopened = VoicePreferencesViewController(speechSynthesizer: mock)
        _ = reopened.view
        reopened.reload()
        XCTAssertEqual(reopened.voiceSpeechAutoDetectLanguageSwitch.state, .off)

        reopened.voiceSpeechResetButtonTapped()
        XCTAssertTrue(VoicePreferences.isAutoDetectSpeechLanguageEnabled)
        XCTAssertEqual(reopened.voiceSpeechAutoDetectLanguageSwitch.state, .on)
    }

    func testVoicePopupSeparatesNoveltyVoicesWithDividerAndHeaderAndSelectsByIdentifier() {
        let albert = SpeechVoiceDescriptor(
            identifier: "com.apple.speech.synthesis.voice.Albert",
            name: "Albert",
            language: "en-US",
            quality: 1,
            isNoveltyVoice: true
        )
        let badNews = SpeechVoiceDescriptor(
            identifier: "com.apple.speech.synthesis.voice.BadNews",
            name: "Bad News",
            language: "en-US",
            quality: 1,
            isNoveltyVoice: true
        )
        let samantha = SpeechVoiceDescriptor(
            identifier: "com.apple.voice.compact.en-US.Samantha",
            name: "Samantha",
            language: "en-US",
            quality: 1,
            isNoveltyVoice: false
        )
        let ava = SpeechVoiceDescriptor(
            identifier: "com.apple.voice.premium.en-US.Ava",
            name: "Ava",
            language: "en-US",
            quality: 3,
            isNoveltyVoice: false
        )

        let mock = MockSpeechSynthesizer(voices: [albert, samantha, badNews, ava])
        let controller = VoicePreferencesViewController(speechSynthesizer: mock)
        _ = controller.view
        controller.reload()

        let items = controller.voiceSpeechVoicePopup.itemArray
        // [0] System Default, [1] Ava, [2] Samantha, [3] separator, [4] Novelty header, [5] Albert, [6] Bad News
        XCTAssertEqual(items.count, 7)
        XCTAssertNil(items[0].representedObject)
        XCTAssertEqual(items[1].representedObject as? String, ava.identifier)
        XCTAssertEqual(items[2].representedObject as? String, samantha.identifier)
        XCTAssertTrue(items[3].isSeparatorItem)
        XCTAssertEqual(items[4].title, LocalizationManager.shared.s("prefs.voice.speech.section.novelty"))
        XCTAssertFalse(items[4].isEnabled)
        XCTAssertNil(items[4].representedObject)
        XCTAssertEqual(items[5].representedObject as? String, albert.identifier)
        XCTAssertEqual(items[6].representedObject as? String, badNews.identifier)

        // Pinning a regular voice selects it accurately by representedObject.
        VoicePreferences.speechVoiceIdentifier = samantha.identifier
        controller.reload()
        XCTAssertEqual(
            controller.voiceSpeechVoicePopup.selectedItem?.representedObject as? String,
            samantha.identifier
        )
        XCTAssertEqual(controller.voiceSpeechVoicePopup.indexOfSelectedItem, 2)

        // Pinning a novelty voice selects it accurately past the divider and section header.
        VoicePreferences.speechVoiceIdentifier = badNews.identifier
        controller.reload()
        XCTAssertEqual(
            controller.voiceSpeechVoicePopup.selectedItem?.representedObject as? String,
            badNews.identifier
        )
        XCTAssertEqual(controller.voiceSpeechVoicePopup.indexOfSelectedItem, 6)
        XCTAssertEqual(VoicePreferences.speechVoiceIdentifier, badNews.identifier)
    }

    func testVoicePopupRetainsCollidingTitlesAndRestoresPersistedFirstCollidingVoice() {
        let eloquenceEddy = SpeechVoiceDescriptor(
            identifier: "com.apple.eloquence.en-US.Eddy",
            name: "Eddy",
            language: "en-US",
            quality: 1,
            isNoveltyVoice: false
        )
        let voiceEddy = SpeechVoiceDescriptor(
            identifier: "com.apple.voice.compact.en-US.Eddy",
            name: "Eddy",
            language: "en-US",
            quality: 1,
            isNoveltyVoice: false
        )
        let noveltyEddy = SpeechVoiceDescriptor(
            identifier: "com.apple.speech.synthesis.voice.Eddy",
            name: "Eddy",
            language: "en-US",
            quality: 1,
            isNoveltyVoice: true
        )

        VoicePreferences.speechVoiceIdentifier = eloquenceEddy.identifier

        let mock = MockSpeechSynthesizer(voices: [eloquenceEddy, voiceEddy, noveltyEddy])
        let controller = VoicePreferencesViewController(speechSynthesizer: mock)
        _ = controller.view
        controller.reload()

        let items = controller.voiceSpeechVoicePopup.itemArray
        // [0] System Default, [1] eloquenceEddy, [2] voiceEddy, [3] separator, [4] Novelty header, [5] noveltyEddy
        XCTAssertEqual(items.count, 6)
        XCTAssertNil(items[0].representedObject)
        XCTAssertEqual(items[1].representedObject as? String, eloquenceEddy.identifier)
        XCTAssertEqual(items[2].representedObject as? String, voiceEddy.identifier)
        XCTAssertTrue(items[3].isSeparatorItem)
        XCTAssertFalse(items[4].isEnabled)
        XCTAssertEqual(items[5].representedObject as? String, noveltyEddy.identifier)

        // All colliding voice items remain present with distinct disambiguated titles.
        let voiceTitles = [items[1].title, items[2].title, items[5].title]
        XCTAssertEqual(Set(voiceTitles).count, 3)

        // Persisted selection of the first colliding voice restores accurately rather than reverting to index 0.
        XCTAssertEqual(controller.voiceSpeechVoicePopup.indexOfSelectedItem, 1)
        XCTAssertEqual(
            controller.voiceSpeechVoicePopup.selectedItem?.representedObject as? String,
            eloquenceEddy.identifier
        )

        // Persisted selection of the second colliding voice and the colliding novelty voice also restore accurately.
        VoicePreferences.speechVoiceIdentifier = voiceEddy.identifier
        controller.reload()
        XCTAssertEqual(controller.voiceSpeechVoicePopup.indexOfSelectedItem, 2)
        XCTAssertEqual(
            controller.voiceSpeechVoicePopup.selectedItem?.representedObject as? String,
            voiceEddy.identifier
        )

        VoicePreferences.speechVoiceIdentifier = noveltyEddy.identifier
        controller.reload()
        XCTAssertEqual(controller.voiceSpeechVoicePopup.indexOfSelectedItem, 5)
        XCTAssertEqual(
            controller.voiceSpeechVoicePopup.selectedItem?.representedObject as? String,
            noveltyEddy.identifier
        )
    }

    func testDisablingReadAloudStopsActiveLiveSpeechAndHidesHUD() async throws {
        let backend = PreviewTestSpeechBackend()
        let coordinator = SpeechSynthesisCoordinator(
            backend: backend,
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { false }),
            audioArbitrator: makePreviewTestingArbitrator(),
            isEnabledProvider: { VoicePreferences.isSpeechSynthesisEnabled },
            preferredLanguageProvider: { "en-US" }
        )
        let hud = VoiceHUDPanel()
        defer { hud.hide() }

        let speechController = VoiceSpeechController(
            coordinator: coordinator,
            hudProvider: { hud }
        )
        let liveTask = speechController.speak("Live utterance while Read Aloud turns off")
        await liveTask.value
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertTrue(speechController.isSpeaking)
        XCTAssertTrue(hud.isVisible)

        let previewSynth = speechController.makePreviewSynthesizer(
            availableVoicesProvider: { backend.availableVoices() }
        )
        let controller = VoicePreferencesViewController(speechSynthesizer: previewSynth)
        _ = controller.view
        controller.reload()

        XCTAssertFalse(previewSynth.isSpeaking, "Live speech does not mark previewSpeaking true")

        final class ObservedFlags: @unchecked Sendable {
            private let lock = UnfairLock()
            private var storage: [Bool] = []
            var values: [Bool] { lock.withLock { storage } }
            func append(_ value: Bool) {
                lock.withLock { storage.append(value) }
            }
        }

        let observedEnabled = ObservedFlags()
        let observer = NotificationCenter.default.addObserver(
            forName: VoicePreferences.speechSynthesisEnabledDidChangeNotification,
            object: nil,
            queue: .main
        ) { notification in
            if let enabled = notification.userInfo?[VoicePreferences.speechSynthesisEnabledUserInfoKey] as? Bool {
                observedEnabled.append(enabled)
            }
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        controller.voiceSpeechEnabledSwitch.state = .off
        controller.voiceSpeechEnabledSwitchChanged(controller.voiceSpeechEnabledSwitch)

        let deadline = Date().addingTimeInterval(10)
        while await coordinator.currentState != .idle && Date() < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }

        XCTAssertFalse(VoicePreferences.isSpeechSynthesisEnabled)
        XCTAssertFalse(speechController.isSpeaking)
        XCTAssertFalse(hud.isVisible)
        XCTAssertGreaterThanOrEqual(backend.stopCount, 1)
        let coordinatorState = await coordinator.currentState
        XCTAssertEqual(coordinatorState, .idle)
        XCTAssertEqual(observedEnabled.values, [false])
    }

    func testPreviewObeysTheOwningControllersReadAloudPolicyRatherThanRawPreferences() async throws {
        VoicePreferences.isSpeechSynthesisEnabled = true
        let backend = PreviewTestSpeechBackend()
        let coordinator = SpeechSynthesisCoordinator(
            backend: backend,
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { false }),
            audioArbitrator: makePreviewTestingArbitrator(),
            isEnabledProvider: { true },
            preferredLanguageProvider: { "en-US" }
        )
        let speechController = VoiceSpeechController(
            coordinator: coordinator,
            hudProvider: { nil },
            isEnabledProvider: { false },
            setEnabledHandler: { _ in },
            notificationCenter: NotificationCenter()
        )
        let previewSynth = speechController.makePreviewSynthesizer(
            availableVoicesProvider: { backend.availableVoices() }
        )
        let controller = VoicePreferencesViewController(speechSynthesizer: previewSynth)
        _ = controller.view
        controller.reload()

        controller.voiceSpeechPreviewButtonTapped()
        try await Task.sleep(nanoseconds: 80_000_000)

        XCTAssertEqual(backend.speakCount, 0, "Read Aloud off in the owning controller must refuse previews")
        XCTAssertFalse(previewSynth.isSpeaking)
        XCTAssertEqual(
            try XCTUnwrap(controller.voiceSpeechPreviewButton).title,
            LocalizationManager.shared.s("prefs.voice.speech.preview")
        )
    }

    func testRestartingACoordinatorBackedPreviewKeepsThePreviewButtonInItsStopState() async throws {
        VoicePreferences.isSpeechSynthesisEnabled = true
        let backend = PreviewTestSpeechBackend()
        let coordinator = SpeechSynthesisCoordinator(
            backend: backend,
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { false }),
            audioArbitrator: makePreviewTestingArbitrator(),
            isEnabledProvider: { true },
            preferredLanguageProvider: { "en-US" }
        )
        let speechController = VoiceSpeechController(
            coordinator: coordinator,
            hudProvider: { nil }
        )
        let previewSynth = speechController.makePreviewSynthesizer(
            availableVoicesProvider: { backend.availableVoices() }
        )
        let controller = VoicePreferencesViewController(speechSynthesizer: previewSynth)
        _ = controller.view
        controller.reload()
        let stopTitle = LocalizationManager.shared.s("prefs.voice.speech.stopPreview")

        controller.voiceSpeechPreviewButtonTapped()
        let firstDeadline = Date().addingTimeInterval(10)
        while backend.speakCount < 1 && Date() < firstDeadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(backend.speakCount, 1)
        XCTAssertEqual(try XCTUnwrap(controller.voiceSpeechPreviewButton).title, stopTitle)

        // The restarted preview preempts the earlier preview handle; that preemption must not be
        // reported as the preview ending.
        controller.restartSpeechPreviewIfActive(debounced: false)
        let restartDeadline = Date().addingTimeInterval(10)
        while backend.speakCount < 2 && Date() < restartDeadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        // Let the preemption of the first handle and any main-queue observer delivery land.
        try await Task.sleep(nanoseconds: 100_000_000)

        XCTAssertEqual(backend.speakCount, 2)
        XCTAssertTrue(previewSynth.isSpeaking)
        XCTAssertEqual(try XCTUnwrap(controller.voiceSpeechPreviewButton).title, stopTitle)

        controller.stopSpeechPreview()
        try await Task.sleep(nanoseconds: 80_000_000)
    }

    func testRemoteReadAloudDisableTearsDownPlaybackUpdatesAllSurfacesWithoutFeedbackWrite() async throws {
        defer { DevTypeAccessibility.setSpeechPlaybackActive(false, source: "voiceSpeechController") }
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-runtime-coord-disable-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        VoicePreferences.isSpeechSynthesisEnabled = true
        let store = SyncedPreferencesStore(defaults: .standard, localDirectory: tempDir)
        let backend = PreviewTestSpeechBackend()
        let synthesisCoordinator = SpeechSynthesisCoordinator(
            backend: backend,
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { false }),
            isEnabledProvider: { VoicePreferences.isSpeechSynthesisEnabled },
            preferredLanguageProvider: { "en-US" }
        )
        let hud = VoiceHUDPanel()
        defer { hud.hide() }

        let speechController = VoiceSpeechController(
            coordinator: synthesisCoordinator,
            hudProvider: { hud }
        )
        let runtimeCoordinator = SyncedPreferencesRuntimeCoordinator(
            store: store,
            speechController: speechController
        )
        runtimeCoordinator.start()
        defer { runtimeCoordinator.stop() }

        // Wire status menu and Snippet Editor surfaces to the same speech controller.
        let delegate = AppDelegate()
        delegate.speechController = speechController
        delegate.rebuildMenuForTesting()
        delegate.bindSpeechController()
        defer {
            if let token = delegate.speechObserverToken {
                speechController.removeStateObserver(token)
            }
            if let observer = delegate.speechEnabledObserver {
                NotificationCenter.default.removeObserver(observer)
            }
        }
        let speakMenuItem = try XCTUnwrap(delegate.speakSelectionMenuItem)
        XCTAssertTrue(speakMenuItem.isEnabled)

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
        editor.replacementView.string = "Snippet audition text"
        editor.textDidChange(Notification(name: NSText.didChangeNotification, object: editor.replacementView))
        XCTAssertTrue(listenButton.isEnabled)

        // Start active live playback so VoiceHUDPanel is visible.
        let liveHandle = speechController.startPlayback("Live utterance before remote disable")
        await liveHandle.startupTask.value
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertTrue(speechController.isSpeaking)
        XCTAssertTrue(hud.isVisible)

        final class ObservedCounter: @unchecked Sendable {
            private let lock = UnfairLock()
            private var storage = 0
            var count: Int { lock.withLock { storage } }
            func increment() {
                lock.withLock { storage += 1 }
            }
        }

        final class ObservedEnabledValues: @unchecked Sendable {
            private let lock = UnfairLock()
            private var storage: [Bool] = []
            var values: [Bool] { lock.withLock { storage } }
            func append(_ value: Bool) {
                lock.withLock { storage.append(value) }
            }
        }

        let preferencesChangedCounter = ObservedCounter()
        let prefsObserver = NotificationCenter.default.addObserver(
            forName: .devTypePreferencesChanged,
            object: nil,
            queue: .main
        ) { _ in
            preferencesChangedCounter.increment()
        }
        defer { NotificationCenter.default.removeObserver(prefsObserver) }

        let enabledNotifications = ObservedEnabledValues()
        let enabledObserver = NotificationCenter.default.addObserver(
            forName: VoicePreferences.speechSynthesisEnabledDidChangeNotification,
            object: nil,
            queue: .main
        ) { notification in
            if let enabled = notification.userInfo?[VoicePreferences.speechSynthesisEnabledUserInfoKey] as? Bool {
                enabledNotifications.append(enabled)
            }
        }
        defer { NotificationCenter.default.removeObserver(enabledObserver) }

        // Apply remote snapshot disabling Read Aloud.
        store.applySnapshot(SyncedPreferencesSnapshot(speechSynthesisEnabled: false), persistToDisk: false)

        XCTAssertEqual(liveHandle.state, .finished)
        XCTAssertFalse(speechController.isSpeaking)
        XCTAssertFalse(hud.isVisible)
        XCTAssertFalse(speakMenuItem.isEnabled)
        XCTAssertFalse(listenButton.isEnabled)
        XCTAssertEqual(enabledNotifications.values, [false])
        XCTAssertEqual(
            preferencesChangedCounter.count,
            0,
            "Applying a remote snapshot must not post .devTypePreferencesChanged back to preferences.json"
        )

        let deadline = Date().addingTimeInterval(10)
        while await synthesisCoordinator.currentState != .idle && Date() < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let coordinatorState = await synthesisCoordinator.currentState
        XCTAssertEqual(coordinatorState, .idle)
        XCTAssertGreaterThanOrEqual(backend.stopCount, 1)
    }

    func testRemoteReadAloudDisableStopsActiveAndDebouncedPreviewBeforeHidingControls() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-prefs-preview-disable-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        VoicePreferences.isSpeechSynthesisEnabled = true
        let store = SyncedPreferencesStore(defaults: .standard, localDirectory: tempDir)
        let mock = MockSpeechSynthesizer()
        let controller = VoicePreferencesViewController(
            speechSynthesizer: mock,
            speechPreviewDebounceDelay: 5.0,
            syncedPreferencesStore: store
        )
        _ = controller.view
        controller.reload()

        controller.voiceSpeechPreviewButtonTapped()
        XCTAssertTrue(mock.isSpeaking)
        controller.restartSpeechPreviewIfActive(debounced: true)
        XCTAssertNotNil(controller.speechPreviewRestartWorkItem)
        let stopCountBefore = mock.stopCallCount

        store.applySnapshot(SyncedPreferencesSnapshot(speechSynthesisEnabled: false), persistToDisk: false)

        XCTAssertFalse(mock.isSpeaking)
        XCTAssertGreaterThan(mock.stopCallCount, stopCountBefore)
        XCTAssertNil(controller.speechPreviewRestartWorkItem)
        XCTAssertTrue(controller.speechControlsContainer.isHidden)
        XCTAssertEqual(controller.voiceSpeechEnabledSwitch.state, .off)
    }

    func testRemoteUnrelatedPreferenceUpdateLeavesActiveSpeechUninterruptedWithoutNotification() async throws {
        defer { DevTypeAccessibility.setSpeechPlaybackActive(false, source: "voiceSpeechController") }
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-runtime-coord-unrelated-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let savedUndo = UserDefaults.standard.object(forKey: TextInjectionPipeline.expansionUndoEnabledDefaultsKey)
        let savedConflict = UserDefaults.standard.object(forKey: SnippetStore.conflictDetectionDisabledDefaultsKey)
        defer {
            if let savedUndo {
                UserDefaults.standard.set(savedUndo, forKey: TextInjectionPipeline.expansionUndoEnabledDefaultsKey)
            } else {
                UserDefaults.standard.removeObject(forKey: TextInjectionPipeline.expansionUndoEnabledDefaultsKey)
            }
            if let savedConflict {
                UserDefaults.standard.set(savedConflict, forKey: SnippetStore.conflictDetectionDisabledDefaultsKey)
            } else {
                UserDefaults.standard.removeObject(forKey: SnippetStore.conflictDetectionDisabledDefaultsKey)
            }
        }

        VoicePreferences.isSpeechSynthesisEnabled = true
        let store = SyncedPreferencesStore(defaults: .standard, localDirectory: tempDir)
        let backend = PreviewTestSpeechBackend()
        let synthesisCoordinator = SpeechSynthesisCoordinator(
            backend: backend,
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { false }),
            isEnabledProvider: { VoicePreferences.isSpeechSynthesisEnabled },
            preferredLanguageProvider: { "en-US" }
        )
        let hud = VoiceHUDPanel()
        defer { hud.hide() }

        let speechController = VoiceSpeechController(
            coordinator: synthesisCoordinator,
            hudProvider: { hud }
        )
        let runtimeCoordinator = SyncedPreferencesRuntimeCoordinator(
            store: store,
            speechController: speechController
        )
        runtimeCoordinator.start()
        defer { runtimeCoordinator.stop() }

        let liveHandle = speechController.startPlayback("Active utterance during unrelated sync")
        await liveHandle.startupTask.value
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertTrue(speechController.isSpeaking)
        XCTAssertTrue(hud.isVisible)

        final class ObservedCounter: @unchecked Sendable {
            private let lock = UnfairLock()
            private var storage = 0
            var count: Int { lock.withLock { storage } }
            func increment() {
                lock.withLock { storage += 1 }
            }
        }

        let enabledNotificationCounter = ObservedCounter()
        let enabledObserver = NotificationCenter.default.addObserver(
            forName: VoicePreferences.speechSynthesisEnabledDidChangeNotification,
            object: nil,
            queue: .main
        ) { _ in
            enabledNotificationCounter.increment()
        }
        defer { NotificationCenter.default.removeObserver(enabledObserver) }

        let stopCountBefore = backend.stopCount
        store.applySnapshot(
            SyncedPreferencesSnapshot(
                expansionUndoEnabled: false,
                conflictDetectionEnabled: false
            ),
            persistToDisk: false
        )

        XCTAssertEqual(liveHandle.state, .speaking)
        XCTAssertTrue(speechController.isSpeaking)
        XCTAssertTrue(hud.isVisible)
        XCTAssertEqual(backend.stopCount, stopCountBefore)
        XCTAssertEqual(enabledNotificationCounter.count, 0)

        speechController.stop()
        try await Task.sleep(nanoseconds: 50_000_000)
    }

    func testUseSystemDefaultOnThisMacWritesOnlyLocalOverridePreservesSyncedSnapshotAndPreviewsDefault() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-local-voice-ui-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = SyncedPreferencesStore(defaults: .standard, localDirectory: tempDir)
        let mock = MockSpeechSynthesizer()
        let controller = VoicePreferencesViewController(
            speechSynthesizer: mock,
            syncedPreferencesStore: store
        )
        _ = controller.view

        var notificationCount = 0
        let observer = NotificationCenter.default.addObserver(
            forName: .devTypePreferencesChanged,
            object: nil,
            queue: nil
        ) { _ in
            notificationCount += 1
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        VoicePreferences.speechVoiceIdentifier = "com.apple.voice.premium.en-US.Ava"
        controller.reload()

        XCTAssertFalse(controller.voiceSpeechUnavailableContainer.isHidden)
        XCTAssertTrue(controller.voiceSpeechLocalOverrideContainer.isHidden)
        XCTAssertEqual(notificationCount, 0)

        controller.voiceSpeechUseLocalDefaultButtonTapped()

        XCTAssertEqual(VoicePreferences.localSpeechVoiceOverride, .systemDefault)
        XCTAssertEqual(VoicePreferences.speechVoiceIdentifier, "com.apple.voice.premium.en-US.Ava")
        XCTAssertEqual(store.currentSnapshot().speechVoiceIdentifier, "com.apple.voice.premium.en-US.Ava")
        XCTAssertEqual(notificationCount, 0)
        XCTAssertEqual(controller.voiceSpeechVoicePopup.indexOfSelectedItem, 0)
        XCTAssertTrue(controller.voiceSpeechUnavailableContainer.isHidden)
        XCTAssertFalse(controller.voiceSpeechLocalOverrideContainer.isHidden)
        XCTAssertTrue(controller.voiceSpeechLocalOverrideLabel.stringValue.contains("Ava"))

        controller.voiceSpeechPreviewButtonTapped()
        XCTAssertEqual(mock.spokenUtterances.count, 1)
        XCTAssertNil(mock.spokenUtterances.first?.configuration.voiceIdentifier)
        controller.stopSpeechPreview()
    }

    func testPopupPickWhileSyncedVoiceIsMissingWritesLocalOverrideAndKeepsSyncedVoice() throws {
        VoicePreferences.speechVoiceIdentifier = "com.apple.voice.removed.Ghost"
        let mock = MockSpeechSynthesizer()
        let controller = VoicePreferencesViewController(speechSynthesizer: mock)
        _ = controller.view
        controller.reload()
        XCTAssertNil(VoicePreferences.localSpeechVoiceOverride)
        XCTAssertFalse(controller.voiceSpeechUnavailableContainer.isHidden)

        var notificationCount = 0
        let observer = NotificationCenter.default.addObserver(
            forName: .devTypePreferencesChanged,
            object: nil,
            queue: nil
        ) { _ in
            notificationCount += 1
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        // Picking System Default on a Mac that lacks the synced voice must not clear it for every Mac.
        controller.voiceSpeechVoicePopup.selectItem(at: 0)
        controller.voiceSpeechVoicePopupChanged(controller.voiceSpeechVoicePopup)
        XCTAssertEqual(VoicePreferences.speechVoiceIdentifier, "com.apple.voice.removed.Ghost")
        XCTAssertEqual(VoicePreferences.localSpeechVoiceOverride, .systemDefault)
        XCTAssertEqual(notificationCount, 0)

        // Back to the missing-voice state: picking an installed voice is a per-Mac override too.
        VoicePreferences.localSpeechVoiceOverride = nil
        controller.reload()
        let installedItem = try XCTUnwrap(
            controller.voiceSpeechVoicePopup.itemArray.first { $0.representedObject is String }
        )
        let installedID = try XCTUnwrap(installedItem.representedObject as? String)
        controller.voiceSpeechVoicePopup.select(installedItem)
        controller.voiceSpeechVoicePopupChanged(controller.voiceSpeechVoicePopup)
        XCTAssertEqual(VoicePreferences.speechVoiceIdentifier, "com.apple.voice.removed.Ghost")
        XCTAssertEqual(VoicePreferences.localSpeechVoiceOverride, .voice(installedID))
        XCTAssertEqual(notificationCount, 0)
    }

    func testLocalOverrideNoticeNamesCollidingSyncedVoiceWithItsDisambiguatedPopupTitle() throws {
        let eloquenceEddy = SpeechVoiceDescriptor(
            identifier: "com.apple.eloquence.en-US.Eddy",
            name: "Eddy",
            language: "en-US",
            quality: 1,
            isNoveltyVoice: false
        )
        let voiceEddy = SpeechVoiceDescriptor(
            identifier: "com.apple.voice.compact.en-US.Eddy",
            name: "Eddy",
            language: "en-US",
            quality: 1,
            isNoveltyVoice: false
        )
        let loc = LocalizationManager.shared
        let titles = SpeechVoiceDescriptor.disambiguatedDisplayNames(
            for: [eloquenceEddy, voiceEddy],
            localization: loc
        )
        let synced = try XCTUnwrap(
            [eloquenceEddy, voiceEddy].first { titles[$0.identifier] != $0.displayName(localization: loc) },
            "One of two colliding voices must carry a disambiguated title"
        )

        VoicePreferences.speechVoiceIdentifier = synced.identifier
        VoicePreferences.localSpeechVoiceOverride = .systemDefault
        let mock = MockSpeechSynthesizer(voices: [eloquenceEddy, voiceEddy])
        let controller = VoicePreferencesViewController(speechSynthesizer: mock)
        _ = controller.view
        controller.reload()

        let popupTitle = try XCTUnwrap(
            controller.voiceSpeechVoicePopup.itemArray.first {
                ($0.representedObject as? String) == synced.identifier
            }?.title
        )
        XCTAssertFalse(controller.voiceSpeechLocalOverrideContainer.isHidden)
        XCTAssertEqual(
            controller.voiceSpeechLocalOverrideLabel.stringValue,
            loc.s("prefs.voice.speech.localOverride.noticeWithSynced", popupTitle)
        )
    }

    func testSwitchAllMacsToSystemDefaultClearsOverrideAndSyncedVoiceWhilePreservingCadence() {
        VoicePreferences.speechVoiceIdentifier = "com.apple.voice.premium.en-US.Ava"
        VoicePreferences.localSpeechVoiceOverride = .systemDefault
        VoicePreferences.speechRate = 0.72
        VoicePreferences.speechPitch = 1.35
        VoicePreferences.speechVolume = 0.45
        VoicePreferences.isAutoDetectSpeechLanguageEnabled = false

        let mock = MockSpeechSynthesizer()
        let controller = VoicePreferencesViewController(speechSynthesizer: mock)
        _ = controller.view
        controller.reload()

        var notificationCount = 0
        let observer = NotificationCenter.default.addObserver(
            forName: .devTypePreferencesChanged,
            object: nil,
            queue: nil
        ) { _ in
            notificationCount += 1
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        controller.voiceSpeechSwitchAllMacsDefaultButtonTapped()

        XCTAssertNil(VoicePreferences.localSpeechVoiceOverride)
        XCTAssertNil(VoicePreferences.speechVoiceIdentifier)
        XCTAssertEqual(notificationCount, 1)
        XCTAssertEqual(VoicePreferences.speechRate, 0.72, accuracy: 0.001)
        XCTAssertEqual(VoicePreferences.speechPitch, 1.35, accuracy: 0.001)
        XCTAssertEqual(VoicePreferences.speechVolume, 0.45, accuracy: 0.001)
        XCTAssertFalse(VoicePreferences.isAutoDetectSpeechLanguageEnabled)
        XCTAssertEqual(controller.voiceSpeechVoicePopup.indexOfSelectedItem, 0)
        XCTAssertTrue(controller.voiceSpeechUnavailableContainer.isHidden)
        XCTAssertTrue(controller.voiceSpeechLocalOverrideContainer.isHidden)
    }

    func testSpeechPreviewErrorLabelIsHiddenByDefaultAndPlacedBelowActionsRow() {
        let mock = MockSpeechSynthesizer()
        let controller = VoicePreferencesViewController(speechSynthesizer: mock)
        _ = controller.view
        controller.reload()

        XCTAssertTrue(controller.speechPreviewErrorLabel.isHidden)
        XCTAssertTrue(controller.speechPreviewErrorLabel.stringValue.isEmpty)
        XCTAssertTrue(controller.speechControlsContainer.detachesHiddenViews)
        XCTAssertTrue(
            controller.speechControlsContainer.arrangedSubviews.last === controller.speechPreviewErrorLabel,
            "Inline error label must be placed below actionsRow inside speechControlsContainer"
        )
    }

    func testSpeechPreviewLifecycleFailureShowsLocalizedErrorAndAnnouncesAtHighPriority() throws {
        let previousObserver = DevTypeAccessibility.announcementObserverForTesting
        defer { DevTypeAccessibility.announcementObserverForTesting = previousObserver }

        var announcements: [(message: String, priority: NSAccessibilityPriorityLevel)] = []
        DevTypeAccessibility.announcementObserverForTesting = { message, priority in
            announcements.append((message, priority))
        }

        let mock = MockSpeechSynthesizer()
        let controller = VoicePreferencesViewController(speechSynthesizer: mock)
        _ = controller.view
        controller.reload()

        let previewButton = try XCTUnwrap(controller.voiceSpeechPreviewButton)
        let loc = LocalizationManager.shared

        controller.voiceSpeechPreviewButtonTapped()
        XCTAssertEqual(previewButton.title, loc.s("prefs.voice.speech.stopPreview"))
        XCTAssertTrue(controller.speechPreviewErrorLabel.isHidden)

        mock.simulateLifecycleState(.failed(.outputDeviceUnavailable))

        let expectedMessage = loc.s(SpeechSynthesisFailure.outputDeviceUnavailable.localizationKey)
        XCTAssertEqual(previewButton.title, loc.s("prefs.voice.speech.preview"))
        XCTAssertFalse(controller.speechPreviewErrorLabel.isHidden)
        XCTAssertEqual(controller.speechPreviewErrorLabel.stringValue, expectedMessage)
        XCTAssertEqual(announcements.count, 1)
        XCTAssertEqual(announcements.first?.message, expectedMessage)
        XCTAssertEqual(announcements.first?.priority, .high)
    }

    func testSpeechPreviewFinishedAndPreemptedResetButtonWithoutShowingError() throws {
        let previousObserver = DevTypeAccessibility.announcementObserverForTesting
        defer { DevTypeAccessibility.announcementObserverForTesting = previousObserver }

        var announcements: [(message: String, priority: NSAccessibilityPriorityLevel)] = []
        DevTypeAccessibility.announcementObserverForTesting = { message, priority in
            announcements.append((message, priority))
        }

        let mock = MockSpeechSynthesizer()
        let controller = VoicePreferencesViewController(speechSynthesizer: mock)
        _ = controller.view
        controller.reload()

        let previewButton = try XCTUnwrap(controller.voiceSpeechPreviewButton)
        let loc = LocalizationManager.shared

        controller.voiceSpeechPreviewButtonTapped()
        mock.simulateLifecycleState(.preempted)
        XCTAssertEqual(previewButton.title, loc.s("prefs.voice.speech.preview"))
        XCTAssertTrue(controller.speechPreviewErrorLabel.isHidden)
        XCTAssertTrue(announcements.isEmpty)

        controller.voiceSpeechPreviewButtonTapped()
        mock.simulateLifecycleState(.finished)
        XCTAssertEqual(previewButton.title, loc.s("prefs.voice.speech.preview"))
        XCTAssertTrue(controller.speechPreviewErrorLabel.isHidden)
        XCTAssertTrue(announcements.isEmpty)
    }

    func testSpeechPreviewErrorClearsOnLifecycleTransitionsEditsResetDisableAndRetire() {
        let mock = MockSpeechSynthesizer()
        let controller = VoicePreferencesViewController(speechSynthesizer: mock)
        _ = controller.view
        controller.reload()

        func triggerError() {
            mock.simulateLifecycleState(.failed(.synthesizerUnavailable))
            XCTAssertFalse(controller.speechPreviewErrorLabel.isHidden)
        }

        triggerError()
        mock.simulateLifecycleState(.pending)
        XCTAssertTrue(controller.speechPreviewErrorLabel.isHidden)

        triggerError()
        mock.simulateLifecycleState(.speaking)
        XCTAssertTrue(controller.speechPreviewErrorLabel.isHidden)

        triggerError()
        controller.voiceSpeechVoicePopup.selectItem(at: 1)
        controller.voiceSpeechVoicePopupChanged(controller.voiceSpeechVoicePopup)
        XCTAssertTrue(controller.speechPreviewErrorLabel.isHidden)

        triggerError()
        controller.voiceSpeechAutoDetectLanguageSwitch.state = .off
        controller.voiceSpeechAutoDetectLanguageChanged()
        XCTAssertTrue(controller.speechPreviewErrorLabel.isHidden)

        triggerError()
        controller.voiceSpeechRatePresetsControl.selectedSegment = 2
        controller.voiceSpeechRatePresetChanged(controller.voiceSpeechRatePresetsControl)
        XCTAssertTrue(controller.speechPreviewErrorLabel.isHidden)

        triggerError()
        controller.voiceSpeechRateSlider.doubleValue = 0.6
        controller.voiceSpeechRateSliderChanged(controller.voiceSpeechRateSlider)
        XCTAssertTrue(controller.speechPreviewErrorLabel.isHidden)

        triggerError()
        controller.voiceSpeechPitchSlider.doubleValue = 1.2
        controller.voiceSpeechPitchSliderChanged(controller.voiceSpeechPitchSlider)
        XCTAssertTrue(controller.speechPreviewErrorLabel.isHidden)

        triggerError()
        controller.voiceSpeechVolumeSlider.doubleValue = 0.8
        controller.voiceSpeechVolumeSliderChanged(controller.voiceSpeechVolumeSlider)
        XCTAssertTrue(controller.speechPreviewErrorLabel.isHidden)

        triggerError()
        controller.voiceSpeechResetButtonTapped()
        XCTAssertTrue(controller.speechPreviewErrorLabel.isHidden)

        triggerError()
        controller.retireLiveOperations()
        XCTAssertTrue(controller.speechPreviewErrorLabel.isHidden)

        triggerError()
        controller.voiceSpeechEnabledSwitch.state = .off
        controller.voiceSpeechEnabledSwitchChanged(controller.voiceSpeechEnabledSwitch)
        XCTAssertTrue(controller.speechPreviewErrorLabel.isHidden)
    }

    func testStartSpeechPreviewSynchronousVoiceNotPermittedShowsInlineErrorAndAnnounces() throws {
        let previousObserver = DevTypeAccessibility.announcementObserverForTesting
        defer { DevTypeAccessibility.announcementObserverForTesting = previousObserver }

        var announcements: [(message: String, priority: NSAccessibilityPriorityLevel)] = []
        DevTypeAccessibility.announcementObserverForTesting = { message, priority in
            announcements.append((message, priority))
        }

        let mock = MockSpeechSynthesizer()
        let controller = VoicePreferencesViewController(speechSynthesizer: mock)
        _ = controller.view
        controller.reload()

        controller.handleSpeechPreviewLifecycleState(.failed(.voiceNotPermitted))

        let loc = LocalizationManager.shared
        let expectedMessage = loc.s(SpeechSynthesisFailure.voiceNotPermitted.localizationKey)
        XCTAssertEqual(
            try XCTUnwrap(controller.voiceSpeechPreviewButton).title,
            loc.s("prefs.voice.speech.preview")
        )
        XCTAssertFalse(controller.speechPreviewErrorLabel.isHidden)
        XCTAssertEqual(controller.speechPreviewErrorLabel.stringValue, expectedMessage)
        XCTAssertEqual(announcements.last?.message, expectedMessage)
        XCTAssertEqual(announcements.last?.priority, .high)

        controller.handleSpeechPreviewLifecycleState(.failed(.privacyRouteDenied))
        let privacyMessage = loc.s(SpeechSynthesisFailure.privacyRouteDenied.localizationKey)
        XCTAssertFalse(controller.speechPreviewErrorLabel.isHidden)
        XCTAssertEqual(controller.speechPreviewErrorLabel.stringValue, privacyMessage)
        XCTAssertEqual(announcements.last?.message, privacyMessage)
        XCTAssertEqual(announcements.last?.priority, .high)
    }

    func testCoordinatorBackedPreviewFailureDisplaysInlineErrorWithoutShowingHUD() async throws {
        let previousObserver = DevTypeAccessibility.announcementObserverForTesting
        defer { DevTypeAccessibility.announcementObserverForTesting = previousObserver }

        var announcements: [(message: String, priority: NSAccessibilityPriorityLevel)] = []
        DevTypeAccessibility.announcementObserverForTesting = { message, priority in
            announcements.append((message, priority))
        }

        let backend = PreviewTestSpeechBackend()
        let coordinator = SpeechSynthesisCoordinator(
            backend: backend,
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { true }),
            isEnabledProvider: { true },
            preferredLanguageProvider: { "en-US" }
        )
        let hud = VoiceHUDPanel()
        defer { hud.hide() }

        let speechController = VoiceSpeechController(
            coordinator: coordinator,
            hudProvider: { hud }
        )
        let previewSynth = speechController.makePreviewSynthesizer(
            availableVoicesProvider: { backend.availableVoices() }
        )
        let controller = VoicePreferencesViewController(speechSynthesizer: previewSynth)
        _ = controller.view
        controller.reload()

        controller.voiceSpeechPreviewButtonTapped()

        let deadline = Date().addingTimeInterval(10)
        while controller.speechPreviewErrorLabel.isHidden && Date() < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }

        let loc = LocalizationManager.shared
        let expectedMessage = loc.s(SpeechSynthesisFailure.secureInputActive.localizationKey)
        XCTAssertFalse(controller.speechPreviewErrorLabel.isHidden)
        XCTAssertEqual(controller.speechPreviewErrorLabel.stringValue, expectedMessage)
        XCTAssertEqual(
            try XCTUnwrap(controller.voiceSpeechPreviewButton).title,
            loc.s("prefs.voice.speech.preview")
        )
        XCTAssertFalse(hud.isVisible, "VoiceHUDPanel must stay suppressed during Preferences preview failures")
        XCTAssertTrue(announcements.contains { $0.message == expectedMessage && $0.priority == .high })
    }

    func testLocalOverrideScopePopupSelectionIncomingSyncUpdateAndClearRestore() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-local-voice-scope-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = SyncedPreferencesStore(defaults: .standard, localDirectory: tempDir)
        let mock = MockSpeechSynthesizer()
        let controller = VoicePreferencesViewController(
            speechSynthesizer: mock,
            syncedPreferencesStore: store
        )
        _ = controller.view

        VoicePreferences.speechVoiceIdentifier = "com.apple.voice.premium.en-US.Ava"
        VoicePreferences.localSpeechVoiceOverride = .systemDefault
        controller.reload()

        var notificationCount = 0
        let observer = NotificationCenter.default.addObserver(
            forName: .devTypePreferencesChanged,
            object: nil,
            queue: nil
        ) { _ in
            notificationCount += 1
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        // Picking an installed voice while a local override is active updates the local override
        // without overwriting the synced voice or emitting a sync write-back.
        controller.voiceSpeechVoicePopup.selectItem(at: 1) // Samantha
        controller.voiceSpeechVoicePopupChanged(controller.voiceSpeechVoicePopup)
        XCTAssertEqual(VoicePreferences.localSpeechVoiceOverride, .voice("com.apple.voice.en-US.Samantha"))
        XCTAssertEqual(VoicePreferences.speechVoiceIdentifier, "com.apple.voice.premium.en-US.Ava")
        XCTAssertEqual(notificationCount, 0)

        controller.voiceSpeechPreviewButtonTapped()
        XCTAssertEqual(mock.spokenUtterances.last?.configuration.voiceIdentifier, "com.apple.voice.en-US.Samantha")
        controller.stopSpeechPreview()

        // A new synced voice arriving from another Mac keeps the local override active and updates
        // the indicator so the user sees which synced voice is being overridden.
        store.applySnapshot(
            SyncedPreferencesSnapshot(speechVoiceIdentifier: "com.apple.voice.ja-JP.Kyoko"),
            persistToDisk: false
        )
        XCTAssertEqual(VoicePreferences.localSpeechVoiceOverride, .voice("com.apple.voice.en-US.Samantha"))
        XCTAssertEqual(controller.voiceSpeechVoicePopup.indexOfSelectedItem, 1)
        XCTAssertFalse(controller.voiceSpeechLocalOverrideContainer.isHidden)
        XCTAssertTrue(controller.voiceSpeechLocalOverrideLabel.stringValue.contains("Kyoko"))

        // Clearing the local override restores resolution against the synced voice immediately.
        controller.voiceSpeechClearLocalOverrideButtonTapped()
        XCTAssertNil(VoicePreferences.localSpeechVoiceOverride)
        XCTAssertEqual(VoicePreferences.speechVoiceIdentifier, "com.apple.voice.ja-JP.Kyoko")
        XCTAssertEqual(notificationCount, 0)
        XCTAssertEqual(controller.voiceSpeechVoicePopup.indexOfSelectedItem, 2)
        XCTAssertTrue(controller.voiceSpeechLocalOverrideContainer.isHidden)
        XCTAssertTrue(controller.voiceSpeechUnavailableContainer.isHidden)

        controller.voiceSpeechPreviewButtonTapped()
        XCTAssertEqual(mock.spokenUtterances.last?.configuration.voiceIdentifier, "com.apple.voice.ja-JP.Kyoko")
        controller.stopSpeechPreview()
    }

    func testLocalVoiceOverrideControlsAndAccessibilityLabelsAcrossEnglishJapaneseAndKorean() throws {
        for language in AppLanguage.concreteCases {
            LocalizationManager.shared.language = language
            let loc = LocalizationManager.shared
            let mock = MockSpeechSynthesizer()
            let controller = VoicePreferencesViewController(speechSynthesizer: mock)
            _ = controller.view

            VoicePreferences.resetAllForTesting()
            VoicePreferences.speechVoiceIdentifier = "com.apple.voice.premium.en-US.Ava"
            controller.reload()

            let useLocalButton = try XCTUnwrap(controller.voiceSpeechUseLocalDefaultButton)
            let switchAllButton = try XCTUnwrap(controller.voiceSpeechSwitchAllMacsDefaultButton)
            let clearOverrideButton = try XCTUnwrap(controller.voiceSpeechClearLocalOverrideButton)

            XCTAssertEqual(useLocalButton.title, loc.s("prefs.voice.speech.unavailable.useLocalDefault"))
            XCTAssertEqual(useLocalButton.accessibilityLabel(), loc.s("prefs.voice.speech.unavailable.useLocalDefault"))
            XCTAssertEqual(switchAllButton.title, loc.s("prefs.voice.speech.unavailable.switchAllMacs"))
            XCTAssertEqual(switchAllButton.accessibilityLabel(), loc.s("prefs.voice.speech.unavailable.switchAllMacs"))
            XCTAssertEqual(clearOverrideButton.title, loc.s("prefs.voice.speech.localOverride.clear"))
            XCTAssertEqual(clearOverrideButton.accessibilityLabel(), loc.s("prefs.voice.speech.localOverride.clear"))
            XCTAssertEqual(
                controller.voiceSpeechUnavailableLabel.stringValue,
                loc.s("prefs.voice.speech.unavailable.notice", "Ava")
            )
            XCTAssertEqual(
                controller.voiceSpeechVoicePopup.selectedItem?.title,
                loc.s("prefs.voice.speech.voice.unavailableItem", "Ava")
            )

            controller.voiceSpeechUseLocalDefaultButtonTapped()
            XCTAssertEqual(
                controller.voiceSpeechLocalOverrideLabel.stringValue,
                loc.s("prefs.voice.speech.localOverride.noticeWithSynced", "Ava")
            )
        }
    }

    func testVoiceScopeToggleCreatesLocalOverrideWithoutMutatingSyncedVoiceOrPostingNotification() {
        VoicePreferences.speechVoiceIdentifier = "com.apple.voice.en-US.Samantha"
        let mock = MockSpeechSynthesizer()
        let controller = VoicePreferencesViewController(speechSynthesizer: mock)
        _ = controller.view
        controller.reload()

        XCTAssertEqual(controller.voiceSpeechScopeControl.selectedSegment, SpeechVoiceScope.allMacs.rawValue)
        XCTAssertTrue(controller.voiceSpeechUnavailableContainer.isHidden)
        XCTAssertTrue(controller.voiceSpeechLocalOverrideContainer.isHidden)

        var notificationCount = 0
        let observer = NotificationCenter.default.addObserver(
            forName: .devTypePreferencesChanged,
            object: nil,
            queue: nil
        ) { _ in
            notificationCount += 1
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        // Switching to This Mac Only initializes localSpeechVoiceOverride from the installed synced voice
        // without modifying speechVoiceIdentifier or posting .devTypePreferencesChanged.
        controller.voiceSpeechScopeControl.selectedSegment = SpeechVoiceScope.thisMacOnly.rawValue
        controller.voiceSpeechScopeControlChanged(controller.voiceSpeechScopeControl)

        XCTAssertEqual(VoicePreferences.localSpeechVoiceOverride, .voice("com.apple.voice.en-US.Samantha"))
        XCTAssertEqual(VoicePreferences.speechVoiceIdentifier, "com.apple.voice.en-US.Samantha")
        XCTAssertEqual(notificationCount, 0)
        XCTAssertEqual(controller.voiceSpeechScopeControl.selectedSegment, SpeechVoiceScope.thisMacOnly.rawValue)
        XCTAssertEqual(
            controller.voiceSpeechVoicePopup.selectedItem?.representedObject as? String,
            "com.apple.voice.en-US.Samantha"
        )
        XCTAssertTrue(controller.voiceSpeechUnavailableContainer.isHidden)
        XCTAssertFalse(controller.voiceSpeechLocalOverrideContainer.isHidden)

        // Picking a new voice while This Mac Only is selected updates only localSpeechVoiceOverride.
        controller.voiceSpeechVoicePopup.selectItem(at: 2) // Kyoko
        controller.voiceSpeechVoicePopupChanged(controller.voiceSpeechVoicePopup)

        XCTAssertEqual(VoicePreferences.localSpeechVoiceOverride, .voice("com.apple.voice.ja-JP.Kyoko"))
        XCTAssertEqual(VoicePreferences.speechVoiceIdentifier, "com.apple.voice.en-US.Samantha")
        XCTAssertEqual(notificationCount, 0)
        XCTAssertEqual(controller.voiceSpeechScopeControl.selectedSegment, SpeechVoiceScope.thisMacOnly.rawValue)

        // Switching back to All Macs clears localSpeechVoiceOverride and restores the synced voice.
        controller.voiceSpeechScopeControl.selectedSegment = SpeechVoiceScope.allMacs.rawValue
        controller.voiceSpeechScopeControlChanged(controller.voiceSpeechScopeControl)

        XCTAssertNil(VoicePreferences.localSpeechVoiceOverride)
        XCTAssertEqual(VoicePreferences.speechVoiceIdentifier, "com.apple.voice.en-US.Samantha")
        XCTAssertEqual(notificationCount, 0)
        XCTAssertEqual(controller.voiceSpeechScopeControl.selectedSegment, SpeechVoiceScope.allMacs.rawValue)
        XCTAssertEqual(
            controller.voiceSpeechVoicePopup.selectedItem?.representedObject as? String,
            "com.apple.voice.en-US.Samantha"
        )
        XCTAssertTrue(controller.voiceSpeechUnavailableContainer.isHidden)
        XCTAssertTrue(controller.voiceSpeechLocalOverrideContainer.isHidden)
    }

    func testVoiceScopeToggleFromSystemDefaultInitializesLocalSystemDefaultAndRestoresCleanly() {
        let mock = MockSpeechSynthesizer()
        let controller = VoicePreferencesViewController(speechSynthesizer: mock)
        _ = controller.view
        controller.reload()

        var notificationCount = 0
        let observer = NotificationCenter.default.addObserver(
            forName: .devTypePreferencesChanged,
            object: nil,
            queue: nil
        ) { _ in
            notificationCount += 1
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        controller.voiceSpeechScopeControl.selectedSegment = SpeechVoiceScope.thisMacOnly.rawValue
        controller.voiceSpeechScopeControlChanged(controller.voiceSpeechScopeControl)

        XCTAssertEqual(VoicePreferences.localSpeechVoiceOverride, .systemDefault)
        XCTAssertNil(VoicePreferences.speechVoiceIdentifier)
        XCTAssertEqual(notificationCount, 0)
        XCTAssertEqual(controller.voiceSpeechVoicePopup.indexOfSelectedItem, 0)
        XCTAssertTrue(controller.voiceSpeechUnavailableContainer.isHidden)
        XCTAssertFalse(controller.voiceSpeechLocalOverrideContainer.isHidden)
        XCTAssertEqual(
            controller.voiceSpeechLocalOverrideLabel.stringValue,
            LocalizationManager.shared.s("prefs.voice.speech.localOverride.notice")
        )

        controller.voiceSpeechScopeControl.selectedSegment = SpeechVoiceScope.allMacs.rawValue
        controller.voiceSpeechScopeControlChanged(controller.voiceSpeechScopeControl)

        XCTAssertNil(VoicePreferences.localSpeechVoiceOverride)
        XCTAssertNil(VoicePreferences.speechVoiceIdentifier)
        XCTAssertEqual(notificationCount, 0)
        XCTAssertTrue(controller.voiceSpeechLocalOverrideContainer.isHidden)
        XCTAssertTrue(controller.voiceSpeechUnavailableContainer.isHidden)
    }

    func testUninstalledLocalOverrideShowsOrangeWarningBannerAndRecoveryActions() throws {
        VoicePreferences.speechVoiceIdentifier = "com.apple.voice.ja-JP.Kyoko"
        VoicePreferences.localSpeechVoiceOverride = .voice("com.apple.voice.removed.LocalGhost")

        let mock = MockSpeechSynthesizer()
        let controller = VoicePreferencesViewController(speechSynthesizer: mock)
        _ = controller.view
        controller.reload()

        let loc = LocalizationManager.shared
        let useLocalButton = try XCTUnwrap(controller.voiceSpeechUseLocalDefaultButton)
        let switchAllButton = try XCTUnwrap(controller.voiceSpeechSwitchAllMacsDefaultButton)
        let followSyncedButton = try XCTUnwrap(controller.voiceSpeechUnavailableFollowSyncedButton)

        XCTAssertEqual(controller.voiceSpeechScopeControl.selectedSegment, SpeechVoiceScope.thisMacOnly.rawValue)
        XCTAssertEqual(
            controller.voiceSpeechVoicePopup.selectedItem?.representedObject as? UnavailableSpeechVoiceMarker,
            UnavailableSpeechVoiceMarker(identifier: "com.apple.voice.removed.LocalGhost")
        )
        XCTAssertFalse(controller.voiceSpeechUnavailableContainer.isHidden)
        XCTAssertTrue(controller.voiceSpeechLocalOverrideContainer.isHidden)
        XCTAssertEqual(
            controller.voiceSpeechUnavailableLabel.stringValue,
            loc.s("prefs.voice.speech.unavailable.localNotice", "LocalGhost")
        )
        XCTAssertEqual(controller.voiceSpeechUnavailableLabel.toolTip, "com.apple.voice.removed.LocalGhost")
        XCTAssertFalse(useLocalButton.isHidden)
        XCTAssertTrue(switchAllButton.isHidden)
        XCTAssertFalse(followSyncedButton.isHidden)

        // Preview falls back to System Default when the local override voice is missing.
        controller.voiceSpeechPreviewButtonTapped()
        XCTAssertEqual(mock.spokenUtterances.count, 1)
        XCTAssertNil(mock.spokenUtterances.first?.configuration.voiceIdentifier)
        controller.stopSpeechPreview()

        var notificationCount = 0
        let observer = NotificationCenter.default.addObserver(
            forName: .devTypePreferencesChanged,
            object: nil,
            queue: nil
        ) { _ in
            notificationCount += 1
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        // Recovery 1: Use System Default on This Mac sets .systemDefault without touching synced voice.
        controller.voiceSpeechUseLocalDefaultButtonTapped()
        XCTAssertEqual(VoicePreferences.localSpeechVoiceOverride, .systemDefault)
        XCTAssertEqual(VoicePreferences.speechVoiceIdentifier, "com.apple.voice.ja-JP.Kyoko")
        XCTAssertEqual(notificationCount, 0)
        XCTAssertEqual(controller.voiceSpeechScopeControl.selectedSegment, SpeechVoiceScope.thisMacOnly.rawValue)
        XCTAssertEqual(controller.voiceSpeechVoicePopup.indexOfSelectedItem, 0)
        XCTAssertTrue(controller.voiceSpeechUnavailableContainer.isHidden)
        XCTAssertFalse(controller.voiceSpeechLocalOverrideContainer.isHidden)

        // Recovery 2: Follow Synced Voice clears localSpeechVoiceOverride and restores the synced voice.
        VoicePreferences.localSpeechVoiceOverride = .voice("com.apple.voice.removed.LocalGhost")
        controller.reload()
        XCTAssertFalse(controller.voiceSpeechUnavailableContainer.isHidden)

        controller.voiceSpeechClearLocalOverrideButtonTapped()
        XCTAssertNil(VoicePreferences.localSpeechVoiceOverride)
        XCTAssertEqual(VoicePreferences.speechVoiceIdentifier, "com.apple.voice.ja-JP.Kyoko")
        XCTAssertEqual(notificationCount, 0)
        XCTAssertEqual(controller.voiceSpeechScopeControl.selectedSegment, SpeechVoiceScope.allMacs.rawValue)
        XCTAssertEqual(
            controller.voiceSpeechVoicePopup.selectedItem?.representedObject as? String,
            "com.apple.voice.ja-JP.Kyoko"
        )
        XCTAssertTrue(controller.voiceSpeechUnavailableContainer.isHidden)
        XCTAssertTrue(controller.voiceSpeechLocalOverrideContainer.isHidden)

        // Recovery 3: Picking an installed voice updates only localSpeechVoiceOverride.
        VoicePreferences.localSpeechVoiceOverride = .voice("com.apple.voice.removed.LocalGhost")
        controller.reload()
        XCTAssertFalse(controller.voiceSpeechUnavailableContainer.isHidden)

        controller.voiceSpeechVoicePopup.selectItem(at: 1) // Samantha
        controller.voiceSpeechVoicePopupChanged(controller.voiceSpeechVoicePopup)
        XCTAssertEqual(VoicePreferences.localSpeechVoiceOverride, .voice("com.apple.voice.en-US.Samantha"))
        XCTAssertEqual(VoicePreferences.speechVoiceIdentifier, "com.apple.voice.ja-JP.Kyoko")
        XCTAssertEqual(notificationCount, 0)
        XCTAssertTrue(controller.voiceSpeechUnavailableContainer.isHidden)
        XCTAssertFalse(controller.voiceSpeechLocalOverrideContainer.isHidden)
    }

    func testUninstalledLocalOverrideFollowSyncedVoiceRevealsMissingSyncedVoiceBanner() throws {
        VoicePreferences.speechVoiceIdentifier = "com.apple.voice.removed.SyncedGhost"
        VoicePreferences.localSpeechVoiceOverride = .voice("com.apple.voice.removed.LocalGhost")

        let mock = MockSpeechSynthesizer()
        let controller = VoicePreferencesViewController(speechSynthesizer: mock)
        _ = controller.view
        controller.reload()

        let loc = LocalizationManager.shared
        let useLocalButton = try XCTUnwrap(controller.voiceSpeechUseLocalDefaultButton)
        let switchAllButton = try XCTUnwrap(controller.voiceSpeechSwitchAllMacsDefaultButton)
        let followSyncedButton = try XCTUnwrap(controller.voiceSpeechUnavailableFollowSyncedButton)

        XCTAssertEqual(controller.voiceSpeechScopeControl.selectedSegment, SpeechVoiceScope.thisMacOnly.rawValue)
        XCTAssertEqual(
            controller.voiceSpeechUnavailableLabel.stringValue,
            loc.s("prefs.voice.speech.unavailable.localNotice", "LocalGhost")
        )
        XCTAssertFalse(useLocalButton.isHidden)
        XCTAssertTrue(switchAllButton.isHidden)
        XCTAssertFalse(followSyncedButton.isHidden)

        controller.voiceSpeechClearLocalOverrideButtonTapped()

        XCTAssertNil(VoicePreferences.localSpeechVoiceOverride)
        XCTAssertEqual(VoicePreferences.speechVoiceIdentifier, "com.apple.voice.removed.SyncedGhost")
        XCTAssertEqual(controller.voiceSpeechScopeControl.selectedSegment, SpeechVoiceScope.allMacs.rawValue)
        XCTAssertFalse(controller.voiceSpeechUnavailableContainer.isHidden)
        XCTAssertTrue(controller.voiceSpeechLocalOverrideContainer.isHidden)
        XCTAssertEqual(
            controller.voiceSpeechUnavailableLabel.stringValue,
            loc.s("prefs.voice.speech.unavailable.notice", "SyncedGhost")
        )
        XCTAssertFalse(useLocalButton.isHidden)
        XCTAssertFalse(switchAllButton.isHidden)
        XCTAssertTrue(followSyncedButton.isHidden)
    }

    func testVoiceScopeAndMissingLocalOverrideLocalizationAcrossEnglishJapaneseAndKorean() throws {
        for language in AppLanguage.concreteCases {
            LocalizationManager.shared.language = language
            let loc = LocalizationManager.shared
            let mock = MockSpeechSynthesizer()
            let controller = VoicePreferencesViewController(speechSynthesizer: mock)
            _ = controller.view

            VoicePreferences.resetAllForTesting()
            VoicePreferences.speechVoiceIdentifier = "com.apple.voice.en-US.Samantha"
            VoicePreferences.localSpeechVoiceOverride = .voice("com.apple.voice.removed.LocalGhost")
            controller.reload()

            let useLocalButton = try XCTUnwrap(controller.voiceSpeechUseLocalDefaultButton)
            let switchAllButton = try XCTUnwrap(controller.voiceSpeechSwitchAllMacsDefaultButton)
            let followSyncedButton = try XCTUnwrap(controller.voiceSpeechUnavailableFollowSyncedButton)

            XCTAssertEqual(controller.voiceSpeechScopeControl.accessibilityLabel(), loc.s("prefs.voice.speech.scope"))
            XCTAssertEqual(
                controller.voiceSpeechScopeControl.label(forSegment: SpeechVoiceScope.allMacs.rawValue),
                loc.s("prefs.voice.speech.scope.allMacs")
            )
            XCTAssertEqual(
                controller.voiceSpeechScopeControl.label(forSegment: SpeechVoiceScope.thisMacOnly.rawValue),
                loc.s("prefs.voice.speech.scope.thisMacOnly")
            )
            XCTAssertEqual(
                controller.voiceSpeechUnavailableLabel.stringValue,
                loc.s("prefs.voice.speech.unavailable.localNotice", "LocalGhost")
            )
            XCTAssertEqual(followSyncedButton.title, loc.s("prefs.voice.speech.localOverride.clear"))
            XCTAssertEqual(followSyncedButton.accessibilityLabel(), loc.s("prefs.voice.speech.localOverride.clear"))
            XCTAssertFalse(useLocalButton.isHidden)
            XCTAssertTrue(switchAllButton.isHidden)
            XCTAssertFalse(followSyncedButton.isHidden)
        }
    }

    func testSpeechOutputCardHeaderSlotPreventsOverlapAt15xAndLongTitle() throws {
        let previousTextScale = DevTypeAccessibility.textScaleOverride
        defer {
            DevTypeAccessibility.textScaleOverride = previousTextScale
            ThemeEngine.shared.resetSimulation()
        }

        DevTypeAccessibility.textScaleOverride = 1.5
        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(textScale: 1.5))

        let mock = MockSpeechSynthesizer()
        let controller = VoicePreferencesViewController(speechSynthesizer: mock)
        let statusPill = PillBadgeView(
            text: LocalizationManager.shared.s("prefs.voice.speech.status.enabled"),
            tint: DevTypeTheme.statusGreen,
            showsDot: true
        )
        let toggle = NSSwitch()
        toggle.controlSize = .small
        let headerControls = NSStackView(views: [statusPill, toggle])
        headerControls.orientation = .horizontal
        headerControls.alignment = .centerY
        headerControls.spacing = 8

        let card = controller.makeCard(
            title: "Very Long Localized Speech Output Configuration Card Title That Should Never Overlap",
            symbol: "speaker.wave.2",
            trailingAccessory: headerControls
        )

        let host = NSView(frame: NSRect(x: 0, y: 0, width: 380, height: 120))
        host.addSubview(card)
        NSLayoutConstraint.activate([
            card.topAnchor.constraint(equalTo: host.topAnchor),
            card.leadingAnchor.constraint(equalTo: host.leadingAnchor),
            card.widthAnchor.constraint(equalToConstant: 380),
            card.heightAnchor.constraint(equalToConstant: 120)
        ])
        host.layoutSubtreeIfNeeded()
        card.layoutSubtreeIfNeeded()

        let badge = try XCTUnwrap(card.contentView.subviews.first { $0 is IconBadgeView })
        let headerLabel = try XCTUnwrap(card.contentView.subviews.compactMap { $0 as? NSTextField }.first)

        XCTAssertLessThanOrEqual(
            headerLabel.frame.maxX,
            headerControls.frame.minX - 7.5,
            "Card header title must not overlap trailing headerControls at 1.5x text scale"
        )
        XCTAssertLessThanOrEqual(
            headerControls.frame.maxX,
            card.contentView.bounds.maxX + 0.5,
            "headerControls must stay inside card content bounds"
        )
        XCTAssertEqual(
            headerControls.frame.midY,
            badge.frame.midY,
            accuracy: 1.0,
            "headerControls must align vertically with the header badge"
        )
    }

    func testSpeechOutputEnableSwitchAndResetPostLocalizedVoiceOverAnnouncements() {
        let previousObserver = DevTypeAccessibility.announcementObserverForTesting
        defer { DevTypeAccessibility.announcementObserverForTesting = previousObserver }

        var announcements: [(message: String, priority: NSAccessibilityPriorityLevel)] = []
        DevTypeAccessibility.announcementObserverForTesting = { message, priority in
            announcements.append((message, priority))
        }

        let mock = MockSpeechSynthesizer()
        let controller = VoicePreferencesViewController(speechSynthesizer: mock)
        _ = controller.view
        controller.reload()
        announcements.removeAll()

        let loc = LocalizationManager.shared

        controller.voiceSpeechEnabledSwitch.state = .off
        controller.voiceSpeechEnabledSwitchChanged(controller.voiceSpeechEnabledSwitch)
        XCTAssertEqual(announcements.last?.message, loc.s("prefs.voice.speech.announce.disabled"))
        XCTAssertEqual(announcements.last?.priority, .medium)

        controller.voiceSpeechEnabledSwitch.state = .on
        controller.voiceSpeechEnabledSwitchChanged(controller.voiceSpeechEnabledSwitch)
        XCTAssertEqual(announcements.last?.message, loc.s("prefs.voice.speech.announce.enabled"))
        XCTAssertEqual(announcements.last?.priority, .medium)

        controller.voiceSpeechResetButtonTapped()
        XCTAssertEqual(announcements.last?.message, loc.s("prefs.voice.speech.announce.reset"))
        XCTAssertEqual(announcements.last?.priority, .medium)

        for language in AppLanguage.concreteCases {
            let table = LocalizationManager.stringTable(for: language)
            for key in [
                "prefs.voice.speech.announce.enabled",
                "prefs.voice.speech.announce.disabled",
                "prefs.voice.speech.announce.reset"
            ] {
                let value = table[key]
                XCTAssertNotNil(value, "Missing key \(key) in \(language.rawValue)")
                XCTAssertFalse(value?.isEmpty ?? true, "Empty value for \(key) in \(language.rawValue)")
            }
        }
    }

    func testSwitchingProviderPreservesUnavailableAndLocalOverrideBannerVisibility() throws {
        VoicePreferences.speechVoiceIdentifier = "com.apple.voice.removed.Ghost"
        let mock = MockSpeechSynthesizer()
        let controller = VoicePreferencesViewController(speechSynthesizer: mock)
        defer { controller.retireLiveOperations() }
        _ = controller.view
        controller.reload()

        let pitchRow = try XCTUnwrap(controller.voiceSpeechPitchSliderRow)
        XCTAssertFalse(controller.appleSpeechControlsContainer.isHidden)
        XCTAssertFalse(pitchRow.isHidden)
        XCTAssertFalse(controller.voiceSpeechUnavailableContainer.isHidden)
        XCTAssertTrue(controller.voiceSpeechLocalOverrideContainer.isHidden)

        // Switching to Local Neural TTS hides the Apple-only container and pitch row without mutating child banners.
        controller.voiceSpeechProviderControl.selectedSegment = 1
        controller.voiceSpeechProviderControlChanged(controller.voiceSpeechProviderControl)
        XCTAssertTrue(controller.appleSpeechControlsContainer.isHidden)
        XCTAssertTrue(pitchRow.isHidden)

        // Returning to Apple Speech restores the missing-voice banner visibility.
        controller.voiceSpeechProviderControl.selectedSegment = 0
        controller.voiceSpeechProviderControlChanged(controller.voiceSpeechProviderControl)
        XCTAssertFalse(controller.appleSpeechControlsContainer.isHidden)
        XCTAssertFalse(pitchRow.isHidden)
        XCTAssertFalse(controller.voiceSpeechUnavailableContainer.isHidden)
        XCTAssertTrue(controller.voiceSpeechLocalOverrideContainer.isHidden)

        // Local override banner visibility is likewise preserved across provider switches.
        VoicePreferences.localSpeechVoiceOverride = .voice("com.apple.voice.en-US.Samantha")
        controller.reload()
        XCTAssertTrue(controller.voiceSpeechUnavailableContainer.isHidden)
        XCTAssertFalse(controller.voiceSpeechLocalOverrideContainer.isHidden)

        controller.localTTSUseProviderSwitch.state = .on
        controller.localTTSUseProviderSwitchChanged(controller.localTTSUseProviderSwitch)
        XCTAssertTrue(controller.appleSpeechControlsContainer.isHidden)
        XCTAssertTrue(pitchRow.isHidden)

        controller.localTTSUseProviderSwitch.state = .off
        controller.localTTSUseProviderSwitchChanged(controller.localTTSUseProviderSwitch)
        XCTAssertFalse(controller.appleSpeechControlsContainer.isHidden)
        XCTAssertFalse(pitchRow.isHidden)
        XCTAssertTrue(controller.voiceSpeechUnavailableContainer.isHidden)
        XCTAssertFalse(controller.voiceSpeechLocalOverrideContainer.isHidden)
    }

    func testInertAppleSpeechHandlersDoNotRestartLocalNeuralTTSPreview() async throws {
        VoicePreferences.speechSynthesisProvider = .localNeuralTTS
        let mock = MockSpeechSynthesizer()
        let controller = VoicePreferencesViewController(
            speechSynthesizer: mock,
            speechPreviewDebounceDelay: 0.02
        )
        defer { controller.retireLiveOperations() }
        _ = controller.view
        controller.reload()

        controller.voiceSpeechPreviewButtonTapped()
        XCTAssertEqual(mock.spokenUtterances.count, 1)
        XCTAssertTrue(mock.isSpeaking)

        // None of the Apple-only handlers should restart an active Local Neural TTS preview.
        controller.voiceSpeechVoicePopup.selectItem(at: 2)
        controller.voiceSpeechVoicePopupChanged(controller.voiceSpeechVoicePopup)

        controller.voiceSpeechScopeControl.selectedSegment = SpeechVoiceScope.thisMacOnly.rawValue
        controller.voiceSpeechScopeControlChanged(controller.voiceSpeechScopeControl)

        controller.voiceSpeechVoicePopup.selectItem(at: 1)
        controller.voiceSpeechVoicePopupChanged(controller.voiceSpeechVoicePopup)

        controller.voiceSpeechUseLocalDefaultButtonTapped()
        controller.voiceSpeechSwitchAllMacsDefaultButtonTapped()
        controller.voiceSpeechClearLocalOverrideButtonTapped()

        controller.voiceSpeechPitchSlider.doubleValue = 1.4
        controller.voiceSpeechPitchSliderChanged(controller.voiceSpeechPitchSlider)

        try await Task.sleep(nanoseconds: 80_000_000)

        XCTAssertEqual(
            mock.spokenUtterances.count,
            1,
            "Inert Apple-only handlers must not restart an active Local Neural TTS preview"
        )
        XCTAssertTrue(mock.isSpeaking)

        // Shared rate, volume, and provider controls must still restart active previews.
        controller.voiceSpeechRatePresetsControl.selectedSegment = 2
        controller.voiceSpeechRatePresetChanged(controller.voiceSpeechRatePresetsControl)
        XCTAssertEqual(mock.spokenUtterances.count, 2)

        controller.voiceSpeechRateSlider.doubleValue = 0.75
        controller.voiceSpeechRateSliderChanged(controller.voiceSpeechRateSlider)
        try await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertEqual(mock.spokenUtterances.count, 3)

        controller.voiceSpeechVolumeSlider.doubleValue = 0.5
        controller.voiceSpeechVolumeSliderChanged(controller.voiceSpeechVolumeSlider)
        try await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertEqual(mock.spokenUtterances.count, 4)

        controller.localTTSUseProviderSwitch.state = .off
        controller.localTTSUseProviderSwitchChanged(controller.localTTSUseProviderSwitch)
        XCTAssertEqual(mock.spokenUtterances.count, 5)

        controller.voiceSpeechProviderControl.selectedSegment = 1
        controller.voiceSpeechProviderControlChanged(controller.voiceSpeechProviderControl)
        XCTAssertEqual(mock.spokenUtterances.count, 6)
    }
}
