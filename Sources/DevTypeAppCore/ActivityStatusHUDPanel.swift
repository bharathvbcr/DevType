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

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    private static let panelWidth: CGFloat = 320

    private let operationCenter: AsyncOperationCenter
    private let loc: LocalizationManager
    private var observerToken: UUID?
    private var escapeKeyMonitor: Any?
    private var lastAnnouncedOperationIDs: Set<UUID> = []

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
    private(set) var renderedOperations: [AsyncOperation] = []

    convenience init() {
        self.init(operationCenter: .shared, loc: .shared)
    }

    init(
        operationCenter: AsyncOperationCenter,
        loc: LocalizationManager = .shared
    ) {
        self.operationCenter = operationCenter
        self.loc = loc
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
        ThemeEngine.shared.register(self, applyImmediately: false)
        observerToken = operationCenter.addObserver(deliverInitial: true) { [weak self] operations in
            self?.apply(operations: operations)
        }
    }

    deinit {
        if let escapeKeyMonitor {
            NSEvent.removeMonitor(escapeKeyMonitor)
        }
        if let observerToken {
            operationCenter.removeObserver(observerToken)
        }
    }

    func applyTheme(_ snapshot: ThemeSnapshot) {
        if !renderedOperations.isEmpty {
            rebuildRows(for: renderedOperations)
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
            DevTypeAccessibility.announce(announcement)
        }

        guard !foreground.isEmpty else {
            hidePanel()
            return
        }

        headerTitleLabel.stringValue = loc.s("activity.ops.header")
        headerCountLabel.stringValue = loc.s("activity.ops.runningCount", foreground.count)
        rebuildRows(for: foreground)
        showPanel()
        updateEscapeKeyMonitor()
    }

    private func rebuildRows(for operations: [AsyncOperation]) {
        for subview in rowsStack.arrangedSubviews {
            rowsStack.removeArrangedSubview(subview)
            subview.removeFromSuperview()
        }

        for (index, op) in operations.enumerated() {
            let row = makeRowView(for: op)
            rowsStack.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: rowsStack.widthAnchor).isActive = true

            if index < operations.count - 1 {
                let divider = DevTypeTheme.makeHairline()
                rowsStack.addArrangedSubview(divider)
                divider.widthAnchor.constraint(equalTo: rowsStack.widthAnchor).isActive = true
            }
        }

        surfaceContainer.layoutSubtreeIfNeeded()
        let fittingHeight = max(72, surfaceContainer.fittingSize.height)
        setContentSize(NSSize(width: Self.panelWidth, height: fittingHeight))
        positionNearMenuBar()
        ToastPanel.repositionIfVisible()
    }

    private func makeRowView(for operation: AsyncOperation) -> NSView {
        let container = NSView()
        container.translatesAutoresizingMaskIntoConstraints = false

        let topRow = NSStackView()
        topRow.orientation = .horizontal
        topRow.alignment = .centerY
        topRow.spacing = 8
        topRow.translatesAutoresizingMaskIntoConstraints = false

        if operation.progress == .indeterminate {
            let spinner = NSProgressIndicator()
            spinner.style = .spinning
            spinner.controlSize = .small
            spinner.isIndeterminate = true
            spinner.translatesAutoresizingMaskIntoConstraints = false
            if !DevTypeAccessibility.reduceMotion {
                spinner.startAnimation(nil)
            }
            topRow.addArrangedSubview(spinner)
        }

        let titleLabel = DevTypeTheme.makeLabel(
            operation.title,
            style: .footnote,
            weight: .medium,
            color: DevTypeTheme.textPrimary
        )
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let textStack = NSStackView(views: [titleLabel])
        textStack.orientation = .vertical
        textStack.alignment = .leading
        textStack.spacing = 2
        textStack.translatesAutoresizingMaskIntoConstraints = false

        if let detail = operation.detail, !detail.isEmpty {
            let detailLabel = DevTypeTheme.makeLabel(
                detail,
                style: .micro,
                weight: .regular,
                family: .monospacedDigit,
                color: DevTypeTheme.textSecondary
            )
            detailLabel.lineBreakMode = .byTruncatingTail
            detailLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            textStack.addArrangedSubview(detailLabel)
        }
        topRow.addArrangedSubview(textStack)

        let spacer = NSView()
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        spacer.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        topRow.addArrangedSubview(spacer)

        if operation.isCancellable {
            let cancelButton = DevTypeTheme.makeButton(
                title: loc.s("common.cancel"),
                target: self,
                action: #selector(cancelOperationTapped(_:)),
                style: .caption2
            )
            cancelButton.bezelStyle = .rounded
            cancelButton.controlSize = .small
            cancelButton.identifier = NSUserInterfaceItemIdentifier(operation.id.uuidString)
            cancelButton.setAccessibilityLabel(loc.s("ax.activity.cancel", operation.title))
            cancelButton.setContentHuggingPriority(.required, for: .horizontal)
            cancelButton.setContentCompressionResistancePriority(.required, for: .horizontal)
            topRow.addArrangedSubview(cancelButton)
        }

        let rowStack = NSStackView(views: [topRow])
        rowStack.orientation = .vertical
        rowStack.alignment = .leading
        rowStack.spacing = 7
        rowStack.translatesAutoresizingMaskIntoConstraints = false

        if let fraction = operation.progress.clampedFraction {
            let progressBar = AsyncProgressBarView()
            progressBar.fraction = fraction
            rowStack.addArrangedSubview(progressBar)
            progressBar.widthAnchor.constraint(equalTo: rowStack.widthAnchor).isActive = true
            progressBar.heightAnchor.constraint(equalToConstant: 5).isActive = true
        }

        container.addSubview(rowStack)
        NSLayoutConstraint.activate([
            rowStack.topAnchor.constraint(equalTo: container.topAnchor, constant: 10),
            rowStack.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 14),
            rowStack.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -14),
            rowStack.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -10),
            topRow.widthAnchor.constraint(equalTo: rowStack.widthAnchor)
        ])
        return container
    }

    @objc private func cancelOperationTapped(_ sender: NSButton) {
        guard let raw = sender.identifier?.rawValue,
              let id = UUID(uuidString: raw) else { return }
        operationCenter.cancel(id: id)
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
