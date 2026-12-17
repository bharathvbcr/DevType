import AppKit
import ExpanderEngine

extension SnippetEditorController {

    // MARK: Markdown helper bar & live preview

    /// Slim Markdown formatting bar revealed inside `editorContainer` whenever `Plain Text` is off.
    func makeMarkdownToolbar() -> NSView {
        let bar = NSView()
        bar.translatesAutoresizingMaskIntoConstraints = false
        bar.isHidden = true

        let boldBtn = makeMarkdownIconButton(
            symbol: "bold",
            title: loc.s("editor.markdown.bold"),
            action: #selector(applyMarkdownBold(_:))
        )
        let italicBtn = makeMarkdownIconButton(
            symbol: "italic",
            title: loc.s("editor.markdown.italic"),
            action: #selector(applyMarkdownItalic(_:))
        )
        let linkBtn = makeMarkdownIconButton(
            symbol: "link",
            title: loc.s("editor.markdown.link"),
            action: #selector(applyMarkdownLink(_:))
        )
        let codeBtn = makeMarkdownIconButton(
            symbol: "chevron.left.forwardslash.chevron.right",
            title: loc.s("editor.markdown.code"),
            action: #selector(applyMarkdownCode(_:))
        )
        let listBtn = makeMarkdownIconButton(
            symbol: "list.bullet",
            title: loc.s("editor.markdown.list"),
            action: #selector(applyMarkdownList(_:))
        )

        markdownFormatButtons = [boldBtn, italicBtn, linkBtn, codeBtn, listBtn]
        let formatStack = NSStackView(views: markdownFormatButtons)
        formatStack.orientation = .horizontal
        formatStack.alignment = .centerY
        formatStack.spacing = 4
        formatStack.translatesAutoresizingMaskIntoConstraints = false

        let previewBtn = MarkdownPreviewToggleButton(
            title: loc.s("editor.markdown.preview"),
            symbol: "eye",
            target: self,
            action: #selector(toggleMarkdownPreview(_:))
        )
        previewBtn.toolTip = loc.s("editor.markdown.preview.help")
        previewBtn.setAccessibilityHelp(loc.s("editor.markdown.preview.help"))
        markdownPreviewToggle = previewBtn

        bar.addSubview(formatStack)
        bar.addSubview(previewBtn)

        NSLayoutConstraint.activate([
            formatStack.leadingAnchor.constraint(equalTo: bar.leadingAnchor, constant: 8),
            formatStack.centerYAnchor.constraint(equalTo: bar.centerYAnchor),

            previewBtn.trailingAnchor.constraint(equalTo: bar.trailingAnchor, constant: -8),
            previewBtn.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
            previewBtn.leadingAnchor.constraint(greaterThanOrEqualTo: formatStack.trailingAnchor, constant: 8)
        ])

        return bar
    }

    private func makeMarkdownIconButton(symbol: String, title: String, action: Selector) -> MarkdownIconButton {
        return MarkdownIconButton(symbol: symbol, title: title, target: self, action: action)
    }

    /// Configures accessibility metadata for the sandboxed `WKWebView` Markdown preview container.
    func configureMarkdownPreview() {
        markdownPreviewController.configureAccessibility(label: loc.s("ax.editor.markdownPreview"))
    }

    var isDarkPreviewAppearance: Bool {
        (isViewLoaded ? view.effectiveAppearance : NSAppearance.currentDrawing()).dtIsDark
    }

    func tearDownMarkdownPreview() {
        previewRefreshWorkItem?.cancel()
        previewRefreshWorkItem = nil
        markdownPreviewController.tearDown()
    }

    func updateMarkdownBarVisibility() {
        let showMarkdown = !(plainChip?.isOn ?? true) && !isRichTextMode
        markdownBar?.isHidden = !showMarkdown
        markdownBarRule?.isHidden = !showMarkdown
        markdownBarHeightConstraint?.constant = showMarkdown ? max(28, ThemeEngine.shared.snapshot.scaled(28)) : 0
        if !showMarkdown {
            if isMarkdownPreviewActive {
                isMarkdownPreviewActive = false
                applyMarkdownPreviewVisibility()
            } else {
                markdownPreviewController.tearDown()
            }
        }
        if isViewLoaded { view.layoutSubtreeIfNeeded() }
        rebuildKeyViewLoop()
    }

