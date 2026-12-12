import AppKit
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

/// Default AppKit speech playback controller backed by `NSSpeechSynthesizer`.
final class SpeechPlaybackController: NSObject, SpeechPlaybackControlling, NSSpeechSynthesizerDelegate {
    static let shared = SpeechPlaybackController()

    private static let accessibilityPlaybackSource = "speechPlaybackController"

    private let synthesizer: NSSpeechSynthesizer
    private var stateObservers: [UUID: (Bool) -> Void] = [:]
    private(set) var isSpeaking = false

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
        guard isSpeaking != speaking else { return }
        isSpeaking = speaking
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                DevTypeAccessibility.setSpeechPlaybackActive(
                    speaking,
                    source: Self.accessibilityPlaybackSource
                )
            }
        } else {
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    DevTypeAccessibility.setSpeechPlaybackActive(
                        speaking,
                        source: Self.accessibilityPlaybackSource
                    )
                }
            }
        }
        for observer in stateObservers.values {
            observer(speaking)
        }
    }
}
