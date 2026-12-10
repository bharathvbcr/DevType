import AppKit
import ExpanderEngine

// MARK: - Speech Output Popover

/// Compact popover anchored to the Configure button inside the Voice options card.
/// Edits on-device speech voice, rate, pitch, and volume immediately and provides
/// local `AVSpeechSynthesizer` preview playback.
final class SpeechOutputPopoverViewController: NSViewController {

    private let loc = LocalizationManager.shared
    private let previewService: any SpeechOutputPreviewServicing
    private let onPreferencesChanged: () -> Void
    private let onRequestClose: () -> Void

    let voicePopup = NSPopUpButton(frame: .zero, pullsDown: false)
    let rateSlider = NSSlider()
    let rateValueLabel = DevTypeTheme.makeLabel(
        "",
        font: DevTypeTheme.mono(11),
        color: DevTypeTheme.textSecondary
    )
    let pitchSlider = NSSlider()
    let pitchValueLabel = DevTypeTheme.makeLabel(
        "",
        font: DevTypeTheme.mono(11),
        color: DevTypeTheme.textSecondary
    )
    let volumeSlider = NSSlider()
    let volumeValueLabel = DevTypeTheme.makeLabel(
        "",
        font: DevTypeTheme.mono(11),
        color: DevTypeTheme.textSecondary
    )
    private(set) var previewButton: CapsuleButton!
    private(set) var resetButton: CapsuleButton!

    private var installedVoices: [SpeechVoiceDescriptor] = []

