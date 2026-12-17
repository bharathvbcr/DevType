import AppKit
import ExpanderEngine

/// Shared resizable AppKit diff review sheet for previewing per-group and per-snippet
/// changes before resolving a sync conflict (Keep Local / Keep Remote / Merge) or
/// restoring a backup snapshot.
final class LibraryDiffReviewSheet: NSViewController, NSTableViewDataSource, NSTableViewDelegate {
    enum Mode {
        case conflictResolution(
            versions: [SnippetStore.ConflictVersion],
            mergeResult: LibraryDiff.ThreeWayMergeResult? = nil
        )
        case backupRestore(backup: SnippetStore.LibraryBackup)
    }

    enum Action: Equatable {
        case keepLocal
        case keepRemote
        case merge
        case resolveSelective([UUID: LibraryDiff.ConflictResolutionChoice])
        case restore
        case restoreSelected(Set<UUID>)
        case cancel
    }

    enum ChangeFilter: Int, CaseIterable {
        case all = 0
        case added = 1
        case modified = 2
        case removed = 3
        case conflicts = 4
        case autoMerged = 5
    }

    private enum Row {
        case groupHeader(name: String, snippetIDs: [UUID])
        case snippetChange(LibraryDiff.SnippetChange)
        case conflictItem(LibraryDiff.ThreeWaySnippetItem)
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
        sheetWindow.keyboardPolicy = .form
        let title = vc.sheetTitle
        sheetWindow.title = title
        sheetWindow.styleMask = [.titled, .closable, .resizable]
        sheetWindow.setContentSize(NSSize(width: 700, height: 520))
        sheetWindow.minSize = NSSize(width: 560, height: 420)
        DevTypeTheme.styleWindow(sheetWindow, title: title)
        sheetWindow.cancelHandler = { [weak vc] in
            vc?.cancelTapped()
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

    let mode: Mode
    let diff: LibraryDiff
    private let onAction: (Action) -> Void
    private let onDismiss: (((() -> Void)?) -> Void)?
    private let loc = LocalizationManager.shared

    private(set) var activeFilter: ChangeFilter = .all
    private(set) var selectedSnippetIDs: Set<UUID> = []
    private(set) var conflictChoices: [UUID: LibraryDiff.ConflictResolutionChoice] = [:]
    private var rows: [Row] = []
    let filterChipBar: AccessibleFilterChipBar<ChangeFilter>
    let tableView = NSTableView()
    private let emptyLabel = NSTextField(labelWithString: "")
    private let topDivider = DevTypeTheme.makeHairline()
    private let bottomDivider = DevTypeTheme.makeHairline()
    private let toolbarBar = ThemedSurfaceView(background: { DevTypeTheme.cardBackground })
    private let footerBar = ThemedSurfaceView(background: { DevTypeTheme.cardBackground })
    private var actionButtons: [CapsuleButton] = []
    private(set) var restoreSelectedButton: CapsuleButton?
    private(set) var applyResolutionButton: CapsuleButton?
    /// Selection checkbox per table row. Keyed by row so reloading one row replaces its control
    /// instead of appending a second one.
    private var rowSelectionControls: [Int: NSButton] = [:]
    private var rowSelectionHandlers: [ObjectIdentifier: () -> Void] = [:]
    /// Per-snippet Local / Remote / Keep Both segmented control per conflict table row.
    private var rowConflictControls: [Int: NSSegmentedControl] = [:]
    private var rowConflictHandlers: [ObjectIdentifier: (LibraryDiff.ConflictResolutionChoice) -> Void] = [:]
    private let keyViewLoopCoordinator = KeyViewLoopCoordinator()
    private var didFinish = false

    private var threeWayMergeResult: LibraryDiff.ThreeWayMergeResult? {
        if case .conflictResolution(_, let mergeResult) = mode {
            return mergeResult
        }
        return nil
    }

    private var isSelectiveRestoreEnabled: Bool {
        if case .backupRestore = mode { return true }
        return false
    }

    private var isSelectiveConflictEnabled: Bool {
        threeWayMergeResult != nil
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
        case .conflictResolution(let versions, let mergeResult):
            let sources = Array(Set(versions.map { $0.source.rawValue })).sorted().joined(separator: ", ")
            let base = loc.s("library.diff.conflict.subtitle", versions.count, sources)
            if let mergeResult, !mergeResult.hasBaseSnapshot {
                return "\(base) \(loc.s("library.diff.conflict.twoWayNotice"))"
            }
            return base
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
        if let mergeResult = threeWayMergeResult {
            let defaultChoice: LibraryDiff.ConflictResolutionChoice = mergeResult.hasBaseSnapshot ? .local : .keepBoth
            for item in mergeResult.conflicts {
                conflictChoices[item.snippetID] = defaultChoice
            }
        }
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

        let summaryText: String
        if let mergeResult = threeWayMergeResult {
            summaryText = loc.s(
                "library.diff.conflict.summary",
                mergeResult.conflictCount,
                mergeResult.autoMergedCount
            )
        } else {
            summaryText = loc.s("library.diff.summary", diff.addedCount, diff.modifiedCount, diff.removedCount)
        }
        let summaryBadge = PillBadgeView(
            text: summaryText,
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
        toolbarBar.addSubview(filterChipBar)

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
        tableView.selectionHighlightStyle = .none
        tableView.dataSource = self
        tableView.delegate = self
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

            filterChipBar.leadingAnchor.constraint(equalTo: toolbarBar.leadingAnchor, constant: 20),
            filterChipBar.centerYAnchor.constraint(equalTo: toolbarBar.centerYAnchor),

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

            footerRow.trailingAnchor.constraint(equalTo: footerBar.trailingAnchor, constant: -20),
            footerRow.centerYAnchor.constraint(equalTo: footerBar.centerYAnchor)
        ])
        // Bars grow with the text-size setting, like every other sheet's chrome.
        _ = toolbarBar.dtBindHeight(base: 44)
        _ = footerBar.dtBindHeight(base: 52)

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
        case .conflicts: return loc.s("library.diff.filter.conflicts")
        case .autoMerged: return loc.s("library.diff.filter.autoMerged")
        }
    }

