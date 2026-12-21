import AppKit
import Carbon
import ExpanderEngine

// MARK: - AI

/// On-device AI transforms: enablement, backend provider, local LLM endpoint/model,
/// palette shortcut, assistant behavior, per-action output modes, and the typed-path allowlist.
final class AIPreferencesViewController: PreferencesPaneViewController, NSTextFieldDelegate {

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
             .formal, .friendly, .bulletize, .promptEnhance, .complete, .custom:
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
    private var modelObserverToken: UUID?

    weak var hotkeyManager: HotkeyManager?
    private let aiEnabledSwitch = NSSwitch()
    private let aiTypedTriggersSwitch = NSSwitch()
    private let aiRemoveMarkdownSwitch = NSSwitch()
    private let aiTagSuggestionsSwitch = NSSwitch()
    private let aiSemanticRoutingSwitch = NSSwitch()
    private let lappiAskSwitch = NSSwitch()
    private let lappiRecordSwitch = NSSwitch()
    private var providerPill: PillBadgeView?
    private let providerPopup = DevTypeTheme.makePopUpButton()
    private let localLLMConfigContainer = NSStackView()
    private let localLLMEndpointField = NSTextField()
    private var localLLMScanButton: CapsuleButton?
    private var localLLMStatusPill: PillBadgeView?
    private var localLLMEndpointRow: AdaptiveFlowRow?
    private let localLLMModelPopup = DevTypeTheme.makePopUpButton()
    private let localLLMModelField = NSTextField()
    private var localLLMModelPickerRow: AdaptiveFlowRow?

    var localLLMEndpointRowForTesting: AdaptiveFlowRow? { localLLMEndpointRow }
    var localLLMModelPickerRowForTesting: AdaptiveFlowRow? { localLLMModelPickerRow }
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
    private var modelStatusLabels: [String: NSTextField] = [:]
    private var modelProgressBars: [String: NSProgressIndicator] = [:]
    private var modelPrimaryButtons: [String: CapsuleButton] = [:]
    private var modelDeleteButtons: [String: CapsuleButton] = [:]
    private var aiPaletteRecorder: ShortcutRecorderView?
    private var inlineCompletionRecorder: ShortcutRecorderView?
    private let inlineCompletionPauseSwitch = NSSwitch()
    private var aiOutputModePopups: [AITransformKind: NSPopUpButton] = [:]
    private let outputModesSummaryLabel = DevTypeTheme.makeLabel(
        "",
        style: .footnote, weight: .medium,
        color: DevTypeTheme.textPrimary,
        wrapping: true
    )
    var outputModesDisclosureButton: AccessibleDisclosureButton?
    private let outputModesListContainer = PreferenceRowView()
    var isOutputModesExpanded: Bool {
        outputModesDisclosureButton?.isExpanded ?? false
    }
    let allowlistEditor: AppListEditorView
    let inlineCompletionAllowlistEditor: AppListEditorView

    var aiAllowlistField: NSTextField { allowlistEditor.bundleIDField }

    private static let idleUnloadOptions: [(seconds: TimeInterval, key: String)] = [
        (60, "prefs.ai.idleUnload.1m"),
        (300, "prefs.ai.idleUnload.5m"),
        (900, "prefs.ai.idleUnload.15m"),
        (1800, "prefs.ai.idleUnload.30m"),
        (0, "prefs.ai.idleUnload.never")
    ]

    init(
        featureAvailable: Bool = true,
        showExperimentalLappi: Bool = AIPreferencesViewController.shouldShowExperimentalLappi(),
        modelStorage: LocalModelStorageManager = .shared
    ) {
        self.featureAvailable = featureAvailable
        self.showExperimentalLappi = showExperimentalLappi
        self.modelStorage = modelStorage
        allowlistEditor = Self.makeAllowlistEditor()
        inlineCompletionAllowlistEditor = Self.makeInlineCompletionAllowlistEditor()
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
        inlineCompletionAllowlistEditor.onAdd = { [weak self] bundleIDs in
            for bundleID in bundleIDs {
                AIPreferences.addInlineCompletionApp(bundleID)
            }
            NotificationCenter.default.post(name: .devTypePreferencesChanged, object: nil)
            self?.reload()
        }
        inlineCompletionAllowlistEditor.onRemove = { [weak self] bundleIDs in
            AIPreferences.removeInlineCompletionApps(bundleIDs)
            NotificationCenter.default.post(name: .devTypePreferencesChanged, object: nil)
            self?.reload()
        }
        modelObserverToken = modelStorage.addObserver { [weak self] _, _ in
            DispatchQueue.main.async {
                self?.refreshLocalModelsUI()
                self?.applyAvailabilityPresentation(AITextTransformSupport.availability)
                self?.refreshLiveAvailability()
            }
        }
    }

