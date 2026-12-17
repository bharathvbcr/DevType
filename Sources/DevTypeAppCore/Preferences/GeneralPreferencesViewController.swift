import AppKit
import ExpanderEngine
import ServiceManagement

// MARK: - General (§4.1 / §4.8)

/// Startup, typing undo, language, update checks and muted apps.
final class GeneralPreferencesViewController: PreferencesPaneViewController {

    private let openAtLoginSwitch = NSSwitch()
    private let automaticUpdateSwitch = NSSwitch()
    private let expansionUndoSwitch = NSSwitch()
    private let voiceOverFeedbackPopup = DevTypeTheme.makePopUpButton()
    private let updateStatusLabel = DevTypeTheme.makeLabel(
        "",
        style: .micro,
        color: DevTypeTheme.textTertiary,
        wrapping: true
    )
    private let updateAlertLabel = DevTypeTheme.makeLabel(
        "",
        style: .micro,
        color: DevTypeTheme.textSecondary,
        wrapping: true
    )
    private var updateStatusObserver: NSObjectProtocol?
    private var operationObserverToken: UUID?
    private var checkNowButton: CapsuleButton?
    private var installUpdateButton: CapsuleButton?
    private var releaseNotesButton: CapsuleButton?
    private var rollbackButton: CapsuleButton?
    private var rollbackRow: NSStackView?
    private var verifiedBackup: PreviousBackupInfo?
    private var backupRefreshTask: Task<Void, Never>?
    private let operationCenter: AsyncOperationCenter
    private let appMuteStore: AppMuteStore
    private let languagePopup = DevTypeTheme.makePopUpButton()
    let appFilterModeControl: NSSegmentedControl
    private let appAccessHintLabel = DevTypeTheme.makeLabel(
        "",
        style: .micro,
        color: DevTypeTheme.textTertiary,
        wrapping: true
    )
    let mutedAppsEditor: AppListEditorView
    let deliveryRulesEditor: DeliveryRulesEditorView

    var mutedAppsField: NSTextField { mutedAppsEditor.bundleIDField }

