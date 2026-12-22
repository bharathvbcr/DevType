import ApplicationServices
import XCTest
@testable import ExpanderEngine

final class CaretAnchorResolverTests: XCTestCase {

    private var primaryScreen: CaretAnchorResolver.ScreenDescriptor {
        CaretAnchorResolver.ScreenDescriptor(
            frame: CGRect(x: 0, y: 0, width: 1_920, height: 1_080),
            visibleFrame: CGRect(x: 0, y: 40, width: 1_920, height: 1_015),
            isPrimary: true
        )
    }

    private var rightSecondaryScreen: CaretAnchorResolver.ScreenDescriptor {
        CaretAnchorResolver.ScreenDescriptor(
            frame: CGRect(x: 1_920, y: -360, width: 2_560, height: 1_440),
            visibleFrame: CGRect(x: 1_920, y: -320, width: 2_560, height: 1_375),
            isPrimary: false
        )
    }

    private var aboveSecondaryScreen: CaretAnchorResolver.ScreenDescriptor {
        CaretAnchorResolver.ScreenDescriptor(
            frame: CGRect(x: 0, y: 1_080, width: 1_920, height: 1_080),
            visibleFrame: CGRect(x: 0, y: 1_080, width: 1_920, height: 1_055),
            isPrimary: false
        )
    }

    // MARK: - Coordinate conversion (single and multi-monitor)

    func testConvertAXRectToAppKitOnPrimaryDisplay() {
        // AX (top-left): x=200, y=100, w=2, h=20 on 1920x1080 primary -> AppKit y = 1080 - 100 - 20 = 960.
        let axRect = CGRect(x: 200, y: 100, width: 2, height: 20)
        let appKitRect = CaretAnchorResolver.convertAXRectToAppKit(
            axRect,
            primaryScreenHeight: 1_080
        )
        XCTAssertEqual(appKitRect, CGRect(x: 200, y: 960, width: 2, height: 20))
    }

    func testConvertAXRectToAppKitOnSecondaryMonitorRightAndAbovePrimary() {
        // Right display top-aligned with primary (frame y: -360..1080): AX y=1400, h=20 -> AppKit y = -340.
        let rightAX = CGRect(x: 2_400, y: 1_400, width: 10, height: 20)
        let rightAppKit = CaretAnchorResolver.convertAXRectToAppKit(
            rightAX,
            primaryScreenHeight: 1_080
        )
        XCTAssertEqual(rightAppKit, CGRect(x: 2_400, y: -340, width: 10, height: 20))
        XCTAssertEqual(
            CaretAnchorResolver.containingScreen(
                for: rightAppKit,
                in: [primaryScreen, rightSecondaryScreen]
            ),
            rightSecondaryScreen
        )

        // Above display (frame y: 1080..2160): AX y=-500, h=18 -> AppKit y = 1080 - (-500) - 18 = 1562.
        let aboveAX = CGRect(x: 400, y: -500, width: 0, height: 18)
        let aboveAppKit = CaretAnchorResolver.convertAXRectToAppKit(
            aboveAX,
            primaryScreenHeight: 1_080
        )
        XCTAssertEqual(aboveAppKit, CGRect(x: 400, y: 1_562, width: 0, height: 18))
        XCTAssertEqual(
            CaretAnchorResolver.containingScreen(
                for: aboveAppKit,
                in: [primaryScreen, aboveSecondaryScreen]
            ),
            aboveSecondaryScreen
        )
    }

    // MARK: - Placement, flipping, and visibleFrame clamping

    func testBelowOrAbovePlacementFlipsAboveWhenSpaceBelowIsInsufficient() {
        let screens = [primaryScreen]
        let panelSize = CGSize(width: 460, height: 140)
        // Caret near the bottom of visibleFrame (visibleFrame.minY = 40): space below is 60 < 140 + 6.
        let lowCaret = CGRect(x: 300, y: 100, width: 1, height: 20)
        let placement = CaretAnchorResolver.resolveOverlayOrigin(
            for: panelSize,
            anchorRect: lowCaret,
            screens: screens,
            style: .belowOrAboveCaret
        )
        XCTAssertEqual(placement?.edge, .above)
        XCTAssertEqual(placement?.origin.y, lowCaret.maxY + CaretAnchorResolver.defaultGap)
        XCTAssertEqual(placement?.origin.x, 300)
    }

