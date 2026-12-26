import AppKit
import Carbon
import ExpanderEngine

// MARK: - Hotkeys (§4.2 / §4.3)

/// The inline-search shortcut and hotkey macros.
final class HotkeysPreferencesViewController: PreferencesPaneViewController {

    weak var hotkeyManager: HotkeyManager?
    /// Shows the Voice tab, which owns the dictation shortcut.
    var onOpenVoiceTab: (() -> Void)?
    private let voiceShortcutPill = PillBadgeView(text: "", tint: DevTypeTheme.accent)
    private var changeVoiceShortcutButton: CapsuleButton?
    private var inlineRecorder: ShortcutRecorderView?
    private var speakSelectionRecorder: ShortcutRecorderView?
    private(set) var pauseResumeSpeechRecorder: ShortcutRecorderView?
    private(set) var clearPauseResumeSpeechButton: CapsuleButton?
    private(set) var toggleExpansionRecorder: ShortcutRecorderView?
    private(set) var clearToggleExpansionButton: CapsuleButton?
    private(set) var toggleMuteFrontmostRecorder: ShortcutRecorderView?
    private(set) var clearToggleMuteFrontmostButton: CapsuleButton?
    private(set) var newSnippetFromSelectionRecorder: ShortcutRecorderView?
    private(set) var clearNewSnippetFromSelectionButton: CapsuleButton?
    private(set) var newSnippetFromClipboardRecorder: ShortcutRecorderView?
    private(set) var clearNewSnippetFromClipboardButton: CapsuleButton?
    private(set) var editLastExpandedSnippetRecorder: ShortcutRecorderView?
    private(set) var clearEditLastExpandedSnippetButton: CapsuleButton?
    private(set) var cancelActiveTaskRecorder: ShortcutRecorderView?
    private(set) var clearCancelActiveTaskButton: CapsuleButton?
    private(set) var focusActivityHUDRecorder: ShortcutRecorderView?
    private(set) var clearFocusActivityHUDButton: CapsuleButton?
    private let hotkeyWarningLabel = DevTypeTheme.makeLabel(
        "",
        style: .micro, weight: .medium,
        color: DevTypeTheme.statusOrange,
        wrapping: true
    )
    private let macroTable = NSTableView()
    private let macroEmptyLabel = DevTypeTheme.makeLabel(
        "",
        style: .caption,
        color: DevTypeTheme.textTertiary
    )
    private var macros: [HotkeyMacroAction] = []
    private var cachedGroups: [SnippetGroup] = []
    private var macroRecorder: ShortcutRecorderView?
    let macroKindPopup = DevTypeTheme.makePopUpButton()
    let macroArgumentField = NSTextField()
    let macroAITargetPopup = DevTypeTheme.makePopUpButton()
    private var macroEditorRow: AdaptiveFlowRow?

    var macroEditorRowForTesting: AdaptiveFlowRow? { macroEditorRow }

