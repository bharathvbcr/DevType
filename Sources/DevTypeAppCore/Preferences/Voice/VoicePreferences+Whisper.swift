import AppKit
import ExpanderEngine

// MARK: - Local Whisper server and model

extension VoicePreferencesViewController {

    func makeWhisperServerRow() -> NSView {
        // Local Whisper server control. Placed with the other voice controls rather than
        // buried in a sheet: it is something the user starts before dictating and stops
        // afterwards, not a one-time setup step.
        whisperServerButton.title = loc.s("prefs.voice.whisper.start")
        whisperServerButton.bezelStyle = .rounded
        whisperServerButton.controlSize = .small
        whisperServerButton.target = self
        whisperServerButton.action = #selector(toggleWhisperServer)
        whisperServerButton.translatesAutoresizingMaskIntoConstraints = false

        whisperModelButton.title = loc.s("prefs.voice.whisper.getModel")
        whisperModelButton.bezelStyle = .rounded
        whisperModelButton.controlSize = .small
        whisperModelButton.target = self
        whisperModelButton.action = #selector(downloadWhisperModel)
        whisperModelButton.translatesAutoresizingMaskIntoConstraints = false

        let whisperRow = PreferenceRowView()
        whisperRow.translatesAutoresizingMaskIntoConstraints = false
        let whisperLabel = DevTypeTheme.makeLabel(
            loc.s("prefs.voice.whisper.server"),
            font: DevTypeTheme.font(12.5, .medium),
            color: DevTypeTheme.textPrimary,
            wrapping: true
        )
        whisperLabel.translatesAutoresizingMaskIntoConstraints = false

        let headerRow = NSView()
        headerRow.translatesAutoresizingMaskIntoConstraints = false
        headerRow.addSubview(whisperLabel)
        headerRow.addSubview(whisperModelButton)
        headerRow.addSubview(whisperServerButton)
        NSLayoutConstraint.activate([
            whisperLabel.leadingAnchor.constraint(equalTo: headerRow.leadingAnchor),
            whisperLabel.centerYAnchor.constraint(equalTo: headerRow.centerYAnchor),
            whisperLabel.trailingAnchor.constraint(lessThanOrEqualTo: whisperModelButton.leadingAnchor, constant: -12),
            whisperModelButton.trailingAnchor.constraint(equalTo: whisperServerButton.leadingAnchor, constant: -8),
            whisperModelButton.centerYAnchor.constraint(equalTo: headerRow.centerYAnchor),
            whisperServerButton.trailingAnchor.constraint(equalTo: headerRow.trailingAnchor),
            whisperServerButton.topAnchor.constraint(equalTo: headerRow.topAnchor, constant: 2),
            whisperServerButton.bottomAnchor.constraint(equalTo: headerRow.bottomAnchor, constant: -2)
        ])

        whisperProgressBar.style = .bar
        whisperProgressBar.isIndeterminate = false
        whisperProgressBar.minValue = 0
        whisperProgressBar.maxValue = 100
        whisperProgressBar.doubleValue = 0
        whisperProgressBar.controlSize = .small
        whisperProgressBar.translatesAutoresizingMaskIntoConstraints = false

        whisperProgressLabel.translatesAutoresizingMaskIntoConstraints = false
        whisperProgressLabel.stringValue = loc.s("prefs.voice.whisper.downloading")

        whisperProgressContainer.orientation = .vertical
        whisperProgressContainer.alignment = .leading
        whisperProgressContainer.spacing = 4
        whisperProgressContainer.translatesAutoresizingMaskIntoConstraints = false
        whisperProgressContainer.addArrangedSubview(whisperProgressLabel)
        whisperProgressContainer.addArrangedSubview(whisperProgressBar)
        whisperProgressContainer.isHidden = true

        let container = NSStackView(views: [headerRow, whisperProgressContainer])
        container.orientation = .vertical
        container.alignment = .leading
        container.spacing = 6
        container.translatesAutoresizingMaskIntoConstraints = false
        whisperRow.addSubview(container)
        NSLayoutConstraint.activate([
            container.topAnchor.constraint(equalTo: whisperRow.topAnchor),
            container.leadingAnchor.constraint(equalTo: whisperRow.leadingAnchor),
            container.trailingAnchor.constraint(equalTo: whisperRow.trailingAnchor),
            container.bottomAnchor.constraint(equalTo: whisperRow.bottomAnchor),
            headerRow.widthAnchor.constraint(equalTo: container.widthAnchor),
            whisperProgressContainer.widthAnchor.constraint(equalTo: container.widthAnchor),
            whisperProgressBar.widthAnchor.constraint(equalTo: whisperProgressContainer.widthAnchor)
        ])
        return whisperRow
    }

