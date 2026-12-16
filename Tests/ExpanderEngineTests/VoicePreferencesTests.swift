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
            var onLifecycleStateChanged: ((SpeechUtteranceLifecycleState) -> Void)?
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

    func testSpeechVoiceIdentifierRejectsThirdPartyWritesAndSanitizesLegacyValues() {
        VoicePreferences.speechVoiceIdentifier = "com.apple.voice.compact.en-US.Samantha"
        XCTAssertEqual(VoicePreferences.speechVoiceIdentifier, "com.apple.voice.compact.en-US.Samantha")

        // Writing a third-party identifier via speechVoiceIdentifier clears the shared key.
        VoicePreferences.speechVoiceIdentifier = "com.example.neuraltts.voice.alice"
        XCTAssertNil(VoicePreferences.speechVoiceIdentifier)
        XCTAssertNil(UserDefaults.standard.object(forKey: VoicePreferences.ttsVoiceIdentifierKey))

        // Writing a third-party or malformed identifier via speechSynthesisVoiceIdentifier also clears the key.
        VoicePreferences.speechSynthesisVoiceIdentifier = "com.apple.voice.compact.en-US.Samantha"
        VoicePreferences.speechSynthesisVoiceIdentifier = "com.example.thirdparty.Voice"
        XCTAssertNil(VoicePreferences.speechSynthesisVoiceIdentifier)
        XCTAssertNil(UserDefaults.standard.object(forKey: VoicePreferences.ttsVoiceIdentifierKey))

        VoicePreferences.speechVoiceIdentifier = "com.apple."
        XCTAssertNil(VoicePreferences.speechVoiceIdentifier)
        XCTAssertNil(UserDefaults.standard.object(forKey: VoicePreferences.ttsVoiceIdentifierKey))

        VoicePreferences.speechSynthesisVoiceIdentifier = "com.apple.voice/bad"
        XCTAssertNil(VoicePreferences.speechSynthesisVoiceIdentifier)
        XCTAssertNil(UserDefaults.standard.object(forKey: VoicePreferences.ttsVoiceIdentifierKey))

        // Legacy persisted third-party values are sanitized to nil and removed on read.
        UserDefaults.standard.set("com.vendor.audiounit.Voice", forKey: VoicePreferences.ttsVoiceIdentifierKey)
        XCTAssertNil(VoicePreferences.speechVoiceIdentifier)
        XCTAssertNil(UserDefaults.standard.object(forKey: VoicePreferences.ttsVoiceIdentifierKey))

        UserDefaults.standard.set("com.vendor.audiounit.Voice", forKey: VoicePreferences.ttsVoiceIdentifierKey)
        XCTAssertNil(VoicePreferences.speechSynthesisVoiceIdentifier)
        XCTAssertNil(UserDefaults.standard.object(forKey: VoicePreferences.ttsVoiceIdentifierKey))
    }

    func testLocalSpeechVoiceOverridePersistenceValidationPrecedenceAndReset() {
        VoicePreferences.resetAllForTesting()
        XCTAssertNil(VoicePreferences.localSpeechVoiceOverride)
        XCTAssertNil(VoicePreferences.effectiveSpeechVoiceIdentifier)

        // Synced voice applies when no local override is set.
        VoicePreferences.speechVoiceIdentifier = "com.apple.voice.premium.en-US.Ava"
        XCTAssertNil(VoicePreferences.localSpeechVoiceOverride)
        XCTAssertEqual(VoicePreferences.effectiveSpeechVoiceIdentifier, "com.apple.voice.premium.en-US.Ava")

        // Device-local System Default overrides synced voice without clearing it.
        VoicePreferences.localSpeechVoiceOverride = .systemDefault
        XCTAssertEqual(VoicePreferences.localSpeechVoiceOverride, .systemDefault)
        XCTAssertEqual(UserDefaults.standard.string(forKey: VoicePreferences.ttsLocalVoiceOverrideKey), "")
        XCTAssertNil(VoicePreferences.effectiveSpeechVoiceIdentifier)
        XCTAssertEqual(VoicePreferences.speechVoiceIdentifier, "com.apple.voice.premium.en-US.Ava")
        XCTAssertNil(SpeechOutputConfiguration.current.voiceIdentifier)

        // Device-local pinned Apple voice trims whitespace and overrides synced voice.
        VoicePreferences.localSpeechVoiceOverride = .voice("  com.apple.voice.compact.en-US.Samantha  ")
        XCTAssertEqual(VoicePreferences.localSpeechVoiceOverride, .voice("com.apple.voice.compact.en-US.Samantha"))
        XCTAssertEqual(VoicePreferences.effectiveSpeechVoiceIdentifier, "com.apple.voice.compact.en-US.Samantha")
        XCTAssertEqual(SpeechOutputConfiguration.current.voiceIdentifier, "com.apple.voice.compact.en-US.Samantha")
        XCTAssertEqual(VoicePreferences.speechVoiceIdentifier, "com.apple.voice.premium.en-US.Ava")

        // Strict Apple-only admission rejects third-party and malformed local override writes.
        VoicePreferences.localSpeechVoiceOverride = .voice("com.example.thirdparty.Voice")
        XCTAssertNil(VoicePreferences.localSpeechVoiceOverride)
        XCTAssertNil(UserDefaults.standard.object(forKey: VoicePreferences.ttsLocalVoiceOverrideKey))
        XCTAssertEqual(VoicePreferences.effectiveSpeechVoiceIdentifier, "com.apple.voice.premium.en-US.Ava")

        VoicePreferences.localSpeechVoiceOverride = .voice("com.apple.")
        XCTAssertNil(VoicePreferences.localSpeechVoiceOverride)
        XCTAssertNil(UserDefaults.standard.object(forKey: VoicePreferences.ttsLocalVoiceOverrideKey))

        VoicePreferences.localSpeechVoiceOverride = .voice("   ")
        XCTAssertNil(VoicePreferences.localSpeechVoiceOverride)
        XCTAssertNil(UserDefaults.standard.object(forKey: VoicePreferences.ttsLocalVoiceOverrideKey))

        // Legacy or externally written third-party values in UserDefaults are sanitized on read.
        UserDefaults.standard.set("com.vendor.audiounit.Voice", forKey: VoicePreferences.ttsLocalVoiceOverrideKey)
        XCTAssertNil(VoicePreferences.localSpeechVoiceOverride)
        XCTAssertNil(UserDefaults.standard.object(forKey: VoicePreferences.ttsLocalVoiceOverrideKey))

        // Resetting speech output defaults clears both the local override and the synced voice.
        VoicePreferences.localSpeechVoiceOverride = .systemDefault
        VoicePreferences.resetSpeechOutputDefaults()
        XCTAssertNil(VoicePreferences.localSpeechVoiceOverride)
        XCTAssertNil(UserDefaults.standard.object(forKey: VoicePreferences.ttsLocalVoiceOverrideKey))
        XCTAssertNil(VoicePreferences.speechVoiceIdentifier)
        XCTAssertNil(VoicePreferences.effectiveSpeechVoiceIdentifier)
    }

    func testResolveVoiceIdentifierRejectsUnpermittedVoicesEvenFromUnfilteredSynthesizer() {
        final class UnfilteredStubSynthesizer: SpeechSynthesizing {
            var isSpeaking: Bool = false
            var onSpeakingStateChanged: ((Bool) -> Void)?
            var onLifecycleStateChanged: ((SpeechUtteranceLifecycleState) -> Void)?
            let voices: [SpeechVoiceDescriptor]
            init(voices: [SpeechVoiceDescriptor]) { self.voices = voices }
            func availableVoices() -> [SpeechVoiceDescriptor] { voices }
            func speak(_ text: String, configuration: SpeechOutputConfiguration) -> Bool { true }
            func stop() { isSpeaking = false }
        }

        let unfilteredVoices = [
            SpeechVoiceDescriptor(identifier: "com.apple.voice.en", name: "Samantha", language: "en-US"),
            SpeechVoiceDescriptor(identifier: "com.thirdparty.Voice", name: "ThirdParty", language: "en-US"),
            SpeechVoiceDescriptor(identifier: "com.apple.", name: "Malformed", language: "en-US")
        ]
        let synth = UnfilteredStubSynthesizer(voices: unfilteredVoices)

        XCTAssertEqual(synth.resolveVoiceIdentifier("com.apple.voice.en", in: unfilteredVoices), "com.apple.voice.en")
        XCTAssertNil(synth.resolveVoiceIdentifier("com.thirdparty.Voice", in: unfilteredVoices))
        XCTAssertNil(synth.resolveVoiceIdentifier("com.apple.", in: unfilteredVoices))
    }

    func testAutoDetectSpeechLanguagePreferenceDefaultsPersistsAndResets() {
        VoicePreferences.resetAllForTesting()

        XCTAssertTrue(VoicePreferences.isAutoDetectSpeechLanguageEnabled)
        XCTAssertNil(UserDefaults.standard.object(forKey: VoicePreferences.ttsAutoDetectLanguageKey))

        VoicePreferences.isAutoDetectSpeechLanguageEnabled = false
        XCTAssertFalse(VoicePreferences.isAutoDetectSpeechLanguageEnabled)
        XCTAssertEqual(
            UserDefaults.standard.object(forKey: "devtype.voice.tts.autoDetectLanguage") as? Bool,
            false
        )

        VoicePreferences.resetSpeechOutputDefaults()
        XCTAssertTrue(VoicePreferences.isAutoDetectSpeechLanguageEnabled)
        XCTAssertNil(UserDefaults.standard.object(forKey: VoicePreferences.ttsAutoDetectLanguageKey))

        VoicePreferences.isAutoDetectSpeechLanguageEnabled = false
        VoicePreferences.resetAllForTesting()
        XCTAssertTrue(VoicePreferences.isAutoDetectSpeechLanguageEnabled)
    }

    func testSpeechVoiceDescriptorIncludesQualityTierInDisplayName() {
        let savedLanguage = LanguageDefaultsFixture.current()
        defer { LanguageDefaultsFixture.restore(savedLanguage) }

        let loc = LocalizationManager(pseudolocalize: false)
        loc.language = .en

        let standard = SpeechVoiceDescriptor(
            identifier: "com.apple.voice.compact.en-US.Samantha",
            name: "Samantha",
            language: "en-US",
            quality: 1
        )
        let enhanced = SpeechVoiceDescriptor(
            identifier: "com.apple.voice.enhanced.en-US.Zoe",
            name: "Zoe",
            language: "en-US",
            quality: 2
        )
        let premium = SpeechVoiceDescriptor(
            identifier: "com.apple.voice.premium.en-US.Ava",
            name: "Ava",
            language: "en-US",
            quality: 3
        )

        XCTAssertEqual(standard.qualityTier, .standard)
        XCTAssertFalse(standard.displayName(localization: loc).contains("Enhanced"))
        XCTAssertFalse(standard.displayName(localization: loc).contains("Premium"))

        XCTAssertEqual(enhanced.qualityTier, .enhanced)
        XCTAssertTrue(enhanced.displayName(localization: loc).contains(loc.s("prefs.voice.speech.quality.enhanced")))

        XCTAssertEqual(premium.qualityTier, .premium)
        XCTAssertTrue(premium.displayName(localization: loc).contains(loc.s("prefs.voice.speech.quality.premium")))
    }

    func testDisambiguatedDisplayNamesPreservesUniqueTitlesAndDisambiguatesCollisions() {
        let savedLanguage = LanguageDefaultsFixture.current()
        defer { LanguageDefaultsFixture.restore(savedLanguage) }

        let loc = LocalizationManager(pseudolocalize: false)
        loc.language = .en

        let samantha = SpeechVoiceDescriptor(
            identifier: "com.apple.voice.compact.en-US.Samantha",
            name: "Samantha",
            language: "en-US",
            quality: 1
        )
        let ava = SpeechVoiceDescriptor(
            identifier: "com.apple.voice.premium.en-US.Ava",
            name: "Ava",
            language: "en-US",
            quality: 3
        )

        // Non-colliding voices keep their exact base displayName.
        let uniqueTitles = SpeechVoiceDescriptor.disambiguatedDisplayNames(
            for: [samantha, ava],
            localization: loc
        )
        XCTAssertEqual(uniqueTitles[samantha.identifier], samantha.displayName(localization: loc))
        XCTAssertEqual(uniqueTitles[ava.identifier], ava.displayName(localization: loc))

        // Duplicate descriptors with the same identifier do not falsely self-collide.
        let duplicateIDTitles = SpeechVoiceDescriptor.disambiguatedDisplayNames(
            for: [samantha, samantha],
            localization: loc
        )
        XCTAssertEqual(duplicateIDTitles[samantha.identifier], samantha.displayName(localization: loc))

        // Colliding voices across families append their distinguishing family token.
        let eloquenceEddy = SpeechVoiceDescriptor(
            identifier: "com.apple.eloquence.en-US.Eddy",
            name: "Eddy",
            language: "en-US",
            quality: 1
        )
        let voiceEddy = SpeechVoiceDescriptor(
            identifier: "com.apple.voice.compact.en-US.Eddy",
            name: "Eddy",
            language: "en-US",
            quality: 1
        )
        let crossFamilyTitles = SpeechVoiceDescriptor.disambiguatedDisplayNames(
            for: [eloquenceEddy, voiceEddy, ava],
            localization: loc
        )
        XCTAssertEqual(
            crossFamilyTitles[eloquenceEddy.identifier],
            "\(eloquenceEddy.displayName(localization: loc)) [eloquence]"
        )
        XCTAssertEqual(
            crossFamilyTitles[voiceEddy.identifier],
            "\(voiceEddy.displayName(localization: loc)) [voice]"
        )
        XCTAssertEqual(crossFamilyTitles[ava.identifier], ava.displayName(localization: loc))

        // Colliding voices with matching family tokens fall back deterministically regardless of order.
        let superCompactSamantha = SpeechVoiceDescriptor(
            identifier: "com.apple.voice.super-compact.en-US.Samantha",
            name: "Samantha",
            language: "en-US",
            quality: 1
        )
        let sameFamilyForward = SpeechVoiceDescriptor.disambiguatedDisplayNames(
            for: [samantha, superCompactSamantha],
            localization: loc
        )
        let sameFamilyReversed = SpeechVoiceDescriptor.disambiguatedDisplayNames(
            for: [superCompactSamantha, samantha],
            localization: loc
        )
        XCTAssertEqual(sameFamilyForward, sameFamilyReversed)
        XCTAssertEqual(
            sameFamilyForward[samantha.identifier],
            "\(samantha.displayName(localization: loc)) [voice.compact]"
        )
        XCTAssertEqual(
            sameFamilyForward[superCompactSamantha.identifier],
            "\(superCompactSamantha.displayName(localization: loc)) [voice.super-compact]"
        )
    }

    func testSpeechRatePresetMappingAnchorsDefaultRateAndRoundTrips() {
        XCTAssertEqual(SpeechRatePreset.allCases.map(\.segmentTitle), ["0.75x", "1.0x", "1.25x", "1.5x"])

        // Default raw rate (0.5) is anchored at 1.00x.
        XCTAssertEqual(SpeechRatePreset.normal.rawRate, VoicePreferences.defaultSpeechRate, accuracy: 0.0001)
        XCTAssertEqual(SpeechRatePreset.multiplier(forRawRate: VoicePreferences.defaultSpeechRate), 1.00, accuracy: 0.0001)
        XCTAssertEqual(SpeechRatePreset.formatMultiplier(forRawRate: VoicePreferences.defaultSpeechRate), "1.00x")

        // Endpoints map 0.50x -> 0.0 and 2.00x -> 1.0.
        XCTAssertEqual(SpeechRatePreset.rawRate(forMultiplier: 0.50), VoicePreferences.speechRateRange.lowerBound, accuracy: 0.0001)
        XCTAssertEqual(SpeechRatePreset.rawRate(forMultiplier: 2.00), VoicePreferences.speechRateRange.upperBound, accuracy: 0.0001)
        XCTAssertEqual(SpeechRatePreset.multiplier(forRawRate: VoicePreferences.speechRateRange.lowerBound), 0.50, accuracy: 0.0001)
        XCTAssertEqual(SpeechRatePreset.multiplier(forRawRate: VoicePreferences.speechRateRange.upperBound), 2.00, accuracy: 0.0001)

        // All named presets round-trip and match cleanly.
        let expectedRawRates: [(SpeechRatePreset, Float, String)] = [
            (.slow, 0.25, "0.75x"),
            (.normal, 0.50, "1.00x"),
            (.fast, 0.625, "1.25x"),
            (.faster, 0.75, "1.50x")
        ]
        for (preset, expectedRaw, expectedFormatted) in expectedRawRates {
            XCTAssertEqual(preset.rawRate, expectedRaw, accuracy: 0.0001)
            XCTAssertEqual(SpeechRatePreset.multiplier(forRawRate: preset.rawRate), preset.multiplier, accuracy: 0.0001)
            XCTAssertEqual(SpeechRatePreset.matching(rawRate: preset.rawRate), preset)
            XCTAssertEqual(SpeechRatePreset.formatMultiplier(forRawRate: preset.rawRate), expectedFormatted)
        }

        // Custom non-preset raw rate does not match any preset and still round-trips.
        let customMultiplier: Float = 1.35
        let customRaw = SpeechRatePreset.rawRate(forMultiplier: customMultiplier)
        XCTAssertNil(SpeechRatePreset.matching(rawRate: customRaw))
        XCTAssertEqual(SpeechRatePreset.multiplier(forRawRate: customRaw), customMultiplier, accuracy: 0.001)
        XCTAssertEqual(SpeechRatePreset.formatMultiplier(forRawRate: customRaw), "1.35x")

        // Out-of-bounds and non-finite multipliers clamp safely.
        XCTAssertEqual(SpeechRatePreset.clampMultiplier(0.1), 0.50, accuracy: 0.0001)
        XCTAssertEqual(SpeechRatePreset.clampMultiplier(5.0), 2.00, accuracy: 0.0001)
        XCTAssertEqual(SpeechRatePreset.clampMultiplier(.nan), 1.00, accuracy: 0.0001)
        XCTAssertEqual(SpeechRatePreset.clampMultiplier(.infinity), 1.00, accuracy: 0.0001)
    }
}
