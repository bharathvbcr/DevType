import SourceTreeTestSupport
import XCTest
@testable import ExpanderEngine

/// Unit and source-contract tests for `HostCompatibilityRegistry`, two-tier `BrowserURLBridge`,
/// `AXSecureTextArea` fail-closed handling, startup `AXManualAccessibility`, `EventTapEngine`
/// recovery/state-clearing, and `PasteboardBroker` app-level responsiveness probing.
final class HostCompatibilityRegistryTests: XCTestCase {

    // MARK: - HostCompatibilityRegistry: Editors, Terminals, Timing, Browsers

    func testVSCodeForksSwallowSyntheticPasteAndClassifyAsElectronIDEs() {
        let checker = AXContextChecker()
        let forks = [
            "com.todesktop.230313mzl4w4u92",
            "com.microsoft.VSCode",
            "com.microsoft.VSCodeInsiders",
            "com.visualstudio.code.oss",
            "com.exafunction.windsurf",
            "com.codeium.windsurf",
            "com.vscodium",
            "com.vscodium.VSCodium",
            "com.google.antigravity"
        ]
        for bundle in forks {
            XCTAssertTrue(
                HostCompatibilityRegistry.swallowsSyntheticPaste(bundleID: bundle),
                "\(bundle) should swallow synthetic paste"
            )
            XCTAssertTrue(
                AXWriteCapabilityStore.swallowsSyntheticPaste(bundleID: bundle),
                "\(bundle) should delegate swallowsSyntheticPaste to registry"
            )
            XCTAssertEqual(
                InjectTiming.postPasteHostClass(for: bundle),
                .electron,
                "\(bundle) should classify as .electron"
            )
            XCTAssertTrue(
                checker.isIDEBundleID(bundle),
                "\(bundle) should classify as an IDE with integrated terminal"
            )
        }
    }

    func testJetBrainsAndZedHaveDedicatedPostPasteHostClasses() {
        let checker = AXContextChecker()

        XCTAssertEqual(InjectTiming.postPasteHostClass(for: "com.jetbrains.intellij"), .jetbrains)
        XCTAssertEqual(InjectTiming.postPasteHostClass(for: "com.jetbrains.pycharm"), .jetbrains)
        XCTAssertEqual(InjectTiming.postPasteHostClass(for: "com.google.android.studio"), .jetbrains)
        XCTAssertEqual(InjectTiming.postPasteHostClass(for: "dev.zed.Zed"), .zed)
        XCTAssertEqual(InjectTiming.postPasteHostClass(for: "dev.zed.Zed-Preview"), .zed)

        XCTAssertGreaterThan(
            InjectTiming.PostPasteHostClass.jetbrains.defaultSettleDelay,
            InjectTiming.PostPasteHostClass.generic.defaultSettleDelay
        )
        XCTAssertGreaterThan(
            InjectTiming.PostPasteHostClass.zed.defaultSettleDelay,
            InjectTiming.PostPasteHostClass.generic.defaultSettleDelay
        )
        XCTAssertTrue(checker.isIDEBundleID("com.jetbrains.intellij"))
        XCTAssertTrue(checker.isIDEBundleID("dev.zed.Zed"))
    }

    func testTerminalsIncludeBothIoAndOrgAlacritty() {
        let checker = AXContextChecker()
        XCTAssertTrue(HostCompatibilityRegistry.isTerminalBundleID("io.alacritty"))
        XCTAssertTrue(HostCompatibilityRegistry.isTerminalBundleID("org.alacritty"))
        XCTAssertTrue(checker.isTerminalBundleID("io.alacritty"))
        XCTAssertTrue(checker.isTerminalBundleID("org.alacritty"))
        XCTAssertFalse(checker.isIDEBundleID("org.alacritty"))
    }

