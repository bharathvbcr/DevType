import AppKit
import ExpanderEngine

/// Triggers due automatic update checks during long-running menu-bar sessions via a
/// repeating timer and macOS wake-from-sleep notifications.
///
/// The scheduler itself performs no network requests; it delegates to `onCheckDue`,
/// which enforces `UpdatePreferences.automaticCheckEnabled` and `automaticCheckInterval`.
@MainActor
final class UpdateScheduler {
    /// Poll cadence for checking whether `UpdatePreferences.automaticCheckInterval` has elapsed.
    static let defaultPollInterval: TimeInterval = 60 * 60

    private var timer: Timer?
    private var wakeObserver: NSObjectProtocol?
    private let workspaceCenter: NotificationCenter
    private let onCheckDue: @MainActor () -> Void

    init(
        pollInterval: TimeInterval = UpdateScheduler.defaultPollInterval,
        workspaceCenter: NotificationCenter = NSWorkspace.shared.notificationCenter,
        onCheckDue: @escaping @MainActor () -> Void
    ) {
        self.workspaceCenter = workspaceCenter
        self.onCheckDue = onCheckDue

        let scheduled = Timer.scheduledTimer(
            withTimeInterval: pollInterval,
            repeats: true
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.onCheckDue()
            }
        }
        scheduled.tolerance = min(pollInterval * 0.1, 5 * 60)
        self.timer = scheduled

        self.wakeObserver = workspaceCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.onCheckDue()
            }
        }
    }

    func invalidate() {
        timer?.invalidate()
        timer = nil
        if let wakeObserver {
            workspaceCenter.removeObserver(wakeObserver)
            self.wakeObserver = nil
        }
    }

    deinit {
        timer?.invalidate()
        if let wakeObserver {
            workspaceCenter.removeObserver(wakeObserver)
        }
    }
}
