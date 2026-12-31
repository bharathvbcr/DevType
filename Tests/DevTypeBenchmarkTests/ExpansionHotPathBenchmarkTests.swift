import AppKit
import BenchmarkTestSupport
import Carbon.HIToolbox
import CoreGraphics
import XCTest
@testable import ExpanderEngine
@testable import InjectionTestSupport

/// Headless end-to-end benchmarks, deterministic wait-budget assertions, and stage latency
/// telemetry tests covering the full `EventTapEngine.handleTapEvent` → `performDeferredExpand` →
/// `TextInjectionPipeline` → `PasteboardBroker` → `InjectTelemetryLog` hot path.
///
/// The five `DEVTYPE_BENCH=1` scenarios drive the real engine and pipeline against an isolated
/// `InjectionHarness` + `EventTapEngine.ExpansionEnvironment` with zero TCC prompts, zero live
/// WindowServer focus, and zero user pasteboard side effects.
final class ExpansionHotPathBenchmarkTests: XCTestCase {
    /// Tightened ceilings in milliseconds for the five headless end-to-end scenarios.
    /// Each scenario includes the pipeline's real scheduled settles (`prePasteSettleDelay`,
    /// `cmdVModifierGap` × 2, `pasteDeliverySettleDelay`, and backspace settles), plus calibrated
    /// headroom so release runs pass cleanly while genuine regressions fail the gate.
    private enum Ceiling {
        static let plainTextExpansionMs: Double = 250
        static let macroHeavyExpansionMs: Double = 280
        static let markdownRTFExpansionMs: Double = 320
        static let largeLibraryExpansionMs: Double = 300
        static let backToBackBoardHoldOffMs: Double = 550
        static let imageAttachmentExpansionMs: Double = 950
        static let multiSegmentKeyExpansionMs: Double = 650
        static let rtfdWithImageExpansionMs: Double = 950
        static let aliasDenseLibraryExpansionMs: Double = 320
    }

    private static let benchmarkSuite = "ExpansionHotPathBenchmarkTests"

    // MARK: - Headless end-to-end harness

    final class HeadlessExpansionDriver {
        let harness: InjectionHarness
        let engine: EventTapEngine
        var clipboardText: String = "clipboard-value"
        var artificialGateDelay: TimeInterval = 0

        init(snippets: [SnippetModel], bundleID: String = "dev.devtype.headless-bench") throws {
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
            env.queryFocusedElement = { [weak harness, weak self] _ in
                if let delay = self?.artificialGateDelay, delay > 0 {
                    Thread.sleep(forTimeInterval: delay)
                }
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
            env.clipboardString = { [weak self] in self?.clipboardText }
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

            // Drain any async startup observers on main before staging frontmost context.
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

        /// Types `trigger` into the scripted field and tap callback, then pumps the main run loop
        /// until the expansion finishes or `timeout` expires.
        @discardableResult
        func expand(trigger: String, resetField: Bool = true, timeout: TimeInterval = 3.0) -> Bool {
            if resetField {
                harness.page.values[harness.page.key(harness.field)] = ""
                harness.page.selections[harness.page.key(harness.field)] = NSRange(location: 0, length: 0)
            }
            engine.resetBuffer()

            var completed = false
            let previousHandler = engine.onExpansionSucceeded
            engine.onExpansionSucceeded = { _ in
                completed = true
            }
            defer { engine.onExpansionSucceeded = previousHandler }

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
            while !completed || engine.isExpanding, Date() < deadline {
                RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.005))
            }
            return completed && !engine.isExpanding
        }

