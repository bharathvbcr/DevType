import AppKit
import ExpanderEngine

/// Cancels active voice dictation whenever macOS enters sleep, sleeps the display, switches user
/// sessions, or locks the screen. Observers are removed cleanly on `invalidate()` and `deinit`.
final class VoiceSystemLifecycleObserver: @unchecked Sendable {
    static let screenIsLockedNotification = Notification.Name("com.apple.screenIsLocked")

    static let workspaceNotificationNames: [Notification.Name] = [
        NSWorkspace.willSleepNotification,
        NSWorkspace.screensDidSleepNotification,
        NSWorkspace.sessionDidResignActiveNotification
    ]

    private let lock = UnfairLock()
    private var registrations: [(center: NotificationCenter, token: NSObjectProtocol)] = []

    init(
        workspaceCenter: NotificationCenter = NSWorkspace.shared.notificationCenter,
        distributedCenter: NotificationCenter = DistributedNotificationCenter.default(),
        onCancel: @escaping @Sendable () -> Void
    ) {
        var tokens: [(center: NotificationCenter, token: NSObjectProtocol)] = []
        tokens.reserveCapacity(Self.workspaceNotificationNames.count + 1)

        for name in Self.workspaceNotificationNames {
            let token = workspaceCenter.addObserver(forName: name, object: nil, queue: nil) { _ in
                onCancel()
            }
            tokens.append((workspaceCenter, token))
        }

        let lockToken = distributedCenter.addObserver(
            forName: Self.screenIsLockedNotification,
            object: nil,
            queue: nil
        ) { _ in
            onCancel()
        }
        tokens.append((distributedCenter, lockToken))

        lock.withLock {
            registrations = tokens
        }
    }

    func invalidate() {
        let removed = lock.withLock { () -> [(center: NotificationCenter, token: NSObjectProtocol)] in
            let current = registrations
            registrations.removeAll()
            return current
        }
        for (center, token) in removed {
            center.removeObserver(token)
        }
    }

    deinit {
        invalidate()
    }
}
