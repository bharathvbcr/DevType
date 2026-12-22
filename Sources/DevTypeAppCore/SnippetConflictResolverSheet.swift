import AppKit
import ExpanderEngine

/// Interactive trigger-conflict resolver.
///
/// The table renders an immutable `ConflictResolverSnapshot`; destructive actions resolve their
/// UUID against the store's latest state so a sheet left open cannot write its stale projection
/// back over a newer library.
final class SnippetConflictResolverSheet: NSViewController, NSTableViewDataSource, NSTableViewDelegate, ThemeReactive {
    private static let presenter = ModalSheetPresenter(context: "SnippetConflict")

    static var isOpen: Bool { presenter.isOpen }

    public static func present(
        from window: NSWindow?,
        store: SnippetStore = .shared,
        completion: (() -> Void)? = nil
    ) {
        if presenter.isOpen { return }

        var didComplete = false
        let finishOnce = {
            guard !didComplete else { return }
            didComplete = true
            completion?()
        }

        let controller = SnippetConflictResolverSheet(
            store: store,
            completion: finishOnce,
            onDismiss: {
                presenter.dismiss {
                    finishOnce()
                }
            }
        )
        let sheetWindow = ModalSheetWindow(contentViewController: controller)
        sheetWindow.keyboardPolicy = .inlineEditableSheet
        let title = LocalizationManager.shared.s("conflict.resolver.title")
        sheetWindow.title = title
        sheetWindow.styleMask = [.titled, .closable, .resizable]
        sheetWindow.setContentSize(NSSize(width: 680, height: 520))
        sheetWindow.minSize = NSSize(width: 540, height: 360)
        DevTypeTheme.styleWindow(sheetWindow, title: title)
        sheetWindow.inlineCancelHandler = { [weak controller] in
            controller?.cancelActiveInlineRenameIfNeeded() ?? false
        }
        sheetWindow.cancelHandler = { [weak controller] in
            controller?.closeTapped()
        }
        controller.rebuildKeyViewLoop(in: sheetWindow)

        presenter.present(
            window: sheetWindow,
            controller: controller,
            from: window,
            onExternalClose: finishOnce,
            initialFocus: {
                controller.focusInitialControl()
            }
        )
    }

    static func dismiss() {
        presenter.dismiss()
    }

    private let store: SnippetStore
    private let completion: (() -> Void)?
    private let onDismiss: (() -> Void)?
    private let loc = LocalizationManager.shared
    let announcementCoordinator: VoiceOverAnnouncementCoordinator
    let tableView = NSTableView()
    private var closeButton: CapsuleButton?
    private let resolvingSpinner = NSProgressIndicator()
    private let keyViewLoopCoordinator = KeyViewLoopCoordinator()
    private var keyViewLoopRebuildScheduled = false
    private var rowViewsRemovedSinceLastRebuild: [NSView] = []
    /// Number of key-view-loop rebuilds so far; tests read it to prove row callbacks coalesce.
    private(set) var keyViewLoopRebuildCount = 0
    private let summaryLabel = DevTypeTheme.makeLabel(
        "",
        style: .caption, weight: .medium,
        color: DevTypeTheme.textSecondary,
        wrapping: true
    )
    private struct InlineRenameSelection: Equatable {
        let rowIndex: Int
        let target: SnippetStore.TriggerConflictTarget
        let slot: SnippetStore.TriggerSlot
    }

    private var snapshot = ConflictResolverSnapshot(groups: [], detectionEnabled: true)
    private var activeInlineRename: InlineRenameSelection?
    private(set) var isResolving = false

    init(
        store: SnippetStore = .shared,
        announcementCoordinator: VoiceOverAnnouncementCoordinator = VoiceOverAnnouncementCoordinator(),
        completion: (() -> Void)? = nil,
        onDismiss: (() -> Void)? = nil
    ) {
        self.store = store
        self.announcementCoordinator = announcementCoordinator
        self.completion = completion
        self.onDismiss = onDismiss
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func loadView() {
        let root = ThemedSurfaceView(background: { DevTypeTheme.windowBackground })

        let header = DevTypeTheme.makeLabel(
            loc.s("conflict.resolver.title"),
            style: .title3, weight: .bold,
            color: DevTypeTheme.textPrimary
        )
        header.translatesAutoresizingMaskIntoConstraints = false

        summaryLabel.translatesAutoresizingMaskIntoConstraints = false
        summaryLabel.maximumNumberOfLines = 2

        let closeButton = CapsuleButton(
            title: loc.s("common.done"),
            style: .primary,
            target: self,
            action: #selector(closeTapped)
        )
        closeButton.translatesAutoresizingMaskIntoConstraints = false
        self.closeButton = closeButton

        resolvingSpinner.style = .spinning
        resolvingSpinner.controlSize = .small
        resolvingSpinner.isIndeterminate = true
        resolvingSpinner.isDisplayedWhenStopped = false
        resolvingSpinner.translatesAutoresizingMaskIntoConstraints = false
        resolvingSpinner.setAccessibilityLabel(loc.s("conflict.resolver.resolving"))

        let scrollView = NSScrollView()
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder
        scrollView.drawsBackground = false

        tableView.headerView = nil
        tableView.intercellSpacing = NSSize(width: 0, height: 8)
        tableView.backgroundColor = .clear
        tableView.selectionHighlightStyle = .none
        tableView.dataSource = self
        tableView.delegate = self
        tableView.setAccessibilityRole(NSAccessibility.Role.table)
        tableView.setAccessibilityLabel(loc.s("conflict.resolver.ax.table"))
        tableView.addTableColumn(NSTableColumn(identifier: NSUserInterfaceItemIdentifier("conflictCol")))
        scrollView.documentView = tableView

        root.addSubview(header)
        root.addSubview(resolvingSpinner)
        root.addSubview(summaryLabel)
        root.addSubview(closeButton)
        root.addSubview(scrollView)

        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: root.topAnchor, constant: 16),
            header.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16),
            header.trailingAnchor.constraint(lessThanOrEqualTo: resolvingSpinner.leadingAnchor, constant: -8),

            resolvingSpinner.trailingAnchor.constraint(equalTo: closeButton.leadingAnchor, constant: -10),
            resolvingSpinner.centerYAnchor.constraint(equalTo: closeButton.centerYAnchor),

