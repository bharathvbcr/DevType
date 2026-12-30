import AVFAudio
import Foundation

/// Playback seam for buffered and chunk-streamed neural speech synthesis. Allows tests to verify
/// playback, queued multi-buffer sessions, pause/resume, volume control, cancellation, and audio
/// handoff without opening macOS audio hardware.
public protocol SynthesisPlaybackEngine: Sendable {
    func play(_ audio: SynthesizedAudio) async throws
    func play(
        _ audio: SynthesizedAudio,
        volume: Float,
        onCompletion: (@Sendable (Error?) -> Void)?
    ) async throws
    func beginQueuedSession(volume: Float) throws
    func enqueueChunk(
        _ audio: SynthesizedAudio,
        volume: Float,
        onPlaybackStarted: (@Sendable () -> Void)?
    ) async throws
    func finishQueuedSession() async throws
    @discardableResult
    func pause() -> Bool
    @discardableResult
    func resume() -> Bool
    func setVolume(_ volume: Float)
    func stop() async
    func stopImmediately()
}

public extension SynthesisPlaybackEngine {
    func play(
        _ audio: SynthesizedAudio,
        volume: Float,
        onCompletion: (@Sendable (Error?) -> Void)?
    ) async throws {
        _ = volume
        do {
            try await play(audio)
            onCompletion?(nil)
        } catch {
            onCompletion?(error)
            throw error
        }
    }

    func play(_ audio: SynthesizedAudio, volume: Float) async throws {
        try await play(audio, volume: volume, onCompletion: nil)
    }

    func beginQueuedSession(volume: Float) throws {
        _ = volume
    }

    func enqueueChunk(
        _ audio: SynthesizedAudio,
        volume: Float,
        onPlaybackStarted: (@Sendable () -> Void)?
    ) async throws {
        onPlaybackStarted?()
        try await play(audio, volume: volume, onCompletion: nil)
    }

    func finishQueuedSession() async throws {}

    @discardableResult
    func pause() -> Bool {
        false
    }

    @discardableResult
    func resume() -> Bool {
        false
    }

    func setVolume(_ volume: Float) {}

    func stopImmediately() {
        Task {
            await stop()
        }
    }
}

/// Decodes bounded in-memory WAV or PCM audio directly into `AVAudioPCMBuffer` and plays it via
/// a single `AVAudioEngine` + `AVAudioPlayerNode` per utterance session. Zero disk persistence.
public final class AVAudioSynthesisPlayer: SynthesisPlaybackEngine, @unchecked Sendable {
    private enum PlaybackState {
        case idle
        case preparing
        case playing
        case paused
    }

    /// Maximum buffers scheduled simultaneously on `AVAudioPlayerNode` (1 playing + 1 queued ahead).
    public static let defaultMaxQueuedBuffers = 2

    private let lock = NSLock()
    private let maxQueuedBuffers: Int
    private var nextSessionID: UInt64 = 0
    private var activeSessionID: UInt64?
    private var activeEngine: AVAudioEngine?
    private var activeNode: AVAudioPlayerNode?
    private var activeFormat: AVAudioFormat?
    private var sessionVolume: Float = 1.0
    private var playbackState: PlaybackState = .idle
    private var pendingBufferCount = 0
    private var isFinishingSession = false
    private var queuedStartCallbacks: [(@Sendable () -> Void)?] = []
    private var resumeWaiters: [CheckedContinuation<Void, Error>] = []
    private var capacityWaiters: [CheckedContinuation<Void, Error>] = []
    private var drainWaiters: [CheckedContinuation<Void, Error>] = []
    private var finishContinuation: CheckedContinuation<Void, Error>?

    public init(maxQueuedBuffers: Int = AVAudioSynthesisPlayer.defaultMaxQueuedBuffers) {
        self.maxQueuedBuffers = max(1, maxQueuedBuffers)
    }

