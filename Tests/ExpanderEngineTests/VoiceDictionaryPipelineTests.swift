import Foundation
import XCTest
@testable import ExpanderEngine

final class VoiceDictionaryPipelineTests: XCTestCase {

    // MARK: - Snapshot Capture & Legacy Decoding

    func testSnapshotFactoryCapturesReplacementsAndUniqueSortedTerms() {
        let originalDictionary = VoicePreferences.customDictionary
        defer { VoicePreferences.customDictionary = originalDictionary }

        VoicePreferences.customDictionary = [
            "dev type": "DevType",
            "devtype app": "DevType",
            "k8s": "Kubernetes",
            "swift pm": "SwiftPM"
        ]

        let snapshot = VoiceSessionSnapshotFactory.make(
            bundleIdentifier: "com.example.App",
            processIdentifier: 42,
            generation: SessionGeneration(rawValue: 1),
            engine: .whisperLocal
        )

        XCTAssertEqual(snapshot.vocabularySnapshot.terms, ["DevType", "Kubernetes", "SwiftPM"])
        XCTAssertEqual(snapshot.vocabularySnapshot.replacements, [
            "dev type": "DevType",
            "devtype app": "DevType",
            "k8s": "Kubernetes",
            "swift pm": "SwiftPM"
        ])
        XCTAssertTrue(snapshot.speechProvider.supportsContextualStrings)
    }

    func testVocabularySnapshotHashReflectsReplacementsAndLegacyJSONDecodesEmpty() throws {
        let termsOnly = VocabularySnapshot(terms: ["DevType"])
        let withRules = VocabularySnapshot(
            terms: ["DevType"],
            replacements: ["dev type": "DevType"]
        )
        let withDifferentRules = VocabularySnapshot(
            terms: ["DevType"],
            replacements: ["dt": "DevType"]
        )

        XCTAssertNotEqual(termsOnly.hashValueHex, withRules.hashValueHex)
        XCTAssertNotEqual(withRules.hashValueHex, withDifferentRules.hashValueHex)

        let snapshot = VoiceSessionSnapshot(
            speechProvider: SpeechProviderDescriptor(
                id: "speech",
                displayName: "Speech",
                modelVersion: "1",
                privacyRoute: .onDeviceOnly
            ),
            correctionProvider: CorrectionProviderDescriptor(
                id: "deterministic.local",
                displayName: "Deterministic",
                modelVersion: "1",
                privacyRoute: .onDeviceOnly
            ),
            privacyRoute: .onDeviceOnly,
            vocabularySnapshot: withRules,
            targetLease: TargetLease(bundleIdentifier: "com.example.App", processIdentifier: 7)
        )

        let encoded = try JSONEncoder().encode(snapshot)
        XCTAssertEqual(try JSONDecoder().decode(VoiceSessionSnapshot.self, from: encoded), snapshot)

        var legacyManifest = try XCTUnwrap(
            JSONSerialization.jsonObject(with: encoded) as? [String: Any]
        )
        var legacyVocab = try XCTUnwrap(legacyManifest["vocabularySnapshot"] as? [String: Any])
        legacyVocab.removeValue(forKey: "replacements")
        legacyManifest["vocabularySnapshot"] = legacyVocab
        let legacyData = try JSONSerialization.data(withJSONObject: legacyManifest)

        let decodedLegacy = try JSONDecoder().decode(VoiceSessionSnapshot.self, from: legacyData)
        XCTAssertEqual(decodedLegacy.vocabularySnapshot.terms, ["DevType"])
        XCTAssertEqual(decodedLegacy.vocabularySnapshot.replacements, [:])
    }

    // MARK: - DeterministicCorrector Dictionary Substitution

    func testDeterministicCorrectorAppliesCaseInsensitiveWordBoundaryReplacements() async throws {
        let corrector = DeterministicCorrector()
        let vocabulary = VocabularySnapshot(
            terms: ["DevType", "Kubernetes", "Gemini", "iPhone"],
            replacements: [
                "dev type": "DevType",
                "k8s": "Kubernetes",
                "gemini": "Gemini",
                "i phone": "iPhone"
            ]
        )
        let request = CorrectionRequest(
            sessionID: VoiceSessionID(),
            generation: SessionGeneration(rawValue: 1),
            rawTranscript: "i phone uses DEV TYPE with k8s and gemini, not myk8s or k8s2",
            vocabulary: vocabulary,
            deadline: Date().addingTimeInterval(5),
            privacyRoute: .onDeviceOnly
        )

        let candidate = try await corrector.correct(request)
        XCTAssertEqual(
            candidate.text,
            "iPhone uses DevType with Kubernetes and Gemini, not myk8s or k8s2"
        )
    }

