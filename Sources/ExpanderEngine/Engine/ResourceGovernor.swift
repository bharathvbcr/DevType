import Foundation

/// Protocol for in-process subsystems that can shed non-essential memory when macOS signals
/// memory pressure.
public protocol ResourceGovernorParticipant: AnyObject {
    /// Stable, privacy-safe subsystem identifier (e.g. `"DevLogMirror"`).
    var resourceParticipantName: String { get }

    /// Responds to a memory-pressure event and returns aggregate eviction counts.
    func handleMemoryPressure(_ level: ResourceGovernor.MemoryPressureLevel) -> ResourceGovernor.EvictionOutcome

    /// Point-in-time aggregate cache/resource metrics with zero user content or paths.
    func resourceMetricsSnapshot() -> ResourceGovernor.ParticipantMetrics
}

/// Local-only runtime memory-pressure governor.
///
/// Subscribes to `DispatchSource.makeMemoryPressureSource` (strictly event-driven, zero polling
/// timers) and coordinates cache/subprocess shedding across registered participants when macOS
/// emits warning or critical memory-pressure events.
///
/// **Privacy:** never transmits metrics off-device and never records user text, snippet bodies,
/// or filesystem paths. All counters are aggregate integers and finite state labels.
public final class ResourceGovernor: @unchecked Sendable {
    public static let shared = ResourceGovernor()

    public enum MemoryPressureLevel: String, Equatable, Sendable, CaseIterable {
        case normal
        case warning
        case critical
    }

    public struct EvictionOutcome: Equatable, Sendable {
        public let participantName: String
        public let evictedItems: Int
        public let reclaimedBytesEstimate: Int
        public let skippedReason: String?

        public init(
            participantName: String,
            evictedItems: Int,
            reclaimedBytesEstimate: Int,
            skippedReason: String? = nil
        ) {
            self.participantName = participantName
            self.evictedItems = max(0, evictedItems)
            self.reclaimedBytesEstimate = max(0, reclaimedBytesEstimate)
            self.skippedReason = skippedReason
        }
    }

    public struct ParticipantMetrics: Equatable, Sendable {
        public let name: String
        public let itemCount: Int
        public let estimatedBytes: Int
        public let state: String

        public init(
            name: String,
            itemCount: Int,
            estimatedBytes: Int,
            state: String
        ) {
            self.name = name
            self.itemCount = max(0, itemCount)
            self.estimatedBytes = max(0, estimatedBytes)
            self.state = state
        }
    }

    public struct DiagnosticsSnapshot: Equatable, Sendable {
        public let isMonitoring: Bool
        public let lastPressureLevel: MemoryPressureLevel
        public let warningEventCount: Int
        public let criticalEventCount: Int
        public let totalEvictions: Int
        public let totalReclaimedBytesEstimate: Int
        public let lastEvictionAt: Date?
        public let participants: [ParticipantMetrics]

        public init(
            isMonitoring: Bool,
            lastPressureLevel: MemoryPressureLevel,
            warningEventCount: Int,
            criticalEventCount: Int,
            totalEvictions: Int,
            totalReclaimedBytesEstimate: Int,
            lastEvictionAt: Date?,
            participants: [ParticipantMetrics]
        ) {
            self.isMonitoring = isMonitoring
            self.lastPressureLevel = lastPressureLevel
            self.warningEventCount = warningEventCount
            self.criticalEventCount = criticalEventCount
            self.totalEvictions = totalEvictions
            self.totalReclaimedBytesEstimate = totalReclaimedBytesEstimate
            self.lastEvictionAt = lastEvictionAt
            self.participants = participants
        }
    }

    private struct Registration {
        let id: UUID
        let name: String
        let isAlive: () -> Bool
        let onPressure: (MemoryPressureLevel) -> EvictionOutcome
        let metrics: () -> ParticipantMetrics?
    }

    private let lock = UnfairLock()
    private let pressureQueue = DispatchQueue(label: "com.devtype.resource-governor", qos: .utility)
    private var pressureSource: DispatchSourceMemoryPressure?
    private var registrations: [Registration] = []
    private var isMonitoring = false
    private var lastPressureLevel: MemoryPressureLevel = .normal
    private var warningEventCount = 0
    private var criticalEventCount = 0
    private var totalEvictions = 0
    private var totalReclaimedBytesEstimate = 0
    private var lastEvictionAt: Date?

    public init() {}

    deinit {
        stop()
    }

    // MARK: - Registration

    /// Registers a weak reference to a participant object. Deallocated participants are pruned
    /// automatically on the next event or snapshot.
    @discardableResult
    public func register(_ participant: ResourceGovernorParticipant) -> UUID {
        let token = UUID()
        let name = participant.resourceParticipantName
        let registration = Registration(
            id: token,
            name: name,
            isAlive: { [weak participant] in participant != nil },
            onPressure: { [weak participant] level in
                guard let participant else {
                    return EvictionOutcome(
                        participantName: name,
                        evictedItems: 0,
                        reclaimedBytesEstimate: 0,
                        skippedReason: "deallocated"
                    )
                }
                return participant.handleMemoryPressure(level)
            },
            metrics: { [weak participant] in
                participant?.resourceMetricsSnapshot()
            }
        )
        lock.withLock {
            registrations.append(registration)
        }
        return token
    }

