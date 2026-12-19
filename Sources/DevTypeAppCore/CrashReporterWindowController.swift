import AppKit
import ExpanderEngine
import UniformTypeIdentifiers

/// Localized presentation strings for a persisted crash incident.
/// Uses the active app language locale so Japanese/Korean sessions do not embed English dates.
struct CrashIncidentPresentation: Equatable {
    let timestampText: String
    let menuTitle: String
    let metadataSummary: String

    init(
        incident: CrashIncidentRecord,
        localization: LocalizationManager = .shared
    ) {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: localization.effectiveLanguageCode())
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        timestampText = formatter.string(from: incident.detectedAt)

        let exceptionText = incident.exceptionType
            ?? localization.s("crash.value.uncleanExit")
        let versionText = incident.appVersion
            ?? localization.s("crash.value.unknown")
        menuTitle = localization.s(
            "diagnostics.crashes.item",
            timestampText,
            exceptionText,
            versionText
        )

        var parts: [String] = [
            localization.s("crash.meta.version", versionText),
            localization.s("crash.meta.exception", exceptionText)
        ]
        if let queue = incident.faultingQueue {
            parts.append(localization.s("crash.meta.queue", queue))
        }
        if let ips = incident.ipsFilename {
            parts.append(localization.s("crash.meta.ips", ips))
        }
        metadataSummary = parts.joined(separator: " · ")
    }
}

/// Dedicated post-crash review and bundle export window.
///
/// Presented once per newly detected unclean exit (deferred while Setup or Permission Recovery
/// is open) and reusable from Diagnostics → Crash History for past incidents.
final class CrashReporterWindowController: AccessibleWindowController {
    typealias ExportRunner = (
        CrashIncidentRecord,
        CrashBundleOptions,
        URL?,
        URL,
        @escaping (Result<CrashBundleExportResult, Error>) -> Void
    ) -> Void

    static let defaultContentSize = NSSize(width: 640, height: 660)
    static let minimumContentSize = NSSize(width: 540, height: 520)

    let incident: CrashIncidentRecord
    let announcementCoordinator: VoiceOverAnnouncementCoordinator
    private(set) var options: CrashBundleOptions
    private let diagnosticReportsDirectory: URL?
    private let exportRunner: ExportRunner
    private let onDismiss: (UUID) -> Void
    private let loc = LocalizationManager.shared

    private var cachedContext: DiagnosticReport.Context?
    private var cachedLogLines: [String] = []
    /// The incident's `.ips` bytes (raw and redacted), loaded once off-main with the context so
    /// section toggles re-render from memory instead of re-reading and re-redacting on main.
    private var cachedIPSPayloads: CrashBundleIPSPayloads?
    private var ipsAvailableFilename: String?
    private var exportedBundleURL: URL?
    private var isExporting = false
    private var didNotifyDismissal = false

    private var summaryTitleLabel: NSTextField?
    private var detectedLabel: NSTextField?
    private var versionLabel: NSTextField?
    private var macOSLabel: NSTextField?
    private var exceptionLabel: NSTextField?
    private var queueLabel: NSTextField?
    private var ipsLabel: NSTextField?

    private var sectionsTitleLabel: NSTextField?
    private(set) var includeIdentityCheckbox: NSButton?
    private(set) var includeLogsCheckbox: NSButton?
    private(set) var includeIPSCheckbox: NSButton?
    private var privacyNoteLabel: NSTextField?

    private var previewTitleLabel: NSTextField?
    private(set) var previewTextView: NSTextView?
    private(set) var statusLabel: NSTextField?

    private(set) var exportButton: CapsuleButton?
    private(set) var revealButton: CapsuleButton?
    private(set) var reportIssueButton: CapsuleButton?
    private(set) var dismissButton: CapsuleButton?
    private var actionBar: WrappingActionBarView?

    override var keyViewLoopSections: [[NSView]] {
        [
            ([includeIdentityCheckbox, includeLogsCheckbox, includeIPSCheckbox] as [NSView?]).compactMap { $0 },
            ([previewTextView] as [NSView?]).compactMap { $0 },
            ([dismissButton, reportIssueButton, revealButton, exportButton] as [NSView?]).compactMap { $0 }
        ]
    }

    override var preferredInitialFocusView: NSView? {
        includeIdentityCheckbox
    }

