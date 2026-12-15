import AppKit
import ObjectiveC

private var dtDynamicPanelSizingEngineKey: UInt8 = 0

/// Computes dynamic panel bounds from intrinsic Auto Layout fitting sizes scaled for
/// Dynamic Type and clamped to the visible screen frame, coordinating vertical scrolling
/// through `ThemedSheetScrollContainer` whenever content exceeds the available viewport.
@MainActor
final class DynamicPanelSizingEngine: ThemeReactive {
    /// Internal test hook to simulate compact displays without depending on host screen size.
    static var visibleFrameOverride: NSRect?

    struct SizingPolicy: Equatable {
        var baseWidth: CGFloat
        var minHeight: CGFloat
        var maxHeight: CGFloat
        var screenInset: CGFloat = 32
        var minimumClampedHeight: CGFloat = 240
        var scalesWidthWithTextScale: Bool = true
        var scalesMaxHeightWithTextScale: Bool = true
    }

    struct ComputedBounds: Equatable {
        let size: NSSize
        let isHeightClamped: Bool
        let isWidthClamped: Bool
    }

    private weak var window: NSWindow?
    private weak var scrollContainer: ThemedSheetScrollContainer?
    private let policy: SizingPolicy
    private let widthConstraint: NSLayoutConstraint
    private let heightConstraint: NSLayoutConstraint
    private let preferredBodyHeightProvider: (() -> CGFloat)?
    private(set) var lastComputedBounds: ComputedBounds?

    init(
        window: NSWindow,
        policy: SizingPolicy,
        widthConstraint: NSLayoutConstraint,
        heightConstraint: NSLayoutConstraint,
        scrollContainer: ThemedSheetScrollContainer? = nil,
        preferredBodyHeightProvider: (() -> CGFloat)? = nil
    ) {
        self.window = window
        self.policy = policy
        self.widthConstraint = widthConstraint
        self.heightConstraint = heightConstraint
        self.scrollContainer = scrollContainer
        self.preferredBodyHeightProvider = preferredBodyHeightProvider
    }

    /// Pure bounds calculation suitable for deterministic verification across 1.0×, 1.5×,
    /// 2.0× Dynamic Type scales and compact displays.
    static func computeBounds(
        fittingSize: NSSize,
        policy: SizingPolicy,
        textScale: CGFloat,
        visibleFrame: NSRect?
    ) -> ComputedBounds {
        let scale = max(0.85, textScale)
        let targetBaseWidth = policy.scalesWidthWithTextScale
            ? ceil(policy.baseWidth * scale)
            : policy.baseWidth

        let width: CGFloat
        let isWidthClamped: Bool
        if let visibleFrame {
            let maxVisibleWidth = max(240, floor(visibleFrame.width - policy.screenInset))
            width = min(targetBaseWidth, maxVisibleWidth)
            isWidthClamped = width < targetBaseWidth - 0.5
        } else {
            width = targetBaseWidth
            isWidthClamped = false
        }

        let scaledMinHeight = ceil(policy.minHeight * scale)
        let scaledMaxHeight = policy.scalesMaxHeightWithTextScale
            ? ceil(policy.maxHeight * scale)
            : policy.maxHeight
        let measuredHeight = fittingSize.height.isFinite && fittingSize.height > 0
            ? ceil(fittingSize.height)
            : scaledMinHeight
        let unclampedHeight = min(max(measuredHeight, scaledMinHeight), max(scaledMinHeight, scaledMaxHeight))

        let height: CGFloat
        let isHeightClamped: Bool
        if let visibleFrame {
            let maxVisibleHeight = max(policy.minimumClampedHeight, floor(visibleFrame.height - policy.screenInset))
            height = min(unclampedHeight, maxVisibleHeight)
            isHeightClamped = (height < unclampedHeight - 0.5) || (measuredHeight > height + 0.5)
        } else {
            height = unclampedHeight
            isHeightClamped = measuredHeight > height + 0.5
        }

        return ComputedBounds(
            size: NSSize(width: width, height: height),
            isHeightClamped: isHeightClamped,
            isWidthClamped: isWidthClamped
        )
    }

