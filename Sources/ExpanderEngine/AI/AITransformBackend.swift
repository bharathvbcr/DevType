import Foundation

/// Whether an AI transform backend executes strictly on-device or sends payloads to a remote cloud.
public enum AIDataLocality: String, Equatable, Sendable, CaseIterable {
    case onDevice
    case cloud
}

/// Unified AI text-transform backend contract shared by Apple Foundation Models (macOS 26+),
/// embedded in-process local LLMs (macOS 14+), local loopback HTTP LLM servers (macOS 14+),
/// and optional cloud backends.
public protocol AITransformBackend: Sendable {
    var backendID: String { get }
    var dataLocality: AIDataLocality { get }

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
    var dataLocality: AIDataLocality { .onDevice }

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
