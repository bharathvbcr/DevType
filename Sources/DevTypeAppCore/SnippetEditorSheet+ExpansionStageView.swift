import AppKit
import ExpanderEngine
import UniformTypeIdentifiers

// MARK: - Expansion stage

/// Live simulation strip: [:trigger]▎ → expansion preview. The trigger chip and
/// caret react to the trigger field; the preview renders macros in real time.
final class ExpansionStageView: NSView, ThemeReactive {
    private let chip = NSView()
    private let errorIconView = NSImageView()
    private let chipLabel: NSTextField
    private var lastSnapshot: ThemeSnapshot = ThemeEngine.shared.snapshot
    private var caretHeightConstraint: NSLayoutConstraint?
    private var arrowWidthConstraint: NSLayoutConstraint?
    private var arrowHeightConstraint: NSLayoutConstraint?

    var isShowingValidationErrorIcon: Bool { !errorIconView.isHidden }
    var chipBorderWidthForTesting: CGFloat { chip.layer?.borderWidth ?? 0 }
    private let delimiterPlusLabel: NSTextField
    private let delimiterChip = ThemedSurfaceView(
        background: { DevTypeTheme.subtleControlFill },
        border: { DevTypeTheme.hairline },
        borderWidth: 1,
        cornerRadius: 6,
        observesDisplayOptions: true
    )
    private let delimiterChipLabel: NSTextField
    private let caret = NSView()
    private let arrowView = NSImageView()
    private let previewLabel: NSTextField
    private let keptDelimiterChip = ThemedSurfaceView(
        background: { DevTypeTheme.subtleControlFill },
        border: { DevTypeTheme.hairline },
        borderWidth: 1,
        cornerRadius: 5,
        observesDisplayOptions: true
    )
    private let keptDelimiterLabel: NSTextField
    private let fillPill = PillBadgeView(text: "", tint: DevTypeTheme.statusOrange)
    let testRunButton = CapsuleButton(title: "", symbol: "play.fill", style: .secondary)
    private var previewTrailingToEdgeConstraint: NSLayoutConstraint?
    private var previewTrailingToTestRunConstraint: NSLayoutConstraint?
    var onTestRun: (() -> Void)?

    // §4: the stage conveys everything through position, tint and a blinking
    // caret. These keep a text equivalent so the strip has an AX value.
    private let summaryAccessibilityElement = NSAccessibilityElement()
    private var currentTrigger = ""
    private var currentPreview = ""
    private var currentFillIns: String?
    private var triggerValidation: SnippetEditorTriggerValidation = .empty
    private var validationLoc: LocalizationManager = .shared
    private var currentlyInvalid: Bool { triggerValidation.isError }
    private var currentDelimiterMode: ExpansionDelimiterMode = .immediate
    private var currentDelimiterSet: DelimiterSet = .allNonWord

