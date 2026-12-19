import AppKit
import ExpanderEngine

/// Shared resizable AppKit diff review sheet for previewing per-group and per-snippet
/// changes before resolving a sync conflict (Keep Local / Keep Remote / Merge) or
/// restoring a backup snapshot.
final class LibraryDiffReviewSheet: NSViewController, NSTableViewDataSource, NSTableViewDelegate {
    enum Mode {
        case conflictResolution(versions: [SnippetStore.ConflictVersion])
        case backupRestore(backup: SnippetStore.LibraryBackup)
    }

    enum Action: Equatable {
        case keepLocal
        case keepRemote
        case merge
        case restore
        case restoreSelected(Set<UUID>)
        case cancel
    }

    enum ChangeFilter: Int, CaseIterable {
        case all = 0
        case added = 1
        case modified = 2
        case removed = 3
    }

    enum RestoreScope: Int, CaseIterable, Equatable {
        case selectedSnippets = 0
        case fullLibrary = 1
    }

    private enum Row {
        case groupHeader(name: String, snippetIDs: [UUID])
        case snippetChange(LibraryDiff.SnippetChange)
    }

    private static let presenter = ModalSheetPresenter(context: "LibraryDiffReview")

    static var isOpen: Bool { presenter.isOpen }

    static func present(
        from window: NSWindow?,
        mode: Mode,
        diff: LibraryDiff,
        onAction: @escaping (Action) -> Void
    ) {
        if presenter.isOpen { return }

        let vc = LibraryDiffReviewSheet(
            mode: mode,
            diff: diff,
            onAction: onAction,
            onDismiss: { afterDismiss in
                presenter.dismiss(afterDismiss: afterDismiss)
            }
        )
        let sheetWindow = ModalSheetWindow(contentViewController: vc)
        vc.configureSheetWindow(sheetWindow)
        let title = vc.sheetTitle
        sheetWindow.title = title
        sheetWindow.styleMask = [.titled, .closable, .resizable]
        sheetWindow.setContentSize(NSSize(width: 700, height: 520))
        sheetWindow.minSize = NSSize(width: 560, height: 420)
        DevTypeTheme.styleWindow(sheetWindow, title: title)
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

    let mode: Mode
    let diff: LibraryDiff
    private let onAction: (Action) -> Void
    private let onDismiss: (((() -> Void)?) -> Void)?
    private let loc = LocalizationManager.shared

    private(set) var activeFilter: ChangeFilter = .all
    private(set) var restoreScope: RestoreScope = .selectedSnippets
    private(set) var selectedSnippetIDs: Set<UUID> = []
    private var rows: [Row] = []
    let filterChipBar: AccessibleFilterChipBar<ChangeFilter>
    let filterScrollView = NSScrollView()
    let tableView = LibraryDiffTableView()
    private let emptyLabel = NSTextField(labelWithString: "")
    private let topDivider = DevTypeTheme.makeHairline()
    private let bottomDivider = DevTypeTheme.makeHairline()
    let toolbarBar = ThemedSurfaceView(background: { DevTypeTheme.cardBackground })
    let footerBar = ThemedSurfaceView(background: { DevTypeTheme.cardBackground })
    private var actionButtons: [CapsuleButton] = []
    private(set) var footerButtonBar: AdaptiveButtonBar?
    var footerActionButtonsForTesting: [CapsuleButton] { actionButtons }
    private(set) var primaryRestoreButton: CapsuleButton?
    var restoreSelectedButton: CapsuleButton? { primaryRestoreButton }
    private(set) var restoreScopeControl: NSSegmentedControl?
    private(set) var selectAllButton: CapsuleButton?
    private(set) var clearSelectionButton: CapsuleButton?
    private(set) var hiddenSelectionLabel: NSTextField?
    /// Selection checkbox per table row. Keyed by row so reloading one row replaces its control
    /// instead of appending a second one.
    private var rowSelectionControls: [Int: NSButton] = [:]
    private var rowSelectionHandlers: [ObjectIdentifier: () -> Void] = [:]
    private let keyViewLoopCoordinator = KeyViewLoopCoordinator()
    private var didFinish = false
    private var isConfirmingFullRestore = false

    private var isBackupRestoreMode: Bool {
        if case .backupRestore = mode { return true }
        return false
    }

    private var isSelectiveRestoreEnabled: Bool {
        isBackupRestoreMode && restoreScope == .selectedSnippets
    }

    var sheetTitle: String {
        switch mode {
        case .conflictResolution:
            return loc.s("library.diff.conflict.title")
        case .backupRestore:
            return loc.s("library.diff.restore.title")
        }
    }

    var sheetSubtitle: String {
        switch mode {
        case .conflictResolution(let versions):
            let sources = Array(Set(versions.map { $0.source.rawValue })).sorted().joined(separator: ", ")
            return loc.s("library.diff.conflict.subtitle", versions.count, sources)
        case .backupRestore(let backup):
            let date = DateFormatter.localizedString(from: backup.createdAt, dateStyle: .medium, timeStyle: .short)
            return loc.s("library.diff.restore.subtitle", date)
        }
    }

    init(
        mode: Mode,
        diff: LibraryDiff,
        onAction: @escaping (Action) -> Void,
        onDismiss: (((() -> Void)?) -> Void)? = nil
    ) {
        self.mode = mode
        self.diff = diff
        self.onAction = onAction
        self.onDismiss = onDismiss
        self.filterChipBar = AccessibleFilterChipBar<ChangeFilter>(
            accessibilityLabel: loc.s("library.diff.filter.accessibility")
        )
        super.init(nibName: nil, bundle: nil)
        configureFilterChipBar()
        rebuildRows()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewWillDisappear() {
        super.viewWillDisappear()
        finishCancelledIfNeeded()
    }

    override func loadView() {
        let root = DiffSheetRootView { [weak self] in
            self?.applyAppearanceColors()
        }

        let header = DevTypeTheme.makeLabel(
            sheetTitle,
            style: .title, weight: .bold,
            color: DevTypeTheme.textPrimary
        )
        header.translatesAutoresizingMaskIntoConstraints = false

        let summaryBadge = PillBadgeView(
            text: loc.s("library.diff.summary", diff.addedCount, diff.modifiedCount, diff.removedCount),
            tint: DevTypeTheme.textSecondary,
            style: .caption2, weight: .medium
        )
        summaryBadge.translatesAutoresizingMaskIntoConstraints = false

        let subtitleLabel = DevTypeTheme.makeLabel(
            sheetSubtitle,
            style: .callout,
            color: DevTypeTheme.textSecondary,
            wrapping: true
        )
        subtitleLabel.translatesAutoresizingMaskIntoConstraints = false

        toolbarBar.translatesAutoresizingMaskIntoConstraints = false
        buildFilterChips()
        filterScrollView.translatesAutoresizingMaskIntoConstraints = false
        filterScrollView.hasHorizontalScroller = true
        filterScrollView.hasVerticalScroller = false
        filterScrollView.autohidesScrollers = true
        filterScrollView.scrollerStyle = .overlay
        filterScrollView.borderType = .noBorder
        filterScrollView.drawsBackground = false
        filterScrollView.contentView.drawsBackground = false
        filterScrollView.horizontalScrollElasticity = .allowed
        filterScrollView.verticalScrollElasticity = .none
        filterScrollView.setContentHuggingPriority(.defaultLow, for: .horizontal)
        filterScrollView.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        filterScrollView.documentView = filterChipBar
        toolbarBar.addSubview(filterScrollView)

        // Backup restore gets a scope row (Selected Snippets | Full Library) above the filter chips,
        // with the bulk selection controls and the hidden-selection count trailing it.
        var scopeRowViews: (scope: NSSegmentedControl, bulkStack: NSStackView)?
        if isBackupRestoreMode {
            let scopeControl = DevTypeTheme.makeSegmentedControl(
                labels: [
                    loc.s("library.diff.restore.scope.selected"),
                    loc.s("library.diff.restore.scope.full")
                ],
                trackingMode: .selectOne,
                target: self,
                action: #selector(restoreScopeChanged(_:)),
                style: .callout,
                weight: .medium
            )
            scopeControl.selectedSegment = restoreScope.rawValue
            scopeControl.setAccessibilityLabel(loc.s("library.diff.restore.scope.accessibility"))
            scopeControl.translatesAutoresizingMaskIntoConstraints = false
            restoreScopeControl = scopeControl

            let hiddenLabel = DevTypeTheme.makeLabel(
                "",
                style: .caption, weight: .medium,
                color: DevTypeTheme.textSecondary
            )
            hiddenLabel.lineBreakMode = .byTruncatingTail
            hiddenLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            hiddenLabel.isHidden = true
            hiddenLabel.translatesAutoresizingMaskIntoConstraints = false
            hiddenSelectionLabel = hiddenLabel

            let selectAllBtn = CapsuleButton(
                title: loc.s("library.diff.restore.selectAll"),
                style: .secondary,
                target: self,
                action: #selector(selectAllTapped)
            )
            let clearSelectionBtn = CapsuleButton(
                title: loc.s("library.diff.restore.clearSelection"),
                style: .secondary,
                target: self,
                action: #selector(clearSelectionTapped)
            )
            selectAllButton = selectAllBtn
            clearSelectionButton = clearSelectionBtn

            let bulkStack = NSStackView(views: [hiddenLabel, selectAllBtn, clearSelectionBtn])
            bulkStack.orientation = .horizontal
            bulkStack.alignment = .centerY
            bulkStack.spacing = 6
            bulkStack.translatesAutoresizingMaskIntoConstraints = false

            toolbarBar.addSubview(scopeControl)
            toolbarBar.addSubview(bulkStack)
            scopeRowViews = (scopeControl, bulkStack)
        }

        let scroll = NSScrollView()
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        scroll.drawsBackground = false

        tableView.headerView = nil
        tableView.dtBindRowHeight(base: 54)
        tableView.intercellSpacing = NSSize(width: 0, height: 6)
        tableView.backgroundColor = .clear
        tableView.selectionHighlightStyle = isSelectiveRestoreEnabled ? .regular : .none
        tableView.dataSource = self
        tableView.delegate = self
        tableView.onToggleSelectedRow = { [weak self] in
            self?.toggleSelectedRow() ?? false
        }
        tableView.addTableColumn(NSTableColumn(identifier: NSUserInterfaceItemIdentifier("diffCol")))
        tableView.setAccessibilityLabel(sheetTitle)
        scroll.documentView = tableView

        emptyLabel.stringValue = loc.s("library.diff.empty")
        emptyLabel.dtBindFont(style: .body, weight: .medium)
        emptyLabel.textColor = DevTypeTheme.textTertiary
        emptyLabel.alignment = .center
        emptyLabel.translatesAutoresizingMaskIntoConstraints = false

        footerBar.translatesAutoresizingMaskIntoConstraints = false
        let footerRow = buildFooterButtons()
        footerBar.addSubview(footerRow)

        root.addSubview(header)
        root.addSubview(summaryBadge)
        root.addSubview(subtitleLabel)
        root.addSubview(topDivider)
        root.addSubview(toolbarBar)
        root.addSubview(bottomDivider)
        root.addSubview(scroll)
        root.addSubview(emptyLabel)
        root.addSubview(footerBar)

        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: root.topAnchor, constant: 18),
            header.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),

            summaryBadge.leadingAnchor.constraint(greaterThanOrEqualTo: header.trailingAnchor, constant: 12),
            summaryBadge.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),
            summaryBadge.centerYAnchor.constraint(equalTo: header.centerYAnchor),

