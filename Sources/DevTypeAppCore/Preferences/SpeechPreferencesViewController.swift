import AppKit
import ExpanderEngine

// MARK: - Speech Synthesis Preferences

/// Local speech synthesis settings: voice selection with locale filtering, cadence sliders
/// (speaking rate, pitch, volume), and an on-device audio preview.
///
/// Voice enumeration runs only when `reload()` executes after the user opens the Speech tab,
/// preserving `PreferencesViewController`'s lazy pane construction.
final class SpeechPreferencesViewController: PreferencesPaneViewController {

    let speechService: any SpeechSynthesizing

    let localeFilterPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    let voicePopup = NSPopUpButton(frame: .zero, pullsDown: false)

    let rateSlider = NSSlider(
        value: Double(SpeechPreferences.defaultSpeakingRate),
        minValue: Double(SpeechPreferences.minimumSpeakingRate),
        maxValue: Double(SpeechPreferences.maximumSpeakingRate),
        target: nil,
        action: nil
    )
    let rateValueLabel = DevTypeTheme.makeLabel(
        "",
        font: DevTypeTheme.mono(11),
        color: DevTypeTheme.textSecondary
    )

    let pitchSlider = NSSlider(
        value: Double(SpeechPreferences.defaultPitchMultiplier),
        minValue: Double(SpeechPreferences.minimumPitchMultiplier),
        maxValue: Double(SpeechPreferences.maximumPitchMultiplier),
        target: nil,
        action: nil
    )
    let pitchValueLabel = DevTypeTheme.makeLabel(
        "",
        font: DevTypeTheme.mono(11),
        color: DevTypeTheme.textSecondary
    )

    let volumeSlider = NSSlider(
        value: Double(SpeechPreferences.defaultVolume),
        minValue: Double(SpeechPreferences.minimumVolume),
        maxValue: Double(SpeechPreferences.maximumVolume),
        target: nil,
        action: nil
    )
    let volumeValueLabel = DevTypeTheme.makeLabel(
        "",
        font: DevTypeTheme.mono(11),
        color: DevTypeTheme.textSecondary
    )

    var previewButton: CapsuleButton?
    var resetButton: CapsuleButton?

    private(set) var isPreviewPlaying = false
    private var displayedVoices: [SpeechVoiceDescriptor] = []

    init(speechService: any SpeechSynthesizing = LocalSpeechSynthesisService()) {
        self.speechService = speechService
        super.init()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        speechService.onPlaybackStateChanged = nil
        speechService.stopSpeaking()
    }

    /// Stops any active preview utterance immediately. Safe to call repeatedly when switching
    /// tabs, closing Preferences, or rebuilding the window for a language change.
    func retireLiveOperations() {
        speechService.stopSpeaking()
        updatePreviewButton(isPlaying: false)
    }

    // MARK: - Build

    override func build(into stack: NSStackView) {
        speechService.onPlaybackStateChanged = { [weak self] speaking in
            self?.updatePreviewButton(isPlaying: speaking)
        }

        let voiceCard = makeVoiceSelectionCard()
        let cadenceCard = makeCadenceAndPreviewCard()

        for card in [voiceCard, cadenceCard] {
            stack.addArrangedSubview(card)
        }
        pinWidth(of: [voiceCard, cadenceCard], to: stack)
    }

    private func makeVoiceSelectionCard() -> GlassCardView {
        let card = makeCard(title: loc.s("prefs.speech.voice.card"), symbol: "waveform")

        localeFilterPopup.translatesAutoresizingMaskIntoConstraints = false
        localeFilterPopup.target = self
        localeFilterPopup.action = #selector(localeFilterChanged(_:))
        localeFilterPopup.setAccessibilityLabel(loc.s("prefs.speech.locale"))

        let localeRow = makeLabeledControlRow(
            title: loc.s("prefs.speech.locale"),
            control: localeFilterPopup,
            font: DevTypeTheme.font(12, .semibold)
        )

        voicePopup.translatesAutoresizingMaskIntoConstraints = false
        voicePopup.target = self
        voicePopup.action = #selector(voiceSelectionChanged(_:))
        voicePopup.setAccessibilityLabel(loc.s("prefs.speech.voice"))

        let voiceRow = makeLabeledControlRow(
            title: loc.s("prefs.speech.voice"),
            control: voicePopup,
            font: DevTypeTheme.font(12, .semibold)
        )

        let hint = DevTypeTheme.makeLabel(
            loc.s("prefs.speech.voice.hint"),
            font: DevTypeTheme.font(10.5),
            color: DevTypeTheme.textTertiary,
            wrapping: true
        )
        hint.translatesAutoresizingMaskIntoConstraints = false

        stackInCard(card, views: [localeRow, voiceRow, hint])
        return card
    }

