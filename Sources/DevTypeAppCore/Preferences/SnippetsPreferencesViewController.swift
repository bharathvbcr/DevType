import AppKit
import ExpanderEngine
import UniformTypeIdentifiers

// MARK: - Snippets (§4.5 / §0.4 / §1.9)

/// The secrets gate, where the library lives, backups, typed-repetition consent,
/// and trigger conflicts. Library statistics live in their own Stats pane.
final class SnippetsPreferencesViewController: PreferencesPaneViewController {

    private let operationCenter: AsyncOperationCenter
    private let vaultCoordinator: SecretVaultOperationCoordinator
    private let biometricGate: BiometricGate
    private let defaults: UserDefaults
    private let notificationCenter: NotificationCenter
    private var operationObserverToken: UUID?
    private let secretSyncCoordinator: SecretSyncCoordinator
    private var secretSyncObserverToken: UUID?
    private var vaultStateObserverToken: UUID?
    private var mountCoordinatorObserverToken: UUID?
    private var mountRowActionTargets: [NSObject] = []
    private let mountedFoldersListStack = NSStackView()
    var mountedFoldersListStackForTesting: NSStackView { mountedFoldersListStack }
    private var remoteSubscriptionObserverToken: UUID?
    private var subscriptionRowActionTargets: [NSObject] = []
    private let remoteSubscriptionsListStack = NSStackView()
    private var refreshAllSubscriptionsButton: CapsuleButton?
    let restoreProgressRow: AsyncProgressRowView

    private let settingsOpener: SystemSettingsPaneOpener
    private let openSecretManager: () -> Void

    private let requireBiometrySwitch = NSSwitch()
    private weak var requireBiometryTitleLabel: NSTextField?
    private let secretProtectionNoteLabel = DevTypeTheme.makeLabel(
        "",
        style: .micro,
        color: DevTypeTheme.textTertiary,
        wrapping: true
    )
    /// What this Mac still needs for stronger protection. Hidden when there is nothing to do.
    private let secretSetupHintLabel = DevTypeTheme.makeLabel(
        "",
        style: .micro,
        color: DevTypeTheme.statusOrange,
        wrapping: true
    )
    private var secretSetupHintButton: CapsuleButton?
    private var manageSecretsButton: CapsuleButton?
    private let secretCountLabel = DevTypeTheme.makeLabel(
        "",
        style: .caption2,
        color: DevTypeTheme.textSecondary
    )
    private var manageSecretsRow: AdaptiveFlowRow?
    private let askEveryTimeSwitch = NSSwitch()
    private let clipboardClearPopup = DevTypeTheme.makePopUpButton()
    /// A weakening change is waiting for authentication; its controls stay off until it settles.
    private var isChangingSecretSetting = false
    var manageSecretsButtonForTesting: NSButton? { manageSecretsButton }
    var secretCountTextForTesting: String { secretCountLabel.stringValue }
    var requireBiometryTitleForTesting: String? { requireBiometryTitleLabel?.stringValue }
    var secretProtectionNoteForTesting: String { secretProtectionNoteLabel.stringValue }
    var secretSetupHintTextForTesting: String? {
        secretSetupHintLabel.isHidden ? nil : secretSetupHintLabel.stringValue
    }

    var secretSetupHintButtonForTesting: NSButton? { secretSetupHintButton }
    var askEveryTimeSwitchForTesting: NSSwitch { askEveryTimeSwitch }
    var clipboardClearPopupForTesting: NSPopUpButton { clipboardClearPopup }
    var requireBiometrySwitchForTesting: NSSwitch { requireBiometrySwitch }
    var secretSyncVaultSwitchForTesting: NSSwitch { secretSyncVaultSwitch }
    var vaultCoordinatorForTesting: SecretVaultOperationCoordinator { vaultCoordinator }
    var vaultOperationSpinnerForTesting: NSProgressIndicator { vaultOperationSpinner }
    var isVaultOperationSpinnerActiveForTesting: Bool { !vaultOperationSpinner.isHidden }
    private let secretSyncVaultSwitch = NSSwitch()
    private let vaultOperationSpinner = NSProgressIndicator()
    private let vaultOperationStatusLabel = DevTypeTheme.makeLabel(
        "",
        style: .micro,
        color: DevTypeTheme.textSecondary,
        wrapping: true
    )
    private let vaultBusyRow = NSStackView()
    private let scriptMacrosEnabledSwitch = NSSwitch()
    private let scriptMacrosBiometrySwitch = NSSwitch()
    private let scriptMacrosTimeoutPopup = DevTypeTheme.makePopUpButton()
    private let repetitionSwitch = NSSwitch()
    private let triggerConflictPickerSwitch = NSSwitch()
    var triggerConflictPickerSwitchForTesting: NSSwitch { triggerConflictPickerSwitch }
    private let triggerAutocompleteEnabledSwitch = NSSwitch()
    private let triggerAutocompleteMinPrefixPopup = DevTypeTheme.makePopUpButton()
    private let triggerAutocompleteAcceptKeyPopup = DevTypeTheme.makePopUpButton()
    private let triggerAutocompleteNumberShortcutsSwitch = NSSwitch()
    var triggerAutocompleteEnabledSwitchForTesting: NSSwitch { triggerAutocompleteEnabledSwitch }
    var triggerAutocompleteMinPrefixPopupForTesting: NSPopUpButton { triggerAutocompleteMinPrefixPopup }
    var triggerAutocompleteAcceptKeyPopupForTesting: NSPopUpButton { triggerAutocompleteAcceptKeyPopup }
    var triggerAutocompleteNumberShortcutsSwitchForTesting: NSSwitch { triggerAutocompleteNumberShortcutsSwitch }
    private static let autocompleteMinPrefixOptions: [Int] = [1, 2, 3, 4, 5, 6]
    private static let scriptTimeoutOptions: [TimeInterval] = [1, 2, 5, 10, 15, 30]
    /// Only meaningful while the library lives somewhere the user chose; disabled otherwise.
    private var libraryStopSyncButton: CapsuleButton?
    private var libraryMigratePackageButton: CapsuleButton?
    private var libraryConvertLayoutButton: CapsuleButton?
    private var ioButtonsBar: AdaptiveButtonBar?
    private var locationButtonsBar: AdaptiveButtonBar?

    var ioButtonsBarForTesting: AdaptiveButtonBar? { ioButtonsBar }
    var locationButtonsBarForTesting: AdaptiveButtonBar? { locationButtonsBar }
    private(set) var secretSyncVaultUnlockButton: CapsuleButton?
    private(set) var changeSyncPassphraseButton: CapsuleButton?
    private(set) var moveLibraryForSyncButton: CapsuleButton?
    private var secretSyncButtonsBar: AdaptiveButtonBar?
    let secretBackupStatusLabel = DevTypeTheme.makeLabel(
        "",
        style: .micro,
        color: DevTypeTheme.textTertiary,
        wrapping: true
    )
    let secretSyncVaultNoteLabel = DevTypeTheme.makeLabel(
        "",
        style: .micro,
        color: DevTypeTheme.textTertiary,
        wrapping: true
    )
    private(set) var retainedDeletedSecretsLabel = DevTypeTheme.makeLabel(
        "",
        style: .micro,
        color: DevTypeTheme.textTertiary,
        wrapping: true
    )
    private(set) var eraseDeletedSecretsButton: CapsuleButton?
    private var retainedDeletedSecretsCount = 0
    private var isErasingDeletedSecrets = false
    private(set) var restoreBackupButton: CapsuleButton?
    private var resolveConflictsButton: CapsuleButton?
    private weak var preBusyVaultFirstResponder: NSResponder?
    private var activeRelocationToken: SnippetStore.RelocationCancellationToken?
    private var relocationProgressSheet: RelocationProgressSheet?
    #if DEBUG
    var relocationSecretSyncUnlockHandlerForTesting: ((URL) -> Void)?
    #endif
    private let libraryPathLabel = DevTypeTheme.makeLabel(
        "",
        style: .micro, family: .monospaced,
        color: DevTypeTheme.textTertiary,
        wrapping: true
    )
    private let conflictsLabel = DevTypeTheme.makeLabel(
        "",
        style: .caption2,
        color: DevTypeTheme.statusOrange,
        wrapping: true
    )
    var conflictsLabelForTesting: NSTextField { conflictsLabel }

    init(
        operationCenter: AsyncOperationCenter = .shared,
        secretSyncCoordinator: SecretSyncCoordinator = .shared,
        store: SnippetStore = .shared,
        vaultCoordinator: SecretVaultOperationCoordinator? = nil,
        biometricGate: BiometricGate = .shared,
        defaults: UserDefaults = .standard,
        notificationCenter: NotificationCenter = .default,
        settingsOpener: SystemSettingsPaneOpener = .shared,
        openSecretManager: (() -> Void)? = nil
    ) {
        self.settingsOpener = settingsOpener
        self.openSecretManager = openSecretManager ?? {
            (NSApp.delegate as? AppDelegate)?.openSecretManager(nil)
        }
        self.operationCenter = operationCenter
        self.secretSyncCoordinator = secretSyncCoordinator
        self.biometricGate = biometricGate
        self.defaults = defaults
        self.notificationCenter = notificationCenter
        self.vaultCoordinator = vaultCoordinator ?? SecretVaultOperationCoordinator(
            store: store,
            biometricGate: biometricGate,
            defaults: defaults
        )
        self.restoreProgressRow = AsyncProgressRowView(
            operationCenter: operationCenter,
            kind: .libraryBackupRestore,
            symbol: "clock.arrow.circlepath"
        )
        super.init(store: store)
        operationObserverToken = operationCenter.addObserver(deliverInitial: false) { [weak self] _ in
            self?.refreshRestoreButtonState()
        }
        secretSyncObserverToken = secretSyncCoordinator.addStateObserver { [weak self] _ in
            guard let self, self.isViewLoaded else { return }
            self.refreshSecretSyncControls()
        }
        // The coordinator is shared with the status menu and the Secrets window: while any of
        // them has a vault operation or authentication prompt in flight, Preferences disables
        // all secret vault controls and animates its inline busy indicator.
        vaultStateObserverToken = self.vaultCoordinator.addStateObserver { [weak self] state in
            guard let self, self.isViewLoaded else { return }
            self.applyVaultOperationState(state)
        }
        mountCoordinatorObserverToken = (store.mountCoordinator ?? LibraryMountCoordinator.shared)
            .addChangeListener { [weak self] in
                guard let self, self.isViewLoaded else { return }
                self.refreshMountedFoldersList()
                self.rescanConflicts()
            }
        remoteSubscriptionObserverToken = (store.remoteSubscriptionManager ?? RemoteSubscriptionManager.shared)
            .addChangeListener { [weak self] in
                DispatchQueue.main.async {
                    guard let self, self.isViewLoaded else { return }
                    self.refreshRemoteSubscriptionsList()
                    self.rescanConflicts()
                }
            }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        if let mountCoordinatorObserverToken {
            (store.mountCoordinator ?? LibraryMountCoordinator.shared)
                .removeChangeListener(token: mountCoordinatorObserverToken)
        }
        if let remoteSubscriptionObserverToken {
            (store.remoteSubscriptionManager ?? RemoteSubscriptionManager.shared)
                .removeChangeListener(token: remoteSubscriptionObserverToken)
        }
        if let vaultStateObserverToken {
            vaultCoordinator.removeStateObserver(vaultStateObserverToken)
        }
        if let operationObserverToken {
            operationCenter.removeObserver(operationObserverToken)
        }
        if let secretSyncObserverToken {
            secretSyncCoordinator.removeStateObserver(secretSyncObserverToken)
        }
    }

    override func build(into stack: NSStackView) {
        buildSecretsCard(into: stack)
        buildScriptMacrosCard(into: stack)

        let libraryCard = makeCard(title: loc.s("manager.title"), symbol: "square.stack.3d.up")
        libraryPathLabel.translatesAutoresizingMaskIntoConstraints = false
        let restoreButton = CapsuleButton(
            title: loc.s("prefs.snippets.restore"),
            symbol: "clock.arrow.circlepath",
            style: .secondary,
            target: self,
            action: #selector(restoreFromBackupClicked)
        )
        restoreBackupButton = restoreButton
        let ioButtons = AdaptiveButtonBar(
            buttons: [
                CapsuleButton(
                    title: loc.s("manager.import"),
                    symbol: "square.and.arrow.down",
                    style: .secondary,
                    target: self,
                    action: #selector(importLibrary(_:))
                ),
                CapsuleButton(
                    title: loc.s("manager.export"),
                    symbol: "square.and.arrow.up",
                    style: .primary,
                    target: self,
                    action: #selector(exportLibrary)
                ),
                restoreButton
            ],
            horizontalSpacing: 8,
            rowSpacing: 8
        )
        ioButtonsBar = ioButtons
        refreshRestoreButtonState()

        // Where the library lives. `SnippetStore.saveSnippetsAs` / `linkToSnippets` /
        // `stopSyncing` have always persisted the choice under `storeLocationPath` and been
        // read back by `resolveLocation` on launch — this row is the door to them. It belongs
        // beside the path label that already names the active location rather than in its own
        // card somewhere else.
        let locationNote = DevTypeTheme.makeLabel(
            loc.s("prefs.snippets.library.note"),
            style: .micro,
            color: DevTypeTheme.textTertiary,
            wrapping: true
        )
        locationNote.translatesAutoresizingMaskIntoConstraints = false
        let stopSyncButton = CapsuleButton(
            title: loc.s("prefs.snippets.library.stop"),
            symbol: "xmark.circle",
            style: .secondary,
            target: self,
            action: #selector(libraryStopSyncingClicked)
        )
        libraryStopSyncButton = stopSyncButton
        let migratePackageButton = CapsuleButton(
            title: loc.s("prefs.snippets.library.migratePackage"),
            symbol: "shippingbox",
            style: .secondary,
            target: self,
            action: #selector(libraryMigratePackageClicked)
        )
        migratePackageButton.isHidden = true
        libraryMigratePackageButton = migratePackageButton
        let convertLayoutButton = CapsuleButton(
            title: loc.s("prefs.snippets.library.convertToPerGroup"),
            symbol: "square.grid.2x2",
            style: .secondary,
            target: self,
            action: #selector(libraryConvertLayoutClicked)
        )
        convertLayoutButton.isHidden = true
        libraryConvertLayoutButton = convertLayoutButton
        let locationButtons = AdaptiveButtonBar(
            buttons: [
                CapsuleButton(
                    title: loc.s("prefs.snippets.library.move"),
                    symbol: "externaldrive",
                    style: .secondary,
                    target: self,
                    action: #selector(libraryMoveClicked)
                ),
                CapsuleButton(
                    title: loc.s("prefs.snippets.library.link"),
                    symbol: "link",
                    style: .secondary,
                    target: self,
                    action: #selector(libraryLinkClicked)
                ),
                migratePackageButton,
                convertLayoutButton,
                stopSyncButton
            ],
            horizontalSpacing: 8,
            rowSpacing: 8
        )
        locationButtonsBar = locationButtons

        stackInCard(libraryCard, views: [libraryPathLabel, ioButtons, restoreProgressRow, locationNote, locationButtons])

        let mountedCard = buildMountedFoldersCard()
        let remoteSubscriptionsCard = buildRemoteSubscriptionsCard()

        let repetitionCard = makeCard(title: loc.s("prefs.snippets.repetition.card"), symbol: "repeat")
        repetitionSwitch.state = TypedRepetitionPreferences.isActive ? .on : .off
        let repetitionRow = makeToggleRow(
            title: loc.s("prefs.repetition"),
            toggle: repetitionSwitch,
            action: #selector(repetitionChanged)
        )
        let repetitionHint = DevTypeTheme.makeLabel(
            loc.s("prefs.repetition.hint"),
            style: .micro,
            color: DevTypeTheme.textTertiary,
            wrapping: true
        )
        repetitionHint.translatesAutoresizingMaskIntoConstraints = false
        let forgetButton = CapsuleButton(
            title: loc.s("prefs.repetition.forget"),
            symbol: "trash",
            style: .destructive,
            target: self,
            action: #selector(repetitionForget)
        )
        stackInCard(repetitionCard, views: [repetitionRow, repetitionHint, forgetButton])

        // §1.9: `SnippetSearch.conflictingTriggers` was dead code. Surfacing the
        // store's `triggerConflicts()` is how the user learns that `:Hi` and `:hi`
        // both live on disk while only one can ever fire.
        let conflictCard = makeCard(title: loc.s("prefs.snippets.conflicts"), symbol: "exclamationmark.triangle.fill")
        triggerConflictPickerSwitch.state = EventTapEngine.isTriggerConflictPickerEnabled ? .on : .off
        let conflictPickerRow = makeToggleRow(
            title: loc.s("prefs.snippets.conflicts.picker"),
            toggle: triggerConflictPickerSwitch,
            action: #selector(triggerConflictPickerChanged)
        )
        let conflictPickerHint = DevTypeTheme.makeLabel(
            loc.s("prefs.snippets.conflicts.picker.hint"),
            style: .micro,
            color: DevTypeTheme.textTertiary,
            wrapping: true
        )
        conflictPickerHint.translatesAutoresizingMaskIntoConstraints = false
        conflictsLabel.translatesAutoresizingMaskIntoConstraints = false
        let rescan = CapsuleButton(
            title: loc.s("prefs.snippets.rescan"),
            symbol: "arrow.triangle.2.circlepath",
            style: .secondary,
            target: self,
            action: #selector(rescanConflicts)
        )
        let resolveButton = CapsuleButton(
            title: loc.s("stats.insight.conflicts.action"),
            symbol: "wrench.and.screwdriver",
            style: .primary,
            target: self,
            action: #selector(resolveConflictsClicked)
        )
        resolveButton.isHidden = true
        resolveButton.isEnabled = false
        resolveConflictsButton = resolveButton
        let conflictButtons = NSStackView(views: [rescan, resolveButton])
        conflictButtons.orientation = .horizontal
        conflictButtons.spacing = 8
        conflictButtons.translatesAutoresizingMaskIntoConstraints = false
        stackInCard(
            conflictCard,
            views: [conflictPickerRow, conflictPickerHint, conflictsLabel, conflictButtons]
        )

        let autocompleteCard = buildTriggerAutocompleteCard()

        stack.addArrangedSubview(libraryCard)
        stack.addArrangedSubview(mountedCard)
        stack.addArrangedSubview(remoteSubscriptionsCard)
        stack.addArrangedSubview(repetitionCard)
        stack.addArrangedSubview(autocompleteCard)
        stack.addArrangedSubview(conflictCard)
        pinWidth(of: [libraryCard, mountedCard, remoteSubscriptionsCard, repetitionCard, autocompleteCard, conflictCard], to: stack)
    }

