import AppKit
import AVFAudio
import CryptoKit
import Foundation
import LocalLLMRuntime
import LocalLLMWorkerXPC
import XCTest
@testable import ExpanderEngine
@testable import InjectionTestSupport

/// `XCTMemoryMetric` and `XCTCPUMetric` benchmarks for core `ExpanderEngine` paths.
///
/// Gated by `DEVTYPE_XCTMETRIC=1` (automatically set by `ResourceMetrics.xctestplan`) so plain
/// `./Scripts/test.sh` runs remain fast and deterministic while `xcodebuild test -testPlan ResourceMetrics`
/// records physical memory footprint and CPU metrics into `.xcresult`.
final class ResourceMetricBenchmarks: XCTestCase {
    private func requireXCTMetricMode() throws {
        guard ProcessInfo.processInfo.environment["DEVTYPE_XCTMETRIC"] == "1" else {
            throw XCTSkip("set DEVTYPE_XCTMETRIC=1 or run ResourceMetrics.xctestplan")
        }
    }

    private func metricOptions(iterations: Int = 5) -> XCTMeasureOptions {
        let options = XCTMeasureOptions.default
        options.iterationCount = iterations
        return options
    }

    private func makeLibrary(count: Int) -> [SnippetGroup] {
        let snippets = (0..<count).map { index in
            SnippetModel(
                title: "Engineering Snippet \(index) Topic \(index % 41)",
                triggerKeyword: ";eng\(index % 101)k\(index)",
                replacementText: String(repeating: "Deterministic expansion payload \(index). ", count: 16),
                tags: ["work", "tag\(index % 17)"]
            )
        }
        return [SnippetGroup(name: "Engineering", snippets: snippets)]
    }

    func testSnippetSearchResourceMetrics() throws {
        try requireXCTMetricMode()
        let groups = makeLibrary(count: 2_000)
        let queries = ["eng1", "eng12", "eng12k", "topic", "work"]

        measure(metrics: [XCTMemoryMetric(), XCTCPUMetric()], options: metricOptions()) {
            SnippetSearch.invalidateIndexCache()
            for query in queries {
                let hits = SnippetSearch.run(query: query, in: groups, includeDisabled: true, limit: 40)
                XCTAssertFalse(hits.isEmpty)
            }
            SnippetSearch.invalidateIndexCache()
        }
    }

    func testKeystrokeRingBufferMatchingResourceMetrics() throws {
        try requireXCTMetricMode()
        let snippets = (0..<500).map { index in
            SnippetModel(
                title: "Trigger \(index)",
                triggerKeyword: ";trig\(index)",
                replacementText: "Expanded value \(index)"
            )
        }
        let matcher = AbbreviationMatcher(snippets: snippets)
        let keystrokeStream = Array("the quick brown fox jumps over ;trig42 and keeps typing ;trig199 ")

        measure(metrics: [XCTMemoryMetric(), XCTCPUMetric()], options: metricOptions()) {
            var ringBuffer: [Character] = []
            ringBuffer.reserveCapacity(AbbreviationMatcher.matchableTriggerLimit)
            var matches = 0
            for _ in 0..<80 {
                for ch in keystrokeStream {
                    if ringBuffer.count >= AbbreviationMatcher.matchableTriggerLimit {
                        ringBuffer.removeFirst()
                    }
                    ringBuffer.append(ch)
                    if matcher.match(characters: ringBuffer) != nil {
                        matches += 1
                    }
                }
            }
            XCTAssertGreaterThan(matches, 0)
        }
    }

