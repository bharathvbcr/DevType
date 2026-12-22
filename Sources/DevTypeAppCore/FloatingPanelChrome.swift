import AppKit
import ExpanderEngine

/// A borderless panel that can still take key focus.
///
/// Used by panels that do not opt into `FormKeyablePanel`'s policy-backed responder chain
/// (such as `SnippetTemplatePanel`).
final class KeyablePanel: NSPanel {
    /// Set immediately after construction, before the panel is ordered front — nothing
    /// consults `canBecomeMain` until then.
    var takesMainWindowStatus = true

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { takesMainWindowStatus }
}

/// A borderless keyable panel for modal forms and floating palettes backed by
/// `ModalSheetKeyboardPolicy`.
///
/// Return/Enter, Escape, inline-action fields, modifier-scoped shortcuts, modal popovers,
/// and IME marked-text gating are resolved centrally through `keyboardPolicy` so view order
/// does not matter.
class FormKeyablePanel: NSPanel {
    /// Set immediately after construction, before the panel is ordered front.
    var takesMainWindowStatus = true

    /// Set to `false` for passive floating overlays (`.ghostText`) that must never take key focus.
    var allowsKeyWindowStatus = true

    /// Declarative keyboard, IME, and Escape policy for this panel.
    var keyboardPolicy: ModalSheetKeyboardPolicy = .form

    /// Wired by the controller so `⌘Return` (or plain Return in `.palette` mode) submits.
    var submitHandler: (() -> Void)?

    /// Event-aware submit hook for floating panels that need the triggering key event
    /// (for example, recording an accept chord before replacing text).
    var submitWithEventHandler: ((NSEvent) -> Bool)?

    /// Wired by the controller so Escape dismisses the panel when no inline edit, modal
    /// popover, or IME composition is active.
    var cancelHandler: (() -> Void)?

    /// Wired by controllers with inline editors so Escape cancels inline editing first.
    var inlineCancelHandler: (() -> Bool)?

    /// Optional hook invoked right before plain Return clicks a focused `NSButton`.
    var willActivateControlHandler: ((NSControl, NSEvent) -> Void)?

    /// Wired by floating panels to handle policy-recognized shortcuts (`⌘1`–`⌘9`, `⌘R`, `⌘C`,
    /// `⌥↩`, `⌘K`, `⌘E`, `⌘D`, `⌘⌫`, and non-editing bare digits).
    var shortcutHandler: ((ModalSheetShortcut, NSEvent) -> Bool)?

    /// Wired by floating palettes to move selection via ↑/↓ when routed through the panel.
    var moveSelectionHandler: ((Int) -> Bool)?

    /// Optional explicit check for whether any text field currently has an active field editor.
    var isEditingTextFieldHandler: (() -> Bool)?

    /// Modal popover hooks for panels that trap keys while an anchored popover is open.
    var isModalPopoverOpenHandler: (() -> Bool)?
    var dismissModalPopoverHandler: (() -> Void)?
    var moveModalPopoverSelectionHandler: ((Int) -> Void)?
    var commitModalPopoverSelectionHandler: (() -> Void)?

    private var inlineActionControls: [WeakModalActionControl] = []

    override var canBecomeKey: Bool { allowsKeyWindowStatus }
    override var canBecomeMain: Bool { takesMainWindowStatus }

    /// Synchronizes both the AppKit window title and the VoiceOver accessibility title so
    /// assistive technologies announce the panel's localized title on presentation.
    func configureTitle(_ title: String) {
        self.title = title
        setAccessibilityTitle(title)
    }

    /// Registers a control (such as an inline add-entry text field) whose plain Return runs
    /// its own target/action instead of triggering the sheet's default button.
    func registerInlineReturnAction(for control: NSControl) {
        inlineActionControls.removeAll { $0.control == nil }
        guard !inlineActionControls.contains(where: { $0.control === control }) else { return }
        inlineActionControls.append(WeakModalActionControl(control))
    }

    private func makeHandlers() -> ModalSheetKeyboardHandlers {
        ModalSheetKeyboardHandlers(
            submit: submitHandler,
            submitWithEvent: submitWithEventHandler,
            cancel: cancelHandler,
            cancelInlineEdit: inlineCancelHandler,
            inlineReturnAction: { [weak self] control in
                guard let self else { return false }
                self.inlineActionControls.removeAll { $0.control == nil }
                guard self.inlineActionControls.contains(where: { $0.control === control }) else {
                    return false
                }
                if let action = control.action {
                    control.sendAction(action, to: control.target)
                }
                return true
            },
            willActivateControl: willActivateControlHandler,
            shortcut: shortcutHandler,
            moveSelection: moveSelectionHandler,
            isEditingTextField: isEditingTextFieldHandler,
            isModalPopoverOpen: isModalPopoverOpenHandler,
            dismissModalPopover: dismissModalPopoverHandler,
            moveModalPopoverSelection: moveModalPopoverSelectionHandler,
            commitModalPopoverSelection: commitModalPopoverSelectionHandler
        )
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        switch keyboardPolicy.resolveKeyEquivalent(event, in: self, handlers: makeHandlers()) {
        case .handled:
            return true
        case .deferToTextInput:
            return false
        case .passthrough:
            return super.performKeyEquivalent(with: event)
        }
    }

    override func keyDown(with event: NSEvent) {
        switch keyboardPolicy.resolveKeyEquivalent(event, in: self, handlers: makeHandlers()) {
        case .handled:
            return
        case .deferToTextInput, .passthrough:
            super.keyDown(with: event)
        }
    }

