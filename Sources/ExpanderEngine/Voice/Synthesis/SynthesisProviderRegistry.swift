import Foundation

/// Exactly one of `synthesizer` or `failure` is populated. Resolution enforces `PrivacyRoute`
/// fail-closed so an `.onDeviceOnly` session can never widen to a `.localNetworkOnly` loopback
/// synthesis provider.
public struct SynthesisProviderResolution: Sendable {
    public let synthesizer: (any SpeechSynthesizer)?
    public let failure: VoiceFailure?

    private init(synthesizer: (any SpeechSynthesizer)?, failure: VoiceFailure?) {
        self.synthesizer = synthesizer
        self.failure = failure
    }

    static func ready(_ synthesizer: any SpeechSynthesizer) -> SynthesisProviderResolution {
        SynthesisProviderResolution(synthesizer: synthesizer, failure: nil)
    }

    static func unavailable(
        providerID: String? = nil,
        code: FailureCode = .noReadyProvider,
        userAction: UserAction? = .configureEndpoint,
        detail: String = "No permitted synthesis provider reported ready"
    ) -> SynthesisProviderResolution {
        SynthesisProviderResolution(
            synthesizer: nil,
            failure: VoiceFailure(
                stage: .synthesis,
                code: code,
                providerID: providerID,
                retryClass: .afterUserAction,
                artifactState: .absent,
                userAction: userAction,
                redactedDetail: detail
            )
        )
    }
}

/// Provider-neutral registry for speech synthesis, modeled on `SpeechProviderRegistry`.
public actor SynthesisProviderRegistry {
    public enum ProviderID {
        public static let localNeuralTTS = "local.neural.tts"
        public static let appleSpeechSynthesis = "apple.speech.synthesis"
    }

    public static let shared = SynthesisProviderRegistry()

    private var providers: [String: any SpeechSynthesizer] = [:]

    /// Isolated registry containing exactly `providers`, used by deterministic unit tests.
    public init(providers: [any SpeechSynthesizer]) {
        for provider in providers {
            self.providers[provider.descriptor.id] = provider
        }
    }

    /// Production registry: local loopback neural TTS plus the optional on-device Apple floor.
    public init() {
        let localNeural = LocalNeuralTTSProvider()
        let appleFloor = AppleSpeechSynthesizerAdapter()
        providers[localNeural.descriptor.id] = localNeural
        providers[appleFloor.descriptor.id] = appleFloor
    }

    public func register(_ provider: any SpeechSynthesizer) {
        providers[provider.descriptor.id] = provider
    }

    public func provider(for id: String) -> (any SpeechSynthesizer)? {
        providers[id]
    }

    private static func readiness(of provider: any SpeechSynthesizer) async -> ProviderReadiness {
        await provider.probe()
    }

    /// Probes every registered synthesis provider permitted by `privacyRoute`, sorted by id.
    public func availableProviders(for privacyRoute: PrivacyRoute) async -> SynthesisProviderProbe {
        await ProviderAvailability.list(providers.values, privacyRoute, \.descriptor, Self.readiness)
    }

    /// Resolves the synthesizer for a Read Aloud request.
    ///
    /// Fail-closed route enforcement: if the caller requests a provider whose `privacyRoute`
    /// is wider than `privacyRoute` (for example, requesting `.localNetworkOnly` loopback TTS
    /// under an `.onDeviceOnly` session), resolution fails closed instead of widening the route.
    public func resolveActiveSynthesizer(
        preferredID: String?,
        privacyRoute: PrivacyRoute,
        allowOnDeviceFallback: Bool = false
    ) async -> SynthesisProviderResolution {
        guard !Task.isCancelled else {
            return .unavailable(providerID: preferredID)
        }
        if let id = preferredID {
            guard let preferred = providers[id] else {
                return .unavailable(
                    providerID: id,
                    detail: "Requested synthesis provider is not registered"
                )
            }
            guard privacyRoute.permits(preferred.descriptor.privacyRoute) else {
                return .unavailable(
                    providerID: id,
                    userAction: .retryWithOtherProvider,
                    detail: "Active privacy route refuses synthesis provider"
                )
            }
            let readiness = await preferred.probe()
            guard !Task.isCancelled else {
                return .unavailable(providerID: id)
            }
            if readiness.isReady {
                return .ready(preferred)
            }
            if !allowOnDeviceFallback {
                let code: FailureCode
                switch readiness {
                case .temporarilyUnavailable(_, let reason),
                     .incompatible(let reason),
                     .corrupt(let reason),
                     .unsupported(let reason):
                    code = reason
                case .requiresConfiguration:
                    code = .endpointUnreachable
                case .downloading, .requiresPermission, .ready:
                    code = .noReadyProvider
                }
                return .unavailable(
                    providerID: id,
                    code: code,
                    userAction: .configureEndpoint,
                    detail: "Preferred synthesis provider is not ready"
                )
            }
        }

        if allowOnDeviceFallback || preferredID == nil {
            let floorID = ProviderID.appleSpeechSynthesis
            if preferredID != floorID,
               let floor = providers[floorID],
               privacyRoute.permits(floor.descriptor.privacyRoute),
               await floor.probe().isReady {
                return .ready(floor)
            }
        }

        return .unavailable(providerID: preferredID)
    }

    /// Resolves the synthesizer for direct hot-path execution without awaiting a readiness `probe()`.
    ///
    /// Checks provider registration and enforces `PrivacyRoute` fail-closed so an `.onDeviceOnly`
    /// session can never widen to a `.localNetworkOnly` loopback provider. Transport, endpoint
    /// validation, and connection failures are surfaced directly by `synthesize(_:)` so minimal
    /// `/v1/audio/speech`-only servers work without implementing `GET /v1/models`.
    ///
    /// `allowOnDeviceFallback` cannot replace a registered preferred provider here: without a probe
    /// nothing shows that it is down, so its own `synthesize(_:)` error reaches the caller. Use
    /// `resolveActiveSynthesizer(...)` when an unready provider must fall back.
    public func resolveSynthesizerForExecution(
        preferredID: String?,
        privacyRoute: PrivacyRoute,
        allowOnDeviceFallback: Bool = false
    ) -> SynthesisProviderResolution {
        guard !Task.isCancelled else {
            return .unavailable(providerID: preferredID)
        }
        if let id = preferredID {
            guard let preferred = providers[id] else {
                return .unavailable(
                    providerID: id,
                    detail: "Requested synthesis provider is not registered"
                )
            }
            guard privacyRoute.permits(preferred.descriptor.privacyRoute) else {
                return .unavailable(
                    providerID: id,
                    userAction: .retryWithOtherProvider,
                    detail: "Active privacy route refuses synthesis provider"
                )
            }
            return .ready(preferred)
        }

        if allowOnDeviceFallback || preferredID == nil {
            let floorID = ProviderID.appleSpeechSynthesis
            if let floor = providers[floorID],
               privacyRoute.permits(floor.descriptor.privacyRoute) {
                return .ready(floor)
            }
        }

        return .unavailable(providerID: preferredID)
    }
}
