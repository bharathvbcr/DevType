import Foundation

/// §3.2: Bounded inject outcomes and per-app delivery aggregates.
///
/// Inject telemetry used to be a single overwritten variable
/// (`PermissionCoordinator.lastInjectOutcome`), so five outcomes and a dozen refuse reasons all
/// collapsed into one slot. You could not answer "does expansion work in Slack?", "which refuse
/// reason dominates?", or "how often does the paste hold time out?".
///
/// This keeps the last `capacity` outcomes with the fields `debugLogInject` already computes but
/// only wrote under the opt-in `DebugTrace` default.
public final class InjectTelemetryLog {
    public static let shared = InjectTelemetryLog()

    public static let defaultCapacity = 256

    public struct Entry: Equatable {
        public let timestamp: Date
        /// Frontmost bundle ID at inject time (nil when unknown).
        public let bundleID: String?
        /// Inject path taken: "ax", "axPlusHID", "clipboard", "hid", … (nil when not recorded).
        public let path: String?
        public let outcome: PermissionCoordinator.InjectOutcome
        /// Refuse reason, when the outcome carries one.
        public let reason: String?

        public init(
            timestamp: Date = Date(),
            bundleID: String?,
            path: String?,
            outcome: PermissionCoordinator.InjectOutcome,
            reason: String?
        ) {
            self.timestamp = timestamp
            self.bundleID = bundleID
            self.path = path
            self.outcome = outcome
            self.reason = reason
        }

        /// Text reached the field and AX confirmed it.
        public var isVerifiedSuccess: Bool {
            outcome == .succeeded
        }

        /// Events were posted, but field delivery could not be verified.
        public var isUnverifiedDelivery: Bool {
            switch outcome {
            case .postedUnverified, .degradedAXOnly:
                return true
            case .succeeded, .refused, .failedSilent:
                return false
            }
        }
    }

    /// Per-bundle rollup returned by `statsByBundle()`.
    public struct BundleStats: Equatable {
        public var total: Int = 0
        public var succeeded: Int = 0
        public var deliveredUnverified: Int = 0
        public var refused: Int = 0
        public var failed: Int = 0

        public init() {}

        /// Fraction of all attempts whose field delivery was verified.
        public var successRatio: Double {
            guard total > 0 else { return 0 }
            return Double(succeeded) / Double(total)
        }
    }

    /// §8.1: the three events that can put text in the field *twice*, counted per app.
    ///
    /// Deliberately not inject outcomes — one expansion that duplicates text is still exactly one
    /// `Entry`, which is why the outcome histogram said `succeeded=14 failedSilent=1` while the
    /// user was looking at doubled text. These count the actions instead: a second ⌘V posted for a
    /// single expansion, and a trigger written back after a paste we could not see. A healthy app
    /// reports zero of both; a non-zero `pasteRetries` is the duplicate-expansion signature.
    public struct DuplicateRiskCounters: Equatable {
        /// Second (or later) ⌘V posted inside one expansion, on a confirmed-missing verdict.
        public var pasteRetries: Int = 0
        /// Trigger text written back after a paste was judged failed.
        public var triggerRestores: Int = 0
        /// `.failed` verdicts ignored because this app's AX cannot testify about delivery. These
        /// are the ones that *would* have re-pasted before the fix — useful for confirming the
        /// guard is doing work rather than sitting idle.
        public var suppressedMissVerdicts: Int = 0
        /// §8.3: keystrokes held during a delivery and replayed after it. Each one is a character
        /// that would previously have landed *in front of* the expansion — the `aScholarLM` bug.
        /// Non-zero here is the fix working, not a problem.
        public var typeAheadReplays: Int = 0
        public var typeAheadCharacters: Int = 0

        public init() {}

        public var hasDuplicateRisk: Bool { pasteRetries > 0 || triggerRestores > 0 }

        public var isEmpty: Bool {
            pasteRetries == 0 && triggerRestores == 0 && suppressedMissVerdicts == 0
                && typeAheadReplays == 0
        }
    }

