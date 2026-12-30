import AppKit
import ExpanderEngine

/// Marker stored as `NSMenuItem.representedObject` for an uninstalled voice shown in the Speech Output popup.
struct UnavailableSpeechVoiceMarker: Equatable {
    let identifier: String
}

/// Scope selection for Speech Output voice configuration in Voice Preferences.
enum SpeechVoiceScope: Int, CaseIterable {
    case allMacs = 0
    case thisMacOnly = 1
}

/// Exhaustive presentation state for the Speech Output voice scope and warning banners.
enum SpeechVoiceScopePresentation: Equatable {
    case syncedInstalled
    case syncedMissing(identifier: String)
    case localOverrideInstalled(syncedVoiceIdentifier: String?)
    case localOverrideMissing(identifier: String)
}

// MARK: - Speech Output card

extension VoicePreferencesViewController {

    func makeVoiceSpeechOutputCard() -> GlassCardView {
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

        let speechCard = makeCard(
            title: loc.s("prefs.voice.speech.card"),
            symbol: "speaker.wave.2",
            trailingAccessory: headerControls
        )

        speechDisabledNoticeLabel.stringValue = loc.s("prefs.voice.speech.disabledNotice")
        speechDisabledNoticeLabel.translatesAutoresizingMaskIntoConstraints = false

        let speechHint = DevTypeTheme.makeLabel(
            loc.s("prefs.voice.speech.hint"),
            style: .micro,
            color: DevTypeTheme.textTertiary,
            wrapping: true
        )
        speechHint.translatesAutoresizingMaskIntoConstraints = false

        let providerRow = makeSpeechProviderRow()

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
        let voiceScopeRow = makeSpeechVoiceScopeRow()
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

        appleSpeechControlsContainer.orientation = .vertical
        appleSpeechControlsContainer.spacing = 8
        appleSpeechControlsContainer.detachesHiddenViews = true
        appleSpeechControlsContainer.translatesAutoresizingMaskIntoConstraints = false
        for subview in [
            voiceRow,
            voiceScopeRow,
            unavailableSection,
            localOverrideSection,
            autoDetectLanguageRow,
            autoDetectLanguageHint
        ] {
            appleSpeechControlsContainer.addArrangedSubview(subview)
        }
        appleSpeechControlsContainer.fillWidth()

        speechControlsContainer.orientation = .vertical
        speechControlsContainer.spacing = 8
        speechControlsContainer.detachesHiddenViews = true
        speechControlsContainer.translatesAutoresizingMaskIntoConstraints = false
        for subview in [
            speechHint,
            providerRow,
            appleSpeechControlsContainer,
            rateSection,
            pitchRow,
            volumeRow,
            actionsRow,
            speechPreviewErrorLabel
        ] {
            speechControlsContainer.addArrangedSubview(subview)
        }
        speechControlsContainer.fillWidth()

        let bodyStack = NSStackView(views: [speechDisabledNoticeLabel, speechControlsContainer])
        bodyStack.orientation = .vertical
        bodyStack.spacing = 8
        bodyStack.detachesHiddenViews = true
        bodyStack.translatesAutoresizingMaskIntoConstraints = false
        bodyStack.fillWidth()
        speechCard.contentView.addSubview(bodyStack)
        NSLayoutConstraint.activate([
            bodyStack.topAnchor.constraint(equalTo: speechCard.contentView.topAnchor, constant: 46),
            bodyStack.leadingAnchor.constraint(equalTo: speechCard.contentView.leadingAnchor, constant: 14),
            bodyStack.trailingAnchor.constraint(equalTo: speechCard.contentView.trailingAnchor, constant: -14),
            speechCard.bottomAnchor.constraint(equalTo: bodyStack.bottomAnchor, constant: 14)
        ])

        applySpeechEnabledPresentation(isEnabled: isSpeechSynthesisEnabledForPreview)
        applySpeechProviderPresentation()
        return speechCard
    }

    private func makeSpeechProviderRow() -> NSView {
        let providers = VoicePreferences.SpeechSynthesisProvider.allCases
        voiceSpeechProviderControl.segmentCount = providers.count
        voiceSpeechProviderControl.segmentStyle = .rounded
        voiceSpeechProviderControl.trackingMode = .selectOne
        voiceSpeechProviderControl.controlSize = .small
        for (index, provider) in providers.enumerated() {
            voiceSpeechProviderControl.setLabel(
                loc.s(provider.localizationKey),
                forSegment: index
            )
        }
        voiceSpeechProviderControl.target = self
        voiceSpeechProviderControl.action = #selector(voiceSpeechProviderControlChanged(_:))
        voiceSpeechProviderControl.setAccessibilityLabel(loc.s("prefs.voice.speech.provider"))

        return makeLabeledControlRow(
            title: loc.s("prefs.voice.speech.provider"),
            control: voiceSpeechProviderControl,
            style: .footnote,
            weight: .semibold
        )
    }

