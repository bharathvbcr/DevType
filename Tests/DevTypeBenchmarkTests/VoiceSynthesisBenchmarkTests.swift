import AVFoundation
import BenchmarkTestSupport
import Foundation
import XCTest
@testable import ExpanderEngine

/// Release benchmarks for local neural TTS synthesis, WAV validation/decoding, and dictation
/// preemption.
///
/// Covers WAV validation + `AVAudioSynthesisPlayer.makePCMBuffer(from:)` on 16-bit PCM and
/// 32-bit float payloads, headless end-to-end `VoiceSynthesisCoordinator.speak(_:)`
/// time-to-first-audio (including `VoiceSynthesisLatencyTrace` verification), and dictation
/// preemption through `VoiceSessionCoordinator` awaiting `cancelActiveSynthesis()`.
///
/// Lives in the release-clean `DevTypeBenchmarkTests` target so `DEVTYPE_BENCH_ONLY=1`
/// (`Scripts/run-benchmarks.sh --tier full`) compiles pure release binaries without `-DDEBUG`.
final class VoiceSynthesisBenchmarkTests: XCTestCase {

    // MARK: - Helpers

    private final class BenchSynthesisPlayer: SynthesisPlaybackEngine, @unchecked Sendable {
        private let lock = UnfairLock()
        private var _playCount = 0
        private var _stopCount = 0
        private var _lastFrameLength: AVAudioFrameCount = 0

        var playCount: Int { lock.withLock { _playCount } }
        var stopCount: Int { lock.withLock { _stopCount } }
        var lastFrameLength: AVAudioFrameCount { lock.withLock { _lastFrameLength } }

        func play(_ audio: SynthesizedAudio) async throws {
            try Task.checkCancellation()
            let buffer = try AVAudioSynthesisPlayer.makePCMBuffer(from: audio)
            lock.withLock {
                _playCount += 1
                _lastFrameLength = buffer.frameLength
            }
        }

