import Foundation

/// Named speaking-rate presets and continuous multiplier mapping (`0.50x...2.00x`)
/// backed by raw `AVSpeechUtterance` rate floats (`0.0...1.0`, with `0.5` anchored at `1.00x`).
public enum SpeechRatePreset: String, CaseIterable, Equatable, Sendable {
    case slow
    case normal
    case fast
    case faster

    /// Continuous multiplier bounds exposed in Voice Preferences.
    public static let multiplierRange: ClosedRange<Float> = 0.50...2.00

    /// Default speaking-rate multiplier anchored to `VoicePreferences.defaultSpeechRate` (`0.5`).
    public static let defaultMultiplier: Float = 1.00

    /// Tolerance in raw `AVSpeechUtterance` rate units when matching a stored rate to a preset.
    public static let matchTolerance: Float = 0.005

    /// Human-facing multiplier for this preset.
    public var multiplier: Float {
        switch self {
        case .slow: return 0.75
        case .normal: return 1.00
        case .fast: return 1.25
        case .faster: return 1.50
        }
    }

    /// Compact label displayed on the Speaking Rate segmented control.
    public var segmentTitle: String {
        switch self {
        case .slow: return "0.75x"
        case .normal: return "1.0x"
        case .fast: return "1.25x"
        case .faster: return "1.5x"
        }
    }

    /// Underlying `AVSpeechUtterance` float stored under `devtype.voice.tts.rate`.
    public var rawRate: Float {
        Self.rawRate(forMultiplier: multiplier)
    }

    /// Clamps a multiplier to `multiplierRange`, falling back to `defaultMultiplier` for non-finite values.
    public static func clampMultiplier(_ value: Float) -> Float {
        guard value.isFinite else { return defaultMultiplier }
        return min(max(value, multiplierRange.lowerBound), multiplierRange.upperBound)
    }

    /// Maps a user-facing multiplier (`0.50x...2.00x`) to a raw `AVSpeechUtterance` rate (`0.0...1.0`),
    /// anchoring `1.00x` at `VoicePreferences.defaultSpeechRate` (`0.5`).
    public static func rawRate(forMultiplier multiplier: Float) -> Float {
        let clamped = clampMultiplier(multiplier)
        let minRate = VoicePreferences.speechRateRange.lowerBound
        let defaultRate = VoicePreferences.defaultSpeechRate
        let maxRate = VoicePreferences.speechRateRange.upperBound

        if clamped <= defaultMultiplier {
            let lowerSpan = defaultMultiplier - multiplierRange.lowerBound
            let fraction: Float = lowerSpan > 0 ? (clamped - multiplierRange.lowerBound) / lowerSpan : 1.0
            return VoicePreferences.clampSpeechRate(minRate + fraction * (defaultRate - minRate))
        }

        let upperSpan = multiplierRange.upperBound - defaultMultiplier
        let fraction: Float = upperSpan > 0 ? (clamped - defaultMultiplier) / upperSpan : 0.0
        return VoicePreferences.clampSpeechRate(defaultRate + fraction * (maxRate - defaultRate))
    }

    /// Maps a raw `AVSpeechUtterance` rate (`0.0...1.0`) to a user-facing multiplier (`0.50x...2.00x`),
    /// anchoring `VoicePreferences.defaultSpeechRate` (`0.5`) at `1.00x`.
    public static func multiplier(forRawRate rawRate: Float) -> Float {
        let clamped = VoicePreferences.clampSpeechRate(rawRate)
        let minRate = VoicePreferences.speechRateRange.lowerBound
        let defaultRate = VoicePreferences.defaultSpeechRate
        let maxRate = VoicePreferences.speechRateRange.upperBound

        if clamped <= defaultRate {
            let lowerSpan = defaultRate - minRate
            let fraction: Float = lowerSpan > 0 ? (clamped - minRate) / lowerSpan : 1.0
            return multiplierRange.lowerBound + fraction * (defaultMultiplier - multiplierRange.lowerBound)
        }

        let upperSpan = maxRate - defaultRate
        let fraction: Float = upperSpan > 0 ? (clamped - defaultRate) / upperSpan : 0.0
        return defaultMultiplier + fraction * (multiplierRange.upperBound - defaultMultiplier)
    }

    /// Returns the preset matching `rawRate` within `tolerance`, or `nil` for custom slider positions.
    public static func matching(
        rawRate: Float,
        tolerance: Float = matchTolerance
    ) -> SpeechRatePreset? {
        let clamped = VoicePreferences.clampSpeechRate(rawRate)
        return allCases.first { abs($0.rawRate - clamped) <= tolerance }
    }

    /// Formats a raw `AVSpeechUtterance` rate as a two-decimal multiplier readout (e.g. `1.00x`).
    public static func formatMultiplier(forRawRate rawRate: Float) -> String {
        String(format: "%.2fx", multiplier(forRawRate: rawRate))
    }
}
