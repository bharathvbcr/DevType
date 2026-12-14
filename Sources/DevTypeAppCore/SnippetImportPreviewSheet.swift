import AppKit
import ExpanderEngine
import UniformTypeIdentifiers

extension SnippetStore.ImportPreview.Status {
    var localizationKey: String {
        switch self {
        case .isNew: return "import.preview.status.new"
        case .isUpdate: return "import.preview.status.update"
        case .isConflict: return "import.preview.status.conflict"
        case .isSkipped: return "import.preview.status.skipped"
        }
    }
}

/// §15: Snippet Import Preview Sheet (Migration Workbench).
///
/// Previews incoming snippets and per-item diagnostics before committing them to the library,
/// surfacing counts of new/updated/conflicting items, tabbed Importable vs Warnings & Skipped
/// views with filter chips, mode selection, and sanitized plain-text report export.
final class SnippetImportPreviewSheet: NSViewController, NSTableViewDataSource, NSTableViewDelegate, ThemeReactive {
    typealias SnippetImportMode = SnippetStore.ImportMode

    enum ActiveTab: Int {
        case importable = 0
        case diagnostics = 1
    }

    enum DiagnosticFilter: Int {
        case all = 0
        case skipped = 1
        case downgraded = 2
        case translated = 3
        case needsReview = 4
    }

    private static let presenter = ModalSheetPresenter(context: "SnippetImportPreview")

    static var isOpen: Bool { presenter.isOpen }

    static let selectableModes: [SnippetImportMode] = [.merge, .skipConflicts, .intoNewGroup]

    public static func present(
        from window: NSWindow?,
        previewSet: SnippetStore.ImportPreviewSet,
        onConfirm: @escaping (SnippetImportMode) -> Void,
        onCancel: (() -> Void)? = nil
    ) {
        if presenter.isOpen { return }

        let vc = SnippetImportPreviewSheet(
            previewSet: previewSet,
            onConfirm: onConfirm,
            onCancel: onCancel,
            onDismiss: { afterDismiss in
                presenter.dismiss(afterDismiss: afterDismiss)
            }
        )
        let sheetWindow = ModalSheetWindow(contentViewController: vc)
        sheetWindow.keyboardPolicy = .form
        let title = LocalizationManager.shared.s("import.preview.title")
        sheetWindow.title = title
        sheetWindow.styleMask = [.titled, .closable, .resizable]
        sheetWindow.setContentSize(NSSize(width: 700, height: 540))
        sheetWindow.minSize = NSSize(width: 560, height: 420)
        DevTypeTheme.styleWindow(sheetWindow, title: title)
        sheetWindow.submitHandler = { [weak vc] in
            vc?.confirmFromKeyboard()
        }
        sheetWindow.cancelHandler = { [weak vc] in
            vc?.cancelFromKeyboard()
        }
        vc.rebuildKeyViewLoop(in: sheetWindow)

        presenter.present(
            window: sheetWindow,
            controller: vc,
            from: window,
            onExternalClose: { [weak vc] in
                vc?.finishCancelledIfNeeded()
            },
            initialFocus: {
                vc.focusInitialControl()
            }
        )
    }

    static func dismiss() {
        presenter.dismiss()
    }

    static func modeTitle(for mode: SnippetImportMode, loc: LocalizationManager = .shared) -> String {
        switch mode {
        case .merge: return loc.s("import.preview.mode.merge")
        case .skipConflicts: return loc.s("import.preview.mode.skip")
        case .intoNewGroup: return loc.s("import.preview.mode.duplicate")
        case .replaceGroup: return loc.s("import.preview.mode.merge")
        }
    }

    static func modeSummary(for preview: SnippetStore.ImportPreview, loc: LocalizationManager = .shared) -> String {
        let separator = loc.s("import.preview.summary.separator")
        switch preview.mode {
        case .merge, .replaceGroup:
            var parts: [String] = []
            if preview.newCount > 0 || (preview.updateCount == 0 && preview.conflictCount == 0) {
                parts.append(loc.s("import.preview.stat.new", preview.newCount))
            }
            if preview.updateCount > 0 {
                parts.append(loc.s("import.preview.stat.updated", preview.updateCount))
            }
            if preview.conflictCount > 0 {
                parts.append(loc.p("import.preview.stat.conflict", count: preview.conflictCount, preview.conflictCount))
            }
            return parts.joined(separator: separator)

        case .skipConflicts:
            let newPart = loc.s("import.preview.stat.new", preview.newCount)
            let skippedPart = loc.s("import.preview.stat.skipped", preview.skippedCount)
            return [newPart, skippedPart].joined(separator: separator)

        case .intoNewGroup:
            let newPart = loc.s("import.preview.stat.new", preview.newCount)
            let groupCount = preview.createdGroupNames.count
            let groupsPart = loc.p("import.preview.stat.newGroups", count: groupCount, groupCount)
            return [newPart, groupsPart].joined(separator: separator)
        }
    }

    static func importableCount(for preview: SnippetStore.ImportPreview) -> Int {
        switch preview.mode {
        case .merge, .replaceGroup:
            return preview.items.count
        case .skipConflicts, .intoNewGroup:
            return preview.newCount
        }
    }

    static func confirmButtonTitle(for preview: SnippetStore.ImportPreview, loc: LocalizationManager = .shared) -> String {
        let count = importableCount(for: preview)
        switch preview.mode {
        case .merge, .replaceGroup:
            return loc.p("import.preview.confirm.merge", count: count, count)
        case .skipConflicts:
            return loc.p("import.preview.confirm.skip", count: count, count)
        case .intoNewGroup:
            return loc.p("import.preview.confirm.duplicate", count: count, count)
        }
    }

    private let previewSet: SnippetStore.ImportPreviewSet
    private let onConfirm: (SnippetImportMode) -> Void
    private let onCancel: (() -> Void)?
    private let onDismiss: (((() -> Void)?) -> Void)?
    private let loc = LocalizationManager.shared

