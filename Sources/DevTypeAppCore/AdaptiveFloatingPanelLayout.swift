import AppKit

/// Shared layout helper for floating panels and popovers that scales container widths and sizes
/// with `ThemeSnapshot.scaled(_:)`, clamps frames to the active display's `visibleFrame`, and
/// triggers live `fittingSize.height` reflow whenever `ThemeEngine` broadcasts a theme change.
@MainActor
final class AdaptiveFloatingPanelLayout: ThemeReactive {
    private weak var containerView: NSView?
    private weak var widthConstraint: NSLayoutConstraint?
    private let baseWidth: CGFloat
    private let minimumHeight: CGFloat
    private let horizontalInset: CGFloat
    private let verticalInset: CGFloat
    private let visibleFrameProvider: () -> NSRect?
    private let onReflow: ((NSSize, NSRect?) -> Void)?

    private(set) var lastMeasuredSize: NSSize = .zero

    /// Creates a theme-reactive layout controller that binds `containerView`'s width constraint
    /// to `baseWidth` (scaled and clamped to `visibleFrame`) and triggers live `fittingSize.height`
    /// reflow on every `ThemeEngine` broadcast.
    @discardableResult
    init(
        containerView: NSView,
        widthConstraint: NSLayoutConstraint? = nil,
        baseWidth: CGFloat,
        minimumHeight: CGFloat = 0,
        horizontalInset: CGFloat = 24,
        verticalInset: CGFloat = 24,
        visibleFrameProvider: (() -> NSRect?)? = nil,
        onReflow: ((NSSize, NSRect?) -> Void)? = nil
    ) {
        self.containerView = containerView
        self.baseWidth = baseWidth
        self.minimumHeight = minimumHeight
        self.horizontalInset = horizontalInset
        self.verticalInset = verticalInset
        let resolvedVisibleFrameProvider = visibleFrameProvider ?? { [weak containerView] in
            Self.activeVisibleFrame(for: containerView?.window)
        }
        self.visibleFrameProvider = resolvedVisibleFrameProvider
        self.onReflow = onReflow

        let constraint: NSLayoutConstraint
        if let widthConstraint {
            constraint = widthConstraint
        } else {
            let initialWidth = Self.scaledWidth(
                base: baseWidth,
                snapshot: ThemeEngine.shared.snapshot,
                visibleFrame: resolvedVisibleFrameProvider(),
                horizontalInset: horizontalInset
            )
            let created = containerView.widthAnchor.constraint(equalToConstant: initialWidth)
            created.isActive = true
            constraint = created
        }
        self.widthConstraint = constraint

        ThemeEngine.shared.register(self, applyImmediately: true)
    }

    func applyTheme(_ snapshot: ThemeSnapshot) {
        reflow(using: snapshot)
    }

    /// Re-computes the scaled width, updates the width constraint, lays out the container,
    /// measures `fittingSize.height`, clamps to `visibleFrame`, and notifies `onReflow`.
    @discardableResult
    func reflow(using snapshot: ThemeSnapshot? = nil) -> NSSize {
        let snapshot = snapshot ?? ThemeEngine.shared.snapshot
        guard let containerView else { return lastMeasuredSize }
        let visibleFrame = visibleFrameProvider()
        let width = Self.scaledWidth(
            base: baseWidth,
            snapshot: snapshot,
            visibleFrame: visibleFrame,
            horizontalInset: horizontalInset
        )
        widthConstraint?.constant = width
        containerView.layoutSubtreeIfNeeded()

        let minHeight = minimumHeight > 0 ? snapshot.scaled(minimumHeight) : 0
        let rawHeight = max(minHeight, ceil(containerView.fittingSize.height))
        let height: CGFloat
        if let visibleFrame {
            let maxHeight = visibleFrame.height > verticalInset
                ? visibleFrame.height - verticalInset
                : visibleFrame.height
            height = min(rawHeight, max(0, maxHeight))
        } else {
            height = rawHeight
        }

        let size = NSSize(width: width, height: height)
        lastMeasuredSize = size
        onReflow?(size, visibleFrame)
        return size
    }

