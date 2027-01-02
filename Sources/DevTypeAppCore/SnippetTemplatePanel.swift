import AppKit
import ExpanderEngine

final class SnippetTemplateKeyablePanel: FormKeyablePanel {
    override var canBecomeMain: Bool { false }
}

/// Sheet listing AI + general snippet templates and curated opt-in starter packs.
enum SnippetTemplatePanel {
    /// Sized once here so the panel and the size lock can never disagree.
    static let panelSize = NSSize(width: 420, height: 480)

    private static let presenter = ModalSheetPresenter(context: "SnippetTemplate")

    static var isOpen: Bool { presenter.isOpen }

    static func present(
        from hostWindow: NSWindow?,
        loc: LocalizationManager = .shared,
        store: SnippetStore = .shared,
        onStarterPackChanged: (() -> Void)? = nil,
        onPick: @escaping (SnippetTemplate) -> Void
    ) {
        if presenter.isOpen { return }
        let panel = SnippetTemplateKeyablePanel(
            contentRect: NSRect(origin: .zero, size: panelSize),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        panel.keyboardPolicy = .palette
        // Usually presented with `beginSheet`, so the host window stays main; taking
        // main-window status here is what the private subclass declined, and this
        // preserves it on both the sheet and the standalone path.
        panel.takesMainWindowStatus = false
        DevTypeTheme.styleFloatingPanel(panel)
        if hostWindow != nil {
            panel.level = .normal
            panel.isMovableByWindowBackground = false
        }

        let controller = SnippetTemplateController(
            loc: loc,
            store: store,
            onStarterPackChanged: onStarterPackChanged,
            onFinish: { template in
                presenter.dismiss {
                    if let template {
                        onPick(template)
                    }
                }
            }
        )
        panel.contentView = controller.view
        // Fixed-size sheet; template titles and hints truncate rather than resizing it.
        panel.dtLockContentSize(panelSize)
        panel.submitHandler = { [weak controller] in
            controller?.useSelectedFromKeyboard()
        }
        panel.cancelHandler = { [weak controller] in
            controller?.cancelFromKeyboard()
        }
        controller.rebuildKeyViewLoop(in: panel)

        presenter.present(window: panel, controller: controller, from: hostWindow) {
            controller.focusTable()
        }
    }

    static func dismiss() {
        presenter.dismiss()
    }
}

// MARK: - Controller

final class SnippetTemplateController: NSViewController, NSTableViewDataSource, NSTableViewDelegate {
    enum Mode: Int {
        case templates = 0
        case starterPacks = 1
    }

    private enum Row {
        case header(String)
        case template(SnippetTemplate)
        case starterPack(StarterPackTemplate)
    }

    private let loc: LocalizationManager
    private let store: SnippetStore
    private let onStarterPackChanged: (() -> Void)?
    private let onFinish: (SnippetTemplate?) -> Void
    private let templateRows: [Row]
    private let starterPackRows: [Row]
    private var mode: Mode = .templates
    private var rows: [Row] {
        mode == .templates ? templateRows : starterPackRows
    }

    let tableView = NSTableView()
    private var modeControl: NSSegmentedControl?
    private var hintLabel: NSTextField?
    private var uninstallButton: CapsuleButton?
    private var cancelButton: CapsuleButton?
    private var useButton: CapsuleButton?
    private let keyViewLoopCoordinator = KeyViewLoopCoordinator()

    var modeControlForTesting: NSSegmentedControl? { modeControl }
    var uninstallButtonForTesting: NSButton? { uninstallButton }
    var useButtonForTesting: NSButton? { useButton }

