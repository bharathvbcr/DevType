import AppKit
import ExpanderEngine
import XCTest
@testable import DevTypeAppCore

/// Stands in for the system login item: a live `register()` would change this Mac's login items.
final class FakeLoginItem: LoginItemControlling {
    struct Failure: LocalizedError {
        var errorDescription: String? { "Not permitted" }
    }

    var state: LoginItemState {
        get {
            stateReadCount += 1
            return storedState
        }
        set { storedState = newValue }
    }

    private var storedState: LoginItemState
    private(set) var stateReadCount = 0
    var stateAfterEnabling: LoginItemState = .enabled
    var failsToChange = false
    private(set) var requests: [Bool] = []
    private(set) var settingsOpenCount = 0

    init(_ state: LoginItemState) { storedState = state }

    func setEnabled(_ enabled: Bool) throws -> LoginItemState {
        requests.append(enabled)
        if failsToChange { throw Failure() }
        state = enabled ? stateAfterEnabling : .disabled
        return state
    }

    func openSystemSettings() { settingsOpenCount += 1 }
}

final class LoginItemControllerTests: XCTestCase {
    private final class System {
        var state: LoginItemState
        var registerError: Error?
        var stateAfterRegister: LoginItemState = .enabled
        var registerCount = 0
        var unregisterCount = 0
        init(_ state: LoginItemState) { self.state = state }
    }

    private struct SystemError: Error {}

    private func makeController(_ system: System) -> LoginItemController {
        LoginItemController(
            readState: { system.state },
            register: {
                system.registerCount += 1
                system.state = system.stateAfterRegister
                if let error = system.registerError { throw error }
            },
            unregister: {
                system.unregisterCount += 1
                system.state = .disabled
            },
            openSettings: {}
        )
    }

    func testTurningOnRegistersFromOffAndFromNotFound() throws {
        for start in [LoginItemState.disabled, .notFound] {
            let system = System(start)
            XCTAssertEqual(try makeController(system).setEnabled(true), .enabled)
            XCTAssertEqual(system.registerCount, 1, "\(start)")
        }
    }

    func testTurningOnWhileWaitingForApprovalDoesNotRegisterAgain() throws {
        let system = System(.requiresApproval)
        XCTAssertEqual(try makeController(system).setEnabled(true), .requiresApproval)
        XCTAssertEqual(system.registerCount, 0)
        XCTAssertEqual(system.unregisterCount, 0)
    }

    func testTurningOffUnregistersFromOnAndFromWaiting() throws {
        for start in [LoginItemState.enabled, .requiresApproval] {
            let system = System(start)
            XCTAssertEqual(try makeController(system).setEnabled(false), .disabled)
            XCTAssertEqual(system.unregisterCount, 1, "\(start)")
        }
    }

    func testRegisterErrorThatLeavesTheItemWaitingIsNotAFailure() throws {
        let system = System(.disabled)
        system.registerError = SystemError()
        system.stateAfterRegister = .requiresApproval
        XCTAssertEqual(try makeController(system).setEnabled(true), .requiresApproval)
    }

    func testRegisterErrorThatChangesNothingIsThrown() {
        let system = System(.notFound)
        system.registerError = SystemError()
        system.stateAfterRegister = .notFound
        XCTAssertThrowsError(try makeController(system).setEnabled(true))
    }

    func testDiagnosticStateNamesEveryState() {
        let values = LoginItemState.allCases.map(\.diagnosticState.rawValue)
        XCTAssertEqual(Set(values).count, LoginItemState.allCases.count)
    }
}

@MainActor
final class GeneralLoginItemTests: XCTestCase {
    private var previousLanguage: AppLanguage = .system
    private var loc: LocalizationManager { .shared }

    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
        previousLanguage = LocalizationManager.shared.language
        LocalizationManager.shared.language = .en
    }

    override func tearDown() {
        LocalizationManager.shared.language = previousLanguage
        super.tearDown()
    }

    private func makePane(_ item: FakeLoginItem, packaged: Bool = true) -> GeneralPreferencesViewController {
        let pane = GeneralPreferencesViewController(loginItem: item, canRegisterLoginItem: packaged)
        _ = pane.view
        pane.refreshLoginItem()
        return pane
    }

    func testWaitingForApprovalKeepsTheSwitchOnAndOffersLoginItems() throws {
        let item = FakeLoginItem(.requiresApproval)
        let pane = makePane(item)

        XCTAssertEqual(pane.openAtLoginSwitchForTesting.state, .on)
        XCTAssertFalse(pane.loginItemNoteForTesting.isHidden)
        XCTAssertEqual(pane.loginItemNoteForTesting.stringValue, loc.s("login.waiting.detail"))
        let bar = try XCTUnwrap(pane.loginItemButtonsForTesting)
        XCTAssertFalse(bar.isHidden)
        let button = try XCTUnwrap(bar.arrangedButtons.first as? CapsuleButton)
        XCTAssertEqual(button.title, loc.s("login.action.openSettings"))
        button.performClick(nil)
        XCTAssertEqual(item.settingsOpenCount, 1)
    }

    func testTheSwitchAsksForTheStateItShows() {
        let item = FakeLoginItem(.requiresApproval)
        let pane = makePane(item)

        pane.openAtLoginSwitchForTesting.performClick(nil)
        XCTAssertEqual(item.requests, [false], "Turning off a waiting item must not register it again")
        XCTAssertEqual(pane.openAtLoginSwitchForTesting.state, .off)

        item.stateAfterEnabling = .requiresApproval
        pane.openAtLoginSwitchForTesting.performClick(nil)
        XCTAssertEqual(item.requests, [false, true])
        XCTAssertEqual(pane.openAtLoginSwitchForTesting.state, .on)
        XCTAssertFalse(pane.loginItemNoteForTesting.isHidden)
    }

    func testApprovalGrantedInSystemSettingsShowsAfterRefresh() {
        let item = FakeLoginItem(.requiresApproval)
        let pane = makePane(item)
        item.state = .enabled
        pane.refreshLoginItem()

        XCTAssertEqual(pane.openAtLoginSwitchForTesting.state, .on)
        XCTAssertTrue(pane.loginItemNoteForTesting.isHidden)
        XCTAssertEqual(pane.loginItemButtonsForTesting?.isHidden, true)
    }

    func testUnpackagedBuildExplainsWhyTheSwitchIsOff() {
        let pane = makePane(FakeLoginItem(.notFound), packaged: false)
        XCTAssertFalse(pane.openAtLoginSwitchForTesting.isEnabled)
        XCTAssertEqual(pane.loginItemNoteForTesting.stringValue, loc.s("login.install.detail"))

        let packaged = makePane(FakeLoginItem(.notFound))
        XCTAssertTrue(packaged.openAtLoginSwitchForTesting.isEnabled)
        XCTAssertTrue(packaged.loginItemNoteForTesting.isHidden)
    }

    func testAnItemThatIsAlreadyOnCanBeTurnedOffOutsideApplications() {
        let item = FakeLoginItem(.enabled)
        let pane = makePane(item, packaged: false)
        XCTAssertEqual(pane.openAtLoginSwitchForTesting.state, .on)
        XCTAssertTrue(pane.openAtLoginSwitchForTesting.isEnabled)

        pane.openAtLoginSwitchForTesting.performClick(nil)
        XCTAssertEqual(item.requests, [false])
        XCTAssertFalse(pane.openAtLoginSwitchForTesting.isEnabled)
    }
}
