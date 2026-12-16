import AppKit
import ExpanderEngine

/// Shared state machine coordinating macOS System Settings activation observation,
/// floating drag companion presentation, and non-destructive grant confirmation for
/// permission windows (Setup and Recovery).
///
/// Presenting the companion only after System Settings activates (or after an explicit
/// Open Settings launch succeeds) keeps native macOS permission dialogs unobstructed,
/// while routing granted snapshots through `completeGrant(for:snapshot:)` preserves the
/// companion's 1.2s green confirmation and VoiceOver announcement.
@MainActor
final class PermissionRequestPresentationCoordinator {
    static let defaultSuspensionTimeout: TimeInterval = 300

    enum State: Equatable {
        case idle
        case awaitingSettings(PermissionKind)
        case presentingCompanion(PermissionKind)
        case suspended(PermissionKind)
        case confirmingGrant(PermissionKind)
    }

    let dragCompanion: PermissionDragCompanionController
    private let workspaceNotificationCenter: NotificationCenter
    private let suspensionTimeout: TimeInterval
    var anchorScreenProvider: (() -> NSScreen?)?
    var onPermissionGranted: ((PermissionKind, PermissionSnapshot) -> Void)?

    private(set) var state: State = .idle
    private var systemSettingsActivationObserver: NSObjectProtocol?
    private var systemSettingsTerminationObserver: NSObjectProtocol?
    private var suspensionTimeoutWorkItem: DispatchWorkItem?

    var isObservingSystemSettingsActivation: Bool {
        systemSettingsActivationObserver != nil
    }

    var hasActiveSuspensionTimeoutForTesting: Bool {
        suspensionTimeoutWorkItem != nil
    }

    init(
        dragCompanion: PermissionDragCompanionController,
        workspaceNotificationCenter: NotificationCenter = NSWorkspace.shared.notificationCenter,
        suspensionTimeout: TimeInterval = defaultSuspensionTimeout,
        anchorScreenProvider: (() -> NSScreen?)? = nil,
        onPermissionGranted: ((PermissionKind, PermissionSnapshot) -> Void)? = nil
    ) {
        self.dragCompanion = dragCompanion
        self.workspaceNotificationCenter = workspaceNotificationCenter
        self.suspensionTimeout = suspensionTimeout
        self.anchorScreenProvider = anchorScreenProvider
        self.onPermissionGranted = onPermissionGranted

        let existingOnPermissionGranted = dragCompanion.onPermissionGranted
        dragCompanion.onPermissionGranted = { [weak self] kind, snapshot in
            existingOnPermissionGranted?(kind, snapshot)
            self?.handleCompanionPermissionGranted(kind: kind, snapshot: snapshot)
        }

        let existingOnDismissed = dragCompanion.onDismissed
        dragCompanion.onDismissed = { [weak self] in
            existingOnDismissed?()
            self?.handleCompanionDismissed()
        }
    }

    deinit {
        suspensionTimeoutWorkItem?.cancel()
        if let systemSettingsActivationObserver {
            workspaceNotificationCenter.removeObserver(systemSettingsActivationObserver)
        }
        if let systemSettingsTerminationObserver {
            workspaceNotificationCenter.removeObserver(systemSettingsTerminationObserver)
        }
    }

    /// True only for Accessibility or Input Monitoring — the two TCC lists that support
    /// the System Settings drag companion.
    static func isEligibleKind(_ kind: PermissionKind) -> Bool {
        switch kind {
        case .accessibility, .inputMonitoring:
            return true
        case .postEvent, .microphone, .speechRecognition:
            return false
        }
    }

    /// Begins observing System Settings activation after a native TCC request for `kind`.
    /// Does not open the floating companion until System Settings actually activates.
    func beginRequest(for kind: PermissionKind) {
        dismissImmediately()
        guard Self.isEligibleKind(kind) else { return }
        state = .awaitingSettings(kind)
        startObservingWorkspace()
    }

    /// Handles an activated application bundle identifier (from `NSWorkspace` or tests).
    /// Presents the companion when System Settings activates, suspends it when an unrelated
    /// app takes focus, and resumes it when System Settings reactivates before timeout.
    func handleActivatedApplication(bundleIdentifier: String) {
        let isSystemSettings = SettingsDeepLinker.systemSettingsBundleIdentifiers.contains(bundleIdentifier)
        switch state {
        case .idle, .confirmingGrant:
            return
        case .awaitingSettings(let kind):
            guard isSystemSettings else { return }
            presentCompanion(for: kind, anchorScreen: anchorScreenProvider?())
        case .presentingCompanion(let kind):
            guard !isSystemSettings else { return }
            suspendCompanion(for: kind)
        case .suspended(let kind):
            guard isSystemSettings else { return }
            resumeCompanion(for: kind)
        }
    }

    /// Handles a terminated application bundle identifier (from `NSWorkspace` or tests).
    /// Permanently dismisses the companion when System Settings quits.
    func handleTerminatedApplication(bundleIdentifier: String) {
        guard SettingsDeepLinker.systemSettingsBundleIdentifiers.contains(bundleIdentifier) else {
            return
        }
        switch state {
        case .awaitingSettings, .presentingCompanion, .suspended:
            dismissImmediately()
        case .idle, .confirmingGrant:
            return
        }
    }

