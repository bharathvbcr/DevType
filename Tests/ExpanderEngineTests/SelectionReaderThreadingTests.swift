import ApplicationServices
import XCTest
@testable import ExpanderEngine

/// The thread contract of `SelectionReader.readQueue`: nothing it runs may call a main-only API.
///
/// macOS 27 traps (`dispatch_assert_queue`) on the first main-only HIToolbox call, and
/// `NSWorkspace` is not documented as thread safe. These tests drive the whole explicit-action
/// read — AX probes, the live re-checks, the brokered-copy tier — through `Platform` and the
/// checker's probe seam and record which thread each seam ran on. Pattern:
/// `KeyboardLayoutStateTests`.
final class SelectionReaderThreadingTests: XCTestCase {
    private static let sourcePID: pid_t = 4242

    private final class Recorder {
        private let lock = NSLock()
        private var mainOnlyOffMain: [String] = []
        private var axOnMain: [String] = []
        private var calls: [String] = []

        func mainOnly(_ name: String) {
            lock.lock(); defer { lock.unlock() }
            calls.append(name)
            if !Thread.isMainThread { mainOnlyOffMain.append(name) }
        }

        /// IPC that must never run on main (it blocks for the target app's reply).
        func offMainOnly(_ name: String) {
            lock.lock(); defer { lock.unlock() }
            calls.append(name)
            if Thread.isMainThread { axOnMain.append(name) }
        }

        func note(_ name: String) {
            lock.lock(); calls.append(name); lock.unlock()
        }

        var violationsOffMain: [String] { lock.lock(); defer { lock.unlock() }; return mainOnlyOffMain }
        var ipcOnMain: [String] { lock.lock(); defer { lock.unlock() }; return axOnMain }
        func count(_ name: String) -> Int {
            lock.lock(); defer { lock.unlock() }
            return calls.filter { $0 == name }.count
        }
    }

    private func platform(
        _ recorder: Recorder,
        isElementSecure: @escaping (AXContextChecker, AXUIElement) -> Bool = { _, _ in false }
    ) -> SelectionReader.Platform {
        SelectionReader.Platform(
            frontmostApp: {
                recorder.mainOnly("frontmostApp")
                return .init(pid: Self.sourcePID, bundleID: "com.example.threading-test")
            },
            isAXTrusted: { _ in recorder.note("isAXTrusted"); return true },
            canPostEvents: { recorder.note("canPostEvents"); return true },
            isSecureInputActive: { recorder.note("isSecureInputActive"); return false },
            isElementSecure: { checker, element in
                recorder.offMainOnly("isElementSecure")
                return isElementSecure(checker, element)
            },
            isProcessFrontmost: { pid in
                recorder.note("isProcessFrontmost")
                return pid == Self.sourcePID
            }
        )
    }

    private func checker(_ recorder: Recorder, candidates: [AXUIElement] = []) -> AXContextChecker {
        AXContextChecker(
            settle: AXSettleRetry(
                delay: 0, isMainThread: { false }, sleep: { _ in }, scheduleOnMain: { _, work in work() }
            ),
            focusProbes: { _ in
                recorder.offMainOnly("focusProbes")
                let summary = candidates.isEmpty
                    ? "systemWide:noValue appScoped:noValue chain:noValue"
                    : "systemWide:available"
                return .init(candidates: candidates, summary: summary)
            },
            manualAccessibilityWrite: { _ in
                recorder.offMainOnly("manualAccessibilityWrite")
                return .attributeUnsupported
            }
        )
    }

