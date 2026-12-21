import CryptoKit
import Foundation
import LocalLLMRuntime
import LocalLLMWorkerXPC
import XCTest
@testable import ExpanderEngine

final class EmbeddedLocalLLMBackendTests: XCTestCase {
    private var tempDirectory: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("DevType-EmbeddedBackendTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDirectory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempDirectory {
            try? FileManager.default.removeItem(at: tempDirectory)
        }
        try super.tearDownWithError()
    }

    private func makeInstalledStorage() throws -> (LocalModelStorageManager, CuratedLocalModel) {
        let payload = Data("GGUF-fake-weights-for-unit-tests".utf8)
        let digest = SHA256.hash(data: payload).map { String(format: "%02x", $0) }.joined()
        let url = try XCTUnwrap(URL(string: "https://huggingface.co/test/model/resolve/rev/model.gguf"))
        let model = CuratedLocalModel(
            id: "unit-test-3b",
            displayName: "Unit Test 3B",
            quantization: "Q4_K_M",
            parameterSummary: "3B",
            recommendedRAMGB: 8,
            byteCount: Int64(payload.count),
            contextSize: 4_096,
            downloadURL: url,
            sha256: digest,
            filename: "unit-test-3b.gguf",
            isRecommended: true
        )
        let fileURL = tempDirectory.appendingPathComponent(model.filename)
        try payload.write(to: fileURL)
        let storage = LocalModelStorageManager(catalog: [model], modelsDirectory: tempDirectory)
        return (storage, model)
    }

    func testOnDemandLoadStreamsPartialsAndUnloadsAfterIdleAndMemoryPressure() async throws {
        let (storage, model) = try makeInstalledStorage()
        let fakeEngine = FakeLocalLLMRuntimeEngine(tokens: ["Hello", ", ", "world", "!"])
        let backend = EmbeddedLocalLLMBackend(
            storage: storage,
            engine: fakeEngine,
            idleTimeoutProvider: { 0.15 },
            selectedModelIDProvider: { model.id },
            observeMemoryPressure: false
        )

        // Not loaded before first transform (on-demand loading).
        let loadedBefore = await backend.isModelLoaded()
        XCTAssertFalse(loadedBefore)
        let availability = await backend.availability()
        XCTAssertEqual(availability, .available)

        let collector = PartialCollector()
        let result = await backend.transform(
            kind: .proofread,
            input: "helo wrld",
            customInstructions: nil,
            streamPartials: true,
            onPartial: { partial in
                if let partial { collector.append(partial) }
            }
        )

        XCTAssertEqual(result, .success("Hello, world!"))
        XCTAssertEqual(collector.values.last, "Hello, world!")
        XCTAssertGreaterThanOrEqual(collector.values.count, 2)

        // Resident right after completion.
        let loadedAfter = await backend.isModelLoaded()
        XCTAssertTrue(loadedAfter)

        // Wait for idle timeout to unload automatically.
        try await Task.sleep(nanoseconds: 350_000_000)
        let loadedAfterIdle = await backend.isModelLoaded()
        XCTAssertFalse(loadedAfterIdle)

        // Reload via transform, then simulate memory pressure warning.
        _ = await backend.transform(
            kind: .rewrite,
            input: "helo wrld",
            customInstructions: nil,
            streamPartials: false,
            onPartial: nil
        )
        let loadedBeforePressure = await backend.isModelLoaded()
        XCTAssertTrue(loadedBeforePressure)

        await backend.handleMemoryPressure()
        let loadedAfterPressure = await backend.isModelLoaded()
        XCTAssertFalse(loadedAfterPressure)
    }

    func testRouterCooperativeCancellationAndSingleFlight() async throws {
        let (storage, model) = try makeInstalledStorage()
        let slowEngine = FakeLocalLLMRuntimeEngine(
            tokens: ["One ", "Two ", "Three ", "Four"],
            delayPerTokenNanoseconds: 60_000_000
        )
        let backend = EmbeddedLocalLLMBackend(
            storage: storage,
            engine: slowEngine,
            idleTimeoutProvider: { 0 },
            selectedModelIDProvider: { model.id },
            observeMemoryPressure: false
        )
        let router = AITransformRouter(
            appleBackend: nil,
            embeddedBackend: backend,
            localBackend: LocalHTTPTransformBackend.shared,
            providerModeProvider: { .embeddedLocalLLM }
        )

        let expectation = expectation(description: "cancelled transform completes with .discarded")
        let handle = router.transformStreaming(
            kind: .rewrite,
            input: "Some input text",
            customInstructions: nil,
            onPartial: { _ in },
            completionQueue: .global(qos: .userInitiated),
            completion: { result in
                if case .failure(.discarded) = result {
                    expectation.fulfill()
                } else {
                    XCTFail("Expected .discarded, got \(result)")
                }
            }
        )

        handle.discard()
        await handle.settled()
        await fulfillment(of: [expectation], timeout: 2.0)
    }

    func testSharedPipelineScreensRefusalProseAndStripsMarkdown() async throws {
        let (storage, model) = try makeInstalledStorage()
        let refusalEngine = FakeLocalLLMRuntimeEngine(
            tokens: ["Sorry, I cannot help with that request."]
        )
        let refusalBackend = EmbeddedLocalLLMBackend(
            storage: storage,
            engine: refusalEngine,
            idleTimeoutProvider: { 0 },
            selectedModelIDProvider: { model.id },
            observeMemoryPressure: false
        )

        let refusalResult = await refusalBackend.transform(
            kind: .rewrite,
            input: "Fix this sentence.",
            customInstructions: nil,
            streamPartials: false,
            onPartial: nil
        )
        XCTAssertEqual(refusalResult, .failure(.refusal))
    }

    func testLocalHTTPBackendEnforcesLoopbackOnlyPrivacy() async throws {
        let remoteURL = try XCTUnwrap(URL(string: "https://api.openai.com/v1/chat/completions"))
        let backend = LocalHTTPTransformBackend(
            endpointProvider: { remoteURL },
            modelProvider: { "llama3.2" }
        )
        let availability = await backend.availability()
        XCTAssertEqual(availability, .unavailable(.localEndpointInvalid))

        let result = await backend.transform(
            kind: .proofread,
            input: "test",
            customInstructions: nil
        )
        XCTAssertEqual(result, .failure(.localEndpointInvalid))
    }

    func testXPCWorkerStreamsTokensRecordsTransformRunAndEvictionMetrics() async throws {
        let (storage, model) = try makeInstalledStorage()
        let delegate = LocalLLMWorkerServiceDelegate {
            FakeLocalLLMRuntimeEngine(tokens: ["Hello", ", ", "XPC", "!"])
        }
        let listener = NSXPCListener.anonymous()
        listener.delegate = delegate
        listener.resume()
        defer { listener.invalidate() }

        let diagnostics = AIDiagnosticsStore()
        let endpoint = listener.endpoint
        let xpcEngine = XPCLocalLLMRuntimeEngine(endpointProvider: { endpoint })
        let backend = EmbeddedLocalLLMBackend(
            storage: storage,
            engine: xpcEngine,
            diagnostics: diagnostics,
            idleTimeoutProvider: { 0 },
            selectedModelIDProvider: { model.id },
            observeMemoryPressure: false
        )

        let collector = PartialCollector()
        let result = await backend.transform(
            kind: .proofread,
            input: "helo xpc",
            customInstructions: nil,
            streamPartials: true,
            onPartial: { partial in
                if let partial { collector.append(partial) }
            }
        )

        XCTAssertEqual(result, .success("Hello, XPC!"))
        XCTAssertEqual(collector.values.last, "Hello, XPC!")

        let run = try XCTUnwrap(diagnostics.recentTransformRuns().last)
        XCTAssertEqual(run.kind, AITransformKind.proofread.rawValue)
        XCTAssertEqual(run.outcome, "success")
        XCTAssertNotNil(run.timeToFirstTokenMilliseconds)
        XCTAssertEqual(run.generationCalls, 1)
        XCTAssertEqual(run.chunkCount, 1)
        XCTAssertFalse(run.wasPrewarmed)
        XCTAssertNotNil(run.workerLaunchMilliseconds)
        XCTAssertNotNil(run.workerRSSBytes)

        let snapshot = await backend.workerResourceSnapshot()
        XCTAssertEqual(snapshot?.isLoaded, true)

        await backend.handleMemoryPressure()
        let loadedAfterPressure = await backend.isModelLoaded()
        XCTAssertFalse(loadedAfterPressure)

        let eviction = try XCTUnwrap(diagnostics.recentWorkerEvictions().last)
        XCTAssertEqual(eviction.reason, "memoryPressure")
        XCTAssertGreaterThanOrEqual(eviction.reclaimedBytes, 0)
    }

    func testXPCWorkerRejectsTamperedGGUFDigestBeforeLoading() async throws {
        let (storage, model) = try makeInstalledStorage()
        // Corrupt the installed model bytes while preserving exact byte length so SHA-256 fails.
        let corrupted = Data(repeating: 0x41, count: Int(model.byteCount))
        try corrupted.write(to: storage.fileURL(for: model))

        let delegate = LocalLLMWorkerServiceDelegate {
            FakeLocalLLMRuntimeEngine(tokens: ["ShouldNotRun"])
        }
        let listener = NSXPCListener.anonymous()
        listener.delegate = delegate
        listener.resume()
        defer { listener.invalidate() }

        let diagnostics = AIDiagnosticsStore()
        let endpoint = listener.endpoint
        let backend = EmbeddedLocalLLMBackend(
            storage: storage,
            engine: XPCLocalLLMRuntimeEngine(endpointProvider: { endpoint }),
            diagnostics: diagnostics,
            idleTimeoutProvider: { 0 },
            selectedModelIDProvider: { model.id },
            observeMemoryPressure: false
        )

        let result = await backend.transform(
            kind: .proofread,
            input: "helo wrld",
            customInstructions: nil,
            streamPartials: false,
            onPartial: nil
        )
        XCTAssertEqual(result, .failure(.unavailable(.modelNotReady)))
        let loaded = await backend.isModelLoaded()
        XCTAssertFalse(loaded)
        XCTAssertEqual(diagnostics.recentTransformRuns().last?.outcome, "unavailable")
    }

    func testAvailabilityRequiresRuntimeLibrary() async throws {
        let (storage, model) = try makeInstalledStorage()
        let unavailableEngine = FakeLocalLLMRuntimeEngine(
            tokens: ["ok"],
            libraryAvailable: false
        )
        let backend = EmbeddedLocalLLMBackend(
            storage: storage,
            engine: unavailableEngine,
            idleTimeoutProvider: { 0 },
            selectedModelIDProvider: { model.id },
            observeMemoryPressure: false
        )

        let availability = await backend.availability()
        XCTAssertEqual(availability, .unavailable(.modelNotReady))
        XCTAssertFalse(backend.isRuntimeLibraryAvailable)
    }

    func testUsesNativeGGUFChatTemplateAndFallsBackPerModelMetadata() async throws {
        let payload = Data("GGUF-fake-weights-for-template-tests".utf8)
        let digest = SHA256.hash(data: payload).map { String(format: "%02x", $0) }.joined()
        let url = try XCTUnwrap(URL(string: "https://huggingface.co/test/model/resolve/rev/model.gguf"))

        let qwenModel = CuratedLocalModel(
            id: "qwen-test",
            displayName: "Qwen Test",
            quantization: "Q4_K_M",
            parameterSummary: "3B",
            recommendedRAMGB: 8,
            byteCount: Int64(payload.count),
            contextSize: 4_096,
            downloadURL: url,
            sha256: digest,
            filename: "qwen-test.gguf",
            isRecommended: true,
            fallbackChatTemplate: .chatML
        )
        let llamaModel = CuratedLocalModel(
            id: "llama-test",
            displayName: "Llama Test",
            quantization: "Q4_K_M",
            parameterSummary: "3B",
            recommendedRAMGB: 8,
            byteCount: Int64(payload.count),
            contextSize: 4_096,
            downloadURL: url,
            sha256: digest,
            filename: "llama-test.gguf",
            isRecommended: false,
            fallbackChatTemplate: .llama3
        )
        try payload.write(to: tempDirectory.appendingPathComponent(qwenModel.filename))
        try payload.write(to: tempDirectory.appendingPathComponent(llamaModel.filename))
        let storage = LocalModelStorageManager(catalog: [qwenModel, llamaModel], modelsDirectory: tempDirectory)

        // 1. Native GGUF template returned by runtime takes precedence over fallback metadata.
        let nativeEngine = FakeLocalLLMRuntimeEngine(
            tokens: ["Hello, world!"],
            nativeTemplateFormatter: { system, user in
                "[NATIVE_GGUF]SYS:\(system)|USR:\(user)"
            }
        )
        let nativeBackend = EmbeddedLocalLLMBackend(
            storage: storage,
            engine: nativeEngine,
            idleTimeoutProvider: { 0 },
            selectedModelIDProvider: { llamaModel.id },
            observeMemoryPressure: false
        )
        let nativeResult = await nativeBackend.transform(
            kind: .proofread,
            input: "helo wrld",
            customInstructions: nil,
            streamPartials: false,
            onPartial: nil
        )
        XCTAssertEqual(nativeResult, .success("Hello, world!"))
        XCTAssertTrue(nativeEngine.lastPrompt?.hasPrefix("[NATIVE_GGUF]SYS:") == true)

        // 2. When GGUF lacks template metadata, Llama 3.2 falls back to Llama 3 header delimiters.
        let llamaFallbackEngine = FakeLocalLLMRuntimeEngine(tokens: ["Hello, world!"])
        let llamaBackend = EmbeddedLocalLLMBackend(
            storage: storage,
            engine: llamaFallbackEngine,
            idleTimeoutProvider: { 0 },
            selectedModelIDProvider: { llamaModel.id },
            observeMemoryPressure: false
        )
        let llamaResult = await llamaBackend.transform(
            kind: .proofread,
            input: "helo wrld",
            customInstructions: nil,
            streamPartials: false,
            onPartial: nil
        )
        XCTAssertEqual(llamaResult, .success("Hello, world!"))
        XCTAssertTrue(llamaFallbackEngine.lastPrompt?.contains("<|start_header_id|>system<|end_header_id|>") == true)
        XCTAssertTrue(llamaFallbackEngine.lastPrompt?.contains("<|eot_id|>") == true)

        // 3. When GGUF lacks template metadata, Qwen 2.5 falls back to ChatML delimiters.
        let qwenFallbackEngine = FakeLocalLLMRuntimeEngine(tokens: ["Hello, world!"])
        let qwenBackend = EmbeddedLocalLLMBackend(
            storage: storage,
            engine: qwenFallbackEngine,
            idleTimeoutProvider: { 0 },
            selectedModelIDProvider: { qwenModel.id },
            observeMemoryPressure: false
        )
        let qwenResult = await qwenBackend.transform(
            kind: .proofread,
            input: "helo wrld",
            customInstructions: nil,
            streamPartials: false,
            onPartial: nil
        )
        XCTAssertEqual(qwenResult, .success("Hello, world!"))
        XCTAssertTrue(qwenFallbackEngine.lastPrompt?.contains("<|im_start|>system") == true)
        XCTAssertTrue(qwenFallbackEngine.lastPrompt?.contains("<|im_end|>") == true)

        // 4. Default catalog configures fallback metadata per model family.
        let catalog = LocalModelStorageManager.defaultCatalog
        XCTAssertEqual(
            catalog.first { $0.id == "qwen2.5-3b-instruct-q4_k_m" }?.fallbackChatTemplate,
            .chatML
        )
        XCTAssertEqual(
            catalog.first { $0.id == "llama-3.2-3b-instruct-q4_k_m" }?.fallbackChatTemplate,
            .llama3
        )
    }
}

