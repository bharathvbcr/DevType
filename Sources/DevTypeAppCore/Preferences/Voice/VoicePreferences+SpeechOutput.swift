import AppKit
import ExpanderEngine

// MARK: - Speech Output card

extension VoicePreferencesViewController {

    func makeVoiceSpeechOutputCard() -> GlassCardView {
        let speechCard = makeCard(title: loc.s("prefs.voice.speech.card"), symbol: "speaker.wave.2")

        let statusPill = PillBadgeView(
            text: loc.s("prefs.voice.speech.status.enabled"),
            tint: DevTypeTheme.statusGreen,
            showsDot: true
        )
        statusPill.translatesAutoresizingMaskIntoConstraints = false
        voiceSpeechStatusPill = statusPill

        voiceSpeechEnabledSwitch.translatesAutoresizingMaskIntoConstraints = false
        voiceSpeechEnabledSwitch.controlSize = .small
        voiceSpeechEnabledSwitch.target = self
        voiceSpeechEnabledSwitch.action = #selector(voiceSpeechEnabledSwitchChanged(_:))
        voiceSpeechEnabledSwitch.setAccessibilityLabel(loc.s("prefs.voice.speech.enable"))

        let headerControls = NSStackView(views: [statusPill, voiceSpeechEnabledSwitch])
        headerControls.orientation = .horizontal
        headerControls.alignment = .centerY
        headerControls.spacing = 8
        headerControls.translatesAutoresizingMaskIntoConstraints = false
        speechCard.contentView.addSubview(headerControls)
        NSLayoutConstraint.activate([
            headerControls.trailingAnchor.constraint(equalTo: speechCard.contentView.trailingAnchor, constant: -14),
            headerControls.centerYAnchor.constraint(equalTo: speechCard.contentView.topAnchor, constant: 25)
        ])

        speechDisabledNoticeLabel.stringValue = loc.s("prefs.voice.speech.disabledNotice")
        speechDisabledNoticeLabel.translatesAutoresizingMaskIntoConstraints = false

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
            style: .footnote,
            weight: .semibold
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

        let rateSection = makeSpeechRateSection()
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

        speechControlsContainer.orientation = .vertical
        speechControlsContainer.alignment = .width
        speechControlsContainer.spacing = 8
        speechControlsContainer.translatesAutoresizingMaskIntoConstraints = false
        for subview in [
            speechHint,
            voiceRow,
            autoDetectLanguageRow,
            autoDetectLanguageHint,
            rateSection,
            pitchRow,
            volumeRow,
            actionsRow
        ] {
            speechControlsContainer.addArrangedSubview(subview)
        }

        let bodyStack = NSStackView(views: [speechDisabledNoticeLabel, speechControlsContainer])
        bodyStack.orientation = .vertical
        bodyStack.alignment = .width
        bodyStack.spacing = 8
        bodyStack.detachesHiddenViews = true
        bodyStack.translatesAutoresizingMaskIntoConstraints = false
        speechCard.contentView.addSubview(bodyStack)
        NSLayoutConstraint.activate([
            bodyStack.topAnchor.constraint(equalTo: speechCard.contentView.topAnchor, constant: 46),
            bodyStack.leadingAnchor.constraint(equalTo: speechCard.contentView.leadingAnchor, constant: 14),
            bodyStack.trailingAnchor.constraint(equalTo: speechCard.contentView.trailingAnchor, constant: -14),
            speechCard.bottomAnchor.constraint(equalTo: bodyStack.bottomAnchor, constant: 14)
        ])

        applySpeechEnabledPresentation(isEnabled: isSpeechSynthesisEnabledForPreview)
        return speechCard
    }