    init(
        incident: CrashIncidentRecord,
        diagnosticReportsDirectory: URL? = nil,
        loadPreviewImmediately: Bool = true,
        announcementCoordinator: VoiceOverAnnouncementCoordinator = VoiceOverAnnouncementCoordinator(),
        exportRunner: @escaping ExportRunner = { incident, options, reportsDir, destinationURL, completion in
            CrashBundleExporter.exportBundleAsync(
                incident: incident,
                options: options,
                diagnosticReportsDirectory: reportsDir,
                to: destinationURL,
                completion: completion
            )
        },
        onDismiss: @escaping (UUID) -> Void = { _ in }
    ) {
        self.incident = incident
        self.announcementCoordinator = announcementCoordinator
        self.diagnosticReportsDirectory = diagnosticReportsDirectory
        self.exportRunner = exportRunner
        self.onDismiss = onDismiss

        let ipsStatus = CrashBundleExporter.inspectIPSAttachment(
            for: incident,
            includeIPSFile: true,
            diagnosticReportsDirectory: diagnosticReportsDirectory
        )
        let hasIPS: Bool
        switch ipsStatus {
        case .available(let filename, _):
            hasIPS = true
            self.ipsAvailableFilename = filename
        case .excluded(let filename, _):
            hasIPS = true
            self.ipsAvailableFilename = filename
        case .unavailable:
            hasIPS = false
            self.ipsAvailableFilename = nil
        }

        // Identity (app and executable paths, which carry the user's home folder) and recent
        // logs start unchecked: the bundle is meant for a public GitHub issue, so the user opts
        // in to each section after reading the preview.
        self.options = CrashBundleOptions(
            includeIdentity: false,
            includeRecentLogs: false,
            includeIPSFile: hasIPS
        )

        let viewController = NSViewController()
        let window = NSWindow(contentViewController: viewController)
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.contentMinSize = Self.minimumContentSize
        window.setContentSize(Self.defaultContentSize)
        DevTypeTheme.styleWindow(window, title: LocalizationManager.shared.s("crash.window.title"))
        window.dtRestoreFrame(named: "DevTypeCrashReporterWindow")
        window.isReleasedWhenClosed = false

        super.init(window: window)

        viewController.view = buildContentView()
        applyLocalizedCopy()
        renderInitialPreview()
        rebuildKeyViewLoop()

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(windowWillCloseNotification(_:)),
            name: NSWindow.willCloseNotification,
            object: window
        )

        if loadPreviewImmediately {
            loadPreview()
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        announcementCoordinator.reset(clearHistory: false)
        NotificationCenter.default.removeObserver(self)
    }

    /// Launch presents the Crash Reporter only for a real crash: one with a validated `.ips`.
    nonisolated static func shouldAutoPresent(ipsStatus: CrashBundleIPSStatus) -> Bool {
        switch ipsStatus {
        case .available, .excluded:
            return true
        case .unavailable:
            return false
        }
    }

    // MARK: - Layout

