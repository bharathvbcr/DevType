import BenchmarkTestSupport
import Carbon.HIToolbox
import CoreGraphics
import Foundation
import XCTest
@testable import ExpanderEngine

/// Headless release benchmarks for `EventTapEngine.handleTapEvent` dead-key composition paths:
/// zero-length dead keys followed by composed characters, chained dead keys, delete cancellations,
/// and 2.0-second timeout resets driven via `EventTapEngine.now` without wall-clock sleeps.
final class DeadKeyTapBenchmarkTests: XCTestCase {
    private enum Ceiling {
        static let composedSequence1000Ms: Double = 45
        static let chainedAndDeleteCancel1000Ms: Double = 45
        static let timeoutResetVirtualClock1000Ms: Double = 45
    }

    private static let benchmarkSuite = "DeadKeyTapBenchmarkTests"

    private func makeIsolatedEngine() -> EventTapEngine {
        let engine = EventTapEngine()
        engine.typeAheadReplayPoster = { _ in }
        engine.swallowedKeyPoster = { _ in }
        engine.liveSecureInputProbe = { false }
        engine.snippets = [
            SnippetModel(
                title: "Non-matching benchmark trigger",
                triggerKeyword: ";deadkeybench",
                replacementText: "Should not expand during dead-key tap benchmark",
                isCaseSensitive: false,
                requireWordBoundary: false
            )
        ]

        // Drain any async startup observers on main before staging cached frontmost context.
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02))
        engine.contextLock.lock()
        engine._frontmostContext = EventTapEngine.FrontmostContext(
            bundleID: "com.example.deadkeybench",
            processID: 4_343,
            executablePath: "/Applications/DeadKeyBench.app/Contents/MacOS/DeadKeyBench",
            windowTitle: "DeadKey Benchmark",
            isMuted: false,
            isTerminal: false
        )
        engine.contextLock.unlock()
        engine.pipeline.clearLastExpansion()
        return engine
    }

    private func makeKeyEvent(
        source: CGEventSource?,
        unicode: String,
        keyCode: CGKeyCode,
        flags: CGEventFlags = []
    ) throws -> CGEvent {
        let event = try XCTUnwrap(
            CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: true)
        )
        event.flags = flags
        // A nil string leaves the event reporting the layout's own character (Option-E reads back
        // as "e"), which is not a dead key. A zero-length string needs a real pointer.
        let units = unicode.isEmpty ? [UniChar(0)] : Array(unicode.utf16)
        units.withUnsafeBufferPointer {
            event.keyboardSetUnicodeString(
                stringLength: unicode.isEmpty ? 0 : units.count,
                unicodeString: $0.baseAddress
            )
        }
        var length = 0
        event.keyboardGetUnicodeString(maxStringLength: 0, actualStringLength: &length, unicodeString: nil)
        XCTAssertEqual(length, unicode.utf16.count, "The event must carry exactly the requested characters")
        return event
    }

    func testDeadKeyComposedSequence1000() throws {
        try BenchmarkGate.requireBenchMode()
        let engine = makeIsolatedEngine()
        var currentTime = Date(timeIntervalSince1970: 10_000)
        engine.now = { currentTime }

        let source = CGEventSource(stateID: .privateState)
        let deadKey = try makeKeyEvent(
            source: source,
            unicode: "",
            keyCode: CGKeyCode(kVK_ANSI_E),
            flags: .maskAlternate
        )
        let composedChar = try makeKeyEvent(
            source: source,
            unicode: "\u{00E9}",
            keyCode: CGKeyCode(kVK_ANSI_E)
        )

        var handled = 0
        BenchmarkGate.assertWithin(
            "Dead-key tap composed sequence x1000",
            metricID: "dead_key_tap.composed_sequence_1000",
            suite: Self.benchmarkSuite,
            ceilingMs: Ceiling.composedSequence1000Ms
        ) {
            engine.resetBuffer()
            currentTime = Date(timeIntervalSince1970: 10_000)
            let baseTimestamp = DispatchTime.now().uptimeNanoseconds
            var localHandled = 0
            for pairIndex in 0..<500 {
                let ts = baseTimestamp &+ UInt64(pairIndex) &* 2_000
                deadKey.timestamp = CGEventTimestamp(ts)
                if engine.handleTapEvent(type: .keyDown, event: deadKey) != nil {
                    localHandled += 1
                }
                currentTime = currentTime.addingTimeInterval(0.15)
                composedChar.timestamp = CGEventTimestamp(ts &+ 1_000)
                if engine.handleTapEvent(type: .keyDown, event: composedChar) != nil {
                    localHandled += 1
                }
            }
            handled = localHandled
        }

        XCTAssertEqual(handled, 1_000)
        XCTAssertFalse(engine.lock.withLock { engine.deadKeyComposition.isPending })
    }

    func testDeadKeyChainedAndDeleteCancel1000() throws {
        try BenchmarkGate.requireBenchMode()
        let engine = makeIsolatedEngine()
        var currentTime = Date(timeIntervalSince1970: 20_000)
        engine.now = { currentTime }

        let source = CGEventSource(stateID: .privateState)
        let deadKey = try makeKeyEvent(
            source: source,
            unicode: "",
            keyCode: CGKeyCode(kVK_ANSI_E),
            flags: .maskAlternate
        )
        let deleteKey = try makeKeyEvent(
            source: source,
            unicode: "\u{7F}",
            keyCode: CGKeyCode(kVK_Delete)
        )

        var handled = 0
        BenchmarkGate.assertWithin(
            "Dead-key tap chained + delete cancel x1000",
            metricID: "dead_key_tap.chained_and_delete_cancel_1000",
            suite: Self.benchmarkSuite,
            ceilingMs: Ceiling.chainedAndDeleteCancel1000Ms
        ) {
            engine.resetBuffer()
            currentTime = Date(timeIntervalSince1970: 20_000)
            let baseTimestamp = DispatchTime.now().uptimeNanoseconds
            var localHandled = 0
            for cycle in 0..<250 {
                let ts = baseTimestamp &+ UInt64(cycle) &* 4_000
                // Chained dead key: dead -> dead (clears ringBuffer)
                deadKey.timestamp = CGEventTimestamp(ts)
                if engine.handleTapEvent(type: .keyDown, event: deadKey) != nil {
                    localHandled += 1
                }
                currentTime = currentTime.addingTimeInterval(0.05)
                deadKey.timestamp = CGEventTimestamp(ts &+ 1_000)
                if engine.handleTapEvent(type: .keyDown, event: deadKey) != nil {
                    localHandled += 1
                }
                // Delete cancellation: dead -> backspace (clears ringBuffer)
                currentTime = currentTime.addingTimeInterval(0.05)
                deadKey.timestamp = CGEventTimestamp(ts &+ 2_000)
                if engine.handleTapEvent(type: .keyDown, event: deadKey) != nil {
                    localHandled += 1
                }
                currentTime = currentTime.addingTimeInterval(0.05)
                deleteKey.timestamp = CGEventTimestamp(ts &+ 3_000)
                if engine.handleTapEvent(type: .keyDown, event: deleteKey) != nil {
                    localHandled += 1
                }
            }
            handled = localHandled
        }

        XCTAssertEqual(handled, 1_000)
        XCTAssertFalse(engine.lock.withLock { engine.deadKeyComposition.isPending })
    }

    func testDeadKeyTimeoutResetVirtualClock1000() throws {
        try BenchmarkGate.requireBenchMode()
        let engine = makeIsolatedEngine()
        var currentTime = Date(timeIntervalSince1970: 30_000)
        engine.now = { currentTime }

        let source = CGEventSource(stateID: .privateState)
        let deadKey = try makeKeyEvent(
            source: source,
            unicode: "",
            keyCode: CGKeyCode(kVK_ANSI_E),
            flags: .maskAlternate
        )
        let literalChar = try makeKeyEvent(
            source: source,
            unicode: "a",
            keyCode: CGKeyCode(kVK_ANSI_A)
        )
        let timeoutStep = EventTapEngine.DeadKeyCompositionState.defaultTimeout + 0.5

        var handled = 0
        BenchmarkGate.assertWithin(
            "Dead-key tap 2.0s timeout reset (virtual clock) x1000",
            metricID: "dead_key_tap.timeout_reset_virtual_clock_1000",
            suite: Self.benchmarkSuite,
            ceilingMs: Ceiling.timeoutResetVirtualClock1000Ms
        ) {
            engine.resetBuffer()
            currentTime = Date(timeIntervalSince1970: 30_000)
            let baseTimestamp = DispatchTime.now().uptimeNanoseconds
            var localHandled = 0
            for pairIndex in 0..<500 {
                let ts = baseTimestamp &+ UInt64(pairIndex) &* 2_000
                deadKey.timestamp = CGEventTimestamp(ts)
                if engine.handleTapEvent(type: .keyDown, event: deadKey) != nil {
                    localHandled += 1
                }
                currentTime = currentTime.addingTimeInterval(timeoutStep)
                literalChar.timestamp = CGEventTimestamp(ts &+ 1_000)
                if engine.handleTapEvent(type: .keyDown, event: literalChar) != nil {
                    localHandled += 1
                }
            }
            handled = localHandled
        }

        XCTAssertEqual(handled, 1_000)
        XCTAssertFalse(engine.lock.withLock { engine.deadKeyComposition.isPending })
        let remainingRing = engine.lock.withLock { String(engine.ringBuffer.makeArray()) }
        XCTAssertEqual(remainingRing, "a")
    }
}
