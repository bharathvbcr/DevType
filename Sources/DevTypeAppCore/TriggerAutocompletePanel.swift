import AppKit
import ExpanderEngine

/// Non-activating floating autocomplete list panel anchored below or above the active text caret.
///
/// Mirrors `GhostTextHUDPanel`'s non-activating contract (`canBecomeKey == false`,
/// `canBecomeMain == false`, `ignoresMouseEvents == true`) and orders solely via
/// `WindowOrdering.orderNonActivatingFront`. Contains zero editable `NSTextField` controls so
/// AppKit never attaches a field editor or steals host-app keyboard focus.
final class TriggerAutocompletePanel: NSPanel {
    static let maxVisibleRows = 7
    static let panelWidth: CGFloat = 380
    static let rowHeight: CGFloat = 32
    static let footerHeight: CGFloat = 22
    static let verticalPadding: CGFloat = 8

    // Never key, never main: autocomplete popup must never steal focus from the host editor.
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    private final class CandidateRowView: ThemedSurfaceView {
        let shortcutLabel: NSTextField
        let triggerLabel: NSTextField
        let detailLabel: NSTextField

        init() {
            shortcutLabel = DevTypeTheme.makeLabel(
                "",
                style: .micro,
                weight: .medium,
                family: .monospaced,
                color: DevTypeTheme.textTertiary
            )
            triggerLabel = DevTypeTheme.makeLabel(
                "",
                style: .callout,
                weight: .semibold,
                family: .monospaced,
                color: DevTypeTheme.accent
            )
            detailLabel = DevTypeTheme.makeLabel(
                "",
                style: .caption2,
                weight: .regular,
                color: DevTypeTheme.textSecondary
            )

            super.init(frame: .zero)
            layer?.cornerRadius = DevTypeTheme.Radius.control
            layer?.masksToBounds = true
            startObservingDisplayOptions()

            shortcutLabel.translatesAutoresizingMaskIntoConstraints = false
            shortcutLabel.setContentHuggingPriority(.required, for: .horizontal)
            shortcutLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

            triggerLabel.translatesAutoresizingMaskIntoConstraints = false
            triggerLabel.lineBreakMode = .byTruncatingTail
            triggerLabel.maximumNumberOfLines = 1
            triggerLabel.setContentHuggingPriority(.defaultHigh, for: .horizontal)
            triggerLabel.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)

            detailLabel.translatesAutoresizingMaskIntoConstraints = false
            detailLabel.lineBreakMode = .byTruncatingTail
            detailLabel.maximumNumberOfLines = 1
            detailLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

            let rowStack = NSStackView(views: [shortcutLabel, triggerLabel, detailLabel])
            rowStack.orientation = .horizontal
            rowStack.alignment = .centerY
            rowStack.spacing = 8
            rowStack.translatesAutoresizingMaskIntoConstraints = false

            addSubview(rowStack)
            NSLayoutConstraint.activate([
                heightAnchor.constraint(equalToConstant: TriggerAutocompletePanel.rowHeight),
                rowStack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
                rowStack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
                rowStack.centerYAnchor.constraint(equalTo: centerYAnchor)
            ])
        }

