import AppKit
import ExpanderEngine

/// Canonical Advanced-pane projection for deferred Keychain cleanup debt. Reloading the pane must
/// render both branches: otherwise a successful automatic retry leaves an earlier red failure (or
/// unrelated maintenance result) on screen even though the store has returned to a healthy state.
struct SecretCleanupMaintenancePresentation: Equatable {
    let text: String
    let isWarning: Bool

    static func resolve(
        pendingCount: Int,
        localization: LocalizationManager = .shared
    ) -> SecretCleanupMaintenancePresentation {
        let pending = max(0, pendingCount)
        guard pending > 0 else {
            return SecretCleanupMaintenancePresentation(
                text: localization.s("prefs.advanced.secretCleanup.none"),
                isWarning: false
            )
        }
        return SecretCleanupMaintenancePresentation(
            text: localization.s("prefs.advanced.secretCleanup.failed", pending),
            isWarning: true
        )
    }
}

/// Keeps the pasteboard's Boolean result attached to the visible status and semantic tint.
struct AdvancedDiagnosticsCopyPresentation: Equatable {
    enum TintRole: Equatable { case success, failure }

    let statusKey: String
    let tintRole: TintRole

    static func resolve(didWrite: Bool) -> Self {
        didWrite
            ? Self(statusKey: "prefs.advanced.copied", tintRole: .success)
            : Self(statusKey: "prefs.advanced.copyFailed", tintRole: .failure)
    }
}

/// Maps a checked orphan-image cleanup result to its localized status message and semantic tint.
struct OrphanImageCleanupPresentation: Equatable {
    enum TintRole: Equatable { case success, warning }

    let statusKey: String
    /// Files removed (or that would be removed), when the status reports them.
    let count: Int?
    /// Files kept because a retained backup still references them, when the status reports them.
    let protectedCount: Int?
    let tintRole: TintRole
    let refreshesLibraryHealth: Bool

    init(
        statusKey: String,
        count: Int? = nil,
        protectedCount: Int? = nil,
        tintRole: TintRole,
        refreshesLibraryHealth: Bool
    ) {
        self.statusKey = statusKey
        self.count = count
        self.protectedCount = protectedCount
        self.tintRole = tintRole
        self.refreshesLibraryHealth = refreshesLibraryHealth
    }

    static func resolve(_ result: SnippetStore.OrphanImageCleanupResult) -> Self {
        switch result {
        case .completed(let report):
            let removed = report.removed.count
            let protected = report.protectedByBackups.count
            switch (removed, protected) {
            case (0, 0):
                return Self(statusKey: "prefs.advanced.orphans.none", tintRole: .success, refreshesLibraryHealth: false)
            case (0, _):
                return Self(
                    statusKey: "prefs.advanced.orphans.protectedOnly",
                    protectedCount: protected,
                    tintRole: .success,
                    refreshesLibraryHealth: false
                )
            case (_, 0):
                return Self(
                    statusKey: "prefs.advanced.orphans.result",
                    count: removed,
                    tintRole: .success,
                    refreshesLibraryHealth: false
                )
            default:
                return Self(
                    statusKey: "prefs.advanced.orphans.resultWithProtected",
                    count: removed,
                    protectedCount: protected,
                    tintRole: .success,
                    refreshesLibraryHealth: false
                )
            }
        case .deferredRemoteChange:
            return Self(statusKey: "manager.action.stale.message", tintRole: .warning, refreshesLibraryHealth: false)
        case .refusedUnhealthy:
            return Self(statusKey: "prefs.advanced.orphans.blocked", tintRole: .warning, refreshesLibraryHealth: true)
        case .refusedUnreadableBackup:
            return Self(
                statusKey: "prefs.advanced.orphans.skippedUnreadable",
                tintRole: .warning,
                refreshesLibraryHealth: false
            )
        case .refusedUnsupportedBackup:
            return Self(
                statusKey: "prefs.advanced.orphans.skippedUnsupported",
                tintRole: .warning,
                refreshesLibraryHealth: false
            )
        }
    }

