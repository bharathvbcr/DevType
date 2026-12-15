import AppKit
import ExpanderEngine

// MARK: - Unified Accessible Panel Controller

/// Shared `NSViewController` base class for DevType panels and utility windows.
///
/// Owns a `KeyViewLoopCoordinator` and `VoiceOverAnnouncementCoordinator`, establishes
/// initial focus on appearance (or explicit presentation), rescues keyboard focus whenever
/// a focused descendant becomes hidden or disabled, and routes all VoiceOver announcements
/// through a single coalescing/deduplicating queue.
///
/// Not annotated `@MainActor` explicitly (it inherits `NSViewController`'s isolation like every
/// other controller here): the explicit attribute made every nonisolated `present` entry point
/// that constructs a subclass a compile error under main's settings.
class AccessiblePanelController: NSViewController {
    let keyViewLoopCoordinator = KeyViewLoopCoordinator()
    let announcementCoordinator: VoiceOverAnnouncementCoordinator

    /// Ordered sections of focusable controls in reading order. Subclasses override this
    /// to declare their panel's Tab / Shift-Tab key-view loop.
    var keyViewLoopSections: [[NSView]] { [] }

    /// Preferred control to focus when the panel opens or when focus is rescued.
    /// Falls back to the first eligible view in `keyViewLoopCoordinator.activeViews`.
    var preferredInitialFocusView: NSView? { nil }

    /// Whether `viewDidAppear()` should automatically assign initial focus.
    var automaticallyFocusesOnAppear: Bool { true }