    init(
        previewService: any SpeechOutputPreviewServicing,
        onPreferencesChanged: @escaping () -> Void,
        onRequestClose: @escaping () -> Void
    ) {
        self.previewService = previewService
        self.onPreferencesChanged = onPreferencesChanged
        self.onRequestClose = onRequestClose
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    // MARK: - Formatting

    static func formattedRate(_ rate: Float) -> String {
        let clamped = VoicePreferences.clampSpeechRate(rate)
        let multiplier = Double(clamped / VoicePreferences.defaultSpeechRate)
        return String(format: "%.1fx", multiplier)
    }

    static func formattedPitch(_ pitch: Float) -> String {
        let clamped = VoicePreferences.clampSpeechPitch(pitch)
        return String(format: "%.1fx", Double(clamped))
    }

    static func formattedVolume(_ volume: Float) -> String {
        let clamped = VoicePreferences.clampSpeechVolume(volume)
        return String(format: "%.0f%%", Double(clamped) * 100.0)
    }

    // MARK: - View lifecycle

    override func loadView() {
        let root = NSView()
        root.translatesAutoresizingMaskIntoConstraints = false

        let titleLabel = DevTypeTheme.makeLabel(
            loc.s("prefs.voice.speech.popover.title"),
            font: DevTypeTheme.font(13, .bold),
            color: DevTypeTheme.textPrimary
        )
        titleLabel.translatesAutoresizingMaskIntoConstraints = false

        let subtitleLabel = DevTypeTheme.makeLabel(
            loc.s("prefs.voice.speech.popover.subtitle"),
            font: DevTypeTheme.font(11),
            color: DevTypeTheme.textTertiary,
            wrapping: true
        )
        subtitleLabel.translatesAutoresizingMaskIntoConstraints = false

        let headerStack = NSStackView(views: [titleLabel, subtitleLabel])
        headerStack.orientation = .vertical
        headerStack.alignment = .leading
        headerStack.spacing = 2
        headerStack.translatesAutoresizingMaskIntoConstraints = false

        // Voice selector
        voicePopup.translatesAutoresizingMaskIntoConstraints = false
        voicePopup.target = self
        voicePopup.action = #selector(voiceSelectionChanged(_:))
        voicePopup.setAccessibilityLabel(loc.s("prefs.voice.speech.voice"))
        voicePopup.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let voiceRow = makeVoiceSelectorRow()

        // Sliders
        configureSlider(
            rateSlider,
            range: VoicePreferences.speechRateRange,
            accessibilityLabel: loc.s("prefs.voice.speech.rate"),
            action: #selector(rateSliderChanged(_:))
        )
        let rateRow = makeSliderRow(
            title: loc.s("prefs.voice.speech.rate"),
            slider: rateSlider,
            valueLabel: rateValueLabel
        )

        configureSlider(
            pitchSlider,
            range: VoicePreferences.speechPitchRange,
            accessibilityLabel: loc.s("prefs.voice.speech.pitch"),
            action: #selector(pitchSliderChanged(_:))
        )
        let pitchRow = makeSliderRow(
            title: loc.s("prefs.voice.speech.pitch"),
            slider: pitchSlider,
            valueLabel: pitchValueLabel
        )

        configureSlider(
            volumeSlider,
            range: VoicePreferences.speechVolumeRange,
            accessibilityLabel: loc.s("prefs.voice.speech.volume"),
            action: #selector(volumeSliderChanged(_:))
        )
        let volumeRow = makeSliderRow(
            title: loc.s("prefs.voice.speech.volume"),
            slider: volumeSlider,
            valueLabel: volumeValueLabel
        )

        let divider = DevTypeTheme.makeHairline()

        let preview = CapsuleButton(
            title: loc.s("prefs.voice.speech.preview"),
            symbol: "play.fill",
            style: .primary,
            target: self,
            action: #selector(togglePreviewPlayback)
        )
        previewButton = preview

        let reset = CapsuleButton(
            title: loc.s("prefs.voice.speech.reset"),
            style: .secondary,
            target: self,
            action: #selector(resetToDefaults)
        )
        resetButton = reset

        let spacer = NSView()
        spacer.translatesAutoresizingMaskIntoConstraints = false
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let actionsRow = NSStackView(views: [preview, spacer, reset])
        actionsRow.orientation = .horizontal
        actionsRow.alignment = .centerY
        actionsRow.spacing = 8
        actionsRow.translatesAutoresizingMaskIntoConstraints = false

        let contentStack = NSStackView(views: [
            headerStack,
            voiceRow,
            rateRow,
            pitchRow,
            volumeRow,
            divider,
            actionsRow
        ])
        contentStack.orientation = .vertical
        contentStack.alignment = .leading
        contentStack.spacing = 10
        contentStack.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(contentStack)

        for row in [headerStack, voiceRow, rateRow, pitchRow, volumeRow, divider, actionsRow] {
            row.widthAnchor.constraint(equalTo: contentStack.widthAnchor).isActive = true
        }

        NSLayoutConstraint.activate([
            root.widthAnchor.constraint(equalToConstant: 340),
            contentStack.topAnchor.constraint(equalTo: root.topAnchor, constant: 14),
            contentStack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16),
            contentStack.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -16),
            contentStack.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -14)
        ])

        // Full keyboard navigation loop across every interactive control.
        voicePopup.nextKeyView = rateSlider
        rateSlider.nextKeyView = pitchSlider
        pitchSlider.nextKeyView = volumeSlider
        volumeSlider.nextKeyView = preview
        preview.nextKeyView = reset
        reset.nextKeyView = voicePopup

        previewService.onPlaybackStateChanged = { [weak self] isSpeaking in
            self?.updatePreviewButton(isSpeaking: isSpeaking)
        }

        reloadFromPreferences()
        updatePreviewButton(isSpeaking: previewService.isSpeaking)
        view = root
    }

    override func cancelOperation(_ sender: Any?) {
        stopPreview()
        onRequestClose()
    }

    func reloadFromPreferences() {
        installedVoices = previewService.availableVoices()
        voicePopup.removeAllItems()

        voicePopup.addItem(withTitle: loc.s("prefs.voice.speech.voice.systemDefault"))
        voicePopup.lastItem?.representedObject = ""

        for voice in installedVoices {
            let title = "\(voice.name) (\(voice.language))"
            voicePopup.addItem(withTitle: title)
            voicePopup.lastItem?.representedObject = voice.identifier
        }

        if let resolved = previewService.resolvedVoice(for: VoicePreferences.speechVoiceIdentifier),
           let index = installedVoices.firstIndex(where: { $0.identifier == resolved.identifier }) {
            voicePopup.selectItem(at: index + 1)
        } else {
            voicePopup.selectItem(at: 0)
        }

        let rate = VoicePreferences.speechRate
        rateSlider.floatValue = rate
        updateRateLabel(rate)

        let pitch = VoicePreferences.speechPitch
        pitchSlider.floatValue = pitch
        updatePitchLabel(pitch)

        let volume = VoicePreferences.speechVolume
        volumeSlider.floatValue = volume
        updateVolumeLabel(volume)
    }

    func stopPreview() {
        previewService.stop()
        updatePreviewButton(isSpeaking: false)
    }

    // MARK: - Actions

    @objc func voiceSelectionChanged(_ sender: NSPopUpButton) {
        let rawIdentifier = sender.selectedItem?.representedObject as? String
        if let rawIdentifier, !rawIdentifier.isEmpty {
            VoicePreferences.speechVoiceIdentifier = rawIdentifier
        } else {
            VoicePreferences.speechVoiceIdentifier = nil
        }
        onPreferencesChanged()
    }

    @objc func rateSliderChanged(_ sender: NSSlider) {
        VoicePreferences.speechRate = sender.floatValue
        let effective = VoicePreferences.speechRate
        sender.floatValue = effective
        updateRateLabel(effective)
        onPreferencesChanged()
    }

    @objc func pitchSliderChanged(_ sender: NSSlider) {
        VoicePreferences.speechPitch = sender.floatValue
        let effective = VoicePreferences.speechPitch
        sender.floatValue = effective
        updatePitchLabel(effective)
        onPreferencesChanged()
    }

    @objc func volumeSliderChanged(_ sender: NSSlider) {
        VoicePreferences.speechVolume = sender.floatValue
        let effective = VoicePreferences.speechVolume
        sender.floatValue = effective
        updateVolumeLabel(effective)
        onPreferencesChanged()
    }

    @objc func togglePreviewPlayback() {
        if previewService.isSpeaking {
            stopPreview()
        } else {
            previewService.preview(
                text: loc.s("prefs.voice.speech.sampleText"),
                configuration: .current
            )
            updatePreviewButton(isSpeaking: previewService.isSpeaking)
        }
    }

    @objc func resetToDefaults() {
        stopPreview()
        VoicePreferences.resetSpeechOutputToDefaults()
        reloadFromPreferences()
        onPreferencesChanged()
    }

    // MARK: - Layout helpers

    private func makeVoiceSelectorRow() -> NSView {
        let label = DevTypeTheme.makeLabel(
            loc.s("prefs.voice.speech.voice"),
            font: DevTypeTheme.font(12, .medium),
            color: DevTypeTheme.textPrimary
        )
        label.translatesAutoresizingMaskIntoConstraints = false
        label.setContentHuggingPriority(.required, for: .horizontal)

        let row = NSStackView(views: [label, voicePopup])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 10
        row.translatesAutoresizingMaskIntoConstraints = false
        return row
    }

    private func configureSlider(
        _ slider: NSSlider,
        range: ClosedRange<Float>,
        accessibilityLabel: String,
        action: Selector
    ) {
        slider.translatesAutoresizingMaskIntoConstraints = false
        slider.minValue = Double(range.lowerBound)
        slider.maxValue = Double(range.upperBound)
        slider.isContinuous = true
        slider.controlSize = .small
        slider.target = self
        slider.action = action
        slider.setAccessibilityLabel(accessibilityLabel)
    }

    private func makeSliderRow(
        title: String,
        slider: NSSlider,
        valueLabel: NSTextField
    ) -> NSView {
        let titleLabel = DevTypeTheme.makeLabel(
            title,
            font: DevTypeTheme.font(12, .medium),
            color: DevTypeTheme.textPrimary
        )
        titleLabel.translatesAutoresizingMaskIntoConstraints = false

        valueLabel.translatesAutoresizingMaskIntoConstraints = false
        valueLabel.alignment = .right
        valueLabel.setContentHuggingPriority(.required, for: .horizontal)

        let header = NSStackView(views: [titleLabel, valueLabel])
        header.orientation = .horizontal
        header.alignment = .firstBaseline
        header.spacing = 8
        header.translatesAutoresizingMaskIntoConstraints = false

        let container = NSStackView(views: [header, slider])
        container.orientation = .vertical
        container.alignment = .leading
        container.spacing = 3
        container.translatesAutoresizingMaskIntoConstraints = false

        header.widthAnchor.constraint(equalTo: container.widthAnchor).isActive = true
        slider.widthAnchor.constraint(equalTo: container.widthAnchor).isActive = true
        return container
    }

    private func updateRateLabel(_ rate: Float) {
        let formatted = Self.formattedRate(rate)
        rateValueLabel.stringValue = formatted
        rateSlider.setAccessibilityValue(formatted)
    }

    private func updatePitchLabel(_ pitch: Float) {
        let formatted = Self.formattedPitch(pitch)
        pitchValueLabel.stringValue = formatted
        pitchSlider.setAccessibilityValue(formatted)
    }

    private func updateVolumeLabel(_ volume: Float) {
        let formatted = Self.formattedVolume(volume)
        volumeValueLabel.stringValue = formatted
        volumeSlider.setAccessibilityValue(formatted)
    }

    private func updatePreviewButton(isSpeaking: Bool) {
        guard let previewButton else { return }
        if isSpeaking {
            previewButton.title = loc.s("prefs.voice.speech.stop")
            previewButton.setSymbol("stop.fill")
        } else {
            previewButton.title = loc.s("prefs.voice.speech.preview")
            previewButton.setSymbol("play.fill")
        }
    }
}
