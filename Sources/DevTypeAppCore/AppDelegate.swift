import AppKit
import Carbon
import ExpanderEngine
import ServiceManagement

// MARK: - Main Application Delegate

public final class AppDelegate: NSObject, NSApplicationDelegate {
    var statusItem: NSStatusItem?
    var statusItemContext = StatusItemContext()
    var statusMenu: NSMenu?
    var statusItemInteraction: StatusItemInteraction?
    var menuRebuildPending = false
    var secretsSubmenu: NSMenu?
    var secretWindowController: NSWindowController?
    var vaultRecoveryWindowController: NSWindowController?
    var secretClipboard: SecretClipboard = .shared
    var clipboardCopyRouter: ClipboardCopyRouter = .shared
    var secretClipboardObserverToken: UUID?
    var cancelBiometricLockMenuObservers: (() -> Void)?
    var secretAccessCoordinator: SecretAccessCoordinator = .shared
    var secretSyncCoordinator: SecretSyncCoordinator = .shared
    var secretVaultAccessibilityCoordinator: SecretVaultAccessibilityCoordinator = .shared
    var secretVaultOperationCoordinator: SecretVaultOperationCoordinator = .shared
    var secretSessionLockdownCoordinator: SecretSessionLockdownCoordinator?
    var onboardingReadinessCoordinator: OnboardingReadinessCoordinator = .shared
    var proactiveCompletionCoordinator: ProactiveCompletionCoordinator?
    var nestedResolverCache: (revision: UInt64, resolver: NestedSnippetResolver)?
    var snippetWindowController: NSWindowController?
    var snippetManagerRenderedLanguage: AppLanguage?
    var permissionWindowController: NSWindowController?
    var onboardingWindowController: NSWindowController?
    var transcriptionStudioWindowController: TranscriptionStudioWindowController?
    var crashReporterWindowController: CrashReporterWindowController?
    /// Pending crash incident deferred while Setup or Permission Recovery is open.
    var deferredCrashIncident: CrashIncidentRecord?
    /// Short-lived watcher for late-arriving `.ips` files after an unclean exit. Main-thread only.
    var lateCrashReportWatcher: CrashReportDirectoryWatcher?
    /// Incident ID already watched this launch so timeout expiry never restarts a second watcher.
    var watchedCrashIncidentID: UUID?
    /// Optional `DiagnosticReports` directory override for Crash Reporter tests.
    var crashReporterDiagnosticReportsDirectory: URL?
    /// Injectable seam for starting the late crash report watcher (overridden in tests).
    var lateCrashReportWatcherFactory: (
        _ incident: CrashIncidentRecord,
        _ onComplete: @escaping (CrashIncidentRecord?) -> Void
    ) -> CrashReportDirectoryWatcher? = { _, onComplete in
        UncleanExitSentinel.startLateCrashReportWatcher(onComplete: onComplete)
    }