    /// Registers a closure-backed participant (useful for static caches such as `SnippetSearch`).
    @discardableResult
    public func register(
        name: String,
        onPressure: @escaping (MemoryPressureLevel) -> EvictionOutcome,
        metrics: @escaping () -> ParticipantMetrics
    ) -> UUID {
        let token = UUID()
        let registration = Registration(
            id: token,
            name: name,
            isAlive: { true },
            onPressure: onPressure,
            metrics: metrics
        )
        lock.withLock {
            registrations.append(registration)
        }
        return token
    }

    public func unregister(_ token: UUID) {
        lock.withLock {
            registrations.removeAll { $0.id == token }
        }
    }

    /// Removes all registrations and resets event counters. Intended for test teardown.
    public func resetForTesting() {
        stop()
        lock.withLock {
            registrations.removeAll()
            lastPressureLevel = .normal
            warningEventCount = 0
            criticalEventCount = 0
            totalEvictions = 0
            totalReclaimedBytesEstimate = 0
            lastEvictionAt = nil
        }
    }

    // MARK: - Monitoring Lifecycle

    /// Begins observing macOS memory-pressure events via `DispatchSource.makeMemoryPressureSource`.
    /// Idempotent and strictly event-driven (no polling timer).
    public func start() {
        let sourceToResume: DispatchSourceMemoryPressure? = lock.withLock {
            guard !isMonitoring else { return nil }
            let source = DispatchSource.makeMemoryPressureSource(
                eventMask: [.warning, .critical],
                queue: pressureQueue
            )
            source.setEventHandler { [weak self, weak source] in
                guard let self, let source else { return }
                let event = source.data
                if event.contains(.critical) {
                    _ = self.handleMemoryPressure(.critical)
                } else if event.contains(.warning) {
                    _ = self.handleMemoryPressure(.warning)
                }
            }
            pressureSource = source
            isMonitoring = true
            return source
        }
        sourceToResume?.resume()
    }

    /// Stops observing OS memory-pressure events.
    public func stop() {
        let sourceToCancel: DispatchSourceMemoryPressure? = lock.withLock {
            let source = pressureSource
            pressureSource = nil
            isMonitoring = false
            return source
        }
        sourceToCancel?.cancel()
    }

    // MARK: - Pressure Handling

    /// Triggers memory-pressure eviction synchronously across all registered participants.
    /// Used both by the `DispatchSourceMemoryPressure` callback and by unit tests simulating
    /// `.warning` / `.critical` events.
    @discardableResult
    public func simulateMemoryPressure(
        _ level: MemoryPressureLevel,
        now: Date = Date()
    ) -> [EvictionOutcome] {
        handleMemoryPressure(level, now: now)
    }

    @discardableResult
    public func handleMemoryPressure(
        _ level: MemoryPressureLevel,
        now: Date = Date()
    ) -> [EvictionOutcome] {
        let activeRegistrations: [Registration] = lock.withLock {
            registrations.removeAll { !$0.isAlive() }
            lastPressureLevel = level
            switch level {
            case .normal:
                break
            case .warning:
                warningEventCount = Saturating.incrementing(warningEventCount)
            case .critical:
                criticalEventCount = Saturating.incrementing(criticalEventCount)
            }
            return registrations
        }

        guard level != .normal else {
            return []
        }

        // Invoke participants outside `lock` so a participant querying diagnostics or
        // registering/unregistering can never deadlock.
        let outcomes = activeRegistrations.map { $0.onPressure(level) }
        let evictedItems = outcomes.reduce(0) { Saturating.adding($0, $1.evictedItems) }
        let reclaimedBytes = outcomes.reduce(0) { Saturating.adding($0, $1.reclaimedBytesEstimate) }

        lock.withLock {
            if evictedItems > 0 {
                totalEvictions = Saturating.adding(totalEvictions, evictedItems)
                totalReclaimedBytesEstimate = Saturating.adding(totalReclaimedBytesEstimate, reclaimedBytes)
                lastEvictionAt = now
            }
        }

        DevTypeLog.app.notice(
            "[ResourceGovernor] pressure=\(level.rawValue, privacy: .public) participants=\(outcomes.count, privacy: .public) evictedItems=\(evictedItems, privacy: .public) reclaimedBytes=\(reclaimedBytes, privacy: .public)"
        )
        return outcomes
    }

    // MARK: - Diagnostics

    /// Returns a point-in-time aggregate snapshot of governor state and participant metrics.
    public func diagnosticsSnapshot() -> DiagnosticsSnapshot {
        let (monitoring, level, warnings, criticals, evictions, reclaimed, lastAt, snapshotRegistrations) =
            lock.withLock { () -> (Bool, MemoryPressureLevel, Int, Int, Int, Int, Date?, [Registration]) in
                registrations.removeAll { !$0.isAlive() }
                return (
                    isMonitoring,
                    lastPressureLevel,
                    warningEventCount,
                    criticalEventCount,
                    totalEvictions,
                    totalReclaimedBytesEstimate,
                    lastEvictionAt,
                    registrations
                )
            }

        let participantMetrics = snapshotRegistrations.compactMap { $0.metrics() }
        return DiagnosticsSnapshot(
            isMonitoring: monitoring,
            lastPressureLevel: level,
            warningEventCount: warnings,
            criticalEventCount: criticals,
            totalEvictions: evictions,
            totalReclaimedBytesEstimate: reclaimed,
            lastEvictionAt: lastAt,
            participants: participantMetrics
        )
    }
}
