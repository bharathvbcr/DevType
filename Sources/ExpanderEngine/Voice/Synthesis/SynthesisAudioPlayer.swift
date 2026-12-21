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

/// Decodes bounded in-memory WAV or PCM audio directly into `AVAudioPCMBuffer` and plays it via
/// `AVAudioEngine` + `AVAudioPlayerNode`. Zero disk persistence.
public final class AVAudioSynthesisPlayer: SynthesisPlaybackEngine, @unchecked Sendable {
    private enum PlaybackState {
        case idle
        case playing
        case paused
    }

    private let lock = NSLock()
    private var nextPlaybackID: UInt64 = 0
    private var activePlaybackID: UInt64?
    private var activeEngine: AVAudioEngine?
    private var activeNode: AVAudioPlayerNode?
    private var activeContinuation: CheckedContinuation<Void, Error>?
    private var activeCompletion: (@Sendable (Error?) -> Void)?
    private var playbackState: PlaybackState = .idle

    public init() {}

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
        let engine = AVAudioEngine()
        let playerNode = AVAudioPlayerNode()
        playerNode.volume = Self.clampedVolume(volume)
        engine.attach(playerNode)
        engine.connect(playerNode, to: engine.mainMixerNode, format: buffer.format)

        do {
            try engine.start()
        } catch {
            engine.stop()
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
            playerNode.stop()
            engine.stop()
            throw CancellationError()
        }

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                lock.lock()
                if Task.isCancelled {
                    lock.unlock()
                    playerNode.stop()
                    engine.stop()
                    continuation.resume(throwing: CancellationError())
                    return
                }
                nextPlaybackID &+= 1
                let playbackID = nextPlaybackID
                activePlaybackID = playbackID
                activeEngine = engine
                activeNode = playerNode
                activeContinuation = continuation
                activeCompletion = onCompletion
                playbackState = .playing
                lock.unlock()

                playerNode.scheduleBuffer(
                    buffer,
                    at: nil,
                    options: [],
                    completionCallbackType: .dataPlayedBack
                ) { [weak self] _ in
                    self?.completePlayback(for: playbackID, error: nil)
                }
                playerNode.play()
            }
        } onCancel: {
            self.completePlayback(for: nil, error: CancellationError())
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
        let pair: (AVAudioEngine, AVAudioPlayerNode)? = {
            lock.lock()
            defer { lock.unlock() }
            guard playbackState == .paused,
                  let currentEngine = activeEngine,
                  let currentNode = activeNode else {
                return nil
            }
            playbackState = .playing
            return (currentEngine, currentNode)
        }()
        guard let (engine, node) = pair else { return false }
        if !engine.isRunning {
            do {
                try engine.start()
            } catch {
                lock.lock()
                if activeNode === node {
                    playbackState = .paused
                }
                lock.unlock()
                return false
            }
        }
        node.play()
        return true
    }

    public func setVolume(_ volume: Float) {
        let clamped = Self.clampedVolume(volume)
        lock.lock()
        let node = activeNode
        lock.unlock()
        node?.volume = clamped
    }

    public func stop() async {
        stopImmediately()
    }

    public func stopImmediately() {
        completePlayback(for: nil, error: CancellationError())
    }

    private func completePlayback(for expectedID: UInt64?, error: Error?) {
        let (engine, node, continuation, completion): (
            AVAudioEngine?,
            AVAudioPlayerNode?,
            CheckedContinuation<Void, Error>?,
            (@Sendable (Error?) -> Void)?
        ) = {
            lock.lock()
            defer { lock.unlock() }
            if let expectedID, activePlaybackID != expectedID {
                return (nil, nil, nil, nil)
            }
            let snapshot = (activeEngine, activeNode, activeContinuation, activeCompletion)
            activePlaybackID = nil
            activeEngine = nil
            activeNode = nil
            activeContinuation = nil
            activeCompletion = nil
            playbackState = .idle
            return snapshot
        }()

        node?.stop()
        engine?.stop()
        completion?(error)
        if let continuation {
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
