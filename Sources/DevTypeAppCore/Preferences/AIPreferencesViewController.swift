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
    private let aiRemoveMarkdownSwitch = NSSwitch()
    private let aiTagSuggestionsSwitch = NSSwitch()
    private let aiSemanticRoutingSwitch = NSSwitch()
    private let lappiAskSwitch = NSSwitch()
    private let lappiRecordSwitch = NSSwitch()
    private let aiAvailabilityLabel = DevTypeTheme.makeLabel(
        "",
        font: DevTypeTheme.font(11),
        color: DevTypeTheme.textSecondary,
        wrapping: true
    )
    private var aiPaletteRecorder: ShortcutRecorderView?
    private var aiOutputModePopups: [AITransformKind: NSPopUpButton] = [:]
    private let outputModesSummaryLabel = DevTypeTheme.makeLabel(
        "",
        font: DevTypeTheme.font(12, .medium),
        color: DevTypeTheme.textPrimary,
        wrapping: true
    )
    private var outputModesDisclosureButton: CapsuleButton?
    private let outputModesListContainer = PreferenceRowView()
    private(set) var isOutputModesExpanded = false
    private let aiAllowlistTable = NSTableView()
    private let aiAllowlistEmptyLabel = DevTypeTheme.makeLabel(
        "",
        font: DevTypeTheme.font(11.5),
        color: DevTypeTheme.textTertiary
    )
    let aiAllowlistField = NSTextField()
    private var aiAllowlist: [String] = []

    init(
        featureAvailable: Bool = AITextTransformSupport.isRunningOnCompatibleOS,
        showExperimentalLappi: Bool = AIPreferencesViewController.shouldShowExperimentalLappi()
    ) {
        self.featureAvailable = featureAvailable
        self.showExperimentalLappi = showExperimentalLappi
        super.init()
    }

    override func build(into stack: NSStackView) {
        if !featureAvailable {
            let unsupportedCard = makeCard(title: loc.s("prefs.tab.ai"), symbol: "sparkles")
            let disclaimerPill = PillBadgeView(text: "Apple Intelligence", tint: DevTypeTheme.statusOrange, showsDot: true)
            disclaimerPill.translatesAutoresizingMaskIntoConstraints = false

            let note = DevTypeTheme.makeLabel(
                loc.s("ai.availability.requirement"),
                font: DevTypeTheme.font(11.5),
                color: DevTypeTheme.textSecondary,
                wrapping: true
            )
            note.translatesAutoresizingMaskIntoConstraints = false
            stackInCard(unsupportedCard, views: [disclaimerPill, note])
            stack.addArrangedSubview(unsupportedCard)
            pinWidth(of: [unsupportedCard], to: stack)
            return
        }

        // Enable + availability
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
            font: DevTypeTheme.font(10.5),
            color: DevTypeTheme.textTertiary,
            wrapping: true
        )
        privacyNote.translatesAutoresizingMaskIntoConstraints = false
        aiAvailabilityLabel.translatesAutoresizingMaskIntoConstraints = false
        stackInCard(enableCard, views: [disclaimerPill, enableRow, privacyNote, aiAvailabilityLabel])

        // Palette hotkey
        let hotkeyCard = makeCard(title: loc.s("prefs.ai.hotkey"), symbol: "keyboard")
        let hotkeyHint = DevTypeTheme.makeLabel(
            loc.s("prefs.ai.hotkey.hint"),
            font: DevTypeTheme.font(10.5),
            color: DevTypeTheme.textTertiary,
            wrapping: true
        )
        hotkeyHint.translatesAutoresizingMaskIntoConstraints = false
        let recorder = ShortcutRecorderView(shortcut: HotkeyPreferences.aiPaletteShortcut)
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
            font: DevTypeTheme.font(10.5),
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
            font: DevTypeTheme.font(10.5),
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
            font: DevTypeTheme.font(10.5),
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
                font: DevTypeTheme.font(10.5),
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
                font: DevTypeTheme.font(10.5),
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
            font: DevTypeTheme.font(10.5),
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
                font: DevTypeTheme.font(11, .semibold),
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
            font: DevTypeTheme.font(10.5),
            color: DevTypeTheme.textTertiary,
            wrapping: true
        )
        allowHint.translatesAutoresizingMaskIntoConstraints = false

        let allowlistArea = makeTableArea(
            table: aiAllowlistTable,
            accessibilityLabel: loc.s("prefs.ai.allowlist"),
            columnIdentifier: "aiAllow",
            emptyLabel: aiAllowlistEmptyLabel,
            allowsMultipleSelection: true
        )

        aiAllowlistField.translatesAutoresizingMaskIntoConstraints = false
        aiAllowlistField.placeholderString = loc.s("prefs.ai.allowlist.bundleID")
        aiAllowlistField.font = DevTypeTheme.font(12)
        aiAllowlistField.setAccessibilityLabel(loc.s("prefs.ai.allowlist.bundleID"))
        aiAllowlistField.widthAnchor.constraint(greaterThanOrEqualToConstant: 200).isActive = true

        let addFrontmostButton = CapsuleButton(
            title: loc.s("prefs.ai.allowlist.addFrontmost"),
            symbol: "plus.app",
            style: .secondary,
            target: self,
            action: #selector(aiAllowlistAddFrontmost)
        )
        let addAllowlistButton = CapsuleButton(
            title: loc.s("common.add"),
            symbol: "plus",
            style: .primary,
            target: self,
            action: #selector(aiAllowlistAddTyped)
        )
        let removeAllowlistButton = CapsuleButton(
            title: loc.s("common.remove"),
            symbol: "trash",
            style: .destructive,
            target: self,
            action: #selector(aiAllowlistRemove)
        )
        bindRemovalButton(removeAllowlistButton, to: aiAllowlistTable)
        let allowButtons = NSStackView(views: [
            addFrontmostButton,
            addAllowlistButton,
            removeAllowlistButton
        ])
        allowButtons.orientation = .horizontal
        allowButtons.spacing = 8
        allowButtons.translatesAutoresizingMaskIntoConstraints = false

        let editorRow = NSStackView(views: [aiAllowlistField])
        editorRow.orientation = .horizontal
        editorRow.translatesAutoresizingMaskIntoConstraints = false

        stackInCard(allowCard, views: [allowHint, allowlistArea, editorRow, allowButtons])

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
        aiPaletteRecorder?.setShortcut(HotkeyPreferences.aiPaletteShortcut)
        for (kind, popup) in aiOutputModePopups {
            let mode = AIPreferences.outputMode(for: kind)
            let index = mode == .direct ? 0 : 1
            popup.selectItem(at: index)
        }
        refreshOutputModesSummary()
        aiAllowlist = AIPreferences.typedPathAllowlist
        aiAllowlistTable.reloadData()
        aiAllowlistEmptyLabel.stringValue = aiAllowlist.isEmpty
            ? loc.s("prefs.ai.allowlist.empty")
            : ""
        aiAllowlistEmptyLabel.isHidden = !aiAllowlist.isEmpty
        refreshRemovalButton(for: aiAllowlistTable)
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

    @objc private func aiAllowlistAddFrontmost() {
        guard let bundleID = AXContextChecker.shared.frontmostApplicationBundleIdentifier(),
              !bundleID.isEmpty else {
            DevTypeAlert.warn(
                title: loc.s("alert.muteFrontmost.failed.title"),
                message: loc.s("alert.muteFrontmost.failed.message"),
                window: view.window
            )
            return
        }
        AIPreferences.addTypedPathApp(bundleID)
        reload()
    }

    @objc private func aiAllowlistAddTyped() {
        let bundleID = aiAllowlistField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !bundleID.isEmpty else { return }
        AIPreferences.addTypedPathApp(bundleID)
        aiAllowlistField.stringValue = ""
        reload()
    }

    @objc private func aiAllowlistRemove() {
        let selected = aiAllowlistTable.selectedRowIndexes
        guard !selected.isEmpty else { return }
        let ids = selected.compactMap { aiAllowlist.indices.contains($0) ? aiAllowlist[$0] : nil }
        AIPreferences.removeTypedPathApps(ids)
        reload()
    }

    // MARK: Allowlist

    override func numberOfRows(in tableView: NSTableView) -> Int {
        tableView === aiAllowlistTable ? aiAllowlist.count : 0
    }

    override func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard tableView === aiAllowlistTable, aiAllowlist.indices.contains(row) else { return nil }
        return makeRowLabel(in: tableView, column: tableColumn, text: aiAllowlist[row])
    }
}
