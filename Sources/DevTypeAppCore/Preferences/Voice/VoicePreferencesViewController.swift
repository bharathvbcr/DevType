import AppKit
import ExpanderEngine

// MARK: - Voice & Smart Dictation

/// Permissions, transcription engines and their providers, dictation options and diagnostics,
/// the voice shortcut, and the custom dictionary and voice triggers.
///
/// The controls and the state of every asynchronous provider operation live here. Each card's
/// builder, actions and helpers live beside it in `VoicePreferences+<Card>.swift`, which is why
/// these members are internal rather than private.
final class VoicePreferencesViewController: PreferencesPaneViewController, NSTextFieldDelegate {

    weak var hotkeyManager: HotkeyManager?
    weak var speechOutputCard: NSView?
    weak var localTTSCard: NSView?

    // Dictation Setup card
    let setupEnvironment: VoiceSetupEnvironment
    let voiceSetupHeadline = DevTypeTheme.makeLabel(
        "",
        style: .callout, weight: .semibold,
        color: DevTypeTheme.textSecondary,
        wrapping: true
    )
    lazy var voicePermissionsSection = VoicePermissionsSectionView(
        statusProvider: setupEnvironment.permissionStatus,
        requestHandler: setupEnvironment.requestPermission,
        showsHeader: false,
        context: {
            VoicePermissionsSectionView.EngineContext(
                engine: VoicePreferences.transcriptionEngine,
                liveRecognitionRequested: VoicePreferences.liveDeliveryMode.usesLiveRecognition
            )
        }
    )
    lazy var voiceMicrophoneRow = VoiceMicrophoneTestRow(loc: loc)
    let voiceEngineStepRow = VoiceSetupStepRow(frame: .zero)
    let voiceTextDeliveryStepRow = VoiceSetupStepRow(frame: .zero)
    let voiceShortcutStepRow = VoiceSetupStepRow(frame: .zero)
    /// The last headline that was a verdict rather than "checking".
    var lastVoiceSetupVerdict: String?
    var voiceMicrophoneTestTask: Task<Void, Never>?
    var voiceMicrophoneTestGeneration = 0
    /// Whether a key is stored, never the key. Read once per reload.
    lazy var geminiCredential = GeminiCredentialDisplayState.resolve(setupEnvironment.readGeminiKey())

