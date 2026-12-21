import Foundation
import XCTest
@testable import ExpanderEngine

final class AITransformRouterPrioritySchedulerTests: XCTestCase {
    func testExplicitTransformPreemptsSpeculativeAcrossAllThreeBackendsWithZeroBusyErrors() async throws {
        let endpoint = try XCTUnwrap(URL(string: "http://127.0.0.1:11434/api/chat"))
        let modes: [(AIProviderMode, String)] = [
            (.appleIntelligence, "apple.foundationModels"),
            (.embeddedLocalLLM, "local.embedded"),
            (.localLLM, "local.http")
        ]

        for (mode, backendID) in modes {
            let diagnostics = AIDiagnosticsStore()
            let backend = SingleFlightTestBackend(backendID: backendID)
            let router = AITransformRouter(
                appleBackend: mode == .appleIntelligence ? backend : nil,
                embeddedBackend: mode == .embeddedLocalLLM ? backend : nil,
                localBackend: mode == .localLLM ? backend : SingleFlightTestBackend(backendID: "local.http.unused"),
                providerModeProvider: { mode },
                endpointProvider: { endpoint },
                isEnabledProvider: { true },
                diagnosticsStore: diagnostics
            )

            let specOutcome = AsyncResultBox<Result<String, AITransformError>>()
            _ = router.transformStreaming(
                kind: .proofread,
                input: "proactive prefix for \(backendID)",
                customInstructions: nil,
                after: nil,
                priority: .speculative,
                onPartial: nil,
                completionQueue: .global(qos: .userInitiated),
                completion: { result in
                    specOutcome.resolve(result)
                }
            )

            await backend.waitUntilFirstRequestEntered()

            let explicitResult = await router.transform(
                kind: .proofread,
                input: "manual rewrite for \(backendID)",
                customInstructions: nil,
                priority: .explicit
            )

            let speculativeResult = await specOutcome.wait()
            XCTAssertEqual(speculativeResult, .failure(.discarded), "Speculative work must be discarded for \(mode)")
            XCTAssertEqual(
                explicitResult,
                .success("ok:manual rewrite for \(backendID)"),
                "Explicit rewrite must succeed without .busy for \(mode)"
            )
            XCTAssertEqual(backend.busyRejectionCount, 0, "Backend must never observe .busy overlap for \(mode)")
            XCTAssertEqual(diagnostics.preemptionCount(), 1, "Preemption count must be recorded for \(mode)")
            XCTAssertEqual(diagnostics.recentPreemptionEvents().last?.reason, "explicitTakeover")
            XCTAssertEqual(diagnostics.recentPreemptionEvents().last?.timedOut, false)
        }
    }

    func testRapidKeystrokeInvalidationsCancelStaleSpeculativeAndDeliverOnlyFinalRequest() async throws {
        let endpoint = try XCTUnwrap(URL(string: "http://127.0.0.1:11434/api/chat"))
        let diagnostics = AIDiagnosticsStore()
        let backend = SingleFlightTestBackend(backendID: "apple.foundationModels")
        let router = AITransformRouter(
            appleBackend: backend,
            providerModeProvider: { .appleIntelligence },
            endpointProvider: { endpoint },
            isEnabledProvider: { true },
            diagnosticsStore: diagnostics
        )

        let firstResult = AsyncResultBox<Result<String, AITransformError>>()
        _ = router.transformStreaming(
            kind: .proofread,
            input: "stale prefix 1",
            customInstructions: nil,
            after: nil,
            priority: .speculative,
            onPartial: nil,
            completionQueue: .global(qos: .userInitiated),
            completion: { firstResult.resolve($0) }
        )
        await backend.waitUntilFirstRequestEntered()

        // Keystroke invalidation cancels the in-flight speculative request.
        let cancelledHandle = router.cancelSpeculativeTransforms(reason: "keystroke")
        await cancelledHandle?.settled()
        let resolvedFirst = await firstResult.wait()
        XCTAssertEqual(resolvedFirst, .failure(.discarded))

        // Rapid burst of speculative requests: only the final debounced prefix should succeed.
        let secondResult = AsyncResultBox<Result<String, AITransformError>>()
        _ = router.transformStreaming(
            kind: .proofread,
            input: "stale prefix 2",
            customInstructions: nil,
            after: nil,
            priority: .speculative,
            onPartial: nil,
            completionQueue: .global(qos: .userInitiated),
            completion: { secondResult.resolve($0) }
        )

        backend.setShouldBlockNextRequest(false)
        let finalResult = await router.transform(
            kind: .proofread,
            input: "final debounced prefix",
            customInstructions: nil,
            priority: .speculative
        )

        let resolvedSecond = await secondResult.wait()
        XCTAssertEqual(resolvedSecond, .failure(.discarded))
        XCTAssertEqual(finalResult, .success("ok:final debounced prefix"))
        XCTAssertEqual(backend.busyRejectionCount, 0)
    }

