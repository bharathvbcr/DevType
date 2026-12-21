import ApplicationServices
import Foundation
import XCTest
@testable import ExpanderEngine

final class CaretContextCacheTests: XCTestCase {
    private let primaryElement = AXUIElementCreateSystemWide()
    private let otherElement = AXUIElementCreateApplication(1)

    // MARK: - Helpers

    private final class ReadRecorder {
        private let lock = NSLock()
        private var onMain: [String] = []
        private var offMain: [String] = []
        private var caretReads = 0
        let gate = DispatchSemaphore(value: 0)
        let firstQueryStarted = DispatchSemaphore(value: 0)
        var blockFirstQuery = false
        private var queries = 0

        func record(_ name: String) {
            lock.lock()
            defer { lock.unlock() }
            if Thread.isMainThread {
                onMain.append(name)
            } else {
                offMain.append(name)
            }
        }

        func recordCaretRead() {
            lock.lock()
            defer { lock.unlock() }
            caretReads += 1
            if Thread.isMainThread {
                onMain.append("copyCaretContext")
            } else {
                offMain.append("copyCaretContext")
            }
        }

        func shouldBlockQuery() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            queries += 1
            return queries == 1 && blockFirstQuery
        }

        var readsOnMain: [String] {
            lock.lock()
            defer { lock.unlock() }
            return onMain
        }

        var readsOffMain: [String] {
            lock.lock()
            defer { lock.unlock() }
            return offMain
        }

