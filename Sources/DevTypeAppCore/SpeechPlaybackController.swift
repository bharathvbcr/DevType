import Foundation

/// Minimal playback interface connecting speech trigger surfaces (global hotkey, Command Palette,
/// Snippet Editor audition) to a speech synthesizer without coupling them to engine internals.
protocol SpeechPlaybackControlling: AnyObject {
    var isSpeaking: Bool { get }
    func speak(_ text: String)
    func stop()
    @discardableResult
    func addStateObserver(_ observer: @escaping (Bool) -> Void) -> UUID
    func removeStateObserver(_ token: UUID)
}

/// Unified AppKit speech playback controller delegating to `VoiceSpeechController` and
/// `SpeechSynthesisCoordinator` so every trigger surface shares `VoiceAudioArbitrator`
/// half-duplex leases and Core Audio output route recovery.
final class SpeechPlaybackController: SpeechPlaybackControlling {
    static let shared = SpeechPlaybackController()

    private let speechController: VoiceSpeechController
    private var speechObserverToken: UUID?
    private var stateObservers: [UUID: (Bool) -> Void] = [:]
    private(set) var isSpeaking = false

    init(speechController: VoiceSpeechController = .shared) {
        self.speechController = speechController
        self.speechObserverToken = speechController.addSpeakingStateObserver { [weak self] speaking in
            if Thread.isMainThread {
                self?.setSpeaking(speaking)
            } else {
                DispatchQueue.main.async { [weak self] in
                    self?.setSpeaking(speaking)
                }
            }
        }
    }

    deinit {
        if let speechObserverToken {
            speechController.removeSpeakingStateObserver(speechObserverToken)
        }
    }

    func speak(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if Thread.isMainThread {
            startSpeakingOnMain(trimmed)
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.startSpeakingOnMain(trimmed)
            }
        }
    }

    func stop() {
        if Thread.isMainThread {
            stopSpeakingOnMain()
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.stopSpeakingOnMain()
            }
        }
    }

    @discardableResult
    func addStateObserver(_ observer: @escaping (Bool) -> Void) -> UUID {
        let token = UUID()
        stateObservers[token] = observer
        return token
    }

    func removeStateObserver(_ token: UUID) {
        stateObservers.removeValue(forKey: token)
    }

    // MARK: - Main-thread helpers

    private func startSpeakingOnMain(_ text: String) {
        setSpeaking(true)
        speechController.speak(text)
    }

    private func stopSpeakingOnMain() {
        speechController.stop()
        setSpeaking(false)
    }

    private func setSpeaking(_ speaking: Bool) {
        guard isSpeaking != speaking else { return }
        isSpeaking = speaking
        for observer in stateObservers.values {
            observer(speaking)
        }
    }
}
