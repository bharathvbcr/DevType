import XCTest
@testable import ExpanderEngine

final class VoicePreferencesTests: XCTestCase {

    override func tearDown() {
        super.tearDown()
        VoicePreferences.resetAllForTesting()
    }

    func testDefaultPreferences() {
        XCTAssertEqual(VoicePreferences.tone, .natural)
        XCTAssertTrue(VoicePreferences.isAutoPunctuateEnabled)
        XCTAssertTrue(VoicePreferences.isRemoveDisfluenciesEnabled)
        XCTAssertTrue(VoicePreferences.isSoundFeedbackEnabled)
    }

    func testCustomDictionaryPersistence() {
        VoicePreferences.addDictionaryEntry(spoken: "dev type", replacement: "DevType")
        let dict = VoicePreferences.customDictionary
        XCTAssertEqual(dict["dev type"], "DevType")

        VoicePreferences.removeDictionaryEntry(spoken: "dev type")
        let dictAfter = VoicePreferences.customDictionary
        XCTAssertNil(dictAfter["dev type"])
    }

    func testTonePersistence() {
        VoicePreferences.tone = .email
        XCTAssertEqual(VoicePreferences.tone, .email)

        VoicePreferences.tone = .code
        XCTAssertEqual(VoicePreferences.tone, .code)
    }

    func testModelPersistence() {

    }

    func testRealTimeTypingPersistence() {
        XCTAssertTrue(VoicePreferences.isRealTimeTypingEnabled)

        VoicePreferences.isRealTimeTypingEnabled = false
        XCTAssertFalse(VoicePreferences.isRealTimeTypingEnabled)

        VoicePreferences.isRealTimeTypingEnabled = true
        XCTAssertTrue(VoicePreferences.isRealTimeTypingEnabled)
    }

    func testCustomVoiceTriggersPersistence() {
        let defaultTriggers = VoicePreferences.customVoiceTriggers
        XCTAssertEqual(defaultTriggers["rephrase"], "paraphrase")
        XCTAssertEqual(defaultTriggers["explain code"], "explaincode")
        XCTAssertEqual(defaultTriggers["to json"], "tojson")

        VoicePreferences.addVoiceTrigger(phrase: "refactor", action: "fixcode")
        XCTAssertEqual(VoicePreferences.customVoiceTriggers["refactor"], "fixcode")

        VoicePreferences.removeVoiceTrigger(phrase: "refactor")
        XCTAssertNil(VoicePreferences.customVoiceTriggers["refactor"])
    }

    func testSpeechOutputDefaults() {
        VoicePreferences.resetAllForTesting()

        XCTAssertNil(VoicePreferences.speechVoiceIdentifier)
        XCTAssertEqual(VoicePreferences.speechRate, VoicePreferences.defaultSpeechRate, accuracy: 0.0001)
        XCTAssertEqual(VoicePreferences.speechPitch, VoicePreferences.defaultSpeechPitch, accuracy: 0.0001)
        XCTAssertEqual(VoicePreferences.speechVolume, VoicePreferences.defaultSpeechVolume, accuracy: 0.0001)
    }

    func testSpeechOutputPersistenceAndClamping() {
        VoicePreferences.speechVoiceIdentifier = "  com.apple.voice.compact.en-US.Samantha  "
        XCTAssertEqual(VoicePreferences.speechVoiceIdentifier, "com.apple.voice.compact.en-US.Samantha")

        VoicePreferences.speechVoiceIdentifier = "   "
        XCTAssertNil(VoicePreferences.speechVoiceIdentifier)
        XCTAssertNil(UserDefaults.standard.object(forKey: VoicePreferences.speechVoiceIdentifierKey))

        VoicePreferences.speechRate = -5.0
        XCTAssertEqual(VoicePreferences.speechRate, VoicePreferences.speechRateRange.lowerBound, accuracy: 0.0001)
        VoicePreferences.speechRate = 99.0
        XCTAssertEqual(VoicePreferences.speechRate, VoicePreferences.speechRateRange.upperBound, accuracy: 0.0001)
        VoicePreferences.speechRate = .nan
        XCTAssertEqual(VoicePreferences.speechRate, VoicePreferences.defaultSpeechRate, accuracy: 0.0001)
        VoicePreferences.speechRate = 0.65
        XCTAssertEqual(VoicePreferences.speechRate, 0.65, accuracy: 0.0001)

        VoicePreferences.speechPitch = 0.1
        XCTAssertEqual(VoicePreferences.speechPitch, VoicePreferences.speechPitchRange.lowerBound, accuracy: 0.0001)
        VoicePreferences.speechPitch = 5.0
        XCTAssertEqual(VoicePreferences.speechPitch, VoicePreferences.speechPitchRange.upperBound, accuracy: 0.0001)
        VoicePreferences.speechPitch = .infinity
        XCTAssertEqual(VoicePreferences.speechPitch, VoicePreferences.defaultSpeechPitch, accuracy: 0.0001)
        VoicePreferences.speechPitch = 1.25
        XCTAssertEqual(VoicePreferences.speechPitch, 1.25, accuracy: 0.0001)

        VoicePreferences.speechVolume = -1.0
        XCTAssertEqual(VoicePreferences.speechVolume, VoicePreferences.speechVolumeRange.lowerBound, accuracy: 0.0001)
        VoicePreferences.speechVolume = 2.5
        XCTAssertEqual(VoicePreferences.speechVolume, VoicePreferences.speechVolumeRange.upperBound, accuracy: 0.0001)
        VoicePreferences.speechVolume = -.infinity
        XCTAssertEqual(VoicePreferences.speechVolume, VoicePreferences.defaultSpeechVolume, accuracy: 0.0001)
        VoicePreferences.speechVolume = 0.8
        XCTAssertEqual(VoicePreferences.speechVolume, 0.8, accuracy: 0.0001)

        // Externally written out-of-range defaults are still clamped on read.
        UserDefaults.standard.set(Float(42.0), forKey: VoicePreferences.speechRateKey)
        UserDefaults.standard.set(Float(0.05), forKey: VoicePreferences.speechPitchKey)
        UserDefaults.standard.set(Float(3.0), forKey: VoicePreferences.speechVolumeKey)
        XCTAssertEqual(VoicePreferences.speechRate, VoicePreferences.speechRateRange.upperBound, accuracy: 0.0001)
        XCTAssertEqual(VoicePreferences.speechPitch, VoicePreferences.speechPitchRange.lowerBound, accuracy: 0.0001)
        XCTAssertEqual(VoicePreferences.speechVolume, VoicePreferences.speechVolumeRange.upperBound, accuracy: 0.0001)
    }

