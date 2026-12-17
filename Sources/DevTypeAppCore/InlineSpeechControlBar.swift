import AppKit
import ExpanderEngine

/// Maps spoken UTF-16 word ranges onto temporary `NSLayoutManager` attributes inside a
/// read-only preview `NSTextView` without mutating `textStorage` or undo history.
@MainActor
final class SpokenWordRangeHighlighter {
    private weak var textView: NSTextView?
    private(set) var highlightedRange: NSRange?

    init(textView: NSTextView? = nil) {
        self.textView = textView
    }

    func attach(to textView: NSTextView?) {
        if self.textView !== textView {
            clear()
            self.textView = textView
        }
    }

    /// Resolves a spoken UTF-16 `SpeechSynthesisProgress` range to a valid UTF-16 `NSRange`
    /// in `displayedText`. Returns `nil` when `progress.utf16Length == 0` or no valid range maps.
    static func resolvedHighlightRange(
        for progress: SpeechSynthesisProgress,
        spokenText: String,
        displayedText: String
    ) -> NSRange? {
        let displayedNS = displayedText as NSString
        let displayedLength = displayedNS.length
        guard displayedLength > 0, progress.utf16Length > 0 else { return nil }

        if displayedText == spokenText {
            return clampedRange(progress.nsRange, length: displayedLength)
        }

        let spokenNS = spokenText as NSString
        guard let validSpokenRange = clampedRange(progress.nsRange, length: spokenNS.length) else {
            return nil
        }
        let token = spokenNS.substring(with: validSpokenRange)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty else { return nil }

        let proportionalOrigin = spokenNS.length > 0
            ? Int(Double(validSpokenRange.location) / Double(spokenNS.length) * Double(displayedLength))
            : 0
        let windowRadius = 160
        let searchStart = max(0, proportionalOrigin - windowRadius)
        let searchEnd = min(displayedLength, proportionalOrigin + validSpokenRange.length + windowRadius)
        let searchRange = NSRange(location: searchStart, length: max(0, searchEnd - searchStart))

        if searchRange.length > 0 {
            let localMatch = displayedNS.range(
                of: token,
                options: [.caseInsensitive],
                range: searchRange
            )
            if localMatch.location != NSNotFound, localMatch.length > 0 {
                return localMatch
            }
        }

        let fallback = displayedNS.range(of: token, options: [.caseInsensitive])
        if fallback.location != NSNotFound, fallback.length > 0 {
            return fallback
        }
        return nil
    }

    static func clampedRange(_ range: NSRange, length: Int) -> NSRange? {
        guard length > 0,
              range.location != NSNotFound,
              range.location >= 0,
              range.location < length,
              range.length > 0 else {
            return nil
        }
        let maxLength = length - range.location
        let clampedLength = min(range.length, maxLength)
        guard clampedLength > 0 else { return nil }
        return NSRange(location: range.location, length: clampedLength)
    }

    static func highlightAttributes() -> [NSAttributedString.Key: Any] {
        let backgroundAlpha: CGFloat = DevTypeAccessibility.increaseContrast ? 0.34 : 0.24
        return [
            .backgroundColor: DevTypeTheme.accent.withAlphaComponent(backgroundAlpha),
            .foregroundColor: DevTypeTheme.accentBright
        ]
    }

    /// Applies temporary highlight attributes for `progress` in the attached `NSTextView`.
    @discardableResult
    func apply(progress: SpeechSynthesisProgress, spokenText: String) -> NSRange? {
        guard let textView, let layoutManager = textView.layoutManager else {
            highlightedRange = nil
            return nil
        }
        let displayedText = textView.string
        let newRange = Self.resolvedHighlightRange(
            for: progress,
            spokenText: spokenText,
            displayedText: displayedText
        )

        if highlightedRange == newRange {
            return newRange
        }

        removeTemporaryAttributes(in: layoutManager, totalLength: (displayedText as NSString).length)

        if let newRange {
            layoutManager.addTemporaryAttributes(Self.highlightAttributes(), forCharacterRange: newRange)
            highlightedRange = newRange
            textView.scrollRangeToVisible(newRange)
        } else {
            highlightedRange = nil
        }
        return newRange
    }

