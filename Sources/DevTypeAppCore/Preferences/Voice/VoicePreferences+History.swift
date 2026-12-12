import AppKit
import Carbon
import ExpanderEngine

// MARK: - Dictation History card

extension VoicePreferencesViewController {

    func makeVoiceHistoryCard() -> GlassCardView {
        let card = makeCard(title: loc.s("prefs.voice.history.card"), symbol: "clock")

        let hint = DevTypeTheme.makeLabel(
            loc.s("prefs.voice.history.hint"),
            style: .micro,
            color: DevTypeTheme.textTertiary,
            wrapping: true
        )
        hint.translatesAutoresizingMaskIntoConstraints = false

        voiceHistoryRetentionPopup.translatesAutoresizingMaskIntoConstraints = false
        voiceHistoryRetentionPopup.removeAllItems()
        for retention in VoicePreferences.HistoryRetention.allCases {
            voiceHistoryRetentionPopup.addItem(withTitle: loc.s(retention.localizationKey))
            voiceHistoryRetentionPopup.lastItem?.representedObject = retention.rawValue
        }
        voiceHistoryRetentionPopup.target = self
        voiceHistoryRetentionPopup.action = #selector(voiceHistoryRetentionChanged(_:))
        voiceHistoryRetentionPopup.setAccessibilityLabel(loc.s("prefs.voice.historyRetention"))

        let retentionRow = makeLabeledControlRow(
            title: loc.s("prefs.voice.historyRetention"),
            control: voiceHistoryRetentionPopup,
            font: DevTypeTheme.font(.footnote, .semibold)
        )

        let shortcutRecorder = ShortcutRecorderView(
            shortcut: HotkeyPreferences.dictationHistoryShortcut,
            accessibilityLabel: loc.s("prefs.voice.history.shortcut")
        )
        shortcutRecorder.onChange = { [weak self] shortcut in
            self?.applyDictationHistoryShortcut(shortcut)
        }
        voiceHistoryShortcutRecorder = shortcutRecorder

        let clearShortcutButton = CapsuleButton(
            title: loc.s("common.clear"),
            symbol: "xmark.circle",
            style: .secondary,
            target: self,
            action: #selector(clearDictationHistoryShortcut)
        )
        let shortcutControls = NSStackView(views: [shortcutRecorder, clearShortcutButton])
        shortcutControls.orientation = .horizontal
        shortcutControls.spacing = 8
        shortcutControls.translatesAutoresizingMaskIntoConstraints = false

        let shortcutRow = makeLabeledControlRow(
            title: loc.s("prefs.voice.history.shortcut"),
            control: shortcutControls,
            font: DevTypeTheme.font(.footnote, .semibold)
        )

        let openButton = CapsuleButton(
            title: loc.s("prefs.voice.history.open"),
            symbol: "clock",
            style: .secondary,
            target: self,
            action: #selector(openDictationHistoryFromPreferences)
        )
        let clearHistoryButton = CapsuleButton(
            title: loc.s("voice.history.clearAll"),
            symbol: "trash",
            style: .destructive,
            target: self,
            action: #selector(clearDictationHistoryFromPreferences)
        )
        let actionsRow = NSStackView(views: [openButton, clearHistoryButton])
        actionsRow.orientation = .horizontal
        actionsRow.spacing = 8
        actionsRow.translatesAutoresizingMaskIntoConstraints = false

        stackInCard(card, views: [hint, retentionRow, shortcutRow, actionsRow])
        return card
    }

    @objc private func voiceHistoryRetentionChanged(_ sender: NSPopUpButton) {
        guard let raw = sender.selectedItem?.representedObject as? String,
              let retention = VoicePreferences.HistoryRetention(rawValue: raw) else { return }
        VoicePreferences.historyRetention = retention
        DispatchQueue.global(qos: .utility).async {
            _ = VoiceRecoveryService.shared.prune(
                olderThan: retention.maxAge,
                keepingAtMost: VoiceRecoveryService.defaultHistoryRetentionLimit
            )
            DispatchQueue.main.async {
                NotificationCenter.default.post(name: .devTypeVoiceHistoryDidChange, object: nil)
            }
        }
    }

    private func applyDictationHistoryShortcut(_ shortcut: DevTypeShortcut?) {
        guard let manager = hotkeyManager else {
            HotkeyPreferences.dictationHistoryShortcut = shortcut
            NotificationCenter.default.post(name: .devTypePreferencesChanged, object: nil)
            reload()
            return
        }
        let status = manager.applyDictationHistoryShortcut(shortcut)
        if status != noErr, let shortcut {
            DevTypeAlert.warn(
                title: loc.s("prefs.hotkeys.failed.title"),
                message: loc.s("prefs.hotkeys.failed.message", shortcut.displayString, Int(status)),
                window: view.window
            )
        }
        reload()
    }

    @objc private func clearDictationHistoryShortcut() {
        applyDictationHistoryShortcut(nil)
    }

    @MainActor
    @objc private func openDictationHistoryFromPreferences() {
        DictationHistoryWindowController.show()
    }

    @objc private func clearDictationHistoryFromPreferences() {
        DevTypeAlert.confirm(
            title: loc.s("voice.history.clearAll.confirm.title"),
            message: loc.s("voice.history.clearAll.confirm.message"),
            confirmTitle: loc.s("voice.history.clearAll"),
            cancelTitle: loc.s("common.cancel"),
            destructive: true,
            style: .warning,
            window: view.window
        ) { [weak self] in
            let result = VoiceRecoveryService.shared.clearAllHistory()
            DictationHistoryActivityCleanup.removeAllVoiceRecoveryActivityEvents()
            NotificationCenter.default.post(name: .devTypeVoiceHistoryDidChange, object: nil)
            if result.failed > 0, let self {
                DevTypeAlert.warn(
                    title: self.loc.s("voice.history.clearAll.failed.title"),
                    message: self.loc.s("voice.history.clearAll.failed.message"),
                    window: self.view.window
                )
            }
        }
    }
}
