import Foundation
import XCTest
@testable import ExpanderEngine

final class AITransformRouterWarmUpTests: XCTestCase {
    func testRouterWarmUpGatingRespectsEnabledAndProviderMode() async throws {
        let endpoint = try XCTUnwrap(URL(string: "http://127.0.0.1:11434/api/chat"))

        // 1. .localLLM + enabled -> probes local backend and warms synchronous cache
        let local1 = CountingProbeBackend(result: .available)
        let router1 = AITransformRouter(
            appleBackend: nil,
            localBackend: local1,
            providerModeProvider: { .localLLM },
            endpointProvider: { endpoint },
            isEnabledProvider: { true }
        )
        XCTAssertEqual(router1.synchronousAvailability(), .unavailable(.localServerUnreachable))
        await router1.warmUpLocalAvailability()
        XCTAssertEqual(local1.probeCount, 1)
        XCTAssertEqual(router1.synchronousAvailability(), .available)

        // 2. .automatic + Apple unavailable + enabled -> probes local backend
        let appleUnavailable = StaticProbeBackend(
            backendID: "stub.apple",
            availabilityResult: .unavailable(.unsupportedOS)
        )
        let local2 = CountingProbeBackend(result: .available)
        let router2 = AITransformRouter(
            appleBackend: appleUnavailable,
            localBackend: local2,
            providerModeProvider: { .automatic },
            endpointProvider: { endpoint },
            isEnabledProvider: { true }
        )
        await router2.warmUpLocalAvailability()
        XCTAssertEqual(local2.probeCount, 1)
        XCTAssertEqual(router2.synchronousAvailability(), .available)

        // 3. .automatic + Apple available + enabled -> skips local backend probe
        let appleAvailable = StaticProbeBackend(
            backendID: "stub.apple",
            availabilityResult: .available
        )
        let local3 = CountingProbeBackend(result: .available)
        let router3 = AITransformRouter(
            appleBackend: appleAvailable,
            localBackend: local3,
            providerModeProvider: { .automatic },
            endpointProvider: { endpoint },
            isEnabledProvider: { true }
        )
        await router3.warmUpLocalAvailability()
        XCTAssertEqual(local3.probeCount, 0)

        // 4. .appleIntelligence + enabled -> skips local backend probe
        let local4 = CountingProbeBackend(result: .available)
        let router4 = AITransformRouter(
            appleBackend: appleUnavailable,
            localBackend: local4,
            providerModeProvider: { .appleIntelligence },
            endpointProvider: { endpoint },
            isEnabledProvider: { true }
        )
        await router4.warmUpLocalAvailability()
        XCTAssertEqual(local4.probeCount, 0)

        // 5. .localLLM + AI disabled -> skips local backend probe
        let local5 = CountingProbeBackend(result: .available)
        let router5 = AITransformRouter(
            appleBackend: nil,
            localBackend: local5,
            providerModeProvider: { .localLLM },
            endpointProvider: { endpoint },
            isEnabledProvider: { false }
        )
        await router5.warmUpLocalAvailability()
        XCTAssertEqual(local5.probeCount, 0)
    }

