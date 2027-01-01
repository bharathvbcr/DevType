import AppKit
import ExpanderEngine

/// Reusable AppKit playback and inline re-transcription component shared across
/// `DictationHistoryWindowController`, `RecoveredDictationWindowController`, and
/// `VoiceRecoveryPopoverViewController`.
///
/// Wraps `DictationAudioPlayer` and `VoiceSessionCoordinator.shared.retranscribe`,
/// enforces cloud-audio consent before invoking cloud engines, handles unfinalized
/// crash-truncated `capture.caf` files without crashing or deleting the session, and
/// stops playback / cancels re-transcription when `.devTypeVoiceLiveDictationWillStart` fires.
@MainActor
final class VoiceAudioRecoveryView: NSView {
    enum Style {
        /// Full bar with playback controls, engine/tone selectors, and Re-transcribe button.
        case standard
        /// Compact bar for anchored popovers with playback controls and Re-transcribe button.
        case compact
    }

    typealias RetranscribeHandler = @Sendable (
        RecoverableVoiceSession,
        TranscriptionEngine,
        DictationTone
    ) async throws -> VoiceSessionCoordinator.RetranscriptionResult

    // MARK: - Dependencies

    let audioPlayer: DictationAudioPlayer
    private let style: Style
    private let retranscribeHandler: RetranscribeHandler
    private let loc: LocalizationManager
    private let accessibilityCoordinator: VoiceWindowAccessibilityCoordinator?

    // MARK: - State

    private(set) var session: RecoverableVoiceSession?
    private(set) var isRetranscribing = false
    private(set) var audioDecodeFailed = false
    private var retranscriptionTask: Task<Void, Never>?
    private var liveDictationObserver: NSObjectProtocol?

    var retranscribeTaskForTesting: Task<Void, Never>? { retranscriptionTask }

    var onRetranscriptionStateChanged: ((Bool) -> Void)?
    var onRetranscriptionSucceeded: ((VoiceSessionCoordinator.RetranscriptionResult) -> Void)?

    // MARK: - UI Controls

    private let playbackBar = ThemedSurfaceView(
        background: { DevTypeTheme.editorWellBackground },
        border: { DevTypeTheme.hairline },
        borderWidth: 1,
        cornerRadius: DevTypeTheme.Radius.control
    )
    let playPauseButton = NSButton()
    let scrubSlider = NSSlider()
    let playbackTimeLabel = DevTypeTheme.makeLabel(
        "0:00 / 0:00",
        style: .caption2,
        family: .monospacedDigit,
        color: DevTypeTheme.textSecondary
    )
    private let noAudioLabel = DevTypeTheme.makeLabel(
        "",
        style: .caption2,
        color: DevTypeTheme.textTertiary
    )

    let enginePopup = DevTypeTheme.makePopUpButton()
    let tonePopup = DevTypeTheme.makePopUpButton()
    let retranscribeButton: CapsuleButton
    private let retranscribeSpinner = NSProgressIndicator()
    let retranscribeFlowRow: AdaptiveFlowRow
    let retranscribeStatusLabel = DevTypeTheme.makeLabel(
        "",
        style: .caption2,
        color: DevTypeTheme.textSecondary,
        wrapping: true
    )

    var focusableSections: [[NSView]] {
        switch style {
        case .standard:
            return [
                [playPauseButton, scrubSlider],
                [enginePopup, tonePopup, retranscribeButton]
            ]
        case .compact:
            return [
                [playPauseButton, scrubSlider],
                [retranscribeButton]
            ]
        }
    }

    // MARK: - Init

