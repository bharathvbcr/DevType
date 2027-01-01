import XCTest
@testable import ExpanderEngine

/// Selection resolution for the explicit AI / palette paths.
///
/// Regression suite for: "select text, run Prompt Enhance, get *No text selected*". The old
/// reader was a chain of `guard … else { return nil }` over a single AX attribute, so five
/// unrelated causes produced one indistinguishable failure and three recoverable situations
/// produced no selection at all.
///
/// Everything here drives `SelectionReader.evaluate` — the pure policy — so each branch is
/// reachable without a window server, an AX grant, or a focused app.
final class SelectionGateTests: XCTestCase {

    // MARK: - Fixtures

    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func candidate(
        _ text: String?,
        own: Bool = false,
        bundleID: String? = nil
    ) -> SelectionReader.Candidate {
        SelectionReader.Candidate(text: text, isOwnProcess: own, bundleID: bundleID)
    }

    private func cached(
        _ text: String,
        bundleID: String = "com.apple.Safari",
        age: TimeInterval = 1
    ) -> SelectionMonitor.CachedSelection {
        SelectionMonitor.CachedSelection(
            text: text,
            bundleID: bundleID,
            changeToken: 1,
            timestamp: now.addingTimeInterval(-age)
        )
    }

    /// Default-happy environment; each test perturbs exactly one input.
    private func evaluate(
        axTrusted: Bool = true,
        secureInputActive: Bool = false,
        secureFieldFocused: Bool = false,
        frontmostBundleID: String? = "com.apple.Safari",
        frontmostIsOwnProcess: Bool = false,
        focusAvailable: Bool = true,
        candidates: [SelectionReader.Candidate] = [],
        cached: SelectionMonitor.CachedSelection? = nil,
        muted: Set<String> = [],
        weakAX: Set<String> = []
    ) -> SelectionReader.Outcome {
        SelectionReader.evaluate(
            axTrusted: axTrusted,
            secureInputActive: secureInputActive,
            secureFieldFocused: secureFieldFocused,
            frontmostBundleID: frontmostBundleID,
            frontmostIsOwnProcess: frontmostIsOwnProcess,
            focusAvailable: focusAvailable,
            candidates: candidates,
            cached: cached,
            now: now,
            isMuted: { $0.map { muted.contains($0) } ?? false },
            isWeakAX: { weakAX.contains($0) }
        )
    }

    // MARK: - Hard blocks report their own reason

    /// Every one of these used to surface as "Select text first, then open the AI palette",
    /// which is advice the user has already followed.
    func testHardBlocksAreDistinguishableFromAnEmptySelection() {
        let untrusted = evaluate(axTrusted: false, candidates: [candidate("hello")])
        XCTAssertEqual(untrusted.failure, .accessibilityUntrusted)

        let secure = evaluate(secureInputActive: true, candidates: [candidate("hello")])
        XCTAssertEqual(secure.failure, .secureInputActive)

        let muted = evaluate(candidates: [candidate("hello")], muted: ["com.apple.Safari"])
        XCTAssertEqual(muted.failure, .appMuted("com.apple.Safari"))

        let noFocus = evaluate(focusAvailable: false, candidates: [])
        XCTAssertEqual(noFocus.failure, .noFocusedElement)

        let empty = evaluate(candidates: [candidate(nil)])
        XCTAssertEqual(empty.failure, .emptySelection)

        let labels = Set(
            [untrusted, secure, muted, noFocus, empty].compactMap { $0.failure?.diagnosticLabel }
        )
        XCTAssertEqual(labels.count, 5, "Each cause needs its own diagnostic label.")
    }

    /// AX-untrusted outranks Secure Input outranks mute. Reporting "app is muted" for a revoked
    /// Accessibility grant sends the user to fix the wrong thing.
    func testHardBlockPrecedenceIsStable() {
        let all = evaluate(
            axTrusted: false,
            secureInputActive: true,
            muted: ["com.apple.Safari"]
        )
        XCTAssertEqual(all.failure, .accessibilityUntrusted)

        let secureAndMuted = evaluate(secureInputActive: true, muted: ["com.apple.Safari"])
        XCTAssertEqual(secureAndMuted.failure, .secureInputActive)
    }

    /// Focusing an `AXSecureTextField` without Secure Event Input must still fail closed with
    /// `.secureInputActive`, blocking live text, cache fallback, and clipboard fallback.
    func testSecureFieldFocusedBlocksLiveCacheAndClipboardFallback() {
        let outcome = evaluate(
            secureFieldFocused: true,
            candidates: [candidate("hunter2")],
            cached: cached("previous selection")
        )
        XCTAssertEqual(outcome.failure, .secureInputActive)
        XCTAssertFalse(
            SelectionReader.shouldAttemptClipboardFallback(
                failure: .secureInputActive,
                frontmostIsOwnProcess: false,
                canPostEvents: true,
                secureInputActive: false,
                sourceAppStillFrontmost: true
            )
        )
    }

