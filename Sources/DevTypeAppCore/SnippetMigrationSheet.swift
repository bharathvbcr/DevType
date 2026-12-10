import AppKit
import ExpanderEngine

/// Guided three-step AppKit migration sheet presented by `SnippetImportFlow.present`.
///
/// Steps:
/// 1. Choose Source — six source tiles (`DevType JSON`, `Raycast`, `Alfred`, `TextExpander`,
///    `Espanso`, `CSV Spreadsheet`) with localized export guidance and filtered file picker.
/// 2. Map Columns (CSV only) — header-row toggle, delimiter & preset selectors, per-column
///    role dropdowns (`Trigger`, `Replacement`, `Title`, `Group`, `Ignore`), and live sample rows.
/// 3. Preview & Import — embeds `SnippetImportPreviewSheet` with detected-format badge,
///    inline `ImportNote` warning banner, diff table, and `ImportMode` selection.
final class SnippetMigrationSheet: NSViewController {

    static func present(
        from window: NSWindow?,
        store: SnippetStore,
        onCommit: @escaping (SnippetStore.ImportPreview, SnippetStore.ImportMode) -> Void,
        onCancel: @escaping () -> Void
    ) {
        let vc = SnippetMigrationSheet(
            hostWindow: window,
            store: store,
            onCommit: onCommit,
            onCancel: onCancel
        )
        let sheetWindow = NSWindow(contentViewController: vc)
        let title = LocalizationManager.shared.s("import.wizard.title")
        sheetWindow.title = title
        sheetWindow.styleMask = [.titled, .closable, .resizable]
        sheetWindow.setContentSize(NSSize(width: 760, height: 580))
        sheetWindow.minSize = NSSize(width: 680, height: 500)
        DevTypeTheme.styleWindow(sheetWindow, title: title)

        if let window {
            window.beginSheet(sheetWindow)
        } else {
            sheetWindow.center()
            WindowOrdering.makeKeyAndOrderFront(sheetWindow, context: "SnippetMigrationWizard")
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    private weak var hostWindow: NSWindow?
    private let store: SnippetStore
    private let onCommit: (SnippetStore.ImportPreview, SnippetStore.ImportMode) -> Void
    private let onCancel: () -> Void
    private let loc = LocalizationManager.shared

    private(set) var state = SnippetMigrationWizardState()
    private var didFinish = false

    // Chrome containers
    private let stepIndicatorRow = NSStackView()
    private let bodyContainer = NSView()
    private let footerStatusDot = NSView()
    private let footerStatusLabel = DevTypeTheme.makeLabel("", font: DevTypeTheme.font(11.5), color: DevTypeTheme.textSecondary)
    private let footerStatusStack = NSStackView()
    private var backButton: CapsuleButton!
    private var cancelButton: CapsuleButton!
    private var primaryButton: CapsuleButton!

    // Step 1 controls
    private var sourceTileViews: [SnippetMigrationWizardState.SourceOption: SourceTileView] = [:]
    private let hintBodyLabel = DevTypeTheme.makeLabel("", font: DevTypeTheme.font(12), color: DevTypeTheme.textSecondary, wrapping: true)

    // Step 2 controls (CSV Mapper)
    private let csvSummaryLabel = DevTypeTheme.makeLabel("", font: DevTypeTheme.font(12), color: DevTypeTheme.textSecondary)
    private let headerCheckbox = NSButton(checkboxWithTitle: "", target: nil, action: nil)
    private let delimiterPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let presetPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let csvTableContainer = NSView()
    private var columnRolePopups: [NSPopUpButton] = []

    // Step 3 embedded preview VC
    private var embeddedPreviewVC: SnippetImportPreviewSheet?

    init(
        hostWindow: NSWindow?,
        store: SnippetStore,
        onCommit: @escaping (SnippetStore.ImportPreview, SnippetStore.ImportMode) -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.hostWindow = hostWindow
        self.store = store
        self.onCommit = onCommit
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

        // Top Header + 3-Step Indicator
        let headerContainer = NSView()
        headerContainer.translatesAutoresizingMaskIntoConstraints = false
        headerContainer.wantsLayer = true
        headerContainer.layer?.backgroundColor = DevTypeTheme.cardBackground.cgColor

        let titleLabel = DevTypeTheme.makeLabel(
            loc.s("import.wizard.title"),
            font: DevTypeTheme.font(16, .bold),
            color: DevTypeTheme.textPrimary
        )
        titleLabel.translatesAutoresizingMaskIntoConstraints = false

        stepIndicatorRow.orientation = .horizontal
        stepIndicatorRow.alignment = .centerY
        stepIndicatorRow.spacing = 10
        stepIndicatorRow.translatesAutoresizingMaskIntoConstraints = false

        let topSeparator = makeSeparator()

        headerContainer.addSubview(titleLabel)
        headerContainer.addSubview(stepIndicatorRow)
        headerContainer.addSubview(topSeparator)

        // Body Container
        bodyContainer.translatesAutoresizingMaskIntoConstraints = false

        // Footer Bar
        let footerContainer = NSView()
        footerContainer.translatesAutoresizingMaskIntoConstraints = false
        footerContainer.wantsLayer = true
        footerContainer.layer?.backgroundColor = DevTypeTheme.cardBackground.cgColor

        let bottomSeparator = makeSeparator()

        footerStatusDot.wantsLayer = true
        footerStatusDot.layer?.cornerRadius = 4
        footerStatusDot.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            footerStatusDot.widthAnchor.constraint(equalToConstant: 8),
            footerStatusDot.heightAnchor.constraint(equalToConstant: 8)
        ])

        footerStatusStack.orientation = .horizontal
        footerStatusStack.alignment = .centerY
        footerStatusStack.spacing = 7
        footerStatusStack.addArrangedSubview(footerStatusDot)
        footerStatusStack.addArrangedSubview(footerStatusLabel)
        footerStatusStack.translatesAutoresizingMaskIntoConstraints = false

        backButton = CapsuleButton(
            title: loc.s("import.wizard.action.back"),
            style: .secondary,
            target: self,
            action: #selector(backTapped)
        )
        cancelButton = CapsuleButton(
            title: loc.s("common.cancel"),
            style: .secondary,
            target: self,
            action: #selector(cancelTapped)
        )
        primaryButton = CapsuleButton(
            title: loc.s("import.wizard.source.chooseFile"),
            style: .primary,
            target: self,
            action: #selector(primaryTapped)
        )

        let buttonsRow = NSStackView(views: [backButton, cancelButton, primaryButton])
        buttonsRow.orientation = .horizontal
        buttonsRow.spacing = 8
        buttonsRow.translatesAutoresizingMaskIntoConstraints = false

        footerContainer.addSubview(bottomSeparator)
        footerContainer.addSubview(footerStatusStack)
        footerContainer.addSubview(buttonsRow)

        root.addSubview(headerContainer)
        root.addSubview(bodyContainer)
        root.addSubview(footerContainer)

        NSLayoutConstraint.activate([
            headerContainer.topAnchor.constraint(equalTo: root.topAnchor),
            headerContainer.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            headerContainer.trailingAnchor.constraint(equalTo: root.trailingAnchor),

            titleLabel.topAnchor.constraint(equalTo: headerContainer.topAnchor, constant: 18),
            titleLabel.leadingAnchor.constraint(equalTo: headerContainer.leadingAnchor, constant: 24),

            stepIndicatorRow.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 12),
            stepIndicatorRow.leadingAnchor.constraint(equalTo: headerContainer.leadingAnchor, constant: 24),
            stepIndicatorRow.trailingAnchor.constraint(equalTo: headerContainer.trailingAnchor, constant: -24),
            stepIndicatorRow.bottomAnchor.constraint(equalTo: headerContainer.bottomAnchor, constant: -14),

            topSeparator.leadingAnchor.constraint(equalTo: headerContainer.leadingAnchor),
            topSeparator.trailingAnchor.constraint(equalTo: headerContainer.trailingAnchor),
            topSeparator.bottomAnchor.constraint(equalTo: headerContainer.bottomAnchor),
            topSeparator.heightAnchor.constraint(equalToConstant: 1),

            bodyContainer.topAnchor.constraint(equalTo: headerContainer.bottomAnchor, constant: 16),
            bodyContainer.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 24),
            bodyContainer.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -24),
            bodyContainer.bottomAnchor.constraint(equalTo: footerContainer.topAnchor, constant: -14),