    override init(frame frameRect: NSRect) {
        chipLabel = DevTypeTheme.makeLabel(":trigger", style: .footnote, weight: .bold, family: .monospaced, color: DevTypeTheme.textTertiary)
        delimiterPlusLabel = DevTypeTheme.makeLabel("+", style: .caption2, weight: .semibold, color: DevTypeTheme.textTertiary)
        delimiterChipLabel = DevTypeTheme.makeLabel("Space", style: .micro, weight: .medium, family: .monospaced, color: DevTypeTheme.textSecondary)
        previewLabel = DevTypeTheme.makeLabel("—", style: .caption, family: .monospaced, color: DevTypeTheme.textTertiary)
        keptDelimiterLabel = DevTypeTheme.makeLabel("Space", style: .tiny, weight: .medium, family: .monospaced, color: DevTypeTheme.textTertiary)
        super.init(frame: frameRect)
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false
        layer?.cornerRadius = 12
        layer?.borderWidth = 1

        chip.wantsLayer = true
        chip.translatesAutoresizingMaskIntoConstraints = false
        chip.layer?.cornerRadius = 7
        chip.layer?.borderWidth = 1
        errorIconView.translatesAutoresizingMaskIntoConstraints = false
        errorIconView.imageScaling = .scaleProportionallyUpOrDown
        errorIconView.isHidden = true
        errorIconView.dtSetAccessibilityElement(false)
        errorIconView.setContentHuggingPriority(.required, for: .horizontal)
        errorIconView.setContentCompressionResistancePriority(.required, for: .horizontal)
        chipLabel.translatesAutoresizingMaskIntoConstraints = false
        chipLabel.lineBreakMode = .byTruncatingTail
        // Above the preview, which must give way first. Both were at low priority, so a long
        // replacement squeezed the trigger out and left an empty pill. The cap on the chip's
        // width (below) keeps a long trigger from doing the same to the preview.
        chipLabel.setContentCompressionResistancePriority(NSLayoutConstraint.Priority(740), for: .horizontal)
        let chipContentStack = NSStackView(views: [errorIconView, chipLabel])
        chipContentStack.orientation = .horizontal
        chipContentStack.alignment = .centerY
        chipContentStack.spacing = 5
        chipContentStack.translatesAutoresizingMaskIntoConstraints = false
        chip.addSubview(chipContentStack)

        delimiterPlusLabel.translatesAutoresizingMaskIntoConstraints = false
        delimiterPlusLabel.isHidden = true

        delimiterChip.translatesAutoresizingMaskIntoConstraints = false
        delimiterChip.identifier = NSUserInterfaceItemIdentifier("editor.stage.delimiterChip")
        delimiterChip.isHidden = true
        delimiterChipLabel.translatesAutoresizingMaskIntoConstraints = false
        delimiterChip.addSubview(delimiterChipLabel)

        keptDelimiterChip.translatesAutoresizingMaskIntoConstraints = false
        keptDelimiterChip.identifier = NSUserInterfaceItemIdentifier("editor.stage.keptDelimiterChip")
        keptDelimiterChip.isHidden = true
        keptDelimiterLabel.translatesAutoresizingMaskIntoConstraints = false
        keptDelimiterChip.addSubview(keptDelimiterLabel)

        let triggerGroup = NSStackView(views: [chip, delimiterPlusLabel, delimiterChip, caret])
        triggerGroup.orientation = .horizontal
        triggerGroup.alignment = .centerY
        triggerGroup.spacing = 5
        triggerGroup.translatesAutoresizingMaskIntoConstraints = false

        caret.wantsLayer = true
        caret.translatesAutoresizingMaskIntoConstraints = false
        caret.identifier = NSUserInterfaceItemIdentifier("editor.stage.caret")
        caret.layer?.cornerRadius = 1

        arrowView.translatesAutoresizingMaskIntoConstraints = false
        arrowView.image = DevTypeTheme.tintedSymbol("arrow.right", size: 11, weight: .bold, color: DevTypeTheme.accent)
        arrowView.imageScaling = .scaleProportionallyUpOrDown

        previewLabel.translatesAutoresizingMaskIntoConstraints = false
        previewLabel.lineBreakMode = .byTruncatingTail
        // A label's intrinsic width counts toward the content view's fitting size, and a
        // borderless panel is sized from that — so a label that wants to be 900pt wide *widens
        // the window*. That is the "editor grows as I type" bug: this strip previews the
        // replacement text, so every character typed pushed the panel out. Let it be compressed
        // and truncated instead; `lineBreakMode` above is what makes that read correctly.
        previewLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        previewLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
        keptDelimiterChip.setContentCompressionResistancePriority(.required, for: .horizontal)
        // The fill-in count sits in the row. Pinned to the corner, it overlapped a long preview.
        let previewGroup = NSStackView(views: [previewLabel, keptDelimiterChip, fillPill])
        previewGroup.orientation = .horizontal
        previewGroup.alignment = .centerY
        previewGroup.spacing = 6
        previewGroup.translatesAutoresizingMaskIntoConstraints = false
        fillPill.isHidden = true

        testRunButton.isHidden = true
        testRunButton.target = self
        testRunButton.action = #selector(testRunTapped)
        testRunButton.setContentHuggingPriority(.required, for: .horizontal)
        testRunButton.setContentCompressionResistancePriority(.required, for: .horizontal)

        addSubview(triggerGroup)
        addSubview(arrowView)
        addSubview(previewGroup)
        addSubview(testRunButton)

        let trailingToEdge = previewGroup.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -12)
        let trailingToTestRun = previewGroup.trailingAnchor.constraint(lessThanOrEqualTo: testRunButton.leadingAnchor, constant: -8)
        trailingToTestRun.isActive = false
        previewTrailingToEdgeConstraint = trailingToEdge
        previewTrailingToTestRunConstraint = trailingToTestRun

