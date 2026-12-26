import Foundation

/// Whether dictation can start and finish with the selected engine, and what is still missing.
///
/// Every answer is an input, so one resolver serves any surface that asks. It describes setup
/// only: `VoicePermissionPolicy` and the provider probes still decide what a session may do.
public struct VoiceSetupReadiness: Equatable, Sendable {
    /// What the selected engine itself needs before it can transcribe.
    public enum EngineAsset: String, CaseIterable, Sendable {
        case ready
        case checking
        case downloading
        /// Local Whisper has no usable model file.
        case needsModel
        /// The Whisper model understands only English and another language is selected.
        case needsMultilingualModel
        /// Apple Speech has an on-device model for the language that is not installed.
        case needsDownload
        case needsKey
        case needsConsent
        case keychainUnavailable
        /// The engine should work later without anything changing, such as after a resource shortage.
        case temporarilyUnavailable
        /// The engine cannot run here with the current language.
        case unavailable
    }

    public enum ShortcutState: String, CaseIterable, Sendable {
        case ok
        case unbound
        /// "Enable shortcuts" is off in the status menu.
        case disabledGlobally
        /// A bare modifier key is bound, and only the event tap can see one.
        case needsEventTap

        public static func resolve(
            hasShortcut: Bool,
            isModifierOnly: Bool,
            shortcutsDisabled: Bool,
            isEventTapRunning: Bool
        ) -> ShortcutState {
            if shortcutsDisabled { return .disabledGlobally }
            guard hasShortcut else { return .unbound }
            return isModifierOnly && !isEventTapRunning ? .needsEventTap : .ok
        }
    }

    public enum Requirement: String, CaseIterable, Sendable {
        case microphone
        case speechRecognition
        case engine
        case textDelivery
        case shortcut
    }

    public enum ItemState: Sendable, Equatable {
        case satisfied
        case missing
        /// Dictation works without it: the live preview is lost, or it starts from the menu bar.
        case optional
        /// Device management or Screen Time decides, so the user has no step to take.
        case blocked
        /// Still being checked, or a download that finishes by itself.
        case pending
    }

    public struct Item: Equatable, Sendable {
        public let requirement: Requirement
        public let state: ItemState

        public init(requirement: Requirement, state: ItemState) {
            self.requirement = requirement
            self.state = state
        }
    }

    public enum Overall: String, Sendable {
        case ready
        case checking
        case needsAction
        case blocked
    }

    public let overall: Overall
    /// In the order a user would fix them. A requirement the engine does not have is left out.
    public let items: [Item]
    public let engineAsset: EngineAsset
    public let shortcutState: ShortcutState

    public func state(of requirement: Requirement) -> ItemState? {
        items.first { $0.requirement == requirement }?.state
    }

    public static func resolve(
        engine: TranscriptionEngine,
        microphone: DurableVoiceCapture.MicrophonePermissionStatus,
        speech: SpeechAuthorization.Status,
        liveRecognitionRequested: Bool,
        engineAsset: EngineAsset,
        shortcutState: ShortcutState,
        canDeliverText: Bool
    ) -> VoiceSetupReadiness {
        var items = [Item(requirement: .microphone, state: microphoneState(microphone))]
        if let speechState = speechState(
            engine: engine,
            speech: speech,
            liveRecognitionRequested: liveRecognitionRequested
        ) {
            items.append(Item(requirement: .speechRecognition, state: speechState))
        }
        items.append(Item(requirement: .engine, state: assetState(engineAsset)))
        items.append(Item(requirement: .textDelivery, state: canDeliverText ? .satisfied : .missing))
        items.append(Item(requirement: .shortcut, state: itemState(for: shortcutState)))

        // A block comes first: no other step makes dictation work until someone else lifts it.
        // A missing step comes before a check, because the check cannot make it go away.
        let states = items.map(\.state)
        let overall: Overall
        if states.contains(.blocked) {
            overall = .blocked
        } else if states.contains(.missing) {
            overall = .needsAction
        } else if states.contains(.pending) {
            overall = .checking
        } else {
            overall = .ready
        }
        return VoiceSetupReadiness(
            overall: overall,
            items: items,
            engineAsset: engineAsset,
            shortcutState: shortcutState
        )
    }

    private static func microphoneState(
        _ status: DurableVoiceCapture.MicrophonePermissionStatus
    ) -> ItemState {
        switch status {
        case .authorized: return .satisfied
        case .notDetermined, .denied: return .missing
        case .restricted: return .blocked
        }
    }

    /// Nil when neither the transcript nor the preview would use Apple Speech.
    private static func speechState(
        engine: TranscriptionEngine,
        speech: SpeechAuthorization.Status,
        liveRecognitionRequested: Bool
    ) -> ItemState? {
        if !engine.usesAppleSpeechForFinalTranscript {
            guard liveRecognitionRequested else { return nil }
            return speech == .authorized ? .satisfied : .optional
        }
        switch speech {
        case .authorized: return .satisfied
        case .notDetermined, .denied: return .missing
        case .restricted: return .blocked
        }
    }

    private static func itemState(for shortcut: ShortcutState) -> ItemState {
        switch shortcut {
        case .ok: return .satisfied
        // Both can be deliberate, and the status menu still starts a dictation.
        case .unbound, .disabledGlobally: return .optional
        case .needsEventTap: return .missing
        }
    }

    private static func assetState(_ asset: EngineAsset) -> ItemState {
        switch asset {
        case .ready: return .satisfied
        case .checking, .downloading: return .pending
        case .needsModel, .needsMultilingualModel, .needsDownload, .needsKey, .needsConsent,
             .keychainUnavailable, .temporarilyUnavailable, .unavailable:
            return .missing
        }
    }
}