    override func reload() {
        repetitionSwitch.state = TypedRepetitionPreferences.isActive ? .on : .off
        triggerConflictPickerSwitch.state = EventTapEngine.isTriggerConflictPickerEnabled ? .on : .off
        refreshTriggerAutocompleteCard()
        refreshScriptMacrosCard()
        refreshSecretProtectionControls()
        refreshSecretCount()
        refreshRetainedDeletedSecretsControls()
        refreshLibraryLocation()
        refreshMountedFoldersList()
        refreshRemoteSubscriptionsList()
        refreshTriggerConflicts(announceResult: false)
    }

    // MARK: - Shared & Subscribed Folders

    private var activeMountCoordinator: LibraryMountCoordinator {
        store.mountCoordinator ?? LibraryMountCoordinator.shared
    }

    private func buildMountedFoldersCard() -> NSView {
        let card = makeCard(title: loc.s("prefs.mounts.card"), symbol: "folder.badge.person.crop")
        let note = DevTypeTheme.makeLabel(
            loc.s("prefs.mounts.note"),
            style: .micro,
            color: DevTypeTheme.textTertiary,
            wrapping: true
        )
        note.translatesAutoresizingMaskIntoConstraints = false

        mountedFoldersListStack.orientation = .vertical
        mountedFoldersListStack.alignment = .leading
        mountedFoldersListStack.spacing = 10
        mountedFoldersListStack.translatesAutoresizingMaskIntoConstraints = false

        let mountButton = CapsuleButton(
            title: loc.s("prefs.mounts.add"),
            symbol: "folder.badge.plus",
            style: .primary,
            target: self,
            action: #selector(mountFolderClicked)
        )

        stackInCard(card, views: [note, mountedFoldersListStack, mountButton])
        refreshMountedFoldersList()
        return card
    }

    private func refreshMountedFoldersList() {
        mountRowActionTargets.removeAll()
        for subview in mountedFoldersListStack.arrangedSubviews {
            mountedFoldersListStack.removeArrangedSubview(subview)
            subview.removeFromSuperview()
        }

        let states = activeMountCoordinator.mountStates()
        if states.isEmpty {
            let emptyLabel = DevTypeTheme.makeLabel(
                loc.s("prefs.mounts.empty"),
                style: .micro,
                color: DevTypeTheme.textTertiary,
                wrapping: true
            )
            emptyLabel.translatesAutoresizingMaskIntoConstraints = false
            mountedFoldersListStack.addArrangedSubview(emptyLabel)
            return
        }

        for state in states {
            let rowView = makeMountedFolderRow(for: state)
            mountedFoldersListStack.addArrangedSubview(rowView)
            rowView.widthAnchor.constraint(equalTo: mountedFoldersListStack.widthAnchor).isActive = true
        }
    }

