import AppKit
import ExpanderEngine

/// The confirm, reset, relaunch sequence behind the Reset Permissions button in Setup and in
/// Permission Recovery.
@MainActor
final class PermissionResetFlow {
    typealias Handler = (
        _ kinds: Set<PermissionKind>,
        _ completion: @escaping (PermissionResetService.Outcome) -> Void
    ) -> Void

    /// `nil` for a bare binary, whose permissions belong to whichever app launched it.
    nonisolated static func liveHandler() -> Handler? {
        guard let service = PermissionResetService.forRunningApp() else { return nil }
        return { kinds, completion in service.resetAsync(kinds, completion: completion) }
    }

    private let handler: Handler?
    private let stopEventTap: () -> Void
    private let relaunch: () -> Bool
    private let loc = LocalizationManager.shared

    private(set) var isRunning = false

    /// Called when `isRunning` changes, so the owner can disable its button.
    var onRunningChanged: (() -> Void)?
    /// Called with text for the user when the reset or the relaunch did not happen.
    var onFailure: ((String) -> Void)?

    init(
        handler: Handler?,
        stopEventTap: @escaping () -> Void = { EventTapEngine.shared.stop() },
        relaunch: @escaping () -> Bool
    ) {
        self.handler = handler
        self.stopEventTap = stopEventTap
        self.relaunch = relaunch
    }

    var isAvailable: Bool { handler != nil }

    func start(kinds: Set<PermissionKind>, window: NSWindow?) {
        guard handler != nil, !isRunning, !kinds.isEmpty else { return }
        let names = PermissionCopy.localized(using: loc).capabilityNames(for: kinds)
        DevTypeAlert.confirm(
            title: loc.s("permission.reset.confirm.title"),
            message: loc.s("permission.reset.confirm.message", names),
            confirmTitle: loc.s("permission.reset.confirm.action"),
            destructive: true,
            window: window
        ) { [weak self] in
            self?.perform(kinds)
        }
    }

    private func perform(_ kinds: Set<PermissionKind>) {
        guard let handler, !isRunning else { return }
        isRunning = true
        onRunningChanged?()
        // A keyboard tap must not outlive the grant it was created under: macOS can leave the
        // whole session without key events.
        if kinds.contains(.inputMonitoring) || kinds.contains(.accessibility) {
            stopEventTap()
        }
        handler(kinds) { [weak self] outcome in
            self?.finish(outcome)
        }
    }

    private func finish(_ outcome: PermissionResetService.Outcome) {
        isRunning = false
        onRunningChanged?()
        if outcome.isComplete {
            DevTypeLog.app.info("[App] relaunch after permission reset")
            // A failed spawn must not become an unrequested quit.
            if !relaunch() {
                onFailure?(loc.s("recovery.relaunchFailed"))
            }
        } else {
            let names = PermissionCopy.localized(using: loc).capabilityNames(for: Set(outcome.failed))
            onFailure?(loc.s("permission.reset.failed", names))
        }
    }
}