    /// Removes any temporary highlight attributes from the attached `NSTextView`.
    func clear() {
        guard let textView, let layoutManager = textView.layoutManager else {
            highlightedRange = nil
            return
        }
        let totalLength = (textView.string as NSString).length
        removeTemporaryAttributes(in: layoutManager, totalLength: totalLength)
        highlightedRange = nil
    }

    private func removeTemporaryAttributes(in layoutManager: NSLayoutManager, totalLength: Int) {
        guard totalLength > 0 else { return }
        if let previous = highlightedRange,
           let validPrevious = Self.clampedRange(previous, length: totalLength) {
            layoutManager.removeTemporaryAttribute(.backgroundColor, forCharacterRange: validPrevious)
            layoutManager.removeTemporaryAttribute(.foregroundColor, forCharacterRange: validPrevious)
        }
    }
}

private final class InlineBarHUDRegistration: @unchecked Sendable {
    private let token: UUID
    private weak var controller: VoiceSpeechController?

    init(controller: VoiceSpeechController) {
        self.controller = controller
        self.token = controller.registerVisibleInlineBar()
    }

    deinit {
        controller?.unregisterVisibleInlineBar(token)
    }
}

/// Reusable inline transport bar for on-device speech playback with Play/Pause, Stop,
/// a compact progress track, and a localized status label.
@MainActor
final class InlineSpeechControlBar: NSView, ThemeReactive {
    private static let buttonBaseSize: CGFloat = 24
    private static let progressTrackHeight: CGFloat = 4
    static let defaultErrorAutoClearDuration: TimeInterval = 5.0

    var onPlay: (() -> Void)?
    var onTogglePause: (() -> Void)?
    var onStop: (() -> Void)?
    var errorAutoClearDuration: TimeInterval = defaultErrorAutoClearDuration

    private let compact: Bool
    let loc: LocalizationManager
    private weak var speechController: VoiceSpeechController?
    private var hudRegistration: InlineBarHUDRegistration?

    private let containerCard: ThemedSurfaceView
    let playPauseButton: ThemedButton
    let stopButton: ThemedButton
    private let progressTrackView: ThemedSurfaceView
    private let progressFillView: ThemedSurfaceView
    let statusLabel: NSTextField

    private var playPauseWidthConstraint: NSLayoutConstraint?
    private var playPauseHeightConstraint: NSLayoutConstraint?
    private var stopWidthConstraint: NSLayoutConstraint?
    private var stopHeightConstraint: NSLayoutConstraint?
    private var progressFillWidthConstraint: NSLayoutConstraint?

    private(set) var playbackState: SpeechPlaybackState = .idle
    private var lastProgress: SpeechSynthesisProgress?
    private(set) var progressFraction: Double = 0
    private(set) var isPlaybackEnabled = true
    private(set) var errorMessage: String?
    private var errorClearWorkItem: DispatchWorkItem?
    private var errorPresentationGeneration: UInt64 = 0

    var isShowingError: Bool { errorMessage != nil }

    override var isHidden: Bool {
        didSet {
            if oldValue != isHidden {
                syncHUDVisibilitySuppression()
            }
        }
    }

    var keyLoopControls: [NSView] {
        guard !isHidden else { return [] }
        var views: [NSView] = []
        if playPauseButton.isEnabled {
            views.append(playPauseButton)
        }
        if stopButton.isEnabled {
            views.append(stopButton)
        }
        return views
    }

