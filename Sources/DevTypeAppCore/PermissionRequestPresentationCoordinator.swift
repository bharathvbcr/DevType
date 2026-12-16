import AppKit
import ExpanderEngine

/// Shared state machine coordinating macOS System Settings activation observation,
/// floating drag companion presentation, focus-aware single-flight request settle
/// tracking, and non-destructive grant confirmation for permission windows
/// (Setup and Recovery).
///
/// Presenting the companion only after System Settings activates (or after an explicit
/// Open Settings launch succeeds) keeps native macOS permission dialogs unobstructed,
/// while deferring settle escalation until DevType regains focus prevents premature
/// failure warnings, bypass banners, and tap-failure alerts during active prompts.
@MainActor
final class PermissionRequestPresentationCoordinator {
    enum State: Equatable {
        case idle
        case awaitingSettings(PermissionKind)
        case presentingCompanion(PermissionKind)
        case confirmingGrant(PermissionKind)
    }

    enum SettleState: Equatable {
        case idle
        case settling(PermissionKind)
        case deferredUntilActivation(PermissionKind)
    }

    enum SettleOutcome: Equatable {
        case granted(PermissionKind, PermissionSnapshot)
        case stillMissing(PermissionKind, PermissionSnapshot)
    }

    let dragCompanion: PermissionDragCompanionController
    private let workspaceNotificationCenter: NotificationCenter
    private let isApplicationActiveProvider: () -> Bool
    private let requestSettleInterval: TimeInterval
    var anchorScreenProvider: (() -> NSScreen?)?
    var onPermissionGranted: ((PermissionKind, PermissionSnapshot) -> Void)?

    private(set) var state: State = .idle
    private(set) var settleState: SettleState = .idle
    private var systemSettingsActivationObserver: NSObjectProtocol?
    private var pendingSettleWorkItem: DispatchWorkItem?
    private var settleGeneration: UInt64 = 0
    private var pendingSettleSnapshotProvider: (() -> PermissionSnapshot)?
    private var pendingSettleCompletion: ((SettleOutcome) -> Void)?
    private var requestInFlightOverrideForTesting: Bool?

    var isObservingSystemSettingsActivation: Bool {
        systemSettingsActivationObserver != nil
    }

    var isApplicationActive: Bool {
        isApplicationActiveProvider()
    }

    var isRequestInFlight: Bool {
        requestInFlightOverrideForTesting ?? (settleState != .idle)
    }

    init(
        dragCompanion: PermissionDragCompanionController,
        workspaceNotificationCenter: NotificationCenter = NSWorkspace.shared.notificationCenter,
        isApplicationActiveProvider: @escaping () -> Bool = { NSApplication.shared.isActive },
        requestSettleInterval: TimeInterval = 1.0,
        anchorScreenProvider: (() -> NSScreen?)? = nil,
        onPermissionGranted: ((PermissionKind, PermissionSnapshot) -> Void)? = nil
    ) {
        self.dragCompanion = dragCompanion
        self.workspaceNotificationCenter = workspaceNotificationCenter
        self.isApplicationActiveProvider = isApplicationActiveProvider
        self.requestSettleInterval = requestSettleInterval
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
        pendingSettleWorkItem?.cancel()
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

    /// True when `kind` is satisfied in `snapshot` across all requestable permission types
    /// (Input Monitoring, Accessibility, and Post Events).
    static func isGranted(kind: PermissionKind, snapshot: PermissionSnapshot) -> Bool {
        switch kind {
        case .accessibility:
            return snapshot.canUseAX
        case .inputMonitoring:
            return snapshot.canListenTap
        case .postEvent:
            return snapshot.canPostEvents
        case .microphone, .speechRecognition:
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

    /// Schedules a single-flight settle pass for `kind` (Input Monitoring, Accessibility,
    /// or Post Events). If the timer fires while DevType is inactive or the drag companion
    /// is visible, escalation is deferred until `handleApplicationDidBecomeActive(snapshot:)`.
    func scheduleRequestSettle(
        for kind: PermissionKind,
        snapshotProvider: @escaping () -> PermissionSnapshot,
        onSettled: @escaping (SettleOutcome) -> Void
    ) {
        cancelPendingSettle()
        settleState = .settling(kind)
        pendingSettleSnapshotProvider = snapshotProvider
        pendingSettleCompletion = onSettled
        let generation = settleGeneration

        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                self?.handleSettleTimerFired(for: kind, generation: generation)
            }
        }
        pendingSettleWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + requestSettleInterval, execute: work)
    }

