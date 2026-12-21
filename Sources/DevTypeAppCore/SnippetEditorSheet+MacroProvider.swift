import AppKit
import ExpanderEngine

extension SnippetEditorController {

    static let providerBarExpandedHeight: CGFloat = 56

    /// Builds the compact security caption and Local Provider Status Bar shown beneath
    /// the replacement composer whenever the snippet body uses `{{shell:...}}` / `{{script:...}}`
    /// or `%shell:...%` / `%script:...%` macros.
    func makeProviderStatusBar() -> NSView {
        let container = NSView()
        container.translatesAutoresizingMaskIntoConstraints = false
        container.isHidden = true

        let shieldIcon = NSImageView()
        shieldIcon.translatesAutoresizingMaskIntoConstraints = false
        shieldIcon.image = DevTypeTheme.tintedSymbol(
            "lock.shield",
            size: 10,
            weight: .medium,
            color: DevTypeTheme.textTertiary
        )
        shieldIcon.imageScaling = .scaleProportionallyDown

        let securityLabel = DevTypeTheme.makeLabel(
            loc.s("editor.provider.securityNote"),
            style: .tiny,
            weight: .medium,
            color: DevTypeTheme.textTertiary
        )
        securityLabel.translatesAutoresizingMaskIntoConstraints = false
        securityLabel.lineBreakMode = .byTruncatingTail
        securityLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let noteRow = NSStackView(views: [shieldIcon, securityLabel])
        noteRow.orientation = .horizontal
        noteRow.alignment = .centerY
        noteRow.spacing = 4
        noteRow.translatesAutoresizingMaskIntoConstraints = false

        let bar = ThemedSurfaceView(
            background: { DevTypeTheme.editorWellBackground },
            border: { DevTypeTheme.hairline },
            borderWidth: 1,
            cornerRadius: 8,
            observesDisplayOptions: true
        )
        bar.translatesAutoresizingMaskIntoConstraints = false

        let socketLabel = DevTypeTheme.makeLabel(
            "",
            style: .micro,
            weight: .medium,
            family: .monospaced,
            color: DevTypeTheme.textSecondary
        )
        socketLabel.translatesAutoresizingMaskIntoConstraints = false
        socketLabel.lineBreakMode = .byTruncatingMiddle
        socketLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        providerSocketLabel = socketLabel

        let allowlistPill = PillBadgeView(
            text: loc.s("editor.provider.allowlistActive"),
            tint: DevTypeTheme.textSecondary,
            style: .tiny,
            weight: .medium
        )
        allowlistPill.translatesAutoresizingMaskIntoConstraints = false
        allowlistPill.setContentCompressionResistancePriority(.required, for: .horizontal)
        providerAllowlistPill = allowlistPill

        let configureButton = CapsuleButton(
            title: loc.s("editor.provider.configure"),
            style: .secondary,
            target: self,
            action: #selector(configureMacroProviderTapped)
        )
        configureButton.translatesAutoresizingMaskIntoConstraints = false
        configureButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        providerConfigureButton = configureButton

        bar.addSubview(socketLabel)
        bar.addSubview(allowlistPill)
        bar.addSubview(configureButton)

        container.addSubview(noteRow)
        container.addSubview(bar)

        NSLayoutConstraint.activate([
            shieldIcon.widthAnchor.constraint(equalToConstant: 11),
            shieldIcon.heightAnchor.constraint(equalToConstant: 11),

            noteRow.topAnchor.constraint(equalTo: container.topAnchor),
            noteRow.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 2),
            noteRow.trailingAnchor.constraint(lessThanOrEqualTo: container.trailingAnchor),

            bar.topAnchor.constraint(equalTo: noteRow.bottomAnchor, constant: 4),
            bar.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            bar.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            bar.bottomAnchor.constraint(equalTo: container.bottomAnchor),

            socketLabel.leadingAnchor.constraint(equalTo: bar.leadingAnchor, constant: 10),
            socketLabel.centerYAnchor.constraint(equalTo: bar.centerYAnchor),

            allowlistPill.leadingAnchor.constraint(equalTo: socketLabel.trailingAnchor, constant: 8),
            allowlistPill.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
            allowlistPill.trailingAnchor.constraint(lessThanOrEqualTo: configureButton.leadingAnchor, constant: -8),

            configureButton.trailingAnchor.constraint(equalTo: bar.trailingAnchor, constant: -8),
            configureButton.centerYAnchor.constraint(equalTo: bar.centerYAnchor)
        ])

