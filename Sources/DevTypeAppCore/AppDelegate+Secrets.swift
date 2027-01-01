import AppKit
import Carbon
import ExpanderEngine
import ServiceManagement

extension AppDelegate {

    // MARK: - Secrets (mouse-only path for password fields)

    func rebuildSecretsMenu() {
        assertMainThread()
        // Store/preference callbacks can arrive during menu tracking too.
        guard !statusItemContext.menuIsOpen else {
            menuRebuildPending = true
            return
        }
        guard let secretsSubmenu else { return }
        secretsSubmenu.removeAllItems()

        let manage = NSMenuItem(title: loc.s("secrets.manage"), action: #selector(openSecretManager(_:)), keyEquivalent: "")
        manage.target = self
        manage.image = DevTypeTheme.menuIcon("key.fill")
        secretsSubmenu.addItem(manage)
        if VaultHealthMonitor.shared.condition != nil || VaultHealthMonitor.shared.snapshot.keychainLocked {
            let recovery = NSMenuItem(
                title: loc.s("menu.vaultRecovery.attention"),
                action: #selector(openVaultRecovery(_:)),
                keyEquivalent: ""
            )
            recovery.target = self
            recovery.image = DevTypeTheme.menuIcon("exclamationmark.shield.fill")
            secretsSubmenu.addItem(recovery)
        }
        if secretClipboard.hasOutstandingSecret {
            let clearClipboard = NSMenuItem(
                title: loc.s("secrets.clearClipboard"),
                action: #selector(clearSecretClipboard(_:)),
                keyEquivalent: ""
            )
            clearClipboard.target = self
            clearClipboard.image = DevTypeTheme.menuIcon("trash")
            secretsSubmenu.addItem(clearClipboard)
        }
        let biometricGate = secretVaultOperationCoordinator.biometricGate
        if case .unlocked = biometricGate.lockState(defaults: secretVaultOperationCoordinator.defaults) {
            let lockNow = NSMenuItem(
                title: loc.s("menu.lockSecretsNow"),
                action: #selector(lockSecretsNow(_:)),
                keyEquivalent: ""
            )
            lockNow.target = self
            lockNow.image = DevTypeTheme.menuIcon("lock.fill")
            secretsSubmenu.addItem(lockNow)
        }
        secretsSubmenu.addItem(.separator())
        let allEnabled = SnippetStore.shared.loadSecrets().filter(\.enabled)
        let secrets = SecretMenuFlow.secretMenuEntries(from: allEnabled.map(\.snippetAdapter))

        // Search first, always — a flat list stops being usable well before it stops being
        // buildable, and this is the entry that scales past the handful shown below it.
        if !secrets.isEmpty {
            let search = NSMenuItem(
                title: loc.s("menu.searchSecrets"),
                action: #selector(openSecretSearch(_:)),
                keyEquivalent: ""
            )
            search.target = self
            search.image = DevTypeTheme.menuIcon("magnifyingglass")
            secretsSubmenu.addItem(search)
            secretsSubmenu.addItem(NSMenuItem.separator())
        }

        guard !secrets.isEmpty else {
            let empty = NSMenuItem(title: loc.s("menu.copySecret.empty"), action: nil, keyEquivalent: "")
            empty.isEnabled = false
            secretsSubmenu.addItem(empty)
            let hint = NSMenuItem(title: loc.s("menu.copySecret.hint"), action: nil, keyEquivalent: "")
            hint.isEnabled = false
            secretsSubmenu.addItem(hint)
            appendBiometryToggle(to: secretsSubmenu)
            return
        }

        for snippet in secrets {
            // Title only. The value is not in the model to display even by accident, and the
            // trigger is omitted because a secret has no typed trigger to advertise.
            let item = NSMenuItem(
                title: snippet.displayTitle,
                action: #selector(copySecretFromMenu(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.image = DevTypeTheme.menuIcon("key.fill")
            item.representedObject = snippet
            secretsSubmenu.addItem(item)
        }

        // The submenu is capped. Showing 20 of 25 with nothing to say so invites the reading that
        // the other five are gone — so say how many are not listed, and name the entry that finds
        // them. A capped sample is never presented as the whole set.
        let hidden = allEnabled.count - secrets.count
        if hidden > 0 {
            let more = NSMenuItem(title: loc.s("menu.copySecret.more", String(hidden)),
                                  action: nil, keyEquivalent: "")
            more.isEnabled = false
            secretsSubmenu.addItem(.separator())
            secretsSubmenu.addItem(more)
        }
        appendBiometryToggle(to: secretsSubmenu)
    }

    func bindSecretAccessCoordinator() {
        secretAccessCoordinator.configureRecovery(
            offerKeychainUnlock: { [weak self] completion in
                guard let self else {
                    completion(.cancelled)
                    return
                }
                self.offerKeychainUnlock(completion: completion)
            },
            offerSecretMigration: { [weak self] snippet, pendingCount, completion in
                guard let self else {
                    completion(.cancelled)
                    return
                }
                self.offerSecretMigration(for: snippet, pendingCount: pendingCount, completion: completion)
            }
        )
    }

    func bindBiometricLockMenuObserver() {
        cancelBiometricLockMenuObservers?()
        let gate = secretVaultOperationCoordinator.biometricGate
        let coordinator = secretAccessCoordinator
        let gateToken = gate.addStateObserver { [weak self] _ in
            self?.rebuildSecretsMenu()
        }
        let lockToken = coordinator.addLockObserver { [weak self] in
            RecentSecretFingerprintLedger.shared.clear()
            self?.rebuildSecretsMenu()
        }
        cancelBiometricLockMenuObservers = {
            gate.removeStateObserver(gateToken)
            coordinator.removeLockObserver(lockToken)
        }
    }

    func resolvedSecretSessionLockdownCoordinator() -> SecretSessionLockdownCoordinator {
        if let secretSessionLockdownCoordinator {
            return secretSessionLockdownCoordinator
        }
        if secretVaultOperationCoordinator.biometricGate === BiometricGate.shared,
           secretClipboard === SecretClipboard.shared {
            return .shared
        }
        return SecretSessionLockdownCoordinator(
            biometricGate: secretVaultOperationCoordinator.biometricGate,
            secretClipboard: secretClipboard
        )
    }

    @objc func lockSecretsNow(_ sender: Any?) {
        resolvedSecretSessionLockdownCoordinator().lock(.manualLock)
        rebuildSecretsMenu()
    }

    static func defaultSecretResolver(
        _ snippet: SnippetModel,
        clipboardText: String?,
        lookup: ((String) -> String?)?,
        renderContext: MacroRenderContext?,
        loc: LocalizationManager,
        completion: @escaping (Result<SecretMenuFlow.CopyPayload, SecretMenuFlow.ResolveFailure>) -> Void
    ) {
        SecretMenuFlow.resolve(
            snippet,
            clipboardText: clipboardText,
            lookup: lookup,
            renderContext: renderContext,
            loc: loc,
            completion: completion
        )
    }

    func resolveWithSecretCoordinator(
        _ snippet: SnippetModel,
        clipboardText: String? = nil,
        lookup: ((String) -> String?)? = nil,
        renderContext: MacroRenderContext? = nil,
        completion: @escaping (Result<SecretMenuFlow.CopyPayload, SecretMenuFlow.ResolveFailure>) -> Void
    ) {
        if !secretAccessCoordinator.hasConfiguredRecovery {
            bindSecretAccessCoordinator()
        }
        secretAccessCoordinator.resolve(
            snippet,
            clipboardText: clipboardText,
            lookup: lookup,
            renderContext: renderContext,
            loc: loc,
            allowInteractiveRecovery: true,
            completion: completion
        )
    }

    func bindSecretClipboard(
        onToast: ((String, String) -> Void)? = nil
    ) {
        if let existing = secretClipboardObserverToken {
            secretClipboard.removeObserver(existing)
            secretClipboardObserverToken = nil
        }
        secretClipboardObserverToken = secretClipboard.addObserver { [weak self] event in
            self?.handleSecretClipboardEvent(event, onToast: onToast)
        }
    }

    func handleSecretClipboardEvent(
        _ event: SecretClipboard.Event,
        onToast: ((String, String) -> Void)? = nil
    ) {
        rebuildSecretsMenu()
        if case .cleared(.cleared, automatic: true) = event {
            let message = loc.s("secret.clipboard.autoCleared.toast")
            let symbol = "checkmark.shield.fill"
            if let onToast {
                onToast(message, symbol)
            } else {
                ToastPanel.show(message, symbol: symbol)
            }
        }
    }

    @objc func clearSecretClipboard(_ sender: Any?) {
        clearSecretClipboard(onToast: nil)
    }

    func clearSecretClipboard(
        pasteboard: NSPasteboard = .general,
        onToast: ((String, String) -> Void)? = nil
    ) {
        let outcome = secretClipboard.clearIfStillOurs(pasteboard: pasteboard)
        rebuildSecretsMenu()
        let message: String
        let symbol: String
        switch outcome {
        case .cleared:
            message = loc.s("secret.clipboard.cleared.toast")
            symbol = "checkmark.shield.fill"
        case .supersededByUser:
            message = loc.s("secret.clipboard.superseded.toast")
            symbol = "info.circle.fill"
        case .nothingToClear:
            message = loc.s("secret.clipboard.nothingToClear.toast")
            symbol = "info.circle.fill"
        }
        if let onToast {
            onToast(message, symbol)
        } else {
            ToastPanel.show(message, symbol: symbol)
        }
    }

    @objc func openSecretManager(_ sender: Any?) {
        openSecretManager(highlightSetup: false)
    }

    func openSecretManager(highlightSetup: Bool) {
        let readiness = onboardingReadinessCoordinator.refresh()
        let shouldHighlightSetup = highlightSetup && readiness.vault.shouldShowSetupBanner
        if secretWindowController == nil {
            if !secretAccessCoordinator.hasConfiguredRecovery {
                bindSecretAccessCoordinator()
            }
            let controller = SecretManagerViewController(
                secretClipboard: secretClipboard,
                secretAccessCoordinator: secretAccessCoordinator,
                vaultAccessibilityCoordinator: secretVaultAccessibilityCoordinator,
                vaultCoordinator: secretVaultOperationCoordinator,
                readinessCoordinator: onboardingReadinessCoordinator,
                highlightSetup: shouldHighlightSetup,
                onCopy: { [weak self] secret in
                    self?.copyToClipboard(secret.snippetAdapter)
                },
                onRepair: { [weak self] in
                    self?.openPreferences(nil, tab: .advanced)
                },
                onOpenPreferences: { [weak self] in
                    self?.openPreferences(nil, tab: .snippets)
                },
                onBiometryPreferenceChanged: { [weak self] in
                    self?.syncBiometryPreferenceChange()
                },
                onClearClipboard: { [weak self] in
                    self?.clearSecretClipboard(nil)
                }
            )
            let window = NSWindow(contentViewController: controller)
            window.title = loc.s("secrets.title")
            window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
            window.setContentSize(NSSize(width: 740, height: 500))
            window.minSize = NSSize(width: 740, height: 500)
            window.dtRestoreFrame(named: "DevTypeSecretsWindow")
            window.isReleasedWhenClosed = false
            secretWindowController = NSWindowController(window: window)
        } else if let controller = secretWindowController?.contentViewController as? SecretManagerViewController {
            controller.setHighlightSetup(shouldHighlightSetup)
        }
        AppActivationPolicyCoordinator.shared.trackWindow(secretWindowController?.window)
        NSApp.activate(ignoringOtherApps: true)
        WindowOrdering.makeKeyAndOrderFront(secretWindowController?.window, context: "Secrets")
    }

    /// Opens the Secrets window and, when asked, its Add Secret sheet. A sheet already up keeps
    /// its place: it may hold an unsaved secret.
    func openSecretManager(beginAdding: Bool) {
        openSecretManager(highlightSetup: false)
        guard beginAdding,
              let window = secretWindowController?.window, window.attachedSheet == nil,
              let controller = window.contentViewController as? SecretManagerViewController else { return }
        controller.addSecret()
    }

    @objc func openVaultRecovery(_ sender: Any?) {
        // Manage Secrets names what a lost or damaged key costs beside its Restore and Reset.
        if case .keyUnusable = VaultHealthMonitor.shared.condition {
            openSecretManager(sender)
            return
        }
        if let existing = vaultRecoveryWindowController?.window, existing.isVisible {
            NSApp.activate(ignoringOtherApps: true)
            WindowOrdering.makeKeyAndOrderFront(existing, context: "VaultRecovery")
            return
        }
        let host: NSWindow?
        if let secretWindow = secretWindowController?.window, secretWindow.isVisible, secretWindow.attachedSheet == nil {
            host = secretWindow
        } else if let prefsWindow = PreferencesWindowController.shared.window, prefsWindow.isVisible, prefsWindow.attachedSheet == nil {
            host = prefsWindow
        } else {
            host = nil
        }
        if let standalone = VaultRecoverySheet.present(
            from: host,
            monitor: .shared,
            store: .shared,
            loc: loc,
            vaultCoordinator: secretVaultOperationCoordinator
        ) {
            vaultRecoveryWindowController = standalone
        }
    }

    /// Copy palette narrowed to secrets, for libraries with more of them than a submenu can hold.
    @objc func openSecretSearch(_ sender: Any?) {
        InlineSearchPanel.open(mode: .copySecrets) { [weak self] pick, _, _ in
            guard let self, case .snippet(let snippet, _) = pick else { return }
            self.copyToClipboard(snippet)
        }
    }

    /// The Touch ID switch, in the menu where the prompt actually appears.
    ///
    /// It also lives in Preferences → Snippets, which is the right home for it — but a user who
    /// has just been asked to authenticate is looking at *this* menu, not at Preferences, and a
    /// setting you cannot find is a setting that does not exist. Checkable, so its current state
    /// is legible at a glance rather than only after opening a window.
    private func appendBiometryToggle(to menu: NSMenu) {
        let availability = secretVaultOperationCoordinator.biometricGate.availability()
        guard availability.canGate else { return }

        let title: String
        switch availability {
        case .biometry(let name): title = loc.s("menu.requireTouchID", name)
        case .passwordOnly, .unavailable: title = loc.s("menu.requireTouchID.generic")
        }

        menu.addItem(NSMenuItem.separator())
        let item = NSMenuItem(
            title: title,
            action: #selector(toggleRequireBiometry(_:)),
            keyEquivalent: ""
        )
        item.target = self
        item.state = SecretPreferences.requireBiometry(
            defaults: secretVaultOperationCoordinator.defaults,
            availability: availability
        ) ? .on : .off
        menu.addItem(item)
    }

    /// Picks up a login password or fingerprint added in System Settings while DevType was in the
    /// background. Only reads: it never drops or renews a standing authorization, because the app
    /// also becomes active when the authentication sheet closes.
    func refreshSecretProtectionSetup() {
        onboardingReadinessCoordinator.refresh()
        guard secretVaultOperationCoordinator.biometricGate.notifyIfProtectionSetupChanged() else { return }
        if PreferencesWindowController.shared.window?.isVisible == true {
            PreferencesWindowController.shared.refreshSecretsCard()
        }
    }

    func syncBiometryPreferenceChange() {
        rebuildSecretsMenu()
        // The same switch lives in Preferences; an open window must not show the opposite of
        // what is now in force.
        if PreferencesWindowController.shared.window?.isVisible == true {
            PreferencesWindowController.shared.refreshSecretsCard()
        }
    }

    @objc func toggleRequireBiometry(_ sender: NSMenuItem) {
        let availability = secretVaultOperationCoordinator.biometricGate.availability()
        let enabled = !SecretPreferences.requireBiometry(
            defaults: secretVaultOperationCoordinator.defaults,
            availability: availability
        )
        // Switching the requirement *off* is authenticated by the requirement itself, so the
        // menu is rebuilt from what ended up in force rather than from what was clicked.
        secretVaultOperationCoordinator.requestRequireBiometry(enabled) { [weak self] _ in
            guard let self else { return }
            self.syncBiometryPreferenceChange()
            NotificationCenter.default.post(name: .devTypePreferencesChanged, object: nil)
            NotificationCenter.default.post(name: .devTypeLiveStatusChanged, object: nil)
        }
    }

    @objc private func copySecretFromMenu(_ sender: NSMenuItem) {
        guard let snippet = sender.representedObject as? SnippetModel else { return }
        copyToClipboard(snippet)
    }

    /// Palette in copy mode: search, pick, and the value lands on the clipboard instead of being
    /// injected. Reachable from the menu, so it works when the palette *shortcut* cannot fire.
    @objc func openCopyPalette(_ sender: Any?) {
        InlineSearchPanel.toggle(mode: .copy) { [weak self] pick, sourceApp, selection in
            guard let self else { return }
            switch pick {
            case .snippet(let snippet, let action):
                switch action {
                case .expand, .copy:
                    self.copyToClipboard(snippet)
                case .readAloud, .togglePin, .edit, .duplicate, .delete:
                    self.handlePaletteSnippetAction(snippet, action: action, sourceApp: sourceApp)
                }
            case .command(let command, let insertText):
                self.handleCopyPaletteCommand(
                    command,
                    insertText: insertText,
                    sourceApp: sourceApp,
                    selection: selection
                )
            }
        }
    }

    /// Resolve a snippet to text and put it on the clipboard, with an auto-clear timer.
    /// §8.10: the one-time flow that finishes moving pre-v2 secrets to the current keychain
    /// service. This alert is the **only doorway to a keychain password dialog** in DevType:
    /// it says up front how many dialogs are coming (at most one per old secret), and once the
    /// batch is done they are gone for good — every later copy is silent. An ordinary copy can
    /// never reach the dialog by itself; `SecretMenuFlow.resolve` fails into here instead.
    func offerSecretMigration(
        for snippet: SnippetModel,
        pendingCount: Int,
        completion: @escaping (SecretAccessCoordinator.RecoveryOutcome) -> Void
    ) {
        DevTypeAlert.present(
            title: loc.s("secret.migrate.title"),
            message: loc.s("secret.migrate.message", "\(pendingCount)"),
            buttons: [loc.s("secret.migrate.continue"), loc.s("common.cancel")]
        ) { [weak self] index in
            guard let self, index == 0 else {
                completion(.cancelled)
                return
            }
            // Off the main thread: this waits for the user to answer macOS's password dialog.
            DispatchQueue.global(qos: .userInitiated).async {
                let summary = SecretStore.shared.migrateLegacy(allowInteraction: true)
                let stillPending = SecretStore.shared.snippetIDsPendingMigration()
                let remainingAuth = SecretStore.shared.accountsNeedingAuthorizationCount()
                DispatchQueue.main.async {
                    VaultHealthMonitor.shared.refresh()
                    let snippetBlocked = stillPending.contains(snippet.id)
                        || (remainingAuth > stillPending.count && (summary.needsUser > 0 || summary.failed > 0))

                    if !snippetBlocked {
                        // The one the user actually asked for is upgraded — finish their copy now,
                        // silently, and only mention any stragglers in passing.
                        if summary.needsUser > 0 || summary.failed > 0 {
                            ToastPanel.show(
                                self.loc.s("secret.migrate.partial.toast", "\(max(stillPending.count, remainingAuth))"),
                                symbol: "exclamationmark.triangle.fill"
                            )
                        }
                        completion(.recovered)
                    } else {
                        // Callers (`applyCopyResult`, `expandFromSearch`, `SecretEditorController`)
                        // surface the single unrecovered failure notice for `.failed`.
                        completion(.failed)
                    }
                }
            }
        }
    }

    /// §8.10: the login keychain is locked (auto-lock in Keychain Access, `security
    /// lock-keychain`, some sleep policies). Same doorway rule as migration: explain first,
    /// then let macOS show its own unlock dialog, then finish what the user asked for.
    func offerKeychainUnlock(
        completion: @escaping (SecretAccessCoordinator.RecoveryOutcome) -> Void
    ) {
        DevTypeAlert.present(
            title: loc.s("secret.keychainLocked.title"),
            message: loc.s("secret.keychainLocked.message"),
            buttons: [loc.s("secret.keychainLocked.unlock"), loc.s("common.cancel")]
        ) { index in
            guard index == 0 else {
                completion(.cancelled)
                return
            }
            if SecretStore.shared.requestKeychainUnlock() {
                // The lock hid the vault key from the last probe.
                VaultHealthMonitor.shared.refresh()
                completion(.recovered)
            } else {
                // Callers surface the single unrecovered failure notice for `.failed`.
                completion(.failed)
            }
        }
    }

    func showUnrecoveredSecretAccessNotice(
        _ result: Result<SecretMenuFlow.CopyPayload, SecretMenuFlow.ResolveFailure>,
        for snippet: SnippetModel
    ) {
        guard case .failure(let failure) = result,
              let notice = Self.unrecoveredSecretAccessNotice(for: failure, snippet: snippet, loc: loc)
        else { return }
        ToastPanel.show(notice.message, symbol: notice.symbol, tone: .warning, preempt: true)
    }

    /// The toast for a keychain-locked or migration-required failure that survived the
    /// coordinator's single recovery attempt. `nil` for every other failure.
    static func unrecoveredSecretAccessNotice(
        for failure: SecretMenuFlow.ResolveFailure,
        snippet: SnippetModel,
        loc: LocalizationManager
    ) -> (message: String, symbol: String)? {
        switch failure {
        case .keychainLocked:
            return (loc.s("secret.keychainLocked.stillLocked"), "lock.fill")
        case .migrationRequired:
            return (loc.s("secret.migrate.declined.toast", snippet.displayTitle), "exclamationmark.lock.fill")
        default:
            return nil
        }
    }

    /// Read on every nested lookup, not when the resolver is built. One cached snapshot serves
    /// every app; tests replace this instead of touching `SnippetStore.shared`.
    static var nestedSnippetFrontmostBundleID: () -> String? = {
        NSWorkspace.shared.frontmostApplication?.bundleIdentifier
    }

    /// Nested-snippet lookup for the current library. The index is rebuilt only when the store's
    /// revision moves; the revision and groups are read together so a save landing in between
    /// cannot pair an old index with a new revision.
    func nestedSnippetLookup() -> (String) -> String? {
        let (groups, revision) = SnippetStore.shared.loadGroupsWithRevision()
        return nestedSnippetLookup(groups: groups, revision: revision)
    }

    /// Cache and resolver for an already-loaded library. Does not read or write `SnippetStore`.
    func nestedSnippetLookup(groups: [SnippetGroup], revision: UInt64) -> (String) -> String? {
        if let cached = nestedResolverCache, cached.revision == revision {
            return cached.resolver.lookup
        }
        let resolver = NestedSnippetResolver(
            snippets: groups.flatMap(\.snippets),
            frontmostBundleID: { AppDelegate.nestedSnippetFrontmostBundleID() }
        )
        nestedResolverCache = (revision, resolver)
        return resolver.lookup
    }

    func copyToClipboard(_ snippet: SnippetModel) {
        let clipboard = GuardedClipboardReader.readString()
        // Secrets are excluded from nested `{{snippet:…}}` lookups: resolving one here would
        // paste a password into whatever document the outer snippet lands in, with no explicit
        // gesture naming it.
        let lookup = nestedSnippetLookup()
        let renderContext = MacroRenderContext(clipboardText: clipboard ?? "")

        // Gated entry point: a secret asks for Touch ID here, before anything is read.
        // Keychain unlock and legacy migration failures are routed through `SecretAccessCoordinator`.
        resolveWithSecretCoordinator(
            snippet,
            clipboardText: clipboard,
            lookup: lookup,
            renderContext: renderContext
        ) { [weak self] result in
            guard let self else { return }
            if case .failure(.needsFillIn(let fields)) = result {
                FillInPanel.present(
                    title: snippet.displayTitle,
                    fields: fields,
                    loc: self.loc,
                    allowsValueRetention: false
                ) { [weak self] values in
                    guard let self, let values else { return }
                    SecretMenuFlow.resolve(
                        snippet,
                        clipboardText: clipboard,
                        lookup: lookup,
                        fillValues: values,
                        renderContext: renderContext,
                        scriptCoordinator: self.scriptExecutionCoordinator,
                        loc: self.loc
                    ) { [weak self] filled in
                        self?.applyCopyResult(filled, for: snippet)
                    }
                }
                return
            }
            self.applyCopyResult(result, for: snippet)
        }
    }

    /// The missing-value alert for copy and search expansion. `retry` runs once, after the
    /// library's sync vault was unlocked from the alert.
    func presentMissingSecret(_ snippet: SnippetModel, retry: @escaping () -> Void) {
        VaultHealthMonitor.shared.refresh()
        let libraryURL = SnippetStore.shared.activePackageURL
        MissingSecretPrompt.present(title: snippet.displayTitle, libraryURL: libraryURL, loc: loc) { [weak self] choice in
            guard let self else { return }
            switch choice {
            case .unlockSyncVault:
                guard let libraryURL else { return }
                MissingSecretPrompt.unlockSyncVault(
                    in: libraryURL,
                    from: nil,
                    coordinator: self.secretVaultOperationCoordinator,
                    loc: self.loc,
                    retry: retry
                )
            case .openRecovery:
                self.openVaultRecovery(nil)
            case .manageSecrets:
                self.openSecretManager(nil)
            case .dismiss:
                break
            }
        }
    }

    func applyCopyResult(
        _ result: Result<SecretMenuFlow.CopyPayload, SecretMenuFlow.ResolveFailure>,
        for snippet: SnippetModel
    ) {
        switch result {
        case .success(.secret(let secret)):
            // Read once, so the toast cannot promise a different time than the timer uses.
            let clearSeconds = SecretPreferences.clipboardClearSeconds(
                defaults: secretVaultOperationCoordinator.defaults
            )
            let clearAfter = TimeInterval(clearSeconds)
            guard clipboardCopyRouter.copy(.secret(secret), secretClearAfter: clearAfter).didCopy else {
                ToastPanel.show(
                    loc.s("clipboard.write.failed"),
                    symbol: "exclamationmark.triangle.fill",
                    preempt: true
                )
                return
            }
            SnippetStore.shared.incrementUsage(for: snippet.id)
            // Never an alert. A modal here made the user dismiss a dialog mid-task, and — because
            // an alert activates DevType — took focus off the very field they were about to paste
            // into. The toast neither activates the app nor takes the click.
            ToastPanel.show(
                loc.s("secret.copied.toast", snippet.displayTitle),
                detail: loc.s("secret.copied.toast.detail", "\(clearSeconds)"),
                symbol: "key.fill"
            )

        case .success(.plainText(let text)):
            guard clipboardCopyRouter.copy(.userText(text)).didCopy else {
                ToastPanel.show(
                    loc.s("clipboard.write.failed"),
                    symbol: "exclamationmark.triangle.fill",
                    preempt: true
                )
                return
            }
            SnippetStore.shared.incrementUsage(for: snippet.id)
            ToastPanel.show(loc.s("snippet.copied.toast", snippet.displayTitle))

        case .failure(.macroFailed(let reason)):
            ToastPanel.show(reason, symbol: "exclamationmark.triangle.fill", preempt: true)

        case .failure(.selectionChanged):
            ToastPanel.show(loc.s("manager.action.stale.message"), symbol: "exclamationmark.triangle.fill", preempt: true)

        case .failure(.secretUnavailable):
            presentMissingSecret(snippet) { [weak self] in self?.copyToClipboard(snippet) }

        case .failure(.imageSnippet(let path)):
            // Copy the picture itself. The clipboard is the one place an image snippet and a text
            // snippet mean the same gesture, so refusing here would be an arbitrary hole.
            guard let image = ImageAttachmentStore.shared.loadImage(path: path) else {
                ToastPanel.show(
                    loc.s("snippet.copied.empty"),
                    symbol: "exclamationmark.triangle.fill",
                    preempt: true
                )
                return
            }
            guard clipboardCopyRouter.copy(.userImage(image)).didCopy else {
                ToastPanel.show(
                    loc.s("clipboard.write.failed"),
                    symbol: "exclamationmark.triangle.fill",
                    preempt: true
                )
                return
            }
            SnippetStore.shared.incrementUsage(for: snippet.id)
            ToastPanel.show(loc.s("snippet.copied.toast", snippet.displayTitle), symbol: "photo")

        case .failure(.aiTransformSnippet):
            ToastPanel.show(
                loc.s("snippet.copied.aiTransform"),
                symbol: "sparkles",
                tone: .warning,
                preempt: true
            )

        case .failure(.emptySnippet):
            // Copying "" would wipe whatever the user already had on the clipboard. A beep alone
            // left the user unsure whether anything had happened at all.
            ToastPanel.show(
                loc.s("snippet.copied.empty"),
                symbol: "exclamationmark.triangle.fill",
                preempt: true
            )

        case .failure(.needsFillIn):
            // Handled in `copyToClipboard` by presenting `FillInPanel` before re-rendering.
            break

        case .failure(.migrationRequired), .failure(.keychainLocked):
            // `SecretAccessCoordinator` already offered unlock / migration once and retried. A
            // failure that still reaches here means that one recovery attempt did not take; say
            // so instead of dropping the user's copy silently.
            showUnrecoveredSecretAccessNotice(result, for: snippet)

        case .failure(.authenticationCancelled):
            // Silence on purpose. The user dismissed the prompt; telling them they dismissed the
            // prompt is a dialog about their own decision.
            break

        case .failure(.authenticationFailed(let reason)):
            let title = loc.s("secret.auth.failed")
            let detail = reason.isEmpty ? nil : reason
            secretVaultAccessibilityCoordinator.announceBiometricFailure(reason: detail)
            ToastPanel.show(
                title,
                detail: detail,
                symbol: "exclamationmark.lock.fill",
                announce: false
            )
        }
    }

    func recordRecent(_ snippet: SnippetModel) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.recentSnippetIDs = RecentSnippetResolver.record(
                snippet,
                in: self.recentSnippetIDs
            )
            self.rebuildRecentMenu()
        }
    }

    @objc func expandRecent(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? UUID else { return }
        let current = SnippetStore.expandableSnippets(in: SnippetStore.shared.loadGroups())
        guard let snippet = RecentSnippetResolver.resolve(id, in: current) else {
            recentSnippetIDs = RecentSnippetResolver.reconcile(recentSnippetIDs, with: current)
            rebuildRecentMenu()
            ToastPanel.show(
                loc.s("menu.recent.unavailable"),
                symbol: "exclamationmark.triangle.fill"
            )
            return
        }
        expandFromSearch(snippet, sourceApp: nil)
    }
}