    func formattedText(localization: LocalizationManager = .shared) -> String {
        switch (count, protectedCount) {
        case (let count?, let protected?): return localization.s(statusKey, count, protected)
        case (let count?, nil): return localization.s(statusKey, count)
        case (nil, let protected?): return localization.s(statusKey, protected)
        case (nil, nil): return localization.s(statusKey)
        }
    }
}

// MARK: - Advanced (§2.10 / §3.9 / §3.2 / §3.7 readouts)

/// Engine diagnostics and library / Keychain maintenance.
final class AdvancedPreferencesViewController: PreferencesPaneViewController {

    /// Runs after a library reset, whose result the Snippets tab must reflect.
    var onLibraryReset: (() -> Void)?

    private let operationCenter: AsyncOperationCenter
    private var operationObserverToken: UUID?
    let repairProgressRow: AsyncProgressRowView
    private let secretStore: SecretStore

    private let tapThreadSwitch = NSSwitch()
    private let vaultSyncSwitch = NSSwitch()
    private let vaultSyncStatus = DevTypeTheme.makeLabel(
        "",
        style: .caption2,
        color: DevTypeTheme.textSecondary,
        wrapping: true
    )
    private let advancedReadout = DevTypeTheme.makeLabel(
        "",
        style: .micro, family: .monospaced,
        color: DevTypeTheme.textSecondary,
        wrapping: true
    )
    private(set) var maintenanceStatus = DevTypeTheme.makeLabel(
        "",
        style: .caption2,
        color: DevTypeTheme.statusGreen,
        wrapping: true
    )
    private var secretCleanupButton: NSButton?
    private(set) var repairSecretStorageButton: NSButton?
    private var vaultHealthObserver: UUID?
    private var resetVaultButton: NSButton?
    /// True while `maintenanceStatus` reports an action the user started, not the standing health.
    private var showsActionStatus = false
    private var maintenanceButtonsBar: AdaptiveButtonBar?

    var maintenanceButtonsBarForTesting: AdaptiveButtonBar? { maintenanceButtonsBar }
    var vaultSyncStatusTextForTesting: String { vaultSyncStatus.stringValue }
    var isVaultSyncToggleOnForTesting: Bool { vaultSyncSwitch.state == .on }
    var isVaultSyncToggleEnabledForTesting: Bool { vaultSyncSwitch.isEnabled }

