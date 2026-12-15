import AppKit
import ExpanderEngine

final class BulkTriggerEditKeyablePanel: FormKeyablePanel {
    override var canBecomeMain: Bool { false }
}

/// Confirmed options returned by `BulkTriggerEditSheet`.
struct BulkTriggerEditOptions: Equatable {
    var prefix: String
    var suffix: String
    var skipTriggerless: Bool
}

/// Per-snippet preview state rendered in `BulkTriggerEditSheet`.
enum BulkTriggerPreviewState: Equatable {
    case changed(before: String, after: String)
    case unchanged(trigger: String)
    case skippedTriggerless
}

/// One row in the live preview list for `BulkTriggerEditSheet`.
struct BulkTriggerPreviewRow: Equatable {
    let snippetID: UUID
    let title: String
    let state: BulkTriggerPreviewState
}

/// Pure planning model for bulk trigger prefix/suffix edits.
///
/// Aligns with `TriggerPrefixIndex` and `AbbreviationMatcher`, where snippets with an
/// empty `triggerKeyword` are inactive by design and skipped by default unless the user
/// explicitly opts in.
struct BulkTriggerEditPlan: Equatable {
    let rows: [BulkTriggerPreviewRow]
    let changedCount: Int
    let skippedCount: Int
    let triggerlessCount: Int
    let canApply: Bool

    static func updatedTrigger(
        for currentTrigger: String,
        prefix: String,
        suffix: String,
        skipTriggerless: Bool
    ) -> String? {
        guard !prefix.isEmpty || !suffix.isEmpty else { return nil }
        if currentTrigger.isEmpty && skipTriggerless {
            return nil
        }
        let next = prefix + currentTrigger + suffix
        return next == currentTrigger ? nil : next
    }

    static func make(
        snippets: [SnippetModel],
        prefix: String,
        suffix: String,
        skipTriggerless: Bool
    ) -> BulkTriggerEditPlan {
        var rows: [BulkTriggerPreviewRow] = []
        rows.reserveCapacity(snippets.count)
        var changedCount = 0
        var skippedCount = 0
        var triggerlessCount = 0

        for snippet in snippets {
            let current = snippet.triggerKeyword
            let isTriggerless = current.isEmpty
            if isTriggerless {
                triggerlessCount += 1
            }

            let state: BulkTriggerPreviewState
            if isTriggerless && skipTriggerless {
                skippedCount += 1
                state = .skippedTriggerless
            } else if let next = updatedTrigger(
                for: current,
                prefix: prefix,
                suffix: suffix,
                skipTriggerless: skipTriggerless
            ) {
                changedCount += 1
                state = .changed(before: current, after: next)
            } else {
                state = .unchanged(trigger: current)
            }

            rows.append(BulkTriggerPreviewRow(
                snippetID: snippet.id,
                title: snippet.displayTitle,
                state: state
            ))
        }

        let canApply = (!prefix.isEmpty || !suffix.isEmpty) && changedCount > 0
        return BulkTriggerEditPlan(
            rows: rows,
            changedCount: changedCount,
            skippedCount: skippedCount,
            triggerlessCount: triggerlessCount,
            canApply: canApply
        )
    }
}

/// Crimson Glass modal sheet for bulk adding a prefix and/or suffix to selected snippet triggers
/// with live before-and-after preview and triggerless snippet protection.
enum BulkTriggerEditSheet {
    /// Sized once here so the panel, its glass container and the size lock can never disagree.
    static let panelSize = NSSize(width: 460, height: 460)

    private static let presenter = ModalSheetPresenter(context: "BulkTriggerEdit")

    static var isOpen: Bool { presenter.isOpen }