    /// Resolves a deferred (or already-granted) settle against a fresh `PermissionSnapshot`
    /// when DevType regains focus. Returns `true` if a settle outcome was delivered.
    @discardableResult
    func handleApplicationDidBecomeActive(snapshot: PermissionSnapshot) -> Bool {
        switch settleState {
        case .idle:
            handlePermissionSnapshot(snapshot)
            return false
        case .settling(let kind):
            if Self.isGranted(kind: kind, snapshot: snapshot) {
                resolvePendingSettle(for: kind, snapshot: snapshot, granted: true)
                return true
            }
            return false
        case .deferredUntilActivation(let kind):
            let granted = Self.isGranted(kind: kind, snapshot: snapshot)
            resolvePendingSettle(for: kind, snapshot: snapshot, granted: granted)
            return true
        }
    }

    /// Cancels any pending or deferred request settle without invoking its callback.
    func cancelPendingSettle() {
        settleGeneration &+= 1
        pendingSettleWorkItem?.cancel()
        pendingSettleWorkItem = nil
        pendingSettleSnapshotProvider = nil
        pendingSettleCompletion = nil
        settleState = .idle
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
    /// an active green grant confirmation timer. Granting the pending request cancels any
    /// pending or deferred settle immediately without showing failure copy.
    func handlePermissionSnapshot(_ snapshot: PermissionSnapshot) {
        switch settleState {
        case .settling(let settlingKind), .deferredUntilActivation(let settlingKind):
            if Self.isGranted(kind: settlingKind, snapshot: snapshot) {
                cancelPendingSettle()
            }
        case .idle:
            break
        }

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

    /// Immediately cancels any pending settle, stops System Settings observation,
    /// resets to `.idle`, and hides the companion.
    func dismissImmediately() {
        cancelPendingSettle()
        stopObservingSystemSettingsActivation()
        state = .idle
        dragCompanion.dismiss()
    }

    func setRequestInFlightForTesting(_ inFlight: Bool) {
        requestInFlightOverrideForTesting = inFlight ? true : nil
        if !inFlight {
            cancelPendingSettle()
        }
    }

    // MARK: - Private

    private func shouldDeferSettle() -> Bool {
        if !isApplicationActiveProvider() {
            return true
        }
        if case .presentingCompanion = state {
            return true
        }
        return false
    }

    private func handleSettleTimerFired(for kind: PermissionKind, generation: UInt64) {
        guard settleGeneration == generation else { return }
        guard case .settling(let settlingKind) = settleState, settlingKind == kind else { return }
        pendingSettleWorkItem = nil

        let snapshot = pendingSettleSnapshotProvider?()
            ?? PermissionSnapshot(canListenTap: false, canUseAX: false, canPostEvents: false)
        if Self.isGranted(kind: kind, snapshot: snapshot) {
            resolvePendingSettle(for: kind, snapshot: snapshot, granted: true)
            return
        }

        if shouldDeferSettle() {
            settleState = .deferredUntilActivation(kind)
            return
        }

        resolvePendingSettle(for: kind, snapshot: snapshot, granted: false)
    }

    private func resolvePendingSettle(
        for kind: PermissionKind,
        snapshot: PermissionSnapshot,
        granted: Bool
    ) {
        let completion = pendingSettleCompletion
        cancelPendingSettle()
        if granted {
            handlePermissionSnapshot(snapshot)
            completion?(.granted(kind, snapshot))
        } else {
            completion?(.stillMissing(kind, snapshot))
        }
    }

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
        switch settleState {
        case .settling(let settlingKind), .deferredUntilActivation(let settlingKind):
            if settlingKind == kind {
                cancelPendingSettle()
            }
        case .idle:
            break
        }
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
