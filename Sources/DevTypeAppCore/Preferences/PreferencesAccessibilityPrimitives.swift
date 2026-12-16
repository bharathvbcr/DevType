import AppKit

// MARK: - Accessible Preferences Primitives

/// Reusable Preferences slider row that keeps the visible formatted readout and
/// VoiceOver `accessibilityValueDescription` synchronized on every load or drag.
final class AccessibleSliderRow: PreferenceRowView {

    let slider: NSSlider
    let valueLabel: NSTextField
    let titleLabel: NSTextField?

    private let formatValue: (Double) -> String
    private weak var externalTarget: AnyObject?
    private let externalAction: Selector?
    private let onValueChanged: ((Double) -> Void)?

    init(
        title: String? = nil,
        accessibilityLabel: String? = nil,
        slider: NSSlider = NSSlider(),
        valueLabel: NSTextField = DevTypeTheme.makeLabel(
            "",
            style: .caption2,
            family: .monospaced,
            color: DevTypeTheme.textSecondary
        ),
        range: ClosedRange<Double>,
        value: Double? = nil,
        sliderWidth: CGFloat? = nil,
        valueLabelWidth: CGFloat = 52,
        numberOfTickMarks: Int = 0,
        tickMarkPosition: NSSlider.TickMarkPosition = .below,
        allowsTickMarkValuesOnly: Bool = false,
        titleStyle: DevTypeTextStyle = .footnote,
        titleWeight: NSFont.Weight = .semibold,
        target: AnyObject? = nil,
        action: Selector? = nil,
        onValueChanged: ((Double) -> Void)? = nil,
        formatValue: @escaping (Double) -> String
    ) {
        self.slider = slider
        self.valueLabel = valueLabel
        self.formatValue = formatValue
        self.externalTarget = target
        self.externalAction = action
        self.onValueChanged = onValueChanged

        if let title {
            let label = DevTypeTheme.makeLabel(
                title,
                style: titleStyle,
                weight: titleWeight,
                color: DevTypeTheme.textPrimary
            )
            label.translatesAutoresizingMaskIntoConstraints = false
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            self.titleLabel = label
        } else {
            self.titleLabel = nil
        }

        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false

        let resolvedAccessibilityLabel = accessibilityLabel ?? title ?? ""
        slider.translatesAutoresizingMaskIntoConstraints = false
        slider.minValue = range.lowerBound
        slider.maxValue = range.upperBound
        slider.isContinuous = true
        slider.controlSize = .small
        slider.numberOfTickMarks = numberOfTickMarks
        slider.tickMarkPosition = tickMarkPosition
        slider.allowsTickMarkValuesOnly = allowsTickMarkValuesOnly
        slider.setAccessibilityLabel(resolvedAccessibilityLabel)
        slider.target = self
        slider.action = #selector(sliderDidChange(_:))

        valueLabel.translatesAutoresizingMaskIntoConstraints = false
        valueLabel.alignment = .right
        valueLabel.setContentHuggingPriority(.required, for: .horizontal)
        valueLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        if let titleLabel {
            addSubview(titleLabel)
            addSubview(slider)
            addSubview(valueLabel)
            NSLayoutConstraint.activate([
                titleLabel.leadingAnchor.constraint(equalTo: leadingAnchor),
                titleLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
                titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: slider.leadingAnchor, constant: -12),
                slider.widthAnchor.constraint(equalToConstant: sliderWidth ?? 190),
                slider.centerYAnchor.constraint(equalTo: centerYAnchor),
                slider.trailingAnchor.constraint(equalTo: valueLabel.leadingAnchor, constant: -10),
                valueLabel.widthAnchor.constraint(equalToConstant: valueLabelWidth),
                valueLabel.trailingAnchor.constraint(equalTo: trailingAnchor),
                valueLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
                heightAnchor.constraint(greaterThanOrEqualToConstant: 26)
            ])
        } else {
            addSubview(slider)
            addSubview(valueLabel)
            var constraints: [NSLayoutConstraint] = [
                slider.leadingAnchor.constraint(equalTo: leadingAnchor),
                slider.centerYAnchor.constraint(equalTo: centerYAnchor),
                slider.trailingAnchor.constraint(equalTo: valueLabel.leadingAnchor, constant: -10),
                valueLabel.widthAnchor.constraint(equalToConstant: valueLabelWidth),
                valueLabel.trailingAnchor.constraint(equalTo: trailingAnchor),
                valueLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
                heightAnchor.constraint(greaterThanOrEqualToConstant: 24)
            ]
            if let sliderWidth {
                constraints.append(slider.widthAnchor.constraint(equalToConstant: sliderWidth))
            }
            NSLayoutConstraint.activate(constraints)
        }

