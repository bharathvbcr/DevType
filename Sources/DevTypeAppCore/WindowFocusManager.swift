import AppKit

/// Remembers which control lost keyboard focus only because it was switched off for a moment, such
/// as a Request button while macOS asks, and which control holds focus in its place.
///
/// Focus may go back only while the user has not acted in between: any key press or click in the
/// window, and any other change of first responder, ends the claim for good. Moving away and
/// returning to the stand-in counts as acting.
final class ParkedFocus {
    private struct WeakView {
        weak var view: NSView?
    }

    private(set) weak var origin: NSView?
    private(set) weak var standIn: NSView?
    private weak var window: NSWindow?
    private let following: [WeakView]
    private var userActed = false
    private var responderObservation: NSKeyValueObservation?
    private var inputMonitor: Any?

    /// Controls after `origin` in the order Tab visits them, for when `origin` does not come back.
    var followingViews: [NSView] { following.compactMap(\.view) }

    /// Call after `standIn` became first responder.
    init(origin: NSView, standIn: NSView, following: [NSView], in window: NSWindow) {
        self.origin = origin
        self.standIn = standIn
        self.window = window
        self.following = following.map { WeakView(view: $0) }
        responderObservation = window.observe(\.firstResponder, options: []) { [weak self] window, _ in
            self?.firstResponderDidChange(in: window)
        }
        inputMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown]
        ) { [weak self] event in
            if let self, let window = self.window, event.window === window {
                self.noteUserInput()
            }
            return event
        }
    }

    deinit {
        responderObservation?.invalidate()
        if let inputMonitor {
            NSEvent.removeMonitor(inputMonitor)
        }
    }

    func noteUserInput() {
        userActed = true
    }

    /// Whether focus can wait on `view`. Not on a window's default button: in Setup that is Finish,
    /// where the next press of Space would close the window.
    static func canWait(on view: NSView, in window: NSWindow) -> Bool {
        view.window === window
            && KeyViewLoopCoordinator.isEligible(view)
            && (view as? NSButton)?.keyEquivalent != "\r"
    }

    /// Whether focus is still where it was put. A stand-in that disappeared leaves the window
    /// itself as first responder, which is not a choice the user made.
    var isUnmoved: Bool {
        guard !userActed, let window else { return false }
        guard let focused = KeyViewLoopCoordinator.resolvedFocusedView(in: window),
              focused !== window.contentView else {
            return standIn.map { !KeyViewLoopCoordinator.isEligible($0) || $0.window !== window } ?? true
        }
        return focused === standIn
    }

    private func firstResponderDidChange(in window: NSWindow) {
        guard let focused = KeyViewLoopCoordinator.resolvedFocusedView(in: window),
              focused !== window.contentView,
              focused !== standIn else { return }
        userActed = true
    }
}

/// Reactive keyboard focus and key-view loop manager for AppKit windows.
///
/// Backed by `KeyViewLoopCoordinator` and `PreferencesPaneViewController.collectFocusableViews(in:)`,
/// `WindowFocusManager` observes `isHidden` and `isEnabled` mutations on descendant interactive
/// controls (and ancestor containers wrapping interactive controls) via KVO, coalescing rapid
/// notifications into at most one subtree walk per runloop turn.
///
/// Transient table cell views (`NSTableRowView`, `NSTableCellView`, and subviews of `NSTableView`)
/// and non-editable `NSTextField` labels are excluded from KVO observation so scrolling large lists
/// or updating status copy never triggers unnecessary rebuilds.
///
/// A control that is disabled under the user's focus gets the focus back when it is enabled again,
/// unless the user acted in the window meanwhile (`ParkedFocus`).
///
/// All KVO observers and window notifications are detached automatically when views leave the
/// hierarchy, when the host window closes (`NSWindow.willCloseNotification`), or on `deinit`.
final class WindowFocusManager {
    private struct ObservedEntry {
        weak var view: NSView?
        var hiddenObservation: NSKeyValueObservation?
        var enabledObservation: NSKeyValueObservation?

        func invalidate() {
            hiddenObservation?.invalidate()
            enabledObservation?.invalidate()
        }
    }

    let coordinator: KeyViewLoopCoordinator
    private weak var window: NSWindow?
    private weak var rootView: NSView?
    private var preferredInitialFirstResponderProvider: (() -> NSView?)?
    private var sectionsProvider: (() -> [[NSView]])?