    init(operationCenter: AsyncOperationCenter = .shared, secretStore: SecretStore = .shared) {
        self.operationCenter = operationCenter
        self.secretStore = secretStore
        self.repairProgressRow = AsyncProgressRowView(
            operationCenter: operationCenter,
            kind: .secretStorageRepair,
            symbol: "wrench.and.screwdriver"
        )
        super.init()
        operationObserverToken = operationCenter.addObserver(deliverInitial: false) { [weak self] _ in
            self?.refreshRepairButtonState()
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        if let operationObserverToken {
            operationCenter.removeObserver(operationObserverToken)
        }
        if let vaultHealthObserver {
            VaultHealthMonitor.shared.removeObserver(vaultHealthObserver)
        }
    }

    override func build(into stack: NSStackView) {
        let engineCard = makeCard(title: loc.s("prefs.advanced.engine"), symbol: "bolt.fill")
        let threadRow = makeToggleRow(
            title: loc.s("prefs.advanced.tapThread"),
            toggle: tapThreadSwitch,
            action: #selector(tapThreadChanged)
        )
        let threadHint = DevTypeTheme.makeLabel(
            loc.s("prefs.advanced.tapThread.hint"),
            style: .micro,
            color: DevTypeTheme.textTertiary,
            wrapping: true
        )
        threadHint.translatesAutoresizingMaskIntoConstraints = false
        advancedReadout.translatesAutoresizingMaskIntoConstraints = false
        let copyButton = CapsuleButton(
            title: loc.s("prefs.advanced.copyDiagnostics"),
            symbol: "doc.on.doc",
            style: .secondary,
            target: self,
            action: #selector(copyAdvancedDiagnostics)
        )
        stackInCard(engineCard, views: [threadRow, threadHint, advancedReadout, copyButton])

        let vaultSyncCard = makeCard(title: loc.s("prefs.advanced.vaultSync.card"), symbol: "icloud.and.arrow.up")
        vaultSyncSwitch.identifier = .init("prefs.advanced.vaultSync.toggle")
        let vaultSyncRow = makeToggleRow(
            title: loc.s("prefs.advanced.vaultSync.toggle"),
            toggle: vaultSyncSwitch,
            action: #selector(vaultSyncToggled)
        )
        let vaultSyncHint = DevTypeTheme.makeLabel(
            loc.s("prefs.advanced.vaultSync.hint"),
            style: .micro,
            color: DevTypeTheme.textTertiary,
            wrapping: true
        )
        vaultSyncHint.translatesAutoresizingMaskIntoConstraints = false
        vaultSyncStatus.translatesAutoresizingMaskIntoConstraints = false
        let resetVaultBtn = CapsuleButton(
            title: loc.s("prefs.advanced.vaultSync.reset"),
            symbol: "exclamationmark.triangle",
            style: .destructive,
            target: self,
            action: #selector(resetVault)
        )
        resetVaultBtn.identifier = .init("prefs.advanced.vaultSync.reset")
        resetVaultButton = resetVaultBtn
        stackInCard(vaultSyncCard, views: [vaultSyncRow, vaultSyncHint, vaultSyncStatus, resetVaultBtn])

        let maintenanceCard = makeCard(title: loc.s("prefs.advanced.maintenance"), symbol: "arrow.counterclockwise")
        maintenanceStatus.translatesAutoresizingMaskIntoConstraints = false
        let retrySecretCleanupButton = CapsuleButton(
            title: loc.s("prefs.advanced.secretCleanup.retry"),
            symbol: "key",
            style: .secondary,
            target: self,
            action: #selector(retrySecretCleanup)
        )
        secretCleanupButton = retrySecretCleanupButton
        // The one place a user can ask for the interactive keychain pass. `migrateLegacy` already
        // repairs every account needing authorization, but its only other caller gates on snippet
        // IDs, so an unreadable master key had no reachable repair at all.
        let repairButton = CapsuleButton(
            title: loc.s("prefs.advanced.secretRepair"),
            symbol: "wrench.and.screwdriver",
            style: .secondary,
            target: self,
            action: #selector(repairSecretStorage)
        )
        repairSecretStorageButton = repairButton
        let vaultRecoveryButton = CapsuleButton(
            title: loc.s("prefs.advanced.vaultRecovery"),
            symbol: "lock.shield",
            style: .secondary,
            target: self,
            action: #selector(openVaultRecovery)
        )
        let maintenanceButtons = AdaptiveButtonBar(
            buttons: [
                CapsuleButton(
                    title: loc.s("prefs.advanced.orphans"),
                    symbol: "trash",
                    style: .secondary,
                    target: self,
                    action: #selector(collectOrphans)
                ),
                retrySecretCleanupButton,
                repairButton,
                vaultRecoveryButton,
                CapsuleButton(
                    title: loc.s("prefs.advanced.reset"),
                    symbol: "arrow.counterclockwise",
                    style: .destructive,
                    target: self,
                    action: #selector(resetLibrary)
                )
            ],
            horizontalSpacing: 8,
            rowSpacing: 8
        )
        maintenanceButtonsBar = maintenanceButtons
        refreshRepairButtonState()
        stackInCard(maintenanceCard, views: [maintenanceButtons, repairProgressRow, maintenanceStatus])

        stack.addArrangedSubview(engineCard)
        stack.addArrangedSubview(vaultSyncCard)
        stack.addArrangedSubview(maintenanceCard)
        pinWidth(of: [engineCard, vaultSyncCard, maintenanceCard], to: stack)

        vaultHealthObserver = VaultHealthMonitor.shared.addObserver { [weak self] _ in
            guard let self, self.isViewLoaded else { return }
            self.reload(keepingActionStatus: true)
        }
    }

    override func reload() {
        reload(keepingActionStatus: false)
    }

    /// A repair starts its own health probe, so the probe's answer arrives right behind the repair's
    /// result. With `keepingActionStatus`, a healthy answer leaves that result on screen; a problem
    /// still replaces it.
    private func reload(keepingActionStatus: Bool) {
        tapThreadSwitch.state = EventTapEngine.useDedicatedTapThread ? .on : .off
        var lines: [String] = []
        lines.append(EventTapEngine.shared.tapDisableCounters.summaryLine)
        let telemetry = PermissionCoordinator.shared.injectTelemetrySummaryLines()
        lines.append(contentsOf: telemetry)
        lines.append(EventTapEngine.shared.prefixDebounceDiagnostics())
        let overlong = EventTapEngine.shared.overlongTriggerDiagnostics()
        if overlong.isEmpty {
            lines.append(loc.s("prefs.advanced.overlong.none"))
        } else {
            lines.append(contentsOf: overlong)
        }
        advancedReadout.stringValue = lines.joined(separator: "\n")
        refreshVaultSyncState()
        let cleanup = SecretCleanupMaintenancePresentation.resolve(
            pendingCount: store.pendingSecretCleanupCount,
            localization: loc
        )
        if cleanup.isWarning {
            maintenanceStatus.stringValue = cleanup.text
            maintenanceStatus.textColor = DevTypeTheme.accentBright
        } else if let vaultCondition = VaultHealthMonitor.shared.condition {
            maintenanceStatus.stringValue = vaultCondition.bannerText(loc: loc)
            maintenanceStatus.textColor = DevTypeTheme.accentBright
        } else if keepingActionStatus, showsActionStatus {
            return
        } else {
            maintenanceStatus.stringValue = cleanup.text
            maintenanceStatus.textColor = DevTypeTheme.statusGreen
        }
        showsActionStatus = false
    }

    func refreshVaultSyncState() {
        let syncStatus = secretStore.vaultSyncStatus()
        vaultSyncSwitch.state = syncStatus.isSyncEnabled ? .on : .off
        switch syncStatus.readiness {
        case .enabled, .availableNotEnabled:
            vaultSyncSwitch.isEnabled = true
        case .unavailableUnprovisioned, .unavailableRuntime:
            vaultSyncSwitch.isEnabled = false
        }

        switch syncStatus.keyEpochStatus {
        case .keyFingerprintMismatch:
            vaultSyncStatus.stringValue = loc.s("prefs.advanced.vaultSync.status.mismatch")
            vaultSyncStatus.textColor = DevTypeTheme.statusOrange
        case .missingKeyWithSealedEntries:
            vaultSyncStatus.stringValue = loc.s("prefs.advanced.vaultSync.status.missingKey")
            vaultSyncStatus.textColor = DevTypeTheme.statusOrange
        case .keyUnreadable:
            vaultSyncStatus.stringValue = loc.s("secrets.vault.banner.unreadableKey")
            vaultSyncStatus.textColor = DevTypeTheme.statusOrange
        case .empty, .matched, .legacyUntagged, .unreadableArchive:
            switch syncStatus.readiness {
            case .enabled:
                vaultSyncStatus.stringValue = loc.s("prefs.advanced.vaultSync.status.synced")
                vaultSyncStatus.textColor = DevTypeTheme.statusGreen
            case .availableNotEnabled:
                vaultSyncStatus.stringValue = loc.s("prefs.advanced.vaultSync.status.local")
                vaultSyncStatus.textColor = DevTypeTheme.textSecondary
            case .unavailableUnprovisioned, .unavailableRuntime:
                vaultSyncStatus.stringValue = loc.s("prefs.advanced.vaultSync.status.unprovisioned")
                vaultSyncStatus.textColor = DevTypeTheme.textSecondary
            }
        }
    }

    private func setMaintenanceStatus(
        _ message: String,
        color: NSColor,
        announcePriority: NSAccessibilityPriorityLevel? = nil
    ) {
        maintenanceStatus.stringValue = message
        maintenanceStatus.textColor = color
        showsActionStatus = true
        if let announcePriority {
            statusAnnouncer.announce(message, priority: announcePriority, deduplicate: false)
        }
    }

    @objc func vaultSyncToggled() {
        if vaultSyncSwitch.state == .on {
            switch secretStore.enableVaultSync() {
            case .migratedToICloud, .alreadySynced:
                refreshVaultSyncState()
                statusAnnouncer.announce(vaultSyncStatus.stringValue, priority: .medium, deduplicate: false)
            case .unavailable:
                vaultSyncSwitch.state = .off
                refreshVaultSyncState()
                statusAnnouncer.announce(vaultSyncStatus.stringValue, priority: .high, deduplicate: false)
            case .failed(let osStatus):
                vaultSyncSwitch.state = .off
                let message = loc.s("prefs.advanced.vaultSync.enableFailed", "\(osStatus)")
                vaultSyncStatus.stringValue = message
                vaultSyncStatus.textColor = DevTypeTheme.statusOrange
                statusAnnouncer.announce(message, priority: .high, deduplicate: false)
            }
        } else if secretStore.disableVaultSync() {
            refreshVaultSyncState()
            statusAnnouncer.announce(vaultSyncStatus.stringValue, priority: .medium, deduplicate: false)
        } else {
            let message = loc.s("prefs.advanced.vaultSync.disableFailed")
            vaultSyncStatus.stringValue = message
            vaultSyncStatus.textColor = DevTypeTheme.statusOrange
            statusAnnouncer.announce(message, priority: .high, deduplicate: false)
        }
    }

    /// Same confirmation and store call as the Secrets window (`SecretVaultFlow.beginReset`).
    @objc private func resetVault() {
        SecretVaultFlow.beginReset(
            from: view.window,
            secretStore: secretStore,
            loc: loc
        ) { [weak self] in
            // What is saved from now on has not been backed up.
            SecretBackupPreferences().clear()
            VaultHealthMonitor.shared.refresh()
            self?.refreshVaultSyncState()
        }
    }

    override var refreshesOnSelect: Bool { true }

    @objc private func tapThreadChanged() {
        let enabled = tapThreadSwitch.state == .on
        EventTapEngine.useDedicatedTapThread = enabled
        UserDefaults.standard.set(enabled, forKey: EventTapEngine.useDedicatedTapThreadDefaultsKey)
        reload()
    }

    @objc private func copyAdvancedDiagnostics() {
        let didWrite = DiagnosticReport.copyToPasteboard(advancedReadout.stringValue)
        let presentation = AdvancedDiagnosticsCopyPresentation.resolve(didWrite: didWrite)
        setMaintenanceStatus(
            loc.s(presentation.statusKey),
            color: presentation.tintRole == .success
                ? DevTypeTheme.statusGreen
                : DevTypeTheme.accentBright,
            announcePriority: presentation.tintRole == .success ? .medium : .high
        )
    }

    @objc private func collectOrphans() {
        // The dry-run preview and the confirmed delete both run on the backup prune queue so a
        // large Images folder or backup scan never blocks the main thread.
        store.collectOrphanedImagesAsync(dryRun: true) { [weak self] preview in
            guard let self else { return }
            switch preview {
            case .completed(let candidates) where !candidates.removed.isEmpty:
                DevTypeAlert.confirm(
                    title: self.loc.s("prefs.advanced.orphans.confirm.title"),
                    message: self.loc.s("prefs.advanced.orphans.confirm.message", candidates.removed.count),
                    confirmTitle: self.loc.s("prefs.advanced.orphans.confirm.action"),
                    destructive: true,
                    window: self.view.window
                ) { [weak self] in
                    guard let self else { return }
                    self.store.collectOrphanedImagesAsync(dryRun: false) { [weak self] result in
                        self?.applyOrphanCleanupResult(result)
                    }
                }
            case .completed, .deferredRemoteChange, .refusedUnhealthy, .refusedUnreadableBackup,
                 .refusedUnsupportedBackup:
                self.applyOrphanCleanupResult(preview)
            }
        }
    }

    func applyOrphanCleanupResult(_ result: SnippetStore.OrphanImageCleanupResult) {
        let presentation = OrphanImageCleanupPresentation.resolve(result)
        if presentation.refreshesLibraryHealth {
            LibraryHealthMonitor.shared.refresh()
        }
        setMaintenanceStatus(
            presentation.formattedText(localization: loc),
            color: presentation.tintRole == .success
                ? DevTypeTheme.statusGreen
                : DevTypeTheme.accentBright,
            announcePriority: presentation.tintRole == .success ? .medium : .high
        )
    }

    private func refreshRepairButtonState() {
        repairSecretStorageButton?.isEnabled = !operationCenter.isRunning(.secretStorageRepair)
    }

    /// Offers the one-time system password dialogs, then runs the only interactive keychain pass
    /// in the app. Explained first and never automatic: a keychain prompt the user did not ask for
    /// is exactly what `SecretMenuFlow` refuses to produce.
    @objc private func repairSecretStorage() {
        guard !operationCenter.isRunning(.secretStorageRepair) else { return }
        let pending = secretStore.accountsNeedingAuthorizationCount()
        guard pending > 0 else {
            // Nothing to authorize is not the same as healthy: a lost or damaged key has no repair.
            let problem = secretStore.vaultHealth().bannerText(loc: loc)
            setMaintenanceStatus(
                problem ?? loc.s("prefs.advanced.secretRepair.none"),
                color: problem == nil ? DevTypeTheme.statusGreen : DevTypeTheme.accentBright,
                announcePriority: problem == nil ? .medium : .high
            )
            return
        }
        DevTypeAlert.present(
            title: loc.s("prefs.advanced.secretRepair.title"),
            message: loc.s("prefs.advanced.secretRepair.message", "\(pending)"),
            buttons: [loc.s("secret.migrate.continue"), loc.s("common.cancel")]
        ) { [weak self] index in
            guard let self, index == 0 else { return }
            let store = self.secretStore
            self.performSecretStorageRepair(runner: {
                store.migrateLegacy(allowInteraction: true)
            })
        }
    }

    func performSecretStorageRepair(
        runner: @escaping () -> SecretMigrationSummary,
        onFinished: (@MainActor (SecretMigrationSummary) -> Void)? = nil
    ) {
        guard let opID = operationCenter.begin(
            kind: .secretStorageRepair,
            title: loc.s("prefs.advanced.secretRepair"),
            detail: loc.s("prefs.advanced.secretRepair.running"),
            progress: .indeterminate,
            showsInFloatingHUD: false,
            blocksPreferencesLocalization: true,
            singleFlight: true
        ) else {
            return
        }
        refreshRepairButtonState()
        setMaintenanceStatus(
            loc.s("prefs.advanced.secretRepair.running"),
            color: DevTypeTheme.textSecondary
        )
        let center = operationCenter
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let summary = runner()
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    // The repair may have changed what the vault probe reports.
                    VaultHealthMonitor.shared.refresh()
                    center.finish(id: opID)
                    guard let self else {
                        onFinished?(summary)
                        return
                    }
                    self.refreshRepairButtonState()
                    let outstanding = summary.needsUser + summary.failed
                    if outstanding > 0 {
                        self.setMaintenanceStatus(
                            self.loc.s(
                                "prefs.advanced.secretRepair.partial",
                                "\(outstanding)"
                            ),
                            color: DevTypeTheme.accentBright,
                            announcePriority: .high
                        )
                    } else {
                        self.setMaintenanceStatus(
                            self.loc.s(
                                "prefs.advanced.secretRepair.result",
                                "\(summary.migrated)"
                            ),
                            color: DevTypeTheme.statusGreen,
                            announcePriority: .medium
                        )
                    }
                    onFinished?(summary)
                }
            }
        }
    }

    @objc private func openVaultRecovery() {
        VaultRecoverySheet.present(from: view.window, monitor: .shared, store: .shared, loc: loc)
    }

    @objc private func retrySecretCleanup() {
        secretCleanupButton?.isEnabled = false
        setMaintenanceStatus(
            loc.s("prefs.advanced.secretCleanup.running"),
            color: DevTypeTheme.textSecondary
        )
        let store = self.store
        store.requestOrphanSecretCleanupRetry { [weak self] summary in
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.secretCleanupButton?.isEnabled = true
                if summary.pending > 0 {
                    self.setMaintenanceStatus(
                        self.loc.s(
                            "prefs.advanced.secretCleanup.failed",
                            summary.pending
                        ),
                        color: DevTypeTheme.accentBright,
                        announcePriority: .high
                    )
                } else if summary.removed > 0 {
                    self.setMaintenanceStatus(
                        self.loc.s(
                            "prefs.advanced.secretCleanup.result",
                            summary.removed
                        ),
                        color: DevTypeTheme.statusGreen,
                        announcePriority: .medium
                    )
                } else {
                    self.setMaintenanceStatus(
                        self.loc.s(
                            "prefs.advanced.secretCleanup.none"
                        ),
                        color: DevTypeTheme.statusGreen,
                        announcePriority: .medium
                    )
                }
            }
        }
    }

    @objc private func resetLibrary() {
        DevTypeAlert.confirm(
            title: loc.s("alert.reset.title"),
            message: loc.s("alert.reset.message"),
            confirmTitle: loc.s("alert.reset.confirm"),
            destructive: true,
            window: view.window
        ) { [weak self] in
            guard let self else { return }
            let result = self.store.resetToDefaults()
            let completion = SnippetManagerMutationCommitter.finish(
                result,
                deleteImage: { path in
                    let cleanup = self.store.deleteImageIfUnreferenced(path) { candidate in
                        if case .success = SnippetEditResourceAccess.live.deleteImage(candidate) {
                            return true
                        }
                        return false
                    }
                    return cleanup == .removed || cleanup == .retainedReferenced
                }
            )
            switch completion {
            case .committed(_, let cleanupFailures):
                if cleanupFailures == 0 {
                    self.setMaintenanceStatus(
                        self.loc.s("prefs.advanced.reset.done"),
                        color: DevTypeTheme.statusGreen,
                        announcePriority: .medium
                    )
                } else {
                    self.setMaintenanceStatus(
                        self.loc.s(
                            "manager.resources.cleanupFailed.message",
                            cleanupFailures
                        ),
                        color: DevTypeTheme.accentBright,
                        announcePriority: .high
                    )
                }
            case .refused:
                LibraryHealthMonitor.shared.refresh()
                self.setMaintenanceStatus(
                    self.loc.s("library.save.banner"),
                    color: DevTypeTheme.accentBright,
                    announcePriority: .high
                )
            case .unchanged:
                self.setMaintenanceStatus(
                    self.loc.s("prefs.advanced.reset.done"),
                    color: DevTypeTheme.statusGreen,
                    announcePriority: .medium
                )
            case .stale:
                self.setMaintenanceStatus(
                    self.loc.s("manager.action.stale.message"),
                    color: DevTypeTheme.accentBright,
                    announcePriority: .high
                )
            }
            self.onLibraryReset?()
        }
    }
}
