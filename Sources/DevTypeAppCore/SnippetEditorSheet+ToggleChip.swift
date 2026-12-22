import AppKit
import ExpanderEngine
import UniformTypeIdentifiers

// MARK: - Chip title

/// Title drawing shared by `ToggleChip` and `ActionChip`.
///
/// Suggestion chips carry library data (a group name can be any length). A chip gives way just
/// below `AdaptiveFlowRow`'s single-item trailing clamp and ends in an ellipsis, so an overlong
/// name stays inside its row instead of being cut off at the panel edge.
private enum ChipTitle {
    static let compressionResistance = NSLayoutConstraint.Priority(998)
    static let minimumPadding: CGFloat = 4

    /// Returns whether the title had to be shortened.
    static func draw(
        _ title: String,
        atX x: CGFloat,
        size: NSSize,
        in bounds: NSRect,
        attributes: [NSAttributedString.Key: Any]
    ) -> Bool {
        let y = (bounds.height - size.height) / 2
        let available = bounds.width - x - minimumPadding
        guard size.width > available + 0.5 else {
            (title as NSString).draw(at: NSPoint(x: x, y: y), withAttributes: attributes)
            return false
        }
        guard available > 0 else { return true }
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingTail
        var truncating = attributes
        truncating[.paragraphStyle] = paragraph
        (title as NSString).draw(
            in: NSRect(x: x, y: y, width: available, height: size.height),
            withAttributes: truncating
        )
        return true
    }
}

// MARK: - Toggle chip

/// Capsule toggle used for snippet behavior flags — crimson when on, ghost when off.
///
/// §3 / §4: the four chips previously carried no explanation anywhere in the UI
/// and no accessibility at all. Each now has a tooltip, an AX help string, the
/// `.checkBox` role, and an AX value reflecting on/off — so state is not carried
/// by fill colour alone.
final class ToggleChip: NSButton, ThemeReactive {
    var isOn: Bool {
        didSet {
            invalidateIntrinsicContentSize()
            needsDisplay = true
            refreshAccessibilityValue()
        }
    }
    private let symbolName: String
    private var hovering = false { didSet { needsDisplay = true } }
    private var helpText: String = ""
    /// Whether the last draw had to end the title in an ellipsis.
    private(set) var isTitleTruncated = false
    private let focusRing = DevTypeFocusRing()
    private var lastSnapshot: ThemeSnapshot = ThemeEngine.shared.snapshot

    var isShowingFocusRing: Bool { focusRing.shouldDraw(for: self) }
    var isShowingNonColorIndicator: Bool { lastSnapshot.differentiateWithoutColor && isOn }
    var activeBorderWidth: CGFloat { isOn ? lastSnapshot.strongBorderWidth : lastSnapshot.borderWidth }

    /// Non-nil when this toggle has no effect for the current trigger.
    ///
    /// A control that looks live but changes nothing is worse than no control: it is what
    /// makes `requireWordBoundary` read as "already on" for a `` ` ``-prefixed trigger, when
    /// `AbbreviationMatcher` rule (1) never consults it. The stored value is preserved (so
    /// saving does not silently rewrite the model, and the flag becomes meaningful again if
    /// the trigger is renamed) — the chip just stops accepting clicks and says why.
    var inertReason: String? {
        didSet {
            isEnabled = inertReason == nil
            alphaValue = isEnabled ? 1.0 : 0.4
            toolTip = inertReason ?? helpText
            setAccessibilityHelp(inertReason ?? helpText)
            refreshAccessibilityValue()
            needsDisplay = true
        }
    }

