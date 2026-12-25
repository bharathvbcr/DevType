import AppKit
import Carbon
import ExpanderEngine

// MARK: - AI

/// On-device AI transforms: enablement, backend provider, local LLM endpoint/model,
/// palette shortcut, assistant behavior, per-action output modes, and the typed-path allowlist.
final class AIPreferencesViewController: PreferencesPaneViewController, NSTextFieldDelegate, ThemeReactive {

    private enum EmbeddedModelAnnouncementPhase: Equatable {
        case notDownloaded
        case downloading
        case verifying
        case installed
        case failed(String)

        init(_ state: LocalModelDownloadState) {
            switch state {
            case .notDownloaded:
                self = .notDownloaded
            case .downloading:
                self = .downloading
            case .verifying:
                self = .verifying
            case .installed:
                self = .installed
            case .failed(let message):
                self = .failed(message)
            }
        }
    }

    enum OutputModeCategory: CaseIterable {
        case writing
        case code
        case formatAndTranslate

        var localizationKey: String {
            switch self {
            case .writing: return "prefs.ai.outputModes.section.writing"
            case .code: return "prefs.ai.outputModes.section.code"
            case .formatAndTranslate: return "prefs.ai.outputModes.section.formatTranslate"
            }
        }
    }

    static let experimentalLappiEnvKey = "DEVTYPE_SHOW_EXPERIMENTAL_LAPPI"

    static func shouldShowExperimentalLappi(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        #if DEBUG
        return environment[experimentalLappiEnvKey] == "1"
        #else
        return false
        #endif
    }

    static func outputModeCategory(for kind: AITransformKind) -> OutputModeCategory {
        switch kind {
        case .proofread, .rewrite, .paraphrase, .expand, .condense, .mergeRewrite,
             .formal, .friendly, .bulletize, .promptEnhance, .custom:
            return .writing
        case .explainCode, .generateDocstring, .fixCode, .generateUnitTests,
             .gitCommitMessage, .explainRegex, .sqlQuery:
            return .code
        case .toJson, .removeMarkdown, .toMarkdown, .toTable,
             .translate, .translateTelugu, .translateHindi:
            return .formatAndTranslate
        }
    }

    private let featureAvailable: Bool
    private let showExperimentalLappi: Bool
    private let modelStorage: LocalModelStorageManager
    private let styleMemoryStore: WritingStyleMemoryStore
    private let cloudKeyAccess: CloudAPIKeyAccess
    private let routeLocalityProvider: (AIProviderMode) -> AIDataLocality
    private var modelObserverToken: UUID?
    private var styleMemoryObserverToken: UUID?

    weak var hotkeyManager: HotkeyManager?
    private let aiEnabledSwitch = NSSwitch()
    private let aiTypedTriggersSwitch = NSSwitch()
    private let aiRemoveMarkdownSwitch = NSSwitch()
    private let aiTagSuggestionsSwitch = NSSwitch()
    private let aiSemanticRoutingSwitch = NSSwitch()
    private let lappiAskSwitch = NSSwitch()
    private let lappiRecordSwitch = NSSwitch()
    private var providerPill: PillBadgeView?
    private var privacyNoteLabel: NSTextField?
    private let providerPopup = DevTypeTheme.makePopUpButton()
    private let localLLMConfigContainer = NSStackView()
    private let localLLMEndpointField = NSTextField()
    private var localLLMScanButton: CapsuleButton?
    private var localLLMStatusPill: PillBadgeView?
    private var localLLMEndpointRow: AdaptiveFlowRow?
    private let localLLMModelPopup = DevTypeTheme.makePopUpButton()
    private let localLLMModelField = NSTextField()
    private var localLLMModelPickerRow: AdaptiveFlowRow?

    private let cloudConfigContainer = NSStackView()
    private let cloudProviderPopup = DevTypeTheme.makePopUpButton()
    private let cloudModelField = NSTextField()
    let cloudAPIKeyField = NSSecureTextField()
    private var cloudKeyStatusPill: PillBadgeView?
    private var cloudKeySaveButton: CapsuleButton?
    private var cloudKeyDeleteButton: CapsuleButton?
    private var cloudKeyGetButton: CapsuleButton?
    private var cloudKeyUseVoiceButton: CapsuleButton?
    private var cloudKeyActionsRow: AdaptiveFlowRow?
    /// Last credential state read from the Keychain, so typing does not read it per keystroke.
    private var cloudCredential = GeminiCredentialDisplayState.missing
    private let cloudTextConsentSwitch = NSSwitch()
    private var cloudKeyValidationLifecycle = GeminiKeyValidationLifecycle()
    private var cloudKeyValidationTask: Task<Void, Never>?

    var localLLMEndpointRowForTesting: AdaptiveFlowRow? { localLLMEndpointRow }
    var localLLMModelPickerRowForTesting: AdaptiveFlowRow? { localLLMModelPickerRow }
    var providerPillForTesting: PillBadgeView? { providerPill }
    var cloudKeyPrimaryButtonForTesting: NSButton? { cloudKeySaveButton }
    var cloudKeyDeleteButtonForTesting: NSButton? { cloudKeyDeleteButton }
    var cloudKeyGetButtonForTesting: NSButton? { cloudKeyGetButton }
    var cloudKeyUseVoiceButtonForTesting: NSButton? { cloudKeyUseVoiceButton }
    var cloudKeyStatusTextForTesting: String { cloudKeyStatusPill?.text ?? "" }
    var privacyNoteLabelForTesting: NSTextField? { privacyNoteLabel }
    private var localModelScanRefresh = EndpointBoundRefreshLifecycle()
    private var localModelScanTask: Task<Void, Never>?
    private var availabilityRefreshTask: Task<Void, Never>?
    private var availabilityRefreshGeneration: UInt64 = 0
    private let aiAvailabilityLabel = DevTypeTheme.makeLabel(
        "",
        style: .caption2,
        color: DevTypeTheme.textSecondary,
        wrapping: true
    )
    private let idleUnloadPopup = DevTypeTheme.makePopUpButton()
    private let embeddedSectionStack = NSStackView()
    let embeddedModelsTableView = NSTableView()
    private let embeddedModelsScrollView = NonScrollingTableScrollView()
    private var embeddedModelsTableHeightConstraint: NSLayoutConstraint?
    private var lastEmbeddedModelsTableWidth: CGFloat = -1
    private var lastAppliedTextScale: CGFloat = ThemeEngine.shared.snapshot.textScale
    var embeddedModelAnnouncementCoordinator: VoiceOverAnnouncementCoordinator
    private var hasCapturedInitialModelStates = false
    private var lastModelPhases: [String: EmbeddedModelAnnouncementPhase] = [:]
    private var lastActiveModelID: String?
    private var aiPaletteRecorder: ShortcutRecorderView?
    private var aiOutputModePopups: [AITransformKind: NSPopUpButton] = [:]
    let previewStylePopup = DevTypeTheme.makePopUpButton()
    private let outputModesSummaryLabel = DevTypeTheme.makeLabel(
        "",
        style: .footnote, weight: .medium,
        color: DevTypeTheme.textPrimary,
        wrapping: true
    )
    private var outputModesSummaryRow: AdaptiveFlowRow?
    var outputModesSummaryRowForTesting: AdaptiveFlowRow? { outputModesSummaryRow }
    var outputModesDisclosureButton: AccessibleDisclosureButton?
    private let outputModesListContainer = PreferenceRowView()
    var isOutputModesExpanded: Bool {
        outputModesDisclosureButton?.isExpanded ?? false
    }

    let writingMemorySwitch = NSSwitch()
    private let writingMemorySummaryLabel = DevTypeTheme.makeLabel(
        "",
        style: .footnote, weight: .medium,
        color: DevTypeTheme.textPrimary,
        wrapping: true
    )
    var writingMemoryDisclosureButton: AccessibleDisclosureButton?
    private let writingMemoryListContainer = PreferenceRowView()
    private let writingMemoryItemsStack = NSStackView()
    private var writingMemoryResetButton: CapsuleButton?
    private var writingMemoryEntries: [WritingStyleInspectorEntry] = []
    var isWritingMemoryExpanded: Bool {
        writingMemoryDisclosureButton?.isExpanded ?? false
    }

    var writingMemorySummaryText: String {
        writingMemorySummaryLabel.stringValue
    }

    var writingMemoryDisplayedEntries: [WritingStyleInspectorEntry] {
        writingMemoryEntries
    }

    let allowlistEditor: AppListEditorView

    var aiAllowlistField: NSTextField { allowlistEditor.bundleIDField }

    private static let idleUnloadOptions: [(seconds: TimeInterval, key: String)] = [
        (60, "prefs.ai.idleUnload.1m"),
        (300, "prefs.ai.idleUnload.5m"),
        (900, "prefs.ai.idleUnload.15m"),
        (1_800, "prefs.ai.idleUnload.30m"),
        (0, "prefs.ai.idleUnload.never")
    ]

    init(
        featureAvailable: Bool = true,
        showExperimentalLappi: Bool = AIPreferencesViewController.shouldShowExperimentalLappi(),
        modelStorage: LocalModelStorageManager = .shared,
        embeddedModelAnnouncementCoordinator: VoiceOverAnnouncementCoordinator = VoiceOverAnnouncementCoordinator(),
        styleMemoryStore: WritingStyleMemoryStore = .shared,
        cloudKeyAccess: CloudAPIKeyAccess = .live,
        routeLocalityProvider: @escaping (AIProviderMode) -> AIDataLocality = { mode in
            AITransformRouter.shared.resolvedDataLocality(forMode: mode)
        }
    ) {
        self.featureAvailable = featureAvailable
        self.showExperimentalLappi = showExperimentalLappi
        self.modelStorage = modelStorage
        self.embeddedModelAnnouncementCoordinator = embeddedModelAnnouncementCoordinator
        self.styleMemoryStore = styleMemoryStore
        self.cloudKeyAccess = cloudKeyAccess
        self.routeLocalityProvider = routeLocalityProvider
        allowlistEditor = Self.makeAllowlistEditor()
        super.init()
        allowlistEditor.onAdd = { [weak self] bundleIDs in
            for bundleID in bundleIDs {
                AIPreferences.addTypedPathApp(bundleID)
            }
            self?.reload()
        }
        allowlistEditor.onRemove = { [weak self] bundleIDs in
            AIPreferences.removeTypedPathApps(bundleIDs)
            self?.reload()
        }
        modelObserverToken = modelStorage.addObserver { [weak self] modelID, state in
            DispatchQueue.main.async {
                self?.handleObservedModelStateChange(modelID: modelID, state: state)
                self?.applyAvailabilityPresentation(AITextTransformSupport.availability)
                self?.refreshLiveAvailability()
            }
        }
        styleMemoryObserverToken = styleMemoryStore.addListener { [weak self] in
            DispatchQueue.main.async {
                self?.refreshWritingMemoryUI()
            }
        }
    }

    deinit {
        if let token = modelObserverToken {
            modelStorage.removeObserver(token)
        }
        if let token = styleMemoryObserverToken {
            styleMemoryStore.removeListener(token)
        }
        localModelScanTask?.cancel()
        availabilityRefreshTask?.cancel()
        cloudKeyValidationTask?.cancel()
    }