    override func build(into stack: NSStackView) {
        let searchCard = makeCard(title: loc.s("prefs.hotkeys.inlineSearch"), symbol: "magnifyingglass")
        let hint = DevTypeTheme.makeLabel(
            loc.s("prefs.hotkeys.inlineSearch.hint"),
            style: .micro,
            color: DevTypeTheme.textTertiary,
            wrapping: true
        )
        hint.translatesAutoresizingMaskIntoConstraints = false

        let recorder = ShortcutRecorderView(
            shortcut: HotkeyPreferences.inlineSearchShortcut,
            accessibilityLabel: loc.s("prefs.hotkeys.inlineSearch")
        )
        recorder.onChange = { [weak self] shortcut in
            self?.applyInlineShortcut(shortcut)
        }
        inlineRecorder = recorder

        let resetButton = CapsuleButton(
            title: loc.s("prefs.hotkeys.reset"),
            symbol: "arrow.counterclockwise",
            style: .secondary,
            target: self,
            action: #selector(resetInlineShortcut)
        )
        resetButton.setAccessibilityLabel(loc.s("ax.hotkeys.reset", loc.s("prefs.hotkeys.inlineSearch")))
        let recorderRow = NSStackView(views: [recorder, resetButton])
        recorderRow.orientation = .horizontal
        recorderRow.spacing = 10
        recorderRow.translatesAutoresizingMaskIntoConstraints = false

        hotkeyWarningLabel.translatesAutoresizingMaskIntoConstraints = false
        stackInCard(searchCard, views: [hint, recorderRow, hotkeyWarningLabel])

        let speakCard = makeCard(title: loc.s("prefs.hotkeys.speakSelection"), symbol: "speaker.wave.2")
        let speakHint = DevTypeTheme.makeLabel(
            loc.s("prefs.hotkeys.speakSelection.hint"),
            style: .micro,
            color: DevTypeTheme.textTertiary,
            wrapping: true
        )
        speakHint.translatesAutoresizingMaskIntoConstraints = false

        let speakRecorder = ShortcutRecorderView(
            shortcut: HotkeyPreferences.speakSelectionShortcut,
            accessibilityLabel: loc.s("prefs.hotkeys.speakSelection")
        )
        speakRecorder.onChange = { [weak self] shortcut in
            self?.applySpeakSelectionShortcut(shortcut)
        }
        speakSelectionRecorder = speakRecorder

        let resetSpeakButton = CapsuleButton(
            title: loc.s("prefs.hotkeys.reset"),
            symbol: "arrow.counterclockwise",
            style: .secondary,
            target: self,
            action: #selector(resetSpeakSelectionShortcut)
        )
        resetSpeakButton.setAccessibilityLabel(loc.s("ax.hotkeys.reset", loc.s("prefs.hotkeys.speakSelection")))
        let speakRecorderRow = NSStackView(views: [speakRecorder, resetSpeakButton])
        speakRecorderRow.orientation = .horizontal
        speakRecorderRow.spacing = 10
        speakRecorderRow.translatesAutoresizingMaskIntoConstraints = false

        stackInCard(speakCard, views: [speakHint, speakRecorderRow])

        let pauseCard = makeCard(title: loc.s("prefs.hotkeys.pauseResumeSpeech"), symbol: "pause.circle")
        let pauseHint = DevTypeTheme.makeLabel(
            loc.s("prefs.hotkeys.pauseResumeSpeech.hint"),
            style: .micro,
            color: DevTypeTheme.textTertiary,
            wrapping: true
        )
        pauseHint.translatesAutoresizingMaskIntoConstraints = false

        let pauseRecorder = ShortcutRecorderView(
            shortcut: HotkeyPreferences.pauseResumeSpeechShortcut,
            accessibilityLabel: loc.s("prefs.hotkeys.pauseResumeSpeech")
        )
        pauseRecorder.onChange = { [weak self] shortcut in
            self?.applyPauseResumeSpeechShortcut(shortcut)
        }
        pauseResumeSpeechRecorder = pauseRecorder

        let clearPauseButton = CapsuleButton(
            title: loc.s("shortcut.clear"),
            symbol: "xmark",
            style: .secondary,
            target: self,
            action: #selector(resetPauseResumeSpeechShortcut)
        )
        clearPauseButton.setAccessibilityLabel(loc.s("ax.hotkeys.clear", loc.s("prefs.hotkeys.pauseResumeSpeech")))
        clearPauseButton.isEnabled = HotkeyPreferences.pauseResumeSpeechShortcut != nil
        clearPauseResumeSpeechButton = clearPauseButton

        let pauseRecorderRow = NSStackView(views: [pauseRecorder, clearPauseButton])
        pauseRecorderRow.orientation = .horizontal
        pauseRecorderRow.spacing = 10
        pauseRecorderRow.translatesAutoresizingMaskIntoConstraints = false

        stackInCard(pauseCard, views: [pauseHint, pauseRecorderRow])

        let toggleExpansionCard = makeCard(
            title: loc.s("prefs.hotkeys.toggleExpansion"),
            symbol: "pause.circle"
        )
        let toggleExpansionHint = DevTypeTheme.makeLabel(
            loc.s("prefs.hotkeys.toggleExpansion.hint"),
            style: .micro,
            color: DevTypeTheme.textTertiary,
            wrapping: true
        )
        toggleExpansionHint.translatesAutoresizingMaskIntoConstraints = false

        let expansionRecorder = ShortcutRecorderView(
            shortcut: HotkeyPreferences.toggleExpansionShortcut,
            accessibilityLabel: loc.s("prefs.hotkeys.toggleExpansion")
        )
        expansionRecorder.onChange = { [weak self] shortcut in
            self?.applyToggleExpansionShortcut(shortcut)
        }
        toggleExpansionRecorder = expansionRecorder

        let clearExpansionButton = CapsuleButton(
            title: loc.s("shortcut.clear"),
            symbol: "xmark",
            style: .secondary,
            target: self,
            action: #selector(resetToggleExpansionShortcut)
        )
        clearExpansionButton.setAccessibilityLabel(loc.s("ax.hotkeys.clear", loc.s("prefs.hotkeys.toggleExpansion")))
        clearExpansionButton.isEnabled = HotkeyPreferences.toggleExpansionShortcut != nil
        clearToggleExpansionButton = clearExpansionButton

        let expansionRecorderRow = NSStackView(views: [expansionRecorder, clearExpansionButton])
        expansionRecorderRow.orientation = .horizontal
        expansionRecorderRow.spacing = 10
        expansionRecorderRow.translatesAutoresizingMaskIntoConstraints = false

        stackInCard(toggleExpansionCard, views: [toggleExpansionHint, expansionRecorderRow])

        let toggleMuteCard = makeCard(
            title: loc.s("prefs.hotkeys.toggleMuteFrontmostApp"),
            symbol: "speaker.slash"
        )
        let toggleMuteHint = DevTypeTheme.makeLabel(
            loc.s("prefs.hotkeys.toggleMuteFrontmostApp.hint"),
            style: .micro,
            color: DevTypeTheme.textTertiary,
            wrapping: true
        )
        toggleMuteHint.translatesAutoresizingMaskIntoConstraints = false

        let muteRecorder = ShortcutRecorderView(
            shortcut: HotkeyPreferences.toggleMuteFrontmostAppShortcut,
            accessibilityLabel: loc.s("prefs.hotkeys.toggleMuteFrontmostApp")
        )
        muteRecorder.onChange = { [weak self] shortcut in
            self?.applyToggleMuteFrontmostAppShortcut(shortcut)
        }
        toggleMuteFrontmostRecorder = muteRecorder

        let clearMuteButton = CapsuleButton(
            title: loc.s("shortcut.clear"),
            symbol: "xmark",
            style: .secondary,
            target: self,
            action: #selector(resetToggleMuteFrontmostAppShortcut)
        )
        clearMuteButton.setAccessibilityLabel(loc.s("ax.hotkeys.clear", loc.s("prefs.hotkeys.toggleMuteFrontmostApp")))
        clearMuteButton.isEnabled = HotkeyPreferences.toggleMuteFrontmostAppShortcut != nil
        clearToggleMuteFrontmostButton = clearMuteButton

        let muteRecorderRow = NSStackView(views: [muteRecorder, clearMuteButton])
        muteRecorderRow.orientation = .horizontal
        muteRecorderRow.spacing = 10
        muteRecorderRow.translatesAutoresizingMaskIntoConstraints = false

        stackInCard(toggleMuteCard, views: [toggleMuteHint, muteRecorderRow])

        let selectionCaptureCard = makeCard(
            title: loc.s("prefs.hotkeys.newSnippetFromSelection"),
            symbol: "text.badge.plus"
        )
        let selectionCaptureHint = DevTypeTheme.makeLabel(
            loc.s("prefs.hotkeys.newSnippetFromSelection.hint"),
            style: .micro,
            color: DevTypeTheme.textTertiary,
            wrapping: true
        )
        selectionCaptureHint.translatesAutoresizingMaskIntoConstraints = false

        let selectionRecorder = ShortcutRecorderView(
            shortcut: HotkeyPreferences.newSnippetFromSelectionShortcut,
            accessibilityLabel: loc.s("prefs.hotkeys.newSnippetFromSelection")
        )
        selectionRecorder.onChange = { [weak self] shortcut in
            self?.applyNewSnippetFromSelectionShortcut(shortcut)
        }
        newSnippetFromSelectionRecorder = selectionRecorder

        let clearSelectionButton = CapsuleButton(
            title: loc.s("shortcut.clear"),
            symbol: "xmark",
            style: .secondary,
            target: self,
            action: #selector(resetNewSnippetFromSelectionShortcut)
        )
        clearSelectionButton.setAccessibilityLabel(loc.s("ax.hotkeys.clear", loc.s("prefs.hotkeys.newSnippetFromSelection")))
        clearSelectionButton.isEnabled = HotkeyPreferences.newSnippetFromSelectionShortcut != nil
        clearNewSnippetFromSelectionButton = clearSelectionButton

        let selectionRecorderRow = NSStackView(views: [selectionRecorder, clearSelectionButton])
        selectionRecorderRow.orientation = .horizontal
        selectionRecorderRow.spacing = 10
        selectionRecorderRow.translatesAutoresizingMaskIntoConstraints = false

        stackInCard(selectionCaptureCard, views: [selectionCaptureHint, selectionRecorderRow])

        let clipboardCaptureCard = makeCard(
            title: loc.s("prefs.hotkeys.newSnippetFromClipboard"),
            symbol: "doc.on.clipboard"
        )
        let clipboardCaptureHint = DevTypeTheme.makeLabel(
            loc.s("prefs.hotkeys.newSnippetFromClipboard.hint"),
            style: .micro,
            color: DevTypeTheme.textTertiary,
            wrapping: true
        )
        clipboardCaptureHint.translatesAutoresizingMaskIntoConstraints = false

        let clipboardRecorder = ShortcutRecorderView(
            shortcut: HotkeyPreferences.newSnippetFromClipboardShortcut,
            accessibilityLabel: loc.s("prefs.hotkeys.newSnippetFromClipboard")
        )
        clipboardRecorder.onChange = { [weak self] shortcut in
            self?.applyNewSnippetFromClipboardShortcut(shortcut)
        }
        newSnippetFromClipboardRecorder = clipboardRecorder

        let clearClipboardButton = CapsuleButton(
            title: loc.s("shortcut.clear"),
            symbol: "xmark",
            style: .secondary,
            target: self,
            action: #selector(resetNewSnippetFromClipboardShortcut)
        )
        clearClipboardButton.setAccessibilityLabel(loc.s("ax.hotkeys.clear", loc.s("prefs.hotkeys.newSnippetFromClipboard")))
        clearClipboardButton.isEnabled = HotkeyPreferences.newSnippetFromClipboardShortcut != nil
        clearNewSnippetFromClipboardButton = clearClipboardButton

        let clipboardRecorderRow = NSStackView(views: [clipboardRecorder, clearClipboardButton])
        clipboardRecorderRow.orientation = .horizontal
        clipboardRecorderRow.spacing = 10
        clipboardRecorderRow.translatesAutoresizingMaskIntoConstraints = false

        stackInCard(clipboardCaptureCard, views: [clipboardCaptureHint, clipboardRecorderRow])

        let editLastCard = makeCard(
            title: loc.s("prefs.hotkeys.editLastExpandedSnippet"),
            symbol: "pencil.line"
        )
        let editLastHint = DevTypeTheme.makeLabel(
            loc.s("prefs.hotkeys.editLastExpandedSnippet.hint"),
            style: .micro,
            color: DevTypeTheme.textTertiary,
            wrapping: true
        )
        editLastHint.translatesAutoresizingMaskIntoConstraints = false

        let editLastRecorder = ShortcutRecorderView(
            shortcut: HotkeyPreferences.editLastExpandedSnippetShortcut,
            accessibilityLabel: loc.s("prefs.hotkeys.editLastExpandedSnippet")
        )
        editLastRecorder.onChange = { [weak self] shortcut in
            self?.applyEditLastExpandedSnippetShortcut(shortcut)
        }
        editLastExpandedSnippetRecorder = editLastRecorder

        let clearEditLastButton = CapsuleButton(
            title: loc.s("shortcut.clear"),
            symbol: "xmark",
            style: .secondary,
            target: self,
            action: #selector(resetEditLastExpandedSnippetShortcut)
        )
        clearEditLastButton.setAccessibilityLabel(loc.s("ax.hotkeys.clear", loc.s("prefs.hotkeys.editLastExpandedSnippet")))
        clearEditLastButton.isEnabled = HotkeyPreferences.editLastExpandedSnippetShortcut != nil
        clearEditLastExpandedSnippetButton = clearEditLastButton

        let editLastRecorderRow = NSStackView(views: [editLastRecorder, clearEditLastButton])
        editLastRecorderRow.orientation = .horizontal
        editLastRecorderRow.spacing = 10
        editLastRecorderRow.translatesAutoresizingMaskIntoConstraints = false

        stackInCard(editLastCard, views: [editLastHint, editLastRecorderRow])

        let cancelTaskCard = makeCard(
            title: loc.s("prefs.hotkeys.cancelActiveTask"),
            symbol: "xmark.circle"
        )
        let cancelTaskHint = DevTypeTheme.makeLabel(
            loc.s("prefs.hotkeys.cancelActiveTask.hint"),
            style: .micro,
            color: DevTypeTheme.textTertiary,
            wrapping: true
        )
        cancelTaskHint.translatesAutoresizingMaskIntoConstraints = false

        let cancelRecorder = ShortcutRecorderView(
            shortcut: HotkeyPreferences.cancelActiveTaskShortcut,
            accessibilityLabel: loc.s("prefs.hotkeys.cancelActiveTask")
        )
        cancelRecorder.onChange = { [weak self] shortcut in
            self?.applyCancelActiveTaskShortcut(shortcut)
        }
        cancelActiveTaskRecorder = cancelRecorder

        let clearCancelButton = CapsuleButton(
            title: loc.s("shortcut.clear"),
            symbol: "xmark",
            style: .secondary,
            target: self,
            action: #selector(resetCancelActiveTaskShortcut)
        )
        clearCancelButton.setAccessibilityLabel(loc.s("ax.hotkeys.clear", loc.s("prefs.hotkeys.cancelActiveTask")))
        clearCancelButton.isEnabled = HotkeyPreferences.cancelActiveTaskShortcut != nil
        clearCancelActiveTaskButton = clearCancelButton

        let cancelRecorderRow = NSStackView(views: [cancelRecorder, clearCancelButton])
        cancelRecorderRow.orientation = .horizontal
        cancelRecorderRow.spacing = 10
        cancelRecorderRow.translatesAutoresizingMaskIntoConstraints = false

        stackInCard(cancelTaskCard, views: [cancelTaskHint, cancelRecorderRow])

        let focusActivityHUDCard = makeCard(
            title: loc.s("prefs.hotkeys.focusActivityHUD"),
            symbol: "keyboard"
        )
        let focusActivityHUDHint = DevTypeTheme.makeLabel(
            loc.s("prefs.hotkeys.focusActivityHUD.hint"),
            style: .micro,
            color: DevTypeTheme.textTertiary,
            wrapping: true
        )
        focusActivityHUDHint.translatesAutoresizingMaskIntoConstraints = false

        let focusHUDRecorder = ShortcutRecorderView(
            shortcut: HotkeyPreferences.focusActivityHUDShortcut,
            accessibilityLabel: loc.s("prefs.hotkeys.focusActivityHUD")
        )
        focusHUDRecorder.onChange = { [weak self] shortcut in
            self?.applyFocusActivityHUDShortcut(shortcut)
        }
        focusActivityHUDRecorder = focusHUDRecorder

        let clearFocusHUDButton = CapsuleButton(
            title: loc.s("shortcut.clear"),
            symbol: "xmark",
            style: .secondary,
            target: self,
            action: #selector(resetFocusActivityHUDShortcut)
        )
        clearFocusHUDButton.setAccessibilityLabel(loc.s("ax.hotkeys.clear", loc.s("prefs.hotkeys.focusActivityHUD")))
        clearFocusHUDButton.isEnabled = HotkeyPreferences.focusActivityHUDShortcut != nil
        clearFocusActivityHUDButton = clearFocusHUDButton

        let focusHUDRecorderRow = NSStackView(views: [focusHUDRecorder, clearFocusHUDButton])
        focusHUDRecorderRow.orientation = .horizontal
        focusHUDRecorderRow.spacing = 10
        focusHUDRecorderRow.translatesAutoresizingMaskIntoConstraints = false

        stackInCard(focusActivityHUDCard, views: [focusActivityHUDHint, focusHUDRecorderRow])

        // Read-only: the Voice tab's recorder also accepts a single modifier key, which the
        // recorders here do not, so the shortcut is shown but not edited in two places.
        let voiceCard = makeCard(title: loc.s("prefs.hotkeys.voiceDictation"), symbol: "waveform.and.mic")
        let voiceHint = DevTypeTheme.makeLabel(
            loc.s("prefs.hotkeys.voiceDictation.hint"),
            style: .micro,
            color: DevTypeTheme.textTertiary,
            wrapping: true
        )
        voiceHint.translatesAutoresizingMaskIntoConstraints = false
        let changeVoiceButton = CapsuleButton(
            title: loc.s("prefs.hotkeys.voiceDictation.change"),
            symbol: "arrow.right.circle",
            style: .secondary,
            target: self,
            action: #selector(openVoiceTab)
        )
        changeVoiceShortcutButton = changeVoiceButton
        let voiceShortcutRow = NSStackView(views: [voiceShortcutPill, changeVoiceButton])
        voiceShortcutRow.orientation = .horizontal
        voiceShortcutRow.spacing = 10
        voiceShortcutRow.translatesAutoresizingMaskIntoConstraints = false
        stackInCard(voiceCard, views: [voiceHint, voiceShortcutRow])

        // §4.3: the macro list that had no UI.
        let macroCard = makeCard(title: loc.s("prefs.hotkeys.macros"), symbol: "text.insert")
        let macroHint = DevTypeTheme.makeLabel(
            loc.s("prefs.hotkeys.macros.hint"),
            style: .micro,
            color: DevTypeTheme.textTertiary,
            wrapping: true
        )
        macroHint.translatesAutoresizingMaskIntoConstraints = false

        let macroArea = makeTableArea(
            table: macroTable,
            accessibilityLabel: loc.s("prefs.hotkeys.macros"),
            columnIdentifier: "macro",
            emptyLabel: macroEmptyLabel,
            rowHeight: 24
        )

        let newRecorder = ShortcutRecorderView(
            shortcut: nil,
            accessibilityLabel: loc.s("prefs.hotkeys.macros.shortcut")
        )
        macroRecorder = newRecorder

        macroKindPopup.translatesAutoresizingMaskIntoConstraints = false
        macroKindPopup.removeAllItems()
        macroKindPopup.addItem(withTitle: loc.s("prefs.hotkeys.macros.kind.insertText"))
        macroKindPopup.lastItem?.representedObject = HotkeyMacroAction.Kind.insertText.rawValue
        macroKindPopup.addItem(withTitle: loc.s("prefs.hotkeys.macros.kind.openURL"))
        macroKindPopup.lastItem?.representedObject = HotkeyMacroAction.Kind.openURL.rawValue
        macroKindPopup.addItem(withTitle: loc.s("prefs.hotkeys.macros.kind.aiTransform"))
        macroKindPopup.lastItem?.representedObject = HotkeyMacroAction.Kind.aiTransform.rawValue
        macroKindPopup.target = self
        macroKindPopup.action = #selector(macroKindChanged)
        macroKindPopup.setAccessibilityLabel(loc.s("prefs.hotkeys.macros.kind"))

        macroArgumentField.translatesAutoresizingMaskIntoConstraints = false
        macroArgumentField.placeholderString = loc.s("prefs.hotkeys.macros.argument")
        macroArgumentField.dtBindFont(style: .footnote)
        macroArgumentField.setAccessibilityLabel(loc.s("prefs.hotkeys.macros.argument"))
        macroArgumentField.widthAnchor.constraint(greaterThanOrEqualToConstant: 180).isActive = true

        macroAITargetPopup.translatesAutoresizingMaskIntoConstraints = false
        macroAITargetPopup.setAccessibilityLabel(loc.s("prefs.hotkeys.macros.aiTarget"))
        macroAITargetPopup.widthAnchor.constraint(greaterThanOrEqualToConstant: 180).isActive = true
        macroAITargetPopup.isHidden = true

        let editorRow = AdaptiveFlowRow(
            views: [newRecorder, macroKindPopup, macroArgumentField, macroAITargetPopup],
            horizontalSpacing: 8,
            rowSpacing: 8
        )
        macroEditorRow = editorRow

        let addMacroButton = CapsuleButton(
            title: loc.s("prefs.hotkeys.macros.add"),
            symbol: "plus",
            style: .primary,
            target: self,
            action: #selector(addMacro)
        )
        let removeMacroButton = CapsuleButton(
            title: loc.s("common.remove"),
            symbol: "trash",
            style: .destructive,
            target: self,
            action: #selector(removeMacro)
        )
        bindRemovalButton(removeMacroButton, to: macroTable)
        let macroButtons = NSStackView(views: [addMacroButton, removeMacroButton])
        macroButtons.orientation = .horizontal
        macroButtons.spacing = 8
        macroButtons.translatesAutoresizingMaskIntoConstraints = false

        stackInCard(macroCard, views: [macroHint, macroArea, editorRow, macroButtons])

        stack.addArrangedSubview(searchCard)
        stack.addArrangedSubview(speakCard)
        stack.addArrangedSubview(pauseCard)
        stack.addArrangedSubview(toggleExpansionCard)
        stack.addArrangedSubview(toggleMuteCard)
        stack.addArrangedSubview(selectionCaptureCard)
        stack.addArrangedSubview(clipboardCaptureCard)
        stack.addArrangedSubview(editLastCard)
        stack.addArrangedSubview(cancelTaskCard)
        stack.addArrangedSubview(focusActivityHUDCard)
        stack.addArrangedSubview(voiceCard)
        stack.addArrangedSubview(macroCard)
        pinWidth(
            of: [
                searchCard,
                speakCard,
                pauseCard,
                toggleExpansionCard,
                toggleMuteCard,
                selectionCaptureCard,
                clipboardCaptureCard,
                editLastCard,
                cancelTaskCard,
                focusActivityHUDCard,
                voiceCard,
                macroCard
            ],
            to: stack
        )
    }

