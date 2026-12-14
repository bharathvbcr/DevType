import AppKit
import ExpanderEngine

// MARK: - Speech Output card

extension VoicePreferencesViewController {

    func makeVoiceSpeechOutputCard() -> GlassCardView {
        let speechCard = makeCard(title: loc.s("prefs.voice.speech.card"), symbol: "speaker.wave.2")
        let speechHint = DevTypeTheme.makeLabel(
            loc.s("prefs.voice.speech.hint"),
            style: .micro,
            color: DevTypeTheme.textTertiary,
            wrapping: true
        )
        speechHint.translatesAutoresizingMaskIntoConstraints = false

        voiceSpeechVoicePopup.translatesAutoresizingMaskIntoConstraints = false
        voiceSpeechVoicePopup.target = self
        voiceSpeechVoicePopup.action = #selector(voiceSpeechVoicePopupChanged(_:))
        voiceSpeechVoicePopup.setAccessibilityLabel(loc.s("prefs.voice.speech.voice"))

        let voiceRow = makeLabeledControlRow(
            title: loc.s("prefs.voice.speech.voice"),
            control: voiceSpeechVoicePopup,
            font: DevTypeTheme.font(.footnote, .semibold)
        )
        let autoDetectLanguageRow = makeToggleRow(
            title: loc.s("prefs.voice.speech.autoDetectLanguage"),
            toggle: voiceSpeechAutoDetectLanguageSwitch,
            action: #selector(voiceSpeechAutoDetectLanguageChanged)
        )
        let autoDetectLanguageHint = DevTypeTheme.makeLabel(
            loc.s("prefs.voice.speech.autoDetectLanguage.hint"),
            style: .micro,
            color: DevTypeTheme.textTertiary,
            wrapping: true
        )
        autoDetectLanguageHint.translatesAutoresizingMaskIntoConstraints = false

        let rateRow = makeSpeechSliderRow(
            title: loc.s("prefs.voice.speech.rate"),
            slider: voiceSpeechRateSlider,
            valueLabel: voiceSpeechRateValueLabel,
            range: VoicePreferences.speechRateRange,
            action: #selector(voiceSpeechRateSliderChanged(_:))
        )
        let pitchRow = makeSpeechSliderRow(
            title: loc.s("prefs.voice.speech.pitch"),
            slider: voiceSpeechPitchSlider,
            valueLabel: voiceSpeechPitchValueLabel,
            range: VoicePreferences.speechPitchRange,
            action: #selector(voiceSpeechPitchSliderChanged(_:))
        )
        let volumeRow = makeSpeechSliderRow(
            title: loc.s("prefs.voice.speech.volume"),
            slider: voiceSpeechVolumeSlider,
            valueLabel: voiceSpeechVolumeValueLabel,
            range: VoicePreferences.speechVolumeRange,
            action: #selector(voiceSpeechVolumeSliderChanged(_:))
        )

        let previewButton = CapsuleButton(
            title: loc.s("prefs.voice.speech.preview"),
            symbol: "play.fill",
            style: .primary,
            target: self,
            action: #selector(voiceSpeechPreviewButtonTapped)
        )
        previewButton.setAccessibilityLabel(loc.s("prefs.voice.speech.preview"))
        voiceSpeechPreviewButton = previewButton

        let resetButton = CapsuleButton(
            title: loc.s("prefs.voice.speech.reset"),
            symbol: "arrow.counterclockwise",
            style: .secondary,
            target: self,
            action: #selector(voiceSpeechResetButtonTapped)
        )
        resetButton.setAccessibilityLabel(loc.s("prefs.voice.speech.reset"))
        voiceSpeechResetButton = resetButton

        let trailingSpacer = NSView()
        trailingSpacer.translatesAutoresizingMaskIntoConstraints = false
        trailingSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let actionsRow = NSStackView(views: [previewButton, resetButton, trailingSpacer])
        actionsRow.orientation = .horizontal
        actionsRow.alignment = .centerY
        actionsRow.spacing = 8
        actionsRow.translatesAutoresizingMaskIntoConstraints = false

        speechSynthesizer.onSpeakingStateChanged = { [weak self] isSpeaking in
            self?.updateSpeechPreviewButton(isSpeaking: isSpeaking)
        }

        stackInCard(speechCard, views: [
            speechHint,
            voiceRow,
            autoDetectLanguageRow,
            autoDetectLanguageHint,
            rateRow,
            pitchRow,
            volumeRow,
            actionsRow
        ])
        return speechCard
    }

