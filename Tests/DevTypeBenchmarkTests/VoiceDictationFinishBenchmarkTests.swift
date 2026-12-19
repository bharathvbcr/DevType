import AVFoundation
import BenchmarkTestSupport
import Foundation
import XCTest
@testable import ExpanderEngine

/// Release benchmarks for voice dictation stop-to-insert finish paths.
///
/// Covers component microbenchmarks (`DeterministicCorrector`, `TranscriptDiffEngine`,
/// `FLACEncoder`) and a headless end-to-end stop-to-insert pipeline run through
/// `VoiceSessionCoordinator`, `CorrectionPipeline`, `TranscriptDiffEngine`, and stubbed
/// capture, recognition, and delivery seams.
///
/// Lives in the release-clean `DevTypeBenchmarkTests` target so `DEVTYPE_BENCH_ONLY=1`
/// (`Scripts/run-benchmarks.sh --tier full`) compiles pure release binaries without `-DDEBUG`.
final class VoiceDictationFinishBenchmarkTests: XCTestCase {

    // MARK: - Helpers

    private actor BenchCaptureEngine: VoiceCaptureEngine {
        private let audioURL: URL
        private let durationSeconds: Double
        private let frameCount: Int64
        private let byteCount: Int64

        init(audioURL: URL, durationSeconds: Double, frameCount: Int64, byteCount: Int64) {
            self.audioURL = audioURL
            self.durationSeconds = durationSeconds
            self.frameCount = frameCount
            self.byteCount = byteCount
        }

        func setOnPCMBuffer(_ handler: (@Sendable (AVAudioPCMBuffer) -> Void)?) {}
        func setOnAudioLevelUpdate(_ handler: (@Sendable (Float) -> Void)?) {}
        func setOnInterruption(_ handler: (@Sendable (CaptureInterruption) -> Void)?) {}
        func startCapture(sessionDirectory: URL) async throws {}
        func cancelCapture() {}

        func stopCapture() async throws -> AudioArtifact {
            AudioArtifact(
                fileURL: audioURL,
                format: "wav",
                sampleRate: 16_000,
                channelCount: 1,
                frameCount: frameCount,
                durationSeconds: durationSeconds,
                byteCount: byteCount,
                sha256Hex: "bench-audio",
                gapCount: 0
            )
        }
    }

    private final class BenchSpeechRecognizer: SpeechRecognizer, @unchecked Sendable {
        let descriptor: SpeechProviderDescriptor
        private let transcript: String

        init(id: String = "bench.speech", transcript: String) {
            self.descriptor = SpeechProviderDescriptor(
                id: id,
                displayName: "Bench Speech",
                modelVersion: "bench-1",
                privacyRoute: .onDeviceOnly,
                supportsStreaming: false,
                supportsContextualStrings: true
            )
            self.transcript = transcript
        }

        func probe() async -> ProviderReadiness {
            .ready(ProviderEvidence(
                providerID: descriptor.id,
                modelVersion: descriptor.modelVersion,
                probeTimestamp: Date(),
                capabilities: ["bench"]
            ))
        }

        func transcribe(_ request: SpeechRequest) -> AsyncThrowingStream<SpeechEvent, Error> {
            let text = transcript
            let providerID = descriptor.id
            let modelVersion = descriptor.modelVersion
            return AsyncThrowingStream { continuation in
                continuation.yield(.segment(SpeechSegment(
                    segmentID: "bench-0",
                    revision: 1,
                    startSeconds: 0,
                    durationSeconds: request.audio.durationSeconds,
                    text: text,
                    confidence: 1.0,
                    finality: .final
                )))
                continuation.yield(.completed(SpeechCompletion(
                    rawTranscript: RawTranscript(
                        text: text,
                        localeIdentifier: request.locale.identifier,
                        confidence: 1.0,
                        providerID: providerID,
                        modelVersion: modelVersion,
                        latencyMs: 0,
                        audioSHA256: request.audio.sha256Hex,
                        isFinal: true
                    ),
                    finalSegmentCount: 1,
                    totalDurationSeconds: request.audio.durationSeconds
                )))
                continuation.finish()
            }
        }

        func cancel(sessionID: VoiceSessionID) async {}
    }

