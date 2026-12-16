import AppKit

/// Shared `ThemeReactive` button bar for multi-button window footers.
///
/// Arranges its visible buttons on a single horizontal row when their combined intrinsic widths
/// fit within the available width, and automatically reflows them into two leading-bounded rows
/// when the window width or `ThemeSnapshot.textScale` exceeds the single-row budget.
///
/// All buttons remain permanently attached as direct subviews in reading order
/// (`leadingButtons + trailingButtons`) so `WindowFocusManager` KVO observers and
/// `KeyViewLoopCoordinator` tab order stay invariant across single-row and wrapped states.
@MainActor
final class AdaptiveButtonBar: NSView, ThemeReactive {
    private struct ComputedLayout {
        let row1: [NSView]
        let row2: [NSView]
        let row1Height: CGFloat
        let row2Height: CGFloat
        let isWrapped: Bool
        let usesSplitSingleRow: Bool

        var height: CGFloat {
            if row2.isEmpty {
                return row1Height
            }
            return row1Height + rowSpacing + row2Height
        }

        let rowSpacing: CGFloat
    }

    private let leadingButtons: [NSView]
    private let trailingButtons: [NSView]
    private let horizontalSpacing: CGFloat
    private let groupSpacing: CGFloat
    private let rowSpacing: CGFloat

    private var cachedHeight: CGFloat = 0
    private(set) var isWrapped = false

    /// All buttons managed by this bar in reading order.
    var arrangedButtons: [NSView] {
        leadingButtons + trailingButtons
    }

    /// Number of active visual rows (1 in single-row mode, 2 when wrapped).
    var rowCountForTesting: Int {
        isWrapped ? 2 : 1
    }

    override var isFlipped: Bool { true }

