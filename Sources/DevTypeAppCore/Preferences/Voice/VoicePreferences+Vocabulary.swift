import AppKit
import ExpanderEngine

// MARK: - Voice shortcut, custom dictionary and voice triggers

extension VoicePreferencesViewController {

    private static let voiceQuickPickKeys: [VoiceModifierKey] = [.fn, .rightOption, .rightCommand]

    func makeVoicePerAppToneCard() -> GlassCardView {
        let card = makeCard(title: loc.s("prefs.voice.perAppTone.card"), symbol: "slider.horizontal.3")
        let hint = DevTypeTheme.makeLabel(
            loc.s("prefs.voice.perAppTone.hint"),
            font: DevTypeTheme.font(10.5),
            color: DevTypeTheme.textTertiary,
            wrapping: true
        )
        hint.translatesAutoresizingMaskIntoConstraints = false

        let tableArea = makeTableArea(
            table: voicePerAppToneTable,
            accessibilityLabel: loc.s("prefs.voice.perAppTone.card"),
            columnIdentifier: "voicePerAppBundleID",
            emptyLabel: voicePerAppToneEmptyLabel,
            height: 110
        )
        configureVoicePerAppToneTable()

        voicePerAppBundleField.translatesAutoresizingMaskIntoConstraints = false
        voicePerAppBundleField.placeholderString = loc.s("prefs.voice.perAppTone.bundlePlaceholder")
        voicePerAppBundleField.font = DevTypeTheme.font(12)
        voicePerAppBundleField.widthAnchor.constraint(greaterThanOrEqualToConstant: 160).isActive = true
        voicePerAppBundleField.setAccessibilityLabel(loc.s("prefs.voice.perAppTone.column.app"))

        voicePerAppTonePopup.translatesAutoresizingMaskIntoConstraints = false
        voicePerAppTonePopup.removeAllItems()
        for category in ToneCategory.allCases {
            voicePerAppTonePopup.addItem(withTitle: loc.s(category.localizationKey))
            voicePerAppTonePopup.lastItem?.representedObject = category.rawValue
        }
        voicePerAppTonePopup.setAccessibilityLabel(loc.s("prefs.voice.perAppTone.column.tone"))

        let addButton = CapsuleButton(
            title: loc.s("common.add"),
            symbol: "plus",
            style: .primary,
            target: self,
            action: #selector(voicePerAppToneAddEntry)
        )
        let removeButton = CapsuleButton(
            title: loc.s("common.remove"),
            symbol: "trash",
            style: .destructive,
            target: self,
            action: #selector(voicePerAppToneRemoveEntry)
        )
        bindRemovalButton(removeButton, to: voicePerAppToneTable)

        let controlsRow = NSStackView(views: [
            voicePerAppBundleField,
            voicePerAppTonePopup,
            addButton,
            removeButton
        ])
        controlsRow.orientation = .horizontal
        controlsRow.spacing = 8
        controlsRow.translatesAutoresizingMaskIntoConstraints = false

        stackInCard(card, views: [hint, tableArea, controlsRow])
        return card
    }