    /// `secureFieldFocused` shares hard-block precedence with `secureInputActive`: AX-untrusted
    /// still outranks it, and it still outranks a muted frontmost app.
    func testSecureFieldFocusedPrecedenceMatchesSecureInput() {
        let untrusted = evaluate(
            axTrusted: false,
            secureFieldFocused: true,
            muted: ["com.apple.Safari"]
        )
        XCTAssertEqual(untrusted.failure, .accessibilityUntrusted)

        let secureAndMuted = evaluate(
            secureFieldFocused: true,
            muted: ["com.apple.Safari"]
        )
        XCTAssertEqual(secureAndMuted.failure, .secureInputActive)
    }

    /// The mute list is about *other* apps. A DevType-frontmost read must not be blocked by
    /// DevType appearing on it, or the cache fallback below would be unreachable.
    func testOwnProcessFrontmostIgnoresTheMuteList() {
        let outcome = evaluate(
            frontmostBundleID: "com.devtype.app",
            frontmostIsOwnProcess: true,
            candidates: [candidate("in our own editor", own: true)],
            muted: ["com.devtype.app"]
        )
        XCTAssertEqual(outcome.result?.text, "in our own editor")
    }

    /// An unknown/empty bundle ID must not accidentally match a muted entry.
    /// The gate asks the store about blank IDs, so this runs against the real denylist rules.
    func testEmptyFrontmostBundleIDIsNotTreatedAsMuted() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("DevTypeSelectionGate-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = AppMuteStore(fileURL: dir.appendingPathComponent("muted-apps.json"))
        store.setMode(.denylist)
        store.addListed("")
        store.addListed("com.example.muted")

        func outcome(frontmost: String) -> SelectionReader.Outcome {
            SelectionReader.evaluate(
                axTrusted: true,
                secureInputActive: false,
                frontmostBundleID: frontmost,
                frontmostIsOwnProcess: false,
                focusAvailable: true,
                candidates: [candidate("text")],
                cached: nil,
                now: now,
                isMuted: { store.isMuted($0) },
                isWeakAX: { _ in false }
            )
        }
        XCTAssertEqual(outcome(frontmost: "").result?.text, "text")
        XCTAssertEqual(outcome(frontmost: "com.example.muted").failure, .appMuted("com.example.muted"))
    }

    // MARK: - Blank selections are not selections

    /// A stray drag selects one space; a selected Mail attachment reports `U+FFFC`; Electron
    /// editors hand back zero-width joiners. All three used to pass the gate and fail several
    /// seconds later inside the model as `emptyInput` or a guardrail refusal.
    func testBlankLookingSelectionsAreRejected() {
        let blanks = [
            "", " ", "   ", "\t", "\n", "\r\n", "\u{00A0}", "\u{200B}", "\u{200C}",
            "\u{200D}", "\u{2060}", "\u{FEFF}", "\u{FFFC}", "\u{FFFD}", "\u{0000}",
            " \n\t\u{200B} ",
        ]
        for blank in blanks {
            XCTAssertTrue(
                SelectionReader.isBlankSelection(blank),
                "\(blank.debugDescription) must count as no selection"
            )
            XCTAssertEqual(
                evaluate(candidates: [candidate(blank)]).failure,
                .emptySelection,
                "\(blank.debugDescription) must not reach the model"
            )
        }
        XCTAssertTrue(SelectionReader.isBlankSelection(nil))
    }

    /// Blankness gates the decision; it must never edit the user's text. Trimming here would
    /// desynchronise the replacement from the range the app actually has selected.
    func testNonBlankSelectionIsReturnedByteForByte() {
        let text = "  hello \u{200B} world\n"
        XCTAssertFalse(SelectionReader.isBlankSelection(text))
        XCTAssertEqual(evaluate(candidates: [candidate(text)]).result?.text, text)
    }

    /// Emoji, RTL, and a lone combining mark are content, not whitespace.
    func testNonLatinAndSymbolSelectionsSurvive() {
        for text in ["🙂", "مرحبا", "\u{0301}", "…", "0"] {
            XCTAssertEqual(
                evaluate(candidates: [candidate(text)]).result?.text,
                text,
                "\(text.debugDescription) is a real selection"
            )
        }
    }

    // MARK: - Probe ladder

    /// The AX probes disagree constantly: the system-wide probe resolves a browser window while
    /// the app-scoped probe resolves the web area inside it, and only one of them reports the
    /// selection. Trying only the first answer is how a real selection reads as none.
    func testLaterProbeWinsWhenTheFirstOneReportsNothing() {
        let outcome = evaluate(
            candidates: [candidate(nil), candidate("   "), candidate("from the third probe")]
        )
        XCTAssertEqual(outcome.result?.text, "from the third probe")
        XCTAssertEqual(outcome.result?.source, .live)
    }

