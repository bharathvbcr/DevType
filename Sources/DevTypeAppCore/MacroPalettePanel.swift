import AppKit
import ExpanderEngine

final class MacroPaletteKeyablePanel: FormKeyablePanel {
    override var canBecomeMain: Bool { false }
}

// MARK: - §2: searchable macro palette

//
// Replaces the flat `NSMenu` that `SnippetEditorController.showMacroMenu` used to
// pop. That menu had no descriptions, no examples, no search, no keyboard
// affordance, and exposed nine of the ~45 macros the engine actually understands.
//
// The interaction grammar is deliberately identical to `InlineSearchPanel`, which
// is the app's other keyboard palette: type to filter, ↑/↓ to move, Return to
// commit, Esc to dismiss. Learning one teaches the other.
//
// Presentation note: this is shown as a **sheet on the editor panel**, not as a
// free-floating window. The editor is itself a sheet, and a borderless
// `.nonactivatingPanel` layered over a document-modal session is not reliably
// able to become key. `NSOpenPanel.beginSheetModal(for:)` is already used the
// same way in this editor (the image picker), so nested sheets are a proven path
// here. `present` returns `false` when it cannot present, and the caller falls
// back to the legacy menu.

enum MacroPalettePanel {

    /// Sized once here so the panel and the size lock can never disagree.
    static let panelSize = NSSize(width: 580, height: 440)

    private static let presenter = ModalSheetPresenter(context: "MacroPalette")

    static var isOpen: Bool { presenter.isOpen }

    /// Returns `false` when the palette could not be presented, so the caller can
    /// fall back to a plain menu instead of leaving the button dead.
    @discardableResult
    static func present(
        from hostWindow: NSWindow?,
        loc: LocalizationManager = .shared,
        onInsert: @escaping (MacroDescriptor) -> Void
    ) -> Bool {
        guard let hostWindow else { return false }
        if presenter.isOpen { return true }

        let panel = MacroPaletteKeyablePanel(
            contentRect: NSRect(origin: .zero, size: panelSize),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        panel.keyboardPolicy = .palette
        // Presented with `beginSheet`, so the host window stays main; taking main-window
        // status here is what the private subclass declined, and this preserves it.
        panel.takesMainWindowStatus = false
        DevTypeTheme.styleFloatingPanel(panel)
        // `styleFloatingPanel` raises the level for free-floating palettes; a
        // sheet must sit at normal level or it detaches from its host.
        panel.level = .normal
        panel.isMovableByWindowBackground = false

        let controller = MacroPaletteController(
            loc: loc,
            onPick: { descriptor in
                presenter.dismiss {
                    onInsert(descriptor)
                }
            },
            onCancel: { presenter.dismiss() }
        )
        panel.contentView = controller.view
        controller.attachFocusManager(to: panel)
        // Width and maximum height stay at the declared panel size (theme-scaled); the height
        // follows the catalogue down to 360pt, and overflow scrolls inside the sheet container.
        panel.dtLockContentSize(
            fitting: WindowContentSizeLock.FittingPolicy(
                baseWidth: panelSize.width,
                minHeight: 360,
                maxHeight: panelSize.height
            ),
            scrollContainer: controller.sheetScrollContainer
        )
        panel.submitHandler = { [weak controller] in
            controller?.insertSelected()
        }
        panel.cancelHandler = { [weak controller] in
            controller?.cancelFromKeyboard()
        }

        presenter.present(window: panel, controller: controller, from: hostWindow) {
            DispatchQueue.main.async { controller.focusSearch() }
        }
        return true
    }

    static func dismiss() {
        presenter.dismiss()
    }
}

// MARK: - Rows

/// Flattened list model: category headers interleaved with their macros.
private enum MacroPaletteRow {
    case header(MacroCategory)
    case macro(MacroDescriptor)

