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

/// §15: Snippet Import Preview Sheet.
///
/// Previews incoming snippets before committing them to the library,
/// surfacing counts of new/updated/conflicting items and allowing mode selection.
final class SnippetImportPreviewSheet: NSViewController, NSTableViewDataSource, NSTableViewDelegate {
    typealias SnippetImportMode = SnippetStore.ImportMode

    public static func present(
        from window: NSWindow?,
        preview: SnippetStore.ImportPreview,
        onConfirm: @escaping (SnippetImportMode) -> Void,
        onCancel: (() -> Void)? = nil
    ) {
        let vc = SnippetImportPreviewSheet(
            preview: preview,
            onConfirm: onConfirm,
            onCancel: onCancel
        )
        let sheetWindow = NSWindow(contentViewController: vc)
        sheetWindow.title = LocalizationManager.shared.s("import.preview.title")
        sheetWindow.styleMask = [.titled, .closable, .resizable]
        sheetWindow.setContentSize(NSSize(width: 620, height: 480))
        sheetWindow.minSize = NSSize(width: 520, height: 380)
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
    private let onConfirm: (SnippetImportMode) -> Void
    private let onCancel: (() -> Void)?
    private let embeddedInWizard: Bool
    private let loc = LocalizationManager.shared

    private let modePopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let tableView = NSTableView()
    private var didConfirm = false
    private var didCancel = false

    var selectedImportMode: SnippetStore.ImportMode {
        switch modePopup.indexOfSelectedItem {
        case 1: return .skipConflicts
        case 2: return .intoNewGroup
        default: return .merge
        }
    }

    init(
        preview: SnippetStore.ImportPreview,
        embeddedInWizard: Bool = false,
        onConfirm: @escaping (SnippetImportMode) -> Void,
        onCancel: (() -> Void)?
    ) {
        self.preview = preview
        self.embeddedInWizard = embeddedInWizard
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

        let header = DevTypeTheme.makeLabel(
            loc.s("import.preview.title"),
            font: DevTypeTheme.font(16, .bold),
            color: DevTypeTheme.textPrimary
        )
        header.translatesAutoresizingMaskIntoConstraints = false

        let formatBadge = PillBadgeView(
            text: preview.plan.kind.rawValue,
            tint: DevTypeTheme.accent
        )
        formatBadge.translatesAutoresizingMaskIntoConstraints = false

        let countLabel = DevTypeTheme.makeLabel(
            loc.s("import.preview.count", preview.plan.snippetCount, preview.plan.groupCount),
            font: DevTypeTheme.font(12),
            color: DevTypeTheme.textSecondary
        )
        countLabel.translatesAutoresizingMaskIntoConstraints = false

        // Stat Badges Row
        let newCount = preview.newCount
        let updateCount = preview.updateCount
        let conflictCount = preview.conflictCount

        let newPill = PillBadgeView(text: loc.s("import.preview.stat.new", newCount), tint: DevTypeTheme.statusGreen)
        let updatePill = PillBadgeView(text: loc.s("import.preview.stat.updated", updateCount), tint: DevTypeTheme.statusBlue)
        let conflictPill = PillBadgeView(text: loc.s("import.preview.stat.conflicts", conflictCount), tint: conflictCount > 0 ? DevTypeTheme.statusOrange : DevTypeTheme.textTertiary)

        let statsRow = NSStackView(views: [newPill, updatePill, conflictPill])
        statsRow.orientation = .horizontal
        statsRow.spacing = 8
        statsRow.translatesAutoresizingMaskIntoConstraints = false

        // Mode Selector Row
        modePopup.removeAllItems()
        modePopup.addItem(withTitle: loc.s("import.preview.mode.merge"))
        modePopup.addItem(withTitle: loc.s("import.preview.mode.skip"))
        modePopup.addItem(withTitle: loc.s("import.preview.mode.duplicate"))
        modePopup.setAccessibilityLabel(loc.s("import.preview.mode"))
        modePopup.translatesAutoresizingMaskIntoConstraints = false

        let modeLabel = DevTypeTheme.makeLabel(
            loc.s("import.preview.mode"),
            font: DevTypeTheme.font(12, .medium),
            color: DevTypeTheme.textSecondary
        )
        let modeRow = NSStackView(views: [modeLabel, modePopup])
        modeRow.orientation = .horizontal
        modeRow.spacing = 8
        modeRow.translatesAutoresizingMaskIntoConstraints = false

        // Optional inline warning banner for structured ImportNote diagnostics.
        let notesBanner: NSView?
        if !preview.plan.notes.isEmpty {
            let banner = GlassCardView(
                cornerRadius: DevTypeTheme.Radius.control,
                tint: DevTypeTheme.statusOrange.withAlphaComponent(0.10)
            )
            banner.translatesAutoresizingMaskIntoConstraints = false
            banner.layer?.borderColor = DevTypeTheme.statusOrange.withAlphaComponent(0.35).cgColor

            let title = DevTypeTheme.makeLabel(
                loc.s("import.preview.notes.title"),
                font: DevTypeTheme.font(11.5, .semibold),
                color: DevTypeTheme.statusOrange
            )
            let detailsText = preview.plan.notes
                .map { "• " + SnippetImportFlow.localizedNote($0, loc: loc) }
                .joined(separator: "\n")
            let details = DevTypeTheme.makeLabel(
                detailsText,
                font: DevTypeTheme.font(11),
                color: DevTypeTheme.textSecondary,
                wrapping: true
            )
            let stack = NSStackView(views: [title, details])
            stack.orientation = .vertical
            stack.alignment = .leading
            stack.spacing = 4
            stack.translatesAutoresizingMaskIntoConstraints = false
            banner.contentView.addSubview(stack)
            NSLayoutConstraint.activate([
                stack.topAnchor.constraint(equalTo: banner.contentView.topAnchor, constant: 8),
                stack.bottomAnchor.constraint(equalTo: banner.contentView.bottomAnchor, constant: -8),
                stack.leadingAnchor.constraint(equalTo: banner.contentView.leadingAnchor, constant: 10),
                stack.trailingAnchor.constraint(equalTo: banner.contentView.trailingAnchor, constant: -10)
            ])
            notesBanner = banner
        } else {
            notesBanner = nil
        }

        let scroll = NSScrollView()
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        scroll.drawsBackground = false

        tableView.headerView = nil
        tableView.rowHeight = 44
        tableView.intercellSpacing = NSSize(width: 0, height: 4)
        tableView.backgroundColor = .clear
        tableView.selectionHighlightStyle = .none
        tableView.dataSource = self
        tableView.delegate = self
        tableView.addTableColumn(NSTableColumn(identifier: NSUserInterfaceItemIdentifier("importItemCol")))
        scroll.documentView = tableView

        root.addSubview(header)
        root.addSubview(formatBadge)
        root.addSubview(countLabel)
        root.addSubview(statsRow)
        root.addSubview(modeRow)
        if let notesBanner {
            root.addSubview(notesBanner)
        }
        root.addSubview(scroll)

        let topAnchorForScroll = notesBanner?.bottomAnchor ?? statsRow.bottomAnchor
        var constraints: [NSLayoutConstraint] = [
            header.topAnchor.constraint(equalTo: root.topAnchor, constant: embeddedInWizard ? 4 : 16),
            header.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: embeddedInWizard ? 0 : 16),

            formatBadge.leadingAnchor.constraint(equalTo: header.trailingAnchor, constant: 10),
            formatBadge.centerYAnchor.constraint(equalTo: header.centerYAnchor),

            countLabel.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 4),
            countLabel.leadingAnchor.constraint(equalTo: header.leadingAnchor),

            statsRow.topAnchor.constraint(equalTo: countLabel.bottomAnchor, constant: 10),
            statsRow.leadingAnchor.constraint(equalTo: header.leadingAnchor),

            modeRow.leadingAnchor.constraint(greaterThanOrEqualTo: statsRow.trailingAnchor, constant: 12),
            modeRow.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: embeddedInWizard ? 0 : -16),
            modeRow.centerYAnchor.constraint(equalTo: statsRow.centerYAnchor),