    /// The mute list is per app, not per *frontmost* app. Mid-switch the system-wide probe can
    /// still resolve into the app the user just left, and reading that app's text would walk
    /// straight around a mute the user set precisely to keep DevType out of it.
    func testMutedAppIsNotReadThroughANonFrontmostProbe() {
        let outcome = evaluate(
            frontmostBundleID: "com.apple.TextEdit",
            candidates: [
                candidate("secret from the password manager", bundleID: "com.1password.1password"),
                candidate("the actual selection", bundleID: "com.apple.TextEdit"),
            ],
            muted: ["com.1password.1password"]
        )
        XCTAssertEqual(outcome.result?.text, "the actual selection")
        XCTAssertEqual(outcome.result?.bundleID, "com.apple.TextEdit")
    }

    /// Mid-switch the system-wide probe comes first and can still answer for the app being left.
    func testFrontmostAppsSelectionWinsOverThePreviousApps() {
        let outcome = evaluate(
            frontmostBundleID: "com.apple.TextEdit",
            candidates: [
                candidate("left behind in Safari", bundleID: "com.apple.Safari"),
                candidate("the actual selection", bundleID: "com.apple.TextEdit")
            ]
        )
        XCTAssertEqual(outcome.result?.text, "the actual selection")
        XCTAssertEqual(outcome.result?.bundleID, "com.apple.TextEdit")
    }

    /// With every candidate muted there is no usable selection at all.
    func testAllCandidatesMutedYieldsNoSelection() {
        let outcome = evaluate(
            frontmostBundleID: "com.apple.TextEdit",
            candidates: [candidate("text", bundleID: "com.1password.1password")],
            muted: ["com.1password.1password"]
        )
        XCTAssertEqual(outcome.failure, .emptySelection)
    }

    /// The result is attributed to the app that owned the element, not to whatever happened to
    /// be frontmost — that attribution drives the weak-AX verdict and the diagnostic line.
    func testResultIsAttributedToTheOwningApp() {
        let outcome = evaluate(
            frontmostBundleID: "com.apple.TextEdit",
            candidates: [candidate("text", bundleID: "com.google.Chrome")],
            weakAX: ["com.google.Chrome"]
        )
        XCTAssertEqual(outcome.result?.bundleID, "com.google.Chrome")
        XCTAssertEqual(outcome.result?.isWeakAX, true)
    }

    func testWeakAXVerdictRidesAlongWithTheLiveResult() {
        let outcome = evaluate(
            frontmostBundleID: "com.google.Chrome",
            candidates: [candidate("selected")],
            weakAX: ["com.google.Chrome"]
        )
        XCTAssertEqual(outcome.result?.isWeakAX, true)
        XCTAssertEqual(outcome.result?.bundleID, "com.google.Chrome")
    }

    // MARK: - Cache fallback (the DevType-is-frontmost case)

    /// The bug this fallback exists for: pressing the AI hotkey while a DevType panel or alert is
    /// already frontmost. The live probe then resolves to *our* search field, and without the
    /// cache the command reports "no selection" while the user's text sits selected behind it.
    func testCacheRecoversTheSelectionWhenOnlyOurOwnFieldIsFocused() {
        let outcome = evaluate(
            frontmostBundleID: "com.devtype.app",
            frontmostIsOwnProcess: true,
            candidates: [candidate("palette query", own: true)],
            cached: cached("the user's real paragraph")
        )
        XCTAssertEqual(outcome.result?.text, "the user's real paragraph")
        XCTAssertEqual(outcome.result?.source, .cached)
        XCTAssertEqual(outcome.result?.bundleID, "com.apple.Safari")
    }

    /// With no cache to fall back on, our own field is better than refusing — a user editing a
    /// snippet in DevType's own window still gets a transform.
    func testOwnProcessTextIsUsedOnlyAsALastResort() {
        let outcome = evaluate(
            frontmostBundleID: "com.devtype.app",
            frontmostIsOwnProcess: true,
            candidates: [candidate("snippet body", own: true)]
        )
        XCTAssertEqual(outcome.result?.text, "snippet body")
        XCTAssertEqual(outcome.result?.source, .live)
    }

    /// A live foreign selection always beats the cache; the cache may be up to a TTL old.
    func testLiveForeignSelectionOutranksTheCache() {
        let outcome = evaluate(
            candidates: [candidate("live text")],
            cached: cached("stale but fresh-enough text")
        )
        XCTAssertEqual(outcome.result?.text, "live text")
        XCTAssertEqual(outcome.result?.source, .live)
    }

    /// Cross-app leakage is the failure mode that matters here: transforming Safari's selection
    /// and pasting the result into Mail.
    func testCacheFromADifferentAppIsRefusedWhileThatOtherAppIsFrontmost() {
        let outcome = evaluate(
            frontmostBundleID: "com.apple.mail",
            candidates: [candidate(nil)],
            cached: cached("Safari text", bundleID: "com.apple.Safari")
        )
        XCTAssertEqual(outcome.failure, .emptySelection)
    }

