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
        WindowOrdering.makeKeyAndOrderFront(controller.window, context: "DictationHistory")
        controller.rebuildKeyViewLoop()
        controller.focusInitialControl()
        NSApp.activate(ignoringOtherApps: true)
    }

    static func stopActivePlayback() {
        sharedController?.handleLiveDictationWillStart()
    }

    // MARK: - Dependencies

    private let recoveryService: VoiceRecoveryService
    private let baseDirectory: URL?
    let audioPlayer: DictationAudioPlayer
    private let retranscribeHandler: @Sendable (
        RecoverableVoiceSession,
        TranscriptionEngine,
        DictationTone
    ) async throws -> VoiceSessionCoordinator.RetranscriptionResult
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
    private var retranscriptionTask: Task<Void, Never>?
    private var isRetranscribing = false
    private var liveDictationObserver: NSObjectProtocol?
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

    // Audio playback bar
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

    // Re-transcribe bar
    let enginePopup = DevTypeTheme.makePopUpButton()
    let tonePopup = DevTypeTheme.makePopUpButton()
    private(set) var retranscribeButton: CapsuleButton?
    private let retranscribeSpinner = NSProgressIndicator()
    private let retranscribeStatusLabel = DevTypeTheme.makeLabel(
        "",
        style: .caption2,
        color: DevTypeTheme.textSecondary,
        wrapping: true
    )

    // Transcript body
    let transcriptTextView = NSTextView()

    // Footer actions
    private(set) var deleteAudioButton: CapsuleButton?
    private(set) var deleteSessionButton: CapsuleButton?
    private(set) var copyButton: CapsuleButton?
    private(set) var insertButton: CapsuleButton?

    override var keyViewLoopSections: [[NSView]] {
        [
            [searchField, tableView],
            [playPauseButton, scrubSlider],
            ([enginePopup, tonePopup, retranscribeButton] as [NSView?]).compactMap { $0 },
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
        self.audioPlayer = audioPlayer ?? DictationAudioPlayer()
        self.retranscribeHandler = retranscribeHandler ?? { session, engine, tone in
            try await VoiceSessionCoordinator.shared.retranscribe(
                session: session,
                engine: engine,
                tone: tone
            )
        }
        self.clipboardWriter = clipboardWriter
        self.preflightEvaluator = preflightEvaluator
        self.onInsertHandler = onInsertHandler
        self.loc = localization
        self.accessibilityCoordinator = accessibilityCoordinator
            ?? VoiceWindowAccessibilityCoordinator(localization: localization)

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
        bindAudioPlayer()
        installObservers(for: window)
        reloadHistory()
        rebuildKeyViewLoop()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        if let liveDictationObserver {
            NotificationCenter.default.removeObserver(liveDictationObserver)
        }
        if let windowCloseObserver {
            NotificationCenter.default.removeObserver(windowCloseObserver)
        }
        if let historyChangeObserver {
            NotificationCenter.default.removeObserver(historyChangeObserver)
        }
    }

    // MARK: - Observers

    private func installObservers(for window: NSWindow) {
        liveDictationObserver = NotificationCenter.default.addObserver(
            forName: .devTypeVoiceLiveDictationWillStart,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            // queue: .main runs this on the main thread; stop playback before the post returns,
            // so live capture never starts while history audio is still playing.
            MainActor.assumeIsolated {
                self?.handleLiveDictationWillStart()
            }
        }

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

    private func bindAudioPlayer() {
        audioPlayer.onStateChange = { [weak self] state in
            self?.applyPlaybackState(state)
        }
    }

    func handleLiveDictationWillStart() {
        audioPlayer.stopPlaybackOnly()
        cancelRetranscription()
    }

    func handleWindowWillClose() {
        audioPlayer.stop()
        cancelRetranscription()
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

        // Audio playback bar
        playbackBar.translatesAutoresizingMaskIntoConstraints = false
        playPauseButton.translatesAutoresizingMaskIntoConstraints = false
        playPauseButton.bezelStyle = .texturedRounded
        playPauseButton.image = NSImage(systemSymbolName: "play.fill", accessibilityDescription: loc.s("voice.history.play"))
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
            noAudioLabel.centerYAnchor.constraint(equalTo: playbackBar.centerYAnchor)
        ])

        // Re-transcribe controls row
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

        let retranscribeBtn = CapsuleButton(
            title: loc.s("voice.history.retranscribe"),
            symbol: "arrow.clockwise",
            style: .secondary,
            target: self,
            action: #selector(retranscribeTapped)
        )
        retranscribeBtn.controlSize = .small
        self.retranscribeButton = retranscribeBtn

        retranscribeSpinner.style = .spinning
        retranscribeSpinner.controlSize = .small
        retranscribeSpinner.isDisplayedWhenStopped = false
        retranscribeSpinner.translatesAutoresizingMaskIntoConstraints = false
        retranscribeSpinner.setAccessibilityLabel(loc.s("voice.history.retranscribe.spinner.ax"))

        let retranscribeRow = NSStackView(views: [
            enginePopup,
            tonePopup,
            retranscribeBtn,
            retranscribeSpinner
        ])
        retranscribeRow.orientation = .horizontal
        retranscribeRow.alignment = .centerY
        retranscribeRow.spacing = 8
        retranscribeRow.translatesAutoresizingMaskIntoConstraints = false

        retranscribeStatusLabel.translatesAutoresizingMaskIntoConstraints = false
        retranscribeStatusLabel.isHidden = true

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

        let spacer = NSView()
        spacer.setContentHuggingPriority(NSLayoutConstraint.Priority(1), for: .horizontal)
        spacer.setContentCompressionResistancePriority(NSLayoutConstraint.Priority(1), for: .horizontal)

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

        let footerStack = NSStackView(views: [
            deleteAudioBtn,
            deleteSessionBtn,
            spacer,
            copyBtn,
            insertBtn
        ])
        footerStack.orientation = .horizontal
        footerStack.alignment = .centerY
        footerStack.spacing = 8
        footerStack.translatesAutoresizingMaskIntoConstraints = false

        detailContainer.addSubview(headerTopRow)
        detailContainer.addSubview(detailMetaLabel)
        detailContainer.addSubview(playbackBar)
        detailContainer.addSubview(retranscribeRow)
        detailContainer.addSubview(retranscribeStatusLabel)
        detailContainer.addSubview(transcriptScroll)
        detailContainer.addSubview(footerStack)

        NSLayoutConstraint.activate([
            headerTopRow.topAnchor.constraint(equalTo: detailContainer.topAnchor, constant: 14),
            headerTopRow.leadingAnchor.constraint(equalTo: detailContainer.leadingAnchor, constant: 18),
            headerTopRow.trailingAnchor.constraint(lessThanOrEqualTo: detailContainer.trailingAnchor, constant: -18),

            detailMetaLabel.topAnchor.constraint(equalTo: headerTopRow.bottomAnchor, constant: 4),
            detailMetaLabel.leadingAnchor.constraint(equalTo: detailContainer.leadingAnchor, constant: 18),
            detailMetaLabel.trailingAnchor.constraint(equalTo: detailContainer.trailingAnchor, constant: -18),

            playbackBar.topAnchor.constraint(equalTo: detailMetaLabel.bottomAnchor, constant: 12),
            playbackBar.leadingAnchor.constraint(equalTo: detailContainer.leadingAnchor, constant: 18),
            playbackBar.trailingAnchor.constraint(equalTo: detailContainer.trailingAnchor, constant: -18),

            retranscribeRow.topAnchor.constraint(equalTo: playbackBar.bottomAnchor, constant: 10),
            retranscribeRow.leadingAnchor.constraint(equalTo: detailContainer.leadingAnchor, constant: 18),
            retranscribeRow.trailingAnchor.constraint(lessThanOrEqualTo: detailContainer.trailingAnchor, constant: -18),

            retranscribeStatusLabel.topAnchor.constraint(equalTo: retranscribeRow.bottomAnchor, constant: 6),
            retranscribeStatusLabel.leadingAnchor.constraint(equalTo: detailContainer.leadingAnchor, constant: 18),
            retranscribeStatusLabel.trailingAnchor.constraint(equalTo: detailContainer.trailingAnchor, constant: -18),

            transcriptScroll.topAnchor.constraint(equalTo: retranscribeStatusLabel.bottomAnchor, constant: 8),
            transcriptScroll.leadingAnchor.constraint(equalTo: detailContainer.leadingAnchor, constant: 18),
            transcriptScroll.trailingAnchor.constraint(equalTo: detailContainer.trailingAnchor, constant: -18),
            transcriptScroll.bottomAnchor.constraint(equalTo: footerStack.topAnchor, constant: -14),

            footerStack.leadingAnchor.constraint(equalTo: detailContainer.leadingAnchor, constant: 18),
            footerStack.trailingAnchor.constraint(equalTo: detailContainer.trailingAnchor, constant: -18),
            footerStack.bottomAnchor.constraint(equalTo: detailContainer.bottomAnchor, constant: -16)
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
        if didChangeSession {
            audioPlayer.stop()
            cancelRetranscription()
        }
        selectedSession = session
        retranscribeStatusLabel.stringValue = ""
        retranscribeStatusLabel.isHidden = true

        guard let session else {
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

        // Select sensible default engine & tone in popups when switching sessions.
        if didChangeSession {
            selectEnginePopup(matching: session.snapshot.effectiveSpeechProvider.id)
            selectTonePopup(matching: session.snapshot.toneCategory, policy: session.snapshot.correctionPolicy)
        }

        let hasAudio = session.audioFileURL != nil
        if didChangeSession {
            _ = audioPlayer.load(url: session.audioFileURL)
        }
        playPauseButton.isHidden = !hasAudio
        scrubSlider.isHidden = !hasAudio
        playbackTimeLabel.isHidden = !hasAudio
        noAudioLabel.isHidden = hasAudio
        applyPlaybackState(audioPlayer.state)

        updateActionButtonStates()
    }

    private func updateActionButtonStates() {
        let hasSession = selectedSession != nil
        let hasAudio = selectedSession?.audioFileURL != nil
        let hasText = selectedSession.map { !VoiceRecoveryService.recoveredText($0).isEmpty } ?? false

        enginePopup.isEnabled = hasAudio && !isRetranscribing
        tonePopup.isEnabled = hasAudio && !isRetranscribing
        retranscribeButton?.isEnabled = hasAudio && !isRetranscribing
        deleteAudioButton?.isEnabled = hasAudio && !isRetranscribing
        deleteSessionButton?.isEnabled = hasSession && !isRetranscribing
        copyButton?.isEnabled = hasText
        insertButton?.isEnabled = hasText
    }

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

    // MARK: - Playback Actions

    @objc private func togglePlayPauseTapped() {
        _ = audioPlayer.togglePlayPause()
    }

    @objc private func scrubSliderChanged(_ sender: NSSlider) {
        audioPlayer.seek(to: sender.doubleValue)
    }

    // MARK: - Re-transcription

    @objc private func retranscribeTapped() {
        guard let session = selectedSession, session.audioFileURL != nil, !isRetranscribing else {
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
                    self?.setRetranscribeStatus(
                        self?.loc.s("voice.history.retranscribe.consentRequired") ?? "",
                        isError: true
                    )
                    self?.accessibilityCoordinator.announceRetranscription(.consentRequired)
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
        accessibilityCoordinator.announceRetranscription(.started)
        updateActionButtonStates()

        let handler = retranscribeHandler
        retranscriptionTask = Task { @MainActor [weak self] in
            do {
                let result = try await handler(session, engine, tone)
                guard let self, !Task.isCancelled else { return }
                self.isRetranscribing = false
                self.retranscribeSpinner.dtBindIndeterminateProgress(isRunning: false)
                self.retranscriptionTask = nil
                self.reloadHistory(preservingSelection: session.id)
                self.transcriptTextView.string = result.finalTranscript.text
                let providerName = result.resolvedSpeechProvider.displayName
                self.setRetranscribeStatus(
                    self.loc.s("voice.history.retranscribe.done", providerName),
                    isError: false
                )
                self.accessibilityCoordinator.announceRetranscription(
                    .completed(providerName: providerName)
                )
                self.updateActionButtonStates()
            } catch is CancellationError {
                guard let self else { return }
                self.isRetranscribing = false
                self.retranscribeSpinner.dtBindIndeterminateProgress(isRunning: false)
                self.retranscriptionTask = nil
                self.updateActionButtonStates()
            } catch is CloudAudioConsentRequiredError {
                guard let self else { return }
                self.isRetranscribing = false
                self.retranscribeSpinner.dtBindIndeterminateProgress(isRunning: false)
                self.retranscriptionTask = nil
                self.setRetranscribeStatus(
                    self.loc.s("voice.history.retranscribe.consentRequired"),
                    isError: true
                )
                self.accessibilityCoordinator.announceRetranscription(.consentRequired)
                self.updateActionButtonStates()
            } catch {
                guard let self else { return }
                self.isRetranscribing = false
                self.retranscribeSpinner.dtBindIndeterminateProgress(isRunning: false)
                self.retranscriptionTask = nil
                self.setRetranscribeStatus(
                    self.loc.s("voice.history.retranscribe.failed"),
                    isError: true
                )
                self.accessibilityCoordinator.announceRetranscription(.failed)
                self.updateActionButtonStates()
            }
        }
    }

    private func cancelRetranscription() {
        retranscriptionTask?.cancel()
        retranscriptionTask = nil
        if isRetranscribing {
            isRetranscribing = false
            retranscribeSpinner.dtBindIndeterminateProgress(isRunning: false)
            updateActionButtonStates()
        }
    }

    private func setRetranscribeStatus(_ text: String, isError: Bool) {
        retranscribeStatusLabel.stringValue = text
        retranscribeStatusLabel.textColor = isError ? DevTypeTheme.statusOrange : DevTypeTheme.textSecondary
        retranscribeStatusLabel.isHidden = text.isEmpty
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

    private func selectedEngine() -> TranscriptionEngine {
        if let raw = enginePopup.selectedItem?.representedObject as? String,
           let engine = TranscriptionEngine(rawValue: raw) {
            return engine
        }
        return VoicePreferences.effectiveEngine
    }

    private func selectedTone() -> DictationTone {
        if let raw = tonePopup.selectedItem?.representedObject as? String,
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
