import AppKit
import ExpanderEngine
import SwiftUI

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
    private var pendingEvidence: Evidence?

    // §6.1: this file had zero `loc.s` calls.
    private let loc = LocalizationManager.shared

    override init(nibName nibNameOrNil: NSNib.Name?, bundle nibBundleOrNil: Bundle?) {
        super.init(nibName: nibNameOrNil, bundle: nibBundleOrNil)
        wireViewModelCallbacks()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func wireViewModelCallbacks() {
        viewModel.onFilterChanged = { [weak self] _ in
            self?.applyLogFilter(updateStatus: true)
        }
        viewModel.onCopyLogs = { [weak self] in
            self?.copyDiagnosticLogs()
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
        viewModel.isCopyEnabled = projection.isCopyable && !isBuildingReport
        viewModel.copyButtonTitle = projection.isFiltered
            ? loc.s("diagnostics.copy.filtered")
            : loc.s("diagnostics.copy")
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
        reloadReport(copyToPasteboard: false)
    }

    // MARK: - Report

    @objc private func copyDiagnosticLogs() {
        reloadReport(copyToPasteboard: true)
    }

    @objc private func refreshDiagnosticLogs() {
        reloadReport(copyToPasteboard: false)
    }

    private func reloadReport(copyToPasteboard: Bool) {
        guard !isBuildingReport else {
            if copyToPasteboard {
                viewModel.logsStatusText = loc.s("diagnostics.logs.busy")
            }
            return
        }
        isBuildingReport = true
        viewModel.isCopyEnabled = false
        viewModel.isRefreshEnabled = false
        viewModel.logsStatusText = copyToPasteboard
            ? loc.s("diagnostics.logs.building")
            : loc.s("diagnostics.logs.refreshing")
        viewModel.logsStatusColor = DevTypeTheme.textSecondary

        DiagnosticReport.buildAsync(cdHash: pendingEvidence?.cdHash) { [weak self] report in
            guard let self else { return }
            self.isBuildingReport = false
            self.viewModel.isRefreshEnabled = true
            self.lastReport = report
            self.applyLogFilter(updateStatus: !copyToPasteboard)
            guard copyToPasteboard else {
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
        }
    }
}
