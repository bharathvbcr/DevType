import AppKit
import ExpanderEngine

/// One permission: icon, name, live status at the trailing edge, what it is for, and the buttons
/// that change it. Shared by Permission Recovery and the voice section of Setup.
///
/// The row pins every edge itself instead of nesting stack views. A wrapping label has no width of
/// its own to defend, so a horizontal stack was free to leave the description in a 135 pt column
/// with the status beside it and the rest of the row empty.
final class PermissionRowView: NSView {
    static let badgeSize: CGFloat = 34
    static let badgeSpacing: CGFloat = 12

    let statusLabel: NSTextField
    private let titleLabel: NSTextField
    private let descriptionLabel = AutoWrappingLabel()
    private let buttons: [CapsuleButton]
    private let buttonBar: AdaptiveButtonBar
    private var withButtons: [NSLayoutConstraint] = []
    private var withoutButtons: [NSLayoutConstraint] = []

    init(
        symbol: String,
        title: String,
        description: String,
        statusLabel: NSTextField = NSTextField(labelWithString: ""),
        buttons: [CapsuleButton]
    ) {
        self.statusLabel = statusLabel
        self.titleLabel = DevTypeTheme.makeLabel(
            title,
            style: .body,
            weight: .bold,
            color: DevTypeTheme.textPrimary
        )
        self.buttons = buttons
        self.buttonBar = AdaptiveButtonBar(trailingButtons: buttons)
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false

        let badge = IconBadgeView(symbol: symbol, tint: DevTypeTheme.accent, size: Self.badgeSize, pointSize: 15)
        descriptionLabel.dtBindFont(style: .caption2)
        descriptionLabel.textColor = DevTypeTheme.textSecondary
        statusLabel.dtBindFont(style: .caption2, weight: .bold)
        statusLabel.setContentHuggingPriority(.required, for: .horizontal)
        statusLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        for view in [badge, titleLabel, descriptionLabel, statusLabel, buttonBar] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }

        // The copy ends at whichever is lower: the icon or the last line of the description.
        let copy = NSLayoutGuide()
        addLayoutGuide(copy)
        let copyHugsDescription = copy.bottomAnchor.constraint(equalTo: descriptionLabel.bottomAnchor)
        copyHugsDescription.priority = .defaultHigh

        NSLayoutConstraint.activate([
            badge.topAnchor.constraint(equalTo: topAnchor),
            badge.leadingAnchor.constraint(equalTo: leadingAnchor),

            titleLabel.topAnchor.constraint(equalTo: topAnchor),
            titleLabel.leadingAnchor.constraint(equalTo: badge.trailingAnchor, constant: Self.badgeSpacing),
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: statusLabel.leadingAnchor, constant: -12),

            statusLabel.firstBaselineAnchor.constraint(equalTo: titleLabel.firstBaselineAnchor),
            statusLabel.trailingAnchor.constraint(equalTo: trailingAnchor),

            descriptionLabel.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 2),
            descriptionLabel.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
            descriptionLabel.trailingAnchor.constraint(equalTo: trailingAnchor),

            copy.topAnchor.constraint(equalTo: topAnchor),
            copy.leadingAnchor.constraint(equalTo: leadingAnchor),
            copy.trailingAnchor.constraint(equalTo: trailingAnchor),
            copy.bottomAnchor.constraint(greaterThanOrEqualTo: badge.bottomAnchor),
            copy.bottomAnchor.constraint(greaterThanOrEqualTo: descriptionLabel.bottomAnchor),
            copyHugsDescription,

            buttonBar.leadingAnchor.constraint(equalTo: leadingAnchor),
            buttonBar.trailingAnchor.constraint(equalTo: trailingAnchor)
        ])
        withButtons = [
            buttonBar.topAnchor.constraint(equalTo: copy.bottomAnchor, constant: 10),
            buttonBar.bottomAnchor.constraint(equalTo: bottomAnchor)
        ]
        withoutButtons = [
            buttonBar.topAnchor.constraint(equalTo: copy.bottomAnchor),
            copy.bottomAnchor.constraint(equalTo: bottomAnchor)
        ]
        setCopy(title: title, description: description)
        buttonsDidChange()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// §5.1: the row is one meaningful unit, so VoiceOver hears "Accessibility, granted" and
    /// "Request — Accessibility" rather than loose labels.
    func setCopy(title: String, description: String) {
        titleLabel.stringValue = title
        descriptionLabel.stringValue = description
        statusLabel.setAccessibilityLabel(title)
        for button in buttons {
            button.accessibilityLabelProvider = { "\($0) — \(title)" }
        }
    }

    func setStatus(_ text: String, color: NSColor) {
        statusLabel.stringValue = text
        statusLabel.textColor = color
        statusLabel.setAccessibilityValue(text)
    }

    /// Call after changing a button's title or `isHidden`. A row with no visible button takes no
    /// space for one.
    func buttonsDidChange() {
        let hasButtons = buttons.contains { !$0.isHidden }
        buttonBar.isHidden = !hasButtons
        NSLayoutConstraint.deactivate(hasButtons ? withoutButtons : withButtons)
        NSLayoutConstraint.activate(hasButtons ? withButtons : withoutButtons)
        buttonBar.invalidateLayout()
    }
}
