import AppKit
import DevTypeSafety
import QuartzCore
import ExpanderEngine

/// Actionable follow-up attached to a transient Voice HUD error state.
public enum VoiceHUDActionKind: Equatable, Sendable {
    case recoverTranscript(sessionID: VoiceSessionID, characterCount: Int, recordedAt: Date)
    case aiErrorDetails(title: String, message: String, canRetry: Bool)
}

/// State of the floating Voice HUD.
public enum VoiceHUDState: Equatable, Sendable {
    case listening(modelName: String, mode: DictationMode = .handsFree)
    case streaming(transcript: String, modelName: String, mode: DictationMode = .handsFree)
    case transcribing(modelName: String)
    case speaking(
        text: String,
        progress: SpeechSynthesisProgress,
        isPaused: Bool = false,
        voiceName: String
    )
    case success(text: String, diffSegments: [TranscriptDiffEngine.Segment]? = nil)
    case error(message: String, action: VoiceHUDActionKind? = nil)
}

/// Floating dictation HUD: Liquid Glass on macOS 26+, material fallback below.
/// Non-activating — never steals key focus from the field receiving dictation.
@MainActor
public final class VoiceHUDPanel: NSPanel {
    public static let shared = VoiceHUDPanel()

    public override var canBecomeKey: Bool { false }
    public override var canBecomeMain: Bool { false }

    private let blobContainer: LiquidGlassBlobHUDView
    private let fluidWaveView = FluidWaveVisualizerView()
    private let micImageView: NSImageView
    private let stateLabel: NSTextField
    private let modeBadgeView: PillBadgeView
    private let timerLabel: NSTextField
    private let transcriptLabel: NSTextField
    private enum AnnouncedState: Equatable {
        case listening
        case transcribing
        case success(String)
        case error(String)
    }

    private let clipboardWriter: (String) -> Bool
    private let announcer: (String, NSAccessibilityPriorityLevel) -> Void
    private var lastAnnouncedState: AnnouncedState?
    /// Full user-authored/result text. The label is only a bounded visual preview and may
    /// truncate or render a diff, so user actions must never read their payload back from it.
    private var canonicalTranscript = ""
    private var dismissWorkItem: DispatchWorkItem?
    private var dismissGeneration: UInt64 = 0
    /// Non-nil only while the HUD represents a terminal state eligible for auto-dismiss.
    private var terminalDismissDelay: TimeInterval?
    private var currentModelName: String = "Apple Speech"
    public private(set) var currentDictationMode: DictationMode = .handsFree
    private var pendingTargetSize: CGSize?
    private var pendingMeasureText: String?
    private var isResizeScheduled = false
    /// Set once the transcript has filled the HUD. Later partials at least that long
    /// reuse the size and do not measure again.
    private var hudStreamingMemory: LiquidBlobGeometry.StreamingHUDMemory?
    private var usesRealGlass = false

    private var isPinned = false
    private var isCompactMode = false
    private var isSpeakingMode = false
    private var recordingTimer: DispatchSourceTimer?
    private var elapsedSeconds = 0

    private var lockBtn: NSButton!
    private var escHintBadge: NSView!

    /// Injectable stop hook for speech playback; defaults to `VoiceSpeechController.shared.stop()`.
    var onStopSpeaking: (() -> Void)?
    private var pinBtn: NSButton!
    private var compactBtn: NSButton!
    private var copyBtn: NSButton!
    private var cancelBtn: NSButton!
    private var recoverBtn: HUDActionPillButton!
    private var activeAction: VoiceHUDActionKind?
    private var recoveryPopoverController: VoiceRecoveryPopoverController?

    private static let baseWidth: CGFloat = 380
    private static let baseHeight: CGFloat = 68
    private static let maxWidth: CGFloat = 520
    private static let maxHeight: CGFloat = 188

    public convenience init() {
        self.init(
            clipboardWriter: { text in
                PasteboardBroker.shared.writeUserClipboardString(text)
            },
            announcer: { message, priority in
                DevTypeAccessibility.announce(message, priority: priority)
            }
        )
    }

    convenience init(
        announcer: @escaping (String, NSAccessibilityPriorityLevel) -> Void
    ) {
        self.init(
            clipboardWriter: { text in
                PasteboardBroker.shared.writeUserClipboardString(text)
            },
            announcer: announcer
        )
    }

    init(
        clipboardWriter: @escaping (String) -> Bool,
        announcer: @escaping (String, NSAccessibilityPriorityLevel) -> Void = { message, priority in
            DevTypeAccessibility.announce(message, priority: priority)
        }
    ) {
        let loc = LocalizationManager.shared
        self.clipboardWriter = clipboardWriter
        self.announcer = announcer
        self.stateLabel = DevTypeTheme.makeLabel(
            loc.s("voice.hud.status.listening"),
            font: DevTypeTheme.font(11, .medium),
            color: DevTypeTheme.textSecondary
        )
        self.stateLabel.maximumNumberOfLines = 1
        self.stateLabel.cell?.lineBreakMode = .byTruncatingTail

        self.modeBadgeView = PillBadgeView(
            text: loc.s("voice.hud.mode.handsFree"),
            tint: DevTypeTheme.statusGreen,
            showsDot: false,
            font: DevTypeTheme.font(9.5, .semibold)
        )
        self.modeBadgeView.isHidden = true

        self.timerLabel = DevTypeTheme.makeLabel(
            "0:00",
            font: NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .medium),
            color: DevTypeTheme.textTertiary
        )
        self.timerLabel.isHidden = true

        self.transcriptLabel = DevTypeTheme.makeLabel(
            loc.s("voice.hud.placeholder"),
            font: DevTypeTheme.font(14.5, .regular),
            color: DevTypeTheme.textSecondary,
            wrapping: true
        )
        self.transcriptLabel.maximumNumberOfLines = 5
        self.transcriptLabel.cell?.wraps = true
        self.transcriptLabel.cell?.lineBreakMode = .byWordWrapping
        self.blobContainer = LiquidGlassBlobHUDView()

        let micIcon = DevTypeTheme.tintedSymbol(
            "mic.fill",
            size: 11,
            weight: .medium,
            color: DevTypeTheme.textSecondary
        )
        self.micImageView = NSImageView(image: micIcon ?? NSImage())
        self.micImageView.translatesAutoresizingMaskIntoConstraints = false
        self.micImageView.setContentHuggingPriority(.required, for: .horizontal)
        self.micImageView.setAccessibilityElement(false)

        super.init(
            contentRect: NSRect(x: 0, y: 0, width: Self.baseWidth, height: Self.baseHeight),
            styleMask: [.nonactivatingPanel, .fullSizeContentView, .borderless],
            backing: .buffered,
            defer: false
        )

