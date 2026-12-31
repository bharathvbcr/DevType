import AppKit
import ExpanderEngine

extension Notification.Name {
    /// Posted when live voice dictation is about to start so any active history audio
    /// playback stops immediately and in-flight re-transcription cancels cleanly.
    static let devTypeVoiceLiveDictationWillStart = Notification.Name(
        "devtype.voice.liveDictation.willStart"
    )

    /// Posted after sessions are deleted outside the History window (e.g. the Recent
    /// Dictations menu's Clear), so an open History window reloads instead of showing
    /// sessions that no longer exist.
    static let devTypeDictationHistoryDidChange = Notification.Name(
        "devtype.voice.dictationHistory.didChange"
    )
}

/// Searchable master-detail browser for persisted dictation sessions (both delivered and
/// undelivered), with built-in `AVAudioPlayer` playback, non-destructive offline
/// re-transcription, and audio/session deletion.
@MainActor
final class DictationHistoryWindowController: AccessibleWindowController,
    NSTableViewDataSource,
    NSTableViewDelegate,
    NSSearchFieldDelegate {

    private static var sharedController: DictationHistoryWindowController?

    static func show(selecting sessionID: VoiceSessionID? = nil) {
        let controller: DictationHistoryWindowController
        if let existing = sharedController, existing.window != nil {
            controller = existing
            controller.reloadHistory(preservingSelection: sessionID)
        } else {
            controller = DictationHistoryWindowController()
            sharedController = controller
            controller.reloadHistory(preservingSelection: sessionID)
        }
        controller.orderFrontAndFocus(context: "DictationHistory")
        NSApp.activate(ignoringOtherApps: true)
    }

    static func stopActivePlayback() {
        sharedController?.handleLiveDictationWillStart()
    }

    // MARK: - Dependencies

    private let recoveryService: VoiceRecoveryService
    private let baseDirectory: URL?
    let audioRecoveryView: VoiceAudioRecoveryView
    var audioPlayer: DictationAudioPlayer { audioRecoveryView.audioPlayer }
    private let clipboardWriter: (String) -> Bool
    private let preflightEvaluator: () -> VoiceRecoveryInsertPreflight
    private let onInsertHandler: (@MainActor (RecoverableVoiceSession, String) -> Void)?
    private let loc: LocalizationManager
    private let accessibilityCoordinator: VoiceWindowAccessibilityCoordinator

    // MARK: - State

    private(set) var sessions: [RecoverableVoiceSession] = []
    private(set) var selectedSession: RecoverableVoiceSession?
    private var currentQuery: String = ""
    private var capturedTargetApp: NSRunningApplication?
    private var isRetranscribing: Bool { audioRecoveryView.isRetranscribing }
    private var windowCloseObserver: NSObjectProtocol?
    private var historyChangeObserver: NSObjectProtocol?

    // MARK: - UI Controls

    let searchField = DevTypeTheme.makeSearchField()
    let tableView = NSTableView()
    private let listEmptyLabel = DevTypeTheme.makeLabel(
        "",
        style: .footnote,
        color: DevTypeTheme.textTertiary,
        wrapping: true
    )

    private let detailContainer = NSView()
    private let detailEmptyLabel = DevTypeTheme.makeLabel(
        "",
        style: .footnote,
        color: DevTypeTheme.textTertiary,
        wrapping: true
    )
    private let detailTimestampLabel = DevTypeTheme.makeLabel(
        "",
        style: .headline,
        weight: .semibold,
        color: DevTypeTheme.textPrimary
    )
    private let detailStatusPill = PillBadgeView(text: "", tint: DevTypeTheme.statusGreen, showsDot: true)
    private let detailMetaLabel = DevTypeTheme.makeLabel(
        "",
        style: .caption2,
        color: DevTypeTheme.textSecondary,
        wrapping: true
    )

    // Audio playback & re-transcription controls forwarded from VoiceAudioRecoveryView
    var playPauseButton: NSButton { audioRecoveryView.playPauseButton }
    var scrubSlider: NSSlider { audioRecoveryView.scrubSlider }
    var playbackTimeLabel: NSTextField { audioRecoveryView.playbackTimeLabel }
    var enginePopup: NSPopUpButton { audioRecoveryView.enginePopup }
    var tonePopup: NSPopUpButton { audioRecoveryView.tonePopup }
    var retranscribeButton: CapsuleButton? { audioRecoveryView.retranscribeButton }

    // Transcript body
    let transcriptTextView = NSTextView()

    // Footer actions
    private(set) var deleteAudioButton: CapsuleButton?
    private(set) var deleteSessionButton: CapsuleButton?
    private(set) var copyButton: CapsuleButton?
    private(set) var insertButton: CapsuleButton?
    private var footerButtonBar: AdaptiveButtonBar?

    var retranscribeFlowRowForTesting: AdaptiveFlowRow? { audioRecoveryView.retranscribeFlowRow }
    var footerButtonBarForTesting: AdaptiveButtonBar? { footerButtonBar }

    override var keyViewLoopSections: [[NSView]] {
        [[searchField, tableView]]
            + audioRecoveryView.focusableSections
            + [
                [transcriptTextView],
                ([deleteAudioButton, deleteSessionButton, copyButton, insertButton] as [NSView?]).compactMap { $0 }
            ]
    }

    override var preferredInitialFocusView: NSView? {
        searchField
    }

    // MARK: - Init

    init(
        recoveryService: VoiceRecoveryService = .shared,
        baseDirectory: URL? = nil,
        audioPlayer: DictationAudioPlayer? = nil,
        retranscribeHandler: (@Sendable (
            RecoverableVoiceSession,
            TranscriptionEngine,
            DictationTone
        ) async throws -> VoiceSessionCoordinator.RetranscriptionResult)? = nil,
        clipboardWriter: @escaping (String) -> Bool = {
            PasteboardBroker.shared.writeUserClipboardString($0)
        },
        preflightEvaluator: @escaping () -> VoiceRecoveryInsertPreflight = {
            VoiceRecoveryInsertPreflight.evaluate()
        },
        onInsertHandler: (@MainActor (RecoverableVoiceSession, String) -> Void)? = nil,
        localization: LocalizationManager = .shared,
        accessibilityCoordinator: VoiceWindowAccessibilityCoordinator? = nil
    ) {
        self.recoveryService = recoveryService
        self.baseDirectory = baseDirectory
        let resolvedAccessibilityCoordinator = accessibilityCoordinator
            ?? VoiceWindowAccessibilityCoordinator(localization: localization)
        self.accessibilityCoordinator = resolvedAccessibilityCoordinator
        self.audioRecoveryView = VoiceAudioRecoveryView(
            style: .standard,
            audioPlayer: audioPlayer,
            retranscribeHandler: retranscribeHandler,
            localization: localization,
            accessibilityCoordinator: resolvedAccessibilityCoordinator
        )
        self.clipboardWriter = clipboardWriter
        self.preflightEvaluator = preflightEvaluator
        self.onInsertHandler = onInsertHandler
        self.loc = localization

        let frontmost = NSWorkspace.shared.frontmostApplication
        if frontmost?.processIdentifier != ProcessInfo.processInfo.processIdentifier {
            self.capturedTargetApp = frontmost
        }

        let contentController = NSViewController()
        let window = NSWindow(contentViewController: contentController)
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.setContentSize(NSSize(width: 860, height: 560))
        window.minSize = NSSize(width: 680, height: 440)
        DevTypeTheme.styleWindow(window, title: localization.s("voice.history.title"))
        window.dtRestoreFrame(named: "DevTypeDictationHistoryWindow")
        window.isReleasedWhenClosed = false

        super.init(window: window)

        contentController.view = buildRootView()
        bindAudioRecoveryView()
        installObservers(for: window)
        reloadHistory()
        rebuildKeyViewLoop()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        if let windowCloseObserver {
            NotificationCenter.default.removeObserver(windowCloseObserver)
        }
        if let historyChangeObserver {
            NotificationCenter.default.removeObserver(historyChangeObserver)
        }
    }

    // MARK: - Observers

    private func installObservers(for window: NSWindow) {
        historyChangeObserver = NotificationCenter.default.addObserver(
            forName: .devTypeDictationHistoryDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.reloadHistory()
            }
        }

        windowCloseObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification,
            object: window,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleWindowWillClose()
            }
        }
    }

    private func bindAudioRecoveryView() {
        audioRecoveryView.onRetranscriptionStateChanged = { [weak self] _ in
            self?.updateActionButtonStates()
        }
        audioRecoveryView.onRetranscriptionSucceeded = { [weak self] result in
            guard let self, let sessionID = self.selectedSession?.id else { return }
            self.reloadHistory(preservingSelection: sessionID)
            self.transcriptTextView.string = result.finalTranscript.text
            self.updateActionButtonStates()
        }
    }

    func handleLiveDictationWillStart() {
        audioRecoveryView.handleLiveDictationWillStart()
    }

    func handleWindowWillClose() {
        audioRecoveryView.stopAndCleanup()
        accessibilityCoordinator.reset()
        if Self.sharedController === self {
            Self.sharedController = nil
        }
    }

    // MARK: - Layout

    private func buildRootView() -> NSView {
        let root = ThemedSurfaceView(background: { DevTypeTheme.windowBackground })

        let splitView = NSSplitView()
        splitView.isVertical = true
        splitView.dividerStyle = .thin
        splitView.translatesAutoresizingMaskIntoConstraints = false

        let listPane = buildListPane()
        let detailPane = buildDetailPane()
        splitView.addArrangedSubview(listPane)
        splitView.addArrangedSubview(detailPane)
        splitView.setHoldingPriority(.defaultLow, forSubviewAt: 0)
        splitView.setHoldingPriority(.defaultLow, forSubviewAt: 1)

        root.addSubview(splitView)
        NSLayoutConstraint.activate([
            listPane.widthAnchor.constraint(greaterThanOrEqualToConstant: 240),
            detailPane.widthAnchor.constraint(greaterThanOrEqualToConstant: 420),

            splitView.topAnchor.constraint(equalTo: root.topAnchor, constant: 34),
            splitView.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            splitView.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            splitView.bottomAnchor.constraint(equalTo: root.bottomAnchor)
        ])

        return root
    }

    private func buildListPane() -> NSView {
        let pane = NSView()
        pane.translatesAutoresizingMaskIntoConstraints = false

        searchField.translatesAutoresizingMaskIntoConstraints = false
        searchField.placeholderString = loc.s("voice.history.searchPlaceholder")
        searchField.delegate = self
        searchField.sendsSearchStringImmediately = true
        searchField.setAccessibilityLabel(loc.s("voice.history.searchPlaceholder"))

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("DictationSessionColumn"))
        column.resizingMask = .autoresizingMask
        tableView.addTableColumn(column)
        tableView.headerView = nil
        tableView.dtBindRowHeight(base: 60)
        tableView.backgroundColor = .clear
        tableView.selectionHighlightStyle = .regular
        tableView.usesAutomaticRowHeights = false
        tableView.dataSource = self
        tableView.delegate = self
        tableView.setAccessibilityLabel(loc.s("voice.history.list.ax"))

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
        scroll.documentView = tableView

        listEmptyLabel.translatesAutoresizingMaskIntoConstraints = false
        listEmptyLabel.alignment = .center
        listEmptyLabel.isHidden = true

        pane.addSubview(searchField)
        pane.addSubview(scroll)
        pane.addSubview(listEmptyLabel)

        NSLayoutConstraint.activate([
            searchField.topAnchor.constraint(equalTo: pane.topAnchor, constant: 12),
            searchField.leadingAnchor.constraint(equalTo: pane.leadingAnchor, constant: 14),
            searchField.trailingAnchor.constraint(equalTo: pane.trailingAnchor, constant: -14),

            scroll.topAnchor.constraint(equalTo: searchField.bottomAnchor, constant: 10),
            scroll.leadingAnchor.constraint(equalTo: pane.leadingAnchor, constant: 14),
            scroll.trailingAnchor.constraint(equalTo: pane.trailingAnchor, constant: -14),
            scroll.bottomAnchor.constraint(equalTo: pane.bottomAnchor, constant: -14),

            listEmptyLabel.centerXAnchor.constraint(equalTo: scroll.centerXAnchor),
            listEmptyLabel.centerYAnchor.constraint(equalTo: scroll.centerYAnchor),
            listEmptyLabel.leadingAnchor.constraint(greaterThanOrEqualTo: scroll.leadingAnchor, constant: 16),
            listEmptyLabel.trailingAnchor.constraint(lessThanOrEqualTo: scroll.trailingAnchor, constant: -16)
        ])

        return pane
    }

    private func buildDetailPane() -> NSView {
        let pane = NSView()
        pane.translatesAutoresizingMaskIntoConstraints = false

        detailEmptyLabel.translatesAutoresizingMaskIntoConstraints = false
        detailEmptyLabel.alignment = .center
        detailEmptyLabel.stringValue = loc.s("voice.history.selectPrompt")

        detailContainer.translatesAutoresizingMaskIntoConstraints = false

        // Header row: timestamp + delivery status pill
        detailTimestampLabel.translatesAutoresizingMaskIntoConstraints = false
        detailStatusPill.translatesAutoresizingMaskIntoConstraints = false
        detailMetaLabel.translatesAutoresizingMaskIntoConstraints = false

        let headerTopRow = NSStackView(views: [detailTimestampLabel, detailStatusPill])
        headerTopRow.orientation = .horizontal
        headerTopRow.alignment = .centerY
        headerTopRow.spacing = 10
        headerTopRow.translatesAutoresizingMaskIntoConstraints = false

        // Transcript viewer
        transcriptTextView.isEditable = false
        transcriptTextView.isSelectable = true
        transcriptTextView.isRichText = false
        transcriptTextView.dtBindFont(style: .body)
        transcriptTextView.textColor = DevTypeTheme.textPrimary
        transcriptTextView.backgroundColor = .clear
        transcriptTextView.textContainerInset = NSSize(width: 10, height: 10)
        transcriptTextView.minSize = NSSize(width: 0, height: 0)
        transcriptTextView.maxSize = NSSize(
            width: CGFloat.greatestFiniteMagnitude,
            height: CGFloat.greatestFiniteMagnitude
        )
        transcriptTextView.isVerticallyResizable = true
        transcriptTextView.isHorizontallyResizable = false
        transcriptTextView.autoresizingMask = [.width]
        transcriptTextView.textContainer?.containerSize = NSSize(
            width: 440,
            height: CGFloat.greatestFiniteMagnitude
        )
        transcriptTextView.textContainer?.widthTracksTextView = true
        transcriptTextView.setAccessibilityLabel(loc.s("activity.recovery.transcript"))

        let transcriptScroll = ThemedScrollView(
            border: { DevTypeTheme.hairline },
            borderWidth: 1,
            cornerRadius: DevTypeTheme.Radius.control,
            observesDisplayOptions: true
        )
        transcriptScroll.translatesAutoresizingMaskIntoConstraints = false
        transcriptScroll.hasVerticalScroller = true
        transcriptScroll.autohidesScrollers = true
        transcriptScroll.borderType = .noBorder
        transcriptScroll.drawsBackground = false
        transcriptScroll.documentView = transcriptTextView

        // Footer actions
        let deleteAudioBtn = CapsuleButton(
            title: loc.s("voice.history.deleteAudio"),
            symbol: "waveform.slash",
            style: .secondary,
            target: self,
            action: #selector(deleteAudioTapped)
        )
        deleteAudioBtn.controlSize = .small
        self.deleteAudioButton = deleteAudioBtn

        let deleteSessionBtn = CapsuleButton(
            title: loc.s("voice.history.deleteSession"),
            symbol: "trash",
            style: .destructive,
            target: self,
            action: #selector(deleteSessionTapped)
        )
        deleteSessionBtn.controlSize = .small
        self.deleteSessionButton = deleteSessionBtn

        let copyBtn = CapsuleButton(
            title: loc.s("common.copy"),
            symbol: "doc.on.doc",
            style: .secondary,
            target: self,
            action: #selector(copyTapped)
        )
        copyBtn.controlSize = .small
        self.copyButton = copyBtn

        let insertBtn = CapsuleButton(
            title: loc.s("voice.recovery.insertHere"),
            symbol: "text.insert",
            style: .primary,
            target: self,
            action: #selector(insertTapped)
        )
        insertBtn.controlSize = .small
        self.insertButton = insertBtn

        let footerBar = AdaptiveButtonBar(
            leadingButtons: [deleteAudioBtn, deleteSessionBtn],
            trailingButtons: [copyBtn, insertBtn],
            horizontalSpacing: 8,
            groupSpacing: 12,
            rowSpacing: 8
        )
        footerButtonBar = footerBar

        detailContainer.addSubview(headerTopRow)
        detailContainer.addSubview(detailMetaLabel)
        detailContainer.addSubview(audioRecoveryView)
        detailContainer.addSubview(transcriptScroll)
        detailContainer.addSubview(footerBar)

        NSLayoutConstraint.activate([
            headerTopRow.topAnchor.constraint(equalTo: detailContainer.topAnchor, constant: 14),
            headerTopRow.leadingAnchor.constraint(equalTo: detailContainer.leadingAnchor, constant: 18),
            headerTopRow.trailingAnchor.constraint(lessThanOrEqualTo: detailContainer.trailingAnchor, constant: -18),

            detailMetaLabel.topAnchor.constraint(equalTo: headerTopRow.bottomAnchor, constant: 4),
            detailMetaLabel.leadingAnchor.constraint(equalTo: detailContainer.leadingAnchor, constant: 18),
            detailMetaLabel.trailingAnchor.constraint(equalTo: detailContainer.trailingAnchor, constant: -18),

            audioRecoveryView.topAnchor.constraint(equalTo: detailMetaLabel.bottomAnchor, constant: 12),
            audioRecoveryView.leadingAnchor.constraint(equalTo: detailContainer.leadingAnchor, constant: 18),
            audioRecoveryView.trailingAnchor.constraint(equalTo: detailContainer.trailingAnchor, constant: -18),

            transcriptScroll.topAnchor.constraint(equalTo: audioRecoveryView.bottomAnchor, constant: 10),
            transcriptScroll.leadingAnchor.constraint(equalTo: detailContainer.leadingAnchor, constant: 18),
            transcriptScroll.trailingAnchor.constraint(equalTo: detailContainer.trailingAnchor, constant: -18),
            transcriptScroll.bottomAnchor.constraint(equalTo: footerBar.topAnchor, constant: -14),

            footerBar.leadingAnchor.constraint(equalTo: detailContainer.leadingAnchor, constant: 18),
            footerBar.trailingAnchor.constraint(equalTo: detailContainer.trailingAnchor, constant: -18),
            footerBar.bottomAnchor.constraint(equalTo: detailContainer.bottomAnchor, constant: -16)
        ])

        pane.addSubview(detailContainer)
        pane.addSubview(detailEmptyLabel)

        NSLayoutConstraint.activate([
            detailContainer.topAnchor.constraint(equalTo: pane.topAnchor),
            detailContainer.leadingAnchor.constraint(equalTo: pane.leadingAnchor),
            detailContainer.trailingAnchor.constraint(equalTo: pane.trailingAnchor),
            detailContainer.bottomAnchor.constraint(equalTo: pane.bottomAnchor),

            detailEmptyLabel.centerXAnchor.constraint(equalTo: pane.centerXAnchor),
            detailEmptyLabel.centerYAnchor.constraint(equalTo: pane.centerYAnchor),
            detailEmptyLabel.leadingAnchor.constraint(greaterThanOrEqualTo: pane.leadingAnchor, constant: 24),
            detailEmptyLabel.trailingAnchor.constraint(lessThanOrEqualTo: pane.trailingAnchor, constant: -24)
        ])

        return pane
    }

    // MARK: - Data Loading & Selection

    func reloadHistory(preservingSelection preferredID: VoiceSessionID? = nil) {
        let targetID = preferredID ?? selectedSession?.id
        sessions = recoveryService.recentHistory(
            query: currentQuery,
            baseDirectory: baseDirectory
        )
        tableView.reloadData()

        if sessions.isEmpty {
            listEmptyLabel.stringValue = currentQuery.isEmpty
                ? loc.s("voice.history.empty")
                : loc.s("voice.history.noMatches")
            listEmptyLabel.isHidden = false
            selectSession(nil)
            return
        }

        listEmptyLabel.isHidden = true
        if let targetID, let index = sessions.firstIndex(where: { $0.id == targetID }) {
            tableView.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
            selectSession(sessions[index])
        } else {
            tableView.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
            selectSession(sessions[0])
        }
    }

    func applySearchQuery(_ query: String) {
        currentQuery = query
        reloadHistory()
        accessibilityCoordinator.announceSearchResults(count: sessions.count)
    }

    func selectSession(_ session: RecoverableVoiceSession?) {
        let didChangeSession = selectedSession?.id != session?.id
        selectedSession = session

        guard let session else {
            audioRecoveryView.configure(session: nil)
            detailContainer.isHidden = true
            detailEmptyLabel.isHidden = false
            return
        }

        detailContainer.isHidden = false
        detailEmptyLabel.isHidden = true

        let formatter = Self.timestampFormatter(localization: loc)
        detailTimestampLabel.stringValue = formatter.string(from: session.snapshot.createdAt)
        detailStatusPill.update(
            text: loc.s(session.isDelivered ? "voice.history.status.delivered" : "voice.history.status.undelivered"),
            tint: session.isDelivered ? DevTypeTheme.statusGreen : DevTypeTheme.statusOrange
        )

        var metaParts: [String] = [
            session.snapshot.effectiveSpeechProvider.displayName,
            loc.s(session.snapshot.toneCategory.localizationKey)
        ]
        if let bundleID = session.snapshot.targetLease.bundleIdentifier, !bundleID.isEmpty {
            metaParts.append(bundleID)
        }
        detailMetaLabel.stringValue = metaParts.joined(separator: " · ")

        let text = VoiceRecoveryService.recoveredText(session)
        transcriptTextView.string = text.isEmpty ? loc.s("voice.history.noTranscript") : text

        audioRecoveryView.configure(session: session, resetAudio: didChangeSession)
        updateActionButtonStates()
    }

    private func updateActionButtonStates() {
        let hasSession = selectedSession != nil
        let hasAudio = selectedSession?.audioFileURL != nil
        let hasText = selectedSession.map { !VoiceRecoveryService.recoveredText($0).isEmpty } ?? false

        audioRecoveryView.updateControlStates()
        deleteAudioButton?.isEnabled = hasAudio && !isRetranscribing
        deleteSessionButton?.isEnabled = hasSession && !isRetranscribing
        copyButton?.isEnabled = hasText
        insertButton?.isEnabled = hasText
    }

    // MARK: - Copy, Insert, Delete Actions

    @objc private func copyTapped() {
        guard let session = selectedSession else { return }
        let text = VoiceRecoveryService.recoveredText(session)
        guard !text.isEmpty else { return }
        if clipboardWriter(text) {
            ToastPanel.show(loc.s("activity.recovery.copied"), symbol: "doc.on.doc.fill")
        } else {
            DevTypeAlert.warn(
                title: loc.s("activity.recovery.copyFailed.title"),
                message: loc.s("activity.recovery.copyFailed.message"),
                window: window
            )
        }
    }

    @objc private func insertTapped() {
        guard let session = selectedSession else { return }
        let text = VoiceRecoveryService.recoveredText(session)
        guard !text.isEmpty else { return }

        let preflight = preflightEvaluator()
        if let refusal = preflight.refusalMessage(localization: loc) {
            ToastPanel.show(refusal, symbol: "exclamationmark.triangle.fill", preempt: true)
            return
        }

        if let onInsertHandler {
            onInsertHandler(session, text)
            return
        }

        let targetApp: NSRunningApplication? = {
            if let bundleID = session.snapshot.targetLease.bundleIdentifier,
               let running = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first {
                return running
            }
            return capturedTargetApp
        }()

        if let targetApp, targetApp.processIdentifier != NSWorkspace.shared.frontmostApplication?.processIdentifier {
            targetApp.activate()
        }

        let lease = TargetLease(
            bundleIdentifier: targetApp?.bundleIdentifier,
            processIdentifier: targetApp?.processIdentifier ?? 0
        )

        Task { @MainActor [weak self] in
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
                            "[Voice] could not persist history delivery receipt \(DevTypeLog.errorMetadata(error), privacy: .public)"
                        )
                    }
                    Self.removeActivityEvents(for: session.id)
                }
                ToastPanel.show(
                    self?.loc.s("voice.hud.status.inserted") ?? "Inserted",
                    symbol: "checkmark.circle.fill"
                )
                self?.reloadHistory(preservingSelection: session.id)
            case .targetMismatch, .secureInputRefused, .permissionDenied, .timedOut, .cancelled, .failed:
                ToastPanel.show(
                    self?.loc.s("voice.recovery.insertFailed") ?? "",
                    symbol: "exclamationmark.triangle.fill",
                    preempt: true
                )
            }
        }
    }

    @objc private func deleteAudioTapped() {
        guard let session = selectedSession, session.audioFileURL != nil else { return }
        DevTypeAlert.confirm(
            title: loc.s("voice.history.deleteAudio.title"),
            message: loc.s("voice.history.deleteAudio.message"),
            confirmTitle: loc.s("voice.history.deleteAudio"),
            cancelTitle: loc.s("common.cancel"),
            destructive: true,
            style: .warning,
            window: window
        ) { [weak self] in
            self?.performDeleteAudio(for: session)
        }
    }

    @discardableResult
    func performDeleteAudio(for session: RecoverableVoiceSession) -> Bool {
        audioPlayer.stop()
        cancelRetranscription()
        guard recoveryService.discardAudio(for: session) else {
            DevTypeAlert.warn(
                title: loc.s("voice.history.deleteAudioFailed.title"),
                message: loc.s("voice.history.deleteAudioFailed.message"),
                window: window
            )
            return false
        }
        reloadHistory(preservingSelection: session.id)
        return true
    }

    @objc private func deleteSessionTapped() {
        guard let session = selectedSession else { return }
        DevTypeAlert.confirm(
            title: loc.s("activity.recovery.delete.title"),
            message: loc.s("activity.recovery.delete.message"),
            confirmTitle: loc.s("common.delete"),
            cancelTitle: loc.s("common.cancel"),
            destructive: true,
            style: .warning,
            window: window
        ) { [weak self] in
            self?.performDeleteSession(session)
        }
    }

    @discardableResult
    func performDeleteSession(_ session: RecoverableVoiceSession) -> Bool {
        audioPlayer.stop()
        cancelRetranscription()
        guard recoveryService.discard(session) else {
            DevTypeAlert.warn(
                title: loc.s("activity.recovery.deleteFailed.title"),
                message: loc.s("activity.recovery.deleteFailed.message"),
                window: window
            )
            return false
        }
        Self.removeActivityEvents(for: session.id)
        reloadHistory()
        return true
    }

    // MARK: - NSTableViewDataSource & NSTableViewDelegate

    func numberOfRows(in tableView: NSTableView) -> Int {
        sessions.count
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard sessions.indices.contains(row) else { return nil }
        let session = sessions[row]
        let identifier = NSUserInterfaceItemIdentifier("DictationHistoryRowView")
        let cell = (tableView.makeView(withIdentifier: identifier, owner: self) as? DictationHistoryRowView)
            ?? DictationHistoryRowView(identifier: identifier)
        let formatter = Self.timestampFormatter(localization: loc)
        let rawPreview = VoiceRecoveryService.recoveredText(session)
        let preview = rawPreview.isEmpty ? loc.s("voice.history.audioOnlyPreview") : rawPreview
        cell.configure(
            timestamp: formatter.string(from: session.snapshot.createdAt),
            preview: preview,
            hasAudio: session.audioFileURL != nil,
            isDelivered: session.isDelivered,
            statusText: loc.s(session.isDelivered ? "voice.history.status.delivered" : "voice.history.status.undelivered"),
            loc: loc
        )
        return cell
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        let row = tableView.selectedRow
        guard sessions.indices.contains(row) else {
            selectSession(nil)
            return
        }
        selectSession(sessions[row])
    }

    // MARK: - NSSearchFieldDelegate

    func controlTextDidChange(_ obj: Notification) {
        guard let field = obj.object as? NSSearchField, field === searchField else { return }
        applySearchQuery(field.stringValue)
    }

    // MARK: - Helpers

    private static func timestampFormatter(localization: LocalizationManager) -> DateFormatter {
        let code = localization.effectiveLanguageCode()
        return LocalizedFormatterCache.shared.formatter(
            kind: "voice.history.timestamp",
            languageCode: code
        ) {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: code)
            formatter.dateStyle = .short
            formatter.timeStyle = .short
            return formatter
        }
    }

    private static func removeActivityEvents(for sessionID: VoiceSessionID) {
        let reference = sessionID.description
        for event in ActivityHistoryStore.shared.recentEvents() where event.referenceID == reference {
            _ = ActivityHistoryStore.shared.remove(id: event.id)
        }
    }
}

