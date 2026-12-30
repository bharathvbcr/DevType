import AppKit
import ExpanderEngine

// MARK: - §0.3 / §1.4 (UI half) — honest library state
//
// `AppDelegate.presentCorruptionAlertIfNeeded` used to say the library "was
// replaced with defaults", because the store really did `writeGroupsToDisk(
// defaults, force: true)` on a failed load. That is no longer true: the store
// refuses to overwrite and latches a blocked state, so the old copy was both a
// lie and a dead end (the user had no way to retry or to accept defaults).
//
// This file replaces it with three surfaces:
//
//   1. `LibraryHealthMonitor` — one place that knows whether the library is
//      unreadable (`isLibraryReadFailed`), whether the last write was refused
//      (`lastSaveFailure`), or whether iCloud has unresolved conflict versions
//      (`unresolvedConflicts()`), and pushes changes to observers.
//   2. `LibraryHealthBannerView` — a non-modal banner the manager window hosts,
//      with the recovery actions inline.
//   3. `LibraryHealthPresenter` — the modal escalations: Reveal Backup, Retry,
//      Overwrite-with-defaults, and the iCloud keep-local / keep-remote choice.

// MARK: - Condition

enum LibraryCondition {
    /// Summary of an unresolved sync conflict on one mounted shared/subscribed folder.
    struct MountedConflict: Equatable {
        let mountID: UUID
        let displayName: String
        let versionCount: Int
        let isReadOnly: Bool
    }

    /// The file could not be read at all. Saving is latched off.
    case readBlocked(reason: String)
    /// The file decoded but a backup was written (legacy `corrupted` issue).
    case corrupted(backupURL: URL)
    /// The file is present but zero bytes.
    case emptyFile(path: String)
    /// A save was refused or failed.
    case saveFailed(SnippetStore.SaveOutcome)
    /// A non-destructive save landed on disk, but its rolling backup could not be written.
    case backupFailed(reason: String)
    /// iCloud has unresolved conflict versions.
    case conflicts([SnippetStore.ConflictVersion])
    /// One or more mounted shared/subscribed folders have unresolved sync conflicts.
    case mountedConflicts([MountedConflict])

    func bannerText(loc: LocalizationManager = .shared) -> String {
        switch self {
        case .readBlocked:
            return loc.s("library.blocked.banner")
        case .corrupted:
            return loc.s("library.corrupted.title")
        case .emptyFile:
            return loc.s("library.empty.title")
        case .saveFailed(.blockedByNewerSchema):
            return loc.s("library.save.blockedSchema.banner")
        case .saveFailed:
            return loc.s("library.save.banner")
        case .backupFailed:
            return loc.s("library.backup.banner")
        case .conflicts(let versions):
            return loc.s("library.conflict.banner", versions.count)
        case .mountedConflicts(let mounts):
            guard let first = mounts.first else {
                return loc.s("library.conflict.banner", 0)
            }
            if mounts.count == 1 {
                return loc.s("library.mountConflict.banner.single", first.displayName, first.versionCount)
            }
            return loc.s("library.mountConflict.banner.multiple", first.displayName, mounts.count - 1)
        }
    }

    /// Blocking conditions get the accent treatment; advisory ones get orange.
    var isBlocking: Bool {
        switch self {
        case .readBlocked, .emptyFile, .saveFailed, .conflicts, .mountedConflicts: return true
        case .corrupted, .backupFailed: return false
        }
    }
}

// MARK: - Monitor

/// Watches the store and mounted library coordinator for failure/conflict channels and
/// republishes them as one `LibraryCondition?`. Observers are called on the main queue.
final class LibraryHealthMonitor {
    static let shared = LibraryHealthMonitor(store: .shared, mountCoordinator: .shared)

    private let store: SnippetStore
    private let mountCoordinator: LibraryMountCoordinator?
    private var observers: [UUID: (LibraryCondition?) -> Void] = [:]
    private var saveToken: UUID?
    private var backupWarningToken: UUID?
    private var conflictToken: UUID?
    private var mountToken: UUID?
    private var started = false

    /// Latest condition, or nil when the library is healthy.
    private(set) var condition: LibraryCondition?

    /// Backup URL from the most recent `corrupted` load issue, if any.
    private(set) var lastBackupURL: URL?

