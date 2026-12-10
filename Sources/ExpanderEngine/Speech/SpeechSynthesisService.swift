import AVFoundation
import Foundation

/// Quality tier of an installed on-device speech synthesis voice.
public enum SpeechVoiceQuality: Int, Equatable, Hashable, Sendable, Comparable {
    case `default` = 0
    case enhanced = 1
    case premium = 2

    public static func < (lhs: SpeechVoiceQuality, rhs: SpeechVoiceQuality) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    init(avQuality: AVSpeechSynthesisVoiceQuality) {
        switch avQuality {
        case .premium:
            self = .premium
        case .enhanced:
            self = .enhanced
        case .default:
            self = .default
        @unknown default:
            self = .default
        }
    }
}

/// Value-type description of a locally installed speech synthesis voice.
public struct SpeechVoiceDescriptor: Equatable, Hashable, Sendable {
    public let identifier: String
    public let name: String
    public let language: String
    public let quality: SpeechVoiceQuality

    public init(
        identifier: String,
        name: String,
        language: String,
        quality: SpeechVoiceQuality = .default
    ) {
        self.identifier = identifier
        self.name = name
        self.language = language
        self.quality = quality
    }

    public init(voice: AVSpeechSynthesisVoice) {
        self.identifier = voice.identifier
        self.name = voice.name
        self.language = voice.language
        self.quality = SpeechVoiceQuality(avQuality: voice.quality)
    }

    /// Human-readable label shown in the voice popup.
    public var displayName: String {
        "\(name) (\(language))"
    }

    /// Human-readable name for a BCP-47 locale identifier in the given locale.
    public static func localizedLocaleName(
        for languageCode: String,
        locale: Locale = .current
    ) -> String {
        if let localized = locale.localizedString(forIdentifier: languageCode),
           !localized.isEmpty {
            return "\(localized) (\(languageCode))"
        }
        return languageCode
    }
}

/// Parameters for a single on-device speech utterance.
public struct SpeechSynthesisRequest: Equatable, Sendable {
    public let text: String
    public let voiceIdentifier: String?
    public let rate: Float
    public let pitchMultiplier: Float
    public let volume: Float

    public init(
        text: String,
        voiceIdentifier: String? = SpeechPreferences.voiceIdentifier,
        rate: Float = SpeechPreferences.speakingRate,
        pitchMultiplier: Float = SpeechPreferences.pitchMultiplier,
        volume: Float = SpeechPreferences.volume
    ) {
        self.text = text
        self.voiceIdentifier = voiceIdentifier
        self.rate = SpeechPreferences.clampSpeakingRate(rate)
        self.pitchMultiplier = SpeechPreferences.clampPitchMultiplier(pitchMultiplier)
        self.volume = SpeechPreferences.clampVolume(volume)
    }
}

/// Protocol seam for local speech synthesis so Preferences and tests do not require live audio hardware.
public protocol SpeechSynthesizing: AnyObject {
    var isSpeaking: Bool { get }
    var onPlaybackStateChanged: ((Bool) -> Void)? { get set }

    func availableVoices() -> [SpeechVoiceDescriptor]
    func availableLocales() -> [String]
    func voices(matchingLocale localeFilter: String?) -> [SpeechVoiceDescriptor]
    func resolvedVoiceIdentifier(for savedIdentifier: String?) -> String?
    func speak(_ request: SpeechSynthesisRequest)
    func stopSpeaking()
}

public extension SpeechSynthesizing {
    func availableLocales() -> [String] {
        var seen = Set<String>()
        var locales: [String] = []
        for voice in availableVoices() where seen.insert(voice.language).inserted {
            locales.append(voice.language)
        }
        return locales.sorted {
            $0.localizedCaseInsensitiveCompare($1) == .orderedAscending
        }
    }

    func voices(matchingLocale localeFilter: String?) -> [SpeechVoiceDescriptor] {
        let all = availableVoices()
        let normalizedFilter = localeFilter?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let filtered: [SpeechVoiceDescriptor]
        if let filter = normalizedFilter, !filter.isEmpty {
            let loweredFilter = filter.lowercased()
            filtered = all.filter { voice in
                let loweredLanguage = voice.language.lowercased()
                return loweredLanguage == loweredFilter
                    || loweredLanguage.hasPrefix("\(loweredFilter)-")
                    || loweredLanguage.hasPrefix("\(loweredFilter)_")
            }
        } else {
            filtered = all
        }
        return filtered.sorted { lhs, rhs in
            let nameOrder = lhs.name.localizedCaseInsensitiveCompare(rhs.name)
            if nameOrder != .orderedSame {
                return nameOrder == .orderedAscending
            }
            let langOrder = lhs.language.localizedCaseInsensitiveCompare(rhs.language)
            if langOrder != .orderedSame {
                return langOrder == .orderedAscending
            }
            return lhs.identifier < rhs.identifier
        }
    }

