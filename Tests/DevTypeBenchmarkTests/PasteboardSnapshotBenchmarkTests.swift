import AppKit
import BenchmarkTestSupport
import XCTest
@testable import ExpanderEngine
@testable import InjectionTestSupport

/// Populated-board release benchmarks for `PasteboardBroker` snapshot materialization,
/// multi-item `restore(_:attempt:)` reconstruction, skipped-type filtering, and full headless
/// end-to-end expansions when the user's clipboard holds rich text or near-cap 4 MiB payloads.
///
/// Every scenario runs against an isolated `NSPasteboard.withUniqueName()` board inside
/// `InjectionHarness` so tests never read or modify `NSPasteboard.general`.
final class PasteboardSnapshotBenchmarkTests: XCTestCase {
    private enum Ceiling {
        static let richTextSnapshotRestoreMs: Double = 120
        static let nearCapSnapshotRestoreMs: Double = 250
        static let overCapFilteredSnapshotMs: Double = 150
        static let e2eRichTextExpansionMs: Double = 320
        static let e2eNearCapExpansionMs: Double = 500
    }

    private static let benchmarkSuite = "PasteboardSnapshotBenchmarkTests"

    private func makeSnippet(
        title: String,
        trigger: String,
        replacement: String
    ) -> SnippetModel {
        SnippetModel(
            title: title,
            triggerKeyword: trigger,
            replacementText: replacement,
            isCaseSensitive: false,
            requireWordBoundary: false,
            isPlainText: true,
            contentFormat: .plainText
        )
    }

    private func waitForRestore(
        in driver: ExpansionHotPathBenchmarkTests.HeadlessExpansionDriver,
        previousRestoreCount: Int,
        timeout: TimeInterval = 3.0
    ) {
        driver.harness.pump(in: self, timeout: timeout, "clipboard restore completion") {
            driver.harness.telemetry.recentClipboardRestoreDurations().count > previousRestoreCount
                && !driver.harness.broker.holdsPublishedPayload()
        }
    }

    // MARK: - Broker snapshot & restore benchmarks

    func testSnapshotAndRestoreRichTextBoard() throws {
        try BenchmarkGate.requireBenchMode()
        let harness = try InjectionHarness()
        let expectedItems = InjectionHarness.richTextClipboardFixture()
        XCTAssertTrue(harness.seedUserClipboardItems(expectedItems))
        let beforeRepresentations = harness.snapshotCurrentClipboardRepresentations()
        XCTAssertEqual(beforeRepresentations, expectedItems)

        let expansionPayload: [(NSPasteboard.PasteboardType, Data)] = [
            (.string, Data("DevType rich-text board benchmark payload".utf8))
        ]

        BenchmarkGate.assertWithin(
            "PasteboardBroker snapshot+restore rich-text board (10 cycles)",
            metricID: "pasteboard.snapshot_restore_rich_text",
            suite: Self.benchmarkSuite,
            ceilingMs: Ceiling.richTextSnapshotRestoreMs,
            warmup: 1,
            runs: 5
        ) {
            for _ in 0..<10 {
                guard var ticket = harness.broker.publishPayload(
                    on: harness.board,
                    representations: expansionPayload
                ) else {
                    XCTFail("publishPayload failed on populated rich-text board")
                    return
                }
                ticket.bundleID = "dev.devtype.pasteboard-bench"
                XCTAssertEqual(ticket.oldItems?.count, expectedItems.count)
                harness.broker.restore(ticket)
            }
        }

        let afterRepresentations = harness.snapshotCurrentClipboardRepresentations()
        XCTAssertEqual(
            afterRepresentations,
            beforeRepresentations,
            "Multi-item rich-text clipboard representations must match after restore(_:attempt:)"
        )
        XCTAssertFalse(
            harness.telemetry.recentClipboardRestoreDurations().isEmpty,
            "restore(_:attempt:) must record bounded restore durations in InjectTelemetryLog"
        )
    }