    /// Optional presenter override used by tests to intercept `openCrashReporter(for:)`.
    var crashReporterPresenter: ((CrashIncidentRecord) -> Void)?
    var statusToggleMenuItem: NSMenuItem?
    var pauseTemporarilyMenuItem: NSMenuItem?
    var pause5MinutesMenuItem: NSMenuItem?
    var pause15MinutesMenuItem: NSMenuItem?
    var pause1HourMenuItem: NSMenuItem?
    var pauseUntilAppSwitchMenuItem: NSMenuItem?
    var skipNextExpansionMenuItem: NSMenuItem?
    /// Shown only while speech playback is active. See `refreshStatusItemUI`.
    var pauseResumeSpeakingMenuItem: NSMenuItem?
    /// Shown only while speech playback is active. See `refreshStatusItemUI`.
    var stopSpeakingMenuItem: NSMenuItem?
    /// Status-menu entry that gives the Voice HUD explicit keyboard focus; shown only while the HUD is visible.
    var focusVoiceHUDMenuItem: NSMenuItem?
    /// Status-menu entry that gives the Activity HUD explicit keyboard focus; shown only while the HUD is visible with a cancellable operation.
    var focusActivityHUDMenuItem: NSMenuItem?
    /// Current speech playback state mirrored from `speechController`. Main-thread only.
    var speechPlaybackState: SpeechPlaybackState = .idle
    /// True while DevType has active speech playback (speaking or paused). Main-thread only.
    var isSpeaking: Bool { speechPlaybackState.isActive }
    /// True while expansion is muted for the active frontmost app. Main-thread only.
    var isFrontmostAppMuted = false
    /// Invoked once when the user stops active speech from the menu bar button or menu item.
    var stopSpeakingHandler: (() -> Void)?
    /// Invoked when the user pauses or resumes active speech from the menu bar or global hotkey.
    var togglePauseSpeakingHandler: (() -> Void)?
    /// Shown only while `lastRecordedInjectOutcome` is a refuse/failure. See `refreshStatusItemUI`.
    var restartEngineMenuItem: NSMenuItem?
    /// Shown only while `VaultHealthMonitor.shared.condition` is non-nil. See `refreshStatusItemUI`.
    var vaultRecoveryMenuItem: NSMenuItem?
    var troubleshootingMenuItem: NSMenuItem?
    /// Shown only while `AIUndoStore.hasUndo` is true.
    var undoAIMenuItem: NSMenuItem?
    /// Shown only while `ToastPanel.hasLastImportantMessage` is true.
    var showLastMessageMenuItem: NSMenuItem?
    var permissionRecoveryMenuItem: NSMenuItem?
    var completeSetupMenuItem: NSMenuItem?
    /// Shown only while a permission problem stops expansion and Complete Setup is not offered.
    var fixPermissionsMenuItem: NSMenuItem?
    var setupWizardMenuItem: NSMenuItem?
    var diagnosticsMenuItem: NSMenuItem?
    var openAtLoginMenuItem: NSMenuItem?
    var inlineSearchMenuItem: NSMenuItem?
    var smartDictationMenuItem: NSMenuItem?
    var transcriptionStudioMenuItem: NSMenuItem?
    var speakSelectionMenuItem: NSMenuItem?
    var shortcutsToggleMenuItem: NSMenuItem?
    var conflictsToggleMenuItem: NSMenuItem?
    var muteFrontmostMenuItem: NSMenuItem?
    var muteContextMenuItem: NSMenuItem?
    var checkForUpdatesMenuItem: NSMenuItem?
    var menuOperationRowViews: [UUID: MenuBarOperationRowView] = [:]
    var renderedMenuOperationIDs: [UUID] = []
    private var operationCenterObserverToken: UUID?
    var menuHeaderStatusPill: PillBadgeView?
    /// §5.1: the custom menu-header view whose AX label tracks the status pill.
    var menuHeaderAccessibilityHost: NSView?
    var menuHeaderVersion = "1.0.0"
    var recentSubmenu: NSMenu?
    var recentDictationsSubmenu: NSMenu?
    var recentDictationsMenuController: RecentDictationsMenuController?
    /// IDs only: each menu rebuild and click resolves through the live library so edits,
    /// disables, deletions, and secret conversions cannot insert a stale snapshot.
    var recentSnippetIDs: [UUID] = []
    var lastTapStartFailed = false
    var lastLoggedDisplayStatus: EngineDisplayStatus?
    /// The palette AI action whose focus wait / selection read may still act. Main-thread only.
    var paletteAIGeneration: UInt64 = 0
    /// The speech trigger whose focus wait / selection read may still act. Main-thread only.
    var speechSelectionGeneration: UInt64 = 0
    /// The inline-search selection expansion whose focus wait / brokered read may still act. Main-thread only.
    var searchSelectionGeneration: UInt64 = 0
    /// Speech playback controller shared across global hotkey and Command Palette triggers.
    var speechController: SpeechPlaybackControlling = VoiceSpeechController.shared
    /// Registration that mirrors `speechController` playback into the menu-bar speaking status.
    var speechObserverToken: UUID?
    /// Notification observer syncing `speakSelectionMenuItem` when Read Aloud is toggled.
    var speechEnabledObserver: NSObjectProtocol?
    /// Privacy-aware admission gate enforced before Speak Selection playback.
    var speechAdmissionGate: SpeechSynthesisAdmissionGate = .live()
    /// Selection reader closure used by Speak Selection triggers (injectable for tests).
    var speakSelectionReader: (@escaping (SelectionReader.Outcome) -> Void) -> Void = { completion in
        SelectionReader.readSelectionForExplicitUserAction(completion: completion)
    }

    /// Selection reader closure used by Inline Search selection-macro fallback in weak-AX apps (injectable for tests).
    var searchSelectionReader: (@escaping (SelectionReader.Outcome) -> Void) -> Void = { completion in
        SelectionReader.readSelectionForExplicitUserAction(completion: completion)
    }

    /// Whether the Voice HUD is on screen (injectable for tests); gates the Focus Voice HUD menu item.
    var voiceHUDIsVisible: () -> Bool = { VoiceHUDPanel.shared.isVisible }
    /// Gives the Voice HUD explicit keyboard focus (injectable for tests).
    var voiceHUDKeyboardFocuser: () -> Bool = {
        MainActor.assumeIsolated { VoiceHUDPanel.shared.focusForKeyboardInteraction() }
    }

    /// Whether the Activity HUD is visible with at least one cancellable operation (injectable for tests);
    /// gates the Focus Activity HUD menu item.
    var activityHUDCanFocus: () -> Bool = {
        MainActor.assumeIsolated { ActivityStatusHUDPanel.shared.hasFocusableCancellableOperation }
    }

