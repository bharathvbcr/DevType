import AppKit

/// A borderless panel that can still take key focus.
///
/// Six panels each declared a private copy of this two-line subclass. The only axis they
/// ever differed on is main-window status: the macro palette and the template picker
/// refuse it so the window behind them keeps it, everything else takes it.
final class KeyablePanel: NSPanel {
    /// Set immediately after construction, before the panel is ordered front — nothing
    /// consults `canBecomeMain` until then.
    var takesMainWindowStatus = true

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { takesMainWindowStatus }
}

/// A borderless keyable panel for forms that mix single-line controls with multi-line
/// `NSTextView` editors.
///
/// Return/Enter routing is resolved at the panel so view order does not matter:
/// - `⌘Return` / `⌘Enter` invokes `submitHandler` from any focused control.
/// - Plain `Return` / `Enter` inside a focused multi-line `NSTextView` (not a field editor,
///   editable, and with no active IME composition) inserts a newline before a default
///   button's `"\r"` key equivalent can swallow it.
/// - Single-line fields (field editors) keep their `Return` → submit path.
class FormKeyablePanel: NSPanel {
    /// Set immediately after construction, before the panel is ordered front.
    var takesMainWindowStatus = true

    /// Wired by the controller so `⌘Return` submits even while a multi-line editor holds focus.
    var submitHandler: (() -> Void)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { takesMainWindowStatus }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.type == .keyDown, event.keyCode == 36 || event.keyCode == 76 {
            let significant = event.modifierFlags.intersection([.command, .option, .control, .shift])
            if significant == .command, let submitHandler {
                submitHandler()
                return true
            }
            if significant.isEmpty,
               let textView = firstResponder as? NSTextView,
               !textView.isFieldEditor,
               textView.isEditable,
               !textView.hasMarkedText() {
                textView.insertNewline(nil)
                return true
            }
        }
        return super.performKeyEquivalent(with: event)
    }
}

/// Declaratively builds and maintains an explicit closed key-view loop for
/// borderless `FormKeyablePanel` forms.
///
/// Accepts ordered sections of candidate views in reading order, filters out
/// hidden or disabled controls, clears stale `nextKeyView` links on excluded
/// views, disables `autorecalculatesKeyViewLoop` and sets `initialFirstResponder`
/// on `FormKeyablePanel`, and links the active controls into a closed cycle.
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
        return true
    }

    /// Replaces the ordered sections and immediately rebuilds the closed key-view loop.
    @discardableResult
    func update(
        sections: [[NSView]],
        in panel: FormKeyablePanel? = nil,
        preferredInitialFirstResponder: NSView? = nil
    ) -> [NSView] {
        registeredSections = sections.map { section in
            section.map { WeakView(view: $0) }
        }
        return apply(to: panel, preferredInitialFirstResponder: preferredInitialFirstResponder)
    }

    /// Re-evaluates eligibility for the currently registered sections and re-links
    /// `nextKeyView` in reading order.
    @discardableResult
    func apply(
        to panel: FormKeyablePanel? = nil,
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

        if let panel {
            panel.autorecalculatesKeyViewLoop = false
            if let preferred = preferredInitialFirstResponder,
               active.contains(where: { $0 === preferred }) {
                panel.initialFirstResponder = preferred
            } else {
                panel.initialFirstResponder = active.first
            }
        }

        previousLoop = active.map { WeakView(view: $0) }
        activeViews = active
        return active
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

extension NSWindow {
    /// Holds a fixed-size panel at exactly `size`, in the one place that actually holds.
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
    /// sits and the footer never leaves the panel. Call once the content view is installed.
    func dtLockContentSize(_ size: NSSize) {
        contentMinSize = size
        contentMaxSize = size
        guard let contentView else {
            assertionFailure("dtLockContentSize(_:) must run after the content view is installed")
            return
        }
        NSLayoutConstraint.activate([
            contentView.widthAnchor.constraint(equalToConstant: size.width),
            contentView.heightAnchor.constraint(equalToConstant: size.height)
        ])
    }
}
