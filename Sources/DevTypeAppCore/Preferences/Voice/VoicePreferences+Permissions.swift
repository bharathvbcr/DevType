import AppKit
import ExpanderEngine

// MARK: - Dictation Setup card

/// The first card answers one question: can I dictate now? It lists only what is missing, each
/// with the button that deals with it, plus the two permissions and a microphone test.
extension VoicePreferencesViewController {

    func makeVoiceSetupCard() -> GlassCardView {
        let card = makeCard(title: loc.s("prefs.voice.permission.card"), symbol: "mic.fill")

        voiceSetupHeadline.translatesAutoresizingMaskIntoConstraints = false
        let hint = DevTypeTheme.makeLabel(
            loc.s("prefs.voice.permission.hint"),
            style: .micro,
            color: DevTypeTheme.textTertiary,
            wrapping: true
        )
        hint.translatesAutoresizingMaskIntoConstraints = false

        let permissions = PreferenceRowView()
        permissions.translatesAutoresizingMaskIntoConstraints = false
        permissions.addSubview(voicePermissionsSection)
        NSLayoutConstraint.activate([
            voicePermissionsSection.topAnchor.constraint(equalTo: permissions.topAnchor, constant: 4),
            voicePermissionsSection.leadingAnchor.constraint(equalTo: permissions.leadingAnchor),
            voicePermissionsSection.trailingAnchor.constraint(equalTo: permissions.trailingAnchor),
            voicePermissionsSection.bottomAnchor.constraint(equalTo: permissions.bottomAnchor, constant: -4)
        ])
        voicePermissionsSection.onOpenSettings = { [weak self] kind in self?.openVoicePrivacySettings(for: kind) }
        voicePermissionsSection.onRequestFinished = { [weak self] result in
            guard let self else { return }
            self.statusAnnouncer.announce(result)
            self.reload()
        }

        voicePermissionsSection.onStatusChanged = { [weak self] change in
            self?.statusAnnouncer.announce(change, deduplicate: false)
        }

        voiceMicrophoneRow.onToggleTest = { [weak self] in self?.toggleMicrophoneTest() }
        voiceMicrophoneRow.onOpenSoundSettings = { [weak self] in self?.setupEnvironment.openSoundSettings() }
        // Dictation waits for the audio channel, so the test has to give it back first.
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(liveDictationWillStart),
            name: .devTypeVoiceLiveDictationWillStart,
            object: nil
        )

        let steps = [voiceEngineStepRow, voiceTextDeliveryStepRow, voiceShortcutStepRow]
        for step in steps {
            step.onAction = { [weak self] in self?.performVoiceSetupAction($0) }
        }

