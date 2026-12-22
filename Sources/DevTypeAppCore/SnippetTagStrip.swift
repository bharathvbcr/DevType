import AppKit

/// The tag pills under a library row: as many whole pills as the row has room for, then "+N".
///
/// The pills used to sit in a low-priority stack view, which shares a shortage between all of its
/// children. In a narrow list column each pill lost its text and drew as an empty circle, and the
/// pills' fixed padding still pushed the row wider than its cell, over the enable switch. Here the
/// row's width decides which pills are shown, and the strip never asks the row for any width.
/// When not even one pill fits whole, the first is shortened, as long as it stays readable.
final class SnippetTagStrip: NSView, ThemeReactive {
    static let maximumVisibleTags = 3
    private static let maximumPillWidth: CGFloat = 68
    private static let minimumPillWidth: CGFloat = 48
    private static let spacing: CGFloat = 4

    /// Pill widths at the current text size, taken once per change of tags or theme. Measuring
    /// "+1", "+2" and so on rewrites the overflow pill, which must not happen on every layout.
    private struct Widths {
        let tags: [CGFloat]
        let overflow: [Int: CGFloat]
    }

    private var tags: [String] = []
    private var tagPills: [PillBadgeView] = []
    private var leadingConstraints: [ObjectIdentifier: NSLayoutConstraint] = [:]
    private var measuredWidths: Widths?
    private let overflowPill = PillBadgeView(
        text: "",
        tint: DevTypeTheme.textTertiary,
        style: .micro,
        weight: .semibold,
        truncates: false
    )

    /// Pills currently shown, in order, without the "+N" pill.
    var visibleTagPills: [PillBadgeView] {
        tagPills.filter { !$0.isHidden }
    }

    /// Text of the "+N" pill, or `nil` when every tag is shown.
    var overflowText: String? {
        overflowPill.isHidden ? nil : overflowPill.text
    }

    init() {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        adopt(overflowPill)
        overflowPill.isHidden = true
        setContentHuggingPriority(.required, for: .vertical)
        setContentCompressionResistancePriority(.required, for: .vertical)
        ThemeEngine.shared.register(self)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func applyTheme(_: ThemeSnapshot) {
        discardMeasurements()
    }

    func setTags(_ tags: [String]) {
        guard tags != self.tags else { return }
        self.tags = tags
        for pill in tagPills {
            leadingConstraints[ObjectIdentifier(pill)] = nil
            pill.removeFromSuperview()
        }
        tagPills = tags.prefix(Self.maximumVisibleTags).map { tag in
            let pill = PillBadgeView(
                text: "#\(tag)",
                tint: DevTypeTheme.textSecondary,
                style: .micro,
                weight: .medium,
                truncates: true
            )
            adopt(pill)
            return pill
        }
        discardMeasurements()
    }

    private func discardMeasurements() {
        measuredWidths = nil
        invalidateIntrinsicContentSize()
        needsLayout = true
    }

    /// Constraints place the pills and their text sizes them. A frame smaller than a pill's own
    /// padding, such as the zero frame of a hidden one, is a constraint conflict. The row speaks
    /// for the pills, so they are not accessibility elements.
    private func adopt(_ pill: PillBadgeView) {
        pill.dtSetAccessibilityElement(false)
        addSubview(pill)
        let leading = pill.leadingAnchor.constraint(equalTo: leadingAnchor)
        leadingConstraints[ObjectIdentifier(pill)] = leading
        NSLayoutConstraint.activate([leading, pill.centerYAnchor.constraint(equalTo: centerYAnchor)])
    }

    override var intrinsicContentSize: NSSize {
        let height = tagPills.first.map { ceil($0.fittingSize.height) } ?? 0
        return NSSize(width: NSView.noIntrinsicMetric, height: height)
    }

    override func layout() {
        let widths = measuredWidths ?? measure()
        measuredWidths = widths
        var shown = Self.visibleCount(
            pillWidths: widths.tags,
            total: tags.count,
            available: bounds.width,
            spacing: Self.spacing,
            overflowWidth: { widths.overflow[$0] ?? 0 }
        )
        var firstCap = Self.maximumPillWidth
        if shown == 0, !tagPills.isEmpty {
            let reserved = widths.overflow[tags.count - 1].map { Self.spacing + $0 } ?? 0
            let remaining = floor(bounds.width - reserved)
            if remaining >= Self.minimumPillWidth {
                firstCap = remaining
                shown = 1
            }
        }

        var x: CGFloat = 0
        for (index, pill) in tagPills.enumerated() {
            pill.isHidden = index >= shown
            guard index < shown else { continue }
            let cap = index == 0 ? firstCap : Self.maximumPillWidth
            setCap(cap, on: pill)
            place(pill, at: x)
            x += min(widths.tags[index], cap) + Self.spacing
        }
        let hidden = tags.count - shown
        let overflowWidth = widths.overflow[hidden] ?? 0
        overflowPill.isHidden = hidden == 0 || x + overflowWidth > bounds.width + 0.5
        if hidden > 0 {
            setOverflowText(hidden: hidden)
            place(overflowPill, at: x)
        }
        super.layout()
    }

    private func measure() -> Widths {
        for pill in tagPills {
            setCap(Self.maximumPillWidth, on: pill)
        }
        var overflow: [Int: CGFloat] = [:]
        for shown in 0...tagPills.count where tags.count > shown {
            let hidden = tags.count - shown
            setOverflowText(hidden: hidden)
            overflow[hidden] = ceil(overflowPill.fittingSize.width)
        }
        return Widths(tags: tagPills.map { ceil($0.fittingSize.width) }, overflow: overflow)
    }

    private func setCap(_ width: CGFloat, on pill: PillBadgeView) {
        guard pill.maximumWidth != width else { return }
        pill.maximumWidth = width
    }

    private func setOverflowText(hidden: Int) {
        let text = "+\(hidden)"
        guard overflowPill.text != text else { return }
        overflowPill.update(text: text, tint: DevTypeTheme.textTertiary)
    }

    private func place(_ pill: PillBadgeView, at x: CGFloat) {
        guard let leading = leadingConstraints[ObjectIdentifier(pill)], leading.constant != x else { return }
        leading.constant = x
    }

    /// How many leading pills fit whole, leaving room for "+N" whenever any tag stays hidden.
    static func visibleCount(
        pillWidths: [CGFloat],
        total: Int,
        available: CGFloat,
        spacing: CGFloat,
        overflowWidth: (Int) -> CGFloat
    ) -> Int {
        for count in stride(from: pillWidths.count, through: 1, by: -1) {
            var needed = pillWidths.prefix(count).reduce(0, +) + spacing * CGFloat(count - 1)
            if total > count { needed += spacing + overflowWidth(total - count) }
            if needed <= available + 0.5 { return count }
        }
        return 0
    }
}
