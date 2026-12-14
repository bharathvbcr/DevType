import Foundation

/// User-controlled toggles selecting which diagnostic sections enter an exported crash bundle.
public struct CrashBundleOptions: Equatable, Sendable {
    public var includeIdentity: Bool
    public var includeRecentLogs: Bool
    public var includeIPSFile: Bool

    public init(
        includeIdentity: Bool = true,
        includeRecentLogs: Bool = true,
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

    private struct BundleManifest: Codable {
        let schemaVersion: Int
        let generatedAt: Date
        let incident: CrashIncidentRecord
        let includedSections: IncludedSections
        let ipsIncluded: Bool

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
        diagnosticReportsDirectory: URL? = nil
    ) -> CrashBundlePreview {
        let summaryText = formatSummaryText(for: incident)
        let diagnosticReportText = formatOptionalDiagnosticReport(
            options: options,
            context: context,
            logLines: logLines
        )
        let ipsStatus = inspectIPSAttachment(
            for: incident,
            includeIPSFile: options.includeIPSFile,
            diagnosticReportsDirectory: diagnosticReportsDirectory
        )

        var sections: [String] = [summaryText]
        switch ipsStatus {
        case .available(let filename, let byteCount):
            sections.append("-- Attached .ips file --\n\(filename) (\(byteCount) bytes)")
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
        completion: @escaping (DiagnosticReport.Context, [String], CrashBundlePreview) -> Void
    ) {
        DispatchQueue.global(qos: .userInitiated).async {
            let context = DiagnosticReport.captureContext(cdHash: cdHash)
            let logs = DiagnosticReport.fetchRecentLogLines()
            let preview = buildPreview(
                for: incident,
                options: options,
                context: context,
                logLines: logs,
                diagnosticReportsDirectory: diagnosticReportsDirectory
            )
            DispatchQueue.main.async {
                completion(context, logs, preview)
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
        let directory = diagnosticReportsDirectory ?? UncleanExitSentinel.defaultDiagnosticReportsDirectory

        var ipsData: Data?
        var ipsFilename: String?
        if options.includeIPSFile, let candidate = incident.ipsFilename {
            if let validated = UncleanExitSentinel.readValidatedCrashReportData(
                named: candidate,
                in: directory
            ) {
                ipsData = validated
                ipsFilename = candidate
            }
        }

        let manifest = BundleManifest(
            schemaVersion: 1,
            generatedAt: generatedAt,
            incident: incident,
            includedSections: BundleManifest.IncludedSections(
                identity: options.includeIdentity,
                recentLogs: options.includeRecentLogs,
                ipsFile: options.includeIPSFile
            ),
            ipsIncluded: ipsData != nil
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

        if let ipsFilename, let ipsData {
            entries.append(("\(rootFolder)/\(ipsFilename)", ipsData))
        }

        let archiveData = try InMemoryZipWriter.archive(entries: entries)
        return (archiveData, entries.map(\.name), ipsData != nil)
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

/// Pure-Swift, in-memory ZIP writer using STORE (method 0) and IEEE CRC-32.
/// Never spawns external processes and writes regular-file entries only (no symlinks).
internal enum InMemoryZipWriter {
    private static let localFileHeaderSignature: UInt32 = 0x0403_4b50
    private static let centralDirectorySignature: UInt32 = 0x0201_4b50
    private static let eocdSignature: UInt32 = 0x0605_4b50
    private static let utf8Flag: UInt16 = 0x0800
    private static let versionMadeByUnix: UInt16 = (3 << 8) | 20
    private static let versionNeeded: UInt16 = 20
    private static let regularFileExternalAttributes: UInt32 = 0o100644 << 16

    static func archive(entries: [(name: String, data: Data)]) throws -> Data {
        var archive = Data()
        var centralDirectory = Data()

        guard entries.count <= Int(UInt16.max) else {
            throw CrashBundleExporter.ExportError.archiveTooLarge
        }

        for entry in entries {
            guard InMemoryZipReader.isSafeArchivePath(entry.name), !entry.name.hasSuffix("/") else {
                throw CrashBundleExporter.ExportError.invalidArchiveEntry(entry.name)
            }
            let nameData = Data(entry.name.utf8)
            guard nameData.count <= Int(UInt16.max),
                  entry.data.count <= Int(UInt32.max),
                  archive.count <= Int(UInt32.max) else {
                throw CrashBundleExporter.ExportError.archiveTooLarge
            }

            let localHeaderOffset = UInt32(archive.count)
            let crc = InMemoryZipReader.crc32(of: entry.data)
            let size = UInt32(entry.data.count)
            let nameLength = UInt16(nameData.count)

            // Local file header (30 bytes + filename)
            appendUInt32(&archive, localFileHeaderSignature)
            appendUInt16(&archive, versionNeeded)
            appendUInt16(&archive, utf8Flag)
            appendUInt16(&archive, 0) // compression method: STORE
            appendUInt16(&archive, 0) // mod time
            appendUInt16(&archive, 0) // mod date
            appendUInt32(&archive, crc)
            appendUInt32(&archive, size)
            appendUInt32(&archive, size)
            appendUInt16(&archive, nameLength)
            appendUInt16(&archive, 0) // extra length
            archive.append(nameData)
            archive.append(entry.data)

            // Central directory header (46 bytes + filename)
            appendUInt32(&centralDirectory, centralDirectorySignature)
            appendUInt16(&centralDirectory, versionMadeByUnix)
            appendUInt16(&centralDirectory, versionNeeded)
            appendUInt16(&centralDirectory, utf8Flag)
            appendUInt16(&centralDirectory, 0) // compression method: STORE
            appendUInt16(&centralDirectory, 0) // mod time
            appendUInt16(&centralDirectory, 0) // mod date
            appendUInt32(&centralDirectory, crc)
            appendUInt32(&centralDirectory, size)
            appendUInt32(&centralDirectory, size)
            appendUInt16(&centralDirectory, nameLength)
            appendUInt16(&centralDirectory, 0) // extra length
            appendUInt16(&centralDirectory, 0) // comment length
            appendUInt16(&centralDirectory, 0) // disk number start
            appendUInt16(&centralDirectory, 0) // internal attributes
            appendUInt32(&centralDirectory, regularFileExternalAttributes)
            appendUInt32(&centralDirectory, localHeaderOffset)
            centralDirectory.append(nameData)
        }

        guard archive.count <= Int(UInt32.max),
              centralDirectory.count <= Int(UInt32.max) else {
            throw CrashBundleExporter.ExportError.archiveTooLarge
        }

        let cdOffset = UInt32(archive.count)
        let cdSize = UInt32(centralDirectory.count)
        let entryCount = UInt16(entries.count)

        archive.append(centralDirectory)

        // End of central directory record (22 bytes)
        appendUInt32(&archive, eocdSignature)
        appendUInt16(&archive, 0) // disk number
        appendUInt16(&archive, 0) // cd start disk
        appendUInt16(&archive, entryCount)
        appendUInt16(&archive, entryCount)
        appendUInt32(&archive, cdSize)
        appendUInt32(&archive, cdOffset)
        appendUInt16(&archive, 0) // comment length

        return archive
    }

    private static func appendUInt16(_ data: inout Data, _ value: UInt16) {
        var littleEndian = value.littleEndian
        withUnsafeBytes(of: &littleEndian) { data.append(contentsOf: $0) }
    }

    private static func appendUInt32(_ data: inout Data, _ value: UInt32) {
        var littleEndian = value.littleEndian
        withUnsafeBytes(of: &littleEndian) { data.append(contentsOf: $0) }
    }
}