    func testSnapshotAndRestoreNearCapBoard() throws {
        try BenchmarkGate.requireBenchMode()
        let harness = try InjectionHarness()
        let expectedItems = InjectionHarness.nearCapClipboardFixture()
        let seededBytes = expectedItems.reduce(0) { sum, item in
            sum + item.values.reduce(0) { $0 + $1.count }
        }
        XCTAssertEqual(expectedItems.count, PasteboardBroker.snapshotMaxItems)
        XCTAssertLessThanOrEqual(seededBytes, PasteboardBroker.snapshotMaxBytes)
        XCTAssertGreaterThan(seededBytes, PasteboardBroker.snapshotMaxBytes - 128 * 1_024)

        XCTAssertTrue(harness.seedUserClipboardItems(expectedItems))
        let beforeRepresentations = harness.snapshotCurrentClipboardRepresentations()
        XCTAssertEqual(beforeRepresentations, expectedItems)

        let expansionPayload: [(NSPasteboard.PasteboardType, Data)] = [
            (.string, Data("DevType near-cap 4 MiB benchmark payload".utf8))
        ]

        BenchmarkGate.assertWithin(
            "PasteboardBroker snapshot+restore near-cap 4 MiB / 8-item board",
            metricID: "pasteboard.snapshot_restore_near_cap_4mib",
            suite: Self.benchmarkSuite,
            ceilingMs: Ceiling.nearCapSnapshotRestoreMs,
            warmup: 1,
            runs: 3
        ) {
            guard var ticket = harness.broker.publishPayload(
                on: harness.board,
                representations: expansionPayload
            ) else {
                XCTFail("publishPayload failed on near-cap 4 MiB board")
                return
            }
            ticket.bundleID = "dev.devtype.pasteboard-bench"
            XCTAssertEqual(ticket.oldItems?.count, PasteboardBroker.snapshotMaxItems)
            harness.broker.restore(ticket)
        }

        let afterRepresentations = harness.snapshotCurrentClipboardRepresentations()
        XCTAssertEqual(
            afterRepresentations,
            beforeRepresentations,
            "All 8 near-cap items and representations must match before and after restore(_:attempt:)"
        )
        XCTAssertFalse(harness.telemetry.recentClipboardRestoreDurations().isEmpty)
    }

    func testSnapshotOverCapAndPromisedTypesFiltered() throws {
        try BenchmarkGate.requireBenchMode()
        let harness = try InjectionHarness()
        let overCapItems = InjectionHarness.overCapWithPromisedTypesClipboardFixture()
        XCTAssertGreaterThan(overCapItems.count, PasteboardBroker.snapshotMaxItems)
        XCTAssertTrue(harness.seedUserClipboardItems(overCapItems))

        var lastSnapshot: PasteboardBroker.PasteboardSnapshot = []

        BenchmarkGate.assertWithin(
            "PasteboardBroker snapshotPasteboard over-cap + promised-type filtering",
            metricID: "pasteboard.snapshot_over_cap_filtered",
            suite: Self.benchmarkSuite,
            ceilingMs: Ceiling.overCapFilteredSnapshotMs,
            warmup: 1,
            runs: 5
        ) {
            guard let snapshot = PasteboardBroker.snapshotPasteboard(harness.board) else {
                XCTFail("snapshotPasteboard returned nil for populated over-cap board")
                return
            }
            lastSnapshot = snapshot
        }

        XCTAssertFalse(lastSnapshot.isEmpty)
        XCTAssertLessThanOrEqual(lastSnapshot.count, PasteboardBroker.snapshotMaxItems)
        let capturedBytes = lastSnapshot.reduce(0) { sum, item in
            sum + item.values.reduce(0) { $0 + $1.count }
        }
        XCTAssertLessThanOrEqual(capturedBytes, PasteboardBroker.snapshotMaxBytes)
        for item in lastSnapshot {
            for type in item.keys {
                XCTAssertFalse(
                    PasteboardBroker.snapshotSkippedTypes.contains(type.rawValue),
                    "Promised type \(type.rawValue) must be skipped by snapshotRepresentations"
                )
            }
            if item[.png] != nil {
                XCTAssertNil(
                    item[.tiff],
                    "Redundant TIFF alongside PNG must be skipped by snapshotRepresentations"
                )
            }
        }
    }

    // MARK: - Populated-board end-to-end headless expansion benchmarks

