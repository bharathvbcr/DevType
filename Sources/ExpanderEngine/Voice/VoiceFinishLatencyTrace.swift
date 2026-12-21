import Foundation

/// Content-free stop-to-insert stage timing summary for a completed voice dictation session.
///
/// Matches the privacy invariant of `VoiceTerminalDiagnostic`: every field is a finite provider
/// enum, identifier, timestamp, or non-negative numeric duration in milliseconds. There is
/// deliberately no transcript text, audio file path, target application title, or free-form
/// string payload.
public struct VoiceFinishLatencyTrace: Codable, Equatable, Sendable, Identifiable {
    public let id: UUID
    public let recordedAt: Date
    public let speechProvider: VoiceTerminalDiagnostic.Provider
    public let correctionProvider: VoiceTerminalDiagnostic.Provider
    public let audioFinalizeMs: Double?
    public let flacEncodeMs: Double?
    public let recognitionMs: Double?
    public let correctionMs: Double?
    public let diffMs: Double?
    public let deliveryMs: Double?
    public let totalStopToInsertMs: Double

    public init(
        id: UUID = UUID(),
        recordedAt: Date = Date(),
        speechProvider: VoiceTerminalDiagnostic.Provider,
        correctionProvider: VoiceTerminalDiagnostic.Provider,
        audioFinalizeMs: Double? = nil,
        flacEncodeMs: Double? = nil,
        recognitionMs: Double? = nil,
        correctionMs: Double? = nil,
        diffMs: Double? = nil,
        deliveryMs: Double? = nil,
        totalStopToInsertMs: Double
    ) {
        self.id = id
        self.recordedAt = recordedAt
        self.speechProvider = speechProvider
        self.correctionProvider = correctionProvider
        self.audioFinalizeMs = Self.sanitizedOptionalDuration(audioFinalizeMs)
        self.flacEncodeMs = Self.sanitizedOptionalDuration(flacEncodeMs)
        self.recognitionMs = Self.sanitizedOptionalDuration(recognitionMs)
        self.correctionMs = Self.sanitizedOptionalDuration(correctionMs)
        self.diffMs = Self.sanitizedOptionalDuration(diffMs)
        self.deliveryMs = Self.sanitizedOptionalDuration(deliveryMs)
        self.totalStopToInsertMs = Self.sanitizedDuration(totalStopToInsertMs)
    }

    /// Returns a copy of this trace with an updated post-delivery `diffMs` measurement.
    public func withDiffMs(_ diffMs: Double) -> VoiceFinishLatencyTrace {
        VoiceFinishLatencyTrace(
            id: id,
            recordedAt: recordedAt,
            speechProvider: speechProvider,
            correctionProvider: correctionProvider,
            audioFinalizeMs: audioFinalizeMs,
            flacEncodeMs: flacEncodeMs,
            recognitionMs: recognitionMs,
            correctionMs: correctionMs,
            diffMs: diffMs,
            deliveryMs: deliveryMs,
            totalStopToInsertMs: totalStopToInsertMs
        )
    }

    /// Maps a raw provider identifier to the finite diagnostic provider vocabulary without
    /// retaining free-form strings.
    public static func provider(forID providerID: String?) -> VoiceTerminalDiagnostic.Provider {
        guard let providerID else { return .unknown }
        switch providerID {
        case VoiceSessionSnapshotFactory.ProviderID.appleSpeechAnalyzer,
             VoiceSessionSnapshotFactory.ProviderID.appleSpeechLegacy:
            return .appleSpeech
        case VoiceSessionSnapshotFactory.ProviderID.gemini:
            return .gemini
        case VoiceSessionSnapshotFactory.ProviderID.whisperInProcess,
             VoiceSessionSnapshotFactory.ProviderID.whisperServer:
            return .whisperCpp
        case VoiceSessionSnapshotFactory.ProviderID.deterministicCorrector,
             CorrectionProviderRegistry.disabledID:
            return .deterministic
        case VoiceSessionSnapshotFactory.ProviderID.proofreadCorrector,
             VoiceSessionSnapshotFactory.ProviderID.appleFoundationModels:
            return .appleIntelligence
        case VoiceSessionSnapshotFactory.ProviderID.ollamaCorrector:
            return .ollama
        case VoiceSessionSnapshotFactory.ProviderID.openAICompatibleCorrector:
            return .openAICompatible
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