    private func makeMountedFolderRow(for state: MountedLibraryState) -> NSView {
        let record = state.record
        let container = ThemedSurfaceView(
            background: { DevTypeTheme.windowBackground },
            border: { DevTypeTheme.cardBorder },
            borderWidth: 1,
            cornerRadius: 8
        )
        container.translatesAutoresizingMaskIntoConstraints = false

        let rowStack = NSStackView()
        rowStack.orientation = .vertical
        rowStack.alignment = .leading
        rowStack.spacing = 6
        rowStack.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(rowStack)
        NSLayoutConstraint.activate([
            rowStack.topAnchor.constraint(equalTo: container.topAnchor, constant: 10),
            rowStack.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 10),
            rowStack.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -10),
            rowStack.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -10)
        ])

        let nameLabel = DevTypeTheme.makeLabel(
            record.displayName,
            style: .callout,
            weight: .semibold,
            color: record.isEnabled ? DevTypeTheme.textPrimary : DevTypeTheme.textTertiary
        )
        nameLabel.lineBreakMode = .byTruncatingTail

        let (statusText, statusTint) = mountStatusPresentation(for: state.status)
        let statusBadge = PillBadgeView(
            text: statusText,
            tint: statusTint,
            style: .micro,
            weight: .semibold
        )

        let enableTarget = MountRowActionTarget(mountID: record.id) { [weak self] id, sender in
            guard let self, let toggle = sender as? NSSwitch else { return }
            self.setMountEnabled(toggle.state == .on, for: id)
        }
        mountRowActionTargets.append(enableTarget)
        let enableSwitch = NSSwitch()
        enableSwitch.controlSize = .small
        enableSwitch.state = record.isEnabled ? .on : .off
        enableSwitch.target = enableTarget
        enableSwitch.action = #selector(MountRowActionTarget.invoke(_:))
        enableSwitch.setAccessibilityLabel(loc.s("prefs.mounts.enable.ax", record.displayName))

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let headerRow = NSStackView(views: [nameLabel, statusBadge, spacer, enableSwitch])
        headerRow.orientation = .horizontal
        headerRow.alignment = .centerY
        headerRow.spacing = 8
        headerRow.translatesAutoresizingMaskIntoConstraints = false
        rowStack.addArrangedSubview(headerRow)
        headerRow.widthAnchor.constraint(equalTo: rowStack.widthAnchor).isActive = true

        let pathLabel = DevTypeTheme.makeLabel(
            record.url.path,
            style: .micro,
            family: .monospaced,
            color: DevTypeTheme.textTertiary,
            wrapping: true
        )
        rowStack.addArrangedSubview(pathLabel)

        let detailText: String
        if let detail = state.status.statusDetail {
            detailText = detail
        } else {
            detailText = loc.s("prefs.mounts.counts", state.groupCount, state.snippetCount)
        }
        let detailLabel = DevTypeTheme.makeLabel(
            detailText,
            style: .micro,
            color: state.status.isHealthy ? DevTypeTheme.textSecondary : DevTypeTheme.statusOrange,
            wrapping: true
        )
        rowStack.addArrangedSubview(detailLabel)

        let modePopup = DevTypeTheme.makePopUpButton()
        modePopup.addItem(withTitle: loc.s("prefs.mounts.mode.readOnly"))
        modePopup.item(at: 0)?.tag = 0
        modePopup.addItem(withTitle: loc.s("prefs.mounts.mode.readWrite"))
        modePopup.item(at: 1)?.tag = 1
        modePopup.selectItem(withTag: record.accessMode == .readWrite ? 1 : 0)
        let modeTarget = MountRowActionTarget(mountID: record.id) { [weak self] id, sender in
            guard let self, let popup = sender as? NSPopUpButton else { return }
            let nextMode: MountedLibraryAccessMode = popup.selectedTag() == 1 ? .readWrite : .readOnly
            self.setMountAccessMode(nextMode, for: id)
        }
        mountRowActionTargets.append(modeTarget)
        modePopup.target = modeTarget
        modePopup.action = #selector(MountRowActionTarget.invoke(_:))

        let unmountTarget = MountRowActionTarget(mountID: record.id) { [weak self] id, _ in
            self?.unmountFolder(id: id)
        }
        mountRowActionTargets.append(unmountTarget)
        let unmountButton = CapsuleButton(
            title: loc.s("mount.action.unmount"),
            symbol: "eject",
            style: .destructive,
            target: unmountTarget,
            action: #selector(MountRowActionTarget.invoke(_:))
        )

        var controlViews: [NSView] = [modePopup]
        if record.isEnabled {
            if case .conflicted = state.status {
                let resolveTarget = MountRowActionTarget(mountID: record.id) { [weak self] _, _ in
                    self?.resolveMountedFolderConflicts(for: state)
                }
                mountRowActionTargets.append(resolveTarget)
                let resolveButton = CapsuleButton(
                    title: loc.s("prefs.mounts.resolveConflicts"),
                    symbol: "exclamationmark.triangle",
                    style: .primary,
                    target: resolveTarget,
                    action: #selector(MountRowActionTarget.invoke(_:))
                )
                controlViews.append(resolveButton)
            }
            if activeMountCoordinator.hasBackingStore(forMountID: record.id) {
                let restoreTarget = MountRowActionTarget(mountID: record.id) { [weak self] _, _ in
                    self?.restoreMountedFolderBackupClicked(for: state)
                }
                mountRowActionTargets.append(restoreTarget)
                let restoreButton = CapsuleButton(
                    title: loc.s("prefs.mounts.restoreBackup"),
                    symbol: "clock.arrow.circlepath",
                    style: .secondary,
                    target: restoreTarget,
                    action: #selector(MountRowActionTarget.invoke(_:))
                )
                controlViews.append(restoreButton)
            }
            if !state.status.isHealthy {
                let retryTarget = MountRowActionTarget(mountID: record.id) { [weak self] id, _ in
                    self?.activeMountCoordinator.reloadMount(id: id)
                }
                mountRowActionTargets.append(retryTarget)
                let retryButton = CapsuleButton(
                    title: loc.s("prefs.mounts.retry"),
                    symbol: "arrow.clockwise",
                    style: .secondary,
                    target: retryTarget,
                    action: #selector(MountRowActionTarget.invoke(_:))
                )
                controlViews.append(retryButton)
            }
        }
        controlViews.append(unmountButton)

        let controlsRow = AdaptiveButtonBar(buttons: controlViews)
        controlsRow.translatesAutoresizingMaskIntoConstraints = false
        rowStack.addArrangedSubview(controlsRow)
        controlsRow.widthAnchor.constraint(equalTo: rowStack.widthAnchor).isActive = true

        return container
    }

    private func mountStatusPresentation(for status: MountHealthStatus) -> (String, NSColor) {
        switch status {
        case .available:
            return (loc.s("mount.status.live"), DevTypeTheme.statusGreen)
        case .disabled:
            return (loc.s("mount.status.disabled"), DevTypeTheme.statusGray)
        case .unavailable:
            return (loc.s("mount.status.offline"), DevTypeTheme.statusOrange)
        case .corrupted, .conflicted:
            return (loc.s("mount.status.error"), DevTypeTheme.statusOrange)
        }
    }

    @objc private func mountFolderClicked() {
        let panel = NSOpenPanel()
        panel.title = loc.s("prefs.mounts.panel.title")
        panel.message = loc.s("prefs.mounts.panel.message")
        panel.prompt = loc.s("prefs.mounts.panel.prompt")
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [UTType.folder, UTType.json, UTType.package]

        let modePopup = DevTypeTheme.makePopUpButton()
        modePopup.addItem(withTitle: loc.s("prefs.mounts.mode.readOnly"))
        modePopup.item(at: 0)?.tag = 0
        modePopup.addItem(withTitle: loc.s("prefs.mounts.mode.readWrite"))
        modePopup.item(at: 1)?.tag = 1
        modePopup.selectItem(withTag: 0)

        let modeLabel = DevTypeTheme.makeLabel(
            loc.s("prefs.mounts.panel.modeLabel"),
            style: .callout,
            weight: .medium,
            color: DevTypeTheme.textPrimary
        )
        let accessory = NSStackView(views: [modeLabel, modePopup])
        accessory.orientation = .horizontal
        accessory.alignment = .centerY
        accessory.spacing = 8
        accessory.edgeInsets = NSEdgeInsets(top: 8, left: 12, bottom: 8, right: 12)
        panel.accessoryView = accessory

        let finish: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard let self, response == .OK, let url = panel.url else { return }
            let accessMode: MountedLibraryAccessMode = modePopup.selectedTag() == 1 ? .readWrite : .readOnly
            do {
                _ = try self.activeMountCoordinator.mount(url: url, accessMode: accessMode)
                self.refreshMountedFoldersList()
                self.rescanConflicts()
            } catch {
                DevTypeAlert.warn(
                    title: self.loc.s("prefs.mounts.panel.title"),
                    message: error.localizedDescription,
                    window: self.view.window
                )
            }
        }

        if let window = view.window {
            panel.beginSheetModal(for: window, completionHandler: finish)
        } else {
            finish(panel.runModal())
        }
    }

    private func setMountEnabled(_ enabled: Bool, for id: UUID) {
        do {
            try activeMountCoordinator.setEnabled(enabled, for: id)
            refreshMountedFoldersList()
            rescanConflicts()
        } catch {
            DevTypeAlert.warn(
                title: loc.s("prefs.mounts.card"),
                message: error.localizedDescription,
                window: view.window
            )
            refreshMountedFoldersList()
        }
    }

    private func setMountAccessMode(_ mode: MountedLibraryAccessMode, for id: UUID) {
        do {
            try activeMountCoordinator.setAccessMode(mode, for: id)
            refreshMountedFoldersList()
        } catch {
            DevTypeAlert.warn(
                title: loc.s("prefs.mounts.card"),
                message: error.localizedDescription,
                window: view.window
            )
            refreshMountedFoldersList()
        }
    }

    private func unmountFolder(id: UUID) {
        do {
            try activeMountCoordinator.unmount(id: id)
            refreshMountedFoldersList()
            rescanConflicts()
        } catch {
            DevTypeAlert.warn(
                title: loc.s("mount.unmount.title"),
                message: error.localizedDescription,
                window: view.window
            )
        }
    }

    private func resolveMountedFolderConflicts(for state: MountedLibraryState) {
        LibraryHealthPresenter.presentMountedConflicts(
            mountID: state.record.id,
            displayName: state.record.displayName,
            isReadOnly: state.record.accessMode.isReadOnly,
            window: view.window,
            mountCoordinator: activeMountCoordinator,
            onResolved: { [weak self] in
                self?.refreshMountedFoldersList()
                self?.rescanConflicts()
            }
        )
    }

    private func restoreMountedFolderBackupClicked(for state: MountedLibraryState) {
        let coordinator = activeMountCoordinator
        let mountID = state.record.id
        let displayName = state.record.displayName
        enumerateBackupsForRestore(
            enumerate: { coordinator.libraryBackups(forMountID: mountID) },
            onLoaded: { [weak self] backups in
                guard let self else { return }
                self.presentMountedRestoreChooser(
                    backups,
                    mountID: mountID,
                    displayName: displayName,
                    coordinator: coordinator
                )
            }
        )
    }

    @discardableResult
    func presentMountedRestoreChooser(
        _ backups: [SnippetStore.LibraryBackup],
        mountID: UUID,
        displayName: String,
        coordinator: LibraryMountCoordinator? = nil,
        onConfirmBackup: ((SnippetStore.LibraryBackup) -> Void)? = nil,
        onRevealBackups: ((URL) -> Void)? = nil
    ) -> BackupRestoreChooserSheet? {
        let resolvedCoordinator = coordinator ?? activeMountCoordinator
        return presentRestoreChooser(
            backups,
            title: loc.s("prefs.mounts.restore.title", displayName),
            backupDirectory: resolvedCoordinator.backupDirectory(forMountID: mountID),
            onConfirmBackup: onConfirmBackup ?? { [weak self] backup in
                self?.previewAndRestoreMountedBackup(
                    backup,
                    mountID: mountID,
                    displayName: displayName,
                    coordinator: resolvedCoordinator
                )
            },
            onRevealBackups: onRevealBackups
        )
    }

    private func previewAndRestoreMountedBackup(
        _ backup: SnippetStore.LibraryBackup,
        mountID: UUID,
        displayName: String,
        coordinator: LibraryMountCoordinator
    ) {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let diffResult = coordinator.previewBackupRestoreDiff(forMountID: mountID, fromBackup: backup.url)
            DispatchQueue.main.async {
                guard let self else { return }
                switch diffResult {
                case .success(let diff):
                    LibraryDiffReviewSheet.present(
                        from: self.view.window,
                        mode: .backupRestore(backup: backup),
                        diff: diff,
                        targetDisplayName: displayName
                    ) { [weak self] action in
                        guard let self else { return }
                        switch action {
                        case .restore:
                            self.confirmWritableAndRestoreMountedBackup(
                                backup,
                                snippetIDs: nil,
                                mountID: mountID,
                                displayName: displayName,
                                coordinator: coordinator
                            )
                        case .restoreSelected(let snippetIDs):
                            self.confirmWritableAndRestoreMountedBackup(
                                backup,
                                snippetIDs: snippetIDs,
                                mountID: mountID,
                                displayName: displayName,
                                coordinator: coordinator
                            )
                        case .keepLocal, .keepRemote, .merge, .resolveSelective, .cancel:
                            return
                        }
                    }
                case .failure(let error):
                    DevTypeAlert.warn(
                        title: self.loc.s("prefs.snippets.restore.failed.title"),
                        message: error.localizedDescription,
                        window: self.view.window
                    )
                }
            }
        }
    }

    private func confirmWritableAndRestoreMountedBackup(
        _ backup: SnippetStore.LibraryBackup,
        snippetIDs: Set<UUID>?,
        mountID: UUID,
        displayName: String,
        coordinator: LibraryMountCoordinator
    ) {
        let isReadOnly = coordinator.mountStates()
            .first(where: { $0.record.id == mountID })?
            .record.accessMode.isReadOnly ?? false
        guard isReadOnly else {
            executeMountedBackupRestore(
                backup,
                snippetIDs: snippetIDs,
                mountID: mountID,
                coordinator: coordinator
            )
            return
        }
        DevTypeAlert.present(
            title: loc.s("mount.readOnly.restorePrompt.title"),
            message: loc.s("mount.readOnly.restorePrompt.message", displayName),
            style: .warning,
            buttons: [
                loc.s("mount.readOnly.restorePrompt.action"),
                loc.s("common.cancel")
            ],
            window: view.window
        ) { [weak self] index in
            guard let self, index == 0 else { return }
            do {
                try coordinator.setAccessMode(.readWrite, for: mountID)
                self.refreshMountedFoldersList()
                self.executeMountedBackupRestore(
                    backup,
                    snippetIDs: snippetIDs,
                    mountID: mountID,
                    coordinator: coordinator
                )
            } catch {
                DevTypeAlert.warn(
                    title: self.loc.s("mount.readOnly.restorePrompt.title"),
                    message: error.localizedDescription,
                    window: self.view.window
                )
            }
        }
    }

    private func executeMountedBackupRestore(
        _ backup: SnippetStore.LibraryBackup,
        snippetIDs: Set<UUID>?,
        mountID: UUID,
        coordinator: LibraryMountCoordinator
    ) {
        performBackupRestore(backup) {
            if let snippetIDs {
                return coordinator.restoreSnippets(
                    forMountID: mountID,
                    fromBackup: backup.url,
                    snippetIDs: snippetIDs
                )
            }
            return coordinator.restoreLibrary(forMountID: mountID, fromBackup: backup.url)
        }
    }

    // MARK: - URL Subscriptions

    private var activeRemoteSubscriptionManager: RemoteSubscriptionManager {
        store.remoteSubscriptionManager ?? RemoteSubscriptionManager.shared
    }

    private func buildRemoteSubscriptionsCard() -> NSView {
        let card = makeCard(title: loc.s("prefs.subscriptions.card"), symbol: "globe")
        let note = DevTypeTheme.makeLabel(
            loc.s("prefs.subscriptions.note"),
            style: .micro,
            color: DevTypeTheme.textTertiary,
            wrapping: true
        )
        note.translatesAutoresizingMaskIntoConstraints = false

        remoteSubscriptionsListStack.orientation = .vertical
        remoteSubscriptionsListStack.alignment = .leading
        remoteSubscriptionsListStack.spacing = 10
        remoteSubscriptionsListStack.translatesAutoresizingMaskIntoConstraints = false

        let addURLButton = CapsuleButton(
            title: loc.s("prefs.subscriptions.add"),
            symbol: "plus.circle",
            style: .primary,
            target: self,
            action: #selector(addSubscriptionURLClicked)
        )
        let refreshAllButton = CapsuleButton(
            title: loc.s("prefs.subscriptions.refreshAll"),
            symbol: "arrow.clockwise",
            style: .secondary,
            target: self,
            action: #selector(refreshAllSubscriptionsClicked)
        )
        refreshAllSubscriptionsButton = refreshAllButton

        let actionsRow = NSStackView(views: [addURLButton, refreshAllButton])
        actionsRow.orientation = .horizontal
        actionsRow.alignment = .centerY
        actionsRow.spacing = 8
        actionsRow.translatesAutoresizingMaskIntoConstraints = false

        stackInCard(card, views: [note, remoteSubscriptionsListStack, actionsRow])
        refreshRemoteSubscriptionsList()
        return card
    }

    private func refreshRemoteSubscriptionsList() {
        subscriptionRowActionTargets.removeAll()
        for subview in remoteSubscriptionsListStack.arrangedSubviews {
            remoteSubscriptionsListStack.removeArrangedSubview(subview)
            subview.removeFromSuperview()
        }

        let states = activeRemoteSubscriptionManager.subscriptionStates()
        refreshAllSubscriptionsButton?.isHidden = states.isEmpty

        if states.isEmpty {
            let emptyLabel = DevTypeTheme.makeLabel(
                loc.s("prefs.subscriptions.empty"),
                style: .micro,
                color: DevTypeTheme.textTertiary,
                wrapping: true
            )
            emptyLabel.translatesAutoresizingMaskIntoConstraints = false
            remoteSubscriptionsListStack.addArrangedSubview(emptyLabel)
            return
        }

        for state in states {
            let rowView = makeRemoteSubscriptionRow(for: state)
            remoteSubscriptionsListStack.addArrangedSubview(rowView)
            rowView.widthAnchor.constraint(equalTo: remoteSubscriptionsListStack.widthAnchor).isActive = true
        }
    }

    private func makeRemoteSubscriptionRow(for state: RemoteSubscriptionState) -> NSView {
        let record = state.record
        let container = ThemedSurfaceView(
            background: { DevTypeTheme.windowBackground },
            border: { DevTypeTheme.cardBorder },
            borderWidth: 1,
            cornerRadius: 8
        )
        container.translatesAutoresizingMaskIntoConstraints = false

        let rowStack = NSStackView()
        rowStack.orientation = .vertical
        rowStack.alignment = .leading
        rowStack.spacing = 6
        rowStack.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(rowStack)
        NSLayoutConstraint.activate([
            rowStack.topAnchor.constraint(equalTo: container.topAnchor, constant: 10),
            rowStack.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 10),
            rowStack.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -10),
            rowStack.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -10)
        ])

        let nameLabel = DevTypeTheme.makeLabel(
            record.displayName,
            style: .callout,
            weight: .semibold,
            color: record.isEnabled ? DevTypeTheme.textPrimary : DevTypeTheme.textTertiary
        )
        nameLabel.lineBreakMode = .byTruncatingTail

        var headerViews: [NSView] = [nameLabel]
        if let sourceKind = record.sourceKind {
            let formatBadge = PillBadgeView(
                text: sourceKind.displayLabel,
                tint: DevTypeTheme.accent,
                style: .micro,
                weight: .semibold
            )
            headerViews.append(formatBadge)
        }

        let (statusText, statusTint) = subscriptionStatusPresentation(for: state)
        let statusBadge = PillBadgeView(
            text: statusText,
            tint: statusTint,
            style: .micro,
            weight: .semibold
        )
        headerViews.append(statusBadge)

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        headerViews.append(spacer)

        let enableTarget = MountRowActionTarget(mountID: record.id) { [weak self] id, sender in
            guard let self, let toggle = sender as? NSSwitch else { return }
            self.setSubscriptionEnabled(toggle.state == .on, for: id)
        }
        subscriptionRowActionTargets.append(enableTarget)
        let enableSwitch = NSSwitch()
        enableSwitch.controlSize = .small
        enableSwitch.state = record.isEnabled ? .on : .off
        enableSwitch.target = enableTarget
        enableSwitch.action = #selector(MountRowActionTarget.invoke(_:))
        enableSwitch.setAccessibilityLabel(loc.s("prefs.subscriptions.enable.ax", record.displayName))
        headerViews.append(enableSwitch)

        let headerRow = NSStackView(views: headerViews)
        headerRow.orientation = .horizontal
        headerRow.alignment = .centerY
        headerRow.spacing = 8
        headerRow.translatesAutoresizingMaskIntoConstraints = false
        rowStack.addArrangedSubview(headerRow)
        headerRow.widthAnchor.constraint(equalTo: rowStack.widthAnchor).isActive = true

        let urlLabel = DevTypeTheme.makeLabel(
            record.urlString,
            style: .micro,
            family: .monospaced,
            color: DevTypeTheme.textTertiary,
            wrapping: true
        )
        rowStack.addArrangedSubview(urlLabel)

        let detailText: String
        let detailColor: NSColor
        if let errorText = record.lastError, !errorText.isEmpty {
            if state.hasCachedSnapshot {
                detailText = loc.s("prefs.subscriptions.errorWithCache", errorText)
            } else {
                detailText = errorText
            }
            detailColor = DevTypeTheme.statusOrange
        } else {
            detailText = loc.s("prefs.mounts.counts", state.groupCount, state.snippetCount)
            detailColor = DevTypeTheme.textSecondary
        }
        let detailLabel = DevTypeTheme.makeLabel(
            detailText,
            style: .micro,
            color: detailColor,
            wrapping: true
        )
        rowStack.addArrangedSubview(detailLabel)

        let intervalPopup = DevTypeTheme.makePopUpButton()
        let intervals = RemoteSubscriptionRefreshInterval.allCases
        for (index, interval) in intervals.enumerated() {
            intervalPopup.addItem(withTitle: loc.s(interval.localizationKey))
            intervalPopup.item(at: index)?.tag = index
        }
        if let selectedIndex = intervals.firstIndex(of: record.refreshInterval) {
            intervalPopup.selectItem(withTag: selectedIndex)
        }
        let intervalTarget = MountRowActionTarget(mountID: record.id) { [weak self] id, sender in
            guard let self, let popup = sender as? NSPopUpButton else { return }
            let idx = popup.selectedTag()
            guard intervals.indices.contains(idx) else { return }
            self.setSubscriptionRefreshInterval(intervals[idx], for: id)
        }
        subscriptionRowActionTargets.append(intervalTarget)
        intervalPopup.target = intervalTarget
        intervalPopup.action = #selector(MountRowActionTarget.invoke(_:))

        let refreshTarget = MountRowActionTarget(mountID: record.id) { [weak self] id, _ in
            self?.refreshSubscription(id: id)
        }
        subscriptionRowActionTargets.append(refreshTarget)
        let refreshButton = CapsuleButton(
            title: loc.s("prefs.subscriptions.refreshNow"),
            symbol: "arrow.clockwise",
            style: .secondary,
            target: refreshTarget,
            action: #selector(MountRowActionTarget.invoke(_:))
        )
        refreshButton.isEnabled = !state.isRefreshing

        let unsubscribeTarget = MountRowActionTarget(mountID: record.id) { [weak self] id, _ in
            self?.unsubscribeRemote(id: id)
        }
        subscriptionRowActionTargets.append(unsubscribeTarget)
        let unsubscribeButton = CapsuleButton(
            title: loc.s("prefs.subscriptions.unsubscribe"),
            symbol: "trash",
            style: .destructive,
            target: unsubscribeTarget,
            action: #selector(MountRowActionTarget.invoke(_:))
        )

        let controlsRow = NSStackView(views: [intervalPopup, refreshButton, unsubscribeButton])
        controlsRow.orientation = .horizontal
        controlsRow.alignment = .centerY
        controlsRow.spacing = 8
        controlsRow.translatesAutoresizingMaskIntoConstraints = false
        rowStack.addArrangedSubview(controlsRow)

        return container
    }

    private func subscriptionStatusPresentation(for state: RemoteSubscriptionState) -> (String, NSColor) {
        if state.isRefreshing {
            return (loc.s("prefs.subscriptions.status.syncing"), DevTypeTheme.accent)
        }
        if !state.record.isEnabled {
            return (loc.s("mount.status.disabled"), DevTypeTheme.statusGray)
        }
        switch state.record.syncStatus {
        case .synced, .notModified:
            return (loc.s("mount.status.live"), DevTypeTheme.statusGreen)
        case .pending:
            return (loc.s("prefs.subscriptions.status.syncing"), DevTypeTheme.accent)
        case .failed:
            return (loc.s("mount.status.error"), DevTypeTheme.statusOrange)
        }
    }

    @objc private func addSubscriptionURLClicked() {
        let alert = NSAlert()
        alert.messageText = loc.s("prefs.subscriptions.add.title")
        alert.informativeText = loc.s("prefs.subscriptions.add.message")
        alert.addButton(withTitle: loc.s("prefs.subscriptions.add.confirm"))
        alert.addButton(withTitle: loc.s("common.cancel"))

        let urlField = NSTextField()
        urlField.placeholderString = "https://example.com/snippets.json"
        urlField.translatesAutoresizingMaskIntoConstraints = false

        let nameField = NSTextField()
        nameField.placeholderString = loc.s("prefs.subscriptions.add.namePlaceholder")
        nameField.translatesAutoresizingMaskIntoConstraints = false

        let intervals = RemoteSubscriptionRefreshInterval.allCases
        let intervalPopup = DevTypeTheme.makePopUpButton()
        for (index, interval) in intervals.enumerated() {
            intervalPopup.addItem(withTitle: loc.s(interval.localizationKey))
            intervalPopup.item(at: index)?.tag = index
        }
        if let dailyIndex = intervals.firstIndex(of: .daily) {
            intervalPopup.selectItem(withTag: dailyIndex)
        }

        let urlLabel = DevTypeTheme.makeLabel(
            loc.s("prefs.subscriptions.add.urlLabel"),
            style: .caption2,
            weight: .medium,
            color: DevTypeTheme.textPrimary
        )
        let nameLabel = DevTypeTheme.makeLabel(
            loc.s("prefs.subscriptions.add.nameLabel"),
            style: .caption2,
            weight: .medium,
            color: DevTypeTheme.textPrimary
        )
        let intervalLabel = DevTypeTheme.makeLabel(
            loc.s("prefs.subscriptions.add.intervalLabel"),
            style: .caption2,
            weight: .medium,
            color: DevTypeTheme.textPrimary
        )

        let accessory = NSStackView(views: [
            urlLabel,
            urlField,
            nameLabel,
            nameField,
            intervalLabel,
            intervalPopup
        ])
        accessory.orientation = .vertical
        accessory.alignment = .leading
        accessory.spacing = 6
        accessory.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            accessory.widthAnchor.constraint(equalToConstant: 360),
            urlField.widthAnchor.constraint(equalTo: accessory.widthAnchor),
            nameField.widthAnchor.constraint(equalTo: accessory.widthAnchor)
        ])
        accessory.layoutSubtreeIfNeeded()
        accessory.frame = NSRect(origin: .zero, size: accessory.fittingSize)
        alert.accessoryView = accessory

        let finish: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard let self, response == .alertFirstButtonReturn else { return }
            let rawURL = urlField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            let rawName = nameField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            let idx = intervalPopup.selectedTag()
            let interval = intervals.indices.contains(idx) ? intervals[idx] : .daily

            if case .failure(let error) = RemoteSubscriptionURLValidator.validate(rawURL) {
                DevTypeAlert.warn(
                    title: self.loc.s("prefs.subscriptions.add.title"),
                    message: error.localizedDescription,
                    window: self.view.window
                )
                return
            }

            Task { @MainActor in
                do {
                    _ = try await self.activeRemoteSubscriptionManager.subscribe(
                        urlString: rawURL,
                        displayName: rawName.isEmpty ? nil : rawName,
                        refreshInterval: interval
                    )
                    self.refreshRemoteSubscriptionsList()
                    self.rescanConflicts()
                } catch {
                    DevTypeAlert.warn(
                        title: self.loc.s("prefs.subscriptions.add.title"),
                        message: error.localizedDescription,
                        window: self.view.window
                    )
                }
            }
        }

        if let window = view.window {
            alert.beginSheetModal(for: window, completionHandler: finish)
        } else {
            finish(alert.runModal())
        }
    }

    @objc private func refreshAllSubscriptionsClicked() {
        Task { @MainActor in
            await self.activeRemoteSubscriptionManager.refreshAllEnabled()
            self.refreshRemoteSubscriptionsList()
            self.rescanConflicts()
        }
    }

    private func refreshSubscription(id: UUID) {
        Task { @MainActor in
            _ = await self.activeRemoteSubscriptionManager.refresh(id: id)
            self.refreshRemoteSubscriptionsList()
            self.rescanConflicts()
        }
    }

    private func setSubscriptionEnabled(_ enabled: Bool, for id: UUID) {
        do {
            try activeRemoteSubscriptionManager.setEnabled(enabled, for: id)
            refreshRemoteSubscriptionsList()
            rescanConflicts()
        } catch {
            DevTypeAlert.warn(
                title: loc.s("prefs.subscriptions.card"),
                message: error.localizedDescription,
                window: view.window
            )
            refreshRemoteSubscriptionsList()
        }
    }

    private func setSubscriptionRefreshInterval(_ interval: RemoteSubscriptionRefreshInterval, for id: UUID) {
        do {
            try activeRemoteSubscriptionManager.setRefreshInterval(interval, for: id)
            refreshRemoteSubscriptionsList()
        } catch {
            DevTypeAlert.warn(
                title: loc.s("prefs.subscriptions.card"),
                message: error.localizedDescription,
                window: view.window
            )
            refreshRemoteSubscriptionsList()
        }
    }

    private func unsubscribeRemote(id: UUID) {
        do {
            try activeRemoteSubscriptionManager.unsubscribe(id: id)
            refreshRemoteSubscriptionsList()
            rescanConflicts()
        } catch {
            DevTypeAlert.warn(
                title: loc.s("prefs.subscriptions.card"),
                message: error.localizedDescription,
                window: view.window
            )
        }
    }

    /// Touch ID gate for secrets, on the tab that owns snippets.
    ///
    /// The note under the switch says what the check is *worth*, not just what it does. A security
    /// control whose limits are not stated invites the user to rely on it for more than it covers.
    private func buildSecretsCard(into stack: NSStackView) {
        let availability = biometricGate.availability()
        let card = makeCard(title: loc.s("prefs.secrets.card"), symbol: "key.fill")

        let manageButton = CapsuleButton(
            title: loc.s("prefs.secrets.manage"),
            symbol: "key.fill",
            style: .secondary,
            target: self,
            action: #selector(manageSecretsClicked)
        )
        manageSecretsButton = manageButton
        secretCountLabel.translatesAutoresizingMaskIntoConstraints = false
        let manageRow = AdaptiveFlowRow(views: [manageButton, secretCountLabel])
        manageSecretsRow = manageRow

        let row = makeToggleRow(
            title: SecretProtectionCopy.requirementTitle(for: availability, loc: loc),
            toggle: requireBiometrySwitch,
            action: #selector(requireBiometryChanged)
        )
        requireBiometryTitleLabel = row.subviews.compactMap { $0 as? NSTextField }.first
        secretProtectionNoteLabel.translatesAutoresizingMaskIntoConstraints = false
        secretSetupHintLabel.translatesAutoresizingMaskIntoConstraints = false
        secretSetupHintLabel.isHidden = true
        let hintButton = CapsuleButton(
            title: loc.s("secret.setupHint.openSettings"),
            symbol: "gear",
            style: .secondary,
            target: self,
            action: #selector(openLoginPasswordSettingsClicked)
        )
        hintButton.isHidden = true
        secretSetupHintButton = hintButton

        let askEveryTimeRow = makeToggleRow(
            title: loc.s("prefs.secrets.askEveryTime"),
            toggle: askEveryTimeSwitch,
            action: #selector(askEveryTimeChanged)
        )
        askEveryTimeSwitch.setAccessibilityHelp(
            loc.s("prefs.secrets.askEveryTime.help", "\(Int(BiometricGate.reuseWindow))")
        )

        clipboardClearPopup.removeAllItems()
        for seconds in SecretPreferences.allowedClipboardClearSeconds {
            clipboardClearPopup.addItem(withTitle: loc.s("prefs.secrets.clipboardClear.seconds", "\(seconds)"))
            clipboardClearPopup.lastItem?.representedObject = seconds
        }
        clipboardClearPopup.target = self
        clipboardClearPopup.action = #selector(clipboardClearChanged)
        clipboardClearPopup.setAccessibilityLabel(loc.s("prefs.secrets.clipboardClear"))
        let clipboardClearRow = makeLabeledControlRow(
            title: loc.s("prefs.secrets.clipboardClear"),
            control: clipboardClearPopup
        )

        let scope = DevTypeTheme.makeLabel(
            loc.s("prefs.secrets.note.scope"),
            style: .micro,
            color: DevTypeTheme.textTertiary,
            wrapping: true
        )
        scope.translatesAutoresizingMaskIntoConstraints = false

        let syncRow = makeToggleRow(
            title: loc.s("secrets.syncVault.toggle"),
            toggle: secretSyncVaultSwitch,
            action: #selector(secretSyncVaultToggled)
        )
        secretSyncVaultNoteLabel.translatesAutoresizingMaskIntoConstraints = false
        let unlockButton = CapsuleButton(
            title: loc.s("secrets.syncVault.unlockButton"),
            symbol: "lock.open",
            style: .secondary,
            target: self,
            action: #selector(secretSyncVaultUnlockClicked)
        )
        unlockButton.isHidden = true
        secretSyncVaultUnlockButton = unlockButton
        let changePassphraseButton = CapsuleButton(
            title: loc.s("secrets.syncVault.changePassphrase.button"),
            symbol: "key",
            style: .secondary,
            target: self,
            action: #selector(changeSyncPassphraseClicked)
        )
        changePassphraseButton.isHidden = true
        changeSyncPassphraseButton = changePassphraseButton
        // Sync needs a library package, and the card above that makes one is easy to miss.
        let moveLibraryButton = CapsuleButton(
            title: loc.s("prefs.snippets.library.move"),
            symbol: "externaldrive",
            style: .secondary,
            target: self,
            action: #selector(libraryMoveClicked)
        )
        moveLibraryButton.isHidden = true
        moveLibraryForSyncButton = moveLibraryButton
        let syncButtonsBar = AdaptiveButtonBar(buttons: [unlockButton, changePassphraseButton, moveLibraryButton])
        syncButtonsBar.translatesAutoresizingMaskIntoConstraints = false
        secretSyncButtonsBar = syncButtonsBar
        secretBackupStatusLabel.translatesAutoresizingMaskIntoConstraints = false

        vaultOperationSpinner.style = .spinning
        vaultOperationSpinner.controlSize = .small
        vaultOperationSpinner.isDisplayedWhenStopped = false
        vaultOperationSpinner.translatesAutoresizingMaskIntoConstraints = false
        vaultOperationSpinner.isHidden = true
        vaultOperationSpinner.setAccessibilityLabel(
            SecretVaultOperationCoordinator.State.idle.accessibilityStatus.spinnerLabel(loc: loc)
        )

        vaultOperationStatusLabel.translatesAutoresizingMaskIntoConstraints = false
        vaultBusyRow.orientation = .horizontal
        vaultBusyRow.alignment = .centerY
        vaultBusyRow.spacing = 6
        vaultBusyRow.translatesAutoresizingMaskIntoConstraints = false
        vaultBusyRow.addArrangedSubview(vaultOperationSpinner)
        vaultBusyRow.addArrangedSubview(vaultOperationStatusLabel)
        vaultBusyRow.isHidden = true

        retainedDeletedSecretsLabel.translatesAutoresizingMaskIntoConstraints = false
        let eraseButton = CapsuleButton(
            title: loc.s("prefs.secrets.eraseDeleted.button"),
            symbol: "trash",
            style: .destructive,
            target: self,
            action: #selector(eraseDeletedSecretsClicked)
        )
        eraseButton.isEnabled = false
        eraseDeletedSecretsButton = eraseButton

        stackInCard(
            card,
            views: [
                manageRow,
                row,
                secretProtectionNoteLabel,
                secretSetupHintLabel,
                hintButton,
                askEveryTimeRow,
                clipboardClearRow,
                scope,
                syncRow,
                secretSyncVaultNoteLabel,
                syncButtonsBar,
                secretBackupStatusLabel,
                vaultBusyRow,
                retainedDeletedSecretsLabel,
                eraseButton
            ]
        )
        stack.addArrangedSubview(card)
        pinWidth(of: [card], to: stack)
        refreshSecretProtectionControls()
        refreshSecretCount()
        refreshSecretSyncControls()
        applyVaultOperationState(vaultCoordinator.state)
        refreshRetainedDeletedSecretsControls()
    }

    func refreshSecretsCard() {
        refreshSecretProtectionControls()
        refreshSecretCount()
        refreshSecretSyncControls()
        refreshRetainedDeletedSecretsControls()
    }

    /// Everything that depends on what this Mac can ask for, and on the settings in force.
    private func refreshSecretProtectionControls() {
        let availability = biometricGate.availability()
        let required = SecretPreferences.requireBiometry(defaults: defaults, availability: availability)
        let settled = !vaultCoordinator.isBusy && !isChangingSecretSetting

        let title = SecretProtectionCopy.requirementTitle(for: availability, loc: loc)
        requireBiometryTitleLabel?.stringValue = title
        requireBiometrySwitch.setAccessibilityLabel(title)
        requireBiometrySwitch.state = required ? .on : .off
        requireBiometrySwitch.isEnabled = availability.canGate && settled
        secretProtectionNoteLabel.stringValue = SecretProtectionCopy.detail(
            for: availability,
            defaults: defaults,
            loc: loc
        )

        let hint = biometricGate.setupHint()
        let hintText = SecretProtectionCopy.setupHint(hint, loc: loc)
        secretSetupHintLabel.stringValue = hintText ?? ""
        secretSetupHintLabel.isHidden = hintText == nil
        secretSetupHintButton?.isHidden = !hint.opensSystemSettings

        askEveryTimeSwitch.state = SecretPreferences.asksEveryTime(defaults: defaults) ? .on : .off
        askEveryTimeSwitch.isEnabled = required && settled
        let clearSeconds = SecretPreferences.clipboardClearSeconds(defaults: defaults)
        if let index = SecretPreferences.allowedClipboardClearSeconds.firstIndex(of: clearSeconds) {
            clipboardClearPopup.selectItem(at: index)
        }
        clipboardClearPopup.isEnabled = settled
    }

    private func refreshSecretCount() {
        let count = store.loadSecrets().count
        secretCountLabel.stringValue = count == 0
            ? loc.s("prefs.secrets.count.none")
            : loc.p("prefs.secrets.count", count: count, "\(count)")
        manageSecretsRow?.invalidateLayout()
    }

    @objc private func manageSecretsClicked() {
        openSecretManager()
    }

    @objc private func openLoginPasswordSettingsClicked() {
        settingsOpener.open(.touchID)
    }

    @objc private func askEveryTimeChanged() {
        beginSecretSettingChange { gate, defaults, completion in
            SecretPreferences.requestAsksEveryTime(
                self.askEveryTimeSwitch.state == .on,
                defaults: defaults,
                gate: gate,
                completion: completion
            )
        }
    }

    @objc private func clipboardClearChanged() {
        beginSecretSettingChange { gate, defaults, completion in
            guard let seconds = self.clipboardClearPopup.selectedItem?.representedObject as? Int else {
                return completion(.cancelled)
            }
            SecretPreferences.requestClipboardClearSeconds(
                seconds,
                defaults: defaults,
                gate: gate,
                completion: completion
            )
        }
    }

    /// Runs one change at a time and then shows what is in force, so a declined check springs the
    /// control back instead of leaving it on the value the user asked for.
    private func beginSecretSettingChange(
        _ request: (BiometricGate, UserDefaults, @escaping (BiometricGate.Outcome) -> Void) -> Void
    ) {
        guard !vaultCoordinator.isBusy, !isChangingSecretSetting else {
            refreshSecretProtectionControls()
            return
        }
        isChangingSecretSetting = true
        request(biometricGate, defaults) { [weak self] outcome in
            guard let self else { return }
            self.isChangingSecretSetting = false
            self.refreshSecretProtectionControls()
            if case .failed(let reason) = outcome {
                DevTypeAlert.warn(
                    title: self.loc.s("prefs.secrets.changeFailed.title"),
                    message: reason,
                    window: self.view.window
                )
            }
        }
        // Still waiting for an answer: hold the controls where the user put them, but inactive.
        if isChangingSecretSetting {
            requireBiometrySwitch.isEnabled = false
            askEveryTimeSwitch.isEnabled = false
            clipboardClearPopup.isEnabled = false
        }
    }

    func refreshRetainedDeletedSecretsControls() {
        let store = self.store
        store.backupRetainedDeletedSecretCountAsync { [weak self] count in
            guard let self else { return }
            self.applyRetainedDeletedSecretsCount(count)
        }
    }

    func applyRetainedDeletedSecretsCount(_ count: Int) {
        retainedDeletedSecretsCount = max(0, count)
        if retainedDeletedSecretsCount > 0 {
            retainedDeletedSecretsLabel.stringValue = loc.s(
                "prefs.secrets.eraseDeleted.count",
                retainedDeletedSecretsCount
            )
        } else {
            retainedDeletedSecretsLabel.stringValue = loc.s("prefs.secrets.eraseDeleted.none")
        }
        eraseDeletedSecretsButton?.isEnabled = retainedDeletedSecretsCount > 0 && !isErasingDeletedSecrets
    }

    @objc private func eraseDeletedSecretsClicked() {
        guard !isErasingDeletedSecrets, retainedDeletedSecretsCount > 0 else { return }
        let count = retainedDeletedSecretsCount
        DevTypeAlert.confirm(
            title: loc.s("prefs.secrets.eraseDeleted.confirm.title"),
            message: loc.s("prefs.secrets.eraseDeleted.confirm.message", count),
            confirmTitle: loc.s("prefs.secrets.eraseDeleted.confirm.action"),
            destructive: true,
            window: view.window
        ) { [weak self] in
            guard let self else { return }
            self.isErasingDeletedSecrets = true
            self.eraseDeletedSecretsButton?.isEnabled = false
            self.store.eraseBackupRetainedDeletedSecretsAsync { [weak self] summary in
                guard let self else { return }
                self.isErasingDeletedSecrets = false
                self.refreshRetainedDeletedSecretsControls()
                if summary.pending > 0 {
                    DevTypeAlert.warn(
                        title: self.loc.s("prefs.secrets.eraseDeleted.done.title"),
                        message: self.loc.s("prefs.secrets.eraseDeleted.done.partial", summary.removed, summary.pending),
                        window: self.view.window
                    )
                } else {
                    DevTypeAlert.info(
                        title: self.loc.s("prefs.secrets.eraseDeleted.done.title"),
                        message: self.loc.s("prefs.secrets.eraseDeleted.done.body", summary.removed),
                        window: self.view.window
                    )
                }
            }
        }
    }

    private func applyVaultOperationState(_ state: SecretVaultOperationCoordinator.State) {
        let busy = state != .idle
        let spinnerLabel = state.accessibilityStatus.spinnerLabel(loc: loc)
        vaultOperationSpinner.setAccessibilityLabel(spinnerLabel)
        vaultOperationSpinner.isHidden = !busy
        vaultOperationSpinner.dtBindIndeterminateProgress(isRunning: busy)
        vaultOperationStatusLabel.stringValue = busy ? spinnerLabel : ""
        vaultBusyRow.isHidden = !busy

        if busy, let window = view.window {
            let disablingControls: [NSView] = [
                requireBiometrySwitch,
                askEveryTimeSwitch,
                clipboardClearPopup,
                secretSyncVaultSwitch,
                secretSyncVaultUnlockButton,
                changeSyncPassphraseButton
            ].compactMap { $0 }
            if let captured = ModalSheetPresenter.captureFirstResponder(from: window) as? NSView,
               disablingControls.contains(where: { captured === $0 || captured.isDescendant(of: $0) }) {
                if preBusyVaultFirstResponder == nil {
                    preBusyVaultFirstResponder = captured
                }
                _ = window.makeFirstResponder(nil)
            }
        }

        let availability = biometricGate.availability()
        requireBiometrySwitch.isEnabled = availability.canGate && !busy && !isChangingSecretSetting
        askEveryTimeSwitch.isEnabled = requireBiometrySwitch.isEnabled
            && SecretPreferences.requireBiometry(defaults: defaults, availability: availability)
        clipboardClearPopup.isEnabled = !busy && !isChangingSecretSetting
        // Availability only: the switch keeps the position the user just chose until the
        // operation ends and its completion shows what is in force.
        applySecretSyncAvailability(secretSyncPresentation())
        if !busy { refreshSecretBackupStatus() }

        if !busy, let savedResponder = preBusyVaultFirstResponder {
            preBusyVaultFirstResponder = nil
            restoreVaultFocusIfUnmoved(savedResponder)
        }
    }

    private func restoreVaultFocusIfUnmoved(_ responder: NSResponder) {
        guard let window = view.window else { return }
        guard window.attachedSheet == nil else { return }
        guard window.firstResponder == nil || window.firstResponder === window else { return }
        if let controlView = responder as? NSView {
            guard controlView.window === window else { return }
            guard KeyViewLoopCoordinator.isEligible(controlView) else { return }
        }
        _ = window.makeFirstResponder(responder)
    }

    private func secretSyncPresentation() -> SecretSyncStatusPresentation {
        let packageURL = store.activePackageURL
        return SecretSyncStatusPresentation(
            hasPackage: packageURL != nil,
            hasVault: packageURL.map(SecretSyncVault.hasSyncVault(in:)) ?? false,
            isUnlocked: packageURL.map(SecretSyncVault.isUnlocked(for:)) ?? false,
            state: secretSyncCoordinator.state,
            availability: biometricGate.availability(),
            isBusy: vaultCoordinator.isBusy
        )
    }

    private func applySecretSyncAvailability(_ presentation: SecretSyncStatusPresentation) {
        secretSyncVaultSwitch.isEnabled = presentation.isSwitchEnabled
        secretSyncVaultUnlockButton?.isEnabled = presentation.isPrimaryActionEnabled
        changeSyncPassphraseButton?.isEnabled = presentation.isChangePassphraseEnabled
    }

    private func refreshSecretSyncControls() {
        let presentation = secretSyncPresentation()
        applySecretSyncAvailability(presentation)
        secretSyncVaultSwitch.state = presentation.isSwitchOn ? .on : .off

        switch presentation.primaryAction {
        case .syncNow:
            secretSyncVaultUnlockButton?.title = loc.s("secrets.syncVault.syncNowButton")
            secretSyncVaultUnlockButton?.setSymbol("arrow.triangle.2.circlepath")
        case .unlock:
            secretSyncVaultUnlockButton?.title = loc.s("secrets.syncVault.unlockButton")
            secretSyncVaultUnlockButton?.setSymbol("lock.open")
        case nil:
            break
        }
        secretSyncVaultUnlockButton?.isHidden = presentation.primaryAction == nil
        changeSyncPassphraseButton?.isHidden = !presentation.showsChangePassphrase
        moveLibraryForSyncButton?.isHidden = !presentation.showsMoveLibrary
        secretSyncButtonsBar?.isHidden = presentation.primaryAction == nil
            && !presentation.showsChangePassphrase
            && !presentation.showsMoveLibrary
        secretSyncButtonsBar?.invalidateLayout()

        secretSyncVaultNoteLabel.stringValue = secretSyncNote(presentation.note)
        secretSyncVaultNoteLabel.textColor = presentation.noteNeedsAttention
            ? DevTypeTheme.statusOrange
            : DevTypeTheme.textTertiary
        refreshSecretBackupStatus()
    }

    private func secretSyncNote(_ note: SecretSyncStatusPresentation.Note) -> String {
        switch note {
        case .requiresPackage: return loc.s("secrets.syncVault.note.requiresPackage")
        case .off: return loc.s("secrets.syncVault.note.off")
        case .locked: return loc.s("secrets.syncVault.note.locked")
        case .unlocked: return loc.s("secrets.syncVault.note.unlocked")
        case .syncing: return loc.s("secrets.syncVault.note.syncing")
        case .pendingWhileLocked: return loc.s("secrets.syncVault.note.pendingWhileLocked")
        case .error(let error):
            let detail = SecretSyncVaultFlow.errorMessage(
                for: error ?? SecretSyncVault.SyncError.ioFailed,
                loc: loc
            )
            return loc.s("secrets.syncVault.note.error", detail)
        }
    }

    private func refreshSecretBackupStatus() {
        let status = BackupStatus.evaluate(
            secrets: store.loadSecrets(),
            in: store,
            preferences: SecretBackupPreferences(defaults: defaults)
        )
        let text = status.statusText(loc: loc)
        secretBackupStatusLabel.stringValue = text ?? ""
        secretBackupStatusLabel.isHidden = text == nil
        secretBackupStatusLabel.textColor = status.needsAttention
            ? DevTypeTheme.statusOrange
            : DevTypeTheme.textTertiary
    }

    @objc private func changeSyncPassphraseClicked() {
        guard !vaultCoordinator.isBusy, let packageURL = store.activePackageURL else {
            refreshSecretSyncControls()
            return
        }
        let started = vaultCoordinator.beginSyncPassphraseChange(
            in: packageURL,
            from: view.window
        ) { [weak self] in
            self?.refreshSecretSyncControls()
        }
        if !started {
            refreshSecretSyncControls()
        }
    }

    @objc private func secretSyncVaultToggled() {
        guard !vaultCoordinator.isBusy, let packageURL = store.activePackageURL else {
            refreshSecretSyncControls()
            return
        }
        let started: Bool
        if secretSyncVaultSwitch.state == .on {
            started = vaultCoordinator.beginSyncEnableOrUnlock(
                in: packageURL,
                from: view.window
            ) { [weak self] in
                self?.refreshSecretSyncControls()
            }
        } else {
            started = vaultCoordinator.beginSyncDisable(
                in: packageURL,
                from: view.window
            ) { [weak self] in
                self?.refreshSecretSyncControls()
            }
        }
        if !started {
            refreshSecretSyncControls()
        }
    }

    @objc private func secretSyncVaultUnlockClicked() {
        guard !vaultCoordinator.isBusy, let packageURL = store.activePackageURL else {
            refreshSecretSyncControls()
            return
        }
        let started: Bool
        if SecretSyncVault.isUnlocked(for: packageURL) {
            started = vaultCoordinator.beginSyncNow(
                in: packageURL,
                from: view.window
            ) { [weak self] in
                self?.refreshSecretSyncControls()
            }
        } else {
            started = vaultCoordinator.beginSyncEnableOrUnlock(
                in: packageURL,
                from: view.window
            ) { [weak self] in
                self?.refreshSecretSyncControls()
            }
        }
        if !started {
            refreshSecretSyncControls()
        }
    }

    @objc private func requireBiometryChanged() {
        guard !vaultCoordinator.isBusy else {
            refreshSecretsCard()
            return
        }
        let requested = requireBiometrySwitch.state == .on
        requireBiometrySwitch.isEnabled = false
        vaultCoordinator.requestRequireBiometry(requested) { [weak self] result in
            guard let self else { return }
            // The switch shows what is in force, not what was clicked: a downgrade the user
            // failed or declined has to spring back rather than sit there claiming the gate is
            // off while every read still prompts.
            self.requireBiometrySwitch.state = result.inForce ? .on : .off
            self.refreshSecretProtectionControls()
            self.notificationCenter.post(name: .devTypePreferencesChanged, object: nil)
        }
    }

    private func buildScriptMacrosCard(into stack: NSStackView) {
        let card = makeCard(title: loc.s("prefs.scripts.card"), symbol: "terminal")

        let enableRow = makeToggleRow(
            title: loc.s("prefs.scripts.enable"),
            toggle: scriptMacrosEnabledSwitch,
            action: #selector(scriptMacrosEnabledChanged)
        )

        let biometryRow = makeToggleRow(
            title: loc.s("prefs.scripts.requireBiometry"),
            toggle: scriptMacrosBiometrySwitch,
            action: #selector(scriptMacrosBiometryChanged)
        )

        scriptMacrosTimeoutPopup.removeAllItems()
        for seconds in Self.scriptTimeoutOptions {
            let label = seconds == ScriptMacroPreferences.defaultTimeout
                ? loc.s("prefs.scripts.timeout.defaultOption", Int(seconds))
                : loc.s("prefs.scripts.timeout.option", Int(seconds))
            scriptMacrosTimeoutPopup.addItem(withTitle: label)
            scriptMacrosTimeoutPopup.lastItem?.representedObject = seconds
        }
        scriptMacrosTimeoutPopup.target = self
        scriptMacrosTimeoutPopup.action = #selector(scriptMacrosTimeoutChanged)
        scriptMacrosTimeoutPopup.setAccessibilityLabel(loc.s("prefs.scripts.timeout"))
        scriptMacrosTimeoutPopup.translatesAutoresizingMaskIntoConstraints = false

        let timeoutLabel = DevTypeTheme.makeLabel(
            loc.s("prefs.scripts.timeout"),
            style: .callout,
            color: DevTypeTheme.textPrimary
        )
        timeoutLabel.translatesAutoresizingMaskIntoConstraints = false

        let timeoutRow = PreferenceRowView()
        timeoutRow.translatesAutoresizingMaskIntoConstraints = false
        timeoutRow.addSubview(timeoutLabel)
        timeoutRow.addSubview(scriptMacrosTimeoutPopup)
        NSLayoutConstraint.activate([
            timeoutLabel.leadingAnchor.constraint(equalTo: timeoutRow.leadingAnchor),
            timeoutLabel.centerYAnchor.constraint(equalTo: timeoutRow.centerYAnchor),
            scriptMacrosTimeoutPopup.leadingAnchor.constraint(greaterThanOrEqualTo: timeoutLabel.trailingAnchor, constant: 12),
            scriptMacrosTimeoutPopup.trailingAnchor.constraint(equalTo: timeoutRow.trailingAnchor),
            scriptMacrosTimeoutPopup.topAnchor.constraint(equalTo: timeoutRow.topAnchor),
            scriptMacrosTimeoutPopup.bottomAnchor.constraint(equalTo: timeoutRow.bottomAnchor)
        ])

        let note = DevTypeTheme.makeLabel(
            loc.s("prefs.scripts.note"),
            style: .micro,
            color: DevTypeTheme.textTertiary,
            wrapping: true
        )
        note.translatesAutoresizingMaskIntoConstraints = false

        refreshScriptMacrosCard()
        stackInCard(card, views: [enableRow, biometryRow, timeoutRow, note])
        stack.addArrangedSubview(card)
        pinWidth(of: [card], to: stack)
    }

    private func refreshScriptMacrosCard() {
        let enabled = ScriptMacroPreferences.isEnabled()
        let availability = BiometricGate.shared.availability()
        scriptMacrosEnabledSwitch.state = enabled ? .on : .off
        scriptMacrosBiometrySwitch.state =
            ScriptMacroPreferences.requireBiometry(availability: availability) ? .on : .off
        scriptMacrosBiometrySwitch.isEnabled = enabled && availability.canGate
        scriptMacrosTimeoutPopup.isEnabled = enabled

        let currentTimeout = ScriptMacroPreferences.timeout()
        if let idx = Self.scriptTimeoutOptions.firstIndex(where: { abs($0 - currentTimeout) < 0.01 }) {
            scriptMacrosTimeoutPopup.selectItem(at: idx)
        } else if let defaultIdx = Self.scriptTimeoutOptions.firstIndex(of: ScriptMacroPreferences.defaultTimeout) {
            scriptMacrosTimeoutPopup.selectItem(at: defaultIdx)
        }
    }

    @objc private func scriptMacrosEnabledChanged() {
        ScriptMacroPreferences.setEnabled(scriptMacrosEnabledSwitch.state == .on)
        refreshScriptMacrosCard()
        NotificationCenter.default.post(name: .devTypePreferencesChanged, object: nil)
    }

    @objc private func scriptMacrosBiometryChanged() {
        ScriptMacroPreferences.setRequireBiometry(scriptMacrosBiometrySwitch.state == .on)
        refreshScriptMacrosCard()
        NotificationCenter.default.post(name: .devTypePreferencesChanged, object: nil)
    }

    @objc private func scriptMacrosTimeoutChanged() {
        guard let seconds = scriptMacrosTimeoutPopup.selectedItem?.representedObject as? TimeInterval else {
            return
        }
        ScriptMacroPreferences.setTimeout(seconds)
        NotificationCenter.default.post(name: .devTypePreferencesChanged, object: nil)
    }

    /// "Stop Syncing" is enabled only when there is something to stop — while the library is
    /// already at the default local path the button would be a no-op that still moves files.
    private func refreshLibraryLocation() {
        libraryPathLabel.stringValue = loc.s("prefs.snippets.libraryPath", store.activeDisplayLocationURL.path)
        let isCustom = UserDefaults.standard
            .string(forKey: SnippetStore.DeviceStateKey.storeLocationPath)?
            .isEmpty == false
        libraryStopSyncButton?.isEnabled = isCustom
        libraryMigratePackageButton?.isHidden = !store.isUsingLegacyLooseSyncLocation
        if store.activePackageURL != nil {
            libraryConvertLayoutButton?.isHidden = false
            if store.activeLibraryLocation.isPerGroupPackage {
                libraryConvertLayoutButton?.title = loc.s("prefs.snippets.library.convertToSingleFile")
                libraryConvertLayoutButton?.setSymbol("doc.text")
            } else {
                libraryConvertLayoutButton?.title = loc.s("prefs.snippets.library.convertToPerGroup")
                libraryConvertLayoutButton?.setSymbol("square.grid.2x2")
            }
        } else {
            libraryConvertLayoutButton?.isHidden = true
        }
        locationButtonsBar?.invalidateLayout()
        refreshSecretSyncControls()
    }

    /// Copies the library into a folder the user picks (an iCloud/Dropbox folder, typically)
    /// and switches to it. `saveSnippetsAsAsync` materializes evicted iCloud files, stages
    /// images, and backs up anything it overwrites there.
    @objc private func libraryMoveClicked() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        panel.title = loc.s("prefs.snippets.library.move")
        panel.message = loc.s("prefs.snippets.library.move.message")
        panel.prompt = loc.s("prefs.snippets.library.move")

        let layoutLabel = DevTypeTheme.makeLabel(
            loc.s("prefs.snippets.library.layout.label"),
            style: .footnote,
            weight: .medium,
            color: .labelColor
        )
        let layoutPopup = DevTypeTheme.makePopUpButton(frame: NSRect(x: 0, y: 0, width: 240, height: 25))
        layoutPopup.addItem(withTitle: loc.s("prefs.snippets.library.layout.singleFile"))
        layoutPopup.lastItem?.tag = 0
        layoutPopup.addItem(withTitle: loc.s("prefs.snippets.library.layout.perGroup"))
        layoutPopup.lastItem?.tag = 1
        layoutPopup.selectItem(withTag: store.activeLibraryLocation.isPerGroupPackage ? 1 : 0)
        layoutPopup.setAccessibilityLabel(loc.s("prefs.snippets.library.layout.label"))

        layoutLabel.translatesAutoresizingMaskIntoConstraints = false
        layoutPopup.translatesAutoresizingMaskIntoConstraints = false
        let accessory = NSView(frame: NSRect(x: 0, y: 0, width: 420, height: 44))
        accessory.addSubview(layoutLabel)
        accessory.addSubview(layoutPopup)
        NSLayoutConstraint.activate([
            layoutLabel.leadingAnchor.constraint(equalTo: accessory.leadingAnchor, constant: 16),
            layoutLabel.centerYAnchor.constraint(equalTo: accessory.centerYAnchor),
            layoutPopup.leadingAnchor.constraint(equalTo: layoutLabel.trailingAnchor, constant: 10),
            layoutPopup.centerYAnchor.constraint(equalTo: accessory.centerYAnchor),
            layoutPopup.trailingAnchor.constraint(lessThanOrEqualTo: accessory.trailingAnchor, constant: -16)
        ])
        panel.accessoryView = accessory

        presentLibraryPanel(panel) { [weak self] url in
            guard let self else { return }
            let selectedLayout: LibraryLocation.PackageLayout = layoutPopup.selectedTag() == 1
                ? .perGroup
                : .monolithicFile
            self.beginMoveLibrary(to: url, layout: selectedLayout)
        }
    }

    func beginMoveLibrary(
        to url: URL,
        layout: LibraryLocation.PackageLayout
    ) {
        let startMove: () -> Void = { [weak self] in
            guard let self else { return }
            self.runAsyncRelocation { token, progress, completion in
                self.store.saveSnippetsAsAsync(
                    toDirectory: url,
                    layout: layout,
                    cancellation: token,
                    progress: progress,
                    completion: completion
                )
            }
        }

        let targetPackageURL = LibraryPackage.packageURL(in: url)
        let isDifferentTargetPackage = targetPackageURL.standardizedFileURL
            != store.activePackageURL?.standardizedFileURL
        if isDifferentTargetPackage, SecretSyncVault.hasSyncVault(in: targetPackageURL) {
            let sourceHasVault: Bool
            if let activePackageURL = store.activePackageURL {
                let placeholderURL = activePackageURL.appendingPathComponent(
                    ".\(SecretSyncVault.fileName).icloud",
                    isDirectory: false
                )
                sourceHasVault = SecretSyncVault.hasSyncVault(in: activePackageURL)
                    || FileManager.default.fileExists(atPath: placeholderURL.path)
            } else {
                sourceHasVault = false
            }

            let title = loc.s("prefs.snippets.library.move.overwriteVault.title")
            let message = loc.s(
                sourceHasVault
                    ? "prefs.snippets.library.move.overwriteVault.replaceMessage"
                    : "prefs.snippets.library.move.overwriteVault.removeMessage"
            )
            let confirmTitle = loc.s(
                sourceHasVault
                    ? "prefs.snippets.library.move.overwriteVault.replaceConfirm"
                    : "prefs.snippets.library.move.overwriteVault.removeConfirm"
            )
            DevTypeAlert.confirm(
                title: title,
                message: message,
                confirmTitle: confirmTitle,
                destructive: true,
                style: .warning,
                window: view.window
            ) {
                startMove()
            }
            return
        }

        startMove()
    }

    /// Adopts a `.devtype` package or legacy `.json` library that already exists, backing up the
    /// local library first. Linking a legacy loose `.json` file offers a backed-up migration into
    /// a `.devtype` package.
    @objc private func libraryLinkClicked() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.treatsFilePackagesAsDirectories = false
        let packageType = UTType(exportedAs: LibraryPackage.utiIdentifier, conformingTo: .package)
        panel.allowedContentTypes = [packageType, .json, .folder]
        panel.title = loc.s("prefs.snippets.library.link")
        panel.message = loc.s("prefs.snippets.library.link.message")
        panel.prompt = loc.s("prefs.snippets.library.link")
        presentLibraryPanel(panel) { [weak self] url in
            guard let self else { return }
            self.runAsyncRelocation { token, progress, completion in
                SnippetStore.shared.linkToSnippetsAsync(
                    at: url,
                    cancellation: token,
                    progress: progress,
                    completion: completion
                )
            }
        }
    }

    @objc private func libraryMigratePackageClicked() {
        guard store.isUsingLegacyLooseSyncLocation else { return }
        DevTypeAlert.confirm(
            title: loc.s("prefs.snippets.library.migratePackage.title"),
            message: loc.s("prefs.snippets.library.migratePackage.message"),
            confirmTitle: loc.s("prefs.snippets.library.migratePackage"),
            style: .informational,
            window: view.window
        ) { [weak self] in
            guard let self else { return }
            self.runAsyncRelocation { token, progress, completion in
                SnippetStore.shared.migrateLegacySyncFolderToPackageAsync(
                    cancellation: token,
                    progress: progress,
                    completion: completion
                )
            }
        }
    }

    @objc private func libraryConvertLayoutClicked() {
        guard store.activePackageURL != nil else { return }
        let targetLayout: LibraryLocation.PackageLayout = store.activeLibraryLocation.isPerGroupPackage
            ? .monolithicFile
            : .perGroup
        let title: String
        let message: String
        let confirmTitle: String
        let style: NSAlert.Style
        switch targetLayout {
        case .perGroup:
            title = loc.s("prefs.snippets.library.convertToPerGroup.title")
            message = loc.s("prefs.snippets.library.convertToPerGroup.message")
            confirmTitle = loc.s("prefs.snippets.library.convertToPerGroup.confirm")
            style = .warning
        case .monolithicFile:
            title = loc.s("prefs.snippets.library.convertToSingleFile.title")
            message = loc.s("prefs.snippets.library.convertToSingleFile.message")
            confirmTitle = loc.s("prefs.snippets.library.convertToSingleFile.confirm")
            style = .informational
        }
        DevTypeAlert.confirm(
            title: title,
            message: message,
            confirmTitle: confirmTitle,
            style: style,
            window: view.window
        ) { [weak self] in
            guard let self else { return }
            self.runAsyncRelocation { token, progress, completion in
                SnippetStore.shared.convertPackageLayoutAsync(
                    to: targetLayout,
                    cancellation: token,
                    progress: progress,
                    completion: completion
                )
            }
        }
    }

    @objc private func libraryStopSyncingClicked() {
        let alert = NSAlert()
        alert.messageText = loc.s("prefs.snippets.library.stop")
        alert.informativeText = loc.s("prefs.snippets.library.stop.message")
        alert.addButton(withTitle: loc.s("prefs.snippets.library.stop"))
        alert.addButton(withTitle: loc.s("common.cancel"))
        let finish: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard let self, response == .alertFirstButtonReturn else { return }
            self.runAsyncRelocation { token, progress, completion in
                SnippetStore.shared.stopSyncingAsync(
                    cancellation: token,
                    progress: progress,
                    completion: completion
                )
            }
        }
        if let window = view.window {
            alert.beginSheetModal(for: window, completionHandler: finish)
        } else {
            finish(alert.runModal())
        }
    }

    private func presentLibraryPanel(
        _ panel: NSOpenPanel,
        perform: @escaping (URL) -> Void
    ) {
        let finish: (NSApplication.ModalResponse) -> Void = { response in
            guard response == .OK, let url = panel.url else { return }
            perform(url)
        }
        if let window = view.window {
            panel.beginSheetModal(for: window, completionHandler: finish)
        } else {
            finish(panel.runModal())
        }
    }

    private func runAsyncRelocation(
        _ start: (
            SnippetStore.RelocationCancellationToken,
            @escaping (SnippetStore.RelocationStage) -> Void,
            @escaping (SnippetStore.RelocationResult) -> Void
        ) -> Void
    ) {
        guard activeRelocationToken == nil, !RelocationProgressSheet.isOpen else { return }
        let token = SnippetStore.RelocationCancellationToken()
        guard let sheet = RelocationProgressSheet.present(
            from: view.window,
            title: loc.s("prefs.snippets.library.progress.title"),
            status: loc.s("prefs.snippets.library.progress.preflight"),
            cancelTitle: loc.s("common.cancel"),
            loc: loc,
            onCancel: { token.cancel() }
        ) else {
            return
        }
        activeRelocationToken = token
        relocationProgressSheet = sheet

        start(
            token,
            { [weak self, weak sheet] stage in
                guard let self, let sheet else { return }
                sheet.updateStatus(self.localizedStatus(for: stage))
            },
            { [weak self] result in
                guard let self else { return }
                self.relocationProgressSheet?.dismiss()
                self.relocationProgressSheet = nil
                self.activeRelocationToken = nil
                self.reportRelocation(result)
            }
        )
    }

    private func localizedStatus(for stage: SnippetStore.RelocationStage) -> String {
        switch stage {
        case .preflight:
            return loc.s("prefs.snippets.library.progress.preflight")
        case .materializing(let pendingCount, let totalCount):
            return loc.s("prefs.snippets.library.progress.materializing", pendingCount, totalCount)
        case .stagingImages(let copiedCount, let totalCount):
            return loc.s("prefs.snippets.library.progress.stagingImages", copiedCount, totalCount)
        case .committing:
            return loc.s("prefs.snippets.library.progress.committing")
        }
    }

    /// Always names the backup on success: a relocation the user cannot undo by hand is one
    /// they have to trust blindly, and the store already wrote the copy that makes it undoable.
    func reportRelocation(_ result: SnippetStore.RelocationResult) {
        refreshLibraryLocation()
        LibraryHealthMonitor.shared.refresh()
        NotificationCenter.default.post(name: .devTypePreferencesChanged, object: nil)
        if result.success {
            let displayPath = LibraryPackage.packageURL(forLibraryFile: result.activeLocation)?.path
                ?? result.activeLocation.path
            var message = loc.s("prefs.snippets.library.done.body", displayPath)
            if let migration = result.imageMigration, migration.copiedCount > 0 {
                message += "\n\n" + loc.s("prefs.snippets.library.done.images", migration.copiedCount)
            }
            if let backup = result.backupURL {
                message += "\n\n" + loc.s("prefs.snippets.library.done.backup", backup.path)
            }
            // A success can still carry something the user must hear — a link that went ahead
            // with no local backup, for one.
            if let note = result.message {
                message += "\n\n" + note
            }
            if result.hasLockedSecretSyncVault,
               let packageURL = LibraryPackage.packageURL(forLibraryFile: result.activeLocation)
               ?? store.activePackageURL {
                let vaultNoteKey = result.secretSyncVaultMigrated
                    ? "prefs.snippets.library.done.secretSyncVaultMigrated"
                    : "prefs.snippets.library.done.secretSyncVaultLocked"
                message += "\n\n" + loc.s(vaultNoteKey)
                DevTypeAlert.present(
                    title: loc.s("prefs.snippets.library.done.title"),
                    message: message,
                    style: .informational,
                    buttons: [
                        loc.s("secrets.syncVault.unlockButton"),
                        loc.s("common.notNow")
                    ],
                    window: view.window
                ) { [weak self] index in
                    guard index == 0, let self else { return }
                    self.launchRelocationSecretSyncUnlock(in: packageURL)
                }
                return
            }
            if result.secretSyncVaultRemainedUnlocked {
                message += "\n\n" + loc.s("prefs.snippets.library.done.secretSyncVaultUnlocked")
            }
            DevTypeAlert.info(
                title: loc.s("prefs.snippets.library.done.title"),
                message: message,
                window: view.window
            )
            return
        }

        // A cancelled move is only informational while nothing went wrong undoing it.
        if result.failureKind == .cancelled, result.secretSyncVaultRestoreFailure == nil {
            DevTypeAlert.info(
                title: loc.s("prefs.snippets.library.cancelled.title"),
                message: loc.s("prefs.snippets.library.cancelled.body"),
                window: view.window
            )
            return
        }

        DevTypeAlert.warn(
            title: loc.s("prefs.snippets.library.failed.title"),
            message: Self.relocationFailureMessage(for: result, loc: loc),
            window: view.window
        )
    }

    /// The "Library Restored" alert body: when, how many secrets were left out because their
    /// values are gone, and where the pre-restore copy of the replaced library went.
    static func restoreCompletionMessage(
        date: String,
        result: SnippetStore.RestoreResult,
        loc: LocalizationManager = .shared
    ) -> String {
        var message = loc.s("prefs.snippets.restore.done.body", date)
        if result.omittedMissingSecretCount > 0 {
            message += "\n\n" + loc.s("prefs.snippets.restore.done.omittedSecrets", result.omittedMissingSecretCount)
        }
        if result.introducedTriggerConflictCount > 0 {
            message += "\n\n" + loc.s("prefs.snippets.restore.done.newConflicts", result.introducedTriggerConflictCount)
        }
        if let preRestore = result.preRestoreBackupURL {
            message += "\n\n" + loc.s("prefs.snippets.library.done.backup", preRestore.path)
        }
        return message
    }

    private func launchRelocationSecretSyncUnlock(in packageURL: URL) {
        #if DEBUG
        if let handler = relocationSecretSyncUnlockHandlerForTesting {
            handler(packageURL)
            return
        }
        #endif
        // Route through the shared coordinator so the relocation prompt obeys the same
        // single-flight as the Preferences toggle, the status menu and the Secrets window.
        let started = vaultCoordinator.beginSyncEnableOrUnlock(
            in: packageURL,
            from: view.window
        ) { [weak self] in
            self?.refreshSecretSyncControls()
        }
        if !started {
            refreshSecretSyncControls()
        }
    }

    /// The failed-move alert body: why the move failed, then, when undoing it could not put the
    /// destination's secret sync vault back, where its kept backup is.
    static func relocationFailureMessage(
        for result: SnippetStore.RelocationResult,
        loc: LocalizationManager = .shared
    ) -> String {
        var message = failureReason(for: result, loc: loc)
        if let restoreFailure = result.secretSyncVaultRestoreFailure {
            if let backup = restoreFailure.backupURL {
                message += "\n\n" + loc.s("library.relocation.secretSyncVaultRestoreFailed.backup", backup.path)
            } else {
                message += "\n\n" + loc.s("library.relocation.secretSyncVaultRestoreFailed.staged", restoreFailure.vaultURL.path)
            }
        }
        return message
    }

    private static func failureReason(for result: SnippetStore.RelocationResult, loc: LocalizationManager) -> String {
        switch result.failureKind {
        case .healthBlocked:
            return loc.s("prefs.snippets.library.failed.health")
        case .newerSchema:
            return loc.s("prefs.snippets.library.failed.newerSchema")
        case .unresolvedConflicts:
            return loc.s("prefs.snippets.library.failed.conflicts")
        case .materializationTimedOut(let pendingFiles):
            return loc.s("prefs.snippets.library.failed.timeout", pendingFiles.joined(separator: ", "))
        case .imageMigrationFailed(let migration):
            if let dirError = migration.directoryCreationError, !dirError.isEmpty {
                return loc.s("prefs.snippets.library.failed.imagesFolder", dirError)
            }
            return loc.s(
                "prefs.snippets.library.failed.images",
                migration.failedCount + migration.evictedCount,
                migration.failedFiles.joined(separator: ", ")
            )
        case .concurrentModification:
            return loc.s("prefs.snippets.library.failed.concurrent")
        case .targetUnreadable:
            return loc.s("prefs.snippets.library.failed.targetUnreadable")
        case .cancelled:
            return loc.s("prefs.snippets.library.cancelled.body")
        case .writeFailed, .none:
            return result.message ?? loc.s("prefs.snippets.library.failed.title")
        }
    }

    private func refreshRestoreButtonState() {
        restoreBackupButton?.isEnabled = !operationCenter.isRunning(.libraryBackupRestore)
    }

    /// Lists the library backups (date, snippet count, why it was taken) and restores the chosen
    /// one. Listing decodes every backup, so it runs off main; so does the restore, which writes.
    @objc private func restoreFromBackupClicked() {
        let store = self.store
        enumerateBackupsForRestore(
            enumerate: { store.libraryBackups() },
            onLoaded: { [weak self] backups in
                self?.presentRestoreChooser(backups, store: store)
            }
        )
    }

    func enumerateBackupsForRestore(
        enumerate: @escaping () -> [SnippetStore.LibraryBackup],
        onLoaded: @escaping @MainActor ([SnippetStore.LibraryBackup]) -> Void
    ) {
        guard let opID = operationCenter.begin(
            kind: .libraryBackupRestore,
            title: loc.s("prefs.snippets.restore"),
            progress: .indeterminate,
            showsInFloatingHUD: false,
            blocksPreferencesLocalization: true,
            singleFlight: true
        ) else {
            return
        }
        refreshRestoreButtonState()
        let center = operationCenter
        DispatchQueue.global(qos: .userInitiated).async {
            let backups = enumerate()
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    center.finish(id: opID)
                    onLoaded(backups)
                }
            }
        }
    }

    @discardableResult
    func presentRestoreChooser(
        _ backups: [SnippetStore.LibraryBackup],
        store: SnippetStore,
        onConfirmBackup: ((SnippetStore.LibraryBackup) -> Void)? = nil,
        onRevealBackups: ((URL) -> Void)? = nil
    ) -> BackupRestoreChooserSheet? {
        presentRestoreChooser(
            backups,
            title: nil,
            backupDirectory: store.libraryBackupDirectory,
            onConfirmBackup: onConfirmBackup ?? { [weak self] backup in
                self?.previewAndRestore(backup, store: store)
            },
            onRevealBackups: onRevealBackups
        )
    }

    @discardableResult
    private func presentRestoreChooser(
        _ backups: [SnippetStore.LibraryBackup],
        title: String?,
        backupDirectory: URL?,
        onConfirmBackup: @escaping (SnippetStore.LibraryBackup) -> Void,
        onRevealBackups: ((URL) -> Void)?
    ) -> BackupRestoreChooserSheet? {
        let alertTitle = title ?? loc.s("prefs.snippets.restore")
        guard !backups.isEmpty else {
            DevTypeAlert.info(
                title: alertTitle,
                message: loc.s("prefs.snippets.restore.none"),
                window: view.window
            )
            return nil
        }
        return BackupRestoreChooserSheet.present(
            from: view.window,
            title: title,
            backups: backups,
            itemTitle: { self.restoreItemTitle(for: $0) },
            loc: loc,
            onAction: { action in
                switch action {
                case .confirm(let backup):
                    onConfirmBackup(backup)
                case .reveal:
                    guard let backupDirectory else { return }
                    if let onRevealBackups {
                        onRevealBackups(backupDirectory)
                    } else {
                        NSWorkspace.shared.activateFileViewerSelecting([backupDirectory])
                    }
                case .cancel:
                    break
                }
            }
        )
    }

    func restoreItemTitle(for backup: SnippetStore.LibraryBackup) -> String {
        let date = DateFormatter.localizedString(from: backup.createdAt, dateStyle: .medium, timeStyle: .medium)
        let reason = loc.s("prefs.snippets.restore.kind.\(backup.kind.rawValue)")
        guard let count = backup.snippetCount else {
            return loc.s("prefs.snippets.restore.item.unreadable", date, reason)
        }
        return loc.s("prefs.snippets.restore.item", date, count, reason)
    }

    private func previewAndRestore(_ backup: SnippetStore.LibraryBackup, store: SnippetStore) {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let diffResult = store.previewBackupRestoreDiff(fromBackup: backup.url)
            DispatchQueue.main.async {
                guard let self else { return }
                switch diffResult {
                case .success(let diff):
                    LibraryDiffReviewSheet.present(
                        from: self.view.window,
                        mode: .backupRestore(backup: backup),
                        diff: diff
                    ) { [weak self] action in
                        guard let self else { return }
                        switch action {
                        case .restore:
                            self.restore(backup, store: store)
                        case .restoreSelected(let snippetIDs):
                            self.restoreSelected(backup, snippetIDs: snippetIDs, store: store)
                        case .keepLocal, .keepRemote, .merge, .resolveSelective, .cancel:
                            return
                        }
                    }
                case .failure(let error):
                    DevTypeAlert.warn(
                        title: self.loc.s("prefs.snippets.restore.failed.title"),
                        message: error.localizedDescription,
                        window: self.view.window
                    )
                }
            }
        }
    }

    private func restore(_ backup: SnippetStore.LibraryBackup, store: SnippetStore) {
        performBackupRestore(backup) {
            store.restoreLibrary(fromBackup: backup.url)
        }
    }

    private func restoreSelected(
        _ backup: SnippetStore.LibraryBackup,
        snippetIDs: Set<UUID>,
        store: SnippetStore
    ) {
        performBackupRestore(backup) {
            store.restoreSnippets(fromBackup: backup.url, snippetIDs: snippetIDs)
        }
    }

    func performBackupRestore(
        _ backup: SnippetStore.LibraryBackup,
        presentAlerts: Bool = true,
        runner: @escaping () -> SnippetStore.RestoreResult,
        onFinished: (@MainActor (SnippetStore.RestoreResult) -> Void)? = nil
    ) {
        guard let opID = operationCenter.begin(
            kind: .libraryBackupRestore,
            title: loc.s("prefs.snippets.restore"),
            progress: .indeterminate,
            showsInFloatingHUD: false,
            blocksPreferencesLocalization: true,
            singleFlight: true
        ) else {
            return
        }
        refreshRestoreButtonState()
        let center = operationCenter
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = runner()
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    center.finish(id: opID)
                    guard let self else {
                        onFinished?(result)
                        return
                    }
                    self.reload()
                    LibraryHealthMonitor.shared.refresh()
                    NotificationCenter.default.post(name: .devTypePreferencesChanged, object: nil)
                    onFinished?(result)
                    guard presentAlerts else { return }
                    guard result.didRestore else {
                        let reason: String
                        switch result.outcome {
                        case .failed(let message): reason = message
                        case .blockedByRemoteChange: reason = self.loc.s("library.save.blockedRemote")
                        case .blockedByNewerSchema: reason = self.loc.s("library.save.blockedSchema")
                        case .libraryTooLarge(let byteCount, let limit):
                            reason = SnippetStore.SaveOutcome.libraryTooLargeMessage(
                                byteCount: byteCount, limit: limit, loc: self.loc
                            )
                        case .saved, .savedWithoutBackup: return
                        }
                        DevTypeAlert.warn(
                            title: self.loc.s("prefs.snippets.restore.failed.title"),
                            message: reason,
                            window: self.view.window
                        )
                        return
                    }
                    let date = DateFormatter.localizedString(from: backup.createdAt, dateStyle: .medium, timeStyle: .medium)
                    DevTypeAlert.info(
                        title: self.loc.s("prefs.snippets.restore.done.title"),
                        message: Self.restoreCompletionMessage(date: date, result: result, loc: self.loc),
                        window: self.view.window
                    )
                }
            }
        }
    }

    @objc func rescanConflicts() {
        refreshTriggerConflicts(announceResult: true)
    }

    private func refreshTriggerConflicts(announceResult: Bool) {
        let conflicts = TriggerConflictsCache.shared.conflicts(in: store)
        let hasConflicts = !conflicts.isEmpty
        resolveConflictsButton?.isHidden = !hasConflicts
        resolveConflictsButton?.isEnabled = hasConflicts
        guard hasConflicts else {
            let message = loc.s("prefs.snippets.conflicts.none")
            conflictsLabel.stringValue = message
            conflictsLabel.textColor = DevTypeTheme.statusGreen
            if announceResult {
                DevTypeAccessibility.announce(message)
            }
            return
        }
        var lines: [String] = []
        for conflict in conflicts.prefix(20) {
            let groups = conflict.groupNames.joined(separator: ", ")
            switch conflict.kind {
            case .emptyTrigger:
                lines.append(loc.s("prefs.snippets.conflict.empty", groups))
            case .duplicateTrigger:
                lines.append(loc.s("prefs.snippets.conflict.duplicate", conflict.trigger, groups))
            case .caseShadow:
                lines.append(loc.s("prefs.snippets.conflict.caseShadow", conflict.trigger, groups))
            case .prefixShadow:
                // snippetIDs[0] / groupNames[0] are the shadowing trigger; the rest are the
                // triggers it makes unreachable. Name them — "some snippet is shadowed" is
                // not actionable, "`slmabout can never fire" is.
                let blocked = conflict.blockedTriggerSummary ?? groups
                lines.append(loc.s("prefs.snippets.conflict.prefixShadow", conflict.trigger, blocked))
            }
        }
        conflictsLabel.stringValue = lines.joined(separator: "\n")
        conflictsLabel.textColor = DevTypeTheme.statusOrange
        if announceResult {
            DevTypeAccessibility.announce(
                loc.p("prefs.snippets.conflicts.found", count: conflicts.count, conflicts.count)
            )
        }
    }

    @objc private func resolveConflictsClicked() {
        SnippetConflictResolverSheet.present(from: view.window, store: store) { [weak self] in
            self?.rescanConflicts()
        }
    }

    @objc private func exportLibrary() {
        LibraryExporter.present(from: view.window, store: store)
    }

    @objc private func importLibrary(_ sender: Any?) {
        SnippetImportFlow.presentImportMenu(
            from: sender as? NSView,
            window: view.window,
            store: store
        ) { [weak self] in
            self?.reload()
        }
    }

    /// Turning this on is a consent decision, not a preference toggle, so the switch does not
    /// take effect until the prompt is confirmed — and springs back if it is not. Turning it
    /// off revokes consent and forgets everything rather than merely pausing.
    @objc private func triggerConflictPickerChanged() {
        EventTapEngine.isTriggerConflictPickerEnabled = triggerConflictPickerSwitch.state == .on
    }

    // MARK: - Inline Trigger Autocomplete

    private func buildTriggerAutocompleteCard() -> NSView {
        let card = makeCard(
            title: loc.s("prefs.snippets.autocomplete.card"),
            symbol: "text.badge.checkmark"
        )

        let enableRow = makeToggleRow(
            title: loc.s("prefs.snippets.autocomplete.enable"),
            toggle: triggerAutocompleteEnabledSwitch,
            action: #selector(triggerAutocompleteEnabledChanged)
        )

        triggerAutocompleteMinPrefixPopup.removeAllItems()
        for length in Self.autocompleteMinPrefixOptions {
            let title = length == TriggerAutocompletePreferences.defaultMinPrefixLength
                ? loc.s("prefs.snippets.autocomplete.minPrefix.defaultOption", length)
                : loc.s("prefs.snippets.autocomplete.minPrefix.option", length)
            triggerAutocompleteMinPrefixPopup.addItem(withTitle: title)
            triggerAutocompleteMinPrefixPopup.lastItem?.representedObject = length
        }
        triggerAutocompleteMinPrefixPopup.target = self
        triggerAutocompleteMinPrefixPopup.action = #selector(triggerAutocompleteMinPrefixChanged)
        triggerAutocompleteMinPrefixPopup.setAccessibilityLabel(loc.s("prefs.snippets.autocomplete.minPrefix"))
        triggerAutocompleteMinPrefixPopup.translatesAutoresizingMaskIntoConstraints = false

        let minPrefixLabel = DevTypeTheme.makeLabel(
            loc.s("prefs.snippets.autocomplete.minPrefix"),
            style: .callout,
            color: DevTypeTheme.textPrimary
        )
        minPrefixLabel.translatesAutoresizingMaskIntoConstraints = false

        let minPrefixRow = PreferenceRowView()
        minPrefixRow.translatesAutoresizingMaskIntoConstraints = false
        minPrefixRow.addSubview(minPrefixLabel)
        minPrefixRow.addSubview(triggerAutocompleteMinPrefixPopup)
        NSLayoutConstraint.activate([
            minPrefixLabel.leadingAnchor.constraint(equalTo: minPrefixRow.leadingAnchor),
            minPrefixLabel.centerYAnchor.constraint(equalTo: minPrefixRow.centerYAnchor),
            triggerAutocompleteMinPrefixPopup.leadingAnchor.constraint(
                greaterThanOrEqualTo: minPrefixLabel.trailingAnchor,
                constant: 12
            ),
            triggerAutocompleteMinPrefixPopup.trailingAnchor.constraint(equalTo: minPrefixRow.trailingAnchor),
            triggerAutocompleteMinPrefixPopup.topAnchor.constraint(equalTo: minPrefixRow.topAnchor),
            triggerAutocompleteMinPrefixPopup.bottomAnchor.constraint(equalTo: minPrefixRow.bottomAnchor)
        ])

        triggerAutocompleteAcceptKeyPopup.removeAllItems()
        for option in TriggerAutocompleteAcceptKey.allCases {
            let title: String
            switch option {
            case .tab:
                title = loc.s("prefs.snippets.autocomplete.acceptKey.tab")
            case .returnKey:
                title = loc.s("prefs.snippets.autocomplete.acceptKey.return")
            case .tabOrReturn:
                title = loc.s("prefs.snippets.autocomplete.acceptKey.tabOrReturn")
            }
            triggerAutocompleteAcceptKeyPopup.addItem(withTitle: title)
            triggerAutocompleteAcceptKeyPopup.lastItem?.representedObject = option.rawValue
        }
        triggerAutocompleteAcceptKeyPopup.target = self
        triggerAutocompleteAcceptKeyPopup.action = #selector(triggerAutocompleteAcceptKeyChanged)
        triggerAutocompleteAcceptKeyPopup.setAccessibilityLabel(loc.s("prefs.snippets.autocomplete.acceptKey"))
        triggerAutocompleteAcceptKeyPopup.translatesAutoresizingMaskIntoConstraints = false

        let acceptKeyLabel = DevTypeTheme.makeLabel(
            loc.s("prefs.snippets.autocomplete.acceptKey"),
            style: .callout,
            color: DevTypeTheme.textPrimary
        )
        acceptKeyLabel.translatesAutoresizingMaskIntoConstraints = false

        let acceptKeyRow = PreferenceRowView()
        acceptKeyRow.translatesAutoresizingMaskIntoConstraints = false
        acceptKeyRow.addSubview(acceptKeyLabel)
        acceptKeyRow.addSubview(triggerAutocompleteAcceptKeyPopup)
        NSLayoutConstraint.activate([
            acceptKeyLabel.leadingAnchor.constraint(equalTo: acceptKeyRow.leadingAnchor),
            acceptKeyLabel.centerYAnchor.constraint(equalTo: acceptKeyRow.centerYAnchor),
            triggerAutocompleteAcceptKeyPopup.leadingAnchor.constraint(
                greaterThanOrEqualTo: acceptKeyLabel.trailingAnchor,
                constant: 12
            ),
            triggerAutocompleteAcceptKeyPopup.trailingAnchor.constraint(equalTo: acceptKeyRow.trailingAnchor),
            triggerAutocompleteAcceptKeyPopup.topAnchor.constraint(equalTo: acceptKeyRow.topAnchor),
            triggerAutocompleteAcceptKeyPopup.bottomAnchor.constraint(equalTo: acceptKeyRow.bottomAnchor)
        ])

        let numberShortcutsRow = makeToggleRow(
            title: loc.s("prefs.snippets.autocomplete.numberShortcuts"),
            toggle: triggerAutocompleteNumberShortcutsSwitch,
            action: #selector(triggerAutocompleteNumberShortcutsChanged)
        )

        let note = DevTypeTheme.makeLabel(
            loc.s("prefs.snippets.autocomplete.hint"),
            style: .micro,
            color: DevTypeTheme.textTertiary,
            wrapping: true
        )
        note.translatesAutoresizingMaskIntoConstraints = false

        refreshTriggerAutocompleteCard()
        stackInCard(card, views: [enableRow, minPrefixRow, acceptKeyRow, numberShortcutsRow, note])
        return card
    }

    private func refreshTriggerAutocompleteCard() {
        let enabled = TriggerAutocompletePreferences.storedEnabled(defaults: defaults)
        triggerAutocompleteEnabledSwitch.state = enabled ? .on : .off
        triggerAutocompleteMinPrefixPopup.isEnabled = enabled
        triggerAutocompleteAcceptKeyPopup.isEnabled = enabled
        triggerAutocompleteNumberShortcutsSwitch.isEnabled = enabled
        triggerAutocompleteNumberShortcutsSwitch.state =
            TriggerAutocompletePreferences.storedNumberShortcutsEnabled(defaults: defaults) ? .on : .off

        let currentMin = TriggerAutocompletePreferences.storedMinPrefixLength(defaults: defaults)
        if let idx = Self.autocompleteMinPrefixOptions.firstIndex(of: currentMin) {
            triggerAutocompleteMinPrefixPopup.selectItem(at: idx)
        } else if let defaultIdx = Self.autocompleteMinPrefixOptions.firstIndex(
            of: TriggerAutocompletePreferences.defaultMinPrefixLength
        ) {
            triggerAutocompleteMinPrefixPopup.selectItem(at: defaultIdx)
        }

        let currentAcceptKey = TriggerAutocompletePreferences.storedAcceptKey(defaults: defaults)
        if let idx = TriggerAutocompleteAcceptKey.allCases.firstIndex(of: currentAcceptKey) {
            triggerAutocompleteAcceptKeyPopup.selectItem(at: idx)
        }
    }

    @objc private func triggerAutocompleteEnabledChanged() {
        let enabled = triggerAutocompleteEnabledSwitch.state == .on
        TriggerAutocompletePreferences.setEnabled(enabled, defaults: defaults)
        if !enabled {
            TriggerAutocompleteCoordinator.shared.dismiss(reason: .disabled)
        }
        refreshTriggerAutocompleteCard()
        notificationCenter.post(name: .devTypePreferencesChanged, object: nil)
    }

    @objc private func triggerAutocompleteMinPrefixChanged() {
        guard let length = triggerAutocompleteMinPrefixPopup.selectedItem?.representedObject as? Int else {
            return
        }
        TriggerAutocompletePreferences.setMinPrefixLength(length, defaults: defaults)
        notificationCenter.post(name: .devTypePreferencesChanged, object: nil)
    }

    @objc private func triggerAutocompleteAcceptKeyChanged() {
        guard let raw = triggerAutocompleteAcceptKeyPopup.selectedItem?.representedObject as? String,
              let key = TriggerAutocompleteAcceptKey(rawValue: raw) else {
            return
        }
        TriggerAutocompletePreferences.setAcceptKey(key, defaults: defaults)
        notificationCenter.post(name: .devTypePreferencesChanged, object: nil)
    }

    @objc private func triggerAutocompleteNumberShortcutsChanged() {
        TriggerAutocompletePreferences.setNumberShortcutsEnabled(
            triggerAutocompleteNumberShortcutsSwitch.state == .on,
            defaults: defaults
        )
        notificationCenter.post(name: .devTypePreferencesChanged, object: nil)
    }

    @objc private func repetitionChanged() {
        guard repetitionSwitch.state == .on else {
            TypedRepetitionPreferences.revokeConsent()
            return
        }
        if TypedRepetitionPreferences.hasCurrentConsent {
            TypedRepetitionPreferences.isEnabled = true
            return
        }
        repetitionSwitch.state = .off
        DevTypeAlert.confirm(
            title: loc.s("prefs.repetition.consent.title"),
            message: loc.s("prefs.repetition.consent.body"),
            confirmTitle: loc.s("prefs.repetition.consent.confirm"),
            cancelTitle: loc.s("common.cancel"),
            style: .informational,
            window: view.window
        ) { [weak self] in
            TypedRepetitionPreferences.grantedConsentVersion =
                TypedRepetitionPreferences.currentConsentVersion
            TypedRepetitionPreferences.isEnabled = true
            self?.repetitionSwitch.state = .on
        }
    }

    @objc private func repetitionForget() {
        TypedRepetitionDetector.shared.forgetAll()
        DevTypeAlert.info(
            title: loc.s("prefs.repetition.forget"),
            message: loc.s("prefs.repetition.forget.done"),
            window: view.window
        )
    }
}

