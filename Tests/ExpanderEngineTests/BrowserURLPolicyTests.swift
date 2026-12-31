import AppKit
import XCTest
@testable import ExpanderEngine

final class BrowserURLPolicyTests: XCTestCase {
    private static let urlScopedSnapshot = SnippetMatchSnapshot(snippets: [
        SnippetModel(
            title: "Scoped",
            triggerKeyword: ":sc",
            replacementText: "scoped",
            includeURLs: ["mail.google.com"]
        )
    ])
    private static let plainSnapshot = SnippetMatchSnapshot(snippets: [
        SnippetModel(title: "Plain", triggerKeyword: ":pl", replacementText: "plain")
    ])

    // MARK: - Policy Decision Matrix

    func testPolicyResolvesSnippetScopedWhenURLScopedSnippetExists() {
        let policy = BrowserURLResolutionPolicy()
        let decision = policy.decision(
            bundleID: "com.google.Chrome",
            snapshot: Self.urlScopedSnapshot,
            isAIEnabled: false,
            isMuted: false,
            isSecureInputActive: false
        )
        XCTAssertEqual(decision, .resolve(.snippetScoped))
    }

    func testPolicyResolvesNonPromptingAIWhenAIEnabledAndNoURLScopedSnippets() {
        let policy = BrowserURLResolutionPolicy()
        let browsers = [
            "com.apple.Safari",
            "com.google.Chrome",
            "company.thebrowser.Browser", // Arc
            "org.mozilla.firefox",
            "com.google.Chrome.app.fmgjjmmmlfnkbppncabfkddbjimcfncm" // Chrome Gmail PWA
        ]
        for bundleID in browsers {
            let decision = policy.decision(
                bundleID: bundleID,
                snapshot: Self.plainSnapshot,
                isAIEnabled: true,
                isMuted: false,
                isSecureInputActive: false
            )
            XCTAssertEqual(
                decision,
                .resolve(.nonPromptingAI),
                "Expected nonPromptingAI resolution for \(bundleID)"
            )
        }
    }

    func testPolicyFailsClosedWhenMutedSecureInputUnsupportedOrNoDemand() {
        let policy = BrowserURLResolutionPolicy()

        XCTAssertEqual(
            policy.decision(
                bundleID: "com.google.Chrome",
                snapshot: Self.urlScopedSnapshot,
                isAIEnabled: true,
                isMuted: true,
                isSecureInputActive: false
            ),
            .skip
        )
        XCTAssertEqual(
            policy.decision(
                bundleID: "com.google.Chrome",
                snapshot: Self.urlScopedSnapshot,
                isAIEnabled: true,
                isMuted: false,
                isSecureInputActive: true
            ),
            .skip
        )
        XCTAssertEqual(
            policy.decision(
                bundleID: "com.apple.Notes",
                snapshot: Self.urlScopedSnapshot,
                isAIEnabled: true,
                isMuted: false,
                isSecureInputActive: false
            ),
            .skip
        )
        XCTAssertEqual(
            policy.decision(
                bundleID: "com.google.Chrome",
                snapshot: Self.plainSnapshot,
                isAIEnabled: false,
                isMuted: false,
                isSecureInputActive: false
            ),
            .skip
        )
    }

    // MARK: - Non-Prompting AI Resolution Mode (Tier 1 vs Tier 2 AX Fallback)

    func testNonPromptingAIUsesTier1OnlyWhenAutomationIsAuthorized() {
        var appleEventCalls = 0
        var axCalls = 0
        let bridge = BrowserURLBridge(
            queryExecutor: { _ in
                appleEventCalls += 1
                return .url("https://should-not-run.example.com")
            },
            permissionProbe: { _ in .authorized },
            axURLResolver: { _, _ in
                axCalls += 1
                return .url("https://mail.google.com/mail/u/0/#inbox")
            }
        )

        let result = bridge.resolveBlocking(
            key: BrowserURLCacheKey(processID: 701, windowTitle: "Inbox - Gmail"),
            bundleID: "com.google.Chrome",
            mode: .nonPromptingAI,
            timeout: 0.2
        )

        // Supported browsers resolve over Accessibility, so even a granted Automation
        // permission sends no Apple Event.
        XCTAssertEqual(result, .url("https://mail.google.com/mail/u/0/#inbox"))
        XCTAssertEqual(appleEventCalls, 0)
        XCTAssertEqual(axCalls, 1)
    }