    override func cancelOperation(_ sender: Any?) {
        if keyboardPolicy.resolveCancelOperation(in: self, handlers: makeHandlers()) {
            return
        }
        super.cancelOperation(sender)
    }
}

/// Declaratively builds and maintains an explicit closed key-view loop for
/// modal sheets and floating panels (`NSWindow`, including `FormKeyablePanel`
/// and `ModalSheetWindow`).
///
/// Accepts ordered sections of candidate views in reading order, filters out
/// hidden or disabled controls, clears stale `nextKeyView` links on excluded
/// views, disables `autorecalculatesKeyViewLoop` and sets `initialFirstResponder`
/// on the target window, and links the active controls into a closed cycle.
final class KeyViewLoopCoordinator {
    private struct WeakView {
        weak var view: NSView?
    }

    private var registeredSections: [[WeakView]] = []
    private var previousLoop: [WeakView] = []
    /// Called after `apply(to:preferredInitialFirstResponder:)` moved focus off an invalid,
    /// disabled, hidden, detached, or departed responder onto an eligible control.
    var onFocusRepaired: ((NSView) -> Void)?
    /// The controls currently linked into the loop. Held weakly, like the registered sections, so
    /// a loop owner (and a WindowFocusManager that outlives its window) never keeps views alive.
    var activeViews: [NSView] { previousLoop.compactMap(\.view) }

    /// Unwraps a window's shared field editor to its owning control so responder checks
    /// operate on stable views, matching `AccessiblePanelController.resolvedFocusedView(in:)`.
    static func resolvedFocusedView(in window: NSWindow) -> NSView? {
        if let textView = window.firstResponder as? NSTextView,
           textView.isFieldEditor,
           let delegateView = textView.delegate as? NSView {
            return delegateView
        }
        return window.firstResponder as? NSView
    }

    /// Whether `window`'s resolved focus has to be rescued: the focused control was detached
    /// (no window) or is still in `window` but no longer eligible. A control that is live in
    /// another window (a popover or child window whose field editor `window` reports, as an
    /// inspector popover above the manager window does) belongs to that window; moving `window`'s
    /// focus would end that control's editing session.
    static func focusNeedsRescue(_ focused: NSView, in window: NSWindow) -> Bool {
        guard let focusedWindow = focused.window else { return true }
        return focusedWindow === window && !isEligible(focused)
    }

    /// Returns `true` when `view` is visible and interactive enough to participate
    /// in keyboard traversal.
    static func isEligible(_ view: NSView) -> Bool {
        if view.isHiddenOrHasHiddenAncestor {
            return false
        }
        if let control = view as? NSControl, !control.isEnabled {
            return false
        }
        if let textView = view as? NSTextView, !textView.isSelectable && !textView.isEditable {
            return false
        }
        if !(view is NSControl), !(view is NSTextView), !view.acceptsFirstResponder {
            return false
        }
        return true
    }

    /// Replaces the ordered sections and immediately rebuilds the closed key-view loop.
    @discardableResult
    func update(
        sections: [[NSView]],
        in window: NSWindow? = nil,
        preferredInitialFirstResponder: NSView? = nil
    ) -> [NSView] {
        registeredSections = sections.map { section in
            section.map { WeakView(view: $0) }
        }
        return apply(to: window, preferredInitialFirstResponder: preferredInitialFirstResponder)
    }

    /// Re-evaluates eligibility for the currently registered sections, re-links
    /// `nextKeyView` in reading order, and rescues `window.firstResponder` when it
    /// points to a disabled, hidden, detached, or departed control.
    @discardableResult
    func apply(
        to window: NSWindow? = nil,
        preferredInitialFirstResponder: NSView? = nil
    ) -> [NSView] {
        let allCandidates = registeredSections.flatMap { section in
            section.compactMap(\.view)
        }
        let staleViews = previousLoop.compactMap(\.view)

        var seen = Set<ObjectIdentifier>()
        var active: [NSView] = []
        for view in allCandidates {
            let id = ObjectIdentifier(view)
            guard !seen.contains(id) else { continue }
            seen.insert(id)
            if Self.isEligible(view) {
                active.append(view)
            }
        }

        let activeIDs = Set(active.map(ObjectIdentifier.init))
        let hadDepartedActiveView = previousLoop.contains { entry in
            guard let view = entry.view else { return true }
            return !activeIDs.contains(ObjectIdentifier(view))
        }

        for view in staleViews where !activeIDs.contains(ObjectIdentifier(view)) {
            view.nextKeyView = nil
        }
        for view in allCandidates where !activeIDs.contains(ObjectIdentifier(view)) {
            view.nextKeyView = nil
        }

        for index in active.indices {
            active[index].nextKeyView = active[(index + 1) % active.count]
        }

        previousLoop = active.map { WeakView(view: $0) }

        if let window {
            window.autorecalculatesKeyViewLoop = false
            let initialTarget: NSView?
            if let preferred = preferredInitialFirstResponder,
               active.contains(where: { $0 === preferred }) {
                initialTarget = preferred
            } else {
                initialTarget = active.first
            }
            window.initialFirstResponder = initialTarget

            if let rescueTarget = initialTarget {
                let needsRescue: Bool
                if let focused = Self.resolvedFocusedView(in: window), focused !== window.contentView {
                    needsRescue = Self.focusNeedsRescue(focused, in: window)
                } else if window.firstResponder == nil
                    || window.firstResponder === window
                    || window.firstResponder === window.contentView {
                    needsRescue = hadDepartedActiveView
                } else {
                    needsRescue = false
                }

                if needsRescue, window.makeFirstResponder(rescueTarget) {
                    onFocusRepaired?(rescueTarget)
                }
            }
        }

        return active
    }
}