    var isSelectable: Bool {
        if case .macro = self { return true }
        return false
    }
}

/// Non-selectable section caption.
private final class MacroCategoryHeaderView: NSView {
    private let label = DevTypeTheme.makeLabel(
        "",
        style: .micro, weight: .bold,
        color: DevTypeTheme.accentBright
    )

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        label.translatesAutoresizingMaskIntoConstraints = false
        label.lineBreakMode = .byTruncatingTail
        addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16),
            label.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -16),
            label.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -4)
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(title: String) {
        label.stringValue = title
        // §4: the header is real structure, not decoration — name it, but keep
        // its children out of the tree so it speaks once.
        dtApplyRowAccessibility(RowAccessibilityDescriptor(role: .staticText, label: title))
    }
}

/// One macro row: name + description on the left, raw token + live example right.
private final class MacroPaletteCellView: NSView {
    private let nameLabel = DevTypeTheme.makeLabel(
        "",
        style: .body, weight: .semibold,
        color: DevTypeTheme.textPrimary
    )
    private let detailLabel = DevTypeTheme.makeLabel(
        "",
        style: .caption2,
        color: DevTypeTheme.textSecondary
    )
    private let tokenLabel = DevTypeTheme.makeLabel(
        "",
        style: .caption2, weight: .medium, family: .monospaced,
        color: DevTypeTheme.accentBright
    )
    private let exampleLabel = DevTypeTheme.makeLabel(
        "",
        style: .caption2, family: .monospaced,
        color: DevTypeTheme.textTertiary
    )

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        for label in [nameLabel, detailLabel, tokenLabel, exampleLabel] {
            label.translatesAutoresizingMaskIntoConstraints = false
            label.lineBreakMode = .byTruncatingTail
        }
        tokenLabel.alignment = .right
        exampleLabel.alignment = .right

        addSubview(nameLabel)
        addSubview(detailLabel)
        addSubview(tokenLabel)
        addSubview(exampleLabel)

        NSLayoutConstraint.activate([
            // Fixed-width right column keeps names aligned across every row,
            // exactly like the trigger/group columns in InlineSearchPanel.
            tokenLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -16),
            tokenLabel.topAnchor.constraint(equalTo: topAnchor, constant: 8),
            tokenLabel.widthAnchor.constraint(equalToConstant: 210),

            exampleLabel.trailingAnchor.constraint(equalTo: tokenLabel.trailingAnchor),
            exampleLabel.topAnchor.constraint(equalTo: tokenLabel.bottomAnchor, constant: 2),
            exampleLabel.widthAnchor.constraint(equalToConstant: 210),

            nameLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16),
            nameLabel.topAnchor.constraint(equalTo: topAnchor, constant: 7),
            nameLabel.trailingAnchor.constraint(equalTo: tokenLabel.leadingAnchor, constant: -12),

            detailLabel.leadingAnchor.constraint(equalTo: nameLabel.leadingAnchor),
            detailLabel.topAnchor.constraint(equalTo: nameLabel.bottomAnchor, constant: 2),
            detailLabel.trailingAnchor.constraint(equalTo: nameLabel.trailingAnchor)
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(with descriptor: MacroDescriptor, loc: LocalizationManager) {
        let name = descriptor.name(using: loc)
        let detail = descriptor.detail(using: loc)
        // The example is produced by the live engine every time the row is drawn,
        // so it can never drift from actual expansion behaviour.
        let example = descriptor.example
        // Multi-line tokens (the fillpart pair) would blow the row height apart.
        let flatToken = descriptor.token
            .replacingOccurrences(of: "\n", with: "⏎")
            .replacingOccurrences(of: "\t", with: "⇥")

        nameLabel.stringValue = name
        detailLabel.stringValue = detail
        tokenLabel.stringValue = flatToken
        exampleLabel.stringValue = example
        tokenLabel.toolTip = flatToken
        detailLabel.toolTip = detail
        exampleLabel.toolTip = example.isEmpty ? nil : example

        // §4: four bare NSTextFields in a plain NSView announce nothing. Collapse
        // the row into a single labelled element carrying the token and example.
        dtApplyRowAccessibility(
            RowAccessibilityDescriptor(
                role: .row,
                label: loc.s("ax.macroRow", name, flatToken),
                value: example.isEmpty ? detail : loc.s("ax.macroRow.example", example),
                help: loc.s("ax.macroRow.help")
            )
        )
    }
}

// MARK: - Controller

