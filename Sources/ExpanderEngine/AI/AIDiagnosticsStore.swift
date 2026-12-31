import Foundation

/// In-memory record of recent on-device AI transform outcomes, for `DiagnosticReport`.
///
/// Why this exists: an AI failure used to leave no trace in the one artifact people actually
/// paste when something breaks. The stable failure class is retained because a diagnostic report
/// captures only a short OSLog window and a support request often arrives later. Provider error
/// prose is reduced to length plus a process-salted fingerprint: frameworks may echo input,
/// prompt fragments, endpoint bodies, and local paths in their descriptions.
///
/// Deliberately in-memory and process-scoped: this is a debugging aid, not telemetry. It is
/// never written to disk and never leaves the machine.
///
/// **Privacy:** stores only whitelisted transform/failure labels and content-free shape metadata.
/// The user's selected text, generated output, and provider descriptions are never retained.
public final class AIDiagnosticsStore: @unchecked Sendable {
    public static let shared = AIDiagnosticsStore(activitySink: ActivityHistoryStore.publish)

    /// Most recent failures retained; older entries are dropped.
    public static let capacity = 20

    public struct Failure: Equatable, Sendable {
        public let at: Date
        /// `AITransformKind.rawValue`.
        public let kind: String
        /// Short case label (`guardrailViolation`, `rateLimited`, …).
        public let error: String
        /// Content-free shape of provider detail (`detailChars`, `detailUTF8`, salted hash), or
        /// empty. Never the provider string itself.
        public let detail: String

        public init(at: Date, kind: String, error: String, detail: String) {
            self.at = at
            self.kind = kind
            self.error = error
            self.detail = detail
        }
    }

    /// One resolved selection read, for the report's `-- On-device AI --` section.
    ///
    /// "Prompt Enhance says no text is selected" was previously unfalsifiable from a diagnostic
    /// report: nothing recorded whether the read failed on Accessibility, Secure Input, a mute,
    /// a missing focused element, or a genuinely empty selection.
    ///
    /// **Privacy:** records the outcome label, the app, how many AX probes answered, and the
    /// *length* of what was read. Never the text.
    public struct SelectionRead: Equatable, Sendable {
        public let at: Date
        /// `live` / `cached`, or a `SelectionReader.Failure.diagnosticLabel`.
        public let outcome: String
        public let bundleID: String?
        /// Distinct focused elements the AX probes resolved.
        public let candidateCount: Int
        /// Character count of the resolved selection (0 on failure). Never the content.
        public let characters: Int
        /// Per-probe AX status, e.g. `systemWide:noValue appScoped:err-25212 chain:noValue`.
        ///
        /// `candidateCount: 0` alone cannot distinguish an app whose accessibility tree was
        /// never switched on from one that is timing out — and those need opposite fixes.
        public let probeSummary: String
        /// `SelectionReader.ReadVia.rawValue` — which AX attribute answered.
        ///
        /// Tells an app that answers the plain attribute apart from one that is marker-only,
        /// which is the difference between "works everywhere" and "works in AppKit apps".
        public let via: String
        /// Wall-clock cost of the read. A read that fails *and* took a second is a stalled app,
        /// not a missing selection.
        public let elapsedMilliseconds: Int

        public init(
            at: Date,
            outcome: String,
            bundleID: String?,
            candidateCount: Int,
            characters: Int,
            probeSummary: String = "",
            via: String = "",
            elapsedMilliseconds: Int = 0
        ) {
            self.at = at
            self.outcome = outcome
            self.bundleID = bundleID
            self.candidateCount = candidateCount
            self.characters = characters
            self.probeSummary = probeSummary
            self.via = via
            self.elapsedMilliseconds = elapsedMilliseconds
        }
    }

    /// Content-free timing and retry-amplification record for one AI transform run.
    ///
    /// Captures wall-clock latency, time to first publishable streamed snapshot (TTFT),
    /// generation call amplification (1+N line repair, policy retries, chunking), and prewarm
    /// state so slow transforms can be diagnosed from `DiagnosticReport` without retaining text.
    ///
    /// **Privacy:** stores only whitelisted `kind` and `outcome` labels plus numeric shape
    /// fields. Selected input and generated output are never retained.
    public struct TransformRun: Equatable, Sendable {
        public let at: Date
        /// Whitelisted `AITransformKind.rawValue` (or `"unknown"`).
        public let kind: String
        /// Whitelisted outcome label (`"success"`, `"discarded"`, or an error label).
        public let outcome: String
        /// Total wall-clock duration of the transform in milliseconds.
        public let elapsedMilliseconds: Int
        /// Wall-clock milliseconds until the first publishable streamed snapshot, or `nil`
        /// for non-streaming calls, local transforms, or failures before the first snapshot.
        public let timeToFirstTokenMilliseconds: Int?
        /// Number of `generateRaw` model invocations executed for this transform.
        public let generationCalls: Int
        /// Number of policy-violation re-roll attempts (`extraAttempt > 0` in `generateOnce`).
        public let policyRetries: Int
        /// Number of chunks executed (`0` for local/early-exit, `1` for single-shot, `N` for chunked).
        public let chunkCount: Int
        /// Whether the 1+N serial line-repair fallback fired after single-shot lost line breaks.
        public let usedLineRepair: Bool
        /// Whether a prewarmed session existed when this transform began.
        public let wasPrewarmed: Bool
        /// Character count of the input selection. Never the content.
        public let inputCharacters: Int
        /// Character count of the returned output (`0` on failure or discard). Never the content.
        public let outputCharacters: Int
        /// Cold XPC worker startup latency in milliseconds when this run launched the worker, or `nil`.
        public let workerLaunchMilliseconds: Int?
        /// Resident memory footprint (RSS in bytes) reported by the isolated XPC worker, or `nil`.
        public let workerRSSBytes: Int64?

