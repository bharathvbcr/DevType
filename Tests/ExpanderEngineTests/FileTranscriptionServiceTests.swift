import AVFoundation
import Foundation
import XCTest
@testable import ExpanderEngine

final class FileTranscriptionServiceTests: XCTestCase {
    private var tempDirectories: [URL] = []

    override func tearDown() {
        for directory in tempDirectories {
            try? FileManager.default.removeItem(at: directory)
        }
        tempDirectories.removeAll()
        super.tearDown()
    }

    // MARK: - Helpers

    private final class SpySpeechRecognizer: SpeechRecognizer, @unchecked Sendable {
        enum Mode {
            case succeed(partials: [String], finalText: String)
            case hang
            case fail(VoiceFailure)
        }

        let descriptor: SpeechProviderDescriptor
        private let readiness: ProviderReadiness
        private let mode: Mode
        private let lock = UnfairLock()
        private var recordedRequests: [SpeechRequest] = []
        private var recordedCancellations: [VoiceSessionID] = []

        var requests: [SpeechRequest] {
            lock.withLock { recordedRequests }
        }

        var cancelledSessionIDs: [VoiceSessionID] {
            lock.withLock { recordedCancellations }
        }

        init(
            id: String,
            displayName: String = "Spy Provider",
            privacyRoute: PrivacyRoute = .onDeviceOnly,
            readiness: ProviderReadiness? = nil,
            mode: Mode = .succeed(partials: [], finalText: "Hello world")
        ) {
            self.descriptor = SpeechProviderDescriptor(
                id: id,
                displayName: displayName,
                modelVersion: "1.0",
                privacyRoute: privacyRoute,
                supportsStreaming: true,
                supportsContextualStrings: true
            )
            self.readiness = readiness ?? .ready(ProviderEvidence(
                providerID: id,
                modelVersion: "1.0",
                probeTimestamp: Date(),
                capabilities: ["file"]
            ))
            self.mode = mode
        }

        func probe() async -> ProviderReadiness {
            readiness
        }

        func transcribe(_ request: SpeechRequest) -> AsyncThrowingStream<SpeechEvent, Error> {
            lock.withLock { recordedRequests.append(request) }
            return AsyncThrowingStream { continuation in
                Task { [mode, descriptor] in
                    switch mode {
                    case .succeed(let partials, let finalText):
                        for (index, partial) in partials.enumerated() {
                            continuation.yield(.segment(SpeechSegment(
                                segmentID: "seg-\(index)",
                                revision: UInt64(index + 1),
                                startSeconds: 0,
                                durationSeconds: request.audio.durationSeconds,
                                text: partial,
                                finality: .volatile
                            )))
                        }
                        continuation.yield(.completed(SpeechCompletion(
                            rawTranscript: RawTranscript(
                                text: finalText,
                                localeIdentifier: request.locale.identifier,
                                providerID: descriptor.id,
                                modelVersion: descriptor.modelVersion
                            ),
                            finalSegmentCount: 1,
                            totalDurationSeconds: request.audio.durationSeconds
                        )))
                        continuation.finish()
                    case .hang:
                        return
                    case .fail(let failure):
                        continuation.finish(throwing: failure)
                    }
                }
            }
        }

        func cancel(sessionID: VoiceSessionID) async {
            lock.withLock { recordedCancellations.append(sessionID) }
        }
    }

    private func makeTempDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("DevTypeFileTranscriptionTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDirectories.append(dir)
        return dir
    }