    init(
        operationCenter: AsyncOperationCenter = .shared,
        appMuteStore: AppMuteStore = .shared,
        policyStore: AppInjectionPolicyStore = .shared,
        timingStore: InjectTimingStore = .shared
    ) {
        self.operationCenter = operationCenter
        self.appMuteStore = appMuteStore
        let loc = LocalizationManager.shared
        appFilterModeControl = NSSegmentedControl(
            labels: [
                loc.s("prefs.general.appFilterMode.denylist"),
                loc.s("prefs.general.appFilterMode.allowlist")
            ],
            trackingMode: .selectOne,
            target: nil,
            action: nil
        )
        deliveryRulesEditor = DeliveryRulesEditorView(
            policyStore: policyStore,
            timingStore: timingStore
        )
        mutedAppsEditor = AppListEditorView(
            configuration: AppListEditorConfiguration(
                columnIdentifier: "muted",
                tableAccessibilityLabel: loc.s("prefs.general.mutedApps"),
                emptyMessage: loc.s("prefs.general.mutedApps.empty"),
                bundleIDPlaceholder: loc.s("prefs.general.mutedApps.bundleID"),
                quickActionSymbol: "speaker.slash",
                quickActionTitleFormat: { loc.s("prefs.general.muteRecent", $0) },
                noRecentAppTitle: loc.s("applist.noRecentApp"),
                chooseAppTitle: loc.s("appscope.chooseApp"),
                addTitle: loc.s("common.add"),
                removeTitle: loc.s("common.remove"),
                duplicateMessage: loc.s("appscope.bundleID.duplicate"),
                selfExcludedMessage: loc.s("applist.error.selfExcluded")
            )
        )
        super.init()
        mutedAppsEditor.onAdd = { [weak self] bundleIDs in
            guard let self else { return }
            for bundleID in bundleIDs {
                self.appMuteStore.addListed(bundleID)
                DevTypeLog.app.info(
                    "[Prefs] added app rule for \(DevTypeLog.boundedPublicIdentifier(bundleID, label: "bundleID"), privacy: .public)"
                )
            }
            self.reload()
        }
        mutedAppsEditor.onRemove = { [weak self] bundleIDs in
            guard let self else { return }
            for bundleID in bundleIDs {
                self.appMuteStore.removeListed(bundleID)
            }
            self.reload()
        }
        updateStatusObserver = NotificationCenter.default.addObserver(
            forName: UpdatePreferences.didChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.refreshUpdateStatusLabel()
            self?.refreshUpdateCheckButton()
            self?.refreshPreviousBackupAvailability()
        }
        operationObserverToken = operationCenter.addObserver(deliverInitial: false) { [weak self] _ in
            self?.refreshUpdateCheckButton()
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        backupRefreshTask?.cancel()
        if let updateStatusObserver {
            NotificationCenter.default.removeObserver(updateStatusObserver)
        }
        if let operationObserverToken {
            operationCenter.removeObserver(operationObserverToken)
        }
    }

    override func build(into stack: NSStackView) {
        // Startup
        let startupCard = makeCard(title: loc.s("prefs.general.startup"), symbol: "sunrise")
        let loginRow = makeToggleRow(
            title: loc.s("menu.openAtLogin"),
            toggle: openAtLoginSwitch,
            action: #selector(openAtLoginChanged)
        )
        let appearanceNote = DevTypeTheme.makeLabel(
            loc.s("prefs.general.appearanceNote"),
            style: .micro,
            color: DevTypeTheme.textTertiary,
            wrapping: true
        )
        appearanceNote.translatesAutoresizingMaskIntoConstraints = false
        stackInCard(startupCard, views: [loginRow, appearanceNote])

        let undoCard = makeCard(title: loc.s("prefs.general.typing"), symbol: "keyboard")
        let undoRow = makeToggleRow(
            title: loc.s("prefs.general.undo"), toggle: expansionUndoSwitch,
            action: #selector(expansionUndoChanged)
        )
        let undoHint = DevTypeTheme.makeLabel(
            loc.s("prefs.general.undo.hint"), style: .micro,
            color: DevTypeTheme.textTertiary, wrapping: true
        )
        undoHint.translatesAutoresizingMaskIntoConstraints = false
        voiceOverFeedbackPopup.translatesAutoresizingMaskIntoConstraints = false
        voiceOverFeedbackPopup.removeAllItems()
        for mode in VoiceOverFeedbackVerbosity.allCases {
            voiceOverFeedbackPopup.addItem(withTitle: loc.s(mode.localizationKey))
            voiceOverFeedbackPopup.lastItem?.representedObject = mode.rawValue
        }
        voiceOverFeedbackPopup.target = self
        voiceOverFeedbackPopup.action = #selector(voiceOverFeedbackChanged)
        voiceOverFeedbackPopup.setAccessibilityLabel(loc.s("prefs.general.voiceOverFeedback"))
        let voiceOverRow = makeLabeledControlRow(
            title: loc.s("prefs.general.voiceOverFeedback"),
            control: voiceOverFeedbackPopup
        )
        let voiceOverHint = DevTypeTheme.makeLabel(
            loc.s("prefs.general.voiceOverFeedback.hint"),
            style: .micro,
            color: DevTypeTheme.textTertiary,
            wrapping: true
        )
        voiceOverHint.translatesAutoresizingMaskIntoConstraints = false
        stackInCard(undoCard, views: [undoRow, undoHint, voiceOverRow, voiceOverHint])

        // Language (§4.1: was a menu submenu)
        let languageCard = makeCard(title: loc.s("prefs.general.language"), symbol: "globe")
        languagePopup.translatesAutoresizingMaskIntoConstraints = false
        languagePopup.removeAllItems()
        for language in AppLanguage.allCases {
            languagePopup.addItem(withTitle: language.endonym)
            languagePopup.lastItem?.representedObject = language.rawValue
        }
        languagePopup.target = self
        languagePopup.action = #selector(languageChanged)
        languagePopup.setAccessibilityLabel(loc.s("prefs.general.language"))
        let languageNote = DevTypeTheme.makeLabel(
            loc.s("prefs.general.languageNote"),
            style: .micro,
            color: DevTypeTheme.textTertiary,
            wrapping: true
        )
        languageNote.translatesAutoresizingMaskIntoConstraints = false
        stackInCard(languageCard, views: [languagePopup, languageNote])

        // Muted / allowed apps (§4.8: replaces the index-arithmetic alert)
        let mutedCard = makeCard(title: loc.s("prefs.general.mutedApps"), symbol: "speaker.slash.fill")
        appFilterModeControl.translatesAutoresizingMaskIntoConstraints = false
        appFilterModeControl.target = self
        appFilterModeControl.action = #selector(appFilterModeChanged)
        appFilterModeControl.setAccessibilityLabel(loc.s("prefs.general.appFilterMode"))
        let appFilterModeRow = makeLabeledControlRow(
            title: loc.s("prefs.general.appFilterMode"),
            control: appFilterModeControl
        )
        appAccessHintLabel.translatesAutoresizingMaskIntoConstraints = false
        appAccessHintLabel.stringValue = loc.s(
            appMuteStore.mode == .allowlist
                ? "prefs.general.allowlistApps.hint"
                : "prefs.general.mutedApps.hint"
        )

        stackInCard(mutedCard, views: [appFilterModeRow, appAccessHintLabel, mutedAppsEditor])

        // Per-app injection delivery rules (backend + custom paste shortcut)
        let deliveryRulesCard = makeCard(
            title: loc.s("prefs.general.deliveryRules"),
            symbol: "slider.horizontal.3"
        )
        let deliveryRulesHint = DevTypeTheme.makeLabel(
            loc.s("prefs.general.deliveryRules.hint"),
            style: .micro,
            color: DevTypeTheme.textTertiary,
            wrapping: true
        )
        deliveryRulesHint.translatesAutoresizingMaskIntoConstraints = false
        stackInCard(deliveryRulesCard, views: [deliveryRulesHint, deliveryRulesEditor])

        // Updates (§7.5). On by default (opt-out) — the toggle governs only whether DevType
        // checks on its own; the menu bar's "Check for Updates…" works regardless.
        let updatesCard = makeCard(title: loc.s("prefs.general.updates"), symbol: "arrow.down.circle")
        let updatesRow = makeToggleRow(
            title: loc.s("prefs.general.updates.auto"),
            toggle: automaticUpdateSwitch,
            action: #selector(automaticUpdateCheckChanged)
        )
        let updatesNote = DevTypeTheme.makeLabel(
            loc.s("prefs.general.updates.note"),
            style: .micro,
            color: DevTypeTheme.textTertiary,
            wrapping: true
        )
        updatesNote.translatesAutoresizingMaskIntoConstraints = false
        updateStatusLabel.translatesAutoresizingMaskIntoConstraints = false
        updateAlertLabel.translatesAutoresizingMaskIntoConstraints = false
        updateAlertLabel.isHidden = true

        let installUpdateButton = CapsuleButton(
            title: loc.s("prefs.general.updates.installNow"),
            symbol: "arrow.down.circle.fill",
            style: .primary,
            target: self,
            action: #selector(installPendingUpdate)
        )
        installUpdateButton.isHidden = true
        self.installUpdateButton = installUpdateButton

        let checkNowButton = CapsuleButton(
            title: loc.s("prefs.general.updates.checkNow"),
            symbol: "arrow.clockwise",
            style: .secondary,
            target: self,
            action: #selector(checkForUpdatesNow)
        )
        self.checkNowButton = checkNowButton

        let releaseNotesButton = CapsuleButton(
            title: loc.s("prefs.general.updates.viewReleaseNotes"),
            symbol: "doc.text",
            style: .secondary,
            target: self,
            action: #selector(viewInstalledReleaseNotes)
        )
        self.releaseNotesButton = releaseNotesButton

        let rollbackButton = CapsuleButton(
            title: loc.s("prefs.general.updates.rollback"),
            symbol: "arrow.uturn.backward",
            style: .secondary,
            target: self,
            action: #selector(rollbackToPreviousVersion)
        )
        self.rollbackButton = rollbackButton

        let rollbackRow = NSStackView(views: [rollbackButton])
        rollbackRow.orientation = .horizontal
        rollbackRow.spacing = 8
        rollbackRow.translatesAutoresizingMaskIntoConstraints = false
        rollbackRow.isHidden = true
        self.rollbackRow = rollbackRow

        refreshUpdateCheckButton()
        let updatesButtons = NSStackView(views: [installUpdateButton, checkNowButton, releaseNotesButton])
        updatesButtons.orientation = .horizontal
        updatesButtons.spacing = 8
        updatesButtons.translatesAutoresizingMaskIntoConstraints = false
        stackInCard(
            updatesCard,
            views: [updatesRow, updatesNote, updateStatusLabel, updateAlertLabel, updatesButtons, rollbackRow]
        )

        stack.addArrangedSubview(startupCard)
        stack.addArrangedSubview(undoCard)
        stack.addArrangedSubview(languageCard)
        stack.addArrangedSubview(updatesCard)
        stack.addArrangedSubview(mutedCard)
        stack.addArrangedSubview(deliveryRulesCard)
        pinWidth(
            of: [startupCard, undoCard, languageCard, updatesCard, mutedCard, deliveryRulesCard],
            to: stack
        )
    }

    @objc private func expansionUndoChanged() {
        TextInjectionPipeline.shared.expansionUndoEnabled = expansionUndoSwitch.state == .on
    }

    @objc private func voiceOverFeedbackChanged() {
        guard let raw = voiceOverFeedbackPopup.selectedItem?.representedObject as? String,
              let selected = VoiceOverFeedbackVerbosity(rawValue: raw) else { return }
        VoiceOverFeedbackPreferences.verbosity = selected
    }

    override func reload() {
        openAtLoginSwitch.state = SMAppService.mainApp.status == .enabled ? .on : .off
        automaticUpdateSwitch.state = UpdatePreferences.automaticCheckEnabled ? .on : .off
        expansionUndoSwitch.state = TextInjectionPipeline.shared.expansionUndoEnabled ? .on : .off
        let currentVerbosity = VoiceOverFeedbackPreferences.verbosity.rawValue
        for (index, mode) in VoiceOverFeedbackVerbosity.allCases.enumerated()
        where mode.rawValue == currentVerbosity {
            voiceOverFeedbackPopup.selectItem(at: index)
        }
        refreshUpdateStatusLabel()
        refreshUpdateCheckButton()
        refreshPreviousBackupAvailability()
        let current = loc.language.rawValue
        for (index, language) in AppLanguage.allCases.enumerated()
        where language.rawValue == current {
            languagePopup.selectItem(at: index)
        }
        let filterMode = appMuteStore.mode
        appFilterModeControl.selectedSegment = filterMode == .allowlist ? 1 : 0
        appAccessHintLabel.stringValue = loc.s(
            filterMode == .allowlist
                ? "prefs.general.allowlistApps.hint"
                : "prefs.general.mutedApps.hint"
        )
        mutedAppsEditor.setItems(appMuteStore.allMuted().sorted())
        mutedAppsEditor.refreshQuickAction()
        deliveryRulesEditor.reload()
    }

    @objc func appFilterModeChanged() {
        let mode: AppMuteFilterMode = appFilterModeControl.selectedSegment == 1 ? .allowlist : .denylist
        appMuteStore.setMode(mode)
        reload()
    }

    override var refreshesOnSelect: Bool { true }

    @objc private func automaticUpdateCheckChanged() {
        UpdatePreferences.automaticCheckEnabled = automaticUpdateSwitch.state == .on
        refreshUpdateStatusLabel()
    }

    @objc private func checkForUpdatesNow() {
        // Reports every outcome, including failures — the user asked.
        UpdateFlow.checkManually(window: view.window, operationCenter: operationCenter, checker: nil)
    }

    @objc private func installPendingUpdate() {
        UpdateFlow.checkManually(window: view.window, operationCenter: operationCenter, checker: nil)
    }

    @objc private func viewInstalledReleaseNotes() {
        UpdateFlow.presentInstalledReleaseNotes(window: view.window)
    }

    @objc private func rollbackToPreviousVersion() {
        guard let verifiedBackup else { return }
        UpdateFlow.rollbackToPreviousVersion(backup: verifiedBackup, window: view.window)
    }

    private func refreshPreviousBackupAvailability() {
        backupRefreshTask?.cancel()
        backupRefreshTask = Task { @MainActor [weak self] in
            let backup = await UpdateInstaller.shared.verifiedPreviousBackup()
            guard !Task.isCancelled, let self else { return }
            self.verifiedBackup = backup
            if let backup {
                self.rollbackButton?.title = self.loc.s("prefs.general.updates.rollbackVersion", backup.version)
                self.rollbackRow?.isHidden = false
            } else {
                self.rollbackButton?.title = self.loc.s("prefs.general.updates.rollback")
                self.rollbackRow?.isHidden = true
            }
            self.refreshUpdateCheckButton()
        }
    }

    private func refreshUpdateCheckButton() {
        guard let checkNowButton else { return }
        let checking = operationCenter.isRunning(.updateCheck)
        let installing = operationCenter.isRunning(.updateInstall)
        let busy = checking || installing
        let hasFailure = UpdatePreferences.lastAutomaticCheckFailureMessage != nil
        let pending = UpdatePreferences.pendingUpdateVersion()

        checkNowButton.isEnabled = !busy
        if installing {
            checkNowButton.title = loc.s("prefs.general.updates.installing")
        } else if checking {
            checkNowButton.title = loc.s("prefs.general.updates.checking")
        } else if hasFailure {
            checkNowButton.title = loc.s("prefs.general.updates.retryCheck")
        } else {
            checkNowButton.title = loc.s("prefs.general.updates.checkNow")
        }

        if let installUpdateButton {
            installUpdateButton.isHidden = pending == nil
            installUpdateButton.isEnabled = !busy
            if let pending {
                installUpdateButton.title = loc.s("prefs.general.updates.installVersion", pending.releaseCore)
            } else {
                installUpdateButton.title = loc.s("prefs.general.updates.installNow")
            }
        }
        rollbackButton?.isEnabled = !busy
    }

    var checkNowButtonForTesting: CapsuleButton? { checkNowButton }
    var installUpdateButtonForTesting: CapsuleButton? { installUpdateButton }
    var releaseNotesButtonForTesting: CapsuleButton? { releaseNotesButton }
    var rollbackButtonForTesting: CapsuleButton? { rollbackButton }
    var updateStatusLabelForTesting: NSTextField { updateStatusLabel }
    var updateAlertLabelForTesting: NSTextField { updateAlertLabel }

    /// Shows the running version plus when a check last *succeeded*, along with any pending
    /// update or non-intrusive background check failure summary.
    ///
    /// "Never checked" is shown until one completes, so a run of failed checks never renders as
    /// a recent successful one.
    private func refreshUpdateStatusLabel() {
        let version = AppVersion.current()?.rawValue ?? "—"
        var lines = [loc.s("prefs.general.updates.currentVersion", version)]
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short

        if let last = UpdatePreferences.lastSuccessfulCheck {
            lines.append(loc.s("prefs.general.updates.lastChecked", formatter.string(from: last)))
        } else {
            lines.append(loc.s("prefs.general.updates.never"))
        }
        updateStatusLabel.stringValue = lines.joined(separator: " · ")

        var alertLines: [String] = []
        if let pending = UpdatePreferences.pendingUpdateVersion() {
            alertLines.append(loc.s("prefs.general.updates.available", pending.releaseCore))
        }
        if let failureMessage = UpdatePreferences.lastAutomaticCheckFailureMessage {
            if let failureDate = UpdatePreferences.lastAutomaticCheckFailureDate {
                alertLines.append(
                    loc.s(
                        "prefs.general.updates.lastFailureAt",
                        formatter.string(from: failureDate),
                        failureMessage
                    )
                )
            } else {
                alertLines.append(loc.s("prefs.general.updates.lastFailure", failureMessage))
            }
        }
        updateAlertLabel.stringValue = alertLines.joined(separator: "\n")
        updateAlertLabel.isHidden = alertLines.isEmpty
    }

    @objc private func openAtLoginChanged() {
        let service = SMAppService.mainApp
        do {
            if service.status == .enabled {
                try service.unregister()
            } else {
                try service.register()
            }
        } catch {
            DevTypeAlert.warn(
                title: loc.s("alert.openAtLogin.title"),
                message: loc.s("alert.openAtLogin.message", error.localizedDescription),
                window: view.window
            )
        }
        reload()
    }

    @objc private func languageChanged() {
        guard let raw = languagePopup.selectedItem?.representedObject as? String,
              let language = AppLanguage(rawValue: raw) else { return }
        loc.language = language
    }
}