    override func didSelect() {
        refreshVoiceShortcut()
    }

    private func refreshVoiceShortcut() {
        let shortcut = HotkeyPreferences.voiceShortcut
        let text = shortcut?.keyCaps.joined(separator: " ") ?? loc.s("shortcut.none")
        voiceShortcutPill.update(
            text: text,
            tint: shortcut == nil ? DevTypeTheme.textTertiary : DevTypeTheme.accent
        )
        let current = loc.s("ax.hotkeys.voiceDictation.current", shortcut?.displayString ?? text)
        changeVoiceShortcutButton?.setAccessibilityLabel(
            "\(loc.s("prefs.hotkeys.voiceDictation.change")) \(current)"
        )
    }

    @objc private func openVoiceTab() {
        onOpenVoiceTab?()
    }

    var voiceShortcutPillForTesting: PillBadgeView { voiceShortcutPill }
    var changeVoiceShortcutButtonForTesting: CapsuleButton? { changeVoiceShortcutButton }

    override func reload() {
        refreshVoiceShortcut()
        let shortcut = HotkeyPreferences.inlineSearchShortcut
        inlineRecorder?.setShortcut(shortcut)
        speakSelectionRecorder?.setShortcut(HotkeyPreferences.speakSelectionShortcut)
        let pauseShortcut = HotkeyPreferences.pauseResumeSpeechShortcut
        pauseResumeSpeechRecorder?.setShortcut(pauseShortcut)
        clearPauseResumeSpeechButton?.isEnabled = pauseShortcut != nil
        let expansionShortcut = HotkeyPreferences.toggleExpansionShortcut
        toggleExpansionRecorder?.setShortcut(expansionShortcut)
        clearToggleExpansionButton?.isEnabled = expansionShortcut != nil
        let muteShortcut = HotkeyPreferences.toggleMuteFrontmostAppShortcut
        toggleMuteFrontmostRecorder?.setShortcut(muteShortcut)
        clearToggleMuteFrontmostButton?.isEnabled = muteShortcut != nil
        let selectionCaptureShortcut = HotkeyPreferences.newSnippetFromSelectionShortcut
        newSnippetFromSelectionRecorder?.setShortcut(selectionCaptureShortcut)
        clearNewSnippetFromSelectionButton?.isEnabled = selectionCaptureShortcut != nil
        let clipboardCaptureShortcut = HotkeyPreferences.newSnippetFromClipboardShortcut
        newSnippetFromClipboardRecorder?.setShortcut(clipboardCaptureShortcut)
        clearNewSnippetFromClipboardButton?.isEnabled = clipboardCaptureShortcut != nil
        let editLastShortcut = HotkeyPreferences.editLastExpandedSnippetShortcut
        editLastExpandedSnippetRecorder?.setShortcut(editLastShortcut)
        clearEditLastExpandedSnippetButton?.isEnabled = editLastShortcut != nil
        let cancelTaskShortcut = HotkeyPreferences.cancelActiveTaskShortcut
        cancelActiveTaskRecorder?.setShortcut(cancelTaskShortcut)
        clearCancelActiveTaskButton?.isEnabled = cancelTaskShortcut != nil
        let focusActivityHUDShortcut = HotkeyPreferences.focusActivityHUDShortcut
        focusActivityHUDRecorder?.setShortcut(focusActivityHUDShortcut)
        clearFocusActivityHUDButton?.isEnabled = focusActivityHUDShortcut != nil
        let isDefaultInline = shortcut?.isDefaultInlineSearch == true
        hotkeyWarningLabel.stringValue = isDefaultInline
            ? loc.s("prefs.hotkeys.conflictWarning")
            : ""
        hotkeyWarningLabel.isHidden = !isDefaultInline
        cachedGroups = store.loadGroups()
        reloadAITargetPopup(groups: cachedGroups)
        updateMacroArgumentControlVisibility()
        macros = hotkeyManager?.macros ?? HotkeyManager.loadMacros()
        macroTable.reloadData()
        macroEmptyLabel.stringValue = macros.isEmpty ? loc.s("prefs.hotkeys.macros.empty") : ""
        macroEmptyLabel.isHidden = !macros.isEmpty
        refreshRemovalButton(for: macroTable)
    }

