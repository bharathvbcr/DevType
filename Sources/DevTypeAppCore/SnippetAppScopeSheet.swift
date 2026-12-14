import AppKit
import ExpanderEngine

final class AppScopeKeyablePanel: FormKeyablePanel {
    override var canBecomeMain: Bool { false }
}

/// The two app lists on a snippet, as the editor hands them around.
struct SnippetAppScope: Equatable {
    var includeApps: [String]
    var excludeApps: [String]

    static let unscoped = SnippetAppScope(includeApps: [], excludeApps: [])

    var isScoped: Bool { !includeApps.isEmpty || !excludeApps.isEmpty }
}

/// Shared entry normalization and duplicate detection extracted into `AppListEntryPlan`.
typealias SnippetAppScopeEntryPlan = AppListEntryPlan

/// Editor for `SnippetModel.includeApps` / `excludeApps`.
///
/// The matcher has honoured these lists on every keystroke since §4.4
/// (`AbbreviationMatcher` calls `appliesTo(bundleID:)` at four sites), the exporter writes them
/// as `apps:` / `exclude_apps:`, and `EspansoImporter` reads them back. The one thing missing
/// was any way to create one without hand-editing the library JSON.
///
/// **Both lists are always preserved.** An imported snippet can carry both, and the model gives
/// `excludeApps` precedence rather than treating them as exclusive modes. A UI that presented
/// them as a single either/or choice would silently drop one on save, so the picker switches
/// which list you are *looking at* and never discards the other.
enum SnippetAppScopeSheet {
    /// Sized once here so the panel, its glass container and the size lock can never disagree.
    static let panelSize = NSSize(width: 420, height: 380)

    private static let presenter = ModalSheetPresenter(context: "SnippetAppScope")

    static var isOpen: Bool { presenter.isOpen }

    static func present(
        from hostWindow: NSWindow?,
        scope: SnippetAppScope,
        loc: LocalizationManager = .shared,
        completion: @escaping (SnippetAppScope?) -> Void
    ) {
        // Same single-instance contract as `GroupEditorSheet.present`.
        if presenter.isOpen { return }
        let panel = AppScopeKeyablePanel(
            contentRect: NSRect(origin: .zero, size: panelSize),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        panel.keyboardPolicy = .form
        DevTypeTheme.styleFloatingPanel(panel)

        let controller = AppScopeController(
            scope: scope,
            loc: loc,
            onFinish: { result in
                if let result {
                    presenter.dismiss {
                        completion(result)
                    }
                } else {
                    presenter.requestCancel(loc: loc) {
                        completion(nil)
                    }
                }
            }
        )
        panel.contentView = controller.view
        // Fixed-size sheet: validation feedback quoting a bundle identifier must wrap inside it,
        // never resize it. See `dtLockContentSize`.
        panel.dtLockContentSize(panelSize)
        panel.registerInlineReturnAction(for: controller.bundleField)
        panel.submitHandler = { [weak controller] in
            controller?.submitFromKeyboard()
        }
        panel.cancelHandler = { [weak controller] in
            controller?.cancelFromKeyboard()
        }
        controller.rebuildKeyViewLoop(in: panel)

        presenter.present(window: panel, controller: controller, from: hostWindow) {
            controller.focusInitialControl()
        }
    }

    static func dismiss() {
        presenter.dismiss()
    }
}

// MARK: - Controller

final class AppScopeController: NSViewController, NSTableViewDataSource, NSTableViewDelegate, ThemeReactive, ModalSheetDirtyStateChecking {

    /// Which of the two lists is on screen. Both are kept in memory either way.
    private enum Mode: Int {
        case only
        case never
    }

    private let initialScope: SnippetAppScope
    private var includeApps: [String]
    private var excludeApps: [String]
    private let loc: LocalizationManager
    private let announcement: (String) -> Void
    private let feedbackSound: () -> Void
    private let onFinish: (SnippetAppScope?) -> Void
    private var validationFeedback: String?

    private var mode: Mode = .only
    private let modeControl = NSSegmentedControl()
    private let tableView = NSTableView()
    let bundleField = GlassTextField(style: .footnote, minimumHeight: 24)
    private let summaryLabel = DevTypeTheme.makeLabel(
        "", style: .micro, color: DevTypeTheme.textTertiary, wrapping: true
    )
    private var chooseButton: NSButton?
    private var removeButton: NSButton?
    private var listScrollHeightConstraint: NSLayoutConstraint?
    private var cancelButton: NSButton?
    private var doneButton: CapsuleButton?
    let keyViewLoopCoordinator = KeyViewLoopCoordinator()

