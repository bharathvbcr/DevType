import Foundation
import LocalLLMRuntime

// MARK: - Backend Protocol

/// macOS 14+ contract for an on-device AI text transform backend.
public protocol AITransformBackend: Sendable {
    var kind: AITransformBackendKind { get }
    func availability() async -> AIModelAvailability
    func prewarm(kind: AITransformKind, customInstructions: String?) async
    func transform(
        kind: AITransformKind,
        input: String,
        customInstructions: String?,
        streamPartials: Bool,
        onPartial: (@Sendable (String?) -> Void)?
    ) async -> Result<String, AITransformError>
}

// MARK: - Apple Foundation Models Backend (macOS 26+)

/// Delegates to Apple's on-device `AITextTransformer` on macOS 26+ when Foundation Models
/// is available; reports `.unavailable` cleanly on macOS 14–25.
public struct AppleFoundationModelsBackend: AITransformBackend {
    public let kind: AITransformBackendKind = .appleFoundationModels

    public init() {}

    public func availability() async -> AIModelAvailability {
        AITextTransformSupport.availability
    }

    public func prewarm(kind: AITransformKind, customInstructions: String?) async {
        #if canImport(FoundationModels)
        if #available(macOS 26.0, *) {
            await AITextTransformer.shared.prewarm(
                kind: kind,
                customInstructions: customInstructions
            )
        }
        #endif
    }

    public func transform(
        kind: AITransformKind,
        input: String,
        customInstructions: String?,
        streamPartials: Bool,
        onPartial: (@Sendable (String?) -> Void)?
    ) async -> Result<String, AITransformError> {
        #if canImport(FoundationModels)
        if #available(macOS 26.0, *) {
            let box = HandleBox()
            return await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    let handle = AITextTransformer.shared.transformStreaming(
                        kind: kind,
                        input: input,
                        customInstructions: customInstructions,
                        onPartial: streamPartials ? onPartial : nil,
                        completionQueue: .global(qos: .userInitiated),
                        completion: { result in
                            continuation.resume(returning: result)
                        }
                    )
                    box.attach(handle)
                }
            } onCancel: {
                box.discard()
            }
        }
        #endif
        let reason = AITextTransformSupport.unavailableReason(
            hasFoundationModels: false,
            isCompatibleOS: AITextTransformSupport.isRunningOnCompatibleOS
        )
        return .failure(.unavailable(reason))
    }
}

private final class HandleBox: @unchecked Sendable {
    private let lock = NSLock()
    private var handle: AITransformDiscardHandle?
    private var cancelled = false

    func attach(_ handle: AITransformDiscardHandle) {
        let shouldDiscard: Bool = lock.withLock {
            self.handle = handle
            return cancelled
        }
        if shouldDiscard {
            handle.discard()
        }
    }

    func discard() {
        let current: AITransformDiscardHandle? = lock.withLock {
            cancelled = true
            return handle
        }
        current?.discard()
    }
}

// MARK: - Embedded Local LLM Backend (macOS 14+)

