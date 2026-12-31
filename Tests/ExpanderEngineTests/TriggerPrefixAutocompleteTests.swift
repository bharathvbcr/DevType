import Carbon.HIToolbox
import Foundation
import XCTest
@testable import ExpanderEngine
@testable import InjectionTestSupport

final class TriggerPrefixAutocompleteTests: XCTestCase {

    // MARK: - TriggerPrefixScan.forEachMatch

    func testScanForEachMatchAgreesWithExhaustivePrefixSearch() {
        let keys = [";sig", ";signature", ";signoff", ";site", ";slm", ";slmabout", ";other", "안녕", "안녕하세요"]
        let scan = TriggerPrefixScan(foldedKeys: keys)

        for prefix in [";s", ";si", ";sig", ";slm", ";z", "안", "안녕"] {
            for includeExact in [false, true] {
                var expected: Set<Int> = []
                for (index, key) in keys.enumerated() where key.hasPrefix(prefix) {
                    if includeExact || key.count > prefix.count {
                        expected.insert(index)
                    }
                }

                var actual: Set<Int> = []
                scan.forEachMatch(forPrefix: prefix, includeExact: includeExact) { index in
                    actual.insert(index)
                    return true
                }

                XCTAssertEqual(
                    actual,
                    expected,
                    "Mismatch for prefix=\(prefix) includeExact=\(includeExact)"
                )
            }
        }
    }

    func testScanForEachMatchStopsEarlyWhenVisitorReturnsFalse() {
        let keys = [";a1", ";a2", ";a3", ";a4", ";a5", ";a6"]
        let scan = TriggerPrefixScan(foldedKeys: keys)

        var visited: [Int] = []
        scan.forEachMatch(forPrefix: ";a", includeExact: false) { index in
            visited.append(index)
            return visited.count < 3
        }

        XCTAssertEqual(visited.count, 3)
    }

    // MARK: - TriggerPrefixIndex.prefixCandidates & Filtering

