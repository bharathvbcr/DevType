import AppKit
import ExpanderEngine

/// Centralizes VoiceOver announcements and keyboard/VoiceOver focus restoration across DevType's
/// secret vault flows (`AppDelegate`, `SecretManagerViewController`, `SecretEditorSheet`, and
/// `ToastPanel`).
///
/// Secret isolation: this coordinator accepts only `BiometricGate.LockState`, localized keys,
/// counts, non-secret system error descriptions, and `NSView` references. It never holds the
/// secret store or plaintext secret material.
final class SecretVaultAccessibilityCoordinator: ToastAnnouncementObserver {
    /// The app-wide coordinator. It joins ToastPanel's generic announcement hook on creation, so
    /// toasts and vault speech dedupe against each other without ToastPanel knowing about vaults.
    static let shared: SecretVaultAccessibilityCoordinator = {
        let coordinator = SecretVaultAccessibilityCoordinator()
        ToastPanel.addAnnouncementObserver(coordinator)
        return coordinator
    }()

    typealias TimerScheduler = (TimeInterval, @escaping () -> Void) -> () -> Void

    private struct TimedAnnouncement {
        let message: String
        let timestamp: Date
    }

    let announcementCoordinator: VoiceOverAnnouncementCoordinator

    private let gate: BiometricGate
    private let loc: LocalizationManager
    private let clock: () -> Date
    private let unlockCoalesceInterval: TimeInterval
    private let postToastUnlockDelay: TimeInterval
    private let toastDeduplicationWindow: TimeInterval
    private let scheduleExpiry: TimerScheduler
    private let scheduleDeferred: TimerScheduler
    private let lock = NSLock()

    private var gateObserverToken: UUID?
    private var lastKnownLockState: BiometricGate.LockState
    private var cancelPendingExpiry: (() -> Void)?
    private var cancelPendingUnlock: (() -> Void)?
    private var pendingUnlockMessage: String?
    private var lastToastAnnouncement: TimedAnnouncement?
    private var lastCoordinatorAnnouncement: TimedAnnouncement?

    init(
        gate: BiometricGate = .shared,
        loc: LocalizationManager = .shared,
        clock: @escaping () -> Date = Date.init,
        announcementCoordinator: VoiceOverAnnouncementCoordinator = VoiceOverAnnouncementCoordinator(),
        unlockCoalesceInterval: TimeInterval = 0.25,
        postToastUnlockDelay: TimeInterval = 1.5,
        toastDeduplicationWindow: TimeInterval = 1.0,
        scheduleExpiry: @escaping TimerScheduler = SecretVaultAccessibilityCoordinator.defaultSchedule,
        scheduleDeferred: @escaping TimerScheduler = SecretVaultAccessibilityCoordinator.defaultSchedule
    ) {
        self.gate = gate
        self.loc = loc
        self.clock = clock
        self.announcementCoordinator = announcementCoordinator
        self.unlockCoalesceInterval = unlockCoalesceInterval
        self.postToastUnlockDelay = postToastUnlockDelay
        self.toastDeduplicationWindow = toastDeduplicationWindow
        self.scheduleExpiry = scheduleExpiry
        self.scheduleDeferred = scheduleDeferred

        let initialState = gate.lockState()
        self.lastKnownLockState = initialState
        if case .unlocked(let expiresAt) = initialState {
            scheduleReuseWindowExpiry(expiresAt: expiresAt)
        }

        self.gateObserverToken = gate.addStateObserver { [weak self] state in
            self?.handleLockState(state)
        }
    }

    deinit {
        cancelExpiryTimer()
        cancelPendingUnlockAnnouncement()
        if let gateObserverToken {
            gate.removeStateObserver(gateObserverToken)
        }
    }

    /// Formats a primary message and optional detail into the same spoken form used by
    /// `ToastPanel.show`, ensuring deduplication matches across both surfaces.
    static func composeMessage(_ primary: String, detail: String? = nil) -> String {
        ToastPanel.spokenText(primary, detail: detail)
    }

