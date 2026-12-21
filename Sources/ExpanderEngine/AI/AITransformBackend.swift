import Foundation

/// Execution locality declared by an `AITransformBackend`.
///
/// `AITransformRouter` enforces a fail-closed provenance gate using this value: personal
/// writing-style memory attaches only to `.verifiedLocal` backends and is stripped before
/// dispatching to any `.externalCloud` backend.
public enum AITransformBackendLocality: String, Sendable, Equatable {
    /// Verified on-device execution (Apple Foundation Models, embedded local LLM, or
    /// validated loopback HTTP server).
    case verifiedLocal
    /// External/cloud or unverified execution target. Never receives local style memory.
    case externalCloud
}

/// Unified AI text-transform backend contract shared by Apple Foundation Models (macOS 26+),
/// embedded in-process local LLMs (macOS 14+), and local loopback HTTP LLM servers (macOS 14+).
public protocol AITransformBackend: Sendable {
    var backendID: String { get }

    /// Fail-closed locality classification. Defaults to `.externalCloud` in the protocol
    /// extension so unverified or future cloud backends never receive local style context.
    var executionLocality: AITransformBackendLocality { get }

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

    func transformStreaming(
        kind: AITransformKind,
        input: String,
        customInstructions: String?,
        styleContext: String?,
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

    func transform(
        kind: AITransformKind,
        input: String,
        customInstructions: String?,
        styleContext: String?
    ) async -> Result<String, AITransformError>
}

public extension AITransformBackend {
    var executionLocality: AITransformBackendLocality { .externalCloud }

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

    func transformStreaming(
        kind: AITransformKind,
        input: String,
        customInstructions: String?,
        styleContext _: String?,
        after previous: AITransformDiscardHandle?,
        onPartial: (@Sendable (String?) -> Void)?,
        completionQueue: DispatchQueue,
        completion: @escaping @Sendable (Result<String, AITransformError>) -> Void
    ) -> AITransformDiscardHandle {
        transformStreaming(
            kind: kind,
            input: input,
            customInstructions: customInstructions,
            after: previous,
            onPartial: onPartial,
            completionQueue: completionQueue,
            completion: completion
        )
    }

    func transform(
        kind: AITransformKind,
        input: String,
        customInstructions: String?,
        styleContext _: String?
    ) async -> Result<String, AITransformError> {
        await transform(
            kind: kind,
            input: input,
            customInstructions: customInstructions
        )
    }
}