    private func makeCadenceAndPreviewCard() -> GlassCardView {
        let card = makeCard(title: loc.s("prefs.speech.cadence.card"), symbol: "slider.horizontal.3")

        let rateRow = makeSliderRow(
            title: loc.s("prefs.speech.rate"),
            slider: rateSlider,
            valueLabel: rateValueLabel,
            action: #selector(rateSliderChanged(_:))
        )
        let pitchRow = makeSliderRow(
            title: loc.s("prefs.speech.pitch"),
            slider: pitchSlider,
            valueLabel: pitchValueLabel,
            action: #selector(pitchSliderChanged(_:))
        )
        let volumeRow = makeSliderRow(
            title: loc.s("prefs.speech.volume"),
            slider: volumeSlider,
            valueLabel: volumeValueLabel,
            action: #selector(volumeSliderChanged(_:))
        )

        let playButton = CapsuleButton(
            title: loc.s("prefs.speech.preview.play"),
            symbol: "play.fill",
            style: .primary,
            target: self,
            action: #selector(previewButtonTapped)
        )
        previewButton = playButton

        let reset = CapsuleButton(
            title: loc.s("prefs.speech.reset"),
            symbol: "arrow.counterclockwise",
            style: .secondary,
            target: self,
            action: #selector(resetButtonTapped)
        )
        resetButton = reset

        let spacer = NSView()
        spacer.translatesAutoresizingMaskIntoConstraints = false
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let buttonRow = NSStackView(views: [playButton, reset, spacer])
        buttonRow.orientation = .horizontal
        buttonRow.alignment = .centerY
        buttonRow.spacing = 8
        buttonRow.translatesAutoresizingMaskIntoConstraints = false

        stackInCard(card, views: [rateRow, pitchRow, volumeRow, buttonRow])
        return card
    }

