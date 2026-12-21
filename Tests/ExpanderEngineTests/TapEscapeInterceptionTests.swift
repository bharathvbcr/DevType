import Carbon.HIToolbox
import XCTest
@testable import ExpanderEngine

private final class EscapeProbe: @unchecked Sendable {
    private let lock = UnfairLock()
    private var _callCount = 0
    private let result: Bool

    init(returning result: Bool) {
        self.result = result
    }

    var callCount: Int {
        lock.withLock { _callCount }
    }

    func handle() -> Bool {
        lock.withLock { _callCount += 1 }
        return result
    }
}

/// Verifies `EventTapEngine.onEscapeKey` interception in `handleTapEvent`.
///
/// Non-activating overlays such as `VoiceHUDPanel` cannot receive AppKit key events, so bare
/// non-autorepeat Escape is intercepted on the tap path ahead of the `enabled` / `secureFlag` /
/// `suspended` gate. When the handler consumes Escape, the tap resets the expansion buffer,
/// clears the last expansion record, notes the bypassed key, and swallows the event.
final class TapEscapeInterceptionTests: TapEventTestCase {

    override func tearDown() {
        engine.onEscapeKey = nil
        engine.onPassiveOverlayEvent = nil
        super.tearDown()
    }

    func testBareEscapeSwallowsEventWhenOnEscapeKeyReturnsTrue() {
        let probe = EscapeProbe(returning: true)
        engine.onEscapeKey = { probe.handle() }

        type("`slm")
        XCTAssertTrue(hasHold)
        XCTAssertEqual(ring, "`slm")

        let claimed = pipeline.claimOperationForTesting()
        let result = key("", keyCode: Int64(kVK_Escape))

        XCTAssertNil(result, "bare Escape must be swallowed when onEscapeKey returns true")
        XCTAssertEqual(probe.callCount, 1)
        XCTAssertEqual(ring, "", "swallowed Escape must reset the expansion buffer")
        XCTAssertFalse(hasHold, "swallowed Escape must cancel any armed prefix hold")
        XCTAssertFalse(
            pipeline.operationIsCurrentForTesting(claimed.operation, revision: claimed.revision),
            "swallowed Escape must note the bypassed real key"
        )
    }

    func testBareEscapePassesThroughWhenOnEscapeKeyReturnsFalse() {
        let probe = EscapeProbe(returning: false)
        engine.onEscapeKey = { probe.handle() }

        type("`sl")
        let result = key("", keyCode: Int64(kVK_Escape))

        XCTAssertTrue(
            result != nil, "bare Escape must pass through when onEscapeKey returns false"
        )
        XCTAssertEqual(probe.callCount, 1)
        XCTAssertEqual(ring, "", "passthrough Escape still resets the expansion buffer")
    }

    func testAutorepeatEscapeIsNotIntercepted() {
        let probe = EscapeProbe(returning: true)
        engine.onEscapeKey = { probe.handle() }

        let result = key("", keyCode: Int64(kVK_Escape), autorepeat: true)

        XCTAssertTrue(
            result != nil, "autorepeat Escape must not be swallowed by onEscapeKey"
        )
        XCTAssertEqual(probe.callCount, 0)
    }

    func testModifiedEscapeIsNotIntercepted() {
        let probe = EscapeProbe(returning: true)
        engine.onEscapeKey = { probe.handle() }

        let modifiers: [CGEventFlags] = [
            .maskCommand,
            .maskAlternate,
            .maskControl,
            .maskShift
        ]
        for modifier in modifiers {
            let result = key("", keyCode: Int64(kVK_Escape), flags: modifier)
            XCTAssertTrue(
                result != nil,
                "Escape with modifier \(modifier.rawValue) must not be intercepted"
            )
        }
        XCTAssertEqual(probe.callCount, 0)
    }

    func testBareEscapeWithCapsLockOrNonCoalescedStillIntercepts() {
        let probe = EscapeProbe(returning: true)
        engine.onEscapeKey = { probe.handle() }

        XCTAssertNil(key("", keyCode: Int64(kVK_Escape), flags: .maskAlphaShift))
        XCTAssertNil(key("", keyCode: Int64(kVK_Escape), flags: .maskNonCoalesced))
        XCTAssertEqual(probe.callCount, 2)
    }