    func makeVoiceHotkeyCard() -> GlassCardView {
        // 3. Hotkey Card
        let hotkeyCard = makeCard(title: loc.s("prefs.voice.hotkey.card"), symbol: "keyboard")
        let hotkeyHint = DevTypeTheme.makeLabel(
            loc.s("prefs.voice.hotkey.hint"),
            font: DevTypeTheme.font(10.5),
            color: DevTypeTheme.textTertiary,
            wrapping: true
        )
        hotkeyHint.translatesAutoresizingMaskIntoConstraints = false

        // Activation Mode segmented control (Hold to Talk / Toggle / Hybrid)
        let modes = VoicePreferences.ActivationMode.allCases
        voiceActivationModeControl.segmentCount = modes.count
        voiceActivationModeControl.segmentStyle = .rounded
        voiceActivationModeControl.trackingMode = .selectOne
        for (index, mode) in modes.enumerated() {
            voiceActivationModeControl.setLabel(activationModeTitle(for: mode), forSegment: index)
        }
        voiceActivationModeControl.target = self
        voiceActivationModeControl.action = #selector(voiceActivationModeChanged)
        voiceActivationModeControl.setAccessibilityLabel(loc.s("prefs.voice.activationMode"))
        let activationModeRow = makeLabeledControlRow(
            title: loc.s("prefs.voice.activationMode"),
            control: voiceActivationModeControl
        )

        // Trigger Key recorder + Reset button
        let recorder = ShortcutRecorderView(
            shortcut: HotkeyPreferences.voiceShortcut,
            accessibilityLabel: loc.s("prefs.voice.triggerKey"),
            allowsModifierOnly: true
        )
        recorder.onChange = { [weak self] shortcut in
            self?.applyVoiceShortcut(shortcut)
        }
        voiceShortcutRecorder = recorder

        let resetButton = CapsuleButton(
            title: loc.s("prefs.voice.hotkey.reset"),
            symbol: "arrow.counterclockwise",
            style: .secondary,
            target: self,
            action: #selector(resetVoiceShortcut)
        )
        let triggerControls = NSStackView(views: [recorder, resetButton])
        triggerControls.orientation = .horizontal
        triggerControls.spacing = 8
        triggerControls.translatesAutoresizingMaskIntoConstraints = false

        let triggerKeyRow = makeLabeledControlRow(
            title: loc.s("prefs.voice.triggerKey"),
            control: triggerControls
        )

        // Quick-pick modifier chips (Fn, Right Option, Right Command)
        voiceQuickPickButtons.removeAll()
        var chipViews: [NSView] = []
        for key in Self.voiceQuickPickKeys {
            let chip = CapsuleButton(
                title: key.displayName,
                style: .secondary,
                target: self,
                action: #selector(voiceQuickPickSelected(_:))
            )
            chip.identifier = NSUserInterfaceItemIdentifier(key.rawValue)
            chip.font = DevTypeTheme.font(11.5, .medium)
            voiceQuickPickButtons[key] = chip
            chipViews.append(chip)
        }
        let quickPickRow = NSStackView(views: chipViews)
        quickPickRow.orientation = .horizontal
        quickPickRow.spacing = 6
        quickPickRow.translatesAutoresizingMaskIntoConstraints = false

        // Esc cancel info line
        let escHintLabel = DevTypeTheme.makeLabel(
            loc.s("prefs.voice.hotkey.escHint"),
            font: DevTypeTheme.font(10.5),
            color: DevTypeTheme.textTertiary,
            wrapping: true
        )
        escHintLabel.translatesAutoresizingMaskIntoConstraints = false

        // Contextual Fn tip (shown only when Fn is selected)
        voiceFnTipLabel.stringValue = loc.s("prefs.voice.hotkey.fnTip")
        voiceFnTipLabel.translatesAutoresizingMaskIntoConstraints = false
        voiceFnTipLabel.isHidden = true

        // EventTap inactive fallback banner (shown only when EventTap is not running)
        voiceEventTapBanner.stringValue = loc.s("prefs.voice.hotkey.eventTapInactive")
        voiceEventTapBanner.translatesAutoresizingMaskIntoConstraints = false
        voiceEventTapBanner.isHidden = true

        stackInCard(hotkeyCard, views: [
            hotkeyHint,
            activationModeRow,
            triggerKeyRow,
            quickPickRow,
            escHintLabel,
            voiceFnTipLabel,
            voiceEventTapBanner
        ])
        refreshVoiceTriggerControls()
        return hotkeyCard
    }

    private func activationModeTitle(for mode: VoicePreferences.ActivationMode) -> String {
        switch mode {
        case .holdToTalk: return loc.s("prefs.voice.activationMode.holdToTalk")
        case .toggle: return loc.s("prefs.voice.activationMode.toggle")
        case .hybrid: return loc.s("prefs.voice.activationMode.hybrid")
        }
    }

    func refreshVoiceTriggerControls() {
        let modes = VoicePreferences.ActivationMode.allCases
        if let index = modes.firstIndex(of: VoicePreferences.activationMode) {
            voiceActivationModeControl.selectedSegment = index
        }
        let activeModifier = HotkeyPreferences.voiceShortcut.modifierOnly
        for (key, button) in voiceQuickPickButtons {
            button.style = (activeModifier == key) ? .primary : .secondary
        }
        voiceFnTipLabel.isHidden = activeModifier != .fn
        voiceEventTapBanner.isHidden = EventTapEngine.shared.isTapRunning
    }

    @objc private func voiceActivationModeChanged() {
        let modes = VoicePreferences.ActivationMode.allCases
        let idx = voiceActivationModeControl.selectedSegment
        guard modes.indices.contains(idx) else { return }
        VoicePreferences.activationMode = modes[idx]
        syncVoiceEventTapTrigger()
        NotificationCenter.default.post(name: .devTypePreferencesChanged, object: nil)
        refreshVoiceTriggerControls()
    }