    private static func makeAllowlistEditor() -> AppListEditorView {
        let loc = LocalizationManager.shared
        return AppListEditorView(
            configuration: AppListEditorConfiguration(
                columnIdentifier: "aiAllow",
                tableAccessibilityLabel: loc.s("prefs.ai.allowlist"),
                emptyMessage: loc.s("prefs.ai.allowlist.empty"),
                bundleIDPlaceholder: loc.s("prefs.ai.allowlist.bundleID"),
                quickActionSymbol: "plus.app",
                quickActionTitleFormat: { loc.s("prefs.ai.allowlist.allowRecent", $0) },
                noRecentAppTitle: loc.s("applist.noRecentApp"),
                chooseAppTitle: loc.s("appscope.chooseApp"),
                addTitle: loc.s("common.add"),
                removeTitle: loc.s("common.remove"),
                duplicateMessage: loc.s("appscope.bundleID.duplicate"),
                selfExcludedMessage: loc.s("applist.error.selfExcluded")
            )
        )
    }

    override func build(into stack: NSStackView) {
        if !featureAvailable {
            let enableCard = makeCard(title: loc.s("prefs.ai.enable.card"), symbol: "sparkles")
            let disclaimerPill = PillBadgeView(text: "Apple Intelligence", tint: DevTypeTheme.statusOrange, showsDot: true)
            disclaimerPill.translatesAutoresizingMaskIntoConstraints = false

            let enableRow = makeToggleRow(
                title: loc.s("prefs.ai.enable"),
                toggle: aiEnabledSwitch,
                action: #selector(aiEnabledChanged)
            )
            let localOnlyHint = DevTypeTheme.makeLabel(
                loc.s("prefs.ai.localOnly.hint"),
                style: .micro,
                color: DevTypeTheme.textTertiary,
                wrapping: true
            )
            localOnlyHint.translatesAutoresizingMaskIntoConstraints = false

            let note = DevTypeTheme.makeLabel(
                loc.s("ai.availability.requirement"),
                style: .caption,
                color: DevTypeTheme.textSecondary,
                wrapping: true
            )
            note.translatesAutoresizingMaskIntoConstraints = false
            stackInCard(enableCard, views: [disclaimerPill, enableRow, localOnlyHint, note])

            let hotkeyCard = makeHotkeyCard()
            let cards = [enableCard, hotkeyCard]
            for card in cards {
                stack.addArrangedSubview(card)
            }
            pinWidth(of: cards, to: stack)
            return
        }

        // Enable + provider + embedded model manager + local LLM + passive selection caching + availability
        let enableCard = makeCard(title: loc.s("prefs.ai.enable.card"), symbol: "sparkles")
        let disclaimerPill = PillBadgeView(
            text: loc.s("prefs.ai.pill.onDevice"),
            tint: DevTypeTheme.accent,
            showsDot: true
        )
        disclaimerPill.translatesAutoresizingMaskIntoConstraints = false
        providerPill = disclaimerPill

        let enableRow = makeToggleRow(
            title: loc.s("prefs.ai.enable"),
            toggle: aiEnabledSwitch,
            action: #selector(aiEnabledChanged)
        )

        providerPopup.translatesAutoresizingMaskIntoConstraints = false
        providerPopup.removeAllItems()
        for mode in AIProviderMode.allCases {
            providerPopup.addItem(withTitle: loc.s(mode.localizationKey))
            providerPopup.lastItem?.representedObject = mode.rawValue
        }
        providerPopup.target = self
        providerPopup.action = #selector(aiProviderModeChanged(_:))
        providerPopup.setAccessibilityLabel(loc.s("prefs.ai.provider"))
        providerPopup.widthAnchor.constraint(greaterThanOrEqualToConstant: 200).isActive = true
        let providerRow = makeLabeledControlRow(
            title: loc.s("prefs.ai.provider"),
            control: providerPopup
        )

        configureLocalLLMConfiguration()
        configureCloudConfiguration()
        buildEmbeddedModelSection()

        let privacyNote = DevTypeTheme.makeLabel(
            loc.s("prefs.ai.privacy"),
            style: .micro,
            color: DevTypeTheme.textTertiary,
            wrapping: true
        )
        privacyNote.translatesAutoresizingMaskIntoConstraints = false
        privacyNoteLabel = privacyNote

        let typedTriggersDivider = DevTypeTheme.makeHairline()
        let typedTriggersRow = makeToggleRow(
            title: loc.s("prefs.ai.typedTriggers"),
            toggle: aiTypedTriggersSwitch,
            action: #selector(aiTypedTriggersChanged)
        )
        let typedTriggersHint = DevTypeTheme.makeLabel(
            loc.s("prefs.ai.typedTriggers.hint"),
            style: .micro,
            color: DevTypeTheme.textTertiary,
            wrapping: true
        )
        typedTriggersHint.translatesAutoresizingMaskIntoConstraints = false

        aiAvailabilityLabel.translatesAutoresizingMaskIntoConstraints = false
        stackInCard(
            enableCard,
            views: [
                disclaimerPill,
                enableRow,
                providerRow,
                embeddedSectionStack,
                localLLMConfigContainer,
                cloudConfigContainer,
                privacyNote,
                typedTriggersDivider,
                typedTriggersRow,
                typedTriggersHint,
                aiAvailabilityLabel
            ]
        )
        if let cardStack = typedTriggersDivider.superview {
            typedTriggersDivider.widthAnchor.constraint(equalTo: cardStack.widthAnchor).isActive = true
            embeddedSectionStack.widthAnchor.constraint(equalTo: cardStack.widthAnchor).isActive = true
            localLLMConfigContainer.widthAnchor.constraint(equalTo: cardStack.widthAnchor).isActive = true
            cloudConfigContainer.widthAnchor.constraint(equalTo: cardStack.widthAnchor).isActive = true
        }
        lastAppliedTextScale = ThemeEngine.shared.snapshot.textScale
        ThemeEngine.shared.register(self, applyImmediately: false)

        // Palette hotkey
        let hotkeyCard = makeHotkeyCard()

        // Assistant behavior
        let behaviorCard = makeCard(title: loc.s("prefs.ai.behavior"), symbol: "slider.horizontal.3")
        let markdownRow = makeToggleRow(
            title: loc.s("prefs.ai.removeMarkdown"),
            toggle: aiRemoveMarkdownSwitch,
            action: #selector(aiRemoveMarkdownChanged)
        )
        let markdownHint = DevTypeTheme.makeLabel(
            loc.s("prefs.ai.removeMarkdown.hint"),
            style: .micro,
            color: DevTypeTheme.textTertiary,
            wrapping: true
        )
        markdownHint.translatesAutoresizingMaskIntoConstraints = false
        let routingRow = makeToggleRow(
            title: loc.s("prefs.ai.semanticRouting"),
            toggle: aiSemanticRoutingSwitch,
            action: #selector(aiSemanticRoutingChanged)
        )
        let routingHint = DevTypeTheme.makeLabel(
            loc.s("prefs.ai.semanticRouting.hint"),
            style: .micro,
            color: DevTypeTheme.textTertiary,
            wrapping: true
        )
        routingHint.translatesAutoresizingMaskIntoConstraints = false
        let tagRow = makeToggleRow(
            title: loc.s("prefs.ai.tagSuggestions"),
            toggle: aiTagSuggestionsSwitch,
            action: #selector(aiTagSuggestionsChanged)
        )
        let tagHint = DevTypeTheme.makeLabel(
            loc.s("prefs.ai.tagSuggestions.hint"),
            style: .micro,
            color: DevTypeTheme.textTertiary,
            wrapping: true
        )
        tagHint.translatesAutoresizingMaskIntoConstraints = false

        var behaviorRows: [NSView] = [
            markdownRow, markdownHint,
            routingRow, routingHint,
            tagRow, tagHint
        ]
        if showExperimentalLappi {
            let lappiAskRow = makeToggleRow(
                title: loc.s("prefs.ai.lappiAsk"),
                toggle: lappiAskSwitch,
                action: #selector(lappiAskChanged)
            )
            let lappiAskHint = DevTypeTheme.makeLabel(
                loc.s("prefs.ai.lappiAsk.hint"),
                style: .micro,
                color: DevTypeTheme.textTertiary,
                wrapping: true
            )
            lappiAskHint.translatesAutoresizingMaskIntoConstraints = false
            let lappiRecordRow = makeToggleRow(
                title: loc.s("prefs.ai.lappiRecord"),
                toggle: lappiRecordSwitch,
                action: #selector(lappiRecordChanged)
            )
            let lappiRecordHint = DevTypeTheme.makeLabel(
                loc.s("prefs.ai.lappiRecord.hint"),
                style: .micro,
                color: DevTypeTheme.textTertiary,
                wrapping: true
            )
            lappiRecordHint.translatesAutoresizingMaskIntoConstraints = false
            behaviorRows.append(contentsOf: [
                lappiAskRow, lappiAskHint,
                lappiRecordRow, lappiRecordHint
            ])
        }
        stackInCard(behaviorCard, views: behaviorRows)

        // Writing memory (encrypted local style profile)
        let writingMemoryCard = makeWritingMemoryCard()

        // Per-action output modes
        let modesCard = makeCard(title: loc.s("prefs.ai.outputModes"), symbol: "arrow.left.arrow.right")
        let modesHint = DevTypeTheme.makeLabel(
            loc.s("prefs.ai.outputModes.hint"),
            style: .micro,
            color: DevTypeTheme.textTertiary,
            wrapping: true
        )
        modesHint.translatesAutoresizingMaskIntoConstraints = false

        outputModesSummaryLabel.translatesAutoresizingMaskIntoConstraints = false
        outputModesSummaryLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let disclosureButton = AccessibleDisclosureButton(
            collapsedTitle: loc.s("prefs.ai.outputModes.showAll"),
            expandedTitle: loc.s("prefs.ai.outputModes.hideAll"),
            targetContainer: outputModesListContainer,
            isExpanded: false
        )
        outputModesDisclosureButton = disclosureButton

        // Every popup below writes a per-kind override; without this there is no way back to
        // the built-in default short of knowing which mode each kind shipped with.
        let resetModesButton = CapsuleButton(
            title: loc.s("prefs.ai.output.restoreDefaults"),
            style: .secondary,
            target: self,
            action: #selector(aiOutputModeRestoreDefaultsClicked)
        )

        let summaryRow = AdaptiveFlowRow(
            views: [outputModesSummaryLabel, disclosureButton, resetModesButton],
            horizontalSpacing: 8,
            rowSpacing: 8
        )
        outputModesSummaryRow = summaryRow

        outputModesListContainer.translatesAutoresizingMaskIntoConstraints = false

        let groupedStack = NSStackView()
        groupedStack.orientation = .vertical
        groupedStack.alignment = .leading
        groupedStack.spacing = 8
        groupedStack.translatesAutoresizingMaskIntoConstraints = false
        outputModesListContainer.addSubview(groupedStack)
        NSLayoutConstraint.activate([
            groupedStack.topAnchor.constraint(equalTo: outputModesListContainer.topAnchor, constant: 4),
            groupedStack.leadingAnchor.constraint(equalTo: outputModesListContainer.leadingAnchor),
            groupedStack.trailingAnchor.constraint(equalTo: outputModesListContainer.trailingAnchor),
            groupedStack.bottomAnchor.constraint(equalTo: outputModesListContainer.bottomAnchor)
        ])

        aiOutputModePopups.removeAll()
        for category in OutputModeCategory.allCases {
            let hairline = DevTypeTheme.makeHairline()
            groupedStack.addArrangedSubview(hairline)
            hairline.widthAnchor.constraint(equalTo: groupedStack.widthAnchor).isActive = true

            let sectionHeader = DevTypeTheme.makeLabel(
                loc.s(category.localizationKey),
                style: .caption2, weight: .semibold,
                color: DevTypeTheme.textSecondary
            )
            sectionHeader.translatesAutoresizingMaskIntoConstraints = false
            groupedStack.addArrangedSubview(sectionHeader)

            for kind in AITransformKind.builtInPalette where Self.outputModeCategory(for: kind) == category {
                let popup = DevTypeTheme.makePopUpButton()
                popup.translatesAutoresizingMaskIntoConstraints = false
                popup.removeAllItems()
                popup.addItem(withTitle: loc.s("prefs.ai.output.direct"))
                popup.lastItem?.representedObject = AIOutputMode.direct.rawValue
                popup.addItem(withTitle: loc.s("prefs.ai.output.preview"))
                popup.lastItem?.representedObject = AIOutputMode.preview.rawValue
                popup.target = self
                popup.action = #selector(aiOutputModeChanged(_:))
                popup.setAccessibilityLabel(loc.s(kind.localizationKey))
                popup.widthAnchor.constraint(greaterThanOrEqualToConstant: 110).isActive = true
                aiOutputModePopups[kind] = popup

                let row = makeLabeledControlRow(
                    title: loc.s(kind.localizationKey),
                    control: popup
                )
                groupedStack.addArrangedSubview(row)
                row.widthAnchor.constraint(equalTo: groupedStack.widthAnchor).isActive = true
            }
        }

        previewStylePopup.translatesAutoresizingMaskIntoConstraints = false
        previewStylePopup.removeAllItems()
        for style in AIPreviewStyle.allCases {
            previewStylePopup.addItem(withTitle: loc.s(style.localizationKey))
            previewStylePopup.lastItem?.representedObject = style.rawValue
        }
        previewStylePopup.target = self
        previewStylePopup.action = #selector(previewStyleChanged(_:))
        previewStylePopup.setAccessibilityLabel(loc.s("prefs.ai.previewStyle"))
        previewStylePopup.setAccessibilityHelp(loc.s("prefs.ai.previewStyle.hint"))
        let previewStyleRow = makeLabeledControlRow(
            title: loc.s("prefs.ai.previewStyle"),
            control: previewStylePopup
        )
        let previewStyleHint = DevTypeTheme.makeLabel(
            loc.s("prefs.ai.previewStyle.hint"),
            style: .micro,
            color: DevTypeTheme.textTertiary,
            wrapping: true
        )
        previewStyleHint.translatesAutoresizingMaskIntoConstraints = false

        stackInCard(
            modesCard,
            views: [modesHint, previewStyleRow, previewStyleHint, summaryRow, outputModesListContainer]
        )
        refreshOutputModesSummary()

        // Typed-path allowlist
        let allowCard = makeCard(title: loc.s("prefs.ai.allowlist"), symbol: "checkmark.seal")
        let allowHint = DevTypeTheme.makeLabel(
            loc.s("prefs.ai.allowlist.hint"),
            style: .micro,
            color: DevTypeTheme.textTertiary,
            wrapping: true
        )
        allowHint.translatesAutoresizingMaskIntoConstraints = false

        stackInCard(allowCard, views: [allowHint, allowlistEditor])

        let cards = [enableCard, hotkeyCard, behaviorCard, writingMemoryCard, modesCard, allowCard]
        for card in cards {
            stack.addArrangedSubview(card)
        }
        pinWidth(of: cards, to: stack)
    }

