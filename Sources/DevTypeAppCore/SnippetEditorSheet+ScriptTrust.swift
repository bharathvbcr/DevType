import AppKit
import ExpanderEngine

/// Inline Trust Review card, header status pill, Touch ID approval flow, and explicit Test Run
/// support for executable (`%shell:...%`, `%script:...%`, `{{shell:...}}`, `{{script:...}}`)
/// snippets in `SnippetEditorController`.
extension SnippetEditorController {

    func makeScriptTrustCard() -> NSView {
        let card = ThemedSurfaceView(
            background: { DevTypeTheme.statusOrange.withAlphaComponent(0.10) },
            border: { DevTypeTheme.statusOrange.withAlphaComponent(0.38) },
            borderWidth: 1,
            cornerRadius: 10
        )
        card.translatesAutoresizingMaskIntoConstraints = false
        card.isHidden = true

        let icon = NSImageView()
        icon.translatesAutoresizingMaskIntoConstraints = false
        icon.image = DevTypeTheme.tintedSymbol(
            "lock.shield.fill",
            size: 13,
            weight: .semibold,
            color: DevTypeTheme.statusOrange
        )
        icon.setContentHuggingPriority(.required, for: .horizontal)
        icon.setContentCompressionResistancePriority(.required, for: .horizontal)
        scriptTrustIconView = icon

        let titleLabel = DevTypeTheme.makeLabel(
            loc.s("editor.script.trust.unapproved.title"),
            style: .caption2,
            weight: .semibold,
            color: DevTypeTheme.textPrimary
        )
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        scriptTrustTitleLabel = titleLabel

        let approveSymbol = BiometricGate.shared.availability().canGate ? "touchid" : "checkmark.shield"
        let approveButton = CapsuleButton(
            title: loc.s("editor.script.approve"),
            symbol: approveSymbol,
            style: .primary,
            target: self,
            action: #selector(scriptTrustActionTapped)
        )
        approveButton.setContentHuggingPriority(.required, for: .horizontal)
        approveButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        approveButton.setAccessibilityLabel(loc.s("ax.editor.script.approve"))
        scriptTrustActionButton = approveButton

        let detailLabel = DevTypeTheme.makeLabel(
            loc.s("editor.script.trust.unapproved.detail"),
            style: .micro,
            color: DevTypeTheme.textSecondary,
            wrapping: true
        )
        detailLabel.translatesAutoresizingMaskIntoConstraints = false
        detailLabel.maximumNumberOfLines = 2
        detailLabel.lineBreakMode = .byTruncatingTail
        detailLabel.setContentHuggingPriority(.required, for: .vertical)
        detailLabel.setContentCompressionResistancePriority(.required, for: .vertical)
        scriptTrustDetailLabel = detailLabel

        let commandLabel = DevTypeTheme.makeLabel(
            "",
            style: .tiny,
            weight: .medium,
            family: .monospaced,
            color: DevTypeTheme.textTertiary
        )
        commandLabel.translatesAutoresizingMaskIntoConstraints = false
        commandLabel.lineBreakMode = .byTruncatingTail
        commandLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        commandLabel.setContentHuggingPriority(.required, for: .vertical)
        commandLabel.setContentCompressionResistancePriority(.required, for: .vertical)
        scriptTrustCommandLabel = commandLabel

        card.addSubview(icon)
        card.addSubview(titleLabel)
        card.addSubview(approveButton)
        card.addSubview(detailLabel)
        card.addSubview(commandLabel)

        let commandBottom = commandLabel.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -8)
        commandBottom.priority = NSLayoutConstraint.Priority(999)

        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 10),
            icon.centerYAnchor.constraint(equalTo: approveButton.centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 15),
            icon.heightAnchor.constraint(equalToConstant: 15),

            titleLabel.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 7),
            titleLabel.centerYAnchor.constraint(equalTo: approveButton.centerYAnchor),
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: approveButton.leadingAnchor, constant: -8),

            approveButton.topAnchor.constraint(equalTo: card.topAnchor, constant: 8),
            approveButton.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -10),

            detailLabel.topAnchor.constraint(equalTo: approveButton.bottomAnchor, constant: 5),
            detailLabel.topAnchor.constraint(greaterThanOrEqualTo: titleLabel.bottomAnchor, constant: 5),
            detailLabel.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 10),
            detailLabel.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -10),

            commandLabel.topAnchor.constraint(equalTo: detailLabel.bottomAnchor, constant: 4),
            commandLabel.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 10),
            commandLabel.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -10),
            commandBottom
        ])

        return card
    }

    func refreshScriptTrustState() {
        let content = (hasImage || selectedAITransformKind != nil) ? "" : replacementView.string
        let commands = ScriptMacroExtractor.extract(from: content)
        let currentHash = ScriptMacroExtractor.contentHash(for: commands)

        if currentHash != lastTestedScriptHash {
            lastTestRunOutput = nil
            lastTestedScriptHash = nil
        }

        guard !commands.isEmpty, let hash = currentHash else {
            scriptStatusBadge.isHidden = true
            if let card = scriptTrustCard {
                setViewVisibility(card, isHidden: true)
            }
            scriptTrustHeightConstraint?.constant = 0
            scriptTrustHeightConstraint?.isActive = true
            scriptTrustTopConstraint?.constant = 0
            setViewVisibility(stage.testRunButton, isHidden: true)
            stage.updateScriptState(
                hasExecutable: false,
                isApproved: false,
                isGloballyEnabled: false,
                isRunning: false,
                loc: loc
            )
            rebuildKeyViewLoop()
            return
        }

        let isApproved: Bool
        if let existing {
            isApproved = ScriptTrustLedger.shared.isApproved(snippetID: existing.id, contentHash: hash)
                || pendingApprovedScriptHash == hash
        } else {
            isApproved = pendingApprovedScriptHash == hash
        }

        let isGloballyEnabled = ScriptMacroPreferences.isEnabled()

        // 1. Header pill badge
        scriptStatusBadge.isHidden = false
        if isApproved {
            scriptStatusBadge.update(
                text: loc.s("editor.script.badge.approved"),
                tint: DevTypeTheme.statusGreen
            )
        } else {
            scriptStatusBadge.update(
                text: loc.s("editor.script.badge.unapproved"),
                tint: DevTypeTheme.statusOrange
            )
        }

        // 2. Inline Trust Review card
        if let card = scriptTrustCard as? ThemedSurfaceView {
            setViewVisibility(card, isHidden: false)
            if isApproved {
                card.backgroundColorProvider = { DevTypeTheme.statusGreen.withAlphaComponent(0.08) }
                card.borderColorProvider = { DevTypeTheme.statusGreen.withAlphaComponent(0.32) }
            } else {
                card.backgroundColorProvider = { DevTypeTheme.statusOrange.withAlphaComponent(0.10) }
                card.borderColorProvider = { DevTypeTheme.statusOrange.withAlphaComponent(0.38) }
            }
        }
        scriptTrustHeightConstraint?.isActive = false
        scriptTrustTopConstraint?.constant = 6

        if isApproved {
            scriptTrustIconView?.image = DevTypeTheme.tintedSymbol(
                "checkmark.shield.fill",
                size: 13,
                weight: .semibold,
                color: DevTypeTheme.statusGreen
            )
            scriptTrustTitleLabel?.stringValue = loc.s("editor.script.trust.approved.title")
            scriptTrustDetailLabel?.stringValue = isGloballyEnabled
                ? loc.s("editor.script.trust.approved.detail")
                : loc.s("editor.script.trust.disabledGlobally")
            scriptTrustActionButton?.title = loc.s("editor.script.revoke")
            scriptTrustActionButton?.symbol = nil
            scriptTrustActionButton?.buttonStyle = .secondary
            scriptTrustActionButton?.setAccessibilityLabel(loc.s("ax.editor.script.revoke"))
        } else {
            let approveSymbol = BiometricGate.shared.availability().canGate ? "touchid" : "checkmark.shield"
            scriptTrustIconView?.image = DevTypeTheme.tintedSymbol(
                "lock.shield.fill",
                size: 13,
                weight: .semibold,
                color: DevTypeTheme.statusOrange
            )
            scriptTrustTitleLabel?.stringValue = loc.s("editor.script.trust.unapproved.title")
            scriptTrustDetailLabel?.stringValue = isGloballyEnabled
                ? loc.s("editor.script.trust.unapproved.detail")
                : loc.s("editor.script.trust.disabledGlobally")
            scriptTrustActionButton?.title = loc.s("editor.script.approve")
            scriptTrustActionButton?.symbol = approveSymbol
            scriptTrustActionButton?.buttonStyle = .primary
            scriptTrustActionButton?.setAccessibilityLabel(loc.s("ax.editor.script.approve"))
        }
        if let actionButton = scriptTrustActionButton {
            setControlEnabled(actionButton, isEnabled: !isSaving && !isApprovingScript)
        }

        let summaryCommands = commands.map { "\($0.kind.rawValue): \($0.command)" }.joined(separator: "  •  ")
        scriptTrustCommandLabel?.stringValue = summaryCommands
        scriptTrustCommandLabel?.toolTip = summaryCommands

        // 3. Expansion Stage explicit Test Run button
        setViewVisibility(stage.testRunButton, isHidden: false)
        setControlEnabled(stage.testRunButton, isEnabled: isApproved && isGloballyEnabled && !isTestRunningScript)
        stage.updateScriptState(
            hasExecutable: true,
            isApproved: isApproved,
            isGloballyEnabled: isGloballyEnabled,
            isRunning: isTestRunningScript,
            loc: loc
        )
        rebuildKeyViewLoop()
    }

    @objc func scriptTrustActionTapped() {
        guard !isSaving, !isApprovingScript else { return }
        let content = replacementView.string
        guard let hash = ScriptMacroExtractor.contentHash(for: content) else {
            refreshScriptTrustState()
            return
        }

        let currentlyApproved: Bool
        if let existing {
            currentlyApproved = ScriptTrustLedger.shared.isApproved(snippetID: existing.id, contentHash: hash)
                || pendingApprovedScriptHash == hash
        } else {
            currentlyApproved = pendingApprovedScriptHash == hash
        }

        if currentlyApproved {
            if let existing {
                do {
                    try ScriptTrustLedger.shared.revoke(snippetID: existing.id)
                } catch {
                    // The approval is still on disk: say so and leave the editor showing it.
                    ToastPanel.show(
                        loc.s("script.approval.revokeFailed"),
                        symbol: "exclamationmark.triangle.fill",
                        preempt: true
                    )
                    refreshScriptTrustState()
                    return
                }
            }
            pendingApprovedScriptHash = nil
            lastTestRunOutput = nil
            lastTestedScriptHash = nil
            refreshScriptTrustState()
            announcement(loc.s("editor.script.trust.unapproved.title"))
            return
        }

        // One approval path for saved and unsaved snippets: the ledger owns the biometric gate and
        // persists the hash when there is a snippet ID, or hands it back for the save to bind.
        isApprovingScript = true
        if let actionButton = scriptTrustActionButton {
            setControlEnabled(actionButton, isEnabled: false)
        }
        rebuildKeyViewLoop()
        let title = titleField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        scriptApprovalHandler(
            existing?.id,
            content,
            title.isEmpty ? triggerField.stringValue : title
        ) { [weak self] (result: Result<String, ScriptApprovalError>) in
            guard let self else { return }
            self.isApprovingScript = false
            switch result {
            case .success(let approvedHash):
                self.pendingApprovedScriptHash = approvedHash
                self.refreshScriptTrustState()
                self.announcement(self.loc.s("editor.script.trust.approved.title"))
            case .failure(.biometricCancelled):
                self.refreshScriptTrustState()
            case .failure:
                self.refreshScriptTrustState()
                ToastPanel.show(
                    self.loc.s("script.approval.failed"),
                    symbol: "exclamationmark.triangle.fill",
                    preempt: true
                )
            }
        }
    }

    func runScriptTestFromStage() {
        guard !isTestRunningScript, !isSaving else { return }
        let content = replacementView.string
        let commands = ScriptMacroExtractor.extract(from: content)
        guard !commands.isEmpty, let hash = ScriptMacroExtractor.contentHash(for: commands) else { return }

        guard ScriptMacroPreferences.isEnabled() else {
            ToastPanel.show(
                loc.s("script.error.disabled"),
                symbol: "exclamationmark.triangle.fill",
                preempt: true
            )
            return
        }

        let isApproved: Bool
        if let existing {
            isApproved = ScriptTrustLedger.shared.isApproved(snippetID: existing.id, contentHash: hash)
                || pendingApprovedScriptHash == hash
        } else {
            isApproved = pendingApprovedScriptHash == hash
        }
        guard isApproved else {
            ToastPanel.show(
                loc.s("script.error.unapproved"),
                symbol: "exclamationmark.triangle.fill",
                preempt: true
            )
            return
        }

        isTestRunningScript = true
        refreshScriptTrustState()

        let timeout = ScriptMacroPreferences.timeout()
        ScriptMacroRunner.resolveAllAsync(commands: commands, timeout: timeout) { [weak self] result in
            DispatchQueue.main.async {
                guard let self else { return }
                self.isTestRunningScript = false
                // Discard stale test output if the user edited the command while it ran.
                guard ScriptMacroExtractor.contentHash(for: self.replacementView.string) == hash else {
                    self.refreshScriptTrustState()
                    return
                }
                switch result {
                case .failure(let failure):
                    ToastPanel.show(
                        self.loc.s(failure.localizationKey),
                        symbol: "exclamationmark.triangle.fill",
                        preempt: true
                    )
                    self.refreshScriptTrustState()
                case .success(let outputs):
                    var outputByKey: [String: String] = [:]
                    for (descriptor, value) in outputs {
                        outputByKey["\(descriptor.kind.rawValue)\u{0}\(descriptor.command)"] = value
                    }
                    var env = MacroEnvironment.default
                    env.peekCounters = true
                    env.scriptResolver = { kind, command in
                        let key = "\(kind.rawValue)\u{0}\(command)"
                        guard let value = outputByKey[key] else { return .failure(.unapproved) }
                        return .success(value)
                    }
                    let expanded = MacroRenderer.expand(
                        content: content,
                        fillValues: [:],
                        clipboardText: "",
                        environment: env
                    )
                    if expanded.failure == nil {
                        self.lastTestedScriptHash = hash
                        self.lastTestRunOutput = expanded.text
                        self.stage.updatePreview(expanded.text, fillInsText: nil)
                    } else {
                        ToastPanel.show(
                            self.loc.s("script.error.nonZeroExit"),
                            symbol: "exclamationmark.triangle.fill",
                            preempt: true
                        )
                    }
                    self.refreshScriptTrustState()
                }
            }
        }
    }

    func commitPendingScriptApprovalIfNeeded(for snippet: SnippetModel) {
        guard let pendingHash = pendingApprovedScriptHash,
              let finalHash = ScriptMacroExtractor.contentHash(for: snippet.replacementText),
              pendingHash == finalHash else {
            return
        }
        try? ScriptTrustLedger.shared.approve(snippetID: snippet.id, contentHash: finalHash)
    }
}
