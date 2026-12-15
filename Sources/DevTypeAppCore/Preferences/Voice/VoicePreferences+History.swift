import AppKit
import ExpanderEngine

// MARK: - Dictation History & Storage card

extension VoicePreferencesViewController {

    func makeVoiceHistoryCard() -> GlassCardView {
        let card = makeCard(
            title: loc.s("prefs.voice.history.card"),
            symbol: "waveform.badge.magnifyingglass"
        )

        voiceAudioRetentionPopup.translatesAutoresizingMaskIntoConstraints = false
        voiceAudioRetentionPopup.removeAllItems()
        for preset in VoicePreferences.AudioRetentionPreset.allCases {
            voiceAudioRetentionPopup.addItem(withTitle: loc.s(preset.localizationKey))
            voiceAudioRetentionPopup.lastItem?.representedObject = NSNumber(value: preset.rawValue)
        }
        voiceAudioRetentionPopup.target = self
        voiceAudioRetentionPopup.action = #selector(voiceAudioRetentionChanged(_:))
        voiceAudioRetentionPopup.setAccessibilityLabel(loc.s("prefs.voice.history.audioRetention"))
        let audioRow = makeLabeledControlRow(
            title: loc.s("prefs.voice.history.audioRetention"),
            control: voiceAudioRetentionPopup,
            style: .footnote,
            weight: .semibold
        )

        voiceTranscriptRetentionPopup.translatesAutoresizingMaskIntoConstraints = false
        voiceTranscriptRetentionPopup.removeAllItems()
        for preset in VoicePreferences.TranscriptRetentionPreset.allCases {
            voiceTranscriptRetentionPopup.addItem(withTitle: loc.s(preset.localizationKey))
            voiceTranscriptRetentionPopup.lastItem?.representedObject = NSNumber(value: preset.rawValue)
        }
        voiceTranscriptRetentionPopup.target = self
        voiceTranscriptRetentionPopup.action = #selector(voiceTranscriptRetentionChanged(_:))
        voiceTranscriptRetentionPopup.setAccessibilityLabel(loc.s("prefs.voice.history.transcriptRetention"))
        let transcriptRow = makeLabeledControlRow(
            title: loc.s("prefs.voice.history.transcriptRetention"),
            control: voiceTranscriptRetentionPopup,
            style: .footnote,
            weight: .semibold
        )

        voiceHistoryDiskCapPopup.translatesAutoresizingMaskIntoConstraints = false
        voiceHistoryDiskCapPopup.removeAllItems()
        for preset in VoicePreferences.HistoryDiskCapPreset.allCases {
            voiceHistoryDiskCapPopup.addItem(withTitle: loc.s(preset.localizationKey))
            voiceHistoryDiskCapPopup.lastItem?.representedObject = NSNumber(value: preset.rawValue)
        }
        voiceHistoryDiskCapPopup.target = self
        voiceHistoryDiskCapPopup.action = #selector(voiceHistoryDiskCapChanged(_:))
        voiceHistoryDiskCapPopup.setAccessibilityLabel(loc.s("prefs.voice.history.diskCap"))
        let diskCapRow = makeLabeledControlRow(
            title: loc.s("prefs.voice.history.diskCap"),
            control: voiceHistoryDiskCapPopup,
            style: .footnote,
            weight: .semibold
        )

        let hint = DevTypeTheme.makeLabel(
            loc.s("prefs.voice.history.hint"),
            style: .micro,
            color: DevTypeTheme.textTertiary,
            wrapping: true
        )
        hint.translatesAutoresizingMaskIntoConstraints = false

        let openHistoryButton = CapsuleButton(
            title: loc.s("prefs.voice.history.open"),
            symbol: "waveform.badge.magnifyingglass",
            style: .secondary,
            target: self,
            action: #selector(openDictationHistoryFromPreferences)
        )
        openHistoryButton.controlSize = .small

        let buttonRow = NSStackView(views: [openHistoryButton])
        buttonRow.orientation = .horizontal
        buttonRow.alignment = .centerY
        buttonRow.translatesAutoresizingMaskIntoConstraints = false

        stackInCard(card, views: [audioRow, transcriptRow, diskCapRow, hint, buttonRow])
        return card
    }

    func reloadHistoryRetentionControls() {
        let currentAudio = VoicePreferences.audioRetentionSeconds
        let audioPresets = VoicePreferences.AudioRetentionPreset.allCases
        if let index = audioPresets.firstIndex(where: { $0.rawValue == currentAudio }) {
            voiceAudioRetentionPopup.selectItem(at: index)
        } else if let defaultIndex = audioPresets.firstIndex(of: .twentyFourHours) {
            voiceAudioRetentionPopup.selectItem(at: defaultIndex)
        }

        let currentTranscript = VoicePreferences.transcriptRetentionSeconds
        let transcriptPresets = VoicePreferences.TranscriptRetentionPreset.allCases
        if let index = transcriptPresets.firstIndex(where: { $0.rawValue == currentTranscript }) {
            voiceTranscriptRetentionPopup.selectItem(at: index)
        } else if let defaultIndex = transcriptPresets.firstIndex(of: .sevenDays) {
            voiceTranscriptRetentionPopup.selectItem(at: defaultIndex)
        }

        let currentCap = VoicePreferences.historyMaxDiskBytes
        let capPresets = VoicePreferences.HistoryDiskCapPreset.allCases
        if let index = capPresets.firstIndex(where: { $0.rawValue == currentCap }) {
            voiceHistoryDiskCapPopup.selectItem(at: index)
        } else if let defaultIndex = capPresets.firstIndex(of: .mb250) {
            voiceHistoryDiskCapPopup.selectItem(at: defaultIndex)
        }
    }

    @objc private func voiceAudioRetentionChanged(_ sender: NSPopUpButton) {
        guard let value = sender.selectedItem?.representedObject as? NSNumber else { return }
        VoicePreferences.audioRetentionSeconds = value.doubleValue
    }

    @objc private func voiceTranscriptRetentionChanged(_ sender: NSPopUpButton) {
        guard let value = sender.selectedItem?.representedObject as? NSNumber else { return }
        VoicePreferences.transcriptRetentionSeconds = value.doubleValue
    }

    @objc private func voiceHistoryDiskCapChanged(_ sender: NSPopUpButton) {
        guard let value = sender.selectedItem?.representedObject as? NSNumber else { return }
        VoicePreferences.historyMaxDiskBytes = value.int64Value
    }

    @MainActor
    @objc private func openDictationHistoryFromPreferences() {
        DictationHistoryWindowController.show()
    }
}
