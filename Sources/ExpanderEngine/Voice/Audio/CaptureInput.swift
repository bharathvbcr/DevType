import Foundation
@preconcurrency import AVFoundation

/// One opened microphone input: an engine whose tap feeds an `AudioBufferPool`.
///
/// `DurableVoiceCapture` owns the recording across a whole session; an input lives only until
/// its device changes. Keeping the engine behind this seam is what lets a device switch be
/// rebuilt — and lets that rebuild be driven by a test without a second microphone.
protocol CaptureInput: AnyObject, Sendable {
    /// The format the tap delivers, read from the hardware before `start`.
    var format: AVAudioFormat { get }
    /// How long this input may deliver nothing before it is declared stalled.
    var stallBound: TimeInterval { get }
    /// Whether Apple Voice Processing IO (acoustic echo cancellation) is active on this input.
    var isVoiceProcessingEnabled: Bool { get }
    /// Installs the tap into `pool`, observes configuration and HAL route changes, and starts the
    /// engine. `onDeviceChange` runs on an arbitrary thread when the input/output route or its
    /// format changes. On a throw the input is already stopped.
    func start(into pool: AudioBufferPool, onDeviceChange: @escaping @Sendable () -> Void) throws
    /// Plays a short feedback cue through the capture engine's output graph so acoustic echo
    /// cancellation subtracts it from the microphone stream.
    func playCue(_ cue: VoiceFeedbackCue)
    /// Drains or cancels any in-flight cue playback before teardown or route-change rebuild.
    func drainPendingCues(timeout: TimeInterval)
    /// Stops observing, removes the tap, drains cues, and stops/resets the engine. Idempotent.
    /// Returns after the in-flight tap callback, so no enqueue follows it.
    func stop()
}

extension CaptureInput {
    var isVoiceProcessingEnabled: Bool { false }
    func playCue(_ cue: VoiceFeedbackCue) { _ = cue }
    func drainPendingCues(timeout: TimeInterval) { _ = timeout }
}

/// Which tap API to install. `.automatic` takes the macOS 27 throwing tap where it exists;
/// `.legacy` forces the deprecated one so both stay exercised on a machine that has both.
enum MicrophoneTapAPI: Sendable {
    case automatic
    case legacy
}

/// The system default input through `AVAudioEngine` with Apple Voice Processing IO and an
/// attached `AVAudioPlayerNode` for echo-cancelled feedback cues.
///
/// Note on Bluetooth headsets: enabling Voice Processing IO can cause macOS to negotiate
/// bidirectional Hands-Free Profile (HFP), which lowers playback audio quality for other apps
/// while dictation is active. If `setVoiceProcessingEnabled(true)` throws or the voice-processed
/// engine fails to start on unsupported hardware, DevType falls back cleanly to standard
/// `AVAudioEngine` capture.
final class AVAudioEngineCaptureInput: CaptureInput, @unchecked Sendable {
    let format: AVAudioFormat
    let stallBound: TimeInterval
    let isVoiceProcessingEnabled: Bool

    /// `installTap`'s documented range is 100–400 ms (AVAudioNode.h); ask for the lower bound
    /// rather than a frame count the engine rounds up anyway.
    static let tapRequestSeconds: Double = 0.1

    private let engine: AVAudioEngine
    private let playerNode: AVAudioPlayerNode
    private let tapAPI: MicrophoneTapAPI
    private let lock = NSLock()
    private let cueCondition = NSCondition()
    private var pendingCueCount = 0
    private var monitor: EngineConfigurationMonitor?
    private var routeMonitor: (any AudioRouteMonitor)?
    private let makeRouteMonitor: @Sendable (@escaping @Sendable (AudioRouteChange) -> Void) -> (any AudioRouteMonitor)?
    private var tapInstalled = false
    private var stopped = false

