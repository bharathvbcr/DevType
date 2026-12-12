import AppKit
import ExpanderEngine

// MARK: - Apple Speech readiness and on-device asset install

extension VoicePreferencesViewController {

    func makeAppleSpeechAssetRow() -> NSView {
        appleSpeechAssetButton.title = loc.s("status.checking")
        appleSpeechAssetButton.bezelStyle = .rounded
        appleSpeechAssetButton.controlSize = .small
        appleSpeechAssetButton.target = self
        appleSpeechAssetButton.action = #selector(installAppleSpeechAssets)
        appleSpeechAssetButton.translatesAutoresizingMaskIntoConstraints = false
        appleSpeechAssetButton.setAccessibilityLabel(loc.s("prefs.voice.appleAssets.install"))
        let appleAssetRow = makeLabeledControlRow(
            title: loc.s("prefs.voice.appleAssets.label"),
            control: appleSpeechAssetButton,
            font: DevTypeTheme.font(.caption, .medium)
        )
        let container = NSStackView(views: [appleAssetRow, appleSpeechProgressRow])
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
            appleAssetRow.widthAnchor.constraint(equalTo: container.widthAnchor),
            appleSpeechProgressRow.widthAnchor.constraint(equalTo: container.widthAnchor)
        ])
        appleSpeechAssetRow = wrapper
        return wrapper
    }

    func refreshAppleSpeechReadiness() {
        let generation = appleSpeechReadinessRefresh.begin()
        appleSpeechReadinessTask?.cancel()
        appleSpeechReadiness = nil
        appleSpeechAnalyzerReadiness = nil
        resolvedAppleSpeechProviderID = nil
        applyAppleSpeechAssetPresentation()

        let locale = VoicePreferences.dictationLanguage.appleSpeechLocale()
        let analyzer = AppleSpeechAnalyzerAdapter(locale: locale)
        let legacy = LegacyAppleSpeechAdapter(locale: locale)
        let platformSupportsAnalyzer: Bool
        if #available(macOS 26.0, *) {
            platformSupportsAnalyzer = true
        } else {
            platformSupportsAnalyzer = false
        }
        let endpoint = VoicePreferences.localLLMEndpoint
        let model = VoicePreferences.localLLMModel
        let preferAppleFoundationModels: Bool
        if #available(macOS 26.0, *) {
            preferAppleFoundationModels = true
        } else {
            preferAppleFoundationModels = false
        }
        let correctionIDs = VoiceSessionSnapshotFactory.localCorrectionProviderIDs(
            for: endpoint,
            preferAppleFoundationModels: preferAppleFoundationModels
        )
        let correctionRegistry = CorrectionProviderRegistry(providers: [
            FoundationLanguageModelCorrector(),
            OllamaCorrector(endpointURL: endpoint, modelName: model),
            OpenAICompatibleCorrector(endpointURL: endpoint, modelName: model),
            DeterministicCorrector(),
        ])
        appleSpeechReadinessTask = Task { [weak self] in
            async let analyzerProbe = analyzer.probe()
            async let legacyProbe = legacy.probe()
            async let correctionProbe = correctionRegistry.resolveActiveCorrector(
                preferredID: correctionIDs.first,
                fallbackIDs: Array(correctionIDs.dropFirst()),
                privacyRoute: .localNetworkOnly
            )
            let (analyzerReadiness, legacyReadiness, correction) = await (
                analyzerProbe,
                legacyProbe,
                correctionProbe
            )
            guard !Task.isCancelled else { return }
            await MainActor.run { [weak self] in
                guard let self,
                      self.appleSpeechReadinessRefresh.claim(generation) else { return }
                let resolution = AppleSpeechPreferencesResolution.resolve(
                    platformSupportsAnalyzer: platformSupportsAnalyzer,
                    analyzerReadiness: analyzerReadiness,
                    legacyReadiness: legacyReadiness
                )
                self.appleSpeechReadiness = resolution.readiness
                self.appleSpeechAnalyzerReadiness = analyzerReadiness
                self.resolvedAppleSpeechProviderID = resolution.providerID
                self.localAICorrectionProviderID = correction?.descriptor.id
                self.appleSpeechReadinessTask = nil
                self.applyAppleSpeechAssetPresentation()
                let authorization = SpeechAuthorization.status()
                for engine in [TranscriptionEngine.localLLM, .appleSpeech] {
                    let presentation = self.voiceEngineStatus(
                        for: engine,
                        speechAuthorization: authorization
                    )
                    self.voiceEngineStatusLabels[engine]?.stringValue = presentation.text
                    self.voiceEngineStatusLabels[engine]?.textColor = presentation.color
                    self.voiceEngineStatusLabels[engine]?.toolTip = presentation.detail
                    self.voiceEngineStatusLabels[engine]?.setAccessibilityLabel(presentation.text)
                }
            }
        }
    }

    func resolvedAppleSpeechStatusKey(default defaultKey: String) -> String {
        switch resolvedAppleSpeechProviderID {
        case VoiceSessionSnapshotFactory.ProviderID.appleSpeechAnalyzer:
            return "prefs.voice.speechModels.status.readyAnalyzer"
        case VoiceSessionSnapshotFactory.ProviderID.appleSpeechLegacy:
            return "prefs.voice.speechModels.status.readyLegacy"
        default:
            return defaultKey
        }
    }

    private var platformSupportsAppleSpeechAnalyzer: Bool {
        if #available(macOS 26.0, *) { return true }
        return false
    }

    func applyAppleSpeechAssetPresentation() {
        let presentation = AppleSpeechAssetControlsPresentation.resolve(
            platformSupportsAnalyzer: platformSupportsAppleSpeechAnalyzer,
            analyzerReadiness: appleSpeechAnalyzerReadiness,
            isInstalling: operationCenter.isRunning(.appleSpeechInstall)
        )
        appleSpeechAssetRow?.isHidden = presentation.isHidden
        appleSpeechAssetButton.title = loc.s(presentation.titleKey)
        appleSpeechAssetButton.isEnabled = presentation.isEnabled
        appleSpeechAssetButton.setAccessibilityLabel(loc.s(presentation.titleKey))
    }

    @objc private func installAppleSpeechAssets() {
        guard platformSupportsAppleSpeechAnalyzer else { return }
        _ = operationCenter.startAppleSpeechAssetInstall(
            locale: VoicePreferences.dictationLanguage.appleSpeechLocale(),
            loc: loc
        )
    }

}