    // MARK: - Lock State Observation

    /// Processes a `BiometricGate.LockState` update, maintaining the internal reuse-window
    /// expiration timer and announcing locked↔unlocked transitions.
    func handleLockState(_ state: BiometricGate.LockState) {
        lock.lock()
        let previous = lastKnownLockState
        lastKnownLockState = state
        lock.unlock()

        switch state {
        case .unlocked(let expiresAt):
            scheduleReuseWindowExpiry(expiresAt: expiresAt)
            if case .unlocked = previous {
                return
            }
            let remaining = expiresAt.timeIntervalSince(clock())
            let seconds = max(1, Int(ceil(remaining)))
            let message = loc.s("secrets.ax.vaultUnlocked", "\(seconds)")
            scheduleUnlockAnnouncement(message)
        case .locked:
            cancelExpiryTimer()
            cancelPendingUnlockAnnouncement()
            if case .unlocked = previous {
                postImmediate(
                    loc.s("secrets.ax.vaultLocked"),
                    priority: .medium,
                    deduplicate: false
                )
            }
        case .disabled, .unavailable:
            cancelExpiryTimer()
            cancelPendingUnlockAnnouncement()
        }
    }

    // MARK: - Vault Announcements

    /// Announces coalesced search result counts or an empty-state explanation for the Secrets list.
    func announceSearchResults(
        count: Int,
        emptyTitleKey: String? = nil,
        emptySubtitleKey: String? = nil
    ) {
        if let emptyTitleKey {
            let title = loc.s(emptyTitleKey)
            let subtitle = emptySubtitleKey.map { loc.s($0) }
            let message = Self.composeMessage(title, detail: subtitle)
            announcementCoordinator.announceCoalesced(message, priority: .medium)
        } else {
            announcementCoordinator.announceCoalesced(
                VoiceOverAnnouncementCoordinator.resultsCountMessage(count, localization: loc),
                priority: .medium
            )
        }
    }

    /// Announces a localized error immediately, deduplicating against recent `ToastPanel.show`
    /// announcements carrying the same text.
    func announceError(
        key: String,
        detail: String? = nil,
        priority: NSAccessibilityPriorityLevel = .high,
        deduplicate: Bool = true
    ) {
        let message = Self.composeMessage(loc.s(key), detail: detail)
        announceErrorMessage(message, priority: priority, deduplicate: deduplicate)
    }

    /// Announces an already-localized error message immediately with toast deduplication.
    func announceErrorMessage(
        _ message: String,
        priority: NSAccessibilityPriorityLevel = .high,
        deduplicate: Bool = true
    ) {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        guard !isDuplicateOfRecentToast(trimmed) else { return }
        postImmediate(trimmed, priority: priority, deduplicate: deduplicate)
    }

    /// Announces a biometric authentication failure once at high priority, deduplicated against
    /// `ToastPanel.show`.
    func announceBiometricFailure(reason: String? = nil) {
        announceError(
            key: "secret.auth.failed",
            detail: reason,
            priority: .high,
            deduplicate: false
        )
    }

    /// Announces that biometric authentication has started (e.g. before Touch ID appears).
    func announceAuthStarted() {
        postImmediate(
            loc.s("secrets.value.authenticating"),
            priority: .medium,
            deduplicate: false
        )
    }

    /// Announces a localized key immediately via the shared announcement coordinator.
    func announceLocalized(
        key: String,
        priority: NSAccessibilityPriorityLevel = .medium,
        deduplicate: Bool = true
    ) {
        let message = loc.s(key)
        guard !message.isEmpty else { return }
        postImmediate(message, priority: priority, deduplicate: deduplicate)
    }

    // MARK: - Toast Coordination & Deduplication

    /// Records a `ToastPanel.show` announcement so duplicate failure announcements are suppressed
    /// and any pending unlock announcement is deferred past the toast (preventing vault-unlock
    /// speech from interrupting a `"Copied"` toast).
    func noteToastAnnouncement(_ message: String) {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        lock.lock()
        lastToastAnnouncement = TimedAnnouncement(message: trimmed, timestamp: clock())
        let hasPendingUnlock = pendingUnlockMessage != nil
        lock.unlock()

        if hasPendingUnlock {
            reschedulePendingUnlock(after: postToastUnlockDelay)
        }
    }