    private var observedEntries: [ObjectIdentifier: ObservedEntry] = [:]
    private var windowCloseObserver: NSObjectProtocol?
    private var sheetEndObserver: NSObjectProtocol?
    private var pendingRebuildWorkItem: DispatchWorkItem?
    private var isRebuildScheduled = false

    /// Set while a control that was disabled under the user's focus may still get it back.
    private(set) var parkedFocus: ParkedFocus?

    /// The focused control that is being disabled. AppKit drops focus to the window as part of that
    /// change, so by the time of the rebuild the window no longer says who had it.
    private weak var focusedWhenDisabled: NSView?

    private(set) var rebuildCountForTesting = 0

    /// Called after a rebuild moved focus off a control that became hidden, disabled, or detached (including
    /// rescues `KeyViewLoopCoordinator.update` performed itself).
    var onFocusRepaired: ((NSView) -> Void)? {
        didSet {
            coordinator.onFocusRepaired = onFocusRepaired
        }
    }

    /// Called after a rebuild completes (including KVO-coalesced rebuilds), after observers have
    /// been reconciled and invalid first responders repaired.
    var onDidRebuild: (([NSView]) -> Void)?

    init(coordinator: KeyViewLoopCoordinator = KeyViewLoopCoordinator()) {
        self.coordinator = coordinator
    }

    deinit {
        detach()
    }

    /// Currently active views participating in the closed key-view loop.
    var activeViews: [NSView] {
        coordinator.activeViews
    }

    /// Whether the manager is currently attached to a live window.
    var isAttached: Bool {
        window != nil && windowCloseObserver != nil
    }

    /// Number of views currently observed for `isHidden` changes.
    var observedHiddenCount: Int {
        observedEntries.values.filter { $0.hiddenObservation != nil }.count
    }

    /// Number of controls currently observed for `isEnabled` changes.
    var observedEnabledCount: Int {
        observedEntries.values.filter { $0.enabledObservation != nil }.count
    }

    /// Total active KVO observation tokens held by this manager.
    var totalObserverCount: Int {
        observedHiddenCount + observedEnabledCount
    }

