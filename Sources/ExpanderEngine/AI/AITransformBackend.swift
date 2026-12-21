import Foundation

/// Unified AI text-transform backend contract shared by Apple Foundation Models (macOS 26+),
/// embedded in-process local LLMs (macOS 14+), and local loopback HTTP LLM servers (macOS 14+).
public protocol AITransformBackend: Sendable {
    var backendID: String { get }

    func availability() async -> AIModelAvailability

    func prewarm(
        kind: AITransformKind,
        customInstructions: String?
    ) async

    func transform(
        kind: AITransformKind,
        input: String,
        customInstructions: String?,
        after previous: AITransformDiscardHandle?,
        completionQueue: DispatchQueue,
        completion: @escaping @Sendable (Result<String, AITransformError>) -> Void
    ) -> AITransformDiscardHandle

    func transformStreaming(
        kind: AITransformKind,
        input: String,
        customInstructions: String?,
        after previous: AITransformDiscardHandle?,
        onPartial: (@Sendable (String?) -> Void)?,
        completionQueue: DispatchQueue,
        completion: @escaping @Sendable (Result<String, AITransformError>) -> Void
    ) -> AITransformDiscardHandle

    func transform(
        kind: AITransformKind,
        input: String,
        customInstructions: String?
    ) async -> Result<String, AITransformError>
}

public extension AITransformBackend {
    func prewarm(
        kind: AITransformKind = .proofread,
        customInstructions: String? = nil
    ) async {}

    func transform(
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
}