    // MARK: - Pure Geometry Helpers

    /// Resolves the active display's `visibleFrame`, honoring `WindowContentSizeLock.visibleFrameOverride`
    /// for deterministic compact-display testing.
    static func activeVisibleFrame(
        for window: NSWindow? = nil,
        override: NSRect? = nil
    ) -> NSRect? {
        if let override {
            return override
        }
        if let testOverride = WindowContentSizeLock.visibleFrameOverride {
            return testOverride
        }
        let mouse = NSEvent.mouseLocation
        let screen = window?.screen
            ?? NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) }
            ?? NSScreen.main
            ?? NSScreen.screens.first
        return screen?.visibleFrame
    }

    /// Scales `base` width using `snapshot.scaled(_:)` and clamps it inside `visibleFrame`
    /// (minus `horizontalInset`).
    static func scaledWidth(
        base: CGFloat,
        snapshot: ThemeSnapshot? = nil,
        visibleFrame: NSRect? = nil,
        horizontalInset: CGFloat = 24
    ) -> CGFloat {
        let snapshot = snapshot ?? ThemeEngine.shared.snapshot
        let scaled = snapshot.scaled(base)
        guard let visibleFrame else { return scaled }
        let maxWidth = visibleFrame.width > horizontalInset
            ? visibleFrame.width - horizontalInset
            : visibleFrame.width
        return min(scaled, max(0, maxWidth))
    }

    /// Scales `base` size using `snapshot.scaled(_:)` and clamps both dimensions inside
    /// `visibleFrame` (minus insets).
    static func scaledSize(
        base: NSSize,
        snapshot: ThemeSnapshot? = nil,
        visibleFrame: NSRect? = nil,
        horizontalInset: CGFloat = 24,
        verticalInset: CGFloat = 24
    ) -> NSSize {
        let snapshot = snapshot ?? ThemeEngine.shared.snapshot
        let width = scaledWidth(
            base: base.width,
            snapshot: snapshot,
            visibleFrame: visibleFrame,
            horizontalInset: horizontalInset
        )
        let scaledHeight = snapshot.scaled(base.height)
        let height: CGFloat
        if let visibleFrame {
            let maxHeight = visibleFrame.height > verticalInset
                ? visibleFrame.height - verticalInset
                : visibleFrame.height
            height = min(scaledHeight, max(0, maxHeight))
        } else {
            height = scaledHeight
        }
        return NSSize(width: width, height: height)
    }

    /// Clamps `frame` (both size and origin) so it stays completely inside `visibleFrame`
    /// with at least `inset` points of margin when space permits.
    static func clampedFrame(
        _ frame: NSRect,
        to visibleFrame: NSRect,
        inset: CGFloat = 12
    ) -> NSRect {
        let hasHorizontalMargin = visibleFrame.width > inset * 2
        let hasVerticalMargin = visibleFrame.height > inset * 2
        let maxWidth = hasHorizontalMargin ? visibleFrame.width - inset * 2 : visibleFrame.width
        let maxHeight = hasVerticalMargin ? visibleFrame.height - inset * 2 : visibleFrame.height

        let clampedWidth = min(frame.width, max(0, maxWidth))
        let clampedHeight = min(frame.height, max(0, maxHeight))

        let minX = hasHorizontalMargin ? visibleFrame.minX + inset : visibleFrame.minX
        let maxX = max(minX, visibleFrame.maxX - clampedWidth - (hasHorizontalMargin ? inset : 0))
        let minY = hasVerticalMargin ? visibleFrame.minY + inset : visibleFrame.minY
        let maxY = max(minY, visibleFrame.maxY - clampedHeight - (hasVerticalMargin ? inset : 0))

        return NSRect(
            x: min(max(frame.origin.x, minX), maxX),
            y: min(max(frame.origin.y, minY), maxY),
            width: clampedWidth,
            height: clampedHeight
        )
    }
}
