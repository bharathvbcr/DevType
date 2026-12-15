import AppKit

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

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { takesMainWindowStatus }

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
    private(set) var activeViews: [NSView] = []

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

    /// Re-evaluates eligibility for the currently registered sections and re-links
    /// `nextKeyView` in reading order.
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
        for view in staleViews where !activeIDs.contains(ObjectIdentifier(view)) {
            view.nextKeyView = nil
        }
        for view in allCandidates where !activeIDs.contains(ObjectIdentifier(view)) {
            view.nextKeyView = nil
        }

        for index in active.indices {
            active[index].nextKeyView = active[(index + 1) % active.count]
        }

        if let window {
            window.autorecalculatesKeyViewLoop = false
            if let preferred = preferredInitialFirstResponder,
               active.contains(where: { $0 === preferred }) {
                window.initialFirstResponder = preferred
            } else {
                window.initialFirstResponder = active.first
            }
        }

        previousLoop = active.map { WeakView(view: $0) }
        activeViews = active
        return active
    }
}

/// Coordinates floating-panel accessibility lifecycle alongside `KeyViewLoopCoordinator`
/// and `VoiceOverAnnouncementCoordinator`:
/// - assigns and updates `accessibilityTitle` on the panel,
/// - hands first responder from a temporary fallback control (such as `tonePopup`) to a
///   preferred content view once async loading reveals it, without overriding manual user
///   navigation performed while loading, and
/// - routes panel announcements through `VoiceOverAnnouncementCoordinator`.
final class FloatingPanelAccessibilityCoordinator {
    let keyViewLoopCoordinator: KeyViewLoopCoordinator
    let announcementCoordinator: VoiceOverAnnouncementCoordinator

    private weak var pendingPreferredResponder: NSView?
    private weak var fallbackResponderAtDeferral: NSView?
    private(set) var currentTitle = ""

    init(
        keyViewLoopCoordinator: KeyViewLoopCoordinator = KeyViewLoopCoordinator(),
        announcementCoordinator: VoiceOverAnnouncementCoordinator = VoiceOverAnnouncementCoordinator()
    ) {
        self.keyViewLoopCoordinator = keyViewLoopCoordinator
        self.announcementCoordinator = announcementCoordinator
    }

    var activeViews: [NSView] {
        keyViewLoopCoordinator.activeViews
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
        let active = keyViewLoopCoordinator.update(
            sections: sections,
            in: window,
            preferredInitialFirstResponder: preferredInitialFirstResponder
        )
        if !currentTitle.isEmpty {
            window?.setAccessibilityTitle(currentTitle)
        }

        if let preferred = preferredInitialFirstResponder {
            let preferredEligible = active.contains { $0 === preferred }
            if preferredEligible {
                if let pending = pendingPreferredResponder, pending === preferred {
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
                    fallbackResponderAtDeferral = active.first
                }
            }
        }

        // Hiding a focused view makes AppKit resign it, leaving the window itself as first
        // responder; while a preferred view is pending that is the same lost focus.
        if let window,
           let fallback = active.first,
           (window.firstResponder as? NSView)?.isHiddenOrHasHiddenAncestor == true
            || (window.firstResponder === window && pendingPreferredResponder != nil) {
            window.makeFirstResponder(fallback)
            if pendingPreferredResponder != nil {
                fallbackResponderAtDeferral = fallback
            }
        }

        return active
    }

    func applyInitialFocus(in window: NSWindow) {
        if !currentTitle.isEmpty {
            window.setAccessibilityTitle(currentTitle)
        }
        let target = window.initialFirstResponder ?? keyViewLoopCoordinator.activeViews.first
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
        if let fallback, current === fallback { return true }
        if let currentView = current as? NSView, currentView.isHiddenOrHasHiddenAncestor {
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
    /// Fades and settles the panel into its final frame, or lands it immediately when the
    /// user has asked for reduced motion.
    static func animateIn(_ panel: NSPanel) {
        let finalFrame = panel.frame
        guard !DevTypeAccessibility.reduceMotion else {
            panel.alphaValue = 1
            panel.setFrame(finalFrame, display: true)
            return
        }
        let startFrame = finalFrame.insetBy(dx: 12, dy: 8).offsetBy(dx: 0, dy: -10)
        panel.setFrame(startFrame, display: false)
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
}

// MARK: - Fixed-size panels

private var dtWindowSizeLockKey: UInt8 = 0

@MainActor
final class WindowContentSizeLock: ThemeReactive {
    /// Internal test hook to simulate compact displays without depending on host screen size.
    static var visibleFrameOverride: NSRect?

    private weak var window: NSWindow?
    private let baseSize: NSSize
    private let widthConstraint: NSLayoutConstraint
    private let heightConstraint: NSLayoutConstraint

    init(
        window: NSWindow,
        baseSize: NSSize,
        widthConstraint: NSLayoutConstraint,
        heightConstraint: NSLayoutConstraint
    ) {
        self.window = window
        self.baseSize = baseSize
        self.widthConstraint = widthConstraint
        self.heightConstraint = heightConstraint
    }

    func applyTheme(_ snapshot: ThemeSnapshot) {
        guard let window else { return }
        let scaled = NSSize(
            width: snapshot.scaled(baseSize.width),
            height: snapshot.scaled(baseSize.height)
        )
        var target = scaled
        let scrollContainer = window.contentView.flatMap(Self.findSheetScrollContainer(in:))
        if let visible = Self.visibleFrameOverride ?? (window.screen ?? NSScreen.main)?.visibleFrame {
            let maxWidth = max(baseSize.width, visible.width - 32)
            let maxHeight = scrollContainer != nil
                ? max(240, visible.height - 32)
                : max(baseSize.height, visible.height - 32)
            target.width = min(target.width, maxWidth)
            target.height = min(target.height, maxHeight)
        }
        widthConstraint.constant = target.width
        heightConstraint.constant = target.height
        window.contentMinSize = target
        window.contentMaxSize = target
        window.setContentSize(target)
        scrollContainer?.setClamped(target.height < scaled.height - 0.5)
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
    func dtLockContentSize(_ size: NSSize) {
        guard let contentView else {
            contentMinSize = size
            contentMaxSize = size
            assertionFailure("dtLockContentSize(_:) must run after the content view is installed")
            return
        }
        MainActor.assumeIsolated {
            let widthConstraint = contentView.widthAnchor.constraint(equalToConstant: size.width)
            let heightConstraint = contentView.heightAnchor.constraint(equalToConstant: size.height)
            NSLayoutConstraint.activate([widthConstraint, heightConstraint])

            let lock = WindowContentSizeLock(
                window: self,
                baseSize: size,
                widthConstraint: widthConstraint,
                heightConstraint: heightConstraint
            )
            objc_setAssociatedObject(
                self,
                &dtWindowSizeLockKey,
                lock,
                .OBJC_ASSOCIATION_RETAIN_NONATOMIC
            )
            ThemeEngine.shared.register(lock)
        }
    }
}
