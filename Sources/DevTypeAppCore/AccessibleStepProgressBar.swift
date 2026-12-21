import AppKit

/// Shared `ThemeReactive` segmented step progress bar for multi-step permission flows.
///
/// Renders completed/active segments with a solid accent fill and remaining segments with a
/// distinct bordered track (switching to a hollow bordered track under
/// `ThemeSnapshot.differentiateWithoutColor` and `ThemeSnapshot.increaseContrast`).
/// Hides itself and all decorative segment subviews from VoiceOver via
/// `dtSetAccessibilityElement(false)` so the paired step pill remains the sole spoken indicator.
@MainActor
final class AccessibleStepProgressBar: NSView, ThemeReactive {
    private let maxSteps: Int
    private let baseHeight: CGFloat
    private let segmentViews: [ThemedSurfaceView]
    private let stackView: NSStackView

    private(set) var activeStepCount: Int
    private(set) var currentStepIndex: Int
    private(set) var currentSegmentHeight: CGFloat
    private var lastSnapshot: ThemeSnapshot

    /// Number of segments currently visible for the active step flow.
    var visibleSegmentCount: Int {
        segmentViews.filter { !$0.isHidden }.count
    }

    /// Underlying segment views exposed for unit testing.
    var segmentsForTesting: [ThemedSurfaceView] {
        segmentViews
    }

    init(
        maxSteps: Int,
        baseHeight: CGFloat = 4,
        spacing: CGFloat = 6,
        frame frameRect: NSRect = .zero
    ) {
        let clampedMax = max(1, maxSteps)
        let initialSnapshot = ThemeEngine.shared.snapshot
        self.maxSteps = clampedMax
        self.baseHeight = baseHeight
        self.activeStepCount = clampedMax
        self.currentStepIndex = 0
        self.lastSnapshot = initialSnapshot
        self.currentSegmentHeight = Self.resolvedHeight(baseHeight: baseHeight, snapshot: initialSnapshot)
        self.segmentViews = (0..<clampedMax).map { _ in
            let segment = ThemedSurfaceView(
                background: { DevTypeTheme.subtleControlFill },
                cornerRadius: 2,
                observesDisplayOptions: true
            )
            segment.translatesAutoresizingMaskIntoConstraints = false
            segment.dtSetAccessibilityElement(false)
            return segment
        }
        self.stackView = NSStackView(views: segmentViews)
        super.init(frame: frameRect)

        translatesAutoresizingMaskIntoConstraints = false
        setContentHuggingPriority(.required, for: .vertical)
        setContentCompressionResistancePriority(.required, for: .vertical)
        setContentHuggingPriority(.defaultLow, for: .horizontal)
        setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        dtSetAccessibilityElement(false)
        stackView.dtSetAccessibilityElement(false)
        stackView.orientation = .horizontal
        stackView.spacing = spacing
        stackView.distribution = .fillEqually
        stackView.detachesHiddenViews = true
        stackView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stackView)

        NSLayoutConstraint.activate([
            stackView.topAnchor.constraint(equalTo: topAnchor),
            stackView.leadingAnchor.constraint(equalTo: leadingAnchor),
            stackView.trailingAnchor.constraint(equalTo: trailingAnchor),
            stackView.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])

        applySegmentStyles()
        ThemeEngine.shared.register(self, applyImmediately: false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: currentSegmentHeight)
    }

    override func isAccessibilityElement() -> Bool {
        false
    }

    /// Updates the active step count and 0-based current step index, refreshing segment
    /// visibility and completed vs. remaining styling.
    func update(activeStepCount: Int, currentStepIndex: Int) {
        self.activeStepCount = min(max(0, activeStepCount), maxSteps)
        self.currentStepIndex = max(0, currentStepIndex)
        applySegmentStyles()
    }

    func applyTheme(_ snapshot: ThemeSnapshot) {
        lastSnapshot = snapshot
        let newHeight = Self.resolvedHeight(baseHeight: baseHeight, snapshot: snapshot)
        if abs(newHeight - currentSegmentHeight) > 0.5 {
            currentSegmentHeight = newHeight
            invalidateIntrinsicContentSize()
        }
        applySegmentStyles()
        needsLayout = true
    }

    private func applySegmentStyles() {
        let snapshot = lastSnapshot
        let emphasizeNonColor = snapshot.differentiateWithoutColor || snapshot.increaseContrast
        for (index, segment) in segmentViews.enumerated() {
            let isInActiveFlow = index < activeStepCount
            segment.isHidden = !isInActiveFlow
            guard isInActiveFlow else { continue }
            let isCompletedOrActive = index <= currentStepIndex
            if isCompletedOrActive {
                segment.backgroundColorProvider = { DevTypeTheme.accent }
                segment.borderWidthProvider = { 0 }
                segment.borderColorProvider = { nil }
            } else if emphasizeNonColor {
                let strokeWidth = snapshot.borderWidth
                let useHighContrastBorder = snapshot.increaseContrast
                segment.backgroundColorProvider = { .clear }
                segment.borderWidthProvider = { strokeWidth }
                segment.borderColorProvider = {
                    useHighContrastBorder
                        ? DevTypeTheme.textSecondary
                        : DevTypeTheme.contrastOverlay(0.55)
                }
            } else {
                segment.backgroundColorProvider = { DevTypeTheme.contrastOverlay(0.14) }
                segment.borderWidthProvider = { 1 }
                segment.borderColorProvider = { DevTypeTheme.subtleControlBorder }
            }
        }
    }

    private static func resolvedHeight(baseHeight: CGFloat, snapshot: ThemeSnapshot) -> CGFloat {
        let effectiveBase = (snapshot.differentiateWithoutColor || snapshot.increaseContrast)
            ? max(baseHeight, 5)
            : baseHeight
        return snapshot.scaled(effectiveBase)
    }
}
