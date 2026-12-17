import AppKit
import DevTypeSafety
import ExpanderEngine

/// Slim Crimson Glass determinate progress bar shared by `ActivityStatusHUDPanel`,
/// `AsyncProgressRowView`, and menu bar active-operation rows.
final class AsyncProgressBarView: NSView, ThemeReactive {
    private let trackLayer = CALayer()
    private let fillLayer = CALayer()

    var fraction: Double = 0 {
        didSet {
            let clamped = fraction.isFinite ? min(max(fraction, 0), 1) : 0
            if clamped != fraction {
                fraction = clamped
                return
            }
            updateFillFrame()
            if fraction != oldValue {
                NSAccessibility.post(element: self, notification: .valueChanged)
            }
        }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false
        layer?.addSublayer(trackLayer)
        layer?.addSublayer(fillLayer)
        updateColors()
        ThemeEngine.shared.register(self, applyImmediately: false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func applyTheme(_ snapshot: ThemeSnapshot) {
        updateColors()
        updateFillFrame()
    }

    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: 5)
    }

    override func layout() {
        super.layout()
        let radius = bounds.height / 2
        trackLayer.frame = bounds
        trackLayer.cornerRadius = radius
        fillLayer.cornerRadius = radius
        updateFillFrame()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    override func isAccessibilityElement() -> Bool {
        true
    }

    override func accessibilityRole() -> NSAccessibility.Role? {
        .progressIndicator
    }

    override func accessibilityMinValue() -> Any? {
        0.0
    }

    override func accessibilityMaxValue() -> Any? {
        1.0
    }

    override func accessibilityValue() -> Any? {
        fraction
    }

    private func updateColors() {
        trackLayer.backgroundColor = DevTypeTheme.contrastOverlay(0.14).cgColor
        fillLayer.backgroundColor = DevTypeTheme.accent.cgColor
    }

    private func updateFillFrame() {
        CATransaction.begin()
        CATransaction.setDisableActions(DevTypeAccessibility.reduceMotion)
        let width = bounds.width * CGFloat(fraction)
        fillLayer.frame = NSRect(x: 0, y: 0, width: width, height: bounds.height)
        CATransaction.commit()
    }
}

/// Compact non-activating floating HUD anchored near the menu bar that displays
/// active foreground operations from `AsyncOperationCenter` with live progress
/// and cancellation controls.
@MainActor
final class ActivityStatusHUDPanel: NSPanel, ThemeReactive {
    static let shared = ActivityStatusHUDPanel()

    override var canBecomeKey: Bool { isExplicitFocusActive }
    override var canBecomeMain: Bool { false }

    private static let panelWidth: CGFloat = 320

    private let operationCenter: AsyncOperationCenter
    private let loc: LocalizationManager
    private let feedbackCoordinator: ExpansionFeedbackCoordinator
    private let frontmostApplicationProvider: () -> NSRunningApplication?
    private let appActivator: (NSRunningApplication) -> Void
    private let accessibilityCoordinator = FloatingPanelAccessibilityCoordinator()
    private var observerToken: UUID?
    private var escapeKeyMonitor: Any?
    private var lastAnnouncedOperationIDs: Set<UUID> = []
    private var isExplicitFocusActive = false
    private var priorFrontmostApplication: NSRunningApplication?

    /// Exposes the underlying `WindowFocusManager` for reactive loop and teardown verification.
    var focusManagerForTesting: WindowFocusManager {
        accessibilityCoordinator.focusManager
    }

    /// Ordered `Cancel` buttons currently linked into the HUD's keyboard focus loop.
    var focusableCancelButtonsForTesting: [NSButton] {
        renderedOperationIDOrder.compactMap { rowViewsByID[$0]?.currentCancelButton }
    }

    /// Exposed for unit tests to verify the Escape monitor is active only while
    /// cancellable operations are rendered in the HUD.
    var hasActiveEscapeKeyMonitorForTesting: Bool {
        escapeKeyMonitor != nil
    }

    /// The HUD's frame and screen while visibly displaying active operations, or `nil` otherwise.
    var visibleFrameOnScreen: (frame: NSRect, screen: NSScreen)? {
        guard isVisible, !renderedOperations.isEmpty, let screen else { return nil }
        return (frame, screen)
    }