    func testRouterAvailabilityCoalescesInFlightProbes() async throws {
        let endpoint = try XCTUnwrap(URL(string: "http://127.0.0.1:11434/api/chat"))
        let gate = AsyncProbeGate()
        let backend = CountingProbeBackend(result: .available) {
            await gate.wait()
            return .available
        }
        let endpointReads = LockedCounter()
        let router = AITransformRouter(
            appleBackend: nil,
            localBackend: backend,
            providerModeProvider: { .localLLM },
            endpointProvider: {
                endpointReads.increment()
                return endpoint
            },
            isEnabledProvider: { true }
        )

        async let first = router.availability()
        async let second = router.availability()
        async let third = router.availability()

        // Hold the probe until all three have asked. The router reads the endpoint and joins the
        // running probe in one actor step, and the probe can only finish on that actor, so three
        // reads mean three joined. Releasing it on the first arrival let a late caller miss it.
        await gate.waitUntilEntered()
        let deadline = Date().addingTimeInterval(10)
        while endpointReads.count < 3, Date() < deadline {
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
        XCTAssertEqual(endpointReads.count, 3, "all three callers must ask while the probe is held")
        await gate.release()

        let results = await [first, second, third]
        XCTAssertEqual(results, [.available, .available, .available])
        XCTAssertEqual(backend.probeCount, 1, "Concurrent probes for the same endpoint must coalesce")
        XCTAssertEqual(router.synchronousAvailability(), .available)
    }

    func testRouterInvalidationDiscardsStaleEndpointProbe() async throws {
        let endpointA = try XCTUnwrap(URL(string: "http://127.0.0.1:11434/api/chat"))
        let endpointB = try XCTUnwrap(URL(string: "http://127.0.0.1:11435/api/chat"))
        let endpointBox = MutableSendableBox(endpointA)
        let gate = AsyncProbeGate()
        let cancellationSeen = MutableSendableBox(false)

        let backend = CountingProbeBackend(result: .available) {
            await gate.wait()
            if Task.isCancelled {
                cancellationSeen.set(true)
            }
            return .available
        }
        let router = AITransformRouter(
            appleBackend: nil,
            localBackend: backend,
            providerModeProvider: { .localLLM },
            endpointProvider: { endpointBox.get() },
            isEnabledProvider: { true }
        )

        let staleTask = Task {
            await router.warmUpLocalAvailability()
        }
        await gate.waitUntilEntered()

        // Switch endpoint and invalidate while the probe for endpointA is still in flight.
        endpointBox.set(endpointB)
        router.invalidateLocalAvailabilityCache()

        await gate.release()
        await staleTask.value

        XCTAssertTrue(cancellationSeen.get(), "Invalidation must cancel an in-flight probe for the old endpoint")
        XCTAssertEqual(
            router.synchronousAvailability(),
            .unavailable(.localServerUnreachable),
            "Stale probe result for endpointA must not overwrite cache state for endpointB"
        )
    }

    func testRefreshedAvailabilityProbesPastACachedUnavailableWithinTheTTL() async throws {
        let endpoint = try XCTUnwrap(URL(string: "http://127.0.0.1:11434/api/chat"))
        let start = Date(timeIntervalSince1970: 1_000)
        let clock = MutableSendableBox(start)
        let nextResult = MutableSendableBox<AIModelAvailability>(.unavailable(.localServerUnreachable))
        let backend = CountingProbeBackend(result: .unavailable(.localServerUnreachable)) {
            nextResult.get()
        }
        let router = AITransformRouter(
            appleBackend: nil,
            localBackend: backend,
            providerModeProvider: { .localLLM },
            endpointProvider: { endpoint },
            isEnabledProvider: { true },
            unavailableCacheTTL: 5.0,
            nowProvider: { clock.get() }
        )

        await router.warmUpLocalAvailability()
        XCTAssertEqual(backend.probeCount, 1)
        XCTAssertEqual(router.synchronousAvailability(), .unavailable(.localServerUnreachable))

        // The user starts the server and presses Refresh (or the hotkey) one second later.
        nextResult.set(.available)
        clock.set(start.addingTimeInterval(1.0))
        let refreshed = await router.refreshedAvailability()
        XCTAssertEqual(refreshed, .available)
        XCTAssertEqual(backend.probeCount, 2, "An explicit refresh must not be answered by the .unavailable cache")
        XCTAssertEqual(router.synchronousAvailability(), .available)
    }

    func testRouterUnavailableCacheExpiresAfterTTLAndReprobes() async throws {
        let endpoint = try XCTUnwrap(URL(string: "http://127.0.0.1:11434/api/chat"))
        let start = Date(timeIntervalSince1970: 1_000)
        let clock = MutableSendableBox(start)
        let nextResult = MutableSendableBox<AIModelAvailability>(.unavailable(.localServerUnreachable))

        let backend = CountingProbeBackend(result: .unavailable(.localServerUnreachable)) {
            nextResult.get()
        }
        let router = AITransformRouter(
            appleBackend: nil,
            localBackend: backend,
            providerModeProvider: { .localLLM },
            endpointProvider: { endpoint },
            isEnabledProvider: { true },
            unavailableCacheTTL: 5.0,
            nowProvider: { clock.get() }
        )

        let first = await router.availability()
        XCTAssertEqual(first, .unavailable(.localServerUnreachable))
        XCTAssertEqual(backend.probeCount, 1)

        // Server starts, but cached .unavailable is still within TTL.
        nextResult.set(.available)
        clock.set(start.addingTimeInterval(2.0))
        let duringTTL = await router.availability()
        XCTAssertEqual(duringTTL, .unavailable(.localServerUnreachable))
        XCTAssertEqual(backend.probeCount, 1, "Cached .unavailable within TTL should not re-probe")

        // Advance past TTL: cache expires and triggers a fresh live probe.
        clock.set(start.addingTimeInterval(5.5))
        let afterTTL = await router.availability()
        XCTAssertEqual(afterTTL, .available)
        XCTAssertEqual(backend.probeCount, 2, "Expired .unavailable snapshot must trigger a fresh probe")
        XCTAssertEqual(router.synchronousAvailability(), .available)
    }

    func testInteractiveRefreshedAvailabilityReturnsWithinBudgetAndUpdatesCacheInBackground() async throws {
        let endpoint = try XCTUnwrap(URL(string: "http://127.0.0.1:11434/api/chat"))
        let gate = AsyncProbeGate()
        let cancellationSeen = MutableSendableBox(false)
        let backend = CountingProbeBackend(result: .available) {
            await gate.wait()
            if Task.isCancelled {
                cancellationSeen.set(true)
            }
            return .available
        }
        let router = AITransformRouter(
            appleBackend: nil,
            localBackend: backend,
            providerModeProvider: { .localLLM },
            endpointProvider: { endpoint },
            isEnabledProvider: { true }
        )

        let startedAt = Date()
        let startNs = DispatchTime.now().uptimeNanoseconds
        let interactiveResult = await router.refreshedAvailability(
            interactiveBudget: AITransformRouter.defaultInteractiveProbeBudget
        )
        let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds &- startNs) / 1_000_000.0

        XCTAssertEqual(
            interactiveResult,
            .unavailable(.localServerStillChecking),
            "A probe that has not answered yet must read as still checking, not unreachable"
        )
        XCTAssertLessThan(
            elapsedMs,
            1_000.0,
            "Interactive probe must return promptly after the 400 ms budget instead of blocking for 2.0 s"
        )
        XCTAssertEqual(backend.probeCount, 1)
        XCTAssertFalse(
            cancellationSeen.get(),
            "Expiring the interactive budget must not cancel the underlying background probe"
        )

        // Release the stalled stub server and verify the background probe finishes updating the cache.
        await gate.release()
        let cacheDeadline = Date().addingTimeInterval(10)
        while router.synchronousAvailability() != .available, Date() < cacheDeadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(
            router.synchronousAvailability(),
            .available,
            "Background probe completion must update LocalAvailabilityCache after interactive fallback"
        )
        XCTAssertFalse(cancellationSeen.get())
        XCTAssertEqual(backend.probeCount, 1, "Background completion must reuse the single coalesced probe")

        // One probe ran, so exactly one entry is recorded; it carries the budget hit.
        let recorded = AIDiagnosticsStore.shared.recentAvailabilityProbes().filter { $0.at >= startedAt }
        XCTAssertEqual(recorded.count, 1, "Each probe is recorded once: \(recorded)")
        let budgetProbe = try XCTUnwrap(recorded.first)
        XCTAssertEqual(budgetProbe.outcome, "available")
        XCTAssertTrue(budgetProbe.hitInteractiveBudget)
        XCTAssertEqual(budgetProbe.interactiveBudgetMilliseconds, 400)
    }