// MARK: - Master List Row View

private final class DictationHistoryRowView: NSTableCellView {
    private let timestampLabel = DevTypeTheme.makeLabel(
        "",
        style: .caption2,
        weight: .semibold,
        color: DevTypeTheme.textPrimary
    )
    private let audioIndicator = NSImageView()
    private let statusLabel = DevTypeTheme.makeLabel(
        "",
        style: .micro,
        weight: .medium,
        color: DevTypeTheme.textSecondary
    )
    private let previewLabel = DevTypeTheme.makeLabel(
        "",
        style: .caption2,
        color: DevTypeTheme.textSecondary
    )

    init(identifier: NSUserInterfaceItemIdentifier) {
        super.init(frame: .zero)
        self.identifier = identifier

        timestampLabel.translatesAutoresizingMaskIntoConstraints = false
        audioIndicator.translatesAutoresizingMaskIntoConstraints = false
        audioIndicator.image = NSImage(systemSymbolName: "waveform", accessibilityDescription: nil)
        audioIndicator.contentTintColor = DevTypeTheme.accent
        audioIndicator.dtSetAccessibilityElement(false)
        statusLabel.translatesAutoresizingMaskIntoConstraints = false

        previewLabel.translatesAutoresizingMaskIntoConstraints = false
        previewLabel.lineBreakMode = .byTruncatingTail
        previewLabel.maximumNumberOfLines = 1

        let topRow = NSStackView(views: [timestampLabel, audioIndicator, statusLabel])
        topRow.orientation = .horizontal
        topRow.alignment = .centerY
        topRow.spacing = 6
        topRow.translatesAutoresizingMaskIntoConstraints = false

        addSubview(topRow)
        addSubview(previewLabel)

        NSLayoutConstraint.activate([
            audioIndicator.widthAnchor.constraint(equalToConstant: 12),
            audioIndicator.heightAnchor.constraint(equalToConstant: 12),

            topRow.topAnchor.constraint(equalTo: topAnchor, constant: 8),
            topRow.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            topRow.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -10),

            previewLabel.topAnchor.constraint(equalTo: topRow.bottomAnchor, constant: 4),
            previewLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            previewLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10)
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(
        timestamp: String,
        preview: String,
        hasAudio: Bool,
        isDelivered: Bool,
        statusText: String,
        loc: LocalizationManager = .shared
    ) {
        timestampLabel.stringValue = timestamp
        audioIndicator.isHidden = !hasAudio
        statusLabel.stringValue = statusText
        statusLabel.textColor = isDelivered ? DevTypeTheme.statusGreen : DevTypeTheme.statusOrange
        previewLabel.stringValue = preview
        dtApplyRowAccessibility(
            VoiceWindowAccessibilityCoordinator.dictationHistoryRowDescriptor(
                timestamp: timestamp,
                preview: preview,
                hasAudio: hasAudio,
                statusText: statusText,
                localization: loc
            )
        )
    }
}