    /// Configures a fresh `AVAudioEngine`, enabling Voice Processing IO when requested and
    /// falling back cleanly to a standard `AVAudioEngine` if `setVoiceProcessingEnabled(true)`
    /// throws on unsupported hardware.
    static func configureEngine(
        enableVoiceProcessing: Bool,
        voiceProcessingEnabler: (AVAudioEngine) throws -> Void = { engine in
            // Touch mainMixerNode before enabling VPIO so the audio unit initializes in
            // full-duplex mode (input + output bound together for acoustic echo cancellation).
            _ = engine.mainMixerNode
            try engine.inputNode.setVoiceProcessingEnabled(true)
        }
    ) -> (engine: AVAudioEngine, isVoiceProcessingEnabled: Bool) {
        var engine = AVAudioEngine()
        var voiceProcessingEnabled = false
        if enableVoiceProcessing {
            do {
                try voiceProcessingEnabler(engine)
                voiceProcessingEnabled = true
            } catch {
                DevTypeLog.voice.info(
                    "[Voice] voice processing IO unavailable; falling back to standard capture \(DevTypeLog.errorMetadata(error), privacy: .public)"
                )
                engine.stop()
                engine.reset()
                engine = AVAudioEngine()
                voiceProcessingEnabled = false
            }
        }
        return (engine, voiceProcessingEnabled)
    }

    /// Opens the current default input. Enables Voice Processing IO (with standard-engine
    /// fallback) and attaches an `AVAudioPlayerNode` before reading the post-enable tap format.
    /// Throws `.noMicrophone` when the hardware reports no usable format.
    init(
        tapAPI: MicrophoneTapAPI = .automatic,
        enableVoiceProcessing: Bool = true,
        makeRouteMonitor: @escaping @Sendable (@escaping @Sendable (AudioRouteChange) -> Void) -> (any AudioRouteMonitor)? = { onChange in
            HALAudioRouteMonitor(onChange: onChange)
        }
    ) throws {
        let configured = Self.configureEngine(enableVoiceProcessing: enableVoiceProcessing)
        let engine = configured.engine

        let playerNode = AVAudioPlayerNode()
        engine.attach(playerNode)
        engine.connect(playerNode, to: engine.mainMixerNode, format: VoiceFeedbackCue.makeCueFormat())

        // Always read the input format AFTER setVoiceProcessingEnabled(true) and graph wiring:
        // Voice Processing IO can change the tap sample rate and channel count.
        let format = engine.inputNode.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            engine.stop()
            engine.reset()
            throw VoiceFailure(
                stage: .audioCapture,
                code: .noMicrophone,
                userAction: .grantMicrophonePermission,
                redactedDetail: "Hardware input format unavailable or invalid"
            )
        }
        self.engine = engine
        self.playerNode = playerNode
        self.format = format
        self.isVoiceProcessingEnabled = configured.isVoiceProcessingEnabled
        self.tapAPI = tapAPI
        self.makeRouteMonitor = makeRouteMonitor
        self.stallBound = InputDeviceInspector.currentStallBound()
    }

    func start(into pool: AudioBufferPool, onDeviceChange: @escaping @Sendable () -> Void) throws {
        let frames = AVAudioFrameCount((format.sampleRate * Self.tapRequestSeconds).rounded(.up))
        try MicrophoneTap.install(on: engine.inputNode, frames: frames, format: format, api: tapAPI, into: pool)
        // Registered before start: an input or output route switch during start-up must not go unseen.
        let monitor = EngineConfigurationMonitor(engine: engine, onChange: onDeviceChange)
        let routeMonitor = makeRouteMonitor { change in
            DevTypeLog.voice.info(
                "[Voice] Core Audio HAL default \(change.rawValue, privacy: .public) device changed"
            )
            onDeviceChange()
        }
        lock.withLock {
            tapInstalled = true
            self.monitor = monitor
            self.routeMonitor = routeMonitor
        }
        do {
            engine.prepare()
            try engine.start()
        } catch {
            stop()
            throw error
        }
    }

    func playCue(_ cue: VoiceFeedbackCue) {
        guard let buffer = cue.makePCMBuffer() else { return }
        let canPlay = lock.withLock { !stopped && engine.isRunning }
        guard canPlay else { return }

        cueCondition.lock()
        pendingCueCount += 1
        cueCondition.unlock()

        if !playerNode.isPlaying {
            playerNode.play()
        }
        playerNode.scheduleBuffer(
            buffer,
            at: nil,
            options: [],
            completionCallbackType: .dataPlayedBack
        ) { [weak self] _ in
            guard let self else { return }
            self.cueCondition.lock()
            if self.pendingCueCount > 0 {
                self.pendingCueCount -= 1
            }
            self.cueCondition.broadcast()
            self.cueCondition.unlock()
        }
    }

    func drainPendingCues(timeout: TimeInterval) {
        if timeout > 0 {
            let deadline = Date().addingTimeInterval(timeout)
            cueCondition.lock()
            while pendingCueCount > 0 {
                let isRunning = lock.withLock { !stopped && engine.isRunning }
                if !isRunning {
                    pendingCueCount = 0
                    break
                }
                if !cueCondition.wait(until: deadline) {
                    break
                }
            }
            cueCondition.unlock()
        }
        stopPlayerNodeAndFlushCues()
    }

    func stop() {
        let teardown: (EngineConfigurationMonitor?, (any AudioRouteMonitor)?, Bool)? = lock.withLock {
            guard !stopped else { return nil }
            stopped = true
            defer {
                monitor = nil
                routeMonitor = nil
            }
            return (monitor, routeMonitor, tapInstalled)
        }
        guard let teardown else { return }
        teardown.0?.invalidate()
        teardown.1?.invalidate()
        stopPlayerNodeAndFlushCues()
        if teardown.2 {
            engine.inputNode.removeTap(onBus: 0)
        }
        engine.stop()
        engine.reset()
    }

    private func stopPlayerNodeAndFlushCues() {
        playerNode.stop()
        cueCondition.lock()
        pendingCueCount = 0
        cueCondition.broadcast()
        cueCondition.unlock()
    }
}

