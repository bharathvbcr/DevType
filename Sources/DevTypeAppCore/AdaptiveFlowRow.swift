import AppKit

/// A flexible item that wants more than its minimum width while it has content to show. The row
/// moves it to a line with more room before it has to wrap inside itself.
@MainActor
protocol AdaptiveFlowRowSizing: NSView {
    var preferredFlowRowWidth: CGFloat { get }
}

/// Shared `ThemeReactive` container that wraps mixed control groups (labels, popups,
/// shortcut recorders, spinners, badges, buttons, and flexible `NSTextField` controls)
/// across multiple Auto Layout rows based on available width.
///
/// All child views remain permanently attached as direct subviews in reading order with
/// `translatesAutoresizingMaskIntoConstraints = false` so Auto Layout minimum widths,
/// internal subview constraints, `WindowFocusManager` KVO observers, and
/// `KeyViewLoopCoordinator` tab order stay invariant across single-row and wrapped states.
@MainActor
final class AdaptiveFlowRow: NSView, ThemeReactive {
    private static let flexibleTextFieldHuggingPriority = NSLayoutConstraint.Priority(240)
    private static let flexibleRowTrailingPriority = NSLayoutConstraint.Priority(245)
    /// A row holding one item cannot wrap further, so that item sets the row's minimum width.
    private static let rowTrailingClampPriority = NSLayoutConstraint.Priority(999)
    /// A row holding several items must yield to its container, or it pins the container to its
    /// unwrapped width and never learns that it should wrap. Below `.windowSizeStayPut` (500).
    private static let wrappableRowTrailingClampPriority = NSLayoutConstraint.Priority(490)
    private static let rowHeightHuggingPriority = NSLayoutConstraint.Priority(260)

    private(set) var arrangedViews: [NSView]
    private let horizontalSpacing: CGFloat
    private let rowSpacing: CGFloat

    private var rowGuides: [NSLayoutGuide] = []
    private var activeRowConstraints: [NSLayoutConstraint] = []
    private var appliedRowIdentifiers: [[ObjectIdentifier]] = []
    private var lastLayoutWidth: CGFloat = -1
    private var rowsChangedSinceLayout = false
    private var needsPartitionRebuild = true

    private(set) var isWrapped = false
    private var activeRowCount = 0

    /// Number of active visual rows (0 when all views are hidden, 1 in single-row mode, 2+ when wrapped).
    var rowCountForTesting: Int {
        activeRowCount
    }

