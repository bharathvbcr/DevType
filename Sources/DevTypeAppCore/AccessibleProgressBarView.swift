import AppKit

/// Shared accessible determinate progress bar used by `AsyncProgressBarView` (HUD, menu bar,
/// preferences, and queue rows) and `InlineSpeechControlBar`.
///
/// Exposes `.progressIndicator` semantics with numeric `0.0` to `1.0` bounds, posts
/// `.valueChanged` notifications on fraction changes, and scales height and border thickness
/// live via `ThemeReactive`.
@MainActor
class AccessibleProgressBarView: NSView, ThemeReactive {
    private let trackLayer = CALayer()
    private let fillLayer = CALayer()

    private let baseHeight: CGFloat
    private let baseBorderWidth: CGFloat
    private let trackColorProvider: () -> NSColor
    private let fillColorProvider: () -> NSColor
    private let borderColorProvider: (() -> NSColor)?

    private(set) var currentTrackHeight: CGFloat
    private(set) var currentBorderWidth: CGFloat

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
        let initialSnapshot = ThemeEngine.shared.snapshot
        self.baseHeight = 5
        self.baseBorderWidth = 0
        self.trackColorProvider = { DevTypeTheme.contrastOverlay(0.14) }
        self.fillColorProvider = { DevTypeTheme.accent }
        self.borderColorProvider = nil
        self.currentTrackHeight = initialSnapshot.scaled(5)
        self.currentBorderWidth = 0
        super.init(frame: frameRect)
        configureLayers()
    }

    init(
        baseHeight: CGFloat,
        baseBorderWidth: CGFloat = 0,
        trackColorProvider: @escaping () -> NSColor = { DevTypeTheme.contrastOverlay(0.14) },
        fillColorProvider: @escaping () -> NSColor = { DevTypeTheme.accent },
        borderColorProvider: (() -> NSColor)? = nil,
        frame frameRect: NSRect = .zero
    ) {
        let initialSnapshot = ThemeEngine.shared.snapshot
        self.baseHeight = baseHeight
        self.baseBorderWidth = baseBorderWidth
        self.trackColorProvider = trackColorProvider
        self.fillColorProvider = fillColorProvider
        self.borderColorProvider = borderColorProvider
        self.currentTrackHeight = initialSnapshot.scaled(baseHeight)
        self.currentBorderWidth = baseBorderWidth > 0 ? baseBorderWidth * initialSnapshot.borderWidth : 0
        super.init(frame: frameRect)
        configureLayers()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func configureLayers() {
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false
        layer?.addSublayer(trackLayer)
        layer?.addSublayer(fillLayer)
        trackLayer.borderWidth = currentBorderWidth
        updateColors()
        ThemeEngine.shared.register(self, applyImmediately: false)
    }

    func applyTheme(_ snapshot: ThemeSnapshot) {
        currentTrackHeight = snapshot.scaled(baseHeight)
        currentBorderWidth = baseBorderWidth > 0 ? baseBorderWidth * snapshot.borderWidth : 0
        trackLayer.borderWidth = currentBorderWidth
        updateColors()
        invalidateIntrinsicContentSize()
        needsLayout = true
        updateFillFrame()
    }

    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: currentTrackHeight)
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
        dtPerformWithEffectiveAppearance {
            trackLayer.backgroundColor = trackColorProvider().cgColor
            fillLayer.backgroundColor = fillColorProvider().cgColor
            if let borderColorProvider, currentBorderWidth > 0 {
                trackLayer.borderColor = borderColorProvider().cgColor
            } else {
                trackLayer.borderColor = nil
            }
        }
    }

    private func updateFillFrame() {
        CATransaction.begin()
        CATransaction.setDisableActions(DevTypeAccessibility.reduceMotion)
        let width = bounds.width * CGFloat(fraction)
        fillLayer.frame = NSRect(x: 0, y: 0, width: width, height: bounds.height)
        CATransaction.commit()
    }
}