    @objc private func voiceQuickPickSelected(_ sender: CapsuleButton) {
        guard let raw = sender.identifier?.rawValue,
              let key = VoiceModifierKey(rawValue: raw) else { return }
        applyVoiceShortcut(.modifierOnly(key))
    }

    private func syncVoiceEventTapTrigger() {
        EventTapEngine.shared.configureVoiceTrigger(
            modifier: HotkeyPreferences.voiceShortcut.modifierOnly,
            activationMode: VoicePreferences.activationMode,
            shortcutsDisabled: HotkeyPreferences.shortcutsDisabled
        )
    }

    func makeVoiceDictionaryCard() -> GlassCardView {
        // 4. Custom Dictionary Card
        let dictCard = makeCard(title: loc.s("prefs.voice.dict.card"), symbol: "text.badge.plus")
        let dictHint = DevTypeTheme.makeLabel(
            loc.s("prefs.voice.dict.hint"),
            font: DevTypeTheme.font(10.5),
            color: DevTypeTheme.textTertiary,
            wrapping: true
        )
        dictHint.translatesAutoresizingMaskIntoConstraints = false

        let dictionaryArea = makeTableArea(
            table: voiceDictionaryTable,
            accessibilityLabel: loc.s("prefs.voice.dict.card"),
            columnIdentifier: "voiceDictSpoken",
            emptyLabel: voiceDictionaryEmptyLabel
        )
        configureVoiceDictionaryTable()

        voiceDictSpokenField.translatesAutoresizingMaskIntoConstraints = false
        voiceDictSpokenField.placeholderString = loc.s("prefs.voice.dict.spokenPlaceholder")
        voiceDictSpokenField.font = DevTypeTheme.font(12)
        voiceDictSpokenField.widthAnchor.constraint(greaterThanOrEqualToConstant: 130).isActive = true
        voiceDictSpokenField.setAccessibilityLabel(loc.s("prefs.voice.dict.column.spoken"))

        voiceDictReplacementField.translatesAutoresizingMaskIntoConstraints = false
        voiceDictReplacementField.placeholderString = loc.s("prefs.voice.dict.replacementPlaceholder")
        voiceDictReplacementField.font = DevTypeTheme.font(12)
        voiceDictReplacementField.widthAnchor.constraint(greaterThanOrEqualToConstant: 130).isActive = true
        voiceDictReplacementField.setAccessibilityLabel(loc.s("prefs.voice.dict.column.replacement"))

        let addDictionaryButton = CapsuleButton(
            title: loc.s("common.add"),
            symbol: "plus",
            style: .primary,
            target: self,
            action: #selector(voiceDictAddEntry)
        )
        let removeDictionaryButton = CapsuleButton(
            title: loc.s("common.remove"),
            symbol: "trash",
            style: .destructive,
            target: self,
            action: #selector(voiceDictRemoveEntry)
        )
        bindRemovalButton(removeDictionaryButton, to: voiceDictionaryTable)
        let dictButtons = NSStackView(views: [
            voiceDictSpokenField,
            voiceDictReplacementField,
            addDictionaryButton,
            removeDictionaryButton
        ])
        dictButtons.orientation = .horizontal
        dictButtons.spacing = 8
        dictButtons.translatesAutoresizingMaskIntoConstraints = false

        stackInCard(dictCard, views: [dictHint, dictionaryArea, dictButtons])
        return dictCard
    }