            closeButton.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -16),
            closeButton.centerYAnchor.constraint(equalTo: header.centerYAnchor),

            summaryLabel.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 5),
            summaryLabel.leadingAnchor.constraint(equalTo: header.leadingAnchor),
            summaryLabel.trailingAnchor.constraint(equalTo: closeButton.trailingAnchor),

            scrollView.topAnchor.constraint(equalTo: summaryLabel.bottomAnchor, constant: 10),
            scrollView.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 14),
            scrollView.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -14),
            scrollView.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -14)
        ])

        view = root
        ThemeEngine.shared.register(self, applyImmediately: false)
        reloadConflicts()
    }

    func applyTheme(_ snapshot: ThemeSnapshot) {
        let count = tableView.numberOfRows
        if count > 0 {
            tableView.noteHeightOfRows(withIndexesChanged: IndexSet(integersIn: 0..<count))
        }
        tableView.needsLayout = true
    }

    func focusInitialControl() {
        view.window?.makeFirstResponder(tableView)
    }

    @discardableResult
    func rebuildKeyViewLoop(in window: NSWindow? = nil, excluding excludedView: NSView? = nil) -> [NSView] {
        // Any rebuild satisfies a pending coalesced one; rows removed since the last rebuild stay out.
        keyViewLoopRebuildScheduled = false
        keyViewLoopRebuildCount += 1
        var excludedRowViews = rowViewsRemovedSinceLastRebuild
        rowViewsRemovedSinceLastRebuild.removeAll()
        if let excludedView {
            excludedRowViews.append(excludedView)
        }
        let headerSection: [NSView] = [closeButton].compactMap { $0 }
        var rowControls: [NSView] = []
        if !snapshot.rows.isEmpty {
            for rowIndex in 0..<tableView.numberOfRows {
                if let rowView = tableView.view(atColumn: 0, row: rowIndex, makeIfNecessary: false) as? ConflictRowView,
                   !excludedRowViews.contains(where: { $0 === rowView }) {
                    rowControls.append(contentsOf: rowView.focusableControls)
                }
            }
        }
        let targetWindow = window ?? (isViewLoaded ? view.window : nil)
        return keyViewLoopCoordinator.update(
            sections: [
                headerSection,
                [tableView],
                rowControls
            ],
            in: targetWindow,
            preferredInitialFirstResponder: tableView
        )
    }

    func setResolving(_ resolving: Bool) {
        guard isResolving != resolving else { return }
        isResolving = resolving
        resolvingSpinner.dtBindIndeterminateProgress(isRunning: resolving)
        if !snapshot.rows.isEmpty {
            for rowIndex in 0..<tableView.numberOfRows {
                if let rowView = tableView.view(atColumn: 0, row: rowIndex, makeIfNecessary: false) as? ConflictRowView {
                    rowView.setControlsEnabled(!resolving)
                }
            }
        }
        rebuildKeyViewLoop()
    }

    private func reloadConflicts(
        announceUpdate: Bool = false,
        restoreFocusAfterReload: Bool = false,
        preferredRowIndex: Int? = nil
    ) {
        activeInlineRename = nil
        // Exactly one store read: detector output, item details, group names, and counts cannot
        // straddle watcher updates or a concurrent editor save.
        snapshot = ConflictResolverSnapshot(
            groups: store.loadGroups(),
            detectionEnabled: SnippetStore.isConflictDetectionEnabled
        )
        if snapshot.rows.isEmpty {
            summaryLabel.stringValue = ""
        } else {
            summaryLabel.stringValue = loc.p(
                "conflict.resolver.summary",
                count: snapshot.conflictCount,
                snapshot.conflictCount,
                snapshot.affectedSnippetCount
            )
        }
        tableView.reloadData()
        if restoreFocusAfterReload {
            restoreFocusAfterReloadState(preferredRowIndex: preferredRowIndex)
        } else {
            rebuildKeyViewLoop()
        }
        if announceUpdate {
            let announcement: String
            if snapshot.rows.isEmpty {
                switch snapshot.emptyState {
                case .detectionDisabled:
                    announcement = loc.s("conflict.resolver.disabled")
                case .noConflicts, .none:
                    announcement = loc.s("library.health.conflictsNone")
                }
            } else {
                announcement = loc.p(
                    "conflict.resolver.ax.updated",
                    count: snapshot.conflictCount,
                    snapshot.conflictCount,
                    snapshot.affectedSnippetCount
                )
            }
            announcementCoordinator.announceImmediate(announcement, deduplicate: false)
        }
    }

    private func restoreFocusAfterReloadState(preferredRowIndex: Int?) {
        tableView.layoutSubtreeIfNeeded()
        rebuildKeyViewLoop()
        guard let window = view.window else { return }
        if !snapshot.rows.isEmpty {
            let targetRow = min(max(0, preferredRowIndex ?? 0), snapshot.rows.count - 1)
            if let rowView = tableView.view(atColumn: 0, row: targetRow, makeIfNecessary: true) as? ConflictRowView,
               let firstControl = rowView.focusableControls.first(where: KeyViewLoopCoordinator.isEligible),
               window.makeFirstResponder(firstControl) {
                rebuildKeyViewLoop()
                return
            }
        }
        if let closeButton, KeyViewLoopCoordinator.isEligible(closeButton), window.makeFirstResponder(closeButton) {
            return
        }
        window.makeFirstResponder(tableView)
    }

    @objc func closeTapped() {
        if let onDismiss {
            onDismiss()
            return
        }
        if let window = view.window, let sheetParent = window.sheetParent {
            sheetParent.endSheet(window)
        } else {
            view.window?.close()
        }
        completion?()
    }

    @discardableResult
    func cancelActiveInlineRenameIfNeeded() -> Bool {
        guard activeInlineRename != nil else { return false }
        cancelInlineRename()
        return true
    }

    // MARK: - Table

    func numberOfRows(in tableView: NSTableView) -> Int {
        snapshot.rows.isEmpty ? 1 : snapshot.rows.count
    }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        let metrics = ConflictResolverLayout(snapshot: ThemeEngine.currentSnapshot)
        guard snapshotRowsContain(row) else {
            return metrics.emptyRowHeight
        }
        let isExpanded = activeInlineRename?.rowIndex == row
            && self.snapshot.rows[row].items.contains(where: {
                $0.target == activeInlineRename?.target && $0.triggerSlot == activeInlineRename?.slot
            })
        return metrics.rowHeight(
            snippetCount: self.snapshot.rows[row].affectedSnippetCount,
            hasExpandedInlineRename: isExpanded
        )
    }

    private func snapshotRowsContain(_ row: Int) -> Bool {
        snapshot.rows.indices.contains(row)
    }

    func tableView(
        _ tableView: NSTableView,
        viewFor tableColumn: NSTableColumn?,
        row: Int
    ) -> NSView? {
        guard snapshot.rows.indices.contains(row) else { return makeEmptyState() }
        let expandedRename: (target: SnippetStore.TriggerConflictTarget, slot: SnippetStore.TriggerSlot)? =
            activeInlineRename?.rowIndex == row
            ? activeInlineRename.map { (target: $0.target, slot: $0.slot) }
            : nil
        return ConflictRowView(
            row: snapshot.rows[row],
            allGroups: snapshot.groups,
            detectionEnabled: snapshot.detectionEnabled,
            expandedRename: expandedRename,
            announcementCoordinator: announcementCoordinator,
            isBusy: isResolving,
            onBeginRename: { [weak self] target, slot in
                self?.toggleInlineRename(row: row, target: target, slot: slot)
            },
            onCommitRename: { [weak self] target, slot, newTrigger in
                self?.resolve(target: target, action: .rename(slot: slot, to: newTrigger))
            },
            onRemoveAlias: { [weak self] target, rawAlias in
                self?.resolve(target: target, action: .removeAlias(rawAlias))
            },
            onCancelRename: { [weak self] in self?.cancelInlineRename() },
            onValidationStateChange: { [weak self] in self?.rebuildKeyViewLoop() },
            onEdit: { [weak self] item in self?.editSnippet(item) },
            onDisable: { [weak self] target in self?.resolve(target: target, action: .disable) },
            onDelete: { [weak self] item in self?.confirmDelete(item) }
        )
    }

    func tableView(_ tableView: NSTableView, didAdd rowView: NSTableRowView, forRow row: Int) {
        if isResolving,
           rowView.numberOfColumns > 0,
           let conflictRowView = rowView.view(atColumn: 0) as? ConflictRowView {
            conflictRowView.setControlsEnabled(false)
        }
        scheduleKeyViewLoopRebuild()
    }

    func tableView(_ tableView: NSTableView, didRemove rowView: NSTableRowView, forRow row: Int) {
        if rowView.numberOfColumns > 0, let removedView = rowView.view(atColumn: 0) as? NSView {
            rowViewsRemovedSinceLastRebuild.append(removedView)
        }
        scheduleKeyViewLoopRebuild()
    }

    /// `reloadData` adds and removes every visible row in one pass, and each rebuild walks every
    /// row, so rebuilding per callback is O(n^2). Row callbacks coalesce into one rebuild on the
    /// next main-queue turn; an explicit `rebuildKeyViewLoop` before then satisfies it.
    private func scheduleKeyViewLoopRebuild() {
        guard !keyViewLoopRebuildScheduled else { return }
        keyViewLoopRebuildScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self, self.keyViewLoopRebuildScheduled else { return }
            self.rebuildKeyViewLoop()
        }
    }

    private func makeEmptyState() -> NSView {
        let empty = NSTableCellView()
        let text: String
        switch snapshot.emptyState {
        case .detectionDisabled:
            text = loc.s("conflict.resolver.disabled")
        case .noConflicts, .none:
            text = loc.s("library.health.conflictsNone")
        }
        let label = DevTypeTheme.makeLabel(
            text,
            style: .body,
            color: DevTypeTheme.textSecondary,
            wrapping: true
        )
        label.alignment = .center
        label.maximumNumberOfLines = 3
        label.translatesAutoresizingMaskIntoConstraints = false
        empty.addSubview(label)
        NSLayoutConstraint.activate([
            label.centerXAnchor.constraint(equalTo: empty.centerXAnchor),
            label.centerYAnchor.constraint(equalTo: empty.centerYAnchor),
            label.leadingAnchor.constraint(greaterThanOrEqualTo: empty.leadingAnchor, constant: 24),
            label.trailingAnchor.constraint(lessThanOrEqualTo: empty.trailingAnchor, constant: -24),
        ])
        empty.dtApplyRowAccessibility(RowAccessibilityDescriptor(role: .row, label: text))
        return empty
    }

    private func toggleInlineRename(
        row: Int,
        target: SnippetStore.TriggerConflictTarget,
        slot: SnippetStore.TriggerSlot
    ) {
        guard !isResolving else { return }
        let selection = InlineRenameSelection(rowIndex: row, target: target, slot: slot)
        let previousRow = activeInlineRename?.rowIndex
        let isCollapsing = activeInlineRename == selection
        activeInlineRename = isCollapsing ? nil : selection
        var affected = IndexSet(integer: row)
        if let previousRow, snapshot.rows.indices.contains(previousRow) {
            affected.insert(previousRow)
        }
        tableView.noteHeightOfRows(withIndexesChanged: affected)
        tableView.reloadData(forRowIndexes: affected, columnIndexes: IndexSet(integer: 0))
        tableView.layoutSubtreeIfNeeded()
        if isCollapsing {
            restoreRowFocus(row: row, target: target, slot: slot)
        }
        rebuildKeyViewLoop()
    }

    private func cancelInlineRename() {
        guard !isResolving else { return }
        guard let active = activeInlineRename else { return }
        activeInlineRename = nil
        guard snapshot.rows.indices.contains(active.rowIndex) else {
            tableView.reloadData()
            tableView.layoutSubtreeIfNeeded()
            rebuildKeyViewLoop()
            view.window?.makeFirstResponder(tableView)
            return
        }
        let affected = IndexSet(integer: active.rowIndex)
        tableView.noteHeightOfRows(withIndexesChanged: affected)
        tableView.reloadData(forRowIndexes: affected, columnIndexes: IndexSet(integer: 0))
        tableView.layoutSubtreeIfNeeded()
        restoreRowFocus(row: active.rowIndex, target: active.target, slot: active.slot)
        rebuildKeyViewLoop()
    }

    private func restoreRowFocus(
        row: Int,
        target: SnippetStore.TriggerConflictTarget,
        slot: SnippetStore.TriggerSlot
    ) {
        guard let window = view.window else { return }
        if snapshot.rows.indices.contains(row) {
            tableView.layoutSubtreeIfNeeded()
            if let rowView = tableView.view(atColumn: 0, row: row, makeIfNecessary: true) as? ConflictRowView,
               let renameButton = rowView.renameButton(for: target, slot: slot),
               window.makeFirstResponder(renameButton) {
                return
            }
        }
        window.makeFirstResponder(tableView)
    }

    private func editSnippet(_ item: ConflictResolverSnapshot.Item) {
        guard !isResolving else { return }
        let preferredRowIndex = snapshot.rows.firstIndex { row in
            row.items.contains { $0.target == item.target }
        }
        let existing = item.snippet
        SnippetEditorSheet.present(
            from: view.window,
            existing: existing,
            draft: nil,
            groups: snapshot.groups,
            currentGroupID: item.groupID,
            loc: loc,
            completion: { [weak self] snippet, chosenGroupID in
                guard let self else {
                    return .refused(.failed("Conflict resolver is unavailable"))
                }
                return .mutating(
                    store: self.store,
                    mutation: { latest in
                        guard latest.flatMap(\.snippets).first(where: { $0.id == existing.id }) == existing else {
                            return false
                        }
                        guard let after = SnippetLibraryEdit.applying(
                            snippet: snippet,
                            existingID: existing.id,
                            chosenGroupID: chosenGroupID,
                            fallbackGroupID: item.groupID,
                            to: latest
                        ) else { return false }
                        latest = after
                        return true
                    },
                    finalize: { [weak self] _, _ in
                        self?.reloadConflicts(
                            announceUpdate: true,
                            restoreFocusAfterReload: true,
                            preferredRowIndex: preferredRowIndex
                        )
                    }
                )
            }
        )
    }

    private func confirmDelete(_ item: ConflictResolverSnapshot.Item) {
        guard !isResolving else { return }
        DevTypeAlert.confirm(
            title: loc.s("manager.delete.confirm.title"),
            message: loc.s("manager.delete.confirm.message", conflictSnippetTitle(item.snippet, loc: loc)),
            confirmTitle: loc.s("common.delete"),
            destructive: true,
            window: view.window
        ) { [weak self] in
            self?.resolve(target: item.target, action: .delete)
        }
    }

    private func resolve(
        target: SnippetStore.TriggerConflictTarget,
        action: SnippetStore.TriggerConflictResolutionAction
    ) {
        guard !isResolving else { return }
        let preferredRowIndex = snapshot.rows.firstIndex { row in
            row.items.contains { $0.target == target }
        }
        setResolving(true)
        store.resolveTriggerConflictAsync(target: target, action: action) { [weak self] outcome in
            guard let self else { return }
            self.setResolving(false)
            switch outcome {
            case .persisted:
                self.reloadConflicts(
                    announceUpdate: true,
                    restoreFocusAfterReload: true,
                    preferredRowIndex: preferredRowIndex
                )
            case .targetUnavailable:
                self.reloadConflicts(
                    restoreFocusAfterReload: true,
                    preferredRowIndex: preferredRowIndex
                )
                let message = self.loc.s("conflict.resolver.stale.message")
                self.announcementCoordinator.announceImmediate(
                    message,
                    priority: .high,
                    deduplicate: false
                )
                DevTypeAlert.warn(
                    title: self.loc.s("conflict.resolver.stale.title"),
                    message: message,
                    window: self.view.window
                )
            case .refused(let outcome):
                // `saveGroupsSerialized` leaves the cache untouched on refusal. Re-render that
                // unchanged state, refresh the persistent health banner, and explain why it remains.
                self.reloadConflicts(
                    restoreFocusAfterReload: true,
                    preferredRowIndex: preferredRowIndex
                )
                LibraryHealthMonitor.shared.refresh()
                let message = self.saveFailureMessage(for: outcome)
                self.announcementCoordinator.announceImmediate(
                    message,
                    priority: .high,
                    deduplicate: false
                )
                DevTypeAlert.warn(
                    title: self.loc.s("library.save.title"),
                    message: message,
                    window: self.view.window
                )
            }
        }
    }

    private func saveFailureMessage(for outcome: SnippetStore.SaveOutcome) -> String {
        switch outcome {
        case .saved, .savedWithoutBackup:
            return loc.s("library.save.banner")
        case .blockedByNewerSchema:
            return loc.s("library.save.blockedSchema")
        case .blockedByRemoteChange:
            return loc.s("library.save.blockedRemote")
        case .failed(let reason):
            return loc.s("library.save.failed", reason)
        case .libraryTooLarge(let byteCount, let limit):
            return SnippetStore.SaveOutcome.libraryTooLargeMessage(byteCount: byteCount, limit: limit, loc: loc)
        }
    }

}