    init(
        loc: LocalizationManager,
        store: SnippetStore = .shared,
        onStarterPackChanged: (() -> Void)? = nil,
        onFinish: @escaping (SnippetTemplate?) -> Void
    ) {
        self.loc = loc
        self.store = store
        self.onStarterPackChanged = onStarterPackChanged
        self.onFinish = onFinish
        var built: [Row] = [.header(loc.s("manager.template.section.ai"))]
        built += SnippetTemplateCatalog.aiTemplates.map { .template($0) }
        built.append(.header(loc.s("manager.template.section.general")))
        built += SnippetTemplateCatalog.generalTemplates.map { .template($0) }
        self.templateRows = built
        self.starterPackRows = SnippetTemplateCatalog.starterPacks.map { .starterPack($0) }
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func loadView() {
        let glass = GlassContainerView(
            cornerRadius: DevTypeTheme.Radius.panel,
            tint: DevTypeTheme.accent.withAlphaComponent(0.09),
            material: .popover
        )
        glass.frame = NSRect(origin: .zero, size: SnippetTemplatePanel.panelSize)
        let root = glass.contentView

        let badge = IconBadgeView(
            symbol: "square.on.square",
            tint: DevTypeTheme.accent,
            size: 34,
            pointSize: 15
        )
        let title = DevTypeTheme.makeLabel(
            loc.s("manager.template.title"),
            style: .headline, weight: .bold,
            color: DevTypeTheme.textPrimary
        )
        title.translatesAutoresizingMaskIntoConstraints = false

        let segmented = NSSegmentedControl(
            labels: [
                loc.s("manager.template.tab.templates"),
                loc.s("manager.template.tab.starterPacks")
            ],
            trackingMode: .selectOne,
            target: self,
            action: #selector(modeChanged(_:))
        )
        segmented.selectedSegment = Mode.templates.rawValue
        segmented.segmentStyle = .rounded
        segmented.translatesAutoresizingMaskIntoConstraints = false
        modeControl = segmented

        let subtitle = DevTypeTheme.makeLabel(
            loc.s("manager.template.subtitle"),
            style: .caption2,
            color: DevTypeTheme.textSecondary,
            wrapping: true
        )
        subtitle.translatesAutoresizingMaskIntoConstraints = false

        let aiHint = DevTypeTheme.makeLabel(
            loc.s("manager.template.ai.hint"),
            style: .micro,
            color: DevTypeTheme.textTertiary,
            wrapping: true
        )
        aiHint.translatesAutoresizingMaskIntoConstraints = false
        hintLabel = aiHint

        tableView.headerView = nil
        tableView.dtBindRowHeight(base: 36)
        tableView.backgroundColor = .clear
        tableView.gridStyleMask = []
        tableView.usesAlternatingRowBackgroundColors = false
        tableView.allowsEmptySelection = false
        // macOS 27.0 raises "The row at 0 is not floating" when `rowHeight` changes under a floating
        // group row, which every text-size change does. The headers scroll with their templates.
        tableView.floatsGroupRows = false
        tableView.selectionHighlightStyle = .regular
        tableView.dataSource = self
        tableView.delegate = self
        tableView.target = self
        tableView.doubleAction = #selector(useSelected)
        tableView.setAccessibilityLabel(loc.s("manager.template.title"))
        if tableView.tableColumns.isEmpty {
            tableView.addTableColumn(NSTableColumn(identifier: NSUserInterfaceItemIdentifier("template")))
        }

        let scroll = NSScrollView()
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.hasVerticalScroller = true
        scroll.borderType = .noBorder
        scroll.drawsBackground = false
        scroll.documentView = tableView

        let uninstall = CapsuleButton(
            title: loc.s("manager.starterPack.uninstall"),
            symbol: "trash",
            style: .destructive,
            target: self,
            action: #selector(uninstallSelectedStarterPack)
        )
        uninstall.isHidden = true
        uninstallButton = uninstall

        let cancel = CapsuleButton(
            title: loc.s("common.cancel"),
            symbol: nil,
            style: .secondary,
            target: self,
            action: #selector(cancelTapped)
        )
        cancelButton = cancel
        let use = CapsuleButton(
            title: loc.s("manager.template.use"),
            symbol: "plus",
            style: .primary,
            target: self,
            action: #selector(useSelected)
        )
        useButton = use
        let buttons = NSStackView(views: [uninstall, cancel, use])
        buttons.orientation = .horizontal
        buttons.spacing = 10
        buttons.translatesAutoresizingMaskIntoConstraints = false

        root.addSubview(badge)
        root.addSubview(title)
        root.addSubview(segmented)
        root.addSubview(subtitle)
        root.addSubview(aiHint)
        root.addSubview(scroll)
        root.addSubview(buttons)

        NSLayoutConstraint.activate([
            badge.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            badge.topAnchor.constraint(equalTo: root.topAnchor, constant: 18),

            title.leadingAnchor.constraint(equalTo: badge.trailingAnchor, constant: 10),
            title.centerYAnchor.constraint(equalTo: badge.centerYAnchor),
            title.trailingAnchor.constraint(lessThanOrEqualTo: root.trailingAnchor, constant: -20),

            segmented.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            segmented.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),
            segmented.topAnchor.constraint(equalTo: badge.bottomAnchor, constant: 12),

            subtitle.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            subtitle.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),
            subtitle.topAnchor.constraint(equalTo: segmented.bottomAnchor, constant: 10),

            aiHint.leadingAnchor.constraint(equalTo: subtitle.leadingAnchor),
            aiHint.trailingAnchor.constraint(equalTo: subtitle.trailingAnchor),
            aiHint.topAnchor.constraint(equalTo: subtitle.bottomAnchor, constant: 6),

            scroll.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 12),
            scroll.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -12),
            scroll.topAnchor.constraint(equalTo: aiHint.bottomAnchor, constant: 10),
            scroll.bottomAnchor.constraint(equalTo: buttons.topAnchor, constant: -14),

