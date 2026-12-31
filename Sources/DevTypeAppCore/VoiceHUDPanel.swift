import AppKit
import DevTypeSafety
import QuartzCore
import ExpanderEngine

/// Actionable follow-up attached to a transient Voice HUD error state.
public enum VoiceHUDActionKind: Equatable, Sendable {
    case recoverTranscript(sessionID: VoiceSessionID, characterCount: Int, recordedAt: Date)
    case recoverAudio(sessionID: VoiceSessionID, recordedAt: Date)
    case aiErrorDetails(title: String, message: String, canRetry: Bool)
    /// The failure is a set-up problem; the button opens the place that fixes it.
    case setup(VoiceSetupDestination)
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
        voiceName: String,
        voiceFallback: SpeechVoiceFallbackInfo? = nil
    )
    case success(text: String, diffSegments: [TranscriptDiffEngine.Segment]? = nil)
    case error(message: String, action: VoiceHUDActionKind? = nil)
}

/// Floating dictation HUD: Liquid Glass on macOS 26+, material fallback below.
/// Non-activating — never steals key focus from the field receiving dictation.
@MainActor
public final class VoiceHUDPanel: NSPanel, ThemeReactive {
    public static let shared = VoiceHUDPanel()

    public override var canBecomeKey: Bool { isExplicitFocusActive || isTerminalState }
    public override var canBecomeMain: Bool { false }

    private let blobContainer: LiquidGlassBlobHUDView
    private let fluidWaveView = FluidWaveVisualizerView()
    private let micImageView: NSImageView
    private let stateLabel: NSTextField
    private let voiceNameLabel: NSTextField
    private let modeBadgeView: PillBadgeView
    private let timerLabel: NSTextField
    private let transcriptLabel: NSTextField
    private let speakingScrollView: NSScrollView
    private let speakingTextView: NonFocusableSpeakingTextView
    private let keyViewLoopCoordinator = KeyViewLoopCoordinator()
    private let accessibilityCoordinator = VoiceOverlayAccessibilityCoordinator()
    private enum AnnouncedState: Equatable {
        case listening
        case transcribing
        case speaking
        case paused
        case success(String)
        case error(String, VoiceHUDActionKind?)
    }

    private static let accessibilityPlaybackSource = "voiceHUDPanel"

    private let clipboardWriter: (String) -> Bool
    private let announcer: (String, NSAccessibilityPriorityLevel, Bool, Bool) -> Void
    private let focusController: NonActivatingHUDFocusController
    private let isEscapeTapAvailableProvider: () -> Bool
    private var lastAnnouncedState: AnnouncedState?
    private var isExplicitFocusActive: Bool { accessibilityCoordinator.isExplicitFocusActive }
    private var isTerminalState = false
    private var lastThemeSnapshot: ThemeSnapshot
    private var layoutMetrics: VoiceOverlayLayoutMetrics
    private let headerStack = NSStackView()
    /// Full user-authored/result text. The label is only a bounded visual preview and may
    /// truncate or render a diff, so user actions must never read their payload back from it.
    private var canonicalTranscript = ""
    private var loadedSpeakingText: String?
    private var lastHighlightedRange: NSRange?
    private(set) var keyViewLoopUpdateCountForTesting = 0
    private(set) var scheduledResizeCountForTesting = 0
    private(set) var speakingTextLoadCountForTesting = 0
    private var dismissWorkItem: DispatchWorkItem?
    private var dismissGeneration: UInt64 = 0
    /// Non-nil only while the HUD represents a terminal state eligible for auto-dismiss.
    private var terminalDismissDelay: TimeInterval?
    private var currentModelName: String = "Apple Speech"
    /// Engine that took over this recording because the selected one was not ready.
    private var fallbackEngineName: String?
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
    private var isShowingErrorMessage = false
    private var isSpeakingMode = false
    private var isSpeechPaused = false
    private var shouldAnimateVisualizers = false
    private var recordingTimer: DispatchSourceTimer?
    private var elapsedSeconds = 0

    private var lockBtn: ThemedButton!
    private var escHintBadge: NSView!

    /// Injectable stop hook for speech playback; defaults to `VoiceSpeechController.shared.stop()`.
    var onStopSpeaking: (() -> Void)?
    /// Injectable pause/resume hook for speech playback; defaults to `VoiceSpeechController.shared.togglePause()`.
    var onTogglePause: (() -> Void)?
    /// Injectable cancel hook for dictation; defaults to `VoiceDictationController.shared.cancelDictation(discardedByUser: true)`.
    var onCancelDictation: (() -> Void)?
    /// Injectable opener for `.setup` actions; defaults to System Settings or the Voice pane.
    var openSetupDestination: @MainActor (VoiceSetupDestination) -> Void = VoiceSetupDestination.open
    private var pinBtn: ThemedButton!
    private var compactBtn: ThemedButton!
    private var copyBtn: ThemedButton!
    private var pauseBtn: ThemedButton!
    private var cancelBtn: ThemedButton!
    private var recoverBtn: HUDActionPillButton!
    private var activeAction: VoiceHUDActionKind?
    private var recoveryPopoverController: VoiceRecoveryPopoverController?

    nonisolated private static func defaultAnnounce(
        _ message: String,
        priority: NSAccessibilityPriorityLevel,
        allowDuringVoiceCapture: Bool,
        allowDuringSpeechPlayback: Bool
    ) {
        DevTypeAccessibility.announce(
            message,
            priority: priority,
            allowDuringVoiceCapture: allowDuringVoiceCapture,
            allowDuringSpeechPlayback: allowDuringSpeechPlayback
        )
    }

    public convenience init() {
        self.init(
            clipboardWriter: { text in
                PasteboardBroker.shared.writeUserClipboardString(text)
            },
            announcer: Self.defaultAnnounce
        )
    }

    convenience init(
        announcer: @escaping (String, NSAccessibilityPriorityLevel) -> Void
    ) {
        self.init(
            clipboardWriter: { text in
                PasteboardBroker.shared.writeUserClipboardString(text)
            },
            announcer: { message, priority, _, _ in
                announcer(message, priority)
            }
        )
    }

    convenience init(
        announcerWithSpeechOverride: @escaping (String, NSAccessibilityPriorityLevel, Bool) -> Void
    ) {
        self.init(
            clipboardWriter: { text in
                PasteboardBroker.shared.writeUserClipboardString(text)
            },
            announcer: { message, priority, _, allowDuringSpeechPlayback in
                announcerWithSpeechOverride(message, priority, allowDuringSpeechPlayback)
            }
        )
    }

    convenience init(
        clipboardWriter: @escaping (String) -> Bool,
        fullAnnouncer: @escaping (String, NSAccessibilityPriorityLevel, Bool) -> Void,
        frontmostApplicationProvider: @escaping () -> NSRunningApplication? = {
            NSWorkspace.shared.frontmostApplication
        },
        appActivator: @escaping (NSRunningApplication) -> Void = {
            $0.activate()
        }
    ) {
        self.init(
            clipboardWriter: clipboardWriter,
            announcer: { message, priority, allowDuringVoiceCapture, _ in
                fullAnnouncer(message, priority, allowDuringVoiceCapture)
            },
            frontmostApplicationProvider: frontmostApplicationProvider,
            appActivator: appActivator
        )
    }