    func testNonPromptingAIFallsBackToTier2AXWhenAutomationNotDeterminedOrDenied() {
        for status: BrowserURLBridge.AutomationPermissionStatus in [.notDetermined, .denied] {
            var appleEventCalls = 0
            var axCalls = 0
            let bridge = BrowserURLBridge(
                queryExecutor: { _ in
                    appleEventCalls += 1
                    return .url("https://should-not-run.example.com")
                },
                permissionProbe: { _ in status },
                axURLResolver: { _, _ in
                    axCalls += 1
                    return .url("https://chatgpt.com/c/1234")
                }
            )

            XCTAssertTrue(
                bridge.canResolveURL(for: "com.apple.Safari", mode: .nonPromptingAI),
                "Tier 2 AX fallback must keep nonPromptingAI available when Automation is \(status)"
            )

            let result = bridge.resolveBlocking(
                key: BrowserURLCacheKey(processID: 702, windowTitle: "ChatGPT"),
                bundleID: "com.apple.Safari",
                mode: .nonPromptingAI,
                timeout: 0.2
            )

            XCTAssertEqual(result, .url("https://chatgpt.com/c/1234"))
            XCTAssertEqual(
                appleEventCalls,
                0,
                "Apple Events must never fire when Automation status is \(status) in nonPromptingAI mode"
            )
            XCTAssertEqual(axCalls, 1)
        }
    }

    // MARK: - Demand-Driven Engine Refresh Across Web Apps & Browsers

    func testSeededFrontmostContextIsNotReplacedByADesktopAppActivation() {
        let engine = EventTapEngine()
        engine.setFrontmostContextForTesting(
            EventTapEngine.FrontmostContext(bundleID: "com.example.seeded", processID: 903)
        )
        NSWorkspace.shared.notificationCenter.post(
            name: NSWorkspace.didActivateApplicationNotification,
            object: NSWorkspace.shared,
            userInfo: [NSWorkspace.applicationUserInfoKey: NSRunningApplication.current]
        )
        XCTAssertEqual(engine.frontmostContext.processID, 903)
        XCTAssertEqual(engine.frontmostContext.bundleID, "com.example.seeded")
    }

    func testEngineResolvesWebAppURLsForAIWithZeroURLScopedSnippets() {
        let cases: [(bundleID: String, title: String, url: String)] = [
            ("com.apple.Safari", "Inbox - Gmail", "https://mail.google.com/mail/u/0/#inbox"),
            ("com.google.Chrome", "Slack - #engineering", "https://app.slack.com/client/T123/C456"),
            ("company.thebrowser.Browser", "ChatGPT", "https://chatgpt.com/"),
            ("org.mozilla.firefox", "Claude", "https://claude.ai/new"),
            ("com.google.Chrome.app.fmgjjmmmlfnkbppncabfkddbjimcfncm", "Gmail", "https://mail.google.com/mail/u/0/")
        ]

        for (index, testCase) in cases.enumerated() {
            let pid = pid_t(800 + index)
            let resolvedExp = expectation(description: "resolved \(testCase.bundleID)")
            resolvedExp.assertForOverFulfill = false
            var ranOffMain = false
            var appleEventCount = 0

            let bridge = BrowserURLBridge(
                queryExecutor: { _ in
                    appleEventCount += 1
                    return .url("https://unexpected-apple-event.example.com")
                },
                permissionProbe: { _ in .notDetermined },
                axURLResolver: { _, _ in
                    ranOffMain = !Thread.isMainThread
                    resolvedExp.fulfill()
                    return .url(testCase.url)
                }
            )

            let engine = EventTapEngine()
            engine.browserURLBridge = bridge
            engine.isAIContextEnabledProvider = { true }
            engine.isSecureInputActiveProvider = { false }
            engine.snippets = [
                SnippetModel(title: "Plain", triggerKeyword: ":pl", replacementText: "plain")
            ]
            engine.setFrontmostContextForTesting(
                EventTapEngine.FrontmostContext(bundleID: testCase.bundleID, processID: pid)
            )
            engine.handleWindowTitleUpdate(pid: pid, title: testCase.title)

            wait(for: [resolvedExp], timeout: 10)

            let deadline = Date().addingTimeInterval(10)
            while engine.frontmostContext.browserURL != testCase.url, Date() < deadline {
                RunLoop.current.run(until: Date().addingTimeInterval(0.01))
            }

            XCTAssertEqual(engine.frontmostContext.browserURL, testCase.url)
            XCTAssertTrue(ranOffMain, "Browser URL resolution must run off the main thread")
            XCTAssertEqual(appleEventCount, 0, "Must not trigger Apple Events when Automation is .notDetermined")
        }
    }

