import ExpanderEngine
import Foundation
import TestWindowShield
@testable import VoiceEvalCore
import XCTest

final class VoiceEvalCoreTests: XCTestCase {

    // MARK: - WER and CER Math

    func testWordErrorRateAndCharacterErrorRateExactMatch() {
        let ref = "Schedule the design review for Tuesday morning."
        let hyp = "schedule the design review for tuesday morning"
        XCTAssertEqual(VoiceEvalMetrics.wordErrorRate(reference: ref, hypothesis: hyp), 0.0, accuracy: 0.0_001)
        XCTAssertEqual(
            VoiceEvalMetrics.characterErrorRate(reference: "hello world", hypothesis: "HELLO   world"),
            0.0,
            accuracy: 0.0_001
        )
    }

    func testWordErrorRateSubstitutionsDeletionsAndInsertions() {
        // Reference: 5 words. Substitution (1) + Deletion (1) + Insertion (1) => 3/5 = 0.6
        let counts = VoiceEvalMetrics.editDistance(
            reference: ["the", "quick", "brown", "fox", "jumps"],
            hypothesis: ["the", "fast", "brown", "dog", "jumps", "high"]
        )
        XCTAssertEqual(counts.substitutions, 2)
        XCTAssertEqual(counts.deletions, 0)
        XCTAssertEqual(counts.insertions, 1)
        XCTAssertEqual(counts.errorRate, 0.6, accuracy: 0.0_001)

        let wer = VoiceEvalMetrics.wordErrorRate(
            reference: "deploy the patch now",
            hypothesis: "deploy patch"
        )
        XCTAssertEqual(wer, 0.5, accuracy: 0.0_001)
    }

    func testEmptyReferenceAndSilenceFalsePositiveScoring() {
        XCTAssertEqual(VoiceEvalMetrics.wordErrorRate(reference: "", hypothesis: ""), 0.0, accuracy: 0.0_001)
        XCTAssertEqual(VoiceEvalMetrics.wordErrorRate(reference: "", hypothesis: "thank you"), 1.0, accuracy: 0.0_001)
        XCTAssertEqual(VoiceEvalMetrics.characterErrorRate(reference: "", hypothesis: ""), 0.0, accuracy: 0.0_001)
        XCTAssertEqual(VoiceEvalMetrics.characterErrorRate(reference: "", hypothesis: "uh"), 1.0, accuracy: 0.0_001)

        let silentClip = VoiceEvalClip(
            id: "silence-test",
            audioFile: "Audio/silence-empty-01.wav",
            sha256: "0",
            category: .silence,
            noiseBand: .silent,
            lengthBand: .short,
            durationSeconds: 1.0,
            frameCount: 16_000,
            byteCount: 32_044,
            referenceTranscript: "",
            isSilentOrTooShort: true
        )

        let cleanSilence = VoiceEvalMetrics.score(clip: silentClip, rawHypothesis: "", finalHypothesis: "")
        XCTAssertFalse(cleanSilence.silentFalsePositive)
        XCTAssertFalse(cleanSilence.silentFalseNegative)

        let hallucinatedSilence = VoiceEvalMetrics.score(
            clip: silentClip,
            rawHypothesis: "Thank you for watching.",
            finalHypothesis: "Thank you for watching."
        )
        XCTAssertTrue(hallucinatedSilence.silentFalsePositive)
        XCTAssertEqual(hallucinatedSilence.postCorrectionWER, 1.0, accuracy: 0.0_001)
    }

    func testProtectedSpanPreservationAndDictionaryExactMatch() {
        let clip = VoiceEvalClip(
            id: "tech-test",
            audioFile: "Audio/tech-url-email-02.wav",
            sha256: "0",
            category: .technical,
            noiseBand: .quiet,
            lengthBand: .medium,
            durationSeconds: 2.0,
            frameCount: 32_000,
            byteCount: 64_044,
            referenceTranscript: "Open https://github.com/bharathvbcr/DevType or email security@devtype.app for v1.5.0.",
            expectedProtectedSpans: [
                "https://github.com/bharathvbcr/DevType",
                "security@devtype.app",
                "v1.5.0"
            ],
            dictionaryTerms: ["DevType"]
        )

        let perfect = VoiceEvalMetrics.score(
            clip: clip,
            rawHypothesis: clip.referenceTranscript,
            finalHypothesis: clip.referenceTranscript
        )
        XCTAssertEqual(perfect.protectedSpansExpected, 3)
        XCTAssertEqual(perfect.protectedSpansPreserved, 3)
        XCTAssertEqual(perfect.dictionaryTermsExpected, 1)
        XCTAssertEqual(perfect.dictionaryTermsMatched, 1)

        // Altered version number and wrong dictionary casing must reduce preservation/match rates.
        let degraded = VoiceEvalMetrics.score(
            clip: clip,
            rawHypothesis: clip.referenceTranscript,
            finalHypothesis: "Open https://github.com/bharathvbcr/devtype or email security@devtype.app for v1.6.0."
        )
        XCTAssertEqual(degraded.protectedSpansPreserved, 1)
        XCTAssertEqual(degraded.dictionaryTermsMatched, 0)
    }

