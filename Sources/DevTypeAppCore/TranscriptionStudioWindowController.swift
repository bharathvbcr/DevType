import AppKit
import ExpanderEngine
import UniformTypeIdentifiers

// MARK: - Drag-and-Drop Views

/// Root view that accepts dragged audio/video file URLs anywhere across the Transcription Studio window.
private final class TranscriptionStudioDropRootView: ThemedSurfaceView {
    var onFilesDropped: (([URL]) -> Void)?
    var onDragHoverChanged: ((Bool) -> Void)?

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        let urls = Self.extractFileURLs(from: sender.draggingPasteboard)
        guard !urls.isEmpty else { return [] }
        onDragHoverChanged?(true)
        return .copy
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        onDragHoverChanged?(false)
    }

    override func draggingEnded(_ sender: NSDraggingInfo) {
        onDragHoverChanged?(false)
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        onDragHoverChanged?(false)
        let urls = Self.extractFileURLs(from: sender.draggingPasteboard)
        guard !urls.isEmpty else { return false }
        onFilesDropped?(urls)
        return true
    }

    static func extractFileURLs(from pasteboard: NSPasteboard) -> [URL] {
        guard let objects = pasteboard.readObjects(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]
        ) as? [URL] else {
            return []
        }
        return objects
    }
}

/// Dashed drag-and-drop header target in the queue sidebar.
final class TranscriptionDropZoneView: ThemedSurfaceView {
    var onFilesDropped: (([URL]) -> Void)?
    var onClicked: (() -> Void)?

    var isDragHighlighted = false {
        didSet {
            if oldValue != isDragHighlighted {
                needsDisplay = true
            }
        }
    }

    private let focusRing = DevTypeFocusRing()
    private let iconView: NSImageView
    private let promptLabel: NSTextField

    var isShowingFocusRing: Bool { focusRing.shouldDraw(for: self) }

    init(prompt: String) {
        self.iconView = NSImageView()
        self.promptLabel = DevTypeTheme.makeLabel(
            prompt,
            style: .footnote,
            weight: .medium,
            color: DevTypeTheme.textSecondary,
            wrapping: true
        )
        super.init(frame: .zero)
        focusRingType = .none
        iconView.image = NSImage(
            systemSymbolName: "arrow.up.doc",
            accessibilityDescription: nil
        )?.withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 18, weight: .medium))
        iconView.contentTintColor = DevTypeTheme.textTertiary
        iconView.translatesAutoresizingMaskIntoConstraints = false
        iconView.dtSetAccessibilityElement(false)
        backgroundColorProvider = { DevTypeTheme.editorWellBackground }
        layer?.cornerRadius = DevTypeTheme.Radius.control
        layer?.masksToBounds = true
        translatesAutoresizingMaskIntoConstraints = false
        registerForDraggedTypes([.fileURL])
        dtSetAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel(prompt)

        promptLabel.alignment = .center
        promptLabel.dtSetAccessibilityElement(false)
        let stack = NSStackView(views: [iconView, promptLabel])
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)

        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 14),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -14),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12)
        ])
        startObservingDisplayOptions()
    }

    override var acceptsFirstResponder: Bool { true }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        focusRing.attach(to: self)
    }

    override func becomeFirstResponder() -> Bool {
        guard acceptsFirstResponder else { return false }
        let accepted = super.becomeFirstResponder()
        if accepted {
            focusRing.didBecomeFirstResponder(in: self)
        }
        return accepted
    }

    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned {
            focusRing.didResignFirstResponder(in: self)
        }
        return resigned
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let insetRect = bounds.insetBy(dx: 1, dy: 1)
        let path = NSBezierPath(
            roundedRect: insetRect,
            xRadius: DevTypeTheme.Radius.control,
            yRadius: DevTypeTheme.Radius.control
        )
        let dash: [CGFloat] = [5, 4]
        path.setLineDash(dash, count: dash.count, phase: 0)
        path.lineWidth = isDragHighlighted ? 1.75 : 1.0
        let strokeColor = isDragHighlighted ? DevTypeTheme.accent : DevTypeTheme.subtleControlBorder
        strokeColor.setStroke()
        path.stroke()
        DevTypeTheme.drawFocusRing(
            for: self,
            cornerRadius: DevTypeTheme.Radius.control,
            policy: focusRing
        )
    }

    override func keyDown(with event: NSEvent) {
        if ModalSheetKeyboardPolicy.isActivationKey(event), activateFromKeyboardOrAccessibility() {
            return
        }
        super.keyDown(with: event)
    }

    override func accessibilityPerformPress() -> Bool {
        activateFromKeyboardOrAccessibility()
    }

    @discardableResult
    private func activateFromKeyboardOrAccessibility() -> Bool {
        guard let onClicked else { return false }
        onClicked()
        return true
    }

    override func mouseUp(with event: NSEvent) {
        let location = convert(event.locationInWindow, from: nil)
        if bounds.contains(location) {
            onClicked?()
        }
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        let urls = TranscriptionStudioDropRootView.extractFileURLs(from: sender.draggingPasteboard)
        guard !urls.isEmpty else { return [] }
        isDragHighlighted = true
        return .copy
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        isDragHighlighted = false
    }

    override func draggingEnded(_ sender: NSDraggingInfo) {
        isDragHighlighted = false
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        isDragHighlighted = false
        let urls = TranscriptionStudioDropRootView.extractFileURLs(from: sender.draggingPasteboard)
        guard !urls.isEmpty else { return false }
        onFilesDropped?(urls)
        return true
    }
}

// MARK: - Provider Option

private struct StudioProviderOption {
    let id: String
    let displayName: String
    let privacyRoute: PrivacyRoute
}

// MARK: - Queue Row Cell

private final class QueueItemCellView: NSTableCellView {
    private let titleLabel: NSTextField
    private let durationLabel: NSTextField
    private let statusLabel: NSTextField
    private let progressBar = AsyncProgressBarView()
    private let actionButton: GlassIconButton

