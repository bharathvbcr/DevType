import ApplicationServices
import BenchmarkTestSupport
import XCTest
@testable import ExpanderEngine

/// Main-thread time per AX selection-changed notification, before and after the callback was
/// reduced to a hop (ft-06d301ac item 1).
///
/// Tier 1 (`testAlgorithmicNotificationHopBeatsInlineRefresh`) runs on every CI job with
/// `DEVTYPE_BENCH` unset using thread CPU time. Tier 2 (`testMainThreadTimePerNotification`)
/// requires `DEVTYPE_BENCH=1` and emits a structured JSON metric for release baseline tracking.
///
/// The AX round-trips are *simulated* through `Environment.axReads` with a fixed busy-wait per
/// read, so the numbers are deterministic and comparable but are not a measurement of any real
/// app's AX latency. Both arms run the same refresh body; "before" runs it inline on main
/// exactly as the callback used to, "after" calls the real callback and times only what it does
/// on main. Arms are interleaved and the minimum of N is reported.
final class SelectionMonitorBenchmarkTests: XCTestCase {
    /// Per-read costs, a conservative lower bound for a healthy app (the engine-wide AX timeout
    /// is 50 ms per call; Chromium and large selections cost far more).
    private let queryMicros = 400.0
    private let ownerMicros = 100.0
    private let selectedTextMicros = 400.0

    private func spin(_ micros: Double) {
        let deadline = DispatchTime.now().uptimeNanoseconds + UInt64(micros * 1_000)
        while DispatchTime.now().uptimeNanoseconds < deadline {}
    }

    private func makeMonitor() -> SelectionMonitor {
        let suite = "SelectionMonitorBenchmarkTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: SelectionMonitor.featureEnabledDefaultsKey)
        let element = AXUIElementCreateSystemWide()
        var environment = SelectionMonitor.Environment.fixed()
        environment.frontmostBundleID = { "com.example.bench" }
        environment.axReads = SelectionMonitor.AXReads(
            isProcessTrusted: { true },
            queryFocusedElement: { self.spin(self.queryMicros); return .available(element) },
            isElementSecure: { _ in false },
            ownerBundleID: { _ in self.spin(self.ownerMicros); return nil },
            copySelectedText: { _, _ in self.spin(self.selectedTextMicros); return "benchmark selection" }
        )
        return SelectionMonitor(defaults: defaults, environment: environment)
    }

    func testAlgorithmicNotificationHopBeatsInlineRefresh() {
        let monitor = makeMonitor()
        monitor.performRefreshInlineForBenchmark(bundleID: "com.example.bench")
        monitor.handleAXNotification()
        monitor.waitForRefreshesForTesting()

        var beforeMin = Double.infinity
        var afterMin = Double.infinity
        for _ in 0..<10 {
            beforeMin = min(beforeMin, BenchmarkGate.threadCPUMilliseconds {
                monitor.performRefreshInlineForBenchmark(bundleID: "com.example.bench")
            })
            afterMin = min(afterMin, BenchmarkGate.threadCPUMilliseconds {
                monitor.handleAXNotification()
            })
            monitor.waitForRefreshesForTesting()
        }
        XCTAssertLessThan(
            afterMin,
            beforeMin / 4,
            "notification hop (\(afterMin) ms) must cost less than a quarter of inline AX reads (\(beforeMin) ms)"
        )
    }