    init(
        announcementCoordinator: VoiceOverAnnouncementCoordinator = VoiceOverAnnouncementCoordinator()
    ) {
        self.announcementCoordinator = announcementCoordinator
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidAppear() {
        super.viewDidAppear()
        rebuildKeyViewLoop()
        if automaticallyFocusesOnAppear {
            focusInitialControl()
        }
    }

    override func viewWillDisappear() {
        super.viewWillDisappear()
        announcementCoordinator.reset(clearHistory: false)
    }

    /// Rebuilds the closed key-view loop from `keyViewLoopSections` and automatically
    /// rescues keyboard focus if the current first responder became hidden or disabled.
    @discardableResult
    func rebuildKeyViewLoop(in window: NSWindow? = nil) -> [NSView] {
        let targetWindow = window ?? (isViewLoaded ? view.window : nil)
        let active = keyViewLoopCoordinator.update(
            sections: keyViewLoopSections,
            in: targetWindow,
            preferredInitialFirstResponder: preferredInitialFocusView
        )
        rescueFocusIfNeeded(in: targetWindow, activeViews: active)
        return active
    }

    /// Assigns keyboard focus to `preferredInitialFocusView` if eligible, otherwise to
    /// the first eligible view in the active key-view loop.
    @discardableResult
    func focusInitialControl(in window: NSWindow? = nil) -> Bool {
        let targetWindow = window ?? (isViewLoaded ? view.window : nil)
        guard let targetWindow else { return false }
        let active = keyViewLoopCoordinator.activeViews.isEmpty
            ? keyViewLoopCoordinator.update(
                sections: keyViewLoopSections,
                in: targetWindow,
                preferredInitialFirstResponder: preferredInitialFocusView
            )
            : keyViewLoopCoordinator.activeViews
        let candidate: NSView?
        if let preferred = preferredInitialFocusView, KeyViewLoopCoordinator.isEligible(preferred) {
            candidate = preferred
        } else {
            candidate = active.first
        }
        guard let target = candidate else { return false }
        return targetWindow.makeFirstResponder(target)
    }

    /// Detects when the window's current first responder (unwrapping any active field editor)
    /// is a descendant of `view` that is no longer eligible (hidden or disabled), and moves
    /// focus to a visible, enabled control in the key-view loop.
    @discardableResult
    func rescueFocusIfNeeded(
        in window: NSWindow? = nil,
        activeViews: [NSView]? = nil
    ) -> Bool {
        guard isViewLoaded else { return false }
        let targetWindow = window ?? view.window
        guard let targetWindow else { return false }
        guard let focusedView = Self.resolvedFocusedView(in: targetWindow) else { return false }
        guard focusedView.isDescendant(of: view) else { return false }
        guard !KeyViewLoopCoordinator.isEligible(focusedView) else { return false }

        let candidates = activeViews ?? keyViewLoopCoordinator.activeViews
        let fallback: NSView?
        if let preferred = preferredInitialFocusView,
           preferred !== focusedView,
           KeyViewLoopCoordinator.isEligible(preferred) {
            fallback = preferred
        } else {
            fallback = candidates.first { $0 !== focusedView && KeyViewLoopCoordinator.isEligible($0) }
        }
        guard let target = fallback else { return false }
        let moved = targetWindow.makeFirstResponder(target)
        if moved {
            didRescueFocus(to: target)
        }
        return moved
    }

    /// Hook invoked after `rescueFocusIfNeeded` successfully moves focus to `view`.
    func didRescueFocus(to view: NSView) {}

    /// Updates `target.isHidden` and immediately rebuilds the key-view loop (rescuing focus
    /// if the currently focused control is inside `target`).
    func setViewVisibility(_ target: NSView, isHidden: Bool) {
        guard target.isHidden != isHidden else { return }
        target.isHidden = isHidden
        rebuildKeyViewLoop()
    }

    /// Updates `control.isEnabled` and immediately rebuilds the key-view loop (rescuing focus
    /// if `control` currently holds focus).
    func setControlEnabled(_ control: NSControl, isEnabled: Bool) {
        guard control.isEnabled != isEnabled else { return }
        control.isEnabled = isEnabled
        rebuildKeyViewLoop()
    }

    // MARK: - VoiceOver Announcements

    func announceCoalesced(
        _ message: String,
        priority: NSAccessibilityPriorityLevel = .medium,
        allowDuringVoiceCapture: Bool = false,
        deduplicate: Bool = true
    ) {
        announcementCoordinator.announceCoalesced(
            message,
            priority: priority,
            allowDuringVoiceCapture: allowDuringVoiceCapture,
            deduplicate: deduplicate
        )
    }

    func announceImmediate(
        _ message: String,
        priority: NSAccessibilityPriorityLevel = .medium,
        allowDuringVoiceCapture: Bool = false,
        deduplicate: Bool = true
    ) {
        announcementCoordinator.announceImmediate(
            message,
            priority: priority,
            allowDuringVoiceCapture: allowDuringVoiceCapture,
            deduplicate: deduplicate
        )
    }

    // MARK: - Modifier-safe Keyboard Dispatch

    func isUnmodifiedKeyCommand(_ event: NSEvent) -> Bool {
        KeyboardNavigation.hasNoChordModifiers(event)
    }

    /// Unwraps a window's shared field editor to its owning control so responder checks
    /// operate on stable views.
    static func resolvedFocusedView(in window: NSWindow) -> NSView? {
        if let textView = window.firstResponder as? NSTextView,
           textView.isFieldEditor,
           let delegateView = textView.delegate as? NSView {
            return delegateView
        }
        return window.firstResponder as? NSView
    }
}

// MARK: - Focus-Observable Form Primitives

/// Multiline `FormMultilineTextView` that notifies `onFocus` when it becomes first responder.
final class FocusObservableTextView: FormMultilineTextView {
    var onFocus: (() -> Void)?

    override func becomeFirstResponder() -> Bool {
        let result = super.becomeFirstResponder()
        if result {
            onFocus?()
        }
        return result
    }
}

/// `NSPopUpButton` that notifies `onFocus` when it becomes first responder.
final class FocusObservablePopUpButton: NSPopUpButton {
    var onFocus: (() -> Void)?

    override func becomeFirstResponder() -> Bool {
        let result = super.becomeFirstResponder()
        if result {
            onFocus?()
        }
        return result
    }
}

/// `NSSwitch` that notifies `onFocus` when it becomes first responder.
final class FocusObservableSwitch: NSSwitch {
    var onFocus: (() -> Void)?

    override func becomeFirstResponder() -> Bool {
        let result = super.becomeFirstResponder()
        if result {
            onFocus?()
        }
        return result
    }
}