        public init(
            at: Date = Date(),
            kind: String,
            outcome: String,
            elapsedMilliseconds: Int,
            timeToFirstTokenMilliseconds: Int? = nil,
            generationCalls: Int = 0,
            policyRetries: Int = 0,
            chunkCount: Int = 0,
            usedLineRepair: Bool = false,
            wasPrewarmed: Bool = false,
            inputCharacters: Int = 0,
            outputCharacters: Int = 0,
            workerLaunchMilliseconds: Int? = nil,
            workerRSSBytes: Int64? = nil
        ) {
            self.at = at
            self.kind = kind
            self.outcome = outcome
            self.elapsedMilliseconds = elapsedMilliseconds
            self.timeToFirstTokenMilliseconds = timeToFirstTokenMilliseconds
            self.generationCalls = generationCalls
            self.policyRetries = policyRetries
            self.chunkCount = chunkCount
            self.usedLineRepair = usedLineRepair
            self.wasPrewarmed = wasPrewarmed
            self.inputCharacters = inputCharacters
            self.outputCharacters = outputCharacters
            self.workerLaunchMilliseconds = workerLaunchMilliseconds
            self.workerRSSBytes = workerRSSBytes
        }
    }

    /// Content-free record of one isolated XPC worker termination / weight eviction event.
    ///
    /// **Privacy:** stores only a whitelisted eviction reason and numeric process/memory counters.
    public struct WorkerEviction: Equatable, Sendable {
        public let at: Date
        /// Whitelisted reason (`"idleTimeout"`, `"memoryPressure"`, `"manualUnload"`,
        /// `"connectionInvalidated"`, or `"unknown"`).
        public let reason: String
        public let workerPID: Int32?
        public let rssBeforeBytes: Int64
        public let reclaimedBytes: Int64
        public let elapsedMilliseconds: Int

        public init(
            at: Date = Date(),
            reason: String,
            workerPID: Int32? = nil,
            rssBeforeBytes: Int64 = 0,
            reclaimedBytes: Int64 = 0,
            elapsedMilliseconds: Int = 0
        ) {
            self.at = at
            self.reason = reason
            self.workerPID = workerPID
            self.rssBeforeBytes = max(0, rssBeforeBytes)
            self.reclaimedBytes = max(0, reclaimedBytes)
            self.elapsedMilliseconds = max(0, elapsedMilliseconds)
        }
    }

    /// Content-free timing and budget record for one local availability probe or interactive wait.
    ///
    /// **Privacy:** stores only whitelisted `outcome` labels and numeric timings. Endpoint URLs,
    /// hostnames, and response payloads are never retained.
    public struct AvailabilityProbe: Equatable, Sendable {
        public let at: Date
        /// Whitelisted outcome label (`"available"`, `"unavailable"`, `"budgetExceeded"`,
        /// `"superseded"`, `"cacheHit"`, `"invalidEndpoint"`, or `"unknown"`).
        public let outcome: String
        /// Wall-clock duration of the probe or interactive wait in milliseconds.
        public let elapsedMilliseconds: Int
        /// Whether an interactive caller returned early because its probe budget elapsed.
        public let hitInteractiveBudget: Bool
        /// Whether this caller coalesced onto an already in-flight probe task.
        public let coalesced: Bool
        /// Configured interactive budget in milliseconds, or `nil` for unbounded probes.
        public let interactiveBudgetMilliseconds: Int?

        public init(
            at: Date = Date(),
            outcome: String,
            elapsedMilliseconds: Int,
            hitInteractiveBudget: Bool = false,
            coalesced: Bool = false,
            interactiveBudgetMilliseconds: Int? = nil
        ) {
            self.at = at
            self.outcome = outcome
            self.elapsedMilliseconds = elapsedMilliseconds
            self.hitInteractiveBudget = hitInteractiveBudget
            self.coalesced = coalesced
            self.interactiveBudgetMilliseconds = interactiveBudgetMilliseconds
        }
    }

