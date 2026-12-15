import AppKit
import ExpanderEngine
import UniformTypeIdentifiers

// MARK: - Shared entry normalization and validation

/// Canonical normalization, optional self-exclusion, and case-insensitive duplicate detection
/// shared by `AppListEditorView` (General Preferences, AI Preferences) and `SnippetAppScopeSheet`.
///
/// The working set grows as additions are accepted, so duplicates inside a single batch are
/// rejected with the same case-insensitive rule as already-saved entries.
struct AppListEntryPlan: Equatable {
    let additions: [String]
    let duplicateCount: Int
    let rejectedSelfCount: Int

    init(
        rawValues: [String],
        existing: [String],
        excludedSelfBundleID: String? = nil
    ) {
        let normalizedSelf = excludedSelfBundleID?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        var accepted = existing.map {
            $0.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        var additions: [String] = []
        var duplicateCount = 0
        var rejectedSelfCount = 0

        for raw in rawValues {
            let candidate = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !candidate.isEmpty else { continue }
            if let normalizedSelf,
               !normalizedSelf.isEmpty,
               candidate.caseInsensitiveCompare(normalizedSelf) == .orderedSame {
                rejectedSelfCount += 1
                continue
            }
            if accepted.contains(where: {
                $0.caseInsensitiveCompare(candidate) == .orderedSame
            }) {
                duplicateCount += 1
            } else {
                accepted.append(candidate)
                additions.append(candidate)
            }
        }

        self.additions = additions
        self.duplicateCount = duplicateCount
        self.rejectedSelfCount = rejectedSelfCount
    }
}

// MARK: - Shared NSOpenPanel app bundle picker

/// Presents an `NSOpenPanel` scoped to `.application` bundles in `/Applications` and resolves
/// selected app URLs to their exact bundle identifiers.
enum AppBundlePicker {
    static func present(
        from window: NSWindow?,
        prompt: String,
        completion: @escaping ([String]) -> Void
    ) {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.application]
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.prompt = prompt

        let handleResponse: (NSApplication.ModalResponse) -> Void = { response in
            guard response == .OK else { return }
            let bundleIDs = panel.urls.compactMap { Bundle(url: $0)?.bundleIdentifier }
            completion(bundleIDs)
        }

        if let window {
            panel.beginSheetModal(for: window, completionHandler: handleResponse)
        } else {
            handleResponse(panel.runModal())
        }
    }
}

// MARK: - Reusable app list editor view

struct AppListEditorConfiguration {
    let columnIdentifier: String
    let tableAccessibilityLabel: String
    let emptyMessage: String
    let bundleIDPlaceholder: String
    let quickActionSymbol: String
    let quickActionTitleFormat: (String) -> String
    let noRecentAppTitle: String
    let chooseAppTitle: String
    let addTitle: String
    let removeTitle: String
    let duplicateMessage: String
    let selfExcludedMessage: String
    let excludedSelfBundleID: () -> String?

    init(
        columnIdentifier: String,
        tableAccessibilityLabel: String,
        emptyMessage: String,
        bundleIDPlaceholder: String,
        quickActionSymbol: String,
        quickActionTitleFormat: @escaping (String) -> String,
        noRecentAppTitle: String,
        chooseAppTitle: String,
        addTitle: String,
        removeTitle: String,
        duplicateMessage: String,
        selfExcludedMessage: String,
        excludedSelfBundleID: @escaping () -> String? = { Bundle.main.bundleIdentifier }
    ) {
        self.columnIdentifier = columnIdentifier
        self.tableAccessibilityLabel = tableAccessibilityLabel
        self.emptyMessage = emptyMessage
        self.bundleIDPlaceholder = bundleIDPlaceholder
        self.quickActionSymbol = quickActionSymbol
        self.quickActionTitleFormat = quickActionTitleFormat
        self.noRecentAppTitle = noRecentAppTitle
        self.chooseAppTitle = chooseAppTitle
        self.addTitle = addTitle
        self.removeTitle = removeTitle
        self.duplicateMessage = duplicateMessage
        self.selfExcludedMessage = selfExcludedMessage
        self.excludedSelfBundleID = excludedSelfBundleID
    }
}

/// Table view for `AppListEditorView` that removes selected bundle IDs on unmodified
/// Delete or Forward Delete keystrokes.
final class AppListTableView: NSTableView {
    var onDelete: (() -> Void)?

    override func keyDown(with event: NSEvent) {
        if KeyboardNavigation.isDeleteKey(event), !selectedRowIndexes.isEmpty {
            onDelete?()
            return
        }
        super.keyDown(with: event)
    }
}

