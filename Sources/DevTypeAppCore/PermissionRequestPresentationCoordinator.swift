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
    enum State: Equatable {
        case idle
        case awaitingSettings(PermissionKind)
        case presentingCompanion(PermissionKind)
        case confirmingGrant(PermissionKind)
    }

    let dragCompanion: PermissionDragCompanionController
    private let workspaceNotificationCenter: NotificationCenter
    var anchorScreenProvider: (() -> NSScreen?)?
    var onPermissionGranted: ((PermissionKind, PermissionSnapshot) -> Void)?

    private(set) var state: State = .idle
    private var systemSettingsActivationObserver: NSObjectProtocol?

    var isObservingSystemSettingsActivation: Bool {
        systemSettingsActivationObserver != nil
    }

    init(
        dragCompanion: PermissionDragCompanionController,
        workspaceNotificationCenter: NotificationCenter = NSWorkspace.shared.notificationCenter,
        anchorScreenProvider: (() -> NSScreen?)? = nil,
        onPermissionGranted: ((PermissionKind, PermissionSnapshot) -> Void)? = nil
    ) {
        self.dragCompanion = dragCompanion
        self.workspaceNotificationCenter = workspaceNotificationCenter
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
        if let systemSettingsActivationObserver {
            workspaceNotificationCenter.removeObserver(systemSettingsActivationObserver)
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
        startObservingSystemSettingsActivation()
    }

    /// Handles an activated application bundle identifier (from `NSWorkspace` or tests).
    /// Opens the companion once when System Settings activates while awaiting settings.
    func handleActivatedApplication(bundleIdentifier: String) {
        guard case .awaitingSettings(let kind) = state,
              SettingsDeepLinker.systemSettingsBundleIdentifiers.contains(bundleIdentifier) else {
            return
        }
        stopObservingSystemSettingsActivation()
        presentCompanion(for: kind, anchorScreen: anchorScreenProvider?())
    }

    /// Presents the companion immediately after `SettingsDeepLinker` confirms Settings launched.
    func openSettingsSucceeded(for kind: PermissionKind, anchorScreen: NSScreen? = nil) {
        guard Self.isEligibleKind(kind) else {
            dismissImmediately()
            return
        }
        stopObservingSystemSettingsActivation()
        presentCompanion(for: kind, anchorScreen: anchorScreen ?? anchorScreenProvider?())
    }

    /// Reconciles coordinator state against a fresh `PermissionSnapshot` without cancelling
    /// an active green grant confirmation timer.
    func handlePermissionSnapshot(_ snapshot: PermissionSnapshot) {
        switch state {
        case .idle:
            return
        case .awaitingSettings(let kind), .presentingCompanion(let kind):
            guard PermissionDragCompanionController.isGranted(kind: kind, snapshot: snapshot) else {
                return
            }
            stopObservingSystemSettingsActivation()
            if dragCompanion.isVisible {
                state = .confirmingGrant(kind)
                if !dragCompanion.completeGrant(for: kind, snapshot: snapshot) {
                    state = .idle
                }
            } else {
                state = .idle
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

    /// Immediately stops System Settings observation, resets to `.idle`, and hides the companion.
    func dismissImmediately() {
        stopObservingSystemSettingsActivation()
        state = .idle
        dragCompanion.dismiss()
    }

    // MARK: - Private

    private func presentCompanion(for kind: PermissionKind, anchorScreen: NSScreen?) {
        dragCompanion.show(for: kind, anchorScreen: anchorScreen)
        if dragCompanion.isVisible {
            state = .presentingCompanion(kind)
        } else {
            state = .idle
        }
    }

    private func startObservingSystemSettingsActivation() {
        stopObservingSystemSettingsActivation()
        systemSettingsActivationObserver = workspaceNotificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            MainActor.assumeIsolated {
                self?.handleWorkspaceApplicationActivation(notification)
            }
        }
    }

    private func stopObservingSystemSettingsActivation() {
        if let systemSettingsActivationObserver {
            workspaceNotificationCenter.removeObserver(systemSettingsActivationObserver)
            self.systemSettingsActivationObserver = nil
        }
    }

    private func handleWorkspaceApplicationActivation(_ notification: Notification) {
        guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
              let bundleIdentifier = app.bundleIdentifier else {
            return
        }
        handleActivatedApplication(bundleIdentifier: bundleIdentifier)
    }

    private func handleCompanionPermissionGranted(
        kind: PermissionKind,
        snapshot: PermissionSnapshot
    ) {
        stopObservingSystemSettingsActivation()
        state = .confirmingGrant(kind)
        onPermissionGranted?(kind, snapshot)
    }

    private func handleCompanionDismissed() {
        switch state {
        case .presentingCompanion, .confirmingGrant:
            stopObservingSystemSettingsActivation()
            state = .idle
        case .idle, .awaitingSettings:
            break
        }
    }
}