    init(
        store: SnippetStore = .shared,
        mountCoordinator: LibraryMountCoordinator? = nil
    ) {
        self.store = store
        self.mountCoordinator = mountCoordinator ?? store.mountCoordinator
    }

    deinit {
        if let saveToken { store.removeListener(token: saveToken) }
        if let backupWarningToken { store.removeListener(token: backupWarningToken) }
        if let conflictToken { store.removeListener(token: conflictToken) }
        if let mountToken { mountCoordinator?.removeChangeListener(token: mountToken) }
    }

    /// Call once from `applicationDidFinishLaunching`, after the store exists.
    func start() {
        guard !started else { return }
        started = true

        // §0.3: consume whatever the load reported. Unlike the old flow this
        // does *not* imply the file was replaced.
        if let issue = store.consumeLastLoadIssue() {
            switch issue {
            case .corrupted(let backupURL):
                lastBackupURL = backupURL
                condition = .corrupted(backupURL: backupURL)
            case .unreadable(let path, let reason):
                condition = .readBlocked(reason: "\(path)\n\(reason)")
            case .emptyFile(let path):
                condition = .emptyFile(path: path)
            case .conflicted:
                condition = .conflicts(store.unresolvedConflicts())
            }
        }

        // §1.4: blocked saves used to be discarded at every call site, so the UI
        // reported success for writes that never landed.
        saveToken = store.addSaveFailureListener { [weak self] outcome in
            DispatchQueue.main.async {
                guard let self else { return }
                if let outcome, !outcome.didSave {
                    self.refresh()
                } else if self.isShowing(.saveFailedKind) {
                    self.refresh()
                }
            }
        }

        // Advisory: non-destructive saves that landed without a rolling backup
        // (`.savedWithoutBackup`) surface as a non-blocking orange banner.
        backupWarningToken = store.addBackupWarningListener { [weak self] reason in
            DispatchQueue.main.async {
                guard let self else { return }
                if reason != nil {
                    self.refresh()
                } else if self.isShowing(.backupFailedKind) {
                    self.refresh()
                }
            }
        }

        // §1.13: iCloud conflict versions are now surfaced instead of clobbered.
        // The store also calls this on registration and when nothing conflicts; refreshing then
        // would republish an unchanged condition or bring back one the user dismissed.
        conflictToken = store.addConflictListener { [weak self] versions in
            DispatchQueue.main.async {
                guard let self, !versions.isEmpty || self.isShowing(.conflictsKind) else { return }
                self.refresh()
            }
        }

        // Mounted folder conflict monitoring alongside the primary library.
        // Fires for every mount change, so ignore the ones that involve no conflict.
        mountToken = mountCoordinator?.addChangeListener { [weak self] in
            DispatchQueue.main.async {
                guard let self,
                      self.isShowing(.mountedConflictsKind) || !self.currentMountedConflicts().isEmpty else {
                    return
                }
                self.refresh()
            }
        }

        refresh()
    }

    /// Re-derives the condition from the primary store and mounted libraries.
    ///
    /// Priority order:
    /// 1. Primary library blocking conditions (`readBlocked`, `conflicts`, `saveFailed`, sticky `emptyFile`)
    /// 2. Mounted folder sync conflicts (`mountedConflicts`, ordered by `mountStates()`)
    /// 3. Primary library non-blocking advisories (`backupFailed`, sticky `corrupted`)
    func refresh() {
        if store.isLibraryReadFailed {
            let reason = store.libraryReadFailureReason ?? store.activeLocationURL.path
            publish(.readBlocked(reason: reason))
            return
        }
        let conflicts = store.unresolvedConflicts()
        if !conflicts.isEmpty {
            publish(.conflicts(conflicts))
            return
        }
        if let failure = store.lastSaveFailure, !failure.didSave {
            publish(.saveFailed(failure))
            return
        }
        if isShowing(.emptyFileKind) {
            return
        }
        let mountedConflicts = currentMountedConflicts()
        if !mountedConflicts.isEmpty {
            publish(.mountedConflicts(mountedConflicts))
            return
        }
        if let reason = store.lastBackupWarning {
            publish(.backupFailed(reason: reason))
            return
        }
        // Corrupted stays sticky until the user dismisses it.
        if isShowing(.corruptedKind) { return }
        publish(nil)
    }

