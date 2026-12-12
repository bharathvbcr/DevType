import AppKit
import ExpanderEngine

/// Resizable master-detail Dictation History window backed directly by `VoiceSessionStore`.
///
/// Transcripts are loaded into memory only while the window is open and cleared on close.
/// `ActivityHistoryStore` remains 100% free of transcript plaintext.
@MainActor
final class DictationHistoryWindowController: NSWindowController, NSWindowDelegate {
    private static var sharedController: DictationHistoryWindowController?

    /// Active window reference for coordination and tests.
    static var activeWindow: NSWindow? {
        sharedController?.window
    }

    static func show(selectingSessionID: VoiceSessionID? = nil) {
        let priorApp = capturePriorExternalApp()

        if let existing = sharedController, let window = existing.window {
            if let priorApp {
                existing.capturedTargetApp = priorApp
            }
            existing.attachObserversIfNeeded()
            existing.refreshLocalization()
            existing.reloadSessions(selecting: selectingSessionID)
            WindowOrdering.makeKeyAndOrderFront(window, context: "DictationHistory")
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let controller = DictationHistoryWindowController(capturedTargetApp: priorApp)
        sharedController = controller
        controller.attachObserversIfNeeded()
        controller.reloadSessions(selecting: selectingSessionID)
        WindowOrdering.makeKeyAndOrderFront(controller.window, context: "DictationHistory")
        NSApp.activate(ignoringOtherApps: true)
    }

    private static func capturePriorExternalApp() -> NSRunningApplication? {
        let ownPID = ProcessInfo.processInfo.processIdentifier
        if let frontmost = NSWorkspace.shared.frontmostApplication,
           frontmost.processIdentifier != ownPID {
            return frontmost
        }
        if let lastExternal = LastExternalAppTracker.shared.lastExternalApp {
            return NSRunningApplication
                .runningApplications(withBundleIdentifier: lastExternal.bundleIdentifier)
                .first { !$0.isTerminated && $0.processIdentifier != ownPID }
        }
        return nil
    }

    // MARK: - Injectable dependencies

    private let sessionLoader: () -> [RecoverableVoiceSession]
    private let clipboardWriter: (String) -> Bool
    private let preflightEvaluator: () -> VoiceRecoveryInsertPreflight
    private let insertHandler: (@MainActor (RecoverableVoiceSession, String, NSRunningApplication?) async -> Bool)?
    private let discardHandler: (RecoverableVoiceSession) -> Bool
    private let clearAllHandler: () -> (removed: Int, failed: Int)
    private let activityStore: ActivityHistoryStore
    private let loc: LocalizationManager

    // MARK: - State

    private var capturedTargetApp: NSRunningApplication?
    private(set) var allItems: [DictationHistoryItem] = []
    private(set) var filteredItems: [DictationHistoryItem] = []
    private var selectedFilter: DictationHistoryFilter = .all
    private var selectedTranscriptMode: DictationHistoryTranscriptMode = .final
    private var historyObserver: NSObjectProtocol?
    private var languageObserver: NSObjectProtocol?

    // MARK: - UI controls

    private let searchField = NSSearchField()
    private let filterControl = NSSegmentedControl()
    private let tableView = NSTableView()
    private let emptyListLabel = DevTypeTheme.makeLabel(
        "",
        style: .caption,
        color: DevTypeTheme.textTertiary,
        wrapping: true
    )

    private let detailTitleLabel = DevTypeTheme.makeLabel(
        "",
        style: .headline,
        weight: .semibold,
        color: DevTypeTheme.textPrimary
    )
    private let detailSubtitleLabel = DevTypeTheme.makeLabel(
        "",
        style: .caption2,
        color: DevTypeTheme.textSecondary,
        wrapping: true
    )
    private let detailStatusPill = PillBadgeView(text: "", tint: DevTypeTheme.statusGreen)
    private let transcriptModeControl = NSSegmentedControl()
    private let detailTextView = NSTextView()
    private let detailEmptyLabel = DevTypeTheme.makeLabel(
        "",
        style: .body,
        color: DevTypeTheme.textTertiary,
        wrapping: true
    )
    private var copyButton: CapsuleButton?
    private var insertButton: CapsuleButton?
    private var deleteButton: CapsuleButton?
    private var clearAllButton: CapsuleButton?
    private var detailContentContainer: NSView?

    init(
        capturedTargetApp: NSRunningApplication? = nil,
        sessionLoader: @escaping () -> [RecoverableVoiceSession] = {
            VoiceRecoveryService.shared.dictationHistory()
        },
        clipboardWriter: @escaping (String) -> Bool = {
            PasteboardBroker.shared.writeUserClipboardString($0)
        },
        preflightEvaluator: @escaping () -> VoiceRecoveryInsertPreflight = {
            VoiceRecoveryInsertPreflight.evaluate()
        },
        insertHandler: (@MainActor (RecoverableVoiceSession, String, NSRunningApplication?) async -> Bool)? = nil,
        discardHandler: @escaping (RecoverableVoiceSession) -> Bool = {
            VoiceRecoveryService.shared.discard($0)
        },
        clearAllHandler: @escaping () -> (removed: Int, failed: Int) = {
            VoiceRecoveryService.shared.clearAllHistory()
        },
        activityStore: ActivityHistoryStore = .shared,
        localization: LocalizationManager = .shared
    ) {
        self.capturedTargetApp = capturedTargetApp
        self.sessionLoader = sessionLoader
        self.clipboardWriter = clipboardWriter
        self.preflightEvaluator = preflightEvaluator
        self.insertHandler = insertHandler
        self.discardHandler = discardHandler
        self.clearAllHandler = clearAllHandler
        self.activityStore = activityStore
        self.loc = localization

        let viewController = NSViewController()
        let window = NSWindow(contentViewController: viewController)
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.setContentSize(NSSize(width: 860, height: 540))
        window.minSize = NSSize(width: 680, height: 440)
        DevTypeTheme.styleWindow(window, title: localization.s("voice.history.title"))
        window.dtRestoreFrame(named: "DevTypeDictationHistoryWindow")
        window.isReleasedWhenClosed = false

        super.init(window: window)
        window.delegate = self
        viewController.view = buildRootView()
        applyLocalizedChrome()
        updateDetailPane()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        if let historyObserver { NotificationCenter.default.removeObserver(historyObserver) }
        if let languageObserver { NotificationCenter.default.removeObserver(languageObserver) }
    }

    // MARK: - Lifecycle & Privacy

    func attachObserversIfNeeded() {
        if historyObserver == nil {
            historyObserver = NotificationCenter.default.addObserver(
                forName: .devTypeVoiceHistoryDidChange,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.reloadSessions(preservingSelection: true)
                }
            }
        }
        if languageObserver == nil {
            languageObserver = NotificationCenter.default.addObserver(
                forName: .devTypeLanguageChanged,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.refreshLocalization()
                }
            }
        }
    }

    func detachObservers() {
        if let historyObserver { NotificationCenter.default.removeObserver(historyObserver) }
        if let languageObserver { NotificationCenter.default.removeObserver(languageObserver) }
        historyObserver = nil
        languageObserver = nil
    }

    func windowWillClose(_ notification: Notification) {
        detachObservers()
        clearInMemoryTranscripts()
    }

    func windowDidBecomeKey(_ notification: Notification) {
        attachObserversIfNeeded()
        if allItems.isEmpty {
            reloadSessions(preservingSelection: false)
        }
    }

    /// Releases all in-memory transcripts when the history window closes.
    func clearInMemoryTranscripts() {
        allItems = []
        filteredItems = []
        detailTextView.string = ""
        tableView.reloadData()
        updateDetailPane()
    }

    // MARK: - Data loading & filtering

    func reloadSessions(selecting sessionID: VoiceSessionID? = nil, preservingSelection: Bool = false) {
        let previouslySelectedID = preservingSelection ? selectedItem?.id : nil
        let targetID = sessionID ?? previouslySelectedID
        let sessions = sessionLoader()
        let unknownLabel = loc.s("voice.history.unknownApp")
        allItems = sessions.map { session in
            DictationHistoryItem(session: session, unknownAppLabel: unknownLabel)
        }
        applyFilterAndSearch(selecting: targetID)
    }

    func applyFilterAndSearch(selecting sessionID: VoiceSessionID? = nil) {
        let projection = DictationHistoryProjection(
            allItems: allItems,
            filter: selectedFilter,
            query: searchField.stringValue
        )
        filteredItems = projection.items
        tableView.reloadData()

        emptyListLabel.isHidden = !filteredItems.isEmpty
        if filteredItems.isEmpty {
            let hasSearchOrFilter = !searchField.stringValue
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .isEmpty || selectedFilter != .all
            emptyListLabel.stringValue = loc.s(
                hasSearchOrFilter ? "voice.history.empty.filtered" : "voice.history.empty"
            )
            tableView.deselectAll(nil)
        } else if let sessionID,
                  let index = filteredItems.firstIndex(where: { $0.id == sessionID }) {
            tableView.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
            tableView.scrollRowToVisible(index)
        } else {
            tableView.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        }

        clearAllButton?.isEnabled = !allItems.isEmpty
        updateDetailPane()
    }

    var selectedItem: DictationHistoryItem? {
        let row = tableView.selectedRow
        guard filteredItems.indices.contains(row) else { return nil }
        return filteredItems[row]
    }

    var activeTranscriptText: String? {
        guard let item = selectedItem else { return nil }
        let text = item.text(for: selectedTranscriptMode)
        return text.isEmpty ? nil : text
    }

    // MARK: - Testable programmatic controls

    func setSearchQuery(_ query: String) {
        searchField.stringValue = query
        applyFilterAndSearch(selecting: selectedItem?.id)
    }

    func setFilter(_ filter: DictationHistoryFilter) {
        selectedFilter = filter
        filterControl.selectedSegment = filter.rawValue
        applyFilterAndSearch(selecting: selectedItem?.id)
    }

    func setTranscriptMode(_ mode: DictationHistoryTranscriptMode) {
        selectedTranscriptMode = mode
        transcriptModeControl.selectedSegment = mode.rawValue
        updateDetailPane()
    }

    func selectSession(id: VoiceSessionID) {
        guard let index = filteredItems.firstIndex(where: { $0.id == id }) else { return }
        tableView.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
        updateDetailPane()
    }

    @discardableResult
    func performCopySelected() -> Bool {
        guard let text = activeTranscriptText else { return false }
        if clipboardWriter(text) {
            ToastPanel.show(loc.s("activity.recovery.copied"), symbol: "doc.on.doc.fill")
            return true
        }
        ToastPanel.show(loc.s("clipboard.write.failed"), symbol: "xmark.circle.fill", preempt: true)
        return false
    }

    @discardableResult
    func performInsertSelected() async -> Bool {
        guard let item = selectedItem, let text = activeTranscriptText else { return false }
        let preflight = preflightEvaluator()
        if let refusal = preflight.refusalMessage(localization: loc) {
            ToastPanel.show(refusal, symbol: "exclamationmark.triangle.fill", preempt: true)
            return false
        }

        let targetApp = resolveTargetAppForInsertion()
        if let insertHandler {
            let delivered = await insertHandler(item.session, text, targetApp)
            if delivered && !item.isDelivered {
                DictationHistoryActivityCleanup.removeActivityEvents(for: item.id, in: activityStore)
            }
            return delivered
        }

        if let targetApp,
           targetApp.processIdentifier != NSWorkspace.shared.frontmostApplication?.processIdentifier {
            targetApp.activate()
        }

        let lease = TargetLease(
            bundleIdentifier: targetApp?.bundleIdentifier,
            processIdentifier: targetApp?.processIdentifier ?? 0
        )

        VoiceInsertionService.shared.beginSession(targetLease: lease)
        let receipt = await VoiceInsertionService.shared.deliver(
            text: text,
            targetLease: lease,
            sessionID: item.id,
            generation: item.session.snapshot.generation
        )
        switch receipt.evidenceQuality {
        case .verifiedDirectAX, .settledUnverifiedPaste, .clipboardOnly:
            if !item.isDelivered {
                do {
                    try VoiceSessionStore.shared.saveDeliveryReceipt(receipt, for: item.id)
                } catch {
                    DevTypeLog.store.error(
                        "[Voice] could not persist history delivery receipt \(DevTypeLog.errorMetadata(error), privacy: .public)"
                    )
                }
                DictationHistoryActivityCleanup.removeActivityEvents(for: item.id, in: activityStore)
            }
            ToastPanel.show(loc.s("voice.history.insertedToast"), symbol: "checkmark.circle.fill")
            NotificationCenter.default.post(name: .devTypeVoiceHistoryDidChange, object: nil)
            return true
        case .targetMismatch, .secureInputRefused, .permissionDenied, .timedOut, .cancelled, .failed:
            ToastPanel.show(
                loc.s("voice.recovery.insertFailed"),
                symbol: "exclamationmark.triangle.fill",
                preempt: true
            )
            return false
        }
    }

    @discardableResult
    func performDeleteSelected() -> Bool {
        guard let item = selectedItem else { return false }
        guard discardHandler(item.session) else {
            DevTypeAlert.warn(
                title: loc.s("activity.recovery.deleteFailed.title"),
                message: loc.s("activity.recovery.deleteFailed.message"),
                window: window
            )
            return false
        }
        DictationHistoryActivityCleanup.removeActivityEvents(for: item.id, in: activityStore)
        reloadSessions(preservingSelection: false)
        return true
    }

    @discardableResult
    func performClearAllHistory() -> Bool {
        let result = clearAllHandler()
        DictationHistoryActivityCleanup.removeAllVoiceRecoveryActivityEvents(in: activityStore)
        reloadSessions(preservingSelection: false)
        if result.failed > 0 {
            DevTypeAlert.warn(
                title: loc.s("voice.history.clearAll.failed.title"),
                message: loc.s("voice.history.clearAll.failed.message"),
                window: window
            )
            return false
        }
        return true
    }

    // MARK: - Localization

    func refreshLocalization() {
        applyLocalizedChrome()
        reloadSessions(preservingSelection: true)
    }

    private func applyLocalizedChrome() {
        if let window {
            DevTypeTheme.styleWindow(window, title: loc.s("voice.history.title"))
        }
        searchField.placeholderString = loc.s("voice.history.search.placeholder")
        searchField.setAccessibilityLabel(loc.s("voice.history.search.placeholder"))
        for filter in DictationHistoryFilter.allCases {
            filterControl.setLabel(loc.s(filter.localizationKey), forSegment: filter.rawValue)
        }
        filterControl.setAccessibilityLabel(loc.s("voice.history.filter.label"))
        for mode in DictationHistoryTranscriptMode.allCases {
            transcriptModeControl.setLabel(loc.s(mode.localizationKey), forSegment: mode.rawValue)
        }
        transcriptModeControl.setAccessibilityLabel(loc.s("voice.history.transcript.label"))
        tableView.setAccessibilityLabel(loc.s("voice.history.title"))
        detailTextView.setAccessibilityLabel(loc.s("activity.recovery.transcript"))
        detailEmptyLabel.stringValue = loc.s("voice.history.selectPrompt")
        copyButton?.title = loc.s("common.copy")
        insertButton?.title = loc.s("voice.history.insertPreviousApp")
        deleteButton?.title = loc.s("common.delete")
        clearAllButton?.title = loc.s("voice.history.clearAll")
    }

    // MARK: - UI Construction

    private func buildRootView() -> NSView {
        let root = ThemedSurfaceView(background: { DevTypeTheme.windowBackground })

        let splitView = NSSplitView()
        splitView.translatesAutoresizingMaskIntoConstraints = false
        splitView.isVertical = true
        splitView.dividerStyle = .thin

        let masterPane = buildMasterPane()
        let detailPane = buildDetailPane()
        splitView.addArrangedSubview(masterPane)
        splitView.addArrangedSubview(detailPane)
        splitView.setHoldingPriority(.defaultLow, forSubviewAt: 0)
        splitView.setHoldingPriority(.defaultLow, forSubviewAt: 1)

        root.addSubview(splitView)
        NSLayoutConstraint.activate([
            splitView.topAnchor.constraint(equalTo: root.topAnchor),
            splitView.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            splitView.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            splitView.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            masterPane.widthAnchor.constraint(greaterThanOrEqualToConstant: 260),
            detailPane.widthAnchor.constraint(greaterThanOrEqualToConstant: 360)
        ])

        return root
    }

    private func buildMasterPane() -> NSView {
        let container = NSView()
        container.translatesAutoresizingMaskIntoConstraints = false

        searchField.translatesAutoresizingMaskIntoConstraints = false
        searchField.sendsSearchStringImmediately = true
        searchField.target = self
        searchField.action = #selector(searchFieldChanged(_:))

        filterControl.translatesAutoresizingMaskIntoConstraints = false
        filterControl.segmentCount = DictationHistoryFilter.allCases.count
        filterControl.segmentStyle = .rounded
        filterControl.trackingMode = .selectOne
        filterControl.selectedSegment = selectedFilter.rawValue
        filterControl.target = self
        filterControl.action = #selector(filterChanged(_:))

        let scroll = NSScrollView()
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        scroll.drawsBackground = false

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("sessionCol"))
        column.resizingMask = .autoresizingMask
        column.width = 280
        tableView.addTableColumn(column)
        tableView.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        tableView.headerView = nil
        tableView.dtBindRowHeight(base: 66)
        tableView.intercellSpacing = NSSize(width: 0, height: 4)
        tableView.backgroundColor = .clear
        tableView.selectionHighlightStyle = .regular
        tableView.dataSource = self
        tableView.delegate = self
        scroll.documentView = tableView

        emptyListLabel.translatesAutoresizingMaskIntoConstraints = false
        emptyListLabel.alignment = .center
        emptyListLabel.isHidden = true

        container.addSubview(searchField)
        container.addSubview(filterControl)
        container.addSubview(scroll)
        container.addSubview(emptyListLabel)

        NSLayoutConstraint.activate([
            searchField.topAnchor.constraint(equalTo: container.topAnchor, constant: 14),
            searchField.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 14),
            searchField.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -14),

            filterControl.topAnchor.constraint(equalTo: searchField.bottomAnchor, constant: 10),
            filterControl.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 14),
            filterControl.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -14),

            scroll.topAnchor.constraint(equalTo: filterControl.bottomAnchor, constant: 10),
            scroll.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 10),
            scroll.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -10),
            scroll.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -12),

            emptyListLabel.centerXAnchor.constraint(equalTo: scroll.centerXAnchor),
            emptyListLabel.centerYAnchor.constraint(equalTo: scroll.centerYAnchor),
            emptyListLabel.leadingAnchor.constraint(greaterThanOrEqualTo: scroll.leadingAnchor, constant: 16),
            emptyListLabel.trailingAnchor.constraint(lessThanOrEqualTo: scroll.trailingAnchor, constant: -16)
        ])

        return container
    }

    private func buildDetailPane() -> NSView {
        let container = NSView()
        container.translatesAutoresizingMaskIntoConstraints = false

        let content = NSView()
        content.translatesAutoresizingMaskIntoConstraints = false
        detailContentContainer = content

        detailTitleLabel.translatesAutoresizingMaskIntoConstraints = false
        detailSubtitleLabel.translatesAutoresizingMaskIntoConstraints = false
        detailStatusPill.translatesAutoresizingMaskIntoConstraints = false

        let titleRow = NSStackView(views: [detailTitleLabel, detailStatusPill])
        titleRow.orientation = .horizontal
        titleRow.alignment = .centerY
        titleRow.spacing = 8
        titleRow.translatesAutoresizingMaskIntoConstraints = false

        transcriptModeControl.translatesAutoresizingMaskIntoConstraints = false
        transcriptModeControl.segmentCount = DictationHistoryTranscriptMode.allCases.count
        transcriptModeControl.segmentStyle = .rounded
        transcriptModeControl.trackingMode = .selectOne
        transcriptModeControl.selectedSegment = selectedTranscriptMode.rawValue
        transcriptModeControl.target = self
        transcriptModeControl.action = #selector(transcriptModeChanged(_:))

        detailTextView.isEditable = false
        detailTextView.isSelectable = true
        detailTextView.isRichText = false
        detailTextView.dtBindFont(style: .body)
        detailTextView.textColor = DevTypeTheme.textPrimary
        detailTextView.backgroundColor = .clear
        detailTextView.textContainerInset = NSSize(width: 12, height: 12)
        detailTextView.minSize = NSSize(width: 0, height: 0)
        detailTextView.maxSize = NSSize(
            width: CGFloat.greatestFiniteMagnitude,
            height: CGFloat.greatestFiniteMagnitude
        )
        detailTextView.isVerticallyResizable = true
        detailTextView.isHorizontallyResizable = false
        detailTextView.autoresizingMask = [.width]
        detailTextView.textContainer?.containerSize = NSSize(
            width: 440,
            height: CGFloat.greatestFiniteMagnitude
        )
        detailTextView.textContainer?.widthTracksTextView = true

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
        scroll.documentView = detailTextView

        let deleteBtn = CapsuleButton(
            title: loc.s("common.delete"),
            symbol: "trash",
            style: .destructive,
            target: self,
            action: #selector(deleteTapped)
        )
        deleteButton = deleteBtn

        let clearAllBtn = CapsuleButton(
            title: loc.s("voice.history.clearAll"),
            symbol: "trash.slash",
            style: .secondary,
            target: self,
            action: #selector(clearAllTapped)
        )
        clearAllButton = clearAllBtn

        let copyBtn = CapsuleButton(
            title: loc.s("common.copy"),
            symbol: "doc.on.doc",
            style: .secondary,
            target: self,
            action: #selector(copyTapped)
        )
        copyButton = copyBtn

        let insertBtn = CapsuleButton(
            title: loc.s("voice.history.insertPreviousApp"),
            symbol: "text.insert",
            style: .primary,
            target: self,
            action: #selector(insertTapped)
        )
        insertButton = insertBtn

        let spacer = NSView()
        spacer.setContentHuggingPriority(NSLayoutConstraint.Priority(1), for: .horizontal)
        spacer.setContentCompressionResistancePriority(NSLayoutConstraint.Priority(1), for: .horizontal)

        let actionsRow = NSStackView(views: [deleteBtn, clearAllBtn, spacer, copyBtn, insertBtn])
        actionsRow.orientation = .horizontal
        actionsRow.alignment = .centerY
        actionsRow.spacing = 8
        actionsRow.translatesAutoresizingMaskIntoConstraints = false

        content.addSubview(titleRow)
        content.addSubview(detailSubtitleLabel)
        content.addSubview(transcriptModeControl)
        content.addSubview(scroll)
        content.addSubview(actionsRow)

        NSLayoutConstraint.activate([
            titleRow.topAnchor.constraint(equalTo: content.topAnchor, constant: 16),
            titleRow.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 18),
            titleRow.trailingAnchor.constraint(lessThanOrEqualTo: transcriptModeControl.leadingAnchor, constant: -10),

            transcriptModeControl.centerYAnchor.constraint(equalTo: titleRow.centerYAnchor),
            transcriptModeControl.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -18),

            detailSubtitleLabel.topAnchor.constraint(equalTo: titleRow.bottomAnchor, constant: 6),
            detailSubtitleLabel.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 18),
            detailSubtitleLabel.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -18),

            scroll.topAnchor.constraint(equalTo: detailSubtitleLabel.bottomAnchor, constant: 12),
            scroll.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 18),
            scroll.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -18),
            scroll.bottomAnchor.constraint(equalTo: actionsRow.topAnchor, constant: -14),

            actionsRow.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 18),
            actionsRow.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -18),
            actionsRow.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -16)
        ])

        detailEmptyLabel.translatesAutoresizingMaskIntoConstraints = false
        detailEmptyLabel.alignment = .center

        container.addSubview(content)
        container.addSubview(detailEmptyLabel)

        NSLayoutConstraint.activate([
            content.topAnchor.constraint(equalTo: container.topAnchor),
            content.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            content.bottomAnchor.constraint(equalTo: container.bottomAnchor),

            detailEmptyLabel.centerXAnchor.constraint(equalTo: container.centerXAnchor),
            detailEmptyLabel.centerYAnchor.constraint(equalTo: container.centerYAnchor),
            detailEmptyLabel.leadingAnchor.constraint(greaterThanOrEqualTo: container.leadingAnchor, constant: 24),
            detailEmptyLabel.trailingAnchor.constraint(lessThanOrEqualTo: container.trailingAnchor, constant: -24)
        ])

        return container
    }

    private func updateDetailPane() {
        guard let item = selectedItem else {
            detailContentContainer?.isHidden = true
            detailEmptyLabel.isHidden = false
            detailTextView.string = ""
            copyButton?.isEnabled = false
            insertButton?.isEnabled = false
            deleteButton?.isEnabled = false
            clearAllButton?.isEnabled = !allItems.isEmpty
            return
        }

        detailContentContainer?.isHidden = false
        detailEmptyLabel.isHidden = true

        detailTitleLabel.stringValue = item.targetAppName
        let statusKey = item.isDelivered ? "voice.history.status.delivered" : "voice.history.status.undelivered"
        let statusTint = item.isDelivered ? DevTypeTheme.statusGreen : DevTypeTheme.statusOrange
        detailStatusPill.update(text: loc.s(statusKey), tint: statusTint)

        transcriptModeControl.setEnabled(item.hasFinalText, forSegment: DictationHistoryTranscriptMode.final.rawValue)
        transcriptModeControl.setEnabled(item.hasRawText, forSegment: DictationHistoryTranscriptMode.raw.rawValue)
        if selectedTranscriptMode == .final && !item.hasFinalText && item.hasRawText {
            selectedTranscriptMode = .raw
        } else if selectedTranscriptMode == .raw && !item.hasRawText && item.hasFinalText {
            selectedTranscriptMode = .final
        }
        transcriptModeControl.selectedSegment = selectedTranscriptMode.rawValue

        let displayedText = item.text(for: selectedTranscriptMode)
        detailTextView.string = displayedText

        let timestamp = formatTimestamp(item.createdAt)
        let charCount = loc.s("voice.recovery.characters", displayedText.count)
        detailSubtitleLabel.stringValue = "\(timestamp) · \(charCount)"

        let hasText = !displayedText.isEmpty
        copyButton?.isEnabled = hasText
        insertButton?.isEnabled = hasText
        deleteButton?.isEnabled = true
        clearAllButton?.isEnabled = !allItems.isEmpty
    }

    private func formatTimestamp(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: loc.effectiveLanguageCode())
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter.string(from: date)
    }

    private func resolveTargetAppForInsertion() -> NSRunningApplication? {
        let ownPID = ProcessInfo.processInfo.processIdentifier
        if let frontmost = NSWorkspace.shared.frontmostApplication,
           frontmost.processIdentifier != ownPID {
            return frontmost
        }
        if let capturedTargetApp, !capturedTargetApp.isTerminated {
            return capturedTargetApp
        }
        if let lastExternal = LastExternalAppTracker.shared.lastExternalApp {
            return NSRunningApplication
                .runningApplications(withBundleIdentifier: lastExternal.bundleIdentifier)
                .first { !$0.isTerminated && $0.processIdentifier != ownPID }
        }
        return nil
    }

    // MARK: - Actions

    @objc private func searchFieldChanged(_ sender: NSSearchField) {
        applyFilterAndSearch(selecting: selectedItem?.id)
    }

    @objc private func filterChanged(_ sender: NSSegmentedControl) {
        guard let filter = DictationHistoryFilter(rawValue: sender.selectedSegment) else { return }
        selectedFilter = filter
        applyFilterAndSearch(selecting: selectedItem?.id)
    }

    @objc private func transcriptModeChanged(_ sender: NSSegmentedControl) {
        guard let mode = DictationHistoryTranscriptMode(rawValue: sender.selectedSegment) else { return }
        selectedTranscriptMode = mode
        updateDetailPane()
    }

    @objc private func copyTapped() {
        _ = performCopySelected()
    }

    @objc private func insertTapped() {
        Task { @MainActor [weak self] in
            _ = await self?.performInsertSelected()
        }
    }

    @objc private func deleteTapped() {
        guard selectedItem != nil else { return }
        DevTypeAlert.confirm(
            title: loc.s("activity.recovery.delete.title"),
            message: loc.s("activity.recovery.delete.message"),
            confirmTitle: loc.s("common.delete"),
            cancelTitle: loc.s("common.cancel"),
            destructive: true,
            style: .warning,
            window: window
        ) { [weak self] in
            _ = self?.performDeleteSelected()
        }
    }

    @objc private func clearAllTapped() {
        guard !allItems.isEmpty else { return }
        DevTypeAlert.confirm(
            title: loc.s("voice.history.clearAll.confirm.title"),
            message: loc.s("voice.history.clearAll.confirm.message"),
            confirmTitle: loc.s("voice.history.clearAll"),
            cancelTitle: loc.s("common.cancel"),
            destructive: true,
            style: .warning,
            window: window
        ) { [weak self] in
            _ = self?.performClearAllHistory()
        }
    }
}

