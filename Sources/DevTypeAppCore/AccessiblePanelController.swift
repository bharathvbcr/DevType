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
    /// The one window-level focus owner (KVO-reactive rebuilds, focus repair, detach on close),
    /// shared with every other window that uses `WindowFocusManager`.
    let focusManager = WindowFocusManager()
    let announcementCoordinator: VoiceOverAnnouncementCoordinator

    /// The underlying key-view loop coordinator owned by `focusManager`.
    var keyViewLoopCoordinator: KeyViewLoopCoordinator { focusManager.coordinator }

    /// Ordered sections of focusable controls in reading order. Subclasses override this
    /// to declare their panel's Tab / Shift-Tab key-view loop. Empty means every focusable
    /// control under `view`, in reading order.
    var keyViewLoopSections: [[NSView]] { [] }

    /// Preferred control to focus when the panel opens or when focus is rescued.
    /// Falls back to the first eligible view in the active loop.
    var preferredInitialFocusView: NSView? { nil }

    /// Whether `viewDidAppear()` should automatically assign initial focus.
    var automaticallyFocusesOnAppear: Bool { true }

    /// Set when `focusManager` repaired focus during the current rebuild.
    private var rescuedDuringRebuild = false

    /// Views currently in the closed key-view loop.
    var activeKeyViews: [NSView] { focusManager.activeViews }

    init(
        announcementCoordinator: VoiceOverAnnouncementCoordinator = VoiceOverAnnouncementCoordinator()
    ) {
        self.announcementCoordinator = announcementCoordinator
        super.init(nibName: nil, bundle: nil)
        focusManager.onFocusRepaired = { [weak self] target in
            self?.rescuedDuringRebuild = true
            self?.didRescueFocus(to: target)
        }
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

    /// Rebuilds the closed key-view loop from `keyViewLoopSections` through `focusManager`
    /// (attaching it to the window when there is one). If the focused control became hidden or
    /// disabled, focus moves to `preferredInitialFocusView` or the first eligible control and
    /// `didRescueFocus(to:)` is called.
    @discardableResult
    func rebuildKeyViewLoop(in window: NSWindow? = nil) -> [NSView] {
        let targetWindow = window ?? (isViewLoaded ? view.window : nil)
        return focusManager.configure(
            window: targetWindow,
            rootView: isViewLoaded ? view : nil,
            preferredInitialFirstResponder: { [weak self] in self?.preferredInitialFocusView },
            sectionsProvider: { [weak self] in self?.resolvedKeyViewLoopSections() ?? [] }
        )
    }

    private func resolvedKeyViewLoopSections() -> [[NSView]] {
        let declared = keyViewLoopSections
        if !declared.isEmpty || !isViewLoaded {
            return declared
        }
        return [PreferencesPaneViewController.collectFocusableViews(in: view)]
    }

    /// Assigns keyboard focus to `preferredInitialFocusView` if eligible, otherwise to
    /// the first eligible view in the active key-view loop.
    @discardableResult
    func focusInitialControl(in window: NSWindow? = nil) -> Bool {
        let targetWindow = window ?? (isViewLoaded ? view.window : nil)
        guard let targetWindow else { return false }
        let active = focusManager.activeViews.isEmpty
            ? rebuildKeyViewLoop(in: targetWindow)
            : focusManager.activeViews
        let candidate: NSView?
        if let preferred = preferredInitialFocusView, KeyViewLoopCoordinator.isEligible(preferred) {
            candidate = preferred
        } else {
            candidate = active.first
        }
        guard let target = candidate else { return false }
        return targetWindow.makeFirstResponder(target)
    }

    /// Hook invoked after a rebuild moved focus off a hidden or disabled control to `view`.
    func didRescueFocus(to view: NSView) {}

    /// Updates `target.isHidden` and immediately rebuilds the key-view loop (rescuing focus
    /// if the currently focused control is inside `target`).
    func setViewVisibility(_ target: NSView, isHidden: Bool) {
        guard target.isHidden != isHidden else { return }
        let heldFocus = holdsFocus(target)
        target.isHidden = isHidden
        rebuildRescuingFocus(departedFrom: heldFocus ? target : nil)
    }

    /// Updates `control.isEnabled` and immediately rebuilds the key-view loop (rescuing focus
    /// if `control` currently holds focus).
    func setControlEnabled(_ control: NSControl, isEnabled: Bool) {
        guard control.isEnabled != isEnabled else { return }
        let heldFocus = holdsFocus(control)
        control.isEnabled = isEnabled
        rebuildRescuingFocus(departedFrom: heldFocus ? control : nil)
    }

    /// Whether `target` (or a view inside it, such as a field editor) holds keyboard focus.
    private func holdsFocus(_ target: NSView) -> Bool {
        guard isViewLoaded, let window = view.window,
              let focused = Self.resolvedFocusedView(in: window) else { return false }
        return focused === target || focused.isDescendant(of: target)
    }

    /// Rebuilds the loop and, when `departed` held focus before it was hidden or disabled, makes
    /// sure focus lands on the preferred (or first) eligible control and `didRescueFocus(to:)`
    /// runs once. AppKit itself moves focus off a control that is disabled or hidden while focused
    /// (to its next valid key view, or to the window), so by the time `WindowFocusManager` looks
    /// the responder is often no longer the departed control and its own repair does not fire.
    private func rebuildRescuingFocus(departedFrom departed: NSView?) {
        rescuedDuringRebuild = false
        let active = rebuildKeyViewLoop()
        guard let departed, !rescuedDuringRebuild, isViewLoaded, let window = view.window else { return }
        let fallback: NSView?
        if let preferred = preferredInitialFocusView,
           preferred !== departed,
           active.contains(where: { $0 === preferred }) {
            fallback = preferred
        } else {
            fallback = active.first { $0 !== departed }
        }
        if let fallback, window.makeFirstResponder(fallback) {
            didRescueFocus(to: fallback)
        }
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

/// `NSDatePicker` that notifies `onFocus` when it becomes first responder.
final class FocusObservableDatePicker: NSDatePicker {
    var onFocus: (() -> Void)?

    override func becomeFirstResponder() -> Bool {
        let result = super.becomeFirstResponder()
        if result {
            onFocus?()
        }
        return result
    }
}