        var caretReadCount: Int {
            lock.lock()
            defer { lock.unlock() }
            return caretReads
        }
    }

    private func makeMonitor(
        recorder: ReadRecorder,
        writingContextEnabled: Bool = true,
        typedTriggersEnabled: Bool = false,
        aiEnabled: Bool = true,
        secureInput: Bool = false,
        muted: Set<String> = [],
        isProcessTrusted: Bool = true,
        isElementSecure: @escaping (AXUIElement) -> Bool = { _ in false },
        now: @escaping () -> Date = Date.init,
        bundleID: @escaping () -> String? = { "com.microsoft.VSCode" },
        caretContext: @escaping (AXUIElement) -> SelectionReader.CaretContext? = { _ in
            SelectionReader.CaretContext(preCaretText: "Hello ", postCaretText: "world")
        }
    ) -> (SelectionMonitor, UserDefaults, String) {
        let suite = "CaretContextCacheTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.set(aiEnabled, forKey: SelectionMonitor.aiEnabledDefaultsKey)
        defaults.set(typedTriggersEnabled, forKey: SelectionMonitor.typedTriggersEnabledDefaultsKey)
        defaults.set(writingContextEnabled, forKey: SelectionMonitor.writingContextEnabledDefaultsKey)

        var environment = SelectionMonitor.Environment.fixed(
            secureInput: secureInput,
            muted: muted
        )
        environment.now = now
        environment.frontmostBundleID = bundleID
        environment.axReads = SelectionMonitor.AXReads(
            isProcessTrusted: {
                recorder.record("isProcessTrusted")
                return isProcessTrusted
            },
            queryFocusedElement: {
                recorder.record("queryFocusedElement")
                if recorder.shouldBlockQuery() {
                    recorder.firstQueryStarted.signal()
                    recorder.gate.wait()
                }
                return .available(self.primaryElement)
            },
            isElementSecure: { element in
                recorder.record("isElementSecure")
                return isElementSecure(element)
            },
            ownerBundleID: { _ in
                recorder.record("ownerBundleID")
                return nil
            },
            copySelectedText: { _, allowFallback in
                recorder.record(allowFallback ? "copySelectedText.fallback" : "copySelectedText.primary")
                return nil
            },
            copyCaretContext: { element in
                recorder.recordCaretRead()
                return caretContext(element)
            }
        )

        return (SelectionMonitor(defaults: defaults, environment: environment), defaults, suite)
    }

    // MARK: - SelectionMonitor Caret Cache & Preference Gate

    func testWritingContextPreferenceActivatesMonitorIndependentlyOfTypedTriggers() {
        let suite = "CaretContextCacheTests.pref.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let monitor = SelectionMonitor(defaults: defaults, environment: .fixed())
        XCTAssertFalse(monitor.isTypedTriggersEnabled)
        XCTAssertFalse(monitor.isWritingContextEnabled)
        XCTAssertFalse(monitor.isFeatureEnabled)

        defaults.set(true, forKey: SelectionMonitor.writingContextEnabledDefaultsKey)
        XCTAssertTrue(monitor.isWritingContextEnabled)
        XCTAssertTrue(monitor.isCaretContextCachingEnabled)
        XCTAssertTrue(monitor.isFeatureEnabled)
        XCTAssertFalse(monitor.isTypedTriggersEnabled)

        defaults.set(false, forKey: SelectionMonitor.aiEnabledDefaultsKey)
        XCTAssertFalse(monitor.isCaretContextCachingEnabled)
        XCTAssertFalse(monitor.isFeatureEnabled)
    }

    func testCollapsedCaretNotificationPopulatesCacheOffMainAndHonorsRateLimit() {
        let recorder = ReadRecorder()
        var currentTime = Date(timeIntervalSinceReferenceDate: 1_000.0)
        let (monitor, defaults, suite) = makeMonitor(
            recorder: recorder,
            now: { currentTime }
        )
        defer { defaults.removePersistentDomain(forName: suite) }

        XCTAssertTrue(Thread.isMainThread)
        monitor.handleAXNotification()
        monitor.waitForRefreshesForTesting()

        XCTAssertEqual(recorder.readsOnMain, [], "No AX read may execute on the main thread")
        XCTAssertEqual(recorder.caretReadCount, 1)

        let cached = monitor.cachedCaretContext(
            asOf: currentTime,
            focusedElement: primaryElement,
            requireSameElement: true
        )
        XCTAssertEqual(cached?.preCaretText, "Hello ")
        XCTAssertEqual(cached?.postCaretText, "world")
        XCTAssertEqual(cached?.bundleID, "com.microsoft.VSCode")
        XCTAssertEqual(cached?.matchesElement(primaryElement), true)

        // Second notification within fallbackLadderMinInterval must not re-run caret extraction.
        currentTime = currentTime.addingTimeInterval(SelectionMonitor.fallbackLadderMinInterval / 2)
        monitor.handleAXNotification()
        monitor.waitForRefreshesForTesting()
        XCTAssertEqual(recorder.caretReadCount, 1, "Caret refresh must honor fallbackLadderMinInterval")

        // Past fallbackLadderMinInterval, caret extraction may run again.
        currentTime = currentTime.addingTimeInterval(SelectionMonitor.fallbackLadderMinInterval)
        monitor.handleAXNotification()
        monitor.waitForRefreshesForTesting()
        XCTAssertEqual(recorder.caretReadCount, 2)
    }

    func testEpochInvalidationDropsStaleCaretRefreshOnStopOrSwitch() {
        let recorder = ReadRecorder()
        recorder.blockFirstQuery = true
        let (monitor, defaults, suite) = makeMonitor(recorder: recorder)
        defer { defaults.removePersistentDomain(forName: suite) }

        monitor.handleAXNotification()
        XCTAssertEqual(recorder.firstQueryStarted.wait(timeout: .now() + 5), .success)

        // Stop bumps epoch and clears cache while the background read is still in flight.
        monitor.stop()
        recorder.gate.signal()
        monitor.waitForRefreshesForTesting()

        XCTAssertNil(monitor.rawCachedCaretContext(), "In-flight caret read from a stale epoch must be dropped")
    }

    func testCachedCaretContextValidatesTTLAndElementIdentity() {
        let monitor = SelectionMonitor(defaults: .standard, environment: .fixed())
        let capturedAt = Date(timeIntervalSinceReferenceDate: 2_000.0)
        let entry = SelectionMonitor.CachedCaretContext(
            preCaretText: "Drafting reply: ",
            postCaretText: "Thanks!",
            bundleID: "com.google.Chrome",
            timestamp: capturedAt,
            element: primaryElement
        )
        monitor.seedCaretContextForTesting(entry)

        // Fresh + matching element succeeds.
        XCTAssertEqual(
            monitor.cachedCaretContext(
                maxAge: 6.0,
                asOf: capturedAt.addingTimeInterval(2.0),
                focusedElement: primaryElement,
                requireSameElement: true
            ),
            entry
        )

        // Expired TTL returns nil.
        XCTAssertNil(
            monitor.cachedCaretContext(
                maxAge: 6.0,
                asOf: capturedAt.addingTimeInterval(7.0),
                focusedElement: primaryElement,
                requireSameElement: true
            )
        )

        // Mismatched element fails CFEqual check and consume clears cache.
        XCTAssertNil(
            monitor.consumeCaretContext(
                maxAge: 6.0,
                asOf: capturedAt.addingTimeInterval(1.0),
                focusedElement: otherElement,
                requireSameElement: true
            )
        )
        XCTAssertNil(monitor.rawCachedCaretContext())

        // Single-read consume returns entry once, then clears.
        monitor.seedCaretContextForTesting(entry)
        XCTAssertEqual(
            monitor.consumeCaretContext(
                maxAge: 6.0,
                asOf: capturedAt.addingTimeInterval(1.0),
                focusedElement: primaryElement,
                requireSameElement: true
            ),
            entry
        )
        XCTAssertNil(monitor.rawCachedCaretContext())
    }

    // MARK: - Security & Privacy Guardrails

    func testSecureFieldClearsCaretCacheAndPerformsZeroTextReads() {
        let recorder = ReadRecorder()
        let (monitor, defaults, suite) = makeMonitor(
            recorder: recorder,
            isElementSecure: { _ in true }
        )
        defer { defaults.removePersistentDomain(forName: suite) }

        monitor.seedCaretContextForTesting(
            SelectionMonitor.CachedCaretContext(
                preCaretText: "before password",
                postCaretText: "",
                bundleID: "com.google.Chrome",
                element: primaryElement
            )
        )
        XCTAssertNotNil(monitor.rawCachedCaretContext())

        monitor.handleAXNotification()
        monitor.waitForRefreshesForTesting()

        XCTAssertNil(monitor.rawCachedCaretContext())
        XCTAssertEqual(recorder.caretReadCount, 0)
        XCTAssertEqual(
            recorder.readsOffMain,
            ["isProcessTrusted", "queryFocusedElement", "isElementSecure"],
            "Secure focused element must stop before any text attribute reads"
        )
    }

    func testSecureEventInputClearsCaretCacheAndPerformsZeroTextReads() {
        let recorder = ReadRecorder()
        let (monitor, defaults, suite) = makeMonitor(
            recorder: recorder,
            secureInput: true
        )
        defer { defaults.removePersistentDomain(forName: suite) }

        monitor.seedCaretContextForTesting(
            SelectionMonitor.CachedCaretContext(
                preCaretText: "secret context",
                postCaretText: "",
                bundleID: "com.google.Chrome",
                element: primaryElement
            )
        )

        monitor.handleAXNotification()
        monitor.waitForRefreshesForTesting()

        XCTAssertNil(monitor.rawCachedCaretContext())
        XCTAssertEqual(recorder.caretReadCount, 0)
        XCTAssertEqual(recorder.readsOffMain, ["isProcessTrusted"])
    }

    func testMutedAppClearsCaretCacheAndPerformsZeroTextReads() {
        let recorder = ReadRecorder()
        let (monitor, defaults, suite) = makeMonitor(
            recorder: recorder,
            muted: ["com.microsoft.VSCode"]
        )
        defer { defaults.removePersistentDomain(forName: suite) }

        monitor.seedCaretContextForTesting(
            SelectionMonitor.CachedCaretContext(
                preCaretText: "muted",
                postCaretText: "",
                bundleID: "com.microsoft.VSCode",
                element: primaryElement
            )
        )

        monitor.handleAXNotification()
        monitor.waitForRefreshesForTesting()

        XCTAssertNil(monitor.rawCachedCaretContext())
        XCTAssertEqual(recorder.caretReadCount, 0)
        XCTAssertEqual(recorder.readsOffMain, ["isProcessTrusted"])
    }

    func testSecureFieldRoleDetectionCoversSecureTextFieldAndSecureTextArea() {
        XCTAssertTrue(AXContextChecker.isSecureFieldRole(role: "AXSecureTextField", subrole: nil))
        XCTAssertTrue(AXContextChecker.isSecureFieldRole(role: "AXTextField", subrole: "AXSecureTextField"))
        XCTAssertTrue(AXContextChecker.isSecureFieldRole(role: "AXSecureTextArea", subrole: nil))
        XCTAssertTrue(AXContextChecker.isSecureFieldRole(role: "AXTextArea", subrole: "AXSecureTextArea"))
        XCTAssertFalse(AXContextChecker.isSecureFieldRole(role: "AXTextArea", subrole: nil))
    }

    // MARK: - SelectionReader Range & Text-Marker Extraction

    func testRangeCaretExtractionReadsBoundedPreAndPostWithAttributedFallbackAndDeadline() {
        let document = "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ"
        var plainCalls = 0
        var attributedCalls = 0

        // Non-zero selection range must be rejected by collapsed-caret helper.
        XCTAssertNil(
            SelectionReader.readCaretContextByRange(
                caretRange: CFRange(location: 10, length: 3),
                maxPreCharacters: 6,
                maxPostCharacters: 4,
                documentLength: document.count
            ) { _, _ in "unexpected" }
        )

        // Plain string fails -> falls back to attributed string, clamped to character limits.
        let context = SelectionReader.readCaretContextByRange(
            caretRange: CFRange(location: 10, length: 0),
            maxPreCharacters: 6,
            maxPostCharacters: 4,
            documentLength: document.count
        ) { range, attributed in
            if !attributed {
                plainCalls += 1
                return nil
            }
            attributedCalls += 1
            return SelectionReader.substring(of: document, utf16Range: range)
        }

        XCTAssertEqual(context?.preCaretText, "456789")
        XCTAssertEqual(context?.postCaretText, "ABCD")
        XCTAssertEqual(plainCalls, 2)
        XCTAssertEqual(attributedCalls, 2)

        // Expired deadline stops before performing any range read.
        var deadlineCalls = 0
        let now = Date(timeIntervalSinceReferenceDate: 5_000.0)
        let expired = SelectionReader.readCaretContextByRange(
            caretRange: CFRange(location: 10, length: 0),
            deadline: now.addingTimeInterval(-0.01),
            now: { now },
            copyString: { _, _ in
                deadlineCalls += 1
                return "should not run"
            }
        )
        XCTAssertNil(expired)
        XCTAssertEqual(deadlineCalls, 0)
    }

    func testTextMarkerCaretWalkingStopsAtCharacterStepAndDeadlineLimits() {
        let chars = Array("abcdefghijKLMNOPQRST")
        let caretIndex = 10

        // Non-collapsed marker range is rejected immediately.
        XCTAssertNil(
            SelectionReader.readCaretContextByTextMarker(
                startMarker: 8,
                endMarker: 10,
                areEqual: ==,
                previousMarker: { $0 > 0 ? $0 - 1 : nil },
                nextMarker: { $0 < chars.count ? $0 + 1 : nil },
                makeMarkerRange: { ($0, $1) },
                copyStringForMarkerRange: { String(chars[$0.0..<$0.1]) }
            )
        )

        // Step limit stops marker walking even when character budget is larger.
        var prevSteps = 0
        var nextSteps = 0
        let stepBounded = SelectionReader.readCaretContextByTextMarker(
            startMarker: caretIndex,
            endMarker: caretIndex,
            maxPreCharacters: 50,
            maxPostCharacters: 50,
            maxSteps: 3,
            areEqual: ==,
            previousMarker: { cursor in
                prevSteps += 1
                return cursor > 0 ? cursor - 1 : nil
            },
            nextMarker: { cursor in
                nextSteps += 1
                return cursor < chars.count ? cursor + 1 : nil
            },
            makeMarkerRange: { ($0, $1) },
            copyStringForMarkerRange: { String(chars[$0.0..<$0.1]) }
        )
        XCTAssertEqual(stepBounded?.preCaretText, "hij")
        XCTAssertEqual(stepBounded?.postCaretText, "KLM")
        XCTAssertEqual(prevSteps, 3)
        XCTAssertEqual(nextSteps, 3)

        // Character limit stops marker walking before maxSteps is exhausted.
        var charBoundedSteps = 0
        let charBounded = SelectionReader.readCaretContextByTextMarker(
            startMarker: caretIndex,
            endMarker: caretIndex,
            maxPreCharacters: 4,
            maxPostCharacters: 2,
            maxSteps: 50,
            areEqual: ==,
            previousMarker: { cursor in
                charBoundedSteps += 1
                return cursor > 0 ? cursor - 1 : nil
            },
            nextMarker: { cursor in
                cursor < chars.count ? cursor + 1 : nil
            },
            makeMarkerRange: { ($0, $1) },
            copyStringForMarkerRange: { String(chars[$0.0..<$0.1]) }
        )
        XCTAssertEqual(charBounded?.preCaretText, "ghij")
        XCTAssertEqual(charBounded?.postCaretText, "KL")
        XCTAssertEqual(charBoundedSteps, 4)

        // Deadline limit stops marker walking mid-traversal.
        var tick = Date(timeIntervalSinceReferenceDate: 9_000.0)
        let deadline = tick.addingTimeInterval(0.05)
        var deadlineSteps = 0
        let deadlineBounded = SelectionReader.readCaretContextByTextMarker(
            startMarker: caretIndex,
            endMarker: caretIndex,
            maxPreCharacters: 50,
            maxPostCharacters: 50,
            maxSteps: 50,
            deadline: deadline,
            now: { tick },
            areEqual: ==,
            previousMarker: { cursor in
                deadlineSteps += 1
                tick = tick.addingTimeInterval(0.03)
                return cursor > 0 ? cursor - 1 : nil
            },
            nextMarker: { cursor in
                cursor < chars.count ? cursor + 1 : nil
            },
            makeMarkerRange: { ($0, $1) },
            copyStringForMarkerRange: { String(chars[$0.0..<$0.1]) }
        )
        XCTAssertEqual(deadlineSteps, 2)
        XCTAssertEqual(deadlineBounded?.preCaretText, "j")
        XCTAssertEqual(deadlineBounded?.postCaretText, "")
    }

    // MARK: - AITransformPipeline WritingContext

    func testPipelineResolvedInstructionsIncludesAmbientWritingContextWhenPresent() {
        let base = AITransformPipeline.resolvedInstructions(
            kind: .rewrite,
            customInstructions: nil,
            writingContext: nil
        )
        let emptyContext = AITransformPipeline.resolvedInstructions(
            kind: .rewrite,
            customInstructions: nil,
            writingContext: AITransformPipeline.WritingContext()
        )
        XCTAssertEqual(base, emptyContext)

        let withContext = AITransformPipeline.resolvedInstructions(
            kind: .rewrite,
            customInstructions: "Keep it concise",
            writingContext: AITransformPipeline.WritingContext(
                preCaretText: "Hi team, ",
                postCaretText: " Best regards.",
                browserURL: "https://mail.google.com/mail/u/0/#inbox",
                bundleID: "com.google.Chrome"
            )
        )
        XCTAssertTrue(withContext.contains("Keep it concise"))
        XCTAssertTrue(withContext.contains("Active URL: https://mail.google.com/mail/u/0/#inbox"))
        XCTAssertTrue(withContext.contains("Text before caret: Hi team, "))
        XCTAssertTrue(withContext.contains("Text after caret:  Best regards."))
    }
}