/// Exact action identity retained by each row. `NSButton.tag` is an `Int`; narrowing a UUID to
/// `hashValue` permits collisions and randomized values. Keeping the rendered occurrence target
/// makes the action lossless and independently retained from the button's weak target reference.
final class ConflictSnippetActionTarget: NSObject {
    let conflictTarget: SnippetStore.TriggerConflictTarget
    private let handler: (SnippetStore.TriggerConflictTarget) -> Void

    init(
        target: SnippetStore.TriggerConflictTarget,
        handler: @escaping (SnippetStore.TriggerConflictTarget) -> Void
    ) {
        self.conflictTarget = target
        self.handler = handler
    }

    @objc func invoke(_ sender: NSButton) {
        handler(conflictTarget)
    }
}

private final class ConflictRowView: NSView, ThemeReactive {
    private let row: ConflictResolverSnapshot.Row
    private let allGroups: [SnippetGroup]
    private let detectionEnabled: Bool
    private let expandedRename: (target: SnippetStore.TriggerConflictTarget, slot: SnippetStore.TriggerSlot)?
    private let announcementCoordinator: VoiceOverAnnouncementCoordinator
    private let isBusy: Bool
    private let onBeginRename: (SnippetStore.TriggerConflictTarget, SnippetStore.TriggerSlot) -> Void
    private let onCommitRename: (SnippetStore.TriggerConflictTarget, SnippetStore.TriggerSlot, String) -> Void
    private let onRemoveAlias: (SnippetStore.TriggerConflictTarget, String) -> Void
    private let onCancelRename: () -> Void
    private let onValidationStateChange: () -> Void
    private let onEdit: (ConflictResolverSnapshot.Item) -> Void
    private let onDisable: (SnippetStore.TriggerConflictTarget) -> Void
    private let onDelete: (ConflictResolverSnapshot.Item) -> Void
    private let loc = LocalizationManager.shared
    private var actionTargets: [ConflictSnippetActionTarget] = []
    private var renameButtons: [(target: SnippetStore.TriggerConflictTarget, slot: SnippetStore.TriggerSlot, button: NSButton)] = []
    private var itemControlGroups: [(buttons: [NSButton], inlineEditor: InlineTriggerRenameView?)] = []
    private var winnerBadgeHeightConstraint: NSLayoutConstraint?
    private var snippetsStackRef: NSStackView?
    private var itemHeightConstraints: [(constraint: NSLayoutConstraint, isRenaming: Bool)] = []
    private var summaryBandHeightConstraints: [NSLayoutConstraint] = []

