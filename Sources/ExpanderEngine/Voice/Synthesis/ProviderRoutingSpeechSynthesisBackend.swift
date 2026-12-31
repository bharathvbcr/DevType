import Foundation

/// Provider-selectable `SpeechSynthesizingBackend` that routes utterances to either the built-in
/// on-device `AVSpeechSynthesizerBackend` (default) or `LocalNeuralTTSSynthesisBackend` based on
/// the user's explicit provider selection in `VoicePreferences.speechSynthesisProvider`.
public final class ProviderRoutingSpeechSynthesisBackend: SpeechSynthesizingBackend, @unchecked Sendable {
    private let lock = UnfairLock()
    private let appleBackend: any SpeechSynthesizingBackend
    private let localNeuralBackend: any SpeechSynthesizingBackend
    private let providerSelection: @Sendable () -> VoicePreferences.SpeechSynthesisProvider
    private var activeProvider: VoicePreferences.SpeechSynthesisProvider?

    public init(
        appleBackend: any SpeechSynthesizingBackend = AVSpeechSynthesizerBackend(),
        localNeuralBackend: any SpeechSynthesizingBackend = LocalNeuralTTSSynthesisBackend(),
        providerSelection: @escaping @Sendable () -> VoicePreferences.SpeechSynthesisProvider = {
            VoicePreferences.speechSynthesisProvider
        }
    ) {
        self.appleBackend = appleBackend
        self.localNeuralBackend = localNeuralBackend
        self.providerSelection = providerSelection
    }

    public var activeProviderDescriptor: SynthesisProviderDescriptor {
        backend(for: providerSelection()).activeProviderDescriptor
    }

    public var requiresAppleVoiceResolution: Bool {
        backend(for: providerSelection()).requiresAppleVoiceResolution
    }

    public func activeVoiceDisplayName(explicitVoiceIdentifier: String?) -> String {
        backend(for: providerSelection()).activeVoiceDisplayName(explicitVoiceIdentifier: explicitVoiceIdentifier)
    }

    public func setEventHandler(_ handler: (@Sendable (SessionGeneration, UInt64, SpeechSynthesisDelegateEvent) -> Void)?) {
        appleBackend.setEventHandler(handler)
        localNeuralBackend.setEventHandler(handler)
    }

    public func availableVoices() -> [SynthesisVoiceCandidate] {
        appleBackend.availableVoices()
    }

    public func speak(
        text: String,
        voiceIdentifier: String,
        rate: Float,
        pitchMultiplier: Float,
        volume: Float,
        generation: SessionGeneration
    ) -> Bool {
        let selected = providerSelection()
        return speak(
            text: text,
            voiceIdentifier: voiceIdentifier,
            rate: rate,
            pitchMultiplier: pitchMultiplier,
            volume: volume,
            privacyRoute: selected.privacyRoute,
            providerID: nil,
            generation: generation
        )
    }

    public func speak(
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
            privacyRoute: privacyRoute,
            providerID: nil,
            generation: generation
        )
    }

    public func speak(
        text: String,
        voiceIdentifier: String,
        rate: Float,
        pitchMultiplier: Float,
        volume: Float,
        privacyRoute: PrivacyRoute,
        providerID: String?,
        generation: SessionGeneration
    ) -> Bool {
        let selected: VoicePreferences.SpeechSynthesisProvider
        if let providerID {
            guard let pinnedProvider = provider(forProviderID: providerID) else {
                return false
            }
            selected = pinnedProvider
        } else {
            selected = providerSelection()
        }
        let targetBackend = backend(for: selected)

        guard privacyRoute.permits(targetBackend.activeProviderDescriptor.privacyRoute) else {
            return false
        }

        let previousProvider: VoicePreferences.SpeechSynthesisProvider? = lock.withLock {
            let previous = activeProvider
            activeProvider = selected
            return previous
        }
        if let previousProvider, previousProvider != selected {
            _ = backend(for: previousProvider).stopImmediately()
        }

        let started = targetBackend.speak(
            text: text,
            voiceIdentifier: voiceIdentifier,
            rate: rate,
            pitchMultiplier: pitchMultiplier,
            volume: volume,
            privacyRoute: privacyRoute,
            providerID: providerID,
            generation: generation
        )
        if !started {
            lock.withLock {
                if activeProvider == selected {
                    activeProvider = nil
                }
            }
        }
        return started
    }

    public func pause() -> Bool {
        let current = lock.withLock { activeProvider }
        guard let current else { return false }
        return backend(for: current).pause()
    }

    public func resume() -> Bool {
        let current = lock.withLock { activeProvider }
        guard let current else { return false }
        return backend(for: current).resume()
    }

    @discardableResult
    public func stopImmediately() -> Bool {
        let current = lock.withLock { () -> VoicePreferences.SpeechSynthesisProvider? in
            let previous = activeProvider
            activeProvider = nil
            return previous
        }
        if let current {
            return backend(for: current).stopImmediately()
        }
        let stoppedApple = appleBackend.stopImmediately()
        let stoppedLocal = localNeuralBackend.stopImmediately()
        return stoppedApple || stoppedLocal
    }

    public func resetForRouteChange() {
        lock.withLock {
            activeProvider = nil
        }
        appleBackend.resetForRouteChange()
        localNeuralBackend.resetForRouteChange()
    }

    private func provider(
        forProviderID providerID: String
    ) -> VoicePreferences.SpeechSynthesisProvider? {
        if providerID == appleBackend.activeProviderDescriptor.id {
            return .appleSpeech
        }
        if providerID == localNeuralBackend.activeProviderDescriptor.id {
            return .localNeuralTTS
        }
        return nil
    }

    private func backend(
        for provider: VoicePreferences.SpeechSynthesisProvider
    ) -> any SpeechSynthesizingBackend {
        switch provider {
        case .appleSpeech:
            return appleBackend
        case .localNeuralTTS:
            return localNeuralBackend
        }
    }
}
