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

/// Internal seam over `AVSpeechSynthesizer` so unit tests verify arbitration, preemption, and
/// route-change recovery deterministically without invoking AVFoundation audio hardware.
protocol SpeechOutputSynthesizing: AnyObject, Sendable {
    var onUtteranceCompleted: (@Sendable (ObjectIdentifier) -> Void)? { get set }
    func availableVoices() -> [SpeechVoiceDescriptor]
    @discardableResult
    func speak(_ text: String, configuration: SpeechOutputConfiguration) -> ObjectIdentifier
    func stopImmediately()
}

private final class LiveAVSpeechOutputSynthesizer: NSObject, SpeechOutputSynthesizing, AVSpeechSynthesizerDelegate, @unchecked Sendable {
    private let synthesizer = AVSpeechSynthesizer()
    private let lock = NSLock()
    private var completionHandler: (@Sendable (ObjectIdentifier) -> Void)?

    override init() {
        super.init()
        synthesizer.delegate = self
    }

    deinit {
        synthesizer.delegate = nil
        synthesizer.stopSpeaking(at: .immediate)
    }

    var onUtteranceCompleted: (@Sendable (ObjectIdentifier) -> Void)? {
        get { lock.withLock { completionHandler } }
        set { lock.withLock { completionHandler = newValue } }
    }

    func availableVoices() -> [SpeechVoiceDescriptor] {
        AVSpeechSynthesisVoice.speechVoices()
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
    func speak(_ text: String, configuration: SpeechOutputConfiguration) -> ObjectIdentifier {
        let utterance = AVSpeechUtterance(string: text)
        if let voiceID = configuration.voiceIdentifier,
           let voice = AVSpeechSynthesisVoice(identifier: voiceID) {
            utterance.voice = voice
        } else {
            utterance.voice = nil
        }
        utterance.rate = VoicePreferences.clampSpeechRate(configuration.rate)
        utterance.pitchMultiplier = VoicePreferences.clampSpeechPitch(configuration.pitch)
        utterance.volume = VoicePreferences.clampSpeechVolume(configuration.volume)
        let id = ObjectIdentifier(utterance)
        synthesizer.speak(utterance)
        return id
    }

    func stopImmediately() {
        synthesizer.stopSpeaking(at: .immediate)
    }

    func speechSynthesizer(
        _ synthesizer: AVSpeechSynthesizer,
        didFinish utterance: AVSpeechUtterance
    ) {
        onUtteranceCompleted?(ObjectIdentifier(utterance))
    }

    func speechSynthesizer(
        _ synthesizer: AVSpeechSynthesizer,
        didCancel utterance: AVSpeechUtterance
    ) {
        onUtteranceCompleted?(ObjectIdentifier(utterance))
    }
}

/// Strictly on-device speech synthesis service backed by `AVSpeechSynthesizer` (macOS 14+).
public final class AVSpeechOutputService: NSObject, SpeechSynthesizing, AVSpeechSynthesizerDelegate, @unchecked Sendable {
    private let synthesizer: any SpeechOutputSynthesizing
    private let audioArbitrator: VoiceAudioArbitrator
    private let lock = NSLock()
    private var playbackToken: UInt64 = 0
    private var speaking = false
    private var activeUtteranceID: ObjectIdentifier?
    private var activeRequest: (text: String, configuration: SpeechOutputConfiguration)?
    private var activeLease: VoiceAudioArbitrator.OutputLease?
    private var leaseAcquisitionTask: Task<Void, Never>?
    private var stateHandler: ((Bool) -> Void)?

    public convenience override init() {
        self.init(
            synthesizer: LiveAVSpeechOutputSynthesizer(),
            audioArbitrator: .shared
        )
    }

    init(
        synthesizer: any SpeechOutputSynthesizing,
        audioArbitrator: VoiceAudioArbitrator = .shared
    ) {
        self.synthesizer = synthesizer
        self.audioArbitrator = audioArbitrator
        super.init()
        self.synthesizer.onUtteranceCompleted = { [weak self] utteranceID in
            self?.completeUtterance(utteranceID)
        }
    }