/// Lightweight cancelable progress sheet displayed while iCloud files materialize
/// and images stage during library relocation.
final class RelocationProgressSheet: NSViewController, ThemeReactive {
    private static let presenter = ModalSheetPresenter(context: "RelocationProgress")

    static var isOpen: Bool { presenter.isOpen }

    static func dismiss(afterDismiss: (() -> Void)? = nil) {
        presenter.dismiss(afterDismiss: afterDismiss)
    }

    @discardableResult
    static func present(
        from hostWindow: NSWindow?,
        title: String,
        status: String,
        cancelTitle: String,
        loc: LocalizationManager = .shared,
        announcement: @escaping (String) -> Void = DevTypeAccessibility.announce,
        onCancel: @escaping () -> Void
    ) -> RelocationProgressSheet? {
        guard !presenter.isOpen else { return nil }

        let controller = RelocationProgressSheet(
            title: title,
            status: status,
            cancelTitle: cancelTitle,
            loc: loc,
            announcement: announcement,
            onCancel: onCancel
        )
        let sheetWindow = ModalSheetWindow(contentViewController: controller)
        sheetWindow.styleMask = [.titled]
        sheetWindow.title = title
        sheetWindow.isReleasedWhenClosed = false
        sheetWindow.setAccessibilityTitle(title)
        sheetWindow.setAccessibilityLabel(title)
        controller.configureSheetWindow(sheetWindow)
        DevTypeTheme.styleWindow(sheetWindow, title: title)
        controller.applyTheme(ThemeEngine.shared.snapshot)
        controller.rebuildKeyViewLoop(in: sheetWindow)

        let presented = presenter.present(
            window: sheetWindow,
            controller: controller,
            from: hostWindow,
            teardown: { [weak controller] in
                controller?.spinner.dtBindIndeterminateProgress(isRunning: false)
            },
            onExternalClose: { [weak controller] in
                controller?.cancelClicked()
            },
            initialFocus: { [weak controller] in
                controller?.focusInitialControl()
            }
        )
        guard presented else { return nil }
        controller.spinner.dtBindIndeterminateProgress(isRunning: true)
        controller.announceStatusIfNeeded(status)
        return controller
    }