    /// Returns `savedIdentifier` if it matches an installed voice, or `nil` (System Default)
    /// when unset or no longer available on this Mac.
    func resolvedVoiceIdentifier(for savedIdentifier: String?) -> String? {
        guard let trimmed = savedIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return nil
        }
        let installed = availableVoices()
        guard installed.contains(where: { $0.identifier == trimmed }) else {
            return nil
        }
        return trimmed
    }
}

/// Strictly on-device speech synthesis service backed by `AVSpeechSynthesizer` (macOS 14+).
///
/// Voice enumeration is deferred until `availableVoices()` is explicitly called so constructing
/// the service during Preferences window startup never touches the system voice catalog eagerly.
public final class LocalSpeechSynthesisService: NSObject, SpeechSynthesizing, AVSpeechSynthesizerDelegate {
    private lazy var synthesizer: AVSpeechSynthesizer = {
        let synth = AVSpeechSynthesizer()
        synth.delegate = self
        return synth
    }()
    private var hasCreatedSynthesizer = false
    private let voiceProvider: () -> [SpeechVoiceDescriptor]

    public var onPlaybackStateChanged: ((Bool) -> Void)?

    public init(
        voiceProvider: @escaping () -> [SpeechVoiceDescriptor] = {
            AVSpeechSynthesisVoice.speechVoices().map(SpeechVoiceDescriptor.init(voice:))
        }
    ) {
        self.voiceProvider = voiceProvider
        super.init()
    }

    deinit {
        if hasCreatedSynthesizer {
            synthesizer.delegate = nil
            synthesizer.stopSpeaking(at: .immediate)
        }
    }

    public var isSpeaking: Bool {
        guard hasCreatedSynthesizer else { return false }
        return synthesizer.isSpeaking
    }

    public func availableVoices() -> [SpeechVoiceDescriptor] {
        voiceProvider()
    }

    public func speak(_ request: SpeechSynthesisRequest) {
        let trimmedText = request.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedText.isEmpty else { return }

        let synth = activeSynthesizer()
        if synth.isSpeaking {
            synth.stopSpeaking(at: .immediate)
        }

        let utterance = AVSpeechUtterance(string: trimmedText)
        if let resolvedID = resolvedVoiceIdentifier(for: request.voiceIdentifier),
           let voice = AVSpeechSynthesisVoice(identifier: resolvedID) {
            utterance.voice = voice
        }
        utterance.rate = SpeechPreferences.clampSpeakingRate(request.rate)
        utterance.pitchMultiplier = SpeechPreferences.clampPitchMultiplier(request.pitchMultiplier)
        utterance.volume = SpeechPreferences.clampVolume(request.volume)

        synth.speak(utterance)
        notifyPlaybackStateChanged(true)
    }

    public func stopSpeaking() {
        guard hasCreatedSynthesizer else { return }
        let wasSpeaking = synthesizer.isSpeaking
        synthesizer.stopSpeaking(at: .immediate)
        if wasSpeaking {
            notifyPlaybackStateChanged(false)
        }
    }

    // MARK: - AVSpeechSynthesizerDelegate

    public func speechSynthesizer(
        _ synthesizer: AVSpeechSynthesizer,
        didStart utterance: AVSpeechUtterance
    ) {
        notifyPlaybackStateChanged(true)
    }

    public func speechSynthesizer(
        _ synthesizer: AVSpeechSynthesizer,
        didFinish utterance: AVSpeechUtterance
    ) {
        notifyPlaybackStateChanged(false)
    }

    public func speechSynthesizer(
        _ synthesizer: AVSpeechSynthesizer,
        didCancel utterance: AVSpeechUtterance
    ) {
        notifyPlaybackStateChanged(false)
    }

    private func activeSynthesizer() -> AVSpeechSynthesizer {
        hasCreatedSynthesizer = true
        return synthesizer
    }

    private func notifyPlaybackStateChanged(_ speaking: Bool) {
        if Thread.isMainThread {
            onPlaybackStateChanged?(speaking)
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.onPlaybackStateChanged?(speaking)
            }
        }
    }
}