        func configure(
            candidate: TriggerPrefixCandidate,
            rowIndex: Int,
            isSelected: Bool,
            showNumberShortcuts: Bool
        ) {
            if showNumberShortcuts && rowIndex < 9 {
                shortcutLabel.stringValue = "⌘\(rowIndex + 1)"
                shortcutLabel.isHidden = false
            } else {
                shortcutLabel.stringValue = ""
                shortcutLabel.isHidden = true
            }
            triggerLabel.stringValue = candidate.trigger
            detailLabel.stringValue = TriggerAutocompletePanel.formattedSecondaryText(for: candidate)
            backgroundColorProvider = isSelected
                ? { DevTypeTheme.accent.withAlphaComponent(0.16) }
                : { nil }
            triggerLabel.textColor = isSelected ? DevTypeTheme.textPrimary : DevTypeTheme.accent
            detailLabel.textColor = isSelected ? DevTypeTheme.textPrimary : DevTypeTheme.textSecondary
        }
    }

    private let glass: GlassContainerView
    private let rowsStack = NSStackView()
    private let footerLabel: NSTextField
    private var rowViews: [CandidateRowView] = []
    private let widthConstraint: NSLayoutConstraint

    private(set) var displayedCandidates: [TriggerPrefixCandidate] = []
    private(set) var selectedIndex: Int = 0
    /// Records whether the most recent positioning pass anchored to a resolved caret rect
    /// (`true`) or fell back to `FloatingPanelChrome.positionNearTop` (`false`).
    private(set) var didAnchorToCaret = false
    /// Records which side of the caret the panel landed on (`.below` or `.above`) when anchored.
    private(set) var lastPlacementEdge: CaretAnchorResolver.PlacementEdge?

    init(loc: LocalizationManager = .shared) {
        let initialSize = NSSize(width: Self.panelWidth, height: 120)
        glass = GlassContainerView(
            cornerRadius: DevTypeTheme.Radius.card,
            tint: DevTypeTheme.accent.withAlphaComponent(0.06),
            material: .popover,
            showsBorder: true
        )
        footerLabel = DevTypeTheme.makeLabel(
            Self.footerHint(acceptKey: TriggerAutocompletePreferences.acceptKey, loc: loc),
            style: .micro,
            weight: .medium,
            color: DevTypeTheme.textTertiary
        )
        widthConstraint = glass.widthAnchor.constraint(equalToConstant: Self.panelWidth)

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
        setAccessibilityLabel(loc.s("autocomplete.panel.a11y"))

        buildContent()
    }

    private func buildContent() {
        let root = glass.contentView

        rowsStack.orientation = .vertical
        rowsStack.alignment = .leading
        rowsStack.spacing = 2
        rowsStack.translatesAutoresizingMaskIntoConstraints = false

        footerLabel.translatesAutoresizingMaskIntoConstraints = false
        footerLabel.lineBreakMode = .byTruncatingTail
        footerLabel.maximumNumberOfLines = 1

        for _ in 0..<Self.maxVisibleRows {
            let row = CandidateRowView()
            row.translatesAutoresizingMaskIntoConstraints = false
            row.isHidden = true
            rowsStack.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: rowsStack.widthAnchor).isActive = true
            rowViews.append(row)
        }

        let container = NSStackView(views: [rowsStack, footerLabel])
        container.orientation = .vertical
        container.alignment = .leading
        container.spacing = 6
        container.translatesAutoresizingMaskIntoConstraints = false

        root.addSubview(container)
        NSLayoutConstraint.activate([
            widthConstraint,
            container.topAnchor.constraint(equalTo: root.topAnchor, constant: Self.verticalPadding),
            container.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 8),
            container.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -8),
            container.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -Self.verticalPadding),
            rowsStack.widthAnchor.constraint(equalTo: container.widthAnchor),
            footerLabel.heightAnchor.constraint(equalToConstant: Self.footerHeight)
        ])

        contentView = glass
    }

    /// Updates the displayed candidate rows, highlight index, and fitting panel height.
    func update(
        candidates: [TriggerPrefixCandidate],
        selectedIndex: Int,
        acceptKey: TriggerAutocompleteAcceptKey = TriggerAutocompletePreferences.acceptKey,
        showNumberShortcuts: Bool = TriggerAutocompletePreferences.isNumberShortcutsEnabled,
        loc: LocalizationManager = .shared
    ) {
        let bounded = Array(candidates.prefix(Self.maxVisibleRows))
        displayedCandidates = bounded
        let clampedIndex = bounded.isEmpty ? 0 : min(max(0, selectedIndex), bounded.count - 1)
        self.selectedIndex = clampedIndex

        for (index, rowView) in rowViews.enumerated() {
            if index < bounded.count {
                rowView.isHidden = false
                rowView.configure(
                    candidate: bounded[index],
                    rowIndex: index,
                    isSelected: index == clampedIndex,
                    showNumberShortcuts: showNumberShortcuts
                )
            } else {
                rowView.isHidden = true
            }
        }

        footerLabel.stringValue = Self.footerHint(acceptKey: acceptKey, loc: loc)

        let scaledWidth = ThemeEngine.currentSnapshot.scaled(Self.panelWidth)
        widthConstraint.constant = scaledWidth
        let visibleCount = max(1, bounded.count)
        let totalHeight = CGFloat(visibleCount) * Self.rowHeight
            + CGFloat(max(0, visibleCount - 1)) * 2
            + Self.footerHeight
            + 6
            + Self.verticalPadding * 2
        setContentSize(NSSize(width: scaledWidth, height: ceil(totalHeight)))
    }

    /// Positions the popup below or above `anchorRect` (clamped inside `NSScreen.visibleFrame`),
    /// falling back to `FloatingPanelChrome.positionNearTop` when caret bounds are unavailable.
    func position(
        anchorRect: CGRect?,
        screens: [CaretAnchorResolver.ScreenDescriptor] = CaretAnchorResolver.ScreenDescriptor.captureCurrentScreens()
    ) {
        if let anchorRect,
           let placement = CaretAnchorResolver.resolveOverlayOrigin(
               for: frame.size,
               anchorRect: anchorRect,
               screens: screens,
               style: .belowOrAboveCaret
           ) {
            didAnchorToCaret = true
            lastPlacementEdge = placement.edge
            setFrameOrigin(placement.origin)
            return
        }
        didAnchorToCaret = false
        lastPlacementEdge = nil
        FloatingPanelChrome.positionNearTop(self)
    }

    /// Orders the autocomplete popup front without taking key focus or activating `NSApp`.
    func orderFrontPassively() {
        WindowOrdering.orderNonActivatingFront(self, context: "TriggerAutocomplete")
    }

    /// Formats the secondary column for a candidate row.
    /// Strictly masks secret snippet bodies so replacement text can never appear in the popup.
    static func formattedSecondaryText(for candidate: TriggerPrefixCandidate) -> String {
        if candidate.isSecret {
            let trimmedTitle = candidate.title.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmedTitle.isEmpty ? "••••" : "\(trimmedTitle) · ••••"
        }
        let trimmedTitle = candidate.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedPreview = candidate.previewText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedTitle.isEmpty && !trimmedPreview.isEmpty && trimmedTitle != trimmedPreview {
            return "\(trimmedTitle) — \(trimmedPreview)"
        }
        return trimmedPreview.isEmpty ? trimmedTitle : trimmedPreview
    }

    private static func footerHint(
        acceptKey: TriggerAutocompleteAcceptKey,
        loc: LocalizationManager
    ) -> String {
        let keyLabel: String
        switch acceptKey {
        case .tab:
            keyLabel = "Tab"
        case .returnKey:
            keyLabel = "↩"
        case .tabOrReturn:
            keyLabel = "Tab / ↩"
        }
        return String(format: loc.s("autocomplete.panel.hint"), keyLabel)
    }
}