    private func buildContentView() -> NSView {
        let root = ThemedSurfaceView(background: { DevTypeTheme.windowBackground })
        let sheetScroll = ThemedSheetScrollContainer()
        let body = sheetScroll.bodyView
        let footer = sheetScroll.footerView

        let headerView = DevTypeTheme.makeBrandHeader(
            title: loc.s("crash.header.title"),
            subtitle: loc.s("crash.header.subtitle"),
            logoSize: 38
        )

        let summaryCard = makeSummaryCard()
        let sectionsCard = makeSectionsCard()
        let previewCard = makePreviewCard()

        let status = DevTypeTheme.makeLabel(
            loc.s("crash.status.ready"),
            style: .caption2,
            color: DevTypeTheme.textSecondary,
            wrapping: true
        )
        status.translatesAutoresizingMaskIntoConstraints = false
        statusLabel = status

        let exportBtn = CapsuleButton(
            title: loc.s("crash.action.export"),
            symbol: "square.and.arrow.down",
            style: .primary,
            target: self,
            action: #selector(exportBundle)
        )
        exportBtn.keyEquivalent = "\r"
        exportButton = exportBtn

        let revealBtn = CapsuleButton(
            title: loc.s("crash.action.reveal"),
            symbol: "folder",
            style: .secondary,
            target: self,
            action: #selector(revealExportedBundle)
        )
        revealBtn.isEnabled = false
        revealButton = revealBtn

        let reportBtn = CapsuleButton(
            title: loc.s("crash.action.reportIssue"),
            symbol: "link",
            style: .secondary,
            target: self,
            action: #selector(openGitHubIssue)
        )
        reportIssueButton = reportBtn

        let dismissBtn = CapsuleButton(
            title: loc.s("crash.action.dismiss"),
            style: .secondary,
            target: self,
            action: #selector(dismissWindow)
        )
        dismissBtn.keyEquivalent = "\u{1b}"
        dismissButton = dismissBtn

        let actionRow = WrappingActionBarView(
            buttons: [dismissBtn, reportBtn, revealBtn, exportBtn],
            fallbackWidth: Self.defaultContentSize.width - 44
        )
        actionBar = actionRow

        let footerHairline = HairlineView()
        footerHairline.translatesAutoresizingMaskIntoConstraints = false

        body.addSubview(headerView)
        body.addSubview(summaryCard)
        body.addSubview(sectionsCard)
        body.addSubview(previewCard)
        body.addSubview(status)

        footer.addSubview(footerHairline)
        footer.addSubview(actionRow)

        root.addSubview(sheetScroll)

        NSLayoutConstraint.activate([
            sheetScroll.topAnchor.constraint(equalTo: root.topAnchor),
            sheetScroll.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            sheetScroll.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            sheetScroll.bottomAnchor.constraint(equalTo: root.bottomAnchor),

            headerView.topAnchor.constraint(equalTo: body.topAnchor, constant: 42),
            headerView.leadingAnchor.constraint(equalTo: body.leadingAnchor, constant: 22),
            headerView.trailingAnchor.constraint(lessThanOrEqualTo: body.trailingAnchor, constant: -22),

            summaryCard.topAnchor.constraint(equalTo: headerView.bottomAnchor, constant: 14),
            summaryCard.leadingAnchor.constraint(equalTo: body.leadingAnchor, constant: 22),
            summaryCard.trailingAnchor.constraint(equalTo: body.trailingAnchor, constant: -22),

            sectionsCard.topAnchor.constraint(equalTo: summaryCard.bottomAnchor, constant: 12),
            sectionsCard.leadingAnchor.constraint(equalTo: body.leadingAnchor, constant: 22),
            sectionsCard.trailingAnchor.constraint(equalTo: body.trailingAnchor, constant: -22),

            previewCard.topAnchor.constraint(equalTo: sectionsCard.bottomAnchor, constant: 12),
            previewCard.leadingAnchor.constraint(equalTo: body.leadingAnchor, constant: 22),
            previewCard.trailingAnchor.constraint(equalTo: body.trailingAnchor, constant: -22),

            status.topAnchor.constraint(equalTo: previewCard.bottomAnchor, constant: 10),
            status.leadingAnchor.constraint(equalTo: body.leadingAnchor, constant: 22),
            status.trailingAnchor.constraint(equalTo: body.trailingAnchor, constant: -22),
            status.bottomAnchor.constraint(equalTo: body.bottomAnchor, constant: -12),

            footerHairline.topAnchor.constraint(equalTo: footer.topAnchor),
            footerHairline.leadingAnchor.constraint(equalTo: footer.leadingAnchor),
            footerHairline.trailingAnchor.constraint(equalTo: footer.trailingAnchor),

            actionRow.topAnchor.constraint(equalTo: footerHairline.bottomAnchor, constant: 10),
            actionRow.leadingAnchor.constraint(equalTo: footer.leadingAnchor, constant: 22),
            actionRow.trailingAnchor.constraint(equalTo: footer.trailingAnchor, constant: -22),
            actionRow.bottomAnchor.constraint(equalTo: footer.bottomAnchor, constant: -18)
        ])

        return root
    }