    /// Optional override that gives the Activity HUD explicit keyboard focus (injectable for tests).
    /// When `nil`, `focusActivityHUD(_:)` delegates to `feedbackCoordinator.focusActivityHUDForKeyboardInteraction()`.
    var activityHUDKeyboardFocuser: (() -> Bool)?
    /// Error toast presenter used by Speak Selection triggers (injectable for tests).
    var speakSelectionToastPresenter: (_ message: String, _ symbol: String) -> Void = { message, symbol in
        ToastPanel.show(message, symbol: symbol)
    }

    /// External-app AI undo delivery seam (injectable for tests).
    /// Production reactivates `sourceApp` via `SourceAppDelivery.perform` and injects `originalText`
    /// with `erasePlan` replacing the prior AI output.
    var aiUndoDeliverer: (
        _ originalText: String,
        _ erasePlan: ErasePlan,
        _ sourceApp: NSRunningApplication?,
        _ onUnavailable: @escaping (SelectionReader.SourceUnavailability) -> Void,
        _ completion: @escaping (PermissionCoordinator.InjectOutcome) -> Void
    ) -> Void = { originalText, erasePlan, sourceApp, onUnavailable, completion in
        SourceAppDelivery.perform(
            sourceApp: sourceApp,
            onUnavailable: onUnavailable
        ) { shouldContinue in
            let suspension = EventTapEngine.shared.suspendMatching(reason: "aiUndoDelivery")
            TextInjectionPipeline.shared.inject(
                snippet: SnippetModel(title: "Undo AI", triggerKeyword: "", replacementText: originalText),
                triggerLength: 0,
                swallowed: .notSwallowed,
                erasePlan: erasePlan,
                preResolvedText: originalText,
                secureClipboardPaste: true,
                eraseCaretVouched: false,
                shouldContinue: shouldContinue,
                completion: { outcome in
                    suspension.release()
                    completion(outcome)
                }
            )
        }
    }

    /// Injectable seam for the native ⌘Z external-app AI undo, used for an entry that carries no
    /// transformed text for `aiUndoDeliverer` to erase (`performUndoLastAI`).
    var externalAIUndoEnvironment: ExternalAIUndoEnvironment = .live
    /// Guards against overlapping external-app AI undo activations / ⌘Z chords. Main-thread only.
    var isPerformingExternalAIUndo = false
    /// The selection-capture hotkey trigger whose async selection read may still act. Main-thread only.
    var snippetCaptureSelectionGeneration: UInt64 = 0
    /// Selection reader closure used by the New Snippet from Selection hotkey (injectable for tests).
    var snippetCaptureSelectionReader: (@escaping (SelectionReader.Outcome) -> Void) -> Void = { completion in
        SelectionReader.readSelectionForExplicitUserAction(completion: completion)
    }

    /// Plain-text clipboard provider used by the New Snippet from Clipboard hotkey (injectable for tests).
    var snippetCaptureClipboardProvider: () -> String? = {
        PasteboardBroker.shared.readUserClipboardString(rejectTransient: true)
    }

    /// nspasteboard.org privacy markers on the clipboard, read from declared types only so a
    /// marked payload's bytes are never materialized (injectable for tests).
    var snippetCaptureClipboardMarkersProvider: () -> ClipboardPrivacyMarkers = {
        PasteboardBroker.shared.userClipboardPrivacyMarkers()
    }

    /// Live snippet group loader used by Edit Last Expanded Snippet (injectable for tests).
    var snippetCaptureGroupsProvider: () -> [SnippetGroup] = {
        SnippetStore.shared.loadGroups()
    }

    /// Non-blocking toast presenter used by snippet capture and edit-last-expanded hotkeys (injectable for tests).
    var snippetCaptureToastPresenter: (_ message: String, _ symbol: String) -> Void = { message, symbol in
        ToastPanel.show(message, symbol: symbol, preempt: true)
    }

    /// Optional draft presenter override used by tests to intercept `presentNewSnippet(draft:)`.
    var snippetCaptureDraftPresenter: ((SnippetModel) -> Void)?
    /// Optional snippet editor override used by tests to intercept `editSnippetFromPalette(_:)`.
    var snippetEditPresenter: ((SnippetModel) -> Void)?
    /// Per-app mute store used by menu bar and global mute toggle actions (injectable for tests).
    var appMuteStore: AppMuteStore = .shared
    /// Unified app & context rule store used by contextual quick-mute actions (injectable for tests).
    var appRuleStore: AppRuleStore = .shared
    /// Last external app tracker consulted when DevType itself is frontmost (injectable for tests).
    var lastExternalAppTracker: LastExternalAppTracker = .shared
    /// Frontmost bundle ID provider used by mute target resolution (injectable for tests).
    var frontmostAppBundleIDProvider: () -> String? = {
        AXContextChecker.shared.frontmostApplicationBundleIdentifier()
    }
    /// Cached frontmost context provider used by contextual quick-mute menu items (injectable for tests).
    var frontmostContextProvider: () -> EventTapEngine.FrontmostContext = {
        EventTapEngine.shared.frontmostContext
    }

