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

        whisperModelPopup.translatesAutoresizingMaskIntoConstraints = false
        whisperModelPopup.controlSize = .small
        whisperModelPopup.removeAllItems()
        for descriptor in WhisperServerSetup.curatedModels {
            whisperModelPopup.addItem(withTitle: loc.s(descriptor.localizationKey))
            whisperModelPopup.lastItem?.representedObject = descriptor.id
        }
        whisperModelPopup.target = self
        whisperModelPopup.action = #selector(whisperModelPopupChanged(_:))
        whisperModelPopup.setAccessibilityLabel(loc.s("prefs.voice.whisper.model"))

        let modelSelectorRow = makeLabeledControlRow(
            title: loc.s("prefs.voice.whisper.model"),
            control: whisperModelPopup,
            font: DevTypeTheme.font(.caption, .medium)
        )

        whisperModelStatusLabel.translatesAutoresizingMaskIntoConstraints = false
        whisperLanguageWarningLabel.translatesAutoresizingMaskIntoConstraints = false
        whisperLanguageWarningLabel.isHidden = true

        let whisperRow = PreferenceRowView()
        whisperRow.translatesAutoresizingMaskIntoConstraints = false
        let whisperLabel = DevTypeTheme.makeLabel(
            loc.s("prefs.voice.whisper.server"),
            style: .callout, weight: .medium,
            color: DevTypeTheme.textPrimary,
            wrapping: true
        )
        whisperLabel.translatesAutoresizingMaskIntoConstraints = false
        whisperRow.addSubview(whisperLabel)
        whisperRow.addSubview(whisperModelButton)
        whisperRow.addSubview(whisperServerButton)
        NSLayoutConstraint.activate([
            whisperLabel.leadingAnchor.constraint(equalTo: whisperRow.leadingAnchor),
            whisperLabel.centerYAnchor.constraint(equalTo: whisperRow.centerYAnchor),
            whisperLabel.trailingAnchor.constraint(lessThanOrEqualTo: whisperModelButton.leadingAnchor, constant: -12),
            whisperModelButton.trailingAnchor.constraint(equalTo: whisperServerButton.leadingAnchor, constant: -8),
            whisperModelButton.centerYAnchor.constraint(equalTo: whisperRow.centerYAnchor),
            whisperServerButton.trailingAnchor.constraint(equalTo: whisperRow.trailingAnchor),
            whisperServerButton.topAnchor.constraint(equalTo: whisperRow.topAnchor, constant: 2),
            whisperServerButton.bottomAnchor.constraint(equalTo: whisperRow.bottomAnchor, constant: -2)
        ])
        let container = NSStackView(views: [
            whisperRow,
            modelSelectorRow,
            whisperModelStatusLabel,
            whisperLanguageWarningLabel,
            whisperProgressRow
        ])
        container.orientation = .vertical
        container.alignment = .leading
        container.spacing = 8
        container.translatesAutoresizingMaskIntoConstraints = false

        let wrapper = PreferenceRowView()
        wrapper.translatesAutoresizingMaskIntoConstraints = false
        wrapper.addSubview(container)
        NSLayoutConstraint.activate([
            container.topAnchor.constraint(equalTo: wrapper.topAnchor),
            container.leadingAnchor.constraint(equalTo: wrapper.leadingAnchor),
            container.trailingAnchor.constraint(equalTo: wrapper.trailingAnchor),
            container.bottomAnchor.constraint(equalTo: wrapper.bottomAnchor),
            whisperRow.widthAnchor.constraint(equalTo: container.widthAnchor),
            modelSelectorRow.widthAnchor.constraint(equalTo: container.widthAnchor),
            whisperModelStatusLabel.widthAnchor.constraint(equalTo: container.widthAnchor),
            whisperLanguageWarningLabel.widthAnchor.constraint(equalTo: container.widthAnchor),
            whisperProgressRow.widthAnchor.constraint(equalTo: container.widthAnchor)
        ])
        return wrapper
    }

    /// Reflects who owns the running server, if anyone. Three states, because they need
    /// three different actions: ours (stop it), someone else's (leave it alone), none
    /// (start one).
    func refreshWhisperReadiness() {
        let endpoint = VoicePreferences.whisperEndpoint
        let model = VoicePreferences.whisperModel
        let request = whisperReadinessRefresh.begin(endpoint: endpoint)
        whisperReadinessTask?.cancel()
        whisperReadinessState = nil
        whisperModelStatus = nil
        applyWhisperReadinessPresentation()

        whisperReadinessTask = Task { [weak self] in
            async let state = WhisperServerSetup.detect(endpoint: endpoint)
            async let modelStatus = WhisperServerSetup.inspectModel(model)
            let (resolvedState, resolvedModelStatus) = await (state, modelStatus)
            guard !Task.isCancelled else { return }
            await MainActor.run { [weak self] in
                guard let self,
                      self.whisperReadinessRefresh.claim(
                          request,
                          currentEndpoint: VoicePreferences.whisperEndpoint
                      ),
                      VoicePreferences.whisperModel == model else { return }
                self.whisperReadinessState = resolvedState
                self.whisperModelStatus = resolvedModelStatus
                self.whisperReadinessTask = nil
                self.applyWhisperReadinessPresentation()
            }
        }
    }

    var effectiveWhisperAction: WhisperActionKind? {
        if operationCenter.isRunning(.whisperModelDownload) {
            return .modelDownload
        }
        return whisperActionLifecycle.activeAction
    }

    func applyWhisperReadinessPresentation() {
        let selectedModel = VoicePreferences.whisperModel
        let presentation = WhisperReadinessPresentation.resolve(
            setupState: whisperReadinessState,
            isManagedByApp: WhisperServerController.shared.isManagedByApp,
            hasLocalModel: whisperModelStatus?.isVerified == true
        )
        let controls = WhisperControlsPresentation.resolve(
            readiness: presentation,
            activeAction: effectiveWhisperAction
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
                model: selectedModel,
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
        whisperModelPopup.isEnabled = effectiveWhisperAction == nil
        if let modelButtonTitleKey = controls.modelButtonTitleKey {
            if modelButtonTitleKey == "prefs.voice.whisper.getModel",
               let descriptor = WhisperServerSetup.modelDescriptor(for: selectedModel) {
                whisperModelButton.title = loc.s(
                    "prefs.voice.whisper.getModelSize",
                    descriptor.approximateMegabytes
                )
            } else {
                whisperModelButton.title = loc.s(modelButtonTitleKey)
            }
        } else if effectiveWhisperAction == .modelDownload {
            if let fraction = operationCenter.operation(ofKind: .whisperModelDownload)?.progress.clampedFraction,
               fraction > 0 {
                whisperModelButton.title = "\(Int((fraction * 100).rounded()))%"
            } else {
                whisperModelButton.title = loc.s("prefs.voice.whisper.downloading")
            }
        }

        let modelPresentation = WhisperModelStatusPresentation.resolve(
            modelID: selectedModel,
            modelStatus: whisperModelStatus
        )
        if let megabytes = modelPresentation.approximateMegabytes {
            whisperModelStatusLabel.stringValue = loc.s(modelPresentation.statusKey, megabytes)
        } else {
            whisperModelStatusLabel.stringValue = loc.s(modelPresentation.statusKey)
        }
        switch modelPresentation.tintRole {
        case .checking: whisperModelStatusLabel.textColor = DevTypeTheme.statusGray
        case .verified: whisperModelStatusLabel.textColor = DevTypeTheme.statusGreen
        case .missing: whisperModelStatusLabel.textColor = DevTypeTheme.textSecondary
        case .attention: whisperModelStatusLabel.textColor = DevTypeTheme.statusOrange
        }

        let shouldWarn = WhisperLanguageWarningPresentation.shouldWarn(
            modelID: selectedModel,
            language: VoicePreferences.dictationLanguage
        )
        whisperLanguageWarningLabel.stringValue = shouldWarn
            ? loc.s("prefs.voice.whisper.englishOnlyWarning")
            : ""
        whisperLanguageWarningLabel.isHidden = !shouldWarn
    }

    @objc private func whisperModelPopupChanged(_ sender: NSPopUpButton) {
        guard effectiveWhisperAction == nil,
              let selectedModel = sender.selectedItem?.representedObject as? String,
              WhisperServerSetup.modelDescriptor(for: selectedModel) != nil else { return }
        let previousModel = VoicePreferences.whisperModel
        guard selectedModel != previousModel else { return }

        VoicePreferences.whisperModel = selectedModel

        let controller = WhisperServerController.shared
        if controller.isManagedByApp, controller.managedModel != selectedModel {
            controller.stop()
        }
        refreshWhisperReadiness()
    }

    @objc private func downloadWhisperModel() {
        guard effectiveWhisperAction == nil else { return }
        _ = operationCenter.startWhisperModelDownload(
            model: VoicePreferences.whisperModel,
            controller: .shared,
            loc: loc
        )
    }

    @objc private func toggleWhisperServer() {
        let controller = WhisperServerController.shared
        switch WhisperServerToggleDecision.resolve(
            activeAction: effectiveWhisperAction,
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

        let selectedModel = VoicePreferences.whisperModel
        whisperServerStartTask = Task { @MainActor [weak self] in
            let result = await controller.start(model: selectedModel)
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

    private func cancelPendingWhisperServerStart() {
        whisperServerStartTask?.cancel()
        whisperServerStartTask = nil
        if whisperActionLifecycle.cancel(.serverStart) {
            onLocalizationBlockingOperationDidEnd?()
        }
    }

    func invalidateWhisperActions() {
        let hadActiveAction = whisperActionLifecycle.activeAction != nil
        whisperServerStartTask?.cancel()
        whisperServerStartTask = nil
        whisperActionLifecycle.invalidate()
        if hadActiveAction {
            onLocalizationBlockingOperationDidEnd?()
        }
    }

}