    private func makeSummaryCard() -> GlassCardView {
        let card = DevTypeTheme.makeGlassCard()

        let badge = IconBadgeView(
            symbol: "exclamationmark.triangle.fill",
            tint: DevTypeTheme.statusOrange,
            size: 30,
            pointSize: 13
        )
        let title = DevTypeTheme.makeLabel(
            loc.s("crash.summary.title"),
            style: .body,
            weight: .bold,
            color: DevTypeTheme.textPrimary
        )
        title.translatesAutoresizingMaskIntoConstraints = false
        summaryTitleLabel = title

        let detected = NSTextField(labelWithString: "")
        let version = NSTextField(labelWithString: "")
        let macOS = NSTextField(labelWithString: "")
        let exception = NSTextField(labelWithString: "")
        let queue = NSTextField(labelWithString: "")
        let ips = NSTextField(labelWithString: "")

        for label in [detected, version, macOS, exception, queue, ips] {
            label.dtBindFont(style: .caption2, family: .monospaced)
            label.textColor = DevTypeTheme.textSecondary
            label.lineBreakMode = .byTruncatingMiddle
        }
        exception.textColor = DevTypeTheme.accentBright

        detectedLabel = detected
        versionLabel = version
        macOSLabel = macOS
        exceptionLabel = exception
        queueLabel = queue
        ipsLabel = ips

        let stack = NSStackView(views: [detected, version, macOS, exception, queue, ips])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 4
        stack.translatesAutoresizingMaskIntoConstraints = false

        let content = card.contentView
        content.addSubview(badge)
        content.addSubview(title)
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            badge.topAnchor.constraint(equalTo: content.topAnchor, constant: 12),
            badge.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 14),
            title.leadingAnchor.constraint(equalTo: badge.trailingAnchor, constant: 10),
            title.centerYAnchor.constraint(equalTo: badge.centerYAnchor),