        DevTypeTheme.styleFloatingPanel(self)
        level = .floating
        isOpaque = false
        backgroundColor = .clear
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        isMovableByWindowBackground = true
        usesRealGlass = blobContainer.isUsingLiquidGlass
        hasShadow = !usesRealGlass

        setAccessibilityTitle(loc.s("voice.hud.ax.title"))
        setAccessibilityLabel(loc.s("voice.hud.ax.title"))

        setupLayout()
    }

    private func setupLayout() {
        let loc = LocalizationManager.shared
        contentView = blobContainer

        let rootStack = NSStackView()
        rootStack.orientation = .vertical
        rootStack.alignment = .leading
        rootStack.spacing = 5
        rootStack.translatesAutoresizingMaskIntoConstraints = false
        blobContainer.contentHost.addSubview(rootStack)

        let headerStack = NSStackView()
        headerStack.orientation = .horizontal
        headerStack.alignment = .centerY
        headerStack.spacing = 5
        headerStack.translatesAutoresizingMaskIntoConstraints = false

        let spacer = NSView()
        spacer.setContentHuggingPriority(NSLayoutConstraint.Priority(1), for: .horizontal)
        spacer.setContentCompressionResistancePriority(NSLayoutConstraint.Priority(1), for: .horizontal)

        // Action Buttons
        lockBtn = makeLockButton(title: loc.s("voice.hud.lock"), tooltip: loc.s("voice.hud.lock.tooltip"))
        lockBtn.isHidden = true

        escHintBadge = makeEscHintBadge(text: loc.s("voice.hud.escHint"))
        escHintBadge.isHidden = true

        pinBtn = makeHeaderButton(symbol: "pin", action: #selector(togglePin))
        pinBtn.toolTip = loc.s("voice.hud.pin")
        pinBtn.setAccessibilityLabel(loc.s("voice.hud.pin"))

        compactBtn = makeHeaderButton(symbol: "rectangle.compress.vertical", action: #selector(toggleCompact))
        compactBtn.toolTip = loc.s("voice.hud.compact")
        compactBtn.setAccessibilityLabel(loc.s("voice.hud.compact"))

        copyBtn = makeHeaderButton(symbol: "doc.on.doc", action: #selector(copyTranscript))
        copyBtn.toolTip = loc.s("voice.hud.copy")
        copyBtn.setAccessibilityLabel(loc.s("voice.hud.copy"))
        copyBtn.isEnabled = false

        cancelBtn = makeHeaderButton(symbol: "xmark", action: #selector(cancelRecording), size: 22)
        cancelBtn.toolTip = loc.s("voice.hud.cancel")
        cancelBtn.setAccessibilityLabel(loc.s("voice.hud.cancel"))

        recoverBtn = HUDActionPillButton(
            title: loc.s("voice.hud.recover"),
            target: self,
            action: #selector(openRecoveryPopover)
        )
        recoverBtn.isHidden = true

        headerStack.addArrangedSubview(micImageView)
        headerStack.addArrangedSubview(stateLabel)
        headerStack.addArrangedSubview(modeBadgeView)
        headerStack.addArrangedSubview(timerLabel)
        headerStack.addArrangedSubview(spacer)
        headerStack.addArrangedSubview(fluidWaveView)
        headerStack.addArrangedSubview(recoverBtn)
        headerStack.addArrangedSubview(lockBtn)
        headerStack.addArrangedSubview(escHintBadge)
        headerStack.addArrangedSubview(copyBtn)
        headerStack.addArrangedSubview(compactBtn)
        headerStack.addArrangedSubview(pinBtn)
        headerStack.addArrangedSubview(cancelBtn)

        transcriptLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
        transcriptLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        fluidWaveView.translatesAutoresizingMaskIntoConstraints = false
        fluidWaveView.widthAnchor.constraint(equalToConstant: 38).isActive = true
        fluidWaveView.heightAnchor.constraint(equalToConstant: 14).isActive = true

        rootStack.addArrangedSubview(headerStack)
        rootStack.addArrangedSubview(transcriptLabel)

        NSLayoutConstraint.activate([
            rootStack.topAnchor.constraint(equalTo: blobContainer.contentHost.topAnchor, constant: 10),
            rootStack.leadingAnchor.constraint(equalTo: blobContainer.contentHost.leadingAnchor, constant: 16),
            rootStack.trailingAnchor.constraint(equalTo: blobContainer.contentHost.trailingAnchor, constant: -16),
            rootStack.bottomAnchor.constraint(equalTo: blobContainer.contentHost.bottomAnchor, constant: -10),
            headerStack.widthAnchor.constraint(equalTo: rootStack.widthAnchor),
            transcriptLabel.widthAnchor.constraint(equalTo: rootStack.widthAnchor)
        ])
    }

    private func makeHeaderButton(symbol: String, action: Selector, size: CGFloat = 16) -> NSButton {
        let iconSize: CGFloat = size >= 22 ? 11 : 10.5
        let btn = NSButton(
            image: DevTypeTheme.tintedSymbol(symbol, size: iconSize, weight: .medium, color: DevTypeTheme.textSecondary) ?? NSImage(),
            target: self,
            action: action
        )
        btn.isBordered = false
        btn.bezelStyle = .regularSquare
        btn.setAccessibilityRole(.button)
        btn.translatesAutoresizingMaskIntoConstraints = false
        if size >= 22 {
            btn.wantsLayer = true
            btn.layer?.cornerRadius = size / 2
            btn.layer?.backgroundColor = DevTypeTheme.contrastOverlay(0.06).cgColor
        }
        btn.widthAnchor.constraint(equalToConstant: size).isActive = true
        btn.heightAnchor.constraint(equalToConstant: size).isActive = true
        return btn
    }

    private func makeLockButton(title: String, tooltip: String) -> NSButton {
        let btn = NSButton(title: title, target: self, action: #selector(lockHandsFree))
        btn.isBordered = false
        btn.wantsLayer = true
        btn.font = DevTypeTheme.font(10, .semibold)
        btn.contentTintColor = DevTypeTheme.accent
        btn.image = DevTypeTheme.tintedSymbol("lock.open", size: 9.5, weight: .semibold, color: DevTypeTheme.accent)
        btn.imagePosition = .imageLeading
        btn.layer?.cornerRadius = 9
        btn.layer?.backgroundColor = DevTypeTheme.accent.withAlphaComponent(0.14).cgColor
        btn.layer?.borderWidth = 0.75
        btn.layer?.borderColor = DevTypeTheme.accent.withAlphaComponent(0.32).cgColor
        btn.toolTip = tooltip
        btn.setAccessibilityRole(.button)
        btn.setAccessibilityLabel(title)
        btn.translatesAutoresizingMaskIntoConstraints = false
        btn.setContentHuggingPriority(.required, for: .horizontal)
        btn.setContentCompressionResistancePriority(.required, for: .horizontal)
        btn.heightAnchor.constraint(equalToConstant: 20).isActive = true
        btn.widthAnchor.constraint(greaterThanOrEqualToConstant: 52).isActive = true
        return btn
    }

    private func makeEscHintBadge(text: String) -> NSView {
        let container = NSView()
        container.wantsLayer = true
        container.translatesAutoresizingMaskIntoConstraints = false
        container.layer?.cornerRadius = 4
        container.layer?.backgroundColor = DevTypeTheme.contrastOverlay(0.07).cgColor
        container.layer?.borderWidth = 0.75
        container.layer?.borderColor = DevTypeTheme.hairline.cgColor
        container.setAccessibilityElement(false)

        let label = DevTypeTheme.makeLabel(
            text,
            font: DevTypeTheme.mono(9.5, .medium),
            color: DevTypeTheme.textTertiary
        )
        label.translatesAutoresizingMaskIntoConstraints = false
        label.setAccessibilityElement(false)
        container.addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 5),
            label.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -5),
            label.topAnchor.constraint(equalTo: container.topAnchor, constant: 1.5),
            label.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -1.5)
        ])
        container.setContentHuggingPriority(.required, for: .horizontal)
        container.setContentCompressionResistancePriority(.required, for: .horizontal)
        return container
    }

    // MARK: - Actions

    @objc private func togglePin() {
        isPinned.toggle()
        let iconName = isPinned ? "pin.fill" : "pin"
        let tint = isPinned ? DevTypeTheme.accent : DevTypeTheme.textSecondary
        pinBtn.image = DevTypeTheme.tintedSymbol(iconName, size: 10.5, weight: .medium, color: tint)
        let loc = LocalizationManager.shared
        let pinTitle = loc.s(isPinned ? "voice.hud.unpin" : "voice.hud.pin")
        pinBtn.toolTip = pinTitle
        pinBtn.setAccessibilityLabel(pinTitle)
        if isPinned {
            cancelAutoDismiss()
            if !isVisible {
                showOnScreen()
            }
            alphaValue = 1
        } else if let terminalDismissDelay {
            scheduleAutoDismiss(after: terminalDismissDelay)
        }
        DevTypeAccessibility.announce(pinTitle)
    }

    @objc private func toggleCompact() {
        isCompactMode.toggle()
        transcriptLabel.isHidden = isCompactMode
        compactBtn.image = DevTypeTheme.tintedSymbol(isCompactMode ? "rectangle.expand.vertical" : "rectangle.compress.vertical", size: 10.5, weight: .medium, color: DevTypeTheme.textSecondary)
        let actionTitle = LocalizationManager.shared.s(
            isCompactMode ? "voice.hud.expand" : "voice.hud.compact"
        )
        compactBtn.toolTip = actionTitle
        compactBtn.setAccessibilityLabel(actionTitle)
        DevTypeAccessibility.announce(actionTitle)
        scheduleSize(forText: isCompactMode ? "" : transcriptLabel.stringValue)
    }

    @objc private func copyTranscript() {
        guard !canonicalTranscript.isEmpty else { return }
        let loc = LocalizationManager.shared
        if clipboardWriter(canonicalTranscript) {
            ToastPanel.show(loc.s("voice.hud.copied"), symbol: "doc.on.doc.fill")
        } else {
            ToastPanel.show(loc.s("clipboard.write.failed"), symbol: "xmark.circle.fill", preempt: true)
        }
    }

    @objc private func lockHandsFree() {
        VoiceDictationController.shared.lockInHandsFree()
    }

    @objc private func cancelRecording() {
        stopTimer()
        closeRecoveryPopover()
        if isSpeakingMode {
            isSpeakingMode = false
            if let onStopSpeaking {
                onStopSpeaking()
            } else {
                VoiceSpeechController.shared.stop()
            }
        } else {
            VoiceDictationController.shared.cancelDictation()
        }
        hide()
    }

    @objc private func openRecoveryPopover() {
        guard let activeAction else { return }
        if let existing = recoveryPopoverController, existing.isShown {
            existing.close()
            return
        }

        let loc = LocalizationManager.shared
        let content: VoiceRecoveryPopoverContent
        switch activeAction {
        case .recoverTranscript(let sessionID, _, _):
            guard let session = VoiceRecoveryService.shared
                .recoverableUndelivered()
                .first(where: { $0.id == sessionID }) else {
                ToastPanel.show(loc.s("activity.recovery.unavailable.title"), symbol: "exclamationmark.triangle")
                hide()
                return
            }
            let text = VoiceRecoveryService.recoveredText(session)
            content = .recoveredTranscript(session: session, text: text)

        case .aiErrorDetails(let title, let message, let canRetry):
            content = .aiFailure(title: title, message: message, canRetry: canRetry)
        }

        cancelAutoDismiss()
        let controller = VoiceRecoveryPopoverController(
            onDidClose: { [weak self] in
                guard let self else { return }
                self.recoveryPopoverController = nil
                if !self.isPinned, self.isVisible, let delay = self.terminalDismissDelay {
                    self.scheduleAutoDismiss(after: delay)
                }
            }
        )
        recoveryPopoverController = controller
        controller.show(content: content, relativeTo: recoverBtn, preferredEdge: .maxY)
    }

    public func closeRecoveryPopover() {
        recoveryPopoverController?.close()
        recoveryPopoverController = nil
    }

    private func startTimer() {
        stopTimer()
        elapsedSeconds = 0
        timerLabel.isHidden = false
        timerLabel.stringValue = "0:00"
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + 1.0, repeating: 1.0)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            self.elapsedSeconds += 1
            self.timerLabel.stringValue = String(format: "%d:%02d", self.elapsedSeconds / 60, self.elapsedSeconds % 60)
        }
        recordingTimer = timer
        timer.resume()
    }

    private func stopTimer() {
        recordingTimer?.cancel()
        recordingTimer = nil
        timerLabel.isHidden = true
    }

    // MARK: - Public State Controls

    /// Updates the displayed dictation mode badge and Lock control in place (e.g., when locking
    /// a Hold capture into Hands-Free mode).
    public func updateDictationMode(_ mode: DictationMode) {
        currentDictationMode = mode
        applyModePresentation(isCaptureActive: !modeBadgeView.isHidden)
    }

    private func applyModePresentation(isCaptureActive: Bool, showEscHint: Bool? = nil) {
        let loc = LocalizationManager.shared
        if isCaptureActive {
            modeBadgeView.isHidden = false
            switch currentDictationMode {
            case .hold:
                modeBadgeView.update(text: loc.s("voice.hud.mode.hold"), tint: DevTypeTheme.accent)
                lockBtn.isHidden = false
            case .handsFree:
                modeBadgeView.update(text: loc.s("voice.hud.mode.handsFree"), tint: DevTypeTheme.statusGreen)
                lockBtn.isHidden = true
            }
        } else {
            modeBadgeView.isHidden = true
            lockBtn.isHidden = true
        }
        if let showEscHint {
            escHintBadge.isHidden = !showEscHint
        }
    }

    /// Updates the HUD state and positions it on screen.
    public func updateState(_ state: VoiceHUDState) {
        cancelAutoDismiss()
        terminalDismissDelay = nil
        let loc = LocalizationManager.shared

        switch state {
        case .listening(let modelName, let mode):
            closeRecoveryPopover()
            configureHeaderAction(nil, localization: loc)
            isSpeakingMode = false
            canonicalTranscript = ""
            currentModelName = modelName
            currentDictationMode = mode
            applyModePresentation(isCaptureActive: true, showEscHint: true)
            updateStatus(loc.s("voice.hud.status.listening"), color: DevTypeTheme.accent)
            updateCancelButton(isSpeaking: false, loc: loc)
            transcriptLabel.stringValue = loc.s("voice.hud.placeholder")
            transcriptLabel.textColor = DevTypeTheme.textSecondary
            fluidWaveView.isHidden = false
            fluidWaveView.isTranscribing = false
            blobContainer.setActive(true)
            startTimer()
            scheduleSize(forText: isCompactMode ? "" : "")
            updateAccessibility(status: stateLabel.stringValue, transcript: transcriptLabel.stringValue)
            showOnScreen()
            announceIfChanged(.listening, message: stateLabel.stringValue, priority: .low)
            DevTypeAccessibility.isVoiceCaptureActive = true

        case .streaming(let transcript, let modelName, let mode):
            closeRecoveryPopover()
            configureHeaderAction(nil, localization: loc)
            isSpeakingMode = false
            canonicalTranscript = transcript
            currentModelName = modelName
            currentDictationMode = mode
            applyModePresentation(isCaptureActive: true, showEscHint: true)
            updateStatus(loc.s("voice.hud.status.live"), color: DevTypeTheme.accent)
            updateCancelButton(isSpeaking: false, loc: loc)
            let prompt = loc.s("voice.hud.listening")
            transcriptLabel.stringValue = transcript.isEmpty ? prompt : transcript
            transcriptLabel.textColor = DevTypeTheme.textPrimary
            fluidWaveView.isHidden = false
            fluidWaveView.isTranscribing = false
            blobContainer.setActive(true)
            scheduleSize(forText: isCompactMode ? "" : transcript)
            updateAccessibility(status: stateLabel.stringValue, transcript: transcriptLabel.stringValue)
            showOnScreen()
            DevTypeAccessibility.isVoiceCaptureActive = true

        case .transcribing(let modelName):
            closeRecoveryPopover()
            configureHeaderAction(nil, localization: loc)
            isSpeakingMode = false
            DevTypeAccessibility.isVoiceCaptureActive = false
            currentModelName = modelName
            applyModePresentation(isCaptureActive: false, showEscHint: true)
            updateStatus(loc.s("voice.hud.status.polishing"), color: DevTypeTheme.accent)
            fluidWaveView.isHidden = false
            updateCancelButton(isSpeaking: false, loc: loc)
            fluidWaveView.isTranscribing = true
            stopTimer()
            updateAudioLevel(0)
            blobContainer.setActive(true)
            updateAccessibility(status: stateLabel.stringValue, transcript: transcriptLabel.stringValue)
            showOnScreen()
            announceIfChanged(.transcribing, message: stateLabel.stringValue, priority: .medium)

        case .speaking(let text, let progress, let isPaused, let voiceName):
            isSpeakingMode = true
            DevTypeAccessibility.isVoiceCaptureActive = false
            closeRecoveryPopover()
            configureHeaderAction(nil, localization: loc)
            applyModePresentation(isCaptureActive: false, showEscHint: false)
            canonicalTranscript = text
            currentModelName = voiceName
            stopTimer()
            let statusText = loc.s(isPaused ? "voice.hud.status.paused" : "voice.hud.status.speaking")
            let statusColor = isPaused ? DevTypeTheme.textSecondary : DevTypeTheme.accent
            let symbolName = isPaused ? "pause.fill" : "speaker.wave.2.fill"
            updateStatus(statusText, color: statusColor, symbol: symbolName)
            updateCancelButton(isSpeaking: true, loc: loc)
            transcriptLabel.attributedStringValue = Self.highlightedSpokenText(text, progress: progress)
            fluidWaveView.isTranscribing = false
            updateAudioLevel(isPaused ? 0 : 0.35)
            blobContainer.setActive(!isPaused)
            scheduleSize(forText: isCompactMode ? "" : text)
            updateAccessibility(status: stateLabel.stringValue, transcript: text)
            showOnScreen()

        case .success(let text, let diffSegments):
            closeRecoveryPopover()
            configureHeaderAction(nil, localization: loc)
            isSpeakingMode = false
            DevTypeAccessibility.isVoiceCaptureActive = false
            canonicalTranscript = text
            terminalDismissDelay = VoiceHUDPresentationTiming.successHoldDuration
            applyModePresentation(isCaptureActive: false, showEscHint: false)
            stopTimer()
            updateStatus(loc.s("voice.hud.status.inserted"), color: DevTypeTheme.statusGreen)
            updateCancelButton(isSpeaking: false, loc: loc)
            if let diffSegments, diffSegments.contains(where: { $0.isCut }) {
                let attrStr = NSMutableAttributedString()
                for seg in diffSegments {
                    if seg.isCut {
                        let cutAttrs: [NSAttributedString.Key: Any] = [
                            .font: DevTypeTheme.font(14.5, .regular),
                            .foregroundColor: DevTypeTheme.textTertiary,
                            .strikethroughStyle: NSUnderlineStyle.single.rawValue,
                            .strikethroughColor: DevTypeTheme.statusOrange
                        ]
                        attrStr.append(NSAttributedString(string: seg.text + " ", attributes: cutAttrs))
                    } else {
                        let keptAttrs: [NSAttributedString.Key: Any] = [
                            .font: DevTypeTheme.font(14.5, .regular),
                            .foregroundColor: DevTypeTheme.textPrimary
                        ]
                        attrStr.append(NSAttributedString(string: seg.text + " ", attributes: keptAttrs))
                    }
                }
                transcriptLabel.attributedStringValue = attrStr
            } else {
                let preview = text.count > 100 ? String(text.prefix(97)) + "…" : text
                transcriptLabel.stringValue = preview
                transcriptLabel.textColor = DevTypeTheme.textPrimary
            }
            fluidWaveView.isHidden = false
            fluidWaveView.isTranscribing = false
            updateAudioLevel(0)
            blobContainer.setActive(false)
            scheduleSize(forText: isCompactMode ? "" : text)
            updateAccessibility(status: stateLabel.stringValue, transcript: text)
            showOnScreen()
            let preview = Self.announcementPreview(for: text)
            let announcement = preview.isEmpty ? stateLabel.stringValue : "\(stateLabel.stringValue). \(preview)"
            announceIfChanged(.success(text), message: announcement, priority: .medium)

        case .error(let message, let action):
            closeRecoveryPopover()
            configureHeaderAction(action, localization: loc)
            terminalDismissDelay = VoiceHUDPresentationTiming.errorHoldDuration(
                isRecoverable: action != nil
            )
            applyModePresentation(isCaptureActive: false, showEscHint: false)
            isSpeakingMode = false
            DevTypeAccessibility.isVoiceCaptureActive = false
            stopTimer()
            updateStatus(loc.s("voice.hud.status.failed"), color: DevTypeTheme.statusOrange)
            updateCancelButton(isSpeaking: false, loc: loc)
            transcriptLabel.stringValue = message
            transcriptLabel.textColor = DevTypeTheme.textPrimary
            fluidWaveView.isHidden = action != nil
            fluidWaveView.isTranscribing = false
            updateAudioLevel(0)
            blobContainer.setActive(false)
            scheduleSize(forText: isCompactMode ? "" : message)
            updateAccessibility(status: stateLabel.stringValue, transcript: message)
            showOnScreen()
            let trimmedMessage = message.trimmingCharacters(in: .whitespacesAndNewlines)
            let announcement = trimmedMessage.isEmpty ? stateLabel.stringValue : "\(stateLabel.stringValue). \(trimmedMessage)"
            announceIfChanged(.error(message), message: announcement, priority: .high)
        }

        copyBtn.isEnabled = !canonicalTranscript.isEmpty
        if !isPinned, let terminalDismissDelay {
            scheduleAutoDismiss(after: terminalDismissDelay)
        }
    }

    private func configureHeaderAction(_ action: VoiceHUDActionKind?, localization loc: LocalizationManager) {
        activeAction = action
        guard let action else {
            recoverBtn.isHidden = true
            return
        }
        let title: String
        switch action {
        case .recoverTranscript:
            title = loc.s("voice.hud.recover")
        case .aiErrorDetails:
            title = loc.s("voice.hud.details")
        }
        recoverBtn.title = title
        recoverBtn.toolTip = title
        recoverBtn.setAccessibilityLabel(title)
        recoverBtn.isHidden = false
    }

    private func updateStatus(_ text: String, color: NSColor, symbol: String = "mic.fill") {
        stateLabel.stringValue = text
        stateLabel.textColor = color
        if let icon = DevTypeTheme.tintedSymbol(symbol, size: 11, weight: .medium, color: color) {
            micImageView.image = icon
        }
        micImageView.contentTintColor = color
        fluidWaveView.tintColor = color
    }

    private func updateCancelButton(isSpeaking: Bool, loc: LocalizationManager) {
        let title = loc.s(isSpeaking ? "voice.hud.stopSpeaking" : "voice.hud.cancel")
        cancelBtn.toolTip = title
        cancelBtn.setAccessibilityLabel(title)
    }

    private static func highlightedSpokenText(
        _ text: String,
        progress: SpeechSynthesisProgress
    ) -> NSAttributedString {
        let baseAttrs: [NSAttributedString.Key: Any] = [
            .font: DevTypeTheme.font(14.5, .regular),
            .foregroundColor: DevTypeTheme.textPrimary
        ]
        let attributed = NSMutableAttributedString(string: text, attributes: baseAttrs)
        let nsLength = (text as NSString).length
        let range = progress.nsRange
        if range.length > 0, range.location >= 0, range.location + range.length <= nsLength {
            attributed.addAttributes([
                .font: DevTypeTheme.font(14.5, .semibold),
                .foregroundColor: DevTypeTheme.accent
            ], range: range)
        }
        return attributed
    }

    private func updateAccessibility(status: String, transcript: String) {
        setAccessibilityLabel(status)
        setAccessibilityValue(transcript)
    }

    private func announceIfChanged(
        _ token: AnnouncedState,
        message: String,
        priority: NSAccessibilityPriorityLevel
    ) {
        guard lastAnnouncedState != token else { return }
        lastAnnouncedState = token
        announcer(message, priority)
    }

    private static func announcementPreview(for text: String, maxLength: Int = 100) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > maxLength else { return trimmed }
        return String(trimmed.prefix(maxLength - 3)) + "…"
    }

    /// Updates the streaming transcript in real time, expanding the liquid blob elastically.
    public func updateStreamingTranscript(_ text: String) {
        updateState(.streaming(transcript: text, modelName: currentModelName, mode: currentDictationMode))
    }

    /// Updates the live audio power level for fluid waveform and liquid blob ripple visualization.
    public func updateAudioLevel(_ level: Float) {
        fluidWaveView.updateLevel(level)
        blobContainer.updateAudioLevel(level)
    }

    // MARK: - Dynamic Liquid Blob Expansion

    private func measuredSize(forText text: String) -> CGSize {
        LiquidBlobGeometry.streamingHUDSize(
            forText: text,
            font: DevTypeTheme.font(14.5, .regular),
            chromeHeight: LiquidBlobGeometry.defaultChromeHeight,
            base: CGSize(width: Self.baseWidth, height: Self.baseHeight),
            maximum: CGSize(width: Self.maxWidth, height: Self.maxHeight),
            memory: &hudStreamingMemory
        ).size
    }

    /// Streaming updates arrive per recognizer partial. The text is only remembered here and
    /// measured once, on the next runloop turn, for the newest value. The first show still
    /// measures at once because `showOnScreen` needs the size before the window appears.
    /// Once the HUD is full and the frame already matches that size, a longer partial does
    /// not schedule a resize. An in-flight resize still keeps the newest partial.
    private func scheduleSize(forText text: String) {
        if isResizeScheduled {
            pendingMeasureText = text
            if !isVisible {
                pendingTargetSize = measuredSize(forText: text)
                pendingMeasureText = nil
            }
            return
        }
        if LiquidBlobGeometry.shouldSkipFilledStreamingResize(
            isVisible: isVisible,
            textUTF8Count: text.utf8.count,
            frame: frame.size,
            memory: hudStreamingMemory
        ) {
            return
        }
        pendingMeasureText = text
        if !isVisible {
            pendingTargetSize = measuredSize(forText: text)
            pendingMeasureText = nil
        }
        isResizeScheduled = true
        DispatchQueue.main.async { [weak self] in
            self?.flushPendingResize()
        }
    }

    private func flushPendingResize() {
        isResizeScheduled = false
        if let text = pendingMeasureText {
            pendingMeasureText = nil
            pendingTargetSize = measuredSize(forText: text)
        }
        guard let size = pendingTargetSize else { return }
        pendingTargetSize = nil
        applyFrame(size: size, animated: true)
    }

    private func applyFrame(size: CGSize, animated: Bool) {
        let currentFrame = frame
        guard LiquidBlobGeometry.streamingFrameNeedsPlacement(
            current: currentFrame.size,
            target: size,
            isVisible: isVisible
        ) else { return }

        guard let screen = screenForPlacement() else { return }
        let screenRect = screen.visibleFrame

        let centerX = currentFrame.width > 0 ? currentFrame.midX : screenRect.midX
        let bottomY: CGFloat = {
            if currentFrame.height > 0, isVisible {
                return currentFrame.minY
            }
            return screenRect.minY + 90
        }()

        let newX = max(
            screenRect.minX + 20,
            min(screenRect.maxX - size.width - 20, centerX - (size.width / 2))
        )
        let newFrame = NSRect(x: newX, y: bottomY, width: size.width, height: size.height)

        if !animated || DevTypeAccessibility.reduceMotion {
            setFrame(newFrame, display: true)
            return
        }

        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.26
            context.allowsImplicitAnimation = true
            context.timingFunction = CAMediaTimingFunction(controlPoints: 0.20, 0.82, 0.20, 1.0)
            self.animator().setFrame(newFrame, display: true)
        }
    }

    private func screenForPlacement() -> NSScreen? {
        let mouse = NSEvent.mouseLocation
        if let screen = NSScreen.screens.first(where: { NSMouseInRect(mouse, $0.frame, false) }) {
            return screen
        }
        return NSScreen.main ?? NSScreen.screens.first
    }

    private func showOnScreen() {
        blobContainer.setAnimationEnabled(true)
        fluidWaveView.setAnimationEnabled(true)

        if !isVisible {
            let size = pendingTargetSize
                ?? CGSize(width: Self.baseWidth, height: Self.baseHeight)
            applyFrame(size: size, animated: false)
            alphaValue = 0
            WindowOrdering.logCaught(DTOrderFrontRegardlessCatchingException(self), context: "VoiceHUD")
            if DevTypeAccessibility.reduceMotion {
                alphaValue = 1
            } else {
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = VoiceHUDPresentationTiming.fadeInDuration
                    context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                    self.animator().alphaValue = 1.0
                }
            }
        } else {
            WindowOrdering.logCaught(DTOrderFrontRegardlessCatchingException(self), context: "VoiceHUD")
        }
    }

    private func scheduleAutoDismiss(after delay: TimeInterval) {
        cancelAutoDismiss()
        let generation = dismissGeneration
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            guard self.dismissGeneration == generation, !self.isPinned else { return }
            self.dismissWorkItem = nil
            self.dismissAnimated(generation: generation)
        }
        dismissWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func cancelAutoDismiss() {
        dismissGeneration &+= 1
        dismissWorkItem?.cancel()
        dismissWorkItem = nil
        if isVisible {
            NSAnimationContext.beginGrouping()
            NSAnimationContext.current.duration = 0
            animator().alphaValue = 1
            NSAnimationContext.endGrouping()
            alphaValue = 1
        }
    }

    private func dismissAnimated(generation: UInt64) {
        if DevTypeAccessibility.reduceMotion {
            lastAnnouncedState = nil
            pauseAnimation()
            orderOut(nil)
            alphaValue = 1
            return
        }
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = VoiceHUDPresentationTiming.fadeOutDuration
            context.timingFunction = CAMediaTimingFunction(name: .easeIn)
            self.animator().alphaValue = 0.0
        }, completionHandler: { [weak self] in
            DispatchQueue.main.async {
                guard let self else { return }
                guard self.dismissGeneration == generation, !self.isPinned else {
                    self.alphaValue = 1
                    return
                }
                self.lastAnnouncedState = nil
                self.pauseAnimation()
                self.orderOut(nil)
                self.alphaValue = 1
            }
        })
    }

    private func pauseAnimation() {
        updateAudioLevel(0)
        blobContainer.setAnimationEnabled(false)
        fluidWaveView.setAnimationEnabled(false)
    }

    public func hide() {
        closeRecoveryPopover()
        DevTypeAccessibility.isVoiceCaptureActive = false
        lastAnnouncedState = nil
        cancelAutoDismiss()
        terminalDismissDelay = nil
        activeAction = nil
        recoverBtn.isHidden = true
        isSpeakingMode = false
        canonicalTranscript = ""
        copyBtn.isEnabled = false
        applyModePresentation(isCaptureActive: false, showEscHint: false)
        stopTimer()
        pauseAnimation()
        orderOut(nil)
    }

    // MARK: - Internal test hooks

    var modeBadgeViewForTesting: NSView { modeBadgeView }
    var lockButtonForTesting: NSButton { lockBtn }
    var escHintBadgeForTesting: NSView { escHintBadge }
    var cancelButtonForTesting: NSButton { cancelBtn }
}