    let voiceModelPopup = DevTypeTheme.makePopUpButton()
    let voiceEngines = TranscriptionEngine.allCases
    let voiceTonePopup = DevTypeTheme.makePopUpButton()
    let voiceLanguagePopup = DevTypeTheme.makePopUpButton()
    let voiceLiveDeliveryPopup = DevTypeTheme.makePopUpButton()
    let voiceAudioRetentionPopup = DevTypeTheme.makePopUpButton()
    let voiceTranscriptRetentionPopup = DevTypeTheme.makePopUpButton()
    let voiceHistoryDiskCapPopup = DevTypeTheme.makePopUpButton()
    let voiceTracingSwitch = NSSwitch()
    let voiceTraceStatusLabel = DevTypeTheme.makeLabel(
        "",
        style: .micro,
        color: DevTypeTheme.textTertiary,
        wrapping: true
    )
    let voiceProofreadSwitch = NSSwitch()
    let appleSpeechAssetButton = DevTypeTheme.makeButton()
    weak var appleSpeechAssetRow: NSView?
    let whisperModelPopup = DevTypeTheme.makePopUpButton()
    let whisperDownloadButton = DevTypeTheme.makeButton()
    let whisperDeleteButton = DevTypeTheme.makeButton()
    let whisperModelStatusLabel = DevTypeTheme.makeLabel(
        "",
        style: .micro,
        color: DevTypeTheme.textTertiary,
        wrapping: true
    )
    let whisperLanguageNotice = DevTypeTheme.makeLabel(
        "",
        style: .micro, weight: .medium,
        color: DevTypeTheme.statusOrange,
        wrapping: true
    )
    let whisperMultilingualButton = CapsuleButton(title: "", style: .secondary)
    var whisperConfigContainer: NSView?
    lazy var whisperProgressRow = AsyncProgressRowView(
        operationCenter: operationCenter,
        kind: .whisperModelDownload,
        symbol: "waveform",
        caption: loc.s("activity.ops.continuesInMenuBar"),
        loc: loc
    )
    lazy var appleSpeechProgressRow = AsyncProgressRowView(
        operationCenter: operationCenter,
        kind: .appleSpeechInstall,
        symbol: "waveform.and.mic",
        caption: loc.s("activity.ops.continuesInMenuBar"),
        loc: loc
    )
    let voiceAutoPunctuateSwitch = NSSwitch()
    let voiceDisfluenciesSwitch = NSSwitch()
    let voiceSoundFeedbackSwitch = NSSwitch()
    let voiceVerbatimSwitch = NSSwitch()
    let voicePerAppToneTable = NSTableView()
    let voicePerAppToneEmptyLabel = DevTypeTheme.makeLabel(
        "",
        style: .caption,
        color: DevTypeTheme.textTertiary
    )
    let voicePerAppBundleField = NSTextField()
    let voicePerAppTonePopup = DevTypeTheme.makePopUpButton()
    var voicePerAppToneEntries: [(bundleID: String, tone: ToneCategory)] = []
    var voiceShortcutRecorder: ShortcutRecorderView?
    let voiceActivationModeControl = DevTypeTheme.makeSegmentedControl()
    var voiceQuickPickGroup: AccessibleChipRadioGroup?
    var voiceQuickPickButtons: [VoiceModifierKey: CapsuleButton] = [:]
    let voiceFnTipLabel = DevTypeTheme.makeLabel(
        "",
        style: .micro,
        color: DevTypeTheme.textTertiary,
        wrapping: true
    )
    /// Shown while the dictation shortcut cannot start a dictation, with the reason.
    let voiceShortcutNoticeRow = VoiceSetupStepRow(frame: .zero)
    let voiceDictionaryTable = NSTableView()
    let voiceDictionaryEmptyLabel = DevTypeTheme.makeLabel(
        "",
        style: .caption,
        color: DevTypeTheme.textTertiary
    )
    let voiceDictSpokenField = NSTextField()
    let voiceDictReplacementField = NSTextField()
    var voiceDictEntries: [(spoken: String, replacement: String)] = []
    let voiceTriggersTable = NSTableView()
    let voiceTriggersEmptyLabel = DevTypeTheme.makeLabel(
        "",
        style: .caption,
        color: DevTypeTheme.textTertiary
    )
    let voiceTriggerPhraseField = NSTextField()
    let voiceTriggerActionPopup = DevTypeTheme.makePopUpButton()
    var voiceTriggerEntries: [(phrase: String, action: String)] = []
    var voiceEngineInventoryRows: [TranscriptionEngine: AccessibleInventoryRow] = [:]
    var voiceEngineStatusLabels: [TranscriptionEngine: NSTextField] = [:]
    var appleSpeechReadiness: ProviderReadiness?
    var appleSpeechAnalyzerReadiness: ProviderReadiness?
    var resolvedAppleSpeechProviderID: String?
    var localAICorrectionProviderID: String?
    var appleSpeechReadinessRefresh = AppleSpeechReadinessRefreshLifecycle()
    var appleSpeechReadinessTask: Task<Void, Never>?
    var whisperModelStatus: WhisperModelStatus?
    var whisperInstalledModelIDs: Set<String> = []
    var whisperTotalDiskUsageBytes: Int64 = 0
    var whisperReadinessRefresh = EndpointBoundRefreshLifecycle()
    var whisperReadinessTask: Task<Void, Never>?
    let operationCenter: AsyncOperationCenter
    private var operationCenterObserverToken: UUID?
    private let syncedPreferencesStore: SyncedPreferencesStore
    private var syncedPreferencesListenerToken: UUID?
    private var wasWhisperDownloadActive = false
    private var wasAppleSpeechInstallActive = false
    let onLocalizationBlockingOperationDidEnd: (() -> Void)?