    private static let baseWidth: CGFloat = 380
    private static let minHeight: CGFloat = 128

    private let sheetTitle: String
    private let initialStatus: String
    private let cancelTitle: String
    private let loc: LocalizationManager
    private let announcement: (String) -> Void
    private let onCancel: () -> Void
    private let keyViewLoopCoordinator = KeyViewLoopCoordinator()

    let spinner = NSProgressIndicator()
    let titleLabel: NSTextField
    let statusLabel: NSTextField
    let cancelButton: CapsuleButton
    private(set) weak var sheetWindow: ModalSheetWindow?
    private var contentWidthConstraint: NSLayoutConstraint?
    private var lastAnnouncedStatus: String?
    private var didCancel = false

    init(
        title: String,
        status: String,
        cancelTitle: String,
        loc: LocalizationManager = .shared,
        announcement: @escaping (String) -> Void = DevTypeAccessibility.announce,
        onCancel: @escaping () -> Void
    ) {
        self.sheetTitle = title
        self.initialStatus = status
        self.cancelTitle = cancelTitle
        self.loc = loc
        self.announcement = announcement
        self.onCancel = onCancel
        self.titleLabel = DevTypeTheme.makeLabel(
            title,
            style: .body,
            weight: .semibold,
            color: DevTypeTheme.textPrimary,
            wrapping: true
        )
        self.statusLabel = DevTypeTheme.makeLabel(
            status,
            style: .caption2,
            color: DevTypeTheme.textSecondary,
            wrapping: true
        )
        self.cancelButton = CapsuleButton(
            title: cancelTitle,
            style: .secondary,
            target: nil,
            action: nil
        )
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func loadView() {
        let content = ThemedSurfaceView(background: { DevTypeTheme.windowBackground })
        let widthConstraint = content.widthAnchor.constraint(equalToConstant: Self.baseWidth)
        widthConstraint.isActive = true
        contentWidthConstraint = widthConstraint

        spinner.style = .spinning
        spinner.controlSize = .regular
        spinner.isIndeterminate = true
        spinner.translatesAutoresizingMaskIntoConstraints = false
        spinner.setAccessibilityLabel(loc.s("prefs.snippets.library.progress.spinnerAccessibility"))

        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        titleLabel.setContentHuggingPriority(.required, for: .vertical)

        statusLabel.translatesAutoresizingMaskIntoConstraints = false
        statusLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        statusLabel.setContentHuggingPriority(.required, for: .vertical)

        cancelButton.target = self
        cancelButton.action = #selector(cancelClicked)
        cancelButton.keyEquivalent = "\u{1b}"
        cancelButton.translatesAutoresizingMaskIntoConstraints = false

        content.addSubview(spinner)
        content.addSubview(titleLabel)
        content.addSubview(statusLabel)
        content.addSubview(cancelButton)

        NSLayoutConstraint.activate([
            spinner.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),
            spinner.topAnchor.constraint(equalTo: content.topAnchor, constant: 22),

            titleLabel.leadingAnchor.constraint(equalTo: spinner.trailingAnchor, constant: 12),
            titleLabel.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
            titleLabel.topAnchor.constraint(equalTo: content.topAnchor, constant: 18),

            statusLabel.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
            statusLabel.trailingAnchor.constraint(equalTo: titleLabel.trailingAnchor),
            statusLabel.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 6),

            cancelButton.topAnchor.constraint(greaterThanOrEqualTo: statusLabel.bottomAnchor, constant: 16),
            cancelButton.topAnchor.constraint(greaterThanOrEqualTo: spinner.bottomAnchor, constant: 16),
            cancelButton.leadingAnchor.constraint(greaterThanOrEqualTo: content.leadingAnchor, constant: 20),
            cancelButton.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
            cancelButton.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -16)
        ])

        view = content
        ThemeEngine.shared.register(self, applyImmediately: false)
    }

    func configureSheetWindow(_ window: ModalSheetWindow) {
        self.sheetWindow = window
        var policy = ModalSheetKeyboardPolicy.form
        policy.returnBehavior = .controlDefault
        policy.commandReturnSubmits = false
        window.keyboardPolicy = policy
        window.cancelHandler = { [weak self] in
            self?.cancelClicked()
        }
    }

    @discardableResult
    func rebuildKeyViewLoop(in window: NSWindow? = nil) -> [NSView] {
        let targetWindow = window ?? (isViewLoaded ? view.window : nil)
        return keyViewLoopCoordinator.update(
            sections: [[cancelButton]],
            in: targetWindow,
            preferredInitialFirstResponder: cancelButton
        )
    }

    func focusInitialControl() {
        guard let window = sheetWindow ?? view.window else { return }
        if KeyViewLoopCoordinator.isEligible(cancelButton) {
            window.makeFirstResponder(cancelButton)
        }
    }

    func applyTheme(_ snapshot: ThemeSnapshot) {
        guard isViewLoaded else { return }
        relayoutToFit(snapshot: snapshot)
    }

    func updateStatus(_ text: String) {
        statusLabel.stringValue = text
        if isViewLoaded {
            relayoutToFit(snapshot: ThemeEngine.shared.snapshot)
        }
        announceStatusIfNeeded(text)
    }

    private func relayoutToFit(snapshot: ThemeSnapshot) {
        let targetWidth = snapshot.scaled(Self.baseWidth)
        contentWidthConstraint?.constant = targetWidth
        view.needsLayout = true
        view.layoutSubtreeIfNeeded()
        let measuredHeight = view.fittingSize.height.isFinite ? ceil(view.fittingSize.height) : 0
        let targetHeight = max(snapshot.scaled(Self.minHeight), measuredHeight)
        let targetSize = NSSize(width: targetWidth, height: targetHeight)
        if let window = sheetWindow ?? view.window {
            window.contentMinSize = targetSize
            window.contentMaxSize = targetSize
            window.setContentSize(targetSize)
        }
        view.layoutSubtreeIfNeeded()
    }

    func dismiss() {
        guard Self.presenter.isPresenting(self) else { return }
        Self.presenter.dismiss()
    }

    private func announceStatusIfNeeded(_ text: String) {
        guard !text.isEmpty, text != lastAnnouncedStatus else { return }
        lastAnnouncedStatus = text
        announcement(text)
    }

    @objc func cancelClicked() {
        guard !didCancel else { return }
        didCancel = true
        cancelButton.isEnabled = false
        onCancel()
    }
}