        func stop() async {
            lock.withLock { _stopCount += 1 }
        }
    }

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
                sha256Hex: "bench-synthesis-audio",
                gapCount: 0
            )
        }
    }

    private final class BenchSpeechRecognizer: SpeechRecognizer, @unchecked Sendable {
        let descriptor = SpeechProviderDescriptor(
            id: "bench.speech.preemption",
            displayName: "Bench Speech",
            modelVersion: "bench-1",
            privacyRoute: .onDeviceOnly,
            supportsStreaming: false,
            supportsContextualStrings: false
        )

        func probe() async -> ProviderReadiness {
            .ready(ProviderEvidence(
                providerID: descriptor.id,
                modelVersion: descriptor.modelVersion,
                probeTimestamp: Date(),
                capabilities: ["bench"]
            ))
        }

        func transcribe(_ request: SpeechRequest) -> AsyncThrowingStream<SpeechEvent, Error> {
            AsyncThrowingStream { continuation in
                continuation.finish()
            }
        }

        func cancel(sessionID: VoiceSessionID) async {}
    }

    private final class BenchSignal: @unchecked Sendable {
        private let lock = UnfairLock()
        private var signalled = false
        private var continuation: CheckedContinuation<Void, Never>?

        func reset() {
            lock.withLock {
                signalled = false
                continuation = nil
            }
        }

        func signal() {
            let pending: CheckedContinuation<Void, Never>? = lock.withLock {
                signalled = true
                let cont = continuation
                continuation = nil
                return cont
            }
            pending?.resume()
        }

        func wait() async {
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                let resumeImmediately: Bool = lock.withLock {
                    if signalled {
                        return true
                    }
                    continuation = cont
                    return false
                }
                if resumeImmediately {
                    cont.resume()
                }
            }
        }
    }

    private static func makePCM16WAVData(
        durationSeconds: Double,
        sampleRate: UInt32 = 24_000,
        channels: UInt16 = 1
    ) -> Data {
        let frames = Int(Double(sampleRate) * durationSeconds)
        let bitsPerSample: UInt16 = 16
        let blockAlign = channels * (bitsPerSample / 8)
        let byteRate = sampleRate * UInt32(blockAlign)
        let dataSize = UInt32(frames * Int(blockAlign))
        let riffSize = UInt32(36) + dataSize

        var wav = Data(capacity: 44 + Int(dataSize))
        wav.append(contentsOf: "RIFF".utf8)
        appendLittleEndian(riffSize, to: &wav)
        wav.append(contentsOf: "WAVE".utf8)
        wav.append(contentsOf: "fmt ".utf8)
        appendLittleEndian(UInt32(16), to: &wav)
        appendLittleEndian(UInt16(1), to: &wav) // Linear PCM
        appendLittleEndian(channels, to: &wav)
        appendLittleEndian(sampleRate, to: &wav)
        appendLittleEndian(byteRate, to: &wav)
        appendLittleEndian(blockAlign, to: &wav)
        appendLittleEndian(bitsPerSample, to: &wav)
        wav.append(contentsOf: "data".utf8)
        appendLittleEndian(dataSize, to: &wav)

        let rate = Double(sampleRate)
        for frame in 0..<frames {
            let angle = 2.0 * Double.pi * 440.0 * Double(frame) / rate
            let sample = Int16(sin(angle) * 12_000.0)
            for _ in 0..<channels {
                appendLittleEndian(sample, to: &wav)
            }
        }
        return wav
    }

    private static func makeFloat32WAVData(
        durationSeconds: Double,
        sampleRate: UInt32 = 24_000,
        channels: UInt16 = 1
    ) -> Data {
        let frames = Int(Double(sampleRate) * durationSeconds)
        let bitsPerSample: UInt16 = 32
        let blockAlign = channels * (bitsPerSample / 8)
        let byteRate = sampleRate * UInt32(blockAlign)
        let dataSize = UInt32(frames * Int(blockAlign))
        let riffSize = UInt32(36) + dataSize

        var wav = Data(capacity: 44 + Int(dataSize))
        wav.append(contentsOf: "RIFF".utf8)
        appendLittleEndian(riffSize, to: &wav)
        wav.append(contentsOf: "WAVE".utf8)
        wav.append(contentsOf: "fmt ".utf8)
        appendLittleEndian(UInt32(16), to: &wav)
        appendLittleEndian(UInt16(3), to: &wav) // IEEE Float PCM
        appendLittleEndian(channels, to: &wav)
        appendLittleEndian(sampleRate, to: &wav)
        appendLittleEndian(byteRate, to: &wav)
        appendLittleEndian(blockAlign, to: &wav)
        appendLittleEndian(bitsPerSample, to: &wav)
        wav.append(contentsOf: "data".utf8)
        appendLittleEndian(dataSize, to: &wav)

        let rate = Double(sampleRate)
        for frame in 0..<frames {
            let angle = 2.0 * Double.pi * 440.0 * Double(frame) / rate
            let sample = Float(sin(angle) * 0.5)
            for _ in 0..<channels {
                appendLittleEndian(sample.bitPattern, to: &wav)
            }
        }
        return wav
    }

    private static func appendLittleEndian<T: FixedWidthInteger>(_ value: T, to data: inout Data) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }

    // MARK: - Component Microbenchmarks

    func testWAVValidateAndDecodePCM16Benchmark() throws {
        try BenchmarkGate.requireBenchMode()
        let wavData = Self.makePCM16WAVData(durationSeconds: 5.0, sampleRate: 24_000, channels: 1)

        BenchmarkGate.assertWithin(
            "Synthesis WAV validate+decode (5s 24kHz PCM16)",
            metricID: "voice_synthesis.wav_validate_decode_pcm16",
            suite: "VoiceSynthesisBenchmarkTests",
            ceilingMs: 120,
            warmup: 1,
            runs: 5
        ) {
            do {
                let layout = try SynthesisAudioValidator.validate(data: wavData, format: .wav)
                let audio = SynthesizedAudio(
                    data: wavData,
                    format: .wav,
                    sampleRate: layout.sampleRate,
                    channelCount: layout.channelCount,
                    bitsPerSample: layout.bitsPerSample,
                    isFloatPCM: layout.isFloatPCM,
                    pcmDataRange: layout.pcmDataRange,
                    frameCount: layout.frameCount,
                    providerID: SynthesisProviderRegistry.ProviderID.localNeuralTTS,
                    modelVersion: "kokoro",
                    voiceID: "af_heart",
                    latencyMs: 1.0
                )
                let buffer = try AVAudioSynthesisPlayer.makePCMBuffer(from: audio)
                XCTAssertEqual(buffer.frameLength, AVAudioFrameCount(layout.frameCount))
            } catch {
                XCTFail("PCM16 WAV validate+decode failed: \(error)")
            }
        }
    }

    func testWAVValidateAndDecodeFloat32Benchmark() throws {
        try BenchmarkGate.requireBenchMode()
        let wavData = Self.makeFloat32WAVData(durationSeconds: 5.0, sampleRate: 24_000, channels: 1)

        BenchmarkGate.assertWithin(
            "Synthesis WAV validate+decode (5s 24kHz Float32)",
            metricID: "voice_synthesis.wav_validate_decode_float32",
            suite: "VoiceSynthesisBenchmarkTests",
            ceilingMs: 150,
            warmup: 1,
            runs: 5
        ) {
            do {
                let layout = try SynthesisAudioValidator.validate(data: wavData, format: .wav)
                let audio = SynthesizedAudio(
                    data: wavData,
                    format: .wav,
                    sampleRate: layout.sampleRate,
                    channelCount: layout.channelCount,
                    bitsPerSample: layout.bitsPerSample,
                    isFloatPCM: layout.isFloatPCM,
                    pcmDataRange: layout.pcmDataRange,
                    frameCount: layout.frameCount,
                    providerID: SynthesisProviderRegistry.ProviderID.localNeuralTTS,
                    modelVersion: "kokoro",
                    voiceID: "af_heart",
                    latencyMs: 1.0
                )
                let buffer = try AVAudioSynthesisPlayer.makePCMBuffer(from: audio)
                XCTAssertEqual(buffer.frameLength, AVAudioFrameCount(layout.frameCount))
            } catch {
                XCTFail("Float32 WAV validate+decode failed: \(error)")
            }
        }
    }

    // MARK: - End-to-End Headless Time-to-First-Audio Benchmark

    func testHeadlessSynthesisTimeToFirstAudioBenchmark() async throws {
        try BenchmarkGate.requireBenchMode()
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-synth-e2e-bench-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let wavData = Self.makePCM16WAVData(durationSeconds: 2.0, sampleRate: 24_000, channels: 1)
        let endpoint = try XCTUnwrap(URL(string: "http://127.0.0.1:8880/v1/audio/speech"))
        let provider = LocalNeuralTTSProvider(
            endpointURL: endpoint,
            safetyGate: SynthesisSafetyGate(isSecureEventInputEnabled: { false }),
            transport: { request, _ in
                let url = request.url ?? endpoint
                if request.httpMethod == "GET" {
                    let ok = HTTPURLResponse(
                        url: url,
                        statusCode: 200,
                        httpVersion: "HTTP/1.1",
                        headerFields: nil
                    )!
                    return (Data("{}".utf8), ok)
                }
                let ok = HTTPURLResponse(
                    url: url,
                    statusCode: 200,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": "audio/wav"]
                )!
                return (wavData, ok)
            }
        )

        let registry = SynthesisProviderRegistry(providers: [provider])
        let player = BenchSynthesisPlayer()
        let recorder = VoiceDiagnosticsRecorder(
            traceURL: tempDir.appendingPathComponent("voice-trace.jsonl")
        )
        let coordinator = VoiceSynthesisCoordinator(
            registry: registry,
            player: player,
            safetyGate: SynthesisSafetyGate(isSecureEventInputEnabled: { false }),
            diagnosticsRecorder: recorder
        )

        // Warmup run
        try await coordinator.speak(
            text: "Benchmark speak selection utterance for local neural TTS warmup.",
            privacyRoute: .localNetworkOnly,
            preferredProviderID: SynthesisProviderRegistry.ProviderID.localNeuralTTS
        )

        var bestMs = Double.infinity
        for _ in 0..<5 {
            let startNs = DispatchTime.now().uptimeNanoseconds
            try await coordinator.speak(
                text: "Benchmark speak selection utterance for local neural TTS timing.",
                privacyRoute: .localNetworkOnly,
                preferredProviderID: SynthesisProviderRegistry.ProviderID.localNeuralTTS
            )
            let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds &- startNs) / 1_000_000.0
            bestMs = min(bestMs, elapsedMs)
        }

        XCTAssertEqual(player.playCount, 6)
        XCTAssertGreaterThan(player.lastFrameLength, 0)

        let traces = recorder.recentSynthesisLatencyTraces()
        XCTAssertFalse(traces.isEmpty, "Expected VoiceSynthesisLatencyTrace to be recorded")
        if let latest = traces.last {
            XCTAssertEqual(latest.provider, .localNeuralTTS)
            XCTAssertEqual(latest.outcome, .completed)
            XCTAssertEqual(latest.payloadBytes, wavData.count)
            let probeMs = try XCTUnwrap(latest.probeMs)
            let synthesisMs = try XCTUnwrap(latest.synthesisMs)
            let playbackHandoffMs = try XCTUnwrap(latest.playbackHandoffMs)
            let timeToFirstAudioMs = try XCTUnwrap(latest.timeToFirstAudioMs)
            XCTAssertTrue(probeMs.isFinite && probeMs >= 0)
            XCTAssertTrue(synthesisMs.isFinite && synthesisMs >= 0)
            XCTAssertTrue(playbackHandoffMs.isFinite && playbackHandoffMs >= 0)
            XCTAssertTrue(timeToFirstAudioMs.isFinite && timeToFirstAudioMs >= 0)
        }

        let ceilingMs = 150.0
        BenchmarkGate.recordMetric(
            id: "voice_synthesis.time_to_first_audio",
            suite: "VoiceSynthesisBenchmarkTests",
            measuredMs: bestMs,
            ceilingMs: ceilingMs,
            label: "Headless VoiceSynthesisCoordinator time-to-first-audio"
        )
        let verdict = BenchmarkGate.verdict(measuredMs: bestMs, ceilingMs: ceilingMs)
        XCTAssertTrue(
            verdict.passed,
            String(format: "synthesis time-to-first-audio %.2f ms exceeds ceiling %.0f ms", bestMs, ceilingMs)
        )
    }

    // MARK: - Dictation Preemption Benchmark

    func testDictationPreemptionCancelActiveSynthesisBenchmark() async throws {
        try BenchmarkGate.requireBenchMode()
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-synth-preempt-bench-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let audioURL = tempDir.appendingPathComponent("capture.wav")
        let captureWav = Self.makePCM16WAVData(durationSeconds: 0.25, sampleRate: 16_000, channels: 1)
        try captureWav.write(to: audioURL)

        let endpoint = try XCTUnwrap(URL(string: "http://127.0.0.1:8880/v1/audio/speech"))
        let requestStarted = BenchSignal()
        let provider = LocalNeuralTTSProvider(
            endpointURL: endpoint,
            safetyGate: SynthesisSafetyGate(isSecureEventInputEnabled: { false }),
            transport: { request, _ in
                let url = request.url ?? endpoint
                if request.httpMethod == "GET" {
                    let ok = HTTPURLResponse(
                        url: url,
                        statusCode: 200,
                        httpVersion: "HTTP/1.1",
                        headerFields: nil
                    )!
                    return (Data("{}".utf8), ok)
                }
                requestStarted.signal()
                try await Task.sleep(nanoseconds: 5_000_000_000)
                throw URLError(.timedOut)
            }
        )

        let registry = SynthesisProviderRegistry(providers: [provider])
        let player = BenchSynthesisPlayer()
        let recorder = VoiceDiagnosticsRecorder(
            traceURL: tempDir.appendingPathComponent("voice-trace.jsonl")
        )
        let synthesisCoordinator = VoiceSynthesisCoordinator(
            registry: registry,
            player: player,
            safetyGate: SynthesisSafetyGate(isSecureEventInputEnabled: { false }),
            diagnosticsRecorder: recorder
        )

        let speech = BenchSpeechRecognizer()
        let corrector = DeterministicCorrector()
        let capture = BenchCaptureEngine(
            audioURL: audioURL,
            durationSeconds: 0.25,
            frameCount: 4_000,
            byteCount: Int64(captureWav.count)
        )
        let store = VoiceSessionStore(baseDirectory: tempDir.appendingPathComponent("sessions"))
        let sessionCoordinator = VoiceSessionCoordinator(
            capture: capture,
            store: store,
            speechRegistry: SpeechProviderRegistry(providers: [speech]),
            correctionRegistry: CorrectionProviderRegistry(providers: [corrector]),
            diagnosticsRecorder: recorder,
            cancelActiveSynthesisHandler: {
                await synthesisCoordinator.cancelActiveSynthesis()
            }
        )

        func runSinglePreemption(generationRaw: UInt64) async throws -> Double {
            requestStarted.reset()
            let speakTask = Task {
                try? await synthesisCoordinator.speak(
                    text: "In-flight read aloud utterance preempted by dictation.",
                    privacyRoute: .localNetworkOnly,
                    preferredProviderID: SynthesisProviderRegistry.ProviderID.localNeuralTTS
                )
            }
            await requestStarted.wait()

            let snapshot = VoiceSessionSnapshot(
                generation: SessionGeneration(rawValue: generationRaw),
                speechProvider: speech.descriptor,
                correctionProvider: corrector.descriptor,
                privacyRoute: .onDeviceOnly,
                vocabularySnapshot: VocabularySnapshot(terms: [], replacements: [:]),
                correctionPolicy: CorrectionPolicy(),
                targetLease: TargetLease(bundleIdentifier: "com.devtype.bench", processIdentifier: 4_242),
                timeoutSeconds: 10
            )

            let startNs = DispatchTime.now().uptimeNanoseconds
            try await sessionCoordinator.startSession(
                snapshot: snapshot,
                mode: .handsFree,
                enableLiveRecognition: false
            )
            await speakTask.value
            let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds &- startNs) / 1_000_000.0
            _ = await sessionCoordinator.cancelSession()
            return elapsedMs
        }

        // Warmup run
        _ = try await runSinglePreemption(generationRaw: 1)

        var bestMs = Double.infinity
        for round in 0..<5 {
            let elapsedMs = try await runSinglePreemption(generationRaw: UInt64(round + 2))
            bestMs = min(bestMs, elapsedMs)
        }

        let traces = recorder.recentSynthesisLatencyTraces()
        let cancelledTraces = traces.filter { $0.outcome == .cancelled }
        XCTAssertFalse(cancelledTraces.isEmpty, "Expected cancelled VoiceSynthesisLatencyTrace entries")
        if let latestCancelled = cancelledTraces.last {
            let cancelMs = try XCTUnwrap(latestCancelled.cancelMs)
            XCTAssertTrue(cancelMs.isFinite && cancelMs >= 0)
            let probeMs = try XCTUnwrap(latestCancelled.probeMs)
            XCTAssertTrue(probeMs.isFinite && probeMs >= 0)
        }

        let ceilingMs = 150.0
        BenchmarkGate.recordMetric(
            id: "voice_synthesis.dictation_preemption",
            suite: "VoiceSynthesisBenchmarkTests",
            measuredMs: bestMs,
            ceilingMs: ceilingMs,
            label: "Dictation preemption awaiting cancelActiveSynthesis()"
        )
        let verdict = BenchmarkGate.verdict(measuredMs: bestMs, ceilingMs: ceilingMs)
        XCTAssertTrue(
            verdict.passed,
            String(format: "dictation preemption %.2f ms exceeds ceiling %.0f ms", bestMs, ceilingMs)
        )
    }
}
