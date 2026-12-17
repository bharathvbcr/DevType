import AppKit

/// Reusable metric summary card that displays an icon, prominent value, and wrapping caption
/// inside a `GlassCardView`, while exposing itself to VoiceOver as a single grouped accessibility
/// element reading both caption and value together.
@MainActor
final class AccessibleMetricCardView: NSView {
    private let card: GlassCardView
    private let iconView = NSImageView()
    let valueLabel: NSTextField
    let captionLabel: NSTextField

    private(set) var captionText: String
    private(set) var valueText: String

    init(
        caption: String,
        value: String = "0",
        symbol: String,
        tint: NSColor = DevTypeTheme.accent
    ) {
        self.captionText = caption
        self.valueText = value
        self.card = GlassCardView(tint: tint.withAlphaComponent(0.06))
        self.valueLabel = DevTypeTheme.makeLabel(
            value,
            style: .largeTitle,
            weight: .bold,
            color: DevTypeTheme.textPrimary
        )
        self.captionLabel = DevTypeTheme.makeLabel(
            caption,
            style: .micro,
            weight: .medium,
            color: DevTypeTheme.textSecondary,
            wrapping: true
        )
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false

        card.translatesAutoresizingMaskIntoConstraints = false
        let content = card.contentView

        iconView.translatesAutoresizingMaskIntoConstraints = false
        iconView.imageScaling = .scaleProportionallyUpOrDown
        iconView.image = DevTypeTheme.tintedSymbol(symbol, size: 11, weight: .semibold, color: tint)

        valueLabel.translatesAutoresizingMaskIntoConstraints = false
        valueLabel.lineBreakMode = .byTruncatingTail
        valueLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        captionLabel.translatesAutoresizingMaskIntoConstraints = false
        captionLabel.maximumNumberOfLines = 0
        captionLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        content.addSubview(iconView)
        content.addSubview(valueLabel)
        content.addSubview(captionLabel)
        addSubview(card)

        NSLayoutConstraint.activate([
            card.topAnchor.constraint(equalTo: topAnchor),
            card.leadingAnchor.constraint(equalTo: leadingAnchor),
            card.trailingAnchor.constraint(equalTo: trailingAnchor),
            card.bottomAnchor.constraint(equalTo: bottomAnchor),

            iconView.topAnchor.constraint(equalTo: content.topAnchor, constant: 12),
            iconView.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 12),
            iconView.widthAnchor.constraint(equalToConstant: 13),
            iconView.heightAnchor.constraint(equalToConstant: 13),

            valueLabel.topAnchor.constraint(equalTo: iconView.bottomAnchor, constant: 6),
            valueLabel.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 12),
            valueLabel.trailingAnchor.constraint(lessThanOrEqualTo: content.trailingAnchor, constant: -12),

            captionLabel.topAnchor.constraint(equalTo: valueLabel.bottomAnchor, constant: 2),
            captionLabel.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 12),
            captionLabel.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -12),
            card.bottomAnchor.constraint(equalTo: captionLabel.bottomAnchor, constant: 12)
        ])

        dtHideSubviewsFromAccessibility()
        refreshAccessibility()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func setValue(_ value: String) {
        valueText = value
        valueLabel.stringValue = value
        refreshAccessibility()
    }

    func setCaption(_ caption: String) {
        captionText = caption
        captionLabel.stringValue = caption
        refreshAccessibility()
    }

    override func isAccessibilityElement() -> Bool {
        true
    }

    override func accessibilityRole() -> NSAccessibility.Role? {
        .group
    }

    override func accessibilityChildren() -> [Any]? {
        []
    }

    private func refreshAccessibility() {
        dtApplyAccessibility(
            role: .group,
            label: "\(captionText): \(valueText)",
            value: valueText,
            isElement: true
        )
    }
}

/// Adaptive equal-width card grid that renders `regularColumnCount` columns at standard text
/// scales and reflows cleanly into `compactColumnCount` columns when Dynamic Type scales up.
@MainActor
final class AdaptiveMetricGridView: NSView, ThemeReactive {
    private let outerStack = NSStackView()
    private let cards: [NSView]
    private let regularColumnCount: Int
    private let compactColumnCount: Int
    private let compactScaleThreshold: CGFloat
    private let rowSpacing: CGFloat
    private let columnSpacing: CGFloat

    private(set) var currentColumnCount: Int = 0
    private var rowStacks: [NSStackView] = []

    /// Visible row count in the current layout (e.g., 1 row at 4 columns, 2 rows at 2 columns).
    var rowCount: Int { rowStacks.count }

    init(
        cards: [NSView],
        regularColumnCount: Int = 4,
        compactColumnCount: Int = 2,
        compactScaleThreshold: CGFloat = 1.15,
        rowSpacing: CGFloat = 10,
        columnSpacing: CGFloat = 10
    ) {
        self.cards = cards
        self.regularColumnCount = max(1, regularColumnCount)
        self.compactColumnCount = max(1, compactColumnCount)
        self.compactScaleThreshold = compactScaleThreshold
        self.rowSpacing = rowSpacing
        self.columnSpacing = columnSpacing
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false

        outerStack.orientation = .vertical
        outerStack.alignment = .leading
        outerStack.spacing = rowSpacing
        outerStack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(outerStack)

        NSLayoutConstraint.activate([
            outerStack.topAnchor.constraint(equalTo: topAnchor),
            outerStack.leadingAnchor.constraint(equalTo: leadingAnchor),
            outerStack.trailingAnchor.constraint(equalTo: trailingAnchor),
            outerStack.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])

        ThemeEngine.shared.register(self)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func applyTheme(_ snapshot: ThemeSnapshot) {
        let targetColumns = resolvedColumnCount(for: snapshot)
        rebuildGridIfNeeded(columns: targetColumns)
    }

    /// Computes the column count for `snapshot`.
    func resolvedColumnCount(for snapshot: ThemeSnapshot) -> Int {
        snapshot.textScale >= compactScaleThreshold ? compactColumnCount : regularColumnCount
    }

    private func rebuildGridIfNeeded(columns: Int) {
        guard columns != currentColumnCount else { return }
        currentColumnCount = columns

        for row in rowStacks {
            for view in row.arrangedSubviews {
                row.removeArrangedSubview(view)
                view.removeFromSuperview()
            }
            outerStack.removeArrangedSubview(row)
            row.removeFromSuperview()
        }
        rowStacks.removeAll()

        guard !cards.isEmpty else {
            invalidateIntrinsicContentSize()
            needsLayout = true
            return
        }

        var index = 0
        while index < cards.count {
            let end = min(index + columns, cards.count)
            var rowViews = Array(cards[index..<end])
            while rowViews.count < columns {
                let spacer = NSView()
                spacer.translatesAutoresizingMaskIntoConstraints = false
                spacer.dtSetAccessibilityElement(false)
                rowViews.append(spacer)
            }

            let rowStack = NSStackView(views: rowViews)
            rowStack.orientation = .horizontal
            rowStack.distribution = .fillEqually
            rowStack.alignment = .top
            rowStack.spacing = columnSpacing
            rowStack.translatesAutoresizingMaskIntoConstraints = false

            outerStack.addArrangedSubview(rowStack)
            rowStack.widthAnchor.constraint(equalTo: outerStack.widthAnchor).isActive = true
            rowStacks.append(rowStack)
            index = end
        }

        invalidateIntrinsicContentSize()
        needsLayout = true
    }
}