    init(
        style: Style = .standard,
        audioPlayer: DictationAudioPlayer? = nil,
        retranscribeHandler: RetranscribeHandler? = nil,
        localization: LocalizationManager = .shared,
        accessibilityCoordinator: VoiceWindowAccessibilityCoordinator? = nil
    ) {
        self.style = style
        self.audioPlayer = audioPlayer ?? DictationAudioPlayer()
        self.retranscribeHandler = retranscribeHandler ?? { session, engine, tone in
            try await VoiceSessionCoordinator.shared.retranscribe(
                session: session,
                engine: engine,
                tone: tone
            )
        }
        self.loc = localization
        self.accessibilityCoordinator = accessibilityCoordinator

        let retranscribeBtn = CapsuleButton(
            title: localization.s("voice.history.retranscribe"),
            symbol: "arrow.clockwise",
            style: .secondary,
            target: nil,
            action: nil
        )
        retranscribeBtn.controlSize = .small
        self.retranscribeButton = retranscribeBtn

        let flowViews: [NSView]
        switch style {
        case .standard:
            flowViews = [enginePopup, tonePopup, retranscribeBtn, retranscribeSpinner]
        case .compact:
            flowViews = [retranscribeBtn, retranscribeSpinner]
        }
        self.retranscribeFlowRow = AdaptiveFlowRow(
            views: flowViews,
            horizontalSpacing: 8,
            rowSpacing: 8
        )

        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false

        buildUI()
        bindAudioPlayer()
        installLiveDictationObserver()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        if let liveDictationObserver {
            NotificationCenter.default.removeObserver(liveDictationObserver)
        }
    }

    // MARK: - Setup

    private func buildUI() {
        playbackBar.translatesAutoresizingMaskIntoConstraints = false

        playPauseButton.translatesAutoresizingMaskIntoConstraints = false
        playPauseButton.bezelStyle = .texturedRounded
        playPauseButton.image = NSImage(
            systemSymbolName: "play.fill",
            accessibilityDescription: loc.s("voice.history.play")
        )
        playPauseButton.target = self
        playPauseButton.action = #selector(togglePlayPauseTapped)
        playPauseButton.setAccessibilityLabel(loc.s("voice.history.play"))

        scrubSlider.translatesAutoresizingMaskIntoConstraints = false
        scrubSlider.minValue = 0
        scrubSlider.maxValue = 1
        scrubSlider.doubleValue = 0
        scrubSlider.isContinuous = true
        scrubSlider.target = self
        scrubSlider.action = #selector(scrubSliderChanged(_:))
        scrubSlider.setAccessibilityLabel(loc.s("voice.history.scrubber"))

        playbackTimeLabel.translatesAutoresizingMaskIntoConstraints = false
        noAudioLabel.translatesAutoresizingMaskIntoConstraints = false
        noAudioLabel.stringValue = loc.s("voice.history.noAudio")
        noAudioLabel.isHidden = true

        playbackBar.addSubview(playPauseButton)
        playbackBar.addSubview(scrubSlider)
        playbackBar.addSubview(playbackTimeLabel)
        playbackBar.addSubview(noAudioLabel)

        playbackBar.dtBindHeight(base: 42)
        NSLayoutConstraint.activate([
            playPauseButton.leadingAnchor.constraint(equalTo: playbackBar.leadingAnchor, constant: 10),
            playPauseButton.centerYAnchor.constraint(equalTo: playbackBar.centerYAnchor),
            playPauseButton.widthAnchor.constraint(equalToConstant: 32),

            scrubSlider.leadingAnchor.constraint(equalTo: playPauseButton.trailingAnchor, constant: 10),
            scrubSlider.centerYAnchor.constraint(equalTo: playbackBar.centerYAnchor),
            scrubSlider.trailingAnchor.constraint(equalTo: playbackTimeLabel.leadingAnchor, constant: -10),

            playbackTimeLabel.trailingAnchor.constraint(equalTo: playbackBar.trailingAnchor, constant: -12),
            playbackTimeLabel.centerYAnchor.constraint(equalTo: playbackBar.centerYAnchor),

            noAudioLabel.leadingAnchor.constraint(equalTo: playbackBar.leadingAnchor, constant: 12),
            noAudioLabel.trailingAnchor.constraint(lessThanOrEqualTo: playbackBar.trailingAnchor, constant: -12),
            noAudioLabel.centerYAnchor.constraint(equalTo: playbackBar.centerYAnchor)
        ])

        enginePopup.translatesAutoresizingMaskIntoConstraints = false
        enginePopup.removeAllItems()
        for engine in TranscriptionEngine.allCases {
            enginePopup.addItem(withTitle: loc.s(engine.localizationKey))
            enginePopup.lastItem?.representedObject = engine.rawValue
        }
        enginePopup.setAccessibilityLabel(loc.s("voice.history.engine"))

        tonePopup.translatesAutoresizingMaskIntoConstraints = false
        tonePopup.removeAllItems()
        for tone in DictationTone.allCases {
            tonePopup.addItem(withTitle: loc.s(tone.localizationKey))
            tonePopup.lastItem?.representedObject = tone.rawValue
        }
        tonePopup.setAccessibilityLabel(loc.s("prefs.voice.tone"))

        retranscribeButton.target = self
        retranscribeButton.action = #selector(retranscribeTapped)

        retranscribeSpinner.style = .spinning
        retranscribeSpinner.controlSize = .small
        retranscribeSpinner.isDisplayedWhenStopped = false
        retranscribeSpinner.translatesAutoresizingMaskIntoConstraints = false
        retranscribeSpinner.setAccessibilityLabel(loc.s("voice.history.retranscribe.spinner.ax"))

        retranscribeStatusLabel.translatesAutoresizingMaskIntoConstraints = false
        retranscribeStatusLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        retranscribeStatusLabel.isHidden = true

        let stack = NSStackView(views: [playbackBar, retranscribeFlowRow, retranscribeStatusLabel])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = style == .compact ? 8 : 10
        stack.detachesHiddenViews = true
        stack.translatesAutoresizingMaskIntoConstraints = false

        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),

