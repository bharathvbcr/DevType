import AVFoundation
import Foundation

/// Descriptor for an installed local macOS speech synthesis voice.
public struct SpeechVoiceDescriptor: Equatable, Hashable, Sendable {
    public let identifier: String
    public let name: String
    public let language: String
    public let quality: Int

    public init(identifier: String, name: String, language: String, quality: Int = 1) {
        self.identifier = identifier
        self.name = name
        self.language = language
        self.quality = quality
    }

    public init(candidate: SynthesisVoiceCandidate) {
        self.identifier = candidate.identifier
        self.name = candidate.name
        self.language = candidate.language
        self.quality = candidate.quality
    }

    public var qualityTier: SpeechVoiceQualityTier {
        SpeechVoiceQualityTier(rawQuality: quality)
    }

    public var asSynthesisCandidate: SynthesisVoiceCandidate {
        SynthesisVoiceCandidate(
            identifier: identifier,
            name: name,
            language: language,
            quality: quality,
            isThirdPartyAudioUnitExtension: !identifier.hasPrefix(OnDeviceVoiceFilter.appleVoicePrefix)
        )
    }

    /// Human-readable label shown in the Voice preferences popup, including quality tier when
    /// Enhanced or Premium.
    public var displayName: String {
        displayName(localization: .shared)
    }

    public func displayName(localization: LocalizationManager) -> String {
        let localizedLanguage = Locale.current.localizedString(forIdentifier: language) ?? language
        let base = "\(name) (\(localizedLanguage))"
        guard let tierKey = qualityTier.localizationKey else {
            return base
        }
        return "\(base) — \(localization.s(tierKey))"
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

/// Testable seam for local on-device speech synthesis.
public protocol SpeechSynthesizing: AnyObject {
    var isSpeaking: Bool { get }
    var onSpeakingStateChanged: ((Bool) -> Void)? { get set }

    func availableVoices() -> [SpeechVoiceDescriptor]
    @discardableResult
    func speak(_ text: String, configuration: SpeechOutputConfiguration) -> Bool
    func stop()
}

public extension SpeechSynthesizing {
    /// Resolves `identifier` against `voices` via `VoiceResolutionPolicy`.
    /// Returns the explicit admitted identifier when present; otherwise returns `nil`
    /// (System Default, removed Apple voice, or unpermitted identifier).
    func resolveVoiceIdentifier(
        _ identifier: String?,
        in voices: [SpeechVoiceDescriptor]
    ) -> String? {
        let candidates = voices.map(\.asSynthesisCandidate)
        switch VoiceResolutionPolicy.shared.resolveVoice(
            preferredIdentifier: identifier,
            candidates: candidates,
            autoDetectLanguage: false
        ) {
        case .success(let outcome) where outcome.reason == .explicit:
            return outcome.voice.identifier
        case .success, .failure:
            return nil
        }
    }
}

/// Strictly on-device speech synthesis service backed by `AVSpeechSynthesizer` (macOS 14+).
public final class AVSpeechOutputService: NSObject, SpeechSynthesizing, AVSpeechSynthesizerDelegate {
    private let synthesizer = AVSpeechSynthesizer()
    private let lock = NSLock()
    private let voiceResolutionPolicy: VoiceResolutionPolicy
    private let candidatesProvider: @Sendable () -> [SynthesisVoiceCandidate]
    private let preferredLanguageProvider: @Sendable () -> String
    private let autoDetectLanguageProvider: @Sendable () -> Bool
    private var speaking = false
    private var activeUtteranceID: ObjectIdentifier?
    private var stateHandler: ((Bool) -> Void)?

    public override convenience init() {
        self.init(voiceResolutionPolicy: .shared)
    }

    public init(
        voiceResolutionPolicy: VoiceResolutionPolicy,
        candidatesProvider: @escaping @Sendable () -> [SynthesisVoiceCandidate] = {
            AVSpeechSynthesisVoice.speechVoices().map(SynthesisVoiceCandidate.init(voice:))
        },
        preferredLanguageProvider: @escaping @Sendable () -> String = { Locale.current.identifier },
        autoDetectLanguageProvider: @escaping @Sendable () -> Bool = {
            VoicePreferences.isAutoDetectSpeechLanguageEnabled
        }
    ) {
        self.voiceResolutionPolicy = voiceResolutionPolicy
        self.candidatesProvider = candidatesProvider
        self.preferredLanguageProvider = preferredLanguageProvider
        self.autoDetectLanguageProvider = autoDetectLanguageProvider
        super.init()
        synthesizer.delegate = self
    }

    deinit {
        lock.withLock {
            stateHandler = nil
            activeUtteranceID = nil
            speaking = false
        }
        synthesizer.delegate = nil
        synthesizer.stopSpeaking(at: .immediate)
    }

    public var isSpeaking: Bool {
        lock.withLock { speaking }
    }

    public var onSpeakingStateChanged: ((Bool) -> Void)? {
        get { lock.withLock { stateHandler } }
        set { lock.withLock { stateHandler = newValue } }
    }

    public func availableVoices() -> [SpeechVoiceDescriptor] {
        let sortedCandidates = candidatesProvider().sorted { lhs, rhs in
            let nameOrder = lhs.name.localizedCaseInsensitiveCompare(rhs.name)
            if nameOrder != .orderedSame {
                return nameOrder == .orderedAscending
            }
            if lhs.language != rhs.language {
                return lhs.language < rhs.language
            }
            return lhs.identifier < rhs.identifier
        }
        return voiceResolutionPolicy.admittedVoices(from: sortedCandidates)
            .map(SpeechVoiceDescriptor.init(candidate:))
    }

    @discardableResult
    public func speak(_ text: String, configuration: SpeechOutputConfiguration) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }

        let outcome: VoiceResolutionOutcome
        switch voiceResolutionPolicy.resolveVoice(
            preferredIdentifier: configuration.voiceIdentifier,
            text: trimmed,
            candidates: candidatesProvider(),
            preferredLanguage: preferredLanguageProvider(),
            autoDetectLanguage: autoDetectLanguageProvider()
        ) {
        case .success(let resolved):
            outcome = resolved
        case .failure:
            return false
        }

        if outcome.shouldClearPersistedPreference,
           let removedID = outcome.removedVoiceIdentifier,
           VoicePreferences.speechSynthesisVoiceIdentifier == removedID {
            VoicePreferences.speechSynthesisVoiceIdentifier = nil
        }

        guard let voice = AVSpeechSynthesisVoice(identifier: outcome.voice.identifier) else {
            return false
        }

        let utterance = AVSpeechUtterance(string: trimmed)
        utterance.voice = voice
        utterance.rate = VoicePreferences.clampSpeechRate(configuration.rate)
        utterance.pitchMultiplier = VoicePreferences.clampSpeechPitch(configuration.pitch)
        utterance.volume = VoicePreferences.clampSpeechVolume(configuration.volume)

        let (needsStop, handler) = lock.withLock { () -> (Bool, ((Bool) -> Void)?) in
            let wasActive = speaking || activeUtteranceID != nil
            activeUtteranceID = ObjectIdentifier(utterance)
            speaking = true
            return (wasActive, stateHandler)
        }

        if needsStop {
            synthesizer.stopSpeaking(at: .immediate)
        }
        synthesizer.speak(utterance)
        notifyStateChanged(true, handler: handler)
        return true
    }

