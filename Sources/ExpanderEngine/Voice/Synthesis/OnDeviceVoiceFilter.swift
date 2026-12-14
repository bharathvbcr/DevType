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

    public init(
        identifier: String,
        name: String,
        language: String,
        quality: Int = 1,
        isThirdPartyAudioUnitExtension: Bool = false
    ) {
        self.identifier = identifier
        self.name = name
        self.language = language
        self.quality = quality
        self.isThirdPartyAudioUnitExtension = isThirdPartyAudioUnitExtension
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
        let id = candidate.identifier
        guard id.hasPrefix(appleVoicePrefix) else {
            return false
        }
        let suffix = id.dropFirst(appleVoicePrefix.count)
        guard !suffix.isEmpty else {
            return false
        }
        // Reject malformed identifiers containing whitespace, control characters, or path separators.
        let hasDisallowedCharacters = id.unicodeScalars.contains { scalar in
            CharacterSet.whitespacesAndNewlines.contains(scalar)
                || CharacterSet.controlCharacters.contains(scalar)
                || scalar == "/"
                || scalar == "\\"
        }
        guard !hasDisallowedCharacters else {
            return false
        }
        return true
    }

    /// Returns true only when `identifier` satisfies the built-in `com.apple.` voice
    /// admission policy under `privacyRoute`.
    public static func isPermittedIdentifier(
        _ identifier: String,
        privacyRoute: PrivacyRoute = .onDeviceOnly,
        descriptor: SynthesisProviderDescriptor = providerDescriptor
    ) -> Bool {
        let candidate = SynthesisVoiceCandidate(
            identifier: identifier,
            name: "",
            language: "",
            isThirdPartyAudioUnitExtension: !identifier.hasPrefix(appleVoicePrefix)
        )
        return isPermitted(candidate, privacyRoute: privacyRoute, descriptor: descriptor)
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

    /// Resolves a voice from `candidates` enforcing `privacyRoute` and built-in Apple voice rules.
    ///
    /// If `preferredIdentifier` is specified, it must match an admitted voice; selecting a
    /// third-party or non-Apple identifier fails closed with `.voiceNotPermitted` rather than
    /// silently falling back.
    public static func resolveVoice(
        preferredIdentifier: String?,
        candidates: [SynthesisVoiceCandidate],
        preferredLanguage: String = Locale.current.identifier,
        privacyRoute: PrivacyRoute = .onDeviceOnly,
        descriptor: SynthesisProviderDescriptor = providerDescriptor
    ) -> Result<SynthesisVoiceCandidate, SpeechSynthesisFailure> {
        guard privacyRoute.permits(descriptor.privacyRoute) else {
            return .failure(.privacyRouteDenied)
        }

        let admitted = admittedVoices(
            from: candidates,
            privacyRoute: privacyRoute,
            descriptor: descriptor
        )

        if let preferredIdentifier {
            let trimmed = preferredIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                guard let match = admitted.first(where: { $0.identifier == trimmed }) else {
                    return .failure(.voiceNotPermitted)
                }
                return .success(match)
            }
        }

        guard !admitted.isEmpty else {
            return .failure(.noPermittedVoice)
        }

        let normalizedLocale = preferredLanguage.replacingOccurrences(of: "_", with: "-").lowercased()
        let languagePrefix = normalizedLocale.split(separator: "-").first.map(String.init) ?? "en"

        if let exactMatch = admitted.first(where: {
            $0.language.replacingOccurrences(of: "_", with: "-").lowercased() == normalizedLocale
        }) {
            return .success(exactMatch)
        }

        if let prefixMatch = admitted.first(where: {
            $0.language.replacingOccurrences(of: "_", with: "-").lowercased().hasPrefix(languagePrefix)
        }) {
            return .success(prefixMatch)
        }

        if let englishMatch = admitted.first(where: {
            $0.language.lowercased().hasPrefix("en")
        }) {
            return .success(englishMatch)
        }

        return .success(admitted[0])
    }
}
