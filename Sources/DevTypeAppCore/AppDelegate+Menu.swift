import AppKit
import Carbon
import ExpanderEngine
import ServiceManagement

extension AppDelegate {

    // MARK: - Menu bar

    func setupStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem?.button {
            button.image = DevTypeTheme.statusItemImage(
                badge: (.paused, DevTypeTheme.statusGray),
                accessibilityLabel: loc.s("status.paused")
            )
            button.imagePosition = .imageOnly
            // §5.1: the app's only permanent affordance used to set image +
            // imagePosition and nothing else — completely unlabeled over AX.
            button.setAccessibilityRole(NSAccessibility.Role.menuButton)
            button.setAccessibilityLabel(loc.s("ax.status.item"))
            button.setAccessibilityHelp(loc.s("ax.status.item.help", loc.s("status.paused")))
        }
        statusMenu = buildMenu()
        if let button = statusItem?.button {
            statusItemInteraction = StatusItemInteraction(
                button: button,
                offersCopySecret: { [weak self] in
                    // Honor the visible action even if the click releases Secure Input.
                    self?.statusItemContext.offersCopySecret == true
                        || AXContextChecker.isSecureEventInputEnabledLive()
                },
                offersStopSpeaking: { [weak self] in
                    self?.statusItemContext.offersStopSpeaking == true
                },
                openSearchSecrets: { [weak self] in self?.openSecretSearch(nil) },
                stopSpeaking: { [weak self] in self?.stopSpeaking(nil) },
                openMenu: { [weak self] button in self?.showStatusMenu(from: button) },
                canOpenMenu: { [weak self] in self?.statusItemContext.menuIsOpen != true },
                loc: loc
            )
        }
        // Do not refresh here — Listen+AX can already be granted while the tap is not
        // installed yet. Refreshing would flash Tap Failed before coordinator.start().
    }

    /// "Complete Setup…" is offered until onboarding completes, and not while Setup is already
    /// on screen (Troubleshooting › Setup Wizard… stays available either way).
    var shouldOfferCompleteSetupMenuItem: Bool {
        !ProcessIdentity.isOnboardingCompleted(defaults: onboardingDefaults) && !isOnboardingVisible
    }

    /// Complete Setup leads to the same permissions, so the two never show together.
    static func offersFixPermissions(display: EngineDisplayStatus, offersCompleteSetup: Bool) -> Bool {
        guard !offersCompleteSetup else { return false }
        switch display {
        case .needsPermissions, .tapFailed: return true
        case .active, .secure, .paused: return false
        }
    }

    func rebuildMenu() {
        guard !statusItemContext.menuIsOpen else {
            menuRebuildPending = true
            refreshStatusItemUI()
            return
        }
        menuRebuildPending = false
        statusMenu = buildMenu()
        statusItemInteraction?.refreshAccessibilityActions()
        refreshStatusItemUI()
    }

    private func makeMenuHeaderView() -> NSView {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0.0"
        let wrapper = NSView(frame: NSRect(x: 0, y: 0, width: 252, height: 58))

        let logo = ThemedImageView(
            border: { DevTypeTheme.accent.withAlphaComponent(0.40) },
            borderWidth: 1,
            cornerRadius: 8,
            masksToBounds: true
        )
        logo.translatesAutoresizingMaskIntoConstraints = false
        logo.imageScaling = .scaleProportionallyUpOrDown
        logo.image = DevTypeTheme.load3DLogoImage(size: NSSize(width: 34, height: 34))

        let titleLabel = DevTypeTheme.makeLabel("DevType", style: .body, weight: .bold, color: DevTypeTheme.textPrimary)
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        let versionLabel = DevTypeTheme.makeLabel("v\(version)", style: .tiny, weight: .medium, color: DevTypeTheme.textTertiary)
        versionLabel.translatesAutoresizingMaskIntoConstraints = false

        let pill = PillBadgeView(text: loc.s("status.active"), tint: DevTypeTheme.statusGreen, showsDot: true)
        menuHeaderStatusPill = pill

        wrapper.addSubview(logo)
        wrapper.addSubview(titleLabel)
        wrapper.addSubview(versionLabel)
        wrapper.addSubview(pill)

        NSLayoutConstraint.activate([
            logo.leadingAnchor.constraint(equalTo: wrapper.leadingAnchor, constant: 14),
            logo.centerYAnchor.constraint(equalTo: wrapper.centerYAnchor),
            logo.widthAnchor.constraint(equalToConstant: 34),
            logo.heightAnchor.constraint(equalToConstant: 34),

            titleLabel.leadingAnchor.constraint(equalTo: logo.trailingAnchor, constant: 10),
            titleLabel.topAnchor.constraint(equalTo: logo.topAnchor, constant: 1),

            versionLabel.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
            versionLabel.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 1),

            pill.trailingAnchor.constraint(equalTo: wrapper.trailingAnchor, constant: -10),
            pill.centerYAnchor.constraint(equalTo: wrapper.centerYAnchor),
            pill.leadingAnchor.constraint(greaterThanOrEqualTo: titleLabel.trailingAnchor, constant: 8)
        ])
        // §5.1: a custom `NSMenuItem.view` is AX-invisible unless it is labelled.
        // Collapse the lockup into one utterance carrying version + status.
        wrapper.dtHideSubviewsFromAccessibility()
        wrapper.dtApplyAccessibility(
            role: NSAccessibility.Role.group,
            label: loc.s("ax.menu.header", version, loc.s("status.active"))
        )
        menuHeaderAccessibilityHost = wrapper
        menuHeaderVersion = version
        return wrapper
    }

    private func buildMenu() -> NSMenu {
        let menu = NSMenu()
        let headerItem = NSMenuItem()
        headerItem.view = makeMenuHeaderView()
        menu.addItem(headerItem)
        menu.addItem(NSMenuItem.separator())

        let activeOperations = MainActor.assumeIsolated {
            AsyncOperationCenter.shared.operations
        }
        renderedMenuOperationIDs = activeOperations.map(\.id)
        menuOperationRowViews = [:]
        if !activeOperations.isEmpty {
            let sectionTitle = NSMenuItem(
                title: "\(loc.s("activity.ops.header")) (\(activeOperations.count))",
                action: nil,
                keyEquivalent: ""
            )
            sectionTitle.isEnabled = false
            menu.addItem(sectionTitle)

            for operation in activeOperations {
                let rowItem = NSMenuItem()
                let rowView = MainActor.assumeIsolated {
                    MenuBarOperationRowView(operation: operation, loc: loc)
                }
                rowItem.view = rowView
                menuOperationRowViews[operation.id] = rowView
                menu.addItem(rowItem)
                if operation.isCancellable {
                    let cancelItem = NSMenuItem(
                        title: loc.s("ax.activity.cancel", operation.title),
                        action: #selector(cancelActiveOperation(_:)),
                        keyEquivalent: ""
                    )
                    cancelItem.target = self
                    cancelItem.image = DevTypeTheme.menuIcon("xmark.circle")
                    cancelItem.representedObject = operation.id
                    menu.addItem(cancelItem)
                }
            }
            menu.addItem(NSMenuItem.separator())
        }

        func item(
            _ title: String,
            _ symbol: String,
            _ action: Selector,
            key: String = "",
            modifiers: NSEvent.ModifierFlags = .command
        ) -> NSMenuItem {
            let menuItem = NSMenuItem(title: title, action: action, keyEquivalent: key)
            menuItem.target = self
            menuItem.image = DevTypeTheme.menuIcon(symbol)
            if !key.isEmpty { menuItem.keyEquivalentModifierMask = modifiers }
            return menuItem
        }

        let isPaused = speechPlaybackState == .paused
        let pauseResumeItem = item(
            loc.s(isPaused ? "menu.resumeSpeaking" : "menu.pauseSpeaking"),
            isPaused ? "play.circle.fill" : "pause.circle.fill",
            #selector(togglePauseSpeaking(_:)),
            key: hotkeyManager.pauseResumeSpeechShortcut?.menuKeyEquivalent ?? "",
            modifiers: hotkeyManager.pauseResumeSpeechShortcut?.menuModifierFlags ?? []
        )
        pauseResumeItem.isHidden = !speechPlaybackState.isActive
        menu.addItem(pauseResumeItem)
        pauseResumeSpeakingMenuItem = pauseResumeItem

        let stopSpeakingItem = item(
            loc.s("menu.stopSpeaking"),
            "speaker.wave.2.fill",
            #selector(stopSpeaking(_:))
        )
        stopSpeakingItem.isHidden = !speechPlaybackState.isActive
        menu.addItem(stopSpeakingItem)
        stopSpeakingMenuItem = stopSpeakingItem

        let completeSetupItem = item(
            loc.s("menu.completeSetup"),
            "sparkles",
            #selector(openOnboarding(_:))
        )
        completeSetupItem.isHidden = !shouldOfferCompleteSetupMenuItem
        menu.addItem(completeSetupItem)
        completeSetupMenuItem = completeSetupItem

        // `refreshStatusItemUI` runs at the end of every rebuild and decides whether it shows.
        let fixPermissionsItem = item(
            loc.s("menu.fixPermissions"),
            "lock.shield",
            #selector(openPermissionRecovery(_:))
        )
        fixPermissionsItem.isHidden = true
        menu.addItem(fixPermissionsItem)
        fixPermissionsMenuItem = fixPermissionsItem

        // §4.1: ⌘, is the platform convention for settings. It used to open the
        // snippet manager; the manager moves to ⌘⇧M.
        menu.addItem(AppMenuCommand.preferences.makeMenuItem(target: self, loc: loc, includeIcon: true))
        menu.addItem(AppMenuCommand.manageSnippets.makeMenuItem(target: self, loc: loc, includeIcon: true))
        let inlineItem = item(
            loc.s("menu.inlineSearch"),
            "magnifyingglass",
            #selector(toggleInlineSearch(_:)),
            key: hotkeyManager.inlineSearchShortcut?.menuKeyEquivalent ?? "",
            modifiers: hotkeyManager.inlineSearchShortcut?.menuModifierFlags ?? []
        )
        menu.addItem(inlineItem)
        inlineSearchMenuItem = inlineItem

        let dictationItem = item(
            loc.s("menu.smartDictation"),
            "waveform.and.mic",
            #selector(startSmartDictation(_:)),
            key: hotkeyManager.voiceShortcut?.menuKeyEquivalent ?? "",
            modifiers: hotkeyManager.voiceShortcut?.menuModifierFlags ?? []
        )
        menu.addItem(dictationItem)
        smartDictationMenuItem = dictationItem

        let focusHUDItem = item(
            loc.s("menu.focusVoiceHUD"),
            "keyboard",
            #selector(focusVoiceHUD(_:))
        )
        focusHUDItem.isHidden = !voiceHUDIsVisible()
        menu.addItem(focusHUDItem)
        focusVoiceHUDMenuItem = focusHUDItem

        let focusActivityHUDItem = item(
            loc.s("menu.focusActivityHUD"),
            "keyboard",
            #selector(focusActivityHUD(_:)),
            key: hotkeyManager.focusActivityHUDShortcut?.menuKeyEquivalent ?? "",
            modifiers: hotkeyManager.focusActivityHUDShortcut?.menuModifierFlags ?? []
        )
        focusActivityHUDItem.isHidden = !activityHUDCanFocus()
        menu.addItem(focusActivityHUDItem)
        focusActivityHUDMenuItem = focusActivityHUDItem

        menu.addItem(item(
            loc.s("menu.dictationHistory"),
            "waveform.badge.magnifyingglass",
            #selector(openDictationHistory(_:))
        ))

        let studioItem = item(
            loc.s("menu.transcriptionStudio"),
            "waveform.badge.plus",
            #selector(openTranscriptionStudio(_:))
        )
        menu.addItem(studioItem)
        transcriptionStudioMenuItem = studioItem

        let speakItem = item(
            loc.s("menu.speakSelection"),
            "speaker.wave.2",
            #selector(toggleSpeakSelection(_:)),
            key: hotkeyManager.speakSelectionShortcut?.menuKeyEquivalent ?? "",
            modifiers: hotkeyManager.speakSelectionShortcut?.menuModifierFlags ?? []
        )
        speakItem.isEnabled = speechController.isSpeechSynthesisEnabled
        menu.addItem(speakItem)
        speakSelectionMenuItem = speakItem
        let undoAIItem = item(
            loc.s("palette.ai.undo"),
            "arrow.uturn.backward.circle",
            #selector(undoLastAI(_:))
        )
        undoAIItem.isHidden = !AIUndoStore.hasUndo
        menu.addItem(undoAIItem)
        undoAIMenuItem = undoAIItem
        let showLastMessageItem = item(
            loc.s("menu.showLastMessage"),
            "text.bubble",
            #selector(showLastMessage(_:))
        )
        showLastMessageItem.isHidden = !ToastPanel.hasLastImportantMessage
        menu.addItem(showLastMessageItem)
        showLastMessageMenuItem = showLastMessageItem
        // The two secure-field routes. Neither needs a keystroke DevType has to observe: the menu
        // is driven by the mouse, the clipboard write is an API call, and the ⌘V is the user's own
        // key going to their own app. That is the whole reason these exist — inside a password
        // field Secure Input withholds keyboard events from our tap *and* from hotkey
        // registration, so the palette shortcut above simply never fires there.
        menu.addItem(item(
            loc.s("menu.copySnippet"),
            "doc.on.clipboard",
            #selector(openCopyPalette(_:))
        ))

        let secretsItem = NSMenuItem(title: loc.s("menu.copySecret"), action: nil, keyEquivalent: "")
        secretsItem.image = DevTypeTheme.menuIcon("key.fill")
        let secretsMenu = NSMenu()
        secretsItem.submenu = secretsMenu
        secretsSubmenu = secretsMenu
        rebuildSecretsMenu()
        menu.addItem(secretsItem)

        // Recent expansions submenu.
        let recentItem = NSMenuItem(title: loc.s("menu.recent"), action: nil, keyEquivalent: "")
        recentItem.image = DevTypeTheme.menuIcon("clock.arrow.circlepath")
        let recentMenu = NSMenu()
        recentItem.submenu = recentMenu
        recentSubmenu = recentMenu
        rebuildRecentMenu()
        menu.addItem(recentItem)

        // Recent dictations submenu (populated lazily in menuWillOpen).
        let recentDictationsItem = NSMenuItem(
            title: loc.s("menu.recentDictations"),
            action: nil,
            keyEquivalent: ""
        )
        recentDictationsItem.image = DevTypeTheme.menuIcon("waveform")
        let recentDictationsMenu = NSMenu()
        let dictationsController = MainActor.assumeIsolated {
            let controller = recentDictationsMenuController
                ?? RecentDictationsMenuController(localization: loc)
            recentDictationsMenuController = controller
            return controller
        }
        recentDictationsMenu.delegate = dictationsController
        recentDictationsItem.submenu = recentDictationsMenu
        recentDictationsSubmenu = recentDictationsMenu
        menu.addItem(recentDictationsItem)

        menu.addItem(item(
            loc.s("menu.recentActivity"),
            "list.bullet.rectangle",
            #selector(openRecentActivity(_:))
        ))

        menu.addItem(NSMenuItem.separator())

        let toggleItem = item(loc.s("status.menu", loc.s("status.active")), "pause.circle", #selector(toggleEngine(_:)))
        menu.addItem(toggleItem)
        statusToggleMenuItem = toggleItem

        let pauseTemporarilyItem = NSMenuItem(
            title: loc.s("menu.pauseTemporarily"),
            action: nil,
            keyEquivalent: ""
        )
        pauseTemporarilyItem.image = DevTypeTheme.menuIcon("timer")
        let pauseTemporarilyMenu = NSMenu()

        let pause5MinItem = item(loc.s("menu.pause.5min"), "clock", #selector(pauseFor5Minutes(_:)))
        pauseTemporarilyMenu.addItem(pause5MinItem)
        pause5MinutesMenuItem = pause5MinItem

        let pause15MinItem = item(loc.s("menu.pause.15min"), "clock", #selector(pauseFor15Minutes(_:)))
        pauseTemporarilyMenu.addItem(pause15MinItem)
        pause15MinutesMenuItem = pause15MinItem

        let pause1HourItem = item(loc.s("menu.pause.1hour"), "clock", #selector(pauseFor1Hour(_:)))
        pauseTemporarilyMenu.addItem(pause1HourItem)
        pause1HourMenuItem = pause1HourItem

        pauseTemporarilyMenu.addItem(NSMenuItem.separator())

        let pauseUntilSwitchItem = item(
            loc.s("menu.pause.untilAppSwitch"),
            "macwindow.on.rectangle",
            #selector(pauseUntilAppSwitch(_:))
        )
        pauseTemporarilyMenu.addItem(pauseUntilSwitchItem)
        pauseUntilAppSwitchMenuItem = pauseUntilSwitchItem

        let skipNextItem = item(
            loc.s("menu.pause.skipNext"),
            "forward.end",
            #selector(skipNextExpansion(_:))
        )
        pauseTemporarilyMenu.addItem(skipNextItem)
        skipNextExpansionMenuItem = skipNextItem

        pauseTemporarilyItem.submenu = pauseTemporarilyMenu
        menu.addItem(pauseTemporarilyItem)
        pauseTemporarilyMenuItem = pauseTemporarilyItem

        // Appears only after an expansion refused or failed silently: one click tears the
        // engine down, clears the failure state, and brings the tap back up. Hidden the rest
        // of the time so the menu stays quiet when nothing is wrong.
        let restartItem = item(
            loc.s("menu.restartEngine"),
            "arrow.clockwise.circle",
            #selector(restartEngine(_:))
        )
        restartItem.isHidden = true
        menu.addItem(restartItem)
        restartEngineMenuItem = restartItem

        let vaultRecoveryItem = item(
            loc.s("menu.vaultRecovery.attention"),
            "exclamationmark.shield.fill",
            #selector(openVaultRecovery(_:))
        )
        vaultRecoveryItem.isHidden = VaultHealthMonitor.shared.condition == nil
        menu.addItem(vaultRecoveryItem)
        vaultRecoveryMenuItem = vaultRecoveryItem

        // §4.1: Open at Login, Language, and Muted Apps moved into Preferences.
        // `openAtLoginMenuItem` stays declared so `refreshOpenAtLoginMenuItem()`
        // keeps working for any caller that still holds it; it is simply nil now.
        openAtLoginMenuItem = nil

        menu.addItem(NSMenuItem.separator())

        let troubleshootingItem = NSMenuItem(title: loc.s("menu.troubleshooting"), action: nil, keyEquivalent: "")
        troubleshootingItem.image = DevTypeTheme.menuIcon("wrench.and.screwdriver")
        let troubleshootingMenu = NSMenu()

        let recoveryItem = AppMenuCommand.permissionRecovery.makeMenuItem(target: self, loc: loc, includeIcon: true)
        troubleshootingMenu.addItem(recoveryItem)
        permissionRecoveryMenuItem = recoveryItem

        let setupWizardItem = item(
            loc.s("menu.setupWizard"),
            "wand.and.stars",
            #selector(openOnboarding(_:))
        )
        troubleshootingMenu.addItem(setupWizardItem)
        setupWizardMenuItem = setupWizardItem

        // Straight to the evidence tab — logs, identity, Copy Logs — without
        // walking through Status & Fix first.
        let diagnosticsItem = AppMenuCommand.diagnostics.makeMenuItem(target: self, loc: loc, includeIcon: true)
        troubleshootingMenu.addItem(diagnosticsItem)
        diagnosticsMenuItem = diagnosticsItem

        troubleshootingMenu.addItem(item(loc.s("menu.diagnoseSecure"), "lock.shield", #selector(diagnoseSecureInput(_:))))
        troubleshootingMenu.addItem(item(loc.s("menu.vaultRecovery"), "exclamationmark.shield", #selector(openVaultRecovery(_:))))

        troubleshootingItem.submenu = troubleshootingMenu
        menu.addItem(troubleshootingItem)
        troubleshootingMenuItem = troubleshootingItem

        menu.addItem(NSMenuItem.separator())

        // Checked = feature on. Unchecking "Keyboard Shortcuts" unregisters every Carbon
        // hotkey (inline search, AI palette, macros) without touching text expansion;
        // unchecking "Trigger Conflict Warnings" silences duplicate/shadow reporting in the
        // editor and library health without changing what the matcher does.
        let shortcutsItem = item(
            loc.s("menu.hotkeys.toggle"),
            "keyboard",
            #selector(toggleKeyboardShortcuts(_:))
        )
        shortcutsItem.state = HotkeyPreferences.shortcutsDisabled ? .off : .on
        menu.addItem(shortcutsItem)
        shortcutsToggleMenuItem = shortcutsItem

        let conflictsItem = item(
            loc.s("menu.conflicts.toggle"),
            "exclamationmark.triangle",
            #selector(toggleConflictDetection(_:))
        )
        conflictsItem.state = SnippetStore.isConflictDetectionEnabled ? .on : .off
        menu.addItem(conflictsItem)
        conflictsToggleMenuItem = conflictsItem

        menu.addItem(NSMenuItem.separator())

        // Muting the frontmost app is contextual, so it stays in the menu bar.
        // The *list* of muted apps is a list, so it lives in Preferences (§4.8).
        let muteItem = item(loc.s("menu.mute.front"), "speaker.slash", #selector(muteFrontmostApp(_:)))
        menu.addItem(muteItem)
        muteFrontmostMenuItem = muteItem
        let muteContextItem = item(loc.s("menu.mute.context"), "macwindow.badge.minus", #selector(muteFrontmostContext(_:)))
        muteContextItem.isHidden = true
        menu.addItem(muteContextItem)
        muteContextMenuItem = muteContextItem
        refreshMuteFrontmostMenuItem()
        menu.addItem(item(loc.s("menu.mute.apps"), "speaker.slash.fill", #selector(showMutedApps(_:))))

        menu.addItem(NSMenuItem.separator())

        // Always present, regardless of the automatic-check preference: the preference governs
        // whether DevType checks *on its own*, never whether the user may ask.
        let updatesItem = item(
            loc.s("menu.checkForUpdates"),
            "arrow.down.circle",
            #selector(checkForUpdates(_:))
        )
        menu.addItem(updatesItem)
        checkForUpdatesMenuItem = updatesItem
        refreshCheckForUpdatesMenuItem()

        let helpItem = NSMenuItem(title: loc.s("menu.help"), action: nil, keyEquivalent: "")
        helpItem.image = DevTypeTheme.menuIcon("questionmark.circle")
        let helpMenu = NSMenu()
        helpMenu.addItem(item(
            loc.s("menu.help.shortcuts"),
            "keyboard",
            #selector(openKeyboardShortcuts(_:))
        ))
        helpMenu.addItem(item(
            loc.s("menu.help.userGuide"),
            "book",
            #selector(openUserGuide(_:))
        ))
        helpMenu.addItem(item(
            loc.s("menu.help.reportIssue"),
            "ladybug",
            #selector(openReportIssue(_:))
        ))
        helpMenu.addItem(NSMenuItem.separator())
        helpMenu.addItem(item(
            loc.s("menu.help.about"),
            "info.circle",
            #selector(openAboutPanel(_:))
        ))
        helpItem.submenu = helpMenu
        menu.addItem(helpItem)

        menu.addItem(NSMenuItem.separator())

        menu.addItem(AppMenuCommand.quit.makeMenuItem(target: self, loc: loc, includeIcon: true))
        return menu
    }

    @objc private func openKeyboardShortcuts(_ sender: Any?) {
        ShortcutReferenceWindowController.show()
    }

    @objc private func openUserGuide(_ sender: Any?) {
        NSWorkspace.shared.open(SupportLinks.userGuideURL)
    }

    /// Opens the structured bug-report form pre-filled with version and macOS, pointing the user
    /// at Diagnostics for the redacted log export instead of stuffing logs into the URL.
    @objc private func openReportIssue(_ sender: Any?) {
        NSWorkspace.shared.open(
            SupportLinks.bugReportURL(
                additionalContext: loc.s("support.bugReport.diagnosticsNote")
            )
        )
    }

    @objc private func openAboutPanel(_ sender: Any?) {
        let credits = NSAttributedString(
            string: loc.s("menu.help.about.credits"),
            attributes: [
                .font: DevTypeTheme.font(.caption2),
                .foregroundColor: NSColor.secondaryLabelColor
            ]
        )
        NSApp.activate(ignoringOtherApps: true)
        NSApp.orderFrontStandardAboutPanel(options: [.credits: credits])
    }

    /// §7.5 — explicit user request; reports every outcome, including failures.
    ///
    /// `@MainActor` because `UpdateFlow` is main-actor isolated: menu actions already arrive on
    /// the main thread, and stating it lets the compiler prove it rather than assuming it.
    @MainActor
    @objc private func checkForUpdates(_ sender: Any?) {
        UpdateFlow.checkManually()
    }

    /// Synchronize all preference-dependent and dynamic menu items.
    func updateDynamicMenuItems() {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in self?.updateDynamicMenuItems() }
            return
        }
        assertMainThread()
        inlineSearchMenuItem?.keyEquivalent = hotkeyManager.inlineSearchShortcut?.menuKeyEquivalent ?? ""
        inlineSearchMenuItem?.keyEquivalentModifierMask = hotkeyManager.inlineSearchShortcut?.menuModifierFlags ?? []

        smartDictationMenuItem?.keyEquivalent = hotkeyManager.voiceShortcut?.menuKeyEquivalent ?? ""
        smartDictationMenuItem?.keyEquivalentModifierMask = hotkeyManager.voiceShortcut?.menuModifierFlags ?? []

        speakSelectionMenuItem?.keyEquivalent = hotkeyManager.speakSelectionShortcut?.menuKeyEquivalent ?? ""
        speakSelectionMenuItem?.keyEquivalentModifierMask = hotkeyManager.speakSelectionShortcut?.menuModifierFlags ?? []
        speakSelectionMenuItem?.isEnabled = speechController.isSpeechSynthesisEnabled

        pauseResumeSpeakingMenuItem?.keyEquivalent = hotkeyManager.pauseResumeSpeechShortcut?.menuKeyEquivalent ?? ""
        pauseResumeSpeakingMenuItem?.keyEquivalentModifierMask = hotkeyManager.pauseResumeSpeechShortcut?.menuModifierFlags ?? []

        focusActivityHUDMenuItem?.keyEquivalent = hotkeyManager.focusActivityHUDShortcut?.menuKeyEquivalent ?? ""
        focusActivityHUDMenuItem?.keyEquivalentModifierMask = hotkeyManager.focusActivityHUDShortcut?.menuModifierFlags ?? []

        statusToggleMenuItem?.keyEquivalent = hotkeyManager.toggleExpansionShortcut?.menuKeyEquivalent ?? ""
        statusToggleMenuItem?.keyEquivalentModifierMask = hotkeyManager.toggleExpansionShortcut?.menuModifierFlags ?? []

        shortcutsToggleMenuItem?.state = HotkeyPreferences.shortcutsDisabled ? .off : .on
        conflictsToggleMenuItem?.state = SnippetStore.isConflictDetectionEnabled ? .on : .off
        refreshMuteFrontmostMenuItem()
        refreshCheckForUpdatesMenuItem()
        undoAIMenuItem?.isHidden = !AIUndoStore.hasUndo

        rebuildSecretsMenu()
        rebuildRecentMenu()
        refreshStatusItemUI()
    }

    func refreshCheckForUpdatesMenuItem() {
        assertMainThread()
        guard let checkForUpdatesMenuItem else { return }
        let (isChecking, isInstalling) = MainActor.assumeIsolated {
            (
                AsyncOperationCenter.shared.isRunning(.updateCheck),
                AsyncOperationCenter.shared.isRunning(.updateInstall)
            )
        }
        if isInstalling {
            checkForUpdatesMenuItem.isEnabled = false
            checkForUpdatesMenuItem.title = loc.s("menu.checkForUpdates.installing")
            checkForUpdatesMenuItem.image = DevTypeTheme.menuIcon("arrow.down.circle")
        } else if isChecking {
            checkForUpdatesMenuItem.isEnabled = false
            checkForUpdatesMenuItem.title = loc.s("menu.checkForUpdates.checking")
            checkForUpdatesMenuItem.image = DevTypeTheme.menuIcon("arrow.down.circle")
        } else if let pending = UpdatePreferences.pendingUpdateVersion() {
            checkForUpdatesMenuItem.isEnabled = true
            checkForUpdatesMenuItem.title = loc.s("menu.checkForUpdates.available", pending.releaseCore)
            checkForUpdatesMenuItem.image = DevTypeTheme.menuIcon("arrow.down.circle.fill")
        } else {
            checkForUpdatesMenuItem.isEnabled = true
            checkForUpdatesMenuItem.title = loc.s("menu.checkForUpdates")
            checkForUpdatesMenuItem.image = DevTypeTheme.menuIcon("arrow.down.circle")
        }
    }

    func refreshActiveOperationsUI() {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in self?.refreshActiveOperationsUI() }
            return
        }
        assertMainThread()
        refreshCheckForUpdatesMenuItem()
        focusActivityHUDMenuItem?.isHidden = !activityHUDCanFocus()

        let activeOperations = MainActor.assumeIsolated {
            AsyncOperationCenter.shared.operations
        }
        let activeIDs = activeOperations.map(\.id)
        if activeIDs == renderedMenuOperationIDs {
            MainActor.assumeIsolated {
                for op in activeOperations {
                    menuOperationRowViews[op.id]?.update(with: op)
                }
            }
            return
        }
        rebuildMenu()
    }

    func rebuildRecentMenu() {
        assertMainThread()
        // Store/preference callbacks can arrive during menu tracking too.
        guard !statusItemContext.menuIsOpen else {
            menuRebuildPending = true
            return
        }
        guard let recentSubmenu else { return }
        let current = SnippetStore.expandableSnippets(in: SnippetStore.shared.loadGroups())
        recentSnippetIDs = RecentSnippetResolver.reconcile(recentSnippetIDs, with: current)
        recentSubmenu.removeAllItems()
        if recentSnippetIDs.isEmpty {
            let empty = NSMenuItem(title: loc.s("menu.recent.empty"), action: nil, keyEquivalent: "")
            empty.isEnabled = false
            recentSubmenu.addItem(empty)
            return
        }
        for id in recentSnippetIDs {
            guard let snippet = RecentSnippetResolver.resolve(id, in: current) else { continue }
            let title = snippet.triggerKeyword.isEmpty
                ? snippet.displayTitle
                : "\(snippet.triggerKeyword) — \(snippet.displayTitle)"
            let item = NSMenuItem(title: title, action: #selector(expandRecent(_:)), keyEquivalent: "")
            item.target = self
            item.image = DevTypeTheme.menuIcon("text.insert")
            item.representedObject = id
            recentSubmenu.addItem(item)
        }
    }

    func refreshStatusItemUI() {
        // `TextInjectionPipeline` fires its completion on the serial `com.devtype.inject`
        // queue, so every inject-completion call site reaches this off-main. Updating the
        // status item / `PillBadgeView` runs AutoLayout, and AutoLayout off the main thread
        // aborts the process outright (`_AssertAutoLayoutOnAllowedThreadsOnly` → SIGABRT),
        // not merely misbehaves. Funnel to main before touching any AppKit state.
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in self?.refreshStatusItemUI() }
            return
        }
        assertMainThread()
        let secureInputActive = AXContextChecker.isSecureEventInputEnabledLive()
        if let signal = activityTransitionTracker.signalForSecureInput(active: secureInputActive) {
            ActivityHistoryStore.publish(signal)
            expansionAnnouncer.announceSecureInputChanged(active: secureInputActive)
        }
        EventTapEngine.shared.isSecureInputActive = secureInputActive
        statusItemContext.refresh(
            secureInputActive: secureInputActive,
            speechState: speechPlaybackState
        )
        let snapshot = PermissionProbe().snapshot()
        let display = EngineDisplayStatus.resolve(
            snapshot: snapshot,
            isTapRunning: EventTapEngine.shared.isTapRunning,
            isEnabled: EventTapEngine.shared.isEnabled,
            isSecureInputActive: secureInputActive,
            hasAttemptedTapStart: EventTapEngine.shared.hasAttemptedTapStart
        )
        if lastLoggedDisplayStatus != display {
            DevTypeLog.app.info(
                "[App] display status → \(display.menuTitle, privacy: .public) \(DevTypeLog.snapshotSummary(snapshot), privacy: .public) tapRunning=\(EventTapEngine.shared.isTapRunning, privacy: .public)"
            )
            lastLoggedDisplayStatus = display
        }
        let urgentInject: Bool = {
            switch PermissionCoordinator.shared.lastRecordedInjectOutcome {
            case .failedSilent, .refused:
                return true
            case .postedUnverified, .degradedAXOnly, .succeeded, .none:
                return false
            }
        }()
        // The status item keeps reporting that the last expansion did not land, but the
        // "Expansion Failed — Restart Engine" *action* is only offered when a restart could
        // plausibly change the outcome. Most refusals come from a guard that was working —
        // the erase precondition held the line, the target moved, Secure Input was up — and
        // leave a perfectly healthy engine behind. Offering a restart for those is what sent
        // users into Permission Recovery to read "All capabilities granted".
        let offersEngineRestart: Bool = {
            switch PermissionCoordinator.shared.lastRecordedInjectOutcome {
            case .failedSilent:
                return true
            case .refused:
                // Absent provenance we cannot prove the engine is fine, so keep the escape hatch.
                return PermissionCoordinator.shared
                    .lastRecordedInjectRefuseProvenance?.kind.warrantsEngineRestart ?? true
            case .postedUnverified, .degradedAXOnly, .succeeded, .none:
                return false
            }
        }()
        restartEngineMenuItem?.isHidden = !offersEngineRestart
        let vaultCondition = VaultHealthMonitor.shared.condition
        let vaultUnhealthy = vaultCondition != nil
        vaultRecoveryMenuItem?.isHidden = !vaultUnhealthy
        let isSpeechPaused = statusItemContext.speechState == .paused
        pauseResumeSpeakingMenuItem?.isHidden = !statusItemContext.speechState.isActive
        pauseResumeSpeakingMenuItem?.title = loc.s(isSpeechPaused ? "menu.resumeSpeaking" : "menu.pauseSpeaking")
        pauseResumeSpeakingMenuItem?.image = DevTypeTheme.menuIcon(
            isSpeechPaused ? "play.circle.fill" : "pause.circle.fill"
        )
        pauseResumeSpeakingMenuItem?.keyEquivalent = hotkeyManager.pauseResumeSpeechShortcut?.menuKeyEquivalent ?? ""
        pauseResumeSpeakingMenuItem?.keyEquivalentModifierMask = hotkeyManager.pauseResumeSpeechShortcut?.menuModifierFlags ?? []
        stopSpeakingMenuItem?.isHidden = !statusItemContext.speechState.isActive
        focusVoiceHUDMenuItem?.isHidden = !voiceHUDIsVisible()
        focusActivityHUDMenuItem?.isHidden = !activityHUDCanFocus()
        focusActivityHUDMenuItem?.keyEquivalent = hotkeyManager.focusActivityHUDShortcut?.menuKeyEquivalent ?? ""
        focusActivityHUDMenuItem?.keyEquivalentModifierMask = hotkeyManager.focusActivityHUDShortcut?.menuModifierFlags ?? []
        let offersCompleteSetup = shouldOfferCompleteSetupMenuItem
        completeSetupMenuItem?.isHidden = !offersCompleteSetup
        fixPermissionsMenuItem?.isHidden = !Self.offersFixPermissions(
            display: display,
            offersCompleteSetup: offersCompleteSetup
        )
        undoAIMenuItem?.isHidden = !AIUndoStore.hasUndo
        showLastMessageMenuItem?.isHidden = !ToastPanel.hasLastImportantMessage
        let temporaryPauseMode = EventTapEngine.shared.temporaryPauseMode
        let presentation = StatusItemPresentation(
            display: display,
            snapshot: snapshot,
            isSecureInputActive: statusItemContext.offersCopySecret,
            speechState: statusItemContext.speechState,
            isFrontmostAppMuted: isFrontmostAppMuted,
            urgentInject: urgentInject,
            libraryCondition: LibraryHealthMonitor.shared.condition,
            vaultCondition: vaultCondition,
            differentiateWithoutColor: DevTypeAccessibility.differentiateWithoutColor,
            highlighted: statusItemContext.menuIsOpen,
            // Urgent, but not a failure: a guard refused and the engine is fine.
            injectIssueIsSafeRefusal: urgentInject && !offersEngineRestart,
            onboardingPosture: ProcessIdentity.onboardingPosture(defaults: onboardingDefaults),
            temporaryPauseMode: temporaryPauseMode,
            loc: loc
        )
        let name = presentation.statusName
        let needsAttention = presentation.needsAttention
        if let button = statusItem?.button {
            presentation.apply(to: button)
        }
        statusToggleMenuItem?.title = needsAttention
            ? loc.s("status.menu.attention", name)
            : loc.s("status.menu", name)
        statusToggleMenuItem?.image = DevTypeTheme.menuIcon(
            display == .paused ? "play.circle" : "pause.circle"
        )
        refreshTemporaryPauseMenuItems(mode: temporaryPauseMode)
        menuHeaderStatusPill?.update(
            text: presentation.headerStatusName,
            tint: presentation.headerStatusColor
        )
        menuHeaderAccessibilityHost?.setAccessibilityLabel(
            loc.s("ax.menu.header", menuHeaderVersion, presentation.headerStatusName)
        )
        permissionRecoveryMenuItem?.title = loc.s("menu.recovery")
        if needsAttention || vaultUnhealthy {
            diagnosticsMenuItem?.title = needsAttention
                ? "\(loc.s("menu.diagnostics")) ⚠"
                : loc.s("menu.diagnostics")
            troubleshootingMenuItem?.title = "\(loc.s("menu.troubleshooting")) ⚠"
        } else {
            diagnosticsMenuItem?.title = loc.s("menu.diagnostics")
            troubleshootingMenuItem?.title = loc.s("menu.troubleshooting")
        }
        refreshOpenAtLoginMenuItem()
    }

    private func refreshOpenAtLoginMenuItem() {
        // The item is nil since §4.1, and `SMAppService.mainApp.status` is a synchronous
        // XPC round trip; skip it on every status refresh (each expansion, each menu open).
        guard let item = openAtLoginMenuItem else { return }
        item.state = SMAppService.mainApp.status == .enabled ? .on : .off
    }

    /// Updates active speech playback status in the menu bar on the main thread.
    /// Mirrors `speechController` playback into the menu-bar speaking status (icon and Stop
    /// Speaking item), including the state it is already in. Rebinding replaces the previous
    /// registration, so a swapped controller never drives the menu twice.
    func bindSpeechController() {
        if let speechObserverToken {
            speechController.removeStateObserver(speechObserverToken)
            self.speechObserverToken = nil
        }
        if let speechEnabledObserver {
            NotificationCenter.default.removeObserver(speechEnabledObserver)
            self.speechEnabledObserver = nil
        }
        speechObserverToken = speechController.addStateObserver { [weak self] state in
            self?.syncSpeakingStatus(state)
        }
        speechEnabledObserver = NotificationCenter.default.addObserver(
            forName: VoicePreferences.speechSynthesisEnabledDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.updateSpeakSelectionMenuItemState()
        }
        syncSpeakingStatus(speechController.playbackState)
        updateSpeakSelectionMenuItemState()
    }

    /// Mirrors the Read Aloud setting into Speak Selection's `isEnabled` between menu openings.
    /// The status menu keeps auto-validation on, so `validateMenuItem(_:)` is what decides the
    /// item's state whenever the menu opens or a key equivalent is matched.
    func updateSpeakSelectionMenuItemState() {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in self?.updateSpeakSelectionMenuItemState() }
            return
        }
        speakSelectionMenuItem?.isEnabled = speechController.isSpeechSynthesisEnabled
    }

    /// Mirrors one controller state into the menu bar. The handlers are passed by label: a trailing
    /// closure here would bind to `onTogglePause`, leaving the menu's Stop with no handler.
    private func syncSpeakingStatus(_ state: SpeechPlaybackState) {
        setSpeakingStatus(
            state,
            onStop: { [weak self] in self?.speechController.stop() },
            onTogglePause: { [weak self] in self?.speechController.togglePause() }
        )
    }

    func setSpeakingStatus(
        _ state: SpeechPlaybackState,
        onStop: (() -> Void)? = nil,
        onTogglePause: (() -> Void)? = nil
    ) {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in
                self?.setSpeakingStatus(
                    state,
                    onStop: onStop,
                    onTogglePause: onTogglePause
                )
            }
            return
        }
        assertMainThread()
        speechPlaybackState = state
        if state.isActive {
            if let onStop {
                stopSpeakingHandler = onStop
            }
            if let onTogglePause {
                togglePauseSpeakingHandler = onTogglePause
            }
        } else {
            stopSpeakingHandler = nil
            togglePauseSpeakingHandler = nil
        }
        refreshStatusItemUI()
    }

    @objc func togglePauseSpeaking(_ sender: Any?) {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in
                self?.togglePauseSpeaking(sender)
            }
            return
        }
        assertMainThread()
        if let handler = togglePauseSpeakingHandler {
            handler()
            // VoiceOver hears the pause or resume once, from VoiceHUDPanel as the controller's
            // state reaches it; announcing here as well spoke it twice.
            return
        }
        if speechController.playbackState.isActive {
            speechController.togglePause()
            return
        }
        if VoiceSpeechController.shared.playbackState.isActive {
            VoiceSpeechController.shared.togglePause()
        }
    }

    @objc func stopSpeaking(_ sender: Any?) {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in
                self?.stopSpeaking(sender)
            }
            return
        }
        assertMainThread()
        let handler = stopSpeakingHandler
        speechPlaybackState = .idle
        stopSpeakingHandler = nil
        togglePauseSpeakingHandler = nil
        handler?()
        refreshStatusItemUI()
    }

    @objc func toggleEngine(_ sender: Any?) {
        let engine = EventTapEngine.shared
        engine.isEnabled.toggle()
        DevTypeLog.app.info(
            "[App] user pause toggled enabled=\(engine.isEnabled, privacy: .public)"
        )

        if engine.isEnabled && !engine.isTapRunning {
            let snapshot = PermissionProbe().snapshot()
            if !snapshot.blocksDefaultEventTap {
                // Route through coordinator so cachedSnapshot, lastEmittedStatus,
                // and onStatus handlers stay in sync after tap start/fail.
                PermissionCoordinator.shared.refresh(presentTapFailureAlert: true)
            } else {
                DevTypeLog.permission.notice(
                    "[Permission] resume blocked — \(DevTypeLog.snapshotSummary(snapshot), privacy: .public); opening recovery"
                )
                openPermissionRecovery(nil)
            }
        }
        refreshStatusItemUI()
    }

    private func refreshTemporaryPauseMenuItems(mode: TemporaryPauseMode?) {
        pause5MinutesMenuItem?.state = .off
        pause15MinutesMenuItem?.state = .off
        pause1HourMenuItem?.state = .off
        if case .untilAppSwitch = mode {
            pauseUntilAppSwitchMenuItem?.state = .on
        } else {
            pauseUntilAppSwitchMenuItem?.state = .off
        }
        skipNextExpansionMenuItem?.state = mode == .skipNextExpansion ? .on : .off
    }

    @objc func pauseFor5Minutes(_ sender: Any?) {
        EventTapEngine.shared.pauseTemporarily(for: 5 * 60)
        DevTypeLog.app.info("[App] temporary pause started duration=300s")
        refreshStatusItemUI()
    }

    @objc func pauseFor15Minutes(_ sender: Any?) {
        EventTapEngine.shared.pauseTemporarily(for: 15 * 60)
        DevTypeLog.app.info("[App] temporary pause started duration=900s")
        refreshStatusItemUI()
    }

    @objc func pauseFor1Hour(_ sender: Any?) {
        EventTapEngine.shared.pauseTemporarily(for: 60 * 60)
        DevTypeLog.app.info("[App] temporary pause started duration=3600s")
        refreshStatusItemUI()
    }

    @objc func pauseUntilAppSwitch(_ sender: Any?) {
        EventTapEngine.shared.pauseUntilAppSwitch()
        DevTypeLog.app.info("[App] temporary pause started mode=untilAppSwitch")
        refreshStatusItemUI()
    }

    @objc func skipNextExpansion(_ sender: Any?) {
        let engine = EventTapEngine.shared
        if engine.temporaryPauseMode == .skipNextExpansion {
            engine.cancelTemporaryPause(resumeIfPaused: false)
            DevTypeLog.app.info("[App] skip-next expansion disarmed")
        } else {
            engine.armSkipNextExpansion()
            DevTypeLog.app.info("[App] skip-next expansion armed")
        }
        refreshStatusItemUI()
    }

    /// Brings back the latest warning or error for a user who missed it.
    @objc func showLastMessage(_ sender: Any?) {
        ToastPanel.showLastImportantMessage()
    }

    @objc func undoLastAI(_ sender: Any?) {
        performUndoLastAI(sourceApp: NSWorkspace.shared.frontmostApplication)
    }

    /// One-click recovery after a refused/failed expansion: full stop (tap + run-loop source
    /// down), clear the recorded failure so the status item stops flagging it, then bring the
    /// tap back up through the coordinator so cached snapshots and status handlers stay in
    /// sync. A permission problem still routes to the recovery window instead of pretending
    /// a restart fixed it.
    @objc private func restartEngine(_ sender: NSMenuItem) {
        DevTypeLog.app.notice("[App] user requested engine restart from status menu")
        let engine = EventTapEngine.shared
        engine.stop()
        engine.isEnabled = true
        PermissionCoordinator.shared.clearLastInjectOutcome()

        let snapshot = PermissionProbe().snapshot()
        if snapshot.blocksDefaultEventTap {
            DevTypeLog.permission.notice(
                "[Permission] restart blocked — \(DevTypeLog.snapshotSummary(snapshot), privacy: .public); opening recovery"
            )
            openPermissionRecovery(nil)
        } else {
            PermissionCoordinator.shared.refresh(presentTapFailureAlert: true)
        }
        refreshStatusItemUI()
    }

    /// Unchecking unregisters every Carbon hotkey; re-checking re-registers the persisted
    /// bindings. The menu is rebuilt so the inline-search item stops advertising a key
    /// equivalent that no longer fires.
    @objc private func toggleKeyboardShortcuts(_ sender: NSMenuItem) {
        HotkeyPreferences.shortcutsDisabled.toggle()
        DevTypeLog.app.info(
            "[App] keyboard shortcuts \(HotkeyPreferences.shortcutsDisabled ? "disabled" : "enabled", privacy: .public) from status menu"
        )
        hotkeyManager.registerAll()
        rebuildMenu()
    }

    /// Silences duplicate/shadow trigger reporting everywhere it surfaces (editor validation,
    /// library health). Matcher behaviour is unchanged — this is "stop warning me", not
    /// "resolve my collisions differently".
    @objc private func toggleConflictDetection(_ sender: NSMenuItem) {
        SnippetStore.isConflictDetectionEnabled.toggle()
        DevTypeLog.app.info(
            "[App] trigger conflict warnings \(SnippetStore.isConflictDetectionEnabled ? "enabled" : "disabled", privacy: .public) from status menu"
        )
        rebuildMenu()
    }

    @objc private func diagnoseSecureInput(_ sender: NSMenuItem) {
        let lockStatus = SecureInputMonitor.shared.checkLockStatus()
        DevTypeLog.secureInput.info(
            "[SecureInput] diagnose locked=\(lockStatus.isLocked, privacy: .public) source=\(lockStatus.attributionSource.rawValue, privacy: .public) holder=\(DevTypeLog.boundedPublicIdentifier(lockStatus.holdingAppName, label: "appName"), privacy: .public) pid=\(lockStatus.holdingPID.map(String.init) ?? "nil", privacy: .public)"
        )
        // §6.1 / §4.8: was a hardcoded-English hand-built NSAlert.
        let unknown = loc.s("alert.secureInput.unknown")
        if lockStatus.isLocked {
            let messageKey = lockStatus.attributionSource == .iokitHolder
                ? "alert.secureInput.enabledWithHolder"
                : "alert.secureInput.enabled"
            DevTypeAlert.warn(
                title: loc.s("alert.secureInput.title"),
                message: loc.s(
                    messageKey,
                    lockStatus.holdingAppName ?? unknown,
                    lockStatus.holdingPID.map { String($0) } ?? unknown,
                    lockStatus.holdingExecutablePath ?? unknown
                )
            )
        } else {
            DevTypeAlert.info(
                title: loc.s("alert.secureInput.title"),
                message: loc.s("alert.secureInput.disabled")
            )
        }
    }

    private func isOwnBundleIdentifier(_ bundleID: String) -> Bool {
        guard let ownID = ownBundleIDProvider()?.trimmingCharacters(in: .whitespacesAndNewlines),
              !ownID.isEmpty else {
            return false
        }
        return bundleID.caseInsensitiveCompare(ownID) == .orderedSame
    }

    /// Resolves the target external app for muting/unmuting. When DevType itself is frontmost
    /// (for example while clicking the status bar menu), falls back to `lastExternalAppTracker`.
    func resolveMuteTargetApp() -> (bundleID: String, displayName: String)? {
        if let rawFrontmost = frontmostAppBundleIDProvider()?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawFrontmost.isEmpty,
           !isOwnBundleIdentifier(rawFrontmost) {
            if let tracked = lastExternalAppTracker.lastExternalApp,
               tracked.bundleIdentifier.caseInsensitiveCompare(rawFrontmost) == .orderedSame {
                return (rawFrontmost, tracked.localizedName)
            }
            if let frontmostApp = NSWorkspace.shared.frontmostApplication,
               let frontmostID = frontmostApp.bundleIdentifier,
               frontmostID.caseInsensitiveCompare(rawFrontmost) == .orderedSame,
               let localizedName = frontmostApp.localizedName?.trimmingCharacters(in: .whitespacesAndNewlines),
               !localizedName.isEmpty {
                return (rawFrontmost, localizedName)
            }
            return (rawFrontmost, AppIdentityResolver.live.resolve(rawFrontmost).displayName)
        }

        if let tracked = lastExternalAppTracker.lastExternalApp {
            let trimmedID = tracked.bundleIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedID.isEmpty, !isOwnBundleIdentifier(trimmedID) {
                return (trimmedID, tracked.localizedName)
            }
        }
        return nil
    }

    func refreshMuteFrontmostMenuItem() {
        assertMainThread()
        guard let muteItem = muteFrontmostMenuItem else { return }
        muteItem.keyEquivalent = hotkeyManager.toggleMuteFrontmostAppShortcut?.menuKeyEquivalent ?? ""
        muteItem.keyEquivalentModifierMask = hotkeyManager.toggleMuteFrontmostAppShortcut?.menuModifierFlags ?? []
        let isAllowlist = appMuteStore.mode == .allowlist

        guard let target = resolveMuteTargetApp() else {
            muteItem.isEnabled = false
            muteItem.title = loc.s(isAllowlist ? "menu.allowlist.front" : "menu.mute.front")
            muteItem.image = DevTypeTheme.menuIcon(isAllowlist ? "checkmark.circle" : "speaker.slash")
            refreshMuteContextMenuItem()
            return
        }

        muteItem.isEnabled = true
        let isMuted = appMuteStore.isMuted(target.bundleID)
        if isAllowlist {
            if isMuted {
                muteItem.title = loc.s("menu.allowlist.allow.named", target.displayName)
                muteItem.image = DevTypeTheme.menuIcon("checkmark.circle")
            } else {
                muteItem.title = loc.s("menu.allowlist.remove.named", target.displayName)
                muteItem.image = DevTypeTheme.menuIcon("xmark.circle")
            }
        } else if isMuted {
            muteItem.title = loc.s("menu.unmute.front.named", target.displayName)
            muteItem.image = DevTypeTheme.menuIcon("speaker.wave.2")
        } else {
            muteItem.title = loc.s("menu.mute.front.named", target.displayName)
            muteItem.image = DevTypeTheme.menuIcon("speaker.slash")
        }
        refreshMuteContextMenuItem()
    }

    enum ContextMuteTarget: Equatable {
        case site(host: String)
        case windowTitle(bundleID: String, title: String)

        var displayLabel: String {
            switch self {
            case .site(let host):
                return host
            case .windowTitle(_, let title):
                return title.count > 36 ? "\(title.prefix(35))…" : title
            }
        }
    }

    private static func extractedContextHost(from rawURL: String?) -> String? {
        guard let trimmed = rawURL?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return nil
        }
        if let host = URL(string: trimmed)?.host, !host.isEmpty {
            return host.lowercased()
        }
        if !trimmed.contains("://"),
           let host = URL(string: "https://\(trimmed)")?.host,
           !host.isEmpty {
            return host.lowercased()
        }
        return nil
    }

    func resolveMuteContextTarget() -> ContextMuteTarget? {
        let context = frontmostContextProvider()
        if let bundleID = context.bundleID?.trimmingCharacters(in: .whitespacesAndNewlines),
           !bundleID.isEmpty,
           isOwnBundleIdentifier(bundleID) {
            return nil
        }
        if let host = Self.extractedContextHost(from: context.browserURL) {
            return .site(host: host)
        }
        if let rawTitle = context.windowTitle?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawTitle.isEmpty {
            let targetBundleID: String? = {
                if let bundleID = context.bundleID?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !bundleID.isEmpty,
                   !isOwnBundleIdentifier(bundleID) {
                    return bundleID
                }
                return resolveMuteTargetApp()?.bundleID
            }()
            if let targetBundleID {
                return .windowTitle(bundleID: targetBundleID, title: rawTitle)
            }
        }
        return nil
    }

    private func matchingContextRule(for target: ContextMuteTarget) -> AppContextRule? {
        appRuleStore.allContextRules().first { rule in
            switch target {
            case .site(let host):
                return rule.bundleID == nil
                    && rule.windowTitlePattern == nil
                    && rule.urlPattern?.caseInsensitiveCompare(host) == .orderedSame
            case .windowTitle(let bundleID, let title):
                return rule.urlPattern == nil
                    && rule.bundleID?.caseInsensitiveCompare(bundleID) == .orderedSame
                    && rule.windowTitlePattern == title
            }
        }
    }

    func refreshMuteContextMenuItem() {
        assertMainThread()
        guard let item = muteContextMenuItem else { return }
        guard let target = resolveMuteContextTarget() else {
            item.isHidden = true
            item.isEnabled = false
            return
        }
        item.isHidden = false
        item.isEnabled = true
        let isMuted = matchingContextRule(for: target)?.rule.enabled == false
        switch target {
        case .site(let host):
            item.title = loc.s(isMuted ? "menu.unmute.context.site" : "menu.mute.context.site", host)
            item.image = DevTypeTheme.menuIcon(isMuted ? "speaker.wave.2" : "speaker.slash")
        case .windowTitle:
            item.title = loc.s(isMuted ? "menu.unmute.context.window" : "menu.mute.context.window", target.displayLabel)
            item.image = DevTypeTheme.menuIcon(isMuted ? "speaker.wave.2" : "speaker.slash")
        }
    }

    @objc func muteFrontmostContext(_ sender: Any?) {
        guard let target = resolveMuteContextTarget() else {
            muteToastPresenter(loc.s("toast.muteFrontmost.unavailable"), "exclamationmark.triangle")
            refreshMuteContextMenuItem()
            return
        }
        if var existing = matchingContextRule(for: target), !existing.rule.enabled {
            let hasOtherOverrides = existing.rule.expansionPolicy != nil
                || existing.rule.injectionPolicy != nil
                || existing.rule.aiIntentProfile != nil
                || existing.rule.aiActionOrderOverride != nil
                || (existing.rule.styleLearningPolicy != nil && existing.rule.styleLearningPolicy != .inherit)
                || existing.rule.styleToneHint != nil
                || (existing.rule.aiEgressPolicy != nil && existing.rule.aiEgressPolicy != .inherit)
            if hasOtherOverrides {
                existing.rule.enabled = true
                appRuleStore.upsertContextRule(existing)
            } else {
                appRuleStore.removeContextRule(id: existing.id)
            }
            muteToastPresenter(
                loc.s("toast.contextUnmuted", target.displayLabel),
                "speaker.wave.2.fill"
            )
        } else if var existing = matchingContextRule(for: target) {
            existing.rule.enabled = false
            appRuleStore.upsertContextRule(existing)
            muteToastPresenter(
                loc.s("toast.contextMuted", target.displayLabel),
                "speaker.slash.fill"
            )
        } else {
            let newRule: AppContextRule
            switch target {
            case .site(let host):
                newRule = AppContextRule(urlPattern: host, rule: AppRule(enabled: false))
            case .windowTitle(let bundleID, let title):
                newRule = AppContextRule(
                    bundleID: bundleID,
                    windowTitlePattern: title,
                    rule: AppRule(enabled: false)
                )
            }
            appRuleStore.upsertContextRule(newRule)
            muteToastPresenter(
                loc.s("toast.contextMuted", target.displayLabel),
                "speaker.slash.fill"
            )
        }
        EventTapEngine.shared.refreshAppRuleContext(from: appRuleStore)
        refreshMuteFrontmostMenuItem()
        refreshStatusItemUI()
    }

    @objc func muteFrontmostApp(_ sender: Any?) {
        guard let target = resolveMuteTargetApp() else {
            muteToastPresenter(loc.s("toast.muteFrontmost.unavailable"), "exclamationmark.triangle")
            refreshMuteFrontmostMenuItem()
            return
        }
        let isAllowlist = appMuteStore.mode == .allowlist
        if appMuteStore.isMuted(target.bundleID) {
            appMuteStore.unmute(target.bundleID)
            isFrontmostAppMuted = false
            muteToastPresenter(
                loc.s(isAllowlist ? "toast.appAllowlisted" : "toast.appUnmuted", target.displayName),
                isAllowlist ? "checkmark.circle.fill" : "speaker.wave.2.fill"
            )
        } else {
            appMuteStore.mute(target.bundleID)
            isFrontmostAppMuted = true
            muteToastPresenter(
                loc.s(isAllowlist ? "toast.appRemovedFromAllowlist" : "toast.appMuted", target.displayName),
                isAllowlist ? "xmark.circle.fill" : "speaker.slash.fill"
            )
        }
        EventTapEngine.shared.refreshAppRuleContext()
        refreshMuteFrontmostMenuItem()
        refreshStatusItemUI()
    }

    /// §4.8: this used to add one alert button per muted app and decode the
    /// choice with `response.rawValue - alertFirstButtonReturn.rawValue` — which
    /// silently mis-selects past ~3 apps and cannot scroll. A list belongs in a
    /// list view, so the menu item now opens the Muted Apps table in Preferences.
    @objc private func showMutedApps(_ sender: NSMenuItem) {
        openPreferences(sender, tab: .general)
    }

    /// Start/stop `SelectionMonitor` from persisted AI and speech-trigger preferences.
    /// Preferences also syncs via `AIPreferences.isEnabled`; this covers cold launch.
    func syncSelectionMonitorWithAIPreferences() {
        AIPreferences.migrateTypedTriggersOptInIfNeeded()
        SelectionMonitor.shared.syncWithPreferences()
    }

    @objc func quitApp(_ sender: Any?) {
        DevTypeLog.app.info("[App] quit requested")
        isTerminating = true
        SelectionMonitor.shared.stop()
        EventTapEngine.shared.stop()
        SecureInputMonitor.shared.stopMonitoring()
        PermissionCoordinator.shared.cancelPendingWork()
        PermissionCoordinator.shared.stop()
        NSApplication.shared.terminate(nil)
    }

    @objc private func cancelActiveOperation(_ sender: NSMenuItem) {
        guard let operationID = sender.representedObject as? UUID else { return }
        MainActor.assumeIsolated {
            AsyncOperationCenter.shared.cancel(id: operationID)
        }
    }

    private func showStatusMenu(from button: NSButton) {
        guard let menu = statusMenu, !statusItemContext.menuIsOpen else { return }
        updateDynamicMenuItems()
        VaultHealthMonitor.shared.refreshIfUnresolved()
        statusItemContext.openMenu(
            secureInputActive: statusItemContext.offersCopySecret,
            speechState: speechPlaybackState
        )
        button.highlight(true)
        refreshStatusItemUI()
        defer {
            // popUp has finished tracking. AppKit forbids restructuring menus inside
            // menuWillOpen/menuDidClose; deferred store updates are safe here instead.
            button.highlight(false)
            statusItemContext.closeMenu(
                secureInputActive: AXContextChecker.isSecureEventInputEnabledLive(),
                speechState: speechPlaybackState
            )
            if menuRebuildPending {
                rebuildMenu()
            } else {
                refreshStatusItemUI()
            }
        }
        menu.popUp(
            positioning: nil,
            at: NSPoint(x: button.bounds.minX, y: button.bounds.minY),
            in: button
        )
    }
}

