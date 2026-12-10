import AVFoundation
import XCTest
@testable import ExpanderEngine

final class SpeechPreferencesTests: XCTestCase {

    override func setUp() {
        super.setUp()
        SpeechPreferences.resetAllForTesting()
    }

    override func tearDown() {
        SpeechPreferences.resetAllForTesting()
        VoicePreferences.resetAllForTesting()
        super.tearDown()
    }

    func testDefaultValues() {
        XCTAssertNil(SpeechPreferences.voiceIdentifier)
        XCTAssertNil(SpeechPreferences.localeFilter)
        XCTAssertEqual(SpeechPreferences.speakingRate, SpeechPreferences.defaultSpeakingRate, accuracy: 0.0001)
        XCTAssertEqual(SpeechPreferences.pitchMultiplier, SpeechPreferences.defaultPitchMultiplier, accuracy: 0.0001)
        XCTAssertEqual(SpeechPreferences.volume, SpeechPreferences.defaultVolume, accuracy: 0.0001)
    }

    func testPersistenceRoundTrip() {
        SpeechPreferences.voiceIdentifier = "com.apple.voice.compact.en-US.Samantha"
        SpeechPreferences.localeFilter = "en-US"
        SpeechPreferences.speakingRate = 0.65
        SpeechPreferences.pitchMultiplier = 1.25
        SpeechPreferences.volume = 0.75

        XCTAssertEqual(SpeechPreferences.voiceIdentifier, "com.apple.voice.compact.en-US.Samantha")
        XCTAssertEqual(SpeechPreferences.localeFilter, "en-US")
        XCTAssertEqual(SpeechPreferences.speakingRate, 0.65, accuracy: 0.0001)
        XCTAssertEqual(SpeechPreferences.pitchMultiplier, 1.25, accuracy: 0.0001)
        XCTAssertEqual(SpeechPreferences.volume, 0.75, accuracy: 0.0001)
    }

    func testClampingOutOfRangeAndNonFiniteValues() {
        SpeechPreferences.speakingRate = -10.0
        XCTAssertEqual(SpeechPreferences.speakingRate, SpeechPreferences.minimumSpeakingRate, accuracy: 0.0001)

        SpeechPreferences.speakingRate = 42.0
        XCTAssertEqual(SpeechPreferences.speakingRate, SpeechPreferences.maximumSpeakingRate, accuracy: 0.0001)

        SpeechPreferences.speakingRate = .nan
        XCTAssertEqual(SpeechPreferences.speakingRate, SpeechPreferences.defaultSpeakingRate, accuracy: 0.0001)

        SpeechPreferences.pitchMultiplier = 0.1
        XCTAssertEqual(SpeechPreferences.pitchMultiplier, SpeechPreferences.minimumPitchMultiplier, accuracy: 0.0001)

        SpeechPreferences.pitchMultiplier = 9.0
        XCTAssertEqual(SpeechPreferences.pitchMultiplier, SpeechPreferences.maximumPitchMultiplier, accuracy: 0.0001)

        SpeechPreferences.pitchMultiplier = .infinity
        XCTAssertEqual(SpeechPreferences.pitchMultiplier, SpeechPreferences.defaultPitchMultiplier, accuracy: 0.0001)

        SpeechPreferences.volume = -1.0
        XCTAssertEqual(SpeechPreferences.volume, SpeechPreferences.minimumVolume, accuracy: 0.0001)

        SpeechPreferences.volume = 5.0
        XCTAssertEqual(SpeechPreferences.volume, SpeechPreferences.maximumVolume, accuracy: 0.0001)

        // Direct external UserDefaults writes are also clamped on read.
        UserDefaults.standard.set(Float(99.0), forKey: SpeechPreferences.pitchMultiplierKey)
        XCTAssertEqual(SpeechPreferences.pitchMultiplier, SpeechPreferences.maximumPitchMultiplier, accuracy: 0.0001)

        UserDefaults.standard.set(Float(-3.0), forKey: SpeechPreferences.volumeKey)
        XCTAssertEqual(SpeechPreferences.volume, SpeechPreferences.minimumVolume, accuracy: 0.0001)
    }

