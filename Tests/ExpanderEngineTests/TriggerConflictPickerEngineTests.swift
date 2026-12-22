import Carbon.HIToolbox
import Foundation
import XCTest
@testable import ExpanderEngine
@testable import InjectionTestSupport

final class TriggerConflictPickerEngineTests: XCTestCase {

    // MARK: - AbbreviationMatcher & LayoutAwareMatcher multi-candidate lookup

    func testAbbreviationMatcherCollectsAllInScopeDuplicateAndCaseShadowCandidatesInLibraryOrder() {
        let first = SnippetModel(
            title: "Greeting Formal",
            triggerKeyword: ";hi",
            replacementText: "Hello there",
            isCaseSensitive: true
        )
        let second = SnippetModel(
            title: "Greeting Casual",
            triggerKeyword: ";HI",
            replacementText: "Hey!",
            isCaseSensitive: false
        )
        let third = SnippetModel(
            title: "Greeting Team",
            triggerKeyword: ";hi",
            replacementText: "Hi team",
            isCaseSensitive: true
        )
        let outOfScope = SnippetModel(
            title: "Terminal Only",
            triggerKeyword: ";hi",
            replacementText: "echo hi",
            includeApps: ["com.apple.Terminal"]
        )

        let matcher = AbbreviationMatcher(snippets: [first, second, outOfScope, third])
        let match = matcher.match(
            characters: Array(";hi"),
            scopeContext: ScopeMatchContext(bundleID: "com.apple.Notes")
        )

        XCTAssertNotNil(match)
        XCTAssertEqual(match?.snippet.id, first.id)
        XCTAssertEqual(match?.candidates.map(\.id), [first.id, second.id, third.id])
        XCTAssertEqual(match?.additionalCandidates.map(\.id), [second.id, third.id])
        XCTAssertFalse(match?.needsURLVerification ?? true)
    }

    func testAbbreviationMatcherSingleMatchKeepsAdditionalCandidatesEmpty() {
        let single = SnippetModel(title: "Solo", triggerKeyword: ";solo", replacementText: "only one")
        let other = SnippetModel(title: "Other", triggerKeyword: ";other", replacementText: "else")

        let matcher = AbbreviationMatcher(snippets: [single, other])
        let match = matcher.match(
            characters: Array(";solo"),
            scopeContext: ScopeMatchContext(bundleID: "com.apple.Notes")
        )

        XCTAssertEqual(match?.snippet.id, single.id)
        XCTAssertTrue(match?.additionalCandidates.isEmpty == true)
        XCTAssertEqual(match?.candidates.count, 1)
    }

    func testAbbreviationMatcherRespectsDelimiterModeFilteringWhenCollectingCandidates() {
        let immediate = SnippetModel(
            title: "Immediate",
            triggerKeyword: ";go",
            replacementText: "now",
            isCaseSensitive: false,
            delimiterModeOverride: .immediate
        )
        let delimited = SnippetModel(
            title: "Delimited",
            triggerKeyword: ";go",
            replacementText: "after space",
            isCaseSensitive: false,
            delimiterModeOverride: .keepDelimiter
        )

        let matcher = AbbreviationMatcher(snippets: [immediate, delimited])
        let context = ScopeMatchContext(bundleID: "com.apple.Notes")

        // Typing the bare trigger fires only the immediate-mode snippet.
        let immediateMatch = matcher.match(characters: Array(";go"), scopeContext: context)
        XCTAssertEqual(immediateMatch?.candidates.map(\.id), [immediate.id])
        XCTAssertTrue(immediateMatch?.additionalCandidates.isEmpty == true)

        // Typing the trigger plus a delimiter fires only the delimiter-mode snippet.
        let delimitedMatch = matcher.match(characters: Array(";go "), scopeContext: context)
        XCTAssertEqual(delimitedMatch?.candidates.map(\.id), [delimited.id])
        XCTAssertTrue(delimitedMatch?.additionalCandidates.isEmpty == true)
    }