    init(
        views: [NSView],
        horizontalSpacing: CGFloat = 8,
        rowSpacing: CGFloat = 8
    ) {
        self.arrangedViews = views
        self.horizontalSpacing = horizontalSpacing
        self.rowSpacing = rowSpacing
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        setContentHuggingPriority(.required, for: .vertical)
        setContentCompressionResistancePriority(.required, for: .vertical)
        setContentHuggingPriority(.defaultLow, for: .horizontal)
        setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        for view in views {
            install(view)
        }

        rebuildConstraintsIfNeeded(forWidth: 0)
        ThemeEngine.shared.register(self, applyImmediately: false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func applyTheme(_ snapshot: ThemeSnapshot) {
        _ = snapshot
        invalidateLayout()
        // Items inserted after this row registered with `ThemeEngine` hear about a new text scale
        // later than the row does, so measure again on the layout pass that follows the broadcast.
        needsPartitionRebuild = true
    }

    // MARK: - Changing the arranged views

    /// Inserts `view` at `index` in reading order (clamped to the end) and re-wraps the rows.
    func insertArrangedView(_ view: NSView, at index: Int) {
        guard !arrangedViews.contains(where: { $0 === view }) else { return }
        discardRowConstraints()
        install(view)
        arrangedViews.insert(view, at: min(max(0, index), arrangedViews.count))
        invalidateLayout()
    }

    /// Removes `view` from the row and from the view hierarchy, then re-wraps the rows.
    func removeArrangedView(_ view: NSView) {
        guard let index = arrangedViews.firstIndex(where: { $0 === view }) else { return }
        discardRowConstraints()
        arrangedViews.remove(at: index)
        view.removeFromSuperview()
        invalidateLayout()
    }

    private func install(_ view: NSView) {
        view.translatesAutoresizingMaskIntoConstraints = false
        if isFlexible(view) {
            view.setContentHuggingPriority(Self.flexibleTextFieldHuggingPriority, for: .horizontal)
            view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }
        addSubview(view)
    }

    /// Forgets the applied partition. Rows are compared by object identity, and a freed view's
    /// address can be reused by its replacement, so a stale list could match and skip the rebuild.
    private func discardRowConstraints() {
        NSLayoutConstraint.deactivate(activeRowConstraints)
        activeRowConstraints.removeAll()
        appliedRowIdentifiers = []
    }

    /// Recomputes row wrapping after child `isHidden` flags, titles, popup items, or text scale change.
    func invalidateLayout() {
        needsPartitionRebuild = true
        rebuildConstraintsIfNeeded(forWidth: max(0, bounds.width))
        needsUpdateConstraints = true
        needsLayout = true
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        let width = max(0, newSize.width)
        if needsPartitionRebuild || abs(width - lastLayoutWidth) > 0.5 {
            rebuildConstraintsIfNeeded(forWidth: width)
        }
    }

    override func layout() {
        let width = max(0, bounds.width)
        if needsPartitionRebuild || abs(width - lastLayoutWidth) > 0.5 {
            rebuildConstraintsIfNeeded(forWidth: width)
        }
        super.layout()
        requestSuperviewLayoutIfNeeded()
    }

    /// Asks the superview for one more pass after the rows changed, so this view and the ones
    /// below it move to the new height. The width arrives while the superview is laying out, and
    /// a request made then is cleared when it finishes. `layout()` runs after that, so this one
    /// holds. It ends by itself: the next pass finds the same rows and changes nothing.
    private func requestSuperviewLayoutIfNeeded() {
        guard rowsChangedSinceLayout else { return }
        rowsChangedSinceLayout = false
        superview?.needsLayout = true
    }

    // MARK: - Row computation and Auto Layout constraints

    private func rebuildConstraintsIfNeeded(forWidth availableWidth: CGFloat) {
        lastLayoutWidth = availableWidth
        needsPartitionRebuild = false

        let visibleViews = arrangedViews.filter { !$0.isHidden }
        let rows = computeRows(for: visibleViews, availableWidth: availableWidth)
        let rowIdentifiers = rows.map { $0.map(ObjectIdentifier.init) }

        isWrapped = rows.count > 1
        activeRowCount = rows.count

        guard rowIdentifiers != appliedRowIdentifiers || activeRowConstraints.isEmpty else {
            return
        }

        NSLayoutConstraint.deactivate(activeRowConstraints)
        activeRowConstraints.removeAll()
        for guide in rowGuides {
            removeLayoutGuide(guide)
        }
        rowGuides.removeAll()

        appliedRowIdentifiers = rowIdentifiers
        rowsChangedSinceLayout = true
        needsLayout = true

        guard !rows.isEmpty else {
            let zeroHeight = heightAnchor.constraint(equalToConstant: 0)
            activeRowConstraints = [zeroHeight]
            NSLayoutConstraint.activate(activeRowConstraints)
            invalidateIntrinsicContentSize()
            superview?.needsLayout = true
            return
        }

        var newConstraints: [NSLayoutConstraint] = []
        var previousGuide: NSLayoutGuide?

        for (rowIndex, rowViews) in rows.enumerated() {
            let guide = NSLayoutGuide()
            guide.identifier = NSUserInterfaceItemIdentifier("AdaptiveFlowRow.row.\(rowIndex)")
            addLayoutGuide(guide)
            rowGuides.append(guide)

            newConstraints.append(guide.leadingAnchor.constraint(equalTo: leadingAnchor))
            newConstraints.append(guide.trailingAnchor.constraint(equalTo: trailingAnchor))
            if let previousGuide {
                newConstraints.append(guide.topAnchor.constraint(equalTo: previousGuide.bottomAnchor, constant: rowSpacing))
            } else {
                newConstraints.append(guide.topAnchor.constraint(equalTo: topAnchor))
            }
            if rowIndex == rows.count - 1 {
                newConstraints.append(guide.bottomAnchor.constraint(equalTo: bottomAnchor))
            }

            // A row is as tall as its tallest item. The items only bound it from below, so in a
            // container with height to spare the rows would otherwise drift apart and take it.
            let snug = guide.heightAnchor.constraint(equalToConstant: 0)
            snug.priority = Self.rowHeightHuggingPriority
            newConstraints.append(snug)

            let rowHasFlexibleView = rowViews.contains { isFlexible($0) }

            for (itemIndex, view) in rowViews.enumerated() {
                newConstraints.append(view.centerYAnchor.constraint(equalTo: guide.centerYAnchor))
                newConstraints.append(view.topAnchor.constraint(greaterThanOrEqualTo: guide.topAnchor))
                newConstraints.append(view.bottomAnchor.constraint(lessThanOrEqualTo: guide.bottomAnchor))

                // Auto Layout positions alignment rects, and a label's frame reaches past its
                // alignment rect. Inset the row ends so no frame lands outside the row.
                if itemIndex == 0 {
                    newConstraints.append(view.leadingAnchor.constraint(
                        equalTo: guide.leadingAnchor,
                        constant: view.alignmentRectInsets.left
                    ))
                } else {
                    newConstraints.append(
                        view.leadingAnchor.constraint(
                            equalTo: rowViews[itemIndex - 1].trailingAnchor,
                            constant: horizontalSpacing
                        )
                    )
                }

                if itemIndex == rowViews.count - 1 {
                    let trailingInset = view.alignmentRectInsets.right
                    let trailingClamp = view.trailingAnchor.constraint(
                        lessThanOrEqualTo: guide.trailingAnchor,
                        constant: -trailingInset
                    )
                    trailingClamp.priority = rowViews.count > 1
                        ? Self.wrappableRowTrailingClampPriority
                        : Self.rowTrailingClampPriority
                    newConstraints.append(trailingClamp)

                    if rowHasFlexibleView {
                        let trailingFill = view.trailingAnchor.constraint(
                            equalTo: guide.trailingAnchor,
                            constant: -trailingInset
                        )
                        trailingFill.priority = Self.flexibleRowTrailingPriority
                        newConstraints.append(trailingFill)
                    }
                }
            }

            previousGuide = guide
        }

        activeRowConstraints = newConstraints
        NSLayoutConstraint.activate(activeRowConstraints)
        invalidateIntrinsicContentSize()
        superview?.needsLayout = true
    }

    private func computeRows(for visibleViews: [NSView], availableWidth: CGFloat) -> [[NSView]] {
        guard !visibleViews.isEmpty else { return [] }
        if availableWidth <= 0 || visibleViews.count <= 1 {
            return [visibleViews]
        }

        var rows: [[NSView]] = []
        var currentRow: [NSView] = []
        var currentWidth: CGFloat = 0

        for view in visibleViews {
            let itemWidth = preferredWidth(for: view)
            let trailingInset = view.alignmentRectInsets.right
            if !currentRow.isEmpty,
               currentWidth + horizontalSpacing + itemWidth + trailingInset > availableWidth + 0.5 {
                rows.append(currentRow)
                currentRow = [view]
                currentWidth = view.alignmentRectInsets.left + itemWidth
            } else {
                currentWidth += currentRow.isEmpty ? view.alignmentRectInsets.left : horizontalSpacing
                currentRow.append(view)
                currentWidth += itemWidth
            }
        }

        if !currentRow.isEmpty {
            rows.append(currentRow)
        }
        return rows
    }

    private func preferredWidth(for view: NSView) -> CGFloat {
        let constraintMinWidth = explicitMinimumWidth(for: view)
        if isFlexible(view) {
            let minimum = constraintMinWidth > 0 ? constraintMinWidth : 160
            return max(minimum, (view as? AdaptiveFlowRowSizing)?.preferredFlowRowWidth ?? 0)
        }
        let intrinsic = view.intrinsicContentSize.width
        let naturalWidth: CGFloat
        if intrinsic != NSView.noIntrinsicMetric, intrinsic > 0 {
            naturalWidth = ceil(intrinsic)
        } else {
            naturalWidth = max(0, ceil(view.fittingSize.width))
        }
        return max(constraintMinWidth, naturalWidth)
    }

    private func explicitMinimumWidth(for view: NSView) -> CGFloat {
        var minimum: CGFloat = 0
        for constraint in view.constraints where constraint.isActive {
            guard constraint.firstItem === view,
                  constraint.firstAttribute == .width,
                  constraint.secondItem == nil else {
                continue
            }
            if constraint.relation == .equal || constraint.relation == .greaterThanOrEqual {
                minimum = max(minimum, ceil(constraint.constant))
            }
        }
        return minimum
    }

    private func isFlexible(_ view: NSView) -> Bool {
        guard let textField = view as? NSTextField, textField.isEditable else {
            return false
        }
        return !hasFixedWidthConstraint(for: textField)
    }

    private func hasFixedWidthConstraint(for view: NSView) -> Bool {
        view.constraints.contains { constraint in
            constraint.isActive
                && constraint.firstItem === view
                && constraint.firstAttribute == .width
                && constraint.secondItem == nil
                && constraint.relation == .equal
        }
    }
}
