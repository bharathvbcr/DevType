import AppKit
import Carbon
import ExpanderEngine
import ServiceManagement

/// Shared command definitions used by both `NSApp.mainMenu` and `statusMenu` so
/// titles, selectors, and keyboard shortcuts stay in sync across both surfaces.
struct AppMenuCommand {
    let titleKey: String
    let symbol: String
    let action: Selector
    let keyEquivalent: String
    let modifierMask: NSEvent.ModifierFlags

    static let preferences = AppMenuCommand(
        titleKey: "menu.preferences",
        symbol: "slider.horizontal.3",
        action: #selector(AppDelegate.openPreferences(_:)),
        keyEquivalent: ",",
        modifierMask: [.command]
    )

    static let manageSnippets = AppMenuCommand(
        titleKey: "menu.manage",
        symbol: "square.stack.3d.up",
        action: #selector(AppDelegate.openSnippetManager(_:)),
        keyEquivalent: "M",
        modifierMask: [.command, .shift]
    )

    static let permissionRecovery = AppMenuCommand(
        titleKey: "menu.recovery",
        symbol: "checkmark.shield",
        action: #selector(AppDelegate.openPermissionRecovery(_:)),
        keyEquivalent: "P",
        modifierMask: [.command, .shift]
    )

    static let diagnostics = AppMenuCommand(
        titleKey: "menu.diagnostics",
        symbol: "waveform.path.ecg",
        action: #selector(AppDelegate.openDiagnostics(_:)),
        keyEquivalent: "D",
        modifierMask: [.command, .shift]
    )

    static let quit = AppMenuCommand(
        titleKey: "menu.quit",
        symbol: "power",
        action: #selector(AppDelegate.quitApp(_:)),
        keyEquivalent: "q",
        modifierMask: [.command]
    )

    func makeMenuItem(
        target: AnyObject?,
        loc: LocalizationManager,
        includeIcon: Bool
    ) -> NSMenuItem {
        let menuItem = NSMenuItem(
            title: loc.s(titleKey),
            action: action,
            keyEquivalent: keyEquivalent
        )
        menuItem.target = target
        if includeIcon {
            menuItem.image = DevTypeTheme.menuIcon(symbol)
        }
        if !keyEquivalent.isEmpty {
            menuItem.keyEquivalentModifierMask = modifierMask
        }
        return menuItem
    }
}

extension AppDelegate {