    /// Own bundle ID provider used to prevent self-muting (injectable for tests).
    var ownBundleIDProvider: () -> String? = { Bundle.main.bundleIdentifier }
    /// Non-blocking toast presenter used by mute/unmute toggles (injectable for tests).
    var muteToastPresenter: (_ message: String, _ symbol: String) -> Void = { message, symbol in
        // Removing an app from the allowlist uses an xmark symbol but is a routine confirmation.
        ToastPanel.show(message, symbol: symbol, tone: symbol.hasPrefix("exclamationmark") ? .warning : .info)
    }

    /// Live frontmost PID lookup used when waiting for focus return after palette dismissal.
    var frontmostPIDProvider: () -> pid_t? = {
        NSWorkspace.shared.frontmostApplication?.processIdentifier
    }

    /// Delivery coordinator used by Inline Search expansions (injectable for tests).
    var searchExpansionDeliveryPerformer: (
        _ sourceApp: NSRunningApplication?,
        _ allowInitialThirdApp: Bool,
        _ allowInitialAuthAgent: Bool,
        _ onUnavailable: @escaping (SelectionReader.SourceUnavailability) -> Void,
        _ operation: @escaping (@escaping @Sendable () -> Bool) -> Void
    ) -> Void = { sourceApp, allowInitialThirdApp, allowInitialAuthAgent, onUnavailable, operation in
        SourceAppDelivery.perform(
            sourceApp: sourceApp,
            allowInitialThirdApp: allowInitialThirdApp,
            allowInitialAuthAgent: allowInitialAuthAgent,
            onUnavailable: onUnavailable,
            operation: operation
        )
    }

    /// Shared script macro policy and async execution coordinator (injectable for tests).
    var scriptExecutionCoordinator: ScriptMacroExecutionCoordinator = .shared

    /// Non-blocking toast presenter used for script macro policy and execution failures (injectable for tests).
    var scriptMacroToastPresenter: (_ message: String, _ symbol: String) -> Void = { message, symbol in
        ToastPanel.show(message, symbol: symbol, preempt: true)
    }

    /// Fill-in panel presenter used by Inline Search expansions (injectable for tests).
    var searchFillInPresenter: (
        _ title: String,
        _ fields: [FillField],
        _ sourceApp: NSRunningApplication?,
        _ preview: @escaping ([Int: String]) -> FillInPreview,
        _ completion: @escaping ([Int: String]?) -> Void
    ) -> Void = { title, fields, sourceApp, preview, completion in
        FillInPanel.present(
            title: title,
            fields: fields,
            sourceApp: sourceApp,
            preview: preview,
            completion: completion
        )
    }

    /// Optional observer invoked right before `searchExpansionDeliveryPerformer` runs in
    /// `injectSearchExpansion`, allowing tests to inspect the final expanded result without
    /// touching `TextInjectionPipeline.shared`.
    var onSearchExpansionPreparedForDelivery: ((SnippetModel, MacroExpansionResult) -> Void)?

    /// Single-flight: launch + CDHash callback must not open Setup twice.
    var onboardingPresentationInFlight = false
    /// Set when the user dismisses Setup without completing it (Skip, or closing the window).
    ///
    /// `presentOnboardingOrRecoveryIfNeeded()` runs twice per launch — once directly, once from
    /// `onIdentityResolved` after `codesign` returns. Skipping only closes the window; it
    /// deliberately does not record completion. So a user who skipped before the hash resolved got
    /// the wizard thrown back in their face a beat later, on top of whatever they had moved on to.
    /// The latch is per-launch: the next launch still offers Setup, as it should.
    var onboardingDismissedThisLaunch = false
    /// True when `CFBundleShortVersionString` changed since the previous launch (e.g. after an
    /// ad-hoc upgrade whose new CDHash invalidated Accessibility or Input Monitoring grants).
    var launchedAfterVersionChange = false
    /// Set when the user completes onboarding via Finish & Open Home so the close observer
    /// raises Preferences on `PreferencesTab.home` after `endSetupActivation()` finishes.
    var openHomeAfterOnboardingClose = false
    /// Set when DevType is quitting so Setup's close confirmation sheet never blocks termination.
    var isTerminating = false
    /// Defaults store queried for onboarding completion state (injectable in tests).
    var onboardingDefaults: UserDefaults = .standard
    /// True while the Setup window is on screen. Recovery and the Tap Failed alert both defer to
    /// it rather than stacking a second permission surface over the first-run flow.
    var isOnboardingVisible: Bool {
        onboardingWindowController?.window?.isVisible == true
    }