/// Reusable app bundle-ID list editor shared across Preferences cards.
///
/// Encapsulates the scrollable bundle ID table, empty-state label, inline bundle ID text field,
/// dynamic Last External App quick-action button, Choose App (`NSOpenPanel`) button, Add button,
/// Remove button, and inline validation feedback banner.
final class AppListEditorView: NSView, NSTableViewDataSource, NSTableViewDelegate {

    private let config: AppListEditorConfiguration
    private let tracker: LastExternalAppTracker
    private let announcement: (String) -> Void
    private let feedbackSound: () -> Void

    let tableView = AppListTableView()
    let bundleIDField = NSTextField()
    private let tableContainer = PreferenceTableAreaView()
    private let emptyLabel = DevTypeTheme.makeLabel(
        "",
        style: .caption,
        color: DevTypeTheme.textTertiary
    )
    private let feedbackBanner = NSView()
    private let feedbackLabel = DevTypeTheme.makeLabel(
        "",
        style: .caption2, weight: .medium,
        color: DevTypeTheme.statusOrange,
        wrapping: true
    )
    private(set) var quickActionButton: CapsuleButton!
    private(set) var chooseAppButton: CapsuleButton!
    private(set) var addButton: CapsuleButton!
    private(set) var removeButton: CapsuleButton!

    private var items: [String] = []
    private var trackerToken: UUID?
    private var keyWindowObserver: NSObjectProtocol?

    var onAdd: (([String]) -> Void)?
    var onRemove: (([String]) -> Void)?

    /// Exposed for tests inspecting the current inline feedback banner message.
    var validationFeedback: String? {
        feedbackBanner.isHidden ? nil : feedbackLabel.stringValue
    }