/// Modal chooser sheet for picking a library backup before opening `LibraryDiffReviewSheet`.
final class BackupRestoreChooserSheet: NSViewController, ThemeReactive {
    enum Action: Equatable {
        case confirm(SnippetStore.LibraryBackup)
        case reveal
        case cancel
    }

    private static let presenter = ModalSheetPresenter(context: "BackupRestoreChooser")

    static var isOpen: Bool { presenter.isOpen }

    static func dismiss(afterDismiss: (() -> Void)? = nil) {
        presenter.dismiss(afterDismiss: afterDismiss)
    }

    @discardableResult
    static func present(
        from hostWindow: NSWindow?,
        title: String? = nil,
        backups: [SnippetStore.LibraryBackup],
        itemTitle: (SnippetStore.LibraryBackup) -> String,
        loc: LocalizationManager = .shared,
        onAction: @escaping (Action) -> Void
    ) -> BackupRestoreChooserSheet? {
        guard !presenter.isOpen else { return nil }

        let titles = backups.map(itemTitle)
        let controller = BackupRestoreChooserSheet(
            backups: backups,
            itemTitles: titles,
            loc: loc,
            onAction: onAction,
            onDismiss: { afterDismiss in
                presenter.dismiss(afterDismiss: afterDismiss)
            }
        )
        let sheetTitle = title ?? loc.s("prefs.snippets.restore")
        let sheetWindow = ModalSheetWindow(contentViewController: controller)
        sheetWindow.styleMask = [.titled, .closable]
        sheetWindow.title = sheetTitle
        sheetWindow.isReleasedWhenClosed = false
        sheetWindow.setAccessibilityTitle(sheetTitle)
        sheetWindow.setAccessibilityLabel(sheetTitle)
        controller.configureSheetWindow(sheetWindow)
        DevTypeTheme.styleWindow(sheetWindow, title: sheetTitle)
        controller.applyTheme(ThemeEngine.shared.snapshot)
        controller.rebuildKeyViewLoop(in: sheetWindow)

        let presented = presenter.present(
            window: sheetWindow,
            controller: controller,
            from: hostWindow,
            onExternalClose: { [weak controller] in
                controller?.finishWithoutDismiss(.cancel)
            },
            initialFocus: { [weak controller] in
                controller?.focusInitialControl()
            }
        )
        return presented ? controller : nil
    }

