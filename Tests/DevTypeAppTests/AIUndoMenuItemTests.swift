import AppKit
import XCTest
@testable import DevTypeAppCore
@testable import ExpanderEngine

final class AIUndoMenuItemTests: XCTestCase {

    override func setUp() {
        super.setUp()
        AIUndoStore.clear()
    }

    override func tearDown() {
        AIUndoStore.clear()
        super.tearDown()
    }

    func testUndoAIMenuItemTracksAIUndoStoreHasUndo() throws {
        _ = NSApplication.shared
        let appDelegate = AppDelegate()
        appDelegate.rebuildMenuForTesting()

        let item = try XCTUnwrap(appDelegate.undoAIMenuItemForTesting)
        XCTAssertEqual(item.title, LocalizationManager.shared.s("palette.ai.undo"))
        XCTAssertTrue(item.isHidden, "Undo Last AI menu item must be hidden when no undo is stashed")

        AIUndoStore.stash("original selection", sourcePID: ProcessInfo.processInfo.processIdentifier + 1_000)
        appDelegate.refreshStatusItemUIForTesting()
        XCTAssertFalse(item.isHidden, "Undo Last AI menu item must appear while AIUndoStore.hasUndo is true")

        XCTAssertEqual(AIUndoStore.consume(), "original selection")
        appDelegate.updateDynamicMenuItemsForTesting()
        XCTAssertTrue(item.isHidden, "Undo Last AI menu item must hide after the stash is consumed")
    }

    func testRebuildMenuReflectsExistingAIUndoStash() throws {
        _ = NSApplication.shared
        AIUndoStore.stash("already stashed")

        let appDelegate = AppDelegate()
        appDelegate.rebuildMenuForTesting()

        let item = try XCTUnwrap(appDelegate.undoAIMenuItemForTesting)
        XCTAssertFalse(item.isHidden, "Rebuilding the menu while a stash exists must show Undo Last AI")
    }
}
