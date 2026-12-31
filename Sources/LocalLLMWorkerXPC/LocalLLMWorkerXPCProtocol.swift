import Foundation
import LocalLLMRuntime

/// Constants shared between DevType's host process and the isolated XPC LLM worker.
public enum LocalLLMWorkerXPCConstants {
    /// Bundle and XPC service identifier for the offline embedded LLM worker.
    public static let serviceName = "com.devtype.llm-worker"
}

/// Callback interface exported by the host process so the XPC worker can stream decoded
/// UTF-8 token pieces back incrementally during generation.
@objc public protocol LocalLLMWorkerClientProtocol {
    func receiveTokenPiece(_ piece: String, requestID: String)
}

/// XPC RPC interface exposed by `com.devtype.llm-worker`.
///
/// All parameter and reply types use Foundation/Objective-C primitives so `NSXPCConnection`
/// bridges calls across process boundaries without custom `NSSecureCoding` registration.
@objc public protocol LocalLLMWorkerServiceProtocol {
    func checkLibraryAvailability(withReply reply: @escaping (Bool) -> Void)

    func loadModel(
        atPath path: String,
        expectedByteCount: Int64,
        expectedSHA256: String,
        contextSize: Int,
        withReply reply: @escaping (Int, Int, Int64, String?) -> Void
    )

    func generate(
        requestID: String,
        prompt: String,
        temperature: Double,
        maxTokens: Int,
        seed: UInt32,
        withReply reply: @escaping (String?, Int64, Int, String?) -> Void
    )

    func cancelGeneration(requestID: String, withReply reply: @escaping () -> Void)

    func unloadModel(withReply reply: @escaping (Int64) -> Void)

    func resourceSnapshot(
        withReply reply: @escaping (Int32, Int64, Int64, Int64, Int64, Int, Bool, Int, String?) -> Void
    )
}

/// Stable string wire codes for `LocalLLMRuntimeError` across XPC boundaries.
public enum LocalLLMWorkerErrorCode {
    public static let libraryUnavailable = "libraryUnavailable"
    public static let invalidModelFile = "invalidModelFile"
    public static let loadFailed = "loadFailed"
    public static let notLoaded = "notLoaded"
    public static let generationFailed = "generationFailed"
    public static let truncated = "truncated"
    public static let cancelled = "cancelled"

    public static func wireCode(for error: Error) -> String {
        if error is CancellationError {
            return cancelled
        }
        guard let runtimeError = error as? LocalLLMRuntimeError else {
            return generationFailed
        }
        switch runtimeError {
        case .libraryUnavailable:
            return libraryUnavailable
        case .invalidModelFile:
            return invalidModelFile
        case .loadFailed:
            return loadFailed
        case .notLoaded:
            return notLoaded
        case .generationFailed:
            return generationFailed
        case .truncated:
            return truncated
        case .cancelled:
            return cancelled
        }
    }

    public static func runtimeError(from wireCode: String) -> LocalLLMRuntimeError {
        switch wireCode {
        case libraryUnavailable:
            return .libraryUnavailable
        case invalidModelFile:
            return .invalidModelFile
        case loadFailed:
            return .loadFailed
        case notLoaded:
            return .notLoaded
        case truncated:
            return .truncated
        case cancelled:
            return .cancelled
        default:
            return .generationFailed
        }
    }
}