    private static let baseWidth: CGFloat = 460
    private static let minHeight: CGFloat = 176

    let backups: [SnippetStore.LibraryBackup]
    private let itemTitles: [String]
    private let loc: LocalizationManager
    private let onAction: (Action) -> Void
    private let onDismiss: (((() -> Void)?) -> Void)?
    private let keyViewLoopCoordinator = KeyViewLoopCoordinator()

    let titleLabel: NSTextField
    let messageLabel: NSTextField
    let backupPopup = DevTypeTheme.makePopUpButton()
    let revealButton: CapsuleButton
    let cancelButton: CapsuleButton
    let confirmButton: CapsuleButton
    let footerButtonBar: AdaptiveButtonBar
    private(set) weak var sheetWindow: ModalSheetWindow?
    private var contentWidthConstraint: NSLayoutConstraint?
    private var didFinish = false

    var selectedBackup: SnippetStore.LibraryBackup? {
        let index = backupPopup.indexOfSelectedItem
        guard backups.indices.contains(index), backups[index].snippetCount != nil else {
            return nil
        }
        return backups[index]
    }

    init(
        backups: [SnippetStore.LibraryBackup],
        itemTitles: [String],
        loc: LocalizationManager = .shared,
        onAction: @escaping (Action) -> Void,
        onDismiss: (((() -> Void)?) -> Void)? = nil
    ) {
        self.backups = backups
        self.itemTitles = itemTitles
        self.loc = loc
        self.onAction = onAction
        self.onDismiss = onDismiss
        self.titleLabel = DevTypeTheme.makeLabel(
            loc.s("prefs.snippets.restore"),
            style: .body,
            weight: .semibold,
            color: DevTypeTheme.textPrimary,
            wrapping: true
        )
        self.messageLabel = DevTypeTheme.makeLabel(
            loc.s("prefs.snippets.restore.message"),
            style: .caption2,
            color: DevTypeTheme.textSecondary,
            wrapping: true
        )
        self.revealButton = CapsuleButton(
            title: loc.s("prefs.snippets.restore.reveal"),
            style: .secondary,
            target: nil,
            action: nil
        )
        self.cancelButton = CapsuleButton(
            title: loc.s("common.cancel"),
            style: .secondary,
            target: nil,
            action: nil
        )
        self.confirmButton = CapsuleButton(
            title: loc.s("prefs.snippets.restore.confirm"),
            style: .primary,
            target: nil,
            action: nil
        )
        self.footerButtonBar = AdaptiveButtonBar(
            leadingButtons: [revealButton],
            trailingButtons: [cancelButton, confirmButton],
            layoutMode: .splitFooter,
            horizontalSpacing: 8,
            groupSpacing: 12,
            rowSpacing: 8
        )
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func loadView() {
        let content = ThemedSurfaceView(background: { DevTypeTheme.windowBackground })
        let widthConstraint = content.widthAnchor.constraint(equalToConstant: Self.baseWidth)
        widthConstraint.isActive = true
        contentWidthConstraint = widthConstraint

        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        titleLabel.setContentHuggingPriority(.required, for: .vertical)

        messageLabel.translatesAutoresizingMaskIntoConstraints = false
        messageLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        messageLabel.setContentHuggingPriority(.required, for: .vertical)

        backupPopup.translatesAutoresizingMaskIntoConstraints = false
        backupPopup.autoenablesItems = false
        backupPopup.setAccessibilityLabel(loc.s("prefs.snippets.restore.backupPopupAccessibility"))
        backupPopup.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        backupPopup.target = self
        backupPopup.action = #selector(selectionChanged)
        for (index, backup) in backups.enumerated() {
            let title = itemTitles.indices.contains(index) ? itemTitles[index] : ""
            backupPopup.addItem(withTitle: title)
            backupPopup.lastItem?.isEnabled = backup.snippetCount != nil
        }
        if let firstRestorable = backups.firstIndex(where: { $0.snippetCount != nil }) {
            backupPopup.selectItem(at: firstRestorable)
        }

        revealButton.target = self
        revealButton.action = #selector(revealClicked)
        cancelButton.target = self
        cancelButton.action = #selector(cancelClicked)
        cancelButton.keyEquivalent = "\u{1b}"
        confirmButton.target = self
        confirmButton.action = #selector(confirmClicked)
        confirmButton.keyEquivalent = "\r"
        confirmButton.isEnabled = selectedBackup != nil

        content.addSubview(titleLabel)
        content.addSubview(messageLabel)
        content.addSubview(backupPopup)
        content.addSubview(footerButtonBar)

        NSLayoutConstraint.activate([
            titleLabel.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),
            titleLabel.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
            titleLabel.topAnchor.constraint(equalTo: content.topAnchor, constant: 20),

            messageLabel.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
            messageLabel.trailingAnchor.constraint(equalTo: titleLabel.trailingAnchor),
            messageLabel.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 8),

            backupPopup.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
            backupPopup.trailingAnchor.constraint(equalTo: titleLabel.trailingAnchor),
            backupPopup.topAnchor.constraint(equalTo: messageLabel.bottomAnchor, constant: 14),

            footerButtonBar.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
            footerButtonBar.trailingAnchor.constraint(equalTo: titleLabel.trailingAnchor),
            footerButtonBar.topAnchor.constraint(equalTo: backupPopup.bottomAnchor, constant: 18),
            footerButtonBar.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -16)
        ])

        view = content
        ThemeEngine.shared.register(self, applyImmediately: false)
    }

    func configureSheetWindow(_ window: ModalSheetWindow) {
        self.sheetWindow = window
        var policy = ModalSheetKeyboardPolicy.form
        policy.passthroughActivableControlReturn = true
        window.keyboardPolicy = policy
        window.cancelHandler = { [weak self] in
            self?.cancelClicked()
        }
        window.submitHandler = { [weak self] in
            self?.confirmClicked()
        }
    }

    @discardableResult
    func rebuildKeyViewLoop(in window: NSWindow? = nil) -> [NSView] {
        let targetWindow = window ?? (isViewLoaded ? view.window : nil)
        return keyViewLoopCoordinator.update(
            sections: [
                [backupPopup],
                footerButtonBar.arrangedButtons
            ],
            in: targetWindow,
            preferredInitialFirstResponder: backupPopup
        )
    }

    func focusInitialControl() {
        guard let window = sheetWindow ?? view.window else { return }
        if KeyViewLoopCoordinator.isEligible(backupPopup) {
            window.makeFirstResponder(backupPopup)
        }
    }

    func applyTheme(_ snapshot: ThemeSnapshot) {
        guard isViewLoaded else { return }
        let targetWidth = snapshot.scaled(Self.baseWidth)
        contentWidthConstraint?.constant = targetWidth
        footerButtonBar.invalidateLayout()
        view.needsLayout = true
        view.layoutSubtreeIfNeeded()
        let measuredHeight = view.fittingSize.height.isFinite ? ceil(view.fittingSize.height) : 0
        let targetHeight = max(snapshot.scaled(Self.minHeight), measuredHeight)
        let targetSize = NSSize(width: targetWidth, height: targetHeight)
        if let window = sheetWindow ?? view.window {
            window.contentMinSize = targetSize
            window.contentMaxSize = targetSize
            window.setContentSize(targetSize)
        }
        view.layoutSubtreeIfNeeded()
    }

    @objc private func selectionChanged() {
        confirmButton.isEnabled = selectedBackup != nil
        rebuildKeyViewLoop()
    }

    @objc func confirmClicked() {
        guard let backup = selectedBackup else { return }
        dismissAndFinish(.confirm(backup))
    }

    @objc func revealClicked() {
        dismissAndFinish(.reveal)
    }

    @objc func cancelClicked() {
        dismissAndFinish(.cancel)
    }

    private func dismissAndFinish(_ action: Action) {
        guard !didFinish else { return }
        didFinish = true
        let finish = { [onAction] in
            onAction(action)
        }
        if let onDismiss {
            onDismiss(finish)
        } else {
            finish()
        }
    }

    private func finishWithoutDismiss(_ action: Action) {
        guard !didFinish else { return }
        didFinish = true
        onAction(action)
    }
}

private final class MountRowActionTarget: NSObject {
    private let mountID: UUID
    private let handler: (UUID, AnyObject?) -> Void

    init(mountID: UUID, handler: @escaping (UUID, AnyObject?) -> Void) {
        self.mountID = mountID
        self.handler = handler
    }

    @objc func invoke(_ sender: AnyObject?) {
        handler(mountID, sender)
    }
}