    private func buildFilterChips() {
        let specs: [(ChangeFilter, Int)]
        if let mergeResult = threeWayMergeResult {
            specs = [
                (.all, mergeResult.items.count),
                (.conflicts, mergeResult.conflictCount),
                (.autoMerged, mergeResult.autoMergedCount)
            ]
        } else {
            specs = [
                (.all, diff.totalChangeCount),
                (.added, diff.addedCount),
                (.modified, diff.modifiedCount),
                (.removed, diff.removedCount)
            ]
        }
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

    private func buildFooterButtons() -> NSStackView {
        actionButtons.removeAll()
        restoreSelectedButton = nil
        applyResolutionButton = nil
        let cancelBtn = CapsuleButton(
            title: loc.s("common.cancel"),
            style: .secondary,
            target: self,
            action: #selector(cancelTapped)
        )
        cancelBtn.keyEquivalent = "\u{1b}"
        actionButtons.append(cancelBtn)

        switch mode {
        case .conflictResolution(_, let mergeResult):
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
            if mergeResult != nil {
                let applyBtn = CapsuleButton(
                    title: loc.s("library.diff.conflict.applyResolution"),
                    style: .primary,
                    target: self,
                    action: #selector(applyResolutionTapped)
                )
                applyBtn.keyEquivalent = "\r"
                applyResolutionButton = applyBtn
                actionButtons.append(contentsOf: [keepLocalBtn, keepRemoteBtn, applyBtn])
            } else {
                let mergeBtn = CapsuleButton(
                    title: loc.s("library.conflict.merge"),
                    style: .primary,
                    target: self,
                    action: #selector(mergeTapped)
                )
                mergeBtn.keyEquivalent = "\r"
                actionButtons.append(contentsOf: [keepLocalBtn, keepRemoteBtn, mergeBtn])
            }

        case .backupRestore:
            let restoreSelectedBtn = CapsuleButton(
                title: loc.s("library.diff.restore.selected"),
                style: .secondary,
                target: self,
                action: #selector(restoreSelectedTapped)
            )
            restoreSelectedBtn.isEnabled = !selectedSnippetIDs.isEmpty
            restoreSelectedButton = restoreSelectedBtn

            let restoreBtn = CapsuleButton(
                title: loc.s("prefs.snippets.restore.confirm"),
                style: .primary,
                target: self,
                action: #selector(restoreTapped)
            )
            restoreBtn.keyEquivalent = "\r"
            actionButtons.append(contentsOf: [restoreSelectedBtn, restoreBtn])
        }

        let stack = NSStackView(views: actionButtons)
        stack.orientation = .horizontal
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        return stack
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
            switch row {
            case .snippetChange, .conflictItem: return partial + 1
            case .groupHeader: return partial
            }
        }
    }