    private func read(_ recorder: Recorder, from queue: DispatchQueue? = nil) -> SelectionReader.Outcome? {
        let delivered = expectation(description: "read delivered")
        var outcome: SelectionReader.Outcome?
        var deliveredOnMain = false
        let monitor = SelectionMonitor(
            defaults: UserDefaults(suiteName: "SelectionReaderThreadingTests.\(UUID().uuidString)")!,
            environment: .fixed()
        )
        let start = {
            SelectionReader.readExplicitAIAction(
                checker: self.checker(recorder),
                muteStore: AppMuteStore(fileURL: FileManager.default.temporaryDirectory
                    .appendingPathComponent("threading-mute-\(UUID().uuidString).json")),
                monitor: monitor,
                now: Date(),
                diagnostics: nil,
                clipboardCapture: {
                    recorder.offMainOnly("clipboardCapture")
                    return .captured("selected by the copy tier")
                },
                platform: self.platform(recorder)
            ) {
                outcome = $0
                deliveredOnMain = Thread.isMainThread
                delivered.fulfill()
            }
        }
        if let queue { queue.async(execute: start) } else { start() }
        wait(for: [delivered], timeout: 30)
        XCTAssertTrue(deliveredOnMain, "The outcome is delivered on main")
        return outcome
    }

    private func assertCopyTierRan(_ outcome: SelectionReader.Outcome?, _ recorder: Recorder,
                                   file: StaticString = #filePath, line: UInt = #line) {
        guard case .selection(let result)? = outcome else {
            return XCTFail("The ladder never reached the ⌘C tier: \(String(describing: outcome))",
                           file: file, line: line)
        }
        XCTAssertEqual(result.text, "selected by the copy tier", file: file, line: line)
        XCTAssertEqual(recorder.count("clipboardCapture"), 1, file: file, line: line)
    }

    /// Every tier of the explicit read, from a main-thread gesture: the one main-only seam
    /// (`NSWorkspace`) runs once, on main, before dispatch; the AX IPC and the copy never touch main.
    func testExplicitReadTouchesMainOnlyAPIsOnlyOnMain() {
        let recorder = Recorder()
        let outcome = read(recorder)
        assertCopyTierRan(outcome, recorder)
        XCTAssertEqual(recorder.violationsOffMain, [], "A main-only API ran on readQueue")
        XCTAssertEqual(recorder.ipcOnMain, [], "AX / copy IPC ran on the main thread")
        XCTAssertEqual(recorder.count("frontmostApp"), 1, "Resolved once per read, before dispatch")
        XCTAssertGreaterThan(recorder.count("focusProbes"), 0, "The AX tier must have run")
        XCTAssertEqual(recorder.count("isProcessFrontmost"), 1, "The live pre-copy re-check")
    }

    /// A caller off main (a future caller, a Task) must not smuggle `NSWorkspace` onto its own
    /// thread, nor block waiting for main.
    func testExplicitReadFromABackgroundCallerStillResolvesFrontmostOnMain() {
        let recorder = Recorder()
        let outcome = read(recorder, from: DispatchQueue(label: "test.background-caller"))
        assertCopyTierRan(outcome, recorder)
        XCTAssertEqual(recorder.violationsOffMain, [], "A main-only API ran off main")
        XCTAssertEqual(recorder.count("frontmostApp"), 1)
    }

    /// The pre-copy pid gate must fail closed when the source app is no longer active.
    func testCopyTierIsRefusedWhenSourceAppIsNoLongerActive() {
        let recorder = Recorder()
        var plat = platform(recorder)
        plat.isProcessFrontmost = { _ in recorder.note("isProcessFrontmost"); return false }
        let delivered = expectation(description: "delivered")
        var outcome: SelectionReader.Outcome?
        SelectionReader.readExplicitAIAction(
            checker: checker(recorder),
            muteStore: AppMuteStore(fileURL: FileManager.default.temporaryDirectory
                .appendingPathComponent("threading-mute-\(UUID().uuidString).json")),
            monitor: SelectionMonitor(
                defaults: UserDefaults(suiteName: "SelectionReaderThreadingTests.\(UUID().uuidString)")!,
                environment: .fixed()
            ),
            now: Date(),
            diagnostics: nil,
            clipboardCapture: { recorder.note("clipboardCapture"); return .captured("must not run") },
            platform: plat
        ) { outcome = $0; delivered.fulfill() }
        wait(for: [delivered], timeout: 30)
        XCTAssertEqual(recorder.count("clipboardCapture"), 0)
        if case .selection? = outcome { XCTFail("Copied from an app that lost focus") }
    }

