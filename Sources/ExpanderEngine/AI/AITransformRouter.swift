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
    public nonisolated var executionLocality: AITransformBackendLocality { .verifiedLocal }

    public nonisolated var dataLocality: AIDataLocality {
        resolvedDataLocality()
    }

    private let appleBackend: (any AITransformBackend)?
    private let embeddedBackend: (any AITransformBackend)?
    private let localBackend: any AITransformBackend
    private let cloudBackend: any AITransformBackend
    private let cloudAvailabilityProvider: @Sendable () -> AIModelAvailability
    private let isEnabledProvider: @Sendable () -> Bool
    private let providerModeProvider: @Sendable () -> AIProviderMode
    private let endpointProvider: @Sendable () -> URL
    private let embeddedStorage: LocalModelStorageManager
    private let embeddedLibraryAvailableProvider: @Sendable () -> Bool
    private let nowProvider: @Sendable () -> Date
    private let prewarmCooldown: TimeInterval
    private let speculativePreemptionTimeout: TimeInterval
    private let fallbackCooldownTTL: TimeInterval
    private let diagnosticsStore: AIDiagnosticsStore
    private let laneCoordinator = TransformLaneCoordinator()
    private let styleMemoryStore: WritingStyleMemoryStore
    private let frontmostBundleIDProvider: @Sendable () -> String?
    private let secretLedger: RecentSecretFingerprintLedger
    let appRuleStore: AppRuleStore

    /// Thread-safe cache of the most recent local endpoint availability probe so synchronous
    /// callers (`AITextTransformSupport.availability`) can observe live local readiness without
    /// blocking the main thread.
    private let availabilityCache: LocalAvailabilityCache

    /// Coalesces concurrent local availability probes for the same endpoint and cache generation.
    private var inFlightLocalProbe: InFlightLocalProbe?

    /// Single-flight handle for the active proactive completion request, superseded on every new request.
    var activeProactiveCompletionHandle: AITransformDiscardHandle?

    /// Bounded cooldown deadlines per backend ID after transient deferral or rate limiting.
    private var backendCooldownUntil: [String: Date] = [:]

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

    /// Default cooldown window after `.deferredBySystem` or `.rateLimited` before re-probing
    /// a deferred backend in `.automatic` mode.
    public static let defaultFallbackCooldownTTL: TimeInterval = 30.0

    /// Names the page a browser is showing, so the built-in banking and medical site rule applies
    /// to every request without each caller having to pass the page along.
    private nonisolated let pageHostResolver: AISourcePageHostResolver
    /// Finds the page and window a request comes from when a site or window rule sets an AI policy.
    private nonisolated let sourceContextReader: AppSourceContextReader

    /// Maximum time an interactive UI entry point (hotkey picker, direct hotkey, snippet,
    /// or Home sandbox) waits on a cold local availability probe before falling back while
    /// the coalesced probe finishes asynchronously in the background.
    public static let defaultInteractiveProbeBudget: TimeInterval = 0.4

    /// Minimum spacing between proactive `prewarm(promptPrefix:)` invocations so rapid keystrokes
    /// do not rebuild `warmSession` repeatedly.
    public static let defaultPrewarmCooldown: TimeInterval = 1.0

    /// Upper bound on waiting for a discarded `.speculative` transform's `settled()` checkpoint
    /// during preemption so a slow cancellation cannot stall an `.explicit` rewrite indefinitely.
    public static let defaultSpeculativePreemptionTimeout: TimeInterval = 0.75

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
        let embedded = EmbeddedLocalLLMBackend()
        self.embeddedBackend = embedded
        self.localBackend = LocalHTTPTransformBackend.shared
        self.cloudBackend = CloudHTTPTransformBackend.shared
        self.cloudAvailabilityProvider = { CloudHTTPTransformBackend.shared.synchronousAvailability() }
        self.isEnabledProvider = { AIPreferences.isEnabled }
        self.providerModeProvider = { AIPreferences.providerMode }
        self.endpointProvider = { VoicePreferences.localLLMEndpoint }
        self.embeddedStorage = .shared
        self.embeddedLibraryAvailableProvider = { embedded.isRuntimeLibraryAvailable }
        self.nowProvider = Date.init
        self.prewarmCooldown = Self.defaultPrewarmCooldown
        self.speculativePreemptionTimeout = Self.defaultSpeculativePreemptionTimeout
        self.fallbackCooldownTTL = Self.defaultFallbackCooldownTTL
        self.diagnosticsStore = .shared
        self.styleMemoryStore = .shared
        self.frontmostBundleIDProvider = { nil }
        self.secretLedger = .shared
        self.appRuleStore = .shared
        self.pageHostResolver = .browser
        self.sourceContextReader = .system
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
        cloudBackend: any AITransformBackend = CloudHTTPTransformBackend.shared,
        cloudAvailabilityProvider: @escaping @Sendable () -> AIModelAvailability = {
            CloudHTTPTransformBackend.shared.synchronousAvailability()
        },
        providerModeProvider: @escaping @Sendable () -> AIProviderMode,
        endpointProvider: @escaping @Sendable () -> URL = { VoicePreferences.localLLMEndpoint },
        isEnabledProvider: @escaping @Sendable () -> Bool = { AIPreferences.isEnabled },
        unavailableCacheTTL: TimeInterval = AITransformRouter.defaultUnavailableCacheTTL,
        fallbackCooldownTTL: TimeInterval = AITransformRouter.defaultFallbackCooldownTTL,
        nowProvider: @escaping @Sendable () -> Date = Date.init,
        embeddedStorage: LocalModelStorageManager = .shared,
        prewarmCooldown: TimeInterval = AITransformRouter.defaultPrewarmCooldown,
        speculativePreemptionTimeout: TimeInterval = AITransformRouter.defaultSpeculativePreemptionTimeout,
        diagnosticsStore: AIDiagnosticsStore = .shared,
        embeddedLibraryAvailableProvider: (@Sendable () -> Bool)? = nil,
        styleMemoryStore: WritingStyleMemoryStore = .shared,
        frontmostBundleIDProvider: @escaping @Sendable () -> String? = { nil },
        secretLedger: RecentSecretFingerprintLedger = .shared,
        appRuleStore: AppRuleStore = .shared,
        pageHostResolver: AISourcePageHostResolver = .none,
        sourceContextReader: AppSourceContextReader = .none
    ) {
        self.appleBackend = appleBackend
        self.embeddedBackend = embeddedBackend
        self.localBackend = localBackend
        self.cloudBackend = cloudBackend
        self.cloudAvailabilityProvider = cloudAvailabilityProvider
        self.isEnabledProvider = isEnabledProvider
        self.providerModeProvider = providerModeProvider
        self.endpointProvider = endpointProvider
        self.embeddedStorage = embeddedStorage
        if let embeddedLibraryAvailableProvider {
            self.embeddedLibraryAvailableProvider = embeddedLibraryAvailableProvider
        } else if let embedded = embeddedBackend as? EmbeddedLocalLLMBackend {
            self.embeddedLibraryAvailableProvider = { embedded.isRuntimeLibraryAvailable }
        } else {
            self.embeddedLibraryAvailableProvider = { embeddedBackend != nil }
        }
        self.nowProvider = nowProvider
        self.prewarmCooldown = max(0, prewarmCooldown)
        self.speculativePreemptionTimeout = max(0, speculativePreemptionTimeout)
        self.fallbackCooldownTTL = max(0, fallbackCooldownTTL)
        self.diagnosticsStore = diagnosticsStore
        self.styleMemoryStore = styleMemoryStore
        self.frontmostBundleIDProvider = frontmostBundleIDProvider
        self.secretLedger = secretLedger
        self.appRuleStore = appRuleStore
        self.pageHostResolver = pageHostResolver
        self.sourceContextReader = sourceContextReader
        self.availabilityCache = LocalAvailabilityCache(
            unavailableTTL: unavailableCacheTTL,
            now: nowProvider
        )
    }

    /// Fail-closed local-only provenance gate: personal writing-style memory attaches ONLY to
    /// verified local backends (Apple Foundation Models, embedded local LLM, and loopback
    /// `LocalHTTPTransformBackend`) and is stripped completely for any external/cloud backend
    /// or non-loopback endpoint.
    public static func sanitizedStyleContext(
        for backend: any AITransformBackend,
        endpoint: URL?,
        styleContext: String?
    ) -> String? {
        guard backend.executionLocality == .verifiedLocal else {
            return nil
        }
        if backend.backendID == "local.http" || backend is LocalHTTPTransformBackend {
            guard let endpoint,
                  (try? LocalLLMEndpointRoute.resolve(endpoint)) != nil else {
                return nil
            }
        }
        return AITransformPipeline.boundedStyleInstructions(styleContext)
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
        case .cloudProvider:
            candidate = cloudBackend.dataLocality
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
            // With no app named, the caller asks about the setting itself, not about a window.
            let source = appBundleID != nil && appRuleStore.hasAIEgressContextRules(for: appBundleID)
                ? sourceContextReader.cached(appBundleID)
                : AppSourceContext(windowTitle: "")
            let policy = appRuleStore.resolvedAIEgressPolicy(
                for: appBundleID,
                pageHost: pageHost ?? pageHostResolver.cached(appBundleID),
                windowTitle: source.windowTitle,
                browserURL: source.browserURL
            )
            if policy == .localOnly || policy == .blockAI {
                return .onDevice
            }
        }
        return candidate
    }

    /// AI policy for text coming from `bundleID` right now. When a site or window rule sets one, the
    /// page and title are looked up first; if they cannot be found the strictest rule that could
    /// apply wins.
    nonisolated func liveEgressPolicy(for bundleID: String?, pageHost: String? = nil) async -> AIEgressPolicy {
        var source = AppSourceContext.unknown
        if appRuleStore.hasAIEgressContextRules(for: bundleID) {
            source = await sourceContextReader.liveContext(for: bundleID)
        }
        return appRuleStore.resolvedAIEgressPolicy(
            for: bundleID,
            pageHost: pageHost,
            windowTitle: source.windowTitle,
            browserURL: source.browserURL
        )
    }

    /// Unloads resident embedded model weights immediately (e.g. after deleting a model).
    public func unloadEmbeddedWeights() async {
        if let embedded = embeddedBackend as? EmbeddedLocalLLMBackend {
            await embedded.unloadWeights()
        }
    }

    private nonisolated func isEmbeddedSynchronouslyAvailable() -> Bool {
        embeddedBackend != nil
            && embeddedLibraryAvailableProvider()
            && embeddedStorage.resolvedInstalledModel() != nil
    }

    /// Synchronous availability snapshot for non-async callers.
    public nonisolated func synchronousAvailability() -> AIModelAvailability {
        switch providerModeProvider() {
        case .appleIntelligence:
            return AITextTransformSupport.appleAvailability
        case .embeddedLocalLLM:
            return isEmbeddedSynchronouslyAvailable()
                ? .available
                : .unavailable(.modelNotReady)
        case .localLLM:
            let endpoint = endpointProvider()
            guard (try? LocalLLMEndpointRoute.resolve(endpoint)) != nil else {
                return .unavailable(.localEndpointInvalid)
            }
            return availabilityCache.get(for: endpoint) ?? .unavailable(.localServerUnreachable)
        case .cloudProvider:
            return cloudAvailabilityProvider()
        case .automatic:
            let apple = AITextTransformSupport.appleAvailability
            if case .available = apple {
                return .available
            }
            if isEmbeddedSynchronouslyAvailable() {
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
        guard isEnabledProvider(),
              mode != .appleIntelligence,
              mode != .embeddedLocalLLM,
              mode != .cloudProvider else {
            return
        }
        Task.detached(priority: .utility) {
            await self.warmUpLocalAvailability()
        }
    }

    /// Probes `localBackend.availability()` to warm `LocalAvailabilityCache` when AI is enabled
    /// and the active provider mode is `.localLLM` or `.automatic` (with Apple Foundation Models
    /// and embedded local LLM unavailable). Skips probing when AI is disabled or
    /// `.appleIntelligence` / `.embeddedLocalLLM` / `.cloudProvider` is selected.
    public func warmUpLocalAvailability() async {
        guard isEnabledProvider() else { return }
        switch providerModeProvider() {
        case .appleIntelligence, .embeddedLocalLLM, .cloudProvider:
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

    /// Whether a request made with `requiresOnDevice` can run: the configured provider when it is
    /// on this Mac, or the on-device backend that would stand in for a cloud provider.
    public func onDeviceAvailability() async -> AIModelAvailability {
        guard providerModeProvider() == .cloudProvider else {
            return await availability()
        }
        return await resolveOnDeviceFallbackBackend() == nil ? .unavailable(.modelNotReady) : .available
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
        case .cloudProvider:
            return await cloudBackend.availability()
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

    /// Schedules a rate-limited proactive prewarm asynchronously on a `.utility` task when AI is
    /// enabled and no `.explicit` transform is active. Safe to invoke from off-main hot paths
    /// without blocking or performing synchronous actor hops.
    public nonisolated func scheduleProactivePrewarm(
        kind: AITransformKind = .proofread,
        customInstructions: String? = nil,
        trigger: String = "typingStart"
    ) {
        guard isEnabledProvider() else { return }
        guard !laneCoordinator.hasActiveExplicit else { return }
        guard laneCoordinator.canPrewarm(now: nowProvider(), cooldown: prewarmCooldown) else {
            return
        }
        Task.detached(priority: .utility) {
            await self.prewarm(
                kind: kind,
                customInstructions: customInstructions,
                trigger: trigger
            )
        }
    }

    /// Cancels any active `.speculative` transform (for example on a new keystroke) and advances
    /// the speculative revision token so queued/stale speculative work will not enter a backend.
    ///
    /// Returns the discarded handle (if any) so callers or benchmarks can await `settled()`.
    @discardableResult
    public nonisolated func cancelSpeculativeTransforms(
        reason: String = "keystroke"
    ) -> AITransformDiscardHandle? {
        guard let previous = laneCoordinator.cancelActiveSpeculative() else {
            return nil
        }
        let cancelStartNs = DispatchTime.now().uptimeNanoseconds
        previous.discard()
        let timeout = speculativePreemptionTimeout
        let diagnostics = diagnosticsStore
        Task.detached(priority: .utility) {
            let settled = await Self.awaitSettledBounded(previous, timeout: timeout)
            diagnostics.recordSpeculativePreemption(
                AIDiagnosticsStore.PreemptionEvent(
                    reason: reason,
                    cancellationLatencyMilliseconds: Self.elapsedMilliseconds(since: cancelStartNs),
                    timedOut: !settled
                )
            )
        }
        return previous
    }

    public func prewarm(
        kind: AITransformKind = .proofread,
        customInstructions: String? = nil
    ) async {
        await prewarm(kind: kind, customInstructions: customInstructions, intentContext: nil, trigger: "router")
    }

    public func prewarm(
        kind: AITransformKind = .proofread,
        customInstructions: String? = nil,
        intentContext: AppIntentContext? = nil,
        trigger: String = "router"
    ) async {
        guard isEnabledProvider() else {
            diagnosticsStore.recordPrewarmEvent(
                AIDiagnosticsStore.PrewarmEvent(
                    trigger: trigger,
                    didPrewarm: false,
                    skipReason: "disabled"
                )
            )
            return
        }
        guard !laneCoordinator.hasActiveExplicit else {
            diagnosticsStore.recordPrewarmEvent(
                AIDiagnosticsStore.PrewarmEvent(
                    trigger: trigger,
                    didPrewarm: false,
                    skipReason: "explicitInFlight"
                )
            )
            return
        }
        guard laneCoordinator.tryClaimPrewarmSlot(now: nowProvider(), cooldown: prewarmCooldown) else {
            diagnosticsStore.recordPrewarmEvent(
                AIDiagnosticsStore.PrewarmEvent(
                    trigger: trigger,
                    didPrewarm: false,
                    skipReason: "cooldown"
                )
            )
            return
        }

        switch providerModeProvider() {
        case .appleIntelligence:
            if let appleBackend, case .available = await appleBackend.availability() {
                await appleBackend.prewarm(kind: kind, customInstructions: customInstructions, intentContext: intentContext)
                diagnosticsStore.recordPrewarmEvent(
                    AIDiagnosticsStore.PrewarmEvent(trigger: trigger, didPrewarm: true)
                )
                return
            }
        case .embeddedLocalLLM:
            if let embeddedBackend, case .available = await embeddedBackend.availability() {
                await embeddedBackend.prewarm(kind: kind, customInstructions: customInstructions, intentContext: intentContext)
                diagnosticsStore.recordPrewarmEvent(
                    AIDiagnosticsStore.PrewarmEvent(trigger: trigger, didPrewarm: true)
                )
                return
            }
        case .localLLM:
            break
        case .cloudProvider:
            return
        case .automatic:
            if let appleBackend, case .available = await appleBackend.availability() {
                await appleBackend.prewarm(kind: kind, customInstructions: customInstructions, intentContext: intentContext)
                diagnosticsStore.recordPrewarmEvent(
                    AIDiagnosticsStore.PrewarmEvent(trigger: trigger, didPrewarm: true)
                )
                return
            }
            if let embeddedBackend, case .available = await embeddedBackend.availability() {
                await embeddedBackend.prewarm(kind: kind, customInstructions: customInstructions, intentContext: intentContext)
                diagnosticsStore.recordPrewarmEvent(
                    AIDiagnosticsStore.PrewarmEvent(trigger: trigger, didPrewarm: true)
                )
                return
            }
        }

        diagnosticsStore.recordPrewarmEvent(
            AIDiagnosticsStore.PrewarmEvent(
                trigger: trigger,
                didPrewarm: false,
                skipReason: "unavailable"
            )
        )
    }

    public nonisolated func transform(
        kind: AITransformKind,
        input: String,
        customInstructions: String? = nil,
        writingContext: AIWritingContext? = nil,
        intentContext: AppIntentContext? = nil,
        bundleID: String?,
        after previous: AITransformDiscardHandle? = nil,
        completionQueue: DispatchQueue = .main,
        completion: @escaping @Sendable (Result<String, AITransformError>) -> Void
    ) -> AITransformDiscardHandle {
        transformStreaming(
            kind: kind,
            input: input,
            customInstructions: customInstructions,
            writingContext: writingContext,
            intentContext: intentContext,
            styleContext: nil,
            bundleID: bundleID,
            after: previous,
            priority: .explicit,
            onPartial: nil,
            completionQueue: completionQueue,
            completion: completion
        )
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
            writingContext: nil,
            intentContext: nil,
            styleContext: nil,
            bundleID: nil,
            after: previous,
            priority: .explicit,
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
            writingContext: nil,
            intentContext: intentContext,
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
        writingContext: AIWritingContext?,
        after previous: AITransformDiscardHandle? = nil,
        completionQueue: DispatchQueue = .main,
        completion: @escaping @Sendable (Result<String, AITransformError>) -> Void
    ) -> AITransformDiscardHandle {
        transformStreaming(
            kind: kind,
            input: input,
            customInstructions: customInstructions,
            writingContext: writingContext,
            after: previous,
            priority: .explicit,
            onPartial: nil,
            completionQueue: completionQueue,
            completion: completion
        )
    }

    public nonisolated func transform(
        kind: AITransformKind,
        input: String,
        customInstructions: String? = nil,
        after previous: AITransformDiscardHandle? = nil,
        priority: AIRequestPriority,
        completionQueue: DispatchQueue = .main,
        completion: @escaping @Sendable (Result<String, AITransformError>) -> Void
    ) -> AITransformDiscardHandle {
        transformStreaming(
            kind: kind,
            input: input,
            customInstructions: customInstructions,
            after: previous,
            priority: priority,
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
            writingContext: nil,
            intentContext: nil,
            styleContext: nil,
            bundleID: nil,
            sourceAppBundleID: nil,
            sourcePageHost: nil,
            after: previous,
            priority: .explicit,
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
        after previous: AITransformDiscardHandle? = nil,
        priority: AIRequestPriority,
        onPartial: (@Sendable (String?) -> Void)?,
        completionQueue: DispatchQueue = .main,
        completion: @escaping @Sendable (Result<String, AITransformError>) -> Void
    ) -> AITransformDiscardHandle {
        transformStreaming(
            kind: kind,
            input: input,
            customInstructions: customInstructions,
            writingContext: nil,
            intentContext: nil,
            styleContext: nil,
            bundleID: nil,
            sourceAppBundleID: nil,
            sourcePageHost: nil,
            after: previous,
            priority: priority,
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
        styleContext: String?,
        after previous: AITransformDiscardHandle? = nil,
        onPartial: (@Sendable (String?) -> Void)?,
        completionQueue: DispatchQueue = .main,
        completion: @escaping @Sendable (Result<String, AITransformError>) -> Void
    ) -> AITransformDiscardHandle {
        transformStreaming(
            kind: kind,
            input: input,
            customInstructions: customInstructions,
            writingContext: nil,
            intentContext: nil,
            styleContext: styleContext,
            bundleID: nil,
            sourceAppBundleID: nil,
            sourcePageHost: nil,
            after: previous,
            priority: .explicit,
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
        intentContext: AppIntentContext?,
        after previous: AITransformDiscardHandle? = nil,
        onPartial: (@Sendable (String?) -> Void)?,
        completionQueue: DispatchQueue = .main,
        completion: @escaping @Sendable (Result<String, AITransformError>) -> Void
    ) -> AITransformDiscardHandle {
        transformStreaming(
            kind: kind,
            input: input,
            customInstructions: customInstructions,
            writingContext: nil,
            intentContext: intentContext,
            styleContext: nil,
            bundleID: nil,
            sourceAppBundleID: nil,
            sourcePageHost: nil,
            after: previous,
            priority: .explicit,
            onMetadata: nil,
            onPartial: onPartial,
            completionQueue: completionQueue,
            completion: completion
        )
    }

    /// `requiresOnDevice` keeps this one request off every cloud backend, whatever the provider
    /// mode or the app's own rule allows. The request then runs on a ready on-device backend, or
    /// fails with `.egressBlocked` when there is none.
    public nonisolated func transformStreaming(
        kind: AITransformKind,
        input: String,
        customInstructions: String? = nil,
        writingContext: AIWritingContext? = nil,
        intentContext: AppIntentContext? = nil,
        styleContext: String? = nil,
        bundleID: String? = nil,
        sourceAppBundleID: String? = nil,
        sourcePageHost: String? = nil,
        after previous: AITransformDiscardHandle? = nil,
        priority: AIRequestPriority = .explicit,
        requiresOnDevice: Bool = false,
        onMetadata: (@Sendable (AITransformRouteMetadata) -> Void)? = nil,
        onPartial: (@Sendable (String?) -> Void)?,
        completionQueue: DispatchQueue = .main,
        completion: @escaping @Sendable (Result<String, AITransformError>) -> Void
    ) -> AITransformDiscardHandle {
        let once = AITransformOnceCompletion(queue: completionQueue, handler: completion)
        let handle = AITransformDiscardHandle(once: once)
        let partialQueue = completionQueue

        let explicitID: UInt64?
        let speculativeRevision: UInt64?
        let preemptedSpeculative: AITransformDiscardHandle?
        let preemptionReason: String

        switch priority {
        case .speculative:
            switch laneCoordinator.reserveSpeculative() {
            case .rejectedExplicitActive:
                once.complete(.failure(.discarded))
                return handle
            case .reserved(let revision, let previousSpeculative):
                explicitID = nil
                speculativeRevision = revision
                preemptedSpeculative = previousSpeculative
                preemptionReason = "newerSpeculative"
            }
        case .explicit:
            let claim = laneCoordinator.beginExplicit()
            explicitID = claim.id
            speculativeRevision = nil
            preemptedSpeculative = claim.preemptedSpeculative
            preemptionReason = "explicitTakeover"
        }

        let preemptStartNs: UInt64?
        if let preemptedSpeculative {
            preemptStartNs = DispatchTime.now().uptimeNanoseconds
            preemptedSpeculative.discard()
        } else {
            preemptStartNs = nil
        }

        let task = Task {
            defer {
                if let explicitID {
                    self.laneCoordinator.endExplicit(id: explicitID)
                }
                if let speculativeRevision {
                    self.laneCoordinator.clearSpeculative(revision: speculativeRevision)
                }
            }

            await previous?.settled()

            if let preemptedSpeculative {
                let settled = await Self.awaitSettledBounded(
                    preemptedSpeculative,
                    timeout: self.speculativePreemptionTimeout
                )
                if let preemptStartNs {
                    self.diagnosticsStore.recordSpeculativePreemption(
                        AIDiagnosticsStore.PreemptionEvent(
                            reason: preemptionReason,
                            cancellationLatencyMilliseconds: Self.elapsedMilliseconds(since: preemptStartNs),
                            timedOut: !settled
                        )
                    )
                }
            }

            guard !Task.isCancelled else {
                once.complete(.failure(.discarded))
                return
            }
            if let speculativeRevision,
               !self.laneCoordinator.isSpeculativeCurrent(revision: speculativeRevision) {
                once.complete(.failure(.discarded))
                return
            }

            let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                once.complete(.failure(.emptyInput))
                return
            }

            let effectiveBundleID = sourceAppBundleID ?? bundleID ?? self.frontmostBundleIDProvider()
            let mode = self.providerModeProvider()
            var pageHost = sourcePageHost
            if pageHost == nil, mode == .cloudProvider, kind.requiresModel {
                pageHost = await self.pageHostResolver.liveHost(for: effectiveBundleID)
            }
            let appPolicy = await self.liveEgressPolicy(for: effectiveBundleID, pageHost: pageHost)
            let egressPolicy = requiresOnDevice && appPolicy != .blockAI ? .localOnly : appPolicy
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
                    self.diagnosticsStore.recordSuccess(kind: kind.rawValue)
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

            if let speculativeRevision,
               !self.laneCoordinator.isSpeculativeCurrent(revision: speculativeRevision) {
                once.complete(.failure(.discarded))
                return
            }
            let candidateStyle = styleContext
                ?? self.styleMemoryStore.buildPromptContext(for: effectiveBundleID)?.summary
            let finalResult: Result<String, AITransformError>
            if mode == .automatic {
                finalResult = await self.executeAutomaticWithFallback(
                    kind: kind,
                    input: input,
                    customInstructions: customInstructions,
                    writingContext: writingContext,
                    intentContext: intentContext,
                    candidateStyleContext: candidateStyle,
                    egressPolicy: egressPolicy,
                    onMetadata: onMetadata,
                    onPartial: onPartial,
                    completionQueue: completionQueue
                )
            } else {
                let resolution = await self.resolveExplicitBackend(for: mode)
                guard !Task.isCancelled else {
                    once.complete(.failure(.discarded))
                    return
                }
                switch resolution {
                case .backend(let selected):
                    finalResult = await self.runBackendAttempt(
                        selected,
                        kind: kind,
                        input: input,
                        customInstructions: customInstructions,
                        writingContext: writingContext,
                        intentContext: intentContext,
                        candidateStyleContext: candidateStyle,
                        egressPolicy: egressPolicy,
                        onMetadata: onMetadata,
                        onPartial: onPartial,
                        completionQueue: completionQueue
                    )
                case .unavailable(let reason):
                    finalResult = .failure(.unavailable(reason))
                }
            }
            once.complete(finalResult)
        }
        handle.attach(task)
        if let speculativeRevision,
           !laneCoordinator.attachSpeculative(revision: speculativeRevision, handle: handle) {
            handle.discard()
        }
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
            writingContext: nil,
            intentContext: nil,
            styleContext: nil,
            bundleID: nil,
            priority: .explicit
        )
    }

    public func transform(
        kind: AITransformKind,
        input: String,
        customInstructions: String? = nil,
        priority: AIRequestPriority
    ) async -> Result<String, AITransformError> {
        await transform(
            kind: kind,
            input: input,
            customInstructions: customInstructions,
            writingContext: nil,
            intentContext: nil,
            styleContext: nil,
            bundleID: nil,
            priority: priority
        )
    }

    public func transform(
        kind: AITransformKind,
        input: String,
        customInstructions: String? = nil,
        styleContext: String?
    ) async -> Result<String, AITransformError> {
        await transform(
            kind: kind,
            input: input,
            customInstructions: customInstructions,
            writingContext: nil,
            intentContext: nil,
            styleContext: styleContext,
            bundleID: nil,
            priority: .explicit
        )
    }

    public func transform(
        kind: AITransformKind,
        input: String,
        customInstructions: String? = nil,
        writingContext: AIWritingContext? = nil,
        intentContext: AppIntentContext? = nil,
        styleContext: String? = nil,
        bundleID: String? = nil,
        priority: AIRequestPriority = .explicit,
        requiresOnDevice: Bool = false
    ) async -> Result<String, AITransformError> {
        await withCheckedContinuation { continuation in
            _ = transformStreaming(
                kind: kind,
                input: input,
                customInstructions: customInstructions,
                writingContext: writingContext,
                intentContext: intentContext,
                styleContext: styleContext,
                bundleID: bundleID,
                after: nil,
                priority: priority,
                requiresOnDevice: requiresOnDevice,
                onPartial: nil,
                completionQueue: .global(qos: .userInitiated)
            ) { result in
                continuation.resume(returning: result)
            }
        }
    }

    private static func awaitSettledBounded(
        _ handle: AITransformDiscardHandle,
        timeout: TimeInterval
    ) async -> Bool {
        guard timeout > 0 else {
            return false
        }
        let timeoutNanoseconds = UInt64(timeout * 1_000_000_000.0)
        let gate = SettledRaceGate()

        let observerTask = Task.detached(priority: .userInitiated) {
            await handle.settled()
            gate.resolve(true)
        }
        let timerTask = Task.detached(priority: .utility) {
            do {
                try await Task.sleep(nanoseconds: timeoutNanoseconds)
                gate.resolve(false)
            } catch {
                // Cancelled once the discarded handle settled.
            }
        }

        let settled = await gate.wait()
        timerTask.cancel()
        if !settled {
            observerTask.cancel()
        }
        return settled
    }

    // MARK: - Resolution

    // MARK: - Resolution & On-Device Fallback

    enum Resolution {
        case backend(any AITransformBackend)
        case unavailable(AIModelAvailability.Reason)
    }

    func resolveBackendForProactiveCompletion(modeOverride: AIProviderMode?) async -> Resolution {
        await resolveExplicitBackend(for: modeOverride ?? providerModeProvider())
    }

    /// Errors eligible for mid-request fallback to the next ready on-device backend in `.automatic` mode.
    /// Never includes user cancellation, invalid input, or safety refusals.
    static func isFallbackEligible(_ error: AITransformError) -> Bool {
        switch error {
        case .deferredBySystem,
             .rateLimited,
             .inputTooLarge,
             .exceededContextWindowSize,
             .unsupportedLanguageOrLocale,
             .unavailable,
             .assetsUnavailable,
             .localServerUnreachable,
             .localEndpointInvalid:
            return true
        case .discarded,
             .emptyInput,
             .missingInstructions,
             .guardrailViolation,
             .refusal,
             .busy,
             .concurrentRequests,
             .decodingFailure,
             .responseTruncated,
             .unsupportedGuide,
             .languageDrift,
             .unexpectedRewrite,
             .promptEcho,
             .localResponseTooLarge,
             .cloudConsentRequired,
             .cloudAPIKeyMissing,
             .cloudKeychainUnavailable,
             .cloudAuthenticationFailed,
             .cloudQuotaExhausted,
             .cloudRequestTimedOut,
             .cloudProviderUnreachable,
             .cloudResponseTooLarge,
             .egressBlocked,
             .unknown:
            return false
        }
    }

    /// Errors indicating transient backend pressure or throttling that warrant deprioritizing
    /// the backend for `fallbackCooldownTTL` before re-probing.
    static func triggersCooldown(_ error: AITransformError) -> Bool {
        switch error {
        case .deferredBySystem, .rateLimited:
            return true
        default:
            return false
        }
    }

    private func isCoolingDown(_ backend: any AITransformBackend) -> Bool {
        guard let until = backendCooldownUntil[backend.backendID] else {
            return false
        }
        if nowProvider() < until {
            return true
        }
        backendCooldownUntil.removeValue(forKey: backend.backendID)
        return false
    }

    private func recordCooldown(for backend: any AITransformBackend) {
        guard fallbackCooldownTTL > 0 else { return }
        backendCooldownUntil[backend.backendID] = nowProvider().addingTimeInterval(fallbackCooldownTTL)
    }

    private func clearCooldown(for backend: any AITransformBackend) {
        backendCooldownUntil.removeValue(forKey: backend.backendID)
    }

    private func orderedAutomaticCandidates() -> (
        active: [any AITransformBackend],
        coolingDown: [any AITransformBackend]
    ) {
        var all: [any AITransformBackend] = []
        if let appleBackend {
            all.append(appleBackend)
        }
        if let embeddedBackend {
            all.append(embeddedBackend)
        }
        all.append(localBackend)

        var active: [any AITransformBackend] = []
        var coolingDown: [any AITransformBackend] = []
        for backend in all {
            if isCoolingDown(backend) {
                coolingDown.append(backend)
            } else {
                active.append(backend)
            }
        }
        return (active, coolingDown)
    }

    private func executeAutomaticWithFallback(
        kind: AITransformKind,
        input: String,
        customInstructions: String?,
        writingContext: AIWritingContext? = nil,
        intentContext: AppIntentContext? = nil,
        candidateStyleContext: String? = nil,
        egressPolicy: AIEgressPolicy = .inherit,
        onMetadata: (@Sendable (AITransformRouteMetadata) -> Void)? = nil,
        onPartial: (@Sendable (String?) -> Void)?,
        completionQueue: DispatchQueue
    ) async -> Result<String, AITransformError> {
        let (active, coolingDown) = orderedAutomaticCandidates()
        var lastError: AITransformError?

        if let settled = await tryAutomaticCandidates(
            active,
            kind: kind,
            input: input,
            customInstructions: customInstructions,
            writingContext: writingContext,
            intentContext: intentContext,
            candidateStyleContext: candidateStyleContext,
            egressPolicy: egressPolicy,
            onMetadata: onMetadata,
            onPartial: onPartial,
            completionQueue: completionQueue,
            lastError: &lastError
        ) {
            return settled
        }

        // Only fall back to a cooling-down backend if no healthy on-device backend was available.
        if lastError == nil,
           let settled = await tryAutomaticCandidates(
               coolingDown,
               kind: kind,
               input: input,
               customInstructions: customInstructions,
               writingContext: writingContext,
               intentContext: intentContext,
               candidateStyleContext: candidateStyleContext,
               egressPolicy: egressPolicy,
               onMetadata: onMetadata,
               onPartial: onPartial,
               completionQueue: completionQueue,
               lastError: &lastError
           ) {
            return settled
        }

        if let lastError {
            return .failure(lastError)
        }

        guard !Task.isCancelled else {
            return .failure(.discarded)
        }
        return await runBackendAttempt(
            localBackend,
            kind: kind,
            input: input,
            customInstructions: customInstructions,
            writingContext: writingContext,
            intentContext: intentContext,
            candidateStyleContext: candidateStyleContext,
            egressPolicy: egressPolicy,
            onMetadata: onMetadata,
            onPartial: onPartial,
            completionQueue: completionQueue
        )
    }

    private func tryAutomaticCandidates(
        _ candidates: [any AITransformBackend],
        kind: AITransformKind,
        input: String,
        customInstructions: String?,
        writingContext: AIWritingContext? = nil,
        intentContext: AppIntentContext? = nil,
        candidateStyleContext: String? = nil,
        egressPolicy: AIEgressPolicy = .inherit,
        onMetadata: (@Sendable (AITransformRouteMetadata) -> Void)? = nil,
        onPartial: (@Sendable (String?) -> Void)?,
        completionQueue: DispatchQueue,
        lastError: inout AITransformError?
    ) async -> Result<String, AITransformError>? {
        for backend in candidates {
            guard !Task.isCancelled else {
                return .failure(.discarded)
            }
            guard case .available = await backend.availability() else {
                continue
            }
            guard !Task.isCancelled else {
                return .failure(.discarded)
            }

            let attemptResult = await runBackendAttempt(
                backend,
                kind: kind,
                input: input,
                customInstructions: customInstructions,
                writingContext: writingContext,
                intentContext: intentContext,
                candidateStyleContext: candidateStyleContext,
                egressPolicy: egressPolicy,
                onMetadata: onMetadata,
                onPartial: onPartial,
                completionQueue: completionQueue
            )
            switch attemptResult {
            case .success:
                clearCooldown(for: backend)
                return attemptResult
            case .failure(let error):
                if Self.triggersCooldown(error) {
                    recordCooldown(for: backend)
                }
                if !Self.isFallbackEligible(error) || Task.isCancelled {
                    return .failure(error)
                }
                lastError = error
            }
        }
        return nil
    }

    private func runBackendAttempt(
        _ selectedBackend: any AITransformBackend,
        kind: AITransformKind,
        input: String,
        customInstructions: String?,
        writingContext: AIWritingContext? = nil,
        intentContext: AppIntentContext? = nil,
        candidateStyleContext: String? = nil,
        egressPolicy: AIEgressPolicy = .inherit,
        onMetadata: (@Sendable (AITransformRouteMetadata) -> Void)? = nil,
        onPartial: (@Sendable (String?) -> Void)?,
        completionQueue: DispatchQueue
    ) async -> Result<String, AITransformError> {
        var backend = selectedBackend
        var redactionContext: PreEgressPrivacyGuard.RedactionContext?
        var didFallbackToOnDevice = false

        // Enforce per-app cloud blocklists and PreEgressPrivacyGuard strictly on `.cloud` backends.
        // On-device backends bypass scrubbing completely so local latency is unchanged.
        if backend.dataLocality == .cloud {
            if egressPolicy == .localOnly {
                if let fallback = await resolveOnDeviceFallbackBackend() {
                    backend = fallback
                    didFallbackToOnDevice = true
                    DevTypeLog.store.info("[AI] cloud egress restricted by app policy; fell back to on-device")
                } else {
                    DevTypeLog.store.info("[AI] pre-egress blocked reason=appPolicyLocalOnly")
                    return .failure(.egressBlocked(.appPolicyLocalOnly))
                }
            } else {
                switch PreEgressPrivacyGuard.evaluate(
                    input: input,
                    customInstructions: customInstructions,
                    ledger: secretLedger
                ) {
                case .blocked(let reason):
                    if let fallback = await resolveOnDeviceFallbackBackend() {
                        backend = fallback
                        didFallbackToOnDevice = true
                        DevTypeLog.store.info(
                            "[AI] pre-egress blocked cloud dispatch reason=\(reason.rawValue, privacy: .public); fell back to on-device"
                        )
                    } else {
                        DevTypeLog.store.info(
                            "[AI] pre-egress blocked reason=\(reason.rawValue, privacy: .public)"
                        )
                        return .failure(.egressBlocked(reason))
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
            completionQueue.async { onMetadata(initialMetadata) }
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

        let requestEndpoint = endpointProvider()
        let requestGeneration = availabilityCache.currentGeneration()
        let gatedStyleContext = Self.sanitizedStyleContext(
            for: backend,
            endpoint: requestEndpoint,
            styleContext: candidateStyleContext
        )
        let childBox = ChildHandleBox()
        let rawResult: Result<String, AITransformError> = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let child = backend.transformStreaming(
                    kind: kind,
                    input: dispatchInput,
                    customInstructions: dispatchInstructions,
                    writingContext: writingContext,
                    intentContext: intentContext,
                    styleContext: gatedStyleContext,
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
        // before this outer handle's `settled()` resolves or a fallback begins.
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
                    completionQueue.async { onMetadata(warningMetadata) }
                }
            }
            // Without a metadata observer nobody is shown the warning, and direct delivery puts the
            // text straight into the document.
            let isUnusable = restored.containsDamagedPlaceholder
                || (restored.placeholderIntegrityWarning && !Self.mayOmitContent(kind))
            if onMetadata == nil, isUnusable {
                diagnosticsStore.recordFailure(kind: kind.rawValue, error: "unexpectedRewrite", detail: "")
                finalResult = .failure(.unexpectedRewrite)
            } else {
                finalResult = .success(restored.text)
            }
        } else {
            finalResult = rawResult
        }

        if case .success = finalResult,
           backend.backendID == localBackend.backendID,
           endpointProvider().absoluteString == requestEndpoint.absoluteString {
            availabilityCache.set(
                .available,
                for: requestEndpoint,
                expectedGeneration: requestGeneration
            )
        }
        return finalResult
    }

    /// Whether a correct answer may leave out something the selection contained. For the other
    /// kinds a missing address or number is the user's text, lost.
    private static func mayOmitContent(_ kind: AITransformKind) -> Bool {
        switch kind {
        case .proofread, .rewrite, .paraphrase, .expand, .formal, .friendly, .translate,
             .translateTelugu, .translateHindi, .removeMarkdown, .toMarkdown, .toTable, .toJson:
            return false
        case .condense, .mergeRewrite, .bulletize, .promptEnhance, .explainCode, .generateDocstring,
             .fixCode, .generateUnitTests, .gitCommitMessage, .explainRegex, .sqlQuery, .custom:
            return true
        }
    }

    private func resolveExplicitBackend(for mode: AIProviderMode) async -> Resolution {
        switch mode {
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
        case .cloudProvider:
            return .backend(cloudBackend)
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

private final class TransformLaneCoordinator: @unchecked Sendable {
    enum SpeculativeReservation {
        case rejectedExplicitActive
        case reserved(revision: UInt64, previousSpeculative: AITransformDiscardHandle?)
    }

    struct ExplicitClaim {
        let id: UInt64
        let preemptedSpeculative: AITransformDiscardHandle?
    }

    private struct ActiveSpeculative {
        let revision: UInt64
        let handle: AITransformDiscardHandle
    }

    private let lock = UnfairLock()
    private var nextExplicitID: UInt64 = 0
    private var activeExplicitIDs: Set<UInt64> = []
    private var speculativeRevision: UInt64 = 0
    private var activeSpeculative: ActiveSpeculative?
    private var lastPrewarmAt: Date?

    var hasActiveExplicit: Bool {
        lock.withLock { !activeExplicitIDs.isEmpty }
    }

    func reserveSpeculative() -> SpeculativeReservation {
        lock.withLock {
            guard activeExplicitIDs.isEmpty else {
                return .rejectedExplicitActive
            }
            speculativeRevision &+= 1
            let revision = speculativeRevision
            let previous = activeSpeculative?.handle
            activeSpeculative = nil
            return .reserved(revision: revision, previousSpeculative: previous)
        }
    }

    func attachSpeculative(revision: UInt64, handle: AITransformDiscardHandle) -> Bool {
        lock.withLock {
            guard activeExplicitIDs.isEmpty, speculativeRevision == revision else {
                return false
            }
            activeSpeculative = ActiveSpeculative(revision: revision, handle: handle)
            return true
        }
    }

    func isSpeculativeCurrent(revision: UInt64) -> Bool {
        lock.withLock {
            activeExplicitIDs.isEmpty && speculativeRevision == revision
        }
    }

    func clearSpeculative(revision: UInt64) {
        lock.withLock {
            if activeSpeculative?.revision == revision {
                activeSpeculative = nil
            }
        }
    }

    func cancelActiveSpeculative() -> AITransformDiscardHandle? {
        lock.withLock {
            speculativeRevision &+= 1
            let previous = activeSpeculative?.handle
            activeSpeculative = nil
            return previous
        }
    }

    func beginExplicit() -> ExplicitClaim {
        lock.withLock {
            nextExplicitID &+= 1
            let id = nextExplicitID
            activeExplicitIDs.insert(id)
            speculativeRevision &+= 1
            let previous = activeSpeculative?.handle
            activeSpeculative = nil
            return ExplicitClaim(id: id, preemptedSpeculative: previous)
        }
    }

    func endExplicit(id: UInt64) {
        lock.withLock {
            activeExplicitIDs.remove(id)
        }
    }

    func canPrewarm(now: Date, cooldown: TimeInterval) -> Bool {
        lock.withLock {
            guard let lastPrewarmAt else { return true }
            let elapsed = now.timeIntervalSince(lastPrewarmAt)
            return elapsed < 0 || elapsed >= cooldown
        }
    }

    func tryClaimPrewarmSlot(now: Date, cooldown: TimeInterval) -> Bool {
        lock.withLock {
            if let lastPrewarmAt {
                let elapsed = now.timeIntervalSince(lastPrewarmAt)
                if elapsed >= 0, elapsed < cooldown {
                    return false
                }
            }
            lastPrewarmAt = now
            return true
        }
    }
}

private final class SettledRaceGate: @unchecked Sendable {
    private let lock = UnfairLock()
    private var continuation: CheckedContinuation<Bool, Never>?
    private var pendingOutcome: Bool?
    private var completed = false

    func wait() async -> Bool {
        await withCheckedContinuation { continuation in
            let immediate: Bool? = lock.withLock {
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

    func resolve(_ outcome: Bool) {
        let cont: CheckedContinuation<Bool, Never>? = lock.withLock {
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