        /// Drives an image snippet expansion through `handleTapEvent` and waits until the pipeline
        /// posts the image paste chord, records stage telemetry, and clears `isExpanding`.
        @discardableResult
        func expandImage(trigger: String, resetField: Bool = true, timeout: TimeInterval = 5.0) -> Bool {
            if resetField {
                harness.page.values[harness.page.key(harness.field)] = ""
                harness.page.selections[harness.page.key(harness.field)] = NSRange(location: 0, length: 0)
            }
            engine.resetBuffer()

            let beforeTelemetryCount = harness.telemetry.recentStageLatencies().count
            let beforeChords = harness.chords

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
                || engine.isExpanding,
                Date() < deadline {
                RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.005))
            }
            return harness.chords > beforeChords
                && harness.telemetry.recentStageLatencies().count > beforeTelemetryCount
                && !engine.isExpanding
        }
    }

    private func makeOnePixelPNGData() throws -> Data {
        let pixels = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: 1,
            pixelsHigh: 1,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 4,
            bitsPerPixel: 32
        ))
        return try XCTUnwrap(pixels.representation(using: .png, properties: [:]))
    }

    private func makeRTFDDocumentWithEmbeddedImage(
        prefix: String,
        suffix: String
    ) throws -> NSAttributedString {
        let pngData = try makeOnePixelPNGData()
        let wrapper = FileWrapper(regularFileWithContents: pngData)
        wrapper.preferredFilename = "badge.png"
        let attachment = NSTextAttachment(fileWrapper: wrapper)
        let doc = NSMutableAttributedString()
        doc.append(NSAttributedString(
            string: prefix,
            attributes: [.font: NSFont.boldSystemFont(ofSize: 14)]
        ))
        doc.append(NSAttributedString(attachment: attachment))
        doc.append(NSAttributedString(
            string: suffix,
            attributes: [.font: NSFont.systemFont(ofSize: 13)]
        ))
        return doc
    }

    private func makeSnippet(
        title: String,
        trigger: String,
        triggerAliases: [String] = [],
        replacement: String,
        markdown: Bool = false
    ) -> SnippetModel {
        SnippetModel(
            title: title,
            triggerKeyword: trigger,
            triggerAliases: triggerAliases,
            replacementText: replacement,
            isCaseSensitive: false,
            requireWordBoundary: false,
            isPlainText: !markdown,
            contentFormat: markdown ? .markdown : .plainText
        )
    }

    // MARK: - Five headless DEVTYPE_BENCH=1 end-to-end scenarios

    func testScenario1PlainTextExpansion() throws {
        try BenchmarkGate.requireBenchMode()
        let snippet = makeSnippet(
            title: "Plain greeting",
            trigger: ";hi",
            replacement: "Hello from DevType!"
        )
        let driver = try HeadlessExpansionDriver(snippets: [snippet])

        BenchmarkGate.assertWithin(
            "E2E S1 plain text expansion",
            metricID: "expansion.s1_plain_text",
            suite: Self.benchmarkSuite,
            ceilingMs: Ceiling.plainTextExpansionMs,
            warmup: 1,
            runs: 3
        ) {
            XCTAssertTrue(driver.expand(trigger: ";hi"))
            XCTAssertEqual(
                driver.harness.page.value(of: driver.harness.field),
                "Hello from DevType!"
            )
        }
        XCTAssertFalse(driver.harness.telemetry.recentStageLatencies().isEmpty)
    }

    func testScenario2MacroHeavyExpansion() throws {
        try BenchmarkGate.requireBenchMode()
        let nested = makeSnippet(
            title: "Signature",
            trigger: ";sig",
            replacement: "Best regards, DevType Team"
        )
        let macro = makeSnippet(
            title: "Macro reply",
            trigger: ";reply",
            replacement: "Date: %Y-%m-%d | Clip: %clipboard | {{snippet:;sig}}"
        )
        let driver = try HeadlessExpansionDriver(snippets: [nested, macro])
        driver.clipboardText = "Ticket-42"

        BenchmarkGate.assertWithin(
            "E2E S2 macro-heavy expansion",
            metricID: "expansion.s2_macro_heavy",
            suite: Self.benchmarkSuite,
            ceilingMs: Ceiling.macroHeavyExpansionMs,
            warmup: 1,
            runs: 3
        ) {
            XCTAssertTrue(driver.expand(trigger: ";reply"))
            let value = driver.harness.page.value(of: driver.harness.field) ?? ""
            XCTAssertTrue(value.contains("Clip: Ticket-42"), value)
            XCTAssertTrue(value.contains("Best regards, DevType Team"), value)
        }
    }

    func testScenario3MarkdownRTFExpansion() throws {
        try BenchmarkGate.requireBenchMode()
        let markdown = makeSnippet(
            title: "Markdown release note",
            trigger: ";mdnote",
            replacement: "**Release Summary**\n\n- Fixed `AX` focus stall\n- Added _stage latency_ telemetry\n",
            markdown: true
        )
        let driver = try HeadlessExpansionDriver(snippets: [markdown])

        BenchmarkGate.assertWithin(
            "E2E S3 markdown RTF expansion",
            metricID: "expansion.s3_markdown_rtf",
            suite: Self.benchmarkSuite,
            ceilingMs: Ceiling.markdownRTFExpansionMs,
            warmup: 1,
            runs: 3
        ) {
            XCTAssertTrue(driver.expand(trigger: ";mdnote"))
            let value = driver.harness.page.value(of: driver.harness.field) ?? ""
            XCTAssertTrue(value.contains("Release Summary"), value)
        }
        let latest = try XCTUnwrap(driver.harness.telemetry.recentStageLatencies().last)
        XCTAssertGreaterThanOrEqual(latest.durations.rtfCompile, 0)
    }

    func testScenario4LargeLibraryTriggerMatchAndExpand() throws {
        try BenchmarkGate.requireBenchMode()
        var snippets = (0..<1_999).map { index in
            makeSnippet(
                title: "Snippet \(index)",
                trigger: ";trig\(index)",
                replacement: "Replacement text for snippet \(index)"
            )
        }
        snippets.append(makeSnippet(
            title: "Target",
            trigger: ";target",
            replacement: "Matched inside 2000-snippet library"
        ))
        let driver = try HeadlessExpansionDriver(snippets: snippets)

        BenchmarkGate.assertWithin(
            "E2E S4 2000-snippet library expansion",
            metricID: "expansion.s4_large_library_2000",
            suite: Self.benchmarkSuite,
            ceilingMs: Ceiling.largeLibraryExpansionMs,
            warmup: 1,
            runs: 3
        ) {
            XCTAssertTrue(driver.expand(trigger: ";target"))
            XCTAssertEqual(
                driver.harness.page.value(of: driver.harness.field),
                "Matched inside 2000-snippet library"
            )
        }
    }

    func testScenario5BackToBackExpansionWithBoardHoldOff() throws {
        try BenchmarkGate.requireBenchMode()
        let first = makeSnippet(title: "First", trigger: ";one", replacement: "First payload ")
        let second = makeSnippet(title: "Second", trigger: ";two", replacement: "Second payload")
        let driver = try HeadlessExpansionDriver(snippets: [first, second])

        BenchmarkGate.assertWithin(
            "E2E S5 back-to-back expansion",
            metricID: "expansion.s5_back_to_back_hold_off",
            suite: Self.benchmarkSuite,
            ceilingMs: Ceiling.backToBackBoardHoldOffMs,
            warmup: 1,
            runs: 3
        ) {
            XCTAssertTrue(driver.expand(trigger: ";one", resetField: true))
            XCTAssertTrue(driver.expand(trigger: ";two", resetField: false))
            XCTAssertEqual(
                driver.harness.page.value(of: driver.harness.field),
                "First payload Second payload"
            )
        }
    }

    func testScenario6ImageAttachmentExpansion() throws {
        try BenchmarkGate.requireBenchMode()
        let driver = try HeadlessExpansionDriver(snippets: [], bundleID: "com.example.image-bench")
        let pngData = try makeOnePixelPNGData()
        let savedFileName = try driver.harness.imageStore.save(data: pngData, preferredExtension: "png")
        let imageSnippet = SnippetModel(
            title: "Image fixture",
            triggerKeyword: ";img",
            replacementText: "",
            isCaseSensitive: false,
            requireWordBoundary: false,
            imagePath: savedFileName
        )
        driver.engine.snippets = [imageSnippet]

        BenchmarkGate.assertWithin(
            "E2E S6 image attachment expansion",
            metricID: "expansion.s6_image_attachment",
            suite: Self.benchmarkSuite,
            ceilingMs: Ceiling.imageAttachmentExpansionMs,
            warmup: 1,
            runs: 3
        ) {
            XCTAssertTrue(driver.expandImage(trigger: ";img"))
        }

        let recorded = try XCTUnwrap(driver.harness.telemetry.recentStageLatencies().last)
        XCTAssertEqual(recorded.bundleID, "com.example.image-bench")
        XCTAssertGreaterThanOrEqual(recorded.durations.imageLoad, 0)
        XCTAssertGreaterThanOrEqual(recorded.durations.erase, 0)
        XCTAssertGreaterThan(recorded.durations.pasteHold, 0)
        XCTAssertGreaterThan(recorded.durations.total, 0)
        XCTAssertEqual(
            recorded.durations.componentSum,
            recorded.durations.total,
            accuracy: 0.001,
            "Image expansion stage durations must reconcile with total elapsed time"
        )
    }

    func testScenario7MultiSegmentKeyExpansion() throws {
        try BenchmarkGate.requireBenchMode()
        let snippet = makeSnippet(
            title: "Multi-segment form",
            trigger: ";form",
            replacement: "Jane%key:tab%Doe"
        )
        let driver = try HeadlessExpansionDriver(
            snippets: [snippet],
            bundleID: "com.example.multi-segment-bench"
        )
        let elsewhereKey = driver.harness.page.key(driver.harness.elsewhere)
        driver.harness.page.values[elsewhereKey] = ""
        driver.harness.page.selections[elsewhereKey] = NSRange(location: 0, length: 0)
        driver.harness.onPostedKey = { harness, code in
            if code == kVK_Tab {
                harness.page.focused = harness.elsewhere
            }
        }

        BenchmarkGate.assertWithin(
            "E2E S7 multi-segment key expansion",
            metricID: "expansion.s7_multi_segment_key",
            suite: Self.benchmarkSuite,
            ceilingMs: Ceiling.multiSegmentKeyExpansionMs,
            warmup: 1,
            runs: 3
        ) {
            driver.harness.page.focused = driver.harness.field
            driver.harness.page.values[elsewhereKey] = ""
            driver.harness.page.selections[elsewhereKey] = NSRange(location: 0, length: 0)
            XCTAssertTrue(driver.expand(trigger: ";form", timeout: 5.0))
            XCTAssertEqual(driver.harness.page.value(of: driver.harness.field), "Jane")
            XCTAssertEqual(driver.harness.page.value(of: driver.harness.elsewhere), "Doe")
        }

        let recorded = try XCTUnwrap(driver.harness.telemetry.recentStageLatencies().last)
        XCTAssertEqual(recorded.bundleID, "com.example.multi-segment-bench")
        XCTAssertGreaterThanOrEqual(recorded.durations.erase, 0)
        XCTAssertGreaterThan(recorded.durations.pasteHold, 0)
        XCTAssertGreaterThan(recorded.durations.total, 0)
        XCTAssertEqual(
            recorded.durations.componentSum,
            recorded.durations.total,
            accuracy: 0.001,
            "Multi-segment stage durations must reconcile with total elapsed time"
        )
    }

    func testScenario8NativeRTFDWithImageExpansion() throws {
        try BenchmarkGate.requireBenchMode()
        let driver = try HeadlessExpansionDriver(snippets: [], bundleID: "com.example.rtfd-bench")
        driver.clipboardText = "Release-42"
        let document = try makeRTFDDocumentWithEmbeddedImage(
            prefix: "Release ",
            suffix: " Clip: %clipboard"
        )
        let savedPath = try driver.harness.richTextStore.save(attributedString: document)
        let rtfdSnippet = SnippetModel(
            title: "RTFD with image",
            triggerKeyword: ";rtfd",
            replacementText: "Release  Clip: %clipboard",
            isCaseSensitive: false,
            requireWordBoundary: false,
            isPlainText: false,
            contentFormat: .rtfd,
            rtfdPath: savedPath
        )
        driver.engine.snippets = [rtfdSnippet]

        BenchmarkGate.assertWithin(
            "E2E S8 native RTFD with image expansion",
            metricID: "expansion.s8_rtfd_with_image",
            suite: Self.benchmarkSuite,
            ceilingMs: Ceiling.rtfdWithImageExpansionMs,
            warmup: 1,
            runs: 3
        ) {
            XCTAssertTrue(driver.expand(trigger: ";rtfd", timeout: 5.0))
            let value = driver.harness.page.value(of: driver.harness.field) ?? ""
            XCTAssertTrue(value.contains("Release"), value)
            XCTAssertTrue(value.contains("Clip: Release-42"), value)
        }

        let recorded = try XCTUnwrap(driver.harness.telemetry.recentStageLatencies().last)
        XCTAssertEqual(recorded.bundleID, "com.example.rtfd-bench")
        XCTAssertGreaterThan(recorded.durations.rtfCompile, 0)
        XCTAssertGreaterThanOrEqual(recorded.durations.erase, 0)
        XCTAssertGreaterThan(recorded.durations.pasteHold, 0)
        XCTAssertGreaterThan(recorded.durations.total, 0)
        XCTAssertEqual(
            recorded.durations.componentSum,
            recorded.durations.total,
            accuracy: 0.001,
            "Native RTFD stage durations must reconcile with total elapsed time"
        )
    }

    func testScenario9AliasDenseLibraryTriggerMatchAndExpand() throws {
        try BenchmarkGate.requireBenchMode()
        var snippets = (0..<1_999).map { index in
            makeSnippet(
                title: "Alias snippet \(index)",
                trigger: ";trig\(index)",
                triggerAliases: [
                    ";al\(index)a",
                    ";al\(index)b",
                    ";al\(index)c",
                    ";al\(index)d"
                ],
                replacement: "Replacement text for alias snippet \(index)"
            )
        }
        snippets.append(makeSnippet(
            title: "Alias target",
            trigger: ";target",
            triggerAliases: [";tgt1", ";tgt2", ";tgt3", ";tgt4"],
            replacement: "Matched alias inside 2000-snippet library"
        ))
        let driver = try HeadlessExpansionDriver(snippets: snippets)

        BenchmarkGate.assertWithin(
            "E2E S9 alias-dense 2000-snippet library expansion",
            metricID: "expansion.s9_alias_dense_library_2000",
            suite: Self.benchmarkSuite,
            ceilingMs: Ceiling.aliasDenseLibraryExpansionMs,
            warmup: 1,
            runs: 3
        ) {
            XCTAssertTrue(driver.expand(trigger: ";tgt4"))
            XCTAssertEqual(
                driver.harness.page.value(of: driver.harness.field),
                "Matched alias inside 2000-snippet library"
            )
        }
    }

    // MARK: - Artificial delay ceiling violation (always runs)

    func testArtificialDelayViolatesBenchmarkCeiling() throws {
        let snippet = makeSnippet(title: "Delay test", trigger: ";slow", replacement: "Delayed")
        let driver = try HeadlessExpansionDriver(snippets: [snippet])
        driver.artificialGateDelay = 0.08

        let measuredMs = BenchmarkGate.measure(warmup: 0, runs: 1) {
            XCTAssertTrue(driver.expand(trigger: ";slow"))
        }
        let tightCeilingMs = 50.0
        let verdict = BenchmarkGate.verdict(measuredMs: measuredMs, ceilingMs: tightCeilingMs)
        XCTAssertFalse(
            verdict.passed,
            "An 80 ms artificial gate delay (\(measuredMs) ms) must fail a \(tightCeilingMs) ms ceiling"
        )
    }

    // MARK: - Deterministic wait-budget checks (always run in hosted CI)

    func testDeterministicWaitBudgetsHoldWithinDocumentedCeilings() {
        // AX focus query timeouts and settle retry
        XCTAssertEqual(AXContextChecker.messagingTimeoutSeconds, 0.05, accuracy: 0.0_001)
        XCTAssertEqual(AXContextChecker.retryMessagingTimeoutSeconds, 0.15, accuracy: 0.0_001)
        XCTAssertEqual(AXSettleRetry.settleDelay, 0.03, accuracy: 0.0_001)
        let worstCaseAXFocusBudget = Double(AXContextChecker.messagingTimeoutSeconds)
            + AXSettleRetry.settleDelay
            + Double(AXContextChecker.retryMessagingTimeoutSeconds)
        XCTAssertLessThanOrEqual(worstCaseAXFocusBudget, 0.25)

        // Pre-erase BoardHoldOff wait budget must leave half the type-ahead window for erase + paste
        XCTAssertEqual(BoardHoldOff.budget, TypeAheadBuffer.defaultDeadline / 2, accuracy: 0.0_001)
        XCTAssertLessThanOrEqual(BoardHoldOff.budget, 0.20)

        // Scheduled HID + pasteboard settles for a 4-character trigger
        let triggerBackspaces = 4
        let eraseSettle = Double(triggerBackspaces) * InjectTiming.backspacePerKeyDelay
            + InjectTiming.backspaceTrailingDelay
        let cmdVSettle = InjectTiming.prePasteSettleDelay
            + 2 * InjectTiming.cmdVModifierGap
            + InjectTiming.pasteDeliverySettleDelay
        let minimumPastePathWait = eraseSettle + cmdVSettle
        XCTAssertGreaterThanOrEqual(minimumPastePathWait, 0.10)
        XCTAssertLessThanOrEqual(minimumPastePathWait, 0.15)

        // Unverified paste hold budget stays bounded below the ceiling and fits inside the
        // delivery-budgeted type-ahead window while preserving the 0.35 s pre-dispatch default.
        let worstCaseHoldWait = eraseSettle
            + InjectTiming.prePasteSettleDelay
            + 2 * InjectTiming.cmdVModifierGap
            + InjectTiming.pasteDeliveryHoldTimeout
        XCTAssertLessThanOrEqual(worstCaseHoldWait, 0.45)
        XCTAssertEqual(TypeAheadBuffer.defaultDeadline, 0.35, accuracy: 0.0_001)
        let defaultPasteBudget = TextInjectionPipeline.expectedPasteDeliveryBudget(
            backspaceCount: triggerBackspaces
        )
        XCTAssertGreaterThanOrEqual(
            defaultPasteBudget,
            worstCaseHoldWait,
            "default unverified paste hold (\(worstCaseHoldWait) s) must fit inside the committed delivery budget"
        )
        XCTAssertLessThanOrEqual(defaultPasteBudget, TypeAheadBuffer.maxExtendedHoldWindow)

        let ceilingLearnedHoldBudget = TextInjectionPipeline.expectedPasteDeliveryBudget(
            backspaceCount: triggerBackspaces,
            holdTimeout: InjectTiming.pasteDeliveryHoldTimeoutCeiling,
            postPasteSettleDelay: InjectTiming.PostPasteHostClass.electron.defaultSettleDelay
        )
        XCTAssertLessThanOrEqual(
            ceilingLearnedHoldBudget,
            TypeAheadBuffer.maxExtendedHoldWindow,
            "maxExtendedHoldWindow must cover the learned hold timeout ceiling plus settle margin"
        )
    }

    // MARK: - Stage latency trace reconciliation, LRU bounds, and DiagnosticReport privacy

    func testExpansionTraceStageDurationsReconcileWithTotalElapsed() throws {
        // Synthetic deterministic clock reconciliation
        var trace = ExpansionTrace(tapMatchedAt: 100.0)
        trace.axGateCompletedAt = 100.012
        trace.clipboardReadCompletedAt = 100.015
        trace.macroRenderCompletedAt = 100.020
        trace.boardHoldOffStartedAt = 100.021
        trace.boardHoldOffCompletedAt = 100.031
        trace.rtfCompileStartedAt = 100.032
        trace.rtfCompileCompletedAt = 100.047
        trace.eraseStartedAt = 100.048
        trace.eraseCompletedAt = 100.066
        trace.clipboardSnapshotStartedAt = 100.066
        trace.clipboardSnapshotCompletedAt = 100.070
        trace.pasteHoldStartedAt = 100.070
        trace.pasteHoldCompletedAt = 100.128
        trace.deliveredAt = 100.130

        let durations = trace.durations()
        XCTAssertEqual(durations.urlVerify, 0, accuracy: 1e-6)
        XCTAssertEqual(durations.axGate, 0.012, accuracy: 1e-6)
        XCTAssertEqual(durations.clipboardRead, 0.003, accuracy: 1e-6)
        XCTAssertEqual(durations.macroRender, 0.005, accuracy: 1e-6)
        XCTAssertEqual(durations.scriptMacro, 0, accuracy: 1e-6)
        XCTAssertEqual(durations.boardHoldOff, 0.010, accuracy: 1e-6)
        XCTAssertEqual(durations.rtfCompile, 0.015, accuracy: 1e-6)
        XCTAssertEqual(durations.erase, 0.018, accuracy: 1e-6)
        XCTAssertEqual(durations.clipboardSnapshot, 0.004, accuracy: 1e-6)
        XCTAssertEqual(durations.pasteHold, 0.058, accuracy: 1e-6)
        XCTAssertEqual(durations.total, 0.130, accuracy: 1e-6)
        XCTAssertEqual(durations.componentSum, durations.total, accuracy: 1e-6)

        // End-to-end headless expansion reconciliation in InjectTelemetryLog
        let snippet = makeSnippet(title: "Reconcile", trigger: ";rec", replacement: "Reconciled text")
        let driver = try HeadlessExpansionDriver(snippets: [snippet], bundleID: "com.example.reconcile")
        XCTAssertTrue(driver.expand(trigger: ";rec"))

        let recorded = try XCTUnwrap(driver.harness.telemetry.recentStageLatencies().last)
        XCTAssertEqual(recorded.bundleID, "com.example.reconcile")
        XCTAssertEqual(recorded.durations.urlVerify, 0, accuracy: 1e-6)
        XCTAssertGreaterThanOrEqual(recorded.durations.axGate, 0)
        XCTAssertGreaterThanOrEqual(recorded.durations.clipboardRead, 0)
        XCTAssertGreaterThanOrEqual(recorded.durations.macroRender, 0)
        XCTAssertEqual(recorded.durations.scriptMacro, 0, accuracy: 1e-6)
        XCTAssertGreaterThanOrEqual(recorded.durations.boardHoldOff, 0)
        XCTAssertGreaterThanOrEqual(recorded.durations.rtfCompile, 0)
        XCTAssertGreaterThanOrEqual(recorded.durations.erase, 0)
        XCTAssertGreaterThanOrEqual(recorded.durations.clipboardSnapshot, 0)
        XCTAssertGreaterThanOrEqual(recorded.durations.pasteHold, 0)
        XCTAssertGreaterThanOrEqual(recorded.durations.overhead, 0)
        XCTAssertGreaterThan(recorded.durations.total, 0)
        XCTAssertEqual(
            recorded.durations.componentSum,
            recorded.durations.total,
            accuracy: 0.001,
            "Sum of stage durations must reconcile with total trigger-to-delivery elapsed time"
        )
    }

    func testExpansionTraceSeparatesURLVerifyAndScriptMacroStagesWithoutInflatingAXGate() throws {
        var now: TimeInterval = 200.000
        let recorder = ExpansionTraceRecorder(tapMatchedAt: now, clock: { now })

        // Cold URL verification runs before AX gate and must not inflate axGate.
        now = 200.002
        recorder.beginURLVerify()
        now = 200.052
        recorder.endURLVerify()

        // AX gate, clipboard read, and first-pass macro render.
        now = 200.060
        recorder.markAXGateCompleted()
        now = 200.063
        recorder.markClipboardReadCompleted()
        now = 200.067
        recorder.markMacroRenderCompleted()

        // Async script macro execution before injection stages.
        now = 200.070
        recorder.beginScriptMacro()
        now = 200.115
        recorder.endScriptMacro()

        // Delivery pipeline stages.
        now = 200.120
        recorder.beginErase()
        now = 200.132
        recorder.endErase()
        now = 200.135
        recorder.beginPasteHold()
        now = 200.185
        recorder.endPasteHold()
        now = 200.190

        let durations = try XCTUnwrap(recorder.finishDelivery())
        XCTAssertEqual(durations.urlVerify, 0.050, accuracy: 1e-6)
        XCTAssertEqual(durations.axGate, 0.008, accuracy: 1e-6)
        XCTAssertEqual(durations.clipboardRead, 0.003, accuracy: 1e-6)
        XCTAssertEqual(durations.macroRender, 0.004, accuracy: 1e-6)
        XCTAssertEqual(durations.scriptMacro, 0.045, accuracy: 1e-6)
        XCTAssertEqual(durations.boardHoldOff, 0, accuracy: 1e-6)
        XCTAssertEqual(durations.rtfCompile, 0, accuracy: 1e-6)
        XCTAssertEqual(durations.erase, 0.012, accuracy: 1e-6)
        XCTAssertEqual(durations.pasteHold, 0.050, accuracy: 1e-6)
        XCTAssertEqual(durations.overhead, 0.018, accuracy: 1e-6)
        XCTAssertEqual(durations.total, 0.190, accuracy: 1e-6)
        XCTAssertEqual(durations.componentSum, durations.total, accuracy: 1e-6)
        XCTAssertNil(recorder.finishDelivery(), "finishDelivery must finalize at most once")
    }

    func testExpansionTraceSeparatesImageLoadAndPostPasteWithoutInflatingAXGateOrOverhead() throws {
        var now: TimeInterval = 300.000
        let recorder = ExpansionTraceRecorder(tapMatchedAt: now, clock: { now })

        // AX gate, clipboard read, and macro render boundary.
        now = 300.009
        recorder.markAXGateCompleted()
        now = 300.011
        recorder.markClipboardReadCompleted()
        now = 300.013
        recorder.markMacroRenderCompleted()

        // Image load stage before erase and paste hold.
        now = 300.015
        recorder.beginImageLoad()
        now = 300.040
        recorder.endImageLoad()

        // Erase and paste hold stages.
        now = 300.042
        recorder.beginErase()
        now = 300.056
        recorder.endErase()
        now = 300.058
        recorder.beginPasteHold()
        now = 300.118
        recorder.endPasteHold()

        // Post-paste coordination stage before delivery completion.
        now = 300.120
        recorder.beginPostPaste()
        now = 300.155
        recorder.endPostPaste()
        now = 300.157

        let durations = try XCTUnwrap(recorder.finishDelivery())
        XCTAssertEqual(durations.axGate, 0.009, accuracy: 1e-6)
        XCTAssertEqual(durations.clipboardRead, 0.002, accuracy: 1e-6)
        XCTAssertEqual(durations.macroRender, 0.002, accuracy: 1e-6)
        XCTAssertEqual(durations.imageLoad, 0.025, accuracy: 1e-6)
        XCTAssertEqual(durations.erase, 0.014, accuracy: 1e-6)
        XCTAssertEqual(durations.pasteHold, 0.060, accuracy: 1e-6)
        XCTAssertEqual(durations.postPaste, 0.035, accuracy: 1e-6)
        // Only the 2 ms gaps between stages (0.002 * 5 = 0.010 s) belong to overhead.
        XCTAssertEqual(durations.overhead, 0.010, accuracy: 1e-6)
        XCTAssertEqual(durations.total, 0.157, accuracy: 1e-6)
        XCTAssertEqual(durations.componentSum, durations.total, accuracy: 1e-6)
    }

    func testStageLatencyTelemetryRespectsBoundedRingAndSharedLRUEviction() {
        let telemetry = InjectTelemetryLog(capacity: 2)
        let sample = ExpansionTrace.StageDurations(
            axGate: 0.010,
            clipboardRead: 0.002,
            macroRender: 0.003,
            boardHoldOff: 0,
            rtfCompile: 0.005,
            erase: 0.018,
            pasteHold: 0.060,
            overhead: 0.002,
            total: 0.100
        )

        telemetry.recordStageLatency(sample, bundleID: "com.example.alpha")
        telemetry.recordPasteRetry(bundleID: "com.example.beta")
        telemetry.recordStageLatency(sample, bundleID: "com.example.gamma")

        // Ring is capped at capacity (2).
        XCTAssertEqual(telemetry.recentStageLatencies().count, 2)
        // Shared LRU evicted alpha (oldest across both families) when gamma entered.
        XCTAssertNil(telemetry.stageLatencyRollupsByBundle()["com.example.alpha"])
        XCTAssertNotNil(telemetry.duplicateRiskByBundle()["com.example.beta"])
        XCTAssertNotNil(telemetry.stageLatencyRollupsByBundle()["com.example.gamma"])
    }

    func testDiagnosticReportStageLatencyProjectionRespectsCapsAndLeaksZeroContent() throws {
        let secretSnippetBody = "TOP_SECRET_SNIPPET_PAYLOAD_9911"
        let secretTrigger = ";mysecrettrigger"
        let secretClipboard = "PRIVATE_CLIPBOARD_TOKEN_8822"
        let snippet = makeSnippet(
            title: "Privacy test",
            trigger: secretTrigger,
            replacement: "\(secretSnippetBody) %clipboard",
            markdown: true
        )
        let driver = try HeadlessExpansionDriver(snippets: [snippet], bundleID: "com.example.notes")
        driver.clipboardText = secretClipboard
        XCTAssertTrue(driver.expand(trigger: secretTrigger))

        let projection = driver.harness.telemetry.diagnosticSummaryProjection(
            itemLimit: DiagnosticReport.headerProjectionItemLimit,
            byteLimit: DiagnosticReport.headerProjectionByteLimit
        )
        let rendered = projection.retainedLines.joined(separator: "\n")

        XCTAssertTrue(rendered.contains("Expansion stage latency (p50/p90 ms; apps=1):"), rendered)
        XCTAssertTrue(rendered.contains("com.example.notes (n=1): total="), rendered)
        XCTAssertTrue(rendered.contains("ax="), rendered)
        XCTAssertTrue(rendered.contains("macro="), rendered)
        XCTAssertTrue(rendered.contains("rtf="), rendered)
        XCTAssertTrue(rendered.contains("erase="), rendered)
        XCTAssertTrue(rendered.contains("snap="), rendered)
        XCTAssertTrue(rendered.contains("paste="), rendered)
        XCTAssertLessThanOrEqual(projection.retainedLines.count, DiagnosticReport.headerProjectionItemLimit)
        XCTAssertLessThanOrEqual(projection.retainedUTF8Bytes, DiagnosticReport.headerProjectionByteLimit)

        // Zero snippet text, trigger text, or clipboard content leakage.
        XCTAssertFalse(rendered.contains(secretSnippetBody), "Diagnostic report must never leak snippet body")
        XCTAssertFalse(rendered.contains(secretTrigger), "Diagnostic report must never leak trigger text")
        XCTAssertFalse(rendered.contains(secretClipboard), "Diagnostic report must never leak clipboard content")

        // Verify tight HeaderProjection item and byte caps are enforced on many bundles.
        let cappedTelemetry = InjectTelemetryLog(capacity: 128)
        let sample = ExpansionTrace.StageDurations(
            axGate: 0.01, clipboardRead: 0.001, macroRender: 0.002, boardHoldOff: 0,
            rtfCompile: 0.004, erase: 0.015, pasteHold: 0.05, overhead: 0.001, total: 0.083
        )
        for index in 0..<100 {
            cappedTelemetry.recordStageLatency(sample, bundleID: "com.example.app.\(index)")
        }
        let cappedProjection = cappedTelemetry.diagnosticSummaryProjection(itemLimit: 8, byteLimit: 512)
        XCTAssertLessThanOrEqual(cappedProjection.retainedLines.count, 8)
        XCTAssertLessThanOrEqual(cappedProjection.retainedUTF8Bytes, 512)
        XCTAssertGreaterThan(cappedProjection.droppedCount, 0)
    }

    func testClipboardSnapshotAccumulatesAcrossClipboardSegmentsAndReconcilesWithTotal() throws {
        // A multi-segment expansion snapshots the board once per clipboard segment. Like
        // pasteHold, the stage must sum those intervals instead of keeping only the last one.
        var now: TimeInterval = 500.000
        let recorder = ExpansionTraceRecorder(tapMatchedAt: now, clock: { now })
        now = 500.010
        recorder.beginClipboardSnapshot()
        now = 500.025
        recorder.endClipboardSnapshot()
        recorder.beginPasteHold()
        now = 500.045
        recorder.endPasteHold()
        now = 500.050
        recorder.beginClipboardSnapshot()
        now = 500.060
        recorder.endClipboardSnapshot()
        recorder.beginPasteHold()
        now = 500.080
        recorder.endPasteHold()

        let durations = try XCTUnwrap(recorder.finishDelivery())
        XCTAssertEqual(durations.clipboardSnapshot, 0.025, accuracy: 1e-6)
        XCTAssertEqual(durations.pasteHold, 0.040, accuracy: 1e-6)
        XCTAssertEqual(durations.total, 0.080, accuracy: 1e-6)
        XCTAssertEqual(durations.componentSum, durations.total, accuracy: 1e-6)
    }

    func testMultiSegmentExpansionRecordsReconciledStageLatencies() throws {
        let snippet = makeSnippet(
            title: "Multi-segment telemetry",
            trigger: ";mseg",
            replacement: "FirstValue%key:tab%SecondValue"
        )
        let driver = try HeadlessExpansionDriver(
            snippets: [snippet],
            bundleID: "com.example.multi-segment-telemetry"
        )
        let elsewhereKey = driver.harness.page.key(driver.harness.elsewhere)
        driver.harness.page.values[elsewhereKey] = ""
        driver.harness.page.selections[elsewhereKey] = NSRange(location: 0, length: 0)
        driver.harness.onPostedKey = { harness, code in
            if code == kVK_Tab {
                harness.page.focused = harness.elsewhere
            }
        }

        XCTAssertTrue(driver.expand(trigger: ";mseg", timeout: 5.0))
        XCTAssertEqual(driver.harness.page.value(of: driver.harness.field), "FirstValue")
        XCTAssertEqual(driver.harness.page.value(of: driver.harness.elsewhere), "SecondValue")

        let recorded = try XCTUnwrap(driver.harness.telemetry.recentStageLatencies().last)
        XCTAssertEqual(recorded.bundleID, "com.example.multi-segment-telemetry")
        XCTAssertGreaterThanOrEqual(recorded.durations.erase, 0)
        XCTAssertGreaterThan(recorded.durations.pasteHold, 0)
        XCTAssertGreaterThan(recorded.durations.total, 0)
        XCTAssertEqual(
            recorded.durations.componentSum,
            recorded.durations.total,
            accuracy: 0.001,
            "Multi-segment expansion stage durations must reconcile with total elapsed time"
        )

        let projection = driver.harness.telemetry.diagnosticSummaryProjection(
            itemLimit: DiagnosticReport.headerProjectionItemLimit,
            byteLimit: DiagnosticReport.headerProjectionByteLimit
        )
        let rendered = projection.retainedLines.joined(separator: "\n")
        XCTAssertTrue(rendered.contains("com.example.multi-segment-telemetry"), rendered)
        XCTAssertFalse(rendered.contains("FirstValue"), "Diagnostic report must never leak snippet content")
        XCTAssertFalse(rendered.contains(";mseg"), "Diagnostic report must never leak trigger text")
    }

    func testNativeRTFDExpansionAttributesDiskLoadAndExercisesBinaryAttachmentPath() throws {
        let driver = try HeadlessExpansionDriver(
            snippets: [],
            bundleID: "com.example.rtfd-telemetry"
        )
        driver.clipboardText = "ClipToken-7"
        let document = try makeRTFDDocumentWithEmbeddedImage(
            prefix: "Styled ",
            suffix: " Payload %clipboard"
        )
        let savedPath = try driver.harness.richTextStore.save(attributedString: document)
        let rtfdSnippet = SnippetModel(
            title: "RTFD telemetry",
            triggerKeyword: ";rtfdtele",
            replacementText: "Styled  Payload %clipboard",
            isCaseSensitive: false,
            requireWordBoundary: false,
            isPlainText: false,
            contentFormat: .rtfd,
            rtfdPath: savedPath
        )
        driver.engine.snippets = [rtfdSnippet]

        var sawRTFDData = false
        var sawHTMLData = false
        driver.harness.afterPaste = { harness in
            sawRTFDData = harness.board.data(forType: .rtfd) != nil
            sawHTMLData = harness.board.data(forType: .html) != nil
        }

        XCTAssertTrue(driver.expand(trigger: ";rtfdtele", timeout: 5.0))
        let value = driver.harness.page.value(of: driver.harness.field) ?? ""
        XCTAssertTrue(value.contains("Styled"), value)
        XCTAssertTrue(value.contains("Payload ClipToken-7"), value)
        XCTAssertTrue(sawRTFDData, "RTFD expansion must publish .rtfd binary attachment representation")
        XCTAssertTrue(sawHTMLData, "RTFD expansion must publish self-contained .html representation")
        XCTAssertTrue(PasteboardBroker.hasBinaryAttachmentRepresentation([(.rtfd, Data("rtfd".utf8))]))

        let recorded = try XCTUnwrap(driver.harness.telemetry.recentStageLatencies().last)
        XCTAssertEqual(recorded.bundleID, "com.example.rtfd-telemetry")
        XCTAssertGreaterThan(recorded.durations.rtfCompile, 0)
        XCTAssertGreaterThanOrEqual(recorded.durations.erase, 0)
        XCTAssertGreaterThan(recorded.durations.pasteHold, 0)
        XCTAssertGreaterThan(recorded.durations.total, 0)
        XCTAssertEqual(
            recorded.durations.componentSum,
            recorded.durations.total,
            accuracy: 0.001,
            "Native RTFD expansion stage durations must reconcile with total elapsed time"
        )
    }

    func testExpansionTraceSeparatesClipboardSnapshotFromPasteHoldAndRecordsRestoreTelemetry() throws {
        // 1. Deterministic clock check: clipboardSnapshot is disjoint from pasteHold and
        //    reconciles with total elapsed time.
        var now: TimeInterval = 400.000
        let recorder = ExpansionTraceRecorder(tapMatchedAt: now, clock: { now })
        now = 400.005
        recorder.markAXGateCompleted()
        now = 400.007
        recorder.markClipboardReadCompleted()
        now = 400.010
        recorder.markMacroRenderCompleted()
        now = 400.012
        recorder.beginErase()
        now = 400.022
        recorder.endErase()
        now = 400.024
        recorder.beginClipboardSnapshot()
        now = 400.039
        recorder.endClipboardSnapshot()
        now = 400.040
        recorder.beginPasteHold()
        now = 400.095
        recorder.endPasteHold()
        now = 400.098

        let synthetic = try XCTUnwrap(recorder.finishDelivery())
        XCTAssertEqual(synthetic.clipboardSnapshot, 0.015, accuracy: 1e-6)
        XCTAssertEqual(synthetic.pasteHold, 0.055, accuracy: 1e-6)
        XCTAssertEqual(synthetic.total, 0.098, accuracy: 1e-6)
        XCTAssertEqual(synthetic.componentSum, synthetic.total, accuracy: 1e-6)

        // 2. End-to-end populated-board expansion: snapshot is separated from pasteHold,
        //    restore executes makeRestoredItems + writeObjects and records bounded restore
        //    telemetry, and DiagnosticReport leaks zero clipboard content.
        let secretPlain = "SENTINEL_CLIPBOARD_PLAIN_4455"
        let secretHTML = "<p>SENTINEL_CLIPBOARD_HTML_6677</p>"
        let secretRTF = "{\\rtf1\\ansi SENTINEL_CLIPBOARD_RTF_8899}"
        let secretSnippet = "SENTINEL_SNIPPET_BODY_1122"
        let secretTrigger = ";snappriv"

        let snippet = makeSnippet(
            title: "Snapshot privacy",
            trigger: secretTrigger,
            replacement: secretSnippet
        )
        let driver = try HeadlessExpansionDriver(snippets: [snippet], bundleID: "com.example.populated")
        let populated = InjectionHarness.richTextClipboardFixture(
            plainText: secretPlain,
            htmlText: secretHTML,
            rtfText: secretRTF
        )
        XCTAssertTrue(driver.harness.seedUserClipboardItems(populated))
        let beforeBoard = driver.harness.snapshotCurrentClipboardRepresentations()
        XCTAssertEqual(beforeBoard, populated)

        let restoresBefore = driver.harness.telemetry.recentClipboardRestoreDurations().count
        XCTAssertTrue(driver.expand(trigger: secretTrigger))
        driver.harness.pump(in: self, timeout: 3.0, "populated clipboard restore") {
            driver.harness.telemetry.recentClipboardRestoreDurations().count > restoresBefore
                && !driver.harness.broker.holdsPublishedPayload()
        }

        // Restore rebuilt and wrote back every original multi-item representation.
        XCTAssertEqual(driver.harness.snapshotCurrentClipboardRepresentations(), beforeBoard)

        let stageEntry = try XCTUnwrap(driver.harness.telemetry.recentStageLatencies().last)
        XCTAssertEqual(stageEntry.bundleID, "com.example.populated")
        XCTAssertGreaterThan(stageEntry.durations.clipboardSnapshot, 0)
        XCTAssertGreaterThan(stageEntry.durations.pasteHold, 0)
        XCTAssertEqual(
            stageEntry.durations.componentSum,
            stageEntry.durations.total,
            accuracy: 0.001
        )

        let restoreEntry = try XCTUnwrap(driver.harness.telemetry.recentClipboardRestoreDurations().last)
        XCTAssertEqual(restoreEntry.bundleID, "com.example.populated")
        XCTAssertGreaterThanOrEqual(restoreEntry.duration, 0)
        let restoreRollup = try XCTUnwrap(
            driver.harness.telemetry.clipboardRestoreRollupsByBundle()["com.example.populated"]
        )
        XCTAssertEqual(restoreRollup.sampleCount, 1)

        let projection = driver.harness.telemetry.diagnosticSummaryProjection(
            itemLimit: DiagnosticReport.headerProjectionItemLimit,
            byteLimit: DiagnosticReport.headerProjectionByteLimit
        )
        let rendered = projection.retainedLines.joined(separator: "\n")
        XCTAssertTrue(rendered.contains("snap="), rendered)
        XCTAssertTrue(rendered.contains("Clipboard restore latency (p50/p90/max ms; apps=1):"), rendered)
        XCTAssertTrue(rendered.contains("com.example.populated (n=1): restore="), rendered)

        // Zero clipboard bytes, representation types, snippet bodies, or triggers in DiagnosticReport.
        XCTAssertFalse(rendered.contains(secretPlain), "DiagnosticReport must never leak plain clipboard text")
        XCTAssertFalse(rendered.contains(secretHTML), "DiagnosticReport must never leak HTML clipboard text")
        XCTAssertFalse(rendered.contains(secretRTF), "DiagnosticReport must never leak RTF clipboard text")
        XCTAssertFalse(rendered.contains("public.rtf"), "DiagnosticReport must never leak representation types")
        XCTAssertFalse(rendered.contains("public.html"), "DiagnosticReport must never leak representation types")
        XCTAssertFalse(rendered.contains("public.png"), "DiagnosticReport must never leak representation types")
        XCTAssertFalse(rendered.contains(secretSnippet), "DiagnosticReport must never leak snippet body")
        XCTAssertFalse(rendered.contains(secretTrigger), "DiagnosticReport must never leak trigger text")
    }
}
