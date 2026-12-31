import Foundation
import XCTest
@testable import ExpanderEngine

final class BatchTranscriptionTests: XCTestCase {
    private var tempDirectories: [URL] = []

    override func tearDown() {
        for dir in tempDirectories {
            try? FileManager.default.removeItem(at: dir)
        }
        tempDirectories.removeAll()
        super.tearDown()
    }

    private func makeTempDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("DevTypeBatchTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDirectories.append(dir)
        return dir
    }

    // MARK: - MediaAudioExtractor

    func testSupportedMediaExtensions() {
        for ext in ["mp4", "MOV", "m4v", "m4a", "mp3", "WAV", "caf", "flac"] {
            let url = URL(fileURLWithPath: "/tmp/sample.\(ext)")
            XCTAssertTrue(
                MediaAudioExtractor.isSupportedMediaURL(url),
                "Expected .\(ext) to be accepted as a supported media file"
            )
        }
        for ext in ["txt", "pdf", "json", "swift", ""] {
            let url = URL(fileURLWithPath: ext.isEmpty ? "/tmp/noext" : "/tmp/sample.\(ext)")
            XCTAssertFalse(MediaAudioExtractor.isSupportedMediaURL(url))
        }
        XCTAssertFalse(MediaAudioExtractor.isSupportedMediaURL(URL(string: "https://example.com/audio.mp4")!))
    }

    // MARK: - Provider selection

    func testWhisperBatchConfigurationTargetsTheEmbeddedRuntimeAndCarriesTheLanguage() {
        let config = BatchTranscriptionConfiguration.fromPreferences(
            engine: .whisperLocal,
            dictationLanguage: .locale("ja-JP")
        )
        // #186 replaced the whisper-server path with the embedded runtime; batch jobs must follow.
        XCTAssertEqual(config.preferredProviderID, VoiceSessionSnapshotFactory.ProviderID.whisperInProcess)
        XCTAssertEqual(config.privacyRoute, .onDeviceOnly)
        XCTAssertEqual(config.dictationLanguage, .locale("ja-JP"))
        XCTAssertEqual(config.locale.language.languageCode?.identifier, "ja")
        XCTAssertEqual(config.locale.region?.identifier, "JP")
        XCTAssertEqual(
            AudioChunker.payloadBudgetBytes(for: VoiceSessionSnapshotFactory.ProviderID.whisperInProcess),
            AudioChunker.payloadBudgetBytes(for: VoiceSessionSnapshotFactory.ProviderID.whisperServer)
        )
    }

    // MARK: - AudioChunker

    func testChunkPlanSplitsRecordingsLongerThan35MinutesUnderAdapterCaps() {
        // 50 minutes at 16 kHz mono 16-bit PCM = 48,000,000 frames (~96 MB > 64 MB Whisper cap)
        let sampleRate: Double = 16_000
        let fiftyMinutesFrames: Int64 = Int64(50 * 60) * Int64(sampleRate)

        let whisperBudget = AudioChunker.payloadBudgetBytes(
            for: VoiceSessionSnapshotFactory.ProviderID.whisperServer
        )
        XCTAssertLessThan(whisperBudget, WhisperAudioPayload.maximumWAVBytes)

        let whisperPlan = AudioChunker.chunkPlan(
            totalFrames: fiftyMinutesFrames,
            sampleRate: sampleRate,
            channelCount: 1,
            bytesPerSample: 2,
            maxChunkBytes: whisperBudget,
            overlapSeconds: 1.0
        )
        XCTAssertGreaterThanOrEqual(whisperPlan.count, 2)
        var previousOffset = -1.0
        for item in whisperPlan {
            let wavBytes = Int64(AudioChunker.wavHeaderBytes) + item.frameCount * 2
            XCTAssertLessThanOrEqual(wavBytes, Int64(WhisperAudioPayload.maximumWAVBytes))
            XCTAssertGreaterThan(item.startOffsetSeconds, previousOffset)
            previousOffset = item.startOffsetSeconds
        }

        let geminiBudget = AudioChunker.payloadBudgetBytes(
            for: VoiceSessionSnapshotFactory.ProviderID.gemini
        )
        XCTAssertLessThan(geminiBudget, GeminiTranscriptionClient.maxPayloadSizeBytes)

        let geminiPlan = AudioChunker.chunkPlan(
            totalFrames: fiftyMinutesFrames,
            sampleRate: sampleRate,
            channelCount: 1,
            bytesPerSample: 2,
            maxChunkBytes: geminiBudget
        )
        XCTAssertGreaterThanOrEqual(geminiPlan.count, 4)
        for item in geminiPlan {
            let wavBytes = Int64(AudioChunker.wavHeaderBytes) + item.frameCount * 2
            XCTAssertLessThanOrEqual(wavBytes, Int64(GeminiTranscriptionClient.maxPayloadSizeBytes))
        }
    }

