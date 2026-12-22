import AppKit
import BenchmarkTestSupport
import Carbon.HIToolbox
import CoreGraphics
import Foundation
import XCTest
@testable import ExpanderEngine
@testable import InjectionTestSupport

/// Dedicated benchmarks and stage telemetry checks for multi-segment `%key:` expansions
/// (`MacroRenderer.expand` segmentation and `TextInjectionPipeline.executeMultiSegmentExpansion`).
///
/// - Tier 1 tests run on every CI build with `DEVTYPE_BENCH` unset.
/// - Tier 2 tests require `DEVTYPE_BENCH=1` and emit `DEVTYPE_BENCH_RESULT` JSON metrics.
final class MultiSegmentExpansionBenchmarkTests: XCTestCase {
    private enum Ceiling {
        static let tabForm3FieldsMs: Double = 800
        // Nine pasted segments at about 222 ms each, nearly all of it InjectTiming's deliberate
        // paste and focus settles: 2,001 ms on the hosted xcode-27 image, 2026-12-22.
        static let keySequence8SegmentsMs: Double = 2_500
    }

    private static let benchmarkSuite = "MultiSegmentExpansionBenchmarkTests"

    // MARK: - Helpers

    private static func makeKeyTemplate(keyCount: Int) -> String {
        var parts: [String] = []
        parts.reserveCapacity(keyCount + 1)
        for index in 0...keyCount {
            parts.append("field_\(index)")
        }
        return parts.joined(separator: "%key:tab%")
    }

    private final class HeadlessMultiSegmentDriver {
        let harness: InjectionHarness
        let engine: EventTapEngine