    private func makeSpeechSliderRow(
        title: String,
        slider: NSSlider,
        valueLabel: NSTextField,
        range: ClosedRange<Float>,
        action: Selector
    ) -> NSView {
        let row = PreferenceRowView()
        row.translatesAutoresizingMaskIntoConstraints = false

        let label = DevTypeTheme.makeLabel(
            title,
            style: .footnote, weight: .semibold,
            color: DevTypeTheme.textPrimary
        )
        label.translatesAutoresizingMaskIntoConstraints = false
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        slider.translatesAutoresizingMaskIntoConstraints = false
        slider.minValue = Double(range.lowerBound)
        slider.maxValue = Double(range.upperBound)
        slider.isContinuous = true
        slider.controlSize = .small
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
            label.trailingAnchor.constraint(lessThanOrEqualTo: slider.leadingAnchor, constant: -12),
            slider.widthAnchor.constraint(equalToConstant: 190),
            slider.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            slider.trailingAnchor.constraint(equalTo: valueLabel.leadingAnchor, constant: -10),
            valueLabel.widthAnchor.constraint(equalToConstant: 52),
            valueLabel.trailingAnchor.constraint(equalTo: row.trailingAnchor),
            valueLabel.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            row.heightAnchor.constraint(greaterThanOrEqualToConstant: 26)
        ])
        return row
    }

    func reloadSpeechOutputControls() {
        let voices = VoiceResolutionPolicy.shared.admittedDescriptors(
            from: speechSynthesizer.availableVoices()
        )
        voiceSpeechAvailableVoices = voices

        voiceSpeechVoicePopup.removeAllItems()
        voiceSpeechVoicePopup.addItem(withTitle: loc.s("prefs.voice.speech.voice.systemDefault"))
        voiceSpeechVoicePopup.lastItem?.representedObject = nil

        for voice in voices {
            voiceSpeechVoicePopup.addItem(withTitle: voice.displayName(localization: loc))
            voiceSpeechVoicePopup.lastItem?.representedObject = voice.identifier
        }

        let storedVoiceID = VoicePreferences.speechVoiceIdentifier
        switch VoiceResolutionPolicy.shared.resolveVoice(
            preferredIdentifier: storedVoiceID,
            candidates: voices.map(\.asSynthesisCandidate),
            autoDetectLanguage: false
        ) {
        case .success(let outcome) where outcome.reason == .explicit:
            if let matchIndex = voices.firstIndex(where: { $0.identifier == outcome.voice.identifier }) {
                voiceSpeechVoicePopup.selectItem(at: matchIndex + 1)
            } else {
                voiceSpeechVoicePopup.selectItem(at: 0)
            }
        case .success(let outcome) where outcome.shouldClearPersistedPreference:
            if let removedID = outcome.removedVoiceIdentifier, storedVoiceID == removedID {
                VoicePreferences.speechVoiceIdentifier = nil
            }
            voiceSpeechVoicePopup.selectItem(at: 0)
        case .success, .failure:
            voiceSpeechVoicePopup.selectItem(at: 0)
        }

        voiceSpeechAutoDetectLanguageSwitch.state = VoicePreferences.isAutoDetectSpeechLanguageEnabled ? .on : .off

        let rate = VoicePreferences.speechRate
        voiceSpeechRateSlider.doubleValue = Double(rate)
        voiceSpeechRateValueLabel.stringValue = Self.formatSpeechRate(rate)

        let pitch = VoicePreferences.speechPitch
        voiceSpeechPitchSlider.doubleValue = Double(pitch)
        voiceSpeechPitchValueLabel.stringValue = Self.formatSpeechPitch(pitch)

        let volume = VoicePreferences.speechVolume
        voiceSpeechVolumeSlider.doubleValue = Double(volume)
        voiceSpeechVolumeValueLabel.stringValue = Self.formatSpeechVolume(volume)

        updateSpeechPreviewButton(isSpeaking: speechSynthesizer.isSpeaking)
    }

    func stopSpeechPreview() {
        speechSynthesizer.stop()
        updateSpeechPreviewButton(isSpeaking: false)
    }

    func updateSpeechPreviewButton(isSpeaking: Bool) {
        guard let button = voiceSpeechPreviewButton else { return }
        let title = loc.s(isSpeaking ? "prefs.voice.speech.stopPreview" : "prefs.voice.speech.preview")
        button.title = title
        button.style = isSpeaking ? .secondary : .primary
        button.setSymbol(isSpeaking ? "stop.fill" : "play.fill")
        button.setAccessibilityLabel(title)
    }

    static func formatSpeechRate(_ value: Float) -> String {
        let percent = Int(round(VoicePreferences.clampSpeechRate(value) * 100))
        return "\(percent)%"
    }

    static func formatSpeechPitch(_ value: Float) -> String {
        String(format: "%.2fx", VoicePreferences.clampSpeechPitch(value))
    }

    static func formatSpeechVolume(_ value: Float) -> String {
        let percent = Int(round(VoicePreferences.clampSpeechVolume(value) * 100))
        return "\(percent)%"
    }

    // MARK: - Actions

    @objc func voiceSpeechVoicePopupChanged(_ sender: NSPopUpButton) {
        let selectedIdentifier = sender.selectedItem?.representedObject as? String
        guard let resolvedID = speechSynthesizer.resolveVoiceIdentifier(
            selectedIdentifier,
            in: voiceSpeechAvailableVoices
        ) else {
            VoicePreferences.speechVoiceIdentifier = nil
            if sender.numberOfItems > 0 {
                sender.selectItem(at: 0)
            }
            return
        }
        VoicePreferences.speechVoiceIdentifier = resolvedID
    }

    @objc func voiceSpeechAutoDetectLanguageChanged() {
        VoicePreferences.isAutoDetectSpeechLanguageEnabled = voiceSpeechAutoDetectLanguageSwitch.state == .on
    }

    @objc func voiceSpeechRateSliderChanged(_ sender: NSSlider) {
        VoicePreferences.speechRate = Float(sender.doubleValue)
        let clamped = VoicePreferences.speechRate
        sender.doubleValue = Double(clamped)
        voiceSpeechRateValueLabel.stringValue = Self.formatSpeechRate(clamped)
    }

    @objc func voiceSpeechPitchSliderChanged(_ sender: NSSlider) {
        VoicePreferences.speechPitch = Float(sender.doubleValue)
        let clamped = VoicePreferences.speechPitch
        sender.doubleValue = Double(clamped)
        voiceSpeechPitchValueLabel.stringValue = Self.formatSpeechPitch(clamped)
    }

    @objc func voiceSpeechVolumeSliderChanged(_ sender: NSSlider) {
        VoicePreferences.speechVolume = Float(sender.doubleValue)
        let clamped = VoicePreferences.speechVolume
        sender.doubleValue = Double(clamped)
        voiceSpeechVolumeValueLabel.stringValue = Self.formatSpeechVolume(clamped)
    }

    @objc func voiceSpeechPreviewButtonTapped() {
        if speechSynthesizer.isSpeaking {
            stopSpeechPreview()
            return
        }

        let storedVoiceID = VoicePreferences.speechVoiceIdentifier
        let resolvedVoiceID: String?
        switch VoiceResolutionPolicy.shared.resolveVoice(
            preferredIdentifier: storedVoiceID,
            candidates: voiceSpeechAvailableVoices.map(\.asSynthesisCandidate),
            autoDetectLanguage: false
        ) {
        case .success(let outcome) where outcome.reason == .explicit:
            resolvedVoiceID = outcome.voice.identifier
        case .success(let outcome) where outcome.shouldClearPersistedPreference:
            if let removedID = outcome.removedVoiceIdentifier, storedVoiceID == removedID {
                VoicePreferences.speechVoiceIdentifier = nil
            }
            voiceSpeechVoicePopup.selectItem(at: 0)
            resolvedVoiceID = nil
        case .success:
            resolvedVoiceID = nil
        case .failure(.voiceNotPermitted), .failure(.privacyRouteDenied):
            updateSpeechPreviewButton(isSpeaking: false)
            return
        case .failure:
            resolvedVoiceID = nil
        }

        let configuration = SpeechOutputConfiguration(
            voiceIdentifier: resolvedVoiceID,
            rate: VoicePreferences.speechRate,
            pitch: VoicePreferences.speechPitch,
            volume: VoicePreferences.speechVolume
        )
        let started = speechSynthesizer.speak(
            loc.s("prefs.voice.speech.samplePhrase"),
            configuration: configuration
        )
        updateSpeechPreviewButton(isSpeaking: started && speechSynthesizer.isSpeaking)
    }

    @objc func voiceSpeechResetButtonTapped() {
        stopSpeechPreview()
        VoicePreferences.resetSpeechOutputDefaults()
        reloadSpeechOutputControls()
    }
}
