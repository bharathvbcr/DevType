import AppKit
import ExpanderEngine
import UniformTypeIdentifiers

// MARK: - Expansion stage

/// Live simulation strip: [:trigger]▎ → expansion preview. The trigger chip and
/// caret react to the trigger field; the preview renders macros in real time.
final class ExpansionStageView: NSView {
    private let chip = NSView()
    private let chipLabel: NSTextField
    private let inputDelimiterCap = NSView()
    private let inputDelimiterLabel: NSTextField
    private let caret = NSView()
    private let arrowView = NSImageView()
    private let previewLabel: NSTextField
    private let outputDelimiterCap = NSView()
    private let outputDelimiterLabel: NSTextField
    private let fillPill = PillBadgeView(text: "", tint: DevTypeTheme.statusOrange)

    // §4: the stage conveys everything through position, tint and a blinking
    // caret. These keep a text equivalent so the strip has an AX value.
    private var currentTrigger = ""
    private var currentPreview = ""
    private var currentFillIns: String?
    private var currentDelimiterMode: ExpansionDelimiterMode = .keepDelimiter
    private var currentlyInvalid = false

    override init(frame frameRect: NSRect) {
        let spaceTitle = LocalizationManager.shared.s("editor.stage.delimiterKey")
        chipLabel = DevTypeTheme.makeLabel(":trigger", font: DevTypeTheme.mono(12, .bold), color: DevTypeTheme.textTertiary)
        inputDelimiterLabel = DevTypeTheme.makeLabel(spaceTitle, font: DevTypeTheme.mono(10.5, .medium), color: DevTypeTheme.textSecondary)
        previewLabel = DevTypeTheme.makeLabel("—", font: DevTypeTheme.mono(11.5), color: DevTypeTheme.textTertiary)
        outputDelimiterLabel = DevTypeTheme.makeLabel(spaceTitle, font: DevTypeTheme.mono(10.5, .medium), color: DevTypeTheme.accentBright)
        super.init(frame: frameRect)
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false
        layer?.cornerRadius = 12
        layer?.backgroundColor = NSColor.black.withAlphaComponent(0.28).cgColor
        layer?.borderWidth = 1
        layer?.borderColor = DevTypeTheme.accent.withAlphaComponent(0.22).cgColor

        chip.wantsLayer = true
        chip.translatesAutoresizingMaskIntoConstraints = false
        chip.layer?.cornerRadius = 7
        chip.layer?.borderWidth = 1
        chipLabel.translatesAutoresizingMaskIntoConstraints = false
        chipLabel.lineBreakMode = .byTruncatingTail
        chipLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        chip.addSubview(chipLabel)

        Self.styleDelimiterCap(
            inputDelimiterCap,
            label: inputDelimiterLabel,
            background: NSColor.white.withAlphaComponent(0.08),
            border: NSColor.white.withAlphaComponent(0.18)
        )
        inputDelimiterCap.isHidden = true

        Self.styleDelimiterCap(
            outputDelimiterCap,
            label: outputDelimiterLabel,
            background: DevTypeTheme.accent.withAlphaComponent(0.16),
            border: DevTypeTheme.accent.withAlphaComponent(0.45)
        )
        outputDelimiterCap.isHidden = true

        let inputStack = NSStackView(views: [chip, inputDelimiterCap])
        inputStack.orientation = .horizontal
        inputStack.alignment = .centerY
        inputStack.spacing = 5
        inputStack.translatesAutoresizingMaskIntoConstraints = false

        caret.wantsLayer = true
        caret.translatesAutoresizingMaskIntoConstraints = false
        caret.layer?.cornerRadius = 1
        caret.layer?.backgroundColor = DevTypeTheme.accentBright.cgColor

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
        outputDelimiterCap.setContentCompressionResistancePriority(.required, for: .horizontal)
        outputDelimiterCap.setContentHuggingPriority(.required, for: .horizontal)

        let outputStack = NSStackView(views: [previewLabel, outputDelimiterCap])
        outputStack.orientation = .horizontal
        outputStack.alignment = .centerY
        outputStack.spacing = 6
        outputStack.translatesAutoresizingMaskIntoConstraints = false
        outputStack.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        fillPill.isHidden = true

        addSubview(inputStack)
        addSubview(caret)
        addSubview(arrowView)
        addSubview(outputStack)
        addSubview(fillPill)

        NSLayoutConstraint.activate([
            inputStack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            inputStack.centerYAnchor.constraint(equalTo: centerYAnchor),

            chipLabel.leadingAnchor.constraint(equalTo: chip.leadingAnchor, constant: 9),
            chipLabel.trailingAnchor.constraint(equalTo: chip.trailingAnchor, constant: -9),
            chipLabel.topAnchor.constraint(equalTo: chip.topAnchor, constant: 5),
            chipLabel.bottomAnchor.constraint(equalTo: chip.bottomAnchor, constant: -5),

            caret.leadingAnchor.constraint(equalTo: inputStack.trailingAnchor, constant: 5),
            caret.centerYAnchor.constraint(equalTo: centerYAnchor),
            caret.widthAnchor.constraint(equalToConstant: 2),
            caret.heightAnchor.constraint(equalToConstant: 16),

            arrowView.leadingAnchor.constraint(equalTo: caret.trailingAnchor, constant: 9),
            arrowView.centerYAnchor.constraint(equalTo: centerYAnchor),
            arrowView.widthAnchor.constraint(equalToConstant: 13),
            arrowView.heightAnchor.constraint(equalToConstant: 13),

            outputStack.leadingAnchor.constraint(equalTo: arrowView.trailingAnchor, constant: 9),
            outputStack.centerYAnchor.constraint(equalTo: centerYAnchor),
            outputStack.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -12),

            fillPill.topAnchor.constraint(equalTo: topAnchor, constant: 7),
            fillPill.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8)
        ])

        // Blinking caret — the stage feels alive, like typing.
        let blink = CABasicAnimation(keyPath: "opacity")
        blink.fromValue = 1.0
        blink.toValue = 0.12
        blink.duration = 0.55
        blink.autoreverses = true
        blink.repeatCount = .infinity
        caret.layer?.add(blink, forKey: "devtype.caret")

        updateTrigger("")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private static func styleDelimiterCap(
        _ container: NSView,
        label: NSTextField,
        background: NSColor,
        border: NSColor
    ) {
        container.wantsLayer = true
        container.translatesAutoresizingMaskIntoConstraints = false
        container.layer?.cornerRadius = 5
        container.layer?.backgroundColor = background.cgColor
        container.layer?.borderWidth = 1
        container.layer?.borderColor = border.cgColor
        label.translatesAutoresizingMaskIntoConstraints = false
        label.setContentCompressionResistancePriority(.required, for: .horizontal)
        container.addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 6),
            label.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -6),
            label.topAnchor.constraint(equalTo: container.topAnchor, constant: 3),
            label.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -3)
        ])
    }

    func updateTrigger(_ trigger: String) {
        let trimmed = trigger.trimmingCharacters(in: .whitespaces)
        let empty = trimmed.isEmpty
        chipLabel.stringValue = empty ? ":trigger" : trimmed
        chipLabel.textColor = empty ? DevTypeTheme.textTertiary : DevTypeTheme.accentBright
        chip.layer?.backgroundColor = (
            empty ? NSColor.white.withAlphaComponent(0.05) : DevTypeTheme.accent.withAlphaComponent(0.16)
        ).cgColor
        chip.layer?.borderColor = (
            empty ? DevTypeTheme.hairline : DevTypeTheme.accent.withAlphaComponent(0.45)
        ).cgColor
        currentTrigger = trimmed
        refreshDelimiterCaps()
        refreshAccessibility()
    }

    func updateDelimiterMode(_ mode: ExpansionDelimiterMode) {
        currentDelimiterMode = mode
        refreshDelimiterCaps()
        refreshAccessibility()
    }

    func updatePreview(_ rendered: String, fillInsText: String?) {
        if rendered.isEmpty {
            previewLabel.stringValue = "—"
            previewLabel.textColor = DevTypeTheme.textTertiary
        } else {
            previewLabel.stringValue = MacroPreview.clampedForStage(rendered)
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
        refreshDelimiterCaps()
        refreshAccessibility()
    }

    private func refreshDelimiterCaps() {
        inputDelimiterCap.isHidden = currentTrigger.isEmpty || !currentDelimiterMode.requiresDelimiter
        outputDelimiterCap.isHidden = currentPreview.isEmpty || !currentDelimiterMode.keepsDelimiter
    }

    /// Conflict state: the chip goes crimson so an invalid trigger is visible in
    /// the hero strip even before the eye reaches the inline error label.
    func setInvalid(_ invalid: Bool) {
        currentlyInvalid = invalid
        guard invalid else {
            updateTrigger(chipLabel.stringValue == ":trigger" ? "" : chipLabel.stringValue)
            return
        }
        chipLabel.textColor = DevTypeTheme.accentBright
        chip.layer?.backgroundColor = DevTypeTheme.accent.withAlphaComponent(0.26).cgColor
        chip.layer?.borderColor = DevTypeTheme.accentBright.withAlphaComponent(0.75).cgColor
        refreshAccessibility()
    }

    /// §4: the whole strip speaks as one static-text element. Before this it was
    /// five unlabelled subviews inside a plain NSView, so VoiceOver announced
    /// nothing at all for the editor's most informative surface. The invalid
    /// state is spoken too — it was previously carried by chip tint alone (§5.2).
    private func refreshAccessibility() {
        let loc = LocalizationManager.shared
        dtHideSubviewsFromAccessibility()
        var value: String
        if currentTrigger.isEmpty {
            value = loc.s("ax.editor.stage.empty")
        } else {
            let modeKey: String
            switch currentDelimiterMode {
            case .immediate: modeKey = "editor.delimiterMode.immediate"
            case .keepDelimiter: modeKey = "editor.delimiterMode.keepDelimiter"
            case .abandonDelimiter: modeKey = "editor.delimiterMode.abandonDelimiter"
            }
            value = loc.s(
                "ax.editor.stage.value",
                currentTrigger,
                currentPreview.isEmpty ? "—" : currentPreview
            ) + ". " + loc.s(modeKey)
        }
        if let currentFillIns {
            value += ". " + currentFillIns
        }
        if currentlyInvalid {
            value += ". " + loc.s("editor.error.duplicateLive")
        }
        dtApplyAccessibility(
            role: NSAccessibility.Role.staticText,
            label: loc.s("ax.editor.stage"),
            value: value
        )
    }
}
