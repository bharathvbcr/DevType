import Foundation
import AVFAudio

/// Abstraction over `AVSpeechSynthesizer` so `SpeechSynthesisCoordinator` can be tested
/// deterministically without audio hardware.
public protocol SpeechSynthesizingBackend: Sendable {
    func setEventHandler(_ handler: (@Sendable (SessionGeneration, SpeechSynthesisDelegateEvent) -> Void)?)
    func availableVoices() -> [SynthesisVoiceCandidate]
    func speak(
        text: String,
        voiceIdentifier: String,
        rate: Float,
        pitchMultiplier: Float,
        volume: Float,
        generation: SessionGeneration
    ) -> Bool
    func pause() -> Bool
    func resume() -> Bool
    @discardableResult
    func stopImmediately() -> Bool
    func resetForRouteChange()
}

public extension SpeechSynthesizingBackend {
    func resetForRouteChange() {
        _ = stopImmediately()
    }
}

/// Live `AVFAudio` backend wrapping `AVSpeechSynthesizer`.
///
/// Utterances are kept strictly in volatile memory and tagged with their `SessionGeneration`
/// so delegate callbacks carry the exact generation that produced them.
public final class AVSpeechSynthesizerBackend: NSObject, SpeechSynthesizingBackend, AVSpeechSynthesizerDelegate, @unchecked Sendable {
    private let lock = UnfairLock()
    private var synthesizer = AVSpeechSynthesizer()
    private var eventHandler: (@Sendable (SessionGeneration, SpeechSynthesisDelegateEvent) -> Void)?
    private var utteranceGenerations: [ObjectIdentifier: SessionGeneration] = [:]

    public override init() {
        super.init()
        synthesizer.delegate = self
    }

    public func setEventHandler(_ handler: (@Sendable (SessionGeneration, SpeechSynthesisDelegateEvent) -> Void)?) {
        lock.withLock {
            eventHandler = handler
        }
    }

    public func availableVoices() -> [SynthesisVoiceCandidate] {
        AVSpeechSynthesisVoice.speechVoices().map(SynthesisVoiceCandidate.init(voice:))
    }

    public func speak(
        text: String,
        voiceIdentifier: String,
        rate: Float,
        pitchMultiplier: Float,
        volume: Float,
        generation: SessionGeneration
    ) -> Bool {
        guard let voice = AVSpeechSynthesisVoice(identifier: voiceIdentifier) else {
            return false
        }
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = voice
        utterance.rate = Self.clampedRate(rate)
        utterance.pitchMultiplier = Self.clamped(pitchMultiplier, min: 0.5, max: 2.0, fallback: 1.0)
        utterance.volume = Self.clamped(volume, min: 0.0, max: 1.0, fallback: 1.0)

        let currentSynthesizer: AVSpeechSynthesizer = lock.withLock {
            utteranceGenerations[ObjectIdentifier(utterance)] = generation
            return synthesizer
        }
        currentSynthesizer.speak(utterance)
        return true
    }

    public func pause() -> Bool {
        let currentSynthesizer = lock.withLock { synthesizer }
        return currentSynthesizer.pauseSpeaking(at: .immediate)
    }

    public func resume() -> Bool {
        let currentSynthesizer = lock.withLock { synthesizer }
        return currentSynthesizer.continueSpeaking()
    }

    @discardableResult
    public func stopImmediately() -> Bool {
        let currentSynthesizer = lock.withLock { synthesizer }
        return currentSynthesizer.stopSpeaking(at: .immediate)
    }

    /// Stops any stalled utterance and recreates the underlying `AVSpeechSynthesizer`
    /// so Core Audio binds the resumed utterance to the new system default output device.
    public func resetForRouteChange() {
        let oldSynthesizer: AVSpeechSynthesizer = lock.withLock {
            let old = synthesizer
            utteranceGenerations.removeAll()
            let replacement = AVSpeechSynthesizer()
            replacement.delegate = self
            synthesizer = replacement
            return old
        }
        oldSynthesizer.delegate = nil
        oldSynthesizer.stopSpeaking(at: .immediate)
    }

    // MARK: - AVSpeechSynthesizerDelegate

    public func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didStart utterance: AVSpeechUtterance) {
        emit(.didStart, for: utterance, removeTracking: false)
    }

    public func speechSynthesizer(
        _ synthesizer: AVSpeechSynthesizer,
        willSpeakRangeOfSpeechString characterRange: NSRange,
        utterance: AVSpeechUtterance
    ) {
        emit(
            .willSpeak(utf16Location: characterRange.location, utf16Length: characterRange.length),
            for: utterance,
            removeTracking: false
        )
    }

    public func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didPause utterance: AVSpeechUtterance) {
        emit(.didPause, for: utterance, removeTracking: false)
    }

    public func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didContinue utterance: AVSpeechUtterance) {
        emit(.didContinue, for: utterance, removeTracking: false)
    }

    public func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        emit(.didFinish, for: utterance, removeTracking: true)
    }

    public func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        emit(.didCancel, for: utterance, removeTracking: true)
    }

    private func emit(
        _ event: SpeechSynthesisDelegateEvent,
        for utterance: AVSpeechUtterance,
        removeTracking: Bool
    ) {
        let key = ObjectIdentifier(utterance)
        let resolved: (generation: SessionGeneration, handler: (@Sendable (SessionGeneration, SpeechSynthesisDelegateEvent) -> Void))? = lock.withLock {
            let generation = removeTracking
                ? utteranceGenerations.removeValue(forKey: key)
                : utteranceGenerations[key]
            guard let generation, let eventHandler else { return nil }
            return (generation, eventHandler)
        }
        guard let resolved else { return }
        resolved.handler(resolved.generation, event)
    }

    private static func clampedRate(_ rate: Float) -> Float {
        clamped(
            rate,
            min: AVSpeechUtteranceMinimumSpeechRate,
            max: AVSpeechUtteranceMaximumSpeechRate,
            fallback: AVSpeechUtteranceDefaultSpeechRate
        )
    }

    private static func clamped(_ value: Float, min lower: Float, max upper: Float, fallback: Float) -> Float {
        guard value.isFinite else { return fallback }
        return Swift.min(Swift.max(value, lower), upper)
    }
}
