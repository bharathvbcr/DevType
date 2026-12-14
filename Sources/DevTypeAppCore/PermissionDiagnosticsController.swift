import AppKit
import ExpanderEngine
import SwiftUI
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

    let viewModel = PermissionDiagnosticsViewModel()
    private(set) var hostingController: NSHostingController<DevTypeEnvironmentRoot<PermissionDiagnosticsView>>?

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
    private var lastExportedCrashBundleURL: URL?
    private var isExportingCrashBundle = false
    private var crashReporterController: CrashReporterWindowController?

    // §6.1: this file had zero `loc.s` calls.
    private let loc = LocalizationManager.shared

    init(crashHistoryStore: CrashHistoryStore = .shared) {
        self.crashHistoryStore = crashHistoryStore
        super.init(nibName: nil, bundle: nil)
        wireViewModelCallbacks()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func wireViewModelCallbacks() {
        viewModel.onSelectCrash = { [weak self] crashID in
            self?.crashHistorySelectionChanged(crashID)
        }
        viewModel.onExportCrashBundle = { [weak self] in
            self?.exportSelectedCrashBundle()
        }
        viewModel.onInspectCrash = { [weak self] in
            self?.inspectSelectedCrash()
        }
        viewModel.onRevealCrashBundle = { [weak self] in
            self?.revealExportedCrashBundle()
        }
        viewModel.onFilterChanged = { [weak self] _ in
            self?.applyLogFilter(updateStatus: true)
        }
        viewModel.onCopyLogs = { [weak self] in
            self?.copyDiagnosticLogs()
        }
        viewModel.onExportLogs = { [weak self] in
            self?.exportDiagnosticLogs()
        }
        viewModel.onReportIssue = { [weak self] in
            self?.reportIssue()
        }
        viewModel.onRefreshLogs = { [weak self] in
            self?.refreshDiagnosticLogs()
        }
    }

    // MARK: - Layout

    override func loadView() {
        let root = NSView()
        root.translatesAutoresizingMaskIntoConstraints = false

        let host = NSHostingController(
            rootView: DevTypeEnvironmentRoot {
                PermissionDiagnosticsView(viewModel: self.viewModel)
            }
        )
        host.sizingOptions = []
        addChild(host)
        hostingController = host

        let hostedView = host.view
        hostedView.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(hostedView)
        NSLayoutConstraint.activate([
            hostedView.topAnchor.constraint(equalTo: root.topAnchor),
            hostedView.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            hostedView.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            hostedView.bottomAnchor.constraint(equalTo: root.bottomAnchor)
        ])

        view = root
        reloadCrashHistory()
    }

    // MARK: - Log filter

    @objc private func logFilterChanged(_ sender: NSSearchField) {
        viewModel.filterQuery = sender.stringValue
        applyLogFilter(updateStatus: true)
    }

    /// Re-slices `lastReport` through the filter field. Cheap — substring match
    /// over a few thousand lines, no report rebuild.
    private func applyLogFilter(updateStatus: Bool) {
        guard !lastReport.isEmpty else { return }
        let projection = DiagnosticReportProjection.make(
            report: lastReport,
            query: viewModel.filterQuery
        )
        viewModel.logPreviewText = projection.text
        let canOutput = projection.isCopyable && !isBuildingReport
        viewModel.isCopyEnabled = canOutput
        viewModel.copyButtonTitle = projection.isFiltered
            ? loc.s("diagnostics.copy.filtered")
            : loc.s("diagnostics.copy")
        viewModel.isExportEnabled = canOutput && !isExportPanelOpen
        viewModel.exportButtonTitle = projection.isFiltered
            ? loc.s("diagnostics.export.filtered")
            : loc.s("diagnostics.export")
        if updateStatus {
            viewModel.logsStatusText = projection.isFiltered
                ? loc.s(
                    "diagnostics.logs.filtered",
                    projection.matchingLineCount,
                    projection.totalLineCount
                )
                : loc.s("diagnostics.logs.ready", lastReport.count)
            viewModel.logsStatusColor = DevTypeTheme.textSecondary
        }
    }

    // MARK: - Host hand-off

    /// Latest probe from the host. Cheap — never triggers a report build.
    func apply(_ evidence: Evidence) {
        pendingEvidence = evidence
        viewModel.bundleIDText = loc.s("diagnostics.bundleID", evidence.bundleID)
        viewModel.appPathText = loc.s("diagnostics.appPath", evidence.appPath)
        if let cdHash = evidence.cdHash {
            viewModel.cdHashText = loc.s("diagnostics.cdHash", cdHash)
            if let requirement = evidence.designatedRequirement, !requirement.isEmpty {
                viewModel.designatedRequirementText = loc.s("diagnostics.requirement", requirement)
            } else {
                viewModel.designatedRequirementText = ""
            }
        } else {
            viewModel.cdHashText = loc.s("diagnostics.cdHash.loading")
            viewModel.designatedRequirementText = ""
        }
        viewModel.siblingPaths = evidence.siblingPaths
        viewModel.injectHealthText = evidence.injectHealth
    }

    /// Called when the tab becomes visible. Rebuilds so the dump reflects whatever
    /// just happened in Settings; a build already in flight is left alone.
    func didBecomeVisible() {
        if let pendingEvidence { apply(pendingEvidence) }
        viewModel.requestFocus()
        reloadCrashHistory()
        reloadReport(action: .refresh)
    }

    // MARK: - Crash History

    func reloadCrashHistory() {
        crashRecords = crashHistoryStore.records()

        guard !crashRecords.isEmpty else {
            viewModel.crashItems = []
            viewModel.selectedCrashID = nil
            viewModel.crashMetadataSummary = ""
            viewModel.crashStatusText = ""
            viewModel.isExportCrashEnabled = false
            viewModel.isInspectCrashEnabled = false
            viewModel.showRevealCrashBundle = false
            return
        }

        viewModel.crashItems = crashRecords.map { incident in
            let presentation = CrashIncidentPresentation(incident: incident, localization: loc)
            return PermissionDiagnosticsViewModel.CrashHistoryItem(
                id: incident.id,
                menuTitle: presentation.menuTitle
            )
        }
        viewModel.selectedCrashID = crashRecords[0].id
        updateSelectedCrashMetadata()
    }

    private var selectedCrashIncident: CrashIncidentRecord? {
        guard let selectedID = viewModel.selectedCrashID else { return nil }
        return crashRecords.first { $0.id == selectedID }
    }

    private func crashHistorySelectionChanged(_ crashID: UUID?) {
        viewModel.selectedCrashID = crashID
        lastExportedCrashBundleURL = nil
        viewModel.showRevealCrashBundle = false
        viewModel.crashStatusText = ""
        updateSelectedCrashMetadata()
    }

    private func updateSelectedCrashMetadata() {
        guard let incident = selectedCrashIncident else {
            viewModel.crashMetadataSummary = ""
            viewModel.isExportCrashEnabled = false
            viewModel.isInspectCrashEnabled = false
            return
        }
        let presentation = CrashIncidentPresentation(incident: incident, localization: loc)
        viewModel.crashMetadataSummary = presentation.metadataSummary
        viewModel.isExportCrashEnabled = !isExportingCrashBundle
        viewModel.isInspectCrashEnabled = true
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
        viewModel.isExportCrashEnabled = false
        viewModel.crashStatusText = loc.s("crash.status.exporting")
        viewModel.crashStatusColor = DevTypeTheme.textSecondary

        CrashBundleExporter.exportBundleAsync(
            incident: incident,
            options: CrashBundleOptions(),
            cdHash: pendingEvidence?.cdHash,
            to: destinationURL
        ) { [weak self] result in
            guard let self else { return }
            self.isExportingCrashBundle = false
            self.viewModel.isExportCrashEnabled = self.selectedCrashIncident != nil

            switch result {
            case .success(let exported):
                self.lastExportedCrashBundleURL = exported.destinationURL
                self.viewModel.showRevealCrashBundle = true
                let exportedStatus = self.loc.s(
                    "crash.status.exported",
                    exported.destinationURL.lastPathComponent
                )
                self.viewModel.crashStatusText = exportedStatus
                self.viewModel.crashStatusColor = DevTypeTheme.statusGreen
                DevTypeAccessibility.announce(exportedStatus, in: self.view.window)
                DevTypeLog.app.info(
                    "[Diagnostics] exported historical crash bundle entries=\(exported.entryNames.count, privacy: .public) ipsIncluded=\(exported.ipsIncluded, privacy: .public) bytes=\(exported.totalBytes, privacy: .public)"
                )
            case .failure(let error):
                let failedStatus = self.loc.s("crash.status.exportFailed")
                self.viewModel.crashStatusText = failedStatus
                self.viewModel.crashStatusColor = DevTypeTheme.accentBright
                DevTypeAccessibility.announce(failedStatus, in: self.view.window)
                DevTypeLog.app.error(
                    "[Diagnostics] historical crash bundle export failed \(DevTypeLog.errorMetadata(error), privacy: .public)"
                )
            }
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
    var isCrashHistoryEmptyStateVisibleForTesting: Bool { viewModel.crashItems.isEmpty }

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
                viewModel.logsStatusText = loc.s("diagnostics.logs.busy")
            }
            return
        }
        isBuildingReport = true
        viewModel.isCopyEnabled = false
        viewModel.isExportEnabled = false
        viewModel.isRefreshEnabled = false
        viewModel.logsStatusText = action == .refresh
            ? loc.s("diagnostics.logs.refreshing")
            : loc.s("diagnostics.logs.building")
        viewModel.logsStatusColor = DevTypeTheme.textSecondary

        DiagnosticReport.buildAsync(cdHash: pendingEvidence?.cdHash) { [weak self] report in
            guard let self else { return }
            self.isBuildingReport = false
            self.viewModel.isRefreshEnabled = true
            self.lastReport = report
            self.applyLogFilter(updateStatus: action == .refresh)
            guard action != .refresh else {
                return
            }
            let projection = DiagnosticReportProjection.make(
                report: report,
                query: self.viewModel.filterQuery
            )
            guard projection.isCopyable else {
                self.viewModel.logsStatusText = self.loc.s(
                    "diagnostics.logs.filtered",
                    projection.matchingLineCount,
                    projection.totalLineCount
                )
                self.viewModel.logsStatusColor = DevTypeTheme.textSecondary
                return
            }
            switch action {
            case .refresh:
                return
            case .copy:
                if DiagnosticReport.copyToPasteboard(projection.text) {
                    let copiedStatus = self.loc.s(
                        "diagnostics.logs.copied",
                        projection.text.count
                    )
                    self.viewModel.logsStatusText = copiedStatus
                    self.viewModel.logsStatusColor = DevTypeTheme.statusGreen
                    self.viewModel.copyButtonTitle = self.loc.s("diagnostics.copied")
                    DevTypeAccessibility.announce(copiedStatus, in: self.view.window)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
                        guard let self else { return }
                        self.applyLogFilter(updateStatus: false)
                    }
                    DevTypeLog.permission.info(
                        "[Permission] UI Recovery copied diagnostic projection chars=\(projection.text.count, privacy: .public) filtered=\(projection.isFiltered, privacy: .public)"
                    )
                } else {
                    let failedStatus = self.loc.s("diagnostics.logs.copyFailed")
                    self.viewModel.logsStatusText = failedStatus
                    self.viewModel.logsStatusColor = DevTypeTheme.accentBright
                    DevTypeAccessibility.announce(failedStatus, in: self.view.window)
                }
            case .export:
                self.presentExportPanel(for: projection)
            }
        }
    }

    private func presentExportPanel(for projection: DiagnosticReportProjection) {
        guard !isExportPanelOpen else { return }
        isExportPanelOpen = true
        viewModel.isExportEnabled = false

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
            do {
                try DiagnosticLogExporter.write(projection: projection, to: url)
                let exportedStatus = self.loc.s(
                    "diagnostics.logs.exported",
                    url.lastPathComponent
                )
                self.viewModel.logsStatusText = exportedStatus
                self.viewModel.logsStatusColor = DevTypeTheme.statusGreen
                DevTypeAccessibility.announce(exportedStatus, in: self.view.window)
                DevTypeLog.permission.info(
                    "[Permission] UI Recovery exported diagnostic projection chars=\(projection.text.count, privacy: .public) filtered=\(projection.isFiltered, privacy: .public)"
                )
            } catch {
                let failedStatus = self.loc.s("diagnostics.logs.exportFailed")
                self.viewModel.logsStatusText = failedStatus
                self.viewModel.logsStatusColor = DevTypeTheme.accentBright
                DevTypeAccessibility.announce(failedStatus, in: self.view.window)
                DevTypeLog.permission.error(
                    "[Permission] UI Recovery diagnostic export failed \(DevTypeLog.errorMetadata(error), privacy: .public)"
                )
            }
        }

        if let window = view.window {
            panel.beginSheetModal(for: window, completionHandler: finish)
        } else {
            NSApp.activate(ignoringOtherApps: true)
            panel.begin(completionHandler: finish)
        }
    }
}