    func testLayoutAwareMatcherCarriesAdditionalCandidatesThroughDecision() throws {
        let first = SnippetModel(title: "First", triggerKeyword: ";dup", replacementText: "one")
        let second = SnippetModel(title: "Second", triggerKeyword: ";dup", replacementText: "two")

        let decision = LayoutAwareMatcher.decide(
            composedCharacters: Array(";dup"),
            layout: LayoutBuffer(),
            matcher: AbbreviationMatcher(snippets: [first, second]),
            allowPhysicalFallback: false,
            scopeContext: ScopeMatchContext(bundleID: "com.apple.Notes")
        )

        let unwrapped = try XCTUnwrap(decision, "Expected a decision for duplicate immediate triggers")
        XCTAssertEqual(unwrapped.match.snippet.id, first.id)
        XCTAssertEqual(unwrapped.candidates.map(\.id), [first.id, second.id])
    }

    // MARK: - EventTapEngine runtime conflict picker flow

    private func makeDriver(
        snippets: [SnippetModel],
        bundleID: String = "com.apple.Notes",
        browserURL: String? = nil,
        windowTitle: String? = nil
    ) throws -> (harness: InjectionHarness, engine: EventTapEngine) {
        let harness = try InjectionHarness()
        harness.frontmostBundleID = bundleID
        harness.page.values[harness.page.key(harness.field)] = ""
        harness.page.selections[harness.page.key(harness.field)] = NSRange(location: 0, length: 0)

        let engine = EventTapEngine()
        engine.pipeline = harness.pipeline
        engine.snippets = snippets
        engine.typeAheadReplayPoster = { _ in }
        engine.swallowedKeyPoster = { _ in }
        engine.liveSecureInputProbe = { [weak harness] in harness?.secureInput ?? false }
        engine.triggerConflictPickerEnabledProvider = { true }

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
        engine.setFrontmostContextForTesting(
            EventTapEngine.FrontmostContext(
                bundleID: bundleID,
                processID: harness.frontmostPID,
                windowTitle: windowTitle,
                browserURL: browserURL
            )
        )
        return (harness, engine)
    }

    func testChoosingSecondCandidateInConflictPickerExpandsChosenSnippet() throws {
        let first = SnippetModel(title: "Alpha", triggerKeyword: ";dup", replacementText: "FIRST_VALUE")
        let second = SnippetModel(title: "Beta", triggerKeyword: ";dup", replacementText: "SECOND_VALUE")
        let (harness, engine) = try makeDriver(snippets: [first, second])

        harness.page.values[harness.page.key(harness.field)] = ";du"
        harness.page.selections[harness.page.key(harness.field)] = NSRange(location: 3, length: 0)

        var presentedTrigger: String?
        var presentedIDs: [UUID] = []
        var expandedSnippet: SnippetModel?
        let done = expectation(description: "chosen candidate expanded")

        engine.presentTriggerConflictPicker = { trigger, candidates, _, completion in
            presentedTrigger = trigger
            presentedIDs = candidates.map(\.id)
            completion(candidates[1], true)
        }
        engine.onExpansionSucceeded = { snippet in
            expandedSnippet = snippet
            done.fulfill()
        }

        XCTAssertTrue(engine.tryBeginExpansion())
        let swallowed = SwallowedKey(didSwallow: true, unicode: "p", keyCode: 35, flags: [])
        engine.pipeline.oweSwallowedKey(swallowed)

        engine.performDeferredExpand(
            snippet: first,
            additionalCandidates: [second],
            typedTrigger: ";dup",
            triggerUTF16Length: 4,
            lastEventUTF16Count: 1,
            swallowed: swallowed,
            terminator: "",
            eraseCountOverride: nil,
            erasePlan: ErasePlan.forMatch(
                matchedTrigger: ";dup",
                terminator: "",
                swallowed: swallowed,
                caseInsensitive: true
            ),
            armedFocusPID: harness.frontmostPID
        )

        wait(for: [done], timeout: 3.0)
        XCTAssertEqual(presentedTrigger, ";dup")
        XCTAssertEqual(presentedIDs, [first.id, second.id])
        XCTAssertEqual(expandedSnippet?.id, second.id)
        XCTAssertEqual(harness.page.value(of: harness.field), "SECOND_VALUE")
    }