    /// Content-free record of one speculative preemption or keystroke cancellation event.
    ///
    /// **Privacy:** stores only whitelisted `reason` labels, numeric cancellation latency,
    /// and a timeout boolean. User text and prompt content are never retained.
    public struct PreemptionEvent: Equatable, Sendable {
        public let at: Date
        /// Whitelisted reason (`"explicitTakeover"`, `"newerSpeculative"`, `"keystroke"`, `"unknown"`).
        public let reason: String
        /// Wall-clock milliseconds spent waiting for the discarded speculative handle to settle.
        public let cancellationLatencyMilliseconds: Int
        /// Whether waiting on `settled()` hit the bounded preemption timeout.
        public let timedOut: Bool

        public init(
            at: Date = Date(),
            reason: String,
            cancellationLatencyMilliseconds: Int,
            timedOut: Bool = false
        ) {
            self.at = at
            self.reason = reason
            self.cancellationLatencyMilliseconds = cancellationLatencyMilliseconds
            self.timedOut = timedOut
        }
    }

    /// Content-free record of one proactive or fallback prewarm attempt.
    ///
    /// **Privacy:** stores only whitelisted `trigger` and `skipReason` labels plus a boolean
    /// hit state. User text and prompt content are never retained.
    public struct PrewarmEvent: Equatable, Sendable {
        public let at: Date
        /// Whitelisted trigger (`"typingStart"`, `"focusChange"`, `"actionPanel"`, `"router"`, `"unknown"`).
        public let trigger: String
        /// Whether `prewarm(promptPrefix:)` actually executed (true) or was skipped (false).
        public let didPrewarm: Bool
        /// Whitelisted skip reason (`"none"`, `"cooldown"`, `"explicitInFlight"`, `"disabled"`, `"unavailable"`, `"unknown"`).
        public let skipReason: String

        public init(
            at: Date = Date(),
            trigger: String,
            didPrewarm: Bool,
            skipReason: String = "none"
        ) {
            self.at = at
            self.trigger = trigger
            self.didPrewarm = didPrewarm
            self.skipReason = skipReason
        }
    }

    private let lock = UnfairLock()
    private var failures: [Failure] = []
    private var failureObservedCount = 0
    private var successCount = 0
    private var lastSuccessAt: Date?
    private var lastSuccessKind: String?
    private var selectionReads: [SelectionRead] = []
    private var selectionReadObservedCount = 0
    private var transformRuns: [TransformRun] = []
    private var transformRunObservedCount = 0
    private var availabilityProbes: [AvailabilityProbe] = []
    private var availabilityProbeObservedCount = 0
    private var workerEvictions: [WorkerEviction] = []
    private var workerEvictionObservedCount = 0
    private var preemptionEvents: [PreemptionEvent] = []
    private var preemptionObservedCount = 0
    private var prewarmEvents: [PrewarmEvent] = []
    private var prewarmObservedCount = 0
    private var prewarmExecutedCount = 0
    private let activitySink: ((ActivitySignal) -> Void)?

    private static let allowedKinds: Set<String> = Set(AITransformKind.allCases.map(\.rawValue))
        .union(["injection-boundary"])
    private static let allowedErrors: Set<String> = [
        "assetsUnavailable",
        "cloudAPIKeyMissing",
        "cloudAuthenticationFailed",
        "cloudConsentRequired",
        "cloudKeychainUnavailable",
        "cloudProviderUnreachable",
        "cloudQuotaExhausted",
        "cloudRequestTimedOut",
        "cloudResponseTooLarge",
        "concurrentRequests",
        "decodingFailure",
        "deferredBySystem",
        "emptyOutput",
        "exceededContextWindowSize",
        "guardrailViolation",
        "languageDrift",
        "localEndpointInvalid",
        "localResponseTooLarge",
        "localServerUnreachable",
        "promptEcho",
        "rateLimited",
        "refusal",
        "refusalProse",
        "responseTruncated",
        "unexpectedRewrite",
        "unknown",
        "unsupportedGuide",
        "unsupportedLanguageOrLocale"
    ]
    private static let allowedOutcomes: Set<String> = allowedErrors.union([
        "busy",
        "discarded",
        "emptyInput",
        "failure",
        "inputTooLarge",
        "missingInstructions",
        "success",
        "unavailable"
    ])
    private static let allowedProbeOutcomes: Set<String> = [
        "available",
        "budgetExceeded",
        "cacheHit",
        "invalidEndpoint",
        "superseded",
        "unavailable",
        "unknown"
    ]
    private static let allowedEvictionReasons: Set<String> = [
        "connectionInvalidated",
        "idleTimeout",
        "manualUnload",
        "memoryPressure",
        "unknown"
    ]
    private static let allowedPreemptionReasons: Set<String> = [
        "explicitTakeover",
        "keystroke",
        "newerSpeculative",
        "unknown"
    ]
    private static let allowedPrewarmTriggers: Set<String> = [
        "actionPanel",
        "focusChange",
        "router",
        "typingStart",
        "unknown"
    ]
    private static let allowedPrewarmSkipReasons: Set<String> = [
        "cooldown",
        "disabled",
        "explicitInFlight",
        "none",
        "unavailable",
        "unknown"
    ]
    private static let detailHashCharacterLimit = 4_096

