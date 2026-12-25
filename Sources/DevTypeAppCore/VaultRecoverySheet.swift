import AppKit
import ExpanderEngine

final class VaultRecoveryKeyablePanel: FormKeyablePanel {
    override var canBecomeMain: Bool { false }
}

/// Auto-Layout-friendly horizontal action container that wraps controls onto additional rows
/// whenever their combined width exceeds the available width (such as 540pt at 1.5x text scale).
final class WrappingActionRowView: NSView, ThemeReactive {
    private(set) var arrangedSubviews: [NSView]
    private let horizontalSpacing: CGFloat
    private let verticalSpacing: CGFloat
    private let fallbackWidth: CGFloat
    private var lastLayoutWidth: CGFloat = 0
    private(set) var rowCountForTesting = 1

    override var isFlipped: Bool { true }

    init(
        arrangedSubviews: [NSView],
        horizontalSpacing: CGFloat = 8,
        verticalSpacing: CGFloat = 8,
        fallbackWidth: CGFloat = 468
    ) {
        self.arrangedSubviews = arrangedSubviews
        self.horizontalSpacing = horizontalSpacing
        self.verticalSpacing = verticalSpacing
        self.fallbackWidth = fallbackWidth
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        for subview in arrangedSubviews {
            subview.translatesAutoresizingMaskIntoConstraints = true
            addSubview(subview)
        }
        ThemeEngine.shared.register(self)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func applyTheme(_ snapshot: ThemeSnapshot) {
        invalidateWrappedLayout()
    }

    func invalidateWrappedLayout() {
        invalidateIntrinsicContentSize()
        needsLayout = true
    }

    private func computeLayout(for availableWidth: CGFloat) -> (frames: [ObjectIdentifier: NSRect], totalHeight: CGFloat, rows: Int) {
        let maxWidth = max(1, availableWidth)
        let visible = arrangedSubviews.filter { !$0.isHidden }
        guard !visible.isEmpty else {
            return ([:], 0, 0)
        }

        var rows: [[(view: NSView, size: NSSize)]] = []
        var currentRow: [(view: NSView, size: NSSize)] = []
        var currentX: CGFloat = 0

        for subview in visible {
            let rawSize = subview.fittingSize
            let intrinsic = subview.intrinsicContentSize
            let measuredWidth = rawSize.width > 0 ? rawSize.width : max(0, intrinsic.width)
            let measuredHeight = rawSize.height > 0 ? rawSize.height : max(0, intrinsic.height)
            let size = NSSize(width: min(ceil(measuredWidth), maxWidth), height: ceil(measuredHeight))

            if !currentRow.isEmpty && currentX + horizontalSpacing + size.width > maxWidth {
                rows.append(currentRow)
                currentRow = [(subview, size)]
                currentX = size.width
            } else {
                if !currentRow.isEmpty {
                    currentX += horizontalSpacing
                }
                currentRow.append((subview, size))
                currentX += size.width
            }
        }
        if !currentRow.isEmpty {
            rows.append(currentRow)
        }

        var frames: [ObjectIdentifier: NSRect] = [:]
        var y: CGFloat = 0
        for (rowIndex, row) in rows.enumerated() {
            let rowHeight = row.map(\.size.height).max() ?? 0
            var x: CGFloat = 0
            for item in row {
                let itemY = y + floor((rowHeight - item.size.height) / 2)
                frames[ObjectIdentifier(item.view)] = NSRect(
                    x: x,
                    y: itemY,
                    width: item.size.width,
                    height: item.size.height
                )
                x += item.size.width + horizontalSpacing
            }
            y += rowHeight
            if rowIndex < rows.count - 1 {
                y += verticalSpacing
            }
        }
        return (frames, ceil(y), rows.count)
    }

    override var intrinsicContentSize: NSSize {
        let width = lastLayoutWidth > 0 ? lastLayoutWidth : fallbackWidth
        let measured = computeLayout(for: width)
        return NSSize(width: NSView.noIntrinsicMetric, height: measured.totalHeight)
    }

    override func layout() {
        super.layout()
        let width = bounds.width > 0 ? bounds.width : fallbackWidth
        let measured = computeLayout(for: width)
        rowCountForTesting = max(1, measured.rows)
        for subview in arrangedSubviews where !subview.isHidden {
            if let frame = measured.frames[ObjectIdentifier(subview)] {
                subview.frame = frame
            }
        }
        if bounds.width > 0 && abs(bounds.width - lastLayoutWidth) > 0.5 {
            lastLayoutWidth = bounds.width
            invalidateIntrinsicContentSize()
        }
    }
}

/// Keyboard-aware table for quarantined archive copies: unmodified Return reveals the selected
/// archive in Finder, and unmodified Delete / Forward Delete opens the confirmation-gated removal.
private final class QuarantinedArchiveTableView: NSTableView {
    var onReturn: () -> Void = {}
    var onDelete: () -> Void = {}