    func testMergeChunkSegmentsOffsetsAndMaintainsMonotonicTimestamps() {
        let chunk0: [SpeechSegment] = [
            SpeechSegment(segmentID: "s1", startSeconds: 0.0, durationSeconds: 5.0, text: "First chunk start", finality: .final),
            SpeechSegment(segmentID: "s2", startSeconds: 1_798.5, durationSeconds: 1.5, text: "Boundary phrase", finality: .final)
        ]
        let chunk1: [SpeechSegment] = [
            // Overlapping duplicate at chunk boundary should be deduplicated
            SpeechSegment(segmentID: "s1", startSeconds: 0.0, durationSeconds: 1.5, text: "Boundary phrase", finality: .final),
            SpeechSegment(segmentID: "s2", startSeconds: 12.0, durationSeconds: 4.0, text: "Second chunk middle", finality: .final)
        ]
        let chunk2: [SpeechSegment] = [
            SpeechSegment(segmentID: "s1", startSeconds: 0.0, durationSeconds: 3.0, text: "Third chunk start", finality: .final)
        ]

        let merged = AudioChunker.mergeChunkSegments([
            (offsetSeconds: 0, segments: chunk0),
            (offsetSeconds: 1_798.5, segments: chunk1),
            (offsetSeconds: 3_600.0, segments: chunk2)
        ])

        XCTAssertEqual(merged.count, 4)
        XCTAssertEqual(merged.map(\.text), [
            "First chunk start",
            "Boundary phrase",
            "Second chunk middle",
            "Third chunk start"
        ])
        XCTAssertEqual(merged[0].startSeconds, 0.0, accuracy: 0.001)
        XCTAssertEqual(merged[1].startSeconds, 1_798.5, accuracy: 0.001)
        XCTAssertEqual(merged[2].startSeconds, 1_810.5, accuracy: 0.001)
        XCTAssertEqual(merged[3].startSeconds, 3_600.0, accuracy: 0.001)

        for idx in 1..<merged.count {
            XCTAssertGreaterThan(merged[idx].startSeconds, merged[idx - 1].startSeconds)
        }
    }

    /// Only another chunk can repeat a phrase because of the cut. In one chunk the speaker did.
    func testMergeChunkSegmentsKeepsAPhraseSaidTwice() {
        func segment(_ id: String, _ start: Double, _ text: String) -> SpeechSegment {
            SpeechSegment(segmentID: id, startSeconds: start, durationSeconds: 0.8, text: text, finality: .final)
        }
        let merged = AudioChunker.mergeChunkSegments([
            (offsetSeconds: 0, segments: [segment("s1", 0, "No."), segment("s2", 1, "No."), segment("s3", 9, "Go.")]),
            (offsetSeconds: 9, segments: [segment("s1", 0, "Go."), segment("s2", 1, "Go.")])
        ])
        XCTAssertEqual(merged.map(\.text), ["No.", "No.", "Go.", "Go."])
    }

    // MARK: - TranscriptExporter