    func testDeterministicCorrectorPrefersLongerKeysAndEscapesMetacharacters() async throws {
        let corrector = DeterministicCorrector()
        let vocabulary = VocabularySnapshot(
            terms: ["DevType", "Developer", "CPlusPlus", "$100"],
            replacements: [
                "dev": "Developer",
                "dev type": "DevType",
                "c++": "CPlusPlus",
                "price": "$100"
            ]
        )
        let request = CorrectionRequest(
            sessionID: VoiceSessionID(),
            generation: SessionGeneration(rawValue: 1),
            rawTranscript: "dev type and dev build c++ for price",
            vocabulary: vocabulary,
            deadline: Date().addingTimeInterval(5),
            privacyRoute: .onDeviceOnly
        )

        let candidate = try await corrector.correct(request)
        XCTAssertEqual(candidate.text, "DevType and Developer build CPlusPlus for $100")
    }

    func testDeterministicCorrectorSkipsProtectedSpansAfterCleanupShiftsRanges() async throws {
        let corrector = DeterministicCorrector()
        let vocabulary = VocabularySnapshot(
            terms: ["Kubernetes", "DevType"],
            replacements: [
                "k8s": "Kubernetes",
                "dev": "DevType"
            ]
        )
        let request = CorrectionRequest(
            sessionID: VoiceSessionID(),
            generation: SessionGeneration(rawValue: 1),
            rawTranscript: "um, check https://k8s.io/dev and /usr/local/dev/k8s for k8s",
            vocabulary: vocabulary,
            deadline: Date().addingTimeInterval(5),
            privacyRoute: .onDeviceOnly
        )

        let candidate = try await corrector.correct(request)
        XCTAssertEqual(
            candidate.text,
            "Check https://k8s.io/dev and /usr/local/dev/k8s for Kubernetes"
        )
    }

    func testDeterministicCorrectorAndPipelineBypassDictionaryInVerbatimMode() async {
        let corrector = DeterministicCorrector()
        let vocabulary = VocabularySnapshot(
            terms: ["DevType", "Kubernetes"],
            replacements: [
                "dev type": "DevType",
                "k8s": "Kubernetes"
            ]
        )
        let verbatimPolicy = CorrectionPolicy(
            tone: .exact,
            allowDisfluencyRemoval: false,
            allowFalseStartRemoval: false,
            allowSpokenPunctuation: false,
            allowNumberFormatting: false,
            preserveProtectedSpans: true
        )
        let raw = RawTranscript(
            text: "use dev type with k8s",
            localeIdentifier: "en_US",
            providerID: "test.speech",
            modelVersion: "1"
        )

        let final = await CorrectionPipeline.execute(
            rawTranscript: raw,
            corrector: corrector,
            policy: verbatimPolicy,
            vocabulary: vocabulary,
            deadline: Date().addingTimeInterval(5),
            privacyRoute: .onDeviceOnly,
            sessionID: VoiceSessionID(),
            generation: SessionGeneration(rawValue: 1)
        )

        XCTAssertEqual(final.text, "Use dev type with k8s")
        if case .accepted = final.validationOutcome {
            // Verbatim transcript passed validation without content-word edits.
        } else {
            XCTFail("Expected verbatim transcript to be accepted, got \(final.validationOutcome)")
        }
    }

    func testCorrectionPipelineForwardsVocabularyToDeterministicCorrector() async {
        let corrector = DeterministicCorrector()
        let vocabulary = VocabularySnapshot(
            terms: ["DevType", "Kubernetes"],
            replacements: [
                "dev type": "DevType",
                "k8s": "Kubernetes"
            ]
        )
        let raw = RawTranscript(
            text: "deploy dev type on k8s today",
            localeIdentifier: "en_US",
            providerID: "test.speech",
            modelVersion: "1"
        )

        let final = await CorrectionPipeline.execute(
            rawTranscript: raw,
            corrector: corrector,
            policy: CorrectionPolicy(),
            vocabulary: vocabulary,
            deadline: Date().addingTimeInterval(5),
            privacyRoute: .onDeviceOnly,
            sessionID: VoiceSessionID(),
            generation: SessionGeneration(rawValue: 1)
        )

        XCTAssertEqual(final.text, "Deploy DevType on Kubernetes today")
        if case .accepted = final.validationOutcome {
            // Expected
        } else {
            XCTFail("Expected accepted outcome, got \(final.validationOutcome)")
        }
    }

