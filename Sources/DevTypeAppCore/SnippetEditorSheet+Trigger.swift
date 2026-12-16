import AppKit
import ExpanderEngine
import UniformTypeIdentifiers

extension SnippetEditorController {

    /// §1 / §3: one entry point for everything that reacts to the trigger — the
    /// hero chip, the guide's live rule sentence, alias strip visibility, and validation.
    func triggerDidChange() {
        let raw = triggerField.stringValue
        let effective = effectiveTriggerForDraft(rawTrigger: raw)
        let displayTrigger = effective.isEmpty ? raw : effective
        let isRegex = regexChip?.isOn ?? false
        let isParameterized = !isRegex && ParameterizedTriggerParser.containsPlaceholderSyntax(effective)
        refreshAliasSectionVisibility(isAllowed: !isRegex && !isParameterized)
        refreshDelimiterModePopup()
        let effectiveMode = effectiveDelimiterModeForDraft()
        let effectiveSet = effectiveDelimiterSetForDraft()
        stage.updateTrigger(displayTrigger, delimiterMode: effectiveMode, delimiterSet: effectiveSet)
        guideView?.update(trigger: displayTrigger, requireWordBoundary: effectiveMode.requiresDelimiter)
        dispatch(.triggerEvaluated(evaluateTriggerValidation()))
        rebuildKeyViewLoop()
    }

    // MARK: - Trigger aliases

    /// Ordered trigger aliases currently present as chips in the editor.
    var currentTriggerAliases: [String] {
        aliasChips.map(\.title)
    }

    func configureAliasSection() {
        newAliasField.translatesAutoresizingMaskIntoConstraints = false
        newAliasField.placeholderString = loc.s("editor.aliases.add.placeholder")
        newAliasField.dtBindFont(style: .caption2, weight: .medium, family: .monospaced)
        newAliasField.isBordered = false
        newAliasField.drawsBackground = false
        newAliasField.focusRingType = .none
        newAliasField.target = self
        newAliasField.action = #selector(newAliasEntered)
        newAliasField.setAccessibilityLabel(loc.s("editor.aliases.add.placeholder"))
        newAliasField.setContentHuggingPriority(.defaultLow, for: .horizontal)
        newAliasField.widthAnchor.constraint(equalToConstant: 120).isActive = true

        guard let aliasChipsRow else { return }
        for alias in seed?.triggerAliases ?? [] {
            let chip = makeAliasChip(alias)
            aliasChips.append(chip)
            aliasChipsRow.addArrangedSubview(chip)
        }
        aliasChipsRow.addArrangedSubview(newAliasField)
    }

    private func makeAliasChip(_ alias: String) -> ToggleChip {
        ToggleChip(
            title: alias,
            symbol: "xmark.circle",
            isOn: true,
            help: loc.s("editor.aliases.chip.help"),
            target: self,
            action: #selector(aliasChipTapped(_:))
        )
    }

    /// Return in the inline alias field. Adds the alias chip and runs live validation so
    /// conflicts, duplicates, overlong triggers, or excess aliases immediately surface inline
    /// and block Save until resolved.
    @objc func newAliasEntered() {
        let raw = newAliasField.stringValue
        guard addTriggerAlias(raw) else {
            NSSound.beep()
            announcement(loc.s("ax.announce.editor.aliasRejected"))
            return
        }
        newAliasField.stringValue = ""
    }

    @discardableResult
    func addTriggerAlias(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let chip = makeAliasChip(trimmed)
        aliasChips.append(chip)
        if let row = aliasChipsRow, let index = row.arrangedSubviews.firstIndex(of: newAliasField) {
            row.insertArrangedSubview(chip, at: index)
        } else {
            aliasChipsRow?.addArrangedSubview(chip)
        }
        triggerDidChange()
        return true
    }

    func removeTriggerAlias(at index: Int) {
        guard aliasChips.indices.contains(index) else { return }
        let chip = aliasChips.remove(at: index)
        aliasChipsRow?.removeArrangedSubview(chip)
        chip.removeFromSuperview()
        announcement(loc.s("ax.announce.editor.aliasRemoved", chip.title))
        triggerDidChange()
    }

    @objc private func aliasChipTapped(_ sender: ToggleChip) {
        guard let index = aliasChips.firstIndex(where: { $0 === sender }) else { return }
        removeTriggerAlias(at: index)
    }

    func refreshAliasSectionVisibility(isAllowed: Bool) {
        guard let aliasScrollView else { return }
        aliasScrollView.isHidden = !isAllowed
        let targetHeight = isAllowed
            ? (aliasRowHeightConstraint?.constant ?? SnippetEditorSheet.chipRowHeight)
            : 0
        aliasScrollHeightConstraint?.constant = targetHeight
        aliasTopConstraint?.constant = isAllowed ? 4 : 0
    }

