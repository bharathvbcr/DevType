import Foundation
import LocalLLMRuntime
import LocalLLMWorkerXPC

/// Embedded local LLM backend isolated in the `com.devtype.llm-worker` XPC service with
/// on-demand SHA-256 verified loading, token streaming, cooperative cancellation,
/// single-flight execution, automatic idle worker termination, macOS memory pressure
/// eviction, and content-free `AIDiagnosticsStore` instrumentation.
public actor EmbeddedLocalLLMBackend: AITransformBackend {
    public nonisolated let backendID = "local.embedded"
    public nonisolated var executionLocality: AITransformBackendLocality { .verifiedLocal }
    public nonisolated let dataLocality: AIDataLocality = .onDevice

    private let storage: LocalModelStorageManager
    private let engine: any LocalLLMRuntimeEngine
    private let diagnostics: AIDiagnosticsStore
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
        engine: any LocalLLMRuntimeEngine = XPCLocalLLMRuntimeEngine(),
        diagnostics: AIDiagnosticsStore = .shared,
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
        self.diagnostics = diagnostics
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

    /// Returns true when the underlying in-process `llama.cpp` runtime library is linked and usable.
    public nonisolated var isRuntimeLibraryAvailable: Bool {
        engine.isLibraryAvailable()
    }

    public func availability() async -> AIModelAvailability {
        guard engine.isLibraryAvailable() else {
            return .unavailable(.modelNotReady)
        }
        guard storage.resolvedInstalledModel(preferredID: selectedModelIDProvider()) != nil else {
            return .unavailable(.modelNotReady)
        }
        return .available
    }

    public func isModelLoaded() async -> Bool {
        await engine.isLoaded()
    }

    /// Returns the latest process-level resource snapshot from the isolated XPC worker, if active.
    public func workerResourceSnapshot() async -> LocalLLMResourceSnapshot? {
        await engine.resourceSnapshot()
    }

    public func prewarm(kind _: AITransformKind = .proofread, customInstructions _: String? = nil) async {
        await prewarm(kind: .proofread, customInstructions: nil, intentContext: nil)
    }

    public func prewarm(
        kind _: AITransformKind = .proofread,
        customInstructions _: String? = nil,
        intentContext _: AppIntentContext?
    ) async {
        guard !inFlight, engine.isLibraryAvailable() else { return }
        guard let model = storage.resolvedInstalledModel(preferredID: selectedModelIDProvider()) else {
            return
        }
        do {
            _ = try await ensureLoaded(model)
            scheduleIdleUnload()
        } catch {
            DevTypeLog.store.debug(
                "[AI] embedded prewarm skipped: \(DevTypeLog.errorMetadata(error), privacy: .public)"
            )
        }
    }

    /// Immediately terminates the isolated XPC worker and releases resident model weights
    /// (called on idle timeout, memory pressure, or model deletion).
    public func unloadWeights() async {
        await evictWorker(reason: "manualUnload")
    }

    /// Responds to macOS `.warning` or `.critical` memory pressure by immediately terminating
    /// the XPC worker and recording the eviction in `AIDiagnosticsStore`. Exposed for
    /// deterministic unit tests simulating memory pressure.
    public func handleMemoryPressure() async {
        DevTypeLog.store.info("[AI] embedded runtime received memory pressure — terminating XPC worker")
        await evictWorker(reason: "memoryPressure")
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
            writingContext: nil,
            intentContext: nil,
            styleContext: nil,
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
        writingContext: AIWritingContext?,
        intentContext: AppIntentContext?,
        styleContext: String?,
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
                writingContext: writingContext,
                intentContext: intentContext,
                styleContext: styleContext,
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
            writingContext: nil,
            intentContext: nil,
            styleContext: nil,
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
            writingContext: nil,
            intentContext: intentContext,
            styleContext: nil,
            streamPartials: false,
            onPartial: nil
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
            streamPartials: false,
            onPartial: nil
        )
    }

    public func transform(
        kind: AITransformKind,
        input: String,
        customInstructions: String?,
        writingContext: AIWritingContext? = nil,
        intentContext: AppIntentContext? = nil,
        styleContext: String? = nil,
        streamPartials: Bool,
        onPartial: (@Sendable (String?) -> Void)?
    ) async -> Result<String, AITransformError> {
        let startedAtNs = DispatchTime.now().uptimeNanoseconds

        if let local = AILocalTransform.run(kind: kind, input: input) {
            recordTransformRun(
                kind: kind,
                inputCharacters: input.count,
                result: local,
                startedAtNs: startedAtNs,
                pipelineMetrics: AITransformPipeline.ExecutionMetrics(),
                wasPrewarmed: false,
                workerLaunchMilliseconds: nil,
                workerRSSBytes: nil
            )
            return local
        }

        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            let result: Result<String, AITransformError> = .failure(.emptyInput)
            recordTransformRun(
                kind: kind,
                inputCharacters: input.count,
                result: result,
                startedAtNs: startedAtNs,
                pipelineMetrics: AITransformPipeline.ExecutionMetrics(),
                wasPrewarmed: false,
                workerLaunchMilliseconds: nil,
                workerRSSBytes: nil
            )
            return result
        }
        if kind == .custom, AIActionSelection.normalized(customInstructions ?? "") == nil {
            let result: Result<String, AITransformError> = .failure(.missingInstructions)
            recordTransformRun(
                kind: kind,
                inputCharacters: input.count,
                result: result,
                startedAtNs: startedAtNs,
                pipelineMetrics: AITransformPipeline.ExecutionMetrics(),
                wasPrewarmed: false,
                workerLaunchMilliseconds: nil,
                workerRSSBytes: nil
            )
            return result
        }

        guard !inFlight else {
            let result: Result<String, AITransformError> = .failure(.busy)
            recordTransformRun(
                kind: kind,
                inputCharacters: input.count,
                result: result,
                startedAtNs: startedAtNs,
                pipelineMetrics: AITransformPipeline.ExecutionMetrics(),
                wasPrewarmed: false,
                workerLaunchMilliseconds: nil,
                workerRSSBytes: nil
            )
            return result
        }

        guard let model = storage.resolvedInstalledModel(preferredID: selectedModelIDProvider()) else {
            let result: Result<String, AITransformError> = .failure(.unavailable(.modelNotReady))
            recordTransformRun(
                kind: kind,
                inputCharacters: input.count,
                result: result,
                startedAtNs: startedAtNs,
                pipelineMetrics: AITransformPipeline.ExecutionMetrics(),
                wasPrewarmed: false,
                workerLaunchMilliseconds: nil,
                workerRSSBytes: nil
            )
            return result
        }

        inFlight = true
        idleUnloadTask?.cancel()
        idleUnloadTask = nil
        defer {
            inFlight = false
            scheduleIdleUnload()
        }

        let wasPrewarmed: Bool
        let workerLaunchMs: Int?
        do {
            try Task.checkCancellation()
            let loadOutcome = try await ensureLoaded(model)
            wasPrewarmed = loadOutcome.wasAlreadyLoaded
            workerLaunchMs = loadOutcome.workerLaunchMilliseconds
        } catch is CancellationError {
            let result: Result<String, AITransformError> = .failure(.discarded)
            recordTransformRun(
                kind: kind,
                inputCharacters: input.count,
                result: result,
                startedAtNs: startedAtNs,
                pipelineMetrics: AITransformPipeline.ExecutionMetrics(),
                wasPrewarmed: false,
                workerLaunchMilliseconds: nil,
                workerRSSBytes: nil
            )
            return result
        } catch let runtimeError as LocalLLMRuntimeError {
            let result: Result<String, AITransformError> = .failure(Self.mapRuntimeError(runtimeError))
            recordTransformRun(
                kind: kind,
                inputCharacters: input.count,
                result: result,
                startedAtNs: startedAtNs,
                pipelineMetrics: AITransformPipeline.ExecutionMetrics(),
                wasPrewarmed: false,
                workerLaunchMilliseconds: nil,
                workerRSSBytes: nil
            )
            return result
        } catch {
            let result: Result<String, AITransformError> = .failure(.unknown(error.localizedDescription))
            recordTransformRun(
                kind: kind,
                inputCharacters: input.count,
                result: result,
                startedAtNs: startedAtNs,
                pipelineMetrics: AITransformPipeline.ExecutionMetrics(),
                wasPrewarmed: false,
                workerLaunchMilliseconds: nil,
                workerRSSBytes: nil
            )
            return result
        }

        let instructions = AITransformPipeline.resolvedInstructions(
            kind: kind,
            customInstructions: customInstructions,
            writingContext: writingContext,
            intentContext: intentContext,
            styleContext: styleContext
        )
        let attempt = repeats.attempt(
            for: kind.rawValue + "\u{1f}" + instructions + "\u{1f}" + trimmed
        )
        let engineContext = await engine.contextSize()
        let contextSize = max(512, engineContext > 0 ? engineContext : model.contextSize)
        let seed = nextSeed()
        let runtimeEngine = engine
        let metricsBox = MetricsBox()

        let result = await AITransformPipeline.execute(
            kind: kind,
            input: input,
            customInstructions: customInstructions,
            writingContext: writingContext,
            intentContext: intentContext,
            styleContext: styleContext,
            contextSize: contextSize,
            attempt: attempt,
            streamPartials: streamPartials,
            onPartial: onPartial,
            onMetrics: { metrics in
                metricsBox.store(metrics)
            },
            generateRaw: { request, onCumulative in
                // Escaped before templating, so only the template's own markers are control tokens.
                let escaping = ChatMarkerEscaping(avoiding: [request.systemInstructions, request.userPrompt])
                let systemInstructions = escaping.escaped(request.systemInstructions)
                let userPrompt = escaping.escaped(request.userPrompt)
                let restoresMarkers = systemInstructions != request.systemInstructions
                    || userPrompt != request.userPrompt
                let prompt: String
                if let nativePrompt = await runtimeEngine.formatChatPrompt(
                    systemInstructions: systemInstructions,
                    userPrompt: userPrompt
                ) {
                    prompt = nativePrompt
                } else {
                    prompt = model.fallbackChatTemplate.format(
                        systemInstructions: systemInstructions,
                        userPrompt: userPrompt
                    )
                }
                let config = LocalLLMGenerationConfig(
                    temperature: request.temperature,
                    maxTokens: Self.responseTokenLimit(
                        requested: request.maxResponseTokens,
                        prompt: prompt,
                        userPrompt: userPrompt,
                        contextSize: contextSize
                    ),
                    seed: seed &+ UInt32(request.attempt)
                )

                let accumulator = TokenAccumulator()
                do {
                    let output = try await runtimeEngine.generate(
                        prompt: prompt,
                        config: config
                    ) { piece in
                        let cumulative = accumulator.append(piece)
                        onCumulative(restoresMarkers ? escaping.restored(cumulative) : cumulative)
                    }
                    return restoresMarkers ? escaping.restored(output) : output
                } catch let runtimeError as LocalLLMRuntimeError {
                    throw Self.mapRuntimeError(runtimeError)
                }
            }
        )

        let snapshot = await engine.resourceSnapshot()
        recordTransformRun(
            kind: kind,
            inputCharacters: input.count,
            result: result,
            startedAtNs: startedAtNs,
            pipelineMetrics: metricsBox.value,
            wasPrewarmed: wasPrewarmed,
            workerLaunchMilliseconds: workerLaunchMs,
            workerRSSBytes: snapshot?.rssBytes
        )
        return result
    }

    private struct LoadOutcome {
        let wasAlreadyLoaded: Bool
        let workerLaunchMilliseconds: Int?
    }

    private func ensureLoaded(_ model: CuratedLocalModel) async throws -> LoadOutcome {
        let modelURL = storage.fileURL(for: model)
        if loadedModelID == model.id,
           await engine.isLoaded(),
           let currentPath = await engine.loadedModelPath(),
           currentPath == modelURL.standardizedFileURL.path || currentPath == modelURL.path {
            return LoadOutcome(wasAlreadyLoaded: true, workerLaunchMilliseconds: nil)
        }
        let loadStartedNs = DispatchTime.now().uptimeNanoseconds
        try await engine.loadModel(
            at: modelURL,
            contextSize: model.contextSize,
            expectedByteCount: model.byteCount,
            expectedSHA256: model.sha256
        )
        loadedModelID = model.id
        let reportedLaunchMs = await engine.lastWorkerLaunchLatencyMilliseconds()
        let fallbackMs = Int((DispatchTime.now().uptimeNanoseconds &- loadStartedNs) / 1_000_000)
        return LoadOutcome(
            wasAlreadyLoaded: false,
            workerLaunchMilliseconds: reportedLaunchMs ?? max(0, fallbackMs)
        )
    }

    private func evictWorker(reason: String) async {
        idleUnloadTask?.cancel()
        idleUnloadTask = nil
        let engineLoaded = await engine.isLoaded()
        let hadLoadedModel = loadedModelID != nil || engineLoaded
        let metrics = await engine.terminateWorker()
        loadedModelID = nil
        if hadLoadedModel || metrics != nil {
            diagnostics.recordWorkerEviction(
                AIDiagnosticsStore.WorkerEviction(
                    reason: reason,
                    workerPID: metrics?.workerPID,
                    rssBeforeBytes: metrics?.rssBeforeBytes ?? 0,
                    reclaimedBytes: metrics?.reclaimedBytes ?? 0,
                    elapsedMilliseconds: metrics?.elapsedMilliseconds ?? 0
                )
            )
            DevTypeLog.store.info(
                "[AI] embedded XPC worker evicted reason=\(reason, privacy: .public) reclaimedBytes=\(metrics?.reclaimedBytes ?? 0, privacy: .public)"
            )
        }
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
        DevTypeLog.store.debug("[AI] embedded runtime idle timeout reached — terminating XPC worker")
        await evictWorker(reason: "idleTimeout")
    }

    private func nextSeed() -> UInt32 {
        retrySeed &+= 1
        return retrySeed
    }

    private func recordTransformRun(
        kind: AITransformKind,
        inputCharacters: Int,
        result: Result<String, AITransformError>,
        startedAtNs: UInt64,
        pipelineMetrics: AITransformPipeline.ExecutionMetrics,
        wasPrewarmed: Bool,
        workerLaunchMilliseconds: Int?,
        workerRSSBytes: Int64?
    ) {
        let nowNs = DispatchTime.now().uptimeNanoseconds
        let elapsedMs = nowNs >= startedAtNs ? Int((nowNs - startedAtNs) / 1_000_000) : 0
        let outcome: String
        let outputCharacters: Int
        switch result {
        case .success(let text):
            outcome = "success"
            outputCharacters = text.count
        case .failure(let error):
            outcome = Self.outcomeLabel(for: error)
            outputCharacters = 0
        }

        let run = AIDiagnosticsStore.TransformRun(
            kind: kind.rawValue,
            outcome: outcome,
            elapsedMilliseconds: elapsedMs,
            timeToFirstTokenMilliseconds: pipelineMetrics.timeToFirstTokenMilliseconds,
            generationCalls: pipelineMetrics.generationCalls,
            policyRetries: pipelineMetrics.policyRetries,
            chunkCount: pipelineMetrics.chunkCount,
            usedLineRepair: pipelineMetrics.usedLineRepair,
            wasPrewarmed: wasPrewarmed,
            inputCharacters: inputCharacters,
            outputCharacters: outputCharacters,
            workerLaunchMilliseconds: workerLaunchMilliseconds,
            workerRSSBytes: workerRSSBytes
        )
        diagnostics.recordTransformRun(run)
    }

    /// Response tokens to allow the engine. The pipeline's budget scales with the input, which is
    /// too small for open-ended kinds given a short input and for scripts that take several
    /// tokens per character, and running out fails the transform. So the budget is raised to the
    /// room left in the context, capped to keep a looping model from filling the whole window.
    /// The prompt's size is an estimate; the runtime clamps to the real room.
    static func responseTokenLimit(
        requested: Int,
        prompt: String,
        userPrompt: String,
        contextSize: Int
    ) -> Int {
        let asciiBytes = prompt.utf8.reduce(into: 0) { count, byte in
            if byte < 0x80 { count += 1 }
        }
        let nonASCIIScalars = prompt.unicodeScalars.reduce(into: 0) { count, scalar in
            if !scalar.isASCII { count += 1 }
        }
        let room = contextSize - (asciiBytes / 3 + nonASCIIScalars)
        let runawayCap = max(2_048, userPrompt.utf8.count * 2)
        return max(requested, min(room, runawayCap))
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
        case .truncated:
            return .responseTruncated
        }
    }

    private static func outcomeLabel(for error: AITransformError) -> String {
        switch error {
        case .unavailable: return "unavailable"
        case .busy: return "busy"
        case .emptyInput: return "emptyInput"
        case .missingInstructions: return "missingInstructions"
        case .inputTooLarge: return "inputTooLarge"
        case .guardrailViolation: return "guardrailViolation"
        case .exceededContextWindowSize: return "exceededContextWindowSize"
        case .rateLimited: return "rateLimited"
        case .unsupportedLanguageOrLocale: return "unsupportedLanguageOrLocale"
        case .assetsUnavailable: return "assetsUnavailable"
        case .decodingFailure: return "decodingFailure"
        case .responseTruncated: return "responseTruncated"
        case .refusal: return "refusal"
        case .concurrentRequests: return "concurrentRequests"
        case .unsupportedGuide: return "unsupportedGuide"
        case .languageDrift: return "languageDrift"
        case .unexpectedRewrite: return "unexpectedRewrite"
        case .promptEcho: return "promptEcho"
        case .localEndpointInvalid: return "localEndpointInvalid"
        case .localServerUnreachable: return "localServerUnreachable"
        case .localResponseTooLarge: return "localResponseTooLarge"
        case .cloudConsentRequired: return "cloudConsentRequired"
        case .cloudAPIKeyMissing: return "cloudAPIKeyMissing"
        case .cloudKeychainUnavailable: return "cloudKeychainUnavailable"
        case .cloudAuthenticationFailed: return "cloudAuthenticationFailed"
        case .cloudQuotaExhausted: return "cloudQuotaExhausted"
        case .cloudRequestTimedOut: return "cloudRequestTimedOut"
        case .cloudProviderUnreachable: return "cloudProviderUnreachable"
        case .cloudResponseTooLarge: return "cloudResponseTooLarge"
        case .egressBlocked(let reason): return "egressBlocked.\(reason.rawValue)"
        case .deferredBySystem: return "deferredBySystem"
        case .discarded: return "discarded"
        case .unknown: return "unknown"
        }
    }
}