    // MARK: - CorrectionPipeline LLM Dictionary Normalization

    func testCorrectionPipelineAppliesDictionaryAndProtectsTermsForLLMCorrector() async {
        let capturedInstructions = LockedStringBox()
        let capturedTranscript = LockedStringBox()
        let corrector = FoundationLanguageModelCorrector(chunkResponder: { instructions, transcript, _ in
            capturedInstructions.set(instructions)
            capturedTranscript.set(transcript)
            return "Deploy DevType on Kubernetes today."
        })
        let vocabulary = VocabularySnapshot(
            terms: ["DevType", "Kubernetes"],
            replacements: [
                "dev type": "DevType",
                "k8s": "Kubernetes"
            ]
        )
        let raw = RawTranscript(
            text: "deploy dev type on k8s today",
            localeIdentifier: "en_US",
            providerID: "test.speech",
            modelVersion: "1"
        )

        let final = await CorrectionPipeline.execute(
            rawTranscript: raw,
            corrector: corrector,
            policy: CorrectionPolicy(),
            vocabulary: vocabulary,
            deadline: Date().addingTimeInterval(5),
            privacyRoute: .onDeviceOnly,
            sessionID: VoiceSessionID(),
            generation: SessionGeneration(rawValue: 1)
        )

        XCTAssertEqual(capturedTranscript.value, "deploy DevType on Kubernetes today")
        XCTAssertTrue(capturedInstructions.value?.contains("`DevType`") == true)
        XCTAssertTrue(capturedInstructions.value?.contains("`Kubernetes`") == true)
        XCTAssertEqual(final.text, "Deploy DevType on Kubernetes today.")
        XCTAssertEqual(final.rawTranscript, raw)
        if case .accepted = final.validationOutcome {
            // Expected
        } else {
            XCTFail("Expected accepted outcome, got \(final.validationOutcome)")
        }
    }

    func testCorrectionPipelinePostLLMPassCatchesDisfluencySplitSpokenKey() async {
        let corrector = StubCorrector(
            id: "mock.llm",
            behavior: .returns("Deploy dev type on Kubernetes.")
        )
        let vocabulary = VocabularySnapshot(
            terms: ["DevType", "Kubernetes"],
            replacements: [
                "dev type": "DevType",
                "k8s": "Kubernetes"
            ]
        )
        let raw = RawTranscript(
            text: "deploy dev um type on k8s",
            localeIdentifier: "en_US",
            providerID: "test.speech",
            modelVersion: "1"
        )

        let final = await CorrectionPipeline.execute(
            rawTranscript: raw,
            corrector: corrector,
            policy: CorrectionPolicy(),
            vocabulary: vocabulary,
            deadline: Date().addingTimeInterval(5),
            privacyRoute: .onDeviceOnly,
            sessionID: VoiceSessionID(),
            generation: SessionGeneration(rawValue: 1)
        )

        XCTAssertEqual(corrector.lastRequest?.rawTranscript, "deploy dev um type on Kubernetes")
        XCTAssertEqual(final.text, "Deploy DevType on Kubernetes.")
        XCTAssertEqual(final.rawTranscript, raw)
        if case .accepted = final.validationOutcome {
            // Expected
        } else {
            XCTFail("Expected accepted outcome, got \(final.validationOutcome)")
        }
    }