    /// Installs the complete application main menu (App, File, Edit, and Window submenus)
    /// and binds `NSApp.windowsMenu`.
    ///
    /// DevType starts as an `.accessory` app with no NIB-driven main menu and promotes to
    /// `.regular` whenever any titled window opens. Installing the full main menu ensures
    /// standard macOS shortcuts (⌘W, ⌘M, ⌘H, ⌘,, ⌘⇧M, ⌘⇧P, ⌘⇧D, ⌘Q, and Edit commands)
    /// work in every focused titled window and that the visible menu bar is localized.
    func installMainMenu(force: Bool = false) {
        guard let app = NSApp else { return }
        if !force {
            guard app.mainMenu == nil || app.mainMenu?.numberOfItems == 0 else { return }
        }

        let mainMenu = NSMenu()

        // App menu
        let appItem = NSMenuItem()
        mainMenu.addItem(appItem)
        let appMenu = NSMenu(title: "DevType")
        appMenu.addItem(AppMenuCommand.preferences.makeMenuItem(target: self, loc: loc, includeIcon: false))
        appMenu.addItem(.separator())
        appMenu.addItem(AppMenuCommand.manageSnippets.makeMenuItem(target: self, loc: loc, includeIcon: false))
        appMenu.addItem(AppMenuCommand.permissionRecovery.makeMenuItem(target: self, loc: loc, includeIcon: false))
        appMenu.addItem(AppMenuCommand.diagnostics.makeMenuItem(target: self, loc: loc, includeIcon: false))
        appMenu.addItem(.separator())
        let hideItem = NSMenuItem(
            title: loc.s("mainMenu.hideApp"),
            action: #selector(NSApplication.hide(_:)),
            keyEquivalent: "h"
        )
        hideItem.keyEquivalentModifierMask = [.command]
        appMenu.addItem(hideItem)
        let hideOthersItem = NSMenuItem(
            title: systemMenuTitle("Hide Others", fallback: loc.s("mainMenu.hideOthers")),
            action: #selector(NSApplication.hideOtherApplications(_:)),
            keyEquivalent: "h"
        )
        hideOthersItem.keyEquivalentModifierMask = [.command, .option]
        appMenu.addItem(hideOthersItem)
        appMenu.addItem(
            withTitle: systemMenuTitle("Show All", fallback: loc.s("mainMenu.showAll")),
            action: #selector(NSApplication.unhideAllApplications(_:)),
            keyEquivalent: ""
        )
        appMenu.addItem(.separator())
        appMenu.addItem(AppMenuCommand.quit.makeMenuItem(target: self, loc: loc, includeIcon: false))
        appItem.submenu = appMenu

        // File menu
        let fileItem = NSMenuItem()
        mainMenu.addItem(fileItem)
        let fileMenu = NSMenu(title: systemMenuTitle("File", fallback: loc.s("mainMenu.file")))
        let closeItem = NSMenuItem(
            title: systemMenuTitle("Close Window", fallback: loc.s("mainMenu.closeWindow")),
            action: #selector(NSWindow.performClose(_:)),
            keyEquivalent: "w"
        )
        closeItem.keyEquivalentModifierMask = [.command]
        fileMenu.addItem(closeItem)
        fileItem.submenu = fileMenu

        // Edit menu
        let editItem = NSMenuItem()
        mainMenu.addItem(editItem)
        // §6.1: these were English literals. Prefer AppKit's own already-localized
        // menu titles (so they read exactly like every other Mac app in the user's
        // language) and fall back to our tables when the lookup misses.
        let editMenu = NSMenu(title: systemMenuTitle("Edit", fallback: loc.s("edit.menu")))
        editMenu.addItem(
            withTitle: systemMenuTitle("Undo", fallback: loc.s("edit.undo")),
            action: Selector(("undo:")),
            keyEquivalent: "z"
        )
        let redoItem = NSMenuItem(
            title: systemMenuTitle("Redo", fallback: loc.s("edit.redo")),
            action: Selector(("redo:")),
            keyEquivalent: "Z"
        )
        redoItem.keyEquivalentModifierMask = [.command, .shift]
        editMenu.addItem(redoItem)
        editMenu.addItem(.separator())
        editMenu.addItem(
            withTitle: systemMenuTitle("Cut", fallback: loc.s("edit.cut")),
            action: #selector(NSText.cut(_:)),
            keyEquivalent: "x"
        )
        editMenu.addItem(
            withTitle: systemMenuTitle("Copy", fallback: loc.s("edit.copy")),
            action: #selector(NSText.copy(_:)),
            keyEquivalent: "c"
        )
        editMenu.addItem(
            withTitle: systemMenuTitle("Paste", fallback: loc.s("edit.paste")),
            action: #selector(NSText.paste(_:)),
            keyEquivalent: "v"
        )
        editMenu.addItem(
            withTitle: systemMenuTitle("Delete", fallback: loc.s("edit.delete")),
            action: #selector(NSText.delete(_:)),
            keyEquivalent: ""
        )
        editMenu.addItem(.separator())
        editMenu.addItem(
            withTitle: systemMenuTitle("Select All", fallback: loc.s("edit.selectAll")),
            action: #selector(NSText.selectAll(_:)),
            keyEquivalent: "a"
        )
        editItem.submenu = editMenu

        // Window menu
        let windowItem = NSMenuItem()
        mainMenu.addItem(windowItem)
        let windowMenu = NSMenu(title: systemMenuTitle("Window", fallback: loc.s("mainMenu.window")))
        let minimizeItem = NSMenuItem(
            title: systemMenuTitle("Minimize", fallback: loc.s("mainMenu.minimize")),
            action: #selector(NSWindow.performMiniaturize(_:)),
            keyEquivalent: "m"
        )
        minimizeItem.keyEquivalentModifierMask = [.command]
        windowMenu.addItem(minimizeItem)
        windowMenu.addItem(
            withTitle: systemMenuTitle("Zoom", fallback: loc.s("mainMenu.zoom")),
            action: #selector(NSWindow.performZoom(_:)),
            keyEquivalent: ""
        )
        windowMenu.addItem(.separator())
        windowMenu.addItem(
            withTitle: systemMenuTitle("Bring All to Front", fallback: loc.s("mainMenu.bringAllToFront")),
            action: #selector(NSApplication.arrangeInFront(_:)),
            keyEquivalent: ""
        )
        windowItem.submenu = windowMenu

        app.mainMenu = mainMenu
        app.windowsMenu = windowMenu
    }