        var views: [NSView] = [
            voiceSetupHeadline, hint, permissions, DevTypeTheme.makeHairline(), voiceMicrophoneRow
        ]
        views.append(contentsOf: steps as [NSView])
        stackInCard(card, views: views)
        refreshVoiceSetup()
        return card
    }

    // MARK: Readiness

    /// Recomputes the card from state other refreshes already gathered. Starts no probe itself, so
    /// it is safe to call from each of them.
    func refreshVoiceSetup() {
        let engine = VoicePreferences.transcriptionEngine
        let permissions = setupEnvironment.permissionStatus()
        voicePermissionsSection.refresh()
        voiceMicrophoneRow.update(
            device: setupEnvironment.inputDevice(),
            canTest: permissions.microphone == .authorized
        )

        let readiness = VoiceSetupReadiness.resolve(
            engine: engine,
            microphone: permissions.microphoneStatus,
            speech: permissions.speechStatus,
            liveRecognitionRequested: VoicePreferences.liveDeliveryMode.usesLiveRecognition,
            engineAsset: voiceEngineAsset(for: engine, speech: permissions.speechStatus),
            shortcutState: setupEnvironment.shortcutState(),
            canDeliverText: setupEnvironment.canDeliverText()
        )
        let selectedModelID = VoicePreferences.whisperModel
        let engineRow = voiceEngineStatus(for: engine, speechAuthorization: permissions.speechStatus)
        presentVoiceSetup(VoiceSetupPresentation.make(
            readiness,
            names: VoiceSetupPresentation.Names(
                engine: loc.s(engine.localizationKey),
                language: dictationLanguageDisplayName,
                whisperModel: WhisperModelCatalog.descriptor(for: selectedModelID)?.displayName ?? selectedModelID,
                unavailableDetail: engineRow.detail ?? engineRow.text
            ),
            loc: loc
        ))
    }

    func presentVoiceSetup(_ presentation: VoiceSetupPresentation) {
        let hadFocus = [voiceEngineStepRow, voiceTextDeliveryStepRow, voiceShortcutStepRow]
            .contains { $0.button.window?.firstResponder === $0.button }

        voiceSetupHeadline.stringValue = presentation.headline
        voiceSetupHeadline.textColor = Self.tint(for: presentation.overall)
        voiceEngineStepRow.present(presentation.engineStep, loc: loc)
        voiceTextDeliveryStepRow.present(presentation.textDeliveryStep, loc: loc)
        voiceShortcutStepRow.present(presentation.shortcutStep, loc: loc)
        // The step the user just finished is gone, and its button must not keep the keyboard.
        if hadFocus, let window = view.window,
           (window.firstResponder as? NSView)?.isHiddenOrHasHiddenAncestor == true {
            window.makeFirstResponder(voiceModelPopup)
        }

        // Every app activation runs through here and passes through "checking". Only a verdict that
        // differs from the last one is news.
        guard presentation.overall != .checking else { return }
        if let last = lastVoiceSetupVerdict, last != presentation.headline {
            statusAnnouncer.announce(presentation.headline, deduplicate: false)
        }
        lastVoiceSetupVerdict = presentation.headline
    }

    private static func tint(for overall: VoiceSetupReadiness.Overall) -> NSColor {
        switch overall {
        case .ready: return DevTypeTheme.statusGreen
        case .checking: return DevTypeTheme.textSecondary
        case .needsAction, .blocked: return DevTypeTheme.statusOrange
        }
    }

    private func voiceEngineAsset(
        for engine: TranscriptionEngine,
        speech: SpeechAuthorization.Status
    ) -> VoiceSetupReadiness.EngineAsset {
        switch engine {
        case .gemini:
            return .init(gemini: geminiCredential, hasConsent: VoicePreferences.hasCloudAudioConsent)
        case .whisperLocal:
            return .init(
                whisper: whisperModelStatus,
                isDownloading: operationCenter.isRunning(.whisperModelDownload),
                fit: whisperLanguageFit
            )
        case .localLLM, .appleSpeech:
            return .init(
                apple: AppleSpeechReadinessDisplayState.resolve(
                    authorization: speech,
                    providerReadiness: appleSpeechReadiness
                ),
                isInstalling: operationCenter.isRunning(.appleSpeechInstall)
            )
        }
    }

    /// Auto-detect and System Default both mean the Mac's own language to Apple Speech.
    var dictationLanguageDisplayName: String {
        DictationLanguage
            .locale(VoicePreferences.dictationLanguage.resolvedLocale().identifier)
            .localizedLocaleDisplayName()
    }

    // MARK: Actions

    /// Every branch starts something the user asked for or moves to the control that does it. None
    /// grants consent or saves a key.
    func performVoiceSetupAction(_ action: VoiceSetupPresentation.Action) {
        switch action {
        case .downloadWhisperModel: startSelectedWhisperModelDownload()
        case .useMultilingualWhisperModel: useMultilingualWhisperModel()
        case .installAppleSpeech: installAppleSpeechAssets()
        case .enterAPIKey: revealAndFocus(geminiAPIKeyField)
        case .reviewConsent: revealAndFocus(geminiCloudConsentSwitch)
        case .tryAgain: reload()
        case .chooseEngine: revealAndFocus(voiceModelPopup)
        case .chooseShortcut:
            if let voiceShortcutRecorder { revealAndFocus(voiceShortcutRecorder) }
        case .turnOnShortcuts: turnOnKeyboardShortcuts()
        case .fixPermissions: setupEnvironment.openPermissionRecovery()
        }
    }

    private func revealAndFocus(_ control: NSView) {
        control.scrollToVisible(control.bounds.insetBy(dx: 0, dy: -40))
        view.window?.makeFirstResponder(control)
    }

    private func openVoicePrivacySettings(for kind: PermissionKind) {
        setupEnvironment.openPrivacySettings(kind) { [weak self] didOpen in
            guard let self, !didOpen else { return }
            ToastPanel.show(
                PermissionCopy.localized(using: self.loc).settingsOpenFailureMessage(for: kind),
                symbol: "exclamationmark.triangle.fill",
                tone: .warning
            )
        }
    }

    // MARK: Microphone test

    /// The same button starts and stops. Cancelling the task is what ends the test.
    func toggleMicrophoneTest() {
        if let voiceMicrophoneTestTask {
            voiceMicrophoneTestTask.cancel()
            return
        }
        guard !setupEnvironment.isDictationActive() else {
            finishMicrophoneTest(.busy)
            return
        }
        voiceMicrophoneTestGeneration += 1
        let generation = voiceMicrophoneTestGeneration
        let run = setupEnvironment.runMicrophoneTest
        // The row's text is silent to VoiceOver, and speech from the speakers would count as sound.
        // So VoiceOver says when to speak first, and the microphone opens after that.
        let announce = setupEnvironment.isVoiceOverRunning() ? setupEnvironment.announceBeforeListening : nil
        let instruction = loc.s("prefs.voice.mic.speakNow")
        voiceMicrophoneRow.present(.testing)
        voiceMicrophoneTestTask = Task { @MainActor [weak self] in
            if let announce {
                await announce(instruction)
                guard self?.mayOpenMicrophone(generation: generation) == true else { return }
            }
            let outcome = await run { [weak self] level in
                Task { @MainActor [weak self] in
                    guard let self, self.voiceMicrophoneTestGeneration == generation else { return }
                    // Another tab hides this pane, and Stop with it, without closing the window.
                    guard !self.view.isHiddenOrHasHiddenAncestor else { return self.cancelMicrophoneTest() }
                    self.voiceMicrophoneRow.showLevel(level)
                }
            }
            guard let self, self.voiceMicrophoneTestGeneration == generation else { return }
            self.voiceMicrophoneTestTask = nil
            self.finishMicrophoneTest(outcome)
        }
    }

    /// Whether a test that waited for VoiceOver is still wanted. Stop, another tab and dictation can
    /// all come during the wait.
    private func mayOpenMicrophone(generation: Int) -> Bool {
        guard voiceMicrophoneTestGeneration == generation else { return false }
        if Task.isCancelled {
            voiceMicrophoneTestTask = nil
            finishMicrophoneTest(.stopped)
            return false
        }
        if view.isHiddenOrHasHiddenAncestor {
            cancelMicrophoneTest()
            return false
        }
        if setupEnvironment.isDictationActive() {
            voiceMicrophoneTestTask = nil
            finishMicrophoneTest(.busy)
            return false
        }
        return true
    }

    private func finishMicrophoneTest(_ outcome: MicrophoneLevelTester.Outcome) {
        voiceMicrophoneRow.present(.finished(outcome))
        // The microphone is closed by now, so VoiceOver cannot be heard as the user's voice.
        statusAnnouncer.announce(voiceMicrophoneRow.resultText, deduplicate: false)
        refreshVoiceSetup()
    }

    /// Ends a test without a verdict, because nobody is waiting for one any more.
    func cancelMicrophoneTest() {
        guard let task = voiceMicrophoneTestTask else { return }
        voiceMicrophoneTestGeneration += 1
        voiceMicrophoneTestTask = nil
        task.cancel()
        voiceMicrophoneRow.present(.idle)
    }

    @objc private func liveDictationWillStart() {
        cancelMicrophoneTest()
    }
}