    init(
        compact: Bool = false,
        loc: LocalizationManager = .shared,
        speechController: VoiceSpeechController = .shared
    ) {
        self.compact = compact
        self.loc = loc
        self.speechController = speechController

        self.containerCard = ThemedSurfaceView(
            background: { DevTypeTheme.subtleControlFill },
            border: { DevTypeTheme.hairline },
            borderWidth: 1,
            cornerRadius: 9
        )
        self.playPauseButton = ThemedButton(
            background: { DevTypeTheme.accent.withAlphaComponent(0.16) },
            border: { DevTypeTheme.accent.withAlphaComponent(0.40) },
            borderWidth: 1,
            cornerRadius: 6
        )
        self.stopButton = ThemedButton(
            background: { DevTypeTheme.subtleControlFill },
            border: { DevTypeTheme.subtleControlBorder },
            borderWidth: 1,
            cornerRadius: 6
        )
        self.progressTrackView = ThemedSurfaceView(
            background: { DevTypeTheme.editorWellBackground },
            border: { DevTypeTheme.hairline },
            borderWidth: 0.5,
            cornerRadius: 2
        )
        self.progressFillView = ThemedSurfaceView(
            background: { DevTypeTheme.accent },
            cornerRadius: 2
        )
        self.statusLabel = DevTypeTheme.makeLabel(
            loc.s("voice.inline.status.ready"),
            style: .caption2,
            weight: .medium,
            color: DevTypeTheme.textSecondary
        )

        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        setupUI()
        ThemeEngine.shared.register(self, applyImmediately: false)
        applyTheme(ThemeEngine.shared.snapshot)
        update(state: .idle, progress: nil, isEnabled: true)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if let oldWindow = window {
            stopObservingWindowVisibility(oldWindow)
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let window {
            observeWindowVisibility(window)
        }
        syncHUDVisibilitySuppression()
    }

    override func viewDidHide() {
        super.viewDidHide()
        syncHUDVisibilitySuppression()
    }

    override func viewDidUnhide() {
        super.viewDidUnhide()
        syncHUDVisibilitySuppression()
    }

    override func layout() {
        super.layout()
        updateProgressFillWidth()
    }

    func update(
        state: SpeechPlaybackState,
        progress: SpeechSynthesisProgress?,
        isEnabled: Bool
    ) {
        cancelErrorAutoClear()
        errorMessage = nil
        playbackState = state
        isPlaybackEnabled = isEnabled
        lastProgress = state.isActive ? progress : nil
        progressFraction = state.isActive ? min(max(0, progress?.fractionCompleted ?? 0), 1) : 0
        applyPresentation()
    }

    func showError(message: String, isEnabled: Bool = true) {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            reset(isEnabled: isEnabled)
            return
        }
        cancelErrorAutoClear()
        playbackState = .idle
        lastProgress = nil
        progressFraction = 0
        isPlaybackEnabled = isEnabled
        errorMessage = trimmed
        applyPresentation()
        scheduleErrorAutoClear()
    }

    func clearError() {
        cancelErrorAutoClear()
        guard errorMessage != nil else { return }
        errorMessage = nil
        applyPresentation()
    }

    func reset(isEnabled: Bool = true) {
        update(state: .idle, progress: nil, isEnabled: isEnabled)
    }

    func applyTheme(_ snapshot: ThemeSnapshot) {
        let buttonSide = snapshot.scaled(Self.buttonBaseSize)
        playPauseWidthConstraint?.constant = buttonSide
        playPauseHeightConstraint?.constant = buttonSide
        stopWidthConstraint?.constant = buttonSide
        stopHeightConstraint?.constant = buttonSide
        applyPresentation()
    }