    func testBrowserStrategiesCoverScriptableBrowsersFirefoxZenAndPWAs() {
        // Tier 1: Apple Events scriptable browsers
        XCTAssertEqual(
            BrowserURLBridge.resolutionStrategy(for: "com.vivaldi.Vivaldi"),
            .appleEvents(.vivaldi)
        )
        XCTAssertEqual(
            BrowserURLBridge.resolutionStrategy(for: "com.operasoftware.Opera"),
            .appleEvents(.opera)
        )
        XCTAssertEqual(
            BrowserURLBridge.resolutionStrategy(for: "com.kagi.orion"),
            .appleEvents(.orion)
        )
        XCTAssertEqual(
            BrowserURLBridge.resolutionStrategy(for: "com.apple.Safari"),
            .appleEvents(.safari)
        )
        XCTAssertEqual(
            BrowserURLBridge.resolutionStrategy(for: "com.google.Chrome"),
            .appleEvents(.chrome)
        )

        // Tier 2: AX fallback for Firefox, Zen, and installed PWAs
        XCTAssertEqual(
            BrowserURLBridge.resolutionStrategy(for: "org.mozilla.firefox"),
            .accessibilityFallback(.firefox)
        )
        XCTAssertEqual(
            BrowserURLBridge.resolutionStrategy(for: "org.mozilla.firefoxdeveloperedition"),
            .accessibilityFallback(.firefox)
        )
        XCTAssertEqual(
            BrowserURLBridge.resolutionStrategy(for: "app.zen-browser.zen"),
            .accessibilityFallback(.zen)
        )

        let chromePWA = "com.google.Chrome.app.mjoklplbddabcmpepnokjaffbmgbkkgg"
        XCTAssertTrue(HostCompatibilityRegistry.isInstalledWebApp(chromePWA))
        XCTAssertEqual(
            BrowserURLBridge.resolutionStrategy(for: chromePWA),
            .accessibilityFallback(.chrome),
            "Chromium PWAs must use AX fallback on their own process, not parent-browser AppleScript"
        )

        let safariWebApp = "com.apple.Safari.WebApp.11111111-2222-3333-4444-555555555555"
        XCTAssertTrue(HostCompatibilityRegistry.isInstalledWebApp(safariWebApp))
        XCTAssertEqual(
            BrowserURLBridge.resolutionStrategy(for: safariWebApp),
            .accessibilityFallback(.safari)
        )
    }

    // MARK: - BrowserURLBridge Two-Tier Resolution, TTL, and Invalidation

    func testBrowserURLBridgeRoutesVivaldiOperaOrionToAppleEventsAndPWAFirefoxZenToAX() {
        var appleEventBrowsers: [BrowserURLBridge.SupportedBrowser] = []
        var axPIDs: [pid_t] = []

        let bridge = BrowserURLBridge(
            queryExecutor: { browser in
                appleEventBrowsers.append(browser)
                return .url("https://ae.example/\(browser.rawValue)")
            },
            permissionProbe: { _ in .authorized },
            axURLResolver: { pid, _ in
                axPIDs.append(pid)
                return .url("https://ax.example/pid/\(pid)")
            }
        )

        XCTAssertEqual(
            bridge.resolveBlocking(
                key: BrowserURLCacheKey(processID: 101, windowTitle: "Vivaldi"),
                bundleID: "com.vivaldi.Vivaldi"
            ),
            .url("https://ae.example/com.vivaldi.Vivaldi")
        )
        XCTAssertEqual(
            bridge.resolveBlocking(
                key: BrowserURLCacheKey(processID: 102, windowTitle: "Opera"),
                bundleID: "com.operasoftware.Opera"
            ),
            .url("https://ae.example/com.operasoftware.Opera")
        )
        XCTAssertEqual(
            bridge.resolveBlocking(
                key: BrowserURLCacheKey(processID: 103, windowTitle: "Orion"),
                bundleID: "com.kagi.orion"
            ),
            .url("https://ae.example/com.kagi.orion")
        )
        XCTAssertEqual(appleEventBrowsers, [.vivaldi, .opera, .orion])

        let gmailPWA = "com.google.Chrome.app.mjoklplbddabcmpepnokjaffbmgbkkgg"
        XCTAssertEqual(
            bridge.resolveBlocking(
                key: BrowserURLCacheKey(processID: 201, windowTitle: "Gmail"),
                bundleID: gmailPWA
            ),
            .url("https://ax.example/pid/201")
        )
        XCTAssertEqual(
            bridge.resolveBlocking(
                key: BrowserURLCacheKey(processID: 202, windowTitle: "Firefox"),
                bundleID: "org.mozilla.firefox"
            ),
            .url("https://ax.example/pid/202")
        )
        XCTAssertEqual(
            bridge.resolveBlocking(
                key: BrowserURLCacheKey(processID: 203, windowTitle: "Zen"),
                bundleID: "app.zen-browser.zen"
            ),
            .url("https://ax.example/pid/203")
        )

        XCTAssertEqual(axPIDs, [201, 202, 203])
        XCTAssertEqual(
            appleEventBrowsers.count,
            3,
            "PWA, Firefox, and Zen must never invoke AppleScript against the parent browser"
        )
    }