    private func currentMountedConflicts() -> [LibraryCondition.MountedConflict] {
        guard let mountCoordinator else { return [] }
        return mountCoordinator.mountStates().compactMap { state in
            guard state.record.isEnabled,
                  case .conflicted(let versionCount) = state.status else {
                return nil
            }
            return LibraryCondition.MountedConflict(
                mountID: state.record.id,
                displayName: state.record.displayName,
                versionCount: versionCount,
                isReadOnly: state.record.accessMode.isReadOnly
            )
        }
    }

    func dismiss() {
        if isShowing(.backupFailedKind) {
            store.acknowledgeBackupWarning()
        }
        publish(nil)
    }

    /// Payload-free discriminator, so callers can ask "is the banner currently
    /// showing X?" without pattern-matching an optional with associated values.
    enum Kind {
        case readBlockedKind
        case corruptedKind
        case emptyFileKind
        case saveFailedKind
        case backupFailedKind
        case conflictsKind
        case mountedConflictsKind
    }

    private var isShowingBlockingCondition: Bool {
        condition?.isBlocking ?? false
    }

    private func isShowing(_ kind: Kind) -> Bool {
        guard let condition else { return false }
        switch condition {
        case .readBlocked: return kind == .readBlockedKind
        case .corrupted: return kind == .corruptedKind
        case .emptyFile: return kind == .emptyFileKind
        case .saveFailed: return kind == .saveFailedKind
        case .backupFailed: return kind == .backupFailedKind
        case .conflicts: return kind == .conflictsKind
        case .mountedConflicts: return kind == .mountedConflictsKind
        }
    }

    private func publish(_ newValue: LibraryCondition?) {
        condition = newValue
        for observer in observers.values { observer(newValue) }
    }

    @discardableResult
    func addObserver(_ observer: @escaping (LibraryCondition?) -> Void) -> UUID {
        let token = UUID()
        observers[token] = observer
        observer(condition)
        return token
    }

    func removeObserver(_ token: UUID) {
        observers.removeValue(forKey: token)
    }
}

// MARK: - Banner

/// Non-modal strip shown above the snippet list while the library is unhealthy.
/// §5.1: the whole strip is one AX element with a spoken label; §5.2: it pairs a
/// warning glyph with the tint so it does not rely on colour alone.
final class LibraryHealthBannerView: NSView, AccessibleAlertBanner {
    private let iconView = NSImageView()
    private let messageLabel = DevTypeTheme.makeLabel(
        "",
        style: .caption, weight: .semibold,
        color: DevTypeTheme.textPrimary,
        wrapping: true
    )
    private let actionButton: CapsuleButton
    private let dismissButton: CapsuleButton
    private var onAction: (() -> Void)?
    private var onDismiss: (() -> Void)?
    /// Owned here so a hidden banner collapses to zero height instead of leaving
    /// a 40pt gap above the list (hidden views keep their constraints).
    private var heightConstraint: NSLayoutConstraint?

    var focusableBannerControls: [NSView] {
        isHidden ? [] : [actionButton, dismissButton]
    }

    var actionButtonTitleForTesting: String {
        actionButton.title
    }

