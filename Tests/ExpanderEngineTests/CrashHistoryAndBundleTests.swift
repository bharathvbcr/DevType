import Foundation
import XCTest
@testable import ExpanderEngine

final class CrashHistoryAndBundleTests: XCTestCase {
    private var root: URL!
    private var support: URL!
    private var reports: URL!

    override func setUpWithError() throws {
        let fileManager = FileManager.default
        root = fileManager.temporaryDirectory
            .appendingPathComponent("crash-history-tests-\(UUID().uuidString)", isDirectory: true)
        support = root.appendingPathComponent("support", isDirectory: true)
        reports = root.appendingPathComponent("reports", isDirectory: true)
        try fileManager.createDirectory(at: support, withIntermediateDirectories: true)
        try fileManager.createDirectory(at: reports, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let root {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
            if let support {
                try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: support.path)
            }
            try? FileManager.default.removeItem(at: root)
        }
    }

    func testCrashPersistsAcrossCleanQuitAndRelaunch() throws {
        let sentinelURL = support.appendingPathComponent(UncleanExitSentinel.sentinelFileName)
        try Data("prior-run".utf8).write(to: sentinelURL)
        try writeIPS(
            named: "DevType-2026-10-11-120000.ips",
            version: "1.4.0",
            exception: "EXC_BREAKPOINT",
            queue: "com.devtype.selection-read"
        )

        let storeURL = support.appendingPathComponent(CrashHistoryStore.fileName)
        let store = CrashHistoryStore(fileURL: storeURL)

        let crashLaunch = UncleanExitSentinel.noteLaunch(
            supportDirectory: support,
            diagnosticReportsDirectory: reports,
            crashHistoryStore: store
        )
        XCTAssertTrue(crashLaunch.previousRunUnclean)
        let recorded = try XCTUnwrap(crashLaunch.incident)
        XCTAssertEqual(recorded.appVersion, "1.4.0")
        XCTAssertEqual(recorded.exceptionType, "EXC_BREAKPOINT")
        XCTAssertEqual(recorded.faultingQueue, "com.devtype.selection-read")
        XCTAssertEqual(recorded.ipsFilename, "DevType-2026-10-11-120000.ips")
        XCTAssertEqual(try posixMode(storeURL), 0o600)

        // Simulate a clean quit followed by a clean relaunch.
        XCTAssertTrue(UncleanExitSentinel.noteCleanTermination(supportDirectory: support))
        let cleanRelaunch = UncleanExitSentinel.noteLaunch(
            supportDirectory: support,
            diagnosticReportsDirectory: reports,
            crashHistoryStore: store
        )
        XCTAssertFalse(cleanRelaunch.previousRunUnclean)
        XCTAssertNil(cleanRelaunch.incident)

        // Fresh store instance reading from disk still sees the persisted crash record.
        let reloadedStore = CrashHistoryStore(fileURL: storeURL)
        let records = reloadedStore.records()
        XCTAssertEqual(records.count, 1)
        XCTAssertEqual(records.first?.id, recorded.id)
        XCTAssertEqual(records.first?.exceptionType, "EXC_BREAKPOINT")
    }

    func testRetentionLimitsPruneExcessAndExpiredRecords() throws {
        let referenceNow = Date(timeIntervalSince1970: 1_800_000_000)
        let storeURL = support.appendingPathComponent("retention.json")
        let store = CrashHistoryStore(
            fileURL: storeURL,
            maxRecords: 3,
            maxAge: 7 * 24 * 60 * 60,
            now: { referenceNow }
        )

        let expired = CrashIncidentRecord(
            detectedAt: referenceNow.addingTimeInterval(-10 * 24 * 60 * 60),
            appVersion: "1.0.0",
            exceptionType: "EXC_OLD"
        )
        XCTAssertTrue(store.record(expired))
        XCTAssertTrue(store.records().isEmpty)

        for step in 1...5 {
            let incident = CrashIncidentRecord(
                detectedAt: referenceNow.addingTimeInterval(-TimeInterval(6 - step) * 3_600),
                appVersion: "1.0.\(step)",
                exceptionType: "EXC_STEP_\(step)"
            )
            XCTAssertTrue(store.record(incident))
        }

        let retained = store.records()
        XCTAssertEqual(retained.count, 3)
        XCTAssertEqual(retained.map(\.appVersion), ["1.0.5", "1.0.4", "1.0.3"])
        XCTAssertEqual(try posixMode(storeURL), 0o600)
    }