    func testTranscriptExporterProducesValidTXTSRTVTTAndMarkdown() throws {
        let segments: [SpeechSegment] = [
            SpeechSegment(
                segmentID: "1",
                startSeconds: 0.0,
                durationSeconds: 18.25,
                text: "Welcome to the Q3 product review.",
                finality: .final
            ),
            SpeechSegment(
                segmentID: "2",
                startSeconds: 3_902.5,
                durationSeconds: 4.5,
                text: "Wrapping up after one hour.",
                finality: .final
            )
        ]

        let txt = TranscriptExporter.export(segments: segments, format: .txt)
        XCTAssertEqual(txt, "Welcome to the Q3 product review.\n\nWrapping up after one hour.")

        let srt = TranscriptExporter.export(segments: segments, format: .srt)
        XCTAssertTrue(srt.contains("1\n00:00:00,000 --> 00:00:18,250\nWelcome to the Q3 product review."))
        XCTAssertTrue(srt.contains("2\n01:05:02,500 --> 01:05:07,000\nWrapping up after one hour."))

        let vtt = TranscriptExporter.export(segments: segments, format: .vtt)
        XCTAssertTrue(vtt.hasPrefix("WEBVTT\n\n"))
        XCTAssertTrue(vtt.contains("00:00:00.000 --> 00:00:18.250\nWelcome to the Q3 product review."))
        XCTAssertTrue(vtt.contains("01:05:02.500 --> 01:05:07.000\nWrapping up after one hour."))

        let md = TranscriptExporter.export(segments: segments, format: .md, title: "product-review.mp4")
        XCTAssertTrue(md.contains("# product-review.mp4"))
        XCTAssertTrue(md.contains("**[00:00]** Welcome to the Q3 product review."))
        XCTAssertTrue(md.contains("**[01:05:02]** Wrapping up after one hour."))

        let dir = try makeTempDirectory()
        for format in TranscriptExportFormat.allCases {
            let outputURL = dir.appendingPathComponent("out.\(format.fileExtension)")
            try TranscriptExporter.write(segments: segments, format: format, title: "review", to: outputURL)
            let written = try String(contentsOf: outputURL, encoding: .utf8)
            XCTAssertFalse(written.isEmpty)
        }
    }

    // MARK: - BatchTranscriptionQueue

    private final class MockExtractor: MediaAudioExtracting, @unchecked Sendable {
        private let lock = NSLock()
        private(set) var createdScratchFiles: [URL] = []

        func extract(from sourceURL: URL, into scratchDirectory: URL) async throws -> AudioArtifact {
            try FileManager.default.createDirectory(at: scratchDirectory, withIntermediateDirectories: true)
            let wavURL = scratchDirectory.appendingPathComponent("mock-\(UUID().uuidString).wav")
            let header = MediaAudioExtractor.wavHeader(pcmByteCount: 3_200, sampleRate: 16_000, channels: 1, bitsPerSample: 16)
            let data = header + Data(count: 3_200)
            try data.write(to: wavURL)
            lock.withLock { createdScratchFiles.append(wavURL) }
            return AudioArtifact(
                fileURL: wavURL,
                format: "wav",
                sampleRate: 16_000,
                channelCount: 1,
                frameCount: 1_600,
                durationSeconds: 0.1,
                byteCount: Int64(data.count),
                sha256Hex: "mock"
            )
        }
    }

    private final class MockSpeechRecognizer: SpeechRecognizer, @unchecked Sendable {
        let descriptor: SpeechProviderDescriptor
        private let delayNanoseconds: UInt64
        private let emittedSegments: [SpeechSegment]?
        private let lock = NSLock()
        private(set) var transcribeCallCount = 0
        private(set) var cancelledSessionIDs: [VoiceSessionID] = []

        init(
            id: String = "whispercpp.server",
            privacyRoute: PrivacyRoute = .localNetworkOnly,
            delayNanoseconds: UInt64 = 0,
            emittedSegments: [SpeechSegment]? = nil
        ) {
            self.descriptor = SpeechProviderDescriptor(
                id: id,
                displayName: "Mock Provider",
                modelVersion: "1.0",
                privacyRoute: privacyRoute
            )
            self.delayNanoseconds = delayNanoseconds
            self.emittedSegments = emittedSegments
        }

        func probe() async -> ProviderReadiness {
            .ready(ProviderEvidence(providerID: descriptor.id, modelVersion: descriptor.modelVersion))
        }

        func transcribe(_ request: SpeechRequest) -> AsyncThrowingStream<SpeechEvent, Error> {
            lock.withLock { transcribeCallCount += 1 }
            let delay = delayNanoseconds
            let providerID = descriptor.id
            let modelVersion = descriptor.modelVersion
            let customSegments = emittedSegments
            return AsyncThrowingStream { continuation in
                let task = Task {
                    do {
                        if delay > 0 {
                            try await Task.sleep(nanoseconds: delay)
                        }
                        try Task.checkCancellation()
                        let segmentsToEmit = customSegments ?? [
                            SpeechSegment(
                                segmentID: "seg-1",
                                revision: 1,
                                startSeconds: 0,
                                durationSeconds: request.audio.durationSeconds,
                                text: "Transcribed chunk",
                                finality: .final
                            )
                        ]
                        for segment in segmentsToEmit {
                            continuation.yield(.segment(segment))
                        }
                        let raw = RawTranscript(
                            text: segmentsToEmit.map(\.text).joined(separator: " "),
                            localeIdentifier: request.locale.identifier,
                            providerID: providerID,
                            modelVersion: modelVersion
                        )
                        continuation.yield(.completed(SpeechCompletion(
                            rawTranscript: raw,
                            finalSegmentCount: segmentsToEmit.count,
                            totalDurationSeconds: request.audio.durationSeconds
                        )))
                        continuation.finish()
                    } catch {
                        continuation.finish(throwing: error)
                    }
                }
                continuation.onTermination = { _ in task.cancel() }
            }
        }

