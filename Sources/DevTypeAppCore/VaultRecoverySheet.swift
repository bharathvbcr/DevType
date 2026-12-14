import AppKit
import ExpanderEngine

// MARK: - Quarantined archive row view

/// Renders value-free metadata (filename, modification date, byte size) for one quarantined
/// `secrets.enc.unreadable*` archive copy.
private final class QuarantinedArchiveRowView: NSView {
    private let nameLabel = DevTypeTheme.makeLabel(
        "",
        style: .caption,
        weight: .semibold,
        family: .monospaced,
        color: DevTypeTheme.textPrimary
    )
    private let detailLabel = DevTypeTheme.makeLabel(
        "",
        style: .caption2,
        color: DevTypeTheme.textSecondary
    )

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false
        nameLabel.lineBreakMode = .byTruncatingMiddle
        nameLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        detailLabel.lineBreakMode = .byTruncatingTail
        detailLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let stack = NSStackView(views: [nameLabel, detailLabel])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 2
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)

        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -10),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(_ archive: QuarantinedVaultArchive, dateFormatter: DateFormatter) {
        let sizeText = ByteCountFormatter.string(fromByteCount: archive.byteSize, countStyle: .file)
        let dateText = archive.modificationDate.map { dateFormatter.string(from: $0) } ?? "—"
        let metadata = "\(dateText) · \(sizeText)"
        nameLabel.stringValue = archive.fileName
        detailLabel.stringValue = metadata
        toolTip = "\(archive.fileName)\n\(metadata)"
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        setAccessibilityLabel("\(archive.fileName), \(metadata)")
    }
}

// MARK: - Guided Vault Recovery View Controller

/// Guided recovery surface for secret vault issues: lists active vault conditions, runs the
/// interactive Keychain repair pass with progress feedback, displays value-free metadata for
/// quarantined `.unreadable` archive copies, and provides Reveal in Finder, Copy Sanitized
/// Diagnostics, and confirmation-gated removal of obsolete quarantine files.
///
/// Never displays secret values, snippet titles, or raw UUID accounts.
final class VaultRecoveryViewController: NSViewController, NSTableViewDataSource, NSTableViewDelegate {
    private let monitor: VaultHealthMonitor
    private let store: SecretStore
    private let loc: LocalizationManager
    private let onDismiss: () -> Void
    private let revealInFinder: (URL) -> Void
    private let copyToPasteboard: (String) -> Bool