/// The only place a microphone tap is installed. Both closures copy synchronously into the pool
/// and capture nothing but the pool: the engine reuses its buffer after the callback returns,
/// and the realtime thread must not hop actors or tasks.
enum MicrophoneTap {
    static func install(
        on node: AVAudioNode,
        frames: AVAudioFrameCount,
        format: AVAudioFormat,
        api: MicrophoneTapAPI,
        into pool: AudioBufferPool
    ) throws {
        // The throwing tap exists from the macOS 27 SDK, which ships with Swift 6.4; the release
        // job's older SDK must still compile the legacy path alone.
        #if compiler(>=6.4)
        if api == .automatic, #available(macOS 27.0, *) {
            try node.installAudioTap(onBus: 0, bufferSize: frames, format: format) { buffer, time in
                _ = buffer.withUnsafeAudioBufferList { list in
                    pool.enqueue(
                        bufferList: list,
                        frameLength: AVAudioFrameCount(clamping: buffer.frameLength),
                        format: buffer.format,
                        sampleTime: Double(time.sampleTime),
                        hostTime: time.isHostTimeValid ? time.hostTime : 0
                    )
                }
            }
            return
        }
        #endif
        node.installTap(onBus: 0, bufferSize: frames, format: format) { buffer, time in
            _ = pool.enqueue(
                buffer: buffer,
                sampleTime: Double(time.sampleTime),
                hostTime: time.isHostTimeValid ? time.hostTime : 0
            )
        }
    }
}

/// AVAudioEngine stops itself when the input device or its format changes and posts
/// `AVAudioEngineConfigurationChange`; the tap then goes quiet without any error. Scoped to one
/// engine so another engine in the process cannot touch this capture.
final class EngineConfigurationMonitor: @unchecked Sendable {
    private let center: NotificationCenter
    private let lock = NSLock()
    private var token: NSObjectProtocol?

    init(
        engine: AVAudioEngine,
        onChange: @escaping @Sendable () -> Void,
        center: NotificationCenter = .default
    ) {
        self.center = center
        token = center.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: nil
        ) { note in
            // AVAudioEngine.h: the engine "stops itself" and then posts. A change it absorbed
            // while still running did not silence the tap. The engine is read from the
            // notification, never captured: the header warns that releasing the last reference
            // inside this handler can deadlock teardown.
            if let posted = note.object as? AVAudioEngine, posted.isRunning { return }
            onChange()
        }
    }

    func invalidate() {
        let removed: NSObjectProtocol? = lock.withLock {
            defer { token = nil }
            return token
        }
        if let removed { center.removeObserver(removed) }
    }

    deinit { invalidate() }
}