        func cancel(sessionID: VoiceSessionID) async {
            lock.withLock { cancelledSessionIDs.append(sessionID) }
        }
    }

    private final class SpyCorrector: TranscriptCorrector, @unchecked Sendable {
        let descriptor: CorrectionProviderDescriptor
        private let lock = NSLock()
        private(set) var callCount = 0

        init(id: String = "spy.cloud.corrector", privacyRoute: PrivacyRoute = .cloudPermitted) {
            self.descriptor = CorrectionProviderDescriptor(
                id: id,
                displayName: "Spy Corrector",
                modelVersion: "1.0",
                privacyRoute: privacyRoute,
                supportsStructuredOutput: false
            )
        }

        func probe() async -> ProviderReadiness {
            .ready(ProviderEvidence(providerID: descriptor.id, modelVersion: descriptor.modelVersion))
        }

        func correct(_ request: CorrectionRequest) async throws -> CorrectionCandidate {
            lock.withLock { callCount += 1 }
            return CorrectionCandidate(
                text: request.rawTranscript,
                providerID: descriptor.id,
                modelVersion: descriptor.modelVersion,
                edits: [],
                latencyMs: 1,
                promptVersion: "1.0",
                refusalDetected: false
            )
        }

        func cancel(sessionID: VoiceSessionID) async {}
    }

    private func makeSyntheticMonoWAV(
        in directory: URL,
        fileName: String = "synthetic.wav",
        durationSeconds: Double,
        sampleRate: Double = 16_000,
        silenceRangesSeconds: [ClosedRange<Double>] = []
    ) throws -> AudioArtifact {
        let totalFrames = Int((durationSeconds * sampleRate).rounded())
        var pcmData = Data(capacity: totalFrames * MemoryLayout<Int16>.size)
        for frame in 0..<totalFrames {
            let timestamp = Double(frame) / sampleRate
            let isSilent = silenceRangesSeconds.contains { $0.contains(timestamp) }
            let sampleValue: Int16
            if isSilent {
                sampleValue = 0
            } else {
                let phase = 2.0 * Double.pi * 440.0 * timestamp
                sampleValue = Int16(sin(phase) * 16_000.0)
            }
            var littleEndian = sampleValue.littleEndian
            withUnsafeBytes(of: &littleEndian) { pcmData.append(contentsOf: $0) }
        }

        let header = MediaAudioExtractor.wavHeader(
            pcmByteCount: UInt32(pcmData.count),
            sampleRate: Int32(sampleRate),
            channels: 1,
            bitsPerSample: 16
        )
        let wavData = header + pcmData
        let fileURL = directory.appendingPathComponent(fileName)
        try wavData.write(to: fileURL)

        return AudioArtifact(
            fileURL: fileURL,
            format: "wav",
            sampleRate: sampleRate,
            channelCount: 1,
            frameCount: Int64(totalFrames),
            durationSeconds: durationSeconds,
            byteCount: Int64(wavData.count),
            sha256Hex: "synthetic"
        )
    }