    func testCancellingConflictPickerReinjectsSwallowedKeyOnlyWhenFocusReturned() throws {
        let first = SnippetModel(title: "Alpha", triggerKeyword: ";dup", replacementText: "FIRST")
        let second = SnippetModel(title: "Beta", triggerKeyword: ";dup", replacementText: "SECOND")
        let (harness, engine) = try makeDriver(snippets: [first, second])

        // A refused expansion puts its key back through the pipeline's poster, which the
        // harness records; `engine.swallowedKeyPoster` is only the tap's hold-surrender seam.
        func reinjectedKeys() -> [InjectionHarness.Event] {
            harness.log.filter { $0 == .key(35) }
        }

        // Case 1: Cancelled with focus restored -> swallowed key is reinjected.
        let cancelledRestored = expectation(description: "cancelled with focus restored")
        engine.onExpansionRefused = { reason in
            if reason == .conflictPickerCancelled {
                cancelledRestored.fulfill()
            }
        }
        engine.presentTriggerConflictPicker = { _, _, _, completion in
            completion(nil, true)
        }

        XCTAssertTrue(engine.tryBeginExpansion())
        let swallowed = SwallowedKey(didSwallow: true, unicode: "p", keyCode: 35, flags: [])
        engine.pipeline.oweSwallowedKey(swallowed)
        engine.performDeferredExpand(
            snippet: first,
            additionalCandidates: [second],
            typedTrigger: ";dup",
            triggerUTF16Length: 4,
            lastEventUTF16Count: 1,
            swallowed: swallowed,
            terminator: "",
            eraseCountOverride: nil,
            erasePlan: ErasePlan.forMatch(
                matchedTrigger: ";dup",
                terminator: "",
                swallowed: swallowed,
                caseInsensitive: true
            ),
            armedFocusPID: harness.frontmostPID
        )

        wait(for: [cancelledRestored], timeout: 3.0)
        XCTAssertEqual(reinjectedKeys().count, 1)
        XCTAssertEqual(engine.matchDropCounters.conflictPickerCancelled, 1)
        XCTAssertFalse(engine.isExpanding)

        // Case 2: Cancelled with target focus unavailable -> must NOT reinject swallowed key.
        harness.resetLog()
        let cancelledNoFocus = expectation(description: "cancelled without focus")
        engine.onExpansionRefused = { reason in
            if reason == .conflictPickerCancelled {
                cancelledNoFocus.fulfill()
            }
        }
        engine.presentTriggerConflictPicker = { _, _, _, completion in
            completion(nil, false)
        }

        XCTAssertTrue(engine.tryBeginExpansion())
        engine.pipeline.oweSwallowedKey(swallowed)
        engine.performDeferredExpand(
            snippet: first,
            additionalCandidates: [second],
            typedTrigger: ";dup",
            triggerUTF16Length: 4,
            lastEventUTF16Count: 1,
            swallowed: swallowed,
            terminator: "",
            eraseCountOverride: nil,
            erasePlan: ErasePlan.forMatch(
                matchedTrigger: ";dup",
                terminator: "",
                swallowed: swallowed,
                caseInsensitive: true
            ),
            armedFocusPID: harness.frontmostPID
        )

        wait(for: [cancelledNoFocus], timeout: 3.0)
        XCTAssertTrue(reinjectedKeys().isEmpty, "Must not reinject swallowed key when focus did not return")
        XCTAssertEqual(engine.matchDropCounters.conflictPickerCancelled, 2)
    }

