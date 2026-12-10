import XCTest
@testable import ExpanderEngine

final class VoiceSpeechPreferencesTests: XCTestCase {

    override func setUp() {
        super.setUp()
        VoicePreferences.resetAllForTesting()
    }

    override func tearDown() {
        VoicePreferences.resetAllForTesting()
        super.tearDown()
    }

    func testSpeechOutputDefaults() {
        XCTAssertNil(VoicePreferences.speechVoiceIdentifier)
        XCTAssertEqual(VoicePreferences.speechRate, VoicePreferences.defaultSpeechRate, accuracy: 0.0001)
        XCTAssertEqual(VoicePreferences.speechPitch, VoicePreferences.defaultSpeechPitch, accuracy: 0.0001)
        XCTAssertEqual(VoicePreferences.speechVolume, VoicePreferences.defaultSpeechVolume, accuracy: 0.0001)
    }

    func testSpeechOutputPersistenceAndReset() {
        VoicePreferences.speechVoiceIdentifier = "  com.apple.voice.compact.en-US.Samantha  "
        VoicePreferences.speechRate = 0.75
        VoicePreferences.speechPitch = 1.25
        VoicePreferences.speechVolume = 0.6

        XCTAssertEqual(VoicePreferences.speechVoiceIdentifier, "com.apple.voice.compact.en-US.Samantha")
        XCTAssertEqual(VoicePreferences.speechRate, 0.75, accuracy: 0.0001)
        XCTAssertEqual(VoicePreferences.speechPitch, 1.25, accuracy: 0.0001)
        XCTAssertEqual(VoicePreferences.speechVolume, 0.6, accuracy: 0.0001)

        // Blank voice identifier normalizes back to System Default (nil).
        VoicePreferences.speechVoiceIdentifier = "   "
        XCTAssertNil(VoicePreferences.speechVoiceIdentifier)
        XCTAssertNil(UserDefaults.standard.object(forKey: VoicePreferences.speechVoiceIdentifierKey))

        VoicePreferences.speechVoiceIdentifier = "com.apple.voice.compact.en-US.Samantha"
        VoicePreferences.resetSpeechOutputToDefaults()
        XCTAssertNil(VoicePreferences.speechVoiceIdentifier)
        XCTAssertEqual(VoicePreferences.speechRate, VoicePreferences.defaultSpeechRate, accuracy: 0.0001)
        XCTAssertEqual(VoicePreferences.speechPitch, VoicePreferences.defaultSpeechPitch, accuracy: 0.0001)
        XCTAssertEqual(VoicePreferences.speechVolume, VoicePreferences.defaultSpeechVolume, accuracy: 0.0001)
    }

    func testSpeechOutputClampsOutOfRangeAndNonFiniteValues() {
        VoicePreferences.speechRate = -2.0
        XCTAssertEqual(VoicePreferences.speechRate, VoicePreferences.speechRateRange.lowerBound, accuracy: 0.0001)
        VoicePreferences.speechRate = 9.0
        XCTAssertEqual(VoicePreferences.speechRate, VoicePreferences.speechRateRange.upperBound, accuracy: 0.0001)
        VoicePreferences.speechRate = .nan
        XCTAssertEqual(VoicePreferences.speechRate, VoicePreferences.defaultSpeechRate, accuracy: 0.0001)

        VoicePreferences.speechPitch = 0.1
        XCTAssertEqual(VoicePreferences.speechPitch, VoicePreferences.speechPitchRange.lowerBound, accuracy: 0.0001)
        VoicePreferences.speechPitch = 5.0
        XCTAssertEqual(VoicePreferences.speechPitch, VoicePreferences.speechPitchRange.upperBound, accuracy: 0.0001)
        VoicePreferences.speechPitch = .infinity
        XCTAssertEqual(VoicePreferences.speechPitch, VoicePreferences.defaultSpeechPitch, accuracy: 0.0001)

        VoicePreferences.speechVolume = -0.5
        XCTAssertEqual(VoicePreferences.speechVolume, VoicePreferences.speechVolumeRange.lowerBound, accuracy: 0.0001)
        VoicePreferences.speechVolume = 2.5
        XCTAssertEqual(VoicePreferences.speechVolume, VoicePreferences.speechVolumeRange.upperBound, accuracy: 0.0001)
        VoicePreferences.speechVolume = -.infinity
        XCTAssertEqual(VoicePreferences.speechVolume, VoicePreferences.defaultSpeechVolume, accuracy: 0.0001)

        // Raw out-of-range and malformed values written directly to UserDefaults clamp/heal on read.
        UserDefaults.standard.set(Float(100.0), forKey: VoicePreferences.speechRateKey)
        UserDefaults.standard.set(Float(-5.0), forKey: VoicePreferences.speechPitchKey)
        UserDefaults.standard.set("not-a-number", forKey: VoicePreferences.speechVolumeKey)

        XCTAssertEqual(VoicePreferences.speechRate, VoicePreferences.speechRateRange.upperBound, accuracy: 0.0001)
        XCTAssertEqual(VoicePreferences.speechPitch, VoicePreferences.speechPitchRange.lowerBound, accuracy: 0.0001)
        XCTAssertEqual(VoicePreferences.speechVolume, VoicePreferences.defaultSpeechVolume, accuracy: 0.0001)
    }

