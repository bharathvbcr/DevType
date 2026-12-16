import AppKit
import ExpanderEngine
import UniformTypeIdentifiers

// MARK: - Composer pill

/// Toolbar pill for the replacement composer — icon + label + an optional
/// shortcut hint baked into the same capsule. Replaces the 18pt ghost buttons
/// that used to hide in the caption row: bigger target, visible shortcut, and
/// a hover wash, sitting where every chat/post composer has trained users to
/// look for attachments and formatting.
final class ComposerPillButton: NSButton, ThemeReactive {
    private var symbolName: String
    private let shortcutHint: String?
    private var hovering = false { didSet { needsDisplay = true } }
    private let focusRing = DevTypeFocusRing()
    private var lastSnapshot: ThemeSnapshot = ThemeEngine.shared.snapshot

    var isShowingFocusRing: Bool { focusRing.shouldDraw(for: self) }
    var activeBorderWidth: CGFloat { lastSnapshot.borderWidth }

    // `dynamic`: see CapsuleButton.isEnabled.
    override dynamic var isEnabled: Bool {
        didSet {
            if !isEnabled { hovering = false }
            needsDisplay = true
        }
    }

    init(title: String, symbol: String, shortcut: String?, target: AnyObject?, action: Selector?) {
        self.symbolName = symbol
        self.shortcutHint = shortcut
        super.init(frame: .zero)
        self.title = title
        self.target = target
        self.action = action
        isBordered = false
        wantsLayer = true
        focusRingType = .none
        translatesAutoresizingMaskIntoConstraints = false
        setContentHuggingPriority(.required, for: .horizontal)
        setContentHuggingPriority(.required, for: .vertical)
        setContentCompressionResistancePriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .vertical)
        setAccessibilityRole(NSAccessibility.Role.button)
        setAccessibilityLabel(title)
        ThemeEngine.shared.register(self)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func applyTheme(_ snapshot: ThemeSnapshot) {
        lastSnapshot = snapshot
        invalidateIntrinsicContentSize()
        needsDisplay = true
    }

    func update(title: String, symbol: String) {
        guard self.title != title || self.symbolName != symbol else { return }
        self.title = title
        self.symbolName = symbol
        setAccessibilityLabel(title)
        invalidateIntrinsicContentSize()
        needsDisplay = true
    }

    private var titleFont: NSFont { lastSnapshot.font(for: .caption2, weight: .semibold) }
    private var hintFont: NSFont { lastSnapshot.font(for: .tiny, weight: .medium, family: .monospaced) }

    override var intrinsicContentSize: NSSize {
        let iconSlot = lastSnapshot.scaled(11)
        let titleSize = (title as NSString).size(withAttributes: [.font: titleFont])
        var width: CGFloat = 12 + iconSlot + 5 + titleSize.width // leading pad + icon + gap + title
        if let shortcutHint {
            width += 8 + (shortcutHint as NSString).size(withAttributes: [.font: hintFont]).width
        }
        width += 12 // trailing pad
        let height = max(24, ceil(titleSize.height) + 10)
        return NSSize(width: ceil(width), height: height)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        replaceTrackingAreaOverBounds()
    }

    override func mouseEntered(with event: NSEvent) { hovering = isEnabled }
    override func mouseExited(with event: NSEvent) { hovering = false }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        focusRing.attach(to: self)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        if accepted {
            focusRing.didBecomeFirstResponder(in: self)
        }
        return accepted
    }

    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned {
            focusRing.didResignFirstResponder(in: self)
        }
        return resigned
    }

    override func draw(_ dirtyRect: NSRect) {
        let activeHover = isEnabled && hovering
        let alpha: CGFloat = isEnabled ? 1.0 : 0.45
        let lineWidth = activeBorderWidth
        let inset = lineWidth / 2
        let rect = bounds.insetBy(dx: inset, dy: inset)
        let path = NSBezierPath(roundedRect: rect, xRadius: 7, yRadius: 7)
        DevTypeTheme.accent.withAlphaComponent((activeHover ? 0.24 : 0.13) * alpha).setFill()
        path.fill()
        if lastSnapshot.increaseContrast {
            DevTypeTheme.accentBright.withAlphaComponent((activeHover ? 0.95 : 0.80) * alpha).setStroke()
        } else {
            DevTypeTheme.accent.withAlphaComponent((activeHover ? 0.58 : 0.32) * alpha).setStroke()
        }
        path.lineWidth = lineWidth
        path.stroke()

        var x: CGFloat = 12
        let iconSlot = lastSnapshot.scaled(11)
        let foreground = DevTypeTheme.accentBright.withAlphaComponent(alpha)
        if let icon = DevTypeTheme.tintedSymbol(symbolName, size: lastSnapshot.scaled(10), weight: .bold, color: foreground) {
            icon.draw(
                in: NSRect(x: x, y: (bounds.height - icon.size.height) / 2, width: icon.size.width, height: icon.size.height),
                from: .zero,
                operation: .sourceOver,
                fraction: 1.0,
                respectFlipped: true,
                hints: nil
            )
        }
        x += iconSlot + 5

        let titleAttributes: [NSAttributedString.Key: Any] = [
            .font: titleFont,
            .foregroundColor: foreground
        ]
        let titleSize = (title as NSString).size(withAttributes: titleAttributes)
        (title as NSString).draw(
            at: NSPoint(x: x, y: (bounds.height - titleSize.height) / 2),
            withAttributes: titleAttributes
        )
        x += titleSize.width

        if let shortcutHint {
            let hintAttributes: [NSAttributedString.Key: Any] = [
                .font: hintFont,
                .foregroundColor: (activeHover ? DevTypeTheme.textSecondary : DevTypeTheme.textTertiary).withAlphaComponent(alpha)
            ]
            let hintSize = (shortcutHint as NSString).size(withAttributes: hintAttributes)
            (shortcutHint as NSString).draw(
                at: NSPoint(x: x + 8, y: (bounds.height - hintSize.height) / 2),
                withAttributes: hintAttributes
            )
        }
        DevTypeTheme.drawFocusRing(for: self, cornerRadius: 7, policy: focusRing)
    }
}
