import Foundation

/// Execution lane distinguishing user-initiated explicit rewrites from background speculative completions.
///
/// Explicit requests always take priority and preempt any active speculative work without waiting
/// for speculative token loops to unwind (or at the next token boundary on single-context runtimes).
public enum AITransformLane: String, CaseIterable, Equatable, Sendable {
    case explicit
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
        lane: AITransformLane,
        kind: AITransformKind,
        customInstructions: String?
    ) async

    func cancelSpeculative() async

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
        lane: AITransformLane,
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

    func prewarm(
        lane _: AITransformLane,
        kind: AITransformKind = .proofread,
        customInstructions: String? = nil
    ) async {
        await prewarm(kind: kind, customInstructions: customInstructions)
    }

    func cancelSpeculative() async {}

    func transform(
        kind: AITransformKind,
        input: String,
        customInstructions: String? = nil,
        after previous: AITransformDiscardHandle? = nil,
        completionQueue: DispatchQueue = .main,
        completion: @escaping @Sendable (Result<String, AITransformError>) -> Void
    ) -> AITransformDiscardHandle {
        transformStreaming(
            lane: .explicit,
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
        lane _: AITransformLane,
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
            after: previous,
            onPartial: onPartial,
            completionQueue: completionQueue,
            completion: completion
        )
    }
}

/// Thread-safe slot tracking an active speculative handle and cancellation request timestamp
/// so keystrokes and explicit rewrites can abort stale speculative work without actor hops.
final class SpeculativeHandleSlot: @unchecked Sendable {
    private let lock = UnfairLock()
    private var generation: UInt64 = 0
    private var activeHandle: AITransformDiscardHandle?
    private var cancelRequestedAtNanoseconds: UInt64?
    private var cancelReason: String?

    struct Registration: Sendable {
        let generation: UInt64
        let supersededHandle: AITransformDiscardHandle?
    }

    struct CancellationMetadata: Sendable {
        let reason: String
        let latencyMilliseconds: Int
    }

    func register(_ handle: AITransformDiscardHandle) -> Registration {
        let result: Registration = lock.withLock {
            let previous = activeHandle
            generation &+= 1
            activeHandle = handle
            cancelRequestedAtNanoseconds = nil
            cancelReason = nil
            return Registration(generation: generation, supersededHandle: previous)
        }
        result.supersededHandle?.discard()
        return result
    }

    @discardableResult
    func cancelActive(
        reason: String,
        nowNanoseconds: UInt64 = DispatchTime.now().uptimeNanoseconds
    ) -> AITransformDiscardHandle? {
        let handle: AITransformDiscardHandle? = lock.withLock {
            guard let current = activeHandle else { return nil }
            if cancelRequestedAtNanoseconds == nil {
                cancelRequestedAtNanoseconds = nowNanoseconds
                cancelReason = reason
            }
            return current
        }
        handle?.discard()
        return handle
    }

    func complete(
        generation expectedGeneration: UInt64,
        nowNanoseconds: UInt64 = DispatchTime.now().uptimeNanoseconds
    ) -> CancellationMetadata? {
        lock.withLock {
            guard generation == expectedGeneration else { return nil }
            activeHandle = nil
            defer {
                cancelRequestedAtNanoseconds = nil
                cancelReason = nil
            }
            guard let requestedAt = cancelRequestedAtNanoseconds else { return nil }
            let elapsedMs = nowNanoseconds >= requestedAt
                ? Int((nowNanoseconds - requestedAt) / 1_000_000)
                : 0
            return CancellationMetadata(
                reason: cancelReason ?? "unknown",
                latencyMilliseconds: elapsedMs
            )
        }
    }

    var hasActiveHandle: Bool {
        lock.withLock { activeHandle != nil }
    }
}