/// Compact amber pill button rendered inside the Voice HUD header for Recover / Details triggers.
private final class HUDActionPillButton: NSButton {
    private var displayOptionsObserver: NSObjectProtocol?

    init(title: String, target: AnyObject?, action: Selector) {
        super.init(frame: .zero)
        self.title = title
        self.target = target
        self.action = action
        isBordered = false
        wantsLayer = true
        focusRingType = .none
        font = DevTypeTheme.font(10.5, .semibold)
        translatesAutoresizingMaskIntoConstraints = false
        setAccessibilityRole(.button)
        setAccessibilityLabel(title)
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
        refreshAppearance()
        displayOptionsObserver = DevTypeAccessibility.observeDisplayOptions { [weak self] in
            self?.refreshAppearance()
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        if let observer = displayOptionsObserver {
            DevTypeAccessibility.removeDisplayOptionsObserver(observer)
        }
    }

    override var title: String {
        didSet {
            setAccessibilityLabel(title)
            invalidateIntrinsicContentSize()
            needsDisplay = true
        }
    }

    override var intrinsicContentSize: NSSize {
        let labelSize = (title as NSString).size(withAttributes: [.font: font ?? DevTypeTheme.font(10.5, .semibold)])
        return NSSize(width: ceil(labelSize.width) + 16, height: 18)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshAppearance()
    }

    override func draw(_ dirtyRect: NSRect) {
        let radius = bounds.height / 2
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: radius, yRadius: radius)
        let fillAlpha: CGFloat = isHighlighted ? 0.30 : 0.18
        let strokeAlpha: CGFloat = DevTypeAccessibility.increaseContrast ? 0.72 : 0.45
        DevTypeTheme.statusOrange.withAlphaComponent(fillAlpha).setFill()
        path.fill()
        DevTypeTheme.statusOrange.withAlphaComponent(strokeAlpha).setStroke()
        path.lineWidth = DevTypeAccessibility.increaseContrast ? 1.2 : 0.8
        path.stroke()

        let attrs: [NSAttributedString.Key: Any] = [
            .font: font ?? DevTypeTheme.font(10.5, .semibold),
            .foregroundColor: DevTypeTheme.statusOrange
        ]
        let size = (title as NSString).size(withAttributes: attrs)
        let rect = NSRect(
            x: (bounds.width - size.width) / 2,
            y: (bounds.height - size.height) / 2,
            width: size.width,
            height: size.height
        )
        (title as NSString).draw(in: rect, withAttributes: attrs)
    }