    override func reload() {
        guard isViewLoaded else { return }
        aiEnabledSwitch.state = AIPreferences.isEnabled ? .on : .off
        aiPaletteRecorder?.setShortcut(HotkeyPreferences.aiPaletteShortcut)
        guard featureAvailable else { return }

        aiTypedTriggersSwitch.state = AIPreferences.isTypedTriggersEnabled ? .on : .off
        aiTypedTriggersSwitch.isEnabled = AIPreferences.isEnabled
        aiRemoveMarkdownSwitch.state = AIPreferences.removesMarkdown ? .on : .off
        aiTagSuggestionsSwitch.state = SnippetTagSuggester.isEnabled ? .on : .off
        aiSemanticRoutingSwitch.state = AIPreferences.isSemanticRoutingEnabled ? .on : .off
        if showExperimentalLappi {
            lappiAskSwitch.state = LappiPreferences.isAskEnabled ? .on : .off
            lappiRecordSwitch.state = LappiPreferences.isRecordEnabled ? .on : .off
        }
        let providerMode = AIPreferences.providerMode
        if let idx = providerPopup.itemArray.firstIndex(where: { ($0.representedObject as? String) == providerMode.rawValue }) {
            providerPopup.selectItem(at: idx)
        }
        updateProviderPill(for: providerMode)
        embeddedSectionStack.isHidden = providerMode != .embeddedLocalLLM
        localLLMConfigContainer.isHidden = providerMode != .localLLM && providerMode != .automatic
        cloudConfigContainer.isHidden = providerMode != .cloudProvider
        refreshIdleUnloadSelection()
        refreshLocalModelsUI()
        localLLMEndpointField.stringValue = VoicePreferences.localLLMEndpoint.absoluteString
        refreshLocalLLMModelsPopup()
        refreshCloudConfigurationUI()

        // Show immediate availability, then probe the active backend asynchronously so
        // local loopback servers reflect live reachability without blocking the main thread.
        applyAvailabilityPresentation(AITextTransformSupport.availability)
        refreshLiveAvailability()

        let previewStyle = AIPreferences.previewStyle.rawValue
        if let index = previewStylePopup.itemArray.firstIndex(where: {
            ($0.representedObject as? String) == previewStyle
        }) {
            previewStylePopup.selectItem(at: index)
        }

        for (kind, popup) in aiOutputModePopups {
            let mode = AIPreferences.outputMode(for: kind)
            let index = mode == .direct ? 0 : 1
            popup.selectItem(at: index)
        }
        refreshOutputModesSummary()
        refreshWritingMemoryUI()
        allowlistEditor.setItems(AIPreferences.typedPathAllowlist)
        allowlistEditor.refreshQuickAction()
    }

    private func makeWritingMemoryCard() -> GlassCardView {
        let card = makeCard(title: loc.s("prefs.ai.writingMemory.card"), symbol: "brain.head.profile")
        let enableRow = makeToggleRow(
            title: loc.s("prefs.ai.writingMemory.enable"),
            toggle: writingMemorySwitch,
            action: #selector(writingMemoryEnabledChanged)
        )
        let privacyHint = DevTypeTheme.makeLabel(
            loc.s("prefs.ai.writingMemory.privacy"),
            style: .micro,
            color: DevTypeTheme.textTertiary,
            wrapping: true
        )
        privacyHint.translatesAutoresizingMaskIntoConstraints = false

        writingMemorySummaryLabel.translatesAutoresizingMaskIntoConstraints = false
        writingMemorySummaryLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let inspectButton = AccessibleDisclosureButton(
            collapsedTitle: loc.s("prefs.ai.writingMemory.inspect"),
            expandedTitle: loc.s("prefs.ai.writingMemory.hide"),
            targetContainer: writingMemoryListContainer,
            isExpanded: false
        )
        writingMemoryDisclosureButton = inspectButton

        let resetButton = CapsuleButton(
            title: loc.s("prefs.ai.writingMemory.reset"),
            symbol: "trash",
            style: .destructive,
            target: self,
            action: #selector(resetWritingMemoryClicked)
        )
        writingMemoryResetButton = resetButton

        let actionsStack = NSStackView(views: [inspectButton, resetButton])
        actionsStack.orientation = .horizontal
        actionsStack.alignment = .centerY
        actionsStack.spacing = 8
        actionsStack.translatesAutoresizingMaskIntoConstraints = false

        let summaryRow = PreferenceRowView()
        summaryRow.translatesAutoresizingMaskIntoConstraints = false
        summaryRow.addSubview(writingMemorySummaryLabel)
        summaryRow.addSubview(actionsStack)
        NSLayoutConstraint.activate([
            writingMemorySummaryLabel.leadingAnchor.constraint(equalTo: summaryRow.leadingAnchor),
            writingMemorySummaryLabel.centerYAnchor.constraint(equalTo: summaryRow.centerYAnchor),
            writingMemorySummaryLabel.trailingAnchor.constraint(
                lessThanOrEqualTo: actionsStack.leadingAnchor,
                constant: -12
            ),
            actionsStack.trailingAnchor.constraint(equalTo: summaryRow.trailingAnchor),
            actionsStack.topAnchor.constraint(greaterThanOrEqualTo: summaryRow.topAnchor),
            actionsStack.bottomAnchor.constraint(lessThanOrEqualTo: summaryRow.bottomAnchor),
            actionsStack.centerYAnchor.constraint(equalTo: summaryRow.centerYAnchor),
            summaryRow.heightAnchor.constraint(greaterThanOrEqualToConstant: 26)
        ])

        writingMemoryListContainer.translatesAutoresizingMaskIntoConstraints = false
        writingMemoryItemsStack.orientation = .vertical
        writingMemoryItemsStack.alignment = .leading
        writingMemoryItemsStack.spacing = 8
        writingMemoryItemsStack.translatesAutoresizingMaskIntoConstraints = false
        writingMemoryListContainer.addSubview(writingMemoryItemsStack)
        NSLayoutConstraint.activate([
            writingMemoryItemsStack.topAnchor.constraint(equalTo: writingMemoryListContainer.topAnchor, constant: 4),
            writingMemoryItemsStack.leadingAnchor.constraint(equalTo: writingMemoryListContainer.leadingAnchor),
            writingMemoryItemsStack.trailingAnchor.constraint(equalTo: writingMemoryListContainer.trailingAnchor),
            writingMemoryItemsStack.bottomAnchor.constraint(equalTo: writingMemoryListContainer.bottomAnchor)
        ])

        stackInCard(card, views: [enableRow, privacyHint, summaryRow, writingMemoryListContainer])
        refreshWritingMemoryUI()
        return card
    }