    func testCorruptUnwritableAndSymlinkStoreFailGracefully() throws {
        let storeURL = support.appendingPathComponent("corrupt.json")
        try Data("not-valid-json{{{".utf8).write(to: storeURL)

        let store = CrashHistoryStore(fileURL: storeURL)
        XCTAssertTrue(store.records().isEmpty)

        let fresh = CrashIncidentRecord(appVersion: "1.5.0", exceptionType: "EXC_BAD_ACCESS")
        XCTAssertTrue(store.record(fresh))
        XCTAssertEqual(store.records().count, 1)

        // Symlink store path must be refused for both read and write.
        let target = root.appendingPathComponent("outside.json")
        try Data("{}".utf8).write(to: target)
        let symlinkURL = support.appendingPathComponent("symlink-history.json")
        try FileManager.default.createSymbolicLink(at: symlinkURL, withDestinationURL: target)
        let symlinkStore = CrashHistoryStore(fileURL: symlinkURL)
        XCTAssertTrue(symlinkStore.records().isEmpty)
        XCTAssertFalse(symlinkStore.record(fresh))

        // Unwritable parent (regular file blocking directory) must fail gracefully.
        let blocker = root.appendingPathComponent("not-a-dir")
        try Data("x".utf8).write(to: blocker)
        let blockedStore = CrashHistoryStore(fileURL: blocker.appendingPathComponent("history.json"))
        XCTAssertFalse(blockedStore.record(fresh))
        XCTAssertTrue(blockedStore.records().isEmpty)
    }

    func testCrashIncidentSanitizesHostileFieldsOnDecode() throws {
        let hostileJSON = """
        {
          "schemaVersion": 1,
          "records": [
            {
              "id": "11111111-2222-3333-4444-555555555555",
              "detectedAt": "2026-10-11T12:00:00Z",
              "appVersion": "/Users/secret/version",
              "macOSVersion": "macOS 15\\n/Users/secret",
              "ipsFilename": "../etc/passwd",
              "exceptionType": "EXC_BREAKPOINT/../bad",
              "faultingQueue": "com.devtype.valid-queue",
              "summaryLines": ["unclean: yes", "/Users/secret/path", "queue: com.devtype.valid-queue"]
            }
          ]
        }
        """
        let storeURL = support.appendingPathComponent("hostile.json")
        try Data(hostileJSON.utf8).write(to: storeURL)

        let store = CrashHistoryStore(
            fileURL: storeURL,
            now: { Date(timeIntervalSince1970: 1_791_720_000) }
        )
        let records = store.records()
        XCTAssertEqual(records.count, 1)
        let record = try XCTUnwrap(records.first)
        XCTAssertNil(record.appVersion)
        XCTAssertEqual(record.macOSVersion, "unknown")
        XCTAssertNil(record.ipsFilename)
        XCTAssertNil(record.exceptionType)
        XCTAssertEqual(record.faultingQueue, "com.devtype.valid-queue")
        XCTAssertEqual(record.summaryLines, ["unclean: yes", "queue: com.devtype.valid-queue"])
    }