    override func keyDown(with event: NSEvent) {
        guard KeyboardNavigation.hasNoChordModifiers(event) else {
            super.keyDown(with: event)
            return
        }
        if KeyboardNavigation.isConfirmKey(event) {
            onReturn()
            return
        }
        if KeyboardNavigation.isDeleteKey(event) {
            onDelete()
            return
        }
        super.keyDown(with: event)
    }
}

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
        dtApplyRowAccessibility(RowAccessibilityDescriptor(
            role: .row,
            label: "\(archive.fileName), \(metadata)"
        ))
    }
}

// MARK: - Guided Vault Recovery View Controller

/// Guided recovery surface for secret vault issues: lists active vault conditions, runs the
/// interactive Keychain repair pass with progress feedback, displays value-free metadata for
/// quarantined `.unreadable` archive copies, and provides Reveal in Finder, Copy Sanitized
/// Diagnostics, and confirmation-gated removal of obsolete quarantine files.
///
/// Never displays secret values, snippet titles, or raw UUID accounts.
final class VaultRecoveryViewController: AccessiblePanelController, NSTableViewDataSource, NSTableViewDelegate {
    private let monitor: VaultHealthMonitor
    private let store: SecretStore
    private let loc: LocalizationManager
    private let vaultCoordinator: SecretVaultOperationCoordinator
    private let unlockKeychain: VaultRecoverySheet.KeychainUnlocker
    private let onDismiss: () -> Void
    /// Starts Restore or Reset. The presenter closes this sheet first, because both flows put
    /// panels of their own on the same window.
    private let onStartVaultOperation: ((VaultRecoverySheet.VaultOperation) -> Void)?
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
    private let archiveTable = QuarantinedArchiveTableView()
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

    private var unlockButton: CapsuleButton?
    private var repairButton: CapsuleButton?
    private var restoreButton: CapsuleButton?
    private var resetButton: CapsuleButton?
    private var refreshButton: CapsuleButton?
    private var copyDiagnosticsButton: CapsuleButton?
    private var revealButton: CapsuleButton?
    private var removeButton: CapsuleButton?
    private var doneButton: CapsuleButton?
    private var repairRowView: WrappingActionRowView?
    private var archiveActionsRowView: WrappingActionRowView?

    private var observerToken: UUID?
    private var archives: [QuarantinedVaultArchive] = []
    private var isRepairRunning = false
    private var isUnlockRunning = false

    var quarantinedArchivesForTesting: [QuarantinedVaultArchive] { archives }
    var isRepairInFlightForTesting: Bool { isRepairRunning }
    var activeIssuesTextForTesting: String { issuesLabel.stringValue }
    var feedbackTextForTesting: String { feedbackLabel.stringValue }
    var archiveTableForTesting: NSTableView { archiveTable }
    var repairActionRowForTesting: WrappingActionRowView? { repairRowView }
    var statusTextForTesting: String { statusBadge.text }
    var unlockButtonForTesting: NSButton? { unlockButton }
    var repairButtonForTesting: NSButton? { repairButton }
    var restoreButtonForTesting: NSButton? { restoreButton }
    var resetButtonForTesting: NSButton? { resetButton }
    var doneButtonForTesting: NSButton? { doneButton }
    var focusManagerForTesting: WindowFocusManager { focusManager }

    override var keyViewLoopSections: [[NSView]] {
        let issuesSection: [NSView] = [
            unlockButton,
            repairButton,
            restoreButton,
            resetButton,
            refreshButton,
            copyDiagnosticsButton
        ].compactMap { $0 }
        let archiveSection: [NSView] = [archiveTable] + [revealButton, removeButton].compactMap { $0 }
        let footerSection: [NSView] = [doneButton].compactMap { $0 }
        return [issuesSection, archiveSection, footerSection]
    }

