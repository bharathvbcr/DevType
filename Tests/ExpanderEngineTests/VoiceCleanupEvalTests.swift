import Foundation
import XCTest
@testable import ExpanderEngine

/// Offline deterministic evaluation suite for `DeterministicCorrector`, dictionary regex
/// caching, and content-free `VoiceFinishLatencyTrace` recording.
///
/// Runs 100% deterministically with zero network calls, Apple Foundation Models, or Ollama
/// dependencies.
final class VoiceCleanupEvalTests: XCTestCase {
    private struct CleanupEvalCorpus: Decodable {
        let schemaVersion: Int
        let description: String
        let cases: [CleanupEvalCase]
    }

    private struct CleanupEvalCase: Decodable {
        let id: String
        let category: String
        let input: String
        let expected: String
        let tone: String?
        let vocabularyTerms: [String]?
        let vocabularyReplacements: [String: String]?
        let protectedTokens: [String]?
    }

    private func loadCorpus() throws -> CleanupEvalCorpus {
        let url = try XCTUnwrap(
            Bundle.module.resourceURL?.appendingPathComponent("Fixtures/voice-cleanup-corpus.json"),
            "Missing bundled Fixtures/voice-cleanup-corpus.json"
        )
        let data = try Data(contentsOf: url)
        return try JSONDecoder().decode(CleanupEvalCorpus.self, from: data)
    }

    // MARK: - 1. Labeled Offline Cleanup Evaluation Corpus

    func testDeterministicCleanupCorpusMatchesExpectedWithZeroProtectedMutations() async throws {
        let corpus = try loadCorpus()
        XCTAssertEqual(corpus.schemaVersion, 1)
        XCTAssertGreaterThanOrEqual(corpus.cases.count, 20)

        let categories = Set(corpus.cases.map(\.category))
        let requiredCategories: Set<String> = [
            "spoken_self_correction",
            "english_hesitation",
            "korean_hesitation",
            "japanese_hesitation",
            "spoken_punctuation",
            "custom_dictionary",
            "protected_spans"
        ]
        XCTAssertTrue(
            requiredCategories.isSubset(of: categories),
            "Missing required cleanup eval categories: \(requiredCategories.subtracting(categories))"
        )

        let corrector = DeterministicCorrector()
        var protectedMutationCount = 0

        for testCase in corpus.cases {
            let tone = testCase.tone.flatMap(CorrectionTone.init(rawValue:)) ?? .standard
            let policy = CorrectionPolicy(tone: tone)
            let vocabulary = VocabularySnapshot(
                terms: testCase.vocabularyTerms ?? [],
                replacements: testCase.vocabularyReplacements ?? [:]
            )
            let protectedSpans = ProtectedSpanExtractor.extract(
                from: testCase.input,
                dictionaryTerms: vocabulary.terms
            )
            let request = CorrectionRequest(
                sessionID: VoiceSessionID(),
                generation: SessionGeneration(rawValue: 1),
                rawTranscript: testCase.input,
                policy: policy,
                vocabulary: vocabulary,
                protectedSpans: protectedSpans,
                deadline: Date().addingTimeInterval(5),
                privacyRoute: .onDeviceOnly
            )

            let candidate = try await corrector.correct(request)
            XCTAssertEqual(
                candidate.text,
                testCase.expected,
                "Case '\(testCase.id)' [\(testCase.category)] mismatch.\n  in : \(testCase.input)\n  out: \(candidate.text)\n  exp: \(testCase.expected)"
            )

            for token in testCase.protectedTokens ?? [] where !candidate.text.contains(token) {
                protectedMutationCount += 1
                XCTFail(
                    "Case '\(testCase.id)' mutated protected token '\(token)'.\n  in : \(testCase.input)\n  out: \(candidate.text)"
                )
            }
        }

        XCTAssertEqual(protectedMutationCount, 0, "Expected zero false-positive mutations on protected tokens")
    }

    // MARK: - 2. Dictionary Regex Cache