    func applyMarkdownPreviewVisibility() {
        let showPreview = isMarkdownPreviewActive && !(plainChip?.isOn ?? true) && !isRichTextMode
        markdownPreviewToggle?.isOn = showPreview
        markdownPreviewView.isHidden = !showPreview
        replacementScroll?.isHidden = showPreview
        if showPreview {
            refreshPreview()
        } else if (plainChip?.isOn ?? true) || isRichTextMode {
            markdownPreviewController.tearDown()
        }
        rebuildKeyViewLoop()
    }

    func resolveMarkdownPreviewInput(
        for source: String,
        preResolvedStage: String? = nil,
        lookup: @escaping (String) -> String?
    ) -> (markdown: String, literalRanges: [NSRange]) {
        let expanded = MacroRenderer.expand(
            content: source,
            fillValues: [:],
            lookup: lookup
        )
        if expanded.needsFillIn || expanded.failure != nil {
            let resolvedStage: String
            if let preResolvedStage {
                resolvedStage = preResolvedStage
            } else {
                let nested = MacroParser.resolveNested(source, lookup: lookup)
                resolvedStage = MacroPreview.render(nested)
            }
            return (resolvedStage, [])
        }
        return (expanded.text, expanded.literalRanges)
    }

    @objc func toggleMarkdownPreview(_ sender: Any?) {
        guard !(plainChip?.isOn ?? true), !isRichTextMode else { return }
        isMarkdownPreviewActive.toggle()
        applyMarkdownPreviewVisibility()
        if !isMarkdownPreviewActive {
            view.window?.makeFirstResponder(replacementView)
        }
    }

    @objc func applyMarkdownBold(_ sender: Any?) { applyMarkdownFormat(.bold) }
    @objc func applyMarkdownItalic(_ sender: Any?) { applyMarkdownFormat(.italic) }
    @objc func applyMarkdownLink(_ sender: Any?) { applyMarkdownFormat(.link) }
    @objc func applyMarkdownCode(_ sender: Any?) { applyMarkdownFormat(.inlineCode) }
    @objc func applyMarkdownList(_ sender: Any?) { applyMarkdownFormat(.list) }

    private func applyMarkdownFormat(_ action: MarkdownFormatAction) {
        guard !hasImage, !isBuiltInAITransform, !(plainChip?.isOn ?? true), !isRichTextMode else { return }
        let result = MarkdownSyntaxHelper.apply(
            action,
            to: replacementView.string,
            selectedRange: replacementView.selectedRange()
        )
        replacementView.string = result.text
        replacementView.setSelectedRange(result.selectedRange)
        lastTextLength = (replacementView.string as NSString).length
        replacementView.didChangeText()
        if !isMarkdownPreviewActive {
            view.window?.makeFirstResponder(replacementView)
        }
    }
}

// MARK: - Compact Markdown bar buttons

final class MarkdownIconButton: NSButton, ThemeReactive {
    private let symbolName: String
    private let isToggleable: Bool
    private var hovering = false { didSet { needsDisplay = true } }
    private let focusRing = DevTypeFocusRing()
    private var lastSnapshot: ThemeSnapshot = ThemeEngine.shared.snapshot

    var isShowingFocusRing: Bool { focusRing.shouldDraw(for: self) }
    var isShowingNonColorIndicator: Bool { isToggleable && lastSnapshot.differentiateWithoutColor && isOn }
    var activeBorderWidth: CGFloat { (isToggleable && isOn) ? lastSnapshot.strongBorderWidth : lastSnapshot.borderWidth }

    var isOn: Bool = false {
        didSet {
            guard isToggleable else { return }
            setAccessibilityValue(isOn ? 1 : 0)
            invalidateIntrinsicContentSize()
            needsDisplay = true
        }
    }

