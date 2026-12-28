import AppKit
import ExpanderEngine
import UniformTypeIdentifiers

/// One canonical projection for both the on-screen diagnostics preview and Copy.
/// Keeping the exact text here prevents a filtered preview from silently copying a
/// different, unfiltered report.
struct DiagnosticReportProjection: Equatable {
    let text: String
    let matchingLineCount: Int
    let totalLineCount: Int
    let isFiltered: Bool

    var isCopyable: Bool { !text.isEmpty }

    static func make(report: String, query: String) -> DiagnosticReportProjection {
        let normalizedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let lines = report.components(separatedBy: .newlines)
        guard !normalizedQuery.isEmpty else {
            return DiagnosticReportProjection(
                text: report,
                matchingLineCount: lines.count,
                totalLineCount: lines.count,
                isFiltered: false
            )
        }

        let matches = lines.filter {
            $0.range(
                of: normalizedQuery,
                options: [.caseInsensitive, .diacriticInsensitive]
            ) != nil
        }
        return DiagnosticReportProjection(
            text: matches.joined(separator: "\n"),
            matchingLineCount: matches.count,
            totalLineCount: lines.count,
            isFiltered: true
        )
    }
}

enum DiagnosticLogExportError: Error, Equatable {
    case emptyReport
}

/// Pure file-export helpers for the Diagnostics pane so filename formatting, UTF-8 writing, and
/// empty-projection guards are deterministic and unit-testable without presenting an `NSSavePanel`.
enum DiagnosticLogExporter {
    static func suggestedFileName(
        date: Date = Date(),
        timeZone: TimeZone = .current
    ) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy-MM-dd-HHmmss"
        return "DevType-Diagnostics-\(formatter.string(from: date)).txt"
    }

    @discardableResult
    static func write(
        projection: DiagnosticReportProjection,
        to url: URL,
        writer: (Data, URL) throws -> Void = { data, destination in
            try data.write(to: destination, options: .atomic)
        }
    ) throws -> Int {
        guard projection.isCopyable else {
            throw DiagnosticLogExportError.emptyReport
        }
        let data = Data(projection.text.utf8)
        try writer(data, url)
        return data.count
    }
}

/// Evidence half of Permission Recovery: binary identity, inject health, and the
/// OSLog dump. Nothing here changes state — the Status tab owns every fix action,
/// so this pane can stay collapsed until someone actually needs to file a bug.
final class PermissionDiagnosticsController: NSViewController {
    /// Pushed in by the host on every refresh, so both tabs render one probe
    /// instead of each running their own.
    struct Evidence {
        var bundleID: String
        var appPath: String
        var cdHash: String?
        var designatedRequirement: String?
        var siblingPaths: [String]
        var injectHealth: String
    }

    private let bundleIDLabel = NSTextField(labelWithString: "")
    private let appPathLabel = NSTextField(labelWithString: "")
    private let cdHashLabel = NSTextField(wrappingLabelWithString: "")
    private let designatedRequirementLabel = NSTextField(wrappingLabelWithString: "")
    private let siblingsLabel = NSTextField(wrappingLabelWithString: "")
    private let injectHealthLabel = NSTextField(wrappingLabelWithString: "")

    private var copyLogsButton: CapsuleButton?
    private var exportLogsButton: CapsuleButton?
    private var reportIssueButton: CapsuleButton?
    private var refreshLogsButton: CapsuleButton?
    private var logsPreviewView: NSTextView?
    private var logsStatusLabel: NSTextField?
    private var logFilterField: NSSearchField?
    /// Last built report, kept so the filter field can re-slice without a rebuild.
    private var lastReport = ""

    /// The report reads OSLogStore, so it is built on demand — opening Recovery
    /// or returning from System Settings must not pay for it.
    private var isBuildingReport = false
    private var isExportPanelOpen = false
    private var pendingEvidence: Evidence?
    /// Injectable URL opener so unit tests can verify generated issue URLs without launching a browser.
    var openURL: (URL) -> Void = { _ = NSWorkspace.shared.open($0) }

    private let crashHistoryStore: CrashHistoryStore
    private var crashRecords: [CrashIncidentRecord] = []
    private var crashHistoryPopup: NSPopUpButton?
    private var crashHistoryEmptyLabel: NSTextField?
    private var crashHistoryMetadataLabel: NSTextField?
    private var crashHistoryStatusLabel: NSTextField?
    private var exportCrashBundleButton: CapsuleButton?
    private var inspectCrashButton: CapsuleButton?
    private var revealCrashBundleButton: CapsuleButton?
    private var lastExportedCrashBundleURL: URL?
    private var isExportingCrashBundle = false
    private var crashReporterController: CrashReporterWindowController?

    // §6.1: this file had zero `loc.s` calls.
    private let loc = LocalizationManager.shared
    private let announcementCoordinator: VoiceOverAnnouncementCoordinator
    let focusManager = WindowFocusManager()