    init(title: String, symbol: String, isOn: Bool, help: String, target: AnyObject?, action: Selector?) {
        self.symbolName = symbol
        self.isOn = isOn
        self.helpText = help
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
        setContentCompressionResistancePriority(ChipTitle.compressionResistance, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .vertical)

        toolTip = help
        setAccessibilityRole(NSAccessibility.Role.checkBox)
        setAccessibilityLabel(title)
        setAccessibilityHelp(help)
        refreshAccessibilityValue()
        ThemeEngine.shared.register(self)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func applyTheme(_ snapshot: ThemeSnapshot) {
        lastSnapshot = snapshot
        font = snapshot.font(for: .caption2, weight: .semibold)
        invalidateIntrinsicContentSize()
        needsDisplay = true
    }

    /// Property observers do not fire during `init`, so this is also called once
    /// explicitly above.
    private func refreshAccessibilityValue() {
        // VoiceOver must not read an inert toggle as a live checked/unchecked box — that is the
        // same lie the dimmed appearance exists to stop telling sighted users. `inertReason`
        // also rides in `accessibilityHelp`.
        if inertReason != nil {
            setAccessibilityValue(LocalizationManager.shared.s("ax.notApplicable"))
            return
        }
        // VoiceOver expects numeric checkbox values (1 = checked, 0 = unchecked) for `.checkBox`.
        setAccessibilityValue(isOn ? 1 : 0)
    }

    override var intrinsicContentSize: NSSize {
        let resolvedFont = font ?? lastSnapshot.font(for: .caption2, weight: .semibold)
        let textSize = (title as NSString).size(withAttributes: [
            .font: resolvedFont
        ])
        let indicatorWidth: CGFloat = isShowingNonColorIndicator ? lastSnapshot.scaled(10) + 4 : 0
        let height = max(24, ceil(textSize.height) + 10)
        // Padding covers the glyph + gap and breathing room per side while scaling cleanly up to ThemeSnapshot.maximumTextScale (1.5x).
        return NSSize(width: ceil(textSize.width) + lastSnapshot.scaled(36) + indicatorWidth, height: height)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        replaceTrackingAreaOverBounds()
    }

    override func mouseEntered(with event: NSEvent) { hovering = true }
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
        let lineWidth = activeBorderWidth
        let inset = lineWidth / 2
        let rect = bounds.insetBy(dx: inset, dy: inset)
        let radius = rect.height / 2
        let path = NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)

        if isOn {
            DevTypeTheme.accent.withAlphaComponent(hovering ? 0.27 : 0.20).setFill()
            path.fill()
            if lastSnapshot.increaseContrast {
                DevTypeTheme.accentBright.setStroke()
            } else {
                DevTypeTheme.accent.withAlphaComponent(hovering ? 0.68 : 0.58).setStroke()
            }
        } else {
            (hovering ? DevTypeTheme.subtleControlFillHover : DevTypeTheme.subtleControlFill).setFill()
            path.fill()
            if lastSnapshot.increaseContrast {
                (hovering ? DevTypeTheme.textPrimary : DevTypeTheme.textSecondary).setStroke()
            } else {
                (hovering ? DevTypeTheme.subtleControlBorderHover : DevTypeTheme.subtleControlBorder).setStroke()
            }
        }
        path.lineWidth = lineWidth
        path.stroke()