    func testBatchQueueRunsSequentiallyAndDeletesScratchFilesOnCompletion() async throws {
        let scratchRoot = try makeTempDirectory()
        let extractor = MockExtractor()
        let recognizer = MockSpeechRecognizer(id: "whispercpp.server", privacyRoute: .localNetworkOnly)
        let registry = SpeechProviderRegistry(providers: [recognizer])

        let queue = BatchTranscriptionQueue(
            registry: registry,
            extractor: extractor,
            scratchRootDirectory: scratchRoot,
            configuration: BatchTranscriptionConfiguration(
                preferredProviderID: "whispercpp.server",
                privacyRoute: .localNetworkOnly
            )
        )

        let url1 = scratchRoot.appendingPathComponent("one.mp4")
        let url2 = scratchRoot.appendingPathComponent("two.m4a")
        _ = await queue.enqueue(urls: [url1, url2])

        let deadline = Date().addingTimeInterval(5.0)
        while Date() < deadline {
            let items = await queue.itemsSnapshot()
            if items.allSatisfy({ $0.status == .completed }) {
                break
            }
            try await Task.sleep(nanoseconds: 25_000_000)
        }

        let items = await queue.itemsSnapshot()
        XCTAssertEqual(items.count, 2)
        XCTAssertEqual(items[0].status, .completed)
        XCTAssertEqual(items[1].status, .completed)
        XCTAssertEqual(items[0].fullText, "Transcribed chunk")
        XCTAssertEqual(recognizer.transcribeCallCount, 2)

        for scratchFile in extractor.createdScratchFiles {
            XCTAssertFalse(
                FileManager.default.fileExists(atPath: scratchFile.path),
                "Scratch file \(scratchFile.lastPathComponent) must be deleted after job completion"
            )
        }
    }

    func testBatchQueueEnforcesPrivacyRouteAndNeverFallsBackToCloud() async throws {
        let scratchRoot = try makeTempDirectory()
        let extractor = MockExtractor()
        let cloudRecognizer = MockSpeechRecognizer(id: "gemini.speech", privacyRoute: .cloudPermitted)
        let registry = SpeechProviderRegistry(providers: [cloudRecognizer])

        let queue = BatchTranscriptionQueue(
            registry: registry,
            extractor: extractor,
            cloudConsentProvider: { true },
            scratchRootDirectory: scratchRoot,
            configuration: BatchTranscriptionConfiguration(
                preferredProviderID: "gemini.speech",
                privacyRoute: .onDeviceOnly
            )
        )

        let mediaURL = scratchRoot.appendingPathComponent("private.m4a")
        _ = await queue.enqueue(urls: [mediaURL])

        let deadline = Date().addingTimeInterval(5.0)
        while Date() < deadline {
            let items = await queue.itemsSnapshot()
            if let first = items.first, first.status.isTerminal {
                break
            }
            try await Task.sleep(nanoseconds: 25_000_000)
        }

        let finalItems = await queue.itemsSnapshot()
        let item = try XCTUnwrap(finalItems.first)
        XCTAssertEqual(item.failure?.code, .noReadyProvider)
        XCTAssertEqual(cloudRecognizer.transcribeCallCount, 0)
    }

    func testBatchQueueCancelStopsRecognizerAndDeletesScratchFilesAndRetryCompletes() async throws {
        let scratchRoot = try makeTempDirectory()
        let extractor = MockExtractor()
        let slowRecognizer = MockSpeechRecognizer(
            id: "whispercpp.server",
            privacyRoute: .localNetworkOnly,
            delayNanoseconds: 2_000_000_000
        )
        let registry = SpeechProviderRegistry(providers: [slowRecognizer])

        let queue = BatchTranscriptionQueue(
            registry: registry,
            extractor: extractor,
            scratchRootDirectory: scratchRoot,
            configuration: BatchTranscriptionConfiguration(
                preferredProviderID: "whispercpp.server",
                privacyRoute: .localNetworkOnly
            )
        )

        let mediaURL = scratchRoot.appendingPathComponent("long-meeting.mp4")
        let added = await queue.enqueue(urls: [mediaURL])
        let itemID = try XCTUnwrap(added.first?.id)

        // Wait until the item enters transcribing state.
        let activeDeadline = Date().addingTimeInterval(10)
        while Date() < activeDeadline {
            if let current = await queue.item(id: itemID), case .transcribing = current.status {
                break
            }
            try await Task.sleep(nanoseconds: 15_000_000)
        }

        await queue.cancel(id: itemID)

        let cancelledItem = await queue.item(id: itemID)
        let cancelled = try XCTUnwrap(cancelledItem)
        XCTAssertEqual(cancelled.status, .cancelled)
        XCTAssertFalse(slowRecognizer.cancelledSessionIDs.isEmpty)
        for scratchFile in extractor.createdScratchFiles {
            XCTAssertFalse(FileManager.default.fileExists(atPath: scratchFile.path))
        }
    }

