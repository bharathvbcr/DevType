import Foundation

/// Bounded playback progress reported by `AVSpeechSynthesizerDelegate.willSpeakRangeOfSpeechString`.
/// Kept strictly in volatile memory; never persisted to disk or logged.
public struct SpeechSynthesisProgress: Equatable, Hashable, Sendable {
    public let utf16Location: Int
    public let utf16Length: Int
    public let totalUTF16Length: Int

    public init(utf16Location: Int = 0, utf16Length: Int = 0, totalUTF16Length: Int = 0) {
        let clampedTotal = max(0, totalUTF16Length)
        let clampedLocation = min(max(0, utf16Location), clampedTotal)
        let maxLength = max(0, clampedTotal - clampedLocation)
        self.utf16Location = clampedLocation
        self.utf16Length = min(max(0, utf16Length), maxLength)
        self.totalUTF16Length = clampedTotal
    }

    public var fractionCompleted: Double {
        guard totalUTF16Length > 0 else { return 0 }
        let end = min(totalUTF16Length, utf16Location + utf16Length)
        return Double(end) / Double(totalUTF16Length)
    }

    public var nsRange: NSRange {
        NSRange(location: utf16Location, length: utf16Length)
    }
}

/// Generation-tagged playback lifecycle state for `SpeechSynthesisCoordinator`.
public enum SpeechSynthesisState: Equatable, Sendable {
    case idle
    case preparing(generation: SessionGeneration)
    case speaking(generation: SessionGeneration, progress: SpeechSynthesisProgress)
    case pausing(generation: SessionGeneration, progress: SpeechSynthesisProgress)
    case paused(generation: SessionGeneration, progress: SpeechSynthesisProgress)
    case resuming(generation: SessionGeneration, progress: SpeechSynthesisProgress)
    case stopping(generation: SessionGeneration)

    public var generation: SessionGeneration? {
        switch self {
        case .idle:
            return nil
        case .preparing(let generation),
             .speaking(let generation, _),
             .pausing(let generation, _),
             .paused(let generation, _),
             .resuming(let generation, _),
             .stopping(let generation):
            return generation
        }
    }

    public var isActive: Bool {
        switch self {
        case .idle:
            return false
        case .preparing, .speaking, .pausing, .paused, .resuming, .stopping:
            return true
        }
    }

    public var progress: SpeechSynthesisProgress? {
        switch self {
        case .speaking(_, let progress),
             .pausing(_, let progress),
             .paused(_, let progress),
             .resuming(_, let progress):
            return progress
        case .idle, .preparing, .stopping:
            return nil
        }
    }
}

/// Immutable request parameters for one volatile speech synthesis utterance.
public struct SpeechSynthesisRequest: Equatable, Sendable {
    public let text: String
    public let voiceIdentifier: String?
    public let rate: Float
    public let pitchMultiplier: Float
    public let volume: Float
    public let privacyRoute: PrivacyRoute

    public init(
        text: String,
        voiceIdentifier: String? = nil,
        rate: Float = VoicePreferences.defaultSpeechSynthesisRate,
        pitchMultiplier: Float = VoicePreferences.defaultSpeechSynthesisPitch,
        volume: Float = VoicePreferences.defaultSpeechSynthesisVolume,
        privacyRoute: PrivacyRoute = .onDeviceOnly
    ) {
        self.text = text
        self.voiceIdentifier = voiceIdentifier
        self.rate = rate
        self.pitchMultiplier = pitchMultiplier
        self.volume = volume
        self.privacyRoute = privacyRoute
    }
}

/// Typed, content-free synthesis failures and refusals.
/// Never carries spoken text or user-controlled strings so diagnostics remain content-free.
public enum SpeechSynthesisFailure: Error, Equatable, Sendable {
    case disabled
    case emptyText
    case exceedsByteLimit(byteCount: Int, limit: Int)
    case secretRefused
    case secureInputActive
    case accessibilityUntrusted
    case privacyRouteDenied
    case noPermittedVoice
    case voiceNotPermitted
    case synthesizerUnavailable
    case localTTSUnavailable
    case outputDeviceUnavailable
    case routeRecoveryExhausted
    case invalidState