    private func makeSliderRow(
        title: String,
        slider: NSSlider,
        valueLabel: NSTextField,
        action: Selector
    ) -> NSView {
        let row = PreferenceRowView()
        row.translatesAutoresizingMaskIntoConstraints = false

        let label = DevTypeTheme.makeLabel(
            title,
            font: DevTypeTheme.font(12, .semibold),
            color: DevTypeTheme.textPrimary
        )
        label.translatesAutoresizingMaskIntoConstraints = false
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        slider.translatesAutoresizingMaskIntoConstraints = false
        slider.controlSize = .small
        slider.isContinuous = true
        slider.target = self
        slider.action = action
        slider.setAccessibilityLabel(title)

        valueLabel.translatesAutoresizingMaskIntoConstraints = false
        valueLabel.alignment = .right
        valueLabel.setContentHuggingPriority(.required, for: .horizontal)
        valueLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        row.addSubview(label)
        row.addSubview(slider)
        row.addSubview(valueLabel)

        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: row.leadingAnchor),
            label.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            slider.leadingAnchor.constraint(greaterThanOrEqualTo: label.trailingAnchor, constant: 12),
            slider.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            slider.widthAnchor.constraint(equalToConstant: 200),
            valueLabel.leadingAnchor.constraint(equalTo: slider.trailingAnchor, constant: 10),
            valueLabel.trailingAnchor.constraint(equalTo: row.trailingAnchor),
            valueLabel.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            valueLabel.widthAnchor.constraint(equalToConstant: 48),
            row.heightAnchor.constraint(greaterThanOrEqualToConstant: 26)
        ])
        return row
    }

    // MARK: - Reload

    override func reload() {
        guard isViewLoaded else { return }

        reloadLocaleFilterPopup()
        reloadVoicePopup()
        reloadCadenceControls()
        updatePreviewButton(isPlaying: isPreviewPlaying && speechService.isSpeaking)
    }

    private func reloadLocaleFilterPopup() {
        let locales = speechService.availableLocales()
        let savedLocale = SpeechPreferences.localeFilter

        localeFilterPopup.removeAllItems()
        localeFilterPopup.addItem(withTitle: loc.s("prefs.speech.locale.all"))
        localeFilterPopup.lastItem?.representedObject = nil

        var selectedIndex = 0
        for (offset, localeCode) in locales.enumerated() {
            let display = SpeechVoiceDescriptor.localizedLocaleName(for: localeCode)
            localeFilterPopup.addItem(withTitle: display)
            localeFilterPopup.lastItem?.representedObject = localeCode
            if let savedLocale,
               localeCode.caseInsensitiveCompare(savedLocale) == .orderedSame {
                selectedIndex = offset + 1
            }
        }
        localeFilterPopup.selectItem(at: selectedIndex)
    }

    private func reloadVoicePopup() {
        let activeLocale = localeFilterPopup.selectedItem?.representedObject as? String
        displayedVoices = speechService.voices(matchingLocale: activeLocale)

        voicePopup.removeAllItems()
        voicePopup.addItem(withTitle: loc.s("prefs.speech.voice.systemDefault"))
        voicePopup.lastItem?.representedObject = nil

        let resolvedID = speechService.resolvedVoiceIdentifier(for: SpeechPreferences.voiceIdentifier)
        var selectedIndex = 0
        for (offset, voice) in displayedVoices.enumerated() {
            voicePopup.addItem(withTitle: voice.displayName)
            voicePopup.lastItem?.representedObject = voice.identifier
            if let resolvedID, voice.identifier == resolvedID {
                selectedIndex = offset + 1
            }
        }
        voicePopup.selectItem(at: selectedIndex)
    }

    private func reloadCadenceControls() {
        let rate = SpeechPreferences.speakingRate
        let pitch = SpeechPreferences.pitchMultiplier
        let volume = SpeechPreferences.volume

        rateSlider.doubleValue = Double(rate)
        pitchSlider.doubleValue = Double(pitch)
        volumeSlider.doubleValue = Double(volume)

        updateCadenceValueLabels(rate: rate, pitch: pitch, volume: volume)
    }

    private func updateCadenceValueLabels(rate: Float, pitch: Float, volume: Float) {
        rateValueLabel.stringValue = "\(Int((rate * 100).rounded()))%"
        pitchValueLabel.stringValue = String(format: "%.2f×", pitch)
        volumeValueLabel.stringValue = "\(Int((volume * 100).rounded()))%"
    }

    private func updatePreviewButton(isPlaying: Bool) {
        isPreviewPlaying = isPlaying
        if isPlaying {
            previewButton?.title = loc.s("prefs.speech.preview.stop")
            previewButton?.setSymbol("stop.fill")
        } else {
            previewButton?.title = loc.s("prefs.speech.preview.play")
            previewButton?.setSymbol("play.fill")
        }
    }

    // MARK: - Actions

    @objc private func localeFilterChanged(_ sender: NSPopUpButton) {
        let selectedLocale = sender.selectedItem?.representedObject as? String
        SpeechPreferences.localeFilter = selectedLocale
        reloadVoicePopup()
    }

    @objc private func voiceSelectionChanged(_ sender: NSPopUpButton) {
        let selectedVoiceID = sender.selectedItem?.representedObject as? String
        SpeechPreferences.voiceIdentifier = selectedVoiceID
    }

    @objc private func rateSliderChanged(_ sender: NSSlider) {
        let clamped = SpeechPreferences.clampSpeakingRate(Float(sender.doubleValue))
        SpeechPreferences.speakingRate = clamped
        updateCadenceValueLabels(
            rate: clamped,
            pitch: SpeechPreferences.pitchMultiplier,
            volume: SpeechPreferences.volume
        )
    }

    @objc private func pitchSliderChanged(_ sender: NSSlider) {
        let clamped = SpeechPreferences.clampPitchMultiplier(Float(sender.doubleValue))
        SpeechPreferences.pitchMultiplier = clamped
        updateCadenceValueLabels(
            rate: SpeechPreferences.speakingRate,
            pitch: clamped,
            volume: SpeechPreferences.volume
        )
    }

    @objc private func volumeSliderChanged(_ sender: NSSlider) {
        let clamped = SpeechPreferences.clampVolume(Float(sender.doubleValue))
        SpeechPreferences.volume = clamped
        updateCadenceValueLabels(
            rate: SpeechPreferences.speakingRate,
            pitch: SpeechPreferences.pitchMultiplier,
            volume: clamped
        )
    }

    @objc private func previewButtonTapped() {
        if isPreviewPlaying || speechService.isSpeaking {
            retireLiveOperations()
            return
        }
        let request = SpeechSynthesisRequest(
            text: loc.s("prefs.speech.preview.sample"),
            voiceIdentifier: SpeechPreferences.voiceIdentifier,
            rate: SpeechPreferences.speakingRate,
            pitchMultiplier: SpeechPreferences.pitchMultiplier,
            volume: SpeechPreferences.volume
        )
        updatePreviewButton(isPlaying: true)
        speechService.speak(request)
    }

    @objc private func resetButtonTapped() {
        retireLiveOperations()
        SpeechPreferences.resetCadenceToDefaults()
        reloadCadenceControls()
    }
}
