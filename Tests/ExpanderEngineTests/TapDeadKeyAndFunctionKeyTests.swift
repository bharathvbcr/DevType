import Carbon.HIToolbox
import Foundation
import XCTest
@testable import ExpanderEngine

/// End-to-end tap-callback and unit tests for dead-key composition tracking and F1-F20 resets.
final class TapDeadKeyAndFunctionKeyTests: TapEventTestCase {
    private static let allFunctionKeyCodes: [Int64] = [
        Int64(kVK_F1), Int64(kVK_F2), Int64(kVK_F3), Int64(kVK_F4), Int64(kVK_F5),
        Int64(kVK_F6), Int64(kVK_F7), Int64(kVK_F8), Int64(kVK_F9), Int64(kVK_F10),
        Int64(kVK_F11), Int64(kVK_F12), Int64(kVK_F13), Int64(kVK_F14), Int64(kVK_F15),
        Int64(kVK_F16), Int64(kVK_F17), Int64(kVK_F18), Int64(kVK_F19), Int64(kVK_F20)
    ]

    private func seedLastExpansion(pid: pid_t = 735) {
        pipeline.recordUndoExpansion(
            .init(
                erasePlan: ErasePlan(text: "expanded"),
                injectedText: "expanded",
                triggerText: "`slm",
                bundleID: "com.apple.Safari"
            ),
            target: .init(pid: pid, element: nil, range: nil)
        )
    }

    // MARK: - DeadKeyCompositionState unit transitions

    func testDeadKeyCompositionStateLifecycle() {
        var state = EventTapEngine.DeadKeyCompositionState()
        let t0 = Date(timeIntervalSince1970: 1_000)

        XCTAssertFalse(state.isPending)
        XCTAssertEqual(state.recordCommittedText(at: t0), .keepBuffer)
        XCTAssertEqual(state.recordDelete(), .keepBuffer)

        // Single dead key arms deadline.
        XCTAssertEqual(state.recordDeadKey(at: t0, timeout: 1.5), .armed)
        XCTAssertTrue(state.isPending)

        // Valid composed character within deadline preserves buffer and disarms.
        XCTAssertEqual(state.recordCommittedText(at: t0.addingTimeInterval(0.5)), .keepBuffer)
        XCTAssertFalse(state.isPending)

        // Timed-out dead key clears buffer on next character.
        XCTAssertEqual(state.recordDeadKey(at: t0, timeout: 1.5), .armed)
        XCTAssertEqual(state.recordCommittedText(at: t0.addingTimeInterval(2.0)), .clearBuffer)
        XCTAssertFalse(state.isPending)

        // Chained dead key clears buffer and disarms.
        XCTAssertEqual(state.recordDeadKey(at: t0, timeout: 1.5), .armed)
        XCTAssertEqual(state.recordDeadKey(at: t0.addingTimeInterval(0.2), timeout: 1.5), .clearBuffer)
        XCTAssertFalse(state.isPending)

        // Backspace during composition clears buffer and disarms.
        XCTAssertEqual(state.recordDeadKey(at: t0, timeout: 1.5), .armed)
        XCTAssertEqual(state.recordDelete(), .clearBuffer)
        XCTAssertFalse(state.isPending)

        // Explicit reset disarms.
        XCTAssertEqual(state.recordDeadKey(at: t0, timeout: 1.5), .armed)
        state.reset()
        XCTAssertFalse(state.isPending)
    }

    // MARK: - Function keys F1-F20

    func testAllFunctionKeysF1ThroughF20ClearRingBufferAndLastExpansion() {
        for keyCode in Self.allFunctionKeyCodes {
            engine.resetBuffer()
            seedLastExpansion()
            XCTAssertNotNil(pipeline.lastExpansion)

            type("`sl")
            XCTAssertEqual(ring, "`sl")

            key("", keyCode: keyCode)

            XCTAssertEqual(ring, "", "Function keyCode \(keyCode) must clear ringBuffer")
            XCTAssertNil(pipeline.lastExpansion, "Function keyCode \(keyCode) must clear lastExpansion")

            type("m")
            XCTAssertFalse(hasHold, "Function keyCode \(keyCode) must break partial trigger")
            XCTAssertEqual(ring, "m")
        }
    }

    // MARK: - Dead-key tap callback paths

