import AppKit

// MARK: - Unified Accessible Window Controller

/// Shared `NSWindowController` base class for programmatic DevType windows.
///
/// Mirrors `AccessiblePanelController` by owning a `WindowFocusManager`, building a closed
/// Tab / Shift-Tab key-view loop from `keyViewLoopSections`, assigning `preferredInitialFocusView`
/// on window appearance, rescuing keyboard focus whenever a focused control becomes hidden or
/// disabled, and detaching all KVO/window observers automatically on `NSWindow.willCloseNotification`
/// and `deinit`.
///
/// Not annotated `@MainActor` explicitly (it inherits `NSWindowController`'s isolation just like
/// `AccessiblePanelController` inherits `NSViewController`'s): both `@MainActor` subclasses
/// (such as `DictationHistoryWindowController`) and non-annotated subclasses with `nonisolated`
/// helpers (such as `CrashReporterWindowController`) compile cleanly under the target's settings.
class AccessibleWindowController: NSWindowController {
    /// The window-level focus owner (KVO-reactive rebuilds, focus repair, detach on close),
    /// shared with every other window that uses `WindowFocusManager`.
    let focusManager = WindowFocusManager()

    /// Deterministic test seam exposing the underlying `WindowFocusManager` for loop,
    /// focus-rescue, and observer-teardown assertions.
    var focusManagerForTesting: WindowFocusManager { focusManager }

    /// Ordered sections of focusable controls in reading order. Subclasses override this to
    /// declare their window's Tab / Shift-Tab key-view loop. Empty falls back to every focusable
    /// control under `window?.contentView` in reading order.
    var keyViewLoopSections: [[NSView]] { [] }

    /// Preferred control to focus when the window opens or when focus is rescued.
    /// Falls back to the first eligible view in the active loop.
    var preferredInitialFocusView: NSView? { nil }

    /// Whether `orderFrontAndFocus(context:)` should automatically assign initial focus.
    var automaticallyFocusesOnShow: Bool { true }

    /// Set when `focusManager` repaired focus during the current rebuild.
    private var rescuedDuringRebuild = false

    /// Views currently in the closed key-view loop.
    var activeKeyViews: [NSView] { focusManager.activeViews }

    override init(window: NSWindow?) {
        super.init(window: window)
        focusManager.onFocusRepaired = { [weak self] target in
            self?.rescuedDuringRebuild = true
            self?.didRescueFocus(to: target)
        }
        if window != nil {
            rebuildKeyViewLoop()
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        focusManager.detach()
    }

    override func windowDidLoad() {
        super.windowDidLoad()
        rebuildKeyViewLoop()
    }

    /// Orders the window front through `WindowOrdering` (the ObjC `@catch` trampoline), then
    /// rebuilds the key-view loop and assigns initial focus.
    ///
    /// `NSWindowController`'s own show entry point orders the window from the Swift caller, so
    /// an exception raised while ordering would abort before any ObjC catch runs; subclasses
    /// show through this method instead of overriding that one.
    func orderFrontAndFocus(context: String) {
        WindowOrdering.makeKeyAndOrderFront(window, context: context)
        rebuildKeyViewLoop()
        if automaticallyFocusesOnShow {
            focusInitialControl()
        }
    }

    /// Rebuilds the closed key-view loop from `keyViewLoopSections` through `focusManager`
    /// (attaching it to `window` when present). If the focused control became hidden or disabled,
    /// focus moves to `preferredInitialFocusView` or the first eligible control and
    /// `didRescueFocus(to:)` is called.
    @discardableResult
    func rebuildKeyViewLoop(in window: NSWindow? = nil) -> [NSView] {
        let targetWindow = window ?? self.window
        let rootView = targetWindow?.contentView
        return focusManager.configure(
            window: targetWindow,
            rootView: rootView,
            preferredInitialFirstResponder: { [weak self] in self?.preferredInitialFocusView },
            sectionsProvider: { [weak self] in
                self?.resolvedKeyViewLoopSections(in: targetWindow?.contentView) ?? []
            }
        )
    }

    private func resolvedKeyViewLoopSections(in rootView: NSView?) -> [[NSView]] {
        let declared = keyViewLoopSections
        if !declared.isEmpty {
            return declared
        }
        guard let rootView else { return [] }
        return [PreferencesPaneViewController.collectFocusableViews(in: rootView)]
    }

    /// Assigns keyboard focus to `preferredInitialFocusView` if eligible, otherwise to
    /// the first eligible view in the active key-view loop.
    @discardableResult
    func focusInitialControl(in window: NSWindow? = nil) -> Bool {
        let targetWindow = window ?? self.window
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
        guard let window,
              let focused = AccessiblePanelController.resolvedFocusedView(in: window) else {
            return false
        }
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
        guard let departed, !rescuedDuringRebuild, let window else { return }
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
}
