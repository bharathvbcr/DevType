import Foundation

/// User-controlled toggles selecting which diagnostic sections enter an exported crash bundle.
///
/// Identity and recent logs default to off: the bundle is written for a public issue, and the
/// identity section carries app and executable paths (the user's home folder). Callers opt in.
public struct CrashBundleOptions: Equatable, Sendable {
    public var includeIdentity: Bool
    public var includeRecentLogs: Bool
    public var includeIPSFile: Bool

    public init(
        includeIdentity: Bool = false,
        includeRecentLogs: Bool = false,
        includeIPSFile: Bool = true
    ) {
        self.includeIdentity = includeIdentity
        self.includeRecentLogs = includeRecentLogs
        self.includeIPSFile = includeIPSFile
    }
}

/// Availability state of a validated `.ips` crash report for a given incident.
public enum CrashBundleIPSStatus: Equatable, Sendable {
    case available(filename: String, byteCount: Int)
    case excluded(filename: String, byteCount: Int)
    case unavailable
}

/// The validated `.ips` bytes for one incident, read and redacted once so that preview
/// re-renders (every section toggle) never touch the disk or re-run the JSON redaction.
public struct CrashBundleIPSPayloads: Equatable, Sendable {
    public let filename: String
    public let rawData: Data
    /// `nil` when redaction failed; callers then fail closed and never attach `rawData` unredacted.
    public let redactedData: Data?

    public init(filename: String, rawData: Data, redactedData: Data?) {
        self.filename = filename
        self.rawData = rawData
        self.redactedData = redactedData
    }
}

/// Where `CrashBundleExporter.buildPreview` takes the `.ips` bytes from.
public enum CrashBundleIPSSource: Equatable, Sendable {
    /// Read and redact the incident's `.ips` now. Blocking: call off the main thread.
    case readFromDisk
    /// Payloads already loaded by `CrashBundleExporter.loadIPSPayloads`; `nil` means no
    /// validated report exists.
    case preloaded(CrashBundleIPSPayloads?)
}

/// Result returned after exporting a `.zip` diagnostic bundle to disk.
public struct CrashBundleExportResult: Equatable, Sendable {
    public let destinationURL: URL
    public let entryNames: [String]
    public let ipsIncluded: Bool
    public let totalBytes: Int

    public init(
        destinationURL: URL,
        entryNames: [String],
        ipsIncluded: Bool,
        totalBytes: Int
    ) {
        self.destinationURL = destinationURL
        self.entryNames = entryNames
        self.ipsIncluded = ipsIncluded
        self.totalBytes = totalBytes
    }
}

/// Live inspection snapshot rendered in the Crash Reporter window before export.
public struct CrashBundlePreview: Equatable, Sendable {
    public let summaryText: String
    public let diagnosticReportText: String?
    public let ipsStatus: CrashBundleIPSStatus
    public let renderedPreview: String

    public init(
        summaryText: String,
        diagnosticReportText: String?,
        ipsStatus: CrashBundleIPSStatus,
        renderedPreview: String
    ) {
        self.summaryText = summaryText
        self.diagnosticReportText = diagnosticReportText
        self.ipsStatus = ipsStatus
        self.renderedPreview = renderedPreview
    }
}

/// Builds structured, privacy-preserving `.zip` diagnostic bundles and pre-filled GitHub issue
/// URLs for local crash incidents.
///
/// No crash data leaves the machine automatically. All `.ips` reads enforce the exact same
/// `lstat` / `O_NOFOLLOW` / `fstat` / size / DevType-ownership guards as `UncleanExitSentinel`.
public enum CrashBundleExporter {
    public enum ExportError: Error, Equatable {
        case invalidArchiveEntry(String)
        case archiveTooLarge
    }

    static let ipsPreviewLineLimit = 80
    static let ipsPreviewByteLimit = 8_192

    private struct PreparedIPSAttachment {
        let filename: String
        let data: Data
        let isRedacted: Bool
    }

    private struct BundleManifest: Codable {
        let schemaVersion: Int
        let generatedAt: Date
        let incident: CrashIncidentRecord
        let includedSections: IncludedSections
        let ipsIncluded: Bool
        let ipsRedacted: Bool