    init(
        leadingButtons: [NSView] = [],
        trailingButtons: [NSView],
        horizontalSpacing: CGFloat = 8,
        groupSpacing: CGFloat = 12,
        rowSpacing: CGFloat = 8
    ) {
        self.leadingButtons = leadingButtons
        self.trailingButtons = trailingButtons
        self.horizontalSpacing = horizontalSpacing
        self.groupSpacing = groupSpacing
        self.rowSpacing = rowSpacing
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        setContentHuggingPriority(.required, for: .vertical)
        setContentCompressionResistancePriority(.required, for: .vertical)
        setContentHuggingPriority(.defaultLow, for: .horizontal)
        setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        for button in leadingButtons + trailingButtons {
            button.translatesAutoresizingMaskIntoConstraints = true
            button.autoresizingMask = []
            addSubview(button)
        }

        cachedHeight = computeLayout(forWidth: 0).height
        ThemeEngine.shared.register(self, applyImmediately: false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func applyTheme(_ snapshot: ThemeSnapshot) {
        _ = snapshot
        invalidateLayout()
    }

    /// Recomputes single-row vs two-row geometry after button titles or `isHidden` flags change.
    func invalidateLayout() {
        let newHeight = computeLayout(forWidth: bounds.width).height
        if abs(newHeight - cachedHeight) > 0.5 {
            cachedHeight = newHeight
            invalidateIntrinsicContentSize()
        }
        needsLayout = true
    }

    override var intrinsicContentSize: NSSize {
        let height = computeLayout(forWidth: bounds.width).height
        return NSSize(width: NSView.noIntrinsicMetric, height: height)
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        let newHeight = computeLayout(forWidth: newSize.width).height
        if abs(newHeight - cachedHeight) > 0.5 {
            cachedHeight = newHeight
            invalidateIntrinsicContentSize()
        }
    }

    override func layout() {
        super.layout()
        let availableWidth = max(0, bounds.width)
        let plan = computeLayout(forWidth: availableWidth)
        isWrapped = plan.isWrapped

        if abs(plan.height - cachedHeight) > 0.5 {
            cachedHeight = plan.height
            invalidateIntrinsicContentSize()
            superview?.needsLayout = true
        }

        if !plan.isWrapped {
            if plan.usesSplitSingleRow {
                let visibleLeading = leadingButtons.filter { !$0.isHidden }
                let visibleTrailing = trailingButtons.filter { !$0.isHidden }
                layoutRow(
                    visibleLeading,
                    y: 0,
                    rowHeight: plan.row1Height,
                    availableWidth: availableWidth,
                    alignTrailing: false
                )
                layoutRow(
                    visibleTrailing,
                    y: 0,
                    rowHeight: plan.row1Height,
                    availableWidth: availableWidth,
                    alignTrailing: true
                )
            } else {
                let alignTrailing = leadingButtons.filter { !$0.isHidden }.isEmpty
                layoutRow(
                    plan.row1,
                    y: 0,
                    rowHeight: plan.row1Height,
                    availableWidth: availableWidth,
                    alignTrailing: alignTrailing
                )
            }
        } else {
            layoutRow(
                plan.row1,
                y: 0,
                rowHeight: plan.row1Height,
                availableWidth: availableWidth,
                alignTrailing: false
            )
            layoutRow(
                plan.row2,
                y: plan.row1Height + rowSpacing,
                rowHeight: plan.row2Height,
                availableWidth: availableWidth,
                alignTrailing: true
            )
        }
    }

    // MARK: - Layout computation

    private func computeLayout(forWidth availableWidth: CGFloat) -> ComputedLayout {
        let visibleLeading = leadingButtons.filter { !$0.isHidden }
        let visibleTrailing = trailingButtons.filter { !$0.isHidden }
        let visibleAll = visibleLeading + visibleTrailing

        guard !visibleAll.isEmpty else {
            return ComputedLayout(
                row1: [],
                row2: [],
                row1Height: 0,
                row2Height: 0,
                isWrapped: false,
                usesSplitSingleRow: false,
                rowSpacing: rowSpacing
            )
        }

        let leadingWidth = totalWidth(of: visibleLeading)
        let trailingWidth = totalWidth(of: visibleTrailing)
        let hasBothGroups = !visibleLeading.isEmpty && !visibleTrailing.isEmpty
        let singleRowWidth = hasBothGroups
            ? leadingWidth + groupSpacing + trailingWidth
            : totalWidth(of: visibleAll)

        // Before an initial width is assigned or when all buttons fit on one row, stay single-row.
        if availableWidth <= 0 || visibleAll.count <= 1 || singleRowWidth <= availableWidth + 0.5 {
            return ComputedLayout(
                row1: visibleAll,
                row2: [],
                row1Height: maxHeight(of: visibleAll),
                row2Height: 0,
                isWrapped: false,
                usesSplitSingleRow: hasBothGroups,
                rowSpacing: rowSpacing
            )
        }

        // Prefer preserving the semantic leading/trailing group split when each group fits its row.
        if hasBothGroups, leadingWidth <= availableWidth + 0.5, trailingWidth <= availableWidth + 0.5 {
            return ComputedLayout(
                row1: visibleLeading,
                row2: visibleTrailing,
                row1Height: maxHeight(of: visibleLeading),
                row2Height: maxHeight(of: visibleTrailing),
                isWrapped: true,
                usesSplitSingleRow: false,
                rowSpacing: rowSpacing
            )
        }

        // Otherwise choose the reading-order partition that minimizes the wider row's width.
        var bestSplit = max(1, visibleAll.count / 2)
        var bestMaxWidth = CGFloat.greatestFiniteMagnitude
        for split in 1..<visibleAll.count {
            let first = Array(visibleAll[0..<split])
            let second = Array(visibleAll[split..<visibleAll.count])
            let candidateMax = max(totalWidth(of: first), totalWidth(of: second))
            if candidateMax < bestMaxWidth {
                bestMaxWidth = candidateMax
                bestSplit = split
            }
        }

        let row1 = Array(visibleAll[0..<bestSplit])
        let row2 = Array(visibleAll[bestSplit..<visibleAll.count])
        return ComputedLayout(
            row1: row1,
            row2: row2,
            row1Height: maxHeight(of: row1),
            row2Height: maxHeight(of: row2),
            isWrapped: true,
            usesSplitSingleRow: false,
            rowSpacing: rowSpacing
        )
    }

    private func layoutRow(
        _ views: [NSView],
        y: CGFloat,
        rowHeight: CGFloat,
        availableWidth: CGFloat,
        alignTrailing: Bool
    ) {
        guard !views.isEmpty else { return }
        let intrinsicWidths = views.map { max(0, ceil($0.intrinsicContentSize.width)) }
        let spacingTotal = CGFloat(max(0, views.count - 1)) * horizontalSpacing
        let rawTotalWidth = intrinsicWidths.reduce(0, +) + spacingTotal

        let resolvedWidths: [CGFloat]
        if availableWidth > 0, rawTotalWidth > availableWidth {
            let budget = max(0, availableWidth - spacingTotal)
            let intrinsicSum = max(1, intrinsicWidths.reduce(0, +))
            resolvedWidths = intrinsicWidths.map { floor($0 * budget / intrinsicSum) }
        } else {
            resolvedWidths = intrinsicWidths
        }

        let rowWidth = resolvedWidths.reduce(0, +) + spacingTotal
        var cursorX: CGFloat = alignTrailing
            ? max(0, availableWidth - rowWidth)
            : 0

        for (view, width) in zip(views, resolvedWidths) {
            let intrinsicHeight = max(0, ceil(view.intrinsicContentSize.height))
            let height = min(rowHeight, intrinsicHeight > 0 ? intrinsicHeight : rowHeight)
            let centeredY = y + floor((rowHeight - height) / 2)
            view.frame = NSRect(x: cursorX, y: centeredY, width: width, height: height)
            cursorX += width + horizontalSpacing
        }
    }

    private func totalWidth(of views: [NSView]) -> CGFloat {
        guard !views.isEmpty else { return 0 }
        let widths = views.reduce(CGFloat(0)) { partial, view in
            partial + max(0, ceil(view.intrinsicContentSize.width))
        }
        return widths + CGFloat(max(0, views.count - 1)) * horizontalSpacing
    }

    private func maxHeight(of views: [NSView]) -> CGFloat {
        views.reduce(CGFloat(0)) { partial, view in
            max(partial, max(0, ceil(view.intrinsicContentSize.height)))
        }
    }
}
