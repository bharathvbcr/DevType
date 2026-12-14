import AppKit
import ExpanderEngine
import XCTest
@testable import DevTypeAppCore

private final class MockSpeechSynthesizer: SpeechSynthesizing {
    var voices: [SpeechVoiceDescriptor]
    private(set) var isSpeaking: Bool = false
    var onSpeakingStateChanged: ((Bool) -> Void)?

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
        return true
    }

    func stop() {
        stopCallCount += 1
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

    func testVoicePopupFallsBackToSystemDefaultWhenStoredVoiceIsMissing() {
        VoicePreferences.speechVoiceIdentifier = "com.apple.voice.removed.Ghost"
        let mock = MockSpeechSynthesizer()
        let controller = VoicePreferencesViewController(speechSynthesizer: mock)
        _ = controller.view
        controller.reload()

        XCTAssertEqual(controller.voiceSpeechVoicePopup.indexOfSelectedItem, 0)
        XCTAssertNil(controller.voiceSpeechVoicePopup.selectedItem?.representedObject)

        controller.voiceSpeechPreviewButtonTapped()

        XCTAssertEqual(mock.spokenUtterances.count, 1)
        XCTAssertNil(mock.spokenUtterances[0].configuration.voiceIdentifier)
        XCTAssertTrue(mock.isSpeaking)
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
        XCTAssertEqual(controller.voiceSpeechRatePresetsControl.selectedSegment, 3)

        controller.voiceSpeechPitchSlider.doubleValue = 1.5
        controller.voiceSpeechPitchSliderChanged(controller.voiceSpeechPitchSlider)
        XCTAssertEqual(VoicePreferences.speechPitch, 1.5, accuracy: 0.001)
        XCTAssertEqual(controller.voiceSpeechPitchValueLabel.stringValue, "1.50x")

        controller.voiceSpeechVolumeSlider.doubleValue = 0.4
        controller.voiceSpeechVolumeSliderChanged(controller.voiceSpeechVolumeSlider)
        XCTAssertEqual(VoicePreferences.speechVolume, 0.4, accuracy: 0.001)
        XCTAssertEqual(controller.voiceSpeechVolumeValueLabel.stringValue, "40%")

        // Reopening Preferences restores the persisted selections.
        let reopened = VoicePreferencesViewController(speechSynthesizer: mock)
        _ = reopened.view
        reopened.reload()
        XCTAssertEqual(reopened.voiceSpeechVoicePopup.indexOfSelectedItem, 2)
        XCTAssertEqual(reopened.voiceSpeechRateSlider.doubleValue, 0.75, accuracy: 0.001)
        XCTAssertEqual(reopened.voiceSpeechPitchSlider.doubleValue, 1.5, accuracy: 0.001)
        XCTAssertEqual(reopened.voiceSpeechVolumeSlider.doubleValue, 0.4, accuracy: 0.001)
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
            controller.voiceSpeechRatePresetsControl.accessibilityLabel(),
            LocalizationManager.shared.s("prefs.voice.speech.ratePresets")
        )
        XCTAssertEqual(
            controller.voiceSpeechRateSlider.accessibilityLabel(),
            LocalizationManager.shared.s("prefs.voice.speech.rate")
        )
        XCTAssertEqual(
            controller.voiceSpeechPitchSlider.accessibilityLabel(),
            LocalizationManager.shared.s("prefs.voice.speech.pitch")
        )
        XCTAssertEqual(
            controller.voiceSpeechVolumeSlider.accessibilityLabel(),
            LocalizationManager.shared.s("prefs.voice.speech.volume")
        )
        XCTAssertEqual(
            try XCTUnwrap(controller.voiceSpeechPreviewButton).accessibilityLabel(),
            LocalizationManager.shared.s("prefs.voice.speech.preview")
        )
        XCTAssertEqual(
            try XCTUnwrap(controller.voiceSpeechResetButton).accessibilityLabel(),
            LocalizationManager.shared.s("prefs.voice.speech.reset")
        )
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
}
