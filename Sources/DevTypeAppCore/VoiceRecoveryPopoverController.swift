import AppKit
import ExpanderEngine

/// Preflight gate run before re-inserting a recovered dictation into the active application.
enum VoiceRecoveryInsertPreflight: Equatable, Sendable {
    case allowed
    case accessibilityDenied
    case secureInputActive

    static func evaluate(
        canUseAX: Bool = PermissionProbe().canUseAX(),
        isSecureInputActive: Bool = SecureInputMonitor.shared.checkLockStatus().isLocked
    ) -> VoiceRecoveryInsertPreflight {
        if !canUseAX { return .accessibilityDenied }
        if isSecureInputActive { return .secureInputActive }
        return .allowed
    }

    func refusalMessage(localization loc: LocalizationManager = .shared) -> String? {
        switch self {
        case .allowed: return nil
        case .accessibilityDenied: return loc.s("voice.error.accessibilityDenied")
        case .secureInputActive: return loc.s("voice.error.secureInput")
        }
    }
}

/// Content rendered inside the anchored recovery popover.
enum VoiceRecoveryPopoverContent {
    case recoveredTranscript(session: RecoverableVoiceSession, text: String)
    case recoveredAudio(session: RecoverableVoiceSession)
    case aiFailure(title: String, message: String, canRetry: Bool)
}

/// Anchored `NSPopover` controller for inspecting and recovering an undelivered dictation
/// or reviewing and retrying a spoken AI command failure without expanding the compact Voice HUD.
@MainActor
final class VoiceRecoveryPopoverController: NSObject, NSPopoverDelegate {
    private let popover = NSPopover()
    private let clipboardWriter: (String) -> Bool
    private let preflightEvaluator: () -> VoiceRecoveryInsertPreflight
    private let announcer: (String, NSAccessibilityPriorityLevel) -> Void
    private let frontmostApplicationProvider: () -> NSRunningApplication?
    private let onInsertAction: (@MainActor (RecoverableVoiceSession, String) -> Void)?
    private let onDiscardAction: (@MainActor (RecoverableVoiceSession) -> Bool)?
    private let onRetryAction: (@MainActor () -> Void)?
    private let onDidClose: (@MainActor () -> Void)?
    private let onDidCloseWithReason: (@MainActor (VoiceOverlayAccessibilityCoordinator.PopoverCloseReason) -> Void)?
    private let audioPlayer: DictationAudioPlayer?
    private let retranscribeHandler: VoiceAudioRecoveryView.RetranscribeHandler?

    private var contentViewController: VoiceRecoveryPopoverViewController?
    private var capturedTargetApp: NSRunningApplication?
    private var pendingCloseReason: VoiceOverlayAccessibilityCoordinator.PopoverCloseReason = .dismissed

    var isShown: Bool { popover.isShown }
    var capturedTargetAppForTesting: NSRunningApplication? { capturedTargetApp }
    var contentViewControllerForTesting: VoiceRecoveryPopoverViewController? { contentViewController }

