import Foundation

/// Unified macOS 14+ AI transform router that selects between Apple Foundation Models
/// (macOS 26+) and `LocalHTTPTransformBackend` (Ollama / OpenAI-compatible loopback servers)
/// based on `AIPreferences.providerMode`.
public actor AITransformRouter: AITransformBackend {
    public static let shared = AITransformRouter()

    public nonisolated let backendID = "devtype.ai.router"

    private let appleBackend: (any AITransformBackend)?
    private let localBackend: any AITransformBackend
    private let providerModeProvider: @Sendable () -> AIProviderMode
    private let endpointProvider: @Sendable () -> URL

    /// Thread-safe cache of the most recent local endpoint availability probe so synchronous
    /// callers (`AITextTransformSupport.availability`) can observe live local readiness without
    /// blocking the main thread.
    private let availabilityCache = LocalAvailabilityCache()
    private var probeSequence: UInt64 = 0
    private var inFlightLocalProbe: (
        id: UInt64,
        endpoint: String,
        cacheGeneration: UInt64,
        task: Task<AIModelAvailability, Never>
    )?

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
        self.localBackend = LocalHTTPTransformBackend.shared
        self.providerModeProvider = { AIPreferences.providerMode }
        self.endpointProvider = { VoicePreferences.localLLMEndpoint }
    }

    /// Injectable initializer for deterministic unit tests (routing, fallback, cancellation).
    public init(
        appleBackend: (any AITransformBackend)?,
        localBackend: any AITransformBackend,
        providerModeProvider: @escaping @Sendable () -> AIProviderMode,
        endpointProvider: @escaping @Sendable () -> URL = { VoicePreferences.localLLMEndpoint }
    ) {
        self.appleBackend = appleBackend
        self.localBackend = localBackend
        self.providerModeProvider = providerModeProvider
        self.endpointProvider = endpointProvider
    }

    /// Synchronous availability snapshot for non-async callers.
    public nonisolated func synchronousAvailability() -> AIModelAvailability {
        switch providerModeProvider() {
        case .appleIntelligence:
            return AITextTransformSupport.appleAvailability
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
        case .localLLM:
            return await probeLocalAvailability(for: endpointProvider())
        case .automatic:
            if let appleBackend {
                let apple = await appleBackend.availability()
                if case .available = apple {
                    return .available
                }
            }
            return await probeLocalAvailability(for: endpointProvider())
        }
    }

    /// Coalesces concurrent local availability probes for the same endpoint and cache generation
    /// so overlapping triggers share one loopback readiness GET request.
    private func probeLocalAvailability(for endpoint: URL) async -> AIModelAvailability {
        let key = endpoint.absoluteString
        let startGeneration = availabilityCache.currentGeneration()
        if let existing = inFlightLocalProbe,
           existing.endpoint == key,
           existing.cacheGeneration == startGeneration {
            return await existing.task.value
        }

        probeSequence &+= 1
        let probeID = probeSequence
        let localBackend = self.localBackend
        let task = Task<AIModelAvailability, Never> {
            await localBackend.availability()
        }
        inFlightLocalProbe = (
            id: probeID,
            endpoint: key,
            cacheGeneration: startGeneration,
            task: task
        )
        let result = await task.value
        if inFlightLocalProbe?.id == probeID {
            inFlightLocalProbe = nil
        }
        if endpointProvider().absoluteString == key {
            availabilityCache.set(result, for: endpoint, ifGeneration: startGeneration)
        }
        return result
    }

    public func prewarm(
        kind: AITransformKind = .proofread,
        customInstructions: String? = nil
    ) async {
        let mode = providerModeProvider()
        guard mode == .automatic || mode == .appleIntelligence,
              let appleBackend else {
            return
        }
        if case .available = await appleBackend.availability() {
            await appleBackend.prewarm(kind: kind, customInstructions: customInstructions)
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
        case .localLLM:
            return .backend(localBackend)
        case .automatic:
            if let appleBackend, case .available = await appleBackend.availability() {
                return .backend(appleBackend)
            }
            return .backend(localBackend)
        }
    }
}

private final class LocalAvailabilityCache: @unchecked Sendable {
    private let lock = UnfairLock()
    private var endpointKey: String?
    private var availability: AIModelAvailability?
    private var generation: UInt64 = 0

    func currentGeneration() -> UInt64 {
        lock.withLock { generation }
    }

    func get(for endpoint: URL) -> AIModelAvailability? {
        lock.withLock {
            guard endpointKey == endpoint.absoluteString else { return nil }
            return availability
        }
    }

    func set(
        _ availability: AIModelAvailability,
        for endpoint: URL,
        ifGeneration expectedGeneration: UInt64? = nil
    ) {
        lock.withLock {
            if let expectedGeneration, generation != expectedGeneration {
                return
            }
            self.endpointKey = endpoint.absoluteString
            self.availability = availability
        }
    }

    func clear() {
        lock.withLock {
            self.generation &+= 1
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