    func testResetAllForTestingClearsAllSpeechOutputKeys() {
        VoicePreferences.speechVoiceIdentifier = "com.apple.voice.compact.en-US.Samantha"
        VoicePreferences.speechRate = 0.72
        VoicePreferences.speechPitch = 1.35
        VoicePreferences.speechVolume = 0.45

        VoicePreferences.resetAllForTesting()

        XCTAssertNil(UserDefaults.standard.object(forKey: VoicePreferences.speechVoiceIdentifierKey))
        XCTAssertNil(UserDefaults.standard.object(forKey: VoicePreferences.speechRateKey))
        XCTAssertNil(UserDefaults.standard.object(forKey: VoicePreferences.speechPitchKey))
        XCTAssertNil(UserDefaults.standard.object(forKey: VoicePreferences.speechVolumeKey))
        XCTAssertNil(VoicePreferences.speechVoiceIdentifier)
        XCTAssertEqual(VoicePreferences.speechRate, VoicePreferences.defaultSpeechRate, accuracy: 0.0001)
        XCTAssertEqual(VoicePreferences.speechPitch, VoicePreferences.defaultSpeechPitch, accuracy: 0.0001)
        XCTAssertEqual(VoicePreferences.speechVolume, VoicePreferences.defaultSpeechVolume, accuracy: 0.0001)
    }

    func testSpeechOutputConfigurationClampsAndResolvesMissingVoice() {
        let config = SpeechOutputConfiguration(
            voiceIdentifier: "com.example.missing",
            rate: 10.0,
            pitch: 0.1,
            volume: -2.0
        )
        XCTAssertEqual(config.rate, VoicePreferences.speechRateRange.upperBound, accuracy: 0.0001)
        XCTAssertEqual(config.pitch, VoicePreferences.speechPitchRange.lowerBound, accuracy: 0.0001)
        XCTAssertEqual(config.volume, VoicePreferences.speechVolumeRange.lowerBound, accuracy: 0.0001)

        final class StubSynthesizer: SpeechSynthesizing {
            var isSpeaking: Bool = false
            var onSpeakingStateChanged: ((Bool) -> Void)?
            let voices: [SpeechVoiceDescriptor]
            init(voices: [SpeechVoiceDescriptor]) { self.voices = voices }
            func availableVoices() -> [SpeechVoiceDescriptor] { voices }
            func speak(_ text: String, configuration: SpeechOutputConfiguration) -> Bool { true }
            func stop() { isSpeaking = false }
        }

        let voices = [
            SpeechVoiceDescriptor(identifier: "com.apple.voice.en", name: "Samantha", language: "en-US"),
            SpeechVoiceDescriptor(identifier: "com.apple.voice.ja", name: "Kyoko", language: "ja-JP")
        ]
        let synth = StubSynthesizer(voices: voices)
        XCTAssertEqual(synth.resolveVoiceIdentifier("com.apple.voice.ja", in: voices), "com.apple.voice.ja")
        XCTAssertNil(synth.resolveVoiceIdentifier("com.apple.voice.removed", in: voices))
        XCTAssertNil(synth.resolveVoiceIdentifier("  ", in: voices))
        XCTAssertNil(synth.resolveVoiceIdentifier(nil, in: voices))
    }
}
