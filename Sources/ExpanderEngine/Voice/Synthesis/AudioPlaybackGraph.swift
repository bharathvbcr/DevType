import Foundation
@preconcurrency import AVFAudio

// MARK: - PCM Format Converter

/// Converts synthesized `AVAudioPCMBuffer` frames to the active playback output format
/// using `AVAudioConverter`, recreating the converter automatically when formats change.
public final class PCMFormatConverter: @unchecked Sendable {
    private let lock = NSLock()
    private var converter: AVAudioConverter?
    private var cachedSourceFormat: AVAudioFormat?
    private var cachedTargetFormat: AVAudioFormat?

    public init() {}

    /// Converts `input` into an owned `AVAudioPCMBuffer` in `targetFormat`.
    /// If `input.format == targetFormat`, returns a deep copy of `input`.
    public func convert(
        _ input: AVAudioPCMBuffer,
        to targetFormat: AVAudioFormat
    ) throws -> AVAudioPCMBuffer {
        guard input.frameLength > 0 else {
            guard let empty = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: 1) else {
                throw SpeechSynthesisError.audioConversionFailed
            }
            empty.frameLength = 0
            return empty
        }

        if Self.formatsMatch(input.format, targetFormat) {
            guard let copied = PCMBufferUtilities.copy(input) else {
                throw SpeechSynthesisError.audioConversionFailed
            }
            return copied
        }

        let activeConverter: AVAudioConverter = try lock.withLock {
            if let existing = converter,
               let src = cachedSourceFormat,
               let dst = cachedTargetFormat,
               Self.formatsMatch(src, input.format),
               Self.formatsMatch(dst, targetFormat) {
                return existing
            }
            guard let built = AVAudioConverter(from: input.format, to: targetFormat) else {
                throw SpeechSynthesisError.audioConversionFailed
            }
            converter = built
            cachedSourceFormat = input.format
            cachedTargetFormat = targetFormat
            return built
        }

        let sampleRateRatio = targetFormat.sampleRate / max(1.0, input.format.sampleRate)
        let estimatedFrames = Int(ceil(Double(input.frameLength) * sampleRateRatio)) + 64
        let capacity = AVAudioFrameCount(max(1, estimatedFrames))

        guard let outputBuffer = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: capacity) else {
            throw SpeechSynthesisError.audioConversionFailed
        }

        var conversionError: NSError?
        var providedInput = false
        let status = activeConverter.convert(to: outputBuffer, error: &conversionError) { _, outStatus in
            if providedInput {
                outStatus.pointee = .noDataNow
                return nil
            }
            providedInput = true
            outStatus.pointee = .haveData
            return input
        }

        if conversionError != nil || status == .error {
            throw SpeechSynthesisError.audioConversionFailed
        }
        return outputBuffer
    }

    /// Resets converter internal resampler state (e.g. on cancellation or device switch).
    public func reset() {
        lock.withLock {
            converter?.reset()
            converter = nil
            cachedSourceFormat = nil
            cachedTargetFormat = nil
        }
    }

    private static func formatsMatch(_ lhs: AVAudioFormat, _ rhs: AVAudioFormat) -> Bool {
        lhs.sampleRate == rhs.sampleRate
            && lhs.channelCount == rhs.channelCount
            && lhs.commonFormat == rhs.commonFormat
            && lhs.isInterleaved == rhs.isInterleaved
    }
}

// MARK: - Playback Backend Seam

/// Abstraction over `AVAudioEngine` + `AVAudioPlayerNode` so `AudioPlaybackGraph`
/// configuration-change recovery, node teardown, and gain ramps can be tested cleanly
/// without requiring physical Core Audio hardware.
public protocol AudioPlaybackBackend: AnyObject, Sendable {
    var outputFormat: AVAudioFormat { get }
    var isRunning: Bool { get }
    var outputVolume: Float { get set }

    /// Installs the configuration-change observer for this backend.
    func setOnConfigurationChange(_ handler: (@Sendable () -> Void)?)

    /// Attaches and connects a fresh player node to the engine's mixer using the active
    /// output format, prepares, and starts the engine.
    func start() throws

    /// Schedules a converted PCM buffer for playback.
    func scheduleBuffer(
        _ buffer: AVAudioPCMBuffer,
        completionHandler: @escaping @Sendable () -> Void
    )

    /// Starts player node rendering if not already playing.
    func play()

    /// Stops and resets the player node immediately, flushing scheduled buffers.
    func stopAndResetPlayer()

