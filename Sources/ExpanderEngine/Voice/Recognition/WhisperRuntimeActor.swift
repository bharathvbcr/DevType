import Darwin
import Foundation
#if canImport(whisper)
import whisper
#endif

/// Segment decoded by the embedded `whisper.cpp` runtime.
public struct WhisperInferenceSegment: Equatable, Sendable {
    public let startSeconds: Double
    public let durationSeconds: Double
    public let text: String

    public init(startSeconds: Double, durationSeconds: Double, text: String) {
        self.startSeconds = startSeconds
        self.durationSeconds = durationSeconds
        self.text = text
    }
}

/// Complete transcription result returned by `WhisperRuntimeActor`.
public struct WhisperInferenceResult: Equatable, Sendable {
    public let text: String
    public let segments: [WhisperInferenceSegment]
    public let detectedLanguage: String?

    public init(
        text: String,
        segments: [WhisperInferenceSegment],
        detectedLanguage: String?
    ) {
        self.text = text
        self.segments = segments
        self.detectedLanguage = detectedLanguage
    }
}

/// Parameters forwarded to `whisper_full`.
public struct WhisperInferenceParameters: Equatable, Sendable {
    public let language: String
    public let initialPrompt: String?
    public let threadCount: Int32

    public init(
        language: String,
        initialPrompt: String? = nil,
        threadCount: Int32 = WhisperRuntimeActor.recommendedThreadCount()
    ) {
        self.language = language
        self.initialPrompt = initialPrompt
        self.threadCount = threadCount
    }
}

/// Typed failure surfaced by `WhisperRuntimeActor` during model verification, load, or inference.
public enum WhisperRuntimeError: Error, Equatable, Sendable {
    case unsupportedModel(String)
    case modelMissing(path: String)
    case modelUnreadable(path: String)
    case modelWrongSize(path: String, expected: Int, actual: UInt64)
    case modelDigestMismatch(path: String)
    case modelChangedDuringVerification(path: String)
    case insufficientMemory(requiredBytes: UInt64, availableBytes: UInt64)
    case runtimeUnavailable
    case loadFailed(model: String)
    case inferenceFailed(code: Int32)
    case cancelled
}

/// Opaque handle to an initialized `whisper_context` (or synthetic handle in unit tests).
final class WhisperContextHandle: @unchecked Sendable {
    let rawPointer: OpaquePointer?
    let token: Int

    init(pointer: OpaquePointer) {
        self.rawPointer = pointer
        self.token = 0
    }

    init(testingToken: Int) {
        self.rawPointer = nil
        self.token = testingToken
    }
}

/// Abstraction over the C `whisper.cpp` API so `WhisperRuntimeActor` lifecycle, verification,
/// RAM checks, idle timeout, and memory-pressure eviction can be unit-tested deterministically.
protocol WhisperInferenceBackend: Sendable {
    func loadContext(modelPath: String) throws -> WhisperContextHandle
    func transcribe(
        handle: WhisperContextHandle,
        samples: [Float],
        parameters: WhisperInferenceParameters,
        isCancelled: @escaping @Sendable () -> Bool
    ) throws -> WhisperInferenceResult
    func freeContext(_ handle: WhisperContextHandle)
}

private final class WhisperAbortContext: @unchecked Sendable {
    let isCancelled: @Sendable () -> Bool

    init(isCancelled: @escaping @Sendable () -> Bool) {
        self.isCancelled = isCancelled
    }
}

func whisperAbortCallback(_ userData: UnsafeMutableRawPointer?) -> Bool {
    guard let userData else { return false }
    let box = Unmanaged<WhisperAbortContext>.fromOpaque(userData).takeUnretainedValue()
    return box.isCancelled()
}

/// Production backend backed by the pinned `whisper.xcframework` C API.
struct WhisperCppCBackend: WhisperInferenceBackend {
    static func withAbortCallbackUserData<Result>(
        isCancelled: @escaping @Sendable () -> Bool,
        _ body: (UnsafeMutableRawPointer) throws -> Result
    ) rethrows -> Result {
        let abortBox = WhisperAbortContext(isCancelled: isCancelled)
        return try withExtendedLifetime(abortBox) {
            let abortPointer = Unmanaged.passUnretained(abortBox).toOpaque()
            return try body(abortPointer)
        }
    }

