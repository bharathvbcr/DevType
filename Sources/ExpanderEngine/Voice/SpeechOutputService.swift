import AVFoundation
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

/// Strictly on-device speech synthesis service backed by `AVSpeechSynthesizer` (macOS 14+).
public final class AVSpeechOutputService: NSObject, SpeechSynthesizing, AVSpeechSynthesizerDelegate {
    private let synthesizer = AVSpeechSynthesizer()
    private let lock = NSLock()
    private let voiceCandidatesProvider: () -> [SynthesisVoiceCandidate]
    private let privacyRoute: PrivacyRoute
    private var speaking = false
    private var activeUtteranceID: ObjectIdentifier?
    private var stateHandler: ((Bool) -> Void)?

    public override init() {
        self.voiceCandidatesProvider = {
            AVSpeechSynthesisVoice.speechVoices().map(SynthesisVoiceCandidate.init(voice:))
        }
        self.privacyRoute = .onDeviceOnly
        super.init()
        synthesizer.delegate = self
    }

    init(
        voiceCandidatesProvider: @escaping () -> [SynthesisVoiceCandidate],
        privacyRoute: PrivacyRoute = .onDeviceOnly
    ) {
        self.voiceCandidatesProvider = voiceCandidatesProvider
        self.privacyRoute = privacyRoute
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
        OnDeviceVoiceFilter.admittedVoices(
            from: voiceCandidatesProvider(),
            privacyRoute: privacyRoute
        )
        .map { candidate in
            SpeechVoiceDescriptor(
                identifier: candidate.identifier,
                name: candidate.name,
                language: candidate.language
            )
        }
        .sorted { lhs, rhs in
            let nameOrder = lhs.name.localizedCaseInsensitiveCompare(rhs.name)
            if nameOrder != .orderedSame {
                return nameOrder == .orderedAscending
            }
            if lhs.language != rhs.language {
                return lhs.language < rhs.language
            }
            return lhs.identifier < rhs.identifier
        }
    }

    @discardableResult
    public func speak(_ text: String, configuration: SpeechOutputConfiguration) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }

        let resolvedVoice: SynthesisVoiceCandidate
        switch OnDeviceVoiceFilter.resolveVoice(
            preferredIdentifier: configuration.voiceIdentifier,
            candidates: voiceCandidatesProvider(),
            privacyRoute: privacyRoute
        ) {
        case .success(let candidate):
            resolvedVoice = candidate
        case .failure:
            return false
        }

        guard let voice = AVSpeechSynthesisVoice(identifier: resolvedVoice.identifier) else {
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