    private func makeSpeechVoiceScopeRow() -> NSView {
        let scopes = SpeechVoiceScope.allCases
        voiceSpeechScopeControl.segmentCount = scopes.count
        voiceSpeechScopeControl.segmentStyle = .rounded
        voiceSpeechScopeControl.trackingMode = .selectOne
        voiceSpeechScopeControl.controlSize = .small
        voiceSpeechScopeControl.setLabel(
            loc.s("prefs.voice.speech.scope.allMacs"),
            forSegment: SpeechVoiceScope.allMacs.rawValue
        )
        voiceSpeechScopeControl.setLabel(
            loc.s("prefs.voice.speech.scope.thisMacOnly"),
            forSegment: SpeechVoiceScope.thisMacOnly.rawValue
        )
        voiceSpeechScopeControl.target = self
        voiceSpeechScopeControl.action = #selector(voiceSpeechScopeControlChanged(_:))
        voiceSpeechScopeControl.setAccessibilityLabel(loc.s("prefs.voice.speech.scope"))

        return makeLabeledControlRow(
            title: loc.s("prefs.voice.speech.scope"),
            control: voiceSpeechScopeControl,
            style: .footnote,
            weight: .semibold
        )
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

        let followSyncedButton = CapsuleButton(
            title: loc.s("prefs.voice.speech.localOverride.clear"),
            style: .secondary,
            target: self,
            action: #selector(voiceSpeechClearLocalOverrideButtonTapped)
        )
        followSyncedButton.setAccessibilityLabel(loc.s("prefs.voice.speech.localOverride.clear"))
        followSyncedButton.isHidden = true
        voiceSpeechUnavailableFollowSyncedButton = followSyncedButton

        let buttonRow = AdaptiveButtonBar(
            buttons: [useLocalDefaultButton, switchAllMacsButton, followSyncedButton],
            horizontalSpacing: 8,
            rowSpacing: 8
        )
        voiceSpeechUnavailableButtonBar = buttonRow

        voiceSpeechUnavailableContainer.orientation = .vertical
        voiceSpeechUnavailableContainer.alignment = .leading
        voiceSpeechUnavailableContainer.spacing = 6
        voiceSpeechUnavailableContainer.detachesHiddenViews = true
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
        section.spacing = 4
        section.translatesAutoresizingMaskIntoConstraints = false
        section.fillWidth()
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

        if let providerIndex = VoicePreferences.SpeechSynthesisProvider.allCases.firstIndex(
            of: VoicePreferences.speechSynthesisProvider
        ) {
            voiceSpeechProviderControl.selectedSegment = providerIndex
        }
        applyLocalTTSActiveProviderPresentation()
        applySpeechProviderPresentation()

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

        let fallbackPresentation: SpeechVoiceScopePresentation = localOverride == nil
            ? .syncedInstalled
            : .localOverrideInstalled(syncedVoiceIdentifier: syncedVoiceID)
        let presentation: SpeechVoiceScopePresentation
        switch resolutionResult {
        case .success(let resolution) where resolution.outcome.reason == .explicit:
            if let matchItem = voiceSpeechVoicePopup.itemArray.first(where: {
                ($0.representedObject as? String) == resolution.outcome.voice.identifier
            }) {
                voiceSpeechVoicePopup.select(matchItem)
            } else {
                voiceSpeechVoicePopup.selectItem(at: 0)
            }
            presentation = fallbackPresentation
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
                switch resolution.source {
                case .synced:
                    presentation = .syncedMissing(identifier: removedID)
                case .localOverride:
                    presentation = .localOverrideMissing(identifier: removedID)
                case .callerExplicit:
                    presentation = fallbackPresentation
                }
            } else {
                voiceSpeechVoicePopup.selectItem(at: 0)
                presentation = fallbackPresentation
            }
        case .success, .failure:
            voiceSpeechVoicePopup.selectItem(at: 0)
            presentation = fallbackPresentation
        }

        applySpeechVoiceScopePresentation(
            presentation,
            availableVoices: voices
        )