    /// Converts validated in-memory `SynthesizedAudio` bytes into an `AVAudioPCMBuffer` without
    /// writing temporary files to disk.
    public static func makePCMBuffer(from audio: SynthesizedAudio) throws -> AVAudioPCMBuffer {
        guard audio.frameCount > 0,
              audio.channelCount > 0,
              audio.pcmDataRange.lowerBound >= 0,
              audio.pcmDataRange.upperBound <= audio.data.count else {
            throw VoiceFailure(
                stage: .synthesis,
                code: .audioEncodingFailed,
                providerID: audio.providerID,
                retryClass: .none,
                artifactState: .absent,
                redactedDetail: "Invalid PCM range for synthesis playback"
            )
        }

        let commonFormat: AVAudioCommonFormat
        if audio.isFloatPCM && audio.bitsPerSample == 32 {
            commonFormat = .pcmFormatFloat32
        } else if !audio.isFloatPCM && audio.bitsPerSample == 16 {
            commonFormat = .pcmFormatInt16
        } else if !audio.isFloatPCM && audio.bitsPerSample == 32 {
            commonFormat = .pcmFormatInt32
        } else {
            throw VoiceFailure(
                stage: .synthesis,
                code: .audioEncodingFailed,
                providerID: audio.providerID,
                retryClass: .none,
                artifactState: .absent,
                redactedDetail: "Unsupported PCM bit depth for playback"
            )
        }

        let bytesPerSample = audio.bitsPerSample / 8
        let (sampleCount, sampleCountOverflow) = audio.frameCount.multipliedReportingOverflow(by: audio.channelCount)
        let (requiredBytes, byteCountOverflow) = sampleCount.multipliedReportingOverflow(by: bytesPerSample)
        guard !sampleCountOverflow, !byteCountOverflow, audio.pcmDataRange.count >= requiredBytes else {
            throw VoiceFailure(
                stage: .synthesis,
                code: .audioEncodingFailed,
                providerID: audio.providerID,
                retryClass: .none,
                artifactState: .absent,
                redactedDetail: "Truncated PCM payload for synthesis playback"
            )
        }

        guard let format = AVAudioFormat(
            commonFormat: commonFormat,
            sampleRate: audio.sampleRate,
            channels: AVAudioChannelCount(audio.channelCount),
            interleaved: false
        ), let buffer = AVAudioPCMBuffer(
            pcmFormat: format,
            frameCapacity: AVAudioFrameCount(audio.frameCount)
        ) else {
            throw VoiceFailure(
                stage: .synthesis,
                code: .audioEncodingFailed,
                providerID: audio.providerID,
                retryClass: .none,
                artifactState: .absent,
                redactedDetail: "Could not allocate AVAudioPCMBuffer"
            )
        }

        buffer.frameLength = AVAudioFrameCount(audio.frameCount)
        let channels = audio.channelCount
        let frameCount = audio.frameCount
        let start = audio.pcmDataRange.lowerBound

        audio.data.withUnsafeBytes { rawBuffer in
            guard rawBuffer.count >= start + requiredBytes else { return }

            switch commonFormat {
            case .pcmFormatFloat32:
                guard let channelData = buffer.floatChannelData else { return }
                let stride = MemoryLayout<UInt32>.size
                for frame in 0..<frameCount {
                    for ch in 0..<channels {
                        let byteOffset = start + (frame * channels + ch) * stride
                        let rawBits = UInt32(
                            littleEndian: rawBuffer.loadUnaligned(fromByteOffset: byteOffset, as: UInt32.self)
                        )
                        channelData[ch][frame] = Float(bitPattern: rawBits)
                    }
                }
            case .pcmFormatInt16:
                guard let channelData = buffer.int16ChannelData else { return }
                let stride = MemoryLayout<Int16>.size
                for frame in 0..<frameCount {
                    for ch in 0..<channels {
                        let byteOffset = start + (frame * channels + ch) * stride
                        let rawSample = rawBuffer.loadUnaligned(fromByteOffset: byteOffset, as: Int16.self)
                        channelData[ch][frame] = Int16(littleEndian: rawSample)
                    }
                }
            case .pcmFormatInt32:
                guard let channelData = buffer.int32ChannelData else { return }
                let stride = MemoryLayout<Int32>.size
                for frame in 0..<frameCount {
                    for ch in 0..<channels {
                        let byteOffset = start + (frame * channels + ch) * stride
                        let rawSample = rawBuffer.loadUnaligned(fromByteOffset: byteOffset, as: Int32.self)
                        channelData[ch][frame] = Int32(littleEndian: rawSample)
                    }
                }
            default:
                break
            }
        }

        return buffer
    }

