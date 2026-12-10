import Foundation
import XCTest
@testable import ExpanderEngine

final class VoicePreferencesTests: XCTestCase {

    override func setUp() {
        super.setUp()
        VoicePreferences.resetAllForTesting()
    }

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

    // MARK: - Output Tone Fallback & Precedence

    func testDictationToneFallbackToneCategoryMapping() {
        XCTAssertEqual(DictationTone.natural.fallbackToneCategory, .neutral)
        XCTAssertEqual(DictationTone.email.fallbackToneCategory, .email)
        XCTAssertEqual(DictationTone.chat.fallbackToneCategory, .personalChat)
        XCTAssertEqual(DictationTone.code.fallbackToneCategory, .code)
        XCTAssertEqual(DictationTone.verbatim.fallbackToneCategory, .neutral)
    }

    func testEffectiveToneCategoryFallsBackToGlobalToneForUnmappedApps() {
        let cases: [(DictationTone, ToneCategory)] = [
            (.natural, .neutral),
            (.email, .email),
            (.chat, .personalChat),
            (.code, .code),
            (.verbatim, .neutral)
        ]

        for (dictationTone, expectedCategory) in cases {
            VoicePreferences.tone = dictationTone
            XCTAssertEqual(
                VoicePreferences.effectiveToneCategory(forBundleID: "unknown.app"),
                expectedCategory,
                "Unexpected fallback tone for unknown.app when tone is \(dictationTone)"
            )
            XCTAssertEqual(
                VoicePreferences.effectiveToneCategory(forBundleID: nil),
                expectedCategory,
                "Unexpected fallback tone for nil bundleID when tone is \(dictationTone)"
            )
        }
    }

    func testBuiltInBundleMappingTakesPrecedenceOverGlobalTone() {
        VoicePreferences.tone = .chat

        XCTAssertEqual(VoicePreferences.effectiveToneCategory(forBundleID: "com.apple.dt.Xcode"), .code)
        XCTAssertEqual(VoicePreferences.effectiveToneCategory(forBundleID: "com.apple.mail"), .email)
        XCTAssertEqual(VoicePreferences.effectiveToneCategory(forBundleID: "com.tinyspeck.slackmacgap"), .workChat)
        XCTAssertEqual(VoicePreferences.effectiveToneCategory(forBundleID: "com.apple.MobileSMS"), .personalChat)
        XCTAssertEqual(VoicePreferences.effectiveToneCategory(forBundleID: "unknown.app"), .personalChat)
    }

    func testPerAppToneOverrideTakesPrecedenceOverBuiltInAndGlobalTone() {
        VoicePreferences.tone = .email
        VoicePreferences.perAppToneOverrides = [
            "com.apple.dt.Xcode": ToneCategory.personalChat.rawValue,
            "com.apple.mail": ToneCategory.neutral.rawValue,
            "unknown.app": ToneCategory.code.rawValue
        ]

        XCTAssertEqual(VoicePreferences.effectiveToneCategory(forBundleID: "com.apple.dt.Xcode"), .personalChat)
        XCTAssertEqual(VoicePreferences.effectiveToneCategory(forBundleID: "com.apple.mail"), .neutral)
        XCTAssertEqual(VoicePreferences.effectiveToneCategory(forBundleID: "unknown.app"), .code)
    }

    func testVerbatimToneActivatesExactCorrectionPolicy() {
        VoicePreferences.isVerbatimModeEnabled = false
        VoicePreferences.tone = .verbatim

        for category in ToneCategory.allCases {
            let policy = VoiceSessionSnapshotFactory.correctionPolicy(tone: category)
            XCTAssertEqual(policy.tone, .exact, "\(category) should resolve to .exact under .verbatim tone")
            XCTAssertFalse(policy.allowDisfluencyRemoval)
            XCTAssertFalse(policy.allowFalseStartRemoval)
            XCTAssertFalse(policy.allowSpokenPunctuation)
            XCTAssertFalse(policy.allowNumberFormatting)
            XCTAssertTrue(policy.preserveProtectedSpans)
        }
    }

    func testSessionSnapshotAppliesFallbackToneAndPrecedence() {
        let cases: [(DictationTone, CorrectionTone)] = [
            (.natural, .standard),
            (.email, .professional),
            (.chat, .casual),
            (.code, .code),
            (.verbatim, .exact)
        ]

        for (dictationTone, expectedCorrectionTone) in cases {
            VoicePreferences.tone = dictationTone
            let snapshot = VoiceSessionSnapshotFactory.make(
                bundleIdentifier: "unknown.app",
                processIdentifier: 42,
                generation: SessionGeneration(rawValue: 1)
            )
            XCTAssertEqual(
                snapshot.correctionPolicy.tone,
                expectedCorrectionTone,
                "Snapshot correction tone mismatch for unmapped app with \(dictationTone)"
            )
        }

        // Built-in app retains its mapped tone when global tone is non-verbatim.
        VoicePreferences.tone = .chat
        let xcodeSnapshot = VoiceSessionSnapshotFactory.make(
            bundleIdentifier: "com.apple.dt.Xcode",
            processIdentifier: 42,
            generation: SessionGeneration(rawValue: 2)
        )
        XCTAssertEqual(xcodeSnapshot.correctionPolicy.tone, .code)

        // Per-app override beats both built-in and global tone.
        VoicePreferences.perAppToneOverrides = ["com.apple.dt.Xcode": ToneCategory.email.rawValue]
        let overriddenSnapshot = VoiceSessionSnapshotFactory.make(
            bundleIdentifier: "com.apple.dt.Xcode",
            processIdentifier: 42,
            generation: SessionGeneration(rawValue: 3)
        )
        XCTAssertEqual(overriddenSnapshot.correctionPolicy.tone, .professional)
    }

    func testGeminiSteeringPromptHonorsVerbatimTone() {
        let adapter = GeminiSpeechAdapter()
        let request = SpeechRequest(
            sessionID: VoiceSessionID(),
            generation: SessionGeneration(rawValue: 1),
            audio: AudioArtifact(
                fileURL: FileManager.default.temporaryDirectory.appendingPathComponent("tone-test.caf"),
                format: "caf",
                sampleRate: 16_000,
                channelCount: 1,
                frameCount: 16,
                durationSeconds: 0.001,
                byteCount: 32,
                sha256Hex: "redacted",
                gapCount: 0
            ),
            deadline: Date().addingTimeInterval(1),
            privacyRoute: .cloudPermitted
        )

        VoicePreferences.isVerbatimModeEnabled = false
        VoicePreferences.tone = .natural
        let naturalPrompt = adapter.steeringPrompt(for: request)
        XCTAssertTrue(naturalPrompt.contains("Apply spoken self-corrections"))
        XCTAssertFalse(naturalPrompt.contains("Transcribe verbatim"))

        VoicePreferences.tone = .verbatim
        let verbatimPrompt = adapter.steeringPrompt(for: request)
        XCTAssertTrue(verbatimPrompt.contains("Transcribe verbatim"))
        XCTAssertFalse(verbatimPrompt.contains("Apply spoken self-corrections"))
    }
}