    /// §6.1: AppKit ships localized menu-command strings. `localizedString(forKey:
    /// value:table:)` returns `value` when the key is absent, so a miss quietly
    /// falls through to DevType's own translation rather than to English.
    ///
    /// When the user selects an explicit in-app language (`en`, `ja`, `ko`), look up
    /// AppKit's matching `.lproj` bundle so switching languages updates every menu title
    /// immediately regardless of the macOS system locale.
    private func systemMenuTitle(_ key: String, fallback: String) -> String {
        guard let appKit = Bundle(identifier: "com.apple.AppKit") else { return fallback }
        if loc.language == .system {
            return appKit.localizedString(forKey: key, value: fallback, table: "Menus")
        }
        let code = loc.effectiveLanguageCode()
        if let lprojPath = appKit.path(forResource: code, ofType: "lproj"),
           let localizedBundle = Bundle(path: lprojPath) {
            return localizedBundle.localizedString(forKey: key, value: fallback, table: "Menus")
        }
        return fallback
    }

    /// Automatic launch/activation retries run away from the main thread because securityd may
    /// stall. Their completion still has to invalidate the visible Advanced pane; without this,
    /// the store can be healthy while Preferences indefinitely shows an earlier cleanup failure.
    func requestOrphanSecretCleanupRetryRefreshingPreferences() {
        SnippetStore.shared.requestOrphanSecretCleanupRetry { _ in
            DispatchQueue.main.async {
                guard PreferencesWindowController.shared.window?.isVisible == true else { return }
                PreferencesWindowController.shared.refreshMaintenanceState()
            }
        }
    }

    func wireTapHealth() {
        EventTapEngine.shared.onTapHealthChanged = { [weak self] in
            let running = EventTapEngine.shared.isTapRunning
            DevTypeLog.eventTap.notice(
                "[EventTap] health callback tapRunning=\(running, privacy: .public)"
            )
            self?.lastTapStartFailed = !running
            // Re-probe TCC so a revoke becomes Needs Permissions instead of a stuck Tap Failed.
            let snapshot = PermissionProbe().snapshot()
            PermissionCoordinator.shared.refresh(
                presentTapFailureAlert: !running && !snapshot.blocksDefaultEventTap
            )
            self?.refreshStatusItemUI()
        }
    }

    /// Non-activating toast and VoiceOver cue when secure clipboard paste leaves the payload for a manual ⌘V.
    func wireSecureClipboardPasteHint() {
        TextInjectionPipeline.shared.onSecureClipboardManualPasteHint = { [weak self] in
            let message = LocalizationManager.shared.s(TextInjectionPipeline.secureClipboardManualPasteHintKey)
            DevTypeLog.app.notice("[App] \(message, privacy: .public)")
            ToastPanel.show(
                message,
                symbol: "doc.on.clipboard.fill",
                preempt: true
            )
            self?.refreshStatusItemUI()
        }
        // A replace refused because its selection was gone. The pipeline already put the result on
        // the clipboard; without this toast the user would see nothing happen and assume the
        // transform failed.
        TextInjectionPipeline.shared.onSelectionReplaceRefused = { copied in
            let key = copied
                ? TextInjectionPipeline.selectionReplaceRefusedHintKey
                : TextInjectionPipeline.selectionReplaceRefusedNoCopyHintKey
            ToastPanel.show(
                LocalizationManager.shared.s(key),
                symbol: copied ? "doc.on.clipboard.fill" : "exclamationmark.triangle.fill",
                tone: .warning,
                preempt: true
            )
        }
        // A replace whose ⌘V went out but whose result was not found in the field. The result is
        // on the clipboard; the toast is how the user learns the transform did not simply vanish.
        TextInjectionPipeline.shared.onReplaceNotLanded = { copied in
            let key = copied
                ? TextInjectionPipeline.replaceNotLandedHintKey
                : TextInjectionPipeline.replaceNotLandedNoCopyHintKey
            ToastPanel.show(
                LocalizationManager.shared.s(key),
                symbol: copied ? "doc.on.clipboard.fill" : "exclamationmark.triangle.fill",
                tone: .warning,
                preempt: true
            )
        }
    }