    @objc private func macroKindChanged() {
        updateMacroArgumentControlVisibility()
    }

    func updateMacroArgumentControlVisibility() {
        let isAI = selectedMacroKind == .aiTransform
        macroArgumentField.isHidden = isAI
        macroAITargetPopup.isHidden = !isAI
        macroEditorRow?.invalidateLayout()
    }

    private var selectedMacroKind: HotkeyMacroAction.Kind {
        let rawKind = macroKindPopup.selectedItem?.representedObject as? String
        return HotkeyMacroAction.Kind(rawValue: rawKind ?? "") ?? .insertText
    }

    /// Populates `macroAITargetPopup` with built-in AI transforms and enabled, non-secret saved
    /// AI snippets. Secret snippets are excluded unconditionally by `AICommandRegistry`.
    func reloadAITargetPopup(groups: [SnippetGroup]) {
        let previousSelection = macroAITargetPopup.selectedItem?.representedObject as? String
        macroAITargetPopup.removeAllItems()

        for kind in AITransformKind.builtInPalette {
            macroAITargetPopup.addItem(withTitle: loc.s(kind.localizationKey))
            macroAITargetPopup.lastItem?.representedObject = AITransformHotkeyTarget
                .builtIn(kind)
                .argumentValue
        }

        let savedCommands = AICommandRegistry.savedCommands(in: groups, modelAvailable: true)
        if !savedCommands.isEmpty {
            macroAITargetPopup.menu?.addItem(.separator())
            for snippet in savedCommands {
                let title = loc.s("prefs.hotkeys.macros.ai.savedItem", snippet.displayTitle)
                let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
                item.representedObject = AITransformHotkeyTarget
                    .snippet(snippet.id)
                    .argumentValue
                macroAITargetPopup.menu?.addItem(item)
            }
        }

        if let previousSelection,
           let match = macroAITargetPopup.itemArray.first(where: {
               ($0.representedObject as? String) == previousSelection
           }) {
            macroAITargetPopup.select(match)
        } else if macroAITargetPopup.numberOfItems > 0 {
            macroAITargetPopup.selectItem(at: 0)
        }
    }