    func testPrefixCandidatesFilterEnabledLiteralScopeAndSecretRules() {
        let validAlpha = SnippetModel(
            title: "Greeting",
            triggerKeyword: ";hello",
            replacementText: "Hello, world!"
        )
        let validBeta = SnippetModel(
            title: "Help Desk",
            triggerKeyword: ";help",
            replacementText: "Contact helpdesk@example.com"
        )
        let disabledSnippet = SnippetModel(
            title: "Disabled",
            triggerKeyword: ";held",
            replacementText: "Should not appear",
            enabled: false
        )
        let searchOnlySnippet = SnippetModel(
            title: "Search Only",
            triggerKeyword: ";helium",
            replacementText: "Palette only",
            invocationMode: .searchOnly
        )
        let regexSnippet = SnippetModel(
            title: "Regex",
            triggerKeyword: ";he[0-9]+",
            replacementText: "Regex match",
            isRegexTrigger: true
        )
        let parameterizedSnippet = SnippetModel(
            title: "Parameterized",
            triggerKeyword: ";he{name}",
            replacementText: "Hi {name}",
            isParameterizedTrigger: true
        )
        let secretSnippet = SnippetModel(
            title: "API Key",
            triggerKeyword: ";hesk",
            replacementText: "sk-super-secret-token",
            isSecret: true
        )
        let safariOnlySnippet = SnippetModel(
            title: "Safari Only",
            triggerKeyword: ";hesafari",
            replacementText: "Safari template",
            includeApps: ["com.apple.Safari"]
        )
        let notesExcludedSnippet = SnippetModel(
            title: "Not Notes",
            triggerKeyword: ";henotnotes",
            replacementText: "Excluded in Notes",
            excludeApps: ["com.apple.Notes"]
        )
        let titleScopedSnippet = SnippetModel(
            title: "PR Template",
            triggerKeyword: ";hepr",
            replacementText: "## Summary",
            includeWindowTitleRegexes: ["Pull Request"]
        )
        let urlScopedSnippet = SnippetModel(
            title: "GitHub Issue",
            triggerKeyword: ";hegh",
            replacementText: "Steps to reproduce:",
            includeURLs: ["github.com"]
        )
        let execScopedSnippet = SnippetModel(
            title: "Xcode Only",
            triggerKeyword: ";hexcode",
            replacementText: "// MARK: -",
            includeExecPatterns: ["Xcode.app"]
        )

        let all = [
            validAlpha,
            validBeta,
            disabledSnippet,
            searchOnlySnippet,
            regexSnippet,
            parameterizedSnippet,
            secretSnippet,
            safariOnlySnippet,
            notesExcludedSnippet,
            titleScopedSnippet,
            urlScopedSnippet,
            execScopedSnippet
        ]
        let snapshot = SnippetMatchSnapshot(snippets: all)

        let notesContext = ScopeMatchContext(bundleID: "com.apple.Notes")
        let notesCandidates = snapshot.prefixCandidates(for: ";he", context: notesContext, limit: 20)
        XCTAssertEqual(Set(notesCandidates.map(\.trigger)), [";hello", ";help"])

        let safariGitHubContext = ScopeMatchContext(
            bundleID: "com.apple.Safari",
            windowTitle: "Open Pull Request #42",
            browserURL: "https://github.com/org/repo/pull/42"
        )
        let safariCandidates = snapshot.prefixCandidates(for: ";he", context: safariGitHubContext, limit: 20)
        XCTAssertEqual(
            Set(safariCandidates.map(\.trigger)),
            [";hello", ";help", ";hesafari", ";henotnotes", ";hepr", ";hegh"]
        )

        let xcodeContext = ScopeMatchContext(
            bundleID: "com.apple.dt.Xcode",
            executablePath: "/Applications/Xcode.app/Contents/MacOS/Xcode"
        )
        let xcodeCandidates = snapshot.prefixCandidates(for: ";he", context: xcodeContext, limit: 20)
        XCTAssertTrue(xcodeCandidates.contains(where: { $0.trigger == ";hexcode" }))
    }

    /// Each level of a nested group can add its own allowlist. The popup must check all of them, like a
    /// typed trigger does, or it lists a snippet that accepting then refuses.
    func testPrefixCandidatesCheckEveryNestedGroupAllowlist() throws {
        func listed(
            root: SnippetGroup,
            leaf: SnippetGroup,
            context: ScopeMatchContext
        ) throws -> Bool {
            let snippet = try XCTUnwrap(SnippetStore.expandableSnippets(in: [root, leaf]).first)
            let snapshot = SnippetMatchSnapshot(snippets: [snippet])
            let isListed = !snapshot.prefixCandidates(for: ";lg", context: context).isEmpty
            XCTAssertEqual(
                isListed,
                snippet.appliesTo(context: context, compiledScope: snapshot.compiledScopeRules[snippet.id]),
                "The popup and a typed trigger must agree."
            )
            return isListed
        }

        // Literal titles only, so nothing is compiled.
        let titleRoot = SnippetGroup(name: "Root", includeWindowTitles: ["GitHub"])
        let titleLeaf = SnippetGroup(
            name: "Leaf",
            includeWindowTitles: ["PR"],
            snippets: [SnippetModel(
                title: "LGTM",
                triggerKeyword: ";lgtm",
                replacementText: "Looks good",
                includeWindowTitles: ["Files changed"]
            )],
            parentID: titleRoot.id
        )
        XCTAssertFalse(try listed(
            root: titleRoot,
            leaf: titleLeaf,
            context: ScopeMatchContext(bundleID: "com.apple.Safari", windowTitle: "GitHub - Files changed")
        ))
        XCTAssertTrue(try listed(
            root: titleRoot,
            leaf: titleLeaf,
            context: ScopeMatchContext(bundleID: "com.apple.Safari", windowTitle: "GitHub - PR 42 - Files changed")
        ))

        // A title regex and executable patterns, which are compiled, plus addresses.
        let mixedRoot = SnippetGroup(
            name: "Root",
            includeWindowTitles: ["GitHub"],
            includeURLs: ["github.com"],
            includeExecPatterns: ["Safari|Chrome"]
        )
        let mixedLeaf = SnippetGroup(
            name: "Leaf",
            includeWindowTitleRegexes: ["PR [0-9]+"],
            includeURLs: ["github.com/org/repo"],
            includeExecPatterns: ["Safari"],
            snippets: [SnippetModel(
                title: "LGTM",
                triggerKeyword: ";lgtm",
                replacementText: "Looks good",
                includeWindowTitles: ["Files changed"],
                includeURLs: ["*/pull/*"],
                includeExecPatterns: ["Applications"]
            )],
            parentID: mixedRoot.id
        )
        let matching = ScopeMatchContext(
            bundleID: "com.apple.Safari",
            windowTitle: "GitHub - PR 42 - Files changed",
            browserURL: "https://github.com/org/repo/pull/42",
            executablePath: "/Applications/Safari.app/Contents/MacOS/Safari"
        )
        XCTAssertTrue(try listed(root: mixedRoot, leaf: mixedLeaf, context: matching))

        var wrongTitle = matching
        wrongTitle.windowTitle = "GitHub - Issues - Files changed"
        XCTAssertFalse(try listed(root: mixedRoot, leaf: mixedLeaf, context: wrongTitle))

        var wrongURL = matching
        wrongURL.browserURL = "https://github.com/other/repo/pull/42"
        XCTAssertFalse(try listed(root: mixedRoot, leaf: mixedLeaf, context: wrongURL))

        var wrongExecutable = matching
        wrongExecutable.executablePath = "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"
        XCTAssertFalse(try listed(root: mixedRoot, leaf: mixedLeaf, context: wrongExecutable))
    }

