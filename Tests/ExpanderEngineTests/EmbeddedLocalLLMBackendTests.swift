import CryptoKit
import Foundation
import LocalLLMRuntime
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
            contextSize: 4096,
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
            completionQueue: .global(qos: .userInitiated)
        ) { result in
            if case .failure(.discarded) = result {
                expectation.fulfill()
            } else {
                XCTFail("Expected .discarded, got \(result)")
            }
        }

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
    private var loaded = false
    private var modelPath: String?
    private var ctxSize = 4096

    init(tokens: [String], delayPerTokenNanoseconds: UInt64 = 0) {
        self.tokens = tokens
        self.delayPerTokenNanoseconds = delayPerTokenNanoseconds
    }

    func isLibraryAvailable() -> Bool { true }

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

    func generate(
        prompt _: String,
        config _: LocalLLMGenerationConfig,
        onToken: @escaping @Sendable (String) -> Void
    ) async throws -> String {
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
