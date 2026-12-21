import AppKit

/// Shared `ThemeReactive` button bar for multi-button window footers and card action rows.
///
/// Arranges its visible buttons on a single horizontal row when their combined intrinsic widths
/// fit within the available width, and automatically reflows them into multiple rows when the
/// window width or `ThemeSnapshot.textScale` exceeds the single-row budget.
///
/// All buttons remain permanently attached as direct subviews in reading order
/// (`leadingButtons + trailingButtons`) so `WindowFocusManager` KVO observers and
/// `KeyViewLoopCoordinator` tab order stay invariant across single-row and wrapped states.
@MainActor
final class AdaptiveButtonBar: NSView, ThemeReactive {
    enum LayoutMode {
        /// Window footer layout: splits leading and trailing groups on one row when wide,
        /// and wraps into two (or more if needed) rows with the final row trailing-aligned.
        case splitFooter
        /// Card action bar layout: packs visible buttons left-to-right across as many
        /// leading-aligned rows as needed to fit without clipping.
        case leadingFlow
    }

    private struct LayoutRow {
        let views: [NSView]
        let height: CGFloat
        let alignTrailing: Bool
    }

    private struct ComputedLayout {
        let rows: [LayoutRow]
        let isWrapped: Bool
        let usesSplitSingleRow: Bool
        let rowSpacing: CGFloat

        var height: CGFloat {
            guard !rows.isEmpty else { return 0 }
            let rowsHeight = rows.reduce(CGFloat(0)) { $0 + $1.height }
            return rowsHeight + CGFloat(max(0, rows.count - 1)) * rowSpacing
        }
    }

    private let leadingButtons: [NSView]
    private let trailingButtons: [NSView]
    private let layoutMode: LayoutMode
    private let horizontalSpacing: CGFloat
    private let groupSpacing: CGFloat
    private let rowSpacing: CGFloat

    private var cachedHeight: CGFloat = 0
    private(set) var isWrapped = false
    private var activeRowCount = 0

    /// All buttons managed by this bar in reading order.
    var arrangedButtons: [NSView] {
        leadingButtons + trailingButtons
    }

    /// Number of active visual rows (0 when all buttons are hidden, 1 in single-row mode, 2+ when wrapped).
    var rowCountForTesting: Int {
        activeRowCount
    }

    override var isFlipped: Bool { true }

    /// Creates a leading-aligned multi-row wrapping button bar for card action rows.
    convenience init(
        buttons: [NSView],
        horizontalSpacing: CGFloat = 8,
        rowSpacing: CGFloat = 8
    ) {
        self.init(
            leadingButtons: buttons,
            trailingButtons: [],
            layoutMode: .leadingFlow,
            horizontalSpacing: horizontalSpacing,
            groupSpacing: horizontalSpacing,
            rowSpacing: rowSpacing
        )
    }