    func testDeadKeyImmediatelyDisarmsLastExpansionAndPreservesBufferForComposedCharacter() {
        var currentTime = Date(timeIntervalSince1970: 2_000)
        engine.now = { currentTime }
        engine.snippets = [
            prefixTriggerSnippet("`caf\u{00E9}"),
            prefixTriggerSnippet("`caf\u{00E9}s")
        ]

        seedLastExpansion()
        let claimed = pipeline.claimOperationForTesting()
        XCTAssertNotNil(pipeline.lastExpansion)

        type("`caf")
        XCTAssertEqual(ring, "`caf")

        // Dead key (e.g. Option+E) produces length == 0 on a .literal key.
        key("", keyCode: Int64(kVK_ANSI_E), flags: .maskAlternate)
        XCTAssertNil(pipeline.lastExpansion, "Dead key must disarm blind undo immediately")
        XCTAssertFalse(
            pipeline.operationIsCurrentForTesting(claimed.operation, revision: claimed.revision),
            "Dead key must notify bypassed real key"
        )
        XCTAssertEqual(ring, "`caf", "Single pending dead key must keep ringBuffer intact")

        // Composed character commits within timeout window.
        currentTime = currentTime.addingTimeInterval(0.3)
        key("\u{00E9}", keyCode: Int64(kVK_ANSI_E))

        XCTAssertEqual(ring, "`caf\u{00E9}")
        XCTAssertTrue(hasHold, "Trigger ending with composed accented character must still match")
    }

    func testDeadKeyBeforeTriggerAllowsFollowingTriggerToMatch() {
        var currentTime = Date(timeIntervalSince1970: 2_100)
        engine.now = { currentTime }

        // User types accented word right before a trigger without an extra delimiter.
        key("", keyCode: Int64(kVK_ANSI_E), flags: .maskAlternate)
        currentTime = currentTime.addingTimeInterval(0.2)
        key("\u{00E9}", keyCode: Int64(kVK_ANSI_E))
        type("`slm")

        XCTAssertEqual(ring, "\u{00E9}`slm")
        XCTAssertTrue(hasHold, "Trigger typed immediately after composed accented character must match")
    }

    func testTimedOutDeadKeyClearsRingBufferBeforeNextCharacter() {
        var currentTime = Date(timeIntervalSince1970: 2_200)
        engine.now = { currentTime }

        type("`sl")
        key("", keyCode: Int64(kVK_ANSI_E), flags: .maskAlternate)
        XCTAssertEqual(ring, "`sl")

        // Advance past DeadKeyCompositionState.defaultTimeout.
        currentTime = currentTime.addingTimeInterval(EventTapEngine.DeadKeyCompositionState.defaultTimeout + 0.5)
        type("m")

        XCTAssertFalse(hasHold, "Timed-out dead key must clear stale pre-dead-key buffer")
        XCTAssertEqual(ring, "m")
    }

    func testChainedDeadKeysClearRingBuffer() {
        var currentTime = Date(timeIntervalSince1970: 2_300)
        engine.now = { currentTime }

        type("`sl")
        key("", keyCode: Int64(kVK_ANSI_E), flags: .maskAlternate)
        XCTAssertEqual(ring, "`sl")

        currentTime = currentTime.addingTimeInterval(0.1)
        key("", keyCode: Int64(kVK_ANSI_E), flags: .maskAlternate)
        XCTAssertEqual(ring, "", "Second dead key before commit must clear ringBuffer")

        type("m")
        XCTAssertFalse(hasHold)
        XCTAssertEqual(ring, "m")
    }

    func testMouseClickOrResetKeyClearsPendingDeadKeyState() {
        let currentTime = Date(timeIntervalSince1970: 2_400)
        engine.now = { currentTime }

        // Mouse click cancels pending dead key and clears ringBuffer.
        type("`sl")
        key("", keyCode: Int64(kVK_ANSI_E), flags: .maskAlternate)
        click()
        XCTAssertEqual(ring, "")
        XCTAssertFalse(engine.lock.withLock { engine.deadKeyComposition.isPending })

        // Function key cancels pending dead key and clears ringBuffer.
        type("`sl")
        key("", keyCode: Int64(kVK_ANSI_E), flags: .maskAlternate)
        key("", keyCode: Int64(kVK_F2))
        XCTAssertEqual(ring, "")
        XCTAssertFalse(engine.lock.withLock { engine.deadKeyComposition.isPending })
    }
}
