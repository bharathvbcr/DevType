import AppKit
import Carbon.HIToolbox

/// Shared modifier-mask and responder-aware key routing for floating AI panels.
///
/// Masking only `[.command, .option, .control, .shift]` ignores transient flags like
/// `.capsLock`, `.numericPad`, and `.function` so shortcuts stay reliable with Caps Lock
/// enabled or when using the numeric keypad Enter key.
enum FloatingPanelKeyRouter {
    static let significantModifiers: NSEvent.ModifierFlags = [.command, .option, .control, .shift]

    static func normalizedModifiers(_ flags: NSEvent.ModifierFlags) -> NSEvent.ModifierFlags {
        flags.intersection(significantModifiers)
    }

    static func isFocusedButtonOrPopup(_ responder: NSResponder?) -> Bool {
        responder is NSPopUpButton || responder is NSButton || responder is NSSegmentedControl
    }

    static func isControlFocused(_ control: NSControl?, in window: NSWindow?) -> Bool {
        guard let control, let responder = window?.firstResponder else { return false }
        return responder === control
    }

    static func hasMarkedText(_ responder: NSResponder?) -> Bool {
        (responder as? NSTextInputClient)?.hasMarkedText() == true
    }

    enum PreviewKeyAction: Equatable {
        case retry
        case copyAll
        case replaceAndCopy(NSEvent.ModifierFlags)
        case cancel
        case replace(NSEvent.ModifierFlags)
        case activateFocusedControl
        case passThrough
    }

    static func previewAction(
        keyCode: UInt16,
        charactersIgnoringModifiers: String?,
        modifierFlags: NSEvent.ModifierFlags,
        isRetryEnabled: Bool,
        isCopyEnabled: Bool,
        isReplaceAndCopyEnabled: Bool,
        isReplaceEnabled: Bool,
        hasTextSelection: Bool,
        isActivableControlFocused: Bool
    ) -> PreviewKeyAction {
        let flags = normalizedModifiers(modifierFlags)
        let key = charactersIgnoringModifiers?.lowercased()
        let isReturn = keyCode == UInt16(kVK_Return) || keyCode == UInt16(kVK_ANSI_KeypadEnter)

        if flags == .command, key == "r", isRetryEnabled {
            return .retry
        }

        if flags == .command, key == "c" {
            if hasTextSelection {
                return .passThrough
            }
            return isCopyEnabled ? .copyAll : .passThrough
        }

        if flags == .option, isReturn, isReplaceAndCopyEnabled {
            return .replaceAndCopy(flags)
        }

        if Int(keyCode) == kVK_Escape {
            return .cancel
        }

        if isReturn, flags.isEmpty {
            if isActivableControlFocused {
                return .activateFocusedControl
            }
            return isReplaceEnabled ? .replace(flags) : .passThrough
        }

        return .passThrough
    }

    enum ActionPanelKeyAction: Equatable {
        case quickPick(Int)
        case moveSelection(Int)
        case cancel
        case confirmReturn
        case activateSaveSelection
        case passThrough
    }

    static func actionPanelAction(
        keyCode: UInt16,
        charactersIgnoringModifiers: String?,
        modifierFlags: NSEvent.ModifierFlags,
        filteredActionCount: Int,
        isEditingSearchField: Bool = false,
        isEditingInstructionField: Bool,
        hasMarkedText: Bool,
        isSaveSelectionButtonFocused: Bool
    ) -> ActionPanelKeyAction {
        let flags = normalizedModifiers(modifierFlags)
        let chars = charactersIgnoringModifiers ?? ""
        let isEditingTextField = isEditingSearchField || isEditingInstructionField

        if let num = Int(chars), num >= 1, num <= 9,
           flags == .command || (!isEditingTextField && !hasMarkedText && flags.isEmpty) {
            let idx = num - 1
            if idx < filteredActionCount {
                return .quickPick(idx)
            }
        }

        switch Int(keyCode) {
        case kVK_UpArrow:
            return hasMarkedText ? .passThrough : .moveSelection(-1)
        case kVK_DownArrow:
            return hasMarkedText ? .passThrough : .moveSelection(1)
        case kVK_Escape:
            return hasMarkedText ? .passThrough : .cancel
        case kVK_Return, kVK_ANSI_KeypadEnter:
            if hasMarkedText {
                return .passThrough
            }
            if flags.isEmpty {
                return isSaveSelectionButtonFocused ? .activateSaveSelection : .confirmReturn
            }
            return .passThrough
        default:
            return .passThrough
        }
    }