    func testPrefixCandidatesRespectCaseSensitivityAndExactMatchFlag() {
        let caseSensitive = SnippetModel(
            title: "Upper Sig",
            triggerKeyword: ";SIG",
            replacementText: "UPPER",
            isCaseSensitive: true
        )
        let caseInsensitive = SnippetModel(
            title: "Lower Sig",
            triggerKeyword: ";signature",
            replacementText: "Regards,",
            isCaseSensitive: false
        )
        let snapshot = SnippetMatchSnapshot(snippets: [caseSensitive, caseInsensitive])
        let context = ScopeMatchContext(bundleID: "com.apple.Notes")

        let lowerPrefix = snapshot.prefixCandidates(for: ";si", context: context, limit: 10)
        XCTAssertEqual(lowerPrefix.map(\.trigger), [";signature"])

        let upperPrefix = snapshot.prefixCandidates(for: ";SI", context: context, limit: 10)
        XCTAssertEqual(Set(upperPrefix.map(\.trigger)), [";SIG", ";signature"])

        let exactExcluded = snapshot.prefixCandidates(for: ";SIG", context: context, limit: 10, includeExact: false)
        XCTAssertEqual(exactExcluded.map(\.trigger), [";signature"])

        let exactIncluded = snapshot.prefixCandidates(for: ";SIG", context: context, limit: 10, includeExact: true)
        XCTAssertEqual(Set(exactIncluded.map(\.trigger)), [";SIG", ";signature"])
    }

    func testSanitizedPreviewNeverExposesSecretBodiesAndNormalizesWhitespace() {
        let secret = SnippetModel(
            title: "Prod Token",
            triggerKeyword: ";tok",
            replacementText: "ghp_secret_value_12345",
            isSecret: true
        )
        XCTAssertEqual(TriggerPrefixCandidate.sanitizedPreview(for: secret), "")

        let multiLine = SnippetModel(
            title: "Greeting",
            triggerKeyword: ";hi",
            replacementText: "  Hello\n   world\t!  "
        )
        XCTAssertEqual(TriggerPrefixCandidate.sanitizedPreview(for: multiLine), "Hello world !")

        let long = SnippetModel(title: "Long", triggerKeyword: ";lo", replacementText: "ab cd ef")
        XCTAssertEqual(TriggerPrefixCandidate.sanitizedPreview(for: long, limit: 5), "ab cd…")
        XCTAssertEqual(TriggerPrefixCandidate.sanitizedPreview(for: long, limit: 6), "ab cd…")
        XCTAssertEqual(TriggerPrefixCandidate.sanitizedPreview(for: long, limit: 8), "ab cd ef")
    }