            footerContainer.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            footerContainer.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            footerContainer.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            footerContainer.heightAnchor.constraint(equalToConstant: 60),

            bottomSeparator.topAnchor.constraint(equalTo: footerContainer.topAnchor),
            bottomSeparator.leadingAnchor.constraint(equalTo: footerContainer.leadingAnchor),
            bottomSeparator.trailingAnchor.constraint(equalTo: footerContainer.trailingAnchor),
            bottomSeparator.heightAnchor.constraint(equalToConstant: 1),

            footerStatusStack.leadingAnchor.constraint(equalTo: footerContainer.leadingAnchor, constant: 24),
            footerStatusStack.centerYAnchor.constraint(equalTo: footerContainer.centerYAnchor),
            footerStatusStack.trailingAnchor.constraint(lessThanOrEqualTo: buttonsRow.leadingAnchor, constant: -12),

            buttonsRow.trailingAnchor.constraint(equalTo: footerContainer.trailingAnchor, constant: -24),
            buttonsRow.centerYAnchor.constraint(equalTo: footerContainer.centerYAnchor)
        ])

        view = root
        renderCurrentStep()
    }

    // MARK: - Step Rendering

    private func renderCurrentStep() {
        rebuildStepIndicator()
        clearBody()

        switch state.step {
        case .chooseSource:
            renderChooseSourceStep()
            backButton.isHidden = true
            primaryButton.title = loc.s("import.wizard.source.chooseFile")
            primaryButton.isEnabled = true
            footerStatusStack.isHidden = true

        case .mapColumns:
            renderMapColumnsStep()
            backButton.isHidden = false
            primaryButton.title = loc.s("import.wizard.action.continuePreview")
            updateCSVValidationFooter()

        case .preview:
            renderPreviewStep()
            backButton.isHidden = false
            primaryButton.title = loc.s("import.preview.confirm")
            primaryButton.isEnabled = state.preview != nil
            footerStatusStack.isHidden = true
        }
    }

    private func rebuildStepIndicator() {
        for subview in stepIndicatorRow.arrangedSubviews {
            stepIndicatorRow.removeArrangedSubview(subview)
            subview.removeFromSuperview()
        }

        let steps: [(SnippetMigrationWizardState.Step, String)] = [
            (.chooseSource, loc.s("import.wizard.step.source")),
            (.mapColumns, loc.s("import.wizard.step.columns")),
            (.preview, loc.s("import.wizard.step.preview"))
        ]

        for (idx, (step, title)) in steps.enumerated() {
            let isCompleted = step.rawValue < state.step.rawValue
            let isActive = step == state.step

            let badge = NSView()
            badge.wantsLayer = true
            badge.layer?.cornerRadius = 10
            badge.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                badge.widthAnchor.constraint(equalToConstant: 20),
                badge.heightAnchor.constraint(equalToConstant: 20)
            ])

            if isCompleted {
                badge.layer?.backgroundColor = DevTypeTheme.statusGreen.withAlphaComponent(0.18).cgColor
                badge.layer?.borderWidth = 1
                badge.layer?.borderColor = DevTypeTheme.statusGreen.withAlphaComponent(0.45).cgColor
                let check = NSImageView()
                check.image = DevTypeTheme.tintedSymbol("checkmark", size: 10, weight: .bold, color: DevTypeTheme.statusGreen)
                check.translatesAutoresizingMaskIntoConstraints = false
                badge.addSubview(check)
                NSLayoutConstraint.activate([
                    check.centerXAnchor.constraint(equalTo: badge.centerXAnchor),
                    check.centerYAnchor.constraint(equalTo: badge.centerYAnchor)
                ])
            } else if isActive {
                badge.layer?.backgroundColor = DevTypeTheme.accent.cgColor
                let num = DevTypeTheme.makeLabel("\(step.rawValue)", font: DevTypeTheme.font(11, .semibold), color: .white)
                num.translatesAutoresizingMaskIntoConstraints = false
                badge.addSubview(num)
                NSLayoutConstraint.activate([
                    num.centerXAnchor.constraint(equalTo: badge.centerXAnchor),
                    num.centerYAnchor.constraint(equalTo: badge.centerYAnchor)
                ])
            } else {
                badge.layer?.backgroundColor = DevTypeTheme.cardBackground.cgColor
                badge.layer?.borderWidth = 1
                badge.layer?.borderColor = DevTypeTheme.hairline.cgColor
                let num = DevTypeTheme.makeLabel("\(step.rawValue)", font: DevTypeTheme.font(11, .medium), color: DevTypeTheme.textTertiary)
                num.translatesAutoresizingMaskIntoConstraints = false
                badge.addSubview(num)
                NSLayoutConstraint.activate([
                    num.centerXAnchor.constraint(equalTo: badge.centerXAnchor),
                    num.centerYAnchor.constraint(equalTo: badge.centerYAnchor)
                ])
            }

            let labelColor: NSColor = isActive ? DevTypeTheme.accentBright : (isCompleted ? DevTypeTheme.textSecondary : DevTypeTheme.textTertiary)
            let labelWeight: NSFont.Weight = isActive ? .semibold : .medium
            let label = DevTypeTheme.makeLabel(title, font: DevTypeTheme.font(12.5, labelWeight), color: labelColor)

            let item = NSStackView(views: [badge, label])
            item.orientation = .horizontal
            item.alignment = .centerY
            item.spacing = 7
            stepIndicatorRow.addArrangedSubview(item)

            if idx < steps.count - 1 {
                let divider = makeSeparator()
                divider.setContentHuggingPriority(.defaultLow, for: .horizontal)
                NSLayoutConstraint.activate([
                    divider.heightAnchor.constraint(equalToConstant: 1),
                    divider.widthAnchor.constraint(greaterThanOrEqualToConstant: 24)
                ])
                stepIndicatorRow.addArrangedSubview(divider)
            }
        }
    }

    private func clearBody() {
        if let child = embeddedPreviewVC {
            child.view.removeFromSuperview()
            child.removeFromParent()
            embeddedPreviewVC = nil
        }
        for subview in bodyContainer.subviews {
            subview.removeFromSuperview()
        }
    }

    // MARK: - Step 1: Choose Source

    private func renderChooseSourceStep() {
        let heading = DevTypeTheme.makeLabel(
            loc.s("import.wizard.source.heading"),
            font: DevTypeTheme.font(18, .semibold),
            color: DevTypeTheme.textPrimary
        )
        let subtitle = DevTypeTheme.makeLabel(
            loc.s("import.wizard.source.subtitle"),
            font: DevTypeTheme.font(12),
            color: DevTypeTheme.textSecondary
        )

        sourceTileViews.removeAll()
        let options = SnippetMigrationWizardState.SourceOption.allCases
        let row1Options = Array(options.prefix(3))
        let row2Options = Array(options.dropFirst(3))

        let row1 = NSStackView(views: row1Options.map { makeSourceTile($0) })
        row1.orientation = .horizontal
        row1.distribution = .fillEqually
        row1.spacing = 12

        let row2 = NSStackView(views: row2Options.map { makeSourceTile($0) })
        row2.orientation = .horizontal
        row2.distribution = .fillEqually
        row2.spacing = 12

        let grid = NSStackView(views: [row1, row2])
        grid.orientation = .vertical
        grid.spacing = 12
        grid.translatesAutoresizingMaskIntoConstraints = false

        // Localized Export Hint Card
        let hintCard = GlassCardView(
            cornerRadius: DevTypeTheme.Radius.control,
            tint: DevTypeTheme.accent.withAlphaComponent(0.06)
        )
        hintCard.translatesAutoresizingMaskIntoConstraints = false

        let hintTitle = DevTypeTheme.makeLabel(
            loc.s("import.wizard.source.hint.title"),
            font: DevTypeTheme.font(11.5, .semibold),
            color: DevTypeTheme.accentBright
        )
        hintBodyLabel.stringValue = loc.s(state.selectedSource.hintKey)

        let hintStack = NSStackView(views: [hintTitle, hintBodyLabel])
        hintStack.orientation = .vertical
        hintStack.alignment = .leading
        hintStack.spacing = 4
        hintStack.translatesAutoresizingMaskIntoConstraints = false
        hintCard.contentView.addSubview(hintStack)
        NSLayoutConstraint.activate([
            hintStack.topAnchor.constraint(equalTo: hintCard.contentView.topAnchor, constant: 12),
            hintStack.bottomAnchor.constraint(equalTo: hintCard.contentView.bottomAnchor, constant: -12),
            hintStack.leadingAnchor.constraint(equalTo: hintCard.contentView.leadingAnchor, constant: 14),
            hintStack.trailingAnchor.constraint(equalTo: hintCard.contentView.trailingAnchor, constant: -14)
        ])

        let mainStack = NSStackView(views: [heading, subtitle, grid, hintCard])
        mainStack.orientation = .vertical
        mainStack.alignment = .leading
        mainStack.spacing = 12
        mainStack.setCustomSpacing(4, after: heading)
        mainStack.setCustomSpacing(16, after: subtitle)
        mainStack.setCustomSpacing(16, after: grid)
        mainStack.translatesAutoresizingMaskIntoConstraints = false

        bodyContainer.addSubview(mainStack)
        NSLayoutConstraint.activate([
            mainStack.topAnchor.constraint(equalTo: bodyContainer.topAnchor),
            mainStack.leadingAnchor.constraint(equalTo: bodyContainer.leadingAnchor),
            mainStack.trailingAnchor.constraint(equalTo: bodyContainer.trailingAnchor),
            grid.widthAnchor.constraint(equalTo: mainStack.widthAnchor),
            row1.widthAnchor.constraint(equalTo: grid.widthAnchor),
            row2.widthAnchor.constraint(equalTo: grid.widthAnchor),
            hintCard.widthAnchor.constraint(equalTo: mainStack.widthAnchor)
        ])

        updateSourceTileSelection()
    }

    private func makeSourceTile(_ option: SnippetMigrationWizardState.SourceOption) -> NSView {
        let tile = SourceTileView(
            option: option,
            title: loc.s(option.titleKey),
            subtitle: loc.s(option.subtitleKey),
            symbol: option.symbolName,
            onSelect: { [weak self] selected in
                self?.state.selectSource(selected)
                self?.updateSourceTileSelection()
            },
            onDoubleClick: { [weak self] selected in
                self?.state.selectSource(selected)
                self?.updateSourceTileSelection()
                self?.openFilePickerForSelectedSource()
            }
        )
        sourceTileViews[option] = tile
        return tile
    }

    private func updateSourceTileSelection() {
        for (option, tile) in sourceTileViews {
            tile.isSelected = (option == state.selectedSource)
        }
        hintBodyLabel.stringValue = loc.s(state.selectedSource.hintKey)
    }

    // MARK: - Step 2: Map CSV Columns

    private func renderMapColumnsStep() {
        guard let sample = state.csvPreview, let mapping = state.csvMapping else { return }

        let heading = DevTypeTheme.makeLabel(
            loc.s("import.wizard.csv.heading"),
            font: DevTypeTheme.font(18, .semibold),
            color: DevTypeTheme.textPrimary
        )
        csvSummaryLabel.stringValue = loc.s("import.wizard.csv.summary", sample.fileName, sample.totalRowCount)

        // Compact Horizontal Options Bar
        let optionsCard = GlassCardView(
            cornerRadius: DevTypeTheme.Radius.control,
            tint: DevTypeTheme.cardBackground
        )
        optionsCard.translatesAutoresizingMaskIntoConstraints = false

        headerCheckbox.title = loc.s("import.wizard.csv.firstRowHeader")
        headerCheckbox.state = mapping.hasHeaderRow ? .on : .off
        headerCheckbox.target = self
        headerCheckbox.action = #selector(csvOptionsChanged)
        headerCheckbox.translatesAutoresizingMaskIntoConstraints = false

        let delimiterLabel = DevTypeTheme.makeLabel(
            loc.s("import.wizard.csv.delimiter"),
            font: DevTypeTheme.font(11.5, .medium),
            color: DevTypeTheme.textSecondary
        )
        delimiterPopup.removeAllItems()
        delimiterPopup.addItem(withTitle: loc.s("import.wizard.csv.delimiter.comma"))
        delimiterPopup.addItem(withTitle: loc.s("import.wizard.csv.delimiter.semicolon"))
        delimiterPopup.addItem(withTitle: loc.s("import.wizard.csv.delimiter.tab"))
        delimiterPopup.selectItem(at: delimiterIndex(for: mapping.delimiter))
        delimiterPopup.target = self
        delimiterPopup.action = #selector(csvOptionsChanged)
        delimiterPopup.setAccessibilityLabel(loc.s("import.wizard.csv.delimiter"))

        let presetLabel = DevTypeTheme.makeLabel(
            loc.s("import.wizard.csv.preset"),
            font: DevTypeTheme.font(11.5, .medium),
            color: DevTypeTheme.textSecondary
        )
        presetPopup.removeAllItems()
        presetPopup.addItem(withTitle: loc.s("import.wizard.csv.preset.custom"))
        presetPopup.addItem(withTitle: loc.s("import.wizard.csv.preset.devtype"))
        presetPopup.addItem(withTitle: loc.s("import.wizard.csv.preset.textexpander"))
        presetPopup.selectItem(at: presetIndex(for: state.selectedPreset))
        presetPopup.target = self
        presetPopup.action = #selector(csvPresetChanged)
        presetPopup.setAccessibilityLabel(loc.s("import.wizard.csv.preset"))

        let rightControls = NSStackView(views: [delimiterLabel, delimiterPopup, presetLabel, presetPopup])
        rightControls.orientation = .horizontal
        rightControls.alignment = .centerY
        rightControls.spacing = 8
        rightControls.setCustomSpacing(16, after: delimiterPopup)
        rightControls.translatesAutoresizingMaskIntoConstraints = false

        optionsCard.contentView.addSubview(headerCheckbox)
        optionsCard.contentView.addSubview(rightControls)
        NSLayoutConstraint.activate([
            optionsCard.heightAnchor.constraint(equalToConstant: 44),
            headerCheckbox.leadingAnchor.constraint(equalTo: optionsCard.contentView.leadingAnchor, constant: 12),
            headerCheckbox.centerYAnchor.constraint(equalTo: optionsCard.contentView.centerYAnchor),
            rightControls.trailingAnchor.constraint(equalTo: optionsCard.contentView.trailingAnchor, constant: -12),
            rightControls.centerYAnchor.constraint(equalTo: optionsCard.contentView.centerYAnchor),
            rightControls.leadingAnchor.constraint(greaterThanOrEqualTo: headerCheckbox.trailingAnchor, constant: 12)
        ])

        // Interactive Column Mapping Table Container
        csvTableContainer.wantsLayer = true
        csvTableContainer.layer?.cornerRadius = DevTypeTheme.Radius.control
        csvTableContainer.layer?.borderWidth = 1
        csvTableContainer.layer?.borderColor = DevTypeTheme.hairline.cgColor
        csvTableContainer.layer?.backgroundColor = DevTypeTheme.cardBackgroundSolid.cgColor
        csvTableContainer.layer?.masksToBounds = true
        csvTableContainer.translatesAutoresizingMaskIntoConstraints = false

        rebuildCSVMappingTable()

        let headerStack = NSStackView(views: [heading, csvSummaryLabel])
        headerStack.orientation = .vertical
        headerStack.alignment = .leading
        headerStack.spacing = 3
        headerStack.translatesAutoresizingMaskIntoConstraints = false

        bodyContainer.addSubview(headerStack)
        bodyContainer.addSubview(optionsCard)
        bodyContainer.addSubview(csvTableContainer)

        NSLayoutConstraint.activate([
            headerStack.topAnchor.constraint(equalTo: bodyContainer.topAnchor),
            headerStack.leadingAnchor.constraint(equalTo: bodyContainer.leadingAnchor),
            headerStack.trailingAnchor.constraint(equalTo: bodyContainer.trailingAnchor),

            optionsCard.topAnchor.constraint(equalTo: headerStack.bottomAnchor, constant: 12),
            optionsCard.leadingAnchor.constraint(equalTo: bodyContainer.leadingAnchor),
            optionsCard.trailingAnchor.constraint(equalTo: bodyContainer.trailingAnchor),

            csvTableContainer.topAnchor.constraint(equalTo: optionsCard.bottomAnchor, constant: 12),
            csvTableContainer.leadingAnchor.constraint(equalTo: bodyContainer.leadingAnchor),
            csvTableContainer.trailingAnchor.constraint(equalTo: bodyContainer.trailingAnchor),
            csvTableContainer.bottomAnchor.constraint(equalTo: bodyContainer.bottomAnchor)
        ])
    }

    private func rebuildCSVMappingTable() {
        for subview in csvTableContainer.subviews {
            subview.removeFromSuperview()
        }
        columnRolePopups.removeAll()

        guard let sample = state.csvPreview, let mapping = state.csvMapping else { return }
        let visibleColumns = max(1, min(sample.columnCount, 8))

        let scrollView = NSScrollView()
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.hasHorizontalScroller = sample.columnCount > 5
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder

        let contentStack = NSStackView()
        contentStack.orientation = .vertical
        contentStack.alignment = .leading
        contentStack.spacing = 0
        contentStack.translatesAutoresizingMaskIntoConstraints = false

        // Column Role Dropdown Row
        let headerRow = NSStackView()
        headerRow.orientation = .horizontal
        headerRow.distribution = .fillEqually
        headerRow.spacing = 8
        headerRow.edgeInsets = NSEdgeInsets(top: 10, left: 10, bottom: 10, right: 10)
        headerRow.wantsLayer = true
        headerRow.layer?.backgroundColor = DevTypeTheme.cardBackground.cgColor

        let roles = SnippetImporter.CSVMapping.ColumnRole.allCases
        for col in 0..<visibleColumns {
            let role = mapping.role(for: col)
            let isRequiredRole = (role == .trigger || role == .replacement)

            let colStack = NSStackView()
            colStack.orientation = .vertical
            colStack.alignment = .leading
            colStack.spacing = 4

            let headerCaption = col < sample.headers.count && !sample.headers[col].isEmpty
                ? sample.headers[col]
                : loc.s("import.wizard.csv.column.fallback", col + 1)
            let captionLabel = DevTypeTheme.makeLabel(
                headerCaption,
                font: DevTypeTheme.font(10.5, .medium),
                color: isRequiredRole ? DevTypeTheme.accentBright : DevTypeTheme.textTertiary
            )
            captionLabel.lineBreakMode = .byTruncatingTail

            let popup = NSPopUpButton(frame: .zero, pullsDown: false)
            popup.tag = col
            for itemRole in roles {
                popup.addItem(withTitle: localizedRoleTitle(itemRole))
            }
            if let roleIndex = roles.firstIndex(of: role) {
                popup.selectItem(at: roleIndex)
            }
            popup.target = self
            popup.action = #selector(columnRoleChanged(_:))
            popup.setAccessibilityLabel(headerCaption)

            if isRequiredRole {
                popup.wantsLayer = true
                popup.layer?.cornerRadius = 6
                popup.layer?.borderWidth = 1
                popup.layer?.borderColor = DevTypeTheme.accent.withAlphaComponent(0.6).cgColor
                popup.layer?.backgroundColor = DevTypeTheme.accent.withAlphaComponent(0.14).cgColor
            }

            columnRolePopups.append(popup)
            colStack.addArrangedSubview(captionLabel)
            colStack.addArrangedSubview(popup)
            headerRow.addArrangedSubview(colStack)
        }

        contentStack.addArrangedSubview(headerRow)
        let headerSep = makeSeparator()
        contentStack.addArrangedSubview(headerSep)

        // Live Sample Rows
        for row in sample.sampleRows {
            let rowStack = NSStackView()
            rowStack.orientation = .horizontal
            rowStack.distribution = .fillEqually
            rowStack.spacing = 8
            rowStack.edgeInsets = NSEdgeInsets(top: 8, left: 10, bottom: 8, right: 10)

            for col in 0..<visibleColumns {
                let rawValue = col < row.count ? row[col] : ""
                let singleLine = rawValue
                    .replacingOccurrences(of: "\r\n", with: " ")
                    .replacingOccurrences(of: "\n", with: " ")
                let role = mapping.role(for: col)

                let cellContainer = NSView()
                cellContainer.translatesAutoresizingMaskIntoConstraints = false

                if role == .trigger, !singleLine.isEmpty {
                    let pill = PillBadgeView(
                        text: singleLine,
                        tint: DevTypeTheme.accent,
                        font: DevTypeTheme.mono(11, .bold),
                        truncates: true
                    )
                    pill.maximumWidth = 140
                    cellContainer.addSubview(pill)
                    NSLayoutConstraint.activate([
                        pill.leadingAnchor.constraint(equalTo: cellContainer.leadingAnchor),
                        pill.centerYAnchor.constraint(equalTo: cellContainer.centerYAnchor),
                        pill.trailingAnchor.constraint(lessThanOrEqualTo: cellContainer.trailingAnchor),
                        cellContainer.heightAnchor.constraint(greaterThanOrEqualToConstant: 22)
                    ])
                } else {
                    let color: NSColor = (role == .replacement)
                        ? DevTypeTheme.textPrimary
                        : (role == .ignore ? DevTypeTheme.textTertiary : DevTypeTheme.textSecondary)
                    let label = DevTypeTheme.makeLabel(
                        singleLine,
                        font: DevTypeTheme.font(12),
                        color: color
                    )
                    label.lineBreakMode = .byTruncatingTail
                    label.translatesAutoresizingMaskIntoConstraints = false
                    cellContainer.addSubview(label)
                    NSLayoutConstraint.activate([
                        label.leadingAnchor.constraint(equalTo: cellContainer.leadingAnchor),
                        label.trailingAnchor.constraint(equalTo: cellContainer.trailingAnchor),
                        label.centerYAnchor.constraint(equalTo: cellContainer.centerYAnchor),
                        cellContainer.heightAnchor.constraint(greaterThanOrEqualToConstant: 22)
                    ])
                }

                rowStack.addArrangedSubview(cellContainer)
            }

            contentStack.addArrangedSubview(rowStack)
            let rowSep = makeSeparator()
            contentStack.addArrangedSubview(rowSep)
            NSLayoutConstraint.activate([
                rowStack.widthAnchor.constraint(equalTo: contentStack.widthAnchor),
                rowSep.widthAnchor.constraint(equalTo: contentStack.widthAnchor),
                rowSep.heightAnchor.constraint(equalToConstant: 1)
            ])
        }

        scrollView.documentView = contentStack
        csvTableContainer.addSubview(scrollView)
        NSLayoutConstraint.activate([
            scrollView.topAnchor.constraint(equalTo: csvTableContainer.topAnchor),
            scrollView.leadingAnchor.constraint(equalTo: csvTableContainer.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: csvTableContainer.trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: csvTableContainer.bottomAnchor),

            contentStack.topAnchor.constraint(equalTo: scrollView.contentView.topAnchor),
            contentStack.leadingAnchor.constraint(equalTo: scrollView.contentView.leadingAnchor),
            contentStack.widthAnchor.constraint(greaterThanOrEqualTo: scrollView.contentView.widthAnchor),
            headerRow.widthAnchor.constraint(equalTo: contentStack.widthAnchor),
            headerSep.widthAnchor.constraint(equalTo: contentStack.widthAnchor),
            headerSep.heightAnchor.constraint(equalToConstant: 1)
        ])
    }

    private func updateCSVValidationFooter() {
        footerStatusStack.isHidden = false
        let valid = state.canContinueFromColumnMapping
        primaryButton.isEnabled = valid
        footerStatusDot.layer?.backgroundColor = (valid ? DevTypeTheme.statusGreen : DevTypeTheme.statusOrange).cgColor
        footerStatusLabel.stringValue = valid
            ? loc.s("import.wizard.csv.status.valid")
            : loc.s("import.wizard.csv.status.invalid")
    }

    // MARK: - Step 3: Preview & Import

    private func renderPreviewStep() {
        guard let preview = state.preview else { return }
        let previewVC = SnippetImportPreviewSheet(
            preview: preview,
            embeddedInWizard: true,
            onConfirm: { _ in },
            onCancel: nil
        )
        addChild(previewVC)
        previewVC.view.translatesAutoresizingMaskIntoConstraints = false
        bodyContainer.addSubview(previewVC.view)
        NSLayoutConstraint.activate([
            previewVC.view.topAnchor.constraint(equalTo: bodyContainer.topAnchor),
            previewVC.view.leadingAnchor.constraint(equalTo: bodyContainer.leadingAnchor),
            previewVC.view.trailingAnchor.constraint(equalTo: bodyContainer.trailingAnchor),
            previewVC.view.bottomAnchor.constraint(equalTo: bodyContainer.bottomAnchor)
        ])
        embeddedPreviewVC = previewVC
    }

    // MARK: - Actions

    @objc private func backTapped() {
        state.goBack()
        renderCurrentStep()
    }

    @objc private func cancelTapped() {
        finishCancelledIfNeeded()
        closeSheet()
    }

    @objc private func primaryTapped() {
        switch state.step {
        case .chooseSource:
            openFilePickerForSelectedSource()
        case .mapColumns:
            guard let url = state.selectedURL, let mapping = state.csvMapping, mapping.isValid else {
                return
            }
            prepareAndAdvanceToPreview(url: url, csvMapping: mapping, fromCSVMapping: true)
        case .preview:
            guard let preview = state.preview else { return }
            let mode = embeddedPreviewVC?.selectedImportMode ?? .merge
            didFinish = true
            closeSheet()
            onCommit(preview, mode)
        }
    }

    @objc private func csvOptionsChanged() {
        guard let url = state.selectedURL else { return }
        let delimiter = delimiter(forIndex: delimiterPopup.indexOfSelectedItem)
        let hasHeader = (headerCheckbox.state == .on)

        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let sample = try SnippetImporter.previewCSV(
                    at: url,
                    delimiter: delimiter,
                    hasHeaderRow: hasHeader
                )
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    self.state.updateCSVSample(sample, keepingDelimiter: delimiter, hasHeaderRow: hasHeader)
                    self.csvSummaryLabel.stringValue = self.loc.s(
                        "import.wizard.csv.summary",
                        sample.fileName,
                        sample.totalRowCount
                    )
                    self.rebuildCSVMappingTable()
                    self.updateCSVValidationFooter()
                }
            } catch {
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    DevTypeAlert.warn(
                        title: self.loc.s("alert.import.failed.title"),
                        message: SnippetImportFlow.failureMessage(for: error, loc: self.loc),
                        window: self.view.window ?? self.hostWindow
                    )
                }
            }
        }
    }

    @objc private func csvPresetChanged() {
        let preset = preset(forIndex: presetPopup.indexOfSelectedItem)
        state.applyCSVPreset(preset)
        if let mapping = state.csvMapping {
            headerCheckbox.state = mapping.hasHeaderRow ? .on : .off
        }
        rebuildCSVMappingTable()
        updateCSVValidationFooter()
    }

    @objc private func columnRoleChanged(_ sender: NSPopUpButton) {
        let roles = SnippetImporter.CSVMapping.ColumnRole.allCases
        let selectedIndex = sender.indexOfSelectedItem
        guard roles.indices.contains(selectedIndex) else { return }
        state.assignColumn(sender.tag, role: roles[selectedIndex])
        presetPopup.selectItem(at: presetIndex(for: state.selectedPreset))
        rebuildCSVMappingTable()
        updateCSVValidationFooter()
    }

    // MARK: - File Picker & Background Parsing

    private func openFilePickerForSelectedSource() {
        let option = state.selectedSource
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = option.allowsDirectories
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = option.allowedContentTypes
        panel.prompt = loc.s("alert.import.prompt")
        panel.message = loc.s(option.hintKey)

        if option == .textExpander || option == .espanso {
            let preferredKind: SnippetImporter.SourceKind = option == .textExpander ? .textExpander : .espanso
            if let detected = SnippetImporter.detectedSources().first(where: { $0.kind == preferredKind }) {
                panel.directoryURL = detected.kind == .textExpander
                    ? detected.url.deletingLastPathComponent()
                    : detected.url
            }
        }

        let handler: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard let self, response == .OK, let url = panel.url else { return }
            self.handlePickedURL(url)
        }

        if let sheetWindow = view.window {
            panel.beginSheetModal(for: sheetWindow, completionHandler: handler)
        } else {
            panel.begin(completionHandler: handler)
        }
    }

    private func handlePickedURL(_ url: URL) {
        if SnippetMigrationWizardState.SourceOption.requiresColumnMapping(for: url, source: state.selectedSource) {
            primaryButton.isEnabled = false
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    let sample = try SnippetImporter.previewCSV(at: url)
                    DispatchQueue.main.async { [weak self] in
                        guard let self else { return }
                        self.state.enterCSVMapping(url: url, sample: sample)
                        if self.state.selectedSource == .textExpander, sample.detectedPreset != .devType {
                            self.state.applyCSVPreset(.textExpander)
                        }
                        self.renderCurrentStep()
                    }
                } catch {
                    DispatchQueue.main.async { [weak self] in
                        guard let self else { return }
                        self.primaryButton.isEnabled = true
                        DevTypeAlert.warn(
                            title: self.loc.s("alert.import.failed.title"),
                            message: SnippetImportFlow.failureMessage(for: error, loc: self.loc),
                            window: self.view.window ?? self.hostWindow
                        )
                    }
                }
            }
        } else {
            prepareAndAdvanceToPreview(url: url, csvMapping: nil, fromCSVMapping: false)
        }
    }

    private func prepareAndAdvanceToPreview(
        url: URL,
        csvMapping: SnippetImporter.CSVMapping?,
        fromCSVMapping: Bool
    ) {
        let progressHost = view.window ?? hostWindow
        let parsingProgress = DevTypeProgressPresentation.present(
            title: loc.s("alert.import.progress.parsing.title"),
            message: loc.s("alert.import.progress.parsing.message"),
            window: progressHost
        )
        primaryButton.isEnabled = false

        DispatchQueue.global(qos: .userInitiated).async { [store] in
            do {
                let plan = try SnippetImportFlow.preparePlan(from: url, csvMapping: csvMapping)
                let preview = store.previewImport(plan)
                DispatchQueue.main.async { [weak self] in
                    parsingProgress.dismiss()
                    guard let self else { return }
                    self.state.enterPreview(url: url, preview: preview, fromCSVMapping: fromCSVMapping)
                    self.renderCurrentStep()
                }
            } catch {
                DispatchQueue.main.async { [weak self] in
                    parsingProgress.dismiss()
                    guard let self else { return }
                    self.primaryButton.isEnabled = self.state.step == .mapColumns
                        ? self.state.canContinueFromColumnMapping
                        : true
                    DevTypeAlert.warn(
                        title: self.loc.s("alert.import.failed.title"),
                        message: SnippetImportFlow.failureMessage(for: error, loc: self.loc),
                        window: self.view.window ?? self.hostWindow
                    )
                }
            }
        }
    }

    // MARK: - Helpers

    func finishCancelledIfNeeded() {
        guard !didFinish else { return }
        didFinish = true
        onCancel()
    }

    private func closeSheet() {
        if let window = view.window, let sheetParent = window.sheetParent {
            sheetParent.endSheet(window)
        } else {
            view.window?.close()
        }
    }

    private func makeSeparator() -> NSView {
        let sep = NSView()
        sep.wantsLayer = true
        sep.layer?.backgroundColor = DevTypeTheme.hairline.cgColor
        sep.translatesAutoresizingMaskIntoConstraints = false
        return sep
    }

    private func localizedRoleTitle(_ role: SnippetImporter.CSVMapping.ColumnRole) -> String {
        switch role {
        case .trigger: return loc.s("import.wizard.csv.role.trigger")
        case .replacement: return loc.s("import.wizard.csv.role.replacement")
        case .title: return loc.s("import.wizard.csv.role.title")
        case .group: return loc.s("import.wizard.csv.role.group")
        case .ignore: return loc.s("import.wizard.csv.role.ignore")
        }
    }

    private func delimiterIndex(for delimiter: SnippetImporter.CSVMapping.Delimiter) -> Int {
        switch delimiter {
        case .comma: return 0
        case .semicolon: return 1
        case .tab: return 2
        }
    }

    private func delimiter(forIndex index: Int) -> SnippetImporter.CSVMapping.Delimiter {
        switch index {
        case 1: return .semicolon
        case 2: return .tab
        default: return .comma
        }
    }

    private func presetIndex(for preset: SnippetImporter.CSVMapping.Preset) -> Int {
        switch preset {
        case .custom: return 0
        case .devType: return 1
        case .textExpander: return 2
        }
    }

    private func preset(forIndex index: Int) -> SnippetImporter.CSVMapping.Preset {
        switch index {
        case 1: return .devType
        case 2: return .textExpander
        default: return .custom
        }
    }
}

