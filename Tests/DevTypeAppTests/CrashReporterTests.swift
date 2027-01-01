import AppKit
import XCTest
import SourceTreeTestSupport
@testable import DevTypeAppCore
@testable import ExpanderEngine

final class CrashReporterTests: XCTestCase {
    private var tempRoot: URL!

    override func setUpWithError() throws {
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("crash-reporter-ui-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempRoot {
            try? FileManager.default.removeItem(at: tempRoot)
        }
    }

    func testCrashReporterInitializesWithAccessibleControlsAndDismissesOnce() throws {
        _ = NSApplication.shared
        let incident = CrashIncidentRecord(
            appVersion: "1.4.0",
            macOSVersion: "Version 15.0",
            ipsFilename: nil,
            exceptionType: "EXC_BREAKPOINT",
            faultingQueue: "com.devtype.main"
        )

        var dismissedIDs: [UUID] = []
        let controller = CrashReporterWindowController(
            incident: incident,
            diagnosticReportsDirectory: tempRoot,
            loadPreviewImmediately: false
        ) { id in
            dismissedIDs.append(id)
        }

        let window = try XCTUnwrap(controller.window)
        window.contentView?.layoutSubtreeIfNeeded()

        // Privacy default (fix(integration) for #244): identity and logs are opt-in.
        XCTAssertFalse(controller.options.includeIdentity)
        XCTAssertFalse(controller.options.includeRecentLogs)
        XCTAssertEqual(controller.includeIdentityCheckbox?.state, .off)
        XCTAssertEqual(controller.includeLogsCheckbox?.state, .off)
        XCTAssertFalse(controller.options.includeIPSFile)
        XCTAssertEqual(controller.includeIPSCheckbox?.isEnabled, false)
        XCTAssertEqual(controller.revealButton?.isEnabled, false)
        XCTAssertEqual(controller.exportButton?.isEnabled, true)

        XCTAssertFalse((controller.includeIdentityCheckbox?.accessibilityLabel() ?? "").isEmpty)
        XCTAssertFalse((controller.includeLogsCheckbox?.accessibilityLabel() ?? "").isEmpty)
        XCTAssertFalse((controller.includeIPSCheckbox?.accessibilityLabel() ?? "").isEmpty)
        XCTAssertFalse((controller.previewTextView?.accessibilityLabel() ?? "").isEmpty)

        controller.includeIdentityCheckbox?.state = .on
        if let checkbox = controller.includeIdentityCheckbox {
            controller.sectionToggleChanged(checkbox)
        }
        XCTAssertTrue(controller.options.includeIdentity)
        controller.includeIdentityCheckbox?.state = .off
        if let checkbox = controller.includeIdentityCheckbox {
            controller.sectionToggleChanged(checkbox)
        }
        XCTAssertFalse(controller.options.includeIdentity)

        controller.close()
        NotificationCenter.default.post(name: NSWindow.willCloseNotification, object: window)
        XCTAssertEqual(dismissedIDs, [incident.id])
    }

    func testCrashBundleOptionsDefaultIdentityAndLogsOff() {
        let defaults = CrashBundleOptions()
        XCTAssertFalse(defaults.includeIdentity, "identity carries home-folder paths; it must be opt-in")
        XCTAssertFalse(defaults.includeRecentLogs, "recent logs must be opt-in")
        XCTAssertTrue(defaults.includeIPSFile)
    }

    func testPermissionDiagnosticsControllerRendersPersistedCrashHistory() {
        _ = NSApplication.shared
        let storeURL = tempRoot.appendingPathComponent("history.json")
        let store = CrashHistoryStore(fileURL: storeURL)

        let emptyController = PermissionDiagnosticsController(crashHistoryStore: store)
        _ = emptyController.view
        XCTAssertEqual(emptyController.crashHistoryCountForTesting, 0)
        XCTAssertTrue(emptyController.isCrashHistoryEmptyStateVisibleForTesting)

        let incident = CrashIncidentRecord(
            appVersion: "1.4.0",
            exceptionType: "EXC_BAD_ACCESS",
            faultingQueue: "com.devtype.test"
        )
        XCTAssertTrue(store.record(incident))

        emptyController.reloadCrashHistory()
        XCTAssertEqual(emptyController.crashHistoryCountForTesting, 1)
        XCTAssertFalse(emptyController.isCrashHistoryEmptyStateVisibleForTesting)
    }

