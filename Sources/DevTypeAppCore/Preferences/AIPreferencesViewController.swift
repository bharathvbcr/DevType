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

    weak var hotkeyManager: HotkeyManager?
    private let aiEnabledSwitch = NSSwitch()
    private let aiTypedTriggersSwitch = NSSwitch()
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

    init(
        featureAvailable: Bool = AITextTransformSupport.isRunningOnCompatibleOS,
        showExperimentalLappi: Bool = AIPreferencesViewController.shouldShowExperimentalLappi()
    ) {
        self.featureAvailable = featureAvailable
        self.showExperimentalLappi = showExperimentalLappi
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

        // Enable + passive selection caching + availability
        let enableCard = makeCard(title: loc.s("prefs.ai.enable.card"), symbol: "sparkles")
        let disclaimerPill = PillBadgeView(text: "Apple Intelligence", tint: DevTypeTheme.accent, showsDot: true)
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
                privacyNote,
                typedTriggersDivider,
                typedTriggersRow,
                typedTriggersHint,
                aiAvailabilityLabel
            ]
        )
        if let cardStack = typedTriggersDivider.superview {
            typedTriggersDivider.widthAnchor.constraint(equalTo: cardStack.widthAnchor).isActive = true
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
        // One read per reload: each `availability` call constructs a SystemLanguageModel.
        let availability = AITextTransformSupport.availability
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
        for (kind, popup) in aiOutputModePopups {
            let mode = AIPreferences.outputMode(for: kind)
            let index = mode == .direct ? 0 : 1
            popup.selectItem(at: index)
        }
        refreshOutputModesSummary()
        allowlistEditor.setItems(AIPreferences.typedPathAllowlist)
        allowlistEditor.refreshQuickAction()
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
}
