import AppKit
import Carbon
import ExpanderEngine
import ServiceManagement

extension AppDelegate {
    func openMainWorkspace(section: MainWorkspaceSection? = nil) {
        MainWorkspaceWindowController.shared.show(section: section, hotkeyManager: hotkeyManager)
    }

    @objc func openWorkspace(_ sender: Any?) {
        openMainWorkspace(section: nil)
    }

    @objc func openSnippetManager(_ sender: Any?) {
        openMainWorkspace(section: .snippets)
    }

    func openSnippetManager(filteringBy filterChip: SnippetFilterChip) {
        MainWorkspaceWindowController.shared.showSnippets(
            filteredBy: filterChip,
            hotkeyManager: hotkeyManager
        )
    }

    func openSnippetManager(selecting snippetID: UUID) {
        MainWorkspaceWindowController.shared.showSnippets(
            selecting: snippetID,
            hotkeyManager: hotkeyManager
        )
    }

    @objc func openStatistics(_ sender: Any?) {
        openMainWorkspace(section: .stats)
    }

    /// Rebuilds AppKit labels in the main workspace window when the language changes while
    /// preserving the active section, snippet filters/search, and undo stack.
    func refreshSnippetManagerLocalization() {
        MainWorkspaceWindowController.shared.refreshLocalization()
    }

    @objc func openRecentActivity(_ sender: Any?) {
        openMainWorkspace(section: .activity)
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
            let viewController = PermissionRecoveryController { [weak self] in
                self?.refreshStatusItemUI()
            }
            let window = NSWindow(contentViewController: viewController)
            window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
            PermissionRecoveryWindowLayout.apply(to: window)
            DevTypeTheme.styleWindow(window, title: loc.s("window.recovery"))
            window.dtRestoreFrame(named: "DevTypePermissionRecoveryWindow")
            window.isReleasedWhenClosed = false
            permissionWindowController = NSWindowController(window: window)
        }

        guard let window = permissionWindowController?.window else { return }
        WindowOrdering.makeKeyAndOrderFront(window, context: "PermissionRecovery")
        NSApp.activate(ignoringOtherApps: true)
        DispatchQueue.main.async {
            WindowOrdering.makeKeyAndOrderFront(window, context: "PermissionRecovery")
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    func openOnboarding() {
        // Single-flight: launch path + onIdentityResolved can both call presentOnboardingOrRecoveryIfNeeded.
        if let existing = onboardingWindowController?.window, existing.isVisible {
            DevTypeLog.permission.debug("[Permission] UI → onboarding already visible (single-flight)")
            onboardingPresentationInFlight = false
            PermissionRequester.shared.beginSetupActivation()
            WindowOrdering.makeKeyAndOrderFront(existing, context: "Onboarding")
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        DevTypeLog.permission.info("[Permission] UI → open onboarding wizard")
        if onboardingWindowController == nil || onboardingWindowController?.window == nil {
            let viewController = PermissionOnboardingController { [weak self] in
                self?.onboardingPresentationInFlight = false
                self?.refreshStatusItemUI()
                PermissionCoordinator.shared.refresh(presentTapFailureAlert: true)
            }
            let window = NSWindow(contentViewController: viewController)
            window.styleMask = [.titled, .closable, .miniaturizable]
            window.setContentSize(NSSize(width: 620, height: 640))
            DevTypeTheme.styleWindow(window, title: loc.s("window.setup"))
            // Deliberately not frame-restoring: setup is a fixed-size, non-resizable, one-time
            // flow, and centring is the right presentation every time it appears.
            window.center()
            window.isReleasedWhenClosed = false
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
            }
            onboardingWindowController = NSWindowController(window: window)
        }
        PermissionRequester.shared.beginSetupActivation()
        WindowOrdering.makeKeyAndOrderFront(onboardingWindowController?.window, context: "Onboarding")
        NSApp.activate(ignoringOtherApps: true)
        onboardingPresentationInFlight = false
    }
}