    func testAppDelegateDefersCrashReporterWhileSetupOrRecoveryIsVisible() throws {
        let windowsSource = try SourceTree.text("Sources/DevTypeAppCore/AppDelegate+Windows.swift")
        let body = try SourceTree.functionBody("func presentCrashReporterIfNeeded()", in: windowsSource)

        XCTAssertTrue(body.contains("isOnboardingVisible || onboardingPresentationInFlight || isPermissionRecoveryVisible"))
        XCTAssertTrue(body.contains("deferredCrashIncident = incident"))
        XCTAssertTrue(body.contains("UncleanExitSentinel.markPendingCrashIncidentHandled(id: incident.id)"))
        XCTAssertTrue(windowsSource.contains("permissionRecoveryCloseObserver"))
        XCTAssertTrue(body.contains("CrashReporterWindowController.shouldAutoPresent("))
    }

    func testLaunchAutoPresentsOnlyWhenAValidatedIPSExists() {
        XCTAssertTrue(CrashReporterWindowController.shouldAutoPresent(ipsStatus: .available(filename: "DevType-2026-10-11-120000.ips", byteCount: 10)))
        XCTAssertTrue(CrashReporterWindowController.shouldAutoPresent(ipsStatus: .excluded(filename: "DevType-2026-10-11-120000.ips", byteCount: 10)))
        XCTAssertFalse(CrashReporterWindowController.shouldAutoPresent(ipsStatus: .unavailable))

        // An unclean exit with no crash report (Force Quit, kill, power loss) has no ipsFilename.
        let forceQuit = CrashIncidentRecord(appVersion: "1.4.0", ipsFilename: nil)
        XCTAssertFalse(CrashReporterWindowController.shouldAutoPresent(
            ipsStatus: CrashBundleExporter.inspectIPSAttachment(for: forceQuit, diagnosticReportsDirectory: tempRoot)
        ))
        // A filename whose file is gone or fails validation does not present either.
        let missing = CrashIncidentRecord(appVersion: "1.4.0", ipsFilename: "DevType-2026-10-11-120000.ips")
        XCTAssertFalse(CrashReporterWindowController.shouldAutoPresent(
            ipsStatus: CrashBundleExporter.inspectIPSAttachment(for: missing, diagnosticReportsDirectory: tempRoot)
        ))
    }

