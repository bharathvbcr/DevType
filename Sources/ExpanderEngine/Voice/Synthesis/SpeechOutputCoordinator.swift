import Foundation

/// Reason why active speech output was interrupted or stopped.
public enum SpeechOutputPreemptionReason: String, Sendable, Equatable {
    case superseded
    case cancelled
    case dictation
    case arbitrator
}

/// Pluggable speech playback engine mediated by `SpeechOutputCoordinator`.
///
/// Both on-device `SpeechSynthesisCoordinator` (`AVSpeechSynthesizer`) and local neural
/// `VoiceSynthesisCoordinator` (`AVAudioSynthesisPlayer`) conform to this seam so a single
/// coordinator owns `VoiceAudioArbitrator.OutputLease`, output route observation, and
/// monotonic `SessionGeneration` tracking across all speech backends.
public protocol SpeechOutputEngine: AnyObject, Sendable {
    /// Immediately aborts any in-flight readiness probe, synthesis request, or audio playback
    /// associated with generations up to `maxGeneration` (or any active work when `nil`).
    func preemptSpeechOutput(
        upTo maxGeneration: SessionGeneration?,
        reason: SpeechOutputPreemptionReason
    ) async
}

/// Single serialized output coordinator for all text-to-speech backends in `ExpanderEngine`.
///
/// Guarantees:
/// - One actor owns `VoiceAudioArbitrator.OutputLease` acquisition, release, and preemption
///   across both local neural TTS (`VoiceSynthesisCoordinator`) and on-device
///   `AVSpeechSynthesizer` (`SpeechSynthesisCoordinator`).
/// - One monotonic `SessionGeneration` counter stamps every command so any in-flight probe,
///   HTTP synthesis request, or playback call aborts immediately when superseded, cancelled,
///   or preempted by dictation.
/// - One persistent Core Audio output route observer forwards route changes without retaining
///   ephemeral speech coordinators.
public actor SpeechOutputCoordinator {
    /// Result of atomically claiming a new speech output generation for a playback engine.
    public struct GenerationClaim: Sendable {
        public let generation: SessionGeneration
        public let previousLease: VoiceAudioArbitrator.OutputLease?

        public init(
            generation: SessionGeneration,
            previousLease: VoiceAudioArbitrator.OutputLease?
        ) {
            self.generation = generation
            self.previousLease = previousLease
        }
    }

    public static let shared = SpeechOutputCoordinator()

    public let audioArbitrator: VoiceAudioArbitrator

    private var generation: SessionGeneration = SessionGeneration(rawValue: 0)
    private weak var activeEngine: (any SpeechOutputEngine)?
    private var activeEngineGeneration: SessionGeneration?
    private var activeOutputLease: VoiceAudioArbitrator.OutputLease?
    private var pendingLeaseTask: (
        generation: SessionGeneration,
        task: Task<VoiceAudioArbitrator.OutputLease, Error>
    )?
    private var outputRouteObserverID: UUID?
    private var routeObservers: [UUID: @Sendable (AudioDeviceRoute) async -> Void] = [:]
    private var isObservingOutputRoutes = false

    public init(audioArbitrator: VoiceAudioArbitrator = .shared) {
        self.audioArbitrator = audioArbitrator
    }

    deinit {
        pendingLeaseTask?.task.cancel()
        if let observerID = outputRouteObserverID {
            let arbitrator = audioArbitrator
            Task {
                await arbitrator.removeOutputRouteObserver(observerID)
            }
        }
    }

    // MARK: - Inspection

    public var currentGeneration: SessionGeneration { generation }
    public var isOutputLeaseActive: Bool { activeOutputLease != nil }
    public var activeLeaseGeneration: SessionGeneration? { activeOutputLease?.generation }

    public func isCurrentGeneration(_ expected: SessionGeneration) -> Bool {
        generation == expected
    }

    public func hasActiveLease(for engine: any SpeechOutputEngine) -> Bool {
        activeEngine === engine && activeOutputLease != nil
    }

    public func currentOutputRoute() async -> AudioDeviceRoute {
        await audioArbitrator.currentOutputRoute()
    }

    // MARK: - Output Route Observation

    /// Registers a persistent observer for system default output route changes and starts Core
    /// Audio observation on the owned `VoiceAudioArbitrator`.
    @discardableResult
    public func addOutputRouteObserver(
        _ handler: @escaping @Sendable (AudioDeviceRoute) async -> Void
    ) async -> UUID {
        let id = UUID()
        routeObservers[id] = handler
        await ensureOutputRouteObservationStarted()
        return id
    }

    public func removeOutputRouteObserver(_ id: UUID) {
        routeObservers.removeValue(forKey: id)
    }

    private func ensureOutputRouteObservationStarted() async {
        guard !isObservingOutputRoutes else { return }
        isObservingOutputRoutes = true
        outputRouteObserverID = await audioArbitrator.addOutputRouteObserver { [weak self] route in
            await self?.forwardOutputRouteChange(route)
        }
        await audioArbitrator.startObservingOutputChanges()
    }

    private func forwardOutputRouteChange(_ route: AudioDeviceRoute) async {
        let observers = Array(routeObservers.values)
        for observer in observers {
            await observer(route)
        }
    }

    // MARK: - Serialized Command & Generation Ownership

    /// Claims a new monotonic generation for `engine`, cancelling any pending lease acquisition
    /// and preempting a different active speech engine immediately.
    ///
    /// When `engine` supersedes itself, returns `previousLease` so the engine can complete its
    /// synchronous backend stop before releasing the lease via `releaseOutputLease(_:)`.
    public func claimGeneration(for engine: any SpeechOutputEngine) async -> GenerationClaim {
        let previousGeneration = generation
        generation = generation.next()
        let claimedGeneration = generation

        let previousEngine = activeEngine
        let previousLeaseTask = pendingLeaseTask?.task
        pendingLeaseTask = nil
        let previousLease = activeOutputLease
        activeOutputLease = nil

        activeEngine = engine
        activeEngineGeneration = claimedGeneration

        previousLeaseTask?.cancel()

        if let previousEngine, previousEngine !== engine {
            await previousEngine.preemptSpeechOutput(
                upTo: previousGeneration,
                reason: .superseded
            )
            if let previousLease {
                await audioArbitrator.releaseOutputLease(previousLease)
            }
            return GenerationClaim(generation: claimedGeneration, previousLease: nil)
        }

        return GenerationClaim(generation: claimedGeneration, previousLease: previousLease)
    }

    /// Claims a new monotonic generation for `engine`, preempting any prior speech engine and
    /// releasing any prior `OutputLease` before returning. Throws `CancellationError` if the
    /// command was cancelled or superseded while preempting the previous owner.
    public func beginOutputSession(
        for engine: any SpeechOutputEngine
    ) async throws -> SessionGeneration {
        try Task.checkCancellation()
        let claim = await claimGeneration(for: engine)
        if let previousLease = claim.previousLease {
            await audioArbitrator.releaseOutputLease(previousLease)
        }
        guard generation == claim.generation, activeEngine === engine, !Task.isCancelled else {
            throw CancellationError()
        }
        return claim.generation
    }

    /// Advances the monotonic generation while preserving the active engine and its `OutputLease`
    /// (used during debounced Core Audio output route recovery).
    public func advanceGeneration(
        for engine: any SpeechOutputEngine
    ) -> SessionGeneration? {
        guard activeEngine === engine else { return nil }
        generation = generation.next()
        return generation
    }

    // MARK: - Output Lease Mediation

    /// Acquires an exclusive half-duplex `VoiceAudioArbitrator.OutputLease` for `expectedGeneration`.
    /// Aborts immediately with `CancellationError` and releases the lease if superseded or
    /// cancelled while waiting.
    public func acquireOutputLease(
        for expectedGeneration: SessionGeneration,
        engine: any SpeechOutputEngine
    ) async throws -> VoiceAudioArbitrator.OutputLease {
        try Task.checkCancellation()
        guard generation == expectedGeneration, activeEngine === engine else {
            throw CancellationError()
        }

        let arbitrator = audioArbitrator
        let leaseTask = Task<VoiceAudioArbitrator.OutputLease, Error> { [weak self] in
            try await arbitrator.acquireOutputLease(
                for: expectedGeneration,
                onPreempt: { [weak self] in
                    await self?.handleArbitratorPreemption(for: expectedGeneration)
                }
            )
        }
        pendingLeaseTask = (expectedGeneration, leaseTask)

        let lease: VoiceAudioArbitrator.OutputLease
        do {
            lease = try await withTaskCancellationHandler {
                try await leaseTask.value
            } onCancel: {
                leaseTask.cancel()
            }
        } catch {
            if pendingLeaseTask?.generation == expectedGeneration {
                pendingLeaseTask = nil
            }
            throw error
        }

        if pendingLeaseTask?.generation == expectedGeneration {
            pendingLeaseTask = nil
        }

        guard generation == expectedGeneration, activeEngine === engine, !Task.isCancelled else {
            await audioArbitrator.releaseOutputLease(lease)
            throw CancellationError()
        }

        activeOutputLease = lease
        return lease
    }

    /// Releases `lease` on `audioArbitrator` and clears it if it is the coordinator's active lease.
    public func releaseOutputLease(_ lease: VoiceAudioArbitrator.OutputLease) async {
        if activeOutputLease == lease {
            activeOutputLease = nil
        }
        await audioArbitrator.releaseOutputLease(lease)
    }

    /// Releases ownership and any active `OutputLease` held by `engine` when playback completes,
    /// stops, or fails.
    public func finishOutputSession(
        for engine: any SpeechOutputEngine,
        expectedGeneration: SessionGeneration?,
        minimumGeneration: SessionGeneration? = nil
    ) async {
        if let expectedGeneration {
            guard activeEngine === engine, activeEngineGeneration == expectedGeneration else {
                return
            }
            if let minimumGeneration, minimumGeneration > generation {
                generation = minimumGeneration
            }
        } else {
            if let minimumGeneration, minimumGeneration > generation {
                generation = minimumGeneration
            }
            guard activeEngine === engine else { return }
        }

        let leaseTaskToCancel = pendingLeaseTask?.task
        pendingLeaseTask = nil
        let leaseToRelease = activeOutputLease
        activeOutputLease = nil
        activeEngine = nil
        activeEngineGeneration = nil

        leaseTaskToCancel?.cancel()
        if let leaseToRelease {
            await audioArbitrator.releaseOutputLease(leaseToRelease)
        }
    }

    // MARK: - Unified Cancellation & Dictation Preemption

    /// Cancels whichever speech output engine is currently probing, synthesizing, preparing, or
    /// speaking, advancing the generation token and releasing any active `OutputLease`.
    public func cancelActiveOutput() async {
        await preemptActiveOutput(reason: .cancelled)
    }

    /// Unified dictation handoff: preempts any active speech engine (local neural TTS or
    /// on-device `AVSpeechSynthesizer`), releases its `OutputLease`, and ensures
    /// `VoiceAudioArbitrator` has no remaining speech output lease.
    public func preemptForDictation() async {
        await preemptActiveOutput(reason: .dictation)
        await audioArbitrator.preemptActiveOutput(reason: "dictation")
    }

    /// Handles an arbitrator preemption callback for `leasedGeneration`. Stale callbacks for
    /// earlier generations are ignored so a replacement utterance is never cancelled.
    public func handleArbitratorPreemption(for leasedGeneration: SessionGeneration) async {
        let matchesActiveLease = activeOutputLease?.generation == leasedGeneration
        let matchesPendingLease = pendingLeaseTask?.generation == leasedGeneration
        let matchesActiveEngine = activeEngineGeneration == leasedGeneration && activeEngine != nil
        guard matchesActiveLease || matchesPendingLease || matchesActiveEngine else {
            return
        }

        let preemptedAtGeneration = generation
        generation = generation.next()

        let leaseTaskToCancel = pendingLeaseTask?.task
        pendingLeaseTask = nil
        let leaseToRelease = activeOutputLease
        activeOutputLease = nil
        let engineToPreempt = activeEngine
        activeEngine = nil
        activeEngineGeneration = nil

        leaseTaskToCancel?.cancel()
        if let engineToPreempt {
            await engineToPreempt.preemptSpeechOutput(
                upTo: preemptedAtGeneration,
                reason: .arbitrator
            )
        }
        if let leaseToRelease {
            await audioArbitrator.releaseOutputLease(leaseToRelease)
        }
    }

    private func preemptActiveOutput(reason: SpeechOutputPreemptionReason) async {
        let preemptedAtGeneration = generation
        generation = generation.next()

        let leaseTaskToCancel = pendingLeaseTask?.task
        pendingLeaseTask = nil
        let leaseToRelease = activeOutputLease
        activeOutputLease = nil
        let engineToPreempt = activeEngine
        activeEngine = nil
        activeEngineGeneration = nil

        leaseTaskToCancel?.cancel()
        if let engineToPreempt {
            await engineToPreempt.preemptSpeechOutput(
                upTo: preemptedAtGeneration,
                reason: reason
            )
        }
        if let leaseToRelease {
            await audioArbitrator.releaseOutputLease(leaseToRelease)
        }
    }
}