    /// Reflects who owns the running server, if anyone. Three states, because they need
    /// three different actions: ours (stop it), someone else's (leave it alone), none
    /// (start one).
    func refreshWhisperReadiness() {
        let endpoint = VoicePreferences.whisperEndpoint
        let request = whisperReadinessRefresh.begin(endpoint: endpoint)
        whisperReadinessTask?.cancel()
        whisperReadinessState = nil
        whisperModelStatus = nil
        applyWhisperReadinessPresentation()

        whisperReadinessTask = Task { [weak self] in
            async let state = WhisperServerSetup.detect(endpoint: endpoint)
            async let modelStatus = WhisperServerSetup.inspectModel()
            let (resolvedState, resolvedModelStatus) = await (state, modelStatus)
            guard !Task.isCancelled else { return }
            await MainActor.run { [weak self] in
                guard let self,
                      self.whisperReadinessRefresh.claim(
                          request,
                          currentEndpoint: VoicePreferences.whisperEndpoint
                      ) else { return }
                self.whisperReadinessState = resolvedState
                self.whisperModelStatus = resolvedModelStatus
                self.whisperReadinessTask = nil
                self.applyWhisperReadinessPresentation()
            }
        }
    }

    private func applyWhisperReadinessPresentation() {
        let presentation = WhisperReadinessPresentation.resolve(
            setupState: whisperReadinessState,
            isManagedByApp: WhisperServerController.shared.isManagedByApp,
            hasLocalModel: whisperModelStatus?.isVerified == true
        )
        let controls = WhisperControlsPresentation.resolve(
            readiness: presentation,
            activeAction: whisperActionLifecycle.activeAction
        )
        let tint: NSColor
        switch presentation.tintRole {
        case .checking: tint = DevTypeTheme.statusGray
        case .ready: tint = DevTypeTheme.statusGreen
        case .attention: tint = DevTypeTheme.statusOrange
        }
        let detail = presentation.detailState.map {
            WhisperServerSetup.pendingCommands(
                for: $0,
                modelStatus: whisperModelStatus,
                endpoint: VoicePreferences.whisperEndpoint
            )
        }
        let statusText = loc.s(presentation.statusKey)
        voiceEngineStatusLabels[.whisperLocal]?.stringValue = statusText
        voiceEngineStatusLabels[.whisperLocal]?.textColor = tint
        voiceEngineStatusLabels[.whisperLocal]?.toolTip = detail
        voiceEngineStatusLabels[.whisperLocal]?.setAccessibilityLabel(statusText)
        whisperServerButton.title = loc.s(controls.serverButtonTitleKey)
        whisperServerButton.isEnabled = controls.isServerButtonEnabled
        whisperModelButton.isHidden = controls.isModelButtonHidden
        whisperModelButton.isEnabled = controls.isModelButtonEnabled
        if let modelButtonTitleKey = controls.modelButtonTitleKey {
            let modelTitle = loc.s(modelButtonTitleKey)
            whisperModelButton.title = modelTitle
            whisperModelButton.setAccessibilityLabel(modelTitle)
        }
        whisperProgressContainer.isHidden = !controls.showsDownloadProgress
    }