    /// The cache deliberately survives an empty refresh, so it can hold text the user has since
    /// deselected. The app answering "nothing selected" live settles it.
    func testLiveEmptyAnswerFromTheCachedAppOutranksTheCache() {
        for owner in ["com.apple.Safari", nil] as [String?] {
            let outcome = evaluate(
                candidates: [candidate("", bundleID: owner)],
                cached: cached("deselected paragraph")
            )
            XCTAssertEqual(outcome.failure, .emptySelection)
        }
        let unknownFrontmost = evaluate(
            frontmostBundleID: nil,
            candidates: [candidate(nil, bundleID: "com.apple.Safari")],
            cached: cached("deselected paragraph")
        )
        XCTAssertEqual(unknownFrontmost.failure, .emptySelection)
    }

    /// Only an answer about that app counts: an element with no selection attributes (or one whose
    /// read timed out) and an element left over from another app both say nothing.
    func testAnInconclusiveLiveReadStillFallsBackToTheCache() {
        let inconclusive = [
            SelectionReader.Candidate(
                text: nil,
                isOwnProcess: false,
                bundleID: "com.apple.Safari",
                supportsSelectionAttributes: false
            ),
            // The range answered, but fetching its text timed out.
            SelectionReader.Candidate(
                text: nil,
                isOwnProcess: false,
                bundleID: "com.apple.Safari",
                readWasIncomplete: true
            ),
            candidate(nil, bundleID: "com.apple.mail"),
            candidate(nil, own: true)
        ]
        for candidate in inconclusive {
            let outcome = evaluate(candidates: [candidate], cached: cached("still selected"))
            XCTAssertEqual(outcome.result?.text, "still selected")
            XCTAssertEqual(outcome.result?.source, .cached)
        }
    }

    /// …but when *we* are frontmost, a different bundle is exactly what the cache should hold.
    func testCacheFromADifferentAppIsAcceptedWhileDevTypeIsFrontmost() {
        let outcome = evaluate(
            frontmostBundleID: "com.devtype.app",
            frontmostIsOwnProcess: true,
            candidates: [],
            cached: cached("Safari text", bundleID: "com.apple.Safari")
        )
        XCTAssertEqual(outcome.result?.text, "Safari text")
    }

    func testStaleCacheIsNotUsed() {
        let ownFocusAge = SelectionReader.cacheMaxAge(frontmostIsOwnProcess: true)
        let outcome = evaluate(
            frontmostIsOwnProcess: true,
            candidates: [],
            cached: cached("old", age: ownFocusAge + 0.5)
        )
        XCTAssertNil(outcome.result)

        let justInside = evaluate(
            frontmostIsOwnProcess: true,
            candidates: [],
            cached: cached("recent", age: ownFocusAge - 0.5)
        )
        XCTAssertEqual(justInside.result?.text, "recent")
    }

    /// The age limit is two-tiered, and the split is load-bearing in both directions.
    ///
    /// Six seconds while the user's own app is frontmost: the selection can change at any
    /// keystroke there. Longer once *we* are frontmost: nothing the user does inside our panel can
    /// change the selection behind it, and activating any other app clears the entry outright
    /// rather than ageing it — so holding both to six seconds is what made "select text, open the
    /// palette, read the options, choose one" fail with `noFocus`.
    func testCacheAgeLimitIsLongerOnlyWhileWeOwnTheFocus() {
        let foreign = SelectionReader.cacheMaxAge(frontmostIsOwnProcess: false)
        let own = SelectionReader.cacheMaxAge(frontmostIsOwnProcess: true)

        XCTAssertEqual(foreign, SelectionMonitor.defaultTTL, "The typed path's budget must not move.")
        XCTAssertGreaterThan(own, foreign)
        XCTAssertLessThanOrEqual(
            own, 300,
            "Bounded on purpose: a panel left open all afternoon must not transform this "
                + "morning's paragraph."
        )

        // The longer tier is not a licence for the ordinary path: the user's app frontmost with a
        // cache entry older than the typed-path TTL still refuses.
        XCTAssertNil(
            evaluate(
                frontmostBundleID: "com.apple.Safari",
                candidates: [],
                cached: cached("old", bundleID: "com.apple.Safari", age: foreign + 0.5)
            ).result
        )
        // An explicit `cacheMaxAge` from a caller still wins over the policy.
        XCTAssertNil(
            SelectionReader.evaluate(
                axTrusted: true,
                secureInputActive: false,
                frontmostBundleID: "com.devtype.app",
                frontmostIsOwnProcess: true,
                focusAvailable: false,
                candidates: [],
                cached: cached("recent", age: 2),
                cacheMaxAge: 1,
                now: now,
                isMuted: { _ in false },
                isWeakAX: { _ in false }
            ).result
        )
    }

    /// A clock that jumps backwards (NTP correction, sleep/wake) must not turn a cache entry
    /// into a permanently-fresh one with a negative age.
    func testCacheTimestampedInTheFutureIsStillBounded() {
        let future = SelectionMonitor.CachedSelection(
            text: "from the future",
            bundleID: "com.apple.Safari",
            changeToken: 1,
            timestamp: now.addingTimeInterval(3600)
        )
        let outcome = evaluate(candidates: [], cached: future)
        // A negative age cannot establish freshness. Same-app attribution does not make
        // a selection valid for the hour until the wall clock catches up.
        XCTAssertNil(outcome.result)
    }

