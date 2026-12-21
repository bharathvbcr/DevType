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

/// Unified AI text-transform backend contract shared by Apple Foundation Models (macOS 26+),
/// embedded in-process local LLMs (macOS 14+), and local loopback HTTP LLM servers (macOS 14+).
public protocol AITransformBackend: Sendable {
    var backendID: String { get }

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
}

public extension AITransformBackend {
    static var defaultRequestPriority: AIRequestPriority { .explicit }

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
}