    var bannerAnnouncementText: String? {
        guard !isHidden else { return nil }
        let text = messageLabel.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    override init(frame frameRect: NSRect) {
        let loc = LocalizationManager.shared
        actionButton = CapsuleButton(
            title: loc.s("library.banner.details"),
            style: .primary,
            target: nil,
            action: nil
        )
        dismissButton = CapsuleButton(
            title: loc.s("library.banner.dismiss"),
            style: .secondary,
            target: nil,
            action: nil
        )
        super.init(frame: frameRect)
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false
        layer?.cornerRadius = DevTypeTheme.Radius.control
        layer?.borderWidth = 1

        iconView.translatesAutoresizingMaskIntoConstraints = false
        iconView.imageScaling = .scaleProportionallyUpOrDown
        iconView.dtSetAccessibilityElement(false)
        messageLabel.translatesAutoresizingMaskIntoConstraints = false
        messageLabel.maximumNumberOfLines = 2

        actionButton.target = self
        actionButton.action = #selector(actionTapped)
        dismissButton.target = self
        dismissButton.action = #selector(dismissTapped)

        addSubview(iconView)
        addSubview(messageLabel)
        addSubview(actionButton)
        addSubview(dismissButton)

        NSLayoutConstraint.activate([
            iconView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 16),
            iconView.heightAnchor.constraint(equalToConstant: 16),

            messageLabel.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 10),
            messageLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
            messageLabel.trailingAnchor.constraint(lessThanOrEqualTo: actionButton.leadingAnchor, constant: -10),

            actionButton.trailingAnchor.constraint(equalTo: dismissButton.leadingAnchor, constant: -8),
            actionButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            dismissButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            dismissButton.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
        let height = heightAnchor.constraint(equalToConstant: 0)
        height.priority = .defaultHigh
        height.isActive = true
        heightConstraint = height

        dtApplyAccessibility(role: NSAccessibility.Role.group)
        isHidden = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private var currentTint: NSColor?

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyTintAppearance()
    }

    private func applyTintAppearance() {
        guard let tint = currentTint else { return }
        // swiftlint:disable no_raw_layer_cgcolor
        dtPerformWithEffectiveAppearance {
            layer?.backgroundColor = tint.withAlphaComponent(0.14).cgColor
            layer?.borderColor = tint.withAlphaComponent(0.42).cgColor
        }
        // swiftlint:enable no_raw_layer_cgcolor
    }

    /// Applies a condition, or hides the banner when `condition` is nil.
    func apply(
        _ condition: LibraryCondition?,
        onAction: @escaping () -> Void,
        onDismiss: @escaping () -> Void
    ) {
        guard let condition else {
            currentTint = nil
            isHidden = true
            heightConstraint?.constant = 0
            messageLabel.stringValue = ""
            dtSetAccessibilityElement(false)
            return
        }
        self.onAction = onAction
        self.onDismiss = onDismiss
        isHidden = false
        heightConstraint?.constant = 40
        dtSetAccessibilityElement(true)

        let tint = condition.isBlocking ? DevTypeTheme.accent : DevTypeTheme.statusOrange
        currentTint = tint
        applyTintAppearance()
        // §5.2: glyph + text, not colour alone.
        iconView.image = DevTypeTheme.tintedSymbol(
            "exclamationmark.triangle.fill",
            size: 13,
            weight: .bold,
            color: tint
        )
        let text = condition.bannerText()
        messageLabel.stringValue = text
        messageLabel.textColor = DevTypeTheme.textPrimary
        let loc = LocalizationManager.shared
        switch condition {
        case .conflicts, .mountedConflicts:
            actionButton.title = loc.s("library.banner.resolve")
        case .readBlocked, .corrupted, .emptyFile, .saveFailed, .backupFailed:
            actionButton.title = loc.s("library.banner.details")
        }
        setAccessibilityLabel(text)
        setAccessibilityRole(NSAccessibility.Role.group)
    }

    @objc private func actionTapped() { onAction?() }
    @objc private func dismissTapped() { onDismiss?() }
}

// MARK: - Modal escalations

enum LibraryHealthPresenter {

    #if DEBUG
    static var checkForUpdatesOverride: ((_ window: NSWindow?) -> Void)?
    #endif

    /// Opens the full recovery flow for whatever condition is current.
    static func present(
        _ condition: LibraryCondition,
        window: NSWindow?,
        store: SnippetStore = .shared,
        mountCoordinator: LibraryMountCoordinator = .shared,
        onResolved: (() -> Void)? = nil
    ) {
        switch condition {
        case .readBlocked(let reason):
            presentReadBlocked(reason: reason, window: window, store: store)
        case .corrupted(let backupURL):
            presentCorrupted(backupURL: backupURL, window: window)
        case .emptyFile(let path):
            presentEmptyFile(path: path, window: window, store: store)
        case .saveFailed(let outcome):
            presentSaveFailure(outcome, window: window, store: store)
        case .backupFailed(let reason):
            presentBackupFailure(reason: reason, window: window, store: store)
        case .conflicts(let versions):
            presentConflicts(versions, window: window, store: store)
        case .mountedConflicts(let mounts):
            guard let first = mounts.first else { return }
            presentMountedConflicts(
                mountID: first.mountID,
                displayName: first.displayName,
                isReadOnly: first.isReadOnly,
                window: window,
                mountCoordinator: mountCoordinator,
                onResolved: onResolved
            )
        }
    }