    public func stop() {
        let (wasSpeaking, handler) = lock.withLock { () -> (Bool, ((Bool) -> Void)?) in
            let previouslySpeaking = speaking
            activeUtteranceID = nil
            speaking = false
            return (previouslySpeaking, stateHandler)
        }
        synthesizer.stopSpeaking(at: .immediate)
        if wasSpeaking {
            notifyStateChanged(false, handler: handler)
        }
    }

    // MARK: - AVSpeechSynthesizerDelegate

    public func speechSynthesizer(
        _ synthesizer: AVSpeechSynthesizer,
        didFinish utterance: AVSpeechUtterance
    ) {
        completeUtterance(utterance)
    }

    public func speechSynthesizer(
        _ synthesizer: AVSpeechSynthesizer,
        didCancel utterance: AVSpeechUtterance
    ) {
        completeUtterance(utterance)
    }

    private func completeUtterance(_ utterance: AVSpeechUtterance) {
        let utteranceID = ObjectIdentifier(utterance)
        let (didEndActive, handler) = lock.withLock { () -> (Bool, ((Bool) -> Void)?) in
            guard activeUtteranceID == utteranceID else { return (false, nil) }
            activeUtteranceID = nil
            speaking = false
            return (true, stateHandler)
        }
        if didEndActive {
            notifyStateChanged(false, handler: handler)
        }
    }

    private func notifyStateChanged(_ isSpeaking: Bool, handler: ((Bool) -> Void)?) {
        guard let handler else { return }
        if Thread.isMainThread {
            handler(isSpeaking)
        } else {
            DispatchQueue.main.async {
                handler(isSpeaking)
            }
        }
    }
}