    /// Returns the frame of a visibly active `ActivityStatusHUDPanel` on `screen`, or `nil`
    /// when hidden or positioned on another display.
    static func visibleFrame(on screen: NSScreen) -> NSRect? {
        guard let app = NSApp else { return nil }
        for window in app.windows {
            guard let hud = window as? ActivityStatusHUDPanel,
                  let visible = hud.visibleFrameOnScreen,
                  visible.screen == screen else {
                continue
            }
            return visible.frame
        }
        return nil
    }

    private let surfaceContainer: AdaptivePanelContainer
    private let headerTitleLabel: NSTextField
    private let headerCountLabel: NSTextField
    private let rowsStack = NSStackView()
    private var rowViewsByID: [UUID: OperationRowView] = [:]
    private var dividerViews: [NSView] = []
    private var renderedOperationIDOrder: [UUID] = []
    private(set) var renderedOperations: [AsyncOperation] = []

    convenience init() {
        self.init(operationCenter: .shared, loc: .shared, feedbackCoordinator: .shared)
    }

    init(
        operationCenter: AsyncOperationCenter,
        loc: LocalizationManager = .shared,
        feedbackCoordinator: ExpansionFeedbackCoordinator = .shared,
        frontmostApplicationProvider: @escaping () -> NSRunningApplication? = {
            NSWorkspace.shared.frontmostApplication
        },
        appActivator: @escaping (NSRunningApplication) -> Void = { app in
            _ = app.activate(options: [])
        }
    ) {
        self.operationCenter = operationCenter
        self.loc = loc
        self.feedbackCoordinator = feedbackCoordinator
        self.frontmostApplicationProvider = frontmostApplicationProvider
        self.appActivator = appActivator
        self.surfaceContainer = AdaptivePanelContainer(
            cornerRadius: DevTypeTheme.Radius.card,
            material: .hudWindow,
            blendingMode: .behindWindow
        )
        self.headerTitleLabel = DevTypeTheme.makeLabel(
            loc.s("activity.ops.header"),
            style: .callout,
            weight: .semibold,
            color: DevTypeTheme.textPrimary
        )
        self.headerCountLabel = DevTypeTheme.makeLabel(
            "",
            style: .micro,
            weight: .medium,
            family: .monospacedDigit,
            color: DevTypeTheme.textSecondary
        )

        super.init(
            contentRect: NSRect(x: 0, y: 0, width: Self.panelWidth, height: 92),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        DevTypeTheme.styleFloatingPanel(self)
        level = .statusBar
        ignoresMouseEvents = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        isMovableByWindowBackground = false

        setAccessibilityTitle(loc.s("ax.activity.hud.title"))
        setAccessibilityLabel(loc.s("ax.activity.hud.title"))

        setupLayout()
        accessibilityCoordinator.onActiveViewsDidChange = { [weak self] active in
            guard let self, active.isEmpty, self.isExplicitFocusActive else { return }
            self.releaseKeyFocusAndRestorePriorApp()
        }
        ThemeEngine.shared.register(self, applyImmediately: false)
        observerToken = operationCenter.addObserver(deliverInitial: true) { [weak self] operations in
            self?.apply(operations: operations)
        }
    }

    deinit {
        accessibilityCoordinator.detach()
        if let escapeKeyMonitor {
            NSEvent.removeMonitor(escapeKeyMonitor)
        }
        if let observerToken {
            operationCenter.removeObserver(observerToken)
        }
    }

    func applyTheme(_ snapshot: ThemeSnapshot) {
        headerTitleLabel.textColor = DevTypeTheme.textPrimary
        headerCountLabel.textColor = DevTypeTheme.textSecondary
        for rowView in rowViewsByID.values {
            rowView.applyTheme()
        }
    }

    /// Ensures the shared singleton is initialized and observing `AsyncOperationCenter`.
    static func bindShared() {
        _ = shared
    }

    private func setupLayout() {
        surfaceContainer.translatesAutoresizingMaskIntoConstraints = false
        let surfaceHost = surfaceContainer.contentView

        let headerRow = NSStackView(views: [headerTitleLabel, NSView(), headerCountLabel])
        headerRow.orientation = .horizontal
        headerRow.alignment = .centerY
        headerRow.spacing = 8
        headerRow.translatesAutoresizingMaskIntoConstraints = false
        headerTitleLabel.setContentHuggingPriority(.required, for: .horizontal)
        headerCountLabel.setContentHuggingPriority(.required, for: .horizontal)

        let headerDivider = DevTypeTheme.makeHairline()

        rowsStack.orientation = .vertical
        rowsStack.alignment = .leading
        rowsStack.spacing = 0
        rowsStack.translatesAutoresizingMaskIntoConstraints = false

        let rootStack = NSStackView(views: [headerRow, headerDivider, rowsStack])
        rootStack.orientation = .vertical
        rootStack.alignment = .leading
        rootStack.spacing = 0
        rootStack.translatesAutoresizingMaskIntoConstraints = false
        rootStack.setCustomSpacing(8, after: headerRow)

        surfaceHost.addSubview(rootStack)
        contentView = surfaceContainer

        NSLayoutConstraint.activate([
            surfaceContainer.widthAnchor.constraint(equalToConstant: Self.panelWidth),

            rootStack.topAnchor.constraint(equalTo: surfaceHost.topAnchor, constant: 10),
            rootStack.leadingAnchor.constraint(equalTo: surfaceHost.leadingAnchor),
            rootStack.trailingAnchor.constraint(equalTo: surfaceHost.trailingAnchor),
            rootStack.bottomAnchor.constraint(equalTo: surfaceHost.bottomAnchor),

            headerRow.leadingAnchor.constraint(equalTo: rootStack.leadingAnchor, constant: 14),
            headerRow.trailingAnchor.constraint(equalTo: rootStack.trailingAnchor, constant: -14),
            headerDivider.widthAnchor.constraint(equalTo: rootStack.widthAnchor),
            rowsStack.widthAnchor.constraint(equalTo: rootStack.widthAnchor)
        ])
    }

    private func apply(operations: [AsyncOperation]) {
        let previousForeground = renderedOperations
        let foreground = operations.filter(\.showsInFloatingHUD)
        renderedOperations = foreground

        let currentIDs = Set(foreground.map(\.id))
        let newlyAdded = foreground.filter { !lastAnnouncedOperationIDs.contains($0.id) }
        lastAnnouncedOperationIDs = currentIDs
        for op in newlyAdded {
            let announcement = [op.title, op.detail]
                .compactMap { $0 }
                .filter { !$0.isEmpty }
                .joined(separator: ". ")
            feedbackCoordinator.announceHUDTaskStarted(announcement)
        }

        for previousOp in previousForeground where !currentIDs.contains(previousOp.id) {
            if operationCenter.terminalOutcome(for: previousOp.id) == .completed {
                feedbackCoordinator.announceHUDTaskCompleted(
                    loc.s("activity.ops.completed", previousOp.title)
                )
            }
        }

        guard !foreground.isEmpty else {
            clearRows()
            updateKeyViewLoop()
            hidePanel()
            return
        }

        headerTitleLabel.stringValue = loc.s("activity.ops.header")
        headerCountLabel.stringValue = loc.s("activity.ops.runningCount", foreground.count)
        syncRows(for: foreground)
        updateKeyViewLoop()
        showPanel()
        updateEscapeKeyMonitor()
    }

    private func clearRows() {
        for subview in rowsStack.arrangedSubviews {
            rowsStack.removeArrangedSubview(subview)
            subview.removeFromSuperview()
        }
        rowViewsByID.removeAll()
        dividerViews.removeAll()
        renderedOperationIDOrder.removeAll()
    }

    private func syncRows(for operations: [AsyncOperation]) {
        let newIDOrder = operations.map(\.id)
        let activeIDs = Set(newIDOrder)

        // Remove rows for operations that are no longer active.
        let removedIDs = rowViewsByID.keys.filter { !activeIDs.contains($0) }
        for id in removedIDs {
            if let rowView = rowViewsByID.removeValue(forKey: id) {
                rowsStack.removeArrangedSubview(rowView)
                rowView.removeFromSuperview()
            }
        }

        if newIDOrder == renderedOperationIDOrder {
            // Fast path: same operations in the same order — update every row in place.
            for op in operations {
                rowViewsByID[op.id]?.update(operation: op, loc: loc)
            }
        } else {
            // Structural change (added, removed, or reordered): rebuild dividers while
            // retaining surviving OperationRowView instances in place.
            for divider in dividerViews {
                rowsStack.removeArrangedSubview(divider)
                divider.removeFromSuperview()
            }
            dividerViews.removeAll()

            for (index, op) in operations.enumerated() {
                if index > 0 {
                    let divider = DevTypeTheme.makeHairline()
                    let dividerIndex = index * 2 - 1
                    rowsStack.insertArrangedSubview(divider, at: dividerIndex)
                    divider.widthAnchor.constraint(equalTo: rowsStack.widthAnchor).isActive = true
                    dividerViews.append(divider)
                }

                let rowView: OperationRowView
                let isNewRow: Bool
                if let existing = rowViewsByID[op.id] {
                    rowView = existing
                    isNewRow = false
                } else {
                    rowView = OperationRowView(
                        operation: op,
                        loc: loc,
                        cancelTarget: self,
                        cancelAction: #selector(cancelOperationTapped(_:))
                    )
                    rowViewsByID[op.id] = rowView
                    isNewRow = true
                }

                let targetIndex = index * 2
                if isNewRow {
                    rowsStack.insertArrangedSubview(rowView, at: targetIndex)
                    rowView.widthAnchor.constraint(equalTo: rowsStack.widthAnchor).isActive = true
                } else if rowsStack.arrangedSubviews.firstIndex(of: rowView) != targetIndex {
                    rowsStack.removeArrangedSubview(rowView)
                    rowsStack.insertArrangedSubview(rowView, at: targetIndex)
                }

                // Update labels, controls, and progressBar.fraction AFTER attachment to rowsStack
                // so `.valueChanged` notifications post on a live view.
                rowView.update(operation: op, loc: loc)
            }
            renderedOperationIDOrder = newIDOrder
        }

        surfaceContainer.layoutSubtreeIfNeeded()
        let fittingHeight = max(72, surfaceContainer.fittingSize.height)
        setContentSize(NSSize(width: Self.panelWidth, height: fittingHeight))
        positionNearMenuBar()
        ToastPanel.repositionIfVisible()
    }

    private final class OperationRowView: NSView {
        private let topRow = NSStackView()
        private let textStack = NSStackView()
        private let rowStack = NSStackView()
        private let titleLabel: NSTextField
        private var detailLabel: NSTextField?
        private var spinner: NSProgressIndicator?
        private var cancelButton: NSButton?
        private var progressBar: AsyncProgressBarView?
        private weak var cancelTarget: AnyObject?
        private let cancelAction: Selector

        var currentCancelButton: NSButton? { cancelButton }

        init(
            operation: AsyncOperation,
            loc: LocalizationManager,
            cancelTarget: AnyObject,
            cancelAction: Selector
        ) {
            self.cancelTarget = cancelTarget
            self.cancelAction = cancelAction
            self.titleLabel = DevTypeTheme.makeLabel(
                operation.title,
                style: .footnote,
                weight: .medium,
                color: DevTypeTheme.textPrimary
            )
            super.init(frame: .zero)
            translatesAutoresizingMaskIntoConstraints = false

            topRow.orientation = .horizontal
            topRow.alignment = .centerY
            topRow.spacing = 8
            topRow.translatesAutoresizingMaskIntoConstraints = false

            titleLabel.lineBreakMode = .byTruncatingTail
            titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

            textStack.orientation = .vertical
            textStack.alignment = .leading
            textStack.spacing = 2
            textStack.translatesAutoresizingMaskIntoConstraints = false
            textStack.addArrangedSubview(titleLabel)
            topRow.addArrangedSubview(textStack)

            let spacer = NSView()
            spacer.setContentHuggingPriority(.init(1), for: .horizontal)
            spacer.setContentCompressionResistancePriority(.init(1), for: .horizontal)
            topRow.addArrangedSubview(spacer)

            rowStack.orientation = .vertical
            rowStack.alignment = .leading
            rowStack.spacing = 7
            rowStack.translatesAutoresizingMaskIntoConstraints = false
            rowStack.addArrangedSubview(topRow)

            addSubview(rowStack)
            NSLayoutConstraint.activate([
                rowStack.topAnchor.constraint(equalTo: topAnchor, constant: 10),
                rowStack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
                rowStack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
                rowStack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -10),
                topRow.widthAnchor.constraint(equalTo: rowStack.widthAnchor)
            ])

            configureControls(for: operation, loc: loc, applyProgressFraction: false)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        func update(operation: AsyncOperation, loc: LocalizationManager) {
            configureControls(for: operation, loc: loc, applyProgressFraction: true)
        }

        func applyTheme() {
            titleLabel.textColor = DevTypeTheme.textPrimary
            detailLabel?.textColor = DevTypeTheme.textSecondary
        }

        private func configureControls(
            for operation: AsyncOperation,
            loc: LocalizationManager,
            applyProgressFraction: Bool
        ) {
            titleLabel.stringValue = operation.title

            if let detail = operation.detail, !detail.isEmpty {
                if let existingDetail = detailLabel {
                    existingDetail.stringValue = detail
                } else {
                    let label = DevTypeTheme.makeLabel(
                        detail,
                        style: .micro,
                        weight: .regular,
                        family: .monospacedDigit,
                        color: DevTypeTheme.textSecondary
                    )
                    label.lineBreakMode = .byTruncatingTail
                    label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
                    textStack.addArrangedSubview(label)
                    detailLabel = label
                }
            } else if let existingDetail = detailLabel {
                textStack.removeArrangedSubview(existingDetail)
                existingDetail.removeFromSuperview()
                detailLabel = nil
            }

            if operation.isCancellable {
                if let existingCancel = cancelButton {
                    existingCancel.title = loc.s("common.cancel")
                    existingCancel.setAccessibilityLabel(loc.s("ax.activity.cancel", operation.title))
                } else {
                    let button = DevTypeTheme.makeButton(
                        title: loc.s("common.cancel"),
                        target: cancelTarget,
                        action: cancelAction,
                        style: .caption2
                    )
                    button.bezelStyle = .rounded
                    button.controlSize = .small
                    button.identifier = NSUserInterfaceItemIdentifier(operation.id.uuidString)
                    button.setAccessibilityLabel(loc.s("ax.activity.cancel", operation.title))
                    button.setContentHuggingPriority(.required, for: .horizontal)
                    button.setContentCompressionResistancePriority(.required, for: .horizontal)
                    topRow.addArrangedSubview(button)
                    cancelButton = button
                }
            } else if let existingCancel = cancelButton {
                topRow.removeArrangedSubview(existingCancel)
                existingCancel.removeFromSuperview()
                cancelButton = nil
            }

            if let fraction = operation.progress.clampedFraction {
                if let existingSpinner = spinner {
                    existingSpinner.stopAnimation(nil)
                    topRow.removeArrangedSubview(existingSpinner)
                    existingSpinner.removeFromSuperview()
                    spinner = nil
                }
                let bar: AsyncProgressBarView
                if let existingBar = progressBar {
                    bar = existingBar
                } else {
                    // Thin non-text progress track: the fixed 5pt height is the one ThemeEngineTests'
                    // unscaled-height contract allowlists for `progressBar`.
                    let progressBar = AsyncProgressBarView()
                    rowStack.addArrangedSubview(progressBar)
                    progressBar.widthAnchor.constraint(equalTo: rowStack.widthAnchor).isActive = true
                    progressBar.heightAnchor.constraint(equalToConstant: 5).isActive = true
                    self.progressBar = progressBar
                    bar = progressBar
                }
                bar.setAccessibilityLabel(operation.title)
                if applyProgressFraction {
                    bar.fraction = fraction
                }
            } else {
                if let existingBar = progressBar {
                    rowStack.removeArrangedSubview(existingBar)
                    existingBar.removeFromSuperview()
                    progressBar = nil
                }
                let activeSpinner: NSProgressIndicator
                if let existingSpinner = spinner {
                    activeSpinner = existingSpinner
                } else {
                    let createdSpinner = NSProgressIndicator()
                    createdSpinner.style = .spinning
                    createdSpinner.controlSize = .small
                    createdSpinner.isIndeterminate = true
                    createdSpinner.translatesAutoresizingMaskIntoConstraints = false
                    topRow.insertArrangedSubview(createdSpinner, at: 0)
                    spinner = createdSpinner
                    activeSpinner = createdSpinner
                }
                activeSpinner.setAccessibilityLabel(operation.title)
                if DevTypeAccessibility.reduceMotion {
                    activeSpinner.stopAnimation(nil)
                } else {
                    activeSpinner.startAnimation(nil)
                }
            }
        }
    }

    @objc private func cancelOperationTapped(_ sender: NSButton) {
        guard let raw = sender.identifier?.rawValue,
              let id = UUID(uuidString: raw) else { return }
        operationCenter.cancel(id: id)
    }

    // MARK: - Opt-in Keyboard Focus & Key-View Loop

    /// Explicitly focuses the Activity HUD for keyboard Tab traversal across rendered
    /// `Cancel` buttons without activating DevType. Returns `false` when hidden or when
    /// no cancellable controls are available.
    @discardableResult
    func focusForKeyboardInteraction() -> Bool {
        guard isVisible else { return false }
        let buttons = updateKeyViewLoop()
        guard !buttons.isEmpty else { return false }
        capturePriorFrontmostApplicationIfNeeded()
        isExplicitFocusActive = true
        WindowOrdering.logCaught(DTOrderFrontRegardlessCatchingException(self), context: "ActivityStatusHUD.focus")
        WindowOrdering.logCaught(DTMakeKeyCatchingException(self), context: "ActivityStatusHUD.focus")
        if let initial = initialFirstResponder {
            makeFirstResponder(initial)
        }
        return true
    }

    override func becomeKey() {
        capturePriorFrontmostApplicationIfNeeded()
        super.becomeKey()
        _ = updateKeyViewLoop()
        if firstResponder == nil || firstResponder === self, let initial = initialFirstResponder {
            makeFirstResponder(initial)
        }
    }

    override func resignKey() {
        super.resignKey()
        isExplicitFocusActive = false
        if let frontmost = frontmostApplicationProvider(),
           frontmost.processIdentifier != ProcessInfo.processInfo.processIdentifier {
            priorFrontmostApplication = nil
        }
    }

    override func cancelOperation(_ sender: Any?) {
        if let cancellable = renderedOperations.first(where: \.isCancellable) {
            operationCenter.cancel(id: cancellable.id)
            return
        }
        releaseKeyFocusAndRestorePriorApp()
    }

    override func close() {
        isExplicitFocusActive = false
        accessibilityCoordinator.detach()
        super.close()
        restorePriorFrontmostApplication()
    }

    @discardableResult
    private func updateKeyViewLoop() -> [NSView] {
        accessibilityCoordinator.updateKeyViewLoop(
            in: self,
            rootView: contentView,
            preferredInitialFirstResponder: { [weak self] in
                self?.focusableCancelButtonsForTesting.first
            },
            allowAsyncFocusHandoff: { false },
            sectionsProvider: { [weak self] in
                [self?.focusableCancelButtonsForTesting ?? []]
            }
        )
    }

    private func capturePriorFrontmostApplicationIfNeeded() {
        guard priorFrontmostApplication == nil else { return }
        let frontmost = frontmostApplicationProvider()
        if let frontmost, frontmost.processIdentifier != ProcessInfo.processInfo.processIdentifier {
            priorFrontmostApplication = frontmost
        }
    }

    /// Gives up the opt-in keyboard focus. Calling `resignKey()` directly only runs the
    /// notification override and leaves the panel key, so keystrokes would keep landing in the
    /// HUD. Ordering the panel out is what actually moves key status away; a panel that is
    /// still showing operations is ordered straight back in front without becoming key.
    private func releaseKeyFocusAndRestorePriorApp() {
        isExplicitFocusActive = false
        if isKeyWindow {
            let wasVisible = isVisible
            orderOut(nil)
            if wasVisible {
                WindowOrdering.logCaught(
                    DTOrderFrontRegardlessCatchingException(self),
                    context: "ActivityStatusHUD.releaseFocus"
                )
            }
        }
        restorePriorFrontmostApplication()
    }

    private func restorePriorFrontmostApplication() {
        guard let prior = priorFrontmostApplication else { return }
        priorFrontmostApplication = nil
        guard let frontmost = frontmostApplicationProvider(),
              frontmost.processIdentifier == ProcessInfo.processInfo.processIdentifier,
              prior.processIdentifier != frontmost.processIdentifier else { return }
        appActivator(prior)
    }

    /// The HUD never becomes key, so its local Escape monitor sees Escape aimed at DevType's own
    /// windows too. It may take Escape only when no other DevType window is key; otherwise
    /// Escape belongs to that window (closing a sheet, cancelling an edit) and must not also
    /// cancel a background operation.
    static func mayConsumeEscape(keyWindow: NSWindow?) -> Bool {
        guard let keyWindow else { return true }
        return keyWindow is ActivityStatusHUDPanel
    }

    private static func isPlainEscapeKey(_ event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
        return event.keyCode == 53 && flags.isEmpty
    }

    /// Handles a `.keyDown` event for Escape cancellation without making the HUD key.
    /// Returns `true` when Escape cancelled the topmost cancellable operation.
    @discardableResult
    func handleKeyDownEvent(_ event: NSEvent) -> Bool {
        guard Self.isPlainEscapeKey(event),
              let cancellable = renderedOperations.first(where: \.isCancellable) else {
            return false
        }
        operationCenter.cancel(id: cancellable.id)
        return true
    }

    private func updateEscapeKeyMonitor() {
        guard renderedOperations.contains(where: \.isCancellable) else {
            removeEscapeKeyMonitor()
            return
        }
        guard escapeKeyMonitor == nil else { return }
        escapeKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self,
                  Self.isPlainEscapeKey(event),
                  Self.mayConsumeEscape(keyWindow: NSApp.keyWindow),
                  let cancellable = self.renderedOperations.first(where: \.isCancellable) else {
                return event
            }
            DispatchQueue.main.async { [weak self] in
                self?.operationCenter.cancel(id: cancellable.id)
            }
            return nil
        }
    }