/// Compact row rendered inside the status menu's Active Tasks section.
/// Updates live progress in place without restructuring the open `NSMenu`.
@MainActor
final class MenuBarOperationRowView: NSView {
    private static let rowWidth: CGFloat = 252

    private let operationID: UUID
    private let loc: LocalizationManager
    private let operationCenter: AsyncOperationCenter
    private let titleLabel: NSTextField
    private let detailLabel: NSTextField
    private let cancelButton: NSButton
    private let progressBar = AsyncProgressBarView()
    private var rowCustomActions: [NSAccessibilityCustomAction] = []

    init(
        operation: AsyncOperation,
        loc: LocalizationManager = .shared,
        operationCenter: AsyncOperationCenter = .shared
    ) {
        self.operationID = operation.id
        self.loc = loc
        self.operationCenter = operationCenter
        self.titleLabel = DevTypeTheme.makeLabel(
            operation.title,
            style: .footnote, weight: .medium,
            color: DevTypeTheme.textPrimary
        )
        self.detailLabel = DevTypeTheme.makeLabel(
            operation.detail ?? "",
            style: .micro,
            weight: .regular,
            family: .monospacedDigit,
            color: DevTypeTheme.textSecondary
        )
        self.cancelButton = DevTypeTheme.makeButton(
            title: loc.s("common.cancel"),
            target: nil,
            action: nil,
            style: .caption2
        )
        super.init(frame: NSRect(x: 0, y: 0, width: Self.rowWidth, height: 48))
        setupLayout()
        update(with: operation)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func setupLayout() {
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        detailLabel.lineBreakMode = .byTruncatingTail
        detailLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let textStack = NSStackView(views: [titleLabel, detailLabel])
        textStack.orientation = .vertical
        textStack.alignment = .leading
        textStack.spacing = 1
        textStack.translatesAutoresizingMaskIntoConstraints = false

        cancelButton.bezelStyle = .rounded
        cancelButton.controlSize = .mini
        cancelButton.target = self
        cancelButton.action = #selector(cancelTapped)
        cancelButton.setContentHuggingPriority(.required, for: .horizontal)
        cancelButton.setContentCompressionResistancePriority(.required, for: .horizontal)

        let spacer = NSView()
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        spacer.setContentCompressionResistancePriority(.init(1), for: .horizontal)

        let topRow = NSStackView(views: [textStack, spacer, cancelButton])
        topRow.orientation = .horizontal
        topRow.alignment = .centerY
        topRow.spacing = 8
        topRow.translatesAutoresizingMaskIntoConstraints = false

        let rootStack = NSStackView(views: [topRow, progressBar])
        rootStack.orientation = .vertical
        rootStack.alignment = .leading
        rootStack.spacing = 6
        rootStack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(rootStack)

        NSLayoutConstraint.activate([
            rootStack.topAnchor.constraint(equalTo: topAnchor, constant: 6),
            rootStack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            rootStack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            rootStack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -6),
            topRow.widthAnchor.constraint(equalTo: rootStack.widthAnchor),
            progressBar.widthAnchor.constraint(equalTo: rootStack.widthAnchor),
            progressBar.heightAnchor.constraint(equalToConstant: 4)
        ])
    }