    func loadContext(modelPath: String) throws -> WhisperContextHandle {
        #if canImport(whisper)
        var contextParams = whisper_context_default_params()
        contextParams.use_gpu = true
        contextParams.flash_attn = true

        guard let ctx = modelPath.withCString({ cPath in
            whisper_init_from_file_with_params(cPath, contextParams)
        }) else {
            throw WhisperRuntimeError.loadFailed(model: URL(fileURLWithPath: modelPath).lastPathComponent)
        }
        return WhisperContextHandle(pointer: ctx)
        #else
        throw WhisperRuntimeError.runtimeUnavailable
        #endif
    }

    func transcribe(
        handle: WhisperContextHandle,
        samples: [Float],
        parameters: WhisperInferenceParameters,
        isCancelled: @escaping @Sendable () -> Bool
    ) throws -> WhisperInferenceResult {
        #if canImport(whisper)
        guard let ctx = handle.rawPointer else {
            throw WhisperRuntimeError.runtimeUnavailable
        }
        guard !samples.isEmpty else {
            return WhisperInferenceResult(text: "", segments: [], detectedLanguage: nil)
        }
        if isCancelled() {
            throw WhisperRuntimeError.cancelled
        }

        var params = whisper_full_default_params(WHISPER_SAMPLING_GREEDY)
        params.n_threads = max(1, parameters.threadCount)
        params.translate = false
        params.no_context = true
        params.no_timestamps = false
        params.single_segment = false
        params.print_special = false
        params.print_progress = false
        params.print_realtime = false
        params.print_timestamps = false
        params.detect_language = false
        params.temperature = 0.0
        params.abort_callback = whisperAbortCallback

        let status: Int32 = Self.withAbortCallbackUserData(isCancelled: isCancelled) { abortPointer in
            params.abort_callback_user_data = abortPointer
            return parameters.language.withCString { cLanguage in
                params.language = cLanguage
                if let prompt = parameters.initialPrompt, !prompt.isEmpty {
                    return prompt.withCString { cPrompt in
                        params.initial_prompt = cPrompt
                        return samples.withUnsafeBufferPointer { buffer in
                            guard let base = buffer.baseAddress else { return Int32(0) }
                            return whisper_full(ctx, params, base, Int32(buffer.count))
                        }
                    }
                }
                return samples.withUnsafeBufferPointer { buffer in
                    guard let base = buffer.baseAddress else { return Int32(0) }
                    return whisper_full(ctx, params, base, Int32(buffer.count))
                }
            }
        }

        if isCancelled() {
            throw WhisperRuntimeError.cancelled
        }
        guard status == 0 else {
            throw WhisperRuntimeError.inferenceFailed(code: status)
        }

        let segmentCount = Int(whisper_full_n_segments(ctx))
        var segments: [WhisperInferenceSegment] = []
        segments.reserveCapacity(max(0, segmentCount))
        var combinedParts: [String] = []
        combinedParts.reserveCapacity(max(0, segmentCount))

        for index in 0..<segmentCount {
            guard let cText = whisper_full_get_segment_text(ctx, Int32(index)) else { continue }
            let segmentText = String(cString: cText).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !segmentText.isEmpty else { continue }
            let t0Centiseconds = whisper_full_get_segment_t0(ctx, Int32(index))
            let t1Centiseconds = whisper_full_get_segment_t1(ctx, Int32(index))
            let startSeconds = max(0, Double(t0Centiseconds) / 100.0)
            let endSeconds = max(startSeconds, Double(t1Centiseconds) / 100.0)
            segments.append(
                WhisperInferenceSegment(
                    startSeconds: startSeconds,
                    durationSeconds: max(0, endSeconds - startSeconds),
                    text: segmentText
                )
            )
            combinedParts.append(segmentText)
        }

        let langID = whisper_full_lang_id(ctx)
        let detectedLanguage: String?
        if langID >= 0, let cLang = whisper_lang_str(langID) {
            detectedLanguage = String(cString: cLang)
        } else {
            detectedLanguage = nil
        }

        let fullText = combinedParts
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return WhisperInferenceResult(
            text: fullText,
            segments: segments,
            detectedLanguage: detectedLanguage
        )
        #else
        throw WhisperRuntimeError.runtimeUnavailable
        #endif
    }