    func refreshWritingMemoryUI() {
        let isLearningActive = !styleMemoryStore.isPaused
        writingMemorySwitch.state = isLearningActive ? .on : .off

        let entries = styleMemoryStore.inspectEntries()
        writingMemoryEntries = entries
        let summaryKey = isLearningActive
            ? "prefs.ai.writingMemory.summary.active"
            : "prefs.ai.writingMemory.summary.paused"
        writingMemorySummaryLabel.stringValue = loc.s(summaryKey, entries.count)
        writingMemoryResetButton?.isEnabled = !entries.isEmpty || styleMemoryStore.isPaused

        for subview in writingMemoryItemsStack.arrangedSubviews {
            writingMemoryItemsStack.removeArrangedSubview(subview)
            subview.removeFromSuperview()
        }

        let topHairline = DevTypeTheme.makeHairline()
        writingMemoryItemsStack.addArrangedSubview(topHairline)
        topHairline.widthAnchor.constraint(equalTo: writingMemoryItemsStack.widthAnchor).isActive = true

        if entries.isEmpty {
            let emptyLabel = DevTypeTheme.makeLabel(
                loc.s("prefs.ai.writingMemory.empty"),
                style: .caption,
                color: DevTypeTheme.textTertiary,
                wrapping: true
            )
            emptyLabel.translatesAutoresizingMaskIntoConstraints = false
            writingMemoryItemsStack.addArrangedSubview(emptyLabel)
            emptyLabel.widthAnchor.constraint(equalTo: writingMemoryItemsStack.widthAnchor).isActive = true
            return
        }

        for entry in entries {
            let row = makeWritingMemoryEntryRow(entry)
            writingMemoryItemsStack.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: writingMemoryItemsStack.widthAnchor).isActive = true
        }
    }

    private func makeWritingMemoryEntryRow(_ entry: WritingStyleInspectorEntry) -> NSView {
        let row = PreferenceRowView()
        row.translatesAutoresizingMaskIntoConstraints = false

        let kindKey: String
        let badgeTint: NSColor
        switch entry.kind {
        case .vocabulary:
            kindKey = "prefs.ai.writingMemory.kind.vocabulary"
            badgeTint = DevTypeTheme.accent
        case .phrase:
            kindKey = "prefs.ai.writingMemory.kind.phrase"
            badgeTint = DevTypeTheme.statusGreen
        case .appTone:
            kindKey = "prefs.ai.writingMemory.kind.appTone"
            badgeTint = DevTypeTheme.statusOrange
        }
        let kindBadge = PillBadgeView(text: loc.s(kindKey), tint: badgeTint, showsDot: false)
        kindBadge.translatesAutoresizingMaskIntoConstraints = false
        kindBadge.setContentHuggingPriority(.required, for: .horizontal)

        let titleLabel = DevTypeTheme.makeLabel(
            entry.title,
            style: .footnote,
            weight: .medium,
            color: DevTypeTheme.textPrimary,
            wrapping: true
        )
        titleLabel.translatesAutoresizingMaskIntoConstraints = false

        let detailLabel = DevTypeTheme.makeLabel(
            entry.detail,
            style: .micro,
            color: DevTypeTheme.textTertiary,
            wrapping: true
        )
        detailLabel.translatesAutoresizingMaskIntoConstraints = false

        let textStack = NSStackView(views: [titleLabel, detailLabel])
        textStack.orientation = .vertical
        textStack.alignment = .leading
        textStack.spacing = 2
        textStack.translatesAutoresizingMaskIntoConstraints = false
        textStack.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let deleteButton = CapsuleButton(
            title: loc.s("prefs.ai.writingMemory.delete"),
            style: .secondary,
            target: self,
            action: #selector(deleteWritingMemoryEntryClicked(_:))
        )
        deleteButton.identifier = NSUserInterfaceItemIdentifier(entry.id)
        deleteButton.setAccessibilityLabel(
            loc.s("prefs.ai.writingMemory.delete.accessibility", entry.title)
        )
        deleteButton.setContentHuggingPriority(.required, for: .horizontal)

        row.addSubview(kindBadge)
        row.addSubview(textStack)
        row.addSubview(deleteButton)
        NSLayoutConstraint.activate([
            kindBadge.leadingAnchor.constraint(equalTo: row.leadingAnchor),
            kindBadge.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            textStack.leadingAnchor.constraint(equalTo: kindBadge.trailingAnchor, constant: 8),
            textStack.topAnchor.constraint(equalTo: row.topAnchor, constant: 2),
            textStack.bottomAnchor.constraint(equalTo: row.bottomAnchor, constant: -2),
            textStack.trailingAnchor.constraint(lessThanOrEqualTo: deleteButton.leadingAnchor, constant: -8),
            deleteButton.trailingAnchor.constraint(equalTo: row.trailingAnchor),
            deleteButton.centerYAnchor.constraint(equalTo: row.centerYAnchor)
        ])
        return row
    }

    @objc private func writingMemoryEnabledChanged() {
        styleMemoryStore.setPaused(writingMemorySwitch.state != .on)
        refreshWritingMemoryUI()
    }

    @objc private func deleteWritingMemoryEntryClicked(_ sender: NSButton) {
        guard let entryID = sender.identifier?.rawValue, !entryID.isEmpty else { return }
        deleteWritingMemoryEntry(id: entryID)
    }

    @discardableResult
    func deleteWritingMemoryEntry(id: String) -> Bool {
        let deleted = styleMemoryStore.deleteEntry(id: id)
        refreshWritingMemoryUI()
        return deleted
    }

    @objc private func resetWritingMemoryClicked() {
        DevTypeAlert.confirm(
            title: loc.s("prefs.ai.writingMemory.reset.title"),
            message: loc.s("prefs.ai.writingMemory.reset.message"),
            confirmTitle: loc.s("prefs.ai.writingMemory.reset.confirm"),
            destructive: true,
            window: view.window
        ) { [weak self] in
            self?.performWritingMemoryReset()
        }
    }

    func performWritingMemoryReset() {
        styleMemoryStore.reset()
        refreshWritingMemoryUI()
        statusAnnouncer.announce(
            loc.s("prefs.ai.writingMemory.reset.done"),
            priority: .medium,
            deduplicate: false
        )
    }

    private func makeHotkeyCard() -> GlassCardView {
        let hotkeyCard = makeCard(title: loc.s("prefs.ai.hotkey"), symbol: "keyboard")
        let hotkeyHint = DevTypeTheme.makeLabel(
            loc.s("prefs.ai.hotkey.hint"),
            style: .micro,
            color: DevTypeTheme.textTertiary,
            wrapping: true
        )
        hotkeyHint.translatesAutoresizingMaskIntoConstraints = false
        let recorder = ShortcutRecorderView(
            shortcut: HotkeyPreferences.aiPaletteShortcut,
            accessibilityLabel: loc.s("prefs.ai.hotkey")
        )
        recorder.onChange = { [weak self] shortcut in
            self?.applyAIPaletteShortcut(shortcut)
        }
        aiPaletteRecorder = recorder
        let resetButton = CapsuleButton(
            title: loc.s("prefs.ai.hotkey.reset"),
            symbol: "arrow.counterclockwise",
            style: .secondary,
            target: self,
            action: #selector(resetAIPaletteShortcut)
        )
        let recorderRow = NSStackView(views: [recorder, resetButton])
        recorderRow.orientation = .horizontal
        recorderRow.spacing = 10
        recorderRow.translatesAutoresizingMaskIntoConstraints = false
        stackInCard(hotkeyCard, views: [hotkeyHint, recorderRow])
        return hotkeyCard
    }

    override var refreshesOnSelect: Bool { true }

    private func refreshOutputModesSummary() {
        let kinds = AITransformKind.builtInPalette
        var directCount = 0
        var previewCount = 0
        var customCount = 0
        for kind in kinds {
            let mode = AIPreferences.outputMode(for: kind)
            if mode == .direct {
                directCount += 1
            } else {
                previewCount += 1
            }
            if mode != kind.defaultOutputMode {
                customCount += 1
            }
        }
        if customCount > 0 {
            outputModesSummaryLabel.stringValue = loc.s(
                "prefs.ai.outputModes.summary.custom",
                kinds.count,
                directCount,
                previewCount,
                customCount
            )
        } else {
            outputModesSummaryLabel.stringValue = loc.s(
                "prefs.ai.outputModes.summary.default",
                kinds.count,
                directCount,
                previewCount
            )
        }
        outputModesSummaryRow?.invalidateLayout()
    }

    @objc private func aiEnabledChanged() {
        AIPreferences.isEnabled = aiEnabledSwitch.state == .on
        NotificationCenter.default.post(name: .devTypePreferencesChanged, object: nil)
        reload()
    }

    @objc private func aiTypedTriggersChanged() {
        AIPreferences.isTypedTriggersEnabled = aiTypedTriggersSwitch.state == .on
    }

    @objc private func aiRemoveMarkdownChanged() {
        AIPreferences.removesMarkdown = aiRemoveMarkdownSwitch.state == .on
    }

    @objc private func aiTagSuggestionsChanged() {
        SnippetTagSuggester.isEnabled = aiTagSuggestionsSwitch.state == .on
    }

    @objc private func aiSemanticRoutingChanged() {
        AIPreferences.isSemanticRoutingEnabled = aiSemanticRoutingSwitch.state == .on
    }

    @objc private func lappiAskChanged() {
        LappiPreferences.isAskEnabled = lappiAskSwitch.state == .on
    }

    @objc private func lappiRecordChanged() {
        LappiPreferences.isRecordEnabled = lappiRecordSwitch.state == .on
    }

    /// Clears every per-kind output-mode override so each transform falls back to the
    /// built-in default. `resetOutputMode` removes the key rather than writing a value, so
    /// a later change to a default reaches users who never touched the setting.
    @objc private func aiOutputModeRestoreDefaultsClicked() {
        for kind in AITransformKind.builtInPalette {
            AIPreferences.resetOutputMode(for: kind)
        }
        reload()
    }

    @objc private func previewStyleChanged(_ sender: NSPopUpButton) {
        guard let raw = sender.selectedItem?.representedObject as? String,
              let style = AIPreviewStyle(rawValue: raw) else { return }
        AIPreferences.previewStyle = style
    }

    @objc private func aiOutputModeChanged(_ sender: NSPopUpButton) {
        guard let raw = sender.selectedItem?.representedObject as? String,
              let mode = AIOutputMode(rawValue: raw) else { return }
        guard let kind = aiOutputModePopups.first(where: { $0.value === sender })?.key else { return }
        AIPreferences.setOutputMode(mode, for: kind)
        refreshOutputModesSummary()
    }

    private func applyAIPaletteShortcut(_ shortcut: DevTypeShortcut?) {
        HotkeyBindingApply.apply(shortcut, .aiPalette, hotkeyManager, loc, view.window, reload)
    }

    @objc private func resetAIPaletteShortcut() {
        HotkeyPreferences.resetAIPaletteShortcut()
        applyAIPaletteShortcut(.aiPaletteDefault)
    }

    // MARK: - Embedded Local LLM Model Manager

    private func buildEmbeddedModelSection() {
        embeddedSectionStack.orientation = .vertical
        embeddedSectionStack.alignment = .leading
        embeddedSectionStack.spacing = 8
        embeddedSectionStack.translatesAutoresizingMaskIntoConstraints = false
        for subview in embeddedSectionStack.arrangedSubviews {
            embeddedSectionStack.removeArrangedSubview(subview)
            subview.removeFromSuperview()
        }

        idleUnloadPopup.translatesAutoresizingMaskIntoConstraints = false
        idleUnloadPopup.removeAllItems()
        for option in Self.idleUnloadOptions {
            idleUnloadPopup.addItem(withTitle: loc.s(option.key))
            idleUnloadPopup.lastItem?.representedObject = option.seconds
        }
        idleUnloadPopup.target = self
        idleUnloadPopup.action = #selector(idleUnloadChanged(_:))
        idleUnloadPopup.setAccessibilityLabel(loc.s("prefs.ai.idleUnload"))
        let idleRow = makeLabeledControlRow(
            title: loc.s("prefs.ai.idleUnload"),
            control: idleUnloadPopup
        )
        embeddedSectionStack.addArrangedSubview(idleRow)
        idleRow.widthAnchor.constraint(equalTo: embeddedSectionStack.widthAnchor).isActive = true

        let modelsTitle = DevTypeTheme.makeLabel(
            loc.s("prefs.ai.models.title"),
            style: .caption2, weight: .semibold,
            color: DevTypeTheme.textSecondary
        )
        modelsTitle.translatesAutoresizingMaskIntoConstraints = false
        let modelsHint = DevTypeTheme.makeLabel(
            loc.s("prefs.ai.models.hint"),
            style: .micro,
            color: DevTypeTheme.textTertiary,
            wrapping: true
        )
        modelsHint.translatesAutoresizingMaskIntoConstraints = false
        embeddedSectionStack.addArrangedSubview(modelsTitle)
        embeddedSectionStack.addArrangedSubview(modelsHint)
        modelsHint.widthAnchor.constraint(equalTo: embeddedSectionStack.widthAnchor).isActive = true

        embeddedModelsTableView.headerView = nil
        embeddedModelsTableView.usesAutomaticRowHeights = true
        embeddedModelsTableView.backgroundColor = .clear
        embeddedModelsTableView.gridStyleMask = []
        embeddedModelsTableView.usesAlternatingRowBackgroundColors = false
        embeddedModelsTableView.allowsMultipleSelection = false
        embeddedModelsTableView.allowsEmptySelection = true
        embeddedModelsTableView.intercellSpacing = NSSize(width: 0, height: 4)
        embeddedModelsTableView.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        embeddedModelsTableView.dataSource = self
        embeddedModelsTableView.delegate = self
        embeddedModelsTableView.identifier = NSUserInterfaceItemIdentifier("prefs.ai.embeddedModelsTable")
        embeddedModelsTableView.setAccessibilityLabel(loc.s("prefs.ai.models.title"))
        if embeddedModelsTableView.tableColumns.isEmpty {
            let column = NSTableColumn(
                identifier: NSUserInterfaceItemIdentifier("embeddedModel")
            )
            column.resizingMask = .autoresizingMask
            embeddedModelsTableView.addTableColumn(column)
        }

        embeddedModelsScrollView.translatesAutoresizingMaskIntoConstraints = false
        embeddedModelsScrollView.hasVerticalScroller = false
        embeddedModelsScrollView.hasHorizontalScroller = false
        embeddedModelsScrollView.verticalScrollElasticity = .none
        embeddedModelsScrollView.horizontalScrollElasticity = .none
        embeddedModelsScrollView.borderType = .noBorder
        embeddedModelsScrollView.drawsBackground = false
        embeddedModelsScrollView.documentView = embeddedModelsTableView

        let tableArea = PreferenceTableAreaView(
            background: { DevTypeTheme.contrastOverlay(0.035) },
            border: { DevTypeTheme.hairline },
            borderWidth: 1,
            cornerRadius: DevTypeTheme.Radius.control,
            observesDisplayOptions: true
        )
        tableArea.translatesAutoresizingMaskIntoConstraints = false
        tableArea.addSubview(embeddedModelsScrollView)

        let heightConstraint = embeddedModelsScrollView.heightAnchor.constraint(equalToConstant: 0)
        embeddedModelsTableHeightConstraint = heightConstraint
        NSLayoutConstraint.activate([
            embeddedModelsScrollView.topAnchor.constraint(equalTo: tableArea.topAnchor, constant: 4),
            embeddedModelsScrollView.leadingAnchor.constraint(equalTo: tableArea.leadingAnchor, constant: 6),
            embeddedModelsScrollView.trailingAnchor.constraint(equalTo: tableArea.trailingAnchor, constant: -6),
            embeddedModelsScrollView.bottomAnchor.constraint(equalTo: tableArea.bottomAnchor, constant: -4),
            heightConstraint
        ])

        embeddedSectionStack.addArrangedSubview(tableArea)
        tableArea.widthAnchor.constraint(equalTo: embeddedSectionStack.widthAnchor).isActive = true
        embeddedModelsTableView.reloadData()
        updateEmbeddedModelsTableHeight()
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        guard featureAvailable, !embeddedSectionStack.isHidden else { return }
        let width = embeddedModelsTableView.bounds.width
        if width > 0, abs(width - lastEmbeddedModelsTableWidth) > 0.5 {
            lastEmbeddedModelsTableWidth = width
            invalidateEmbeddedModelsRowHeights(invalidateCells: true)
            updateEmbeddedModelsTableHeight()
        }
    }

    func applyTheme(_ snapshot: ThemeSnapshot) {
        guard isViewLoaded, featureAvailable else { return }
        if abs(snapshot.textScale - lastAppliedTextScale) > 0.001 {
            lastAppliedTextScale = snapshot.textScale
            invalidateEmbeddedModelsRowHeights(invalidateCells: true)
            updateEmbeddedModelsTableHeight()
        }
        outputModesSummaryRow?.invalidateLayout()
    }

    override func numberOfRows(in tableView: NSTableView) -> Int {
        if tableView === embeddedModelsTableView {
            return modelStorage.catalog.count
        }
        return super.numberOfRows(in: tableView)
    }

    override func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard tableView === embeddedModelsTableView else {
            return super.tableView(tableView, viewFor: tableColumn, row: row)
        }
        guard row >= 0, row < modelStorage.catalog.count else { return nil }

        let model = modelStorage.catalog[row]
        let cell: EmbeddedModelCellView
        if let reused = tableView.makeView(
            withIdentifier: EmbeddedModelCellView.cellIdentifier,
            owner: self
        ) as? EmbeddedModelCellView {
            cell = reused
        } else {
            cell = EmbeddedModelCellView(frame: .zero)
        }

        let activeModelID = modelStorage.resolvedInstalledModel()?.id
        cell.configure(
            model: model,
            state: modelStorage.state(for: model.id),
            isActive: activeModelID == model.id,
            localization: loc
        )
        cell.onPrimaryAction = { [weak self] in
            self?.handleModelPrimaryAction(modelID: model.id)
        }
        cell.onDeleteAction = { [weak self] in
            self?.handleModelDelete(modelID: model.id)
        }
        return cell
    }

    private func invalidateEmbeddedModelsRowHeights(
        rows: IndexSet? = nil,
        invalidateCells: Bool = false
    ) {
        let count = embeddedModelsTableView.numberOfRows
        guard count > 0 else { return }
        let targetRows = rows ?? IndexSet(integersIn: 0..<count)
        if invalidateCells {
            for row in targetRows {
                if let cell = embeddedModelsTableView.view(
                    atColumn: 0,
                    row: row,
                    makeIfNecessary: false
                ) as? EmbeddedModelCellView {
                    cell.invalidateFlowLayout()
                }
            }
        }
        embeddedModelsTableView.noteHeightOfRows(withIndexesChanged: targetRows)
    }

    private func updateEmbeddedModelsTableHeight() {
        let rowCount = embeddedModelsTableView.numberOfRows
        guard rowCount > 0 else {
            embeddedModelsTableHeightConstraint?.constant = 0
            return
        }
        embeddedModelsTableView.layoutSubtreeIfNeeded()
        let spacing = embeddedModelsTableView.intercellSpacing.height
        var totalHeight: CGFloat = 0
        for row in 0..<rowCount {
            let rowRect = embeddedModelsTableView.rect(ofRow: row)
            if rowRect.height > 0 {
                totalHeight += rowRect.height + spacing
            } else if let cell = embeddedModelsTableView.view(
                atColumn: 0,
                row: row,
                makeIfNecessary: false
            ) {
                totalHeight += max(cell.fittingSize.height, 44) + spacing
            } else {
                totalHeight += 48 + spacing
            }
        }
        let resolvedHeight = ceil(max(totalHeight, embeddedModelsTableView.fittingSize.height))
        if abs((embeddedModelsTableHeightConstraint?.constant ?? -1) - resolvedHeight) > 0.5 {
            embeddedModelsTableHeightConstraint?.constant = resolvedHeight
        }
    }

    private func refreshIdleUnloadSelection() {
        let currentIdle = AIPreferences.embeddedIdleUnloadSeconds
        if let idx = Self.idleUnloadOptions.firstIndex(where: { abs($0.seconds - currentIdle) < 0.5 }) {
            idleUnloadPopup.selectItem(at: idx)
        } else {
            idleUnloadPopup.selectItem(at: 1)
        }
    }

    func handleObservedModelStateChange(modelID: String, state: LocalModelDownloadState) {
        var statesByID: [String: LocalModelDownloadState] = [:]
        for model in modelStorage.catalog {
            statesByID[model.id] = modelStorage.state(for: model.id)
        }
        statesByID[modelID] = state
        refreshLocalModelsUI(
            statesByID: statesByID,
            activeModelID: modelStorage.resolvedInstalledModel()?.id
        )
    }

    func refreshLocalModelsUI(
        statesByID: [String: LocalModelDownloadState]? = nil,
        activeModelID: String? = nil
    ) {
        let resolvedActiveID = activeModelID ?? modelStorage.resolvedInstalledModel()?.id
        let resolvedStates: [String: LocalModelDownloadState]
        if let statesByID {
            resolvedStates = statesByID
        } else {
            var current: [String: LocalModelDownloadState] = [:]
            for model in modelStorage.catalog {
                current[model.id] = modelStorage.state(for: model.id)
            }
            resolvedStates = current
        }

        announceModelTransitions(statesByID: resolvedStates, activeModelID: resolvedActiveID)

        if embeddedModelsTableView.numberOfRows != modelStorage.catalog.count {
            embeddedModelsTableView.reloadData()
        } else {
            var rowsNeedingHeightUpdate = IndexSet()
            for (row, model) in modelStorage.catalog.enumerated() {
                guard let cell = embeddedModelsTableView.view(
                    atColumn: 0,
                    row: row,
                    makeIfNecessary: false
                ) as? EmbeddedModelCellView else { continue }
                let state = resolvedStates[model.id] ?? .notDownloaded
                let visibilityChanged = cell.configure(
                    model: model,
                    state: state,
                    isActive: resolvedActiveID == model.id,
                    localization: loc
                )
                if visibilityChanged {
                    rowsNeedingHeightUpdate.insert(row)
                }
            }
            if !rowsNeedingHeightUpdate.isEmpty {
                invalidateEmbeddedModelsRowHeights(rows: rowsNeedingHeightUpdate)
            }
        }
        updateEmbeddedModelsTableHeight()
    }

    private func announceModelTransitions(
        statesByID: [String: LocalModelDownloadState],
        activeModelID: String?
    ) {
        if !hasCapturedInitialModelStates {
            for model in modelStorage.catalog {
                let state = statesByID[model.id] ?? .notDownloaded
                lastModelPhases[model.id] = EmbeddedModelAnnouncementPhase(state)
            }
            lastActiveModelID = activeModelID
            hasCapturedInitialModelStates = true
            return
        }

        var newlyInstalledIDs: Set<String> = []
        for model in modelStorage.catalog {
            let state = statesByID[model.id] ?? .notDownloaded
            let newPhase = EmbeddedModelAnnouncementPhase(state)
            let previousPhase = lastModelPhases[model.id] ?? .notDownloaded
            lastModelPhases[model.id] = newPhase
            guard newPhase != previousPhase else { continue }

            switch newPhase {
            case .downloading:
                embeddedModelAnnouncementCoordinator.announceImmediate(
                    loc.s("prefs.ai.models.announce.downloading", model.displayName),
                    priority: .medium,
                    deduplicate: false
                )
            case .verifying:
                embeddedModelAnnouncementCoordinator.announceImmediate(
                    loc.s("prefs.ai.models.announce.verifying", model.displayName),
                    priority: .medium,
                    deduplicate: false
                )
            case .installed:
                newlyInstalledIDs.insert(model.id)
                embeddedModelAnnouncementCoordinator.announceImmediate(
                    loc.s("prefs.ai.models.announce.installed", model.displayName),
                    priority: .medium,
                    deduplicate: false
                )
            case .failed(let message):
                embeddedModelAnnouncementCoordinator.announceImmediate(
                    loc.s("prefs.ai.models.announce.failed", model.displayName, message),
                    priority: .high,
                    deduplicate: false
                )
            case .notDownloaded:
                if previousPhase == .installed {
                    embeddedModelAnnouncementCoordinator.announceImmediate(
                        loc.s("prefs.ai.models.announce.deleted", model.displayName),
                        priority: .medium,
                        deduplicate: false
                    )
                }
            }
        }

        let previousActiveID = lastActiveModelID
        lastActiveModelID = activeModelID
        if let activeModelID,
           activeModelID != previousActiveID,
           !newlyInstalledIDs.contains(activeModelID),
           let activeModel = modelStorage.model(withID: activeModelID) {
            embeddedModelAnnouncementCoordinator.announceImmediate(
                loc.s("prefs.ai.models.announce.switched", activeModel.displayName),
                priority: .medium,
                deduplicate: false
            )
        }
    }

    @objc private func idleUnloadChanged(_ sender: NSPopUpButton) {
        guard let seconds = sender.selectedItem?.representedObject as? TimeInterval else { return }
        AIPreferences.embeddedIdleUnloadSeconds = seconds
    }

    private func handleModelPrimaryAction(modelID: String) {
        switch modelStorage.state(for: modelID) {
        case .downloading, .verifying:
            modelStorage.cancelDownload(modelID: modelID)
        case .installed:
            AIPreferences.selectedLocalModelID = modelID
            refreshLocalModelsUI()
            applyAvailabilityPresentation(AITextTransformSupport.availability)
            refreshLiveAvailability()
        case .notDownloaded, .failed:
            Task { [modelStorage] in
                _ = try? await modelStorage.downloadModel(id: modelID)
            }
        }
    }

    private func handleModelDelete(modelID: String) {
        try? modelStorage.deleteModel(id: modelID)
        Task {
            await AITransformRouter.shared.unloadEmbeddedWeights()
        }
        refreshLocalModelsUI()
        applyAvailabilityPresentation(AITextTransformSupport.availability)
        refreshLiveAvailability()
    }

    // MARK: - Provider & Local LLM Configuration

    private func configureLocalLLMConfiguration() {
        localLLMConfigContainer.orientation = .vertical
        localLLMConfigContainer.alignment = .leading
        localLLMConfigContainer.spacing = 6
        localLLMConfigContainer.translatesAutoresizingMaskIntoConstraints = false

        let localEndpointLabel = DevTypeTheme.makeLabel(
            loc.s("prefs.voice.localLLM.endpointLabel"),
            style: .caption, weight: .medium,
            color: DevTypeTheme.textPrimary
        )

        localLLMEndpointField.translatesAutoresizingMaskIntoConstraints = false
        localLLMEndpointField.dtBindFont(style: .footnote)
        localLLMEndpointField.placeholderString = "http://localhost:11434/v1/chat/completions"
        localLLMEndpointField.target = self
        localLLMEndpointField.action = #selector(localLLMEndpointChanged)
        localLLMEndpointField.delegate = self
        localLLMEndpointField.widthAnchor.constraint(greaterThanOrEqualToConstant: 240).isActive = true
        localLLMEndpointField.setAccessibilityLabel(loc.s("prefs.voice.localLLM.endpointLabel"))
        localLLMEndpointField.setAccessibilityTitleUIElement(localEndpointLabel)

        let scanBtn = CapsuleButton(
            title: loc.s("prefs.voice.cleanupModels.scan"),
            symbol: "arrow.clockwise",
            style: .secondary,
            target: self,
            action: #selector(scanLocalModelsClicked)
        )
        localLLMScanButton = scanBtn

        let statusPill = PillBadgeView(
            text: loc.s("prefs.voice.localLLM.endpointStatus"),
            tint: DevTypeTheme.statusGray,
            showsDot: false
        )
        statusPill.translatesAutoresizingMaskIntoConstraints = false
        localLLMStatusPill = statusPill

        let endpointRow = AdaptiveFlowRow(
            views: [localLLMEndpointField, scanBtn, statusPill],
            horizontalSpacing: 8,
            rowSpacing: 8
        )
        localLLMEndpointRow = endpointRow

        let localModelLabel = DevTypeTheme.makeLabel(
            loc.s("prefs.ai.localLLM.modelLabel"),
            style: .caption, weight: .medium,
            color: DevTypeTheme.textPrimary
        )

        localLLMModelPopup.translatesAutoresizingMaskIntoConstraints = false
        localLLMModelPopup.target = self
        localLLMModelPopup.action = #selector(localLLMModelPopupChanged(_:))
        localLLMModelPopup.widthAnchor.constraint(greaterThanOrEqualToConstant: 260).isActive = true
        localLLMModelPopup.setAccessibilityLabel(loc.s("prefs.ai.localLLM.modelLabel"))
        localLLMModelPopup.setAccessibilityTitleUIElement(localModelLabel)

        localLLMModelField.translatesAutoresizingMaskIntoConstraints = false
        localLLMModelField.dtBindFont(style: .footnote)
        localLLMModelField.placeholderString = loc.s("prefs.voice.localLLM.customPlaceholder")
        localLLMModelField.target = self
        localLLMModelField.action = #selector(localLLMModelChanged)
        localLLMModelField.delegate = self
        localLLMModelField.widthAnchor.constraint(greaterThanOrEqualToConstant: 180).isActive = true
        localLLMModelField.isHidden = true
        localLLMModelField.setAccessibilityLabel(loc.s("prefs.ai.localLLM.modelLabel"))
        localLLMModelField.setAccessibilityTitleUIElement(localModelLabel)

        let modelPickerRow = AdaptiveFlowRow(
            views: [localLLMModelPopup, localLLMModelField],
            horizontalSpacing: 8,
            rowSpacing: 8
        )
        localLLMModelPickerRow = modelPickerRow

        let localSubHint = DevTypeTheme.makeLabel(
            loc.s("prefs.voice.cleanupModels.hint"),
            style: .tiny,
            color: DevTypeTheme.textTertiary,
            wrapping: true
        )

        localLLMConfigContainer.addArrangedSubview(localEndpointLabel)
        localLLMConfigContainer.addArrangedSubview(endpointRow)
        localLLMConfigContainer.addArrangedSubview(localModelLabel)
        localLLMConfigContainer.addArrangedSubview(modelPickerRow)
        localLLMConfigContainer.addArrangedSubview(localSubHint)
        NSLayoutConstraint.activate([
            endpointRow.widthAnchor.constraint(equalTo: localLLMConfigContainer.widthAnchor),
            modelPickerRow.widthAnchor.constraint(equalTo: localLLMConfigContainer.widthAnchor),
            localSubHint.widthAnchor.constraint(equalTo: localLLMConfigContainer.widthAnchor)
        ])
    }

    private func updateProviderPill(for mode: AIProviderMode) {
        let locality = routeLocalityProvider(mode)
        if locality == .cloud {
            providerPill?.update(text: loc.s("prefs.ai.pill.cloud"), tint: DevTypeTheme.statusOrange)
            privacyNoteLabel?.stringValue = loc.s("prefs.ai.privacy.cloud")
            return
        }

        privacyNoteLabel?.stringValue = loc.s("prefs.ai.privacy")
        switch mode {
        case .appleIntelligence:
            providerPill?.update(text: "Apple Intelligence", tint: DevTypeTheme.accent)
        case .embeddedLocalLLM:
            providerPill?.update(text: loc.s("prefs.ai.backend.embedded"), tint: DevTypeTheme.accent)
        case .localLLM:
            providerPill?.update(text: loc.s("prefs.ai.pill.localLLM"), tint: DevTypeTheme.accent)
        case .cloudProvider:
            providerPill?.update(text: loc.s("prefs.ai.pill.cloudProvider"), tint: DevTypeTheme.statusOrange)
        case .automatic:
            providerPill?.update(text: loc.s("prefs.ai.pill.onDevice"), tint: DevTypeTheme.accent)
        }
    }

    private func applyAvailabilityPresentation(_ availability: AIModelAvailability) {
        aiAvailabilityLabel.stringValue = loc.s(
            "prefs.ai.availability",
            loc.s(availability.localizationKey)
        )
        switch availability {
        case .available:
            aiAvailabilityLabel.textColor = DevTypeTheme.statusGreen
        case .unavailable:
            aiAvailabilityLabel.textColor = DevTypeTheme.statusOrange
        }
    }

    private func refreshLiveAvailability() {
        availabilityRefreshGeneration &+= 1
        let generation = availabilityRefreshGeneration
        availabilityRefreshTask?.cancel()
        availabilityRefreshTask = Task { [weak self] in
            let availability = await AITransformRouter.shared.refreshedAvailability()
            guard !Task.isCancelled else { return }
            await MainActor.run { [weak self] in
                guard let self, generation == self.availabilityRefreshGeneration else { return }
                self.applyAvailabilityPresentation(availability)
            }
        }
    }

    @objc private func aiProviderModeChanged(_ sender: NSPopUpButton) {
        guard let raw = sender.selectedItem?.representedObject as? String,
              let mode = AIProviderMode(rawValue: raw) else { return }
        AIPreferences.providerMode = mode
        AITransformRouter.shared.invalidateLocalAvailabilityCache(warmUp: true)
        updateProviderPill(for: mode)
        embeddedSectionStack.isHidden = mode != .embeddedLocalLLM
        localLLMConfigContainer.isHidden = mode != .localLLM && mode != .automatic
        cloudConfigContainer.isHidden = mode != .cloudProvider
        if mode == .cloudProvider {
            refreshCloudConfigurationUI()
        } else {
            invalidateCloudKeyValidation(resetPresentation: true)
        }
        refreshLocalModelsUI()
        applyAvailabilityPresentation(AITextTransformSupport.availability)
        refreshLiveAvailability()
    }

    @objc private func localLLMEndpointChanged() {
        invalidateLocalModelScan(resetPresentation: true)
        if commitLocalLLMEndpointField() {
            AITransformRouter.shared.invalidateLocalAvailabilityCache(warmUp: true)
            refreshLiveAvailability()
        }
    }

    @discardableResult
    private func commitLocalLLMEndpointField() -> Bool {
        let text = localLLMEndpointField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty,
              let url = URL(string: text),
              VoicePreferences.setLocalLLMEndpoint(url) else {
            localLLMEndpointField.stringValue = VoicePreferences.localLLMEndpoint.absoluteString
            localLLMStatusPill?.update(
                text: loc.s("prefs.voice.localLLM.endpointInvalid.pill"),
                tint: DevTypeTheme.statusOrange
            )
            localLLMEndpointRow?.invalidateLayout()
            DevTypeAlert.warn(
                title: loc.s("prefs.voice.localLLM.endpointInvalid.title"),
                message: loc.s("prefs.voice.localLLM.endpointInvalid.message"),
                window: view.window
            )
            return false
        }
        localLLMEndpointField.stringValue = url.absoluteString
        localLLMStatusPill?.update(
            text: loc.s("prefs.voice.localLLM.endpointStatus"),
            tint: DevTypeTheme.statusGray
        )
        localLLMEndpointRow?.invalidateLayout()
        return true
    }

    @objc private func localLLMModelChanged() {
        let text = localLLMModelField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.isEmpty {
            AIPreferences.localModelOverride = text
        }
    }

    @objc private func localLLMModelPopupChanged(_ sender: NSPopUpButton) {
        guard let raw = sender.selectedItem?.representedObject as? String else { return }
        if raw == "__shared__" {
            localLLMModelField.isHidden = true
            AIPreferences.localModelOverride = nil
        } else if raw == "__custom__" {
            localLLMModelField.isHidden = false
            localLLMModelField.stringValue = AIPreferences.effectiveLocalModel
        } else {
            localLLMModelField.isHidden = true
            AIPreferences.localModelOverride = raw
            localLLMModelField.stringValue = raw
        }
        localLLMModelPickerRow?.invalidateLayout()
    }

    @objc private func scanLocalModelsClicked() {
        guard commitLocalLLMEndpointField() else { return }
        localLLMScanButton?.isEnabled = false
        localLLMScanButton?.title = loc.s("prefs.voice.cleanupModels.scanning")
        localLLMStatusPill?.update(
            text: loc.s("prefs.voice.cleanupModels.scanning"),
            tint: DevTypeTheme.accent
        )
        localLLMEndpointRow?.invalidateLayout()

        let endpoint = VoicePreferences.localLLMEndpoint
        let request = localModelScanRefresh.begin(endpoint: endpoint)
        localModelScanTask?.cancel()
        localModelScanTask = Task { [weak self] in
            let discovered = await LocalLLMModelCatalog.shared.fetchAvailableLocalModels(endpoint: endpoint)
            guard !Task.isCancelled else { return }
            await MainActor.run { [weak self] in
                guard let self,
                      self.localModelScanRefresh.claim(
                          request,
                          currentEndpoint: VoicePreferences.localLLMEndpoint
                      ) else { return }
                self.applyLocalModelScanResult(discovered)
            }
        }
    }

    func applyLocalModelScanResult(_ discovered: [String]) {
        localModelScanTask = nil
        localLLMScanButton?.isEnabled = true
        localLLMScanButton?.title = loc.s("prefs.voice.cleanupModels.scan")
        let statusMessage: String
        if discovered.isEmpty {
            statusMessage = loc.s("prefs.voice.cleanupModels.none")
            localLLMStatusPill?.update(
                text: statusMessage,
                tint: DevTypeTheme.statusOrange
            )
        } else {
            statusMessage = loc.s("prefs.voice.cleanupModels.found", discovered.count)
            localLLMStatusPill?.update(
                text: statusMessage,
                tint: DevTypeTheme.statusGreen
            )
        }
        statusAnnouncer.announce(statusMessage, priority: .medium, deduplicate: false)
        localLLMEndpointRow?.invalidateLayout()
        refreshLocalLLMModelsPopup(additionalDiscoveredModels: discovered)
        refreshLiveAvailability()
    }

    private func invalidateLocalModelScan(resetPresentation: Bool) {
        localModelScanTask?.cancel()
        localModelScanTask = nil
        localModelScanRefresh.invalidate()
        guard resetPresentation else { return }
        localLLMScanButton?.isEnabled = true
        localLLMScanButton?.title = loc.s("prefs.voice.cleanupModels.scan")
        localLLMStatusPill?.update(
            text: loc.s("prefs.voice.localLLM.endpointStatus"),
            tint: DevTypeTheme.statusGray
        )
        localLLMEndpointRow?.invalidateLayout()
    }

    private func refreshLocalLLMModelsPopup(additionalDiscoveredModels: [String] = []) {
        let overrideModel = AIPreferences.localModelOverride
        localLLMModelPopup.removeAllItems()

        localLLMModelPopup.addItem(
            withTitle: loc.s("prefs.ai.localLLM.useSharedModel", VoicePreferences.localLLMModel)
        )
        localLLMModelPopup.lastItem?.representedObject = "__shared__"
        localLLMModelPopup.menu?.addItem(NSMenuItem.separator())

        let presets: [(title: String, id: String)] = [
            (loc.s("prefs.voice.localLLM.fastRecommended", "Llama 3.2"), "llama3.2"),
            (loc.s("prefs.voice.localLLM.ultraFast", "Llama 3.2 1B"), "llama3.2:1b"),
            ("Qwen 2.5 (3B)", "qwen2.5:3b"),
            ("Qwen 2.5 (7B)", "qwen2.5:7b"),
            ("Phi-3.5 (3.8B)", "phi3.5"),
            ("Mistral (7B)", "mistral"),
            ("Gemma 2 (2B)", "gemma2:2b"),
            ("DeepSeek R1 (1.5B)", "deepseek-r1:1.5b"),
            ("DeepSeek R1 (7B)", "deepseek-r1:7b")
        ]

        for preset in presets {
            localLLMModelPopup.addItem(withTitle: preset.title)
            localLLMModelPopup.lastItem?.representedObject = preset.id
        }

        var addedSeparator = false
        for modelName in additionalDiscoveredModels where !presets.contains(where: { $0.id == modelName }) {
            if !addedSeparator {
                localLLMModelPopup.menu?.addItem(NSMenuItem.separator())
                addedSeparator = true
            }
            localLLMModelPopup.addItem(withTitle: loc.s("prefs.voice.localLLM.installed", modelName))
            localLLMModelPopup.lastItem?.representedObject = modelName
        }

        localLLMModelPopup.menu?.addItem(NSMenuItem.separator())
        localLLMModelPopup.addItem(withTitle: loc.s("prefs.voice.localLLM.customOption"))
        localLLMModelPopup.lastItem?.representedObject = "__custom__"

        guard let overrideModel else {
            localLLMModelPopup.selectItem(at: 0)
            localLLMModelField.isHidden = true
            localLLMModelPickerRow?.invalidateLayout()
            return
        }

        if let matchIndex = localLLMModelPopup.itemArray.firstIndex(where: {
            ($0.representedObject as? String) == overrideModel
        }) {
            localLLMModelPopup.selectItem(at: matchIndex)
            localLLMModelField.isHidden = true
        } else {
            localLLMModelPopup.selectItem(at: localLLMModelPopup.numberOfItems - 1)
            localLLMModelField.isHidden = false
            localLLMModelField.stringValue = overrideModel
        }
        localLLMModelPickerRow?.invalidateLayout()
    }

    // MARK: - Cloud AI Configuration

    private func configureCloudConfiguration() {
        cloudConfigContainer.orientation = .vertical
        cloudConfigContainer.alignment = .leading
        cloudConfigContainer.spacing = 6
        cloudConfigContainer.translatesAutoresizingMaskIntoConstraints = false

        cloudProviderPopup.translatesAutoresizingMaskIntoConstraints = false
        cloudProviderPopup.removeAllItems()
        for provider in CloudAIProvider.allCases {
            cloudProviderPopup.addItem(withTitle: loc.s(provider.localizationKey))
            cloudProviderPopup.lastItem?.representedObject = provider.rawValue
        }
        cloudProviderPopup.target = self
        cloudProviderPopup.action = #selector(cloudProviderChanged(_:))
        cloudProviderPopup.setAccessibilityLabel(loc.s("prefs.ai.cloud.provider"))
        cloudProviderPopup.widthAnchor.constraint(greaterThanOrEqualToConstant: 200).isActive = true
        let cloudProviderRow = makeLabeledControlRow(
            title: loc.s("prefs.ai.cloud.provider"),
            control: cloudProviderPopup
        )

        let modelLabel = DevTypeTheme.makeLabel(
            loc.s("prefs.ai.cloud.model"),
            style: .caption, weight: .medium,
            color: DevTypeTheme.textPrimary
        )
        cloudModelField.translatesAutoresizingMaskIntoConstraints = false
        cloudModelField.dtBindFont(style: .footnote)
        cloudModelField.placeholderString = AIPreferences.cloudProvider.defaultModel
        cloudModelField.target = self
        cloudModelField.action = #selector(cloudModelChanged)
        cloudModelField.delegate = self
        cloudModelField.widthAnchor.constraint(greaterThanOrEqualToConstant: 240).isActive = true
        cloudModelField.setAccessibilityLabel(loc.s("prefs.ai.cloud.model"))
        cloudModelField.setAccessibilityTitleUIElement(modelLabel)

        let selectedProvider = AIPreferences.cloudProvider
        let initialCredential = GeminiCredentialDisplayState.resolve(cloudKeyAccess.readState(selectedProvider))
        cloudCredential = initialCredential

        let keyLabel = DevTypeTheme.makeLabel(
            loc.s("prefs.ai.cloud.apiKey"),
            style: .caption, weight: .medium,
            color: DevTypeTheme.textPrimary
        )
        cloudAPIKeyField.translatesAutoresizingMaskIntoConstraints = false
        cloudAPIKeyField.dtBindFont(style: .footnote)
        cloudAPIKeyField.placeholderString = cloudKeyPlaceholder(for: initialCredential, provider: selectedProvider)
        cloudAPIKeyField.delegate = self
        cloudAPIKeyField.widthAnchor.constraint(greaterThanOrEqualToConstant: 240).isActive = true
        cloudAPIKeyField.setAccessibilityLabel(loc.s("prefs.ai.cloud.apiKey"))
        cloudAPIKeyField.setAccessibilityTitleUIElement(keyLabel)

        let keyPill = PillBadgeView(
            text: loc.s(initialCredential.statusKey),
            tint: initialCredential.tint,
            showsDot: true
        )
        keyPill.translatesAutoresizingMaskIntoConstraints = false
        cloudKeyStatusPill = keyPill

        let saveBtn = CapsuleButton(
            title: loc.s("prefs.voice.gemini.saveValidate"),
            symbol: "key.fill",
            style: .primary,
            target: self,
            action: #selector(cloudKeySaveClicked)
        )
        cloudKeySaveButton = saveBtn

        let deleteBtn = CapsuleButton(
            title: loc.s("prefs.voice.gemini.delete"),
            symbol: "trash",
            style: .destructive,
            target: self,
            action: #selector(cloudKeyDeleteClicked)
        )
        cloudKeyDeleteButton = deleteBtn

        let getKeyButton = CapsuleButton(
            title: loc.s("prefs.ai.cloud.key.getKey"),
            symbol: "arrow.up.right.square",
            style: .secondary,
            target: self,
            action: #selector(cloudKeyGetClicked)
        )
        cloudKeyGetButton = getKeyButton

        let useVoiceButton = CapsuleButton(
            title: loc.s("prefs.ai.cloud.key.useVoiceKey"),
            symbol: "doc.on.doc",
            style: .secondary,
            target: self,
            action: #selector(cloudKeyUseVoiceClicked)
        )
        useVoiceButton.isHidden = true
        cloudKeyUseVoiceButton = useVoiceButton

        let keyActionsRow = AdaptiveFlowRow(
            views: [cloudAPIKeyField, keyPill, saveBtn, deleteBtn, getKeyButton, useVoiceButton],
            horizontalSpacing: 8,
            rowSpacing: 8
        )
        cloudKeyActionsRow = keyActionsRow
        refreshCloudCredentialPresentation(for: selectedProvider)

        let cloudHint = DevTypeTheme.makeLabel(
            loc.s("prefs.ai.cloud.hint"),
            style: .tiny,
            color: DevTypeTheme.textTertiary,
            wrapping: true
        )
        let cloudDisclosure = DevTypeTheme.makeLabel(
            loc.s("prefs.ai.cloud.disclosure"),
            style: .micro,
            color: DevTypeTheme.statusOrange,
            wrapping: true
        )
        let consentRow = makeToggleRow(
            title: loc.s("prefs.ai.cloud.consent"),
            toggle: cloudTextConsentSwitch,
            action: #selector(cloudTextConsentChanged)
        )

        cloudConfigContainer.addArrangedSubview(cloudProviderRow)
        cloudConfigContainer.addArrangedSubview(modelLabel)
        cloudConfigContainer.addArrangedSubview(cloudModelField)
        cloudConfigContainer.addArrangedSubview(keyLabel)
        cloudConfigContainer.addArrangedSubview(keyActionsRow)
        cloudConfigContainer.addArrangedSubview(cloudHint)
        cloudConfigContainer.addArrangedSubview(cloudDisclosure)
        cloudConfigContainer.addArrangedSubview(consentRow)

        NSLayoutConstraint.activate([
            cloudProviderRow.widthAnchor.constraint(equalTo: cloudConfigContainer.widthAnchor),
            cloudModelField.widthAnchor.constraint(equalTo: cloudConfigContainer.widthAnchor),
            keyActionsRow.widthAnchor.constraint(equalTo: cloudConfigContainer.widthAnchor),
            cloudHint.widthAnchor.constraint(equalTo: cloudConfigContainer.widthAnchor),
            cloudDisclosure.widthAnchor.constraint(equalTo: cloudConfigContainer.widthAnchor),
            consentRow.widthAnchor.constraint(equalTo: cloudConfigContainer.widthAnchor)
        ])
    }

    private func refreshCloudConfigurationUI() {
        let provider = AIPreferences.cloudProvider
        if let idx = cloudProviderPopup.itemArray.firstIndex(where: {
            ($0.representedObject as? String) == provider.rawValue
        }) {
            cloudProviderPopup.selectItem(at: idx)
        }
        cloudModelField.placeholderString = provider.defaultModel
        cloudModelField.stringValue = AIPreferences.cloudModel ?? ""
        cloudTextConsentSwitch.state = AIPreferences.hasCloudTextConsent ? .on : .off
        refreshCloudCredentialPresentation(for: provider)
    }

    private func refreshCloudCredentialPresentation(
        for provider: CloudAIProvider = AIPreferences.cloudProvider
    ) {
        guard !cloudKeyValidationLifecycle.isActive else { return }
        let credential = GeminiCredentialDisplayState.resolve(cloudKeyAccess.readState(provider))
        cloudCredential = credential
        cloudKeyStatusPill?.update(
            text: loc.s(credential.statusKey),
            tint: credential.tint
        )
        if cloudAPIKeyField.stringValue.isEmpty {
            cloudAPIKeyField.placeholderString = cloudKeyPlaceholder(for: credential, provider: provider)
        }
        let providerName = loc.s(provider.localizationKey)
        cloudKeyGetButton?.accessibilityLabelProvider = { [loc] _ in
            loc.s("prefs.ai.cloud.key.getKey.ax", providerName)
        }
        cloudKeyUseVoiceButton?.isHidden = !(provider == .gemini
            && credential == .missing
            && GeminiCredentialDisplayState.resolve(cloudKeyAccess.readVoiceGeminiState()) == .configured)
        refreshCloudKeyControls()
    }

    private func cloudKeyPlaceholder(
        for credential: GeminiCredentialDisplayState,
        provider: CloudAIProvider
    ) -> String {
        guard credential == .missing else { return loc.s(credential.placeholderKey) }
        return loc.s("prefs.ai.cloud.key.placeholder", loc.s(provider.localizationKey))
    }

    private var cloudKeyDraft: String {
        cloudAPIKeyField.transientValue.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func refreshCloudKeyControls() {
        let controls = CloudAPIKeyControls.resolve(hasDraft: !cloudKeyDraft.isEmpty, credential: cloudCredential)
        if !cloudKeyValidationLifecycle.isActive {
            cloudKeySaveButton?.title = loc.s(controls.primaryTitleKey)
            cloudKeySaveButton?.isEnabled = controls.primaryAction != .unavailable
        }
        cloudKeyDeleteButton?.isEnabled = controls.canDelete
        cloudKeyActionsRow?.invalidateLayout()
    }

    @objc private func cloudProviderChanged(_ sender: NSPopUpButton) {
        guard let raw = sender.selectedItem?.representedObject as? String,
              let provider = CloudAIProvider(rawValue: raw) else { return }
        invalidateCloudKeyValidation(resetPresentation: true)
        AIPreferences.cloudProvider = provider
        AIPreferences.cloudModel = nil
        clearCloudKeyField()
        refreshCloudConfigurationUI()
        applyAvailabilityPresentation(AITextTransformSupport.availability)
        refreshLiveAvailability()
    }

    @objc private func cloudModelChanged() {
        let text = cloudModelField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        AIPreferences.cloudModel = text.isEmpty ? nil : text
    }

    @objc private func cloudTextConsentChanged() {
        AIPreferences.hasCloudTextConsent = cloudTextConsentSwitch.state == .on
        NotificationCenter.default.post(name: .devTypePreferencesChanged, object: nil)
        applyAvailabilityPresentation(AITextTransformSupport.availability)
        refreshLiveAvailability()
    }

    /// Saves a typed key, or checks the stored one when nothing is typed.
    @objc private func cloudKeySaveClicked() {
        let provider = AIPreferences.cloudProvider
        let draft = cloudKeyDraft
        switch CloudAPIKeyControls.resolve(hasDraft: !draft.isEmpty, credential: cloudCredential).primaryAction {
        case .saveDraft:
            beginCloudKeyCheck(draft, provider: provider, purpose: .saveDraft)
        case .testStored:
            // Read at click time and held only for the request; the field never shows it.
            guard case .available(let stored) = cloudKeyAccess.readState(provider), !stored.isEmpty else {
                refreshCloudCredentialPresentation(for: provider)
                return
            }
            beginCloudKeyCheck(stored, provider: provider, purpose: .testStored)
        case .unavailable:
            break
        }
    }

    private func beginCloudKeyCheck(
        _ key: String,
        provider: CloudAIProvider,
        purpose: CloudAPIKeyVerdict.Purpose
    ) {
        cloudKeyValidationTask?.cancel()
        let request = cloudKeyValidationLifecycle.begin()
        cloudKeySaveButton?.isEnabled = false
        cloudKeySaveButton?.title = loc.s("prefs.voice.gemini.validating")
        cloudKeyStatusPill?.update(
            text: loc.s("prefs.voice.gemini.validatingKey"),
            tint: DevTypeTheme.accent
        )
        cloudKeyActionsRow?.invalidateLayout()

        let validate = cloudKeyAccess.validate
        cloudKeyValidationTask = Task { [weak self] in
            let result = await validate(key, provider)
            guard !Task.isCancelled else { return }
            await MainActor.run { [weak self] in
                guard let self else { return }
                // A test has no draft to compare with: it stands only while the field stays empty.
                let expectedDraft = purpose == .saveDraft ? key : ""
                guard self.cloudKeyValidationLifecycle.claim(
                    request,
                    draftMatches: self.cloudKeyDraft == expectedDraft
                        && AIPreferences.cloudProvider == provider
                ) else { return }
                self.cloudKeyValidationTask = nil
                self.finishCloudKeyCheck(result, key: key, provider: provider, purpose: purpose)
            }
        }
    }

    private func finishCloudKeyCheck(
        _ result: APIKeyValidationResult,
        key: String,
        provider: CloudAIProvider,
        purpose: CloudAPIKeyVerdict.Purpose
    ) {
        if purpose == .saveDraft, result.saveDisposition != .reject {
            guard storeCloudKey(key, provider: provider) else { return }
        }
        refreshCloudKeyControls()
        // Last, so the credential refresh above cannot replace the verdict with "configured".
        showCloudKeyStatus(
            CloudAPIKeyVerdict.resolve(result, purpose: purpose).localizationKey,
            provider: provider,
            tint: CloudAPIKeyVerdict.resolve(result, purpose: purpose).tint
        )
    }

    /// Writes the key and refreshes everything that depends on one being present. Leaves the
    /// upload consent alone: having a key is not agreeing to send text.
    private func storeCloudKey(_ key: String, provider: CloudAIProvider) -> Bool {
        do {
            try cloudKeyAccess.save(key, provider)
        } catch {
            refreshCloudKeyControls()
            presentCloudKeychainFailure(action: .save, provider: provider, error: error)
            return false
        }
        clearCloudKeyField()
        refreshCloudCredentialPresentation(for: provider)
        applyAvailabilityPresentation(AITextTransformSupport.availability)
        refreshLiveAvailability()
        return true
    }

    /// Clears the field editor too: a click on a button does not end editing, and the editor would
    /// otherwise still hold the key.
    private func clearCloudKeyField() {
        cloudAPIKeyField.currentEditor()?.string = ""
        cloudAPIKeyField.stringValue = ""
    }

    private func showCloudKeyStatus(_ key: String, provider: CloudAIProvider, tint: NSColor) {
        let text = loc.s(key, loc.s(provider.localizationKey))
        cloudKeyStatusPill?.update(text: text, tint: tint)
        cloudKeyActionsRow?.invalidateLayout()
        DevTypeAccessibility.announce(text)
    }

    @objc private func cloudKeyGetClicked() {
        guard let url = AIPreferences.cloudProvider.apiKeyPageURL else { return }
        cloudKeyAccess.openURL(url)
    }

    @objc private func cloudKeyUseVoiceClicked() {
        let provider = AIPreferences.cloudProvider
        guard provider == .gemini,
              case .available(let key) = cloudKeyAccess.readVoiceGeminiState(), !key.isEmpty else {
            refreshCloudCredentialPresentation(for: provider)
            return
        }
        invalidateCloudKeyValidation(resetPresentation: true)
        guard storeCloudKey(key, provider: provider) else { return }
        showCloudKeyStatus(
            "prefs.ai.cloud.key.copiedFromVoice",
            provider: provider,
            tint: DevTypeTheme.statusGreen
        )
    }

    @objc private func cloudKeyDeleteClicked() {
        // Before asking, so a check still in flight cannot save the key being deleted.
        invalidateCloudKeyValidation(resetPresentation: true)
        let provider = AIPreferences.cloudProvider
        let name = loc.s(provider.localizationKey)
        DevTypeAlert.confirm(
            title: loc.s("prefs.ai.cloud.key.delete.title", name),
            message: loc.s("prefs.ai.cloud.key.delete.message", name),
            confirmTitle: loc.s("prefs.ai.cloud.key.delete.confirm"),
            destructive: true,
            window: view.window
        ) { [weak self] in
            self?.deleteCloudKey(provider: provider)
        }
    }

    private func deleteCloudKey(provider: CloudAIProvider) {
        invalidateCloudKeyValidation(resetPresentation: true)
        do {
            try cloudKeyAccess.delete(provider)
        } catch {
            presentCloudKeychainFailure(action: .delete, provider: provider, error: error)
            return
        }
        clearCloudKeyField()
        refreshCloudCredentialPresentation(for: AIPreferences.cloudProvider)
        applyAvailabilityPresentation(AITextTransformSupport.availability)
        refreshLiveAvailability()
    }

    private func invalidateCloudKeyValidation(resetPresentation: Bool) {
        let wasValidating = cloudKeyValidationLifecycle.isActive
        cloudKeyValidationTask?.cancel()
        cloudKeyValidationTask = nil
        cloudKeyValidationLifecycle.invalidate()
        guard resetPresentation, wasValidating else { return }
        refreshCloudCredentialPresentation()
    }

    private enum CloudKeychainAction { case save, delete }

    private func presentCloudKeychainFailure(
        action: CloudKeychainAction,
        provider: CloudAIProvider,
        error: Error
    ) {
        let nsError = error as NSError
        let name = loc.s(provider.localizationKey)
        let titleKey: String
        let messageKey: String
        let pillKey: String
        switch action {
        case .save:
            titleKey = "prefs.ai.cloud.key.saveFailed.title"
            messageKey = "prefs.ai.cloud.key.saveFailed.message"
            pillKey = "prefs.voice.keychain.saveFailed.pill"
        case .delete:
            titleKey = "prefs.ai.cloud.key.deleteFailed.title"
            messageKey = "prefs.ai.cloud.key.deleteFailed.message"
            pillKey = "prefs.voice.keychain.deleteFailed.pill"
        }
        DevTypeLog.store.error(
            "[AI] Cloud Keychain operation failed domain=\(nsError.domain, privacy: .public) code=\(nsError.code, privacy: .public)"
        )
        cloudKeyStatusPill?.update(text: loc.s(pillKey), tint: DevTypeTheme.statusOrange)
        DevTypeAlert.warn(title: loc.s(titleKey, name), message: loc.s(messageKey, name), window: view.window)
    }

    func controlTextDidChange(_ notification: Notification) {
        guard let field = notification.object as? NSTextField else { return }
        if field === cloudAPIKeyField {
            invalidateCloudKeyValidation(resetPresentation: true)
            refreshCloudKeyControls()
        }
    }

    func controlTextDidEndEditing(_ notification: Notification) {
        guard let field = notification.object as? NSTextField else { return }
        if field === localLLMEndpointField {
            localLLMEndpointChanged()
        } else if field === localLLMModelField {
            localLLMModelChanged()
        } else if field === cloudModelField {
            cloudModelChanged()
        }
    }
}