    private func applyPresentation() {
        let state = playbackState
        let isEnabled = isPlaybackEnabled
        let activeError = errorMessage

        playPauseButton.isEnabled = isEnabled || state.isActive
        stopButton.isEnabled = state.isActive
        stopButton.alphaValue = state.isActive ? 1.0 : 0.45

        let playSymbol: String
        let playLabel: String
        let statusKey: String
        switch state {
        case .idle:
            playSymbol = "play.fill"
            playLabel = loc.s("voice.inline.play")
            statusKey = "voice.inline.status.ready"
        case .speaking:
            playSymbol = "pause.fill"
            playLabel = loc.s("voice.inline.pause")
            statusKey = "voice.inline.status.speaking"
        case .paused:
            playSymbol = "play.fill"
            playLabel = loc.s("voice.inline.resume")
            statusKey = "voice.inline.status.paused"
        }

        let iconColor: NSColor = state.isActive ? .white : DevTypeTheme.accent
        playPauseButton.image = DevTypeTheme.tintedSymbol(
            playSymbol,
            size: 11,
            weight: .semibold,
            color: iconColor
        )
        playPauseButton.backgroundColorProvider = state.isActive
            ? { DevTypeTheme.accent }
            : { DevTypeTheme.accent.withAlphaComponent(0.14) }
        playPauseButton.borderColorProvider = state.isActive
            ? { DevTypeTheme.accent }
            : { DevTypeTheme.accent.withAlphaComponent(0.36) }
        playPauseButton.toolTip = playLabel
        playPauseButton.setAccessibilityLabel(playLabel)

        let stopLabel = loc.s("voice.inline.stop")
        stopButton.image = DevTypeTheme.tintedSymbol(
            "stop.fill",
            size: 10,
            weight: .semibold,
            color: state.isActive ? DevTypeTheme.textPrimary : DevTypeTheme.textTertiary
        )
        stopButton.toolTip = stopLabel
        stopButton.setAccessibilityLabel(stopLabel)

        if let activeError {
            containerCard.backgroundColorProvider = { DevTypeTheme.statusOrange.withAlphaComponent(0.10) }
            containerCard.borderColorProvider = { DevTypeTheme.statusOrange.withAlphaComponent(0.35) }
            progressTrackView.isHidden = true
            statusLabel.stringValue = activeError
            statusLabel.textColor = DevTypeTheme.statusOrange
            statusLabel.toolTip = activeError
            statusLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
            statusLabel.isHidden = false
        } else {
            containerCard.backgroundColorProvider = { DevTypeTheme.subtleControlFill }
            containerCard.borderColorProvider = { DevTypeTheme.hairline }
            progressTrackView.isHidden = false
            statusLabel.stringValue = loc.s(statusKey)
            statusLabel.textColor = state.isActive ? DevTypeTheme.textPrimary : DevTypeTheme.textSecondary
            statusLabel.toolTip = nil
            statusLabel.setContentHuggingPriority(.required, for: .horizontal)
            statusLabel.isHidden = compact
        }

        let percent = Int((progressFraction * 100).rounded())
        progressTrackView.setAccessibilityValue("\(percent)%")

        updateProgressFillWidth()
    }

    private func cancelErrorAutoClear() {
        errorPresentationGeneration &+= 1
        errorClearWorkItem?.cancel()
        errorClearWorkItem = nil
    }

