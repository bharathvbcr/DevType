import AppKit
import ExpanderEngine
import XCTest
@testable import DevTypeAppCore

@MainActor
final class TemporaryPauseMenuTests: XCTestCase {
    private var previousLanguage: AppLanguage?
    private var savedUserPaused: Any?
    private var savedEngineEnabled = true

    override func setUp() {
        super.setUp()
        previousLanguage = LocalizationManager.shared.language
        savedUserPaused = UserDefaults.standard.object(forKey: ProcessIdentity.userPausedDefaultsKey)
        savedEngineEnabled = EventTapEngine.shared.isEnabled
        EventTapEngine.shared.cancelTemporaryPause(resumeIfPaused: true)
        EventTapEngine.shared.isEnabled = true
    }

    override func tearDown() {
        EventTapEngine.shared.cancelTemporaryPause(resumeIfPaused: true)
        EventTapEngine.shared.isEnabled = savedEngineEnabled
        if let savedUserPaused {
            UserDefaults.standard.set(savedUserPaused, forKey: ProcessIdentity.userPausedDefaultsKey)
        } else {
            UserDefaults.standard.removeObject(forKey: ProcessIdentity.userPausedDefaultsKey)
        }
        if let previousLanguage {
            LocalizationManager.shared.language = previousLanguage
        }
        super.tearDown()
    }

    func testPauseTemporarilySubmenuPlacementAndItems() throws {
        _ = NSApplication.shared
        LocalizationManager.shared.language = .en
        let loc = LocalizationManager.shared

        let appDelegate = AppDelegate()
        appDelegate.rebuildMenuForTesting()

        let menu = try XCTUnwrap(appDelegate.statusMenuForTesting)
        let toggleItem = try XCTUnwrap(appDelegate.statusToggleMenuItemForTesting)
        let pauseTemporarilyItem = try XCTUnwrap(appDelegate.pauseTemporarilyMenuItemForTesting)

        let toggleIndex = menu.index(of: toggleItem)
        let pauseIndex = menu.index(of: pauseTemporarilyItem)
        XCTAssertGreaterThanOrEqual(toggleIndex, 0)
        XCTAssertEqual(pauseIndex, toggleIndex + 1, "Pause Temporarily submenu must sit directly below Status toggle")
        XCTAssertEqual(pauseTemporarilyItem.title, loc.s("menu.pauseTemporarily"))

        let submenu = try XCTUnwrap(pauseTemporarilyItem.submenu)
        let actionItems = submenu.items.filter { !$0.isSeparatorItem }
        XCTAssertEqual(
            actionItems.map(\.title),
            [
                loc.s("menu.pause.5min"),
                loc.s("menu.pause.15min"),
                loc.s("menu.pause.1hour"),
                loc.s("menu.pause.untilAppSwitch"),
                loc.s("menu.pause.skipNext")
            ]
        )
        for item in actionItems {
            XCTAssertTrue(item.keyEquivalent.isEmpty, "Temporary pause submenu item must not bind a bare shortcut")
        }
    }