    /// A focused `AXSecureTextField` (even with Secure Event Input off) must refuse the read off
    /// main, skip widening and clipboard fallback, and never fall back to a cached selection.
    func testSecureFieldRefusesReadSkipsWideningAndClipboardFallbackOffMain() {
        let recorder = Recorder()
        let secureElement = AXUIElementCreateApplication(Self.sourcePID)
        let diagnostics = AIDiagnosticsStore()
        let monitor = SelectionMonitor(
            defaults: UserDefaults(suiteName: "SelectionReaderThreadingTests.\(UUID().uuidString)")!,
            environment: .fixed()
        )
        monitor.seedCacheForTesting(
            SelectionMonitor.CachedSelection(
                text: "stale cached selection",
                bundleID: "com.example.threading-test",
                changeToken: 1,
                timestamp: Date()
            ),
            element: secureElement
        )

        let delivered = expectation(description: "delivered")
        var outcome: SelectionReader.Outcome?
        var deliveredOnMain = false
        SelectionReader.readExplicitAIAction(
            checker: checker(recorder, candidates: [secureElement]),
            muteStore: AppMuteStore(fileURL: FileManager.default.temporaryDirectory
                .appendingPathComponent("threading-mute-\(UUID().uuidString).json")),
            monitor: monitor,
            now: Date(),
            diagnostics: diagnostics,
            clipboardCapture: {
                recorder.offMainOnly("clipboardCapture")
                return .captured("must not run")
            },
            platform: platform(recorder, isElementSecure: { _, _ in true }),
            completion: {
                outcome = $0
                deliveredOnMain = Thread.isMainThread
                delivered.fulfill()
            }
        )
        wait(for: [delivered], timeout: 30)

        XCTAssertTrue(deliveredOnMain, "The outcome is delivered on main")
        XCTAssertEqual(outcome?.failure, .secureInputActive)
        XCTAssertEqual(recorder.count("isElementSecure"), 1)
        XCTAssertEqual(recorder.count("clipboardCapture"), 0)
        XCTAssertEqual(recorder.violationsOffMain, [], "A main-only API ran on readQueue")
        XCTAssertEqual(recorder.ipcOnMain, [], "Secure-field AX check ran on the main thread")
        let record = diagnostics.recentSelectionReads().last
        XCTAssertEqual(record?.outcome, "secureInput")
        XCTAssertEqual(record?.probeSummary.contains("secureField"), true)
        XCTAssertEqual(record?.probeSummary.contains("widened:"), false)
    }

    /// If multiple focused elements are returned by the probe ladder and any of them is secure,
    /// probing must stop immediately and fail closed without checking further elements or widening.
    func testMultipleProbedElementsFailClosedWhenAnyElementIsSecure() {
        let recorder = Recorder()
        let first = AXUIElementCreateApplication(1)
        let second = AXUIElementCreateApplication(2)
        let third = AXUIElementCreateApplication(3)

        let delivered = expectation(description: "delivered")
        var outcome: SelectionReader.Outcome?
        SelectionReader.readExplicitAIAction(
            checker: checker(recorder, candidates: [first, second, third]),
            muteStore: AppMuteStore(fileURL: FileManager.default.temporaryDirectory
                .appendingPathComponent("threading-mute-\(UUID().uuidString).json")),
            monitor: SelectionMonitor(
                defaults: UserDefaults(suiteName: "SelectionReaderThreadingTests.\(UUID().uuidString)")!,
                environment: .fixed()
            ),
            now: Date(),
            diagnostics: nil,
            clipboardCapture: {
                recorder.offMainOnly("clipboardCapture")
                return .captured("must not run")
            },
            platform: platform(recorder, isElementSecure: { _, element in
                CFEqual(element, second)
            }),
            completion: {
                outcome = $0
                delivered.fulfill()
            }
        )
        wait(for: [delivered], timeout: 30)

        XCTAssertEqual(outcome?.failure, .secureInputActive)
        XCTAssertEqual(recorder.count("isElementSecure"), 2, "Must stop probing once a secure field is seen")
        XCTAssertEqual(recorder.count("clipboardCapture"), 0)
        XCTAssertEqual(recorder.ipcOnMain, [])
    }

