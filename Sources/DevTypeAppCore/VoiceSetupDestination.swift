import AppKit
import ExpanderEngine

/// A card section inside DevType's Voice preferences pane that a setup action can scroll into view.
public enum VoicePreferencesSection: Equatable, Sendable {
    case speechOutput
    case localTTS
}

/// The one place a blocked dictation or speech failure sends the user to fix it.
public enum VoiceSetupDestination: Equatable, Sendable {
    /// A Privacy & Security pane in System Settings.
    case systemSettings(PermissionKind)
    /// DevType's own Voice pane: keys, models, consent and engine choice.
    case voicePreferences
    /// A specific card inside DevType's Voice pane (e.g. Speech Output or Local Neural Speech).
    case voicePreferencesSection(VoicePreferencesSection)
    /// The Sound pane in System Settings, where the input or output device is chosen.
    case soundSettings

    @MainActor
    static func open(_ destination: VoiceSetupDestination) {
        switch destination {
        case .systemSettings(let kind):
            SettingsDeepLinker.shared.open(for: kind) { result in
                guard !result.didOpen else { return }
                let copy = PermissionCopy.localized(using: LocalizationManager.shared)
                ToastPanel.show(
                    copy.settingsOpenFailureMessage(for: kind),
                    symbol: "exclamationmark.triangle.fill",
                    preempt: true
                )
            }
        case .voicePreferences:
            (NSApp.delegate as? AppDelegate)?.openPreferences(nil, tab: .voice)
        case .voicePreferencesSection(let section):
            (NSApp.delegate as? AppDelegate)?.openPreferences(nil, tab: .voice, voiceSection: section)
        case .soundSettings:
            SystemSettingsPaneOpener.shared.open(.sound)
        }
    }
}

/// Copy and remedy for a dictation stopped by a macOS permission.
///
/// macOS reports "denied" and "restricted" separately and only one of them has a switch the user
/// can turn on, so the message and the button both have to depend on which it was.
struct VoicePermissionFailurePresentation: Equatable {
    let messageKey: String
    let destination: VoiceSetupDestination?

    static func microphone(
        _ status: DurableVoiceCapture.MicrophonePermissionStatus
    ) -> VoicePermissionFailurePresentation {
        switch status {
        case .restricted:
            return .init(messageKey: "voice.error.microphoneRestricted", destination: nil)
        case .authorized, .denied, .notDetermined:
            return .init(
                messageKey: "voice.error.microphoneDenied",
                destination: .systemSettings(.microphone)
            )
        }
    }

    static func speechRecognition(
        _ status: SpeechAuthorization.Status
    ) -> VoicePermissionFailurePresentation {
        switch status {
        case .restricted:
            // System Settings cannot lift the restriction, but another engine works without it.
            return .init(
                messageKey: "voice.error.speechRecognitionRestricted",
                destination: .voicePreferences
            )
        case .authorized, .denied, .notDetermined:
            return .init(
                messageKey: "voice.error.speechRecognitionDenied",
                destination: .systemSettings(.speechRecognition)
            )
        }
    }
}

/// What dictation preflight reads from the system before it opens the microphone. Injected so
/// tests cover every permission answer without the real Keychain, TCC prompts or model folder.
struct VoiceDictationPreflightEnvironment: Sendable {
    var geminiKeyState: @Sendable () -> ProviderAPIKeyStore.ReadState = {
        GeminiAPIKeyStore.readState()
    }

    var whisperModelIsPresent: @Sendable () -> Bool = {
        let url = WhisperModelCatalog.fileURL(for: VoicePreferences.whisperModel)
        return FileManager.default.fileExists(atPath: url.path)
    }

    var whisperModelIsDownloading: @MainActor @Sendable () -> Bool = {
        AsyncOperationCenter.shared.isRunning(.whisperModelDownload)
    }

    var microphoneStatus: @Sendable () -> DurableVoiceCapture.MicrophonePermissionStatus = {
        DurableVoiceCapture.microphonePermissionStatus()
    }

    var requestMicrophone: @Sendable () async -> Bool = {
        await DurableVoiceCapture.requestMicrophonePermission()
    }

    var speechStatus: @Sendable () -> SpeechAuthorization.Status = {
        SpeechAuthorization.status()
    }

    var requestSpeech: @Sendable () async -> SpeechAuthorization.Status = {
        await SpeechAuthorization.request()
    }

    /// Live system reads except for the Keychain, which tests must never touch.
    static var withFakeGeminiKeyForTesting: VoiceDictationPreflightEnvironment {
        var environment = VoiceDictationPreflightEnvironment()
        environment.geminiKeyState = { .available("test-key") }
        return environment
    }
}