    private func makeSpeechRateSection() -> NSView {
        let presets = SpeechRatePreset.allCases
        voiceSpeechRatePresetsControl.segmentCount = presets.count
        voiceSpeechRatePresetsControl.segmentStyle = .rounded
        voiceSpeechRatePresetsControl.trackingMode = .selectOne
        voiceSpeechRatePresetsControl.controlSize = .small
        for (index, preset) in presets.enumerated() {
            voiceSpeechRatePresetsControl.setLabel(preset.segmentTitle, forSegment: index)
        }
        voiceSpeechRatePresetsControl.target = self
        voiceSpeechRatePresetsControl.action = #selector(voiceSpeechRatePresetChanged(_:))
        voiceSpeechRatePresetsControl.setAccessibilityLabel(loc.s("prefs.voice.speech.ratePresets"))

        let presetRow = makeLabeledControlRow(
            title: loc.s("prefs.voice.speech.rate"),
            control: voiceSpeechRatePresetsControl,
            style: .footnote,
            weight: .semibold
        )

        let sliderRow = PreferenceRowView()
        sliderRow.translatesAutoresizingMaskIntoConstraints = false

        voiceSpeechRateSlider.translatesAutoresizingMaskIntoConstraints = false
        voiceSpeechRateSlider.minValue = Double(VoicePreferences.speechRateRange.lowerBound)
        voiceSpeechRateSlider.maxValue = Double(VoicePreferences.speechRateRange.upperBound)
        voiceSpeechRateSlider.isContinuous = true
        voiceSpeechRateSlider.controlSize = .small
        voiceSpeechRateSlider.numberOfTickMarks = 5
        voiceSpeechRateSlider.tickMarkPosition = .below
        voiceSpeechRateSlider.allowsTickMarkValuesOnly = false
        voiceSpeechRateSlider.target = self
        voiceSpeechRateSlider.action = #selector(voiceSpeechRateSliderChanged(_:))
        voiceSpeechRateSlider.setAccessibilityLabel(loc.s("prefs.voice.speech.rate"))

        voiceSpeechRateValueLabel.translatesAutoresizingMaskIntoConstraints = false
        voiceSpeechRateValueLabel.alignment = .right
        voiceSpeechRateValueLabel.setContentHuggingPriority(.required, for: .horizontal)
        voiceSpeechRateValueLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        sliderRow.addSubview(voiceSpeechRateSlider)
        sliderRow.addSubview(voiceSpeechRateValueLabel)

        NSLayoutConstraint.activate([
            voiceSpeechRateSlider.leadingAnchor.constraint(equalTo: sliderRow.leadingAnchor),
            voiceSpeechRateSlider.centerYAnchor.constraint(equalTo: sliderRow.centerYAnchor),
            voiceSpeechRateSlider.trailingAnchor.constraint(
                equalTo: voiceSpeechRateValueLabel.leadingAnchor,
                constant: -10
            ),
            voiceSpeechRateValueLabel.widthAnchor.constraint(equalToConstant: 52),
            voiceSpeechRateValueLabel.trailingAnchor.constraint(equalTo: sliderRow.trailingAnchor),
            voiceSpeechRateValueLabel.centerYAnchor.constraint(equalTo: sliderRow.centerYAnchor),
            sliderRow.heightAnchor.constraint(greaterThanOrEqualToConstant: 24)
        ])

        let section = NSStackView(views: [presetRow, sliderRow])
        section.orientation = .vertical
        section.alignment = .width
        section.spacing = 4
        section.translatesAutoresizingMaskIntoConstraints = false
        return section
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
        let isEnabled = isSpeechSynthesisEnabledForPreview
        applySpeechEnabledPresentation(isEnabled: isEnabled)

        let voices = VoiceResolutionPolicy.shared.admittedDescriptors(
            from: speechSynthesizer.availableVoices()
        )
        voiceSpeechAvailableVoices = voices

        voiceSpeechVoicePopup.autoenablesItems = false
        voiceSpeechVoicePopup.removeAllItems()
        voiceSpeechVoicePopup.addItem(withTitle: loc.s("prefs.voice.speech.voice.systemDefault"))
        voiceSpeechVoicePopup.lastItem?.representedObject = nil

        let regularVoices = voices.filter { !$0.isNoveltyVoice }
        let noveltyVoices = voices.filter(\.isNoveltyVoice)

        for voice in regularVoices {
            voiceSpeechVoicePopup.addItem(withTitle: voice.displayName(localization: loc))
            voiceSpeechVoicePopup.lastItem?.representedObject = voice.identifier
        }

        if !noveltyVoices.isEmpty {
            voiceSpeechVoicePopup.menu?.addItem(NSMenuItem.separator())
            let noveltyHeader = NSMenuItem(
                title: loc.s("prefs.voice.speech.section.novelty"),
                action: nil,
                keyEquivalent: ""
            )
            noveltyHeader.isEnabled = false
            noveltyHeader.representedObject = nil
            voiceSpeechVoicePopup.menu?.addItem(noveltyHeader)

            for voice in noveltyVoices {
                voiceSpeechVoicePopup.addItem(withTitle: voice.displayName(localization: loc))
                voiceSpeechVoicePopup.lastItem?.representedObject = voice.identifier
            }
        }

        let storedVoiceID = VoicePreferences.speechVoiceIdentifier
        switch VoiceResolutionPolicy.shared.resolveVoice(
            preferredIdentifier: storedVoiceID,
            candidates: voices.map(\.asSynthesisCandidate),
            autoDetectLanguage: false
        ) {
        case .success(let outcome) where outcome.reason == .explicit:
            if let matchItem = voiceSpeechVoicePopup.itemArray.first(where: {
                ($0.representedObject as? String) == outcome.voice.identifier
            }) {
                voiceSpeechVoicePopup.select(matchItem)
            } else {
                voiceSpeechVoicePopup.selectItem(at: 0)
            }
        case .success, .failure:
            voiceSpeechVoicePopup.selectItem(at: 0)
        }

        voiceSpeechAutoDetectLanguageSwitch.state = VoicePreferences.isAutoDetectSpeechLanguageEnabled ? .on : .off

        applySpeechRatePresentation(VoicePreferences.speechRate)
        applySpeechPitchPresentation(VoicePreferences.speechPitch)
        applySpeechVolumePresentation(VoicePreferences.speechVolume)

        updateSpeechPreviewButton(isSpeaking: speechSynthesizer.isSpeaking)
    }