        return container
    }

    func updateProviderUI(for source: String) {
        let hasProvider = !hasImage && MacroParser.containsProviderMacros(source)
        stage.setProviderMode(hasProviderMacros: hasProvider, isTesting: isTestingProvider)

        providerStatusPill.isHidden = !hasProvider
        providerStatusBar?.isHidden = !hasProvider
        providerBarHeightConstraint?.constant = hasProvider ? Self.providerBarExpandedHeight : 0
        providerBarTopConstraint?.constant = hasProvider ? 6 : 0

        guard hasProvider else { return }

        let socketPath = MacroProviderPreferences.effectiveSocketPath()
            ?? MacroProviderClient.defaultSocketPath()
            ?? "macro.sock"
        let socketName = URL(fileURLWithPath: socketPath).lastPathComponent
        let enabled = MacroProviderPreferences.isEnabled()
        if !enabled {
            providerStatusPill.update(
                text: loc.s("editor.provider.status.off"),
                tint: DevTypeTheme.textTertiary
            )
            providerSocketLabel?.stringValue = loc.s("editor.provider.socketOff", socketName)
            providerAllowlistPill?.isHidden = true
            return
        }

        if let cachedStatus = lastProviderProbeStatus {
            applyProviderProbeStatus(cachedStatus, socketName: socketName)
        } else {
            providerStatusPill.update(
                text: loc.s("editor.provider.status.checking"),
                tint: DevTypeTheme.textSecondary
            )
            providerSocketLabel?.stringValue = socketName
            providerAllowlistPill?.isHidden = true
        }
        refreshProviderConnectionStatusIfNeeded()
    }

    func refreshProviderConnectionStatusIfNeeded(force: Bool = false) {
        guard MacroProviderPreferences.isEnabled() else { return }
        if isProbingProvider && !force { return }
        if !force, let lastProbe = lastProviderProbeAt, Date().timeIntervalSince(lastProbe) < 3.0 {
            return
        }
        guard let socketPath = MacroProviderPreferences.effectiveSocketPath() else { return }
        isProbingProvider = true
        let socketName = URL(fileURLWithPath: socketPath).lastPathComponent
        let client = MacroProviderClient(
            socketPath: socketPath,
            timeout: MacroProviderPreferences.timeoutInterval()
        )
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let status = client.probeConnectionBlocking(isEnabled: true)
            DispatchQueue.main.async {
                guard let self else { return }
                self.isProbingProvider = false
                self.lastProviderProbeAt = Date()
                self.lastProviderProbeStatus = status
                self.applyProviderProbeStatus(status, socketName: socketName)
            }
        }
    }

    private func applyProviderProbeStatus(_ status: MacroProviderProbeStatus, socketName: String) {
        switch status.state {
        case .disabled:
            providerStatusPill.update(
                text: loc.s("editor.provider.status.off"),
                tint: DevTypeTheme.textTertiary
            )
            providerSocketLabel?.stringValue = loc.s("editor.provider.socketOff", socketName)
            providerAllowlistPill?.isHidden = true
        case .connected(let allowlistActive, _):
            providerStatusPill.update(
                text: loc.s("editor.provider.status.connected"),
                tint: DevTypeTheme.statusGreen
            )
            providerSocketLabel?.stringValue = loc.s("editor.provider.socketVerified", socketName)
            providerAllowlistPill?.isHidden = !allowlistActive
        case .unavailable:
            providerStatusPill.update(
                text: loc.s("editor.provider.status.disconnected"),
                tint: DevTypeTheme.statusOrange
            )
            providerSocketLabel?.stringValue = loc.s("editor.provider.socketUnavailable", socketName)
            providerAllowlistPill?.isHidden = true
        }
    }

    @objc func configureMacroProviderTapped() {
        (NSApp.delegate as? AppDelegate)?.openPreferences(nil, tab: .snippets)
    }

    func testMacroProviderFromStage() {
        guard !isTestingProvider else { return }
        let source = replacementView.string
        guard MacroParser.containsProviderMacros(source) else { return }

        if let refusal = MacroProviderPreferences.executionRefusal(
            isEnabled: MacroProviderPreferences.isEnabled(),
            isSecureInput: false,
            isSecretSnippet: false
        ) {
            let message = refusal == .disabled
                ? loc.s("prefs.macroProvider.detail.disabled")
                : MacroRenderFailure.providerUnavailable.message
            stage.updatePreview(message, fillInsText: nil)
            updateProviderUI(for: source)
            return
        }

        guard let socketPath = MacroProviderPreferences.effectiveSocketPath() else {
            stage.updatePreview(MacroRenderFailure.providerUnavailable.message, fillInsText: nil)
            updateProviderUI(for: source)
            return
        }

        isTestingProvider = true
        stage.setProviderMode(hasProviderMacros: true, isTesting: true)
        stage.updatePreview(loc.s("editor.provider.testing"), fillInsText: nil)

        let client = MacroProviderClient(
            socketPath: socketPath,
            timeout: MacroProviderPreferences.timeoutInterval()
        )
        let resolvedSource = MacroParser.resolveNested(source) { abbreviation in
            SnippetStore.shared.allSnippets.first(where: { $0.triggerKeyword == abbreviation })?.replacementText
        }

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var env = MacroEnvironment.default
            env.allowExternalProvider = true
            env.isSecretSnippet = false
            env.providerExecutor = { kind, payload in
                client.executeBlocking(kind: kind, payload: payload)
            }
            let rendered = MacroRenderer.expand(
                content: resolvedSource,
                clipboardText: "",
                environment: env
            )
            DispatchQueue.main.async {
                guard let self else { return }
                self.isTestingProvider = false
                self.stage.setProviderMode(
                    hasProviderMacros: MacroParser.containsProviderMacros(self.replacementView.string),
                    isTesting: false
                )
                if let failure = rendered.failure {
                    self.stage.updatePreview(failure.message, fillInsText: nil)
                } else {
                    self.stage.updatePreview(rendered.text, fillInsText: nil)
                }
                self.refreshProviderConnectionStatusIfNeeded(force: true)
            }
        }
    }
}
