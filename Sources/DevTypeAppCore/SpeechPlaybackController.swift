import AppKit
import ExpanderEngine
import Foundation

/// Minimal playback interface connecting speech trigger surfaces (global hotkey, Command Palette,
/// Snippet Editor audition) to a speech synthesizer without coupling them to engine internals.
protocol SpeechPlaybackControlling: AnyObject {
    var isSpeaking: Bool { get }
    func speak(_ text: String)
    func stop()
    @discardableResult
    func cancelActivePlaybackIfNeeded() -> Bool
    @discardableResult
    func addStateObserver(_ observer: @escaping (Bool) -> Void) -> UUID
    func removeStateObserver(_ token: UUID)
}

/// Default AppKit speech playback controller backed by `NSSpeechSynthesizer`.
final class SpeechPlaybackController: NSObject, SpeechPlaybackControlling, NSSpeechSynthesizerDelegate, @unchecked Sendable {
    static let shared = SpeechPlaybackController()

    private let synthesizer: NSSpeechSynthesizer
    private let lock = UnfairLock()
    private var stateObservers: [UUID: (Bool) -> Void] = [:]
    private var isSpeakingStorage = false
    /// Tracks the last speaking state delivered to main-thread observers so clearing
    /// `isSpeakingStorage` synchronously on the event-tap thread does not suppress
    /// the subsequent `false` observer notification on the main thread.
    private var lastNotifiedSpeaking = false

    var isSpeaking: Bool {
        lock.withLock { isSpeakingStorage }
    }

    override init() {
        self.synthesizer = NSSpeechSynthesizer()
        super.init()
        self.synthesizer.delegate = self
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

    /// Cancels active playback if speech is currently running.
    ///
    /// Safe to call synchronously from the event-tap thread: atomically clears active state
    /// so a rapid second Escape press passes through instead of being swallowed, then dispatches
    /// `stop()` to halt the synthesizer and notify main-thread observers.
    @discardableResult
    func cancelActivePlaybackIfNeeded() -> Bool {
        let wasSpeaking = lock.withLock { () -> Bool in
            guard isSpeakingStorage else { return false }
            isSpeakingStorage = false
            return true
        }
        guard wasSpeaking else { return false }
        stop()
        return true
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

    // MARK: - NSSpeechSynthesizerDelegate

    func speechSynthesizer(_ sender: NSSpeechSynthesizer, didFinishSpeaking finishedSpeaking: Bool) {
        if Thread.isMainThread {
            setSpeaking(false)
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.setSpeaking(false)
            }
        }
    }

    // MARK: - Main-thread helpers

    private func startSpeakingOnMain(_ text: String) {
        if synthesizer.isSpeaking {
            synthesizer.stopSpeaking()
        }
        let started = synthesizer.startSpeaking(text)
        setSpeaking(started)
    }

    private func stopSpeakingOnMain() {
        if synthesizer.isSpeaking {
            synthesizer.stopSpeaking()
        }
        setSpeaking(false)
    }

    private func setSpeaking(_ speaking: Bool) {
        lock.withLock {
            isSpeakingStorage = speaking
        }
        guard lastNotifiedSpeaking != speaking else { return }
        lastNotifiedSpeaking = speaking
        for observer in stateObservers.values {
            observer(speaking)
        }
    }
}