/// Keeps chat markers in user text, such as `<|im_end|>`, from being tokenized as control tokens
/// by separating `<` and `|` with word joiners that are removed again from the answer.
private struct ChatMarkerEscaping {
    private static let marker = "<|"
    private let escapedMarker: String

    /// Uses more joiners than any `<`…`|` already in `texts`, so restoring the answer never
    /// touches a joiner the user wrote.
    init(avoiding texts: [String]) {
        var joiners = "\u{2060}"
        while texts.contains(where: { $0.range(of: "<\(joiners)|", options: .literal) != nil }) {
            joiners += "\u{2060}"
        }
        escapedMarker = "<\(joiners)|"
    }

    // `.literal`, because the default comparison may ignore the zero-width joiner.
    func escaped(_ text: String) -> String {
        text.replacingOccurrences(of: Self.marker, with: escapedMarker, options: .literal)
    }

    func restored(_ text: String) -> String {
        text.replacingOccurrences(of: escapedMarker, with: Self.marker, options: .literal)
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

private final class MetricsBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored = AITransformPipeline.ExecutionMetrics()

    var value: AITransformPipeline.ExecutionMetrics {
        lock.withLock { stored }
    }

    func store(_ metrics: AITransformPipeline.ExecutionMetrics) {
        lock.withLock { stored = metrics }
    }
}
