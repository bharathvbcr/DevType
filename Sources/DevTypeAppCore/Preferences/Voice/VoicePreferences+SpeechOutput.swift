import AppKit
import ExpanderEngine

/// Marker stored as `NSMenuItem.representedObject` for an uninstalled voice shown in the Speech Output popup.
struct UnavailableSpeechVoiceMarker: Equatable {
    let identifier: String
}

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
        let unavailableSection = makeSpeechUnavailableNoticeSection()
        let localOverrideSection = makeSpeechLocalOverrideSection()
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
            action: #selector(voiceSpeechPitchSliderChanged(_:)),
            formatValue: { Self.formatSpeechPitch(Float($0)) }
        )
        voiceSpeechPitchSliderRow = pitchRow
        let volumeRow = makeSpeechSliderRow(
            title: loc.s("prefs.voice.speech.volume"),
            slider: voiceSpeechVolumeSlider,
            valueLabel: voiceSpeechVolumeValueLabel,
            range: VoicePreferences.speechVolumeRange,
            action: #selector(voiceSpeechVolumeSliderChanged(_:)),
            formatValue: { Self.formatSpeechVolume(Float($0)) }
        )
        voiceSpeechVolumeSliderRow = volumeRow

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

        speechPreviewErrorLabel.translatesAutoresizingMaskIntoConstraints = false
        speechPreviewErrorLabel.isHidden = true

        speechSynthesizer.onLifecycleStateChanged = { [weak self] state in
            self?.handleSpeechPreviewLifecycleState(state)
        }

        speechControlsContainer.orientation = .vertical
        speechControlsContainer.alignment = .width
        speechControlsContainer.spacing = 8
        speechControlsContainer.detachesHiddenViews = true
        speechControlsContainer.translatesAutoresizingMaskIntoConstraints = false
        for subview in [
            speechHint,
            voiceRow,
            unavailableSection,
            localOverrideSection,
            autoDetectLanguageRow,
            autoDetectLanguageHint,
            rateSection,
            pitchRow,
            volumeRow,
            actionsRow,
            speechPreviewErrorLabel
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

    private func makeSpeechUnavailableNoticeSection() -> NSView {
        voiceSpeechUnavailableLabel.translatesAutoresizingMaskIntoConstraints = false

        let useLocalDefaultButton = CapsuleButton(
            title: loc.s("prefs.voice.speech.unavailable.useLocalDefault"),
            style: .secondary,
            target: self,
            action: #selector(voiceSpeechUseLocalDefaultButtonTapped)
        )
        useLocalDefaultButton.setAccessibilityLabel(loc.s("prefs.voice.speech.unavailable.useLocalDefault"))
        voiceSpeechUseLocalDefaultButton = useLocalDefaultButton

        let switchAllMacsButton = CapsuleButton(
            title: loc.s("prefs.voice.speech.unavailable.switchAllMacs"),
            style: .secondary,
            target: self,
            action: #selector(voiceSpeechSwitchAllMacsDefaultButtonTapped)
        )
        switchAllMacsButton.setAccessibilityLabel(loc.s("prefs.voice.speech.unavailable.switchAllMacs"))
        voiceSpeechSwitchAllMacsDefaultButton = switchAllMacsButton

        let buttonRow = AdaptiveButtonBar(
            buttons: [useLocalDefaultButton, switchAllMacsButton],
            horizontalSpacing: 8,
            rowSpacing: 8
        )
        voiceSpeechUnavailableButtonBar = buttonRow

        voiceSpeechUnavailableContainer.orientation = .vertical
        voiceSpeechUnavailableContainer.alignment = .leading
        voiceSpeechUnavailableContainer.spacing = 6
        voiceSpeechUnavailableContainer.translatesAutoresizingMaskIntoConstraints = false
        for subview in [voiceSpeechUnavailableLabel, buttonRow] {
            voiceSpeechUnavailableContainer.addArrangedSubview(subview)
        }
        NSLayoutConstraint.activate([
            voiceSpeechUnavailableLabel.widthAnchor.constraint(equalTo: voiceSpeechUnavailableContainer.widthAnchor),
            buttonRow.widthAnchor.constraint(equalTo: voiceSpeechUnavailableContainer.widthAnchor)
        ])
        voiceSpeechUnavailableContainer.isHidden = true
        return voiceSpeechUnavailableContainer
    }

    private func makeSpeechLocalOverrideSection() -> NSView {
        voiceSpeechLocalOverrideLabel.translatesAutoresizingMaskIntoConstraints = false

        let clearOverrideButton = CapsuleButton(
            title: loc.s("prefs.voice.speech.localOverride.clear"),
            style: .secondary,
            target: self,
            action: #selector(voiceSpeechClearLocalOverrideButtonTapped)
        )
        clearOverrideButton.setAccessibilityLabel(loc.s("prefs.voice.speech.localOverride.clear"))
        voiceSpeechClearLocalOverrideButton = clearOverrideButton

        let trailingSpacer = NSView()
        trailingSpacer.translatesAutoresizingMaskIntoConstraints = false
        trailingSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let buttonRow = NSStackView(views: [clearOverrideButton, trailingSpacer])
        buttonRow.orientation = .horizontal
        buttonRow.alignment = .centerY
        buttonRow.spacing = 8
        buttonRow.translatesAutoresizingMaskIntoConstraints = false

        voiceSpeechLocalOverrideContainer.orientation = .vertical
        voiceSpeechLocalOverrideContainer.alignment = .leading
        voiceSpeechLocalOverrideContainer.spacing = 6
        voiceSpeechLocalOverrideContainer.translatesAutoresizingMaskIntoConstraints = false
        for subview in [voiceSpeechLocalOverrideLabel, buttonRow] {
            voiceSpeechLocalOverrideContainer.addArrangedSubview(subview)
        }
        voiceSpeechLocalOverrideContainer.isHidden = true
        return voiceSpeechLocalOverrideContainer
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

        let rateRange = Double(VoicePreferences.speechRateRange.lowerBound)...Double(VoicePreferences.speechRateRange.upperBound)
        let sliderRow = AccessibleSliderRow(
            accessibilityLabel: loc.s("prefs.voice.speech.rate"),
            slider: voiceSpeechRateSlider,
            valueLabel: voiceSpeechRateValueLabel,
            range: rateRange,
            value: Double(VoicePreferences.speechRate),
            numberOfTickMarks: 5,
            tickMarkPosition: .below,
            allowsTickMarkValuesOnly: false,
            target: self,
            action: #selector(voiceSpeechRateSliderChanged(_:)),
            formatValue: { Self.formatSpeechRate(Float($0)) }
        )
        voiceSpeechRateSliderRow = sliderRow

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
        action: Selector,
        formatValue: @escaping (Double) -> String
    ) -> AccessibleSliderRow {
        AccessibleSliderRow(
            title: title,
            accessibilityLabel: title,
            slider: slider,
            valueLabel: valueLabel,
            range: Double(range.lowerBound)...Double(range.upperBound),
            target: self,
            action: action,
            formatValue: formatValue
        )
    }

    func reloadSpeechOutputControls() {
        let isEnabled = isSpeechSynthesisEnabledForPreview
        if !isEnabled {
            stopSpeechPreview()
        }
        applySpeechEnabledPresentation(isEnabled: isEnabled)

        let voices = VoiceResolutionPolicy.shared.admittedDescriptors(
            from: speechSynthesizer.availableVoices()
        )
        voiceSpeechAvailableVoices = voices
        let voiceTitles = SpeechVoiceDescriptor.disambiguatedDisplayNames(
            for: voices,
            localization: loc
        )

        voiceSpeechVoicePopup.autoenablesItems = false
        voiceSpeechVoicePopup.removeAllItems()
        let systemDefaultItem = NSMenuItem(
            title: loc.s("prefs.voice.speech.voice.systemDefault"),
            action: nil,
            keyEquivalent: ""
        )
        systemDefaultItem.representedObject = nil
        voiceSpeechVoicePopup.menu?.addItem(systemDefaultItem)

        let regularVoices = voices.filter { !$0.isNoveltyVoice }
        let noveltyVoices = voices.filter(\.isNoveltyVoice)

        for voice in regularVoices {
            let item = NSMenuItem(
                title: voiceTitles[voice.identifier] ?? voice.displayName(localization: loc),
                action: nil,
                keyEquivalent: ""
            )
            item.representedObject = voice.identifier
            voiceSpeechVoicePopup.menu?.addItem(item)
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
                let item = NSMenuItem(
                    title: voiceTitles[voice.identifier] ?? voice.displayName(localization: loc),
                    action: nil,
                    keyEquivalent: ""
                )
                item.representedObject = voice.identifier
                voiceSpeechVoicePopup.menu?.addItem(item)
            }
        }

        let localOverride = VoicePreferences.localSpeechVoiceOverride
        let syncedVoiceID = VoicePreferences.speechVoiceIdentifier
        let resolutionResult = VoiceResolutionPolicy.shared.resolveConfiguredVoice(
            localOverride: localOverride,
            syncedVoiceIdentifier: syncedVoiceID,
            candidates: voices.map(\.asSynthesisCandidate),
            autoDetectLanguage: false
        )

        var missingSyncedVoiceID: String?
        switch resolutionResult {
        case .success(let resolution) where resolution.outcome.reason == .explicit:
            if let matchItem = voiceSpeechVoicePopup.itemArray.first(where: {
                ($0.representedObject as? String) == resolution.outcome.voice.identifier
            }) {
                voiceSpeechVoicePopup.select(matchItem)
            } else {
                voiceSpeechVoicePopup.selectItem(at: 0)
            }
        case .success(let resolution) where resolution.outcome.reason == .removedVoiceFallback:
            if let removedID = resolution.outcome.removedVoiceIdentifier {
                let unavailableName = Self.displayName(forUnavailableVoiceIdentifier: removedID)
                let unavailableTitle = loc.s("prefs.voice.speech.voice.unavailableItem", unavailableName)
                voiceSpeechVoicePopup.menu?.addItem(NSMenuItem.separator())
                let unavailableItem = NSMenuItem(title: unavailableTitle, action: nil, keyEquivalent: "")
                unavailableItem.isEnabled = false
                unavailableItem.representedObject = UnavailableSpeechVoiceMarker(identifier: removedID)
                voiceSpeechVoicePopup.menu?.addItem(unavailableItem)
                voiceSpeechVoicePopup.select(unavailableItem)
                if resolution.source == .synced {
                    missingSyncedVoiceID = removedID
                }
            } else {
                voiceSpeechVoicePopup.selectItem(at: 0)
            }
        case .success, .failure:
            voiceSpeechVoicePopup.selectItem(at: 0)
        }

        applySpeechVoiceScopePresentation(
            localOverride: localOverride,
            syncedVoiceIdentifier: syncedVoiceID,
            missingSyncedVoiceIdentifier: missingSyncedVoiceID,
            availableVoices: voices
        )

        voiceSpeechAutoDetectLanguageSwitch.state = VoicePreferences.isAutoDetectSpeechLanguageEnabled ? .on : .off

        applySpeechRatePresentation(VoicePreferences.speechRate)
        applySpeechPitchPresentation(VoicePreferences.speechPitch)
        applySpeechVolumePresentation(VoicePreferences.speechVolume)

        updateSpeechPreviewButton(isSpeaking: speechSynthesizer.isSpeaking)
    }

    private func applySpeechVoiceScopePresentation(
        localOverride: VoicePreferences.LocalSpeechVoiceOverride?,
        syncedVoiceIdentifier: String?,
        missingSyncedVoiceIdentifier: String?,
        availableVoices: [SpeechVoiceDescriptor]
    ) {
        if let missingSyncedVoiceIdentifier {
            let missingName = Self.displayName(forUnavailableVoiceIdentifier: missingSyncedVoiceIdentifier)
            voiceSpeechUnavailableLabel.stringValue = loc.s("prefs.voice.speech.unavailable.notice", missingName)
            voiceSpeechUnavailableLabel.toolTip = missingSyncedVoiceIdentifier
            voiceSpeechUnavailableContainer.isHidden = false
            voiceSpeechUnavailableButtonBar?.invalidateLayout()
            voiceSpeechLocalOverrideContainer.isHidden = true
        } else if localOverride != nil {
            voiceSpeechUnavailableContainer.isHidden = true
            if let syncedVoiceIdentifier {
                // Name the synced voice exactly as its popup item does, so colliding voices stay
                // distinguishable in the notice too.
                let syncedDisplayName = SpeechVoiceDescriptor.disambiguatedDisplayNames(
                    for: availableVoices,
                    localization: loc
                )[syncedVoiceIdentifier]
                    ?? Self.displayName(forUnavailableVoiceIdentifier: syncedVoiceIdentifier)
                voiceSpeechLocalOverrideLabel.stringValue = loc.s(
                    "prefs.voice.speech.localOverride.noticeWithSynced",
                    syncedDisplayName
                )
                voiceSpeechLocalOverrideLabel.toolTip = syncedVoiceIdentifier
            } else {
                voiceSpeechLocalOverrideLabel.stringValue = loc.s("prefs.voice.speech.localOverride.notice")
                voiceSpeechLocalOverrideLabel.toolTip = nil
            }
            voiceSpeechLocalOverrideContainer.isHidden = false
        } else {
            voiceSpeechUnavailableContainer.isHidden = true
            voiceSpeechLocalOverrideContainer.isHidden = true
        }

        if isViewLoaded {
            view.needsLayout = true
        }
    }

    static func displayName(forUnavailableVoiceIdentifier identifier: String) -> String {
        let trimmed = identifier.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return identifier }
        if let lastComponent = trimmed.split(separator: ".").last, !lastComponent.isEmpty {
            return String(lastComponent)
        }
        return trimmed
    }

    func applySpeechEnabledPresentation(isEnabled: Bool) {
        voiceSpeechEnabledSwitch.state = isEnabled ? .on : .off
        voiceSpeechStatusPill?.update(
            text: loc.s(isEnabled ? "prefs.voice.speech.status.enabled" : "prefs.voice.speech.status.disabled"),
            tint: isEnabled ? DevTypeTheme.statusGreen : DevTypeTheme.statusGray
        )
        speechControlsContainer.isHidden = !isEnabled
        speechDisabledNoticeLabel.isHidden = isEnabled
        if !isEnabled {
            clearSpeechPreviewError()
        }
        if isViewLoaded {
            view.needsLayout = true
        }
    }

    /// Slider value, readout and VoiceOver value description move together through the
    /// owning `AccessibleSliderRow` (the single slider-presentation path).
    private func applySpeechRatePresentation(_ rawRate: Float) {
        voiceSpeechRateSliderRow?.setValue(Double(rawRate))
        syncSpeechRatePresetSelection(for: rawRate)
    }

    private func applySpeechPitchPresentation(_ pitch: Float) {
        voiceSpeechPitchSliderRow?.setValue(Double(pitch))
    }

    private func applySpeechVolumePresentation(_ volume: Float) {
        voiceSpeechVolumeSliderRow?.setValue(Double(volume))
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
        clearSpeechPreviewError()
    }

    func startSpeechPreview() {
        guard isSpeechSynthesisEnabledForPreview else {
            stopSpeechPreview()
            return
        }

        speechPreviewRestartWorkItem?.cancel()
        speechPreviewRestartWorkItem = nil

        let resolvedVoiceID: String?
        switch VoiceResolutionPolicy.shared.resolveConfiguredVoice(
            localOverride: VoicePreferences.localSpeechVoiceOverride,
            syncedVoiceIdentifier: VoicePreferences.speechVoiceIdentifier,
            candidates: voiceSpeechAvailableVoices.map(\.asSynthesisCandidate),
            autoDetectLanguage: false
        ) {
        case .success(let resolution) where resolution.outcome.reason == .explicit:
            resolvedVoiceID = resolution.outcome.voice.identifier
        case .success:
            resolvedVoiceID = nil
        case .failure(let failure) where failure == .voiceNotPermitted || failure == .privacyRouteDenied:
            if speechSynthesizer.isSpeaking {
                speechSynthesizer.stop()
            }
            handleSpeechPreviewLifecycleState(.failed(failure))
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

    func handleSpeechPreviewLifecycleState(_ state: SpeechUtteranceLifecycleState) {
        updateSpeechPreviewButton(isSpeaking: state.isActive)
        switch state {
        case .pending, .speaking, .paused, .finished, .preempted:
            clearSpeechPreviewError()
        case .failed(let failure):
            presentSpeechPreviewError(failure)
        }
    }

    func presentSpeechPreviewError(_ failure: SpeechSynthesisFailure) {
        let message = loc.s(failure.localizationKey)
        speechPreviewErrorLabel.stringValue = message
        speechPreviewErrorLabel.isHidden = false
        if isViewLoaded {
            view.needsLayout = true
        }
        DevTypeAccessibility.announce(message, priority: .high)
    }

    func clearSpeechPreviewError() {
        let wasVisible = !speechPreviewErrorLabel.isHidden || !speechPreviewErrorLabel.stringValue.isEmpty
        speechPreviewErrorLabel.stringValue = ""
        speechPreviewErrorLabel.isHidden = true
        if wasVisible, isViewLoaded {
            view.needsLayout = true
        }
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
        clearSpeechPreviewError()
        let selectedIdentifier = sender.selectedItem?.representedObject as? String
        let resolvedID = speechSynthesizer.resolveVoiceIdentifier(
            selectedIdentifier,
            in: voiceSpeechAvailableVoices
        )

        // A synced voice this Mac does not have (the popup carries the unavailable marker item) is
        // never cleared or replaced from here: that identifier is shared by every Mac, so a pick on
        // this Mac becomes a per-Mac override. "Switch all Macs" stays the only path that clears it.
        let syncedVoiceIsMissingOnThisMac = sender.itemArray.contains {
            $0.representedObject is UnavailableSpeechVoiceMarker
        }
        if VoicePreferences.localSpeechVoiceOverride != nil || syncedVoiceIsMissingOnThisMac {
            if let resolvedID {
                VoicePreferences.localSpeechVoiceOverride = .voice(resolvedID)
            } else {
                VoicePreferences.localSpeechVoiceOverride = .systemDefault
            }
            reloadSpeechOutputControls()
            restartSpeechPreviewIfActive(debounced: false)
            return
        }

        if let resolvedID {
            VoicePreferences.speechVoiceIdentifier = resolvedID
        } else {
            VoicePreferences.speechVoiceIdentifier = nil
        }
        reloadSpeechOutputControls()
        NotificationCenter.default.post(name: .devTypePreferencesChanged, object: nil)
        restartSpeechPreviewIfActive(debounced: false)
    }

    @objc func voiceSpeechUseLocalDefaultButtonTapped() {
        VoicePreferences.localSpeechVoiceOverride = .systemDefault
        reloadSpeechOutputControls()
        restartSpeechPreviewIfActive(debounced: false)
    }

    @objc func voiceSpeechSwitchAllMacsDefaultButtonTapped() {
        VoicePreferences.localSpeechVoiceOverride = nil
        VoicePreferences.speechVoiceIdentifier = nil
        reloadSpeechOutputControls()
        NotificationCenter.default.post(name: .devTypePreferencesChanged, object: nil)
        restartSpeechPreviewIfActive(debounced: false)
    }

    @objc func voiceSpeechClearLocalOverrideButtonTapped() {
        VoicePreferences.localSpeechVoiceOverride = nil
        reloadSpeechOutputControls()
        restartSpeechPreviewIfActive(debounced: false)
    }

    @objc func voiceSpeechAutoDetectLanguageChanged() {
        clearSpeechPreviewError()
        VoicePreferences.isAutoDetectSpeechLanguageEnabled = voiceSpeechAutoDetectLanguageSwitch.state == .on
        NotificationCenter.default.post(name: .devTypePreferencesChanged, object: nil)
    }

    @objc func voiceSpeechRatePresetChanged(_ sender: NSSegmentedControl) {
        clearSpeechPreviewError()
        let index = sender.selectedSegment
        guard SpeechRatePreset.allCases.indices.contains(index) else { return }
        let preset = SpeechRatePreset.allCases[index]
        VoicePreferences.speechRate = preset.rawRate
        applySpeechRatePresentation(VoicePreferences.speechRate)
        NotificationCenter.default.post(name: .devTypePreferencesChanged, object: nil)
        restartSpeechPreviewIfActive(debounced: false)
    }

    @objc func voiceSpeechRateSliderChanged(_ sender: NSSlider) {
        clearSpeechPreviewError()
        VoicePreferences.speechRate = Float(sender.doubleValue)
        applySpeechRatePresentation(VoicePreferences.speechRate)
        notifySpeechSliderPreferenceChanged()
        restartSpeechPreviewIfActive(debounced: true)
    }

    @objc func voiceSpeechPitchSliderChanged(_ sender: NSSlider) {
        clearSpeechPreviewError()
        VoicePreferences.speechPitch = Float(sender.doubleValue)
        applySpeechPitchPresentation(VoicePreferences.speechPitch)
        notifySpeechSliderPreferenceChanged()
        restartSpeechPreviewIfActive(debounced: true)
    }

    @objc func voiceSpeechVolumeSliderChanged(_ sender: NSSlider) {
        clearSpeechPreviewError()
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
