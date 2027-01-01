import ApplicationServices
import XCTest
@testable import ExpanderEngine

/// `SelectionMonitor`'s AX observer callback runs on the main run loop. It must read no AX
/// attribute there: every round-trip (`isProcessTrusted`, focus query, owner lookup, selected
/// text) belongs on `refreshQueue`. These tests drive the callback through `Environment.axReads`
/// and record the thread each read ran on; the focus query is held on a semaphore so a handler
/// that did the read inline would hang instead of returning.
final class SelectionMonitorThreadingTests: XCTestCase {
    private final class Reads {
        private let lock = NSLock()
        private var onMain: [String] = []
        private var offMain: [String] = []
        private var frontmostOffMain = 0
        private var frontmostCalls = 0
        let gate = DispatchSemaphore(value: 0)
        let firstQueryStarted = DispatchSemaphore(value: 0)
        var blockFirstQuery = false
        private var queries = 0

        func read(_ name: String) {
            lock.lock(); defer { lock.unlock() }
            if Thread.isMainThread { onMain.append(name) } else { offMain.append(name) }
        }

        func frontmost() -> Int {
            lock.lock(); defer { lock.unlock() }
            frontmostCalls += 1
            if !Thread.isMainThread { frontmostOffMain += 1 }
            return frontmostCalls
        }

        /// Returns true for the first query when it should be held.
        func queryStarted() -> Bool {
            lock.lock(); defer { lock.unlock() }
            queries += 1
            return queries == 1 && blockFirstQuery
        }

        var axReadsOnMain: [String] { lock.lock(); defer { lock.unlock() }; return onMain }
        var axReadsOffMain: [String] { lock.lock(); defer { lock.unlock() }; return offMain }
        var frontmostReadsOffMain: Int { lock.lock(); defer { lock.unlock() }; return frontmostOffMain }
        var frontmostReads: Int { lock.lock(); defer { lock.unlock() }; return frontmostCalls }
        var queryCount: Int { lock.lock(); defer { lock.unlock() }; return queries }
    }

    private let element = AXUIElementCreateSystemWide()

    private func makeMonitor(
        _ reads: Reads,
        enabled: Bool = true,
        isElementSecure: @escaping (AXUIElement) -> Bool = { _ in false },
        selectedText: @escaping () -> String? = { "picked text" },
        selectedRange: @escaping () -> NSRange? = { nil }
    ) -> SelectionMonitor {
        let defaults = UserDefaults(suiteName: "SelectionMonitorThreadingTests.\(UUID().uuidString)")!
        defaults.set(enabled, forKey: SelectionMonitor.typedTriggersEnabledDefaultsKey)
        var environment = SelectionMonitor.Environment.fixed()
        environment.frontmostBundleID = { "com.example.app.\(reads.frontmost())" }
        environment.axReads = SelectionMonitor.AXReads(
            isProcessTrusted: { reads.read("isProcessTrusted"); return true },
            queryFocusedElement: {
                reads.read("queryFocusedElement")
                if reads.queryStarted() {
                    reads.firstQueryStarted.signal()
                    reads.gate.wait()
                }
                return .available(self.element)
            },
            isElementSecure: { element in
                reads.read("isElementSecure")
                return isElementSecure(element)
            },
            ownerBundleID: { _ in reads.read("ownerBundleID"); return nil },
            copySelectedText: { _, _ in reads.read("copySelectedText"); return selectedText() },
            selectedRange: { _ in selectedRange() }
        )
        return SelectionMonitor(defaults: defaults, environment: environment)
    }

