import AppKit
import ExpanderEngine

// MARK: - Local Neural TTS (loopback speech synthesis)

extension VoicePreferencesViewController {

    /// Builds the Local Neural Speech (TTS) card for configuring a loopback synthesis server
    /// (such as Kokoro or Piper on `127.0.0.1`), voice/model identifiers, and an explicit
    /// readiness probe. Mirrors `VoicePreferences+Whisper.swift` and `VoicePreferences+LocalLLM.swift`.
    func makeLocalTTSCard() -> GlassCardView {
        let card = makeCard(
            title: loc.s("prefs.voice.localTTS.card"),
            symbol: "speaker.wave.2"
        )

        let hint = DevTypeTheme.makeLabel(
            loc.s("prefs.voice.localTTS.hint"),
            style: .micro,
            color: DevTypeTheme.textTertiary,
            wrapping: true
        )

        let useForReadAloudRow = makeToggleRow(
            title: loc.s("prefs.voice.localTTS.useForReadAloud"),
            toggle: localTTSUseProviderSwitch,
            action: #selector(localTTSUseProviderSwitchChanged(_:))
        )

        let endpointLabel = DevTypeTheme.makeLabel(
            loc.s("prefs.voice.localTTS.endpointLabel"),
            style: .caption, weight: .medium,
            color: DevTypeTheme.textPrimary
        )

        localTTSEndpointField.translatesAutoresizingMaskIntoConstraints = false
        localTTSEndpointField.dtBindFont(style: .footnote)
        localTTSEndpointField.placeholderString = VoicePreferences.defaultLocalTTSEndpoint.absoluteString
        localTTSEndpointField.target = self
        localTTSEndpointField.action = #selector(localTTSEndpointChanged)
        localTTSEndpointField.delegate = self
        localTTSEndpointField.widthAnchor.constraint(greaterThanOrEqualToConstant: 240).isActive = true
        localTTSEndpointField.setAccessibilityLabel(loc.s("prefs.voice.localTTS.endpointLabel"))
        localTTSEndpointField.setAccessibilityTitleUIElement(endpointLabel)

        let probeButton = CapsuleButton(
            title: loc.s("prefs.voice.localTTS.checkReadiness"),
            symbol: "checkmark.circle",
            style: .secondary,
            target: self,
            action: #selector(checkLocalTTSReadinessClicked)
        )
        localTTSProbeButton = probeButton

        let statusPill = PillBadgeView(
            text: loc.s(LocalTTSReadinessDisplayState.idle.statusKey),
            tint: LocalTTSReadinessDisplayState.idle.tint,
            showsDot: false
        )
        statusPill.translatesAutoresizingMaskIntoConstraints = false
        localTTSStatusPill = statusPill

        let endpointRow = AdaptiveFlowRow(
            views: [localTTSEndpointField, probeButton, statusPill],
            horizontalSpacing: 8,
            rowSpacing: 8
        )
        localTTSEndpointRow = endpointRow

        localTTSModelField.translatesAutoresizingMaskIntoConstraints = false
        localTTSModelField.dtBindFont(style: .footnote)
        localTTSModelField.placeholderString = VoicePreferences.defaultLocalTTSModel
        localTTSModelField.target = self
        localTTSModelField.action = #selector(localTTSModelChanged)
        localTTSModelField.delegate = self
        localTTSModelField.widthAnchor.constraint(greaterThanOrEqualToConstant: 160).isActive = true
        localTTSModelField.setAccessibilityLabel(loc.s("prefs.voice.localTTS.modelLabel"))

        localTTSVoiceField.translatesAutoresizingMaskIntoConstraints = false
        localTTSVoiceField.dtBindFont(style: .footnote)
        localTTSVoiceField.placeholderString = VoicePreferences.defaultLocalTTSVoice
        localTTSVoiceField.target = self
        localTTSVoiceField.action = #selector(localTTSVoiceChanged)
        localTTSVoiceField.delegate = self
        localTTSVoiceField.widthAnchor.constraint(greaterThanOrEqualToConstant: 160).isActive = true
        localTTSVoiceField.setAccessibilityLabel(loc.s("prefs.voice.localTTS.voiceLabel"))

        let modelRow = makeLabeledControlRow(
            title: loc.s("prefs.voice.localTTS.modelLabel"),
            control: localTTSModelField,
            style: .caption,
            weight: .medium
        )
        let voiceRow = makeLabeledControlRow(
            title: loc.s("prefs.voice.localTTS.voiceLabel"),
            control: localTTSVoiceField,
            style: .caption,
            weight: .medium
        )

        let privacyNote = DevTypeTheme.makeLabel(
            loc.s("prefs.voice.localTTS.privacyNote"),
            style: .tiny,
            color: DevTypeTheme.textTertiary,
            wrapping: true
        )

        stackInCard(card, views: [
            hint,
            useForReadAloudRow,
            endpointLabel,
            endpointRow,
            modelRow,
            voiceRow,
            privacyNote
        ])
        return card
    }

    /// Validates and persists the loopback TTS endpoint string. Returns `true` when accepted.
    static func validateAndSaveLocalTTSEndpoint(_ rawText: String) -> URL? {
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let url = URL(string: trimmed),
              VoicePreferences.setLocalTTSEndpoint(url) else {
            return nil
        }
        return url
    }

