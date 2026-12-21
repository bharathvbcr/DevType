import Foundation

/// Descriptor for an installed local macOS speech synthesis voice.
public struct SpeechVoiceDescriptor: Equatable, Hashable, Sendable {
    public let identifier: String
    public let name: String
    public let language: String
    public let quality: Int
    public let isNoveltyVoice: Bool

    public init(
        identifier: String,
        name: String,
        language: String,
        quality: Int = 1,
        isNoveltyVoice: Bool = false
    ) {
        self.identifier = identifier
        self.name = name
        self.language = language
        self.quality = quality
        self.isNoveltyVoice = isNoveltyVoice
    }

    public init(candidate: SynthesisVoiceCandidate) {
        self.identifier = candidate.identifier
        self.name = candidate.name
        self.language = candidate.language
        self.quality = candidate.quality
        self.isNoveltyVoice = candidate.isNoveltyVoice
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
            isThirdPartyAudioUnitExtension: !identifier.hasPrefix(OnDeviceVoiceFilter.appleVoicePrefix),
            isNoveltyVoice: isNoveltyVoice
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

    /// Computes display names for a batch of voices, appending a short distinguishing segment from
    /// `identifier` only when two or more distinct voices share the same base `displayName`.
    public static func disambiguatedDisplayNames(
        for descriptors: [SpeechVoiceDescriptor],
        localization: LocalizationManager = .shared
    ) -> [String: String] {
        var baseNamesByID: [String: String] = [:]
        var identifiersByBaseName: [String: [String]] = [:]

        for descriptor in descriptors {
            let baseName = descriptor.displayName(localization: localization)
            baseNamesByID[descriptor.identifier] = baseName
            identifiersByBaseName[baseName, default: []].append(descriptor.identifier)
        }

        var result: [String: String] = [:]
        result.reserveCapacity(baseNamesByID.count)

        for (baseName, identifiers) in identifiersByBaseName {
            let uniqueIdentifiers = Set(identifiers)
            if uniqueIdentifiers.count <= 1 {
                for identifier in uniqueIdentifiers {
                    result[identifier] = baseName
                }
                continue
            }

            let suffixes = disambiguators(for: Array(uniqueIdentifiers))
            for identifier in uniqueIdentifiers {
                let disambiguator = suffixes[identifier] ?? identifier
                result[identifier] = "\(baseName) [\(disambiguator)]"
            }
        }

        return result
    }

    private static func identifierSuffix(for identifier: String) -> String {
        if identifier.hasPrefix(OnDeviceVoiceFilter.appleVoicePrefix) {
            let suffix = String(identifier.dropFirst(OnDeviceVoiceFilter.appleVoicePrefix.count))
            if !suffix.isEmpty {
                return suffix
            }
        }
        return identifier
    }

    private static func disambiguators(for uniqueIdentifiers: [String]) -> [String: String] {
        var componentsByID: [String: [Substring]] = [:]
        var maxDepth = 1

        for identifier in uniqueIdentifiers {
            let suffix = identifierSuffix(for: identifier)
            let parts = suffix.split(separator: ".", omittingEmptySubsequences: false)
            componentsByID[identifier] = parts
            if parts.count > maxDepth {
                maxDepth = parts.count
            }
        }

        var resolved: [String: String] = [:]
        var remaining = uniqueIdentifiers

        for depth in 1...maxDepth {
            guard !remaining.isEmpty else { break }
            var candidatesByID: [String: String] = [:]
            var counts: [String: Int] = [:]

            for identifier in remaining {
                let parts = componentsByID[identifier] ?? []
                let candidate = parts.prefix(depth).joined(separator: ".")
                candidatesByID[identifier] = candidate
                counts[candidate, default: 0] += 1
            }

            var nextRemaining: [String] = []
            for identifier in remaining {
                let candidate = candidatesByID[identifier] ?? ""
                if !candidate.isEmpty, counts[candidate] == 1 {
                    resolved[identifier] = candidate
                } else {
                    nextRemaining.append(identifier)
                }
            }
            remaining = nextRemaining
        }

        for identifier in remaining {
            resolved[identifier] = identifier
        }

        return resolved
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
            voiceIdentifier: VoicePreferences.effectiveSpeechVoiceIdentifier,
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
    var onLifecycleStateChanged: ((SpeechUtteranceLifecycleState) -> Void)? { get set }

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

/// Ownership handle for a single logical utterance submitted directly to `SpeechSynthesisCoordinator`.
///
/// Carries its own lifecycle state (`.pending`, `.speaking`, `.paused`, `.finished`, `.preempted`,
/// `.failed`) and scoped `stop()` that never cancels unrelated playback. Safe to cancel from `deinit`
/// and holds no strong reference to the coordinator.
public final class SpeechUtteranceHandle: @unchecked Sendable {
    public let id: UUID

    private let lock = UnfairLock()
    private weak var coordinator: SpeechSynthesisCoordinator?
    private var currentState: SpeechUtteranceLifecycleState = .pending
    private var stopRequested = false
    private var observers: [UUID: (SpeechUtteranceLifecycleState) -> Void] = [:]

    public init(
        id: UUID = UUID(),
        coordinator: SpeechSynthesisCoordinator?
    ) {
        self.id = id
        self.coordinator = coordinator
    }

    public var state: SpeechUtteranceLifecycleState {
        lock.withLock { currentState }
    }

    public var isActive: Bool {
        lock.withLock { currentState.isActive }
    }

    var isStopRequested: Bool {
        lock.withLock { stopRequested }
    }

    @discardableResult
    public func addStateObserver(_ observer: @escaping (SpeechUtteranceLifecycleState) -> Void) -> UUID {
        let token = UUID()
        let terminalState = lock.withLock { () -> SpeechUtteranceLifecycleState? in
            if currentState.isTerminal {
                return currentState
            }
            observers[token] = observer
            return nil
        }
        if let terminalState {
            notify(terminalState, to: [observer])
        }
        return token
    }

    public func removeStateObserver(_ token: UUID) {
        lock.withLock {
            observers.removeValue(forKey: token)
        }
    }

    /// Stops playback only if this handle's utterance is still active on the coordinator.
    /// Safe to invoke multiple times or from `deinit`.
    public func stop() {
        let (targetCoordinator, recipients) = lock.withLock {
            () -> (SpeechSynthesisCoordinator?, [(SpeechUtteranceLifecycleState) -> Void]?) in
            guard !currentState.isTerminal else { return (nil, nil) }
            stopRequested = true
            currentState = .finished
            let currentObservers = Array(observers.values)
            observers.removeAll()
            let coord = coordinator
            coordinator = nil
            return (coord, currentObservers)
        }
        if let recipients {
            notify(.finished, to: recipients)
        }
        if let targetCoordinator {
            let utteranceID = id
            Task {
                await targetCoordinator.removeUtteranceObserver(for: utteranceID)
                _ = await targetCoordinator.stop(utteranceID: utteranceID)
            }
        }
    }

    @discardableResult
    func transition(to newState: SpeechUtteranceLifecycleState) -> Bool {
        let recipients = lock.withLock { () -> [(SpeechUtteranceLifecycleState) -> Void]? in
            guard !currentState.isTerminal, currentState != newState else {
                return nil
            }
            currentState = newState
            let currentObservers = Array(observers.values)
            if newState.isTerminal {
                observers.removeAll()
                coordinator = nil
            }
            return currentObservers
        }
        guard let recipients else { return false }
        notify(newState, to: recipients)
        return true
    }

    private func notify(
        _ state: SpeechUtteranceLifecycleState,
        to recipients: [(SpeechUtteranceLifecycleState) -> Void]
    ) {
        guard !recipients.isEmpty else { return }
        if Thread.isMainThread {
            for observer in recipients {
                observer(state)
            }
        } else {
            DispatchQueue.main.async {
                for observer in recipients {
                    observer(state)
                }
            }
        }
    }
}

/// Strictly on-device speech synthesis service backed by `SpeechSynthesisCoordinator` (macOS 14+).
public final class AVSpeechOutputService: SpeechSynthesizing, @unchecked Sendable {
    private let coordinator: SpeechSynthesisCoordinator
    private let availableVoicesProvider: @Sendable () -> [SynthesisVoiceCandidate]
    private let lock = UnfairLock()
    private var activeHandle: SpeechUtteranceHandle?
    private var handleObserverToken: UUID?
    private var activeStartupTask: Task<Void, Never>?
    private var stateHandler: ((Bool) -> Void)?
    private var lifecycleStateHandler: ((SpeechUtteranceLifecycleState) -> Void)?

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
        let (handle, token, startupTask) = lock.withLock {
            () -> (SpeechUtteranceHandle?, UUID?, Task<Void, Never>?) in
            let existingHandle = activeHandle
            let existingToken = handleObserverToken
            let existingTask = activeStartupTask
            activeHandle = nil
            handleObserverToken = nil
            activeStartupTask = nil
            stateHandler = nil
            lifecycleStateHandler = nil
            return (existingHandle, existingToken, existingTask)
        }
        startupTask?.cancel()
        if let handle {
            if let token {
                handle.removeStateObserver(token)
            }
            handle.stop()
        }
    }

    public var isSpeaking: Bool {
        lock.withLock { activeHandle?.isActive ?? false }
    }

    public var onSpeakingStateChanged: ((Bool) -> Void)? {
        get { lock.withLock { stateHandler } }
        set { lock.withLock { stateHandler = newValue } }
    }

    public var onLifecycleStateChanged: ((SpeechUtteranceLifecycleState) -> Void)? {
        get { lock.withLock { lifecycleStateHandler } }
        set { lock.withLock { lifecycleStateHandler = newValue } }
    }

    public func availableVoices() -> [SpeechVoiceDescriptor] {
        VoiceResolutionPolicy.shared.rankedDescriptors(from: availableVoicesProvider())
    }

    @discardableResult
    public func speak(_ text: String, configuration: SpeechOutputConfiguration) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }

        let handle = SpeechUtteranceHandle(coordinator: coordinator)
        let (previousHandle, previousToken, previousTask, handler, lifecycleHandler) = lock.withLock {
            () -> (
                SpeechUtteranceHandle?,
                UUID?,
                Task<Void, Never>?,
                ((Bool) -> Void)?,
                ((SpeechUtteranceLifecycleState) -> Void)?
            ) in
            let oldHandle = activeHandle
            let oldToken = handleObserverToken
            let oldTask = activeStartupTask
            activeHandle = handle
            handleObserverToken = nil
            activeStartupTask = nil
            return (oldHandle, oldToken, oldTask, stateHandler, lifecycleStateHandler)
        }
        previousTask?.cancel()
        if let previousHandle {
            if let previousToken {
                previousHandle.removeStateObserver(previousToken)
            }
            previousHandle.stop()
        }

        notifyStateChanged(true, handler: handler)
        notifyLifecycleStateChanged(.pending, handler: lifecycleHandler)

        let observerToken = handle.addStateObserver { [weak self, weak handle] state in
            guard let self, let handle else { return }
            let (isCurrentHandle, endHandler, transitionLifecycleHandler) = self.lock.withLock {
                () -> (Bool, ((Bool) -> Void)?, ((SpeechUtteranceLifecycleState) -> Void)?) in
                guard self.activeHandle === handle else { return (false, nil, nil) }
                if state.isTerminal {
                    self.activeHandle = nil
                    self.handleObserverToken = nil
                    self.activeStartupTask = nil
                }
                return (true, self.stateHandler, self.lifecycleStateHandler)
            }
            guard isCurrentHandle else { return }
            if state.isTerminal {
                self.notifyStateChanged(false, handler: endHandler)
            }
            self.notifyLifecycleStateChanged(state, handler: transitionLifecycleHandler)
        }
        let shouldRemoveObserver = lock.withLock { () -> Bool in
            if activeHandle === handle {
                handleObserverToken = observerToken
                return false
            }
            return true
        }
        if shouldRemoveObserver {
            handle.removeStateObserver(observerToken)
        }

        let coordinator = self.coordinator
        let rate = VoicePreferences.clampSpeechRate(configuration.rate)
        let pitch = VoicePreferences.clampSpeechPitch(configuration.pitch)
        let volume = VoicePreferences.clampSpeechVolume(configuration.volume)
        let voiceIdentifier = configuration.voiceIdentifier

        let startupTask = Task { [weak self] in
            let isStillCurrent = { () -> Bool in
                guard let self else { return false }
                return self.lock.withLock { self.activeHandle === handle }
            }
            guard !Task.isCancelled, !handle.isStopRequested, isStillCurrent() else { return }
            await coordinator.registerUtteranceObserver(for: handle.id) { [weak handle] playbackState in
                handle?.transition(to: playbackState)
            }
            if Task.isCancelled || handle.isStopRequested || !isStillCurrent() {
                await coordinator.removeUtteranceObserver(for: handle.id)
                return
            }
            do {
                _ = try await coordinator.speak(
                    trimmed,
                    voiceIdentifier: voiceIdentifier,
                    rate: rate,
                    pitchMultiplier: pitch,
                    volume: volume,
                    privacyRoute: .onDeviceOnly,
                    utteranceID: handle.id
                )
                if Task.isCancelled || handle.isStopRequested || !isStillCurrent() {
                    await coordinator.removeUtteranceObserver(for: handle.id)
                    _ = await coordinator.stop(utteranceID: handle.id)
                }
            } catch is CancellationError {
                handle.transition(to: handle.isStopRequested ? .finished : .preempted)
            } catch let failure as SpeechSynthesisFailure {
                handle.transition(to: .failed(failure))
            } catch {
                handle.transition(to: .failed(.synthesizerUnavailable))
            }
        }
        let shouldCancelStartupTask = lock.withLock { () -> Bool in
            if activeHandle === handle {
                activeStartupTask = startupTask
                return false
            }
            return true
        }
        if shouldCancelStartupTask {
            startupTask.cancel()
        }
        return true
    }