    func testMutedOrBlankCacheEntriesAreIgnored() {
        let mutedCache = evaluate(
            frontmostIsOwnProcess: true,
            candidates: [],
            cached: cached("text", bundleID: "com.apple.Safari"),
            muted: ["com.apple.Safari"]
        )
        XCTAssertNil(mutedCache.result)

        let blankCache = evaluate(
            frontmostIsOwnProcess: true,
            candidates: [],
            cached: cached(" \u{200B} ")
        )
        XCTAssertNil(blankCache.result)
    }

    /// An unknown frontmost bundle should not veto a fresh cache — that combination happens
    /// while the window server is mid-switch, and refusing there is a pure false negative.
    func testUnknownFrontmostBundleAcceptsTheCache() {
        let outcome = evaluate(
            frontmostBundleID: nil,
            candidates: [],
            cached: cached("text")
        )
        XCTAssertEqual(outcome.result?.text, "text")
    }

    // MARK: - Failure classification

    /// `noFocusedElement` means the probes resolved nothing at all. If an element *was* found and
    /// simply had no selection, that is `emptySelection` — different cause, different advice.
    func testNoFocusIsOnlyReportedWhenNoProbeAnswered() {
        XCTAssertEqual(evaluate(focusAvailable: false, candidates: []).failure, .noFocusedElement)
        XCTAssertEqual(
            evaluate(focusAvailable: true, candidates: [candidate(nil)]).failure,
            .emptySelection
        )
        XCTAssertEqual(
            evaluate(focusAvailable: false, candidates: [candidate(nil)]).failure,
            .emptySelection
        )
    }

    func testUnsupportedSelectionAttributesIsDistinguishableFromEmptySelection() {
        let unsupported = SelectionReader.Candidate(
            text: nil,
            isOwnProcess: false,
            bundleID: "com.jetbrains.intellij",
            supportsSelectionAttributes: false
        )
        let supportedEmpty = SelectionReader.Candidate(
            text: "",
            isOwnProcess: false,
            bundleID: "com.microsoft.VSCode",
            supportsSelectionAttributes: true
        )

        let unsupportedOutcome = evaluate(
            frontmostBundleID: "com.jetbrains.intellij",
            focusAvailable: true,
            candidates: [unsupported]
        )
        XCTAssertEqual(unsupportedOutcome.failure, .selectionAttributeUnsupported)
        XCTAssertEqual(SelectionReader.describe(unsupportedOutcome), "selectionUnsupported")

        let vsCodeOutcome = evaluate(
            frontmostBundleID: "com.microsoft.VSCode",
            focusAvailable: true,
            candidates: [supportedEmpty]
        )
        XCTAssertEqual(vsCodeOutcome.failure, .emptySelection)

        let mixedOutcome = evaluate(
            frontmostBundleID: "com.microsoft.VSCode",
            focusAvailable: true,
            candidates: [unsupported, supportedEmpty]
        )
        XCTAssertEqual(mixedOutcome.failure, .emptySelection)

        let ownFrontmostOutcome = evaluate(
            frontmostBundleID: "com.devtype.app",
            frontmostIsOwnProcess: true,
            focusAvailable: true,
            candidates: [unsupported]
        )
        XCTAssertEqual(ownFrontmostOutcome.failure, .noSourceSelection)
    }

    func testOutcomeAccessorsAreMutuallyExclusive() {
        let success = evaluate(candidates: [candidate("x")])
        XCTAssertNotNil(success.result)
        XCTAssertNil(success.failure)

        let failure = evaluate(candidates: [])
        XCTAssertNil(failure.result)
        XCTAssertNotNil(failure.failure)
    }

    func testDescribeProducesStableLabels() {
        XCTAssertEqual(SelectionReader.describe(evaluate(candidates: [candidate("x")])), "live")
        XCTAssertEqual(
            SelectionReader.describe(
                evaluate(frontmostIsOwnProcess: true, candidates: [], cached: cached("x"))
            ),
            "cached"
        )
        XCTAssertEqual(SelectionReader.describe(evaluate(axTrusted: false)), "axUntrusted")
        XCTAssertEqual(SelectionReader.describe(evaluate(secureInputActive: true)), "secureInput")
        XCTAssertEqual(
            SelectionReader.describe(evaluate(candidates: [candidate("x")], muted: ["com.apple.Safari"])),
            "appMuted"
        )
    }

    // MARK: - Messages