    private func applyInlineShortcut(_ shortcut: DevTypeShortcut?) {
        HotkeyBindingApply.apply(shortcut, .inlineSearch, hotkeyManager, loc, view.window, reload)
    }

    @objc private func resetInlineShortcut() {
        HotkeyPreferences.resetInlineSearchShortcut()
        applyInlineShortcut(.inlineSearchDefault)
    }

    private func applySpeakSelectionShortcut(_ shortcut: DevTypeShortcut?) {
        HotkeyBindingApply.apply(shortcut, .speakSelection, hotkeyManager, loc, view.window, reload)
    }

    @objc private func resetSpeakSelectionShortcut() {
        HotkeyPreferences.resetSpeakSelectionShortcut()
        applySpeakSelectionShortcut(.speakSelectionDefault)
    }

    private func applyPauseResumeSpeechShortcut(_ shortcut: DevTypeShortcut?) {
        HotkeyBindingApply.apply(shortcut, .pauseResumeSpeech, hotkeyManager, loc, view.window, reload)
    }

    @objc private func resetPauseResumeSpeechShortcut() {
        applyPauseResumeSpeechShortcut(nil)
    }

    private func applyToggleExpansionShortcut(_ shortcut: DevTypeShortcut?) {
        HotkeyBindingApply.apply(shortcut, .toggleExpansion, hotkeyManager, loc, view.window, reload)
    }

