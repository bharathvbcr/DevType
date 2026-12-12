import AppKit
import ExpanderEngine
import Foundation
import SourceTreeTestSupport
import XCTest
@testable import DevTypeAppCore

@MainActor
final class UpdateFlowTests: XCTestCase {

    private var savedAutomaticCheck: Any?

    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
        savedAutomaticCheck = UserDefaults.standard.object(forKey: UpdatePreferences.automaticCheckEnabledKey)
        UpdatePreferences.reset()
    }

    override func tearDown() {
        UpdatePreferences.reset()
        if let savedAutomaticCheck {
            UserDefaults.standard.set(savedAutomaticCheck, forKey: UpdatePreferences.automaticCheckEnabledKey)
        }
        savedAutomaticCheck = nil
        super.tearDown()
    }

    func testUpdaterSkipsStartupUnderXCTest() {
        XCTAssertTrue(UpdateFlow.updater.isRunningUnderTests)
        XCTAssertFalse(UpdateFlow.updater.canStartUpdater)
        UpdateFlow.start()
    }

    func testAutomaticCheckPreferenceDefaultsOnAndSupportsOptOut() {
        XCTAssertTrue(UpdatePreferences.automaticCheckEnabled)
        XCTAssertTrue(UpdateFlow.updater.automaticallyChecksForUpdates)

        UpdateFlow.setAutomaticChecksEnabled(false)
        XCTAssertFalse(UpdatePreferences.automaticCheckEnabled)
        XCTAssertFalse(UpdateFlow.updater.automaticallyChecksForUpdates)

        UpdateFlow.setAutomaticChecksEnabled(true)
        XCTAssertTrue(UpdatePreferences.automaticCheckEnabled)
        XCTAssertTrue(UpdateFlow.updater.automaticallyChecksForUpdates)
    }

    func testCheckAutomaticallyIfDueRespectsDisabledPreference() {
        UpdateFlow.setAutomaticChecksEnabled(false)
        UpdateFlow.checkAutomaticallyIfDue()
        XCTAssertFalse(UpdateFlow.isManualCheckActive)

        UpdateFlow.setAutomaticChecksEnabled(true)
        UpdateFlow.checkAutomaticallyIfDue()
        XCTAssertFalse(UpdateFlow.isManualCheckActive)
    }

    func testCheckManuallyIsSafeInTestEnvironment() {
        UpdateFlow.checkManually()
        UpdateFlow.checkManually(sender: nil)
    }

    func testUpdateFlowWrapsSparkleWithoutBrowserRedirect() throws {
        let source = try SourceTree.text("Sources/DevTypeAppCore/UpdateFlow.swift")
        XCTAssertTrue(source.contains("import Sparkle"))
        XCTAssertTrue(source.contains("SPUStandardUpdaterController"))
        XCTAssertTrue(source.contains("sendsSystemProfile = false"))
        XCTAssertFalse(
            source.contains("NSWorkspace.shared.open"),
            "UpdateFlow must install updates via Sparkle 2 instead of redirecting to a browser."
        )
    }

    func testInfoPlistDeclaresSignedSparkleFeedWithoutTelemetry() throws {
        let info = try SourceTree.text("Resources/Info.plist")
        let plist = try PropertyListSerialization.propertyList(
            from: Data(info.utf8),
            options: [],
            format: nil
        )
        let root = try XCTUnwrap(plist as? [String: Any])
        let feedURL = try XCTUnwrap(root["SUFeedURL"] as? String)
        XCTAssertTrue(feedURL.hasPrefix("https://"), "SUFeedURL must use HTTPS")
        XCTAssertNotNil(root["SUPublicEDKey"], "SUPublicEDKey must be declared in Info.plist")
        XCTAssertEqual(root["SUEnableAutomaticChecks"] as? Bool, true)
        XCTAssertEqual(root["SUSendProfileInfo"] as? Bool, false)
    }
}
