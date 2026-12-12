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
        XCTAssertEqual(controller.voiceSpeechRateValueLabel.stringValue, "75%")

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
            controller.voiceSpeechVoicePopup.accessibilityLabel(),
            LocalizationManager.shared.s("prefs.voice.speech.voice")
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

    func testSpeechOutputLocalizationKeysExistAcrossEnglishJapaneseAndKorean() {
        let expectedKeys = [
            "prefs.tab.voice.subtitle",
            "prefs.voice.speech.card",
            "prefs.voice.speech.hint",
            "prefs.voice.speech.voice",
            "prefs.voice.speech.voice.systemDefault",
            "prefs.voice.speech.rate",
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
}