    deinit {
        if let token = modelObserverToken {
            modelStorage.removeObserver(token)
        }
        localModelScanTask?.cancel()
        availabilityRefreshTask?.cancel()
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

    private static func makeInlineCompletionAllowlistEditor() -> AppListEditorView {
        let loc = LocalizationManager.shared
        return AppListEditorView(
            configuration: AppListEditorConfiguration(
                columnIdentifier: "aiInlineCompleteAllow",
                tableAccessibilityLabel: loc.s("prefs.ai.inlineCompletion.allowlist"),
                emptyMessage: loc.s("prefs.ai.inlineCompletion.allowlist.empty"),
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
        buildEmbeddedModelSection()

        let privacyNote = DevTypeTheme.makeLabel(
            loc.s("prefs.ai.privacy"),
            style: .micro,
            color: DevTypeTheme.textTertiary,
            wrapping: true
        )
        privacyNote.translatesAutoresizingMaskIntoConstraints = false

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
                privacyNote,
                typedTriggersDivider,
                typedTriggersRow,
                typedTriggersHint,
                aiAvailabilityLabel
            ]
        )
        if let cardStack = typedTriggersDivider.superview {
            typedTriggersDivider.widthAnchor.constraint(equalTo: cardStack.widthAnchor).isActive = true
            localLLMConfigContainer.widthAnchor.constraint(equalTo: cardStack.widthAnchor).isActive = true
        }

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
            tagRow, tagHint,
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
                lappiRecordRow, lappiRecordHint,
            ])
        }
        stackInCard(behaviorCard, views: behaviorRows)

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

        let summaryActions = NSStackView(views: [disclosureButton, resetModesButton])
        summaryActions.orientation = .horizontal
        summaryActions.alignment = .centerY
        summaryActions.spacing = 8
        summaryActions.translatesAutoresizingMaskIntoConstraints = false

        let summaryRow = PreferenceRowView()
        summaryRow.translatesAutoresizingMaskIntoConstraints = false
        summaryRow.addSubview(outputModesSummaryLabel)
        summaryRow.addSubview(summaryActions)
        NSLayoutConstraint.activate([
            outputModesSummaryLabel.leadingAnchor.constraint(equalTo: summaryRow.leadingAnchor),
            outputModesSummaryLabel.centerYAnchor.constraint(equalTo: summaryRow.centerYAnchor),
            outputModesSummaryLabel.trailingAnchor.constraint(lessThanOrEqualTo: summaryActions.leadingAnchor, constant: -12),
            summaryActions.trailingAnchor.constraint(equalTo: summaryRow.trailingAnchor),
            summaryActions.topAnchor.constraint(greaterThanOrEqualTo: summaryRow.topAnchor),
            summaryActions.bottomAnchor.constraint(lessThanOrEqualTo: summaryRow.bottomAnchor),
            summaryActions.centerYAnchor.constraint(equalTo: summaryRow.centerYAnchor),
            summaryRow.heightAnchor.constraint(greaterThanOrEqualToConstant: 26),
        ])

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
            groupedStack.bottomAnchor.constraint(equalTo: outputModesListContainer.bottomAnchor),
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

        stackInCard(modesCard, views: [modesHint, summaryRow, outputModesListContainer])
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

        // Phase 2 opt-in inline completion pause trigger & per-app allowlist
        let inlineCard = makeCard(title: loc.s("prefs.ai.inlineCompletion.card"), symbol: "text.cursor")
        let inlinePauseRow = makeToggleRow(
            title: loc.s("prefs.ai.inlineCompletion.pauseToggle"),
            toggle: inlineCompletionPauseSwitch,
            action: #selector(inlineCompletionPauseChanged)
        )
        let inlinePauseHint = DevTypeTheme.makeLabel(
            loc.s("prefs.ai.inlineCompletion.pauseHint"),
            style: .micro,
            color: DevTypeTheme.textTertiary,
            wrapping: true
        )
        inlinePauseHint.translatesAutoresizingMaskIntoConstraints = false
        stackInCard(inlineCard, views: [inlinePauseRow, inlinePauseHint, inlineCompletionAllowlistEditor])

        let cards = [enableCard, hotkeyCard, behaviorCard, modesCard, allowCard, inlineCard]
        for card in cards {
            stack.addArrangedSubview(card)
        }
        pinWidth(of: cards, to: stack)
    }

    override func reload() {
        guard isViewLoaded else { return }
        aiEnabledSwitch.state = AIPreferences.isEnabled ? .on : .off
        aiPaletteRecorder?.setShortcut(HotkeyPreferences.aiPaletteShortcut)
        inlineCompletionRecorder?.setShortcut(HotkeyPreferences.inlineCompletionShortcut)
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
        refreshIdleUnloadSelection()
        refreshLocalModelsUI()
        localLLMEndpointField.stringValue = VoicePreferences.localLLMEndpoint.absoluteString
        refreshLocalLLMModelsPopup()

        // Show immediate availability, then probe the active backend asynchronously so
        // local loopback servers reflect live reachability without blocking the main thread.
        applyAvailabilityPresentation(AITextTransformSupport.availability)
        refreshLiveAvailability()

        for (kind, popup) in aiOutputModePopups {
            let mode = AIPreferences.outputMode(for: kind)
            let index = mode == .direct ? 0 : 1
            popup.selectItem(at: index)
        }
        refreshOutputModesSummary()
        allowlistEditor.setItems(AIPreferences.typedPathAllowlist)
        allowlistEditor.refreshQuickAction()
        inlineCompletionPauseSwitch.state = AIPreferences.isInlineCompletionPauseEnabled ? .on : .off
        inlineCompletionPauseSwitch.isEnabled = AIPreferences.isEnabled
        inlineCompletionAllowlistEditor.setItems(AIPreferences.inlineCompletionAllowlist)
        inlineCompletionAllowlistEditor.refreshQuickAction()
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

        let completeDivider = HairlineView()
        completeDivider.translatesAutoresizingMaskIntoConstraints = false

        let completeTitle = DevTypeTheme.makeLabel(
            loc.s("prefs.ai.inlineCompletion.hotkey"),
            style: .caption2,
            weight: .semibold,
            color: DevTypeTheme.textPrimary
        )
        completeTitle.translatesAutoresizingMaskIntoConstraints = false

        let completeHint = DevTypeTheme.makeLabel(
            loc.s("prefs.ai.inlineCompletion.hotkey.hint"),
            style: .micro,
            color: DevTypeTheme.textTertiary,
            wrapping: true
        )
        completeHint.translatesAutoresizingMaskIntoConstraints = false

        let completeRecorder = ShortcutRecorderView(
            shortcut: HotkeyPreferences.inlineCompletionShortcut,
            accessibilityLabel: loc.s("prefs.ai.inlineCompletion.hotkey")
        )
        completeRecorder.onChange = { [weak self] shortcut in
            self?.applyInlineCompletionShortcut(shortcut)
        }
        inlineCompletionRecorder = completeRecorder
        let completeResetButton = CapsuleButton(
            title: loc.s("prefs.ai.inlineCompletion.hotkey.reset"),
            symbol: "arrow.counterclockwise",
            style: .secondary,
            target: self,
            action: #selector(resetInlineCompletionShortcut)
        )
        let completeRow = NSStackView(views: [completeRecorder, completeResetButton])
        completeRow.orientation = .horizontal
        completeRow.spacing = 10
        completeRow.translatesAutoresizingMaskIntoConstraints = false

        stackInCard(hotkeyCard, views: [
            hotkeyHint,
            recorderRow,
            completeDivider,
            completeTitle,
            completeHint,
            completeRow
        ])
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

    private func applyInlineCompletionShortcut(_ shortcut: DevTypeShortcut?) {
        HotkeyBindingApply.apply(shortcut, .inlineCompletion, hotkeyManager, loc, view.window, reload)
    }

    @objc private func resetInlineCompletionShortcut() {
        HotkeyPreferences.resetInlineCompletionShortcut()
        applyInlineCompletionShortcut(.inlineCompletionDefault)
    }

    @objc private func inlineCompletionPauseChanged() {
        AIPreferences.isInlineCompletionPauseEnabled = inlineCompletionPauseSwitch.state == .on
        NotificationCenter.default.post(name: .devTypePreferencesChanged, object: nil)
        reload()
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

        modelStatusLabels.removeAll()
        modelProgressBars.removeAll()
        modelPrimaryButtons.removeAll()
        modelDeleteButtons.removeAll()

        for model in modelStorage.catalog {
            let row = buildModelRow(for: model)
            embeddedSectionStack.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: embeddedSectionStack.widthAnchor).isActive = true
        }
    }

    private func buildModelRow(for model: CuratedLocalModel) -> NSView {
        let titleSuffix = model.isRecommended ? " · \(loc.s("prefs.ai.models.recommended"))" : ""
        let nameLabel = DevTypeTheme.makeLabel(
            "\(model.displayName) (\(model.quantization), \(model.formattedSize))\(titleSuffix)",
            style: .footnote, weight: .medium,
            color: DevTypeTheme.textPrimary,
            wrapping: true
        )
        nameLabel.translatesAutoresizingMaskIntoConstraints = false

        let statusLabel = DevTypeTheme.makeLabel(
            "",
            style: .micro,
            color: DevTypeTheme.textSecondary,
            wrapping: true
        )
        statusLabel.translatesAutoresizingMaskIntoConstraints = false
        modelStatusLabels[model.id] = statusLabel

        let progressBar = NSProgressIndicator()
        progressBar.style = .bar
        progressBar.isIndeterminate = false
        progressBar.isHidden = true
        progressBar.translatesAutoresizingMaskIntoConstraints = false
        modelProgressBars[model.id] = progressBar

        let primaryButton = CapsuleButton(
            title: loc.s("prefs.ai.models.action.download"),
            symbol: "arrow.down.circle",
            style: .secondary,
            target: self,
            action: #selector(modelPrimaryActionClicked(_:))
        )
        primaryButton.identifier = NSUserInterfaceItemIdentifier(model.id)
        modelPrimaryButtons[model.id] = primaryButton

        let deleteButton = CapsuleButton(
            title: loc.s("prefs.ai.models.action.delete"),
            symbol: "trash",
            style: .secondary,
            target: self,
            action: #selector(modelDeleteClicked(_:))
        )
        deleteButton.identifier = NSUserInterfaceItemIdentifier(model.id)
        deleteButton.isHidden = true
        modelDeleteButtons[model.id] = deleteButton

        let infoStack = NSStackView(views: [nameLabel, statusLabel, progressBar])
        infoStack.orientation = .vertical
        infoStack.alignment = .leading
        infoStack.spacing = 3
        infoStack.translatesAutoresizingMaskIntoConstraints = false

        let actionsStack = NSStackView(views: [primaryButton, deleteButton])
        actionsStack.orientation = .horizontal
        actionsStack.alignment = .centerY
        actionsStack.spacing = 6
        actionsStack.translatesAutoresizingMaskIntoConstraints = false

        let container = PreferenceRowView()
        container.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(infoStack)
        container.addSubview(actionsStack)
        NSLayoutConstraint.activate([
            infoStack.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            infoStack.topAnchor.constraint(equalTo: container.topAnchor, constant: 2),
            infoStack.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -2),
            infoStack.trailingAnchor.constraint(lessThanOrEqualTo: actionsStack.leadingAnchor, constant: -10),
            progressBar.widthAnchor.constraint(lessThanOrEqualToConstant: 200),
            actionsStack.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            actionsStack.centerYAnchor.constraint(equalTo: container.centerYAnchor)
        ])
        return container
    }

    private func refreshIdleUnloadSelection() {
        let currentIdle = AIPreferences.embeddedIdleUnloadSeconds
        if let idx = Self.idleUnloadOptions.firstIndex(where: { abs($0.seconds - currentIdle) < 0.5 }) {
            idleUnloadPopup.selectItem(at: idx)
        } else {
            idleUnloadPopup.selectItem(at: 1)
        }
    }

    private func refreshLocalModelsUI() {
        let activeModelID = modelStorage.resolvedInstalledModel()?.id
        for model in modelStorage.catalog {
            let state = modelStorage.state(for: model.id)
            let statusLabel = modelStatusLabels[model.id]
            let progressBar = modelProgressBars[model.id]
            let primaryButton = modelPrimaryButtons[model.id]
            let deleteButton = modelDeleteButtons[model.id]

            switch state {
            case .notDownloaded:
                statusLabel?.stringValue = loc.s("prefs.ai.models.status.notDownloaded")
                statusLabel?.textColor = DevTypeTheme.textSecondary
                progressBar?.isHidden = true
                primaryButton?.isHidden = false
                primaryButton?.title = loc.s("prefs.ai.models.action.download")
                primaryButton?.setSymbol("arrow.down.circle")
                deleteButton?.isHidden = true

            case .downloading(let progress):
                let percent = Int((progress * 100).rounded())
                statusLabel?.stringValue = loc.s("prefs.ai.models.status.downloading", percent)
                statusLabel?.textColor = DevTypeTheme.accent
                progressBar?.isIndeterminate = false
                progressBar?.doubleValue = progress * 100
                progressBar?.isHidden = false
                primaryButton?.isHidden = false
                primaryButton?.title = loc.s("prefs.ai.models.action.cancel")
                primaryButton?.setSymbol("xmark.circle")
                deleteButton?.isHidden = true

            case .verifying:
                statusLabel?.stringValue = loc.s("prefs.ai.models.status.verifying")
                statusLabel?.textColor = DevTypeTheme.accent
                progressBar?.isIndeterminate = true
                progressBar?.startAnimation(nil)
                progressBar?.isHidden = false
                primaryButton?.isHidden = false
                primaryButton?.title = loc.s("prefs.ai.models.action.cancel")
                primaryButton?.setSymbol("xmark.circle")
                deleteButton?.isHidden = true

            case .installed:
                let isActive = activeModelID == model.id
                statusLabel?.stringValue = loc.s(
                    isActive ? "prefs.ai.models.status.active" : "prefs.ai.models.status.installed"
                )
                statusLabel?.textColor = isActive ? DevTypeTheme.statusGreen : DevTypeTheme.textSecondary
                progressBar?.stopAnimation(nil)
                progressBar?.isHidden = true
                primaryButton?.isHidden = isActive
                primaryButton?.title = loc.s("prefs.ai.models.action.use")
                primaryButton?.setSymbol("checkmark.circle")
                deleteButton?.isHidden = false

            case .failed(let message):
                statusLabel?.stringValue = loc.s("prefs.ai.models.status.failed", message)
                statusLabel?.textColor = DevTypeTheme.statusOrange
                progressBar?.stopAnimation(nil)
                progressBar?.isHidden = true
                primaryButton?.isHidden = false
                primaryButton?.title = loc.s("prefs.ai.models.action.download")
                primaryButton?.setSymbol("arrow.down.circle")
                deleteButton?.isHidden = true
            }
        }
    }

    @objc private func idleUnloadChanged(_ sender: NSPopUpButton) {
        guard let seconds = sender.selectedItem?.representedObject as? TimeInterval else { return }
        AIPreferences.embeddedIdleUnloadSeconds = seconds
    }

    @objc private func modelPrimaryActionClicked(_ sender: CapsuleButton) {
        guard let modelID = sender.identifier?.rawValue else { return }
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

    @objc private func modelDeleteClicked(_ sender: CapsuleButton) {
        guard let modelID = sender.identifier?.rawValue else { return }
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
        switch mode {
        case .appleIntelligence:
            providerPill?.update(text: "Apple Intelligence", tint: DevTypeTheme.accent)
        case .embeddedLocalLLM:
            providerPill?.update(text: loc.s("prefs.ai.backend.embedded"), tint: DevTypeTheme.accent)
        case .localLLM:
            providerPill?.update(text: loc.s("prefs.ai.pill.localLLM"), tint: DevTypeTheme.accent)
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

    func controlTextDidEndEditing(_ notification: Notification) {
        guard let field = notification.object as? NSTextField else { return }
        if field === localLLMEndpointField {
            localLLMEndpointChanged()
        } else if field === localLLMModelField {
            localLLMModelChanged()
        }
    }
}