    func testPlacementClampsWithinVisibleFrameHorizontalAndVerticalEdges() {
        let screens = [primaryScreen]
        let panelSize = CGSize(width: 460, height: 140)
        // Caret near the right edge: x=1800 + 460 > visibleFrame.maxX (1920).
        let rightEdgeCaret = CGRect(x: 1_800, y: 600, width: 2, height: 20)
        let placement = CaretAnchorResolver.resolveOverlayOrigin(
            for: panelSize,
            anchorRect: rightEdgeCaret,
            screens: screens,
            style: .belowOrAboveCaret
        )
        let expectedMaxX = primaryScreen.visibleFrame.maxX
            - CaretAnchorResolver.defaultScreenMargin
            - panelSize.width
        XCTAssertEqual(placement?.edge, .below)
        XCTAssertEqual(placement?.origin.x, expectedMaxX)
    }

    func testBesideCaretPlacementPlacesTrailingAndFlipsLeadingNearRightEdge() {
        let screens = [primaryScreen]
        let pillSize = CGSize(width: 240, height: 30)

        let midCaret = CGRect(x: 400, y: 500, width: 1, height: 18)
        let trailing = CaretAnchorResolver.resolveOverlayOrigin(
            for: pillSize,
            anchorRect: midCaret,
            screens: screens,
            style: .besideCaret
        )
        XCTAssertEqual(trailing?.edge, .trailing)
        XCTAssertEqual(trailing?.origin.x, midCaret.maxX + CaretAnchorResolver.defaultGap)

        let farRightCaret = CGRect(x: 1_850, y: 500, width: 1, height: 18)
        let leading = CaretAnchorResolver.resolveOverlayOrigin(
            for: pillSize,
            anchorRect: farRightCaret,
            screens: screens,
            style: .besideCaret
        )
        XCTAssertEqual(leading?.edge, .leading)
        XCTAssertEqual(
            leading?.origin.x,
            farRightCaret.minX - CaretAnchorResolver.defaultGap - pillSize.width
        )
    }

    // MARK: - Bounds validation & AX failure fallbacks

    func testIsValidAXBoundsAllowsCollapsedCaretAndRejectsZeroSizeBounds() {
        XCTAssertTrue(CaretAnchorResolver.isValidAXBounds(CGRect(x: 100, y: 200, width: 0, height: 18)))
        XCTAssertTrue(CaretAnchorResolver.isValidAXBounds(CGRect(x: 100, y: 200, width: 42, height: 18)))
        XCTAssertFalse(CaretAnchorResolver.isValidAXBounds(.zero))
        XCTAssertFalse(CaretAnchorResolver.isValidAXBounds(CGRect(x: 100, y: 200, width: 20, height: 0)))
        XCTAssertFalse(CaretAnchorResolver.isValidAXBounds(CGRect(x: CGFloat.nan, y: 200, width: 10, height: 18)))
    }

    func testResolveOnReadQueueSucceedsForCharacterRangeAndTextMarkerRange() {
        let fakeElement = AXUIElementCreateSystemWide()
        let snapshot = CaretAnchorResolver.MainSnapshot(frontmostPID: 42, screens: [primaryScreen])

        let nativePlatform = makePlatform(
            snapshot: snapshot,
            focused: [fakeElement],
            readBounds: { _ in .rect(CGRect(x: 120, y: 200, width: 2, height: 18), source: .characterRange) }
        )
        let nativeOutcome = CaretAnchorResolver.resolveOnReadQueue(
            preferredElement: nil,
            checker: AXContextChecker(),
            snapshot: snapshot,
            platform: nativePlatform
        )
        XCTAssertEqual(nativeOutcome.anchor?.source, .characterRange)
        XCTAssertEqual(nativeOutcome.anchor?.appKitRect, CGRect(x: 120, y: 862, width: 2, height: 18))

        let markerPlatform = makePlatform(
            snapshot: snapshot,
            focused: [fakeElement],
            readBounds: { _ in .rect(CGRect(x: 340, y: 150, width: 80, height: 22), source: .textMarkerRange) }
        )
        let markerOutcome = CaretAnchorResolver.resolveOnReadQueue(
            preferredElement: nil,
            checker: AXContextChecker(),
            snapshot: snapshot,
            platform: markerPlatform
        )
        XCTAssertEqual(markerOutcome.anchor?.source, .textMarkerRange)
        XCTAssertEqual(markerOutcome.anchor?.appKitRect, CGRect(x: 340, y: 908, width: 80, height: 22))
    }

