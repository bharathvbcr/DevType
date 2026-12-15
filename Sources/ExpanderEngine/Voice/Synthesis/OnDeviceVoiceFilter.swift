import Foundation
import AVFAudio

/// Metadata for a candidate speech synthesis voice, detached from `AVSpeechSynthesisVoice`
/// so filtering policy is deterministic and unit-testable without audio hardware.
public struct SynthesisVoiceCandidate: Equatable, Hashable, Sendable {
    public let identifier: String
    public let name: String
    public let language: String
    public let quality: Int
    public let isThirdPartyAudioUnitExtension: Bool
    public let isNoveltyVoice: Bool

    public init(
        identifier: String,
        name: String,
        language: String,
        quality: Int = 1,
        isThirdPartyAudioUnitExtension: Bool = false,
        isNoveltyVoice: Bool = false
    ) {
        self.identifier = identifier
        self.name = name
        self.language = language
        self.quality = quality
        self.isThirdPartyAudioUnitExtension = isThirdPartyAudioUnitExtension
        self.isNoveltyVoice = isNoveltyVoice
    }

    public init(voice: AVSpeechSynthesisVoice) {
        let id = voice.identifier
        self.identifier = id
        self.name = voice.name
        self.language = voice.language
        self.quality = voice.quality.rawValue
        // Built-in Apple system voices use the `com.apple.` identifier namespace;
        // third-party `AVSpeechSynthesisProviderAudioUnit` extensions use their own bundle prefix.
        self.isThirdPartyAudioUnitExtension = !id.hasPrefix(OnDeviceVoiceFilter.appleVoicePrefix)
        self.isNoveltyVoice = voice.voiceTraits.contains(.isNoveltyVoice)
    }
}

/// Strict on-device voice admission filter for `AVSpeechSynthesizer`.
///
/// Admits only built-in Apple voices whose identifier starts with `com.apple.` while
/// excluding third-party `AVSpeechSynthesisProviderAudioUnit` extensions under
/// `PrivacyRoute.onDeviceOnly`.
public enum OnDeviceVoiceFilter {
    public static let appleVoicePrefix = "com.apple."

    public static let providerDescriptor = SynthesisProviderDescriptor(
        id: "apple.avspeechsynthesizer",
        displayName: "Apple Speech Synthesis",
        modelVersion: "system",
        privacyRoute: .onDeviceOnly,
        supportsProgressCallbacks: true
    )

    /// Returns true only when `identifier` belongs to Apple's `com.apple.` namespace with a
    /// non-empty suffix and contains no whitespace, control characters, or path separators.
    public static func isValidAppleVoiceIdentifier(_ identifier: String) -> Bool {
        guard identifier.hasPrefix(appleVoicePrefix) else {
            return false
        }
        let suffix = identifier.dropFirst(appleVoicePrefix.count)
        guard !suffix.isEmpty else {
            return false
        }
        // Reject malformed identifiers containing whitespace, control characters, or path separators.
        let hasDisallowedCharacters = identifier.unicodeScalars.contains { scalar in
            CharacterSet.whitespacesAndNewlines.contains(scalar)
                || CharacterSet.controlCharacters.contains(scalar)
                || scalar == "/"
                || scalar == "\\"
        }
        return !hasDisallowedCharacters
    }

    /// Returns true only when the provider descriptor is permitted by `privacyRoute`,
    /// the voice is not a third-party `AVSpeechSynthesisProviderAudioUnit` extension,
    /// and its identifier belongs to Apple's built-in `com.apple.` namespace.
    public static func isPermitted(
        _ candidate: SynthesisVoiceCandidate,
        privacyRoute: PrivacyRoute = .onDeviceOnly,
        descriptor: SynthesisProviderDescriptor = providerDescriptor
    ) -> Bool {
        guard privacyRoute.permits(descriptor.privacyRoute) else {
            return false
        }
        guard !candidate.isThirdPartyAudioUnitExtension else {
            return false
        }
        return isValidAppleVoiceIdentifier(candidate.identifier)
    }

    /// Returns true only when `identifier` satisfies the built-in `com.apple.` voice
    /// admission policy under `privacyRoute`.
    public static func isPermittedIdentifier(
        _ identifier: String,
        privacyRoute: PrivacyRoute = .onDeviceOnly,
        descriptor: SynthesisProviderDescriptor = providerDescriptor
    ) -> Bool {
        guard privacyRoute.permits(descriptor.privacyRoute) else {
            return false
        }
        return isValidAppleVoiceIdentifier(identifier)
    }

    /// Filters a list of candidate voices down to admitted built-in Apple voices.
    public static func admittedVoices(
        from candidates: [SynthesisVoiceCandidate],
        privacyRoute: PrivacyRoute = .onDeviceOnly,
        descriptor: SynthesisProviderDescriptor = providerDescriptor
    ) -> [SynthesisVoiceCandidate] {
        candidates.filter {
            isPermitted($0, privacyRoute: privacyRoute, descriptor: descriptor)
        }
    }

    /// Enumerates `AVSpeechSynthesisVoice.speechVoices()` and returns only admitted on-device voices.
    public static func systemVoices(
        privacyRoute: PrivacyRoute = .onDeviceOnly
    ) -> [SynthesisVoiceCandidate] {
        let all = AVSpeechSynthesisVoice.speechVoices().map(SynthesisVoiceCandidate.init(voice:))
        return admittedVoices(from: all, privacyRoute: privacyRoute)
    }

    /// Resolves a voice from `candidates` enforcing `privacyRoute` and built-in Apple voice rules
    /// via `VoiceResolutionPolicy`.
    ///
    /// Third-party bundle IDs, malformed identifiers, and third-party audio unit extensions fail
    /// closed with `.voiceNotPermitted`. Syntactically valid removed `com.apple.` voices fall back
    /// to the highest-quality available admitted voice.
    public static func resolveVoice(
        preferredIdentifier: String?,
        candidates: [SynthesisVoiceCandidate],
        preferredLanguage: String = Locale.current.identifier,
        privacyRoute: PrivacyRoute = .onDeviceOnly,
        descriptor: SynthesisProviderDescriptor = providerDescriptor
    ) -> Result<SynthesisVoiceCandidate, SpeechSynthesisFailure> {
        VoiceResolutionPolicy.shared.resolveVoice(
            preferredIdentifier: preferredIdentifier,
            candidates: candidates,
            preferredLanguage: preferredLanguage,
            autoDetectLanguage: false,
            privacyRoute: privacyRoute,
            descriptor: descriptor
        ).map(\.voice)
    }
}