    func testInteractiveBudgetKeepsASlowServerUsableAndRecordsEachProbeOnce() async throws {
        let endpoint = try XCTUnwrap(URL(string: "http://127.0.0.1:11434/api/chat"))
        let gate = AsyncProbeGate()
        let stall = MutableSendableBox(false)
        let backend = CountingProbeBackend(result: .available) {
            if stall.get() {
                await gate.wait()
            }
            return .available
        }
        let router = AITransformRouter(
            appleBackend: nil,
            localBackend: backend,
            providerModeProvider: { .localLLM },
            endpointProvider: { endpoint },
            isEnabledProvider: { true }
        )

        // A fast, budgeted probe: one probe, one diagnostics entry (it used to be two).
        let fastStartedAt = Date()
        let fast = await router.refreshedAvailability(
            interactiveBudget: AITransformRouter.defaultInteractiveProbeBudget
        )
        XCTAssertEqual(fast, .available)
        let fastRecords = AIDiagnosticsStore.shared.recentAvailabilityProbes().filter { $0.at >= fastStartedAt }
        XCTAssertEqual(fastRecords.count, 1, "A budgeted probe that completes is recorded once: \(fastRecords)")
        XCTAssertEqual(fastRecords.first?.interactiveBudgetMilliseconds, 400)
        XCTAssertEqual(fastRecords.first?.hitInteractiveBudget, false)

        // Now the server is slow: the budget expires, but the last completed probe found it up,
        // so the interactive caller proceeds instead of reporting it unreachable.
        stall.set(true)
        let slowStartedAt = Date()
        async let first = router.refreshedAvailability(
            interactiveBudget: AITransformRouter.defaultInteractiveProbeBudget
        )
        async let second = router.refreshedAvailability(
            interactiveBudget: AITransformRouter.defaultInteractiveProbeBudget
        )
        let (firstResult, secondResult) = await (first, second)
        XCTAssertEqual(firstResult, .available)
        XCTAssertEqual(secondResult, .available)
        XCTAssertEqual(backend.probeCount, 2, "The two slow callers share one probe")

        await gate.release()
        let deadline = Date().addingTimeInterval(10)
        var slowRecords: [AIDiagnosticsStore.AvailabilityProbe] = []
        while Date() < deadline {
            slowRecords = AIDiagnosticsStore.shared.recentAvailabilityProbes().filter { $0.at >= slowStartedAt }
            if !slowRecords.isEmpty { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(slowRecords.count, 1, "One coalesced probe is recorded once: \(slowRecords)")
        XCTAssertEqual(slowRecords.first?.coalesced, true)
        XCTAssertEqual(slowRecords.first?.hitInteractiveBudget, true)
    }

    func testAvailabilityAfterInteractiveBudgetIsNeverUnreachable() {
        XCTAssertEqual(AITransformRouter.availabilityAfterInteractiveBudget(lastCompleted: .available), .available)
        XCTAssertEqual(
            AITransformRouter.availabilityAfterInteractiveBudget(lastCompleted: nil),
            .unavailable(.localServerStillChecking)
        )
        XCTAssertEqual(
            AITransformRouter.availabilityAfterInteractiveBudget(lastCompleted: .unavailable(.localServerUnreachable)),
            .unavailable(.localServerStillChecking)
        )
    }

    func testInteractiveRefreshedAvailabilityReturnsHealthyServerWithinBudget() async throws {
        let endpoint = try XCTUnwrap(URL(string: "http://127.0.0.1:11434/api/chat"))
        let backend = CountingProbeBackend(result: .available) {
            try? await Task.sleep(nanoseconds: 15_000_000)
            return .available
        }
        let router = AITransformRouter(
            appleBackend: nil,
            localBackend: backend,
            providerModeProvider: { .localLLM },
            endpointProvider: { endpoint },
            isEnabledProvider: { true }
        )

        let result = await router.refreshedAvailability(
            interactiveBudget: AITransformRouter.defaultInteractiveProbeBudget
        )
        XCTAssertEqual(result, .available, "Healthy local servers responding under 400 ms must not be dropped")
        XCTAssertEqual(router.synchronousAvailability(), .available)
        XCTAssertEqual(backend.probeCount, 1)
    }

    func testSynchronousAvailabilityGatesEmbeddedBackendOnLibraryAvailability() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("DevType-RouterSyncAvail-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let payload = Data("GGUF-test".utf8)
        let url = try XCTUnwrap(URL(string: "https://huggingface.co/test/model/resolve/rev/m.gguf"))
        let model = CuratedLocalModel(
            id: "sync-test-model",
            displayName: "Sync Test",
            quantization: "Q4_K_M",
            parameterSummary: "3B",
            recommendedRAMGB: 8,
            byteCount: Int64(payload.count),
            contextSize: 4_096,
            downloadURL: url,
            sha256: String(repeating: "a", count: 64),
            filename: "sync-test.gguf"
        )
        try payload.write(to: tempDir.appendingPathComponent(model.filename))
        let storage = LocalModelStorageManager(catalog: [model], modelsDirectory: tempDir)

        let embedded = StaticProbeBackend(backendID: "local.embedded", availabilityResult: .available)
        let libraryAvailable = MutableSendableBox(false)
        let router = AITransformRouter(
            appleBackend: nil,
            embeddedBackend: embedded,
            localBackend: StaticProbeBackend(
                backendID: "stub.local",
                availabilityResult: .unavailable(.localServerUnreachable)
            ),
            providerModeProvider: { .embeddedLocalLLM },
            embeddedStorage: storage,
            embeddedLibraryAvailableProvider: { libraryAvailable.get() }
        )

        XCTAssertEqual(router.synchronousAvailability(), .unavailable(.modelNotReady))
        libraryAvailable.set(true)
        XCTAssertEqual(router.synchronousAvailability(), .available)
    }

    func testAutomaticModeFailsOverOnTransientAndCapabilityErrors() async {
        let fallbackErrors: [AITransformError] = [
            .deferredBySystem,
            .inputTooLarge(estimatedTokens: 9_000, contextSize: 4_096),
            .exceededContextWindowSize,
            .unsupportedLanguageOrLocale,
            .rateLimited
        ]

        for error in fallbackErrors {
            let apple = ScriptedTransformBackend(
                backendID: "apple.foundation",
                availabilityResult: .available,
                result: .failure(error)
            )
            let embedded = ScriptedTransformBackend(
                backendID: "local.embedded",
                availabilityResult: .available,
                result: .success("embedded-fallback")
            )
            let local = ScriptedTransformBackend(
                backendID: "local.http",
                availabilityResult: .available,
                result: .success("local-http-fallback")
            )
            let router = AITransformRouter(
                appleBackend: apple,
                embeddedBackend: embedded,
                localBackend: local,
                providerModeProvider: { .automatic },
                fallbackCooldownTTL: 30.0
            )

            let outcome = await router.transform(kind: .proofread, input: "helo wrld")
            XCTAssertEqual(outcome, .success("embedded-fallback"), "Expected fallback on \(error)")
            XCTAssertEqual(apple.callCount, 1)
            XCTAssertEqual(embedded.callCount, 1)
            XCTAssertEqual(local.callCount, 0)
        }
    }

    func testAutomaticModeCooldownSkipsDeferredBackendAndRestoresPriorityAfterExpiry() async {
        let start = Date(timeIntervalSince1970: 5_000)
        let clock = MutableSendableBox(start)
        let appleOutcome = MutableSendableBox<Result<String, AITransformError>>(.failure(.deferredBySystem))

        let apple = ScriptedTransformBackend(
            backendID: "apple.foundation",
            availabilityResult: .available
        ) {
            appleOutcome.get()
        }
        let embedded = ScriptedTransformBackend(
            backendID: "local.embedded",
            availabilityResult: .available,
            result: .success("embedded-answer")
        )
        let local = ScriptedTransformBackend(
            backendID: "local.http",
            availabilityResult: .available,
            result: .success("local-http-answer")
        )

        let router = AITransformRouter(
            appleBackend: apple,
            embeddedBackend: embedded,
            localBackend: local,
            providerModeProvider: { .automatic },
            fallbackCooldownTTL: 30.0,
            nowProvider: { clock.get() }
        )

        // 1. First request hits Apple, receives .deferredBySystem, falls back to embedded, and activates cooldown.
        let first = await router.transform(kind: .proofread, input: "first sentence")
        XCTAssertEqual(first, .success("embedded-answer"))
        XCTAssertEqual(apple.callCount, 1)
        XCTAssertEqual(embedded.callCount, 1)

        // 2. Subsequent proactive keystroke during the 30s cooldown routes directly to embedded without probing Apple.
        clock.set(start.addingTimeInterval(10.0))
        appleOutcome.set(.success("apple-recovered"))
        let second = await router.transform(kind: .proofread, input: "second sentence")
        XCTAssertEqual(second, .success("embedded-answer"))
        XCTAssertEqual(apple.callCount, 1, "Deferred backend must stay deprioritized during cooldown window")
        XCTAssertEqual(embedded.callCount, 2)

        // 3. After cooldown expires, Apple Foundation Models automatically resumes top priority.
        clock.set(start.addingTimeInterval(31.0))
        let third = await router.transform(kind: .proofread, input: "third sentence")
        XCTAssertEqual(third, .success("apple-recovered"))
        XCTAssertEqual(apple.callCount, 2, "Apple Foundation Models must resume priority after cooldown expiry")
        XCTAssertEqual(embedded.callCount, 2)
    }

    func testAutomaticModeNeverFallsBackOrCoolsDownOnCancellationInputOrRefusalErrors() async {
        let nonFallbackErrors: [AITransformError] = [
            .discarded,
            .guardrailViolation,
            .refusal
        ]

        for error in nonFallbackErrors {
            let apple = ScriptedTransformBackend(
                backendID: "apple.foundation",
                availabilityResult: .available,
                result: .failure(error)
            )
            let embedded = ScriptedTransformBackend(
                backendID: "local.embedded",
                availabilityResult: .available,
                result: .success("should-not-run")
            )
            let router = AITransformRouter(
                appleBackend: apple,
                embeddedBackend: embedded,
                localBackend: StaticProbeBackend(
                    backendID: "local.http",
                    availabilityResult: .unavailable(.localServerUnreachable)
                ),
                providerModeProvider: { .automatic },
                fallbackCooldownTTL: 30.0
            )

            let first = await router.transform(kind: .rewrite, input: "some text")
            XCTAssertEqual(first, .failure(error), "Must not fall back on \(error)")
            XCTAssertEqual(apple.callCount, 1)
            XCTAssertEqual(embedded.callCount, 0)

            // Verify no cooldown was recorded: a follow-up request still targets Apple first.
            let second = await router.transform(kind: .rewrite, input: "some text again")
            XCTAssertEqual(second, .failure(error))
            XCTAssertEqual(apple.callCount, 2, "Must not apply cooldown after \(error)")
            XCTAssertEqual(embedded.callCount, 0)
        }

        // Empty input and missing custom instructions short-circuit before hitting any backend.
        let apple = ScriptedTransformBackend(
            backendID: "apple.foundation",
            availabilityResult: .available,
            result: .success("unused")
        )
        let embedded = ScriptedTransformBackend(
            backendID: "local.embedded",
            availabilityResult: .available,
            result: .success("unused")
        )
        let router = AITransformRouter(
            appleBackend: apple,
            embeddedBackend: embedded,
            localBackend: StaticProbeBackend(
                backendID: "local.http",
                availabilityResult: .unavailable(.localServerUnreachable)
            ),
            providerModeProvider: { .automatic }
        )
        let emptyResult = await router.transform(kind: .proofread, input: "   ")
        XCTAssertEqual(emptyResult, .failure(.emptyInput))
        let missingResult = await router.transform(kind: .custom, input: "hello", customInstructions: "   ")
        XCTAssertEqual(missingResult, .failure(.missingInstructions))
        XCTAssertEqual(apple.callCount, 0)
        XCTAssertEqual(embedded.callCount, 0)
    }
}

// MARK: - Test Support

private final class StaticProbeBackend: AITransformBackend, @unchecked Sendable {
    let backendID: String
    private let availabilityResult: AIModelAvailability

    init(backendID: String, availabilityResult: AIModelAvailability) {
        self.backendID = backendID
        self.availabilityResult = availabilityResult
    }

    func availability() async -> AIModelAvailability {
        availabilityResult
    }

    func prewarm(kind _: AITransformKind, customInstructions _: String?) async {}

    func transform(
        kind _: AITransformKind,
        input: String,
        customInstructions _: String?
    ) async -> Result<String, AITransformError> {
        .success(input)
    }

    func transformStreaming(
        kind _: AITransformKind,
        input: String,
        customInstructions _: String?,
        after previous: AITransformDiscardHandle?,
        onPartial _: (@Sendable (String?) -> Void)?,
        completionQueue: DispatchQueue,
        completion: @escaping @Sendable (Result<String, AITransformError>) -> Void
    ) -> AITransformDiscardHandle {
        let once = AITransformOnceCompletion(queue: completionQueue, handler: completion)
        let handle = AITransformDiscardHandle(once: once)
        let task = Task {
            await previous?.settled()
            once.complete(.success(input))
        }
        handle.attach(task)
        return handle
    }
}

private final class CountingProbeBackend: AITransformBackend, @unchecked Sendable {
    let backendID = "stub.local.counting"
    private let lock = NSLock()
    private var probes = 0
    private let defaultResult: AIModelAvailability
    private let handler: (@Sendable () async -> AIModelAvailability)?

    var probeCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return probes
    }

    init(
        result: AIModelAvailability,
        handler: (@Sendable () async -> AIModelAvailability)? = nil
    ) {
        self.defaultResult = result
        self.handler = handler
    }

    func availability() async -> AIModelAvailability {
        lock.lock()
        probes += 1
        lock.unlock()
        if let handler {
            return await handler()
        }
        return defaultResult
    }

    func prewarm(kind _: AITransformKind, customInstructions _: String?) async {}

    func transform(
        kind _: AITransformKind,
        input: String,
        customInstructions _: String?
    ) async -> Result<String, AITransformError> {
        .success(input)
    }

    func transformStreaming(
        kind _: AITransformKind,
        input: String,
        customInstructions _: String?,
        after previous: AITransformDiscardHandle?,
        onPartial _: (@Sendable (String?) -> Void)?,
        completionQueue: DispatchQueue,
        completion: @escaping @Sendable (Result<String, AITransformError>) -> Void
    ) -> AITransformDiscardHandle {
        let once = AITransformOnceCompletion(queue: completionQueue, handler: completion)
        let handle = AITransformDiscardHandle(once: once)
        let task = Task {
            await previous?.settled()
            once.complete(.success(input))
        }
        handle.attach(task)
        return handle
    }
}

private final class LockedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    var count: Int {
        lock.withLock { value }
    }

