import Darwin
import Foundation
import XCTest
@testable import ExpanderEngine

final class UncleanExitSentinelTests: XCTestCase {
    private var root: URL!
    private var support: URL!
    private var reports: URL!

    override func setUpWithError() throws {
        let fileManager = FileManager.default
        root = fileManager.temporaryDirectory
            .appendingPathComponent("unclean-exit-\(UUID().uuidString)", isDirectory: true)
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
            if let reports {
                try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: reports.path)
            }
            try? FileManager.default.removeItem(at: root)
        }
    }

    func testCleanLaunchWritesSentinelWithoutRecordingUnclean() throws {
        let result = launch()

        XCTAssertFalse(result.previousRunUnclean)
        XCTAssertNil(result.attachment)
        XCTAssertTrue(result.sentinelWritten)
        XCTAssertEqual(UncleanExitSentinel.diagnosticLines(for: result), [])
        XCTAssertEqual(try posixMode(sentinelURL), 0o600)
        let sentinelData = try Data(contentsOf: sentinelURL)
        let sentinelPayload = try XCTUnwrap(UncleanExitSentinel.decodeSentinelPayload(from: sentinelData))
        XCTAssertEqual(sentinelPayload.pid, getpid())
        XCTAssertEqual(sentinelPayload.launchedAt.timeIntervalSinceNow, 0, accuracy: 10)
        let rawSentinel = try String(contentsOf: sentinelURL, encoding: .utf8)
        XCTAssertFalse(rawSentinel.contains("/"))

        let report = DiagnosticReport.formatFullReport(
            context: reportContext(uncleanExitLines: UncleanExitSentinel.diagnosticLines(for: result)),
            logLines: []
        )
        XCTAssertFalse(report.contains("unclean: yes"))
        XCTAssertFalse(report.contains("-- Previous exit --"))
    }

    func testSentinelPresentRecordsUncleanAndRearms() throws {
        try Data("stale-sentinel".utf8).write(to: sentinelURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: sentinelURL.path)

        let result = launch()

        XCTAssertTrue(result.previousRunUnclean)
        XCTAssertNil(result.attachment)
        XCTAssertTrue(result.sentinelWritten)
        XCTAssertTrue(FileManager.default.fileExists(atPath: sentinelURL.path))
        XCTAssertEqual(try posixMode(sentinelURL), 0o600)
        XCTAssertEqual(UncleanExitSentinel.diagnosticLines(for: result), ["unclean: yes"])
        let report = DiagnosticReport.formatFullReport(
            context: reportContext(uncleanExitLines: UncleanExitSentinel.diagnosticLines(for: result)),
            logLines: []
        )
        XCTAssertTrue(report.contains("-- Previous exit --"))
        XCTAssertTrue(report.contains("unclean: yes"))
    }

    func testCleanTerminationRemovesSentinelSoNextLaunchIsClean() throws {
        let armed = launch()
        XCTAssertTrue(armed.sentinelWritten)
        XCTAssertTrue(FileManager.default.fileExists(atPath: sentinelURL.path))

        XCTAssertTrue(UncleanExitSentinel.noteCleanTermination(supportDirectory: support))
        XCTAssertFalse(FileManager.default.fileExists(atPath: sentinelURL.path))

        let next = launch()
        XCTAssertFalse(next.previousRunUnclean)
        XCTAssertTrue(next.sentinelWritten)
        XCTAssertEqual(UncleanExitSentinel.diagnosticLines(for: next), [])
    }

    func testDiagnosticSectionIncludesMatchingIpsFactsWithoutPaths() throws {
        try Data("previous".utf8).write(to: sentinelURL)
        let procPath = "/Users/person/Applications/DevType.app/Contents/MacOS/DevType"
        let basename = "DevType-2026-10-11-120000.ips"
        let header = #"""
        {"app_name":"DevType","bundleID":"com.devtype.app","note":"brace } { still string","app_version":"1.2.1"}
        """#
        let body = """
        {
          "procName" : "DevType",
          "procPath" : "\(procPath)",
          "exception" : { "type" : "EXC_BREAKPOINT", "signal" : "SIGTRAP" },
          "faultingThread" : 0,
          "threads" : [
            { "triggered" : true, "queue" : "com.devtype.selection-read" }
          ]
        }
        """
        try writeReport(named: basename, created: date(10), contents: header + "\n" + body)

        let result = launch()
        let lines = UncleanExitSentinel.diagnosticLines(for: result)
        let report = DiagnosticReport.formatFullReport(
            context: reportContext(uncleanExitLines: lines),
            logLines: []
        )
        let section = try previousExitSection(in: report)

        XCTAssertTrue(result.previousRunUnclean)
        XCTAssertEqual(lines, [
            "unclean: yes",
            "ips: \(basename)",
            "version: 1.2.1",
            "exception: EXC_BREAKPOINT",
            "queue: com.devtype.selection-read",
        ])
        for line in lines {
            XCTAssertTrue(section.contains(line), section)
            XCTAssertFalse(line.contains("/"), line)
        }
        XCTAssertFalse(section.contains("/Users/"))
        XCTAssertFalse(section.contains(procPath))
        XCTAssertFalse(section.contains("/Applications"))
    }

    func testPathLikeCrashFactsAreOmitted() throws {
        try Data("previous".utf8).write(to: sentinelURL)
        let json = """
        {
          "app_name": "DevType",
          "app_version": "/Users/person/secret-version",
          "exception": { "type": "EXC_BREAKPOINT" },
          "faultingThread": 0,
          "threads": [{ "triggered": true, "queue": "/Users/person/queue" }]
        }
        """
        try writeReport(named: "DevType-path-facts.ips", created: date(3), contents: json)

        let lines = UncleanExitSentinel.diagnosticLines(for: launch())
        XCTAssertEqual(lines, [
            "unclean: yes",
            "ips: DevType-path-facts.ips",
            "exception: EXC_BREAKPOINT",
        ])
        XCTAssertFalse(lines.joined(separator: "\n").contains("/Users/"))
        XCTAssertFalse(lines.joined(separator: "\n").contains("/"))
    }

    func testOversizedReportDoesNotAttachOrThrow() throws {
        try Data("previous".utf8).write(to: sentinelURL)
        var payload = Data(#"{"app_name":"DevType","exception":{"type":"EXC_BREAKPOINT"},"threads":[{"queue":"com.devtype.oversized-marker"}]}"#.utf8)
        payload.append(Data(repeating: 0x20, count: UncleanExitSentinel.maximumCrashReportBytes))
        XCTAssertGreaterThan(payload.count, UncleanExitSentinel.maximumCrashReportBytes)
        let huge = reports.appendingPathComponent("DevType-huge.ips")
        try payload.write(to: huge)
        try setCreated(date(50), at: huge)
        try writeReport(
            named: "DevType-older-than-huge.ips",
            created: date(1),
            contents: matchJSON(version: "1.0.0", exception: "EXC_BAD_ACCESS", queue: "com.devtype.kept-older")
        )

        let result = launch()
        let lines = UncleanExitSentinel.diagnosticLines(for: result)
        XCTAssertTrue(result.previousRunUnclean)
        XCTAssertEqual(lines, [
            "unclean: yes",
            "ips: DevType-older-than-huge.ips",
            "version: 1.0.0",
            "exception: EXC_BAD_ACCESS",
            "queue: com.devtype.kept-older",
        ])
        XCTAssertFalse(lines.joined(separator: "\n").contains("oversized-marker"))
    }

    func testMissingKeysOmitFieldsWithoutBorrowingAnOlderMatch() throws {
        try Data("previous".utf8).write(to: sentinelURL)
        try writeReport(
            named: "DevType-complete-older.ips",
            created: date(1),
            contents: matchJSON(version: "9.9.9", exception: "EXC_BAD_ACCESS", queue: "com.devtype.older-complete")
        )
        try writeReport(
            named: "DevType-missing-keys.ips",
            created: date(2),
            contents: #"{"app_name":"DevType","procName":"DevType"}"#
        )

        let lines = UncleanExitSentinel.diagnosticLines(for: launch())
        XCTAssertEqual(lines, [
            "unclean: yes",
            "ips: DevType-missing-keys.ips",
        ])
        let rendered = lines.joined(separator: "\n")
        XCTAssertFalse(rendered.contains("version:"))
        XCTAssertFalse(rendered.contains("exception:"))
        XCTAssertFalse(rendered.contains("queue:"))
        XCTAssertFalse(rendered.contains("9.9.9"))
        XCTAssertFalse(rendered.contains("EXC_BAD_ACCESS"))
        XCTAssertFalse(rendered.contains("com.devtype.older-complete"))
    }

    func testSymlinkReportIsNotFollowed() throws {
        try Data("previous".utf8).write(to: sentinelURL)
        let marker = "com.devtype.symlink-should-not-leak"
        let secret = "/Users/unclean-exit-sentinel-secret"
        let target = root.appendingPathComponent("outside-target.json")
        try Data(matchJSON(version: "8.8.8", exception: "EXC_BREAKPOINT", queue: marker).utf8).write(to: target)
        let link = reports.appendingPathComponent("DevType-link.ips")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        let leaked = try String(contentsOf: target, encoding: .utf8)
        XCTAssertTrue(leaked.contains(marker))
        XCTAssertFalse(leaked.contains(secret))
        try Data((leaked + "\n" + secret).utf8).write(to: target)

        let lines = UncleanExitSentinel.diagnosticLines(for: launch())
        let rendered = lines.joined(separator: "\n")
        XCTAssertEqual(lines, ["unclean: yes"])
        XCTAssertFalse(rendered.contains(marker))
        XCTAssertFalse(rendered.contains(secret))
        XCTAssertFalse(rendered.contains("/Users/"))
        XCTAssertFalse(rendered.contains(target.path))
    }

    func testUnreadableReportIsSkipped() throws {
        guard geteuid() != 0 else {
            XCTFail("unreadable-file case cannot be proven when the test process is root")
            return
        }
        try Data("previous".utf8).write(to: sentinelURL)
        let marker = "com.devtype.unreadable-marker"
        let url = try writeReport(
            named: "DevType-unreadable.ips",
            created: date(4),
            contents: matchJSON(version: "7.7.7", exception: "EXC_BREAKPOINT", queue: marker)
        )
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: url.path)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        }

        let lines = UncleanExitSentinel.diagnosticLines(for: launch())
        XCTAssertEqual(lines, ["unclean: yes"])
        XCTAssertFalse(lines.joined(separator: "\n").contains(marker))
        XCTAssertFalse(lines.joined(separator: "\n").contains("7.7.7"))
    }

    func testNewerNonMatchDoesNotHideOlderMatch() throws {
        try Data("previous".utf8).write(to: sentinelURL)
        try writeReport(
            named: "DevType-older.ips",
            created: date(1),
            contents: matchJSON(version: "1.2.1", exception: "EXC_BREAKPOINT", queue: "com.devtype.selection-read")
        )
        try writeReport(
            named: "Safari-newer.ips",
            created: date(3),
            contents: matchJSON(
                version: "17.0",
                exception: "EXC_BAD_ACCESS",
                queue: "com.apple.safari-hide",
                appName: "Safari",
                bundleID: "com.apple.Safari"
            )
        )
        try writeReport(
            named: "DevType-spoof.ips",
            created: date(4),
            contents: matchJSON(
                version: "99.0",
                exception: "EXC_CRASH",
                queue: "com.apple.spoof-hide",
                appName: "Safari",
                bundleID: "com.apple.Safari"
            )
        )

        let lines = UncleanExitSentinel.diagnosticLines(for: launch())
        XCTAssertEqual(lines, [
            "unclean: yes",
            "ips: DevType-older.ips",
            "version: 1.2.1",
            "exception: EXC_BREAKPOINT",
            "queue: com.devtype.selection-read",
        ])
        let rendered = lines.joined(separator: "\n")
        XCTAssertFalse(rendered.contains("EXC_BAD_ACCESS"))
        XCTAssertFalse(rendered.contains("EXC_CRASH"))
        XCTAssertFalse(rendered.contains("safari-hide"))
        XCTAssertFalse(rendered.contains("spoof-hide"))
        XCTAssertFalse(rendered.contains("99.0"))
    }

    func testNewerMatchWinsOverOlderMatch() throws {
        try Data("previous".utf8).write(to: sentinelURL)
        try writeReport(
            named: "DevType-older.ips",
            created: date(1),
            contents: matchJSON(version: "1.0.0", exception: "EXC_BAD_ACCESS", queue: "com.devtype.older")
        )
        try writeReport(
            named: "DevType-newer.ips",
            created: date(2),
            contents: matchJSON(version: "1.2.1", exception: "EXC_BREAKPOINT", queue: "com.devtype.selection-read")
        )

        let lines = UncleanExitSentinel.diagnosticLines(for: launch())
        XCTAssertEqual(lines, [
            "unclean: yes",
            "ips: DevType-newer.ips",
            "version: 1.2.1",
            "exception: EXC_BREAKPOINT",
            "queue: com.devtype.selection-read",
        ])
        let rendered = lines.joined(separator: "\n")
        XCTAssertFalse(rendered.contains("DevType-older.ips"))
        XCTAssertFalse(rendered.contains("1.0.0"))
        XCTAssertFalse(rendered.contains("EXC_BAD_ACCESS"))
        XCTAssertFalse(rendered.contains("com.devtype.older"))
    }

    func testSentinelWriteFailureDoesNotThrow() {
        let blocker = root.appendingPathComponent("not-a-directory")
        try? Data("x".utf8).write(to: blocker)

        let result = UncleanExitSentinel.noteLaunch(
            supportDirectory: blocker,
            diagnosticReportsDirectory: reports
        )

        XCTAssertFalse(result.previousRunUnclean)
        XCTAssertFalse(result.sentinelWritten)
        XCTAssertNil(result.attachment)
    }

    func testClearFailureStaysVisibleAndNextLaunchStillRecordsUnclean() throws {
        XCTAssertTrue(launch().sentinelWritten)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: support.path)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: support.path)
        }

        XCTAssertFalse(UncleanExitSentinel.noteCleanTermination(supportDirectory: support))
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: support.path)
        XCTAssertTrue(FileManager.default.fileExists(atPath: sentinelURL.path))

        let next = launch()
        XCTAssertTrue(next.previousRunUnclean)
        XCTAssertEqual(UncleanExitSentinel.diagnosticLines(for: next), ["unclean: yes"])
    }

    func testRejectsCrashReportWithMismatchedPIDAndAcceptsMatchingPID() throws {
        let launchTime = Date().addingTimeInterval(-60)
        let first = UncleanExitSentinel.noteLaunch(
            supportDirectory: support,
            diagnosticReportsDirectory: reports,
            currentPID: 42_420,
            now: launchTime
        )
        XCTAssertTrue(first.sentinelWritten)

        try writeReport(
            named: "DevType-wrong-pid.ips",
            created: launchTime.addingTimeInterval(1),
            modified: launchTime.addingTimeInterval(1),
            contents: matchJSON(
                version: "1.4.0",
                exception: "EXC_BAD_ACCESS",
                queue: "com.devtype.wrong-pid",
                pid: 99_999
            )
        )

        let second = UncleanExitSentinel.noteLaunch(
            supportDirectory: support,
            diagnosticReportsDirectory: reports,
            currentPID: 42_421,
            now: launchTime.addingTimeInterval(2)
        )
        XCTAssertTrue(second.previousRunUnclean)
        XCTAssertNil(second.attachment)
        XCTAssertNil(second.incident?.ipsFilename)

        try writeReport(
            named: "DevType-matching-pid.ips",
            created: launchTime.addingTimeInterval(3),
            modified: launchTime.addingTimeInterval(3),
            contents: matchJSON(
                version: "1.4.0",
                exception: "EXC_BREAKPOINT",
                queue: "com.devtype.matching-pid",
                pid: 42_421
            )
        )

        let third = UncleanExitSentinel.noteLaunch(
            supportDirectory: support,
            diagnosticReportsDirectory: reports,
            currentPID: 42_422,
            now: launchTime.addingTimeInterval(4)
        )
        XCTAssertTrue(third.previousRunUnclean)
        XCTAssertEqual(third.attachment?.basename, "DevType-matching-pid.ips")
        XCTAssertEqual(third.attachment?.pid, 42_421)
        XCTAssertEqual(third.incident?.ipsFilename, "DevType-matching-pid.ips")
    }

    func testRejectsCrashReportEarlierThanSentinelLaunchedAt() throws {
        let launchTime = Date().addingTimeInterval(-60)
        let first = UncleanExitSentinel.noteLaunch(
            supportDirectory: support,
            diagnosticReportsDirectory: reports,
            currentPID: 51_000,
            now: launchTime
        )
        XCTAssertTrue(first.sentinelWritten)

        try writeReport(
            named: "DevType-stale-mtime.ips",
            created: launchTime.addingTimeInterval(-60),
            modified: launchTime.addingTimeInterval(-60),
            contents: matchJSON(
                version: "1.4.0",
                exception: "EXC_BAD_ACCESS",
                queue: "com.devtype.stale-mtime",
                pid: 51_000
            )
        )
        try writeReport(
            named: "DevType-stale-json-time.ips",
            created: launchTime.addingTimeInterval(1),
            modified: launchTime.addingTimeInterval(1),
            contents: matchJSON(
                version: "1.4.0",
                exception: "EXC_BAD_ACCESS",
                queue: "com.devtype.stale-json",
                pid: 51_000,
                timestamp: "2020-01-01T00:00:00Z"
            )
        )

        let second = UncleanExitSentinel.noteLaunch(
            supportDirectory: support,
            diagnosticReportsDirectory: reports,
            currentPID: 51_001,
            now: launchTime.addingTimeInterval(5)
        )
        XCTAssertTrue(second.previousRunUnclean)
        XCTAssertNil(second.attachment)
        XCTAssertNil(second.incident?.ipsFilename)
    }

    func testRejectsCrashReportAlreadyRecordedInCrashHistoryStore() throws {
        let launchTime = Date().addingTimeInterval(-60)
        let storeURL = support.appendingPathComponent(CrashHistoryStore.fileName)
        let store = CrashHistoryStore(fileURL: storeURL)
        let existing = CrashIncidentRecord(
            detectedAt: launchTime.addingTimeInterval(-10),
            appVersion: "1.4.0",
            ipsFilename: "DevType-already-recorded.ips",
            exceptionType: "EXC_BREAKPOINT",
            faultingQueue: "com.devtype.recorded"
        )
        XCTAssertTrue(store.record(existing))

        let first = UncleanExitSentinel.noteLaunch(
            supportDirectory: support,
            diagnosticReportsDirectory: reports,
            crashHistoryStore: store,
            currentPID: 61_000,
            now: launchTime
        )
        XCTAssertTrue(first.sentinelWritten)

        try writeReport(
            named: "DevType-already-recorded.ips",
            created: launchTime.addingTimeInterval(1),
            modified: launchTime.addingTimeInterval(1),
            contents: matchJSON(
                version: "1.4.0",
                exception: "EXC_BREAKPOINT",
                queue: "com.devtype.recorded",
                pid: 61_000
            )
        )

        let second = UncleanExitSentinel.noteLaunch(
            supportDirectory: support,
            diagnosticReportsDirectory: reports,
            crashHistoryStore: store,
            currentPID: 61_001,
            now: launchTime.addingTimeInterval(2)
        )
        XCTAssertTrue(second.previousRunUnclean)
        XCTAssertNil(second.attachment)
        XCTAssertNil(second.incident?.ipsFilename)
    }

    func testLegacyPlainTextSentinelFallsBackToModificationTimeAndUpgradesToJSON() throws {
        let sentinelTime = Date().addingTimeInterval(-120)
        try Data(UncleanExitSentinel.legacySentinelContents.utf8).write(to: sentinelURL)
        try FileManager.default.setAttributes([.modificationDate: sentinelTime], ofItemAtPath: sentinelURL.path)

        try writeReport(
            named: "DevType-before-legacy.ips",
            created: sentinelTime.addingTimeInterval(-30),
            modified: sentinelTime.addingTimeInterval(-30),
            contents: matchJSON(
                version: "1.3.0",
                exception: "EXC_BAD_ACCESS",
                queue: "com.devtype.old",
                pid: 11_111
            )
        )
        try writeReport(
            named: "DevType-after-legacy.ips",
            created: sentinelTime.addingTimeInterval(30),
            modified: sentinelTime.addingTimeInterval(30),
            contents: matchJSON(
                version: "1.4.0",
                exception: "EXC_BREAKPOINT",
                queue: "com.devtype.new",
                pid: 22_222
            )
        )

        let result = UncleanExitSentinel.noteLaunch(
            supportDirectory: support,
            diagnosticReportsDirectory: reports,
            currentPID: 33_333,
            now: Date()
        )
        XCTAssertTrue(result.previousRunUnclean)
        XCTAssertNil(result.priorSentinel?.pid)
        XCTAssertEqual(result.attachment?.basename, "DevType-after-legacy.ips")
        XCTAssertEqual(result.incident?.ipsFilename, "DevType-after-legacy.ips")

        let upgraded = try XCTUnwrap(UncleanExitSentinel.decodeSentinelPayload(from: try Data(contentsOf: sentinelURL)))
        XCTAssertEqual(upgraded.pid, 33_333)
        XCTAssertEqual(try posixMode(sentinelURL), 0o600)
    }

    func testDirectoryWatcherAttachesLateCrashReportAndClosesDescriptor() throws {
        let launchTime = Date().addingTimeInterval(-10)
        let storeURL = support.appendingPathComponent(CrashHistoryStore.fileName)
        let store = CrashHistoryStore(fileURL: storeURL)

        _ = UncleanExitSentinel.noteLaunch(
            supportDirectory: support,
            diagnosticReportsDirectory: reports,
            crashHistoryStore: store,
            currentPID: 71_000,
            now: launchTime
        )
        let relaunch = UncleanExitSentinel.noteLaunch(
            supportDirectory: support,
            diagnosticReportsDirectory: reports,
            crashHistoryStore: store,
            currentPID: 71_001,
            now: launchTime.addingTimeInterval(1)
        )
        let incident = try XCTUnwrap(relaunch.incident)
        let priorSentinel = try XCTUnwrap(relaunch.priorSentinel)
        XCTAssertNil(incident.ipsFilename)

        let matchExpectation = expectation(description: "watcher matches late .ips")
        let closeExpectation = expectation(description: "watcher closes directory fd")
        var matchedIncident: CrashIncidentRecord?

        let watcher = try XCTUnwrap(CrashReportDirectoryWatcher(
            incident: incident,
            priorSentinel: priorSentinel,
            diagnosticReportsDirectory: reports,
            crashHistoryStore: store,
            timeout: 5,
            updateGlobalState: false
        ) { updated in
            matchedIncident = updated
            matchExpectation.fulfill()
        })
        let fd = watcher.fileDescriptorForTesting
        XCTAssertGreaterThanOrEqual(fd, 0)
        XCTAssertNotEqual(fcntl(fd, F_GETFD), -1)
        watcher.setOnDescriptorClosedForTesting {
            closeExpectation.fulfill()
        }

        try writeReport(
            named: "DevType-late-match.ips",
            created: launchTime.addingTimeInterval(2),
            modified: launchTime.addingTimeInterval(2),
            contents: matchJSON(
                version: "1.5.0",
                exception: "EXC_BREAKPOINT",
                queue: "com.devtype.late-queue",
                pid: 71_000
            )
        )

        wait(for: [matchExpectation, closeExpectation], timeout: 5)
        XCTAssertEqual(matchedIncident?.id, incident.id)
        XCTAssertEqual(matchedIncident?.ipsFilename, "DevType-late-match.ips")
        XCTAssertEqual(matchedIncident?.exceptionType, "EXC_BREAKPOINT")
        XCTAssertEqual(matchedIncident?.faultingQueue, "com.devtype.late-queue")
        XCTAssertEqual(store.record(id: incident.id)?.ipsFilename, "DevType-late-match.ips")
        XCTAssertTrue(watcher.isDescriptorClosedForTesting)
        XCTAssertEqual(watcher.closeStatusForTesting, 0)
    }

    func testDirectoryWatcherClosesDescriptorOnTimeoutExpiry() throws {
        let launchTime = Date()
        let storeURL = support.appendingPathComponent(CrashHistoryStore.fileName)
        let store = CrashHistoryStore(fileURL: storeURL)
        let incident = CrashIncidentRecord(detectedAt: launchTime, ipsFilename: nil)
        XCTAssertTrue(store.record(incident))

        let timeoutExpectation = expectation(description: "watcher expires on timeout")
        let closeExpectation = expectation(description: "watcher closes fd on timeout")
        var matchedIncident: CrashIncidentRecord? = incident

        let watcher = try XCTUnwrap(CrashReportDirectoryWatcher(
            incident: incident,
            priorSentinel: UncleanExitSentinel.PreviousSentinel(pid: 81_000, launchedAt: launchTime),
            diagnosticReportsDirectory: reports,
            crashHistoryStore: store,
            timeout: 0.2,
            updateGlobalState: false
        ) { updated in
            matchedIncident = updated
            timeoutExpectation.fulfill()
        })
        XCTAssertGreaterThanOrEqual(watcher.fileDescriptorForTesting, 0)
        watcher.setOnDescriptorClosedForTesting {
            closeExpectation.fulfill()
        }

        wait(for: [timeoutExpectation, closeExpectation], timeout: 5)
        XCTAssertNil(matchedIncident)
        XCTAssertTrue(watcher.isDescriptorClosedForTesting)
        XCTAssertEqual(watcher.closeStatusForTesting, 0)
    }

    func testDirectoryWatcherSkipsMissingAndUnreadableDirectoriesGracefully() throws {
        let store = CrashHistoryStore(fileURL: support.appendingPathComponent(CrashHistoryStore.fileName))
        let incident = CrashIncidentRecord(ipsFilename: nil)
        let prior = UncleanExitSentinel.PreviousSentinel(pid: 91_000, launchedAt: Date())

        let missingDir = root.appendingPathComponent("does-not-exist", isDirectory: true)
        let missingWatcher = CrashReportDirectoryWatcher(
            incident: incident,
            priorSentinel: prior,
            diagnosticReportsDirectory: missingDir,
            crashHistoryStore: store,
            timeout: 1
        ) { _ in }
        XCTAssertNil(missingWatcher)

        if geteuid() != 0 {
            let unreadableDir = root.appendingPathComponent("unreadable-reports", isDirectory: true)
            try FileManager.default.createDirectory(at: unreadableDir, withIntermediateDirectories: true)
            try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: unreadableDir.path)
            defer {
                try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: unreadableDir.path)
            }
            let unreadableWatcher = CrashReportDirectoryWatcher(
                incident: incident,
                priorSentinel: prior,
                diagnosticReportsDirectory: unreadableDir,
                crashHistoryStore: store,
                timeout: 1
            ) { _ in }
            XCTAssertNil(unreadableWatcher)
        }
    }

    private var sentinelURL: URL {
        support.appendingPathComponent(UncleanExitSentinel.sentinelFileName)
    }

    private func launch() -> UncleanExitSentinel.LaunchResult {
        UncleanExitSentinel.noteLaunch(
            supportDirectory: support,
            diagnosticReportsDirectory: reports
        )
    }

    private func date(_ step: TimeInterval) -> Date {
        Date(timeIntervalSince1970: 1_700_000_000 + step * 86_400)
    }

    private func setCreated(_ created: Date, at url: URL) throws {
        try FileManager.default.setAttributes([.creationDate: created], ofItemAtPath: url.path)
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        let recorded = try XCTUnwrap(attributes[.creationDate] as? Date)
        XCTAssertEqual(recorded.timeIntervalSince1970, created.timeIntervalSince1970, accuracy: 1)
    }

    @discardableResult
    private func writeReport(
        named name: String,
        created: Date,
        modified: Date? = nil,
        contents: String
    ) throws -> URL {
        let url = reports.appendingPathComponent(name)
        try Data(contents.utf8).write(to: url, options: .atomic)
        try setCreated(created, at: url)
        if let modified {
            try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: url.path)
        }
        return url
    }

    private func matchJSON(
        version: String,
        exception: String,
        queue: String,
        appName: String = "DevType",
        bundleID: String = "com.devtype.app",
        pid: Int32? = nil,
        timestamp: String? = nil
    ) -> String {
        var extraFields = ""
        if let pid {
            extraFields += "\n  \"pid\": \(pid),"
        }
        if let timestamp {
            extraFields += "\n  \"timestamp\": \"\(timestamp)\","
        }
        return """
        {
          "app_name": "\(appName)",
          "bundleID": "\(bundleID)",
          "app_version": "\(version)",
          "procName": "\(appName)",\(extraFields)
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

    private func previousExitSection(in report: String) throws -> String {
        let start = try XCTUnwrap(report.range(of: "-- Previous exit --"))
        let end = try XCTUnwrap(report.range(of: "-- Identity --"))
        return String(report[start.lowerBound..<end.lowerBound])
    }

    private func reportContext(uncleanExitLines: [String]) -> DiagnosticReport.Context {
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
            cdHash: nil,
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
            macOSVersion: "14.0",
            appVersion: "1.2.1",
            uncleanExitLines: uncleanExitLines
        )
    }
}