    func testSpeculativeRequestsDuringActiveExplicitYieldImmediatelyAsDiscarded() async throws {
        let endpoint = try XCTUnwrap(URL(string: "http://127.0.0.1:11434/api/chat"))
        let backend = SingleFlightTestBackend(backendID: "apple.foundationModels")
        let router = AITransformRouter(
            appleBackend: backend,
            providerModeProvider: { .appleIntelligence },
            endpointProvider: { endpoint },
            isEnabledProvider: { true }
        )

        let explicitResult = AsyncResultBox<Result<String, AITransformError>>()
        _ = router.transformStreaming(
            kind: .proofread,
            input: "active manual rewrite",
            customInstructions: nil,
            after: nil,
            priority: .explicit,
            onPartial: nil,
            completionQueue: .global(qos: .userInitiated),
            completion: { explicitResult.resolve($0) }
        )

        await backend.waitUntilFirstRequestEntered()

        let droppedSpeculative = await router.transform(
            kind: .proofread,
            input: "background proactive completion",
            customInstructions: nil,
            priority: .speculative
        )
        XCTAssertEqual(droppedSpeculative, .failure(.discarded))
        XCTAssertEqual(backend.busyRejectionCount, 0)

        await backend.releaseBlockedRequests()
        let resolvedExplicit = await explicitResult.wait()
        XCTAssertEqual(resolvedExplicit, .success("ok:active manual rewrite"))
    }

    func testPrewarmCooldownAndGuardsAcrossTypingStartAndFocusChanges() async throws {
        let endpoint = try XCTUnwrap(URL(string: "http://127.0.0.1:11434/api/chat"))
        let start = Date(timeIntervalSince1970: 2_000)
        let clock = LockedBox(start)
        let aiEnabled = LockedBox(true)
        let diagnostics = AIDiagnosticsStore()
        let backend = SingleFlightTestBackend(backendID: "apple.foundationModels")
        let router = AITransformRouter(
            appleBackend: backend,
            providerModeProvider: { .appleIntelligence },
            endpointProvider: { endpoint },
            isEnabledProvider: { aiEnabled.get() },
            nowProvider: { clock.get() },
            prewarmCooldown: 1.0,
            diagnosticsStore: diagnostics
        )

        // First prewarm executes.
        await router.prewarm(kind: .proofread, customInstructions: nil, trigger: "typingStart")
        XCTAssertEqual(backend.prewarmCount, 1)
        XCTAssertEqual(diagnostics.prewarmHitCount(), 1)

        // Second prewarm inside 1.0s cooldown is rate-limited.
        clock.set(start.addingTimeInterval(0.4))
        await router.prewarm(kind: .proofread, customInstructions: nil, trigger: "typingStart")
        XCTAssertEqual(backend.prewarmCount, 1)
        XCTAssertEqual(diagnostics.recentPrewarmEvents().last?.skipReason, "cooldown")

        // Prewarm skipped when AI is disabled.
        clock.set(start.addingTimeInterval(2.0))
        aiEnabled.set(false)
        await router.prewarm(kind: .proofread, customInstructions: nil, trigger: "focusChange")
        XCTAssertEqual(backend.prewarmCount, 1)
        XCTAssertEqual(diagnostics.recentPrewarmEvents().last?.skipReason, "disabled")

        // Re-enable AI and advance past cooldown: prewarm executes again.
        aiEnabled.set(true)
        await router.prewarm(kind: .proofread, customInstructions: nil, trigger: "focusChange")
        XCTAssertEqual(backend.prewarmCount, 2)
        XCTAssertEqual(diagnostics.prewarmHitCount(), 2)

        // EventTapEngine typing-start & focus-change gates honor Secure Input, mute, AI disabled, and cooldown.
        let engine = EventTapEngine()
        let engineClock = LockedBox(start)
        let engineAIEnabled = LockedBox(true)
        let engineSecure = LockedBox(false)
        engine.now = { engineClock.get() }
        engine.isAIEnabledProvider = { engineAIEnabled.get() }
        engine.liveSecureInputProbe = { engineSecure.get() }

        XCTAssertFalse(
            engine.claimProactivePrewarmSlotIfEligible(isSecureInput: true, isMuted: false),
            "Must skip prewarm during Secure Input"
        )
        XCTAssertFalse(
            engine.claimProactivePrewarmSlotIfEligible(isSecureInput: false, isMuted: true),
            "Must skip prewarm in muted apps"
        )
        engineAIEnabled.set(false)
        XCTAssertFalse(
            engine.claimProactivePrewarmSlotIfEligible(isSecureInput: false, isMuted: false),
            "Must skip prewarm when AI is disabled"
        )
        engineAIEnabled.set(true)
        XCTAssertTrue(
            engine.claimProactivePrewarmSlotIfEligible(isSecureInput: false, isMuted: false),
            "First eligible typing start must claim prewarm slot"
        )
        engineClock.set(start.addingTimeInterval(0.5))
        XCTAssertFalse(
            engine.claimProactivePrewarmSlotIfEligible(isSecureInput: false, isMuted: false),
            "Repeated keystrokes within 1s cooldown must not re-prewarm"
        )
        engineClock.set(start.addingTimeInterval(1.1))
        XCTAssertTrue(
            engine.claimProactivePrewarmSlotIfEligible(isSecureInput: false, isMuted: false),
            "Eligible trigger after 1s cooldown must claim prewarm slot"
        )
    }