            stack.topAnchor.constraint(equalTo: badge.bottomAnchor, constant: 8),
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 14),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -14),
            content.bottomAnchor.constraint(equalTo: stack.bottomAnchor, constant: 12)
        ])
        return card
    }

    private func makeSectionsCard() -> GlassCardView {
        let card = DevTypeTheme.makeGlassCard()

        let badge = IconBadgeView(
            symbol: "slider.horizontal.3",
            tint: DevTypeTheme.accent,
            size: 30,
            pointSize: 13
        )
        let title = DevTypeTheme.makeLabel(
            loc.s("crash.sections.title"),
            style: .body,
            weight: .bold,
            color: DevTypeTheme.textPrimary
        )
        title.translatesAutoresizingMaskIntoConstraints = false
        sectionsTitleLabel = title

        let identityBox = DevTypeTheme.makeButton(
            checkboxWithTitle: loc.s("crash.toggle.identity"),
            target: self,
            action: #selector(sectionToggleChanged(_:)),
            style: .caption
        )
        identityBox.state = options.includeIdentity ? .on : .off
        includeIdentityCheckbox = identityBox

        let logsBox = DevTypeTheme.makeButton(
            checkboxWithTitle: loc.s("crash.toggle.logs"),
            target: self,
            action: #selector(sectionToggleChanged(_:)),
            style: .caption
        )
        logsBox.state = options.includeRecentLogs ? .on : .off
        includeLogsCheckbox = logsBox

        let ipsBox = DevTypeTheme.makeButton(
            checkboxWithTitle: loc.s("crash.toggle.ips"),
            target: self,
            action: #selector(sectionToggleChanged(_:)),
            style: .caption
        )
        ipsBox.state = options.includeIPSFile ? .on : .off
        ipsBox.isEnabled = ipsAvailableFilename != nil
        includeIPSCheckbox = ipsBox

        let privacy = DevTypeTheme.makeLabel(
            loc.s("crash.privacy.note"),
            style: .caption2,
            color: DevTypeTheme.textSecondary,
            wrapping: true
        )
        privacyNoteLabel = privacy

        let stack = NSStackView(views: [identityBox, logsBox, ipsBox, privacy])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false

        let content = card.contentView
        content.addSubview(badge)
        content.addSubview(title)
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            badge.topAnchor.constraint(equalTo: content.topAnchor, constant: 12),
            badge.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 14),
            title.leadingAnchor.constraint(equalTo: badge.trailingAnchor, constant: 10),
            title.centerYAnchor.constraint(equalTo: badge.centerYAnchor),

            stack.topAnchor.constraint(equalTo: badge.bottomAnchor, constant: 8),
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 14),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -14),
            content.bottomAnchor.constraint(equalTo: stack.bottomAnchor, constant: 12)
        ])
        return card
    }

    private func makePreviewCard() -> GlassCardView {
        let card = DevTypeTheme.makeGlassCard()

        let title = DevTypeTheme.makeLabel(
            loc.s("crash.preview.title"),
            style: .caption,
            weight: .semibold,
            color: DevTypeTheme.textPrimary
        )
        title.translatesAutoresizingMaskIntoConstraints = false
        previewTitleLabel = title

        let well = ThemedSurfaceView(
            background: { DevTypeTheme.editorWellBackgroundStrong },
            border: { DevTypeTheme.hairline },
            borderWidth: 1,
            cornerRadius: 10,
            observesDisplayOptions: true
        )
        well.translatesAutoresizingMaskIntoConstraints = false

        let scroll = NSScrollView()
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = false
        scroll.borderType = .noBorder
        scroll.drawsBackground = false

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
        textView.textContainerInset = NSSize(width: 6, height: 6)
        textView.minSize = NSSize(width: 0, height: 0)
        textView.maxSize = NSSize(
            width: CGFloat.greatestFiniteMagnitude,
            height: CGFloat.greatestFiniteMagnitude
        )
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.textContainer?.containerSize = NSSize(
            width: 540,
            height: CGFloat.greatestFiniteMagnitude
        )
        scroll.documentView = textView
        previewTextView = textView

        well.addSubview(scroll)
        let content = card.contentView
        content.addSubview(title)
        content.addSubview(well)

        NSLayoutConstraint.activate([
            title.topAnchor.constraint(equalTo: content.topAnchor, constant: 10),
            title.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 14),
            title.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -14),

            well.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 6),
            well.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 14),
            well.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -14),
            well.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -12),
            well.heightAnchor.constraint(greaterThanOrEqualToConstant: 120),

            scroll.topAnchor.constraint(equalTo: well.topAnchor, constant: 4),
            scroll.leadingAnchor.constraint(equalTo: well.leadingAnchor, constant: 4),
            scroll.trailingAnchor.constraint(equalTo: well.trailingAnchor, constant: -4),
            scroll.bottomAnchor.constraint(equalTo: well.bottomAnchor, constant: -4)
        ])
        return card
    }

    // MARK: - Localization & Preview

    func refreshLocalization() {
        applyLocalizedCopy()
        actionBar?.refreshWrapping()
    }

    private func applyLocalizedCopy() {
        if let window {
            DevTypeTheme.styleWindow(window, title: loc.s("crash.window.title"))
        }

        let presentation = CrashIncidentPresentation(incident: incident, localization: loc)
        let versionText = incident.appVersion ?? loc.s("crash.value.unknown")
        let exceptionText = incident.exceptionType ?? loc.s("crash.value.unavailable")
        let queueText = incident.faultingQueue ?? loc.s("crash.value.unavailable")
        let ipsText = incident.ipsFilename ?? loc.s("crash.value.none")

        summaryTitleLabel?.stringValue = loc.s("crash.summary.title")
        detectedLabel?.stringValue = loc.s("crash.meta.detected", presentation.timestampText)
        versionLabel?.stringValue = loc.s("crash.meta.version", versionText)
        macOSLabel?.stringValue = loc.s("crash.meta.macOS", incident.macOSVersion)
        exceptionLabel?.stringValue = loc.s("crash.meta.exception", exceptionText)
        queueLabel?.stringValue = loc.s("crash.meta.queue", queueText)
        ipsLabel?.stringValue = loc.s("crash.meta.ips", ipsText)

        sectionsTitleLabel?.stringValue = loc.s("crash.sections.title")
        includeIdentityCheckbox?.title = loc.s("crash.toggle.identity")
        includeIdentityCheckbox?.setAccessibilityLabel(loc.s("crash.toggle.identity"))
        includeLogsCheckbox?.title = loc.s("crash.toggle.logs")
        includeLogsCheckbox?.setAccessibilityLabel(loc.s("crash.toggle.logs"))

        if let filename = ipsAvailableFilename {
            let title = loc.s("crash.toggle.ips.named", filename)
            includeIPSCheckbox?.title = title
            includeIPSCheckbox?.setAccessibilityLabel(title)
            includeIPSCheckbox?.isEnabled = true
        } else {
            let title = loc.s("crash.toggle.ips.unavailable")
            includeIPSCheckbox?.title = title
            includeIPSCheckbox?.setAccessibilityLabel(title)
            includeIPSCheckbox?.isEnabled = false
        }

        privacyNoteLabel?.stringValue = loc.s("crash.privacy.note")
        previewTitleLabel?.stringValue = loc.s("crash.preview.title")
        previewTextView?.setAccessibilityLabel(loc.s("crash.preview.title"))

        exportButton?.title = loc.s("crash.action.export")
        exportButton?.setAccessibilityLabel(loc.s("crash.action.export"))
        revealButton?.title = loc.s("crash.action.reveal")
        revealButton?.setAccessibilityLabel(loc.s("crash.action.reveal"))
        reportIssueButton?.title = loc.s("crash.action.reportIssue")
        reportIssueButton?.setAccessibilityLabel(loc.s("crash.action.reportIssue"))
        dismissButton?.title = loc.s("crash.action.dismiss")
        dismissButton?.setAccessibilityLabel(loc.s("crash.action.dismiss"))

        if let exportedBundleURL {
            statusLabel?.stringValue = loc.s(
                "crash.status.exported",
                exportedBundleURL.lastPathComponent
            )
        } else if !isExporting {
            statusLabel?.stringValue = loc.s("crash.status.ready")
        }
    }

    private func renderInitialPreview() {
        let summary = CrashBundleExporter.formatSummaryText(for: incident)
        previewTextView?.string = summary + "\n\n" + loc.s("crash.preview.loading")
    }

    private func loadPreview() {
        let initialOptions = options
        CrashBundleExporter.loadPreviewAsync(
            for: incident,
            options: initialOptions,
            diagnosticReportsDirectory: diagnosticReportsDirectory
        ) { [weak self] context, logLines, ipsPayloads, preview in
            guard let self else { return }
            self.cachedContext = context
            self.cachedLogLines = logLines
            self.cachedIPSPayloads = ipsPayloads
            if self.options == initialOptions {
                self.previewTextView?.string = preview.renderedPreview
            } else {
                self.renderCachedPreview()
            }
        }
    }

    /// Test seam: installs the context the async load would deliver. The `.ips` payloads are
    /// read here synchronously, as `loadPreviewAsync` does off-main.
    func applyLoadedPreviewForTesting(
        context: DiagnosticReport.Context,
        logLines: [String] = []
    ) {
        cachedContext = context
        cachedLogLines = logLines
        cachedIPSPayloads = CrashBundleExporter.loadIPSPayloads(
            for: incident,
            diagnosticReportsDirectory: diagnosticReportsDirectory
        )
        renderCachedPreview()
    }

    private func renderCachedPreview() {
        guard let cachedContext else {
            renderInitialPreview()
            return
        }
        let preview = CrashBundleExporter.buildPreview(
            for: incident,
            options: options,
            context: cachedContext,
            logLines: cachedLogLines,
            diagnosticReportsDirectory: diagnosticReportsDirectory,
            ipsSource: .preloaded(cachedIPSPayloads)
        )
        previewTextView?.string = preview.renderedPreview
    }

    /// Recomputes `options` from the checkboxes and updates the preview text immediately.
    @objc func sectionToggleChanged(_ sender: NSButton) {
        options.includeIdentity = includeIdentityCheckbox?.state == .on
        options.includeRecentLogs = includeLogsCheckbox?.state == .on
        options.includeIPSFile = (ipsAvailableFilename != nil) && (includeIPSCheckbox?.state == .on)
        renderCachedPreview()
    }

    // MARK: - Actions

    @objc private func exportBundle() {
        guard !isExporting else { return }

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
            self.performExport(to: destinationURL)
        }

        if let window {
            panel.beginSheetModal(for: window, completionHandler: finish)
        } else {
            finish(panel.runModal())
        }
    }

    func performExport(to destinationURL: URL) {
        isExporting = true
        if let exportButton {
            setControlEnabled(exportButton, isEnabled: false)
        }
        let exportingMessage = loc.s("crash.status.exporting")
        statusLabel?.stringValue = exportingMessage
        statusLabel?.textColor = DevTypeTheme.textSecondary
        announcementCoordinator.announceImmediate(
            exportingMessage,
            priority: .medium,
            deduplicate: false
        )

        exportRunner(
            incident,
            options,
            diagnosticReportsDirectory,
            destinationURL
        ) { [weak self] result in
            guard let self else { return }
            self.isExporting = false
            if let exportButton = self.exportButton {
                self.setControlEnabled(exportButton, isEnabled: true)
            }

            switch result {
            case .success(let exported):
                self.exportedBundleURL = exported.destinationURL
                if let revealButton = self.revealButton {
                    self.setControlEnabled(revealButton, isEnabled: true)
                }
                let exportedMessage = self.loc.s(
                    "crash.status.exported",
                    exported.destinationURL.lastPathComponent
                )
                self.statusLabel?.stringValue = exportedMessage
                self.statusLabel?.textColor = DevTypeTheme.statusGreen
                self.announcementCoordinator.announceImmediate(
                    exportedMessage,
                    priority: .medium,
                    deduplicate: false
                )
                DevTypeLog.app.info(
                    "[Diagnostics] exported crash bundle entries=\(exported.entryNames.count, privacy: .public) ipsIncluded=\(exported.ipsIncluded, privacy: .public) bytes=\(exported.totalBytes, privacy: .public)"
                )
            case .failure(let error):
                let failedMessage = self.loc.s("crash.status.exportFailed")
                self.statusLabel?.stringValue = failedMessage
                self.statusLabel?.textColor = DevTypeTheme.accentBright
                self.announcementCoordinator.announceImmediate(
                    failedMessage,
                    priority: .high,
                    deduplicate: false
                )
                DevTypeLog.app.error(
                    "[Diagnostics] crash bundle export failed \(DevTypeLog.errorMetadata(error), privacy: .public)"
                )
            }
        }
    }

    @objc private func revealExportedBundle() {
        guard let exportedBundleURL else { return }
        NSWorkspace.shared.activateFileViewerSelecting([exportedBundleURL])
    }

    @objc private func openGitHubIssue() {
        let url = CrashBundleExporter.gitHubIssueURL(
            for: incident,
            bundleFileName: exportedBundleURL?.lastPathComponent
        )
        NSWorkspace.shared.open(url)
    }

    @objc private func dismissWindow() {
        notifyDismissalOnce()
        close()
    }

    @objc private func windowWillCloseNotification(_ notification: Notification) {
        announcementCoordinator.reset(clearHistory: false)
        notifyDismissalOnce()
    }

    private func notifyDismissalOnce() {
        guard !didNotifyDismissal else { return }
        didNotifyDismissal = true
        onDismiss(incident.id)
    }
}

