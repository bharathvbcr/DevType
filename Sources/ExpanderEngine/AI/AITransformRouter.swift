import Foundation

/// Live routing and pre-egress privacy metadata emitted by `AITransformRouter` for UI badges
/// and preview warnings. Never carries plaintext secrets or PII.
public struct AITransformRouteMetadata: Equatable, Sendable {
    public let locality: AIDataLocality
    public let redactedItemCount: Int
    public let placeholderIntegrityWarning: Bool
    public let didFallbackToOnDevice: Bool

    public init(
        locality: AIDataLocality,
        redactedItemCount: Int = 0,
        placeholderIntegrityWarning: Bool = false,
        didFallbackToOnDevice: Bool = false
    ) {
        self.locality = locality
        self.redactedItemCount = redactedItemCount
        self.placeholderIntegrityWarning = placeholderIntegrityWarning
        self.didFallbackToOnDevice = didFallbackToOnDevice
    }
}

/// Unified macOS 14+ AI transform router that selects between Apple Foundation Models
/// (macOS 26+), `EmbeddedLocalLLMBackend` (in-process GGUF runtime),
/// `LocalHTTPTransformBackend` (Ollama / OpenAI-compatible loopback servers), and
/// optional cloud backends based on `AIPreferences.providerMode`, while enforcing
/// `PreEgressPrivacyGuard` and `AppRuleStore` egress policies.
public actor AITransformRouter: AITransformBackend {
    public static let shared = AITransformRouter()

    public nonisolated let backendID = "devtype.ai.router"

    public nonisolated var dataLocality: AIDataLocality {
        resolvedDataLocality()
    }

    private let appleBackend: (any AITransformBackend)?
    private let embeddedBackend: (any AITransformBackend)?
    private let localBackend: any AITransformBackend
    private let isEnabledProvider: @Sendable () -> Bool
    private let providerModeProvider: @Sendable () -> AIProviderMode
    private let endpointProvider: @Sendable () -> URL
    private let embeddedStorage: LocalModelStorageManager
    private let secretLedger: RecentSecretFingerprintLedger
    private let appRuleStore: AppRuleStore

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
        /// What the probe's waiters saw, folded into the probe's single diagnostics record
        /// when it completes (`completeLocalProbe`), so one probe is counted once.
        var interactiveBudgetMilliseconds: Int?
        var hitInteractiveBudget = false
        var coalesced = false
    }

    /// Default TTL for cached `.unavailable` local availability snapshots before a fresh probe runs.
    public static let defaultUnavailableCacheTTL: TimeInterval = 5.0

    /// Maximum time an interactive UI entry point (hotkey picker, direct hotkey, snippet,
    /// or Home sandbox) waits on a cold local availability probe before falling back while
    /// the coalesced probe finishes asynchronously in the background.
    public static let defaultInteractiveProbeBudget: TimeInterval = 0.4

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
        self.secretLedger = .shared
        self.appRuleStore = .shared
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
        embeddedStorage: LocalModelStorageManager = .shared,
        secretLedger: RecentSecretFingerprintLedger = .shared,
        appRuleStore: AppRuleStore = .shared
    ) {
        self.appleBackend = appleBackend
        self.embeddedBackend = embeddedBackend
        self.localBackend = localBackend
        self.isEnabledProvider = isEnabledProvider
        self.providerModeProvider = providerModeProvider
        self.endpointProvider = endpointProvider
        self.embeddedStorage = embeddedStorage
        self.secretLedger = secretLedger
        self.appRuleStore = appRuleStore
        self.availabilityCache = LocalAvailabilityCache(
            unavailableTTL: unavailableCacheTTL,
            now: nowProvider
        )
    }

    /// Synchronously predicts the effective data locality (`.onDevice` vs `.cloud`) for the
    /// configured provider mode and optional source app / browser domain, respecting
    /// `AppRuleStore` `.localOnly` and `.blockAI` rules.
    public nonisolated func resolvedDataLocality(
        forMode mode: AIProviderMode? = nil,
        appBundleID: String? = nil,
        pageHost: String? = nil
    ) -> AIDataLocality {
        let activeMode = mode ?? providerModeProvider()
        let candidate: AIDataLocality
        switch activeMode {
        case .appleIntelligence:
            candidate = appleBackend?.dataLocality ?? .onDevice
        case .embeddedLocalLLM:
            candidate = embeddedBackend?.dataLocality ?? .onDevice
        case .localLLM:
            candidate = localBackend.dataLocality
        case .automatic:
            if case .available = AITextTransformSupport.appleAvailability, let appleBackend {
                candidate = appleBackend.dataLocality
            } else if let embeddedBackend, embeddedStorage.resolvedInstalledModel() != nil {
                candidate = embeddedBackend.dataLocality
            } else {
                candidate = localBackend.dataLocality
            }
        }
        if candidate == .cloud {
            let policy = appRuleStore.resolvedAIEgressPolicy(for: appBundleID, pageHost: pageHost)
            if policy == .localOnly || policy == .blockAI {
                return .onDevice
            }
        }
        return candidate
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

    /// Availability for an explicit user action (such as Preferences explicit Refresh): always
    /// probes the local server (joining any in-flight probe) with the full readiness timeout, so a
    /// server the user just started is seen at once instead of after the `.unavailable` TTL.
    public func refreshedAvailability() async -> AIModelAvailability {
        await resolveAvailability(honorUnavailableCache: false, interactiveBudget: nil)
    }

    /// Interactive availability check for latency-sensitive UI entry points (hotkey picker,
    /// direct hotkey, snippet trigger, Home sandbox).
    ///
    /// Always starts or joins a live local readiness probe (bypassing any cached `.unavailable`
    /// TTL), but bounds how long the caller waits to `interactiveBudget`. If the local server
    /// responds within the budget, its live result is returned and cached. If the budget expires
    /// first, the coalesced probe keeps running in the background and updates
    /// `LocalAvailabilityCache` on completion, and this returns at once: `.available` when the
    /// last completed probe of this endpoint found the server up (a slow server stays usable),
    /// otherwise `.unavailable(.localServerStillChecking)` — not `.localServerUnreachable`,
    /// because a probe that has not answered yet has not shown the server is down.
    public func refreshedAvailability(
        interactiveBudget: TimeInterval
    ) async -> AIModelAvailability {
        await resolveAvailability(
            honorUnavailableCache: false,
            interactiveBudget: max(0, interactiveBudget)
        )
    }

    private func resolveAvailability(
        honorUnavailableCache: Bool,
        interactiveBudget: TimeInterval? = nil
    ) async -> AIModelAvailability {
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
            return await probeLocalAvailability(
                honorUnavailableCache: honorUnavailableCache,
                interactiveBudget: interactiveBudget
            )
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
            return await probeLocalAvailability(
                honorUnavailableCache: honorUnavailableCache,
                interactiveBudget: interactiveBudget
            )
        }
    }

    /// `retryWhenSuperseded`: a caller waiting on an answer (`availability()`) re-probes the
    /// current endpoint when an invalidation superseded its probe; a background warm-up does not,
    /// so `invalidateLocalAvailabilityCache(warmUp: false)` really leaves the cache cold.
    private func probeLocalAvailability(
        honorUnavailableCache: Bool = true,
        retryWhenSuperseded: Bool = true,
        interactiveBudget: TimeInterval? = nil
    ) async -> AIModelAvailability {
        let waitStartedAt = DispatchTime.now().uptimeNanoseconds
        let budgetMilliseconds = interactiveBudget.map { Int((max(0, $0) * 1_000.0).rounded()) }
        let deadlineNanoseconds: UInt64? = interactiveBudget.map { budget in
            waitStartedAt &+ UInt64(max(0, budget) * 1_000_000_000.0)
        }

        for _ in 0..<3 {
            let endpoint = endpointProvider()
            let endpointKey = endpoint.absoluteString
            let generation = availabilityCache.currentGeneration()

            if honorUnavailableCache,
               let cached = availabilityCache.get(for: endpoint),
               case .unavailable = cached {
                AIDiagnosticsStore.shared.recordAvailabilityProbe(
                    AIDiagnosticsStore.AvailabilityProbe(
                        outcome: "cacheHit",
                        elapsedMilliseconds: Self.elapsedMilliseconds(since: waitStartedAt),
                        hitInteractiveBudget: false,
                        coalesced: false,
                        interactiveBudgetMilliseconds: budgetMilliseconds
                    )
                )
                return cached
            }

            let probeTask: Task<AIModelAvailability, Never>
            let didCoalesce: Bool
            if let existing = inFlightLocalProbe,
               existing.endpointKey == endpointKey,
               existing.generation == generation,
               !existing.task.isCancelled {
                probeTask = existing.task
                didCoalesce = true
                inFlightLocalProbe?.coalesced = true
                if inFlightLocalProbe?.interactiveBudgetMilliseconds == nil {
                    inFlightLocalProbe?.interactiveBudgetMilliseconds = budgetMilliseconds
                }
            } else {
                inFlightLocalProbe?.task.cancel()
                let backend = localBackend
                let created = Task<AIModelAvailability, Never> { [weak self] in
                    let probeStartedAt = DispatchTime.now().uptimeNanoseconds
                    let result = await backend.availability()
                    let elapsedMs = Self.elapsedMilliseconds(since: probeStartedAt)
                    await self?.completeLocalProbe(
                        result: result,
                        endpoint: endpoint,
                        endpointKey: endpointKey,
                        generation: generation,
                        wasCancelled: Task.isCancelled,
                        elapsedMilliseconds: elapsedMs
                    )
                    return result
                }
                inFlightLocalProbe = InFlightLocalProbe(
                    endpointKey: endpointKey,
                    generation: generation,
                    task: created,
                    interactiveBudgetMilliseconds: budgetMilliseconds
                )
                availabilityCache.registerActiveProbe(created, generation: generation)
                probeTask = created
                didCoalesce = false
            }

            let result: AIModelAvailability
            if let deadlineNanoseconds {
                let now = DispatchTime.now().uptimeNanoseconds
                let remainingSeconds = now < deadlineNanoseconds
                    ? Double(deadlineNanoseconds - now) / 1_000_000_000.0
                    : 0.0
                switch await Self.awaitProbe(probeTask, budget: remainingSeconds) {
                case .completed(let resolved):
                    result = resolved
                case .budgetExceeded:
                    let elapsedMs = Self.elapsedMilliseconds(since: waitStartedAt)
                    // Recorded on the probe's own entry when it completes, not as a second entry.
                    if let current = inFlightLocalProbe,
                       current.endpointKey == endpointKey,
                       current.generation == generation {
                        inFlightLocalProbe?.hitInteractiveBudget = true
                    }
                    DevTypeLog.store.debug(
                        "[AI] local availability probe hit interactive budget elapsedMs=\(elapsedMs, privacy: .public) budgetMs=\(budgetMilliseconds ?? 0, privacy: .public) coalesced=\(didCoalesce, privacy: .public)"
                    )
                    return Self.availabilityAfterInteractiveBudget(
                        lastCompleted: availabilityCache.get(for: endpoint)
                    )
                }
            } else {
                result = await probeTask.value
            }

            let superseded = probeTask.isCancelled
                || availabilityCache.currentGeneration() != generation
                || endpointProvider().absoluteString != endpointKey
            if !superseded {
                // completeLocalProbe already recorded this probe, once, with what its waiters saw.
                return result
            }
            if Task.isCancelled || !retryWhenSuperseded {
                return result
            }
        }
        return .unavailable(.localServerUnreachable)
    }

    private func completeLocalProbe(
        result: AIModelAvailability,
        endpoint: URL,
        endpointKey: String,
        generation: UInt64,
        wasCancelled: Bool,
        elapsedMilliseconds: Int
    ) {
        var waiters: InFlightLocalProbe?
        if let current = inFlightLocalProbe,
           current.endpointKey == endpointKey,
           current.generation == generation {
            waiters = current
            inFlightLocalProbe = nil
        }
        availabilityCache.clearActiveProbe(generation: generation)

        let superseded = wasCancelled
            || availabilityCache.currentGeneration() != generation
            || endpointProvider().absoluteString != endpointKey
        if !superseded {
            availabilityCache.set(result, for: endpoint, expectedGeneration: generation)
        }
        let outcome = superseded ? "superseded" : Self.probeOutcomeLabel(for: result)
        AIDiagnosticsStore.shared.recordAvailabilityProbe(
            AIDiagnosticsStore.AvailabilityProbe(
                outcome: outcome,
                elapsedMilliseconds: elapsedMilliseconds,
                hitInteractiveBudget: waiters?.hitInteractiveBudget ?? false,
                coalesced: waiters?.coalesced ?? false,
                interactiveBudgetMilliseconds: waiters?.interactiveBudgetMilliseconds
            )
        )
        DevTypeLog.store.debug(
            "[AI] local availability probe completed outcome=\(outcome, privacy: .public) elapsedMs=\(elapsedMilliseconds, privacy: .public)"
        )
    }

    /// What an interactive caller gets when its budget runs out before the probe answers.
    /// The last completed probe's `.available` is kept (the server was up and is only slow);
    /// anything else is "still checking", never "unreachable", since nothing has failed yet.
    static func availabilityAfterInteractiveBudget(
        lastCompleted: AIModelAvailability?
    ) -> AIModelAvailability {
        if case .available? = lastCompleted {
            return .available
        }
        return .unavailable(.localServerStillChecking)
    }

    private static func probeOutcomeLabel(for availability: AIModelAvailability) -> String {
        switch availability {
        case .available:
            return "available"
        case .unavailable(.localEndpointInvalid):
            return "invalidEndpoint"
        case .unavailable:
            return "unavailable"
        }
    }

    private static func elapsedMilliseconds(
        since startedAtNanoseconds: UInt64,
        now: UInt64 = DispatchTime.now().uptimeNanoseconds
    ) -> Int {
        guard now >= startedAtNanoseconds else { return 0 }
        return Int((now - startedAtNanoseconds) / 1_000_000)
    }

    private static func awaitProbe(
        _ probeTask: Task<AIModelAvailability, Never>,
        budget: TimeInterval
    ) async -> ProbeRaceOutcome {
        guard budget > 0 else {
            return .budgetExceeded
        }
        let budgetNanoseconds = UInt64(budget * 1_000_000_000.0)
        let gate = ProbeRaceGate()

        let observerTask = Task {
            let value = await probeTask.value
            gate.resolve(.completed(value))
        }
        let timerTask = Task {
            do {
                try await Task.sleep(nanoseconds: budgetNanoseconds)
                gate.resolve(.budgetExceeded)
            } catch {
                // Timer cancelled once the probe resolved or caller cancelled.
            }
        }

        let outcome = await withTaskCancellationHandler {
            await gate.wait()
        } onCancel: {
            timerTask.cancel()
            observerTask.cancel()
            gate.resolve(.budgetExceeded)
        }

        timerTask.cancel()
        // Intentionally do not cancel `probeTask`: it continues in the background so
        // `completeLocalProbe` updates `LocalAvailabilityCache` once the server answers.
        return outcome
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

    public nonisolated func transform(
        kind: AITransformKind,
        input: String,
        customInstructions: String? = nil,
        sourceAppBundleID: String?,
        sourcePageHost: String? = nil,
        after previous: AITransformDiscardHandle? = nil,
        completionQueue: DispatchQueue = .main,
        completion: @escaping @Sendable (Result<String, AITransformError>) -> Void
    ) -> AITransformDiscardHandle {
        transformStreaming(
            kind: kind,
            input: input,
            customInstructions: customInstructions,
            sourceAppBundleID: sourceAppBundleID,
            sourcePageHost: sourcePageHost,
            after: previous,
            onMetadata: nil,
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
            sourceAppBundleID: nil,
            sourcePageHost: nil,
            after: previous,
            onMetadata: nil,
            onPartial: onPartial,
            completionQueue: completionQueue,
            completion: completion
        )
    }

    public nonisolated func transformStreaming(
        kind: AITransformKind,
        input: String,
        customInstructions: String? = nil,
        sourceAppBundleID: String?,
        sourcePageHost: String? = nil,
        after previous: AITransformDiscardHandle? = nil,
        onMetadata: (@Sendable (AITransformRouteMetadata) -> Void)? = nil,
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

            let egressPolicy = self.appRuleStore.resolvedAIEgressPolicy(
                for: sourceAppBundleID,
                pageHost: sourcePageHost
            )
            if egressPolicy == .blockAI {
                DevTypeLog.store.info("[AI] pre-egress blocked reason=appPolicyBlocked")
                once.complete(.failure(.egressBlocked(.appPolicyBlocked)))
                return
            }

            if let local = AILocalTransform.run(kind: kind, input: input) {
                if let onMetadata {
                    let metadata = AITransformRouteMetadata(locality: .onDevice)
                    partialQueue.async { onMetadata(metadata) }
                }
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

            var backend: any AITransformBackend
            switch resolution {
            case .backend(let selected):
                backend = selected
            case .unavailable(let reason):
                once.complete(.failure(.unavailable(reason)))
                return
            }

            var redactionContext: PreEgressPrivacyGuard.RedactionContext?
            var didFallbackToOnDevice = false

            // Enforce per-app cloud blocklists and PreEgressPrivacyGuard strictly on `.cloud` backends.
            // On-device backends bypass scrubbing completely so local latency is unchanged.
            if backend.dataLocality == .cloud {
                if egressPolicy == .localOnly {
                    if let fallback = await self.resolveOnDeviceFallbackBackend() {
                        backend = fallback
                        didFallbackToOnDevice = true
                        DevTypeLog.store.info("[AI] cloud egress restricted by app policy; fell back to on-device")
                    } else {
                        DevTypeLog.store.info("[AI] pre-egress blocked reason=appPolicyLocalOnly")
                        once.complete(.failure(.egressBlocked(.appPolicyLocalOnly)))
                        return
                    }
                } else {
                    switch PreEgressPrivacyGuard.evaluate(
                        input: input,
                        customInstructions: customInstructions,
                        ledger: self.secretLedger
                    ) {
                    case .blocked(let reason):
                        if let fallback = await self.resolveOnDeviceFallbackBackend() {
                            backend = fallback
                            didFallbackToOnDevice = true
                            DevTypeLog.store.info(
                                "[AI] pre-egress blocked cloud dispatch reason=\(reason.rawValue, privacy: .public); fell back to on-device"
                            )
                        } else {
                            DevTypeLog.store.info(
                                "[AI] pre-egress blocked reason=\(reason.rawValue, privacy: .public)"
                            )
                            once.complete(.failure(.egressBlocked(reason)))
                            return
                        }
                    case .allowed(let context):
                        redactionContext = context
                        if context.redactedCount > 0 {
                            DevTypeLog.store.info(
                                "[AI] pre-egress redacted items=\(context.redactedCount, privacy: .public)"
                            )
                        }
                    }
                }
            }

            let initialMetadata = AITransformRouteMetadata(
                locality: backend.dataLocality,
                redactedItemCount: redactionContext?.redactedCount ?? 0,
                placeholderIntegrityWarning: false,
                didFallbackToOnDevice: didFallbackToOnDevice
            )
            if let onMetadata {
                partialQueue.async { onMetadata(initialMetadata) }
            }

            let dispatchInput = redactionContext?.redactedText ?? input
            let dispatchInstructions = redactionContext?.redactedCustomInstructions ?? customInstructions
            let activeRedaction = redactionContext
            let wrappedOnPartial: (@Sendable (String?) -> Void)?
            if let onPartial, let activeRedaction, activeRedaction.redactedCount > 0 {
                wrappedOnPartial = { partial in
                    let restored = partial.map { activeRedaction.restore($0, isFinal: false).text }
                    onPartial(restored)
                }
            } else {
                wrappedOnPartial = onPartial
            }

            let requestEndpoint = self.endpointProvider()
            let requestGeneration = self.availabilityCache.currentGeneration()
            let childBox = ChildHandleBox()
            let rawResult: Result<String, AITransformError> = await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    let child = backend.transformStreaming(
                        kind: kind,
                        input: dispatchInput,
                        customInstructions: dispatchInstructions,
                        after: nil,
                        onPartial: wrappedOnPartial,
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

            let finalResult: Result<String, AITransformError>
            if case .success(let text) = rawResult,
               let activeRedaction,
               activeRedaction.redactedCount > 0 {
                let restored = activeRedaction.restore(text, isFinal: true)
                if restored.placeholderIntegrityWarning {
                    DevTypeLog.store.warning("[AI] pre-egress placeholder integrity warning detected")
                    if let onMetadata {
                        let warningMetadata = AITransformRouteMetadata(
                            locality: backend.dataLocality,
                            redactedItemCount: activeRedaction.redactedCount,
                            placeholderIntegrityWarning: true,
                            didFallbackToOnDevice: didFallbackToOnDevice
                        )
                        partialQueue.async { onMetadata(warningMetadata) }
                    }
                }
                finalResult = .success(restored.text)
            } else {
                finalResult = rawResult
            }

            if case .success = finalResult,
               backend.backendID == self.localBackend.backendID,
               self.endpointProvider().absoluteString == requestEndpoint.absoluteString {
                self.availabilityCache.set(
                    .available,
                    for: requestEndpoint,
                    expectedGeneration: requestGeneration
                )
            }
            once.complete(finalResult)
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

    /// Finds an available `.onDevice` backend when cloud egress is blocked by a secret or
    /// per-app `.localOnly` policy.
    private func resolveOnDeviceFallbackBackend() async -> (any AITransformBackend)? {
        if let appleBackend,
           appleBackend.dataLocality == .onDevice,
           case .available = await appleBackend.availability() {
            return appleBackend
        }
        if let embeddedBackend,
           embeddedBackend.dataLocality == .onDevice,
           case .available = await embeddedBackend.availability() {
            return embeddedBackend
        }
        if localBackend.dataLocality == .onDevice,
           case .available = await localBackend.availability() {
            return localBackend
        }
        return nil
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

private enum ProbeRaceOutcome: Sendable {
    case completed(AIModelAvailability)
    case budgetExceeded
}

private final class ProbeRaceGate: @unchecked Sendable {
    private let lock = UnfairLock()
    private var continuation: CheckedContinuation<ProbeRaceOutcome, Never>?
    private var pendingOutcome: ProbeRaceOutcome?
    private var completed = false

    func wait() async -> ProbeRaceOutcome {
        await withCheckedContinuation { continuation in
            let immediate: ProbeRaceOutcome? = lock.withLock {
                if let pending = pendingOutcome {
                    completed = true
                    pendingOutcome = nil
                    return pending
                }
                self.continuation = continuation
                return nil
            }
            if let immediate {
                continuation.resume(returning: immediate)
            }
        }
    }

    func resolve(_ outcome: ProbeRaceOutcome) {
        let cont: CheckedContinuation<ProbeRaceOutcome, Never>? = lock.withLock {
            guard !completed else { return nil }
            completed = true
            if let continuation {
                self.continuation = nil
                return continuation
            }
            pendingOutcome = outcome
            return nil
        }
        cont?.resume(returning: outcome)
    }
}