    var focusableControls: [NSView] {
        itemControlGroups.flatMap { group -> [NSView] in
            var controls: [NSView] = group.buttons
            if let inlineEditor = group.inlineEditor {
                controls.append(contentsOf: inlineEditor.focusableControls)
            }
            return controls
        }
    }

    func setControlsEnabled(_ enabled: Bool) {
        for group in itemControlGroups {
            for button in group.buttons {
                button.isEnabled = enabled
            }
            group.inlineEditor?.setControlsEnabled(enabled)
        }
    }

    func renameButton(
        for target: SnippetStore.TriggerConflictTarget,
        slot: SnippetStore.TriggerSlot
    ) -> NSButton? {
        renameButtons.first { $0.target == target && $0.slot == slot }?.button
    }

    init(
        row: ConflictResolverSnapshot.Row,
        allGroups: [SnippetGroup],
        detectionEnabled: Bool,
        expandedRename: (target: SnippetStore.TriggerConflictTarget, slot: SnippetStore.TriggerSlot)?,
        announcementCoordinator: VoiceOverAnnouncementCoordinator,
        isBusy: Bool,
        onBeginRename: @escaping (SnippetStore.TriggerConflictTarget, SnippetStore.TriggerSlot) -> Void,
        onCommitRename: @escaping (SnippetStore.TriggerConflictTarget, SnippetStore.TriggerSlot, String) -> Void,
        onRemoveAlias: @escaping (SnippetStore.TriggerConflictTarget, String) -> Void,
        onCancelRename: @escaping () -> Void,
        onValidationStateChange: @escaping () -> Void,
        onEdit: @escaping (ConflictResolverSnapshot.Item) -> Void,
        onDisable: @escaping (SnippetStore.TriggerConflictTarget) -> Void,
        onDelete: @escaping (ConflictResolverSnapshot.Item) -> Void
    ) {
        self.row = row
        self.allGroups = allGroups
        self.detectionEnabled = detectionEnabled
        self.expandedRename = expandedRename
        self.announcementCoordinator = announcementCoordinator
        self.isBusy = isBusy
        self.onBeginRename = onBeginRename
        self.onCommitRename = onCommitRename
        self.onRemoveAlias = onRemoveAlias
        self.onCancelRename = onCancelRename
        self.onValidationStateChange = onValidationStateChange
        self.onEdit = onEdit
        self.onDisable = onDisable
        self.onDelete = onDelete
        super.init(frame: .zero)

        let card = GlassCardView(tint: DevTypeTheme.statusOrange.withAlphaComponent(0.06))
        card.translatesAutoresizingMaskIntoConstraints = false
        addSubview(card)
        let content = card.contentView

        let explanationText: String
        switch row.conflict.kind {
        case .emptyTrigger:
            explanationText = loc.s("conflict.issue.empty")
        case .duplicateTrigger:
            explanationText = loc.s("conflict.winner.exact")
        case .caseShadow:
            explanationText = loc.s("conflict.winner.case")
        case .prefixShadow:
            explanationText = loc.s("conflict.winner.shorter")
        }

        let metrics = ConflictResolverLayout(snapshot: ThemeEngine.shared.snapshot)

        let winnerBadge = PillBadgeView(
            text: explanationText,
            tint: DevTypeTheme.statusOrange,
            showsDot: row.conflict.kind != .emptyTrigger
        )
        winnerBadge.translatesAutoresizingMaskIntoConstraints = false
        let winnerHeight = winnerBadge.heightAnchor.constraint(
            greaterThanOrEqualToConstant: metrics.headerRowHeight
        )
        winnerHeight.isActive = true
        winnerBadgeHeightConstraint = winnerHeight

        let countBadge = PillBadgeView(
            text: loc.p(
                "conflict.resolver.affected",
                count: row.affectedSnippetCount,
                row.affectedSnippetCount
            ),
            tint: DevTypeTheme.textTertiary,
            showsDot: false
        )
        countBadge.translatesAutoresizingMaskIntoConstraints = false

        let snippetsStack = NSStackView()
        snippetsStack.orientation = .vertical
        snippetsStack.alignment = .width
        snippetsStack.spacing = metrics.snippetSpacing
        snippetsStack.translatesAutoresizingMaskIntoConstraints = false
        snippetsStackRef = snippetsStack
        for item in row.items {
            let isRenaming = expandedRename?.target == item.target
                && expandedRename?.slot == item.triggerSlot
            let summary = makeSnippetSummary(item, isRenaming: isRenaming, metrics: metrics)
            let itemHeight = summary.heightAnchor.constraint(
                equalToConstant: metrics.snippetItemHeight(isRenaming: isRenaming)
            )
            itemHeight.isActive = true
            itemHeightConstraints.append((itemHeight, isRenaming))
            snippetsStack.addArrangedSubview(summary)
        }

        content.addSubview(winnerBadge)
        content.addSubview(countBadge)
        content.addSubview(snippetsStack)

        NSLayoutConstraint.activate([
            card.topAnchor.constraint(equalTo: topAnchor, constant: 4),
            card.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            card.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            card.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -4),

            winnerBadge.topAnchor.constraint(equalTo: content.topAnchor, constant: 8),
            winnerBadge.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 12),
            winnerBadge.trailingAnchor.constraint(lessThanOrEqualTo: countBadge.leadingAnchor, constant: -8),

            countBadge.centerYAnchor.constraint(equalTo: winnerBadge.centerYAnchor),
            countBadge.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -12),