    // §0.3: unreadable → Reveal Backup / Retry / Overwrite-with-defaults.
    private static func presentReadBlocked(
        reason: String,
        window: NSWindow?,
        store: SnippetStore
    ) {
        let loc = LocalizationManager.shared
        DevTypeAlert.present(
            title: loc.s("library.blocked.title"),
            message: loc.s("library.blocked.body", reason),
            style: .critical,
            buttons: [
                loc.s("library.retryRead"),
                loc.s("library.reveal"),
                loc.s("library.overwrite"),
                loc.s("common.cancel")
            ],
            window: window
        ) { index in
            switch index {
            case 0:
                retryRead(window: window, store: store)
            case 1:
                revealLibrary(store: store)
            case 2:
                confirmOverwrite(window: window, store: store)
            default:
                break
            }
        }
    }

    private static func presentCorrupted(backupURL: URL, window: NSWindow?) {
        let loc = LocalizationManager.shared
        DevTypeAlert.present(
            title: loc.s("library.corrupted.title"),
            message: loc.s("library.corrupted.body", backupURL.path),
            style: .warning,
            buttons: [loc.s("common.ok"), loc.s("common.revealInFinder")],
            window: window
        ) { index in
            if index == 1 {
                NSWorkspace.shared.activateFileViewerSelecting([backupURL])
            }
        }
    }

    private static func presentEmptyFile(
        path: String,
        window: NSWindow?,
        store: SnippetStore
    ) {
        let loc = LocalizationManager.shared
        DevTypeAlert.present(
            title: loc.s("library.empty.title"),
            message: loc.s("library.empty.body", path),
            style: .warning,
            buttons: [
                loc.s("common.ok"),
                loc.s("library.reveal"),
                loc.s("library.overwrite")
            ],
            window: window
        ) { index in
            switch index {
            case 1: revealLibrary(store: store)
            case 2: confirmOverwrite(window: window, store: store)
            default: break
            }
        }
    }

    // §1.4: blocked / failed saves get named, not swallowed.
    private static func presentSaveFailure(
        _ outcome: SnippetStore.SaveOutcome,
        window: NSWindow?,
        store: SnippetStore
    ) {
        let loc = LocalizationManager.shared
        let detail: String
        switch outcome {
        case .blockedByRemoteChange:
            detail = loc.s("library.save.blockedRemote")
        case .blockedByNewerSchema:
            DevTypeAlert.present(
                title: loc.s("library.save.title"),
                message: loc.s("library.save.blockedSchema"),
                style: .warning,
                buttons: [loc.s("menu.checkForUpdates"), loc.s("common.ok")],
                window: window
            ) { index in
                guard index == 0 else { return }
                checkForUpdates(window: window)
            }
            return
        case .failed(let reason):
            detail = loc.s("library.save.failed", reason)
        case .libraryTooLarge(let byteCount, let limit):
            detail = SnippetStore.SaveOutcome.libraryTooLargeMessage(byteCount: byteCount, limit: limit, loc: loc)
        case .saved, .savedWithoutBackup:
            return
        }
        DevTypeAlert.present(
            title: loc.s("library.save.title"),
            message: detail,
            style: .warning,
            buttons: [loc.s("library.save.reload"), loc.s("common.ok")],
            window: window
        ) { index in
            guard index == 0 else { return }
            store.acknowledgeSaveFailure()
            _ = store.reloadLibraryFromDisk()
            LibraryHealthMonitor.shared.refresh()
        }
    }

    private static func presentBackupFailure(
        reason: String,
        window: NSWindow?,
        store: SnippetStore
    ) {
        let loc = LocalizationManager.shared
        DevTypeAlert.present(
            title: loc.s("library.backup.title"),
            message: loc.s("library.backup.body", reason),
            style: .warning,
            buttons: [
                loc.s("common.ok"),
                loc.s("library.backup.retry"),
                loc.s("prefs.snippets.restore.reveal")
            ],
            window: window
        ) { index in
            switch index {
            case 1:
                DispatchQueue.global(qos: .userInitiated).async {
                    let outcome = store.retryRollingBackup()
                    DispatchQueue.main.async {
                        LibraryHealthMonitor.shared.refresh()
                        if case .savedWithoutBackup(let retryReason) = outcome {
                            DevTypeAlert.warn(
                                title: loc.s("library.backup.title"),
                                message: loc.s("library.backup.body", retryReason),
                                window: window
                            )
                        }
                    }
                }
            case 2:
                NSWorkspace.shared.activateFileViewerSelecting([store.libraryBackupDirectory])
            default:
                break
            }
        }
    }

