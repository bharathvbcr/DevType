import AppKit
import ExpanderEngine

// MARK: - Embedded Local Whisper Model Manager

extension VoicePreferencesViewController {

    func makeWhisperModelManagerRow() -> NSView {
        whisperModelPopup.translatesAutoresizingMaskIntoConstraints = false
        whisperModelPopup.controlSize = .small
        whisperModelPopup.target = self
        whisperModelPopup.action = #selector(whisperModelPopupChanged(_:))
        whisperModelPopup.setAccessibilityLabel(loc.s("prefs.voice.whisper.model"))
        rebuildWhisperModelPopupItems()

        whisperDownloadButton.title = loc.s("prefs.voice.whisper.download")
        whisperDownloadButton.bezelStyle = .rounded
        whisperDownloadButton.controlSize = .small
        whisperDownloadButton.target = self
        whisperDownloadButton.action = #selector(downloadOrCancelWhisperModel)
        whisperDownloadButton.translatesAutoresizingMaskIntoConstraints = false

        whisperDeleteButton.title = loc.s("prefs.voice.whisper.delete")
        whisperDeleteButton.bezelStyle = .rounded
        whisperDeleteButton.controlSize = .small
        whisperDeleteButton.target = self
        whisperDeleteButton.action = #selector(deleteSelectedWhisperModel)
        whisperDeleteButton.translatesAutoresizingMaskIntoConstraints = false

        whisperModelStatusLabel.translatesAutoresizingMaskIntoConstraints = false

        let headerRow = PreferenceRowView()
        headerRow.translatesAutoresizingMaskIntoConstraints = false
        let titleLabel = DevTypeTheme.makeLabel(
            loc.s("prefs.voice.whisper.model"),
            style: .callout, weight: .medium,
            color: DevTypeTheme.textPrimary,
            wrapping: true
        )
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        headerRow.addSubview(titleLabel)
        headerRow.addSubview(whisperModelPopup)
        headerRow.addSubview(whisperDownloadButton)
        headerRow.addSubview(whisperDeleteButton)

        NSLayoutConstraint.activate([
            titleLabel.leadingAnchor.constraint(equalTo: headerRow.leadingAnchor),
            titleLabel.centerYAnchor.constraint(equalTo: headerRow.centerYAnchor),
            titleLabel.trailingAnchor.constraint(
                lessThanOrEqualTo: whisperModelPopup.leadingAnchor,
                constant: -12
            ),
            whisperModelPopup.trailingAnchor.constraint(
                equalTo: whisperDownloadButton.leadingAnchor,
                constant: -8
            ),
            whisperModelPopup.centerYAnchor.constraint(equalTo: headerRow.centerYAnchor),
            whisperDownloadButton.trailingAnchor.constraint(
                equalTo: whisperDeleteButton.leadingAnchor,
                constant: -8
            ),
            whisperDownloadButton.centerYAnchor.constraint(equalTo: headerRow.centerYAnchor),
            whisperDeleteButton.trailingAnchor.constraint(equalTo: headerRow.trailingAnchor),
            whisperDeleteButton.topAnchor.constraint(equalTo: headerRow.topAnchor, constant: 2),
            whisperDeleteButton.bottomAnchor.constraint(equalTo: headerRow.bottomAnchor, constant: -2)
        ])

        whisperLanguageNotice.translatesAutoresizingMaskIntoConstraints = false
        whisperMultilingualButton.title = loc.s("prefs.voice.whisper.useMultilingual")
        whisperMultilingualButton.target = self
        whisperMultilingualButton.action = #selector(useMultilingualWhisperModel)

        let container = NSStackView(views: [
            headerRow, whisperModelStatusLabel, whisperLanguageNotice, whisperMultilingualButton, whisperProgressRow
        ])
        container.orientation = .vertical
        container.alignment = .leading
        container.spacing = 6
        container.translatesAutoresizingMaskIntoConstraints = false

        let wrapper = PreferenceRowView()
        wrapper.translatesAutoresizingMaskIntoConstraints = false
        wrapper.addSubview(container)
        NSLayoutConstraint.activate([
            container.topAnchor.constraint(equalTo: wrapper.topAnchor),
            container.leadingAnchor.constraint(equalTo: wrapper.leadingAnchor),
            container.trailingAnchor.constraint(equalTo: wrapper.trailingAnchor),
            container.bottomAnchor.constraint(equalTo: wrapper.bottomAnchor),
            headerRow.widthAnchor.constraint(equalTo: container.widthAnchor),
            whisperModelStatusLabel.widthAnchor.constraint(equalTo: container.widthAnchor),
            whisperLanguageNotice.widthAnchor.constraint(equalTo: container.widthAnchor),
            whisperProgressRow.widthAnchor.constraint(equalTo: container.widthAnchor)
        ])
        return wrapper
    }