    /// §8.12: how long our payload actually stayed on the pasteboard when nothing proved the host
    /// read it.
    ///
    /// The wrong-text-pasted bug was invisible in every existing counter: the expansion recorded
    /// `postedUnverified` (a normal-looking outcome) while the user watched their old clipboard
    /// appear. These numbers make the *residency* itself reportable, so a recurrence can be read
    /// off a diagnostic report instead of reconstructed from timestamps.
    public struct ClipboardHoldCounters: Equatable {
        /// Pastes released with no evidence the host ever read the board.
        public var unverifiedHolds: Int = 0
        /// Of those, how many were extended because the app had stopped answering AX.
        public var stallExtensions: Int = 0
        /// Longest observed residency, milliseconds.
        public var maxHeldMillis: Int = 0

        public init() {}

        public var isEmpty: Bool { unverifiedHolds == 0 && stallExtensions == 0 }
    }

    /// One completed trigger-to-delivery expansion's stage durations, stored in the bounded ring.
    /// Carries only numeric durations and the target bundle ID — never snippet or clipboard text.
    public struct StageLatencyEntry: Equatable, Sendable {
        public let timestamp: Date
        public let bundleID: String?
        public let durations: ExpansionTrace.StageDurations

        public init(
            timestamp: Date = Date(),
            bundleID: String?,
            durations: ExpansionTrace.StageDurations
        ) {
            self.timestamp = timestamp
            self.bundleID = bundleID
            self.durations = durations
        }
    }

    /// Bounded per-bundle sample window for computing p50 and p90 stage latency rollups in
    /// `DiagnosticReport`.
    public struct StageLatencyRollup: Equatable, Sendable {
        public static let maxSamplesPerBundle = 32

        public private(set) var sampleCount: Int = 0
        public private(set) var samples: [ExpansionTrace.StageDurations] = []

        public init() {}

        public var isEmpty: Bool { samples.isEmpty }

        public mutating func record(_ durations: ExpansionTrace.StageDurations) {
            sampleCount = Saturating.incrementing(sampleCount)
            samples.append(durations)
            if samples.count > Self.maxSamplesPerBundle {
                samples.removeFirst(samples.count - Self.maxSamplesPerBundle)
            }
        }

        public func percentileMillis(
            _ fraction: Double,
            stage: KeyPath<ExpansionTrace.StageDurations, TimeInterval>
        ) -> Int {
            let values = samples.map { $0[keyPath: stage] }
            guard let seconds = InjectTimingStore.percentile(fraction, of: values) else { return 0 }
            return InjectTelemetryLog.boundedMilliseconds(seconds)
        }

        public var axGateP50Millis: Int { percentileMillis(0.5, stage: \.axGate) }
        public var axGateP90Millis: Int { percentileMillis(0.9, stage: \.axGate) }
        public var macroRenderP50Millis: Int { percentileMillis(0.5, stage: \.macroRender) }
        public var macroRenderP90Millis: Int { percentileMillis(0.9, stage: \.macroRender) }
        public var rtfdLoadP50Millis: Int { percentileMillis(0.5, stage: \.rtfdLoad) }
        public var rtfdLoadP90Millis: Int { percentileMillis(0.9, stage: \.rtfdLoad) }
        public var rtfCompileP50Millis: Int { percentileMillis(0.5, stage: \.rtfCompile) }
        public var rtfCompileP90Millis: Int { percentileMillis(0.9, stage: \.rtfCompile) }
        public var eraseP50Millis: Int { percentileMillis(0.5, stage: \.erase) }
        public var eraseP90Millis: Int { percentileMillis(0.9, stage: \.erase) }
        public var clipboardSnapshotP50Millis: Int { percentileMillis(0.5, stage: \.clipboardSnapshot) }
        public var clipboardSnapshotP90Millis: Int { percentileMillis(0.9, stage: \.clipboardSnapshot) }
        public var pasteHoldP50Millis: Int { percentileMillis(0.5, stage: \.pasteHold) }
        public var pasteHoldP90Millis: Int { percentileMillis(0.9, stage: \.pasteHold) }
        public var inlineKeyWaitP50Millis: Int { percentileMillis(0.5, stage: \.inlineKeyWait) }
        public var inlineKeyWaitP90Millis: Int { percentileMillis(0.9, stage: \.inlineKeyWait) }
        public var totalP50Millis: Int { percentileMillis(0.5, stage: \.total) }
        public var totalP90Millis: Int { percentileMillis(0.9, stage: \.total) }
    }