        struct IncludedSections: Codable {
            let identity: Bool
            let recentLogs: Bool
            let ipsFile: Bool
        }
    }

    /// Suggested `.zip` filename for `NSSavePanel`.
    public static func suggestedFilename(for incident: CrashIncidentRecord) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd-HHmmss"
        let stamp = formatter.string(from: incident.detectedAt)
        return "DevType-Crash-\(stamp).zip"
    }

    /// Checks whether a validated `.ips` report is currently readable on disk for `incident`.
    public static func inspectIPSAttachment(
        for incident: CrashIncidentRecord,
        includeIPSFile: Bool = true,
        diagnosticReportsDirectory: URL? = nil
    ) -> CrashBundleIPSStatus {
        guard let filename = incident.ipsFilename else { return .unavailable }
        let directory = diagnosticReportsDirectory ?? UncleanExitSentinel.defaultDiagnosticReportsDirectory
        guard let data = UncleanExitSentinel.readValidatedCrashReportData(
            named: filename,
            in: directory
        ) else {
            return .unavailable
        }
        return includeIPSFile
            ? .available(filename: filename, byteCount: data.count)
            : .excluded(filename: filename, byteCount: data.count)
    }

    /// Formats the human-readable crash summary text included in both the preview and `.zip`.
    public static func formatSummaryText(for incident: CrashIncidentRecord) -> String {
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime]
        var lines: [String] = [
            "=== DevType Crash Incident ===",
            "Incident ID: \(incident.id.uuidString)",
            "Detected: \(iso.string(from: incident.detectedAt))",
            "App version: \(incident.appVersion ?? "unknown")",
            "macOS: \(incident.macOSVersion)",
            "Exception: \(incident.exceptionType ?? "unavailable")",
            "Faulting queue: \(incident.faultingQueue ?? "unavailable")",
            "IPS report: \(incident.ipsFilename ?? "none")"
        ]
        if !incident.summaryLines.isEmpty {
            lines.append("")
            lines.append("-- Recorded sentinel lines --")
            lines.append(contentsOf: incident.summaryLines)
        }
        return lines.joined(separator: "\n")
    }

    /// Builds a live preview of the bundle contents for the current toggle selections.
    public static func buildPreview(
        for incident: CrashIncidentRecord,
        options: CrashBundleOptions,
        context: DiagnosticReport.Context,
        logLines: [String],
        diagnosticReportsDirectory: URL? = nil,
        ipsSource: CrashBundleIPSSource = .readFromDisk
    ) -> CrashBundlePreview {
        let summaryText = formatSummaryText(for: incident)
        let diagnosticReportText = formatOptionalDiagnosticReport(
            options: options,
            context: context,
            logLines: logLines
        )
        let payloads: CrashBundleIPSPayloads?
        switch ipsSource {
        case .readFromDisk:
            payloads = loadIPSPayloads(for: incident, diagnosticReportsDirectory: diagnosticReportsDirectory)
        case .preloaded(let loaded):
            payloads = loaded
        }
        let preparedIPS = payloads.flatMap {
            prepareIPSAttachment(from: $0, includeIdentity: options.includeIdentity)
        }
        let ipsStatus: CrashBundleIPSStatus
        if let payloads, !options.includeIPSFile {
            // The user left the file out. Say so even when redaction failed: the report exists,
            // it just would not have been attached.
            ipsStatus = .excluded(
                filename: payloads.filename,
                byteCount: preparedIPS?.data.count ?? payloads.rawData.count
            )
        } else if let preparedIPS {
            ipsStatus = .available(filename: preparedIPS.filename, byteCount: preparedIPS.data.count)
        } else {
            ipsStatus = .unavailable
        }

        var sections: [String] = [summaryText]
        switch ipsStatus {
        case .available(let filename, let byteCount):
            if let preparedIPS {
                let redactionLabel = preparedIPS.isRedacted ? "redacted" : "unredacted"
                let excerpt = formatIPSPreviewExcerpt(preparedIPS.data)
                sections.append(
                    "-- Attached .ips file --\n\(filename) (\(byteCount) bytes, \(redactionLabel))\n\(excerpt)"
                )
            } else {
                sections.append("-- Attached .ips file --\n(no matching .ips file available)")
            }
        case .excluded(let filename, _):
            sections.append("-- Attached .ips file --\n(excluded by user: \(filename))")
        case .unavailable:
            sections.append("-- Attached .ips file --\n(no matching .ips file available)")
        }
        if let diagnosticReportText {
            sections.append(diagnosticReportText)
        }

        return CrashBundlePreview(
            summaryText: summaryText,
            diagnosticReportText: diagnosticReportText,
            ipsStatus: ipsStatus,
            renderedPreview: sections.joined(separator: "\n\n")
        )
    }

    /// Loads diagnostic context and recent logs off the main thread to populate the preview.
    public static func loadPreviewAsync(
        for incident: CrashIncidentRecord,
        options: CrashBundleOptions,
        cdHash: String? = nil,
        diagnosticReportsDirectory: URL? = nil,
        completion: @escaping (
            DiagnosticReport.Context,
            [String],
            CrashBundleIPSPayloads?,
            CrashBundlePreview
        ) -> Void
    ) {
        DispatchQueue.global(qos: .userInitiated).async {
            let context = DiagnosticReport.captureContext(cdHash: cdHash)
            let logs = DiagnosticReport.fetchRecentLogLines()
            let payloads = loadIPSPayloads(for: incident, diagnosticReportsDirectory: diagnosticReportsDirectory)
            let preview = buildPreview(
                for: incident,
                options: options,
                context: context,
                logLines: logs,
                diagnosticReportsDirectory: diagnosticReportsDirectory,
                ipsSource: .preloaded(payloads)
            )
            DispatchQueue.main.async {
                completion(context, logs, payloads, preview)
            }
        }
    }

    /// Builds the in-memory `.zip` archive bytes for `incident` using the chosen section toggles.
    public static func buildZipArchive(
        for incident: CrashIncidentRecord,
        options: CrashBundleOptions,
        context: DiagnosticReport.Context,
        logLines: [String],
        diagnosticReportsDirectory: URL? = nil,
        generatedAt: Date = Date()
    ) throws -> (data: Data, entryNames: [String], ipsIncluded: Bool) {
        let rootFolder = suggestedFilename(for: incident).replacingOccurrences(of: ".zip", with: "")
        let preparedIPS: PreparedIPSAttachment? = options.includeIPSFile
            ? loadIPSPayloads(
                for: incident,
                diagnosticReportsDirectory: diagnosticReportsDirectory,
                redact: !options.includeIdentity
            )
                .flatMap { prepareIPSAttachment(from: $0, includeIdentity: options.includeIdentity) }
            : nil

        let manifest = BundleManifest(
            schemaVersion: 1,
            generatedAt: generatedAt,
            incident: incident,
            includedSections: BundleManifest.IncludedSections(
                identity: options.includeIdentity,
                recentLogs: options.includeRecentLogs,
                ipsFile: options.includeIPSFile
            ),
            ipsIncluded: preparedIPS != nil,
            ipsRedacted: preparedIPS?.isRedacted ?? false
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let manifestData = try encoder.encode(manifest)

        var entries: [(name: String, data: Data)] = [
            ("\(rootFolder)/crash-summary.json", manifestData),
            ("\(rootFolder)/crash-summary.txt", Data(formatSummaryText(for: incident).utf8))
        ]

        if let diagnosticText = formatOptionalDiagnosticReport(
            options: options,
            context: context,
            logLines: logLines
        ) {
            entries.append(("\(rootFolder)/diagnostic-report.txt", Data(diagnosticText.utf8)))
        }

        if let preparedIPS {
            entries.append(("\(rootFolder)/\(preparedIPS.filename)", preparedIPS.data))
        }

        guard entries.count <= Int(UInt16.max) else {
            throw ExportError.archiveTooLarge
        }
        for entry in entries where !InMemoryZipReader.isSafeArchivePath(entry.name) || entry.name.hasSuffix("/") {
            throw ExportError.invalidArchiveEntry(entry.name)
        }
        // One ZIP writer for the app: the shared Sync/InMemoryZipWriter (also used by SnippetExporter).
        let archiveData: Data
        do {
            archiveData = try InMemoryZipWriter.writeArchive(
                entries: entries.map { InMemoryZipWriter.Entry(name: $0.name, data: $0.data) }
            )
        } catch {
            throw ExportError.archiveTooLarge
        }
        return (archiveData, entries.map(\.name), preparedIPS != nil)
    }

    /// Exports a `.zip` diagnostic bundle off the main thread and writes it atomically (`0o600`).
    public static func exportBundleAsync(
        incident: CrashIncidentRecord,
        options: CrashBundleOptions,
        cdHash: String? = nil,
        diagnosticReportsDirectory: URL? = nil,
        to destinationURL: URL,
        completion: @escaping (Result<CrashBundleExportResult, Error>) -> Void
    ) {
        DispatchQueue.global(qos: .userInitiated).async {
            let result: Result<CrashBundleExportResult, Error>
            do {
                let context = DiagnosticReport.captureContext(cdHash: cdHash)
                let logs = options.includeRecentLogs
                    ? DiagnosticReport.fetchRecentLogLines()
                    : []
                let built = try buildZipArchive(
                    for: incident,
                    options: options,
                    context: context,
                    logLines: logs,
                    diagnosticReportsDirectory: diagnosticReportsDirectory
                )
                try FilePermissions.atomicWrite(built.data, to: destinationURL)
                result = .success(CrashBundleExportResult(
                    destinationURL: destinationURL,
                    entryNames: built.entryNames,
                    ipsIncluded: built.ipsIncluded,
                    totalBytes: built.data.count
                ))
            } catch {
                result = .failure(error)
            }
            DispatchQueue.main.async {
                completion(result)
            }
        }
    }

    /// Builds a pre-filled GitHub Issues URL using `UpdateChecker.repositoryOwner` and
    /// `UpdateChecker.repositoryName`. Contains only sanitized crash metadata — never raw logs
    /// or snippet contents.
    public static func gitHubIssueURL(
        for incident: CrashIncidentRecord,
        bundleFileName: String? = nil
    ) -> URL {
        let baseString = "https://github.com/\(UpdateChecker.repositoryOwner)/\(UpdateChecker.repositoryName)/issues/new"
        var components = URLComponents(string: baseString)

        let exceptionSummary = incident.exceptionType ?? "Unclean exit"
        let versionSummary = incident.appVersion ?? "unknown"
        let title = "Crash report: \(exceptionSummary) (DevType \(versionSummary))"

        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime]

        var bodyLines: [String] = [
            "### Crash Summary",
            "- **Detected**: \(iso.string(from: incident.detectedAt))",
            "- **App version**: \(versionSummary)",
            "- **macOS**: \(incident.macOSVersion)",
            "- **Exception**: \(incident.exceptionType ?? "unavailable")",
            "- **Faulting queue**: \(incident.faultingQueue ?? "unavailable")",
            "- **IPS report**: \(incident.ipsFilename ?? "none")",
            "",
            "### Diagnostic Bundle"
        ]
        if let bundleFileName, !bundleFileName.isEmpty {
            bodyLines.append("Attach exported bundle: `\(bundleFileName)`")
        } else {
            bodyLines.append("Please attach the exported `.zip` diagnostic bundle if you chose to export one.")
        }
        bodyLines.append(contentsOf: [
            "",
            "### Steps to Reproduce",
            "1. ",
            "2. ",
            "",
            "### Additional Context",
            ""
        ])

        components?.queryItems = [
            URLQueryItem(name: "labels", value: "bug"),
            URLQueryItem(name: "title", value: title),
            URLQueryItem(name: "body", value: bodyLines.joined(separator: "\n"))
        ]
        return components?.url ?? URL(string: baseString)!
    }

    // MARK: - Helpers

    /// Reads the incident's validated `.ips` and redacts it once. Blocking (file read and JSON
    /// redaction of up to the sentinel's size cap): call off the main thread.
    /// Pass `redact: false` only when the caller will attach the unredacted bytes anyway.
    public static func loadIPSPayloads(
        for incident: CrashIncidentRecord,
        diagnosticReportsDirectory: URL? = nil,
        redact: Bool = true
    ) -> CrashBundleIPSPayloads? {
        guard let candidate = incident.ipsFilename else { return nil }
        let directory = diagnosticReportsDirectory ?? UncleanExitSentinel.defaultDiagnosticReportsDirectory
        guard let validated = UncleanExitSentinel.readValidatedCrashReportData(
            named: candidate,
            in: directory
        ) else {
            return nil
        }
        return CrashBundleIPSPayloads(
            filename: candidate,
            rawData: validated,
            redactedData: redact ? DiagnosticPrivacy.redactIPSReportData(validated) : nil
        )
    }

    private static func prepareIPSAttachment(
        from payloads: CrashBundleIPSPayloads,
        includeIdentity: Bool
    ) -> PreparedIPSAttachment? {
        if includeIdentity {
            return PreparedIPSAttachment(filename: payloads.filename, data: payloads.rawData, isRedacted: false)
        }
        guard let redacted = payloads.redactedData else {
            // Fail closed: never attach raw bytes when redaction is required and fails.
            return nil
        }
        return PreparedIPSAttachment(filename: payloads.filename, data: redacted, isRedacted: true)
    }

    static func formatIPSPreviewExcerpt(
        _ data: Data,
        maxLines: Int = ipsPreviewLineLimit,
        maxUTF8Bytes: Int = ipsPreviewByteLimit
    ) -> String {
        if data.isEmpty {
            return "(empty .ips payload)"
        }
        guard let text = String(bytes: data, encoding: .utf8) else {
            return "(non-UTF-8 .ips payload)"
        }

        let lineCap = max(1, maxLines)
        let byteCap = max(1, maxUTF8Bytes)
        let allLines = text.split(separator: "\n", omittingEmptySubsequences: false)
        var retainedLines: [String] = []
        retainedLines.reserveCapacity(min(allLines.count, lineCap))
        var retainedBytes = 0
        var truncated = false

        for lineSlice in allLines {
            if retainedLines.count >= lineCap {
                truncated = true
                break
            }
            let line = String(lineSlice)
            let separatorBytes = retainedLines.isEmpty ? 0 : 1
            let lineBytes = line.utf8.count
            if retainedBytes + separatorBytes + lineBytes <= byteCap {
                retainedLines.append(line)
                retainedBytes += separatorBytes + lineBytes
            } else {
                if retainedLines.isEmpty {
                    let prefix = utf8Prefix(of: line, maxBytes: byteCap)
                    retainedLines.append(prefix)
                    retainedBytes = prefix.utf8.count
                }
                truncated = true
                break
            }
        }

        if truncated {
            retainedLines.append(
                "... (preview truncated: showing \(retainedBytes) of \(data.count) bytes)"
            )
        }
        return retainedLines.joined(separator: "\n")
    }

    private static func utf8Prefix(of string: String, maxBytes: Int) -> String {
        var result = ""
        var usedBytes = 0
        for character in string {
            let charBytes = character.utf8.count
            if usedBytes + charBytes > maxBytes {
                break
            }
            result.append(character)
            usedBytes += charBytes
        }
        return result
    }

    private static func formatOptionalDiagnosticReport(
        options: CrashBundleOptions,
        context: DiagnosticReport.Context,
        logLines: [String]
    ) -> String? {
        guard options.includeIdentity || options.includeRecentLogs else {
            return nil
        }

        var parts: [String] = []
        if options.includeIdentity {
            parts.append(DiagnosticReport.formatHeader(
                context,
                includeIdentity: true,
                includeLogMirror: options.includeRecentLogs
            ))
        } else if options.includeRecentLogs {
            parts.append(DiagnosticReport.formatHeader(
                context,
                includeIdentity: false,
                includeLogMirror: true
            ))
        }

        if options.includeRecentLogs {
            parts.append("")
            parts.append("-- Recent OSLog (subsystem \(DevTypeLog.subsystem)) --")
            if logLines.isEmpty {
                parts.append("(no recent entries — OSLogStore empty or unavailable)")
            } else {
                let projection = DiagnosticReport.boundedHeaderProjection(
                    logLines,
                    itemLimit: DiagnosticReport.defaultLogLineLimit + 1,
                    byteLimit: DiagnosticReport.defaultLogByteLimit
                )
                parts.append(projection.summaryLine(label: "recent-oslog-lines"))
                parts.append(contentsOf: projection.retainedLines)
            }
        }

        parts.append("")
        parts.append("=== End DevType Diagnostic Report ===")
        return parts.joined(separator: "\n")
    }
}