    static func present(
        from hostWindow: NSWindow?,
        snippets: [SnippetModel],
        loc: LocalizationManager = .shared,
        completion: @escaping (BulkTriggerEditOptions?) -> Void
    ) {
        if presenter.isOpen { return }
        let panel = BulkTriggerEditKeyablePanel(
            contentRect: NSRect(origin: .zero, size: panelSize),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        panel.keyboardPolicy = .form
        DevTypeTheme.styleFloatingPanel(panel)
        let panelTitle = loc.s("manager.bulk.prefixSuffix.title")
        panel.title = panelTitle
        panel.setAccessibilityTitle(panelTitle)
        panel.setAccessibilityLabel(panelTitle)

        let controller = BulkTriggerEditController(
            snippets: snippets,
            loc: loc,
            onFinish: { result in
                presenter.dismiss {
                    completion(result)
                }
            }
        )
        panel.contentView = controller.view
        // Fixed-size sheet: long snippet titles or triggers truncate inside the preview list,
        // never resize the panel. See `dtLockContentSize`.
        panel.dtLockContentSize(panelSize)
        controller.rebuildKeyViewLoop(in: panel)
        panel.submitHandler = { [weak controller] in
            controller?.submitFromKeyboard()
        }
        panel.cancelHandler = { [weak controller] in
            controller?.cancelFromKeyboard()
        }

        presenter.present(
            window: panel,
            controller: controller,
            from: hostWindow,
            teardown: { [weak controller] in
                controller?.announcementCoordinator.reset()
            },
            initialFocus: {
                controller.focusPrefixField()
            }
        )
    }

    static func dismiss() {
        presenter.dismiss()
    }
}

// MARK: - Recessed preview container

private final class BulkTriggerPreviewWellView: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false
        layer?.cornerRadius = DevTypeTheme.Radius.control
        applyAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyAppearance()
    }

    private func applyAppearance() {
        dtPerformWithEffectiveAppearance {
            layer?.backgroundColor = DevTypeTheme.editorWellBackground.cgColor
            layer?.borderWidth = 1
            layer?.borderColor = DevTypeTheme.subtleControlBorder.cgColor
        }
    }
}

// MARK: - Preview row cell

private final class BulkTriggerPreviewCellView: NSTableCellView {
    static let reuseIdentifier = NSUserInterfaceItemIdentifier("BulkTriggerPreviewCell")

    private let titleLabel = DevTypeTheme.makeLabel(
        "",
        style: .body,
        weight: .regular,
        color: DevTypeTheme.textPrimary
    )
    private let beforeLabel = DevTypeTheme.makeLabel(
        "",
        style: .caption2,
        weight: .medium,
        family: .monospaced,
        color: DevTypeTheme.textTertiary
    )
    private let arrowLabel = DevTypeTheme.makeLabel(
        "→",
        style: .caption2,
        weight: .regular,
        color: DevTypeTheme.textTertiary
    )
    private let afterBadge = PillBadgeView(
        text: "",
        tint: DevTypeTheme.accentBright,
        style: .caption2,
        weight: .semibold,
        family: .monospaced,
        truncates: true
    )
    private let statusLabel = DevTypeTheme.makeLabel(
        "",
        style: .caption2,
        weight: .regular,
        color: DevTypeTheme.textTertiary
    )
    private let trailingStack = NSStackView()
    private let separator = DevTypeTheme.makeHairline()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        identifier = Self.reuseIdentifier

        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        beforeLabel.translatesAutoresizingMaskIntoConstraints = false
        beforeLabel.lineBreakMode = .byTruncatingTail
        beforeLabel.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)

        arrowLabel.translatesAutoresizingMaskIntoConstraints = false
        arrowLabel.setContentHuggingPriority(.required, for: .horizontal)
        arrowLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        afterBadge.maximumWidth = 136

        statusLabel.translatesAutoresizingMaskIntoConstraints = false
        statusLabel.lineBreakMode = .byTruncatingTail
        statusLabel.setContentHuggingPriority(.defaultHigh, for: .horizontal)

        trailingStack.orientation = .horizontal
        trailingStack.alignment = .centerY
        trailingStack.spacing = 6
        trailingStack.translatesAutoresizingMaskIntoConstraints = false
        trailingStack.addArrangedSubview(beforeLabel)
        trailingStack.addArrangedSubview(arrowLabel)
        trailingStack.addArrangedSubview(afterBadge)
        trailingStack.addArrangedSubview(statusLabel)

        addSubview(titleLabel)
        addSubview(trailingStack)
        addSubview(separator)

        NSLayoutConstraint.activate([
            titleLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            titleLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: trailingStack.leadingAnchor, constant: -10),

            trailingStack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            trailingStack.centerYAnchor.constraint(equalTo: centerYAnchor),

            separator.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            separator.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            separator.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(row: BulkTriggerPreviewRow, showSeparator: Bool, loc: LocalizationManager) {
        titleLabel.stringValue = row.title
        separator.isHidden = !showSeparator

        let accessibilitySummary: String
        switch row.state {
        case .changed(let before, let after):
            titleLabel.textColor = DevTypeTheme.textPrimary
            if before.isEmpty {
                beforeLabel.stringValue = loc.s("manager.bulk.prefixSuffix.noTrigger")
            } else {
                beforeLabel.stringValue = before
            }
            beforeLabel.isHidden = false
            arrowLabel.isHidden = false
            afterBadge.update(text: after, tint: DevTypeTheme.accentBright)
            afterBadge.isHidden = false
            statusLabel.isHidden = true
            accessibilitySummary = "\(row.title): \(beforeLabel.stringValue) → \(after)"

        case .unchanged(let trigger):
            titleLabel.textColor = DevTypeTheme.textPrimary
            beforeLabel.isHidden = true
            arrowLabel.isHidden = true
            afterBadge.isHidden = true
            statusLabel.stringValue = trigger.isEmpty
                ? loc.s("manager.bulk.prefixSuffix.noTrigger")
                : trigger
            statusLabel.isHidden = false
            accessibilitySummary = "\(row.title): \(statusLabel.stringValue)"

        case .skippedTriggerless:
            titleLabel.textColor = DevTypeTheme.textSecondary
            beforeLabel.isHidden = true
            arrowLabel.isHidden = true
            afterBadge.isHidden = true
            statusLabel.stringValue = loc.s("manager.bulk.prefixSuffix.skipped")
            statusLabel.isHidden = false
            accessibilitySummary = "\(row.title): \(statusLabel.stringValue)"
        }
        dtApplyRowAccessibility(RowAccessibilityDescriptor(role: .row, label: accessibilitySummary))
    }
}

