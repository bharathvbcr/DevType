import AppKit
import CoreAudio
import Foundation

/// Audible feedback cues owned by voice dictation.
public enum VoiceSoundCue: String, Sendable, Equatable, CaseIterable {
    case start
    case finish
    /// Capture or recognition failed. Never played when the user cancelled.
    case failure
}

/// Narrow seam for playing in-app sound cues so unit tests verify ordering and suppression
/// without invoking AppKit audio hardware.
public protocol VoiceSoundCuePlaying: Sendable {
    func play(_ cue: VoiceSoundCue) async
}

/// How dictation cues sound. Whether they play at all stays with
/// `VoicePreferences.isSoundFeedbackEnabled`, whose type is fixed because it is synced.
public enum VoiceSoundCuePreferences {
    public static let usesSystemAlertSoundKey = "devtype.voice.useSystemAlertSound"

    /// Replaceable so tests never write the real preferences domain.
    public nonisolated(unsafe) static var defaults: UserDefaults = .standard

    /// Play the macOS alert sound instead of the distinct cues. Off by default. Only the alert
    /// sound triggers the "flash the screen when an alert sound occurs" accessibility option.
    public static var usesSystemAlertSound: Bool {
        get { defaults.bool(forKey: usesSystemAlertSoundKey) }
        set { defaults.set(newValue, forKey: usesSystemAlertSoundKey) }
    }
}

/// Default production cue player. Each cue has its own built-in macOS sound so starting,
/// finishing and failing can be told apart by ear.
public struct SystemSoundCuePlayer: VoiceSoundCuePlaying {
    private let usesSystemAlertSound: @Sendable () -> Bool
    private let playNamedSound: @MainActor @Sendable (String) -> Bool
    private let playAlertSound: @MainActor @Sendable () -> Void

    public init() {
        self.init(
            usesSystemAlertSound: { VoiceSoundCuePreferences.usesSystemAlertSound },
            playNamedSound: { NamedSystemSound.play($0) },
            playAlertSound: { NSSound.beep() }
        )
    }

    init(
        usesSystemAlertSound: @escaping @Sendable () -> Bool,
        playNamedSound: @escaping @MainActor @Sendable (String) -> Bool,
        playAlertSound: @escaping @MainActor @Sendable () -> Void
    ) {
        self.usesSystemAlertSound = usesSystemAlertSound
        self.playNamedSound = playNamedSound
        self.playAlertSound = playAlertSound
    }

    static func soundName(for cue: VoiceSoundCue) -> String {
        switch cue {
        case .start: return "Tink"
        case .finish: return "Pop"
        case .failure: return "Basso"
        }
    }

    /// Returns as soon as the sound has started: the start cue is awaited inside a 250 ms budget.
    public func play(_ cue: VoiceSoundCue) async {
        await MainActor.run {
            if !usesSystemAlertSound(), playNamedSound(Self.soundName(for: cue)) { return }
            playAlertSound()
        }
    }
}

@MainActor
private enum NamedSystemSound {
    /// `NSSound` falls silent as soon as it is released.
    private static var playing: NSSound?

    static func play(_ name: String) -> Bool {
        guard let sound = NSSound(named: NSSound.Name(name)) else { return false }
        playing?.stop()
        playing = sound
        return sound.play()
    }
}

/// Narrow actor seam for notifying a capture engine that the system default output route
/// changed while capture is active, without widening `VoiceCaptureEngine`.
public protocol OutputRouteChangeObserving: Actor {
    func notifyOutputRouteChange(_ route: AudioDeviceRoute)
}