            snippetsStack.topAnchor.constraint(equalTo: winnerBadge.bottomAnchor, constant: 8),
            snippetsStack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 12),
            snippetsStack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -12),
            snippetsStack.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -10),
        ])
        if isBusy {
            setControlsEnabled(false)
        }
        ThemeEngine.shared.register(self, applyImmediately: false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func applyTheme(_ snapshot: ThemeSnapshot) {
        let metrics = ConflictResolverLayout(snapshot: snapshot)
        winnerBadgeHeightConstraint?.constant = metrics.headerRowHeight
        snippetsStackRef?.spacing = metrics.snippetSpacing
        for entry in itemHeightConstraints {
            entry.constraint.constant = metrics.snippetItemHeight(isRenaming: entry.isRenaming)
        }
        for constraint in summaryBandHeightConstraints {
            constraint.constant = metrics.snippetRowHeight
        }
        needsLayout = true
    }

    private func makeSnippetSummary(
        _ item: ConflictResolverSnapshot.Item,
        isRenaming: Bool,
        metrics: ConflictResolverLayout
    ) -> NSView {
        let snippet = item.snippet
        let title = conflictSnippetTitle(snippet, loc: loc)
        let trigger = item.effectiveTrigger.isEmpty
            ? loc.s("conflict.resolver.noTrigger")
            : item.effectiveTrigger

        let isWinner = item.isWinner
        let statusBadgeText: String
        let statusBadgeTint: NSColor
        switch item.outcome {
        case .unusable:
            statusBadgeText = loc.s("conflict.resolver.badge.unusable")
            statusBadgeTint = DevTypeTheme.statusOrange
        case .wins:
            statusBadgeText = loc.s("conflict.resolver.badge.winner")
            statusBadgeTint = DevTypeTheme.statusGreen
        case .asks:
            statusBadgeText = loc.s("conflict.resolver.badge.asks")
            statusBadgeTint = DevTypeTheme.accent
        case .shadowed:
            statusBadgeText = loc.s("conflict.resolver.badge.shadowed")
            statusBadgeTint = DevTypeTheme.statusOrange
        }

        let containerAccessibilityLabel: String
        let renameButtonTitle: String
        let renameAccessibilityLabel: String
        var titleRowViews: [NSView] = []
        switch item.triggerSlot {
        case .primary:
            containerAccessibilityLabel = loc.s(
                "conflict.resolver.ax.item", title, statusBadgeText, trigger, item.groupName
            )
            renameButtonTitle = loc.s("conflict.action.rename")
            renameAccessibilityLabel = loc.s("conflict.resolver.ax.rename", title)
        case .alias:
            containerAccessibilityLabel = loc.s(
                "conflict.resolver.ax.item.alias", title, statusBadgeText, trigger, item.groupName
            )
            renameButtonTitle = loc.s("conflict.action.renameAlias")
            renameAccessibilityLabel = loc.s("conflict.resolver.ax.renameAlias", title)
        }

        let container = ThemedSurfaceView(
            background: { DevTypeTheme.subtleControlFill },
            border: {
                isWinner
                    ? DevTypeTheme.accent.withAlphaComponent(0.4)
                    : DevTypeTheme.subtleControlBorder
            },
            borderWidth: 1,
            cornerRadius: 6
        )
        container.translatesAutoresizingMaskIntoConstraints = false
        container.dtApplyAccessibility(
            role: .group,
            label: containerAccessibilityLabel,
            value: isWinner ? loc.s("conflict.resolver.ax.winner") : nil
        )

        let summaryBand = NSView()
        summaryBand.translatesAutoresizingMaskIntoConstraints = false

        let titleLabel = DevTypeTheme.makeLabel(
            title,
            style: .footnote, weight: .semibold,
            color: DevTypeTheme.textPrimary
        )
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.toolTip = title
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let statusBadge = PillBadgeView(
            text: statusBadgeText,
            tint: statusBadgeTint,
            showsDot: false,
            style: .micro,
            weight: .semibold
        )
        statusBadge.translatesAutoresizingMaskIntoConstraints = false

        titleRowViews = [titleLabel, statusBadge]
        switch item.triggerSlot {
        case .primary:
            break
        case .alias:
            let aliasBadge = PillBadgeView(
                text: loc.s("conflict.resolver.badge.alias"),
                tint: DevTypeTheme.accent,
                showsDot: false,
                style: .micro,
                weight: .semibold
            )
            aliasBadge.translatesAutoresizingMaskIntoConstraints = false
            titleRowViews.append(aliasBadge)
        }

        let titleRow = NSStackView(views: titleRowViews)
        titleRow.orientation = .horizontal
        titleRow.alignment = .centerY
        titleRow.spacing = 6

        let groupText = loc.s("conflict.resolver.group", item.groupName)
        let groupLabel = DevTypeTheme.makeLabel(
            groupText,
            style: .tiny, weight: .medium,
            color: DevTypeTheme.textTertiary
        )
        groupLabel.lineBreakMode = .byTruncatingMiddle
        groupLabel.toolTip = groupText

        let triggerLabel = DevTypeTheme.makeLabel(
            trigger,
            style: .caption2, weight: .bold, family: .monospaced,
            color: DevTypeTheme.accent
        )
        triggerLabel.lineBreakMode = .byTruncatingMiddle
        triggerLabel.toolTip = trigger

        let previewText = snippet.isImageSnippet
            ? loc.s("editor.image.attached")
            : snippet.replacementText.replacingOccurrences(of: "\n", with: " ")
        let previewLabel = DevTypeTheme.makeLabel(
            previewText,
            style: .micro,
            color: DevTypeTheme.textSecondary
        )
        previewLabel.lineBreakMode = .byTruncatingTail
        previewLabel.toolTip = previewText

        let infoStack = NSStackView(views: [titleRow, groupLabel, triggerLabel, previewLabel])
        infoStack.orientation = .vertical
        infoStack.alignment = .leading
        infoStack.spacing = 2
        infoStack.translatesAutoresizingMaskIntoConstraints = false
        infoStack.dtSetAccessibilityElement(false)
        infoStack.dtHideSubviewsFromAccessibility()

        let renameTarget = ConflictSnippetActionTarget(target: item.target) { [onBeginRename, slot = item.triggerSlot] target in
            onBeginRename(target, slot)
        }
        actionTargets.append(renameTarget)
        let renameButton = CapsuleButton(
            title: renameButtonTitle,
            style: .secondary,
            target: renameTarget,
            action: #selector(ConflictSnippetActionTarget.invoke(_:))
        )
        renameButton.controlSize = .small
        renameButton.setAccessibilityLabel(renameAccessibilityLabel)
        renameButtons.append((target: item.target, slot: item.triggerSlot, button: renameButton))

        let editTarget = ConflictSnippetActionTarget(target: item.target) { [onEdit, item] _ in
            onEdit(item)
        }
        actionTargets.append(editTarget)
        let editButton = CapsuleButton(
            title: loc.s("conflict.action.edit"),
            style: .secondary,
            target: editTarget,
            action: #selector(ConflictSnippetActionTarget.invoke(_:))
        )
        editButton.controlSize = .small
        editButton.setAccessibilityLabel(loc.s("conflict.resolver.ax.edit", title))

        let disableTarget = ConflictSnippetActionTarget(target: item.target, handler: onDisable)
        actionTargets.append(disableTarget)
        let disableButton = CapsuleButton(
            title: loc.s("conflict.action.disable"),
            style: .secondary,
            target: disableTarget,
            action: #selector(ConflictSnippetActionTarget.invoke(_:))
        )
        disableButton.controlSize = .small
        disableButton.setAccessibilityLabel(loc.s("conflict.resolver.ax.disable", title))

        let deleteTarget = ConflictSnippetActionTarget(target: item.target) { [onDelete, item] _ in
            onDelete(item)
        }
        actionTargets.append(deleteTarget)
        let deleteButton = CapsuleButton(
            title: loc.s("conflict.action.delete"),
            style: .destructive,
            target: deleteTarget,
            action: #selector(ConflictSnippetActionTarget.invoke(_:))
        )
        deleteButton.controlSize = .small
        deleteButton.setAccessibilityLabel(loc.s("conflict.resolver.ax.delete", title))

        let primaryRow = NSStackView(views: [renameButton, editButton])
        primaryRow.orientation = .horizontal
        primaryRow.alignment = .centerY
        primaryRow.spacing = 6

        let secondaryRow = NSStackView(views: [disableButton, deleteButton])
        secondaryRow.orientation = .horizontal
        secondaryRow.alignment = .centerY
        secondaryRow.spacing = 6

        let buttonStack = NSStackView(views: [primaryRow, secondaryRow])
        buttonStack.orientation = .vertical
        buttonStack.alignment = .trailing
        buttonStack.spacing = 6
        buttonStack.translatesAutoresizingMaskIntoConstraints = false

        summaryBand.addSubview(infoStack)
        summaryBand.addSubview(buttonStack)
        container.addSubview(summaryBand)

        let summaryBandHeight = summaryBand.heightAnchor.constraint(equalToConstant: metrics.snippetRowHeight)
        summaryBandHeightConstraints.append(summaryBandHeight)

        var constraints: [NSLayoutConstraint] = [
            summaryBand.topAnchor.constraint(equalTo: container.topAnchor),
            summaryBand.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            summaryBand.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            summaryBandHeight,

            infoStack.leadingAnchor.constraint(equalTo: summaryBand.leadingAnchor, constant: 8),
            infoStack.centerYAnchor.constraint(equalTo: summaryBand.centerYAnchor),
            infoStack.topAnchor.constraint(greaterThanOrEqualTo: summaryBand.topAnchor, constant: 6),
            infoStack.bottomAnchor.constraint(lessThanOrEqualTo: summaryBand.bottomAnchor, constant: -6),
            infoStack.trailingAnchor.constraint(lessThanOrEqualTo: buttonStack.leadingAnchor, constant: -10),

            buttonStack.trailingAnchor.constraint(equalTo: summaryBand.trailingAnchor, constant: -8),
            buttonStack.centerYAnchor.constraint(equalTo: summaryBand.centerYAnchor),
        ]

        var createdInlineEditor: InlineTriggerRenameView?
        if isRenaming {
            let inlineEditor = InlineTriggerRenameView(
                item: item,
                title: title,
                allGroups: allGroups,
                detectionEnabled: detectionEnabled,
                isBusy: isBusy,
                loc: loc,
                announcementCoordinator: announcementCoordinator,
                onSave: { [onCommitRename, target = item.target, slot = item.triggerSlot] newTrigger in
                    onCommitRename(target, slot, newTrigger)
                },
                onRemoveAlias: { [onRemoveAlias, target = item.target] rawAlias in
                    onRemoveAlias(target, rawAlias)
                },
                onCancel: onCancelRename,
                onValidationStateChange: onValidationStateChange
            )
            inlineEditor.translatesAutoresizingMaskIntoConstraints = false
            container.addSubview(inlineEditor)
            createdInlineEditor = inlineEditor
            constraints.append(contentsOf: [
                inlineEditor.topAnchor.constraint(equalTo: summaryBand.bottomAnchor, constant: 4),
                inlineEditor.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 8),
                inlineEditor.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -8),
                inlineEditor.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -6)
            ])
        } else {
            constraints.append(summaryBand.bottomAnchor.constraint(equalTo: container.bottomAnchor))
        }

        itemControlGroups.append((
            buttons: [renameButton, editButton, disableButton, deleteButton],
            inlineEditor: createdInlineEditor
        ))

        NSLayoutConstraint.activate(constraints)
        return container
    }

}