    private func scheduleErrorAutoClear() {
        let delay = errorAutoClearDuration
        guard delay > 0 else { return }
        let generation = errorPresentationGeneration
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.errorPresentationGeneration == generation else { return }
            self.errorClearWorkItem = nil
            self.clearError()
        }
        errorClearWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func setupUI() {
        containerCard.translatesAutoresizingMaskIntoConstraints = false
        addSubview(containerCard)

        playPauseButton.translatesAutoresizingMaskIntoConstraints = false
        playPauseButton.title = ""
        playPauseButton.isBordered = false
        playPauseButton.imagePosition = .imageOnly
        playPauseButton.target = self
        playPauseButton.action = #selector(playPauseTapped)
        playPauseButton.identifier = NSUserInterfaceItemIdentifier("voice.inline.playPause")
        playPauseButton.setContentHuggingPriority(.required, for: .horizontal)
        playPauseButton.setContentCompressionResistancePriority(.required, for: .horizontal)

        stopButton.translatesAutoresizingMaskIntoConstraints = false
        stopButton.title = ""
        stopButton.isBordered = false
        stopButton.imagePosition = .imageOnly
        stopButton.target = self
        stopButton.action = #selector(stopTapped)
        stopButton.identifier = NSUserInterfaceItemIdentifier("voice.inline.stop")
        stopButton.setContentHuggingPriority(.required, for: .horizontal)
        stopButton.setContentCompressionResistancePriority(.required, for: .horizontal)

        progressTrackView.translatesAutoresizingMaskIntoConstraints = false
        progressTrackView.setContentHuggingPriority(.defaultLow, for: .horizontal)
        progressTrackView.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        progressTrackView.setAccessibilityRole(.progressIndicator)
        progressTrackView.setAccessibilityLabel(loc.s("voice.inline.progress.ax"))

        progressFillView.translatesAutoresizingMaskIntoConstraints = false
        progressTrackView.addSubview(progressFillView)

        statusLabel.translatesAutoresizingMaskIntoConstraints = false
        statusLabel.lineBreakMode = .byTruncatingTail
        statusLabel.maximumNumberOfLines = 1
        statusLabel.setContentHuggingPriority(.required, for: .horizontal)
        statusLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        statusLabel.isHidden = compact

        let rowStack = NSStackView(views: [playPauseButton, stopButton, progressTrackView, statusLabel])
        rowStack.orientation = .horizontal
        rowStack.alignment = .centerY
        rowStack.spacing = compact ? 6 : 8
        rowStack.translatesAutoresizingMaskIntoConstraints = false
        containerCard.addSubview(rowStack)

        let playW = playPauseButton.widthAnchor.constraint(equalToConstant: Self.buttonBaseSize)
        let playH = playPauseButton.heightAnchor.constraint(equalToConstant: Self.buttonBaseSize)
        let stopW = stopButton.widthAnchor.constraint(equalToConstant: Self.buttonBaseSize)
        let stopH = stopButton.heightAnchor.constraint(equalToConstant: Self.buttonBaseSize)
        let fillW = progressFillView.widthAnchor.constraint(equalToConstant: 0)
        playPauseWidthConstraint = playW
        playPauseHeightConstraint = playH
        stopWidthConstraint = stopW
        stopHeightConstraint = stopH
        progressFillWidthConstraint = fillW

        let horizontalPad: CGFloat = compact ? 8 : 10
        let verticalPad: CGFloat = compact ? 5 : 6

        NSLayoutConstraint.activate([
            containerCard.topAnchor.constraint(equalTo: topAnchor),
            containerCard.leadingAnchor.constraint(equalTo: leadingAnchor),
            containerCard.trailingAnchor.constraint(equalTo: trailingAnchor),
            containerCard.bottomAnchor.constraint(equalTo: bottomAnchor),

            rowStack.topAnchor.constraint(equalTo: containerCard.topAnchor, constant: verticalPad),
            rowStack.leadingAnchor.constraint(equalTo: containerCard.leadingAnchor, constant: horizontalPad),
            rowStack.trailingAnchor.constraint(equalTo: containerCard.trailingAnchor, constant: -horizontalPad),
            rowStack.bottomAnchor.constraint(equalTo: containerCard.bottomAnchor, constant: -verticalPad),

            playW,
            playH,
            stopW,
            stopH,

            progressTrackView.heightAnchor.constraint(equalToConstant: Self.progressTrackHeight),
            progressTrackView.widthAnchor.constraint(greaterThanOrEqualToConstant: compact ? 48 : 64),

            progressFillView.topAnchor.constraint(equalTo: progressTrackView.topAnchor),
            progressFillView.leadingAnchor.constraint(equalTo: progressTrackView.leadingAnchor),
            progressFillView.bottomAnchor.constraint(equalTo: progressTrackView.bottomAnchor),
            fillW
        ])

        setAccessibilityRole(.group)
        setAccessibilityLabel(loc.s("voice.inline.bar.ax"))
    }

    private func updateProgressFillWidth() {
        let trackWidth = progressTrackView.bounds.width
        let fillWidth = max(0, min(trackWidth, trackWidth * CGFloat(progressFraction)))
        progressFillWidthConstraint?.constant = fillWidth
    }

    /// Window events that change whether this bar is on screen. `orderOut` and `orderFront` post
    /// an occlusion change; closing and miniaturizing have their own notifications.
    private static let windowVisibilityNotifications: [Notification.Name] = [
        NSWindow.didChangeOcclusionStateNotification,
        NSWindow.willCloseNotification,
        NSWindow.didMiniaturizeNotification,
        NSWindow.didDeminiaturizeNotification
    ]