    enum InlineSearchKeyAction: Equatable {
        case toggleActionPopover
        case closeActionPopover
        case movePopoverSelection(Int)
        case confirmPopoverSelection
        case commitSnippetAction(InlineSearchPanel.SnippetAction)
        case moveSelection(Int)
        case cancel
        case confirmSelection
        case activateActionsButton
        case jumpToIndex(Int)
        case consume
        case passThrough
    }

    static let inlineSearchDigitKeyCodes: [Int: Int] = [
        kVK_ANSI_1: 1, kVK_ANSI_2: 2, kVK_ANSI_3: 3, kVK_ANSI_4: 4, kVK_ANSI_5: 5,
        kVK_ANSI_6: 6, kVK_ANSI_7: 7, kVK_ANSI_8: 8, kVK_ANSI_9: 9,
        kVK_ANSI_Keypad1: 1, kVK_ANSI_Keypad2: 2, kVK_ANSI_Keypad3: 3,
        kVK_ANSI_Keypad4: 4, kVK_ANSI_Keypad5: 5, kVK_ANSI_Keypad6: 6,
        kVK_ANSI_Keypad7: 7, kVK_ANSI_Keypad8: 8, kVK_ANSI_Keypad9: 9
    ]

    static func inlineSearchAction(
        keyCode: UInt16,
        modifierFlags: NSEvent.ModifierFlags,
        isActionPopoverOpen: Bool,
        hasSelectedSnippet: Bool,
        availableSnippetActions: [InlineSearchPanel.SnippetAction],
        hasMarkedText: Bool,
        isActionsButtonFocused: Bool
    ) -> InlineSearchKeyAction {
        let code = Int(keyCode)
        let flags = normalizedModifiers(modifierFlags)

        if flags == .command, code == kVK_ANSI_K {
            if isActionPopoverOpen {
                return .closeActionPopover
            }
            return hasSelectedSnippet ? .toggleActionPopover : .passThrough
        }

        if isActionPopoverOpen {
            switch code {
            case kVK_UpArrow:
                return .movePopoverSelection(-1)
            case kVK_DownArrow:
                return .movePopoverSelection(1)
            case kVK_Escape:
                return .closeActionPopover
            case kVK_Return, kVK_ANSI_KeypadEnter:
                if flags.isEmpty {
                    return .confirmPopoverSelection
                }
                if flags == .command {
                    return availableSnippetActions.contains(.copy) ? .commitSnippetAction(.copy) : .consume
                }
                return .consume
            case kVK_ANSI_E where flags == .command:
                return availableSnippetActions.contains(.edit) ? .commitSnippetAction(.edit) : .consume
            case kVK_ANSI_D where flags == .command:
                return availableSnippetActions.contains(.duplicate) ? .commitSnippetAction(.duplicate) : .consume
            case kVK_Delete where flags == .command:
                return availableSnippetActions.contains(.delete) ? .commitSnippetAction(.delete) : .consume
            default:
                return .consume
            }
        }

        switch code {
        case kVK_UpArrow:
            return hasMarkedText ? .passThrough : .moveSelection(-1)
        case kVK_DownArrow:
            return hasMarkedText ? .passThrough : .moveSelection(1)
        case kVK_Escape:
            return hasMarkedText ? .passThrough : .cancel
        case kVK_Return, kVK_ANSI_KeypadEnter:
            if hasMarkedText {
                return .passThrough
            }
            if flags.isEmpty {
                return isActionsButtonFocused ? .activateActionsButton : .confirmSelection
            }
            if flags == .command, hasSelectedSnippet, availableSnippetActions.contains(.copy) {
                return .commitSnippetAction(.copy)
            }
            return .passThrough
        case kVK_ANSI_E where flags == .command:
            if hasSelectedSnippet, availableSnippetActions.contains(.edit) {
                return .commitSnippetAction(.edit)
            }
            return .passThrough
        case kVK_ANSI_D where flags == .command:
            if hasSelectedSnippet, availableSnippetActions.contains(.duplicate) {
                return .commitSnippetAction(.duplicate)
            }
            return .passThrough
        default:
            if flags == .command, let digit = inlineSearchDigitKeyCodes[code] {
                return .jumpToIndex(digit - 1)
            }
            return .passThrough
        }
    }
}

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

