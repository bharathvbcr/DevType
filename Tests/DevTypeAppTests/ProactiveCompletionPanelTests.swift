import AppKit
import ExpanderEngine
import XCTest
@testable import DevTypeAppCore

final class ProactiveCompletionPanelTests: XCTestCase {
    @MainActor
    func testPanelIsStrictlyNonActivatingAndIgnoresMouseEvents() {
        let panel = ProactiveCompletionChipPanel()
        XCTAssertFalse(panel.canBecomeKey)
        XCTAssertFalse(panel.canBecomeMain)
        XCTAssertTrue(panel.ignoresMouseEvents)
        XCTAssertTrue(panel.styleMask.contains(.nonactivatingPanel))
    }

    @MainActor
    func testComputeFrameAnchorsBelowCaretAndFlipsAboveNearBottomEdge() {
        let screen = CGRect(x: 0, y: 0, width: 1_440, height: 900)
        let panelSize = CGSize(width: 280, height: 54)

        // Mid-screen caret -> chip anchors directly below caret.
        let midCaret = CGRect(x: 400, y: 500, width: 2, height: 18)
        let below = ProactiveCompletionChipPanel.computeFrame(
            panelSize: panelSize,
            caretBounds: midCaret,
            activeWindowFrame: nil,
            screenVisibleFrame: screen
        )
        XCTAssertEqual(below.minX, 400, accuracy: 0.5)
        XCTAssertEqual(below.maxY, midCaret.minY - ProactiveCompletionChipPanel.caretVerticalOffset, accuracy: 0.5)

        // Caret near bottom of screen -> flips above caret so it stays inside visible frame.
        let bottomCaret = CGRect(x: 400, y: 20, width: 2, height: 18)
        let above = ProactiveCompletionChipPanel.computeFrame(
            panelSize: panelSize,
            caretBounds: bottomCaret,
            activeWindowFrame: nil,
            screenVisibleFrame: screen
        )
        XCTAssertEqual(above.minY, bottomCaret.maxY + ProactiveCompletionChipPanel.caretVerticalOffset, accuracy: 0.5)
    }

    @MainActor
    func testComputeFrameFallsBackToNonOverlappingEdgeForAXOpaqueApps() {
        let screen = CGRect(x: 0, y: 0, width: 1_440, height: 900)
        let windowFrame = CGRect(x: 100, y: 100, width: 1_200, height: 760)
        let panelSize = CGSize(width: 280, height: 54)
        let occupiedHUD = CGRect(x: 1_000, y: 790, width: 320, height: 80)

        let frame = ProactiveCompletionChipPanel.computeFrame(
            panelSize: panelSize,
            caretBounds: nil,
            activeWindowFrame: windowFrame,
            screenVisibleFrame: screen,
            occupiedHUDFrames: [occupiedHUD]
        )

        XCTAssertFalse(frame.intersects(occupiedHUD))
        XCTAssertLessThanOrEqual(frame.maxY, occupiedHUD.minY)
        XCTAssertTrue(screen.contains(frame))
    }

    func testCoordinatorKeyActionsDeliverWordByWordFullAndDismiss() {
        let delivered = LockedDeliveryBox()
        let deliveryExpectation = expectation(description: "deliveries received")
        deliveryExpectation.expectedFulfillmentCount = 2

        let coordinator = ProactiveCompletionCoordinator(
            caretBoundsProvider: { _ in nil },
            presentChip: { _, _ in },
            dismissChip: {}
        )
        coordinator.onDeliver = { payload in
            delivered.append(payload)
            deliveryExpectation.fulfill()
        }

        // Hidden chip does not consume keys.
        XCTAssertFalse(coordinator.handleKeyAction(.acceptFull))
        XCTAssertFalse(coordinator.handleKeyAction(.acceptNextWord))
        XCTAssertFalse(coordinator.handleKeyAction(.dismiss))

        // Stage suggestion and accept first word via Option+Right, then remainder via Tab.
        coordinator.stageSuggestionForTesting("tomorrow morning.", prefix: "See you ", sourcePID: 123)
        XCTAssertTrue(coordinator.isChipVisible)

        XCTAssertTrue(coordinator.handleKeyAction(.acceptNextWord))
        XCTAssertEqual(coordinator.currentSuggestion, "morning.")

        XCTAssertTrue(coordinator.handleKeyAction(.acceptFull))
        XCTAssertFalse(coordinator.isChipVisible)

        wait(for: [deliveryExpectation], timeout: 1.0)
        XCTAssertEqual(delivered.texts, ["tomorrow ", "morning."])

        // Stage another suggestion and dismiss via Escape (no delivery).
        coordinator.stageSuggestionForTesting("should not deliver", prefix: "Hello ", sourcePID: 123)
        XCTAssertTrue(coordinator.handleKeyAction(.dismiss))
        XCTAssertFalse(coordinator.isChipVisible)
    }
}

private final class LockedDeliveryBox: @unchecked Sendable {
    private let lock = UnfairLock()
    private var items: [ProactiveCompletionCoordinator.DeliveryPayload] = []

    func append(_ payload: ProactiveCompletionCoordinator.DeliveryPayload) {
        lock.withLock { items.append(payload) }
    }

    var texts: [String] {
        lock.withLock { items.map(\.text) }
    }
}