    private func observeWindowVisibility(_ window: NSWindow) {
        for name in Self.windowVisibilityNotifications {
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(windowVisibilityMayHaveChanged(_:)),
                name: name,
                object: window
            )
        }
    }

    private func stopObservingWindowVisibility(_ window: NSWindow) {
        for name in Self.windowVisibilityNotifications {
            NotificationCenter.default.removeObserver(self, name: name, object: window)
        }
    }

    @objc private func windowVisibilityMayHaveChanged(_ notification: Notification) {
        // willClose fires while the window is still visible; it is about to stop being so.
        syncHUDVisibilitySuppression(windowIsClosing: notification.name == NSWindow.willCloseNotification)
    }

    /// The bar holds the controller's global HUD suppression only while it is actually on screen:
    /// shown, in a window, and that window visible and not miniaturized. A bar left in an
    /// ordered-out or closed window must not keep suppressing the HUD for unrelated playback.
    private func syncHUDVisibilitySuppression(windowIsClosing: Bool = false) {
        let windowIsOnScreen = window.map { $0.isVisible && !$0.isMiniaturized } ?? false
        let shouldSuppress = !isHiddenOrHasHiddenAncestor && windowIsOnScreen && !windowIsClosing
        if shouldSuppress {
            if hudRegistration == nil, let controller = speechController {
                hudRegistration = InlineBarHUDRegistration(controller: controller)
            }
        } else {
            hudRegistration = nil
        }
    }

    @objc private func playPauseTapped() {
        switch playbackState {
        case .idle:
            onPlay?()
        case .speaking, .paused:
            onTogglePause?()
        }
    }

    @objc private func stopTapped() {
        onStop?()
    }
}

private final class InlineSpeechHandleCleaner: @unchecked Sendable {
    let handle: SpeechPlaybackHandle
    private var stateToken: UUID?
    private var progressToken: UUID?
    private let lock = UnfairLock()

    init(handle: SpeechPlaybackHandle) {
        self.handle = handle
    }

    func setTokens(state: UUID, progress: UUID) {
        lock.withLock {
            stateToken = state
            progressToken = progress
        }
    }

    func detach(stopPlayback: Bool) {
        let (st, pt) = lock.withLock { () -> (UUID?, UUID?) in
            let current = (stateToken, progressToken)
            stateToken = nil
            progressToken = nil
            return current
        }
        if let st {
            handle.removeStateObserver(st)
        }
        if let pt {
            handle.removeProgressObserver(pt)
        }
        if stopPlayback {
            handle.stop()
        }
    }

    deinit {
        detach(stopPlayback: true)
    }
}

/// Coordinates an `InlineSpeechControlBar`, a `SpokenWordRangeHighlighter`, and a
/// `SpeechPlaybackHandle` for a single read-only preview surface.
@MainActor
final class InlineSpeechSessionController {
    let controlBar: InlineSpeechControlBar
    let highlighter: SpokenWordRangeHighlighter
    private let speechController: VoiceSpeechController
    private var activeCleaner: InlineSpeechHandleCleaner?
    private var activeSpokenText: String = ""
    private var currentPlaybackState: SpeechPlaybackState = .idle
    private var isContentEligible = false

    var onPlayRequested: (() -> Void)?
    var onPlaybackStateChanged: ((SpeechPlaybackState) -> Void)?

    var activeHandle: SpeechPlaybackHandle? { activeCleaner?.handle }
    var isActive: Bool { currentPlaybackState.isActive }

    init(
        controlBar: InlineSpeechControlBar,
        textView: NSTextView? = nil,
        speechController: VoiceSpeechController = .shared
    ) {
        self.controlBar = controlBar
        self.highlighter = SpokenWordRangeHighlighter(textView: textView)
        self.speechController = speechController

        controlBar.onPlay = { [weak self] in
            self?.onPlayRequested?()
        }
        controlBar.onTogglePause = { [weak self] in
            self?.speechController.togglePause()
        }
        controlBar.onStop = { [weak self] in
            self?.stop()
        }
    }

    func attachTextView(_ textView: NSTextView?) {
        highlighter.attach(to: textView)
    }

    func setContentEligibility(isVisible: Bool, isPlayable: Bool) {
        let enabled = isVisible && speechController.isSpeechSynthesisEnabled
        isContentEligible = enabled && isPlayable
        controlBar.isHidden = !enabled
        if !enabled {
            stop()
            return
        }
        if !currentPlaybackState.isActive {
            controlBar.reset(isEnabled: isPlayable)
        }
    }