    @objc private func downloadWhisperModel() {
        if whisperActionLifecycle.activeAction == .modelDownload {
            cancelPendingWhisperModelDownload()
            DevTypeAccessibility.announce(loc.s("prefs.voice.whisper.downloadCancelled"))
            refreshWhisperReadiness()
            return
        }

        guard let request = whisperActionLifecycle.begin(.modelDownload) else { return }
        whisperProgressBar.doubleValue = 0
        whisperProgressLabel.stringValue = loc.s("prefs.voice.whisper.downloading")
        applyWhisperReadinessPresentation()
        DevTypeAccessibility.announce(loc.s("prefs.voice.whisper.downloading"))

        let controller = WhisperServerController.shared
        whisperModelDownloadTask = Task { @MainActor [weak self] in
            let result = await controller.downloadModel { [weak self] fraction in
                DispatchQueue.main.async { [weak self] in
                    guard let self,
                          self.whisperActionLifecycle.allowsProgress(request) else { return }
                    let clamped = min(max(fraction, 0), 1)
                    let percent = Int((clamped * 100).rounded())
                    self.whisperProgressBar.doubleValue = clamped * 100
                    self.whisperProgressLabel.stringValue = self.loc.s(
                        "prefs.voice.whisper.downloadingProgress",
                        percent
                    )
                }
            }
            guard !Task.isCancelled,
                  let self,
                  self.whisperActionLifecycle.claimCompletion(request) else { return }
            self.whisperModelDownloadTask = nil
            defer { self.onLocalizationBlockingOperationDidEnd?() }
            switch result {
            case .success:
                break
            case .failure(let failure):
                if case .cancelled = failure { break }
                DevTypeAlert.warn(
                    title: self.loc.s("prefs.voice.whisper.modelFailed"),
                    message: failure.userMessage,
                    window: self.view.window
                )
            }
            self.refreshWhisperReadiness()
        }
    }

    @objc private func toggleWhisperServer() {
        let controller = WhisperServerController.shared
        switch WhisperServerToggleDecision.resolve(
            activeAction: whisperActionLifecycle.activeAction,
            isManagedByApp: controller.isManagedByApp
        ) {
        case .cancelPendingStart:
            cancelPendingWhisperServerStart()
            controller.stop()
            refreshWhisperReadiness()
            return
        case .ignoreWhileDownloading:
            return
        case .stopManagedServer:
            controller.stop()
            refreshWhisperReadiness()
            return
        case .startServer:
            break
        }

        guard let request = whisperActionLifecycle.begin(.serverStart) else { return }
        applyWhisperReadinessPresentation()

        whisperServerStartTask = Task { @MainActor [weak self] in
            let result = await controller.start()
            guard !Task.isCancelled,
                  let self,
                  self.whisperActionLifecycle.claimCompletion(request) else { return }
            self.whisperServerStartTask = nil
            defer { self.onLocalizationBlockingOperationDidEnd?() }
            switch result {
            case .success:
                break
            case .failure(let failure):
                DevTypeAlert.warn(
                    title: self.loc.s("prefs.voice.whisper.failed"),
                    message: failure.userMessage,
                    window: self.view.window
                )
            }
            self.refreshWhisperReadiness()
        }
    }

    private func cancelPendingWhisperModelDownload() {
        whisperModelDownloadTask?.cancel()
        whisperModelDownloadTask = nil
        whisperProgressBar.doubleValue = 0
        whisperProgressContainer.isHidden = true
        cancelWhisperAction(.modelDownload)
    }

    private func cancelPendingWhisperServerStart() {
        whisperServerStartTask?.cancel()
        whisperServerStartTask = nil
        cancelWhisperAction(.serverStart)
    }

    private func cancelWhisperAction(_ kind: WhisperActionKind) {
        if whisperActionLifecycle.cancel(kind) {
            onLocalizationBlockingOperationDidEnd?()
        }
    }

    func invalidateWhisperActions() {
        let hadActiveAction = whisperActionLifecycle.activeAction != nil
        whisperModelDownloadTask?.cancel()
        whisperModelDownloadTask = nil
        whisperServerStartTask?.cancel()
        whisperServerStartTask = nil
        whisperProgressBar.doubleValue = 0
        whisperProgressContainer.isHidden = true
        whisperActionLifecycle.invalidate()
        if hadActiveAction {
            onLocalizationBlockingOperationDidEnd?()
        }
    }

}