    func testWhisperAudioPayloadWAVConversionResourceMetrics() throws {
        try requireXCTMetricMode()

        // Synthesize 4 seconds of 44.1 kHz mono 16-bit PCM WAV so AVAudioConverter performs
        // realistic resampling down to 16 kHz mono PCM WAV.
        let sampleRate: Int32 = 44_100
        let sampleCount = Int(sampleRate) * 4
        var pcm = Data(capacity: sampleCount * MemoryLayout<Int16>.size)
        for index in 0..<sampleCount {
            let sample = Int16(truncatingIfNeeded: (index % 256) * 64)
            withUnsafeBytes(of: sample.littleEndian) { pcm.append(contentsOf: $0) }
        }
        let sourceWav = WavTestData.createWavData(
            fromPCM: pcm,
            sampleRate: sampleRate,
            channels: 1,
            bitsPerSample: 16
        )
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-xctmetric-\(UUID().uuidString).wav")
        try sourceWav.write(to: tempURL)
        defer { try? FileManager.default.removeItem(at: tempURL) }

        measure(metrics: [XCTMemoryMetric(), XCTCPUMetric()], options: metricOptions()) {
            do {
                let converted = try WhisperAudioPayload.wav16kMono(from: tempURL)
                XCTAssertGreaterThan(converted.count, 44)
            } catch {
                XCTFail("WAV conversion failed during benchmark: \(error)")
            }
        }
    }

    func testMarkdownRichTextCompilerResourceMetrics() throws {
        try requireXCTMetricMode()
        let sections = (0..<24).map { index in
            """
            ## Section \(index + 1)

            Standard **paragraph** with `inline` code, *emphasis*, ~~deprecated~~ text, and a [reference link](https://example.com/section/\(index + 1)).

            - Bullet one for section \(index + 1)
            - Bullet two with **bold** details

            > Blockquote summary for section \(index + 1).
            """
        }
        let document = sections.joined(separator: "\n\n")

        measure(metrics: [XCTMemoryMetric(), XCTCPUMetric()], options: metricOptions()) {
            for _ in 0..<6 {
                let compiled = MarkdownRichTextCompiler.compile(document)
                let preview = MarkdownRichTextCompiler.compilePreview(document)
                XCTAssertFalse(compiled.html.isEmpty)
                XCTAssertFalse(compiled.rtf.isEmpty)
                XCTAssertFalse(preview.plainText.isEmpty)
            }
        }
    }

    func testSnippetStoreResourceMetrics() throws {
        try requireXCTMetricMode()
        let groups = makeLibrary(count: 500)
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-xctmetric-store-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("snippets.json")
        let suite = "ResourceMetricBenchmarks.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: dir)
        }

        let writer = SnippetStore(
            location: SnippetStore.Location(fileURL: file, expectsExistingLibrary: false),
            deviceDefaults: defaults,
            localSupportDirectory: dir
        )