// MARK: - Controller

final class BulkTriggerEditController: NSViewController, NSTextFieldDelegate, NSTableViewDataSource, NSTableViewDelegate {
    private let snippets: [SnippetModel]
    private let loc: LocalizationManager
    private let onFinish: (BulkTriggerEditOptions?) -> Void

    let prefixField = GlassTextField()
    let suffixField = GlassTextField()
    let skipEmptyCheckbox: NSButton
    let previewSummaryLabel = DevTypeTheme.makeLabel(
        "",
        style: .caption2,
        weight: .medium,
        color: DevTypeTheme.textSecondary
    )
    let previewTableView = NSTableView()
    let cancelButton: CapsuleButton
    let applyButton: CapsuleButton
    let keyViewLoopCoordinator = KeyViewLoopCoordinator()
    let announcementCoordinator: VoiceOverAnnouncementCoordinator
    private(set) var currentPlan: BulkTriggerEditPlan

    init(
        snippets: [SnippetModel],
        loc: LocalizationManager,
        announcementCoordinator: VoiceOverAnnouncementCoordinator = VoiceOverAnnouncementCoordinator(),
        onFinish: @escaping (BulkTriggerEditOptions?) -> Void
    ) {
        self.snippets = snippets
        self.loc = loc
        self.announcementCoordinator = announcementCoordinator
        self.onFinish = onFinish
        self.skipEmptyCheckbox = DevTypeTheme.makeButton(checkboxWithTitle: "", target: nil, action: nil)
        self.cancelButton = CapsuleButton(title: loc.s("common.cancel"), style: .secondary)
        self.applyButton = CapsuleButton(title: loc.s("manager.bulk.prefixSuffix.applyDisabled"), style: .primary)
        self.currentPlan = BulkTriggerEditPlan.make(
            snippets: snippets,
            prefix: "",
            suffix: "",
            skipTriggerless: true
        )
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func loadView() {
        let glass = GlassContainerView(
            cornerRadius: DevTypeTheme.Radius.panel,
            tint: DevTypeTheme.accent.withAlphaComponent(0.09),
            material: .popover
        )
        glass.frame = NSRect(origin: .zero, size: BulkTriggerEditSheet.panelSize)
        let root = glass.contentView
        let sheetScroll = ThemedSheetScrollContainer()
        root.addSubview(sheetScroll)
        let body = sheetScroll.bodyView
        let footer = sheetScroll.footerView

        // Header
        let headerLabel = DevTypeTheme.makeLabel(
            loc.s("manager.bulk.prefixSuffix.title"),
            style: .headline,
            weight: .bold,
            color: DevTypeTheme.textPrimary
        )
        headerLabel.translatesAutoresizingMaskIntoConstraints = false

        let subtitleLabel = DevTypeTheme.makeLabel(
            loc.s("manager.bulk.prefixSuffix.subtitle"),
            style: .caption2,
            color: DevTypeTheme.textSecondary,
            wrapping: true
        )
        subtitleLabel.translatesAutoresizingMaskIntoConstraints = false
        subtitleLabel.maximumNumberOfLines = 2

        body.addSubview(headerLabel)
        body.addSubview(subtitleLabel)

        // Prefix & Suffix side-by-side inputs
        let prefixCaption = DevTypeTheme.makeFieldCaption(loc.s("manager.bulk.prefixSuffix.prefixLabel"))
        prefixField.placeholderString = loc.s("manager.bulk.prefixSuffix.prefixPlaceholder")
        prefixField.dtBindFont(style: .body, weight: .regular, family: .monospaced)
        prefixField.delegate = self
        prefixField.setAccessibilityLabel(loc.s("manager.bulk.prefixSuffix.ax.prefix"))

        let suffixCaption = DevTypeTheme.makeFieldCaption(loc.s("manager.bulk.prefixSuffix.suffixLabel"))
        suffixField.placeholderString = loc.s("manager.bulk.prefixSuffix.suffixPlaceholder")
        suffixField.dtBindFont(style: .body, weight: .regular, family: .monospaced)
        suffixField.delegate = self
        suffixField.setAccessibilityLabel(loc.s("manager.bulk.prefixSuffix.ax.suffix"))

        let prefixColumn = NSStackView(views: [prefixCaption, prefixField])
        prefixColumn.orientation = .vertical
        prefixColumn.alignment = .leading
        prefixColumn.spacing = 4
        prefixColumn.translatesAutoresizingMaskIntoConstraints = false

        let suffixColumn = NSStackView(views: [suffixCaption, suffixField])
        suffixColumn.orientation = .vertical
        suffixColumn.alignment = .leading
        suffixColumn.spacing = 4
        suffixColumn.translatesAutoresizingMaskIntoConstraints = false

        let fieldsRow = NSStackView(views: [prefixColumn, suffixColumn])
        fieldsRow.orientation = .horizontal
        fieldsRow.distribution = .fillEqually
        fieldsRow.spacing = 12
        fieldsRow.translatesAutoresizingMaskIntoConstraints = false
        body.addSubview(fieldsRow)

        // Skip triggerless checkbox (checked by default)
        skipEmptyCheckbox.translatesAutoresizingMaskIntoConstraints = false
        skipEmptyCheckbox.dtBindFont(style: .body)
        skipEmptyCheckbox.state = .on
        skipEmptyCheckbox.target = self
        skipEmptyCheckbox.action = #selector(skipEmptyToggled)
        let triggerlessCount = currentPlan.triggerlessCount
        if triggerlessCount > 0 {
            skipEmptyCheckbox.title = loc.s("manager.bulk.prefixSuffix.skipEmpty.count", triggerlessCount)
        } else {
            skipEmptyCheckbox.title = loc.s("manager.bulk.prefixSuffix.skipEmpty")
        }
        body.addSubview(skipEmptyCheckbox)

        // Live preview header + recessed scrollable list
        previewSummaryLabel.translatesAutoresizingMaskIntoConstraints = false
        body.addSubview(previewSummaryLabel)

        let previewWell = BulkTriggerPreviewWellView()
        let scrollView = NSScrollView()
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder

        previewTableView.headerView = nil
        previewTableView.backgroundColor = .clear
        previewTableView.selectionHighlightStyle = .none
        previewTableView.intercellSpacing = .zero
        previewTableView.dtBindRowHeight(base: 36)
        previewTableView.dataSource = self
        previewTableView.delegate = self
        previewTableView.setAccessibilityLabel(loc.s("manager.bulk.prefixSuffix.ax.preview"))

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("preview"))
        column.resizingMask = .autoresizingMask
        previewTableView.addTableColumn(column)
        scrollView.documentView = previewTableView

        previewWell.addSubview(scrollView)
        body.addSubview(previewWell)

        // Footer
        let hairline = DevTypeTheme.makeHairline()
        footer.addSubview(hairline)

        cancelButton.target = self
        cancelButton.action = #selector(cancelTapped)
        cancelButton.keyEquivalent = "\u{1b}"

        applyButton.target = self
        applyButton.action = #selector(applyTapped)
        applyButton.keyEquivalent = "\r"

        footer.addSubview(cancelButton)
        footer.addSubview(applyButton)

        let bodyFillViewportHeight = body.heightAnchor.constraint(
            greaterThanOrEqualTo: sheetScroll.scrollView.contentView.heightAnchor
        )
        bodyFillViewportHeight.priority = .defaultLow

        NSLayoutConstraint.activate([
            sheetScroll.topAnchor.constraint(equalTo: root.topAnchor),
            sheetScroll.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            sheetScroll.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            sheetScroll.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            bodyFillViewportHeight,

            headerLabel.topAnchor.constraint(equalTo: body.topAnchor, constant: 20),
            headerLabel.leadingAnchor.constraint(equalTo: body.leadingAnchor, constant: 20),
            headerLabel.trailingAnchor.constraint(equalTo: body.trailingAnchor, constant: -20),

            subtitleLabel.topAnchor.constraint(equalTo: headerLabel.bottomAnchor, constant: 4),
            subtitleLabel.leadingAnchor.constraint(equalTo: headerLabel.leadingAnchor),
            subtitleLabel.trailingAnchor.constraint(equalTo: headerLabel.trailingAnchor),

            fieldsRow.topAnchor.constraint(equalTo: subtitleLabel.bottomAnchor, constant: 16),
            fieldsRow.leadingAnchor.constraint(equalTo: body.leadingAnchor, constant: 20),
            fieldsRow.trailingAnchor.constraint(equalTo: body.trailingAnchor, constant: -20),
            prefixField.widthAnchor.constraint(equalTo: prefixColumn.widthAnchor),
            suffixField.widthAnchor.constraint(equalTo: suffixColumn.widthAnchor),

            skipEmptyCheckbox.topAnchor.constraint(equalTo: fieldsRow.bottomAnchor, constant: 14),
            skipEmptyCheckbox.leadingAnchor.constraint(equalTo: body.leadingAnchor, constant: 20),
            skipEmptyCheckbox.trailingAnchor.constraint(lessThanOrEqualTo: body.trailingAnchor, constant: -20),

            previewSummaryLabel.topAnchor.constraint(equalTo: skipEmptyCheckbox.bottomAnchor, constant: 14),
            previewSummaryLabel.leadingAnchor.constraint(equalTo: body.leadingAnchor, constant: 20),
            previewSummaryLabel.trailingAnchor.constraint(equalTo: body.trailingAnchor, constant: -20),

            previewWell.topAnchor.constraint(equalTo: previewSummaryLabel.bottomAnchor, constant: 6),
            previewWell.leadingAnchor.constraint(equalTo: body.leadingAnchor, constant: 20),
            previewWell.trailingAnchor.constraint(equalTo: body.trailingAnchor, constant: -20),
            previewWell.heightAnchor.constraint(greaterThanOrEqualToConstant: 150),
            previewWell.bottomAnchor.constraint(equalTo: body.bottomAnchor, constant: -14),

            scrollView.topAnchor.constraint(equalTo: previewWell.topAnchor, constant: 2),
            scrollView.leadingAnchor.constraint(equalTo: previewWell.leadingAnchor, constant: 2),
            scrollView.trailingAnchor.constraint(equalTo: previewWell.trailingAnchor, constant: -2),
            scrollView.bottomAnchor.constraint(equalTo: previewWell.bottomAnchor, constant: -2),

            hairline.topAnchor.constraint(equalTo: footer.topAnchor),
            hairline.leadingAnchor.constraint(equalTo: footer.leadingAnchor, constant: 16),
            hairline.trailingAnchor.constraint(equalTo: footer.trailingAnchor, constant: -16),

            cancelButton.topAnchor.constraint(equalTo: hairline.bottomAnchor, constant: 12),
            cancelButton.trailingAnchor.constraint(equalTo: applyButton.leadingAnchor, constant: -10),
            cancelButton.bottomAnchor.constraint(equalTo: footer.bottomAnchor, constant: -16),
            applyButton.topAnchor.constraint(equalTo: hairline.bottomAnchor, constant: 12),
            applyButton.trailingAnchor.constraint(equalTo: footer.trailingAnchor, constant: -20),
            applyButton.bottomAnchor.constraint(equalTo: footer.bottomAnchor, constant: -16)
        ])

        view = glass
        refreshPreview(announce: false)
    }