    init(
        leadingButtons: [NSView] = [],
        trailingButtons: [NSView],
        layoutMode: LayoutMode = .splitFooter,
        horizontalSpacing: CGFloat = 8,
        groupSpacing: CGFloat = 12,
        rowSpacing: CGFloat = 8
    ) {
        self.leadingButtons = leadingButtons
        self.trailingButtons = trailingButtons
        self.layoutMode = layoutMode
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

        let initialPlan = computeLayout(forWidth: 0)
        cachedHeight = initialPlan.height
        activeRowCount = initialPlan.rows.count
        isWrapped = initialPlan.isWrapped
        ThemeEngine.shared.register(self, applyImmediately: false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func applyTheme(_ snapshot: ThemeSnapshot) {
        _ = snapshot
        invalidateLayout()
    }

    /// Recomputes single-row vs multi-row geometry after button titles or `isHidden` flags change.
    func invalidateLayout() {
        let plan = computeLayout(forWidth: bounds.width)
        isWrapped = plan.isWrapped
        activeRowCount = plan.rows.count
        if abs(plan.height - cachedHeight) > 0.5 {
            cachedHeight = plan.height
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
        activeRowCount = plan.rows.count

        if abs(plan.height - cachedHeight) > 0.5 {
            cachedHeight = plan.height
            invalidateIntrinsicContentSize()
            superview?.needsLayout = true
        }

        if plan.usesSplitSingleRow, let singleRow = plan.rows.first {
            let visibleLeading = leadingButtons.filter { !$0.isHidden }
            let visibleTrailing = trailingButtons.filter { !$0.isHidden }
            layoutRow(
                visibleLeading,
                y: 0,
                rowHeight: singleRow.height,
                availableWidth: availableWidth,
                alignTrailing: false
            )
            layoutRow(
                visibleTrailing,
                y: 0,
                rowHeight: singleRow.height,
                availableWidth: availableWidth,
                alignTrailing: true
            )
            return
        }

        var cursorY: CGFloat = 0
        for row in plan.rows {
            layoutRow(
                row.views,
                y: cursorY,
                rowHeight: row.height,
                availableWidth: availableWidth,
                alignTrailing: row.alignTrailing
            )
            cursorY += row.height + rowSpacing
        }
    }

    // MARK: - Layout computation

    private func computeLayout(forWidth availableWidth: CGFloat) -> ComputedLayout {
        let visibleLeading = leadingButtons.filter { !$0.isHidden }
        let visibleTrailing = trailingButtons.filter { !$0.isHidden }
        let visibleAll = visibleLeading + visibleTrailing

        guard !visibleAll.isEmpty else {
            return ComputedLayout(
                rows: [],
                isWrapped: false,
                usesSplitSingleRow: false,
                rowSpacing: rowSpacing
            )
        }

        if layoutMode == .leadingFlow {
            return computeLeadingFlowLayout(visibleAll: visibleAll, availableWidth: availableWidth)
        }

        return computeSplitFooterLayout(
            visibleLeading: visibleLeading,
            visibleTrailing: visibleTrailing,
            visibleAll: visibleAll,
            availableWidth: availableWidth
        )
    }

    private func computeLeadingFlowLayout(
        visibleAll: [NSView],
        availableWidth: CGFloat
    ) -> ComputedLayout {
        let singleRowWidth = totalWidth(of: visibleAll)
        if availableWidth <= 0 || visibleAll.count <= 1 || singleRowWidth <= availableWidth + 0.5 {
            return ComputedLayout(
                rows: [
                    LayoutRow(
                        views: visibleAll,
                        height: maxHeight(of: visibleAll),
                        alignTrailing: false
                    )
                ],
                isWrapped: false,
                usesSplitSingleRow: false,
                rowSpacing: rowSpacing
            )
        }

        let packedGroups = greedyPackRows(visibleAll, availableWidth: availableWidth)
        let rows = packedGroups.map { group in
            LayoutRow(
                views: group,
                height: maxHeight(of: group),
                alignTrailing: false
            )
        }
        return ComputedLayout(
            rows: rows,
            isWrapped: rows.count > 1,
            usesSplitSingleRow: false,
            rowSpacing: rowSpacing
        )
    }

    private func computeSplitFooterLayout(
        visibleLeading: [NSView],
        visibleTrailing: [NSView],
        visibleAll: [NSView],
        availableWidth: CGFloat
    ) -> ComputedLayout {
        let leadingWidth = totalWidth(of: visibleLeading)
        let trailingWidth = totalWidth(of: visibleTrailing)
        let hasBothGroups = !visibleLeading.isEmpty && !visibleTrailing.isEmpty
        let singleRowWidth = hasBothGroups
            ? leadingWidth + groupSpacing + trailingWidth
            : totalWidth(of: visibleAll)

        // Before an initial width is assigned or when all buttons fit on one row, stay single-row.
        if availableWidth <= 0 || visibleAll.count <= 1 || singleRowWidth <= availableWidth + 0.5 {
            return ComputedLayout(
                rows: [
                    LayoutRow(
                        views: visibleAll,
                        height: maxHeight(of: visibleAll),
                        alignTrailing: visibleLeading.isEmpty
                    )
                ],
                isWrapped: false,
                usesSplitSingleRow: hasBothGroups,
                rowSpacing: rowSpacing
            )
        }

        // Prefer preserving the semantic leading/trailing group split when each group fits its row.
        if hasBothGroups, leadingWidth <= availableWidth + 0.5, trailingWidth <= availableWidth + 0.5 {
            return ComputedLayout(
                rows: [
                    LayoutRow(
                        views: visibleLeading,
                        height: maxHeight(of: visibleLeading),
                        alignTrailing: false
                    ),
                    LayoutRow(
                        views: visibleTrailing,
                        height: maxHeight(of: visibleTrailing),
                        alignTrailing: true
                    )
                ],
                isWrapped: true,
                usesSplitSingleRow: false,
                rowSpacing: rowSpacing
            )
        }

        // Otherwise choose the reading-order two-row partition that minimizes the wider row's width.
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

        if bestMaxWidth <= availableWidth + 0.5 {
            let row1 = Array(visibleAll[0..<bestSplit])
            let row2 = Array(visibleAll[bestSplit..<visibleAll.count])
            return ComputedLayout(
                rows: [
                    LayoutRow(views: row1, height: maxHeight(of: row1), alignTrailing: false),
                    LayoutRow(views: row2, height: maxHeight(of: row2), alignTrailing: true)
                ],
                isWrapped: true,
                usesSplitSingleRow: false,
                rowSpacing: rowSpacing
            )
        }

        // When even two rows exceed the available width, pack greedily across as many rows as needed
        // while keeping the final primary-action row trailing-aligned.
        let packedGroups = greedyPackRows(visibleAll, availableWidth: availableWidth)
        let rows = packedGroups.enumerated().map { index, group in
            LayoutRow(
                views: group,
                height: maxHeight(of: group),
                alignTrailing: index == packedGroups.count - 1
            )
        }
        return ComputedLayout(
            rows: rows,
            isWrapped: rows.count > 1,
            usesSplitSingleRow: false,
            rowSpacing: rowSpacing
        )
    }

    private func greedyPackRows(_ views: [NSView], availableWidth: CGFloat) -> [[NSView]] {
        var rows: [[NSView]] = []
        var currentRow: [NSView] = []
        var currentRowWidth: CGFloat = 0

        for view in views {
            let width = max(0, ceil(view.intrinsicContentSize.width))
            if !currentRow.isEmpty, currentRowWidth + horizontalSpacing + width > availableWidth + 0.5 {
                rows.append(currentRow)
                currentRow = [view]
                currentRowWidth = width
            } else {
                if !currentRow.isEmpty {
                    currentRowWidth += horizontalSpacing
                }
                currentRow.append(view)
                currentRowWidth += width
            }
        }

        if !currentRow.isEmpty {
            rows.append(currentRow)
        }
        return rows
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
