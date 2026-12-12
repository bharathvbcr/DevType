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
public protocol SpeechSynthesizing: AnyObject, Sendable {
    var isSpeaking: Bool { get }
    var onSpeakingStateChanged: (@MainActor @Sendable (Bool) -> Void)? { get set }

    func availableVoices() async -> [SpeechVoiceDescriptor]
    @discardableResult
    func speak(_ text: String, configuration: SpeechOutputConfiguration) async throws -> Bool
    func stop() async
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

/// Strictly on-device speech synthesis adapter backed by a dedicated `SpeechSynthesisCoordinator`.
///
/// Uses an isolated coordinator instance (never `SpeechSynthesisCoordinator.shared`) configured
/// with `isEnabledProvider: { true }` so Preferences voice discovery and preview share the same
/// `OnDeviceVoiceFilter` and `SpeechSynthesizingBackend` pipeline as production playback without
/// interacting with `VoiceHUDPanel` or `VoiceSpeechController`.
public final class AVSpeechOutputService: SpeechSynthesizing, @unchecked Sendable {
    private let coordinator: SpeechSynthesisCoordinator
    private let lock = UnfairLock()
    private var speaking = false
    private var isCoordinatorWired = false
    private var stateHandler: (@MainActor @Sendable (Bool) -> Void)?

    public static func makePreviewCoordinator(
        backend: any SpeechSynthesizingBackend = AVSpeechSynthesizerBackend(),
        admissionGate: SpeechSynthesisAdmissionGate = .live(),
        diagnosticsRecorder: VoiceDiagnosticsRecorder = .shared,
        preferredLanguageProvider: @escaping @Sendable () -> String = { Locale.current.identifier }
    ) -> SpeechSynthesisCoordinator {
        SpeechSynthesisCoordinator(
            backend: backend,
            admissionGate: admissionGate,
            diagnosticsRecorder: diagnosticsRecorder,
            providerDescriptor: OnDeviceVoiceFilter.providerDescriptor,
            isEnabledProvider: { true },
            preferredLanguageProvider: preferredLanguageProvider
        )
    }

    public static func makePreviewService() -> AVSpeechOutputService {
        AVSpeechOutputService(coordinator: makePreviewCoordinator())
    }

    public init(
        coordinator: SpeechSynthesisCoordinator = AVSpeechOutputService.makePreviewCoordinator()
    ) {
        self.coordinator = coordinator
    }

    deinit {
        lock.withLock {
            stateHandler = nil
            speaking = false
        }
        let coordinator = self.coordinator
        Task {
            await coordinator.setOnStateChange(nil)
            await coordinator.stop()
        }
    }

    public var isSpeaking: Bool {
        lock.withLock { speaking }
    }

    public var onSpeakingStateChanged: (@MainActor @Sendable (Bool) -> Void)? {
        get { lock.withLock { stateHandler } }
        set { lock.withLock { stateHandler = newValue } }
    }

    public func availableVoices() async -> [SpeechVoiceDescriptor] {
        await coordinator.availableVoices(privacyRoute: .onDeviceOnly)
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
    public func speak(_ text: String, configuration: SpeechOutputConfiguration) async throws -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }

        await ensureCoordinatorWired()
        // Pass an empty string when `voiceIdentifier` is `nil` so `SpeechSynthesisCoordinator`
        // resolves System Default instead of falling back to `VoicePreferences`.
        let requestedVoiceIdentifier = configuration.voiceIdentifier ?? ""
        _ = try await coordinator.speak(
            trimmed,
            voiceIdentifier: requestedVoiceIdentifier,
            rate: VoicePreferences.clampSpeechRate(configuration.rate),
            pitchMultiplier: VoicePreferences.clampSpeechPitch(configuration.pitch),
            volume: VoicePreferences.clampSpeechVolume(configuration.volume),
            privacyRoute: .onDeviceOnly
        )
        return true
    }

    public func stop() async {
        await coordinator.stop()
        let handler: (@MainActor @Sendable (Bool) -> Void)? = lock.withLock {
            guard speaking else { return nil }
            speaking = false
            return stateHandler
        }
        if let handler {
            await MainActor.run {
                handler(false)
            }
        }
    }

    private func ensureCoordinatorWired() async {
        if lock.withLock({ isCoordinatorWired }) {
            return
        }
        await coordinator.setOnStateChange { [weak self] state, _ in
            self?.handleCoordinatorState(state)
        }
        lock.withLock {
            isCoordinatorWired = true
        }
    }

    private func handleCoordinatorState(_ state: SpeechSynthesisState) {
        let nowSpeaking: Bool
        switch state {
        case .preparing, .speaking, .paused:
            nowSpeaking = true
        case .idle, .stopping:
            nowSpeaking = false
        }

        let handler: (@MainActor @Sendable (Bool) -> Void)? = lock.withLock {
            guard speaking != nowSpeaking else { return nil }
            speaking = nowSpeaking
            return stateHandler
        }
        guard let handler else { return }
        Task { @MainActor in
            handler(nowSpeaking)
        }
    }
}