private final class InlineTriggerRenameView: NSView, NSTextFieldDelegate {
    private let item: ConflictResolverSnapshot.Item
    private let allGroups: [SnippetGroup]
    private let detectionEnabled: Bool
    private let loc: LocalizationManager
    private let announcementCoordinator: VoiceOverAnnouncementCoordinator
    private let onSave: (String) -> Void
    private let onRemoveAlias: (String) -> Void
    private let onCancel: () -> Void
    private let onValidationStateChange: () -> Void
    private let triggerField = GlassTextField(
        style: .footnote,
        weight: .medium,
        family: .monospaced,
        minimumHeight: 26
    )
    private let saveButton: CapsuleButton
    private let removeAliasButton: CapsuleButton?
    private let cancelButton: CapsuleButton
    private let statusLabel = DevTypeTheme.makeLabel(
        "",
        style: .micro, weight: .medium,
        color: DevTypeTheme.textSecondary,
        wrapping: true
    )
    private lazy var validationFeedback = InlineValidationFeedback(
        label: statusLabel,
        coordinator: announcementCoordinator,
        hidesWhenCleared: false
    )
    private var didRequestInitialFocus = false
    private var isBusy: Bool
    private var lastValidationIsValid = false

    var focusableControls: [NSView] {
        var controls: [NSView] = [triggerField, saveButton]
        if let removeAliasButton {
            controls.append(removeAliasButton)
        }
        controls.append(cancelButton)
        return controls
    }