        measure(metrics: [XCTMemoryMetric(), XCTCPUMetric()], options: metricOptions()) {
            for _ in 0..<5 {
                let outcome = writer.saveGroups(groups)
                XCTAssertTrue(outcome.didSave)
                let reader = SnippetStore(
                    location: SnippetStore.Location(fileURL: file, expectsExistingLibrary: true),
                    deviceDefaults: defaults,
                    localSupportDirectory: dir
                )
                let loaded = reader.loadGroups()
                XCTAssertEqual(loaded.first?.snippets.count, 500)
            }
        }
    }

    func testMacroRendererResourceMetrics() throws {
        try requireXCTMetricMode()
        let fixedDate = Date(timeIntervalSince1970: 1_700_000_000)
        let nestedSnippets: [String: String] = [
            ";sig": "Best regards,\nDevType Engineering",
            ";header": "Release Brief — %date:%Y-%m-%d%"
        ]
        let templates = [
            "%snippet:;header%\n\nHi %filltext:name=recipient%,\n\nSummary: %clipboard%\n%|%snippet:;sig%",
            "Ticket #{{date}} for %filltext:name=recipient% — {{clipboard}}\n\n{{snippet:;sig}}",
            "Follow-up on %date:%Y-%m-%d%: %clipboard% (owner: %filltext:name=recipient%) %|"
        ]
        let fillValues = [0: "Engineering"]

        measure(metrics: [XCTMemoryMetric(), XCTCPUMetric()], options: metricOptions()) {
            var totalChars = 0
            for index in 0..<240 {
                let template = templates[index % templates.count]
                let result = MacroRenderer.expand(
                    content: template,
                    fillValues: fillValues,
                    lookup: { nestedSnippets[$0] },
                    clipboardText: "Deterministic clipboard payload \(index)",
                    now: fixedDate
                )
                XCTAssertNil(result.failure)
                XCTAssertFalse(result.text.isEmpty)
                totalChars += result.text.count
            }
            XCTAssertGreaterThan(totalChars, 0)
        }
    }

    func testPasteboardBrokerSnapshotRestoreResourceMetrics() throws {
        try requireXCTMetricMode()
        let board = NSPasteboard.withUniqueName()
        defer { board.clearContents() }

        let nearCapItems = InjectionHarness.nearCapClipboardFixture()
        XCTAssertTrue(InjectionHarness.writeClipboardItems(nearCapItems, to: board))

        var env = PasteboardBroker.Environment()
        env.pasteboard = { board }
        let broker = PasteboardBroker(
            hid: HIDKeyPoster.shared,
            timing: InjectTimingStore(),
            telemetry: InjectTelemetryLog(),
            environment: env
        )
        let expansionPayload: [(NSPasteboard.PasteboardType, Data)] = [
            (.string, Data("DevType resource metric expansion payload".utf8))
        ]

        measure(metrics: [XCTMemoryMetric(), XCTCPUMetric()], options: metricOptions()) {
            for _ in 0..<8 {
                guard let ticket = broker.publishPayload(on: board, representations: expansionPayload) else {
                    XCTFail("publishPayload failed during PasteboardBroker resource metric cycle")
                    return
                }
                XCTAssertEqual(ticket.oldItems?.count, nearCapItems.count)
                broker.restore(ticket)
                XCTAssertEqual(board.pasteboardItems?.count, nearCapItems.count)
            }
        }
    }

    /// Measures host-process `XCTMemoryMetric` and `XCTCPUMetric` across repeated embedded XPC
    /// worker load, streaming transform, and memory-pressure eviction cycles to verify host
    /// memory stays flat without retaining model allocations.
    func testEmbeddedXPCWorkerLoadAndEvictionResourceMetrics() throws {
        try requireXCTMetricMode()
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-xctmetric-xpc-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let payload = Data("GGUF-resource-metric-weights".utf8)
        let digest = SHA256.hash(data: payload).map { String(format: "%02x", $0) }.joined()
        let downloadURL = try XCTUnwrap(URL(string: "https://huggingface.co/test/metrics/resolve/rev/metrics.gguf"))
        let model = CuratedLocalModel(
            id: "xctmetric-xpc-3b",
            displayName: "XCTMetric XPC 3B",
            quantization: "Q4_K_M",
            parameterSummary: "3B",
            recommendedRAMGB: 8,
            byteCount: Int64(payload.count),
            contextSize: 4096,
            downloadURL: downloadURL,
            sha256: digest,
            filename: "xctmetric-xpc-3b.gguf",
            isRecommended: true
        )
        try payload.write(to: tempDir.appendingPathComponent(model.filename))
        let storage = LocalModelStorageManager(catalog: [model], modelsDirectory: tempDir)

        let delegate = LocalLLMWorkerServiceDelegate {
            ResourceMetricFakeLLMEngine(tokens: ["Hello", ", ", "world", "!"])
        }
        let listener = NSXPCListener.anonymous()
        listener.delegate = delegate
        listener.resume()
        defer { listener.invalidate() }

        let endpoint = listener.endpoint
        let diagnostics = AIDiagnosticsStore()
        let backend = EmbeddedLocalLLMBackend(
            storage: storage,
            engine: XPCLocalLLMRuntimeEngine(endpointProvider: { endpoint }),
            diagnostics: diagnostics,
            idleTimeoutProvider: { 0 },
            selectedModelIDProvider: { model.id },
            observeMemoryPressure: false
        )

        measure(metrics: [XCTMemoryMetric(), XCTCPUMetric()], options: metricOptions()) {
            let cycleDone = DispatchSemaphore(value: 0)
            Task {
                for _ in 0..<3 {
                    let result = await backend.transform(
                        kind: .proofread,
                        input: "helo wrld",
                        customInstructions: nil,
                        streamPartials: true,
                        onPartial: { _ in }
                    )
                    XCTAssertEqual(result, .success("Hello, world!"))
                    let loadedBeforeEviction = await backend.isModelLoaded()
                    XCTAssertTrue(loadedBeforeEviction)
                    await backend.handleMemoryPressure()
                    let loadedAfterEviction = await backend.isModelLoaded()
                    XCTAssertFalse(loadedAfterEviction)
                }
                cycleDone.signal()
            }
            let waitResult = cycleDone.wait(timeout: .now() + 15.0)
            XCTAssertEqual(waitResult, .success)
        }

        XCTAssertFalse(diagnostics.recentTransformRuns().isEmpty)
        XCTAssertFalse(diagnostics.recentWorkerEvictions().isEmpty)
    }

    func testNeuralTTSWAVValidationAndDecodeResourceMetrics() throws {
        try requireXCTMetricMode()

        // Build a deterministic 24 kHz mono 16-bit PCM WAV just under the 16 MiB
        // `LocalEndpointSecurity.maximumSynthesisResponseBytes` ceiling so XCTMemoryMetric
        // captures worst-case in-memory WAV + AVAudioPCMBuffer allocation.
        let targetPCMBytes = min(
            15 * 1_024 * 1_024,
            LocalEndpointSecurity.maximumSynthesisResponseBytes - 44
        )
        let alignedPCMBytes = targetPCMBytes - (targetPCMBytes % MemoryLayout<Int16>.size)
        let sampleCount = alignedPCMBytes / MemoryLayout<Int16>.size
        var pcm = Data(capacity: alignedPCMBytes)
        for index in 0..<sampleCount {
            let sample = Int16(truncatingIfNeeded: (index % 256) * 64)
            withUnsafeBytes(of: sample.littleEndian) { pcm.append(contentsOf: $0) }
        }
        let nearCeilingWAV = WavTestData.createWavData(
            fromPCM: pcm,
            sampleRate: 24_000,
            channels: 1,
            bitsPerSample: 16
        )
        XCTAssertLessThanOrEqual(nearCeilingWAV.count, LocalEndpointSecurity.maximumSynthesisResponseBytes)

        measure(metrics: [XCTMemoryMetric(), XCTCPUMetric()], options: metricOptions()) {
            do {
                let layout = try SynthesisAudioValidator.validate(
                    data: nearCeilingWAV,
                    format: .wav,
                    maximumBytes: LocalEndpointSecurity.maximumSynthesisResponseBytes
                )
                let audio = SynthesizedAudio(
                    data: nearCeilingWAV,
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
                XCTFail("Neural TTS WAV validate+decode failed during benchmark: \(error)")
            }
        }
    }

    func testNeuralTTSSynthesisAndCancellationCycleResourceMetrics() throws {
        try requireXCTMetricMode()

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-xctmetric-tts-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let sampleCount = 24_000 * 2 // 2s 24 kHz mono 16-bit PCM
        var pcm = Data(capacity: sampleCount * MemoryLayout<Int16>.size)
        for index in 0..<sampleCount {
            let sample = Int16(truncatingIfNeeded: (index % 128) * 96)
            withUnsafeBytes(of: sample.littleEndian) { pcm.append(contentsOf: $0) }
        }
        let wavPayload = WavTestData.createWavData(
            fromPCM: pcm,
            sampleRate: 24_000,
            channels: 1,
            bitsPerSample: 16
        )
        let endpoint = try XCTUnwrap(URL(string: "http://127.0.0.1:8880/v1/audio/speech"))

        measure(metrics: [XCTMemoryMetric(), XCTCPUMetric()], options: metricOptions()) {
            let done = DispatchSemaphore(value: 0)
            let recorder = VoiceDiagnosticsRecorder(
                traceURL: tempDir.appendingPathComponent("voice-trace-\(UUID().uuidString).jsonl")
            )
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
                    return (wavPayload, ok)
                }
            )
            let player = HeadlessSynthesisMetricPlayer()
            let coordinator = VoiceSynthesisCoordinator(
                registry: SynthesisProviderRegistry(providers: [provider]),
                player: player,
                safetyGate: SynthesisSafetyGate(isSecureEventInputEnabled: { false }),
                diagnosticsRecorder: recorder
            )

            Task.detached {
                for cycle in 0..<12 {
                    do {
                        try await coordinator.speak(
                            text: "Resource metric neural TTS cycle \(cycle).",
                            privacyRoute: .localNetworkOnly,
                            preferredProviderID: SynthesisProviderRegistry.ProviderID.localNeuralTTS
                        )
                    } catch {
                        XCTFail("Synthesis cycle \(cycle) failed: \(error)")
                    }
                    await coordinator.cancelActiveSynthesis()
                }
                done.signal()
            }

            let waitResult = done.wait(timeout: .now() + 30)
            XCTAssertEqual(waitResult, .success, "Neural TTS resource metric cycles timed out")
            XCTAssertEqual(player.playCount, 12)
            XCTAssertEqual(recorder.recentSynthesisLatencyTraces().count, 12)
        }
    }
}