    public init() {
        activitySink = nil
    }

    init(activitySink: @escaping (ActivitySignal) -> Void) {
        self.activitySink = activitySink
    }

    // MARK: - Recording

    public func recordFailure(
        kind: String,
        error: String,
        detail: String,
        at date: Date = Date()
    ) {
        let safeKind = Self.allowedKinds.contains(kind) ? kind : "unknown"
        let safeError = Self.allowedErrors.contains(error) ? error : "unknown"
        let safeDetail = Self.contentFreeDetailSummary(detail)
        lock.lock()
        failureObservedCount = Saturating.adding(failureObservedCount, 1)
        failures.append(Failure(at: date, kind: safeKind, error: safeError, detail: safeDetail))
        if failures.count > Self.capacity {
            failures.removeFirst(failures.count - Self.capacity)
        }
        lock.unlock()
        activitySink?(.aiFailed)
    }

    public func recordSuccess(kind: String, at date: Date = Date()) {
        lock.lock()
        successCount += 1
        lastSuccessAt = date
        lastSuccessKind = Self.allowedKinds.contains(kind) ? kind : "unknown"
        lock.unlock()
    }

    private static func contentFreeDetailSummary(_ detail: String) -> String {
        guard !detail.isEmpty else { return "" }
        let sample = String(detail.prefix(detailHashCharacterLimit))
        return "detailChars=\(detail.count) detailUTF8=\(detail.utf8.count)"
            + " detailHash=\(DiagnosticPrivacy.fingerprint(sample, domain: "ai-failure-detail"))"
            + " detailSampled=\(detail.count > detailHashCharacterLimit)"
    }

    public func recordSelectionRead(
        outcome: String,
        bundleID: String?,
        candidateCount: Int,
        characters: Int,
        probeSummary: String = "",
        via: String = "",
        elapsedMilliseconds: Int = 0,
        at date: Date = Date()
    ) {
        let safeOutcome = DiagnosticPrivacy.boundedIdentifier(
            outcome,
            label: "selectionOutcome",
            domain: "ai-selection-outcome"
        )
        let safeBundleID = bundleID.map {
            DiagnosticPrivacy.boundedIdentifier(
                $0,
                label: "selectionBundleID",
                domain: "ai-selection-bundle-id"
            )
        }
        let safeProbeSummary = DiagnosticPrivacy.boundedIdentifier(
            probeSummary,
            label: "selectionProbes",
            domain: "ai-selection-probes"
        )
        let safeVia = DiagnosticPrivacy.boundedIdentifier(
            via,
            label: "selectionVia",
            domain: "ai-selection-via"
        )
        lock.lock()
        selectionReadObservedCount = Saturating.adding(selectionReadObservedCount, 1)
        selectionReads.append(
            SelectionRead(
                at: date,
                outcome: safeOutcome,
                bundleID: safeBundleID,
                candidateCount: candidateCount,
                characters: characters,
                probeSummary: safeProbeSummary,
                via: safeVia,
                elapsedMilliseconds: elapsedMilliseconds
            )
        )
        if selectionReads.count > Self.capacity {
            selectionReads.removeFirst(selectionReads.count - Self.capacity)
        }
        lock.unlock()
    }

    public func recordTransformRun(_ run: TransformRun) {
        let sanitized = TransformRun(
            at: run.at,
            kind: Self.allowedKinds.contains(run.kind) ? run.kind : "unknown",
            outcome: Self.allowedOutcomes.contains(run.outcome) ? run.outcome : "unknown",
            elapsedMilliseconds: max(0, run.elapsedMilliseconds),
            timeToFirstTokenMilliseconds: run.timeToFirstTokenMilliseconds.map { max(0, $0) },
            generationCalls: max(0, run.generationCalls),
            policyRetries: max(0, run.policyRetries),
            chunkCount: max(0, run.chunkCount),
            usedLineRepair: run.usedLineRepair,
            wasPrewarmed: run.wasPrewarmed,
            inputCharacters: max(0, run.inputCharacters),
            outputCharacters: max(0, run.outputCharacters),
            workerLaunchMilliseconds: run.workerLaunchMilliseconds.map { max(0, $0) },
            workerRSSBytes: run.workerRSSBytes.map { max(0, $0) }
        )
        lock.lock()
        transformRunObservedCount = Saturating.adding(transformRunObservedCount, 1)
        transformRuns.append(sanitized)
        if transformRuns.count > Self.capacity {
            transformRuns.removeFirst(transformRuns.count - Self.capacity)
        }
        lock.unlock()
    }