    // MARK: - Committed Corpus & Manifest Validation

    func testBundledCommittedAudioCorpusIsValidAndComplete() throws {
        let corpus = try VoiceEvalCorpus.loadBundledDefault()
        XCTAssertGreaterThanOrEqual(corpus.manifest.clips.count, VoiceEvalCorpus.minimumClipCount)
        XCTAssertEqual(corpus.manifest.license, "CC0-1.0")
        XCTAssertNoThrow(try corpus.validate(minimumClips: VoiceEvalCorpus.minimumClipCount, verifyDigests: true))

        let categories = Set(corpus.manifest.clips.map(\.category))
        XCTAssertTrue(VoiceEvalCorpus.requiredCategories.isSubset(of: categories))
    }

    func testManifestValidationDetectsMissingAudioFixture() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("voice-eval-missing-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let clip = VoiceEvalClip(
            id: "missing-clip-01",
            audioFile: "Audio/does-not-exist.wav",
            sha256: "deadbeef",
            category: .clean,
            noiseBand: .quiet,
            lengthBand: .short,
            durationSeconds: 1.0,
            frameCount: 16_000,
            byteCount: 32_044,
            referenceTranscript: "Hello world."
        )
        let manifest = VoiceEvalManifest(
            consentAttestation: "Consented test clip",
            clips: [clip]
        )
        let corpus = VoiceEvalCorpus(manifest: manifest, baseDirectory: tempDir)

