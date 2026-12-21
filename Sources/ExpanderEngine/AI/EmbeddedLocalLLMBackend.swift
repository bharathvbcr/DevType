import Foundation
import LocalLLMRuntime

/// In-process local LLM backend with on-demand loading, token streaming, cooperative
/// cancellation, lane-aware priority preemption, automatic idle unloading, and macOS memory
/// pressure eviction.
public actor EmbeddedLocalLLMBackend: AITransformBackend {
    public nonisolated let backendID = "local.embedded"

    /// Minimum interval between `.speculative` prewarm calls (1 second).
    public static let speculativePrewarmMinIntervalNanoseconds: UInt64 = 1_000_000_000

    private let storage: LocalModelStorageManager
    private let engine: any LocalLLMRuntimeEngine
    private let idleTimeoutProvider: @Sendable () -> TimeInterval
    private let selectedModelIDProvider: @Sendable () -> String?
    private let nowNanosecondsProvider: @Sendable () -> UInt64
    private let memoryPressureSource: DispatchSourceMemoryPressure?

    private var explicitInFlight = false
    private var speculativeInFlight = false
    private let speculativeSlot = SpeculativeHandleSlot()
    private var lastSpeculativePrewarmAtNanoseconds: UInt64?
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
        observeMemoryPressure: Bool = true,
        nowNanosecondsProvider: @escaping @Sendable () -> UInt64 = {
            DispatchTime.now().uptimeNanoseconds
        }
    ) {
        self.storage = storage
        self.engine = engine
        self.idleTimeoutProvider = idleTimeoutProvider
        self.selectedModelIDProvider = selectedModelIDProvider
        self.nowNanosecondsProvider = nowNanosecondsProvider

        if observeMemoryPressure {
            let source = DispatchSource.makeMemoryPressureSource(
                eventMask: [.warning, .critical],
                queue: DispatchQueue.global(qos: .utility)
            )
            self.memoryPressureSource = source
            source.setEventHandler { [weak self] in
                guard let self else { return }
                let level = source.data.contains(.critical)
                    ? "memoryPressureCritical"
                    : "memoryPressureWarning"
                Task { await self.handleMemoryPressure(source: level) }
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

    public func prewarm(kind: AITransformKind = .proofread, customInstructions: String? = nil) async {
        await prewarm(lane: .explicit, kind: kind, customInstructions: customInstructions)
    }

    public func prewarm(
        lane: AITransformLane,
        kind _: AITransformKind = .proofread,
        customInstructions _: String? = nil
    ) async {
        guard !explicitInFlight, !speculativeInFlight else { return }
        if lane == .speculative {
            let now = nowNanosecondsProvider()
            if let last = lastSpeculativePrewarmAtNanoseconds,
               now >= last,
               now - last < Self.speculativePrewarmMinIntervalNanoseconds {
                return
            }
            lastSpeculativePrewarmAtNanoseconds = now
        }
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

    public func cancelSpeculative() async {
        speculativeSlot.cancelActive(reason: "keystroke", nowNanoseconds: nowNanosecondsProvider())
    }

    /// Immediately releases resident model weights (called on idle timeout, memory pressure,
    /// or model deletion).
    public func unloadWeights() async {
        idleUnloadTask?.cancel()
        idleUnloadTask = nil
        await engine.unloadModel()
        loadedModelID = nil
    }

    /// Responds to macOS `.warning` or `.critical` memory pressure by immediately cancelling
    /// any speculative work and releasing model weights. Exposed for deterministic unit tests.
    public func handleMemoryPressure(source: String = "memoryPressureWarning") async {
        DevTypeLog.store.info("[AI] embedded runtime received memory pressure — unloading weights")
        let cancelled = speculativeSlot.cancelActive(
            reason: "memoryPressure",
            nowNanoseconds: nowNanosecondsProvider()
        )
        await cancelled?.settled()
        await unloadWeights()
        AIDiagnosticsStore.shared.recordMemoryPressureEviction(
            AIDiagnosticsStore.MemoryPressureEviction(
                source: source,
                lane: AITransformLane.speculative.rawValue,
                backendID: backendID
            )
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
            lane: .explicit,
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
        transformStreaming(
            lane: .explicit,
            kind: kind,
            input: input,
            customInstructions: customInstructions,
            after: previous,
            onPartial: onPartial,
            completionQueue: completionQueue,
            completion: completion
        )
    }

    public nonisolated func transformStreaming(
        lane: AITransformLane,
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
        let speculativeGeneration: UInt64?
        let preemptedSpeculative: AITransformDiscardHandle?
        switch lane {
        case .explicit:
            preemptedSpeculative = speculativeSlot.cancelActive(reason: "explicitPreempt")
            speculativeGeneration = nil
        case .speculative:
            let registration = speculativeSlot.register(handle)
            speculativeGeneration = registration.generation
            preemptedSpeculative = registration.supersededHandle
        }
        let task = Task {
            defer {
                if let speculativeGeneration,
                   let cancelInfo = self.speculativeSlot.complete(generation: speculativeGeneration) {
                    AIDiagnosticsStore.shared.recordSpeculativeCancellation(
                        AIDiagnosticsStore.SpeculativeCancellation(
                            reason: cancelInfo.reason,
                            latencyMilliseconds: cancelInfo.latencyMilliseconds,
                            backendID: self.backendID
                        )
                    )
                }
            }
            await previous?.settled()
            guard !Task.isCancelled else {
                once.complete(.failure(.discarded))
                return
            }
            let result = await self.transform(
                lane: lane,
                kind: kind,
                input: input,
                customInstructions: customInstructions,
                streamPartials: onPartial != nil,
                preemptedSpeculative: preemptedSpeculative,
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
            lane: .explicit,
            kind: kind,
            input: input,
            customInstructions: customInstructions,
            streamPartials: false,
            preemptedSpeculative: nil,
            onPartial: nil
        )
    }

    public func transform(
        kind: AITransformKind,
        input: String,
        customInstructions: String?,
        streamPartials: Bool,
        onPartial: (@Sendable (String?) -> Void)?
    ) async -> Result<String, AITransformError> {
        await transform(
            lane: .explicit,
            kind: kind,
            input: input,
            customInstructions: customInstructions,
            streamPartials: streamPartials,
            preemptedSpeculative: nil,
            onPartial: onPartial
        )
    }

    public func transform(
        lane: AITransformLane,
        kind: AITransformKind,
        input: String,
        customInstructions: String?,
        streamPartials: Bool,
        preemptedSpeculative: AITransformDiscardHandle? = nil,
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

        switch lane {
        case .explicit:
            guard !explicitInFlight else {
                return .failure(.busy)
            }
            explicitInFlight = true
        case .speculative:
            guard !explicitInFlight else {
                return .failure(.discarded)
            }
        }

        let handlePreemption: AITransformDiscardHandle? = switch lane {
        case .explicit:
            speculativeSlot.cancelActive(reason: "explicitPreempt", nowNanoseconds: nowNanosecondsProvider())
                ?? preemptedSpeculative
        case .speculative:
            preemptedSpeculative
        }
        if let handlePreemption {
            await handlePreemption.settled()
        }

        if lane == .speculative {
            guard !Task.isCancelled, !explicitInFlight else {
                return .failure(.discarded)
            }
            speculativeInFlight = true
        }

        defer {
            switch lane {
            case .explicit:
                explicitInFlight = false
            case .speculative:
                speculativeInFlight = false
            }
            if !explicitInFlight, !speculativeInFlight {
                scheduleIdleUnload()
            }
        }

        guard let model = storage.resolvedInstalledModel(preferredID: selectedModelIDProvider()) else {
            return .failure(.unavailable(.modelNotReady))
        }

        idleUnloadTask?.cancel()
        idleUnloadTask = nil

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
        guard !explicitInFlight, !speculativeInFlight else { return }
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