    // Voice Engine & API Settings
    let geminiAPIKeyField = NSSecureTextField()
    let geminiCloudConsentSwitch = NSSwitch()
    var geminiKeyStatusPill: PillBadgeView?
    var geminiKeySaveButton: CapsuleButton?
    var geminiKeyDeleteButton: CapsuleButton?
    var geminiKeySaveAnywayButton: CapsuleButton?
    var geminiKeyActionBar: AdaptiveButtonBar?
    var geminiUnverifiedKeyOffer: GeminiUnverifiedKeyOffer?
    var geminiKeyValidationLifecycle = GeminiKeyValidationLifecycle()
    var geminiKeyValidationTask: Task<Void, Never>?
    let geminiConfigContainer = NSStackView()
    let localLLMEndpointField = NSTextField()
    let localLLMModelPopup = DevTypeTheme.makePopUpButton()
    let localLLMModelField = NSTextField()
    var localLLMScanButton: CapsuleButton?
    var localLLMStatusPill: PillBadgeView?
    let localLLMConfigContainer = NSStackView()
    var localModelScanRefresh = EndpointBoundRefreshLifecycle()
    var localModelScanTask: Task<Void, Never>?

    // Speech Output controls
    let speechSynthesizer: SpeechSynthesizing
    let voiceSpeechEnabledSwitch = NSSwitch()
    var voiceSpeechStatusPill: PillBadgeView?
    let speechControlsContainer = NSStackView()
    let speechDisabledNoticeLabel = DevTypeTheme.makeLabel(
        "",
        style: .micro,
        color: DevTypeTheme.textTertiary,
        wrapping: true
    )
    let voiceSpeechVoicePopup = DevTypeTheme.makePopUpButton()
    let voiceSpeechProviderControl = DevTypeTheme.makeSegmentedControl()
    let voiceSpeechScopeControl = DevTypeTheme.makeSegmentedControl()
    let voiceSpeechUnavailableContainer = NSStackView()
    let voiceSpeechUnavailableLabel = DevTypeTheme.makeLabel(
        "",
        style: .micro,
        weight: .medium,
        color: DevTypeTheme.statusOrange,
        wrapping: true
    )
    var voiceSpeechUseLocalDefaultButton: CapsuleButton?
    var voiceSpeechSwitchAllMacsDefaultButton: CapsuleButton?
    var voiceSpeechUnavailableFollowSyncedButton: CapsuleButton?
    var voiceSpeechUnavailableButtonBar: AdaptiveButtonBar?
    var voiceSpeechUnavailableButtonBarForTesting: AdaptiveButtonBar? { voiceSpeechUnavailableButtonBar }
    let voiceSpeechLocalOverrideContainer = NSStackView()
    let voiceSpeechLocalOverrideLabel = DevTypeTheme.makeLabel(
        "",
        style: .micro,
        color: DevTypeTheme.textSecondary,
        wrapping: true
    )
    var voiceSpeechClearLocalOverrideButton: CapsuleButton?
    let voiceSpeechAutoDetectLanguageSwitch = NSSwitch()
    var voiceSpeechAvailableVoices: [SpeechVoiceDescriptor] = []
    let voiceSpeechRatePresetsControl = DevTypeTheme.makeSegmentedControl()
    let voiceSpeechRateSlider = NSSlider()
    let voiceSpeechPitchSlider = NSSlider()
    let voiceSpeechVolumeSlider = NSSlider()
    let voiceSpeechRateValueLabel = DevTypeTheme.makeLabel(
        "",
        style: .caption2, family: .monospaced,
        color: DevTypeTheme.textSecondary
    )
    let voiceSpeechPitchValueLabel = DevTypeTheme.makeLabel(
        "",
        style: .caption2, family: .monospaced,
        color: DevTypeTheme.textSecondary
    )
    let voiceSpeechVolumeValueLabel = DevTypeTheme.makeLabel(
        "",
        style: .caption2, family: .monospaced,
        color: DevTypeTheme.textSecondary
    )
    var voiceSpeechRateSliderRow: AccessibleSliderRow?
    var voiceSpeechPitchSliderRow: AccessibleSliderRow?
    var voiceSpeechVolumeSliderRow: AccessibleSliderRow?
    var voiceSpeechPreviewButton: CapsuleButton?
    var voiceSpeechResetButton: CapsuleButton?
    let speechPreviewErrorLabel = DevTypeTheme.makeLabel(
        "",
        style: .micro,
        weight: .medium,
        color: DevTypeTheme.statusOrange,
        wrapping: true
    )
    var speechPreviewRestartWorkItem: DispatchWorkItem?
    let speechPreviewDebounceDelay: TimeInterval

