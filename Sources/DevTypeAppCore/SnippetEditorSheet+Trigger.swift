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
        let evaluation = evaluateTriggerAuthoring()
        refreshAliasSectionVisibility(isAllowed: Self.allowsTriggerAliases(
            isRegexTrigger: isRegex,
            isParameterizedTrigger: evaluation.isParameterizedTrigger,
            hasTrigger: !evaluation.trimmedTrigger.isEmpty
        ))
        refreshDelimiterModePopup()
        let effectiveMode = effectiveDelimiterModeForDraft()
        let effectiveSet = effectiveDelimiterSetForDraft()
        stage.updateTrigger(displayTrigger, delimiterMode: effectiveMode, delimiterSet: effectiveSet)
        guideView?.update(trigger: displayTrigger, requireWordBoundary: effectiveMode.requiresDelimiter)
        dispatch(.triggerEvaluated(evaluateTriggerAuthoring().validation))
        rebuildKeyViewLoop()
    }

    /// The one rule for whether a draft keeps aliases. The alias strip is hidden and the save
    /// drops aliases under exactly the same evaluation, so what the user sees is what is saved.
    static func allowsTriggerAliases(
        isRegexTrigger: Bool,
        isParameterizedTrigger: Bool,
        hasTrigger: Bool = true
    ) -> Bool {
        hasTrigger && !isRegexTrigger && !isParameterizedTrigger
    }

    // MARK: - Trigger aliases

    /// Ordered trigger aliases currently committed as tokens in the editor.
    var currentTriggerAliases: [String] {
        aliasTokenField.committedTokens
    }

    func configureAliasSection() {
        aliasTokenField.delegate = self
        // Literal triggers may contain commas, so only Return/newline tokenizes aliases.
        aliasTokenField.tokenizingCharacterSet = .newlines
        aliasTokenField.placeholderString = loc.s("editor.aliases.add.placeholder")
        aliasTokenField.setThemedPlaceholder(loc.s("editor.aliases.add.placeholder"))
        aliasTokenField.target = self
        aliasTokenField.action = #selector(aliasTokensAction)
        aliasTokenField.setAccessibilityLabel(loc.s("ax.editor.aliases"))
        aliasTokenField.setAccessibilityPlaceholderValue(loc.s("editor.aliases.add.placeholder"))
        aliasTokenField.setContentHuggingPriority(.defaultLow, for: .horizontal)
        aliasTokenField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let initialAliases = seed?.triggerAliases ?? []
        aliasTokenField.objectValue = initialAliases
        lastKnownAliases = currentTriggerAliases
    }

    @objc func aliasTokensAction() {
        syncAliasTokensChange()
    }

    func syncAliasTokensChange() {
        let updated = currentTriggerAliases
        var remainingCounts: [String: Int] = [:]
        for alias in updated {
            remainingCounts[alias, default: 0] += 1
        }
        for previous in lastKnownAliases {
            if let count = remainingCounts[previous], count > 0 {
                remainingCounts[previous] = count - 1
            } else {
                announcement(loc.s("ax.announce.editor.aliasRemoved", previous))
            }
        }
        lastKnownAliases = updated
        triggerDidChange()
    }

    @discardableResult
    func addTriggerAlias(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        var aliases = currentTriggerAliases
        aliases.append(trimmed)
        aliasTokenField.objectValue = aliases
        lastKnownAliases = aliases
        triggerDidChange()
        if !formState.triggerValidation.isError {
            announcement(loc.s("ax.announce.editor.aliasAdded", trimmed))
        }
        return true
    }

    func removeTriggerAlias(at index: Int) {
        var aliases = currentTriggerAliases
        guard aliases.indices.contains(index) else { return }
        let removed = aliases.remove(at: index)
        aliasTokenField.objectValue = aliases
        lastKnownAliases = aliases
        announcement(loc.s("ax.announce.editor.aliasRemoved", removed))
        triggerDidChange()
    }

    /// Commits any pending alias text before save validation when editing ended or in headless tests.
    func finalizeAliasTokensForSave() {
        let uncommitted = aliasTokenField.uncommittedEditorText
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !uncommitted.isEmpty {
            var aliases = aliasTokenField.liveCommittedTokens
            aliases.append(uncommitted)
            aliasTokenField.objectValue = aliases
        }
        if currentTriggerAliases != lastKnownAliases {
            syncAliasTokensChange()
        }
    }

    func refreshAliasSectionVisibility(isAllowed: Bool) {
        aliasTokenField.isHidden = !isAllowed
        aliasCollapsedHeightConstraint?.isActive = !isAllowed
        aliasTopConstraint?.constant = isAllowed ? 4 : 0
    }

    var currentInvocationMode: SnippetModel.InvocationMode {
        (searchOnlyChip?.isOn ?? false) ? .searchOnly : .typedAndSearch
    }

    /// Purely evaluates the current trigger field and behavior controls via the shared
    /// `SnippetTriggerAuthoringEvaluator` without mutating any views.
    func evaluateTriggerAuthoring() -> SnippetTriggerAuthoringEvaluator.Result {
        let effectiveMode = effectiveDelimiterModeForDraft()
        let effectiveCaseMode = effectiveCaseModeForDraft()
        let rawTrigger = triggerField.stringValue
        return SnippetTriggerAuthoringEvaluator.evaluate(
            rawTrigger: rawTrigger,
            triggerAliases: currentTriggerAliases,
            isCaseSensitive: effectiveCaseMode.isCaseSensitive,
            caseModeOverride: selectedCaseModeOverride,
            requireWordBoundary: effectiveMode.requiresDelimiter,
            delimiterModeOverride: selectedDelimiterModeOverride,
            isRegexTrigger: regexChip?.isOn ?? false,
            enabled: enabledChip?.isOn ?? true,
            excludingID: existing?.id,
            groupID: selectedGroupID,
            ignoreGroupAffixes: ignoreGroupAffixesChip?.isOn ?? false,
            groups: groups,
            invocationMode: currentInvocationMode
        )
    }

    /// Purely evaluates the current trigger field and behavior controls into a structured
    /// `SnippetEditorTriggerValidation` value without mutating any views.
    func evaluateTriggerValidation() -> SnippetEditorTriggerValidation {
        evaluateTriggerAuthoring().validation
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
        let showSwitchToSearchOnly = state.triggerValidation == .emptySubmitted && currentInvocationMode != .searchOnly
        if let switchToSearchOnlyButton {
            setViewVisibility(switchToSearchOnlyButton, isHidden: !showSwitchToSearchOnly)
        }
        if let triggerError = state.triggerErrorMessage(loc: loc) {
            triggerStatusLabel.stringValue = ""
            triggerStatusLabel.setAccessibilityValue("")
            setTriggerRule(triggerError, isError: true)
        } else if state.triggerValidation == .valid {
            let trigger = triggerField.stringValue.trimmingCharacters(in: .whitespaces)
            if currentInvocationMode == .searchOnly {
                let statusText = loc.s("editor.trigger.searchOnlyStatus")
                triggerStatusLabel.stringValue = statusText
                triggerStatusLabel.textColor = DevTypeTheme.statusBlue
                triggerStatusLabel.setAccessibilityValue(statusText)
                setTriggerRule(
                    trigger.isEmpty
                        ? loc.s("editor.trigger.searchOnlyRule")
                        : loc.s("editor.trigger.searchOnlyRetainedRule", trigger),
                    isError: false
                )
            } else {
                triggerStatusLabel.stringValue = "✓ " + loc.s("editor.trigger.available")
                triggerStatusLabel.textColor = DevTypeTheme.statusGreen
                triggerStatusLabel.setAccessibilityValue(loc.s("editor.trigger.available"))
                setTriggerRule(validTriggerRuleText(for: trigger), isError: false)
            }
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
        if let saveButton {
            setControlEnabled(saveButton, isEnabled: state.isSaveEnabled)
        }
        saveButton?.title = loc.s(state.isSaving ? "editor.saving.button" : "editor.save")
        if let cancelButton {
            setControlEnabled(cancelButton, isEnabled: state.isCancelEnabled)
        }
        if let hintStack {
            setViewVisibility(hintStack, isHidden: state.isSaving)
        }
        if let savingStatusStack {
            setViewVisibility(savingStatusStack, isHidden: !state.isSaving)
        }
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
                caseInsensitive: !effectiveCaseModeForDraft().isCaseSensitive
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
        let isNewError = bodyErrorStrip?.isHidden ?? true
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
        // The strip can land below the fold. Bring it up when it appears, but not on every
        // keystroke: that would pull the form away from the field being typed in.
        if isNewError, isViewLoaded, let bodyErrorStrip {
            view.layoutSubtreeIfNeeded()
            bodyErrorStrip.scrollToVisible(bodyErrorStrip.bounds)
        }
    }

    private func applyFooterError(_ message: String?) {
        guard let message, !message.isEmpty else {
            errorLabel.stringValue = ""
            errorLabel.isHidden = true
            errorHeightConstraint?.constant = 0
            errorTopConstraint?.constant = 0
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
        errorTopConstraint?.constant = 8
        errorBottomConstraint?.constant = -8
    }

    private func applyControlsEditable(_ editable: Bool) {
        let bodyEditable = editable && !isRTFDBodyLocked
        setControlEnabled(titleField, isEnabled: editable)
        setControlEnabled(triggerField, isEnabled: editable)
        setControlEnabled(groupPopup, isEnabled: editable)
        setControlEnabled(aiTransformPopup, isEnabled: editable)
        setControlEnabled(delimiterModePopup, isEnabled: editable)
        setControlEnabled(caseModePopup, isEnabled: editable)
        replacementView.isEditable = bodyEditable
        for button in richTextFormatButtons { setControlEnabled(button, isEnabled: bodyEditable) }
        if let rtfdLoadRetryButton { setControlEnabled(rtfdLoadRetryButton, isEnabled: editable) }
        if let macroButton { setControlEnabled(macroButton, isEnabled: bodyEditable) }
        if let fillInButton { setControlEnabled(fillInButton, isEnabled: bodyEditable) }
        if let imageButton { setControlEnabled(imageButton, isEnabled: bodyEditable) }
        setControlEnabled(tagTokenField, isEnabled: editable)
        setControlEnabled(aliasTokenField, isEnabled: editable)
        if let enabledChip { setControlEnabled(enabledChip, isEnabled: editable) }
        if let searchOnlyChip { setControlEnabled(searchOnlyChip, isEnabled: editable) }
        if let switchToSearchOnlyButton { setControlEnabled(switchToSearchOnlyButton, isEnabled: editable) }
        if let regexChip { setControlEnabled(regexChip, isEnabled: editable) }
        if let ignoreGroupAffixesChip { setControlEnabled(ignoreGroupAffixesChip, isEnabled: editable) }
        if let plainChip { setControlEnabled(plainChip, isEnabled: editable) }
        if let richTextChip { setControlEnabled(richTextChip, isEnabled: editable) }
        if let appScopeChip { setControlEnabled(appScopeChip, isEnabled: editable) }
        for chip in suggestionChips { setControlEnabled(chip, isEnabled: editable) }
        if let helpButton { setControlEnabled(helpButton, isEnabled: editable) }
        for button in markdownFormatButtons { setControlEnabled(button, isEnabled: editable) }
        if let markdownPreviewToggle { setControlEnabled(markdownPreviewToggle, isEnabled: editable) }
        if let richTextStyleControl { setControlEnabled(richTextStyleControl, isEnabled: bodyEditable) }
        if let scriptTrustActionButton {
            setControlEnabled(scriptTrustActionButton, isEnabled: editable && !isApprovingScript)
        }
        if !editable {
            setControlEnabled(stage.testRunButton, isEnabled: false)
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
        let targetView: NSView
        switch target {
        case .triggerField:
            targetView = triggerField
        case .replacementView:
            targetView = editorContainer
        }
        shakeAttentionView(targetView)
    }

    func shakeAttentionView(_ targetView: NSView) {
        guard !DevTypeAccessibility.reduceMotion else { return }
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