final class MacroPaletteController: AccessiblePanelController,
    NSTableViewDataSource,
    NSTableViewDelegate,
    NSTextFieldDelegate {
    private let loc: LocalizationManager
    private let onPick: (MacroDescriptor) -> Void
    private let onCancel: () -> Void

    private var rows: [MacroPaletteRow] = []
    private var selection = 0
    private var hasLoadedInitialRows = false

    let sheetScrollContainer = ThemedSheetScrollContainer()
    let searchField = ThemedTextField(style: .headline, weight: .light, minimumHeight: 24)
    let tableView = NSTableView()
    let scrollView = NSScrollView()
    private let focusManager = WindowFocusManager()
    let countLabel = DevTypeTheme.makeLabel(
        "",
        style: .micro, weight: .medium,
        color: DevTypeTheme.textTertiary
    )
    let emptyState = NSView()
    private(set) var footerStack: NSStackView?

    private static let headerRowHeight: CGFloat = 26
    private static let macroRowHeight: CGFloat = 46

    override var keyViewLoopSections: [[NSView]] {
        [[searchField, tableView]]
    }

    override var preferredInitialFocusView: NSView? {
        searchField
    }

    init(
        loc: LocalizationManager,
        announcementCoordinator: VoiceOverAnnouncementCoordinator = VoiceOverAnnouncementCoordinator(),
        onPick: @escaping (MacroDescriptor) -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.loc = loc
        self.onPick = onPick
        self.onCancel = onCancel
        super.init(announcementCoordinator: announcementCoordinator)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func loadView() {
        let glass = GlassContainerView(
            cornerRadius: DevTypeTheme.Radius.panel,
            tint: DevTypeTheme.accent.withAlphaComponent(0.10),
            material: .popover
        )
        glass.frame = NSRect(origin: .zero, size: MacroPalettePanel.panelSize)
        let root = glass.contentView
        root.addSubview(sheetScrollContainer)

        let body = sheetScrollContainer.bodyView
        let footer = sheetScrollContainer.footerView

        // MARK: Search row

        let badge = IconBadgeView(symbol: "curlybraces", tint: DevTypeTheme.accent, size: 30, pointSize: 14)
        let titleLabel = DevTypeTheme.makeLabel(
            loc.s("macro.palette.title"),
            style: .subheadline, weight: .bold,
            color: DevTypeTheme.textPrimary
        )
        titleLabel.translatesAutoresizingMaskIntoConstraints = false

        searchField.setThemedPlaceholder(loc.s("macro.palette.search"))
        searchField.delegate = self
        searchField.textColor = DevTypeTheme.textPrimary
        searchField.isBezeled = false
        searchField.drawsBackground = false
        searchField.focusRingType = .none
        // §4: the visual caption is a separate view, so VoiceOver cannot infer it.
        searchField.setAccessibilityLabel(loc.s("ax.macroPalette.search"))

        body.addSubview(badge)
        body.addSubview(titleLabel)
        body.addSubview(searchField)

        let divider = DevTypeTheme.makeHairline()
        body.addSubview(divider)

        // MARK: Results

        let resultsContainer = NSView()
        resultsContainer.translatesAutoresizingMaskIntoConstraints = false
        body.addSubview(resultsContainer)

        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder
        scrollView.drawsBackground = false

        tableView.headerView = nil
        tableView.dtBindRowHeight(base: Self.macroRowHeight)
        tableView.intercellSpacing = NSSize(width: 0, height: 2)
        tableView.backgroundColor = .clear
        tableView.selectionHighlightStyle = .regular
        tableView.dataSource = self
        tableView.delegate = self
        tableView.target = self
        tableView.doubleAction = #selector(insertSelected)
        tableView.addTableColumn(NSTableColumn(identifier: NSUserInterfaceItemIdentifier("macro")))
        tableView.setAccessibilityLabel(loc.s("ax.macroPalette"))
        scrollView.documentView = tableView
        resultsContainer.addSubview(scrollView)

        setupEmptyState(in: resultsContainer)

        // MARK: Footer — same key-cap grammar as InlineSearchPanel

        let footerDivider = DevTypeTheme.makeHairline()
        footer.addSubview(footerDivider)

        let navigateCap = KeyCapView("↑↓")
        let navigateLabel = DevTypeTheme.makeLabel(
            loc.s("macro.palette.hint.navigate"),
            style: .micro, weight: .medium,
            color: DevTypeTheme.textTertiary
        )
        let insertCap = KeyCapView("↩")
        let insertLabel = DevTypeTheme.makeLabel(
            loc.s("macro.palette.hint.insert"),
            style: .micro, weight: .medium,
            color: DevTypeTheme.textTertiary
        )
        let closeCap = KeyCapView("esc")
        let closeLabel = DevTypeTheme.makeLabel(
            loc.s("macro.palette.hint.close"),
            style: .micro, weight: .medium,
            color: DevTypeTheme.textTertiary
        )

        let footerStack = NSStackView(views: [
            navigateCap, navigateLabel, insertCap, insertLabel, closeCap, closeLabel
        ])
        footerStack.orientation = .horizontal
        footerStack.alignment = .centerY
        footerStack.spacing = 6
        footerStack.translatesAutoresizingMaskIntoConstraints = false
        footerStack.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        footerStack.setClippingResistancePriority(.defaultLow, for: .horizontal)
        self.footerStack = footerStack

        countLabel.translatesAutoresizingMaskIntoConstraints = false
        countLabel.setContentHuggingPriority(.required, for: .horizontal)
        countLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        footer.addSubview(footerStack)
        footer.addSubview(countLabel)

        let bodyFillHeight = body.heightAnchor.constraint(
            greaterThanOrEqualTo: sheetScrollContainer.scrollView.contentView.heightAnchor
        )
        bodyFillHeight.priority = .defaultHigh

        NSLayoutConstraint.activate([
            sheetScrollContainer.topAnchor.constraint(equalTo: root.topAnchor),
            sheetScrollContainer.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            sheetScrollContainer.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            sheetScrollContainer.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            bodyFillHeight,

            badge.leadingAnchor.constraint(equalTo: body.leadingAnchor, constant: 18),
            badge.topAnchor.constraint(equalTo: body.topAnchor, constant: 16),
            titleLabel.leadingAnchor.constraint(equalTo: badge.trailingAnchor, constant: 10),
            titleLabel.centerYAnchor.constraint(equalTo: badge.centerYAnchor),
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: body.trailingAnchor, constant: -18),

            searchField.topAnchor.constraint(equalTo: badge.bottomAnchor, constant: 12),
            searchField.leadingAnchor.constraint(equalTo: body.leadingAnchor, constant: 18),
            searchField.trailingAnchor.constraint(equalTo: body.trailingAnchor, constant: -18),

            divider.topAnchor.constraint(equalTo: searchField.bottomAnchor, constant: 10),
            divider.leadingAnchor.constraint(equalTo: body.leadingAnchor, constant: 14),
            divider.trailingAnchor.constraint(equalTo: body.trailingAnchor, constant: -14),

            resultsContainer.topAnchor.constraint(equalTo: divider.bottomAnchor, constant: 4),
            resultsContainer.leadingAnchor.constraint(equalTo: body.leadingAnchor),
            resultsContainer.trailingAnchor.constraint(equalTo: body.trailingAnchor),
            resultsContainer.bottomAnchor.constraint(equalTo: body.bottomAnchor, constant: -4),
            resultsContainer.heightAnchor.constraint(greaterThanOrEqualToConstant: 280),

            scrollView.topAnchor.constraint(equalTo: resultsContainer.topAnchor),
            scrollView.leadingAnchor.constraint(equalTo: resultsContainer.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: resultsContainer.trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: resultsContainer.bottomAnchor),

            footerDivider.topAnchor.constraint(equalTo: footer.topAnchor),
            footerDivider.leadingAnchor.constraint(equalTo: footer.leadingAnchor, constant: 14),
            footerDivider.trailingAnchor.constraint(equalTo: footer.trailingAnchor, constant: -14),

            footerStack.topAnchor.constraint(equalTo: footerDivider.bottomAnchor, constant: 8),
            footerStack.leadingAnchor.constraint(equalTo: footer.leadingAnchor, constant: 16),
            footerStack.trailingAnchor.constraint(lessThanOrEqualTo: countLabel.leadingAnchor, constant: -12),
            footerStack.bottomAnchor.constraint(equalTo: footer.bottomAnchor, constant: -10),

            countLabel.trailingAnchor.constraint(equalTo: footer.trailingAnchor, constant: -16),
            countLabel.centerYAnchor.constraint(equalTo: footerStack.centerYAnchor)
        ])

        view = glass
    }

    private func setupEmptyState(in root: NSView) {
        emptyState.translatesAutoresizingMaskIntoConstraints = false
        emptyState.isHidden = true

        let icon = NSImageView()
        icon.translatesAutoresizingMaskIntoConstraints = false
        icon.image = DevTypeTheme.symbol(
            "text.magnifyingglass",
            size: 26,
            weight: .light,
            color: DevTypeTheme.accent.withAlphaComponent(0.7)
        )
        icon.imageScaling = .scaleProportionallyUpOrDown
        icon.setAccessibilityElement(false)

        let title = DevTypeTheme.makeLabel(
            loc.s("macro.palette.empty"),
            style: .body, weight: .semibold,
            color: DevTypeTheme.textSecondary
        )
        title.translatesAutoresizingMaskIntoConstraints = false
        let subtitle = DevTypeTheme.makeLabel(
            loc.s("macro.palette.emptyHint"),
            style: .caption2,
            color: DevTypeTheme.textTertiary
        )
        subtitle.translatesAutoresizingMaskIntoConstraints = false

        let stack = NSStackView(views: [icon, title, subtitle])
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        emptyState.addSubview(stack)
        root.addSubview(emptyState)

        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: emptyState.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: emptyState.centerYAnchor),
            emptyState.leadingAnchor.constraint(equalTo: scrollView.leadingAnchor),
            emptyState.trailingAnchor.constraint(equalTo: scrollView.trailingAnchor),
            emptyState.topAnchor.constraint(equalTo: scrollView.topAnchor),
            emptyState.bottomAnchor.constraint(equalTo: scrollView.bottomAnchor)
        ])
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        if let window = view.window {
            attachFocusManager(to: window)
        }
        announcementCoordinator.reset(clearHistory: true)
        rebuild(announce: false)
        hasLoadedInitialRows = true
    }

    func attachFocusManager(to window: NSWindow) {
        focusManager.attach(
            to: window,
            rootView: view,
            preferredInitialFirstResponder: { [weak self] in self?.searchField }
        )
    }

    func focusSearch() {
        focusInitialControl()
    }

    // MARK: Filtering

    func controlTextDidChange(_ obj: Notification) {
        rebuild(announce: true)
    }

    /// Size of the one macro catalogue. Ranking and the editor menu read the same value.
    private func unifiedMacroCount() -> Int {
        CommandPaletteCatalog.macros.count
    }

    func rebuild(announce: Bool = false) {
        let sections = MacroPaletteRanking.rank(query: searchField.stringValue, loc: loc)
        var newRows: [MacroPaletteRow] = []
        var matchCount = 0
        for section in sections {
            newRows.append(.header(section.category))
            for match in section.matches {
                newRows.append(.macro(match.descriptor))
            }
            matchCount += section.matches.count
        }

        rows = newRows
        tableView.reloadData()
        selection = PaletteSelection.firstSelectableIndex(
            from: 0, step: 1, count: rows.count, isSelectable: { rows[$0].isSelectable }
        ) ?? -1
        PaletteSelection.apply(selection, to: tableView, count: rows.count, scroll: true)
        emptyState.isHidden = matchCount > 0
        scrollView.isHidden = matchCount == 0
        rebuildKeyViewLoop()
        // The denominator is the unified catalogue the ranking just walked.
        countLabel.stringValue = loc.s("macro.palette.count", matchCount, unifiedMacroCount())

        if announce || hasLoadedInitialRows {
            if matchCount == 0 {
                announceCoalesced("\(loc.s("macro.palette.empty")). \(loc.s("macro.palette.emptyHint"))")
            } else {
                announceCoalesced(
                    VoiceOverAnnouncementCoordinator.resultsCountMessage(matchCount, localization: loc)
                )
            }
        }
    }

    // MARK: Selection

    private var selectedDescriptor: MacroDescriptor? {
        guard rows.indices.contains(selection), case .macro(let descriptor) = rows[selection] else {
            return nil
        }
        return descriptor
    }

    // MARK: Keyboard — shared IME-safe palette command dispatch

    func control(
        _ control: NSControl,
        textView: NSTextView,
        doCommandBy commandSelector: Selector
    ) -> Bool {
        ModalSheetKeyboardPolicy.palette.dispatchPaletteCommand(
            commandSelector,
            in: textView,
            actions: ModalSheetPaletteActions(
                moveSelection: { [weak self] delta in
                    self?.moveSelection(by: delta)
                },
                commit: { [weak self] in
                    self?.insertSelected()
                },
                cancel: { [weak self] in
                    self?.onCancel()
                }
            )
        )
    }

    func moveSelection(by delta: Int) {
        let previousSelection = selection
        if let next = PaletteSelection.next(
            from: selection,
            delta: delta,
            count: rows.count,
            isSelectable: { rows[$0].isSelectable }
        ) {
            selection = next
            PaletteSelection.apply(next, to: tableView, count: rows.count, scroll: true)
            if next != previousSelection, case .macro(let descriptor) = rows[next] {
                let flatToken = descriptor.token
                    .replacingOccurrences(of: "\n", with: "⏎")
                    .replacingOccurrences(of: "\t", with: "⇥")
                announceImmediate(loc.s("ax.macroRow", descriptor.name(using: loc), flatToken))
            }
        }
    }

    func cancelFromKeyboard() {
        onCancel()
    }

    @objc func insertSelected() {
        guard let descriptor = selectedDescriptor else { return }
        CommandUsageStatsStore.shared.recordUsage(for: MacroPaletteRanking.usageID(descriptor))
        onPick(descriptor)
    }

    // MARK: Table data source / delegate

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        let snapshot = ThemeEngine.currentSnapshot
        guard rows.indices.contains(row) else { return snapshot.rowHeight(base: Self.macroRowHeight) }
        switch rows[row] {
        case .header: return snapshot.rowHeight(base: Self.headerRowHeight)
        case .macro: return snapshot.rowHeight(base: Self.macroRowHeight)
        }
    }

    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool {
        PaletteSelection.shouldSelect(row: row, count: rows.count) { rows[$0].isSelectable }
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard rows.indices.contains(row) else { return nil }
        switch rows[row] {
        case .header(let category):
            let identifier = NSUserInterfaceItemIdentifier("macroHeader")
            let cell: MacroCategoryHeaderView
            if let reused = tableView.makeView(withIdentifier: identifier, owner: self) as? MacroCategoryHeaderView {
                cell = reused
            } else {
                cell = MacroCategoryHeaderView()
                cell.identifier = identifier
            }
            cell.configure(title: loc.s(category.titleKey))
            return cell
        case .macro(let descriptor):
            let identifier = NSUserInterfaceItemIdentifier("macroCell")
            let cell: MacroPaletteCellView
            if let reused = tableView.makeView(withIdentifier: identifier, owner: self) as? MacroPaletteCellView {
                cell = reused
            } else {
                cell = MacroPaletteCellView()
                cell.identifier = identifier
            }
            cell.configure(with: descriptor, loc: loc)
            return cell
        }
    }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        // A non-selectable row (a section header) must not draw a selection, and a plain
        // `NSTableRowView` is what says so. It is dequeued under its own identifier so both
        // kinds recycle.
        guard rows.indices.contains(row), rows[row].isSelectable else {
            let identifier = NSUserInterfaceItemIdentifier("DevTypePlainRow")
            if let reused = tableView.makeView(withIdentifier: identifier, owner: self) as? NSTableRowView {
                return reused
            }
            let plain = NSTableRowView()
            plain.identifier = identifier
            return plain
        }
        return RoundedSelectionRowView.dequeue(from: tableView, owner: self)
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        let selected = tableView.selectedRow
        guard selected >= 0 else { return }
        selection = selected
    }
}
