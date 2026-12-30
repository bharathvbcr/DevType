import AppKit
import ExpanderEngine

// MARK: - General (§4.1 / §4.8)

/// Startup, typing undo, language, update checks and muted apps.
final class GeneralPreferencesViewController: PreferencesPaneViewController {

    private let openAtLoginSwitch = NSSwitch()
    /// Why Open at Login is not simply on or off: waiting for approval, or not installed.
    private let loginItemNote = DevTypeTheme.makeLabel(
        "",
        style: .micro,
        color: DevTypeTheme.textSecondary,
        wrapping: true
    )
    private var loginItemButtons: AdaptiveButtonBar?
    private let loginItem: LoginItemControlling
    private let canRegisterLoginItem: Bool
    private let automaticUpdateSwitch = NSSwitch()
    private let expansionUndoSwitch = NSSwitch()
    private let undoHint = DevTypeTheme.makeLabel(
        "",
        style: .micro,
        color: DevTypeTheme.textTertiary,
        wrapping: true
    )
    private let expansionSoundPopup = DevTypeTheme.makePopUpButton()
    private let expansionToastSwitch = NSSwitch()
    private let voiceOverFeedbackPopup = DevTypeTheme.makePopUpButton()
    private let feedbackCoordinator: ExpansionFeedbackCoordinator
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
    private var updatesButtonsBar: AdaptiveButtonBar?
    private var rollbackButton: CapsuleButton?
    private var rollbackRow: NSStackView?
    private var verifiedBackup: PreviousBackupInfo?
    private var backupRefreshTask: Task<Void, Never>?
    private let operationCenter: AsyncOperationCenter
    private let languagePopup = DevTypeTheme.makePopUpButton()
    let appRulesEditor: AppRulesEditorView

    var deliveryRulesEditor: AppRulesEditorView { appRulesEditor }
    var mutedAppsField: NSTextField { appRulesEditor.bundleIDField }

