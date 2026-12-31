import Foundation
import AVFAudio

/// Abstraction over `AVSpeechSynthesizer` so `SpeechSynthesisCoordinator` can be tested
/// deterministically without audio hardware.
public protocol SpeechSynthesizingBackend: Sendable {
    var activeProviderDescriptor: SynthesisProviderDescriptor { get }
    var requiresAppleVoiceResolution: Bool { get }
    func activeVoiceDisplayName(explicitVoiceIdentifier: String?) -> String
    func setEventHandler(_ handler: (@Sendable (SessionGeneration, UInt64, SpeechSynthesisDelegateEvent) -> Void)?)
    func availableVoices() -> [SynthesisVoiceCandidate]
    func speak(
        text: String,
        voiceIdentifier: String,
        rate: Float,
        pitchMultiplier: Float,
        volume: Float,
        generation: SessionGeneration
    ) -> Bool
    func speak(
        text: String,
        voiceIdentifier: String,
        rate: Float,
        pitchMultiplier: Float,
        volume: Float,
        privacyRoute: PrivacyRoute,
        generation: SessionGeneration
    ) -> Bool
    func speak(
        text: String,
        voiceIdentifier: String,
        rate: Float,
        pitchMultiplier: Float,
        volume: Float,
        privacyRoute: PrivacyRoute,
        providerID: String?,
        generation: SessionGeneration
    ) -> Bool
    func pause() -> Bool
    func resume() -> Bool
    @discardableResult
    func stopImmediately() -> Bool
    func resetForRouteChange()
}

public extension SpeechSynthesizingBackend {
    var activeProviderDescriptor: SynthesisProviderDescriptor {
        OnDeviceVoiceFilter.providerDescriptor
    }

    var requiresAppleVoiceResolution: Bool {
        true
    }

    func activeVoiceDisplayName(explicitVoiceIdentifier: String?) -> String {
        explicitVoiceIdentifier ?? ""
    }

    func speak(
        text: String,
        voiceIdentifier: String,
        rate: Float,
        pitchMultiplier: Float,
        volume: Float,
        privacyRoute: PrivacyRoute,
        generation: SessionGeneration
    ) -> Bool {
        speak(
            text: text,
            voiceIdentifier: voiceIdentifier,
            rate: rate,
            pitchMultiplier: pitchMultiplier,
            volume: volume,
            generation: generation
        )
    }

    func speak(
        text: String,
        voiceIdentifier: String,
        rate: Float,
        pitchMultiplier: Float,
        volume: Float,
        privacyRoute: PrivacyRoute,
        providerID: String?,
        generation: SessionGeneration
    ) -> Bool {
        _ = providerID
        return speak(
            text: text,
            voiceIdentifier: voiceIdentifier,
            rate: rate,
            pitchMultiplier: pitchMultiplier,
            volume: volume,
            privacyRoute: privacyRoute,
            generation: generation
        )
    }

    func resetForRouteChange() {
        _ = stopImmediately()
    }
}

/// Live `AVFAudio` backend wrapping `AVSpeechSynthesizer`.
///
/// Utterances are kept strictly in volatile memory and tagged with their `SessionGeneration`
/// and monotonic per-generation sequence number so delegate callbacks are delivered in strict
/// FIFO order.
public final class AVSpeechSynthesizerBackend: NSObject, SpeechSynthesizingBackend, AVSpeechSynthesizerDelegate, @unchecked Sendable {
    private let lock = UnfairLock()
    private let deliveryQueue = DispatchQueue(
        label: "com.devtype.speech.backend.events",
        qos: .userInteractive
    )
    private var synthesizer = AVSpeechSynthesizer()
    private var eventHandler: (@Sendable (SessionGeneration, UInt64, SpeechSynthesisDelegateEvent) -> Void)?
    private var utteranceGenerations: [ObjectIdentifier: SessionGeneration] = [:]
    private var generationSequences: [SessionGeneration: UInt64] = [:]

    override public init() {
        super.init()
        synthesizer.delegate = self
    }

    public func setEventHandler(_ handler: (@Sendable (SessionGeneration, UInt64, SpeechSynthesisDelegateEvent) -> Void)?) {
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
            if generationSequences[generation] == nil {
                generationSequences[generation] = 0
            }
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
            generationSequences.removeAll()
            let replacement = AVSpeechSynthesizer()
            replacement.delegate = self
            synthesizer = replacement
            return old
        }
        oldSynthesizer.delegate = nil
        oldSynthesizer.stopSpeaking(at: .immediate)
    }

    // MARK: - Offline Rendering

    /// Renders `text` to PCM buffers without playing it. Lives here so this backend stays the
    /// only owner of `AVSpeechSynthesizer`. Returns a stop handler, or `nil` when the voice is
    /// not available on this Mac.
    static func renderBuffers(
        text: String,
        voiceIdentifier: String,
        rate: Float,
        onBuffer: @escaping @Sendable (AVAudioBuffer) -> Void
    ) -> (@Sendable () -> Void)? {
        guard let voice = AVSpeechSynthesisVoice(identifier: voiceIdentifier) else {
            return nil
        }
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = voice
        utterance.rate = rate
        let synthesizer = AVSpeechSynthesizer()
        synthesizer.write(utterance) { buffer in
            onBuffer(buffer)
        }
        return {
            synthesizer.stopSpeaking(at: .immediate)
        }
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
        lock.withLock {
            let generation = removeTracking
                ? utteranceGenerations.removeValue(forKey: key)
                : utteranceGenerations[key]
            guard let generation, let handler = eventHandler else { return }
            let nextSequence = (generationSequences[generation] ?? 0) &+ 1
            if removeTracking {
                generationSequences.removeValue(forKey: generation)
            } else {
                generationSequences[generation] = nextSequence
            }
            // Enqueue under `lock` so serial FIFO delivery strictly matches sequence order
            // without holding `lock` while invoking the handler.
            deliveryQueue.async {
                handler(generation, nextSequence, event)
            }
        }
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
