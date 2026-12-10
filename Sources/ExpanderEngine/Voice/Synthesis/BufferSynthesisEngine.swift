import Foundation
@preconcurrency import AVFAudio

/// Abstraction over in-memory PCM speech synthesis so `SpeechSynthesisCoordinator` can be
/// tested deterministically without invoking system speech synthesis voices.
public protocol SpeechBufferSynthesizing: AnyObject, Sendable {
    /// Validates privacy route and voice allowlist and resolves the display name of the
    /// selected voice. Throws `SpeechSynthesisError` if refused.
    func validateAndResolveVoice(for request: SpeechSynthesisRequest) throws -> (identifier: String, displayName: String)

    /// Begins synthesizing `request` into in-memory PCM buffers for `generation`.
    ///
    /// - Parameters:
    ///   - request: Validated speech request.
    ///   - generation: Generation token used to fence all callbacks.
    ///   - onBuffer: Invoked with owned, non-empty PCM buffers for `generation`.
    ///   - onComplete: Invoked once when synthesis finishes (including macOS's zero-frame
    ///     trailing buffer end-of-utterance signal) or fails.
    func synthesize(
        request: SpeechSynthesisRequest,
        generation: SessionGeneration,
        onBuffer: @escaping @Sendable (AVAudioPCMBuffer, SessionGeneration) -> Void,
        onComplete: @escaping @Sendable (SessionGeneration, SpeechSynthesisError?) -> Void
    ) throws

    /// Immediately cancels any in-flight synthesis for the given or prior generation.
    func cancel(generation: SessionGeneration)
}

/// On-device PCM buffer synthesizer backed by `AVSpeechSynthesizer.write(_:toBufferCallback:)`.
///
/// Guardrails enforced here:
/// - **PrivacyRoute**: rejects any provider wider than the session's `PrivacyRoute`.
/// - **Apple-only voice allowlist**: only `com.apple.` voices are permitted under
///   `PrivacyRoute.onDeviceOnly`, blocking third-party `AVSpeechSynthesisProviderAudioUnit`
///   extensions before synthesis starts.
/// - **Zero disk writes**: buffers exist solely in volatile memory.
/// - **macOS write-callback quirks**: treats zero-frame trailing buffers (`frameLength == 0`)
///   as end-of-utterance signals and never depends on word-range delegate callbacks.
/// - **Strict `SessionGeneration` fencing**: callbacks from cancelled or superseded
///   generations are dropped before forwarding.
public final class BufferSynthesisEngine: SpeechBufferSynthesizing, @unchecked Sendable {
    public struct AvailableVoice: Sendable, Equatable {
        public let identifier: String
        public let name: String
        public let language: String

        public init(identifier: String, name: String, language: String) {
            self.identifier = identifier
            self.name = name
            self.language = language
        }
    }

    private let lock = NSLock()
    private var synthesizer: AVSpeechSynthesizer?
    private var activeGeneration: SessionGeneration?
    private var completedGenerations: Set<SessionGeneration> = []
    private let availableVoicesProvider: @Sendable () -> [AvailableVoice]

    public init(
        availableVoicesProvider: @escaping @Sendable () -> [AvailableVoice] = BufferSynthesisEngine.systemAvailableVoices
    ) {
        self.availableVoicesProvider = availableVoicesProvider
    }

    /// Queries macOS for installed speech voices.
    public static func systemAvailableVoices() -> [AvailableVoice] {
        AVSpeechSynthesisVoice.speechVoices().map {
            AvailableVoice(identifier: $0.identifier, name: $0.name, language: $0.language)
        }
    }

    /// Returns only on-device Apple voices (`com.apple.` prefix) when `privacyRoute` is `.onDeviceOnly`.
    public func allowedVoices(for privacyRoute: PrivacyRoute = .onDeviceOnly) -> [AvailableVoice] {
        let voices = availableVoicesProvider()
        guard privacyRoute == .onDeviceOnly else { return voices }
        return voices.filter { SynthesisProviderDescriptor.isAllowedOnDeviceVoiceIdentifier($0.identifier) }
    }

    public func validateAndResolveVoice(
        for request: SpeechSynthesisRequest
    ) throws -> (identifier: String, displayName: String) {
        guard request.privacyRoute.permits(request.providerDescriptor.privacyRoute) else {
            throw SpeechSynthesisError.disallowedPrivacyRoute
        }
        if request.privacyRoute == .onDeviceOnly && request.providerDescriptor.allowsThirdPartyVoiceExtensions {
            throw SpeechSynthesisError.disallowedPrivacyRoute
        }

        if let requestedID = request.voiceIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines),
           !requestedID.isEmpty {
            if request.privacyRoute == .onDeviceOnly,
               !SynthesisProviderDescriptor.isAllowedOnDeviceVoiceIdentifier(requestedID) {
                throw SpeechSynthesisError.disallowedVoice(identifier: requestedID)
            }
            if let match = availableVoicesProvider().first(where: { $0.identifier == requestedID }) {
                return (match.identifier, match.name)
            }
            // If the identifier passed the prefix check (e.g. headless CI where speechVoices()
            // is empty), allow explicit Apple identifiers to proceed if AVSpeechSynthesisVoice
            // resolves them or return the identifier name.
            if let voice = AVSpeechSynthesisVoice(identifier: requestedID) {
                return (voice.identifier, voice.name)
            }
            throw SpeechSynthesisError.voiceUnavailable
        }