    // MARK: - TriggerAutocompletePreferences

    func testPreferencesClampAndPersistInCustomSuite() throws {
        let suiteName = "TriggerAutocompletePreferencesTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer {
            UserDefaults.standard.removePersistentDomain(forName: suiteName)
            TriggerAutocompletePreferences.reload(defaults: .standard)
        }

        XCTAssertEqual(TriggerAutocompletePreferences.storedEnabled(defaults: defaults), true)
        XCTAssertEqual(TriggerAutocompletePreferences.storedMinPrefixLength(defaults: defaults), 2)
        XCTAssertEqual(
            TriggerAutocompletePreferences.storedAcceptKey(defaults: defaults), .tab,
            "Return keeps its normal job unless the user chooses it as an accept key"
        )
        XCTAssertEqual(TriggerAutocompletePreferences.storedNumberShortcutsEnabled(defaults: defaults), true)

        TriggerAutocompletePreferences.setEnabled(false, defaults: defaults)
        TriggerAutocompletePreferences.setMinPrefixLength(99, defaults: defaults)
        TriggerAutocompletePreferences.setAcceptKey(.returnKey, defaults: defaults)
        TriggerAutocompletePreferences.setNumberShortcutsEnabled(false, defaults: defaults)

        XCTAssertFalse(TriggerAutocompletePreferences.storedEnabled(defaults: defaults))
        XCTAssertEqual(
            TriggerAutocompletePreferences.storedMinPrefixLength(defaults: defaults),
            TriggerAutocompletePreferences.minPrefixLengthCeiling
        )
        XCTAssertEqual(TriggerAutocompletePreferences.storedAcceptKey(defaults: defaults), .returnKey)
        XCTAssertFalse(TriggerAutocompletePreferences.storedNumberShortcutsEnabled(defaults: defaults))
        XCTAssertTrue(TriggerAutocompleteAcceptKey.tab.acceptsTab)
        XCTAssertFalse(TriggerAutocompleteAcceptKey.tab.acceptsReturn)
        XCTAssertFalse(TriggerAutocompleteAcceptKey.returnKey.acceptsTab)
        XCTAssertTrue(TriggerAutocompleteAcceptKey.returnKey.acceptsReturn)
        XCTAssertTrue(TriggerAutocompleteAcceptKey.tabOrReturn.acceptsTab)
        XCTAssertTrue(TriggerAutocompleteAcceptKey.tabOrReturn.acceptsReturn)
    }

    // MARK: - EventTapEngine Prefix-Erase Expansion

    func testExpandFromTriggerAutocompleteErasesOnlyTypedPrefixAndInjectsSnippet() throws {
        let snippet = SnippetModel(
            title: "Signature",
            triggerKeyword: ";signature",
            replacementText: "Best regards, DevType"
        )
        let harness = try InjectionHarness()
        harness.frontmostBundleID = "com.apple.Notes"
        harness.page.values[harness.page.key(harness.field)] = "Hello ;sig"
        harness.page.selections[harness.page.key(harness.field)] = NSRange(location: 10, length: 0)

        let engine = EventTapEngine()
        engine.pipeline = harness.pipeline
        engine.snippets = [snippet]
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
            let reason = allowed ? "ok" : "blocked"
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
        let context = EventTapEngine.FrontmostContext(
            bundleID: "com.apple.Notes",
            processID: harness.frontmostPID
        )
        engine.setFrontmostContextForTesting(context)

        let expanded = expectation(description: "autocomplete expansion succeeded")
        engine.onExpansionSucceeded = { expandedSnippet in
            XCTAssertEqual(expandedSnippet.id, snippet.id)
            expanded.fulfill()
        }

        let started = engine.expandFromTriggerAutocomplete(
            snippetID: snippet.id,
            typedPrefix: ";sig",
            focusPID: harness.frontmostPID,
            context: context
        )
        XCTAssertTrue(started)

        wait(for: [expanded], timeout: 5)
        XCTAssertEqual(harness.page.values[harness.page.key(harness.field)], "Hello Best regards, DevType")
    }

    // MARK: - Site scope and late input

    /// A browser tab whose address is not cached yet and turns out to be off the snippet's site.
    private func makeColdBrowserEngine(snippets: [SnippetModel]) -> EventTapEngine {
        let engine = EventTapEngine()
        engine.browserURLBridge = BrowserURLBridge(
            queryExecutor: { _ in .url("https://news.ycombinator.com") },
            permissionProbe: { _ in .authorized },
            axURLResolver: { _, _ in .url("https://news.ycombinator.com") }
        )
        engine.typeAheadReplayPoster = { _ in }
        engine.swallowedKeyPoster = { _ in }
        engine.liveSecureInputProbe = { false }
        var env = EventTapEngine.ExpansionEnvironment()
        env.permissionSnapshot = {
            PermissionSnapshot(canListenTap: true, canUseAX: true, canPostEvents: true)
        }
        env.recordInjectOutcome = { _, _, _ in }
        engine.expansionEnvironment = env
        // Snippets first: assigning them while the browser is frontmost would warm the cache.
        engine.setFrontmostContextForTesting(
            EventTapEngine.FrontmostContext(bundleID: "com.apple.Notes", processID: 1)
        )
        engine.snippets = snippets
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        engine.setFrontmostContextForTesting(
            EventTapEngine.FrontmostContext(
                bundleID: "com.apple.Safari", processID: 700, windowTitle: "Hacker News"
            )
        )
        return engine
    }

    func testAcceptingASiteScopedSnippetChecksAnUnknownAddressBeforeErasing() {
        let snippet = SnippetModel(
            title: "GH", triggerKeyword: ";github", replacementText: "GitHub", includeURLs: ["github.com"]
        )
        let engine = makeColdBrowserEngine(snippets: [snippet])

        XCTAssertTrue(engine.expandFromTriggerAutocomplete(snippetID: snippet.id, typedPrefix: ";gi"))
        let deadline = Date(timeIntervalSinceNow: 5)
        while engine.isExpanding, Date() < deadline {
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
        }
        XCTAssertFalse(engine.isExpanding)
        XCTAssertEqual(engine.matchDropCounters.urlScopeMismatch, 1)

        // The check cached the address, so a second attempt is refused outright.
        XCTAssertFalse(engine.expandFromTriggerAutocomplete(snippetID: snippet.id, typedPrefix: ";gi"))
    }

    func testInputAfterTheAcceptKeyAbortsBeforeErasing() {
        let snippet = SnippetModel(title: "Sig", triggerKeyword: ";signature", replacementText: "Regards")
        let engine = makeColdBrowserEngine(snippets: [snippet])

        let accepted = engine.inputClock.arm()
        engine.inputClock.mark(at: accepted.armedAt + 0.001)
        XCTAssertFalse(
            engine.expandFromTriggerAutocomplete(
                snippetID: snippet.id, typedPrefix: ";sig", acceptedInput: accepted
            ),
            "the late key sits between the prefix and the caret, so a blind erase would hit it"
        )
        XCTAssertFalse(engine.isExpanding)
    }
}