// MARK: - NSTableViewDataSource & NSTableViewDelegate

extension DictationHistoryWindowController: NSTableViewDataSource, NSTableViewDelegate {
    func numberOfRows(in tableView: NSTableView) -> Int {
        filteredItems.count
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard filteredItems.indices.contains(row) else { return nil }
        let item = filteredItems[row]
        let identifier = NSUserInterfaceItemIdentifier("DictationHistoryRowView")
        let rowView: DictationHistoryRowView
        if let reused = tableView.makeView(withIdentifier: identifier, owner: self) as? DictationHistoryRowView {
            rowView = reused
        } else {
            rowView = DictationHistoryRowView()
            rowView.identifier = identifier
        }
        rowView.configure(item: item, timestamp: formatTimestamp(item.createdAt), localization: loc)
        return rowView
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        updateDetailPane()
    }
}

// MARK: - Session List Row

@MainActor
private final class DictationHistoryRowView: NSTableCellView {
    private let previewLabel = DevTypeTheme.makeLabel(
        "",
        style: .footnote,
        weight: .medium,
        color: DevTypeTheme.textPrimary
    )
    private let metadataLabel = DevTypeTheme.makeLabel(
        "",
        style: .micro,
        color: DevTypeTheme.textSecondary
    )
    private let statusPill = PillBadgeView(text: "", tint: DevTypeTheme.statusGreen)

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        previewLabel.translatesAutoresizingMaskIntoConstraints = false
        previewLabel.lineBreakMode = .byTruncatingTail
        previewLabel.maximumNumberOfLines = 1