    func update(with operation: AsyncOperation) {
        let trimmedDetail = (operation.detail ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        titleLabel.stringValue = operation.title
        detailLabel.stringValue = operation.detail ?? ""
        detailLabel.isHidden = trimmedDetail.isEmpty

        let cancelLabel = loc.s("ax.activity.cancel", operation.title)
        cancelButton.isHidden = !operation.isCancellable
        cancelButton.title = loc.s("common.cancel")
        cancelButton.setAccessibilityLabel(cancelLabel)

        let progressValue: String?
        if let fraction = operation.progress.clampedFraction {
            progressBar.isHidden = false
            progressBar.fraction = fraction
            let percent = Int((fraction * 100).rounded())
            progressValue = "\(percent)%"
        } else {
            progressBar.isHidden = true
            progressValue = nil
        }

        let accessibilityLabel = trimmedDetail.isEmpty
            ? operation.title
            : "\(operation.title), \(trimmedDetail)"
        dtApplyRowAccessibility(
            RowAccessibilityDescriptor(
                role: .group,
                label: accessibilityLabel,
                value: progressValue,
                interactiveChildren: operation.isCancellable ? [cancelButton] : []
            )
        )

        if operation.isCancellable {
            rowCustomActions = [
                NSAccessibilityCustomAction(name: cancelLabel) { [weak self] in
                    guard let self else { return false }
                    self.cancelTapped()
                    return true
                }
            ]
        } else {
            rowCustomActions = []
        }
        setAccessibilityCustomActions(rowCustomActions.isEmpty ? nil : rowCustomActions)

        layoutSubtreeIfNeeded()
        let targetHeight = max(36, fittingSize.height)
        frame = NSRect(x: 0, y: 0, width: Self.rowWidth, height: targetHeight)
    }

    override func accessibilityCustomActions() -> [NSAccessibilityCustomAction]? {
        rowCustomActions.isEmpty ? nil : rowCustomActions
    }

    @objc private func cancelTapped() {
        operationCenter.cancel(id: operationID)
        enclosingMenuItem?.menu?.cancelTracking()
    }

    var cancelButtonForTesting: NSButton { cancelButton }
}

extension AppDelegate: NSMenuItemValidation {
    /// Status-menu validation. Speak Selection is unavailable while Read Aloud is off, and Mute
    /// Frontmost App is unavailable when no external app is targeted; every other item keeps
    /// AppKit's default (enabled when its target responds to its action).
    public func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if menuItem.action == #selector(toggleSpeakSelection(_:)) {
            return speechController.isSpeechSynthesisEnabled
        }
        if menuItem.action == #selector(muteFrontmostApp(_:)) {
            return resolveMuteTargetApp() != nil
        }
        if menuItem.action == #selector(muteFrontmostContext(_:)) {
            return resolveMuteContextTarget() != nil
        }
        return true
    }
}
