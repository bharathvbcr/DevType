import AppKit
import ExpanderEngine

// MARK: - Smart Dictation options card

extension VoicePreferencesViewController {

    func makeVoiceOptionsCard() -> GlassCardView {
        // 2. Smart Dictation Options Card
        let optionsCard = makeCard(title: loc.s("prefs.voice.options.card"), symbol: "sparkles")

        voiceTonePopup.translatesAutoresizingMaskIntoConstraints = false
        voiceTonePopup.removeAllItems()
        for tone in DictationTone.allCases {
            voiceTonePopup.addItem(withTitle: loc.s(tone.localizationKey))
            voiceTonePopup.lastItem?.representedObject = tone.rawValue
        }
        voiceTonePopup.target = self
        voiceTonePopup.action = #selector(voiceTonePopupChanged(_:))
        voiceTonePopup.setAccessibilityLabel(loc.s("prefs.voice.tone"))

        let toneRow = makeLabeledControlRow(
            title: loc.s("prefs.voice.tone"),
            control: voiceTonePopup,
            font: DevTypeTheme.font(12, .semibold)
        )

        voiceLiveDeliveryPopup.translatesAutoresizingMaskIntoConstraints = false
        voiceLiveDeliveryPopup.removeAllItems()
        for mode in VoicePreferences.LiveDeliveryMode.allCases {
            voiceLiveDeliveryPopup.addItem(withTitle: loc.s(mode.localizationKey))
            voiceLiveDeliveryPopup.lastItem?.representedObject = mode.rawValue
        }
        voiceLiveDeliveryPopup.target = self
        voiceLiveDeliveryPopup.action = #selector(voiceLiveDeliveryModeChanged(_:))
        voiceLiveDeliveryPopup.setAccessibilityLabel(loc.s("prefs.voice.liveDelivery"))
        let realTimeTypingRow = makeLabeledControlRow(
            title: loc.s("prefs.voice.liveDelivery"),
            control: voiceLiveDeliveryPopup,
            font: DevTypeTheme.font(12, .semibold)
        )
        let disfluencyRow = makeToggleRow(
            title: loc.s("prefs.voice.removeDisfluencies"),
            toggle: voiceDisfluenciesSwitch,
            action: #selector(voiceDisfluenciesChanged)
        )
        let autoPunctuateRow = makeToggleRow(
            title: loc.s("prefs.voice.autoPunctuate"),
            toggle: voiceAutoPunctuateSwitch,
            action: #selector(voiceAutoPunctuateChanged)
        )
        let soundFeedbackRow = makeToggleRow(
            title: loc.s("prefs.voice.soundFeedback"),
            toggle: voiceSoundFeedbackSwitch,
            action: #selector(voiceSoundFeedbackChanged)
        )
        let proofreadRow = makeToggleRow(
            title: loc.s("prefs.voice.proofreadBeforeInsert"),
            toggle: voiceProofreadSwitch,
            action: #selector(voiceProofreadChanged)
        )

        let speechOutputRow = makeSpeechOutputSummaryRow()
        let whisperRow = makeWhisperServerRow()
        let diagnostics = makeVoiceDiagnosticsRows()

        stackInCard(optionsCard, views: [
            toneRow, realTimeTypingRow, disfluencyRow, autoPunctuateRow, proofreadRow,
            soundFeedbackRow, speechOutputRow, whisperRow, diagnostics.tracingRow, diagnostics.revealRow
        ])
        return optionsCard
    }

    private func makeSpeechOutputSummaryRow() -> NSView {
        speechOutputSummaryLabel.translatesAutoresizingMaskIntoConstraints = false
        speechOutputSummaryLabel.lineBreakMode = .byTruncatingTail
        speechOutputSummaryLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let configureButton = CapsuleButton(
            title: loc.s("prefs.voice.speech.configure"),
            style: .secondary,
            target: self,
            action: #selector(openSpeechOutputPopover(_:))
        )
        configureButton.setAccessibilityLabel(loc.s("prefs.voice.speech.configure.ax"))
        speechOutputConfigureButton = configureButton

        let controlStack = NSStackView(views: [speechOutputSummaryLabel, configureButton])
        controlStack.orientation = .horizontal
        controlStack.alignment = .centerY
        controlStack.spacing = 10
        controlStack.translatesAutoresizingMaskIntoConstraints = false

        refreshSpeechOutputSummary()

        return makeLabeledControlRow(
            title: loc.s("prefs.voice.speech.row"),
            control: controlStack,
            font: DevTypeTheme.font(12, .semibold)
        )
    }

    func refreshSpeechOutputSummary() {
        let voiceName = speechPreviewService
            .resolvedVoice(for: VoicePreferences.speechVoiceIdentifier)?
            .name ?? loc.s("prefs.voice.speech.voice.systemDefault")
        let rateText = SpeechOutputPopoverViewController.formattedRate(VoicePreferences.speechRate)
        let summary = loc.s("prefs.voice.speech.summary", voiceName, rateText)
        speechOutputSummaryLabel.stringValue = summary
        speechOutputSummaryLabel.setAccessibilityLabel(summary)
    }

    @objc func openSpeechOutputPopover(_ sender: NSView) {
        if speechOutputPopover?.isShown == true {
            dismissSpeechOutputPopover()
            return
        }

        let contentController = SpeechOutputPopoverViewController(
            previewService: speechPreviewService,
            onPreferencesChanged: { [weak self] in
                self?.refreshSpeechOutputSummary()
            },
            onRequestClose: { [weak self] in
                self?.dismissSpeechOutputPopover()
            }
        )

        let popover = NSPopover()
        popover.contentViewController = contentController
        popover.behavior = .transient
        popover.delegate = self

        speechOutputPopover = popover
        speechOutputPopoverController = contentController

        guard sender.window != nil else { return }
        popover.show(relativeTo: sender.bounds, of: sender, preferredEdge: .maxY)
    }

    func dismissSpeechOutputPopover() {
        speechPreviewService.stop()
        guard let popover = speechOutputPopover else {
            speechOutputPopoverController = nil
            return
        }
        speechOutputPopover = nil
        speechOutputPopoverController = nil
        popover.close()
        refreshSpeechOutputSummary()
    }

    @objc private func voiceProofreadChanged() {
        VoicePreferences.isProofreadBeforeInsertEnabled = voiceProofreadSwitch.state == .on
    }

    @objc private func voiceLiveDeliveryModeChanged(_ sender: NSPopUpButton) {
        guard let raw = sender.selectedItem?.representedObject as? String,
              let mode = VoicePreferences.LiveDeliveryMode(rawValue: raw) else { return }
        VoicePreferences.liveDeliveryMode = mode
    }

    @objc private func voiceTonePopupChanged(_ sender: NSPopUpButton) {
        guard let raw = sender.selectedItem?.representedObject as? String,
              let tone = DictationTone(rawValue: raw) else { return }
        VoicePreferences.tone = tone
    }

    @objc private func voiceAutoPunctuateChanged() {
        VoicePreferences.isAutoPunctuateEnabled = voiceAutoPunctuateSwitch.state == .on
    }

    @objc private func voiceDisfluenciesChanged() {
        VoicePreferences.isRemoveDisfluenciesEnabled = voiceDisfluenciesSwitch.state == .on
    }

    @objc private func voiceSoundFeedbackChanged() {
        VoicePreferences.isSoundFeedbackEnabled = voiceSoundFeedbackSwitch.state == .on
    }

}