    func testResetAllForTestingClearsAllSpeechOutputKeys() {
        VoicePreferences.speechVoiceIdentifier = "com.apple.voice.compact.en-US.Samantha"
        VoicePreferences.speechRate = 0.8
        VoicePreferences.speechPitch = 1.4
        VoicePreferences.speechVolume = 0.4

        VoicePreferences.resetAllForTesting()

        XCTAssertNil(UserDefaults.standard.object(forKey: VoicePreferences.speechVoiceIdentifierKey))
        XCTAssertNil(UserDefaults.standard.object(forKey: VoicePreferences.speechRateKey))
        XCTAssertNil(UserDefaults.standard.object(forKey: VoicePreferences.speechPitchKey))
        XCTAssertNil(UserDefaults.standard.object(forKey: VoicePreferences.speechVolumeKey))
    }

    func testSpeechOutputConfigurationSanitizesInputs() {
        let config = SpeechOutputConfiguration(
            voiceIdentifier: "   ",
            rate: 99.0,
            pitch: 0.0,
            volume: -1.0
        )

        XCTAssertNil(config.voiceIdentifier)
        XCTAssertEqual(config.rate, VoicePreferences.speechRateRange.upperBound, accuracy: 0.0001)
        XCTAssertEqual(config.pitch, VoicePreferences.speechPitchRange.lowerBound, accuracy: 0.0001)
        XCTAssertEqual(config.volume, VoicePreferences.speechVolumeRange.lowerBound, accuracy: 0.0001)
    }

    @MainActor
    func testPreviewServiceEnumeratesDeterministicallyAndFallsBackWhenVoiceIsMissing() {
        let sam = SpeechVoiceDescriptor(
            identifier: "com.apple.voice.compact.en-US.Samantha",
            name: "Samantha",
            language: "en-US"
        )
        let alex = SpeechVoiceDescriptor(
            identifier: "com.apple.voice.compact.en-US.Alex",
            name: "Alex",
            language: "en-US"
        )
        let service = SpeechOutputPreviewService(voiceProvider: { [sam, alex] })

        XCTAssertEqual(service.availableVoices(), [alex, sam])
        XCTAssertEqual(service.resolvedVoice(for: sam.identifier), sam)
        XCTAssertNil(service.resolvedVoice(for: nil))
        XCTAssertNil(service.resolvedVoice(for: ""))
        XCTAssertNil(
            service.resolvedVoice(for: "com.apple.voice.deleted.RemovedVoice"),
            "An uninstalled voice identifier must fall back to System Default (nil)."
        )
    }

    func testSpeechOutputLocalizationKeysExistAcrossEnglishJapaneseAndKorean() {
        let requiredKeys = [
            "prefs.voice.speech.row",
            "prefs.voice.speech.configure",
            "prefs.voice.speech.configure.ax",
            "prefs.voice.speech.summary",
            "prefs.voice.speech.popover.title",
            "prefs.voice.speech.popover.subtitle",
            "prefs.voice.speech.voice",
            "prefs.voice.speech.voice.systemDefault",
            "prefs.voice.speech.rate",
            "prefs.voice.speech.pitch",
            "prefs.voice.speech.volume",
            "prefs.voice.speech.preview",
            "prefs.voice.speech.stop",
            "prefs.voice.speech.reset",
            "prefs.voice.speech.sampleText"
        ]

        for language in AppLanguage.concreteCases {
            let table = LocalizationManager.stringTable(for: language)
            for key in requiredKeys {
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