    /// Returns `true` when the coordinator already spoke `message` within the deduplication window,
    /// so `ToastPanel.show` does not speak the same biometric event a second time.
    func shouldSuppressToastAnnouncement(_ message: String) -> Bool {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        lock.lock()
        let last = lastCoordinatorAnnouncement
        lock.unlock()
        guard let last else { return false }
        let elapsed = clock().timeIntervalSince(last.timestamp)
        guard elapsed >= 0, elapsed <= toastDeduplicationWindow else { return false }
        return last.message == trimmed
    }

    // MARK: - Focus Restoration

    /// Weakly captures a triggering control (and its host window) before an asynchronous vault or
    /// biometric operation disables or temporarily displaces focus, so completion can restore focus
    /// cleanly without retaining AppKit objects.
    final class FocusCheckpoint {
        private weak var coordinator: SecretVaultAccessibilityCoordinator?
        private weak var targetView: NSView?
        private weak var hostWindow: NSWindow?

        fileprivate init(
            coordinator: SecretVaultAccessibilityCoordinator,
            target: NSView
        ) {
            self.coordinator = coordinator
            self.targetView = target
            self.hostWindow = target.window
        }

        /// Restores keyboard/VoiceOver focus to the captured control when `shouldRestore` is `true`
        /// and the control is still attached, visible, and enabled.
        @discardableResult
        func restore(if shouldRestore: Bool = true) -> Bool {
            guard shouldRestore else { return false }
            guard let coordinator, let targetView else { return false }
            if let hostWindow, targetView.window !== hostWindow {
                return false
            }
            return coordinator.restoreFocus(to: targetView)
        }
    }

    /// Captures a weak focus checkpoint for `control` before an asynchronous biometric or vault
    /// operation begins.
    func captureFocusCheckpoint(for control: NSView) -> FocusCheckpoint {
        FocusCheckpoint(coordinator: self, target: control)
    }

    /// Restores keyboard/VoiceOver first responder to `view` when it is visible and enabled in its
    /// window.
    @discardableResult
    func restoreFocus(to view: NSView) -> Bool {
        restoreFocus(to: [view])
    }

    /// Moves first responder to the first visible, enabled view in `candidates`.
    ///
    /// When `hidingView` is provided, focus is only relocated if `hidingView` (or one of its
    /// descendants, such as a field editor) currently owns first responder in its window.
    @discardableResult
    func restoreFocus(
        to candidates: [NSView],
        whenHiding hidingView: NSView? = nil
    ) -> Bool {
        if let hidingView {
            guard let window = hidingView.window else { return false }
            guard Self.isFirstResponder(hidingView, in: window) else { return false }
            return Self.focusFirstAvailable(in: candidates, window: window)
        }
        guard let window = candidates.compactMap(\.window).first else { return false }
        return Self.focusFirstAvailable(in: candidates, window: window)
    }

    func reset(clearHistory: Bool = false) {
        cancelExpiryTimer()
        cancelPendingUnlockAnnouncement()
        lock.lock()
        if clearHistory {
            lastToastAnnouncement = nil
            lastCoordinatorAnnouncement = nil
        }
        lock.unlock()
        announcementCoordinator.reset(clearHistory: clearHistory)
    }

    // MARK: - Private Helpers

    private func postImmediate(
        _ message: String,
        priority: NSAccessibilityPriorityLevel,
        deduplicate: Bool
    ) {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        lock.lock()
        lastCoordinatorAnnouncement = TimedAnnouncement(message: trimmed, timestamp: clock())
        lock.unlock()
        announcementCoordinator.announceImmediate(
            trimmed,
            priority: priority,
            deduplicate: deduplicate
        )
    }