    func rebuildWhisperModelPopupItems() {
        let selectedModelID = VoicePreferences.whisperModel
        whisperModelPopup.removeAllItems()
        for descriptor in WhisperModelCatalog.models {
            let suffix = whisperInstalledModelIDs.contains(descriptor.id) ? " ✓" : ""
            let title = "\(descriptor.displayName) (\(descriptor.formattedSize))\(suffix)"
            whisperModelPopup.addItem(withTitle: title)
            whisperModelPopup.lastItem?.representedObject = descriptor.id
        }
        if let index = WhisperModelCatalog.models.firstIndex(where: { $0.id == selectedModelID }) {
            whisperModelPopup.selectItem(at: index)
        }
    }

    /// Inspects the currently selected GGML model's integrity and total Whisper cache disk usage
    /// off the main actor, guarded by a generation token so rapid model switches never paint stale state.
    func refreshWhisperReadiness() {
        let selectedModelID = VoicePreferences.whisperModel
        let modelURL = WhisperModelCatalog.fileURL(for: selectedModelID)
        let request = whisperReadinessRefresh.begin(endpoint: modelURL)
        whisperReadinessTask?.cancel()
        whisperModelStatus = nil
        rebuildWhisperModelPopupItems()
        applyWhisperReadinessPresentation()

        whisperReadinessTask = Task { [weak self] in
            async let modelStatus = WhisperServerSetup.inspectModel(selectedModelID)
            async let diskInventory = Task.detached(priority: .utility) {
                (
                    installed: WhisperModelCatalog.installedModelIDs(),
                    totalBytes: WhisperModelCatalog.totalDiskUsageBytes()
                )
            }.value
            let (resolvedModelStatus, inventory) = await (modelStatus, diskInventory)
            guard !Task.isCancelled else { return }
            await MainActor.run { [weak self] in
                guard let self,
                      self.whisperReadinessRefresh.claim(
                          request,
                          currentEndpoint: WhisperModelCatalog.fileURL(for: VoicePreferences.whisperModel)
                      ) else { return }
                self.whisperModelStatus = resolvedModelStatus
                self.whisperInstalledModelIDs = inventory.installed
                self.whisperTotalDiskUsageBytes = inventory.totalBytes
                self.whisperReadinessTask = nil
                self.rebuildWhisperModelPopupItems()
                self.applyWhisperReadinessPresentation()
            }
        }
    }

    func applyWhisperReadinessPresentation() {
        let selectedModelID = VoicePreferences.whisperModel
        let modelFileURL = WhisperModelCatalog.fileURL(for: selectedModelID)
        let hasFileOnDisk = FileManager.default.fileExists(atPath: modelFileURL.path)
        let isDownloading = operationCenter.isRunning(.whisperModelDownload)
        let presentation = WhisperModelManagerPresentation.resolve(
            modelStatus: whisperModelStatus,
            isDownloading: isDownloading,
            hasFileOnDisk: hasFileOnDisk
        )

        let engineRow = voiceEngineStatus(for: .whisperLocal)
        voiceEngineInventoryRows[.whisperLocal]?.updateStatus(
            text: engineRow.text,
            color: engineRow.color,
            detail: engineRow.detail
        )

        let isShown = WhisperSetupPolicy.showsModelManager(
            engine: VoicePreferences.transcriptionEngine,
            isDownloading: isDownloading,
            hasModelsOnDisk: whisperTotalDiskUsageBytes > 0 || !whisperInstalledModelIDs.isEmpty
        )
        whisperConfigContainer?.isHidden = !isShown

        whisperLanguageNotice.stringValue = whisperLanguageNoticeText ?? ""
        whisperLanguageNotice.isHidden = whisperLanguageNoticeText == nil
        // Auto-detect with an English model works for English speech, so that one is only a note.
        let isWrongModel = whisperLanguageFit == .englishOnlyForOtherLanguage
        whisperLanguageNotice.textColor = isWrongModel ? DevTypeTheme.statusOrange : DevTypeTheme.textSecondary
        whisperMultilingualButton.isHidden = !isWrongModel
        whisperMultilingualButton.isEnabled = !isDownloading

        whisperModelPopup.isEnabled = presentation.isModelPopupEnabled
        whisperDownloadButton.isHidden = presentation.isDownloadButtonHidden
        whisperDownloadButton.isEnabled = presentation.isDownloadButtonEnabled
        if let titleKey = presentation.downloadButtonTitleKey {
            whisperDownloadButton.title = loc.s(titleKey)
        }

        whisperDeleteButton.isHidden = presentation.isDeleteButtonHidden
        whisperDeleteButton.isEnabled = presentation.isDeleteButtonEnabled

        let statusText = loc.s(presentation.modelStatusKey)
        let formattedDiskUsage = WhisperModelCatalog.formattedByteCount(whisperTotalDiskUsageBytes)
        whisperModelStatusLabel.stringValue = loc.s(
            "prefs.voice.whisper.diskUsageSummary",
            statusText,
            formattedDiskUsage
        )
        refreshVoiceSetup()
    }