    /// Converts an `AVAudioPCMBuffer` into `targetFormat` in memory without touching disk.
    /// Returns the input buffer directly when formats already match.
    public static func convertPCMBuffer(
        _ buffer: AVAudioPCMBuffer,
        to targetFormat: AVAudioFormat
    ) throws -> AVAudioPCMBuffer {
        if formatsMatch(buffer.format, targetFormat) {
            return buffer
        }
        guard let converter = AVAudioConverter(from: buffer.format, to: targetFormat) else {
            throw VoiceFailure(
                stage: .synthesis,
                code: .audioEncodingFailed,
                retryClass: .none,
                artifactState: .absent,
                redactedDetail: "Could not create AVAudioConverter for chunk format conversion"
            )
        }
        let sampleRateRatio = targetFormat.sampleRate / max(1.0, buffer.format.sampleRate)
        let estimatedFrames = AVAudioFrameCount(ceil(Double(buffer.frameLength) * sampleRateRatio)) + 16
        guard let outputBuffer = AVAudioPCMBuffer(
            pcmFormat: targetFormat,
            frameCapacity: max(1, estimatedFrames)
        ) else {
            throw VoiceFailure(
                stage: .synthesis,
                code: .audioEncodingFailed,
                retryClass: .none,
                artifactState: .absent,
                redactedDetail: "Could not allocate converted AVAudioPCMBuffer"
            )
        }

        var didProvideInput = false
        var conversionError: NSError?
        let status = converter.convert(to: outputBuffer, error: &conversionError) { _, outStatus in
            if didProvideInput {
                outStatus.pointee = .endOfStream
                return nil
            }
            didProvideInput = true
            outStatus.pointee = .haveData
            return buffer
        }

        guard status != .error, conversionError == nil, outputBuffer.frameLength > 0 else {
            throw VoiceFailure(
                stage: .synthesis,
                code: .audioEncodingFailed,
                retryClass: .none,
                artifactState: .absent,
                redactedDetail: "Failed to convert PCM chunk to active playback format"
            )
        }
        return outputBuffer
    }

    public func play(_ audio: SynthesizedAudio) async throws {
        try await play(audio, volume: 1.0, onCompletion: nil)
    }

    public func play(
        _ audio: SynthesizedAudio,
        volume: Float,
        onCompletion: (@Sendable (Error?) -> Void)?
    ) async throws {
        do {
            try beginQueuedSession(volume: volume)
            try await enqueueChunk(audio, volume: volume, onPlaybackStarted: nil)
            try await finishQueuedSession()
            onCompletion?(nil)
        } catch {
            onCompletion?(error)
            throw error
        }
    }

    public func beginQueuedSession(volume: Float) throws {
        stopImmediately()
        try Task.checkCancellation()

        lock.lock()
        nextSessionID &+= 1
        activeSessionID = nextSessionID
        sessionVolume = Self.clampedVolume(volume)
        playbackState = .preparing
        pendingBufferCount = 0
        isFinishingSession = false
        queuedStartCallbacks.removeAll()
        lock.unlock()
    }