    func testResolveOnReadQueueReturnsUnavailableForCannotCompleteAttributeUnsupportedAndZeroBounds() {
        let fakeElement = AXUIElementCreateSystemWide()
        let snapshot = CaretAnchorResolver.MainSnapshot(frontmostPID: 42, screens: [primaryScreen])

        let timeoutOutcome = CaretAnchorResolver.resolveOnReadQueue(
            preferredElement: nil,
            checker: AXContextChecker(),
            snapshot: snapshot,
            platform: makePlatform(snapshot: snapshot, focused: [fakeElement], readBounds: { _ in .failed(.cannotComplete) })
        )
        XCTAssertEqual(timeoutOutcome, .unavailable(.axError(.cannotComplete)))

        let unsupportedOutcome = CaretAnchorResolver.resolveOnReadQueue(
            preferredElement: nil,
            checker: AXContextChecker(),
            snapshot: snapshot,
            platform: makePlatform(snapshot: snapshot, focused: [fakeElement], readBounds: { _ in .failed(.attributeUnsupported) })
        )
        XCTAssertEqual(unsupportedOutcome, .unavailable(.axError(.attributeUnsupported)))

        let zeroBoundsOutcome = CaretAnchorResolver.resolveOnReadQueue(
            preferredElement: nil,
            checker: AXContextChecker(),
            snapshot: snapshot,
            platform: makePlatform(snapshot: snapshot, focused: [fakeElement], readBounds: { _ in .rect(.zero, source: .characterRange) })
        )
        XCTAssertEqual(zeroBoundsOutcome, .unavailable(.invalidBounds))
    }

    func testResolveRunsAXBoundsOffMainThreadAndCompletesOnMain() {
        let fakeElement = AXUIElementCreateSystemWide()
        let snapshot = CaretAnchorResolver.MainSnapshot(frontmostPID: 42, screens: [primaryScreen])
        var snapshotCapturedOnMain = false
        var boundsReadOffMain = false
        var completedOnMain = false

        let platform = CaretAnchorResolver.Platform(
            captureMainSnapshot: {
                snapshotCapturedOnMain = Thread.isMainThread
                return snapshot
            },
            isAXTrusted: { _ in true },
            isSecureInputActive: { false },
            probeFocusedElements: { _, _ in [fakeElement] },
            ancestors: { _ in [] },
            readBounds: { _ in
                boundsReadOffMain = !Thread.isMainThread
                return .rect(CGRect(x: 100, y: 100, width: 2, height: 18), source: .characterRange)
            }
        )

        let expectation = expectation(description: "caret anchor resolved")
        CaretAnchorResolver.resolve(platform: platform) { outcome in
            completedOnMain = Thread.isMainThread
            XCTAssertNotNil(outcome.anchor)
            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 2.0)

        XCTAssertTrue(snapshotCapturedOnMain)
        XCTAssertTrue(boundsReadOffMain)
        XCTAssertTrue(completedOnMain)
    }

    private func makePlatform(
        snapshot: CaretAnchorResolver.MainSnapshot,
        focused: [AXUIElement],
        readBounds: @escaping (AXUIElement) -> CaretAnchorResolver.AXBoundsProbe
    ) -> CaretAnchorResolver.Platform {
        CaretAnchorResolver.Platform(
            captureMainSnapshot: { snapshot },
            isAXTrusted: { _ in true },
            isSecureInputActive: { false },
            probeFocusedElements: { _, _ in focused },
            ancestors: { _ in [] },
            readBounds: readBounds
        )
    }
}