    func applySpeechEnabledPresentation(isEnabled: Bool) {
        voiceSpeechEnabledSwitch.state = isEnabled ? .on : .off
        voiceSpeechStatusPill?.update(
            text: loc.s(isEnabled ? "prefs.voice.speech.status.enabled" : "prefs.voice.speech.status.disabled"),
            tint: isEnabled ? DevTypeTheme.statusGreen : DevTypeTheme.statusGray
        )
        speechControlsContainer.isHidden = !isEnabled
        speechDisabledNoticeLabel.isHidden = isEnabled
        if isViewLoaded {
            view.needsLayout = true
        }
    }

    private func applySpeechRatePresentation(_ rawRate: Float) {
        let formatted = Self.formatSpeechRate(rawRate)
        voiceSpeechRateSlider.doubleValue = Double(rawRate)
        voiceSpeechRateSlider.setAccessibilityValueDescription(formatted)
        voiceSpeechRateValueLabel.stringValue = formatted
        syncSpeechRatePresetSelection(for: rawRate)
    }

    private func applySpeechPitchPresentation(_ pitch: Float) {
        let formatted = Self.formatSpeechPitch(pitch)
        voiceSpeechPitchSlider.doubleValue = Double(pitch)
        voiceSpeechPitchSlider.setAccessibilityValueDescription(formatted)
        voiceSpeechPitchValueLabel.stringValue = formatted
    }

    private func applySpeechVolumePresentation(_ volume: Float) {
        let formatted = Self.formatSpeechVolume(volume)
        voiceSpeechVolumeSlider.doubleValue = Double(volume)
        voiceSpeechVolumeSlider.setAccessibilityValueDescription(formatted)
        voiceSpeechVolumeValueLabel.stringValue = formatted
    }

    private func syncSpeechRatePresetSelection(for rawRate: Float) {
        if let preset = SpeechRatePreset.matching(rawRate: rawRate),
           let index = SpeechRatePreset.allCases.firstIndex(of: preset) {
            voiceSpeechRatePresetsControl.selectedSegment = index
        } else {
            voiceSpeechRatePresetsControl.selectedSegment = -1
        }
    }

    /// The controller that owns preview playback. Read Aloud's enabled policy is read and written
    /// through it, so a preview obeys the same provider as live speech.
    private var speechPreviewOwningController: VoiceSpeechController {
        (speechSynthesizer as? SpeechPreviewControllerOwning)?.owningSpeechController
            ?? VoiceSpeechController.shared
    }

    private var isSpeechSynthesisEnabledForPreview: Bool {
        speechPreviewOwningController.isSpeechSynthesisEnabled
    }

    func stopSpeechPreview() {
        speechPreviewRestartWorkItem?.cancel()
        speechPreviewRestartWorkItem = nil
        speechSynthesizer.stop()
        updateSpeechPreviewButton(isSpeaking: false)
    }

    func startSpeechPreview() {
        guard isSpeechSynthesisEnabledForPreview else {
            stopSpeechPreview()
            return
        }

        speechPreviewRestartWorkItem?.cancel()
        speechPreviewRestartWorkItem = nil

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
            voiceSpeechVoicePopup.selectItem(at: 0)
            resolvedVoiceID = nil
        case .success:
            resolvedVoiceID = nil
        case .failure(.voiceNotPermitted), .failure(.privacyRouteDenied):
            if speechSynthesizer.isSpeaking {
                speechSynthesizer.stop()
            }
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

    func restartSpeechPreviewIfActive(debounced: Bool) {
        speechPreviewRestartWorkItem?.cancel()
        speechPreviewRestartWorkItem = nil

        guard isSpeechSynthesisEnabledForPreview, speechSynthesizer.isSpeaking else {
            return
        }

        if !debounced {
            startSpeechPreview()
            return
        }

        let workItem = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.speechPreviewRestartWorkItem = nil
            guard isSpeechSynthesisEnabledForPreview, self.speechSynthesizer.isSpeaking else {
                return
            }
            self.startSpeechPreview()
        }
        speechPreviewRestartWorkItem = workItem
        DispatchQueue.main.asyncAfter(
            deadline: .now() + speechPreviewDebounceDelay,
            execute: workItem
        )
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
        SpeechRatePreset.formatMultiplier(forRawRate: value)
    }

