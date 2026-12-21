import AppKit
import BenchmarkTestSupport
import Carbon.HIToolbox
import CoreGraphics
import Foundation
import XCTest
@testable import ExpanderEngine
@testable import InjectionTestSupport

/// Dedicated benchmarks and stage telemetry checks for native `.rtfd` rich-text compilation
/// (`RTFDRichTextCompiler`) and end-to-end RTFD expansion (`RichTextDocumentStore` load ->
/// `RTFDRichTextCompiler.compile` -> `PasteboardBroker` delivery).
///
/// - Tier 1 tests run on every CI build with `DEVTYPE_BENCH` unset.
/// - Tier 2 tests require `DEVTYPE_BENCH=1` and emit `DEVTYPE_BENCH_RESULT` JSON metrics.
final class RTFDCompilerBenchmarkTests: XCTestCase {
    private enum Ceiling {
        static let compileAttachments4Ms: Double = 150
        static let e2eRTFDExpansionMs: Double = 950
    }

    private static let benchmarkSuite = "RTFDCompilerBenchmarkTests"

    // MARK: - Helpers

    private static func makePNGData(width: Int = 8, height: Int = 8, color: NSColor = .systemBlue) throws -> Data {
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: width,
            pixelsHigh: height,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .calibratedRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) else {
            throw NSError(domain: "RTFDCompilerBenchmarkTests", code: 1)
        }
        NSGraphicsContext.saveGraphicsState()
        if let context = NSGraphicsContext(bitmapImageRep: rep) {
            NSGraphicsContext.current = context
            color.setFill()
            NSRect(x: 0, y: 0, width: width, height: height).fill()
            context.flushGraphics()
        }
        NSGraphicsContext.restoreGraphicsState()
        return try XCTUnwrap(rep.representation(using: .png, properties: [:]))
    }

    private static func makeStyledDocument(attachmentCount: Int, pngData: Data) -> NSAttributedString {
        let doc = NSMutableAttributedString()
        let boldFont = NSFont.boldSystemFont(ofSize: 14)
        let bodyFont = NSFont.systemFont(ofSize: 13)
        doc.append(NSAttributedString(
            string: "Release Summary (%date:yyyy-MM-dd%)\n",
            attributes: [.font: boldFont, .foregroundColor: NSColor.labelColor]
        ))
        for index in 0..<attachmentCount {
            doc.append(NSAttributedString(
                string: "Section \(index + 1): status=%clipboard ",
                attributes: [.font: bodyFont]
            ))
            let wrapper = FileWrapper(regularFileWithContents: pngData)
            wrapper.preferredFilename = "badge-\(index).png"
            let attachment = NSTextAttachment(fileWrapper: wrapper)
            doc.append(NSAttributedString(attachment: attachment))
            doc.append(NSAttributedString(string: "\n", attributes: [.font: bodyFont]))
        }
        return doc
    }

    private final class HeadlessRTFDDriver {
        let harness: InjectionHarness
        let engine: EventTapEngine
        var clipboardText: String = "ready"

        init(snippets: [SnippetModel], bundleID: String = "dev.devtype.rtfd-bench") throws {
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

    func testAlgorithmicRTFDAttachmentCompileScalesSubQuadratically() throws {
        let pngData = try Self.makePNGData()
        let baseDoc = Self.makeStyledDocument(attachmentCount: 2, pngData: pngData)
        let scaledDoc = Self.makeStyledDocument(attachmentCount: 8, pngData: pngData)

        let growth = BenchmarkGate.growthMinimums(rounds: 5, base: baseDoc, scaled: scaledDoc) { doc in
            let compiled = RTFDRichTextCompiler.compile(
                attributedString: doc,
                clipboardText: "ok"
            )
            XCTAssertFalse(compiled.rtfd.isEmpty)
            XCTAssertFalse(compiled.html.isEmpty)
        }
        let ratio = growth.scaled / growth.base
        XCTAssertLessThan(
            ratio,
            10.0,
            "4x RTFD attachment count must scale sub-quadratically (\(growth.base)s -> \(growth.scaled)s, ratio \(ratio)x)"
        )
    }

    func testExpansionTraceSeparatesRTFDLoadFromRTFCompile() throws {
        var now: TimeInterval = 400.000
        let recorder = ExpansionTraceRecorder(tapMatchedAt: now, clock: { now })

        now = 400.008
        recorder.markAXGateCompleted()
        now = 400.010
        recorder.markClipboardReadCompleted()
        now = 400.012
        recorder.markMacroRenderCompleted()

        now = 400.014
        recorder.beginRTFDLoad()
        now = 400.026
        recorder.endRTFDLoad()

        now = 400.027
        recorder.beginRTFCompile()
        now = 400.045
        recorder.endRTFCompile()

        now = 400.047
        recorder.beginErase()
        now = 400.059
        recorder.endErase()

        now = 400.061
        recorder.beginPasteHold()
        now = 400.121
        recorder.endPasteHold()

        now = 400.125
        let durations = try XCTUnwrap(recorder.finishDelivery())
        XCTAssertEqual(durations.rtfdLoad, 0.012, accuracy: 1e-6)
        XCTAssertEqual(durations.rtfCompile, 0.018, accuracy: 1e-6)
        XCTAssertEqual(durations.erase, 0.012, accuracy: 1e-6)
        XCTAssertEqual(durations.pasteHold, 0.060, accuracy: 1e-6)
        XCTAssertEqual(durations.total, 0.125, accuracy: 1e-6)
        XCTAssertEqual(durations.componentSum, durations.total, accuracy: 1e-6)
    }

    func testRTFDExpansionRecordsSeparateRTFDLoadAndRTFCompileStages() throws {
        let driver = try HeadlessRTFDDriver(snippets: [], bundleID: "com.example.rtfd-stage")
        let pngData = try Self.makePNGData()
        let doc = Self.makeStyledDocument(attachmentCount: 2, pngData: pngData)
        let savedPath = try driver.harness.richTextStore.save(attributedString: doc)
        let snippet = SnippetModel(
            title: "RTFD Stage",
            triggerKeyword: ";rtfdstage",
            replacementText: RTFDRichTextCompiler.plainTextFallback(from: doc),
            isCaseSensitive: false,
            requireWordBoundary: false,
            isPlainText: false,
            contentFormat: .rtfd,
            rtfdPath: savedPath
        )
        driver.engine.snippets = [snippet]

        XCTAssertTrue(driver.expand(trigger: ";rtfdstage"))

        let recorded = try XCTUnwrap(driver.harness.telemetry.recentStageLatencies().last)
        XCTAssertEqual(recorded.bundleID, "com.example.rtfd-stage")
        XCTAssertGreaterThanOrEqual(recorded.durations.rtfdLoad, 0)
        XCTAssertGreaterThanOrEqual(recorded.durations.rtfCompile, 0)
        XCTAssertGreaterThan(recorded.durations.pasteHold, 0)
        XCTAssertGreaterThan(recorded.durations.total, 0)
        XCTAssertEqual(
            recorded.durations.componentSum,
            recorded.durations.total,
            accuracy: 0.001,
            "RTFD expansion stage durations must reconcile with total elapsed time"
        )

        let projection = driver.harness.telemetry.diagnosticSummaryProjection()
        let rendered = projection.retainedLines.joined(separator: "\n")
        XCTAssertTrue(rendered.contains("rtfdLoad="), rendered)
        XCTAssertTrue(rendered.contains("rtf="), rendered)
    }

    // MARK: - Tier 2: Release benchmark gate (DEVTYPE_BENCH=1)

    func testBenchRTFDCompileWithInlineAttachments() throws {
        try BenchmarkGate.requireBenchMode()
        let pngData = try Self.makePNGData(width: 16, height: 16)
        let doc = Self.makeStyledDocument(attachmentCount: 4, pngData: pngData)

        BenchmarkGate.assertWithin(
            "RTFD compile (4 inline PNG attachments + macros + base64 HTML)",
            metricID: "rtfd.compile_attachments_4",
            suite: Self.benchmarkSuite,
            ceilingMs: Ceiling.compileAttachments4Ms,
            warmup: 1,
            runs: 5
        ) {
            let compiled = RTFDRichTextCompiler.compile(
                attributedString: doc,
                clipboardText: "release-ready"
            )
            XCTAssertFalse(compiled.rtfd.isEmpty)
            XCTAssertFalse(compiled.html.isEmpty)
        }
    }

    func testBenchRTFDEndToEndExpansion() throws {
        try BenchmarkGate.requireBenchMode()
        let driver = try HeadlessRTFDDriver(snippets: [], bundleID: "com.example.rtfd-e2e")
        let pngData = try Self.makePNGData(width: 16, height: 16)
        let doc = Self.makeStyledDocument(attachmentCount: 2, pngData: pngData)
        let savedPath = try driver.harness.richTextStore.save(attributedString: doc)
        let snippet = SnippetModel(
            title: "RTFD E2E",
            triggerKeyword: ";rtfde2e",
            replacementText: RTFDRichTextCompiler.plainTextFallback(from: doc),
            isCaseSensitive: false,
            requireWordBoundary: false,
            isPlainText: false,
            contentFormat: .rtfd,
            rtfdPath: savedPath
        )
        driver.engine.snippets = [snippet]

        BenchmarkGate.assertWithin(
            "RTFD E2E expansion (disk load + compile + pasteboard hold)",
            metricID: "rtfd.e2e_expansion",
            suite: Self.benchmarkSuite,
            ceilingMs: Ceiling.e2eRTFDExpansionMs,
            warmup: 1,
            runs: 3
        ) {
            XCTAssertTrue(driver.expand(trigger: ";rtfde2e"))
        }

        let recorded = try XCTUnwrap(driver.harness.telemetry.recentStageLatencies().last)
        XCTAssertEqual(recorded.durations.componentSum, recorded.durations.total, accuracy: 0.001)
    }
}