// MARK: - Source Tile View

private final class SourceTileView: NSView {
    private let option: SnippetMigrationWizardState.SourceOption
    private let onSelect: (SnippetMigrationWizardState.SourceOption) -> Void
    private let onDoubleClick: (SnippetMigrationWizardState.SourceOption) -> Void
    private let card: GlassCardView

    var isSelected: Bool = false {
        didSet { updateAppearance() }
    }

    init(
        option: SnippetMigrationWizardState.SourceOption,
        title: String,
        subtitle: String,
        symbol: String,
        onSelect: @escaping (SnippetMigrationWizardState.SourceOption) -> Void,
        onDoubleClick: @escaping (SnippetMigrationWizardState.SourceOption) -> Void
    ) {
        self.option = option
        self.onSelect = onSelect
        self.onDoubleClick = onDoubleClick
        self.card = GlassCardView(
            cornerRadius: DevTypeTheme.Radius.control,
            tint: DevTypeTheme.cardBackground
        )
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false

        card.translatesAutoresizingMaskIntoConstraints = false
        addSubview(card)

        let icon = IconBadgeView(symbol: symbol, tint: DevTypeTheme.accent, size: 32, pointSize: 14)
        let titleLabel = DevTypeTheme.makeLabel(title, font: DevTypeTheme.font(13, .semibold), color: DevTypeTheme.textPrimary)
        let subtitleLabel = DevTypeTheme.makeLabel(subtitle, font: DevTypeTheme.font(11), color: DevTypeTheme.textSecondary)
        subtitleLabel.lineBreakMode = .byTruncatingTail

        let textStack = NSStackView(views: [titleLabel, subtitleLabel])
        textStack.orientation = .vertical
        textStack.alignment = .leading
        textStack.spacing = 2

        let row = NSStackView(views: [icon, textStack])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 10
        row.translatesAutoresizingMaskIntoConstraints = false
        card.contentView.addSubview(row)

        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 72),
            card.topAnchor.constraint(equalTo: topAnchor),
            card.leadingAnchor.constraint(equalTo: leadingAnchor),
            card.trailingAnchor.constraint(equalTo: trailingAnchor),
            card.bottomAnchor.constraint(equalTo: bottomAnchor),

            row.leadingAnchor.constraint(equalTo: card.contentView.leadingAnchor, constant: 12),
            row.trailingAnchor.constraint(equalTo: card.contentView.trailingAnchor, constant: -12),
            row.centerYAnchor.constraint(equalTo: card.contentView.centerYAnchor)
        ])

        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel("\(title), \(subtitle)")
        updateAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount >= 2 {
            onDoubleClick(option)
        } else {
            onSelect(option)
        }
    }

    private func updateAppearance() {
        if isSelected {
            card.layer?.borderWidth = 1.5
            card.layer?.borderColor = DevTypeTheme.accent.cgColor
            card.layer?.backgroundColor = DevTypeTheme.accent.withAlphaComponent(0.12).cgColor
        } else {
            card.layer?.borderWidth = 1
            card.layer?.borderColor = DevTypeTheme.hairline.cgColor
            card.layer?.backgroundColor = DevTypeTheme.cardBackground.cgColor
        }
    }
}