    /// Recovery already renders the failed tap, identity, and remediation actions inline. A
    /// second app-modal Tap Failed alert over that window blocks the very controls needed to fix
    /// the problem and can be re-created by each capability refresh.
    var isPermissionRecoveryVisible: Bool {
        permissionWindowController?.window?.isVisible == true
    }

    /// Token for the Setup window's close observer, so re-creating the window cannot register a
    /// second one against the same notification.
    var onboardingCloseObserver: NSObjectProtocol?
    /// Token for the Permission Recovery window's close observer so deferred Crash Reporter
    /// presentation can resume once Recovery closes.
    var permissionRecoveryCloseObserver: NSObjectProtocol?
    let hotkeyManager = HotkeyManager()
    let loc = LocalizationManager.shared
    /// Strong owner of the weakly registered `ThemeEngine` subscription.
    private var themeBinding: AnyObject?
    /// Cancels active voice dictation and speech playback on system sleep, display sleep,
    /// user switch, or screen lock.
    private var voiceLifecycleObserver: VoiceSystemLifecycleObserver?
    /// Invalidates standing `BiometricGate` authorization on system sleep, display sleep,
    /// user switch, screen lock, or switching to a different active application.
    private var biometricLifecycleObserver: BiometricSystemLifecycleObserver?
    /// Applies app-layer runtime side effects for typed `SyncedPreferencesStore` diffs.
    var syncedPreferencesRuntimeCoordinator: SyncedPreferencesRuntimeCoordinator?
    /// Periodic daily timer and wake-from-sleep trigger for automatic update checks.
    private var updateScheduler: UpdateScheduler?
    private var updateStatusObserver: NSObjectProtocol?
    /// Registration tokens for `ResourceGovernor.shared`, unregistered on termination.
    private var resourceGovernorTokens: [UUID] = []
    /// §0.3: banner/alert state for an unreadable, unwritable, or conflicted library.
    var libraryHealthToken: UUID?
    /// Continuous vault health observer token (master key ACL, quarantined archives, legacy items).
    var vaultHealthToken: UUID?
    /// One launch-time escalation per run, not one per observer callback.
    var libraryAlertShown = false
    var activityTransitionTracker = ActivityTransitionTracker()
    /// Tells the user expansion stopped or came back (injectable for tests).
    var expansionLossPresenter: (ActivityTransitionTracker.ExpansionLoss) -> Void = { loss in
        AppDelegate.presentExpansionLoss(loss)
    }

    let expansionAnnouncer = ExpansionAccessibilityAnnouncer()
    var feedbackCoordinator: ExpansionFeedbackCoordinator = .shared