            buttons.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),
            buttons.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -18)
        ])

        selectFirstSelectableRow()
        updateActionButtons()

        view = glass
        rebuildKeyViewLoop()
    }

    func selectModeForTesting(_ newMode: Mode) {
        modeControl?.selectedSegment = newMode.rawValue
        switchMode(to: newMode)
    }

    @objc private func modeChanged(_ sender: NSSegmentedControl) {
        let newMode = Mode(rawValue: sender.selectedSegment) ?? .templates
        switchMode(to: newMode)
    }

    private func switchMode(to newMode: Mode) {
        guard mode != newMode else { return }
        mode = newMode
        hintLabel?.stringValue = mode == .templates
            ? loc.s("manager.template.ai.hint")
            : loc.s("manager.starterPack.hint")
        tableView.reloadData()
        selectFirstSelectableRow()
        updateActionButtons()
        rebuildKeyViewLoop()
    }

    private func selectFirstSelectableRow() {
        if let first = rows.firstIndex(where: {
            switch $0 {
            case .header: return false
            case .template, .starterPack: return true
            }
        }) {
            tableView.selectRowIndexes(IndexSet(integer: first), byExtendingSelection: false)
        }
    }

    private func selectedStarterPack() -> StarterPackTemplate? {
        let row = tableView.selectedRow
        guard row >= 0, row < rows.count, case .starterPack(let pack) = rows[row] else {
            return nil
        }
        return pack
    }

    private func updateActionButtons() {
        switch mode {
        case .templates:
            useButton?.title = loc.s("manager.template.use")
            uninstallButton?.isHidden = true
        case .starterPacks:
            guard let pack = selectedStarterPack() else {
                useButton?.title = loc.s("manager.starterPack.install")
                uninstallButton?.isHidden = true
                return
            }
            if let group = store.installedStarterPackGroup(id: pack.id) {
                useButton?.title = group.enabled
                    ? loc.s("manager.starterPack.update")
                    : loc.s("manager.starterPack.enable")
                uninstallButton?.isHidden = false
            } else {
                useButton?.title = loc.s("manager.starterPack.install")
                uninstallButton?.isHidden = true
            }
        }
    }

    @discardableResult
    func rebuildKeyViewLoop(in window: NSWindow? = nil) -> [NSView] {
        var footerSection: [NSView] = []
        if let uninstallButton, !uninstallButton.isHidden {
            footerSection.append(uninstallButton)
        }
        if let cancelButton {
            footerSection.append(cancelButton)
        }
        if let useButton {
            footerSection.append(useButton)
        }
        let targetWindow = window ?? (isViewLoaded ? view.window : nil)
        return keyViewLoopCoordinator.update(
            sections: [
                [tableView],
                footerSection
            ],
            in: targetWindow,
            preferredInitialFirstResponder: tableView
        )
    }

    func focusTable() {
        view.window?.makeFirstResponder(tableView)
    }

    func cancelFromKeyboard() { cancelTapped() }

    func useSelectedFromKeyboard() { useSelected() }

    @objc private func cancelTapped() { onFinish(nil) }

    @objc private func useSelected() {
        let row = tableView.selectedRow
        guard row >= 0, row < rows.count else { return }
        switch rows[row] {
        case .header:
            return
        case .template(let template):
            onFinish(template)
        case .starterPack(let pack):
            performStarterPackPrimaryAction(for: pack, selectedRow: row)
        }
    }

    private func performStarterPackPrimaryAction(for pack: StarterPackTemplate, selectedRow: Int) {
        if let installed = store.installedStarterPackGroup(id: pack.id), !installed.enabled {
            _ = store.setStarterPackEnabled(true, packID: pack.id)
        } else {
            do {
                _ = try store.installStarterPack(pack.descriptor, mode: .merge)
            } catch {
                DevTypeAlert.warn(
                    title: loc.s("manager.starterPack.error.title"),
                    message: error.localizedDescription,
                    window: view.window
                )
                return
            }
        }
        tableView.reloadData()
        if selectedRow >= 0, selectedRow < rows.count {
            tableView.selectRowIndexes(IndexSet(integer: selectedRow), byExtendingSelection: false)
        }
        updateActionButtons()
        rebuildKeyViewLoop()
        onStarterPackChanged?()
    }

    @objc private func uninstallSelectedStarterPack() {
        let selectedRow = tableView.selectedRow
        guard let pack = selectedStarterPack() else { return }
        _ = store.uninstallStarterPack(id: pack.id)
        tableView.reloadData()
        if selectedRow >= 0, selectedRow < rows.count {
            tableView.selectRowIndexes(IndexSet(integer: selectedRow), byExtendingSelection: false)
        }
        updateActionButtons()
        rebuildKeyViewLoop()
        onStarterPackChanged?()
    }

    // MARK: Table

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableViewSelectionDidChange(_ notification: Notification) {
        updateActionButtons()
        rebuildKeyViewLoop()
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        switch rows[row] {
        case .header(let title):
            let label = DevTypeTheme.makeLabel(
                title.uppercased(),
                style: .tiny, weight: .semibold,
                color: DevTypeTheme.textTertiary
            )
            label.translatesAutoresizingMaskIntoConstraints = false
            let wrap = NSView()
            wrap.addSubview(label)
            NSLayoutConstraint.activate([
                label.leadingAnchor.constraint(equalTo: wrap.leadingAnchor, constant: 8),
                label.trailingAnchor.constraint(equalTo: wrap.trailingAnchor, constant: -8),
                label.bottomAnchor.constraint(equalTo: wrap.bottomAnchor, constant: -2)
            ])
            wrap.dtApplyRowAccessibility(RowAccessibilityDescriptor(role: .staticText, label: title))
            return wrap

        case .template(let template):
            let cell = TemplateRowView()
            cell.configure(
                title: loc.s(template.titleKey),
                trigger: template.trigger,
                symbol: template.symbol,
                isAI: template.section == .ai
            )
            return cell

        case .starterPack(let pack):
            let cell = StarterPackRowView()
            let installedGroup = store.installedStarterPackGroup(id: pack.id)
            cell.configure(
                title: pack.title(loc: loc),
                description: pack.description(loc: loc),
                countText: loc.s("manager.starterPack.count", pack.snippetCount),
                previewText: pack.previewTriggers.joined(separator: "  ·  "),
                symbol: pack.symbol,
                statusText: installedGroup.map {
                    $0.enabled
                        ? loc.s("manager.starterPack.status.installed")
                        : loc.s("manager.starterPack.status.disabled")
                },
                statusTint: installedGroup?.enabled == true ? DevTypeTheme.statusGreen : DevTypeTheme.statusGray
            )
            return cell
        }
    }

    func tableView(_ tableView: NSTableView, isGroupRow row: Int) -> Bool {
        if case .header = rows[row] { return true }
        return false
    }

    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool {
        switch rows[row] {
        case .header: return false
        case .template, .starterPack: return true
        }
    }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        let snapshot = ThemeEngine.currentSnapshot
        switch rows[row] {
        case .header: return snapshot.rowHeight(base: 26)
        case .template: return snapshot.rowHeight(base: 38)
        case .starterPack: return snapshot.rowHeight(base: 84)
        }
    }
}

