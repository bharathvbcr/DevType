import AppKit
import ExpanderEngine

extension SnippetStore.ImportPreview.Status {
    var localizationKey: String {
        switch self {
        case .isNew: return "import.preview.status.new"
        case .isUpdate: return "import.preview.status.update"
        case .isConflict: return "import.preview.status.conflict"
        }
    }
}

extension SnippetImporter.SourceKind {
    var badgeLocalizationKey: String {
        switch self {
        case .devType: return "import.preview.source.devType"
        case .espanso: return "import.preview.source.espanso"
        case .textExpander: return "import.preview.source.textExpander"
        }
    }
}

/// Pure, testable selection model backing `SnippetImportPreviewSheet`.
///
/// Recomputes `SnippetStore.previewImport(_:against:)` live over the filtered
/// in-memory `ImportPlan` whenever the user toggles groups or snippets, without
/// re-reading the source file on disk.
struct SnippetImportPreviewState {
    enum GroupSelectionState: Equatable {
        case none
        case partial
        case all
    }

    let initialPreview: SnippetStore.ImportPreview
    let existingGroups: [SnippetGroup]
    private(set) var selectedSnippetIDs: Set<UUID>
    private(set) var activePreview: SnippetStore.ImportPreview
    private(set) var activeStatusBySnippetID: [UUID: SnippetStore.ImportPreview.Status]

    init(
        preview: SnippetStore.ImportPreview,
        existingGroups: [SnippetGroup] = []
    ) {
        self.initialPreview = preview
        self.existingGroups = existingGroups
        let allIDs = Set(preview.items.map(\.snippet.id))
        self.selectedSnippetIDs = allIDs
        self.activePreview = preview
        self.activeStatusBySnippetID = Self.statusMap(from: preview)
    }

    var totalSnippetCount: Int { initialPreview.plan.snippetCount }
    var selectedSnippetCount: Int { activePreview.plan.snippetCount }
    var selectedGroupCount: Int { activePreview.plan.groupCount }
    var canConfirm: Bool { selectedSnippetCount > 0 }

    func isSnippetSelected(_ id: UUID) -> Bool {
        selectedSnippetIDs.contains(id)
    }

    func status(for item: SnippetStore.ImportPreview.Item) -> SnippetStore.ImportPreview.Status {
        activeStatusBySnippetID[item.snippet.id] ?? item.status
    }

    func selectedCount(inGroupAt index: Int) -> Int {
        guard initialPreview.plan.groups.indices.contains(index) else { return 0 }
        return initialPreview.plan.groups[index].snippets.reduce(0) { count, snippet in
            count + (selectedSnippetIDs.contains(snippet.id) ? 1 : 0)
        }
    }

    func groupSelectionState(at index: Int) -> GroupSelectionState {
        guard initialPreview.plan.groups.indices.contains(index) else { return .none }
        let total = initialPreview.plan.groups[index].snippets.count
        guard total > 0 else { return .none }
        let selected = selectedCount(inGroupAt: index)
        if selected == 0 { return .none }
        if selected == total { return .all }
        return .partial
    }

    mutating func toggleSnippet(_ id: UUID) {
        if selectedSnippetIDs.contains(id) {
            selectedSnippetIDs.remove(id)
        } else {
            selectedSnippetIDs.insert(id)
        }
        recomputePreview()
    }

    mutating func setSnippet(_ id: UUID, selected: Bool) {
        if selected {
            selectedSnippetIDs.insert(id)
        } else {
            selectedSnippetIDs.remove(id)
        }
        recomputePreview()
    }

    mutating func toggleGroup(at index: Int) {
        let shouldSelect = groupSelectionState(at: index) != .all
        setGroup(at: index, selected: shouldSelect)
    }

    mutating func setGroup(at index: Int, selected: Bool) {
        guard initialPreview.plan.groups.indices.contains(index) else { return }
        for snippet in initialPreview.plan.groups[index].snippets {
            if selected {
                selectedSnippetIDs.insert(snippet.id)
            } else {
                selectedSnippetIDs.remove(snippet.id)
            }
        }
        recomputePreview()
    }