    public func recordWorkerEviction(_ eviction: WorkerEviction) {
        let sanitized = WorkerEviction(
            at: eviction.at,
            reason: Self.allowedEvictionReasons.contains(eviction.reason) ? eviction.reason : "unknown",
            workerPID: eviction.workerPID,
            rssBeforeBytes: max(0, eviction.rssBeforeBytes),
            reclaimedBytes: max(0, eviction.reclaimedBytes),
            elapsedMilliseconds: max(0, eviction.elapsedMilliseconds)
        )
        lock.lock()
        workerEvictionObservedCount = Saturating.adding(workerEvictionObservedCount, 1)
        workerEvictions.append(sanitized)
        if workerEvictions.count > Self.capacity {
            workerEvictions.removeFirst(workerEvictions.count - Self.capacity)
        }
        lock.unlock()
    }

    public func recordAvailabilityProbe(_ probe: AvailabilityProbe) {
        let sanitized = AvailabilityProbe(
            at: probe.at,
            outcome: Self.allowedProbeOutcomes.contains(probe.outcome) ? probe.outcome : "unknown",
            elapsedMilliseconds: max(0, probe.elapsedMilliseconds),
            hitInteractiveBudget: probe.hitInteractiveBudget,
            coalesced: probe.coalesced,
            interactiveBudgetMilliseconds: probe.interactiveBudgetMilliseconds.map { max(0, $0) }
        )
        lock.lock()
        availabilityProbeObservedCount = Saturating.adding(availabilityProbeObservedCount, 1)
        availabilityProbes.append(sanitized)
        if availabilityProbes.count > Self.capacity {
            availabilityProbes.removeFirst(availabilityProbes.count - Self.capacity)
        }
        lock.unlock()
    }

    public func recordSpeculativePreemption(_ event: PreemptionEvent) {
        let sanitized = PreemptionEvent(
            at: event.at,
            reason: Self.allowedPreemptionReasons.contains(event.reason) ? event.reason : "unknown",
            cancellationLatencyMilliseconds: max(0, event.cancellationLatencyMilliseconds),
            timedOut: event.timedOut
        )
        lock.lock()
        preemptionObservedCount = Saturating.adding(preemptionObservedCount, 1)
        preemptionEvents.append(sanitized)
        if preemptionEvents.count > Self.capacity {
            preemptionEvents.removeFirst(preemptionEvents.count - Self.capacity)
        }
        lock.unlock()
    }

    public func recordPrewarmEvent(_ event: PrewarmEvent) {
        let sanitized = PrewarmEvent(
            at: event.at,
            trigger: Self.allowedPrewarmTriggers.contains(event.trigger) ? event.trigger : "unknown",
            didPrewarm: event.didPrewarm,
            skipReason: Self.allowedPrewarmSkipReasons.contains(event.skipReason) ? event.skipReason : "unknown"
        )
        lock.lock()
        prewarmObservedCount = Saturating.adding(prewarmObservedCount, 1)
        if sanitized.didPrewarm {
            prewarmExecutedCount = Saturating.adding(prewarmExecutedCount, 1)
        }
        prewarmEvents.append(sanitized)
        if prewarmEvents.count > Self.capacity {
            prewarmEvents.removeFirst(prewarmEvents.count - Self.capacity)
        }
        lock.unlock()
    }

    public func reset() {
        lock.lock()
        failures.removeAll()
        failureObservedCount = 0
        successCount = 0
        lastSuccessAt = nil
        lastSuccessKind = nil
        selectionReads.removeAll()
        selectionReadObservedCount = 0
        transformRuns.removeAll()
        transformRunObservedCount = 0
        availabilityProbes.removeAll()
        availabilityProbeObservedCount = 0
        workerEvictions.removeAll()
        workerEvictionObservedCount = 0
        preemptionEvents.removeAll()
        preemptionObservedCount = 0
        prewarmEvents.removeAll()
        prewarmObservedCount = 0
        prewarmExecutedCount = 0
        lock.unlock()
    }

    // MARK: - Reading

    public func recentFailures() -> [Failure] {
        lock.lock()
        let snapshot = failures
        lock.unlock()
        return snapshot
    }

    public func recentSelectionReads() -> [SelectionRead] {
        lock.lock()
        let snapshot = selectionReads
        lock.unlock()
        return snapshot
    }

    public func recentTransformRuns() -> [TransformRun] {
        lock.lock()
        let snapshot = transformRuns
        lock.unlock()
        return snapshot
    }

    public func recentAvailabilityProbes() -> [AvailabilityProbe] {
        lock.lock()
        let snapshot = availabilityProbes
        lock.unlock()
        return snapshot
    }

