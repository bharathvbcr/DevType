import AppKit
import ExpanderEngine

// MARK: - Vault health condition

/// User-facing projection of the highest-priority secret vault issue.
///
/// Mirrors `LibraryCondition` in `LibraryHealth.swift`: value-free by construction so no secret
/// text, snippet title, or raw UUID account can ever enter logs, banners, or tooltips.
enum VaultCondition: Equatable {
    /// `com.devtype.masterkey` exists in Keychain but cannot be read silently (ACL mismatch).
    case vaultKeyACLMismatch(pendingAuthorizations: Int, quarantinedCount: Int)
    /// The live `secrets.enc` archive on disk could not be decoded or safely opened.
    case unreadableLiveArchive(quarantinedCount: Int)
    /// The master key is missing, malformed, or belongs to another archive. Sealed secrets stay
    /// closed and no Keychain authorization can help: the way back is a backup or a vault reset.
    case keyUnusable(SecretVaultHealth)
    /// One or more quarantined `secrets.enc.unreadable*` archive copies exist for forensics.
    case quarantinedArchives([QuarantinedVaultArchive])
    /// Legacy Keychain accounts are waiting for the one-time interactive migration pass.
    case pendingLegacyAccounts(count: Int)

    static func from(snapshot: VaultHealthSnapshot) -> VaultCondition? {
        if snapshot.vaultKeyACLMismatch {
            return .vaultKeyACLMismatch(
                pendingAuthorizations: max(1, snapshot.totalAccountsNeedingAuthorization),
                quarantinedCount: snapshot.quarantinedArchives.count
            )
        }
        if snapshot.unreadableLiveArchive {
            return .unreadableLiveArchive(quarantinedCount: snapshot.quarantinedArchives.count)
        }
        switch snapshot.keyEpoch {
        case .healthy:
            break
        case .vaultKeyMissing, .vaultKeyMismatch, .vaultKeyMalformed:
            return .keyUnusable(snapshot.keyEpoch)
        case .vaultKeyUnreadable:
            return .vaultKeyACLMismatch(
                pendingAuthorizations: max(1, snapshot.totalAccountsNeedingAuthorization),
                quarantinedCount: snapshot.quarantinedArchives.count
            )
        case .archiveUnreadable, .archiveUnavailable:
            return .unreadableLiveArchive(quarantinedCount: snapshot.quarantinedArchives.count)
        }
        if !snapshot.quarantinedArchives.isEmpty {
            return .quarantinedArchives(snapshot.quarantinedArchives)
        }
        if snapshot.pendingLegacyAccountCount > 0 {
            return .pendingLegacyAccounts(count: snapshot.pendingLegacyAccountCount)
        }
        return nil
    }

    var isBlocking: Bool {
        switch self {
        case .vaultKeyACLMismatch, .unreadableLiveArchive, .keyUnusable:
            return true
        case .quarantinedArchives, .pendingLegacyAccounts:
            return false
        }
    }

    /// Short name for the menu bar button, where `bannerText` does not fit.
    func statusName(loc: LocalizationManager = .shared) -> String {
        loc.s(isBlocking ? "status.vaultNeedsRepair" : "status.vaultNeedsAttention")
    }

    func bannerText(loc: LocalizationManager = .shared) -> String {
        switch self {
        case .vaultKeyACLMismatch:
            return loc.s("vault.banner.masterKeyACL")
        case .unreadableLiveArchive:
            return loc.s("vault.banner.unreadableArchive")
        case .keyUnusable(let health):
            return health.bannerText(loc: loc) ?? loc.s("vault.status.needsAttention")
        case .quarantinedArchives(let archives):
            return loc.s("vault.banner.quarantined", "\(archives.count)")
        case .pendingLegacyAccounts(let count):
            return loc.s("vault.banner.pendingLegacy", "\(count)")
        }
    }
}

