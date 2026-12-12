import ExpanderEngine
import Foundation

/// Adapts `VoiceSpeechController` and `SpeechSynthesisCoordinator` to the `SpeechSynthesizing`
/// interface used by Voice Preferences so inline voice previews share the single app-wide
/// `AVSpeechSynthesizer` instance, obey `OnDeviceVoiceFilter`, stop active trigger playback,
/// yield to dictation handoff, and never pop `VoiceHUDPanel` over the Preferences window.
final class VoiceSpeechPreviewService: SpeechSynthesizing {
    private let controller: VoiceSpeechController
    private let coordinator: SpeechSynthesisCoordinator
    private let lock = UnfairLock()
    private var observerToken: UUID?
    private var previewSessionID: UUID?
    private var previewActive = false
    private var stateHandler: ((Bool) -> Void)?

    init(
        controller: VoiceSpeechController = .shared,
        coordinator: SpeechSynthesisCoordinator = .shared
    ) {
        self.controller = controller
        self.coordinator = coordinator
        self.observerToken = controller.addStateObserver { [weak self] isSpeaking in
            guard let self, !isSpeaking else { return }
            self.finishPreviewIfNeeded()
        }
    }

    deinit {
        if let observerToken {
            controller.removeStateObserver(observerToken)
        }
        let shouldStop = lock.withLock { () -> Bool in
            let wasActive = previewActive
            previewActive = false
            previewSessionID = nil
            stateHandler = nil
            return wasActive
        }
        if shouldStop {
            controller.stop()
        }
    }

    var isSpeaking: Bool {
        lock.withLock { previewActive }
    }

    var onSpeakingStateChanged: ((Bool) -> Void)? {
        get { lock.withLock { stateHandler } }
        set { lock.withLock { stateHandler = newValue } }
    }

    func availableVoices() -> [SpeechVoiceDescriptor] {
        coordinator.availableVoices(privacyRoute: .onDeviceOnly)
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
    func speak(_ text: String, configuration: SpeechOutputConfiguration) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }

        let sessionID = UUID()
        let handler = lock.withLock { () -> ((Bool) -> Void)? in
            previewSessionID = sessionID
            previewActive = true
            return stateHandler
        }

        let speakTask = controller.speak(
            trimmed,
            voiceIdentifier: configuration.voiceIdentifier,
            rate: configuration.rate,
            pitchMultiplier: configuration.pitch,
            volume: configuration.volume,
            presentHUD: false
        )
        notifyStateChanged(true, handler: handler)

        Task { @MainActor [weak self] in
            await speakTask.value
            guard let self else { return }
            let isStillCurrentSession = self.lock.withLock {
                self.previewActive && self.previewSessionID == sessionID
            }
            if isStillCurrentSession, !self.controller.isSpeaking {
                self.finishPreviewIfNeeded()
            }
        }
        return true
    }

    func stop() {
        let (wasActive, handler) = lock.withLock { () -> (Bool, ((Bool) -> Void)?) in
            let active = previewActive
            previewActive = false
            previewSessionID = nil
            return (active, stateHandler)
        }
        guard wasActive else { return }
        controller.stop()
        notifyStateChanged(false, handler: handler)
    }

    private func finishPreviewIfNeeded() {
        let (wasActive, handler) = lock.withLock { () -> (Bool, ((Bool) -> Void)?) in
            guard previewActive else { return (false, nil) }
            previewActive = false
            previewSessionID = nil
            return (true, stateHandler)
        }
        if wasActive {
            notifyStateChanged(false, handler: handler)
        }
    }

    private func notifyStateChanged(_ speaking: Bool, handler: ((Bool) -> Void)?) {
        guard let handler else { return }
        if Thread.isMainThread {
            handler(speaking)
        } else {
            DispatchQueue.main.async {
                handler(speaking)
            }
        }
    }
}
