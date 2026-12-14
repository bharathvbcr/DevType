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
    /// Returns `identifier` if it is permitted by `OnDeviceVoiceFilter` and present in `voices`;
    /// otherwise returns `nil` (System Default).
    func resolveVoiceIdentifier(
        _ identifier: String?,
        in voices: [SpeechVoiceDescriptor]
    ) -> String? {
        guard let raw = identifier?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty,
              OnDeviceVoiceFilter.isPermittedIdentifier(raw, privacyRoute: .onDeviceOnly),
              voices.contains(where: { $0.identifier == raw }) else {
            return nil
        }
        return raw
    }
}

/// Strictly on-device speech synthesis service backed by `SpeechSynthesisCoordinator` (macOS 14+).
public final class AVSpeechOutputService: SpeechSynthesizing, @unchecked Sendable {
    private let coordinator: SpeechSynthesisCoordinator
    private let availableVoicesProvider: @Sendable () -> [SynthesisVoiceCandidate]
    private let lock = NSLock()
    private var speaking = false
    private var activeRequestToken: UUID?
    private var activeGeneration: SessionGeneration?
    private var coordinatorObserverID: UUID?
    private var stateHandler: ((Bool) -> Void)?

    public init(
        coordinator: SpeechSynthesisCoordinator = .shared,
        availableVoicesProvider: @escaping @Sendable () -> [SynthesisVoiceCandidate] = {
            OnDeviceVoiceFilter.systemVoices()
        }
    ) {
        self.coordinator = coordinator
        self.availableVoicesProvider = availableVoicesProvider
    }

    deinit {
        let (wasSpeaking, observerID, generation) = lock.withLock { () -> (Bool, UUID?, SessionGeneration?) in
            let active = speaking
            let id = coordinatorObserverID
            let ownGeneration = activeGeneration
            stateHandler = nil
            activeRequestToken = nil
            activeGeneration = nil
            speaking = false
            coordinatorObserverID = nil
            return (active, id, ownGeneration)
        }
        let coordinator = self.coordinator
        if wasSpeaking || observerID != nil {
            Task {
                if let observerID {
                    await coordinator.removeStateChangeObserver(observerID)
                }
                if wasSpeaking, let generation {
                    await coordinator.stop(ifCurrentGeneration: generation)
                }
            }
        }
    }

    public var isSpeaking: Bool {
        lock.withLock { speaking }
    }

    public var onSpeakingStateChanged: ((Bool) -> Void)? {
        get { lock.withLock { stateHandler } }
        set { lock.withLock { stateHandler = newValue } }
    }

    public func availableVoices() -> [SpeechVoiceDescriptor] {
        OnDeviceVoiceFilter.admittedVoices(from: availableVoicesProvider())
            .map { voice in
                SpeechVoiceDescriptor(
                    identifier: voice.identifier,
                    name: voice.name,
                    language: voice.language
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

        let (requestToken, handler) = lock.withLock { () -> (UUID, ((Bool) -> Void)?) in
            let token = UUID()
            activeRequestToken = token
            activeGeneration = nil
            speaking = true
            return (token, stateHandler)
        }

        notifyStateChanged(true, handler: handler)

        let coordinator = self.coordinator
        let rate = VoicePreferences.clampSpeechRate(configuration.rate)
        let pitch = VoicePreferences.clampSpeechPitch(configuration.pitch)
        let volume = VoicePreferences.clampSpeechVolume(configuration.volume)
        let voiceIdentifier = configuration.voiceIdentifier

        Task { [weak self] in
            guard let self else { return }
            await self.ensureObserverRegistered()
            do {
                let generation = try await coordinator.speak(
                    trimmed,
                    voiceIdentifier: voiceIdentifier,
                    rate: rate,
                    pitchMultiplier: pitch,
                    volume: volume,
                    privacyRoute: .onDeviceOnly
                )
                let stillRequested = self.lock.withLock { () -> Bool in
                    guard self.activeRequestToken == requestToken else { return false }
                    self.activeGeneration = generation
                    return true
                }
                if !stillRequested {
                    // stop() ran before this request's generation was known; stop only that
                    // generation, never one another surface has started since.
                    await coordinator.stop(ifCurrentGeneration: generation)
                }
            } catch {
                let (shouldNotify, failHandler) = self.lock.withLock { () -> (Bool, ((Bool) -> Void)?) in
                    guard self.activeRequestToken == requestToken else { return (false, nil) }
                    self.activeRequestToken = nil
                    self.activeGeneration = nil
                    let wasSpeaking = self.speaking
                    self.speaking = false
                    return (wasSpeaking, self.stateHandler)
                }
                if shouldNotify {
                    self.notifyStateChanged(false, handler: failHandler)
                }
            }
        }
        return true
    }

    /// Stops this service's own utterance. The coordinator is shared with live speech, so only the
    /// generation this service started is stopped; when that generation is not known yet, the
    /// pending speak request stops it as soon as it resolves.
    public func stop() {
        let (wasSpeaking, generation, handler) = lock.withLock { () -> (Bool, SessionGeneration?, ((Bool) -> Void)?) in
            let previouslySpeaking = speaking
            let ownGeneration = activeGeneration
            activeRequestToken = nil
            activeGeneration = nil
            speaking = false
            return (previouslySpeaking, ownGeneration, stateHandler)
        }
        if wasSpeaking {
            if let generation {
                let coordinator = self.coordinator
                Task {
                    await coordinator.stop(ifCurrentGeneration: generation)
                }
            }
            notifyStateChanged(false, handler: handler)
        }
    }

    // MARK: - Coordinator Observation

    private func ensureObserverRegistered() async {
        let alreadyRegistered = lock.withLock { coordinatorObserverID != nil }
        guard !alreadyRegistered else { return }

        let observerID = await coordinator.addStateChangeObserver { [weak self] state, _ in
            self?.handleCoordinatorState(state)
        }
        let redundantID = lock.withLock { () -> UUID? in
            if coordinatorObserverID == nil {
                coordinatorObserverID = observerID
                return nil
            }
            return observerID
        }
        if let redundantID {
            await coordinator.removeStateChangeObserver(redundantID)
        }
    }

    private func handleCoordinatorState(_ state: SpeechSynthesisState) {
        guard case .idle = state else { return }
        let (didEndActive, handler) = lock.withLock { () -> (Bool, ((Bool) -> Void)?) in
            guard speaking else { return (false, nil) }
            activeRequestToken = nil
            activeGeneration = nil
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