    public func recentWorkerEvictions() -> [WorkerEviction] {
        lock.lock()
        let snapshot = workerEvictions
        lock.unlock()
        return snapshot
    }

    public func recentPreemptionEvents() -> [PreemptionEvent] {
        lock.lock()
        let snapshot = preemptionEvents
        lock.unlock()
        return snapshot
    }

    public func preemptionCount() -> Int {
        lock.lock()
        let count = preemptionObservedCount
        lock.unlock()
        return count
    }

    public func recentPrewarmEvents() -> [PrewarmEvent] {
        lock.lock()
        let snapshot = prewarmEvents
        lock.unlock()
        return snapshot
    }

    public func prewarmHitCount() -> Int {
        lock.lock()
        let count = prewarmExecutedCount
        lock.unlock()
        return count
    }

    public func successes() -> Int {
        lock.lock()
        let count = successCount
        lock.unlock()
        return count
    }

    /// Formatted body for the report's `-- On-device AI --` section.
    ///
    /// `availabilityLine` / `enabled` / `localeNote` are passed in so this type stays free of
    /// any FoundationModels or preferences dependency (and remains testable without a model).
    public func diagnosticLines(
        enabled: Bool,
        availability: String,
        localeNote: String?,
        iso: ISO8601DateFormatter
    ) -> [String] {
        lock.lock()
        let snapshot = failures
        let observedFailures = failureObservedCount
        let successes = successCount
        let successAt = lastSuccessAt
        let successKind = lastSuccessKind
        let reads = selectionReads
        let observedReads = selectionReadObservedCount
        let runs = transformRuns
        let observedRuns = transformRunObservedCount
        let probes = availabilityProbes
        let observedProbes = availabilityProbeObservedCount
        let evictions = workerEvictions
        let observedEvictions = workerEvictionObservedCount
        let preemptions = preemptionEvents
        let observedPreemptions = preemptionObservedCount
        let prewarms = prewarmEvents
        let observedPrewarms = prewarmObservedCount
        let executedPrewarms = prewarmExecutedCount
        lock.unlock()

        var lines = [
            "Enabled: \(enabled)",
            "Availability: \(availability)"
        ]
        if let localeNote {
            lines.append("Locale: \(localeNote)")
        }
        lines.append(
            "Transforms this session: \(successes) succeeded, \(observedFailures) failed"
                + (observedFailures > snapshot.count
                    ? " (retained \(snapshot.count)/\(Self.capacity); dropped \(observedFailures - snapshot.count))"
                    : "")
        )

        if let successAt {
            lines.append(
                "Last success: \(iso.string(from: successAt)) kind=\(successKind ?? "?")"
            )
        } else {
            lines.append("Last success: (none)")
        }

        guard let last = snapshot.last else {
            lines.append("Last failure: (none)")
            lines.append(contentsOf: Self.transformRunLines(
                runs,
                observedCount: observedRuns,
                iso: iso
            ))
            lines.append(contentsOf: Self.availabilityProbeLines(
                probes,
                observedCount: observedProbes,
                iso: iso
            ))
            lines.append(contentsOf: Self.workerEvictionLines(
                evictions,
                observedCount: observedEvictions,
                iso: iso
            ))
            lines.append(contentsOf: Self.schedulerLines(
                preemptions: preemptions,
                observedPreemptions: observedPreemptions,
                prewarms: prewarms,
                observedPrewarms: observedPrewarms,
                executedPrewarms: executedPrewarms
            ))
            lines.append(contentsOf: Self.selectionReadLines(
                reads,
                observedCount: observedReads,
                iso: iso
            ))
            return lines
        }
        lines.append(
            "Last failure: \(iso.string(from: last.at)) kind=\(last.kind) error=\(last.error)"
        )
        lines.append("  detail: \(last.detail.isEmpty ? "(none provided)" : last.detail)")

        // A repeated error class is the signal worth surfacing — one guardrail refusal is
        // noise, five on the same kind is a reproducible problem.
        if snapshot.count > 1 {
            var counts: [String: Int] = [:]
            for failure in snapshot {
                counts[failure.error, default: 0] += 1
            }
            let summary = counts
                .sorted { ($0.value, $0.key) > ($1.value, $1.key) }
                .map { "\($0.key)=\($0.value)" }
                .joined(separator: " ")
            lines.append("Failure breakdown: \(summary)")
        }
        lines.append(contentsOf: Self.transformRunLines(
            runs,
            observedCount: observedRuns,
            iso: iso
        ))
        lines.append(contentsOf: Self.availabilityProbeLines(
            probes,
            observedCount: observedProbes,
            iso: iso
        ))
        lines.append(contentsOf: Self.workerEvictionLines(
            evictions,
            observedCount: observedEvictions,
            iso: iso
        ))
        lines.append(contentsOf: Self.schedulerLines(
            preemptions: preemptions,
            observedPreemptions: observedPreemptions,
            prewarms: prewarms,
            observedPrewarms: observedPrewarms,
            executedPrewarms: executedPrewarms
        ))
        lines.append(contentsOf: Self.selectionReadLines(
            reads,
            observedCount: observedReads,
            iso: iso
        ))
        return lines
    }