    func testSchedulerDiagnosticsSanitizeLabelsAndRetainNoUserText() {
        let store = AIDiagnosticsStore()
        let secret = "top-secret-user-draft-hunter2"
        store.recordSpeculativePreemption(
            AIDiagnosticsStore.PreemptionEvent(
                reason: secret,
                cancellationLatencyMilliseconds: -5,
                timedOut: false
            )
        )
        store.recordPrewarmEvent(
            AIDiagnosticsStore.PrewarmEvent(
                trigger: secret,
                didPrewarm: false,
                skipReason: secret
            )
        )

        XCTAssertEqual(store.recentPreemptionEvents().last?.reason, "unknown")
        XCTAssertEqual(store.recentPreemptionEvents().last?.cancellationLatencyMilliseconds, 0)
        XCTAssertEqual(store.recentPrewarmEvents().last?.trigger, "unknown")
        XCTAssertEqual(store.recentPrewarmEvents().last?.skipReason, "unknown")

        let iso = ISO8601DateFormatter()
        let report = store.diagnosticLines(
            enabled: true,
            availability: "available",
            localeNote: nil,
            iso: iso
        ).joined(separator: "\n")
        XCTAssertFalse(report.contains(secret))
        XCTAssertTrue(report.contains("Speculative preemptions: 1"))
        XCTAssertTrue(report.contains("Prewarm hits: 0/1"))
    }
}

// MARK: - Test Doubles

private final class LockedBox<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value

    init(_ value: Value) {
        self.value = value
    }

    func get() -> Value {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func set(_ newValue: Value) {
        lock.lock()
        value = newValue
        lock.unlock()
    }
}

private final class AsyncResultBox<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var resolvedValue: Value?
    private var continuation: CheckedContinuation<Value, Never>?

    func resolve(_ value: Value) {
        lock.lock()
        if let continuation {
            self.continuation = nil
            lock.unlock()
            continuation.resume(returning: value)
            return
        }
        resolvedValue = value
        lock.unlock()
    }

    func wait() async -> Value {
        await withCheckedContinuation { continuation in
            lock.lock()
            if let resolvedValue {
                self.resolvedValue = nil
                lock.unlock()
                continuation.resume(returning: resolvedValue)
                return
            }
            self.continuation = continuation
            lock.unlock()
        }
    }
}

/// Deterministic single-flight test backend modeling `AITextTransformer`,
/// `EmbeddedLocalLLMBackend`, and `LocalHTTPTransformBackend` (`inFlight` -> `.busy`).
private final class SingleFlightTestBackend: AITransformBackend, @unchecked Sendable {
    let backendID: String