    /// Each failure must resolve to a real, distinct, non-key string in every shipped language.
    /// A missing key falls back to the key itself, which would put `ai.selection.fail.noFocus`
    /// in front of the user.
    func testEveryFailureHasARealLocalizedMessageInEveryLanguage() {
        let failures: [SelectionReader.Failure] = [
            .accessibilityUntrusted,
            .secureInputActive,
            .concealedSelection,
            .appMuted("com.apple.Safari"),
            .noFocusedElement,
            .selectionAttributeUnsupported,
            .noSourceSelection,
            .emptySelection,
            .selectionTooLarge(999_999)
        ]
        for language in AppLanguage.concreteCases {
            let table = LocalizationManager.stringTable(for: language)
            var messages: Set<String> = []
            for failure in failures {
                XCTAssertNotNil(
                    table[failure.messageKey],
                    "\(language.rawValue) is missing \(failure.messageKey)"
                )
                XCTAssertNotNil(
                    table[failure.titleKey],
                    "\(language.rawValue) is missing \(failure.titleKey)"
                )
                messages.insert(table[failure.messageKey] ?? "")
            }
            XCTAssertEqual(
                messages.count, failures.count,
                "\(language.rawValue) reuses one message for several causes — the whole point "
                    + "of the typed failure is that the user is told which one happened."
            )
        }
    }

    /// The muted message is the only one that takes an argument. A table whose translation drops
    /// `%@` silently swallows the app name.
    func testMutedMessageInterpolatesTheApp() {
        for language in AppLanguage.concreteCases {
            let format = LocalizationManager.stringTable(for: language)["ai.selection.fail.muted"]
            XCTAssertEqual(
                format?.components(separatedBy: "%@").count, 2,
                "\(language.rawValue) must name the muted app exactly once"
            )
        }
        let rendered = String(
            format: LocalizationManager.stringTable(for: .en)["ai.selection.fail.muted"] ?? "",
            "com.apple.Safari"
        )
        XCTAssertTrue(rendered.contains("com.apple.Safari"))

        for emptyBundle in ["", "   "] {
            let message = SelectionReader.Failure.appMuted(emptyBundle).message(loc: .shared)
            XCTAssertTrue(message.contains("this app"))
            XCTAssertFalse(message.contains("in ."))
        }
    }

    func testBundlelessFrontmostAndCandidateRespectOptionalIsMuted() {
        let allowlistMute: (String?) -> Bool = { bundleID in
            let trimmed = bundleID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return trimmed != "com.apple.Safari"
        }

        for frontmost in [nil, "", "   "] as [String?] {
            let outcome = SelectionReader.evaluate(
                axTrusted: true,
                secureInputActive: false,
                frontmostBundleID: frontmost,
                frontmostIsOwnProcess: false,
                focusAvailable: true,
                candidates: [candidate("selected text", bundleID: nil)],
                cached: nil,
                now: now,
                isMuted: allowlistMute,
                isWeakAX: { _ in false }
            )
            XCTAssertEqual(outcome.failure, .appMuted(frontmost ?? ""))
        }

        // DevType's own process is exempt from frontmost muting even if bundleID is nil.
        let ownFrontmost = SelectionReader.evaluate(
            axTrusted: true,
            secureInputActive: false,
            frontmostBundleID: nil,
            frontmostIsOwnProcess: true,
            focusAvailable: true,
            candidates: [candidate("own text", own: true, bundleID: nil)],
            cached: nil,
            now: now,
            isMuted: allowlistMute,
            isWeakAX: { _ in false }
        )
        XCTAssertEqual(ownFrontmost.result?.text, "own text")

        // A bundleless live candidate is filtered out when isMuted(nil) is true, allowing a later allowed candidate.
        let filtered = SelectionReader.evaluate(
            axTrusted: true,
            secureInputActive: false,
            frontmostBundleID: "com.apple.Safari",
            frontmostIsOwnProcess: false,
            focusAvailable: true,
            candidates: [
                candidate("from bundleless helper", bundleID: nil),
                candidate("from safari", bundleID: "com.apple.Safari")
            ],
            cached: nil,
            now: now,
            isMuted: allowlistMute,
            isWeakAX: { _ in false }
        )
        XCTAssertEqual(filtered.result?.text, "from safari")
        XCTAssertEqual(filtered.result?.bundleID, "com.apple.Safari")
    }

    // MARK: - Monitor accessor

    /// `rawCachedSelection` is what the explicit paths read. It must not apply the typed-path
    /// weak-AX rejection (a hotkey types nothing into the selection, so it cannot go stale that
    /// way) and must not consume the entry.
    func testRawCachedSelectionIsUnfilteredAndNonDestructive() {
        let defaults = UserDefaults(suiteName: "devtype.tests.selection.raw")!
        defaults.removePersistentDomain(forName: "devtype.tests.selection.raw")
        defaults.set(true, forKey: SelectionMonitor.featureEnabledDefaultsKey)
        let monitor = SelectionMonitor(defaults: defaults, environment: .fixed())

        let seed = SelectionMonitor.CachedSelection(
            text: "chrome text",
            bundleID: "com.google.Chrome",
            changeToken: 7,
            timestamp: Date()
        )
        monitor.seedCacheForTesting(seed)

        XCTAssertEqual(monitor.rawCachedSelection(), seed)
        XCTAssertEqual(monitor.rawCachedSelection(), seed, "Reading must not consume the entry.")
        XCTAssertNil(
            monitor.cachedSelection(rejectWeakAX: true),
            "The typed path still rejects weak-AX apps; only the explicit path bypasses it."
        )

        monitor.clearCache()
        XCTAssertNil(monitor.rawCachedSelection())
        defaults.removePersistentDomain(forName: "devtype.tests.selection.raw")
    }