    /// Disconnects and detaches the player node, stops and resets the engine, and removes
    /// configuration-change observers. Must leave zero leaked nodes.
    func teardown()
}

/// Production `AVAudioEngine` + `AVAudioPlayerNode` backend.
public final class AVAudioEnginePlaybackBackend: AudioPlaybackBackend, @unchecked Sendable {
    private let lock = NSLock()
    private let notificationCenter: NotificationCenter
    private var engine: AVAudioEngine
    private var playerNode: AVAudioPlayerNode?
    private var observerToken: NSObjectProtocol?
    private var onConfigurationChange: (@Sendable () -> Void)?
    private var desiredVolume: Float = 1.0

    public init(
        engine: AVAudioEngine = AVAudioEngine(),
        notificationCenter: NotificationCenter = .default
    ) {
        self.engine = engine
        self.notificationCenter = notificationCenter
    }

    deinit {
        teardown()
    }

    public var outputFormat: AVAudioFormat {
        lock.withLock {
            let hwFormat = engine.outputNode.outputFormat(forBus: 0)
            if hwFormat.sampleRate > 0 && hwFormat.channelCount > 0 {
                return hwFormat
            }
            let mixerFormat = engine.mainMixerNode.outputFormat(forBus: 0)
            if mixerFormat.sampleRate > 0 && mixerFormat.channelCount > 0 {
                return mixerFormat
            }
            return AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
        }
    }

    public var isRunning: Bool {
        lock.withLock { engine.isRunning }
    }

    public var outputVolume: Float {
        get {
            lock.withLock { engine.mainMixerNode.outputVolume }
        }
        set {
            let clamped = min(max(newValue, 0.0), 1.0)
            lock.withLock {
                desiredVolume = clamped
                engine.mainMixerNode.outputVolume = clamped
            }
        }
    }

    public func setOnConfigurationChange(_ handler: (@Sendable () -> Void)?) {
        let oldToken: NSObjectProtocol? = lock.withLock {
            onConfigurationChange = handler
            let prev = observerToken
            observerToken = nil
            return prev
        }
        if let oldToken {
            notificationCenter.removeObserver(oldToken)
        }
        guard let handler else { return }

        let targetEngine = lock.withLock { engine }
        // Never capture `engine` strongly in the observer block: AVAudioEngine.h warns
        // that releasing the last engine reference inside this notification can deadlock.
        let token = notificationCenter.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: targetEngine,
            queue: nil
        ) { _ in
            handler()
        }
        lock.withLock {
            observerToken = token
        }
    }

    public func start() throws {
        let (activeEngine, activeNode, format): (AVAudioEngine, AVAudioPlayerNode, AVAudioFormat) = lock.withLock {
            if let existing = playerNode {
                existing.stop()
                existing.reset()
                engine.disconnectNodeOutput(existing)
                engine.detach(existing)
                playerNode = nil
            }
            let node = AVAudioPlayerNode()
            engine.attach(node)
            let hwFormat = engine.outputNode.outputFormat(forBus: 0)
            let connectFormat: AVAudioFormat
            if hwFormat.sampleRate > 0 && hwFormat.channelCount > 0 {
                connectFormat = hwFormat
            } else {
                connectFormat = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
            }
            engine.connect(node, to: engine.mainMixerNode, format: connectFormat)
            engine.mainMixerNode.outputVolume = desiredVolume
            playerNode = node
            return (engine, node, connectFormat)
        }
        _ = activeNode
        _ = format
        activeEngine.prepare()
        try activeEngine.start()
    }

    public func scheduleBuffer(
        _ buffer: AVAudioPCMBuffer,
        completionHandler: @escaping @Sendable () -> Void
    ) {
        let node = lock.withLock { playerNode }
        guard let node else {
            completionHandler()
            return
        }
        node.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { _ in
            completionHandler()
        }
    }

    public func play() {
        let (running, node) = lock.withLock { (engine.isRunning, playerNode) }
        guard running, let node, !node.isPlaying else { return }
        node.play()
    }

    public func stopAndResetPlayer() {
        let node = lock.withLock { playerNode }
        node?.stop()
        node?.reset()
    }

    public func teardown() {
        let (removedToken, activeEngine, activeNode): (NSObjectProtocol?, AVAudioEngine, AVAudioPlayerNode?) = lock.withLock {
            let token = observerToken
            observerToken = nil
            onConfigurationChange = nil
            let node = playerNode
            playerNode = nil
            return (token, engine, node)
        }
        if let removedToken {
            notificationCenter.removeObserver(removedToken)
        }
        if let activeNode {
            activeNode.stop()
            activeNode.reset()
            activeEngine.disconnectNodeOutput(activeNode)
            activeEngine.detach(activeNode)
        }
        if activeEngine.isRunning {
            activeEngine.stop()
        }
        activeEngine.reset()
    }
}

