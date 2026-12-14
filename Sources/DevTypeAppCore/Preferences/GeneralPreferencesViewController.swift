import AppKit
import ExpanderEngine
import ServiceManagement

// MARK: - General (§4.1 / §4.8)

/// Startup, typing undo, language, update checks and muted apps.
final class GeneralPreferencesViewController: PreferencesPaneViewController {

    private let openAtLoginSwitch = NSSwitch()
    private let automaticUpdateSwitch = NSSwitch()
    private let expansionUndoSwitch = NSSwitch()
    private let voiceOverFeedbackPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let updateStatusLabel = DevTypeTheme.makeLabel(
        "",
        style: .micro,
        color: DevTypeTheme.textTertiary,
        wrapping: true
    )
    private var updateStatusObserver: NSObjectProtocol?
    private var operationObserverToken: UUID?
    private var checkNowButton: CapsuleButton?
    private let operationCenter: AsyncOperationCenter
    private let languagePopup = NSPopUpButton(frame: .zero, pullsDown: false)
    let mutedAppsEditor: AppListEditorView

    var mutedAppsField: NSTextField { mutedAppsEditor.bundleIDField }

    init(operationCenter: AsyncOperationCenter = .shared) {
        self.operationCenter = operationCenter
        let loc = LocalizationManager.shared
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
            for bundleID in bundleIDs {
                AppMuteStore.shared.mute(bundleID)
                DevTypeLog.app.info(
                    "[Prefs] muted \(DevTypeLog.boundedPublicIdentifier(bundleID, label: "bundleID"), privacy: .public)"
                )
            }
            self?.reload()
        }
        mutedAppsEditor.onRemove = { [weak self] bundleIDs in
            for bundleID in bundleIDs {
                AppMuteStore.shared.unmute(bundleID)
            }
            self?.reload()
        }
        updateStatusObserver = NotificationCenter.default.addObserver(
            forName: UpdatePreferences.didChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.refreshUpdateStatusLabel()
        }
        operationObserverToken = operationCenter.addObserver(deliverInitial: false) { [weak self] _ in
            self?.refreshUpdateCheckButton()
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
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

        // Muted apps (§4.8: replaces the index-arithmetic alert)
        let mutedCard = makeCard(title: loc.s("prefs.general.mutedApps"), symbol: "speaker.slash.fill")
        let mutedHint = DevTypeTheme.makeLabel(
            loc.s("prefs.general.mutedApps.hint"),
            style: .micro,
            color: DevTypeTheme.textTertiary,
            wrapping: true
        )
        mutedHint.translatesAutoresizingMaskIntoConstraints = false

        stackInCard(mutedCard, views: [mutedHint, mutedAppsEditor])

        // Updates (§7.5). Off by default — the toggle governs only whether DevType checks on
        // its own; the menu bar's "Check for Updates…" works regardless.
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
        let checkNowButton = CapsuleButton(
            title: loc.s("prefs.general.updates.checkNow"),
            symbol: "arrow.clockwise",
            style: .secondary,
            target: self,
            action: #selector(checkForUpdatesNow)
        )
        self.checkNowButton = checkNowButton
        refreshUpdateCheckButton()
        let updatesButtons = NSStackView(views: [checkNowButton])
        updatesButtons.orientation = .horizontal
        updatesButtons.spacing = 8
        updatesButtons.translatesAutoresizingMaskIntoConstraints = false
        stackInCard(updatesCard, views: [updatesRow, updatesNote, updateStatusLabel, updatesButtons])

        stack.addArrangedSubview(startupCard)
        stack.addArrangedSubview(undoCard)
        stack.addArrangedSubview(languageCard)
        stack.addArrangedSubview(updatesCard)
        stack.addArrangedSubview(mutedCard)
        pinWidth(of: [startupCard, undoCard, languageCard, updatesCard, mutedCard], to: stack)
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
        let current = loc.language.rawValue
        for (index, language) in AppLanguage.allCases.enumerated()
        where language.rawValue == current {
            languagePopup.selectItem(at: index)
        }
        mutedAppsEditor.setItems(AppMuteStore.shared.allMuted().sorted())
        mutedAppsEditor.refreshQuickAction()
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

    private func refreshUpdateCheckButton() {
        guard let checkNowButton else { return }
        let checking = operationCenter.isRunning(.updateCheck)
        checkNowButton.isEnabled = !checking
        checkNowButton.title = loc.s(
            checking ? "prefs.general.updates.checking" : "prefs.general.updates.checkNow"
        )
    }

    var checkNowButtonForTesting: CapsuleButton? { checkNowButton }

    /// Shows the running version plus when a check last *succeeded*.
    ///
    /// "Never checked" is shown until one completes, so a run of failed checks never renders as
    /// a recent successful one.
    private func refreshUpdateStatusLabel() {
        let version = AppVersion.current()?.rawValue ?? "—"
        var lines = [loc.s("prefs.general.updates.currentVersion", version)]
        if let last = UpdatePreferences.lastSuccessfulCheck {
            let formatter = DateFormatter()
            formatter.dateStyle = .medium
            formatter.timeStyle = .short
            lines.append(loc.s("prefs.general.updates.lastChecked", formatter.string(from: last)))
        } else {
            lines.append(loc.s("prefs.general.updates.never"))
        }
        updateStatusLabel.stringValue = lines.joined(separator: " · ")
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