    /// Stops only this service's active utterance handle. Never stops unrelated playback.
    public func stop() {
        let (handle, token, startupTask, handler, lifecycleHandler) = lock.withLock {
            () -> (
                SpeechUtteranceHandle?,
                UUID?,
                Task<Void, Never>?,
                ((Bool) -> Void)?,
                ((SpeechUtteranceLifecycleState) -> Void)?
            ) in
            let existingHandle = activeHandle
            let existingToken = handleObserverToken
            let existingTask = activeStartupTask
            activeHandle = nil
            handleObserverToken = nil
            activeStartupTask = nil
            return (existingHandle, existingToken, existingTask, stateHandler, lifecycleStateHandler)
        }
        startupTask?.cancel()
        guard let handle else { return }
        if let token {
            handle.removeStateObserver(token)
        }
        handle.stop()
        notifyStateChanged(false, handler: handler)
        notifyLifecycleStateChanged(.finished, handler: lifecycleHandler)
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

    private func notifyLifecycleStateChanged(
        _ state: SpeechUtteranceLifecycleState,
        handler: ((SpeechUtteranceLifecycleState) -> Void)?
    ) {
        guard let handler else { return }
        if Thread.isMainThread {
            handler(state)
        } else {
            DispatchQueue.main.async {
                handler(state)
            }
        }
    }
}