    private let statusBadge = PillBadgeView(text: "", tint: DevTypeTheme.statusGreen, showsDot: true)
    private let issuesLabel = DevTypeTheme.makeLabel(
        "",
        style: .caption,
        color: DevTypeTheme.textPrimary,
        wrapping: true
    )
    private let repairSpinner = NSProgressIndicator()
    private let feedbackLabel = DevTypeTheme.makeLabel(
        "",
        style: .caption2,
        color: DevTypeTheme.textSecondary,
        wrapping: true
    )
    private let archiveTable = NSTableView()
    private let emptyArchivesLabel = DevTypeTheme.makeLabel(
        "",
        style: .caption2,
        color: DevTypeTheme.textTertiary,
        wrapping: true
    )
    private let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter
    }()

    private var repairButton: CapsuleButton?
    private var refreshButton: CapsuleButton?
    private var copyDiagnosticsButton: CapsuleButton?
    private var revealButton: CapsuleButton?
    private var removeButton: CapsuleButton?
    private var doneButton: CapsuleButton?

    private var observerToken: UUID?
    private var archives: [QuarantinedVaultArchive] = []
    private var isRepairRunning = false

    var quarantinedArchivesForTesting: [QuarantinedVaultArchive] { archives }
    var isRepairInFlightForTesting: Bool { isRepairRunning }
    var activeIssuesTextForTesting: String { issuesLabel.stringValue }
    var feedbackTextForTesting: String { feedbackLabel.stringValue }

    init(
        monitor: VaultHealthMonitor = .shared,
        store: SecretStore = .shared,
        loc: LocalizationManager = .shared,
        revealInFinder: @escaping (URL) -> Void = { url in
            NSWorkspace.shared.activateFileViewerSelecting([url])
        },
        copyToPasteboard: @escaping (String) -> Bool = { DiagnosticReport.copyToPasteboard($0) },
        onDismiss: @escaping () -> Void = {}
    ) {
        self.monitor = monitor
        self.store = store
        self.loc = loc
        self.revealInFinder = revealInFinder
        self.copyToPasteboard = copyToPasteboard
        self.onDismiss = onDismiss
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        if let observerToken {
            monitor.removeObserver(observerToken)
        }
    }

    override func loadView() {
        let root = ThemedSurfaceView(
            frame: NSRect(x: 0, y: 0, width: 580, height: 520),
            background: { DevTypeTheme.windowBackground }
        )
        view = root

        let iconBadge = IconBadgeView(symbol: "lock.shield.fill", tint: DevTypeTheme.statusOrange, size: 34, pointSize: 15)
        let titleLabel = DevTypeTheme.makeLabel(
            loc.s("vault.recovery.title"),
            style: .largeTitle,
            weight: .semibold,
            color: DevTypeTheme.textPrimary
        )
        let subtitleLabel = DevTypeTheme.makeLabel(
            loc.s("vault.recovery.subtitle"),
            style: .caption2,
            color: DevTypeTheme.textTertiary,
            wrapping: true
        )
        let headingStack = NSStackView(views: [titleLabel, subtitleLabel])
        headingStack.orientation = .vertical
        headingStack.alignment = .leading
        headingStack.spacing = 2
        headingStack.setContentHuggingPriority(.defaultLow, for: .horizontal)
        headingStack.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let header = NSStackView(views: [iconBadge, headingStack, statusBadge])
        header.orientation = .horizontal
        header.alignment = .top
        header.spacing = 10

        // Active issues & Keychain repair card
        let issuesCard = GlassCardView(tint: DevTypeTheme.accent.withAlphaComponent(0.05))
        issuesCard.translatesAutoresizingMaskIntoConstraints = false

        let issuesHeader = DevTypeTheme.makeLabel(
            loc.s("vault.recovery.issues.title"),
            style: .caption,
            weight: .semibold,
            color: DevTypeTheme.textPrimary
        )
        issuesLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        repairSpinner.style = .spinning
        repairSpinner.controlSize = .small
        repairSpinner.isDisplayedWhenStopped = false
        repairSpinner.translatesAutoresizingMaskIntoConstraints = false

        let repairBtn = CapsuleButton(
            title: loc.s("vault.recovery.repairKeychain"),
            symbol: "wrench.and.screwdriver",
            style: .primary,
            target: self,
            action: #selector(repairKeychainTapped)
        )
        repairButton = repairBtn

        let refreshBtn = CapsuleButton(
            title: loc.s("vault.recovery.refresh"),
            symbol: "arrow.clockwise",
            style: .secondary,
            target: self,
            action: #selector(refreshTapped)
        )
        refreshButton = refreshBtn

        let copyDiagBtn = CapsuleButton(
            title: loc.s("vault.recovery.copyDiagnostics"),
            symbol: "doc.on.doc",
            style: .secondary,
            target: self,
            action: #selector(copyDiagnosticsTapped)
        )
        copyDiagnosticsButton = copyDiagBtn

        let repairRow = NSStackView(views: [repairBtn, refreshBtn, copyDiagBtn, repairSpinner])
        repairRow.orientation = .horizontal
        repairRow.alignment = .centerY
        repairRow.spacing = 8

        feedbackLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        feedbackLabel.isHidden = true

        let issuesStack = NSStackView(views: [issuesHeader, issuesLabel, repairRow, feedbackLabel])
        issuesStack.orientation = .vertical
        issuesStack.alignment = .leading
        issuesStack.spacing = 8
        issuesStack.translatesAutoresizingMaskIntoConstraints = false
        issuesCard.contentView.addSubview(issuesStack)

        // Quarantined archives card
        let archiveCard = GlassCardView(tint: DevTypeTheme.statusOrange.withAlphaComponent(0.05))
        archiveCard.translatesAutoresizingMaskIntoConstraints = false

        let archiveTitle = DevTypeTheme.makeLabel(
            loc.s("vault.recovery.quarantined.title"),
            style: .caption,
            weight: .semibold,
            color: DevTypeTheme.textPrimary
        )
        let archiveSubtitle = DevTypeTheme.makeLabel(
            loc.s("vault.recovery.quarantined.subtitle"),
            style: .micro,
            color: DevTypeTheme.textTertiary,
            wrapping: true
        )
        archiveSubtitle.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let column = NSTableColumn(identifier: .init("quarantinedArchive"))
        column.resizingMask = .autoresizingMask
        archiveTable.addTableColumn(column)
        archiveTable.headerView = nil
        archiveTable.dtBindRowHeight(base: 42)
        archiveTable.style = .inset
        archiveTable.backgroundColor = .clear
        archiveTable.dataSource = self
        archiveTable.delegate = self
        archiveTable.setAccessibilityLabel(loc.s("vault.recovery.quarantined.title"))

        let scroll = NSScrollView()
        scroll.documentView = archiveTable
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.translatesAutoresizingMaskIntoConstraints = false

        emptyArchivesLabel.stringValue = loc.s("vault.recovery.quarantined.empty")
        emptyArchivesLabel.alignment = .center
        emptyArchivesLabel.translatesAutoresizingMaskIntoConstraints = false

        let tableContainer = NSView()
        tableContainer.translatesAutoresizingMaskIntoConstraints = false
        tableContainer.addSubview(scroll)
        tableContainer.addSubview(emptyArchivesLabel)

        let revealBtn = CapsuleButton(
            title: loc.s("common.revealInFinder"),
            symbol: "folder",
            style: .secondary,
            target: self,
            action: #selector(revealSelectedArchiveTapped)
        )
        revealButton = revealBtn

        let removeBtn = CapsuleButton(
            title: loc.s("vault.recovery.quarantined.remove"),
            symbol: "trash",
            style: .destructive,
            target: self,
            action: #selector(removeSelectedArchiveTapped)
        )
        removeButton = removeBtn

        let archiveActions = NSStackView(views: [revealBtn, removeBtn])
        archiveActions.orientation = .horizontal
        archiveActions.alignment = .centerY
        archiveActions.spacing = 8

        let archiveStack = NSStackView(views: [archiveTitle, archiveSubtitle, tableContainer, archiveActions])
        archiveStack.orientation = .vertical
        archiveStack.alignment = .leading
        archiveStack.spacing = 8
        archiveStack.translatesAutoresizingMaskIntoConstraints = false
        archiveCard.contentView.addSubview(archiveStack)

        // Footer
        let doneBtn = CapsuleButton(
            title: loc.s("common.done"),
            style: .secondary,
            target: self,
            action: #selector(doneTapped)
        )
        doneBtn.keyEquivalent = "\u{1b}"
        doneButton = doneBtn

        let footerSpacer = NSView()
        footerSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let footer = NSStackView(views: [footerSpacer, doneBtn])
        footer.orientation = .horizontal
        footer.alignment = .centerY

        let rootStack = NSStackView(views: [header, issuesCard, archiveCard, footer])
        rootStack.orientation = .vertical
        rootStack.alignment = .leading
        rootStack.spacing = 14
        rootStack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(rootStack)

        NSLayoutConstraint.activate([
            rootStack.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 22),
            rootStack.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -22),
            rootStack.topAnchor.constraint(equalTo: view.topAnchor, constant: 20),
            rootStack.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -20),

            header.widthAnchor.constraint(equalTo: rootStack.widthAnchor),
            issuesCard.widthAnchor.constraint(equalTo: rootStack.widthAnchor),
            archiveCard.widthAnchor.constraint(equalTo: rootStack.widthAnchor),
            footer.widthAnchor.constraint(equalTo: rootStack.widthAnchor),

            issuesStack.leadingAnchor.constraint(equalTo: issuesCard.contentView.leadingAnchor, constant: 14),
            issuesStack.trailingAnchor.constraint(equalTo: issuesCard.contentView.trailingAnchor, constant: -14),
            issuesStack.topAnchor.constraint(equalTo: issuesCard.contentView.topAnchor, constant: 12),
            issuesStack.bottomAnchor.constraint(equalTo: issuesCard.contentView.bottomAnchor, constant: -12),

            archiveStack.leadingAnchor.constraint(equalTo: archiveCard.contentView.leadingAnchor, constant: 14),
            archiveStack.trailingAnchor.constraint(equalTo: archiveCard.contentView.trailingAnchor, constant: -14),
            archiveStack.topAnchor.constraint(equalTo: archiveCard.contentView.topAnchor, constant: 12),
            archiveStack.bottomAnchor.constraint(equalTo: archiveCard.contentView.bottomAnchor, constant: -12),

            tableContainer.widthAnchor.constraint(equalTo: archiveStack.widthAnchor),
            tableContainer.heightAnchor.constraint(greaterThanOrEqualToConstant: 120),
            scroll.leadingAnchor.constraint(equalTo: tableContainer.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: tableContainer.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: tableContainer.topAnchor),
            scroll.bottomAnchor.constraint(equalTo: tableContainer.bottomAnchor),
            emptyArchivesLabel.centerXAnchor.constraint(equalTo: tableContainer.centerXAnchor),
            emptyArchivesLabel.centerYAnchor.constraint(equalTo: tableContainer.centerYAnchor),
            emptyArchivesLabel.leadingAnchor.constraint(greaterThanOrEqualTo: tableContainer.leadingAnchor, constant: 12),
            emptyArchivesLabel.trailingAnchor.constraint(lessThanOrEqualTo: tableContainer.trailingAnchor, constant: -12)
        ])
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        observerToken = monitor.addObserver { [weak self] _ in
            self?.renderSnapshot()
        }
        monitor.refresh()
    }

    private func renderSnapshot() {
        let snapshot = monitor.snapshot
        let condition = monitor.condition

        if let condition {
            let tint = condition.isBlocking ? DevTypeTheme.accent : DevTypeTheme.statusOrange
            statusBadge.update(
                text: loc.s(condition.isBlocking ? "vault.status.needsAttention" : "vault.status.warning"),
                tint: tint
            )
        } else {
            statusBadge.update(text: loc.s("vault.status.healthy"), tint: DevTypeTheme.statusGreen)
        }

        var issueLines: [String] = []
        if snapshot.masterKeyACLMismatch {
            issueLines.append("• " + loc.s("vault.issue.masterKeyACL"))
        }
        if snapshot.unreadableLiveArchive {
            issueLines.append("• " + loc.s("vault.issue.unreadableArchive"))
        }
        if !snapshot.quarantinedArchives.isEmpty {
            issueLines.append("• " + loc.s("vault.issue.quarantinedCount", "\(snapshot.quarantinedArchives.count)"))
        }
        if snapshot.pendingLegacyAccountCount > 0 {
            issueLines.append("• " + loc.s("vault.issue.pendingLegacy", "\(snapshot.pendingLegacyAccountCount)"))
        }
        if snapshot.keychainLocked {
            issueLines.append("• " + loc.s("vault.issue.keychainLocked"))
        }
        if issueLines.isEmpty {
            issuesLabel.stringValue = loc.s("vault.issues.none")
            issuesLabel.textColor = DevTypeTheme.statusGreen
        } else {
            issuesLabel.stringValue = issueLines.joined(separator: "\n")
            issuesLabel.textColor = DevTypeTheme.textPrimary
        }

        let selectedFileName = selectedArchive?.fileName
        archives = snapshot.quarantinedArchives
        archiveTable.reloadData()
        if let selectedFileName, let row = archives.firstIndex(where: { $0.fileName == selectedFileName }) {
            archiveTable.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        } else if !archives.isEmpty && archiveTable.selectedRow < 0 {
            archiveTable.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        }
        emptyArchivesLabel.isHidden = !archives.isEmpty
        refreshActionButtons()
    }

    private var selectedArchive: QuarantinedVaultArchive? {
        archives.indices.contains(archiveTable.selectedRow) ? archives[archiveTable.selectedRow] : nil
    }

    private func refreshActionButtons() {
        repairButton?.isEnabled = !isRepairRunning
        refreshButton?.isEnabled = !isRepairRunning
        let hasSelection = selectedArchive != nil
        revealButton?.isEnabled = hasSelection
        removeButton?.isEnabled = hasSelection && !isRepairRunning
    }

    private func showFeedback(_ message: String, isError: Bool = false) {
        feedbackLabel.stringValue = message
        feedbackLabel.textColor = isError ? DevTypeTheme.accentBright : DevTypeTheme.statusGreen
        feedbackLabel.isHidden = message.isEmpty
    }

    // MARK: - Actions

    @objc func repairKeychainTapped() {
        guard !isRepairRunning else { return }
        let pending = max(
            store.accountsNeedingAuthorizationCount(),
            monitor.snapshot.totalAccountsNeedingAuthorization
        )
        guard pending > 0 || monitor.snapshot.masterKeyACLMismatch else {
            showFeedback(loc.s("prefs.advanced.secretRepair.none"), isError: false)
            monitor.refresh()
            return
        }
        let dialogCount = max(1, pending)
        DevTypeAlert.present(
            title: loc.s("prefs.advanced.secretRepair.title"),
            message: loc.s("prefs.advanced.secretRepair.message", "\(dialogCount)"),
            buttons: [loc.s("secret.migrate.continue"), loc.s("common.cancel")],
            window: view.window
        ) { [weak self] index in
            guard let self, index == 0 else { return }
            self.runInteractiveRepair()
        }
    }

    private func runInteractiveRepair() {
        isRepairRunning = true
        repairSpinner.startAnimation(nil)
        feedbackLabel.stringValue = loc.s("prefs.advanced.secretRepair.running")
        feedbackLabel.textColor = DevTypeTheme.textSecondary
        feedbackLabel.isHidden = false
        refreshActionButtons()

        let store = self.store
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let summary = store.migrateLegacy(allowInteraction: true)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.isRepairRunning = false
                self.repairSpinner.stopAnimation(nil)
                let outstanding = summary.needsUser + summary.failed
                if outstanding > 0 {
                    self.showFeedback(
                        self.loc.s("prefs.advanced.secretRepair.partial", "\(outstanding)"),
                        isError: true
                    )
                } else {
                    self.showFeedback(
                        self.loc.s("prefs.advanced.secretRepair.result", "\(summary.migrated)"),
                        isError: false
                    )
                }
                self.refreshActionButtons()
                self.monitor.refresh()
            }
        }
    }

    @objc func refreshTapped() {
        monitor.refresh()
    }

    @objc func copyDiagnosticsTapped() {
        let didCopy = copyToPasteboard(monitor.sanitizedDiagnosticsReport())
        showFeedback(
            loc.s(didCopy ? "vault.recovery.diagnostics.copied" : "prefs.advanced.copyFailed"),
            isError: !didCopy
        )
    }

    @objc func revealSelectedArchiveTapped() {
        guard let archive = selectedArchive else { return }
        revealInFinder(archive.url)
    }

    @objc func removeSelectedArchiveTapped() {
        guard let archive = selectedArchive else { return }
        DevTypeAlert.confirm(
            title: loc.s("vault.recovery.quarantined.remove.confirm.title"),
            message: loc.s("vault.recovery.quarantined.remove.confirm.message", archive.fileName),
            confirmTitle: loc.s("vault.recovery.quarantined.remove"),
            destructive: true,
            style: .warning,
            window: view.window
        ) { [weak self] in
            guard let self else { return }
            let store = self.store
            let fileName = archive.fileName
            DispatchQueue.global(qos: .utility).async { [weak self] in
                let removed = store.deleteQuarantinedArchive(named: fileName)
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    self.showFeedback(
                        self.loc.s(
                            removed
                                ? "vault.recovery.quarantined.removed"
                                : "vault.recovery.quarantined.removeFailed"
                        ),
                        isError: !removed
                    )
                    self.monitor.refresh()
                }
            }
        }
    }

    @objc private func doneTapped() {
        onDismiss()
    }

    // MARK: - NSTableViewDataSource / NSTableViewDelegate

    func numberOfRows(in tableView: NSTableView) -> Int {
        archives.count
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard archives.indices.contains(row) else { return nil }
        let identifier = NSUserInterfaceItemIdentifier("quarantinedArchiveRow")
        let cell: QuarantinedArchiveRowView
        if let reused = tableView.makeView(withIdentifier: identifier, owner: self) as? QuarantinedArchiveRowView {
            cell = reused
        } else {
            cell = QuarantinedArchiveRowView()
            cell.identifier = identifier
        }
        cell.configure(archives[row], dateFormatter: dateFormatter)
        return cell
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        refreshActionButtons()
    }
}