    init(
        clipboardWriter: @escaping (String) -> Bool = {
            PasteboardBroker.shared.writeUserClipboardString($0)
        },
        preflightEvaluator: @escaping () -> VoiceRecoveryInsertPreflight = {
            VoiceRecoveryInsertPreflight.evaluate()
        },
        announcer: @escaping (String, NSAccessibilityPriorityLevel) -> Void = { message, priority in
            DevTypeAccessibility.announce(message, priority: priority)
        },
        frontmostApplicationProvider: @escaping () -> NSRunningApplication? = {
            NSWorkspace.shared.frontmostApplication
        },
        initialTargetApp: NSRunningApplication? = nil,
        onInsert: (@MainActor (RecoverableVoiceSession, String) -> Void)? = nil,
        onDiscard: (@MainActor (RecoverableVoiceSession) -> Bool)? = nil,
        onRetry: (@MainActor () -> Void)? = nil,
        onDidClose: (@MainActor () -> Void)? = nil,
        onDidCloseWithReason: (@MainActor (VoiceOverlayAccessibilityCoordinator.PopoverCloseReason) -> Void)? = nil,
        audioPlayer: DictationAudioPlayer? = nil,
        retranscribeHandler: VoiceAudioRecoveryView.RetranscribeHandler? = nil
    ) {
        self.clipboardWriter = clipboardWriter
        self.preflightEvaluator = preflightEvaluator
        self.announcer = announcer
        self.frontmostApplicationProvider = frontmostApplicationProvider
        if let initialTargetApp,
           initialTargetApp.processIdentifier != ProcessInfo.processInfo.processIdentifier {
            self.capturedTargetApp = initialTargetApp
        }
        self.onInsertAction = onInsert
        self.onDiscardAction = onDiscard
        self.onRetryAction = onRetry
        self.onDidClose = onDidClose
        self.onDidCloseWithReason = onDidCloseWithReason
        self.audioPlayer = audioPlayer
        self.retranscribeHandler = retranscribeHandler
        super.init()
        popover.delegate = self
        popover.behavior = .semitransient
    }

    func show(
        content: VoiceRecoveryPopoverContent,
        relativeTo positioningView: NSView,
        preferredEdge: NSRectEdge = .maxY
    ) {
        let frontmost = frontmostApplicationProvider()
        if let frontmost, frontmost.processIdentifier != ProcessInfo.processInfo.processIdentifier {
            capturedTargetApp = frontmost
        }

        let vc = VoiceRecoveryPopoverViewController(
            content: content,
            onCopy: { [weak self] text in
                self?.handleCopy(text)
            },
            onInsert: { [weak self] session, text in
                self?.handleInsert(session: session, text: text)
            },
            onDiscard: { [weak self] session in
                self?.handleDiscard(session: session)
            },
            onRetry: { [weak self] in
                self?.handleRetry()
            },
            onClose: { [weak self] in
                self?.close()
            },
            audioPlayer: audioPlayer,
            retranscribeHandler: retranscribeHandler
        )
        pendingCloseReason = .dismissed
        contentViewController = vc
        popover.contentViewController = vc
        popover.animates = !DevTypeAccessibility.reduceMotion
        popover.show(relativeTo: positioningView.bounds, of: positioningView, preferredEdge: preferredEdge)
    }

    func close(reason: VoiceOverlayAccessibilityCoordinator.PopoverCloseReason = .dismissed) {
        guard popover.isShown else { return }
        pendingCloseReason = reason
        popover.performClose(nil)
    }

    // MARK: - NSPopoverDelegate

    func popoverDidClose(_ notification: Notification) {
        let reason = pendingCloseReason
        pendingCloseReason = .dismissed
        contentViewController?.stopAudioRecovery()
        contentViewController = nil
        onDidCloseWithReason?(reason)
        onDidClose?()
    }

    // MARK: - Actions

    private func handleCopy(_ text: String) {
        let loc = LocalizationManager.shared
        if clipboardWriter(text) {
            ToastPanel.show(loc.s("activity.recovery.copied"), symbol: "doc.on.doc.fill")
            contentViewController?.flashCopiedFeedback()
        } else {
            ToastPanel.show(loc.s("clipboard.write.failed"), symbol: "xmark.circle.fill", preempt: true)
        }
    }

    func handleDiscard(session: RecoverableVoiceSession) {
        let loc = LocalizationManager.shared
        let discarded: Bool
        if let onDiscardAction {
            discarded = onDiscardAction(session)
        } else {
            discarded = VoiceRecoveryService.shared.discard(session)
            if discarded {
                Self.removeActivityEvents(for: session.id)
            }
        }
        guard discarded else {
            ToastPanel.show(loc.s("activity.recovery.deleteFailed.title"), symbol: "xmark.circle.fill", preempt: true)
            return
        }
        announcer(loc.s("voice.recovery.announced.discarded"), .medium)
        close(reason: .discarded)
        VoiceHUDPanel.shared.hide()
    }