    @discardableResult
    func play(snippet: SnippetModel) -> SpeechPlaybackHandle? {
        guard speechController.isSpeechSynthesisEnabled,
              !snippet.isSecret,
              !snippet.isImageSnippet else {
            return nil
        }
        stop()
        let handle = speechController.startPlayback(snippet: snippet, suppressHUD: true)
        bind(handle: handle)
        return handle
    }

    @discardableResult
    func play(text: String) -> SpeechPlaybackHandle? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard speechController.isSpeechSynthesisEnabled, !trimmed.isEmpty else {
            return nil
        }
        stop()
        let handle = speechController.startPlayback(trimmed, suppressHUD: true)
        bind(handle: handle)
        return handle
    }

    func stop() {
        let previousState = currentPlaybackState
        let cleaner = activeCleaner
        activeCleaner = nil
        activeSpokenText = ""
        currentPlaybackState = .idle
        cleaner?.detach(stopPlayback: true)
        highlighter.clear()
        controlBar.reset(isEnabled: isContentEligible)
        if previousState != .idle {
            onPlaybackStateChanged?(.idle)
        }
    }

    func clearHighlight() {
        highlighter.clear()
    }

    private func bind(handle: SpeechPlaybackHandle) {
        let cleaner = InlineSpeechHandleCleaner(handle: handle)
        activeCleaner = cleaner
        activeSpokenText = handle.displayText

        let stateToken = handle.addStateObserver { [weak self, weak handle] lifecycle in
            guard let self, let handle else { return }
            self.handleLifecycleChange(lifecycle, for: handle)
        }
        guard activeCleaner?.handle === handle else { return }
        let progressToken = handle.addProgressObserver { [weak self, weak handle] progress in
            guard let self, let handle else { return }
            self.handleProgressUpdate(progress, for: handle)
        }
        cleaner.setTokens(state: stateToken, progress: progressToken)

        switch handle.state {
        case .pending:
            break
        case .speaking, .paused:
            handleLifecycleChange(handle.state, for: handle)
        case .finished, .preempted, .failed:
            break
        }
    }

    private func handleLifecycleChange(
        _ lifecycle: SpeechUtteranceLifecycleState,
        for handle: SpeechPlaybackHandle
    ) {
        guard activeCleaner?.handle === handle else { return }
        switch lifecycle {
        case .pending:
            break
        case .speaking:
            let didChange = currentPlaybackState != .speaking
            currentPlaybackState = .speaking
            controlBar.update(state: .speaking, progress: handle.progress, isEnabled: isContentEligible)
            if didChange {
                onPlaybackStateChanged?(.speaking)
            }
        case .paused:
            let didChange = currentPlaybackState != .paused
            currentPlaybackState = .paused
            controlBar.update(state: .paused, progress: handle.progress, isEnabled: isContentEligible)
            if didChange {
                onPlaybackStateChanged?(.paused)
            }
        case .finished, .preempted:
            let previousState = currentPlaybackState
            let cleaner = activeCleaner
            activeCleaner = nil
            activeSpokenText = ""
            currentPlaybackState = .idle
            cleaner?.detach(stopPlayback: false)
            highlighter.clear()
            controlBar.reset(isEnabled: isContentEligible)
            if previousState != .idle {
                onPlaybackStateChanged?(.idle)
            }
        case .failed(let failure):
            let previousState = currentPlaybackState
            let cleaner = activeCleaner
            activeCleaner = nil
            activeSpokenText = ""
            currentPlaybackState = .idle
            cleaner?.detach(stopPlayback: false)
            highlighter.clear()
            let message = controlBar.loc.s(failure.localizationKey)
            controlBar.showError(message: message, isEnabled: isContentEligible)
            DevTypeAccessibility.announce(message, priority: .high)
            if previousState != .idle {
                onPlaybackStateChanged?(.idle)
            }
        }
    }

    private func handleProgressUpdate(
        _ progress: SpeechSynthesisProgress,
        for handle: SpeechPlaybackHandle
    ) {
        guard activeCleaner?.handle === handle, currentPlaybackState.isActive else { return }
        controlBar.update(state: currentPlaybackState, progress: progress, isEnabled: isContentEligible)
        highlighter.apply(progress: progress, spokenText: activeSpokenText)
    }
}
