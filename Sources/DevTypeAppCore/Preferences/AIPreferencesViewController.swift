import AppKit
import Carbon
import ExpanderEngine

// MARK: - AI

/// Sub-tabs inside Preferences -> AI.
enum AIPreferencesSegment: Int, CaseIterable {
    case general = 0
    case outputModes = 1
    case appAccess = 2

    var localizationKey: String {
        switch self {
        case .general: return "prefs.ai.segment.general"
        case .outputModes: return "prefs.ai.segment.outputModes"
        case .appAccess: return "prefs.ai.segment.appAccess"
        }
    }
}

/// Apple Intelligence transforms: enablement, the palette shortcut, smart features,
/// typed-repetition consent, per-action output modes, and the typed-path allowlist.
final class AIPreferencesViewController: PreferencesPaneViewController {

    private let isFeatureAvailable: Bool
    weak var hotkeyManager: HotkeyManager?

    private(set) var selectedSegment: AIPreferencesSegment = .general
    let segmentControl = NSSegmentedControl()
    private let segmentContentHost = NSView()
    private var segmentContainers: [AIPreferencesSegment: NSStackView] = [:]
    private var activeSegmentContainer: NSStackView?

    private let aiEnabledSwitch = NSSwitch()
    private let aiRemoveMarkdownSwitch = NSSwitch()
    private let aiTagSuggestionsSwitch = NSSwitch()
    private let aiSemanticRoutingSwitch = NSSwitch()
    private let repetitionSwitch = NSSwitch()
    private(set) var forgetRepetitionButton: CapsuleButton?
    private let aiAvailabilityLabel = DevTypeTheme.makeLabel(
        "",
        font: DevTypeTheme.font(11),
        color: DevTypeTheme.textSecondary,
        wrapping: true
    )
    private var aiPaletteRecorder: ShortcutRecorderView?

    private let overrideSummaryLabel = DevTypeTheme.makeLabel(
        "",
        font: DevTypeTheme.font(11.5, .medium),
        color: DevTypeTheme.textSecondary,
        wrapping: true
    )
    private let overrideListStack = NSStackView()
    private var aiOverridePopups: [AITransformKind: NSPopUpButton] = [:]
    private var restoreModesButton: CapsuleButton?
    private(set) var activeOutputModesSheet: AIOutputModesSheetController?

    private let aiAllowlistTable = NSTableView()
    private let aiAllowlistEmptyLabel = DevTypeTheme.makeLabel(
        "",
        font: DevTypeTheme.font(11.5),
        color: DevTypeTheme.textTertiary
    )
    let aiAllowlistField = NSTextField()
    private var aiAllowlist: [String] = []