    @objc private func resetToggleExpansionShortcut() {
        applyToggleExpansionShortcut(nil)
    }

    private func applyToggleMuteFrontmostAppShortcut(_ shortcut: DevTypeShortcut?) {
        HotkeyBindingApply.apply(shortcut, .toggleMuteFrontmostApp, hotkeyManager, loc, view.window, reload)
    }

    @objc private func resetToggleMuteFrontmostAppShortcut() {
        applyToggleMuteFrontmostAppShortcut(nil)
    }

    private func applyNewSnippetFromSelectionShortcut(_ shortcut: DevTypeShortcut?) {
        HotkeyBindingApply.apply(shortcut, .newSnippetFromSelection, hotkeyManager, loc, view.window, reload)
    }

    @objc private func resetNewSnippetFromSelectionShortcut() {
        applyNewSnippetFromSelectionShortcut(nil)
    }

    private func applyNewSnippetFromClipboardShortcut(_ shortcut: DevTypeShortcut?) {
        HotkeyBindingApply.apply(shortcut, .newSnippetFromClipboard, hotkeyManager, loc, view.window, reload)
    }

    @objc private func resetNewSnippetFromClipboardShortcut() {
        applyNewSnippetFromClipboardShortcut(nil)
    }

    private func applyEditLastExpandedSnippetShortcut(_ shortcut: DevTypeShortcut?) {
        HotkeyBindingApply.apply(shortcut, .editLastExpandedSnippet, hotkeyManager, loc, view.window, reload)
    }

