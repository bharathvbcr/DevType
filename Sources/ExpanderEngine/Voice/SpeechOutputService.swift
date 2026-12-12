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

/// Strictly on-device speech synthesis service routing previews through `SpeechSynthesisCoordinator`
/// so preferences voice previews inherit half-duplex `VoiceAudioArbitrator` leases, Core Audio
/// output route recovery, and content-free diagnostics.
public final class AVSpeechOutputService: SpeechSynthesizing, @unchecked Sendable {
    private let coordinator: SpeechSynthesisCoordinator
    private let voicesProvider: @Sendable () -> [SpeechVoiceDescriptor]
    private let lock = NSLock()
    private var speaking = false
    private var requestID: UInt64 = 0
    private var activeGeneration: SessionGeneration?
    private var activeTask: Task<Void, Never>?
    private var stateHandler: ((Bool) -> Void)?
    private var observerToken: UUID?

    public init(
        coordinator: SpeechSynthesisCoordinator = .shared,
        voicesProvider: @escaping @Sendable () -> [SpeechVoiceDescriptor] = {
            AVSpeechOutputService.defaultAvailableVoices()
        }
    ) {
        self.coordinator = coordinator
        self.voicesProvider = voicesProvider
    }

    deinit {
        let (task, token, wasSpeaking) = lock.withLock { () -> (Task<Void, Never>?, UUID?, Bool) in
            let currentTask = activeTask
            let currentToken = observerToken
            let previouslySpeaking = speaking
            activeTask = nil
            observerToken = nil
            stateHandler = nil
            activeGeneration = nil
            speaking = false
            return (currentTask, currentToken, previouslySpeaking)
        }
        task?.cancel()
        if let token {
            let coordinator = self.coordinator
            Task {
                await coordinator.removeStateObserver(token)
            }
        }
        if wasSpeaking {
            let coordinator = self.coordinator
            Task {
                await coordinator.stop()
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
        voicesProvider()
    }

    @discardableResult
    public func speak(_ text: String, configuration: SpeechOutputConfiguration) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }

        let (previousTask, currentRequestID, handler) = lock.withLock { () -> (Task<Void, Never>?, UInt64, ((Bool) -> Void)?) in
            let oldTask = activeTask
            requestID &+= 1
            activeGeneration = nil
            speaking = true
            return (oldTask, requestID, stateHandler)
        }
        previousTask?.cancel()
        notifyStateChanged(true, handler: handler)

        let rate = VoicePreferences.clampSpeechRate(configuration.rate)
        let pitch = VoicePreferences.clampSpeechPitch(configuration.pitch)
        let volume = VoicePreferences.clampSpeechVolume(configuration.volume)
        let voiceIdentifier = configuration.voiceIdentifier

        let task = Task { [weak self, coordinator] in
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
                let coordinatorState = await coordinator.currentState
                let endedHandler = self.lock.withLock { () -> ((Bool) -> Void)? in
                    guard self.requestID == currentRequestID, self.speaking else { return nil }
                    if coordinatorState.isActive && coordinatorState.generation == generation {
                        self.activeGeneration = generation
                        return nil
                    }
                    self.activeGeneration = nil
                    self.speaking = false
                    return self.stateHandler
                }
                if let endedHandler {
                    self.notifyStateChanged(false, handler: endedHandler)
                }
            } catch {
                let failedHandler = self.lock.withLock { () -> ((Bool) -> Void)? in
                    guard self.requestID == currentRequestID, self.speaking else { return nil }
                    self.activeGeneration = nil
                    self.speaking = false
                    return self.stateHandler
                }
                if let failedHandler {
                    self.notifyStateChanged(false, handler: failedHandler)
                }
            }
        }

        lock.withLock {
            if requestID == currentRequestID {
                activeTask = task
            } else {
                task.cancel()
            }
        }
        return true
    }

    public func stop() {
        let (task, wasSpeaking, handler) = lock.withLock { () -> (Task<Void, Never>?, Bool, ((Bool) -> Void)?) in
            let currentTask = activeTask
            let previouslySpeaking = speaking
            requestID &+= 1
            activeTask = nil
            activeGeneration = nil
            speaking = false
            return (currentTask, previouslySpeaking, stateHandler)
        }
        task?.cancel()
        let coordinator = self.coordinator
        Task {
            await coordinator.stop()
        }
        if wasSpeaking {
            notifyStateChanged(false, handler: handler)
        }
    }

    // MARK: - Private Helpers

    private static func defaultAvailableVoices() -> [SpeechVoiceDescriptor] {
        OnDeviceVoiceFilter.systemVoices(privacyRoute: .onDeviceOnly)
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

    private func ensureObserverRegistered() async {
        let alreadyRegistered = lock.withLock { observerToken != nil }
        guard !alreadyRegistered else { return }
        let token = await coordinator.addStateObserver { [weak self] state, _ in
            self?.handleCoordinatorState(state)
        }
        let duplicate = lock.withLock { () -> UUID? in
            if observerToken == nil {
                observerToken = token
                return nil
            }
            return token
        }
        if let duplicate {
            await coordinator.removeStateObserver(duplicate)
        }
    }

    private func handleCoordinatorState(_ state: SpeechSynthesisState) {
        let handlerToNotify: ((Bool) -> Void)? = lock.withLock {
            guard speaking, let trackedGeneration = activeGeneration else { return nil }
            switch state {
            case .idle:
                activeGeneration = nil
                speaking = false
                return stateHandler
            case .speaking(let gen, _), .paused(let gen, _), .preparing(let gen), .stopping(let gen):
                if gen != trackedGeneration {
                    // Track route-recovery generation updates while keeping active status,
                    // or end if another surface superseded this preview.
                    activeGeneration = gen
                }
                return nil
            }
        }
        if let handlerToNotify {
            notifyStateChanged(false, handler: handlerToNotify)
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