    private let modeStrip = NSStackView()
    private var modeCards: [ImportModeCardView] = []
    private var confirmButton: CapsuleButton?
    private let tabControl = NSSegmentedControl()
    private let filterStack = NSStackView()
    private var filterButtons: [(filter: DiagnosticFilter, button: ThemedButton)] = []
    private let tableView = NSTableView()
    private var exportButton: CapsuleButton?
    private var cancelButton: CapsuleButton?
    private let keyViewLoopCoordinator = KeyViewLoopCoordinator()
    private let emptyDiagnosticsLabel = NSTextField(labelWithString: "")
    private let topDivider = DevTypeTheme.makeHairline()
    private let bottomDivider = DevTypeTheme.makeHairline()
    private let footerBar = ThemedSurfaceView(background: { DevTypeTheme.cardBackground })
    private let toolbarBar = ThemedSurfaceView(background: { DevTypeTheme.cardBackground })

    private(set) var selectedMode: SnippetImportMode = .merge
    private(set) var activeTab: ActiveTab = .importable
    private(set) var activeFilter: DiagnosticFilter = .all
    private var didConfirm = false
    private var didCancel = false

    var activePreview: SnippetStore.ImportPreview {
        previewSet.preview(for: selectedMode)
    }

    var canConfirmActiveMode: Bool {
        Self.importableCount(for: activePreview) > 0
    }

    private var preview: SnippetStore.ImportPreview {
        activePreview
    }

    init(
        previewSet: SnippetStore.ImportPreviewSet,
        onConfirm: @escaping (SnippetImportMode) -> Void,
        onCancel: (() -> Void)?,
        onDismiss: (((() -> Void)?) -> Void)? = nil
    ) {
        self.previewSet = previewSet
        self.onConfirm = onConfirm
        self.onCancel = onCancel
        self.onDismiss = onDismiss
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewWillDisappear() {
        super.viewWillDisappear()
        finishCancelledIfNeeded()
    }

    var filteredDiagnostics: [SnippetImporter.ImportDiagnostic] {
        switch activeFilter {
        case .all:
            return preview.diagnostics
        case .skipped:
            return preview.diagnostics.filter { $0.severity == .skipped }
        case .downgraded:
            return preview.diagnostics.filter { $0.severity == .downgraded }
        case .translated:
            return preview.diagnostics.filter { $0.severity == .translated }
        case .needsReview:
            return preview.diagnostics.filter { $0.severity == .needsReview }
        }
    }

    override func loadView() {
        let root = AppearanceAwareView { [weak self] in
            self?.applyAppearanceColors()
        }

        // MARK: Top Header
        let header = DevTypeTheme.makeLabel(
            loc.s("import.preview.title"),
            style: .title, weight: .bold,
            color: DevTypeTheme.textPrimary
        )
        header.translatesAutoresizingMaskIntoConstraints = false

        let sourceBadge = PillBadgeView(
            text: loc.s("import.preview.detected", preview.plan.kind.rawValue),
            tint: DevTypeTheme.textSecondary,
            style: .caption2, weight: .medium
        )
        sourceBadge.translatesAutoresizingMaskIntoConstraints = false

        let countLabel = DevTypeTheme.makeLabel(
            loc.s(
                "import.preview.count.withSource",
                preview.plan.snippetCount,
                preview.plan.groupCount,
                preview.plan.kind.rawValue
            ),
            style: .callout,
            color: DevTypeTheme.textSecondary
        )
        countLabel.translatesAutoresizingMaskIntoConstraints = false

        // MARK: Three-Column Selectable Mode Comparison Strip
        modeStrip.orientation = .horizontal
        modeStrip.distribution = .fillEqually
        modeStrip.alignment = .top
        modeStrip.spacing = 10
        modeStrip.translatesAutoresizingMaskIntoConstraints = false
        modeStrip.setAccessibilityRole(NSAccessibility.Role.radioGroup)
        modeStrip.setAccessibilityLabel(loc.s("import.preview.mode"))
        buildModeCards()

        // MARK: Tab Switcher + Diagnostic Filter Chips Toolbar
        toolbarBar.translatesAutoresizingMaskIntoConstraints = false

        tabControl.segmentCount = 2
        tabControl.segmentStyle = .rounded
        tabControl.trackingMode = .selectOne
        tabControl.setLabel(
            loc.s("import.preview.tab.importable", preview.items.count),
            forSegment: ActiveTab.importable.rawValue
        )
        tabControl.setLabel(
            loc.s("import.preview.tab.diagnostics", preview.diagnostics.count),
            forSegment: ActiveTab.diagnostics.rawValue
        )
        tabControl.selectedSegment = ActiveTab.importable.rawValue
        tabControl.target = self
        tabControl.action = #selector(tabChanged(_:))
        tabControl.setAccessibilityLabel(loc.s("import.preview.tab.accessibility"))
        tabControl.translatesAutoresizingMaskIntoConstraints = false

        filterStack.orientation = .horizontal
        filterStack.spacing = 6
        filterStack.alignment = .centerY
        filterStack.translatesAutoresizingMaskIntoConstraints = false
        buildFilterChips()

        toolbarBar.addSubview(tabControl)
        toolbarBar.addSubview(filterStack)

        // MARK: Main Scrollable List
        let scroll = NSScrollView()
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        scroll.drawsBackground = false

        tableView.headerView = nil
        tableView.dtBindRowHeight(base: 52)
        tableView.intercellSpacing = NSSize(width: 0, height: 6)
        tableView.backgroundColor = .clear
        tableView.selectionHighlightStyle = .none
        tableView.dataSource = self
        tableView.delegate = self
        tableView.addTableColumn(NSTableColumn(identifier: NSUserInterfaceItemIdentifier("importItemCol")))
        tableView.setAccessibilityLabel(loc.s("import.preview.title"))
        scroll.documentView = tableView

        emptyDiagnosticsLabel.stringValue = loc.s("import.preview.diagnostics.empty")
        emptyDiagnosticsLabel.dtBindFont(style: .body, weight: .medium)
        emptyDiagnosticsLabel.textColor = DevTypeTheme.textTertiary
        emptyDiagnosticsLabel.alignment = .center
        emptyDiagnosticsLabel.isHidden = true
        emptyDiagnosticsLabel.translatesAutoresizingMaskIntoConstraints = false

        // MARK: Footer Bar
        footerBar.translatesAutoresizingMaskIntoConstraints = false

        let exportBtn = CapsuleButton(
            title: loc.s("import.preview.exportReport"),
            style: .secondary,
            target: self,
            action: #selector(exportReportTapped)
        )
        exportBtn.setAccessibilityLabel(loc.s("import.preview.exportReport"))
        exportButton = exportBtn

        let cancelBtn = CapsuleButton(
            title: loc.s("common.cancel"),
            style: .secondary,
            target: self,
            action: #selector(cancelTapped)
        )
        cancelBtn.keyEquivalent = "\u{1b}"
        cancelButton = cancelBtn

        let confirmBtn = CapsuleButton(
            title: Self.confirmButtonTitle(for: activePreview, loc: loc),
            style: .primary,
            target: self,
            action: #selector(confirmTapped)
        )
        confirmBtn.keyEquivalent = "\r"
        confirmButton = confirmBtn

        let actionButtonsRow = NSStackView(views: [cancelBtn, confirmBtn])
        actionButtonsRow.orientation = .horizontal
        actionButtonsRow.spacing = 8
        actionButtonsRow.translatesAutoresizingMaskIntoConstraints = false

        footerBar.addSubview(exportBtn)
        footerBar.addSubview(actionButtonsRow)

        root.addSubview(header)
        root.addSubview(sourceBadge)
        root.addSubview(countLabel)
        root.addSubview(modeStrip)
        root.addSubview(topDivider)
        root.addSubview(toolbarBar)
        root.addSubview(bottomDivider)
        root.addSubview(scroll)
        root.addSubview(emptyDiagnosticsLabel)
        root.addSubview(footerBar)

        var constraints: [NSLayoutConstraint] = [
            header.topAnchor.constraint(equalTo: root.topAnchor, constant: 18),
            header.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),

            sourceBadge.leadingAnchor.constraint(greaterThanOrEqualTo: header.trailingAnchor, constant: 12),
            sourceBadge.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),
            sourceBadge.centerYAnchor.constraint(equalTo: header.centerYAnchor),

            countLabel.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 4),
            countLabel.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            countLabel.trailingAnchor.constraint(lessThanOrEqualTo: root.trailingAnchor, constant: -20),