    private func refreshAppearance() {
        needsDisplay = true
    }
}

// MARK: - Transparent Liquid Glass Blob HUD View

/// Organic Liquid Glass (macOS 26+) or material fallback, masked to an inset blob path.
final class LiquidGlassBlobHUDView: NSView {
    /// Host for HUD chrome — lives inside the glass `contentView` / solid fill.
    let contentHost = NSView()

    private(set) var isUsingLiquidGlass = false

    private var glassSurface: NSView?
    private var visualEffectView: NSVisualEffectView?
    private var solidBackground: NSView?
    private var isOpaqueFallback = false
    private var displayOptionsObserver: NSObjectProtocol?
    private let rimLayer = CAShapeLayer()
    private var displayLink: CADisplayLink?
    private var phase: Double = 0.0
    private var currentAudioLevel: Float = 0.0
    private var smoothedAudioLevel: Float = 0.06
    private var animationEnabled = false
    private var glowActive = true
    private var lastGlassCornerRadius: CGFloat = -1

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        setupSurface()
        displayOptionsObserver = DevTypeAccessibility.observeDisplayOptions { [weak self] in
            self?.handleDisplayOptionsChange()
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        displayLink?.invalidate()
        if let observer = displayOptionsObserver {
            DevTypeAccessibility.removeDisplayOptionsObserver(observer)
        }
    }