private final class HeadlessSynthesisMetricPlayer: SynthesisPlaybackEngine, @unchecked Sendable {
    private let lock = UnfairLock()
    private var _playCount = 0

    var playCount: Int { lock.withLock { _playCount } }

    func play(_ audio: SynthesizedAudio) async throws {
        try Task.checkCancellation()
        _ = try AVAudioSynthesisPlayer.makePCMBuffer(from: audio)
        lock.withLock { _playCount += 1 }
    }

    func stop() async {}
}

/// `XCTMemoryMetric` and `XCTCPUMetric` benchmark for the live voice streaming path
/// (`VoiceInsertionService` + `VoiceTranscriptReconciler`), gated by `DEVTYPE_XCTMETRIC=1`.
final class VoiceStreamingResourceMetricBenchmarks: XCTestCase {
    private func requireXCTMetricMode() throws {
        guard ProcessInfo.processInfo.environment["DEVTYPE_XCTMETRIC"] == "1" else {
            throw XCTSkip("set DEVTYPE_XCTMETRIC=1 or run ResourceMetrics.xctestplan")
        }
    }

    private func metricOptions(iterations: Int = 5) -> XCTMeasureOptions {
        let options = XCTMeasureOptions.default
        options.iterationCount = iterations
        return options
    }

    private static func makeSegmentStream(segmentCount: Int = 150, revisionsPerSegment: Int = 3) -> [SpeechSegment] {
        var out: [SpeechSegment] = []
        out.reserveCapacity(segmentCount * revisionsPerSegment)
        for index in 0..<segmentCount {
            for revision in 1...revisionsPerSegment {
                let words = (0..<(4 * revision)).map { "w\(index)x\($0)" }.joined(separator: " ")
                out.append(
                    SpeechSegment(
                        segmentID: "s\(index)",
                        revision: UInt64(revision),
                        text: words,
                        finality: revision == revisionsPerSegment ? .final : .volatile
                    )
                )
            }
        }
        return out
    }

