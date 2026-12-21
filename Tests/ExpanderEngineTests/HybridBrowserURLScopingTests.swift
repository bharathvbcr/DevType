import ApplicationServices
import Foundation
import XCTest
@testable import ExpanderEngine

final class HybridBrowserURLScopingTests: XCTestCase {

    // MARK: - Bundle rules

    /// Trimming a typed rule must not cost the literal match a rule always had.
    func testBundleRulesMatchLiterallyAndAfterTrimming() {
        XCTAssertTrue(ScopePatternMatcher.matchesBundleID("   ", rule: "   "),
                      "A bundle of only spaces is a real bundle; a rule naming it literally matches")
        XCTAssertTrue(ScopePatternMatcher.matchesBundleID("com.apple.Safari", rule: " com.apple.safari "))
        XCTAssertFalse(ScopePatternMatcher.matchesBundleID("com.apple.Notes", rule: "   "))
        XCTAssertFalse(ScopePatternMatcher.matchesBundleID("com.apple.Notes", rule: ""))
        XCTAssertFalse(ScopePatternMatcher.matchesBundleID("", rule: ""))
    }

    // MARK: - FrontmostContext & Cache Key

    func testFrontmostContextCanonicalizesPWABundleIDAndDerivesURLCacheKey() {
        let pwaBundle = "com.google.Chrome.app.abcdefghijklmnopabcdefghijklmnop"
        let context = EventTapEngine.FrontmostContext(
            bundleID: pwaBundle,
            processID: 4_201,
            windowTitle: "Pull Request #42 - GitHub",
            browserURL: "https://github.com/bharathvbcr/DevType/pull/42"
        )

        XCTAssertEqual(context.canonicalBundleID, "com.google.Chrome")
        XCTAssertEqual(
            context.urlCacheKey,
            BrowserURLCacheKey(processID: 4_201, windowTitle: "Pull Request #42 - GitHub")
        )
    }

    func testFrontmostContextURLCacheKeyIsNilWithoutValidPID() {
        let context = EventTapEngine.FrontmostContext(
            bundleID: "com.apple.Safari",
            processID: nil,
            windowTitle: "Docs"
        )
        XCTAssertNil(context.urlCacheKey)
    }

    // MARK: - Pattern Matching & PWA Canonicalization

    func testPWACanonicalizationMatchesHostBrowserRule() {
        let chromePWA = "com.google.Chrome.app.abcdefghijklmnopabcdefghijklmnop"
        let safariWebApp = "com.apple.Safari.WebApp.12345678-1234-1234-1234-1234567890ab"

        var chromeSnippet = SnippetModel(title: "Chrome", triggerKeyword: ":ch", replacementText: "ok")
        chromeSnippet.includeApps = ["com.google.Chrome"]
        XCTAssertTrue(chromeSnippet.appliesTo(bundleID: "com.google.Chrome"))
        XCTAssertTrue(chromeSnippet.appliesTo(bundleID: chromePWA))
        XCTAssertFalse(chromeSnippet.appliesTo(bundleID: "com.apple.Safari"))

        var safariSnippet = SnippetModel(title: "Safari", triggerKeyword: ":sf", replacementText: "ok")
        safariSnippet.includeApps = ["com.apple.Safari"]
        XCTAssertTrue(safariSnippet.appliesTo(bundleID: safariWebApp))
    }

    func testWindowTitleMatchingSupportsSubstringAndGlobs() {
        var snippet = SnippetModel(title: "PR", triggerKeyword: ":pr", replacementText: "LGTM")
        snippet.includeWindowTitles = ["Pull Request *", "Code Review"]
        snippet.excludeWindowTitles = ["Draft*"]

        XCTAssertTrue(
            snippet.appliesTo(
                bundleID: "com.apple.Safari",
                windowTitle: "Pull Request #12 - DevType",
                browserURL: nil
            )
        )
        XCTAssertTrue(
            snippet.appliesTo(
                bundleID: "com.apple.Safari",
                windowTitle: "Weekly Code Review Notes",
                browserURL: nil
            )
        )
        XCTAssertFalse(
            snippet.appliesTo(
                bundleID: "com.apple.Safari",
                windowTitle: "Draft Pull Request #12",
                browserURL: nil
            )
        )
        XCTAssertFalse(
            snippet.appliesTo(
                bundleID: "com.apple.Safari",
                windowTitle: "Inbox",
                browserURL: nil
            )
        )
        XCTAssertFalse(
            snippet.appliesTo(
                bundleID: "com.apple.Safari",
                windowTitle: nil,
                browserURL: nil
            )
        )
    }