    init(
        clipboardWriter: @escaping (String) -> Bool,
        announcer: @escaping (String, NSAccessibilityPriorityLevel, Bool, Bool) -> Void = VoiceHUDPanel.defaultAnnounce,
        frontmostApplicationProvider: @escaping () -> NSRunningApplication? = {
            NSWorkspace.shared.frontmostApplication
        },
        appActivator: @escaping (NSRunningApplication) -> Void = {
            $0.activate()
        },
        isEscapeTapAvailableProvider: @escaping () -> Bool = {
            EventTapEngine.shared.isTapRunning
        }
    ) {
        let loc = LocalizationManager.shared
        self.clipboardWriter = clipboardWriter
        self.announcer = announcer
        self.focusController = NonActivatingHUDFocusController(
            logContext: "VoiceHUD",
            frontmostApplicationProvider: frontmostApplicationProvider,
            appActivator: appActivator
        )
        self.isEscapeTapAvailableProvider = isEscapeTapAvailableProvider
        self.stateLabel = DevTypeTheme.makeLabel(
            loc.s("voice.hud.status.listening"),
            style: .caption2,
            weight: .medium,
            color: DevTypeTheme.textSecondary
        )
        self.stateLabel.maximumNumberOfLines = 1
        self.stateLabel.cell?.lineBreakMode = .byTruncatingTail

        self.voiceNameLabel = DevTypeTheme.makeLabel(
            "",
            style: .micro,
            weight: .medium,
            color: DevTypeTheme.textTertiary
        )
        self.voiceNameLabel.maximumNumberOfLines = 1
        self.voiceNameLabel.cell?.lineBreakMode = .byTruncatingTail
        self.voiceNameLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        self.voiceNameLabel.isHidden = true

        self.modeBadgeView = PillBadgeView(
            text: loc.s("voice.hud.mode.handsFree"),
            tint: DevTypeTheme.statusGreen,
            showsDot: false,
            style: .tiny,
            weight: .semibold
        )
        self.modeBadgeView.isHidden = true

        self.timerLabel = DevTypeTheme.makeLabel(
            "0:00",
            style: .micro,
            weight: .medium,
            family: .monospacedDigit,
            color: DevTypeTheme.textTertiary
        )
        self.timerLabel.isHidden = true

        self.transcriptLabel = DevTypeTheme.makeLabel(
            loc.s("voice.hud.placeholder"),
            style: .subheadline,
            weight: .regular,
            color: DevTypeTheme.textSecondary,
            wrapping: true
        )
        self.transcriptLabel.maximumNumberOfLines = 5
        self.transcriptLabel.cell?.wraps = true
        self.transcriptLabel.cell?.lineBreakMode = .byWordWrapping
        self.speakingScrollView = NSScrollView()
        self.speakingTextView = NonFocusableSpeakingTextView()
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
        self.micImageView.dtSetAccessibilityElement(false)

        let initialSnapshot = ThemeEngine.shared.snapshot
        let initialMetrics = VoiceOverlayLayoutMetrics(
            textScale: initialSnapshot.textScale,
            visibleScreenSize: NSScreen.main?.visibleFrame.size
        )
        self.lastThemeSnapshot = initialSnapshot
        self.layoutMetrics = initialMetrics

        super.init(
            contentRect: NSRect(
                x: 0,
                y: 0,
                width: initialMetrics.hudBaseSize.width,
                height: initialMetrics.hudBaseSize.height
            ),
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
        ThemeEngine.shared.register(self, applyImmediately: false)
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
        pinBtn.identifier = NSUserInterfaceItemIdentifier("voice.hud.pin")
        accessibilityCoordinator.configureHeaderToggle(pinBtn, labelKey: "voice.hud.pin", isOn: isPinned)

        compactBtn = makeHeaderButton(symbol: "rectangle.compress.vertical", action: #selector(toggleCompact))
        compactBtn.toolTip = loc.s("voice.hud.compact")
        compactBtn.identifier = NSUserInterfaceItemIdentifier("voice.hud.compact")
        accessibilityCoordinator.configureHeaderToggle(compactBtn, labelKey: "voice.hud.compact", isOn: isCompactMode)

        copyBtn = makeHeaderButton(symbol: "doc.on.doc", action: #selector(copyTranscript))
        copyBtn.toolTip = loc.s("voice.hud.copy")
        copyBtn.setAccessibilityLabel(loc.s("voice.hud.copy"))
        copyBtn.isEnabled = false

        pauseBtn = makeHeaderButton(
            symbol: "pause.fill",
            action: #selector(togglePauseSpeaking),
            size: 22,
            showsCircularBackdrop: true
        )
        pauseBtn.toolTip = loc.s("voice.hud.pauseSpeaking")
        pauseBtn.setAccessibilityLabel(loc.s("voice.hud.pauseSpeaking"))
        pauseBtn.isHidden = true

        cancelBtn = makeHeaderButton(
            symbol: "xmark",
            action: #selector(cancelRecording),
            size: 22,
            showsCircularBackdrop: true
        )
        cancelBtn.identifier = NSUserInterfaceItemIdentifier("voice.hud.cancel")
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
        headerStack.addArrangedSubview(voiceNameLabel)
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
        headerStack.addArrangedSubview(pauseBtn)
        headerStack.addArrangedSubview(cancelBtn)

        transcriptLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
        transcriptLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        speakingScrollView.translatesAutoresizingMaskIntoConstraints = false
        speakingScrollView.borderType = .noBorder
        speakingScrollView.drawsBackground = false
        speakingScrollView.backgroundColor = .clear
        speakingScrollView.contentView.drawsBackground = false
        speakingScrollView.hasVerticalScroller = true
        speakingScrollView.hasHorizontalScroller = false
        speakingScrollView.autohidesScrollers = true
        speakingScrollView.scrollerStyle = .overlay
        speakingScrollView.isHidden = true
        speakingScrollView.setContentHuggingPriority(.defaultLow, for: .horizontal)
        speakingScrollView.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        speakingScrollView.setContentHuggingPriority(.defaultLow, for: .vertical)
        speakingScrollView.setContentCompressionResistancePriority(.defaultLow, for: .vertical)

        speakingTextView.isEditable = false
        speakingTextView.isSelectable = false
        speakingTextView.isRichText = true
        speakingTextView.drawsBackground = false
        speakingTextView.backgroundColor = .clear
        speakingTextView.textContainerInset = NSSize(width: 0, height: 1)
        speakingTextView.minSize = .zero
        speakingTextView.maxSize = NSSize(
            width: CGFloat.greatestFiniteMagnitude,
            height: CGFloat.greatestFiniteMagnitude
        )
        speakingTextView.isVerticallyResizable = true
        speakingTextView.isHorizontallyResizable = false
        speakingTextView.autoresizingMask = [.width]
        speakingTextView.textContainer?.lineFragmentPadding = 0
        speakingTextView.textContainer?.widthTracksTextView = true
        speakingTextView.textContainer?.containerSize = NSSize(
            width: layoutMetrics.hudSpeakingTextContainerWidth,
            height: CGFloat.greatestFiniteMagnitude
        )
        accessibilityCoordinator.configureSpeakingTextViewAccessibility(speakingTextView)
        speakingScrollView.documentView = speakingTextView

        fluidWaveView.translatesAutoresizingMaskIntoConstraints = false
        fluidWaveView.widthAnchor.constraint(equalToConstant: 38).isActive = true
        fluidWaveView.heightAnchor.constraint(equalToConstant: 14).isActive = true

        rootStack.addArrangedSubview(headerStack)
        rootStack.addArrangedSubview(transcriptLabel)
        rootStack.addArrangedSubview(speakingScrollView)

        NSLayoutConstraint.activate([
            rootStack.topAnchor.constraint(equalTo: blobContainer.contentHost.topAnchor, constant: 10),
            rootStack.leadingAnchor.constraint(equalTo: blobContainer.contentHost.leadingAnchor, constant: 16),
            rootStack.trailingAnchor.constraint(equalTo: blobContainer.contentHost.trailingAnchor, constant: -16),
            rootStack.bottomAnchor.constraint(equalTo: blobContainer.contentHost.bottomAnchor, constant: -10),
            headerStack.widthAnchor.constraint(equalTo: rootStack.widthAnchor),
            transcriptLabel.widthAnchor.constraint(equalTo: rootStack.widthAnchor),
            speakingScrollView.widthAnchor.constraint(equalTo: rootStack.widthAnchor)
        ])

        updateKeyViewLoop()
    }

    private func makeHeaderButton(
        symbol: String,
        action: Selector,
        size: CGFloat = 22,
        showsCircularBackdrop: Bool = false
    ) -> ThemedButton {
        let btn = ThemedButton(
            background: showsCircularBackdrop ? { DevTypeTheme.contrastOverlay(0.06) } : nil,
            cornerRadius: size / 2,
            observesDisplayOptions: true
        )
        btn.title = ""
        btn.imagePosition = .imageOnly
        btn.target = self
        btn.action = action
        btn.isBordered = false
        btn.bezelStyle = .regularSquare
        btn.setAccessibilityRole(.button)
        btn.configureScalableSymbol(
            baseWidth: size,
            baseHeight: size,
            sizeMode: .exact,
            cornerRadius: .capsule,
            symbol: symbol,
            baseSymbolPointSize: 11,
            weight: .medium,
            tint: { DevTypeTheme.textSecondary }
        )
        return btn
    }

    private func makeLockButton(title: String, tooltip: String) -> ThemedButton {
        let btn = ThemedButton(
            background: { DevTypeTheme.accent.withAlphaComponent(0.14) },
            border: { DevTypeTheme.accent.withAlphaComponent(0.32) },
            borderWidth: 0.75,
            cornerRadius: 9,
            observesDisplayOptions: true
        )
        btn.identifier = NSUserInterfaceItemIdentifier("voice.hud.lock")
        btn.title = title
        btn.target = self
        btn.action = #selector(lockHandsFree)
        btn.isBordered = false
        btn.dtBindFont(style: .tiny, weight: .semibold)
        btn.imagePosition = .imageLeading
        btn.toolTip = tooltip
        btn.setAccessibilityRole(.button)
        btn.setAccessibilityLabel(title)
        btn.setContentHuggingPriority(.required, for: .horizontal)
        btn.setContentCompressionResistancePriority(.required, for: .horizontal)
        btn.configureScalableSymbol(
            baseWidth: 52,
            baseHeight: 20,
            sizeMode: .minimum,
            cornerRadius: .scaled(9),
            symbol: "lock.open",
            baseSymbolPointSize: 9.5,
            weight: .semibold,
            tint: { DevTypeTheme.accent }
        )
        return btn
    }

    private func makeEscHintBadge(text: String) -> NSView {
        let container = ThemedSurfaceView(
            background: { DevTypeTheme.contrastOverlay(0.07) },
            border: { DevTypeTheme.hairline },
            borderWidth: 0.75,
            cornerRadius: 4,
            observesDisplayOptions: true
        )
        container.identifier = NSUserInterfaceItemIdentifier("voice.hud.escHint")
        container.translatesAutoresizingMaskIntoConstraints = false
        container.dtSetAccessibilityElement(false)

        let label = DevTypeTheme.makeLabel(
            text,
            style: .tiny,
            weight: .medium,
            family: .monospaced,
            color: DevTypeTheme.textTertiary
        )
        label.translatesAutoresizingMaskIntoConstraints = false
        label.dtSetAccessibilityElement(false)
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

    // MARK: - Keyboard Focus & Key-View Loop

    /// Explicitly focuses the Voice HUD for keyboard navigation without activating DevType.
    /// Records the prior frontmost app and cancels any pending terminal auto-dismiss while key.
    @discardableResult
    public func focusForKeyboardInteraction() -> Bool {
        guard isVisible else { return false }
        accessibilityCoordinator.hudDidFocusForKeyboardInteraction()
        refreshSpeakingEscHintIfNeeded()
        cancelAutoDismiss()
        updateKeyViewLoop()
        return focusController.focusPanel(self) {
            WindowOrdering.logCaught(DTMakeKeyCatchingException(self), context: "VoiceHUD.focus")
        }
    }

    public override func becomeKey() {
        focusController.capturePriorFrontmostApplicationIfNeeded()
        super.becomeKey()
        refreshSpeakingEscHintIfNeeded()
        cancelAutoDismiss()
        updateKeyViewLoop()
        if firstResponder == nil || firstResponder === self, let initial = initialFirstResponder {
            makeFirstResponder(initial)
        }
    }

    public override func resignKey() {
        super.resignKey()
        let decision = accessibilityCoordinator.hudDidResignKey(
            isPopoverShown: recoveryPopoverController?.isShown == true,
            isPinned: isPinned,
            isVisible: isVisible,
            terminalDismissDelay: terminalDismissDelay
        )
        refreshSpeakingEscHintIfNeeded()
        focusController.handleResignKey(
            shouldClearPriorIfSwitched: decision.shouldClearPriorFrontmostAppIfSwitched
        )
        if let delay = decision.autoDismissDelay {
            scheduleAutoDismiss(after: delay)
        }
    }

    public override func cancelOperation(_ sender: Any?) {
        if let existing = recoveryPopoverController, existing.isShown {
            existing.close()
            return
        }
        if isSpeakingMode {
            cancelRecording()
            return
        }
        let delay = accessibilityCoordinator.hudDidReleaseFocus(
            isPinned: isPinned,
            isVisible: isVisible,
            isPopoverShown: recoveryPopoverController?.isShown == true,
            terminalDismissDelay: terminalDismissDelay
        )
        refreshSpeakingEscHintIfNeeded()
        focusController.releaseKeyFocusAndRestorePriorApp(from: self)
        if let delay {
            scheduleAutoDismiss(after: delay)
        }
    }

    public override func close() {
        accessibilityCoordinator.hudDidDismiss()
        focusController.performDismissal {
            super.close()
        }
    }

    private func updateKeyViewLoop() {
        keyViewLoopUpdateCountForTesting += 1
        let preferred: NSView? = !recoverBtn.isHidden ? recoverBtn : nil
        keyViewLoopCoordinator.update(
            sections: [[recoverBtn, lockBtn, copyBtn, compactBtn, pinBtn, pauseBtn, cancelBtn]],
            in: self,
            preferredInitialFirstResponder: preferred
        )
    }

    // MARK: - Actions

    @objc private func togglePin() {
        isPinned.toggle()
        let iconName = isPinned ? "pin.fill" : "pin"
        let pinned = isPinned
        pinBtn.setThemedSymbol(
            iconName,
            basePointSize: 11,
            weight: .medium,
            tint: { pinned ? DevTypeTheme.accent : DevTypeTheme.textSecondary }
        )
        let loc = LocalizationManager.shared
        let pinTitle = loc.s(isPinned ? "voice.hud.unpin" : "voice.hud.pin")
        pinBtn.toolTip = pinTitle
        accessibilityCoordinator.configureHeaderToggle(pinBtn, labelKey: "voice.hud.pin", isOn: isPinned)
        if isPinned {
            cancelAutoDismiss()
            if !isVisible {
                showOnScreen(animate: shouldAnimateVisualizers)
            }
            alphaValue = 1
        } else if accessibilityCoordinator.shouldScheduleAutoDismiss(
            isPinned: isPinned,
            isVisible: isVisible,
            isHUDKeyWindow: isKeyWindow,
            isPopoverShown: recoveryPopoverController?.isShown == true
        ), let terminalDismissDelay {
            scheduleAutoDismiss(after: terminalDismissDelay)
        }
        postAnnouncement(
            pinTitle,
            priority: .medium,
            allowDuringVoiceCapture: true,
            allowDuringSpeechPlayback: true
        )
    }

    @objc private func toggleCompact() {
        isCompactMode.toggle()
        isShowingErrorMessage = false
        updateTranscriptSurfaceVisibility()
        compactBtn.setThemedSymbol(
            isCompactMode ? "rectangle.expand.vertical" : "rectangle.compress.vertical",
            basePointSize: 11,
            weight: .medium,
            tint: { DevTypeTheme.textSecondary }
        )
        let actionTitle = LocalizationManager.shared.s(
            isCompactMode ? "voice.hud.expand" : "voice.hud.compact"
        )
        compactBtn.toolTip = actionTitle
        accessibilityCoordinator.configureHeaderToggle(compactBtn, labelKey: "voice.hud.compact", isOn: isCompactMode)
        postAnnouncement(
            actionTitle,
            priority: .medium,
            allowDuringVoiceCapture: true,
            allowDuringSpeechPlayback: true
        )
        let activeText = isSpeakingMode ? canonicalTranscript : transcriptLabel.stringValue
        scheduleSize(forText: isCompactMode ? "" : activeText)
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

    @objc private func togglePauseSpeaking() {
        guard isSpeakingMode else { return }
        if let onTogglePause {
            onTogglePause()
        } else {
            VoiceSpeechController.shared.togglePause()
        }
    }

    @objc private func cancelRecording() {
        let wasSpeaking = isSpeakingMode
        stopTimer()
        closeRecoveryPopover()
        if wasSpeaking {
            isSpeakingMode = false
            isSpeechPaused = false
            pauseBtn.isHidden = true
            if let onStopSpeaking {
                onStopSpeaking()
            } else {
                VoiceSpeechController.shared.stop()
            }
        } else {
            if let onCancelDictation {
                onCancelDictation()
            } else {
                VoiceDictationController.shared.cancelDictation(discardedByUser: true)
            }
        }
        hide()
        let loc = LocalizationManager.shared
        let announcement = loc.s(
            wasSpeaking ? "voice.hud.announced.speechStopped" : "voice.hud.announced.dictationCancelled"
        )
        postAnnouncement(
            announcement,
            priority: .medium,
            allowDuringVoiceCapture: true,
            allowDuringSpeechPlayback: true
        )
    }

    @objc private func openRecoveryPopover() {
        guard let activeAction else { return }
        if case .setup(let destination) = activeAction {
            // Hide first: dismissal hands focus back to the previous app, which would otherwise
            // land on top of the window that is about to open.
            hide()
            openSetupDestination(destination)
            return
        }
        if let existing = recoveryPopoverController, existing.isShown {
            existing.close()
            return
        }

        let loc = LocalizationManager.shared
        let content: VoiceRecoveryPopoverContent
        switch activeAction {
        case .recoverTranscript(let sessionID, _, _), .recoverAudio(let sessionID, _):
            guard let session = VoiceRecoveryService.shared
                .recoverableUndelivered()
                .first(where: { $0.id == sessionID }) else {
                ToastPanel.show(loc.s("activity.recovery.unavailable.title"), symbol: "exclamationmark.triangle")
                hide()
                return
            }
            let text = VoiceRecoveryService.recoveredText(session)
            if !text.isEmpty {
                content = .recoveredTranscript(session: session, text: text)
            } else if VoiceRecoveryService.hasRecoverableAudio(session) {
                content = .recoveredAudio(session: session)
            } else {
                ToastPanel.show(loc.s("activity.recovery.unavailable.title"), symbol: "exclamationmark.triangle")
                hide()
                return
            }

        case .aiErrorDetails(let title, let message, let canRetry):
            content = .aiFailure(title: title, message: message, canRetry: canRetry)

        case .setup:
            return
        }

        focusController.capturePriorFrontmostApplicationIfNeeded()
        cancelAutoDismiss()
        accessibilityCoordinator.popoverWillPresent(isHUDKeyWindow: isKeyWindow)
        weak var presentedController: VoiceRecoveryPopoverController?
        let controller = VoiceRecoveryPopoverController(
            initialTargetApp: focusController.priorFrontmostApplication,
            onDidCloseWithReason: { [weak self] reason in
                guard let self else { return }
                // A late callback from a popover closed programmatically must not drop a newer one.
                if self.recoveryPopoverController === presentedController {
                    self.recoveryPopoverController = nil
                }
                let decision = self.accessibilityCoordinator.popoverDidClose(
                    reason: reason,
                    isHUDVisible: self.isVisible,
                    isPinned: self.isPinned,
                    isHUDKeyWindow: self.isKeyWindow,
                    terminalDismissDelay: self.terminalDismissDelay
                )
                switch decision {
                case .none:
                    break
                case .returnFocusToHUD:
                    self.focusForKeyboardInteraction()
                    if !self.recoverBtn.isHidden {
                        self.makeFirstResponder(self.recoverBtn)
                    }
                case .scheduleAutoDismiss(let delay):
                    self.scheduleAutoDismiss(after: delay)
                }
            }
        )
        presentedController = controller
        recoveryPopoverController = controller
        controller.show(content: content, relativeTo: recoverBtn, preferredEdge: .maxY)
    }

    public func closeRecoveryPopover() {
        let controller = recoveryPopoverController
        recoveryPopoverController = nil
        if let controller, controller.isShown {
            controller.close(reason: .programmatic)
        }
        // The close animates, and this panel just dropped its only strong reference to the
        // controller (the popover's delegate), so popoverDidClose can arrive late or never. Reset
        // focus ownership now; a .programmatic callback that still arrives is a no-op once the
        // coordinator is no longer .popoverPresented.
        if accessibilityCoordinator.isPopoverPresented {
            _ = accessibilityCoordinator.popoverDidClose(
                reason: .programmatic,
                isHUDVisible: isVisible,
                isPinned: isPinned,
                isHUDKeyWindow: isKeyWindow,
                terminalDismissDelay: terminalDismissDelay
            )
        }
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
        let previousMode = currentDictationMode
        currentDictationMode = mode
        applyModePresentation(isCaptureActive: !modeBadgeView.isHidden)
        updateKeyViewLoop()
        if previousMode == .hold, mode == .handsFree {
            let loc = LocalizationManager.shared
            postAnnouncement(
                loc.s("voice.hud.announced.lockedHandsFree"),
                priority: .medium,
                allowDuringVoiceCapture: true
            )
        }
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
        accessibilityCoordinator.clearTranscriptAccessibilityOverride(on: transcriptLabel)
        let loc = LocalizationManager.shared

        switch state {
        case .listening(let modelName, let mode):
            isTerminalState = false
            closeRecoveryPopover()
            configureHeaderAction(nil, localization: loc)
            isSpeakingMode = false
            isShowingErrorMessage = false
            clearSpeakingPresentation()
            DevTypeAccessibility.setSpeechPlaybackActive(false, source: Self.accessibilityPlaybackSource)
            canonicalTranscript = ""
            currentModelName = modelName
            fallbackEngineName = nil
            currentDictationMode = mode
            applyModePresentation(isCaptureActive: true, showEscHint: true)
            updateStatus(loc.s("voice.hud.status.listening"), color: DevTypeTheme.accent)
            updatePauseButton(isSpeaking: false, isPaused: false, loc: loc)
            updateCancelButton(isSpeaking: false, loc: loc)
            transcriptLabel.stringValue = loc.s("voice.hud.placeholder")
            transcriptLabel.textColor = DevTypeTheme.textSecondary
            fluidWaveView.isHidden = false
            fluidWaveView.isTranscribing = false
            blobContainer.setActive(true)
            startTimer()
            scheduleSize(forText: isCompactMode ? "" : "")
            updateAccessibility(status: stateLabel.stringValue, transcript: transcriptLabel.stringValue)
            shouldAnimateVisualizers = true
            showOnScreen(animate: true)
            announceIfChanged(.listening, message: stateLabel.stringValue, priority: .low)
            DevTypeAccessibility.isVoiceCaptureActive = true

        case .streaming(let transcript, let modelName, let mode):
            isTerminalState = false
            closeRecoveryPopover()
            configureHeaderAction(nil, localization: loc)
            isSpeakingMode = false
            isShowingErrorMessage = false
            clearSpeakingPresentation()
            DevTypeAccessibility.setSpeechPlaybackActive(false, source: Self.accessibilityPlaybackSource)
            canonicalTranscript = transcript
            currentModelName = modelName
            currentDictationMode = mode
            applyModePresentation(isCaptureActive: true, showEscHint: true)
            updateStatus(loc.s("voice.hud.status.live"), color: DevTypeTheme.accent)
            updatePauseButton(isSpeaking: false, isPaused: false, loc: loc)
            updateCancelButton(isSpeaking: false, loc: loc)
            let prompt = loc.s("voice.hud.listening")
            transcriptLabel.stringValue = transcript.isEmpty ? prompt : transcript
            transcriptLabel.textColor = DevTypeTheme.textPrimary
            fluidWaveView.isHidden = false
            fluidWaveView.isTranscribing = false
            blobContainer.setActive(true)
            scheduleSize(forText: isCompactMode ? "" : transcript)
            updateAccessibility(status: stateLabel.stringValue, transcript: transcriptLabel.stringValue)
            shouldAnimateVisualizers = true
            showOnScreen(animate: true)
            DevTypeAccessibility.isVoiceCaptureActive = true

        case .transcribing(let modelName):
            isTerminalState = false
            closeRecoveryPopover()
            configureHeaderAction(nil, localization: loc)
            isSpeakingMode = false
            isShowingErrorMessage = false
            clearSpeakingPresentation()
            DevTypeAccessibility.isVoiceCaptureActive = false
            DevTypeAccessibility.setSpeechPlaybackActive(false, source: Self.accessibilityPlaybackSource)
            currentModelName = modelName
            applyModePresentation(isCaptureActive: false, showEscHint: true)
            updateStatus(
                modelName == fallbackEngineName
                    ? loc.s("voice.hud.status.polishingWith", modelName)
                    : loc.s("voice.hud.status.polishing"),
                color: DevTypeTheme.accent
            )
            fluidWaveView.isHidden = false
            updatePauseButton(isSpeaking: false, isPaused: false, loc: loc)
            updateCancelButton(isSpeaking: false, loc: loc)
            fluidWaveView.isTranscribing = true
            stopTimer()
            updateAudioLevel(0)
            blobContainer.setActive(true)
            updateAccessibility(status: stateLabel.stringValue, transcript: transcriptLabel.stringValue)
            shouldAnimateVisualizers = true
            showOnScreen(animate: true)
            announceIfChanged(.transcribing, message: stateLabel.stringValue, priority: .medium)

        case .speaking(let text, let progress, let isPaused, let voiceName, let voiceFallback):
            isTerminalState = false
            isSpeakingMode = true
            isShowingErrorMessage = false
            updateTranscriptSurfaceVisibility()
            DevTypeAccessibility.isVoiceCaptureActive = false
            DevTypeAccessibility.setSpeechPlaybackActive(!isPaused, source: Self.accessibilityPlaybackSource)
            closeRecoveryPopover()
            configureHeaderAction(
                voiceFallback != nil ? .setup(.voicePreferences) : nil,
                localization: loc
            )
            applyModePresentation(isCaptureActive: false, showEscHint: shouldShowSpeakingEscHint())
            canonicalTranscript = text
            updateVoiceNameLabel(voiceName, voiceFallback: voiceFallback, localization: loc)
            stopTimer()
            let statusText = loc.s(isPaused ? "voice.hud.status.paused" : "voice.hud.status.speaking")
            let statusColor = isPaused ? DevTypeTheme.textSecondary : DevTypeTheme.accent
            let symbolName = isPaused ? "pause.fill" : "speaker.wave.2.fill"
            updateStatus(statusText, color: statusColor, symbol: symbolName)
            updatePauseButton(isSpeaking: true, isPaused: isPaused, loc: loc)
            updateCancelButton(isSpeaking: true, loc: loc)
            accessibilityCoordinator.configureSpeakingTextViewAccessibility(speakingTextView)
            loadSpeakingTextIfNeeded(text)
            fluidWaveView.isHidden = false
            fluidWaveView.isTranscribing = false
            updateAudioLevel(isPaused ? 0 : 0.35)
            blobContainer.setActive(!isPaused)
            scheduleSize(forText: isCompactMode ? "" : text)
            updateAccessibility(status: stateLabel.stringValue, transcript: text)
            shouldAnimateVisualizers = !isPaused
            showOnScreen(animate: !isPaused)
            applySpeakingHighlight(progress: progress)
            if isPaused {
                announceIfChanged(.paused, message: statusText, priority: .medium)
            } else {
                announceIfChanged(
                    .speaking,
                    message: statusText,
                    priority: .low,
                    allowDuringSpeechPlayback: true
                )
            }

        case .success(let text, let diffSegments):
            isTerminalState = true
            closeRecoveryPopover()
            configureHeaderAction(nil, localization: loc)
            isSpeakingMode = false
            isShowingErrorMessage = false
            clearSpeakingPresentation()
            DevTypeAccessibility.isVoiceCaptureActive = false
            DevTypeAccessibility.setSpeechPlaybackActive(false, source: Self.accessibilityPlaybackSource)
            canonicalTranscript = text
            terminalDismissDelay = VoiceHUDPresentationTiming.successHoldDuration
                * AccessibilityDisplayPreferences.messageDuration.multiplier
            applyModePresentation(isCaptureActive: false, showEscHint: false)
            stopTimer()
            updateStatus(loc.s("voice.hud.status.inserted"), color: DevTypeTheme.statusGreen)
            updatePauseButton(isSpeaking: false, isPaused: false, loc: loc)
            updateCancelButton(isSpeaking: false, loc: loc)
            if let diffSegments, diffSegments.contains(where: { $0.isCut }) {
                let attrStr = NSMutableAttributedString()
                for seg in diffSegments {
                    if seg.isCut {
                        let cutAttrs: [NSAttributedString.Key: Any] = [
                            .font: DevTypeTheme.font(.subheadline, .regular),
                            .foregroundColor: DevTypeTheme.textTertiary,
                            .strikethroughStyle: NSUnderlineStyle.single.rawValue,
                            .strikethroughColor: DevTypeTheme.statusOrange
                        ]
                        attrStr.append(NSAttributedString(string: seg.text + " ", attributes: cutAttrs))
                    } else {
                        let keptAttrs: [NSAttributedString.Key: Any] = [
                            .font: DevTypeTheme.font(.subheadline, .regular),
                            .foregroundColor: DevTypeTheme.textPrimary
                        ]
                        attrStr.append(NSAttributedString(string: seg.text + " ", attributes: keptAttrs))
                    }
                }
                transcriptLabel.attributedStringValue = attrStr
                // NSTextField answers accessibilityValue from its cell's string, so the struck-out
                // filler words would be read aloud; the canonical transcript goes on the cell too.
                accessibilityCoordinator.setTranscriptAccessibilityOverride(canonicalTranscript, on: transcriptLabel)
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
            shouldAnimateVisualizers = false
            showOnScreen(animate: false)
            let preview = Self.announcementPreview(for: text)
            let announcement = preview.isEmpty ? stateLabel.stringValue : "\(stateLabel.stringValue). \(preview)"
            announceIfChanged(.success(text), message: announcement, priority: .medium)

        case .error(let message, let action):
            isTerminalState = true
            closeRecoveryPopover()
            configureHeaderAction(action, localization: loc)
            terminalDismissDelay = VoiceHUDPresentationTiming.errorHoldDuration(
                isRecoverable: action != nil
            ) * AccessibilityDisplayPreferences.messageDuration.multiplier
            applyModePresentation(isCaptureActive: false, showEscHint: false)
            isSpeakingMode = false
            let trimmedMessage = message.trimmingCharacters(in: .whitespacesAndNewlines)
            isShowingErrorMessage = !trimmedMessage.isEmpty
            clearSpeakingPresentation()
            DevTypeAccessibility.isVoiceCaptureActive = false
            DevTypeAccessibility.setSpeechPlaybackActive(false, source: Self.accessibilityPlaybackSource)
            canonicalTranscript = ""
            stopTimer()
            updateStatus(loc.s("voice.hud.status.failed"), color: DevTypeTheme.statusOrange)
            updatePauseButton(isSpeaking: false, isPaused: false, loc: loc)
            updateCancelButton(isSpeaking: false, loc: loc)
            transcriptLabel.stringValue = message
            transcriptLabel.textColor = DevTypeTheme.textPrimary
            fluidWaveView.isHidden = action != nil
            fluidWaveView.isTranscribing = false
            updateAudioLevel(0)
            blobContainer.setActive(false)
            scheduleSize(forText: isShowingErrorMessage ? message : "")
            updateAccessibility(status: stateLabel.stringValue, transcript: message)
            shouldAnimateVisualizers = false
            showOnScreen(animate: false)
            var announcement = trimmedMessage.isEmpty ? stateLabel.stringValue : "\(stateLabel.stringValue). \(trimmedMessage)"
            if action != nil {
                let actionHint = loc.s("voice.hud.announced.actionAvailable", recoverBtn.title)
                announcement = "\(announcement). \(actionHint)"
            }
            announceIfChanged(.error(message, action), message: announcement, priority: .high)
        }

        copyBtn.isEnabled = !canonicalTranscript.isEmpty
        updateKeyViewLoop()
        if accessibilityCoordinator.shouldScheduleAutoDismiss(
            isPinned: isPinned,
            isVisible: isVisible,
            isHUDKeyWindow: isKeyWindow,
            isPopoverShown: recoveryPopoverController?.isShown == true
        ), let terminalDismissDelay {
            scheduleAutoDismiss(after: terminalDismissDelay)
        }
    }

    /// Names the engine that took over when the selected one could not run, so an Apple transcript
    /// is never mistaken for a Whisper one.
    public func showFallbackEngine(_ modelName: String) {
        guard !isTerminalState, !isSpeakingMode else { return }
        fallbackEngineName = modelName
        // The state is still "transcribing", but VoiceOver has only heard it without the engine.
        lastAnnouncedState = nil
        updateState(.transcribing(modelName: modelName))
    }

    private func configureHeaderAction(_ action: VoiceHUDActionKind?, localization loc: LocalizationManager) {
        activeAction = action
        guard let action else {
            recoverBtn.isHidden = true
            return
        }
        let title: String
        var accessibilityTitle: String?
        switch action {
        case .recoverTranscript, .recoverAudio:
            title = loc.s("voice.hud.recover")
        case .aiErrorDetails:
            title = loc.s("voice.hud.details")
        case .setup(.systemSettings(let kind)):
            title = loc.s("voice.hud.openSettings")
            accessibilityTitle = loc.s(
                "voice.hud.openSettings.ax",
                PermissionCopy.localized(using: loc).settingsToggleDisplayName(for: kind)
            )
        case .setup(.voicePreferences):
            title = loc.s("voice.hud.voicePreferences")
        case .setup(.soundSettings):
            title = loc.s("prefs.voice.mic.openSound")
        }
        recoverBtn.title = title
        recoverBtn.toolTip = accessibilityTitle ?? title
        recoverBtn.setAccessibilityLabel(accessibilityTitle ?? title)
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

    private func updatePauseButton(isSpeaking: Bool, isPaused: Bool, loc: LocalizationManager) {
        isSpeechPaused = isSpeaking && isPaused
        pauseBtn.isHidden = !isSpeaking
        guard isSpeaking else { return }
        let symbol = isPaused ? "play.fill" : "pause.fill"
        let title = loc.s(isPaused ? "voice.hud.resumeSpeaking" : "voice.hud.pauseSpeaking")
        pauseBtn.setThemedSymbol(
            symbol,
            basePointSize: 11,
            weight: .medium,
            tint: { isPaused ? .white : DevTypeTheme.textSecondary }
        )
        pauseBtn.backgroundColorProvider = isPaused
            ? { DevTypeTheme.accent }
            : { DevTypeTheme.contrastOverlay(0.06) }
        pauseBtn.toolTip = title
        pauseBtn.setAccessibilityLabel(title)
    }

    private func updateCancelButton(isSpeaking: Bool, loc: LocalizationManager) {
        let title = loc.s(isSpeaking ? "voice.hud.stopSpeaking" : "voice.hud.cancel")
        cancelBtn.toolTip = title
        cancelBtn.setAccessibilityLabel(title)
    }

    /// Updates the active word highlight and auto-scrolls the speaking text view during
    /// steady-state playback without rebuilding the attributed string, key-view loop, or
    /// scheduling HUD frame resizes.
    public func updateSpeakingProgress(_ progress: SpeechSynthesisProgress) {
        guard isSpeakingMode else { return }
        applySpeakingHighlight(progress: progress)
    }

    func isShowingSpeakingUtterance(_ text: String) -> Bool {
        isSpeakingMode && !isSpeechPaused && loadedSpeakingText == text && isVisible
    }

    private func shouldShowSpeakingEscHint() -> Bool {
        isEscapeTapAvailableProvider() || isKeyWindow || isExplicitFocusActive
    }

    private func refreshSpeakingEscHintIfNeeded() {
        guard isSpeakingMode else { return }
        escHintBadge.isHidden = !shouldShowSpeakingEscHint()
    }

    private func updateTranscriptSurfaceVisibility() {
        transcriptLabel.isHidden = (isCompactMode && !isShowingErrorMessage) || isSpeakingMode
        speakingScrollView.isHidden = isCompactMode || !isSpeakingMode
    }

    private func updateVoiceNameLabel(
        _ voiceName: String,
        voiceFallback: SpeechVoiceFallbackInfo? = nil,
        localization loc: LocalizationManager = .shared
    ) {
        let trimmed = voiceName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let voiceFallback else {
            voiceNameLabel.stringValue = trimmed
            voiceNameLabel.toolTip = nil
            voiceNameLabel.isHidden = trimmed.isEmpty
            return
        }
        let substituteName = trimmed.isEmpty
            ? voiceFallback.fallbackVoiceName.trimmingCharacters(in: .whitespacesAndNewlines)
            : trimmed
        let missingName = voiceFallback.missingVoiceDisplayName
        voiceNameLabel.stringValue = substituteName.isEmpty
            ? loc.s("voice.hud.voiceFallback.generic")
            : loc.s("voice.hud.voiceFallback.label", substituteName)
        let tooltipKey: String
        switch voiceFallback.source {
        case .localOverride:
            tooltipKey = "voice.hud.voiceFallback.tooltip.local"
        case .synced, .callerExplicit:
            tooltipKey = "voice.hud.voiceFallback.tooltip.synced"
        }
        voiceNameLabel.toolTip = loc.s(tooltipKey, missingName, substituteName)
        voiceNameLabel.isHidden = false
    }

    private func clearSpeakingPresentation() {
        voiceNameLabel.stringValue = ""
        voiceNameLabel.toolTip = nil
        voiceNameLabel.isHidden = true
        loadedSpeakingText = nil
        lastHighlightedRange = nil
        if let textStorage = speakingTextView.textStorage, textStorage.length > 0 {
            textStorage.beginEditing()
            textStorage.setAttributedString(NSAttributedString())
            textStorage.endEditing()
        }
        updateTranscriptSurfaceVisibility()
    }

    private func loadSpeakingTextIfNeeded(_ text: String) {
        guard loadedSpeakingText != text else { return }
        let baseAttrs = Self.speakingBaseAttributes(snapshot: lastThemeSnapshot)
        if let textStorage = speakingTextView.textStorage {
            textStorage.beginEditing()
            textStorage.setAttributedString(NSAttributedString(string: text, attributes: baseAttrs))
            textStorage.endEditing()
        }
        loadedSpeakingText = text
        lastHighlightedRange = nil
        speakingTextLoadCountForTesting += 1
        speakingScrollView.contentView.scroll(to: .zero)
        speakingScrollView.reflectScrolledClipView(speakingScrollView.contentView)
    }

    private func applySpeakingHighlight(progress: SpeechSynthesisProgress) {
        guard let textStorage = speakingTextView.textStorage else { return }
        let nsLength = textStorage.length
        let newRange = Self.validHighlightRange(progress.nsRange, length: nsLength)

        if lastHighlightedRange != newRange {
            let baseAttrs = Self.speakingBaseAttributes(snapshot: lastThemeSnapshot)
            let highlightAttrs = Self.speakingHighlightAttributes(snapshot: lastThemeSnapshot)

            textStorage.beginEditing()
            if let previous = lastHighlightedRange,
               let validPrevious = Self.validHighlightRange(previous, length: nsLength) {
                textStorage.setAttributes(baseAttrs, range: validPrevious)
            }
            if let newRange {
                textStorage.addAttributes(highlightAttrs, range: newRange)
            }
            textStorage.endEditing()

            lastHighlightedRange = newRange
        }

        if let newRange {
            scrollSpeakingRangeIntoViewIfNeeded(newRange)
        }
    }

    private func refreshSpeakingAttributes(for snapshot: ThemeSnapshot) {
        guard isSpeakingMode,
              let textStorage = speakingTextView.textStorage,
              textStorage.length > 0 else {
            return
        }
        let fullRange = NSRange(location: 0, length: textStorage.length)
        let baseAttrs = Self.speakingBaseAttributes(snapshot: snapshot)
        textStorage.beginEditing()
        textStorage.setAttributes(baseAttrs, range: fullRange)
        if let highlighted = lastHighlightedRange,
           let validRange = Self.validHighlightRange(highlighted, length: textStorage.length) {
            let highlightAttrs = Self.speakingHighlightAttributes(snapshot: snapshot)
            textStorage.addAttributes(highlightAttrs, range: validRange)
        }
        textStorage.endEditing()
    }

    private func scrollSpeakingRangeIntoViewIfNeeded(_ range: NSRange) {
        guard !isCompactMode,
              let layoutManager = speakingTextView.layoutManager,
              let textContainer = speakingTextView.textContainer else {
            return
        }

        contentView?.layoutSubtreeIfNeeded()

        let containerWidth = speakingScrollView.contentSize.width
        if containerWidth > 0, abs(speakingTextView.frame.width - containerWidth) > 0.5 {
            speakingTextView.setFrameSize(NSSize(width: containerWidth, height: speakingTextView.frame.height))
            textContainer.containerSize = NSSize(width: containerWidth, height: .greatestFiniteMagnitude)
        }

        layoutManager.ensureLayout(for: textContainer)
        let glyphRange = layoutManager.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
        guard glyphRange.length > 0 else { return }

        let usedRect = layoutManager.usedRect(for: textContainer)
        let requiredHeight = max(
            speakingScrollView.contentSize.height,
            ceil(usedRect.height + speakingTextView.textContainerInset.height * 2)
        )
        if speakingTextView.frame.height < requiredHeight {
            speakingTextView.setFrameSize(NSSize(width: speakingTextView.frame.width, height: requiredHeight))
        }

        var targetRect = layoutManager.boundingRect(forGlyphRange: glyphRange, in: textContainer)
        targetRect.origin.x += speakingTextView.textContainerOrigin.x
        targetRect.origin.y += speakingTextView.textContainerOrigin.y

        let visibleRect = speakingScrollView.documentVisibleRect
        guard visibleRect.height > 0 else { return }

        if visibleRect.contains(targetRect) {
            return
        }

        let maxOriginY = max(0, speakingTextView.bounds.height - visibleRect.height)
        let centeredY = targetRect.midY - (visibleRect.height / 2)
        let clampedY = min(max(0, centeredY), maxOriginY)
        let newOrigin = NSPoint(x: 0, y: clampedY)

        if DevTypeAccessibility.reduceMotion {
            speakingScrollView.contentView.scroll(to: newOrigin)
            speakingScrollView.reflectScrolledClipView(speakingScrollView.contentView)
        } else {
            NSAnimationContext.runAnimationGroup({ context in
                context.duration = 0.18
                context.allowsImplicitAnimation = true
                context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                self.speakingScrollView.contentView.animator().setBoundsOrigin(newOrigin)
            }, completionHandler: { [weak self] in
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.speakingScrollView.reflectScrolledClipView(self.speakingScrollView.contentView)
                }
            })
        }
    }

    private static func validHighlightRange(_ range: NSRange, length: Int) -> NSRange? {
        guard range.length > 0, range.location >= 0, range.location + range.length <= length else {
            return nil
        }
        return range
    }

    private static func speakingBaseAttributes(
        snapshot: ThemeSnapshot = ThemeEngine.currentSnapshot
    ) -> [NSAttributedString.Key: Any] {
        VoiceOverlayAccessibilityCoordinator.speakingBaseAttributes(snapshot: snapshot)
    }

    static func speakingHighlightAttributes(
        snapshot: ThemeSnapshot = ThemeEngine.currentSnapshot
    ) -> [NSAttributedString.Key: Any] {
        VoiceOverlayAccessibilityCoordinator.speakingHighlightAttributes(snapshot: snapshot)
    }

    // MARK: - ThemeReactive

    func applyTheme(_ snapshot: ThemeSnapshot) {
        let textScaleChanged = abs(snapshot.textScale - lastThemeSnapshot.textScale) > 0.0001
        lastThemeSnapshot = snapshot
        let metrics = currentLayoutMetrics(for: snapshot)
        layoutMetrics = metrics
        speakingTextView.textContainer?.containerSize = NSSize(
            width: metrics.hudSpeakingTextContainerWidth,
            height: CGFloat.greatestFiniteMagnitude
        )
        if textScaleChanged {
            hudStreamingMemory = nil
            pendingTargetSize = nil
            contentView?.needsLayout = true
            if isVisible {
                let activeText = (isCompactMode && !isShowingErrorMessage)
                    ? ""
                    : (isSpeakingMode ? canonicalTranscript : transcriptLabel.stringValue)
                scheduleSize(forText: activeText)
            }
        }
        if isSpeakingMode {
            refreshSpeakingAttributes(for: snapshot)
        }
    }

    private func updateAccessibility(status: String, transcript: String) {
        setAccessibilityLabel(status)
        setAccessibilityValue(transcript)
        // updateState clears the transcript label's and cell's overrides first; a nil override on
        // the NSTextFieldCell reads back as nil rather than the visible text, so publish the text
        // this state presents (placeholder, message or canonical transcript) on both.
        accessibilityCoordinator.setTranscriptAccessibilityOverride(transcript, on: transcriptLabel)
    }

    private func postAnnouncement(
        _ message: String,
        priority: NSAccessibilityPriorityLevel,
        allowDuringVoiceCapture: Bool = false,
        allowDuringSpeechPlayback: Bool = false
    ) {
        announcer(message, priority, allowDuringVoiceCapture, allowDuringSpeechPlayback)
    }

    private func announceIfChanged(
        _ token: AnnouncedState,
        message: String,
        priority: NSAccessibilityPriorityLevel,
        allowDuringVoiceCapture: Bool = false,
        allowDuringSpeechPlayback: Bool = false
    ) {
        guard lastAnnouncedState != token else { return }
        lastAnnouncedState = token
        postAnnouncement(
            message,
            priority: priority,
            allowDuringVoiceCapture: allowDuringVoiceCapture,
            allowDuringSpeechPlayback: allowDuringSpeechPlayback
        )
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

    private func currentLayoutMetrics(for snapshot: ThemeSnapshot? = nil) -> VoiceOverlayLayoutMetrics {
        let activeSnapshot = snapshot ?? lastThemeSnapshot
        let visibleSize = (screen ?? screenForPlacement())?.visibleFrame.size
        return VoiceOverlayLayoutMetrics(
            textScale: activeSnapshot.textScale,
            visibleScreenSize: visibleSize
        )
    }

    private func measuredSize(forText text: String) -> CGSize {
        let metrics = currentLayoutMetrics()
        layoutMetrics = metrics
        let baseSize = LiquidBlobGeometry.streamingHUDSize(
            forText: text,
            font: lastThemeSnapshot.font(for: .subheadline, weight: .regular),
            chromeHeight: metrics.hudChromeHeight,
            base: metrics.hudBaseSize,
            maximum: metrics.hudMaxSize,
            memory: &hudStreamingMemory
        ).size
        let headerFit = headerStack.fittingSize
        let requiredWidth = min(
            metrics.hudMaxSize.width,
            ceil(headerFit.width) + VoiceOverlayLayoutMetrics.defaultHUDHorizontalContentInset
        )
        let requiredHeight = min(
            metrics.hudMaxSize.height,
            ceil(headerFit.height) + 20
        )
        return CGSize(
            width: max(baseSize.width, requiredWidth),
            height: max(baseSize.height, requiredHeight)
        )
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
        scheduledResizeCountForTesting += 1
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
        if isSpeakingMode, let range = lastHighlightedRange {
            scrollSpeakingRangeIntoViewIfNeeded(range)
        }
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

    private func showOnScreen(animate: Bool) {
        blobContainer.setAnimationEnabled(animate)
        fluidWaveView.setAnimationEnabled(animate)

        if !isVisible {
            let size = pendingTargetSize ?? currentLayoutMetrics().hudBaseSize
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
            guard self.dismissGeneration == generation,
                  self.accessibilityCoordinator.shouldScheduleAutoDismiss(
                      isPinned: self.isPinned,
                      isVisible: self.isVisible,
                      isHUDKeyWindow: self.isKeyWindow,
                      isPopoverShown: self.recoveryPopoverController?.isShown == true
                  ) else { return }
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
                guard self.dismissGeneration == generation,
                      self.accessibilityCoordinator.shouldScheduleAutoDismiss(
                          isPinned: self.isPinned,
                          isVisible: self.isVisible,
                          isHUDKeyWindow: self.isKeyWindow,
                          isPopoverShown: self.recoveryPopoverController?.isShown == true
                      ) else {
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
        shouldAnimateVisualizers = false
        updateAudioLevel(0)
        blobContainer.setAnimationEnabled(false)
        fluidWaveView.setAnimationEnabled(false)
    }

    public func hide() {
        closeRecoveryPopover()
        DevTypeAccessibility.isVoiceCaptureActive = false
        DevTypeAccessibility.setSpeechPlaybackActive(false, source: Self.accessibilityPlaybackSource)
        lastAnnouncedState = nil
        accessibilityCoordinator.hudDidDismiss()
        isTerminalState = false
        cancelAutoDismiss()
        terminalDismissDelay = nil
        activeAction = nil
        recoverBtn.isHidden = true
        isSpeakingMode = false
        isSpeechPaused = false
        shouldAnimateVisualizers = false
        isShowingErrorMessage = false
        pauseBtn.isHidden = true
        clearSpeakingPresentation()
        canonicalTranscript = ""
        copyBtn.isEnabled = false
        transcriptLabel.stringValue = ""
        accessibilityCoordinator.clearTranscriptAccessibilityOverride(on: transcriptLabel)
        applyModePresentation(isCaptureActive: false, showEscHint: false)
        updateKeyViewLoop()
        stopTimer()
        pauseAnimation()
        focusController.performDismissal {
            orderOut(nil)
        }
    }

    // MARK: - Internal test hooks

    var modeBadgeViewForTesting: NSView { modeBadgeView }
    var lockButtonForTesting: NSButton { lockBtn }
    var escHintBadgeForTesting: NSView { escHintBadge }
    var pauseButtonForTesting: NSButton { pauseBtn }
    var cancelButtonForTesting: NSButton { cancelBtn }
    var pinButtonForTesting: NSButton { pinBtn }
    var compactButtonForTesting: NSButton { compactBtn }
    var copyButtonForTesting: NSButton { copyBtn }
    var recoverButtonForTesting: NSButton { recoverBtn }
    var fluidWaveViewForTesting: NSView { fluidWaveView }
    var transcriptLabelForTesting: NSTextField { transcriptLabel }
    var speakingScrollViewForTesting: NSScrollView { speakingScrollView }
    var speakingTextViewForTesting: NSTextView { speakingTextView }
    var voiceNameLabelForTesting: NSTextField { voiceNameLabel }
    var stateLabelForTesting: NSTextField { stateLabel }
    var currentModelNameForTesting: String { currentModelName }
    var keyViewLoopCoordinatorForTesting: KeyViewLoopCoordinator { keyViewLoopCoordinator }
    var priorFrontmostApplicationForTesting: NSRunningApplication? { focusController.priorFrontmostApplication }
    var hasScheduledAutoDismissForTesting: Bool { dismissWorkItem != nil }
    var accessibilityCoordinatorForTesting: VoiceOverlayAccessibilityCoordinator { accessibilityCoordinator }
    var layoutMetricsForTesting: VoiceOverlayLayoutMetrics { layoutMetrics }
    var hasStreamingMemoryForTesting: Bool { hudStreamingMemory != nil }
    var shouldAnimateVisualizersForTesting: Bool { shouldAnimateVisualizers }
    var isBlobAnimationEnabledForTesting: Bool { blobContainer.isAnimationEnabledForTesting }
    var hasActiveBlobDisplayLinkForTesting: Bool { blobContainer.hasActiveDisplayLinkForTesting }
    var isWaveAnimationEnabledForTesting: Bool { fluidWaveView.isAnimationEnabledForTesting }
    var hasActiveWaveDisplayLinkForTesting: Bool { fluidWaveView.hasActiveDisplayLinkForTesting }
}

/// Read-only, non-focusable text view used to render auto-scrolling spoken passages inside `VoiceHUDPanel`.
private final class NonFocusableSpeakingTextView: NSTextView {
    override var acceptsFirstResponder: Bool { false }
}

/// Compact amber pill button rendered inside the Voice HUD header for Recover / Details triggers.
final class HUDActionPillButton: NSButton, ThemeReactive {
    var isShowingFocusRing: Bool { dtIsShowingFocusRing }
    private var lastSnapshot: ThemeSnapshot = ThemeEngine.shared.snapshot

    var activeBorderWidth: CGFloat {
        lastSnapshot.increaseContrast ? lastSnapshot.borderWidth : 0.8
    }

    init(title: String, target: AnyObject?, action: Selector) {
        super.init(frame: .zero)
        self.title = title
        self.target = target
        self.action = action
        isBordered = false
        wantsLayer = true
        focusRingType = .none
        translatesAutoresizingMaskIntoConstraints = false
        setAccessibilityRole(.button)
        setAccessibilityLabel(title)
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
        ThemeEngine.shared.register(self)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func applyTheme(_ snapshot: ThemeSnapshot) {
        lastSnapshot = snapshot
        font = snapshot.font(for: .micro, weight: .semibold)
        invalidateIntrinsicContentSize()
        refreshAppearance()
    }

    override var title: String {
        didSet {
            setAccessibilityLabel(title)
            invalidateIntrinsicContentSize()
            needsDisplay = true
        }
    }

    override var intrinsicContentSize: NSSize {
        let resolvedFont = font ?? lastSnapshot.font(for: .micro, weight: .semibold)
        let labelSize = (title as NSString).size(withAttributes: [.font: resolvedFont])
        let height = max(18, ceil(labelSize.height) + 5)
        return NSSize(width: ceil(labelSize.width) + lastSnapshot.scaled(16), height: height)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        dtAttachFocusRing()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshAppearance()
    }

    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        if accepted {
            dtFocusRingDidBecomeFirstResponder()
        }
        return accepted
    }

    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned {
            dtFocusRingDidResignFirstResponder()
        }
        return resigned
    }

    override func draw(_ dirtyRect: NSRect) {
        let lineWidth = activeBorderWidth
        let inset = lineWidth / 2
        let rect = bounds.insetBy(dx: inset, dy: inset)
        let radius = rect.height / 2
        let path = NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)
        let fillAlpha: CGFloat = isHighlighted ? 0.30 : 0.18
        let strokeAlpha: CGFloat = lastSnapshot.increaseContrast ? 0.85 : 0.45
        DevTypeTheme.statusOrange.withAlphaComponent(fillAlpha).setFill()
        path.fill()
        DevTypeTheme.statusOrange.withAlphaComponent(strokeAlpha).setStroke()
        path.lineWidth = lineWidth
        path.stroke()
        DevTypeTheme.drawFocusRing(for: self, cornerRadius: radius)

        let attrs: [NSAttributedString.Key: Any] = [
            .font: font ?? lastSnapshot.font(for: .micro, weight: .semibold),
            .foregroundColor: DevTypeTheme.statusOrange
        ]
        let size = (title as NSString).size(withAttributes: attrs)
        let textRect = NSRect(
            x: (bounds.width - size.width) / 2,
            y: (bounds.height - size.height) / 2,
            width: size.width,
            height: size.height
        )
        (title as NSString).draw(in: textRect, withAttributes: attrs)
    }

    private func refreshAppearance() {
        needsDisplay = true
    }
}

// MARK: - Transparent Liquid Glass Blob HUD View

/// Organic Liquid Glass (macOS 26+) or material fallback, masked to an inset blob path.
final class LiquidGlassBlobHUDView: NSView, ThemeReactive {
    /// Host for HUD chrome — lives inside the `AdaptivePanelContainer.contentView`.
    var contentHost: NSView { surfaceContainer.contentView }

    var isUsingLiquidGlass: Bool { surfaceContainer.isUsingLiquidGlass }
    var usesVisualEffectBackdrop: Bool { surfaceContainer.usesVisualEffectBackdrop }
    var hasVisualEffectMask: Bool { surfaceContainer.hasVisualEffectMask }
    var isAnimationEnabledForTesting: Bool { animationEnabled }
    var hasActiveDisplayLinkForTesting: Bool { displayLink != nil }
    private(set) var maskRasterizationCount = 0

    private static let maskThrottleInterval: CFTimeInterval = 0.05

    private let surfaceContainer: AdaptivePanelContainer
    private let nowProvider: () -> CFTimeInterval
    private let rimLayer = CAShapeLayer()
    private var displayLink: CADisplayLink?
    private var phase: Double = 0.0
    private var currentAudioLevel: Float = 0.0
    private var smoothedAudioLevel: Float = 0.06
    private var animationEnabled = false
    private var glowActive = true
    private var lastMaskSize: CGSize?
    private var lastMaskRasterizedAt: CFTimeInterval?
    /// Audio level the installed mask was rasterized at; nil when no mask is cached.
    private var lastMaskLevel: CGFloat?

    override convenience init(frame frameRect: NSRect) {
        self.init(frame: frameRect, prefersLiquidGlass: true, nowProvider: CACurrentMediaTime)
    }

    init(
        frame frameRect: NSRect,
        prefersLiquidGlass: Bool,
        nowProvider: @escaping () -> CFTimeInterval = CACurrentMediaTime
    ) {
        self.nowProvider = nowProvider
        self.surfaceContainer = AdaptivePanelContainer(
            usesPillCornerRadius: true,
            material: .hudWindow,
            blendingMode: .behindWindow,
            prefersLiquidGlass: prefersLiquidGlass,
            glassTintProvider: { DevTypeTheme.accent.withAlphaComponent(0.09) },
            borderColorProvider: { _ in nil }
        )
        super.init(frame: frameRect)
        wantsLayer = true
        surfaceContainer.translatesAutoresizingMaskIntoConstraints = false
        addSubview(surfaceContainer)
        NSLayoutConstraint.activate([
            surfaceContainer.leadingAnchor.constraint(equalTo: leadingAnchor),
            surfaceContainer.trailingAnchor.constraint(equalTo: trailingAnchor),
            surfaceContainer.topAnchor.constraint(equalTo: topAnchor),
            surfaceContainer.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])
        rimLayer.fillColor = nil
        layer?.addSublayer(rimLayer)
        applyTheme(ThemeEngine.shared.snapshot)
        ThemeEngine.shared.register(self, applyImmediately: false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        displayLink?.invalidate()
    }

    func applyTheme(_ snapshot: ThemeSnapshot) {
        rimLayer.isHidden = isUsingLiquidGlass && !snapshot.increaseContrast
        rimLayer.lineWidth = snapshot.increaseContrast ? 1.5 : 0.7
        dtPerformWithEffectiveAppearance {
            rimLayer.strokeColor = DevTypeTheme.accent.withAlphaComponent(
                snapshot.increaseContrast ? 0.55 : 0.30
            ).cgColor
        }
        if snapshot.reduceMotion {
            stopDisplayLink()
        } else if animationEnabled {
            startDisplayLinkIfNeeded()
        }
        resetMaskCache()
        updateBlobPath()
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
            surfaceContainer.updateGlassTint { DevTypeTheme.accent.withAlphaComponent(tintAlpha) }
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
        // The animation advances a fixed phase per frame: cap at 60 Hz so ProMotion displays
        // neither run it at double speed nor redraw twice as often.
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    private func stopDisplayLink() {
        displayLink?.invalidate()
        displayLink = nil
    }

    @objc private func displayLinkFired(_ link: CADisplayLink) {
        stepAnimationTick()
    }

    func stepAnimationTick() {
        guard animationEnabled, !DevTypeAccessibility.reduceMotion else { return }
        let idleFloor: Float = glowActive ? 0.04 : 0
        let target = max(idleFloor, currentAudioLevel)
        smoothedAudioLevel = smoothedAudioLevel * 0.82 + target * 0.18
        phase += 0.045
        updateBlobPath()
    }

    override func layout() {
        super.layout()
        updateBlobPath()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyTheme(ThemeEngine.shared.snapshot)
    }

    private func resetMaskCache() {
        lastMaskSize = nil
        lastMaskRasterizedAt = nil
        lastMaskLevel = nil
    }

    /// Whether the installed visual-effect mask can stay. A zero level reuses it only when it
    /// was itself rasterized at zero: when the level falls to 0 (Reduce Motion, glow off) inside
    /// the throttle window, the last wobbly mask must be replaced once by the still one.
    static func canReuseMask(
        hasValidMask: Bool,
        level: CGFloat,
        lastMaskLevel: CGFloat?,
        now: CFTimeInterval,
        lastRasterizedAt: CFTimeInterval?,
        throttleInterval: CFTimeInterval = maskThrottleInterval
    ) -> Bool {
        guard hasValidMask else { return false }
        if level == 0 {
            return lastMaskLevel == 0
        }
        if let lastRasterizedAt, now - lastRasterizedAt < throttleInterval {
            return true
        }
        return false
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

        updateVisualEffectMaskIfNeeded(path: path, level: level)

        if rimLayer.superlayer != nil {
            rimLayer.path = path
            rimLayer.frame = bounds
        }
    }

    private func updateVisualEffectMaskIfNeeded(path: CGPath, level: CGFloat) {
        guard surfaceContainer.usesVisualEffectBackdrop else {
            resetMaskCache()
            return
        }

        let now = nowProvider()
        let size = bounds.size
        let hasValidMask = surfaceContainer.hasVisualEffectMask && lastMaskSize == size
        if Self.canReuseMask(
            hasValidMask: hasValidMask,
            level: level,
            lastMaskLevel: lastMaskLevel,
            now: now,
            lastRasterizedAt: lastMaskRasterizedAt
        ) {
            return
        }

        surfaceContainer.setVisualEffectMaskImage(
            LiquidBlobGeometry.maskImage(path: path, size: size)
        )
        lastMaskSize = size
        lastMaskRasterizedAt = now
        lastMaskLevel = level
        maskRasterizationCount += 1
    }
}

// MARK: - Fluid Harmonic Wave Visualizer View

/// Compact harmonic metering. Original drawing — Apple does not ship Siri waveform assets.
final class FluidWaveVisualizerView: NSView, ThemeReactive {
    private var currentAudioLevel: Float = 0.0
    private var smoothedLevel: Float = 0.04
    private var phase: Double = 0.0
    private var displayLink: CADisplayLink?
    private var animationEnabled = false

    var isAnimationEnabledForTesting: Bool { animationEnabled }
    var hasActiveDisplayLinkForTesting: Bool { displayLink != nil }

    var tintColor: NSColor = DevTypeTheme.textSecondary {
        didSet { needsDisplay = true }
    }

    var isTranscribing = false {
        didSet { needsDisplay = true }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        dtSetAccessibilityElement(false)
        ThemeEngine.shared.register(self, applyImmediately: false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        displayLink?.invalidate()
    }

    func applyTheme(_ snapshot: ThemeSnapshot) {
        if snapshot.reduceMotion {
            stopDisplayLink()
        } else if animationEnabled {
            startDisplayLinkIfNeeded()
        }
        needsDisplay = true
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
        // The animation advances a fixed phase per frame: cap at 60 Hz so ProMotion displays
        // neither run it at double speed nor redraw twice as often.
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)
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
