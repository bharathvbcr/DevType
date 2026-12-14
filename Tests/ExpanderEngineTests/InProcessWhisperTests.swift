import CryptoKit
import Foundation
import XCTest
@testable import ExpanderEngine

private final class MockWhisperBackend: WhisperInferenceBackend, @unchecked Sendable {
    private let lock = UnfairLock()
    private var nextToken = 1
    private(set) var loadedPaths: [String] = []
    private(set) var freedTokens: [Int] = []
    private(set) var recordedParameters: [WhisperInferenceParameters] = []
    private(set) var recordedSampleCounts: [Int] = []

    var onTranscribe: (@Sendable () -> WhisperInferenceResult)?

    func loadContext(modelPath: String) throws -> WhisperContextHandle {
        lock.withLock {
            loadedPaths.append(modelPath)
            let token = nextToken
            nextToken += 1
            return WhisperContextHandle(testingToken: token)
        }
    }

    func transcribe(
        handle: WhisperContextHandle,
        samples: [Float],
        parameters: WhisperInferenceParameters,
        isCancelled: @escaping @Sendable () -> Bool
    ) throws -> WhisperInferenceResult {
        if isCancelled() {
            throw WhisperRuntimeError.cancelled
        }
        lock.withLock {
            recordedParameters.append(parameters)
            recordedSampleCounts.append(samples.count)
        }
        return onTranscribe?() ?? WhisperInferenceResult(
            text: "hello embedded whisper",
            segments: [
                WhisperInferenceSegment(startSeconds: 0.0, durationSeconds: 1.2, text: "hello embedded whisper")
            ],
            detectedLanguage: parameters.language == "auto" ? "en" : parameters.language
        )
    }

    func freeContext(_ handle: WhisperContextHandle) {
        lock.withLock {
            freedTokens.append(handle.token)
        }
    }

    var loadCount: Int { lock.withLock { loadedPaths.count } }
    var freeCount: Int { lock.withLock { freedTokens.count } }
    var lastParameters: WhisperInferenceParameters? { lock.withLock { recordedParameters.last } }
    var lastSampleCount: Int? { lock.withLock { recordedSampleCounts.last } }
}

