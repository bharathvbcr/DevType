import AppKit
import ApplicationServices
import ExpanderEngine

final class AppScopeKeyablePanel: FormKeyablePanel {
    override var canBecomeMain: Bool { false }
}

/// The app, window-title, and browser-URL scope lists on a snippet or group, as the editor hands them around.
struct SnippetAppScope: Equatable {
    var includeApps: [String]
    var excludeApps: [String]
    var includeWindowTitles: [String]
    var excludeWindowTitles: [String]
    var includeURLs: [String]
    var excludeURLs: [String]

    init(
        includeApps: [String] = [],
        excludeApps: [String] = [],
        includeWindowTitles: [String] = [],
        excludeWindowTitles: [String] = [],
        includeURLs: [String] = [],
        excludeURLs: [String] = []
    ) {
        self.includeApps = includeApps
        self.excludeApps = excludeApps
        self.includeWindowTitles = includeWindowTitles
        self.excludeWindowTitles = excludeWindowTitles
        self.includeURLs = includeURLs
        self.excludeURLs = excludeURLs
    }

    static let unscoped = SnippetAppScope()

    var hasAppScope: Bool { !includeApps.isEmpty || !excludeApps.isEmpty }
    var hasWindowTitleScope: Bool { !includeWindowTitles.isEmpty || !excludeWindowTitles.isEmpty }
    var hasURLScope: Bool { !includeURLs.isEmpty || !excludeURLs.isEmpty }
    var isScoped: Bool { hasAppScope || hasWindowTitleScope || hasURLScope }

    var totalRuleCount: Int {
        includeApps.count + excludeApps.count
            + includeWindowTitles.count + excludeWindowTitles.count
            + includeURLs.count + excludeURLs.count
    }
}

/// Shared entry normalization and duplicate detection extracted into `AppListEntryPlan`.
typealias SnippetAppScopeEntryPlan = AppListEntryPlan

/// Editor for `SnippetModel` / `SnippetGroup` app, window-title, and browser-URL scope rules.
///
/// **All lists are always preserved.** A snippet or group can carry include and exclude rules across
/// apps, window titles, and URLs simultaneously; exclude lists always take precedence over include
/// lists, and switching tabs or modes never discards entries from other lists.
enum SnippetAppScopeSheet {
    /// Whether the sheet offers browser-URL rules. Enabled via bounded Accessibility-based URL
    /// resolution across all supported browsers and installed web apps, requiring no Apple Events
    /// entitlement or macOS Automation prompts.
    static let offersURLRules = true

    /// Sized once here so the panel, its glass container and the size lock can never disagree.
    static let panelSize = NSSize(width: 440, height: 470)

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

    /// Which scope dimension is currently being edited.
    enum Target: Int {
        case apps
        case windowTitles
        case urls
    }

    /// Which of the two lists is on screen. Both are kept in memory either way.
    private enum Mode: Int {
        case only
        case never
    }

    private let initialScope: SnippetAppScope
    private var includeApps: [String]
    private var excludeApps: [String]
    private var includeWindowTitles: [String]
    private var excludeWindowTitles: [String]
    private var includeURLs: [String]
    private var excludeURLs: [String]
    private let loc: LocalizationManager
    private let announcement: (String) -> Void
    private let feedbackSound: () -> Void
    private let accessibilityTrustedProvider: () -> Bool
    private let offersURLRules: Bool
    private let onFinish: (SnippetAppScope?) -> Void
    private var validationFeedback: String?

