import Foundation

/// Content-free stage timing summary for a speech synthesis utterance.
///
/// Matches the privacy invariant of `VoiceFinishLatencyTrace` and `VoiceTerminalDiagnostic`: every
/// field is a finite provider enum, outcome enum, identifier, timestamp, non-negative byte count,
/// or non-negative finite millisecond duration. There is deliberately no spoken text, voice
/// prompt, voice identifier, endpoint URL, model name, or audio payload.
public struct VoiceSynthesisLatencyTrace: Codable, Equatable, Sendable, Identifiable {
    public enum Outcome: String, Codable, Sendable {
        case completed
        case cancelled
        case failed
    }

    public let id: UUID
    public let recordedAt: Date
    public let provider: VoiceTerminalDiagnostic.Provider
    public let outcome: Outcome
    public let probeMs: Double?
    public let synthesisMs: Double?
    public let playbackHandoffMs: Double?
    public let timeToFirstAudioMs: Double?
    public let payloadBytes: Int
    public let cancelMs: Double?

    public init(
        id: UUID = UUID(),
        recordedAt: Date = Date(),
        provider: VoiceTerminalDiagnostic.Provider,
        outcome: Outcome,
        probeMs: Double? = nil,
        synthesisMs: Double? = nil,
        playbackHandoffMs: Double? = nil,
        timeToFirstAudioMs: Double? = nil,
        payloadBytes: Int = 0,
        cancelMs: Double? = nil
    ) {
        self.id = id
        self.recordedAt = recordedAt
        self.provider = provider
        self.outcome = outcome
        self.probeMs = Self.sanitizedOptionalDuration(probeMs)
        self.synthesisMs = Self.sanitizedOptionalDuration(synthesisMs)
        self.playbackHandoffMs = Self.sanitizedOptionalDuration(playbackHandoffMs)
        self.timeToFirstAudioMs = Self.sanitizedOptionalDuration(timeToFirstAudioMs)
        self.payloadBytes = max(0, payloadBytes)
        self.cancelMs = Self.sanitizedOptionalDuration(cancelMs)
    }

    /// Maps a raw synthesis provider identifier to the finite diagnostic provider vocabulary
    /// without retaining free-form strings.
    public static func provider(forID providerID: String?) -> VoiceTerminalDiagnostic.Provider {
        guard let providerID else { return .unknown }
        switch providerID {
        case SynthesisProviderRegistry.ProviderID.localNeuralTTS:
            return .localNeuralTTS
        case SynthesisProviderRegistry.ProviderID.appleSpeechSynthesis:
            return .appleSpeechSynthesis
        default:
            return .unknown
        }
    }

    private static func sanitizedDuration(_ value: Double) -> Double {
        guard value.isFinite else { return 0 }
        return max(0, value)
    }

    private static func sanitizedOptionalDuration(_ value: Double?) -> Double? {
        value.map(sanitizedDuration)
    }
}