/// Centralized half-duplex arbitrator between microphone capture and in-app audio output.
///
/// Enforces four invariants:
/// 1. In-app feedback cues and speech synthesis playback never overlap an active microphone tap.
/// 2. Start cues either complete (with a bounded settling window < 250 ms) before the capture
///    lease is granted, or are suppressed when input and output share a slow-start wireless
///    transport (for example Bluetooth or AirPlay) to avoid profile flapping.
/// 3. Real-time system default output hot-swaps are observed through `OutputDeviceInspector`
///    and forwarded to active capture sessions and active speech output leases.
/// 4. Requests that wait for the channel are granted in a fixed order: a queued capture first,
///    then queued output (speech leases and cues alike) in the order it asked.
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

    private enum ChannelState {
        case idle
        case captureStarting(id: UUID, generation: SessionGeneration)
        case capturing(
            lease: CaptureLease,
            onOutputRouteChange: (@Sendable (AudioDeviceRoute) async -> Void)?
        )
        case captureFinishing(id: UUID, generation: SessionGeneration)
        case speechOutput(
            lease: OutputLease,
            onPreempt: (@Sendable () async -> Void)?,
            onOutputRouteChange: (@Sendable (AudioDeviceRoute) async -> Void)?,
            preempted: Bool
        )
        case standaloneOutput(id: UUID)

        var isIdle: Bool {
            if case .idle = self {
                return true
            }
            return false
        }

        var isOutputActive: Bool {
            switch self {
            case .speechOutput, .standaloneOutput, .captureStarting, .captureFinishing:
                return true
            case .idle, .capturing:
                return false
            }
        }

        var diagnosticLabel: String {
            switch self {
            case .idle:
                return "idle"
            case .captureStarting:
                return "captureStarting"
            case .capturing:
                return "capturing"
            case .captureFinishing:
                return "captureFinishing"
            case .speechOutput:
                return "speechOutput"
            case .standaloneOutput:
                return "standaloneOutput"
            }
        }
    }

    /// What a queued request wants the channel for. See `nextChannelRequestID` for the grant order.
    private enum ChannelRequestKind {
        case capture
        /// Speech output leases and standalone output (sound cues) alike.
        case output
    }

    private struct ChannelRequest {
        let id: UUID
        let kind: ChannelRequestKind
    }

    private typealias Waiter = (id: UUID, continuation: CheckedContinuation<Bool, Never>)

    private var channelState: ChannelState = .idle
    /// Requests waiting for the channel, in arrival order. The idle channel may be taken only by the
    /// request `nextChannelRequestID` names, so which request is served next never depends on the
    /// order in which the actor happens to run woken tasks.
    private var channelRequests: [ChannelRequest] = []
    /// Suspended tasks: queued channel requests, and `preemptActiveOutput` callers waiting for a
    /// speech output lease to end. All are resumed whenever the channel goes idle and re-check.
    private var parkedWaiters: [Waiter] = []
    private var isObservingOutput = false
    private var lastObservedOutputRoute: AudioDeviceRoute?
    private var outputRouteObservers: [UUID: @Sendable (AudioDeviceRoute) async -> Void] = [:]
    private var outputRouteContinuation: AsyncStream<AudioDeviceRoute>.Continuation?
    private var outputRouteConsumerTask: Task<Void, Never>?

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

    deinit {
        if isObservingOutput {
            outputInspector.stopObservingDefaultOutputChanges()
        }
        outputRouteContinuation?.finish()
        outputRouteConsumerTask?.cancel()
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
        if case .capturing = channelState {
            return true
        }
        return false
    }

    /// The generation currently holding the capture lease, if any.
    public var currentCaptureGeneration: SessionGeneration? {
        if case .capturing(let lease, _) = channelState {
            return lease.generation
        }
        return nil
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
        try await waitForChannel(
            kind: .capture,
            requester: "capture",
            preemptionNote: { existing in
                "requester=capture generation=\(generation.rawValue) outputGeneration=\(existing.generation.rawValue)"
            },
            leaseWaitNote: {
                "requester=capture generation=\(generation.rawValue) state=\(channelState.diagnosticLabel) holder=\(currentCaptureGeneration?.rawValue ?? 0) outputActive=\(channelState.isOutputActive)"
            }
        )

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
                let startupID = UUID()
                transition(to: .captureStarting(id: startupID, generation: generation))
                var promotedToCapturing = false
                defer {
                    if !promotedToCapturing,
                       case .captureStarting(let currentID, _) = channelState,
                       currentID == startupID {
                        transition(to: .idle)
                    }
                }

                try await playStartCueAndSettle()
                try Task.checkCancellation()

                let lease = CaptureLease(generation: generation)
                transition(to: .capturing(lease: lease, onOutputRouteChange: onOutputRouteChange))
                promotedToCapturing = true
                return lease
            }
        }

        let lease = CaptureLease(generation: generation)
        transition(to: .capturing(lease: lease, onOutputRouteChange: onOutputRouteChange))
        return lease
    }

    /// Releases `lease` if it is still the active capture lease, optionally plays the finish cue
    /// before returning the channel to idle, and wakes any eligible deferred requests.
    public func releaseCaptureLease(
        _ lease: CaptureLease,
        playFinishCue: Bool = false
    ) async {
        if case .capturing(let activeLease, _) = channelState, activeLease == lease {
            await finishActiveCapture(generation: activeLease.generation, playFinishCue: playFinishCue)
            return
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
        if case .capturing(let activeLease, _) = channelState, activeLease.generation == generation {
            await finishActiveCapture(generation: activeLease.generation, playFinishCue: playFinishCue)
            return
        }
        if playFinishCue {
            await playCue(.finish)
        }
    }

    // MARK: - Output Lease

    /// True while a speech synthesis output session currently holds the half-duplex output lease.
    public var isOutputLeaseActive: Bool {
        if case .speechOutput = channelState {
            return true
        }
        return false
    }

    /// The generation currently holding the speech output lease, if any.
    public var currentOutputGeneration: SessionGeneration? {
        if case .speechOutput(let lease, _, _, _) = channelState {
            return lease.generation
        }
        return nil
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
        try await waitForChannel(
            kind: .output,
            requester: "output",
            preemptionNote: { existing in
                "requester=output generation=\(generation.rawValue) outputGeneration=\(existing.generation.rawValue)"
            },
            leaseWaitNote: {
                "requester=output generation=\(generation.rawValue) state=\(channelState.diagnosticLabel) holder=\(currentCaptureGeneration?.rawValue ?? 0) outputHolder=\(currentOutputGeneration?.rawValue ?? 0)"
            }
        )

        let lease = OutputLease(generation: generation)
        transition(
            to: .speechOutput(
                lease: lease,
                onPreempt: onPreempt,
                onOutputRouteChange: onOutputRouteChange,
                preempted: false
            )
        )
        return lease
    }

    /// Releases `lease` if it is still the active output lease and wakes any waiting capture
    /// or output requests.
    public func releaseOutputLease(_ lease: OutputLease) {
        guard case .speechOutput(let activeLease, _, _, _) = channelState, activeLease == lease else {
            return
        }
        transition(to: .idle)
    }

    /// Releases the active output lease if it belongs to `generation`.
    public func releaseOutputLease(for generation: SessionGeneration) {
        guard case .speechOutput(let activeLease, _, _, _) = channelState,
              activeLease.generation == generation else {
            return
        }
        transition(to: .idle)
    }

    /// Preempts any active speech output lease and waits until it releases.
    /// Safe to call when no output lease is active (returns immediately).
    public func preemptActiveOutput(reason: String = "dictation") async {
        while case .speechOutput(let existing, _, _, let preempted) = channelState {
            if Task.isCancelled { return }
            if !preempted {
                await preemptOutputLease(
                    existing,
                    requester: reason,
                    note: "requester=\(reason) outputGeneration=\(existing.generation.rawValue)"
                )
                continue
            }
            // Not a channel request: this only waits for the preempted lease to end, so it takes no
            // place in the grant order.
            let released = await park(waiterID: UUID())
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
            try await waitForChannel(
                kind: .output,
                requester: label,
                preemptionNote: nil,
                leaseWaitNote: {
                    "requester=\(label) state=\(channelState.diagnosticLabel) holder=\(currentCaptureGeneration?.rawValue ?? 0)"
                }
            )
        } catch {
            return
        }

        let outputID = UUID()
        transition(to: .standaloneOutput(id: outputID))
        defer {
            if case .standaloneOutput(let currentID) = channelState, currentID == outputID {
                transition(to: .idle)
            }
        }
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
        outputRouteContinuation?.finish()
        outputRouteContinuation = nil
        outputRouteConsumerTask?.cancel()
        outputRouteConsumerTask = nil
    }

    private func ensureOutputObservationStarted() {
        guard !isObservingOutput else { return }
        isObservingOutput = true
        lastObservedOutputRoute = outputInspector.currentOutputRoute()
        let (stream, continuation) = AsyncStream.makeStream(
            of: AudioDeviceRoute.self,
            bufferingPolicy: .unbounded
        )
        outputRouteContinuation = continuation
        outputRouteConsumerTask = Task { [weak self] in
            for await route in stream {
                guard !Task.isCancelled, let self else { break }
                await self.handleOutputRouteChanged(route)
            }
        }
        outputInspector.startObservingDefaultOutputChanges { route in
            continuation.yield(route)
        }
    }

    private func handleOutputRouteChanged(_ route: AudioDeviceRoute) async {
        let previous = lastObservedOutputRoute
        lastObservedOutputRoute = route
        let isCapturing: Bool
        let isOutputting: Bool
        let captureHandler: (@Sendable (AudioDeviceRoute) async -> Void)?
        let outputHandler: (@Sendable (AudioDeviceRoute) async -> Void)?

        switch channelState {
        case .capturing(_, let handler):
            isCapturing = true
            isOutputting = false
            captureHandler = handler
            outputHandler = nil
        case .speechOutput(_, _, let handler, _):
            isCapturing = false
            isOutputting = true
            captureHandler = nil
            outputHandler = handler
        case .idle, .captureStarting, .captureFinishing, .standaloneOutput:
            isCapturing = false
            isOutputting = false
            captureHandler = nil
            outputHandler = nil
        }

        diagnosticsRecorder.record(
            "audio.outputRouteChanged",
            note: "from=\(previous?.transportLabel ?? "none") to=\(route.transportLabel) device=\(route.deviceID.map(String.init) ?? "none") capturing=\(isCapturing) outputting=\(isOutputting)"
        )
        if let captureHandler {
            await captureHandler(route)
        }
        if let outputHandler {
            await outputHandler(route)
        }
        let persistentObservers = Array(outputRouteObservers.values)
        for observer in persistentObservers {
            await observer(route)
        }
    }

    // MARK: - Internal Synchronization

    private func finishActiveCapture(
        generation: SessionGeneration,
        playFinishCue: Bool
    ) async {
        guard playFinishCue else {
            transition(to: .idle)
            return
        }

        let finishID = UUID()
        transition(to: .captureFinishing(id: finishID, generation: generation))
        defer {
            if case .captureFinishing(let currentID, _) = channelState, currentID == finishID {
                transition(to: .idle)
            }
        }

        await soundPlayer.play(.finish)
        diagnosticsRecorder.record(
            "audio.cuePlayed",
            suppressed: false,
            note: "cue=finish settleMs=0"
        )
    }

    private func playStartCueAndSettle() async throws {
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

    /// Runs the active output lease's preempt handler, then reclaims the lease if its owner did not
    /// release it. A deallocated owner's weak handler is a no-op, and an owner that has already gone
    /// idle may ignore the request; either way nobody is left to release the lease, and without this
    /// every later capture or output request would wait on it forever.
    private func preemptOutputLease(_ lease: OutputLease, requester: String, note: String) async {
        guard case .speechOutput(let activeLease, let preemptHandler, let routeChangeHandler, let alreadyPreempted) = channelState,
              activeLease.id == lease.id,
              !alreadyPreempted else {
            return
        }

        channelState = .speechOutput(
            lease: activeLease,
            onPreempt: preemptHandler,
            onOutputRouteChange: routeChangeHandler,
            preempted: true
        )
        diagnosticsRecorder.record("audio.outputPreempted", note: note)

        defer {
            if case .speechOutput(let remainingLease, _, _, _) = channelState,
               remainingLease.id == lease.id {
                diagnosticsRecorder.record(
                    "audio.outputLeaseReclaimed",
                    note: "requester=\(requester) outputGeneration=\(lease.generation.rawValue)"
                )
                transition(to: .idle)
            }
        }

        if let preemptHandler {
            await preemptHandler()
        }
    }

    /// Waits until the channel can be granted to this request and returns with it granted: the caller
    /// must take it (`transition`) before its next suspension point. Throws `CancellationError`,
    /// holding nothing and having given up its place, if the task is cancelled first.
    ///
    /// A request that finds the channel busy, or other requests already waiting, joins
    /// `channelRequests` and keeps that place until it is granted or withdraws. With a
    /// `preemptionNote`, an unpreempted speech output lease in the way is preempted (dictation and
    /// newer speech both supersede an utterance); without one, the request waits it out.
    private func waitForChannel(
        kind: ChannelRequestKind,
        requester: String,
        preemptionNote: ((OutputLease) -> String)?,
        leaseWaitNote: () -> String
    ) async throws {
        try Task.checkCancellation()
        if isChannelAvailable(to: nil) {
            return
        }

        let request = ChannelRequest(id: UUID(), kind: kind)
        channelRequests.append(request)
        var granted = false
        defer {
            if !granted {
                withdrawChannelRequest(request.id)
            }
        }

        while !isChannelAvailable(to: request.id) {
            try Task.checkCancellation()
            if let preemptionNote,
               case .speechOutput(let existing, _, _, let preempted) = channelState,
               !preempted {
                await preemptOutputLease(existing, requester: requester, note: preemptionNote(existing))
                continue
            }
            diagnosticsRecorder.record("audio.leaseWait", note: leaseWaitNote())
            let resumed = await park(waiterID: request.id)
            if !resumed || Task.isCancelled {
                throw CancellationError()
            }
        }
        try Task.checkCancellation()
        channelRequests.removeAll { $0.id == request.id }
        granted = true
    }

    /// Whether request `id` may take the channel now: the channel is idle and `id` is due next.
    /// A caller that has not queued passes nil, which succeeds only while nobody is waiting.
    private func isChannelAvailable(to id: UUID?) -> Bool {
        channelState.isIdle && nextChannelRequestID == id
    }

    /// The queued request the idle channel goes to next. A capture goes first, so dictation opens the
    /// microphone without waiting behind queued speech or cues; output requests go in the order
    /// they asked, so a later speech lease cannot overtake a cue that asked before it.
    private var nextChannelRequestID: UUID? {
        (channelRequests.first { $0.kind == .capture } ?? channelRequests.first)?.id
    }

    /// Gives up a queued request's place. It may have been due next, so the rest re-check.
    private func withdrawChannelRequest(_ id: UUID) {
        channelRequests.removeAll { $0.id == id }
        if channelState.isIdle {
            resumeParkedWaiters()
        }
    }

    /// Suspends until the channel next goes idle (true) or the task is cancelled (false).
    private func park(waiterID: UUID) async -> Bool {
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                if Task.isCancelled {
                    continuation.resume(returning: false)
                    return
                }
                parkedWaiters.append((waiterID, continuation))
            }
        } onCancel: {
            Task { await self.cancelWaiter(id: waiterID) }
        }
    }

    private func cancelWaiter(id: UUID) {
        guard let index = parkedWaiters.firstIndex(where: { $0.id == id }) else {
            return
        }
        parkedWaiters.remove(at: index).continuation.resume(returning: false)
    }

    private func transition(to newState: ChannelState) {
        channelState = newState
        if newState.isIdle {
            resumeParkedWaiters()
        }
    }

    /// Resumes every parked task to re-check the channel. Only the request due next can take it and
    /// the rest park again, so the order in which the actor runs them does not matter.
    private func resumeParkedWaiters() {
        guard !parkedWaiters.isEmpty else { return }
        let pending = parkedWaiters
        parkedWaiters.removeAll()
        for waiter in pending {
            waiter.continuation.resume(returning: true)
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