    func testBrowserURLBridgeExpiresSPACacheAfterTTL() {
        var currentDate = Date(timeIntervalSince1970: 1_000)
        var calls = 0
        let bridge = BrowserURLBridge(
            queryExecutor: { _ in
                calls += 1
                return .url("https://app.example/route/\(calls)")
            },
            permissionProbe: { _ in .authorized },
            cacheTTL: 5.0,
            now: { currentDate }
        )

        let key = BrowserURLCacheKey(processID: 301, windowTitle: "Single Page App")
        let first = bridge.resolveBlocking(key: key, bundleID: "com.google.Chrome")
        XCTAssertEqual(first, .url("https://app.example/route/1"))

        currentDate = currentDate.addingTimeInterval(3.0)
        let cached = bridge.resolveBlocking(key: key, bundleID: "com.google.Chrome")
        XCTAssertEqual(cached, .url("https://app.example/route/1"))
        XCTAssertEqual(calls, 1)

        currentDate = currentDate.addingTimeInterval(3.0)
        let refreshed = bridge.resolveBlocking(key: key, bundleID: "com.google.Chrome")
        XCTAssertEqual(refreshed, .url("https://app.example/route/2"))
        XCTAssertEqual(calls, 2, "Expired SPA cache entry must trigger a fresh URL query")
    }

    func testNormalizeAXURLCandidate() {
        XCTAssertEqual(
            BrowserURLBridge.normalizeAXURLCandidate("https://github.com/org/repo"),
            "https://github.com/org/repo"
        )
        XCTAssertEqual(
            BrowserURLBridge.normalizeAXURLCandidate("mail.google.com/mail/u/0"),
            "https://mail.google.com/mail/u/0"
        )
        XCTAssertEqual(
            BrowserURLBridge.normalizeAXURLCandidate("localhost:3000/dashboard"),
            "https://localhost:3000/dashboard"
        )
        XCTAssertNil(BrowserURLBridge.normalizeAXURLCandidate("not a url at all"))
        XCTAssertNil(BrowserURLBridge.normalizeAXURLCandidate(""))
        XCTAssertNil(BrowserURLBridge.normalizeAXURLCandidate(nil))
    }

    func testEventTapEngineInvalidatesBrowserURLCacheOnAppSwitchTitleAndFocusChange() {
        let bridge = BrowserURLBridge(
            queryExecutor: { _ in .url("https://example.com") },
            permissionProbe: { _ in .authorized }
        )
        let engine = EventTapEngine()
        engine.browserURLBridge = bridge

        let key1 = BrowserURLCacheKey(processID: 500, windowTitle: "Tab A")
        bridge.storeURL("https://example.com/a", for: key1)
        engine.setFrontmostContextForTesting(
            EventTapEngine.FrontmostContext(
                bundleID: "com.google.Chrome",
                processID: 500,
                windowTitle: "Tab A",
                browserURL: "https://example.com/a"
            )
        )

        // Window title change invalidates cache for pid 500.
        engine.handleWindowTitleUpdate(pid: 500, title: "Tab B")
        XCTAssertNil(bridge.cachedURL(for: key1))

        // Focus change invalidates cache for pid 500.
        let key2 = BrowserURLCacheKey(processID: 500, windowTitle: "Tab B")
        bridge.storeURL("https://example.com/b", for: key2)
        engine.handleFocusedElementChange(pid: 500)
        XCTAssertNil(bridge.cachedURL(for: key2))

        // App switch invalidates cache for previous pid 500.
        bridge.storeURL("https://example.com/b2", for: key2)
        engine.updateFrontmostContext(bundleID: "com.apple.Safari", processID: 600)
        XCTAssertNil(bridge.cachedURL(for: key2))
    }

    // MARK: - AXSecureTextArea Fail-Closed

    func testSecureFieldRoleRejectsBothSecureTextFieldAndSecureTextArea() {
        XCTAssertTrue(AXContextChecker.isSecureFieldRole(role: "AXSecureTextField", subrole: nil))
        XCTAssertTrue(AXContextChecker.isSecureFieldRole(role: "AXSecureTextArea", subrole: nil))
        XCTAssertTrue(AXContextChecker.isSecureFieldRole(role: "AXTextArea", subrole: "AXSecureTextArea"))
        XCTAssertTrue(AXContextChecker.isSecureFieldRole(role: "AXTextField", subrole: "AXSecureTextField"))
        XCTAssertFalse(AXContextChecker.isSecureFieldRole(role: "AXTextArea", subrole: "AXStandardWindow"))
    }

