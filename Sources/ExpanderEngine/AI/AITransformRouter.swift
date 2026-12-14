import Foundation

/// Unified macOS 14+ AI transform router that selects between Apple Foundation Models
/// (macOS 26+), `EmbeddedLocalLLMBackend` (in-process GGUF runtime), and
/// `LocalHTTPTransformBackend` (Ollama / OpenAI-compatible loopback servers)
/// based on `AIPreferences.providerMode`.
public actor AITransformRouter: AITransformBackend {
    public static let shared = AITransformRouter()

    public nonisolated let backendID = "devtype.ai.router"

    private let appleBackend: (any AITransformBackend)?
    private let embeddedBackend: (any AITransformBackend)?
    private let localBackend: any AITransformBackend
    private let providerModeProvider: @Sendable () -> AIProviderMode
    private let endpointProvider: @Sendable () -> URL
    private let embeddedStorage: LocalModelStorageManager

    /// Thread-safe cache of the most recent local endpoint availability probe so synchronous
    /// callers (`AITextTransformSupport.availability`) can observe live local readiness without
    /// blocking the main thread.
    private let availabilityCache = LocalAvailabilityCache()

    public init() {
        #if canImport(FoundationModels)
        if #available(macOS 26.0, *) {
            self.appleBackend = AppleFoundationModelsBackend(transformer: .shared)
        } else {
            self.appleBackend = nil
        }
        #else
        self.appleBackend = nil
        #endif
        self.embeddedBackend = EmbeddedLocalLLMBackend()
        self.localBackend = LocalHTTPTransformBackend.shared
        self.providerModeProvider = { AIPreferences.providerMode }
        self.endpointProvider = { VoicePreferences.localLLMEndpoint }
        self.embeddedStorage = .shared
    }

    /// Injectable initializer for deterministic unit tests (routing, fallback, cancellation).
    public init(
        appleBackend: (any AITransformBackend)?,
        embeddedBackend: (any AITransformBackend)? = nil,
        localBackend: any AITransformBackend = LocalHTTPTransformBackend.shared,
        providerModeProvider: @escaping @Sendable () -> AIProviderMode,
        endpointProvider: @escaping @Sendable () -> URL = { VoicePreferences.localLLMEndpoint },
        embeddedStorage: LocalModelStorageManager = .shared
    ) {
        self.appleBackend = appleBackend
        self.embeddedBackend = embeddedBackend
        self.localBackend = localBackend
        self.providerModeProvider = providerModeProvider
        self.endpointProvider = endpointProvider
        self.embeddedStorage = embeddedStorage
    }

    /// Unloads resident embedded model weights immediately (e.g. after deleting a model).
    public func unloadEmbeddedWeights() async {
        if let embedded = embeddedBackend as? EmbeddedLocalLLMBackend {
            await embedded.unloadWeights()
        }
    }

    /// Synchronous availability snapshot for non-async callers.
    public nonisolated func synchronousAvailability() -> AIModelAvailability {
        switch providerModeProvider() {
        case .appleIntelligence:
            return AITextTransformSupport.appleAvailability
        case .embeddedLocalLLM:
            return embeddedStorage.resolvedInstalledModel() != nil
                ? .available
                : .unavailable(.modelNotReady)
        case .localLLM:
            let endpoint = endpointProvider()
            guard (try? LocalLLMEndpointRoute.resolve(endpoint)) != nil else {
                return .unavailable(.localEndpointInvalid)
            }
            return availabilityCache.get(for: endpoint) ?? .unavailable(.localServerUnreachable)
        case .automatic:
            let apple = AITextTransformSupport.appleAvailability
            if case .available = apple {
                return .available
            }
            if embeddedBackend != nil, embeddedStorage.resolvedInstalledModel() != nil {
                return .available
            }
            let endpoint = endpointProvider()
            if let cached = availabilityCache.get(for: endpoint) {
                return cached
            }
            return apple
        }
    }

    /// Clears cached local endpoint availability (e.g. after Preferences changes the endpoint).
    public nonisolated func invalidateLocalAvailabilityCache() {
        availabilityCache.clear()
    }

    public func availability() async -> AIModelAvailability {
        switch providerModeProvider() {
        case .appleIntelligence:
            if let appleBackend {
                return await appleBackend.availability()
            }
            return AITextTransformSupport.appleAvailability
        case .embeddedLocalLLM:
            if let embeddedBackend {
                return await embeddedBackend.availability()
            }
            return .unavailable(.modelNotReady)
        case .localLLM:
            let endpoint = endpointProvider()
            let result = await localBackend.availability()
            availabilityCache.set(result, for: endpoint)
            return result
        case .automatic:
            if let appleBackend {
                let apple = await appleBackend.availability()
                if case .available = apple {
                    return .available
                }
            }
            if let embeddedBackend {
                let embedded = await embeddedBackend.availability()
                if case .available = embedded {
                    return .available
                }
            }
            let endpoint = endpointProvider()
            let local = await localBackend.availability()
            availabilityCache.set(local, for: endpoint)
            return local
        }
    }

    public func prewarm(
        kind: AITransformKind = .proofread,
        customInstructions: String? = nil
    ) async {
        switch providerModeProvider() {
        case .appleIntelligence:
            if let appleBackend, case .available = await appleBackend.availability() {
                await appleBackend.prewarm(kind: kind, customInstructions: customInstructions)
            }
        case .embeddedLocalLLM:
            if let embeddedBackend, case .available = await embeddedBackend.availability() {
                await embeddedBackend.prewarm(kind: kind, customInstructions: customInstructions)
            }
        case .localLLM:
            return
        case .automatic:
            if let appleBackend, case .available = await appleBackend.availability() {
                await appleBackend.prewarm(kind: kind, customInstructions: customInstructions)
                return
            }
            if let embeddedBackend, case .available = await embeddedBackend.availability() {
                await embeddedBackend.prewarm(kind: kind, customInstructions: customInstructions)
            }
        }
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
        let once = AITransformOnceCompletion(queue: completionQueue, handler: completion)
        let handle = AITransformDiscardHandle(once: once)
        let partialQueue = completionQueue
        let task = Task {
            await previous?.settled()
            guard !Task.isCancelled else {
                once.complete(.failure(.discarded))
                return
            }

            let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                once.complete(.failure(.emptyInput))
                return
            }

            if let local = AILocalTransform.run(kind: kind, input: input) {
                if case .success(let text) = local {
                    AIDiagnosticsStore.shared.recordSuccess(kind: kind.rawValue)
                    if let onPartial {
                        partialQueue.async { onPartial(text) }
                    }
                }
                once.complete(local)
                return
            }

            if kind == .custom, AIActionSelection.normalized(customInstructions ?? "") == nil {
                once.complete(.failure(.missingInstructions))
                return
            }

            let resolution = await self.resolveBackend()
            guard !Task.isCancelled else {
                once.complete(.failure(.discarded))
                return
            }

            let backend: any AITransformBackend
            switch resolution {
            case .backend(let selected):
                backend = selected
            case .unavailable(let reason):
                once.complete(.failure(.unavailable(reason)))
                return
            }

            let childBox = ChildHandleBox()
            let result: Result<String, AITransformError> = await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    let child = backend.transformStreaming(
                        kind: kind,
                        input: input,
                        customInstructions: customInstructions,
                        after: nil,
                        onPartial: onPartial,
                        completionQueue: completionQueue,
                        completion: { outcome in
                            continuation.resume(returning: outcome)
                        }
                    )
                    childBox.attach(child)
                }
            } onCancel: {
                childBox.discard()
            }
            // Wait for the child backend to unwind and release its single-flight latch
            // before this outer handle's `settled()` resolves.
            await childBox.settled()
            if case .success = result, backend.backendID == self.localBackend.backendID {
                self.availabilityCache.set(.available, for: self.endpointProvider())
            }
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
        await withCheckedContinuation { continuation in
            _ = transformStreaming(
                kind: kind,
                input: input,
                customInstructions: customInstructions,
                after: nil,
                onPartial: nil,
                completionQueue: .global(qos: .userInitiated),
                completion: { result in
                    continuation.resume(returning: result)
                }
            )
        }
    }

    // MARK: - Resolution

    private enum Resolution {
        case backend(any AITransformBackend)
        case unavailable(AIModelAvailability.Reason)
    }

    private func resolveBackend() async -> Resolution {
        switch providerModeProvider() {
        case .appleIntelligence:
            guard let appleBackend else {
                if case .unavailable(let reason) = AITextTransformSupport.appleAvailability {
                    return .unavailable(reason)
                }
                return .unavailable(.unsupportedOS)
            }
            let avail = await appleBackend.availability()
            if case .available = avail {
                return .backend(appleBackend)
            }
            if case .unavailable(let reason) = avail {
                return .unavailable(reason)
            }
            return .backend(appleBackend)
        case .embeddedLocalLLM:
            guard let embeddedBackend else {
                return .unavailable(.modelNotReady)
            }
            return .backend(embeddedBackend)
        case .localLLM:
            return .backend(localBackend)
        case .automatic:
            if let appleBackend, case .available = await appleBackend.availability() {
                return .backend(appleBackend)
            }
            if let embeddedBackend, case .available = await embeddedBackend.availability() {
                return .backend(embeddedBackend)
            }
            return .backend(localBackend)
        }
    }
}