    public func enqueueChunk(
        _ audio: SynthesizedAudio,
        volume: Float,
        onPlaybackStarted: (@Sendable () -> Void)?
    ) async throws {
        try Task.checkCancellation()
        let decodedBuffer = try Self.makePCMBuffer(from: audio)
        _ = volume

        while true {
            try Task.checkCancellation()

            let sessionID: UInt64? = {
                lock.lock()
                defer { lock.unlock() }
                return activeSessionID
            }()
            guard let sessionID else {
                throw CancellationError()
            }

            try await waitWhilePaused(sessionID: sessionID)
            try await waitForQueueCapacity(sessionID: sessionID)
            try Task.checkCancellation()

            let snapshot: (
                active: Bool,
                paused: Bool,
                engine: AVAudioEngine?,
                node: AVAudioPlayerNode?,
                format: AVAudioFormat?,
                volume: Float
            ) = {
                lock.lock()
                defer { lock.unlock() }
                guard activeSessionID == sessionID else {
                    return (false, false, nil, nil, nil, 1.0)
                }
                return (
                    true,
                    playbackState == .paused,
                    activeEngine,
                    activeNode,
                    activeFormat,
                    sessionVolume
                )
            }()

            guard snapshot.active else {
                throw CancellationError()
            }
            if snapshot.paused {
                continue
            }

            if snapshot.engine == nil {
                let engine = AVAudioEngine()
                let playerNode = AVAudioPlayerNode()
                playerNode.volume = snapshot.volume
                engine.attach(playerNode)
                engine.connect(playerNode, to: engine.mainMixerNode, format: decodedBuffer.format)

                do {
                    try engine.start()
                } catch {
                    engine.stop()
                    teardownSession(expectedID: sessionID, error: nil)
                    throw VoiceFailure(
                        stage: .synthesis,
                        code: .audioEncodingFailed,
                        providerID: audio.providerID,
                        retryClass: .afterUserAction,
                        artifactState: .absent,
                        redactedDetail: "AVAudioEngine failed to start for synthesis playback"
                    )
                }

                let activated: Bool = {
                    lock.lock()
                    defer { lock.unlock() }
                    guard activeSessionID == sessionID, !Task.isCancelled else {
                        return false
                    }
                    activeEngine = engine
                    activeNode = playerNode
                    activeFormat = decodedBuffer.format
                    playbackState = .playing
                    pendingBufferCount = 1
                    return true
                }()

                guard activated else {
                    playerNode.stop()
                    engine.stop()
                    throw CancellationError()
                }

                playerNode.scheduleBuffer(
                    decodedBuffer,
                    at: nil,
                    options: [],
                    completionCallbackType: .dataPlayedBack
                ) { [weak self] _ in
                    self?.handleBufferCompleted(for: sessionID)
                }
                playerNode.play()
                onPlaybackStarted?()
                return
            }

            guard let engine = snapshot.engine,
                  let node = snapshot.node,
                  let currentFormat = snapshot.format else {
                throw CancellationError()
            }

            let bufferToSchedule: AVAudioPCMBuffer
            if Self.formatsMatch(decodedBuffer.format, currentFormat) {
                bufferToSchedule = decodedBuffer
            } else if let converted = try? Self.convertPCMBuffer(decodedBuffer, to: currentFormat) {
                bufferToSchedule = converted
            } else {
                try await waitForDrain(sessionID: sessionID)
                try await waitWhilePaused(sessionID: sessionID)
                try Task.checkCancellation()

                let stillActive: Bool = {
                    lock.lock()
                    defer { lock.unlock() }
                    return activeSessionID == sessionID && activeEngine === engine && activeNode === node
                }()
                guard stillActive else {
                    throw CancellationError()
                }

                node.stop()
                engine.disconnectNodeOutput(node)
                engine.connect(node, to: engine.mainMixerNode, format: decodedBuffer.format)
                if !engine.isRunning {
                    do {
                        try engine.start()
                    } catch {
                        teardownSession(expectedID: sessionID, error: nil)
                        throw VoiceFailure(
                            stage: .synthesis,
                            code: .audioEncodingFailed,
                            providerID: audio.providerID,
                            retryClass: .afterUserAction,
                            artifactState: .absent,
                            redactedDetail: "AVAudioEngine failed to restart after chunk format change"
                        )
                    }
                }
                lock.lock()
                if activeSessionID == sessionID {
                    activeFormat = decodedBuffer.format
                }
                lock.unlock()
                bufferToSchedule = decodedBuffer
            }

            enum ScheduleDecision {
                case cancelled
                case retryPaused
                case schedule(startImmediately: Bool)
            }

            let decision: ScheduleDecision = {
                lock.lock()
                defer { lock.unlock() }
                guard activeSessionID == sessionID, !Task.isCancelled else {
                    return .cancelled
                }
                if playbackState == .paused {
                    return .retryPaused
                }
                let startImmediately = (pendingBufferCount == 0)
                pendingBufferCount += 1
                if !startImmediately {
                    queuedStartCallbacks.append(onPlaybackStarted)
                }
                return .schedule(startImmediately: startImmediately)
            }()

            switch decision {
            case .cancelled:
                throw CancellationError()
            case .retryPaused:
                continue
            case .schedule(let startImmediately):
                node.scheduleBuffer(
                    bufferToSchedule,
                    at: nil,
                    options: [],
                    completionCallbackType: .dataPlayedBack
                ) { [weak self] _ in
                    self?.handleBufferCompleted(for: sessionID)
                }
                if startImmediately {
                    if !node.isPlaying && engine.isRunning {
                        node.play()
                    }
                    onPlaybackStarted?()
                }
                return
            }
        }
    }