    func applyTheme(_ snapshot: ThemeSnapshot) {
        recalculateSize(textScale: snapshot.textScale)
    }

    /// Re-measures intrinsic Auto Layout fitting size and updates the window's content size
    /// and scroll container clamping state.
    @discardableResult
    func recalculateSize(textScale: CGFloat? = nil) -> ComputedBounds? {
        guard let window, let contentView = window.contentView else { return nil }
        let scale = textScale ?? ThemeEngine.shared.snapshot.textScale
        let visibleFrame = Self.visibleFrameOverride
            ?? WindowContentSizeLock.visibleFrameOverride
            ?? (window.screen ?? NSScreen.main)?.visibleFrame

        let container = scrollContainer ?? Self.findSheetScrollContainer(in: contentView)
        scrollContainer = container

        // First apply the target width so wrapped labels and scroll documents measure at
        // the exact horizontal width they will occupy.
        let initialPass = Self.computeBounds(
            fittingSize: NSSize(width: policy.baseWidth, height: policy.minHeight),
            policy: policy,
            textScale: scale,
            visibleFrame: visibleFrame
        )
        widthConstraint.constant = initialPass.size.width
        contentView.layoutSubtreeIfNeeded()

        let fittingHeight: CGFloat
        if let container {
            container.layoutSubtreeIfNeeded()
            let measuredBody = container.bodyView.fittingSize.height
            let providedBody = preferredBodyHeightProvider?() ?? 0
            let bodyHeight = max(
                measuredBody.isFinite ? measuredBody : 0,
                providedBody.isFinite ? providedBody : 0
            )
            let footerHeight = container.footerView.fittingSize.height.isFinite
                ? container.footerView.fittingSize.height
                : 0
            fittingHeight = bodyHeight + footerHeight
        } else {
            let measured = contentView.fittingSize.height
            let provided = preferredBodyHeightProvider?() ?? 0
            fittingHeight = max(
                measured.isFinite ? measured : 0,
                provided.isFinite ? provided : 0
            )
        }

        let bounds = Self.computeBounds(
            fittingSize: NSSize(width: initialPass.size.width, height: fittingHeight),
            policy: policy,
            textScale: scale,
            visibleFrame: visibleFrame
        )
        widthConstraint.constant = bounds.size.width
        heightConstraint.constant = bounds.size.height
        window.contentMinSize = bounds.size
        window.contentMaxSize = bounds.size
        window.setContentSize(bounds.size)
        container?.setClamped(bounds.isHeightClamped)
        contentView.layoutSubtreeIfNeeded()
        lastComputedBounds = bounds
        return bounds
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
    /// Attaches a `DynamicPanelSizingEngine` to this window, replacing hardcoded static
    /// content locks with intrinsic Auto Layout sizing clamped to the visible screen frame
    /// and coordinated with `ThemedSheetScrollContainer`.
    @discardableResult
    func dtAttachDynamicSizing(
        policy: DynamicPanelSizingEngine.SizingPolicy,
        scrollContainer: ThemedSheetScrollContainer? = nil,
        preferredBodyHeightProvider: (() -> CGFloat)? = nil
    ) -> DynamicPanelSizingEngine? {
        guard let contentView else {
            assertionFailure("dtAttachDynamicSizing(policy:) must run after the content view is installed")
            return nil
        }
        return MainActor.assumeIsolated {
        let widthConstraint = contentView.widthAnchor.constraint(equalToConstant: policy.baseWidth)
        let heightConstraint = contentView.heightAnchor.constraint(equalToConstant: policy.minHeight)
        NSLayoutConstraint.activate([widthConstraint, heightConstraint])

        let engine = DynamicPanelSizingEngine(
            window: self,
            policy: policy,
            widthConstraint: widthConstraint,
            heightConstraint: heightConstraint,
            scrollContainer: scrollContainer,
            preferredBodyHeightProvider: preferredBodyHeightProvider
        )
        objc_setAssociatedObject(
            self,
            &dtDynamicPanelSizingEngineKey,
            engine,
            .OBJC_ASSOCIATION_RETAIN_NONATOMIC
        )
        ThemeEngine.shared.register(engine)
        return engine
        }
    }
}