    private func removeEscapeKeyMonitor() {
        if let escapeKeyMonitor {
            NSEvent.removeMonitor(escapeKeyMonitor)
            self.escapeKeyMonitor = nil
        }
    }

    private func positionNearMenuBar() {
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) }
            ?? NSScreen.main
            ?? NSScreen.screens.first
        guard let frame = screen?.visibleFrame else { return }
        let size = self.frame.size
        setFrameOrigin(
            NSPoint(
                x: frame.maxX - size.width - 16,
                y: frame.maxY - size.height - 12
            )
        )
    }

    private func showPanel() {
        positionNearMenuBar()
        if !isVisible {
            if DevTypeAccessibility.reduceMotion {
                alphaValue = 1
                WindowOrdering.logCaught(
                    DTOrderFrontRegardlessCatchingException(self),
                    context: "ActivityStatusHUD"
                )
            } else {
                alphaValue = 0
                WindowOrdering.logCaught(
                    DTOrderFrontRegardlessCatchingException(self),
                    context: "ActivityStatusHUD"
                )
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = 0.14
                    self.animator().alphaValue = 1
                }
            }
        } else {
            alphaValue = 1
            WindowOrdering.logCaught(
                DTOrderFrontRegardlessCatchingException(self),
                context: "ActivityStatusHUD"
            )
        }
        ToastPanel.repositionIfVisible()
    }

    private func hidePanel() {
        removeEscapeKeyMonitor()
        accessibilityCoordinator.detach()
        if isExplicitFocusActive {
            releaseKeyFocusAndRestorePriorApp()
        }
        guard isVisible else { return }
        if DevTypeAccessibility.reduceMotion {
            orderOut(nil)
            alphaValue = 1
            ToastPanel.repositionIfVisible()
            return
        }
        ToastPanel.repositionIfVisible()
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.12
            self.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.renderedOperations.isEmpty else {
                    self?.alphaValue = 1
                    return
                }
                self.orderOut(nil)
                self.alphaValue = 1
                ToastPanel.repositionIfVisible()
            }
        })
    }
}