    init(
        scope: SnippetAppScope,
        loc: LocalizationManager,
        announcement: @escaping (String) -> Void = DevTypeAccessibility.announce,
        feedbackSound: @escaping () -> Void = { NSSound.beep() },
        onFinish: @escaping (SnippetAppScope?) -> Void
    ) {
        self.initialScope = scope
        self.includeApps = scope.includeApps
        self.excludeApps = scope.excludeApps
        self.loc = loc
        self.announcement = announcement
        self.feedbackSound = feedbackSound
        self.onFinish = onFinish
        super.init(nibName: nil, bundle: nil)
        // Open on whichever list already has entries, so an imported exclude-only snippet does
        // not look unscoped.
        if scope.includeApps.isEmpty && !scope.excludeApps.isEmpty { mode = .never }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    private var currentList: [String] {
        get { mode == .only ? includeApps : excludeApps }
        set {
            if mode == .only { includeApps = newValue } else { excludeApps = newValue }
        }
    }

    var scope: SnippetAppScope {
        SnippetAppScope(includeApps: includeApps, excludeApps: excludeApps)
    }

    var hasUnsavedChanges: Bool {
        scope != initialScope
    }

    override func loadView() {
        let glass = GlassContainerView(
            cornerRadius: DevTypeTheme.Radius.panel,
            tint: DevTypeTheme.accent.withAlphaComponent(0.09),
            material: .popover
        )
        glass.frame = NSRect(origin: .zero, size: SnippetAppScopeSheet.panelSize)
        let root = glass.contentView
        let sheetScroll = ThemedSheetScrollContainer()
        root.addSubview(sheetScroll)
        let body = sheetScroll.bodyView
        let footer = sheetScroll.footerView

        let badge = IconBadgeView(symbol: "macwindow.on.rectangle", tint: DevTypeTheme.accent, size: 34)
        badge.translatesAutoresizingMaskIntoConstraints = false
        let title = DevTypeTheme.makeLabel(
            loc.s("appscope.title"), style: .headline, weight: .semibold, color: DevTypeTheme.textPrimary
        )
        title.translatesAutoresizingMaskIntoConstraints = false

        modeControl.translatesAutoresizingMaskIntoConstraints = false
        modeControl.segmentCount = 2
        modeControl.setLabel(loc.s("appscope.mode.only"), forSegment: 0)
        modeControl.setLabel(loc.s("appscope.mode.never"), forSegment: 1)
        modeControl.segmentStyle = .rounded
        modeControl.trackingMode = .selectOne
        modeControl.selectedSegment = mode.rawValue
        modeControl.target = self
        modeControl.action = #selector(modeChanged)
        modeControl.setAccessibilityLabel(loc.s("appscope.mode.label"))

        summaryLabel.translatesAutoresizingMaskIntoConstraints = false
        // A wrapping label measures itself single-line until told its width; the slot is the
        // segmented control's width. Without this, feedback quoting a long bundle identifier
        // widened the panel instead of wrapping.
        summaryLabel.preferredMaxLayoutWidth = SnippetAppScopeSheet.panelSize.width - 40

        let scroll = NSScrollView()
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        tableView.headerView = nil
        tableView.dtBindRowHeight(base: 24)
        tableView.backgroundColor = .clear
        tableView.dataSource = self
        tableView.delegate = self
        tableView.allowsMultipleSelection = true
        tableView.setAccessibilityLabel(loc.s("appscope.list.label"))
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("bundleID"))
        column.resizingMask = .autoresizingMask
        tableView.addTableColumn(column)
        scroll.documentView = tableView

        bundleField.placeholderString = loc.s("appscope.bundleID.placeholder")
        bundleField.target = self
        bundleField.action = #selector(addTyped)
        bundleField.setAccessibilityLabel(loc.s("appscope.bundleID.placeholder"))

        let chooseButton = NSButton(
            title: loc.s("appscope.chooseApp"), target: self, action: #selector(chooseApp)
        )
        chooseButton.translatesAutoresizingMaskIntoConstraints = false
        chooseButton.bezelStyle = .rounded
        self.chooseButton = chooseButton

        let remove = NSButton(title: loc.s("appscope.remove"), target: self, action: #selector(removeSelected))
        remove.translatesAutoresizingMaskIntoConstraints = false
        remove.bezelStyle = .rounded
        remove.isEnabled = false
        removeButton = remove

        let cancel = NSButton(title: loc.s("common.cancel"), target: self, action: #selector(cancelTapped))
        cancel.translatesAutoresizingMaskIntoConstraints = false
        cancel.bezelStyle = .rounded
        cancel.keyEquivalent = "\u{1b}"
        cancelButton = cancel

        let done = CapsuleButton(title: loc.s("common.done"), target: self, action: #selector(doneTapped))
        done.translatesAutoresizingMaskIntoConstraints = false
        done.keyEquivalent = "\r"
        doneButton = done

        for view in [badge, title, modeControl, summaryLabel, scroll, bundleField, chooseButton, remove] {
            body.addSubview(view)
        }
        for view in [cancel, done] {
            footer.addSubview(view)
        }

        let scrollHeight = scroll.heightAnchor.constraint(
            equalToConstant: ThemeEngine.shared.snapshot.scaled(150)
        )
        listScrollHeightConstraint = scrollHeight

        NSLayoutConstraint.activate([
            sheetScroll.topAnchor.constraint(equalTo: root.topAnchor),
            sheetScroll.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            sheetScroll.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            sheetScroll.bottomAnchor.constraint(equalTo: root.bottomAnchor),

            badge.topAnchor.constraint(equalTo: body.topAnchor, constant: 18),
            badge.leadingAnchor.constraint(equalTo: body.leadingAnchor, constant: 20),
            title.centerYAnchor.constraint(equalTo: badge.centerYAnchor),
            title.leadingAnchor.constraint(equalTo: badge.trailingAnchor, constant: 10),

            modeControl.topAnchor.constraint(equalTo: badge.bottomAnchor, constant: 14),
            modeControl.leadingAnchor.constraint(equalTo: body.leadingAnchor, constant: 20),
            modeControl.trailingAnchor.constraint(equalTo: body.trailingAnchor, constant: -20),

            summaryLabel.topAnchor.constraint(equalTo: modeControl.bottomAnchor, constant: 8),
            summaryLabel.leadingAnchor.constraint(equalTo: modeControl.leadingAnchor),
            summaryLabel.trailingAnchor.constraint(equalTo: modeControl.trailingAnchor),

            scroll.topAnchor.constraint(equalTo: summaryLabel.bottomAnchor, constant: 10),
            scroll.leadingAnchor.constraint(equalTo: modeControl.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: modeControl.trailingAnchor),
            scrollHeight,

            bundleField.topAnchor.constraint(equalTo: scroll.bottomAnchor, constant: 10),
            bundleField.leadingAnchor.constraint(equalTo: modeControl.leadingAnchor),

            chooseButton.centerYAnchor.constraint(equalTo: bundleField.centerYAnchor),
            chooseButton.leadingAnchor.constraint(equalTo: bundleField.trailingAnchor, constant: 8),
            chooseButton.trailingAnchor.constraint(equalTo: modeControl.trailingAnchor),
            chooseButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 110),

            remove.topAnchor.constraint(equalTo: bundleField.bottomAnchor, constant: 10),
            remove.leadingAnchor.constraint(equalTo: modeControl.leadingAnchor),
            remove.bottomAnchor.constraint(equalTo: body.bottomAnchor, constant: -10),

            done.topAnchor.constraint(equalTo: footer.topAnchor, constant: 6),
            done.bottomAnchor.constraint(equalTo: footer.bottomAnchor, constant: -16),
            done.trailingAnchor.constraint(equalTo: footer.trailingAnchor, constant: -20),
            cancel.centerYAnchor.constraint(equalTo: done.centerYAnchor),
            cancel.trailingAnchor.constraint(equalTo: done.leadingAnchor, constant: -8)
        ])

        view = glass
        ThemeEngine.shared.register(self, applyImmediately: false)
        refresh()
    }

    func applyTheme(_ snapshot: ThemeSnapshot) {
        listScrollHeightConstraint?.constant = snapshot.scaled(150)
        view.needsLayout = true
    }

    func focusInitialControl() {
        view.window?.makeFirstResponder(bundleField)
    }

    @discardableResult
    func rebuildKeyViewLoop(in window: NSWindow? = nil) -> [NSView] {
        let entrySection: [NSView] = [bundleField, chooseButton].compactMap { $0 }
        let removeSection: [NSView] = [removeButton].compactMap { $0 }
        let footerSection: [NSView] = [cancelButton, doneButton].compactMap { $0 as NSView? }
        let targetWindow = window ?? (isViewLoaded ? view.window : nil)
        return keyViewLoopCoordinator.update(
            sections: [
                [modeControl],
                [tableView],
                entrySection,
                removeSection,
                footerSection
            ],
            in: targetWindow,
            preferredInitialFirstResponder: bundleField
        )
    }

    // MARK: - Actions

    @objc private func modeChanged() {
        mode = Mode(rawValue: modeControl.selectedSegment) ?? .only
        validationFeedback = nil
        refresh()
    }

    @objc private func addTyped() {
        addEntries([bundleField.stringValue])
        bundleField.stringValue = ""
    }

    /// Picking the app is friendlier than asking for a reverse-DNS string, and reading the
    /// identifier out of the bundle is what makes it exact — a typo here does not error, it
    /// silently scopes the snippet to an app that does not exist.
    @objc private func chooseApp() {
        guard let window = view.window else { return }
        AppBundlePicker.present(from: window, prompt: loc.s("appscope.chooseApp")) { [weak self] ids in
            self?.addEntries(ids)
        }
    }

    func addEntries(_ rawValues: [String]) {
        let plan = SnippetAppScopeEntryPlan(rawValues: rawValues, existing: currentList)
        guard !plan.additions.isEmpty || plan.duplicateCount > 0 else { return }

        currentList.append(contentsOf: plan.additions)
        if plan.duplicateCount > 0 {
            let message = loc.s("appscope.bundleID.duplicate")
            validationFeedback = message
            feedbackSound()
            announcement(message)
        } else {
            validationFeedback = nil
        }
        refresh()
    }

    @objc private func removeSelected() {
        let rows = tableView.selectedRowIndexes
        guard !rows.isEmpty else { return }
        currentList = currentList.enumerated()
            .filter { !rows.contains($0.offset) }
            .map(\.element)
        validationFeedback = nil
        refresh()
    }

    func cancelFromKeyboard() { cancelTapped() }

    func submitFromKeyboard() { doneTapped() }

    @objc private func cancelTapped() { onFinish(nil) }

    @objc private func doneTapped() {
        onFinish(scope)
    }

    // MARK: - Rendering

    private func refresh() {
        tableView.reloadData()
        removeButton?.isEnabled = !tableView.selectedRowIndexes.isEmpty
        if let validationFeedback {
            summaryLabel.stringValue = validationFeedback
            summaryLabel.textColor = DevTypeTheme.statusOrange
            summaryLabel.setAccessibilityLabel(validationFeedback)
            summaryLabel.setAccessibilityHelp(validationFeedback)
        } else {
            let explanation = SnippetAppScopeSummary.explanation(
                include: includeApps,
                exclude: excludeApps,
                loc: loc
            )
            summaryLabel.stringValue = explanation
            summaryLabel.textColor = DevTypeTheme.textTertiary
            summaryLabel.setAccessibilityLabel(explanation)
            summaryLabel.setAccessibilityHelp(nil)
        }
        rebuildKeyViewLoop()
    }

    // MARK: - Table

    func numberOfRows(in tableView: NSTableView) -> Int { currentList.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard row < currentList.count else { return nil }
        let label = DevTypeTheme.makeLabel(
            currentList[row], style: .footnote, color: DevTypeTheme.textPrimary
        )
        label.setAccessibilityLabel(currentList[row])
        return label
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        removeButton?.isEnabled = !tableView.selectedRowIndexes.isEmpty
        rebuildKeyViewLoop()
    }
}

// MARK: - Summary

/// How a scope reads in one line. Pure, so the wording is testable without any UI.
enum SnippetAppScopeSummary {

    /// Chip title: short enough for the option row.
    static func chipTitle(include: [String], exclude: [String], loc: LocalizationManager) -> String {
        if include.isEmpty && exclude.isEmpty { return loc.s("appscope.chip.all") }
        if !include.isEmpty {
            return loc.p("appscope.chip.only", count: include.count, include.count)
        }
        return loc.p("appscope.chip.except", count: exclude.count, exclude.count)
    }

    /// The sentence in the sheet, which has to say what actually happens when both lists are
    /// populated — `SnippetModel.appliesTo` gives `excludeApps` precedence.
    static func explanation(include: [String], exclude: [String], loc: LocalizationManager) -> String {
        switch (include.isEmpty, exclude.isEmpty) {
        case (true, true):
            return loc.s("appscope.explain.all")
        case (false, true):
            return loc.s("appscope.explain.only")
        case (true, false):
            return loc.s("appscope.explain.except")
        case (false, false):
            return loc.s("appscope.explain.both")
        }
    }
}