    @objc private func localTTSEndpointChanged() {
        _ = commitLocalTTSEndpointField()
    }

    @discardableResult
    func commitLocalTTSEndpointField() -> Bool {
        let trimmed = localTTSEndpointField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let currentSaved = VoicePreferences.localTTSEndpoint.absoluteString
        if trimmed == currentSaved {
            localTTSEndpointField.stringValue = currentSaved
            if localTTSReadinessDisplayState == .invalidEndpoint {
                localTTSReadinessDisplayState = .idle
                applyLocalTTSReadinessPresentation()
            }
            return true
        }
        invalidateLocalTTSReadiness(resetPresentation: true)
        guard let url = Self.validateAndSaveLocalTTSEndpoint(trimmed) else {
            localTTSEndpointField.stringValue = trimmed
            localTTSReadinessDisplayState = .invalidEndpoint
            applyLocalTTSReadinessPresentation(announce: true)
            DevTypeAlert.warn(
                title: loc.s("prefs.voice.localTTS.endpointInvalid.title"),
                message: loc.s("prefs.voice.localTTS.endpointInvalid.message"),
                window: view.window
            )
            return false
        }
        localTTSEndpointField.stringValue = url.absoluteString
        localTTSReadinessDisplayState = .idle
        applyLocalTTSReadinessPresentation()
        return true
    }

    @objc private func localTTSModelChanged() {
        commitLocalTTSModelField()
    }

    func commitLocalTTSModelField() {
        let text = localTTSModelField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        VoicePreferences.localTTSModel = text
        localTTSModelField.stringValue = VoicePreferences.localTTSModel
    }

    @objc private func localTTSVoiceChanged() {
        commitLocalTTSVoiceField()
    }

    func commitLocalTTSVoiceField() {
        let text = localTTSVoiceField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        VoicePreferences.localTTSVoice = text
        localTTSVoiceField.stringValue = VoicePreferences.localTTSVoice
    }

    @objc private func checkLocalTTSReadinessClicked() {
        commitLocalTTSModelField()
        commitLocalTTSVoiceField()
        guard commitLocalTTSEndpointField() else { return }
        refreshLocalTTSReadiness()
    }

    func refreshLocalTTSReadiness() {
        let endpoint = VoicePreferences.localTTSEndpoint
        let request = localTTSReadinessRefresh.begin(endpoint: endpoint)
        localTTSReadinessTask?.cancel()
        localTTSReadinessDisplayState = .checking
        localTTSProbeButton?.isEnabled = false
        applyLocalTTSReadinessPresentation()

        localTTSReadinessTask = Task { [weak self] in
            let provider = LocalNeuralTTSProvider(endpointURL: endpoint)
            let readiness = await provider.probe()
            guard !Task.isCancelled else { return }
            await MainActor.run { [weak self] in
                guard let self,
                      self.localTTSReadinessRefresh.claim(
                          request,
                          currentEndpoint: VoicePreferences.localTTSEndpoint
                      ) else { return }
                self.applyLocalTTSReadinessResult(readiness)
            }
        }
    }

    func applyLocalTTSReadinessResult(_ readiness: ProviderReadiness) {
        localTTSReadinessTask = nil
        localTTSProbeButton?.isEnabled = true
        localTTSReadinessDisplayState = LocalTTSReadinessDisplayState.resolve(readiness)
        applyLocalTTSReadinessPresentation(announce: true)
    }

    func invalidateLocalTTSReadiness(resetPresentation: Bool) {
        localTTSReadinessTask?.cancel()
        localTTSReadinessTask = nil
        localTTSReadinessRefresh.invalidate()
        guard resetPresentation else { return }
        localTTSProbeButton?.isEnabled = true
        localTTSReadinessDisplayState = .idle
        applyLocalTTSReadinessPresentation()
    }

    @objc func localTTSUseProviderSwitchChanged(_ sender: NSSwitch) {
        guard isSpeechSynthesisEnabledForPreview else {
            applyLocalTTSActiveProviderPresentation()
            return
        }
        clearSpeechPreviewError()
        VoicePreferences.speechSynthesisProvider = sender.state == .on ? .localNeuralTTS : .appleSpeech
        if let index = VoicePreferences.SpeechSynthesisProvider.allCases.firstIndex(
            of: VoicePreferences.speechSynthesisProvider
        ) {
            voiceSpeechProviderControl.selectedSegment = index
        }
        NotificationCenter.default.post(name: .devTypePreferencesChanged, object: nil)
        restartSpeechPreviewIfActive(debounced: false)
    }

    func applyLocalTTSActiveProviderPresentation() {
        let isLocalTTS = VoicePreferences.speechSynthesisProvider == .localNeuralTTS
        localTTSUseProviderSwitch.state = isLocalTTS ? .on : .off
    }

    func applyLocalTTSReadinessPresentation(announce: Bool = false) {
        let state = localTTSReadinessDisplayState
        let text = loc.s(state.statusKey)
        localTTSStatusPill?.update(text: text, tint: state.tint)
        localTTSStatusPill?.setAccessibilityLabel(text)
        localTTSEndpointRow?.invalidateLayout()
        if announce, state != .idle {
            statusAnnouncer.announce(text, priority: .medium, deduplicate: false)
        }
    }
}