    mutating func selectAll() {
        selectedSnippetIDs = Set(initialPreview.items.map(\.snippet.id))
        recomputePreview()
    }

    mutating func deselectAll() {
        selectedSnippetIDs.removeAll()
        recomputePreview()
    }

    func filteredPlan() -> SnippetImporter.ImportPlan {
        initialPreview.plan.filtered(selectedSnippetIDs: selectedSnippetIDs)
    }

    private mutating func recomputePreview() {
        let subPlan = filteredPlan()
        activePreview = SnippetStore.previewImport(subPlan, against: existingGroups)
        activeStatusBySnippetID = Self.statusMap(from: activePreview)
    }

    private static func statusMap(
        from preview: SnippetStore.ImportPreview
    ) -> [UUID: SnippetStore.ImportPreview.Status] {
        var map: [UUID: SnippetStore.ImportPreview.Status] = [:]
        map.reserveCapacity(preview.items.count)
        for item in preview.items where map[item.snippet.id] == nil {
            map[item.snippet.id] = item.status
        }
        return map
    }
}

/// Keyboard-accessible table view that lets Space toggle the selected row's checkbox.
private final class CheckableTableView: NSTableView {
    var onToggleRow: ((Int) -> Void)?

    override func keyDown(with event: NSEvent) {
        if event.charactersIgnoringModifiers == " ", selectedRow >= 0 {
            onToggleRow?(selectedRow)
            return
        }
        super.keyDown(with: event)
    }
}

/// §15: Two-pane Snippet Import Preview Sheet.
///
/// Previews incoming groups and snippets before committing them to the library,
/// surfaces pre-commit import notes (excluded secrets, missing images, oversized items),
/// allows selective group/snippet toggling with live New/Updated/Conflict counts,
/// and commits only the filtered `ImportPlan`.
final class SnippetImportPreviewSheet: NSViewController, NSTableViewDataSource, NSTableViewDelegate {
    typealias SnippetImportMode = SnippetStore.ImportMode