            scroll.topAnchor.constraint(equalTo: topAnchorForScroll, constant: 10),
            scroll.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: embeddedInWizard ? 0 : 14),
            scroll.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: embeddedInWizard ? 0 : -14)
        ]

        if let notesBanner {
            constraints.append(contentsOf: [
                notesBanner.topAnchor.constraint(equalTo: statsRow.bottomAnchor, constant: 10),
                notesBanner.leadingAnchor.constraint(equalTo: header.leadingAnchor),
                notesBanner.trailingAnchor.constraint(equalTo: modeRow.trailingAnchor)
            ])
        }

        if embeddedInWizard {
            constraints.append(scroll.bottomAnchor.constraint(equalTo: root.bottomAnchor))
        } else {
            let cancelBtn = CapsuleButton(
                title: loc.s("common.cancel"),
                style: .secondary,
                target: self,
                action: #selector(cancelTapped)
            )

            let confirmBtn = CapsuleButton(
                title: loc.s("import.preview.confirm"),
                style: .primary,
                target: self,
                action: #selector(confirmTapped)
            )

            let buttonsRow = NSStackView(views: [cancelBtn, confirmBtn])
            buttonsRow.orientation = .horizontal
            buttonsRow.spacing = 8
            buttonsRow.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(buttonsRow)

            constraints.append(contentsOf: [
                scroll.bottomAnchor.constraint(equalTo: buttonsRow.topAnchor, constant: -12),
                buttonsRow.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -16),
                buttonsRow.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -14)
            ])
        }

        NSLayoutConstraint.activate(constraints)

        view = root
    }

    @objc private func cancelTapped() {
        finishCancelledIfNeeded()
        closeSheet()
    }

    @objc private func confirmTapped() {
        didConfirm = true
        let mode = selectedImportMode
        closeSheet()
        onConfirm(mode)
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
        preview.items.count
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard preview.items.indices.contains(row) else { return nil }
        let item = preview.items[row]

        let cell = NSTableCellView()
        let pill = PillBadgeView(text: item.snippet.triggerKeyword, tint: DevTypeTheme.accent, font: DevTypeTheme.mono(11, .bold))
        let titleLabel = DevTypeTheme.makeLabel(item.snippet.displayTitle, font: DevTypeTheme.font(12, .medium), color: DevTypeTheme.textPrimary)
        let groupLabel = DevTypeTheme.makeLabel(item.groupName, font: DevTypeTheme.font(10.5), color: DevTypeTheme.textTertiary)

        let statusTint: NSColor
        switch item.status {
        case .isNew: statusTint = DevTypeTheme.statusGreen
        case .isUpdate: statusTint = DevTypeTheme.statusBlue
        case .isConflict: statusTint = DevTypeTheme.statusOrange
        }
        let statusPill = PillBadgeView(text: loc.s(item.status.localizationKey), tint: statusTint)

        let leftStack = NSStackView(views: [pill, titleLabel, groupLabel])
        leftStack.orientation = .horizontal
        leftStack.spacing = 8
        leftStack.alignment = .centerY
        leftStack.translatesAutoresizingMaskIntoConstraints = false

        statusPill.translatesAutoresizingMaskIntoConstraints = false

        cell.addSubview(leftStack)
        cell.addSubview(statusPill)

        NSLayoutConstraint.activate([
            leftStack.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 10),
            leftStack.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            leftStack.trailingAnchor.constraint(lessThanOrEqualTo: statusPill.leadingAnchor, constant: -10),

            statusPill.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -10),
            statusPill.centerYAnchor.constraint(equalTo: cell.centerYAnchor)
        ])

        return cell
    }
}
