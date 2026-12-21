import Foundation
import LocalLLMRuntime

/// In-process local LLM backend with on-demand loading, token streaming, cooperative
/// cancellation, single-flight execution, automatic idle unloading, and macOS memory
/// pressure eviction.
public actor EmbeddedLocalLLMBackend: AITransformBackend {
    public nonisolated let backendID = "local.embedded"

    private let storage: LocalModelStorageManager
    private let engine: any LocalLLMRuntimeEngine
    private let idleTimeoutProvider: @Sendable () -> TimeInterval
    private let selectedModelIDProvider: @Sendable () -> String?
    private let memoryPressureSource: DispatchSourceMemoryPressure?

    private var inFlight = false
    private var loadedModelID: String?
    private var idleUnloadTask: Task<Void, Never>?
    private var repeats = AIRepeatTracker()
    private var retrySeed: UInt32 = 1

    public init(
        storage: LocalModelStorageManager = .shared,
        engine: any LocalLLMRuntimeEngine = LlamaCppLocalLLMRuntime(),
        idleTimeoutProvider: @escaping @Sendable () -> TimeInterval = {
            AIPreferences.embeddedIdleUnloadSeconds
        },
        selectedModelIDProvider: @escaping @Sendable () -> String? = {
            AIPreferences.selectedLocalModelID
        },
        observeMemoryPressure: Bool = true
    ) {
        self.storage = storage
        self.engine = engine
        self.idleTimeoutProvider = idleTimeoutProvider
        self.selectedModelIDProvider = selectedModelIDProvider

        if observeMemoryPressure {
            let source = DispatchSource.makeMemoryPressureSource(
                eventMask: [.warning, .critical],
                queue: DispatchQueue.global(qos: .utility)
            )
            self.memoryPressureSource = source
            source.setEventHandler { [weak self] in
                guard let self else { return }
                Task { await self.handleMemoryPressure() }
            }
            source.resume()
        } else {
            self.memoryPressureSource = nil
        }
    }

    deinit {
        idleUnloadTask?.cancel()
        memoryPressureSource?.cancel()
    }

    public func availability() async -> AIModelAvailability {
        guard storage.resolvedInstalledModel(preferredID: selectedModelIDProvider()) != nil else {
            return .unavailable(.modelNotReady)
        }
        return .available
    }

    public func isModelLoaded() async -> Bool {
        await engine.isLoaded()
    }

    public func prewarm(kind _: AITransformKind = .proofread, customInstructions _: String? = nil) async {
        await prewarm(kind: .proofread, customInstructions: nil, intentContext: nil)
    }

    public func prewarm(
        kind _: AITransformKind = .proofread,
        customInstructions _: String? = nil,
        intentContext _: AppIntentContext?
    ) async {
        guard !inFlight else { return }
        guard let model = storage.resolvedInstalledModel(preferredID: selectedModelIDProvider()) else {
            return
        }
        do {
            try await ensureLoaded(model)
            scheduleIdleUnload()
        } catch {
            DevTypeLog.store.debug(
                "[AI] embedded prewarm skipped: \(DevTypeLog.errorMetadata(error), privacy: .public)"
            )
        }
    }

    /// Immediately releases resident model weights (called on idle timeout, memory pressure,
    /// or model deletion).
    public func unloadWeights() async {
        idleUnloadTask?.cancel()
        idleUnloadTask = nil
        await engine.unloadModel()
        loadedModelID = nil
    }

    /// Responds to macOS `.warning` or `.critical` memory pressure by immediately releasing
    /// model weights. Exposed for deterministic unit tests simulating memory pressure.
    public func handleMemoryPressure() async {
        DevTypeLog.store.info("[AI] embedded runtime received memory pressure — unloading weights")
        await unloadWeights()
    }

    public nonisolated func transform(
        kind: AITransformKind,
        input: String,
        customInstructions: String? = nil,
        after previous: AITransformDiscardHandle? = nil,
        completionQueue: DispatchQueue = .main,
        completion: @escaping @Sendable (Result<String, AITransformError>) -> Void
    ) -> AITransformDiscardHandle {
        transformStreaming(
            kind: kind,
            input: input,
            customInstructions: customInstructions,
            intentContext: nil,
            after: previous,
            onPartial: nil,
            completionQueue: completionQueue,
            completion: completion
        )
    }

    public nonisolated func transform(
        kind: AITransformKind,
        input: String,
        customInstructions: String? = nil,
        intentContext: AppIntentContext?,
        after previous: AITransformDiscardHandle? = nil,
        completionQueue: DispatchQueue = .main,
        completion: @escaping @Sendable (Result<String, AITransformError>) -> Void
    ) -> AITransformDiscardHandle {
        transformStreaming(
            kind: kind,
            input: input,
            customInstructions: customInstructions,
            intentContext: intentContext,
            after: previous,
            onPartial: nil,
            completionQueue: completionQueue,
            completion: completion
        )
    }

    public nonisolated func transformStreaming(
        kind: AITransformKind,
        input: String,
        customInstructions: String? = nil,
        after previous: AITransformDiscardHandle? = nil,
        onPartial: (@Sendable (String?) -> Void)?,
        completionQueue: DispatchQueue = .main,
        completion: @escaping @Sendable (Result<String, AITransformError>) -> Void
    ) -> AITransformDiscardHandle {
        transformStreaming(
            kind: kind,
            input: input,
            customInstructions: customInstructions,
            intentContext: nil,
            after: previous,
            onPartial: onPartial,
            completionQueue: completionQueue,
            completion: completion
        )
    }

    public nonisolated func transformStreaming(
        kind: AITransformKind,
        input: String,
        customInstructions: String? = nil,
        intentContext: AppIntentContext?,
        after previous: AITransformDiscardHandle? = nil,
        onPartial: (@Sendable (String?) -> Void)?,
        completionQueue: DispatchQueue = .main,
        completion: @escaping @Sendable (Result<String, AITransformError>) -> Void
    ) -> AITransformDiscardHandle {
        let once = AITransformOnceCompletion(queue: completionQueue, handler: completion)
        let handle = AITransformDiscardHandle(once: once)
        let partialQueue = completionQueue
        let task = Task {
            await previous?.settled()
            guard !Task.isCancelled else {
                once.complete(.failure(.discarded))
                return
            }
            let result = await self.transform(
                kind: kind,
                input: input,
                customInstructions: customInstructions,
                intentContext: intentContext,
                streamPartials: onPartial != nil,
                onPartial: onPartial.map { callback in
                    { text in
                        partialQueue.async { callback(text) }
                    }
                }
            )
            once.complete(result)
        }
        handle.attach(task)
        return handle
    }

    public func transform(
        kind: AITransformKind,
        input: String,
        customInstructions: String? = nil
    ) async -> Result<String, AITransformError> {
        await transform(
            kind: kind,
            input: input,
            customInstructions: customInstructions,
            intentContext: nil,
            streamPartials: false,
            onPartial: nil
        )
    }

    public func transform(
        kind: AITransformKind,
        input: String,
        customInstructions: String? = nil,
        intentContext: AppIntentContext?
    ) async -> Result<String, AITransformError> {
        await transform(
            kind: kind,
            input: input,
            customInstructions: customInstructions,
            intentContext: intentContext,
            streamPartials: false,
            onPartial: nil
        )
    }

    public func transform(
        kind: AITransformKind,
        input: String,
        customInstructions: String?,
        intentContext: AppIntentContext? = nil,
        streamPartials: Bool,
        onPartial: (@Sendable (String?) -> Void)?
    ) async -> Result<String, AITransformError> {
        if let local = AILocalTransform.run(kind: kind, input: input) {
            return local
        }

        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return .failure(.emptyInput)
        }
        if kind == .custom, AIActionSelection.normalized(customInstructions ?? "") == nil {
            return .failure(.missingInstructions)
        }

        guard !inFlight else {
            return .failure(.busy)
        }

        guard let model = storage.resolvedInstalledModel(preferredID: selectedModelIDProvider()) else {
            return .failure(.unavailable(.modelNotReady))
        }

        inFlight = true
        idleUnloadTask?.cancel()
        idleUnloadTask = nil
        defer {
            inFlight = false
            scheduleIdleUnload()
        }

        do {
            try Task.checkCancellation()
            try await ensureLoaded(model)
        } catch is CancellationError {
            return .failure(.discarded)
        } catch let runtimeError as LocalLLMRuntimeError {
            return .failure(Self.mapRuntimeError(runtimeError))
        } catch {
            return .failure(.unknown(error.localizedDescription))
        }

        let instructions = AITransformPipeline.resolvedInstructions(
            kind: kind,
            customInstructions: customInstructions,
            intentContext: intentContext
        )
        let attempt = repeats.attempt(
            for: kind.rawValue + "\u{1f}" + instructions + "\u{1f}" + trimmed
        )
        let engineContext = await engine.contextSize()
        let contextSize = max(512, engineContext > 0 ? engineContext : model.contextSize)
        let seed = nextSeed()
        let runtimeEngine = engine

        return await AITransformPipeline.execute(
            kind: kind,
            input: input,
            customInstructions: customInstructions,
            intentContext: intentContext,
            contextSize: contextSize,
            attempt: attempt,
            streamPartials: streamPartials,
            onPartial: onPartial
        ) { request, onCumulative in
            let prompt = AITransformPipeline.formatChatMLPrompt(
                systemInstructions: request.systemInstructions,
                userPrompt: request.userPrompt
            )
            let config = LocalLLMGenerationConfig(
                temperature: request.temperature,
                maxTokens: request.maxResponseTokens,
                seed: seed &+ UInt32(request.attempt)
            )

            let accumulator = TokenAccumulator()
            do {
                return try await runtimeEngine.generate(
                    prompt: prompt,
                    config: config
                ) { piece in
                    let cumulative = accumulator.append(piece)
                    onCumulative(cumulative)
                }
            } catch let runtimeError as LocalLLMRuntimeError {
                throw Self.mapRuntimeError(runtimeError)
            }
        }
    }

    private func ensureLoaded(_ model: CuratedLocalModel) async throws {
        let modelURL = storage.fileURL(for: model)
        if loadedModelID == model.id,
           await engine.isLoaded(),
           await engine.loadedModelPath() == modelURL.path {
            return
        }
        try await engine.loadModel(at: modelURL, contextSize: model.contextSize)
        loadedModelID = model.id
    }

    private func scheduleIdleUnload() {
        idleUnloadTask?.cancel()
        idleUnloadTask = nil
        let timeout = idleTimeoutProvider()
        guard timeout > 0 else { return }
        let nanoseconds = UInt64(min(timeout, 86_400) * 1_000_000_000)
        idleUnloadTask = Task { [weak self] in
            do {
                try await Task.sleep(nanoseconds: nanoseconds)
            } catch {
                return
            }
            guard !Task.isCancelled, let self else { return }
            await self.unloadIfIdle()
        }
    }

    private func unloadIfIdle() async {
        guard !inFlight else { return }
        DevTypeLog.store.debug("[AI] embedded runtime idle timeout reached — unloading weights")
        await engine.unloadModel()
        loadedModelID = nil
        idleUnloadTask = nil
    }

    private func nextSeed() -> UInt32 {
        retrySeed &+= 1
        return retrySeed
    }

    private static func mapRuntimeError(_ error: LocalLLMRuntimeError) -> AITransformError {
        switch error {
        case .libraryUnavailable, .notLoaded:
            return .assetsUnavailable
        case .invalidModelFile, .loadFailed:
            return .unavailable(.modelNotReady)
        case .cancelled:
            return .discarded
        case .generationFailed:
            return .decodingFailure
        }
    }
}

private final class TokenAccumulator: @unchecked Sendable {
    private let lock = NSLock()
    private var text = ""

    func append(_ piece: String) -> String {
        lock.withLock {
            text += piece
            return text
        }
    }
}
