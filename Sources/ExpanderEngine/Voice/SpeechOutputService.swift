import Foundation

/// Descriptor for an installed local macOS speech synthesis voice.
public struct SpeechVoiceDescriptor: Equatable, Hashable, Sendable {
    public let identifier: String
    public let name: String
    public let language: String

    public init(identifier: String, name: String, language: String) {
        self.identifier = identifier
        self.name = name
        self.language = language
    }

    public init(candidate: SynthesisVoiceCandidate) {
        self.identifier = candidate.identifier
        self.name = candidate.name
        self.language = candidate.language
    }

    /// Human-readable label shown in the Voice preferences popup.
    public var displayName: String {
        let localizedLanguage = Locale.current.localizedString(forIdentifier: language) ?? language
        return "\(name) (\(localizedLanguage))"
    }
}

/// Speech synthesis parameters applied to a single local utterance.
public struct SpeechOutputConfiguration: Equatable, Sendable {
    public var voiceIdentifier: String?
    public var rate: Float
    public var pitch: Float
    public var volume: Float

    public init(
        voiceIdentifier: String? = nil,
        rate: Float = VoicePreferences.defaultSpeechRate,
        pitch: Float = VoicePreferences.defaultSpeechPitch,
        volume: Float = VoicePreferences.defaultSpeechVolume
    ) {
        self.voiceIdentifier = voiceIdentifier
        self.rate = VoicePreferences.clampSpeechRate(rate)
        self.pitch = VoicePreferences.clampSpeechPitch(pitch)
        self.volume = VoicePreferences.clampSpeechVolume(volume)
    }

    public static var current: SpeechOutputConfiguration {
        SpeechOutputConfiguration(
            voiceIdentifier: VoicePreferences.speechVoiceIdentifier,
            rate: VoicePreferences.speechRate,
            pitch: VoicePreferences.speechPitch,
            volume: VoicePreferences.speechVolume
        )
    }

    public static let defaults = SpeechOutputConfiguration()
}

/// Unified speech output client interface in `ExpanderEngine`.
///
/// Connects all speech trigger surfaces (global hotkey, Command Palette, Snippet Editor
/// audition, and Voice Preferences preview) to the single on-device synthesis coordinator
/// and audio session arbiter.
public protocol SpeechOutputClient: AnyObject, Sendable {
    /// True while speech synthesis is preparing, speaking, or paused.
    var isSpeaking: Bool { get }

    /// Lists admitted built-in Apple on-device voices (`com.apple.`).
    func availableVoices() -> [SpeechVoiceDescriptor]

    /// Speaks plain text on-device using saved `VoicePreferences` or explicit overrides.
    @discardableResult
    func speak(
        _ text: String,
        voiceIdentifier: String?,
        rate: Float?,
        pitchMultiplier: Float?,
        volume: Float?
    ) -> Task<Void, Never>

    /// Speaks a non-secret snippet body, enforcing fail-closed admission rules before playback.
    @discardableResult
    func speak(
        snippet: SnippetModel,
        voiceIdentifier: String?,
        rate: Float?,
        pitchMultiplier: Float?,
        volume: Float?
    ) -> Task<Void, Never>

    /// Always refuses speaking a `SecretModel` fail-closed without touching `SecretStore`.
    @discardableResult
    func speak(secret: SecretModel) -> Task<Void, Never>

    /// Speaks a HUD-suppressed preview utterance (e.g. Voice Preferences) under the
    /// `preferencesPreview` audio lease.
    @discardableResult
    func preview(
        _ text: String,
        configuration: SpeechOutputConfiguration
    ) -> Task<Void, Never>

    /// Stops active speech playback immediately.
    func stop()

    /// Registers an observer invoked on the main thread when speaking state changes.
    @discardableResult
    func addStateObserver(_ observer: @escaping @Sendable (Bool) -> Void) -> UUID

    /// Removes a previously registered state observer.
    func removeStateObserver(_ token: UUID)
}

public extension SpeechOutputClient {
    @discardableResult
    func speak(_ text: String) -> Task<Void, Never> {
        speak(
            text,
            voiceIdentifier: nil,
            rate: nil,
            pitchMultiplier: nil,
            volume: nil
        )
    }

    @discardableResult
    func speak(snippet: SnippetModel) -> Task<Void, Never> {
        speak(
            snippet: snippet,
            voiceIdentifier: nil,
            rate: nil,
            pitchMultiplier: nil,
            volume: nil
        )
    }

    /// Returns `identifier` if it is present in `voices`; otherwise returns `nil` (System Default).
    func resolveVoiceIdentifier(
        _ identifier: String?,
        in voices: [SpeechVoiceDescriptor]
    ) -> String? {
        guard let raw = identifier?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty,
              voices.contains(where: { $0.identifier == raw }) else {
            return nil
        }
        return raw
    }
}