    private func handleDisplayOptionsChange() {
        let shouldBeOpaque = DevTypeAccessibility.reduceTransparency
        if shouldBeOpaque != isOpaqueFallback {
            rebuildSurface()
        } else {
            refreshAppearance()
        }
        if animationEnabled {
            if DevTypeAccessibility.reduceMotion {
                stopDisplayLink()
                updateBlobPath()
            } else {
                startDisplayLinkIfNeeded()
            }
        }
    }

    private func rebuildSurface() {
        contentHost.removeFromSuperview()
        glassSurface?.removeFromSuperview()
        glassSurface = nil
        visualEffectView?.removeFromSuperview()
        visualEffectView = nil
        solidBackground?.removeFromSuperview()
        solidBackground = nil
        rimLayer.removeFromSuperlayer()
        isUsingLiquidGlass = false
        lastGlassCornerRadius = -1

        setupSurface()
        setActive(glowActive)
        needsLayout = true
        updateBlobPath()
    }

    private func setupSurface() {
        if DevTypeAccessibility.reduceTransparency {
            isOpaqueFallback = true
            let solid = NSView()
            solid.wantsLayer = true
            dtPerformWithEffectiveAppearance {
                solid.layer?.backgroundColor = DevTypeTheme.cardBackgroundSolid.cgColor
            }
            solid.translatesAutoresizingMaskIntoConstraints = false
            addSubview(solid)
            contentHost.translatesAutoresizingMaskIntoConstraints = false
            solid.addSubview(contentHost)
            solidBackground = solid
            NSLayoutConstraint.activate(pin(solid, to: self) + pin(contentHost, to: solid))
            installRim(on: self)
            return
        }

        isOpaqueFallback = false
        if installLiquidGlass() {
            isUsingLiquidGlass = true
            return
        }

        installVisualEffectFallback()
    }