/// Coordinates floating-panel accessibility lifecycle alongside `WindowFocusManager`
/// (`KeyViewLoopCoordinator`) and `VoiceOverAnnouncementCoordinator`:
/// - assigns and updates `accessibilityTitle` on the panel,
/// - observes `isHidden` and `isEnabled` via `WindowFocusManager` and repairs disabled,
///   hidden, or detached first responders automatically,
/// - hands first responder from a temporary fallback control (such as `tonePopup`) to a
///   preferred content view once async loading reveals it, without overriding manual user
///   navigation performed while loading, and
/// - routes panel announcements through `VoiceOverAnnouncementCoordinator`.
final class FloatingPanelAccessibilityCoordinator {
    private struct WeakViewBox {
        weak var view: NSView?
    }

    let focusManager: WindowFocusManager
    let announcementCoordinator: VoiceOverAnnouncementCoordinator

    var keyViewLoopCoordinator: KeyViewLoopCoordinator {
        focusManager.coordinator
    }

    private weak var targetWindow: NSWindow?
    private var preferredResponderProvider: (() -> NSView?)?
    private var allowAsyncFocusHandoffProvider: (() -> Bool)?
    private weak var pendingPreferredResponder: NSView?
    private weak var fallbackResponderAtDeferral: NSView?
    private weak var lastRepairedResponder: NSView?
    private(set) var currentTitle = ""

    /// Invoked after every key-view loop rebuild (both explicit and KVO-coalesced).
    var onActiveViewsDidChange: (([NSView]) -> Void)?

    init(
        keyViewLoopCoordinator: KeyViewLoopCoordinator = KeyViewLoopCoordinator(),
        announcementCoordinator: VoiceOverAnnouncementCoordinator = VoiceOverAnnouncementCoordinator()
    ) {
        self.focusManager = WindowFocusManager(coordinator: keyViewLoopCoordinator)
        self.announcementCoordinator = announcementCoordinator
        self.focusManager.onFocusRepaired = { [weak self] target in
            guard let self else { return }
            self.lastRepairedResponder = target
            if self.pendingPreferredResponder != nil {
                self.fallbackResponderAtDeferral = target
            }
        }
        self.focusManager.onDidRebuild = { [weak self] active in
            self?.handleDidRebuild(active: active)
        }
    }

    deinit {
        detach()
    }

    var activeViews: [NSView] {
        focusManager.activeViews
    }

    func detach() {
        focusManager.detach()
        targetWindow = nil
        pendingPreferredResponder = nil
        fallbackResponderAtDeferral = nil
        lastRepairedResponder = nil
    }

    func updateTitle(_ title: String, on window: NSWindow?) {
        currentTitle = title
        window?.setAccessibilityTitle(title)
    }

    @discardableResult
    func updateKeyViewLoop(
        sections: [[NSView]],
        in window: NSWindow? = nil,
        preferredInitialFirstResponder: NSView? = nil,
        allowAsyncFocusHandoff: Bool = true
    ) -> [NSView] {
        let weakSections = sections.map { $0.map { WeakViewBox(view: $0) } }
        weak var weakPreferred = preferredInitialFirstResponder
        return updateKeyViewLoop(
            in: window,
            rootView: window?.contentView,
            preferredInitialFirstResponder: { weakPreferred },
            allowAsyncFocusHandoff: { allowAsyncFocusHandoff },
            sectionsProvider: {
                weakSections.map { $0.compactMap(\.view) }
            }
        )
    }

    @discardableResult
    func updateKeyViewLoop(
        in window: NSWindow? = nil,
        rootView: NSView? = nil,
        preferredInitialFirstResponder: @escaping () -> NSView?,
        allowAsyncFocusHandoff: @escaping () -> Bool = { true },
        sectionsProvider: @escaping () -> [[NSView]]
    ) -> [NSView] {
        if let window {
            targetWindow = window
        }
        preferredResponderProvider = preferredInitialFirstResponder
        allowAsyncFocusHandoffProvider = allowAsyncFocusHandoff
        lastRepairedResponder = nil

        return focusManager.configure(
            window: window,
            rootView: rootView ?? window?.contentView,
            preferredInitialFirstResponder: preferredInitialFirstResponder,
            sectionsProvider: sectionsProvider
        )
    }

    private func handleDidRebuild(active: [NSView]) {
        let window = targetWindow
        if !currentTitle.isEmpty {
            window?.setAccessibilityTitle(currentTitle)
        }

        let preferred = preferredResponderProvider?()
        let allowAsyncFocusHandoff = allowAsyncFocusHandoffProvider?() ?? true

        if let preferred {
            let preferredEligible = active.contains { $0 === preferred }
            if preferredEligible {
                if allowAsyncFocusHandoff, pendingPreferredResponder != nil {
                    pendingPreferredResponder = nil
                    let fallback = fallbackResponderAtDeferral
                    fallbackResponderAtDeferral = nil
                    if let window, shouldHandOffFocus(in: window, fallback: fallback) {
                        window.makeFirstResponder(preferred)
                    }
                }
            } else if allowAsyncFocusHandoff {
                pendingPreferredResponder = preferred
                if fallbackResponderAtDeferral == nil {
                    fallbackResponderAtDeferral = lastRepairedResponder ?? active.first
                }
            }
        }

        // Initial-presentation handoff when the window itself holds focus: recover to the
        // preferred target when eligible, otherwise the first active view. Disabled, hidden,
        // detached and departed-responder repair is delegated to `WindowFocusManager` and
        // `KeyViewLoopCoordinator.update`.
        let recoveryTarget: NSView?
        if let preferred, active.contains(where: { $0 === preferred }) {
            recoveryTarget = preferred
        } else {
            recoveryTarget = active.first
        }
        if let window,
           let recoveryTarget,
           window.firstResponder === window,
           pendingPreferredResponder != nil || recoveryTarget === preferred {
            window.makeFirstResponder(recoveryTarget)
            if pendingPreferredResponder != nil {
                fallbackResponderAtDeferral = recoveryTarget
            }
        }

        lastRepairedResponder = nil
        onActiveViewsDidChange?(active)
    }