    func testTogglingIncludeIdentitySwitchesIPSPreviewBetweenRedactedAndUnredacted() throws {
        _ = NSApplication.shared
        let ipsName = "DevType-2026-10-11-140000.ips"
        let rawIPS = """
        {"app_name":"DevType","app_version":"1.4.0","bundleID":"com.devtype.app"}
        {
          "procName": "DevType",
          "procPath": "/Users/alice/Applications/DevType.app/Contents/MacOS/DevType",
          "userID": 501,
          "hostName": "Alices-MacBook-Pro.local",
          "exception": { "type": "EXC_BREAKPOINT" },
          "faultingThread": 0,
          "threads": [{ "triggered": true, "queue": "com.devtype.main" }]
        }
        """
        try Data(rawIPS.utf8).write(
            to: tempRoot.appendingPathComponent(ipsName),
            options: .atomic
        )

        let incident = CrashIncidentRecord(
            appVersion: "1.4.0",
            macOSVersion: "Version 15.0",
            ipsFilename: ipsName,
            exceptionType: "EXC_BREAKPOINT",
            faultingQueue: "com.devtype.main"
        )
        let controller = CrashReporterWindowController(
            incident: incident,
            diagnosticReportsDirectory: tempRoot,
            loadPreviewImmediately: false
        )
        controller.applyLoadedPreviewForTesting(context: sampleReportContext())

        let initialPreview = try XCTUnwrap(controller.previewTextView?.string)
        XCTAssertTrue(initialPreview.contains("redacted)"))
        XCTAssertTrue(initialPreview.contains("/Users/<redacted>/Applications/DevType.app/Contents/MacOS/DevType"))
        XCTAssertFalse(initialPreview.contains("/Users/alice/"))
        XCTAssertFalse(initialPreview.contains("Alices-MacBook-Pro.local"))

        let identityCheckbox = try XCTUnwrap(controller.includeIdentityCheckbox)
        identityCheckbox.state = .on
        controller.sectionToggleChanged(identityCheckbox)

        let unredactedPreview = try XCTUnwrap(controller.previewTextView?.string)
        XCTAssertTrue(unredactedPreview.contains("unredacted)"))
        XCTAssertTrue(unredactedPreview.contains("/Users/alice/Applications/DevType.app/Contents/MacOS/DevType"))
        XCTAssertTrue(unredactedPreview.contains("Alices-MacBook-Pro.local"))

        identityCheckbox.state = .off
        controller.sectionToggleChanged(identityCheckbox)

        let reRedactedPreview = try XCTUnwrap(controller.previewTextView?.string)
        XCTAssertTrue(reRedactedPreview.contains("redacted)"))
        XCTAssertFalse(reRedactedPreview.contains("/Users/alice/"))
        XCTAssertFalse(reRedactedPreview.contains("Alices-MacBook-Pro.local"))

        let ipsCheckbox = try XCTUnwrap(controller.includeIPSCheckbox)
        ipsCheckbox.state = .off
        controller.sectionToggleChanged(ipsCheckbox)

        let excludedPreview = try XCTUnwrap(controller.previewTextView?.string)
        XCTAssertTrue(excludedPreview.contains("(excluded by user: \(ipsName))"))
    }

    func testSectionTogglesRenderTheIPSFromTheLoadedPayloadsNotTheDisk() throws {
        _ = NSApplication.shared
        let ipsName = "DevType-2026-10-11-141500.ips"
        let rawIPS = """
        {"app_name":"DevType","app_version":"1.4.0","bundleID":"com.devtype.app"}
        {
          "procName": "DevType",
          "procPath": "/Users/alice/Applications/DevType.app/Contents/MacOS/DevType",
          "exception": { "type": "EXC_BREAKPOINT" }
        }
        """
        let ipsURL = tempRoot.appendingPathComponent(ipsName)
        try Data(rawIPS.utf8).write(to: ipsURL, options: .atomic)

        let incident = CrashIncidentRecord(
            appVersion: "1.4.0",
            macOSVersion: "Version 15.0",
            ipsFilename: ipsName,
            exceptionType: "EXC_BREAKPOINT",
            faultingQueue: "com.devtype.main"
        )
        let controller = CrashReporterWindowController(
            incident: incident,
            diagnosticReportsDirectory: tempRoot,
            loadPreviewImmediately: false
        )
        controller.applyLoadedPreviewForTesting(context: sampleReportContext())
        XCTAssertTrue((controller.previewTextView?.string ?? "").contains("redacted)"))

        // Once loaded, a toggle re-renders from memory: removing the file must not change it.
        try FileManager.default.removeItem(at: ipsURL)
        let identityCheckbox = try XCTUnwrap(controller.includeIdentityCheckbox)
        identityCheckbox.state = .on
        controller.sectionToggleChanged(identityCheckbox)

        let toggled = try XCTUnwrap(controller.previewTextView?.string)
        XCTAssertTrue(toggled.contains("unredacted)"))
        XCTAssertTrue(toggled.contains("/Users/alice/Applications/DevType.app/Contents/MacOS/DevType"))
        XCTAssertFalse(toggled.contains("(no matching .ips file available)"))
    }

