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

    func testLaunchAutoPresentsOnlyWhenAValidatedIPSExists() throws {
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
}