    func resolvedInsertTargetApplication() -> NSRunningApplication? {
        let frontmost = frontmostApplicationProvider()
        if let frontmost, frontmost.processIdentifier != ProcessInfo.processInfo.processIdentifier {
            return frontmost
        }
        return capturedTargetApp
    }

    private func handleInsert(session: RecoverableVoiceSession, text: String) {
        let preflight = preflightEvaluator()
        if let refusal = preflight.refusalMessage() {
            ToastPanel.show(refusal, symbol: "exclamationmark.triangle.fill", preempt: true)
            return
        }

        if let onInsertAction {
            close(reason: .inserted)
            onInsertAction(session, text)
            return
        }

        let targetApp = resolvedInsertTargetApplication()

        close(reason: .inserted)
        VoiceHUDPanel.shared.hide()

        if let targetApp, targetApp.processIdentifier != NSWorkspace.shared.frontmostApplication?.processIdentifier {
            targetApp.activate()
        }

        let lease = TargetLease(
            bundleIdentifier: targetApp?.bundleIdentifier,
            processIdentifier: targetApp?.processIdentifier ?? 0
        )

        Task { @MainActor in
            VoiceInsertionService.shared.beginSession(targetLease: lease)
            let receipt = await VoiceInsertionService.shared.deliver(
                text: text,
                targetLease: lease,
                sessionID: session.id,
                generation: session.snapshot.generation
            )
            switch receipt.evidenceQuality {
            case .verifiedDirectAX, .settledUnverifiedPaste, .clipboardOnly:
                do {
                    try VoiceSessionStore.shared.saveDeliveryReceipt(receipt, for: session.id)
                } catch {
                    DevTypeLog.store.error(
                        "[Voice] could not persist recovery delivery receipt \(DevTypeLog.errorMetadata(error), privacy: .public)"
                    )
                }
                Self.removeActivityEvents(for: session.id)
                VoiceHUDPanel.shared.updateState(.success(text: text))
            case .targetMismatch, .secureInputRefused, .permissionDenied, .timedOut, .cancelled, .failed:
                let loc = LocalizationManager.shared
                VoiceHUDPanel.shared.updateState(
                    .error(
                        message: loc.s("voice.recovery.insertFailed"),
                        action: .recoverTranscript(
                            sessionID: session.id,
                            characterCount: text.count,
                            recordedAt: session.snapshot.createdAt
                        )
                    )
                )
            }
        }
    }

    private func handleRetry() {
        close(reason: .retried)
        if let onRetryAction {
            onRetryAction()
        } else {
            VoiceDictationController.shared.retryLastAITransform()
        }
    }

    private static func removeActivityEvents(for sessionID: VoiceSessionID) {
        let reference = sessionID.description
        for event in ActivityHistoryStore.shared.recentEvents() where event.referenceID == reference {
            _ = ActivityHistoryStore.shared.remove(id: event.id)
        }
    }
}

// MARK: - Popover View Controller

@MainActor
final class VoiceRecoveryPopoverViewController: NSViewController, ThemeReactive {
    private var content: VoiceRecoveryPopoverContent
    private let onCopy: (String) -> Void
    private let onInsert: (RecoverableVoiceSession, String) -> Void
    private let onDiscard: (RecoverableVoiceSession) -> Void
    private let onRetry: () -> Void
    private let onClose: () -> Void
    private let audioPlayer: DictationAudioPlayer?
    private let retranscribeHandler: VoiceAudioRecoveryView.RetranscribeHandler?

    let keyViewLoopCoordinator = KeyViewLoopCoordinator()

    private var subtitleLabel: NSTextField?
    private var audioRecoveryView: VoiceAudioRecoveryView?
    private var discardButton: CapsuleButton?
    private var copyButton: CapsuleButton?
    private var insertButton: CapsuleButton?
    private var transcriptTextView: NSTextView?
    private var actionButtons: [NSButton] = []
    private var copiedFeedbackTask: Task<Void, Never>?
    private var rootWidthConstraint: NSLayoutConstraint?
    private var scrollHeightConstraint: NSLayoutConstraint?
    private var lastLayoutMetrics = VoiceOverlayLayoutMetrics()