    func testURLMatchingIsSchemeOptionalBoundaryAwareAndGlobCapable() {
        XCTAssertTrue(
            ScopePatternMatcher.matchesURL(
                "https://github.com/bharathvbcr/DevType/pull/99",
                pattern: "github.com/*/pull/*"
            )
        )
        XCTAssertTrue(
            ScopePatternMatcher.matchesURL(
                "https://github.com/bharathvbcr/DevType",
                pattern: "github.com"
            )
        )
        // Boundary safety: github.com must not match lookalike hostnames.
        XCTAssertFalse(
            ScopePatternMatcher.matchesURL(
                "https://github.com.example.org/repo",
                pattern: "github.com"
            )
        )
        XCTAssertTrue(
            ScopePatternMatcher.matchesURL(
                "https://docs.swift.org/swift-book/documentation",
                pattern: "https://docs.swift.org"
            )
        )
        XCTAssertFalse(
            ScopePatternMatcher.matchesURL(
                "http://docs.swift.org/swift-book",
                pattern: "https://docs.swift.org"
            )
        )
    }

    func testSnippetExcludeURLWinsOverIncludeURL() {
        var snippet = SnippetModel(title: "GH", triggerKeyword: ":gh", replacementText: "ok")
        snippet.includeURLs = ["github.com"]
        snippet.excludeURLs = ["github.com/settings*"]

        XCTAssertTrue(
            snippet.appliesTo(
                bundleID: "com.google.Chrome",
                windowTitle: "Repo",
                browserURL: "https://github.com/bharathvbcr/DevType"
            )
        )
        XCTAssertFalse(
            snippet.appliesTo(
                bundleID: "com.google.Chrome",
                windowTitle: "Settings",
                browserURL: "https://github.com/settings/profile"
            )
        )
    }

    // MARK: - Backward-Compatible Codable & Group Folding

    func testLegacySnippetAndGroupJSONDecodeWithEmptyTitleAndURLScopes() throws {
        let legacySnippetJSON = """
        {
            "id": "11111111-1111-1111-1111-111111111111",
            "title": "Legacy",
            "triggerKeyword": ":leg",
            "replacementText": "hello",
            "includeApps": ["com.apple.Safari"],
            "excludeApps": []
        }
        """
        let decodedSnippet = try JSONDecoder().decode(
            SnippetModel.self,
            from: Data(legacySnippetJSON.utf8)
        )
        XCTAssertEqual(decodedSnippet.includeApps, ["com.apple.Safari"])
        XCTAssertTrue(decodedSnippet.includeWindowTitles.isEmpty)
        XCTAssertTrue(decodedSnippet.excludeWindowTitles.isEmpty)
        XCTAssertTrue(decodedSnippet.includeURLs.isEmpty)
        XCTAssertTrue(decodedSnippet.excludeURLs.isEmpty)

        let legacyGroupJSON = """
        {
            "id": "22222222-2222-2222-2222-222222222222",
            "name": "Browser",
            "snippets": []
        }
        """
        let decodedGroup = try JSONDecoder().decode(
            SnippetGroup.self,
            from: Data(legacyGroupJSON.utf8)
        )
        XCTAssertTrue(decodedGroup.includeWindowTitles.isEmpty)
        XCTAssertTrue(decodedGroup.excludeWindowTitles.isEmpty)
        XCTAssertTrue(decodedGroup.includeURLs.isEmpty)
        XCTAssertTrue(decodedGroup.excludeURLs.isEmpty)
    }

    func testGroupFoldingCombinesAppTitleAndURLScopes() {
        var snippet = SnippetModel(title: "Review", triggerKeyword: ":rev", replacementText: "ok")
        snippet.includeURLs = ["github.com/*/pull/*"]
        snippet.excludeWindowTitles = ["Draft*"]

        let group = SnippetGroup(
            name: "GitHub",
            includeApps: ["com.google.Chrome"],
            includeWindowTitles: ["GitHub*"],
            includeURLs: ["github.com"],
            excludeURLs: ["github.com/settings*"],
            snippets: [snippet]
        )

        var folded = snippet
        SnippetStore.foldGroupScope(of: group, into: &folded)
        XCTAssertEqual(folded.includeApps, ["com.google.Chrome"])
        XCTAssertEqual(folded.includeWindowTitles, ["GitHub*"])
        XCTAssertEqual(folded.excludeWindowTitles, ["Draft*"])
        XCTAssertTrue(
            folded.appliesTo(
                bundleID: "com.google.Chrome.app.abcdefghijklmnopabcdefghijklmnop",
                windowTitle: "GitHub PR #7",
                browserURL: "https://github.com/org/repo/pull/7"
            )
        )
        // Fails group's excludeURL even though snippet's includeURL matched.
        XCTAssertFalse(
            folded.appliesTo(
                bundleID: "com.google.Chrome",
                windowTitle: "GitHub Settings",
                browserURL: "https://github.com/settings/pull/1"
            )
        )
        // Fails snippet's includeURL even though group's includeURL matched.
        XCTAssertFalse(
            folded.appliesTo(
                bundleID: "com.google.Chrome",
                windowTitle: "GitHub Issues",
                browserURL: "https://github.com/org/repo/issues/7"
            )
        )
    }