    func handleCoordinatorStatus(_ status: PermissionCoordinator.Status) {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in self?.handleCoordinatorStatus(status) }
            return
        }

        for signal in activityTransitionTracker.signals(for: status) {
            ActivityHistoryStore.publish(signal)
        }

        if status.tapRunning {
            lastTapStartFailed = false
        }
        let identity = ProcessIdentity.shared
        if ProcessIdentity.promoteDeferredOnboardingIfReady(
            canUseAX: status.snapshot.canUseAX,
            canListenTap: status.snapshot.canListenTap,
            cdHash: identity.cachedCodeDirectoryHash,
            path: identity.bundlePath,
            designatedRequirement: identity.cachedDesignatedRequirementString,
            cdHashLoadFinished: identity.hasResolvedIdentityForCurrentPath
        ) {
            DevTypeLog.permission.info(
                "[Permission] deferred onboarding promoted to completed after live status refresh"
            )
            if PreferencesWindowController.shared.window?.isVisible == true {
                PreferencesWindowController.shared.refreshPermissionState()
            }
        }
        ProcessIdentity.upgradeOnboardingPostureIfNeeded(canListenTap: status.snapshot.canListenTap)
        if let loss = activityTransitionTracker.expansionLoss(
            for: status,
            isSetupComplete: ProcessIdentity.onboardingPosture() == .completedFull
        ), !isPermissionRecoveryVisible, !isOnboardingVisible {
            // Both windows already show each permission; a message over them would say it twice.
            expansionLossPresenter(loss)
        }
        if isPermissionRecoveryVisible,
           let recovery = permissionWindowController?.contentViewController as? PermissionRecoveryController {
            recovery.applyCoordinatorStatus(status)
        }
        refreshStatusItemUI()
        NotificationCenter.default.post(name: .devTypeLiveStatusChanged, object: nil)
    }

    /// A message rather than the Recovery window: opening a window here would take the keyboard
    /// away from whatever the user is typing in.
    nonisolated static func presentExpansionLoss(_ loss: ActivityTransitionTracker.ExpansionLoss) {
        let loc = LocalizationManager.shared
        switch loss {
        case .lost(let kinds):
            let copy = PermissionCopy.localized(using: loc)
            let names = kinds.map { copy.settingsToggleDisplayName(for: $0) }.joined(separator: ", ")
            ToastPanel.show(
                loc.s("toast.expansionLost.title", names),
                detail: loc.s("toast.expansionLost.detail"),
                symbol: "exclamationmark.triangle.fill",
                tone: .warning,
                preempt: true
            )
        case .restored:
            ToastPanel.show(loc.s("toast.expansionRestored"), tone: .success)
        }
    }

    func presentOnboardingOrRecoveryIfNeeded() {
        let snapshot = PermissionProbe().snapshot()
        let identity = ProcessIdentity.shared
        if ProcessIdentity.promoteDeferredOnboardingIfReady(
            canUseAX: snapshot.canUseAX,
            canListenTap: snapshot.canListenTap,
            cdHash: identity.cachedCodeDirectoryHash,
            path: identity.bundlePath,
            designatedRequirement: identity.cachedDesignatedRequirementString,
            cdHashLoadFinished: identity.hasResolvedIdentityForCurrentPath
        ) {
            DevTypeLog.permission.info(
                "[Permission] deferred onboarding promoted to completed (Accessibility and Input Monitoring granted)"
            )
            if PreferencesWindowController.shared.window?.isVisible == true {
                PreferencesWindowController.shared.refreshPermissionState()
            }
            refreshStatusItemUI()
        }
        ProcessIdentity.upgradeOnboardingPostureIfNeeded(canListenTap: snapshot.canListenTap)

        if ProcessIdentity.consumeReopenSetupOnLaunch(defaults: onboardingDefaults) {
            DevTypeLog.permission.info("[Permission] UI → return to Setup, which was open when DevType quit")
            presentSetupOnce()
            return
        }

        let posture = ProcessIdentity.onboardingPosture()
        let onboardingDeferred = ProcessIdentity.isOnboardingDeferred()
        let identityChanged = ProcessIdentity.shouldReOnboardForIdentityChange(
            currentCDHash: identity.cachedCodeDirectoryHash,
            currentPath: identity.bundlePath,
            currentDesignatedRequirement: identity.cachedDesignatedRequirementString
        )
        let decision = PermissionLaunchRouter.decide(
            snapshot: snapshot,
            posture: posture,
            identityChanged: identityChanged,
            versionChanged: launchedAfterVersionChange,
            onboardingDismissedThisLaunch: onboardingDismissedThisLaunch
        )

        DevTypeLog.permission.info(
            "[Permission] launch UI decision=\(String(describing: decision), privacy: .public) posture=\(posture.rawValue, privacy: .public) onboardingDeferred=\(onboardingDeferred, privacy: .public) identityChanged=\(identityChanged, privacy: .public) versionChanged=\(self.launchedAfterVersionChange, privacy: .public) \(DevTypeLog.snapshotSummary(snapshot), privacy: .public)"
        )

        switch decision {
        case .none:
            return
        case .openOnboarding:
            presentSetupOnce()
        case .openRecovery:
            // This runs twice per launch, and Setup covers the same permissions as Recovery.
            if isOnboardingVisible || onboardingPresentationInFlight { return }
            guard !isPermissionRecoveryVisible else { return }
            DevTypeLog.permission.info(
                "[Permission] UI → present recovery (\(DevTypeLog.snapshotSummary(snapshot), privacy: .public))"
            )
            DispatchQueue.main.async { [weak self] in
                self?.openPermissionRecovery(nil)
            }
        case .reconcileIdentity:
            reconcileOnboardingIdentityAfterLaunch(identity: identity, snapshot: snapshot)
        }
    }

    /// Opens Setup unless it is open or already on its way: launch and the CDHash callback can
    /// both ask on the same run loop.
    private func presentSetupOnce() {
        if isOnboardingVisible || onboardingPresentationInFlight {
            DevTypeLog.permission.debug(
                "[Permission] UI → skip duplicate onboarding schedule (single-flight)"
            )
            return
        }
        DevTypeLog.permission.info("[Permission] UI → present onboarding")
        onboardingPresentationInFlight = true
        DispatchQueue.main.async { [weak self] in
            self?.openOnboarding()
        }
    }

    private func reconcileOnboardingIdentityAfterLaunch(
        identity: ProcessIdentity,
        snapshot: PermissionSnapshot
    ) {
        let path = identity.bundlePath
        let hash = identity.cachedCodeDirectoryHash
        let requirement = identity.cachedDesignatedRequirementString
        if let hash, !hash.isEmpty {
            ProcessIdentity.updateOnboardingIdentity(
                cdHash: hash,
                path: path,
                designatedRequirement: requirement
            )
            DevTypeLog.identity.info(
                "[Identity] identity marker changed but required grants still valid — updated stored onboarding identity (no Recovery)"
            )
        } else {
            DevTypeLog.identity.notice(
                "[Identity] identity marker changed; hash still loading — deferring stored identity update"
            )
            ProcessIdentity.shared.refreshCDHashAsync { resolved in
                guard let resolved, !resolved.isEmpty else { return }
                ProcessIdentity.updateOnboardingIdentity(
                    cdHash: resolved,
                    path: ProcessIdentity.shared.bundlePath,
                    designatedRequirement: ProcessIdentity.shared.cachedDesignatedRequirementString
                )
                DevTypeLog.identity.info(
                    "[Identity] deferred onboarding identity update after CDHash load"
                )
            }
        }
        PermissionCoordinator.shared.refresh(presentTapFailureAlert: !snapshot.blocksDefaultEventTap)
    }
}
