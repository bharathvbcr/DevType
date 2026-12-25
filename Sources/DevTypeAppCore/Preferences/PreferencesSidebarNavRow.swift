import AppKit
import Carbon.HIToolbox
import ExpanderEngine

// MARK: - Sidebar nav row

enum SidebarNavDirection {
    case previous
    case next
    case first
    case last
}

/// System Settings–style sidebar row: icon + label, rounded selection, hover
/// wash, and a ⌘-digit key equivalent so the window is keyboard-navigable.
final class SidebarNavRow: NSButton, ThemeReactive {
    let tab: PreferencesTab
    private let symbolName: String
    private var lastSnapshot: ThemeSnapshot
    var onNavigate: ((SidebarNavDirection) -> Void)?
    var isSelectedRow = false {
        didSet {
            syncAccessibilitySelection()
            needsDisplay = true
        }
    }

    private var hovering = false { didSet { needsDisplay = true } }

    init(tab: PreferencesTab, index: Int, target: AnyObject?, action: Selector?) {
        self.tab = tab
        self.symbolName = tab.symbol
        self.lastSnapshot = ThemeEngine.shared.snapshot
        super.init(frame: .zero)
        self.target = target
        self.action = action
        title = tab.title
        isBordered = false
        wantsLayer = true
        focusRingType = .none
        translatesAutoresizingMaskIntoConstraints = false
        keyEquivalent = Self.keyEquivalent(forIndex: index)
        keyEquivalentModifierMask = [.command]
        setContentHuggingPriority(.defaultLow, for: .horizontal)
        setContentHuggingPriority(.required, for: .vertical)
        setContentCompressionResistancePriority(.required, for: .vertical)
        setAccessibilityRole(NSAccessibility.Role.radioButton)
        setAccessibilityLabel(tab.title)
        ThemeEngine.shared.register(self)
        syncAccessibilitySelection()
    }

    /// ⌘1…⌘9 for the first nine tabs, ⌘0 for the tenth. A two-digit key equivalent never matches a
    /// key press, so later tabs get none.
    static func keyEquivalent(forIndex index: Int) -> String {
        switch index {
        case 0..<9: return String(index + 1)
        case 9: return "0"
        default: return ""
        }
    }

