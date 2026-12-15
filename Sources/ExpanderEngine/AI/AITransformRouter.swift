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
    private let isEnabledProvider: @Sendable () -> Bool
    private let providerModeProvider: @Sendable () -> AIProviderMode
    private let endpointProvider: @Sendable () -> URL
    private let embeddedStorage: LocalModelStorageManager

    /// Thread-safe cache of the most recent local endpoint availability probe so synchronous
    /// callers (`AITextTransformSupport.availability`) can observe live local readiness without
    /// blocking the main thread.
    private let availabilityCache: LocalAvailabilityCache

    /// Coalesces concurrent local availability probes for the same endpoint and cache generation.
    private var inFlightLocalProbe: InFlightLocalProbe?

    private struct InFlightLocalProbe {
        let endpointKey: String
        let generation: UInt64
        let task: Task<AIModelAvailability, Never>
    }

    /// Default TTL for cached `.unavailable` local availability snapshots before a fresh probe runs.
    public static let defaultUnavailableCacheTTL: TimeInterval = 5.0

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
        self.isEnabledProvider = { AIPreferences.isEnabled }
        self.providerModeProvider = { AIPreferences.providerMode }
        self.endpointProvider = { VoicePreferences.localLLMEndpoint }
        self.embeddedStorage = .shared
        self.availabilityCache = LocalAvailabilityCache(
            unavailableTTL: Self.defaultUnavailableCacheTTL,
            now: Date.init
        )
    }

    /// Injectable initializer for deterministic unit tests (routing, fallback, cancellation, warm-up, TTL).
    public init(
        appleBackend: (any AITransformBackend)?,
        embeddedBackend: (any AITransformBackend)? = nil,
        localBackend: any AITransformBackend = LocalHTTPTransformBackend.shared,
        providerModeProvider: @escaping @Sendable () -> AIProviderMode,
        endpointProvider: @escaping @Sendable () -> URL = { VoicePreferences.localLLMEndpoint },
        isEnabledProvider: @escaping @Sendable () -> Bool = { AIPreferences.isEnabled },
        unavailableCacheTTL: TimeInterval = AITransformRouter.defaultUnavailableCacheTTL,
        nowProvider: @escaping @Sendable () -> Date = Date.init,
        embeddedStorage: LocalModelStorageManager = .shared
    ) {
        self.appleBackend = appleBackend
        self.embeddedBackend = embeddedBackend
        self.localBackend = localBackend
        self.isEnabledProvider = isEnabledProvider
        self.providerModeProvider = providerModeProvider
        self.endpointProvider = endpointProvider
        self.embeddedStorage = embeddedStorage
        self.availabilityCache = LocalAvailabilityCache(
            unavailableTTL: unavailableCacheTTL,
            now: nowProvider
        )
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

    /// Clears cached local endpoint availability (e.g. after Preferences changes the endpoint)
    /// and cancels/supersedes any in-flight probe for the previous endpoint.
    ///
    /// Pass `warmUp: true` to immediately kick off a fresh background warm-up probe for the
    /// updated configuration.
    public nonisolated func invalidateLocalAvailabilityCache(warmUp: Bool = false) {
        availabilityCache.clear()
        if warmUp {
            warmUpLocalAvailabilityInBackground()
        }
    }

    /// Schedules a non-blocking background availability probe for the configured local LLM
    /// endpoint when AI is enabled and the provider mode can use a local server.
    ///
    /// Safe to call from `applicationDidFinishLaunching` or Preferences change handlers:
    /// runs off the main thread at `.utility` priority and never surfaces alerts if offline.
    public nonisolated func warmUpLocalAvailabilityInBackground() {
        let mode = providerModeProvider()
        guard isEnabledProvider(), mode != .appleIntelligence, mode != .embeddedLocalLLM else {
            return
        }
        Task.detached(priority: .utility) {
            await self.warmUpLocalAvailability()
        }
    }

    /// Probes `localBackend.availability()` to warm `LocalAvailabilityCache` when AI is enabled
    /// and the active provider mode is `.localLLM` or `.automatic` (with Apple Foundation Models
    /// and embedded local LLM unavailable). Skips probing when AI is disabled or
    /// `.appleIntelligence` / `.embeddedLocalLLM` is selected.
    public func warmUpLocalAvailability() async {
        guard isEnabledProvider() else { return }
        switch providerModeProvider() {
        case .appleIntelligence, .embeddedLocalLLM:
            return
        case .localLLM:
            _ = await probeLocalAvailability(retryWhenSuperseded: false)
        case .automatic:
            if let appleBackend, case .available = await appleBackend.availability() {
                return
            }
            if let embeddedBackend, case .available = await embeddedBackend.availability() {
                return
            }
            _ = await probeLocalAvailability(retryWhenSuperseded: false)
        }
    }

    /// Availability that honours a recent `.unavailable` local result for
    /// `defaultUnavailableCacheTTL`, so repeated passive checks do not re-probe an offline server.
    public func availability() async -> AIModelAvailability {
        await resolveAvailability(honorUnavailableCache: true)
    }

    /// Availability for an explicit user action (a hotkey, a saved AI snippet, a picker, the
    /// Preferences refresh): always probes the local server (joining any in-flight probe), so a
    /// server the user just started is seen at once instead of after the `.unavailable` TTL.
    public func refreshedAvailability() async -> AIModelAvailability {
        await resolveAvailability(honorUnavailableCache: false)
    }

    private func resolveAvailability(honorUnavailableCache: Bool) async -> AIModelAvailability {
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
            return await probeLocalAvailability(honorUnavailableCache: honorUnavailableCache)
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
            return await probeLocalAvailability(honorUnavailableCache: honorUnavailableCache)
        }
    }

    /// `retryWhenSuperseded`: a caller waiting on an answer (`availability()`) re-probes the
    /// current endpoint when an invalidation superseded its probe; a background warm-up does not,
    /// so `invalidateLocalAvailabilityCache(warmUp: false)` really leaves the cache cold.
    private func probeLocalAvailability(
        honorUnavailableCache: Bool = true,
        retryWhenSuperseded: Bool = true
    ) async -> AIModelAvailability {
        for _ in 0..<3 {
            let endpoint = endpointProvider()
            let endpointKey = endpoint.absoluteString
            let generation = availabilityCache.currentGeneration()

            if honorUnavailableCache,
               let cached = availabilityCache.get(for: endpoint),
               case .unavailable = cached {
                return cached
            }

            let probeTask: Task<AIModelAvailability, Never>
            if let existing = inFlightLocalProbe,
               existing.endpointKey == endpointKey,
               existing.generation == generation,
               !existing.task.isCancelled {
                probeTask = existing.task
            } else {
                inFlightLocalProbe?.task.cancel()
                let backend = localBackend
                let created = Task<AIModelAvailability, Never> {
                    await backend.availability()
                }
                inFlightLocalProbe = InFlightLocalProbe(
                    endpointKey: endpointKey,
                    generation: generation,
                    task: created
                )
                availabilityCache.registerActiveProbe(created, generation: generation)
                probeTask = created
            }

            let result = await probeTask.value

            if let current = inFlightLocalProbe,
               current.endpointKey == endpointKey,
               current.generation == generation {
                inFlightLocalProbe = nil
            }
            availabilityCache.clearActiveProbe(generation: generation)

            let superseded = probeTask.isCancelled
                || availabilityCache.currentGeneration() != generation
                || endpointProvider().absoluteString != endpointKey
            if !superseded {
                availabilityCache.set(result, for: endpoint, expectedGeneration: generation)
                return result
            }
            if Task.isCancelled || !retryWhenSuperseded {
                return result
            }
        }
        return .unavailable(.localServerUnreachable)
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

            let requestEndpoint = self.endpointProvider()
            let requestGeneration = self.availabilityCache.currentGeneration()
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
            if case .success = result,
               backend.backendID == self.localBackend.backendID,
               self.endpointProvider().absoluteString == requestEndpoint.absoluteString {
                self.availabilityCache.set(
                    .available,
                    for: requestEndpoint,
                    expectedGeneration: requestGeneration
                )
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
    private let unavailableTTL: TimeInterval
    private let now: @Sendable () -> Date
    private var generation: UInt64 = 0
    private var endpointKey: String?
    private var availability: AIModelAvailability?
    private var recordedAt: Date?
    private var activeProbeTask: Task<AIModelAvailability, Never>?
    private var activeProbeGeneration: UInt64 = 0

    init(
        unavailableTTL: TimeInterval,
        now: @escaping @Sendable () -> Date
    ) {
        self.unavailableTTL = unavailableTTL
        self.now = now
    }

    func currentGeneration() -> UInt64 {
        lock.withLock { generation }
    }

    func get(for endpoint: URL) -> AIModelAvailability? {
        let currentTime = now()
        return lock.withLock {
            guard endpointKey == endpoint.absoluteString,
                  let availability,
                  let recordedAt else {
                return nil
            }
            if case .unavailable = availability,
               currentTime.timeIntervalSince(recordedAt) >= unavailableTTL {
                return nil
            }
            return availability
        }
    }

    func set(
        _ availability: AIModelAvailability,
        for endpoint: URL,
        expectedGeneration: UInt64? = nil
    ) {
        let currentTime = now()
        lock.withLock {
            if let expectedGeneration, expectedGeneration != generation {
                return
            }
            self.endpointKey = endpoint.absoluteString
            self.availability = availability
            self.recordedAt = currentTime
        }
    }

    func registerActiveProbe(_ task: Task<AIModelAvailability, Never>, generation expectedGeneration: UInt64) {
        let shouldCancelImmediately: Bool = lock.withLock {
            guard expectedGeneration == generation else {
                return true
            }
            activeProbeTask = task
            activeProbeGeneration = expectedGeneration
            return false
        }
        if shouldCancelImmediately {
            task.cancel()
        }
    }

    func clearActiveProbe(generation expectedGeneration: UInt64) {
        lock.withLock {
            if activeProbeGeneration == expectedGeneration {
                activeProbeTask = nil
            }
        }
    }

    func clear() {
        let staleTask: Task<AIModelAvailability, Never>? = lock.withLock {
            generation &+= 1
            endpointKey = nil
            availability = nil
            recordedAt = nil
            let previous = activeProbeTask
            activeProbeTask = nil
            return previous
        }
        staleTask?.cancel()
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
