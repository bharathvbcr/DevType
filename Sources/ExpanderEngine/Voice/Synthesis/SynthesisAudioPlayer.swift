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

protocol SynthesisAudioPlaybackSession: AnyObject, Sendable {
    func setVolume(_ volume: Float)
    func start() throws
    /// Appends `buffer` to the queue and makes sure the node is playing.
    func scheduleAndPlay(
        buffer: AVAudioPCMBuffer,
        onComplete: @escaping @Sendable () -> Void
    ) throws
    /// Reconnects the drained player node for buffers in `format`.
    func reconnect(format: AVAudioFormat) throws
    func pause()
    func resume() throws
    func stop()
}

private final class LiveAVAudioPlaybackSession: SynthesisAudioPlaybackSession, @unchecked Sendable {
    private let engine: AVAudioEngine
    private let playerNode: AVAudioPlayerNode

    init(format: AVAudioFormat, volume: Float) {
        let engine = AVAudioEngine()
        let playerNode = AVAudioPlayerNode()
        playerNode.volume = volume
        engine.attach(playerNode)
        engine.connect(playerNode, to: engine.mainMixerNode, format: format)
        self.engine = engine
        self.playerNode = playerNode
    }

    func setVolume(_ volume: Float) {
        playerNode.volume = volume
    }

    func start() throws {
        try engine.start()
    }

    func scheduleAndPlay(
        buffer: AVAudioPCMBuffer,
        onComplete: @escaping @Sendable () -> Void
    ) throws {
        // Minutes can pass between chunks, and a device change stops the engine. Playing a node on
        // a stopped engine raises an exception that Swift cannot catch.
        if !engine.isRunning {
            try engine.start()
        }
        playerNode.scheduleBuffer(
            buffer,
            at: nil,
            options: [],
            completionCallbackType: .dataPlayedBack
        ) { _ in
            onComplete()
        }
        playerNode.play()
    }

    func reconnect(format: AVAudioFormat) throws {
        playerNode.stop()
        engine.disconnectNodeOutput(playerNode)
        engine.connect(playerNode, to: engine.mainMixerNode, format: format)
        if !engine.isRunning {
            try engine.start()
        }
    }

    func pause() {
        playerNode.pause()
    }

    func resume() throws {
        if !engine.isRunning {
            try engine.start()
        }
        playerNode.play()
    }

    func stop() {
        playerNode.stop()
        engine.stop()
    }
}

/// Decodes bounded in-memory WAV or PCM audio directly into `AVAudioPCMBuffer` and plays it via
/// a single `AVAudioEngine` + `AVAudioPlayerNode` per utterance session. Zero disk persistence.
public final class AVAudioSynthesisPlayer: SynthesisPlaybackEngine, @unchecked Sendable {
    typealias SessionFactory = @Sendable (AVAudioFormat, Float) -> any SynthesisAudioPlaybackSession

    private enum PlaybackState {
        case idle
        case preparing
        case playing
        case paused
    }

    /// What a suspended caller is waiting for.
    private enum WaitReason {
        case resumed
        case capacity
        case drained
    }

    private struct Waiter {
        let reason: WaitReason
        let continuation: CheckedContinuation<Void, Error>
    }

    /// Everything a finished or superseded session leaves to release once no lock is held.
    private struct SessionSnapshot {
        let session: (any SynthesisAudioPlaybackSession)?
        let waiters: [Waiter]
        let finish: CheckedContinuation<Void, Error>?
    }

    /// Maximum buffers scheduled simultaneously on `AVAudioPlayerNode` (1 playing + 1 queued ahead).
    public static let defaultMaxQueuedBuffers = 2

    // Lock ordering: `stateLock` is always a leaf lock (never acquires `engineLock` and never
    // invokes engine methods or external callbacks while held). `engineLock` serializes all
    // `AVAudioEngine` / `AVAudioPlayerNode` lifecycle calls and may acquire `stateLock`.
    private let stateLock = NSLock()
    private let engineLock = NSLock()
    private let completionQueue = DispatchQueue(
        label: "com.devtype.speech.synthesisPlayer.completion",
        qos: .userInteractive
    )
    private let sessionFactory: SessionFactory
    private let maxQueuedBuffers: Int