    func testMainThreadTimePerNotification() throws {
        try BenchmarkGate.requireBenchMode()
        let monitor = makeMonitor()
        let rounds = 25
        var before: [Double] = []
        var after: [Double] = []
        // Warm both arms, then interleave.
        monitor.performRefreshInlineForBenchmark(bundleID: "com.example.bench")
        monitor.handleAXNotification()
        monitor.waitForRefreshesForTesting()
        for _ in 0..<rounds {
            before.append(BenchmarkGate.measure(warmup: 0, runs: 1) {
                monitor.performRefreshInlineForBenchmark(bundleID: "com.example.bench")
            })
            after.append(BenchmarkGate.measure(warmup: 0, runs: 1) {
                monitor.handleAXNotification()
            })
            monitor.waitForRefreshesForTesting()   // keep the background read out of the next sample
        }
        let beforeMin = before.min() ?? 0
        let afterMin = after.min() ?? 0
        print(String(format: "  SelectionMonitor main-thread time/notification (simulated AX %.1f ms of reads):",
                     (queryMicros + ownerMicros + selectedTextMicros) / 1000))
        print(String(format: "    before (inline on main)   min %.3f ms  median %.3f ms",
                     beforeMin, before.sorted()[rounds / 2]))
        print(String(format: "    after  (hop to queue)     min %.3f ms  median %.3f ms",
                     afterMin, after.sorted()[rounds / 2]))
        BenchmarkGate.recordMetric(
            id: "selection_monitor.hop_ms",
            suite: "SelectionMonitorBenchmarkTests",
            measuredMs: afterMin,
            ceilingMs: 5.0
        )
        XCTAssertLessThan(afterMin, beforeMin / 4, "The callback must cost a small fraction of the inline read")
    }

    /// Coalesced per-keystroke caret refreshes in an Electron-style app (where primary
    /// `kAXSelectedText` returns empty and caret context runs via the fallback ladder) must not
    /// block the main thread and must stay within the `fallbackLadderMinInterval` IPC rate limit.
    func testCoalescedPerKeystrokeElectronCaretRefreshStaysOffMainAndRateLimited() {
        let suite = "SelectionMonitorBenchmarkTests.electron.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: SelectionMonitor.aiEnabledDefaultsKey)
        defaults.set(true, forKey: SelectionMonitor.writingContextEnabledDefaultsKey)

        let element = AXUIElementCreateSystemWide()
        let countLock = NSLock()
        var caretIPCReads = 0
        var clock = Date(timeIntervalSinceReferenceDate: 10_000.0)

        var environment = SelectionMonitor.Environment.fixed()
        environment.now = {
            countLock.lock()
            defer { countLock.unlock() }
            return clock
        }
        environment.frontmostBundleID = { "com.microsoft.VSCode" }
        environment.axReads = SelectionMonitor.AXReads(
            isProcessTrusted: { true },
            queryFocusedElement: {
                self.spin(self.queryMicros)
                return .available(element)
            },
            isElementSecure: { _ in false },
            ownerBundleID: { _ in
                self.spin(self.ownerMicros)
                return nil
            },
            copySelectedText: { _, _ in
                self.spin(self.selectedTextMicros)
                return nil
            },
            copyCaretContext: { _ in
                self.spin(self.selectedTextMicros)
                countLock.lock()
                caretIPCReads += 1
                countLock.unlock()
                return SelectionReader.CaretContext(
                    preCaretText: "func render() { ",
                    postCaretText: " }"
                )
            }
        )

        let monitor = SelectionMonitor(defaults: defaults, environment: environment)
        let burstCount = 60
        let burstMainMs = BenchmarkGate.threadCPUMilliseconds {
            for _ in 0..<burstCount {
                monitor.handleAXNotification()
            }
        }
        monitor.waitForRefreshesForTesting()

        let inlineSingleMs = BenchmarkGate.threadCPUMilliseconds {
            countLock.lock()
            clock = clock.addingTimeInterval(SelectionMonitor.fallbackLadderMinInterval + 0.05)
            countLock.unlock()
            monitor.performRefreshInlineForBenchmark(bundleID: "com.microsoft.VSCode")
        }

        countLock.lock()
        let totalCaretReads = caretIPCReads
        countLock.unlock()

        XCTAssertLessThanOrEqual(
            totalCaretReads,
            2,
            "A 60-keystroke burst within fallbackLadderMinInterval plus one post-window refresh must execute at most 2 caret IPC reads"
        )
        XCTAssertLessThan(
            burstMainMs,
            inlineSingleMs * 5,
            "60 coalesced notification hops on main (\(burstMainMs) ms) must stay far below uncoalesced inline AX IPC"
        )
        XCTAssertEqual(monitor.rawCachedCaretContext()?.preCaretText, "func render() { ")
    }
}