    // §1.13: preview three-way diff and choose per-item Local / Remote / Keep Both or whole-library resolution.
    private static func presentConflicts(
        _ versions: [SnippetStore.ConflictVersion],
        window: NSWindow?,
        store: SnippetStore
    ) {
        DispatchQueue.global(qos: .userInitiated).async {
            let mergeResult = store.previewThreeWayConflictMerge()
            let diff = mergeResult?.asLibraryDiff() ?? store.previewConflictDiff()
            DispatchQueue.main.async {
                if let diff {
                    LibraryDiffReviewSheet.present(
                        from: window,
                        mode: .conflictResolution(versions: versions, mergeResult: mergeResult),
                        diff: diff
                    ) { action in
                        let choice: SnippetStore.ConflictChoice
                        switch action {
                        case .keepLocal: choice = .local
                        case .keepRemote: choice = .remote
                        case .merge: choice = .merge
                        case .resolveSelective(let choices): choice = .selective(choices)
                        case .restore, .restoreSelected, .cancel: return
                        }
                        applyConflictChoice(choice, window: window, store: store)
                    }
                } else {
                    presentConflictsAlertFallback(versions, window: window, store: store)
                }
            }
        }
    }

    private static func presentConflictsAlertFallback(
        _ versions: [SnippetStore.ConflictVersion],
        window: NSWindow?,
        store: SnippetStore
    ) {
        let loc = LocalizationManager.shared
        var detail = loc.s("library.conflict.body", versions.count)
        let formatter = DateFormatter()
        formatter.dateStyle = .short
        formatter.timeStyle = .short
        for version in versions {
            let device = version.deviceName ?? "—"
            let date = version.modificationDate.map { formatter.string(from: $0) } ?? "—"
            let groupSuffix = version.groupName.map { " (\($0))" } ?? ""
            detail += "\n• \(device)\(groupSuffix) — \(date)"
        }
        DevTypeAlert.present(
            title: loc.s("library.conflict.title"),
            message: detail,
            style: .warning,
            buttons: [
                loc.s("library.conflict.keepLocal"),
                loc.s("library.conflict.keepRemote"),
                loc.s("library.conflict.merge"),
                loc.s("common.cancel")
            ],
            window: window
        ) { index in
            let choice: SnippetStore.ConflictChoice
            switch index {
            case 0: choice = .local
            case 1: choice = .remote
            case 2: choice = .merge
            default: return
            }
            applyConflictChoice(choice, window: window, store: store)
        }
    }

    private static func applyConflictChoice(
        _ choice: SnippetStore.ConflictChoice,
        window: NSWindow?,
        store: SnippetStore
    ) {
        let loc = LocalizationManager.shared
        DispatchQueue.global(qos: .userInitiated).async {
            let outcome = store.resolveConflicts(keeping: choice)
            DispatchQueue.main.async {
                LibraryHealthMonitor.shared.refresh()
                let message: String
                switch outcome {
                case .adopted: return
                case .adoptionFailed(let reason, _): message = reason
                case .adoptedCleanupPending(let reason, let recoveryURL):
                    message = reason + "\n\nRecovery copies: " + recoveryURL.path
                }
                DevTypeAlert.present(
                    title: loc.s("library.conflict.title"), message: message, style: .warning,
                    buttons: [loc.s("common.ok")], window: window
                ) { _ in }
            }
        }
    }

    // MARK: Mounted folder conflict recovery