    private var nextSessionID: UInt64 = 0
    private var activeSessionID: UInt64?
    private var activeSession: (any SynthesisAudioPlaybackSession)?
    private var activeFormat: AVAudioFormat?
    private var sessionVolume: Float = 1.0
    private var playbackState: PlaybackState = .idle
    private var pendingBufferCount = 0
    private var queuedStartCallbacks: [(@Sendable () -> Void)?] = []
    private var waiters: [Waiter] = []
    private var finishContinuation: CheckedContinuation<Void, Error>?

    public convenience init(maxQueuedBuffers: Int = AVAudioSynthesisPlayer.defaultMaxQueuedBuffers) {
        self.init(maxQueuedBuffers: maxQueuedBuffers, sessionFactory: { format, volume in
            LiveAVAudioPlaybackSession(format: format, volume: volume)
        })
    }

    init(
        maxQueuedBuffers: Int = AVAudioSynthesisPlayer.defaultMaxQueuedBuffers,
        sessionFactory: @escaping SessionFactory
    ) {
        self.maxQueuedBuffers = max(1, maxQueuedBuffers)
        self.sessionFactory = sessionFactory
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
            let sessionID = try beginSession(volume: volume)
            do {
                try await enqueue(audio, sessionID: sessionID, onPlaybackStarted: nil)
                try await finish(sessionID: sessionID)
            } catch {
                teardownSession(expectedID: sessionID, error: error)
                throw error
            }
            onCompletion?(nil)
        } catch {
            onCompletion?(error)
            throw error
        }
    }

    public func beginQueuedSession(volume: Float) throws {
        _ = try beginSession(volume: volume)
    }

    public func enqueueChunk(
        _ audio: SynthesizedAudio,
        volume: Float,
        onPlaybackStarted: (@Sendable () -> Void)?
    ) async throws {
        _ = volume
        let sessionID = currentSessionID()
        // Checked after the read: a superseded caller is cancelled before its successor's session
        // opens, so it can never enqueue into that session.
        try Task.checkCancellation()
        guard let sessionID else { throw CancellationError() }
        try await enqueue(audio, sessionID: sessionID, onPlaybackStarted: onPlaybackStarted)
    }

    public func finishQueuedSession() async throws {
        let sessionID = currentSessionID()
        try Task.checkCancellation()
        guard let sessionID else { return }
        try await finish(sessionID: sessionID)
    }

    @discardableResult
    public func pause() -> Bool {
        engineLock.lock()
        defer { engineLock.unlock() }

        let (accepted, session): (Bool, (any SynthesisAudioPlaybackSession)?) = withState {
            switch playbackState {
            case .preparing, .playing:
                // Before the first buffer there is no node to pause; `enqueue` honours the state.
                playbackState = .paused
                return (true, activeSession)
            case .idle, .paused:
                return (false, nil)
            }
        }
        session?.pause()
        return accepted
    }

    @discardableResult
    public func resume() -> Bool {
        engineLock.lock()
        defer { engineLock.unlock() }

        let paused: (id: UInt64, session: (any SynthesisAudioPlaybackSession)?)? = withState {
            guard playbackState == .paused, let sessionID = activeSessionID else { return nil }
            return (sessionID, activeSession)
        }
        guard let paused else { return false }

        do {
            try paused.session?.resume()
        } catch {
            // Still paused, so waiting callers stay parked and a later resume can succeed.
            return false
        }

        let woken: [Waiter] = withState {
            guard activeSessionID == paused.id else { return [] }
            playbackState = paused.session == nil ? .preparing : .playing
            return takeUnblockedWaitersLocked()
        }
        for waiter in woken {
            waiter.continuation.resume()
        }
        return true
    }

    public func setVolume(_ volume: Float) {
        let clamped = Self.clampedVolume(volume)
        engineLock.lock()
        defer { engineLock.unlock() }

        let session = withState { () -> (any SynthesisAudioPlaybackSession)? in
            sessionVolume = clamped
            return activeSession
        }
        session?.setVolume(clamped)
    }

    public func stop() async {
        stopImmediately()
    }

    public func stopImmediately() {
        teardownSession(expectedID: nil, error: CancellationError())
    }

    // MARK: - Session Lifecycle

    /// Displaces any active session. The cancellation check and the takeover share one critical
    /// section, so a cancelled caller can never displace the session that replaced it.
    private func beginSession(volume: Float) throws -> UInt64 {
        let (sessionID, displaced): (UInt64, SessionSnapshot?) = try withState {
            try Task.checkCancellation()
            let displaced = takeSessionLocked()
            nextSessionID &+= 1
            activeSessionID = nextSessionID
            sessionVolume = Self.clampedVolume(volume)
            playbackState = .preparing
            return (nextSessionID, displaced)
        }
        if let displaced {
            release(displaced, error: CancellationError())
        }
        return sessionID
    }

    private func enqueue(
        _ audio: SynthesizedAudio,
        sessionID: UInt64,
        onPlaybackStarted: (@Sendable () -> Void)?
    ) async throws {
        let decoded = try Self.makePCMBuffer(from: audio)
        // Started but not yet visible to pause, stop or volume changes.
        var unpublished: (any SynthesisAudioPlaybackSession)?
        defer { unpublished?.stop() }

        while true {
            try await wait(for: .resumed, sessionID: sessionID)
            try await wait(for: .capacity, sessionID: sessionID)
            try Task.checkCancellation()

            let current: (format: AVAudioFormat?, volume: Float)? = withState {
                activeSessionID == sessionID ? (activeFormat, sessionVolume) : nil
            }
            guard let current else { throw CancellationError() }

            var buffer = decoded
            var needsReconnect = false
            if let format = current.format {
                if let converted = try? Self.convertPCMBuffer(decoded, to: format) {
                    buffer = converted
                } else {
                    needsReconnect = true
                    try await wait(for: .drained, sessionID: sessionID)
                }
            } else if unpublished == nil {
                let session = sessionFactory(decoded.format, current.volume)
                unpublished = session
                do {
                    try session.start()
                } catch {
                    throw Self.engineFailure(providerID: audio.providerID)
                }
            }

            let startsNow: Bool?
            do {
                startsNow = try schedule(
                    buffer,
                    sessionID: sessionID,
                    unpublished: unpublished,
                    needsReconnect: needsReconnect,
                    onPlaybackStarted: onPlaybackStarted
                )
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // `schedule` publishes before it touches the engine, so teardown owns the stop.
                unpublished = nil
                let failure = Self.engineFailure(providerID: audio.providerID)
                teardownSession(expectedID: sessionID, error: failure)
                throw failure
            }
            guard let startsNow else { continue }

            unpublished = nil
            if startsNow {
                onPlaybackStarted?()
            }
            return
        }
    }

    /// Publishes a freshly started session if needed and queues `buffer`, all under `engineLock`, so
    /// a concurrent stop or pause runs either before the queue changes or after the node is playing.
    ///
    /// - Returns: `true` when `buffer` starts playing now, `false` when it waits behind another
    ///   buffer, and `nil` when the caller must wait and try again.
    private func schedule(
        _ buffer: AVAudioPCMBuffer,
        sessionID: UInt64,
        unpublished: (any SynthesisAudioPlaybackSession)?,
        needsReconnect: Bool,
        onPlaybackStarted: (@Sendable () -> Void)?
    ) throws -> Bool? {
        engineLock.lock()
        defer { engineLock.unlock() }

        let plan: (session: any SynthesisAudioPlaybackSession, startsNow: Bool, volume: Float)? = try withState {
            guard activeSessionID == sessionID, !Task.isCancelled else { throw CancellationError() }
            guard playbackState != .paused,
                  pendingBufferCount < maxQueuedBuffers,
                  let session = activeSession ?? unpublished else {
                return nil
            }
            activeSession = session
            activeFormat = buffer.format
            playbackState = .playing
            let startsNow = pendingBufferCount == 0
            pendingBufferCount += 1
            if !startsNow {
                queuedStartCallbacks.append(onPlaybackStarted)
            }
            return (session, startsNow, sessionVolume)
        }
        guard let plan else { return nil }

        if unpublished != nil {
            plan.session.setVolume(plan.volume)
        }
        if needsReconnect {
            try plan.session.reconnect(format: buffer.format)
        }
        try plan.session.scheduleAndPlay(buffer: buffer) { [weak self] in
            self?.enqueueBufferCompletion(for: sessionID)
        }
        return plan.startsNow
    }

    /// Waits for every queued buffer to play, then releases the session.
    private func finish(sessionID: UInt64) async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let (outcome, drained): (Result<Void, Error>?, SessionSnapshot?) = withState {
                    guard activeSessionID == sessionID, !Task.isCancelled else {
                        return (.failure(CancellationError()), nil)
                    }
                    if pendingBufferCount == 0 {
                        return (.success(()), takeSessionLocked())
                    }
                    finishContinuation = continuation
                    return (nil, nil)
                }
                if let drained {
                    release(drained, error: nil)
                }
                if let outcome {
                    continuation.resume(with: outcome)
                }
            }
        } onCancel: {
            self.teardownSession(expectedID: sessionID, error: CancellationError())
        }
    }

    /// `AVAudioPlayerNode` can call back from inside `stop()` or `scheduleBuffer`, while `engineLock`
    /// is held, so completions are always handled on their own queue.
    private func enqueueBufferCompletion(for sessionID: UInt64) {
        completionQueue.async { [weak self] in
            self?.handleBufferCompleted(for: sessionID)
        }
    }

    private func handleBufferCompleted(for sessionID: UInt64) {
        let (nextStart, woken, finished): ((@Sendable () -> Void)?, [Waiter], SessionSnapshot?) = withState {
            guard activeSessionID == sessionID else { return (nil, [], nil) }
            pendingBufferCount = max(0, pendingBufferCount - 1)
            let nextStart = queuedStartCallbacks.isEmpty ? nil : queuedStartCallbacks.removeFirst()
            if pendingBufferCount == 0, finishContinuation != nil {
                return (nextStart, [], takeSessionLocked())
            }
            return (nextStart, takeUnblockedWaitersLocked(), nil)
        }

        nextStart?()
        for waiter in woken {
            waiter.continuation.resume()
        }
        if let finished {
            release(finished, error: nil)
        }
    }

    private func teardownSession(expectedID: UInt64?, error: Error) {
        let snapshot: SessionSnapshot? = withState {
            if let expectedID, activeSessionID != expectedID { return nil }
            return takeSessionLocked()
        }
        guard let snapshot else { return }
        release(snapshot, error: error)
    }

    /// Stops the engine and resumes everyone waiting on the session. Call without holding a lock.
    private func release(_ snapshot: SessionSnapshot, error: Error?) {
        if let session = snapshot.session {
            engineLock.lock()
            session.stop()
            engineLock.unlock()
        }
        for waiter in snapshot.waiters {
            waiter.continuation.resume(throwing: error ?? CancellationError())
        }
        if let error {
            snapshot.finish?.resume(throwing: error)
        } else {
            snapshot.finish?.resume()
        }
    }

    // MARK: - Shared State

    private func withState<T>(_ body: () throws -> T) rethrows -> T {
        stateLock.lock()
        defer { stateLock.unlock() }
        return try body()
    }

    private func currentSessionID() -> UInt64? {
        withState { activeSessionID }
    }

    /// Clears the active session and returns what must be released, or `nil` when none is active.
    private func takeSessionLocked() -> SessionSnapshot? {
        guard activeSessionID != nil else { return nil }
        let snapshot = SessionSnapshot(session: activeSession, waiters: waiters, finish: finishContinuation)
        activeSessionID = nil
        activeSession = nil
        activeFormat = nil
        playbackState = .idle
        pendingBufferCount = 0
        queuedStartCallbacks.removeAll()
        waiters.removeAll()
        finishContinuation = nil
        return snapshot
    }

    private func isBlockedLocked(_ reason: WaitReason) -> Bool {
        switch reason {
        case .resumed:
            return playbackState == .paused
        case .capacity:
            return pendingBufferCount >= maxQueuedBuffers
        case .drained:
            return pendingBufferCount > 0
        }
    }

    private func takeUnblockedWaitersLocked() -> [Waiter] {
        let unblocked = waiters.filter { !isBlockedLocked($0.reason) }
        waiters.removeAll { !isBlockedLocked($0.reason) }
        return unblocked
    }

    private func wait(for reason: WaitReason, sessionID: UInt64) async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let outcome: Result<Void, Error>? = withState {
                    guard activeSessionID == sessionID, !Task.isCancelled else {
                        return .failure(CancellationError())
                    }
                    guard isBlockedLocked(reason) else { return .success(()) }
                    waiters.append(Waiter(reason: reason, continuation: continuation))
                    return nil
                }
                if let outcome {
                    continuation.resume(with: outcome)
                }
            }
        } onCancel: {
            self.teardownSession(expectedID: sessionID, error: CancellationError())
        }
    }

    // MARK: - Helpers

    private static func engineFailure(providerID: String) -> VoiceFailure {
        VoiceFailure(
            stage: .synthesis,
            code: .audioEncodingFailed,
            providerID: providerID,
            retryClass: .afterUserAction,
            artifactState: .absent,
            redactedDetail: "AVAudioEngine failed to start for synthesis playback"
        )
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
