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
    private let loc = LocalizationManager.shared

    private let modePopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let tableView = NSTableView()
    private var notesBanner: ImportNotesBannerView?
    private var didConfirm = false
    private var didCancel = false

    var isNotesBannerVisible: Bool { notesBanner != nil }
    var isNotesBannerExpanded: Bool { notesBanner?.isExpanded ?? false }
    var displayedNoteStrings: [String] { notesBanner?.noteStrings ?? [] }

    func toggleNotesBanner() {
        notesBanner?.toggleExpanded()
    }

    init(
        preview: SnippetStore.ImportPreview,
        onConfirm: @escaping (SnippetImportMode) -> Void,
        onCancel: (() -> Void)?
    ) {
        self.preview = preview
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

        root.addSubview(header)
        root.addSubview(countLabel)
        root.addSubview(statsRow)
        root.addSubview(modeRow)

        let bannerTopAnchorView: NSView
        let scrollTopConstant: CGFloat
        if !preview.plan.notes.isEmpty {
            let localizedNotes = preview.plan.notes.map {
                SnippetImportFlow.localizedNote($0, loc: loc)
            }
            let banner = ImportNotesBannerView(notes: localizedNotes, loc: loc)
            banner.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(banner)
            notesBanner = banner
            bannerTopAnchorView = banner
            scrollTopConstant = 10
        } else {
            notesBanner = nil
            bannerTopAnchorView = statsRow
            scrollTopConstant = 12
        }

        root.addSubview(scroll)
        root.addSubview(buttonsRow)

        var constraints: [NSLayoutConstraint] = [
            header.topAnchor.constraint(equalTo: root.topAnchor, constant: 16),
            header.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16),

            countLabel.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 4),
            countLabel.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16),

            statsRow.topAnchor.constraint(equalTo: countLabel.bottomAnchor, constant: 10),
            statsRow.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16),

            modeRow.leadingAnchor.constraint(greaterThanOrEqualTo: statsRow.trailingAnchor, constant: 12),
            modeRow.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -16),
            modeRow.centerYAnchor.constraint(equalTo: statsRow.centerYAnchor),

            scroll.topAnchor.constraint(equalTo: bannerTopAnchorView.bottomAnchor, constant: scrollTopConstant),
            scroll.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 14),
            scroll.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -14),
            scroll.bottomAnchor.constraint(equalTo: buttonsRow.topAnchor, constant: -12),
            scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 120),

            buttonsRow.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -16),
            buttonsRow.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -14)
        ]

        if let banner = notesBanner {
            constraints.append(contentsOf: [
                banner.topAnchor.constraint(equalTo: statsRow.bottomAnchor, constant: 12),
                banner.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16),
                banner.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -16)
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
        let mode: SnippetStore.ImportMode
        switch modePopup.indexOfSelectedItem {
        case 1: mode = .skipConflicts
        case 2: mode = .intoNewGroup
        default: mode = .merge
        }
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

/// Collapsible amber warning banner displaying pre-commit import notes.
/// Adapts live to Light Aqua, Dark Aqua, and Increase Contrast appearances.
private final class ImportNotesBannerView: NSView {
    let noteStrings: [String]
    private let loc: LocalizationManager
    private(set) var isExpanded = true

    private let toggleButton = NSButton()
    private let chevronView = NSImageView()
    private let bodyContainer = NSView()

    override var wantsUpdateLayer: Bool { true }

    init(notes: [String], loc: LocalizationManager) {
        self.noteStrings = notes
        self.loc = loc
        super.init(frame: .zero)
        wantsLayer = true
        buildUI()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let highContrast = DevTypeAccessibility.increaseContrast
            layer?.backgroundColor = DevTypeTheme.statusOrange
                .withAlphaComponent(highContrast ? 0.16 : 0.10).cgColor
            layer?.borderColor = DevTypeTheme.statusOrange
                .withAlphaComponent(highContrast ? 0.70 : 0.30).cgColor
            layer?.borderWidth = highContrast ? 1.5 : 1.0
            layer?.cornerRadius = DevTypeTheme.Radius.card
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    private func buildUI() {
        let symbolConfig = NSImage.SymbolConfiguration(pointSize: 13, weight: .semibold)
        let warningIcon = NSImageView()
        warningIcon.image = NSImage(
            systemSymbolName: "exclamationmark.triangle.fill",
            accessibilityDescription: nil
        )?.withSymbolConfiguration(symbolConfig)
        warningIcon.contentTintColor = DevTypeTheme.statusOrange
        warningIcon.translatesAutoresizingMaskIntoConstraints = false
        warningIcon.setContentHuggingPriority(.required, for: .horizontal)

        let titleText = loc.s("import.preview.notes.title", noteStrings.count)
        let titleLabel = DevTypeTheme.makeLabel(
            titleText,
            font: DevTypeTheme.font(12.5, .semibold),
            color: DevTypeTheme.statusOrange
        )
        titleLabel.translatesAutoresizingMaskIntoConstraints = false

        chevronView.contentTintColor = DevTypeTheme.statusOrange
        chevronView.translatesAutoresizingMaskIntoConstraints = false
        chevronView.setContentHuggingPriority(.required, for: .horizontal)

        let headerContainer = NSView()
        headerContainer.translatesAutoresizingMaskIntoConstraints = false

        toggleButton.title = ""
        toggleButton.isBordered = false
        toggleButton.bezelStyle = .inline
        toggleButton.focusRingType = .default
        toggleButton.target = self
        toggleButton.action = #selector(toggleExpanded)
        toggleButton.setAccessibilityLabel(titleText)
        toggleButton.translatesAutoresizingMaskIntoConstraints = false

        headerContainer.addSubview(warningIcon)
        headerContainer.addSubview(titleLabel)
        headerContainer.addSubview(chevronView)
        headerContainer.addSubview(toggleButton)

        NSLayoutConstraint.activate([
            warningIcon.leadingAnchor.constraint(equalTo: headerContainer.leadingAnchor),
            warningIcon.centerYAnchor.constraint(equalTo: headerContainer.centerYAnchor),

            titleLabel.leadingAnchor.constraint(equalTo: warningIcon.trailingAnchor, constant: 6),
            titleLabel.centerYAnchor.constraint(equalTo: headerContainer.centerYAnchor),
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: chevronView.leadingAnchor, constant: -8),

            chevronView.trailingAnchor.constraint(equalTo: headerContainer.trailingAnchor),
            chevronView.centerYAnchor.constraint(equalTo: headerContainer.centerYAnchor),

            headerContainer.heightAnchor.constraint(greaterThanOrEqualToConstant: 20),

            toggleButton.leadingAnchor.constraint(equalTo: headerContainer.leadingAnchor),
            toggleButton.trailingAnchor.constraint(equalTo: headerContainer.trailingAnchor),
            toggleButton.topAnchor.constraint(equalTo: headerContainer.topAnchor),
            toggleButton.bottomAnchor.constraint(equalTo: headerContainer.bottomAnchor)
        ])

        let listStack = NSStackView()
        listStack.orientation = .vertical
        listStack.alignment = .leading
        listStack.spacing = 4
        listStack.translatesAutoresizingMaskIntoConstraints = false

        for note in noteStrings {
            let label = DevTypeTheme.makeLabel(
                "• \(note)",
                font: DevTypeTheme.font(11.5),
                color: DevTypeTheme.textPrimary
            )
            label.maximumNumberOfLines = 0
            label.lineBreakMode = .byWordWrapping
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            listStack.addArrangedSubview(label)
        }

        bodyContainer.translatesAutoresizingMaskIntoConstraints = false
        if noteStrings.count > 4 {
            let notesScroll = NSScrollView()
            notesScroll.translatesAutoresizingMaskIntoConstraints = false
            notesScroll.hasVerticalScroller = true
            notesScroll.autohidesScrollers = true
            notesScroll.borderType = .noBorder
            notesScroll.drawsBackground = false

            let flippedDoc = FlippedNotesDocumentView()
            flippedDoc.translatesAutoresizingMaskIntoConstraints = false
            flippedDoc.addSubview(listStack)
            notesScroll.documentView = flippedDoc

            bodyContainer.addSubview(notesScroll)
            NSLayoutConstraint.activate([
                notesScroll.topAnchor.constraint(equalTo: bodyContainer.topAnchor),
                notesScroll.leadingAnchor.constraint(equalTo: bodyContainer.leadingAnchor, constant: 18),
                notesScroll.trailingAnchor.constraint(equalTo: bodyContainer.trailingAnchor),
                notesScroll.bottomAnchor.constraint(equalTo: bodyContainer.bottomAnchor),
                notesScroll.heightAnchor.constraint(equalToConstant: 96),

                flippedDoc.leadingAnchor.constraint(equalTo: notesScroll.contentView.leadingAnchor),
                flippedDoc.trailingAnchor.constraint(equalTo: notesScroll.contentView.trailingAnchor),

                listStack.topAnchor.constraint(equalTo: flippedDoc.topAnchor),
                listStack.leadingAnchor.constraint(equalTo: flippedDoc.leadingAnchor),
                listStack.trailingAnchor.constraint(equalTo: flippedDoc.trailingAnchor),
                listStack.bottomAnchor.constraint(equalTo: flippedDoc.bottomAnchor)
            ])
        } else {
            bodyContainer.addSubview(listStack)
            NSLayoutConstraint.activate([
                listStack.topAnchor.constraint(equalTo: bodyContainer.topAnchor),
                listStack.leadingAnchor.constraint(equalTo: bodyContainer.leadingAnchor, constant: 18),
                listStack.trailingAnchor.constraint(equalTo: bodyContainer.trailingAnchor),
                listStack.bottomAnchor.constraint(equalTo: bodyContainer.bottomAnchor)
            ])
        }

        let mainStack = NSStackView(views: [headerContainer, bodyContainer])
        mainStack.orientation = .vertical
        mainStack.alignment = .leading
        mainStack.spacing = 6
        mainStack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(mainStack)

        NSLayoutConstraint.activate([
            mainStack.topAnchor.constraint(equalTo: topAnchor, constant: 10),
            mainStack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            mainStack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            mainStack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -10),
            headerContainer.widthAnchor.constraint(equalTo: mainStack.widthAnchor),
            bodyContainer.widthAnchor.constraint(equalTo: mainStack.widthAnchor)
        ])

        updateDisclosureState()
    }

    @objc func toggleExpanded() {
        isExpanded.toggle()
        updateDisclosureState()
    }

    private func updateDisclosureState() {
        bodyContainer.isHidden = !isExpanded
        let symbolConfig = NSImage.SymbolConfiguration(pointSize: 12, weight: .semibold)
        let symbolName = isExpanded ? "chevron.up" : "chevron.down"
        chevronView.image = NSImage(
            systemSymbolName: symbolName,
            accessibilityDescription: nil
        )?.withSymbolConfiguration(symbolConfig)
        toggleButton.setAccessibilityHelp(
            loc.s(isExpanded ? "import.preview.notes.toggle.collapse" : "import.preview.notes.toggle.expand")
        )
    }
}

private final class FlippedNotesDocumentView: NSView {
    override var isFlipped: Bool { true }
}