    private var target: Target = .apps
    private var mode: Mode = .only
    private let targetControl = DevTypeTheme.makeSegmentedControl()
    private let modeControl = DevTypeTheme.makeSegmentedControl()
    private let tableView = NSTableView()
    let bundleField = GlassTextField(style: .footnote, minimumHeight: 24)
    private let summaryLabel = DevTypeTheme.makeLabel(
        "", style: .micro, color: DevTypeTheme.textTertiary, wrapping: true
    )
    private let automationStatusLabel = DevTypeTheme.makeLabel(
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
        accessibilityTrustedProvider: @escaping () -> Bool = { AXIsProcessTrusted() },
        offersURLRules: Bool = SnippetAppScopeSheet.offersURLRules,
        onFinish: @escaping (SnippetAppScope?) -> Void
    ) {
        self.initialScope = scope
        self.includeApps = scope.includeApps
        self.excludeApps = scope.excludeApps
        self.includeWindowTitles = scope.includeWindowTitles
        self.excludeWindowTitles = scope.excludeWindowTitles
        self.includeURLs = scope.includeURLs
        self.excludeURLs = scope.excludeURLs
        self.loc = loc
        self.announcement = announcement
        self.feedbackSound = feedbackSound
        self.accessibilityTrustedProvider = accessibilityTrustedProvider
        self.offersURLRules = offersURLRules
        self.onFinish = onFinish
        super.init(nibName: nil, bundle: nil)
        // Open on whichever dimension and list already has entries, so an existing rule does not
        // look unscoped on open.
        if scope.hasAppScope {
            target = .apps
            if scope.includeApps.isEmpty && !scope.excludeApps.isEmpty { mode = .never }
        } else if scope.hasWindowTitleScope {
            target = .windowTitles
            if scope.includeWindowTitles.isEmpty && !scope.excludeWindowTitles.isEmpty { mode = .never }
        } else if offersURLRules, scope.hasURLScope {
            target = .urls
            if scope.includeURLs.isEmpty && !scope.excludeURLs.isEmpty { mode = .never }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    private var currentList: [String] {
        get {
            switch (target, mode) {
            case (.apps, .only): return includeApps
            case (.apps, .never): return excludeApps
            case (.windowTitles, .only): return includeWindowTitles
            case (.windowTitles, .never): return excludeWindowTitles
            case (.urls, .only): return includeURLs
            case (.urls, .never): return excludeURLs
            }
        }
        set {
            switch (target, mode) {
            case (.apps, .only): includeApps = newValue
            case (.apps, .never): excludeApps = newValue
            case (.windowTitles, .only): includeWindowTitles = newValue
            case (.windowTitles, .never): excludeWindowTitles = newValue
            case (.urls, .only): includeURLs = newValue
            case (.urls, .never): excludeURLs = newValue
            }
        }
    }

    var scope: SnippetAppScope {
        SnippetAppScope(
            includeApps: includeApps,
            excludeApps: excludeApps,
            includeWindowTitles: includeWindowTitles,
            excludeWindowTitles: excludeWindowTitles,
            includeURLs: includeURLs,
            excludeURLs: excludeURLs
        )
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

        targetControl.translatesAutoresizingMaskIntoConstraints = false
        // The URL segment is last, so dropping it leaves the other indices equal to `Target`.
        targetControl.segmentCount = offersURLRules ? 3 : 2
        targetControl.setLabel(loc.s("appscope.target.apps"), forSegment: 0)
        targetControl.setLabel(loc.s("appscope.target.windowTitles"), forSegment: 1)
        if offersURLRules {
            targetControl.setLabel(loc.s("appscope.target.urls"), forSegment: 2)
        }
        targetControl.segmentStyle = .rounded
        targetControl.trackingMode = .selectOne
        targetControl.selectedSegment = target.rawValue
        targetControl.target = self
        targetControl.action = #selector(targetChanged)
        targetControl.setAccessibilityLabel(loc.s("appscope.target.label"))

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

        automationStatusLabel.translatesAutoresizingMaskIntoConstraints = false
        automationStatusLabel.preferredMaxLayoutWidth = SnippetAppScopeSheet.panelSize.width - 40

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
        tableView.dtBindRowHeight(base: 26)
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

        let chooseButton = DevTypeTheme.makeButton(
            title: loc.s("appscope.chooseApp"), target: self, action: #selector(primaryFieldAction)
        )
        chooseButton.translatesAutoresizingMaskIntoConstraints = false
        chooseButton.bezelStyle = .rounded
        self.chooseButton = chooseButton

        let remove = DevTypeTheme.makeButton(title: loc.s("appscope.remove"), target: self, action: #selector(removeSelected))
        remove.translatesAutoresizingMaskIntoConstraints = false
        remove.bezelStyle = .rounded
        remove.isEnabled = false
        removeButton = remove

        let cancel = DevTypeTheme.makeButton(title: loc.s("common.cancel"), target: self, action: #selector(cancelTapped))
        cancel.translatesAutoresizingMaskIntoConstraints = false
        cancel.bezelStyle = .rounded
        cancel.keyEquivalent = "\u{1b}"
        cancelButton = cancel

        let done = CapsuleButton(title: loc.s("common.done"), target: self, action: #selector(doneTapped))
        done.translatesAutoresizingMaskIntoConstraints = false
        done.keyEquivalent = "\r"
        doneButton = done

        for view in [
            badge, title, targetControl, modeControl, summaryLabel, scroll,
            bundleField, chooseButton, remove, automationStatusLabel
        ] {
            body.addSubview(view)
        }
        for view in [cancel, done] {
            footer.addSubview(view)
        }

        let scrollHeight = scroll.heightAnchor.constraint(
            equalToConstant: ThemeEngine.shared.snapshot.scaled(140)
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

            targetControl.topAnchor.constraint(equalTo: badge.bottomAnchor, constant: 14),
            targetControl.leadingAnchor.constraint(equalTo: body.leadingAnchor, constant: 20),
            targetControl.trailingAnchor.constraint(equalTo: body.trailingAnchor, constant: -20),

            modeControl.topAnchor.constraint(equalTo: targetControl.bottomAnchor, constant: 8),
            modeControl.leadingAnchor.constraint(equalTo: targetControl.leadingAnchor),
            modeControl.trailingAnchor.constraint(equalTo: targetControl.trailingAnchor),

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

            automationStatusLabel.topAnchor.constraint(equalTo: remove.bottomAnchor, constant: 8),
            automationStatusLabel.leadingAnchor.constraint(equalTo: modeControl.leadingAnchor),
            automationStatusLabel.trailingAnchor.constraint(equalTo: modeControl.trailingAnchor),
            automationStatusLabel.bottomAnchor.constraint(equalTo: body.bottomAnchor, constant: -10),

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
        listScrollHeightConstraint?.constant = snapshot.scaled(140)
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
                [targetControl],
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

    @objc private func targetChanged() {
        target = Target(rawValue: targetControl.selectedSegment) ?? .apps
        validationFeedback = nil
        refresh()
    }

    @objc private func modeChanged() {
        mode = Mode(rawValue: modeControl.selectedSegment) ?? .only
        validationFeedback = nil
        refresh()
    }

    @objc private func primaryFieldAction() {
        if target == .apps {
            chooseApp()
        } else {
            addTyped()
        }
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
        if let anchor = chooseButton {
            RunningAppsMenu.present(
                from: anchor,
                window: window,
                browsePrompt: loc.s("appscope.chooseApp"),
                browseTitle: loc.s("applist.browseApplications")
            ) { [weak self] ids in
                self?.addEntries(ids)
            }
        } else {
            AppBundlePicker.present(from: window, prompt: loc.s("appscope.chooseApp")) { [weak self] ids in
                self?.addEntries(ids)
            }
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

    var targetSegmentCountForTesting: Int { targetControl.segmentCount }
    var currentTargetForTesting: Target { target }
    var urlAccessibilityStatusTextForTesting: String { automationStatusLabel.stringValue }

    /// Test helper to switch the active scope target without simulating a segmented control click.
    func selectTargetForTesting(_ newTarget: Target) {
        guard offersURLRules || newTarget != .urls else { return }
        target = newTarget
        targetControl.selectedSegment = newTarget.rawValue
        validationFeedback = nil
        refresh()
    }

    /// Test helper to switch between include ("Only in") and exclude ("Never in") lists.
    func selectExcludeModeForTesting(_ exclude: Bool) {
        mode = exclude ? .never : .only
        modeControl.selectedSegment = mode.rawValue
        validationFeedback = nil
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

        let placeholder: String
        switch target {
        case .apps:
            placeholder = loc.s("appscope.bundleID.placeholder")
            chooseButton?.title = loc.s("appscope.chooseApp")
        case .windowTitles:
            placeholder = loc.s("appscope.windowTitle.placeholder")
            chooseButton?.title = loc.s("appscope.add")
        case .urls:
            placeholder = loc.s("appscope.url.placeholder")
            chooseButton?.title = loc.s("appscope.add")
        }
        bundleField.placeholderString = placeholder
        bundleField.setAccessibilityLabel(placeholder)

        if let validationFeedback {
            summaryLabel.stringValue = validationFeedback
            summaryLabel.textColor = DevTypeTheme.statusOrange
            summaryLabel.setAccessibilityLabel(validationFeedback)
            summaryLabel.setAccessibilityHelp(validationFeedback)
        } else {
            let explanation = SnippetAppScopeSummary.explanation(
                scope: scope,
                target: target,
                loc: loc
            )
            summaryLabel.stringValue = explanation
            summaryLabel.textColor = DevTypeTheme.textTertiary
            summaryLabel.setAccessibilityLabel(explanation)
            summaryLabel.setAccessibilityHelp(nil)
        }

        // Browser URL resolution uses Accessibility rather than Apple Events, so never invoke
        // `AEDeterminePermissionToAutomateTarget` when opening or editing the URLs tab.
        let showAccessibilityStatus = offersURLRules && (target == .urls || scope.hasURLScope)
        automationStatusLabel.isHidden = !showAccessibilityStatus
        if showAccessibilityStatus {
            let statusText = SnippetAppScopeSummary.urlAccessibilityStatus(
                isTrusted: accessibilityTrustedProvider(),
                loc: loc
            )
            automationStatusLabel.stringValue = statusText
            automationStatusLabel.setAccessibilityLabel(statusText)
        } else {
            automationStatusLabel.stringValue = ""
            automationStatusLabel.setAccessibilityLabel(nil)
        }

        rebuildKeyViewLoop()
    }

    // MARK: - Table

    func numberOfRows(in tableView: NSTableView) -> Int { currentList.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard row < currentList.count else { return nil }
        if target == .apps {
            let identifier = NSUserInterfaceItemIdentifier("appScopeRow.apps")
            let rowView: AppIdentityRowView
            if let reused = tableView.makeView(withIdentifier: identifier, owner: self) as? AppIdentityRowView {
                rowView = reused
            } else {
                rowView = AppIdentityRowView()
                rowView.identifier = identifier
            }
            rowView.configure(bundleID: currentList[row])
            return rowView
        }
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

    /// Chip title: short enough for the option row (app-only backward-compatible overload).
    static func chipTitle(include: [String], exclude: [String], loc: LocalizationManager) -> String {
        if include.isEmpty && exclude.isEmpty { return loc.s("appscope.chip.all") }
        if !include.isEmpty {
            return loc.p("appscope.chip.only", count: include.count, include.count)
        }
        return loc.p("appscope.chip.except", count: exclude.count, exclude.count)
    }

    /// Chip title across apps, window titles, and browser URLs.
    static func chipTitle(scope: SnippetAppScope, loc: LocalizationManager) -> String {
        guard scope.isScoped else { return loc.s("appscope.chip.all") }
        if !scope.hasWindowTitleScope && !scope.hasURLScope {
            return chipTitle(include: scope.includeApps, exclude: scope.excludeApps, loc: loc)
        }
        return loc.p("appscope.chip.rules", count: scope.totalRuleCount, scope.totalRuleCount)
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

    /// Dimension-specific explanation shown inside `SnippetAppScopeSheet`.
    static func explanation(
        scope: SnippetAppScope,
        target: AppScopeController.Target,
        loc: LocalizationManager
    ) -> String {
        switch target {
        case .apps:
            return explanation(include: scope.includeApps, exclude: scope.excludeApps, loc: loc)
        case .windowTitles:
            switch (scope.includeWindowTitles.isEmpty, scope.excludeWindowTitles.isEmpty) {
            case (true, true): return loc.s("appscope.explain.windowTitle.all")
            case (false, true): return loc.s("appscope.explain.windowTitle.only")
            case (true, false): return loc.s("appscope.explain.windowTitle.except")
            case (false, false): return loc.s("appscope.explain.windowTitle.both")
            }
        case .urls:
            switch (scope.includeURLs.isEmpty, scope.excludeURLs.isEmpty) {
            case (true, true): return loc.s("appscope.explain.url.all")
            case (false, true): return loc.s("appscope.explain.url.only")
            case (true, false): return loc.s("appscope.explain.url.except")
            case (false, false): return loc.s("appscope.explain.url.both")
            }
        }
    }

    /// Formats the Accessibility readiness status shown for browser URL scoping.
    static func urlAccessibilityStatus(
        isTrusted: Bool,
        loc: LocalizationManager
    ) -> String {
        loc.s(isTrusted ? "appscope.url.accessibility.ready" : "appscope.url.accessibility.required")
    }

    /// Formats non-prompting macOS Automation permission statuses for supported browsers.
    static func automationStatusSummary(
        statuses: [(BrowserURLBridge.SupportedBrowser, BrowserURLBridge.AutomationPermissionStatus)],
        loc: LocalizationManager
    ) -> String {
        let items = statuses.map { browser, status -> String in
            let statusWord: String
            switch status {
            case .authorized: statusWord = loc.s("appscope.automation.authorized")
            case .denied: statusWord = loc.s("appscope.automation.denied")
            case .notDetermined: statusWord = loc.s("appscope.automation.notDetermined")
            case .notRunning: statusWord = loc.s("appscope.automation.notRunning")
            case .unsupported: statusWord = loc.s("appscope.automation.unsupported")
            }
            return "\(browser.displayName) (\(statusWord))"
        }
        return loc.s("appscope.automation.status", items.joined(separator: ", "))
    }
}