    // MARK: - BrowserURLBridge Cache, Timeout, Denial & Unsupported Browser

    func testBrowserURLBridgeCachesByPIDAndWindowTitle() {
        var queryCount = 0
        let bridge = BrowserURLBridge(
            queryExecutor: { browser in
                queryCount += 1
                return .url("https://example.com/\(browser.rawValue)/\(queryCount)")
            },
            permissionProbe: { _ in .authorized }
        )

        let keyA = BrowserURLCacheKey(processID: 100, windowTitle: "Tab A")
        let keyB = BrowserURLCacheKey(processID: 100, windowTitle: "Tab B")

        let first = bridge.resolveBlocking(key: keyA, bundleID: "com.apple.Safari", timeout: 0.2)
        let second = bridge.resolveBlocking(key: keyA, bundleID: "com.apple.Safari", timeout: 0.2)
        XCTAssertEqual(first, second)
        XCTAssertEqual(queryCount, 1, "Cache hit for same (pid, windowTitle) must not re-query")

        let third = bridge.resolveBlocking(key: keyB, bundleID: "com.apple.Safari", timeout: 0.2)
        XCTAssertNotEqual(first, third)
        XCTAssertEqual(queryCount, 2, "Different windowTitle must miss cache and query again")

        bridge.invalidate(processID: 100)
        XCTAssertNil(bridge.cachedURL(for: keyA))
        XCTAssertNil(bridge.cachedURL(for: keyB))
    }

    func testBrowserURLBridgeEnforcesStrictTimeoutForStalledBrowser() {
        let bridge = BrowserURLBridge(
            queryExecutor: { _ in
                Thread.sleep(forTimeInterval: 0.5)
                return .url("https://slow.example.com")
            },
            permissionProbe: { _ in .authorized }
        )

        let start = Date()
        let result = bridge.resolveBlocking(
            key: BrowserURLCacheKey(processID: 200, windowTitle: "Slow"),
            bundleID: "com.google.Chrome",
            timeout: 0.05
        )
        let elapsed = Date().timeIntervalSince(start)

        XCTAssertEqual(result, .timedOut)
        XCTAssertLessThan(elapsed, 0.3, "Strict timeout must prevent stalled browser from blocking")
    }

    func testBrowserURLBridgeDegradesCleanlyOnPermissionDenialAndUnsupportedApp() {
        var appleEventCount = 0
        var axFallbackCount = 0
        let bridge = BrowserURLBridge(
            queryExecutor: { _ in
                appleEventCount += 1
                return .permissionDenied
            },
            permissionProbe: { _ in .denied },
            axURLResolver: { pid, _ in
                axFallbackCount += 1
                return .url("https://mozilla.org/tab/\(pid)")
            }
        )

        // Non-browser app is unsupported: never queries Apple Events or AX fallback.
        XCTAssertFalse(bridge.canResolveURL(for: "com.apple.TextEdit"))
        let unsupportedResult = bridge.resolveBlocking(
            key: BrowserURLCacheKey(processID: 299, windowTitle: "Notes"),
            bundleID: "com.apple.TextEdit",
            timeout: 0.1
        )
        XCTAssertEqual(unsupportedResult, .unsupported)
        XCTAssertEqual(appleEventCount, 0)
        XCTAssertEqual(axFallbackCount, 0)

        // Firefox uses bounded AX fallback without running Apple Events.
        XCTAssertTrue(bridge.canResolveURL(for: "org.mozilla.firefox"))
        let firefoxResult = bridge.resolveBlocking(
            key: BrowserURLCacheKey(processID: 300, windowTitle: "Mozilla"),
            bundleID: "org.mozilla.firefox",
            timeout: 0.1
        )
        XCTAssertEqual(firefoxResult, .url("https://mozilla.org/tab/300"))
        XCTAssertEqual(appleEventCount, 0)
        XCTAssertEqual(axFallbackCount, 1)

        // Denied Apple Events browser stops querying after first denial.
        XCTAssertTrue(bridge.canResolveURL(for: "com.apple.Safari"))
        let first = bridge.resolveBlocking(
            key: BrowserURLCacheKey(processID: 301, windowTitle: "Docs"),
            bundleID: "com.apple.Safari",
            timeout: 0.1
        )
        XCTAssertEqual(first, .permissionDenied)
        XCTAssertFalse(bridge.canResolveURL(for: "com.apple.Safari"))

        let second = bridge.resolveBlocking(
            key: BrowserURLCacheKey(processID: 301, windowTitle: "Other Tab"),
            bundleID: "com.apple.Safari",
            timeout: 0.1
        )
        XCTAssertEqual(second, .permissionDenied)
        XCTAssertEqual(appleEventCount, 1, "Subsequent queries after denial must short-circuit")
    }