    func testCorrectionPipelineSkipsDictionaryInVerbatimModeForLLMCorrector() async {
        let capturedTranscript = LockedStringBox()
        let corrector = FoundationLanguageModelCorrector(chunkResponder: { _, transcript, _ in
            capturedTranscript.set(transcript)
            return transcript
        })
        let vocabulary = VocabularySnapshot(
            terms: ["DevType", "Kubernetes"],
            replacements: [
                "dev type": "DevType",
                "k8s": "Kubernetes"
            ]
        )
        let verbatimPolicy = CorrectionPolicy(
            tone: .exact,
            allowDisfluencyRemoval: false,
            allowFalseStartRemoval: false,
            allowSpokenPunctuation: false,
            allowNumberFormatting: false,
            preserveProtectedSpans: true
        )
        let raw = RawTranscript(
            text: "use dev type with k8s",
            localeIdentifier: "en_US",
            providerID: "test.speech",
            modelVersion: "1"
        )

        let final = await CorrectionPipeline.execute(
            rawTranscript: raw,
            corrector: corrector,
            policy: verbatimPolicy,
            vocabulary: vocabulary,
            deadline: Date().addingTimeInterval(5),
            privacyRoute: .onDeviceOnly,
            sessionID: VoiceSessionID(),
            generation: SessionGeneration(rawValue: 1)
        )

        XCTAssertEqual(capturedTranscript.value, "use dev type with k8s")
        XCTAssertEqual(final.text, "use dev type with k8s")
        XCTAssertEqual(final.rawTranscript, raw)
        if case .accepted = final.validationOutcome {
            // Expected
        } else {
            XCTFail("Expected accepted outcome, got \(final.validationOutcome)")
        }
    }

    func testCorrectionPipelineProtectsURLsAndFilePathsWhileApplyingDictionaryForLLMCorrector() async {
        let capturedInstructions = LockedStringBox()
        let capturedTranscript = LockedStringBox()
        let corrector = FoundationLanguageModelCorrector(chunkResponder: { instructions, transcript, _ in
            capturedInstructions.set(instructions)
            capturedTranscript.set(transcript)
            return "Check https://k8s.io/dev and /usr/local/dev/k8s for Kubernetes."
        })
        let vocabulary = VocabularySnapshot(
            terms: ["Kubernetes", "DevType"],
            replacements: [
                "k8s": "Kubernetes",
                "dev": "DevType"
            ]
        )
        let raw = RawTranscript(
            text: "check https://k8s.io/dev and /usr/local/dev/k8s for k8s",
            localeIdentifier: "en_US",
            providerID: "test.speech",
            modelVersion: "1"
        )

        let final = await CorrectionPipeline.execute(
            rawTranscript: raw,
            corrector: corrector,
            policy: CorrectionPolicy(),
            vocabulary: vocabulary,
            deadline: Date().addingTimeInterval(5),
            privacyRoute: .onDeviceOnly,
            sessionID: VoiceSessionID(),
            generation: SessionGeneration(rawValue: 1)
        )

        XCTAssertEqual(
            capturedTranscript.value,
            "check https://k8s.io/dev and /usr/local/dev/k8s for Kubernetes"
        )
        XCTAssertTrue(capturedInstructions.value?.contains("`https://k8s.io/dev`") == true)
        XCTAssertTrue(capturedInstructions.value?.contains("`/usr/local/dev/k8s`") == true)
        XCTAssertTrue(capturedInstructions.value?.contains("`Kubernetes`") == true)
        XCTAssertEqual(
            final.text,
            "Check https://k8s.io/dev and /usr/local/dev/k8s for Kubernetes."
        )
        XCTAssertEqual(final.rawTranscript, raw)
        if case .accepted = final.validationOutcome {
            // Expected
        } else {
            XCTFail("Expected accepted outcome, got \(final.validationOutcome)")
        }
    }

    func testCorrectionPipelineRejectsLLMOutputThatCorruptsSubstitutedDictionaryTerm() async {
        let corrector = StubCorrector(
            id: "mock.llm",
            behavior: .returns("Deploy DevType on Kubernets today.")
        )
        let vocabulary = VocabularySnapshot(
            terms: ["DevType", "Kubernetes"],
            replacements: [
                "dev type": "DevType",
                "k8s": "Kubernetes"
            ]
        )
        let raw = RawTranscript(
            text: "deploy dev type on k8s today",
            localeIdentifier: "en_US",
            providerID: "test.speech",
            modelVersion: "1"
        )

        let final = await CorrectionPipeline.execute(
            rawTranscript: raw,
            corrector: corrector,
            policy: CorrectionPolicy(),
            vocabulary: vocabulary,
            deadline: Date().addingTimeInterval(5),
            privacyRoute: .onDeviceOnly,
            sessionID: VoiceSessionID(),
            generation: SessionGeneration(rawValue: 1)
        )

        XCTAssertEqual(final.text, raw.text)
        XCTAssertEqual(final.rawTranscript, raw)
        XCTAssertEqual(final.validationOutcome, .fallbackToRaw(reason: .correctionProtectedSpanAltered))
    }