    public func applicationDidFinishLaunching(_ notification: Notification) {
        UncleanExitSentinel.noteLaunch()
        AppActivationPolicyCoordinator.shared.configureBasePolicy(.accessory)
        NSApp.servicesProvider = self
        NSUpdateDynamicServices()
        installLastResortExceptionLogger()
        installMainMenu()

        // §4.5: one-time migration of the legacy per-snippet `usageCount` field
        // into the coalesced sidecar the stats pane reads from.
        SnippetStore.shared.migrateLegacyUsageCounts()

        // Bound rolling library backups and conflict-recovery folders once per launch. Both
        // passes run on utility queues; a failed pass is retried by the next trigger.
        SnippetStore.shared.scheduleRecoveryMaintenance()

        // §8.11: sweep keychain-resident secrets into the encrypted archive. Launch is the
        // moment v2 items are silently readable by the running identity, so this never shows
        // a dialog — after it, copies read the archive and touch no keychain at all.
        // Off the main thread because securityd can *stall* (not just fail) on items with a
        // mismatched identity — measured with a probe; launch must be unwedgeable.
        DispatchQueue.global(qos: .utility).async {
            SecretStore.shared.consolidateSecrets()
            // A failed destructive sweep from a prior run is not represented in the library
            // file, so waiting for another user save would retain that orphan forever. Sweep on
            // every launch after consolidation; failures remain aggregate-only in diagnostics
            // and can be retried from Advanced > Maintenance.
            self.requestOrphanSecretCleanupRetryRefreshingPreferences()
            VaultHealthMonitor.shared.refresh()
        }

        let identity = ProcessIdentity.shared
        DevTypeLog.app.info(
            "[App] launch bundleID=\(DevTypeLog.boundedPublicIdentifier(identity.bundleIdentifier, label: "bundleID"), privacy: .public) packaged=\(identity.isPackaged, privacy: .public) \(DevTypeLog.publicPathMetadata(identity.bundlePath), privacy: .public)"
        )

        setupStatusItem()
        MainActor.assumeIsolated {
            ActivityStatusHUDPanel.bindShared()
            operationCenterObserverToken = AsyncOperationCenter.shared.addObserver(deliverInitial: false) { [weak self] _ in
                self?.refreshActiveOperationsUI()
            }
        }
        bindSnippetStore()
        secretSyncCoordinator.start()
        bindSecretClipboard()
        bindSpeechController()
        let preferencesCoordinator = SyncedPreferencesRuntimeCoordinator()
        preferencesCoordinator.start()
        syncedPreferencesRuntimeCoordinator = preferencesCoordinator
        bindSecretAccessCoordinator()
        bindBiometricLockMenuObserver()
        _ = secretVaultAccessibilityCoordinator
        wireExpansionUsage()
        wireRepetitionSuggestions()
        registerHotkeys()
        wireSecureClipboardPasteHint()
        presentLibraryHealthIfNeeded()
        presentVaultHealthIfNeeded()
        startSecureInputMonitoring()
        LastExternalAppTracker.shared.start()
        syncSelectionMonitorWithAIPreferences()
        AITransformRouter.shared.warmUpLocalAvailabilityInBackground()
        wireTapHealth()
        // §9.1: start mirroring the unified log into process memory immediately, so the
        // diagnostic report can answer for incidents older than what logd retains.
        DevLogMirror.shared.start()
        startResourceGovernance()

        let automaticRollback = UpdateInstaller.reconcileAutomaticRollbackIfNeeded()

        // Confirm clean launch after an in-app update swap (keeps the rollback backup available).
        UpdateInstaller.confirmCleanLaunch()

        let currentShortVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        launchedAfterVersionChange = UpdatePreferences.recordLaunchedVersion(currentShortVersion)
        if launchedAfterVersionChange {
            DevTypeLog.app.notice(
                "[App] detected version change on launch version=\(currentShortVersion ?? "nil", privacy: .public)"
            )
        }

        // §7.5: runs once a day by default unless the user turned off automatic checks in
        // Preferences. Reports only a genuine update — never a failure — so a launch without
        // connectivity stays silent. Async and off the launch path.
        UpdateFlow.checkAutomaticallyIfDue()
        MainActor.assumeIsolated {
            updateScheduler = UpdateScheduler {
                UpdateFlow.checkAutomaticallyIfDue()
            }
        }
        updateStatusObserver = NotificationCenter.default.addObserver(
            forName: UpdatePreferences.didChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.refreshCheckForUpdatesMenuItem()
        }

        NotificationCenter.default.addObserver(
            forName: .devTypeLanguageChanged,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.installMainMenu(force: true)
            self?.rebuildMenu()
            PreferencesWindowController.shared.refreshLocalization()
            self?.refreshSnippetManagerLocalization()
            if let recovery = self?.permissionWindowController?.contentViewController
                as? PermissionRecoveryController,
               recovery.view.window?.isVisible == true {
                recovery.refreshLocalization()
            }
            if let onboarding = self?.onboardingWindowController?.contentViewController
                as? PermissionOnboardingController,
               onboarding.view.window?.isVisible == true {
                onboarding.refreshLocalization()
            }
            if let crashReporter = self?.crashReporterWindowController,
               crashReporter.window?.isVisible == true {
                crashReporter.refreshLocalization()
            }
        }

        NotificationCenter.default.addObserver(
            forName: .devTypePreferencesChanged,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.updateDynamicMenuItems()
            self?.syncVoiceEventTapConfiguration()
        }

        // §5.2: Differentiate Without Color / Reduce Motion / Reduce Transparency
        // / Increase Contrast are observed centrally by `ThemeEngine`.
        MainActor.assumeIsolated {
            let binding = AppDelegateThemeBinding(owner: self)
            themeBinding = binding
            ThemeEngine.shared.register(binding, applyImmediately: false)
        }

        voiceLifecycleObserver = VoiceSystemLifecycleObserver { [weak self] in
            VoiceDictationController.shared.cancelDictation()
            DispatchQueue.main.async {
                self?.speechSelectionGeneration &+= 1
                self?.speechController.stop()
                self?.stopSpeaking(nil)
                PreferencesWindowController.shared.stopSpeechPreview()
            }
        }
        biometricLifecycleObserver = BiometricSystemLifecycleObserver { [weak self] event in
            let coordinator = self?.resolvedSecretSessionLockdownCoordinator() ?? .shared
            switch event {
            case .appSwitch:
                coordinator.handle(.appSwitch)
            case .systemSecurityBoundary:
                coordinator.handle(.systemSecurityBoundary)
            case .systemWake:
                coordinator.handle(.systemWake)
            }
        }

        PermissionCoordinator.shared.start(
            onStatusChanged: { [weak self] status in
                self?.handleCoordinatorStatus(status)
            },
            onTapStartFailed: { [weak self] in
                guard let self else { return }
                self.lastTapStartFailed = true
                DevTypeLog.permission.error(
                    "[Permission] tap start failed — presenting Tap Failed alert"
                )
                self.presentTapFailedAlert()
            },
            onIdentityResolved: { [weak self] hash in
                ProcessIdentity.backfillOnboardingCDHashIfNeeded(currentCDHash: hash)
                // Re-evaluate after nil→hash race; may open Recovery on identity change.
                self?.presentOnboardingOrRecoveryIfNeeded()
            }
        )

        presentOnboardingOrRecoveryIfNeeded()
        DispatchQueue.main.async { [weak self] in
            if let automaticRollback {
                MainActor.assumeIsolated {
                    UpdateFlow.presentAutomaticRollbackNotice(automaticRollback)
                }
            }
            self?.presentCrashReporterIfNeeded()
        }
        warnIfCompetitorExpandersRunning()
        // Tap-failure alert is wired via coordinator `onTapStartFailed` (start + Finish refresh).
        refreshStatusItemUI()
    }