private final class LocalAvailabilityCache: @unchecked Sendable {
    private let lock = UnfairLock()
    private var endpointKey: String?
    private var availability: AIModelAvailability?

    func get(for endpoint: URL) -> AIModelAvailability? {
        lock.withLock {
            guard endpointKey == endpoint.absoluteString else { return nil }
            return availability
        }
    }

    func set(_ availability: AIModelAvailability, for endpoint: URL) {
        lock.withLock {
            self.endpointKey = endpoint.absoluteString
            self.availability = availability
        }
    }

    func clear() {
        lock.withLock {
            self.endpointKey = nil
            self.availability = nil
        }
    }
}

private final class ChildHandleBox: @unchecked Sendable {
    private let lock = UnfairLock()
    private var handle: AITransformDiscardHandle?
    private var discardRequested = false

    func attach(_ handle: AITransformDiscardHandle) {
        let shouldDiscard: Bool = lock.withLock {
            self.handle = handle
            return discardRequested
        }
        if shouldDiscard {
            handle.discard()
        }
    }

    func discard() {
        let current: AITransformDiscardHandle? = lock.withLock {
            discardRequested = true
            return handle
        }
        current?.discard()
    }

    func settled() async {
        guard let current = lock.withLock({ handle }) else { return }
        await current.settled()
    }
}