    func applyInitialFocus(in window: NSWindow) {
        targetWindow = window
        if !currentTitle.isEmpty {
            window.setAccessibilityTitle(currentTitle)
        }
        let target = window.initialFirstResponder ?? focusManager.activeViews.first
        if let target {
            window.makeFirstResponder(target)
        }
        if pendingPreferredResponder != nil {
            fallbackResponderAtDeferral = target
        }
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

    func resetAnnouncements(clearHistory: Bool = false) {
        announcementCoordinator.reset(clearHistory: clearHistory)
    }

    private func shouldHandOffFocus(in window: NSWindow, fallback: NSView?) -> Bool {
        guard let current = window.firstResponder else { return true }
        if current === window { return true }
        let resolved = KeyViewLoopCoordinator.resolvedFocusedView(in: window)
        if let fallback, current === fallback || resolved === fallback { return true }
        if let currentView = resolved,
           KeyViewLoopCoordinator.focusNeedsRescue(currentView, in: window) {
            return true
        }
        return false
    }
}

/// Top-left origin, so a stack laid out inside a scroll view reads top-to-bottom.
///
/// Four files declared their own one-line copy of this (`FillInFlippedDocumentView`,
/// `FlippedDocumentView` twice, `PrefsFlippedView`).
final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}

/// The outside-interaction dismissal watchers every floating panel installs.
///
/// Four panels carried a byte-identical copy of the install/remove pair plus the two
/// `dismissMonitors` / `dismissObservers` arrays behind it. The pair is not trivial —
/// it has to cover local clicks, global clicks *and* key loss, and the key-loss observer
/// has to be deferred a runloop turn and then re-checked, because the panel is not yet
/// key at install time and would otherwise dismiss itself the moment it appeared. Owning
/// that once means a fix to it lands everywhere instead of in whichever copy was noticed.
///
/// A reference type, not a value: the deferred key-loss observer is appended from an
/// escaping closure a runloop turn later, which a mutating struct method cannot do.
final class PanelDismissWatchers {
    private var monitors: [Any] = []
    private var observers: [NSObjectProtocol] = []

    /// - Parameters:
    ///   - isStillCurrent: re-checked on the next runloop turn; the deferred key-loss
    ///     observer is skipped when the caller has already moved on to another panel.
    ///   - dismiss: what an outside interaction means for this panel. Callers guard their
    ///     own "am I still open" state inside it, exactly as the copies did.
    func install(
        for panel: NSPanel,
        isStillCurrent: @escaping () -> Bool,
        dismiss: @escaping () -> Void
    ) {
        let clicks: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]

        let local = NSEvent.addLocalMonitorForEvents(matching: clicks) { event in
            if event.window !== panel { dismiss() }
            return event
        }
        if let local { monitors.append(local) }

        let global = NSEvent.addGlobalMonitorForEvents(matching: clicks) { _ in
            dismiss()
        }
        if let global { monitors.append(global) }

        DispatchQueue.main.async {
            guard isStillCurrent() else { return }
            self.observers.append(
                NotificationCenter.default.addObserver(
                    forName: NSWindow.didResignKeyNotification,
                    object: panel,
                    queue: .main
                ) { _ in dismiss() }
            )
        }
    }

    func removeAll() {
        monitors.forEach(NSEvent.removeMonitor)
        monitors.removeAll()
        observers.forEach(NotificationCenter.default.removeObserver)
        observers.removeAll()
    }
}

