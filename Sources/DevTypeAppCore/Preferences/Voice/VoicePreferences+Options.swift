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
            style: .footnote,
            weight: .semibold
        )

        voiceLanguagePopup.translatesAutoresizingMaskIntoConstraints = false
        voiceLanguagePopup.removeAllItems()
        for language in DictationLanguage.curatedOptions {
            let title: String
            if let key = language.localizationKey {
                title = loc.s(key)
            } else {
                title = language.localizedLocaleDisplayName()
            }
            voiceLanguagePopup.addItem(withTitle: title)
            voiceLanguagePopup.lastItem?.representedObject = language.rawValue
        }
        voiceLanguagePopup.target = self
        voiceLanguagePopup.action = #selector(voiceLanguagePopupChanged(_:))
        voiceLanguagePopup.setAccessibilityLabel(loc.s("prefs.voice.language"))

        let languageRow = makeLabeledControlRow(
            title: loc.s("prefs.voice.language"),
            control: voiceLanguagePopup,
            style: .footnote,
            weight: .semibold
        )
        let verbatimRow = makeToggleRow(
            title: loc.s("prefs.voice.verbatim"),
            toggle: voiceVerbatimSwitch,
            action: #selector(voiceVerbatimChanged)
        )
        let verbatimHint = DevTypeTheme.makeLabel(
            loc.s("prefs.voice.verbatim.hint"),
            style: .micro,
            color: DevTypeTheme.textTertiary,
            wrapping: true
        )
        verbatimHint.translatesAutoresizingMaskIntoConstraints = false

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
            style: .footnote,
            weight: .semibold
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

        let diagnostics = makeVoiceDiagnosticsRows()

        stackInCard(optionsCard, views: [
            toneRow, languageRow, verbatimRow, verbatimHint, realTimeTypingRow, disfluencyRow,
            autoPunctuateRow, proofreadRow, soundFeedbackRow, diagnostics.tracingRow,
            diagnostics.revealRow
        ])
        return optionsCard
    }

    @objc private func voiceLanguagePopupChanged(_ sender: NSPopUpButton) {
        guard let raw = sender.selectedItem?.representedObject as? String,
              let language = DictationLanguage(rawValue: raw) else { return }
        VoicePreferences.dictationLanguage = language
        refreshAppleSpeechReadiness()
        // The selected Whisper model may not understand the new language.
        applyWhisperReadinessPresentation()
    }

    @objc private func voiceProofreadChanged() {
        VoicePreferences.isProofreadBeforeInsertEnabled = voiceProofreadSwitch.state == .on
    }

    @objc private func voiceVerbatimChanged() {
        VoicePreferences.isVerbatimModeEnabled = voiceVerbatimSwitch.state == .on
    }

    @objc private func voiceLiveDeliveryModeChanged(_ sender: NSPopUpButton) {
        guard let raw = sender.selectedItem?.representedObject as? String,
              let mode = VoicePreferences.LiveDeliveryMode(rawValue: raw) else { return }
        VoicePreferences.liveDeliveryMode = mode
        // Whether Speech Recognition is needed at all can depend on the live preview.
        refreshVoiceSetup()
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
