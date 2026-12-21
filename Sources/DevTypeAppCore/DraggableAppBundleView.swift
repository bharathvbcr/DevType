import AppKit

/// Draggable app bundle tile that starts an `NSDraggingSession` carrying `bundleURL`
/// as a file URL pasteboard item so macOS System Settings privacy lists accept it.
final class DraggableAppBundleView: NSView, NSDraggingSource {
    private static let iconSize: CGFloat = 56
    private static let dragThreshold: CGFloat = 3

    let bundleURL: URL

    var isDraggingEnabled: Bool {
        didSet {
            applyEnabledState()
        }
    }

    var onDragStarted: ((URL) -> Void)?
    var onDragEnded: ((URL, NSDragOperation) -> Void)?
    var onActivate: ((URL) -> Void)?
    var onCopyPath: ((URL) -> Void)?

    private let focusRing = DevTypeFocusRing()
    private let tileSurface: ThemedSurfaceView
    private let iconImageView = NSImageView()
    private let gripBadge: DragGripBadgeView
    private let nameLabel: NSTextField

    private var revealActionTitle = "Reveal in Finder"
    private var copyPathActionTitle = "Copy App Path"
    private var mouseDownPoint: NSPoint?
    private var didStartDragForCurrentPress = false

    var isShowingFocusRing: Bool { focusRing.shouldDraw(for: self) }

    init(
        bundleURL: URL = Bundle.main.bundleURL,
        isDraggingEnabled: Bool = true
    ) {
        self.bundleURL = bundleURL
        self.isDraggingEnabled = isDraggingEnabled
        self.tileSurface = ThemedSurfaceView(
            background: { DevTypeTheme.subtleControlFill },
            border: { DevTypeTheme.subtleControlBorder },
            borderWidth: 1,
            cornerRadius: 12,
            masksToBounds: true,
            observesDisplayOptions: true
        )
        self.gripBadge = DragGripBadgeView()
        let displayName = bundleURL.lastPathComponent.isEmpty
            ? "DevType.app"
            : bundleURL.lastPathComponent
        self.nameLabel = DevTypeTheme.makeLabel(
            displayName,
            style: .caption2,
            weight: .medium,
            color: DevTypeTheme.textPrimary
        )
        super.init(frame: .zero)
        setupView()
        applyEnabledState()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var mouseDownCanMoveWindow: Bool { false }

    override var acceptsFirstResponder: Bool { isDraggingEnabled }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        focusRing.attach(to: self)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func becomeFirstResponder() -> Bool {
        guard acceptsFirstResponder else { return false }
        let accepted = super.becomeFirstResponder()
        if accepted {
            focusRing.didBecomeFirstResponder(in: self)
        }
        return accepted
    }

    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned {
            focusRing.didResignFirstResponder(in: self)
        }
        return resigned
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        DevTypeTheme.drawFocusRing(for: self, cornerRadius: 12, policy: focusRing)
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        if isDraggingEnabled {
            addCursorRect(bounds, cursor: .openHand)
        }
    }

    override func keyDown(with event: NSEvent) {
        if ModalSheetKeyboardPolicy.isActivationKey(event), performNonDragActivation() {
            return
        }
        super.keyDown(with: event)
    }

    func updateAccessibility(
        label: String,
        help: String,
        revealActionTitle: String? = nil,
        copyPathActionTitle: String? = nil
    ) {
        if let revealActionTitle {
            self.revealActionTitle = revealActionTitle
        }
        if let copyPathActionTitle {
            self.copyPathActionTitle = copyPathActionTitle
        }
        dtApplyAccessibility(
            role: .button,
            label: label,
            value: nameLabel.stringValue,
            help: help
        )
    }

    override func accessibilityPerformPress() -> Bool {
        performNonDragActivation()
    }