    static func formatSpeechPitch(_ value: Float) -> String {
        String(format: "%.2fx", VoicePreferences.clampSpeechPitch(value))
    }

    static func formatSpeechVolume(_ value: Float) -> String {
        let percent = Int(round(VoicePreferences.clampSpeechVolume(value) * 100))
        return "\(percent)%"
    }

    // MARK: - Actions

    func notifySpeechSliderPreferenceChanged(eventType: NSEvent.EventType? = NSApp?.currentEvent?.type) {
        guard eventType != .leftMouseDown && eventType != .leftMouseDragged else {
            return
        }
        NotificationCenter.default.post(name: .devTypePreferencesChanged, object: nil)
    }

    @objc func voiceSpeechEnabledSwitchChanged(_ sender: NSSwitch) {
        let isEnabled = sender.state == .on
        speechPreviewOwningController.setSpeechSynthesisEnabled(isEnabled)
        if !isEnabled {
            stopSpeechPreview()
        }
        applySpeechEnabledPresentation(isEnabled: isEnabled)
        NotificationCenter.default.post(name: .devTypePreferencesChanged, object: nil)
    }

    @objc func voiceSpeechVoicePopupChanged(_ sender: NSPopUpButton) {
        let selectedIdentifier = sender.selectedItem?.representedObject as? String
        if let resolvedID = speechSynthesizer.resolveVoiceIdentifier(
            selectedIdentifier,
            in: voiceSpeechAvailableVoices
        ) {
            VoicePreferences.speechVoiceIdentifier = resolvedID
        } else {
            VoicePreferences.speechVoiceIdentifier = nil
            if sender.numberOfItems > 0 {
                sender.selectItem(at: 0)
            }
        }
        NotificationCenter.default.post(name: .devTypePreferencesChanged, object: nil)
        restartSpeechPreviewIfActive(debounced: false)
    }

    @objc func voiceSpeechAutoDetectLanguageChanged() {
        VoicePreferences.isAutoDetectSpeechLanguageEnabled = voiceSpeechAutoDetectLanguageSwitch.state == .on
        NotificationCenter.default.post(name: .devTypePreferencesChanged, object: nil)
    }

    @objc func voiceSpeechRatePresetChanged(_ sender: NSSegmentedControl) {
        let index = sender.selectedSegment
        guard SpeechRatePreset.allCases.indices.contains(index) else { return }
        let preset = SpeechRatePreset.allCases[index]
        VoicePreferences.speechRate = preset.rawRate
        applySpeechRatePresentation(VoicePreferences.speechRate)
        NotificationCenter.default.post(name: .devTypePreferencesChanged, object: nil)
        restartSpeechPreviewIfActive(debounced: false)
    }

    @objc func voiceSpeechRateSliderChanged(_ sender: NSSlider) {
        VoicePreferences.speechRate = Float(sender.doubleValue)
        applySpeechRatePresentation(VoicePreferences.speechRate)
        notifySpeechSliderPreferenceChanged()
        restartSpeechPreviewIfActive(debounced: true)
    }

    @objc func voiceSpeechPitchSliderChanged(_ sender: NSSlider) {
        VoicePreferences.speechPitch = Float(sender.doubleValue)
        applySpeechPitchPresentation(VoicePreferences.speechPitch)
        notifySpeechSliderPreferenceChanged()
        restartSpeechPreviewIfActive(debounced: true)
    }

    @objc func voiceSpeechVolumeSliderChanged(_ sender: NSSlider) {
        VoicePreferences.speechVolume = Float(sender.doubleValue)
        applySpeechVolumePresentation(VoicePreferences.speechVolume)
        notifySpeechSliderPreferenceChanged()
        restartSpeechPreviewIfActive(debounced: true)
    }

    @objc func voiceSpeechPreviewButtonTapped() {
        guard isSpeechSynthesisEnabledForPreview else {
            stopSpeechPreview()
            return
        }
        if speechSynthesizer.isSpeaking {
            stopSpeechPreview()
            return
        }

        startSpeechPreview()
    }

    @objc func voiceSpeechResetButtonTapped() {
        stopSpeechPreview()
        VoicePreferences.resetSpeechOutputDefaults()
        reloadSpeechOutputControls()
        NotificationCenter.default.post(name: .devTypePreferencesChanged, object: nil)
    }
}
