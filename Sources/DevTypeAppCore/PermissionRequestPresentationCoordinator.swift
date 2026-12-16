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
    static let securityAgentBundleIdentifier = "com.apple.SecurityAgent"
    static let finderBundleIdentifier = "com.apple.finder"
    static let defaultFinderGraceInterval: TimeInterval = 5.0

    enum State: Equatable {
        case idle
        case awaitingSettings(PermissionKind)
        case presentingCompanion(PermissionKind)
        case confirmingGrant(PermissionKind)
    }

    let dragCompanion: PermissionDragCompanionController
    private let workspaceNotificationCenter: NotificationCenter
    private let ownBundleIdentifierProvider: () -> String?
    private let finderGraceInterval: TimeInterval
    private let nowProvider: () -> Date
    var anchorScreenProvider: (() -> NSScreen?)?
    var onPermissionGranted: ((PermissionKind, PermissionSnapshot) -> Void)?

    private(set) var state: State = .idle
    private var workspaceObservers: [NSObjectProtocol] = []
    private var finderGraceUntil: Date?

    var isObservingSystemSettingsActivation: Bool {
        !workspaceObservers.isEmpty
    }

    init(
        dragCompanion: PermissionDragCompanionController,
        workspaceNotificationCenter: NotificationCenter = NSWorkspace.shared.notificationCenter,
        ownBundleIdentifierProvider: @escaping () -> String? = { ProcessIdentity.shared.bundleIdentifier },
        finderGraceInterval: TimeInterval = PermissionRequestPresentationCoordinator.defaultFinderGraceInterval,
        nowProvider: @escaping () -> Date = Date.init,
        anchorScreenProvider: (() -> NSScreen?)? = nil,
        onPermissionGranted: ((PermissionKind, PermissionSnapshot) -> Void)? = nil
    ) {
        self.dragCompanion = dragCompanion
        self.workspaceNotificationCenter = workspaceNotificationCenter
        self.ownBundleIdentifierProvider = ownBundleIdentifierProvider
        self.finderGraceInterval = finderGraceInterval
        self.nowProvider = nowProvider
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

        let existingOnRevealInFinder = dragCompanion.onRevealInFinder
        dragCompanion.onRevealInFinder = { [weak self] in
            existingOnRevealInFinder?()
            self?.handleCompanionRevealInFinder()
        }
    }

    deinit {
        for observer in workspaceObservers {
            workspaceNotificationCenter.removeObserver(observer)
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
    /// Opens the companion when System Settings activates while awaiting settings, and dismisses
    /// an active companion if an unrelated app takes focus.
    func handleActivatedApplication(bundleIdentifier: String) {
        switch state {
        case .awaitingSettings(let kind):
            guard SettingsDeepLinker.systemSettingsBundleIdentifiers.contains(bundleIdentifier) else {
                return
            }
            presentCompanion(for: kind, anchorScreen: anchorScreenProvider?())
        case .presentingCompanion:
            guard !isAllowedActiveApplication(bundleIdentifier: bundleIdentifier) else {
                return
            }
            dismissImmediately()
        case .idle, .confirmingGrant:
            return
        }
    }

    /// Handles a terminated application bundle identifier (from `NSWorkspace` or tests).
    /// Dismisses an active companion when System Settings terminates.
    func handleTerminatedApplication(bundleIdentifier: String) {
        guard case .presentingCompanion = state,
              SettingsDeepLinker.systemSettingsBundleIdentifiers.contains(bundleIdentifier) else {
            return
        }
        dismissImmediately()
    }

    /// Handles a hidden application bundle identifier (from `NSWorkspace` or tests).
    /// Dismisses an active companion when System Settings hides.
    func handleHiddenApplication(bundleIdentifier: String) {
        guard case .presentingCompanion = state,
              SettingsDeepLinker.systemSettingsBundleIdentifiers.contains(bundleIdentifier) else {
            return
        }
        dismissImmediately()
    }

    /// Presents the companion immediately after `SettingsDeepLinker` confirms Settings launched.
    func openSettingsSucceeded(for kind: PermissionKind, anchorScreen: NSScreen? = nil) {
        guard Self.isEligibleKind(kind) else {
            dismissImmediately()
            return
        }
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
            stopObservingWorkspace()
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

    /// Immediately stops workspace observation, resets to `.idle`, and hides the companion.
    func dismissImmediately() {
        stopObservingWorkspace()
        finderGraceUntil = nil
        state = .idle
        dragCompanion.dismiss()
    }

    // MARK: - Private

    private func presentCompanion(for kind: PermissionKind, anchorScreen: NSScreen?) {
        finderGraceUntil = nil
        dragCompanion.show(for: kind, anchorScreen: anchorScreen)
        if dragCompanion.isVisible {
            state = .presentingCompanion(kind)
            startObservingWorkspace()
        } else {
            stopObservingWorkspace()
            state = .idle
        }
    }

    private func isAllowedActiveApplication(bundleIdentifier: String) -> Bool {
        if SettingsDeepLinker.systemSettingsBundleIdentifiers.contains(bundleIdentifier) {
            return true
        }
        if bundleIdentifier == Self.securityAgentBundleIdentifier {
            return true
        }
        if let ownBundleID = ownBundleIdentifierProvider(), !ownBundleID.isEmpty,
           bundleIdentifier == ownBundleID {
            return true
        }
        if let mainBundleID = Bundle.main.bundleIdentifier, !mainBundleID.isEmpty,
           bundleIdentifier == mainBundleID {
            return true
        }
        if bundleIdentifier == Self.finderBundleIdentifier,
           let deadline = finderGraceUntil,
           nowProvider() <= deadline {
            return true
        }
        return false
    }

    private func handleCompanionRevealInFinder() {
        guard case .presentingCompanion = state else { return }
        finderGraceUntil = nowProvider().addingTimeInterval(finderGraceInterval)
    }

    private func startObservingWorkspace() {
        guard workspaceObservers.isEmpty else { return }

        let activateObserver = workspaceNotificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            MainActor.assumeIsolated {
                self?.handleWorkspaceApplicationActivation(notification)
            }
        }

        let terminateObserver = workspaceNotificationCenter.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            MainActor.assumeIsolated {
                self?.handleWorkspaceApplicationTermination(notification)
            }
        }

        let hideObserver = workspaceNotificationCenter.addObserver(
            forName: NSWorkspace.didHideApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            MainActor.assumeIsolated {
                self?.handleWorkspaceApplicationHide(notification)
            }
        }

        workspaceObservers = [activateObserver, terminateObserver, hideObserver]
    }

    private func stopObservingWorkspace() {
        for observer in workspaceObservers {
            workspaceNotificationCenter.removeObserver(observer)
        }
        workspaceObservers.removeAll()
    }

    private func handleWorkspaceApplicationActivation(_ notification: Notification) {
        guard let bundleIdentifier = Self.bundleIdentifier(from: notification) else { return }
        handleActivatedApplication(bundleIdentifier: bundleIdentifier)
    }

    private func handleWorkspaceApplicationTermination(_ notification: Notification) {
        guard let bundleIdentifier = Self.bundleIdentifier(from: notification) else { return }
        handleTerminatedApplication(bundleIdentifier: bundleIdentifier)
    }

    private func handleWorkspaceApplicationHide(_ notification: Notification) {
        guard let bundleIdentifier = Self.bundleIdentifier(from: notification) else { return }
        handleHiddenApplication(bundleIdentifier: bundleIdentifier)
    }

    private static func bundleIdentifier(from notification: Notification) -> String? {
        guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else {
            return nil
        }
        return app.bundleIdentifier
    }

    private func handleCompanionPermissionGranted(
        kind: PermissionKind,
        snapshot: PermissionSnapshot
    ) {
        stopObservingWorkspace()
        finderGraceUntil = nil
        state = .confirmingGrant(kind)
        onPermissionGranted?(kind, snapshot)
    }

    private func handleCompanionDismissed() {
        switch state {
        case .presentingCompanion, .confirmingGrant:
            stopObservingWorkspace()
            finderGraceUntil = nil
            state = .idle
        case .idle, .awaitingSettings:
            break
        }
    }
}