    /// Presents the companion immediately after `SettingsDeepLinker` confirms Settings launched.
    func openSettingsSucceeded(for kind: PermissionKind, anchorScreen: NSScreen? = nil) {
        guard Self.isEligibleKind(kind) else {
            dismissImmediately()
            return
        }
        cancelSuspensionTimeout()
        startObservingWorkspace()
        presentCompanion(for: kind, anchorScreen: anchorScreen ?? anchorScreenProvider?())
    }

    /// Reconciles coordinator state against a fresh `PermissionSnapshot` without cancelling
    /// an active green grant confirmation timer.
    func handlePermissionSnapshot(_ snapshot: PermissionSnapshot) {
        switch state {
        case .idle:
            return
        case .awaitingSettings(let kind), .presentingCompanion(let kind), .suspended(let kind):
            guard PermissionDragCompanionController.isGranted(kind: kind, snapshot: snapshot) else {
                return
            }
            cancelSuspensionTimeout()
            stopObservingWorkspace()
            if dragCompanion.isVisible {
                state = .confirmingGrant(kind)
                if !dragCompanion.completeGrant(for: kind, snapshot: snapshot) {
                    state = .idle
                }
            } else {
                state = .idle
                dragCompanion.dismiss()
            }
        case .confirmingGrant:
            if !dragCompanion.isVisible {
                state = .idle
            }
        }
    }

    /// Refreshes visible companion copy when the selected app language changes.
    func refreshLocalization() {
        dragCompanion.refreshLocalization()
    }

    /// Immediately stops System Settings observation, cancels any suspension timeout,
    /// resets to `.idle`, and hides the companion.
    func dismissImmediately() {
        cancelSuspensionTimeout()
        stopObservingWorkspace()
        state = .idle
        dragCompanion.dismiss()
    }

    // MARK: - Private

    private func presentCompanion(for kind: PermissionKind, anchorScreen: NSScreen?) {
        cancelSuspensionTimeout()
        dragCompanion.show(for: kind, anchorScreen: anchorScreen)
        if dragCompanion.isVisible {
            state = .presentingCompanion(kind)
            if systemSettingsActivationObserver == nil || systemSettingsTerminationObserver == nil {
                startObservingWorkspace()
            }
        } else {
            stopObservingWorkspace()
            state = .idle
        }
    }

    private func suspendCompanion(for kind: PermissionKind) {
        dragCompanion.suspend()
        state = .suspended(kind)
        scheduleSuspensionTimeout()
    }

    private func resumeCompanion(for kind: PermissionKind) {
        cancelSuspensionTimeout()
        dragCompanion.resume(anchorScreen: anchorScreenProvider?())
        if dragCompanion.isVisible {
            state = .presentingCompanion(kind)
        } else {
            stopObservingWorkspace()
            state = .idle
        }
    }

    private func scheduleSuspensionTimeout() {
        cancelSuspensionTimeout()
        guard suspensionTimeout >= 0 else { return }
        if suspensionTimeout == 0 {
            expireSuspension()
            return
        }
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                self?.expireSuspension()
            }
        }
        suspensionTimeoutWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + suspensionTimeout, execute: work)
    }

    private func cancelSuspensionTimeout() {
        suspensionTimeoutWorkItem?.cancel()
        suspensionTimeoutWorkItem = nil
    }

    private func expireSuspension() {
        suspensionTimeoutWorkItem = nil
        guard case .suspended = state else { return }
        dismissImmediately()
    }

    private func startObservingWorkspace() {
        stopObservingWorkspace()
        systemSettingsActivationObserver = workspaceNotificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            MainActor.assumeIsolated {
                self?.handleWorkspaceApplicationActivation(notification)
            }
        }
        systemSettingsTerminationObserver = workspaceNotificationCenter.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            MainActor.assumeIsolated {
                self?.handleWorkspaceApplicationTermination(notification)
            }
        }
    }

    private func stopObservingWorkspace() {
        if let systemSettingsActivationObserver {
            workspaceNotificationCenter.removeObserver(systemSettingsActivationObserver)
            self.systemSettingsActivationObserver = nil
        }
        if let systemSettingsTerminationObserver {
            workspaceNotificationCenter.removeObserver(systemSettingsTerminationObserver)
            self.systemSettingsTerminationObserver = nil
        }
    }

    private func handleWorkspaceApplicationActivation(_ notification: Notification) {
        guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
              let bundleIdentifier = app.bundleIdentifier else {
            return
        }
        handleActivatedApplication(bundleIdentifier: bundleIdentifier)
    }

    private func handleWorkspaceApplicationTermination(_ notification: Notification) {
        guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
              let bundleIdentifier = app.bundleIdentifier else {
            return
        }
        handleTerminatedApplication(bundleIdentifier: bundleIdentifier)
    }

    private func handleCompanionPermissionGranted(
        kind: PermissionKind,
        snapshot: PermissionSnapshot
    ) {
        cancelSuspensionTimeout()
        stopObservingWorkspace()
        state = .confirmingGrant(kind)
        onPermissionGranted?(kind, snapshot)
    }

    private func handleCompanionDismissed() {
        switch state {
        case .presentingCompanion, .suspended, .confirmingGrant:
            cancelSuspensionTimeout()
            stopObservingWorkspace()
            state = .idle
        case .idle, .awaitingSettings:
            break
        }
    }
}
