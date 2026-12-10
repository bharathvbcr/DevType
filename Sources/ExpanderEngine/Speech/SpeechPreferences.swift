import AVFoundation
import Foundation

/// Persistence for on-device speech synthesis preferences (`devtype.speech.*`).
///
/// Kept completely separate from `VoicePreferences` (`devtype.voice.*`) so dictation
/// settings and speech output settings can evolve and reset independently.
public enum SpeechPreferences {
    public static let voiceIdentifierKey = "devtype.speech.voiceIdentifier"
    public static let speakingRateKey = "devtype.speech.speakingRate"
    public static let pitchMultiplierKey = "devtype.speech.pitchMultiplier"
    public static let volumeKey = "devtype.speech.volume"
    public static let localeFilterKey = "devtype.speech.localeFilter"

    public static let allKeys: [String] = [
        voiceIdentifierKey,
        speakingRateKey,
        pitchMultiplierKey,
        volumeKey,
        localeFilterKey
    ]

    // MARK: - Bounds and Defaults

    public static let minimumSpeakingRate: Float = AVSpeechUtteranceMinimumSpeechRate
    public static let defaultSpeakingRate: Float = AVSpeechUtteranceDefaultSpeechRate
    public static let maximumSpeakingRate: Float = AVSpeechUtteranceMaximumSpeechRate
    public static let speakingRateRange: ClosedRange<Float> = minimumSpeakingRate...maximumSpeakingRate

    public static let minimumPitchMultiplier: Float = 0.5
    public static let defaultPitchMultiplier: Float = 1.0
    public static let maximumPitchMultiplier: Float = 2.0
    public static let pitchMultiplierRange: ClosedRange<Float> = minimumPitchMultiplier...maximumPitchMultiplier

    public static let minimumVolume: Float = 0.0
    public static let defaultVolume: Float = 1.0
    public static let maximumVolume: Float = 1.0
    public static let volumeRange: ClosedRange<Float> = minimumVolume...maximumVolume

    // MARK: - Clamping Helpers

    public static func clampSpeakingRate(_ value: Float) -> Float {
        clamp(value, to: speakingRateRange, default: defaultSpeakingRate)
    }

    public static func clampPitchMultiplier(_ value: Float) -> Float {
        clamp(value, to: pitchMultiplierRange, default: defaultPitchMultiplier)
    }

    public static func clampVolume(_ value: Float) -> Float {
        clamp(value, to: volumeRange, default: defaultVolume)
    }

    private static func clamp(
        _ value: Float,
        to range: ClosedRange<Float>,
        default defaultValue: Float
    ) -> Float {
        guard value.isFinite else { return defaultValue }
        return min(max(value, range.lowerBound), range.upperBound)
    }

    private static func normalizedOptionalString(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    private static func readFloat(
        forKey key: String,
        range: ClosedRange<Float>,
        default defaultValue: Float
    ) -> Float {
        guard let stored = UserDefaults.standard.object(forKey: key) else {
            return defaultValue
        }
        let raw: Float
        if let number = stored as? NSNumber {
            raw = number.floatValue
        } else if let string = stored as? String, let parsed = Float(string) {
            raw = parsed
        } else {
            return defaultValue
        }
        return clamp(raw, to: range, default: defaultValue)
    }

    // MARK: - Voice Selection

    /// Saved `AVSpeechSynthesisVoice.identifier`, or `nil` for System Default.
    public static var voiceIdentifier: String? {
        get {
            normalizedOptionalString(UserDefaults.standard.string(forKey: voiceIdentifierKey))
        }
        set {
            if let clean = normalizedOptionalString(newValue) {
                UserDefaults.standard.set(clean, forKey: voiceIdentifierKey)
            } else {
                UserDefaults.standard.removeObject(forKey: voiceIdentifierKey)
            }
        }
    }

    /// Optional BCP-47 locale filter (e.g. `"en-US"`, `"ja-JP"`), or `nil` for all languages.
    public static var localeFilter: String? {
        get {
            normalizedOptionalString(UserDefaults.standard.string(forKey: localeFilterKey))
        }
        set {
            if let clean = normalizedOptionalString(newValue) {
                UserDefaults.standard.set(clean, forKey: localeFilterKey)
            } else {
                UserDefaults.standard.removeObject(forKey: localeFilterKey)
            }
        }
    }

    // MARK: - Cadence

    /// Speaking rate clamped to `AVSpeechUtteranceMinimumSpeechRate...AVSpeechUtteranceMaximumSpeechRate`.
    public static var speakingRate: Float {
        get {
            readFloat(
                forKey: speakingRateKey,
                range: speakingRateRange,
                default: defaultSpeakingRate
            )
        }
        set {
            UserDefaults.standard.set(clampSpeakingRate(newValue), forKey: speakingRateKey)
        }
    }

    /// Pitch multiplier clamped to `0.5...2.0`.
    public static var pitchMultiplier: Float {
        get {
            readFloat(
                forKey: pitchMultiplierKey,
                range: pitchMultiplierRange,
                default: defaultPitchMultiplier
            )
        }
        set {
            UserDefaults.standard.set(clampPitchMultiplier(newValue), forKey: pitchMultiplierKey)
        }
    }

    /// Output volume clamped to `0.0...1.0`.
    public static var volume: Float {
        get {
            readFloat(
                forKey: volumeKey,
                range: volumeRange,
                default: defaultVolume
            )
        }
        set {
            UserDefaults.standard.set(clampVolume(newValue), forKey: volumeKey)
        }
    }

    // MARK: - Reset

    /// Restores speaking rate, pitch multiplier, and volume to their default values.
    public static func resetCadenceToDefaults() {
        UserDefaults.standard.removeObject(forKey: speakingRateKey)
        UserDefaults.standard.removeObject(forKey: pitchMultiplierKey)
        UserDefaults.standard.removeObject(forKey: volumeKey)
    }

    /// Removes every `devtype.speech.*` preference key for test isolation.
    public static func resetAllForTesting() {
        for key in allKeys {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }
}