    func makeVoiceTriggersCard() -> GlassCardView {
        // 5. AI Voice Triggers & Rewrites Card
        let triggersCard = makeCard(title: loc.s("prefs.voice.triggers.card"), symbol: "wand.and.stars")

        let disclaimerPill = PillBadgeView(text: "Apple Intelligence", tint: DevTypeTheme.accent, showsDot: true)
        disclaimerPill.translatesAutoresizingMaskIntoConstraints = false

        let disclaimerText = DevTypeTheme.makeLabel(
            loc.s("ai.availability.requirement"),
            font: DevTypeTheme.font(10.5, .medium),
            color: DevTypeTheme.textSecondary,
            wrapping: true
        )
        disclaimerText.translatesAutoresizingMaskIntoConstraints = false

        let disclaimerBox = NSStackView(views: [disclaimerPill, disclaimerText])
        disclaimerBox.orientation = .vertical
        disclaimerBox.alignment = .leading
        disclaimerBox.spacing = 3
        disclaimerBox.translatesAutoresizingMaskIntoConstraints = false

        let triggersHint = DevTypeTheme.makeLabel(
            loc.s("prefs.voice.triggers.hint"),
            font: DevTypeTheme.font(10.5),
            color: DevTypeTheme.textTertiary,
            wrapping: true
        )
        triggersHint.translatesAutoresizingMaskIntoConstraints = false

        let triggersArea = makeTableArea(
            table: voiceTriggersTable,
            accessibilityLabel: loc.s("prefs.voice.triggers.card"),
            columnIdentifier: "voiceTriggerPhrase",
            emptyLabel: voiceTriggersEmptyLabel,
            height: 120
        )
        configureVoiceTriggersTable()

        voiceTriggerPhraseField.translatesAutoresizingMaskIntoConstraints = false
        voiceTriggerPhraseField.placeholderString = loc.s("prefs.voice.triggers.phrasePlaceholder")
        voiceTriggerPhraseField.font = DevTypeTheme.font(12)
        voiceTriggerPhraseField.widthAnchor.constraint(greaterThanOrEqualToConstant: 120).isActive = true
        voiceTriggerPhraseField.setAccessibilityLabel(loc.s("prefs.voice.triggers.column.phrase"))

        voiceTriggerActionPopup.translatesAutoresizingMaskIntoConstraints = false
        voiceTriggerActionPopup.removeAllItems()
        for kind in AITransformKind.builtInPalette {
            voiceTriggerActionPopup.addItem(withTitle: loc.s(kind.localizationKey))
            voiceTriggerActionPopup.lastItem?.representedObject = kind.rawValue
        }
        voiceTriggerActionPopup.setAccessibilityLabel(loc.s("prefs.voice.triggers.column.action"))

        let addTriggerButton = CapsuleButton(
            title: loc.s("common.add"),
            symbol: "plus",
            style: .primary,
            target: self,
            action: #selector(voiceTriggerAddEntry)
        )
        let removeTriggerButton = CapsuleButton(
            title: loc.s("common.remove"),
            symbol: "trash",
            style: .destructive,
            target: self,
            action: #selector(voiceTriggerRemoveEntry)
        )
        bindRemovalButton(removeTriggerButton, to: voiceTriggersTable)
        let triggerControls = NSStackView(views: [
            voiceTriggerPhraseField,
            voiceTriggerActionPopup,
            addTriggerButton,
            removeTriggerButton
        ])
        triggerControls.orientation = .horizontal
        triggerControls.spacing = 8
        triggerControls.translatesAutoresizingMaskIntoConstraints = false

        stackInCard(triggersCard, views: [disclaimerBox, triggersHint, triggersArea, triggerControls])
        return triggersCard
    }

    private struct VoiceColumnSpec {
        var titleKey: String
        var minWidth: CGFloat
        var width: CGFloat
        var identifier: String
    }

    private struct VoiceTableLayout {
        var first: VoiceColumnSpec
        var added: VoiceColumnSpec
        var autoresizing: NSTableView.ColumnAutoresizingStyle
    }

    private static let perAppToneLayout = VoiceTableLayout(
        first: VoiceColumnSpec(titleKey: "prefs.voice.perAppTone.column.app", minWidth: 180, width: 280, identifier: "voicePerAppBundleID"),
        added: VoiceColumnSpec(titleKey: "prefs.voice.perAppTone.column.tone", minWidth: 140, width: 220, identifier: "voicePerAppTone"),
        autoresizing: .lastColumnOnlyAutoresizingStyle
    )

    private static let dictionaryLayout = VoiceTableLayout(
        first: VoiceColumnSpec(titleKey: "prefs.voice.dict.column.spoken", minWidth: 160, width: 250, identifier: "voiceDictSpoken"),
        added: VoiceColumnSpec(titleKey: "prefs.voice.dict.column.replacement", minWidth: 160, width: 250, identifier: "voiceDictReplacement"),
        autoresizing: .uniformColumnAutoresizingStyle
    )

    private static let triggerLayout = VoiceTableLayout(
        first: VoiceColumnSpec(titleKey: "prefs.voice.triggers.column.phrase", minWidth: 180, width: 260, identifier: "voiceTriggerPhrase"),
        added: VoiceColumnSpec(titleKey: "prefs.voice.triggers.column.action", minWidth: 160, width: 240, identifier: "voiceTriggerAction"),
        autoresizing: .lastColumnOnlyAutoresizingStyle
    )