    func increment() {
        lock.withLock { value += 1 }
    }
}

private actor AsyncProbeGate {
    private var entered = false
    private var released = false
    private var enterWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        entered = true
        let waiters = enterWaiters
        enterWaiters.removeAll()
        for waiter in waiters {
            waiter.resume()
        }
        if released { return }
        await withCheckedContinuation { continuation in
            releaseWaiters.append(continuation)
        }
    }

    func waitUntilEntered() async {
        if entered { return }
        await withCheckedContinuation { continuation in
            enterWaiters.append(continuation)
        }
    }

    func release() {
        released = true
        let waiters = releaseWaiters
        releaseWaiters.removeAll()
        for waiter in waiters {
            waiter.resume()
        }
    }
}

private final class ScriptedTransformBackend: AITransformBackend, @unchecked Sendable {
    let backendID: String
    private let lock = NSLock()
    private let availabilityResult: AIModelAvailability
    private let resultProvider: @Sendable () -> Result<String, AITransformError>
    private var calls = 0

    var callCount: Int {
        lock.withLock { calls }
    }

    init(
        backendID: String,
        availabilityResult: AIModelAvailability,
        result: Result<String, AITransformError>
    ) {
        self.backendID = backendID
        self.availabilityResult = availabilityResult
        self.resultProvider = { result }
    }