    private func installLiquidGlass() -> Bool {
        guard #available(macOS 26.0, *),
              let glassClass = NSClassFromString("NSGlassEffectView") as? NSView.Type else {
            return false
        }
        let glass = glassClass.init(frame: bounds)
        // NSGlassEffectView.Style.regular is raw value 0. This HUD carries live
        // text over arbitrary desktop content, where regular glass preserves
        // legibility better than the clear media-overlay variant. Runtime KVC
        // keeps the target buildable with pre-macOS-26 SDKs used by CI.
        _ = DTSetValueForKeyCatching(glass, NSNumber(value: 0), "style")
        let tint = DevTypeTheme.accent.withAlphaComponent(0.09)
        let configured =
            DTSetValueForKeyCatching(glass, tint, "tintColor")
            && DTSetValueForKeyCatching(glass, contentHost, "contentView")
        guard configured else { return false }

        glass.translatesAutoresizingMaskIntoConstraints = false
        addSubview(glass)
        NSLayoutConstraint.activate(pin(glass, to: self))
        contentHost.translatesAutoresizingMaskIntoConstraints = true
        contentHost.frame = bounds
        contentHost.autoresizingMask = [.width, .height]
        glassSurface = glass
        return true
    }

    private func installVisualEffectFallback() {
        let effect = NSVisualEffectView()
        effect.material = .hudWindow
        effect.blendingMode = .behindWindow
        effect.state = .active
        effect.translatesAutoresizingMaskIntoConstraints = false
        addSubview(effect)
        contentHost.translatesAutoresizingMaskIntoConstraints = false
        effect.addSubview(contentHost)
        NSLayoutConstraint.activate(pin(effect, to: self) + pin(contentHost, to: effect))
        visualEffectView = effect
        installRim(on: self)
    }

