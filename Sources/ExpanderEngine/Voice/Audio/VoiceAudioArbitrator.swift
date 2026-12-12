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
/// 1. In-app feedback cues and future speech playback never overlap an active microphone tap.
/// 2. Start cues either complete (with a bounded settling window < 250 ms) before the capture
///    lease is granted, or are suppressed when input and output share a slow-start wireless
///    transport (for example Bluetooth or AirPlay) to avoid profile flapping.
/// 3. Real-time system default output hot-swaps are observed through `OutputDeviceInspector`
///    and forwarded to the active capture session so paired route changes coalesce cleanly.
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

    /// Opaque ownership token for an active speech or in-app audio output lease.
    public struct OutputLease: Sendable, Equatable {
        public let id: UUID
        public let label: String

        public init(id: UUID = UUID(), label: String) {
            self.id = id
            self.label = label
        }
    }

    private struct ActiveOutputLease {
        let lease: OutputLease
        let onPreempt: @Sendable () async -> Void
        let onOutputRouteChange: (@Sendable (AudioDeviceRoute) async -> Void)?
        var isPreempting: Bool = false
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
    private var activeOutputLease: ActiveOutputLease?
    private var activeOutputCount: Int = 0
    private var captureWaiters: [(id: UUID, continuation: CheckedContinuation<Bool, Never>)] = []
    private var outputWaiters: [(id: UUID, continuation: CheckedContinuation<Bool, Never>)] = []
    private var outputLeaseWaiters: [(id: UUID, continuation: CheckedContinuation<Bool, Never>)] = []
    private var isObservingOutput = false
    private var lastObservedOutputRoute: AudioDeviceRoute?

    private var isOutputBusy: Bool {
        activeOutputCount > 0 || activeOutputLease != nil
    }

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
        if activeOutputLease != nil {
            await preemptActiveOutput(reason: "capture")
            try Task.checkCancellation()
        }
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
            // If another caller entered while we were suspended, preempt any output lease
            // and re-check before claiming the lease.
            if activeOutputLease != nil {
                await preemptActiveOutput(reason: "capture")
                try Task.checkCancellation()
            }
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

    /// True while a speech or audio output session currently holds the output lease.
    public var isOutputLeaseActive: Bool {
        activeOutputLease != nil
    }

    /// The label of the currently active output lease, if any.
    public var currentOutputLeaseLabel: String? {
        activeOutputLease?.lease.label
    }

    /// Acquires exclusive ownership of the half-duplex output slot for speech playback.
    ///
    /// Waits while microphone capture holds the lease, preempts any existing output lease
    /// (awaiting its release), and ensures `OutputDeviceInspector` observation is active so
    /// route changes are forwarded to `onOutputRouteChange`.
    public func acquireOutputLease(
        label: String,
        onPreempt: @escaping @Sendable () async -> Void,
        onOutputRouteChange: (@Sendable (AudioDeviceRoute) async -> Void)? = nil
    ) async throws -> OutputLease {
        ensureOutputObservationStarted()

        while activeCaptureLease != nil || activeOutputLease != nil {
            try Task.checkCancellation()
            if activeCaptureLease != nil {
                try await waitUntilCaptureIdle(requester: label)
            } else if activeOutputLease != nil {
                await preemptActiveOutput(reason: label)
            }
        }
        try Task.checkCancellation()

        let lease = OutputLease(label: label)
        activeOutputLease = ActiveOutputLease(
            lease: lease,
            onPreempt: onPreempt,
            onOutputRouteChange: onOutputRouteChange
        )
        return lease
    }

    /// Releases `lease` if it is still the active output lease and wakes any waiting callers.
    public func releaseOutputLease(_ lease: OutputLease) {
        guard activeOutputLease?.lease == lease else { return }
        activeOutputLease = nil
        wakeWaiters()
    }

    /// Preempts any active output lease and waits for the holder to release it before returning.
    public func preemptActiveOutput(reason: String = "preempt") async {
        while let active = activeOutputLease {
            let targetID = active.lease.id
            if !active.isPreempting {
                activeOutputLease?.isPreempting = true
                diagnosticsRecorder.record(
                    "audio.outputPreempted",
                    note: "holder=\(active.lease.label) reason=\(reason)"
                )
                let preemptHandler = active.onPreempt
                await preemptHandler()
            }
            guard activeOutputLease?.lease.id == targetID else { continue }
            do {
                try await waitUntilOutputLeaseReleased(leaseID: targetID, requester: reason)
            } catch {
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
        let outputLeaseLabel = activeOutputLease?.lease.label
        diagnosticsRecorder.record(
            "audio.outputRouteChanged",
            note: "from=\(previous?.transportLabel ?? "none") to=\(route.transportLabel) device=\(route.deviceID.map(String.init) ?? "none") capturing=\(isCapturing) outputLease=\(outputLeaseLabel ?? "none")"
        )
        if isCapturing, let handler = activeOutputRouteChangeHandler {
            await handler(route)
        }
        if let outputHandler = activeOutputLease?.onOutputRouteChange {
            await outputHandler(route)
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

    private func waitUntilChannelFree(
        requester: String,
        generation: SessionGeneration
    ) async throws {
        while activeCaptureLease != nil || isOutputBusy {
            try Task.checkCancellation()
            let waiterID = UUID()
            diagnosticsRecorder.record(
                "audio.leaseWait",
                note: "requester=\(requester) generation=\(generation.rawValue) holder=\(activeCaptureLease?.generation.rawValue ?? 0) outputActive=\(isOutputBusy)"
            )
            let granted = await withTaskCancellationHandler {
                await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                    if Task.isCancelled {
                        continuation.resume(returning: false)
                        return
                    }
                    if activeCaptureLease == nil && !isOutputBusy {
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

    private func waitUntilOutputLeaseReleased(
        leaseID: UUID,
        requester: String
    ) async throws {
        while activeOutputLease?.lease.id == leaseID {
            try Task.checkCancellation()
            let waiterID = UUID()
            diagnosticsRecorder.record(
                "audio.leaseWait",
                note: "requester=\(requester) holder=\(activeOutputLease?.lease.label ?? "none") outputActive=true"
            )
            let granted = await withTaskCancellationHandler {
                await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                    if Task.isCancelled {
                        continuation.resume(returning: false)
                        return
                    }
                    if activeOutputLease?.lease.id != leaseID {
                        continuation.resume(returning: true)
                        return
                    }
                    outputLeaseWaiters.append((waiterID, continuation))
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
            return
        }
        if let index = outputLeaseWaiters.firstIndex(where: { $0.id == id }) {
            let waiter = outputLeaseWaiters.remove(at: index)
            waiter.continuation.resume(returning: false)
        }
    }

    private func wakeWaiters() {
        if activeOutputLease == nil {
            let leaseWaiters = outputLeaseWaiters
            outputLeaseWaiters.removeAll()
            for waiter in leaseWaiters {
                waiter.continuation.resume(returning: true)
            }
        }
        if activeCaptureLease == nil {
            let outputs = outputWaiters
            outputWaiters.removeAll()
            for waiter in outputs {
                waiter.continuation.resume(returning: true)
            }
        }
        if activeCaptureLease == nil && !isOutputBusy {
            let captures = captureWaiters
            captureWaiters.removeAll()
            for waiter in captures {
                waiter.continuation.resume(returning: true)
            }
        }
    }
}

// MARK: - Testing No-Op Doubles

private final class NoOpOutputDeviceInspector: OutputDeviceInspecting, @unchecked Sendable {
    func defaultOutputDevice() -> AudioObjectID? { nil }
    func transportType(of device: AudioObjectID) -> UInt32? { nil }
    func currentOutputRoute() -> AudioDeviceRoute {
        AudioDeviceRoute(deviceID: nil, transportType: nil)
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