    /// One asynchronous clipboard restore duration (`PasteboardBroker.restore(_:attempt:)`),
    /// stored in the bounded ring. Carries only numeric duration and target bundle ID — never
    /// clipboard bytes, representation types, snippet bodies, or triggers.
    public struct ClipboardRestoreEntry: Equatable, Sendable {
        public let timestamp: Date
        public let bundleID: String?
        public let duration: TimeInterval

        public init(
            timestamp: Date = Date(),
            bundleID: String?,
            duration: TimeInterval
        ) {
            self.timestamp = timestamp
            self.bundleID = bundleID
            self.duration = (duration.isFinite && duration > 0) ? duration : 0
        }
    }

    /// Bounded per-bundle sample window for asynchronous clipboard restore durations in
    /// `DiagnosticReport`, kept outside `ExpansionTrace.StageDurations` because restore can run
    /// after `finishDelivery()`.
    public struct ClipboardRestoreRollup: Equatable, Sendable {
        public static let maxSamplesPerBundle = 32

        public private(set) var sampleCount: Int = 0
        public private(set) var samples: [TimeInterval] = []

        public init() {}

        public var isEmpty: Bool { samples.isEmpty }

        public mutating func record(_ seconds: TimeInterval) {
            let clamped = (seconds.isFinite && seconds > 0) ? seconds : 0
            sampleCount = Saturating.incrementing(sampleCount)
            samples.append(clamped)
            if samples.count > Self.maxSamplesPerBundle {
                samples.removeFirst(samples.count - Self.maxSamplesPerBundle)
            }
        }

        public func percentileMillis(_ fraction: Double) -> Int {
            guard let seconds = InjectTimingStore.percentile(fraction, of: samples) else { return 0 }
            return InjectTelemetryLog.boundedMilliseconds(seconds)
        }

        public var p50Millis: Int { percentileMillis(0.5) }
        public var p90Millis: Int { percentileMillis(0.9) }
        public var maxMillis: Int {
            guard let peak = samples.max() else { return 0 }
            return InjectTelemetryLog.boundedMilliseconds(peak)
        }
    }

    public let capacity: Int
    private let lock = UnfairLock()
    private var entries: [Entry] = []
    private var stageLatencies: [StageLatencyEntry] = []
    private var clipboardRestoreDurations: [ClipboardRestoreEntry] = []
    private var duplicateRisk: [String: DuplicateRiskCounters] = [:]
    private var clipboardHolds: [String: ClipboardHoldCounters] = [:]
    private var stageLatencyByBundle: [String: StageLatencyRollup] = [:]
    private var clipboardRestoreByBundle: [String: ClipboardRestoreRollup] = [:]
    /// Shared LRU across all aggregate families. Sharing the key budget prevents independent
    /// maps from retaining multiples of hostile/one-off application identities.
    private var aggregateRecency: [String] = []
    /// Number of admissions into the bounded aggregate set. A key that returns after eviction is
    /// a new admission; exact lifetime uniqueness would itself require an unbounded seen-key set.
    private var aggregateObservedCount = 0
    private var aggregateDroppedCount = 0

    public init(capacity: Int = InjectTelemetryLog.defaultCapacity) {
        self.capacity = max(1, capacity)
        entries.reserveCapacity(self.capacity)
        stageLatencies.reserveCapacity(self.capacity)
        clipboardRestoreDurations.reserveCapacity(self.capacity)
        aggregateRecency.reserveCapacity(self.capacity)
    }

    public func record(_ entry: Entry) {
        lock.lock()
        entries.append(entry)
        if entries.count > capacity {
            entries.removeFirst(entries.count - capacity)
        }
        lock.unlock()
    }

    public func record(
        outcome: PermissionCoordinator.InjectOutcome,
        bundleID: String?,
        path: String? = nil,
        reason: String? = nil,
        at timestamp: Date = Date()
    ) {
        record(
            Entry(
                timestamp: timestamp,
                bundleID: bundleID,
                path: path,
                outcome: outcome,
                reason: reason
            )
        )
    }