// MARK: - Rows

private final class StarterPackRowView: NSTableCellView {
    private let iconView = NSImageView()
    private let titleLabel = DevTypeTheme.makeLabel("", style: .callout, weight: .semibold, color: DevTypeTheme.textPrimary)
    private let countPill = PillBadgeView(text: "", tint: DevTypeTheme.accent, style: .micro, weight: .semibold)
    private let statusPill = PillBadgeView(text: "", tint: DevTypeTheme.statusGreen, style: .micro, weight: .semibold)
    private let descriptionLabel = DevTypeTheme.makeLabel("", style: .caption2, color: DevTypeTheme.textSecondary, wrapping: true)
    private let previewLabel = DevTypeTheme.makeLabel("", style: .micro, family: .monospaced, color: DevTypeTheme.textTertiary)

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        iconView.translatesAutoresizingMaskIntoConstraints = false
        iconView.imageScaling = .scaleProportionallyUpOrDown
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.lineBreakMode = .byTruncatingTail
        descriptionLabel.translatesAutoresizingMaskIntoConstraints = false
        descriptionLabel.maximumNumberOfLines = 2
        descriptionLabel.lineBreakMode = .byTruncatingTail
        previewLabel.translatesAutoresizingMaskIntoConstraints = false
        previewLabel.lineBreakMode = .byTruncatingTail

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let headerRow = NSStackView(views: [iconView, titleLabel, spacer, statusPill, countPill])
        headerRow.orientation = .horizontal
        headerRow.alignment = .centerY
        headerRow.spacing = 6
        headerRow.translatesAutoresizingMaskIntoConstraints = false