    deinit {
        let (taskToCancel, leaseToRelease) = lock.withLock { () -> (Task<Void, Never>?, VoiceAudioArbitrator.OutputLease?) in
            let task = leaseAcquisitionTask
            let lease = activeLease
            leaseAcquisitionTask = nil
            activeLease = nil
            stateHandler = nil
            activeUtteranceID = nil
            activeRequest = nil
            speaking = false
            return (task, lease)
        }
        taskToCancel?.cancel()
        synthesizer.onUtteranceCompleted = nil
        synthesizer.stopImmediately()
        if let leaseToRelease {
            let arbitrator = audioArbitrator
            Task {
                await arbitrator.releaseOutputLease(leaseToRelease)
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
        synthesizer.availableVoices()
    }

    @discardableResult
    public func speak(_ text: String, configuration: SpeechOutputConfiguration) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }

        let (token, previousTask, needsStop, existingLease, handler) = lock.withLock {
            () -> (UInt64, Task<Void, Never>?, Bool, VoiceAudioArbitrator.OutputLease?, ((Bool) -> Void)?) in
            playbackToken &+= 1
            if playbackToken == 0 {
                playbackToken = 1
            }
            let currentToken = playbackToken
            let oldTask = leaseAcquisitionTask
            leaseAcquisitionTask = nil
            let wasActive = speaking || activeUtteranceID != nil
            activeUtteranceID = nil
            activeRequest = (trimmed, configuration)
            speaking = true
            return (currentToken, oldTask, wasActive, activeLease, stateHandler)
        }

        previousTask?.cancel()
        if needsStop {
            synthesizer.stopImmediately()
        }

        if existingLease != nil {
            let utteranceID = synthesizer.speak(trimmed, configuration: configuration)
            let stillCurrent = lock.withLock { () -> Bool in
                guard playbackToken == token else { return false }
                activeUtteranceID = utteranceID
                return true
            }
            if !stillCurrent {
                synthesizer.stopImmediately()
            }
            notifyStateChanged(true, handler: handler)
            return true
        }

        notifyStateChanged(true, handler: handler)

        let arbitrator = audioArbitrator
        let acquisitionTask = Task { [weak self] in
            do {
                let lease = try await arbitrator.acquireOutputLease(
                    label: "avSpeechOutputService",
                    onPreempt: { [weak self] in
                        await self?.handlePreemption()
                    },
                    onOutputRouteChange: { [weak self] route in
                        await self?.handleOutputRouteChange(route)
                    }
                )
                await self?.completeLeaseAcquisition(lease, for: token)
            } catch {
                self?.handleLeaseAcquisitionCancelled(for: token)
            }
        }
        let shouldCancel = lock.withLock { () -> Bool in
            if playbackToken == token {
                leaseAcquisitionTask = acquisitionTask
                return false
            }
            return true
        }
        if shouldCancel {
            acquisitionTask.cancel()
        }
        return true
    }

    public func stop() {
        let (wasSpeaking, handler, taskToCancel, leaseToRelease) = lock.withLock {
            () -> (Bool, ((Bool) -> Void)?, Task<Void, Never>?, VoiceAudioArbitrator.OutputLease?) in
            playbackToken &+= 1
            if playbackToken == 0 {
                playbackToken = 1
            }
            let previouslySpeaking = speaking
            let oldTask = leaseAcquisitionTask
            let lease = activeLease
            leaseAcquisitionTask = nil
            activeLease = nil
            activeUtteranceID = nil
            activeRequest = nil
            speaking = false
            return (previouslySpeaking, stateHandler, oldTask, lease)
        }
        taskToCancel?.cancel()
        synthesizer.stopImmediately()
        if let leaseToRelease {
            let arbitrator = audioArbitrator
            Task {
                await arbitrator.releaseOutputLease(leaseToRelease)
            }
        }
        if wasSpeaking {
            notifyStateChanged(false, handler: handler)
        }
    }

    // MARK: - AVSpeechSynthesizerDelegate

    public func speechSynthesizer(
        _ synthesizer: AVSpeechSynthesizer,
        didFinish utterance: AVSpeechUtterance
    ) {
        completeUtterance(ObjectIdentifier(utterance))
    }