// MARK: - AudioPlaybackGraph

/// Owns the `AVAudioEngine` playback graph, `AVAudioConverter`, bounded volatile PCM ring
/// queue, throttled RMS metering, click-free gain-ramp cancellation, and Core Audio
/// `AVAudioEngineConfigurationChange` recovery.
public final class AudioPlaybackGraph: @unchecked Sendable {
    /// Maximum number of buffers simultaneously scheduled on `AVAudioPlayerNode`.
    /// Remaining buffers stay in `BoundedPCMBufferQueue` for clean cancellation and recovery.
    public static let defaultMaxInFlightBuffers = 6
    /// Default fade-out gain ramp duration on cancel/interrupt to prevent audio clicks.
    public static let defaultFadeOutDuration: TimeInterval = 0.03
    /// Maximum consecutive device-change rebuilds before failing cleanly.
    public static let maximumConfigurationRebuilds = 3
    /// Bounded HAL settle delays matching `DurableVoiceCapture`'s Core Audio recovery model.
    static let engineStartRetryDelaysSeconds: [TimeInterval] = [0.05, 0.15]

    private let queue: BoundedPCMBufferQueue
    private let converter: PCMFormatConverter
    private let meter: RMSLevelMeter
    private let backendFactory: @Sendable () -> any AudioPlaybackBackend
    private let maxInFlightBuffers: Int
    private let fadeOutDuration: TimeInterval
    private let startRetryDelays: [TimeInterval]

    /// Serial queue protecting graph lifecycle, node connections, and configuration-change recovery.
    private let controlQueue = DispatchQueue(label: "com.devtype.voice.tts.playbackGraph", qos: .userInteractive)

    private var backend: (any AudioPlaybackBackend)?
    private var activeGeneration: SessionGeneration?
    private var synthesisCompletedForGeneration: SessionGeneration?
    private var inFlightEntries: [BoundedPCMBufferQueue.Entry] = []
    private var targetVolume: Float = 1.0
    private var configurationRebuildCount = 0
    private var isTornDown = false

    private var onAudioLevel: (@Sendable (Float) -> Void)?
    private var onPlaybackComplete: (@Sendable (SessionGeneration) -> Void)?
    private var onPlaybackError: (@Sendable (SessionGeneration, SpeechSynthesisError) -> Void)?

    public init(
        maximumQueuedBytes: Int = BoundedPCMBufferQueue.defaultMaximumBytes,
        throttleInterval: TimeInterval = RMSLevelMeter.defaultThrottleInterval,
        maxInFlightBuffers: Int = AudioPlaybackGraph.defaultMaxInFlightBuffers,
        fadeOutDuration: TimeInterval = AudioPlaybackGraph.defaultFadeOutDuration,
        startRetryDelays: [TimeInterval] = AudioPlaybackGraph.engineStartRetryDelaysSeconds,
        backendFactory: @escaping @Sendable () -> any AudioPlaybackBackend = { AVAudioEnginePlaybackBackend() }
    ) {
        self.queue = BoundedPCMBufferQueue(maximumBytes: maximumQueuedBytes)
        self.converter = PCMFormatConverter()
        self.meter = RMSLevelMeter(throttleInterval: throttleInterval)
        self.maxInFlightBuffers = max(1, maxInFlightBuffers)
        self.fadeOutDuration = max(0, fadeOutDuration)
        self.startRetryDelays = startRetryDelays
        self.backendFactory = backendFactory
    }

    deinit {
        teardown()
    }

    public func setOnAudioLevel(_ handler: (@Sendable (Float) -> Void)?) {
        controlQueue.sync { onAudioLevel = handler }
    }

    public func setOnPlaybackComplete(_ handler: (@Sendable (SessionGeneration) -> Void)?) {
        controlQueue.sync { onPlaybackComplete = handler }
    }

    public func setOnPlaybackError(_ handler: (@Sendable (SessionGeneration, SpeechSynthesisError) -> Void)?) {
        controlQueue.sync { onPlaybackError = handler }
    }

    /// Current bytes held in the bounded PCM queue (for diagnostics and testing).
    public var queuedBytes: Int {
        queue.currentBytes
    }

    /// Number of device-change rebuilds performed in the current session.
    public var rebuildCount: Int {
        controlQueue.sync { configurationRebuildCount }
    }