    init(
        crashHistoryStore: CrashHistoryStore = .shared,
        announcementCoordinator: VoiceOverAnnouncementCoordinator = VoiceOverAnnouncementCoordinator()
    ) {
        self.crashHistoryStore = crashHistoryStore
        self.announcementCoordinator = announcementCoordinator
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    // MARK: - Layout

    override func loadView() {
        let root = ThemedSurfaceView()
        root.translatesAutoresizingMaskIntoConstraints = false
        root.onDidMoveToWindow = { [weak self] window in
            guard let self else { return }
            if let window, self.parent == nil {
                self.focusManager.attach(
                    to: window,
                    rootView: self.view,
                    preferredInitialFirstResponder: { [weak self] in self?.logFilterField }
                )
            } else if window == nil {
                self.focusManager.detach()
            }
        }

        let scrollView = NSScrollView()
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder
        scrollView.drawsBackground = false

        let document = FlippedView()
        document.translatesAutoresizingMaskIntoConstraints = false
        scrollView.documentView = document

        let identityCard = makeIdentityCard()
        let crashHistoryCard = makeCrashHistoryCard()
        let logsCard = makeLogsCard()

        document.addSubview(identityCard)
        document.addSubview(crashHistoryCard)
        document.addSubview(logsCard)
        root.addSubview(scrollView)

        NSLayoutConstraint.activate([
            scrollView.topAnchor.constraint(equalTo: root.topAnchor),
            scrollView.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: root.bottomAnchor),

            document.widthAnchor.constraint(equalTo: scrollView.contentView.widthAnchor),

            identityCard.topAnchor.constraint(equalTo: document.topAnchor),
            identityCard.leadingAnchor.constraint(equalTo: document.leadingAnchor),
            identityCard.trailingAnchor.constraint(equalTo: document.trailingAnchor),

            crashHistoryCard.topAnchor.constraint(equalTo: identityCard.bottomAnchor, constant: 14),
            crashHistoryCard.leadingAnchor.constraint(equalTo: document.leadingAnchor),
            crashHistoryCard.trailingAnchor.constraint(equalTo: document.trailingAnchor),

            logsCard.topAnchor.constraint(equalTo: crashHistoryCard.bottomAnchor, constant: 14),
            logsCard.leadingAnchor.constraint(equalTo: document.leadingAnchor),
            logsCard.trailingAnchor.constraint(equalTo: document.trailingAnchor),
            logsCard.bottomAnchor.constraint(equalTo: document.bottomAnchor, constant: -4)
        ])

        view = root
        reloadCrashHistory()
    }

    private func makeCard() -> GlassCardView { DevTypeTheme.makeGlassCard() }