    /// Purely evaluates the current trigger field and behavior controls into a structured
    /// `SnippetEditorTriggerValidation` value without mutating any views.
    func evaluateTriggerValidation() -> SnippetEditorTriggerValidation {
        let trigger = triggerField.stringValue.trimmingCharacters(in: .whitespaces)
        guard !trigger.isEmpty else {
            return .empty
        }
        let isRegex = regexChip?.isOn ?? false
        let ignoreAffixes = ignoreGroupAffixesChip?.isOn ?? false
        let effectiveTrigger = effectiveTriggerForDraft(rawTrigger: trigger)
        if isRegex {
            if trigger.count > LinearRegex.maxPatternLength {
                return .tooLong(limit: LinearRegex.maxPatternLength)
            }
            switch LinearRegex.compile(
                pattern: trigger,
                caseInsensitive: !(caseChip?.isOn ?? false)
            ) {
            case .success:
                break
            case .failure(let error):
                if error.isUnsupportedLinearFeature {
                    return .unsupportedRegexFeature(detail: error.detailDescription)
                }
                return .invalidRegex(detail: error.detailDescription)
            }
        } else if effectiveTrigger.count > AbbreviationMatcher.matchableTriggerLimit {
            return .tooLong(limit: AbbreviationMatcher.matchableTriggerLimit)
        }
        let effectiveMode = effectiveDelimiterModeForDraft()
        // Literal, parameterized and regex triggers are mutually exclusive: with the Regex chip on,
        // braces are regex quantifiers (`\d{2}`), never placeholders.
        var isParameterized = false
        if !isRegex, ParameterizedTriggerParser.containsPlaceholderSyntax(effectiveTrigger) {
            switch ParameterizedTriggerParser.parse(effectiveTrigger) {
            case .failure(let error):
                return .invalidParameterizedTrigger(error)
            case .success:
                guard effectiveMode.requiresDelimiter else {
                    return .parameterizedRequiresDelimiter
                }
                isParameterized = true
            }
        }
        let activeAliases: [String] = (isRegex || isParameterized) ? [] : currentTriggerAliases
        if activeAliases.count > SnippetModel.maxTriggerAliases {
            return .tooManyAliases(limit: SnippetModel.maxTriggerAliases)
        }
        var seenDraftTriggers: Set<String> = [effectiveTrigger]
        for alias in activeAliases {
            let effectiveAlias = effectiveTriggerForDraft(rawTrigger: alias)
            if effectiveAlias.count > AbbreviationMatcher.matchableTriggerLimit {
                return .tooLong(limit: AbbreviationMatcher.matchableTriggerLimit)
            }
            if !seenDraftTriggers.insert(effectiveAlias).inserted {
                return .duplicate(trigger: effectiveAlias)
            }
        }
        if let conflict = SnippetTriggerAuthoringValidator.conflict(
            trigger: trigger,
            triggerAliases: activeAliases,
            caseSensitive: caseChip?.isOn ?? false,
            requireWordBoundary: effectiveMode.requiresDelimiter,
            isRegexTrigger: isRegex,
            delimiterModeOverride: selectedDelimiterModeOverride,
            groupID: selectedGroupID,
            enabled: enabledChip?.isOn ?? true,
            excludingID: existing?.id,
            groups: groups,
            isParameterizedTrigger: isParameterized,
            ignoreGroupAffixes: ignoreAffixes
        ) {
            return SnippetEditorTriggerValidation.fromConflict(
                conflict,
                fallbackTrigger: effectiveTrigger
            )
        }
        return .valid
    }

    /// Single state reducer entry point: reduces `formState` and renders it in one pass.
    func dispatch(_ action: SnippetEditorFormAction) {
        formState.reduce(action, loc: loc)
        applyFormState(formState)
    }

