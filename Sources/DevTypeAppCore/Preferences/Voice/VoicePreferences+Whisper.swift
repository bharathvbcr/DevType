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
        whisperModelPopup.translatesAutoresizingMaskIntoConstraints = false
        whisperModelPopup.controlSize = .small
        whisperModelPopup.removeAllItems()
        for model in WhisperModelCatalog.models {
            let title = loc.s(
                "prefs.voice.whisper.modelOptionFormat",
                loc.s(model.localizationKey),
                model.approximateSizeLabel
            )
            whisperModelPopup.addItem(withTitle: title)
            whisperModelPopup.lastItem?.representedObject = model.id
        }
        whisperModelPopup.target = self
        whisperModelPopup.action = #selector(whisperModelPopupChanged(_:))
        whisperModelPopup.setAccessibilityLabel(loc.s("prefs.voice.whisper.model"))

        let whisperModelRow = makeLabeledControlRow(
            title: loc.s("prefs.voice.whisper.model"),
            control: whisperModelPopup,
            font: DevTypeTheme.font(.caption, .medium)
        )

        whisperHelperStatusLabel.translatesAutoresizingMaskIntoConstraints = false
        whisperLanguageWarningLabel.translatesAutoresizingMaskIntoConstraints = false
        whisperLanguageWarningLabel.isHidden = true

        let container = NSStackView(views: [
            whisperRow,
            whisperModelRow,
            whisperHelperStatusLabel,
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
            whisperModelRow.widthAnchor.constraint(equalTo: container.widthAnchor),
            whisperHelperStatusLabel.widthAnchor.constraint(equalTo: container.widthAnchor),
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
        let selectedModel = VoicePreferences.whisperModel
        let request = whisperReadinessRefresh.begin(endpoint: endpoint)
        whisperReadinessTask?.cancel()
        whisperReadinessState = nil
        whisperModelStatus = nil
        applyWhisperReadinessPresentation()

        whisperReadinessTask = Task { [weak self] in
            async let state = WhisperServerSetup.detect(endpoint: endpoint)
            async let modelStatus = WhisperServerSetup.inspectModel(selectedModel)
            let (resolvedState, resolvedModelStatus) = await (state, modelStatus)
            guard !Task.isCancelled else { return }
            await MainActor.run { [weak self] in
                guard let self,
                      self.whisperReadinessRefresh.claim(
                          request,
                          currentEndpoint: VoicePreferences.whisperEndpoint
                      ),
                      VoicePreferences.whisperModel == selectedModel else { return }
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
        let selectedDescriptor = WhisperModelCatalog.descriptor(for: selectedModel)
        let isBundledApp = WhisperServerSetup.isRunningFromAppBundle()
        let isBundledHelper = WhisperServerSetup.isUsingBundledBinary()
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
                endpoint: VoicePreferences.whisperEndpoint,
                isBundledApp: isBundledApp
            )
        }
        let statusText = loc.s(presentation.statusKey)
        voiceEngineStatusLabels[.whisperLocal]?.stringValue = statusText
        voiceEngineStatusLabels[.whisperLocal]?.textColor = tint
        voiceEngineStatusLabels[.whisperLocal]?.toolTip = detail
        voiceEngineStatusLabels[.whisperLocal]?.setAccessibilityLabel(statusText)
        whisperServerButton.title = loc.s(controls.serverButtonTitleKey)
        whisperServerButton.isEnabled = controls.isServerButtonEnabled
        whisperModelPopup.isEnabled = effectiveWhisperAction == nil
        whisperModelButton.isHidden = controls.isModelButtonHidden
        whisperModelButton.isEnabled = controls.isModelButtonEnabled
        if let modelButtonTitleKey = controls.modelButtonTitleKey {
            if modelButtonTitleKey == "prefs.voice.whisper.getModel",
               let sizeLabel = selectedDescriptor?.approximateSizeLabel {
                whisperModelButton.title = loc.s("prefs.voice.whisper.getModelFormat", sizeLabel)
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

        if isBundledHelper {
            whisperHelperStatusLabel.stringValue = loc.s("prefs.voice.whisper.helper.bundled")
        } else if WhisperServerSetup.installedBinaryPath() != nil {
            whisperHelperStatusLabel.stringValue = loc.s("prefs.voice.whisper.helper.external")
        } else if isBundledApp {
            whisperHelperStatusLabel.stringValue = loc.s("prefs.voice.whisper.helper.missingBundled")
        } else {
            whisperHelperStatusLabel.stringValue = loc.s("prefs.voice.whisper.helper.missingDev")
        }

        let showMultilingualWarning = WhisperModelCatalog.requiresMultilingualWarning(
            model: selectedModel,
            language: VoicePreferences.dictationLanguage
        )
        whisperLanguageWarningLabel.isHidden = !showMultilingualWarning
        whisperLanguageWarningLabel.stringValue = showMultilingualWarning
            ? loc.s("prefs.voice.whisper.englishOnlyWarning")
            : ""
    }

    @objc private func whisperModelPopupChanged(_ sender: NSPopUpButton) {
        guard let modelID = sender.selectedItem?.representedObject as? String,
              WhisperModelCatalog.descriptor(for: modelID) != nil else { return }
        VoicePreferences.whisperModel = modelID
        let controller = WhisperServerController.shared
        if controller.isManagedByApp, controller.activeModel != modelID {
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
                    message: failure.userMessage(isBundledApp: WhisperServerSetup.isRunningFromAppBundle()),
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