    @MainActor
    func testVoiceStreamingResourceMetrics() throws {
        try requireXCTMetricMode()
        let stream = Self.makeSegmentStream()
        let tracingKey = VoicePreferences.voiceTracingKey
        let previousTracing = UserDefaults.standard.object(forKey: tracingKey)
        VoicePreferences.isVoiceTracingEnabled = false
        defer {
            if let previousTracing {
                UserDefaults.standard.set(previousTracing, forKey: tracingKey)
            } else {
                UserDefaults.standard.removeObject(forKey: tracingKey)
            }
        }

        measure(metrics: [XCTMemoryMetric(), XCTCPUMetric()], options: metricOptions()) {
            var sink = 0
            let service = VoiceInsertionService(
                submit: { _, completion in completion(.succeeded) },
                liveMode: .previewInHUD
            )
            service.beginSession()
            let reconciler = VoiceTranscriptReconciler(maxOwnedLength: Int.max)
            for segment in stream {
                service.applyLiveSegment(segment)
                let target = service.recognizedText
                let edit = reconciler.reconcile(target: target)
                if segment.finality == .final {
                    reconciler.sealPrefix(target)
                }
                sink &+= edit.textToInject.utf8.count &+ target.utf8.count
            }
            XCTAssertGreaterThan(sink, 0)
            XCTAssertEqual(service.diagnosticsTextBuildCount, 0)
        }
    }
}