    func testZipBundleRoundTripsAndRespectsSectionToggles() throws {
        let ipsName = "DevType-2026-10-11-120000.ips"
        try writeIPS(
            named: ipsName,
            version: "1.4.0",
            exception: "EXC_BREAKPOINT",
            queue: "com.devtype.main"
        )
        let incident = CrashIncidentRecord(
            detectedAt: Date(timeIntervalSince1970: 1_791_720_000),
            appVersion: "1.4.0",
            macOSVersion: "Version 15.0",
            ipsFilename: ipsName,
            exceptionType: "EXC_BREAKPOINT",
            faultingQueue: "com.devtype.main",
            summaryLines: ["unclean: yes", "ips: \(ipsName)"]
        )

        // All sections enabled.
        let fullArchive = try CrashBundleExporter.buildZipArchive(
            for: incident,
            options: CrashBundleOptions(includeIdentity: true, includeRecentLogs: true, includeIPSFile: true),
            context: sampleReportContext(),
            logLines: ["2026-10-11T12:00:00Z [app] error sample-log-line"],
            diagnosticReportsDirectory: reports
        )
        XCTAssertTrue(fullArchive.ipsIncluded)

        let budget = SnippetImporter.ResourceBudget(limits: .production)
        let fullEntries = try InMemoryZipReader.readEntries(
            from: fullArchive.data,
            sourcePath: "bundle.zip",
            budget: budget
        )
        let fullNames = Set(fullEntries.map { URL(fileURLWithPath: $0.name).lastPathComponent })
        XCTAssertEqual(fullNames, ["crash-summary.json", "crash-summary.txt", "diagnostic-report.txt", ipsName])

        let fullDiag = try XCTUnwrap(
            fullEntries.first { $0.name.hasSuffix("diagnostic-report.txt") }
                .flatMap { String(data: $0.data, encoding: .utf8) }
        )
        XCTAssertTrue(fullDiag.contains("-- Identity --"))
        XCTAssertTrue(fullDiag.contains("sample-log-line"))

        // Exclude identity and .ips file; keep recent logs.
        let logsOnlyArchive = try CrashBundleExporter.buildZipArchive(
            for: incident,
            options: CrashBundleOptions(includeIdentity: false, includeRecentLogs: true, includeIPSFile: false),
            context: sampleReportContext(),
            logLines: ["2026-10-11T12:00:00Z [app] error sample-log-line"],
            diagnosticReportsDirectory: reports
        )
        XCTAssertFalse(logsOnlyArchive.ipsIncluded)
        let logsOnlyEntries = try InMemoryZipReader.readEntries(
            from: logsOnlyArchive.data,
            sourcePath: "logs-only.zip",
            budget: SnippetImporter.ResourceBudget(limits: .production)
        )
        let logsOnlyNames = Set(logsOnlyEntries.map { URL(fileURLWithPath: $0.name).lastPathComponent })
        XCTAssertEqual(logsOnlyNames, ["crash-summary.json", "crash-summary.txt", "diagnostic-report.txt"])
        let logsOnlyDiag = try XCTUnwrap(
            logsOnlyEntries.first { $0.name.hasSuffix("diagnostic-report.txt") }
                .flatMap { String(data: $0.data, encoding: .utf8) }
        )
        XCTAssertFalse(logsOnlyDiag.contains("-- Identity --"))
        XCTAssertFalse(logsOnlyDiag.contains("App path:"))
        XCTAssertTrue(logsOnlyDiag.contains("sample-log-line"))

        // Exclude all optional sections: only summary files remain.
        let minimalArchive = try CrashBundleExporter.buildZipArchive(
            for: incident,
            options: CrashBundleOptions(includeIdentity: false, includeRecentLogs: false, includeIPSFile: false),
            context: sampleReportContext(),
            logLines: ["2026-10-11T12:00:00Z [app] error sample-log-line"],
            diagnosticReportsDirectory: reports
        )
        let minimalEntries = try InMemoryZipReader.readEntries(
            from: minimalArchive.data,
            sourcePath: "minimal.zip",
            budget: SnippetImporter.ResourceBudget(limits: .production)
        )
        let minimalNames = Set(minimalEntries.map { URL(fileURLWithPath: $0.name).lastPathComponent })
        XCTAssertEqual(minimalNames, ["crash-summary.json", "crash-summary.txt"])
    }

    func testZipBundleRejectsSymlinkAndOversizedIPSReports() throws {
        // Symlinked .ips must never be bundled.
        let outsideTarget = root.appendingPathComponent("secret.ips")
        try Data(ipsJSON(version: "1.4.0", exception: "EXC_BREAKPOINT", queue: "com.devtype.secret").utf8)
            .write(to: outsideTarget)
        let symlinkName = "DevType-symlink.ips"
        try FileManager.default.createSymbolicLink(
            at: reports.appendingPathComponent(symlinkName),
            withDestinationURL: outsideTarget
        )
        let symlinkIncident = CrashIncidentRecord(ipsFilename: symlinkName)
        let symlinkArchive = try CrashBundleExporter.buildZipArchive(
            for: symlinkIncident,
            options: CrashBundleOptions(includeIdentity: false, includeRecentLogs: false, includeIPSFile: true),
            context: sampleReportContext(),
            logLines: [],
            diagnosticReportsDirectory: reports
        )
        XCTAssertFalse(symlinkArchive.ipsIncluded)

        // Oversized .ips (> 1 MiB) must never be bundled.
        let hugeName = "DevType-huge.ips"
        var hugePayload = Data(ipsJSON(version: "1.4.0", exception: "EXC_CRASH", queue: "com.devtype.big").utf8)
        hugePayload.append(Data(repeating: 0x20, count: UncleanExitSentinel.maximumCrashReportBytes))
        try hugePayload.write(to: reports.appendingPathComponent(hugeName))
        let hugeIncident = CrashIncidentRecord(ipsFilename: hugeName)
        let hugeArchive = try CrashBundleExporter.buildZipArchive(
            for: hugeIncident,
            options: CrashBundleOptions(includeIdentity: false, includeRecentLogs: false, includeIPSFile: true),
            context: sampleReportContext(),
            logLines: [],
            diagnosticReportsDirectory: reports
        )
        XCTAssertFalse(hugeArchive.ipsIncluded)
    }

