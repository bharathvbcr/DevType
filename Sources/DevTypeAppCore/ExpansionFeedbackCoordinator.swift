import AppKit
import ExpanderEngine

/// Central coordinator for transient expansion feedback, toast presentation speech,
/// HUD task cancellation triggers, and delivery outcome announcements.
///
/// Owns cross-surface VoiceOver serialization across `ToastPanel`, `ActivityStatusHUDPanel`,
/// and `AppDelegate+Delivery` without replacing `VoiceHUDPanel`'s independent coordinator.
final class ExpansionFeedbackCoordinator: @unchecked Sendable {
    static let shared = ExpansionFeedbackCoordinator()

    typealias ToastPresenter = (
        _ message: String,
        _ detail: String?,
        _ symbol: String,
        _ tone: ToastPanel.Tone,
        _ duration: TimeInterval?,
        _ preempt: Bool,
        _ announce: Bool
    ) -> Void

    typealias SpeechPoster = (_ message: String, _ priority: NSAccessibilityPriorityLevel) -> Void

    private struct TimedAnnouncement {
        let message: String
        let timestamp: Date
    }

    private let lock = NSLock()
    private let announcer: ExpansionAccessibilityAnnouncer
    private let toastPresenter: ToastPresenter
    private let speechPoster: SpeechPoster
    private let clock: () -> Date
    private let hudToastCollisionWindow: TimeInterval

    private var lastToastAnnouncement: TimedAnnouncement?
    private var cachedTopmostCancellableHUDTaskID: UUID?
    private var isAppActive = false
    private var appActivationObservers: [NSObjectProtocol] = []

    init(
        announcer: ExpansionAccessibilityAnnouncer = ExpansionAccessibilityAnnouncer(),
        toastPresenter: @escaping ToastPresenter = { message, detail, symbol, tone, duration, preempt, announce in
            ToastPanel.show(
                message,
                detail: detail,
                symbol: symbol,
                tone: tone,
                duration: duration,
                preempt: preempt,
                announce: announce
            )
        },
        speechPoster: @escaping SpeechPoster = { message, priority in
            DevTypeAccessibility.announce(message, priority: priority)
        },
        clock: @escaping () -> Date = Date.init,
        hudToastCollisionWindow: TimeInterval = 0.35,
        observeAppActivation: Bool = true
    ) {
        self.announcer = announcer
        self.toastPresenter = toastPresenter
        self.speechPoster = speechPoster
        self.clock = clock
        self.hudToastCollisionWindow = hudToastCollisionWindow

        if observeAppActivation {
            let center = NotificationCenter.default
            let becomeActive = center.addObserver(
                forName: NSApplication.didBecomeActiveNotification,
                object: nil,
                queue: nil
            ) { [weak self] _ in
                self?.setAppActive(true)
            }
            let resignActive = center.addObserver(
                forName: NSApplication.didResignActiveNotification,
                object: nil,
                queue: nil
            ) { [weak self] _ in
                self?.setAppActive(false)
            }
            appActivationObservers = [becomeActive, resignActive]
        }
    }

    deinit {
        let center = NotificationCenter.default
        for observer in appActivationObservers {
            center.removeObserver(observer)
        }
    }

    // MARK: - Toast Presentation & Error Toasts

    /// Speaks a toast at visual presentation time while honoring `ToastAnnouncementObserver`
    /// suppression and notification contracts and `DevTypeAccessibility` suppression rules.
    func announceToast(
        message: String,
        detail: String?,
        tone: ToastPanel.Tone,
        preempt: Bool,
        observers: [ToastAnnouncementObserver]
    ) {
        let spoken = ToastPanel.spokenText(message, detail: detail)
        guard !spoken.isEmpty else { return }
        if !observers.contains(where: { $0.shouldSuppressToastAnnouncement(spoken) }) {
            let priority = ToastPanel.announcementPriority(tone: tone, preempt: preempt)
            recordToastAnnouncement(spoken)
            speechPoster(spoken, priority)
        }
        for observer in observers {
            observer.noteToastAnnouncement(spoken)
        }
    }

    /// Presents a high-priority error toast that immediately preempts any lower-priority
    /// queued toast and announces at `.high` VoiceOver priority.
    func presentErrorToast(
        _ message: String,
        detail: String? = nil,
        symbol: String = "exclamationmark.triangle.fill",
        duration: TimeInterval? = nil,
        announce: Bool = true
    ) {
        toastPresenter(message, detail, symbol, .error, duration, true, announce)
    }

    // MARK: - HUD Announcements & Task Cache

    /// Announces that a foreground HUD operation has started.
    func announceHUDTaskStarted(_ message: String) {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        speechPoster(trimmed, .medium)
    }

    /// Announces that a foreground HUD operation completed unless a toast already spoke
    /// within the collision window, avoiding cross-surface VoiceOver collisions.
    func announceHUDTaskCompleted(_ message: String) {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        guard !hasRecentToastAnnouncement() else { return }
        speechPoster(trimmed, .medium)
    }

    /// Mirrors the topmost cancellable foreground operation ID for lock-protected access
    /// from the `EventTapEngine` Escape callback thread.
    func syncForegroundHUDTasks(_ operations: [AsyncOperation]) {
        let topmostID = operations.first(where: \.isCancellable)?.id
        lock.lock()
        cachedTopmostCancellableHUDTaskID = topmostID
        lock.unlock()
    }