    private func isDuplicateOfRecentToast(_ message: String) -> Bool {
        lock.lock()
        let last = lastToastAnnouncement
        lock.unlock()
        guard let last else { return false }
        let elapsed = clock().timeIntervalSince(last.timestamp)
        guard elapsed >= 0, elapsed <= toastDeduplicationWindow else { return false }
        return last.message == message
    }

    private func scheduleUnlockAnnouncement(_ message: String) {
        cancelPendingUnlockAnnouncement()
        lock.lock()
        pendingUnlockMessage = message
        let recentToast = lastToastAnnouncement
        lock.unlock()

        let delay: TimeInterval
        if let recentToast {
            let elapsed = clock().timeIntervalSince(recentToast.timestamp)
            delay = (elapsed >= 0 && elapsed < postToastUnlockDelay)
                ? postToastUnlockDelay
                : unlockCoalesceInterval
        } else {
            delay = unlockCoalesceInterval
        }
        reschedulePendingUnlock(after: delay)
    }

    private func reschedulePendingUnlock(after delay: TimeInterval) {
        lock.lock()
        let previousCancel = cancelPendingUnlock
        cancelPendingUnlock = nil
        lock.unlock()
        previousCancel?()

        let cancel = scheduleDeferred(max(0, delay)) { [weak self] in
            self?.deliverPendingUnlockAnnouncement()
        }
        lock.lock()
        if pendingUnlockMessage != nil {
            cancelPendingUnlock = cancel
        } else {
            lock.unlock()
            cancel()
            return
        }
        lock.unlock()
    }

    private func deliverPendingUnlockAnnouncement() {
        lock.lock()
        let message = pendingUnlockMessage
        pendingUnlockMessage = nil
        cancelPendingUnlock = nil
        let state = lastKnownLockState
        lock.unlock()

        guard let message, case .unlocked = state else { return }
        postImmediate(message, priority: .medium, deduplicate: false)
    }

    private func cancelPendingUnlockAnnouncement() {
        lock.lock()
        let cancel = cancelPendingUnlock
        cancelPendingUnlock = nil
        pendingUnlockMessage = nil
        lock.unlock()
        cancel?()
    }

    private func scheduleReuseWindowExpiry(expiresAt: Date) {
        cancelExpiryTimer()
        let delay = max(0, expiresAt.timeIntervalSince(clock()))
        let cancel = scheduleExpiry(delay) { [weak self] in
            self?.handleReuseWindowExpired()
        }
        lock.lock()
        cancelPendingExpiry = cancel
        lock.unlock()
    }

    private func handleReuseWindowExpired() {
        lock.lock()
        cancelPendingExpiry = nil
        lock.unlock()

        switch gate.lockState() {
        case .unlocked(let expiresAt):
            scheduleReuseWindowExpiry(expiresAt: expiresAt)
        case .locked:
            handleLockState(.locked)
        case .disabled:
            handleLockState(.disabled)
        case .unavailable:
            handleLockState(.unavailable)
        }
    }

    private func cancelExpiryTimer() {
        lock.lock()
        let cancel = cancelPendingExpiry
        cancelPendingExpiry = nil
        lock.unlock()
        cancel?()
    }

    private static func isFirstResponder(_ view: NSView, in window: NSWindow) -> Bool {
        guard let responder = window.firstResponder else { return false }
        if responder === view { return true }
        if let responderView = responder as? NSView, responderView.isDescendant(of: view) {
            return true
        }
        return false
    }

    private static func focusFirstAvailable(in candidates: [NSView], window: NSWindow) -> Bool {
        for candidate in candidates {
            guard candidate.window === window else { continue }
            guard !candidate.isHidden, !candidate.isHiddenOrHasHiddenAncestor else { continue }
            if let control = candidate as? NSControl, !control.isEnabled { continue }
            if window.makeFirstResponder(candidate) {
                return true
            }
        }
        return false
    }

    private static func defaultSchedule(
        _ delay: TimeInterval,
        block: @escaping () -> Void
    ) -> () -> Void {
        let item = DispatchWorkItem(block: block)
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
        return { item.cancel() }
    }
}
