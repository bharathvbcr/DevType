import AVFAudio
import Foundation

/// Playback seam for buffered neural speech synthesis. Allows tests to verify playback,
/// pause/resume, volume control, cancellation, and audio handoff without opening macOS audio hardware.
public protocol SynthesisPlaybackEngine: Sendable {
    func play(_ audio: SynthesizedAudio) async throws
    func play(
        _ audio: SynthesizedAudio,
        volume: Float,
        onCompletion: (@Sendable (Error?) -> Void)?
    ) async throws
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
    func scheduleAndPlay(
        buffer: AVAudioPCMBuffer,
        onComplete: @escaping @Sendable () -> Void
    )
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
    ) {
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
/// `AVAudioEngine` + `AVAudioPlayerNode`. Zero disk persistence.
public final class AVAudioSynthesisPlayer: SynthesisPlaybackEngine, @unchecked Sendable {
    typealias SessionFactory = @Sendable (AVAudioFormat, Float) -> any SynthesisAudioPlaybackSession

    private enum PlaybackState {
        case idle
        case playing
        case paused
    }

    private struct PlaybackSnapshot {
        let session: (any SynthesisAudioPlaybackSession)?
        let continuation: CheckedContinuation<Void, Error>?
        let completion: (@Sendable (Error?) -> Void)?
    }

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

    private var nextPlaybackID: UInt64 = 0
    private var activePlaybackID: UInt64?
    private var activeSession: (any SynthesisAudioPlaybackSession)?
    private var activeContinuation: CheckedContinuation<Void, Error>?
    private var activeCompletion: (@Sendable (Error?) -> Void)?
    private var playbackState: PlaybackState = .idle

    public convenience init() {
        self.init(sessionFactory: { format, volume in
            LiveAVAudioPlaybackSession(format: format, volume: volume)
        })
    }

    init(sessionFactory: @escaping SessionFactory) {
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

    public func play(_ audio: SynthesizedAudio) async throws {
        try await play(audio, volume: 1.0, onCompletion: nil)
    }

    public func play(
        _ audio: SynthesizedAudio,
        volume: Float,
        onCompletion: (@Sendable (Error?) -> Void)?
    ) async throws {
        stopImmediately()
        try Task.checkCancellation()

        let buffer = try Self.makePCMBuffer(from: audio)
        let session = sessionFactory(buffer.format, Self.clampedVolume(volume))

        do {
            try session.start()
        } catch {
            session.stop()
            let failure = VoiceFailure(
                stage: .synthesis,
                code: .audioEncodingFailed,
                providerID: audio.providerID,
                retryClass: .afterUserAction,
                artifactState: .absent,
                redactedDetail: "AVAudioEngine failed to start for synthesis playback"
            )
            onCompletion?(failure)
            throw failure
        }

        if Task.isCancelled {
            session.stop()
            throw CancellationError()
        }

        let playbackID: UInt64 = {
            stateLock.lock()
            defer { stateLock.unlock() }
            nextPlaybackID &+= 1
            return nextPlaybackID
        }()

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let displaced: PlaybackSnapshot?
                engineLock.lock()
                stateLock.lock()
                if Task.isCancelled {
                    stateLock.unlock()
                    session.stop()
                    engineLock.unlock()
                    continuation.resume(throwing: CancellationError())
                    return
                }
                if activePlaybackID != nil {
                    displaced = PlaybackSnapshot(
                        session: activeSession,
                        continuation: activeContinuation,
                        completion: activeCompletion
                    )
                } else {
                    displaced = nil
                }
                activePlaybackID = playbackID
                activeSession = session
                activeContinuation = continuation
                activeCompletion = onCompletion
                playbackState = .playing
                stateLock.unlock()

                displaced?.session?.stop()
                session.scheduleAndPlay(buffer: buffer) { [weak self] in
                    self?.enqueueBufferCompletion(for: playbackID)
                }
                engineLock.unlock()

                if let displaced {
                    Self.finish(displaced, error: CancellationError())
                }
            }
        } onCancel: {
            self.completePlayback(for: playbackID, error: CancellationError())
        }
    }

    @discardableResult
    public func pause() -> Bool {
        engineLock.lock()
        defer { engineLock.unlock() }

        let session: (any SynthesisAudioPlaybackSession)? = {
            stateLock.lock()
            defer { stateLock.unlock() }
            guard playbackState == .playing, let currentSession = activeSession else {
                return nil
            }
            playbackState = .paused
            return currentSession
        }()
        guard let session else { return false }

        session.pause()
        return true
    }

    @discardableResult
    public func resume() -> Bool {
        engineLock.lock()
        defer { engineLock.unlock() }

        let resumed: (UInt64, any SynthesisAudioPlaybackSession)? = {
            stateLock.lock()
            defer { stateLock.unlock() }
            guard playbackState == .paused,
                  let currentID = activePlaybackID,
                  let currentSession = activeSession else {
                return nil
            }
            playbackState = .playing
            return (currentID, currentSession)
        }()
        guard let (playbackID, session) = resumed else { return false }

        do {
            try session.resume()
            return true
        } catch {
            stateLock.lock()
            if activePlaybackID == playbackID {
                playbackState = .paused
            }
            stateLock.unlock()
            return false
        }
    }

    public func setVolume(_ volume: Float) {
        let clamped = Self.clampedVolume(volume)
        engineLock.lock()
        defer { engineLock.unlock() }

        let session: (any SynthesisAudioPlaybackSession)? = {
            stateLock.lock()
            defer { stateLock.unlock() }
            return activeSession
        }()
        session?.setVolume(clamped)
    }

    public func stop() async {
        stopImmediately()
    }

    public func stopImmediately() {
        completePlayback(for: nil, error: CancellationError())
    }

    private func enqueueBufferCompletion(for playbackID: UInt64) {
        completionQueue.async { [weak self] in
            self?.completePlayback(for: playbackID, error: nil)
        }
    }

    private func completePlayback(for expectedID: UInt64?, error: Error?) {
        let snapshot: PlaybackSnapshot? = {
            stateLock.lock()
            defer { stateLock.unlock() }
            if let expectedID, activePlaybackID != expectedID {
                return nil
            }
            guard activePlaybackID != nil || activeSession != nil || activeContinuation != nil || activeCompletion != nil else {
                playbackState = .idle
                return nil
            }
            let current = PlaybackSnapshot(
                session: activeSession,
                continuation: activeContinuation,
                completion: activeCompletion
            )
            activePlaybackID = nil
            activeSession = nil
            activeContinuation = nil
            activeCompletion = nil
            playbackState = .idle
            return current
        }()

        guard let snapshot else { return }

        if let session = snapshot.session {
            engineLock.lock()
            session.stop()
            engineLock.unlock()
        }
        Self.finish(snapshot, error: error)
    }

    private static func finish(_ snapshot: PlaybackSnapshot, error: Error?) {
        snapshot.completion?(error)
        if let continuation = snapshot.continuation {
            if let error {
                continuation.resume(throwing: error)
            } else {
                continuation.resume()
            }
        }
    }

    private static func clampedVolume(_ value: Float) -> Float {
        guard value.isFinite else { return 1.0 }
        return Swift.min(Swift.max(value, 0.0), 1.0)
    }
}