    private func makeIdentityCard() -> GlassCardView {
        let card = makeCard()

        let badge = IconBadgeView(symbol: "number.square", tint: DevTypeTheme.accent, size: 30, pointSize: 13)
        let header = DevTypeTheme.makeLabel(
            loc.s("diagnostics.identity.title"),
            style: .body, weight: .bold,
            color: DevTypeTheme.textPrimary
        )
        header.translatesAutoresizingMaskIntoConstraints = false

        let hint = NSTextField(wrappingLabelWithString: loc.s("diagnostics.identity.hint"))
        hint.dtBindFont(style: .caption2)
        hint.textColor = DevTypeTheme.textSecondary
        hint.preferredMaxLayoutWidth = 520

        for label in [bundleIDLabel, appPathLabel, cdHashLabel, designatedRequirementLabel] {
            label.dtBindFont(style: .caption2, weight: label === bundleIDLabel ? .semibold : .regular, family: .monospaced)
            label.textColor = label === bundleIDLabel ? DevTypeTheme.accentBright : DevTypeTheme.textSecondary
        }
        appPathLabel.maximumNumberOfLines = 3
        appPathLabel.cell?.truncatesLastVisibleLine = true
        for wrappingCodeLabel in [cdHashLabel, designatedRequirementLabel] {
            wrappingCodeLabel.lineBreakMode = .byCharWrapping
            wrappingCodeLabel.maximumNumberOfLines = 0
            wrappingCodeLabel.cell?.wraps = true
            wrappingCodeLabel.cell?.truncatesLastVisibleLine = false
            wrappingCodeLabel.setContentCompressionResistancePriority(.required, for: .vertical)
            wrappingCodeLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }
        designatedRequirementLabel.isHidden = true
        siblingsLabel.dtBindFont(style: .caption2, family: .monospaced)
        siblingsLabel.textColor = DevTypeTheme.statusOrange
        siblingsLabel.preferredMaxLayoutWidth = 520
        siblingsLabel.isHidden = true
        injectHealthLabel.dtBindFont(style: .caption2, weight: .medium)
        injectHealthLabel.textColor = DevTypeTheme.textSecondary
        injectHealthLabel.preferredMaxLayoutWidth = 520

        let divider = DevTypeTheme.makeHairline()
        let stack = NSStackView(views: [
            hint, bundleIDLabel, appPathLabel, cdHashLabel, designatedRequirementLabel, siblingsLabel,
            divider, injectHealthLabel
        ])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        stack.detachesHiddenViews = true
        stack.translatesAutoresizingMaskIntoConstraints = false

        card.contentView.addSubview(badge)
        card.contentView.addSubview(header)
        card.contentView.addSubview(stack)
        NSLayoutConstraint.activate([
            badge.topAnchor.constraint(equalTo: card.contentView.topAnchor, constant: 14),
            badge.leadingAnchor.constraint(equalTo: card.contentView.leadingAnchor, constant: 16),
            header.leadingAnchor.constraint(equalTo: badge.trailingAnchor, constant: 10),
            header.centerYAnchor.constraint(equalTo: badge.centerYAnchor),

            stack.topAnchor.constraint(equalTo: badge.bottomAnchor, constant: 10),
            stack.leadingAnchor.constraint(equalTo: card.contentView.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: card.contentView.trailingAnchor, constant: -16),
            card.bottomAnchor.constraint(equalTo: stack.bottomAnchor, constant: 14),
            // A wrapping NSTextField's frame is its alignment rect plus 2pt on each side, and the
            // stack lays out alignment rects. Equal widths left each label's frame 2pt past the
            // stack's trailing edge; inset by those 4pt so the frame stays inside the card.
            cdHashLabel.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -4),
            designatedRequirementLabel.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -4),
            // Leading-aligned stack hugs its content, so the rule needs its own width.
            divider.widthAnchor.constraint(equalTo: stack.widthAnchor)
        ])
        return card
    }

    private func makeCrashHistoryCard() -> GlassCardView {
        let card = makeCard()

        let badge = IconBadgeView(
            symbol: "clock.arrow.circlepath",
            tint: DevTypeTheme.statusOrange,
            size: 30,
            pointSize: 13
        )
        let header = DevTypeTheme.makeLabel(
            loc.s("diagnostics.crashes.title"),
            style: .body,
            weight: .bold,
            color: DevTypeTheme.textPrimary
        )
        header.translatesAutoresizingMaskIntoConstraints = false

        let hint = NSTextField(wrappingLabelWithString: loc.s("diagnostics.crashes.hint"))
        hint.dtBindFont(style: .caption2)
        hint.textColor = DevTypeTheme.textSecondary
        hint.preferredMaxLayoutWidth = 520

        let emptyLabel = NSTextField(wrappingLabelWithString: loc.s("diagnostics.crashes.empty"))
        emptyLabel.dtBindFont(style: .caption2)
        emptyLabel.textColor = DevTypeTheme.textSecondary
        emptyLabel.preferredMaxLayoutWidth = 520
        crashHistoryEmptyLabel = emptyLabel

        let popup = DevTypeTheme.makePopUpButton()
        popup.translatesAutoresizingMaskIntoConstraints = false
        popup.target = self
        popup.action = #selector(crashHistorySelectionChanged(_:))
        popup.setAccessibilityLabel(loc.s("diagnostics.crashes.selector"))
        crashHistoryPopup = popup

        let metadata = NSTextField(wrappingLabelWithString: "")
        metadata.dtBindFont(style: .caption2, family: .monospaced)
        metadata.textColor = DevTypeTheme.textSecondary
        metadata.preferredMaxLayoutWidth = 520
        crashHistoryMetadataLabel = metadata

        let status = NSTextField(wrappingLabelWithString: "")
        status.dtBindFont(style: .caption2)
        status.textColor = DevTypeTheme.textSecondary
        status.preferredMaxLayoutWidth = 520
        status.isHidden = true
        crashHistoryStatusLabel = status

        let exportButton = CapsuleButton(
            title: loc.s("diagnostics.crashes.export"),
            symbol: "square.and.arrow.down",
            style: .primary,
            target: self,
            action: #selector(exportSelectedCrashBundle)
        )
        exportButton.setAccessibilityLabel(loc.s("diagnostics.crashes.export"))
        exportCrashBundleButton = exportButton

        let inspectButton = CapsuleButton(
            title: loc.s("diagnostics.crashes.inspect"),
            symbol: "exclamationmark.triangle",
            style: .secondary,
            target: self,
            action: #selector(inspectSelectedCrash)
        )
        inspectButton.setAccessibilityLabel(loc.s("diagnostics.crashes.inspect"))
        inspectCrashButton = inspectButton

        let revealButton = CapsuleButton(
            title: loc.s("crash.action.reveal"),
            symbol: "folder",
            style: .secondary,
            target: self,
            action: #selector(revealExportedCrashBundle)
        )
        revealButton.setAccessibilityLabel(loc.s("crash.action.reveal"))
        revealButton.isHidden = true
        revealCrashBundleButton = revealButton

        let buttonRow = NSStackView(views: [exportButton, inspectButton, revealButton])
        buttonRow.orientation = .horizontal
        buttonRow.spacing = 8
        buttonRow.translatesAutoresizingMaskIntoConstraints = false

        let stack = NSStackView(views: [hint, emptyLabel, popup, metadata, status, buttonRow])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false

        let content = card.contentView
        content.addSubview(badge)
        content.addSubview(header)
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            badge.topAnchor.constraint(equalTo: content.topAnchor, constant: 14),
            badge.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
            header.leadingAnchor.constraint(equalTo: badge.trailingAnchor, constant: 10),
            header.centerYAnchor.constraint(equalTo: badge.centerYAnchor),

            stack.topAnchor.constraint(equalTo: badge.bottomAnchor, constant: 10),
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),
            popup.widthAnchor.constraint(equalTo: stack.widthAnchor),
            content.bottomAnchor.constraint(equalTo: stack.bottomAnchor, constant: 14)
        ])
        return card
    }

    private func makeLogsCard() -> GlassCardView {
        let card = makeCard()

        let badge = IconBadgeView(symbol: "doc.text.magnifyingglass", tint: DevTypeTheme.accent, size: 30, pointSize: 13)
        let header = DevTypeTheme.makeLabel(
            loc.s("diagnostics.logs.title"),
            style: .body, weight: .bold,
            color: DevTypeTheme.textPrimary
        )
        header.translatesAutoresizingMaskIntoConstraints = false

        let hint = NSTextField(wrappingLabelWithString: loc.s("diagnostics.logs.hint"))
        hint.dtBindFont(style: .caption2)
        hint.textColor = DevTypeTheme.textSecondary
        hint.preferredMaxLayoutWidth = 520
        hint.translatesAutoresizingMaskIntoConstraints = false

        let status = DevTypeTheme.makeLabel(
            loc.s("diagnostics.logs.idle"),
            style: .caption2,
            color: DevTypeTheme.textSecondary
        )
        status.translatesAutoresizingMaskIntoConstraints = false
        logsStatusLabel = status

        // Live filter — a full OSLog dump is long; substring filtering keeps the
        // one interesting subsystem in view without scrolling.
        let filter = DevTypeTheme.makeSearchField(style: .caption)
        filter.translatesAutoresizingMaskIntoConstraints = false
        filter.placeholderString = loc.s("diagnostics.logs.filter")
        filter.sendsSearchStringImmediately = true
        filter.sendsWholeSearchString = false
        filter.target = self
        filter.action = #selector(logFilterChanged(_:))
        filter.setAccessibilityLabel(loc.s("diagnostics.logs.filter"))
        logFilterField = filter

        let previewBlock = ThemedSurfaceView(
            background: { DevTypeTheme.editorWellBackgroundStrong },
            border: { DevTypeTheme.hairline },
            borderWidth: 1,
            cornerRadius: 10,
            observesDisplayOptions: true
        )
        previewBlock.translatesAutoresizingMaskIntoConstraints = false

        let logScroll = NSScrollView()
        logScroll.translatesAutoresizingMaskIntoConstraints = false
        logScroll.hasVerticalScroller = true
        logScroll.hasHorizontalScroller = false
        logScroll.borderType = .noBorder
        logScroll.drawsBackground = false

        let textView = NSTextView()
        textView.isEditable = false
        textView.isSelectable = true
        textView.drawsBackground = false
        textView.textColor = DevTypeTheme.textSecondary
        textView.dtBindFont(style: .tiny, family: .monospaced)
        textView.isRichText = false
        textView.importsGraphics = false
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.string = loc.s("diagnostics.logs.loading")
        // §5.1: the log preview is the thing a user is asked to copy — label it.
        textView.setAccessibilityLabel(loc.s("diagnostics.logs.title"))
        textView.textContainerInset = NSSize(width: 6, height: 6)
        textView.minSize = NSSize(width: 0, height: 0)
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        // A scroll view does not size its document view: without this the log preview keeps
        // whatever width AppKit gave it when the scroll view was first tiled, which for a
        // zero-frame `NSTextView()` can be nothing at all.
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.textContainer?.containerSize = NSSize(
            width: 520,
            height: CGFloat.greatestFiniteMagnitude
        )
        logScroll.documentView = textView
        logsPreviewView = textView

        previewBlock.addSubview(logScroll)
        NSLayoutConstraint.activate([
            logScroll.topAnchor.constraint(equalTo: previewBlock.topAnchor, constant: 4),
            logScroll.leadingAnchor.constraint(equalTo: previewBlock.leadingAnchor, constant: 4),
            logScroll.trailingAnchor.constraint(equalTo: previewBlock.trailingAnchor, constant: -4),
            logScroll.bottomAnchor.constraint(equalTo: previewBlock.bottomAnchor, constant: -4),
            // Flexible: the card is stretched by the host, and this view is the
            // only flexible element in the chain, so it absorbs the growth.
            previewBlock.heightAnchor.constraint(greaterThanOrEqualToConstant: 160)
        ])

        let copyButton = CapsuleButton(
            title: loc.s("diagnostics.copy"),
            symbol: "doc.on.doc",
            style: .primary,
            target: self,
            action: #selector(copyDiagnosticLogs)
        )
        copyLogsButton = copyButton
        let exportButton = CapsuleButton(
            title: loc.s("diagnostics.export"),
            symbol: "square.and.arrow.up",
            style: .secondary,
            target: self,
            action: #selector(exportDiagnosticLogs)
        )
        exportLogsButton = exportButton
        let reportButton = CapsuleButton(
            title: loc.s("diagnostics.reportIssue"),
            symbol: "ladybug",
            style: .secondary,
            target: self,
            action: #selector(reportIssue)
        )
        reportIssueButton = reportButton
        let refreshButton = CapsuleButton(
            title: loc.s("diagnostics.refresh"),
            symbol: "arrow.triangle.2.circlepath",
            style: .secondary,
            target: self,
            action: #selector(refreshDiagnosticLogs)
        )
        refreshLogsButton = refreshButton

        // CapsuleButton hugs its title at required priority. These rows are stretched to the
        // card's width (fillEqually + the width constraints below), so required hugging would
        // instead pin the card — and through it the whole Recovery window content — to the sum
        // of the button titles, squeezing every wrapping label above into a narrow column.
        for button in [copyButton, exportButton, reportButton, refreshButton] {
            button.setContentHuggingPriority(.defaultLow, for: .horizontal)
        }

        let primaryRow = NSStackView(views: [copyButton, exportButton])
        primaryRow.orientation = .horizontal
        primaryRow.spacing = 10
        primaryRow.distribution = .fillEqually
        primaryRow.translatesAutoresizingMaskIntoConstraints = false

        let secondaryRow = NSStackView(views: [reportButton, refreshButton])
        secondaryRow.orientation = .horizontal
        secondaryRow.spacing = 10
        secondaryRow.distribution = .fillEqually
        secondaryRow.translatesAutoresizingMaskIntoConstraints = false

        let buttonRow = NSStackView(views: [primaryRow, secondaryRow])
        buttonRow.orientation = .vertical
        buttonRow.alignment = .leading
        buttonRow.spacing = 8
        buttonRow.translatesAutoresizingMaskIntoConstraints = false

        let content = card.contentView
        content.addSubview(badge)
        content.addSubview(header)
        content.addSubview(hint)
        content.addSubview(status)
        content.addSubview(filter)
        content.addSubview(previewBlock)
        content.addSubview(buttonRow)
        NSLayoutConstraint.activate([
            badge.topAnchor.constraint(equalTo: content.topAnchor, constant: 14),
            badge.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
            header.leadingAnchor.constraint(equalTo: badge.trailingAnchor, constant: 10),
            header.centerYAnchor.constraint(equalTo: badge.centerYAnchor),

            hint.topAnchor.constraint(equalTo: badge.bottomAnchor, constant: 10),
            hint.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
            hint.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),

            status.topAnchor.constraint(equalTo: hint.bottomAnchor, constant: 8),
            status.leadingAnchor.constraint(equalTo: hint.leadingAnchor),
            status.trailingAnchor.constraint(equalTo: hint.trailingAnchor),

            filter.topAnchor.constraint(equalTo: status.bottomAnchor, constant: 8),
            filter.leadingAnchor.constraint(equalTo: hint.leadingAnchor),
            filter.trailingAnchor.constraint(equalTo: hint.trailingAnchor),

            previewBlock.topAnchor.constraint(equalTo: filter.bottomAnchor, constant: 8),
            previewBlock.leadingAnchor.constraint(equalTo: hint.leadingAnchor),
            previewBlock.trailingAnchor.constraint(equalTo: hint.trailingAnchor),

            buttonRow.topAnchor.constraint(equalTo: previewBlock.bottomAnchor, constant: 12),
            buttonRow.leadingAnchor.constraint(equalTo: hint.leadingAnchor),
            buttonRow.trailingAnchor.constraint(equalTo: hint.trailingAnchor),
            primaryRow.widthAnchor.constraint(equalTo: buttonRow.widthAnchor),
            secondaryRow.widthAnchor.constraint(equalTo: buttonRow.widthAnchor),
            content.bottomAnchor.constraint(equalTo: buttonRow.bottomAnchor, constant: 14)
        ])
        return card
    }

    // MARK: - Log filter

    private enum StatusAnnouncementMode {
        case none
        case coalesced
        case immediate
    }

    @objc private func logFilterChanged(_ sender: NSSearchField) {
        applyLogFilter(updateStatus: true, announcementMode: .coalesced)
    }

    /// Re-slices `lastReport` through the filter field. Cheap — substring match
    /// over a few thousand lines, no report rebuild.
    private func applyLogFilter(
        updateStatus: Bool,
        announcementMode: StatusAnnouncementMode = .none
    ) {
        guard !lastReport.isEmpty, let preview = logsPreviewView else { return }
        let projection = DiagnosticReportProjection.make(
            report: lastReport,
            query: logFilterField?.stringValue ?? ""
        )
        preview.string = projection.text
        let canOutput = projection.isCopyable && !isBuildingReport
        copyLogsButton?.isEnabled = canOutput
        copyLogsButton?.title = projection.isFiltered
            ? loc.s("diagnostics.copy.filtered")
            : loc.s("diagnostics.copy")
        exportLogsButton?.isEnabled = canOutput && !isExportPanelOpen
        exportLogsButton?.title = projection.isFiltered
            ? loc.s("diagnostics.export.filtered")
            : loc.s("diagnostics.export")
        if updateStatus {
            let statusMessage = projection.isFiltered
                ? loc.s(
                    "diagnostics.logs.filtered",
                    projection.matchingLineCount,
                    projection.totalLineCount
                )
                : loc.s("diagnostics.logs.ready", lastReport.count)
            logsStatusLabel?.stringValue = statusMessage
            logsStatusLabel?.textColor = DevTypeTheme.textSecondary
            switch announcementMode {
            case .none:
                break
            case .coalesced:
                announcementCoordinator.announceCoalesced(statusMessage, priority: .medium)
            case .immediate:
                announcementCoordinator.announceImmediate(statusMessage, priority: .medium)
            }
        }
    }

    // MARK: - Host hand-off

    /// Latest probe from the host. Cheap — never triggers a report build.
    func apply(_ evidence: Evidence) {
        pendingEvidence = evidence
        guard isViewLoaded else { return }
        bundleIDLabel.stringValue = loc.s("diagnostics.bundleID", evidence.bundleID)
        appPathLabel.stringValue = loc.s("diagnostics.appPath", evidence.appPath)
        if let cdHash = evidence.cdHash {
            cdHashLabel.stringValue = loc.s("diagnostics.cdHash", cdHash)
        } else {
            cdHashLabel.stringValue = loc.s("diagnostics.cdHash.loading")
        }
        if let requirement = evidence.designatedRequirement, !requirement.isEmpty {
            designatedRequirementLabel.stringValue = loc.s("diagnostics.requirement", requirement)
            designatedRequirementLabel.isHidden = false
        } else {
            designatedRequirementLabel.stringValue = ""
            designatedRequirementLabel.isHidden = true
        }
        if evidence.siblingPaths.isEmpty {
            siblingsLabel.stringValue = ""
            siblingsLabel.isHidden = true
        } else {
            siblingsLabel.stringValue = loc.s("diagnostics.siblings") + "\n"
                + evidence.siblingPaths.joined(separator: "\n")
            siblingsLabel.isHidden = false
        }
        injectHealthLabel.stringValue = evidence.injectHealth
    }

    /// Called when the tab becomes visible. Rebuilds so the dump reflects whatever
    /// just happened in Settings; a build already in flight is left alone.
    func didBecomeVisible() {
        if let pendingEvidence { apply(pendingEvidence) }
        reloadCrashHistory()
        reloadReport(action: .refresh)
    }

    // MARK: - Crash History

    func reloadCrashHistory() {
        crashRecords = crashHistoryStore.records()
        guard let popup = crashHistoryPopup else { return }
        popup.removeAllItems()

        guard !crashRecords.isEmpty else {
            crashHistoryEmptyLabel?.isHidden = false
            popup.isHidden = true
            crashHistoryMetadataLabel?.isHidden = true
            exportCrashBundleButton?.isHidden = true
            inspectCrashButton?.isHidden = true
            revealCrashBundleButton?.isHidden = true
            crashHistoryStatusLabel?.isHidden = true
            return
        }

        crashHistoryEmptyLabel?.isHidden = true
        popup.isHidden = false
        crashHistoryMetadataLabel?.isHidden = false
        exportCrashBundleButton?.isHidden = false
        inspectCrashButton?.isHidden = false

        for incident in crashRecords {
            let presentation = CrashIncidentPresentation(incident: incident, localization: loc)
            popup.addItem(withTitle: presentation.menuTitle)
        }
        popup.selectItem(at: 0)
        updateSelectedCrashMetadata()
    }

    private var selectedCrashIncident: CrashIncidentRecord? {
        guard let index = crashHistoryPopup?.indexOfSelectedItem,
              crashRecords.indices.contains(index) else {
            return nil
        }
        return crashRecords[index]
    }

    @objc private func crashHistorySelectionChanged(_ sender: NSPopUpButton) {
        lastExportedCrashBundleURL = nil
        revealCrashBundleButton?.isHidden = true
        crashHistoryStatusLabel?.isHidden = true
        updateSelectedCrashMetadata()
    }

    private func updateSelectedCrashMetadata() {
        guard let incident = selectedCrashIncident else {
            crashHistoryMetadataLabel?.stringValue = ""
            exportCrashBundleButton?.isEnabled = false
            inspectCrashButton?.isEnabled = false
            return
        }
        let presentation = CrashIncidentPresentation(incident: incident, localization: loc)
        crashHistoryMetadataLabel?.stringValue = presentation.metadataSummary
        exportCrashBundleButton?.isEnabled = !isExportingCrashBundle
        inspectCrashButton?.isEnabled = true
    }

    @objc private func exportSelectedCrashBundle() {
        guard !isExportingCrashBundle, let incident = selectedCrashIncident else { return }

        let panel = NSSavePanel()
        panel.title = loc.s("crash.export.panel.title")
        panel.prompt = loc.s("crash.export.panel.prompt")
        panel.message = loc.s("crash.export.panel.message")
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        panel.allowedContentTypes = [.zip]
        panel.nameFieldStringValue = CrashBundleExporter.suggestedFilename(for: incident)

        let finish: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard let self, response == .OK, let destinationURL = panel.url else { return }
            self.performCrashBundleExport(incident: incident, to: destinationURL)
        }

        if let window = view.window {
            panel.beginSheetModal(for: window, completionHandler: finish)
        } else {
            finish(panel.runModal())
        }
    }

    private func performCrashBundleExport(incident: CrashIncidentRecord, to destinationURL: URL) {
        isExportingCrashBundle = true
        exportCrashBundleButton?.isEnabled = false
        crashHistoryStatusLabel?.isHidden = false
        crashHistoryStatusLabel?.stringValue = loc.s("crash.status.exporting")
        crashHistoryStatusLabel?.textColor = DevTypeTheme.textSecondary

        CrashBundleExporter.exportBundleAsync(
            incident: incident,
            options: CrashBundleOptions(),
            cdHash: pendingEvidence?.cdHash,
            to: destinationURL
        ) { [weak self] result in
            guard let self else { return }
            self.handleCrashBundleExportResult(result)
        }
    }

    private func handleCrashBundleExportResult(_ result: Result<CrashBundleExportResult, Error>) {
        isExportingCrashBundle = false
        exportCrashBundleButton?.isEnabled = selectedCrashIncident != nil

        switch result {
        case .success(let exported):
            lastExportedCrashBundleURL = exported.destinationURL
            revealCrashBundleButton?.isHidden = false
            crashHistoryStatusLabel?.isHidden = false
            let message = loc.s(
                "crash.status.exported",
                exported.destinationURL.lastPathComponent
            )
            crashHistoryStatusLabel?.stringValue = message
            crashHistoryStatusLabel?.textColor = DevTypeTheme.statusGreen
            announcementCoordinator.announceImmediate(message, priority: .medium)
            DevTypeLog.app.info(
                "[Diagnostics] exported historical crash bundle entries=\(exported.entryNames.count, privacy: .public) ipsIncluded=\(exported.ipsIncluded, privacy: .public) bytes=\(exported.totalBytes, privacy: .public)"
            )
        case .failure(let error):
            crashHistoryStatusLabel?.isHidden = false
            let message = loc.s("crash.status.exportFailed")
            crashHistoryStatusLabel?.stringValue = message
            crashHistoryStatusLabel?.textColor = DevTypeTheme.accentBright
            announcementCoordinator.announceImmediate(message, priority: .high)
            DevTypeLog.app.error(
                "[Diagnostics] historical crash bundle export failed \(DevTypeLog.errorMetadata(error), privacy: .public)"
            )
        }
    }

    @objc private func revealExportedCrashBundle() {
        guard let url = lastExportedCrashBundleURL else { return }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    @objc private func inspectSelectedCrash() {
        guard let incident = selectedCrashIncident else { return }
        let controller = CrashReporterWindowController(incident: incident) { [weak self] dismissedID in
            if self?.crashReporterController?.incident.id == dismissedID {
                self?.crashReporterController = nil
            }
        }
        crashReporterController = controller
        guard let window = controller.window else { return }
        WindowOrdering.makeKeyAndOrderFront(window, context: "CrashReporter")
        NSApp.activate(ignoringOtherApps: true)
    }

    var crashHistoryCountForTesting: Int { crashRecords.count }
    var isCrashHistoryEmptyStateVisibleForTesting: Bool { crashHistoryEmptyLabel?.isHidden == false }

    // MARK: - Report

    private enum ReportAction {
        case refresh
        case copy
        case export
    }

    @objc private func copyDiagnosticLogs() {
        reloadReport(action: .copy)
    }

    @objc private func exportDiagnosticLogs() {
        reloadReport(action: .export)
    }

    @objc func reportIssue() {
        let url = SupportLinks.bugReportURL(
            additionalContext: loc.s("support.bugReport.diagnosticsNote")
        )
        openURL(url)
    }

    @objc private func refreshDiagnosticLogs() {
        reloadReport(action: .refresh)
    }

    private func reloadReport(action: ReportAction) {
        guard !isBuildingReport, !(action == .export && isExportPanelOpen) else {
            if action != .refresh {
                logsStatusLabel?.stringValue = loc.s("diagnostics.logs.busy")
            }
            return
        }
        isBuildingReport = true
        copyLogsButton?.isEnabled = false
        exportLogsButton?.isEnabled = false
        refreshLogsButton?.isEnabled = false
        logsStatusLabel?.stringValue = action == .refresh
            ? loc.s("diagnostics.logs.refreshing")
            : loc.s("diagnostics.logs.building")
        logsStatusLabel?.textColor = DevTypeTheme.textSecondary

        DiagnosticReport.buildAsync(
            cdHash: pendingEvidence?.cdHash,
            openAtLogin: LoginItemController.shared.state.diagnosticState
        ) { [weak self] report in
            guard let self else { return }
            self.isBuildingReport = false
            self.refreshLogsButton?.isEnabled = true
            self.lastReport = report
            self.applyLogFilter(
                updateStatus: action == .refresh,
                announcementMode: action == .refresh ? .immediate : .none
            )
            guard action != .refresh else {
                return
            }
            let projection = DiagnosticReportProjection.make(
                report: report,
                query: self.logFilterField?.stringValue ?? ""
            )
            guard projection.isCopyable else {
                let message = self.loc.s(
                    "diagnostics.logs.filtered",
                    projection.matchingLineCount,
                    projection.totalLineCount
                )
                self.logsStatusLabel?.stringValue = message
                self.logsStatusLabel?.textColor = DevTypeTheme.textSecondary
                self.announcementCoordinator.announceImmediate(message, priority: .medium)
                return
            }
            switch action {
            case .refresh:
                return
            case .copy:
                self.completeLogCopy(
                    projection: projection,
                    succeeded: DiagnosticReport.copyToPasteboard(projection.text)
                )
            case .export:
                self.presentExportPanel(for: projection)
            }
        }
    }

    private func completeLogCopy(projection: DiagnosticReportProjection, succeeded: Bool) {
        if succeeded {
            let message = loc.s("diagnostics.logs.copied", projection.text.count)
            logsStatusLabel?.stringValue = message
            logsStatusLabel?.textColor = DevTypeTheme.statusGreen
            copyLogsButton?.title = loc.s("diagnostics.copied")
            announcementCoordinator.announceImmediate(message, priority: .medium)
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
                guard let self else { return }
                self.applyLogFilter(updateStatus: false)
            }
            DevTypeLog.permission.info(
                "[Permission] UI Recovery copied diagnostic projection chars=\(projection.text.count, privacy: .public) filtered=\(projection.isFiltered, privacy: .public)"
            )
        } else {
            let message = loc.s("diagnostics.logs.copyFailed")
            logsStatusLabel?.stringValue = message
            logsStatusLabel?.textColor = DevTypeTheme.accentBright
            announcementCoordinator.announceImmediate(message, priority: .high)
        }
    }

    private func completeLogExport(
        projection: DiagnosticReportProjection,
        to url: URL,
        writer: (Data, URL) throws -> Void = { data, destination in
            try data.write(to: destination, options: .atomic)
        }
    ) {
        do {
            try DiagnosticLogExporter.write(projection: projection, to: url, writer: writer)
            let message = loc.s("diagnostics.logs.exported", url.lastPathComponent)
            logsStatusLabel?.stringValue = message
            logsStatusLabel?.textColor = DevTypeTheme.statusGreen
            announcementCoordinator.announceImmediate(message, priority: .medium)
            DevTypeLog.permission.info(
                "[Permission] UI Recovery exported diagnostic projection chars=\(projection.text.count, privacy: .public) filtered=\(projection.isFiltered, privacy: .public)"
            )
        } catch {
            let message = loc.s("diagnostics.logs.exportFailed")
            logsStatusLabel?.stringValue = message
            logsStatusLabel?.textColor = DevTypeTheme.accentBright
            announcementCoordinator.announceImmediate(message, priority: .high)
            DevTypeLog.permission.error(
                "[Permission] UI Recovery diagnostic export failed \(DevTypeLog.errorMetadata(error), privacy: .public)"
            )
        }
    }

    private func presentExportPanel(for projection: DiagnosticReportProjection) {
        guard !isExportPanelOpen else { return }
        isExportPanelOpen = true
        exportLogsButton?.isEnabled = false

        let panel = NSSavePanel()
        panel.title = loc.s("diagnostics.export.panel.title")
        panel.prompt = loc.s("diagnostics.export.panel.prompt")
        panel.message = loc.s("diagnostics.export.panel.message")
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        panel.allowedContentTypes = [.plainText]
        panel.nameFieldStringValue = DiagnosticLogExporter.suggestedFileName()

        let finish: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard let self else { return }
            self.isExportPanelOpen = false
            self.applyLogFilter(updateStatus: false)
            guard response == .OK, let url = panel.url else {
                return
            }
            self.completeLogExport(projection: projection, to: url)
        }

        if let window = view.window {
            panel.beginSheetModal(for: window, completionHandler: finish)
        } else {
            NSApp.activate(ignoringOtherApps: true)
            panel.begin(completionHandler: finish)
        }
    }

    // MARK: - Testing Hooks

    var logFilterFieldForTesting: NSSearchField? { logFilterField }
    var copyLogsButtonForTesting: CapsuleButton? { copyLogsButton }
    var refreshLogsButtonForTesting: CapsuleButton? { refreshLogsButton }
    var focusManagerForTesting: WindowFocusManager { focusManager }
    var cdHashLabelForTesting: NSTextField { cdHashLabel }
    var designatedRequirementLabelForTesting: NSTextField { designatedRequirementLabel }

    func applyReportForTesting(_ report: String, query: String = "") {
        lastReport = report
        logFilterField?.stringValue = query
        applyLogFilter(updateStatus: true, announcementMode: .immediate)
    }

    func triggerLogFilterForTesting(_ query: String) {
        logFilterField?.stringValue = query
        applyLogFilter(updateStatus: true, announcementMode: .coalesced)
    }

    func completeLogCopyForTesting(succeeded: Bool) {
        let projection = DiagnosticReportProjection.make(
            report: lastReport,
            query: logFilterField?.stringValue ?? ""
        )
        completeLogCopy(projection: projection, succeeded: succeeded)
    }

    func completeLogExportForTesting(
        to url: URL,
        writer: (Data, URL) throws -> Void = { data, destination in
            try data.write(to: destination, options: .atomic)
        }
    ) {
        let projection = DiagnosticReportProjection.make(
            report: lastReport,
            query: logFilterField?.stringValue ?? ""
        )
        completeLogExport(projection: projection, to: url, writer: writer)
    }

    func handleCrashBundleExportResultForTesting(_ result: Result<CrashBundleExportResult, Error>) {
        handleCrashBundleExportResult(result)
    }
}