            modeStrip.topAnchor.constraint(equalTo: countLabel.bottomAnchor, constant: 12),
            modeStrip.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            modeStrip.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),

            topDivider.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            topDivider.trailingAnchor.constraint(equalTo: root.trailingAnchor),

            toolbarBar.topAnchor.constraint(equalTo: topDivider.bottomAnchor),
            toolbarBar.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            toolbarBar.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            toolbarBar.heightAnchor.constraint(greaterThanOrEqualToConstant: 44),

            tabControl.leadingAnchor.constraint(equalTo: toolbarBar.leadingAnchor, constant: 20),
            tabControl.centerYAnchor.constraint(equalTo: toolbarBar.centerYAnchor),
            tabControl.topAnchor.constraint(greaterThanOrEqualTo: toolbarBar.topAnchor, constant: 8),
            tabControl.bottomAnchor.constraint(lessThanOrEqualTo: toolbarBar.bottomAnchor, constant: -8),

            filterStack.leadingAnchor.constraint(greaterThanOrEqualTo: tabControl.trailingAnchor, constant: 12),
            filterStack.trailingAnchor.constraint(equalTo: toolbarBar.trailingAnchor, constant: -20),
            filterStack.centerYAnchor.constraint(equalTo: toolbarBar.centerYAnchor),
            filterStack.topAnchor.constraint(greaterThanOrEqualTo: toolbarBar.topAnchor, constant: 8),
            filterStack.bottomAnchor.constraint(lessThanOrEqualTo: toolbarBar.bottomAnchor, constant: -8),

            bottomDivider.topAnchor.constraint(equalTo: toolbarBar.bottomAnchor),
            bottomDivider.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            bottomDivider.trailingAnchor.constraint(equalTo: root.trailingAnchor),

            scroll.topAnchor.constraint(equalTo: bottomDivider.bottomAnchor, constant: 10),
            scroll.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16),
            scroll.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -16),
            scroll.bottomAnchor.constraint(equalTo: footerBar.topAnchor, constant: -8),

            emptyDiagnosticsLabel.centerXAnchor.constraint(equalTo: scroll.centerXAnchor),
            emptyDiagnosticsLabel.centerYAnchor.constraint(equalTo: scroll.centerYAnchor),

            footerBar.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            footerBar.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            footerBar.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            footerBar.heightAnchor.constraint(greaterThanOrEqualToConstant: 52),

            exportBtn.leadingAnchor.constraint(equalTo: footerBar.leadingAnchor, constant: 20),
            exportBtn.centerYAnchor.constraint(equalTo: footerBar.centerYAnchor),
            exportBtn.topAnchor.constraint(greaterThanOrEqualTo: footerBar.topAnchor, constant: 10),
            exportBtn.bottomAnchor.constraint(lessThanOrEqualTo: footerBar.bottomAnchor, constant: -10),

            actionButtonsRow.leadingAnchor.constraint(greaterThanOrEqualTo: exportBtn.trailingAnchor, constant: 12),
            actionButtonsRow.trailingAnchor.constraint(equalTo: footerBar.trailingAnchor, constant: -20),
            actionButtonsRow.centerYAnchor.constraint(equalTo: footerBar.centerYAnchor),
            actionButtonsRow.topAnchor.constraint(greaterThanOrEqualTo: footerBar.topAnchor, constant: 10),
            actionButtonsRow.bottomAnchor.constraint(lessThanOrEqualTo: footerBar.bottomAnchor, constant: -10)
        ]

        // #41's aggregate-notes banner sits between the mode comparison strip and the tab toolbar,
        // so the summary stays visible whichever tab is selected.
        if !preview.plan.notes.isEmpty {
            let banner = Self.makeWarningBanner(notes: preview.plan.notes, loc: loc)
            root.addSubview(banner)
            constraints.append(contentsOf: [
                banner.topAnchor.constraint(equalTo: modeStrip.bottomAnchor, constant: 10),
                banner.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
                banner.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),
                topDivider.topAnchor.constraint(equalTo: banner.bottomAnchor, constant: 10)
            ])
        } else {
            constraints.append(
                topDivider.topAnchor.constraint(equalTo: modeStrip.bottomAnchor, constant: 12)
            )
        }

        NSLayoutConstraint.activate(constraints)

        view = root
        syncModeSelectionUI()
        syncTabAndFilterUI()
        applyAppearanceColors()
        ThemeEngine.shared.register(self, applyImmediately: false)
    }

    func applyTheme(_ snapshot: ThemeSnapshot) {
        updateFilterChipStyles()
    }

    private func buildModeCards() {
        modeCards.removeAll()
        for subview in modeStrip.arrangedSubviews {
            modeStrip.removeArrangedSubview(subview)
            subview.removeFromSuperview()
        }

        for mode in Self.selectableModes {
            let modePreview = previewSet.preview(for: mode)
            let card = ImportModeCardView(
                mode: mode,
                title: Self.modeTitle(for: mode, loc: loc),
                summary: Self.modeSummary(for: modePreview, loc: loc)
            )
            card.isSelected = (mode == selectedMode)
            card.onSelect = { [weak self] chosen in
                self?.selectMode(chosen, focusCard: true)
            }
            card.onArrowNavigate = { [weak self] delta in
                self?.navigateMode(by: delta)
            }
            modeStrip.addArrangedSubview(card)
            card.heightAnchor.constraint(equalTo: modeStrip.heightAnchor).isActive = true
            modeCards.append(card)
        }
    }

    /// VoiceOver hears the newly selected mode and what it would do, so switching cards is
    /// audible and not only visible. Replaceable so tests can observe the announcement.
    var announceModeChange: (String) -> Void = { DevTypeAccessibility.announce($0) }

    static func modeAnnouncement(for preview: SnippetStore.ImportPreview, loc: LocalizationManager = .shared) -> String {
        [modeTitle(for: preview.mode, loc: loc), modeSummary(for: preview, loc: loc)]
            .filter { !$0.isEmpty }
            .joined(separator: loc.s("import.preview.summary.separator"))
    }

    func selectMode(_ mode: SnippetImportMode, focusCard: Bool = false) {
        guard Self.selectableModes.contains(mode) else { return }
        let changed = (mode != selectedMode)
        selectedMode = mode
        syncModeSelectionUI()
        if changed {
            announceModeChange(Self.modeAnnouncement(for: activePreview, loc: loc))
        }
        if focusCard, let card = modeCards.first(where: { $0.mode == mode }) {
            view.window?.makeFirstResponder(card)
        }
    }

    private func navigateMode(by delta: Int) {
        guard let currentIndex = Self.selectableModes.firstIndex(of: selectedMode) else { return }
        let count = Self.selectableModes.count
        let nextIndex = (currentIndex + delta + count) % count
        selectMode(Self.selectableModes[nextIndex], focusCard: true)
    }

    private func syncModeSelectionUI() {
        let current = activePreview
        let canConfirm = canConfirmActiveMode
        for card in modeCards {
            card.isSelected = (card.mode == selectedMode)
        }
        confirmButton?.title = Self.confirmButtonTitle(for: current, loc: loc)
        confirmButton?.isEnabled = canConfirm
        confirmButton?.keyEquivalent = canConfirm ? "\r" : ""
        tabControl.setLabel(
            loc.s("import.preview.tab.importable", current.items.count),
            forSegment: ActiveTab.importable.rawValue
        )
        if activeTab == .importable {
            tableView.reloadData()
        }
        rebuildKeyViewLoop()
    }

    private func buildFilterChips() {
        filterButtons.removeAll()
        for subview in filterStack.arrangedSubviews {
            filterStack.removeArrangedSubview(subview)
            subview.removeFromSuperview()
        }

        let total = preview.diagnostics.count
        let needsReview = preview.needsReviewDiagnosticCount
        let skipped = preview.skippedDiagnosticCount
        let downgraded = preview.downgradedDiagnosticCount
        let translated = preview.translatedDiagnosticCount

        var specs: [(DiagnosticFilter, String, Int)] = [
            (.all, loc.s("import.preview.filter.all"), total),
        ]
        if needsReview > 0 {
            specs.append((.needsReview, loc.s("import.preview.filter.needsReview"), needsReview))
        }
        specs.append((.skipped, loc.s("import.preview.filter.skipped"), skipped))
        if downgraded > 0 {
            specs.append((.downgraded, loc.s("import.preview.filter.downgraded"), downgraded))
        }
        if translated > 0 || (downgraded == 0 && needsReview == 0) {
            specs.append((.translated, loc.s("import.preview.filter.translated"), translated))
        }

        for (filter, label, count) in specs {
            let title = loc.s("import.preview.filter.count", label, count)
            let btn = ThemedButton(
                background: nil,
                borderWidth: 1,
                cornerRadius: 11
            )
            btn.title = title
            btn.target = self
            btn.action = #selector(filterChipTapped(_:))
            btn.tag = filter.rawValue
            btn.isBordered = false
            btn.dtBindFont(style: .caption2, weight: .semibold)
            btn.setAccessibilityRole(.radioButton)
            btn.setAccessibilityLabel(title)
            btn.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                btn.heightAnchor.constraint(greaterThanOrEqualToConstant: 24),
                btn.widthAnchor.constraint(greaterThanOrEqualToConstant: 56)
            ])
            filterStack.addArrangedSubview(btn)
            filterButtons.append((filter, btn))
        }
    }

    private func syncTabAndFilterUI() {
        let showingDiagnostics = (activeTab == .diagnostics)
        filterStack.isHidden = !showingDiagnostics
        emptyDiagnosticsLabel.isHidden = !(showingDiagnostics && filteredDiagnostics.isEmpty)
        updateFilterChipStyles()
        tableView.reloadData()
        rebuildKeyViewLoop()
    }

    private var selectedModeCard: ImportModeCardView? {
        modeCards.first(where: { $0.mode == selectedMode }) ?? modeCards.first
    }

    func focusInitialControl() {
        if let card = selectedModeCard {
            view.window?.makeFirstResponder(card)
        } else {
            view.window?.makeFirstResponder(tableView)
        }
    }

    @discardableResult
    func rebuildKeyViewLoop(in window: NSWindow? = nil) -> [NSView] {
        let toolbarSection: [NSView] = [tabControl] + filterButtons.map(\.button)
        let footerSection: [NSView] = [exportButton, cancelButton, confirmButton].compactMap { $0 }
        let targetWindow = window ?? (isViewLoaded ? view.window : nil)
        return keyViewLoopCoordinator.update(
            sections: [
                modeCards,
                toolbarSection,
                [tableView],
                footerSection
            ],
            in: targetWindow,
            preferredInitialFirstResponder: selectedModeCard ?? tableView
        )
    }

    /// Surfaces, bars and hairlines track appearance through the shared theme primitives;
    /// mode cards and filter chips re-resolve their layer colors here.
    private func applyAppearanceColors() {
        for card in modeCards {
            card.refreshAppearance()
        }
        updateFilterChipStyles()
        tableView.reloadData()
    }

    private func updateFilterChipStyles() {
        guard isViewLoaded else { return }
        view.dtPerformWithEffectiveAppearance { applyFilterChipStyles() }
    }

    private func applyFilterChipStyles() {
        // swiftlint:disable no_raw_layer_cgcolor
        for (filter, btn) in filterButtons {
            let selected = (filter == activeFilter)
            btn.state = selected ? .on : .off
            btn.setAccessibilityValue(selected)
            if selected {
                btn.layer?.backgroundColor = DevTypeTheme.accent.withAlphaComponent(0.22).cgColor
                btn.layer?.borderColor = DevTypeTheme.accent.withAlphaComponent(0.55).cgColor
                btn.contentTintColor = DevTypeTheme.textPrimary
                btn.attributedTitle = NSAttributedString(
                    string: "  \(btn.title.trimmingCharacters(in: .whitespaces))  ",
                    attributes: [
                        .font: DevTypeTheme.font(.caption2, .semibold),
                        .foregroundColor: DevTypeTheme.textPrimary
                    ]
                )
            } else {
                btn.layer?.backgroundColor = DevTypeTheme.cardBackground.cgColor
                btn.layer?.borderColor = DevTypeTheme.hairline.cgColor
                btn.contentTintColor = DevTypeTheme.textSecondary
                btn.attributedTitle = NSAttributedString(
                    string: "  \(btn.title.trimmingCharacters(in: .whitespaces))  ",
                    attributes: [
                        .font: DevTypeTheme.font(.caption2, .medium),
                        .foregroundColor: DevTypeTheme.textSecondary
                    ]
                )
            }
        }
        // swiftlint:enable no_raw_layer_cgcolor
    }

    // MARK: - Actions

    @objc private func tabChanged(_ sender: NSSegmentedControl) {
        activeTab = ActiveTab(rawValue: sender.selectedSegment) ?? .importable
        syncTabAndFilterUI()
    }

    @objc private func filterChipTapped(_ sender: NSButton) {
        activeFilter = DiagnosticFilter(rawValue: sender.tag) ?? .all
        syncTabAndFilterUI()
    }

    @objc private func exportReportTapped() {
        let panel = NSSavePanel()
        panel.title = loc.s("import.preview.exportReport.title")
        panel.prompt = loc.s("import.preview.exportReport.prompt")
        panel.nameFieldStringValue = "DevType-Migration-Report.txt"
        panel.allowedContentTypes = [.plainText]
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false

        let reportText = SnippetImporter.formatMigrationReport(for: preview.plan, loc: loc)
        let hostWindow = view.window
        let handleResponse: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            do {
                try reportText.write(to: url, atomically: true, encoding: .utf8)
            } catch {
                guard let self else { return }
                DevTypeAlert.warn(
                    title: self.loc.s("import.preview.exportReport.failed.title"),
                    message: self.loc.s("import.preview.exportReport.failed.message"),
                    window: hostWindow
                )
            }
        }

        if let hostWindow {
            panel.beginSheetModal(for: hostWindow, completionHandler: handleResponse)
        } else {
            panel.begin(completionHandler: handleResponse)
        }
    }

    static func makeWarningBanner(
        notes: [SnippetImporter.ImportNote],
        loc: LocalizationManager = .shared
    ) -> NSView {
        let container = ThemedSurfaceView(
            background: { DevTypeTheme.statusOrange.withAlphaComponent(0.14) },
            border: { DevTypeTheme.statusOrange.withAlphaComponent(0.32) },
            borderWidth: 1,
            cornerRadius: DevTypeTheme.Radius.control
        )
        container.translatesAutoresizingMaskIntoConstraints = false

        let iconView = NSImageView()
        iconView.image = DevTypeTheme.symbol(
            "exclamationmark.triangle.fill",
            size: 13,
            weight: .semibold,
            color: DevTypeTheme.statusOrange
        )
        iconView.translatesAutoresizingMaskIntoConstraints = false
        iconView.setContentHuggingPriority(.required, for: .horizontal)
        iconView.setContentCompressionResistancePriority(.required, for: .horizontal)

        let summaryText = notes
            .map { SnippetImportFlow.localizedNote($0, loc: loc) }
            .joined(separator: " ")
        let label = NSTextField(wrappingLabelWithString: summaryText)
        label.dtBindFont(style: .caption, weight: .medium)
        label.textColor = DevTypeTheme.textPrimary
        label.maximumNumberOfLines = 3
        label.lineBreakMode = .byWordWrapping
        label.translatesAutoresizingMaskIntoConstraints = false
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        container.addSubview(iconView)
        container.addSubview(label)

        NSLayoutConstraint.activate([
            iconView.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 10),
            iconView.topAnchor.constraint(equalTo: container.topAnchor, constant: 8),
            iconView.widthAnchor.constraint(equalToConstant: 15),
            iconView.heightAnchor.constraint(equalToConstant: 15),

            label.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 8),
            label.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -10),
            label.topAnchor.constraint(equalTo: container.topAnchor, constant: 7),
            label.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -7)
        ])

        return container
    }

    func cancelFromKeyboard() {
        cancelTapped()
    }

    func confirmFromKeyboard() {
        guard canConfirmActiveMode else { return }
        confirmTapped()
    }

    @objc private func cancelTapped() {
        if let onDismiss {
            onDismiss { [weak self] in
                self?.finishCancelledIfNeeded()
            }
        } else {
            finishCancelledIfNeeded()
            closeSheet()
        }
    }

    @objc private func confirmTapped() {
        guard canConfirmActiveMode else { return }
        didConfirm = true
        let mode = selectedMode
        if let onDismiss {
            onDismiss { [onConfirm] in
                onConfirm(mode)
            }
        } else {
            closeSheet()
            onConfirm(mode)
        }
    }

    private func finishCancelledIfNeeded() {
        guard !didConfirm, !didCancel else { return }
        didCancel = true
        onCancel?()
    }

    private func closeSheet() {
        if let window = view.window, let sheetParent = window.sheetParent {
            sheetParent.endSheet(window)
        } else {
            view.window?.close()
        }
    }

    // MARK: - Table

    func numberOfRows(in tableView: NSTableView) -> Int {
        switch activeTab {
        case .importable:
            return preview.items.count
        case .diagnostics:
            return filteredDiagnostics.count
        }
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        switch activeTab {
        case .importable:
            guard preview.items.indices.contains(row) else { return nil }
            return makeImportableRowView(for: preview.items[row])
        case .diagnostics:
            let rows = filteredDiagnostics
            guard rows.indices.contains(row) else { return nil }
            return makeDiagnosticRowView(for: rows[row])
        }
    }

    private func makeRowCard() -> NSTableCellView {
        let cell = ImportRowCardCellView()
        cell.layer?.borderWidth = 1
        cell.layer?.cornerRadius = 10
        return cell
    }

    private func makeImportableRowView(for item: SnippetStore.ImportPreview.Item) -> NSView {
        let cell = makeRowCard()
        let pill = PillBadgeView(
            text: item.snippet.triggerKeyword,
            tint: DevTypeTheme.accent,
            style: .caption2, weight: .bold, family: .monospaced
        )
        pill.maximumWidth = 140

        let titleLabel = DevTypeTheme.makeLabel(
            item.snippet.displayTitle,
            style: .callout, weight: .medium,
            color: DevTypeTheme.textPrimary
        )
        titleLabel.lineBreakMode = .byTruncatingTail

        let groupRow = makeGroupMetadataRow(groupName: item.groupName)

        let textStack = NSStackView(views: [titleLabel, groupRow])
        textStack.orientation = .vertical
        textStack.alignment = .leading
        textStack.spacing = 2
        textStack.translatesAutoresizingMaskIntoConstraints = false

        let statusTint: NSColor
        switch item.status {
        case .isNew: statusTint = DevTypeTheme.statusGreen
        case .isUpdate: statusTint = DevTypeTheme.statusBlue
        case .isConflict: statusTint = DevTypeTheme.statusOrange
        case .isSkipped: statusTint = DevTypeTheme.statusGray
        }
        let statusText = loc.s(item.status.localizationKey)
        let statusPill = PillBadgeView(text: statusText, tint: statusTint, showsDot: true)
        statusPill.translatesAutoresizingMaskIntoConstraints = false

        let trailingStack = NSStackView(views: [statusPill])
        trailingStack.orientation = .horizontal
        trailingStack.spacing = 6
        trailingStack.alignment = .centerY
        trailingStack.translatesAutoresizingMaskIntoConstraints = false

        var accessibilitySuffix = statusText
        if ScriptMacroExtractor.containsExecutableMacros(item.snippet.replacementText) {
            let scriptBadgeText = loc.s("import.preview.badge.unapprovedScript")
            let scriptPill = PillBadgeView(
                text: scriptBadgeText,
                tint: DevTypeTheme.statusOrange,
                showsDot: true
            )
            trailingStack.insertArrangedSubview(scriptPill, at: 0)
            accessibilitySuffix += ", \(scriptBadgeText)"
        }

        cell.addSubview(pill)
        cell.addSubview(textStack)
        cell.addSubview(trailingStack)

        NSLayoutConstraint.activate([
            pill.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 12),
            pill.centerYAnchor.constraint(equalTo: cell.centerYAnchor),

            textStack.leadingAnchor.constraint(equalTo: pill.trailingAnchor, constant: 12),
            textStack.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            textStack.trailingAnchor.constraint(lessThanOrEqualTo: trailingStack.leadingAnchor, constant: -12),

            trailingStack.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -12),
            trailingStack.centerYAnchor.constraint(equalTo: cell.centerYAnchor)
        ])

        cell.dtApplyAccessibleRow(
            label: "\(item.snippet.triggerKeyword), \(item.snippet.displayTitle), \(item.groupName), \(accessibilitySuffix)"
        )
        return cell
    }

    private func makeDiagnosticRowView(for diagnostic: SnippetImporter.ImportDiagnostic) -> NSView {
        let cell = makeRowCard()
        let triggerText = diagnostic.trigger.isEmpty
            ? loc.s("import.diagnostic.noTrigger")
            : diagnostic.trigger

        let triggerPill = PillBadgeView(
            text: triggerText,
            tint: DevTypeTheme.accent,
            style: .caption2, weight: .bold, family: .monospaced
        )
        triggerPill.maximumWidth = 140

        let titleLabel = DevTypeTheme.makeLabel(
            diagnostic.displayTitle,
            style: .callout, weight: .medium,
            color: DevTypeTheme.textPrimary
        )
        titleLabel.lineBreakMode = .byTruncatingTail

        let groupRow = makeGroupMetadataRow(groupName: diagnostic.groupName)

        let textStack = NSStackView(views: [titleLabel, groupRow])
        textStack.orientation = .vertical
        textStack.alignment = .leading
        textStack.spacing = 2
        textStack.translatesAutoresizingMaskIntoConstraints = false

        let reasonText = diagnostic.localizedReason(using: loc)
        let reasonTint: NSColor
        let symbolName: String
        switch diagnostic.severity {
        case .skipped:
            reasonTint = DevTypeTheme.accentBright
            symbolName = "exclamationmark.triangle"
        case .downgraded:
            reasonTint = DevTypeTheme.statusOrange
            symbolName = "exclamationmark.circle"
        case .translated:
            reasonTint = DevTypeTheme.statusBlue
            symbolName = "wand.and.stars"
        case .needsReview:
            reasonTint = DevTypeTheme.statusOrange
            symbolName = "lock.shield.fill"
        }

        let reasonBadge = makeDiagnosticReasonBadge(
            text: reasonText,
            symbolName: symbolName,
            tint: reasonTint
        )

        cell.addSubview(triggerPill)
        cell.addSubview(textStack)
        cell.addSubview(reasonBadge)

        NSLayoutConstraint.activate([
            triggerPill.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 12),
            triggerPill.centerYAnchor.constraint(equalTo: cell.centerYAnchor),

            textStack.leadingAnchor.constraint(equalTo: triggerPill.trailingAnchor, constant: 12),
            textStack.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            textStack.trailingAnchor.constraint(lessThanOrEqualTo: reasonBadge.leadingAnchor, constant: -12),

            reasonBadge.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -12),
            reasonBadge.centerYAnchor.constraint(equalTo: cell.centerYAnchor)
        ])

        cell.dtApplyAccessibleRow(
            label: "\(triggerText), \(diagnostic.displayTitle), \(diagnostic.groupName), \(reasonText)"
        )
        return cell
    }

    private func makeGroupMetadataRow(groupName: String) -> NSView {
        let folderView = NSImageView()
        folderView.image = DevTypeTheme.tintedSymbol(
            "folder",
            size: 10.5,
            weight: .regular,
            color: DevTypeTheme.textTertiary
        )
        folderView.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            folderView.widthAnchor.constraint(equalToConstant: 12),
            folderView.heightAnchor.constraint(equalToConstant: 12)
        ])

        let groupLabel = DevTypeTheme.makeLabel(
            groupName,
            style: .caption2,
            color: DevTypeTheme.textTertiary
        )
        groupLabel.lineBreakMode = .byTruncatingTail

        let row = NSStackView(views: [folderView, groupLabel])
        row.orientation = .horizontal
        row.spacing = 4
        row.alignment = .centerY
        row.translatesAutoresizingMaskIntoConstraints = false
        return row
    }

    private func makeDiagnosticReasonBadge(
        text: String,
        symbolName: String,
        tint: NSColor
    ) -> NSView {
        let container = ThemedSurfaceView(
            background: { tint.withAlphaComponent(0.16) },
            border: { tint.withAlphaComponent(0.36) },
            borderWidth: 1,
            cornerRadius: 11
        )
        container.translatesAutoresizingMaskIntoConstraints = false

        let icon = NSImageView()
        icon.image = DevTypeTheme.tintedSymbol(symbolName, size: 11, weight: .semibold, color: tint)
        icon.translatesAutoresizingMaskIntoConstraints = false

        let label = DevTypeTheme.makeLabel(text, style: .micro, weight: .semibold, color: tint)
        label.setContentCompressionResistancePriority(.defaultHigh + 1, for: .horizontal)
        label.setContentHuggingPriority(.defaultHigh + 1, for: .horizontal)
        label.translatesAutoresizingMaskIntoConstraints = false

        container.setContentCompressionResistancePriority(.defaultHigh + 1, for: .horizontal)
        container.setContentHuggingPriority(.defaultHigh + 1, for: .horizontal)

        container.addSubview(icon)
        container.addSubview(label)

        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 8),
            icon.centerYAnchor.constraint(equalTo: container.centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 12),
            icon.heightAnchor.constraint(equalToConstant: 12),

            label.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 5),
            label.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -9),
            label.topAnchor.constraint(equalTo: container.topAnchor, constant: 4),
            label.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -4)
        ])
        return container
    }
}