    func testURLVerificationFilteringDownToOneSurvivorSkipsConflictPicker() throws {
        var githubSnippet = SnippetModel(title: "GitHub", triggerKeyword: ";gh", replacementText: "GH_ONLY")
        githubSnippet.includeURLs = ["github.com"]
        var gitlabSnippet = SnippetModel(title: "GitLab", triggerKeyword: ";gh", replacementText: "GL_ONLY")
        gitlabSnippet.includeURLs = ["gitlab.com"]

        let (harness, engine) = try makeDriver(
            snippets: [githubSnippet, gitlabSnippet],
            bundleID: "com.apple.Safari",
            browserURL: nil,
            windowTitle: "Pull Request"
        )
        // PR #520 resolves every browser over Accessibility; Apple Events must stay unused.
        engine.browserURLBridge = BrowserURLBridge(
            queryExecutor: { _ in
                XCTFail("Snippet-scoped URL lookup must not send Apple Events")
                return .noActiveTab
            },
            axURLResolver: { _, _ in .url("https://gitlab.com/org/repo") }
        )

        harness.page.values[harness.page.key(harness.field)] = ";g"
        harness.page.selections[harness.page.key(harness.field)] = NSRange(location: 2, length: 0)

        var pickerCalled = false
        let done = expectation(description: "sole URL survivor expanded directly")
        engine.presentTriggerConflictPicker = { _, _, _, completion in
            pickerCalled = true
            completion(nil, false)
        }
        engine.onExpansionSucceeded = { snippet in
            XCTAssertEqual(snippet.id, gitlabSnippet.id)
            done.fulfill()
        }

        let context = EventTapEngine.FrontmostContext(
            bundleID: "com.apple.Safari",
            processID: harness.frontmostPID,
            windowTitle: "Pull Request",
            browserURL: nil
        )
        XCTAssertTrue(engine.tryBeginExpansion())
        let swallowed = SwallowedKey(didSwallow: true, unicode: "h", keyCode: 4, flags: [])
        engine.pipeline.oweSwallowedKey(swallowed)
        engine.performDeferredExpand(
            snippet: githubSnippet,
            additionalCandidates: [gitlabSnippet],
            typedTrigger: ";gh",
            triggerUTF16Length: 3,
            lastEventUTF16Count: 1,
            swallowed: swallowed,
            terminator: "",
            eraseCountOverride: nil,
            erasePlan: ErasePlan.forMatch(
                matchedTrigger: ";gh",
                terminator: "",
                swallowed: swallowed,
                caseInsensitive: true
            ),
            armedFocusPID: harness.frontmostPID,
            pendingURLContext: context
        )

        wait(for: [done], timeout: 3.0)
        XCTAssertFalse(pickerCalled, "When URL verification leaves a single survivor, expand directly")
        XCTAssertEqual(harness.page.value(of: harness.field), "GL_ONLY")
    }

    func testDisablingConflictPickerPreferenceFallsBackToFirstMatchWins() throws {
        let first = SnippetModel(title: "First", triggerKeyword: ";dup", replacementText: "FIRST_WINS")
        let second = SnippetModel(title: "Second", triggerKeyword: ";dup", replacementText: "SECOND_LOSES")
        let (harness, engine) = try makeDriver(snippets: [first, second])
        engine.triggerConflictPickerEnabledProvider = { false }

        harness.page.values[harness.page.key(harness.field)] = ";du"
        harness.page.selections[harness.page.key(harness.field)] = NSRange(location: 3, length: 0)

        var pickerCalled = false
        let done = expectation(description: "first match expanded directly")
        engine.presentTriggerConflictPicker = { _, _, _, completion in
            pickerCalled = true
            completion(nil, false)
        }
        engine.onExpansionSucceeded = { snippet in
            XCTAssertEqual(snippet.id, first.id)
            done.fulfill()
        }

        XCTAssertTrue(engine.tryBeginExpansion())
        let swallowed = SwallowedKey(didSwallow: true, unicode: "p", keyCode: 35, flags: [])
        engine.pipeline.oweSwallowedKey(swallowed)
        engine.performDeferredExpand(
            snippet: first,
            additionalCandidates: [second],
            typedTrigger: ";dup",
            triggerUTF16Length: 4,
            lastEventUTF16Count: 1,
            swallowed: swallowed,
            terminator: "",
            eraseCountOverride: nil,
            erasePlan: ErasePlan.forMatch(
                matchedTrigger: ";dup",
                terminator: "",
                swallowed: swallowed,
                caseInsensitive: true
            ),
            armedFocusPID: harness.frontmostPID
        )

        wait(for: [done], timeout: 3.0)
        XCTAssertFalse(pickerCalled)
        XCTAssertEqual(harness.page.value(of: harness.field), "FIRST_WINS")
    }
}
