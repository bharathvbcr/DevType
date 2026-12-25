import AppKit
import ExpanderEngine

/// Passive, non-focus-stealing ghost-text pill anchored beside the active text caret.
///
/// Follows `ToastPanel`'s non-activating panel contract (`canBecomeKey == false`,
/// `canBecomeMain == false`, `ignoresMouseEvents == true`) and orders solely through
/// `WindowOrdering.orderNonActivatingFront`, leaving host-app keyboard focus and
/// `EventTapEngine` snippet matching completely untouched.
final class GhostTextHUDPanel: NSPanel {
    /// Maximum width of the passive ghost-text pill before truncating with an ellipsis.
    static let maxPillWidth: CGFloat = 320
    static let minPillHeight: CGFloat = 30
    static let suggestionCharacterLimit = 72

    // Never key, never main: passive overlays must never steal focus from the host editor.
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    private let glass: GlassContainerView
    private let suggestionLabel: NSTextField
    private let tabBadge: PillBadgeView
    private let maxWidthConstraint: NSLayoutConstraint

    /// Records whether the most recent positioning pass anchored to a resolved caret rect
    /// (`true`) or fell back to `FloatingPanelChrome.positionNearTop` (`false`).
    private(set) var didAnchorToCaret = false

    init(loc: LocalizationManager = .shared) {
        let initialSize = NSSize(width: 180, height: Self.minPillHeight)
        glass = GlassContainerView(
            cornerRadius: DevTypeTheme.Radius.card,
            tint: DevTypeTheme.accent.withAlphaComponent(0.08),
            material: .popover,
            showsBorder: true
        )
        suggestionLabel = DevTypeTheme.makeLabel(
            "",
            style: .callout,
            weight: .regular,
            color: DevTypeTheme.textSecondary
        )
        tabBadge = PillBadgeView(
            text: loc.s("ai.ghost.tabHint"),
            tint: DevTypeTheme.accent
        )
        maxWidthConstraint = glass.widthAnchor.constraint(lessThanOrEqualToConstant: Self.maxPillWidth)

        super.init(
            contentRect: NSRect(origin: .zero, size: initialSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        DevTypeTheme.styleFloatingPanel(self)
        level = .floating
        ignoresMouseEvents = true
        hidesOnDeactivate = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]

        buildContent()
    }

    private func buildContent() {
        let root = glass.contentView

        suggestionLabel.translatesAutoresizingMaskIntoConstraints = false
        suggestionLabel.lineBreakMode = .byTruncatingTail
        suggestionLabel.maximumNumberOfLines = 1
        suggestionLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        tabBadge.translatesAutoresizingMaskIntoConstraints = false
        tabBadge.setContentHuggingPriority(.required, for: .horizontal)
        tabBadge.setContentCompressionResistancePriority(.required, for: .horizontal)

        let stack = NSStackView(views: [suggestionLabel, tabBadge])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false

        root.addSubview(stack)
        NSLayoutConstraint.activate([
            maxWidthConstraint,
            glass.heightAnchor.constraint(greaterThanOrEqualToConstant: Self.minPillHeight),

            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 10),
            stack.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -8),
            stack.topAnchor.constraint(equalTo: root.topAnchor, constant: 5),
            stack.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -5)
        ])

        contentView = glass
    }

    /// Updates the displayed ghost-text suggestion and recalculates the pill's fitting size.
    func updateSuggestion(_ suggestion: String, loc: LocalizationManager = .shared) {
        let displayText = Self.clampedDisplayText(suggestion)
        suggestionLabel.stringValue = displayText
        tabBadge.update(text: loc.s("ai.ghost.tabHint"), tint: DevTypeTheme.accent)
        setAccessibilityLabel(displayText)

        let maxWidth = ThemeEngine.currentSnapshot.scaled(Self.maxPillWidth)
        maxWidthConstraint.constant = maxWidth
        glass.layoutSubtreeIfNeeded()
        let fitting = glass.fittingSize
        let width = min(maxWidth, max(88, ceil(fitting.width)))
        let height = max(Self.minPillHeight, ceil(fitting.height))
        setContentSize(NSSize(width: width, height: height))
    }

    /// Positions the pill beside `anchorRect` (clamped inside `NSScreen.visibleFrame`), or falls
    /// back to `FloatingPanelChrome.positionNearTop` when no valid caret rectangle is available.
    func position(
        anchorRect: CGRect?,
        screens: [CaretAnchorResolver.ScreenDescriptor] = CaretAnchorResolver.ScreenDescriptor.captureCurrentScreens()
    ) {
        if let anchorRect,
           let placement = CaretAnchorResolver.resolveOverlayOrigin(
               for: frame.size,
               anchorRect: anchorRect,
               screens: screens,
               style: .besideCaret
           ) {
            didAnchorToCaret = true
            setFrameOrigin(placement.origin)
            return
        }
        didAnchorToCaret = false
        FloatingPanelChrome.positionNearTop(self)
    }

    /// Orders the passive pill front without taking key focus or activating `NSApp`.
    func orderFrontPassively() {
        WindowOrdering.orderNonActivatingFront(self, context: "GhostTextHUD")
    }

    /// Single-line clamped text so arbitrarily long suggestions never widen the pill off-screen.
    static func clampedDisplayText(_ raw: String) -> String {
        let singleLine = raw
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard singleLine.count > suggestionCharacterLimit else {
            return singleLine
        }
        return String(singleLine.prefix(suggestionCharacterLimit)) + "…"
    }
}