    func testEngineSkipsBrowserURLRefreshWhenMutedOrSecureInputActive() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("BrowserURLPolicyTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let ruleStore = AppRuleStore(fileURL: dir.appendingPathComponent(LibraryPackage.appRulesFileName))

        var axCalls = 0
        var appleEventCalls = 0
        let bridge = BrowserURLBridge(
            queryExecutor: { _ in
                appleEventCalls += 1
                return .url("https://mail.google.com")
            },
            permissionProbe: { _ in .authorized },
            axURLResolver: { _, _ in
                axCalls += 1
                return .url("https://mail.google.com")
            }
        )

        let engine = EventTapEngine()
        engine.browserURLBridge = bridge
        engine.appRuleStore = ruleStore
        engine.isAIContextEnabledProvider = { true }
        engine.isSecureInputActiveProvider = { true }
        engine.setFrontmostContextForTesting(
            EventTapEngine.FrontmostContext(bundleID: "com.google.Chrome", processID: 901, isMuted: false)
        )
        engine.handleWindowTitleUpdate(pid: 901, title: "Gmail")
        XCTAssertFalse(engine.frontmostContext.isMuted, "Only secure input may cause the first skip")

        // A title update reads the mute state from the rule store again, so mute the app there.
        ruleStore.setEnabled(false, for: "com.google.Chrome")
        engine.isSecureInputActiveProvider = { false }
        engine.setFrontmostContextForTesting(
            EventTapEngine.FrontmostContext(bundleID: "com.google.Chrome", processID: 902, isMuted: true)
        )
        engine.handleWindowTitleUpdate(pid: 902, title: "Gmail")
        XCTAssertTrue(engine.frontmostContext.isMuted)

        // An unreadable title could still match a rule that mutes the window.
        ruleStore.setEnabled(true, for: "com.google.Chrome")
        XCTAssertTrue(ruleStore.upsertContextRule(AppContextRule(
            bundleID: "com.google.Chrome",
            windowTitlePattern: "Private",
            rule: AppRule(enabled: false)
        )))
        engine.setFrontmostContextForTesting(
            EventTapEngine.FrontmostContext(bundleID: "com.google.Chrome", processID: 903, isMuted: false)
        )
        engine.handleWindowTitleUpdate(pid: 903, title: nil)
        XCTAssertFalse(engine.frontmostContext.isMuted)
        XCTAssertTrue(engine.frontmostContext.isMutedOrUndetermined)

        let settle = expectation(description: "settle")
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.05) { settle.fulfill() }
        wait(for: [settle], timeout: 10)

        XCTAssertEqual(appleEventCalls, 0)
        XCTAssertEqual(axCalls, 0)
    }
}