    /// Newest-last. `limit` keeps the most recent N.
    public func recentEntries(limit: Int? = nil) -> [Entry] {
        lock.lock()
        let all = entries
        lock.unlock()
        guard let limit, limit < all.count else { return all }
        return Array(all.suffix(max(0, limit)))
    }

    public func statsByBundle() -> [String: BundleStats] {
        var result: [String: BundleStats] = [:]
        for entry in recentEntries() {
            let key = entry.bundleID ?? "(unknown)"
            var stats = result[key] ?? BundleStats()
            stats.total += 1
            switch entry.outcome {
            case .succeeded:
                stats.succeeded += 1
            case .postedUnverified, .degradedAXOnly:
                stats.deliveredUnverified += 1
            case .refused:
                stats.refused += 1
            case .failedSilent:
                stats.failed += 1
            }
            result[key] = stats
        }
        return result
    }

    // MARK: - Duplicate risk

    public func recordPasteRetry(bundleID: String?) {
        mutateDuplicateRisk(bundleID: bundleID) {
            $0.pasteRetries = Saturating.incrementing($0.pasteRetries)
        }
    }

    public func recordTriggerRestore(bundleID: String?) {
        mutateDuplicateRisk(bundleID: bundleID) {
            $0.triggerRestores = Saturating.incrementing($0.triggerRestores)
        }
    }

    public func recordSuppressedMissVerdict(bundleID: String?) {
        mutateDuplicateRisk(bundleID: bundleID) {
            $0.suppressedMissVerdicts = Saturating.incrementing($0.suppressedMissVerdicts)
        }
    }

    public func recordTypeAheadReplay(bundleID: String?, characters: Int) {
        mutateDuplicateRisk(bundleID: bundleID) {
            $0.typeAheadReplays = Saturating.incrementing($0.typeAheadReplays)
            $0.typeAheadCharacters = Saturating.adding(
                $0.typeAheadCharacters,
                max(0, characters)
            )
        }
    }

    public func duplicateRiskByBundle() -> [String: DuplicateRiskCounters] {
        lock.lock()
        defer { lock.unlock() }
        return duplicateRisk
    }

    // MARK: - Clipboard residency (§8.12)

    public func recordUnverifiedClipboardHold(bundleID: String?, heldFor seconds: TimeInterval) {
        let millis = Self.boundedMilliseconds(seconds)
        mutateClipboardHold(bundleID: bundleID) {
            $0.unverifiedHolds = Saturating.incrementing($0.unverifiedHolds)
            $0.maxHeldMillis = max($0.maxHeldMillis, millis)
        }
    }

    public func recordClipboardHoldExtension(bundleID: String?) {
        mutateClipboardHold(bundleID: bundleID) {
            $0.stallExtensions = Saturating.incrementing($0.stallExtensions)
        }
    }

    public func clipboardHoldsByBundle() -> [String: ClipboardHoldCounters] {
        lock.lock()
        defer { lock.unlock() }
        return clipboardHolds
    }

    // MARK: - Stage latency telemetry

    public func recordStageLatency(
        _ durations: ExpansionTrace.StageDurations,
        bundleID: String?,
        at timestamp: Date = Date()
    ) {
        let key = Self.aggregateKey(bundleID)
        let entry = StageLatencyEntry(
            timestamp: timestamp,
            bundleID: bundleID,
            durations: durations
        )
        lock.lock()
        stageLatencies.append(entry)
        if stageLatencies.count > capacity {
            stageLatencies.removeFirst(stageLatencies.count - capacity)
        }
        admitAggregateKeyLocked(key)
        var rollup = stageLatencyByBundle[key] ?? StageLatencyRollup()
        rollup.record(durations)
        stageLatencyByBundle[key] = rollup
        lock.unlock()
    }

    /// Newest-last. `limit` keeps the most recent N stage latency entries.
    public func recentStageLatencies(limit: Int? = nil) -> [StageLatencyEntry] {
        lock.lock()
        let all = stageLatencies
        lock.unlock()
        guard let limit, limit < all.count else { return all }
        return Array(all.suffix(max(0, limit)))
    }