    func testBlankVoiceAndLocaleNormalizeToNil() {
        SpeechPreferences.voiceIdentifier = "   \n  "
        SpeechPreferences.localeFilter = ""
        XCTAssertNil(SpeechPreferences.voiceIdentifier)
        XCTAssertNil(SpeechPreferences.localeFilter)
        XCTAssertNil(UserDefaults.standard.object(forKey: SpeechPreferences.voiceIdentifierKey))
        XCTAssertNil(UserDefaults.standard.object(forKey: SpeechPreferences.localeFilterKey))
    }

    func testResetCadenceLeavesVoiceAndLocaleIntact() {
        SpeechPreferences.voiceIdentifier = "com.apple.voice.compact.ja-JP.Kyoko"
        SpeechPreferences.localeFilter = "ja-JP"
        SpeechPreferences.speakingRate = 0.8
        SpeechPreferences.pitchMultiplier = 1.6
        SpeechPreferences.volume = 0.4

        SpeechPreferences.resetCadenceToDefaults()

        XCTAssertEqual(SpeechPreferences.voiceIdentifier, "com.apple.voice.compact.ja-JP.Kyoko")
        XCTAssertEqual(SpeechPreferences.localeFilter, "ja-JP")
        XCTAssertEqual(SpeechPreferences.speakingRate, SpeechPreferences.defaultSpeakingRate, accuracy: 0.0001)
        XCTAssertEqual(SpeechPreferences.pitchMultiplier, SpeechPreferences.defaultPitchMultiplier, accuracy: 0.0001)
        XCTAssertEqual(SpeechPreferences.volume, SpeechPreferences.defaultVolume, accuracy: 0.0001)
    }

    func testResetAllForTestingClearsSpeechKeysWithoutTouchingVoiceDictationKeys() {
        VoicePreferences.tone = .code
        VoicePreferences.isAutoPunctuateEnabled = false

        SpeechPreferences.voiceIdentifier = "com.apple.voice.compact.ko-KR.Yuna"
        SpeechPreferences.localeFilter = "ko-KR"
        SpeechPreferences.speakingRate = 0.7
        SpeechPreferences.pitchMultiplier = 1.4
        SpeechPreferences.volume = 0.5

        SpeechPreferences.resetAllForTesting()

        for key in SpeechPreferences.allKeys {
            XCTAssertNil(UserDefaults.standard.object(forKey: key), "Expected \(key) to be cleared")
        }
        XCTAssertEqual(VoicePreferences.tone, .code, "Speech reset must not clear dictation preferences")
        XCTAssertFalse(VoicePreferences.isAutoPunctuateEnabled, "Speech reset must not clear dictation preferences")
    }

    func testLocalSpeechServiceLocaleFilteringAndMissingVoiceFallback() {
        let voices = [
            SpeechVoiceDescriptor(identifier: "v.en.samantha", name: "Samantha", language: "en-US"),
            SpeechVoiceDescriptor(identifier: "v.en.alex", name: "Alex", language: "en-US", quality: .enhanced),
            SpeechVoiceDescriptor(identifier: "v.ja.kyoko", name: "Kyoko", language: "ja-JP"),
            SpeechVoiceDescriptor(identifier: "v.ko.yuna", name: "Yuna", language: "ko-KR")
        ]
        var providerCalls = 0
        let service = LocalSpeechSynthesisService(voiceProvider: {
            providerCalls += 1
            return voices
        })

        // Constructing the service must not eagerly enumerate voices.
        XCTAssertEqual(providerCalls, 0)

        XCTAssertEqual(service.availableLocales(), ["en-US", "ja-JP", "ko-KR"])
        XCTAssertEqual(
            service.voices(matchingLocale: "en-US").map(\.identifier),
            ["v.en.alex", "v.en.samantha"]
        )
        XCTAssertEqual(
            service.voices(matchingLocale: "ja").map(\.identifier),
            ["v.ja.kyoko"]
        )
        XCTAssertEqual(
            service.voices(matchingLocale: nil).map(\.identifier),
            ["v.en.alex", "v.ja.kyoko", "v.en.samantha", "v.ko.yuna"]
        )

        XCTAssertEqual(service.resolvedVoiceIdentifier(for: "v.ja.kyoko"), "v.ja.kyoko")
        XCTAssertNil(
            service.resolvedVoiceIdentifier(for: "com.apple.voice.missing.deleted"),
            "A missing saved voice identifier must fall back to System Default (nil)"
        )
        XCTAssertNil(service.resolvedVoiceIdentifier(for: nil))
    }
}