    public func speechSynthesizer(
        _ synthesizer: AVSpeechSynthesizer,
        didCancel utterance: AVSpeechUtterance
    ) {
        completeUtterance(ObjectIdentifier(utterance))
    }

    // MARK: - Audio Arbitration & Route Recovery

    private func completeLeaseAcquisition(
        _ lease: VoiceAudioArbitrator.OutputLease,
        for token: UInt64
    ) async {
        let request: (text: String, configuration: SpeechOutputConfiguration)? = lock.withLock {
            guard playbackToken == token, let activeRequest else {
                return nil
            }
            leaseAcquisitionTask = nil
            activeLease = lease
            return activeRequest
        }
        guard let request else {
            await audioArbitrator.releaseOutputLease(lease)
            return
        }

        let utteranceID = synthesizer.speak(request.text, configuration: request.configuration)
        let stillCurrent = lock.withLock { () -> Bool in
            guard playbackToken == token else { return false }
            activeUtteranceID = utteranceID
            return true
        }
        if !stillCurrent {
            synthesizer.stopImmediately()
        }
    }

    private func handleLeaseAcquisitionCancelled(for token: UInt64) {
        let (wasSpeaking, handler) = lock.withLock { () -> (Bool, ((Bool) -> Void)?) in
            guard playbackToken == token else { return (false, nil) }
            let previouslySpeaking = speaking
            leaseAcquisitionTask = nil
            activeUtteranceID = nil
            activeRequest = nil
            speaking = false
            return (previouslySpeaking, stateHandler)
        }
        if wasSpeaking {
            notifyStateChanged(false, handler: handler)
        }
    }

    private func handlePreemption() async {
        let (wasSpeaking, handler, taskToCancel, leaseToRelease) = lock.withLock {
            () -> (Bool, ((Bool) -> Void)?, Task<Void, Never>?, VoiceAudioArbitrator.OutputLease?) in
            playbackToken &+= 1
            if playbackToken == 0 {
                playbackToken = 1
            }
            let previouslySpeaking = speaking
            let oldTask = leaseAcquisitionTask
            let lease = activeLease
            leaseAcquisitionTask = nil
            activeLease = nil
            activeUtteranceID = nil
            activeRequest = nil
            speaking = false
            return (previouslySpeaking, stateHandler, oldTask, lease)
        }
        taskToCancel?.cancel()
        synthesizer.stopImmediately()
        if let leaseToRelease {
            await audioArbitrator.releaseOutputLease(leaseToRelease)
        }
        if wasSpeaking {
            notifyStateChanged(false, handler: handler)
        }
    }

    private func handleOutputRouteChange(_ route: AudioDeviceRoute) async {
        guard route.deviceID != nil else {
            await handlePreemption()
            return
        }

        let restartPayload: (token: UInt64, request: (text: String, configuration: SpeechOutputConfiguration))? = lock.withLock {
            guard activeLease != nil, let request = activeRequest else { return nil }
            activeUtteranceID = nil
            return (playbackToken, request)
        }
        guard let restartPayload else { return }

        synthesizer.stopImmediately()
        let utteranceID = synthesizer.speak(
            restartPayload.request.text,
            configuration: restartPayload.request.configuration
        )
        let stillCurrent = lock.withLock { () -> Bool in
            guard playbackToken == restartPayload.token else { return false }
            activeUtteranceID = utteranceID
            return true
        }
        if !stillCurrent {
            synthesizer.stopImmediately()
        }
    }

    private func completeUtterance(_ utteranceID: ObjectIdentifier) {
        let (didEndActive, handler, leaseToRelease) = lock.withLock {
            () -> (Bool, ((Bool) -> Void)?, VoiceAudioArbitrator.OutputLease?) in
            guard activeUtteranceID == utteranceID else { return (false, nil, nil) }
            activeUtteranceID = nil
            activeRequest = nil
            speaking = false
            let lease = activeLease
            activeLease = nil
            return (true, stateHandler, lease)
        }
        if let leaseToRelease {
            let arbitrator = audioArbitrator
            Task {
                await arbitrator.releaseOutputLease(leaseToRelease)
            }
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
