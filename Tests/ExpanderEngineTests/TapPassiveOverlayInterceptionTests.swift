import Carbon.HIToolbox
import XCTest
@testable import ExpanderEngine

private final class PassiveKeyProbe: @unchecked Sendable {
    private let lock = UnfairLock()
    private var _events: [(keyCode: Int64, flags: CGEventFlags, isAutorepeat: Bool)] = []
    private var _mouseDownCount = 0
    private let decisionProvider: @Sendable (Int64, CGEventFlags, Bool) -> PassiveOverlayKeyDecision

    init(
        decisionProvider: @escaping @Sendable (Int64, CGEventFlags, Bool) -> PassiveOverlayKeyDecision
    ) {
        self.decisionProvider = decisionProvider
    }

    var events: [(keyCode: Int64, flags: CGEventFlags, isAutorepeat: Bool)] {
        lock.withLock { _events }
    }

    var mouseDownCount: Int {
        lock.withLock { _mouseDownCount }
    }

    func handleKey(
        keyCode: Int64,
        flags: CGEventFlags,
        isAutorepeat: Bool
    ) -> PassiveOverlayKeyDecision {
        lock.withLock { _events.append((keyCode, flags, isAutorepeat)) }
        return decisionProvider(keyCode, flags, isAutorepeat)
    }

    func handleMouseDown() {
        lock.withLock { _mouseDownCount += 1 }
    }
}

/// Verifies `EventTapEngine.onPassiveOverlayKey` and `onPassiveOverlayMouseDown` in `handleTapEvent`.
final class TapPassiveOverlayInterceptionTests: TapEventTestCase {

    override func tearDown() {
        engine.onPassiveOverlayKey = nil
        engine.onPassiveOverlayMouseDown = nil
        super.tearDown()
    }

    func testBareTabConsumesEventWhenPassiveHookReturnsConsume() {
        let probe = PassiveKeyProbe { keyCode, flags, isAutorepeat in
            let bare = !isAutorepeat && flags.isDisjoint(with: [.maskCommand, .maskAlternate, .maskControl, .maskShift])
            return (bare && keyCode == 48) ? .consume : .passThrough
        }
        engine.onPassiveOverlayKey = { keyCode, flags, isAutorepeat in
            probe.handleKey(keyCode: keyCode, flags: flags, isAutorepeat: isAutorepeat)
        }

        type("`sl")
        XCTAssertEqual(ring, "`sl")

        let result = key("\t", keyCode: Int64(kVK_Tab))
        XCTAssertNil(result, "bare Tab must be swallowed when passive overlay consumes it")
        XCTAssertEqual(ring, "", "consumed Tab must reset the expansion buffer")
        XCTAssertEqual(probe.events.last?.keyCode, 48)
    }

    func testBareEscapeConsumesEventWithoutLeakingToHostApp() {
        let probe = PassiveKeyProbe { keyCode, flags, isAutorepeat in
            let bare = !isAutorepeat && flags.isDisjoint(with: [.maskCommand, .maskAlternate, .maskControl, .maskShift])
            return (bare && keyCode == 53) ? .consume : .ignore
        }
        engine.onPassiveOverlayKey = { keyCode, flags, isAutorepeat in
            probe.handleKey(keyCode: keyCode, flags: flags, isAutorepeat: isAutorepeat)
        }

        let result = key("", keyCode: Int64(kVK_Escape))
        XCTAssertNil(result, "bare Esc must be swallowed when passive overlay consumes it")
        XCTAssertEqual(probe.events.count, 1)
    }

    func testNonAcceptingKeyPassesThroughAndPreservesTypingAndMatching() {
        let probe = PassiveKeyProbe { _, _, _ in .passThrough }
        engine.onPassiveOverlayKey = { keyCode, flags, isAutorepeat in
            probe.handleKey(keyCode: keyCode, flags: flags, isAutorepeat: isAutorepeat)
        }

        let result = key("a", keyCode: Int64(kVK_ANSI_A))
        XCTAssertNotNil(result, "non-accepting keystrokes must pass through to the host app")
        XCTAssertEqual(ring, "a", "non-accepting keystrokes must continue feeding snippet matching")
        XCTAssertEqual(probe.events.count, 1)
    }

    func testMouseDownNotifiesPassiveOverlayHook() {
        let probe = PassiveKeyProbe { _, _, _ in .ignore }
        engine.onPassiveOverlayMouseDown = { probe.handleMouseDown() }

        let event = CGEvent(
            mouseEventSource: nil,
            mouseType: .leftMouseDown,
            mouseCursorPosition: CGPoint(x: 100, y: 100),
            mouseButton: .left
        )
        XCTAssertNotNil(event)
        if let event {
            _ = engine.handleTapEvent(type: .leftMouseDown, event: event)
        }
        XCTAssertEqual(probe.mouseDownCount, 1)
    }
}