    private func installRim(on view: NSView) {
        rimLayer.fillColor = nil
        applyRimAppearance()
        view.wantsLayer = true
        if rimLayer.superlayer !== view.layer {
            view.layer?.addSublayer(rimLayer)
        }
    }

    private func applyRimAppearance() {
        rimLayer.lineWidth = DevTypeAccessibility.increaseContrast ? 1.2 : 0.7
        dtPerformWithEffectiveAppearance {
            rimLayer.strokeColor = DevTypeTheme.accent.withAlphaComponent(
                DevTypeAccessibility.increaseContrast ? 0.48 : 0.30
            ).cgColor
        }
    }

    private func refreshAppearance() {
        applyRimAppearance()
        dtPerformWithEffectiveAppearance {
            solidBackground?.layer?.backgroundColor = DevTypeTheme.cardBackgroundSolid.cgColor
        }
        updateBlobPath()
    }

    // MARK: - Internal test hooks

    var isOpaqueFallbackForTesting: Bool { isOpaqueFallback }
    var rimLineWidthForTesting: CGFloat { rimLayer.lineWidth }
    var rimStrokeColorForTesting: CGColor? { rimLayer.strokeColor }
    var solidBackgroundColorForTesting: CGColor? { solidBackground?.layer?.backgroundColor }

    private func pin(_ child: NSView, to parent: NSView) -> [NSLayoutConstraint] {
        [
            child.leadingAnchor.constraint(equalTo: parent.leadingAnchor),
            child.trailingAnchor.constraint(equalTo: parent.trailingAnchor),
            child.topAnchor.constraint(equalTo: parent.topAnchor),
            child.bottomAnchor.constraint(equalTo: parent.bottomAnchor)
        ]
    }

