import Foundation
@preconcurrency import AVFoundation

/// Short PCM feedback cues rendered through the capture `AVAudioEngine`'s `AVAudioPlayerNode`.
///
/// Playing cues inside the voice-processing output graph rather than via `NSSound.beep()` lets
/// Apple's Voice Processing IO acoustic echo canceller subtract the cue from the microphone
/// signal in real time.
public enum VoiceFeedbackCue: String, Sendable, Equatable {
    /// Played once microphone capture is active and listening.
    case start
    /// Played when the user stops dictation, just before the capture engine tears down.
    case finish

    /// Sample rate used to synthesize cue buffers. `AVAudioMixerNode` resamples automatically to
    /// match the active hardware output rate.
    static let sampleRate: Double = 48_000
    /// Duration of each synthesized cue in seconds. Kept short so finish cues drain quickly
    /// before engine teardown.
    static let durationSeconds: Double = 0.075

    /// Standard mono Float32 PCM format accepted by `AVAudioEngine.mainMixerNode`.
    static func makeCueFormat() -> AVAudioFormat? {
        AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1)
    }

    /// Synthesizes a short, click-free two-step chime with raised-cosine fade-in/out envelopes.
    func makePCMBuffer() -> AVAudioPCMBuffer? {
        guard let format = Self.makeCueFormat() else { return nil }
        let frameCount = AVAudioFrameCount((Self.sampleRate * Self.durationSeconds).rounded(.up))
        guard frameCount > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount),
              let samples = buffer.floatChannelData?[0] else {
            return nil
        }
        buffer.frameLength = frameCount

        let (startFrequency, endFrequency): (Double, Double) = switch self {
        case .start:
            (660.0, 880.0)
        case .finish:
            (880.0, 587.33)
        }

        let total = Int(frameCount)
        let fadeFrames = max(1, min(total / 6, Int(Self.sampleRate * 0.008)))
        let peakAmplitude: Double = 0.22
        var phase: Double = 0.0

        for index in 0..<total {
            let progress = Double(index) / Double(max(1, total - 1))
            let frequency = startFrequency + (endFrequency - startFrequency) * progress
            phase += 2.0 * Double.pi * frequency / Self.sampleRate

            var envelope = 1.0
            if index < fadeFrames {
                let t = Double(index) / Double(fadeFrames)
                envelope = 0.5 * (1.0 - cos(Double.pi * t))
            } else if index >= total - fadeFrames {
                let remaining = Double(total - 1 - index) / Double(fadeFrames)
                envelope = 0.5 * (1.0 - cos(Double.pi * remaining))
            }

            samples[index] = Float(sin(phase) * peakAmplitude * envelope)
        }
        return buffer
    }
}