/// Presentation shared by the free-floating spotlight-style panels.
enum FloatingPanelChrome {
    /// Fades and settles the panel into its final frame without changing its size, or lands
    /// it immediately when the user has asked for reduced motion. Keeping frame size constant
    /// prevents conflicts with required width/height constraints from `WindowContentSizeLock`.
    static func animateIn(_ panel: NSPanel) {
        let finalFrame = panel.frame
        guard !DevTypeAccessibility.reduceMotion else {
            panel.alphaValue = 1
            panel.setFrameOrigin(finalFrame.origin)
            return
        }
        let startOrigin = NSPoint(x: finalFrame.origin.x, y: finalFrame.origin.y - 10)
        panel.setFrameOrigin(startOrigin)
        panel.alphaValue = 0
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.16
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().alphaValue = 1
            panel.animator().setFrame(finalFrame, display: true)
        }
    }

    /// Returns a window level strictly above `window` (and above `.modalPanel`) when a
    /// floating panel is presented over a window-modal sheet, or `defaultLevel` otherwise.
    static func elevatedLevel(
        above window: NSWindow?,
        defaultLevel: NSWindow.Level = .floating
    ) -> NSWindow.Level {
        guard let window else { return defaultLevel }
        let minimumBase = max(defaultLevel.rawValue, NSWindow.Level.modalPanel.rawValue)
        return NSWindow.Level(rawValue: max(minimumBase, window.level.rawValue) + 1)
    }

    /// Upper third of whichever screen the pointer is on — Spotlight's placement, and the
    /// one place the user is already looking. Falls back to centering when no screen
    /// answers, which is the state during a display reconfiguration.
    static func positionNearTop(_ panel: NSPanel) {
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main
        guard let frame = screen?.visibleFrame else { panel.center(); return }
        let size = panel.frame.size
        panel.setFrameOrigin(NSPoint(
            x: frame.midX - size.width / 2,
            y: frame.maxY - frame.height / 3 - size.height / 2
        ))
    }

    /// Converts an Accessibility screen rectangle (top-left origin on the primary display,
    /// Y increasing downward) into AppKit screen coordinates (bottom-left origin, Y increasing
    /// upward).
    static func appKitRect(fromAXRect axRect: CGRect, primaryScreenHeight: CGFloat) -> NSRect {
        NSRect(
            x: axRect.origin.x,
            y: primaryScreenHeight - axRect.origin.y - axRect.size.height,
            width: axRect.size.width,
            height: axRect.size.height
        )
    }

    /// Computes a screen-clamped origin anchored to `caretRectInAppKit` (preferring below the
    /// caret and flipping above when below would clip `visibleFrame.minY`).
    static func caretAnchoredOrigin(
        panelSize: NSSize,
        caretRectInAppKit: NSRect,
        visibleFrame: NSRect,
        margin: CGFloat = 8
    ) -> NSPoint {
        let belowY = caretRectInAppKit.minY - margin - panelSize.height
        let aboveY = caretRectInAppKit.maxY + margin
        let preferredY = belowY >= visibleFrame.minY ? belowY : aboveY

        let maxOriginX = max(visibleFrame.minX, visibleFrame.maxX - panelSize.width)
        let maxOriginY = max(visibleFrame.minY, visibleFrame.maxY - panelSize.height)

        let clampedX = min(max(caretRectInAppKit.minX, visibleFrame.minX), maxOriginX)
        let clampedY = min(max(preferredY, visibleFrame.minY), maxOriginY)
        return NSPoint(x: clampedX, y: clampedY)
    }

    /// Positions `panel` near an AX caret rectangle (converting AX coordinates to AppKit and
    /// clamping to the matching display's `visibleFrame`), or falls back to `positionNearTop`
    /// when bounds are unavailable or invalid.
    @discardableResult
    static func positionNearCaret(
        _ panel: NSPanel,
        axCaretBounds: CGRect?,
        margin: CGFloat = 8
    ) -> Bool {
        guard let axCaretBounds, SelectionReader.isUsableCaretBounds(axCaretBounds) else {
            positionNearTop(panel)
            return false
        }
        let screens = NSScreen.screens
        guard let primaryScreen = screens.first(where: { $0.frame.origin == .zero })
            ?? screens.first
            ?? NSScreen.main else {
            positionNearTop(panel)
            return false
        }
        let appKitCaret = appKitRect(
            fromAXRect: axCaretBounds,
            primaryScreenHeight: primaryScreen.frame.height
        )
        let caretCenter = NSPoint(x: appKitCaret.midX, y: appKitCaret.midY)
        let targetScreen = screens.first { $0.frame.intersects(appKitCaret) }
            ?? screens.first { $0.frame.contains(caretCenter) }
            ?? NSScreen.main
        guard let visibleFrame = targetScreen?.visibleFrame else {
            positionNearTop(panel)
            return false
        }
        let origin = caretAnchoredOrigin(
            panelSize: panel.frame.size,
            caretRectInAppKit: appKitCaret,
            visibleFrame: visibleFrame,
            margin: margin
        )
        panel.setFrameOrigin(origin)
        return true
    }

    /// Queries the live caret bounds off the main thread via `SelectionReader.readCaretBounds`
    /// and positions `panel` near the caret on main, falling back to `positionNearTop` on failure.
    static func positionNearCaret(
        _ panel: NSPanel,
        margin: CGFloat = 8,
        completion: ((Bool) -> Void)? = nil
    ) {
        SelectionReader.readCaretBounds { [weak panel] bounds in
            guard let panel else {
                completion?(false)
                return
            }
            let anchored = positionNearCaret(panel, axCaretBounds: bounds, margin: margin)
            completion?(anchored)
        }
    }
}

// MARK: - Fixed-size panels

private var dtWindowSizeLockKey: UInt8 = 0

@MainActor
final class WindowContentSizeLock: ThemeReactive {
    /// Internal test hook to simulate compact displays without depending on host screen size.
    static var visibleFrameOverride: NSRect?

    /// Content-fitting mode: the width is theme-scaled from `baseWidth`, and the height follows the
    /// content's Auto Layout fitting height between `minHeight` and `maxHeight` (both scaled),
    /// clamped to the visible screen frame. Overflow scrolls inside a `ThemedSheetScrollContainer`.
    struct FittingPolicy: Equatable {
        var baseWidth: CGFloat
        var minHeight: CGFloat
        var maxHeight: CGFloat
        var screenInset: CGFloat = 32
        var minimumClampedHeight: CGFloat = 240
        var scalesWidthWithTextScale: Bool = true
        var scalesMaxHeightWithTextScale: Bool = true
    }

    struct FittedBounds: Equatable {
        let size: NSSize
        let isHeightClamped: Bool
        let isWidthClamped: Bool
    }

