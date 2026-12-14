import AppKit
import ExpanderEngine
import XCTest
@testable import DevTypeAppCore

final class PermissionDiagnosticsCopyTests: XCTestCase {
    func testFilteredProjectionContainsExactlyTheVisibleMatchingLines() {
        let report = "Header\nAlpha permission denied\nbeta ready\nÁLPHA retry"

        let projection = DiagnosticReportProjection.make(
            report: report,
            query: "  alpha  "
        )

        XCTAssertEqual(projection.text, "Alpha permission denied\nÁLPHA retry")
        XCTAssertEqual(projection.matchingLineCount, 2)
        XCTAssertEqual(projection.totalLineCount, 4)
        XCTAssertTrue(projection.isFiltered)
    }

    func testUnfilteredProjectionPreservesTheReportByteForByte() {
        let report = "Header\nline with trailing spaces   \n\nfinal\n"

        let projection = DiagnosticReportProjection.make(report: report, query: " \n\t ")

        XCTAssertEqual(projection.text, report)
        XCTAssertEqual(projection.matchingLineCount, 5)
        XCTAssertEqual(projection.totalLineCount, 5)
        XCTAssertFalse(projection.isFiltered)
    }

    func testNoMatchProducesAnEmptyNonCopyableProjection() {
        let projection = DiagnosticReportProjection.make(
            report: "Permission ready\nTap active",
            query: "voice"
        )

        XCTAssertEqual(projection.text, "")
        XCTAssertEqual(projection.matchingLineCount, 0)
        XCTAssertEqual(projection.totalLineCount, 2)
        XCTAssertTrue(projection.isFiltered)
        XCTAssertFalse(projection.isCopyable)
    }

    func testSuggestedExportFileNameFormatsTimestampDeterministically() throws {
        var components = DateComponents()
        components.calendar = Calendar(identifier: .gregorian)
        components.timeZone = TimeZone(secondsFromGMT: 0)
        components.year = 2_026
        components.month = 4
        components.day = 9
        components.hour = 15
        components.minute = 7
        components.second = 5
        let date = try XCTUnwrap(components.date)
        let utc = try XCTUnwrap(TimeZone(secondsFromGMT: 0))

        XCTAssertEqual(
            DiagnosticLogExporter.suggestedFileName(date: date, timeZone: utc),
            "DevType-Diagnostics-2026-04-09-150705.txt"
        )
    }

    func testExportWritesFilteredProjectionExactUTF8Bytes() throws {
        let report = "Header\nAlpha permission denied\nbeta ready\nÁLPHA retry"
        let projection = DiagnosticReportProjection.make(report: report, query: "alpha")
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let destination = tempDir.appendingPathComponent("filtered.txt")
        let bytesWritten = try DiagnosticLogExporter.write(projection: projection, to: destination)

        let content = try String(contentsOf: destination, encoding: .utf8)
        XCTAssertEqual(content, "Alpha permission denied\nÁLPHA retry")
        XCTAssertEqual(bytesWritten, Data(content.utf8).count)
    }

    func testExportWritesUnfilteredProjectionByteForByte() throws {
        let report = "Header\nline with trailing spaces   \n\nfinal\n"
        let projection = DiagnosticReportProjection.make(report: report, query: "")
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let destination = tempDir.appendingPathComponent("full.txt")
        try DiagnosticLogExporter.write(projection: projection, to: destination)

        XCTAssertEqual(try String(contentsOf: destination, encoding: .utf8), report)
    }

    func testExportRejectsEmptyProjectionWithoutWriting() {
        let projection = DiagnosticReportProjection.make(report: "Tap active", query: "missing")
        let destination = FileManager.default.temporaryDirectory
            .appendingPathComponent("should-not-write-\(UUID().uuidString).txt")
        var didInvokeWriter = false

        XCTAssertThrowsError(
            try DiagnosticLogExporter.write(projection: projection, to: destination) { _, _ in
                didInvokeWriter = true
            }
        ) { error in
            XCTAssertEqual(error as? DiagnosticLogExportError, .emptyReport)
        }
        XCTAssertFalse(didInvokeWriter)
    }

    func testExportPropagatesWriterErrors() {
        enum SampleWriteError: Error, Equatable {
            case diskFull
        }
        let projection = DiagnosticReportProjection.make(report: "Tap active", query: "")
        let destination = FileManager.default.temporaryDirectory
            .appendingPathComponent("error-\(UUID().uuidString).txt")

        XCTAssertThrowsError(
            try DiagnosticLogExporter.write(projection: projection, to: destination) { _, _ in
                throw SampleWriteError.diskFull
            }
        ) { error in
            XCTAssertEqual(error as? SampleWriteError, .diskFull)
        }
    }

    @MainActor
    func testReportIssueOpensPreFilledBugReportURL() throws {
        _ = NSApplication.shared
        let controller = PermissionDiagnosticsController()
        _ = controller.view

        var openedURLs: [URL] = []
        controller.openURL = { openedURLs.append($0) }
        controller.reportIssue()

        XCTAssertEqual(openedURLs.count, 1)
        let components = try XCTUnwrap(
            URLComponents(url: try XCTUnwrap(openedURLs.first), resolvingAgainstBaseURL: false)
        )
        XCTAssertEqual(components.host, "github.com")
        XCTAssertTrue(components.path.hasSuffix("/issues/new"))
        let query = Dictionary(
            uniqueKeysWithValues: (components.queryItems ?? []).map { ($0.name, $0.value ?? "") }
        )
        XCTAssertEqual(query["template"], "bug_report.yml")
        XCTAssertEqual(query["macos_version"], SupportLinks.macOSDropdownValue())
        XCTAssertFalse((query["additional_context"] ?? "").isEmpty)
    }
}