    /// Opens the conflict review and resolution flow for a specific mounted folder.
    ///
    /// When the mount is read-only, explains that write access is required and offers
    /// a direct action to switch the mount to read-write mode before opening the review sheet.
    static func presentMountedConflicts(
        mountID: UUID,
        displayName: String,
        isReadOnly: Bool,
        window: NSWindow?,
        mountCoordinator: LibraryMountCoordinator = .shared,
        onResolved: (() -> Void)? = nil
    ) {
        let loc = LocalizationManager.shared
        if isReadOnly {
            DevTypeAlert.present(
                title: loc.s("mount.readOnly.resolvePrompt.title"),
                message: loc.s("mount.readOnly.resolvePrompt.message", displayName),
                style: .warning,
                buttons: [
                    loc.s("mount.readOnly.resolvePrompt.action"),
                    loc.s("common.cancel")
                ],
                window: window
            ) { index in
                guard index == 0 else { return }
                do {
                    try mountCoordinator.setAccessMode(.readWrite, for: mountID)
                    LibraryHealthMonitor.shared.refresh()
                    onResolved?()
                    presentMountedConflicts(
                        mountID: mountID,
                        displayName: displayName,
                        isReadOnly: false,
                        window: window,
                        mountCoordinator: mountCoordinator,
                        onResolved: onResolved
                    )
                } catch {
                    DevTypeAlert.warn(
                        title: loc.s("mount.readOnly.resolvePrompt.title"),
                        message: error.localizedDescription,
                        window: window
                    )
                }
            }
            return
        }

        DispatchQueue.global(qos: .userInitiated).async {
            let versions = mountCoordinator.pendingConflicts(forMountID: mountID)
            let mergeResult = mountCoordinator.previewThreeWayConflictMerge(forMountID: mountID)
            let diff = mergeResult?.asLibraryDiff() ?? mountCoordinator.previewConflictDiff(forMountID: mountID)
            DispatchQueue.main.async {
                if let diff {
                    LibraryDiffReviewSheet.present(
                        from: window,
                        mode: .conflictResolution(versions: versions, mergeResult: mergeResult),
                        diff: diff,
                        targetDisplayName: displayName
                    ) { action in
                        let choice: SnippetStore.ConflictChoice
                        switch action {
                        case .keepLocal: choice = .local
                        case .keepRemote: choice = .remote
                        case .merge: choice = .merge
                        case .resolveSelective(let choices): choice = .selective(choices)
                        case .restore, .restoreSelected, .cancel: return
                        }
                        applyMountedConflictChoice(
                            choice,
                            mountID: mountID,
                            displayName: displayName,
                            window: window,
                            mountCoordinator: mountCoordinator,
                            onResolved: onResolved
                        )
                    }
                } else {
                    presentMountedConflictsAlertFallback(
                        versions,
                        mountID: mountID,
                        displayName: displayName,
                        window: window,
                        mountCoordinator: mountCoordinator,
                        onResolved: onResolved
                    )
                }
            }
        }
    }

    private static func presentMountedConflictsAlertFallback(
        _ versions: [SnippetStore.ConflictVersion],
        mountID: UUID,
        displayName: String,
        window: NSWindow?,
        mountCoordinator: LibraryMountCoordinator,
        onResolved: (() -> Void)?
    ) {
        let loc = LocalizationManager.shared
        var detail = loc.s("library.mountConflict.body", displayName, versions.count)
        let formatter = DateFormatter()
        formatter.dateStyle = .short
        formatter.timeStyle = .short
        for version in versions {
            let device = version.deviceName ?? "—"
            let date = version.modificationDate.map { formatter.string(from: $0) } ?? "—"
            let groupSuffix = version.groupName.map { " (\($0))" } ?? ""
            detail += "\n• \(device)\(groupSuffix) — \(date)"
        }
        DevTypeAlert.present(
            title: loc.s("library.mountConflict.title", displayName),
            message: detail,
            style: .warning,
            buttons: [
                loc.s("library.conflict.keepLocal"),
                loc.s("library.conflict.keepRemote"),
                loc.s("library.conflict.merge"),
                loc.s("common.cancel")
            ],
            window: window
        ) { index in
            let choice: SnippetStore.ConflictChoice
            switch index {
            case 0: choice = .local
            case 1: choice = .remote
            case 2: choice = .merge
            default: return
            }
            applyMountedConflictChoice(
                choice,
                mountID: mountID,
                displayName: displayName,
                window: window,
                mountCoordinator: mountCoordinator,
                onResolved: onResolved
            )
        }
    }

    private static func applyMountedConflictChoice(
        _ choice: SnippetStore.ConflictChoice,
        mountID: UUID,
        displayName: String,
        window: NSWindow?,
        mountCoordinator: LibraryMountCoordinator,
        onResolved: (() -> Void)?
    ) {
        let loc = LocalizationManager.shared
        DispatchQueue.global(qos: .userInitiated).async {
            let outcome = mountCoordinator.resolveConflicts(forMountID: mountID, keeping: choice)
            DispatchQueue.main.async {
                LibraryHealthMonitor.shared.refresh()
                onResolved?()
                let message: String
                switch outcome {
                case .adopted: return
                case .adoptionFailed(let reason, _): message = reason
                case .adoptedCleanupPending(let reason, let recoveryURL):
                    message = reason + "\n\nRecovery copies: " + recoveryURL.path
                }
                DevTypeAlert.present(
                    title: loc.s("library.mountConflict.title", displayName),
                    message: message,
                    style: .warning,
                    buttons: [loc.s("common.ok")],
                    window: window
                ) { _ in }
            }
        }
    }