    /// Prepares and starts the playback graph for `generation` at `volume`.
    public func prepareSession(generation: SessionGeneration, volume: Float) throws {
        try controlQueue.sync {
            isTornDown = false
            activeGeneration = generation
            synthesisCompletedForGeneration = nil
            configurationRebuildCount = 0
            targetVolume = min(max(volume, 0.0), 1.0)
            inFlightEntries.removeAll()
            queue.clear()
            queue.reopen()
            converter.reset()
            meter.reset()

            try rebuildAndStartBackendLocked()
        }
    }

    /// Accepts a synthesized PCM buffer for `generation`. Applies bounded-memory backpressure
    /// if the queue is at capacity, then schedules playback on the active `AVAudioEngine`.
    ///
    /// Returns `false` if the buffer was dropped due to stale generation or queue closure.
    @discardableResult
    public func enqueueSynthesizedBuffer(
        _ buffer: AVAudioPCMBuffer,
        generation: SessionGeneration,
        backpressureTimeout: TimeInterval = 5.0
    ) -> Bool {
        guard buffer.frameLength > 0 else { return false }

        let isCurrent: Bool = controlQueue.sync {
            !isTornDown && activeGeneration == generation
        }
        guard isCurrent else { return false }

        // Block/backpressure off the control queue so dequeue & cancel can make progress.
        let enqueued = queue.enqueueWaiting(
            buffer,
            generation: generation,
            timeout: backpressureTimeout
        )
        guard enqueued else { return false }

        controlQueue.async { [weak self] in
            self?.drainQueueLocked()
        }
        return true
    }

    /// Marks synthesis as complete for `generation` (e.g. upon receiving macOS's zero-frame
    /// trailing buffer). Playback completion fires once all queued and in-flight buffers finish.
    public func markSynthesisComplete(generation: SessionGeneration) {
        controlQueue.async { [weak self] in
            guard let self, self.activeGeneration == generation else { return }
            self.synthesisCompletedForGeneration = generation
            self.drainQueueLocked()
            self.checkPlaybackCompletionLocked(for: generation)
        }
    }

    /// Stops playback with a short mixer gain ramp to avoid audible clicks, flushes queued
    /// buffers, and resets the player node.
    public func stop(fadeOut: Bool = true) {
        queue.close()
        controlQueue.sync {
            activeGeneration = nil
            synthesisCompletedForGeneration = nil
            inFlightEntries.removeAll()

            if let activeBackend = backend {
                if fadeOut && fadeOutDuration > 0 && activeBackend.isRunning {
                    rampVolumeToZeroLocked(on: activeBackend, duration: fadeOutDuration)
                }
                activeBackend.stopAndResetPlayer()
                activeBackend.outputVolume = targetVolume
            }

            queue.clear()
            converter.reset()
            meter.reset()
            let levelHandler = onAudioLevel
            if let levelHandler {
                levelHandler(0)
            }
        }
    }

    /// Stops playback and tears down the `AVAudioEngine` graph completely, releasing all
    /// audio nodes and hardware resources (used when dictation claims audio ownership).
    public func teardown() {
        queue.close()
        controlQueue.sync {
            isTornDown = true
            activeGeneration = nil
            synthesisCompletedForGeneration = nil
            inFlightEntries.removeAll()

            if let activeBackend = backend {
                if fadeOutDuration > 0 && activeBackend.isRunning {
                    rampVolumeToZeroLocked(on: activeBackend, duration: min(fadeOutDuration, 0.02))
                }
                activeBackend.teardown()
                backend = nil
            }

            queue.clear()
            converter.reset()
            meter.reset()
            let levelHandler = onAudioLevel
            if let levelHandler {
                levelHandler(0)
            }
        }
    }

    // MARK: - Internal Scheduling & Recovery (controlQueue-isolated)

    private func rebuildAndStartBackendLocked() throws {
        if let existing = backend {
            existing.teardown()
            backend = nil
        }

        var lastError: Error?
        for attempt in 0...startRetryDelays.count {
            if attempt > 0 {
                Thread.sleep(forTimeInterval: startRetryDelays[attempt - 1])
            }
            let candidate = backendFactory()
            candidate.outputVolume = targetVolume
            candidate.setOnConfigurationChange { [weak self] in
                self?.handleConfigurationChange()
            }
            do {
                try candidate.start()
                backend = candidate
                converter.reset()
                return
            } catch {
                candidate.teardown()
                lastError = error
            }
        }
        throw SpeechSynthesisError.playbackEngineFailed(
            lastError?.localizedDescription ?? "Failed to start AVAudioEngine playback graph"
        )
    }

