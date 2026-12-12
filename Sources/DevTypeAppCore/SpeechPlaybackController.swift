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

/// Default speech playback adapter delegating to `VoiceSpeechController` so live triggers honor
/// `VoicePreferences`, `OnDeviceVoiceFilter`, and `SpeechSynthesisAdmissionGate`.
final class SpeechPlaybackController: SpeechPlaybackControlling, @unchecked Sendable {
    static let shared = SpeechPlaybackController()

    private let voiceSpeechController: VoiceSpeechController
    private let lock = NSLock()
    private var stateObservers: [UUID: (Bool) -> Void] = [:]
    private var voiceObserverToken: UUID?

    init(voiceSpeechController: VoiceSpeechController = .shared) {
        self.voiceSpeechController = voiceSpeechController
        self.voiceObserverToken = voiceSpeechController.addStateObserver { [weak self] speaking in
            self?.notifyObserversOnMain(speaking)
        }
    }

    deinit {
        if let token = voiceObserverToken {
            voiceSpeechController.removeStateObserver(token)
        }
    }

    var isSpeaking: Bool {
        voiceSpeechController.isSpeaking
    }

    func speak(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        voiceSpeechController.speak(trimmed)
    }

    func stop() {
        voiceSpeechController.stop()
    }

    @discardableResult
    func addStateObserver(_ observer: @escaping (Bool) -> Void) -> UUID {
        let token = UUID()
        lock.withLock {
            stateObservers[token] = observer
        }
        return token
    }

    func removeStateObserver(_ token: UUID) {
        lock.withLock {
            stateObservers.removeValue(forKey: token)
        }
    }

    private func notifyObserversOnMain(_ speaking: Bool) {
        if Thread.isMainThread {
            deliverStateChange(speaking)
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.deliverStateChange(speaking)
            }
        }
    }

    private func deliverStateChange(_ speaking: Bool) {
        let observers = lock.withLock { Array(stateObservers.values) }
        for observer in observers {
            observer(speaking)
        }
    }
}
