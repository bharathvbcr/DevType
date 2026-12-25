import ExpanderEngine
import Foundation

// MARK: - Engine state to setup state

extension VoiceSetupReadiness.EngineAsset {
    /// Apple Speech, and Local AI, whose cleanup stage never stops a dictation. The speech
    /// permission has its own row, and macOS will not report the model before it is granted.
    init(apple state: AppleSpeechReadinessDisplayState, isInstalling: Bool) {
        switch state {
        case .ready: self = .ready
        case .checking, .needsPermission, .denied, .restricted: self = .checking
        case .needsDownload: self = isInstalling ? .downloading : .needsDownload
        case .downloading: self = .downloading
        case .temporarilyUnavailable: self = .temporarilyUnavailable
        case .onDeviceUnavailable, .buildLacksSpeechAnalyzer: self = .unavailable
        }
    }

    init(whisper status: WhisperModelStatus?, isDownloading: Bool, fit: WhisperLanguageFit) {
        if isDownloading {
            self = .downloading
            return
        }
        // Before the file: a model that cannot do the job is not worth downloading.
        if fit == .englishOnlyForOtherLanguage {
            self = .needsMultilingualModel
            return
        }
        switch status {
        case nil: self = .checking
        case .verified: self = .ready
        case .missing, .unsupportedModel, .digestMismatch, .wrongSize, .changedDuringVerification, .unreadable:
            self = .needsModel
        }
    }

    init(gemini credential: GeminiCredentialDisplayState, hasConsent: Bool) {
        switch credential {
        case .missing: self = .needsKey
        case .unavailable: self = .keychainUnavailable
        case .configured: self = hasConsent ? .ready : .needsConsent
        }
    }
}

// MARK: - Whisper model and language

/// Whether the chosen Whisper model can transcribe the dictation language. The English-only models
/// decode everything as English, so the wrong pair fails quietly with a nonsense transcript.
enum WhisperLanguageFit: Equatable {
    case matches
    case englishOnlyForOtherLanguage
    /// Works when the speech happens to be English, which auto-detect cannot promise.
    case englishOnlyForAutoDetect

    static func resolve(
        modelID: String,
        language: DictationLanguage,
        systemLocale: Locale = .current
    ) -> WhisperLanguageFit {
        guard let model = WhisperModelCatalog.descriptor(for: modelID), !model.isMultilingual else {
            return .matches
        }
        switch language.whisperLanguageCode(systemLocale: systemLocale) {
        case "en": return .matches
        case "auto": return .englishOnlyForAutoDetect
        default: return .englishOnlyForOtherLanguage
        }
    }
}

enum WhisperSetupPolicy {
    /// The model to store when Local Whisper is chosen for the first time, or nil to leave things
    /// alone. A stored choice, or the default model already on disk, is the user's own set-up.
    static func initialModelID(
        storedModelID: String?,
        isDefaultModelOnDisk: Bool,
        language: DictationLanguage,
        systemLocale: Locale = .current
    ) -> String? {
        guard storedModelID == nil, !isDefaultModelOnDisk else { return nil }
        return WhisperModelCatalog.recommendedModelID(for: language, systemLocale: systemLocale)
    }

    /// Transcription Studio uses Whisper too, so cancelling a download and deleting models stay
    /// reachable while dictation uses another engine.
    static func showsModelManager(
        engine: TranscriptionEngine,
        isDownloading: Bool,
        hasModelsOnDisk: Bool
    ) -> Bool {
        engine == .whisperLocal || isDownloading || hasModelsOnDisk
    }
}

// MARK: - Dictation Setup card

/// Copy and actions for the Dictation Setup card. The permissions have rows of their own, so this
/// covers only the headline and the steps that are not permissions.
struct VoiceSetupPresentation: Equatable {
    enum Action: String, CaseIterable {
        case downloadWhisperModel
        case useMultilingualWhisperModel
        case installAppleSpeech
        case enterAPIKey
        case reviewConsent
        case tryAgain
        case chooseEngine
        case chooseShortcut
        case turnOnShortcuts
        case fixPermissions

        var titleKey: String {
            switch self {
            case .downloadWhisperModel, .installAppleSpeech: return "prefs.voice.appleAssets.install"
            case .useMultilingualWhisperModel: return "prefs.voice.whisper.useMultilingual"
            case .enterAPIKey: return "prefs.voice.setup.action.enterKey"
            case .reviewConsent: return "prefs.voice.setup.action.reviewConsent"
            case .tryAgain: return "prefs.voice.setup.action.tryAgain"
            case .chooseEngine: return "prefs.voice.setup.action.chooseEngine"
            case .chooseShortcut: return "prefs.voice.setup.action.chooseShortcut"
            case .turnOnShortcuts: return "prefs.voice.setup.action.turnOnShortcuts"
            case .fixPermissions: return "prefs.voice.setup.action.fixPermissions"
            }
        }
    }

