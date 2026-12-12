import AppKit
import Carbon
import ExpanderEngine

// MARK: - AI

/// Apple Intelligence transforms: enablement, the palette shortcut, assistant behavior,
/// per-action output modes, and the typed-path allowlist.
final class AIPreferencesViewController: PreferencesPaneViewController {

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
    private var modelObserverToken: UUID?

    weak var hotkeyManager: HotkeyManager?
    private let aiEnabledSwitch = NSSwitch()
    private let aiRemoveMarkdownSwitch = NSSwitch()
    private let aiTagSuggestionsSwitch = NSSwitch()
    private let aiSemanticRoutingSwitch = NSSwitch()
    private let lappiAskSwitch = NSSwitch()
    private let lappiRecordSwitch = NSSwitch()
    private let aiAvailabilityLabel = DevTypeTheme.makeLabel(
        "",
        style: .caption2,
        color: DevTypeTheme.textSecondary,
        wrapping: true
    )
    private let backendPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let idleUnloadPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let embeddedSectionStack = NSStackView()
    private let localHTTPSectionStack = NSStackView()
    private let localHTTPEndpointField = NSTextField()
    private let localHTTPModelField = NSTextField()
    private let localHTTPStatusLabel = DevTypeTheme.makeLabel(
        "",
        style: .micro,
        color: DevTypeTheme.textSecondary,
        wrapping: true
    )
    private var modelStatusLabels: [String: NSTextField] = [:]
    private var modelProgressBars: [String: NSProgressIndicator] = [:]
    private var modelPrimaryButtons: [String: CapsuleButton] = [:]
    private var modelDeleteButtons: [String: CapsuleButton] = [:]
    private var aiPaletteRecorder: ShortcutRecorderView?
    private var aiOutputModePopups: [AITransformKind: NSPopUpButton] = [:]
    private let outputModesSummaryLabel = DevTypeTheme.makeLabel(
        "",
        style: .footnote, weight: .medium,
        color: DevTypeTheme.textPrimary,
        wrapping: true
    )
    private var outputModesDisclosureButton: CapsuleButton?
    private let outputModesListContainer = PreferenceRowView()
    private(set) var isOutputModesExpanded = false
    let allowlistEditor: AppListEditorView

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
        modelObserverToken = modelStorage.addObserver { [weak self] _, _ in
            DispatchQueue.main.async {
                self?.refreshLocalModelsUI()
                self?.refreshAvailabilityUI()
            }
        }
    }

    deinit {
        if let token = modelObserverToken {
            modelStorage.removeObserver(token)
        }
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
            let unsupportedCard = makeCard(title: loc.s("prefs.tab.ai"), symbol: "sparkles")
            let disclaimerPill = PillBadgeView(text: "Apple Intelligence", tint: DevTypeTheme.statusOrange, showsDot: true)
            disclaimerPill.translatesAutoresizingMaskIntoConstraints = false

            let note = DevTypeTheme.makeLabel(
                loc.s("ai.availability.requirement"),
                style: .caption,
                color: DevTypeTheme.textSecondary,
                wrapping: true
            )
            note.translatesAutoresizingMaskIntoConstraints = false
            stackInCard(unsupportedCard, views: [disclaimerPill, note])
            stack.addArrangedSubview(unsupportedCard)
            pinWidth(of: [unsupportedCard], to: stack)
            return
        }

        // Enable + availability + backend & model manager
        let enableCard = makeCard(title: loc.s("prefs.ai.enable.card"), symbol: "sparkles")
        let disclaimerPill = PillBadgeView(text: loc.s("prefs.ai.pill.onDevice"), tint: DevTypeTheme.accent, showsDot: true)
        disclaimerPill.translatesAutoresizingMaskIntoConstraints = false

        let enableRow = makeToggleRow(
            title: loc.s("prefs.ai.enable"),
            toggle: aiEnabledSwitch,
            action: #selector(aiEnabledChanged)
        )
        let privacyNote = DevTypeTheme.makeLabel(
            loc.s("prefs.ai.privacy"),
            style: .micro,
            color: DevTypeTheme.textTertiary,
            wrapping: true
        )
        privacyNote.translatesAutoresizingMaskIntoConstraints = false
        aiAvailabilityLabel.translatesAutoresizingMaskIntoConstraints = false

        let backendDivider = DevTypeTheme.makeHairline()
        backendPopup.translatesAutoresizingMaskIntoConstraints = false
        backendPopup.removeAllItems()
        for backend in AITransformBackendKind.allCases {
            backendPopup.addItem(withTitle: loc.s(backend.localizationKey))
            backendPopup.lastItem?.representedObject = backend.rawValue
        }
        backendPopup.target = self
        backendPopup.action = #selector(aiBackendChanged(_:))
        backendPopup.setAccessibilityLabel(loc.s("prefs.ai.backend"))
        let backendRow = makeLabeledControlRow(
            title: loc.s("prefs.ai.backend"),
            control: backendPopup
        )

        buildEmbeddedModelSection()
        buildLocalHTTPSection()

        stackInCard(enableCard, views: [
            disclaimerPill,
            enableRow,
            privacyNote,
            aiAvailabilityLabel,
            backendDivider,
            backendRow,
            embeddedSectionStack,
            localHTTPSectionStack
        ])

        // Palette hotkey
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

        let disclosureButton = CapsuleButton(
            title: loc.s("prefs.ai.outputModes.showAll"),
            symbol: "chevron.right",
            style: .secondary,
            target: self,
            action: #selector(toggleOutputModesExpanded)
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
        outputModesListContainer.isHidden = !isOutputModesExpanded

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
                let popup = NSPopUpButton(frame: .zero, pullsDown: false)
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

        let cards = [enableCard, hotkeyCard, behaviorCard, modesCard, allowCard]
        for card in cards {
            stack.addArrangedSubview(card)
        }
        pinWidth(of: cards, to: stack)
    }

    override func reload() {
        guard isViewLoaded else { return }
        aiEnabledSwitch.state = AIPreferences.isEnabled ? .on : .off
        aiRemoveMarkdownSwitch.state = AIPreferences.removesMarkdown ? .on : .off
        aiTagSuggestionsSwitch.state = SnippetTagSuggester.isEnabled ? .on : .off
        aiSemanticRoutingSwitch.state = AIPreferences.isSemanticRoutingEnabled ? .on : .off
        if showExperimentalLappi {
            lappiAskSwitch.state = LappiPreferences.isAskEnabled ? .on : .off
            lappiRecordSwitch.state = LappiPreferences.isRecordEnabled ? .on : .off
        }
        // One read per reload.
        refreshAvailabilityUI()
        refreshBackendSelectionUI()
        refreshLocalModelsUI()
        refreshLocalHTTPFieldsUI()
        aiPaletteRecorder?.setShortcut(HotkeyPreferences.aiPaletteShortcut)
        for (kind, popup) in aiOutputModePopups {
            let mode = AIPreferences.outputMode(for: kind)
            let index = mode == .direct ? 0 : 1
            popup.selectItem(at: index)
        }
        refreshOutputModesSummary()
        allowlistEditor.setItems(AIPreferences.typedPathAllowlist)
        allowlistEditor.refreshQuickAction()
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

    @objc private func toggleOutputModesExpanded() {
        isOutputModesExpanded.toggle()
        outputModesListContainer.isHidden = !isOutputModesExpanded
        outputModesDisclosureButton?.title = loc.s(
            isOutputModesExpanded ? "prefs.ai.outputModes.hideAll" : "prefs.ai.outputModes.showAll"
        )
        outputModesDisclosureButton?.setSymbol(isOutputModesExpanded ? "chevron.down" : "chevron.right")
    }

    @objc private func aiEnabledChanged() {
        AIPreferences.isEnabled = aiEnabledSwitch.state == .on
        reload()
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

    // MARK: - Embedded Local LLM & Local HTTP UI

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
        progressBar.minValue = 0
        progressBar.maxValue = 1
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

    private func buildLocalHTTPSection() {
        localHTTPSectionStack.orientation = .vertical
        localHTTPSectionStack.alignment = .leading
        localHTTPSectionStack.spacing = 8
        localHTTPSectionStack.translatesAutoresizingMaskIntoConstraints = false
        for subview in localHTTPSectionStack.arrangedSubviews {
            localHTTPSectionStack.removeArrangedSubview(subview)
            subview.removeFromSuperview()
        }

        let hint = DevTypeTheme.makeLabel(
            loc.s("prefs.ai.localHTTP.hint"),
            style: .micro,
            color: DevTypeTheme.textTertiary,
            wrapping: true
        )
        hint.translatesAutoresizingMaskIntoConstraints = false

        localHTTPEndpointField.placeholderString = "http://localhost:11434/v1/chat/completions"
        localHTTPEndpointField.translatesAutoresizingMaskIntoConstraints = false
        localHTTPEndpointField.widthAnchor.constraint(greaterThanOrEqualToConstant: 240).isActive = true
        let endpointRow = makeLabeledControlRow(
            title: loc.s("prefs.ai.localHTTP.endpoint"),
            control: localHTTPEndpointField
        )

        localHTTPModelField.placeholderString = "llama3.2"
        localHTTPModelField.translatesAutoresizingMaskIntoConstraints = false
        localHTTPModelField.widthAnchor.constraint(greaterThanOrEqualToConstant: 180).isActive = true
        let modelRow = makeLabeledControlRow(
            title: loc.s("prefs.ai.localHTTP.model"),
            control: localHTTPModelField
        )

        let saveButton = CapsuleButton(
            title: loc.s("prefs.ai.localHTTP.save"),
            symbol: "checkmark.circle",
            style: .secondary,
            target: self,
            action: #selector(saveLocalHTTPSettings)
        )
        localHTTPStatusLabel.translatesAutoresizingMaskIntoConstraints = false

        localHTTPSectionStack.addArrangedSubview(hint)
        localHTTPSectionStack.addArrangedSubview(endpointRow)
        localHTTPSectionStack.addArrangedSubview(modelRow)
        localHTTPSectionStack.addArrangedSubview(saveButton)
        localHTTPSectionStack.addArrangedSubview(localHTTPStatusLabel)
        hint.widthAnchor.constraint(equalTo: localHTTPSectionStack.widthAnchor).isActive = true
        endpointRow.widthAnchor.constraint(equalTo: localHTTPSectionStack.widthAnchor).isActive = true
        modelRow.widthAnchor.constraint(equalTo: localHTTPSectionStack.widthAnchor).isActive = true
    }

    private func refreshAvailabilityUI() {
        let availability = AITransformRouter.availability(
            for: AIPreferences.selectedBackend,
            storage: modelStorage
        )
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

    private func refreshBackendSelectionUI() {
        let selected = AIPreferences.selectedBackend
        if let idx = AITransformBackendKind.allCases.firstIndex(of: selected) {
            backendPopup.selectItem(at: idx)
        }
        embeddedSectionStack.isHidden = selected != .embeddedLocalLLM
        localHTTPSectionStack.isHidden = selected != .localHTTP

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
                progressBar?.doubleValue = progress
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

    private func refreshLocalHTTPFieldsUI() {
        localHTTPEndpointField.stringValue = AIPreferences.localHTTPEndpoint.absoluteString
        localHTTPModelField.stringValue = AIPreferences.localHTTPModel
    }

    @objc private func aiBackendChanged(_ sender: NSPopUpButton) {
        guard let raw = sender.selectedItem?.representedObject as? String,
              let backend = AITransformBackendKind(rawValue: raw) else { return }
        AIPreferences.selectedBackend = backend
        refreshBackendSelectionUI()
        refreshAvailabilityUI()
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
            refreshAvailabilityUI()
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
        refreshAvailabilityUI()
    }

    @objc private func saveLocalHTTPSettings() {
        let rawEndpoint = localHTTPEndpointField.stringValue
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: rawEndpoint),
              AIPreferences.setLocalHTTPEndpoint(url) else {
            localHTTPStatusLabel.stringValue = loc.s("prefs.ai.localHTTP.invalidEndpoint")
            localHTTPStatusLabel.textColor = DevTypeTheme.statusOrange
            return
        }
        AIPreferences.localHTTPModel = localHTTPModelField.stringValue
        localHTTPStatusLabel.stringValue = loc.s("prefs.ai.localHTTP.saved")
        localHTTPStatusLabel.textColor = DevTypeTheme.statusGreen
        refreshAvailabilityUI()
    }
}
