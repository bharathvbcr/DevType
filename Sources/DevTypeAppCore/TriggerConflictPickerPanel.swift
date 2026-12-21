import AppKit
import ExpanderEngine

/// Compact, keyboard-only floating picker presented when two or more enabled snippets share
/// the same typed trigger in overlapping scopes.
///
/// Deliberately contains no editable `NSTextField` so AppKit never attaches a field editor or
/// out-of-process text-input remote views (`TUICursorUIViewService` /
/// `SPCompletionListServiceViewController`). Lifecycle, matching suspension, external overlay
/// holds, outside-click dismissal, and Space-safe target focus restoration are delegated to
/// `InteractiveOverlayCoordinator.shared`.
enum TriggerConflictPickerPanel {
    static let panelWidth: CGFloat = 440
    static let rowBaseHeight: CGFloat = 48
    static let maxVisibleRows: Int = 7

    private static var activePanel: FormKeyablePanel?
    private static var activeController: TriggerConflictPickerController?
    private static var activeSessionID: UUID?
    private static var activeCancelWithFocusRestore: (() -> Void)?
    private static var activeCancelWithoutFocusRestore: (() -> Void)?

    static var isOpen: Bool { activePanel?.isVisible == true }

    @discardableResult
    static func present(
        triggerText: String,
        candidates: [SnippetModel],
        armedFocusPID: pid_t? = nil,
        groupNamesBySnippetID: [UUID: String]? = nil,
        loc: LocalizationManager = .shared,
        aboveWindow: NSWindow? = nil,
        onAnnouncement: ((String, NSAccessibilityPriorityLevel) -> Void)? = nil,
        completion: @escaping (_ chosen: SnippetModel?, _ focusRestored: Bool) -> Void
    ) -> NSPanel {
        // Never stack two conflict pickers: cancel any prior active picker cleanly first.
        activeCancelWithoutFocusRestore?()

        let resolvedGroupNames = groupNamesBySnippetID ?? Self.buildGroupNameMap(
            from: SnippetStore.shared.loadGroups()
        )
        let visibleRows = max(1, min(candidates.count, maxVisibleRows))
        let initialHeight = min(440, max(180, CGFloat(visibleRows) * rowBaseHeight + 104))
        let panelTitle = loc.s("conflictPicker.title")

        let panel = InteractiveOverlayCoordinator.shared.makePanel(
            contentRect: NSRect(x: 0, y: 0, width: panelWidth, height: initialHeight),
            keyboardPolicy: .conflictPicker,
            title: panelTitle,
            accessibilityLabel: panelTitle,
            aboveWindow: aboveWindow
        )

        var finished = false
        var sessionID: UUID?

        let clearIfCurrent: () -> Void = {
            if activePanel === panel {
                activePanel = nil
                activeController = nil
                activeSessionID = nil
                activeCancelWithFocusRestore = nil
                activeCancelWithoutFocusRestore = nil
            }
        }

        let finishWithFocusRestore: (SnippetModel?) -> Void = { chosen in
            guard !finished else { return }
            finished = true
            let closingSessionID = sessionID
            clearIfCurrent()
            InteractiveOverlayCoordinator.shared.dismissAndRestoreFocus(
                sessionID: closingSessionID,
                kind: .conflictPicker,
                mode: chosen == nil ? .cancel : .submit,
                targetPID: armedFocusPID
            ) { result in
                completion(chosen, result == .restored)
            }
        }

        let finishWithoutFocusRestore: () -> Void = {
            guard !finished else { return }
            finished = true
            let closingSessionID = sessionID
            clearIfCurrent()
            _ = InteractiveOverlayCoordinator.shared.dismiss(
                sessionID: closingSessionID,
                kind: .conflictPicker
            )
            completion(nil, false)
        }

        let controller = TriggerConflictPickerController(
            triggerText: triggerText,
            candidates: candidates,
            groupNamesBySnippetID: resolvedGroupNames,
            loc: loc,
            onSelect: { snippet in
                finishWithFocusRestore(snippet)
            },
            onCancel: {
                finishWithFocusRestore(nil)
            },
            onAnnouncement: onAnnouncement
        )
        panel.contentView = controller.view
        panel.submitHandler = { [weak controller] in
            controller?.confirmSelection()
        }
        panel.cancelHandler = { [weak controller] in
            controller?.cancelSelection()
        }
        panel.moveSelectionHandler = { [weak controller] delta in
            controller?.moveSelection(by: delta) ?? false
        }
        panel.shortcutHandler = { [weak controller] shortcut, _ in
            controller?.handleShortcut(shortcut) ?? false
        }
        panel.isEditingTextFieldHandler = { false }
        controller.rebuildKeyViewLoop(in: panel)
        FloatingPanelChrome.positionNearTop(panel)

        activePanel = panel
        activeController = controller
        activeCancelWithFocusRestore = { finishWithFocusRestore(nil) }
        activeCancelWithoutFocusRestore = finishWithoutFocusRestore

        let session = InteractiveOverlayCoordinator.shared.present(
            kind: .conflictPicker,
            panel: panel,
            aboveWindow: aboveWindow,
            armedFocusPID: armedFocusPID,
            accessibleController: controller,
            afterOrder: {
                controller.focusList()
                FloatingPanelChrome.animateIn(panel)
            },
            onOutsideDismiss: {
                dismissFromOutsideInteraction()
            },
            onSuperseded: {
                finishWithoutFocusRestore()
            },
            onWindowClosed: {
                finishWithoutFocusRestore()
            }
        )
        sessionID = session.id
        if activePanel === panel {
            activeSessionID = session.id
        }
        return panel
    }