    // MARK: Language

    var whisperLanguageFit: WhisperLanguageFit {
        WhisperLanguageFit.resolve(
            modelID: VoicePreferences.whisperModel,
            language: VoicePreferences.dictationLanguage
        )
    }

    /// Nil while the selected model suits the dictation language.
    var whisperLanguageNoticeText: String? {
        let modelID = VoicePreferences.whisperModel
        let modelName = WhisperModelCatalog.descriptor(for: modelID)?.displayName ?? modelID
        switch whisperLanguageFit {
        case .matches:
            return nil
        case .englishOnlyForOtherLanguage:
            return loc.s("prefs.voice.whisper.englishOnly.otherLanguage", modelName, dictationLanguageDisplayName)
        case .englishOnlyForAutoDetect:
            return loc.s("prefs.voice.whisper.englishOnly.autoDetect", modelName)
        }
    }

    /// Selects the model only. Downloading it stays a separate step with its own button.
    @objc func useMultilingualWhisperModel() {
        guard !operationCenter.isRunning(.whisperModelDownload) else { return }
        VoicePreferences.whisperModel = "base"
        refreshWhisperReadiness()
    }

    /// The default model is English-only, which is the wrong first download for everyone else.
    func storeInitialWhisperModelIfNeeded() {
        let defaultModelURL = WhisperModelCatalog.fileURL(for: WhisperServerSetup.defaultModel)
        guard let modelID = WhisperSetupPolicy.initialModelID(
            storedModelID: UserDefaults.standard.string(forKey: VoicePreferences.whisperModelKey),
            isDefaultModelOnDisk: FileManager.default.fileExists(atPath: defaultModelURL.path),
            language: VoicePreferences.dictationLanguage
        ) else { return }
        VoicePreferences.whisperModel = modelID
    }

    @objc private func whisperModelPopupChanged(_ sender: NSPopUpButton) {
        guard let modelID = sender.selectedItem?.representedObject as? String,
              WhisperModelCatalog.descriptor(for: modelID) != nil else { return }
        VoicePreferences.whisperModel = modelID
        refreshWhisperReadiness()
    }

    @objc private func downloadOrCancelWhisperModel() {
        if let activeOperation = operationCenter.operation(ofKind: .whisperModelDownload) {
            operationCenter.cancel(id: activeOperation.id)
            return
        }
        startSelectedWhisperModelDownload()
    }

    func startSelectedWhisperModelDownload() {
        guard !operationCenter.isRunning(.whisperModelDownload) else { return }
        let selectedModelID = VoicePreferences.whisperModel
        _ = operationCenter.startWhisperModelDownload(
            model: selectedModelID,
            controller: .shared,
            loc: loc
        )
    }

    @objc private func deleteSelectedWhisperModel() {
        guard !operationCenter.isRunning(.whisperModelDownload) else { return }
        let selectedModelID = VoicePreferences.whisperModel
        do {
            _ = try WhisperServerController.shared.deleteModel(selectedModelID)
            Task {
                if await WhisperRuntimeActor.shared.loadedModelIdentifier == selectedModelID {
                    await WhisperRuntimeActor.shared.unloadModel()
                }
            }
            refreshWhisperReadiness()
        } catch {
            DevTypeAlert.warn(
                title: loc.s("prefs.voice.whisper.deleteFailed"),
                message: error.localizedDescription,
                window: view.window
            )
        }
    }

    func invalidateWhisperActions() {
        whisperReadinessTask?.cancel()
        whisperReadinessTask = nil
    }
}