    public static func present(
        from window: NSWindow?,
        preview: SnippetStore.ImportPreview,
        existingGroups: [SnippetGroup] = [],
        onConfirm: @escaping (SnippetImporter.ImportPlan, SnippetImportMode) -> Void,
        onCancel: (() -> Void)? = nil
    ) {
        let vc = SnippetImportPreviewSheet(
            preview: preview,
            existingGroups: existingGroups,
            onConfirm: onConfirm,
            onCancel: onCancel
        )
        let sheetWindow = NSWindow(contentViewController: vc)
        sheetWindow.title = LocalizationManager.shared.s("import.preview.title")
        sheetWindow.styleMask = [.titled, .closable, .resizable]
        sheetWindow.setContentSize(NSSize(width: 780, height: 540))
        sheetWindow.minSize = NSSize(width: 640, height: 440)
        DevTypeTheme.styleWindow(sheetWindow, title: LocalizationManager.shared.s("import.preview.title"))

        if let window {
            window.beginSheet(sheetWindow)
        } else {
            sheetWindow.center()
            WindowOrdering.makeKeyAndOrderFront(sheetWindow, context: "SnippetImportPreview")
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    private let preview: SnippetStore.ImportPreview
    private var state: SnippetImportPreviewState
    private let onConfirm: (SnippetImporter.ImportPlan, SnippetImportMode) -> Void
    private let onCancel: (() -> Void)?
    private let loc = LocalizationManager.shared

    private let modePopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let groupsTableView = CheckableTableView()
    private let tableView = CheckableTableView()

    private let selectionSubtitleLabel = DevTypeTheme.makeLabel(
        "",
        font: DevTypeTheme.font(12),
        color: DevTypeTheme.textSecondary
    )
    private lazy var newPill = PillBadgeView(text: "", tint: DevTypeTheme.statusGreen)
    private lazy var updatePill = PillBadgeView(text: "", tint: DevTypeTheme.statusBlue)
    private lazy var conflictPill = PillBadgeView(text: "", tint: DevTypeTheme.textTertiary)
    private lazy var confirmBtn = CapsuleButton(
        title: loc.s("import.preview.confirm"),
        style: .primary,
        target: self,
        action: #selector(confirmTapped)
    )

    private var didConfirm = false
    private var didCancel = false

    private static let groupColumnID = NSUserInterfaceItemIdentifier("importGroupCol")
    private static let snippetColumnID = NSUserInterfaceItemIdentifier("importItemCol")

    init(
        preview: SnippetStore.ImportPreview,
        existingGroups: [SnippetGroup] = [],
        onConfirm: @escaping (SnippetImporter.ImportPlan, SnippetImportMode) -> Void,
        onCancel: (() -> Void)?
    ) {
        self.preview = preview
        self.state = SnippetImportPreviewState(preview: preview, existingGroups: existingGroups)
        self.onConfirm = onConfirm
        self.onCancel = onCancel
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewWillDisappear() {
        super.viewWillDisappear()
        finishCancelledIfNeeded()
    }

    override func loadView() {
        let root = NSView()
        root.wantsLayer = true
        root.layer?.backgroundColor = DevTypeTheme.windowBackground.cgColor

        // MARK: - Top Header
        let header = DevTypeTheme.makeLabel(
            loc.s("import.preview.title"),
            font: DevTypeTheme.font(16, .bold),
            color: DevTypeTheme.textPrimary
        )
        header.translatesAutoresizingMaskIntoConstraints = false

        let sourceBadge = PillBadgeView(
            text: loc.s(preview.plan.kind.badgeLocalizationKey),
            tint: DevTypeTheme.textSecondary,
            font: DevTypeTheme.font(10.5, .semibold)
        )
        sourceBadge.translatesAutoresizingMaskIntoConstraints = false

        let titleRow = NSStackView(views: [header, sourceBadge])
        titleRow.orientation = .horizontal
        titleRow.alignment = .centerY
        titleRow.spacing = 8
        titleRow.translatesAutoresizingMaskIntoConstraints = false

        selectionSubtitleLabel.translatesAutoresizingMaskIntoConstraints = false

        // Mode Selector Row (attached directly to `root` to preserve layout & AX contract)
        modePopup.removeAllItems()
        modePopup.addItem(withTitle: loc.s("import.preview.mode.merge"))
        modePopup.addItem(withTitle: loc.s("import.preview.mode.skip"))
        modePopup.addItem(withTitle: loc.s("import.preview.mode.duplicate"))
        modePopup.setAccessibilityLabel(loc.s("import.preview.mode"))
        modePopup.translatesAutoresizingMaskIntoConstraints = false

        let modeLabel = DevTypeTheme.makeLabel(
            loc.s("import.preview.mode"),
            font: DevTypeTheme.font(11.5, .medium),
            color: DevTypeTheme.textSecondary
        )
        let modeRow = NSStackView(views: [modeLabel, modePopup])
        modeRow.orientation = .horizontal
        modeRow.alignment = .centerY
        modeRow.spacing = 8
        modeRow.translatesAutoresizingMaskIntoConstraints = false

        let headerDivider = makeHairline()

        // MARK: - Pre-commit Notes Banner (optional)
        let notesBanner: NSView?
        let notesDivider: NSView?
        if !preview.plan.notes.isEmpty {
            let banner = NSBox()
            banner.boxType = .custom
            banner.borderWidth = 0
            banner.fillColor = DevTypeTheme.cardBackground
            banner.contentViewMargins = .zero
            banner.translatesAutoresizingMaskIntoConstraints = false

            let noteText = preview.plan.notes
                .map { SnippetImportFlow.localizedNote($0, loc: loc) }
                .joined(separator: "\n")

            let iconView = NSImageView()
            iconView.image = DevTypeTheme.symbol(
                "info.circle",
                size: 14,
                weight: .medium,
                color: DevTypeTheme.accentBright
            )
            iconView.translatesAutoresizingMaskIntoConstraints = false

            let noteLabel = DevTypeTheme.makeLabel(
                noteText,
                font: DevTypeTheme.font(12),
                color: DevTypeTheme.textSecondary,
                wrapping: true
            )
            noteLabel.translatesAutoresizingMaskIntoConstraints = false
            banner.setAccessibilityRole(.group)
            banner.setAccessibilityLabel(noteText)

            banner.addSubview(iconView)
            banner.addSubview(noteLabel)
            NSLayoutConstraint.activate([
                iconView.leadingAnchor.constraint(equalTo: banner.leadingAnchor, constant: 18),
                iconView.topAnchor.constraint(equalTo: banner.topAnchor, constant: 9),
                iconView.widthAnchor.constraint(equalToConstant: 16),
                iconView.heightAnchor.constraint(equalToConstant: 16),

                noteLabel.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 8),
                noteLabel.trailingAnchor.constraint(equalTo: banner.trailingAnchor, constant: -18),
                noteLabel.topAnchor.constraint(equalTo: banner.topAnchor, constant: 8),
                noteLabel.bottomAnchor.constraint(equalTo: banner.bottomAnchor, constant: -8)
            ])
            notesBanner = banner
            notesDivider = makeHairline()
        } else {
            notesBanner = nil
            notesDivider = nil
        }

        // MARK: - Controls Summary Row
        let statsRow = NSStackView(views: [newPill, updatePill, conflictPill])
        statsRow.orientation = .horizontal
        statsRow.alignment = .centerY
        statsRow.spacing = 8
        statsRow.translatesAutoresizingMaskIntoConstraints = false

        let selectAllButton = makeLinkButton(
            title: loc.s("import.preview.selectAll"),
            action: #selector(selectAllTapped)
        )
        let separatorDot = DevTypeTheme.makeLabel(
            "·",
            font: DevTypeTheme.font(11.5, .medium),
            color: DevTypeTheme.textTertiary
        )
        let deselectAllButton = makeLinkButton(
            title: loc.s("import.preview.deselectAll"),
            action: #selector(deselectAllTapped)
        )
        let bulkRow = NSStackView(views: [selectAllButton, separatorDot, deselectAllButton])
        bulkRow.orientation = .horizontal
        bulkRow.alignment = .centerY
        bulkRow.spacing = 8
        bulkRow.translatesAutoresizingMaskIntoConstraints = false

        let controlsDivider = makeHairline()

        // MARK: - Two-Pane Split Content Area
        let sidebarContainer = NSView()
        sidebarContainer.translatesAutoresizingMaskIntoConstraints = false

        let groupsHeader = DevTypeTheme.makeLabel(
            loc.s("import.preview.groups").uppercased(),
            font: DevTypeTheme.font(10.5, .semibold),
            color: DevTypeTheme.textTertiary
        )
        groupsHeader.translatesAutoresizingMaskIntoConstraints = false

        let groupsScroll = NSScrollView()
        groupsScroll.translatesAutoresizingMaskIntoConstraints = false
        groupsScroll.hasVerticalScroller = true
        groupsScroll.autohidesScrollers = true
        groupsScroll.borderType = .noBorder
        groupsScroll.drawsBackground = false

        groupsTableView.headerView = nil
        groupsTableView.rowHeight = 30
        groupsTableView.intercellSpacing = NSSize(width: 0, height: 2)
        groupsTableView.backgroundColor = .clear
        groupsTableView.selectionHighlightStyle = .regular
        groupsTableView.dataSource = self
        groupsTableView.delegate = self
        groupsTableView.addTableColumn(NSTableColumn(identifier: Self.groupColumnID))
        groupsTableView.setAccessibilityLabel(loc.s("import.preview.groups"))
        groupsTableView.onToggleRow = { [weak self] row in
            self?.toggleGroup(at: row)
        }
        groupsScroll.documentView = groupsTableView

        sidebarContainer.addSubview(groupsHeader)
        sidebarContainer.addSubview(groupsScroll)
        NSLayoutConstraint.activate([
            groupsHeader.topAnchor.constraint(equalTo: sidebarContainer.topAnchor, constant: 12),
            groupsHeader.leadingAnchor.constraint(equalTo: sidebarContainer.leadingAnchor, constant: 16),
            groupsHeader.trailingAnchor.constraint(equalTo: sidebarContainer.trailingAnchor, constant: -12),

            groupsScroll.topAnchor.constraint(equalTo: groupsHeader.bottomAnchor, constant: 8),
            groupsScroll.leadingAnchor.constraint(equalTo: sidebarContainer.leadingAnchor, constant: 8),
            groupsScroll.trailingAnchor.constraint(equalTo: sidebarContainer.trailingAnchor, constant: -8),
            groupsScroll.bottomAnchor.constraint(equalTo: sidebarContainer.bottomAnchor, constant: -8)
        ])

        let verticalDivider = makeHairline()

        let scroll = NSScrollView()
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        scroll.drawsBackground = false

        tableView.headerView = nil
        tableView.rowHeight = 40
        tableView.intercellSpacing = NSSize(width: 0, height: 2)
        tableView.backgroundColor = .clear
        tableView.selectionHighlightStyle = .regular
        tableView.dataSource = self
        tableView.delegate = self
        tableView.addTableColumn(NSTableColumn(identifier: Self.snippetColumnID))
        tableView.setAccessibilityLabel(loc.s("import.preview.title"))
        tableView.onToggleRow = { [weak self] row in
            self?.toggleSnippet(at: row)
        }
        scroll.documentView = tableView

        // MARK: - Footer Bar
        let footerDivider = makeHairline()

        let footerHint = DevTypeTheme.makeLabel(
            loc.s("import.preview.footerHint"),
            font: DevTypeTheme.font(12),
            color: DevTypeTheme.textSecondary
        )
        footerHint.translatesAutoresizingMaskIntoConstraints = false

        let cancelBtn = CapsuleButton(
            title: loc.s("common.cancel"),
            style: .secondary,
            target: self,
            action: #selector(cancelTapped)
        )

        let buttonsRow = NSStackView(views: [cancelBtn, confirmBtn])
        buttonsRow.orientation = .horizontal
        buttonsRow.alignment = .centerY
        buttonsRow.spacing = 10
        buttonsRow.translatesAutoresizingMaskIntoConstraints = false

        // MARK: - View Hierarchy
        root.addSubview(titleRow)
        root.addSubview(selectionSubtitleLabel)
        root.addSubview(modeRow)
        root.addSubview(headerDivider)
        if let notesBanner, let notesDivider {
            root.addSubview(notesBanner)
            root.addSubview(notesDivider)
        }
        root.addSubview(statsRow)
        root.addSubview(bulkRow)
        root.addSubview(controlsDivider)
        root.addSubview(sidebarContainer)
        root.addSubview(verticalDivider)
        root.addSubview(scroll)
        root.addSubview(footerDivider)
        root.addSubview(footerHint)
        root.addSubview(buttonsRow)

        let controlsTopAnchor: NSLayoutYAxisAnchor = notesDivider?.bottomAnchor ?? headerDivider.bottomAnchor

        var constraints: [NSLayoutConstraint] = [
            titleRow.topAnchor.constraint(equalTo: root.topAnchor, constant: 16),
            titleRow.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 18),
            titleRow.trailingAnchor.constraint(lessThanOrEqualTo: modeRow.leadingAnchor, constant: -12),

            selectionSubtitleLabel.topAnchor.constraint(equalTo: titleRow.bottomAnchor, constant: 4),
            selectionSubtitleLabel.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 18),
            selectionSubtitleLabel.trailingAnchor.constraint(lessThanOrEqualTo: modeRow.leadingAnchor, constant: -12),

            modeRow.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -18),
            modeRow.centerYAnchor.constraint(equalTo: titleRow.bottomAnchor),

            headerDivider.topAnchor.constraint(equalTo: selectionSubtitleLabel.bottomAnchor, constant: 12),
            headerDivider.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            headerDivider.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            headerDivider.heightAnchor.constraint(equalToConstant: 1),

            statsRow.topAnchor.constraint(equalTo: controlsTopAnchor, constant: 10),
            statsRow.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 18),

