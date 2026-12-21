import AppKit

/// Multi-line wrapping `NSTextField` that derives `preferredMaxLayoutWidth` from its live
/// layout bounds instead of hardcoded widths.
///
/// Guards `invalidateIntrinsicContentSize()` behind a `0.5` pt width-delta threshold so
/// Auto Layout converges in a single pass without triggering infinite layout loops.
@MainActor
final class AutoWrappingLabel: NSTextField {
    /// Counts intrinsic-size invalidations triggered by `layout()` width updates.
    private(set) var layoutInvalidationCountForTesting = 0

    convenience init(wrappingText stringValue: String = "") {
        self.init(frame: .zero)
        self.stringValue = stringValue
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        configureWrappingLabel()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layout() {
        super.layout()
        let currentWidth = bounds.width
        guard currentWidth > 0 else { return }
        if abs(preferredMaxLayoutWidth - currentWidth) > 0.5 {
            preferredMaxLayoutWidth = currentWidth
            layoutInvalidationCountForTesting += 1
            invalidateIntrinsicContentSize()
        }
    }

    private func configureWrappingLabel() {
        isEditable = false
        isSelectable = false
        isBezeled = false
        drawsBackground = false
        lineBreakMode = .byWordWrapping
        usesSingleLineMode = false
        cell?.wraps = true
        cell?.isScrollable = false
        maximumNumberOfLines = 0
        setContentHuggingPriority(.defaultLow, for: .horizontal)
        setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .vertical)
    }
}