    static func dismissFromOutsideInteraction() {
        guard activePanel != nil else { return }
        let cancel = activeCancelWithFocusRestore
        activePanel = nil
        activeController = nil
        activeSessionID = nil
        activeCancelWithFocusRestore = nil
        activeCancelWithoutFocusRestore = nil
        cancel?()
    }

    static func buildGroupNameMap(from groups: [SnippetGroup]) -> [UUID: String] {
        var map: [UUID: String] = [:]
        for group in groups {
            for snippet in group.snippets where map[snippet.id] == nil {
                map[snippet.id] = group.name
            }
        }
        return map
    }
}

// MARK: - Controller

final class TriggerConflictPickerController: AccessiblePanelController,
    NSTableViewDataSource,
    NSTableViewDelegate {
    private let triggerText: String
    let candidates: [SnippetModel]
    private let groupNamesBySnippetID: [UUID: String]
    private let loc: LocalizationManager
    private let onSelect: (SnippetModel) -> Void
    private let onCancel: () -> Void
    private let onAnnouncement: ((String, NSAccessibilityPriorityLevel) -> Void)?

    let tableView = NSTableView()
    private let scrollView = NSScrollView()
    private(set) var selectedIndex: Int = 0

    override var keyViewLoopSections: [[NSView]] {
        [[tableView]]
    }

    override var preferredInitialFocusView: NSView? {
        tableView
    }

    init(
        triggerText: String,
        candidates: [SnippetModel],
        groupNamesBySnippetID: [UUID: String] = [:],
        loc: LocalizationManager = .shared,
        onSelect: @escaping (SnippetModel) -> Void,
        onCancel: @escaping () -> Void,
        onAnnouncement: ((String, NSAccessibilityPriorityLevel) -> Void)? = nil
    ) {
        self.triggerText = triggerText
        self.candidates = candidates
        self.groupNamesBySnippetID = groupNamesBySnippetID
        self.loc = loc
        self.onSelect = onSelect
        self.onCancel = onCancel
        self.onAnnouncement = onAnnouncement
        super.init()
    }

    override func loadView() {
        let glass = GlassContainerView()
        let root = glass.contentView

        let badge = IconBadgeView(symbol: "arrow.triangle.branch", tint: DevTypeTheme.accent)
        let titleLabel = DevTypeTheme.makeLabel(
            loc.s("conflictPicker.title"),
            style: .headline,
            weight: .semibold,
            color: DevTypeTheme.textPrimary
        )
        titleLabel.translatesAutoresizingMaskIntoConstraints = false

        let subtitleLabel = DevTypeTheme.makeLabel(
            loc.s("conflictPicker.subtitle", triggerText, candidates.count),
            style: .micro,
            color: DevTypeTheme.textSecondary
        )
        subtitleLabel.translatesAutoresizingMaskIntoConstraints = false
        subtitleLabel.lineBreakMode = .byTruncatingTail
        subtitleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let headerText = NSStackView(views: [titleLabel, subtitleLabel])
        headerText.orientation = .vertical
        headerText.alignment = .leading
        headerText.spacing = 1
        headerText.translatesAutoresizingMaskIntoConstraints = false

        let triggerCap = KeyCapView(triggerText.isEmpty ? "·" : triggerText)
        root.addSubview(badge)
        root.addSubview(headerText)
        root.addSubview(triggerCap)

        let topDivider = DevTypeTheme.makeHairline()
        root.addSubview(topDivider)

        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder
        scrollView.drawsBackground = false

        tableView.headerView = nil
        tableView.dtBindRowHeight(base: TriggerConflictPickerPanel.rowBaseHeight)
        tableView.intercellSpacing = NSSize(width: 0, height: 2)
        tableView.backgroundColor = .clear
        tableView.selectionHighlightStyle = .regular
        tableView.dataSource = self
        tableView.delegate = self
        tableView.target = self
        tableView.action = #selector(handleRowClick)
        tableView.doubleAction = #selector(confirmSelection)
        tableView.addTableColumn(NSTableColumn(identifier: NSUserInterfaceItemIdentifier("candidate")))
        tableView.setAccessibilityLabel(loc.s("conflictPicker.list.accessibilityLabel"))
        scrollView.documentView = tableView
        root.addSubview(scrollView)

        let bottomDivider = DevTypeTheme.makeHairline()
        root.addSubview(bottomDivider)

        let pickCap = KeyCapView("1–9")
        let pickLabel = DevTypeTheme.makeLabel(
            loc.s("conflictPicker.hint.pick"),
            style: .micro,
            weight: .medium,
            color: DevTypeTheme.textTertiary
        )
        let navCap = KeyCapView("↑↓")
        let navLabel = DevTypeTheme.makeLabel(
            loc.s("conflictPicker.hint.navigate"),
            style: .micro,
            weight: .medium,
            color: DevTypeTheme.textTertiary
        )
        let returnCap = KeyCapView("↩")
        let returnLabel = DevTypeTheme.makeLabel(
            loc.s("conflictPicker.hint.expand"),
            style: .micro,
            weight: .medium,
            color: DevTypeTheme.textTertiary
        )
        let escCap = KeyCapView("⎋")
        let escLabel = DevTypeTheme.makeLabel(
            loc.s("conflictPicker.hint.close"),
            style: .micro,
            weight: .medium,
            color: DevTypeTheme.textTertiary
        )
        let footerStack = NSStackView(views: [
            pickCap, pickLabel,
            navCap, navLabel,
            returnCap, returnLabel,
            escCap, escLabel
        ])
        footerStack.orientation = .horizontal
        footerStack.alignment = .centerY
        footerStack.spacing = 6
        footerStack.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(footerStack)

        NSLayoutConstraint.activate([
            badge.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16),
            badge.topAnchor.constraint(equalTo: root.topAnchor, constant: 14),

            headerText.leadingAnchor.constraint(equalTo: badge.trailingAnchor, constant: 10),
            headerText.centerYAnchor.constraint(equalTo: badge.centerYAnchor),
            headerText.trailingAnchor.constraint(lessThanOrEqualTo: triggerCap.leadingAnchor, constant: -10),

            triggerCap.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -16),
            triggerCap.centerYAnchor.constraint(equalTo: badge.centerYAnchor),

            topDivider.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 12),
            topDivider.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -12),
            topDivider.topAnchor.constraint(equalTo: badge.bottomAnchor, constant: 12),

            scrollView.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 8),
            scrollView.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -8),
            scrollView.topAnchor.constraint(equalTo: topDivider.bottomAnchor, constant: 6),
            scrollView.bottomAnchor.constraint(equalTo: bottomDivider.topAnchor, constant: -6),

            bottomDivider.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 12),
            bottomDivider.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -12),
            bottomDivider.bottomAnchor.constraint(equalTo: footerStack.topAnchor, constant: -8),

            footerStack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16),
            footerStack.trailingAnchor.constraint(lessThanOrEqualTo: root.trailingAnchor, constant: -16),
            footerStack.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -10)
        ])

        view = glass
        tableView.reloadData()
        if !candidates.isEmpty {
            selectRow(at: 0, announce: false)
        }
    }

    func focusList() {
        _ = focusInitialControl()
        if !candidates.isEmpty {
            announceSelection(at: selectedIndex)
        }
    }

    @discardableResult
    func moveSelection(by delta: Int) -> Bool {
        guard !candidates.isEmpty else { return false }
        let count = candidates.count
        let next = ((selectedIndex + delta) % count + count) % count
        selectRow(at: next, announce: true)
        return true
    }

    func handleShortcut(_ shortcut: ModalSheetShortcut) -> Bool {
        // `quickPick` carries a zero-based row index (digit 1 arrives as 0).
        guard case .quickPick(let index) = shortcut else { return false }
        guard index >= 0, index < candidates.count else { return false }
        selectRow(at: index, announce: false)
        onSelect(candidates[index])
        return true
    }

    @objc func confirmSelection() {
        guard selectedIndex >= 0, selectedIndex < candidates.count else {
            onCancel()
            return
        }
        onSelect(candidates[selectedIndex])
    }

    func cancelSelection() {
        onCancel()
    }

    @objc private func handleRowClick() {
        let clicked = tableView.clickedRow
        guard clicked >= 0, clicked < candidates.count else { return }
        selectRow(at: clicked, announce: false)
        onSelect(candidates[clicked])
    }

    private func selectRow(at index: Int, announce: Bool) {
        guard index >= 0, index < candidates.count else { return }
        selectedIndex = index
        tableView.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
        tableView.scrollRowToVisible(index)
        if announce {
            announceSelection(at: index)
        }
    }

    private func announceSelection(at index: Int) {
        guard index >= 0, index < candidates.count else { return }
        let snippet = candidates[index]
        let label = Self.rowAccessibilityLabel(
            for: snippet,
            groupName: groupNamesBySnippetID[snippet.id],
            shortcutNumber: index < 9 ? index + 1 : nil,
            loc: loc
        )
        if let onAnnouncement {
            onAnnouncement(label, .medium)
        } else {
            announcementCoordinator.announceCoalesced(label, priority: .medium)
        }
    }

    // MARK: - NSTableViewDataSource / NSTableViewDelegate

    func numberOfRows(in tableView: NSTableView) -> Int {
        candidates.count
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard row >= 0, row < candidates.count else { return nil }
        let identifier = NSUserInterfaceItemIdentifier("TriggerConflictRowCellView")
        let cell = (tableView.makeView(withIdentifier: identifier, owner: self) as? TriggerConflictRowCellView)
            ?? TriggerConflictRowCellView(identifier: identifier)
        let snippet = candidates[row]
        let groupName = groupNamesBySnippetID[snippet.id]
        let shortcutNumber = row < 9 ? row + 1 : nil
        cell.configure(
            snippet: snippet,
            groupName: groupName,
            shortcutNumber: shortcutNumber,
            previewText: Self.previewText(for: snippet, loc: loc),
            accessibilityLabel: Self.rowAccessibilityLabel(
                for: snippet,
                groupName: groupName,
                shortcutNumber: shortcutNumber,
                loc: loc
            )
        )
        return cell
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        let row = tableView.selectedRow
        if row >= 0, row < candidates.count {
            selectedIndex = row
        }
    }

    // MARK: - Pure presentation helpers

    /// Safe single-line preview string. Never exposes plaintext for secret snippets.
    static func previewText(
        for snippet: SnippetModel,
        loc: LocalizationManager = .shared
    ) -> String {
        if snippet.isImageSnippet {
            return "🖼 \(snippet.imagePath)"
        }
        if snippet.isSecret {
            return "🔑 \(snippet.maskedReplacement)"
        }
        if snippet.isAITransformSnippet {
            let trimmed = snippet.aiTransform.trimmingCharacters(in: .whitespacesAndNewlines)
            let label = AITransformKind.named(trimmed).map { loc.s($0.localizationKey) } ?? trimmed
            return "✨ \(loc.s("snippet.ai.preview", label))"
        }
        return MacroPreview.render(snippet.replacementText)
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespaces)
    }

    /// VoiceOver label for a candidate row, keeping secret snippet values masked.
    static func rowAccessibilityLabel(
        for snippet: SnippetModel,
        groupName: String?,
        shortcutNumber: Int?,
        loc: LocalizationManager = .shared
    ) -> String {
        let preview = previewText(for: snippet, loc: loc)
        let title = snippet.displayTitle
        let groupPart = (groupName?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap {
            $0.isEmpty ? nil : $0
        }
        let summary = [title, groupPart, preview.isEmpty ? nil : preview]
            .compactMap { $0 }
            .joined(separator: ", ")
        if let shortcutNumber {
            return loc.s("conflictPicker.row.accessibilityLabel", shortcutNumber, summary)
        }
        return loc.s("conflictPicker.row.accessibilityLabelNoNumber", summary)
    }
}