    func setControlsEnabled(_ enabled: Bool) {
        isBusy = !enabled
        triggerField.isEnabled = enabled
        removeAliasButton?.isEnabled = enabled
        cancelButton.isEnabled = enabled
        saveButton.isEnabled = enabled && lastValidationIsValid
    }

    init(
        item: ConflictResolverSnapshot.Item,
        title: String,
        allGroups: [SnippetGroup],
        detectionEnabled: Bool,
        isBusy: Bool,
        loc: LocalizationManager,
        announcementCoordinator: VoiceOverAnnouncementCoordinator,
        onSave: @escaping (String) -> Void,
        onRemoveAlias: @escaping (String) -> Void,
        onCancel: @escaping () -> Void,
        onValidationStateChange: @escaping () -> Void
    ) {
        self.item = item
        self.allGroups = allGroups
        self.detectionEnabled = detectionEnabled
        self.isBusy = isBusy
        self.loc = loc
        self.announcementCoordinator = announcementCoordinator
        self.onSave = onSave
        self.onRemoveAlias = onRemoveAlias
        self.onCancel = onCancel
        self.onValidationStateChange = onValidationStateChange
        self.saveButton = CapsuleButton(title: loc.s("conflict.action.save"), style: .primary)
        switch item.triggerSlot {
        case .primary:
            self.removeAliasButton = nil
        case .alias:
            self.removeAliasButton = CapsuleButton(title: loc.s("conflict.action.removeAlias"), style: .destructive)
        }
        self.cancelButton = CapsuleButton(title: loc.s("common.cancel"), style: .secondary)
        super.init(frame: .zero)

        switch item.triggerSlot {
        case .primary:
            triggerField.stringValue = item.snippet.triggerKeyword
            triggerField.setAccessibilityLabel(loc.s("conflict.resolver.ax.renameField", title))
            saveButton.setAccessibilityLabel(loc.s("conflict.resolver.ax.saveRename", title))
            cancelButton.setAccessibilityLabel(loc.s("conflict.resolver.ax.cancelRename", title))
        case .alias(let raw):
            triggerField.stringValue = raw
            triggerField.setAccessibilityLabel(loc.s("conflict.resolver.ax.renameAliasField", title))
            saveButton.setAccessibilityLabel(loc.s("conflict.resolver.ax.saveRenameAlias", title))
            cancelButton.setAccessibilityLabel(loc.s("conflict.resolver.ax.cancelRenameAlias", title))
        }
        triggerField.placeholderString = loc.s("editor.trigger.placeholder")
        triggerField.delegate = self

        saveButton.controlSize = .small
        saveButton.target = self
        saveButton.action = #selector(saveTapped)

        if let removeAliasButton {
            removeAliasButton.controlSize = .small
            removeAliasButton.target = self
            removeAliasButton.action = #selector(removeAliasTapped)
            removeAliasButton.setAccessibilityLabel(loc.s("conflict.resolver.ax.removeAlias", title))
        }

        cancelButton.controlSize = .small
        cancelButton.target = self
        cancelButton.action = #selector(cancelTapped)

        statusLabel.translatesAutoresizingMaskIntoConstraints = false
        statusLabel.maximumNumberOfLines = 2
        statusLabel.lineBreakMode = .byTruncatingTail

        var inputViews: [NSView] = [triggerField, saveButton]
        if let removeAliasButton {
            inputViews.append(removeAliasButton)
        }
        inputViews.append(cancelButton)
        let inputRow = NSStackView(views: inputViews)
        inputRow.orientation = .horizontal
        inputRow.alignment = .centerY
        inputRow.spacing = 6
        inputRow.translatesAutoresizingMaskIntoConstraints = false

        addSubview(inputRow)
        addSubview(statusLabel)

        NSLayoutConstraint.activate([
            inputRow.topAnchor.constraint(equalTo: topAnchor),
            inputRow.leadingAnchor.constraint(equalTo: leadingAnchor),
            inputRow.trailingAnchor.constraint(equalTo: trailingAnchor),

            statusLabel.topAnchor.constraint(equalTo: inputRow.bottomAnchor, constant: 4),
            statusLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
            statusLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -2),
            statusLabel.bottomAnchor.constraint(lessThanOrEqualTo: bottomAnchor)
        ])