    func testLateIPSWriteTriggersWatcherUpdatesHistoryAndPresentsCrashReporter() throws {
        let supportDir = tempRoot.appendingPathComponent("support", isDirectory: true)
        let reportsDir = tempRoot.appendingPathComponent("reports", isDirectory: true)
        try FileManager.default.createDirectory(at: supportDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: reportsDir, withIntermediateDirectories: true)

        let store = CrashHistoryStore(fileURL: supportDir.appendingPathComponent(CrashHistoryStore.fileName))
        let launchTime = Date()

        _ = UncleanExitSentinel.noteLaunch(
            supportDirectory: supportDir,
            diagnosticReportsDirectory: reportsDir,
            crashHistoryStore: store,
            currentPID: 44_100,
            now: launchTime
        )
        let relaunch = UncleanExitSentinel.noteLaunch(
            supportDirectory: supportDir,
            diagnosticReportsDirectory: reportsDir,
            crashHistoryStore: store,
            currentPID: 44_101,
            now: launchTime.addingTimeInterval(1)
        )
        let initialIncident = try XCTUnwrap(relaunch.incident)
        let priorSentinel = try XCTUnwrap(relaunch.priorSentinel)
        XCTAssertNil(initialIncident.ipsFilename)

        let presentedExpectation = expectation(description: "Crash Reporter presented for late .ips")
        let closedExpectation = expectation(description: "watcher closed O_EVTONLY descriptor")
        var presentedIncidents: [CrashIncidentRecord] = []
        var capturedWatcher: CrashReportDirectoryWatcher?

        let delegate = AppDelegate()
        delegate.deferredCrashIncident = initialIncident
        delegate.crashReporterDiagnosticReportsDirectory = reportsDir
        delegate.crashReporterPresenter = { incident in
            presentedIncidents.append(incident)
            presentedExpectation.fulfill()
        }
        delegate.lateCrashReportWatcherFactory = { incident, onComplete in
            let watcher = CrashReportDirectoryWatcher(
                incident: incident,
                priorSentinel: priorSentinel,
                diagnosticReportsDirectory: reportsDir,
                crashHistoryStore: store,
                timeout: 5,
                updateGlobalState: false,
                onComplete: onComplete
            )
            watcher?.setOnDescriptorClosedForTesting {
                closedExpectation.fulfill()
            }
            capturedWatcher = watcher
            return watcher
        }

        delegate.presentCrashReporterIfNeeded()
        XCTAssertNotNil(delegate.lateCrashReportWatcher)
        XCTAssertTrue(presentedIncidents.isEmpty)

        let lateIPSName = "DevType-2026-10-11-150000.ips"
        let lateIPS = """
        {"app_name":"DevType","app_version":"1.5.0","bundleID":"com.devtype.app"}
        {
          "pid": 44100,
          "procName": "DevType",
          "exception": { "type": "EXC_BREAKPOINT" },
          "faultingThread": 0,
          "threads": [{ "triggered": true, "queue": "com.devtype.late-watcher" }]
        }
        """
        try Data(lateIPS.utf8).write(
            to: reportsDir.appendingPathComponent(lateIPSName),
            options: .atomic
        )

        wait(for: [presentedExpectation, closedExpectation], timeout: 5)

        XCTAssertEqual(presentedIncidents.count, 1)
        XCTAssertEqual(presentedIncidents.first?.id, initialIncident.id)
        XCTAssertEqual(presentedIncidents.first?.ipsFilename, lateIPSName)
        XCTAssertEqual(presentedIncidents.first?.exceptionType, "EXC_BREAKPOINT")
        XCTAssertEqual(presentedIncidents.first?.faultingQueue, "com.devtype.late-watcher")
        XCTAssertEqual(store.record(id: initialIncident.id)?.ipsFilename, lateIPSName)
        XCTAssertNil(delegate.lateCrashReportWatcher)
        XCTAssertEqual(capturedWatcher?.isDescriptorClosedForTesting, true)
        XCTAssertEqual(capturedWatcher?.closeStatusForTesting, 0)
    }