    private weak var window: NSWindow?
    private let baseSize: NSSize
    private let widthConstraint: NSLayoutConstraint
    private let heightConstraint: NSLayoutConstraint
    private var fitting: FittingPolicy?
    private weak var scrollContainer: ThemedSheetScrollContainer?
    private let preferredBodyHeightProvider: (() -> CGFloat)?
    /// Bounds of the last content-fitting pass (`nil` for a fixed-size lock).
    private(set) var lastFittedBounds: FittedBounds?

    init(
        window: NSWindow,
        baseSize: NSSize,
        widthConstraint: NSLayoutConstraint,
        heightConstraint: NSLayoutConstraint,
        fitting: FittingPolicy? = nil,
        scrollContainer: ThemedSheetScrollContainer? = nil,
        preferredBodyHeightProvider: (() -> CGFloat)? = nil
    ) {
        self.window = window
        self.baseSize = baseSize
        self.widthConstraint = widthConstraint
        self.heightConstraint = heightConstraint
        self.fitting = fitting
        self.scrollContainer = scrollContainer
        self.preferredBodyHeightProvider = preferredBodyHeightProvider
    }

    func applyTheme(_ snapshot: ThemeSnapshot) {
        if let fitting {
            recalculateFittingSize(fitting, textScale: snapshot.textScale)
        } else {
            applyFixedSize(snapshot)
        }
    }

    /// Re-measures after content changed (a banner hid, a field was added). A fixed-size lock
    /// re-applies its scaled size; a content-fitting lock re-fits.
    func recalculateSize() {
        applyTheme(ThemeEngine.shared.snapshot)
    }

    /// Switches the active content-fitting policy (for example compact <-> expanded `AIPreviewPanel`)
    /// and immediately re-fits the window without detaching constraints.
    func updateFittingPolicy(_ policy: FittingPolicy) {
        fitting = policy
        recalculateSize()
    }

    private var visibleFrame: NSRect? {
        Self.visibleFrameOverride ?? (window?.screen ?? NSScreen.main)?.visibleFrame
    }

    private func applyFixedSize(_ snapshot: ThemeSnapshot) {
        guard let window else { return }
        let scaled = NSSize(
            width: snapshot.scaled(baseSize.width),
            height: snapshot.scaled(baseSize.height)
        )
        var target = scaled
        let scrollContainer = window.contentView.flatMap(Self.findSheetScrollContainer(in:))
        if let visible = visibleFrame {
            let maxWidth = max(baseSize.width, visible.width - 32)
            let maxHeight = scrollContainer != nil
                ? max(240, visible.height - 32)
                : max(baseSize.height, visible.height - 32)
            target.width = min(target.width, maxWidth)
            target.height = min(target.height, maxHeight)
        }
        apply(target, to: window)
        scrollContainer?.setClamped(target.height < scaled.height - 0.5)
    }

    /// Pure bounds calculation for content-fitting mode, verifiable across text scales and
    /// compact displays without a window.
    static func computeFittingBounds(
        fittingSize: NSSize,
        policy: FittingPolicy,
        textScale: CGFloat,
        visibleFrame: NSRect?
    ) -> FittedBounds {
        let scale = max(0.85, textScale)
        let targetBaseWidth = policy.scalesWidthWithTextScale
            ? ceil(policy.baseWidth * scale)
            : policy.baseWidth

        let width: CGFloat
        let isWidthClamped: Bool
        if let visibleFrame {
            let maxVisibleWidth = max(240, floor(visibleFrame.width - policy.screenInset))
            width = min(targetBaseWidth, maxVisibleWidth)
            isWidthClamped = width < targetBaseWidth - 0.5
        } else {
            width = targetBaseWidth
            isWidthClamped = false
        }

        let scaledMinHeight = ceil(policy.minHeight * scale)
        let scaledMaxHeight = policy.scalesMaxHeightWithTextScale
            ? ceil(policy.maxHeight * scale)
            : policy.maxHeight
        let measuredHeight = fittingSize.height.isFinite && fittingSize.height > 0
            ? ceil(fittingSize.height)
            : scaledMinHeight
        let unclampedHeight = min(max(measuredHeight, scaledMinHeight), max(scaledMinHeight, scaledMaxHeight))

        let height: CGFloat
        let isHeightClamped: Bool
        if let visibleFrame {
            let maxVisibleHeight = max(policy.minimumClampedHeight, floor(visibleFrame.height - policy.screenInset))
            height = min(unclampedHeight, maxVisibleHeight)
            isHeightClamped = (height < unclampedHeight - 0.5) || (measuredHeight > height + 0.5)
        } else {
            height = unclampedHeight
            isHeightClamped = measuredHeight > height + 0.5
        }

        return FittedBounds(
            size: NSSize(width: width, height: height),
            isHeightClamped: isHeightClamped,
            isWidthClamped: isWidthClamped
        )
    }

    private func recalculateFittingSize(_ policy: FittingPolicy, textScale: CGFloat) {
        guard let window, let contentView = window.contentView else { return }
        let visibleFrame = self.visibleFrame
        let container = scrollContainer ?? Self.findSheetScrollContainer(in: contentView)
        scrollContainer = container

        // Apply the target width first so wrapped labels measure at the width they will occupy.
        let widthPass = Self.computeFittingBounds(
            fittingSize: NSSize(width: policy.baseWidth, height: policy.minHeight),
            policy: policy,
            textScale: textScale,
            visibleFrame: visibleFrame
        )
        widthConstraint.constant = widthPass.size.width
        contentView.layoutSubtreeIfNeeded()

        let provided = preferredBodyHeightProvider?() ?? 0
        let fittingHeight: CGFloat
        if let container {
            container.layoutSubtreeIfNeeded()
            let body = container.bodyView.fittingSize.height
            let footer = container.footerView.fittingSize.height
            fittingHeight = max(Self.finite(body), Self.finite(provided)) + Self.finite(footer)
        } else {
            fittingHeight = max(Self.finite(contentView.fittingSize.height), Self.finite(provided))
        }

        let bounds = Self.computeFittingBounds(
            fittingSize: NSSize(width: widthPass.size.width, height: fittingHeight),
            policy: policy,
            textScale: textScale,
            visibleFrame: visibleFrame
        )
        apply(bounds.size, to: window)
        container?.setClamped(bounds.isHeightClamped)
        contentView.layoutSubtreeIfNeeded()
        lastFittedBounds = bounds
    }