        voiceSpeechAutoDetectLanguageSwitch.state = VoicePreferences.isAutoDetectSpeechLanguageEnabled ? .on : .off

        applySpeechRatePresentation(VoicePreferences.speechRate)
        applySpeechPitchPresentation(VoicePreferences.speechPitch)
        applySpeechVolumePresentation(VoicePreferences.speechVolume)

        updateSpeechPreviewButton(isSpeaking: speechSynthesizer.isSpeaking)
    }

    private func applySpeechVoiceScopePresentation(
        _ presentation: SpeechVoiceScopePresentation,
        availableVoices: [SpeechVoiceDescriptor]
    ) {
        switch presentation {
        case .syncedInstalled:
            voiceSpeechScopeControl.selectedSegment = SpeechVoiceScope.allMacs.rawValue
            voiceSpeechUnavailableContainer.isHidden = true
            voiceSpeechLocalOverrideContainer.isHidden = true
        case .syncedMissing(let identifier):
            voiceSpeechScopeControl.selectedSegment = SpeechVoiceScope.allMacs.rawValue
            let missingName = Self.displayName(forUnavailableVoiceIdentifier: identifier)
            voiceSpeechUnavailableLabel.stringValue = loc.s("prefs.voice.speech.unavailable.notice", missingName)
            voiceSpeechUnavailableLabel.toolTip = identifier
            voiceSpeechUseLocalDefaultButton?.isHidden = false
            voiceSpeechSwitchAllMacsDefaultButton?.isHidden = false
            voiceSpeechUnavailableFollowSyncedButton?.isHidden = true
            voiceSpeechUnavailableContainer.isHidden = false
            voiceSpeechUnavailableButtonBar?.invalidateLayout()
            voiceSpeechLocalOverrideContainer.isHidden = true
        case .localOverrideInstalled(let syncedVoiceIdentifier):
            voiceSpeechScopeControl.selectedSegment = SpeechVoiceScope.thisMacOnly.rawValue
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
        case .localOverrideMissing(let identifier):
            voiceSpeechScopeControl.selectedSegment = SpeechVoiceScope.thisMacOnly.rawValue
            let missingName = Self.displayName(forUnavailableVoiceIdentifier: identifier)
            voiceSpeechUnavailableLabel.stringValue = loc.s(
                "prefs.voice.speech.unavailable.localNotice",
                missingName
            )
            voiceSpeechUnavailableLabel.toolTip = identifier
            voiceSpeechUseLocalDefaultButton?.isHidden = false
            voiceSpeechSwitchAllMacsDefaultButton?.isHidden = true
            voiceSpeechUnavailableFollowSyncedButton?.isHidden = false
            voiceSpeechUnavailableContainer.isHidden = false
            voiceSpeechUnavailableButtonBar?.invalidateLayout()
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

    func applySpeechProviderPresentation() {
        let isAppleSpeech = VoicePreferences.speechSynthesisProvider == .appleSpeech
        appleSpeechControlsContainer.isHidden = !isAppleSpeech
        voiceSpeechPitchSliderRow?.isHidden = !isAppleSpeech
        voiceSpeechVoicePopup.isEnabled = isAppleSpeech
        voiceSpeechScopeControl.isEnabled = isAppleSpeech
        voiceSpeechUseLocalDefaultButton?.isEnabled = isAppleSpeech
        voiceSpeechSwitchAllMacsDefaultButton?.isEnabled = isAppleSpeech
        voiceSpeechUnavailableFollowSyncedButton?.isEnabled = isAppleSpeech
        voiceSpeechClearLocalOverrideButton?.isEnabled = isAppleSpeech
        voiceSpeechAutoDetectLanguageSwitch.isEnabled = isAppleSpeech
        voiceSpeechPitchSlider.isEnabled = isAppleSpeech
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
        if VoicePreferences.speechSynthesisProvider == .localNeuralTTS {
            if isViewLoaded {
                commitLocalTTSModelField()
                commitLocalTTSVoiceField()
                guard commitLocalTTSEndpointField() else {
                    stopSpeechPreview()
                    return
                }
            }
            resolvedVoiceID = VoicePreferences.localTTSVoice
        } else {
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

    private func restartAppleSpeechPreviewIfActive(debounced: Bool) {
        guard VoicePreferences.speechSynthesisProvider == .appleSpeech else {
            return
        }
        restartSpeechPreviewIfActive(debounced: debounced)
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

    @objc func voiceSpeechProviderControlChanged(_ sender: NSSegmentedControl) {
        clearSpeechPreviewError()
        let providers = VoicePreferences.SpeechSynthesisProvider.allCases
        guard providers.indices.contains(sender.selectedSegment) else { return }
        VoicePreferences.speechSynthesisProvider = providers[sender.selectedSegment]
        applyLocalTTSActiveProviderPresentation()
        applySpeechProviderPresentation()
        NotificationCenter.default.post(name: .devTypePreferencesChanged, object: nil)
        restartSpeechPreviewIfActive(debounced: false)
    }

    @objc func voiceSpeechEnabledSwitchChanged(_ sender: NSSwitch) {
        let isEnabled = sender.state == .on
        speechPreviewOwningController.setSpeechSynthesisEnabled(isEnabled)
        if !isEnabled {
            stopSpeechPreview()
        }
        applySpeechEnabledPresentation(isEnabled: isEnabled)
        NotificationCenter.default.post(name: .devTypePreferencesChanged, object: nil)
        DevTypeAccessibility.announce(
            loc.s(isEnabled ? "prefs.voice.speech.announce.enabled" : "prefs.voice.speech.announce.disabled"),
            priority: .medium
        )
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
            restartAppleSpeechPreviewIfActive(debounced: false)
            return
        }

        if let resolvedID {
            VoicePreferences.speechVoiceIdentifier = resolvedID
        } else {
            VoicePreferences.speechVoiceIdentifier = nil
        }
        reloadSpeechOutputControls()
        NotificationCenter.default.post(name: .devTypePreferencesChanged, object: nil)
        restartAppleSpeechPreviewIfActive(debounced: false)
    }

    @objc func voiceSpeechScopeControlChanged(_ sender: NSSegmentedControl) {
        clearSpeechPreviewError()
        guard let scope = SpeechVoiceScope(rawValue: sender.selectedSegment) else { return }

        switch scope {
        case .allMacs:
            VoicePreferences.localSpeechVoiceOverride = nil
        case .thisMacOnly:
            if VoicePreferences.localSpeechVoiceOverride == nil {
                let resolutionResult = VoiceResolutionPolicy.shared.resolveConfiguredVoice(
                    localOverride: nil,
                    syncedVoiceIdentifier: VoicePreferences.speechVoiceIdentifier,
                    candidates: voiceSpeechAvailableVoices.map(\.asSynthesisCandidate),
                    autoDetectLanguage: false
                )
                switch resolutionResult {
                case .success(let resolution) where resolution.outcome.reason == .explicit:
                    VoicePreferences.localSpeechVoiceOverride = .voice(resolution.outcome.voice.identifier)
                case .success:
                    VoicePreferences.localSpeechVoiceOverride = .systemDefault
                case .failure:
                    if let currentVoiceID = VoicePreferences.effectiveSpeechVoiceIdentifier {
                        VoicePreferences.localSpeechVoiceOverride = .voice(currentVoiceID)
                    } else {
                        VoicePreferences.localSpeechVoiceOverride = .systemDefault
                    }
                }
            }
        }

        reloadSpeechOutputControls()
        restartAppleSpeechPreviewIfActive(debounced: false)
    }

    @objc func voiceSpeechUseLocalDefaultButtonTapped() {
        clearSpeechPreviewError()
        VoicePreferences.localSpeechVoiceOverride = .systemDefault
        reloadSpeechOutputControls()
        restartAppleSpeechPreviewIfActive(debounced: false)
    }

    @objc func voiceSpeechSwitchAllMacsDefaultButtonTapped() {
        clearSpeechPreviewError()
        VoicePreferences.localSpeechVoiceOverride = nil
        VoicePreferences.speechVoiceIdentifier = nil
        reloadSpeechOutputControls()
        NotificationCenter.default.post(name: .devTypePreferencesChanged, object: nil)
        restartAppleSpeechPreviewIfActive(debounced: false)
    }

    @objc func voiceSpeechClearLocalOverrideButtonTapped() {
        clearSpeechPreviewError()
        VoicePreferences.localSpeechVoiceOverride = nil
        reloadSpeechOutputControls()
        restartAppleSpeechPreviewIfActive(debounced: false)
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
        restartAppleSpeechPreviewIfActive(debounced: true)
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
        DevTypeAccessibility.announce(
            loc.s("prefs.voice.speech.announce.reset"),
            priority: .medium
        )
    }
}
