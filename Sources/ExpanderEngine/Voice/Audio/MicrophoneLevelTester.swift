import Foundation

/// The microphone a recording started now would use. Capture follows the system default input, so
/// this is a fact to show, not a choice DevType makes.
public enum VoiceInputDevice: Equatable, Sendable {
    case none
    /// `nil` when Core Audio reports a device but not its name.
    case device(name: String?)

    public static func current() -> VoiceInputDevice {
        guard let device = InputDeviceInspector.defaultInputDevice() else { return .none }
        return .device(name: InputDeviceInspector.name(of: device))
    }
}

/// Listens to the default input for a few seconds and reports whether anything was heard.
///
/// Nothing is written or transcribed: each chunk is reduced to one peak value and dropped.
/// Cancelling the task that called `run` ends the test and gives the audio channel back.
public actor MicrophoneLevelTester {
    public enum Outcome: String, Sendable, CaseIterable {
        case heard
        /// The input ran for the whole test and stayed below `audibleLevel`.
        case silent
        /// Ended early before anything was heard, so there is no verdict.
        case stopped
        case noDevice
        case notPermitted
        /// Dictation or Read Aloud holds the audio channel.
        case busy
        /// The input could not be opened, or went away during the test.
        case failed
    }

    public static let shared = MicrophoneLevelTester()

    /// Peak sample value that counts as sound, about -34 dBFS. Chosen, not measured: above the
    /// noise floor of a quiet room and well below speech at arm's length.
    public static let audibleLevel: Float = 0.02

    /// Lease identity only. Dictation numbers its generations upward from zero, so releasing "by
    /// generation" can never reach this lease.
    private static let leaseGeneration = SessionGeneration(rawValue: .max)

    private let arbitrator: VoiceAudioArbitrator
    private let hasPermission: @Sendable () -> Bool
    private let hasInputDevice: @Sendable () -> Bool
    private let openInput: @Sendable () throws -> any CaptureInput
    private let duration: Duration
    private let pollInterval: Duration
    /// The run that owns the microphone. Raised once that run is cancelled, which is some time
    /// before it has closed the input and returned the lease.
    private var currentRunCancelled: OneWayFlag?

    init(
        arbitrator: VoiceAudioArbitrator = .shared,
        hasPermission: @escaping @Sendable () -> Bool = { DurableVoiceCapture.checkMicrophonePermission() },
        hasInputDevice: @escaping @Sendable () -> Bool = { InputDeviceInspector.defaultInputDevice() != nil },
        openInput: @escaping @Sendable () throws -> any CaptureInput = { try AVAudioEngineCaptureInput() },
        duration: Duration = .seconds(10),
        pollInterval: Duration = .milliseconds(100)
    ) {
        self.arbitrator = arbitrator
        self.hasPermission = hasPermission
        self.hasInputDevice = hasInputDevice
        self.openInput = openInput
        self.duration = duration
        self.pollInterval = pollInterval
    }

    /// Runs one test. `onLevel` gets the peak (0...1) of each batch of audio, on this actor.
    public func run(onLevel: @escaping @Sendable (Float) -> Void) async -> Outcome {
        // A stopped run still has to close the microphone. That is a moment's wait, not a conflict.
        while let currentRunCancelled {
            guard currentRunCancelled.isRaised else { return .busy }
            try? await Task.sleep(for: pollInterval)
            guard !Task.isCancelled else { return .stopped }
        }
        guard hasPermission() else { return .notPermitted }
        guard hasInputDevice() else { return .noDevice }
        let cancelled = OneWayFlag()
        currentRunCancelled = cancelled
        defer { currentRunCancelled = nil }
        return await withTaskCancellationHandler {
            await listenWithLease(onLevel: onLevel)
        } onCancel: {
            cancelled.raise()
        }
    }

    private func listenWithLease(onLevel: @Sendable (Float) -> Void) async -> Outcome {
        // Refuse rather than queue. The arbitrator serves a queued capture first, so a test that
        // waited behind a dictation would open the microphone after the user moved on, and one
        // that asked during Read Aloud would cut it off.
        if await arbitrator.isCaptureLeaseActive { return .busy }
        if await arbitrator.isOutputLeaseActive { return .busy }
        let lease: VoiceAudioArbitrator.CaptureLease
        do {
            lease = try await arbitrator.acquireCaptureLease(for: Self.leaseGeneration, playStartCue: false)
        } catch {
            return .stopped
        }
        let outcome = await listen(onLevel: onLevel)
        await arbitrator.releaseCaptureLease(lease)
        return outcome
    }

    private func listen(onLevel: @Sendable (Float) -> Void) async -> Outcome {
        guard !Task.isCancelled else { return .stopped }
        let input: any CaptureInput
        do {
            input = try openInput()
        } catch let failure as VoiceFailure where failure.code == .noMicrophone {
            return .noDevice
        } catch {
            return .failed
        }

        let pool = AudioBufferPool(capturing: input.format)
        let deviceChange = OneWayFlag()
        do {
            try input.start(into: pool, onDeviceChange: { deviceChange.raise() })
        } catch {
            return .failed
        }
        defer { input.stop() }

        let deadline = ContinuousClock.now + duration
        var hasHeard = false
        while !Task.isCancelled, !deviceChange.isRaised, ContinuousClock.now < deadline {
            try? await Task.sleep(for: pollInterval)
            let chunks = pool.dequeueAll()
            guard !chunks.isEmpty else { continue }
            let peak = chunks.reduce(Float(0)) { max($0, Self.peak(of: $1)) }
            if peak >= Self.audibleLevel { hasHeard = true }
            onLevel(min(peak, 1))
        }

        if hasHeard { return .heard }
        if deviceChange.isRaised { return .failed }
        return Task.isCancelled ? .stopped : .silent
    }

    /// The largest absolute sample across every channel.
    static func peak(of chunk: AudioBufferPool.Chunk) -> Float {
        guard let buffer = chunk.makePCMBuffer(), let channels = buffer.floatChannelData else { return 0 }
        // Interleaved audio keeps every channel in the first plane.
        let interleaved = buffer.format.isInterleaved
        let channelCount = Int(buffer.format.channelCount)
        let planes = interleaved ? 1 : channelCount
        let samples = Int(buffer.frameLength) * (interleaved ? channelCount : 1)
        var peak: Float = 0
        for plane in 0..<planes {
            for index in 0..<samples {
                let magnitude = abs(channels[plane][index])
                if magnitude.isFinite, magnitude > peak { peak = magnitude }
            }
        }
        return peak
    }

    /// Where `level` sits on a meter that shows -60 dBFS to full scale. Speech uses only the
    /// bottom few percent of a linear scale.
    public static func meterFraction(forLevel level: Float) -> Double {
        guard level.isFinite, level > 0 else { return 0 }
        let decibels = 20 * log10(Double(level))
        return min(max((decibels + 60) / 60, 0), 1)
    }
}

/// Raised once, from any thread: a device change or a cancellation.
private final class OneWayFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var raised = false

    var isRaised: Bool { lock.withLock { raised } }
    func raise() { lock.withLock { raised = true } }
}