    private func configureVoicePerAppToneTable() {
        configureVoiceTable(voicePerAppToneTable, layout: Self.perAppToneLayout)
    }

    private func configureVoiceDictionaryTable() {
        configureVoiceTable(voiceDictionaryTable, layout: Self.dictionaryLayout)
    }

    private func configureVoiceTriggersTable() {
        configureVoiceTable(voiceTriggersTable, layout: Self.triggerLayout)
    }

    private func configureVoiceTable(_ table: NSTableView, layout: VoiceTableLayout) {
        guard let firstColumn = table.tableColumns.first else { return }
        styleVoiceColumn(firstColumn, spec: layout.first)
        let addedColumn = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(layout.added.identifier))
        styleVoiceColumn(addedColumn, spec: layout.added)
        table.addTableColumn(addedColumn)
        table.headerView = NSTableHeaderView()
        table.columnAutoresizingStyle = layout.autoresizing
        table.allowsColumnReordering = false
    }

    private func styleVoiceColumn(_ column: NSTableColumn, spec: VoiceColumnSpec) {
        column.title = loc.s(spec.titleKey)
        column.minWidth = spec.minWidth
        column.width = spec.width
        column.resizingMask = [.autoresizingMask, .userResizingMask]
    }

    private func applyVoiceShortcut(_ shortcut: DevTypeShortcut?) {
        HotkeyBindingApply.commit(
            shortcut, kind: .voiceDictation, manager: hotkeyManager
        ) { [weak self] in
            self?.syncVoiceEventTapTrigger()
            self?.reload()
        }
    }

    @objc private func resetVoiceShortcut() {
        HotkeyPreferences.resetVoiceShortcut()
        if let manager = hotkeyManager {
            manager.apply(HotkeyPreferences.voiceShortcut, to: .voiceDictation)
        } else {
            NotificationCenter.default.post(name: .devTypePreferencesChanged, object: nil)
        }
        syncVoiceEventTapTrigger()
        reload()
    }

    @objc private func voicePerAppToneAddEntry() {
        let bundleID = voicePerAppBundleField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !bundleID.isEmpty,
              let rawTone = voicePerAppTonePopup.selectedItem?.representedObject as? String,
              let tone = ToneCategory(rawValue: rawTone) else { return }

        VoicePreferences.setPerAppToneOverride(tone, forBundleID: bundleID)
        voicePerAppBundleField.stringValue = ""
        reload()
    }

    @objc private func voicePerAppToneRemoveEntry() {
        removeSelectedVoiceRow(in: voicePerAppToneTable, entries: voicePerAppToneEntries) {
            VoicePreferences.removePerAppToneOverride(forBundleID: $0.bundleID)
        }
    }

    @objc private func voiceDictAddEntry() {
        let spoken = voiceDictSpokenField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let replacement = voiceDictReplacementField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !spoken.isEmpty, !replacement.isEmpty else { return }

        VoicePreferences.addDictionaryEntry(spoken: spoken, replacement: replacement)
        voiceDictSpokenField.stringValue = ""
        voiceDictReplacementField.stringValue = ""
        reload()
    }

    @objc private func voiceDictRemoveEntry() {
        removeSelectedVoiceRow(in: voiceDictionaryTable, entries: voiceDictEntries) {
            VoicePreferences.removeDictionaryEntry(spoken: $0.spoken)
        }
    }

    @objc private func voiceTriggerAddEntry() {
        let phrase = voiceTriggerPhraseField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !phrase.isEmpty,
              let rawAction = voiceTriggerActionPopup.selectedItem?.representedObject as? String else { return }

        VoicePreferences.addVoiceTrigger(phrase: phrase, action: rawAction)
        voiceTriggerPhraseField.stringValue = ""
        reload()
    }

    @objc private func voiceTriggerRemoveEntry() {
        removeSelectedVoiceRow(in: voiceTriggersTable, entries: voiceTriggerEntries) {
            VoicePreferences.removeVoiceTrigger(phrase: $0.phrase)
        }
    }

    private func removeSelectedVoiceRow<Entry>(
        in table: NSTableView,
        entries: [Entry],
        remove: (Entry) -> Void
    ) {
        let row = table.selectedRow
        guard entries.indices.contains(row) else { return }
        remove(entries[row])
        reload()
    }

}
