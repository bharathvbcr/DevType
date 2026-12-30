import AppKit
import Carbon
import ExpanderEngine
import ServiceManagement

extension AppDelegate {
    @objc func openSnippetManager(_ sender: Any?) {
        if snippetWindowController == nil || snippetWindowController?.window == nil {
            let viewController = SnippetManagerViewController()
            let window = NSWindow(contentViewController: viewController)
            window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
            let initialWidth = SnippetInspectorLayoutPolicy.defaultWindowWidth(
                visibleScreenWidth: NSScreen.main?.visibleFrame.width
            )
            window.setContentSize(NSSize(width: initialWidth, height: 600))
            window.minSize = NSSize(width: 700, height: 460)
            // §6.1: window titles were hardcoded English.
            DevTypeTheme.styleWindow(window, title: loc.s("window.snippets"))
            window.dtRestoreFrame(named: "DevTypeSnippetManagerWindow")
            window.isReleasedWhenClosed = false
            snippetWindowController = NSWindowController(window: window)
            snippetManagerRenderedLanguage = loc.language
        } else if snippetManagerRenderedLanguage != loc.language {
            refreshSnippetManagerLocalization()
        }

        guard let window = snippetWindowController?.window else { return }
        AppActivationPolicyCoordinator.shared.trackWindow(window)
        WindowOrdering.makeKeyAndOrderFront(window, context: "Snippets")
        NSApp.activate(ignoringOtherApps: true)
        DispatchQueue.main.async {
            WindowOrdering.makeKeyAndOrderFront(window, context: "Snippets")
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    func openSnippetManager(filteringBy filterChip: SnippetFilterChip) {
        openSnippetManager(nil)
        (snippetWindowController?.contentViewController as? SnippetManagerViewController)?
            .showAllSnippets(filteredBy: filterChip)
    }

    func openSnippetManager(selecting snippetID: UUID) {
        openSnippetManager(nil)
        (snippetWindowController?.contentViewController as? SnippetManagerViewController)?
            .selectSnippet(withID: snippetID)
    }

    /// Rebuilds AppKit labels that were materialized in the previous language while carrying
    /// transient manager navigation and its undo stack forward. A visible editor sheet owns
    /// unsaved input, so replacement is deferred until the next show rather than dropping it.
    func refreshSnippetManagerLocalization() {
        guard let window = snippetWindowController?.window else { return }
        DevTypeTheme.styleWindow(window, title: loc.s("window.snippets"))
        guard snippetManagerRenderedLanguage != loc.language else { return }
        guard window.attachedSheet == nil,
              let current = window.contentViewController as? SnippetManagerViewController else {
            return
        }
        if current.inspectorController.hasUnsavedChanges,
           !current.flushPendingInspectorEditIfValid() {
            return
        }

        let replacement = SnippetManagerViewController(
            restorationState: current.localizationState(),
            snippetUndoManager: current.snippetUndoManager,
            snippetUndoTarget: current.snippetUndoTarget
        )
        window.contentViewController = replacement
        snippetManagerRenderedLanguage = loc.language
    }

    @objc func openRecentActivity(_ sender: Any?) {
        ActivityCenterViewController.show()
    }

    @MainActor
    @objc func openDictationHistory(_ sender: Any?) {
        DictationHistoryWindowController.show()
    }

    @objc func openTranscriptionStudio(_ sender: Any?) {
        openTranscriptionStudio(enqueueing: [])
    }

    func openTranscriptionStudio(
        enqueueing urls: [URL],
        origin: TranscriptionStudioWindowController.EnqueueOrigin = .studio
    ) {
        if transcriptionStudioWindowController == nil || transcriptionStudioWindowController?.window == nil {
            transcriptionStudioWindowController = TranscriptionStudioWindowController()
        }
        guard let controller = transcriptionStudioWindowController else { return }
        controller.showAndActivate()
        if !urls.isEmpty {
            controller.enqueueFiles(urls, origin: origin)
        }
    }

    /// Menu-bar "Diagnostics…": same window as Recovery, pre-selected on the
    /// Diagnostics tab so the OSLog dump is one click from the menu bar.
    @objc func openDiagnostics(_ sender: Any?) {
        openPermissionRecovery(sender)
        (permissionWindowController?.contentViewController as? PermissionRecoveryController)?
            .showDiagnostics()
    }

    @objc func openPermissionRecovery(_ sender: Any?) {
        // Setup owns the screen while it is up. Recovery covers the same three capabilities from
        // the same probe, so stacking it over the wizard gives the user two windows disagreeing
        // about which button to press next — and two claims on the activation policy.
        if isOnboardingVisible {
            DevTypeLog.permission.info(
                "[Permission] UI → Recovery requested while Setup is open; focusing Setup instead"
            )
            WindowOrdering.makeKeyAndOrderFront(onboardingWindowController?.window, context: "Onboarding")
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        DevTypeLog.permission.info("[Permission] UI → open Permission Recovery")
        if permissionWindowController == nil || permissionWindowController?.window == nil {
            let viewController = PermissionRecoveryController(onStatusChanged: { [weak self] in
                let notify = {
                    self?.refreshStatusItemUI()
                    NotificationCenter.default.post(name: .devTypeLiveStatusChanged, object: nil)
                }
                if Thread.isMainThread {
                    notify()
                } else {
                    DispatchQueue.main.async(execute: notify)
                }
            })
            let window = NSWindow(contentViewController: viewController)
            window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
            PermissionRecoveryWindowLayout.apply(to: window)
            DevTypeTheme.styleWindow(window, title: loc.s("window.recovery"))
            window.dtRestoreFrame(named: "DevTypePermissionRecoveryWindow")
            window.isReleasedWhenClosed = false
            if let permissionRecoveryCloseObserver {
                NotificationCenter.default.removeObserver(permissionRecoveryCloseObserver)
            }
            permissionRecoveryCloseObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.willCloseNotification,
                object: window,
                queue: .main
            ) { [weak self] _ in
                DispatchQueue.main.async { [weak self] in
                    self?.presentCrashReporterIfNeeded()
                }
            }
            permissionWindowController = NSWindowController(window: window)
        }

        guard let window = permissionWindowController?.window else { return }
        AppActivationPolicyCoordinator.shared.trackWindow(window)
        WindowOrdering.makeKeyAndOrderFront(window, context: "PermissionRecovery")
        NSApp.activate(ignoringOtherApps: true)
        DispatchQueue.main.async {
            WindowOrdering.makeKeyAndOrderFront(window, context: "PermissionRecovery")
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    @objc func openOnboarding(_ sender: Any? = nil) {
        if let recoveryWindow = permissionWindowController?.window, recoveryWindow.isVisible {
            DevTypeLog.permission.info(
                "[Permission] UI → closing Permission Recovery before opening Setup"
            )
            recoveryWindow.close()
        }
        // Single-flight: launch path + onIdentityResolved can both call presentOnboardingOrRecoveryIfNeeded.
        if let existing = onboardingWindowController?.window, existing.isVisible {
            DevTypeLog.permission.debug("[Permission] UI → onboarding already visible (single-flight)")
            onboardingPresentationInFlight = false
            AppActivationPolicyCoordinator.shared.trackWindow(existing)
            PermissionRequester.shared.beginSetupActivation()
            WindowOrdering.makeKeyAndOrderFront(existing, context: "Onboarding")
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        DevTypeLog.permission.info("[Permission] UI → open onboarding wizard")
        openHomeAfterOnboardingClose = false
        if onboardingWindowController == nil || onboardingWindowController?.window == nil {
            let viewController = PermissionOnboardingController(
                onDeferred: { [weak self] in
                    self?.openHomeAfterOnboardingClose = true
                },
                onFinished: { [weak self] didComplete in
                    self?.onboardingPresentationInFlight = false
                    if didComplete {
                        self?.openHomeAfterOnboardingClose = true
                    }
                    self?.refreshStatusItemUI()
                    if PreferencesWindowController.shared.window?.isVisible == true {
                        PreferencesWindowController.shared.refreshPermissionState()
                    }
                    PermissionCoordinator.shared.refresh(presentTapFailureAlert: true)
                }
            )
            let window = NSWindow(contentViewController: viewController)
            window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
            window.setContentSize(NSSize(width: 620, height: 640))
            window.minSize = NSSize(width: 620, height: 640)
            DevTypeTheme.styleWindow(window, title: loc.s("window.setup"))
            // Deliberately not frame-restoring: setup is a one-time flow and centring at the
            // default 620x640 size is the right initial presentation every time it appears,
            // while remaining resizable for 1.5x Dynamic Type.
            window.center()
            window.isReleasedWhenClosed = false
            window.delegate = viewController
            // Replace rather than accumulate: a re-created window would otherwise leave the
            // previous block-based observer registered against a dead window forever.
            if let onboardingCloseObserver {
                NotificationCenter.default.removeObserver(onboardingCloseObserver)
            }
            onboardingCloseObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.willCloseNotification,
                object: window,
                queue: .main
            ) { [weak self] _ in
                guard let self else { return }
                self.onboardingPresentationInFlight = false
                let shouldOpenHome = self.openHomeAfterOnboardingClose
                self.openHomeAfterOnboardingClose = false
                PermissionRequester.shared.endSetupActivation()
                // Covers every dismissal, including the close button — which never reaches
                // Skip or Finish, so nothing else would refresh the menu or set the latch.
                if !ProcessIdentity.isOnboardingCompleted() {
                    DevTypeLog.permission.info(
                        "[Permission] Setup closed without completing — not re-presenting this launch"
                    )
                    self.onboardingDismissedThisLaunch = true
                }
                PermissionCoordinator.shared.refresh(presentTapFailureAlert: false)
                self.refreshStatusItemUI()
                if shouldOpenHome {
                    DispatchQueue.main.async { [weak self] in
                        self?.openPreferences(nil, tab: .home)
                    }
                }
                DispatchQueue.main.async { [weak self] in
                    self?.presentCrashReporterIfNeeded()
                }
            }
            onboardingWindowController = NSWindowController(window: window)
        } else if let onboarding = onboardingWindowController?.window?.contentViewController
            as? PermissionOnboardingController {
            // The window is retained across closes; start the wizard over rather than
            // reopening on whatever step it was dismissed from.
            onboarding.prepareForPresentation()
        }
        AppActivationPolicyCoordinator.shared.trackWindow(onboardingWindowController?.window)
        PermissionRequester.shared.beginSetupActivation()
        WindowOrdering.makeKeyAndOrderFront(onboardingWindowController?.window, context: "Onboarding")
        NSApp.activate(ignoringOtherApps: true)
        onboardingPresentationInFlight = false
    }

    /// Presents the Crash Reporter window once per newly detected crash incident.
    /// Defers automatically while Setup or Permission Recovery is open and resumes when closed.
    func presentCrashReporterIfNeeded() {
        guard let incident = deferredCrashIncident ?? UncleanExitSentinel.pendingCrashIncident() else {
            return
        }
        // An unclean exit with no validated .ips (Force Quit, kill, power loss, a debugger stop)
        // is not a crash worth interrupting launch for. However, macOS ReportCrash can finish
        // writing the .ips shortly after a fast relaunch, so watch DiagnosticReports briefly
        // before marking the incident handled.
        guard CrashReporterWindowController.shouldAutoPresent(
            ipsStatus: CrashBundleExporter.inspectIPSAttachment(
                for: incident,
                diagnosticReportsDirectory: crashReporterDiagnosticReportsDirectory
            )
        ) else {
            if incident.ipsFilename == nil, startLateCrashReportWatcherIfNeeded(for: incident) {
                return
            }
            deferredCrashIncident = nil
            UncleanExitSentinel.markPendingCrashIncidentHandled(id: incident.id)
            DevTypeLog.app.info(
                "[Diagnostics] unclean exit without a crash report; not presenting Crash Reporter"
            )
            return
        }
        stopLateCrashReportWatcher()
        if isOnboardingVisible || onboardingPresentationInFlight || isPermissionRecoveryVisible {
            deferredCrashIncident = incident
            DevTypeLog.app.info(
                "[Diagnostics] deferring Crash Reporter while Setup or Permission Recovery is open"
            )
            return
        }
        deferredCrashIncident = nil
        UncleanExitSentinel.markPendingCrashIncidentHandled(id: incident.id)
        if let crashReporterPresenter {
            crashReporterPresenter(incident)
        } else {
            openCrashReporter(for: incident)
        }
    }

    /// Starts the short-lived `DiagnosticReports` watcher if this incident has not yet been
    /// watched. Returns `true` when watching is active, or `false` when watcher setup is skipped
    /// (for example, when `DiagnosticReports` is missing or unreadable).
    func startLateCrashReportWatcherIfNeeded(for incident: CrashIncidentRecord) -> Bool {
        if let activeWatcher = lateCrashReportWatcher, activeWatcher.incidentID == incident.id {
            return true
        }
        guard watchedCrashIncidentID != incident.id else {
            return false
        }
        watchedCrashIncidentID = incident.id
        let incidentID = incident.id
        guard let watcher = lateCrashReportWatcherFactory(incident, { [weak self] matchedIncident in
            guard let self else { return }
            self.lateCrashReportWatcher = nil
            if let matchedIncident {
                self.deferredCrashIncident = matchedIncident
                self.presentCrashReporterIfNeeded()
            } else {
                self.deferredCrashIncident = nil
                UncleanExitSentinel.markPendingCrashIncidentHandled(id: incidentID)
                DevTypeLog.app.info(
                    "[Diagnostics] late crash report watch window expired without a matching report"
                )
            }
        }) else {
            return false
        }
        lateCrashReportWatcher = watcher
        return true
    }

    func stopLateCrashReportWatcher() {
        lateCrashReportWatcher?.cancel()
        lateCrashReportWatcher = nil
    }

    func openCrashReporter(for incident: CrashIncidentRecord) {
        if let existing = crashReporterWindowController,
           existing.incident.id == incident.id,
           let window = existing.window {
            WindowOrdering.makeKeyAndOrderFront(window, context: "CrashReporter")
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let controller = CrashReporterWindowController(incident: incident) { [weak self] dismissedID in
            UncleanExitSentinel.markPendingCrashIncidentHandled(id: dismissedID)
            if self?.crashReporterWindowController?.incident.id == dismissedID {
                self?.crashReporterWindowController = nil
            }
        }
        crashReporterWindowController = controller
        guard let window = controller.window else { return }
        WindowOrdering.makeKeyAndOrderFront(window, context: "CrashReporter")
        NSApp.activate(ignoringOtherApps: true)
        DispatchQueue.main.async {
            WindowOrdering.makeKeyAndOrderFront(window, context: "CrashReporter")
            NSApp.activate(ignoringOtherApps: true)
        }
    }
}