    func testCorrectionPipelineValidatesMultiWordDictionaryExpansionAgainstNormalizedBaseline() async {
        let corrector = StubCorrector(
            id: "mock.llm",
            behavior: .returns("Open DevType Desktop App now.")
        )
        let vocabulary = VocabularySnapshot(
            terms: ["DevType Desktop App"],
            replacements: [
                "dt": "DevType Desktop App"
            ]
        )
        let raw = RawTranscript(
            text: "open dt now",
            localeIdentifier: "en_US",
            providerID: "test.speech",
            modelVersion: "1"
        )

        let final = await CorrectionPipeline.execute(
            rawTranscript: raw,
            corrector: corrector,
            policy: CorrectionPolicy(),
            vocabulary: vocabulary,
            deadline: Date().addingTimeInterval(5),
            privacyRoute: .onDeviceOnly,
            sessionID: VoiceSessionID(),
            generation: SessionGeneration(rawValue: 1)
        )

        XCTAssertEqual(final.text, "Open DevType Desktop App now.")
        XCTAssertEqual(final.rawTranscript, raw)
        if case .accepted = final.validationOutcome {
            // Expected
        } else {
            XCTFail("Expected accepted outcome, got \(final.validationOutcome)")
        }
    }

    // MARK: - Gemini Speech Adapter Steering Prompt

    func testGeminiAdapterForwardsSpokenReplacementPairsAndFallsBackToTerms() async throws {
        let originalVerbatim = VoicePreferences.isVerbatimModeEnabled
        defer { VoicePreferences.isVerbatimModeEnabled = originalVerbatim }
        VoicePreferences.isVerbatimModeEnabled = false

        let audioURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("gemini-vocab-\(UUID().uuidString).wav")
        try Data([0, 1, 2, 3]).write(to: audioURL)
        defer { try? FileManager.default.removeItem(at: audioURL) }

        let capturedPrompt = LockedStringBox()
        let adapter = GeminiSpeechAdapter(
            consentGranted: { true },
            credentialState: { .available("test-key") },
            transcribe: { _, _, _, prompt, _, _ in
                capturedPrompt.set(prompt)
                return GeminiTranscriptionResult(text: "ok", rawText: "ok")
            }
        )

        // 1. Full spoken -> replacement pairs are forwarded.
        let pairedRequest = makeSpeechRequest(
            audioURL: audioURL,
            vocabulary: VocabularySnapshot(
                terms: ["DevType", "Kubernetes"],
                replacements: ["dev type": "DevType", "k8s": "Kubernetes"]
            ),
            privacyRoute: .cloudPermitted
        )
        for try await _ in adapter.transcribe(pairedRequest) {}
        let pairedPrompt = try XCTUnwrap(capturedPrompt.value)
        XCTAssertTrue(pairedPrompt.contains("\"dev type\" → \"DevType\""))
        XCTAssertTrue(pairedPrompt.contains("\"k8s\" → \"Kubernetes\""))
        XCTAssertFalse(pairedPrompt.contains("\"DevType\" → \"DevType\""))

        // 2. Falls back to terms when replacements is empty (e.g. legacy snapshot).
        let termsOnlyRequest = makeSpeechRequest(
            audioURL: audioURL,
            vocabulary: VocabularySnapshot(terms: ["SwiftPM"]),
            privacyRoute: .cloudPermitted
        )
        for try await _ in adapter.transcribe(termsOnlyRequest) {}
        let termsOnlyPrompt = try XCTUnwrap(capturedPrompt.value)
        XCTAssertTrue(termsOnlyPrompt.contains("\"SwiftPM\" → \"SwiftPM\""))

        // 3. Omits vocabulary block when both replacements and terms are empty.
        let emptyRequest = makeSpeechRequest(
            audioURL: audioURL,
            vocabulary: VocabularySnapshot(),
            privacyRoute: .cloudPermitted
        )
        for try await _ in adapter.transcribe(emptyRequest) {}
        let emptyPrompt = try XCTUnwrap(capturedPrompt.value)
        XCTAssertFalse(emptyPrompt.contains("Spell these terms exactly"))
    }

    // MARK: - WhisperCppServerAdapter Prompt Forwarding