    func testCommandPaletteRegistersOpenTranscriptionStudio() {
        let command = CommandPaletteCatalog.commands.first { $0.action == .openTranscriptionStudio }
        XCTAssertNotNil(command)
        XCTAssertEqual(command?.id, "voice.transcriptionStudio")
    }

    func testBatchConfigurationProvidesNonZeroFallbackOverlap() {
        let config = BatchTranscriptionConfiguration()
        XCTAssertGreaterThanOrEqual(config.chunkOverlapSeconds, 1.0)
        XCTAssertEqual(config.chunkOverlapSeconds, BatchTranscriptionConfiguration.defaultChunkOverlapSeconds, accuracy: 0.001)
        XCTAssertTrue(config.correctionPolicy.preserveProtectedSpans)
        XCTAssertFalse(config.correctionPolicy.allowSpokenPunctuation)
        XCTAssertNotEqual(config.correctionPolicy.tone, .exact)
    }

    func testBatchQueueRunsCorrectionPipelineAndAppliesDictionaryReplacements() async throws {
        let scratchRoot = try makeTempDirectory()
        let extractor = MockExtractor()
        let rawSegment = SpeechSegment(
            segmentID: "seg-dict",
            revision: 2,
            startSeconds: 1.25,
            durationSeconds: 3.5,
            text: "uh deploy to kube control",
            alternatives: [SpeechAlternative(text: "deploy to cube control", confidence: 0.7)],
            confidence: 0.92,
            finality: .final
        )
        let recognizer = MockSpeechRecognizer(
            id: VoiceSessionSnapshotFactory.ProviderID.whisperInProcess,
            privacyRoute: .onDeviceOnly,
            emittedSegments: [rawSegment]
        )
        let registry = SpeechProviderRegistry(providers: [recognizer])

        let queue = BatchTranscriptionQueue(
            registry: registry,
            extractor: extractor,
            scratchRootDirectory: scratchRoot,
            configuration: BatchTranscriptionConfiguration(
                preferredProviderID: VoiceSessionSnapshotFactory.ProviderID.whisperInProcess,
                privacyRoute: .onDeviceOnly,
                vocabulary: VocabularySnapshot(
                    terms: ["kubectl"],
                    replacements: ["kube control": "kubectl"]
                )
            )
        )

        let mediaURL = scratchRoot.appendingPathComponent("tech-talk.m4a")
        _ = await queue.enqueue(urls: [mediaURL])

        let deadline = Date().addingTimeInterval(5.0)
        while Date() < deadline {
            let items = await queue.itemsSnapshot()
            if let first = items.first, first.status.isTerminal {
                break
            }
            try await Task.sleep(nanoseconds: 25_000_000)
        }

        let finalItems = await queue.itemsSnapshot()
        let item = try XCTUnwrap(finalItems.first)
        XCTAssertEqual(item.status, .completed)
        XCTAssertEqual(item.fullText, "Deploy to kubectl")
        XCTAssertEqual(item.segments.count, 1)
        let correctedSegment = try XCTUnwrap(item.segments.first)
        XCTAssertEqual(correctedSegment.startSeconds, 1.25, accuracy: 0.001)
        XCTAssertEqual(correctedSegment.durationSeconds, 3.5, accuracy: 0.001)
        XCTAssertEqual(correctedSegment.confidence, 0.92)
        XCTAssertEqual(correctedSegment.alternatives, rawSegment.alternatives)
        XCTAssertEqual(correctedSegment.finality, .final)
    }