        init(snippets: [SnippetModel], bundleID: String = "dev.devtype.multiseg-bench") throws {
            harness = try InjectionHarness()
            harness.frontmostBundleID = bundleID
            harness.page.values[harness.page.key(harness.field)] = ""
            harness.page.selections[harness.page.key(harness.field)] = NSRange(location: 0, length: 0)

            engine = EventTapEngine()
            engine.pipeline = harness.pipeline
            engine.snippets = snippets
            engine.typeAheadReplayPoster = { _ in }
            engine.swallowedKeyPoster = { _ in }
            engine.liveSecureInputProbe = { [weak harness] in harness?.secureInput ?? false }

            var env = EventTapEngine.ExpansionEnvironment()
            env.permissionSnapshot = { [weak harness] in
                PermissionSnapshot(
                    canListenTap: true,
                    canUseAX: harness?.trusted ?? false,
                    canPostEvents: harness?.canPostEvents ?? false
                )
            }
            env.queryFocusedElement = { [weak harness] _ in
                guard let focused = harness?.page.focused else { return .missing }
                return .available(focused)
            }
            env.evaluateExpandGate = { [weak harness] canUseAX, _, focus in
                let allowed = canUseAX && harness?.trusted == true
                let reason = allowed ? "ok" : "AXIsProcessTrusted false — expand blocked (fail-closed)"
                let snapshot = DiagnosticReport.ExpandGateSnapshot(
                    canUseAX: canUseAX,
                    axTrusted: harness?.trusted ?? false,
                    focusedAvailable: focus.element != nil,
                    isSecureField: false,
                    hasIMEMarkedText: false,
                    shouldBlockExpand: !allowed,
                    blockReason: reason,
                    focusedRole: focus.element.flatMap { harness?.page.roles[harness?.page.key($0) ?? ""] }
                )
                return AXContextChecker.ExpandGateDecision(
                    shouldBlock: !allowed,
                    reason: reason,
                    snapshot: snapshot,
                    focus: focus
                )
            }
            env.secureInputActive = { [weak harness] in harness?.secureInput ?? false }
            env.clipboardString = { "clipboard-value" }
            env.frontmostPID = { [weak harness] in harness?.frontmostPID }
            env.isFrontmostShellLikeContext = { _ in false }
            env.focusRetry = AXSettleRetry(
                isMainThread: { true },
                sleep: { _ in },
                scheduleOnMain: { _, work in work() }
            )
            env.telemetry = harness.telemetry
            env.recordInjectOutcome = { _, _, _ in }
            engine.expansionEnvironment = env

            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02))
            engine.contextLock.lock()
            engine._frontmostContext = EventTapEngine.FrontmostContext(
                bundleID: bundleID,
                processID: harness.frontmostPID,
                isMuted: false,
                isTerminal: false
            )
            engine.contextLock.unlock()
        }

        deinit {
            engine.heldCoordinator.cancelAll(reason: .bufferReset)
            harness.pipeline.cancelCurrentInjection()
        }

        @discardableResult
        func expand(trigger: String, timeout: TimeInterval = 5.0) -> Bool {
            harness.page.values[harness.page.key(harness.field)] = ""
            harness.page.selections[harness.page.key(harness.field)] = NSRange(location: 0, length: 0)
            engine.resetBuffer()

            let beforeTelemetryCount = harness.telemetry.recentStageLatencies().count

            for character in trigger {
                let text = String(character)
                let source = CGEventSource(stateID: .privateState)
                guard let event = CGEvent(
                    keyboardEventSource: source,
                    virtualKey: 0,
                    keyDown: true
                ) else {
                    XCTFail("Failed to construct synthetic CGEvent")
                    return false
                }
                let units = Array(text.utf16)
                units.withUnsafeBufferPointer {
                    event.keyboardSetUnicodeString(stringLength: units.count, unicodeString: $0.baseAddress)
                }
                event.timestamp = CGEventTimestamp(DispatchTime.now().uptimeNanoseconds)
                let passedThrough = engine.handleTapEvent(type: .keyDown, event: event)
                if passedThrough != nil {
                    harness.page.insert(text, into: harness.field)
                }
            }

            let deadline = Date(timeIntervalSinceNow: timeout)
            while harness.telemetry.recentStageLatencies().count <= beforeTelemetryCount
                || engine.isExpanding, Date() < deadline {
                RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.005))
            }
            return !engine.isExpanding && harness.telemetry.recentStageLatencies().count > beforeTelemetryCount
        }
    }

    // MARK: - Tier 1: Always-on scaling and stage telemetry checks

    func testAlgorithmicMultiSegmentMacroExpansionScalesSubQuadratically() {
        let baseTemplate = Self.makeKeyTemplate(keyCount: 4)
        let scaledTemplate = Self.makeKeyTemplate(keyCount: 16)

        let growth = BenchmarkGate.growthMinimums(rounds: 5, base: baseTemplate, scaled: scaledTemplate) { template in
            for _ in 0..<250 {
                let expanded = MacroRenderer.expand(content: template)
                XCTAssertTrue(expanded.hasInlineKey)
            }
        }
        let ratio = growth.scaled / growth.base
        XCTAssertLessThan(
            ratio,
            10.0,
            "4x inline %key: segment count must scale sub-quadratically (\(growth.base)s -> \(growth.scaled)s, ratio \(ratio)x)"
        )
    }

    func testExpansionTraceAccumulatesMultiSegmentPasteHoldAndInlineKeyWait() throws {
        var now: TimeInterval = 500.000
        let recorder = ExpansionTraceRecorder(tapMatchedAt: now, clock: { now })

        now = 500.005
        recorder.markAXGateCompleted()
        now = 500.007
        recorder.markClipboardReadCompleted()
        now = 500.010
        recorder.markMacroRenderCompleted()

        now = 500.012
        recorder.beginErase()
        now = 500.022
        recorder.endErase()

        // Segment 1 text paste + key wait
        now = 500.024
        recorder.beginPasteHold()
        now = 500.044
        recorder.endPasteHold()
        now = 500.045
        recorder.beginInlineKeyWait()
        now = 500.075
        recorder.endInlineKeyWait()

        // Segment 2 text paste + key wait
        now = 500.076
        recorder.beginPasteHold()
        now = 500.106
        recorder.endPasteHold()
        now = 500.107
        recorder.beginInlineKeyWait()
        now = 500.147
        recorder.endInlineKeyWait()

        // Segment 3 text paste
        now = 500.148
        recorder.beginPasteHold()
        now = 500.168
        recorder.endPasteHold()

        now = 500.170
        let durations = try XCTUnwrap(recorder.finishDelivery())
        XCTAssertEqual(durations.erase, 0.010, accuracy: 1e-6)
        XCTAssertEqual(durations.pasteHold, 0.070, accuracy: 1e-6)
        XCTAssertEqual(durations.inlineKeyWait, 0.070, accuracy: 1e-6)
        XCTAssertEqual(durations.total, 0.170, accuracy: 1e-6)
        XCTAssertEqual(durations.componentSum, durations.total, accuracy: 1e-6)
    }

    func testMultiSegmentExpansionRecordsStageTelemetryAndReconcilesTotal() throws {
        let secretBody = "CONFIDENTIAL_FORM_VALUE_7731"
        let snippet = SnippetModel(
            title: "Form Fill",
            triggerKeyword: ";mform",
            replacementText: "\(secretBody)%key:tab%SecondField%key:tab%ThirdField",
            isCaseSensitive: false,
            requireWordBoundary: false
        )
        let driver = try HeadlessMultiSegmentDriver(snippets: [snippet], bundleID: "com.example.multiseg")
        XCTAssertTrue(driver.expand(trigger: ";mform"))

        let recorded = try XCTUnwrap(driver.harness.telemetry.recentStageLatencies().last)
        XCTAssertEqual(recorded.bundleID, "com.example.multiseg")
        XCTAssertGreaterThanOrEqual(recorded.durations.erase, 0)
        XCTAssertGreaterThanOrEqual(recorded.durations.pasteHold, 0)
        XCTAssertGreaterThan(recorded.durations.inlineKeyWait, 0)
        XCTAssertGreaterThan(recorded.durations.total, 0)
        XCTAssertEqual(
            recorded.durations.componentSum,
            recorded.durations.total,
            accuracy: 0.001,
            "Multi-segment stage durations must reconcile with total elapsed time"
        )

        let projection = driver.harness.telemetry.diagnosticSummaryProjection()
        let rendered = projection.retainedLines.joined(separator: "\n")
        XCTAssertTrue(rendered.contains("inlineKeyWait="), rendered)
        XCTAssertFalse(rendered.contains(secretBody), "Diagnostic report must never leak snippet content")
        XCTAssertFalse(rendered.contains(";mform"), "Diagnostic report must never leak trigger text")
    }

    // MARK: - Tier 2: Release benchmark gate (DEVTYPE_BENCH=1)

    func testBenchMultiSegment3FieldTabExpansion() throws {
        try BenchmarkGate.requireBenchMode()
        let snippet = SnippetModel(
            title: "3-Field Form",
            triggerKeyword: ";tab3",
            replacementText: "Alice%key:tab%alice@example.com%key:tab%Engineering",
            isCaseSensitive: false,
            requireWordBoundary: false
        )
        let driver = try HeadlessMultiSegmentDriver(snippets: [snippet], bundleID: "com.example.tab3")

        BenchmarkGate.assertWithin(
            "Multi-segment 3-field %key:tab% form expansion",
            metricID: "multi_segment.tab_form_3_fields",
            suite: Self.benchmarkSuite,
            ceilingMs: Ceiling.tabForm3FieldsMs,
            warmup: 1,
            runs: 3
        ) {
            XCTAssertTrue(driver.expand(trigger: ";tab3"))
        }

        let recorded = try XCTUnwrap(driver.harness.telemetry.recentStageLatencies().last)
        XCTAssertGreaterThan(recorded.durations.inlineKeyWait, 0)
        XCTAssertEqual(recorded.durations.componentSum, recorded.durations.total, accuracy: 0.001)
    }

    func testBenchMultiSegment8KeySequenceExpansion() throws {
        try BenchmarkGate.requireBenchMode()
        let snippet = SnippetModel(
            title: "8-Key Sequence",
            triggerKeyword: ";key8",
            replacementText: Self.makeKeyTemplate(keyCount: 8),
            isCaseSensitive: false,
            requireWordBoundary: false
        )
        let driver = try HeadlessMultiSegmentDriver(snippets: [snippet], bundleID: "com.example.key8")

        BenchmarkGate.assertWithin(
            "Multi-segment 8-key %key:tab% sequence expansion",
            metricID: "multi_segment.key_sequence_8_segments",
            suite: Self.benchmarkSuite,
            ceilingMs: Ceiling.keySequence8SegmentsMs,
            warmup: 1,
            runs: 3
        ) {
            XCTAssertTrue(driver.expand(trigger: ";key8"))
        }

        let recorded = try XCTUnwrap(driver.harness.telemetry.recentStageLatencies().last)
        XCTAssertGreaterThan(recorded.durations.inlineKeyWait, 0)
        XCTAssertEqual(recorded.durations.componentSum, recorded.durations.total, accuracy: 0.001)
    }
}