        metadataLabel.translatesAutoresizingMaskIntoConstraints = false
        metadataLabel.lineBreakMode = .byTruncatingTail
        metadataLabel.maximumNumberOfLines = 1

        statusPill.translatesAutoresizingMaskIntoConstraints = false
        statusPill.setContentHuggingPriority(.required, for: .horizontal)
        statusPill.setContentCompressionResistancePriority(.required, for: .horizontal)

        addSubview(previewLabel)
        addSubview(statusPill)
        addSubview(metadataLabel)

        NSLayoutConstraint.activate([
            previewLabel.topAnchor.constraint(equalTo: topAnchor, constant: 10),
            previewLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            previewLabel.trailingAnchor.constraint(lessThanOrEqualTo: statusPill.leadingAnchor, constant: -8),

            statusPill.centerYAnchor.constraint(equalTo: previewLabel.centerYAnchor),
            statusPill.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),

            metadataLabel.topAnchor.constraint(equalTo: previewLabel.bottomAnchor, constant: 6),
            metadataLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            metadataLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            metadataLabel.bottomAnchor.constraint(lessThanOrEqualTo: bottomAnchor, constant: -8)
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(item: DictationHistoryItem, timestamp: String, localization loc: LocalizationManager) {
        previewLabel.stringValue = item.previewLine
        let statusKey = item.isDelivered ? "voice.history.status.delivered" : "voice.history.status.undelivered"
        let statusTint = item.isDelivered ? DevTypeTheme.statusGreen : DevTypeTheme.statusOrange
        let statusText = loc.s(statusKey)
        statusPill.update(text: statusText, tint: statusTint)
        let charCount = loc.s("voice.recovery.characters", item.characterCount)
        metadataLabel.stringValue = "\(item.targetAppName) · \(timestamp) · \(charCount)"
        setAccessibilityLabel("\(item.targetAppName), \(statusText), \(timestamp), \(charCount)")
    }
}