extension SecretVaultHealth {
    /// Localized description of the key or archive problem; `nil` when healthy.
    func bannerText(loc: LocalizationManager = .shared) -> String? {
        switch self {
        case .healthy:
            return nil
        case .vaultKeyMissing(let count):
            return loc.s("secrets.vault.banner.missingKey", "\(count)")
        case .vaultKeyMismatch(let count):
            return loc.s("secrets.vault.banner.mismatchKey", "\(count)")
        case .vaultKeyUnreadable:
            return loc.s("secrets.vault.banner.unreadableKey")
        case .vaultKeyMalformed:
            return loc.s("secrets.vault.banner.malformedKey")
        case .archiveUnreadable, .archiveUnavailable:
            return loc.s("secrets.vault.banner.archiveUnavailable")
        }
    }
}

extension BackupStatus {
    /// One line for the Secrets window and Preferences; `nil` when there is nothing to back up.
    /// The wording carries the meaning, so the orange tint is never the only signal.
    func statusText(loc: LocalizationManager = .shared) -> String? {
        switch self {
        case .notNeeded:
            return nil
        case .syncedCopy:
            return loc.s("secrets.backup.status.syncedCopy")
        case .unsynced(let count):
            return loc.p("secrets.backup.status.unsynced", count: count, "\(count)")
        case .never:
            return loc.s("secrets.backup.status.never")
        case .stale(let count):
            return loc.p("secrets.backup.status.stale", count: count, "\(count)")
        case .current(let date):
            return loc.s(
                "secrets.backup.status.current",
                DateFormatter.localizedString(from: date, dateStyle: .medium, timeStyle: .none)
            )
        }
    }
}

// MARK: - Recovery actions

/// Which way out Vault Recovery offers for each problem, most useful first.
enum VaultRecoveryActions {
    enum Action: Equatable {
        case unlockKeychain
        case repair
        case restore
        case reset
        /// Look at the quarantined copies listed in the sheet.
        case review
    }

    /// A locked keychain comes first: it hides the vault key, so nothing else about the vault can
    /// be judged until it is unlocked. Reset is offered only for a key or archive that is gone.
    /// While Keychain authorization can still bring the secrets back, resetting would destroy them.
    static func actions(
        for condition: VaultCondition?,
        keychainLocked: Bool
    ) -> (primary: Action?, secondary: [Action]) {
        if keychainLocked { return (.unlockKeychain, []) }
        switch condition {
        case nil:
            return (nil, [])
        case .vaultKeyACLMismatch, .pendingLegacyAccounts:
            return (.repair, [])
        case .unreadableLiveArchive, .keyUnusable:
            return (.restore, [.reset])
        case .quarantinedArchives:
            return (.review, [])
        }
    }
}

// MARK: - Vault health monitor

/// Continuously tracks secret vault health off the main thread and publishes changes to UI
/// observers on the main queue.
///
/// Modeled on `LibraryHealthMonitor`: every directory scan and silent Keychain probe runs on a
/// background `.utility` queue so `securityd` or filesystem stalls never block the main thread.
final class VaultHealthMonitor {
    static let shared = VaultHealthMonitor()

    private let store: SecretStore
    private let probeQueue: DispatchQueue
    private let workspaceNotificationCenter: NotificationCenter
    private let stateLock = NSLock()
    private var observers: [UUID: (VaultCondition?) -> Void] = [:]
    private var quarantineToken: UUID?
    private var wakeObserver: NSObjectProtocol?
    private var started = false
    private var probeGeneration: UInt64 = 0

    /// Latest value-free vault health snapshot. Updated on the main queue.
    private(set) var snapshot: VaultHealthSnapshot = .healthy

    /// Latest primary vault health condition, or `nil` when healthy. Updated on the main queue.
    private(set) var condition: VaultCondition?