    private func makeWAVFile(
        name: String = "sample.wav",
        sampleRate: Double = 16_000,
        durationSeconds: Double = 1.0
    ) throws -> URL {
        let dir = try makeTempDirectory()
        let url = dir.appendingPathComponent(name)
        let format = try XCTUnwrap(AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: sampleRate,
            channels: 1,
            interleaved: false
        ))
        let frameCount = AVAudioFrameCount(sampleRate * durationSeconds)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount))
        buffer.frameLength = frameCount
        if let samples = buffer.floatChannelData?[0] {
            for index in 0..<Int(frameCount) {
                samples[index] = sin(Float(index) * 0.05) * 0.1
            }
        }
        let file = try AVAudioFile(
            forWriting: url,
            settings: format.settings,
            commonFormat: .pcmFormatFloat32,
            interleaved: false
        )
        try file.write(from: buffer)
        return url
    }

    // MARK: - Audio inspection

    func testInspectAudioFileReadsMetadataFromWAV() throws {
        let wavURL = try makeWAVFile(name: "standup.wav", sampleRate: 16_000, durationSeconds: 1.5)
        let artifact = try FileTranscriptionService.inspectAudioFile(at: wavURL)

        XCTAssertEqual(artifact.fileURL, wavURL)
        XCTAssertEqual(artifact.format, "wav")
        XCTAssertEqual(artifact.sampleRate, 16_000, accuracy: 0.1)
        XCTAssertEqual(artifact.channelCount, 1)
        XCTAssertEqual(artifact.frameCount, 24_000)
        XCTAssertEqual(artifact.durationSeconds, 1.5, accuracy: 0.05)
        XCTAssertGreaterThan(artifact.byteCount, 0)
    }

    func testInspectAudioFileRejectsMissingOrCorruptFile() throws {
        let dir = try makeTempDirectory()
        let missingURL = dir.appendingPathComponent("missing.m4a")
        XCTAssertThrowsError(try FileTranscriptionService.inspectAudioFile(at: missingURL)) { error in
            XCTAssertEqual(error as? FileTranscriptionError, .unreadableAudioFile(fileName: "missing.m4a"))
        }

        let corruptURL = dir.appendingPathComponent("corrupt.wav")
        try Data("not-a-valid-audio-file".utf8).write(to: corruptURL)
        XCTAssertThrowsError(try FileTranscriptionService.inspectAudioFile(at: corruptURL)) { error in
            XCTAssertEqual(error as? FileTranscriptionError, .unreadableAudioFile(fileName: "corrupt.wav"))
        }
    }

    // MARK: - Transcription & request propagation

    func testTranscribeStreamsUpdatesAndAppliesLocaleVocabularyAndPrivacyRoute() async throws {
        let wavURL = try makeWAVFile(name: "memo.wav", durationSeconds: 1.0)
        let spy = SpySpeechRecognizer(
            id: VoiceSessionSnapshotFactory.ProviderID.whisperServer,
            displayName: "Local whisper.cpp Server",
            privacyRoute: .localNetworkOnly,
            mode: .succeed(partials: ["Morning everyone"], finalText: "Morning everyone. Ship v2.4.")
        )
        let registry = SpeechProviderRegistry(providers: [spy])
        let service = FileTranscriptionService(registry: registry)

        let vocabulary = VocabularySnapshot(
            terms: ["DevType", "whisper.cpp"],
            replacements: ["dev type": "DevType"]
        )
        let config = FileTranscriptionConfiguration(
            preferredProviderID: spy.descriptor.id,
            preferredProviderDisplayName: spy.descriptor.displayName,
            privacyRoute: .localNetworkOnly,
            locale: Locale(identifier: "en_GB"),
            vocabulary: vocabulary,
            tone: .email,
            verbatim: true,
            timeoutSeconds: 120.0,
            cloudConsentGranted: false
        )

        var sawInspected = false
        var sawResolved = false
        var partials: [String] = []
        var completedText: String?

        for try await update in service.transcribe(fileURL: wavURL, configuration: config) {
            switch update {
            case .inspected(let metadata):
                sawInspected = true
                XCTAssertEqual(metadata.fileName, "memo.wav")
            case .resolvedProvider(let descriptor):
                sawResolved = true
                XCTAssertEqual(descriptor.id, spy.descriptor.id)
            case .partialTranscript(let text):
                partials.append(text)
            case .completed(let text, let provider, _):
                completedText = text
                XCTAssertEqual(provider.id, spy.descriptor.id)
            }
        }

        XCTAssertTrue(sawInspected)
        XCTAssertTrue(sawResolved)
        XCTAssertEqual(partials, ["Morning everyone"])
        XCTAssertEqual(completedText, "Morning everyone. Ship v2.4.")

        let request = try XCTUnwrap(spy.requests.first)
        XCTAssertEqual(request.audio.fileURL, wavURL)
        XCTAssertEqual(request.locale.identifier, "en_GB")
        XCTAssertEqual(request.vocabulary, vocabulary)
        XCTAssertEqual(request.tone, .email)
        XCTAssertTrue(request.verbatim)
        XCTAssertEqual(request.privacyRoute, .localNetworkOnly)
    }

    // MARK: - Privacy & consent enforcement

    func testCloudProviderRefusedWhenCloudConsentNotGranted() async throws {
        let wavURL = try makeWAVFile(name: "private.wav", durationSeconds: 1.0)
        let cloudSpy = SpySpeechRecognizer(
            id: VoiceSessionSnapshotFactory.ProviderID.gemini,
            displayName: "Gemini",
            privacyRoute: .cloudPermitted
        )
        let registry = SpeechProviderRegistry(providers: [cloudSpy])
        let service = FileTranscriptionService(registry: registry)

        let config = FileTranscriptionConfiguration(
            preferredProviderID: cloudSpy.descriptor.id,
            preferredProviderDisplayName: "Gemini",
            privacyRoute: .cloudPermitted,
            cloudConsentGranted: false
        )

        do {
            for try await _ in service.transcribe(fileURL: wavURL, configuration: config) {}
            XCTFail("Expected cloudConsentRequired error")
        } catch let error as FileTranscriptionError {
            XCTAssertEqual(error, .cloudConsentRequired(providerDisplayName: "Gemini"))
        }

        XCTAssertTrue(cloudSpy.requests.isEmpty)
    }

    func testOnDevicePrivacyRouteNeverInvokesCloudProvider() async throws {
        let wavURL = try makeWAVFile(name: "local-only.wav", durationSeconds: 1.0)
        let cloudSpy = SpySpeechRecognizer(
            id: VoiceSessionSnapshotFactory.ProviderID.gemini,
            displayName: "Gemini",
            privacyRoute: .cloudPermitted
        )
        let registry = SpeechProviderRegistry(providers: [cloudSpy])
        let service = FileTranscriptionService(registry: registry)

        let config = FileTranscriptionConfiguration(
            preferredProviderID: cloudSpy.descriptor.id,
            preferredProviderDisplayName: "Gemini",
            privacyRoute: .onDeviceOnly,
            cloudConsentGranted: true
        )

        do {
            for try await _ in service.transcribe(fileURL: wavURL, configuration: config) {}
            XCTFail("Expected noReadyProvider error")
        } catch FileTranscriptionError.noReadyProvider(let failure) {
            XCTAssertEqual(failure.code, .noReadyProvider)
        }

        XCTAssertTrue(cloudSpy.requests.isEmpty)
    }

    // MARK: - Payload limits

    func testWhisperPayloadLimitRejectsSixtyMinuteRecording() {
        let artifact = AudioArtifact(
            fileURL: URL(fileURLWithPath: "/tmp/long-meeting.m4a"),
            format: "m4a",
            sampleRate: 44_100,
            channelCount: 2,
            frameCount: 44_100 * 3_600,
            durationSeconds: 3_600,
            byteCount: 18_000_000
        )
        let whisperDescriptor = SpeechProviderDescriptor(
            id: VoiceSessionSnapshotFactory.ProviderID.whisperServer,
            displayName: "Local whisper.cpp Server",
            modelVersion: "whisper-local",
            privacyRoute: .localNetworkOnly
        )

        XCTAssertThrowsError(
            try FileTranscriptionService.validatePayloadLimit(
                artifact: artifact,
                provider: whisperDescriptor
            )
        ) { error in
            XCTAssertEqual(
                error as? FileTranscriptionError,
                .payloadTooLarge(
                    providerDisplayName: "Local whisper.cpp Server",
                    limitDescription: "64 MB (~35 min)"
                )
            )
        }
    }

    func testGeminiPayloadLimitRejectsOversizedCompressedFile() {
        let artifact = AudioArtifact(
            fileURL: URL(fileURLWithPath: "/tmp/oversized.m4a"),
            format: "m4a",
            sampleRate: 44_100,
            channelCount: 2,
            frameCount: 44_100 * 600,
            durationSeconds: 600,
            byteCount: Int64(GeminiTranscriptionClient.maxPayloadSizeBytes) + 1
        )
        let geminiDescriptor = SpeechProviderDescriptor(
            id: VoiceSessionSnapshotFactory.ProviderID.gemini,
            displayName: "Gemini",
            modelVersion: "gemini-3.5-transcribe",
            privacyRoute: .cloudPermitted
        )

        XCTAssertThrowsError(
            try FileTranscriptionService.validatePayloadLimit(
                artifact: artifact,
                provider: geminiDescriptor
            )
        ) { error in
            XCTAssertEqual(
                error as? FileTranscriptionError,
                .payloadTooLarge(
                    providerDisplayName: "Gemini",
                    limitDescription: "25 MB"
                )
            )
        }
    }

    // MARK: - Cancellation

    func testCancelStopsUnderlyingSpeechRecognizer() async throws {
        let wavURL = try makeWAVFile(name: "cancel-me.wav", durationSeconds: 1.0)
        let hangingSpy = SpySpeechRecognizer(
            id: VoiceSessionSnapshotFactory.ProviderID.appleSpeechLegacy,
            displayName: "Apple Speech",
            privacyRoute: .onDeviceOnly,
            mode: .hang
        )
        let registry = SpeechProviderRegistry(providers: [hangingSpy])
        let service = FileTranscriptionService(registry: registry)
        let sessionID = VoiceSessionID()

        let config = FileTranscriptionConfiguration(
            preferredProviderID: hangingSpy.descriptor.id,
            preferredProviderDisplayName: hangingSpy.descriptor.displayName,
            privacyRoute: .onDeviceOnly
        )

        let stream = service.transcribe(
            fileURL: wavURL,
            configuration: config,
            sessionID: sessionID
        )

        let consumerTask = Task {
            for try await update in stream {
                if case .resolvedProvider = update {
                    await service.cancel(sessionID: sessionID)
                }
            }
        }

        do {
            try await consumerTask.value
        } catch FileTranscriptionError.cancelled {
            // Expected cancellation path
        } catch is CancellationError {
            // Expected cancellation path
        }

        XCTAssertTrue(hangingSpy.cancelledSessionIDs.contains(sessionID))
    }

    // MARK: - Command Palette registration

    func testCommandPaletteMatchesTranscribeFileAliasesWithoutDictationCollision() {
        for query in ["transcribe file", "audio file", "voice memo"] {
            let hits = CommandPaletteCatalog.matchCommands(
                query: query,
                loc: .shared,
                context: .none
            )
            XCTAssertEqual(
                hits.first?.command.id,
                "voice.transcribeFile",
                "Expected query '\(query)' to rank voice.transcribeFile first"
            )
            XCTAssertEqual(hits.first?.command.action, .transcribeFile)
        }

        let dictateHits = CommandPaletteCatalog.matchCommands(
            query: "dictate",
            loc: .shared,
            context: .none
        )
        XCTAssertEqual(dictateHits.first?.command.id, "voice.dictation")
    }
}