        setValue(value ?? range.lowerBound)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// Sets the slider value (clamped to its configured range) and atomically updates
    /// both `valueLabel.stringValue` and `slider.accessibilityValueDescription()`.
    func setValue(_ value: Double) {
        let clamped = min(max(value, slider.minValue), slider.maxValue)
        slider.doubleValue = clamped
        syncValueDescription()
    }

    /// Recomputes and applies the formatted value label and VoiceOver value description
    /// from the slider's current `doubleValue`.
    func syncValueDescription() {
        let formatted = formatValue(slider.doubleValue)
        valueLabel.stringValue = formatted
        slider.setAccessibilityValueDescription(formatted)
    }

    @objc private func sliderDidChange(_ sender: NSSlider) {
        syncValueDescription()
        onValueChanged?(sender.doubleValue)
        if let externalAction, let targetObject = externalTarget as? NSObject {
            _ = targetObject.perform(externalAction, with: sender)
        }
    }
}

/// Reusable horizontal `.radioGroup` stack of `CapsuleButton` chips conforming to
/// `AccessibleRadioChoiceControl`. Updates both visual `.primary`/`.secondary` styling
/// and numeric `0`/`1` `accessibilityValue` from a single selection setter.
final class AccessibleChipRadioGroup: NSStackView {

    struct Item: Equatable {
        let id: String
        let title: String
    }

    private(set) var buttons: [CapsuleButton] = []
    private(set) var buttonsByID: [String: CapsuleButton] = [:]
    private(set) var selectedID: String?
    var onSelect: ((String) -> Void)?

    init(
        items: [Item],
        accessibilityLabel: String,
        selectedID: String? = nil,
        spacing: CGFloat = 6,
        fontStyle: DevTypeTextStyle = .caption,
        fontWeight: NSFont.Weight = .medium,
        onSelect: ((String) -> Void)? = nil
    ) {
        self.onSelect = onSelect
        super.init(frame: .zero)
        orientation = .horizontal
        self.spacing = spacing
        translatesAutoresizingMaskIntoConstraints = false
        setAccessibilityRole(NSAccessibility.Role.radioGroup)
        setAccessibilityLabel(accessibilityLabel)

        for item in items {
            let chip = CapsuleButton(
                title: item.title,
                style: .secondary,
                target: self,
                action: #selector(chipTapped(_:))
            )
            chip.identifier = NSUserInterfaceItemIdentifier(item.id)
            chip.dtBindFont(style: fontStyle, weight: fontWeight)
            chip.configureRadioChoiceAccessibility(label: item.title, isSelected: false)
            buttons.append(chip)
            buttonsByID[item.id] = chip
        }
        setViews(buttons, in: .leading)
        select(selectedID)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// Updates both visual button style and VoiceOver radio selection state (`0`/`1`)
    /// for every chip in the group. Pass `nil` when no chip is active.
    func select(_ id: String?) {
        selectedID = id
        for (itemID, button) in buttonsByID {
            let isSelected = (itemID == id)
            button.style = isSelected ? .primary : .secondary
            button.updateRadioChoiceAccessibilitySelection(isSelected)
        }
    }

    @objc private func chipTapped(_ sender: CapsuleButton) {
        guard let id = sender.identifier?.rawValue else { return }
        select(id)
        onSelect?(id)
    }
}

/// Reusable three-column inventory row backed by `RowAccessibilityDescriptor` so
/// asynchronous status updates atomically refresh both the visible status label
/// and the parent row's composite VoiceOver `accessibilityLabel`.
final class AccessibleInventoryRow: NSStackView {

    let nameLabel: NSTextField
    let sourceLabel: NSTextField
    let statusLabel: NSTextField