// MARK: - EventTapEngine Tap-Thread Interception Tests

private final class AutocompleteTapProbe: @unchecked Sendable {
    private let lock = UnfairLock()
    private var _events: [TriggerAutocompleteBufferEvent] = []
    private var _mouseDownCount = 0
    private var _visible = false

    var events: [TriggerAutocompleteBufferEvent] {
        lock.withLock { _events }
    }

    var mouseDownCount: Int {
        lock.withLock { _mouseDownCount }
    }

    var visible: Bool {
        get { lock.withLock { _visible } }
        set { lock.withLock { _visible = newValue } }
    }

    func record(_ event: TriggerAutocompleteBufferEvent) {
        lock.withLock { _events.append(event) }
    }

    func recordMouseDown() {
        lock.withLock { _mouseDownCount += 1 }
    }
}

final class TapTriggerAutocompleteInterceptionTests: TapEventTestCase {

    override func tearDown() {
        engine.onTriggerAutocompleteKey = nil
        engine.onTriggerAutocompleteMouseDown = nil
        engine.onTriggerAutocompleteBufferChanged = nil
        engine.isTriggerAutocompleteVisibleProvider = nil
        super.tearDown()
    }

    func testConsumeKeepBufferSwallowsNavigationWithoutClearingRingBuffer() {
        engine.onTriggerAutocompleteKey = { keyCode, _, _ in
            keyCode == Int64(kVK_DownArrow) ? .consumeKeepBuffer : .ignore
        }

        type("`s")
        XCTAssertEqual(ring, "`s")

        let navResult = key("", keyCode: Int64(kVK_DownArrow))
        XCTAssertNil(navResult, "Down arrow must be consumed while autocomplete popup is visible")
        XCTAssertEqual(ring, "`s", "Navigation must preserve the typed prefix in ringBuffer")
    }