    /// Content-free diagnostic label for admission and failure logs.
    public var diagnosticLabel: String {
        switch self {
        case .disabled:
            return "disabled"
        case .emptyText:
            return "emptyText"
        case .exceedsByteLimit:
            return "exceedsByteLimit"
        case .secretRefused:
            return "secretRefused"
        case .secureInputActive:
            return "secureInputActive"
        case .accessibilityUntrusted:
            return "accessibilityUntrusted"
        case .privacyRouteDenied:
            return "privacyRouteDenied"
        case .noPermittedVoice:
            return "noPermittedVoice"
        case .voiceNotPermitted:
            return "voiceNotPermitted"
        case .synthesizerUnavailable:
            return "synthesizerUnavailable"
        case .localTTSUnavailable:
            return "localTTSUnavailable"
        case .outputDeviceUnavailable:
            return "outputDeviceUnavailable"
        case .routeRecoveryExhausted:
            return "routeRecoveryExhausted"
        case .invalidState:
            return "invalidState"
        }
    }

    public var failureCode: FailureCode {
        switch self {
        case .disabled:
            return .synthesisDisabled
        case .secretRefused:
            return .synthesisSecretRefused
        case .secureInputActive:
            return .secureInputActive
        case .accessibilityUntrusted:
            return .accessibilityPermissionDenied
        case .exceedsByteLimit:
            return .synthesisInputTooLarge
        case .privacyRouteDenied, .noPermittedVoice, .voiceNotPermitted:
            return .synthesisVoiceNotPermitted
        case .outputDeviceUnavailable, .routeRecoveryExhausted:
            return .deviceChangeInterrupted
        case .localTTSUnavailable:
            return .endpointUnreachable
        case .emptyText, .synthesizerUnavailable, .invalidState:
            return .synthesisFailed
        }
    }

    public var recoverability: VoiceTerminalDiagnostic.Recoverability {
        switch self {
        case .disabled, .accessibilityUntrusted, .noPermittedVoice, .voiceNotPermitted,
             .localTTSUnavailable, .outputDeviceUnavailable:
            return .userActionRequired
        case .secretRefused, .secureInputActive, .exceedsByteLimit, .emptyText,
             .privacyRouteDenied, .synthesizerUnavailable, .routeRecoveryExhausted, .invalidState:
            return .notRecoverable
        }
    }

    public var localizationKey: String {
        switch self {
        case .disabled:
            return "voice.error.synthesisDisabled"
        case .secretRefused:
            return "voice.error.synthesisSecretRefused"
        case .secureInputActive:
            return "voice.error.synthesisSecureInput"
        case .accessibilityUntrusted:
            return "ai.selection.fail.axUntrusted"
        case .exceedsByteLimit:
            return "voice.error.synthesisInputTooLarge"
        case .privacyRouteDenied, .noPermittedVoice, .voiceNotPermitted:
            return "voice.error.synthesisVoiceNotPermitted"
        case .outputDeviceUnavailable, .routeRecoveryExhausted:
            return "voice.error.synthesisOutputInterrupted"
        case .localTTSUnavailable:
            return "voice.error.localTTSUnavailable"
        case .emptyText, .synthesizerUnavailable, .invalidState:
            return "voice.error.synthesisFailed"
        }
    }

    public func terminalDiagnostic(recordedAt: Date = Date()) -> VoiceTerminalDiagnostic {
        VoiceTerminalDiagnostic.synthesisFailure(
            code: failureCode,
            recoverability: recoverability,
            recordedAt: recordedAt
        )
    }
}

/// Delegate events emitted by the synthesizer backend, always paired with a `SessionGeneration`.
public enum SpeechSynthesisDelegateEvent: Equatable, Sendable {
    case didStart
    case willSpeak(utf16Location: Int, utf16Length: Int)
    case didPause
    case didContinue
    case didFinish
    case didCancel
    case didFail(SpeechSynthesisFailure)
}

/// Lifecycle state of a single logical speech playback handle.
public enum SpeechUtteranceLifecycleState: Equatable, Sendable {
    case pending
    case speaking
    case paused
    case finished
    case preempted
    case failed(SpeechSynthesisFailure)

    public var isTerminal: Bool {
        switch self {
        case .finished, .preempted, .failed:
            return true
        case .pending, .speaking, .paused:
            return false
        }
    }

    public var isActive: Bool {
        switch self {
        case .pending, .speaking, .paused:
            return true
        case .finished, .preempted, .failed:
            return false
        }
    }
}