        let tint: NSColor = isOn ? DevTypeTheme.accentBright : DevTypeTheme.textTertiary
        let textColor: NSColor = isOn ? DevTypeTheme.accentBright : DevTypeTheme.textSecondary
        let attributes: [NSAttributedString.Key: Any] = [
            .font: font ?? lastSnapshot.font(for: .caption2, weight: .semibold),
            .foregroundColor: textColor
        ]
        let textSize = (title as NSString).size(withAttributes: attributes)
        let checkImage = isShowingNonColorIndicator
            ? DevTypeTheme.tintedSymbol("checkmark", size: lastSnapshot.scaled(9), weight: .bold, color: tint)
            : nil
        let checkWidth = checkImage?.size.width ?? 0
        let checkSpacing: CGFloat = checkImage == nil ? 0 : 4
        let image = DevTypeTheme.tintedSymbol(symbolName, size: lastSnapshot.scaled(10), weight: .bold, color: tint)
        let imageWidth = image?.size.width ?? 0
        let spacing: CGFloat = image == nil ? 0 : 5
        let combined = checkWidth + checkSpacing + imageWidth + spacing + textSize.width
        var x = max(ChipTitle.minimumPadding, (bounds.width - combined) / 2)
        if let checkImage {
            checkImage.draw(
                in: NSRect(
                    x: x,
                    y: (bounds.height - checkImage.size.height) / 2,
                    width: checkImage.size.width,
                    height: checkImage.size.height
                ),
                from: .zero,
                operation: .sourceOver,
                fraction: 1.0,
                respectFlipped: true,
                hints: nil
            )
            x += checkWidth + checkSpacing
        }
        if let image {
            // `ToggleChip` is an NSButton, whose context is flipped — see the note in
            // `CapsuleButton.draw`. Without `respectFlipped:` the glyph renders upside down.
            image.draw(
                in: NSRect(
                    x: x,
                    y: (bounds.height - image.size.height) / 2,
                    width: image.size.width,
                    height: image.size.height
                ),
                from: .zero,
                operation: .sourceOver,
                fraction: 1.0,
                respectFlipped: true,
                hints: nil
            )
            x += imageWidth + spacing
        }
        isTitleTruncated = ChipTitle.draw(title, atX: x, size: textSize, in: bounds, attributes: attributes)
        DevTypeTheme.drawFocusRing(for: self, cornerRadius: nil, policy: focusRing)
    }
}

// MARK: - Action chip

/// Capsule button used for chip-styled modal triggers (such as per-app scope).
///
/// Unlike `ToggleChip`, activating an `ActionChip` opens an editor rather than toggling a
/// boolean, so it exposes `NSAccessibility.Role.button` with no checkbox value and updates
/// its title, `accessibilityLabel`, and `intrinsicContentSize` atomically.
final class ActionChip: NSButton, ThemeReactive {
    private(set) var isActive: Bool
    private let symbolName: String
    private let showsActiveCheckmark: Bool
    private var hovering = false { didSet { needsDisplay = true } }
    /// Whether the last draw had to end the title in an ellipsis.
    private(set) var isTitleTruncated = false
    private let focusRing = DevTypeFocusRing()
    private var lastSnapshot: ThemeSnapshot = ThemeEngine.shared.snapshot

    var isShowingFocusRing: Bool { focusRing.shouldDraw(for: self) }
    var isShowingNonColorIndicator: Bool { lastSnapshot.differentiateWithoutColor && isActive && showsActiveCheckmark }
    var activeBorderWidth: CGFloat { isActive ? lastSnapshot.strongBorderWidth : lastSnapshot.borderWidth }

    init(
        title: String,
        symbol: String,
        isActive: Bool,
        help: String,
        accessibilityLabel: String? = nil,
        showsActiveCheckmark: Bool = true,
        target: AnyObject?,
        action: Selector?
    ) {
        self.symbolName = symbol
        self.isActive = isActive
        self.showsActiveCheckmark = showsActiveCheckmark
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
        setContentCompressionResistancePriority(ChipTitle.compressionResistance, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .vertical)

        toolTip = help
        setAccessibilityRole(NSAccessibility.Role.button)
        setAccessibilityLabel(accessibilityLabel ?? title)
        setAccessibilityHelp(help)
        setAccessibilityValue(nil)
        ThemeEngine.shared.register(self)
    }

    override func accessibilityValue() -> Any? { nil }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func applyTheme(_ snapshot: ThemeSnapshot) {
        lastSnapshot = snapshot
        font = snapshot.font(for: .caption2, weight: .semibold)
        invalidateIntrinsicContentSize()
        needsDisplay = true
    }

    func update(title: String, isActive: Bool) {
        self.title = title
        self.isActive = isActive
        setAccessibilityLabel(title)
        invalidateIntrinsicContentSize()
        needsDisplay = true
    }