/// In-process local LLM backend with on-demand loading, token streaming, cooperative
/// cancellation, single-flight execution, automatic idle unloading, and macOS memory
/// pressure eviction.
public actor EmbeddedLocalLLMBackend: AITransformBackend {
    public let kind: AITransformBackendKind = .embeddedLocalLLM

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

    public func prewarm(kind _: AITransformKind, customInstructions _: String?) async {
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

    public func transform(
        kind: AITransformKind,
        input: String,
        customInstructions: String?,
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
            customInstructions: customInstructions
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

// MARK: - Local HTTP Transform Backend (Loopback Ollama / OpenAI-Compatible)

/// Loopback-only HTTP backend supporting Ollama (`/api/chat`, `/api/generate`) and
/// OpenAI-compatible (`/v1/chat/completions`) local servers on macOS 14+.
public actor LocalHTTPTransformBackend: AITransformBackend {
    public let kind: AITransformBackendKind = .localHTTP

    public typealias HTTPTransport = @Sendable (URLRequest) async throws -> (Data, URLResponse)

    private let endpointProvider: @Sendable () -> URL
    private let modelProvider: @Sendable () -> String
    private let transport: HTTPTransport
    private let defaultContextSize: Int

    private var inFlight = false
    private var repeats = AIRepeatTracker()

    public init(
        endpointProvider: @escaping @Sendable () -> URL = { AIPreferences.localHTTPEndpoint },
        modelProvider: @escaping @Sendable () -> String = { AIPreferences.localHTTPModel },
        defaultContextSize: Int = 8192,
        transport: HTTPTransport? = nil
    ) {
        self.endpointProvider = endpointProvider
        self.modelProvider = modelProvider
        self.defaultContextSize = defaultContextSize
        self.transport = transport ?? { request in
            try await LocalEndpointSecurity.data(
                for: request,
                maximumResponseBytes: LocalEndpointSecurity.maximumCorrectionResponseBytes
            )
        }
    }

    public func availability() async -> AIModelAvailability {
        let endpoint = endpointProvider()
        let model = modelProvider().trimmingCharacters(in: .whitespacesAndNewlines)
        guard !model.isEmpty,
              (try? LocalCorrectionEndpointRoute.resolve(endpoint)) != nil else {
            return .unavailable(.modelNotReady)
        }
        return .available
    }

    public func prewarm(kind _: AITransformKind, customInstructions _: String?) async {
        // External local HTTP servers manage their own model residency.
    }

    public func transform(
        kind: AITransformKind,
        input: String,
        customInstructions: String?,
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

        let endpoint = endpointProvider()
        let model = modelProvider().trimmingCharacters(in: .whitespacesAndNewlines)
        guard !model.isEmpty else {
            return .failure(.unavailable(.modelNotReady))
        }

        let route: LocalCorrectionEndpointRoute
        do {
            route = try LocalCorrectionEndpointRoute.resolve(endpoint)
        } catch {
            return .failure(.unavailable(.modelNotReady))
        }

        inFlight = true
        defer { inFlight = false }

        let instructions = AITransformPipeline.resolvedInstructions(
            kind: kind,
            customInstructions: customInstructions
        )
        let attempt = repeats.attempt(
            for: kind.rawValue + "\u{1f}" + instructions + "\u{1f}" + trimmed
        )
        let httpTransport = transport

        return await AITransformPipeline.execute(
            kind: kind,
            input: input,
            customInstructions: customInstructions,
            contextSize: defaultContextSize,
            attempt: attempt,
            streamPartials: streamPartials,
            onPartial: onPartial
        ) { request, onCumulative in
            let urlRequest = try Self.makeRequest(route: route, model: model, request: request)
            let (data, response) = try await httpTransport(urlRequest)
            try Task.checkCancellation()
            guard let http = response as? HTTPURLResponse,
                  (200...299).contains(http.statusCode) else {
                throw AITransformError.decodingFailure
            }
            let text = try Self.decodeResponse(data: data, route: route)
            if request.streamPartials {
                onCumulative(text)
            }
            return text
        }
    }

    static func makeRequest(
        route: LocalCorrectionEndpointRoute,
        model: String,
        request: AITransformPipeline.GenerationRequest
    ) throws -> URLRequest {
        try LocalEndpointSecurity.validated(route.correctionURL)

        let body: [String: Any]
        switch route.api {
        case .ollamaChat:
            body = [
                "model": model,
                "messages": [
                    ["role": "system", "content": request.systemInstructions],
                    ["role": "user", "content": request.userPrompt]
                ],
                "stream": false,
                "options": [
                    "temperature": request.temperature,
                    "num_predict": request.maxResponseTokens
                ]
            ]
        case .ollamaGenerate:
            body = [
                "model": model,
                "prompt": request.systemInstructions + "\n\n" + request.userPrompt,
                "stream": false,
                "options": [
                    "temperature": request.temperature,
                    "num_predict": request.maxResponseTokens
                ]
            ]
        case .openAIChatCompletions:
            body = [
                "model": model,
                "messages": [
                    ["role": "system", "content": request.systemInstructions],
                    ["role": "user", "content": request.userPrompt]
                ],
                "temperature": request.temperature,
                "max_tokens": request.maxResponseTokens
            ]
        }

        var urlRequest = URLRequest(url: route.correctionURL)
        urlRequest.httpMethod = "POST"
        urlRequest.timeoutInterval = 120
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        urlRequest.httpBody = try JSONSerialization.data(withJSONObject: body)
        return urlRequest
    }

    static func decodeResponse(
        data: Data,
        route: LocalCorrectionEndpointRoute
    ) throws -> String {
        switch route.api {
        case .ollamaChat:
            struct Response: Decodable {
                struct Message: Decodable { let content: String? }
                let message: Message?
            }
            let parsed = try JSONDecoder().decode(Response.self, from: data)
            guard let content = parsed.message?.content else {
                throw AITransformError.decodingFailure
            }
            return content
        case .ollamaGenerate:
            struct Response: Decodable {
                let response: String?
            }
            let parsed = try JSONDecoder().decode(Response.self, from: data)
            guard let content = parsed.response else {
                throw AITransformError.decodingFailure
            }
            return content
        case .openAIChatCompletions:
            struct Response: Decodable {
                struct Choice: Decodable {
                    struct Message: Decodable { let content: String? }
                    let message: Message?
                }
                let choices: [Choice]
            }
            let parsed = try JSONDecoder().decode(Response.self, from: data)
            guard let content = parsed.choices.first?.message?.content else {
                throw AITransformError.decodingFailure
            }
            return content
        }
    }
}

// MARK: - Router Actor

/// Single macOS 14+ entry point routing AI text transforms across Apple Foundation Models,
/// the embedded in-process local LLM runtime, and optional loopback HTTP servers.
public actor AITransformRouter {
    public static let shared = AITransformRouter()

    private let appleBackend: any AITransformBackend
    private let embeddedBackend: any AITransformBackend
    private let localHTTPBackend: any AITransformBackend
    private let selectedBackendProvider: @Sendable () -> AITransformBackendKind

    public init(
        appleBackend: any AITransformBackend = AppleFoundationModelsBackend(),
        embeddedBackend: any AITransformBackend = EmbeddedLocalLLMBackend(),
        localHTTPBackend: any AITransformBackend = LocalHTTPTransformBackend(),
        selectedBackendProvider: @escaping @Sendable () -> AITransformBackendKind = {
            AIPreferences.selectedBackend
        }
    ) {
        self.appleBackend = appleBackend
        self.embeddedBackend = embeddedBackend
        self.localHTTPBackend = localHTTPBackend
        self.selectedBackendProvider = selectedBackendProvider
    }

    /// Synchronous availability probe for UI surfaces (action panel, preferences, palette, home).
    public nonisolated static func availability(
        for backend: AITransformBackendKind = AIPreferences.selectedBackend,
        storage: LocalModelStorageManager = .shared
    ) -> AIModelAvailability {
        switch backend {
        case .appleFoundationModels:
            return AITextTransformSupport.availability
        case .embeddedLocalLLM:
            return storage.resolvedInstalledModel() != nil
                ? .available
                : .unavailable(.modelNotReady)
        case .localHTTP:
            let model = AIPreferences.localHTTPModel.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !model.isEmpty,
                  (try? LocalCorrectionEndpointRoute.resolve(AIPreferences.localHTTPEndpoint)) != nil else {
                return .unavailable(.modelNotReady)
            }
            return .available
        }
    }

    public func activeBackendKind() -> AITransformBackendKind {
        selectedBackendProvider()
    }

    private func activeBackend() -> any AITransformBackend {
        switch selectedBackendProvider() {
        case .appleFoundationModels:
            return appleBackend
        case .embeddedLocalLLM:
            return embeddedBackend
        case .localHTTP:
            return localHTTPBackend
        }
    }

    public func availability() async -> AIModelAvailability {
        await activeBackend().availability()
    }

    public func prewarm(
        kind: AITransformKind = .proofread,
        customInstructions: String? = nil
    ) async {
        await activeBackend().prewarm(kind: kind, customInstructions: customInstructions)
    }

    /// Unloads resident embedded model weights immediately (e.g. after deleting a model).
    public func unloadEmbeddedWeights() async {
        if let embedded = embeddedBackend as? EmbeddedLocalLLMBackend {
            await embedded.unloadWeights()
        }
    }

    /// Async entry point for tests and structured concurrency callers.
    public func transform(
        kind: AITransformKind,
        input: String,
        customInstructions: String? = nil,
        streamPartials: Bool = false,
        onPartial: (@Sendable (String?) -> Void)? = nil
    ) async -> Result<String, AITransformError> {
        if let local = AILocalTransform.run(kind: kind, input: input) {
            return local
        }
        return await activeBackend().transform(
            kind: kind,
            input: input,
            customInstructions: customInstructions,
            streamPartials: streamPartials,
            onPartial: onPartial
        )
    }

    /// GCD-style direct transform entry point returning a cooperative `AITransformDiscardHandle`.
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
            after: previous,
            onPartial: nil,
            completionQueue: completionQueue,
            completion: completion
        )
    }

    /// GCD-style streaming transform entry point with cooperative cancellation and
    /// deterministic handover from `previous`.
    public nonisolated func transformStreaming(
        kind: AITransformKind,
        input: String,
        customInstructions: String? = nil,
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
}