    func testDeterministicCorrectorCachesCompiledDictionaryRegexesAcrossCalls() async throws {
        DeterministicCorrector.clearDictionaryRegexCacheForTesting()
        defer { DeterministicCorrector.clearDictionaryRegexCacheForTesting() }

        let corrector = DeterministicCorrector()
        let firstVocabulary = VocabularySnapshot(
            terms: ["DevType", "Gemini", "FLAC"],
            replacements: [
                "dev type": "DevType",
                "gemini": "Gemini",
                "flac": "FLAC"
            ]
        )

        for iteration in 0..<5 {
            let request = CorrectionRequest(
                sessionID: VoiceSessionID(),
                generation: SessionGeneration(rawValue: UInt64(iteration + 1)),
                rawTranscript: "run dev type with gemini and flac",
                policy: CorrectionPolicy(),
                vocabulary: firstVocabulary,
                protectedSpans: [],
                deadline: Date().addingTimeInterval(5),
                privacyRoute: .onDeviceOnly
            )
            let candidate = try await corrector.correct(request)
            XCTAssertEqual(candidate.text, "Run DevType with Gemini and FLAC")
        }

        XCTAssertEqual(
            DeterministicCorrector.dictionaryRegexCompilationCountForTesting,
            firstVocabulary.replacements.count,
            "Repeated calls with the same vocabulary snapshot must reuse cached NSRegularExpressions"
        )

        let secondVocabulary = VocabularySnapshot(
            terms: ["DevType", "Whisper"],
            replacements: [
                "dev type": "DevType",
                "whisper": "Whisper"
            ]
        )
        let secondRequest = CorrectionRequest(
            sessionID: VoiceSessionID(),
            generation: SessionGeneration(rawValue: 99),
            rawTranscript: "run dev type with whisper",
            policy: CorrectionPolicy(),
            vocabulary: secondVocabulary,
            protectedSpans: [],
            deadline: Date().addingTimeInterval(5),
            privacyRoute: .onDeviceOnly
        )
        let secondCandidate = try await corrector.correct(secondRequest)
        XCTAssertEqual(secondCandidate.text, "Run DevType with Whisper")
        XCTAssertEqual(
            DeterministicCorrector.dictionaryRegexCompilationCountForTesting,
            firstVocabulary.replacements.count + secondVocabulary.replacements.count,
            "Distinct vocabulary snapshots should compile once and cache independently"
        )
    }

    // MARK: - 3. Content-Free VoiceFinishLatencyTrace Privacy & Recording

    func testFinishLatencyTraceIsStrictlyContentFreeAndSanitizesDurations() throws {
        let secret = "private transcript /Users/person/audio.wav SecretAppTitle"
        let provider = VoiceFinishLatencyTrace.provider(forID: secret)
        XCTAssertEqual(provider, .unknown)

        let trace = VoiceFinishLatencyTrace(
            generation: 7,
            speechProvider: provider,
            correctionProvider: VoiceFinishLatencyTrace.provider(forID: DeterministicCorrector.providerID),
            audioFinalizeMs: -3.5,
            flacEncodeMs: .nan,
            recognitionMs: 12.25,
            correctionMs: 1.5,
            diffMs: .infinity,
            deliveryMs: 2.75,
            totalStopToInsertMs: 18.5
        )

        XCTAssertEqual(trace.audioFinalizeMs, 0)
        XCTAssertEqual(trace.flacEncodeMs, 0)
        XCTAssertEqual(trace.diffMs, 0)
        XCTAssertEqual(trace.recognitionMs, 12.25, accuracy: 0.0001)
        XCTAssertEqual(trace.correctionProvider, .deterministicCorrector)

        let encoded = try JSONEncoder().encode(trace)
        let jsonString = try XCTUnwrap(String(data: encoded, encoding: .utf8))
        XCTAssertFalse(jsonString.contains(secret))

        let jsonObject = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: encoded) as? [String: Any]
        )
        let allowedKeys: Set<String> = [
            "id",
            "recordedAt",
            "generation",
            "speechProvider",
            "correctionProvider",
            "audioFinalizeMs",
            "flacEncodeMs",
            "recognitionMs",
            "correctionMs",
            "diffMs",
            "deliveryMs",
            "totalStopToInsertMs"
        ]
        XCTAssertTrue(
            Set(jsonObject.keys).isSubset(of: allowedKeys),
            "Unexpected keys in VoiceFinishLatencyTrace JSON: \(Set(jsonObject.keys).subtracting(allowedKeys))"
        )
    }

    func testDiagnosticsRecorderStoresAndUpdatesFinishLatencyTraces() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-finish-latency-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let recorder = VoiceDiagnosticsRecorder(
            traceURL: directory.appendingPathComponent("voice-diagnostics.log"),
            terminalManifestURL: directory.appendingPathComponent("voice-terminal-manifest.json")
        )
        let trace = VoiceFinishLatencyTrace(
            generation: 42,
            speechProvider: .gemini,
            correctionProvider: .deterministicCorrector,
            audioFinalizeMs: 2.1,
            flacEncodeMs: 8.4,
            recognitionMs: 11.2,
            correctionMs: 0.9,
            diffMs: nil,
            deliveryMs: 1.3,
            totalStopToInsertMs: 23.9
        )
        recorder.recordFinishLatency(trace)
        recorder.updateFinishLatencyDiffMs(0.65, forTraceID: trace.id)

        let stored = recorder.recentFinishLatencyTraces(limit: 5)
        XCTAssertEqual(stored.count, 1)
        XCTAssertEqual(stored.first?.id, trace.id)
        XCTAssertEqual(stored.first?.flacEncodeMs ?? -1, 8.4, accuracy: 0.0001)
        XCTAssertEqual(stored.first?.diffMs ?? -1, 0.65, accuracy: 0.0001)

        recorder.clearFinishLatencyTraces()
        XCTAssertTrue(recorder.recentFinishLatencyTraces().isEmpty)
    }
}