            bulkRow.leadingAnchor.constraint(greaterThanOrEqualTo: statsRow.trailingAnchor, constant: 12),
            bulkRow.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -18),
            bulkRow.centerYAnchor.constraint(equalTo: statsRow.centerYAnchor),

            controlsDivider.topAnchor.constraint(equalTo: statsRow.bottomAnchor, constant: 10),
            controlsDivider.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            controlsDivider.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            controlsDivider.heightAnchor.constraint(equalToConstant: 1),

            sidebarContainer.topAnchor.constraint(equalTo: controlsDivider.bottomAnchor),
            sidebarContainer.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            sidebarContainer.bottomAnchor.constraint(equalTo: footerDivider.topAnchor),
            sidebarContainer.widthAnchor.constraint(equalToConstant: 200),

            verticalDivider.topAnchor.constraint(equalTo: controlsDivider.bottomAnchor),
            verticalDivider.leadingAnchor.constraint(equalTo: sidebarContainer.trailingAnchor),
            verticalDivider.bottomAnchor.constraint(equalTo: footerDivider.topAnchor),
            verticalDivider.widthAnchor.constraint(equalToConstant: 1),

            scroll.topAnchor.constraint(equalTo: controlsDivider.bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: verticalDivider.trailingAnchor),
            scroll.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: footerDivider.topAnchor),

            footerDivider.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            footerDivider.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            footerDivider.bottomAnchor.constraint(equalTo: buttonsRow.topAnchor, constant: -12),
            footerDivider.heightAnchor.constraint(equalToConstant: 1),

            footerHint.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 18),
            footerHint.centerYAnchor.constraint(equalTo: buttonsRow.centerYAnchor),
            footerHint.trailingAnchor.constraint(lessThanOrEqualTo: buttonsRow.leadingAnchor, constant: -12),

            buttonsRow.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -18),
            buttonsRow.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -14)
        ]

        if let notesBanner, let notesDivider {
            constraints.append(contentsOf: [
                notesBanner.topAnchor.constraint(equalTo: headerDivider.bottomAnchor),
                notesBanner.leadingAnchor.constraint(equalTo: root.leadingAnchor),
                notesBanner.trailingAnchor.constraint(equalTo: root.trailingAnchor),

                notesDivider.topAnchor.constraint(equalTo: notesBanner.bottomAnchor),
                notesDivider.leadingAnchor.constraint(equalTo: root.leadingAnchor),
                notesDivider.trailingAnchor.constraint(equalTo: root.trailingAnchor),
                notesDivider.heightAnchor.constraint(equalToConstant: 1)
            ])
        }

        NSLayoutConstraint.activate(constraints)
        view = root
        refreshSelectionUI(reloadTables: false)
    }

    // MARK: - Actions

    @objc private func cancelTapped() {
        finishCancelledIfNeeded()
        closeSheet()
    }

    @objc private func confirmTapped() {
        guard state.canConfirm else { return }
        didConfirm = true
        let mode: SnippetStore.ImportMode
        switch modePopup.indexOfSelectedItem {
        case 1: mode = .skipConflicts
        case 2: mode = .intoNewGroup
        default: mode = .merge
        }
        let selectedPlan = state.filteredPlan()
        closeSheet()
        onConfirm(selectedPlan, mode)
    }

    @objc private func selectAllTapped() {
        state.selectAll()
        refreshSelectionUI(reloadTables: true)
    }

    @objc private func deselectAllTapped() {
        state.deselectAll()
        refreshSelectionUI(reloadTables: true)
    }

    @objc private func groupCheckboxToggled(_ sender: NSButton) {
        let row = sender.tag
        guard preview.plan.groups.indices.contains(row) else { return }
        state.setGroup(at: row, selected: sender.state == .on)
        refreshSelectionUI(reloadTables: true)
    }

    @objc private func snippetCheckboxToggled(_ sender: NSButton) {
        let row = sender.tag
        guard preview.items.indices.contains(row) else { return }
        state.setSnippet(preview.items[row].snippet.id, selected: sender.state == .on)
        refreshSelectionUI(reloadTables: true)
    }

    private func toggleGroup(at row: Int) {
        guard preview.plan.groups.indices.contains(row) else { return }
        state.toggleGroup(at: row)
        refreshSelectionUI(reloadTables: true)
    }

    private func toggleSnippet(at row: Int) {
        guard preview.items.indices.contains(row) else { return }
        state.toggleSnippet(preview.items[row].snippet.id)
        refreshSelectionUI(reloadTables: true)
    }

    private func refreshSelectionUI(reloadTables: Bool) {
        let selectedCount = state.selectedSnippetCount
        let totalCount = preview.plan.snippetCount
        let selectedGroupCount = state.selectedGroupCount
        let active = state.activePreview

        selectionSubtitleLabel.stringValue = loc.s(
            "import.preview.selectionSummary",
            selectedCount,
            totalCount,
            selectedGroupCount
        )

        newPill.update(
            text: loc.s("import.preview.stat.new", active.newCount),
            tint: DevTypeTheme.statusGreen
        )
        updatePill.update(
            text: loc.s("import.preview.stat.updated", active.updateCount),
            tint: DevTypeTheme.statusBlue
        )
        conflictPill.update(
            text: loc.s("import.preview.stat.conflicts", active.conflictCount),
            tint: active.conflictCount > 0 ? DevTypeTheme.statusOrange : DevTypeTheme.textTertiary
        )

        confirmBtn.title = loc.p("import.preview.confirmCount", count: selectedCount, selectedCount)
        confirmBtn.isEnabled = state.canConfirm

        if reloadTables {
            let selectedGroupRow = groupsTableView.selectedRow
            let selectedSnippetRow = tableView.selectedRow
            groupsTableView.reloadData()
            tableView.reloadData()
            if selectedGroupRow >= 0 && selectedGroupRow < preview.plan.groups.count {
                groupsTableView.selectRowIndexes(IndexSet(integer: selectedGroupRow), byExtendingSelection: false)
            }
            if selectedSnippetRow >= 0 && selectedSnippetRow < preview.items.count {
                tableView.selectRowIndexes(IndexSet(integer: selectedSnippetRow), byExtendingSelection: false)
            }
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

    // MARK: - Helpers

    private func makeHairline() -> NSBox {
        let line = NSBox()
        line.boxType = .custom
        line.borderWidth = 0
        line.fillColor = DevTypeTheme.hairline
        line.translatesAutoresizingMaskIntoConstraints = false
        return line
    }

    private func makeLinkButton(title: String, action: Selector) -> NSButton {
        let button = NSButton(title: title, target: self, action: action)
        button.isBordered = false
        button.font = DevTypeTheme.font(11.5, .medium)
        button.contentTintColor = DevTypeTheme.textSecondary
        button.translatesAutoresizingMaskIntoConstraints = false
        button.setAccessibilityLabel(title)
        return button
    }

    // MARK: - NSTableViewDataSource / NSTableViewDelegate

    func numberOfRows(in tableView: NSTableView) -> Int {
        if tableView === groupsTableView {
            return preview.plan.groups.count
        }
        return preview.items.count
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        if tableView === groupsTableView {
            return groupCellView(forRow: row)
        }
        return snippetCellView(forRow: row)
    }

    private func groupCellView(forRow row: Int) -> NSView? {
        guard preview.plan.groups.indices.contains(row) else { return nil }
        let group = preview.plan.groups[row]
        let selectionState = state.groupSelectionState(at: row)
        let selectedInGroup = state.selectedCount(inGroupAt: row)

        let cell = NSTableCellView()
        let checkbox = NSButton(checkboxWithTitle: "", target: self, action: #selector(groupCheckboxToggled(_:)))
        checkbox.tag = row
        checkbox.allowsMixedState = selectionState == .partial
        switch selectionState {
        case .all: checkbox.state = .on
        case .partial: checkbox.state = .mixed
        case .none: checkbox.state = .off
        }
        checkbox.translatesAutoresizingMaskIntoConstraints = false
        checkbox.setAccessibilityLabel(
            loc.s("import.preview.ax.group", group.name, selectedInGroup, group.snippets.count)
        )

        let titleLabel = DevTypeTheme.makeLabel(
            "\(group.name) (\(group.snippets.count))",
            font: DevTypeTheme.font(12.5, selectionState == .none ? .regular : .medium),
            color: selectionState == .none ? DevTypeTheme.textSecondary : DevTypeTheme.textPrimary
        )
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.translatesAutoresizingMaskIntoConstraints = false

        cell.addSubview(checkbox)
        cell.addSubview(titleLabel)
        cell.alphaValue = selectionState == .none ? 0.6 : 1.0

        NSLayoutConstraint.activate([
            checkbox.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 8),
            checkbox.centerYAnchor.constraint(equalTo: cell.centerYAnchor),

            titleLabel.leadingAnchor.constraint(equalTo: checkbox.trailingAnchor, constant: 6),
            titleLabel.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -8),
            titleLabel.centerYAnchor.constraint(equalTo: cell.centerYAnchor)
        ])

        return cell
    }

    private func snippetCellView(forRow row: Int) -> NSView? {
        guard preview.items.indices.contains(row) else { return nil }
        let item = preview.items[row]
        let isSelected = state.isSnippetSelected(item.snippet.id)
        let status = state.status(for: item)

        let cell = NSTableCellView()
        let checkbox = NSButton(checkboxWithTitle: "", target: self, action: #selector(snippetCheckboxToggled(_:)))
        checkbox.tag = row
        checkbox.state = isSelected ? .on : .off
        checkbox.translatesAutoresizingMaskIntoConstraints = false
        checkbox.setAccessibilityLabel(
            loc.s(
                "import.preview.ax.snippet",
                item.snippet.displayTitle,
                item.snippet.triggerKeyword,
                item.groupName,
                loc.s(status.localizationKey)
            )
        )

        let pill = PillBadgeView(
            text: item.snippet.triggerKeyword,
            tint: DevTypeTheme.accent,
            font: DevTypeTheme.mono(11, .bold),
            truncates: true
        )
        pill.maximumWidth = 120

        let titleLabel = DevTypeTheme.makeLabel(
            item.snippet.displayTitle,
            font: DevTypeTheme.font(12.5, .medium),
            color: DevTypeTheme.textPrimary
        )
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let groupLabel = DevTypeTheme.makeLabel(
            item.groupName,
            font: DevTypeTheme.font(11.5),
            color: DevTypeTheme.textTertiary
        )
        groupLabel.lineBreakMode = .byTruncatingTail
        groupLabel.setContentHuggingPriority(.defaultHigh, for: .horizontal)

        let statusTint: NSColor
        switch status {
        case .isNew: statusTint = DevTypeTheme.statusGreen
        case .isUpdate: statusTint = DevTypeTheme.statusBlue
        case .isConflict: statusTint = DevTypeTheme.statusOrange
        }
        let statusPill = PillBadgeView(text: loc.s(status.localizationKey), tint: statusTint)

        let leftStack = NSStackView(views: [checkbox, pill, titleLabel])
        leftStack.orientation = .horizontal
        leftStack.spacing = 10
        leftStack.alignment = .centerY
        leftStack.translatesAutoresizingMaskIntoConstraints = false

        let rightStack = NSStackView(views: [groupLabel, statusPill])
        rightStack.orientation = .horizontal
        rightStack.spacing = 10
        rightStack.alignment = .centerY
        rightStack.translatesAutoresizingMaskIntoConstraints = false

        cell.addSubview(leftStack)
        cell.addSubview(rightStack)
        cell.alphaValue = isSelected ? 1.0 : 0.6

        NSLayoutConstraint.activate([
            leftStack.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 14),
            leftStack.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            leftStack.trailingAnchor.constraint(lessThanOrEqualTo: rightStack.leadingAnchor, constant: -12),

            rightStack.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -14),
            rightStack.centerYAnchor.constraint(equalTo: cell.centerYAnchor)
        ])

        return cell
    }
}
