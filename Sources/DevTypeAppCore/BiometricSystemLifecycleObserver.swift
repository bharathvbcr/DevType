import AppKit
import ExpanderEngine

/// Observes macOS sleep, wake, display sleep, Fast User Switch, screen lock, and active-application
/// transitions and emits typed lifecycle events for `SecretSessionLockdownCoordinator`. Transient
/// Touch ID / authentication-agent activations and same-app reactivation after Touch ID completes
/// are ignored so copying consecutive secrets in the same app preserves the reuse window. Observers
/// are removed cleanly on `invalidate()` and `deinit`.
final class BiometricSystemLifecycleObserver: @unchecked Sendable {
    enum Event: Equatable, Sendable {
        case appSwitch
        case systemSecurityBoundary
        case systemWake
    }

    static let screenIsLockedNotification = Notification.Name("com.apple.screenIsLocked")

    static let workspaceInvalidationNotificationNames: [Notification.Name] = [
        NSWorkspace.willSleepNotification,
        NSWorkspace.screensDidSleepNotification,
        NSWorkspace.sessionDidResignActiveNotification
    ]

    static let authenticationAgentBundleIdentifiers: Set<String> = [
        "com.apple.securityagent",
        "com.apple.coreauthentication.ui",
        "com.apple.localauthentication.uiagent",
        "com.apple.localauthenticationui"
    ]

    private static let authenticationAgentBundlePrefixes: [String] = [
        "com.apple.localauthentication.",
        "com.apple.coreauthentication."
    ]

    private let lock = UnfairLock()
    private let ownBundleIdentifier: @Sendable () -> String?
    private let isAuthorizationInFlight: @Sendable () -> Bool
    private let activatedBundleIdentifier: @Sendable (Notification) -> String?
    private let onEvent: @Sendable (Event) -> Void
    private var registrations: [(center: NotificationCenter, token: NSObjectProtocol)] = []
    private var lastActiveBundleIdentifier: String?

    init(
        workspaceCenter: NotificationCenter = NSWorkspace.shared.notificationCenter,
        distributedCenter: NotificationCenter = DistributedNotificationCenter.default(),
        ownBundleIdentifier: @escaping @Sendable () -> String? = { Bundle.main.bundleIdentifier },
        isAuthorizationInFlight: @escaping @Sendable () -> Bool = { BiometricGate.shared.isAuthorizationInFlight },
        initialFrontmostBundleIdentifier: @escaping @Sendable () -> String? = {
            NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        },
        activatedBundleIdentifier: @escaping @Sendable (Notification) -> String? = {
            BiometricSystemLifecycleObserver.defaultActivatedBundleIdentifier(from: $0)
        },
        onEvent: @escaping @Sendable (Event) -> Void
    ) {
        self.ownBundleIdentifier = ownBundleIdentifier
        self.isAuthorizationInFlight = isAuthorizationInFlight
        self.activatedBundleIdentifier = activatedBundleIdentifier
        self.onEvent = onEvent

        if let initialBundle = Self.normalizedBundleIdentifier(initialFrontmostBundleIdentifier()),
           !Self.isAuthenticationAgent(bundleIdentifier: initialBundle) {
            lastActiveBundleIdentifier = initialBundle
        }

        var tokens: [(center: NotificationCenter, token: NSObjectProtocol)] = []
        tokens.reserveCapacity(Self.workspaceInvalidationNotificationNames.count + 3)

        for name in Self.workspaceInvalidationNotificationNames {
            let token = workspaceCenter.addObserver(forName: name, object: nil, queue: nil) { _ in
                onEvent(.systemSecurityBoundary)
            }
            tokens.append((workspaceCenter, token))
        }

        let lockToken = distributedCenter.addObserver(
            forName: Self.screenIsLockedNotification,
            object: nil,
            queue: nil
        ) { _ in
            onEvent(.systemSecurityBoundary)
        }
        tokens.append((distributedCenter, lockToken))

        let wakeToken = workspaceCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: nil
        ) { _ in
            onEvent(.systemWake)
        }
        tokens.append((workspaceCenter, wakeToken))

        let activateToken = workspaceCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: nil
        ) { [weak self] notification in
            self?.handleApplicationActivation(notification)
        }
        tokens.append((workspaceCenter, activateToken))

        lock.withLock {
            registrations = tokens
        }
    }

    static func defaultActivatedBundleIdentifier(from notification: Notification) -> String? {
        (notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.bundleIdentifier
    }

    static func isAuthenticationAgent(bundleIdentifier: String?) -> Bool {
        guard let normalized = normalizedBundleIdentifier(bundleIdentifier) else {
            return false
        }
        if authenticationAgentBundleIdentifiers.contains(normalized) {
            return true
        }
        return authenticationAgentBundlePrefixes.contains { normalized.hasPrefix($0) }
    }

    private static func normalizedBundleIdentifier(_ bundleIdentifier: String?) -> String? {
        guard let trimmed = bundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return nil
        }
        return trimmed.lowercased()
    }

    private func handleApplicationActivation(_ notification: Notification) {
        let activated = Self.normalizedBundleIdentifier(activatedBundleIdentifier(notification))

        if Self.isAuthenticationAgent(bundleIdentifier: activated) {
            return
        }

        if isAuthorizationInFlight(),
           let activated,
           let own = Self.normalizedBundleIdentifier(ownBundleIdentifier()),
           activated == own {
            return
        }

        let shouldInvalidate = lock.withLock { () -> Bool in
            guard let activated else {
                lastActiveBundleIdentifier = nil
                return true
            }
            if lastActiveBundleIdentifier == activated {
                return false
            }
            lastActiveBundleIdentifier = activated
            return true
        }

        if shouldInvalidate {
            onEvent(.appSwitch)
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
