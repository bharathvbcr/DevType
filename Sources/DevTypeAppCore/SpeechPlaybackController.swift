import AVFoundation
import ExpanderEngine
import Foundation

/// Minimal speech synthesis seam so `SpeechPlaybackController` can be unit-tested without
/// touching system audio hardware.
protocol SpeechSynthesizing: AnyObject {
    var isSpeaking: Bool { get }
    func speak(_ text: String, onFinished: @escaping () -> Void)
    func stopImmediate()
}

/// Live `AVSpeechSynthesizer` engine for focus-preserving read-aloud playback.
final class AVSpeechSynthesizerEngine: NSObject, SpeechSynthesizing, AVSpeechSynthesizerDelegate {
    private let synthesizer = AVSpeechSynthesizer()
    private var activeUtteranceID: ObjectIdentifier?
    private var onFinished: (() -> Void)?

    override init() {
        super.init()
        synthesizer.delegate = self
    }

    var isSpeaking: Bool {
        synthesizer.isSpeaking
    }

    func speak(_ text: String, onFinished: @escaping () -> Void) {
        if synthesizer.isSpeaking {
            synthesizer.stopSpeaking(at: .immediate)
        }
        let utterance = AVSpeechUtterance(string: text)
        activeUtteranceID = ObjectIdentifier(utterance)
        self.onFinished = onFinished
        synthesizer.speak(utterance)
    }

    func stopImmediate() {
        activeUtteranceID = nil
        onFinished = nil
        if synthesizer.isSpeaking {
            synthesizer.stopSpeaking(at: .immediate)
        }
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        let finishedID = ObjectIdentifier(utterance)
        DispatchQueue.main.async { [weak self] in
            self?.completeIfMatching(finishedID)
        }
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        let cancelledID = ObjectIdentifier(utterance)
        DispatchQueue.main.async { [weak self] in
            self?.completeIfMatching(cancelledID)
        }
    }

    private func completeIfMatching(_ id: ObjectIdentifier) {
        guard activeUtteranceID == id else { return }
        activeUtteranceID = nil
        let callback = onFinished
        onFinished = nil
        callback?()
    }
}

/// Focus-preserving toggle controller for the global Speak Selection hotkey.
///
/// Pressing while idle captures the frontmost selection via `SelectionReader.readSelectionForExplicitUserAction`
/// without activating DevType or stealing keyboard focus, then speaks it aloud. Pressing again
/// while capturing or speaking cancels/stops immediately without reading the selection again.
final class SpeechPlaybackController {
    static let shared = SpeechPlaybackController()

    enum State: Equatable {
        case idle
        case capturing
        case speaking
    }

    typealias SelectionReadClosure = (@escaping (SelectionReader.Outcome) -> Void) -> Void

    private let synthesizer: SpeechSynthesizing
    private let readSelection: SelectionReadClosure
    private(set) var state: State = .idle
    private var generation: UInt64 = 0

    init(
        synthesizer: SpeechSynthesizing = AVSpeechSynthesizerEngine(),
        readSelection: @escaping SelectionReadClosure = { completion in
            SelectionReader.readSelectionForExplicitUserAction(completion: completion)
        }
    ) {
        self.synthesizer = synthesizer
        self.readSelection = readSelection
    }

    /// Toggle speech playback:
    /// - `.speaking` (or live synthesizer active) -> stop immediately and return to `.idle`.
    /// - `.capturing` -> cancel the in-flight selection read and return to `.idle`.
    /// - `.idle` -> capture selection in the background and begin playback on success.
    func toggleSpeakSelection() {
        if state == .speaking || synthesizer.isSpeaking {
            stop()
            return
        }
        if state == .capturing {
            generation &+= 1
            state = .idle
            DevTypeLog.app.info("[Speech] cancelled in-flight selection capture")
            return
        }

        generation &+= 1
        let activeGeneration = generation
        state = .capturing

        readSelection { [weak self] outcome in
            guard let self else { return }
            guard self.generation == activeGeneration, self.state == .capturing else { return }

            switch outcome {
            case .selection(let result):
                let trimmed = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else {
                    self.state = .idle
                    return
                }
                self.state = .speaking
                DevTypeLog.app.info(
                    "[Speech] speaking selection source=\(result.source.rawValue, privacy: .public) chars=\(result.text.count, privacy: .public)"
                )
                self.synthesizer.speak(result.text) { [weak self] in
                    guard let self, self.generation == activeGeneration else { return }
                    self.state = .idle
                }
            case .failure(let failure):
                self.state = .idle
                DevTypeLog.app.info(
                    "[Speech] selection capture unavailable reason=\(failure.diagnosticLabel, privacy: .public)"
                )
            }
        }
    }

    /// Immediately stop any active speech playback or pending capture.
    func stop() {
        generation &+= 1
        let wasSpeaking = state == .speaking || synthesizer.isSpeaking
        state = .idle
        synthesizer.stopImmediate()
        if wasSpeaking {
            DevTypeLog.app.info("[Speech] stopped playback")
        }
    }
}