    func focusPrefixField() {
        if let window = view.window {
            window.makeFirstResponder(prefixField)
            return
        }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.view.window?.makeFirstResponder(self.prefixField)
        }
    }

    @discardableResult
    func rebuildKeyViewLoop(in window: NSWindow? = nil) -> [NSView] {
        let targetWindow = window ?? (isViewLoaded ? view.window : nil)
        return keyViewLoopCoordinator.update(
            sections: [
                [prefixField, suffixField],
                [skipEmptyCheckbox],
                [previewTableView],
                [cancelButton, applyButton]
            ],
            in: targetWindow,
            preferredInitialFirstResponder: prefixField
        )
    }

    func controlTextDidChange(_ obj: Notification) {
        refreshPreview()
    }

    @objc private func skipEmptyToggled() {
        refreshPreview()
    }

    func refreshPreview(announce: Bool = true) {
        let plan = BulkTriggerEditPlan.make(
            snippets: snippets,
            prefix: prefixField.stringValue,
            suffix: suffixField.stringValue,
            skipTriggerless: skipEmptyCheckbox.state == .on
        )
        currentPlan = plan

        if plan.skippedCount > 0 {
            previewSummaryLabel.stringValue = loc.s(
                "manager.bulk.prefixSuffix.previewTitle",
                plan.changedCount,
                plan.skippedCount
            )
        } else {
            previewSummaryLabel.stringValue = loc.s(
                "manager.bulk.prefixSuffix.previewTitle.noSkip",
                plan.changedCount
            )
        }

        if plan.canApply {
            applyButton.title = loc.p("manager.bulk.prefixSuffix.apply", count: plan.changedCount, plan.changedCount)
        } else {
            applyButton.title = loc.s("manager.bulk.prefixSuffix.applyDisabled")
        }
        applyButton.isEnabled = plan.canApply
        previewTableView.reloadData()
        rebuildKeyViewLoop()
        if announce {
            announcementCoordinator.announceCoalesced(previewSummaryLabel.stringValue)
        }
    }

    func cancelFromKeyboard() {
        cancelTapped()
    }

    func submitFromKeyboard() {
        guard currentPlan.canApply else { return }
        applyTapped()
    }

    @objc private func cancelTapped() {
        onFinish(nil)
    }

    @objc private func applyTapped() {
        guard currentPlan.canApply else { return }
        onFinish(BulkTriggerEditOptions(
            prefix: prefixField.stringValue,
            suffix: suffixField.stringValue,
            skipTriggerless: skipEmptyCheckbox.state == .on
        ))
    }

    // MARK: - NSTableViewDataSource / NSTableViewDelegate

    func numberOfRows(in tableView: NSTableView) -> Int {
        currentPlan.rows.count
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard currentPlan.rows.indices.contains(row) else { return nil }
        let cell = (tableView.makeView(withIdentifier: BulkTriggerPreviewCellView.reuseIdentifier, owner: self) as? BulkTriggerPreviewCellView)
            ?? BulkTriggerPreviewCellView()
        cell.configure(
            row: currentPlan.rows[row],
            showSeparator: row < currentPlan.rows.count - 1,
            loc: loc
        )
        return cell
    }
}
