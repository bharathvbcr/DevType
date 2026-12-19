import AppKit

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
    private var pendingRebuildWorkItem: DispatchWorkItem?
    private var isRebuildScheduled = false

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

        let previousActiveIDs = Set(coordinator.activeViews.map(ObjectIdentifier.init))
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
        }

        onDidRebuild?(active)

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
                    entry.enabledObservation = control.observe(\.isEnabled, options: [.old, .new]) { [weak self] _, change in
                        guard change.oldValue != change.newValue else { return }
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