    /// Clipboard fallback and live AX reads must carry the selection-owning `sourcePID` on
    /// `SelectionReader.Result` and forward it into `SelectionReplacement`, without touching
    /// main-only APIs off the main thread.
    func testExplicitReadsPopulateSourcePIDForClipboardFallbackAndLiveAX() {
        // 1. Clipboard fallback carries frontmostPID into Result and SelectionReplacement.
        let copyRecorder = Recorder()
        let copyOutcome = read(copyRecorder)
        assertCopyTierRan(copyOutcome, copyRecorder)
        XCTAssertEqual(copyOutcome?.result?.sourcePID, Self.sourcePID)
        XCTAssertEqual(copyOutcome?.result?.replacement?.sourcePID, Self.sourcePID)
        XCTAssertEqual(copyOutcome?.result?.replacement?.requiresEvidence, false)
        XCTAssertEqual(copyRecorder.violationsOffMain, [])

        // 2. An element still owned by another ordinary app (mid app-switch) binds to that app.
        let elementPID: pid_t = 7_331
        let otherApp = readLiveElement(ownedBy: elementPID, isRegularApp: true)
        XCTAssertEqual(otherApp?.result?.text, "live ax text")
        XCTAssertEqual(otherApp?.result?.sourcePID, elementPID)
        XCTAssertEqual(otherApp?.result?.replacement?.sourcePID, elementPID)

        // 3. An element served by a helper process (WebKit's WebContent) binds to the frontmost
        // app. The helper is never frontmost, so binding to it would refuse every replacement.
        let helper = readLiveElement(ownedBy: elementPID, isRegularApp: false)
        XCTAssertEqual(helper?.result?.text, "live ax text")
        XCTAssertEqual(helper?.result?.sourcePID, Self.sourcePID)
        XCTAssertEqual(helper?.result?.replacement?.sourcePID, Self.sourcePID)
    }

    private func readLiveElement(ownedBy pid: pid_t, isRegularApp: Bool) -> SelectionReader.Outcome? {
        let recorder = Recorder()
        var livePlatform = platform(recorder)
        livePlatform.isRegularApp = { _ in isRegularApp }
        livePlatform.readElementSelection = { _, _, _, _ in
            recorder.offMainOnly("readElementSelection")
            return SelectionReader.ElementRead(
                text: "live ax text",
                timedOut: false,
                via: .selectedText
            )
        }

        let delivered = expectation(description: "live read delivered")
        var outcome: SelectionReader.Outcome?
        SelectionReader.readExplicitAIAction(
            checker: checker(recorder, candidates: [AXUIElementCreateApplication(pid)]),
            muteStore: AppMuteStore(fileURL: FileManager.default.temporaryDirectory
                .appendingPathComponent("threading-mute-\(UUID().uuidString).json")),
            monitor: SelectionMonitor(
                defaults: UserDefaults(suiteName: "SelectionReaderThreadingTests.\(UUID().uuidString)")!,
                environment: .fixed()
            ),
            now: Date(),
            diagnostics: nil,
            clipboardCapture: {
                recorder.offMainOnly("clipboardCapture")
                return .captured("must not run")
            },
            platform: livePlatform,
            completion: {
                outcome = $0
                delivered.fulfill()
            }
        )
        wait(for: [delivered], timeout: 30)

        XCTAssertEqual(recorder.count("clipboardCapture"), 0)
        XCTAssertEqual(recorder.violationsOffMain, [])
        XCTAssertEqual(recorder.ipcOnMain, [])
        return outcome
    }

    func testDeliveryPIDIgnoresHelperProcessesOnly() {
        let own: pid_t = 100
        let app: pid_t = 200
        let helper: pid_t = 300
        func deliveryPID(_ elementPID: pid_t?) -> pid_t? {
            SelectionReader.deliveryPID(elementPID: elementPID, ownPID: own, isRegularApp: { $0 == app })
        }
        XCTAssertEqual(deliveryPID(app), app)
        XCTAssertEqual(deliveryPID(own), own, "DevType runs as an accessory app but is still itself")
        XCTAssertNil(deliveryPID(helper))
        XCTAssertNil(deliveryPID(nil))
    }
}