    private func apply(_ target: NSSize, to window: NSWindow) {
        widthConstraint.constant = target.width
        heightConstraint.constant = target.height
        window.contentMinSize = target
        window.contentMaxSize = target
        window.setContentSize(target)
    }

    private static func finite(_ value: CGFloat) -> CGFloat {
        value.isFinite ? value : 0
    }

    private static func findSheetScrollContainer(in view: NSView) -> ThemedSheetScrollContainer? {
        if let container = view as? ThemedSheetScrollContainer {
            return container
        }
        for subview in view.subviews {
            if let found = findSheetScrollContainer(in: subview) {
                return found
            }
        }
        return nil
    }
}

extension NSWindow {
    /// Holds a fixed-size panel at its theme-scaled `size`, in the one place that actually holds.
    ///
    /// Under Auto Layout a window keeps its current size only at
    /// `NSLayoutConstraint.Priority.windowSizeStayPut` (500). Every label's intrinsic width resists
    /// compression at 750 by default, so a single label fed by user text — a conflict message, a
    /// long trigger, a group name in a popup — wins that contest and *widens the window* instead
    /// of truncating. `contentMinSize` / `contentMaxSize` take no part in the constraint solve;
    /// they bound the user's drag and `setContentSize`, which is why the snippet editor kept
    /// growing as you typed with both of them set.
    ///
    /// Required width and height constraints on the content view do take part, and they outrank
    /// every optional intrinsic size, so overflowing text is compressed and truncated where it
    /// sits and the footer never leaves the panel. The lock registers weakly with `ThemeEngine`
    /// so panel bounds recompute live when macOS Text Size changes. Call once the content view is installed.
    @discardableResult
    func dtLockContentSize(_ size: NSSize) -> WindowContentSizeLock? {
        installContentSizeLock(baseSize: size, fitting: nil, scrollContainer: nil, preferredBodyHeightProvider: nil)
    }

    /// The same lock in content-fitting mode: width scales from `fitting.baseWidth`, height follows
    /// the content between `fitting.minHeight` and `fitting.maxHeight` (see
    /// `WindowContentSizeLock.FittingPolicy`). Call `recalculateSize()` on the returned lock after
    /// content changes height.
    @discardableResult
    func dtLockContentSize(
        fitting: WindowContentSizeLock.FittingPolicy,
        scrollContainer: ThemedSheetScrollContainer? = nil,
        preferredBodyHeightProvider: (() -> CGFloat)? = nil
    ) -> WindowContentSizeLock? {
        installContentSizeLock(
            baseSize: NSSize(width: fitting.baseWidth, height: fitting.minHeight),
            fitting: fitting,
            scrollContainer: scrollContainer,
            preferredBodyHeightProvider: preferredBodyHeightProvider
        )
    }

    private func installContentSizeLock(
        baseSize size: NSSize,
        fitting: WindowContentSizeLock.FittingPolicy?,
        scrollContainer: ThemedSheetScrollContainer?,
        preferredBodyHeightProvider: (() -> CGFloat)?
    ) -> WindowContentSizeLock? {
        guard let contentView else {
            contentMinSize = size
            contentMaxSize = size
            assertionFailure("dtLockContentSize must run after the content view is installed")
            return nil
        }
        return MainActor.assumeIsolated {
            let widthConstraint = contentView.widthAnchor.constraint(equalToConstant: size.width)
            let heightConstraint = contentView.heightAnchor.constraint(equalToConstant: size.height)
            NSLayoutConstraint.activate([widthConstraint, heightConstraint])

            let lock = WindowContentSizeLock(
                window: self,
                baseSize: size,
                widthConstraint: widthConstraint,
                heightConstraint: heightConstraint,
                fitting: fitting,
                scrollContainer: scrollContainer,
                preferredBodyHeightProvider: preferredBodyHeightProvider
            )
            objc_setAssociatedObject(
                self,
                &dtWindowSizeLockKey,
                lock,
                .OBJC_ASSOCIATION_RETAIN_NONATOMIC
            )
            ThemeEngine.shared.register(lock)
            return lock
        }
    }

    /// Binds a user-resizable panel's `contentMinSize` to `ThemeEngine` text scale and optionally
    /// persists user-adjusted content dimensions in `UserDefaults`.
    ///
    /// Unlike `dtLockContentSize`, this does not install fixed width/height constraints or cap
    /// `contentMaxSize`, so users can drag-resize above the scaled minimum without clipping.
    @discardableResult
    func dtBindResizableMinimumContentSize(
        _ baseMinSize: NSSize,
        defaults: UserDefaults = .standard,
        persistenceKey: String? = nil
    ) -> WindowResizableMinimumSizeBinder {
        MainActor.assumeIsolated {
            let binder = WindowResizableMinimumSizeBinder(
                window: self,
                baseMinSize: baseMinSize,
                defaults: defaults,
                persistenceKey: persistenceKey
            )
            objc_setAssociatedObject(
                self,
                &dtWindowResizableBinderKey,
                binder,
                .OBJC_ASSOCIATION_RETAIN_NONATOMIC
            )
            ThemeEngine.shared.register(binder)
            return binder
        }
    }
}