/// Selectable radio-button card representing one precomputed import mode in the comparison strip.
private final class ImportModeCardView: NSView {
    let mode: SnippetStore.ImportMode
    var onSelect: ((SnippetStore.ImportMode) -> Void)?
    var onArrowNavigate: ((Int) -> Void)?

    var isSelected: Bool = false {
        didSet {
            updateAccessibilityValue()
            refreshAppearance()
        }
    }

    private let titleText: String
    private let summaryText: String
    private let titleLabel: NSTextField
    private let summaryLabel: NSTextField
    private let checkmarkView = NSImageView()
    private var isHovered = false {
        didSet { refreshAppearance() }
    }
    private var trackingArea: NSTrackingArea?

    init(mode: SnippetStore.ImportMode, title: String, summary: String) {
        self.mode = mode
        self.titleText = title
        self.summaryText = summary
        self.titleLabel = NSTextField(wrappingLabelWithString: title)
        self.summaryLabel = NSTextField(wrappingLabelWithString: summary)
        super.init(frame: .zero)
        setup()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var acceptsFirstResponder: Bool { true }

    override var focusRingMaskBounds: NSRect { bounds }

    override func drawFocusRingMask() {
        NSBezierPath(
            roundedRect: bounds,
            xRadius: DevTypeTheme.Radius.control,
            yRadius: DevTypeTheme.Radius.control
        ).fill()
    }

    override func becomeFirstResponder() -> Bool {
        needsDisplay = true
        return true
    }

    override func resignFirstResponder() -> Bool {
        needsDisplay = true
        return true
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshAppearance()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea {
            removeTrackingArea(trackingArea)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
    }

    override func mouseDown(with event: NSEvent) {
        onSelect?(mode)
    }

    override func keyDown(with event: NSEvent) {
        switch event.specialKey {
        case .leftArrow, .upArrow:
            onArrowNavigate?(-1)
        case .rightArrow, .downArrow:
            onArrowNavigate?(1)
        default:
            if event.charactersIgnoringModifiers == " " {
                onSelect?(mode)
            } else {
                super.keyDown(with: event)
            }
        }
    }

    override func accessibilityPerformPress() -> Bool {
        onSelect?(mode)
        return true
    }

    func refreshAppearance() {
        dtPerformWithEffectiveAppearance {
            if isSelected {
                layer?.backgroundColor = DevTypeTheme.accent.withAlphaComponent(0.14).cgColor
                layer?.borderColor = DevTypeTheme.accent.withAlphaComponent(0.75).cgColor
                layer?.borderWidth = 1.5
                summaryLabel.textColor = DevTypeTheme.accentBright
                checkmarkView.isHidden = false
                checkmarkView.image = DevTypeTheme.tintedSymbol(
                    "checkmark.circle.fill",
                    size: 13,
                    weight: .semibold,
                    color: DevTypeTheme.accent
                )
            } else {
                let fill = isHovered ? DevTypeTheme.subtleControlFillHover : DevTypeTheme.subtleControlFill
                let border = isHovered ? DevTypeTheme.subtleControlBorderHover : DevTypeTheme.subtleControlBorder
                layer?.backgroundColor = fill.cgColor
                layer?.borderColor = border.cgColor
                layer?.borderWidth = 1
                summaryLabel.textColor = DevTypeTheme.textSecondary
                checkmarkView.isHidden = true
            }
        }
    }

    private func setup() {
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false
        focusRingType = .exterior
        layer?.cornerRadius = DevTypeTheme.Radius.control

        titleLabel.dtBindFont(style: .footnote, weight: .semibold)
        titleLabel.textColor = DevTypeTheme.textPrimary
        titleLabel.maximumNumberOfLines = 2
        titleLabel.lineBreakMode = .byWordWrapping
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        checkmarkView.translatesAutoresizingMaskIntoConstraints = false
        checkmarkView.setContentHuggingPriority(.required, for: .horizontal)
        checkmarkView.setContentCompressionResistancePriority(.required, for: .horizontal)
        checkmarkView.isHidden = true

        summaryLabel.dtBindFont(style: .caption2, weight: .regular)
        summaryLabel.textColor = DevTypeTheme.textSecondary
        summaryLabel.maximumNumberOfLines = 2
        summaryLabel.lineBreakMode = .byWordWrapping
        summaryLabel.translatesAutoresizingMaskIntoConstraints = false
        summaryLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        addSubview(titleLabel)
        addSubview(checkmarkView)
        addSubview(summaryLabel)

        NSLayoutConstraint.activate([
            heightAnchor.constraint(greaterThanOrEqualToConstant: 58),

            titleLabel.topAnchor.constraint(equalTo: topAnchor, constant: 10),
            titleLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),

            checkmarkView.leadingAnchor.constraint(greaterThanOrEqualTo: titleLabel.trailingAnchor, constant: 6),
            checkmarkView.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            checkmarkView.topAnchor.constraint(equalTo: topAnchor, constant: 10),
            checkmarkView.widthAnchor.constraint(equalToConstant: 14),
            checkmarkView.heightAnchor.constraint(equalToConstant: 14),

            summaryLabel.topAnchor.constraint(greaterThanOrEqualTo: titleLabel.bottomAnchor, constant: 5),
            summaryLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            summaryLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            summaryLabel.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -10)
        ])

        dtHideSubviewsFromAccessibility()
        setAccessibilityElement(true)
        setAccessibilityRole(NSAccessibility.Role.radioButton)
        setAccessibilityLabel("\(titleText), \(summaryText)")
        updateAccessibilityValue()
        refreshAppearance()
    }

    private func updateAccessibilityValue() {
        setAccessibilityValue(isSelected ? 1 : 0)
    }
}

/// Window-background surface that also tells the sheet when Light / Dark Aqua changes, so
/// the mode cards and filter chips (plain layer-backed views) can re-resolve their colors.
private final class AppearanceAwareView: ThemedSurfaceView {
    private let onAppearanceChange: () -> Void

    init(onAppearanceChange: @escaping () -> Void) {
        self.onAppearanceChange = onAppearanceChange
        super.init(frame: .zero)
        backgroundColorProvider = { DevTypeTheme.windowBackground }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        onAppearanceChange()
    }
}

private final class ImportRowCardCellView: NSTableCellView, ThemeReactive {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        ThemeEngine.shared.register(self, applyImmediately: false)
        applyColors()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func applyTheme(_ snapshot: ThemeSnapshot) {
        applyColors()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors()
    }

    private func applyColors() {
        // swiftlint:disable no_raw_layer_cgcolor
        dtPerformWithEffectiveAppearance {
            layer?.backgroundColor = DevTypeTheme.cardBackground.cgColor
            layer?.borderColor = DevTypeTheme.hairline.cgColor
        }
        // swiftlint:enable no_raw_layer_cgcolor
    }
}