    public func stageLatencyRollupsByBundle() -> [String: StageLatencyRollup] {
        lock.lock()
        defer { lock.unlock() }
        return stageLatencyByBundle
    }

    // MARK: - Clipboard restore telemetry

    public func recordClipboardRestoreDuration(
        _ seconds: TimeInterval,
        bundleID: String?,
        at timestamp: Date = Date()
    ) {
        let key = Self.aggregateKey(bundleID)
        let entry = ClipboardRestoreEntry(
            timestamp: timestamp,
            bundleID: bundleID,
            duration: seconds
        )
        lock.lock()
        clipboardRestoreDurations.append(entry)
        if clipboardRestoreDurations.count > capacity {
            clipboardRestoreDurations.removeFirst(clipboardRestoreDurations.count - capacity)
        }
        admitAggregateKeyLocked(key)
        var rollup = clipboardRestoreByBundle[key] ?? ClipboardRestoreRollup()
        rollup.record(entry.duration)
        clipboardRestoreByBundle[key] = rollup
        lock.unlock()
    }

    /// Newest-last. `limit` keeps the most recent N clipboard restore duration entries.
    public func recentClipboardRestoreDurations(limit: Int? = nil) -> [ClipboardRestoreEntry] {
        lock.lock()
        let all = clipboardRestoreDurations
        lock.unlock()
        guard let limit, limit < all.count else { return all }
        return Array(all.suffix(max(0, limit)))
    }

    public func clipboardRestoreRollupsByBundle() -> [String: ClipboardRestoreRollup] {
        lock.lock()
        defer { lock.unlock() }
        return clipboardRestoreByBundle
    }

    private func mutateClipboardHold(bundleID: String?, _ body: (inout ClipboardHoldCounters) -> Void) {
        let key = Self.aggregateKey(bundleID)
        lock.lock()
        admitAggregateKeyLocked(key)
        var counters = clipboardHolds[key] ?? ClipboardHoldCounters()
        body(&counters)
        clipboardHolds[key] = counters
        lock.unlock()
    }

    private func mutateDuplicateRisk(bundleID: String?, _ body: (inout DuplicateRiskCounters) -> Void) {
        let key = Self.aggregateKey(bundleID)
        lock.lock()
        admitAggregateKeyLocked(key)
        var counters = duplicateRisk[key] ?? DuplicateRiskCounters()
        body(&counters)
        duplicateRisk[key] = counters
        lock.unlock()
    }

    private static func aggregateKey(_ bundleID: String?) -> String {
        guard let bundleID, !bundleID.isEmpty else { return "(unknown)" }
        return DiagnosticPrivacy.boundedIdentifier(
            bundleID,
            label: "injectBundleID",
            domain: "inject-telemetry-bundle-id"
        )
    }

    /// Must be called with `lock` held. Existing keys become most-recently used; a new key evicts
    /// the least-recently used identity from both counter families so the union stays bounded.
    private func admitAggregateKeyLocked(_ key: String) {
        if let existingIndex = aggregateRecency.firstIndex(of: key) {
            aggregateRecency.remove(at: existingIndex)
            aggregateRecency.append(key)
            return
        }

        aggregateObservedCount = Saturating.incrementing(aggregateObservedCount)
        if aggregateRecency.count >= capacity {
            let evicted = aggregateRecency.removeFirst()
            duplicateRisk.removeValue(forKey: evicted)
            clipboardHolds.removeValue(forKey: evicted)
            stageLatencyByBundle.removeValue(forKey: evicted)
            clipboardRestoreByBundle.removeValue(forKey: evicted)
            aggregateDroppedCount = Saturating.incrementing(aggregateDroppedCount)
        }
        aggregateRecency.append(key)
    }

    /// A diagnostic duration can arrive from a stalled clock or injected test seam. Converting
    /// NaN/infinity, or a finite value that rounds above `Int.max`, traps in Swift; represent those
    /// boundaries as zero (invalid/non-positive) or a truthful saturated maximum instead.
    private static func boundedMilliseconds(_ seconds: TimeInterval) -> Int {
        guard !seconds.isNaN, seconds > 0 else { return 0 }
        let scaled = seconds * 1_000
        guard scaled.isFinite, scaled < Double(Int.max) else { return Int.max }
        return Int(scaled.rounded())
    }