    /// `-- On-device AI --` summary of recent transform timing and retry amplification.
    static func transformRunLines(
        _ runs: [TransformRun],
        observedCount: Int? = nil,
        iso: ISO8601DateFormatter
    ) -> [String] {
        guard let last = runs.last else {
            return ["Transform timing: (none this session)"]
        }
        let observed = max(runs.count, max(0, observedCount ?? runs.count))
        var lines = [
            "Transform timing: \(observed) runs"
                + (observed > runs.count
                    ? " (retained \(runs.count)/\(capacity); dropped \(observed - runs.count))"
                    : "")
        ]
        let ttftSegment = last.timeToFirstTokenMilliseconds.map { " ttftMs=\($0)" } ?? ""
        let workerLaunchSegment = last.workerLaunchMilliseconds.map { " workerLaunchMs=\($0)" } ?? ""
        let workerRSSSegment = last.workerRSSBytes.map { " workerRSSBytes=\($0)" } ?? ""
        lines.append(
            "Last transform run: \(iso.string(from: last.at)) kind=\(last.kind) "
                + "outcome=\(last.outcome) elapsedMs=\(last.elapsedMilliseconds)"
                + ttftSegment
                + " calls=\(last.generationCalls) retries=\(last.policyRetries) "
                + "chunks=\(last.chunkCount) lineRepair=\(last.usedLineRepair) "
                + "prewarmed=\(last.wasPrewarmed) inChars=\(last.inputCharacters) "
                + "outChars=\(last.outputCharacters)"
                + workerLaunchSegment
                + workerRSSSegment
        )
        let sortedElapsed = runs.map(\.elapsedMilliseconds).sorted()
        let medianElapsed = sortedElapsed[sortedElapsed.count / 2]
        let maxElapsed = sortedElapsed.last ?? 0
        let ttfts = runs.compactMap(\.timeToFirstTokenMilliseconds).sorted()
        let ttftSummary: String
        if ttfts.isEmpty {
            ttftSummary = "ttftMs=n/a"
        } else {
            let medianTTFT = ttfts[ttfts.count / 2]
            let maxTTFT = ttfts.last ?? 0
            ttftSummary = "ttftMs=p50:\(medianTTFT)/max:\(maxTTFT)"
        }
        let totalCalls = runs.reduce(0) { $0 + $1.generationCalls }
        let totalRetries = runs.reduce(0) { $0 + $1.policyRetries }
        let lineRepairRuns = runs.filter(\.usedLineRepair).count
        let prewarmedRuns = runs.filter(\.wasPrewarmed).count
        lines.append(
            "Transform timing summary: elapsedMs=p50:\(medianElapsed)/max:\(maxElapsed) "
                + "\(ttftSummary) calls=\(totalCalls) policyRetries=\(totalRetries) "
                + "lineRepairs=\(lineRepairRuns) prewarmed=\(prewarmedRuns)/\(runs.count)"
        )
        return lines
    }

    /// `-- On-device AI --` summary of recent local availability probes and interactive budget fallbacks.
    static func availabilityProbeLines(
        _ probes: [AvailabilityProbe],
        observedCount: Int? = nil,
        iso: ISO8601DateFormatter
    ) -> [String] {
        guard let last = probes.last else {
            return ["Availability probes: (none this session)"]
        }
        let observed = max(probes.count, max(0, observedCount ?? probes.count))
        var lines = [
            "Availability probes: \(observed)"
                + (observed > probes.count
                    ? " (retained \(probes.count)/\(capacity); dropped \(observed - probes.count))"
                    : "")
        ]
        let budgetSegment = last.interactiveBudgetMilliseconds.map { " budgetMs=\($0)" } ?? ""
        lines.append(
            "Last availability probe: \(iso.string(from: last.at)) outcome=\(last.outcome) "
                + "elapsedMs=\(last.elapsedMilliseconds)"
                + budgetSegment
                + " hitBudget=\(last.hitInteractiveBudget) coalesced=\(last.coalesced)"
        )
        let sortedElapsed = probes.map(\.elapsedMilliseconds).sorted()
        let medianElapsed = sortedElapsed[sortedElapsed.count / 2]
        let maxElapsed = sortedElapsed.last ?? 0
        let budgetHits = probes.filter(\.hitInteractiveBudget).count
        let coalescedCount = probes.filter(\.coalesced).count
        lines.append(
            "Availability probe summary: elapsedMs=p50:\(medianElapsed)/max:\(maxElapsed) "
                + "budgetExceeded=\(budgetHits) coalesced=\(coalescedCount)/\(probes.count)"
        )
        return lines
    }