    /// Invoked asynchronously when Core Audio posts `AVAudioEngineConfigurationChange`
    /// (e.g. user connects Bluetooth headphones or unplugs external speakers).
    func handleConfigurationChange() {
        controlQueue.async { [weak self] in
            self?.recoverFromConfigurationChangeLocked()
        }
    }

    private func recoverFromConfigurationChangeLocked() {
        guard !isTornDown, let generation = activeGeneration else { return }

        guard configurationRebuildCount < Self.maximumConfigurationRebuilds else {
            let errorHandler = onPlaybackError
            backend?.teardown()
            backend = nil
            activeGeneration = nil
            inFlightEntries.removeAll()
            queue.clear()
            onAudioLevel?(0)
            errorHandler?(
                generation,
                .playbackEngineFailed("Exceeded maximum audio output configuration rebuilds")
            )
            return
        }

        configurationRebuildCount += 1

        // Re-queue any unfinished in-flight buffers at the front of the queue so they are
        // re-converted to the new hardware format and played seamlessly after recovery.
        let pending = inFlightEntries.filter { $0.generation == generation }
        inFlightEntries.removeAll()
        for entry in pending.reversed() {
            _ = queue.pushFront(entry)
        }

        do {
            try rebuildAndStartBackendLocked()
            drainQueueLocked()
        } catch {
            let errorHandler = onPlaybackError
            backend?.teardown()
            backend = nil
            activeGeneration = nil
            queue.clear()
            onAudioLevel?(0)
            let synthError = (error as? SpeechSynthesisError)
                ?? .playbackEngineFailed(error.localizedDescription)
            errorHandler?(generation, synthError)
        }
    }

    private func drainQueueLocked() {
        guard !isTornDown,
              let generation = activeGeneration,
              let activeBackend = backend else {
            return
        }

        let outputFormat = activeBackend.outputFormat

        while inFlightEntries.count < maxInFlightBuffers {
            guard let entry = queue.dequeue() else { break }
            // Strict SessionGeneration fencing: drop stale buffers before scheduling.
            guard entry.generation == generation else { continue }

            let converted: AVAudioPCMBuffer
            do {
                converted = try converter.convert(entry.buffer, to: outputFormat)
            } catch {
                let errorHandler = onPlaybackError
                activeBackend.stopAndResetPlayer()
                activeGeneration = nil
                inFlightEntries.removeAll()
                queue.clear()
                onAudioLevel?(0)
                errorHandler?(generation, .audioConversionFailed)
                return
            }

            guard converted.frameLength > 0 else { continue }

            // Compute and emit throttled RMS level on the audio playback path.
            if let level = meter.sampleIfDue(from: converted) {
                onAudioLevel?(level)
            }

            inFlightEntries.append(entry)
            let capturedGeneration = generation
            activeBackend.scheduleBuffer(converted) { [weak self] in
                self?.controlQueue.async {
                    self?.handleBufferPlayedLocked(generation: capturedGeneration)
                }
            }
            activeBackend.play()
        }
    }

    private func handleBufferPlayedLocked(generation: SessionGeneration) {
        guard activeGeneration == generation else { return }
        if !inFlightEntries.isEmpty {
            inFlightEntries.removeFirst()
        }
        drainQueueLocked()
        checkPlaybackCompletionLocked(for: generation)
    }

    private func checkPlaybackCompletionLocked(for generation: SessionGeneration) {
        guard activeGeneration == generation,
              synthesisCompletedForGeneration == generation,
              inFlightEntries.isEmpty,
              queue.count == 0 else {
            return
        }
        activeGeneration = nil
        synthesisCompletedForGeneration = nil
        onAudioLevel?(0)
        onPlaybackComplete?(generation)
    }

    private func rampVolumeToZeroLocked(on activeBackend: any AudioPlaybackBackend, duration: TimeInterval) {
        let initialVolume = activeBackend.outputVolume
        guard initialVolume > 0.001 else {
            activeBackend.outputVolume = 0
            return
        }
        let steps = 6
        let stepInterval = duration / Double(steps)
        for step in 1...steps {
            let fraction = Float(steps - step) / Float(steps)
            activeBackend.outputVolume = initialVolume * fraction
            if step < steps && stepInterval > 0 {
                Thread.sleep(forTimeInterval: stepInterval)
            }
        }
        activeBackend.outputVolume = 0
    }
}
