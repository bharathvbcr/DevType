@preconcurrency import AVFoundation
import Foundation

/// Value-type description of an installed on-device `AVSpeechSynthesisVoice`.
public struct SpeechVoiceDescriptor: Equatable, Hashable, Sendable {
    public let identifier: String
    public let name: String
    public let language: String

    public init(identifier: String, name: String, language: String) {
        self.identifier = identifier
        self.name = name
        self.language = language
    }
}

/// Sanitized speech synthesis parameters for local preview playback.
public struct SpeechOutputConfiguration: Equatable, Sendable {
    public let voiceIdentifier: String?
    public let rate: Float
    public let pitch: Float
    public let volume: Float

    public init(
        voiceIdentifier: String?,
        rate: Float = VoicePreferences.defaultSpeechRate,
        pitch: Float = VoicePreferences.defaultSpeechPitch,
        volume: Float = VoicePreferences.defaultSpeechVolume
    ) {
        let trimmed = voiceIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        self.voiceIdentifier = trimmed.isEmpty ? nil : trimmed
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
}

/// Seam for on-device speech output preview and voice enumeration so UI tests can
/// exercise popover playback and teardown without invoking audio hardware.
@MainActor
public protocol SpeechOutputPreviewServicing: AnyObject {
    var isSpeaking: Bool { get }
    var onPlaybackStateChanged: ((Bool) -> Void)? { get set }

    func availableVoices() -> [SpeechVoiceDescriptor]
    func resolvedVoice(for identifier: String?) -> SpeechVoiceDescriptor?
    func preview(text: String, configuration: SpeechOutputConfiguration)
    func stop()
}

/// Strictly on-device `AVSpeechSynthesizer` preview service for macOS 14 and later.
@MainActor
public final class SpeechOutputPreviewService: NSObject,
                                               SpeechOutputPreviewServicing,
                                               AVSpeechSynthesizerDelegate {
    private var synthesizer: AVSpeechSynthesizer?
    private let voiceProvider: () -> [SpeechVoiceDescriptor]
    private var activeUtteranceID: ObjectIdentifier?

    public private(set) var isSpeaking: Bool = false
    public var onPlaybackStateChanged: ((Bool) -> Void)?

    public init(voiceProvider: @escaping () -> [SpeechVoiceDescriptor] = SpeechOutputPreviewService.systemVoices) {
        self.voiceProvider = voiceProvider
        super.init()
    }

    deinit {
        synthesizer?.stopSpeaking(at: .immediate)
    }

    public nonisolated static func systemVoices() -> [SpeechVoiceDescriptor] {
        AVSpeechSynthesisVoice.speechVoices()
            .map {
                SpeechVoiceDescriptor(
                    identifier: $0.identifier,
                    name: $0.name,
                    language: $0.language
                )
            }
            .sorted(by: Self.voiceOrder)
    }

    public func availableVoices() -> [SpeechVoiceDescriptor] {
        voiceProvider().sorted(by: Self.voiceOrder)
    }

    /// Resolves `identifier` against currently installed voices. Returns `nil` when
    /// `identifier` is empty or refers to a voice that is no longer installed, falling
    /// back to System Default.
    public func resolvedVoice(for identifier: String?) -> SpeechVoiceDescriptor? {
        let trimmed = identifier?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !trimmed.isEmpty else { return nil }
        return availableVoices().first { $0.identifier == trimmed }
    }

    public func preview(text: String, configuration: SpeechOutputConfiguration) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            stop()
            return
        }

        let synth = ensureSynthesizer()
        if synth.isSpeaking || isSpeaking {
            activeUtteranceID = nil
            synth.stopSpeaking(at: .immediate)
        }

        let utterance = AVSpeechUtterance(string: trimmed)
        if let resolved = resolvedVoice(for: configuration.voiceIdentifier) {
            utterance.voice = AVSpeechSynthesisVoice(identifier: resolved.identifier)
        } else {
            utterance.voice = nil
        }
        utterance.rate = configuration.rate
        utterance.pitchMultiplier = configuration.pitch
        utterance.volume = configuration.volume

        activeUtteranceID = ObjectIdentifier(utterance)
        setSpeaking(true)
        synth.speak(utterance)
    }

    public func stop() {
        activeUtteranceID = nil
        synthesizer?.stopSpeaking(at: .immediate)
        setSpeaking(false)
    }

    // MARK: - AVSpeechSynthesizerDelegate

    public nonisolated func speechSynthesizer(
        _ synthesizer: AVSpeechSynthesizer,
        didFinish utterance: AVSpeechUtterance
    ) {
        let finishedID = ObjectIdentifier(utterance)
        Task { @MainActor [weak self] in
            self?.handleUtteranceEnded(finishedID)
        }
    }

    public nonisolated func speechSynthesizer(
        _ synthesizer: AVSpeechSynthesizer,
        didCancel utterance: AVSpeechUtterance
    ) {
        let canceledID = ObjectIdentifier(utterance)
        Task { @MainActor [weak self] in
            self?.handleUtteranceEnded(canceledID)
        }
    }

    // MARK: - Private helpers

    private func ensureSynthesizer() -> AVSpeechSynthesizer {
        if let synthesizer { return synthesizer }
        let created = AVSpeechSynthesizer()
        created.delegate = self
        synthesizer = created
        return created
    }

    private func handleUtteranceEnded(_ utteranceID: ObjectIdentifier) {
        guard activeUtteranceID == utteranceID else { return }
        activeUtteranceID = nil
        setSpeaking(false)
    }

    private func setSpeaking(_ speaking: Bool) {
        guard isSpeaking != speaking else { return }
        isSpeaking = speaking
        onPlaybackStateChanged?(speaking)
    }

    private nonisolated static func voiceOrder(
        _ lhs: SpeechVoiceDescriptor,
        _ rhs: SpeechVoiceDescriptor
    ) -> Bool {
        let nameCompare = lhs.name.localizedCaseInsensitiveCompare(rhs.name)
        if nameCompare != .orderedSame {
            return nameCompare == .orderedAscending
        }
        let langCompare = lhs.language.localizedCaseInsensitiveCompare(rhs.language)
        if langCompare != .orderedSame {
            return langCompare == .orderedAscending
        }
        return lhs.identifier < rhs.identifier
    }
}