    /// `-- On-device AI --` summary of embedded XPC worker evictions and RSS reclamation.
    static func workerEvictionLines(
        _ evictions: [WorkerEviction],
        observedCount: Int? = nil,
        iso: ISO8601DateFormatter
    ) -> [String] {
        guard let last = evictions.last else {
            return []
        }
        let observed = max(evictions.count, max(0, observedCount ?? evictions.count))
        var lines = [
            "Worker evictions: \(observed)"
                + (observed > evictions.count
                    ? " (retained \(evictions.count)/\(capacity); dropped \(observed - evictions.count))"
                    : "")
        ]
        let pidSegment = last.workerPID.map { " pid=\($0)" } ?? ""
        lines.append(
            "Last worker eviction: \(iso.string(from: last.at)) reason=\(last.reason)"
                + pidSegment
                + " rssBeforeBytes=\(last.rssBeforeBytes) reclaimedBytes=\(last.reclaimedBytes)"
                + " elapsedMs=\(last.elapsedMilliseconds)"
        )
        return lines
    }

    /// `-- On-device AI --` summary of speculative preemptions, cancellation latency, and prewarm hits.
    static func schedulerLines(
        preemptions: [PreemptionEvent],
        observedPreemptions: Int,
        prewarms: [PrewarmEvent],
        observedPrewarms: Int,
        executedPrewarms: Int
    ) -> [String] {
        var lines: [String] = []
        if !preemptions.isEmpty || observedPreemptions > 0 {
            let sortedLatencies = preemptions.map(\.cancellationLatencyMilliseconds).sorted()
            let medianMs = sortedLatencies.isEmpty ? 0 : sortedLatencies[sortedLatencies.count / 2]
            let maxMs = sortedLatencies.last ?? 0
            let timeouts = preemptions.filter(\.timedOut).count
            lines.append(
                "Speculative preemptions: \(max(preemptions.count, observedPreemptions)) "
                    + "cancelMs=p50:\(medianMs)/max:\(maxMs) timeouts=\(timeouts)"
            )
        }
        if !prewarms.isEmpty || observedPrewarms > 0 {
            let observed = max(prewarms.count, observedPrewarms)
            let lastTrigger = prewarms.last?.trigger ?? "unknown"
            lines.append(
                "Prewarm hits: \(executedPrewarms)/\(observed) lastTrigger=\(lastTrigger)"
            )
        }
        return lines
    }

    /// `-- On-device AI --` tail describing how selection reads resolved.
    ///
    /// The last read is spelled out because it is almost always *the* read the user is
    /// complaining about; the histogram below it separates "one unlucky read" from "this app
    /// never reports a selection".
    static func selectionReadLines(
        _ reads: [SelectionRead],
        observedCount: Int? = nil,
        iso: ISO8601DateFormatter
    ) -> [String] {
        guard let last = reads.last else {
            return ["Selection reads: (none this session)"]
        }
        let observed = max(reads.count, max(0, observedCount ?? reads.count))
        var lines = [
            "Selection reads: \(observed)"
                + (observed > reads.count
                    ? " (retained \(reads.count)/\(capacity); dropped \(observed - reads.count))"
                    : "")
        ]
        lines.append(
            "Last selection read: \(iso.string(from: last.at)) outcome=\(last.outcome) "
                + "app=\(last.bundleID ?? "(unknown)") axCandidates=\(last.candidateCount) "
                + "chars=\(last.characters)"
                + (last.via.isEmpty ? "" : " via=\(last.via)")
                + (last.elapsedMilliseconds > 0 ? " elapsedMs=\(last.elapsedMilliseconds)" : "")
        )
        if !last.probeSummary.isEmpty {
            lines.append("Last selection AX probes: \(last.probeSummary)")
        }
        var counts: [String: Int] = [:]
        for read in reads {
            counts[read.outcome, default: 0] += 1
        }
        let summary = counts
            .sorted { ($0.value, $0.key) > ($1.value, $1.key) }
            .map { "\($0.key)=\($0.value)" }
            .joined(separator: " ")
        lines.append("Selection read breakdown: \(summary)")

        // Which attribute answers, per app. This is the line that says "this app is marker-only"
        // or "this app never answers anything", which no amount of outcome counting can.
        let viaCounts = reads
            .filter { !$0.via.isEmpty && $0.via != "unknown" }
            .reduce(into: [String: Int]()) { $0[$1.via, default: 0] += 1 }
        if !viaCounts.isEmpty {
            let viaSummary = viaCounts
                .sorted { ($0.value, $0.key) > ($1.value, $1.key) }
                .map { "\($0.key)=\($0.value)" }
                .joined(separator: " ")
            lines.append("Selection read attributes: \(viaSummary)")
        }
        return lines
    }
}
