import ApplicationServices
import XCTest
@testable import ExpanderEngine

final class SelectionDecouplingTests: XCTestCase {
    private static let sourcePID: pid_t = 9001

    private func makePlatform() -> SelectionReader.Platform {
        SelectionReader.Platform(
            frontmostApp: {
                .init(pid: Self.sourcePID, bundleID: "com.google.Chrome")
            },
            isAXTrusted: { _ in true },
            canPostEvents: { true },
            isSecureInputActive: { false },
            isProcessFrontmost: { $0 == Self.sourcePID }
        )
    }

    private func makeNoFocusChecker() -> AXContextChecker {
        AXContextChecker(
            settle: AXSettleRetry(
                delay: 0, isMainThread: { false }, sleep: { _ in }, scheduleOnMain: { _, work in work() }
            ),
            focusProbes: { _ in
                .init(candidates: [], summary: "systemWide:noValue appScoped:noValue chain:noValue")
            },
            manualAccessibilityWrite: { _ in .attributeUnsupported }
        )
    }

    func testExplicitUserActionAuthorizesBrokeredClipboardFallback() {
        let suiteName = "SelectionDecouplingTests.explicit.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let monitor = SelectionMonitor(defaults: defaults, environment: .fixed())
        let delivered = expectation(description: "explicit user action read delivered")
        var outcome: SelectionReader.Outcome?
        var clipboardCalls = 0

        SelectionReader.readExplicitUserAction(
            checker: makeNoFocusChecker(),
            muteStore: AppMuteStore(fileURL: FileManager.default.temporaryDirectory
                .appendingPathComponent("decoupling-mute-\(UUID().uuidString).json")),
            monitor: monitor,
            now: Date(),
            diagnostics: nil,
            clipboardCapture: {
                clipboardCalls += 1
                return .captured("spoken from chromium")
            },
            platform: makePlatform()
        ) {
            outcome = $0
            delivered.fulfill()
        }

        wait(for: [delivered], timeout: 15)
        XCTAssertEqual(clipboardCalls, 1)
        guard case .selection(let result)? = outcome else {
            return XCTFail("Expected clipboard fallback selection, got \(String(describing: outcome))")
        }
        XCTAssertEqual(result.text, "spoken from chromium")
        XCTAssertEqual(result.source, .clipboard)
    }

    func testSelectionMonitorStaysEnabledForSpeechHotkeyWhenAIIsDisabled() {
        let suiteName = "SelectionDecouplingTests.monitor.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        XCTAssertNotEqual(
            SelectionMonitor.featureEnabledDefaultsKey,
            AIPreferences.enabledKey,
            "SelectionMonitor must not be keyed directly to devtype.ai.enabled."
        )

        defaults.set(false, forKey: AIPreferences.enabledKey)
        let monitor = SelectionMonitor(defaults: defaults, environment: .fixed())

        // Enabling speech hotkey activates monitoring even with AI disabled.
        monitor.setConsumer(.speechHotkey, enabled: true)
        XCTAssertTrue(monitor.isFeatureEnabled)

        let seed = SelectionMonitor.CachedSelection(
            text: "cached without AI",
            bundleID: "com.apple.Notes",
            changeToken: 1,
            timestamp: Date()
        )
        monitor.seedCacheForTesting(seed)

        // Enabling and then disabling AI must keep monitoring and cache intact while speech is enabled.
        monitor.setConsumer(.ai, enabled: true)
        XCTAssertTrue(monitor.isFeatureEnabled)
        monitor.setConsumer(.ai, enabled: false)
        XCTAssertTrue(monitor.isFeatureEnabled)
        XCTAssertEqual(monitor.rawCachedSelection(), seed)

        // Disabling the last remaining consumer stops monitoring and clears cache.
        monitor.setConsumer(.speechHotkey, enabled: false)
        XCTAssertFalse(monitor.isFeatureEnabled)
        XCTAssertNil(monitor.rawCachedSelection())
    }
}