    /// Stable short label for an outcome (no associated value).
    public static func label(for outcome: PermissionCoordinator.InjectOutcome) -> String {
        switch outcome {
        case .succeeded: return "succeeded"
        case .postedUnverified: return "postedUnverified"
        case .refused: return "refused"
        case .degradedAXOnly: return "degradedAXOnly"
        case .failedSilent: return "failedSilent"
        }
    }

    /// Human-readable block for `DiagnosticReport`.
    public func summaryLines(topRefuseReasons: Int = 8) -> [String] {
        let projection = diagnosticSummaryProjection(topRefuseReasons: topRefuseReasons)
        var lines = [projection.summaryLine(label: "inject-telemetry")]
        lines.append(contentsOf: projection.retainedLines)
        return lines
    }

    /// Canonical bounded view for both the production report and Preferences. Storage eviction and
    /// projection truncation are reported separately: the retention line covers aggregate keys
    /// already evicted, while `HeaderProjection` covers report lines omitted by item/byte ceilings.
    /// A refusal is identified by its reason *and* the caller that raised it. Keying on the
    /// reason alone merged an AI result lost at delivery with an inline-search expansion lost the
    /// same way, and printed one row that named neither.
    private struct RefusalKey: Hashable, Comparable {
        let reason: String
        let path: String?

        static func < (lhs: Self, rhs: Self) -> Bool {
            lhs.reason == rhs.reason
                ? (lhs.path ?? "") < (rhs.path ?? "")
                : lhs.reason < rhs.reason
        }
    }

