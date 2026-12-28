import AppKit
import ExpanderEngine

/// The outside world the Voice pane's set-up controls talk to, gathered so tests can drive every
/// state without a prompt, a microphone, the Keychain, or System Settings.
struct VoiceSetupEnvironment {
    var permissionStatus: () -> VoicePermissionStatus
    var requestPermission: VoicePermissionsSectionView.RequestHandler
    /// Reports whether System Settings accepted the request.
    var openPrivacySettings: @MainActor (PermissionKind, @escaping (Bool) -> Void) -> Void
    var openSoundSettings: @MainActor () -> Void
    var inputDevice: () -> VoiceInputDevice
    var runMicrophoneTest: @Sendable (@escaping @Sendable (Float) -> Void) async -> MicrophoneLevelTester.Outcome
    var isVoiceOverRunning: @MainActor () -> Bool
    /// Speaks to VoiceOver and returns once it should be quiet again, or when the task is cancelled.
    var announceBeforeListening: @MainActor (String) async -> Void
    var isDictationActive: @MainActor () -> Bool
    var shortcutState: () -> VoiceSetupReadiness.ShortcutState
    var canDeliverText: () -> Bool
    var openPermissionRecovery: @MainActor () -> Void
    var readGeminiKey: () -> GeminiAPIKeyStore.ReadState
    var saveGeminiKey: (String) throws -> Void
    var deleteGeminiKey: () throws -> Void
    var validateGeminiKey: @Sendable (String) async -> APIKeyValidationResult
    var openURL: @MainActor (URL) -> Void

    static let live = VoiceSetupEnvironment(
        permissionStatus: { .live() },
        requestPermission: VoicePermissionsSectionView.liveRequest,
        openPrivacySettings: { kind, completion in
            SettingsDeepLinker.shared.open(for: kind) { completion($0.didOpen) }
        },
        openSoundSettings: { _ = SystemSettingsPaneOpener.shared.open(.sound) },
        inputDevice: { VoiceInputDevice.current() },
        runMicrophoneTest: { onLevel in await MicrophoneLevelTester.shared.run(onLevel: onLevel) },
        isVoiceOverRunning: { NSWorkspace.shared.isVoiceOverEnabled },
        announceBeforeListening: { await SpokenInstruction.announceAndPause($0) },
        isDictationActive: { VoiceDictationController.shared.isDictationActive },
        shortcutState: {
            let shortcut = HotkeyPreferences.voiceShortcut
            return .resolve(
                hasShortcut: shortcut != nil,
                isModifierOnly: shortcut?.modifierOnly != nil,
                shortcutsDisabled: HotkeyPreferences.shortcutsDisabled,
                isEventTapRunning: EventTapEngine.shared.isTapRunning
            )
        },
        canDeliverText: { PermissionProbe().canUseAX() },
        openPermissionRecovery: { (NSApp.delegate as? AppDelegate)?.openPermissionRecovery(nil) },
        readGeminiKey: { GeminiAPIKeyStore.readState() },
        saveGeminiKey: { try GeminiAPIKeyStore.save($0) },
        deleteGeminiKey: { try GeminiAPIKeyStore.delete() },
        validateGeminiKey: { await GeminiTranscriptionClient.shared.validateAPIKeyDetailed($0) },
        openURL: { _ = NSWorkspace.shared.open($0) }
    )
}