    // Local Neural TTS (loopback speech synthesis)
    let localTTSUseProviderSwitch = NSSwitch()
    let localTTSEndpointField = NSTextField()
    let localTTSModelField = NSTextField()
    let localTTSVoiceField = NSTextField()
    var localTTSProbeButton: CapsuleButton?
    var localTTSStatusPill: PillBadgeView?
    var localTTSEndpointRow: AdaptiveFlowRow?
    var localTTSEndpointRowForTesting: AdaptiveFlowRow? { localTTSEndpointRow }
    var localTTSReadinessDisplayState: LocalTTSReadinessDisplayState = .idle
    var localTTSReadinessRefresh = EndpointBoundRefreshLifecycle()
    var localTTSReadinessTask: Task<Void, Never>?

    init(
        operationCenter: AsyncOperationCenter = .shared,
        onLocalizationBlockingOperationDidEnd: (() -> Void)? = nil,
        speechSynthesizer: SpeechSynthesizing = VoiceSpeechController.shared.makePreviewSynthesizer(),
        speechPreviewDebounceDelay: TimeInterval = 0.15,
        syncedPreferencesStore: SyncedPreferencesStore = .shared,
        setupEnvironment: VoiceSetupEnvironment = .live
    ) {
        self.operationCenter = operationCenter
        self.onLocalizationBlockingOperationDidEnd = onLocalizationBlockingOperationDidEnd
        self.speechSynthesizer = speechSynthesizer
        self.speechPreviewDebounceDelay = max(0, speechPreviewDebounceDelay)
        self.syncedPreferencesStore = syncedPreferencesStore
        self.setupEnvironment = setupEnvironment
        super.init()
        wasWhisperDownloadActive = operationCenter.isRunning(.whisperModelDownload)
        wasAppleSpeechInstallActive = operationCenter.isRunning(.appleSpeechInstall)
        operationCenterObserverToken = operationCenter.addObserver(deliverInitial: false) { [weak self] _ in
            self?.handleOperationCenterUpdate()
        }
        syncedPreferencesListenerToken = syncedPreferencesStore.addListener { [weak self] in
            guard let self, self.isViewLoaded else { return }
            self.reloadSpeechOutputControls()
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        if let operationCenterObserverToken {
            operationCenter.removeObserver(operationCenterObserverToken)
        }
        if let syncedPreferencesListenerToken {
            syncedPreferencesStore.removeListener(syncedPreferencesListenerToken)
        }
        speechPreviewRestartWorkItem?.cancel()
        speechPreviewRestartWorkItem = nil
        speechSynthesizer.onLifecycleStateChanged = nil
        speechSynthesizer.onSpeakingStateChanged = nil
        speechSynthesizer.stop()
        appleSpeechReadinessTask?.cancel()
        whisperReadinessTask?.cancel()
        localModelScanTask?.cancel()
        localTTSReadinessTask?.cancel()
        geminiKeyValidationTask?.cancel()
        voiceMicrophoneTestTask?.cancel()
    }

    /// Cancels every view-scoped provider operation this pane owns. Coordinator-owned
    /// downloads (Whisper model download and Apple Speech install) deliberately survive
    /// closing Preferences and remain observable from the menu bar and reopened Preferences.
    func retireLiveOperations() {
        stopSpeechPreview()
        cancelMicrophoneTest()
        lastVoiceSetupVerdict = nil
        appleSpeechReadinessTask?.cancel()
        appleSpeechReadinessTask = nil
        appleSpeechReadinessRefresh.invalidate()
        invalidateGeminiKeyValidation(resetPresentation: false)
        invalidateLocalModelScan(resetPresentation: true)
        invalidateLocalTTSReadiness(resetPresentation: true)
        whisperReadinessTask?.cancel()
        whisperReadinessTask = nil
        whisperReadinessRefresh.invalidate()
        whisperModelStatus = nil
        invalidateWhisperActions()
    }

    var blocksLocalizationReplacement: Bool {
        geminiKeyValidationLifecycle.isActive
            || operationCenter.hasPreferencesLocalizationBlockingOperation
    }

    private func handleOperationCenterUpdate() {
        let whisperDownloading = operationCenter.isRunning(.whisperModelDownload)
        let appleInstalling = operationCenter.isRunning(.appleSpeechInstall)
        let whisperEnded = wasWhisperDownloadActive && !whisperDownloading
        let appleEnded = wasAppleSpeechInstallActive && !appleInstalling
        wasWhisperDownloadActive = whisperDownloading
        wasAppleSpeechInstallActive = appleInstalling

        if isViewLoaded {
            applyWhisperReadinessPresentation()
            applyAppleSpeechAssetPresentation()
            if whisperEnded {
                refreshWhisperReadiness()
            }
            if appleEnded {
                refreshAppleSpeechReadiness()
            }
        }
        if whisperEnded || appleEnded {
            onLocalizationBlockingOperationDidEnd?()
        }
    }

    override func build(into stack: NSStackView) {
        let setupCard = makeVoiceSetupCard()
        let modelsCard = makeVoiceModelsCard()
        let localTTSCard = makeLocalTTSCard()
        let optionsCard = makeVoiceOptionsCard()
        let historyCard = makeVoiceHistoryCard()
        let perAppToneCard = makeVoicePerAppToneCard()
        let hotkeyCard = makeVoiceHotkeyCard()
        let dictCard = makeVoiceDictionaryCard()
        let triggersCard = makeVoiceTriggersCard()
        let speechOutputCard = makeVoiceSpeechOutputCard()

        self.speechOutputCard = speechOutputCard
        self.localTTSCard = localTTSCard
        let cards = [
            setupCard,
            modelsCard,
            optionsCard,
            historyCard,
            perAppToneCard,
            hotkeyCard,
            dictCard,
            triggersCard,
            speechOutputCard,
            localTTSCard
        ]
        for card in cards {
            stack.addArrangedSubview(card)
        }
        pinWidth(of: cards, to: stack)
    }

    func card(for section: VoicePreferencesSection) -> NSView? {
        switch section {
        case .speechOutput:
            return speechOutputCard
        case .localTTS:
            return localTTSCard
        }
    }

    func scrollToSection(_ section: VoicePreferencesSection) {
        guard isViewLoaded,
              let scroll = view as? NSScrollView,
              let document = scroll.documentView,
              let targetCard = card(for: section) else { return }
        scroll.layoutSubtreeIfNeeded()
        document.layoutSubtreeIfNeeded()
        let cardRect = targetCard.convert(targetCard.bounds, to: document)
        let maxY = max(0, document.bounds.height - scroll.contentView.bounds.height)
        let targetY = min(max(0, cardRect.minY - 12), maxY)
        scroll.contentView.scroll(to: NSPoint(x: 0, y: targetY))
        scroll.reflectScrolledClipView(scroll.contentView)
    }

    override func reload() {
        guard isViewLoaded else { return }

        let speechAuthorization = setupEnvironment.permissionStatus().speechStatus
        let currentEngine = VoicePreferences.transcriptionEngine
        if let index = TranscriptionEngine.allCases.firstIndex(of: currentEngine) {
            voiceModelPopup.selectItem(at: index)
        }

        // One keychain read per reload, shared by the credential pill, the engine rows and set-up.
        refreshGeminiCredentialPresentation(state: setupEnvironment.readGeminiKey())
        updateGeminiKeySaveAvailability()
        geminiCloudConsentSwitch.state = VoicePreferences.hasCloudAudioConsent ? .on : .off

        // A previous capability result may be stale after a locale/TCC/system-resource change.
        // Show Checking until this refresh's probe earns Ready again.
        appleSpeechReadiness = nil
        localAICorrectionProviderID = nil
        whisperModelStatus = nil
        for engine in voiceEngines {
            let presentation = voiceEngineStatus(for: engine, speechAuthorization: speechAuthorization)
            voiceEngineInventoryRows[engine]?.updateStatus(
                text: presentation.text,
                color: presentation.color,
                detail: presentation.detail
            )
        }
        refreshAppleSpeechReadiness()
        refreshWhisperReadiness()

        geminiConfigContainer.isHidden = currentEngine != .gemini
        localLLMConfigContainer.isHidden = currentEngine != .localLLM

        if localLLMEndpointField.stringValue.isEmpty {
            localLLMEndpointField.stringValue = VoicePreferences.localLLMEndpoint.absoluteString
        }
        refreshLocalLLMModelsPopup()

        if localTTSEndpointField.currentEditor() == nil {
            localTTSEndpointField.stringValue = VoicePreferences.localTTSEndpoint.absoluteString
        }
        if localTTSModelField.currentEditor() == nil {
            localTTSModelField.stringValue = VoicePreferences.localTTSModel
        }
        if localTTSVoiceField.currentEditor() == nil {
            localTTSVoiceField.stringValue = VoicePreferences.localTTSVoice
        }
        applyLocalTTSReadinessPresentation()
        applyLocalTTSActiveProviderPresentation()

        let currentTone = VoicePreferences.tone
        if let index = DictationTone.allCases.firstIndex(of: currentTone) {
            voiceTonePopup.selectItem(at: index)
        }

        let currentLanguage = VoicePreferences.dictationLanguage
        if let index = DictationLanguage.curatedOptions.firstIndex(of: currentLanguage) {
            voiceLanguagePopup.selectItem(at: index)
        } else {
            voiceLanguagePopup.selectItem(at: 1) // .system
        }

        if let index = VoicePreferences.LiveDeliveryMode.allCases
            .firstIndex(of: VoicePreferences.liveDeliveryMode) {
            voiceLiveDeliveryPopup.selectItem(at: index)
        }
        let traceRecorder = VoiceDiagnosticsRecorder.shared
        voiceTracingSwitch.state = traceRecorder.isEnabled ? .on : .off
        let traceHealth = traceRecorder.ioHealth
        if case .failed = traceHealth.terminalDelete {
            updateVoiceTraceStatus(
                "prefs.voice.terminalDiagnostics.status.deleteFailed",
                warning: true
            )
        } else if case .failed = traceHealth.delete {
            updateVoiceTraceStatus("prefs.voice.tracing.status.deleteFailed", warning: true)
        } else if traceRecorder.isEnabled, case .failed = traceHealth.write {
            updateVoiceTraceStatus("prefs.voice.tracing.status.incomplete", warning: true)
        } else {
            updateVoiceTraceStatus(
                traceRecorder.isEnabled
                    ? "prefs.voice.tracing.status.on"
                    : "prefs.voice.tracing.status.off",
                warning: false
            )
        }
        voiceProofreadSwitch.state = VoicePreferences.isProofreadBeforeInsertEnabled ? .on : .off
        voiceVerbatimSwitch.state = VoicePreferences.isVerbatimModeEnabled ? .on : .off
        voiceAutoPunctuateSwitch.state = VoicePreferences.isAutoPunctuateEnabled ? .on : .off
        voiceDisfluenciesSwitch.state = VoicePreferences.isRemoveDisfluenciesEnabled ? .on : .off
        voiceSoundFeedbackSwitch.state = VoicePreferences.isSoundFeedbackEnabled ? .on : .off

        let overrides = VoicePreferences.perAppToneOverrides
        voicePerAppToneEntries = overrides.compactMap { bundleID, rawTone in
            guard let tone = ToneCategory(rawValue: rawTone) else { return nil }
            return (bundleID: bundleID, tone: tone)
        }.sorted { $0.bundleID < $1.bundleID }
        voicePerAppToneTable.reloadData()
        voicePerAppToneEmptyLabel.stringValue = voicePerAppToneEntries.isEmpty
            ? loc.s("prefs.voice.perAppTone.empty")
            : ""
        voicePerAppToneEmptyLabel.isHidden = !voicePerAppToneEntries.isEmpty
        refreshRemovalButton(for: voicePerAppToneTable)

        voiceShortcutRecorder?.setShortcut(HotkeyPreferences.voiceShortcut)
        refreshVoiceTriggerControls()
        refreshVoiceSetup()

        let dict = VoicePreferences.customDictionary
        voiceDictEntries = dict.map { (spoken: $0.key, replacement: $0.value) }.sorted { $0.spoken < $1.spoken }
        voiceDictionaryTable.reloadData()
        voiceDictionaryEmptyLabel.stringValue = voiceDictEntries.isEmpty ? loc.s("prefs.voice.dict.empty") : ""
        voiceDictionaryEmptyLabel.isHidden = !voiceDictEntries.isEmpty
        refreshRemovalButton(for: voiceDictionaryTable)

        let triggers = VoicePreferences.customVoiceTriggers
        voiceTriggerEntries = triggers.map { (phrase: $0.key, action: $0.value) }.sorted { $0.phrase < $1.phrase }
        voiceTriggersTable.reloadData()
        voiceTriggersEmptyLabel.stringValue = voiceTriggerEntries.isEmpty ? loc.s("prefs.voice.triggers.empty") : ""
        voiceTriggersEmptyLabel.isHidden = !voiceTriggerEntries.isEmpty
        refreshRemovalButton(for: voiceTriggersTable)

        reloadSpeechOutputControls()
        reloadHistoryRetentionControls()
    }

    func controlTextDidChange(_ notification: Notification) {
        guard let field = notification.object as? NSTextField else { return }
        if field === geminiAPIKeyField {
            // Editing the submitted draft is a newer user action. Cancellation is advisory; the
            // generation gate is what prevents the old response from saving or repainting later.
            invalidateGeminiKeyValidation(resetPresentation: true)
            updateGeminiKeySaveAvailability()
        } else if field === localLLMEndpointField {
            invalidateLocalModelScan(resetPresentation: true)
        } else if field === localTTSEndpointField {
            invalidateLocalTTSReadiness(resetPresentation: true)
        }
    }

    func controlTextDidEndEditing(_ notification: Notification) {
        guard let field = notification.object as? NSTextField else { return }
        if field === localTTSEndpointField {
            _ = commitLocalTTSEndpointField()
        } else if field === localTTSModelField {
            commitLocalTTSModelField()
        } else if field === localTTSVoiceField {
            commitLocalTTSVoiceField()
        }
    }

    // MARK: Dictionary and trigger lists

    override func numberOfRows(in tableView: NSTableView) -> Int {
        if tableView === voicePerAppToneTable { return voicePerAppToneEntries.count }
        if tableView === voiceDictionaryTable { return voiceDictEntries.count }
        if tableView === voiceTriggersTable { return voiceTriggerEntries.count }
        return 0
    }

    override func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let text: String
        if tableView === voicePerAppToneTable {
            guard voicePerAppToneEntries.indices.contains(row) else { return nil }
            let entry = voicePerAppToneEntries[row]
            switch tableColumn?.identifier.rawValue {
            case "voicePerAppBundleID": text = entry.bundleID
            case "voicePerAppTone": text = loc.s(entry.tone.localizationKey)
            default: return nil
            }
        } else if tableView === voiceDictionaryTable {
            guard voiceDictEntries.indices.contains(row) else { return nil }
            let entry = voiceDictEntries[row]
            switch tableColumn?.identifier.rawValue {
            case "voiceDictSpoken": text = entry.spoken
            case "voiceDictReplacement": text = entry.replacement
            default: return nil
            }
        } else if tableView === voiceTriggersTable {
            guard voiceTriggerEntries.indices.contains(row) else { return nil }
            let entry = voiceTriggerEntries[row]
            switch tableColumn?.identifier.rawValue {
            case "voiceTriggerPhrase": text = entry.phrase
            case "voiceTriggerAction": text = loc.s("ai.kind.\(entry.action)")
            default: return nil
            }
        } else {
            return nil
        }
        return makeRowLabel(
            in: tableView,
            column: tableColumn,
            text: text,
            style: .caption2,
            family: .system
        )
    }
}