    init(
        symbol: String,
        title: String,
        isToggleable: Bool = false,
        target: AnyObject?,
        action: Selector?
    ) {
        self.symbolName = symbol
        self.isToggleable = isToggleable
        super.init(frame: .zero)
        self.title = ""
        self.target = target
        self.action = action
        self.toolTip = title
        isBordered = false
        wantsLayer = true
        focusRingType = .none
        translatesAutoresizingMaskIntoConstraints = false
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
        if isToggleable {
            setAccessibilityRole(NSAccessibility.Role.checkBox)
            setAccessibilityValue(0)
        } else {
            setAccessibilityRole(NSAccessibility.Role.button)
        }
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

    override var intrinsicContentSize: NSSize {
        let extraWidth: CGFloat = isShowingNonColorIndicator ? ceil(lastSnapshot.scaled(9)) + 2 : 0
        return NSSize(width: 24 + extraWidth, height: 20)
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
        let isHovered = hovering && isEnabled
        let isActive = isToggleable && isOn
        let lineWidth = activeBorderWidth
        let inset = lineWidth / 2
        let rect = bounds.insetBy(dx: inset, dy: inset)
        let path = NSBezierPath(roundedRect: rect, xRadius: 5, yRadius: 5)
        if isActive {
            DevTypeTheme.accent.withAlphaComponent(isHovered ? 0.34 : 0.24).setFill()
            path.fill()
            if lastSnapshot.increaseContrast {
                DevTypeTheme.accentBright.setStroke()
            } else {
                DevTypeTheme.accent.withAlphaComponent(0.65).setStroke()
            }
            path.lineWidth = lineWidth
            path.stroke()
        } else if isHovered {
            DevTypeTheme.accent.withAlphaComponent(0.18).setFill()
            path.fill()
            let strokeColor = lastSnapshot.increaseContrast
                ? DevTypeTheme.textPrimary
                : DevTypeTheme.accent.withAlphaComponent(0.45)
            strokeColor.setStroke()
            path.lineWidth = lineWidth
            path.stroke()
        } else if isToggleable && lastSnapshot.increaseContrast {
            DevTypeTheme.textSecondary.setStroke()
            path.lineWidth = lineWidth
            path.stroke()
        }

        let color: NSColor
        if !isEnabled {
            color = DevTypeTheme.textTertiary
        } else if isActive || isHovered {
            color = DevTypeTheme.accentBright
        } else {
            color = DevTypeTheme.textSecondary
        }

        let fraction: CGFloat = isEnabled ? 1.0 : 0.45
        if isShowingNonColorIndicator,
           let checkIcon = DevTypeTheme.tintedSymbol(
               "checkmark",
               size: lastSnapshot.scaled(8),
               weight: .bold,
               color: color
           ),
           let icon = DevTypeTheme.tintedSymbol(symbolName, size: 10.5, weight: .semibold, color: color) {
            let spacing: CGFloat = 2
            let totalWidth = checkIcon.size.width + spacing + icon.size.width
            let startX = (bounds.width - totalWidth) / 2
            checkIcon.draw(
                in: NSRect(
                    x: startX,
                    y: (bounds.height - checkIcon.size.height) / 2,
                    width: checkIcon.size.width,
                    height: checkIcon.size.height
                ),
                from: .zero,
                operation: .sourceOver,
                fraction: fraction,
                respectFlipped: true,
                hints: nil
            )
            icon.draw(
                in: NSRect(
                    x: startX + checkIcon.size.width + spacing,
                    y: (bounds.height - icon.size.height) / 2,
                    width: icon.size.width,
                    height: icon.size.height
                ),
                from: .zero,
                operation: .sourceOver,
                fraction: fraction,
                respectFlipped: true,
                hints: nil
            )
        } else if let icon = DevTypeTheme.tintedSymbol(symbolName, size: 10.5, weight: .semibold, color: color) {
            icon.draw(
                in: NSRect(
                    x: (bounds.width - icon.size.width) / 2,
                    y: (bounds.height - icon.size.height) / 2,
                    width: icon.size.width,
                    height: icon.size.height
                ),
                from: .zero,
                operation: .sourceOver,
                fraction: fraction,
                respectFlipped: true,
                hints: nil
            )
        }
        DevTypeTheme.drawFocusRing(for: self, cornerRadius: 5, policy: focusRing)
    }
}

final class MarkdownPreviewToggleButton: NSButton, ThemeReactive {
    private let symbolName: String
    private var hovering = false { didSet { needsDisplay = true } }
    private let focusRing = DevTypeFocusRing()
    private var lastSnapshot: ThemeSnapshot = ThemeEngine.shared.snapshot
    var isShowingFocusRing: Bool { focusRing.shouldDraw(for: self) }
    var isShowingNonColorIndicator: Bool { lastSnapshot.differentiateWithoutColor && isOn }
    var activeBorderWidth: CGFloat { isOn ? lastSnapshot.strongBorderWidth : lastSnapshot.borderWidth }
    func setHoveringForTesting(_ value: Bool) { hovering = value }
    var isOn: Bool = false {
        didSet {
            setAccessibilityValue(isOn ? 1 : 0)
            invalidateIntrinsicContentSize()
            needsDisplay = true
        }
    }