    func testExportBundleAsyncWritesOwnerOnlyZipOffMainThread() throws {
        let destination = root.appendingPathComponent("exported-bundle.zip")
        let incident = CrashIncidentRecord(appVersion: "1.4.0", exceptionType: "EXC_BREAKPOINT")
        let expectation = expectation(description: "async crash bundle export")

        var exportResult: Result<CrashBundleExportResult, Error>?
        CrashBundleExporter.exportBundleAsync(
            incident: incident,
            options: CrashBundleOptions(includeIdentity: false, includeRecentLogs: false, includeIPSFile: false),
            diagnosticReportsDirectory: reports,
            to: destination
        ) { result in
            XCTAssertTrue(Thread.isMainThread)
            exportResult = result
            expectation.fulfill()
        }

        wait(for: [expectation], timeout: 5.0)

        let exported = try XCTUnwrap(exportResult).get()
        XCTAssertEqual(exported.destinationURL, destination)
        XCTAssertEqual(try posixMode(destination), 0o600)
        let data = try Data(contentsOf: destination)
        let entries = try InMemoryZipReader.readEntries(
            from: data,
            sourcePath: destination.path,
            budget: SnippetImporter.ResourceBudget(limits: .production)
        )
        XCTAssertFalse(entries.isEmpty)
    }

    func testGitHubIssueURLUsesUpdateCheckerRepositoryAndSanitizedMetadata() throws {
        let incident = CrashIncidentRecord(
            detectedAt: Date(timeIntervalSince1970: 1_791_720_000),
            appVersion: "1.4.0",
            macOSVersion: "Version 15.0",
            ipsFilename: "DevType-2026-10-11-120000.ips",
            exceptionType: "EXC_BREAKPOINT",
            faultingQueue: "com.devtype.selection-read"
        )
        let url = CrashBundleExporter.gitHubIssueURL(
            for: incident,
            bundleFileName: "DevType-Crash-2026-10-11-120000.zip"
        )
        let components = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
        XCTAssertEqual(components.scheme, "https")
        XCTAssertEqual(components.host, "github.com")
        XCTAssertEqual(
            components.path,
            "/\(UpdateChecker.repositoryOwner)/\(UpdateChecker.repositoryName)/issues/new"
        )
        let queryItems = Dictionary(
            uniqueKeysWithValues: (components.queryItems ?? []).map { ($0.name, $0.value ?? "") }
        )
        XCTAssertEqual(queryItems["labels"], "bug")
        XCTAssertTrue(queryItems["title"]?.contains("EXC_BREAKPOINT") == true)
        XCTAssertTrue(queryItems["body"]?.contains("DevType-Crash-2026-10-11-120000.zip") == true)
        XCTAssertTrue(queryItems["body"]?.contains("com.devtype.selection-read") == true)
    }

    // MARK: - Helpers

    private func writeIPS(
        named name: String,
        version: String,
        exception: String,
        queue: String
    ) throws {
        let url = reports.appendingPathComponent(name)
        try Data(ipsJSON(version: version, exception: exception, queue: queue).utf8)
            .write(to: url, options: .atomic)
    }

    private func ipsJSON(version: String, exception: String, queue: String) -> String {
        """
        {
          "app_name": "DevType",
          "bundleID": "com.devtype.app",
          "app_version": "\(version)",
          "procName": "DevType",
          "exception": { "type": "\(exception)" },
          "faultingThread": 0,
          "threads": [{ "triggered": true, "queue": "\(queue)" }]
        }
        """
    }

    private func posixMode(_ url: URL) throws -> Int {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        let mode = try XCTUnwrap(attributes[.posixPermissions] as? NSNumber)
        return mode.intValue & 0o777
    }

    private func sampleReportContext() -> DiagnosticReport.Context {
        let gate = DiagnosticReport.ExpandGateSnapshot(
            canUseAX: true,
            axTrusted: true,
            focusedAvailable: true,
            isSecureField: false,
            hasIMEMarkedText: false,
            shouldBlockExpand: false,
            blockReason: "ok"
        )
        return DiagnosticReport.Context(
            bundleID: "com.devtype.app",
            appPath: "/Applications/DevType.app",
            executablePath: "/Applications/DevType.app/Contents/MacOS/DevType",
            cdHash: "abcdef123456",
            designatedRequirement: nil,
            snapshot: PermissionSnapshot(canListenTap: true, canUseAX: true, canPostEvents: true),
            tapRunning: true,
            engineEnabled: true,
            secureInputActive: false,
            displayStatus: "Status: Active",
            lastInjectOutcome: nil,
            frontmostAppName: nil,
            frontmostBundleID: nil,
            frontmostPID: nil,
            mutedApps: [],
            expandGate: gate,
            siblingPaths: [],
            macOSVersion: "Version 15.0",
            appVersion: "1.4.0",
            uncleanExitLines: ["unclean: yes"]
        )
    }
}
