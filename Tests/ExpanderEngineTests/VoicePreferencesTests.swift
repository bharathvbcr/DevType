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

    /// The Speech Output card (#78) and the AVSpeechSynthesizer playback actor (#91) configure the
    /// same voice: a value chosen in Preferences must be the one playback reads, and resetting the
    /// card must reset playback.
    func testSpeechOutputCardAndSynthesisPlaybackShareOneSetOfPreferences() {
        VoicePreferences.speechVoiceIdentifier = "com.apple.voice.compact.en-US.Samantha"
        VoicePreferences.speechRate = 0.62
        VoicePreferences.speechPitch = 1.4
        VoicePreferences.speechVolume = 0.3

        XCTAssertEqual(VoicePreferences.speechSynthesisVoiceIdentifier, "com.apple.voice.compact.en-US.Samantha")
        XCTAssertEqual(VoicePreferences.speechSynthesisRate, 0.62, accuracy: 0.0001)
        XCTAssertEqual(VoicePreferences.speechSynthesisPitch, 1.4, accuracy: 0.0001)
        XCTAssertEqual(VoicePreferences.speechSynthesisVolume, 0.3, accuracy: 0.0001)

        VoicePreferences.resetSpeechOutputDefaults()

        XCTAssertNil(VoicePreferences.speechSynthesisVoiceIdentifier)
        XCTAssertEqual(VoicePreferences.speechSynthesisRate, VoicePreferences.defaultSpeechSynthesisRate, accuracy: 0.0001)
        XCTAssertEqual(VoicePreferences.speechSynthesisPitch, VoicePreferences.defaultSpeechSynthesisPitch, accuracy: 0.0001)
        XCTAssertEqual(VoicePreferences.speechSynthesisVolume, VoicePreferences.defaultSpeechSynthesisVolume, accuracy: 0.0001)
        XCTAssertEqual(VoicePreferences.defaultSpeechRate, VoicePreferences.defaultSpeechSynthesisRate, accuracy: 0.0001)
    }

    func testWhisperModelDefaultPersistenceAndCatalogValidation() {
        VoicePreferences.resetAllForTesting()
        XCTAssertEqual(VoicePreferences.whisperModel, WhisperServerSetup.defaultModel)

        VoicePreferences.whisperModel = "small"
        XCTAssertEqual(VoicePreferences.whisperModel, "small")

        VoicePreferences.whisperModel = "large-v3-turbo-q5_0"
        XCTAssertEqual(VoicePreferences.whisperModel, "large-v3-turbo-q5_0")

        // Unmanifested values must fall back to the default curated model.
        VoicePreferences.whisperModel = "../../untrusted"
        XCTAssertEqual(VoicePreferences.whisperModel, WhisperServerSetup.defaultModel)

        UserDefaults.standard.set("not-in-catalog", forKey: VoicePreferences.whisperModelKey)
        XCTAssertEqual(VoicePreferences.whisperModel, WhisperServerSetup.defaultModel)

        VoicePreferences.whisperModel = "base"
        VoicePreferences.resetAllForTesting()
        XCTAssertEqual(VoicePreferences.whisperModel, WhisperServerSetup.defaultModel)
        XCTAssertNil(UserDefaults.standard.object(forKey: VoicePreferences.whisperModelKey))
    }

    func testDictationLanguagePersistenceAndResolution() {
        VoicePreferences.resetAllForTesting()
        XCTAssertEqual(VoicePreferences.dictationLanguage, .system)

        VoicePreferences.dictationLanguage = .jaJP
        XCTAssertEqual(VoicePreferences.dictationLanguage, .jaJP)
        XCTAssertEqual(VoicePreferences.dictationLanguage.resolvedLocale().identifier, "ja-JP")
        XCTAssertEqual(VoicePreferences.dictationLanguage.whisperLanguageCode(), "ja")
        XCTAssertFalse(VoicePreferences.dictationLanguage.isEnglish())

        VoicePreferences.dictationLanguage = .auto
        XCTAssertEqual(VoicePreferences.dictationLanguage, .auto)
        XCTAssertEqual(VoicePreferences.dictationLanguage.whisperLanguageCode(), "auto")
        XCTAssertFalse(VoicePreferences.dictationLanguage.isEnglish(systemLocale: Locale(identifier: "en-US")))
        XCTAssertEqual(
            VoicePreferences.dictationLanguage.resolvedLocale(systemLocale: Locale(identifier: "ko-KR")).identifier,
            "ko-KR"
        )

        XCTAssertTrue(
            VoicePreferences.DictationLanguage.system.isEnglish(systemLocale: Locale(identifier: "en-US"))
        )
        XCTAssertFalse(
            VoicePreferences.DictationLanguage.system.isEnglish(systemLocale: Locale(identifier: "ja-JP"))
        )
        XCTAssertEqual(
            VoicePreferences.DictationLanguage.system.whisperLanguageCode(systemLocale: Locale(identifier: "ko-KR")),
            "ko"
        )

        VoicePreferences.resetAllForTesting()
        XCTAssertEqual(VoicePreferences.dictationLanguage, .system)
        XCTAssertNil(UserDefaults.standard.object(forKey: VoicePreferences.dictationLanguageKey))
    }

    func testVoiceSessionSnapshotRoundTripsDictationLanguageAndLegacyDecodesWithoutIt() throws {
        VoicePreferences.resetAllForTesting()
        VoicePreferences.dictationLanguage = .auto
        let autoSnapshot = VoiceSessionSnapshotFactory.make(
            bundleIdentifier: "com.apple.Notes",
            processIdentifier: 100,
            generation: SessionGeneration(rawValue: 1),
            engine: .whisperLocal
        )
        XCTAssertEqual(autoSnapshot.dictationLanguage, .auto)
        XCTAssertTrue(autoSnapshot.autoDetectLanguage)
        XCTAssertNil(autoSnapshot.explicitLanguageIdentifier)

        let encoded = try JSONEncoder().encode(autoSnapshot)
        let decoded = try JSONDecoder().decode(VoiceSessionSnapshot.self, from: encoded)
        XCTAssertEqual(decoded.dictationLanguage, .auto)
        XCTAssertTrue(decoded.autoDetectLanguage)
        XCTAssertNil(decoded.explicitLanguageIdentifier)

        // Legacy manifests without `dictationLanguage` must still decode cleanly.
        var legacyObject = try XCTUnwrap(
            JSONSerialization.jsonObject(with: encoded) as? [String: Any]
        )
        legacyObject.removeValue(forKey: "dictationLanguage")
        let legacyData = try JSONSerialization.data(withJSONObject: legacyObject)
        let decodedLegacy = try JSONDecoder().decode(VoiceSessionSnapshot.self, from: legacyData)
        XCTAssertNil(decodedLegacy.dictationLanguage)
        XCTAssertFalse(decodedLegacy.autoDetectLanguage)
        XCTAssertEqual(decodedLegacy.explicitLanguageIdentifier, decodedLegacy.localeIdentifier)

        VoicePreferences.dictationLanguage = .jaJP
        let japaneseSnapshot = VoiceSessionSnapshotFactory.make(
            bundleIdentifier: "com.apple.Notes",
            processIdentifier: 100,
            generation: SessionGeneration(rawValue: 2),
            engine: .whisperLocal
        )
        XCTAssertEqual(japaneseSnapshot.dictationLanguage, .jaJP)
        XCTAssertEqual(japaneseSnapshot.localeIdentifier, "ja-JP")
        XCTAssertFalse(japaneseSnapshot.autoDetectLanguage)
        XCTAssertEqual(japaneseSnapshot.explicitLanguageIdentifier, "ja-JP")
    }

    func testCorrectionPromptBuilderRespectsAutoDetectLanguage() {
        let policy = CorrectionPolicy(tone: .neutral)
        let autoPrompt = CorrectionPromptBuilder.systemPrompt(
            policy: policy,
            locale: Locale(identifier: "en-US"),
            autoDetectLanguage: true
        )
        XCTAssertTrue(autoPrompt.contains("Preserve the transcript's detected language"))
        XCTAssertFalse(autoPrompt.contains("for locale en-US"))

        let pinnedPrompt = CorrectionPromptBuilder.systemPrompt(
            policy: policy,
            locale: Locale(identifier: "ja-JP"),
            autoDetectLanguage: false
        )
        XCTAssertTrue(pinnedPrompt.contains("for locale ja-JP"))
        XCTAssertFalse(pinnedPrompt.contains("detected language"))
    }
}