    init(
        store: SecretStore = .shared,
        probeQueue: DispatchQueue = DispatchQueue(label: "com.devtype.vaultHealth", qos: .utility),
        workspaceNotificationCenter: NotificationCenter = NSWorkspace.shared.notificationCenter
    ) {
        self.store = store
        self.probeQueue = probeQueue
        self.workspaceNotificationCenter = workspaceNotificationCenter
    }

    deinit {
        if let quarantineToken {
            store.removeQuarantineListener(quarantineToken)
        }
        if let wakeObserver {
            workspaceNotificationCenter.removeObserver(wakeObserver)
        }
    }

    /// Starts observing quarantine events and system wake notifications, then triggers an initial
    /// background health probe.
    func start() {
        guard !started else { return }
        started = true

        quarantineToken = store.addQuarantineListener { [weak self] _ in
            self?.refresh()
        }
        wakeObserver = workspaceNotificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.refresh()
        }

        refresh()
    }

    /// Re-probes only while the last answer could be out of date: a problem the user may have fixed
    /// outside DevType, or a locked keychain that hid the vault key. Cheap enough for a menu open.
    func refreshIfUnresolved() {
        if condition != nil || snapshot.keychainLocked { refresh() }
    }

    /// Runs a silent vault health probe on the background utility queue and delivers updated state
    /// to observers on the main queue.
    func refresh(completion: ((VaultHealthSnapshot, VaultCondition?) -> Void)? = nil) {
        stateLock.lock()
        probeGeneration &+= 1
        let generation = probeGeneration
        stateLock.unlock()

        probeQueue.async { [weak self] in
            guard let self else { return }
            let nextSnapshot = self.store.probeVaultHealth()
            let nextCondition = VaultCondition.from(snapshot: nextSnapshot)

            DevTypeLog.store.notice(
                "[VaultHealth] probe masterKeyACL=\(nextSnapshot.vaultKeyACLMismatch, privacy: .public) unreadableLive=\(nextSnapshot.unreadableLiveArchive, privacy: .public) quarantined=\(nextSnapshot.quarantinedArchives.count, privacy: .public) legacy=\(nextSnapshot.pendingLegacyAccountCount, privacy: .public) authNeeded=\(nextSnapshot.totalAccountsNeedingAuthorization, privacy: .public) locked=\(nextSnapshot.keychainLocked, privacy: .public) keyUsable=\(!nextSnapshot.keyEpoch.needsRecovery, privacy: .public)"
            )

            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.stateLock.lock()
                let isCurrent = generation == self.probeGeneration
                self.stateLock.unlock()
                guard isCurrent else {
                    completion?(self.snapshot, self.condition)
                    return
                }
                self.snapshot = nextSnapshot
                self.condition = nextCondition
                for observer in self.observers.values {
                    observer(nextCondition)
                }
                completion?(nextSnapshot, nextCondition)
            }
        }
    }

    /// Updates monitor state directly for deterministic tests without hitting disk or Keychain.
    func applySnapshotForTesting(_ nextSnapshot: VaultHealthSnapshot) {
        assertMainThread()
        stateLock.lock()
        probeGeneration &+= 1
        stateLock.unlock()
        snapshot = nextSnapshot
        condition = VaultCondition.from(snapshot: nextSnapshot)
        for observer in observers.values {
            observer(condition)
        }
    }

    @discardableResult
    func addObserver(_ observer: @escaping (VaultCondition?) -> Void) -> UUID {
        let token = UUID()
        observers[token] = observer
        observer(condition)
        return token
    }

    func removeObserver(_ token: UUID) {
        observers.removeValue(forKey: token)
    }

    /// Builds a value-free diagnostic report safe to copy to the clipboard.
    /// Never includes secret values, snippet titles, full filesystem paths, or raw UUID accounts.
    func sanitizedDiagnosticsReport() -> String {
        let current = snapshot
        var lines: [String] = [
            "DevType Vault Health Diagnostics (Sanitized)",
            "storage: \(store.storageDescription())",
            "master_key_acl_mismatch: \(current.vaultKeyACLMismatch)",
            "unreadable_live_archive: \(current.unreadableLiveArchive)",
            "quarantined_archives_count: \(current.quarantinedArchives.count)",
            "pending_legacy_accounts: \(current.pendingLegacyAccountCount)",
            "accounts_needing_authorization: \(current.totalAccountsNeedingAuthorization)",
            "keychain_locked: \(current.keychainLocked)",
            "key_epoch: \(current.keyEpoch)"
        ]
        if !current.quarantinedArchives.isEmpty {
            let iso = ISO8601DateFormatter()
            lines.append("quarantined_archives:")
            for archive in current.quarantinedArchives {
                let modified = archive.modificationDate.map { iso.string(from: $0) } ?? "unknown"
                lines.append("  - file=\(archive.fileName) bytes=\(archive.byteSize) modified=\(modified)")
            }
        }
        return lines.joined(separator: "\n")
    }
}

