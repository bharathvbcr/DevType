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