    init(
        operationCenter: AsyncOperationCenter = .shared,
        ruleStore: AppRuleStore = .shared,
        policyStore: AppInjectionPolicyStore? = nil,
        timingStore: InjectTimingStore = .shared,
        loginItem: LoginItemControlling = LoginItemController.shared,
        canRegisterLoginItem: Bool = ProcessIdentity.shared.isInstalledAtPreferredPath,
        feedbackCoordinator: ExpansionFeedbackCoordinator = .shared
    ) {
        self.loginItem = loginItem
        self.canRegisterLoginItem = canRegisterLoginItem
        self.operationCenter = operationCenter
        self.feedbackCoordinator = feedbackCoordinator
        appRulesEditor = AppRulesEditorView(
            ruleStore: ruleStore,
            legacyPolicyStore: policyStore,
            timingStore: timingStore
        )
        super.init()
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
        loginItemNote.translatesAutoresizingMaskIntoConstraints = false
        let loginItemButtons = AdaptiveButtonBar(buttons: [
            CapsuleButton(
                title: loc.s("login.action.openSettings"),
                symbol: "gearshape",
                style: .secondary,
                target: self,
                action: #selector(openLoginItemSettings)
            )
        ])
        self.loginItemButtons = loginItemButtons
        let appearanceNote = DevTypeTheme.makeLabel(
            loc.s("prefs.general.appearanceNote"),
            style: .micro,
            color: DevTypeTheme.textTertiary,
            wrapping: true
        )
        appearanceNote.translatesAutoresizingMaskIntoConstraints = false
        let accessibilityOptions = AdaptiveButtonBar(buttons: [
            CapsuleButton(
                title: loc.s("prefs.general.accessibilityOptions"),
                symbol: "accessibility",
                target: self,
                action: #selector(openAccessibilityOptions)
            )
        ])
        stackInCard(startupCard, views: [loginRow, loginItemNote, loginItemButtons, appearanceNote, accessibilityOptions])

        let undoCard = makeCard(title: loc.s("prefs.general.typing"), symbol: "keyboard")
        let undoRow = makeToggleRow(
            title: loc.s("prefs.general.undo"), toggle: expansionUndoSwitch,
            action: #selector(expansionUndoChanged)
        )
        undoHint.translatesAutoresizingMaskIntoConstraints = false
        expansionSoundPopup.translatesAutoresizingMaskIntoConstraints = false
        expansionSoundPopup.removeAllItems()
        for cue in ExpansionSoundCue.allCases {
            expansionSoundPopup.addItem(withTitle: loc.s(cue.localizationKey))
            expansionSoundPopup.lastItem?.representedObject = cue.rawValue
        }
        expansionSoundPopup.target = self
        expansionSoundPopup.action = #selector(expansionSoundChanged)
        expansionSoundPopup.setAccessibilityLabel(loc.s("prefs.general.expansionSound"))
        let expansionSoundRow = makeLabeledControlRow(
            title: loc.s("prefs.general.expansionSound"),
            control: expansionSoundPopup
        )
        let expansionSoundHint = DevTypeTheme.makeLabel(
            loc.s("prefs.general.expansionSound.hint"),
            style: .micro,
            color: DevTypeTheme.textTertiary,
            wrapping: true
        )
        expansionSoundHint.translatesAutoresizingMaskIntoConstraints = false
        let expansionToastRow = makeToggleRow(
            title: loc.s("prefs.general.expansionToast"),
            toggle: expansionToastSwitch,
            action: #selector(expansionToastChanged)
        )
        let expansionToastHint = DevTypeTheme.makeLabel(
            loc.s("prefs.general.expansionToast.hint"),
            style: .micro,
            color: DevTypeTheme.textTertiary,
            wrapping: true
        )
        expansionToastHint.translatesAutoresizingMaskIntoConstraints = false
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
        stackInCard(
            undoCard,
            views: [
                undoRow,
                undoHint,
                expansionSoundRow,
                expansionSoundHint,
                expansionToastRow,
                expansionToastHint,
                voiceOverRow,
                voiceOverHint
            ]
        )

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

        // Unified per-app rules (global filter mode, enablement, trigger overrides, delivery rules)
        let appRulesCard = makeCard(
            title: loc.s("prefs.general.appRules"),
            symbol: "slider.horizontal.3"
        )
        let appRulesHint = DevTypeTheme.makeLabel(
            loc.s("prefs.general.appRules.hint"),
            style: .micro,
            color: DevTypeTheme.textTertiary,
            wrapping: true
        )
        appRulesHint.translatesAutoresizingMaskIntoConstraints = false
        stackInCard(appRulesCard, views: [appRulesHint, appRulesEditor])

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

        let updatesButtons = AdaptiveButtonBar(
            buttons: [installUpdateButton, checkNowButton, releaseNotesButton],
            horizontalSpacing: 8,
            rowSpacing: 8
        )
        updatesButtonsBar = updatesButtons
        refreshUpdateCheckButton()
        stackInCard(
            updatesCard,
            views: [updatesRow, updatesNote, updateStatusLabel, updateAlertLabel, updatesButtons, rollbackRow]
        )

        stack.addArrangedSubview(startupCard)
        stack.addArrangedSubview(undoCard)
        stack.addArrangedSubview(languageCard)
        stack.addArrangedSubview(updatesCard)
        stack.addArrangedSubview(appRulesCard)
        pinWidth(
            of: [startupCard, undoCard, languageCard, updatesCard, appRulesCard],
            to: stack
        )
    }

    @objc private func expansionUndoChanged() {
        TextInjectionPipeline.shared.expansionUndoEnabled = expansionUndoSwitch.state == .on
    }

    @objc private func expansionSoundChanged() {
        guard let raw = expansionSoundPopup.selectedItem?.representedObject as? String,
              let selected = ExpansionSoundCue(rawValue: raw) else { return }
        ExpansionFeedbackPreferences.soundCue = selected
        feedbackCoordinator.playSoundCue(selected)
        NotificationCenter.default.post(name: .devTypePreferencesChanged, object: nil)
    }