    private let lock = NSLock()
    private var inFlight = false
    private var _busyRejectionCount = 0
    private var _prewarmCount = 0
    private var shouldBlockFirstRequest = true
    private var enteredContinuation: CheckedContinuation<Void, Never>?
    private var enteredSignaled = false
    private var releaseContinuations: [CheckedContinuation<Void, Never>] = []

    var busyRejectionCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return _busyRejectionCount
    }

    var prewarmCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return _prewarmCount
    }

    init(backendID: String) {
        self.backendID = backendID
    }

    func setShouldBlockNextRequest(_ block: Bool) {
        lock.lock()
        shouldBlockFirstRequest = block
        lock.unlock()
    }

    func waitUntilFirstRequestEntered() async {
        await withCheckedContinuation { continuation in
            lock.lock()
            if enteredSignaled {
                enteredSignaled = false
                lock.unlock()
                continuation.resume()
                return
            }
            enteredContinuation = continuation
            lock.unlock()
        }
    }

    func releaseBlockedRequests() async {
        lock.lock()
        let pending = releaseContinuations
        releaseContinuations.removeAll()
        lock.unlock()
        for continuation in pending {
            continuation.resume()
        }
    }

    func availability() async -> AIModelAvailability {
        .available
    }

    func prewarm(kind _: AITransformKind, customInstructions _: String?) async {
        lock.lock()
        if !inFlight {
            _prewarmCount += 1
        }
        lock.unlock()
    }

    func transformStreaming(
        kind _: AITransformKind,
        input: String,
        customInstructions _: String?,
        after previous: AITransformDiscardHandle?,
        onPartial: (@Sendable (String?) -> Void)?,
        completionQueue: DispatchQueue,
        completion: @escaping @Sendable (Result<String, AITransformError>) -> Void
    ) -> AITransformDiscardHandle {
        let once = AITransformOnceCompletion(queue: completionQueue, handler: completion)
        let handle = AITransformDiscardHandle(once: once)
        let task = Task {
            await previous?.settled()
            guard !Task.isCancelled else {
                once.complete(.failure(.discarded))
                return
            }

            let acquired: Bool = self.lock.withLock {
                if self.inFlight {
                    self._busyRejectionCount += 1
                    return false
                }
                self.inFlight = true
                return true
            }
            guard acquired else {
                once.complete(.failure(.busy))
                return
            }
            defer {
                self.lock.withLock {
                    self.inFlight = false
                }
            }

            let blockThisRequest: Bool = self.lock.withLock {
                if self.shouldBlockFirstRequest {
                    self.shouldBlockFirstRequest = false
                    return true
                }
                return false
            }

            if blockThisRequest {
                self.signalEntered()
                await self.waitForReleaseOrCancellation()
            }

            guard !Task.isCancelled else {
                once.complete(.failure(.discarded))
                return
            }

            let output = "ok:\(input)"
            if let onPartial {
                completionQueue.async { onPartial(output) }
            }
            once.complete(.success(output))
        }
        handle.attach(task)
        return handle
    }

    func transform(
        kind: AITransformKind,
        input: String,
        customInstructions: String?
    ) async -> Result<String, AITransformError> {
        await withCheckedContinuation { continuation in
            _ = transformStreaming(
                kind: kind,
                input: input,
                customInstructions: customInstructions,
                after: nil,
                onPartial: nil,
                completionQueue: .global(qos: .userInitiated),
                completion: { continuation.resume(returning: $0) }
            )
        }
    }

    private func signalEntered() {
        lock.lock()
        let cont = enteredContinuation
        enteredContinuation = nil
        if cont == nil {
            enteredSignaled = true
        }
        lock.unlock()
        cont?.resume()
    }

    private func waitForReleaseOrCancellation() async {
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                lock.lock()
                if Task.isCancelled {
                    lock.unlock()
                    continuation.resume()
                    return
                }
                releaseContinuations.append(continuation)
                lock.unlock()
            }
        } onCancel: {
            lock.lock()
            let pending = releaseContinuations
            releaseContinuations.removeAll()
            lock.unlock()
            for continuation in pending {
                continuation.resume()
            }
        }
    }
}
