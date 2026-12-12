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

/// Protocol adapter routing every live `SpeechPlaybackControlling` trigger through
/// `VoiceSpeechController` and `SpeechSynthesisCoordinator` so `SpeechSynthesisAdmissionGate`
/// and `OnDeviceVoiceFilter` are always enforced.
final class VoiceSpeechPlaybackAdapter: SpeechPlaybackControlling {
    static let shared = VoiceSpeechPlaybackAdapter(controller: .shared)

    private let controller: VoiceSpeechController

    init(controller: VoiceSpeechController) {
        self.controller = controller
    }

    var isSpeaking: Bool {
        controller.isSpeaking
    }

    func speak(_ text: String) {
        _ = controller.speak(text)
    }

    func stop() {
        controller.stop()
    }

    @discardableResult
    func addStateObserver(_ observer: @escaping (Bool) -> Void) -> UUID {
        controller.addStateObserver(observer)
    }

    func removeStateObserver(_ token: UUID) {
        controller.removeStateObserver(token)
    }
}
