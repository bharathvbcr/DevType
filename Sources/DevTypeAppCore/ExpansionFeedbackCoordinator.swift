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
    private let messageSpeech: () -> MessageSpeechPreference
    private let speaksShortcutHints: () -> Bool
    private let clock: () -> Date
    private let hudToastCollisionWindow: TimeInterval

    private var lastToastAnnouncement: TimedAnnouncement?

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
        messageSpeech: @escaping () -> MessageSpeechPreference = {
            AccessibilityDisplayPreferences.messageSpeech
        },
        speaksShortcutHints: @escaping () -> Bool = {
            AccessibilityDisplayPreferences.speaksShortcutHints
        },
        clock: @escaping () -> Date = Date.init,
        hudToastCollisionWindow: TimeInterval = 0.35
    ) {
        self.announcer = announcer
        self.toastPresenter = toastPresenter
        self.speechPoster = speechPoster
        self.messageSpeech = messageSpeech
        self.speaksShortcutHints = speaksShortcutHints
        self.clock = clock
        self.hudToastCollisionWindow = hudToastCollisionWindow
    }

    // MARK: - Toast Presentation & Error Toasts

    /// Speaks a toast at visual presentation time while honoring `ToastAnnouncementObserver`
    /// suppression and notification contracts and `DevTypeAccessibility` suppression rules.
    ///
    /// Warnings, errors and preempting toasts are always spoken: for a VoiceOver user they are the
    /// only notice there is. Routine toasts follow `messageSpeech`.
    func announceToast(
        message: String,
        detail: String?,
        tone: ToastPanel.Tone,
        preempt: Bool,
        observers: [ToastAnnouncementObserver]
    ) {
        let spoken = ToastPanel.spokenText(message, detail: detail)
        guard !spoken.isEmpty else { return }
        // Neither recorded nor noted to observers: they would hold back their own speech in favour
        // of speech that never happened.
        guard tone.isImportant || preempt || messageSpeech() == .all else { return }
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

    // MARK: - HUD Announcements

    /// Formats the localized VoiceOver guidance appended to cancellable HUD task-start
    /// announcements based on the live Focus Activity HUD and Cancel Active Task shortcuts.
    static func hudTaskStartGuidance(
        focusShortcut: DevTypeShortcut? = HotkeyPreferences.focusActivityHUDShortcut,
        cancelShortcut: DevTypeShortcut? = HotkeyPreferences.cancelActiveTaskShortcut,
        shortcutsDisabled: Bool = HotkeyPreferences.shortcutsDisabled,
        loc: LocalizationManager = .shared
    ) -> String {
        let activeFocus = shortcutsDisabled ? nil : focusShortcut
        let activeCancel = shortcutsDisabled ? nil : cancelShortcut
        switch (activeFocus, activeCancel) {
        case (let focus?, let cancel?):
            return loc.s(
                "ax.activity.hud.startHint.focusAndCancel",
                focus.displayString,
                cancel.displayString
            )
        case (let focus?, nil):
            return loc.s("ax.activity.hud.startHint.focus", focus.displayString)
        case (nil, let cancel?):
            return loc.s("ax.activity.hud.startHint.cancel", cancel.displayString)
        case (nil, nil):
            return loc.s("ax.activity.hud.startHint.menu")
        }
    }

    /// Announces that a foreground HUD operation has started, appending localized focus or
    /// cancel guidance for cancellable tasks while `speaksShortcutHints` is on.
    func announceHUDTaskStarted(
        _ message: String,
        isCancellable: Bool = true,
        focusShortcut: DevTypeShortcut? = HotkeyPreferences.focusActivityHUDShortcut,
        cancelShortcut: DevTypeShortcut? = HotkeyPreferences.cancelActiveTaskShortcut,
        shortcutsDisabled: Bool = HotkeyPreferences.shortcutsDisabled,
        loc: LocalizationManager = .shared
    ) {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, messageSpeech() == .all else { return }
        guard isCancellable, speaksShortcutHints() else {
            speechPoster(trimmed, .medium)
            return
        }
        let hint = Self.hudTaskStartGuidance(
            focusShortcut: focusShortcut,
            cancelShortcut: cancelShortcut,
            shortcutsDisabled: shortcutsDisabled,
            loc: loc
        ).trimmingCharacters(in: .whitespacesAndNewlines)
        let spoken: String
        if hint.isEmpty {
            spoken = trimmed
        } else if trimmed.hasSuffix(".") {
            spoken = "\(trimmed) \(hint)"
        } else {
            spoken = "\(trimmed). \(hint)"
        }
        speechPoster(spoken, .medium)
    }

    /// Announces that a foreground HUD operation completed unless a toast already spoke
    /// within the collision window, avoiding cross-surface VoiceOver collisions.
    func announceHUDTaskCompleted(_ message: String) {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, messageSpeech() == .all else { return }
        guard !hasRecentToastAnnouncement() else { return }
        speechPoster(trimmed, .medium)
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
    /// The event tap sees Escape aimed at every app, and returning `true` swallows it
    /// system-wide. Only what DevType has put in front of the user may take it: active voice
    /// dictation first, then active speech playback, then an open `InlineRewriteBarPanel`, which
    /// never becomes key and so cannot see the key itself. A cancellable HUD task never claims
    /// Escape here, or a background AI transform would steal Escape from whatever app the
    /// user is typing in; HUD tasks are cancelled by the HUD's local Escape monitor (while
    /// DevType is active), the `cancelActiveTask` hotkey, and the opt-in HUD keyboard focus.
    func handleEscapeKey(
        dictationCanceller: () -> Bool = { VoiceDictationController.shared.cancelActiveDictationIfNeeded() },
        speechCanceller: () -> Bool = { VoiceSpeechController.shared.cancelActiveSpeechIfNeeded() },
        barCanceller: () -> Bool = { InlineRewriteBarPanel.cancelForEscapeIfOpen() }
    ) -> Bool {
        if dictationCanceller() {
            return true
        }
        if speechCanceller() {
            return true
        }
        return barCanceller()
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