    public func applicationDidBecomeActive(_ notification: Notification) {
        PermissionCoordinator.shared.handleApplicationDidBecomeActive()
        if SnippetStore.shared.pendingSecretCleanupCount > 0 {
            requestOrphanSecretCleanupRetryRefreshingPreferences()
        }
        if isPermissionRecoveryVisible,
           let recovery = permissionWindowController?.contentViewController as? PermissionRecoveryController {
            recovery.refreshFromAppActivation()
        }
        if isOnboardingVisible,
           let onboarding = onboardingWindowController?.contentViewController as? PermissionOnboardingController {
            onboarding.refreshFromAppActivation()
        }
        if PreferencesWindowController.shared.window?.isVisible == true {
            PreferencesWindowController.shared.refreshPermissionState()
        }
        refreshSecretProtectionSetup()
        refreshStatusItemUI()
    }

    /// §4.5: usage counters live in a coalesced sidecar now — flush the tail of
    /// the current session so a quit does not lose the last few expansions.
    public func applicationDidResignActive(_ notification: Notification) {
        // Drop any standing Touch ID authorization when DevType goes to the background. The reuse
        // window exists so copying two secrets in a row is one prompt, not so that walking away
        // and coming back is still covered by a check made before you left.
        resolvedSecretSessionLockdownCoordinator().handle(.appSwitch)
    }

    public func applicationWillTerminate(_ notification: Notification) {
        isTerminating = true
        // macOS quits and reopens DevType after its Input Monitoring switch is turned on, and that
        // looks like any other quit. Return to Setup instead of leaving the user with no window.
        if isOnboardingVisible {
            ProcessIdentity.markReopenSetupOnLaunch(defaults: onboardingDefaults)
            (onboardingWindowController?.contentViewController as? PermissionOnboardingController)?.noteTermination()
        }
        stopResourceGovernance()
        voiceLifecycleObserver?.invalidate()
        voiceLifecycleObserver = nil
        biometricLifecycleObserver?.invalidate()
        biometricLifecycleObserver = nil
        syncedPreferencesRuntimeCoordinator?.stop()
        syncedPreferencesRuntimeCoordinator = nil
        MainActor.assumeIsolated {
            updateScheduler?.invalidate()
            updateScheduler = nil
        }
        if let updateStatusObserver {
            NotificationCenter.default.removeObserver(updateStatusObserver)
            self.updateStatusObserver = nil
        }
        VoiceDictationController.shared.cancelForTermination()
        VoiceSpeechController.shared.stopForTermination()
        PreferencesWindowController.shared.stopSpeechPreview()

        // A server DevType spawned must not outlive it. A resident embedded Whisper context needs
        // no unload here: process exit releases it, and an async unload would not run anyway.
        WhisperServerController.shared.stopIfManaged()
        speechSelectionGeneration &+= 1
        speechController.stop()
        if let speechObserverToken {
            speechController.removeStateObserver(speechObserverToken)
            self.speechObserverToken = nil
        }
        if let speechEnabledObserver {
            NotificationCenter.default.removeObserver(speechEnabledObserver)
            self.speechEnabledObserver = nil
        }

        // Before anything else can fail: quitting must not be the way a copied secret outlives
        // its clear timer, which dies with the process. Still guarded by change-count ownership,
        // so quitting never wipes something the user copied after us.
        if let secretClipboardObserverToken {
            secretClipboard.removeObserver(secretClipboardObserverToken)
            self.secretClipboardObserverToken = nil
        }
        cancelBiometricLockMenuObservers?()
        cancelBiometricLockMenuObservers = nil
        secretVaultAccessibilityCoordinator.reset()
        resolvedSecretSessionLockdownCoordinator().handle(.termination)
        secretSyncCoordinator.flushAndShutdownForTermination()
        SnippetStore.shared.flushUsageStats()
        LastExternalAppTracker.shared.stop()
        EventTapEngine.shared.shutdownTapThread()
        if let libraryHealthToken {
            LibraryHealthMonitor.shared.removeObserver(libraryHealthToken)
        }
        if let operationCenterObserverToken {
            AsyncOperationCenter.shared.removeObserver(operationCenterObserverToken)
        }
        MainActor.assumeIsolated {
            AsyncOperationCenter.shared.cancelAll()
        }
        stopLateCrashReportWatcher()
        DevTypeLog.app.info("[App] terminate — usage stats flushed")
        UpdateInstaller.noteCleanTermination()
        UncleanExitSentinel.noteCleanTermination()
    }

