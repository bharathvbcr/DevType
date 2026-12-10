import AVFAudio
import Foundation

/// Playback seam for `VoiceSynthesisCoordinator`. Allows tests to verify cancellation and audio
/// handoff without opening macOS audio hardware.
public protocol SynthesisPlaybackEngine: Sendable {
    func play(_ audio: SynthesizedAudio) async throws
    func stop() async
}

/// Decodes bounded in-memory WAV or PCM audio directly into `AVAudioPCMBuffer` and plays it via
/// `AVAudioEngine` + `AVAudioPlayerNode`. Zero disk persistence.
public final class AVAudioSynthesisPlayer: SynthesisPlaybackEngine, @unchecked Sendable {
    private let lock = NSLock()
    private var activeEngine: AVAudioEngine?
    private var activeNode: AVAudioPlayerNode?
    private var activeContinuation: CheckedContinuation<Void, Error>?

    public init() {}

    /// Converts validated in-memory `SynthesizedAudio` bytes into an `AVAudioPCMBuffer` without
    /// writing temporary files to disk.
    public static func makePCMBuffer(from audio: SynthesizedAudio) throws -> AVAudioPCMBuffer {
        guard audio.frameCount > 0,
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
            guard let baseAddress = rawBuffer.baseAddress else { return }
            let pcmBase = baseAddress.advanced(by: start)

            switch commonFormat {
            case .pcmFormatFloat32:
                guard let channelData = buffer.floatChannelData else { return }
                let samples = pcmBase.assumingMemoryBound(to: Float.self)
                for frame in 0..<frameCount {
                    for ch in 0..<channels {
                        channelData[ch][frame] = samples[frame * channels + ch]
                    }
                }
            case .pcmFormatInt16:
                guard let channelData = buffer.int16ChannelData else { return }
                let samples = pcmBase.assumingMemoryBound(to: Int16.self)
                for frame in 0..<frameCount {
                    for ch in 0..<channels {
                        channelData[ch][frame] = Int16(littleEndian: samples[frame * channels + ch])
                    }
                }
            case .pcmFormatInt32:
                guard let channelData = buffer.int32ChannelData else { return }
                let samples = pcmBase.assumingMemoryBound(to: Int32.self)
                for frame in 0..<frameCount {
                    for ch in 0..<channels {
                        channelData[ch][frame] = Int32(littleEndian: samples[frame * channels + ch])
                    }
                }
            default:
                break
            }
        }

        return buffer
    }

    public func play(_ audio: SynthesizedAudio) async throws {
        await stop()
        try Task.checkCancellation()

        let buffer = try Self.makePCMBuffer(from: audio)
        let engine = AVAudioEngine()
        let playerNode = AVAudioPlayerNode()
        engine.attach(playerNode)
        engine.connect(playerNode, to: engine.mainMixerNode, format: buffer.format)

        do {
            try engine.start()
        } catch {
            engine.stop()
            throw VoiceFailure(
                stage: .synthesis,
                code: .audioEncodingFailed,
                providerID: audio.providerID,
                retryClass: .afterUserAction,
                artifactState: .absent,
                redactedDetail: "AVAudioEngine failed to start for synthesis playback"
            )
        }

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                lock.lock()
                activeEngine = engine
                activeNode = playerNode
                activeContinuation = continuation
                lock.unlock()

                playerNode.scheduleBuffer(buffer, at: nil, options: []) { [weak self] in
                    self?.completePlayback(error: nil)
                }
                playerNode.play()
            }
        } onCancel: {
            self.completePlayback(error: CancellationError())
        }
    }

    public func stop() async {
        completePlayback(error: CancellationError())
    }

    private func completePlayback(error: Error?) {
        let (engine, node, continuation): (AVAudioEngine?, AVAudioPlayerNode?, CheckedContinuation<Void, Error>?) = {
            lock.lock()
            defer { lock.unlock() }
            let snapshot = (activeEngine, activeNode, activeContinuation)
            activeEngine = nil
            activeNode = nil
            activeContinuation = nil
            return snapshot
        }()

        node?.stop()
        engine?.stop()
        if let continuation {
            if let error {
                continuation.resume(throwing: error)
            } else {
                continuation.resume()
            }
        }
    }
}