// MARK: - Degraded-vault banner

/// Non-modal warning strip hosted in `SecretManagerViewController` while the vault is degraded.
/// Mirrors `LibraryHealthBannerView`: collapses to zero height when hidden, pairs an SF Symbol
/// with semantic tint, and exposes a single VoiceOver group.
final class VaultHealthBannerView: ThemedSurfaceView {
    private let iconView = NSImageView()
    private let messageLabel = DevTypeTheme.makeLabel(
        "",
        style: .caption, weight: .semibold,
        color: DevTypeTheme.textPrimary,
        wrapping: true
    )
    private let actionButton: CapsuleButton
    /// "Not Now" for reminders. Health warnings have no such button.
    private let dismissButton: CapsuleButton
    private var onAction: (() -> Void)?
    private var onDismiss: (() -> Void)?
    private var collapsedHeightConstraint: NSLayoutConstraint?
    private var expandedConstraints: [NSLayoutConstraint] = []
    private var currentTint: NSColor?

    /// What the banner says and offers.
    struct Content {
        let message: String
        let actionTitle: String
        let actionSymbol: String
        let symbol: String
        let tint: NSColor
        var dismissTitle: String?
    }

    var focusableButtons: [NSView] {
        guard !isHidden else { return [] }
        return dismissButton.isHidden ? [actionButton] : [actionButton, dismissButton]
    }

    var messageTextForTesting: String { messageLabel.stringValue }
    var actionButtonForTesting: NSButton { actionButton }
    var dismissButtonForTesting: NSButton { dismissButton }