    // MARK: - EventTapEngine Conditional Refresh & Deferred Cold-Miss Verification

    func testNoAppleEventsRunWhenSnapshotHasNoURLScopedSnippets() {
        var queryCount = 0
        let bridge = BrowserURLBridge(
            queryExecutor: { _ in
                queryCount += 1
                return .url("https://github.com/org/repo")
            },
            permissionProbe: { _ in .authorized }
        )

        let engine = EventTapEngine()
        engine.browserURLBridge = bridge
        engine.isAIEnabledProvider = { false }
        engine.setFrontmostContextForTesting(
            EventTapEngine.FrontmostContext(bundleID: "com.apple.Safari", processID: 500)
        )
        engine.snippets = [
            SnippetModel(title: "Plain", triggerKeyword: ":pl", replacementText: "plain")
        ]
        engine.handleWindowTitleUpdate(pid: 500, title: "GitHub - Safari")

        let settle = expectation(description: "settle")
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.05) { settle.fulfill() }
        wait(for: [settle], timeout: 1.0)

        XCTAssertEqual(queryCount, 0, "Apple Events must never run when both URL-scoped snippets and AI are off")
    }

    func testBrowserURLRefreshesEagerlyForSupportedBrowsersWhenAIEnabledWithZeroURLSnippets() {
        let urls = [
            "https://mail.google.com/mail/u/0/#inbox",
            "https://app.slack.com/client/T123/C456",
            "https://chatgpt.com/c/abc",
            "https://claude.ai/chat/xyz"
        ]
        let lock = NSLock()
        var nextIndex = 0
        var lastQueriedExpectation: XCTestExpectation?

        let bridge = BrowserURLBridge(
            queryExecutor: { _ in
                lock.lock()
                let idx = min(nextIndex, urls.count - 1)
                nextIndex += 1
                let exp = lastQueriedExpectation
                lastQueriedExpectation = nil
                lock.unlock()
                exp?.fulfill()
                return .url(urls[idx])
            },
            permissionProbe: { _ in .authorized }
        )

        let engine = EventTapEngine()
        engine.browserURLBridge = bridge
        engine.isAIEnabledProvider = { true }
        engine.snippets = [
            SnippetModel(title: "Plain", triggerKeyword: ":pl", replacementText: "plain")
        ]
        XCTAssertFalse(engine.matchSnapshot.hasAnyURLScopedSnippets)

        // 1. Browser activation refreshes URL eagerly (Gmail).
        let expActivation = expectation(description: "activation refresh")
        lock.lock()
        lastQueriedExpectation = expActivation
        lock.unlock()
        engine.updateFrontmostContext(bundleID: "com.google.Chrome", processID: 610)
        wait(for: [expActivation], timeout: 1.0)
        let deadline1 = Date().addingTimeInterval(1.0)
        while engine.frontmostContext.browserURL != urls[0], Date() < deadline1 {
            RunLoop.current.run(until: Date().addingTimeInterval(0.01))
        }
        XCTAssertEqual(engine.frontmostContext.browserURL, urls[0])

        // 2. Window title change refreshes URL eagerly (Slack Web).
        let expTitle = expectation(description: "title refresh")
        lock.lock()
        lastQueriedExpectation = expTitle
        lock.unlock()
        engine.handleWindowTitleUpdate(pid: 610, title: "Slack | general")
        wait(for: [expTitle], timeout: 1.0)
        let deadline2 = Date().addingTimeInterval(1.0)
        while engine.frontmostContext.browserURL != urls[1], Date() < deadline2 {
            RunLoop.current.run(until: Date().addingTimeInterval(0.01))
        }
        XCTAssertEqual(engine.frontmostContext.browserURL, urls[1])

        // 3. Focused-element change refreshes URL eagerly (ChatGPT).
        let expFocus = expectation(description: "focus refresh")
        lock.lock()
        lastQueriedExpectation = expFocus
        lock.unlock()
        engine.handleFocusedElementChange(pid: 610)
        wait(for: [expFocus], timeout: 1.0)
        let deadline3 = Date().addingTimeInterval(1.0)
        while engine.frontmostContext.browserURL != urls[2], Date() < deadline3 {
            RunLoop.current.run(until: Date().addingTimeInterval(0.01))
        }
        XCTAssertEqual(engine.frontmostContext.browserURL, urls[2])

        // 4. Switching tabs to Claude.ai refreshes URL eagerly.
        let expClaude = expectation(description: "claude refresh")
        lock.lock()
        lastQueriedExpectation = expClaude
        lock.unlock()
        engine.handleWindowTitleUpdate(pid: 610, title: "Claude")
        wait(for: [expClaude], timeout: 1.0)
        let deadline4 = Date().addingTimeInterval(1.0)
        while engine.frontmostContext.browserURL != urls[3], Date() < deadline4 {
            RunLoop.current.run(until: Date().addingTimeInterval(0.01))
        }
        XCTAssertEqual(engine.frontmostContext.browserURL, urls[3])
    }

    func testMutedBrowserSkipsEagerAIBrowserURLRefresh() {
        var queryCount = 0
        let bridge = BrowserURLBridge(
            queryExecutor: { _ in
                queryCount += 1
                return .url("https://mail.google.com")
            },
            permissionProbe: { _ in .authorized }
        )

        let engine = EventTapEngine()
        engine.browserURLBridge = bridge
        engine.isAIEnabledProvider = { true }
        engine.snippets = []
        engine.setFrontmostContextForTesting(
            EventTapEngine.FrontmostContext(
                bundleID: "com.google.Chrome",
                processID: 611,
                isMuted: true
            )
        )
        engine.handleWindowTitleUpdate(pid: 611, title: "Inbox - Gmail")

        let settle = expectation(description: "settle muted")
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.05) { settle.fulfill() }
        wait(for: [settle], timeout: 1.0)

        XCTAssertEqual(queryCount, 0, "Muted browsers must not trigger eager AI browser URL refreshes")
    }

    func testWindowTitleUpdateRefreshesBrowserURLWhenURLScopedSnippetApplies() {
        // Assigning URL-scoped snippets refreshes once for the untitled window and the title
        // update refreshes again, so the executor legitimately runs more than once.
        let queried = expectation(description: "queried")
        queried.assertForOverFulfill = false
        let bridge = BrowserURLBridge(
            queryExecutor: { _ in
                queried.fulfill()
                return .url("https://github.com/bharathvbcr/DevType/pull/1")
            },
            permissionProbe: { _ in .authorized }
        )

        let engine = EventTapEngine()
        engine.browserURLBridge = bridge
        engine.setFrontmostContextForTesting(
            EventTapEngine.FrontmostContext(bundleID: "com.google.Chrome", processID: 600)
        )

        var urlSnippet = SnippetModel(title: "PR", triggerKeyword: ":pr", replacementText: "LGTM")
        urlSnippet.includeURLs = ["github.com/*/pull/*"]
        engine.snippets = [urlSnippet]
        engine.handleWindowTitleUpdate(pid: 600, title: "Pull Request #1")

        wait(for: [queried], timeout: 1.0)

        let deadline = Date().addingTimeInterval(1.0)
        while engine.frontmostContext.browserURL == nil, Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.01))
        }

        XCTAssertEqual(
            engine.frontmostContext.browserURL,
            "https://github.com/bharathvbcr/DevType/pull/1"
        )
    }

    func testColdMissURLMismatchRefusesBeforeEraseAndReinjectsSwallowedKey() {
        let bridge = BrowserURLBridge(
            queryExecutor: { _ in .url("https://news.ycombinator.com") },
            permissionProbe: { _ in .authorized }
        )

        let engine = EventTapEngine()
        engine.browserURLBridge = bridge

        let context = EventTapEngine.FrontmostContext(
            bundleID: "com.apple.Safari",
            processID: 700,
            windowTitle: "Hacker News",
            browserURL: nil
        )
        engine.setFrontmostContextForTesting(context)

        var urlSnippet = SnippetModel(title: "GH", triggerKeyword: ":gh", replacementText: "GitHub")
        urlSnippet.includeURLs = ["github.com"]
        engine.snippets = [urlSnippet]

        let scopeContext = ScopeMatchContext(
            bundleID: context.bundleID,
            windowTitle: context.windowTitle,
            browserURL: nil,
            allowPendingURLVerification: true
        )
        let match = engine.findMatch(
            characters: Array(":gh"),
            snapshot: engine.matchSnapshot,
            scopeContext: scopeContext
        )
        XCTAssertNotNil(match)
        XCTAssertEqual(match?.needsURLVerification, true)

        XCTAssertTrue(engine.tryBeginExpansion())
        let swallowed = SwallowedKey(didSwallow: true, unicode: "h", keyCode: 4, flags: [])
        engine.pipeline.oweSwallowedKey(swallowed)

        engine.performDeferredExpand(
            snippet: urlSnippet,
            triggerUTF16Length: 3,
            lastEventUTF16Count: 1,
            swallowed: swallowed,
            terminator: "",
            eraseCountOverride: nil,
            erasePlan: ErasePlan(text: ":gh", caseInsensitive: true),
            armedFocusPID: 700,
            pendingURLContext: context
        )

        XCTAssertEqual(engine.matchDropCounters.urlScopeMismatch, 1)
        XCTAssertFalse(engine.isExpanding)
        XCTAssertEqual(engine.frontmostContext.browserURL, "https://news.ycombinator.com")
    }

    // MARK: - Scope-Aware Conflicts & TriggerPrefixIndex

    func testDisjointAppScopesProduceZeroTriggerConflicts() {
        var safariGH = SnippetModel(title: "Safari GH", triggerKeyword: ":gh", replacementText: "safari")
        safariGH.includeApps = ["com.apple.Safari"]

        var terminalGH = SnippetModel(title: "Terminal GH", triggerKeyword: ":gh", replacementText: "term")
        terminalGH.includeApps = ["com.apple.Terminal"]

        var notesGHPR = SnippetModel(title: "Notes GHPR", triggerKeyword: ":ghpr", replacementText: "notespr")
        notesGHPR.includeApps = ["com.apple.Notes"]

        let group = SnippetGroup(name: "Scoped", snippets: [safariGH, terminalGH, notesGHPR])
        let conflicts = SnippetStore.triggerConflicts(in: [group])

        XCTAssertTrue(conflicts.isEmpty, "Disjoint app scopes must not raise duplicate or prefix conflicts")

        // The same prefix inside one app still shadows: ":gh" fires before ":ghpr" can finish.
        var terminalGHPR = SnippetModel(title: "Terminal GHPR", triggerKeyword: ":ghpr", replacementText: "termpr")
        terminalGHPR.includeApps = ["com.apple.Terminal"]
        let sameApp = SnippetGroup(name: "Terminal", snippets: [terminalGH, terminalGHPR])
        XCTAssertFalse(SnippetStore.triggerConflicts(in: [sameApp]).isEmpty)
    }

    func testOverlappingAppScopesStillRaiseConflicts() {
        var unscoped = SnippetModel(title: "Global", triggerKeyword: ":gh", replacementText: "global")
        var safari = SnippetModel(title: "Safari", triggerKeyword: ":gh", replacementText: "safari")
        safari.includeApps = ["com.apple.Safari"]

        let group = SnippetGroup(name: "Overlap", snippets: [unscoped, safari])
        let conflicts = SnippetStore.triggerConflicts(in: [group])
        XCTAssertEqual(conflicts.count, 1)
        if case .duplicateTrigger = conflicts[0].kind {
            // Expected
        } else {
            XCTFail("Expected duplicateTrigger for overlapping app scopes")
        }

        // Also ensure group-level disjoint apps suppress conflicts across groups.
        unscoped.includeApps = []
        let groupA = SnippetGroup(name: "A", includeApps: ["com.apple.Safari"], snippets: [unscoped])
        let groupB = SnippetGroup(name: "B", includeApps: ["com.apple.Terminal"], snippets: [
            SnippetModel(title: "Term", triggerKeyword: ":gh", replacementText: "term")
        ])
        XCTAssertTrue(SnippetStore.triggerConflicts(in: [groupA, groupB]).isEmpty)
    }

    func testTriggerPrefixIndexRespectsDisjointAppScopes() {
        var safariShort = SnippetModel(title: "Short", triggerKeyword: ":gh", replacementText: "short")
        safariShort.includeApps = ["com.apple.Safari"]

        var terminalLong = SnippetModel(title: "Long", triggerKeyword: ":ghpr", replacementText: "long")
        terminalLong.includeApps = ["com.apple.Terminal"]

        let index = TriggerPrefixIndex(snippets: [safariShort, terminalLong])
        XCTAssertFalse(
            index.isAmbiguous(trigger: ":gh", caseSensitive: false, bundleID: "com.apple.Safari"),
            "Disjoint longer trigger in Terminal must not force a 500 ms hold in Safari"
        )
        XCTAssertFalse(
            index.hasViableExtension(
                after: ":gh",
                bundleID: "com.apple.Safari"
            )
        )

        // When both share Safari, the hold must still engage.
        var safariLong = SnippetModel(title: "Safari Long", triggerKeyword: ":ghpr", replacementText: "long")
        safariLong.includeApps = ["com.apple.Safari"]
        let overlappingIndex = TriggerPrefixIndex(snippets: [safariShort, safariLong])
        XCTAssertTrue(
            overlappingIndex.isAmbiguous(
                trigger: ":gh",
                caseSensitive: false,
                bundleID: "com.apple.Safari"
            )
        )
        XCTAssertTrue(
            overlappingIndex.hasViableExtension(
                after: ":gh",
                bundleID: "com.apple.Safari"
            )
        )
    }

    func testBrowserURLBridgeRunsOneScriptAtATimeAndBoundsTheBacklog() {
        let gate = DispatchSemaphore(value: 0)
        let counterLock = NSLock()
        var running = 0
        var maxRunning = 0
        var invocations = 0
        let bridge = BrowserURLBridge(
            queryExecutor: { _ in
                counterLock.lock()
                running += 1
                invocations += 1
                maxRunning = max(maxRunning, running)
                counterLock.unlock()
                gate.wait()
                counterLock.lock()
                running -= 1
                counterLock.unlock()
                return .timedOut
            },
            permissionProbe: { _ in .authorized }
        )

        let callers = 6
        DispatchQueue.concurrentPerform(iterations: callers) { index in
            _ = bridge.resolveBlocking(
                key: BrowserURLCacheKey(processID: 900, windowTitle: "Tab \(index)"),
                bundleID: "com.apple.Safari",
                timeout: 0.05
            )
        }
        for _ in 0..<callers { gate.signal() }

        let drained = expectation(description: "scripts drained")
        DispatchQueue.global().async {
            let deadline = Date().addingTimeInterval(2)
            while Date() < deadline {
                counterLock.lock()
                let idle = running == 0
                counterLock.unlock()
                if idle { break }
                Thread.sleep(forTimeInterval: 0.01)
            }
            drained.fulfill()
        }
        wait(for: [drained], timeout: 3)

        counterLock.lock()
        defer { counterLock.unlock() }
        XCTAssertEqual(maxRunning, 1, "AppleScript must never run concurrently")
        XCTAssertLessThanOrEqual(invocations, BrowserURLBridge.maxOutstandingScripts)
    }

    func testOffMainObserverRemovalDetachesTheRunLoopSourceBeforeReturningAndLeavesMainStateAlone() throws {
        var created: AXObserver?
        let status = AXObserverCreate(getpid(), { _, _, _, _ in }, &created)
        guard status == .success, let observer = created else {
            throw XCTSkip("AXObserverCreate unavailable here (status \(status.rawValue))")
        }
        let source = AXObserverGetRunLoopSource(observer)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        defer { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }

        let engine = EventTapEngine()
        engine.axWindowObserver = observer
        engine.axObservedPID = getpid()

        var stillAttachedAfterReturn = true
        let done = DispatchSemaphore(value: 0)
        let worker = Thread {
            engine.removeAXWindowObserver()
            stillAttachedAfterReturn = CFRunLoopContainsSource(CFRunLoopGetMain(), source, .commonModes)
            done.signal()
        }
        worker.start()
        XCTAssertEqual(done.wait(timeout: .now() + 2), .success)

        XCTAssertFalse(stillAttachedAfterReturn, "no AX callback may reach the engine after an off-main removal returns")
        XCTAssertEqual(engine.axObservedPID, getpid(), "main-only observer state is not written off main")
    }

    func testSupportedBrowsersIncludeVivaldiOperaOrionAndRoutePWAsToAXFallback() {
        XCTAssertEqual(BrowserURLBridge.SupportedBrowser(bundleID: "com.vivaldi.Vivaldi"), .vivaldi)
        XCTAssertEqual(BrowserURLBridge.SupportedBrowser(bundleID: "com.operasoftware.Opera"), .opera)
        XCTAssertEqual(BrowserURLBridge.SupportedBrowser(bundleID: "com.kagi.orion"), .orion)
        XCTAssertEqual(BrowserURLBridge.SupportedBrowser.vivaldi.displayName, "Vivaldi")
        XCTAssertEqual(BrowserURLBridge.SupportedBrowser.opera.displayName, "Opera")
        XCTAssertEqual(BrowserURLBridge.SupportedBrowser.orion.displayName, "Orion")
        XCTAssertTrue(BrowserURLBridge.SupportedBrowser.orion.appleScriptSource?.contains("current tab of front window") == true)
        XCTAssertTrue(BrowserURLBridge.SupportedBrowser.vivaldi.appleScriptSource?.contains("active tab of front window") == true)
        XCTAssertTrue(BrowserURLBridge.SupportedBrowser.opera.appleScriptSource?.contains("active tab of front window") == true)

        // Installed Chromium PWAs and Safari WebApps must use Tier 2 AX fallback and never query
        // the parent browser window via AppleScript.
        let pwaBundles = [
            "com.google.Chrome.app.abcdefghijklmnopabcdefghijklmnop",
            "com.vivaldi.Vivaldi.app.abcdefghijklmnopabcdefghijklmnop",
            "com.operasoftware.Opera.app.abcdefghijklmnopabcdefghijklmnop",
            "com.apple.Safari.WebApp.12345678-1234-1234-1234-1234567890ab"
        ]
        var appleScriptQueryCount = 0
        var axFallbackQueryCount = 0
        let bridge = BrowserURLBridge(
            queryExecutor: { _ in
                appleScriptQueryCount += 1
                return .url("https://wrong-parent-window.example.com")
            },
            permissionProbe: { _ in .authorized },
            axURLResolver: { _, _ in
                axFallbackQueryCount += 1
                return .url("https://pwa.example.com/app")
            }
        )
        for (idx, pwa) in pwaBundles.enumerated() {
            guard case .accessibilityFallback = BrowserURLBridge.resolutionStrategy(for: pwa) else {
                XCTFail("Expected .accessibilityFallback for PWA \(pwa)")
                continue
            }
            XCTAssertTrue(bridge.canResolveURL(for: pwa), pwa)
            let result = bridge.resolveBlocking(
                key: BrowserURLCacheKey(processID: pid_t(400 + idx), windowTitle: "PWA"),
                bundleID: pwa,
                timeout: 0.1
            )
            XCTAssertEqual(result, .url("https://pwa.example.com/app"), pwa)
        }
        XCTAssertEqual(appleScriptQueryCount, 0, "PWA bundle IDs must never trigger parent-browser AppleScript")
        XCTAssertEqual(axFallbackQueryCount, pwaBundles.count, "PWA bundle IDs must resolve via AX fallback")
    }

    func testBrowserURLBridgeExpiresCachedSPAEntriesAfterTTL() {
        var now = Date(timeIntervalSinceReferenceDate: 1_000.0)
        var queryCount = 0
        let bridge = BrowserURLBridge(
            queryExecutor: { _ in
                queryCount += 1
                return .url("https://app.example.com/route/\(queryCount)")
            },
            permissionProbe: { _ in .authorized },
            cacheTTL: 2.0,
            now: { now }
        )
        let key = BrowserURLCacheKey(processID: 800, windowTitle: "Single Page App")

        let first = bridge.resolveBlocking(key: key, bundleID: "com.vivaldi.Vivaldi", timeout: 0.2)
        XCTAssertEqual(first, .url("https://app.example.com/route/1"))
        XCTAssertEqual(queryCount, 1)

        // Within TTL: cached URL is returned without re-querying.
        now = now.addingTimeInterval(1.0)
        let second = bridge.resolveBlocking(key: key, bundleID: "com.vivaldi.Vivaldi", timeout: 0.2)
        XCTAssertEqual(second, .url("https://app.example.com/route/1"))
        XCTAssertEqual(queryCount, 1)

        // Past TTL: stale entry expires and re-queries for the fresh SPA route.
        now = now.addingTimeInterval(1.5)
        XCTAssertNil(bridge.cachedURL(for: key))
        let third = bridge.resolveBlocking(key: key, bundleID: "com.vivaldi.Vivaldi", timeout: 0.2)
        XCTAssertEqual(third, .url("https://app.example.com/route/2"))
        XCTAssertEqual(queryCount, 2)
    }

    func testAppSwitchAndWindowTitleChangeInvalidateBrowserURLCache() {
        let bridge = BrowserURLBridge(
            queryExecutor: { _ in .url("https://github.com/org/repo") },
            permissionProbe: { _ in .authorized }
        )
        let engine = EventTapEngine()
        engine.browserURLBridge = bridge

        let keyA = BrowserURLCacheKey(processID: 910, windowTitle: "GitHub")
        bridge.storeURL("https://github.com/org/repo", for: keyA)
        engine.setFrontmostContextForTesting(
            EventTapEngine.FrontmostContext(
                bundleID: "com.google.Chrome",
                processID: 910,
                windowTitle: "GitHub",
                browserURL: "https://github.com/org/repo"
            )
        )

        // Window title change invalidates cached entries for the browser PID.
        engine.handleWindowTitleUpdate(pid: 910, title: "Settings")
        XCTAssertNil(bridge.cachedURL(for: keyA))

        // App switch invalidates cached entries for the departing and arriving PIDs.
        let keyB = BrowserURLCacheKey(processID: 910, windowTitle: "Settings")
        let keyOther = BrowserURLCacheKey(processID: 920, windowTitle: "Orion Tab")
        bridge.storeURL("https://github.com/settings", for: keyB)
        bridge.storeURL("https://kagi.com", for: keyOther)

        engine.updateFrontmostContext(bundleID: "com.kagi.orion", processID: 920)
        XCTAssertNil(bridge.cachedURL(for: keyB))
        XCTAssertNil(bridge.cachedURL(for: keyOther))
    }
}