    func testAXContextCheckerIsFocusedElementSecureUsesSecureFieldRoles() throws {
        let source = SourceContractTests.strippingComments(
            try SourceTree.text("Sources/ExpanderEngine/Engine/AXContextChecker.swift")
        )
        guard let range = source.range(of: "public func isFocusedElementSecure(") else {
            XCTFail("isFocusedElementSecure not found")
            return
        }
        let body = String(source[range.lowerBound...].prefix(900))
        XCTAssertTrue(
            body.contains("secureFieldRoles") || body.contains("isSecureFieldRole"),
            "isFocusedElementSecure must consult secureFieldRoles so AXSecureTextArea fails closed"
        )
    }

    // MARK: - EventTapEngine Recovery & State Clearing

    func testHandleTapDisabledClearsRingBufferAndLastExpansion() {
        let engine = EventTapEngine()
        engine.lock.lock()
        engine.ringBuffer.append(Character("a"))
        engine.ringBuffer.append(Character("b"))
        engine.lock.unlock()

        engine.handleTapDisabled(reason: .timeout)

        engine.lock.lock()
        let count = engine.ringBuffer.count
        engine.lock.unlock()
        XCTAssertEqual(count, 0, "handleTapDisabled must clear ringBuffer after unobserved keystrokes")
    }

    func testCheckTapHealthRetriesWithBackoffAfterTransientStartFailure() {
        var currentNow = Date(timeIntervalSince1970: 10_000)
        var startAttempts = 0
        var shouldSucceed = false

        let engine = EventTapEngine()
        engine.now = { currentNow }
        engine.blocksDefaultEventTapProbe = { false }
        engine.reinstallTapStarter = {
            startAttempts += 1
            return shouldSucceed
        }

        engine.lock.lock()
        engine._wantsTapRunning = true
        engine._isTapRunning = false
        engine._isEnabled = true
        engine.ringBuffer.append(Character("x"))
        engine.lock.unlock()

        // First check: attempts reinstall, fails, sets backoff (2s), and clears ringBuffer.
        engine.checkTapHealth()
        XCTAssertEqual(startAttempts, 1)
        engine.lock.lock()
        XCTAssertEqual(engine.ringBuffer.count, 0)
        XCTAssertTrue(engine._wantsTapRunning)
        XCTAssertFalse(engine._isTapRunning)
        engine.lock.unlock()

        // Within backoff window (1s later): must not retry yet.
        currentNow = currentNow.addingTimeInterval(1.0)
        engine.checkTapHealth()
        XCTAssertEqual(startAttempts, 1)

        // Past backoff window (2.5s after first failure): retries and succeeds.
        currentNow = currentNow.addingTimeInterval(2.0)
        shouldSucceed = true
        engine.checkTapHealth()
        XCTAssertEqual(startAttempts, 2)
        XCTAssertTrue(engine.isTapRunning)

        // Explicit stop clears _wantsTapRunning so health checks stop retrying.
        engine.stop()
        engine.lock.lock()
        let wantsAfterStop = engine._wantsTapRunning
        engine.lock.unlock()
        XCTAssertFalse(wantsAfterStop)
    }

    // MARK: - Startup Manual Accessibility & PasteboardBroker App-Level Probe Contracts

    func testPrimeFrontmostContextCallsEnsureManualAccessibility() throws {
        let source = SourceContractTests.strippingComments(
            try SourceTree.text("Sources/ExpanderEngine/Engine/EventTapEngine+ContextObservers.swift")
        )
        guard let range = source.range(of: "public func primeFrontmostContext()") else {
            XCTFail("primeFrontmostContext not found")
            return
        }
        let body = String(source[range.lowerBound...].prefix(900))
        XCTAssertTrue(
            body.contains("ensureManualAccessibility"),
            "primeFrontmostContext must wake Chromium AX trees on startup"
        )
    }

    func testPasteboardBrokerProbesAppResponsivenessWhenBaselineIsNil() throws {
        let source = SourceContractTests.strippingComments(
            try SourceTree.text("Sources/ExpanderEngine/Engine/PasteboardBroker.swift")
        )
        XCTAssertTrue(
            source.contains("environment.appRespondsToAX"),
            "PasteboardBroker must probe app-level AX responsiveness when baseline is nil"
        )
    }
}