    private func startResourceGovernance() {
        stopResourceGovernance()
        WhisperServerController.shared.setDictationActiveProvider {
            VoiceDictationController.shared.isDictationActive
        }
        let governor = ResourceGovernor.shared
        resourceGovernorTokens = [
            SnippetSearch.registerWithResourceGovernor(governor),
            SnippetThumbnailCache.shared.registerWithResourceGovernor(governor),
            DevLogMirror.shared.registerWithResourceGovernor(governor),
            WhisperServerController.shared.registerWithResourceGovernor(governor)
        ]
        governor.start()
    }

    private func stopResourceGovernance() {
        let governor = ResourceGovernor.shared
        governor.stop()
        for token in resourceGovernorTokens {
            governor.unregister(token)
        }
        resourceGovernorTokens.removeAll()
    }

}

/// AppDelegate's `ThemeEngine` subscription. A separate object because conforming
/// AppDelegate itself to the `@MainActor` `ThemeReactive` protocol infers main-actor
/// isolation onto every AppDelegate method, which the nonisolated default-argument closures
/// that call it (HomeViewController, SnippetEditorSheet) cannot satisfy.
private final class AppDelegateThemeBinding: ThemeReactive {
    private weak var owner: AppDelegate?

    init(owner: AppDelegate) {
        self.owner = owner
    }

    func applyTheme(_ snapshot: ThemeSnapshot) {
        owner?.refreshStatusItemUI()
    }
}

// MARK: - Internal test hooks

extension AppDelegate {
    var statusMenuForTesting: NSMenu? { statusMenu }
    var troubleshootingMenuItemForTesting: NSMenuItem? { troubleshootingMenuItem }
    var permissionRecoveryMenuItemForTesting: NSMenuItem? { permissionRecoveryMenuItem }
    var completeSetupMenuItemForTesting: NSMenuItem? { completeSetupMenuItem }
    var fixPermissionsMenuItemForTesting: NSMenuItem? { fixPermissionsMenuItem }
    var setupWizardMenuItemForTesting: NSMenuItem? { setupWizardMenuItem }
    var diagnosticsMenuItemForTesting: NSMenuItem? { diagnosticsMenuItem }
    var pauseResumeSpeakingMenuItemForTesting: NSMenuItem? { pauseResumeSpeakingMenuItem }
    var statusToggleMenuItemForTesting: NSMenuItem? { statusToggleMenuItem }
    var pauseTemporarilyMenuItemForTesting: NSMenuItem? { pauseTemporarilyMenuItem }
    var muteFrontmostMenuItemForTesting: NSMenuItem? { muteFrontmostMenuItem }
    var stopSpeakingMenuItemForTesting: NSMenuItem? { stopSpeakingMenuItem }
    var focusVoiceHUDMenuItemForTesting: NSMenuItem? { focusVoiceHUDMenuItem }
    var focusActivityHUDMenuItemForTesting: NSMenuItem? { focusActivityHUDMenuItem }
    var menuHeaderStatusPillForTesting: PillBadgeView? { menuHeaderStatusPill }
    var checkForUpdatesMenuItemForTesting: NSMenuItem? { checkForUpdatesMenuItem }
    var undoAIMenuItemForTesting: NSMenuItem? { undoAIMenuItem }
    var showLastMessageMenuItemForTesting: NSMenuItem? { showLastMessageMenuItem }
    var recentDictationsSubmenuForTesting: NSMenu? { recentDictationsSubmenu }
    var recentDictationsMenuControllerForTesting: RecentDictationsMenuController? {
        recentDictationsMenuController
    }

    func rebuildMenuForTesting() { rebuildMenu() }
    func updateDynamicMenuItemsForTesting() { updateDynamicMenuItems() }
    func refreshStatusItemUIForTesting() { refreshStatusItemUI() }
    func refreshActiveOperationsMenuForTesting() { refreshActiveOperationsUI() }
}