    func testNotificationHandlerReadsNoAXAttributeOnMain() {
        let reads = Reads()
        reads.blockFirstQuery = true
        let monitor = makeMonitor(reads)

        XCTAssertTrue(Thread.isMainThread)
        monitor.handleAXNotification()   // returns although the focus query is still blocked
        XCTAssertEqual(reads.firstQueryStarted.wait(timeout: .now() + 10), .success,
                       "The read must have started on the refresh queue")
        XCTAssertEqual(reads.axReadsOnMain, [], "The callback read AX on the main thread")

        reads.gate.signal()
        monitor.waitForRefreshesForTesting()
        XCTAssertEqual(reads.axReadsOnMain, [])
        XCTAssertEqual(reads.axReadsOffMain,
                       ["isProcessTrusted", "queryFocusedElement", "isElementSecure", "ownerBundleID", "copySelectedText"],
                       "The whole read ran off main, in order, with the cheap attribute first")
        XCTAssertEqual(reads.frontmostReads, 1)
        XCTAssertEqual(reads.frontmostReadsOffMain, 0, "NSWorkspace is main-only: resolved in the callback")
        XCTAssertEqual(monitor.rawCachedSelection()?.text, "picked text")
        XCTAssertEqual(monitor.rawCachedSelection()?.bundleID, "com.example.app.1")
    }

    /// A cached selection binds to the frontmost app when the element's owner is only a helper
    /// process, and to the owning app when it is a real one.
    func testRefreshBindsSourcePIDToTheAppNeverToAHelperProcess() {
        func cachedPID(ownerPID: pid_t?) -> pid_t? {
            let defaults = UserDefaults(suiteName: "SelectionMonitorThreadingTests.\(UUID().uuidString)")!
            defaults.set(true, forKey: SelectionMonitor.typedTriggersEnabledDefaultsKey)
            var environment = SelectionMonitor.Environment.fixed()
            environment.frontmostBundleID = { "com.apple.Safari" }
            environment.frontmostPID = { 4_242 }
            environment.axReads = SelectionMonitor.AXReads(
                isProcessTrusted: { true },
                queryFocusedElement: { .available(self.element) },
                ownerBundleID: { _ in nil },
                copySelectedText: { _, _ in "picked text" },
                ownerPID: { _ in ownerPID }
            )
            let monitor = SelectionMonitor(defaults: defaults, environment: environment)
            monitor.handleAXNotification()
            monitor.waitForRefreshesForTesting()
            return monitor.rawCachedSelection()?.sourcePID
        }
        XCTAssertEqual(cachedPID(ownerPID: nil), 4_242)
        XCTAssertEqual(cachedPID(ownerPID: 7_331), 7_331)
    }

    /// The typed path places the trigger against this range, so a range read after the selection
    /// moved must not be stored beside the older text.
    func testTheRangeIsCachedOnlyWhenItCanBeThatTextsOwn() {
        let own = NSRange(location: 7, length: "picked text".utf16.count)
        for (reported, expected) in [
            (own, own), (NSRange(location: 7, length: 3), nil), (NSRange(location: 7, length: 0), nil), (nil, nil)
        ] as [(NSRange?, NSRange?)] {
            let monitor = makeMonitor(Reads(), selectedRange: { reported })
            monitor.handleAXNotification()
            monitor.waitForRefreshesForTesting()
            XCTAssertEqual(monitor.rawCachedSelection()?.text, "picked text")
            XCTAssertEqual(monitor.rawCachedSelection()?.range, expected)
        }
    }

    /// A burst arriving while a read is held collapses to the running read plus ONE follow-up that
    /// carries the newest snapshot — never a backlog of stale ones overwriting it.
    func testBurstOfNotificationsCoalescesAndTheNewestWins() {
        let reads = Reads()
        reads.blockFirstQuery = true
        let monitor = makeMonitor(reads)

        monitor.handleAXNotification()
        XCTAssertEqual(reads.firstQueryStarted.wait(timeout: .now() + 10), .success)
        for _ in 0..<49 { monitor.handleAXNotification() }
        reads.gate.signal()
        monitor.waitForRefreshesForTesting()

        XCTAssertEqual(reads.queryCount, 2, "50 notifications -> the held read and one coalesced follow-up")
        XCTAssertEqual(monitor.rawCachedSelection()?.bundleID, "com.example.app.50",
                       "The follow-up must carry the newest notification's snapshot")
        XCTAssertEqual(reads.axReadsOnMain, [])
    }