// MARK: - Candidate row cell

final class TriggerConflictRowCellView: NSTableCellView {
    private let numberCap = KeyCapView("1")
    let titleLabel = DevTypeTheme.makeLabel(
        "",
        style: .body,
        weight: .semibold,
        color: DevTypeTheme.textPrimary
    )
    let previewLabel = DevTypeTheme.makeLabel(
        "",
        style: .caption2,
        color: DevTypeTheme.textSecondary
    )
    let groupLabel = DevTypeTheme.makeLabel(
        "",
        style: .tiny,
        weight: .medium,
        color: DevTypeTheme.textTertiary
    )

    init(identifier: NSUserInterfaceItemIdentifier) {
        super.init(frame: .zero)
        self.identifier = identifier

        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        previewLabel.translatesAutoresizingMaskIntoConstraints = false
        previewLabel.lineBreakMode = .byTruncatingTail
        previewLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        groupLabel.translatesAutoresizingMaskIntoConstraints = false
        groupLabel.lineBreakMode = .byTruncatingTail
        groupLabel.alignment = .right
        groupLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        groupLabel.setContentHuggingPriority(.required, for: .horizontal)

        addSubview(numberCap)
        addSubview(titleLabel)
        addSubview(previewLabel)
        addSubview(groupLabel)

        NSLayoutConstraint.activate([
            numberCap.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            numberCap.centerYAnchor.constraint(equalTo: centerYAnchor),

            titleLabel.leadingAnchor.constraint(equalTo: numberCap.trailingAnchor, constant: 10),
            titleLabel.topAnchor.constraint(equalTo: topAnchor, constant: 6),
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: groupLabel.leadingAnchor, constant: -10),

            previewLabel.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
            previewLabel.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 2),
            previewLabel.trailingAnchor.constraint(lessThanOrEqualTo: groupLabel.leadingAnchor, constant: -10),

            groupLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            groupLabel.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(
        snippet: SnippetModel,
        groupName: String?,
        shortcutNumber: Int?,
        previewText: String,
        accessibilityLabel: String
    ) {
        if let shortcutNumber {
            numberCap.update(text: "\(shortcutNumber)")
            numberCap.isHidden = false
        } else {
            numberCap.isHidden = true
        }
        titleLabel.stringValue = snippet.displayTitle
        previewLabel.stringValue = previewText
        let trimmedGroup = groupName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        groupLabel.stringValue = trimmedGroup
        groupLabel.isHidden = trimmedGroup.isEmpty
        groupLabel.toolTip = trimmedGroup.isEmpty ? nil : trimmedGroup

        setAccessibilityElement(true)
        setAccessibilityRole(.row)
        setAccessibilityLabel(accessibilityLabel)
        titleLabel.dtSetAccessibilityElement(false)
        previewLabel.dtSetAccessibilityElement(false)
        groupLabel.dtSetAccessibilityElement(false)
    }
}