        XCTAssertThrowsError(try corpus.validate(minimumClips: 1, verifyDigests: false)) { error in
            guard case VoiceEvalCorpusError.missingAudioFixture(let clipID, _) = error else {
                XCTFail("Expected missingAudioFixture error, got \(error)")
                return
            }
            XCTAssertEqual(clipID, "missing-clip-01")
        }
    }

    func testManifestValidationRejectsModelGeneratedPseudoLabels() throws {
        let bundled = try VoiceEvalCorpus.loadBundledDefault()
        guard let first = bundled.manifest.clips.first else {
            XCTFail("Expected bundled clips")
            return
        }
        let pseudoClip = VoiceEvalClip(
            id: first.id,
            audioFile: first.audioFile,
            sha256: first.sha256,
            category: first.category,
            noiseBand: first.noiseBand,
            lengthBand: first.lengthBand,
            durationSeconds: first.durationSeconds,
            frameCount: first.frameCount,
            byteCount: first.byteCount,
            referenceTranscript: first.referenceTranscript,
            transcriptVerifiedBy: "whisper-large-v3"
        )
        let manifest = VoiceEvalManifest(
            consentAttestation: "Test",
            clips: [pseudoClip]
        )
        let corpus = VoiceEvalCorpus(manifest: manifest, baseDirectory: bundled.baseDirectory)

        XCTAssertThrowsError(try corpus.validate(minimumClips: 1, verifyDigests: false)) { error in
            guard case VoiceEvalCorpusError.unverifiedTranscript(let clipID, let verifiedBy) = error else {
                XCTFail("Expected unverifiedTranscript error, got \(error)")
                return
            }
            XCTAssertEqual(clipID, first.id)
            XCTAssertEqual(verifiedBy, "whisper-large-v3")
        }
    }

    // MARK: - Empirical Noise Floor & Regression Gate

    func testEmpiricalNoiseFloorComputation() {
        let floor = EmpiricalNoiseFloor.compute(samples: [100.0, 120.0, 110.0, 115.0, 130.0], minimumFloor: 1.0)
        XCTAssertEqual(floor.sampleCount, 5)
        XCTAssertEqual(floor.median, 115.0, accuracy: 0.001)
        XCTAssertEqual(floor.min, 100.0, accuracy: 0.001)
        XCTAssertEqual(floor.max, 130.0, accuracy: 0.001)
        XCTAssertEqual(floor.range, 30.0, accuracy: 0.001)
        XCTAssertEqual(floor.noiseFloor, 30.0, accuracy: 0.001)
    }

    func testNoiseFloorRegressionGateToleratesNoiseAndCatchesTrueRegression() {
        let ref = VoiceMetricBaseline(
            baseline: 100.0,
            ceiling: 500.0,
            noiseFloor: 35.0,
            provenance: "test"
        )

        // Within baseline + noiseFloor (135 ms) and baseline * 1.2 (120 ms): passes.
        let withinNoise = VoiceEvalRegressionGate.evaluateLatencyMetric(
            name: "voice.stop_to_text_ms",
            measuredMs: 130.0,
            reference: ref,
            maxRegressionFactor: 1.2
        )
        XCTAssertTrue(withinNoise.isEmpty)

        // Above both baseline + noiseFloor (135 ms) and baseline * 1.2 (120 ms): fails.
        let regressed = VoiceEvalRegressionGate.evaluateLatencyMetric(
            name: "voice.stop_to_text_ms",
            measuredMs: 180.0,
            reference: ref,
            maxRegressionFactor: 1.2
        )
        XCTAssertTrue(regressed.contains { $0.code == "latency_regression" })

        // Above hard ceiling (500 ms): fails with ceiling violation.
        let overCeiling = VoiceEvalRegressionGate.evaluateLatencyMetric(
            name: "voice.stop_to_text_ms",
            measuredMs: 650.0,
            reference: ref,
            maxRegressionFactor: 2.0
        )
        XCTAssertTrue(overCeiling.contains { $0.code == "latency_ceiling_exceeded" })
    }

    func testBaselineValidationForbidsProvisionalRowsByDefault() {
        let provisional = VoiceEvalBaseline(
            calibration: VoiceBaselineCalibration(
                sampleCount: 5,
                runner: "xcode-27",
                gitSHA: "ce9f7e96e52eed6a146e1ce6d037254511a54095",
                macosVersion: "macOS 27.0.1",
                hardwareModel: "Mac16,1",
                measuredAt: "2026-12-31T20:00:00Z",
                provisional: true
            ),
            latencyMetrics: [:]
        )
        XCTAssertThrowsError(try provisional.validate(forbidProvisional: true))
        XCTAssertNoThrow(try provisional.validate(forbidProvisional: false))
    }

    // MARK: - Privacy Guard & Fault Injection

    func testCLIOptionsRejectCloudProviderByDefault() {
        XCTAssertThrowsError(try VoiceEvalCLIOptions.parse(["--provider", "gemini"]))
        XCTAssertThrowsError(try VoiceEvalCLIOptions.parse(["--provider", "cloud"]))
        let parsed = try? VoiceEvalCLIOptions.parse(["--provider", "whisper", "--calibrate-samples", "5"])
        XCTAssertEqual(parsed?.provider, .whisper)
        XCTAssertEqual(parsed?.privacyRoute, .onDeviceOnly)
        XCTAssertEqual(parsed?.calibrateSamples, 5)
    }

    func testFaultInjectionSuiteRecoversAllCrashedSessionsWithZeroWrongAppDeliveries() throws {
        let corpus = try VoiceEvalCorpus.loadBundledDefault()
        let summary = VoiceEvalFaultInjection.runSuite(corpus: corpus)

        XCTAssertEqual(summary.injectedFaultScenarios, 3)
        XCTAssertEqual(summary.recoveredSessions, 3)
        XCTAssertEqual(summary.crashRecoveryRate, 1.0, accuracy: 0.0_001)
        XCTAssertEqual(summary.wrongAppDeliveries, 0)
        XCTAssertEqual(summary.wrongAppDeliveryRate, 0.0, accuracy: 0.0_001)
        XCTAssertEqual(summary.lostTextCount, 0)
        XCTAssertEqual(summary.lostTextRate, 0.0, accuracy: 0.0_001)
    }

    func testPrivacySafeReportEmitsZeroTranscriptText() throws {
        let secretPhrase = "CONFIDENTIAL_TRANSCRIPT_SHOULD_NEVER_APPEAR_IN_REPORT"
        let clip = VoiceEvalClip(
            id: "privacy-check-01",
            audioFile: "Audio/clean-short-01.wav",
            sha256: "0",
            category: .clean,
            noiseBand: .quiet,
            lengthBand: .short,
            durationSeconds: 1.0,
            frameCount: 16_000,
            byteCount: 32_044,
            referenceTranscript: secretPhrase
        )
        let score = VoiceEvalMetrics.score(
            clip: clip,
            rawHypothesis: secretPhrase,
            finalHypothesis: secretPhrase
        )
        let trace = VoiceFinishLatencyTrace(
            speechProvider: .whisperCpp,
            correctionProvider: .deterministic,
            recognitionMs: 120.0,
            correctionMs: 5.0,
            totalStopToInsertMs: 130.0
        )
        let providerResult = VoiceProviderEvalResult(
            speechProvider: .whisperCpp,
            correctionProvider: .deterministic,
            privacyRoute: .onDeviceOnly,
            clipScores: [score],
            stageLatency: VoiceStageLatencySummary.from(traces: [trace])
        )
        let report = VoiceEvalReport(
            generatedAt: "2026-12-31T20:00:00Z",
            corpusVersion: "1.0.0",
            provenance: VoiceBaselineCalibration(
                sampleCount: 1,
                runner: "local",
                gitSHA: "ce9f7e96e52eed6a146e1ce6d037254511a54095",
                macosVersion: "macOS 27.0.1",
                hardwareModel: "Mac16,1",
                measuredAt: "2026-12-31T20:00:00Z",
                provisional: false
            ),
            providers: [providerResult],
            reliability: VoiceReliabilitySummary(
                injectedFaultScenarios: 3,
                recoveredSessions: 3,
                deliveryAttempts: 4,
                wrongAppDeliveries: 0,
                lostTextCount: 0
            ),
            passed: true
        )

        let jsonString = try XCTUnwrap(String(bytes: try report.encodeJSON(), encoding: .utf8))
        let markdownString = VoiceEvalMarkdownRenderer.render(report)
        XCTAssertFalse(jsonString.contains(secretPhrase))
        XCTAssertFalse(markdownString.contains(secretPhrase))
        XCTAssertTrue(jsonString.contains("privacy-check-01"))
    }
}
