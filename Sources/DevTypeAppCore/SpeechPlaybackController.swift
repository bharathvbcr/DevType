import AVFoundation
import Foundation

/// Minimal synthesis engine abstraction so unit tests can drive playback state
/// transitions deterministically without requiring macOS audio output hardware.
protocol SpeechSynthesisEngine: AnyObject {
    var onFinished: ((UInt64) -> Void)? { get set }
    func speak(_ text: String, token: UInt64)
    func stop()
}

/// Live `AVSpeechSynthesizer`-backed synthesis engine.
///
/// The underlying `AVSpeechSynthesizer` is created lazily on the first `speak` call so
/// stopping when idle (for example on sheet dismissal) never incurs synthesizer startup cost.
private final class SystemSpeechSynthesisEngine: NSObject, SpeechSynthesisEngine, AVSpeechSynthesizerDelegate {
    private var synthesizer: AVSpeechSynthesizer?
    private var activeUtterance: AVSpeechUtterance?
    private var activeToken: UInt64 = 0

    var onFinished: ((UInt64) -> Void)?

    private func ensureSynthesizer() -> AVSpeechSynthesizer {
        if let synthesizer {
            return synthesizer
        }
        let created = AVSpeechSynthesizer()
        created.delegate = self
        synthesizer = created
        return created
    }

    func speak(_ text: String, token: UInt64) {
        let synth = ensureSynthesizer()
        if synth.isSpeaking {
            synth.stopSpeaking(at: .immediate)
        }
        let utterance = AVSpeechUtterance(string: text)
        activeUtterance = utterance
        activeToken = token
        synth.speak(utterance)
    }

    func stop() {
        activeUtterance = nil
        guard let synthesizer, synthesizer.isSpeaking else { return }
        synthesizer.stopSpeaking(at: .immediate)
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        handleCompletion(of: utterance)
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        handleCompletion(of: utterance)
    }

    private func handleCompletion(of utterance: AVSpeechUtterance) {
        let deliver = { [weak self] in
            guard let self, let active = self.activeUtterance, active === utterance else { return }
            let token = self.activeToken
            self.activeUtterance = nil
            self.onFinished?(token)
        }
        if Thread.isMainThread {
            deliver()
        } else {
            DispatchQueue.main.async(execute: deliver)
        }
    }
}

/// Main-thread coordinator for text-to-speech playback triggered from the Command Palette
/// and Snippet Editor.
final class SpeechPlaybackController {
    static let shared = SpeechPlaybackController()

    private var engine: SpeechSynthesisEngine
    private var generation: UInt64 = 0
    private var listeners: [UUID: (Bool) -> Void] = [:]

    private(set) var isSpeaking = false

    init(engine: SpeechSynthesisEngine? = nil) {
        self.engine = engine ?? SystemSpeechSynthesisEngine()
        wireEngine()
    }

    /// Starts speaking `text` immediately, replacing any in-flight utterance.
    /// Returns `false` if `text` is blank.
    @discardableResult
    func speak(_ text: String) -> Bool {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return false
        }
        generation &+= 1
        let token = generation
        let wasSpeaking = isSpeaking
        isSpeaking = true
        if !wasSpeaking {
            notifyListeners()
        }
        engine.speak(text, token: token)
        return true
    }

    /// Stops any active speech playback immediately.
    func stop() {
        generation &+= 1
        engine.stop()
        guard isSpeaking else { return }
        isSpeaking = false
        notifyListeners()
    }

    /// Subscribes to `isSpeaking` state transitions. Returns a token for `removeStateListener`.
    @discardableResult
    func addStateListener(_ listener: @escaping (Bool) -> Void) -> UUID {
        let token = UUID()
        listeners[token] = listener
        return token
    }

    func removeStateListener(_ token: UUID) {
        listeners.removeValue(forKey: token)
    }

    /// Test seam: swaps the backing synthesis engine (passing `nil` restores the system engine).
    func setEngineForTesting(_ newEngine: SpeechSynthesisEngine?) {
        stop()
        engine.onFinished = nil
        engine = newEngine ?? SystemSpeechSynthesisEngine()
        wireEngine()
    }

    private func wireEngine() {
        engine.onFinished = { [weak self] token in
            let deliver = { [weak self] in
                guard let self, self.generation == token else { return }
                guard self.isSpeaking else { return }
                self.isSpeaking = false
                self.notifyListeners()
            }
            if Thread.isMainThread {
                deliver()
            } else {
                DispatchQueue.main.async(execute: deliver)
            }
        }
    }

    private func notifyListeners() {
        let current = isSpeaking
        for listener in listeners.values {
            listener(current)
        }
    }
}