    /// Single render pass driving trigger feedback, body validation banner, footer transaction
    /// banner, save-lock controls, focus routing, targeted shakes, and VoiceOver announcements.
    func applyFormState(_ state: SnippetEditorFormState) {
        // 1. Trigger section & Expansion Stage
        stage.applyTriggerValidation(state.triggerValidation, loc: loc)
        if let triggerError = state.triggerErrorMessage(loc: loc) {
            triggerStatusLabel.stringValue = ""
            triggerStatusLabel.setAccessibilityValue("")
            setTriggerRule(triggerError, isError: true)
        } else if state.triggerValidation == .valid {
            let trigger = triggerField.stringValue.trimmingCharacters(in: .whitespaces)
            triggerStatusLabel.stringValue = "✓ " + loc.s("editor.trigger.available")
            triggerStatusLabel.textColor = DevTypeTheme.statusGreen
            triggerStatusLabel.setAccessibilityValue(loc.s("editor.trigger.available"))
            setTriggerRule(validTriggerRuleText(for: trigger), isError: false)
        } else {
            triggerStatusLabel.stringValue = ""
            triggerStatusLabel.setAccessibilityValue("")
            setTriggerRule(loc.s("editor.trigger.hint"), isError: false)
        }

        // 2. Body inline validation strip (below editorContainer)
        applyBodyError(state.bodyErrorMessage(loc: loc))
        if let container = editorContainer as? ThemedSurfaceView {
            let isBodyInvalid = !state.bodyValidation.isValid
            container.borderColorProvider = {
                isBodyInvalid ? DevTypeTheme.accentBright.withAlphaComponent(0.70) : DevTypeTheme.hairline
            }
        }

        // 3. Footer banner — strictly reserved for transaction and rollback failures
        applyFooterError(state.footerErrorMessage)

        // 4. Footer buttons, progress indicator, and input editability lock
        saveButton?.isEnabled = state.isSaveEnabled
        saveButton?.title = loc.s(state.isSaving ? "editor.saving.button" : "editor.save")
        cancelButton?.isEnabled = state.isCancelEnabled
        hintStack?.isHidden = state.isSaving
        savingStatusStack?.isHidden = !state.isSaving
        if state.isSaving && !DevTypeAccessibility.reduceMotion {
            savingSpinner?.startAnimation(nil)
        } else {
            savingSpinner?.stopAnimation(nil)
        }
        applyControlsEditable(state.areControlsEditable)

        // 5. Focus routing and targeted attention shake
        if let focusTarget = state.focusTarget {
            applyFocus(focusTarget)
        }
        if let shakeTarget = state.shakeTarget {
            applyShake(shakeTarget)
        }

        // 6. VoiceOver announcement
        if let message = state.pendingAnnouncement, !message.isEmpty {
            announcement(message)
        }

        formState.consumeTransientEffects()
        if isViewLoaded { view.layoutSubtreeIfNeeded() }
        // The save lock disables and re-enables controls; the Tab order must follow (#129's
        // loop skips disabled controls), or Tab lands on a control that cannot take focus.
        rebuildKeyViewLoop()
    }

    private func validTriggerRuleText(for trigger: String) -> String {
        if regexChip?.isOn == true {
            if case .success(let compiled) = LinearRegex.compile(
                pattern: trigger,
                caseInsensitive: !(caseChip?.isOn ?? false)
            ) {
                let tokens = regexCapturePreviewTokens(for: compiled)
                if !tokens.isEmpty {
                    return loc.s("editor.trigger.regexCaptures", tokens.joined(separator: ", "))
                }
            }
            return loc.s("editor.trigger.regexRule")
        }
        let effectiveTrigger = effectiveTriggerForDraft(rawTrigger: trigger)
        if case .success(let template) = ParameterizedTriggerParser.parse(effectiveTrigger) {
            let placeholders = template.slots.map { "{{\($0.name)}}" }.joined(separator: ", ")
            return loc.s("editor.trigger.parameterizedHint", placeholders)
        }
        let effectiveMode = effectiveDelimiterModeForDraft()
        if selectedDelimiterModeOverride == nil, let group = selectedGroup, let policy = group.expansionPolicy {
            let modeName = localizedDelimiterModeName(policy.delimiterMode)
            let setName = localizedDelimiterSetName(policy.delimiterSet)
            return policy.delimiterMode.requiresDelimiter
                ? loc.s("editor.trigger.inheritsWithSet", modeName, setName, group.name)
                : loc.s("editor.trigger.inherits", modeName, group.name)
        }
        return TriggerRuleDescription.text(
            for: effectiveTrigger,
            requireWordBoundary: effectiveMode.requiresDelimiter,
            loc: loc
        )
    }

    private func regexCapturePreviewTokens(for compiled: LinearRegex) -> [String] {
        if !compiled.captureGroupNames.isEmpty {
            return compiled.captureGroupNames.map { "{{\($0)}}" }
        }
        guard compiled.captureGroupCount > 0 else { return [] }
        return (1...compiled.captureGroupCount).map { "{{\($0)}}" }
    }