    @objc private func resetEditLastExpandedSnippetShortcut() {
        applyEditLastExpandedSnippetShortcut(nil)
    }

    private func applyCancelActiveTaskShortcut(_ shortcut: DevTypeShortcut?) {
        HotkeyBindingApply.apply(shortcut, .cancelActiveTask, hotkeyManager, loc, view.window, reload)
    }

    @objc private func resetCancelActiveTaskShortcut() {
        applyCancelActiveTaskShortcut(nil)
    }

    private func applyFocusActivityHUDShortcut(_ shortcut: DevTypeShortcut?) {
        HotkeyBindingApply.apply(shortcut, .focusActivityHUD, hotkeyManager, loc, view.window, reload)
    }

    @objc private func resetFocusActivityHUDShortcut() {
        applyFocusActivityHUDShortcut(nil)
    }

    @objc private func addMacro() {
        guard let shortcut = macroRecorder?.shortcut else {
            DevTypeAlert.warn(
                title: loc.s("prefs.hotkeys.macros.add"),
                message: loc.s("shortcut.needsModifier"),
                window: view.window
            )
            return
        }
        let kind = selectedMacroKind
        let argument: String
        if kind == .aiTransform {
            let selectedTarget = (macroAITargetPopup.selectedItem?.representedObject as? String ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !selectedTarget.isEmpty else {
                DevTypeAlert.warn(
                    title: loc.s("prefs.hotkeys.macros.add"),
                    message: loc.s("prefs.hotkeys.macros.aiTarget"),
                    window: view.window
                )
                return
            }
            argument = selectedTarget
        } else {
            let typed = macroArgumentField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !typed.isEmpty else {
                DevTypeAlert.warn(
                    title: loc.s("prefs.hotkeys.macros.add"),
                    message: loc.s("prefs.hotkeys.macros.argument"),
                    window: view.window
                )
                return
            }
            argument = typed
        }
        macros.append(
            HotkeyMacroAction(
                id: 0,
                keyCode: shortcut.keyCode,
                modifiers: shortcut.carbonModifiers,
                kind: kind,
                argument: argument
            )
        )
        let failures = hotkeyManager?.applyMacros(macros) ?? []
        if hotkeyManager == nil {
            HotkeyPreferences.saveMacros(macros)
            NotificationCenter.default.post(name: .devTypePreferencesChanged, object: nil)
        }
        reportRegistrationFailures(failures)
        macroArgumentField.stringValue = ""
        macroRecorder?.setShortcut(nil)
        reload()
    }

    /// §4.2 parity for macros: a chord owned by another app must not produce a
    /// table row that silently does nothing forever. The app delegate suppresses
    /// its own alert while Preferences is visible, so this is the one channel
    /// that reaches the user here.
    private func reportRegistrationFailures(_ failures: [(label: String, status: OSStatus)]) {
        guard let first = failures.first else { return }
        DevTypeAlert.warn(
            title: loc.s("prefs.hotkeys.failed.title"),
            message: loc.s("prefs.hotkeys.failed.message", first.label, Int(first.status)),
            window: view.window
        )
    }

    @objc private func removeMacro() {
        let row = macroTable.selectedRow
        guard macros.indices.contains(row) else { return }
        macros.remove(at: row)
        hotkeyManager?.applyMacros(macros)
        if hotkeyManager == nil {
            HotkeyPreferences.saveMacros(macros)
            NotificationCenter.default.post(name: .devTypePreferencesChanged, object: nil)
        }
        reload()
    }

    // MARK: Macro list

    override func numberOfRows(in tableView: NSTableView) -> Int {
        tableView === macroTable ? macros.count : 0
    }

    override func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard tableView === macroTable, macros.indices.contains(row) else { return nil }
        let macro = macros[row]
        let shortcut = DevTypeShortcut(keyCode: macro.keyCode, carbonModifiers: macro.modifiers)
        let kindTitle: String
        let detail: String
        var isStale = false
        switch macro.kind {
        case .insertText:
            kindTitle = loc.s("prefs.hotkeys.macros.kind.insertText")
            detail = macro.argument
        case .openURL:
            kindTitle = loc.s("prefs.hotkeys.macros.kind.openURL")
            detail = macro.argument
        case .aiTransform:
            kindTitle = loc.s("prefs.hotkeys.macros.kind.aiTransform")
            switch AICommandRegistry.resolveHotkeyArgument(macro.argument, in: cachedGroups) {
            case .builtIn(let kind):
                detail = loc.s(kind.localizationKey)
            case .snippet(let snippet, _):
                detail = snippet.displayTitle
            case .missingOrDisabledSnippet, .invalidReference:
                detail = loc.s("prefs.hotkeys.macros.ai.stale")
                isStale = true
            }
        }
        let text = "\(shortcut.displayString)  ·  \(kindTitle)  ·  \(detail)"
        let label = makeRowLabel(
            in: tableView,
            column: tableColumn,
            text: text,
            style: .caption2,
            family: .monospaced
        )
        if isStale {
            label.textColor = DevTypeTheme.statusOrange
        }
        return label
    }
}
