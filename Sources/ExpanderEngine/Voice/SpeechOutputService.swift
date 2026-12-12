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

/// Strictly on-device speech synthesis adapter delegating to `SpeechSynthesisCoordinator`
/// and filtering voices through `OnDeviceVoiceFilter`.
public final class AVSpeechOutputService: SpeechSynthesizing, @unchecked Sendable {
    private let coordinator: SpeechSynthesisCoordinator
    private let voicesProvider: @Sendable () -> [SynthesisVoiceCandidate]
    private let ownerID = UUID()
    private let lock = NSLock()
    private var speaking = false
    private var requestGeneration: UInt64 = 0
    private var activeCoordinatorGeneration: SessionGeneration?
    private var isObserverRegistered = false
    private var observerToken: UUID?
    private var speakTask: Task<Void, Never>?
    private var stateHandler: ((Bool) -> Void)?

    public convenience init() {
        self.init(
            coordinator: .shared,
            voicesProvider: { OnDeviceVoiceFilter.systemVoices(privacyRoute: .onDeviceOnly) }
        )
    }

    public init(
        coordinator: SpeechSynthesisCoordinator,
        voicesProvider: @escaping @Sendable () -> [SynthesisVoiceCandidate] = {
            OnDeviceVoiceFilter.systemVoices(privacyRoute: .onDeviceOnly)
        }
    ) {
        self.coordinator = coordinator
        self.voicesProvider = voicesProvider
    }

    deinit {
        let (token, task) = lock.withLock { () -> (UUID?, Task<Void, Never>?) in
            requestGeneration &+= 1
            stateHandler = nil
            activeCoordinatorGeneration = nil
            speaking = false
            let currentToken = observerToken
            observerToken = nil
            let currentTask = speakTask
            speakTask = nil
            return (currentToken, currentTask)
        }
        task?.cancel()
        let coordinator = self.coordinator
        let ownerID = self.ownerID
        Task {
            if let token {
                await coordinator.removeStateObserver(token)
            }
            await coordinator.stop(ifOwnedBy: ownerID)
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
        OnDeviceVoiceFilter.admittedVoices(
            from: voicesProvider(),
            privacyRoute: .onDeviceOnly
        )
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

        let (myRequest, previousTask, handler) = lock.withLock { () -> (UInt64, Task<Void, Never>?, ((Bool) -> Void)?) in
            requestGeneration &+= 1
            let currentRequest = requestGeneration
            let previous = speakTask
            speakTask = nil
            activeCoordinatorGeneration = nil
            speaking = true
            return (currentRequest, previous, stateHandler)
        }
        previousTask?.cancel()
        notifyStateChanged(true, handler: handler)

        let rate = VoicePreferences.clampSpeechRate(configuration.rate)
        let pitch = VoicePreferences.clampSpeechPitch(configuration.pitch)
        let volume = VoicePreferences.clampSpeechVolume(configuration.volume)
        let voiceIdentifier = configuration.voiceIdentifier

        let task = Task { [weak self] in
            guard let self else { return }
            await self.ensureObserverRegistered()
            guard self.isCurrentRequest(myRequest), !Task.isCancelled else { return }
            do {
                _ = try await self.coordinator.speak(
                    trimmed,
                    voiceIdentifier: voiceIdentifier,
                    rate: rate,
                    pitchMultiplier: pitch,
                    volume: volume,
                    privacyRoute: .onDeviceOnly,
                    ownerID: self.ownerID
                )
                if !self.isCurrentRequest(myRequest) || Task.isCancelled {
                    await self.coordinator.stop(ifOwnedBy: self.ownerID)
                }
            } catch {
                self.markStoppedIfCurrent(requestGeneration: myRequest)
            }
        }

        let shouldCancel = lock.withLock { () -> Bool in
            guard requestGeneration == myRequest else { return true }
            speakTask = task
            return false
        }
        if shouldCancel {
            task.cancel()
        }
        return true
    }

    public func stop() {
        let (wasSpeaking, previousTask, handler) = lock.withLock { () -> (Bool, Task<Void, Never>?, ((Bool) -> Void)?) in
            requestGeneration &+= 1
            let previouslySpeaking = speaking
            let previous = speakTask
            speakTask = nil
            activeCoordinatorGeneration = nil
            speaking = false
            return (previouslySpeaking, previous, stateHandler)
        }
        previousTask?.cancel()
        let coordinator = self.coordinator
        let ownerID = self.ownerID
        Task {
            await coordinator.stop(ifOwnedBy: ownerID)
        }
        if wasSpeaking {
            notifyStateChanged(false, handler: handler)
        }
    }

    // MARK: - Coordinator observation

    private func ensureObserverRegistered() async {
        let shouldRegister = lock.withLock { () -> Bool in
            guard !isObserverRegistered else { return false }
            isObserverRegistered = true
            return true
        }
        guard shouldRegister else { return }

        let token = await coordinator.addStateObserver { [weak self] state, _, eventOwnerID in
            self?.handleCoordinatorState(state, ownerID: eventOwnerID)
        }
        lock.withLock {
            observerToken = token
        }
    }

    private func isCurrentRequest(_ candidate: UInt64) -> Bool {
        lock.withLock { requestGeneration == candidate }
    }

    private func markStoppedIfCurrent(requestGeneration candidate: UInt64) {
        let (didChange, handler) = lock.withLock { () -> (Bool, ((Bool) -> Void)?) in
            guard requestGeneration == candidate else { return (false, nil) }
            let wasSpeaking = speaking
            activeCoordinatorGeneration = nil
            speaking = false
            return (wasSpeaking, stateHandler)
        }
        if didChange {
            notifyStateChanged(false, handler: handler)
        }
    }

    private func handleCoordinatorState(_ state: SpeechSynthesisState, ownerID eventOwnerID: UUID?) {
        if eventOwnerID == ownerID {
            switch state {
            case .preparing(let generation),
                 .speaking(let generation, _),
                 .paused(let generation, _):
                let (didChange, handler) = lock.withLock { () -> (Bool, ((Bool) -> Void)?) in
                    activeCoordinatorGeneration = generation
                    let wasSpeaking = speaking
                    speaking = true
                    return (!wasSpeaking, stateHandler)
                }
                if didChange {
                    notifyStateChanged(true, handler: handler)
                }
            case .stopping:
                break
            case .idle:
                let (didEnd, handler) = lock.withLock { () -> (Bool, ((Bool) -> Void)?) in
                    guard activeCoordinatorGeneration != nil else { return (false, nil) }
                    activeCoordinatorGeneration = nil
                    let wasSpeaking = speaking
                    speaking = false
                    return (wasSpeaking, stateHandler)
                }
                if didEnd {
                    notifyStateChanged(false, handler: handler)
                }
            }
            return
        }

        // Another owner preempted our preview or the coordinator transitioned to `.idle`.
        let (didEnd, handler) = lock.withLock { () -> (Bool, ((Bool) -> Void)?) in
            guard activeCoordinatorGeneration != nil else { return (false, nil) }
            activeCoordinatorGeneration = nil
            let wasSpeaking = speaking
            speaking = false
            return (wasSpeaking, stateHandler)
        }
        if didEnd {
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