    func testEndToEndExpansionWithRichTextClipboard() throws {
        try BenchmarkGate.requireBenchMode()
        let snippet = makeSnippet(
            title: "Populated rich-text greeting",
            trigger: ";poprt",
            replacement: "Expanded with rich-text clipboard intact"
        )
        let driver = try ExpansionHotPathBenchmarkTests.HeadlessExpansionDriver(
            snippets: [snippet],
            bundleID: "dev.devtype.populated-richtext"
        )
        let expectedItems = InjectionHarness.richTextClipboardFixture()
        XCTAssertTrue(driver.harness.seedUserClipboardItems(expectedItems))
        let beforeRepresentations = driver.harness.snapshotCurrentClipboardRepresentations()
        XCTAssertEqual(beforeRepresentations, expectedItems)

        BenchmarkGate.assertWithin(
            "E2E expansion with populated rich-text clipboard",
            metricID: "pasteboard.e2e_populated_rich_text_expansion",
            suite: Self.benchmarkSuite,
            ceilingMs: Ceiling.e2eRichTextExpansionMs,
            warmup: 1,
            runs: 3
        ) {
            let restoresBefore = driver.harness.telemetry.recentClipboardRestoreDurations().count
            XCTAssertTrue(driver.expand(trigger: ";poprt"))
            waitForRestore(in: driver, previousRestoreCount: restoresBefore)
            XCTAssertEqual(
                driver.harness.page.value(of: driver.harness.field),
                "Expanded with rich-text clipboard intact"
            )
            XCTAssertEqual(
                driver.harness.snapshotCurrentClipboardRepresentations(),
                beforeRepresentations
            )
        }

        let latestStage = try XCTUnwrap(driver.harness.telemetry.recentStageLatencies().last)
        XCTAssertGreaterThanOrEqual(latestStage.durations.clipboardSnapshot, 0)
        XCTAssertEqual(
            latestStage.durations.componentSum,
            latestStage.durations.total,
            accuracy: 0.001
        )
        XCTAssertNotNil(
            driver.harness.telemetry.clipboardRestoreRollupsByBundle()["dev.devtype.populated-richtext"]
        )
    }

    func testEndToEndExpansionWithNearCap4MiBClipboard() throws {
        try BenchmarkGate.requireBenchMode()
        let snippet = makeSnippet(
            title: "Populated near-cap greeting",
            trigger: ";pop4m",
            replacement: "Expanded with 4 MiB clipboard intact"
        )
        let driver = try ExpansionHotPathBenchmarkTests.HeadlessExpansionDriver(
            snippets: [snippet],
            bundleID: "dev.devtype.populated-nearcap"
        )
        let expectedItems = InjectionHarness.nearCapClipboardFixture()
        XCTAssertTrue(driver.harness.seedUserClipboardItems(expectedItems))
        let beforeRepresentations = driver.harness.snapshotCurrentClipboardRepresentations()
        XCTAssertEqual(beforeRepresentations, expectedItems)

        BenchmarkGate.assertWithin(
            "E2E expansion with near-cap 4 MiB / 8-item clipboard",
            metricID: "pasteboard.e2e_populated_near_cap_expansion",
            suite: Self.benchmarkSuite,
            ceilingMs: Ceiling.e2eNearCapExpansionMs,
            warmup: 1,
            runs: 3
        ) {
            let restoresBefore = driver.harness.telemetry.recentClipboardRestoreDurations().count
            XCTAssertTrue(driver.expand(trigger: ";pop4m"))
            waitForRestore(in: driver, previousRestoreCount: restoresBefore)
            XCTAssertEqual(
                driver.harness.page.value(of: driver.harness.field),
                "Expanded with 4 MiB clipboard intact"
            )
            XCTAssertEqual(
                driver.harness.snapshotCurrentClipboardRepresentations(),
                beforeRepresentations
            )
        }

        let latestStage = try XCTUnwrap(driver.harness.telemetry.recentStageLatencies().last)
        XCTAssertGreaterThanOrEqual(latestStage.durations.clipboardSnapshot, 0)
        XCTAssertEqual(
            latestStage.durations.componentSum,
            latestStage.durations.total,
            accuracy: 0.001
        )
        XCTAssertNotNil(
            driver.harness.telemetry.clipboardRestoreRollupsByBundle()["dev.devtype.populated-nearcap"]
        )
    }
}