    public func finishQueuedSession() async throws {
        try Task.checkCancellation()

        let immediateState: (sessionID: UInt64?, engine: AVAudioEngine?, node: AVAudioPlayerNode?, drained: Bool) = {
            lock.lock()
            defer { lock.unlock() }
            guard let sessionID = activeSessionID else {
                return (nil, nil, nil, true)
            }
            if pendingBufferCount == 0 {
                let engine = activeEngine
                let node = activeNode
                clearSessionStateLocked()
                return (sessionID, engine, node, true)
            }
            return (sessionID, nil, nil, false)
        }()

        if immediateState.drained {
            immediateState.node?.stop()
            immediateState.engine?.stop()
            return
        }

        guard let sessionID = immediateState.sessionID else { return }

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let finishedSnapshot: (engine: AVAudioEngine?, node: AVAudioPlayerNode?, outcome: Result<Void, Error>?) = {
                    lock.lock()
                    defer { lock.unlock() }
                    if Task.isCancelled || activeSessionID != sessionID {
                        return (nil, nil, .failure(CancellationError()))
                    }
                    if pendingBufferCount == 0 {
                        let engine = activeEngine
                        let node = activeNode
                        clearSessionStateLocked()
                        return (engine, node, .success(()))
                    }
                    isFinishingSession = true
                    finishContinuation = continuation
                    return (nil, nil, nil)
                }()

                if let outcome = finishedSnapshot.outcome {
                    finishedSnapshot.node?.stop()
                    finishedSnapshot.engine?.stop()
                    continuation.resume(with: outcome)
                }
            }
        } onCancel: {
            self.teardownSession(expectedID: sessionID, error: CancellationError())
        }
    }

    @discardableResult
    public func pause() -> Bool {
        let node: AVAudioPlayerNode? = {
            lock.lock()
            defer { lock.unlock() }
            guard playbackState == .playing, let currentNode = activeNode else {
                return nil
            }
            playbackState = .paused
            return currentNode
        }()
        guard let node else { return false }
        node.pause()
        return true
    }

    @discardableResult
    public func resume() -> Bool {
        let snapshot: (AVAudioEngine, AVAudioPlayerNode, [CheckedContinuation<Void, Error>])? = {
            lock.lock()
            defer { lock.unlock() }
            guard playbackState == .paused,
                  let currentEngine = activeEngine,
                  let currentNode = activeNode else {
                return nil
            }
            playbackState = .playing
            let waiters = resumeWaiters
            resumeWaiters.removeAll()
            return (currentEngine, currentNode, waiters)
        }()
        guard let (engine, node, waiters) = snapshot else { return false }
        if !engine.isRunning {
            do {
                try engine.start()
            } catch {
                lock.lock()
                if activeNode === node {
                    playbackState = .paused
                }
                lock.unlock()
                for waiter in waiters {
                    waiter.resume(throwing: CancellationError())
                }
                return false
            }
        }
        node.play()
        for waiter in waiters {
            waiter.resume()
        }
        return true
    }

    public func setVolume(_ volume: Float) {
        let clamped = Self.clampedVolume(volume)
        lock.lock()
        sessionVolume = clamped
        let node = activeNode
        lock.unlock()
        node?.volume = clamped
    }

    public func stop() async {
        stopImmediately()
    }

    public func stopImmediately() {
        teardownSession(expectedID: nil, error: CancellationError())
    }

    // MARK: - Private Session Coordination

    private func waitWhilePaused(sessionID: UInt64) async throws {
        let needsWait: Bool = {
            lock.lock()
            defer { lock.unlock() }
            return activeSessionID == sessionID && playbackState == .paused
        }()
        guard needsWait else { return }

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let immediateOutcome: Result<Void, Error>? = {
                    lock.lock()
                    defer { lock.unlock() }
                    if Task.isCancelled || activeSessionID != sessionID {
                        return .failure(CancellationError())
                    }
                    if playbackState != .paused {
                        return .success(())
                    }
                    resumeWaiters.append(continuation)
                    return nil
                }()
                if let immediateOutcome {
                    continuation.resume(with: immediateOutcome)
                }
            }
        } onCancel: {
            self.teardownSession(expectedID: sessionID, error: CancellationError())
        }
    }

    private func waitForQueueCapacity(sessionID: UInt64) async throws {
        let needsWait: Bool = {
            lock.lock()
            defer { lock.unlock() }
            return activeSessionID == sessionID && pendingBufferCount >= maxQueuedBuffers
        }()
        guard needsWait else { return }

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let immediateOutcome: Result<Void, Error>? = {
                    lock.lock()
                    defer { lock.unlock() }
                    if Task.isCancelled || activeSessionID != sessionID {
                        return .failure(CancellationError())
                    }
                    if pendingBufferCount < maxQueuedBuffers {
                        return .success(())
                    }
                    capacityWaiters.append(continuation)
                    return nil
                }()
                if let immediateOutcome {
                    continuation.resume(with: immediateOutcome)
                }
            }
        } onCancel: {
            self.teardownSession(expectedID: sessionID, error: CancellationError())
        }
    }

    private func waitForDrain(sessionID: UInt64) async throws {
        let needsWait: Bool = {
            lock.lock()
            defer { lock.unlock() }
            return activeSessionID == sessionID && pendingBufferCount > 0
        }()
        guard needsWait else { return }

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let immediateOutcome: Result<Void, Error>? = {
                    lock.lock()
                    defer { lock.unlock() }
                    if Task.isCancelled || activeSessionID != sessionID {
                        return .failure(CancellationError())
                    }
                    if pendingBufferCount == 0 {
                        return .success(())
                    }
                    drainWaiters.append(continuation)
                    return nil
                }()
                if let immediateOutcome {
                    continuation.resume(with: immediateOutcome)
                }
            }
        } onCancel: {
            self.teardownSession(expectedID: sessionID, error: CancellationError())
        }
    }

    private func handleBufferCompleted(for expectedSessionID: UInt64) {
        let snapshot: (
            nextStart: (@Sendable () -> Void)?,
            capacity: [CheckedContinuation<Void, Error>],
            drain: [CheckedContinuation<Void, Error>],
            finishEngine: AVAudioEngine?,
            finishNode: AVAudioPlayerNode?,
            finishContinuation: CheckedContinuation<Void, Error>?
        ) = {
            lock.lock()
            defer { lock.unlock() }
            guard activeSessionID == expectedSessionID else {
                return (nil, [], [], nil, nil, nil)
            }
            pendingBufferCount = max(0, pendingBufferCount - 1)
            let nextStart = queuedStartCallbacks.isEmpty ? nil : queuedStartCallbacks.removeFirst()

            var wokenCapacity: [CheckedContinuation<Void, Error>] = []
            if pendingBufferCount < maxQueuedBuffers && !capacityWaiters.isEmpty {
                wokenCapacity = capacityWaiters
                capacityWaiters.removeAll()
            }

            var wokenDrain: [CheckedContinuation<Void, Error>] = []
            if pendingBufferCount == 0 && !drainWaiters.isEmpty {
                wokenDrain = drainWaiters
                drainWaiters.removeAll()
            }

            if pendingBufferCount == 0 && isFinishingSession {
                let engine = activeEngine
                let node = activeNode
                let continuation = finishContinuation
                clearSessionStateLocked()
                return (nextStart, wokenCapacity, wokenDrain, engine, node, continuation)
            }

            return (nextStart, wokenCapacity, wokenDrain, nil, nil, nil)
        }()

        for waiter in snapshot.capacity {
            waiter.resume()
        }
        for waiter in snapshot.drain {
            waiter.resume()
        }
        snapshot.nextStart?()

        if let finishContinuation = snapshot.finishContinuation {
            snapshot.finishNode?.stop()
            snapshot.finishEngine?.stop()
            finishContinuation.resume()
        } else if snapshot.finishEngine != nil || snapshot.finishNode != nil {
            snapshot.finishNode?.stop()
            snapshot.finishEngine?.stop()
        }
    }

    private func teardownSession(expectedID: UInt64?, error: Error?) {
        let snapshot: (
            engine: AVAudioEngine?,
            node: AVAudioPlayerNode?,
            resume: [CheckedContinuation<Void, Error>],
            capacity: [CheckedContinuation<Void, Error>],
            drain: [CheckedContinuation<Void, Error>],
            finish: CheckedContinuation<Void, Error>?
        ) = {
            lock.lock()
            defer { lock.unlock() }
            if let expectedID, activeSessionID != expectedID {
                return (nil, nil, [], [], [], nil)
            }
            let engine = activeEngine
            let node = activeNode
            let wokenResume = resumeWaiters
            let wokenCapacity = capacityWaiters
            let wokenDrain = drainWaiters
            let finish = finishContinuation
            clearSessionStateLocked()
            return (engine, node, wokenResume, wokenCapacity, wokenDrain, finish)
        }()

        snapshot.node?.stop()
        snapshot.engine?.stop()

        let terminationError = error ?? CancellationError()
        for waiter in snapshot.resume {
            waiter.resume(throwing: terminationError)
        }
        for waiter in snapshot.capacity {
            waiter.resume(throwing: terminationError)
        }
        for waiter in snapshot.drain {
            waiter.resume(throwing: terminationError)
        }
        if let finish = snapshot.finish {
            if let error {
                finish.resume(throwing: error)
            } else {
                finish.resume()
            }
        }
    }

    private func clearSessionStateLocked() {
        activeSessionID = nil
        activeEngine = nil
        activeNode = nil
        activeFormat = nil
        playbackState = .idle
        pendingBufferCount = 0
        isFinishingSession = false
        queuedStartCallbacks.removeAll()
        resumeWaiters.removeAll()
        capacityWaiters.removeAll()
        drainWaiters.removeAll()
        finishContinuation = nil
    }

    private static func formatsMatch(_ lhs: AVAudioFormat, _ rhs: AVAudioFormat) -> Bool {
        lhs.sampleRate == rhs.sampleRate
            && lhs.channelCount == rhs.channelCount
            && lhs.commonFormat == rhs.commonFormat
            && lhs.isInterleaved == rhs.isInterleaved
    }

    private static func clampedVolume(_ value: Float) -> Float {
        guard value.isFinite else { return 1.0 }
        return Swift.min(Swift.max(value, 0.0), 1.0)
    }
}