    /// `stop()` while a read is in flight: the late result must not resurrect the cache.
    func testStopWhileAReadIsInFlightDropsItsResult() {
        let reads = Reads()
        reads.blockFirstQuery = true
        let monitor = makeMonitor(reads)

        monitor.handleAXNotification()
        XCTAssertEqual(reads.firstQueryStarted.wait(timeout: .now() + 10), .success)
        monitor.stop()   // main: clears and invalidates the in-flight read
        reads.gate.signal()
        monitor.waitForRefreshesForTesting()

        XCTAssertNil(monitor.rawCachedSelection(), "A read that finished after stop() stored its result")
    }

    /// A notification that was queued but not started when the monitor stopped never runs.
    func testStopDropsPendingNotifications() {
        let reads = Reads()
        reads.blockFirstQuery = true
        let monitor = makeMonitor(reads)

        monitor.handleAXNotification()
        XCTAssertEqual(reads.firstQueryStarted.wait(timeout: .now() + 10), .success)
        monitor.handleAXNotification()   // pending behind the held read
        monitor.stop()
        reads.gate.signal()
        monitor.waitForRefreshesForTesting()

        XCTAssertEqual(reads.queryCount, 1, "The pending refresh described a focus that stop() retired")
        XCTAssertNil(monitor.rawCachedSelection())
    }

    func testDisabledFeatureCostsNoHopAndNoRead() {
        let reads = Reads()
        let monitor = makeMonitor(reads, enabled: false)
        monitor.handleAXNotification()
        monitor.waitForRefreshesForTesting()
        XCTAssertEqual(reads.axReadsOnMain + reads.axReadsOffMain, [])
        XCTAssertEqual(reads.frontmostReads, 0)
    }

    func testFreshDefaultsKeepPassiveMonitoringOffEvenThoughAIDefaultsOn() {
        let suite = "SelectionMonitorThreadingTests.fresh.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let reads = Reads()
        var environment = SelectionMonitor.Environment.fixed()
        environment.frontmostBundleID = { "com.example.app.\(reads.frontmost())" }
        environment.axReads = SelectionMonitor.AXReads(
            isProcessTrusted: { reads.read("isProcessTrusted"); return true },
            queryFocusedElement: { reads.read("queryFocusedElement"); return .available(self.element) },
            isElementSecure: { _ in reads.read("isElementSecure"); return false },
            ownerBundleID: { _ in reads.read("ownerBundleID"); return nil },
            copySelectedText: { _, _ in reads.read("copySelectedText"); return "picked text" }
        )

        let monitor = SelectionMonitor(defaults: defaults, environment: environment)
        XCTAssertFalse(monitor.isTypedTriggersEnabled)
        XCTAssertFalse(monitor.isFeatureEnabled)

        monitor.handleAXNotification()
        monitor.waitForRefreshesForTesting()
        XCTAssertEqual(reads.axReadsOnMain + reads.axReadsOffMain, [])
        XCTAssertEqual(reads.frontmostReads, 0)

        // Enabling typed triggers activates monitoring; disabling master AI stops it again
        // while leaving speech triggers independent.
        defaults.set(true, forKey: SelectionMonitor.typedTriggersEnabledDefaultsKey)
        XCTAssertTrue(monitor.isFeatureEnabled)

        defaults.set(false, forKey: SelectionMonitor.aiEnabledDefaultsKey)
        XCTAssertFalse(monitor.isFeatureEnabled)

        defaults.set(true, forKey: SelectionMonitor.speechTriggersEnabledDefaultsKey)
        XCTAssertTrue(monitor.isFeatureEnabled)
    }

    /// Focusing an `AXSecureTextField` clears any cached selection and returns before reading
    /// `copySelectedText`, with the secure-field check running off main.
    func testSecureFocusedElementClearsCacheSkipsSelectedTextReadOffMain() {
        let reads = Reads()
        let monitor = makeMonitor(reads, isElementSecure: { _ in true })
        seed(monitor, element: element)
        XCTAssertNotNil(monitor.rawCachedSelection())

        monitor.handleAXNotification()
        monitor.waitForRefreshesForTesting()

        XCTAssertNil(monitor.rawCachedSelection(), "Secure focus must clear any previously cached selection")
        XCTAssertEqual(reads.axReadsOnMain, [], "Secure-field check must run off main")
        XCTAssertEqual(
            reads.axReadsOffMain,
            ["isProcessTrusted", "queryFocusedElement", "isElementSecure"],
            "Refresh must stop before owner lookup and copySelectedText when focus is secure"
        )
    }