    func diagnosticSummaryProjection(
        topRefuseReasons: Int = 8,
        itemLimit: Int = DiagnosticReport.headerProjectionItemLimit,
        byteLimit: Int = DiagnosticReport.headerProjectionByteLimit
    ) -> DiagnosticReport.HeaderProjection {
        var builder = DiagnosticReport.HeaderProjectionBuilder(
            itemLimit: itemLimit,
            byteLimit: byteLimit
        )
        var independentlyOmittedLineCount = 0

        lock.lock()
        let all = entries
        var byBundle: [String: BundleStats] = [:]
        var outcomes: [String: Int] = [:]
        var refusals: [RefusalKey: Int] = [:]
        for entry in all {
            let bundle = entry.bundleID?.isEmpty == false ? entry.bundleID! : "(unknown)"
            var stats = byBundle[bundle] ?? BundleStats()
            stats.total += 1
            switch entry.outcome {
            case .succeeded: stats.succeeded += 1
            case .postedUnverified, .degradedAXOnly: stats.deliveredUnverified += 1
            case .refused(let reason):
                stats.refused += 1
                refusals[RefusalKey(reason: reason, path: entry.path), default: 0] += 1
            case .failedSilent: stats.failed += 1
            }
            byBundle[bundle] = stats
            outcomes[Self.label(for: entry.outcome), default: 0] += 1
        }

        if all.isEmpty {
            builder.observe("(no inject attempts recorded)")
        } else {
            builder.observe("Recorded inject attempts: \(all.count) (ring capacity \(capacity))")
            let outcomeLine = outcomes.sorted { lhs, rhs in
                lhs.value == rhs.value ? lhs.key < rhs.key : lhs.value > rhs.value
            }.map { "\($0.key)=\($0.value)" }.joined(separator: " ")
            builder.observe("Outcomes: \(outcomeLine)")
        }

        builder.observe(
            "Per-app aggregate retention: observed=\(aggregateObservedCount); "
                + "retained=\(aggregateRecency.count)/\(capacity); "
                + "dropped=\(aggregateDroppedCount)"
        )

        let rankedRisk = duplicateRisk.lazy
            .filter { !$0.value.isEmpty }
            .sorted { lhs, rhs in
                lhs.value.pasteRetries == rhs.value.pasteRetries
                    ? lhs.key < rhs.key
                    : lhs.value.pasteRetries > rhs.value.pasteRetries
            }
        for hasRisk in [true, false] {
            let matching = rankedRisk.filter { $0.value.hasDuplicateRisk == hasRisk }
            guard !matching.isEmpty else { continue }
            builder.observe(hasRisk
                ? "Duplicate risk (retry/restore actions; duplication unconfirmed; apps=\(matching.count)):"
                : "Delivery safeguards (suppressed misses and type-ahead replays; apps=\(matching.count)):"
            )
            for (bundle, counters) in matching {
                let safeBundle = DiagnosticPrivacy.boundedIdentifier(
                    bundle,
                    label: "injectBundleID",
                    domain: "inject-telemetry-bundle-id"
                )
                builder.observe(
                    "  \(safeBundle): re-pastes=\(counters.pasteRetries) "
                        + "trigger-restores=\(counters.triggerRestores) "
                        + "suppressed-AX-misses=\(counters.suppressedMissVerdicts) "
                        + "type-ahead-replays=\(counters.typeAheadReplays)"
                        + "(\(counters.typeAheadCharacters) chars)"
                )
            }
        }

        let holdCount = clipboardHolds.values.lazy.filter { !$0.isEmpty }.count
        if holdCount > 0 {
            builder.observe(
                "Clipboard residency (payload held with no proof the app read it; apps=\(holdCount)):"
            )
            let rankedHolds = clipboardHolds.lazy
                .filter { !$0.value.isEmpty }
                .sorted { lhs, rhs in
                    lhs.value.maxHeldMillis == rhs.value.maxHeldMillis
                        ? lhs.key < rhs.key
                        : lhs.value.maxHeldMillis > rhs.value.maxHeldMillis
                }
            for (bundle, counters) in rankedHolds {
                let safeBundle = DiagnosticPrivacy.boundedIdentifier(
                    bundle,
                    label: "injectBundleID",
                    domain: "inject-telemetry-bundle-id"
                )
                builder.observe(
                    "  \(safeBundle): unverified-holds=\(counters.unverifiedHolds) "
                        + "stall-extensions=\(counters.stallExtensions) "
                        + "longest=\(counters.maxHeldMillis)ms"
                )
            }
        }

        let latencyCount = stageLatencyByBundle.values.lazy.filter { !$0.isEmpty }.count
        if latencyCount > 0 {
            builder.observe(
                "Expansion stage latency (p50/p90 ms; apps=\(latencyCount)):"
            )
            let rankedLatency = stageLatencyByBundle.lazy
                .filter { !$0.value.isEmpty }
                .sorted { lhs, rhs in
                    let lhsP90 = lhs.value.totalP90Millis
                    let rhsP90 = rhs.value.totalP90Millis
                    return lhsP90 == rhsP90 ? lhs.key < rhs.key : lhsP90 > rhsP90
                }
            for (bundle, rollup) in rankedLatency {
                let safeBundle = DiagnosticPrivacy.boundedIdentifier(
                    bundle,
                    label: "injectBundleID",
                    domain: "inject-telemetry-bundle-id"
                )
                builder.observe(
                    "  \(safeBundle) (n=\(rollup.sampleCount)): "
                        + "total=\(rollup.totalP50Millis)/\(rollup.totalP90Millis) "
                        + "ax=\(rollup.axGateP50Millis)/\(rollup.axGateP90Millis) "
                        + "macro=\(rollup.macroRenderP50Millis)/\(rollup.macroRenderP90Millis) "
                        + "rtfdLoad=\(rollup.rtfdLoadP50Millis)/\(rollup.rtfdLoadP90Millis) "
                        + "rtf=\(rollup.rtfCompileP50Millis)/\(rollup.rtfCompileP90Millis) "
                        + "erase=\(rollup.eraseP50Millis)/\(rollup.eraseP90Millis) "
                        + "snap=\(rollup.clipboardSnapshotP50Millis)/\(rollup.clipboardSnapshotP90Millis) "
                        + "paste=\(rollup.pasteHoldP50Millis)/\(rollup.pasteHoldP90Millis) "
                        + "inlineKeyWait=\(rollup.inlineKeyWaitP50Millis)/\(rollup.inlineKeyWaitP90Millis)"
                )
            }
        }

        let restoreCount = clipboardRestoreByBundle.values.lazy.filter { !$0.isEmpty }.count
        if restoreCount > 0 {
            builder.observe(
                "Clipboard restore latency (p50/p90/max ms; apps=\(restoreCount)):"
            )
            let rankedRestores = clipboardRestoreByBundle.lazy
                .filter { !$0.value.isEmpty }
                .sorted { lhs, rhs in
                    let lhsP90 = lhs.value.p90Millis
                    let rhsP90 = rhs.value.p90Millis
                    return lhsP90 == rhsP90 ? lhs.key < rhs.key : lhsP90 > rhsP90
                }
            for (bundle, rollup) in rankedRestores {
                let safeBundle = DiagnosticPrivacy.boundedIdentifier(
                    bundle,
                    label: "injectBundleID",
                    domain: "inject-telemetry-bundle-id"
                )
                builder.observe(
                    "  \(safeBundle) (n=\(rollup.sampleCount)): "
                        + "restore=\(rollup.p50Millis)/\(rollup.p90Millis) "
                        + "max=\(rollup.maxMillis)ms"
                )
            }
        }

        if !byBundle.isEmpty {
            builder.observe("Per-app delivery:")
            // At most the bounded outcome-ring capacity (256) distinct entries; sorting this map
            // cannot grow with the lifetime aggregate maps above.
            for (bundle, stats) in byBundle.sorted(by: {
                $0.value.total == $1.value.total ? $0.key < $1.key : $0.value.total > $1.value.total
            }) {
                let safeBundle = DiagnosticPrivacy.boundedIdentifier(
                    bundle,
                    label: "injectBundleID",
                    domain: "inject-telemetry-bundle-id"
                )
                let percent = Int((stats.successRatio * 100).rounded())
                builder.observe(
                    "  \(safeBundle): \(percent)% verified "
                        + "(ok=\(stats.succeeded) unverified=\(stats.deliveredUnverified) "
                        + "refused=\(stats.refused) failed=\(stats.failed) of \(stats.total))"
                )
            }
        }

        if !refusals.isEmpty {
            builder.observe("Refuse reasons:")
            let rankedRefusals = refusals.sorted(by: {
                $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value
            })
            let visibleRefusals = rankedRefusals.prefix(max(0, topRefuseReasons))
            independentlyOmittedLineCount = rankedRefusals.count - visibleRefusals.count
            for (key, count) in visibleRefusals {
                let safeReason = DiagnosticPrivacy.boundedIdentifier(
                    key.reason,
                    label: "refuseReason",
                    domain: "inject-refuse-reason"
                )
                // The path is recorded precisely so the report can say *which* caller refused —
                // three panel deliveries share a vocabulary, and an entry-gate refusal and a
                // lost AI result are not the same incident. Dropping it here is what made the
                // recorded path unreadable from the artifact it exists to appear in.
                let suffix = key.path.map { path in
                    " [" + DiagnosticPrivacy.boundedIdentifier(
                        path,
                        label: "refusePath",
                        domain: "inject-refuse-path"
                    ) + "]"
                } ?? ""
                builder.observe("  \(count)× \(safeReason)\(suffix)")
            }
        }
        lock.unlock()
        let visibleProjection = builder.finish()
        let completeObservedCount = visibleProjection.observedCount
            > Int.max - independentlyOmittedLineCount
            ? Int.max
            : visibleProjection.observedCount + independentlyOmittedLineCount
        return builder.finish(totalObservedCount: completeObservedCount)
    }

    /// Test / recovery hook.
    public func reset() {
        lock.lock()
        entries.removeAll(keepingCapacity: true)
        stageLatencies.removeAll(keepingCapacity: true)
        clipboardRestoreDurations.removeAll(keepingCapacity: true)
        duplicateRisk.removeAll(keepingCapacity: true)
        clipboardHolds.removeAll(keepingCapacity: true)
        stageLatencyByBundle.removeAll(keepingCapacity: true)
        clipboardRestoreByBundle.removeAll(keepingCapacity: true)
        aggregateRecency.removeAll(keepingCapacity: true)
        aggregateObservedCount = 0
        aggregateDroppedCount = 0
        lock.unlock()
    }
}