        validateLive(announce: false)
        if isBusy {
            setControlsEnabled(false)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil, !didRequestInitialFocus else { return }
        didRequestInitialFocus = true
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.isBusy, let window = self.window else { return }
            window.makeFirstResponder(self.triggerField)
        }
    }

    func controlTextDidChange(_ obj: Notification) {
        validateLive(announce: true)
    }

    func control(
        _ control: NSControl,
        textView: NSTextView,
        doCommandBy commandSelector: Selector
    ) -> Bool {
        guard !textView.hasMarkedText() else { return false }
        if commandSelector == #selector(NSResponder.insertNewline(_:)) {
            saveTapped()
            return true
        }
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            cancelTapped()
            return true
        }
        return false
    }

    private func validateLive(announce: Bool = true) {
        let previousSaveEnabled = saveButton.isEnabled
        let validation = ConflictInlineRenameValidator.validate(
            rawTrigger: triggerField.stringValue,
            slot: item.triggerSlot,
            for: item.snippet,
            in: allGroups,
            detectionEnabled: detectionEnabled
        )
        switch validation {
        case .valid:
            lastValidationIsValid = true
            saveButton.isEnabled = !isBusy
            let available = loc.s("editor.trigger.available")
            validationFeedback.showStatus(
                "✓ " + available,
                spokenText: available,
                textColor: DevTypeTheme.statusGreen
            )
        case .empty:
            lastValidationIsValid = false
            saveButton.isEnabled = false
            showValidationError(loc.s("editor.error.emptyTrigger"), announce: announce)
        case .tooLong(let limit):
            lastValidationIsValid = false
            saveButton.isEnabled = false
            showValidationError(loc.s("editor.error.tooLong", limit), announce: announce)
        case .conflict(let conflict):
            lastValidationIsValid = false
            saveButton.isEnabled = false
            showValidationError(conflictMessage(for: conflict), announce: announce)
        }
        // Save joins or leaves the key-view loop as it becomes enabled or disabled.
        if announce, saveButton.isEnabled != previousSaveEnabled {
            onValidationStateChange()
        }
    }

    private func showValidationError(_ message: String, announce: Bool) {
        validationFeedback.showError(
            message,
            textColor: DevTypeTheme.accentBright,
            priority: .high,
            deduplicate: true,
            announce: announce
        )
    }

    private func conflictMessage(for conflict: SnippetStore.TriggerConflict) -> String {
        switch conflict.kind {
        case .emptyTrigger:
            return loc.s("editor.error.emptyTrigger")
        case .duplicateTrigger:
            return loc.s("editor.error.conflict.duplicate", conflict.trigger)
        case .caseShadow:
            return loc.s("editor.error.conflict.caseShadow", conflict.trigger)
        case .prefixShadow:
            return loc.s(
                "editor.error.conflict.prefixShadow",
                conflict.trigger,
                conflict.blockedTriggerSummary ?? triggerField.stringValue
            )
        }
    }

    @objc private func saveTapped() {
        guard !isBusy else { return }
        let validation = ConflictInlineRenameValidator.validate(
            rawTrigger: triggerField.stringValue,
            slot: item.triggerSlot,
            for: item.snippet,
            in: allGroups,
            detectionEnabled: detectionEnabled
        )
        guard case .valid(let trimmed) = validation else {
            validationFeedback.coordinator.reset(clearHistory: true)
            validateLive(announce: true)
            return
        }
        onSave(trimmed)
    }

    @objc private func removeAliasTapped() {
        guard !isBusy else { return }
        switch item.triggerSlot {
        case .primary:
            return
        case .alias(let raw):
            onRemoveAlias(raw)
        }
    }

    @objc private func cancelTapped() {
        guard !isBusy else { return }
        onCancel()
    }
}

private func conflictSnippetTitle(_ snippet: SnippetModel, loc: LocalizationManager) -> String {
    let title = snippet.displayTitle.trimmingCharacters(in: .whitespacesAndNewlines)
    return title.isEmpty ? loc.s("conflict.resolver.untitled") : title
}