    func freeContext(_ handle: WhisperContextHandle) {
        #if canImport(whisper)
        if let ctx = handle.rawPointer {
            whisper_free(ctx)
        }
        #endif
    }
}

private final class AtomicCancellationFlag: @unchecked Sendable {
    private let lock = UnfairLock()
    private var cancelled = false

    func cancel() {
        lock.withLock { cancelled = true }
    }

    var isCancelled: Bool {
        lock.withLock { cancelled }
    }
}

/// Thread-safe actor owning the embedded `whisper.cpp` context lifecycle.
///
/// Key guarantees:
/// - All C `whisper_init_from_file_with_params`, `whisper_full`, and `whisper_free` calls
///   execute on a dedicated serial background `DispatchQueue` — never on the main actor or
///   Swift's cooperative thread pool.
/// - Every GGML model file is verified with `WhisperModelDownloadPolicy` (regular file,
///   exact byte length, SHA-256, and unchanged inode immediately before loading).
/// - Available system RAM is checked before loading large models so the app fails cleanly
///   instead of triggering jetsam/OOM.
/// - Loaded contexts are automatically unloaded after `idleTimeoutSeconds` of inactivity and
///   evicted immediately upon macOS memory-pressure warnings (or right after an in-flight
///   inference completes).
public actor WhisperRuntimeActor {
    public static let shared = WhisperRuntimeActor()

    /// Default idle duration after which a loaded GGML context is unloaded from RAM.
    public static let defaultIdleTimeoutSeconds: TimeInterval = 300

    private let backend: any WhisperInferenceBackend
    private let modelDirectory: URL
    private let artifactProvider: @Sendable (String) -> WhisperModelDownloadPolicy.Artifact?
    private let minimumRAMProvider: @Sendable (String) -> UInt64
    private let availableMemoryProvider: @Sendable () -> UInt64
    private let idleTimeoutSeconds: TimeInterval
    private let inferenceQueue: DispatchQueue
    private let memoryPressureSource: DispatchSourceMemoryPressure?

    private var loadedModelID: String?
    private var loadedVerifiedModel: WhisperVerifiedModel?
    private var loadedHandle: WhisperContextHandle?
    /// Inferences currently holding the resident context (a counter: overlapping sessions each hold it).
    private var activeInferenceCount = 0
    private var pendingEvictionAfterInference = false
    /// The single in-flight model load. `ensureLoadedContext` suspends (verification, load), so
    /// without this two overlapping callers could each load a context and the second would
    /// overwrite `loadedHandle` without freeing the first.
    private var inFlightLoad: (modelID: String, sequence: UInt64, task: Task<WhisperContextHandle, Error>)?
    private var loadSequence: UInt64 = 0
    private var idleUnloadTask: Task<Void, Never>?
    private var activeCancellationFlags: [VoiceSessionID: AtomicCancellationFlag] = [:]

    public init() {
        self.backend = WhisperCppCBackend()
        self.modelDirectory = WhisperServerSetup.suggestedModelDirectoryURL
        self.artifactProvider = { WhisperModelDownloadPolicy.artifact(for: $0) }
        self.minimumRAMProvider = { modelID in
            WhisperModelCatalog.descriptor(for: modelID)?.minimumAvailableRAMBytes
                ?? (768 * 1_024 * 1_024)
        }
        self.availableMemoryProvider = { Self.currentAvailableMemoryBytes() }
        self.idleTimeoutSeconds = Self.defaultIdleTimeoutSeconds
        self.inferenceQueue = DispatchQueue(
            label: "com.devtype.whisper.inference",
            qos: .userInitiated
        )
        let pressureQueue = DispatchQueue(
            label: "com.devtype.whisper.memory-pressure",
            qos: .utility
        )
        let source = DispatchSource.makeMemoryPressureSource(
            eventMask: [.warning, .critical],
            queue: pressureQueue
        )
        self.memoryPressureSource = source
        source.setEventHandler { [weak self] in
            guard let self else { return }
            Task {
                await self.handleMemoryPressure()
            }
        }
        source.resume()
    }

    init(
        backend: any WhisperInferenceBackend,
        modelDirectory: URL,
        artifactProvider: @escaping @Sendable (String) -> WhisperModelDownloadPolicy.Artifact?,
        minimumRAMProvider: @escaping @Sendable (String) -> UInt64,
        availableMemoryProvider: @escaping @Sendable () -> UInt64,
        idleTimeoutSeconds: TimeInterval = WhisperRuntimeActor.defaultIdleTimeoutSeconds,
        installMemoryPressureSource: Bool = false
    ) {
        self.backend = backend
        self.modelDirectory = modelDirectory
        self.artifactProvider = artifactProvider
        self.minimumRAMProvider = minimumRAMProvider
        self.availableMemoryProvider = availableMemoryProvider
        self.idleTimeoutSeconds = idleTimeoutSeconds
        self.inferenceQueue = DispatchQueue(
            label: "com.devtype.whisper.inference.test",
            qos: .userInitiated
        )
        if installMemoryPressureSource {
            let pressureQueue = DispatchQueue(
                label: "com.devtype.whisper.memory-pressure.test",
                qos: .utility
            )
            let source = DispatchSource.makeMemoryPressureSource(
                eventMask: [.warning, .critical],
                queue: pressureQueue
            )
            self.memoryPressureSource = source
            source.setEventHandler { [weak self] in
                guard let self else { return }
                Task {
                    await self.handleMemoryPressure()
                }
            }
            source.resume()
        } else {
            self.memoryPressureSource = nil
        }
    }

    deinit {
        idleUnloadTask?.cancel()
        memoryPressureSource?.cancel()
        if let handle = loadedHandle {
            backend.freeContext(handle)
        }
    }

    /// Currently resident GGML model identifier, if any.
    public var loadedModelIdentifier: String? {
        loadedModelID
    }

    /// Runs speech-to-text inference on 16 kHz mono Float32 PCM samples.
    public func transcribe(
        sessionID: VoiceSessionID,
        modelID: String,
        samples: [Float],
        language: String = "auto",
        initialPrompt: String? = nil
    ) async throws -> WhisperInferenceResult {
        cancelIdleUnloadTimer()

        let cancellationFlag = AtomicCancellationFlag()
        activeCancellationFlags[sessionID] = cancellationFlag
        defer {
            activeCancellationFlags.removeValue(forKey: sessionID)
        }

        if Task.isCancelled || cancellationFlag.isCancelled {
            throw WhisperRuntimeError.cancelled
        }

        activeInferenceCount += 1
        defer { endInference() }

        let handle = try await ensureLoadedContext(
            modelID: modelID,
            cancellationFlag: cancellationFlag
        )

        if Task.isCancelled || cancellationFlag.isCancelled {
            throw WhisperRuntimeError.cancelled
        }

        let parameters = WhisperInferenceParameters(
            language: language,
            initialPrompt: initialPrompt,
            threadCount: Self.recommendedThreadCount()
        )
        let backend = self.backend
        return try await runOnInferenceQueue {
            try backend.transcribe(
                handle: handle,
                samples: samples,
                parameters: parameters,
                isCancelled: { cancellationFlag.isCancelled }
            )
        }
    }

    /// Signals an active transcription session to abort at the next `whisper_full` check.
    public func cancel(sessionID: VoiceSessionID) {
        activeCancellationFlags[sessionID]?.cancel()
    }

    /// Releases any resident Whisper context from memory. If an inference is currently
    /// running, eviction is deferred until that inference returns.
    public func unloadModel() {
        cancelIdleUnloadTimer()
        if activeInferenceCount > 0 || inFlightLoad != nil {
            // Honoured when the last inference holding the context (or the load about to be
            // used) finishes; see `endInference()`.
            pendingEvictionAfterInference = true
            return
        }
        guard loadedHandle != nil else { return }
        releaseLoadedContextNow()
    }

    /// Drops one inference's hold on the resident context and honours a deferred eviction once
    /// nothing holds it any more.
    private func endInference() {
        activeInferenceCount = max(0, activeInferenceCount - 1)
        guard activeInferenceCount == 0 else { return }
        if pendingEvictionAfterInference {
            pendingEvictionAfterInference = false
            releaseLoadedContextNow()
        } else {
            scheduleIdleUnloadTimer()
        }
    }

    /// Evicts the resident model in response to macOS memory pressure.
    public func handleMemoryPressure() {
        guard loadedHandle != nil else { return }
        DevTypeLog.voice.info("[Voice] memory pressure received; evicting resident Whisper model")
        unloadModel()
    }

    // MARK: - Loading & Verification

    private func ensureLoadedContext(
        modelID: String,
        cancellationFlag: AtomicCancellationFlag
    ) async throws -> WhisperContextHandle {
        guard let artifact = artifactProvider(modelID) else {
            throw WhisperRuntimeError.unsupportedModel(modelID)
        }

        while true {
            if loadedModelID == modelID,
               let handle = loadedHandle,
               let verified = loadedVerifiedModel,
               WhisperModelDownloadPolicy.isStillCurrent(verified) {
                return handle
            }
            if let inFlight = inFlightLoad {
                // Another caller is loading. Wait for it, then re-evaluate: the same model is then
                // resident, or this caller starts its own load once the other one has installed.
                do {
                    _ = try await inFlight.task.value
                } catch {
                    if inFlight.modelID == modelID, (error as? WhisperRuntimeError) != .cancelled {
                        throw error
                    }
                }
                if Task.isCancelled || cancellationFlag.isCancelled {
                    throw WhisperRuntimeError.cancelled
                }
                continue
            }

            loadSequence &+= 1
            let sequence = loadSequence
            // The load clears its own slot, on this actor, before its task completes. Clearing it from
            // the caller after `task.value` returned was not enough: awaiting an already-completed task
            // does not suspend, so a waiter for another model that resumed first found the finished
            // load still in flight, looped above without ever yielding the actor, and the caller whose
            // cleanup would have broken the loop could never run (a spinning, permanent hang).
            let task = Task<WhisperContextHandle, Error> {
                defer { self.finishInFlightLoad(sequence: sequence) }
                return try await self.loadContext(modelID: modelID, artifact: artifact, cancellationFlag: cancellationFlag)
            }
            inFlightLoad = (modelID, sequence, task)
            _ = try await task.value
            if Task.isCancelled || cancellationFlag.isCancelled {
                throw WhisperRuntimeError.cancelled
            }
        }
    }

    private func finishInFlightLoad(sequence: UInt64) {
        if inFlightLoad?.sequence == sequence {
            inFlightLoad = nil
        }
    }

    private func loadContext(
        modelID: String,
        artifact: WhisperModelDownloadPolicy.Artifact,
        cancellationFlag: AtomicCancellationFlag
    ) async throws -> WhisperContextHandle {
        // Release any previous model before checking available RAM for the new model. This is
        // safe while another inference still holds it: frees run on the serial inference queue,
        // behind any inference already enqueued with that handle.
        releaseLoadedContextNow()

        let requiredRAM = minimumRAMProvider(modelID)
        let availableRAM = availableMemoryProvider()
        guard availableRAM >= requiredRAM else {
            throw WhisperRuntimeError.insufficientMemory(
                requiredBytes: requiredRAM,
                availableBytes: availableRAM
            )
        }

        let fileURL = modelDirectory.appendingPathComponent(WhisperServerSetup.modelFilename(modelID))
        let status: WhisperModelStatus = try await runOnInferenceQueue {
            try WhisperModelDownloadPolicy.modelStatus(
                fileAt: fileURL,
                artifact: artifact,
                cancellationCheck: {
                    if cancellationFlag.isCancelled {
                        throw CancellationError()
                    }
                }
            )
        }

        if Task.isCancelled || cancellationFlag.isCancelled {
            throw WhisperRuntimeError.cancelled
        }

        let verified: WhisperVerifiedModel
        switch status {
        case .unsupportedModel:
            throw WhisperRuntimeError.unsupportedModel(modelID)
        case .missing:
            throw WhisperRuntimeError.modelMissing(path: fileURL.path)
        case .unreadable:
            throw WhisperRuntimeError.modelUnreadable(path: fileURL.path)
        case .wrongSize(let expected, let actual):
            throw WhisperRuntimeError.modelWrongSize(
                path: fileURL.path,
                expected: expected,
                actual: actual
            )
        case .digestMismatch:
            throw WhisperRuntimeError.modelDigestMismatch(path: fileURL.path)
        case .changedDuringVerification:
            throw WhisperRuntimeError.modelChangedDuringVerification(path: fileURL.path)
        case .verified(let verifiedModel):
            verified = verifiedModel
        }

        // Re-check inode identity immediately before handing the path to C `whisper_init_from_file_with_params`.
        guard WhisperModelDownloadPolicy.isStillCurrent(verified) else {
            throw WhisperRuntimeError.modelChangedDuringVerification(path: fileURL.path)
        }

        let backend = self.backend
        let handle = try await runOnInferenceQueue {
            try backend.loadContext(modelPath: verified.fileURL.path)
        }

        // Loads are serialized, but never let an overwrite leak a resident context.
        if loadedHandle != nil {
            releaseLoadedContextNow()
        }
        loadedModelID = modelID
        loadedVerifiedModel = verified
        loadedHandle = handle
        DevTypeLog.voice.info("[Voice] loaded embedded Whisper model \(modelID)")
        return handle
    }

    private func releaseLoadedContextNow() {
        guard let handle = loadedHandle else {
            loadedModelID = nil
            loadedVerifiedModel = nil
            return
        }
        let previousModel = loadedModelID ?? "unknown"
        loadedHandle = nil
        loadedModelID = nil
        loadedVerifiedModel = nil
        let backend = self.backend
        inferenceQueue.async {
            backend.freeContext(handle)
        }
        DevTypeLog.voice.info("[Voice] unloaded embedded Whisper model \(previousModel)")
    }

    private func cancelIdleUnloadTimer() {
        idleUnloadTask?.cancel()
        idleUnloadTask = nil
    }

    private func scheduleIdleUnloadTimer() {
        cancelIdleUnloadTimer()
        guard idleTimeoutSeconds > 0, loadedHandle != nil else { return }
        let delayNanoseconds = UInt64(max(0.01, idleTimeoutSeconds) * 1_000_000_000)
        idleUnloadTask = Task { [weak self] in
            do {
                try await Task.sleep(nanoseconds: delayNanoseconds)
            } catch {
                return
            }
            await self?.unloadModel()
        }
    }

    private func runOnInferenceQueue<T: Sendable>(
        _ work: @escaping @Sendable () throws -> T
    ) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            inferenceQueue.async {
                do {
                    continuation.resume(returning: try work())
                } catch is CancellationError {
                    continuation.resume(throwing: WhisperRuntimeError.cancelled)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    /// Computes a conservative thread count for CPU fallback / encoder work without saturating the UI.
    public static func recommendedThreadCount() -> Int32 {
        let cores = ProcessInfo.processInfo.activeProcessorCount
        return Int32(max(1, min(8, cores - 1)))
    }

    /// Estimates available system memory (free + inactive + purgeable pages) via Mach `host_statistics64`.
    public static func currentAvailableMemoryBytes() -> UInt64 {
        var vmStats = vm_statistics64()
        var count = mach_msg_type_number_t(
            MemoryLayout<vm_statistics64_data_t>.stride / MemoryLayout<integer_t>.stride
        )
        let hostPort = mach_host_self()
        let result = withUnsafeMutablePointer(to: &vmStats) { statsPtr in
            statsPtr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                host_statistics64(hostPort, HOST_VM_INFO64, intPtr, &count)
            }
        }
        guard result == KERN_SUCCESS else {
            return ProcessInfo.processInfo.physicalMemory / 2
        }
        let pageSize = UInt64(vm_kernel_page_size)
        let availablePages = UInt64(vmStats.free_count)
            + UInt64(vmStats.inactive_count)
            + UInt64(vmStats.purgeable_count)
        return availablePages &* pageSize
    }
}