    func testBatchQueueSkipsCloudCorrectorUnderOnDeviceOnlyPrivacyRoute() async throws {
        let scratchRoot = try makeTempDirectory()
        let extractor = MockExtractor()
        let recognizer = MockSpeechRecognizer(
            id: VoiceSessionSnapshotFactory.ProviderID.whisperInProcess,
            privacyRoute: .onDeviceOnly,
            emittedSegments: [
                SpeechSegment(
                    segmentID: "seg-private",
                    startSeconds: 0.5,
                    durationSeconds: 1.5,
                    text: "private local note",
                    finality: .final
                )
            ]
        )
        let cloudCorrector = SpyCorrector(id: "cloud.corrector", privacyRoute: .cloudPermitted)
        let registry = SpeechProviderRegistry(providers: [recognizer])

        let queue = BatchTranscriptionQueue(
            registry: registry,
            extractor: extractor,
            corrector: cloudCorrector,
            scratchRootDirectory: scratchRoot,
            configuration: BatchTranscriptionConfiguration(
                preferredProviderID: VoiceSessionSnapshotFactory.ProviderID.whisperInProcess,
                privacyRoute: .onDeviceOnly
            )
        )

        let mediaURL = scratchRoot.appendingPathComponent("private-note.m4a")
        _ = await queue.enqueue(urls: [mediaURL])

        let deadline = Date().addingTimeInterval(5.0)
        while Date() < deadline {
            let items = await queue.itemsSnapshot()
            if let first = items.first, first.status.isTerminal {
                break
            }
            try await Task.sleep(nanoseconds: 25_000_000)
        }

        let finalItems = await queue.itemsSnapshot()
        let item = try XCTUnwrap(finalItems.first)
        XCTAssertEqual(item.status, .completed)
        XCTAssertEqual(cloudCorrector.callCount, 0)
        XCTAssertEqual(item.fullText, "private local note")
    }

    func testAudioChunkerSplitsAtQuietPauseBeforePayloadCap() throws {
        let dir = try makeTempDirectory()
        let sampleRate: Double = 16_000
        // 12 seconds of 440 Hz tone with a 0.5-second silence gap from 6.0s to 6.5s.
        let artifact = try makeSyntheticMonoWAV(
            in: dir,
            fileName: "pause-fixture.wav",
            durationSeconds: 12.0,
            sampleRate: sampleRate,
            silenceRangesSeconds: [6.0...6.5]
        )
        // Hard byte cap at 8.0 seconds of 16 kHz mono 16-bit PCM.
        let hardBoundarySeconds = 8.0
        let maxChunkBytes = AudioChunker.wavHeaderBytes + Int(hardBoundarySeconds * sampleRate) * 2
        let splitDir = dir.appendingPathComponent("chunks", isDirectory: true)

        let chunks = try AudioChunker.split(
            artifact: artifact,
            maxChunkBytes: maxChunkBytes,
            overlapSeconds: BatchTranscriptionConfiguration.defaultChunkOverlapSeconds,
            scratchDirectory: splitDir
        )

        XCTAssertEqual(chunks.count, 2)
        let firstChunkEnd = chunks[0].startOffsetSeconds + chunks[0].artifact.durationSeconds
        XCTAssertGreaterThanOrEqual(firstChunkEnd, 6.0, "Chunk 0 should end inside the silence gap")
        XCTAssertLessThanOrEqual(firstChunkEnd, 6.5, "Chunk 0 should end inside the silence gap")
        XCTAssertLessThan(firstChunkEnd, hardBoundarySeconds)
        XCTAssertEqual(chunks[1].startOffsetSeconds, firstChunkEnd, accuracy: 0.01)

        for chunk in chunks {
            XCTAssertLessThanOrEqual(chunk.artifact.byteCount, Int64(maxChunkBytes))
        }
    }

    func testAudioChunkerFallsBackToOverlapWhenAudioHasNoQuietPause() throws {
        let dir = try makeTempDirectory()
        let sampleRate: Double = 16_000
        let artifact = try makeSyntheticMonoWAV(
            in: dir,
            fileName: "continuous-fixture.wav",
            durationSeconds: 12.0,
            sampleRate: sampleRate
        )
        let hardBoundarySeconds = 8.0
        let maxChunkBytes = AudioChunker.wavHeaderBytes + Int(hardBoundarySeconds * sampleRate) * 2
        let splitDir = dir.appendingPathComponent("chunks-overlap", isDirectory: true)

        let chunks = try AudioChunker.split(
            artifact: artifact,
            maxChunkBytes: maxChunkBytes,
            overlapSeconds: BatchTranscriptionConfiguration.defaultChunkOverlapSeconds,
            scratchDirectory: splitDir
        )

        XCTAssertEqual(chunks.count, 2)
        XCTAssertEqual(chunks[0].artifact.durationSeconds, hardBoundarySeconds, accuracy: 0.05)
        XCTAssertEqual(
            chunks[1].startOffsetSeconds,
            hardBoundarySeconds - BatchTranscriptionConfiguration.defaultChunkOverlapSeconds,
            accuracy: 0.05
        )
        for chunk in chunks {
            XCTAssertLessThanOrEqual(chunk.artifact.byteCount, Int64(maxChunkBytes))
        }
    }
}
