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
        case appRules = 2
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
        present(
            from: window,
            previewSet: previewSet,
            recomputePreviewSet: nil,
            onConfirmPlan: { mode, _ in onConfirm(mode) },
            onCancel: onCancel
        )
    }

    public static func present(
        from window: NSWindow?,
        previewSet: SnippetStore.ImportPreviewSet,
        recomputePreviewSet: ((SnippetImporter.ImportPlan) -> SnippetStore.ImportPreviewSet)? = nil,
        onConfirmPlan: @escaping (SnippetImportMode, SnippetImporter.ImportPlan) -> Void,
        onCancel: (() -> Void)? = nil
    ) {
        if presenter.isOpen { return }

        let vc = SnippetImportPreviewSheet(
            previewSet: previewSet,
            recomputePreviewSet: recomputePreviewSet,
            onConfirmPlan: onConfirmPlan,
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
        sheetWindow.setContentSize(NSSize(width: 740, height: 560))
        sheetWindow.minSize = NSSize(width: 580, height: 420)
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

    private let basePreviewSet: SnippetStore.ImportPreviewSet
    private let recomputePreviewSet: ((SnippetImporter.ImportPlan) -> SnippetStore.ImportPreviewSet)?
    private var previewSet: SnippetStore.ImportPreviewSet
    private let onConfirmPlan: (SnippetImportMode, SnippetImporter.ImportPlan) -> Void
    private let onCancel: (() -> Void)?
    private let onDismiss: (((() -> Void)?) -> Void)?
    private let loc = LocalizationManager.shared

    private let modeStrip = NSStackView()
    private var modeCards: [ImportModeCardView] = []
    internal private(set) var sidecarStrip: NSView?
    internal private(set) var restoreMutedAppsCheckbox: NSButton?
    internal private(set) var restorePreferencesCheckbox: NSButton?
    internal private(set) var restoreInjectionPoliciesCheckbox: NSButton?
    internal private(set) var restoreAppRulesCheckbox: NSButton?
    private var countLabel: NSTextField?
    private var confirmButton: CapsuleButton?
    private let tabControl: NSSegmentedControl = DevTypeTheme.makeSegmentedControl()
    let filterChipBar: AccessibleFilterChipBar<DiagnosticFilter>
    let tableView = NSTableView()
    private var exportButton: CapsuleButton?
    private var restoreExcludedButton: ThemedButton?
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
    private(set) var excludedSnippetIDs: Set<UUID> = []
    private(set) var tokenRemediations: [UUID: [String: SnippetImporter.ImportRemediationAction]] = [:]
    private(set) var restoreMutedApps: Bool
    private(set) var restorePreferences: Bool
    /// Per-app delivery rules replace the local ones wholesale, so they are never pre-selected.
    private(set) var restoreInjectionPolicies = false
    /// Unified app rules replace the local ones wholesale, so they are never pre-selected.
    private(set) var restoreAppRules = false
    private var hasCustomizedMutedApps = false
    private var hasCustomizedPreferences = false
    private(set) var appRuleRemediations: [UUID: SnippetImporter.AppRuleRemediation] = [:]
    private var rowActionControls: [NSView] = []
    private var rowActionHandlers: [ObjectIdentifier: () -> Void] = [:]
    private var didConfirm = false
    private var didCancel = false

    static func defaultSidecarSelection(
        for mode: SnippetImportMode,
        plan: SnippetImporter.ImportPlan
    ) -> (mutedApps: Bool, preferences: Bool) {
        guard !plan.isBatchImport, mode == .merge else {
            return (false, false)
        }
        return (plan.hasMutedAppsSidecar, plan.hasPreferencesSidecar)
    }

    /// Immutable plan snapshot derived from the user's current exclusions, quick-fix remediations,
    /// and package sidecar restoration toggles.
    var currentPlan: SnippetImporter.ImportPlan {
        basePreviewSet.plan.applyingRemediations(
            excludedSnippetIDs: excludedSnippetIDs,
            tokenRemediations: tokenRemediations,
            appRuleRemediations: appRuleRemediations,
            restoreMutedApps: restoreMutedApps,
            restorePreferences: restorePreferences,
            restoreInjectionPolicies: restoreInjectionPolicies,
            restoreAppRules: restoreAppRules
        )
    }

    var hasAppRuleProposals: Bool {
        !basePreviewSet.plan.appRuleProposals.isEmpty
    }

    var appRuleProposals: [SnippetImporter.AppRuleProposal] {
        preview.plan.appRuleProposals
    }

    var activePreview: SnippetStore.ImportPreview {
        previewSet.preview(for: selectedMode)
    }

    /// Confirm needs something to import in the active mode *and* in the remediated plan that
    /// `confirmTapped` hands to `onConfirmPlan` (exclusions and quick fixes applied).
    var canConfirmActiveMode: Bool {
        Self.importableCount(for: activePreview) > 0 && currentPlan.snippetCount > 0
    }

    private var preview: SnippetStore.ImportPreview {
        activePreview
    }

    convenience init(
        previewSet: SnippetStore.ImportPreviewSet,
        onConfirm: @escaping (SnippetImportMode) -> Void,
        onCancel: (() -> Void)?,
        onDismiss: (((() -> Void)?) -> Void)? = nil
    ) {
        self.init(
            previewSet: previewSet,
            recomputePreviewSet: nil,
            onConfirmPlan: { mode, _ in onConfirm(mode) },
            onCancel: onCancel,
            onDismiss: onDismiss
        )
    }

    init(
        previewSet: SnippetStore.ImportPreviewSet,
        recomputePreviewSet: ((SnippetImporter.ImportPlan) -> SnippetStore.ImportPreviewSet)? = nil,
        onConfirmPlan: @escaping (SnippetImportMode, SnippetImporter.ImportPlan) -> Void,
        onCancel: (() -> Void)?,
        onDismiss: (((() -> Void)?) -> Void)? = nil
    ) {
        self.basePreviewSet = previewSet
        self.recomputePreviewSet = recomputePreviewSet
        self.previewSet = previewSet
        self.onConfirmPlan = onConfirmPlan
        self.onCancel = onCancel
        self.onDismiss = onDismiss
        let sidecarDefaults = Self.defaultSidecarSelection(for: .merge, plan: previewSet.plan)
        self.restoreMutedApps = sidecarDefaults.mutedApps
        self.restorePreferences = sidecarDefaults.preferences
        self.filterChipBar = AccessibleFilterChipBar<DiagnosticFilter>(
            accessibilityLabel: loc.s("import.preview.filter.accessibility")
        )
        super.init(nibName: nil, bundle: nil)
        configureFilterChipBar()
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
        self.countLabel = countLabel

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

        tabControl.segmentCount = hasAppRuleProposals ? 3 : 2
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
        if hasAppRuleProposals {
            tabControl.setLabel(
                loc.s("import.preview.tab.appRules", appRuleProposals.count),
                forSegment: ActiveTab.appRules.rawValue
            )
        }
        tabControl.selectedSegment = ActiveTab.importable.rawValue
        tabControl.target = self
        tabControl.action = #selector(tabChanged(_:))
        tabControl.setAccessibilityLabel(loc.s("import.preview.tab.accessibility"))
        tabControl.translatesAutoresizingMaskIntoConstraints = false

        buildFilterChips()

        toolbarBar.addSubview(tabControl)
        toolbarBar.addSubview(filterChipBar)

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

        let restoreBtn = ThemedButton(
            background: nil,
            borderWidth: 1,
            cornerRadius: 11
        )
        restoreBtn.title = loc.s("import.preview.action.restoreExcluded", 0)
        restoreBtn.target = self
        restoreBtn.action = #selector(restoreExcludedTapped)
        restoreBtn.isBordered = false
        restoreBtn.dtBindFont(style: .caption2, weight: .semibold)
        restoreBtn.setAccessibilityLabel(loc.s("import.preview.action.restoreExcluded", 0))
        restoreBtn.isHidden = true
        restoreBtn.translatesAutoresizingMaskIntoConstraints = false
        restoreExcludedButton = restoreBtn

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
        footerBar.addSubview(restoreBtn)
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

        let restoreTrailingSpacing = restoreBtn.trailingAnchor.constraint(
            lessThanOrEqualTo: actionButtonsRow.leadingAnchor,
            constant: -10
        )
        restoreTrailingSpacing.priority = .defaultHigh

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

            filterChipBar.leadingAnchor.constraint(greaterThanOrEqualTo: tabControl.trailingAnchor, constant: 12),
            filterChipBar.trailingAnchor.constraint(equalTo: toolbarBar.trailingAnchor, constant: -20),
            filterChipBar.centerYAnchor.constraint(equalTo: toolbarBar.centerYAnchor),
            filterChipBar.topAnchor.constraint(greaterThanOrEqualTo: toolbarBar.topAnchor, constant: 8),
            filterChipBar.bottomAnchor.constraint(lessThanOrEqualTo: toolbarBar.bottomAnchor, constant: -8),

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

            restoreBtn.leadingAnchor.constraint(equalTo: exportBtn.trailingAnchor, constant: 10),
            restoreBtn.centerYAnchor.constraint(equalTo: footerBar.centerYAnchor),
            restoreBtn.topAnchor.constraint(greaterThanOrEqualTo: footerBar.topAnchor, constant: 10),
            restoreBtn.bottomAnchor.constraint(lessThanOrEqualTo: footerBar.bottomAnchor, constant: -10),
            restoreBtn.heightAnchor.constraint(greaterThanOrEqualToConstant: 24),
            restoreTrailingSpacing,

            actionButtonsRow.leadingAnchor.constraint(greaterThanOrEqualTo: exportBtn.trailingAnchor, constant: 12),
            actionButtonsRow.trailingAnchor.constraint(equalTo: footerBar.trailingAnchor, constant: -20),
            actionButtonsRow.centerYAnchor.constraint(equalTo: footerBar.centerYAnchor),
            actionButtonsRow.topAnchor.constraint(greaterThanOrEqualTo: footerBar.topAnchor, constant: 10),
            actionButtonsRow.bottomAnchor.constraint(lessThanOrEqualTo: footerBar.bottomAnchor, constant: -10)
        ]

        var previousTopAnchor = modeStrip.bottomAnchor
        var hasInsertedStripAboveDivider = false

        if basePreviewSet.plan.hasRestorableSidecars {
            let strip = makeSidecarRestoreStrip(for: basePreviewSet.plan)
            sidecarStrip = strip
            root.addSubview(strip)
            constraints.append(contentsOf: [
                strip.topAnchor.constraint(equalTo: previousTopAnchor, constant: 10),
                strip.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
                strip.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20)
            ])
            previousTopAnchor = strip.bottomAnchor
            hasInsertedStripAboveDivider = true
        }

        // #41's aggregate-notes banner sits between the mode comparison strip and the tab toolbar,
        // so the summary stays visible whichever tab is selected.
        if !preview.plan.notes.isEmpty {
            let banner = Self.makeWarningBanner(notes: preview.plan.notes, loc: loc)
            root.addSubview(banner)
            constraints.append(contentsOf: [
                banner.topAnchor.constraint(equalTo: previousTopAnchor, constant: 10),
                banner.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
                banner.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20)
            ])
            previousTopAnchor = banner.bottomAnchor
            hasInsertedStripAboveDivider = true
        }

        constraints.append(
            topDivider.topAnchor.constraint(
                equalTo: previousTopAnchor,
                constant: hasInsertedStripAboveDivider ? 10 : 12
            )
        )

        NSLayoutConstraint.activate(constraints)

        view = root
        syncModeSelectionUI()
        syncTabAndFilterUI()
        applyAppearanceColors()
        ThemeEngine.shared.register(self, applyImmediately: false)
    }

    func applyTheme(_ snapshot: ThemeSnapshot) {
        filterChipBar.applyTheme(snapshot)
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
        if changed {
            let defaults = Self.defaultSidecarSelection(for: mode, plan: basePreviewSet.plan)
            if !hasCustomizedMutedApps {
                restoreMutedApps = defaults.mutedApps
            }
            if !hasCustomizedPreferences {
                restorePreferences = defaults.preferences
            }
        }
        syncModeSelectionUI()
        if changed {
            announceModeChange(Self.modeAnnouncement(for: activePreview, loc: loc))
        }
        if focusCard, let card = modeCards.first(where: { $0.mode == mode }) {
            view.window?.makeFirstResponder(card)
        }
    }

    func setRestoreMutedApps(_ enabled: Bool) {
        hasCustomizedMutedApps = true
        restoreMutedApps = enabled && basePreviewSet.plan.hasMutedAppsSidecar
        syncSidecarCheckboxes()
    }

    func setRestorePreferences(_ enabled: Bool) {
        hasCustomizedPreferences = true
        restorePreferences = enabled && basePreviewSet.plan.hasPreferencesSidecar
        syncSidecarCheckboxes()
    }

    func setRestoreInjectionPolicies(_ enabled: Bool) {
        restoreInjectionPolicies = enabled && basePreviewSet.plan.hasInjectionPoliciesSidecar
        syncSidecarCheckboxes()
    }

    func setRestoreAppRules(_ enabled: Bool) {
        restoreAppRules = enabled && basePreviewSet.plan.hasAppRulesSidecar
        syncSidecarCheckboxes()
    }

    private func syncSidecarCheckboxes() {
        restoreMutedAppsCheckbox?.state = restoreMutedApps ? .on : .off
        restorePreferencesCheckbox?.state = restorePreferences ? .on : .off
        restoreInjectionPoliciesCheckbox?.state = restoreInjectionPolicies ? .on : .off
        restoreAppRulesCheckbox?.state = restoreAppRules ? .on : .off
    }

    private func makeSidecarRestoreStrip(for plan: SnippetImporter.ImportPlan) -> NSView {
        let container = ThemedSurfaceView(
            background: { DevTypeTheme.cardBackground },
            border: { DevTypeTheme.hairline },
            borderWidth: 1,
            cornerRadius: DevTypeTheme.Radius.control
        )
        container.translatesAutoresizingMaskIntoConstraints = false

        let titleLabel = DevTypeTheme.makeLabel(
            loc.s("import.preview.sidecars.title"),
            style: .caption,
            weight: .semibold,
            color: DevTypeTheme.textSecondary
        )
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.setContentHuggingPriority(.required, for: .horizontal)

        var arrangedViews: [NSView] = [titleLabel]

        func makeSidecarCheckbox(title: String, isOn: Bool, action: Selector) -> NSButton {
            let checkbox = DevTypeTheme.makeButton(
                checkboxWithTitle: title,
                target: self,
                action: action,
                style: .caption,
                weight: .medium
            )
            checkbox.state = isOn ? .on : .off
            checkbox.setAccessibilityLabel(title)
            checkbox.translatesAutoresizingMaskIntoConstraints = false
            arrangedViews.append(checkbox)
            return checkbox
        }

        if plan.hasAppRulesSidecar {
            restoreAppRulesCheckbox = makeSidecarCheckbox(
                title: loc.s("import.preview.sidecars.appRules"),
                isOn: restoreAppRules,
                action: #selector(appRulesCheckboxChanged(_:))
            )
        } else {
            if plan.hasMutedAppsSidecar {
                let mutedCount = plan.restorableMutedAppCount
                restoreMutedAppsCheckbox = makeSidecarCheckbox(
                    title: loc.p("import.preview.sidecars.mutedApps", count: mutedCount, mutedCount),
                    isOn: restoreMutedApps,
                    action: #selector(mutedAppsCheckboxChanged(_:))
                )
            }

            if plan.hasInjectionPoliciesSidecar {
                restoreInjectionPoliciesCheckbox = makeSidecarCheckbox(
                    title: loc.s("import.preview.sidecars.injectionPolicies"),
                    isOn: restoreInjectionPolicies,
                    action: #selector(injectionPoliciesCheckboxChanged(_:))
                )
            }
        }

        if plan.hasPreferencesSidecar {
            restorePreferencesCheckbox = makeSidecarCheckbox(
                title: loc.s("import.preview.sidecars.preferences"),
                isOn: restorePreferences,
                action: #selector(preferencesCheckboxChanged(_:))
            )
        }

        let row = NSStackView(views: arrangedViews)
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 14
        row.translatesAutoresizingMaskIntoConstraints = false

        container.addSubview(row)
        NSLayoutConstraint.activate([
            row.topAnchor.constraint(equalTo: container.topAnchor, constant: 8),
            row.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -8),
            row.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 12),
            row.trailingAnchor.constraint(lessThanOrEqualTo: container.trailingAnchor, constant: -12)
        ])

        return container
    }

    @objc private func mutedAppsCheckboxChanged(_ sender: NSButton) {
        setRestoreMutedApps(sender.state == .on)
    }

    @objc private func preferencesCheckboxChanged(_ sender: NSButton) {
        setRestorePreferences(sender.state == .on)
    }

    @objc private func injectionPoliciesCheckboxChanged(_ sender: NSButton) {
        setRestoreInjectionPolicies(sender.state == .on)
    }

    @objc private func appRulesCheckboxChanged(_ sender: NSButton) {
        setRestoreAppRules(sender.state == .on)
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
        syncSidecarCheckboxes()
        confirmButton?.title = Self.confirmButtonTitle(for: current, loc: loc)
        confirmButton?.isEnabled = canConfirm
        confirmButton?.keyEquivalent = canConfirm ? "\r" : ""
        tabControl.setLabel(
            loc.s("import.preview.tab.importable", current.items.count),
            forSegment: ActiveTab.importable.rawValue
        )
        tabControl.setLabel(
            loc.s("import.preview.tab.diagnostics", current.diagnostics.count),
            forSegment: ActiveTab.diagnostics.rawValue
        )
        if hasAppRuleProposals && tabControl.segmentCount > ActiveTab.appRules.rawValue {
            tabControl.setLabel(
                loc.s("import.preview.tab.appRules", current.plan.appRuleProposals.count),
                forSegment: ActiveTab.appRules.rawValue
            )
        }
        if activeTab == .importable || activeTab == .appRules {
            reloadTableAndLoop()
        }
        rebuildKeyViewLoop()
    }

    // MARK: - Interactive Remediation

    /// Toggles exclusion of an individual snippet from the import plan and updates all projections.
    func toggleExcludeSnippet(_ snippetID: UUID) {
        if excludedSnippetIDs.contains(snippetID) {
            excludedSnippetIDs.remove(snippetID)
        } else {
            excludedSnippetIDs.insert(snippetID)
        }
        refreshRemediatedPreview()
    }

    /// Applies a quick-fix remediation to a flagged placeholder token on a snippet and updates all projections.
    func applyRemediation(
        _ action: SnippetImporter.ImportRemediationAction,
        for snippetID: UUID,
        token: String
    ) {
        var perSnippet = tokenRemediations[snippetID] ?? [:]
        perSnippet[token] = action
        tokenRemediations[snippetID] = perSnippet
        refreshRemediatedPreview()
    }

    /// Restores all user-excluded snippets back into the preview plan.
    func restoreExcludedSnippets() {
        guard !excludedSnippetIDs.isEmpty else { return }
        excludedSnippetIDs.removeAll()
        refreshRemediatedPreview()
    }

    /// Switches the active workbench tab programmatically.
    func selectTab(_ tab: ActiveTab) {
        if tab == .appRules && !hasAppRuleProposals { return }
        activeTab = tab
        if isViewLoaded && tabControl.segmentCount > tab.rawValue {
            tabControl.selectedSegment = tab.rawValue
        }
        if isViewLoaded {
            syncTabAndFilterUI()
        }
    }

    /// Binds an unresolved (or previously resolved) app-rule proposal to explicit macOS bundle IDs.
    func bindAppRule(_ proposalID: UUID, bundleIDs: [String]) {
        let normalized = bundleIDs
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !normalized.isEmpty else { return }
        var remediation = appRuleRemediations[proposalID] ?? SnippetImporter.AppRuleRemediation()
        remediation.boundBundleIDs = normalized
        remediation.isSkipped = false
        appRuleRemediations[proposalID] = remediation
        refreshRemediatedPreview()
    }

    /// Toggles whether an app-rule proposal is skipped during import.
    func toggleSkipAppRule(_ proposalID: UUID) {
        var remediation = appRuleRemediations[proposalID] ?? SnippetImporter.AppRuleRemediation()
        remediation.isSkipped.toggle()
        appRuleRemediations[proposalID] = remediation
        refreshRemediatedPreview()
    }

    /// Toggles whether an `enable: false` app-rule proposal mutes its resolved apps globally via `AppMuteStore`.
    func toggleGlobalMuteForAppRule(_ proposalID: UUID) {
        let currentValue = currentPlan.appRuleProposals
            .first(where: { $0.id == proposalID })?
            .applyGlobalMute ?? false
        var remediation = appRuleRemediations[proposalID] ?? SnippetImporter.AppRuleRemediation()
        remediation.applyGlobalMute = !currentValue
        appRuleRemediations[proposalID] = remediation
        refreshRemediatedPreview()
    }

    static func defaultFieldName(for token: String) -> String {
        let trimmed = token
            .trimmingCharacters(in: CharacterSet(charactersIn: "{}% "))
            .split(whereSeparator: { $0 == ":" || $0 == " " || $0 == "|" })
            .first
            .map(String.init) ?? ""
        let cleaned = trimmed.filter { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" }
        return cleaned.isEmpty ? "Field" : cleaned.capitalized
    }

    private func refreshRemediatedPreview() {
        let updatedPlan = currentPlan
        if excludedSnippetIDs.isEmpty && tokenRemediations.isEmpty && appRuleRemediations.isEmpty {
            previewSet = basePreviewSet
        } else if let recomputePreviewSet {
            previewSet = recomputePreviewSet(updatedPlan)
        } else {
            previewSet = SnippetStore.previewImportAllModes(updatedPlan, against: [])
        }

        if isViewLoaded {
            countLabel?.stringValue = loc.s(
                "import.preview.count.withSource",
                preview.plan.snippetCount,
                preview.plan.groupCount,
                preview.plan.kind.rawValue
            )
            let excludedCount = excludedSnippetIDs.count
            let restoreTitle = loc.s("import.preview.action.restoreExcluded", excludedCount)
            restoreExcludedButton?.title = restoreTitle
            restoreExcludedButton?.setAccessibilityLabel(restoreTitle)
            restoreExcludedButton?.isHidden = excludedCount == 0
            buildModeCards()
            buildFilterChips()
            if let resolvedFilter = filterChipBar.selectedFilter {
                activeFilter = resolvedFilter
            }
            syncModeSelectionUI()
            syncTabAndFilterUI()
        }
    }

    private func reloadTableAndLoop() {
        rowActionControls.removeAll()
        rowActionHandlers.removeAll()
        tableView.reloadData()
        rebuildKeyViewLoop()
    }

    private func configureFilterChipBar() {
        filterChipBar.announcementFormatter = { [weak self] item in
            guard let self else { return "" }
            return self.loc.p(
                "import.preview.filter.announcement",
                count: item.count,
                self.filterLabel(for: item.filter),
                item.count
            )
        }
        filterChipBar.onSelect = { [weak self] filter in
            guard let self else { return }
            self.activeFilter = filter
            self.syncTabAndFilterUI()
        }
    }

    private func filterLabel(for filter: DiagnosticFilter) -> String {
        switch filter {
        case .all: return loc.s("import.preview.filter.all")
        case .needsReview: return loc.s("import.preview.filter.needsReview")
        case .skipped: return loc.s("import.preview.filter.skipped")
        case .downgraded: return loc.s("import.preview.filter.downgraded")
        case .translated: return loc.s("import.preview.filter.translated")
        }
    }

    private func buildFilterChips() {
        let total = preview.diagnostics.count
        let needsReview = preview.needsReviewDiagnosticCount
        let skipped = preview.skippedDiagnosticCount
        let downgraded = preview.downgradedDiagnosticCount
        let translated = preview.translatedDiagnosticCount

        var specs: [(DiagnosticFilter, Int)] = [
            (.all, total),
        ]
        if needsReview > 0 {
            specs.append((.needsReview, needsReview))
        }
        specs.append((.skipped, skipped))
        if downgraded > 0 {
            specs.append((.downgraded, downgraded))
        }
        if translated > 0 || (downgraded == 0 && needsReview == 0) {
            specs.append((.translated, translated))
        }

        let items = specs.map { filter, count -> AccessibleFilterChipBar<DiagnosticFilter>.Item in
            let label = filterLabel(for: filter)
            let title = loc.s("import.preview.filter.count", label, count)
            return AccessibleFilterChipBar<DiagnosticFilter>.Item(
                filter: filter,
                title: title,
                count: count,
                accessibilityLabel: title,
                minWidth: 56
            )
        }
        filterChipBar.setItems(items, selected: activeFilter)
    }

    private func syncTabAndFilterUI() {
        let showingDiagnostics = (activeTab == .diagnostics)
        filterChipBar.isHidden = !showingDiagnostics
        emptyDiagnosticsLabel.isHidden = !(showingDiagnostics && filteredDiagnostics.isEmpty)
        reloadTableAndLoop()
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
        let sidecarSection: [NSView] = [
            restoreAppRulesCheckbox,
            restoreMutedAppsCheckbox,
            restorePreferencesCheckbox,
            restoreInjectionPoliciesCheckbox
        ].compactMap { $0 }
        let toolbarSection: [NSView] = [tabControl] + filterChipBar.chipButtons
        let footerSection: [NSView] = [exportButton, restoreExcludedButton, cancelButton, confirmButton].compactMap { $0 }
        let targetWindow = window ?? (isViewLoaded ? view.window : nil)
        return keyViewLoopCoordinator.update(
            sections: [
                modeCards,
                sidecarSection,
                toolbarSection,
                [tableView],
                rowActionControls,
                footerSection
            ],
            in: targetWindow,
            preferredInitialFirstResponder: selectedModeCard ?? tableView
        )
    }

    /// Surfaces, bars and hairlines track appearance through the shared theme primitives;
    /// mode cards re-resolve their layer colors here.
    private func applyAppearanceColors() {
        for card in modeCards {
            card.refreshAppearance()
        }
        tableView.reloadData()
    }

    // MARK: - Actions

    @objc private func tabChanged(_ sender: NSSegmentedControl) {
        activeTab = ActiveTab(rawValue: sender.selectedSegment) ?? .importable
        syncTabAndFilterUI()
    }

    @objc private func restoreExcludedTapped() {
        restoreExcludedSnippets()
    }

    /// The report the Export Report button writes: the plan as it would be committed now,
    /// with the user's exclusions and quick-fix remediations applied.
    var exportReportResult: SnippetImporter.ImportResult {
        currentPlan.result
    }

    @objc private func exportReportTapped() {
        Self.presentExportReportPanel(for: exportReportResult, from: view.window, loc: loc)
    }

    static func presentExportReportPanel(
        for result: SnippetImporter.ImportResult,
        from hostWindow: NSWindow?,
        loc: LocalizationManager = .shared
    ) {
        let panel = NSSavePanel()
        panel.title = loc.s("import.preview.exportReport.title")
        panel.prompt = loc.s("import.preview.exportReport.prompt")
        panel.nameFieldStringValue = "DevType-Migration-Report.txt"
        panel.allowedContentTypes = [.plainText]
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false

        let reportText = SnippetImporter.formatMigrationReport(for: result, loc: loc)
        let handleResponse: (NSApplication.ModalResponse) -> Void = { response in
            guard response == .OK, let url = panel.url else { return }
            do {
                try reportText.write(to: url, atomically: true, encoding: .utf8)
            } catch {
                DevTypeAlert.warn(
                    title: loc.s("import.preview.exportReport.failed.title"),
                    message: loc.s("import.preview.exportReport.failed.message"),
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
        let finalPlan = currentPlan
        guard canConfirmActiveMode, finalPlan.snippetCount > 0 else { return }
        didConfirm = true
        let mode = selectedMode
        if let onDismiss {
            onDismiss { [onConfirmPlan] in
                onConfirmPlan(mode, finalPlan)
            }
        } else {
            closeSheet()
            onConfirmPlan(mode, finalPlan)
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
        case .appRules:
            return appRuleProposals.count
        }
    }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        let snapshot = ThemeEngine.shared.snapshot
        switch activeTab {
        case .importable:
            return snapshot.rowHeight(base: 52)
        case .diagnostics:
            let rows = filteredDiagnostics
            guard rows.indices.contains(row) else { return snapshot.rowHeight(base: 52) }
            let diagnostic = rows[row]
            if isActionableDiagnostic(diagnostic) {
                return snapshot.rowHeight(base: 92)
            }
            if diagnostic.beforePreview != nil || diagnostic.afterPreview != nil {
                return snapshot.rowHeight(base: 72)
            }
            return snapshot.rowHeight(base: 52)
        case .appRules:
            return snapshot.rowHeight(base: 84)
        }
    }

    private func isActionableDiagnostic(_ diagnostic: SnippetImporter.ImportDiagnostic) -> Bool {
        diagnostic.severity == .downgraded && diagnostic.snippetID != nil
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
        case .appRules:
            let rows = appRuleProposals
            guard rows.indices.contains(row) else { return nil }
            return makeAppRuleRowView(for: rows[row])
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

        let excludeBtn = makeRowActionButton(
            title: loc.s("import.preview.action.exclude"),
            accessibilityLabel: loc.s("import.preview.action.exclude.accessibility", item.snippet.displayTitle),
            handler: { [weak self] in
                self?.toggleExcludeSnippet(item.snippet.id)
            }
        )
        rowActionControls.append(excludeBtn)

        let trailingStack = NSStackView(views: [statusPill, excludeBtn])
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

        cell.dtApplyRowAccessibility(
            RowAccessibilityDescriptor(
                role: .row,
                label: "\(item.snippet.triggerKeyword), \(item.snippet.displayTitle), \(item.groupName), \(accessibilitySuffix)",
                interactiveChildren: [excludeBtn]
            )
        )
        rebuildKeyViewLoop()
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

        var textViews: [NSView] = [titleLabel, groupRow]
        if let previewText = formattedBeforeAfterPreview(for: diagnostic) {
            let previewLabel = DevTypeTheme.makeLabel(
                previewText,
                style: .micro,
                weight: .regular,
                family: .monospaced,
                color: DevTypeTheme.textSecondary
            )
            previewLabel.lineBreakMode = .byTruncatingTail
            textViews.append(previewLabel)
        }

        let textStack = NSStackView(views: textViews)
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

        var quickFixButtons: [NSView] = []
        if isActionableDiagnostic(diagnostic), let snippetID = diagnostic.snippetID {
            if let token = diagnostic.sourceToken {
                let fieldName = Self.defaultFieldName(for: token)
                let fillBtn = makeRowActionButton(
                    title: loc.s("import.preview.remediation.convertToFillIn"),
                    accessibilityLabel: loc.s("import.preview.remediation.convertToFillIn.accessibility", token),
                    handler: { [weak self] in
                        self?.applyRemediation(
                            .convertToFillText(fieldName: fieldName),
                            for: snippetID,
                            token: token
                        )
                    }
                )
                let stripBtn = makeRowActionButton(
                    title: loc.s("import.preview.remediation.stripToken"),
                    accessibilityLabel: loc.s("import.preview.remediation.stripToken.accessibility", token),
                    handler: { [weak self] in
                        self?.applyRemediation(.stripToken, for: snippetID, token: token)
                    }
                )
                let keepBtn = makeRowActionButton(
                    title: loc.s("import.preview.remediation.keepLiteral"),
                    accessibilityLabel: loc.s("import.preview.remediation.keepLiteral.accessibility", token),
                    handler: { [weak self] in
                        self?.applyRemediation(.keepLiteral, for: snippetID, token: token)
                    }
                )
                quickFixButtons.append(contentsOf: [fillBtn, stripBtn, keepBtn])
            }
            let excludeBtn = makeRowActionButton(
                title: loc.s("import.preview.action.exclude"),
                accessibilityLabel: loc.s("import.preview.action.exclude.accessibility", diagnostic.displayTitle),
                handler: { [weak self] in
                    self?.toggleExcludeSnippet(snippetID)
                }
            )
            quickFixButtons.append(excludeBtn)
            rowActionControls.append(contentsOf: quickFixButtons)

            let actionsStack = NSStackView(views: quickFixButtons)
            actionsStack.orientation = .horizontal
            actionsStack.spacing = 6
            actionsStack.alignment = .centerY
            actionsStack.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(actionsStack)

            NSLayoutConstraint.activate([
                triggerPill.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 12),
                triggerPill.topAnchor.constraint(equalTo: cell.topAnchor, constant: 12),

                textStack.leadingAnchor.constraint(equalTo: triggerPill.trailingAnchor, constant: 12),
                textStack.topAnchor.constraint(equalTo: cell.topAnchor, constant: 8),
                textStack.trailingAnchor.constraint(lessThanOrEqualTo: reasonBadge.leadingAnchor, constant: -12),

                reasonBadge.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -12),
                reasonBadge.topAnchor.constraint(equalTo: cell.topAnchor, constant: 10),

                actionsStack.leadingAnchor.constraint(equalTo: textStack.leadingAnchor),
                actionsStack.trailingAnchor.constraint(lessThanOrEqualTo: cell.trailingAnchor, constant: -12),
                actionsStack.bottomAnchor.constraint(equalTo: cell.bottomAnchor, constant: -8)
            ])
            rebuildKeyViewLoop()
        } else {
            NSLayoutConstraint.activate([
                triggerPill.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 12),
                triggerPill.centerYAnchor.constraint(equalTo: cell.centerYAnchor),

                textStack.leadingAnchor.constraint(equalTo: triggerPill.trailingAnchor, constant: 12),
                textStack.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                textStack.trailingAnchor.constraint(lessThanOrEqualTo: reasonBadge.leadingAnchor, constant: -12),

                reasonBadge.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -12),
                reasonBadge.centerYAnchor.constraint(equalTo: cell.centerYAnchor)
            ])
        }

        cell.dtApplyRowAccessibility(
            RowAccessibilityDescriptor(
                role: .row,
                label: "\(triggerText), \(diagnostic.displayTitle), \(diagnostic.groupName), \(reasonText)",
                interactiveChildren: quickFixButtons
            )
        )
        return cell
    }

    private func makeAppRuleRowView(for proposal: SnippetImporter.AppRuleProposal) -> NSView {
        let cell = makeRowCard()

        let configPill = PillBadgeView(
            text: proposal.configName,
            tint: DevTypeTheme.accent,
            style: .caption2, weight: .bold, family: .monospaced
        )
        configPill.maximumWidth = 140

        let targetSummary: String
        if !proposal.resolvedBundleIDs.isEmpty {
            targetSummary = proposal.resolvedBundleIDs.joined(separator: ", ")
        } else if let exec = proposal.filterExec, !exec.isEmpty {
            targetSummary = exec
        } else if let cls = proposal.filterClass, !cls.isEmpty {
            targetSummary = cls
        } else {
            targetSummary = loc.s("import.preview.appRules.windowTitleOnly")
        }

        let titleLabel = DevTypeTheme.makeLabel(
            targetSummary,
            style: .callout, weight: .medium,
            color: DevTypeTheme.textPrimary
        )
        titleLabel.lineBreakMode = .byTruncatingTail

        var detailParts: [String] = []
        if let regex = proposal.filterTitleRegex, !regex.isEmpty {
            detailParts.append(loc.s("import.preview.appRules.titleRegex", regex))
        }
        if !proposal.activatedMatchFiles.isEmpty {
            detailParts.append(
                loc.s("import.preview.appRules.matchFiles", proposal.activatedMatchFiles.joined(separator: ", "))
            )
        }
        if proposal.disablesExpansion {
            detailParts.append(loc.s("import.preview.appRules.disablesExpansion"))
        }
        let detailText = detailParts.joined(separator: loc.s("import.preview.summary.separator"))

        let detailLabel = DevTypeTheme.makeLabel(
            detailText,
            style: .caption2,
            color: DevTypeTheme.textSecondary
        )
        detailLabel.lineBreakMode = .byTruncatingTail

        let textStack = NSStackView(views: detailText.isEmpty ? [titleLabel] : [titleLabel, detailLabel])
        textStack.orientation = .vertical
        textStack.alignment = .leading
        textStack.spacing = 2
        textStack.translatesAutoresizingMaskIntoConstraints = false

        let statusText: String
        let statusTint: NSColor
        let statusSymbol: String
        switch proposal.status {
        case .resolved:
            statusText = loc.s("import.preview.appRules.status.resolved")
            statusTint = DevTypeTheme.statusGreen
            statusSymbol = "checkmark.circle"
        case .unresolved:
            statusText = loc.s("import.preview.appRules.status.unresolved")
            statusTint = DevTypeTheme.statusOrange
            statusSymbol = "questionmark.circle"
        case .skipped:
            statusText = loc.s("import.preview.appRules.status.skipped")
            statusTint = DevTypeTheme.statusGray
            statusSymbol = "minus.circle"
        case .unsupportedRegex:
            statusText = loc.s("import.preview.appRules.status.unsupportedRegex")
            statusTint = DevTypeTheme.accentBright
            statusSymbol = "exclamationmark.triangle"
        }

        let statusBadge = makeDiagnosticReasonBadge(
            text: statusText,
            symbolName: statusSymbol,
            tint: statusTint
        )

        var actionButtons: [NSView] = []
        if proposal.hasAppFilter && proposal.status != .unsupportedRegex {
            let bindBtn = makeRowActionButton(
                title: loc.s("import.preview.appRules.action.bindApp"),
                accessibilityLabel: loc.s("import.preview.appRules.action.bindApp.accessibility", proposal.configName),
                handler: { [weak self] in
                    guard let self else { return }
                    AppBundlePicker.present(
                        from: self.view.window,
                        prompt: self.loc.s("import.preview.appRules.action.bindApp")
                    ) { [weak self] bundleIDs in
                        self?.bindAppRule(proposal.id, bundleIDs: bundleIDs)
                    }
                }
            )
            actionButtons.append(bindBtn)
        }

        if proposal.canApplyGlobalMute {
            let muteKey = proposal.applyGlobalMute
                ? "import.preview.appRules.action.muteGlobally.on"
                : "import.preview.appRules.action.muteGlobally.off"
            let muteBtn = makeRowActionButton(
                title: loc.s(muteKey),
                accessibilityLabel: loc.s("import.preview.appRules.action.muteGlobally.accessibility", proposal.configName),
                handler: { [weak self] in
                    self?.toggleGlobalMuteForAppRule(proposal.id)
                }
            )
            actionButtons.append(muteBtn)
        }

        if proposal.status != .unsupportedRegex {
            let skipTitle = proposal.status == .skipped
                ? loc.s("import.preview.appRules.action.restore")
                : loc.s("import.preview.appRules.action.skip")
            let skipBtn = makeRowActionButton(
                title: skipTitle,
                accessibilityLabel: loc.s("import.preview.appRules.action.skip.accessibility", proposal.configName),
                handler: { [weak self] in
                    self?.toggleSkipAppRule(proposal.id)
                }
            )
            actionButtons.append(skipBtn)
        }

        cell.addSubview(configPill)
        cell.addSubview(textStack)
        cell.addSubview(statusBadge)

        if !actionButtons.isEmpty {
            rowActionControls.append(contentsOf: actionButtons)
            let actionsStack = NSStackView(views: actionButtons)
            actionsStack.orientation = .horizontal
            actionsStack.spacing = 6
            actionsStack.alignment = .centerY
            actionsStack.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(actionsStack)

            NSLayoutConstraint.activate([
                configPill.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 12),
                configPill.topAnchor.constraint(equalTo: cell.topAnchor, constant: 12),

                textStack.leadingAnchor.constraint(equalTo: configPill.trailingAnchor, constant: 12),
                textStack.topAnchor.constraint(equalTo: cell.topAnchor, constant: 8),
                textStack.trailingAnchor.constraint(lessThanOrEqualTo: statusBadge.leadingAnchor, constant: -12),

                statusBadge.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -12),
                statusBadge.topAnchor.constraint(equalTo: cell.topAnchor, constant: 10),

                actionsStack.leadingAnchor.constraint(equalTo: textStack.leadingAnchor),
                actionsStack.trailingAnchor.constraint(lessThanOrEqualTo: cell.trailingAnchor, constant: -12),
                actionsStack.bottomAnchor.constraint(equalTo: cell.bottomAnchor, constant: -8)
            ])
            rebuildKeyViewLoop()
        } else {
            NSLayoutConstraint.activate([
                configPill.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 12),
                configPill.centerYAnchor.constraint(equalTo: cell.centerYAnchor),

                textStack.leadingAnchor.constraint(equalTo: configPill.trailingAnchor, constant: 12),
                textStack.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                textStack.trailingAnchor.constraint(lessThanOrEqualTo: statusBadge.leadingAnchor, constant: -12),

                statusBadge.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -12),
                statusBadge.centerYAnchor.constraint(equalTo: cell.centerYAnchor)
            ])
        }

        cell.dtApplyRowAccessibility(
            RowAccessibilityDescriptor(
                role: .row,
                label: "\(proposal.configName), \(targetSummary), \(statusText)"
            )
        )
        return cell
    }

    private func formattedBeforeAfterPreview(for diagnostic: SnippetImporter.ImportDiagnostic) -> String? {
        guard let before = diagnostic.beforePreview, let after = diagnostic.afterPreview else {
            return nil
        }
        let cleanBefore = sanitizePreviewSnippet(before)
        let cleanAfter = sanitizePreviewSnippet(after)
        if cleanBefore == cleanAfter {
            return cleanBefore
        }
        return loc.s("import.preview.remediation.beforeAfter", cleanBefore, cleanAfter)
    }

    private func sanitizePreviewSnippet(_ text: String) -> String {
        let singleLine = text
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if singleLine.count > 48 {
            return String(singleLine.prefix(47)) + "…"
        }
        return singleLine
    }

    private func makeRowActionButton(
        title: String,
        accessibilityLabel: String,
        handler: @escaping () -> Void
    ) -> ThemedButton {
        let button = ThemedButton(
            background: { DevTypeTheme.subtleControlFill },
            border: { DevTypeTheme.subtleControlBorder },
            borderWidth: 1,
            cornerRadius: 8
        )
        button.title = "  \(title)  "
        button.target = self
        button.action = #selector(rowActionButtonTapped(_:))
        button.isBordered = false
        button.dtBindFont(style: .micro, weight: .semibold)
        button.contentTintColor = DevTypeTheme.textPrimary
        button.setAccessibilityLabel(accessibilityLabel)
        button.translatesAutoresizingMaskIntoConstraints = false
        button.setContentHuggingPriority(.required, for: .horizontal)
        button.setContentCompressionResistancePriority(.required, for: .horizontal)
        button.dtBindHeight(base: 22)
        rowActionHandlers[ObjectIdentifier(button)] = handler
        return button
    }

    @objc private func rowActionButtonTapped(_ sender: NSButton) {
        rowActionHandlers[ObjectIdentifier(sender)]?()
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
private final class ImportModeCardView: ThemedSurfaceView {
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

    /// Fill for the current selection / hover state; `ThemedSurfaceView` resolves it per appearance.
    private var surfaceFill: NSColor {
        if isSelected { return DevTypeTheme.accent.withAlphaComponent(0.14) }
        return isHovered ? DevTypeTheme.subtleControlFillHover : DevTypeTheme.subtleControlFill
    }

    private var surfaceBorder: NSColor {
        if isSelected { return DevTypeTheme.accent.withAlphaComponent(0.75) }
        return isHovered ? DevTypeTheme.subtleControlBorderHover : DevTypeTheme.subtleControlBorder
    }

    func refreshAppearance() {
        applyThemeColors()
        dtPerformWithEffectiveAppearance {
            if isSelected {
                summaryLabel.textColor = DevTypeTheme.accentBright
                checkmarkView.isHidden = false
                checkmarkView.image = DevTypeTheme.tintedSymbol(
                    "checkmark.circle.fill",
                    size: 13,
                    weight: .semibold,
                    color: DevTypeTheme.accent
                )
            } else {
                summaryLabel.textColor = DevTypeTheme.textSecondary
                checkmarkView.isHidden = true
            }
        }
    }

    private func setup() {
        translatesAutoresizingMaskIntoConstraints = false
        focusRingType = .exterior
        layer?.cornerRadius = DevTypeTheme.Radius.control
        backgroundColorProvider = { [weak self] in self?.surfaceFill }
        borderColorProvider = { [weak self] in self?.surfaceBorder }
        borderWidthProvider = { [weak self] in self?.isSelected == true ? 1.5 : 1 }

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
        dtSetAccessibilityElement(true)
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