    // MARK: - HUD Cancellation & Keyboard Focus

    /// Cancels the topmost cancellable foreground operation in `operationCenter`.
    /// Works independently of `EventTapEngine` so the global Carbon shortcut can cancel
    /// tasks even when Input Monitoring or the event tap is stopped.
    @MainActor
    @discardableResult
    func cancelTopmostActiveTask(in operationCenter: AsyncOperationCenter = .shared) -> Bool {
        guard let cancellable = operationCenter.foregroundOperations.first(where: \.isCancellable) else {
            return false
        }
        return operationCenter.cancel(id: cancellable.id)
    }

    /// Gives `ActivityStatusHUDPanel` explicit keyboard focus without activating DevType
    /// so keyboard users can Tab across all rendered `Cancel` buttons.
    @MainActor
    @discardableResult
    func focusActivityHUDForKeyboardInteraction(
        _ hud: ActivityStatusHUDPanel = .shared
    ) -> Bool {
        hud.focusForKeyboardInteraction()
    }

    /// Handles the global Carbon `cancelActiveTask` hotkey: cancels the topmost cancellable
    /// foreground HUD operation.
    @MainActor
    @discardableResult
    func handleCancelActiveTaskHotkey(
        operationCenter: AsyncOperationCenter = .shared
    ) -> Bool {
        cancelTopmostActiveTask(in: operationCenter)
    }

    /// Handles an Escape key press from `EventTapEngine.shared.onEscapeKey`.
    ///
    /// Order of precedence:
    /// 1. Active voice dictation
    /// 2. Active speech playback
    /// 3. Topmost cancellable foreground HUD operation (when no other DevType window is key)
    func handleEscapeKey(
        dictationCanceller: () -> Bool = { VoiceDictationController.shared.cancelActiveDictationIfNeeded() },
        speechCanceller: () -> Bool = { VoiceSpeechController.shared.cancelActiveSpeechIfNeeded() },
        operationCenter: AsyncOperationCenter? = nil,
        keyWindowProvider: (@MainActor () -> NSWindow?)? = nil
    ) -> Bool {
        if dictationCanceller() {
            return true
        }
        if speechCanceller() {
            return true
        }
        if Thread.isMainThread {
            return MainActor.assumeIsolated {
                let keyWindow = keyWindowProvider?() ?? NSApp?.keyWindow
                guard ActivityStatusHUDPanel.mayConsumeEscape(keyWindow: keyWindow) else {
                    return false
                }
                return cancelTopmostActiveTask(in: operationCenter ?? .shared)
            }
        }

        lock.lock()
        let appActive = isAppActive
        let taskID = cachedTopmostCancellableHUDTaskID
        lock.unlock()

        guard !appActive, let taskID else {
            return false
        }
        Task { @MainActor in
            let targetCenter = operationCenter ?? .shared
            guard ActivityStatusHUDPanel.mayConsumeEscape(keyWindow: NSApp?.keyWindow) else {
                return
            }
            _ = targetCenter.cancel(id: taskID)
        }
        return true
    }

    // MARK: - Delivery Outcome Dispatch

    /// Shared delivery outcome dispatcher for inline search and AI replacement paths.
    ///
    /// Preserves `PermissionCoordinator.InjectOutcome.isConfirmedSuccess` semantics:
    /// - Confirmed successes (`.succeeded`, `.degradedAXOnly`) invoke `recordUsage` and speak confirmation.
    /// - `.postedUnverified` never invokes `recordUsage` and speaks secret-safe unverified paste copy.
    /// - Terminal refusals/failures announce their corresponding `ExpansionRefusalReason`.
    func handleDeliveryOutcome(
        _ outcome: PermissionCoordinator.InjectOutcome,
        snippet: SnippetModel,
        recordUsage: (() -> Void)? = nil,
        announcer customAnnouncer: ExpansionAccessibilityAnnouncer? = nil
    ) {
        let targetAnnouncer = customAnnouncer ?? announcer
        if outcome.isConfirmedSuccess {
            recordUsage?()
            targetAnnouncer.announceExpansionSucceeded(snippet)
        } else if outcome == .postedUnverified {
            targetAnnouncer.announceExpansionPostedUnverified(snippet)
        } else if let refusalReason = outcome.expansionRefusalReason {
            targetAnnouncer.announceExpansionRefused(refusalReason)
        }
    }

    // MARK: - Test Support & Private Helpers

    func resetStateForTesting() {
        lock.lock()
        lastToastAnnouncement = nil
        cachedTopmostCancellableHUDTaskID = nil
        isAppActive = false
        lock.unlock()
    }

    private func setAppActive(_ active: Bool) {
        lock.lock()
        isAppActive = active
        lock.unlock()
    }

    private func recordToastAnnouncement(_ message: String) {
        lock.lock()
        lastToastAnnouncement = TimedAnnouncement(message: message, timestamp: clock())
        lock.unlock()
    }

    private func hasRecentToastAnnouncement() -> Bool {
        lock.lock()
        let last = lastToastAnnouncement
        lock.unlock()
        guard let last else { return false }
        let elapsed = clock().timeIntervalSince(last.timestamp)
        return elapsed >= 0 && elapsed <= hudToastCollisionWindow
    }
}