    func testBundlelessFrontmostClearsCacheAndSkipsAXReadsWhenMuted() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-selmon-bundleless-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let ruleStore = AppRuleStore(fileURL: dir.appendingPathComponent("app-rules.json"))
        ruleStore.setFilterMode(.onlyListed)
        let muteStore = AppMuteStore(ruleStore: ruleStore)

        for frontmost in [nil, "", "   "] as [String?] {
            let reads = Reads()
            let defaults = UserDefaults(suiteName: "SelectionMonitorThreadingTests.\(UUID().uuidString)")!
            defaults.set(true, forKey: SelectionMonitor.typedTriggersEnabledDefaultsKey)
            var environment = SelectionMonitor.Environment(
                isSecureInputActive: { false },
                isOwnProcessFrontmost: { false },
                isMuted: { muteStore.isMuted($0) },
                isTypedPathAllowed: { _ in true }
            )
            environment.frontmostBundleID = { frontmost }
            environment.axReads = SelectionMonitor.AXReads(
                isProcessTrusted: { reads.read("isProcessTrusted"); return true },
                queryFocusedElement: { reads.read("queryFocusedElement"); return .available(self.element) },
                isElementSecure: { _ in reads.read("isElementSecure"); return false },
                ownerBundleID: { _ in reads.read("ownerBundleID"); return nil },
                copySelectedText: { _, _ in reads.read("copySelectedText"); return "secret text" }
            )
            let monitor = SelectionMonitor(defaults: defaults, environment: environment)
            seed(monitor, element: element)
            XCTAssertNotNil(monitor.rawCachedSelection())

            monitor.handleAXNotification()
            monitor.waitForRefreshesForTesting()

            XCTAssertNil(monitor.rawCachedSelection(), "Bundleless frontmost process must clear cached selection")
            XCTAssertEqual(
                reads.axReadsOffMain,
                ["isProcessTrusted"],
                "Refresh must stop before querying focused element or reading AX text"
            )
        }
    }

    func testBundlelessElementOwnerClearsCacheBeforeReadingSelectedText() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-selmon-owner-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let ruleStore = AppRuleStore(fileURL: dir.appendingPathComponent("app-rules.json"))
        ruleStore.setFilterMode(.onlyListed)
        ruleStore.setEnabled(true, for: "com.apple.Safari")
        let muteStore = AppMuteStore(ruleStore: ruleStore)

        let reads = Reads()
        let defaults = UserDefaults(suiteName: "SelectionMonitorThreadingTests.\(UUID().uuidString)")!
        defaults.set(true, forKey: SelectionMonitor.typedTriggersEnabledDefaultsKey)
        var environment = SelectionMonitor.Environment(
            isSecureInputActive: { false },
            isOwnProcessFrontmost: { false },
            isMuted: { muteStore.isMuted($0) },
            isTypedPathAllowed: { _ in true }
        )
        environment.frontmostBundleID = { "com.apple.Safari" }
        environment.axReads = SelectionMonitor.AXReads(
            isProcessTrusted: { reads.read("isProcessTrusted"); return true },
            queryFocusedElement: { reads.read("queryFocusedElement"); return .available(self.element) },
            isElementSecure: { _ in reads.read("isElementSecure"); return false },
            ownerBundleID: { _ in reads.read("ownerBundleID"); return "" },
            copySelectedText: { _, _ in reads.read("copySelectedText"); return "secret text" }
        )
        let monitor = SelectionMonitor(defaults: defaults, environment: environment)
        seed(monitor, element: element)
        XCTAssertNotNil(monitor.rawCachedSelection())

        monitor.handleAXNotification()
        monitor.waitForRefreshesForTesting()

        XCTAssertNil(monitor.rawCachedSelection(), "Bundleless element owner must clear cached selection")
        XCTAssertEqual(
            reads.axReadsOffMain,
            ["isProcessTrusted", "queryFocusedElement", "isElementSecure", "ownerBundleID"],
            "Refresh must stop before copySelectedText when element owner is muted"
        )
    }

    // MARK: - consumeSelection

    private func seed(_ monitor: SelectionMonitor, element: AXUIElement) {
        monitor.seedCacheForTesting(
            SelectionMonitor.CachedSelection(
                text: "typed AI selection", bundleID: "com.example.app", changeToken: 1, timestamp: Date()),
            element: element
        )
    }

    /// The typed AI trigger already holds the focus it resolved; consuming must not query AX again.
    func testConsumeUsesTheCallersFocusAndRunsNoAXQuery() {
        let monitor = SelectionMonitor(defaults: .standard, environment: .fixed())
        seed(monitor, element: element)
        var consumed: SelectionMonitor.CachedSelection?
        let queries = FocusQueryProbe.counting {
            consumed = monitor.consumeSelection(rejectWeakAX: false, focusedElement: element)
        }
        XCTAssertEqual(consumed?.text, "typed AI selection")
        XCTAssertEqual(queries, 0, "consumeSelection must not issue a live focus query")
        XCTAssertNil(monitor.rawCachedSelection(), "single use")
    }

    /// Clicking or arrowing off a selection must not leave it armed for the next typed trigger, but
    /// the explicit paths keep the entry: the click may be on the palette about to use it.
    func testDismissedSelectionIsHiddenFromTheTypedPathOnly() {
        let monitor = SelectionMonitor(defaults: .standard, environment: .fixed())
        seed(monitor, element: element)
        monitor.noteSelectionDismissed()

        XCTAssertNil(monitor.cachedSelection(rejectWeakAX: false))
        XCTAssertFalse(monitor.hasWeakAXBlockedSelection())
        XCTAssertNil(monitor.consumeSelection(rejectWeakAX: false, focusedElement: element))
        XCTAssertEqual(monitor.rawCachedSelection()?.text, "typed AI selection")
    }

    func testANewSelectionAfterADismissalIsUsable() {
        let monitor = makeMonitor(Reads())
        seed(monitor, element: element)
        monitor.noteSelectionDismissed()
        monitor.handleAXNotification()
        monitor.waitForRefreshesForTesting()
        XCTAssertEqual(
            monitor.consumeSelection(rejectWeakAX: false, focusedElement: element)?.text, "picked text"
        )
    }

    /// The empty refresh a dismissal causes keeps last-known-good, so it must not lift the block.
    func testTheEmptyRefreshAfterADismissalDoesNotRearmTheSelection() {
        let monitor = makeMonitor(Reads(), selectedText: { "" })
        seed(monitor, element: element)
        monitor.noteSelectionDismissed()
        monitor.handleAXNotification()
        monitor.waitForRefreshesForTesting()
        XCTAssertNil(monitor.consumeSelection(rejectWeakAX: false, focusedElement: element))
        XCTAssertNotNil(monitor.rawCachedSelection())
    }

    /// A refresh already reading when the click landed may return the text just dismissed.
    func testARefreshInFlightAtTheDismissalDoesNotRearmTheTypedPath() {
        let reads = Reads()
        reads.blockFirstQuery = true
        let monitor = makeMonitor(reads)
        monitor.handleAXNotification()
        XCTAssertEqual(reads.firstQueryStarted.wait(timeout: .now() + 10), .success)
        monitor.noteSelectionDismissed()
        reads.gate.signal()
        monitor.waitForRefreshesForTesting()

        XCTAssertEqual(monitor.rawCachedSelection()?.text, "picked text")
        XCTAssertNil(monitor.consumeSelection(rejectWeakAX: false, focusedElement: element))
    }

    func testConsumeRefusesAndClearsWhenFocusIsADifferentElementOrUnresolved() {
        let monitor = SelectionMonitor(defaults: .standard, environment: .fixed())
        let other = AXUIElementCreateApplication(1)
        for focus in [other, nil] as [AXUIElement?] {
            seed(monitor, element: element)
            let queries = FocusQueryProbe.counting {
                XCTAssertNil(monitor.consumeSelection(rejectWeakAX: false, focusedElement: focus))
            }
            XCTAssertEqual(queries, 0)
            XCTAssertNil(monitor.rawCachedSelection(), "A mismatched focus clears last-known-good")
        }
    }
}
