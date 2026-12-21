import AppKit

/// Arbitrates `NSApp.setActivationPolicy(_:)` across DevType's titled windows and
/// `PermissionRequester` holds (Setup and TCC prompts).
///
/// DevType runs as a `.accessory` menu-bar app when no titled windows are open and no
/// permission prompt hold is active. Opening any tracked titled window or acquiring a hold
/// promotes the app to `.regular` so standard macOS menu bar items, Command-Tab, and Dock
/// restoration work. Minimized windows stay tracked until `NSWindow.willCloseNotification`.
public final class AppActivationPolicyCoordinator {
    public static let shared = AppActivationPolicyCoordinator()

    public enum Hold: Hashable {
        case setup
        case prompt
    }

    private final class TrackedWindow {
        weak var window: NSWindow?
        var closeObserver: NSObjectProtocol?

        init(window: NSWindow, closeObserver: NSObjectProtocol) {
            self.window = window
            self.closeObserver = closeObserver
        }
    }

    private let currentPolicyProvider: () -> NSApplication.ActivationPolicy?
    private let applyPolicyHandler: (NSApplication.ActivationPolicy) -> Bool
    private let notificationCenter: NotificationCenter
    private var basePolicy: NSApplication.ActivationPolicy = .accessory
    private var trackedWindows: [ObjectIdentifier: TrackedWindow] = [:]
    private var activeHolds: Set<Hold> = []
    private var activeOverlayHolds: Set<UUID> = []

    public init(
        currentPolicy: @escaping () -> NSApplication.ActivationPolicy? = { NSApp?.activationPolicy() },
        applyPolicy: @escaping (NSApplication.ActivationPolicy) -> Bool = { policy in
            NSApp?.setActivationPolicy(policy) ?? false
        },
        notificationCenter: NotificationCenter = .default
    ) {
        self.currentPolicyProvider = currentPolicy
        self.applyPolicyHandler = applyPolicy
        self.notificationCenter = notificationCenter
    }

    deinit {
        for entry in trackedWindows.values {
            if let observer = entry.closeObserver {
                notificationCenter.removeObserver(observer)
            }
        }
    }

    /// Number of currently tracked live titled windows (including minimized windows).
    public var trackedWindowCount: Int {
        pruneDeallocatedWindows()
        return trackedWindows.count
    }

    /// The activation policy currently desired by tracked windows and active holds.
    public var desiredPolicy: NSApplication.ActivationPolicy {
        pruneDeallocatedWindows()
        return (!trackedWindows.isEmpty || !activeHolds.isEmpty) ? .regular : basePolicy
    }

    public func hasHold(_ hold: Hold) -> Bool {
        activeHolds.contains(hold)
    }

    /// Whether at least one external interactive overlay hold is currently active.
    public var hasActiveOverlayHold: Bool {
        !activeOverlayHolds.isEmpty
    }

    /// Number of currently active external interactive overlay holds.
    public var activeOverlayHoldCount: Int {
        activeOverlayHolds.count
    }

    /// Acquires an external overlay hold that defers background activation policy transitions
    /// while a floating interactive overlay is open, without changing the current policy or
    /// dropping tracked titled windows.
    @discardableResult
    public func acquireOverlayHold(id: UUID = UUID(), reason: String) -> UUID {
        activeOverlayHolds.insert(id)
        DevTypeLog.app.debug(
            "[Activation] acquired overlay hold (\(reason, privacy: .public), overlayHolds=\(self.activeOverlayHolds.count, privacy: .public), windows=\(self.trackedWindows.count, privacy: .public))"
        )
        return id
    }

    /// Releases a previously acquired external overlay hold and reconciles any deferred policy
    /// transition once no overlay holds remain active.
    public func releaseOverlayHold(_ id: UUID, reason: String) {
        guard activeOverlayHolds.remove(id) != nil else { return }
        DevTypeLog.app.debug(
            "[Activation] released overlay hold (\(reason, privacy: .public), overlayHolds=\(self.activeOverlayHolds.count, privacy: .public), windows=\(self.trackedWindows.count, privacy: .public))"
        )
        if activeOverlayHolds.isEmpty {
            syncPolicy(reason: reason)
        }
    }

    /// Sets the baseline policy restored once all titled windows close and all holds release.
    public func configureBasePolicy(_ policy: NSApplication.ActivationPolicy) {
        basePolicy = policy
        syncPolicy(reason: "basePolicy")
    }

    /// Tracks a titled window until it posts `NSWindow.willCloseNotification` (or deallocates).
    /// Idempotent when called repeatedly for the same open window.
    public func trackWindow(_ window: NSWindow?) {
        guard let window else { return }
        pruneDeallocatedWindows()
        let id = ObjectIdentifier(window)
        if trackedWindows[id] == nil {
            let observer = notificationCenter.addObserver(
                forName: NSWindow.willCloseNotification,
                object: window,
                queue: .main
            ) { [weak self] _ in
                self?.untrackWindow(id: id, reason: "windowWillClose")
            }
            trackedWindows[id] = TrackedWindow(window: window, closeObserver: observer)
        }
        syncPolicy(reason: "trackWindow")
    }

    /// Explicitly stops tracking a window and re-evaluates the activation policy.
    public func untrackWindow(_ window: NSWindow?) {
        guard let window else { return }
        untrackWindow(id: ObjectIdentifier(window), reason: "untrackWindow")
    }

    /// Acquires a named `.regular` activation hold (such as Setup or an active TCC prompt).
    public func acquireHold(_ hold: Hold, reason: String) {
        activeHolds.insert(hold)
        syncPolicy(reason: reason)
    }

    /// Releases a previously acquired `.regular` activation hold and restores the base policy
    /// only if no titled windows or other holds remain active.
    public func releaseHold(_ hold: Hold, reason: String) {
        guard activeHolds.remove(hold) != nil else { return }
        syncPolicy(reason: reason)
    }

    private func untrackWindow(id: ObjectIdentifier, reason: String) {
        if let entry = trackedWindows.removeValue(forKey: id),
           let observer = entry.closeObserver {
            notificationCenter.removeObserver(observer)
        }
        syncPolicy(reason: reason)
    }

    private func pruneDeallocatedWindows() {
        let deadIDs = trackedWindows.compactMap { key, entry in
            entry.window == nil ? key : nil
        }
        for id in deadIDs {
            if let entry = trackedWindows.removeValue(forKey: id),
               let observer = entry.closeObserver {
                notificationCenter.removeObserver(observer)
            }
        }
    }

    private func syncPolicy(reason: String) {
        pruneDeallocatedWindows()
        guard activeOverlayHolds.isEmpty else {
            DevTypeLog.app.debug(
                "[Activation] deferring policy sync while overlay hold active (\(reason, privacy: .public), overlayHolds=\(self.activeOverlayHolds.count, privacy: .public), windows=\(self.trackedWindows.count, privacy: .public))"
            )
            return
        }
        let target = (!trackedWindows.isEmpty || !activeHolds.isEmpty) ? .regular : basePolicy
        guard let current = currentPolicyProvider() else { return }
        guard current != target else { return }
        let changed = applyPolicyHandler(target)
        if changed {
            DevTypeLog.app.info(
                "[Activation] policy \(String(describing: current), privacy: .public) → \(String(describing: target), privacy: .public) (\(reason, privacy: .public), windows=\(self.trackedWindows.count, privacy: .public), holds=\(self.activeHolds.count, privacy: .public))"
            )
        }
    }
}