    private var currentItemID: UUID?
    private var currentActionIsRetry = false
    var onCancelItem: ((UUID) -> Void)?
    var onRetryItem: ((UUID) -> Void)?

    init() {
        self.titleLabel = DevTypeTheme.makeLabel(
            "",
            style: .body,
            weight: .medium,
            color: DevTypeTheme.textPrimary
        )
        self.durationLabel = DevTypeTheme.makeLabel(
            "",
            style: .caption2,
            weight: .regular,
            color: DevTypeTheme.textTertiary
        )
        self.statusLabel = DevTypeTheme.makeLabel(
            "",
            style: .caption2,
            weight: .medium,
            color: DevTypeTheme.textSecondary
        )
        self.actionButton = GlassIconButton(
            symbol: "xmark",
            accessibilityLabel: LocalizationManager.shared.s("voice.studio.cancelItem"),
            diameter: 22,
            target: nil,
            action: nil
        )
        super.init(frame: .zero)
        identifier = NSUserInterfaceItemIdentifier("studio.queueCell")

        titleLabel.lineBreakMode = .byTruncatingTail
        durationLabel.dtBindFont(style: .caption2, weight: .regular, family: .monospacedDigit)
        statusLabel.dtBindFont(style: .caption2, weight: .medium, family: .monospacedDigit)

        actionButton.target = self
        actionButton.action = #selector(handleActionButton)

        let metaRow = NSStackView(views: [durationLabel, statusLabel])
        metaRow.orientation = .horizontal
        metaRow.spacing = 8
        metaRow.translatesAutoresizingMaskIntoConstraints = false

        let textColumn = NSStackView(views: [titleLabel, metaRow, progressBar])
        textColumn.orientation = .vertical
        textColumn.alignment = .leading
        textColumn.spacing = 4
        textColumn.translatesAutoresizingMaskIntoConstraints = false

        addSubview(textColumn)
        addSubview(actionButton)

        NSLayoutConstraint.activate([
            textColumn.topAnchor.constraint(equalTo: topAnchor, constant: 8),
            textColumn.bottomAnchor.constraint(lessThanOrEqualTo: bottomAnchor, constant: -8),
            textColumn.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            textColumn.trailingAnchor.constraint(equalTo: actionButton.leadingAnchor, constant: -6),

            progressBar.heightAnchor.constraint(equalToConstant: 5),
            progressBar.widthAnchor.constraint(equalTo: textColumn.widthAnchor),

            actionButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            actionButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8)
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(with item: BatchTranscriptionItem, loc: LocalizationManager) {
        currentItemID = item.id
        titleLabel.stringValue = item.fileName
        if let duration = item.durationSeconds, duration > 0 {
            durationLabel.stringValue = TranscriptExporter.formatClockTimestamp(duration)
            durationLabel.isHidden = false
        } else {
            durationLabel.stringValue = ""
            durationLabel.isHidden = true
        }

        progressBar.setAccessibilityLabel(
            VoiceWindowAccessibilityCoordinator.queueProgressLabel(
                forFileName: item.fileName,
                localization: loc
            )
        )

        switch item.status {
        case .queued:
            statusLabel.stringValue = loc.s("voice.studio.status.queued")
            statusLabel.textColor = DevTypeTheme.textTertiary
            progressBar.isHidden = true
            configureActionButton(hidden: false, retry: false, fileName: item.fileName, loc: loc)

        case .extracting:
            statusLabel.stringValue = loc.s("voice.studio.status.extracting")
            statusLabel.textColor = DevTypeTheme.accentBright
            progressBar.isHidden = false
            progressBar.fraction = 0.08
            configureActionButton(hidden: false, retry: false, fileName: item.fileName, loc: loc)

        case .transcribing(let progress):
            let pct = Int((min(max(progress, 0), 1) * 100).rounded())
            statusLabel.stringValue = "\(pct)%"
            statusLabel.textColor = DevTypeTheme.accentBright
            progressBar.isHidden = false
            progressBar.fraction = max(0.04, progress)
            configureActionButton(hidden: false, retry: false, fileName: item.fileName, loc: loc)

        case .completed:
            statusLabel.stringValue = "✓ \(loc.s("voice.studio.status.done"))"
            statusLabel.textColor = DevTypeTheme.statusGreen
            progressBar.isHidden = true
            configureActionButton(hidden: true, retry: false, fileName: item.fileName, loc: loc)

        case .failed:
            statusLabel.stringValue = loc.s("voice.studio.status.failed")
            statusLabel.textColor = DevTypeTheme.accentBright
            progressBar.isHidden = true
            configureActionButton(hidden: false, retry: true, fileName: item.fileName, loc: loc)

        case .cancelled:
            statusLabel.stringValue = loc.s("voice.studio.status.cancelled")
            statusLabel.textColor = DevTypeTheme.textTertiary
            progressBar.isHidden = true
            configureActionButton(hidden: false, retry: true, fileName: item.fileName, loc: loc)
        }

        var accessibleChildren: [NSView] = []
        if !progressBar.isHidden {
            accessibleChildren.append(progressBar)
        }
        if !actionButton.isHidden {
            accessibleChildren.append(actionButton)
        }
        dtApplyRowAccessibility(
            VoiceWindowAccessibilityCoordinator.queueItemRowDescriptor(
                for: item,
                interactiveChildren: accessibleChildren,
                localization: loc
            )
        )
    }

    private func configureActionButton(
        hidden: Bool,
        retry: Bool,
        fileName: String,
        loc: LocalizationManager
    ) {
        currentActionIsRetry = retry
        actionButton.isHidden = hidden
        let label = VoiceWindowAccessibilityCoordinator.queueActionLabel(
            forFileName: fileName,
            isRetry: retry,
            localization: loc
        )
        actionButton.toolTip = label
        actionButton.update(
            symbol: retry ? "arrow.clockwise" : "xmark",
            tint: DevTypeTheme.textPrimary,
            active: false,
            accessibilityLabel: label
        )
    }

    @objc private func handleActionButton() {
        guard let itemID = currentItemID else { return }
        if currentActionIsRetry {
            onRetryItem?(itemID)
        } else {
            onCancelItem?(itemID)
        }
    }
}

// MARK: - Transcript Segment Row Cell

private final class TranscriptSegmentCellView: NSTableCellView, NSTextFieldDelegate {
    private let timestampLabel: NSTextField
    private let bodyField: NSTextField
    private var segmentIndex: Int = 0
    var onTextEdited: ((Int, String) -> Void)?

    init() {
        self.timestampLabel = DevTypeTheme.makeLabel(
            "00:00",
            style: .footnote,
            weight: .medium,
            color: DevTypeTheme.textTertiary
        )
        self.bodyField = NSTextField(wrappingLabelWithString: "")
        super.init(frame: .zero)
        identifier = NSUserInterfaceItemIdentifier("studio.segmentCell")

        timestampLabel.dtBindFont(style: .footnote, weight: .medium, family: .monospacedDigit)
        timestampLabel.translatesAutoresizingMaskIntoConstraints = false

        bodyField.isEditable = true
        bodyField.isSelectable = true
        bodyField.isBordered = false
        bodyField.drawsBackground = false
        bodyField.lineBreakMode = .byWordWrapping
        bodyField.maximumNumberOfLines = 0
        bodyField.textColor = DevTypeTheme.textPrimary
        bodyField.dtBindFont(style: .subheadline, weight: .regular)
        bodyField.delegate = self
        bodyField.translatesAutoresizingMaskIntoConstraints = false

        addSubview(timestampLabel)
        addSubview(bodyField)

        timestampLabel.dtBindWidth(base: 58)
        NSLayoutConstraint.activate([
            timestampLabel.topAnchor.constraint(equalTo: topAnchor, constant: 8),
            timestampLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),

            bodyField.topAnchor.constraint(equalTo: topAnchor, constant: 7),
            bodyField.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -8),
            bodyField.leadingAnchor.constraint(equalTo: timestampLabel.trailingAnchor, constant: 12),
            bodyField.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14)
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(index: Int, segment: SpeechSegment, loc: LocalizationManager = .shared) {
        segmentIndex = index
        timestampLabel.stringValue = TranscriptExporter.formatClockTimestamp(segment.startSeconds)
        bodyField.stringValue = segment.text
        let fieldLabel = VoiceWindowAccessibilityCoordinator.transcriptSegmentFieldLabel(
            index: index,
            startSeconds: segment.startSeconds,
            localization: loc
        )
        bodyField.setAccessibilityLabel(fieldLabel)
        dtApplyRowAccessibility(
            VoiceWindowAccessibilityCoordinator.transcriptSegmentRowDescriptor(
                index: index,
                segment: segment,
                bodyField: bodyField,
                localization: loc
            )
        )
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        onTextEdited?(segmentIndex, bodyField.stringValue)
    }
}

// MARK: - Transcription Studio Window Controller

/// Two-pane drag-and-drop batch audio and video transcription window styled with `DevTypeTheme`.
/// Never requires microphone permission to open or process media files.
final class TranscriptionStudioWindowController: AccessibleWindowController {
    let queue: BatchTranscriptionQueue
    private let loc = LocalizationManager.shared
    private let accessibilityCoordinator: VoiceWindowAccessibilityCoordinator

    private var items: [BatchTranscriptionItem] = []
    private var selectedItemID: UUID?
    private var providerOptions: [StudioProviderOption] = []
    var selectedExportFormat: TranscriptExportFormat = .md

    let addFilesButton: CapsuleButton
    let dropZoneView: TranscriptionDropZoneView
    let queueTableView: NSTableView
    let transcriptTableView: NSTableView
    let providerPopup: NSPopUpButton
    let exportSegmentedControl: NSSegmentedControl

    private let detailMetaLabel: NSTextField
    private let placeholderTitleLabel: NSTextField
    private let placeholderSubtitleLabel: NSTextField
    private let placeholderStack: NSStackView
    private let transcriptScrollView: ThemedScrollView
    private let footerStatusLabel: NSTextField
    let footerCopyButton: CapsuleButton
    let footerExportButton: CapsuleButton
    let footerTranscribeButton: CapsuleButton

    override var keyViewLoopSections: [[NSView]] {
        [
            [addFilesButton, providerPopup],
            [dropZoneView, queueTableView],
            [exportSegmentedControl, transcriptTableView],
            [footerCopyButton, footerExportButton, footerTranscribeButton]
        ]
    }

    override var preferredInitialFocusView: NSView? {
        addFilesButton
    }

    init(
        queue: BatchTranscriptionQueue = BatchTranscriptionQueue(),
        accessibilityCoordinator: VoiceWindowAccessibilityCoordinator? = nil
    ) {
        self.queue = queue
        let loc = LocalizationManager.shared
        self.accessibilityCoordinator = accessibilityCoordinator
            ?? VoiceWindowAccessibilityCoordinator(localization: loc)

        self.addFilesButton = CapsuleButton(
            title: loc.s("voice.studio.addFiles"),
            symbol: "plus",
            style: .secondary
        )
        self.dropZoneView = TranscriptionDropZoneView(prompt: loc.s("voice.studio.dropPrompt"))
        self.queueTableView = NSTableView()
        self.transcriptTableView = NSTableView()
        self.providerPopup = DevTypeTheme.makePopUpButton(style: .footnote, weight: .medium)
        self.exportSegmentedControl = DevTypeTheme.makeSegmentedControl(
            labels: [
                loc.s("voice.studio.copy"),
                TranscriptExportFormat.txt.displayLabel,
                TranscriptExportFormat.srt.displayLabel,
                TranscriptExportFormat.vtt.displayLabel,
                TranscriptExportFormat.md.displayLabel
            ],
            trackingMode: .selectOne,
            target: nil,
            action: nil
        )
        self.detailMetaLabel = DevTypeTheme.makeLabel(
            "",
            style: .body,
            weight: .medium,
            color: DevTypeTheme.textPrimary
        )
        self.placeholderTitleLabel = DevTypeTheme.makeLabel(
            loc.s("voice.studio.emptyTitle"),
            style: .headline,
            weight: .semibold,
            color: DevTypeTheme.textPrimary,
            wrapping: true
        )
        self.placeholderSubtitleLabel = DevTypeTheme.makeLabel(
            loc.s("voice.studio.emptySubtitle"),
            style: .body,
            weight: .regular,
            color: DevTypeTheme.textSecondary,
            wrapping: true
        )
        self.placeholderStack = NSStackView(views: [placeholderTitleLabel, placeholderSubtitleLabel])
        self.transcriptScrollView = ThemedScrollView(
            border: { nil },
            borderWidth: 0,
            cornerRadius: 0
        )
        self.footerStatusLabel = DevTypeTheme.makeLabel(
            loc.s("voice.studio.footerReady"),
            style: .footnote,
            weight: .regular,
            color: DevTypeTheme.textSecondary
        )
        self.footerCopyButton = CapsuleButton(
            title: loc.s("voice.studio.copy"),
            style: .secondary
        )
        self.footerExportButton = CapsuleButton(
            title: loc.s("voice.studio.export"),
            style: .secondary
        )
        self.footerTranscribeButton = CapsuleButton(
            title: loc.s("voice.studio.transcribe"),
            style: .primary
        )

        let contentController = NSViewController()
        let root = TranscriptionStudioDropRootView(
            background: { DevTypeTheme.windowBackground },
            observesDisplayOptions: true
        )
        root.registerForDraggedTypes([.fileURL])

        // Top toolbar
        let topBar = ThemedSurfaceView(
            background: { DevTypeTheme.cardBackground },
            observesDisplayOptions: true
        )
        topBar.translatesAutoresizingMaskIntoConstraints = false

        let titleLabel = DevTypeTheme.makeLabel(
            loc.s("voice.studio.windowTitle"),
            style: .headline,
            weight: .semibold,
            color: DevTypeTheme.textPrimary
        )
        titleLabel.translatesAutoresizingMaskIntoConstraints = false

        addFilesButton.identifier = NSUserInterfaceItemIdentifier("studio.addFilesButton")

        providerPopup.translatesAutoresizingMaskIntoConstraints = false
        providerPopup.setAccessibilityLabel(loc.s("voice.studio.providerLabel"))
        providerPopup.identifier = NSUserInterfaceItemIdentifier("studio.providerPopup")

        let topBarRight = NSStackView(views: [addFilesButton, providerPopup])
        topBarRight.orientation = .horizontal
        topBarRight.spacing = 10
        topBarRight.translatesAutoresizingMaskIntoConstraints = false

        topBar.addSubview(titleLabel)
        topBar.addSubview(topBarRight)

        let topDivider = HairlineView(axis: .horizontal)

        // Left queue sidebar
        let sidebar = ThemedSurfaceView(
            background: { DevTypeTheme.cardBackground },
            observesDisplayOptions: true
        )
        sidebar.translatesAutoresizingMaskIntoConstraints = false

        let queueColumn = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("studio.queueColumn"))
        queueColumn.resizingMask = .autoresizingMask
        queueTableView.addTableColumn(queueColumn)
        queueTableView.headerView = nil
        queueTableView.backgroundColor = .clear
        queueTableView.selectionHighlightStyle = .regular
        queueTableView.intercellSpacing = NSSize(width: 0, height: 6)
        queueTableView.dtBindRowHeight(base: 64)
        queueTableView.setAccessibilityLabel(loc.s("voice.studio.queueLabel"))

        let queueScroll = ThemedScrollView(
            border: { nil },
            borderWidth: 0,
            cornerRadius: 0
        )
        queueScroll.translatesAutoresizingMaskIntoConstraints = false
        queueScroll.hasVerticalScroller = true
        queueScroll.autohidesScrollers = true
        queueScroll.borderType = .noBorder
        queueScroll.drawsBackground = false
        queueScroll.documentView = queueTableView

        sidebar.addSubview(dropZoneView)
        sidebar.addSubview(queueScroll)

        let paneDivider = HairlineView(axis: .vertical)

        // Right detail pane
        let detailPane = ThemedSurfaceView(
            background: { DevTypeTheme.windowBackground },
            observesDisplayOptions: true
        )
        detailPane.translatesAutoresizingMaskIntoConstraints = false

        let detailHeader = ThemedSurfaceView(
            background: { DevTypeTheme.cardBackground },
            observesDisplayOptions: true
        )
        detailHeader.translatesAutoresizingMaskIntoConstraints = false

        detailMetaLabel.translatesAutoresizingMaskIntoConstraints = false
        detailMetaLabel.lineBreakMode = .byTruncatingMiddle
        detailMetaLabel.dtBindFont(style: .body, weight: .medium, family: .monospacedDigit)

        exportSegmentedControl.translatesAutoresizingMaskIntoConstraints = false
        exportSegmentedControl.segmentStyle = .rounded
        exportSegmentedControl.selectedSegment = 4 // .md selected by default
        exportSegmentedControl.setAccessibilityLabel(loc.s("voice.studio.exportFormatsLabel"))
        exportSegmentedControl.identifier = NSUserInterfaceItemIdentifier("studio.exportSegments")

        detailHeader.addSubview(detailMetaLabel)
        detailHeader.addSubview(exportSegmentedControl)

        let detailHeaderDivider = HairlineView(axis: .horizontal)

        let segmentColumn = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("studio.segmentColumn"))
        segmentColumn.resizingMask = .autoresizingMask
        transcriptTableView.addTableColumn(segmentColumn)
        transcriptTableView.headerView = nil
        transcriptTableView.backgroundColor = .clear
        transcriptTableView.selectionHighlightStyle = .none
        transcriptTableView.usesAutomaticRowHeights = true
        transcriptTableView.dtBindRowHeight(base: 56)
        transcriptTableView.setAccessibilityLabel(loc.s("voice.studio.transcriptLabel"))

        transcriptScrollView.translatesAutoresizingMaskIntoConstraints = false
        transcriptScrollView.hasVerticalScroller = true
        transcriptScrollView.autohidesScrollers = true
        transcriptScrollView.borderType = .noBorder
        transcriptScrollView.drawsBackground = false
        transcriptScrollView.documentView = transcriptTableView

        placeholderTitleLabel.alignment = .center
        placeholderSubtitleLabel.alignment = .center
        placeholderStack.orientation = .vertical
        placeholderStack.alignment = .centerX
        placeholderStack.spacing = 8
        placeholderStack.translatesAutoresizingMaskIntoConstraints = false

        detailPane.addSubview(detailHeader)
        detailPane.addSubview(detailHeaderDivider)
        detailPane.addSubview(transcriptScrollView)
        detailPane.addSubview(placeholderStack)

        // Footer bar
        let footerDivider = HairlineView(axis: .horizontal)
        let footerBar = ThemedSurfaceView(
            background: { DevTypeTheme.cardBackground },
            observesDisplayOptions: true
        )
        footerBar.translatesAutoresizingMaskIntoConstraints = false

        footerStatusLabel.translatesAutoresizingMaskIntoConstraints = false
        let footerButtons = NSStackView(views: [footerCopyButton, footerExportButton, footerTranscribeButton])
        footerButtons.orientation = .horizontal
        footerButtons.spacing = 8
        footerButtons.translatesAutoresizingMaskIntoConstraints = false

        footerBar.addSubview(footerStatusLabel)
        footerBar.addSubview(footerButtons)

        topBar.dtBindHeight(base: 52)
        footerBar.dtBindHeight(base: 52)
        root.addSubview(topBar)
        root.addSubview(topDivider)
        root.addSubview(sidebar)
        root.addSubview(paneDivider)
        root.addSubview(detailPane)
        root.addSubview(footerDivider)
        root.addSubview(footerBar)

        detailHeader.dtBindHeight(base: 46)
        NSLayoutConstraint.activate([
            topBar.topAnchor.constraint(equalTo: root.topAnchor),
            topBar.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            topBar.trailingAnchor.constraint(equalTo: root.trailingAnchor),

            titleLabel.centerYAnchor.constraint(equalTo: topBar.centerYAnchor),
            titleLabel.leadingAnchor.constraint(equalTo: topBar.leadingAnchor, constant: 18),
            topBarRight.centerYAnchor.constraint(equalTo: topBar.centerYAnchor),
            topBarRight.trailingAnchor.constraint(equalTo: topBar.trailingAnchor, constant: -16),
            topBarRight.leadingAnchor.constraint(greaterThanOrEqualTo: titleLabel.trailingAnchor, constant: 12),

            topDivider.topAnchor.constraint(equalTo: topBar.bottomAnchor),
            topDivider.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            topDivider.trailingAnchor.constraint(equalTo: root.trailingAnchor),

            sidebar.topAnchor.constraint(equalTo: topDivider.bottomAnchor),
            sidebar.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            sidebar.bottomAnchor.constraint(equalTo: footerDivider.topAnchor),
            sidebar.widthAnchor.constraint(equalToConstant: 280),

            dropZoneView.topAnchor.constraint(equalTo: sidebar.topAnchor, constant: 12),
            dropZoneView.leadingAnchor.constraint(equalTo: sidebar.leadingAnchor, constant: 12),
            dropZoneView.trailingAnchor.constraint(equalTo: sidebar.trailingAnchor, constant: -12),

            queueScroll.topAnchor.constraint(equalTo: dropZoneView.bottomAnchor, constant: 12),
            queueScroll.leadingAnchor.constraint(equalTo: sidebar.leadingAnchor, constant: 8),
            queueScroll.trailingAnchor.constraint(equalTo: sidebar.trailingAnchor, constant: -8),
            queueScroll.bottomAnchor.constraint(equalTo: sidebar.bottomAnchor, constant: -8),

            paneDivider.topAnchor.constraint(equalTo: topDivider.bottomAnchor),
            paneDivider.leadingAnchor.constraint(equalTo: sidebar.trailingAnchor),
            paneDivider.bottomAnchor.constraint(equalTo: footerDivider.topAnchor),

            detailPane.topAnchor.constraint(equalTo: topDivider.bottomAnchor),
            detailPane.leadingAnchor.constraint(equalTo: paneDivider.trailingAnchor),
            detailPane.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            detailPane.bottomAnchor.constraint(equalTo: footerDivider.topAnchor),

            detailHeader.topAnchor.constraint(equalTo: detailPane.topAnchor),
            detailHeader.leadingAnchor.constraint(equalTo: detailPane.leadingAnchor),
            detailHeader.trailingAnchor.constraint(equalTo: detailPane.trailingAnchor),

            detailMetaLabel.centerYAnchor.constraint(equalTo: detailHeader.centerYAnchor),
            detailMetaLabel.leadingAnchor.constraint(equalTo: detailHeader.leadingAnchor, constant: 16),
            exportSegmentedControl.centerYAnchor.constraint(equalTo: detailHeader.centerYAnchor),
            exportSegmentedControl.trailingAnchor.constraint(equalTo: detailHeader.trailingAnchor, constant: -16),
            detailMetaLabel.trailingAnchor.constraint(lessThanOrEqualTo: exportSegmentedControl.leadingAnchor, constant: -12),

            detailHeaderDivider.topAnchor.constraint(equalTo: detailHeader.bottomAnchor),
            detailHeaderDivider.leadingAnchor.constraint(equalTo: detailPane.leadingAnchor),
            detailHeaderDivider.trailingAnchor.constraint(equalTo: detailPane.trailingAnchor),

            transcriptScrollView.topAnchor.constraint(equalTo: detailHeaderDivider.bottomAnchor),
            transcriptScrollView.leadingAnchor.constraint(equalTo: detailPane.leadingAnchor),
            transcriptScrollView.trailingAnchor.constraint(equalTo: detailPane.trailingAnchor),
            transcriptScrollView.bottomAnchor.constraint(equalTo: detailPane.bottomAnchor),

            placeholderStack.centerXAnchor.constraint(equalTo: detailPane.centerXAnchor),
            placeholderStack.centerYAnchor.constraint(equalTo: detailPane.centerYAnchor, constant: 12),
            placeholderStack.widthAnchor.constraint(lessThanOrEqualTo: detailPane.widthAnchor, constant: -64),

            footerDivider.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            footerDivider.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            footerDivider.bottomAnchor.constraint(equalTo: footerBar.topAnchor),

            footerBar.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            footerBar.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            footerBar.bottomAnchor.constraint(equalTo: root.bottomAnchor),

            footerStatusLabel.centerYAnchor.constraint(equalTo: footerBar.centerYAnchor),
            footerStatusLabel.leadingAnchor.constraint(equalTo: footerBar.leadingAnchor, constant: 16),
            footerButtons.centerYAnchor.constraint(equalTo: footerBar.centerYAnchor),
            footerButtons.trailingAnchor.constraint(equalTo: footerBar.trailingAnchor, constant: -16),
            footerStatusLabel.trailingAnchor.constraint(lessThanOrEqualTo: footerButtons.leadingAnchor, constant: -12)
        ])

        contentController.view = root

        let window = NSWindow(contentViewController: contentController)
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.setContentSize(NSSize(width: 960, height: 620))
        window.minSize = NSSize(width: 720, height: 480)
        DevTypeTheme.styleWindow(window, title: loc.s("voice.studio.windowTitle"))
        window.dtRestoreFrame(named: "DevTypeTranscriptionStudioWindow")
        window.isReleasedWhenClosed = false

        super.init(window: window)

        queueTableView.dataSource = self
        queueTableView.delegate = self
        transcriptTableView.dataSource = self
        transcriptTableView.delegate = self

        addFilesButton.target = self
        addFilesButton.action = #selector(addFilesClicked)
        providerPopup.target = self
        providerPopup.action = #selector(providerSelectionChanged)
        exportSegmentedControl.target = self
        exportSegmentedControl.action = #selector(exportSegmentChanged)
        footerCopyButton.target = self
        footerCopyButton.action = #selector(copySelectedTranscript)
        footerExportButton.target = self
        footerExportButton.action = #selector(exportSelectedTranscript)
        footerTranscribeButton.target = self
        footerTranscribeButton.action = #selector(transcribeButtonClicked)

        root.onFilesDropped = { [weak self] urls in
            self?.handleDroppedURLs(urls)
        }
        root.onDragHoverChanged = { [weak self] hovering in
            self?.dropZoneView.isDragHighlighted = hovering
        }
        dropZoneView.onFilesDropped = { [weak self] urls in
            self?.handleDroppedURLs(urls)
        }
        dropZoneView.onClicked = { [weak self] in
            self?.addFilesClicked()
        }

        populateProviderSelector()
        bindQueueUpdates()
        updateDetailPane()
        rebuildKeyViewLoop()

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleWindowWillClose),
            name: NSWindow.willCloseNotification,
            object: window
        )
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    // MARK: - Public / Internal Actions

    func showAndActivate() {
        guard let window else { return }
        populateProviderSelector()
        orderFrontAndFocus(context: "TranscriptionStudio")
        NSApp.activate(ignoringOtherApps: true)
    }

    /// Where queued files came from. Finder "Open With" is not a click inside the Studio, so
    /// it must not start a cloud upload on its own.
    enum EnqueueOrigin {
        case studio
        case openWith
    }

    /// Files added from inside the Studio (drop, Add Files…) start at once. Files handed over
    /// by Finder "Open With" start at once only for a provider that keeps audio on this Mac;
    /// for a cloud provider they wait for an explicit Transcribe click, even with consent.
    static func shouldAutoStart(origin: EnqueueOrigin, providerRoute: PrivacyRoute?) -> Bool {
        switch origin {
        case .studio:
            return true
        case .openWith:
            guard let providerRoute else { return false }
            return !providerRoute.permits(.cloudPermitted)
        }
    }

    func enqueueFiles(_ urls: [URL], origin: EnqueueOrigin = .studio) {
        let autoStart = Self.shouldAutoStart(origin: origin, providerRoute: selectedProviderOption()?.privacyRoute)
        let supported = urls.filter { MediaAudioExtractor.isSupportedMediaURL($0) }
        if supported.count < urls.count {
            ToastPanel.show(loc.s("voice.studio.unsupportedFiles"), symbol: "exclamationmark.triangle")
        }
        guard !supported.isEmpty else { return }

        Task { [weak self] in
            guard let self else { return }
            let added = await self.queue.enqueue(urls: supported, autoStart: autoStart)
            await MainActor.run {
                if self.selectedItemID == nil, let first = added.first {
                    self.selectedItemID = first.id
                }
            }
        }
    }

    func handleDroppedURLs(_ urls: [URL]) {
        enqueueFiles(urls)
    }

    func cancelActiveAndCleanup() {
        Task { [queue] in
            await queue.cancelAll()
        }
    }

    // MARK: - Provider Selector (PrivacyRoute-Aware)

    private func populateProviderSelector() {
        let currentEngine = VoicePreferences.transcriptionEngine
        let activeRoute = VoiceSessionSnapshotFactory.privacyRoute(for: currentEngine)
        let hasCloudConsent = VoicePreferences.hasCloudAudioConsent

        var options: [StudioProviderOption] = [
            StudioProviderOption(
                id: VoiceSessionSnapshotFactory.ProviderID.whisperInProcess,
                displayName: TranscriptionEngine.whisperLocal.displayName,
                privacyRoute: .onDeviceOnly
            )
        ]

        let appleID: String
        if #available(macOS 26.0, *) {
            appleID = VoiceSessionSnapshotFactory.ProviderID.appleSpeechAnalyzer
        } else {
            appleID = VoiceSessionSnapshotFactory.ProviderID.appleSpeechLegacy
        }
        options.append(
            StudioProviderOption(
                id: appleID,
                displayName: TranscriptionEngine.appleSpeech.displayName,
                privacyRoute: .onDeviceOnly
            )
        )

        if activeRoute.permits(.cloudPermitted) && hasCloudConsent {
            options.append(
                StudioProviderOption(
                    id: VoiceSessionSnapshotFactory.ProviderID.gemini,
                    displayName: TranscriptionEngine.gemini.displayName,
                    privacyRoute: .cloudPermitted
                )
            )
        }

        let previousSelectedID = selectedProviderOption()?.id
        providerOptions = options
        providerPopup.removeAllItems()
        for option in options {
            providerPopup.addItem(withTitle: option.displayName)
        }

        let defaultPreferredID: String
        switch currentEngine {
        case .whisperLocal:
            defaultPreferredID = VoiceSessionSnapshotFactory.ProviderID.whisperInProcess
        case .gemini:
            defaultPreferredID = VoiceSessionSnapshotFactory.ProviderID.gemini
        case .appleSpeech, .localLLM:
            defaultPreferredID = appleID
        }

        let targetID = previousSelectedID ?? defaultPreferredID
        if let idx = options.firstIndex(where: { $0.id == targetID }) {
            providerPopup.selectItem(at: idx)
        } else if !options.isEmpty {
            providerPopup.selectItem(at: 0)
        }
        applySelectedProviderConfiguration()
    }

    private func selectedProviderOption() -> StudioProviderOption? {
        let index = providerPopup.indexOfSelectedItem
        guard providerOptions.indices.contains(index) else { return nil }
        return providerOptions[index]
    }

    private func applySelectedProviderConfiguration() {
        guard let option = selectedProviderOption() else { return }
        let dictionary = VoicePreferences.customDictionary
        let config = BatchTranscriptionConfiguration(
            preferredProviderID: option.id,
            privacyRoute: option.privacyRoute,
            locale: VoicePreferences.dictationLanguage.resolvedLocale(),
            dictationLanguage: VoicePreferences.dictationLanguage,
            vocabulary: VocabularySnapshot(
                terms: Array(Set(dictionary.values)).sorted(),
                replacements: dictionary
            ),
            correctionPolicy: BatchTranscriptionConfiguration.defaultStudioCorrectionPolicy,
            chunkOverlapSeconds: BatchTranscriptionConfiguration.defaultChunkOverlapSeconds
        )
        Task { [queue] in
            await queue.updateConfiguration(config)
        }
    }

    // MARK: - Queue Binding

    private func bindQueueUpdates() {
        Task { [weak self] in
            guard let self else { return }
            await self.queue.setOnChange { [weak self] snapshot in
                Task { @MainActor [weak self] in
                    self?.applyQueueSnapshot(snapshot)
                }
            }
            let initial = await self.queue.itemsSnapshot()
            await MainActor.run {
                self.accessibilityCoordinator.seedBatchStatuses(from: initial)
                self.applyQueueSnapshot(initial, announceTransitions: false)
            }
        }
    }

    @MainActor
    func applyQueueSnapshot(
        _ snapshot: [BatchTranscriptionItem],
        announceTransitions: Bool = true
    ) {
        items = snapshot
        if let selectedItemID, !items.contains(where: { $0.id == selectedItemID }) {
            self.selectedItemID = items.first?.id
        } else if selectedItemID == nil {
            selectedItemID = items.first?.id
        }

        queueTableView.reloadData()
        if let selectedItemID,
           let row = items.firstIndex(where: { $0.id == selectedItemID }),
           queueTableView.selectedRow != row {
            queueTableView.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        }
        updateDetailPane()
        if announceTransitions {
            accessibilityCoordinator.announceBatchStatusTransitions(for: snapshot)
        }
    }

    private func selectedItem() -> BatchTranscriptionItem? {
        guard let selectedItemID else { return nil }
        return items.first { $0.id == selectedItemID }
    }

    private func updateDetailPane() {
        guard let item = selectedItem() else {
            detailMetaLabel.stringValue = ""
            placeholderTitleLabel.stringValue = loc.s("voice.studio.emptyTitle")
            placeholderSubtitleLabel.stringValue = loc.s("voice.studio.emptySubtitle")
            placeholderStack.isHidden = false
            transcriptScrollView.isHidden = true
            footerCopyButton.isEnabled = false
            footerExportButton.isEnabled = false
            transcriptTableView.reloadData()
            return
        }

        var metaParts: [String] = [item.fileName]
        if let duration = item.durationSeconds, duration > 0 {
            metaParts.append(TranscriptExporter.formatClockTimestamp(duration))
        }
        if !item.segments.isEmpty {
            metaParts.append(loc.s("voice.studio.words", item.wordCount))
        }
        detailMetaLabel.stringValue = metaParts.joined(separator: "  ·  ")

        let hasTranscript = !item.segments.isEmpty
        footerCopyButton.isEnabled = hasTranscript
        footerExportButton.isEnabled = hasTranscript

        if hasTranscript {
            placeholderStack.isHidden = true
            transcriptScrollView.isHidden = false
            transcriptTableView.reloadData()
        } else {
            transcriptScrollView.isHidden = true
            placeholderStack.isHidden = false
            switch item.status {
            case .queued:
                placeholderTitleLabel.stringValue = item.fileName
                placeholderSubtitleLabel.stringValue = loc.s("voice.studio.status.queued")
            case .extracting:
                placeholderTitleLabel.stringValue = item.fileName
                placeholderSubtitleLabel.stringValue = loc.s("voice.studio.status.extracting")
            case .transcribing(let progress):
                placeholderTitleLabel.stringValue = item.fileName
                let pct = Int((min(max(progress, 0), 1) * 100).rounded())
                placeholderSubtitleLabel.stringValue = "\(loc.s("voice.studio.inProgressDetail")) (\(pct)%)"
            case .failed(let message):
                placeholderTitleLabel.stringValue = loc.s("voice.studio.status.failed")
                placeholderSubtitleLabel.stringValue = message
            case .cancelled:
                placeholderTitleLabel.stringValue = item.fileName
                placeholderSubtitleLabel.stringValue = loc.s("voice.studio.status.cancelled")
            case .completed:
                placeholderTitleLabel.stringValue = item.fileName
                placeholderSubtitleLabel.stringValue = loc.s("voice.studio.status.done")
            }
        }
    }

    // MARK: - Actions

    @objc private func addFilesClicked() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = [.audio, .movie, .mpeg4Movie, .quickTimeMovie, .mp3, .wav]

        let handleSelection: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard response == .OK else { return }
            self?.enqueueFiles(panel.urls)
        }

        if let window {
            panel.beginSheetModal(for: window, completionHandler: handleSelection)
        } else {
            handleSelection(panel.runModal())
        }
    }

    @objc private func providerSelectionChanged() {
        applySelectedProviderConfiguration()
    }

    @objc private func exportSegmentChanged() {
        switch exportSegmentedControl.selectedSegment {
        case 0:
            copySelectedTranscript()
            // Restore highlight to the active export format segment.
            exportSegmentedControl.selectedSegment = segmentIndex(for: selectedExportFormat)
        case 1:
            selectedExportFormat = .txt
        case 2:
            selectedExportFormat = .srt
        case 3:
            selectedExportFormat = .vtt
        case 4:
            selectedExportFormat = .md
        default:
            break
        }
    }

    private func segmentIndex(for format: TranscriptExportFormat) -> Int {
        switch format {
        case .txt: return 1
        case .srt: return 2
        case .vtt: return 3
        case .md: return 4
        }
    }

    @objc private func copySelectedTranscript() {
        guard let item = selectedItem(), !item.segments.isEmpty else { return }
        let exported = TranscriptExporter.export(
            segments: item.segments,
            format: selectedExportFormat,
            title: item.fileName
        )
        if PasteboardBroker.shared.writeUserClipboardString(exported) {
            ToastPanel.show(loc.s("voice.studio.copied"), symbol: "doc.on.doc")
        }
    }

    @objc private func exportSelectedTranscript() {
        guard let item = selectedItem(), !item.segments.isEmpty else { return }
        let format = selectedExportFormat
        let baseName = item.sourceURL.deletingPathExtension().lastPathComponent
        let suggestedName = "\(baseName).\(format.fileExtension)"

        let panel = NSSavePanel()
        panel.nameFieldStringValue = suggestedName
        if let utType = UTType(filenameExtension: format.fileExtension) {
            panel.allowedContentTypes = [utType]
        }

        let performSave: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard let self, response == .OK, let destination = panel.url else { return }
            do {
                try TranscriptExporter.write(
                    segments: item.segments,
                    format: format,
                    title: item.fileName,
                    to: destination
                )
                ToastPanel.show(self.loc.s("voice.studio.exported"), symbol: "square.and.arrow.up")
            } catch {
                DevTypeAlert.warn(
                    title: self.loc.s("voice.studio.exportFailed.title"),
                    message: self.loc.s("voice.studio.exportFailed.message", error.localizedDescription),
                    window: self.window
                )
            }
        }

        if let window {
            panel.beginSheetModal(for: window, completionHandler: performSave)
        } else {
            performSave(panel.runModal())
        }
    }

    @objc private func transcribeButtonClicked() {
        if items.isEmpty {
            addFilesClicked()
            return
        }
        if let selected = selectedItem(),
           selected.status == .cancelled || isFailedStatus(selected.status) {
            Task { [queue] in
                await queue.retry(id: selected.id)
            }
            return
        }
        Task { [queue] in
            await queue.startProcessing()
        }
    }

    private func isFailedStatus(_ status: BatchTranscriptionStatus) -> Bool {
        if case .failed = status { return true }
        return false
    }

    @objc private func handleWindowWillClose(_ notification: Notification) {
        accessibilityCoordinator.reset()
        cancelActiveAndCleanup()
    }
}