    init(title: String, symbol: String, target: AnyObject?, action: Selector?) {
        self.symbolName = symbol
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
        setAccessibilityRole(NSAccessibility.Role.checkBox)
        setAccessibilityLabel(title)
        setAccessibilityValue(0)
        ThemeEngine.shared.register(self)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func applyTheme(_ snapshot: ThemeSnapshot) {
        lastSnapshot = snapshot
        invalidateIntrinsicContentSize()
        needsDisplay = true
    }

    private var titleFont: NSFont { lastSnapshot.font(for: .micro, weight: .semibold) }

    override var intrinsicContentSize: NSSize {
        let titleSize = (title as NSString).size(withAttributes: [.font: titleFont])
        let iconSlot = lastSnapshot.scaled(11)
        let indicatorWidth: CGFloat = isShowingNonColorIndicator ? lastSnapshot.scaled(10) + 4 : 0
        let height = max(20, ceil(titleSize.height) + 7)
        return NSSize(width: ceil(8 + indicatorWidth + iconSlot + 4 + titleSize.width + 8), height: height)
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
        let path = NSBezierPath(roundedRect: rect, xRadius: 6, yRadius: 6)
        if isOn {
            DevTypeTheme.accent.withAlphaComponent(hovering ? 0.34 : 0.24).setFill()
            path.fill()
            if lastSnapshot.increaseContrast {
                DevTypeTheme.accentBright.setStroke()
            } else {
                DevTypeTheme.accent.withAlphaComponent(0.65).setStroke()
            }
            path.lineWidth = lineWidth
            path.stroke()
        } else if hovering {
            DevTypeTheme.subtleControlFillHover.setFill()
            path.fill()
            (lastSnapshot.increaseContrast ? DevTypeTheme.textPrimary : DevTypeTheme.hairline).setStroke()
            path.lineWidth = lineWidth
            path.stroke()
        } else {
            (lastSnapshot.increaseContrast ? DevTypeTheme.textSecondary : DevTypeTheme.hairline).setStroke()
            path.lineWidth = lineWidth
            path.stroke()
        }

        let fg = isOn ? DevTypeTheme.accentBright : (hovering ? DevTypeTheme.textPrimary : DevTypeTheme.textSecondary)
        var x: CGFloat = 8
        if isShowingNonColorIndicator,
           let checkIcon = DevTypeTheme.tintedSymbol("checkmark", size: lastSnapshot.scaled(9), weight: .bold, color: fg) {
            checkIcon.draw(
                in: NSRect(
                    x: x,
                    y: (bounds.height - checkIcon.size.height) / 2,
                    width: checkIcon.size.width,
                    height: checkIcon.size.height
                ),
                from: .zero,
                operation: .sourceOver,
                fraction: 1.0,
                respectFlipped: true,
                hints: nil
            )
            x += lastSnapshot.scaled(10) + 4
        }
        let iconSlot = lastSnapshot.scaled(11)
        if let icon = DevTypeTheme.tintedSymbol(symbolName, size: lastSnapshot.scaled(10), weight: .semibold, color: fg) {
            icon.draw(
                in: NSRect(
                    x: x,
                    y: (bounds.height - icon.size.height) / 2,
                    width: icon.size.width,
                    height: icon.size.height
                ),
                from: .zero,
                operation: .sourceOver,
                fraction: 1.0,
                respectFlipped: true,
                hints: nil
            )
        }
        x += iconSlot + 4
        let attrs: [NSAttributedString.Key: Any] = [.font: titleFont, .foregroundColor: fg]
        let size = (title as NSString).size(withAttributes: attrs)
        (title as NSString).draw(
            at: NSPoint(x: x, y: (bounds.height - size.height) / 2),
            withAttributes: attrs
        )
        DevTypeTheme.drawFocusRing(for: self, cornerRadius: 6, policy: focusRing)
    }
}