    func setAnimationEnabled(_ enabled: Bool) {
        animationEnabled = enabled
        if enabled {
            startDisplayLinkIfNeeded()
        } else {
            stopDisplayLink()
            smoothedAudioLevel = 0.06
            currentAudioLevel = 0
            updateBlobPath()
        }
    }

    func setActive(_ active: Bool) {
        glowActive = active
        if isUsingLiquidGlass {
            let tintAlpha: CGFloat = active ? 0.10 : 0.04
            if let glass = glassSurface {
                _ = DTSetValueForKeyCatching(
                    glass,
                    DevTypeTheme.accent.withAlphaComponent(tintAlpha),
                    "tintColor"
                )
            }
        } else {
            rimLayer.opacity = active ? 1.0 : 0.55
        }
    }

    func updateAudioLevel(_ level: Float) {
        if level <= 0 {
            currentAudioLevel = 0
            return
        }
        currentAudioLevel = min(max(level, 0), 1)
    }

    private func startDisplayLinkIfNeeded() {
        guard displayLink == nil else { return }
        if DevTypeAccessibility.reduceMotion {
            updateBlobPath()
            return
        }
        let link = displayLink(target: self, selector: #selector(displayLinkFired(_:)))
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    private func stopDisplayLink() {
        displayLink?.invalidate()
        displayLink = nil
    }

    @objc private func displayLinkFired(_ link: CADisplayLink) {
        guard animationEnabled, !DevTypeAccessibility.reduceMotion else { return }
        let idleFloor: Float = glowActive ? 0.04 : 0
        let target = max(idleFloor, currentAudioLevel)
        smoothedAudioLevel = smoothedAudioLevel * 0.82 + target * 0.18
        phase += 0.045
        updateBlobPath()
    }

    override func layout() {
        super.layout()
        if contentHost.superview == glassSurface {
            contentHost.frame = bounds
        }
        updateGlassCornerRadius()
        updateBlobPath()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshAppearance()
    }

    private func updateGlassCornerRadius() {
        guard let glass = glassSurface else { return }
        let radius = bounds.height / 2
        guard abs(radius - lastGlassCornerRadius) > 0.5 else { return }
        _ = DTSetValueForKeyCatching(glass, NSNumber(value: radius), "cornerRadius")
        lastGlassCornerRadius = radius
    }

    private func updateBlobPath() {
        let width = bounds.width
        let height = bounds.height
        guard width > 20, height > 20 else { return }

        let level: CGFloat = DevTypeAccessibility.reduceMotion
            ? 0
            : CGFloat(smoothedAudioLevel)
        let path = LiquidBlobGeometry.path(in: bounds, phase: phase, audioLevel: level)

        // Clip the whole HUD (glass + labels) to the organic silhouette.
        let clip = (layer?.mask as? CAShapeLayer) ?? CAShapeLayer()
        clip.path = path
        layer?.mask = clip

        if let effect = visualEffectView {
            // maskImage shapes the vibrancy sample; layer mask above clips subviews.
            effect.maskImage = LiquidBlobGeometry.maskImage(path: path, size: bounds.size)
        }

        if rimLayer.superlayer != nil {
            rimLayer.path = path
            rimLayer.frame = bounds
        }
    }
}

// MARK: - Fluid Harmonic Wave Visualizer View

/// Compact harmonic metering. Original drawing — Apple does not ship Siri waveform assets.
final class FluidWaveVisualizerView: NSView {
    private var currentAudioLevel: Float = 0.0
    private var smoothedLevel: Float = 0.04
    private var phase: Double = 0.0
    private var displayLink: CADisplayLink?
    private var animationEnabled = false

    var tintColor: NSColor = DevTypeTheme.textSecondary {
        didSet { needsDisplay = true }
    }

    var isTranscribing = false {
        didSet { needsDisplay = true }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        displayLink?.invalidate()
    }

    func setAnimationEnabled(_ enabled: Bool) {
        animationEnabled = enabled
        if enabled {
            startDisplayLinkIfNeeded()
        } else {
            stopDisplayLink()
            smoothedLevel = 0.04
            currentAudioLevel = 0
            needsDisplay = true
        }
    }

    func updateLevel(_ level: Float) {
        if level <= 0 {
            currentAudioLevel = 0
            return
        }
        currentAudioLevel = min(max(level, 0), 1)
    }

    private func startDisplayLinkIfNeeded() {
        guard displayLink == nil else { return }
        if DevTypeAccessibility.reduceMotion {
            needsDisplay = true
            return
        }
        let link = displayLink(target: self, selector: #selector(displayLinkFired(_:)))
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    private func stopDisplayLink() {
        displayLink?.invalidate()
        displayLink = nil
    }

    @objc private func displayLinkFired(_ link: CADisplayLink) {
        guard animationEnabled, !DevTypeAccessibility.reduceMotion else { return }
        smoothedLevel = smoothedLevel * 0.84 + max(0.03, currentAudioLevel) * 0.16
        phase += isTranscribing ? 0.075 : 0.045
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        let width = bounds.width
        let height = bounds.height
        let midY = height / 2.0
        guard width > 0, height > 0 else { return }

        let level = DevTypeAccessibility.reduceMotion
            ? max(0.04, CGFloat(currentAudioLevel))
            : CGFloat(smoothedLevel)

        context.saveGState()
        let waveConfigs: [(frequency: Double, amplitudeMultiplier: CGFloat, phaseOffset: Double, color: NSColor, lineWidth: CGFloat)] = [
            (1.35, 0.62, 0.0, tintColor.withAlphaComponent(0.42), 1.25),
            (2.10, 1.00, 2.20, tintColor.withAlphaComponent(0.82), 1.55)
        ]
        let amplitudeBase = level * (height * 0.38)

        for config in waveConfigs {
            let path = CGMutablePath()
            let amp = amplitudeBase * config.amplitudeMultiplier
            var isFirst = true
            let step: CGFloat = 2.0
            for x in stride(from: 0.0, through: width, by: step) {
                let normalizedX = x / width
                let envelope = sin(normalizedX * .pi)
                let angle = (Double(normalizedX) * config.frequency * 2.0 * .pi) + phase + config.phaseOffset
                let y = midY + (sin(angle) * Double(amp) * Double(envelope))
                if isFirst {
                    path.move(to: CGPoint(x: x, y: y))
                    isFirst = false
                } else {
                    path.addLine(to: CGPoint(x: x, y: y))
                }
            }
            context.setLineWidth(config.lineWidth)
            context.setLineCap(.round)
            context.setLineJoin(.round)
            context.setStrokeColor(config.color.cgColor)
            context.addPath(path)
            context.strokePath()
        }
        context.restoreGState()
    }
}