private final class ResourceMetricFakeLLMEngine: LocalLLMRuntimeEngine, @unchecked Sendable {
    private let lock = NSLock()
    private let tokens: [String]
    private var loaded = false
    private var modelPath: String?
    private var ctxSize = 4096

    init(tokens: [String]) {
        self.tokens = tokens
    }

    func isLibraryAvailable() -> Bool { true }
    func isLoaded() async -> Bool { lock.withLock { loaded } }
    func loadedModelPath() async -> String? { lock.withLock { modelPath } }
    func contextSize() async -> Int { lock.withLock { ctxSize } }

    func loadModel(at path: URL, contextSize: Int) async throws {
        lock.withLock {
            loaded = true
            modelPath = path.path
            ctxSize = contextSize
        }
    }

    func unloadModel() async {
        lock.withLock {
            loaded = false
            modelPath = nil
        }
    }

    func generate(
        prompt _: String,
        config _: LocalLLMGenerationConfig,
        onToken: @escaping @Sendable (String) -> Void
    ) async throws -> String {
        var out = ""
        for token in tokens {
            out += token
            onToken(token)
        }
        return out
    }
}

/// `XCTMemoryMetric` and `XCTCPUMetric` benchmark for the live voice streaming path
/// (`VoiceInsertionService` + `VoiceTranscriptReconciler`), gated by `DEVTYPE_XCTMETRIC=1`.
final class VoiceStreamingResourceMetricBenchmarks: XCTestCase {
    private func requireXCTMetricMode() throws {
        guard ProcessInfo.processInfo.environment["DEVTYPE_XCTMETRIC"] == "1" else {
            throw XCTSkip("set DEVTYPE_XCTMETRIC=1 or run ResourceMetrics.xctestplan")
        }
    }

    private func metricOptions(iterations: Int = 5) -> XCTMeasureOptions {
        let options = XCTMeasureOptions.default
        options.iterationCount = iterations
        return options
    }

    private static func makeSegmentStream(segmentCount: Int = 150, revisionsPerSegment: Int = 3) -> [SpeechSegment] {
        var out: [SpeechSegment] = []
        out.reserveCapacity(segmentCount * revisionsPerSegment)
        for index in 0..<segmentCount {
            for revision in 1...revisionsPerSegment {
                let words = (0..<(4 * revision)).map { "w\(index)x\($0)" }.joined(separator: " ")
                out.append(
                    SpeechSegment(
                        segmentID: "s\(index)",
                        revision: UInt64(revision),
                        text: words,
                        finality: revision == revisionsPerSegment ? .final : .volatile
                    )
                )
            }
        }
        return out
    }

    @MainActor
    func testVoiceStreamingResourceMetrics() throws {
        try requireXCTMetricMode()
        let stream = Self.makeSegmentStream()
        let tracingKey = VoicePreferences.voiceTracingKey
        let previousTracing = UserDefaults.standard.object(forKey: tracingKey)
        VoicePreferences.isVoiceTracingEnabled = false
        defer {
            if let previousTracing {
                UserDefaults.standard.set(previousTracing, forKey: tracingKey)
            } else {
                UserDefaults.standard.removeObject(forKey: tracingKey)
            }
        }

        measure(metrics: [XCTMemoryMetric(), XCTCPUMetric()], options: metricOptions()) {
            var sink = 0
            let service = VoiceInsertionService(
                submit: { _, completion in completion(.succeeded) },
                liveMode: .previewInHUD
            )
            service.beginSession()
            let reconciler = VoiceTranscriptReconciler(maxOwnedLength: Int.max)
            for segment in stream {
                service.applyLiveSegment(segment)
                let target = service.recognizedText
                let edit = reconciler.reconcile(target: target)
                if segment.finality == .final {
                    reconciler.sealPrefix(target)
                }
                sink &+= edit.textToInject.utf8.count &+ target.utf8.count
            }
            XCTAssertGreaterThan(sink, 0)
            XCTAssertEqual(service.diagnosticsTextBuildCount, 0)
        }
    }
}