    override func accessibilityCustomActions() -> [NSAccessibilityCustomAction]? {
        var actions: [NSAccessibilityCustomAction] = []
        if let onActivate {
            actions.append(
                NSAccessibilityCustomAction(name: revealActionTitle) { [weak self] in
                    guard let self else { return false }
                    onActivate(self.bundleURL)
                    return true
                }
            )
        }
        if let onCopyPath {
            actions.append(
                NSAccessibilityCustomAction(name: copyPathActionTitle) { [weak self] in
                    guard let self else { return false }
                    onCopyPath(self.bundleURL)
                    return true
                }
            )
        }
        return actions.isEmpty ? nil : actions
    }

    @discardableResult
    private func performNonDragActivation() -> Bool {
        guard let onActivate else { return false }
        onActivate(bundleURL)
        return true
    }

    /// Builds the `NSDraggingItem` carrying `bundleURL` as a file URL pasteboard writer.
    func makeDraggingItem() -> NSDraggingItem {
        let item = NSDraggingItem(pasteboardWriter: bundleURL as NSURL)
        let dragImage = iconImageView.image ?? NSApplication.shared.applicationIconImage
        let centeredIconFrame = NSRect(
            x: (bounds.width - Self.iconSize) / 2,
            y: (bounds.height - Self.iconSize) / 2,
            width: Self.iconSize,
            height: Self.iconSize
        )
        let convertedIconFrame = iconImageView.superview != nil
            ? convert(iconImageView.bounds, from: iconImageView)
            : centeredIconFrame
        // AppKit raises NSRangeException for a zero-size dragging frame, which is what the
        // converted icon bounds are before the tile has been laid out.
        let iconFrame = convertedIconFrame.isEmpty ? centeredIconFrame : convertedIconFrame
        item.setDraggingFrame(iconFrame, contents: dragImage)
        return item
    }

    // MARK: - Mouse & Dragging