    /// Attaches this manager to `window` (and `rootView`, defaulting to `window.contentView`),
    /// immediately builds the closed key-view loop, sets `initialFirstResponder`, and begins
    /// KVO observation.
    func attach(
        to window: NSWindow,
        rootView: NSView? = nil,
        preferredInitialFirstResponder: (() -> NSView?)? = nil,
        sectionsProvider: (() -> [[NSView]])? = nil
    ) {
        let resolvedRoot = rootView ?? window.contentView
        if self.window !== window || self.rootView !== resolvedRoot || windowCloseObserver == nil {
            detach()
        }

        self.window = window
        self.rootView = resolvedRoot
        self.preferredInitialFirstResponderProvider = preferredInitialFirstResponder
        self.sectionsProvider = sectionsProvider

        if windowCloseObserver == nil {
            windowCloseObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.willCloseNotification,
                object: window,
                queue: .main
            ) { [weak self] _ in
                self?.detach()
            }
            // Focus is not given back under a sheet, so the end of one is another chance.
            sheetEndObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.didEndSheetNotification,
                object: window,
                queue: .main
            ) { [weak self] _ in
                guard let self, self.parkedFocus != nil else { return }
                self.scheduleRebuild()
            }
        }

        rebuildNow()
    }

    /// Rebuilds for an owner that may not be in a window yet: attaches when `window` is given (or
    /// re-attaches with fresh providers), otherwise records the providers and wires the loop among
    /// the views without observing anything, so the first attach finds them in place.
    @discardableResult
    func configure(
        window: NSWindow?,
        rootView: NSView?,
        preferredInitialFirstResponder: (() -> NSView?)?,
        sectionsProvider: (() -> [[NSView]])?
    ) -> [NSView] {
        if let window {
            attach(
                to: window,
                rootView: rootView,
                preferredInitialFirstResponder: preferredInitialFirstResponder,
                sectionsProvider: sectionsProvider
            )
            return activeViews
        }
        if self.window == nil {
            self.rootView = rootView
        }
        self.preferredInitialFirstResponderProvider = preferredInitialFirstResponder
        self.sectionsProvider = sectionsProvider
        return rebuildNow()
    }

    /// Cleanly invalidates all KVO observers, cancels pending rebuilds, and removes window observers.
    func detach() {
        pendingRebuildWorkItem?.cancel()
        pendingRebuildWorkItem = nil
        isRebuildScheduled = false

        for entry in observedEntries.values {
            entry.invalidate()
        }
        observedEntries.removeAll()

        if let windowCloseObserver {
            NotificationCenter.default.removeObserver(windowCloseObserver)
            self.windowCloseObserver = nil
        }
        if let sheetEndObserver {
            NotificationCenter.default.removeObserver(sheetEndObserver)
            self.sheetEndObserver = nil
        }
        parkedFocus = nil
        focusedWhenDisabled = nil

        window = nil
        rootView = nil
    }

    /// Schedules a coalesced rebuild on the next main runloop turn. Multiple rapid KVO notifications
    /// within the same turn collapse into a single subtree walk and loop update.
    func scheduleRebuild() {
        let scheduleOnMain = { [weak self] in
            guard let self, self.window != nil, !self.isRebuildScheduled else { return }
            self.isRebuildScheduled = true
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.isRebuildScheduled = false
                self.pendingRebuildWorkItem = nil
                self.rebuildNow()
            }
            self.pendingRebuildWorkItem = work
            DispatchQueue.main.async(execute: work)
        }

        if Thread.isMainThread {
            scheduleOnMain()
        } else {
            DispatchQueue.main.async(execute: scheduleOnMain)
        }
    }

    /// Synchronously rebuilds the closed key-view loop, preserves valid keyboard focus, and
    /// reconciles KVO observers with the current view hierarchy.
    @discardableResult
    func rebuildNow() -> [NSView] {
        pendingRebuildWorkItem?.cancel()
        pendingRebuildWorkItem = nil
        isRebuildScheduled = false

        let resolvedRoot = rootView ?? window?.contentView
        let sections: [[NSView]]
        if let sectionsProvider {
            sections = sectionsProvider()
        } else if let resolvedRoot {
            sections = [PreferencesPaneViewController.collectFocusableViews(in: resolvedRoot)]
        } else {
            sections = []
        }

        let previousActive = coordinator.activeViews
        let previousActiveIDs = Set(previousActive.map(ObjectIdentifier.init))
        let focusedBefore = takeFocusedViewBeforeRebuild()
        if parkedFocus?.isUnmoved != true {
            parkedFocus = nil
        }
        let preferred = preferredInitialFirstResponderProvider?()
        let active = coordinator.update(
            sections: sections,
            in: window,
            preferredInitialFirstResponder: preferred
        )
        rebuildCountForTesting += 1

        if let resolvedRoot, window != nil {
            syncObservers(in: resolvedRoot)
        }

        if let window, let resolvedRoot {
            repairInvalidFirstResponderIfNeeded(
                in: window,
                rootView: resolvedRoot,
                activeViews: active,
                previousActiveIDs: previousActiveIDs,
                preferred: preferred
            )
            parkFocusIfRescued(from: focusedBefore, previousActive: previousActive, in: window)
        }

        onDidRebuild?(active)
        returnParkedFocusIfPossible(activeViews: active)

        return active
    }

    /// Re-scans the attached subtree to register KVO observers for newly added views and detach
    /// observers for views that were removed from the hierarchy.
    func syncObservers() {
        guard let resolvedRoot = rootView ?? window?.contentView, window != nil else { return }
        syncObservers(in: resolvedRoot)
    }

    // MARK: - KVO Observation

    private func syncObservers(in root: NSView) {
        var desiredHidden = [ObjectIdentifier: NSView]()
        var desiredEnabled = [ObjectIdentifier: NSControl]()

        @discardableResult
        func collect(_ view: NSView) -> Bool {
            if Self.isExcludedFromObservation(view) {
                return false
            }

            if Self.isInteractiveObservationTarget(view) {
                let id = ObjectIdentifier(view)
                desiredHidden[id] = view
                if let control = view as? NSControl {
                    desiredEnabled[id] = control
                }
                // Do not descend into NSTableView (or leaf controls): transient table row/cell
                // views and internal control subviews must never be observed.
                return true
            }

            var hasInteractiveDescendant = false
            for subview in view.subviews where collect(subview) {
                hasInteractiveDescendant = true
            }

            // Observe `isHidden` on containers that wrap interactive controls so switching tabs,
            // revealing drawers, or showing conditional sections updates the loop automatically.
            if hasInteractiveDescendant {
                desiredHidden[ObjectIdentifier(view)] = view
            }
            return hasInteractiveDescendant
        }

        _ = collect(root)

        let desiredIDs = Set(desiredHidden.keys).union(desiredEnabled.keys)

        // Detach observers for views that are no longer in the hierarchy or no longer eligible.
        for (id, entry) in observedEntries where !desiredIDs.contains(id) || entry.view == nil {
            entry.invalidate()
            observedEntries.removeValue(forKey: id)
        }

        // Attach missing observers and prune stale sub-observations.
        for id in desiredIDs {
            var entry = observedEntries[id] ?? ObservedEntry(view: desiredHidden[id] ?? desiredEnabled[id])
            if let view = desiredHidden[id] {
                entry.view = view
                if entry.hiddenObservation == nil {
                    entry.hiddenObservation = view.observe(\.isHidden, options: [.old, .new]) { [weak self] _, change in
                        guard change.oldValue != change.newValue else { return }
                        self?.scheduleRebuild()
                    }
                }
            } else {
                entry.hiddenObservation?.invalidate()
                entry.hiddenObservation = nil
            }

            if let control = desiredEnabled[id] {
                entry.view = control
                if entry.enabledObservation == nil {
                    entry.enabledObservation = control.observe(
                        \.isEnabled,
                        options: [.old, .new, .prior]
                    ) { [weak self] control, change in
                        if change.isPrior {
                            self?.noteFocusBeforeChange(of: control)
                            return
                        }
                        guard change.oldValue != change.newValue else {
                            self?.forgetFocusBeforeChange(of: control)
                            return
                        }
                        self?.scheduleRebuild()
                    }
                }
            } else {
                entry.enabledObservation?.invalidate()
                entry.enabledObservation = nil
            }

            observedEntries[id] = entry
        }
    }

    private static func isExcludedFromObservation(_ view: NSView) -> Bool {
        if view is NSTableRowView || view is NSTableCellView || view is NSTableHeaderView || view is NSScroller {
            return true
        }
        if let textField = view as? NSTextField, !textField.isEditable {
            return true
        }
        return false
    }

    private static func isInteractiveObservationTarget(_ view: NSView) -> Bool {
        if let textField = view as? NSTextField {
            return textField.isEditable
        }
        if let control = view as? NSControl {
            return !control.refusesFirstResponder
        }
        if let textView = view as? NSTextView {
            return textView.isEditable || textView.isSelectable
        }
        if view is ShortcutRecorderView || view is DraggableAppBundleView || view is TranscriptionDropZoneView {
            return true
        }
        return false
    }

    // MARK: - Giving Focus Back

    private func noteFocusBeforeChange(of control: NSControl) {
        guard Thread.isMainThread, let window, control.isEnabled,
              KeyViewLoopCoordinator.resolvedFocusedView(in: window) === control else { return }
        focusedWhenDisabled = control
    }

    /// A control that was enabled and still is was never about to lose focus. Any other control
    /// that is set to the value it already had says nothing about the one that was noted.
    private func forgetFocusBeforeChange(of control: NSControl) {
        guard focusedWhenDisabled === control, control.isEnabled else { return }
        focusedWhenDisabled = nil
    }

    /// The control that has focus, or the one that just lost it to nobody by being disabled. When
    /// another control has focus already, whoever moved it there has decided. One that is enabled
    /// again by now never left the loop, so no rescue would follow: it gets focus back here.
    private func takeFocusedViewBeforeRebuild() -> NSView? {
        let disabled = focusedWhenDisabled
        focusedWhenDisabled = nil
        guard let window else { return nil }
        let focused = KeyViewLoopCoordinator.resolvedFocusedView(in: window)
        if let focused, focused !== window.contentView { return focused }
        if let disabled, disabled.window === window, KeyViewLoopCoordinator.isEligible(disabled) {
            window.makeFirstResponder(disabled)
        }
        return disabled ?? focused
    }

    /// Records a rescue that this rebuild made from a control that is only disabled. When an
    /// earlier stand-in had to be left as well, the first control keeps its claim.
    private func parkFocusIfRescued(from focusedBefore: NSView?, previousActive: [NSView], in window: NSWindow) {
        guard let current = KeyViewLoopCoordinator.resolvedFocusedView(in: window),
              current !== window.contentView else { return }
        if let parked = parkedFocus {
            guard current !== parked.standIn else { return }
            parkedFocus = parked.origin.map {
                ParkedFocus(origin: $0, standIn: current, following: parked.followingViews, in: window)
            }
            return
        }
        guard let origin = focusedBefore,
              origin !== current,
              origin.window === window,
              !origin.isHiddenOrHasHiddenAncestor,
              !KeyViewLoopCoordinator.isEligible(origin) else { return }
        let index = previousActive.firstIndex { $0 === origin }
        let following = index.map { Array(previousActive[($0 + 1)...]) } ?? []
        var standIn = current
        if !ParkedFocus.canWait(on: current, in: window),
           let safer = following.first(where: { ParkedFocus.canWait(on: $0, in: window) }),
           window.makeFirstResponder(safer) {
            standIn = safer
            onFocusRepaired?(safer)
        }
        parkedFocus = ParkedFocus(origin: origin, standIn: standIn, following: following, in: window)
    }

    /// Returns focus to the control it was taken from once that control works again. If the control
    /// is gone, as a Request button is after a grant, the next one after it is the closest match.
    private func returnParkedFocusIfPossible(activeViews: [NSView]) {
        guard let window, let parked = parkedFocus else { return }
        guard parked.isUnmoved, let origin = parked.origin else {
            parkedFocus = nil
            return
        }
        guard window.attachedSheet == nil else { return }

        func canTakeFocus(_ view: NSView) -> Bool {
            view.window === window
                && KeyViewLoopCoordinator.isEligible(view)
                && activeViews.contains { $0 === view }
        }
        let destination: NSView?
        if canTakeFocus(origin) {
            destination = origin
        } else if origin.window === window, !origin.isHiddenOrHasHiddenAncestor {
            return // Still switched off.
        } else {
            destination = parked.followingViews.first(where: canTakeFocus)
        }
        parkedFocus = nil
        if let destination, destination !== parked.standIn {
            window.makeFirstResponder(destination)
        }
    }

    // MARK: - Focus Validity

    private func repairInvalidFirstResponderIfNeeded(
        in window: NSWindow,
        rootView: NSView,
        activeViews: [NSView],
        previousActiveIDs: Set<ObjectIdentifier>,
        preferred: NSView?
    ) {
        let activeIDs = Set(activeViews.map(ObjectIdentifier.init))
        let activeControlLeftLoop = !previousActiveIDs.isSubset(of: activeIDs)
        let currentResponder = window.firstResponder

        let needsRepair: Bool
        if currentResponder == nil || currentResponder === window || currentResponder === window.contentView {
            let contentViewIsActive = (currentResponder as? NSView).map {
                activeIDs.contains(ObjectIdentifier($0))
            } ?? false
            needsRepair = activeControlLeftLoop && !contentViewIsActive
        } else if let responder = currentResponder as? NSView {
            // Resolve field editor to its owning NSTextField when a text field is being edited.
            let effectiveView: NSView
            if let textView = responder as? NSTextView,
               textView.isFieldEditor,
               let delegateField = textView.delegate as? NSView {
                effectiveView = delegateField
            } else {
                effectiveView = responder
            }

            let isDetachedFromWindow = effectiveView.window == nil
            // A control that is live in another window (a popover or child window whose field
            // editor this window reports) belongs to that window; repairing here would end its
            // editing session. Same rule as `KeyViewLoopCoordinator.focusNeedsRescue`.
            let isLiveInAnotherWindow = !isDetachedFromWindow && effectiveView.window !== window
            let leftRootView = !effectiveView.isDescendant(of: rootView)
                && (rootView === window.contentView || previousActiveIDs.contains(ObjectIdentifier(effectiveView)))
            if isLiveInAnotherWindow {
                needsRepair = false
            } else if isDetachedFromWindow || leftRootView {
                needsRepair = true
            } else if effectiveView.isDescendant(of: rootView) {
                needsRepair = !KeyViewLoopCoordinator.isEligible(effectiveView)
            } else {
                needsRepair = false
            }
        } else {
            needsRepair = false
        }

        guard needsRepair else {
            return
        }

        let fallback: NSView?
        if let preferred,
           preferred.window === window,
           activeViews.contains(where: { $0 === preferred }) {
            fallback = preferred
        } else {
            fallback = activeViews.first { $0.window === window } ?? activeViews.first
        }

        if let fallback, window.makeFirstResponder(fallback) {
            onFocusRepaired?(fallback)
        }
    }
}