        let eligible = allowedVoices(for: request.privacyRoute)
        let preferredLanguage = Locale.current.identifier.replacingOccurrences(of: "_", with: "-")
        if let localeMatch = eligible.first(where: { $0.language.lowercased() == preferredLanguage.lowercased() })
            ?? eligible.first(where: { $0.language.lowercased().hasPrefix("en") })
            ?? eligible.first {
            return (localeMatch.identifier, localeMatch.name)
        }

        if let defaultVoice = AVSpeechSynthesisVoice(language: nil),
           request.privacyRoute != .onDeviceOnly
            || SynthesisProviderDescriptor.isAllowedOnDeviceVoiceIdentifier(defaultVoice.identifier) {
            return (defaultVoice.identifier, defaultVoice.name)
        }

        throw SpeechSynthesisError.voiceUnavailable
    }

    public func synthesize(
        request: SpeechSynthesisRequest,
        generation: SessionGeneration,
        onBuffer: @escaping @Sendable (AVAudioPCMBuffer, SessionGeneration) -> Void,
        onComplete: @escaping @Sendable (SessionGeneration, SpeechSynthesisError?) -> Void
    ) throws {
        let trimmed = request.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw SpeechSynthesisError.emptyText
        }

        let resolved = try validateAndResolveVoice(for: request)

        guard let voice = AVSpeechSynthesisVoice(identifier: resolved.identifier) else {
            throw SpeechSynthesisError.voiceUnavailable
        }

        // Double-check the resolved AVSpeechSynthesisVoice identifier at the synthesis boundary
        // so no third-party AVSpeechSynthesisProviderAudioUnit can slip through.
        if request.privacyRoute == .onDeviceOnly,
           !SynthesisProviderDescriptor.isAllowedOnDeviceVoiceIdentifier(voice.identifier) {
            throw SpeechSynthesisError.disallowedVoice(identifier: voice.identifier)
        }

        let utterance = AVSpeechUtterance(string: trimmed)
        utterance.voice = voice
        utterance.rate = min(max(request.rate, AVSpeechUtteranceMinimumSpeechRate), AVSpeechUtteranceMaximumSpeechRate)
        utterance.pitchMultiplier = min(max(request.pitch, 0.5), 2.0)
        utterance.volume = min(max(request.volume, 0.0), 1.0)

        let synth: AVSpeechSynthesizer = lock.withLock {
            synthesizer?.stopSpeaking(at: .immediate)
            let instance = AVSpeechSynthesizer()
            synthesizer = instance
            activeGeneration = generation
            completedGenerations.remove(generation)
            return instance
        }

        synth.write(utterance) { [weak self] buffer in
            guard let self else { return }
            self.handleSynthesizedBuffer(
                buffer,
                generation: generation,
                onBuffer: onBuffer,
                onComplete: onComplete
            )
        }
    }

    /// Processes a single buffer delivered by `AVSpeechSynthesizer.write(_:toBufferCallback:)`.
    /// Exposed `internal` so unit tests can directly verify zero-frame end-of-utterance
    /// completion handling and strict `SessionGeneration` fencing without invoking system voices.
    func handleSynthesizedBuffer(
        _ buffer: AVAudioBuffer,
        generation: SessionGeneration,
        onBuffer: @escaping @Sendable (AVAudioPCMBuffer, SessionGeneration) -> Void,
        onComplete: @escaping @Sendable (SessionGeneration, SpeechSynthesisError?) -> Void
    ) {
        guard let pcmBuffer = buffer as? AVAudioPCMBuffer else {
            return
        }

        // macOS `write(_:toBufferCallback:)` signals end-of-utterance with a zero-frame
        // trailing PCM buffer (rather than reliably firing word-range or finish callbacks).
        if pcmBuffer.frameLength == 0 {
            let shouldComplete: Bool = lock.withLock {
                guard activeGeneration == generation,
                      !completedGenerations.contains(generation) else {
                    return false
                }
                completedGenerations.insert(generation)
                return true
            }
            if shouldComplete {
                onComplete(generation, nil)
            }
            return
        }

        let isCurrent: Bool = lock.withLock {
            activeGeneration == generation && !completedGenerations.contains(generation)
        }
        guard isCurrent else { return }

        // Copy before forwarding: AVSpeechSynthesizer may reuse the callback buffer storage.
        guard let ownedCopy = PCMBufferUtilities.copy(pcmBuffer) else { return }
        onBuffer(ownedCopy, generation)
    }

    /// Marks `generation` as active for unit testing of `handleSynthesizedBuffer`.
    func setActiveGenerationForTesting(_ generation: SessionGeneration?) {
        lock.withLock {
            activeGeneration = generation
            if let generation {
                completedGenerations.remove(generation)
            }
        }
    }

    public func cancel(generation: SessionGeneration) {
        let synthToStop: AVSpeechSynthesizer? = lock.withLock {
            if let active = activeGeneration, active <= generation {
                activeGeneration = nil
                completedGenerations.insert(generation)
                let current = synthesizer
                synthesizer = nil
                return current
            }
            return nil
        }
        synthToStop?.stopSpeaking(at: .immediate)
    }
}
