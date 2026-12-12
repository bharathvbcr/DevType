import XCTest
@testable import ExpanderEngine

final class VoicePreferencesTests: XCTestCase {

    override func tearDown() {
        super.tearDown()
        VoicePreferences.resetAllForTesting()
    }

    func testDefaultPreferences() {
        XCTAssertEqual(VoicePreferences.tone, .natural)
        XCTAssertEqual(VoicePreferences.activationMode, .hybrid)
        XCTAssertTrue(VoicePreferences.isAutoPunctuateEnabled)
        XCTAssertTrue(VoicePreferences.isRemoveDisfluenciesEnabled)
        XCTAssertTrue(VoicePreferences.isSoundFeedbackEnabled)
    }

    func testActivationModePersistence() {
        VoicePreferences.activationMode = .holdToTalk
        XCTAssertEqual(VoicePreferences.activationMode, .holdToTalk)

        VoicePreferences.activationMode = .toggle
        XCTAssertEqual(VoicePreferences.activationMode, .toggle)

        VoicePreferences.activationMode = .hybrid
        XCTAssertEqual(VoicePreferences.activationMode, .hybrid)

        VoicePreferences.resetAllForTesting()
        XCTAssertEqual(VoicePreferences.activationMode, .hybrid)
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

    func testEffectiveToneCategoryPrecedence() {
        // 1. Default `.natural` tone falls back to bundle ID category mapping.
        VoicePreferences.tone = .natural
        XCTAssertEqual(VoicePreferences.effectiveToneCategory(forBundleID: "com.apple.mail"), .email)
        XCTAssertEqual(VoicePreferences.effectiveToneCategory(forBundleID: "com.microsoft.VSCode"), .code)
        XCTAssertEqual(VoicePreferences.effectiveToneCategory(forBundleID: "com.example.Unknown"), .neutral)

        // 2. Non-natural global Output Tone overrides bundle ID default when no per-app override exists.
        VoicePreferences.tone = .code
        XCTAssertEqual(VoicePreferences.effectiveToneCategory(forBundleID: "com.apple.mail"), .code)
        XCTAssertEqual(VoicePreferences.effectiveToneCategory(forBundleID: "com.example.Unknown"), .code)

        VoicePreferences.tone = .chat
        XCTAssertEqual(VoicePreferences.effectiveToneCategory(forBundleID: "com.apple.mail"), .personalChat)

        VoicePreferences.tone = .email
        XCTAssertEqual(VoicePreferences.effectiveToneCategory(forBundleID: "com.microsoft.VSCode"), .email)

        VoicePreferences.tone = .verbatim
        XCTAssertEqual(VoicePreferences.effectiveToneCategory(forBundleID: "com.apple.mail"), .neutral)

        // 3. Per-app override takes precedence over both global Output Tone and bundle ID default.
        VoicePreferences.tone = .code
        VoicePreferences.setPerAppToneOverride(.email, forBundleID: "com.example.Unknown")
        XCTAssertEqual(VoicePreferences.effectiveToneCategory(forBundleID: "com.example.Unknown"), .email)

        VoicePreferences.setPerAppToneOverride(.workChat, forBundleID: "com.apple.mail")
        XCTAssertEqual(VoicePreferences.effectiveToneCategory(forBundleID: "com.apple.mail"), .workChat)
    }

    func testPerAppToneOverrideTrimsAndIgnoresBlankBundleIDs() {
        VoicePreferences.setPerAppToneOverride(.code, forBundleID: "  com.apple.Notes  ")
        XCTAssertEqual(VoicePreferences.perAppToneOverrides["com.apple.Notes"], ToneCategory.code.rawValue)

        VoicePreferences.setPerAppToneOverride(.email, forBundleID: "   \n  ")
        XCTAssertEqual(VoicePreferences.perAppToneOverrides.count, 1)

        VoicePreferences.removePerAppToneOverride(forBundleID: "  com.apple.Notes ")
        XCTAssertNil(VoicePreferences.perAppToneOverrides["com.apple.Notes"])
    }

    func testVerbatimToneAndToggleOverridePerAppRulesToExactPolicy() {
        VoicePreferences.setPerAppToneOverride(.email, forBundleID: "com.apple.mail")

        // Explicit Verbatim Mode toggle forces `.exact` policy regardless of per-app override.
        VoicePreferences.isVerbatimModeEnabled = true
        VoicePreferences.tone = .email
        let toggleSnapshot = VoiceSessionSnapshotFactory.make(
            bundleIdentifier: "com.apple.mail",
            processIdentifier: 42,
            generation: SessionGeneration(rawValue: 1),
            engine: .appleSpeech
        )
        XCTAssertEqual(toggleSnapshot.toneCategory, .email)
        XCTAssertEqual(toggleSnapshot.correctionPolicy.tone, .exact)
        XCTAssertFalse(toggleSnapshot.correctionPolicy.allowDisfluencyRemoval)
        XCTAssertFalse(toggleSnapshot.correctionPolicy.allowSpokenPunctuation)

        // Output Tone `.verbatim` also forces `.exact` policy even when toggle is off.
        VoicePreferences.isVerbatimModeEnabled = false
        VoicePreferences.tone = .verbatim
        let tonePolicy = VoiceSessionSnapshotFactory.correctionPolicy(tone: .email)
        XCTAssertEqual(tonePolicy.tone, .exact)
        XCTAssertFalse(tonePolicy.allowDisfluencyRemoval)
        XCTAssertFalse(tonePolicy.allowFalseStartRemoval)
        XCTAssertFalse(tonePolicy.allowSpokenPunctuation)
        XCTAssertFalse(tonePolicy.allowNumberFormatting)
        XCTAssertTrue(tonePolicy.preserveProtectedSpans)

        let toneSnapshot = VoiceSessionSnapshotFactory.make(
            bundleIdentifier: "com.apple.mail",
            processIdentifier: 42,
            generation: SessionGeneration(rawValue: 2),
            engine: .appleSpeech
        )
        XCTAssertEqual(toneSnapshot.correctionPolicy.tone, .exact)
    }

    func testVoiceSessionSnapshotRoundTripsToneCategoryAndLegacyDecodesNeutral() throws {
        let snapshot = VoiceSessionSnapshot(
            speechProvider: SpeechProviderDescriptor(
                id: "speech",
                displayName: "Speech",
                modelVersion: "1",
                privacyRoute: .onDeviceOnly
            ),
            correctionProvider: CorrectionProviderDescriptor(
                id: "deterministic.local",
                displayName: "Built-in",
                modelVersion: "1",
                privacyRoute: .onDeviceOnly
            ),
            privacyRoute: .onDeviceOnly,
            toneCategory: .code,
            targetLease: TargetLease(bundleIdentifier: "com.microsoft.VSCode", processIdentifier: 7)
        )

        let encoded = try JSONEncoder().encode(snapshot)
        let decoded = try JSONDecoder().decode(VoiceSessionSnapshot.self, from: encoded)
        XCTAssertEqual(decoded.toneCategory, .code)

        var legacyObject = try XCTUnwrap(
            JSONSerialization.jsonObject(with: encoded) as? [String: Any]
        )
        legacyObject.removeValue(forKey: "toneCategory")
        let legacyData = try JSONSerialization.data(withJSONObject: legacyObject)
        let decodedLegacy = try JSONDecoder().decode(VoiceSessionSnapshot.self, from: legacyData)
        XCTAssertEqual(decodedLegacy.toneCategory, .neutral)
    }
}