    // MARK: - Chromium / Electron accessibility tree

    /// Regression for the field report this whole path exists for:
    /// `outcome=noFocus app=com.anthropic.claudefordesktop axCandidates=0`.
    ///
    /// Zero candidates is not an empty selection. Chromium keeps its accessibility tree off
    /// until a client asks, so every focus probe answered nothing while the user's text sat
    /// selected. The gate must call that `noFocusedElement`, never `emptySelection` — the two
    /// send the user to opposite places.
    func testNoCandidatesIsReportedAsNoFocusNotAsAnEmptySelection() {
        let outcome = SelectionReader.evaluate(
            axTrusted: true,
            secureInputActive: false,
            frontmostBundleID: "com.anthropic.claudefordesktop",
            frontmostIsOwnProcess: false,
            focusAvailable: false,
            candidates: [],
            cached: nil,
            isMuted: { _ in false },
            isWeakAX: { _ in true }
        )
        XCTAssertEqual(outcome.failure, .noFocusedElement)
        XCTAssertEqual(SelectionReader.describe(outcome), "noFocus")
    }

    /// Once the tree is switched on the probes resolve an element, and a weak-AX verdict must
    /// not then veto the read — every Electron app is weak-AX, and the hotkey path types
    /// nothing into the selection, so the staleness reason for that rejection does not apply.
    func testWeakAXElectronSelectionIsStillUsable() {
        let outcome = SelectionReader.evaluate(
            axTrusted: true,
            secureInputActive: false,
            frontmostBundleID: "com.anthropic.claudefordesktop",
            frontmostIsOwnProcess: false,
            focusAvailable: true,
            candidates: [
                .init(text: "improve this prompt", isOwnProcess: false, bundleID: "com.anthropic.claudefordesktop")
            ],
            cached: nil,
            isMuted: { _ in false },
            isWeakAX: { _ in true }
        )
        XCTAssertEqual(outcome.result?.text, "improve this prompt")
        XCTAssertEqual(outcome.result?.isWeakAX, true, "The verdict rides along; it does not veto.")
    }

    func testManualAccessibilityIsAttemptedOncePerProcess() {
        XCTAssertTrue(
            AXContextChecker.shouldActivateManualAccessibility(pid: 4242, alreadyActivated: [])
        )
        XCTAssertFalse(
            AXContextChecker.shouldActivateManualAccessibility(pid: 4242, alreadyActivated: [4242]),
            "Re-poking a live pid is an AX round-trip the user waits on for an answer that "
                + "cannot change once the tree is up."
        )
        XCTAssertTrue(
            AXContextChecker.shouldActivateManualAccessibility(pid: 99, alreadyActivated: [4242]),
            "The memo is per pid, not global — a second Electron app must still be woken."
        )
        XCTAssertFalse(
            AXContextChecker.shouldActivateManualAccessibility(pid: 0, alreadyActivated: []),
            "pid 0 is not a real target."
        )
        XCTAssertFalse(
            AXContextChecker.shouldActivateManualAccessibility(pid: -1, alreadyActivated: [])
        )
    }

    /// The memo must stop the *AX write* repeating, without ever being read as "the tree is
    /// unavailable". `SelectionHardeningTests` covers the state machine; this holds the line
    /// that a second call never re-reports `activatedNow`.
    func testActivateManualAccessibilityMemoizesAcrossCalls() {
        let checker = AXContextChecker()
        checker.resetManualAccessibilityMemoForTesting()
        let pid = ProcessInfo.processInfo.processIdentifier

        // The first call may or may not succeed (we are not a Chromium app); what must hold is
        // that the second call never claims to have flipped the switch again.
        _ = checker.activateManualAccessibility(pid: pid)
        XCTAssertFalse(
            checker.activateManualAccessibility(pid: pid),
            "Second activation for the same pid must not re-report activatedNow."
        )
        XCTAssertNotEqual(checker.ensureManualAccessibility(pid: pid), .activatedNow)

        checker.resetManualAccessibilityMemoForTesting()
        _ = checker.activateManualAccessibility(pid: pid)
        XCTAssertFalse(checker.activateManualAccessibility(pid: pid))
    }

    /// VoiceOver's `AXEnhancedUserInterface` is the attribute we must *not* set: AppKit apps
    /// react to it by rearranging and resizing their windows.
    func testManualAccessibilityUsesTheNonInvasiveAttribute() {
        XCTAssertEqual(AXContextChecker.manualAccessibilityAttribute, "AXManualAccessibility")
        XCTAssertGreaterThan(AXContextChecker.manualAccessibilitySettleSeconds, 0)
        XCTAssertLessThanOrEqual(
            AXContextChecker.manualAccessibilitySettleSeconds, 0.5,
            "This wait is on an explicit gesture; beyond half a second it reads as a hang."
        )
        XCTAssertLessThan(
            AXContextChecker.manualAccessibilityPollSeconds,
            AXContextChecker.manualAccessibilitySettleSeconds
        )
    }