    init(isFeatureAvailable: Bool = AITextTransformSupport.isRunningOnCompatibleOS) {
        self.isFeatureAvailable = isFeatureAvailable
        super.init()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func build(into stack: NSStackView) {
        if !isFeatureAvailable {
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

        // Top three-segment header
        segmentControl.translatesAutoresizingMaskIntoConstraints = false
        segmentControl.segmentCount = AIPreferencesSegment.allCases.count
        for segment in AIPreferencesSegment.allCases {
            segmentControl.setLabel(loc.s(segment.localizationKey), forSegment: segment.rawValue)
        }
        segmentControl.segmentStyle = .rounded
        segmentControl.trackingMode = .selectOne
        segmentControl.selectedSegment = selectedSegment.rawValue
        segmentControl.target = self
        segmentControl.action = #selector(segmentChanged)
        segmentControl.setAccessibilityLabel(loc.s("prefs.ai.segments.label"))

        segmentContentHost.translatesAutoresizingMaskIntoConstraints = false

        segmentContainers[.general] = buildGeneralSegment()
        segmentContainers[.outputModes] = buildOutputModesSegment()
        segmentContainers[.appAccess] = buildAppAccessSegment()

        stack.addArrangedSubview(segmentControl)
        stack.addArrangedSubview(segmentContentHost)
        pinWidth(of: [segmentContentHost], to: stack)

        installActiveSegmentContainer()
    }

    // MARK: Segment builders

    private func makeSegmentContainer(cards: [NSView]) -> NSStackView {
        let container = NSStackView(views: cards)
        container.orientation = .vertical
        container.alignment = .leading
        container.spacing = 14
        container.translatesAutoresizingMaskIntoConstraints = false
        pinWidth(of: cards, to: container)
        return container
    }

    private func buildGeneralSegment() -> NSStackView {
        // On-Device AI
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

        // AI Palette Hotkey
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

        // Smart Features
        let smartCard = makeCard(title: loc.s("prefs.ai.smartFeatures"), symbol: "wand.and.stars")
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
        stackInCard(smartCard, views: [
            markdownRow, markdownHint,
            routingRow, routingHint,
            tagRow, tagHint
        ])

        // Typed Repetition
        let repetitionCard = makeCard(title: loc.s("prefs.ai.typedRepetition"), symbol: "repeat")
        let repetitionRow = makeToggleRow(
            title: loc.s("prefs.repetition"),
            toggle: repetitionSwitch,
            action: #selector(repetitionChanged)
        )
        let repetitionHint = DevTypeTheme.makeLabel(
            loc.s("prefs.repetition.hint"),
            font: DevTypeTheme.font(10.5),
            color: DevTypeTheme.textTertiary,
            wrapping: true
        )
        repetitionHint.translatesAutoresizingMaskIntoConstraints = false
        let forgetButton = CapsuleButton(
            title: loc.s("prefs.repetition.forget"),
            symbol: "trash",
            style: .destructive,
            target: self,
            action: #selector(repetitionForget)
        )
        forgetRepetitionButton = forgetButton
        let forgetRow = NSStackView(views: [forgetButton])
        forgetRow.orientation = .horizontal
        forgetRow.alignment = .centerY
        forgetRow.translatesAutoresizingMaskIntoConstraints = false
        stackInCard(repetitionCard, views: [repetitionRow, repetitionHint, forgetRow])

        return makeSegmentContainer(cards: [enableCard, hotkeyCard, smartCard, repetitionCard])
    }

    private func buildOutputModesSegment() -> NSStackView {
        let modesCard = makeCard(title: loc.s("prefs.ai.outputModes"), symbol: "arrow.left.arrow.right")
        let modesHint = DevTypeTheme.makeLabel(
            loc.s("prefs.ai.outputModes.hint"),
            font: DevTypeTheme.font(10.5),
            color: DevTypeTheme.textTertiary,
            wrapping: true
        )
        modesHint.translatesAutoresizingMaskIntoConstraints = false
        overrideSummaryLabel.translatesAutoresizingMaskIntoConstraints = false

        overrideListStack.orientation = .vertical
        overrideListStack.alignment = .leading
        overrideListStack.spacing = 6
        overrideListStack.translatesAutoresizingMaskIntoConstraints = false

        let overrideListContainer = PreferenceRowView()
        overrideListContainer.translatesAutoresizingMaskIntoConstraints = false
        overrideListContainer.addSubview(overrideListStack)
        NSLayoutConstraint.activate([
            overrideListStack.topAnchor.constraint(equalTo: overrideListContainer.topAnchor),
            overrideListStack.leadingAnchor.constraint(equalTo: overrideListContainer.leadingAnchor),
            overrideListStack.trailingAnchor.constraint(equalTo: overrideListContainer.trailingAnchor),
            overrideListStack.bottomAnchor.constraint(equalTo: overrideListContainer.bottomAnchor)
        ])

        let customizeAllButton = CapsuleButton(
            title: loc.s("prefs.ai.output.customizeAll"),
            style: .primary,
            target: self,
            action: #selector(customizeOutputModesClicked)
        )
        let resetModesButton = CapsuleButton(
            title: loc.s("prefs.ai.output.restoreDefaults"),
            style: .secondary,
            target: self,
            action: #selector(aiOutputModeRestoreDefaultsClicked)
        )
        restoreModesButton = resetModesButton

        let actionsRow = NSStackView(views: [customizeAllButton, resetModesButton])
        actionsRow.orientation = .horizontal
        actionsRow.alignment = .centerY
        actionsRow.spacing = 8
        actionsRow.translatesAutoresizingMaskIntoConstraints = false

        stackInCard(modesCard, views: [
            modesHint,
            overrideSummaryLabel,
            overrideListContainer,
            actionsRow
        ])
        return makeSegmentContainer(cards: [modesCard])
    }

    private func buildAppAccessSegment() -> NSStackView {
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
        return makeSegmentContainer(cards: [allowCard])
    }

    // MARK: Segment switching

    func selectSegment(_ segment: AIPreferencesSegment) {
        selectedSegment = segment
        segmentControl.selectedSegment = segment.rawValue
        installActiveSegmentContainer()
        if isViewLoaded {
            reload()
        }
    }

    func segmentContainer(for segment: AIPreferencesSegment) -> NSView? {
        segmentContainers[segment]
    }

    private func installActiveSegmentContainer() {
        guard let targetContainer = segmentContainers[selectedSegment] else { return }
        if activeSegmentContainer === targetContainer { return }
        activeSegmentContainer?.removeFromSuperview()
        segmentContentHost.addSubview(targetContainer)
        NSLayoutConstraint.activate([
            targetContainer.topAnchor.constraint(equalTo: segmentContentHost.topAnchor),
            targetContainer.leadingAnchor.constraint(equalTo: segmentContentHost.leadingAnchor),
            targetContainer.trailingAnchor.constraint(equalTo: segmentContentHost.trailingAnchor),
            targetContainer.bottomAnchor.constraint(equalTo: segmentContentHost.bottomAnchor)
        ])
        activeSegmentContainer = targetContainer
    }

    @objc private func segmentChanged() {
        guard let segment = AIPreferencesSegment(rawValue: segmentControl.selectedSegment) else { return }
        selectSegment(segment)
    }

    // MARK: Reload

    override func reload() {
        guard isViewLoaded, isFeatureAvailable else { return }
        aiEnabledSwitch.state = AIPreferences.isEnabled ? .on : .off
        aiRemoveMarkdownSwitch.state = AIPreferences.removesMarkdown ? .on : .off
        aiTagSuggestionsSwitch.state = SnippetTagSuggester.isEnabled ? .on : .off
        aiSemanticRoutingSwitch.state = AIPreferences.isSemanticRoutingEnabled ? .on : .off
        repetitionSwitch.state = TypedRepetitionPreferences.isActive ? .on : .off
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
        reloadOutputModesSummary()
        aiAllowlist = AIPreferences.typedPathAllowlist
        aiAllowlistTable.reloadData()
        aiAllowlistEmptyLabel.stringValue = aiAllowlist.isEmpty
            ? loc.s("prefs.ai.allowlist.empty")
            : ""
        aiAllowlistEmptyLabel.isHidden = !aiAllowlist.isEmpty
        refreshRemovalButton(for: aiAllowlistTable)
    }

    func reloadOutputModesSummary() {
        let total = AITransformKind.builtInPalette.count
        let overrides = AIOutputModesSummary.overriddenKinds()

        if overrides.isEmpty {
            overrideSummaryLabel.stringValue = loc.s("prefs.ai.output.allDefault", total)
        } else {
            overrideSummaryLabel.stringValue = loc.s("prefs.ai.output.customizedSummary", overrides.count, total)
        }
        restoreModesButton?.isEnabled = !overrides.isEmpty

        for subview in overrideListStack.arrangedSubviews {
            overrideListStack.removeArrangedSubview(subview)
            subview.removeFromSuperview()
        }
        aiOverridePopups.removeAll()

        for kind in overrides {
            let popup = NSPopUpButton(frame: .zero, pullsDown: false)
            popup.translatesAutoresizingMaskIntoConstraints = false
            popup.removeAllItems()
            popup.addItem(withTitle: loc.s("prefs.ai.output.direct"))
            popup.lastItem?.representedObject = AIOutputMode.direct.rawValue
            popup.addItem(withTitle: loc.s("prefs.ai.output.preview"))
            popup.lastItem?.representedObject = AIOutputMode.preview.rawValue
            popup.selectItem(at: AIPreferences.outputMode(for: kind) == .direct ? 0 : 1)
            popup.target = self
            popup.action = #selector(aiOutputModeChanged(_:))
            popup.setAccessibilityLabel(loc.s(kind.localizationKey))
            popup.widthAnchor.constraint(greaterThanOrEqualToConstant: 110).isActive = true
            aiOverridePopups[kind] = popup

            let row = makeLabeledControlRow(
                title: loc.s(kind.localizationKey),
                control: popup
            )
            overrideListStack.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: overrideListStack.widthAnchor).isActive = true
        }
    }

    var overrideSummaryText: String {
        overrideSummaryLabel.stringValue
    }

    override var refreshesOnSelect: Bool { true }

    // MARK: Sheet presentation & teardown

    func dismissOutputModesSheet() {
        activeOutputModesSheet?.dismissSheet()
        activeOutputModesSheet = nil
    }

    @objc func customizeOutputModesClicked() {
        guard activeOutputModesSheet == nil else { return }
        activeOutputModesSheet = AIOutputModesSheetController.present(
            from: view.window,
            loc: loc,
            onChange: { [weak self] in
                self?.reloadOutputModesSummary()
            },
            onDismiss: { [weak self] in
                self?.activeOutputModesSheet = nil
                self?.reload()
            }
        )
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

    /// Turning this on is a consent decision, not a preference toggle, so the switch does not
    /// take effect until the prompt is confirmed — and springs back if it is not. Turning it
    /// off revokes consent and forgets everything rather than merely pausing.
    @objc private func repetitionChanged() {
        guard repetitionSwitch.state == .on else {
            TypedRepetitionPreferences.revokeConsent()
            return
        }
        if TypedRepetitionPreferences.hasCurrentConsent {
            TypedRepetitionPreferences.isEnabled = true
            return
        }
        repetitionSwitch.state = .off
        DevTypeAlert.confirm(
            title: loc.s("prefs.repetition.consent.title"),
            message: loc.s("prefs.repetition.consent.body"),
            confirmTitle: loc.s("prefs.repetition.consent.confirm"),
            cancelTitle: loc.s("common.cancel"),
            style: .informational,
            window: view.window
        ) { [weak self] in
            TypedRepetitionPreferences.grantedConsentVersion =
                TypedRepetitionPreferences.currentConsentVersion
            TypedRepetitionPreferences.isEnabled = true
            self?.repetitionSwitch.state = .on
        }
    }

    @objc private func repetitionForget() {
        TypedRepetitionDetector.shared.forgetAll()
        DevTypeAlert.info(
            title: loc.s("prefs.repetition.forget"),
            message: loc.s("prefs.repetition.forget.done"),
            window: view.window
        )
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
        guard let kind = aiOverridePopups.first(where: { $0.value === sender })?.key else { return }
        AIPreferences.setOutputMode(mode, for: kind)
        reloadOutputModesSummary()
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