// MARK: - Sheet / Window presenter

enum VaultRecoverySheet {
    /// Presents `VaultRecoveryViewController` as a sheet on `host` when a host window is available
    /// and not already presenting a sheet, or returns a standalone `NSWindowController` when
    /// invoked from the menu bar without a host window.
    @discardableResult
    static func present(
        from host: NSWindow?,
        monitor: VaultHealthMonitor = .shared,
        store: SecretStore = .shared,
        loc: LocalizationManager = .shared
    ) -> NSWindowController? {
        if let host, host.attachedSheet == nil {
            let panel = NSPanel(
                contentRect: NSRect(x: 0, y: 0, width: 580, height: 520),
                styleMask: [.titled, .resizable],
                backing: .buffered,
                defer: false
            )
            panel.minSize = NSSize(width: 540, height: 460)
            let controller = VaultRecoveryViewController(
                monitor: monitor,
                store: store,
                loc: loc
            ) { [weak host, weak panel] in
                guard let panel else { return }
                host?.endSheet(panel)
                panel.close()
            }
            panel.contentViewController = controller
            host.beginSheet(panel)
            return nil
        }

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 580, height: 520),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = loc.s("vault.recovery.title")
        window.minSize = NSSize(width: 540, height: 460)
        let controller = VaultRecoveryViewController(
            monitor: monitor,
            store: store,
            loc: loc
        ) { [weak window] in
            window?.close()
        }
        window.contentViewController = controller
        let windowController = NSWindowController(window: window)
        NSApp.activate(ignoringOtherApps: true)
        WindowOrdering.makeKeyAndOrderFront(window, context: "VaultRecovery")
        return windowController
    }
}