    private func applyBodyError(_ message: String?) {
        guard let message, !message.isEmpty else {
            bodyErrorLabel.stringValue = ""
            bodyErrorLabel.setAccessibilityValue("")
            bodyErrorStrip?.isHidden = true
            bodyErrorHeightConstraint?.constant = 0
            bodyErrorTopConstraint?.constant = 0
            return
        }
        bodyErrorLabel.stringValue = message
        bodyErrorLabel.setAccessibilityRole(NSAccessibility.Role.staticText)
        bodyErrorLabel.setAccessibilityValue(message)
        bodyErrorStrip?.isHidden = false
        let font = bodyErrorLabel.font ?? DevTypeTheme.font(.micro, .medium)
        let bounds = (message as NSString).boundingRect(
            with: NSSize(width: bodyErrorLabel.preferredMaxLayoutWidth, height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: [.font: font]
        )
        let lineCap = 2 * ceil(font.boundingRectForFont.height) + 12
        bodyErrorHeightConstraint?.constant = max(24, min(lineCap, ceil(bounds.height) + 12))
        bodyErrorTopConstraint?.constant = 6
    }

    private func applyFooterError(_ message: String?) {
        guard let message, !message.isEmpty else {
            errorLabel.stringValue = ""
            errorLabel.isHidden = true
            errorHeightConstraint?.constant = 0
            chipsToErrorConstraint?.constant = -4
            errorBottomConstraint?.constant = 0
            return
        }
        errorLabel.stringValue = message
        errorLabel.isHidden = false
        errorLabel.setAccessibilityRole(NSAccessibility.Role.staticText)
        errorLabel.setAccessibilityValue(message)
        // Measured from the string, not `fittingSize` — the collapsing height
        // constraint below is part of the label's own layout, so asking the view
        // would just hand back whatever the constraint currently says.
        let font = errorLabel.font ?? DevTypeTheme.font(.caption2, .medium)
        let bounds = (message as NSString).boundingRect(
            with: NSSize(width: errorLabel.preferredMaxLayoutWidth, height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: [.font: font]
        )
        let lineCap = 2 * ceil(font.boundingRectForFont.height) + 6
        errorHeightConstraint?.constant = min(lineCap, ceil(bounds.height) + 6)
        chipsToErrorConstraint?.constant = -8
        errorBottomConstraint?.constant = -8
    }

    private func applyControlsEditable(_ editable: Bool) {
        titleField.isEnabled = editable
        triggerField.isEnabled = editable
        groupPopup.isEnabled = editable
        aiTransformPopup.isEnabled = editable
        delimiterModePopup.isEnabled = editable
        replacementView.isEditable = editable
        macroButton?.isEnabled = editable
        fillInButton?.isEnabled = editable
        imageButton?.isEnabled = editable
        newTagField.isEnabled = editable
        newAliasField.isEnabled = editable
        for chip in aliasChips { chip.isEnabled = editable }
        enabledChip?.isEnabled = editable
        caseChip?.isEnabled = editable
        propagateCaseChip?.isEnabled = editable
        regexChip?.isEnabled = editable
        ignoreGroupAffixesChip?.isEnabled = editable
        plainChip?.isEnabled = editable
        appScopeChip?.isEnabled = editable
        for chip in existingTagChips { chip.isEnabled = editable }
        for chip in suggestionChips { chip.isEnabled = editable }
        helpButton?.isEnabled = editable
        markdownPreviewToggle?.isEnabled = editable
        scriptTrustActionButton?.isEnabled = editable && !isApprovingScript
        if !editable {
            stage.testRunButton.isEnabled = false
        } else {
            refreshScriptTrustState()
        }
        updateListenButtonState()
    }

    private func applyFocus(_ target: SnippetEditorFocusTarget) {
        switch target {
        case .triggerField:
            view.window?.makeFirstResponder(triggerField)
        case .replacementView:
            if isMarkdownPreviewActive {
                isMarkdownPreviewActive = false
                applyMarkdownPreviewVisibility()
            }
            view.window?.makeFirstResponder(replacementView)
        }
    }

    private func applyShake(_ target: SnippetEditorFocusTarget) {
        guard !DevTypeAccessibility.reduceMotion else { return }
        let targetView: NSView
        switch target {
        case .triggerField:
            targetView = triggerField
        case .replacementView:
            targetView = editorContainer
        }
        let animation = CAKeyframeAnimation(keyPath: "transform.translation.x")
        animation.values = [0, -6, 5, -3, 2, 0]
        animation.duration = 0.32
        targetView.wantsLayer = true
        targetView.layer?.add(animation, forKey: "devtype.shake")
    }

    private func setTriggerRule(_ text: String, isError: Bool) {
        triggerRuleLabel.stringValue = text
        triggerRuleLabel.textColor = isError ? DevTypeTheme.accentBright : DevTypeTheme.textTertiary
        triggerRuleLabel.toolTip = text
        // §5.2: colour never carries this alone — the sentence is the signal, and
        // the AX value repeats it verbatim.
        triggerRuleLabel.setAccessibilityValue(text)
    }
}