        let caretHeight = caret.heightAnchor.constraint(equalToConstant: 16)
        caretHeightConstraint = caretHeight
        let arrowWidth = arrowView.widthAnchor.constraint(equalToConstant: 13)
        let arrowHeight = arrowView.heightAnchor.constraint(equalToConstant: 13)
        arrowWidthConstraint = arrowWidth
        arrowHeightConstraint = arrowHeight

        NSLayoutConstraint.activate([
            triggerGroup.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            triggerGroup.centerYAnchor.constraint(equalTo: centerYAnchor),

            chip.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, multiplier: 0.4),
            chipContentStack.leadingAnchor.constraint(equalTo: chip.leadingAnchor, constant: 9),
            chipContentStack.trailingAnchor.constraint(equalTo: chip.trailingAnchor, constant: -9),
            chipContentStack.topAnchor.constraint(equalTo: chip.topAnchor, constant: 5),
            chipContentStack.bottomAnchor.constraint(equalTo: chip.bottomAnchor, constant: -5),

            delimiterChipLabel.leadingAnchor.constraint(equalTo: delimiterChip.leadingAnchor, constant: 6),
            delimiterChipLabel.trailingAnchor.constraint(equalTo: delimiterChip.trailingAnchor, constant: -6),
            delimiterChipLabel.topAnchor.constraint(equalTo: delimiterChip.topAnchor, constant: 4),
            delimiterChipLabel.bottomAnchor.constraint(equalTo: delimiterChip.bottomAnchor, constant: -4),

            caret.widthAnchor.constraint(equalToConstant: 2),
            caretHeight,

            arrowView.leadingAnchor.constraint(equalTo: triggerGroup.trailingAnchor, constant: 9),
            arrowView.centerYAnchor.constraint(equalTo: centerYAnchor),
            arrowWidth,
            arrowHeight,

            previewGroup.leadingAnchor.constraint(equalTo: arrowView.trailingAnchor, constant: 9),
            previewGroup.centerYAnchor.constraint(equalTo: centerYAnchor),
            trailingToEdge,

            keptDelimiterLabel.leadingAnchor.constraint(equalTo: keptDelimiterChip.leadingAnchor, constant: 5),
            keptDelimiterLabel.trailingAnchor.constraint(equalTo: keptDelimiterChip.trailingAnchor, constant: -5),
            keptDelimiterLabel.topAnchor.constraint(equalTo: keptDelimiterChip.topAnchor, constant: 3),
            keptDelimiterLabel.bottomAnchor.constraint(equalTo: keptDelimiterChip.bottomAnchor, constant: -3),

            testRunButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            testRunButton.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])

        setContentHuggingPriority(.required, for: .vertical)
        setContentCompressionResistancePriority(.required, for: .vertical)

        updateTrigger("")
        // Registers once; applyImmediately runs applyTheme, which owns the caret blink so
        // Reduce Motion can add or remove it live.
        ThemeEngine.shared.register(self, applyImmediately: true)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var intrinsicContentSize: NSSize {
        let chipFont = lastSnapshot.font(for: .footnote, weight: .bold, family: .monospaced)
        let chipLineHeight = ceil(("Xg" as NSString).size(withAttributes: [.font: chipFont]).height)
        let height = max(60, chipLineHeight + 28, lastSnapshot.controlHeight + 16)
        return NSSize(width: NSView.noIntrinsicMetric, height: height)
    }

    func applyTheme(_ snapshot: ThemeSnapshot) {
        lastSnapshot = snapshot
        caretHeightConstraint?.constant = snapshot.scaled(16)
        let arrowSide = snapshot.scaled(13)
        arrowWidthConstraint?.constant = arrowSide
        arrowHeightConstraint?.constant = arrowSide
        arrowView.image = DevTypeTheme.tintedSymbol(
            "arrow.right",
            size: snapshot.scaled(11),
            weight: .bold,
            color: DevTypeTheme.accent
        )
        applyCaretBlink(reduceMotion: snapshot.reduceMotion)
        applyAppearance()
        invalidateIntrinsicContentSize()
    }

    private func applyCaretBlink(reduceMotion: Bool) {
        if reduceMotion {
            caret.layer?.removeAnimation(forKey: "devtype.caret")
            caret.layer?.opacity = 1.0
        } else if caret.layer?.animation(forKey: "devtype.caret") == nil {
            // Blinking caret — the stage feels alive, like typing.
            let blink = CABasicAnimation(keyPath: "opacity")
            blink.fromValue = 1.0
            blink.toValue = 0.12
            blink.duration = 0.55
            blink.autoreverses = true
            blink.repeatCount = .infinity
            caret.layer?.add(blink, forKey: "devtype.caret")
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyAppearance()
    }

    override func layout() {
        super.layout()
        if !testRunButton.isHidden {
            summaryAccessibilityElement.setAccessibilityFrame(accessibilityFrame())
        }
    }

    func updateTrigger(
        _ trigger: String,
        delimiterMode: ExpansionDelimiterMode? = nil,
        delimiterSet: DelimiterSet? = nil
    ) {
        let trimmed = trigger.trimmingCharacters(in: .whitespaces)
        let empty = trimmed.isEmpty
        chipLabel.stringValue = empty ? ":trigger" : trimmed
        chipLabel.textColor = empty ? DevTypeTheme.textTertiary : DevTypeTheme.accentBright
        currentTrigger = trimmed
        applyChipAppearance()
        if let delimiterMode { currentDelimiterMode = delimiterMode }
        if let delimiterSet { currentDelimiterSet = delimiterSet }
        refreshDelimiterBadges()
        refreshAccessibility()
    }

    private func sampleDelimiterTitle() -> String {
        switch currentDelimiterSet {
        case .allNonWord, .whitespaceOnly:
            return LocalizationManager.shared.s("editor.stage.delimiter.space")
        case .custom(let chars):
            if let first = chars.first {
                switch first {
                case " ": return LocalizationManager.shared.s("editor.stage.delimiter.space")
                case "\t": return "Tab"
                case "\n", "\r": return "↩"
                default: return String(first)
                }
            }
            return LocalizationManager.shared.s("editor.stage.delimiter.space")
        }
    }

    private func refreshDelimiterBadges() {
        let showTriggerDelimiter = !currentTrigger.isEmpty && currentDelimiterMode.requiresDelimiter
        let sample = sampleDelimiterTitle()
        delimiterChipLabel.stringValue = sample
        delimiterPlusLabel.isHidden = !showTriggerDelimiter
        delimiterChip.isHidden = !showTriggerDelimiter

        let showKeptDelimiter = !currentTrigger.isEmpty
            && !currentPreview.isEmpty
            && currentDelimiterMode == .keepDelimiter
        keptDelimiterLabel.stringValue = sample
        keptDelimiterChip.isHidden = !showKeptDelimiter
    }

    func updatePreview(_ rendered: String, fillInsText: String?) {
        if rendered.isEmpty {
            previewLabel.stringValue = "—"
            previewLabel.textColor = DevTypeTheme.textTertiary
        } else {
            // One line: a line break made the label taller than the strip and pushed the text up.
            previewLabel.stringValue = SnippetOneLinePreview.text(MacroPreview.clampedForStage(rendered))
            previewLabel.textColor = DevTypeTheme.textSecondary
        }
        if let fillInsText {
            fillPill.update(text: fillInsText, tint: DevTypeTheme.statusOrange)
            fillPill.isHidden = false
        } else {
            fillPill.isHidden = true
        }
        currentPreview = rendered
        currentFillIns = fillInsText
        refreshDelimiterBadges()
        refreshAccessibility()
    }

    func updateScriptState(
        hasExecutable: Bool,
        isApproved: Bool,
        isGloballyEnabled: Bool,
        isRunning: Bool,
        loc: LocalizationManager = .shared
    ) {
        testRunButton.isHidden = !hasExecutable
        previewTrailingToEdgeConstraint?.isActive = !hasExecutable
        previewTrailingToTestRunConstraint?.isActive = hasExecutable
        if hasExecutable {
            testRunButton.title = loc.s(isRunning ? "editor.script.testing" : "editor.script.testRun")
            testRunButton.isEnabled = isApproved && isGloballyEnabled && !isRunning
            testRunButton.setAccessibilityLabel(
                loc.s(isRunning ? "ax.editor.script.testing" : "ax.editor.script.testRun")
            )
            testRunButton.dtSetAccessibilityElement(true)
        }
        refreshAccessibility()
    }

    @objc private func testRunTapped() {
        onTestRun?()
    }

    /// Binds the hero chip tint and VoiceOver value to the structured trigger validation state.
    func applyTriggerValidation(
        _ validation: SnippetEditorTriggerValidation,
        loc: LocalizationManager = .shared
    ) {
        triggerValidation = validation
        validationLoc = loc
        if validation.isError {
            chipLabel.textColor = DevTypeTheme.accentBright
        } else {
            chipLabel.textColor = currentTrigger.isEmpty ? DevTypeTheme.textTertiary : DevTypeTheme.accentBright
        }
        applyChipAppearance()
        refreshAccessibility()
    }

    private func applyAppearance() {
        // swiftlint:disable no_raw_layer_cgcolor
        dtPerformWithEffectiveAppearance {
            layer?.backgroundColor = DevTypeTheme.editorWellBackgroundStrong.cgColor
            layer?.borderWidth = lastSnapshot.borderWidth
            layer?.borderColor = (
                lastSnapshot.increaseContrast
                    ? DevTypeTheme.accentBright
                    : DevTypeTheme.accent.withAlphaComponent(0.22)
            ).cgColor
            caret.layer?.backgroundColor = DevTypeTheme.accentBright.cgColor
        }
        // swiftlint:enable no_raw_layer_cgcolor
        applyChipAppearance()
    }

    private func applyChipAppearance() {
        let showErrorIcon = currentlyInvalid && lastSnapshot.differentiateWithoutColor
        errorIconView.isHidden = !showErrorIcon
        if showErrorIcon {
            errorIconView.image = DevTypeTheme.tintedSymbol(
                "exclamationmark.triangle.fill",
                size: lastSnapshot.scaled(11),
                weight: .semibold,
                color: DevTypeTheme.accentBright
            )
        }
        // swiftlint:disable no_raw_layer_cgcolor
        dtPerformWithEffectiveAppearance {
            if currentlyInvalid {
                chip.layer?.backgroundColor = DevTypeTheme.accent.withAlphaComponent(0.26).cgColor
                chip.layer?.borderWidth = lastSnapshot.strongBorderWidth
                chip.layer?.borderColor = (
                    lastSnapshot.increaseContrast
                        ? DevTypeTheme.accentBright
                        : DevTypeTheme.accentBright.withAlphaComponent(0.75)
                ).cgColor
            } else {
                let empty = currentTrigger.isEmpty
                chip.layer?.backgroundColor = (
                    empty ? DevTypeTheme.subtleControlFill : DevTypeTheme.accent.withAlphaComponent(0.16)
                ).cgColor
                chip.layer?.borderWidth = lastSnapshot.borderWidth
                if lastSnapshot.increaseContrast {
                    chip.layer?.borderColor = (
                        empty ? DevTypeTheme.textSecondary : DevTypeTheme.accentBright
                    ).cgColor
                } else {
                    chip.layer?.borderColor = (
                        empty ? DevTypeTheme.hairline : DevTypeTheme.accent.withAlphaComponent(0.45)
                    ).cgColor
                }
            }
        }
        // swiftlint:enable no_raw_layer_cgcolor
    }

    /// §4: the whole strip speaks as one static-text element. Before this it was
    /// five unlabelled subviews inside a plain NSView, so VoiceOver announced
    /// nothing at all for the editor's most informative surface. The invalid
    /// state is spoken too — it was previously carried by chip tint alone (§5.2).
    private func refreshAccessibility() {
        let loc = validationLoc
        dtHideSubviewsFromAccessibility()
        var value: String
        if currentTrigger.isEmpty {
            value = loc.s("ax.editor.stage.empty")
        } else {
            value = loc.s(
                "ax.editor.stage.value",
                currentTrigger,
                currentPreview.isEmpty ? "—" : currentPreview
            )
        }
        if let currentFillIns {
            value += ". " + currentFillIns
        }
        if let errorReason = triggerValidation.errorMessage(loc: loc) {
            value += ". " + errorReason
        }
        let stageLabel = loc.s("ax.editor.stage")
        if testRunButton.isHidden {
            setAccessibilityChildren(nil)
            dtApplyAccessibility(
                role: NSAccessibility.Role.staticText,
                label: stageLabel,
                value: value
            )
        } else {
            summaryAccessibilityElement.setAccessibilityElement(true)
            summaryAccessibilityElement.setAccessibilityRole(.staticText)
            summaryAccessibilityElement.setAccessibilityParent(self)
            summaryAccessibilityElement.setAccessibilityLabel(stageLabel)
            summaryAccessibilityElement.setAccessibilityValue(value)
            summaryAccessibilityElement.setAccessibilityFrame(accessibilityFrame())
            testRunButton.dtSetAccessibilityElement(true)
            dtApplyAccessibility(
                role: NSAccessibility.Role.group,
                label: stageLabel,
                value: value,
                isElement: false
            )
            setAccessibilityChildren([summaryAccessibilityElement, testRunButton])
        }
    }
}