/// Action-button bar that stays on a single horizontal row when space permits and
/// wraps cleanly into two horizontal rows when text scale or narrow window width
/// exceeds the available horizontal budget.
private final class WrappingActionBarView: NSStackView, ThemeReactive {
    private let buttons: [NSButton]
    private let buttonSpacing: CGFloat
    private let fallbackWidth: CGFloat
    private var rowStacks: [NSStackView] = []
    private var isWrapped = false

    init(buttons: [NSButton], spacing: CGFloat = 8, fallbackWidth: CGFloat) {
        self.buttons = buttons
        self.buttonSpacing = spacing
        self.fallbackWidth = fallbackWidth
        super.init(frame: .zero)
        orientation = .vertical
        alignment = .trailing
        self.spacing = spacing
        translatesAutoresizingMaskIntoConstraints = false
        updateLayout(forAvailableWidth: fallbackWidth)
        ThemeEngine.shared.register(self, applyImmediately: false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func refreshWrapping() {
        let width = bounds.width > 0 ? bounds.width : fallbackWidth
        updateLayout(forAvailableWidth: width)
        needsLayout = true
    }

    func applyTheme(_ snapshot: ThemeSnapshot) {
        refreshWrapping()
    }

    override func layout() {
        if bounds.width > 0 {
            updateLayout(forAvailableWidth: bounds.width)
        }
        super.layout()
    }

    private func updateLayout(forAvailableWidth availableWidth: CGFloat) {
        let singleRowWidth = buttons.reduce(CGFloat(0)) { partial, button in
            partial + button.fittingSize.width
        } + buttonSpacing * CGFloat(max(0, buttons.count - 1))
        let shouldWrap = singleRowWidth > availableWidth && buttons.count > 2
        if !rowStacks.isEmpty && shouldWrap == isWrapped {
            return
        }

        for row in rowStacks {
            for view in row.arrangedSubviews {
                row.removeArrangedSubview(view)
                view.removeFromSuperview()
            }
            removeArrangedSubview(row)
            row.removeFromSuperview()
        }
        rowStacks.removeAll()

        let groups: [[NSButton]]
        if shouldWrap {
            let splitIndex = buttons.count / 2
            groups = [Array(buttons[..<splitIndex]), Array(buttons[splitIndex...])]
        } else {
            groups = [buttons]
        }

        for group in groups {
            let row = NSStackView(views: group)
            row.orientation = .horizontal
            row.alignment = .centerY
            row.spacing = buttonSpacing
            row.translatesAutoresizingMaskIntoConstraints = false
            addArrangedSubview(row)
            rowStacks.append(row)
        }

        isWrapped = shouldWrap
        invalidateIntrinsicContentSize()
    }
}