    init(
        name: String,
        source: String,
        statusText: String,
        statusColor: NSColor,
        detail: String? = nil
    ) {
        self.nameLabel = DevTypeTheme.makeLabel(
            name,
            style: .caption2,
            weight: .medium,
            color: DevTypeTheme.textPrimary
        )
        self.nameLabel.lineBreakMode = .byTruncatingTail

        self.sourceLabel = DevTypeTheme.makeLabel(
            source,
            style: .micro,
            color: DevTypeTheme.textSecondary
        )

        self.statusLabel = DevTypeTheme.makeLabel(
            statusText,
            style: .micro,
            weight: .medium,
            color: statusColor
        )
        self.statusLabel.lineBreakMode = .byTruncatingTail

        super.init(frame: .zero)
        orientation = .horizontal
        alignment = .centerY
        spacing = 10
        edgeInsets = NSEdgeInsets(top: 6, left: 10, bottom: 6, right: 10)
        translatesAutoresizingMaskIntoConstraints = false

        sourceLabel.widthAnchor.constraint(equalToConstant: 76).isActive = true
        statusLabel.widthAnchor.constraint(greaterThanOrEqualToConstant: 176).isActive = true
        nameLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
        statusLabel.setContentHuggingPriority(.defaultHigh, for: .horizontal)

        setViews([nameLabel, sourceLabel, statusLabel], in: .leading)
        heightAnchor.constraint(greaterThanOrEqualToConstant: 32).isActive = true

        updateStatus(text: statusText, color: statusColor, detail: detail)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// Atomically updates the visible status text, tint, tooltip, and the row's
    /// composite VoiceOver `RowAccessibilityDescriptor`.
    func updateStatus(text: String, color: NSColor, detail: String? = nil) {
        statusLabel.stringValue = text
        statusLabel.textColor = color
        statusLabel.toolTip = detail
        dtApplyRowAccessibility(
            RowAccessibilityDescriptor(
                role: .row,
                label: "\(nameLabel.stringValue), \(sourceLabel.stringValue), \(text)",
                help: detail
            )
        )
    }
}

/// Reusable `CapsuleButton` disclosure control that couples title, chevron symbol,
/// target container visibility, and `setAccessibilityExpanded(_:)` into one
/// `isExpanded` state property.
final class AccessibleDisclosureButton: CapsuleButton {

    let collapsedTitle: String
    let expandedTitle: String
    let collapsedSymbol: String
    let expandedSymbol: String
    weak var targetContainer: NSView?
    var onExpandedChanged: ((Bool) -> Void)?

    var isExpanded: Bool {
        didSet {
            applyExpandedState()
        }
    }

    init(
        collapsedTitle: String,
        expandedTitle: String,
        collapsedSymbol: String = "chevron.right",
        expandedSymbol: String = "chevron.down",
        style: Style = .secondary,
        targetContainer: NSView? = nil,
        isExpanded: Bool = false,
        onExpandedChanged: ((Bool) -> Void)? = nil
    ) {
        self.collapsedTitle = collapsedTitle
        self.expandedTitle = expandedTitle
        self.collapsedSymbol = collapsedSymbol
        self.expandedSymbol = expandedSymbol
        self.targetContainer = targetContainer
        self.isExpanded = isExpanded
        self.onExpandedChanged = onExpandedChanged
        super.init(
            title: isExpanded ? expandedTitle : collapsedTitle,
            symbol: isExpanded ? expandedSymbol : collapsedSymbol,
            style: style,
            target: nil,
            action: nil
        )
        self.target = self
        self.action = #selector(handleToggle(_:))
        applyExpandedState()
    }

    private func applyExpandedState() {
        title = isExpanded ? expandedTitle : collapsedTitle
        setSymbol(isExpanded ? expandedSymbol : collapsedSymbol)
        targetContainer?.isHidden = !isExpanded
        setAccessibilityExpanded(isExpanded)
    }

    @objc private func handleToggle(_ sender: Any?) {
        isExpanded.toggle()
        onExpandedChanged?(isExpanded)
    }
}

/// Testable status announcement helper for Preferences panes that delegates to
/// `DevTypeAccessibility.announce(_:priority:)` without duplicating suppression
/// rules for dictation capture or speech playback.
@MainActor
final class PreferencesStatusAnnouncer {

    typealias Poster = (String, NSAccessibilityPriorityLevel) -> Void

    private let poster: Poster
    private var lastAnnouncedMessage: String?

    init(
        poster: @escaping Poster = { message, priority in
            DevTypeAccessibility.announce(message, priority: priority)
        }
    ) {
        self.poster = poster
    }

    func announce(
        _ message: String,
        priority: NSAccessibilityPriorityLevel = .medium,
        deduplicate: Bool = true
    ) {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if deduplicate, lastAnnouncedMessage == trimmed {
            return
        }
        lastAnnouncedMessage = trimmed
        poster(trimmed, priority)
    }

    func reset() {
        lastAnnouncedMessage = nil
    }
}
