import CLocalLLMRuntime
import Foundation

/// Configuration for a single in-process text generation request.
public struct LocalLLMGenerationConfig: Equatable, Sendable {
    public let temperature: Double
    public let maxTokens: Int
    public let seed: UInt32

    public init(
        temperature: Double = 0.2,
        maxTokens: Int = 512,
        seed: UInt32 = 1
    ) {
        self.temperature = temperature
        self.maxTokens = maxTokens
        self.seed = seed
    }
}

/// Errors thrown by the in-process local LLM runtime.
public enum LocalLLMRuntimeError: Error, Equatable, Sendable {
    case libraryUnavailable
    case invalidModelFile
    case loadFailed
    case notLoaded
    case generationFailed
    case cancelled
}

/// Metadata parsed from a GGUF model header without loading weights.
public struct LocalLLMGGUFMetadata: Equatable, Sendable {
    public let version: UInt32
    public let tensorCount: UInt64
    public let metadataKVCount: UInt64

    public init(version: UInt32, tensorCount: UInt64, metadataKVCount: UInt64) {
        self.version = version
        self.tensorCount = tensorCount
        self.metadataKVCount = metadataKVCount
    }
}

/// Pluggable in-process inference engine contract so production uses `LlamaCppLocalLLMRuntime`
/// and unit tests can supply deterministic fake engines without multi-gigabyte model files.
public protocol LocalLLMRuntimeEngine: Sendable {
    func isLibraryAvailable() -> Bool
    func isLoaded() async -> Bool
    func loadedModelPath() async -> String?
    func contextSize() async -> Int
    func loadModel(at path: URL, contextSize: Int) async throws
    func unloadModel() async
    func generate(
        prompt: String,
        config: LocalLLMGenerationConfig,
        onToken: @escaping @Sendable (String) -> Void
    ) async throws -> String
}

/// In-process `llama.cpp` runtime backed by `CLocalLLMRuntime`.
public final class LlamaCppLocalLLMRuntime: LocalLLMRuntimeEngine, @unchecked Sendable {
    private let lock = NSLock()
    private var handle: OpaquePointer?
    private var currentPath: String?
    private var currentContextSize: Int = 0

    public init() {
        self.handle = local_llm_create()
    }

    deinit {
        if let handle {
            local_llm_destroy(handle)
        }
    }

    public static func inspectGGUF(at url: URL) throws -> LocalLLMGGUFMetadata {
        var info = local_llm_gguf_info(version: 0, tensor_count: 0, metadata_kv_count: 0)
        let status = url.path.withCString { cPath in
            local_llm_inspect_gguf(cPath, &info)
        }
        guard status == LOCAL_LLM_STATUS_OK else {
            throw LocalLLMRuntimeError.invalidModelFile
        }
        return LocalLLMGGUFMetadata(
            version: info.version,
            tensorCount: info.tensor_count,
            metadataKVCount: info.metadata_kv_count
        )
    }

    public func isLibraryAvailable() -> Bool {
        local_llm_is_library_available()
    }

    public func isLoaded() async -> Bool {
        lock.withLock {
            guard let handle else { return false }
            return local_llm_is_loaded(handle)
        }
    }

    public func loadedModelPath() async -> String? {
        lock.withLock { currentPath }
    }

    public func contextSize() async -> Int {
        lock.withLock { currentContextSize }
    }

    public func loadModel(at path: URL, contextSize: Int) async throws {
        try Task.checkCancellation()
        let modelPath = path.path
        let clampedContext = Int32(max(512, min(contextSize, 32_768)))

        try await Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            let status: local_llm_status = self.lock.withLock {
                guard let handle = self.handle else {
                    return LOCAL_LLM_STATUS_LOAD_FAILED
                }
                let result = modelPath.withCString { cPath in
                    local_llm_load_model(handle, cPath, clampedContext, 99)
                }
                if result == LOCAL_LLM_STATUS_OK {
                    self.currentPath = modelPath
                    self.currentContextSize = Int(local_llm_context_size(handle))
                }
                return result
            }
            if status != LOCAL_LLM_STATUS_OK {
                throw Self.mapStatus(status)
            }
        }.value
    }

    public func unloadModel() async {
        lock.withLock {
            if let handle {
                local_llm_unload_model(handle)
            }
            currentPath = nil
            currentContextSize = 0
        }
    }

    public func generate(
        prompt: String,
        config: LocalLLMGenerationConfig,
        onToken: @escaping @Sendable (String) -> Void
    ) async throws -> String {
        try Task.checkCancellation()

        final class CallbackBox: @unchecked Sendable {
            let onToken: @Sendable (String) -> Void
            let isCancelled: @Sendable () -> Bool
            var accumulated = ""

            init(
                onToken: @escaping @Sendable (String) -> Void,
                isCancelled: @escaping @Sendable () -> Bool
            ) {
                self.onToken = onToken
                self.isCancelled = isCancelled
            }
        }

        let cancelledFlag = CancellationFlag()

        return try await withTaskCancellationHandler {
            try await Task.detached(priority: .userInitiated) {
                let box = CallbackBox(
                    onToken: onToken,
                    isCancelled: { cancelledFlag.isCancelled || Task.isCancelled }
                )
                let unmanaged = Unmanaged.passRetained(box)
                defer { unmanaged.release() }

                let params = local_llm_generation_params(
                    temperature: Float(max(0.0, config.temperature)),
                    max_tokens: Int32(max(1, min(config.maxTokens, 8192))),
                    seed: config.seed,
                    threads: 0
                )

                let cCallback: local_llm_token_callback = { piecePtr, pieceLen, userData in
                    guard let userData else { return false }
                    let ctx = Unmanaged<CallbackBox>.fromOpaque(userData).takeUnretainedValue()
                    if ctx.isCancelled() {
                        return false
                    }
                    if let piecePtr, pieceLen > 0 {
                        let data = Data(bytes: piecePtr, count: pieceLen)
                        if let piece = String(data: data, encoding: .utf8), !piece.isEmpty {
                            ctx.accumulated += piece
                            ctx.onToken(piece)
                        }
                    }
                    return !ctx.isCancelled()
                }

                let status: local_llm_status = self.lock.withLock {
                    guard let handle = self.handle else {
                        return LOCAL_LLM_STATUS_NOT_LOADED
                    }
                    return prompt.withCString { cPrompt in
                        local_llm_generate(handle, cPrompt, params, cCallback, unmanaged.toOpaque())
                    }
                }

                if cancelledFlag.isCancelled || status == LOCAL_LLM_STATUS_CANCELLED {
                    throw CancellationError()
                }
                if status != LOCAL_LLM_STATUS_OK {
                    throw Self.mapStatus(status)
                }
                return box.accumulated
            }.value
        } onCancel: {
            cancelledFlag.cancel()
        }
    }

    private static func mapStatus(_ status: local_llm_status) -> LocalLLMRuntimeError {
        switch status {
        case LOCAL_LLM_STATUS_LIBRARY_UNAVAILABLE:
            return .libraryUnavailable
        case LOCAL_LLM_STATUS_INVALID_GGUF:
            return .invalidModelFile
        case LOCAL_LLM_STATUS_LOAD_FAILED:
            return .loadFailed
        case LOCAL_LLM_STATUS_NOT_LOADED:
            return .notLoaded
        case LOCAL_LLM_STATUS_CANCELLED:
            return .cancelled
        default:
            return .generationFailed
        }
    }
}

private final class CancellationFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    var isCancelled: Bool {
        lock.withLock { cancelled }
    }

    func cancel() {
        lock.withLock { cancelled = true }
    }
}