final class InProcessWhisperTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("InProcessWhisperTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        VoicePreferences.resetAllForTesting()
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
    }

    private func writeModelFile(id: String, contents: Data) throws -> (URL, WhisperModelDownloadPolicy.Artifact) {
        let url = tempDir.appendingPathComponent(WhisperServerSetup.modelFilename(id))
        try contents.write(to: url)
        let digest = SHA256.hash(data: contents).map { String(format: "%02x", $0) }.joined()
        let artifact = WhisperModelDownloadPolicy.Artifact(
            sourceURL: WhisperServerSetup.modelDownloadURL(id),
            byteCount: contents.count,
            sha256: digest
        )
        return (url, artifact)
    }

    // MARK: - Model Catalog & Policy

    func testCuratedModelCatalogEntriesAreManifestedAndValid() {
        XCTAssertGreaterThanOrEqual(WhisperModelCatalog.models.count, 6)
        XCTAssertNotNil(WhisperModelCatalog.descriptor(for: WhisperServerSetup.defaultModel))

        for model in WhisperModelCatalog.models {
            XCTAssertGreaterThan(model.byteCount, 0, "\(model.id) byteCount must be positive")
            XCTAssertEqual(model.sha256.count, 64, "\(model.id) sha256 must be 64 hex chars")
            XCTAssertGreaterThan(model.minimumAvailableRAMBytes, 0)
            XCTAssertTrue(WhisperModelDownloadPolicy.allowsRedirect(to: model.sourceURL))
            let artifact = WhisperModelDownloadPolicy.artifact(for: model.id)
            XCTAssertEqual(artifact, model.artifact)
        }
    }

    // MARK: - WhisperRuntimeActor Verification, RAM Check, Idle Unload, & Memory Pressure

    func testRuntimeRejectsMissingModel() async {
        let backend = MockWhisperBackend()
        let runtime = WhisperRuntimeActor(
            backend: backend,
            modelDirectory: tempDir,
            artifactProvider: { _ in
                WhisperModelDownloadPolicy.Artifact(
                    sourceURL: WhisperServerSetup.modelDownloadURL("base.en"),
                    byteCount: 16,
                    sha256: String(repeating: "a", count: 64)
                )
            },
            minimumRAMProvider: { _ in 1024 },
            availableMemoryProvider: { 1024 * 1024 }
        )

        do {
            _ = try await runtime.transcribe(
                sessionID: VoiceSessionID(),
                modelID: "base.en",
                samples: [0.1, 0.2]
            )
            XCTFail("Expected modelMissing error")
        } catch let error as WhisperRuntimeError {
            if case .modelMissing = error {
                XCTAssertEqual(backend.loadCount, 0)
            } else {
                XCTFail("Unexpected runtime error: \(error)")
            }
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testRuntimeRejectsCorruptedModelDigest() async throws {
        let backend = MockWhisperBackend()
        let (url, artifact) = try writeModelFile(id: "base.en", contents: Data("valid-model-bytes".utf8))
        // Corrupt a single byte while keeping file size identical.
        try Data("xalid-model-bytes".utf8).write(to: url)

        let runtime = WhisperRuntimeActor(
            backend: backend,
            modelDirectory: tempDir,
            artifactProvider: { _ in artifact },
            minimumRAMProvider: { _ in 1024 },
            availableMemoryProvider: { 1024 * 1024 }
        )

        do {
            _ = try await runtime.transcribe(
                sessionID: VoiceSessionID(),
                modelID: "base.en",
                samples: [0.1, 0.2]
            )
            XCTFail("Expected modelDigestMismatch")
        } catch let error as WhisperRuntimeError {
            if case .modelDigestMismatch = error {
                XCTAssertEqual(backend.loadCount, 0)
            } else {
                XCTFail("Unexpected runtime error: \(error)")
            }
        }
    }

    func testRuntimeRejectsLoadWhenAvailableRAMIsBelowThreshold() async throws {
        let backend = MockWhisperBackend()
        let (_, artifact) = try writeModelFile(id: "medium", contents: Data("medium-model".utf8))

        let runtime = WhisperRuntimeActor(
            backend: backend,
            modelDirectory: tempDir,
            artifactProvider: { _ in artifact },
            minimumRAMProvider: { _ in 4_000_000_000 },
            availableMemoryProvider: { 500_000_000 }
        )

        do {
            _ = try await runtime.transcribe(
                sessionID: VoiceSessionID(),
                modelID: "medium",
                samples: [0.1, 0.2]
            )
            XCTFail("Expected insufficientMemory")
        } catch let error as WhisperRuntimeError {
            XCTAssertEqual(
                error,
                .insufficientMemory(requiredBytes: 4_000_000_000, availableBytes: 500_000_000)
            )
            XCTAssertEqual(backend.loadCount, 0)
        }
    }

    func testOverlappingLoadsShareOneContextAndNeverLeakADisplacedOne() async throws {
        let backend = MockWhisperBackend()
        let (_, baseArtifact) = try writeModelFile(id: "base.en", contents: Data("base-bytes".utf8))
        let (_, smallArtifact) = try writeModelFile(id: "small", contents: Data("small-bytes-data".utf8))
        let artifacts = ["base.en": baseArtifact, "small": smallArtifact]
        let runtime = WhisperRuntimeActor(
            backend: backend,
            modelDirectory: tempDir,
            artifactProvider: { artifacts[$0] },
            minimumRAMProvider: { _ in 1024 },
            availableMemoryProvider: { 1024 * 1024 },
            idleTimeoutSeconds: 60
        )

        // Same model, overlapping: the actor suspends inside the load, so both callers used to
        // load their own context and the second overwrote the first without freeing it.
        async let first = runtime.transcribe(sessionID: VoiceSessionID(), modelID: "base.en", samples: [0.1])
        async let second = runtime.transcribe(sessionID: VoiceSessionID(), modelID: "base.en", samples: [0.2])
        _ = try await (first, second)
        XCTAssertEqual(backend.loadCount, 1, "Overlapping callers for one model must share a single load")
        XCTAssertEqual(backend.freeCount, 0)

        // Different models, overlapping: every context except the resident one is freed.
        async let third = runtime.transcribe(sessionID: VoiceSessionID(), modelID: "small", samples: [0.3])
        async let fourth = runtime.transcribe(sessionID: VoiceSessionID(), modelID: "base.en", samples: [0.4])
        _ = try await (third, fourth)
        await runtime.unloadModel()
        let resident = await runtime.loadedModelIdentifier
        XCTAssertNil(resident)
        // Frees are dispatched onto the inference queue; let them drain.
        let deadline = Date().addingTimeInterval(2)
        while backend.freeCount < backend.loadCount, Date() < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(backend.freeCount, backend.loadCount, "Every loaded context must be freed exactly once")
    }

    func testRuntimeReusesLoadedContextSwitchesCleanlyAndEvictsOnMemoryPressure() async throws {
        let backend = MockWhisperBackend()
        let (_, baseArtifact) = try writeModelFile(id: "base.en", contents: Data("base-bytes".utf8))
        let (_, smallArtifact) = try writeModelFile(id: "small", contents: Data("small-bytes-data".utf8))
        let artifacts = ["base.en": baseArtifact, "small": smallArtifact]

        let runtime = WhisperRuntimeActor(
            backend: backend,
            modelDirectory: tempDir,
            artifactProvider: { artifacts[$0] },
            minimumRAMProvider: { _ in 1024 },
            availableMemoryProvider: { 1024 * 1024 },
            idleTimeoutSeconds: 60
        )

        _ = try await runtime.transcribe(sessionID: VoiceSessionID(), modelID: "base.en", samples: [0.1, 0.2], language: "en")
        _ = try await runtime.transcribe(sessionID: VoiceSessionID(), modelID: "base.en", samples: [0.3, 0.4], language: "en")
        XCTAssertEqual(backend.loadCount, 1, "Same verified model should stay cached across calls")
        let loadedAfterFirst = await runtime.loadedModelIdentifier
        XCTAssertEqual(loadedAfterFirst, "base.en")

        // Switching models releases the previous context.
        _ = try await runtime.transcribe(sessionID: VoiceSessionID(), modelID: "small", samples: [0.5], language: "ja")
        XCTAssertEqual(backend.loadCount, 2)
        let loadedAfterSwitch = await runtime.loadedModelIdentifier
        XCTAssertEqual(loadedAfterSwitch, "small")
        XCTAssertEqual(backend.lastParameters?.language, "ja")

        // Memory pressure evicts the resident context immediately.
        await runtime.handleMemoryPressure()
        let loadedAfterPressure = await runtime.loadedModelIdentifier
        XCTAssertNil(loadedAfterPressure)
    }

    func testRuntimeUnloadsModelAfterIdleTimeout() async throws {
        let backend = MockWhisperBackend()
        let (_, artifact) = try writeModelFile(id: "tiny", contents: Data("tiny-bytes".utf8))

        let runtime = WhisperRuntimeActor(
            backend: backend,
            modelDirectory: tempDir,
            artifactProvider: { _ in artifact },
            minimumRAMProvider: { _ in 1024 },
            availableMemoryProvider: { 1024 * 1024 },
            idleTimeoutSeconds: 0.05
        )

        _ = try await runtime.transcribe(sessionID: VoiceSessionID(), modelID: "tiny", samples: [0.1], language: "auto")
        let loadedInitially = await runtime.loadedModelIdentifier
        XCTAssertEqual(loadedInitially, "tiny")

        try await Task.sleep(nanoseconds: 150_000_000)
        let loadedAfterIdle = await runtime.loadedModelIdentifier
        XCTAssertNil(loadedAfterIdle, "Model should unload automatically after idle timeout")
    }

    // MARK: - InProcessWhisperAdapter

    func testInProcessWhisperAdapterProbeAndTranscribe() async throws {
        let backend = MockWhisperBackend()
        let (_, artifact) = try writeModelFile(id: "base", contents: Data("base-multilingual".utf8))
        let runtime = WhisperRuntimeActor(
            backend: backend,
            modelDirectory: tempDir,
            artifactProvider: { _ in artifact },
            minimumRAMProvider: { _ in 1024 },
            availableMemoryProvider: { 1024 * 1024 },
            idleTimeoutSeconds: 60
        )

        let adapter = InProcessWhisperAdapter(
            runtime: runtime,
            selectedModelProvider: { "base" },
            modelStatusInspector: { modelID in
                let fileURL = self.tempDir.appendingPathComponent(WhisperServerSetup.modelFilename(modelID))
                return WhisperModelDownloadPolicy.modelStatus(fileAt: fileURL, artifact: artifact)
            },
            pcmDecoder: { _, _ in [0.1, -0.1, 0.2, -0.2] }
        )

        let readiness = await adapter.probe()
        XCTAssertTrue(readiness.isReady)

        let request = SpeechRequest(
            sessionID: VoiceSessionID(),
            generation: SessionGeneration(rawValue: 1),
            audio: AudioArtifact(
                fileURL: tempDir.appendingPathComponent("dummy.caf"),
                format: "caf",
                sampleRate: 16000,
                channelCount: 1,
                frameCount: 4,
                durationSeconds: 1.0,
                byteCount: 16
            ),
            locale: Locale(identifier: "en_US"),
            dictationLanguage: .auto,
            vocabulary: VocabularySnapshot(terms: ["DevType", "SwiftPM"]),
            deadline: Date().addingTimeInterval(30),
            privacyRoute: .onDeviceOnly
        )

        var completion: SpeechCompletion?
        for try await event in adapter.transcribe(request) {
            if case .completed(let comp) = event {
                completion = comp
            }
        }

        XCTAssertEqual(completion?.rawTranscript.text, "hello embedded whisper")
        XCTAssertEqual(completion?.rawTranscript.providerID, InProcessWhisperAdapter.providerID)
        XCTAssertEqual(backend.lastParameters?.language, "auto")
        XCTAssertEqual(backend.lastParameters?.initialPrompt, "DevType, SwiftPM")
        XCTAssertEqual(backend.lastSampleCount, 4)
    }

    // MARK: - DictationLanguage Propagation

    func testDictationLanguageResolutionAndPromptPropagation() {
        XCTAssertEqual(DictationLanguage(rawValue: "auto"), .auto)
        XCTAssertEqual(DictationLanguage(rawValue: "system"), .system)
        XCTAssertEqual(DictationLanguage(rawValue: "ja"), .locale("ja"))

        let usLocale = Locale(identifier: "en_US")
        XCTAssertEqual(DictationLanguage.auto.whisperLanguageCode(systemLocale: usLocale), "auto")
        XCTAssertEqual(DictationLanguage.system.whisperLanguageCode(systemLocale: usLocale), "en")
        XCTAssertEqual(DictationLanguage.locale("ja").whisperLanguageCode(systemLocale: usLocale), "ja")
        XCTAssertEqual(DictationLanguage.locale("ko").resolvedLocale(systemLocale: usLocale).identifier, "ko")

        let autoSteering = TranscriptionSteeringPrompt.build(
            vocabulary: [:],
            tone: .neutral,
            verbatim: false,
            language: .auto
        )
        XCTAssertFalse(autoSteering.contains("Spoken language:"))

        let japaneseSteering = TranscriptionSteeringPrompt.build(
            vocabulary: [:],
            tone: .neutral,
            verbatim: false,
            language: .locale("ja")
        )
        XCTAssertTrue(japaneseSteering.contains("Japanese"))
        XCTAssertTrue(japaneseSteering.contains("without translating"))

        let correctionPrompt = CorrectionPromptBuilder.systemPrompt(
            policy: CorrectionPolicy(),
            protectedSpans: [],
            locale: Locale(identifier: "en_US"),
            dictationLanguage: .locale("ko")
        )
        XCTAssertTrue(correctionPrompt.contains("locale ko"))
        XCTAssertTrue(correctionPrompt.contains("Do not translate it."))
    }

    func testVoiceTerminalDiagnosticMapsInProcessWhisperToOnDevice() {
        let snapshot = VoiceSessionSnapshotFactory.make(
            bundleIdentifier: "com.test",
            processIdentifier: 42,
            generation: SessionGeneration(rawValue: 1),
            engine: .whisperLocal,
            dictationLanguage: .locale("ja")
        )
        XCTAssertEqual(snapshot.speechProvider.id, VoiceSessionSnapshotFactory.ProviderID.whisperInProcess)
        XCTAssertEqual(snapshot.privacyRoute, .onDeviceOnly)
        XCTAssertEqual(snapshot.dictationLanguage, .locale("ja"))
        XCTAssertEqual(snapshot.localeIdentifier, "ja")

        let failure = VoiceFailure(
            stage: .recognition,
            code: .modelNotFound,
            providerID: VoiceSessionSnapshotFactory.ProviderID.whisperInProcess
        )
        let diagnostic = VoiceTerminalDiagnostic(failure: failure, snapshot: snapshot)
        XCTAssertEqual(diagnostic.provider, .whisperCpp)
        XCTAssertEqual(diagnostic.locality, .onDevice)
    }
}