    private static func makeDictionaryVocabulary(entryCount: Int = 100) -> VocabularySnapshot {
        var replacements: [String: String] = [
            "dev type": "DevType",
            "k8s": "Kubernetes",
            "swift pm": "SwiftPM",
            "gemini": "Gemini",
            "git hub": "GitHub",
            "open api": "OpenAPI",
            "web socket": "WebSocket",
            "post gres": "PostgreSQL",
            "graph ql": "GraphQL",
            "type script": "TypeScript"
        ]
        var index = 0
        while replacements.count < entryCount {
            replacements["custom term \(index)"] = "CustomTerm\(index)"
            index += 1
        }
        let terms = Array(Set(replacements.values)).sorted()
        return VocabularySnapshot(terms: terms, replacements: replacements)
    }

    private static func makeSyntheticWAVData(
        durationSeconds: Double,
        sampleRate: UInt32
    ) -> (data: Data, frameCount: Int64) {
        let frames = Int(Double(sampleRate) * durationSeconds)
        let channels: UInt16 = 1
        let bitsPerSample: UInt16 = 16
        let byteRate = sampleRate * UInt32(channels) * UInt32(bitsPerSample / 8)
        let blockAlign = channels * (bitsPerSample / 8)
        let dataSize = UInt32(frames * Int(blockAlign))
        let riffSize = UInt32(36) + dataSize

        var wav = Data(capacity: 44 + Int(dataSize))
        wav.append(contentsOf: "RIFF".utf8)
        appendLittleEndian(riffSize, to: &wav)
        wav.append(contentsOf: "WAVE".utf8)
        wav.append(contentsOf: "fmt ".utf8)
        appendLittleEndian(UInt32(16), to: &wav)
        appendLittleEndian(UInt16(1), to: &wav) // PCM
        appendLittleEndian(channels, to: &wav)
        appendLittleEndian(sampleRate, to: &wav)
        appendLittleEndian(byteRate, to: &wav)
        appendLittleEndian(blockAlign, to: &wav)
        appendLittleEndian(bitsPerSample, to: &wav)
        wav.append(contentsOf: "data".utf8)
        appendLittleEndian(dataSize, to: &wav)

        let rate = Double(sampleRate)
        for index in 0..<frames {
            let angle = 2.0 * Double.pi * 440.0 * Double(index) / rate
            let sample = Int16(sin(angle) * 12_000.0)
            appendLittleEndian(sample, to: &wav)
        }
        return (wav, Int64(frames))
    }