    func testBareEscapeStillFiresWhenExpansionIsDisabled() {
        let probe = EscapeProbe(returning: true)
        engine.onEscapeKey = { probe.handle() }

        engine.lock.lock()
        engine._isEnabled = false
        engine.lock.unlock()

        let result = key("", keyCode: Int64(kVK_Escape))

        XCTAssertNil(result, "Escape must still cancel voice dictation when expansion is disabled")
        XCTAssertEqual(probe.callCount, 1)
    }

    func testBareEscapeStillFiresWhenMatchingIsSuspended() {
        let probe = EscapeProbe(returning: true)
        engine.onEscapeKey = { probe.handle() }

        let suspension = engine.suspendMatching(reason: "test")
        defer { suspension.release() }

        let result = key("", keyCode: Int64(kVK_Escape))

        XCTAssertNil(result, "Escape must still fire while snippet matching is suspended")
        XCTAssertEqual(probe.callCount, 1)
    }

    func testBareEscapeStillFiresDuringSecureInput() {
        let probe = EscapeProbe(returning: true)
        engine.onEscapeKey = { probe.handle() }

        engine.liveSecureInputProbe = { true }
        engine.lock.lock()
        engine._isSecureInputActive = true
        engine.lock.unlock()

        let result = key("", keyCode: Int64(kVK_Escape))

        XCTAssertNil(result, "Escape must still fire during Secure Input")
        XCTAssertEqual(probe.callCount, 1)
    }

    func testSyntheticAndExpandingEscapeAreNotIntercepted() {
        let probe = EscapeProbe(returning: true)
        engine.onEscapeKey = { probe.handle() }

        XCTAssertTrue(key("", keyCode: Int64(kVK_Escape), synthetic: true) != nil)
        XCTAssertEqual(probe.callCount, 0, "synthetic Escape must not invoke onEscapeKey")

        engine.lock.lock()
        engine._isExpanding = true
        engine.lock.unlock()
        defer { _ = abandonExpansion() }

        _ = key("", keyCode: Int64(kVK_Escape))
        XCTAssertEqual(probe.callCount, 0, "Escape during an active expansion must not invoke onEscapeKey")
    }

    // MARK: - Passive overlay Tab/Esc/mouse-down interception

    private final class PassiveEventProbe: @unchecked Sendable {
        private let lock = UnfairLock()
        private var _events: [EventTapEngine.PassiveOverlayKeyEvent] = []
        private let consumeKeys: Bool

        init(consumeKeys: Bool) {
            self.consumeKeys = consumeKeys
        }

        var events: [EventTapEngine.PassiveOverlayKeyEvent] {
            lock.withLock { _events }
        }

        func handle(_ event: EventTapEngine.PassiveOverlayKeyEvent) -> Bool {
            lock.withLock { _events.append(event) }
            guard consumeKeys else { return false }
            return event == .acceptTab || event == .dismissEscape
        }
    }

    func testPassiveOverlayInterceptsBareTabAndBareEscapeWithoutLeaking() {
        let probe = PassiveEventProbe(consumeKeys: true)
        engine.onPassiveOverlayEvent = { probe.handle($0) }

        let tabResult = key("\t", keyCode: Int64(kVK_Tab))
        XCTAssertNil(tabResult, "bare Tab must be swallowed when passive overlay accepts")

        let escResult = key("", keyCode: Int64(kVK_Escape))
        XCTAssertNil(escResult, "bare Escape must be swallowed when passive overlay dismisses")

        XCTAssertEqual(probe.events, [.acceptTab, .dismissEscape])
    }

    func testPassiveOverlayClearsOnMouseDownAndNonAcceptingKeysWithoutSwallowing() {
        let probe = PassiveEventProbe(consumeKeys: false)
        engine.onPassiveOverlayEvent = { probe.handle($0) }

        let letterResult = key("a", keyCode: Int64(kVK_ANSI_A))
        XCTAssertNotNil(letterResult, "non-accepting keystrokes must pass through to the host app")

        let modifiedTab = key("\t", keyCode: Int64(kVK_Tab), flags: .maskShift)
        XCTAssertNotNil(modifiedTab, "Shift-Tab must not be swallowed by passive overlay")

        if let mouseEvent = CGEvent(
            mouseEventSource: nil,
            mouseType: .leftMouseDown,
            mouseCursorPosition: .zero,
            mouseButton: .left
        ) {
            let mouseResult = engine.handleTapEvent(type: .leftMouseDown, event: mouseEvent)
            XCTAssertNotNil(mouseResult, "mouse down must pass through while clearing passive overlay")
        }

        XCTAssertEqual(probe.events, [.dismissOtherKey, .dismissOtherKey, .dismissMouseDown])
    }
}