private var dtWindowResizableBinderKey: UInt8 = 0

/// Binds a resizable window's minimum content size to `ThemeEngine` text scale and persists
/// user-adjusted content dimensions in `UserDefaults`.
@MainActor
final class WindowResizableMinimumSizeBinder: ThemeReactive {
    private weak var window: NSWindow?
    private let baseMinSize: NSSize
    private let defaults: UserDefaults
    private let persistenceKey: String?
    private var resizeObserver: NSObjectProtocol?
    private var isApplyingProgrammaticResize = false
    private var hasAppliedInitialSize = false
    private var lastProgrammaticSize: NSSize?
    private(set) var lastMinimumSize: NSSize

    init(
        window: NSWindow,
        baseMinSize: NSSize,
        defaults: UserDefaults = .standard,
        persistenceKey: String? = nil
    ) {
        self.window = window
        self.baseMinSize = baseMinSize
        self.defaults = defaults
        self.persistenceKey = persistenceKey
        self.lastMinimumSize = baseMinSize

        resizeObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didResizeNotification,
            object: window,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleWindowDidResize()
            }
        }
    }

    deinit {
        if let resizeObserver {
            NotificationCenter.default.removeObserver(resizeObserver)
        }
    }

    func applyTheme(_ snapshot: ThemeSnapshot) {
        guard let window else { return }
        let minimum = Self.computeScaledMinimumSize(
            baseMinSize: baseMinSize,
            textScale: snapshot.textScale,
            visibleFrame: visibleFrame
        )
        lastMinimumSize = minimum
        window.contentMinSize = minimum
        window.contentMaxSize = NSSize(
            width: CGFloat.greatestFiniteMagnitude,
            height: CGFloat.greatestFiniteMagnitude
        )

        let targetSize: NSSize
        if !hasAppliedInitialSize {
            hasAppliedInitialSize = true
            let persisted = loadPersistedSize()
            let desired = NSSize(
                width: max(persisted?.width ?? 0, minimum.width),
                height: max(persisted?.height ?? 0, minimum.height)
            )
            targetSize = clampToVisibleFrame(desired, minimum: minimum)
        } else {
            let current = window.contentLayoutRect.size
            if let persisted = loadPersistedSize() {
                let desired = NSSize(
                    width: max(max(current.width, persisted.width), minimum.width),
                    height: max(max(current.height, persisted.height), minimum.height)
                )
                targetSize = clampToVisibleFrame(desired, minimum: minimum)
            } else {
                // No user-preferred size saved: track the scaled minimum cleanly in both directions.
                targetSize = minimum
            }
        }

        let currentSize = window.contentLayoutRect.size
        if abs(currentSize.width - targetSize.width) > 0.5 || abs(currentSize.height - targetSize.height) > 0.5 {
            isApplyingProgrammaticResize = true
            lastProgrammaticSize = targetSize
            window.setContentSize(targetSize)
            window.contentView?.layoutSubtreeIfNeeded()
            isApplyingProgrammaticResize = false
        } else {
            lastProgrammaticSize = currentSize
        }
    }

    static func computeScaledMinimumSize(
        baseMinSize: NSSize,
        textScale: CGFloat,
        visibleFrame: NSRect?
    ) -> NSSize {
        let scale = max(0.85, textScale)
        var target = NSSize(
            width: ceil(baseMinSize.width * scale),
            height: ceil(baseMinSize.height * scale)
        )
        if let visibleFrame {
            let maxWidth = max(baseMinSize.width, floor(visibleFrame.width - 32))
            let maxHeight = max(baseMinSize.height, floor(visibleFrame.height - 32))
            target.width = min(target.width, maxWidth)
            target.height = min(target.height, maxHeight)
        }
        return target
    }

    private var visibleFrame: NSRect? {
        WindowContentSizeLock.visibleFrameOverride ?? (window?.screen ?? NSScreen.main)?.visibleFrame
    }

    private func clampToVisibleFrame(_ size: NSSize, minimum: NSSize) -> NSSize {
        guard let visible = visibleFrame else { return size }
        let maxWidth = max(minimum.width, floor(visible.width - 32))
        let maxHeight = max(minimum.height, floor(visible.height - 32))
        return NSSize(
            width: min(max(size.width, minimum.width), maxWidth),
            height: min(max(size.height, minimum.height), maxHeight)
        )
    }

    private func handleWindowDidResize() {
        guard !isApplyingProgrammaticResize, let window else { return }
        let size = window.contentLayoutRect.size
        guard size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0 else { return }
        if let lastProgrammaticSize,
           abs(size.width - lastProgrammaticSize.width) <= 0.5,
           abs(size.height - lastProgrammaticSize.height) <= 0.5 {
            return
        }
        savePersistedSize(size)
    }

    private func loadPersistedSize() -> NSSize? {
        guard let persistenceKey,
              let raw = defaults.string(forKey: persistenceKey) else {
            return nil
        }
        let parsed = NSSizeFromString(raw)
        guard parsed.width.isFinite, parsed.height.isFinite, parsed.width > 0, parsed.height > 0 else {
            return nil
        }
        return parsed
    }

    private func savePersistedSize(_ size: NSSize) {
        guard let persistenceKey else { return }
        defaults.set(NSStringFromSize(size), forKey: persistenceKey)
    }
}
