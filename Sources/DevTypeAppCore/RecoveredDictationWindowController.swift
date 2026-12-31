import AppKit
import ExpanderEngine

/// Localized immutable copy used when a recovery window is created. `DateFormatter` otherwise
/// defaults to the system locale, which made a Japanese/Korean app session embed an English date
/// inside otherwise translated guidance.
struct RecoveredDictationPresentation: Equatable {
    let timestampText: String
    let guidance: String

    init(
        characterCount: Int,
        recordedAt: Date,
        localization: LocalizationManager = .shared
    ) {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: localization.effectiveLanguageCode())
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        timestampText = formatter.string(from: recordedAt)
        guidance = characterCount > 0
            ? localization.s(
                "activity.recovery.guidance",
                characterCount,
                timestampText
            )
            : localization.s(
                "activity.recovery.guidance.audioOnly",
                timestampText
            )
    }
}

/// Explicit review surface for a retained voice session (delivered or undelivered).
///
/// Activity history stores only an opaque session id and character count for undelivered sessions.
/// The dictated text is read from its protected session directory only after the user chooses
/// Review, and remains there until they explicitly delete it.
final class RecoveredDictationWindowController: NSWindowController {
    private static var controllers: [String: RecoveredDictationWindowController] = [:]

    static func show(referenceID: String, activityEventID: UUID? = nil) {
        if let existing = controllers[referenceID] {
            AppActivationPolicyCoordinator.shared.trackWindow(existing.window)
            WindowOrdering.makeKeyAndOrderFront(existing.window, context: "RecoveredDictation")
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let capturedTargetApp = resolvePreviousExternalApp()

        guard let session = VoiceRecoveryService.shared
            .scanRecoverableSessions()
            .first(where: {
                $0.id.description == referenceID
                    && (!VoiceRecoveryService.recoveredText($0).isEmpty
                        || VoiceRecoveryService.hasRecoverableAudio($0))
            }) else {
            if let activityEventID {
                _ = ActivityHistoryStore.shared.remove(id: activityEventID)
            }
            DevTypeAlert.info(
                title: LocalizationManager.shared.s("activity.recovery.unavailable.title"),
                message: LocalizationManager.shared.s("activity.recovery.unavailable.message")
            )
            return
        }

        let controller = RecoveredDictationWindowController(
            session: session,
            activityEventID: activityEventID,
            targetApp: capturedTargetApp
        )
        controllers[referenceID] = controller
        AppActivationPolicyCoordinator.shared.trackWindow(controller.window)
        WindowOrdering.makeKeyAndOrderFront(controller.window, context: "RecoveredDictation")
        NSApp.activate(ignoringOtherApps: true)
    }

    private let session: RecoverableVoiceSession
    private let activityEventID: UUID?
    private var text: String
    private let loc = LocalizationManager.shared
    private let keyViewLoopCoordinator = KeyViewLoopCoordinator()
    private let capturedTargetApp: NSRunningApplication?
    private let preflightEvaluator: () -> VoiceRecoveryInsertPreflight
    private let onInsertAction: (@MainActor (RecoverableVoiceSession, String) -> Void)?
    private let announcer: (String, NSAccessibilityPriorityLevel) -> Void
    private let discardHandler: (RecoverableVoiceSession) -> Bool
    private let removeActivityEventHandler: (UUID) -> Void
    private let guidanceLabel: NSTextField
    private let transcriptTextView: NSTextView
    private let audioRecoveryView: VoiceAudioRecoveryView?
    private let copyButton: CapsuleButton
    private let insertButton: CapsuleButton
    private let deleteButton: CapsuleButton
    private let closeButton: CapsuleButton
    private var footerButtonBar: AdaptiveButtonBar?

    var keyViewLoopCoordinatorForTesting: KeyViewLoopCoordinator { keyViewLoopCoordinator }
    var buttonBarForTesting: AdaptiveButtonBar? { footerButtonBar }
    var audioRecoveryViewForTesting: VoiceAudioRecoveryView? { audioRecoveryView }
    var copyButtonForTesting: CapsuleButton { copyButton }
    var insertButtonForTesting: CapsuleButton { insertButton }
    var deleteButtonForTesting: CapsuleButton { deleteButton }
    var transcriptTextViewForTesting: NSTextView { transcriptTextView }

    /// Internal so the AppKit contract can be exercised without scanning or mutating the real
    /// recovery directory. Production construction remains centralized in `show`.
    init(
        session: RecoverableVoiceSession,
        activityEventID: UUID? = nil,
        targetApp: NSRunningApplication? = nil,
        audioPlayer: DictationAudioPlayer? = nil,
        retranscribeHandler: VoiceAudioRecoveryView.RetranscribeHandler? = nil,
        preflightEvaluator: @escaping () -> VoiceRecoveryInsertPreflight = {
            VoiceRecoveryInsertPreflight.evaluate()
        },
        onInsert: (@MainActor (RecoverableVoiceSession, String) -> Void)? = nil,
        announcer: @escaping (String, NSAccessibilityPriorityLevel) -> Void = { message, priority in
            DevTypeAccessibility.announce(message, priority: priority)
        },
        discardHandler: @escaping (RecoverableVoiceSession) -> Bool = {
            VoiceRecoveryService.shared.discard($0)
        },
        removeActivityEventHandler: @escaping (UUID) -> Void = {
            _ = ActivityHistoryStore.shared.remove(id: $0)
        }
    ) {
        self.session = session
        self.activityEventID = activityEventID
        self.capturedTargetApp = targetApp
        self.preflightEvaluator = preflightEvaluator
        self.onInsertAction = onInsert
        let initialText = VoiceRecoveryService.recoveredText(session)
        self.text = initialText
        self.announcer = announcer
        self.discardHandler = discardHandler
        self.removeActivityEventHandler = removeActivityEventHandler
        let presentation = RecoveredDictationPresentation(
            characterCount: initialText.count,
            recordedAt: session.snapshot.createdAt,
            localization: LocalizationManager.shared
        )

        let controller = NSViewController()
        let root = ThemedSurfaceView(background: { DevTypeTheme.windowBackground })

        let subtitleKey = session.isDelivered
            ? "activity.recovery.subtitle.delivered"
            : "activity.recovery.subtitle"
        let header = DevTypeTheme.makeBrandHeader(
            title: LocalizationManager.shared.s("activity.recovery.title"),
            subtitle: LocalizationManager.shared.s(subtitleKey),
            logoSize: 36
        )
        let guidance = DevTypeTheme.makeLabel(
            presentation.guidance,
            style: .caption2,
            color: DevTypeTheme.textSecondary,
            wrapping: true
        )
        guidance.translatesAutoresizingMaskIntoConstraints = false
        // A wrapping label still reports its one-line width as its intrinsic width. At the
        // default 750 compression resistance (above the window's 500 stay-put priority) the
        // guidance sentence held the window content at that width (1032pt at 1.5x), so the
        // window could not narrow and the button bar never wrapped. Let it wrap instead.
        guidance.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        self.guidanceLabel = guidance

        let audioView: VoiceAudioRecoveryView?
        if session.audioFileURL != nil {
            let recoveryView = VoiceAudioRecoveryView(
                style: .standard,
                audioPlayer: audioPlayer,
                retranscribeHandler: retranscribeHandler,
                localization: LocalizationManager.shared
            )
            recoveryView.configure(session: session)
            audioView = recoveryView
        } else {
            audioView = nil
        }
        self.audioRecoveryView = audioView

        let textView = NSTextView()
        textView.string = initialText.isEmpty
            ? LocalizationManager.shared.s("voice.history.noTranscript")
            : initialText
        textView.isEditable = false
        textView.isSelectable = true
        textView.isRichText = false
        textView.dtBindFont(style: .body)
        textView.textColor = DevTypeTheme.textPrimary
        textView.backgroundColor = .clear
        textView.textContainerInset = NSSize(width: 10, height: 10)
        // A document view has to be told to follow its viewport; a scroll view will not size
        // it. Without this the text view keeps whatever width AppKit gave it when the scroll
        // view was first tiled — which in the AI preview panel, built the same way, was zero
        // on the shipped build, leaving a full transcript with nowhere to draw.
        textView.minSize = NSSize(width: 0, height: 0)
        textView.maxSize = NSSize(
            width: CGFloat.greatestFiniteMagnitude,
            height: CGFloat.greatestFiniteMagnitude
        )
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.containerSize = NSSize(
            width: 440,
            height: CGFloat.greatestFiniteMagnitude
        )
        textView.textContainer?.widthTracksTextView = true
        textView.setAccessibilityLabel(LocalizationManager.shared.s("activity.recovery.transcript"))
        self.transcriptTextView = textView

        let scroll = ThemedScrollView(
            border: { DevTypeTheme.hairline },
            borderWidth: 1,
            cornerRadius: DevTypeTheme.Radius.control,
            observesDisplayOptions: true
        )
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        scroll.drawsBackground = false
        scroll.documentView = textView

        let copy = CapsuleButton(
            title: LocalizationManager.shared.s("common.copy"),
            symbol: "doc.on.doc",
            style: .primary,
            target: nil,
            action: nil
        )
        let insert = CapsuleButton(
            title: LocalizationManager.shared.s("activity.recovery.insertPreviousApp"),
            symbol: "text.insert",
            style: .secondary,
            target: nil,
            action: nil
        )
        let delete = CapsuleButton(
            title: LocalizationManager.shared.s("common.delete"),
            symbol: "trash",
            style: .destructive,
            target: nil,
            action: nil
        )
        let close = CapsuleButton(
            title: LocalizationManager.shared.s("common.close"),
            style: .secondary,
            target: nil,
            action: nil
        )
        self.copyButton = copy
        self.insertButton = insert
        self.deleteButton = delete
        self.closeButton = close
        let buttons = AdaptiveButtonBar(
            trailingButtons: [delete, close, insert, copy],
            horizontalSpacing: 8,
            rowSpacing: 8
        )

        root.addSubview(header)
        root.addSubview(guidance)
        if let audioView {
            root.addSubview(audioView)
        }
        root.addSubview(scroll)
        root.addSubview(buttons)

        var constraints: [NSLayoutConstraint] = [
            header.topAnchor.constraint(equalTo: root.topAnchor, constant: 42),
            header.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 22),
            header.trailingAnchor.constraint(lessThanOrEqualTo: root.trailingAnchor, constant: -22),
            guidance.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 14),
            guidance.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 22),
            guidance.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -22),
            scroll.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 22),
            scroll.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -22),
            scroll.bottomAnchor.constraint(equalTo: buttons.topAnchor, constant: -14),
            buttons.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 22),
            buttons.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -22),
            buttons.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -18)
        ]
        if let audioView {
            constraints.append(contentsOf: [
                audioView.topAnchor.constraint(equalTo: guidance.bottomAnchor, constant: 12),
                audioView.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 22),
                audioView.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -22),
                scroll.topAnchor.constraint(equalTo: audioView.bottomAnchor, constant: 12)
            ])
        } else {
            constraints.append(
                scroll.topAnchor.constraint(equalTo: guidance.bottomAnchor, constant: 12)
            )
        }
        NSLayoutConstraint.activate(constraints)
        controller.view = root

        let window = NSWindow(contentViewController: controller)
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.setContentSize(NSSize(width: 600, height: audioView != nil ? 540 : 460))
        window.minSize = NSSize(width: 520, height: 340)
        DevTypeTheme.styleWindow(window, title: LocalizationManager.shared.s("activity.recovery.title"))
        window.center()
        window.isReleasedWhenClosed = false

        super.init(window: window)
        footerButtonBar = buttons
        copy.target = self
        copy.action = #selector(copyTranscript)
        copy.keyEquivalent = "\r"
        insert.target = self
        insert.action = #selector(insertIntoPreviousApp)
        delete.target = self
        delete.action = #selector(deleteTranscript)
        close.target = self
        close.action = #selector(closeWindow)
        close.keyEquivalent = "\u{1b}"

        audioView?.onRetranscriptionStateChanged = { [weak self] _ in
            self?.updateActionButtonStates()
        }
        audioView?.onRetranscriptionSucceeded = { [weak self] result in
            self?.handleRetranscriptionSucceeded(result)
        }

        updateActionButtonStates()
        rebuildKeyViewLoop()

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(windowDidClose),
            name: NSWindow.willCloseNotification,
            object: window
        )
    }

    private func updateActionButtonStates() {
        let hasText = !text.isEmpty
        let isRetranscribing = audioRecoveryView?.isRetranscribing ?? false
        copyButton.isEnabled = hasText
        insertButton.isEnabled = hasText
        deleteButton.isEnabled = !isRetranscribing
    }

    private func rebuildKeyViewLoop() {
        let audioSections = audioRecoveryView?.focusableSections ?? []
        let preferredInitial: NSView
        if text.isEmpty, let firstAudioControl = audioSections.flatMap({ $0 }).first(where: { !$0.isHidden && $0.isEnabled }) {
            preferredInitial = firstAudioControl
        } else {
            preferredInitial = transcriptTextView
        }
        keyViewLoopCoordinator.update(
            sections: audioSections + [[transcriptTextView], [deleteButton, closeButton, insertButton, copyButton]],
            in: window,
            preferredInitialFirstResponder: preferredInitial
        )
    }

    private func handleRetranscriptionSucceeded(_ result: VoiceSessionCoordinator.RetranscriptionResult) {
        let updatedText = result.finalTranscript.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !updatedText.isEmpty else { return }
        text = updatedText
        transcriptTextView.string = updatedText
        let presentation = RecoveredDictationPresentation(
            characterCount: updatedText.count,
            recordedAt: session.snapshot.createdAt,
            localization: loc
        )
        guidanceLabel.stringValue = presentation.guidance
        updateActionButtonStates()
        rebuildKeyViewLoop()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit { NotificationCenter.default.removeObserver(self) }

    @objc private func copyTranscript() {
        guard !text.isEmpty else { return }
        if PasteboardBroker.shared.writeUserClipboardString(text) {
            ToastPanel.show(loc.s("activity.recovery.copied"), symbol: "doc.on.doc")
        } else {
            DevTypeAlert.warn(
                title: loc.s("activity.recovery.copyFailed.title"),
                message: loc.s("activity.recovery.copyFailed.message"),
                window: window
            )
        }
    }

    @objc private func insertIntoPreviousApp() {
        guard !text.isEmpty else { return }
        let preflight = preflightEvaluator()
        if let refusal = preflight.refusalMessage(localization: loc) {
            ToastPanel.show(refusal, symbol: "exclamationmark.triangle.fill", preempt: true)
            return
        }

        if let onInsertAction {
            close()
            onInsertAction(session, text)
            return
        }

        guard let targetApp = Self.resolvePreviousExternalApp(fallback: capturedTargetApp) else {
            ToastPanel.show(
                loc.s("activity.recovery.noPreviousApp"),
                symbol: "exclamationmark.triangle.fill",
                preempt: true
            )
            return
        }

        let session = self.session
        let text = self.text
        let loc = self.loc
        close()

        if targetApp.processIdentifier != NSWorkspace.shared.frontmostApplication?.processIdentifier {
            targetApp.activate()
        }

        let lease = TargetLease(
            bundleIdentifier: targetApp.bundleIdentifier,
            processIdentifier: targetApp.processIdentifier
        )

        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 120_000_000)
            VoiceInsertionService.shared.beginSession(targetLease: lease)
            let receipt = await VoiceInsertionService.shared.deliver(
                text: text,
                targetLease: lease,
                sessionID: session.id,
                generation: session.snapshot.generation
            )
            switch receipt.evidenceQuality {
            case .verifiedDirectAX, .settledUnverifiedPaste, .clipboardOnly:
                if !session.isDelivered {
                    do {
                        try VoiceSessionStore.shared.saveDeliveryReceipt(receipt, for: session.id)
                    } catch {
                        DevTypeLog.store.error(
                            "[Voice] could not persist recovery delivery receipt \(DevTypeLog.errorMetadata(error), privacy: .public)"
                        )
                    }
                    Self.removeActivityEvents(for: session.id)
                }
                ToastPanel.show(
                    loc.s("activity.recovery.inserted"),
                    symbol: "checkmark.circle.fill"
                )
            case .targetMismatch, .secureInputRefused, .permissionDenied, .timedOut, .cancelled, .failed:
                ToastPanel.show(
                    loc.s("voice.recovery.insertFailed"),
                    symbol: "exclamationmark.triangle.fill",
                    preempt: true
                )
            }
        }
    }

    @objc private func deleteTranscript() {
        DevTypeAlert.confirm(
            title: loc.s("activity.recovery.delete.title"),
            message: loc.s("activity.recovery.delete.message"),
            confirmTitle: loc.s("common.delete"),
            cancelTitle: loc.s("common.cancel"),
            destructive: true,
            style: .warning,
            window: window
        ) { [weak self] in
            self?.performConfirmedDeletion()
        }
    }

    @discardableResult
    func performConfirmedDeletion() -> Bool {
        guard discardHandler(session) else {
            DevTypeAlert.warn(
                title: loc.s("activity.recovery.deleteFailed.title"),
                message: loc.s("activity.recovery.deleteFailed.message"),
                window: window
            )
            return false
        }
        if let activityEventID {
            removeActivityEventHandler(activityEventID)
        } else {
            Self.removeActivityEvents(for: session.id)
        }
        announcer(loc.s("activity.recovery.announced.deleted"), .medium)
        close()
        return true
    }

    @objc private func closeWindow() { close() }

    @objc private func windowDidClose() {
        audioRecoveryView?.stopAndCleanup()
        Self.controllers.removeValue(forKey: session.id.description)
    }

    private static func resolvePreviousExternalApp(
        fallback: NSRunningApplication? = nil
    ) -> NSRunningApplication? {
        let ownPID = ProcessInfo.processInfo.processIdentifier
        if let frontmost = NSWorkspace.shared.frontmostApplication,
           frontmost.processIdentifier != ownPID,
           !frontmost.isTerminated {
            return frontmost
        }
        if let fallback, fallback.processIdentifier != ownPID, !fallback.isTerminated {
            return fallback
        }
        if let descriptor = LastExternalAppTracker.shared.lastExternalApp {
            return NSRunningApplication
                .runningApplications(withBundleIdentifier: descriptor.bundleIdentifier)
                .first(where: { !$0.isTerminated && $0.processIdentifier != ownPID })
        }
        return nil
    }

    private static func removeActivityEvents(for sessionID: VoiceSessionID) {
        let reference = sessionID.description
        for event in ActivityHistoryStore.shared.recentEvents() where event.referenceID == reference {
            _ = ActivityHistoryStore.shared.remove(id: event.id)
        }
    }
}
