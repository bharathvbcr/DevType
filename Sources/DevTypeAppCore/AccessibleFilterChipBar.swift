import AppKit
import ExpanderEngine

extension ThemedButton: AccessibleRadioChoiceControl {}

private final class FilterChipActionTarget: NSObject {
    var onTap: ((Int) -> Void)?

    @objc func handleTap(_ sender: NSButton) {
        onTap?(sender.tag)
    }
}

/// Shared horizontal filter chip bar with `.radioGroup` accessibility semantics,
/// `AccessibleRadioChoiceControl` chips, `ThemeReactive` styling with
/// `differentiateWithoutColor` support, and VoiceOver filter announcements.
final class AccessibleFilterChipBar<Filter: Hashable>: NSView, ThemeReactive {
    struct Item: Equatable {
        let filter: Filter
        let title: String
        let count: Int
        let accessibilityLabel: String
        let minWidth: CGFloat

        init(
            filter: Filter,
            title: String,
            count: Int,
            accessibilityLabel: String? = nil,
            minWidth: CGFloat = 56
        ) {
            self.filter = filter
            self.title = title
            self.count = count
            self.accessibilityLabel = accessibilityLabel ?? title
            self.minWidth = minWidth
        }
    }

    let stackView = NSStackView()
    private let actionTarget = FilterChipActionTarget()
    private var entries: [(item: Item, button: ThemedButton)] = []
    private var lastSnapshot: ThemeSnapshot = ThemeSnapshot.currentFromSystem()

    private(set) var selectedFilter: Filter?

    /// Ordered chip buttons for `KeyViewLoopCoordinator` registration.
    var chipButtons: [ThemedButton] {
        entries.map(\.button)
    }

    var items: [Item] {
        entries.map(\.item)
    }

    /// Called when the user activates a filter chip.
    var onSelect: ((Filter) -> Void)?

    /// Formats the localized VoiceOver announcement emitted whenever selection changes.
    var announcementFormatter: ((Item) -> String)?

    init(
        accessibilityLabel: String,
        announcementFormatter: ((Item) -> String)? = nil,
        onSelect: ((Filter) -> Void)? = nil
    ) {
        self.announcementFormatter = announcementFormatter
        self.onSelect = onSelect
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false

        stackView.orientation = .horizontal
        stackView.spacing = 6
        stackView.alignment = .centerY
        stackView.translatesAutoresizingMaskIntoConstraints = false
        stackView.setAccessibilityRole(.radioGroup)
        stackView.setAccessibilityLabel(accessibilityLabel)
        addSubview(stackView)

        NSLayoutConstraint.activate([
            stackView.leadingAnchor.constraint(equalTo: leadingAnchor),
            stackView.trailingAnchor.constraint(equalTo: trailingAnchor),
            stackView.topAnchor.constraint(equalTo: topAnchor),
            stackView.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])

        actionTarget.onTap = { [weak self] index in
            self?.handleChipTap(at: index)
        }

        ThemeEngine.shared.register(self, applyImmediately: false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func setAccessibilityGroupLabel(_ label: String) {
        stackView.setAccessibilityLabel(label)
    }

    func setItems(_ items: [Item], selected: Filter) {
        entries.removeAll()
        for subview in stackView.arrangedSubviews {
            stackView.removeArrangedSubview(subview)
            subview.removeFromSuperview()
        }

        if items.contains(where: { $0.filter == selected }) {
            selectedFilter = selected
        } else {
            selectedFilter = items.first?.filter
        }

        for (index, item) in items.enumerated() {
            let isSelected = (item.filter == selectedFilter)
            let btn = ThemedButton(
                background: nil,
                borderWidth: 1,
                cornerRadius: 11
            )
            btn.title = item.title
            btn.target = actionTarget
            btn.action = #selector(FilterChipActionTarget.handleTap(_:))
            btn.tag = index
            btn.isBordered = false
            btn.dtBindFont(style: .caption2, weight: .semibold)
            btn.configureRadioChoiceAccessibility(
                label: item.accessibilityLabel,
                isSelected: isSelected
            )
            btn.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                btn.heightAnchor.constraint(greaterThanOrEqualToConstant: 24),
                btn.widthAnchor.constraint(greaterThanOrEqualToConstant: item.minWidth)
            ])
            stackView.addArrangedSubview(btn)
            entries.append((item: item, button: btn))
        }

        refreshChipStyles()
    }

    func select(_ filter: Filter, announce: Bool = true) {
        guard let targetEntry = entries.first(where: { $0.item.filter == filter }) else {
            return
        }
        let changed = (selectedFilter != filter)
        selectedFilter = filter
        refreshChipStyles()
        if changed, announce, let message = announcementFormatter?(targetEntry.item), !message.isEmpty {
            DevTypeAccessibility.announce(message)
        }
    }

    func applyTheme(_ snapshot: ThemeSnapshot) {
        lastSnapshot = snapshot
        refreshChipStyles()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshChipStyles()
    }

    private func handleChipTap(at index: Int) {
        guard entries.indices.contains(index) else { return }
        let chosen = entries[index].item.filter
        select(chosen, announce: true)
        onSelect?(chosen)
    }

    private func refreshChipStyles() {
        dtPerformWithEffectiveAppearance {
            applyChipStyles()
        }
    }

    private func applyChipStyles() {
        let snapshot = lastSnapshot
        let differentiateWithoutColor = DevTypeAccessibility.differentiateWithoutColorOverride
            ?? snapshot.differentiateWithoutColor
        let selectedFont = snapshot.font(for: .caption2, weight: .semibold)
        let unselectedFont = snapshot.font(for: .caption2, weight: .medium)

        for (item, btn) in entries {
            let selected = (item.filter == selectedFilter)
            btn.state = selected ? .on : .off
            btn.updateRadioChoiceAccessibilitySelection(selected)

            let trimmedTitle = item.title.trimmingCharacters(in: .whitespaces)
            if selected {
                btn.backgroundColorProvider = { DevTypeTheme.accent.withAlphaComponent(0.22) }
                btn.borderColorProvider = { DevTypeTheme.accent.withAlphaComponent(0.55) }
                btn.layer?.borderWidth = snapshot.strongBorderWidth
                btn.contentTintColor = DevTypeTheme.textPrimary
                if differentiateWithoutColor {
                    btn.image = DevTypeTheme.tintedSymbol(
                        "checkmark",
                        size: snapshot.scaled(10),
                        weight: .bold,
                        color: DevTypeTheme.textPrimary
                    )
                    btn.imagePosition = .imageLeading
                    btn.imageHugsTitle = true
                } else {
                    btn.image = nil
                    btn.imagePosition = .noImage
                }
                btn.attributedTitle = NSAttributedString(
                    string: "  \(trimmedTitle)  ",
                    attributes: [
                        .font: selectedFont,
                        .foregroundColor: DevTypeTheme.textPrimary
                    ]
                )
            } else {
                btn.backgroundColorProvider = { DevTypeTheme.cardBackground }
                btn.borderColorProvider = { DevTypeTheme.hairline }
                btn.layer?.borderWidth = snapshot.borderWidth
                btn.contentTintColor = DevTypeTheme.textSecondary
                btn.image = nil
                btn.imagePosition = .noImage
                btn.attributedTitle = NSAttributedString(
                    string: "  \(trimmedTitle)  ",
                    attributes: [
                        .font: unselectedFont,
                        .foregroundColor: DevTypeTheme.textSecondary
                    ]
                )
            }
        }
    }
}
