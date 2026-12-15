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
        case cancel
    }

    enum ChangeFilter: Int, CaseIterable {
        case all = 0
        case added = 1
        case modified = 2
        case removed = 3
    }

    private enum Row {
        case groupHeader(name: String, count: Int)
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
    private var rows: [Row] = []
    private var filterButtons: [(filter: ChangeFilter, button: ThemedButton)] = []
    private let filterStack = NSStackView()
    private let tableView = NSTableView()
    private let emptyLabel = NSTextField(labelWithString: "")
    private let topDivider = DevTypeTheme.makeHairline()
    private let bottomDivider = DevTypeTheme.makeHairline()
    private let toolbarBar = ThemedSurfaceView(background: { DevTypeTheme.cardBackground })
    private let footerBar = ThemedSurfaceView(background: { DevTypeTheme.cardBackground })
    private var actionButtons: [CapsuleButton] = []
    private let keyViewLoopCoordinator = KeyViewLoopCoordinator()
    private var didFinish = false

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
        super.init(nibName: nil, bundle: nil)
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
        filterStack.orientation = .horizontal
        filterStack.spacing = 6
        filterStack.alignment = .centerY
        filterStack.translatesAutoresizingMaskIntoConstraints = false
        buildFilterChips()
        toolbarBar.addSubview(filterStack)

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

            filterStack.leadingAnchor.constraint(equalTo: toolbarBar.leadingAnchor, constant: 20),
            filterStack.centerYAnchor.constraint(equalTo: toolbarBar.centerYAnchor),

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

    private func buildFilterChips() {
        filterButtons.removeAll()
        let specs: [(ChangeFilter, String, Int)] = [
            (.all, loc.s("library.diff.filter.all"), diff.totalChangeCount),
            (.added, loc.s("library.diff.filter.added"), diff.addedCount),
            (.modified, loc.s("library.diff.filter.modified"), diff.modifiedCount),
            (.removed, loc.s("library.diff.filter.removed"), diff.removedCount)
        ]
        for (filter, label, count) in specs {
            let title = "\(label) (\(count))"
            let btn = ThemedButton(background: nil, borderWidth: 1, cornerRadius: 11)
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
                btn.heightAnchor.constraint(equalToConstant: 24),
                btn.widthAnchor.constraint(greaterThanOrEqualToConstant: 64)
            ])
            filterStack.addArrangedSubview(btn)
            filterButtons.append((filter, btn))
        }
    }

    private func buildFooterButtons() -> NSStackView {
        actionButtons.removeAll()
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
            let restoreBtn = CapsuleButton(
                title: loc.s("prefs.snippets.restore.confirm"),
                style: .primary,
                target: self,
                action: #selector(restoreTapped)
            )
            restoreBtn.keyEquivalent = "\r"
            actionButtons.append(restoreBtn)
        }

        let stack = NSStackView(views: actionButtons)
        stack.orientation = .horizontal
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        return stack
    }

    func selectFilter(_ filter: ChangeFilter) {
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
            next.append(.groupHeader(name: group.groupName, count: matching.count))
            for change in matching {
                next.append(.snippetChange(change))
            }
        }
        rows = next
    }

    private func syncFilterUI() {
        emptyLabel.isHidden = !rows.isEmpty
        updateFilterChipStyles()
        tableView.reloadData()
        rebuildKeyViewLoop()
    }

    func focusInitialControl() {
        view.window?.makeFirstResponder(tableView)
    }

    @discardableResult
    func rebuildKeyViewLoop(in window: NSWindow? = nil) -> [NSView] {
        let targetWindow = window ?? (isViewLoaded ? view.window : nil)
        return keyViewLoopCoordinator.update(
            sections: [
                filterButtons.map(\.button),
                [tableView],
                actionButtons
            ],
            in: targetWindow,
            preferredInitialFirstResponder: tableView
        )
    }

    private func applyAppearanceColors() {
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

    @objc private func filterChipTapped(_ sender: NSButton) {
        selectFilter(ChangeFilter(rawValue: sender.tag) ?? .all)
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
        guard rows.indices.contains(row) else { return 54 }
        switch rows[row] {
        case .groupHeader: return 28
        case .snippetChange: return 58
        }
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard rows.indices.contains(row) else { return nil }
        switch rows[row] {
        case .groupHeader(let name, let count):
            let container = NSView()
            let label = DevTypeTheme.makeLabel(
                "\(name) (\(count))",
                style: .caption, weight: .bold,
                color: DevTypeTheme.textSecondary
            )
            label.translatesAutoresizingMaskIntoConstraints = false
            container.addSubview(label)
            NSLayoutConstraint.activate([
                label.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 6),
                label.centerYAnchor.constraint(equalTo: container.centerYAnchor)
            ])
            return container

        case .snippetChange(let change):
            return makeChangeCell(for: change)
        }
    }

    private func makeChangeCell(for change: LibraryDiff.SnippetChange) -> NSView {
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

        NSLayoutConstraint.activate([
            badge.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 10),
            badge.centerYAnchor.constraint(equalTo: card.centerYAnchor),

            titleLabel.topAnchor.constraint(equalTo: card.topAnchor, constant: 8),
            titleLabel.leadingAnchor.constraint(equalTo: badge.trailingAnchor, constant: 10),
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: card.trailingAnchor, constant: -10),

            detailLabel.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 3),
            detailLabel.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
            detailLabel.trailingAnchor.constraint(lessThanOrEqualTo: card.trailingAnchor, constant: -10)
        ])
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