    override func mouseDown(with event: NSEvent) {
        mouseDownPoint = convert(event.locationInWindow, from: nil)
        didStartDragForCurrentPress = false
        if isDraggingEnabled {
            tileSurface.alphaValue = 0.85
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard isDraggingEnabled, !didStartDragForCurrentPress else { return }
        let currentPoint = convert(event.locationInWindow, from: nil)
        let origin = mouseDownPoint ?? currentPoint
        let distance = hypot(currentPoint.x - origin.x, currentPoint.y - origin.y)
        guard distance >= Self.dragThreshold else { return }

        didStartDragForCurrentPress = true
        tileSurface.alphaValue = 0.65
        let item = makeDraggingItem()
        _ = beginDraggingSession(with: [item], event: event, source: self)
        onDragStarted?(bundleURL)
    }

    override func mouseUp(with event: NSEvent) {
        mouseDownPoint = nil
        didStartDragForCurrentPress = false
        applyEnabledState()
    }

    // MARK: - NSDraggingSource

    func draggingSession(
        _ session: NSDraggingSession,
        sourceOperationMaskFor context: NSDraggingContext
    ) -> NSDragOperation {
        isDraggingEnabled ? [.copy, .link] : []
    }

    func draggingSession(
        _ session: NSDraggingSession,
        endedAt screenPoint: NSPoint,
        operation: NSDragOperation
    ) {
        finishDragSession(operation: operation)
    }

    func finishDragSession(operation: NSDragOperation) {
        mouseDownPoint = nil
        didStartDragForCurrentPress = false
        applyEnabledState()
        onDragEnded?(bundleURL, operation)
    }

    // MARK: - Layout

    private func setupView() {
        translatesAutoresizingMaskIntoConstraints = false
        focusRingType = .none
        tileSurface.translatesAutoresizingMaskIntoConstraints = false
        addSubview(tileSurface)

        let sharedIcon = NSApplication.shared.applicationIconImage
        let appIcon = (sharedIcon?.copy() as? NSImage) ?? sharedIcon
        appIcon?.size = NSSize(width: Self.iconSize, height: Self.iconSize)
        iconImageView.image = appIcon
        iconImageView.imageScaling = .scaleProportionallyUpOrDown
        iconImageView.translatesAutoresizingMaskIntoConstraints = false
        iconImageView.dtSetAccessibilityElement(false)

        gripBadge.translatesAutoresizingMaskIntoConstraints = false
        gripBadge.dtSetAccessibilityElement(false)

        nameLabel.translatesAutoresizingMaskIntoConstraints = false
        nameLabel.alignment = .center
        nameLabel.lineBreakMode = .byTruncatingMiddle
        nameLabel.dtSetAccessibilityElement(false)

        tileSurface.addSubview(iconImageView)
        tileSurface.addSubview(gripBadge)
        tileSurface.addSubview(nameLabel)

        NSLayoutConstraint.activate([
            tileSurface.topAnchor.constraint(equalTo: topAnchor),
            tileSurface.bottomAnchor.constraint(equalTo: bottomAnchor),
            tileSurface.leadingAnchor.constraint(equalTo: leadingAnchor),
            tileSurface.trailingAnchor.constraint(equalTo: trailingAnchor),
            tileSurface.widthAnchor.constraint(greaterThanOrEqualToConstant: 112),

            iconImageView.topAnchor.constraint(equalTo: tileSurface.topAnchor, constant: 12),
            iconImageView.centerXAnchor.constraint(equalTo: tileSurface.centerXAnchor),
            iconImageView.widthAnchor.constraint(equalToConstant: Self.iconSize),
            iconImageView.heightAnchor.constraint(equalToConstant: Self.iconSize),

            gripBadge.topAnchor.constraint(equalTo: tileSurface.topAnchor, constant: 6),
            gripBadge.trailingAnchor.constraint(equalTo: tileSurface.trailingAnchor, constant: -6),
            gripBadge.widthAnchor.constraint(equalToConstant: 18),
            gripBadge.heightAnchor.constraint(equalToConstant: 18),

            nameLabel.topAnchor.constraint(equalTo: iconImageView.bottomAnchor, constant: 6),
            nameLabel.leadingAnchor.constraint(equalTo: tileSurface.leadingAnchor, constant: 10),
            nameLabel.trailingAnchor.constraint(equalTo: tileSurface.trailingAnchor, constant: -10),
            nameLabel.bottomAnchor.constraint(equalTo: tileSurface.bottomAnchor, constant: -10)
        ])
    }

    private func applyEnabledState() {
        tileSurface.alphaValue = isDraggingEnabled ? 1.0 : 0.48
        gripBadge.isHidden = !isDraggingEnabled
        tileSurface.borderColorProvider = isDraggingEnabled
            ? { DevTypeTheme.accent.withAlphaComponent(0.42) }
            : { DevTypeTheme.subtleControlBorder }
        window?.invalidateCursorRects(for: self)
    }
}

/// Subtle 6-dot drag grip badge drawn natively so it renders crisply without OS-specific symbols.
private final class DragGripBadgeView: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 9
        applyAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyAppearance()
        needsDisplay = true
    }

    private func applyAppearance() {
        // swiftlint:disable no_raw_layer_cgcolor
        dtPerformWithEffectiveAppearance {
            layer?.backgroundColor = DevTypeTheme.cardBackgroundSolid.withAlphaComponent(0.90).cgColor
            layer?.borderWidth = 1
            layer?.borderColor = DevTypeTheme.subtleControlBorder.cgColor
        }
        // swiftlint:enable no_raw_layer_cgcolor
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        DevTypeTheme.textSecondary.setFill()
        let dotDiameter: CGFloat = 2.2
        let colSpacing: CGFloat = 4.2
        let rowSpacing: CGFloat = 3.6
        let startX = bounds.midX - colSpacing / 2 - dotDiameter / 2
        let startY = bounds.midY - rowSpacing - dotDiameter / 2
        for col in 0..<2 {
            for row in 0..<3 {
                let rect = NSRect(
                    x: startX + CGFloat(col) * colSpacing,
                    y: startY + CGFloat(row) * rowSpacing,
                    width: dotDiameter,
                    height: dotDiameter
                )
                NSBezierPath(ovalIn: rect).fill()
            }
        }
    }
}