    @objc private func expansionToastChanged() {
        ExpansionFeedbackPreferences.confirmationToastEnabled = expansionToastSwitch.state == .on
        NotificationCenter.default.post(name: .devTypePreferencesChanged, object: nil)
    }

    @objc private func voiceOverFeedbackChanged() {
        guard let raw = voiceOverFeedbackPopup.selectedItem?.representedObject as? String,
              let selected = VoiceOverFeedbackVerbosity(rawValue: raw) else { return }
        VoiceOverFeedbackPreferences.verbosity = selected
        NotificationCenter.default.post(name: .devTypePreferencesChanged, object: nil)
    }

    @objc private func openAccessibilityOptions() {
        (NSApp.delegate as? AppDelegate)?.openPreferences(nil, tab: .accessibility)
    }

    override func reload() {
        refreshLoginItem()
        automaticUpdateSwitch.state = UpdatePreferences.automaticCheckEnabled ? .on : .off
        expansionUndoSwitch.state = TextInjectionPipeline.shared.expansionUndoEnabled ? .on : .off
        undoHint.stringValue = loc.s("prefs.general.undo.hint", InjectTiming.effectiveUndoWindow)
        let currentSoundCue = ExpansionFeedbackPreferences.soundCue.rawValue
        for (index, cue) in ExpansionSoundCue.allCases.enumerated()
            where cue.rawValue == currentSoundCue {
            expansionSoundPopup.selectItem(at: index)
        }
        expansionToastSwitch.state = ExpansionFeedbackPreferences.confirmationToastEnabled ? .on : .off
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
        appRulesEditor.reload()
    }

    override var refreshesOnSelect: Bool { true }

    /// Re-reads the login item, which the user can approve or switch off in System Settings.
    func refreshLoginItem() {
        guard isViewLoaded else { return }
        let state = loginItem.state
        openAtLoginSwitch.state = state.isRequested ? .on : .off
        // A login item for a copy outside Applications would point at a path that is about to move,
        // but one that is already on can always be turned off.
        openAtLoginSwitch.isEnabled = canRegisterLoginItem || state.isRequested
        switch state {
        case .requiresApproval:
            loginItemNote.stringValue = loc.s("login.waiting.detail")
        case .disabled, .notFound:
            loginItemNote.stringValue = canRegisterLoginItem ? "" : loc.s("login.install.detail")
        case .enabled:
            loginItemNote.stringValue = ""
        }
        loginItemNote.isHidden = loginItemNote.stringValue.isEmpty
        loginItemButtons?.isHidden = state != .requiresApproval
    }

    var openAtLoginSwitchForTesting: NSSwitch { openAtLoginSwitch }
    var loginItemNoteForTesting: NSTextField { loginItemNote }
    var loginItemButtonsForTesting: AdaptiveButtonBar? { loginItemButtons }
    var expansionSoundPopupForTesting: NSPopUpButton { expansionSoundPopup }
    var expansionToastSwitchForTesting: NSSwitch { expansionToastSwitch }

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
        updatesButtonsBar?.invalidateLayout()
    }

    var checkNowButtonForTesting: CapsuleButton? { checkNowButton }
    var installUpdateButtonForTesting: CapsuleButton? { installUpdateButton }
    var releaseNotesButtonForTesting: CapsuleButton? { releaseNotesButton }
    var updatesButtonsBarForTesting: AdaptiveButtonBar? { updatesButtonsBar }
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
        do {
            let state = try loginItem.setEnabled(openAtLoginSwitch.state == .on)
            if state == .requiresApproval {
                DevTypeAccessibility.announce(loc.s("login.waiting.detail"))
            }
        } catch {
            DevTypeAlert.warn(
                title: loc.s("alert.openAtLogin.title"),
                message: loc.s("alert.openAtLogin.message", error.localizedDescription),
                window: view.window
            )
        }
        refreshLoginItem()
    }

    @objc private func openLoginItemSettings() {
        loginItem.openSystemSettings()
    }

    @objc private func languageChanged() {
        guard let raw = languagePopup.selectedItem?.representedObject as? String,
              let language = AppLanguage(rawValue: raw) else { return }
        loc.language = language
    }
}