    var layoutMetricsForTesting: VoiceOverlayLayoutMetrics { lastLayoutMetrics }
    var rootWidthConstraintForTesting: NSLayoutConstraint? { rootWidthConstraint }
    var scrollHeightConstraintForTesting: NSLayoutConstraint? { scrollHeightConstraint }
    var transcriptTextViewForTesting: NSTextView? { transcriptTextView }
    var audioRecoveryViewForTesting: VoiceAudioRecoveryView? { audioRecoveryView }
    var copyButtonForTesting: CapsuleButton? { copyButton }
    var insertButtonForTesting: CapsuleButton? { insertButton }
    var discardButtonForTesting: CapsuleButton? { discardButton }

    init(
        content: VoiceRecoveryPopoverContent,
        onCopy: @escaping (String) -> Void,
        onInsert: @escaping (RecoverableVoiceSession, String) -> Void,
        onDiscard: @escaping (RecoverableVoiceSession) -> Void,
        onRetry: @escaping () -> Void,
        onClose: @escaping () -> Void,
        audioPlayer: DictationAudioPlayer? = nil,
        retranscribeHandler: VoiceAudioRecoveryView.RetranscribeHandler? = nil
    ) {
        self.content = content
        self.onCopy = onCopy
        self.onInsert = onInsert
        self.onDiscard = onDiscard
        self.onRetry = onRetry
        self.onClose = onClose
        self.audioPlayer = audioPlayer
        self.retranscribeHandler = retranscribeHandler
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidAppear() {
        super.viewDidAppear()
        configureKeyViewLoop(in: view.window)
        if let window = view.window, let initial = window.initialFirstResponder {
            window.makeFirstResponder(initial)
        }
    }

    override func viewWillDisappear() {
        super.viewWillDisappear()
        stopAudioRecovery()
        copiedFeedbackTask?.cancel()
        copiedFeedbackTask = nil
    }

    func stopAudioRecovery() {
        audioRecoveryView?.stopAndCleanup()
    }

    func configureKeyViewLoop(in window: NSWindow?) {
        guard let transcriptTextView else { return }
        var sections: [[NSView]] = []
        if let audioRecoveryView {
            sections.append(contentsOf: audioRecoveryView.focusableSections)
        }
        sections.append([transcriptTextView])
        sections.append(actionButtons)
        keyViewLoopCoordinator.update(
            sections: sections,
            in: window,
            preferredInitialFirstResponder: transcriptTextView
        )
    }

    private static func subtitleText(
        for session: RecoverableVoiceSession,
        characterCount: Int,
        localization loc: LocalizationManager
    ) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: loc.effectiveLanguageCode())
        formatter.dateStyle = .none
        formatter.timeStyle = .short
        let timeString = formatter.string(from: session.snapshot.createdAt)
        let savedString = loc.s("voice.recovery.savedAt", timeString)
        let leadString = characterCount > 0
            ? loc.s("voice.recovery.characters", characterCount)
            : loc.s("voice.recovery.audioOnly")
        return "\(leadString) · \(savedString)"
    }

    override func loadView() {
        let loc = LocalizationManager.shared
        let root = RecoveryPopoverContainerView()
        root.translatesAutoresizingMaskIntoConstraints = false

        let titleText: String
        let subtitleText: String
        let bodyText: String
        let bodyAccessibilityLabel: String
        let audioSession: RecoverableVoiceSession?

        switch content {
        case .recoveredTranscript(let session, let text):
            titleText = loc.s("activity.recovery.title")
            subtitleText = Self.subtitleText(for: session, characterCount: text.count, localization: loc)
            bodyText = text
            bodyAccessibilityLabel = loc.s("activity.recovery.transcript")
            audioSession = session.audioFileURL != nil ? session : nil

        case .recoveredAudio(let session):
            titleText = loc.s("activity.recovery.title")
            subtitleText = Self.subtitleText(for: session, characterCount: 0, localization: loc)
            bodyText = loc.s("voice.history.noTranscript")
            bodyAccessibilityLabel = loc.s("activity.recovery.transcript")
            audioSession = session.audioFileURL != nil ? session : nil

        case .aiFailure(let title, let message, _):
            titleText = title
            subtitleText = loc.s("voice.ai.popover.subtitle")
            bodyText = message
            bodyAccessibilityLabel = title
            audioSession = nil
        }

        let titleLabel = DevTypeTheme.makeLabel(
            titleText,
            style: .headline, weight: .semibold,
            color: DevTypeTheme.textPrimary
        )
        titleLabel.translatesAutoresizingMaskIntoConstraints = false

        let subtitleLabel = DevTypeTheme.makeLabel(
            subtitleText,
            style: .caption, weight: .regular,
            color: DevTypeTheme.textSecondary
        )
        subtitleLabel.translatesAutoresizingMaskIntoConstraints = false
        self.subtitleLabel = subtitleLabel

        let headerStack = NSStackView(views: [titleLabel, subtitleLabel])
        headerStack.orientation = .vertical
        headerStack.alignment = .leading
        headerStack.spacing = 2
        headerStack.translatesAutoresizingMaskIntoConstraints = false

        let metrics = resolvedLayoutMetrics(for: ThemeEngine.shared.snapshot)
        lastLayoutMetrics = metrics

        let textView = NSTextView()
        textView.string = bodyText
        textView.isEditable = false
        textView.isSelectable = true
        textView.isRichText = false
        textView.dtBindFont(style: .body, weight: .regular)
        textView.textColor = DevTypeTheme.textPrimary
        textView.backgroundColor = .clear
        textView.textContainerInset = NSSize(width: 10, height: 10)
        textView.minSize = NSSize(width: 0, height: 0)
        textView.maxSize = NSSize(
            width: CGFloat.greatestFiniteMagnitude,
            height: CGFloat.greatestFiniteMagnitude
        )
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.containerSize = NSSize(
            width: metrics.popoverTextContainerWidth,
            height: CGFloat.greatestFiniteMagnitude
        )
        textView.textContainer?.widthTracksTextView = true
        textView.setAccessibilityLabel(bodyAccessibilityLabel)
        self.transcriptTextView = textView

        let scroll = NSScrollView()
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        scroll.drawsBackground = false
        scroll.documentView = textView
        scroll.wantsLayer = true
        scroll.layer?.cornerRadius = DevTypeTheme.Radius.control
        scroll.layer?.borderWidth = 1
        root.insetBoxView = scroll

        let footerStack = NSStackView()
        footerStack.orientation = .horizontal
        footerStack.alignment = .centerY
        footerStack.spacing = 8
        footerStack.translatesAutoresizingMaskIntoConstraints = false

        let spacer = NSView()
        spacer.setContentHuggingPriority(NSLayoutConstraint.Priority(1), for: .horizontal)
        spacer.setContentCompressionResistancePriority(NSLayoutConstraint.Priority(1), for: .horizontal)

        switch content {
        case .recoveredTranscript, .recoveredAudio:
            let hasTranscript: Bool
            if case .recoveredTranscript(_, let text) = content {
                hasTranscript = !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            } else {
                hasTranscript = false
            }

            let discardBtn = CapsuleButton(
                title: loc.s("voice.recovery.discard"),
                style: .secondary,
                target: self,
                action: #selector(discardTapped)
            )
            discardBtn.controlSize = .small
            self.discardButton = discardBtn

            let copyBtn = CapsuleButton(
                title: loc.s("common.copy"),
                style: .secondary,
                target: self,
                action: #selector(copyTapped)
            )
            copyBtn.controlSize = .small
            copyBtn.isEnabled = hasTranscript
            self.copyButton = copyBtn

            let insertBtn = CapsuleButton(
                title: loc.s("voice.recovery.insertHere"),
                style: .primary,
                target: self,
                action: #selector(insertTapped)
            )
            insertBtn.controlSize = .small
            insertBtn.keyEquivalent = "\r"
            insertBtn.isEnabled = hasTranscript
            self.insertButton = insertBtn

            footerStack.addArrangedSubview(discardBtn)
            footerStack.addArrangedSubview(spacer)
            footerStack.addArrangedSubview(copyBtn)
            footerStack.addArrangedSubview(insertBtn)
            self.actionButtons = [discardBtn, copyBtn, insertBtn]

        case .aiFailure(_, _, let canRetry):
            let closeBtn = CapsuleButton(
                title: loc.s("common.close"),
                style: .secondary,
                target: self,
                action: #selector(closeTapped)
            )
            closeBtn.controlSize = .small
            closeBtn.keyEquivalent = "\u{1b}"
            footerStack.addArrangedSubview(closeBtn)
            footerStack.addArrangedSubview(spacer)

            var buttons: [NSButton] = [closeBtn]
            if canRetry {
                let retryBtn = CapsuleButton(
                    title: loc.s("common.retry"),
                    style: .primary,
                    target: self,
                    action: #selector(retryTapped)
                )
                retryBtn.controlSize = .small
                retryBtn.keyEquivalent = "\r"
                footerStack.addArrangedSubview(retryBtn)
                buttons.append(retryBtn)
            }
            self.actionButtons = buttons
        }

        root.addSubview(headerStack)
        if let audioSession {
            let recoveryView = VoiceAudioRecoveryView(
                style: .compact,
                audioPlayer: audioPlayer,
                retranscribeHandler: retranscribeHandler
            )
            recoveryView.translatesAutoresizingMaskIntoConstraints = false
            recoveryView.onRetranscriptionSucceeded = { [weak self] result in
                self?.handleRetranscriptionSucceeded(result)
            }
            recoveryView.onRetranscriptionStateChanged = { [weak self] _ in
                guard let self else { return }
                self.configureKeyViewLoop(in: self.viewIfLoaded?.window)
            }
            recoveryView.configure(session: audioSession, resetAudio: true)
            self.audioRecoveryView = recoveryView
            root.addSubview(recoveryView)
        }
        root.addSubview(scroll)
        root.addSubview(footerStack)

        let widthConstraint = root.widthAnchor.constraint(equalToConstant: metrics.popoverWidth)
        let heightConstraint = scroll.heightAnchor.constraint(equalToConstant: scrollHeight(for: metrics))
        rootWidthConstraint = widthConstraint
        scrollHeightConstraint = heightConstraint

        var constraints: [NSLayoutConstraint] = [
            widthConstraint,

            headerStack.topAnchor.constraint(equalTo: root.topAnchor, constant: 16),
            headerStack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16),
            headerStack.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -16),

            scroll.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16),
            scroll.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -16),
            heightConstraint,

            footerStack.topAnchor.constraint(equalTo: scroll.bottomAnchor, constant: 14),
            footerStack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16),
            footerStack.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -16),
            footerStack.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -14)
        ]

        if let audioRecoveryView {
            constraints.append(contentsOf: [
                audioRecoveryView.topAnchor.constraint(equalTo: headerStack.bottomAnchor, constant: 10),
                audioRecoveryView.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16),
                audioRecoveryView.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -16),
                scroll.topAnchor.constraint(equalTo: audioRecoveryView.bottomAnchor, constant: 10)
            ])
        } else {
            constraints.append(
                scroll.topAnchor.constraint(equalTo: headerStack.bottomAnchor, constant: 12)
            )
        }

        NSLayoutConstraint.activate(constraints)

        root.refreshAppearanceColors()
        self.view = root
        configureKeyViewLoop(in: nil)
        ThemeEngine.shared.register(self, applyImmediately: false)
    }

    func applyTheme(_ snapshot: ThemeSnapshot) {
        let metrics = resolvedLayoutMetrics(for: snapshot)
        lastLayoutMetrics = metrics
        rootWidthConstraint?.constant = metrics.popoverWidth
        scrollHeightConstraint?.constant = scrollHeight(for: metrics)
        transcriptTextView?.textContainer?.containerSize = NSSize(
            width: metrics.popoverTextContainerWidth,
            height: CGFloat.greatestFiniteMagnitude
        )
        (viewIfLoaded as? RecoveryPopoverContainerView)?.refreshAppearanceColors()
        viewIfLoaded?.needsLayout = true
    }

    private func resolvedLayoutMetrics(for snapshot: ThemeSnapshot) -> VoiceOverlayLayoutMetrics {
        let screenSize = (viewIfLoaded?.window?.screen ?? NSScreen.main)?.visibleFrame.size
        return VoiceOverlayLayoutMetrics(
            textScale: snapshot.textScale,
            visibleScreenSize: screenSize
        )
    }

    private func scrollHeight(for metrics: VoiceOverlayLayoutMetrics) -> CGFloat {
        switch content {
        case .recoveredTranscript(_, let text):
            return metrics.popoverScrollHeight(forRecoveredTranscriptCharacterCount: text.count)
        case .recoveredAudio:
            return metrics.popoverScrollHeight(forRecoveredTranscriptCharacterCount: 0)
        case .aiFailure:
            return metrics.popoverAIFailureScrollHeight
        }
    }

    private func handleRetranscriptionSucceeded(_ result: VoiceSessionCoordinator.RetranscriptionResult) {
        let session: RecoverableVoiceSession
        switch content {
        case .recoveredAudio(let currentSession), .recoveredTranscript(let currentSession, _):
            session = currentSession
        case .aiFailure:
            return
        }
        let updatedText = result.finalTranscript.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !updatedText.isEmpty else { return }
        content = .recoveredTranscript(session: session, text: updatedText)
        let loc = LocalizationManager.shared
        subtitleLabel?.stringValue = Self.subtitleText(
            for: session,
            characterCount: updatedText.count,
            localization: loc
        )
        transcriptTextView?.string = updatedText
        scrollHeightConstraint?.constant = scrollHeight(for: lastLayoutMetrics)
        copyButton?.isEnabled = true
        insertButton?.isEnabled = true
        configureKeyViewLoop(in: viewIfLoaded?.window)
        viewIfLoaded?.needsLayout = true
    }

    override func cancelOperation(_ sender: Any?) {
        onClose()
    }

    func flashCopiedFeedback() {
        guard let copyButton else { return }
        copiedFeedbackTask?.cancel()
        let loc = LocalizationManager.shared
        copyButton.title = loc.s("voice.hud.copied")
        let defaultTitle = loc.s("common.copy")
        copiedFeedbackTask = Task { @MainActor [weak copyButton] in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard !Task.isCancelled else { return }
            copyButton?.title = defaultTitle
        }
    }

    @objc private func copyTapped() {
        if case .recoveredTranscript(_, let text) = content {
            onCopy(text)
        }
    }

    @objc private func insertTapped() {
        if case .recoveredTranscript(let session, let text) = content {
            onInsert(session, text)
        }
    }

    @objc private func discardTapped() {
        switch content {
        case .recoveredTranscript(let session, _), .recoveredAudio(let session):
            onDiscard(session)
        case .aiFailure:
            break
        }
    }

    @objc private func retryTapped() {
        onRetry()
    }

    @objc private func closeTapped() {
        onClose()
    }
}

/// Root container view that refreshes dynamic layer colors across Light Aqua, Dark Aqua,
/// and Increase Contrast appearance transitions.
private final class RecoveryPopoverContainerView: NSView {
    weak var insetBoxView: NSView?

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshAppearanceColors()
    }

    func refreshAppearanceColors() {
        // swiftlint:disable no_raw_layer_cgcolor
        dtPerformWithEffectiveAppearance {
            insetBoxView?.layer?.backgroundColor = DevTypeTheme.contrastOverlay(0.05).cgColor
            insetBoxView?.layer?.borderColor = DevTypeTheme.hairline.cgColor
        }
        // swiftlint:enable no_raw_layer_cgcolor
    }
}