    struct Step: Equatable {
        let text: String
        /// Nil while DevType is already doing the work.
        let action: Action?
    }

    /// The names the copy is built from, already localized.
    struct Names: Equatable {
        let engine: String
        let language: String
        let whisperModel: String
        /// Why an unavailable engine cannot run, when the engine's own row says more than this card.
        var unavailableDetail: String?
    }

    let overall: VoiceSetupReadiness.Overall
    let headline: String
    let engineStep: Step?
    let textDeliveryStep: Step?
    let shortcutStep: Step?

    static func make(
        _ readiness: VoiceSetupReadiness,
        names: Names,
        loc: LocalizationManager
    ) -> VoiceSetupPresentation {
        let delivery = readiness.state(of: .textDelivery) == .missing
            ? Step(text: loc.s("prefs.voice.setup.textDelivery"), action: .fixPermissions)
            : nil
        // Both come from the same permission, and one button fixes both.
        let isEventTapStepRedundant = delivery != nil && readiness.shortcutState == .needsEventTap
        return VoiceSetupPresentation(
            overall: readiness.overall,
            headline: loc.s(headlineKey(for: readiness.overall), names.engine),
            engineStep: engineStep(for: readiness.engineAsset, names: names, loc: loc),
            textDeliveryStep: delivery,
            shortcutStep: isEventTapStepRedundant ? nil : shortcutStep(for: readiness.shortcutState, loc: loc)
        )
    }

    private static func headlineKey(for overall: VoiceSetupReadiness.Overall) -> String {
        switch overall {
        case .ready: return "prefs.voice.setup.headline.ready"
        case .checking: return "prefs.voice.setup.headline.checking"
        case .needsAction: return "prefs.voice.setup.headline.needsAction"
        case .blocked: return "prefs.voice.setup.headline.blocked"
        }
    }

    private static func engineStep(
        for asset: VoiceSetupReadiness.EngineAsset,
        names: Names,
        loc: LocalizationManager
    ) -> Step? {
        switch asset {
        case .ready, .checking:
            return nil
        case .downloading:
            return Step(text: loc.s("prefs.voice.setup.engine.downloading"), action: nil)
        case .needsModel:
            return Step(
                text: loc.s("prefs.voice.setup.engine.needsModel", names.whisperModel),
                action: .downloadWhisperModel
            )
        case .needsMultilingualModel:
            return Step(
                text: loc.s("prefs.voice.whisper.englishOnly.otherLanguage", names.whisperModel, names.language),
                action: .useMultilingualWhisperModel
            )
        case .needsDownload:
            return Step(
                text: loc.s("prefs.voice.setup.engine.needsDownload", names.language),
                action: .installAppleSpeech
            )
        case .needsKey:
            return Step(text: loc.s("prefs.voice.setup.engine.needsKey"), action: .enterAPIKey)
        case .needsConsent:
            return Step(text: loc.s("prefs.voice.setup.engine.needsConsent"), action: .reviewConsent)
        case .keychainUnavailable:
            return Step(text: loc.s("prefs.voice.keychain.unavailable.message"), action: .tryAgain)
        case .temporarilyUnavailable:
            return Step(
                text: loc.s("prefs.voice.setup.engine.temporarilyUnavailable", names.engine),
                action: .tryAgain
            )
        case .unavailable:
            return Step(
                text: names.unavailableDetail ?? loc.s("prefs.voice.setup.engine.unavailable", names.engine),
                action: .chooseEngine
            )
        }
    }

    /// Shared with the Dictation Shortcut card, so both describe a dead shortcut the same way.
    static func shortcutStep(
        for state: VoiceSetupReadiness.ShortcutState,
        loc: LocalizationManager
    ) -> Step? {
        switch state {
        case .ok:
            return nil
        case .unbound:
            return Step(text: loc.s("prefs.voice.setup.shortcut.unbound"), action: .chooseShortcut)
        case .disabledGlobally:
            return Step(text: loc.s("prefs.voice.setup.shortcut.disabled"), action: .turnOnShortcuts)
        case .needsEventTap:
            return Step(text: loc.s("prefs.voice.hotkey.eventTapInactive"), action: .fixPermissions)
        }
    }
}