    func testWhisperAdapterAppendsBoundedPromptFieldAndOmitsWhenEmpty() async throws {
        let audioURL = try makeWAVFile(sampleCount: 100)
        defer { try? FileManager.default.removeItem(at: audioURL) }

        let capturedBody = LockedDataBox()
        let adapter = WhisperCppServerAdapter(
            endpointURL: URL(string: "http://127.0.0.1:8080/inference")!,
            transport: { request, _ in
                capturedBody.set(request.httpBody)
                let response = HTTPURLResponse(
                    url: request.url!,
                    statusCode: 200,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": "application/json"]
                )!
                return (Data("{\"text\":\"ok\"}".utf8), response)
            }
        )

        XCTAssertTrue(adapter.descriptor.supportsContextualStrings)

        // 1. Non-empty vocabulary appends a `prompt` multipart field.
        let withVocab = makeSpeechRequest(
            audioURL: audioURL,
            vocabulary: VocabularySnapshot(
                terms: ["DevType", "Kubernetes", "SwiftPM"],
                replacements: ["dev type": "DevType", "k8s": "Kubernetes", "swift pm": "SwiftPM"]
            ),
            privacyRoute: .localNetworkOnly
        )
        for try await _ in adapter.transcribe(withVocab) {}
        let bodyWithVocab = try XCTUnwrap(capturedBody.value)
        // The multipart body carries binary WAV bytes, so match the ASCII form field on raw bytes.
        XCTAssertNotNil(bodyWithVocab.range(of: Data("name=\"prompt\"\r\n\r\nDevType, Kubernetes, SwiftPM\r\n".utf8)))

        // 2. Empty vocabulary omits the `prompt` multipart field.
        let withoutVocab = makeSpeechRequest(
            audioURL: audioURL,
            vocabulary: VocabularySnapshot(),
            privacyRoute: .localNetworkOnly
        )
        for try await _ in adapter.transcribe(withoutVocab) {}
        let bodyWithoutVocab = try XCTUnwrap(capturedBody.value)
        XCTAssertNil(bodyWithoutVocab.range(of: Data("name=\"prompt\"".utf8)))

        // 3. Large dictionaries are capped within `maximumPromptCharacters`.
        let largeTerms = (0..<200).map { "CustomTermNumber\($0)" }
        let bounded = try XCTUnwrap(WhisperCppServerAdapter.vocabularyPrompt(from: largeTerms))
        XCTAssertLessThanOrEqual(bounded.count, WhisperCppServerAdapter.maximumPromptCharacters)
        XCTAssertTrue(bounded.hasPrefix("CustomTermNumber0, "))
        XCTAssertNil(WhisperCppServerAdapter.vocabularyPrompt(from: ["", "   ", "\n"]))
    }

    // MARK: - Helpers

    private func makeWAVFile(sampleCount: Int) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("whisper-vocab-\(UUID().uuidString).wav")
        let pcm = Data(repeating: 0, count: sampleCount * MemoryLayout<Int16>.size)
        try WhisperAudioPayload.wavContainer(
            pcm: pcm,
            sampleRate: 16_000,
            channels: 1,
            bitsPerSample: 16
        ).write(to: url)
        return url
    }

    private func makeSpeechRequest(
        audioURL: URL,
        vocabulary: VocabularySnapshot,
        privacyRoute: PrivacyRoute
    ) -> SpeechRequest {
        SpeechRequest(
            sessionID: VoiceSessionID(),
            generation: SessionGeneration(rawValue: 1),
            audio: AudioArtifact(
                fileURL: audioURL,
                format: audioURL.pathExtension,
                sampleRate: 16_000,
                channelCount: 1,
                frameCount: 100,
                durationSeconds: 0.01,
                byteCount: 244,
                sha256Hex: "redacted",
                gapCount: 0
            ),
            locale: Locale(identifier: "en_US"),
            vocabulary: vocabulary,
            deadline: Date().addingTimeInterval(10),
            privacyRoute: privacyRoute
        )
    }
}

private final class LockedStringBox: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: String?

    var value: String? { lock.withLock { storage } }
    func set(_ value: String?) { lock.withLock { storage = value } }
}

private final class LockedDataBox: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: Data?

    var value: Data? { lock.withLock { storage } }
    func set(_ value: Data?) { lock.withLock { storage = value } }
}
