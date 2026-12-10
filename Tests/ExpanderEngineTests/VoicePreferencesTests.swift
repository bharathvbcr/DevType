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

    func testTriggerPresetAndActivationModeDefaultsAndPersistence() {
        XCTAssertEqual(VoicePreferences.triggerPreset, .rightOption)
        XCTAssertEqual(VoicePreferences.activationMode, .hold)
        XCTAssertTrue(VoicePreferences.triggerPreset.isSingleModifierPreset)

        VoicePreferences.triggerPreset = .fn
        VoicePreferences.activationMode = .toggle
        XCTAssertEqual(VoicePreferences.triggerPreset, .fn)
        XCTAssertEqual(VoicePreferences.activationMode, .toggle)

        VoicePreferences.triggerPreset = .customChord
        XCTAssertFalse(VoicePreferences.triggerPreset.isSingleModifierPreset)

        VoicePreferences.resetTriggerPreferences()
        XCTAssertEqual(VoicePreferences.triggerPreset, .rightOption)
        XCTAssertEqual(VoicePreferences.activationMode, .hold)
    }

    func testLegacyStoredCustomChordDefaultsPresetToCustomChord() {
        UserDefaults.standard.set(Data([0x01]), forKey: VoicePreferences.pushToTalkShortcutKey)
        XCTAssertEqual(VoicePreferences.triggerPreset, .customChord)

        VoicePreferences.triggerPreset = .leftOption
        XCTAssertEqual(VoicePreferences.triggerPreset, .leftOption)
    }
}
