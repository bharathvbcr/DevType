import AppKit
import CoreAudio
import Foundation

/// Audible feedback cues owned by voice dictation.
public enum VoiceSoundCue: String, Sendable, Equatable {
    case start
    case finish
}

/// Narrow seam for playing in-app sound cues so unit tests verify ordering and suppression
/// without invoking AppKit audio hardware.
public protocol VoiceSoundCuePlaying: Sendable {
    func play(_ cue: VoiceSoundCue) async
}

/// Default production cue player using AppKit's public `NSSound.beep()` on `@MainActor`.
public struct SystemSoundCuePlayer: VoiceSoundCuePlaying {
    public init() {}

    public func play(_ cue: VoiceSoundCue) async {
        _ = cue
        await MainActor.run {
            NSSound.beep()
        }
    }
}

/// Narrow actor seam for notifying a capture engine that the system default output route
/// changed while capture is active, without widening `VoiceCaptureEngine`.
public protocol OutputRouteChangeObserving: Actor {
    func notifyOutputRouteChange(_ route: AudioDeviceRoute)
}

/// Centralized half-duplex arbitrator between microphone capture and in-app audio output.
///
/// Enforces three invariants:
/// 1. In-app feedback cues and speech synthesis playback never overlap an active microphone tap.
/// 2. Start cues either complete (with a bounded settling window < 250 ms) before the capture
///    lease is granted, or are suppressed when input and output share a slow-start wireless
///    transport (for example Bluetooth or AirPlay) to avoid profile flapping.
/// 3. Real-time system default output hot-swaps are observed through `OutputDeviceInspector`
///    and forwarded to active capture sessions and active speech output leases.
public actor VoiceAudioArbitrator {
    public static let shared = VoiceAudioArbitrator()

    /// Opaque ownership token for an active microphone capture lease.
    public struct CaptureLease: Sendable, Equatable {
        public let id: UUID
        public let generation: SessionGeneration

        public init(id: UUID = UUID(), generation: SessionGeneration) {
            self.id = id
            self.generation = generation
        }
    }

    /// Opaque ownership token for an active speech synthesis output lease.
    public struct OutputLease: Sendable, Equatable {
        public let id: UUID
        public let generation: SessionGeneration

        public init(id: UUID = UUID(), generation: SessionGeneration) {
            self.id = id
            self.generation = generation
        }
    }

    /// Default settling delay after playing a start cue before opening the microphone tap.
    /// Kept well below `maximumStartCueBudgetNanoseconds` so dictation stays responsive.
    public static let defaultStartCueSettlingNanoseconds: UInt64 = 120_000_000
    /// Hard upper bound on combined start cue playback and settling wait (250 ms).
    public static let maximumStartCueBudgetNanoseconds: UInt64 = 250_000_000

    private let outputInspector: any OutputDeviceInspecting
    private let readInputRoute: @Sendable () -> AudioDeviceRoute
    private let soundPlayer: any VoiceSoundCuePlaying
    private let diagnosticsRecorder: VoiceDiagnosticsRecorder
    private let startCueSettlingNanoseconds: UInt64

    private var activeCaptureLease: CaptureLease?
    private var activeOutputRouteChangeHandler: (@Sendable (AudioDeviceRoute) async -> Void)?
    private var activeOutputLease: OutputLease?
    private var activeOutputPreemptHandler: (@Sendable () async -> Void)?
    private var activeOutputLeaseRouteChangeHandler: (@Sendable (AudioDeviceRoute) async -> Void)?
    private var preemptedOutputLeaseID: UUID?
    private var activeOutputCount: Int = 0
    private var captureWaiters: [(id: UUID, continuation: CheckedContinuation<Bool, Never>)] = []
    private var outputWaiters: [(id: UUID, continuation: CheckedContinuation<Bool, Never>)] = []
    private var isObservingOutput = false
    private var lastObservedOutputRoute: AudioDeviceRoute?
    private var outputRouteObservers: [UUID: @Sendable (AudioDeviceRoute) async -> Void] = [:]

    public init(
        outputInspector: any OutputDeviceInspecting = OutputDeviceInspector.shared,
        readInputRoute: @escaping @Sendable () -> AudioDeviceRoute = { OutputDeviceInspector.currentInputRoute() },
        soundPlayer: any VoiceSoundCuePlaying = SystemSoundCuePlayer(),
        diagnosticsRecorder: VoiceDiagnosticsRecorder = .shared,
        startCueSettlingNanoseconds: UInt64 = VoiceAudioArbitrator.defaultStartCueSettlingNanoseconds
    ) {
        self.outputInspector = outputInspector
        self.readInputRoute = readInputRoute
        self.soundPlayer = soundPlayer
        self.diagnosticsRecorder = diagnosticsRecorder
        self.startCueSettlingNanoseconds = min(
            startCueSettlingNanoseconds,
            Self.maximumStartCueBudgetNanoseconds
        )
    }

    /// Isolated no-op instance for unit tests that construct `VoiceSessionCoordinator` with
    /// a capture spy and do not want shared singleton state or real system beeps.
    static func makeTestingInstance() -> VoiceAudioArbitrator {
        VoiceAudioArbitrator(
            outputInspector: NoOpOutputDeviceInspector(),
            readInputRoute: { AudioDeviceRoute(deviceID: nil, transportType: nil) },
            soundPlayer: NoOpSoundCuePlayer(),
            diagnosticsRecorder: .shared,
            startCueSettlingNanoseconds: 0
        )
    }

    // MARK: - Route Policy

    /// Suppresses the start cue when input and output share a slow-start wireless transport
    /// (such as Bluetooth or AirPlay), where playing a beep right before opening the mic
    /// triggers A2DP/HFP profile flapping and drops early speech.
    public static func shouldSuppressStartCue(
        input: AudioDeviceRoute,
        output: AudioDeviceRoute
    ) -> Bool {
        guard input.isSlowStartWireless, output.isSlowStartWireless else {
            return false
        }
        if let inputID = input.deviceID, let outputID = output.deviceID, inputID == outputID {
            return true
        }
        return input.transportType != nil && input.transportType == output.transportType
    }

    // MARK: - Capture Lease

    /// True while a microphone capture session currently holds the half-duplex lease.
    public var isCaptureLeaseActive: Bool {
        activeCaptureLease != nil
    }

    /// The generation currently holding the capture lease, if any.
    public var currentCaptureGeneration: SessionGeneration? {
        activeCaptureLease?.generation
    }

    /// Acquires exclusive half-duplex capture ownership for `generation`.
    ///
    /// When `playStartCue` is true, plays the start cue and waits for the bounded settling window
    /// before granting the lease — or suppresses the cue when input and output share a slow-start
    /// wireless transport. Throws `CancellationError` without holding a lease if cancelled.
    public func acquireCaptureLease(
        for generation: SessionGeneration,
        playStartCue: Bool,
        onOutputRouteChange: (@Sendable (AudioDeviceRoute) async -> Void)? = nil
    ) async throws -> CaptureLease {
        ensureOutputObservationStarted()
        try await waitUntilChannelFree(requester: "capture", generation: generation)
        try Task.checkCancellation()

        if playStartCue {
            let inputRoute = readInputRoute()
            let outputRoute = outputInspector.currentOutputRoute()
            lastObservedOutputRoute = outputRoute

            if Self.shouldSuppressStartCue(input: inputRoute, output: outputRoute) {
                diagnosticsRecorder.record(
                    "audio.cueSuppressed",
                    suppressed: true,
                    note: "cue=start reason=sharedWirelessTransport input=\(inputRoute.transportLabel) output=\(outputRoute.transportLabel)"
                )
            } else {
                try await playStartCueAndSettle()
            }
            // If another caller entered while we were suspended, re-check before claiming the lease.
            try await waitUntilChannelFree(requester: "capture", generation: generation)
            try Task.checkCancellation()
        }

        let lease = CaptureLease(generation: generation)
        activeCaptureLease = lease
        activeOutputRouteChangeHandler = onOutputRouteChange
        return lease
    }

    /// Releases `lease` if it is still the active capture lease, wakes any deferred output
    /// requests, and optionally plays the finish cue after the microphone is closed.
    public func releaseCaptureLease(
        _ lease: CaptureLease,
        playFinishCue: Bool = false
    ) async {
        if activeCaptureLease == lease {
            activeCaptureLease = nil
            activeOutputRouteChangeHandler = nil
            wakeWaiters()
        }
        if playFinishCue {
            await playCue(.finish)
        }
    }

    /// Releases the active capture lease if it belongs to `generation`.
    public func releaseCaptureLease(
        for generation: SessionGeneration,
        playFinishCue: Bool = false
    ) async {
        if let active = activeCaptureLease, active.generation == generation {
            activeCaptureLease = nil
            activeOutputRouteChangeHandler = nil
            wakeWaiters()
        }
        if playFinishCue {
            await playCue(.finish)
        }
    }

    // MARK: - Output Lease

    /// True while a speech synthesis output session currently holds the half-duplex output lease.
    public var isOutputLeaseActive: Bool {
        activeOutputLease != nil
    }

    /// The generation currently holding the speech output lease, if any.
    public var currentOutputGeneration: SessionGeneration? {
        activeOutputLease?.generation
    }

    /// Acquires exclusive half-duplex output ownership for `generation`.
    ///
    /// If microphone capture currently holds the lease, this call defers until capture releases
    /// or the task is cancelled (`CancellationError`). If another output lease is active while
    /// capture is idle, the prior output lease is preempted and awaited before granting the new lease.
    public func acquireOutputLease(
        for generation: SessionGeneration,
        onPreempt: (@Sendable () async -> Void)? = nil,
        onOutputRouteChange: (@Sendable (AudioDeviceRoute) async -> Void)? = nil
    ) async throws -> OutputLease {
        ensureOutputObservationStarted()
        try await waitUntilOutputLeaseAvailable(requester: "output", generation: generation)
        try Task.checkCancellation()

        let lease = OutputLease(generation: generation)
        activeOutputLease = lease
        activeOutputPreemptHandler = onPreempt
        activeOutputLeaseRouteChangeHandler = onOutputRouteChange
        preemptedOutputLeaseID = nil
        return lease
    }

    /// Releases `lease` if it is still the active output lease and wakes any waiting capture
    /// or output requests.
    public func releaseOutputLease(_ lease: OutputLease) {
        guard activeOutputLease == lease else { return }
        clearActiveOutputLease()
        wakeWaiters()
    }

    /// Releases the active output lease if it belongs to `generation`.
    public func releaseOutputLease(for generation: SessionGeneration) {
        guard let active = activeOutputLease, active.generation == generation else { return }
        clearActiveOutputLease()
        wakeWaiters()
    }

    /// Preempts any active speech output lease and waits until it releases.
    /// Safe to call when no output lease is active (returns immediately).
    public func preemptActiveOutput(reason: String = "dictation") async {
        while let existing = activeOutputLease {
            if Task.isCancelled { return }
            if preemptedOutputLeaseID != existing.id {
                await preemptOutputLease(
                    existing,
                    requester: reason,
                    note: "requester=\(reason) outputGeneration=\(existing.generation.rawValue)"
                )
                continue
            }
            let waiterID = UUID()
            let released = await withTaskCancellationHandler {
                await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                    if Task.isCancelled {
                        continuation.resume(returning: false)
                        return
                    }
                    if activeOutputLease == nil {
                        continuation.resume(returning: true)
                        return
                    }
                    captureWaiters.append((waiterID, continuation))
                }
            } onCancel: {
                Task { await self.cancelWaiter(id: waiterID) }
            }
            if !released {
                return
            }
        }
    }

    // MARK: - In-App Audio Output

    /// Plays an in-app sound cue once microphone capture does not hold the lease.
    /// If capture is active, this request defers until capture releases the lease.
    public func playCue(_ cue: VoiceSoundCue) async {
        await requestAudioOutput(label: "cue.\(cue.rawValue)") { [soundPlayer, diagnosticsRecorder] in
            await soundPlayer.play(cue)
            diagnosticsRecorder.record(
                "audio.cuePlayed",
                suppressed: false,
                note: "cue=\(cue.rawValue) settleMs=0"
            )
        }
    }

    /// Runs an arbitrary in-app audio output operation (sound cue or future speech playback)
    /// under half-duplex exclusion, deferring while capture holds the lease.
    public func requestAudioOutput(
        label: String,
        perform: @Sendable () async -> Void
    ) async {
        do {
            try await waitUntilCaptureIdle(requester: label)
        } catch {
            return
        }
        guard !Task.isCancelled else { return }

        activeOutputCount += 1
        defer { endOutputPlayback() }
        await perform()
    }

    // MARK: - Output Route Observation

    /// Returns the current system default output device route from `OutputDeviceInspecting`.
    public func currentOutputRoute() -> AudioDeviceRoute {
        outputInspector.currentOutputRoute()
    }

    /// Registers a persistent observer that receives system default output route changes even when
    /// no capture or output lease is active, and starts Core Audio output observation.
    @discardableResult
    public func addOutputRouteObserver(
        _ handler: @escaping @Sendable (AudioDeviceRoute) async -> Void
    ) -> UUID {
        let id = UUID()
        outputRouteObservers[id] = handler
        ensureOutputObservationStarted()
        return id
    }

    /// Removes a previously registered persistent output route observer.
    public func removeOutputRouteObserver(_ id: UUID) {
        outputRouteObservers.removeValue(forKey: id)
    }

    /// Starts Core Audio output observation if not already active. Safe to call repeatedly.
    public func startObservingOutputChanges() {
        ensureOutputObservationStarted()
    }

    /// Stops Core Audio output observation.
    public func stopObservingOutputChanges() {
        guard isObservingOutput else { return }
        isObservingOutput = false
        outputInspector.stopObservingDefaultOutputChanges()
    }

    private func ensureOutputObservationStarted() {
        guard !isObservingOutput else { return }
        isObservingOutput = true
        lastObservedOutputRoute = outputInspector.currentOutputRoute()
        outputInspector.startObservingDefaultOutputChanges { [weak self] route in
            Task { await self?.handleOutputRouteChanged(route) }
        }
    }

    private func handleOutputRouteChanged(_ route: AudioDeviceRoute) async {
        let previous = lastObservedOutputRoute
        lastObservedOutputRoute = route
        let isCapturing = activeCaptureLease != nil
        let isOutputting = activeOutputLease != nil
        diagnosticsRecorder.record(
            "audio.outputRouteChanged",
            note: "from=\(previous?.transportLabel ?? "none") to=\(route.transportLabel) device=\(route.deviceID.map(String.init) ?? "none") capturing=\(isCapturing) outputting=\(isOutputting)"
        )
        if isCapturing, let handler = activeOutputRouteChangeHandler {
            await handler(route)
        }
        if isOutputting, let outputHandler = activeOutputLeaseRouteChangeHandler {
            await outputHandler(route)
        }
        let persistentObservers = Array(outputRouteObservers.values)
        for observer in persistentObservers {
            await observer(route)
        }
    }

    // MARK: - Internal Synchronization

    private func playStartCueAndSettle() async throws {
        activeOutputCount += 1
        defer { endOutputPlayback() }

        let startedAt = DispatchTime.now().uptimeNanoseconds
        await soundPlayer.play(.start)
        try Task.checkCancellation()

        let elapsed = DispatchTime.now().uptimeNanoseconds &- startedAt
        let remainingBudget = Self.maximumStartCueBudgetNanoseconds > elapsed
            ? Self.maximumStartCueBudgetNanoseconds - elapsed
            : 0
        let settleDelay = min(startCueSettlingNanoseconds, remainingBudget)

        diagnosticsRecorder.record(
            "audio.cuePlayed",
            suppressed: false,
            note: "cue=start settleMs=\(settleDelay / 1_000_000)"
        )

        if settleDelay > 0 {
            try await Task.sleep(nanoseconds: settleDelay)
        }
    }

    private func endOutputPlayback() {
        activeOutputCount = max(0, activeOutputCount - 1)
        if activeOutputCount == 0 {
            wakeWaiters()
        }
    }

    /// Runs the active output lease's preempt handler, then reclaims the lease if its owner did not
    /// release it. A deallocated owner's weak handler is a no-op, and an owner that has already gone
    /// idle may ignore the request; either way nobody is left to release the lease, and without this
    /// every later capture or output request would wait on it forever.
    private func preemptOutputLease(_ lease: OutputLease, requester: String, note: String) async {
        preemptedOutputLeaseID = lease.id
        let preemptHandler = activeOutputPreemptHandler
        diagnosticsRecorder.record("audio.outputPreempted", note: note)
        if let preemptHandler {
            await preemptHandler()
        }
        guard activeOutputLease?.id == lease.id else { return }
        diagnosticsRecorder.record(
            "audio.outputLeaseReclaimed",
            note: "requester=\(requester) outputGeneration=\(lease.generation.rawValue)"
        )
        clearActiveOutputLease()
        wakeWaiters()
    }

    private func clearActiveOutputLease() {
        activeOutputLease = nil
        activeOutputPreemptHandler = nil
        activeOutputLeaseRouteChangeHandler = nil
        preemptedOutputLeaseID = nil
    }

    private func waitUntilChannelFree(
        requester: String,
        generation: SessionGeneration
    ) async throws {
        while activeCaptureLease != nil || activeOutputCount > 0 || activeOutputLease != nil {
            try Task.checkCancellation()
            if let existingOutput = activeOutputLease, preemptedOutputLeaseID != existingOutput.id {
                await preemptOutputLease(
                    existingOutput,
                    requester: requester,
                    note: "requester=\(requester) generation=\(generation.rawValue) outputGeneration=\(existingOutput.generation.rawValue)"
                )
                continue
            }
            let waiterID = UUID()
            diagnosticsRecorder.record(
                "audio.leaseWait",
                note: "requester=\(requester) generation=\(generation.rawValue) holder=\(activeCaptureLease?.generation.rawValue ?? 0) outputActive=\(activeOutputCount > 0 || activeOutputLease != nil)"
            )
            let granted = await withTaskCancellationHandler {
                await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                    if Task.isCancelled {
                        continuation.resume(returning: false)
                        return
                    }
                    if activeCaptureLease == nil && activeOutputCount == 0 && activeOutputLease == nil {
                        continuation.resume(returning: true)
                        return
                    }
                    captureWaiters.append((waiterID, continuation))
                }
            } onCancel: {
                Task { await self.cancelWaiter(id: waiterID) }
            }
            if !granted || Task.isCancelled {
                throw CancellationError()
            }
        }
    }

    private func waitUntilOutputLeaseAvailable(
        requester: String,
        generation: SessionGeneration
    ) async throws {
        while activeCaptureLease != nil || activeOutputLease != nil {
            try Task.checkCancellation()
            if activeCaptureLease == nil,
               let existingOutput = activeOutputLease,
               preemptedOutputLeaseID != existingOutput.id {
                await preemptOutputLease(
                    existingOutput,
                    requester: requester,
                    note: "requester=\(requester) generation=\(generation.rawValue) outputGeneration=\(existingOutput.generation.rawValue)"
                )
                continue
            }
            let waiterID = UUID()
            diagnosticsRecorder.record(
                "audio.leaseWait",
                note: "requester=\(requester) generation=\(generation.rawValue) holder=\(activeCaptureLease?.generation.rawValue ?? 0) outputHolder=\(activeOutputLease?.generation.rawValue ?? 0)"
            )
            let granted = await withTaskCancellationHandler {
                await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                    if Task.isCancelled {
                        continuation.resume(returning: false)
                        return
                    }
                    if activeCaptureLease == nil && activeOutputLease == nil {
                        continuation.resume(returning: true)
                        return
                    }
                    outputWaiters.append((waiterID, continuation))
                }
            } onCancel: {
                Task { await self.cancelWaiter(id: waiterID) }
            }
            if !granted || Task.isCancelled {
                throw CancellationError()
            }
        }
    }

    private func waitUntilCaptureIdle(requester: String) async throws {
        while activeCaptureLease != nil {
            try Task.checkCancellation()
            let waiterID = UUID()
            diagnosticsRecorder.record(
                "audio.leaseWait",
                note: "requester=\(requester) holder=\(activeCaptureLease?.generation.rawValue ?? 0)"
            )
            let granted = await withTaskCancellationHandler {
                await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                    if Task.isCancelled {
                        continuation.resume(returning: false)
                        return
                    }
                    if activeCaptureLease == nil {
                        continuation.resume(returning: true)
                        return
                    }
                    outputWaiters.append((waiterID, continuation))
                }
            } onCancel: {
                Task { await self.cancelWaiter(id: waiterID) }
            }
            if !granted || Task.isCancelled {
                throw CancellationError()
            }
        }
    }

    private func cancelWaiter(id: UUID) {
        if let index = captureWaiters.firstIndex(where: { $0.id == id }) {
            let waiter = captureWaiters.remove(at: index)
            waiter.continuation.resume(returning: false)
            return
        }
        if let index = outputWaiters.firstIndex(where: { $0.id == id }) {
            let waiter = outputWaiters.remove(at: index)
            waiter.continuation.resume(returning: false)
        }
    }

    private func wakeWaiters() {
        if activeCaptureLease == nil && activeOutputCount == 0 && activeOutputLease == nil {
            let captures = captureWaiters
            captureWaiters.removeAll()
            for waiter in captures {
                waiter.continuation.resume(returning: true)
            }
        }
        if activeCaptureLease == nil && activeOutputLease == nil {
            let outputs = outputWaiters
            outputWaiters.removeAll()
            for waiter in outputs {
                waiter.continuation.resume(returning: true)
            }
        }
    }
}

// MARK: - Testing No-Op Doubles

private final class NoOpOutputDeviceInspector: OutputDeviceInspecting, @unchecked Sendable {
    private static let defaultDeviceID: AudioObjectID = 10

    func defaultOutputDevice() -> AudioObjectID? { Self.defaultDeviceID }
    func transportType(of device: AudioObjectID) -> UInt32? {
        device == Self.defaultDeviceID ? kAudioDeviceTransportTypeBuiltIn : nil
    }
    func currentOutputRoute() -> AudioDeviceRoute {
        AudioDeviceRoute(
            deviceID: Self.defaultDeviceID,
            transportType: kAudioDeviceTransportTypeBuiltIn
        )
    }
    func startObservingDefaultOutputChanges(_ onChange: @escaping @Sendable (AudioDeviceRoute) -> Void) {
        _ = onChange
    }
    func stopObservingDefaultOutputChanges() {}
}

private struct NoOpSoundCuePlayer: VoiceSoundCuePlaying {
    func play(_ cue: VoiceSoundCue) async {
        _ = cue
    }
}