    private func syncAccessibilitySelection() {
        setAccessibilitySelected(isSelectedRow)
        setAccessibilityValue(isSelectedRow)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var intrinsicContentSize: NSSize {
        let resolvedFont = lastSnapshot.font(for: .callout, weight: isSelectedRow ? .semibold : .medium)
        let textHeight = ceil((title as NSString).size(withAttributes: [.font: resolvedFont]).height)
        let height = max(lastSnapshot.scaled(30), textHeight + 12)
        return NSSize(width: NSView.noIntrinsicMetric, height: height)
    }

    func applyTheme(_ snapshot: ThemeSnapshot) {
        lastSnapshot = snapshot
        invalidateIntrinsicContentSize()
        needsDisplay = true
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        replaceTrackingAreaOverBounds()
    }

    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        dtAttachFocusRing()
    }

    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        if accepted {
            dtFocusRingDidBecomeFirstResponder()
        }
        return accepted
    }

    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned {
            dtFocusRingDidResignFirstResponder()
        }
        return resigned
    }

    override func keyDown(with event: NSEvent) {
        if KeyboardNavigation.hasNoChordModifiers(event) {
            switch Int(event.keyCode) {
            case kVK_UpArrow:
                onNavigate?(.previous)
                return
            case kVK_DownArrow:
                onNavigate?(.next)
                return
            case kVK_Home:
                onNavigate?(.first)
                return
            case kVK_End:
                onNavigate?(.last)
                return
            default:
                break
            }
        }
        super.keyDown(with: event)
    }

    /// True when the 3pt leading selection indicator bar is rendered for this row.
    var isShowingSelectionIndicatorBar: Bool {
        isSelectedRow && lastSnapshot.differentiateWithoutColor
    }

    /// Active border width for the selected row pill under the current contrast snapshot.
    var activeSelectionBorderWidth: CGFloat {
        guard isSelectedRow else { return 0 }
        return DevTypeTheme.selectionHighlightStyle(
            for: lastSnapshot,
            isEmphasized: true,
            isHovering: hovering,
            baseFillAlpha: 0.24
        ).strokeWidth
    }

    /// Bounded rect used to draw the sidebar title with tail truncation.
    func titleDrawingRect(for bounds: NSRect, iconWidth: CGFloat, textHeight: CGFloat) -> NSRect {
        let textX = max(34, 10 + iconWidth + 10)
        let trailingPadding: CGFloat = 10
        let availableWidth = max(0, bounds.width - textX - trailingPadding)
        return NSRect(
            x: textX,
            y: (bounds.height - textHeight) / 2,
            width: availableWidth,
            height: textHeight
        )
    }

    override func draw(_ dirtyRect: NSRect) {
        let rect = bounds.insetBy(dx: 1, dy: 1.5)
        let path = NSBezierPath(roundedRect: rect, xRadius: 7, yRadius: 7)
        if isSelectedRow {
            let selectionStyle = DevTypeTheme.selectionHighlightStyle(
                for: lastSnapshot,
                isEmphasized: true,
                isHovering: hovering,
                baseFillAlpha: 0.24
            )
            selectionStyle.fillColor.setFill()
            path.fill()
            if let strokeColor = selectionStyle.strokeColor {
                strokeColor.setStroke()
                path.lineWidth = selectionStyle.strokeWidth
                path.stroke()
            }
            if selectionStyle.showsLeadingIndicatorBar {
                DevTypeTheme.drawSelectionIndicatorBar(in: rect)
            }
        } else if hovering {
            DevTypeTheme.contrastOverlay(lastSnapshot.increaseContrast ? 0.14 : 0.07).setFill()
            path.fill()
        }

        DevTypeTheme.drawFocusRing(for: self, cornerRadius: 7)

        let tint: NSColor = isSelectedRow ? DevTypeTheme.accentBright : DevTypeTheme.textSecondary
        let icon = DevTypeTheme.tintedSymbol(
            symbolName,
            size: lastSnapshot.scaled(12),
            weight: .semibold,
            color: tint
        )
        let iconWidth = icon?.size.width ?? 12
        let iconY = (bounds.height - (icon?.size.height ?? 0)) / 2
        icon?.draw(
            in: NSRect(x: 10, y: iconY, width: icon?.size.width ?? 0, height: icon?.size.height ?? 0),
            from: .zero,
            operation: .sourceOver,
            fraction: 1.0,
            respectFlipped: true,
            hints: nil
        )

        let paragraphStyle = NSMutableParagraphStyle()
        paragraphStyle.lineBreakMode = .byTruncatingTail
        let attributes: [NSAttributedString.Key: Any] = [
            .font: lastSnapshot.font(for: .callout, weight: isSelectedRow ? .semibold : .medium),
            .foregroundColor: isSelectedRow ? DevTypeTheme.textPrimary : DevTypeTheme.textSecondary,
            .paragraphStyle: paragraphStyle
        ]
        let textSize = (title as NSString).size(withAttributes: attributes)
        let textRect = titleDrawingRect(for: bounds, iconWidth: iconWidth, textHeight: textSize.height)
        (title as NSString).draw(in: textRect, withAttributes: attributes)
    }
}

// MARK: - Sidebar status pill

/// The engine status at the foot of the sidebar, as a button that opens the Permissions tab.
final class SidebarStatusPillButton: NSButton {
    let pill: PillBadgeView
    private var hovering = false { didSet { updateAppearance() } }

    init(pill: PillBadgeView, help: String, target: AnyObject?, action: Selector?) {
        self.pill = pill
        super.init(frame: .zero)
        self.target = target
        self.action = action
        title = ""
        isBordered = false
        wantsLayer = true
        layer?.cornerRadius = 8
        focusRingType = .none
        toolTip = help
        translatesAutoresizingMaskIntoConstraints = false
        pill.translatesAutoresizingMaskIntoConstraints = false
        pill.dtHideSubviewsFromAccessibility()
        pill.dtSetAccessibilityElement(false)
        addSubview(pill)
        // The margin leaves room for the focus ring, which is drawn under the pill.
        NSLayoutConstraint.activate([
            pill.topAnchor.constraint(equalTo: topAnchor, constant: 3),
            pill.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -3),
            pill.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
            pill.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4)
        ])
        setAccessibilityRole(.button)
        setAccessibilityLabel(pill.text)
        setAccessibilityHelp(help)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func update(text: String, tint: NSColor) {
        pill.update(text: text, tint: tint)
        setAccessibilityLabel(text)
    }

    /// The pill fills the button, so without this the click lands on the label inside it.
    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        return bounds.contains(local) ? self : nil
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        replaceTrackingAreaOverBounds()
    }

    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        dtAttachFocusRing()
    }

    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        if accepted { dtFocusRingDidBecomeFirstResponder() }
        return accepted
    }

    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned { dtFocusRingDidResignFirstResponder() }
        return resigned
    }

    override func draw(_ dirtyRect: NSRect) {
        DevTypeTheme.drawFocusRing(for: self, cornerRadius: 8)
    }

    private func updateAppearance() {
        dtPerformWithEffectiveAppearance {
            layer?.backgroundColor = hovering
                ? DevTypeTheme.contrastOverlay(0.10).cgColor
                : NSColor.clear.cgColor
        }
    }
}
