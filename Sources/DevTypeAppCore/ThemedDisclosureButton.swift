import AppKit

/// Reusable `CapsuleButton` disclosure control that synchronizes title, chevron symbol,
/// target view visibility, and `setAccessibilityExpanded(_:)` in a single state transition.
@MainActor
final class ThemedDisclosureButton: CapsuleButton {
    private let collapsedTitleProvider: () -> String
    private let expandedTitleProvider: () -> String
    let collapsedSymbol: String
    let expandedSymbol: String
    weak var targetView: NSView?
    var onExpandedChanged: ((Bool) -> Void)?

    var isExpanded: Bool {
        didSet {
            applyDisclosureState()
        }
    }

    init(
        collapsedTitle: @escaping () -> String,
        expandedTitle: @escaping () -> String,
        collapsedSymbol: String = "chevron.right",
        expandedSymbol: String = "chevron.down",
        style: Style = .secondary,
        targetView: NSView? = nil,
        isExpanded: Bool = false,
        onExpandedChanged: ((Bool) -> Void)? = nil
    ) {
        self.collapsedTitleProvider = collapsedTitle
        self.expandedTitleProvider = expandedTitle
        self.collapsedSymbol = collapsedSymbol
        self.expandedSymbol = expandedSymbol
        self.targetView = targetView
        self.isExpanded = isExpanded
        self.onExpandedChanged = onExpandedChanged
        super.init(
            title: isExpanded ? expandedTitle() : collapsedTitle(),
            symbol: isExpanded ? expandedSymbol : collapsedSymbol,
            style: style,
            target: nil,
            action: nil
        )
        self.target = self
        self.action = #selector(handleToggle(_:))
        applyDisclosureState()
    }

    convenience init(
        title: @escaping () -> String,
        collapsedSymbol: String = "chevron.right",
        expandedSymbol: String = "chevron.down",
        style: Style = .secondary,
        targetView: NSView? = nil,
        isExpanded: Bool = false,
        onExpandedChanged: ((Bool) -> Void)? = nil
    ) {
        self.init(
            collapsedTitle: title,
            expandedTitle: title,
            collapsedSymbol: collapsedSymbol,
            expandedSymbol: expandedSymbol,
            style: style,
            targetView: targetView,
            isExpanded: isExpanded,
            onExpandedChanged: onExpandedChanged
        )
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// Re-evaluates localized title providers and re-synchronizes chevron, target visibility,
    /// and `isAccessibilityExpanded()` state.
    func refreshPresentation() {
        applyDisclosureState()
    }

    private func applyDisclosureState() {
        let resolvedTitle = isExpanded ? expandedTitleProvider() : collapsedTitleProvider()
        title = resolvedTitle
        setSymbol(isExpanded ? expandedSymbol : collapsedSymbol)
        targetView?.isHidden = !isExpanded
        setAccessibilityExpanded(isExpanded)
    }

    @objc private func handleToggle(_ sender: Any?) {
        _ = sender
        isExpanded.toggle()
        onExpandedChanged?(isExpanded)
    }
}