    override var preferredInitialFocusView: NSView? {
        switch availableActions.primary {
        case .unlockKeychain: return unlockButton
        case .repair: return repairButton
        case .restore: return restoreButton
        case .review: return archiveTable
        // Reset is never the first thing Return lands on.
        case .reset, nil: return refreshButton
        }
    }

    private var availableActions: (primary: VaultRecoveryActions.Action?, secondary: [VaultRecoveryActions.Action]) {
        VaultRecoveryActions.actions(
            for: monitor.condition,
            keychainLocked: monitor.snapshot.keychainLocked
        )
    }

    init(
        monitor: VaultHealthMonitor = .shared,
        store: SecretStore = .shared,
        loc: LocalizationManager = .shared,
        vaultCoordinator: SecretVaultOperationCoordinator = .shared,
        announcementCoordinator: VoiceOverAnnouncementCoordinator = VoiceOverAnnouncementCoordinator(),
        revealInFinder: @escaping (URL) -> Void = { url in
            NSWorkspace.shared.activateFileViewerSelecting([url])
        },
        copyToPasteboard: @escaping (String) -> Bool = { DiagnosticReport.copyToPasteboard($0) },
        unlockKeychain: @escaping VaultRecoverySheet.KeychainUnlocker = VaultRecoverySheet.unlockThroughAppDelegate,
        onStartVaultOperation: ((VaultRecoverySheet.VaultOperation) -> Void)? = nil,
        onDismiss: @escaping () -> Void = {}
    ) {
        self.monitor = monitor
        self.store = store
        self.loc = loc
        self.revealInFinder = revealInFinder
        self.copyToPasteboard = copyToPasteboard
        self.vaultCoordinator = vaultCoordinator
        self.unlockKeychain = unlockKeychain
        self.onStartVaultOperation = onStartVaultOperation
        self.onDismiss = onDismiss
        super.init(announcementCoordinator: announcementCoordinator)
    }

    deinit {
        focusManager.detach()
        announcementCoordinator.reset()
        if let observerToken {
            monitor.removeObserver(observerToken)
        }
    }

    override func loadView() {
        let root = ThemedSurfaceView(
            frame: NSRect(x: 0, y: 0, width: 580, height: 520),
            background: { DevTypeTheme.windowBackground }
        )
        root.onDidMoveToWindow = { [weak self] window in
            guard let self else { return }
            if let window {
                self.rebuildKeyViewLoop(in: window)
            } else {
                self.focusManager.detach()
            }
        }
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
        // A wrapping label still resists compression at its one-line width; at 1.5x text that
        // width alone pushed the whole sheet past 540pt, so the action rows below could not wrap.
        subtitleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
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
        repairSpinner.setAccessibilityLabel(loc.s("prefs.advanced.secretRepair.running"))

        let unlockBtn = CapsuleButton(
            title: loc.s("vault.recovery.unlockKeychain"),
            symbol: "lock.open",
            style: .primary,
            target: self,
            action: #selector(unlockKeychainTapped)
        )
        unlockBtn.identifier = .init("vault.recovery.unlockKeychain")
        unlockButton = unlockBtn

        let restoreBtn = CapsuleButton(
            title: loc.s("secrets.vault.restore"),
            symbol: "square.and.arrow.down",
            style: .primary,
            target: self,
            action: #selector(restoreVaultTapped)
        )
        restoreBtn.identifier = .init("vault.recovery.restore")
        restoreButton = restoreBtn

        let resetBtn = CapsuleButton(
            title: loc.s("secrets.vault.reset"),
            symbol: "arrow.counterclockwise",
            style: .destructive,
            target: self,
            action: #selector(resetVaultTapped)
        )
        resetBtn.identifier = .init("vault.recovery.reset")
        resetButton = resetBtn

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

        let repairRow = WrappingActionRowView(
            arrangedSubviews: [
                unlockBtn,
                repairBtn,
                restoreBtn,
                resetBtn,
                refreshBtn,
                copyDiagBtn,
                repairSpinner
            ],
            horizontalSpacing: 8,
            verticalSpacing: 8
        )
        repairRow.identifier = .init("vault.recovery.repairRow")
        repairRowView = repairRow

        issuesLabel.maximumNumberOfLines = 0
        issuesLabel.lineBreakMode = .byWordWrapping
        feedbackLabel.maximumNumberOfLines = 0
        feedbackLabel.lineBreakMode = .byWordWrapping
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
        archiveSubtitle.maximumNumberOfLines = 0
        archiveSubtitle.lineBreakMode = .byWordWrapping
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
        archiveTable.target = self
        archiveTable.doubleAction = #selector(revealSelectedArchiveTapped)
        archiveTable.onReturn = { [weak self] in self?.revealSelectedArchiveTapped() }
        archiveTable.onDelete = { [weak self] in self?.removeSelectedArchiveTapped() }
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

        let archiveActions = WrappingActionRowView(
            arrangedSubviews: [revealBtn, removeBtn],
            horizontalSpacing: 8,
            verticalSpacing: 8
        )
        archiveActionsRowView = archiveActions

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
            issuesLabel.widthAnchor.constraint(equalTo: issuesStack.widthAnchor),
            repairRow.widthAnchor.constraint(equalTo: issuesStack.widthAnchor),
            feedbackLabel.widthAnchor.constraint(equalTo: issuesStack.widthAnchor),

            archiveStack.leadingAnchor.constraint(equalTo: archiveCard.contentView.leadingAnchor, constant: 14),
            archiveStack.trailingAnchor.constraint(equalTo: archiveCard.contentView.trailingAnchor, constant: -14),
            archiveStack.topAnchor.constraint(equalTo: archiveCard.contentView.topAnchor, constant: 12),
            archiveStack.bottomAnchor.constraint(equalTo: archiveCard.contentView.bottomAnchor, constant: -12),
            archiveSubtitle.widthAnchor.constraint(equalTo: archiveStack.widthAnchor),
            archiveActions.widthAnchor.constraint(equalTo: archiveStack.widthAnchor),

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

        rebuildKeyViewLoop()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        observerToken = monitor.addObserver { [weak self] _ in
            self?.renderSnapshot()
        }
        monitor.refresh()
    }