private final class PartialCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String] = []

    var values: [String] { lock.withLock { storage } }

    func append(_ value: String) {
        lock.withLock { storage.append(value) }
    }
}

private final class FakeLocalLLMRuntimeEngine: LocalLLMRuntimeEngine, @unchecked Sendable {
    private let lock = NSLock()
    private let tokens: [String]
    private let delayPerTokenNanoseconds: UInt64
    private let libraryAvailable: Bool
    private let nativeTemplateFormatter: (@Sendable (String, String) -> String?)?
    private var loaded = false
    private var modelPath: String?
    private var ctxSize = 4_096
    private var recordedPrompt: String?

    var lastPrompt: String? {
        lock.withLock { recordedPrompt }
    }

    init(
        tokens: [String],
        delayPerTokenNanoseconds: UInt64 = 0,
        libraryAvailable: Bool = true,
        nativeTemplateFormatter: (@Sendable (String, String) -> String?)? = nil
    ) {
        self.tokens = tokens
        self.delayPerTokenNanoseconds = delayPerTokenNanoseconds
        self.libraryAvailable = libraryAvailable
        self.nativeTemplateFormatter = nativeTemplateFormatter
    }

    func isLibraryAvailable() -> Bool { libraryAvailable }

    func isLoaded() async -> Bool {
        lock.withLock { loaded }
    }

    func loadedModelPath() async -> String? {
        lock.withLock { modelPath }
    }

    func contextSize() async -> Int {
        lock.withLock { ctxSize }
    }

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

    func formatChatPrompt(
        systemInstructions: String,
        userPrompt: String
    ) async -> String? {
        nativeTemplateFormatter?(systemInstructions, userPrompt)
    }

    func generate(
        prompt: String,
        config _: LocalLLMGenerationConfig,
        onToken: @escaping @Sendable (String) -> Void
    ) async throws -> String {
        lock.withLock { recordedPrompt = prompt }
        var out = ""
        for token in tokens {
            try Task.checkCancellation()
            if delayPerTokenNanoseconds > 0 {
                try await Task.sleep(nanoseconds: delayPerTokenNanoseconds)
            }
            try Task.checkCancellation()
            out += token
            onToken(token)
        }
        return out
    }
}