    func testPauseTemporarilyActionsUpdateEngineAndSubmenuState() throws {
        _ = NSApplication.shared
        LocalizationManager.shared.language = .en

        let appDelegate = AppDelegate()
        appDelegate.rebuildMenuForTesting()

        let submenu = try XCTUnwrap(appDelegate.pauseTemporarilyMenuItemForTesting?.submenu)
        let actionItems = submenu.items.filter { !$0.isSeparatorItem }
        let untilSwitchItem = actionItems[3]
        let skipNextItem = actionItems[4]

        appDelegate.pauseFor5Minutes(nil)
        XCTAssertFalse(EventTapEngine.shared.isEnabled)
        if case .timed = EventTapEngine.shared.temporaryPauseMode {
            // expected
        } else {
            XCTFail("Expected .timed mode after pauseFor5Minutes")
        }
        XCTAssertEqual(untilSwitchItem.state, .off)
        XCTAssertEqual(skipNextItem.state, .off)

        appDelegate.pauseUntilAppSwitch(nil)
        XCTAssertFalse(EventTapEngine.shared.isEnabled)
        if case .untilAppSwitch = EventTapEngine.shared.temporaryPauseMode {
            // expected
        } else {
            XCTFail("Expected .untilAppSwitch mode after pauseUntilAppSwitch")
        }
        XCTAssertEqual(untilSwitchItem.state, .on)
        XCTAssertEqual(skipNextItem.state, .off)

        appDelegate.skipNextExpansion(nil)
        XCTAssertTrue(EventTapEngine.shared.isEnabled)
        XCTAssertEqual(EventTapEngine.shared.temporaryPauseMode, .skipNextExpansion)
        XCTAssertEqual(untilSwitchItem.state, .off)
        XCTAssertEqual(skipNextItem.state, .on)

        // Clicking Skip Next again disarms it.
        appDelegate.skipNextExpansion(nil)
        XCTAssertTrue(EventTapEngine.shared.isEnabled)
        XCTAssertNil(EventTapEngine.shared.temporaryPauseMode)
        XCTAssertEqual(skipNextItem.state, .off)
    }

    func testStatusPresentationDisplaysTemporaryPauseModes() {
        LocalizationManager.shared.language = .en
        let loc = LocalizationManager.shared
        let snapshot = PermissionSnapshot(canListenTap: true, canUseAX: true, canPostEvents: true)
        let now = Date(timeIntervalSince1970: 1_700_000_000)

        let timed = StatusItemPresentation(
            display: .paused,
            snapshot: snapshot,
            isSecureInputActive: false,
            urgentInject: false,
            libraryUnhealthy: false,
            differentiateWithoutColor: false,
            highlighted: false,
            temporaryPauseMode: .timed(until: now.addingTimeInterval(14 * 60 + 20)),
            now: now,
            loc: loc
        )
        XCTAssertEqual(timed.statusName, loc.s("status.paused.timed", 15))
        XCTAssertEqual(timed.toolTip, loc.s("status.tooltip.paused.timed", 15))

        let appSwitch = StatusItemPresentation(
            display: .paused,
            snapshot: snapshot,
            isSecureInputActive: false,
            urgentInject: false,
            libraryUnhealthy: false,
            differentiateWithoutColor: false,
            highlighted: false,
            temporaryPauseMode: .untilAppSwitch(originBundleID: "com.apple.Safari", originPID: 42),
            now: now,
            loc: loc
        )
        XCTAssertEqual(appSwitch.statusName, loc.s("status.paused.untilAppSwitch"))
        XCTAssertEqual(appSwitch.toolTip, loc.s("status.tooltip.paused.untilAppSwitch"))

        let skipNext = StatusItemPresentation(
            display: .active,
            snapshot: snapshot,
            isSecureInputActive: false,
            urgentInject: false,
            libraryUnhealthy: false,
            differentiateWithoutColor: false,
            highlighted: false,
            temporaryPauseMode: .skipNextExpansion,
            now: now,
            loc: loc
        )
        XCTAssertEqual(skipNext.statusName, loc.s("status.skipNext"))
        XCTAssertEqual(skipNext.toolTip, loc.s("status.tooltip.skipNext"))
    }

    func testTemporaryPauseLocalizationKeysExistInAllLanguages() {
        let keys = [
            "menu.pauseTemporarily",
            "menu.pause.5min",
            "menu.pause.15min",
            "menu.pause.1hour",
            "menu.pause.untilAppSwitch",
            "menu.pause.skipNext",
            "status.paused.timed",
            "status.paused.untilAppSwitch",
            "status.skipNext",
            "status.tooltip.paused.timed",
            "status.tooltip.paused.untilAppSwitch",
            "status.tooltip.skipNext"
        ]
        for language in AppLanguage.concreteCases {
            let table = LocalizationManager.stringTable(for: language)
            for key in keys {
                XCTAssertNotNil(table[key], "\(language.rawValue) is missing \(key)")
                XCTAssertFalse(table[key]?.isEmpty ?? true, "\(language.rawValue) has empty value for \(key)")
            }
        }
    }
}