// MARK: - NSTableViewDataSource & NSTableViewDelegate

extension TranscriptionStudioWindowController: NSTableViewDataSource, NSTableViewDelegate {
    func numberOfRows(in tableView: NSTableView) -> Int {
        if tableView === queueTableView {
            return items.count
        }
        return selectedItem()?.segments.count ?? 0
    }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        if tableView === queueTableView {
            return RoundedSelectionRowView()
        }
        return nil
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        if tableView === queueTableView {
            guard items.indices.contains(row) else { return nil }
            let item = items[row]
            let id = NSUserInterfaceItemIdentifier("studio.queueCell")
            let cell = (tableView.makeView(withIdentifier: id, owner: self) as? QueueItemCellView)
                ?? QueueItemCellView()
            cell.configure(with: item, loc: loc)
            cell.onCancelItem = { [weak self] itemID in
                guard let self else { return }
                Task { await self.queue.cancel(id: itemID) }
            }
            cell.onRetryItem = { [weak self] itemID in
                guard let self else { return }
                Task { await self.queue.retry(id: itemID) }
            }
            return cell
        }

        guard let item = selectedItem(), item.segments.indices.contains(row) else { return nil }
        let segment = item.segments[row]
        let id = NSUserInterfaceItemIdentifier("studio.segmentCell")
        let cell = (tableView.makeView(withIdentifier: id, owner: self) as? TranscriptSegmentCellView)
            ?? TranscriptSegmentCellView()
        cell.configure(index: row, segment: segment, loc: loc)
        cell.onTextEdited = { [weak self] segmentIndex, updatedText in
            guard let self, let currentItemID = self.selectedItemID else { return }
            Task {
                await self.queue.updateSegmentText(
                    itemID: currentItemID,
                    segmentIndex: segmentIndex,
                    text: updatedText
                )
            }
        }
        return cell
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        guard let table = notification.object as? NSTableView, table === queueTableView else { return }
        let row = queueTableView.selectedRow
        if items.indices.contains(row) {
            selectedItemID = items[row].id
        } else {
            selectedItemID = nil
        }
        updateDetailPane()
    }
}