            subtitleLabel.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 4),
            subtitleLabel.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            subtitleLabel.trailingAnchor.constraint(lessThanOrEqualTo: root.trailingAnchor, constant: -20),

            topDivider.topAnchor.constraint(equalTo: subtitleLabel.bottomAnchor, constant: 12),
            topDivider.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            topDivider.trailingAnchor.constraint(equalTo: root.trailingAnchor),

            toolbarBar.topAnchor.constraint(equalTo: topDivider.bottomAnchor),
            toolbarBar.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            toolbarBar.trailingAnchor.constraint(equalTo: root.trailingAnchor),

            filterScrollView.bottomAnchor.constraint(equalTo: toolbarBar.bottomAnchor),
            filterScrollView.leadingAnchor.constraint(equalTo: toolbarBar.leadingAnchor, constant: 20),
            filterScrollView.trailingAnchor.constraint(equalTo: toolbarBar.trailingAnchor, constant: -20),

            filterChipBar.leadingAnchor.constraint(equalTo: filterScrollView.contentView.leadingAnchor),
            filterChipBar.topAnchor.constraint(equalTo: filterScrollView.contentView.topAnchor),
            filterChipBar.heightAnchor.constraint(equalTo: filterScrollView.contentView.heightAnchor),

            bottomDivider.topAnchor.constraint(equalTo: toolbarBar.bottomAnchor),
            bottomDivider.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            bottomDivider.trailingAnchor.constraint(equalTo: root.trailingAnchor),

            scroll.topAnchor.constraint(equalTo: bottomDivider.bottomAnchor, constant: 10),
            scroll.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16),
            scroll.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -16),
            scroll.bottomAnchor.constraint(equalTo: footerBar.topAnchor, constant: -8),

            emptyLabel.centerXAnchor.constraint(equalTo: scroll.centerXAnchor),
            emptyLabel.centerYAnchor.constraint(equalTo: scroll.centerYAnchor),

            footerBar.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            footerBar.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            footerBar.bottomAnchor.constraint(equalTo: root.bottomAnchor),

            footerRow.leadingAnchor.constraint(equalTo: footerBar.leadingAnchor, constant: 20),
            footerRow.trailingAnchor.constraint(equalTo: footerBar.trailingAnchor, constant: -20),
            footerRow.topAnchor.constraint(equalTo: footerBar.topAnchor, constant: 10),
            footerRow.bottomAnchor.constraint(equalTo: footerBar.bottomAnchor, constant: -10)
        ])
        if let scopeRowViews {
            // Scope row on top; the horizontally scrolling filter chips keep their own text-scaled
            // row beneath it, so the toolbar grows to fit both.
            NSLayoutConstraint.activate([
                scopeRowViews.scope.topAnchor.constraint(equalTo: toolbarBar.topAnchor, constant: 10),
                scopeRowViews.scope.leadingAnchor.constraint(equalTo: toolbarBar.leadingAnchor, constant: 20),

                scopeRowViews.bulkStack.leadingAnchor.constraint(
                    greaterThanOrEqualTo: scopeRowViews.scope.trailingAnchor,
                    constant: 12
                ),
                scopeRowViews.bulkStack.trailingAnchor.constraint(equalTo: toolbarBar.trailingAnchor, constant: -20),
                scopeRowViews.bulkStack.centerYAnchor.constraint(equalTo: scopeRowViews.scope.centerYAnchor),

                filterScrollView.topAnchor.constraint(equalTo: scopeRowViews.scope.bottomAnchor, constant: 4)
            ])
            _ = filterScrollView.dtBindHeight(base: 44)
        } else {
            // Toolbar grows with the text-size setting.
            filterScrollView.topAnchor.constraint(equalTo: toolbarBar.topAnchor).isActive = true
            _ = toolbarBar.dtBindHeight(base: 44)
        }
        // Footer height adapts from AdaptiveButtonBar.

        view = root
        syncFilterUI()
        applyAppearanceColors()
    }

    private func configureFilterChipBar() {
        filterChipBar.announcementFormatter = { [weak self] item in
            guard let self else { return "" }
            return self.loc.p(
                "library.diff.filter.announcement",
                count: item.count,
                self.filterLabel(for: item.filter),
                item.count
            )
        }
        filterChipBar.onSelect = { [weak self] filter in
            self?.applySelectedFilter(filter)
        }
    }

    private func filterLabel(for filter: ChangeFilter) -> String {
        switch filter {
        case .all: return loc.s("library.diff.filter.all")
        case .added: return loc.s("library.diff.filter.added")
        case .modified: return loc.s("library.diff.filter.modified")
        case .removed: return loc.s("library.diff.filter.removed")
        }
    }

    private func buildFilterChips() {
        let specs: [(ChangeFilter, Int)] = [
            (.all, diff.totalChangeCount),
            (.added, diff.addedCount),
            (.modified, diff.modifiedCount),
            (.removed, diff.removedCount)
        ]
        let items = specs.map { filter, count -> AccessibleFilterChipBar<ChangeFilter>.Item in
            let label = filterLabel(for: filter)
            let title = "\(label) (\(count))"
            return AccessibleFilterChipBar<ChangeFilter>.Item(
                filter: filter,
                title: title,
                count: count,
                accessibilityLabel: title,
                minWidth: 64
            )
        }
        filterChipBar.setItems(items, selected: activeFilter)
    }

    private func buildFooterButtons() -> AdaptiveButtonBar {
        actionButtons.removeAll()
        footerButtonBar = nil
        primaryRestoreButton = nil
        let cancelBtn = CapsuleButton(
            title: loc.s("common.cancel"),
            style: .secondary,
            target: self,
            action: #selector(cancelTapped)
        )
        cancelBtn.keyEquivalent = "\u{1b}"
        actionButtons.append(cancelBtn)

        switch mode {
        case .conflictResolution:
            let keepLocalBtn = CapsuleButton(
                title: loc.s("library.conflict.keepLocal"),
                style: .secondary,
                target: self,
                action: #selector(keepLocalTapped)
            )
            let keepRemoteBtn = CapsuleButton(
                title: loc.s("library.conflict.keepRemote"),
                style: .secondary,
                target: self,
                action: #selector(keepRemoteTapped)
            )
            let mergeBtn = CapsuleButton(
                title: loc.s("library.conflict.merge"),
                style: .primary,
                target: self,
                action: #selector(mergeTapped)
            )
            mergeBtn.keyEquivalent = "\r"
            actionButtons.append(contentsOf: [keepLocalBtn, keepRemoteBtn, mergeBtn])

        case .backupRestore:
            // One primary commit action whose meaning follows the restore scope.
            let primaryBtn = CapsuleButton(
                title: loc.s("library.diff.restore.selected"),
                style: .primary,
                target: self,
                action: #selector(primaryRestoreTapped)
            )
            primaryBtn.keyEquivalent = "\r"
            primaryRestoreButton = primaryBtn
            actionButtons.append(primaryBtn)
        }

        let bar = AdaptiveButtonBar(
            trailingButtons: actionButtons,
            horizontalSpacing: 8,
            rowSpacing: 8
        )
        footerButtonBar = bar
        return bar
    }

    func selectFilter(_ filter: ChangeFilter) {
        activeFilter = filter
        filterChipBar.select(filter, announce: true)
        rebuildRows()
        syncFilterUI()
    }

    private func applySelectedFilter(_ filter: ChangeFilter) {
        activeFilter = filter
        rebuildRows()
        syncFilterUI()
    }

    var visibleChangeCount: Int {
        rows.reduce(0) { partial, row in
            if case .snippetChange = row { return partial + 1 }
            return partial
        }
    }

    var visibleSnippetIDs: Set<UUID> {
        var ids = Set<UUID>()
        for row in rows {
            if case .snippetChange(let change) = row {
                ids.insert(change.snippetID)
            }
        }
        return ids
    }

    var hiddenSelectedCount: Int {
        selectedSnippetIDs.subtracting(visibleSnippetIDs).count
    }

    func selectRestoreScope(_ scope: RestoreScope) {
        guard isBackupRestoreMode, restoreScope != scope else { return }
        let focusedWasSelectionControl = isViewLoaded && (
            rowSelectionControls.values.contains { $0 === view.window?.firstResponder }
                || selectAllButton === view.window?.firstResponder
                || clearSelectionButton === view.window?.firstResponder
        )
        restoreScope = scope
        restoreScopeControl?.selectedSegment = scope.rawValue
        // Row highlighting only marks a toggle target, so it follows the selective scope.
        tableView.selectionHighlightStyle = isSelectiveRestoreEnabled ? .regular : .none
        updateRestoreActionUI()
        reloadTableAndLoop()
        if focusedWasSelectionControl && scope == .fullLibrary {
            view.window?.makeFirstResponder(restoreScopeControl ?? tableView)
        }
    }

    @objc private func restoreScopeChanged(_ sender: NSSegmentedControl) {
        guard let scope = RestoreScope(rawValue: sender.selectedSegment) else { return }
        selectRestoreScope(scope)
    }

    private func rebuildRows() {
        var next: [Row] = []
        for group in diff.groups {
            let matching = group.changes.filter { change in
                switch activeFilter {
                case .all: return true
                case .added: return change.kind == .added
                case .modified: return change.kind == .modified
                case .removed: return change.kind == .removed
                }
            }
            guard !matching.isEmpty else { continue }
            next.append(.groupHeader(name: group.groupName, snippetIDs: matching.map(\.snippetID)))
            for change in matching {
                next.append(.snippetChange(change))
            }
        }
        rows = next
    }

    func toggleSnippetSelection(_ snippetID: UUID) {
        guard isSelectiveRestoreEnabled else { return }
        if selectedSnippetIDs.contains(snippetID) {
            selectedSnippetIDs.remove(snippetID)
        } else {
            selectedSnippetIDs.insert(snippetID)
        }
        syncSelectionUI(affecting: [snippetID])
        announceSelectionCount()
    }

    func toggleGroupSelection(named groupName: String) {
        guard isSelectiveRestoreEnabled else { return }
        let visibleIDs: [UUID] = rows.compactMap { row -> [UUID]? in
            guard case .groupHeader(let name, let snippetIDs) = row, name == groupName else { return nil }
            return snippetIDs
        }.first ?? diff.groups.first(where: { $0.groupName == groupName })?.changes.map(\.snippetID) ?? []
        guard !visibleIDs.isEmpty else { return }
        toggleGroupSelection(snippetIDs: visibleIDs)
    }

    /// The header checkbox toggles exactly the snippet IDs its row was built from, so two
    /// headers can never act on each other's rows through a shared name.
    func toggleGroupSelection(snippetIDs: [UUID]) {
        guard isSelectiveRestoreEnabled, !snippetIDs.isEmpty else { return }
        let groupSet = Set(snippetIDs)
        if groupSet.isSubset(of: selectedSnippetIDs) {
            selectedSnippetIDs.subtract(groupSet)
        } else {
            selectedSnippetIDs.formUnion(groupSet)
        }
        syncSelectionUI(affecting: groupSet)
        announceSelectionCount()
    }

    @discardableResult
    func toggleRow(at row: Int) -> Bool {
        guard isSelectiveRestoreEnabled, rows.indices.contains(row) else { return false }
        switch rows[row] {
        case .groupHeader(_, let snippetIDs):
            toggleGroupSelection(snippetIDs: snippetIDs)
            return true
        case .snippetChange(let change):
            toggleSnippetSelection(change.snippetID)
            return true
        }
    }

    private func toggleSelectedRow() -> Bool {
        toggleRow(at: tableView.selectedRow)
    }

    private func announceSelectionCount() {
        let count = selectedSnippetIDs.count
        let message = loc.p("library.diff.selection.announcement", count: count, count)
        DevTypeAccessibility.announce(message)
    }

    private func updateRestoreActionUI() {
        guard isBackupRestoreMode else { return }
        let isSelective = (restoreScope == .selectedSnippets)
        let hasSelection = !selectedSnippetIDs.isEmpty

        if let button = primaryRestoreButton {
            if isSelective {
                button.isEnabled = hasSelection
                button.title = hasSelection
                    ? loc.s("library.diff.restore.selected.count", selectedSnippetIDs.count)
                    : loc.s("library.diff.restore.selected")
            } else {
                button.isEnabled = true
                button.title = loc.s("library.diff.restore.full")
            }
        }

        let visibleIDs = visibleSnippetIDs
        let visibleCount = visibleIDs.count
        if let selectAllButton {
            selectAllButton.isHidden = !isSelective
            selectAllButton.isEnabled = isSelective && !visibleIDs.isEmpty && !visibleIDs.isSubset(of: selectedSnippetIDs)
            selectAllButton.setAccessibilityLabel(
                loc.p("library.diff.selection.selectAll.accessibility", count: visibleCount, visibleCount)
            )
        }
        if let clearSelectionButton {
            clearSelectionButton.isHidden = !isSelective
            clearSelectionButton.isEnabled = isSelective && hasSelection
            clearSelectionButton.setAccessibilityLabel(
                hasSelection
                    ? loc.p(
                        "library.diff.selection.clear.accessibility",
                        count: selectedSnippetIDs.count,
                        selectedSnippetIDs.count
                    )
                    : loc.s("library.diff.restore.clearSelection")
            )
        }
        if let hiddenSelectionLabel {
            let hiddenCount = hiddenSelectedCount
            if isSelective && hiddenCount > 0 {
                hiddenSelectionLabel.stringValue = loc.p(
                    "library.diff.restore.hiddenSelection",
                    count: hiddenCount,
                    hiddenCount
                )
                hiddenSelectionLabel.setAccessibilityLabel(
                    loc.p("library.diff.selection.hidden.accessibility", count: hiddenCount, hiddenCount)
                )
                hiddenSelectionLabel.isHidden = false
            } else {
                hiddenSelectionLabel.stringValue = ""
                hiddenSelectionLabel.setAccessibilityLabel("")
                hiddenSelectionLabel.isHidden = true
            }
        }
        // The count suffix changes the button width, so the adaptive footer may need to re-wrap.
        footerButtonBar?.invalidateLayout()
    }

    private func reloadTableAndLoop() {
        rowSelectionControls.removeAll()
        rowSelectionHandlers.removeAll()
        tableView.reloadData()
        // Row views are made during layout; build the loop once they exist.
        tableView.layoutSubtreeIfNeeded()
        rebuildKeyViewLoop()
    }

    /// A checkbox toggle reloads only the rows whose state it changed (those snippets and their
    /// group headers), keeps keyboard focus on the replaced checkbox, and then rebuilds the loop.
    private func syncSelectionUI(affecting snippetIDs: Set<UUID>) {
        updateRestoreActionUI()
        var affectedRows = IndexSet()
        for (index, row) in rows.enumerated() {
            switch row {
            case .snippetChange(let change) where snippetIDs.contains(change.snippetID):
                affectedRows.insert(index)
            case .groupHeader(_, let ids) where !snippetIDs.isDisjoint(with: ids):
                affectedRows.insert(index)
            default:
                break
            }
        }
        guard !affectedRows.isEmpty else {
            rebuildKeyViewLoop()
            return
        }
        let focusedRow = rowSelectionControls.first { _, control in
            control.window?.firstResponder === control
        }?.key
        let columns = IndexSet(integersIn: 0..<max(tableView.numberOfColumns, 1))
        tableView.reloadData(forRowIndexes: affectedRows, columnIndexes: columns)
        tableView.layoutSubtreeIfNeeded()
        rebuildKeyViewLoop()
        if let focusedRow, let replacement = rowSelectionControls[focusedRow] {
            replacement.window?.makeFirstResponder(replacement)
        }
    }

    private func registerSelectionControl(_ checkbox: NSButton, row: Int, handler: @escaping () -> Void) {
        if let previous = rowSelectionControls[row] {
            rowSelectionHandlers.removeValue(forKey: ObjectIdentifier(previous))
        }
        rowSelectionControls[row] = checkbox
        rowSelectionHandlers[ObjectIdentifier(checkbox)] = handler
    }

    private func syncFilterUI() {
        emptyLabel.isHidden = !rows.isEmpty
        updateRestoreActionUI()
        reloadTableAndLoop()
    }

    func focusInitialControl() {
        view.window?.makeFirstResponder(tableView)
    }

    func configureSheetWindow(_ sheetWindow: ModalSheetWindow) {
        // Plain Return and Command+Return both go through `submitFromKeyboard()`, so Return never
        // replaces the full library from the selective scope and does nothing with zero checked.
        var keyboardPolicy = ModalSheetKeyboardPolicy.form
        keyboardPolicy.returnBehavior = .paletteCommit
        sheetWindow.keyboardPolicy = keyboardPolicy
        sheetWindow.cancelHandler = { [weak self] in
            self?.cancelTapped()
        }
        sheetWindow.submitHandler = { [weak self] in
            self?.submitFromKeyboard()
        }
    }

    @discardableResult
    func rebuildKeyViewLoop(in window: NSWindow? = nil) -> [NSView] {
        let targetWindow = window ?? (isViewLoaded ? view.window : nil)
        let footerButtons = footerButtonBar?.arrangedButtons ?? actionButtons
        let scopeControls: [NSView] = restoreScopeControl.map { [$0] } ?? []
        let bulkControls: [NSView] = [selectAllButton, clearSelectionButton]
            .compactMap { $0 }
            .filter { !$0.isHidden }
        // Row checkboxes stay out of the loop: the table toggles its selected row with Space.
        return keyViewLoopCoordinator.update(
            sections: [
                scopeControls,
                bulkControls,
                filterChipBar.chipButtons,
                [tableView],
                footerButtons
            ],
            in: targetWindow,
            preferredInitialFirstResponder: tableView
        )
    }

    private func applyAppearanceColors() {
        reloadTableAndLoop()
    }

    // MARK: - Actions

    @objc func primaryRestoreTapped() {
        guard isBackupRestoreMode else { return }
        switch restoreScope {
        case .selectedSnippets:
            restoreSelectedTapped()
        case .fullLibrary:
            confirmFullRestore()
        }
    }

    func submitFromKeyboard() {
        switch mode {
        case .conflictResolution:
            mergeTapped()
        case .backupRestore:
            primaryRestoreTapped()
        }
    }

    @objc func selectAllTapped() {
        guard isSelectiveRestoreEnabled else { return }
        let visibleIDs = visibleSnippetIDs
        let added = visibleIDs.subtracting(selectedSnippetIDs)
        guard !added.isEmpty else { return }
        selectedSnippetIDs.formUnion(added)
        syncSelectionUI(affecting: added)
    }

    @objc func clearSelectionTapped() {
        guard isSelectiveRestoreEnabled, !selectedSnippetIDs.isEmpty else { return }
        let cleared = selectedSnippetIDs
        selectedSnippetIDs.removeAll()
        syncSelectionUI(affecting: cleared)
    }

    private func confirmFullRestore() {
        guard case .backupRestore(let backup) = mode, !didFinish, !isConfirmingFullRestore else { return }
        isConfirmingFullRestore = true
        let date = DateFormatter.localizedString(from: backup.createdAt, dateStyle: .medium, timeStyle: .short)
        DevTypeAlert.confirm(
            title: loc.s("library.diff.restore.full.confirm.title"),
            message: loc.s("library.diff.restore.full.confirm.message", date),
            confirmTitle: loc.s("library.diff.restore.full.confirm.action"),
            destructive: true,
            style: .warning,
            window: isViewLoaded ? view.window : nil,
            onCancel: { [weak self] in
                self?.isConfirmingFullRestore = false
            },
            onConfirm: { [weak self] in
                guard let self else { return }
                self.isConfirmingFullRestore = false
                self.restoreTapped()
            }
        )
    }

    @objc func cancelTapped() {
        complete(with: .cancel)
    }

    @objc func keepLocalTapped() {
        complete(with: .keepLocal)
    }

    @objc func keepRemoteTapped() {
        complete(with: .keepRemote)
    }

    @objc func mergeTapped() {
        complete(with: .merge)
    }

    @objc func restoreTapped() {
        complete(with: .restore)
    }

    @objc func restoreSelectedTapped() {
        guard !selectedSnippetIDs.isEmpty else { return }
        complete(with: .restoreSelected(selectedSnippetIDs))
    }

    @objc private func rowSelectionCheckboxTapped(_ sender: NSButton) {
        rowSelectionHandlers[ObjectIdentifier(sender)]?()
    }

    private func complete(with action: Action) {
        guard !didFinish else { return }
        didFinish = true
        if let onDismiss {
            onDismiss { [onAction] in
                onAction(action)
            }
        } else {
            closeSheet()
            onAction(action)
        }
    }

    private func finishCancelledIfNeeded() {
        guard !didFinish else { return }
        didFinish = true
        onAction(.cancel)
    }

    private func closeSheet() {
        if let window = view.window, let sheetParent = window.sheetParent {
            sheetParent.endSheet(window)
        } else {
            view.window?.close()
        }
    }

    // MARK: - NSTableViewDataSource / NSTableViewDelegate

    func numberOfRows(in tableView: NSTableView) -> Int {
        rows.count
    }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        let snapshot = ThemeEngine.shared.snapshot
        guard rows.indices.contains(row) else { return snapshot.rowHeight(base: 54) }
        switch rows[row] {
        case .groupHeader: return snapshot.rowHeight(base: 28)
        case .snippetChange: return snapshot.rowHeight(base: 58)
        }
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard rows.indices.contains(row) else { return nil }
        switch rows[row] {
        case .groupHeader(let name, let snippetIDs):
            let count = snippetIDs.count
            let container = NSView()
            let label = DevTypeTheme.makeLabel(
                "\(name) (\(count))",
                style: .caption, weight: .bold,
                color: DevTypeTheme.textSecondary
            )
            label.translatesAutoresizingMaskIntoConstraints = false
            container.addSubview(label)

            var interactiveChildren: [NSView] = []
            if isSelectiveRestoreEnabled {
                let checkbox = DevTypeTheme.makeButton(
                    checkboxWithTitle: "",
                    target: self,
                    action: #selector(rowSelectionCheckboxTapped(_:))
                )
                checkbox.allowsMixedState = true
                let selectedInGroup = snippetIDs.filter { selectedSnippetIDs.contains($0) }
                if selectedInGroup.isEmpty {
                    checkbox.state = .off
                } else if selectedInGroup.count == snippetIDs.count {
                    checkbox.state = .on
                } else {
                    checkbox.state = .mixed
                }
                checkbox.setAccessibilityLabel(loc.s("library.diff.selectGroup.accessibility", name))
                checkbox.translatesAutoresizingMaskIntoConstraints = false
                container.addSubview(checkbox)
                registerSelectionControl(checkbox, row: row) { [weak self] in
                    self?.toggleGroupSelection(snippetIDs: snippetIDs)
                }
                interactiveChildren = [checkbox]

                NSLayoutConstraint.activate([
                    checkbox.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 6),
                    checkbox.centerYAnchor.constraint(equalTo: container.centerYAnchor),
                    label.leadingAnchor.constraint(equalTo: checkbox.trailingAnchor, constant: 6),
                    label.centerYAnchor.constraint(equalTo: container.centerYAnchor)
                ])
            } else {
                NSLayoutConstraint.activate([
                    label.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 6),
                    label.centerYAnchor.constraint(equalTo: container.centerYAnchor)
                ])
            }

            container.dtApplyRowAccessibility(
                RowAccessibilityDescriptor(
                    role: isSelectiveRestoreEnabled ? .row : .staticText,
                    label: loc.p("library.diff.row.groupHeader", count: count, name, count),
                    interactiveChildren: interactiveChildren
                )
            )
            return container

        case .snippetChange(let change):
            return makeChangeCell(for: change, row: row)
        }
    }

    private func makeChangeCell(for change: LibraryDiff.SnippetChange, row: Int) -> NSView {
        let card = ThemedSurfaceView(
            background: { DevTypeTheme.cardBackground },
            border: { DevTypeTheme.hairline },
            borderWidth: 1,
            cornerRadius: DevTypeTheme.Radius.control
        )

        let badgeColor: NSColor
        let badgeText: String
        switch change.kind {
        case .added:
            badgeColor = DevTypeTheme.statusGreen
            badgeText = loc.s("library.diff.filter.added")
        case .modified:
            badgeColor = DevTypeTheme.statusOrange
            badgeText = loc.s("library.diff.filter.modified")
        case .removed:
            badgeColor = NSColor.systemRed
            badgeText = loc.s("library.diff.filter.removed")
        }

        let badge = PillBadgeView(text: badgeText, tint: badgeColor, style: .caption2, weight: .semibold)
        badge.translatesAutoresizingMaskIntoConstraints = false

        let headingText = change.triggerKeyword.isEmpty
            ? change.snippetTitle
            : "\(change.triggerKeyword) — \(change.snippetTitle)"
        let titleLabel = DevTypeTheme.makeLabel(
            headingText,
            style: .callout, weight: .semibold,
            color: DevTypeTheme.textPrimary
        )
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.translatesAutoresizingMaskIntoConstraints = false

        let detailText: String
        switch change.kind {
        case .added:
            detailText = "+ \(change.afterSummary ?? "")"
        case .removed:
            detailText = "− \(change.beforeSummary ?? "")"
        case .modified:
            detailText = "\(change.beforeSummary ?? "") → \(change.afterSummary ?? "")"
        }
        let detailLabel = DevTypeTheme.makeLabel(
            detailText,
            style: .caption,
            color: DevTypeTheme.textSecondary
        )
        detailLabel.lineBreakMode = .byTruncatingTail
        detailLabel.translatesAutoresizingMaskIntoConstraints = false

        card.addSubview(badge)
        card.addSubview(titleLabel)
        card.addSubview(detailLabel)

        var interactiveChildren: [NSView] = []
        if isSelectiveRestoreEnabled {
            let checkbox = DevTypeTheme.makeButton(
                checkboxWithTitle: "",
                target: self,
                action: #selector(rowSelectionCheckboxTapped(_:))
            )
            checkbox.state = selectedSnippetIDs.contains(change.snippetID) ? .on : .off
            checkbox.setAccessibilityLabel(loc.s("library.diff.selectSnippet.accessibility", headingText))
            checkbox.translatesAutoresizingMaskIntoConstraints = false
            card.addSubview(checkbox)
            registerSelectionControl(checkbox, row: row) { [weak self] in
                self?.toggleSnippetSelection(change.snippetID)
            }
            interactiveChildren = [checkbox]

            NSLayoutConstraint.activate([
                checkbox.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 10),
                checkbox.centerYAnchor.constraint(equalTo: card.centerYAnchor),
                badge.leadingAnchor.constraint(equalTo: checkbox.trailingAnchor, constant: 8)
            ])
        } else {
            NSLayoutConstraint.activate([
                badge.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 10)
            ])
        }

        NSLayoutConstraint.activate([
            badge.centerYAnchor.constraint(equalTo: card.centerYAnchor),

            titleLabel.topAnchor.constraint(equalTo: card.topAnchor, constant: 8),
            titleLabel.leadingAnchor.constraint(equalTo: badge.trailingAnchor, constant: 10),
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: card.trailingAnchor, constant: -10),

            detailLabel.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 3),
            detailLabel.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
            detailLabel.trailingAnchor.constraint(lessThanOrEqualTo: card.trailingAnchor, constant: -10)
        ])
        card.dtApplyRowAccessibility(
            RowAccessibilityDescriptor(
                role: .row,
                label: "\(badgeText), \(headingText)",
                value: detailText,
                interactiveChildren: interactiveChildren
            )
        )
        return card
    }
}

private final class DiffSheetRootView: ThemedSurfaceView {
    private let onAppearanceChange: () -> Void

    init(onAppearanceChange: @escaping () -> Void) {
        self.onAppearanceChange = onAppearanceChange
        // A subclass must chain to the designated init; the background convenience init is
        // not inheritable from here (it compiled but left an undefined symbol at link time).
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

/// Keyboard-aware table for diff review rows: in backup restore mode, unmodified Space or
/// Return toggles the currently selected group header or snippet row.
final class LibraryDiffTableView: NSTableView {
    var onToggleSelectedRow: (() -> Bool)?

    override func keyDown(with event: NSEvent) {
        guard KeyboardNavigation.hasNoChordModifiers(event) else {
            super.keyDown(with: event)
            return
        }
        if KeyboardNavigation.isSpaceKey(event) || KeyboardNavigation.isConfirmKey(event),
           onToggleSelectedRow?() == true {
            return
        }
        super.keyDown(with: event)
    }
}