            playbackBar.leadingAnchor.constraint(equalTo: stack.leadingAnchor),
            playbackBar.trailingAnchor.constraint(equalTo: stack.trailingAnchor),

            retranscribeFlowRow.leadingAnchor.constraint(equalTo: stack.leadingAnchor),
            retranscribeFlowRow.trailingAnchor.constraint(equalTo: stack.trailingAnchor),

            retranscribeStatusLabel.leadingAnchor.constraint(equalTo: stack.leadingAnchor),
            retranscribeStatusLabel.trailingAnchor.constraint(equalTo: stack.trailingAnchor)
        ])
    }

    private func bindAudioPlayer() {
        audioPlayer.onStateChange = { [weak self] state in
            self?.applyPlaybackState(state)
        }
    }

    private func installLiveDictationObserver() {
        liveDictationObserver = NotificationCenter.default.addObserver(
            forName: .devTypeVoiceLiveDictationWillStart,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            // queue: .main runs this on the main thread; stop playback before the post returns,
            // so live capture never starts while recovery audio is still playing.
            MainActor.assumeIsolated {
                self?.handleLiveDictationWillStart()
            }
        }
    }

    // MARK: - Public API

    func configure(session: RecoverableVoiceSession?, resetAudio: Bool = true) {
        let didChangeSession = self.session?.id != session?.id
        if didChangeSession {
            audioPlayer.stop()
            cancelRetranscription()
        }
        self.session = session
        audioDecodeFailed = false
        if didChangeSession || resetAudio {
            setRetranscribeStatus("", isError: false)
        }

        guard let session else {
            playPauseButton.isHidden = true
            scrubSlider.isHidden = true
            playbackTimeLabel.isHidden = true
            noAudioLabel.stringValue = loc.s("voice.history.noAudio")
            noAudioLabel.isHidden = false
            applyPlaybackState(audioPlayer.state)
            updateControlStates()
            return
        }

        if didChangeSession || resetAudio {
            selectEnginePopup(matching: session.snapshot.effectiveSpeechProvider.id)
            selectTonePopup(
                matching: session.snapshot.toneCategory,
                policy: session.snapshot.correctionPolicy
            )
        }

        let hasAudioFile = session.audioFileURL != nil
        if let audioURL = session.audioFileURL {
            if didChangeSession || resetAudio {
                let loaded = audioPlayer.load(url: audioURL)
                audioDecodeFailed = !loaded
            } else {
                audioDecodeFailed = audioPlayer.state.loadedURL == nil
            }
        } else {
            if didChangeSession || resetAudio {
                _ = audioPlayer.load(url: nil)
            }
            audioDecodeFailed = false
        }

        let showPlaybackControls = hasAudioFile && !audioDecodeFailed
        playPauseButton.isHidden = !showPlaybackControls
        scrubSlider.isHidden = !showPlaybackControls
        playbackTimeLabel.isHidden = !showPlaybackControls
        noAudioLabel.stringValue = loc.s("voice.history.noAudio")
        noAudioLabel.isHidden = showPlaybackControls

        if audioDecodeFailed {
            setRetranscribeStatus(loc.s("voice.recovery.audioDecodeFailed"), isError: true)
        }

        applyPlaybackState(audioPlayer.state)
        updateControlStates()
    }

    func handleLiveDictationWillStart() {
        audioPlayer.stopPlaybackOnly()
        cancelRetranscription()
    }

    func stopAndCleanup() {
        audioPlayer.stop()
        cancelRetranscription()
    }

    func cancelRetranscription() {
        retranscriptionTask?.cancel()
        retranscriptionTask = nil
        if isRetranscribing {
            isRetranscribing = false
            retranscribeSpinner.dtBindIndeterminateProgress(isRunning: false)
            updateControlStates()
            onRetranscriptionStateChanged?(false)
        }
    }

    func setRetranscribeStatus(_ text: String, isError: Bool) {
        retranscribeStatusLabel.stringValue = text
        retranscribeStatusLabel.textColor = isError ? DevTypeTheme.statusOrange : DevTypeTheme.textSecondary
        retranscribeStatusLabel.isHidden = text.isEmpty
    }

    func updateControlStates() {
        let canUseAudio = session?.audioFileURL != nil && !audioDecodeFailed
        enginePopup.isEnabled = canUseAudio && !isRetranscribing
        tonePopup.isEnabled = canUseAudio && !isRetranscribing
        retranscribeButton.isEnabled = canUseAudio && !isRetranscribing
    }

    // MARK: - Playback Actions

    private func applyPlaybackState(_ state: DictationAudioPlayer.State) {
        let hasLoadedAudio = state.loadedURL != nil
        playPauseButton.isEnabled = hasLoadedAudio
        scrubSlider.isEnabled = hasLoadedAudio && state.duration > 0

        let symbol = state.isPlaying ? "pause.fill" : "play.fill"
        let label = loc.s(state.isPlaying ? "voice.history.pause" : "voice.history.play")
        playPauseButton.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)
        playPauseButton.setAccessibilityLabel(label)

        scrubSlider.minValue = 0
        scrubSlider.maxValue = max(0.01, state.duration)
        scrubSlider.doubleValue = min(state.currentTime, scrubSlider.maxValue)
        playbackTimeLabel.stringValue = "\(DictationAudioPlayer.formatTime(state.currentTime)) / \(DictationAudioPlayer.formatTime(state.duration))"
    }

    @objc private func togglePlayPauseTapped() {
        _ = audioPlayer.togglePlayPause()
    }

    @objc private func scrubSliderChanged(_ sender: NSSlider) {
        audioPlayer.seek(to: sender.doubleValue)
    }

    // MARK: - Re-transcription

    @objc func retranscribeTapped() {
        guard let session,
              session.audioFileURL != nil,
              !audioDecodeFailed,
              !isRetranscribing else {
            return
        }
        let engine = selectedEngine()
        let tone = selectedTone()

        if engine.uploadsRecordedAudio && !VoicePreferences.hasCloudAudioConsent {
            DevTypeAlert.confirm(
                title: loc.s("voice.cloudConsent.title"),
                message: loc.s("voice.cloudConsent.message"),
                confirmTitle: loc.s("voice.cloudConsent.allow"),
                style: .informational,
                window: window,
                onCancel: { [weak self] in
                    guard let self else { return }
                    self.setRetranscribeStatus(
                        self.loc.s("voice.history.retranscribe.consentRequired"),
                        isError: true
                    )
                    self.accessibilityCoordinator?.announceRetranscription(.consentRequired)
                },
                onConfirm: { [weak self] in
                    VoicePreferences.hasCloudAudioConsent = true
                    PreferencesWindowController.shared.refreshPermissionState()
                    self?.beginRetranscription(session: session, engine: engine, tone: tone)
                }
            )
            return
        }

        beginRetranscription(session: session, engine: engine, tone: tone)
    }

    private func beginRetranscription(
        session: RecoverableVoiceSession,
        engine: TranscriptionEngine,
        tone: DictationTone
    ) {
        cancelRetranscription()
        audioPlayer.stopPlaybackOnly()

        isRetranscribing = true
        retranscribeSpinner.dtBindIndeterminateProgress(isRunning: true)
        setRetranscribeStatus(loc.s("voice.history.retranscribe.running"), isError: false)
        accessibilityCoordinator?.announceRetranscription(.started)
        updateControlStates()
        onRetranscriptionStateChanged?(true)

        let handler = retranscribeHandler
        retranscriptionTask = Task { @MainActor [weak self] in
            do {
                let result = try await handler(session, engine, tone)
                guard let self, !Task.isCancelled else { return }
                self.isRetranscribing = false
                self.retranscribeSpinner.dtBindIndeterminateProgress(isRunning: false)
                self.retranscriptionTask = nil
                let providerName = result.resolvedSpeechProvider.displayName
                self.setRetranscribeStatus(
                    self.loc.s("voice.history.retranscribe.done", providerName),
                    isError: false
                )
                self.accessibilityCoordinator?.announceRetranscription(
                    .completed(providerName: providerName)
                )
                self.updateControlStates()
                self.onRetranscriptionStateChanged?(false)
                self.onRetranscriptionSucceeded?(result)
            } catch is CancellationError {
                guard let self else { return }
                self.isRetranscribing = false
                self.retranscribeSpinner.dtBindIndeterminateProgress(isRunning: false)
                self.retranscriptionTask = nil
                self.updateControlStates()
                self.onRetranscriptionStateChanged?(false)
            } catch is CloudAudioConsentRequiredError {
                guard let self else { return }
                self.isRetranscribing = false
                self.retranscribeSpinner.dtBindIndeterminateProgress(isRunning: false)
                self.retranscriptionTask = nil
                self.setRetranscribeStatus(
                    self.loc.s("voice.history.retranscribe.consentRequired"),
                    isError: true
                )
                self.accessibilityCoordinator?.announceRetranscription(.consentRequired)
                self.updateControlStates()
                self.onRetranscriptionStateChanged?(false)
            } catch {
                guard let self else { return }
                self.isRetranscribing = false
                self.retranscribeSpinner.dtBindIndeterminateProgress(isRunning: false)
                self.retranscriptionTask = nil
                self.setRetranscribeStatus(
                    self.loc.s("voice.history.retranscribe.failed"),
                    isError: true
                )
                self.accessibilityCoordinator?.announceRetranscription(.failed)
                self.updateControlStates()
                self.onRetranscriptionStateChanged?(false)
            }
        }
    }

    // MARK: - Helpers

    private func selectedEngine() -> TranscriptionEngine {
        if style == .standard,
           let raw = enginePopup.selectedItem?.representedObject as? String,
           let engine = TranscriptionEngine(rawValue: raw) {
            return engine
        }
        return VoicePreferences.effectiveEngine
    }

    private func selectedTone() -> DictationTone {
        if style == .standard,
           let raw = tonePopup.selectedItem?.representedObject as? String,
           let tone = DictationTone(rawValue: raw) {
            return tone
        }
        return VoicePreferences.tone
    }

    private func selectEnginePopup(matching providerID: String) {
        let engine: TranscriptionEngine
        switch providerID {
        case VoiceSessionSnapshotFactory.ProviderID.gemini:
            engine = .gemini
        case VoiceSessionSnapshotFactory.ProviderID.whisperServer,
             VoiceSessionSnapshotFactory.ProviderID.whisperInProcess:
            engine = .whisperLocal
        default:
            engine = VoicePreferences.effectiveEngine
        }
        if let idx = TranscriptionEngine.allCases.firstIndex(of: engine) {
            enginePopup.selectItem(at: idx)
        }
    }

    private func selectTonePopup(matching category: ToneCategory, policy: CorrectionPolicy) {
        let tone: DictationTone
        if policy.tone == .exact {
            tone = .verbatim
        } else {
            switch category {
            case .email: tone = .email
            case .personalChat, .workChat: tone = .chat
            case .code: tone = .code
            case .neutral: tone = .natural
            }
        }
        if let idx = DictationTone.allCases.firstIndex(of: tone) {
            tonePopup.selectItem(at: idx)
        }
    }
}