    func testWatcherTimeoutExpiresQuietlyAndClosesDescriptor() throws {
        let supportDir = tempRoot.appendingPathComponent("support-timeout", isDirectory: true)
        let reportsDir = tempRoot.appendingPathComponent("reports-timeout", isDirectory: true)
        try FileManager.default.createDirectory(at: supportDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: reportsDir, withIntermediateDirectories: true)

        let store = CrashHistoryStore(fileURL: supportDir.appendingPathComponent(CrashHistoryStore.fileName))
        let launchTime = Date()
        let incident = CrashIncidentRecord(detectedAt: launchTime, ipsFilename: nil)
        XCTAssertTrue(store.record(incident))

        let timeoutExpectation = expectation(description: "watcher timeout completion delivered on main")
        let closedExpectation = expectation(description: "watcher closed descriptor after timeout")
        var presentedCount = 0
        var capturedWatcher: CrashReportDirectoryWatcher?

        let delegate = AppDelegate()
        delegate.deferredCrashIncident = incident
        delegate.crashReporterDiagnosticReportsDirectory = reportsDir
        delegate.crashReporterPresenter = { _ in
            presentedCount += 1
        }
        delegate.lateCrashReportWatcherFactory = { watchedIncident, onComplete in
            let watcher = CrashReportDirectoryWatcher(
                incident: watchedIncident,
                priorSentinel: UncleanExitSentinel.PreviousSentinel(pid: 55_100, launchedAt: launchTime),
                diagnosticReportsDirectory: reportsDir,
                crashHistoryStore: store,
                timeout: 0.2,
                updateGlobalState: false
            ) { matched in
                onComplete(matched)
                timeoutExpectation.fulfill()
            }
            watcher?.setOnDescriptorClosedForTesting {
                closedExpectation.fulfill()
            }
            capturedWatcher = watcher
            return watcher
        }

        delegate.presentCrashReporterIfNeeded()
        XCTAssertNotNil(delegate.lateCrashReportWatcher)

        wait(for: [timeoutExpectation, closedExpectation], timeout: 5)

        XCTAssertEqual(presentedCount, 0)
        XCTAssertNil(delegate.lateCrashReportWatcher)
        XCTAssertEqual(capturedWatcher?.isDescriptorClosedForTesting, true)
        XCTAssertEqual(capturedWatcher?.closeStatusForTesting, 0)
    }

    func testMissingDiagnosticReportsDirectorySkipsWatcherWithoutPresenting() {
        let missingDir = tempRoot.appendingPathComponent("missing-reports", isDirectory: true)
        let store = CrashHistoryStore(fileURL: tempRoot.appendingPathComponent("history.json"))
        let incident = CrashIncidentRecord(ipsFilename: nil)
        XCTAssertTrue(store.record(incident))

        var presentedCount = 0
        let delegate = AppDelegate()
        delegate.deferredCrashIncident = incident
        delegate.crashReporterDiagnosticReportsDirectory = missingDir
        delegate.crashReporterPresenter = { _ in
            presentedCount += 1
        }
        delegate.lateCrashReportWatcherFactory = { watchedIncident, onComplete in
            CrashReportDirectoryWatcher(
                incident: watchedIncident,
                priorSentinel: UncleanExitSentinel.PreviousSentinel(pid: 66_100, launchedAt: Date()),
                diagnosticReportsDirectory: missingDir,
                crashHistoryStore: store,
                timeout: 1,
                updateGlobalState: false,
                onComplete: onComplete
            )
        }

        delegate.presentCrashReporterIfNeeded()
        XCTAssertNil(delegate.lateCrashReportWatcher)
        XCTAssertNil(delegate.deferredCrashIncident)
        XCTAssertEqual(presentedCount, 0)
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