    private func rebuildRows() {
        var next: [Row] = []
        if let mergeResult = threeWayMergeResult {
            var orderedGroups: [String] = []
            var seen = Set<String>()
            var itemsByGroup: [String: [LibraryDiff.ThreeWaySnippetItem]] = [:]
            for item in mergeResult.items {
                let matches: Bool
                switch activeFilter {
                case .all: matches = true
                case .conflicts: matches = item.isConflict
                case .autoMerged: matches = item.isAutoMerged
                case .added: matches = item.kind == .added
                case .modified: matches = item.kind == .modified
                case .removed: matches = item.kind == .removed
                }
                guard matches else { continue }
                if seen.insert(item.groupName).inserted {
                    orderedGroups.append(item.groupName)
                }
                itemsByGroup[item.groupName, default: []].append(item)
            }
            for groupName in orderedGroups {
                guard let groupItems = itemsByGroup[groupName], !groupItems.isEmpty else { continue }
                next.append(.groupHeader(name: groupName, snippetIDs: groupItems.map(\.snippetID)))
                for item in groupItems {
                    next.append(.conflictItem(item))
                }
            }
            rows = next
            return
        }

        for group in diff.groups {
            let matching = group.changes.filter { change in
                switch activeFilter {
                case .all: return true
                case .added: return change.kind == .added
                case .modified: return change.kind == .modified
                case .removed: return change.kind == .removed
                case .conflicts, .autoMerged: return true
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

    func setConflictChoice(_ choice: LibraryDiff.ConflictResolutionChoice, for snippetID: UUID) {
        guard isSelectiveConflictEnabled else { return }
        conflictChoices[snippetID] = choice
        if let rowIndex = rows.firstIndex(where: { row in
            if case .conflictItem(let item) = row { return item.snippetID == snippetID }
            return false
        }), let control = rowConflictControls[rowIndex] {
            control.selectedSegment = Self.segmentIndex(for: choice)
        }
    }

    func toggleSnippetSelection(_ snippetID: UUID) {
        guard isSelectiveRestoreEnabled else { return }
        if selectedSnippetIDs.contains(snippetID) {
            selectedSnippetIDs.remove(snippetID)
        } else {
            selectedSnippetIDs.insert(snippetID)
        }
        syncSelectionUI(affecting: [snippetID])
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
    }

    private func updateRestoreSelectedButtonState() {
        guard let button = restoreSelectedButton else { return }
        button.isEnabled = !selectedSnippetIDs.isEmpty
        button.title = selectedSnippetIDs.isEmpty
            ? loc.s("library.diff.restore.selected")
            : loc.s("library.diff.restore.selected.count", selectedSnippetIDs.count)
    }

    private func reloadTableAndLoop() {
        rowSelectionControls.removeAll()
        rowSelectionHandlers.removeAll()
        rowConflictControls.removeAll()
        rowConflictHandlers.removeAll()
        tableView.reloadData()
        // Row views are made during layout; build the loop once they exist.
        tableView.layoutSubtreeIfNeeded()
        rebuildKeyViewLoop()
    }

    /// A checkbox toggle reloads only the rows whose state it changed (those snippets and their
    /// group headers), keeps keyboard focus on the replaced checkbox, and then rebuilds the loop.
    private func syncSelectionUI(affecting snippetIDs: Set<UUID>) {
        updateRestoreSelectedButtonState()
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
        guard !affectedRows.isEmpty else { return }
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

    private func registerConflictControl(
        _ control: NSSegmentedControl,
        row: Int,
        handler: @escaping (LibraryDiff.ConflictResolutionChoice) -> Void
    ) {
        if let previous = rowConflictControls[row] {
            rowConflictHandlers.removeValue(forKey: ObjectIdentifier(previous))
        }
        rowConflictControls[row] = control
        rowConflictHandlers[ObjectIdentifier(control)] = handler
    }

    private static func segmentIndex(for choice: LibraryDiff.ConflictResolutionChoice) -> Int {
        switch choice {
        case .local: return 0
        case .remote: return 1
        case .keepBoth: return 2
        }
    }

    private static func conflictChoice(forSegment index: Int) -> LibraryDiff.ConflictResolutionChoice {
        switch index {
        case 0: return .local
        case 1: return .remote
        default: return .keepBoth
        }
    }

    private func syncFilterUI() {
        emptyLabel.isHidden = !rows.isEmpty
        updateRestoreSelectedButtonState()
        reloadTableAndLoop()
    }

    func focusInitialControl() {
        view.window?.makeFirstResponder(tableView)
    }

    @discardableResult
    func rebuildKeyViewLoop(in window: NSWindow? = nil) -> [NSView] {
        let targetWindow = window ?? (isViewLoaded ? view.window : nil)
        let rowControls: [NSView] = rowSelectionControls.sorted { $0.key < $1.key }.map(\.value)
            + rowConflictControls.sorted { $0.key < $1.key }.map(\.value)
        return keyViewLoopCoordinator.update(
            sections: [
                filterChipBar.chipButtons,
                [tableView],
                rowControls,
                actionButtons
            ],
            in: targetWindow,
            preferredInitialFirstResponder: tableView
        )
    }

    private func applyAppearanceColors() {
        reloadTableAndLoop()
    }

    // MARK: - Actions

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

    @objc func applyResolutionTapped() {
        complete(with: .resolveSelective(conflictChoices))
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

    @objc private func rowConflictChoiceChanged(_ sender: NSSegmentedControl) {
        let choice = Self.conflictChoice(forSegment: sender.selectedSegment)
        rowConflictHandlers[ObjectIdentifier(sender)]?(choice)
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
        case .conflictItem: return snapshot.rowHeight(base: 64)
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
                    role: .staticText,
                    label: loc.p("library.diff.row.groupHeader", count: count, name, count),
                    interactiveChildren: interactiveChildren
                )
            )
            return container

        case .snippetChange(let change):
            return makeChangeCell(for: change, row: row)

        case .conflictItem(let item):
            return makeConflictItemCell(for: item, row: row)
        }
    }

    private func makeConflictItemCell(for item: LibraryDiff.ThreeWaySnippetItem, row: Int) -> NSView {
        let card = ThemedSurfaceView(
            background: { DevTypeTheme.cardBackground },
            border: { item.isConflict ? DevTypeTheme.statusOrange : DevTypeTheme.hairline },
            borderWidth: 1,
            cornerRadius: DevTypeTheme.Radius.control
        )

        let statusTint: NSColor = item.isConflict ? DevTypeTheme.statusOrange : DevTypeTheme.statusGreen
        let statusText = item.isConflict
            ? loc.s("library.diff.status.conflict")
            : loc.s("library.diff.status.autoMerged")
        let badge = PillBadgeView(text: statusText, tint: statusTint, style: .caption2, weight: .semibold)
        badge.translatesAutoresizingMaskIntoConstraints = false

        let headingText = item.triggerKeyword.isEmpty
            ? item.snippetTitle
            : "\(item.triggerKeyword) — \(item.snippetTitle)"
        let titleLabel = DevTypeTheme.makeLabel(
            headingText,
            style: .callout, weight: .semibold,
            color: DevTypeTheme.textPrimary
        )
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.translatesAutoresizingMaskIntoConstraints = false

        let detailText: String
        switch (item.localSummary, item.remoteSummary) {
        case (let localSum?, let remoteSum?):
            detailText = "\(localSum) ↔ \(remoteSum)"
        case (let localSum?, nil):
            detailText = "− \(localSum)"
        case (nil, let remoteSum?):
            detailText = "+ \(remoteSum)"
        case (nil, nil):
            detailText = item.baseSummary.map { "− \($0)" } ?? ""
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
        if item.isConflict {
            let control = DevTypeTheme.makeSegmentedControl(
                labels: [
                    loc.s("library.diff.choice.local"),
                    loc.s("library.diff.choice.remote"),
                    loc.s("library.diff.choice.keepBoth")
                ],
                trackingMode: .selectOne,
                target: self,
                action: #selector(rowConflictChoiceChanged(_:)),
                style: .caption2,
                weight: .medium
            )
            let defaultChoice: LibraryDiff.ConflictResolutionChoice =
                (threeWayMergeResult?.hasBaseSnapshot == false) ? .keepBoth : .local
            let currentChoice = conflictChoices[item.snippetID] ?? defaultChoice
            control.selectedSegment = Self.segmentIndex(for: currentChoice)
            control.setAccessibilityLabel(loc.s("library.diff.choice.accessibility", headingText))
            control.translatesAutoresizingMaskIntoConstraints = false
            control.setContentHuggingPriority(.required, for: .horizontal)
            control.setContentCompressionResistancePriority(.required, for: .horizontal)
            card.addSubview(control)
            registerConflictControl(control, row: row) { [weak self] choice in
                self?.conflictChoices[item.snippetID] = choice
            }
            interactiveChildren = [control]

            NSLayoutConstraint.activate([
                control.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -10),
                control.centerYAnchor.constraint(equalTo: card.centerYAnchor),
                titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: control.leadingAnchor, constant: -10),
                detailLabel.trailingAnchor.constraint(lessThanOrEqualTo: control.leadingAnchor, constant: -10)
            ])
        } else {
            NSLayoutConstraint.activate([
                titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: card.trailingAnchor, constant: -10),
                detailLabel.trailingAnchor.constraint(lessThanOrEqualTo: card.trailingAnchor, constant: -10)
            ])
        }

        NSLayoutConstraint.activate([
            badge.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 10),
            badge.centerYAnchor.constraint(equalTo: card.centerYAnchor),

            titleLabel.topAnchor.constraint(equalTo: card.topAnchor, constant: 8),
            titleLabel.leadingAnchor.constraint(equalTo: badge.trailingAnchor, constant: 10),

            detailLabel.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 3),
            detailLabel.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor)
        ])

        card.dtApplyRowAccessibility(
            RowAccessibilityDescriptor(
                role: .row,
                label: "\(statusText), \(headingText)",
                value: detailText,
                interactiveChildren: interactiveChildren
            )
        )
        return card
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