    private static func appendLittleEndian<T: FixedWidthInteger>(_ value: T, to data: inout Data) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }

    // MARK: - Component Microbenchmarks

    func testDeterministicCorrectorWith100DictionaryRulesBenchmark() async throws {
        try BenchmarkGate.requireBenchMode()
        let corrector = DeterministicCorrector()
        let vocabulary = Self.makeDictionaryVocabulary(entryCount: 100)
        let rawText = """
        um please update dev type and k8s on Tuesday, sorry, Thursday period \
        check https://k8s.io/dev and /usr/local/bin/swift with --no-verify for release v2.4.1 comma \
        then run swift pm tests for gemini and post gres and graph ql period \
        the ER team verified custom term 12 and custom term 42 in 120ms period
        """
        let request = CorrectionRequest(
            sessionID: VoiceSessionID(),
            generation: SessionGeneration(rawValue: 1),
            rawTranscript: rawText,
            policy: CorrectionPolicy(),
            vocabulary: vocabulary,
            deadline: Date().addingTimeInterval(10),
            privacyRoute: .onDeviceOnly
        )

        // Warm dictionary regex cache once before timed runs.
        let warmupCandidate = try await corrector.correct(request)
        XCTAssertTrue(warmupCandidate.text.contains("DevType"))
        XCTAssertTrue(warmupCandidate.text.contains("Kubernetes"))
        XCTAssertTrue(warmupCandidate.text.contains("https://k8s.io/dev"))

        let iterationsPerRun = 20
        var bestMs = Double.infinity
        for _ in 0..<5 {
            let start = DispatchTime.now().uptimeNanoseconds
            var lastLength = 0
            for _ in 0..<iterationsPerRun {
                let candidate = try await corrector.correct(request)
                lastLength &+= candidate.text.utf8.count
            }
            let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds &- start) / 1_000_000.0
            XCTAssertGreaterThan(lastLength, 0)
            bestMs = min(bestMs, elapsedMs)
        }

        let ceilingMs = 100.0
        BenchmarkGate.recordMetric(
            id: "voice_finish.deterministic_corrector_dict_100",
            suite: "VoiceDictationFinishBenchmarkTests",
            measuredMs: bestMs,
            ceilingMs: ceilingMs,
            label: "DeterministicCorrector x20 with 100-entry dictionary"
        )
        let verdict = BenchmarkGate.verdict(measuredMs: bestMs, ceilingMs: ceilingMs)
        XCTAssertTrue(
            verdict.passed,
            String(format: "deterministic corrector %.2f ms exceeds ceiling %.0f ms", bestMs, ceilingMs)
        )
    }

    func testTranscriptDiff500TokensBenchmark() throws {
        try BenchmarkGate.requireBenchMode()
        var verbatimTokens: [String] = []
        var cleanedTokens: [String] = []
        verbatimTokens.reserveCapacity(500)
        cleanedTokens.reserveCapacity(450)
        for index in 0..<500 {
            if index % 10 == 3 {
                verbatimTokens.append("um")
                continue
            }
            let word = "token\(index)"
            verbatimTokens.append(word)
            cleanedTokens.append(word)
        }
        let verbatim = verbatimTokens.joined(separator: " ")
        let cleaned = cleanedTokens.joined(separator: " ")

        BenchmarkGate.assertWithin(
            "TranscriptDiffEngine 500-token LCS diff",
            metricID: "voice_finish.transcript_diff_500_tokens",
            suite: "VoiceDictationFinishBenchmarkTests",
            ceilingMs: 120,
            warmup: 1,
            runs: 5
        ) {
            let comparison = TranscriptDiffEngine.compare(verbatim: verbatim, cleaned: cleaned)
            if case .compared(let segments) = comparison {
                XCTAssertTrue(segments.contains(where: { $0.isCut }))
            } else {
                XCTFail("Expected compared diff segments for 500-token transcript")
            }
        }
    }

    func testFLACEncode5Seconds48kHzBenchmark() throws {
        try BenchmarkGate.requireBenchMode()
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-flac-bench-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let inputURL = tempDir.appendingPathComponent("synthetic-5s-48k.wav")
        let outputURL = tempDir.appendingPathComponent("encoded-16k.flac")
        let (wavData, _) = Self.makeSyntheticWAVData(durationSeconds: 5.0, sampleRate: 48_000)
        try wavData.write(to: inputURL)

        BenchmarkGate.assertWithin(
            "FLACEncoder 5s 48kHz->16kHz resample+encode",
            metricID: "voice_finish.flac_encode_5s_48k",
            suite: "VoiceDictationFinishBenchmarkTests",
            ceilingMs: 250,
            warmup: 1,
            runs: 5
        ) {
            try? FileManager.default.removeItem(at: outputURL)
            do {
                let result = try FLACEncoder.encode(inputURL: inputURL, outputURL: outputURL)
                XCTAssertGreaterThan(result.byteCount, 64)
            } catch {
                XCTFail("FLACEncoder.encode failed: \(error)")
            }
        }
    }

    // MARK: - End-to-End Headless Stop-to-Insert Pipeline Benchmark

    func testHeadlessStopToInsertPipelineBenchmark() async throws {
        try BenchmarkGate.requireBenchMode()
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-voice-e2e-bench-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let audioURL = tempDir.appendingPathComponent("capture-1s-16k.wav")
        let (wavData, frameCount) = Self.makeSyntheticWAVData(durationSeconds: 1.0, sampleRate: 16_000)
        try wavData.write(to: audioURL)

        let vocabulary = Self.makeDictionaryVocabulary(entryCount: 100)
        let rawTranscript = "um please ship dev type with k8s on Tuesday, sorry, Thursday period check https://k8s.io/dev"
        let speech = BenchSpeechRecognizer(transcript: rawTranscript)
        let corrector = DeterministicCorrector()
        let capture = BenchCaptureEngine(
            audioURL: audioURL,
            durationSeconds: 1.0,
            frameCount: frameCount,
            byteCount: Int64(wavData.count)
        )
        let store = VoiceSessionStore(baseDirectory: tempDir.appendingPathComponent("sessions"))
        let recorder = VoiceDiagnosticsRecorder(
            traceURL: tempDir.appendingPathComponent("voice-trace.jsonl")
        )
        let coordinator = VoiceSessionCoordinator(
            capture: capture,
            store: store,
            speechRegistry: SpeechProviderRegistry(providers: [speech]),
            correctionRegistry: CorrectionProviderRegistry(providers: [corrector]),
            diagnosticsRecorder: recorder
        )

        func runSingleStopToInsert(generationRaw: UInt64) async throws -> Double {
            let generation = SessionGeneration(rawValue: generationRaw)
            let snapshot = VoiceSessionSnapshot(
                generation: generation,
                speechProvider: speech.descriptor,
                correctionProvider: corrector.descriptor,
                privacyRoute: .onDeviceOnly,
                vocabularySnapshot: vocabulary,
                correctionPolicy: CorrectionPolicy(),
                targetLease: TargetLease(bundleIdentifier: "com.devtype.bench", processIdentifier: 4_242),
                timeoutSeconds: 10
            )

            let deliveredLock = UnfairLock()
            var deliveredText = ""
            await coordinator.setOnDeliveryIntercept { text in
                deliveredLock.withLock { deliveredText = text }
                return true
            }

            try await coordinator.startSession(
                snapshot: snapshot,
                mode: .handsFree,
                enableLiveRecognition: false
            )

            let stopStartNs = DispatchTime.now().uptimeNanoseconds
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let resumeLock = UnfairLock()
                var resumed = false
                Task {
                    await coordinator.setOnPhaseChange { phase in
                        guard case .completed = phase else { return }
                        let shouldResume = resumeLock.withLock { () -> Bool in
                            guard !resumed else { return false }
                            resumed = true
                            return true
                        }
                        if shouldResume {
                            continuation.resume()
                        }
                    }
                    _ = await coordinator.stopSession()
                }
            }

            let finalText = deliveredLock.withLock { deliveredText }
            XCTAssertTrue(finalText.contains("DevType"))
            XCTAssertTrue(finalText.contains("Kubernetes"))

            let diffStartNs = DispatchTime.now().uptimeNanoseconds
            let comparison = TranscriptDiffEngine.compare(verbatim: rawTranscript, cleaned: finalText)
            let diffMs = Double(DispatchTime.now().uptimeNanoseconds &- diffStartNs) / 1_000_000.0
            await coordinator.recordDiffLatency(diffMs, for: generation)
            let totalMs = Double(DispatchTime.now().uptimeNanoseconds &- stopStartNs) / 1_000_000.0

            if case .compared(let segments) = comparison {
                XCTAssertTrue(segments.contains(where: { $0.isCut }))
            } else {
                XCTFail("Expected compared diff segments in stop-to-insert pipeline")
            }
            return totalMs
        }

        // Warmup run
        _ = try await runSingleStopToInsert(generationRaw: 1)

        var bestMs = Double.infinity
        for round in 0..<5 {
            let elapsedMs = try await runSingleStopToInsert(generationRaw: UInt64(round + 2))
            bestMs = min(bestMs, elapsedMs)
        }

        let traces = recorder.recentFinishLatencyTraces()
        XCTAssertFalse(traces.isEmpty, "Expected VoiceFinishLatencyTrace to be recorded")
        if let latest = traces.last {
            XCTAssertNotNil(latest.audioFinalizeMs)
            XCTAssertNotNil(latest.recognitionMs)
            XCTAssertNotNil(latest.correctionMs)
            XCTAssertNotNil(latest.deliveryMs)
            XCTAssertNotNil(latest.diffMs)
        }

        let ceilingMs = 150.0
        BenchmarkGate.recordMetric(
            id: "voice_finish.stop_to_insert_pipeline",
            suite: "VoiceDictationFinishBenchmarkTests",
            measuredMs: bestMs,
            ceilingMs: ceilingMs,
            label: "Headless stop-to-insert dictation pipeline"
        )
        let verdict = BenchmarkGate.verdict(measuredMs: bestMs, ceilingMs: ceilingMs)
        XCTAssertTrue(
            verdict.passed,
            String(format: "stop-to-insert pipeline %.2f ms exceeds ceiling %.0f ms", bestMs, ceilingMs)
        )
    }
}
