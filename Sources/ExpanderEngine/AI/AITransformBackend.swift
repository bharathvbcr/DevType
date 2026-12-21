import Foundation

/// Scheduling priority for AI text-transform requests routed through `AITransformRouter`.
public enum AIRequestPriority: String, Equatable, Sendable {
    /// User-initiated rewrite (hotkey, action panel, typed AI trigger). Preempts any active
    /// `.speculative` work rather than failing with `.busy`.
    case explicit
    /// Proactive/background completion triggered while typing. Cooperatively preempted by
    /// newer `.speculative` requests, keystroke invalidations, or `.explicit` rewrites, and
    /// silently discarded whenever an `.explicit` transform is active.
    case speculative
}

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

/// Where an `AITransformBackend` executes model inference.
///
/// `AITransformRouter` uses `dataLocality` to enforce pre-egress secret blocking,
/// deterministic PII scrubbing, and per-app cloud egress blocklists only on backends
/// that transmit data off this Mac.
public enum AIDataLocality: String, Codable, Equatable, Sendable {
    /// Model inference stays on this Mac (Apple Foundation Models, embedded GGUF runtime,
    /// or loopback HTTP LLM server).
    case onDevice
    /// Model inference transmits text to a remote cloud provider off this Mac.
    case cloud
}

/// Unified AI text-transform backend contract shared by Apple Foundation Models (macOS 26+),
/// embedded in-process local LLMs (macOS 14+), local loopback HTTP LLM servers (macOS 14+),
/// and external cloud providers.
public protocol AITransformBackend: Sendable {
    var backendID: String { get }
    var dataLocality: AIDataLocality { get }

    /// Fail-closed locality classification. Defaults to `.externalCloud` in the protocol
    /// extension so unverified or future cloud backends never receive local style context.
    var executionLocality: AITransformBackendLocality { get }

    func availability() async -> AIModelAvailability

    func prewarm(
        kind: AITransformKind,
        customInstructions: String?
    ) async

    func prewarm(
        kind: AITransformKind,
        customInstructions: String?,
        intentContext: AppIntentContext?
    ) async

    func transform(
        kind: AITransformKind,
        input: String,
        customInstructions: String?,
        after previous: AITransformDiscardHandle?,
        completionQueue: DispatchQueue,
        completion: @escaping @Sendable (Result<String, AITransformError>) -> Void
    ) -> AITransformDiscardHandle

    func transform(
        kind: AITransformKind,
        input: String,
        customInstructions: String?,
        intentContext: AppIntentContext?,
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
        writingContext: AIWritingContext?,
        intentContext: AppIntentContext?,
        styleContext: String?,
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
        intentContext: AppIntentContext?
    ) async -> Result<String, AITransformError>

    func transform(
        kind: AITransformKind,
        input: String,
        customInstructions: String?,
        styleContext: String?
    ) async -> Result<String, AITransformError>
}

public extension AITransformBackend {
    func transform(
        kind: AITransformKind,
        input: String,
        customInstructions: String?,
        intentContext: AppIntentContext?,
        after previous: AITransformDiscardHandle?,
        completionQueue: DispatchQueue,
        completion: @escaping @Sendable (Result<String, AITransformError>) -> Void
    ) -> AITransformDiscardHandle {
        transformStreaming(
            kind: kind,
            input: input,
            customInstructions: customInstructions,
            writingContext: nil,
            intentContext: intentContext,
            styleContext: nil,
            after: previous,
            onPartial: nil,
            completionQueue: completionQueue,
            completion: completion
        )
    }

    static var defaultRequestPriority: AIRequestPriority { .explicit }
    var executionLocality: AITransformBackendLocality { .externalCloud }
    var dataLocality: AIDataLocality { .onDevice }

    func prewarm(
        kind: AITransformKind = .proofread,
        customInstructions: String? = nil
    ) async {}

    func transformStreaming(
        kind: AITransformKind,
        input: String,
        customInstructions: String?,
        writingContext _: AIWritingContext?,
        intentContext _: AppIntentContext?,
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

    func transformStreaming(
        kind: AITransformKind,
        input: String,
        customInstructions: String?,
        writingContext: AIWritingContext?,
        after previous: AITransformDiscardHandle?,
        onPartial: (@Sendable (String?) -> Void)?,
        completionQueue: DispatchQueue,
        completion: @escaping @Sendable (Result<String, AITransformError>) -> Void
    ) -> AITransformDiscardHandle {
        transformStreaming(
            kind: kind,
            input: input,
            customInstructions: customInstructions,
            writingContext: writingContext,
            intentContext: nil,
            after: previous,
            onPartial: onPartial,
            completionQueue: completionQueue,
            completion: completion
        )
    }

    func prewarm(
        kind: AITransformKind = .proofread,
        customInstructions: String? = nil,
        intentContext _: AppIntentContext?
    ) async {
        await prewarm(kind: kind, customInstructions: customInstructions)
    }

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
        writingContext: AIWritingContext?,
        intentContext: AppIntentContext?,
        styleContext: String?,
        after previous: AITransformDiscardHandle?,
        onPartial: (@Sendable (String?) -> Void)?,
        completionQueue: DispatchQueue,
        completion: @escaping @Sendable (Result<String, AITransformError>) -> Void
    ) -> AITransformDiscardHandle {
        if let styleContext {
            return transformStreaming(
                kind: kind,
                input: input,
                customInstructions: customInstructions,
                styleContext: styleContext,
                after: previous,
                onPartial: onPartial,
                completionQueue: completionQueue,
                completion: completion
            )
        }
        return transformStreaming(
            kind: kind,
            input: input,
            customInstructions: customInstructions,
            writingContext: writingContext,
            intentContext: intentContext,
            after: previous,
            onPartial: onPartial,
            completionQueue: completionQueue,
            completion: completion
        )
    }

    func transform(
        kind: AITransformKind,
        input: String,
        customInstructions: String? = nil,
        writingContext: AIWritingContext? = nil,
        intentContext: AppIntentContext? = nil,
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
            after: previous,
            onPartial: nil,
            completionQueue: completionQueue,
            completion: completion
        )
    }

    func transform(
        kind: AITransformKind,
        input: String,
        customInstructions: String? = nil,
        after previous: AITransformDiscardHandle? = nil,
        priority _: AIRequestPriority,
        completionQueue: DispatchQueue = .main,
        completion: @escaping @Sendable (Result<String, AITransformError>) -> Void
    ) -> AITransformDiscardHandle {
        transform(
            kind: kind,
            input: input,
            customInstructions: customInstructions,
            after: previous,
            completionQueue: completionQueue,
            completion: completion
        )
    }

    func transformStreaming(
        kind: AITransformKind,
        input: String,
        customInstructions: String? = nil,
        after previous: AITransformDiscardHandle? = nil,
        priority _: AIRequestPriority,
        onPartial: (@Sendable (String?) -> Void)?,
        completionQueue: DispatchQueue = .main,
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

    func transformStreaming(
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
            after: previous,
            onPartial: onPartial,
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
        customInstructions: String? = nil,
        priority _: AIRequestPriority
    ) async -> Result<String, AITransformError> {
        await transform(
            kind: kind,
            input: input,
            customInstructions: customInstructions
        )
    }

    func transform(
        kind: AITransformKind,
        input: String,
        customInstructions: String? = nil,
        intentContext _: AppIntentContext?
    ) async -> Result<String, AITransformError> {
        await transform(
            kind: kind,
            input: input,
            customInstructions: customInstructions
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