/// A borderless keyable panel for modal forms and palettes backed by `ModalSheetKeyboardPolicy`.
///
/// Return/Enter, Escape, inline-action fields, and IME marked-text gating are resolved
/// centrally through `keyboardPolicy` so view order does not matter.
class FormKeyablePanel: NSPanel {
    /// Set immediately after construction, before the panel is ordered front.
    var takesMainWindowStatus = true

    /// Declarative keyboard, IME, and Escape policy for this panel.
    var keyboardPolicy: ModalSheetKeyboardPolicy = .form

    /// Wired by the controller so `⌘Return` (or plain Return in `.palette` mode) submits.
    var submitHandler: (() -> Void)?

    /// Wired by the controller so Escape dismisses the panel when no inline edit or IME
    /// composition is active.
    var cancelHandler: (() -> Void)?

    /// Wired by controllers with inline editors so Escape cancels inline editing first.
    var inlineCancelHandler: (() -> Bool)?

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
            }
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

    override func cancelOperation(_ sender: Any?) {
        if keyboardPolicy.resolveCancelOperation(in: self, handlers: makeHandlers()) {
            return
        }
        super.cancelOperation(sender)
    }
}

/// Declaratively builds and maintains an explicit closed key-view loop for
/// borderless `NSPanel` floating panels and forms.
///
/// Accepts ordered sections of candidate views in reading order, filters out
/// hidden or disabled controls, clears stale `nextKeyView` links on excluded
/// views, disables `autorecalculatesKeyViewLoop` and sets `initialFirstResponder`
/// on the `NSPanel`, links the active controls into a closed cycle, and recovers
/// focus if the current first responder becomes hidden or disabled.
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
        in panel: NSPanel? = nil,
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
        to panel: NSPanel? = nil,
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

    /// Moves first responder to an eligible control in the active loop whenever the
    /// panel's current first responder is missing, hidden, disabled, or no longer in
    /// the active key-view loop.
    @discardableResult
    func recoverFocusIfNeeded(
        in panel: NSPanel,
        preferred: NSView? = nil
    ) -> NSView? {
        if let current = Self.resolvedFirstResponderView(in: panel),
           activeViews.contains(where: { $0 === current }),
           Self.isEligible(current) {
            return current
        }

        let fallback: NSView?
        if let preferred,
           activeViews.contains(where: { $0 === preferred }),
           Self.isEligible(preferred) {
            fallback = preferred
        } else if let initial = panel.initialFirstResponder,
                  activeViews.contains(where: { $0 === initial }),
                  Self.isEligible(initial) {
            fallback = initial
        } else {
            fallback = activeViews.first(where: { Self.isEligible($0) })
        }

        guard let target = fallback else { return nil }
        panel.makeFirstResponder(target)
        return target
    }

    private static func resolvedFirstResponderView(in panel: NSPanel) -> NSView? {
        guard let responder = panel.firstResponder as? NSView else { return nil }
        if let textView = responder as? NSTextView, textView.isFieldEditor {
            return (textView.delegate as? NSView) ?? textView.superview
        }
        return responder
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

private var dtWindowSizeLockKey: UInt8 = 0

@MainActor
private final class WindowContentSizeLock: ThemeReactive {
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
        var target = NSSize(
            width: snapshot.scaled(baseSize.width),
            height: snapshot.scaled(baseSize.height)
        )
        if let visible = (window.screen ?? NSScreen.main)?.visibleFrame {
            target.width = min(target.width, max(baseSize.width, visible.width - 32))
            target.height = min(target.height, max(baseSize.height, visible.height - 32))
        }
        widthConstraint.constant = target.width
        heightConstraint.constant = target.height
        window.contentMinSize = target
        window.contentMaxSize = target
        window.setContentSize(target)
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