    // MARK: Actions

    private static func checkForUpdates(window: NSWindow?) {
        #if DEBUG
        if let checkForUpdatesOverride {
            checkForUpdatesOverride(window)
            return
        }
        #endif
        Task { @MainActor in
            UpdateFlow.checkManually(window: window)
        }
    }

    private static func retryRead(window: NSWindow?, store: SnippetStore) {
        let loc = LocalizationManager.shared
        let result = store.reloadLibraryFromDisk()
        LibraryHealthMonitor.shared.refresh()
        switch result {
        case .reloaded:
            DevTypeAlert.info(
                title: loc.s("library.blocked.title"),
                message: loc.s("library.retry.ok"),
                window: window
            )
        case .failed(let reason, _):
            DevTypeAlert.warn(
                title: loc.s("library.blocked.title"),
                message: loc.s("library.retry.failed", reason),
                window: window
            )
        case .empty:
            DevTypeAlert.warn(
                title: loc.s("library.empty.title"),
                message: loc.s("library.empty.body", store.activeLocationURL.path),
                window: window
            )
        case .conflicted(let versions):
            presentConflicts(versions, window: window, store: store)
        }
    }

    private static func revealLibrary(store: SnippetStore) {
        let url = LibraryHealthMonitor.shared.lastBackupURL ?? store.activeLocationURL
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    /// §0.3: the store no longer force-writes defaults on its own — the user has
    /// to ask for it, and only after an explicit confirmation.
    ///
    /// The store keeps the replaced file as a backup before writing, and refuses to write when it
    /// cannot. The result names that backup, and a refused overwrite leaves the read-failure
    /// latch set: clearing it anyway would let the next ordinary save replace the file instead.
    private static func confirmOverwrite(window: NSWindow?, store: SnippetStore) {
        let loc = LocalizationManager.shared
        DevTypeAlert.confirm(
            title: loc.s("library.overwrite.confirm.title"),
            message: loc.s("library.overwrite.confirm.message"),
            confirmTitle: loc.s("library.overwrite"),
            destructive: true,
            style: .critical,
            window: window
        ) {
            let defaults = [
                SnippetGroup(
                    name: SnippetDocument.defaultGroupName,
                    snippets: store.defaultSnippets()
                )
            ]
            let result = store.forceOverwriteLibrary(with: defaults)
            DevTypeLog.app.notice(
                "[Library] user forced overwrite with defaults saved=\(result.didSave, privacy: .public) backedUp=\(result.backupURL != nil, privacy: .public)"
            )
            LibraryHealthMonitor.shared.refresh()
            presentOverwriteResult(result, window: window)
        }
    }

    private static func presentOverwriteResult(_ result: SnippetStore.OverwriteResult, window: NSWindow?) {
        let loc = LocalizationManager.shared
        guard result.didSave else {
            let reason: String
            switch result.outcome {
            case .failed(let message): reason = message
            case .blockedByRemoteChange: reason = loc.s("library.save.blockedRemote")
            case .blockedByNewerSchema: reason = loc.s("library.save.blockedSchema")
            case .libraryTooLarge(let byteCount, let limit):
                reason = SnippetStore.SaveOutcome.libraryTooLargeMessage(byteCount: byteCount, limit: limit, loc: loc)
            case .saved, .savedWithoutBackup: return
            }
            DevTypeAlert.warn(
                title: loc.s("library.overwrite.failed.title"),
                message: loc.s("library.overwrite.failed.body", reason),
                window: window
            )
            return
        }
        guard let backupURL = result.backupURL else {
            DevTypeAlert.info(
                title: loc.s("library.overwrite.done.title"),
                message: loc.s("library.overwrite.done.noBackup"),
                window: window
            )
            return
        }
        DevTypeAlert.present(
            title: loc.s("library.overwrite.done.title"),
            message: loc.s("library.overwrite.done.backup", backupURL.path),
            style: .informational,
            buttons: [loc.s("common.ok"), loc.s("common.revealInFinder")],
            window: window
        ) { index in
            if index == 1 {
                NSWorkspace.shared.activateFileViewerSelecting([backupURL])
            }
        }
    }
}