        let contentStack = NSStackView(views: [headerRow, descriptionLabel, previewLabel])
        contentStack.orientation = .vertical
        contentStack.alignment = .leading
        contentStack.spacing = 3
        contentStack.translatesAutoresizingMaskIntoConstraints = false

        addSubview(contentStack)

        NSLayoutConstraint.activate([
            iconView.widthAnchor.constraint(equalToConstant: 14),
            iconView.heightAnchor.constraint(equalToConstant: 14),

            contentStack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            contentStack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            contentStack.centerYAnchor.constraint(equalTo: centerYAnchor),
            headerRow.widthAnchor.constraint(equalTo: contentStack.widthAnchor),
            descriptionLabel.widthAnchor.constraint(equalTo: contentStack.widthAnchor),
            previewLabel.widthAnchor.constraint(equalTo: contentStack.widthAnchor)
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(
        title: String,
        description: String,
        countText: String,
        previewText: String,
        symbol: String,
        statusText: String?,
        statusTint: NSColor
    ) {
        titleLabel.stringValue = title
        descriptionLabel.stringValue = description
        previewLabel.stringValue = previewText
        countPill.update(text: countText, tint: DevTypeTheme.accent)
        if let statusText {
            statusPill.isHidden = false
            statusPill.update(text: statusText, tint: statusTint)
        } else {
            statusPill.isHidden = true
        }
        iconView.image = DevTypeTheme.tintedSymbol(
            symbol,
            size: 13,
            weight: .semibold,
            color: DevTypeTheme.accent
        )
        let axSummary = [title, countText, statusText, description]
            .compactMap { $0 }
            .joined(separator: ", ")
        dtApplyRowAccessibility(
            RowAccessibilityDescriptor(
                role: .row,
                label: axSummary
            )
        )
    }
}

private final class TemplateRowView: NSTableCellView {
    private let iconView = NSImageView()
    private let titleLabel = DevTypeTheme.makeLabel("", style: .callout, weight: .medium, color: DevTypeTheme.textPrimary)
    private let triggerPill = PillBadgeView(text: "", tint: DevTypeTheme.accent, style: .micro, weight: .bold, family: .monospaced)

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        iconView.translatesAutoresizingMaskIntoConstraints = false
        iconView.imageScaling = .scaleProportionallyUpOrDown
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.lineBreakMode = .byTruncatingTail

        addSubview(iconView)
        addSubview(titleLabel)
        addSubview(triggerPill)

        NSLayoutConstraint.activate([
            iconView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 14),
            iconView.heightAnchor.constraint(equalToConstant: 14),

            titleLabel.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 8),
            titleLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: triggerPill.leadingAnchor, constant: -8),

            triggerPill.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            triggerPill.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(title: String, trigger: String, symbol: String, isAI: Bool) {
        titleLabel.stringValue = title
        triggerPill.update(text: trigger, tint: isAI ? DevTypeTheme.statusBlue : DevTypeTheme.accent)
        iconView.image = DevTypeTheme.tintedSymbol(
            symbol,
            size: 12,
            weight: .semibold,
            color: isAI ? DevTypeTheme.statusBlue : DevTypeTheme.textSecondary
        )
        dtApplyRowAccessibility(
            RowAccessibilityDescriptor(
                role: .row,
                label: "\(title), \(trigger)"
            )
        )
    }
}
