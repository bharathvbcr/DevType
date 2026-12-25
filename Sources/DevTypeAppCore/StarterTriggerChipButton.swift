import AppKit
import ExpanderEngine

/// Interactive monospace trigger chip used in the onboarding Done sandbox and the Home
/// Try Typing scratchpad. Shows the trigger keyword and displays its expansion preview on hover.
final class StarterTriggerChipButton: NSButton, ThemeReactive {
    let snippet: SnippetModel

    // `dynamic`: see CapsuleButton.isEnabled.
    override dynamic var isEnabled: Bool {
        didSet {
            guard oldValue != isEnabled else { return }
            if !isEnabled {
                isHovered = false
            }
            updateAppearance()
        }
    }

    var isChipSelected: Bool = false {
        didSet {
            guard oldValue != isChipSelected else { return }
            updateAppearance()
        }
    }

    /// Widest the chip may get at 100% text size. A longer trigger ends in an ellipsis; the tooltip
    /// and VoiceOver still give all of it.
    var maximumWidth: CGFloat? {
        didSet {
            guard oldValue != maximumWidth else { return }
            invalidateIntrinsicContentSize()
        }
    }

    private var isHovered: Bool = false {
        didSet {
            guard oldValue != isHovered else { return }
            updateAppearance()
        }
    }

    private var trackingAreaRef: NSTrackingArea?
    private let focusRing = DevTypeFocusRing()
    private var lastSnapshot: ThemeSnapshot

    var isShowingFocusRing: Bool { focusRing.shouldDraw(for: self) }

    init(snippet: SnippetModel, target: AnyObject?, action: Selector?) {
        self.snippet = snippet
        self.lastSnapshot = ThemeEngine.shared.snapshot
        super.init(frame: .zero)
        self.title = snippet.triggerKeyword
        self.target = target
        self.action = action
        isBordered = false
        wantsLayer = true
        focusRingType = .none
        font = lastSnapshot.font(for: .caption, weight: .medium, family: .monospaced)
        translatesAutoresizingMaskIntoConstraints = false

        let preview = SnippetOneLinePreview.text(snippet.replacementText)
        toolTip = preview.isEmpty
            ? snippet.triggerKeyword
            : "\(snippet.triggerKeyword) → \(preview)"
        setAccessibilityRole(.button)
        setAccessibilityLabel(snippet.triggerKeyword)
        setAccessibilityHelp(preview)

        setContentHuggingPriority(.required, for: .horizontal)
        setContentHuggingPriority(.required, for: .vertical)
        setContentCompressionResistancePriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .vertical)

        ThemeEngine.shared.register(self)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var intrinsicContentSize: NSSize {
        let base = super.intrinsicContentSize
        let resolvedFont = lastSnapshot.font(for: .caption, weight: .medium, family: .monospaced)
        let textHeight = ceil(("Xg" as NSString).size(withAttributes: [.font: resolvedFont]).height)
        let height = max(lastSnapshot.scaled(24), textHeight + 8)
        let horizontalPadding = lastSnapshot.scaled(20)
        let minWidth = lastSnapshot.scaled(48)
        var width = max(base.width + horizontalPadding, minWidth)
        if let maximumWidth {
            width = min(width, lastSnapshot.scaled(maximumWidth))
        }
        return NSSize(width: width, height: height)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingAreaRef {
            removeTrackingArea(trackingAreaRef)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingAreaRef = area
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        guard isEnabled else { return }
        isHovered = true
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        isHovered = false
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        focusRing.attach(to: self)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateAppearance()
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
        super.draw(dirtyRect)
        DevTypeTheme.drawFocusRing(for: self, cornerRadius: nil, policy: focusRing)
    }

    override func layout() {
        super.layout()
        layer?.cornerRadius = bounds.height / 2
    }

    func applyTheme(_ snapshot: ThemeSnapshot) {
        lastSnapshot = snapshot
        font = snapshot.font(for: .caption, weight: .medium, family: .monospaced)
        updateAppearance()
        invalidateIntrinsicContentSize()
        needsDisplay = true
    }

    private func updateAppearance() {
        // swiftlint:disable no_raw_layer_cgcolor
        dtPerformWithEffectiveAppearance {
            layer?.cornerRadius = max(bounds.height / 2, lastSnapshot.scaled(12))
            layer?.borderWidth = lastSnapshot.borderWidth
            alphaValue = isEnabled ? 1.0 : 0.45

            let textColor: NSColor
            if !isEnabled {
                layer?.backgroundColor = DevTypeTheme.subtleControlFill.cgColor
                layer?.borderColor = DevTypeTheme.hairline.cgColor
                textColor = DevTypeTheme.textTertiary
            } else if isChipSelected {
                layer?.backgroundColor = DevTypeTheme.starterChipSelectedFill.cgColor
                layer?.borderColor = DevTypeTheme.accent.cgColor
                textColor = DevTypeTheme.accentBright
            } else if isHovered {
                layer?.backgroundColor = DevTypeTheme.subtleControlFillHover.cgColor
                layer?.borderColor = DevTypeTheme.starterChipBorderHover.cgColor
                textColor = DevTypeTheme.textPrimary
            } else {
                layer?.backgroundColor = DevTypeTheme.subtleControlFill.cgColor
                layer?.borderColor = DevTypeTheme.starterChipBorder.cgColor
                textColor = DevTypeTheme.textSecondary
            }

            let paragraph = NSMutableParagraphStyle()
            paragraph.alignment = .center
            paragraph.lineBreakMode = .byTruncatingTail
            let chipFont = lastSnapshot.font(for: .caption, weight: .medium, family: .monospaced)
            attributedTitle = NSAttributedString(
                string: title,
                attributes: [
                    .font: chipFont,
                    .foregroundColor: textColor,
                    .paragraphStyle: paragraph
                ]
            )
        }
        // swiftlint:enable no_raw_layer_cgcolor
    }
}