    init(
        backendID: String,
        availabilityResult: AIModelAvailability,
        resultProvider: @escaping @Sendable () -> Result<String, AITransformError>
    ) {
        self.backendID = backendID
        self.availabilityResult = availabilityResult
        self.resultProvider = resultProvider
    }

    func availability() async -> AIModelAvailability {
        availabilityResult
    }

    func prewarm(kind _: AITransformKind, customInstructions _: String?) async {}

    func transform(
        kind _: AITransformKind,
        input _: String,
        customInstructions _: String?
    ) async -> Result<String, AITransformError> {
        lock.withLock { calls += 1 }
        return resultProvider()
    }

    func transformStreaming(
        kind _: AITransformKind,
        input _: String,
        customInstructions _: String?,
        after previous: AITransformDiscardHandle?,
        onPartial _: (@Sendable (String?) -> Void)?,
        completionQueue: DispatchQueue,
        completion: @escaping @Sendable (Result<String, AITransformError>) -> Void
    ) -> AITransformDiscardHandle {
        let once = AITransformOnceCompletion(queue: completionQueue, handler: completion)
        let handle = AITransformDiscardHandle(once: once)
        let task = Task {
            await previous?.settled()
            self.lock.withLock { self.calls += 1 }
            once.complete(self.resultProvider())
        }
        handle.attach(task)
        return handle
    }
}

private final class MutableSendableBox<Value>: @unchecked Sendable {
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