    func testConsumeResetBufferSwallowsAcceptAndClearsRingBuffer() {
        engine.onTriggerAutocompleteKey = { keyCode, _, _ in
            keyCode == Int64(kVK_Tab) ? .consumeResetBuffer : .ignore
        }

        type("`s")
        XCTAssertEqual(ring, "`s")

        let acceptResult = key("\t", keyCode: Int64(kVK_Tab))
        XCTAssertNil(acceptResult, "Tab must be consumed when autocomplete accepts")
        XCTAssertEqual(ring, "", "Accepting or dismissing must clear ringBuffer")
    }

    func testTypingPrefixEmitsCandidatesAndMutedAppDismisses() {
        engine.browserURLBridge = BrowserURLBridge(
            queryExecutor: { _ in .failed("offline") },
            permissionProbe: { _ in .authorized },
            axURLResolver: { _, _ in .failed("offline") }
        )
        engine.snippets += [
            SnippetModel(title: "Site", triggerKeyword: "`site", replacementText: "x", includeURLs: ["github.com"])
        ]
        let probe = AutocompleteTapProbe()
        engine.triggerAutocompleteEnabledProvider = { true }
        engine.triggerAutocompleteMinPrefixLengthProvider = { 2 }
        engine.onTriggerAutocompleteBufferChanged = { event in
            probe.record(event)
        }
        engine.onTriggerAutocompleteMouseDown = {
            probe.recordMouseDown()
        }

        type("`s")
        guard let last = probe.events.last else {
            return XCTFail("Expected autocomplete candidates event after typing `s")
        }
        if case .updated(let prefix, let candidates, _) = last {
            XCTAssertEqual(prefix, "`s")
            // `site is limited to a site, and this page's address is not known yet.
            XCTAssertEqual(Set(candidates.map(\.trigger)), ["`slm", "`slmabout"])
        } else {
            XCTFail("Expected .updated event, got \(last)")
        }

        click()
        XCTAssertEqual(probe.mouseDownCount, 1)

        setFrontmost(pid: 735, bundleID: "com.apple.Safari", muted: true)
        key("l")
        if case .dismissed(let reason) = probe.events.last {
            XCTAssertEqual(reason, .mutedApp)
        } else {
            XCTFail("Expected .dismissed(.mutedApp) when typing in a muted app")
        }
    }
}