    init(
        configuration: AppListEditorConfiguration,
        tracker: LastExternalAppTracker = .shared,
        announcement: @escaping (String) -> Void = DevTypeAccessibility.announce,
        feedbackSound: @escaping () -> Void = { NSSound.beep() }
    ) {
        self.config = configuration
        self.tracker = tracker
        self.announcement = announcement
        self.feedbackSound = feedbackSound
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        setupUI()
        trackerToken = tracker.addObserver { [weak self] in
            if Thread.isMainThread {
                self?.refreshQuickAction()
            } else {
                DispatchQueue.main.async { [weak self] in
                    self?.refreshQuickAction()
                }
            }
        }
        refreshQuickAction()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        if let trackerToken {
            tracker.removeObserver(trackerToken)
        }
        if let keyWindowObserver {
            NotificationCenter.default.removeObserver(keyWindowObserver)
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let keyWindowObserver {
            NotificationCenter.default.removeObserver(keyWindowObserver)
            self.keyWindowObserver = nil
        }
        if let window {
            keyWindowObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.didBecomeKeyNotification,
                object: window,
                queue: .main
            ) { [weak self] _ in
                self?.refreshQuickAction()
            }
            refreshQuickAction()
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyDynamicLayerColors()
    }

    // MARK: - Public API

    func setItems(_ newItems: [String]) {
        items = newItems
        tableView.reloadData()
        emptyLabel.stringValue = items.isEmpty ? config.emptyMessage : ""
        emptyLabel.isHidden = !items.isEmpty
        refreshRemoveButton()
    }

    func refreshQuickAction() {
        if let externalApp = tracker.lastExternalApp {
            quickActionButton.title = config.quickActionTitleFormat(externalApp.localizedName)
            quickActionButton.isEnabled = true
        } else {
            quickActionButton.title = config.noRecentAppTitle
            quickActionButton.isEnabled = false
        }
    }

    func clearFeedback() {
        feedbackLabel.stringValue = ""
        feedbackLabel.setAccessibilityLabel("")
        feedbackLabel.setAccessibilityHelp(nil)
        feedbackBanner.isHidden = true
    }

    /// Validates, normalizes, and submits candidate bundle IDs through `AppListEntryPlan`.
    func addEntries(_ rawValues: [String]) {
        let plan = AppListEntryPlan(
            rawValues: rawValues,
            existing: items,
            excludedSelfBundleID: config.excludedSelfBundleID()
        )
        guard !plan.additions.isEmpty || plan.duplicateCount > 0 || plan.rejectedSelfCount > 0 else {
            return
        }

        if !plan.additions.isEmpty {
            onAdd?(plan.additions)
        }

        if plan.rejectedSelfCount > 0 {
            showFeedback(config.selfExcludedMessage)
        } else if plan.duplicateCount > 0 {
            showFeedback(config.duplicateMessage)
        } else {
            clearFeedback()
        }
    }

    // MARK: - Setup

    private func setupUI() {
        tableView.headerView = nil
        tableView.dtBindRowHeight(base: 22)
        tableView.backgroundColor = .clear
        tableView.gridStyleMask = []
        tableView.usesAlternatingRowBackgroundColors = false
        tableView.allowsMultipleSelection = true
        tableView.dataSource = self
        tableView.delegate = self
        tableView.addTableColumn(NSTableColumn(
            identifier: NSUserInterfaceItemIdentifier(config.columnIdentifier)
        ))
        tableView.setAccessibilityLabel(config.tableAccessibilityLabel)
        tableView.onDelete = { [weak self] in
            self?.removeSelectedTapped()
        }

        let scroll = NSScrollView()
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        scroll.drawsBackground = false
        scroll.documentView = tableView

        tableContainer.translatesAutoresizingMaskIntoConstraints = false
        tableContainer.wantsLayer = true
        tableContainer.layer?.cornerRadius = DevTypeTheme.Radius.control
        tableContainer.layer?.borderWidth = 1

        emptyLabel.translatesAutoresizingMaskIntoConstraints = false
        emptyLabel.alignment = .center
        emptyLabel.maximumNumberOfLines = 2
        emptyLabel.stringValue = config.emptyMessage
        tableContainer.addSubview(scroll)
        tableContainer.addSubview(emptyLabel)

        NSLayoutConstraint.activate([
            tableContainer.heightAnchor.constraint(equalToConstant: 110),
            scroll.topAnchor.constraint(equalTo: tableContainer.topAnchor, constant: 4),
            scroll.leadingAnchor.constraint(equalTo: tableContainer.leadingAnchor, constant: 6),
            scroll.trailingAnchor.constraint(equalTo: tableContainer.trailingAnchor, constant: -6),
            scroll.bottomAnchor.constraint(equalTo: tableContainer.bottomAnchor, constant: -4),
            emptyLabel.centerYAnchor.constraint(equalTo: tableContainer.centerYAnchor),
            emptyLabel.leadingAnchor.constraint(greaterThanOrEqualTo: tableContainer.leadingAnchor, constant: 16),
            emptyLabel.trailingAnchor.constraint(lessThanOrEqualTo: tableContainer.trailingAnchor, constant: -16),
            emptyLabel.centerXAnchor.constraint(equalTo: tableContainer.centerXAnchor)
        ])

        bundleIDField.translatesAutoresizingMaskIntoConstraints = false
        bundleIDField.placeholderString = config.bundleIDPlaceholder
        bundleIDField.dtBindFont(style: .footnote)
        bundleIDField.setAccessibilityLabel(config.bundleIDPlaceholder)
        bundleIDField.target = self
        bundleIDField.action = #selector(addTypedTapped)
        bundleIDField.setContentHuggingPriority(.defaultLow, for: .horizontal)
        bundleIDField.widthAnchor.constraint(greaterThanOrEqualToConstant: 160).isActive = true

        addButton = CapsuleButton(
            title: config.addTitle,
            symbol: "plus",
            style: .primary,
            target: self,
            action: #selector(addTypedTapped)
        )
        chooseAppButton = CapsuleButton(
            title: config.chooseAppTitle,
            symbol: "macwindow.badge.plus",
            style: .secondary,
            target: self,
            action: #selector(chooseAppTapped)
        )

        let inputRow = NSStackView(views: [bundleIDField, addButton, chooseAppButton])
        inputRow.orientation = .horizontal
        inputRow.alignment = .centerY
        inputRow.spacing = 8
        inputRow.translatesAutoresizingMaskIntoConstraints = false

        quickActionButton = CapsuleButton(
            title: config.noRecentAppTitle,
            symbol: config.quickActionSymbol,
            style: .secondary,
            target: self,
            action: #selector(quickActionTapped)
        )
        quickActionButton.isEnabled = false

        removeButton = CapsuleButton(
            title: config.removeTitle,
            symbol: "trash",
            style: .destructive,
            target: self,
            action: #selector(removeSelectedTapped)
        )
        removeButton.isEnabled = false

        let actionRow = NSStackView(views: [quickActionButton, removeButton])
        actionRow.orientation = .horizontal
        actionRow.alignment = .centerY
        actionRow.spacing = 8
        actionRow.translatesAutoresizingMaskIntoConstraints = false

        feedbackBanner.translatesAutoresizingMaskIntoConstraints = false
        feedbackBanner.wantsLayer = true
        feedbackBanner.layer?.cornerRadius = DevTypeTheme.Radius.control
        feedbackBanner.layer?.borderWidth = 1
        feedbackBanner.isHidden = true

        feedbackLabel.translatesAutoresizingMaskIntoConstraints = false
        feedbackBanner.addSubview(feedbackLabel)
        NSLayoutConstraint.activate([
            feedbackLabel.topAnchor.constraint(equalTo: feedbackBanner.topAnchor, constant: 6),
            feedbackLabel.bottomAnchor.constraint(equalTo: feedbackBanner.bottomAnchor, constant: -6),
            feedbackLabel.leadingAnchor.constraint(equalTo: feedbackBanner.leadingAnchor, constant: 10),
            feedbackLabel.trailingAnchor.constraint(equalTo: feedbackBanner.trailingAnchor, constant: -10)
        ])

        let rootStack = NSStackView(views: [tableContainer, inputRow, actionRow, feedbackBanner])
        rootStack.orientation = .vertical
        rootStack.alignment = .leading
        rootStack.spacing = 8
        rootStack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(rootStack)

        NSLayoutConstraint.activate([
            rootStack.topAnchor.constraint(equalTo: topAnchor),
            rootStack.leadingAnchor.constraint(equalTo: leadingAnchor),
            rootStack.trailingAnchor.constraint(equalTo: trailingAnchor),
            rootStack.bottomAnchor.constraint(equalTo: bottomAnchor),
            tableContainer.widthAnchor.constraint(equalTo: rootStack.widthAnchor),
            inputRow.widthAnchor.constraint(equalTo: rootStack.widthAnchor),
            feedbackBanner.widthAnchor.constraint(equalTo: rootStack.widthAnchor)
        ])

        applyDynamicLayerColors()
    }

    private func applyDynamicLayerColors() {
        // swiftlint:disable no_raw_layer_cgcolor
        dtPerformWithEffectiveAppearance {
            tableContainer.layer?.backgroundColor = DevTypeTheme.contrastOverlay(0.035).cgColor
            tableContainer.layer?.borderColor = DevTypeTheme.hairline.cgColor
            feedbackBanner.layer?.backgroundColor = DevTypeTheme.statusOrange.withAlphaComponent(0.10).cgColor
            feedbackBanner.layer?.borderColor = DevTypeTheme.statusOrange.withAlphaComponent(0.35).cgColor
        }
        // swiftlint:enable no_raw_layer_cgcolor
    }

    private func showFeedback(_ message: String) {
        feedbackLabel.stringValue = message
        feedbackLabel.textColor = DevTypeTheme.statusOrange
        feedbackLabel.setAccessibilityLabel(message)
        feedbackLabel.setAccessibilityHelp(message)
        feedbackBanner.isHidden = false
        feedbackSound()
        announcement(message)
    }

    private func refreshRemoveButton() {
        removeButton.isEnabled = !tableView.selectedRowIndexes.isEmpty
    }

    // MARK: - Actions

    @objc private func addTypedTapped() {
        let raw = bundleIDField.transientValue
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        addEntries([trimmed])
        bundleIDField.stringValue = ""
    }

    @objc private func chooseAppTapped() {
        AppBundlePicker.present(from: window, prompt: config.chooseAppTitle) { [weak self] ids in
            self?.addEntries(ids)
        }
    }

    @objc private func quickActionTapped() {
        guard let externalApp = tracker.lastExternalApp else {
            refreshQuickAction()
            return
        }
        addEntries([externalApp.bundleIdentifier])
    }

    @objc private func removeSelectedTapped() {
        let selected = tableView.selectedRowIndexes
        guard !selected.isEmpty else { return }
        let ids = selected.compactMap { items.indices.contains($0) ? items[$0] : nil }
        guard !ids.isEmpty else { return }
        clearFeedback()
        onRemove?(ids)
    }

    // MARK: - NSTableViewDataSource / NSTableViewDelegate

    func numberOfRows(in tableView: NSTableView) -> Int {
        items.count
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard items.indices.contains(row) else { return nil }
        let identifier = NSUserInterfaceItemIdentifier("appListRow.\(config.columnIdentifier)")
        let label: NSTextField
        if let reused = tableView.makeView(withIdentifier: identifier, owner: self) as? NSTextField {
            label = reused
        } else {
            label = NSTextField(labelWithString: "")
            label.identifier = identifier
            label.lineBreakMode = .byTruncatingTail
        }
        label.dtBindFont(style: .caption2, family: .monospaced)
        label.stringValue = items[row]
        label.textColor = DevTypeTheme.textPrimary
        label.setAccessibilityLabel(items[row])
        return label
    }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        let rowView = RoundedSelectionRowView.dequeue(from: tableView, owner: self)
        rowView.selectionRadius = 5
        rowView.selectionInset = NSEdgeInsets(top: 1, left: 2, bottom: 1, right: 2)
        return rowView
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        refreshRemoveButton()
    }
}