    override init(frame frameRect: NSRect) {
        let loc = LocalizationManager.shared
        actionButton = CapsuleButton(
            title: loc.s("vault.banner.recover"),
            symbol: "wrench.and.screwdriver",
            style: .primary,
            target: nil,
            action: nil
        )
        dismissButton = CapsuleButton(
            title: "",
            style: .secondary,
            target: nil,
            action: nil
        )
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false
        layer?.cornerRadius = DevTypeTheme.Radius.control
        layer?.borderWidth = 1
        // ThemedSurfaceView re-resolves the tint fill and border on every appearance change.
        backgroundColorProvider = { [weak self] in self?.currentTint?.withAlphaComponent(0.14) }
        borderColorProvider = { [weak self] in self?.currentTint?.withAlphaComponent(0.42) }

        iconView.translatesAutoresizingMaskIntoConstraints = false
        iconView.imageScaling = .scaleProportionallyUpOrDown
        iconView.dtSetAccessibilityElement(false)
        messageLabel.translatesAutoresizingMaskIntoConstraints = false
        messageLabel.maximumNumberOfLines = 0
        messageLabel.lineBreakMode = .byWordWrapping
        messageLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        messageLabel.setContentCompressionResistancePriority(.required, for: .vertical)

        actionButton.target = self
        actionButton.action = #selector(actionTapped)
        actionButton.setContentHuggingPriority(.required, for: .horizontal)
        actionButton.setContentCompressionResistancePriority(.required, for: .horizontal)

        dismissButton.target = self
        dismissButton.action = #selector(dismissTapped)
        dismissButton.setContentHuggingPriority(.required, for: .horizontal)
        dismissButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        dismissButton.isHidden = true

        let actions = NSStackView(views: [dismissButton, actionButton])
        actions.orientation = .horizontal
        actions.alignment = .centerY
        actions.spacing = 8
        actions.translatesAutoresizingMaskIntoConstraints = false

        addSubview(iconView)
        addSubview(messageLabel)
        addSubview(actions)

        NSLayoutConstraint.activate([
            iconView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 16),
            iconView.heightAnchor.constraint(equalToConstant: 16),

            messageLabel.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 10),
            messageLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
            messageLabel.trailingAnchor.constraint(lessThanOrEqualTo: actions.leadingAnchor, constant: -10),

            actions.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            actions.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])

        let collapsedHeight = heightAnchor.constraint(equalToConstant: 0)
        collapsedHeight.priority = .defaultHigh
        collapsedHeight.isActive = true
        collapsedHeightConstraint = collapsedHeight

        expandedConstraints = [
            heightAnchor.constraint(greaterThanOrEqualToConstant: 44),
            iconView.topAnchor.constraint(greaterThanOrEqualTo: topAnchor, constant: 10),
            iconView.bottomAnchor.constraint(lessThanOrEqualTo: bottomAnchor, constant: -10),
            messageLabel.topAnchor.constraint(greaterThanOrEqualTo: topAnchor, constant: 10),
            messageLabel.bottomAnchor.constraint(lessThanOrEqualTo: bottomAnchor, constant: -10),
            actions.topAnchor.constraint(greaterThanOrEqualTo: topAnchor, constant: 8),
            actions.bottomAnchor.constraint(lessThanOrEqualTo: bottomAnchor, constant: -8)
        ]

        dtApplyAccessibility(role: NSAccessibility.Role.group)
        isHidden = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func apply(
        _ condition: VaultCondition?,
        loc: LocalizationManager = .shared,
        onAction: @escaping () -> Void
    ) {
        guard let condition else {
            hide()
            return
        }
        show(
            Content(
                message: condition.bannerText(loc: loc),
                actionTitle: loc.s("vault.banner.recover"),
                actionSymbol: "wrench.and.screwdriver",
                symbol: "exclamationmark.shield.fill",
                tint: condition.isBlocking ? DevTypeTheme.accent : DevTypeTheme.statusOrange
            ),
            onAction: onAction
        )
    }

    func hide() {
        currentTint = nil
        isHidden = true
        NSLayoutConstraint.deactivate(expandedConstraints)
        collapsedHeightConstraint?.isActive = true
        actionButton.nextKeyView = nil
        dismissButton.nextKeyView = nil
        dtSetAccessibilityElement(false)
    }

    func show(_ content: Content, onAction: @escaping () -> Void, onDismiss: (() -> Void)? = nil) {
        self.onAction = onAction
        self.onDismiss = onDismiss
        isHidden = false
        collapsedHeightConstraint?.isActive = false
        NSLayoutConstraint.activate(expandedConstraints)
        dtSetAccessibilityElement(true)

        currentTint = content.tint
        applyThemeColors()

        iconView.image = DevTypeTheme.tintedSymbol(
            content.symbol,
            size: 13,
            weight: .bold,
            color: content.tint
        )
        messageLabel.stringValue = content.message
        messageLabel.textColor = DevTypeTheme.textPrimary
        actionButton.title = content.actionTitle
        actionButton.setSymbol(content.actionSymbol)
        dismissButton.title = content.dismissTitle ?? ""
        dismissButton.isHidden = content.dismissTitle == nil
        setAccessibilityLabel(content.message)
        setAccessibilityRole(NSAccessibility.Role.group)
    }

    @objc private func dismissTapped() {
        onDismiss?()
    }

    @objc private func actionTapped() {
        onAction?()
    }
}