    override func viewWillDisappear() {
        super.viewWillDisappear()
        focusManager.detach()
    }

    private func renderSnapshot() {
        let snapshot = monitor.snapshot
        let condition = monitor.condition

        if snapshot.keychainLocked {
            // The lock hides the vault key, so "Healthy" would only mean "could not look".
            statusBadge.update(text: loc.s("vault.status.locked"), tint: DevTypeTheme.statusOrange)
        } else if let condition {
            let tint = condition.isBlocking ? DevTypeTheme.accent : DevTypeTheme.statusOrange
            statusBadge.update(
                text: loc.s(condition.isBlocking ? "vault.status.needsAttention" : "vault.status.warning"),
                tint: tint
            )
        } else {
            statusBadge.update(text: loc.s("vault.status.healthy"), tint: DevTypeTheme.statusGreen)
        }

        var issueLines: [String] = []
        if snapshot.vaultKeyACLMismatch {
            issueLines.append("• " + loc.s("vault.issue.masterKeyACL"))
        }
        if snapshot.unreadableLiveArchive {
            issueLines.append("• " + loc.s("vault.issue.unreadableArchive"))
        }
        if case .keyUnusable = condition, let text = snapshot.keyEpoch.bannerText(loc: loc) {
            issueLines.append("• " + text + " " + loc.s("vault.issue.keyUnusable.hint"))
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
        let actions = availableActions
        let offered = [actions.primary].compactMap { $0 } + actions.secondary
        // Old secrets can still need authorization while the archive has a problem of its own.
        let canAuthorize = !monitor.snapshot.keychainLocked
            && monitor.snapshot.totalAccountsNeedingAuthorization > 0
        let idle = !isRepairRunning && !isUnlockRunning
        let buttons: [(button: CapsuleButton?, isOffered: Bool)] = [
            (unlockButton, offered.contains(.unlockKeychain)),
            (repairButton, offered.contains(.repair) || canAuthorize || isRepairRunning),
            (restoreButton, offered.contains(.restore)),
            (resetButton, offered.contains(.reset))
        ]
        for (button, isOffered) in buttons {
            guard let button else { continue }
            setViewVisibility(button, isHidden: !isOffered)
            setControlEnabled(button, isEnabled: idle)
        }
        repairRowView?.invalidateWrappedLayout()
        if let refreshButton {
            setControlEnabled(refreshButton, isEnabled: !isRepairRunning)
        }
        let hasSelection = selectedArchive != nil
        if let revealButton {
            setControlEnabled(revealButton, isEnabled: hasSelection)
        }
        if let removeButton {
            setControlEnabled(removeButton, isEnabled: hasSelection && !isRepairRunning)
        }
        rebuildKeyViewLoop()
    }

    private func showFeedback(_ message: String, isError: Bool = false) {
        feedbackLabel.stringValue = message
        feedbackLabel.textColor = isError ? DevTypeTheme.accentBright : DevTypeTheme.statusGreen
        feedbackLabel.isHidden = message.isEmpty
        if !message.isEmpty {
            announcementCoordinator.announceImmediate(
                message,
                priority: isError ? .high : .medium,
                deduplicate: false
            )
        }
    }

    // MARK: - Actions

    @objc func unlockKeychainTapped() {
        guard !isUnlockRunning, !isRepairRunning else { return }
        isUnlockRunning = true
        refreshActionButtons()
        unlockKeychain { [weak self] outcome in
            guard let self else { return }
            self.isUnlockRunning = false
            switch outcome {
            case .recovered:
                self.showFeedback(self.loc.s("vault.recovery.unlocked"))
            case .failed:
                self.showFeedback(self.loc.s("secret.keychainLocked.stillLocked"), isError: true)
            case .cancelled:
                break
            }
            self.refreshActionButtons()
            self.monitor.refresh()
        }
    }

    @objc func restoreVaultTapped() {
        startVaultOperation(.restore)
    }

    @objc func resetVaultTapped() {
        startVaultOperation(.reset)
    }

    private func startVaultOperation(_ operation: VaultRecoverySheet.VaultOperation) {
        guard !isRepairRunning, !isUnlockRunning else { return }
        // Checked before the sheet closes: a second vault operation would be refused, and the
        // user would be left with neither the sheet nor the flow.
        guard !vaultCoordinator.isBusy else {
            showFeedback(vaultCoordinator.state.accessibilityStatus.spinnerLabel(loc: loc), isError: true)
            return
        }
        if let onStartVaultOperation {
            onStartVaultOperation(operation)
        } else {
            VaultRecoverySheet.start(operation, from: view.window, coordinator: vaultCoordinator, monitor: monitor)
        }
    }

    @objc func repairKeychainTapped() {
        guard !isRepairRunning else { return }
        let pending = max(
            store.accountsNeedingAuthorizationCount(),
            monitor.snapshot.totalAccountsNeedingAuthorization
        )
        guard pending > 0 || monitor.snapshot.vaultKeyACLMismatch else {
            if let problem = monitor.snapshot.keyEpoch.bannerText(loc: loc) {
                showFeedback(problem, isError: true)
            } else {
                showFeedback(loc.s("prefs.advanced.secretRepair.none"), isError: false)
            }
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
        repairSpinner.dtBindIndeterminateProgress(isRunning: true)
        repairRowView?.invalidateWrappedLayout()
        let runningMessage = loc.s("prefs.advanced.secretRepair.running")
        feedbackLabel.stringValue = runningMessage
        feedbackLabel.textColor = DevTypeTheme.textSecondary
        feedbackLabel.isHidden = false
        announcementCoordinator.announceImmediate(runningMessage, priority: .medium, deduplicate: false)
        refreshActionButtons()

        let store = self.store
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let summary = store.migrateLegacy(allowInteraction: true)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.isRepairRunning = false
                self.repairSpinner.dtBindIndeterminateProgress(isRunning: false)
                self.repairRowView?.invalidateWrappedLayout()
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
        guard !isRepairRunning, let archive = selectedArchive else { return }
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

    @objc func doneTapped() {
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
    private static let presenter = ModalSheetPresenter(context: "VaultRecovery")
    private static let recoveryKeyboardPolicy = ModalSheetKeyboardPolicy(
        returnBehavior: .controlDefault,
        multilineReturnInsertsNewline: false,
        plainReturnRoutesToInlineActionFields: false,
        commandReturnSubmits: false,
        escapeCancelsInlineEditBeforeDismiss: false,
        escapeDismissesSheet: true,
        respectsIMEMarkedText: true
    )

    enum VaultOperation: Equatable {
        case restore
        case reset
    }

    typealias KeychainUnlocker = (
        _ completion: @escaping (SecretAccessCoordinator.RecoveryOutcome) -> Void
    ) -> Void

    /// The app has one keychain unlock prompt, in `AppDelegate`; this sheet only opens it.
    static let unlockThroughAppDelegate: KeychainUnlocker = { completion in
        guard let delegate = NSApp.delegate as? AppDelegate else {
            completion(.failed)
            return
        }
        delegate.offerKeychainUnlock(completion: completion)
    }

    static var isOpen: Bool { presenter.isOpen }

    /// Runs Restore or Reset from `window` and probes the vault again once it ends, however it
    /// ends, so the next look at Vault Recovery is not the old answer.
    static func start(
        _ operation: VaultOperation,
        from window: NSWindow?,
        coordinator: SecretVaultOperationCoordinator,
        monitor: VaultHealthMonitor
    ) {
        let started: Bool
        switch operation {
        case .restore: started = coordinator.beginRestore(from: window)
        case .reset: started = coordinator.beginReset(from: window)
        }
        guard started, coordinator.isBusy else {
            monitor.refresh()
            return
        }
        var token: UUID?
        token = coordinator.addStateObserver { state in
            guard state == .idle, let finished = token else { return }
            token = nil
            coordinator.removeStateObserver(finished)
            monitor.refresh()
        }
    }

    static func dismiss(afterDismiss: (() -> Void)? = nil) {
        presenter.dismiss(afterDismiss: afterDismiss)
    }

    /// Presents `VaultRecoveryViewController` as a sheet on `host` when a host window is available
    /// and not already presenting a sheet, or returns a standalone `NSWindowController` when
    /// invoked from the menu bar without a host window.
    @discardableResult
    static func present(
        from host: NSWindow?,
        monitor: VaultHealthMonitor = .shared,
        store: SecretStore = .shared,
        loc: LocalizationManager = .shared,
        vaultCoordinator: SecretVaultOperationCoordinator = .shared,
        unlockKeychain: @escaping KeychainUnlocker = unlockThroughAppDelegate
    ) -> NSWindowController? {
        if let host, host.attachedSheet == nil {
            if presenter.isOpen { return nil }
            let panel = VaultRecoveryKeyablePanel(
                contentRect: NSRect(x: 0, y: 0, width: 580, height: 520),
                styleMask: [.titled, .resizable],
                backing: .buffered,
                defer: false
            )
            panel.keyboardPolicy = recoveryKeyboardPolicy
            let panelTitle = loc.s("vault.recovery.title")
            panel.title = panelTitle
            panel.setAccessibilityTitle(panelTitle)
            panel.setAccessibilityLabel(panelTitle)
            panel.minSize = NSSize(width: 540, height: 460)
            let controller = VaultRecoveryViewController(
                monitor: monitor,
                store: store,
                loc: loc,
                vaultCoordinator: vaultCoordinator,
                unlockKeychain: unlockKeychain,
                onStartVaultOperation: { [weak host] operation in
                    presenter.dismiss {
                        start(operation, from: host, coordinator: vaultCoordinator, monitor: monitor)
                    }
                },
                onDismiss: { presenter.dismiss() }
            )
            panel.contentViewController = controller
            panel.cancelHandler = { [weak controller] in
                controller?.doneTapped()
            }
            presenter.present(
                window: panel,
                controller: controller,
                from: host,
                initialFocus: { [weak controller, weak panel] in
                    guard let controller, let panel else { return }
                    let active = controller.rebuildKeyViewLoop(in: panel)
                    if let first = panel.initialFirstResponder ?? active.first {
                        panel.makeFirstResponder(first)
                    }
                }
            )
            return nil
        }

        let panel = FormKeyablePanel(
            contentRect: NSRect(x: 0, y: 0, width: 580, height: 520),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        panel.takesMainWindowStatus = true
        panel.keyboardPolicy = recoveryKeyboardPolicy
        let panelTitle = loc.s("vault.recovery.title")
        panel.title = panelTitle
        panel.setAccessibilityTitle(panelTitle)
        panel.setAccessibilityLabel(panelTitle)
        panel.minSize = NSSize(width: 540, height: 460)
        let controller = VaultRecoveryViewController(
            monitor: monitor,
            store: store,
            loc: loc,
            vaultCoordinator: vaultCoordinator,
            unlockKeychain: unlockKeychain,
            onDismiss: { [weak panel] in panel?.close() }
        )
        panel.contentViewController = controller
        panel.cancelHandler = { [weak controller] in
            controller?.doneTapped()
        }
        _ = controller.rebuildKeyViewLoop(in: panel)
        let windowController = NSWindowController(window: panel)
        NSApp.activate(ignoringOtherApps: true)
        WindowOrdering.makeKeyAndOrderFront(panel, context: "VaultRecovery")
        return windowController
    }
}
