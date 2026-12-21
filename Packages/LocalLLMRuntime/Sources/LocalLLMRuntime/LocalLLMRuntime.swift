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

/// A structured chat turn passed to the loaded GGUF model's embedded chat template.
public struct LocalLLMChatMessage: Equatable, Sendable {
    public let role: String
    public let content: String

    public init(role: String, content: String) {
        self.role = role
        self.content = content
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
    func formatChatPrompt(
        systemInstructions: String,
        userPrompt: String
    ) async -> String?
    func generate(
        prompt: String,
        config: LocalLLMGenerationConfig,
        onToken: @escaping @Sendable (String) -> Void
    ) async throws -> String
}

public extension LocalLLMRuntimeEngine {
    func formatChatPrompt(
        systemInstructions _: String,
        userPrompt _: String
    ) async -> String? {
        nil
    }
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

    public func formatChatPrompt(
        systemInstructions: String,
        userPrompt: String
    ) async -> String? {
        await formatChat(
            messages: [
                LocalLLMChatMessage(role: "system", content: systemInstructions),
                LocalLLMChatMessage(role: "user", content: userPrompt)
            ],
            addGenerationPrompt: true
        )
    }

    public func formatChat(
        messages: [LocalLLMChatMessage],
        addGenerationPrompt: Bool = true
    ) async -> String? {
        guard !messages.isEmpty else { return nil }
        return lock.withLock {
            guard let handle else { return nil }

            var allocatedPointers: [UnsafeMutablePointer<CChar>] = []
            allocatedPointers.reserveCapacity(messages.count * 2)
            defer {
                for pointer in allocatedPointers {
                    free(pointer)
                }
            }

            var cMessages: [local_llm_chat_message] = []
            cMessages.reserveCapacity(messages.count)
            for message in messages {
                guard let rolePtr = strdup(message.role),
                      let contentPtr = strdup(message.content) else {
                    return nil
                }
                allocatedPointers.append(rolePtr)
                allocatedPointers.append(contentPtr)
                cMessages.append(
                    local_llm_chat_message(
                        role: UnsafePointer(rolePtr),
                        content: UnsafePointer(contentPtr)
                    )
                )
            }

            var requiredLength = 0
            let probeStatus = cMessages.withUnsafeBufferPointer { buffer in
                local_llm_format_chat(
                    handle,
                    buffer.baseAddress,
                    buffer.count,
                    addGenerationPrompt,
                    nil,
                    0,
                    &requiredLength
                )
            }
            guard probeStatus == LOCAL_LLM_STATUS_OK, requiredLength > 0 else {
                return nil
            }

            var outputBuffer = [CChar](repeating: 0, count: requiredLength + 1)
            var writtenLength = 0
            let formatStatus = cMessages.withUnsafeBufferPointer { buffer in
                outputBuffer.withUnsafeMutableBufferPointer { outBuf in
                    local_llm_format_chat(
                        handle,
                        buffer.baseAddress,
                        buffer.count,
                        addGenerationPrompt,
                        outBuf.baseAddress,
                        outBuf.count,
                        &writtenLength
                    )
                }
            }
            guard formatStatus == LOCAL_LLM_STATUS_OK else {
                return nil
            }
            let clampedLength = min(writtenLength, requiredLength)
            let bytes = outputBuffer.prefix(clampedLength).map { UInt8(bitPattern: $0) }
            return String(bytes: bytes, encoding: .utf8)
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
                    max_tokens: Int32(max(1, min(config.maxTokens, 8_192))),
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