    override var intrinsicContentSize: NSSize {
        let resolvedFont = font ?? lastSnapshot.font(for: .caption2, weight: .semibold)
        let textSize = (title as NSString).size(withAttributes: [
            .font: resolvedFont
        ])
        let indicatorWidth: CGFloat = isShowingNonColorIndicator ? lastSnapshot.scaled(10) + 4 : 0
        let height = max(24, ceil(textSize.height) + 10)
        return NSSize(width: ceil(textSize.width) + lastSnapshot.scaled(36) + indicatorWidth, height: height)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        replaceTrackingAreaOverBounds()
    }

    override func mouseEntered(with event: NSEvent) { hovering = true }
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
        let lineWidth = activeBorderWidth
        let inset = lineWidth / 2
        let rect = bounds.insetBy(dx: inset, dy: inset)
        let radius = rect.height / 2
        let path = NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)

        if isActive {
            DevTypeTheme.accent.withAlphaComponent(hovering ? 0.27 : 0.20).setFill()
            path.fill()
            if lastSnapshot.increaseContrast {
                DevTypeTheme.accentBright.setStroke()
            } else {
                DevTypeTheme.accent.withAlphaComponent(hovering ? 0.68 : 0.58).setStroke()
            }
        } else {
            (hovering ? DevTypeTheme.subtleControlFillHover : DevTypeTheme.subtleControlFill).setFill()
            path.fill()
            if lastSnapshot.increaseContrast {
                (hovering ? DevTypeTheme.textPrimary : DevTypeTheme.textSecondary).setStroke()
            } else {
                (hovering ? DevTypeTheme.subtleControlBorderHover : DevTypeTheme.subtleControlBorder).setStroke()
            }
        }
        path.lineWidth = lineWidth
        path.stroke()

        let tint: NSColor = isActive ? DevTypeTheme.accentBright : DevTypeTheme.textTertiary
        let textColor: NSColor = isActive ? DevTypeTheme.accentBright : DevTypeTheme.textSecondary
        let attributes: [NSAttributedString.Key: Any] = [
            .font: font ?? lastSnapshot.font(for: .caption2, weight: .semibold),
            .foregroundColor: textColor
        ]
        let textSize = (title as NSString).size(withAttributes: attributes)
        let checkImage = isShowingNonColorIndicator
            ? DevTypeTheme.tintedSymbol("checkmark", size: lastSnapshot.scaled(9), weight: .bold, color: tint)
            : nil
        let checkWidth = checkImage?.size.width ?? 0
        let checkSpacing: CGFloat = checkImage == nil ? 0 : 4
        let image = DevTypeTheme.tintedSymbol(symbolName, size: lastSnapshot.scaled(10), weight: .bold, color: tint)
        let imageWidth = image?.size.width ?? 0
        let spacing: CGFloat = image == nil ? 0 : 5
        let combined = checkWidth + checkSpacing + imageWidth + spacing + textSize.width
        var x = max(ChipTitle.minimumPadding, (bounds.width - combined) / 2)
        if let checkImage {
            checkImage.draw(
                in: NSRect(
                    x: x,
                    y: (bounds.height - checkImage.size.height) / 2,
                    width: checkImage.size.width,
                    height: checkImage.size.height
                ),
                from: .zero,
                operation: .sourceOver,
                fraction: 1.0,
                respectFlipped: true,
                hints: nil
            )
            x += checkWidth + checkSpacing
        }
        if let image {
            image.draw(
                in: NSRect(
                    x: x,
                    y: (bounds.height - image.size.height) / 2,
                    width: image.size.width,
                    height: image.size.height
                ),
                from: .zero,
                operation: .sourceOver,
                fraction: 1.0,
                respectFlipped: true,
                hints: nil
            )
            x += imageWidth + spacing
        }
        isTitleTruncated = ChipTitle.draw(title, atX: x, size: textSize, in: bounds, attributes: attributes)
        DevTypeTheme.drawFocusRing(for: self, cornerRadius: nil, policy: focusRing)
    }
}