    /// The probe summary is the only thing in a bug report that can tell "tree never switched
    /// on" apart from "app is timing out", so it must survive into the diagnostic line.
    func testProbeSummaryReachesTheDiagnosticReport() {
        let store = AIDiagnosticsStore()
        store.recordSelectionRead(
            outcome: "noFocus",
            bundleID: "com.anthropic.claudefordesktop",
            candidateCount: 0,
            characters: 0,
            probeSummary: "systemWide:noValue appScoped:noValue chain:noValue"
        )
        let iso = ISO8601DateFormatter()
        let lines = AIDiagnosticsStore.selectionReadLines(store.recentSelectionReads(), iso: iso)
        XCTAssertTrue(
            lines.contains { $0.contains("systemWide:noValue appScoped:noValue chain:noValue") },
            "Per-probe AX status must appear in the report; got \(lines)"
        )
    }

    /// An empty summary must not print an empty labelled line.
    func testProbeSummaryLineIsOmittedWhenAbsent() {
        let store = AIDiagnosticsStore()
        store.recordSelectionRead(
            outcome: "live", bundleID: "com.apple.Safari", candidateCount: 1, characters: 12
        )
        let lines = AIDiagnosticsStore.selectionReadLines(
            store.recentSelectionReads(), iso: ISO8601DateFormatter()
        )
        XCTAssertFalse(lines.contains { $0.hasPrefix("Last selection AX probes:") })
    }

    /// `sourcePID` must flow unchanged from live AX candidates, widened AX candidates, cached
    /// selections, and clipboard captures into `SelectionReader.Result` and `SelectionReplacement`.
    func testEvaluateAndClipboardCapturePropagateSourcePIDIntoResultAndReplacement() {
        let liveOutcome = SelectionReader.evaluate(
            axTrusted: true,
            secureInputActive: false,
            frontmostBundleID: "com.apple.Safari",
            frontmostPID: 2_000,
            frontmostIsOwnProcess: false,
            focusAvailable: true,
            candidates: [
                .init(
                    text: "live text",
                    isOwnProcess: false,
                    bundleID: "com.apple.Safari",
                    sourcePID: 1_234,
                    via: .selectedText
                )
            ],
            cached: nil,
            isMuted: { _ in false },
            isWeakAX: { _ in false }
        )
        XCTAssertEqual(liveOutcome.result?.sourcePID, 1_234)
        XCTAssertEqual(liveOutcome.result?.replacement?.sourcePID, 1_234)

        let widenedOutcome = SelectionReader.evaluate(
            axTrusted: true,
            secureInputActive: false,
            frontmostBundleID: "com.microsoft.VSCode",
            frontmostPID: 2_222,
            frontmostIsOwnProcess: false,
            focusAvailable: true,
            candidates: [
                .init(
                    text: "widened text",
                    isOwnProcess: false,
                    bundleID: "com.microsoft.VSCode",
                    sourcePID: 2_222,
                    via: .ancestor(2)
                )
            ],
            cached: nil,
            isMuted: { _ in false },
            isWeakAX: { _ in true }
        )
        XCTAssertEqual(widenedOutcome.result?.sourcePID, 2_222)
        XCTAssertEqual(widenedOutcome.result?.replacement?.sourcePID, 2_222)
        XCTAssertEqual(widenedOutcome.result?.replacement?.requiresEvidence, false)

        let cachedOutcome = SelectionReader.evaluate(
            axTrusted: true,
            secureInputActive: false,
            frontmostBundleID: "com.devtype.app",
            frontmostPID: 9_000,
            frontmostIsOwnProcess: true,
            focusAvailable: false,
            candidates: [],
            cached: SelectionMonitor.CachedSelection(
                text: "cached text",
                bundleID: "com.apple.TextEdit",
                changeToken: 1,
                timestamp: Date(),
                sourcePID: 3_333
            ),
            isMuted: { _ in false },
            isWeakAX: { _ in false }
        )
        XCTAssertEqual(cachedOutcome.result?.sourcePID, 3_333)
        XCTAssertEqual(cachedOutcome.result?.replacement?.sourcePID, 3_333)

        let clipboardOutcome = SelectionReader.outcomeForClipboardCapture(
            text: "copied text",
            bundleID: "com.example.App",
            sourcePID: 4_444
        )
        XCTAssertEqual(clipboardOutcome?.result?.sourcePID, 4_444)
        XCTAssertEqual(clipboardOutcome?.result?.replacement?.sourcePID, 4_444)
        XCTAssertEqual(clipboardOutcome?.result?.replacement?.requiresEvidence, false)
    }
}
