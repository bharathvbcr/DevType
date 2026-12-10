import XCTest
@testable import ExpanderEngine

final class CommandPaletteMatchingTests: XCTestCase {

    func testZeroCommandLimitCannotBeBypassedByPrefixesOrRoutedAnswers() {
        for query in [">", ">date", "synthetic secret query"] {
            for limit in [0, -1] {
                let rows = CommandPaletteCatalog.buildRows(
                    query: query, groups: [], commandLimit: limit,
                    routedResult: .init(query: query, text: "Synthetic answer")
                )
                XCTAssertTrue(rows.isEmpty, "Secret-only search must not offer commands: \(query)")
            }
        }
    }

    private let posix = Locale(identifier: "en_US_POSIX")
    private let utc = TimeZone(secondsFromGMT: 0)!

    /// Fixed noon UTC on 2024-06-15 so date+1 / yesterday assertions stay stable.
    private var base: Date {
        var components = DateComponents()
        components.year = 2024
        components.month = 6
        components.day = 15
        components.hour = 12
        return Calendar(identifier: .gregorian).date(from: components)!
    }

    private var savedLanguage: String?

    override func setUp() {
        super.setUp()
        savedLanguage = UserDefaults.standard.string(forKey: LocalizationManager.deviceKey)
        UserDefaults.standard.set(AppLanguage.en.rawValue, forKey: LocalizationManager.deviceKey)
        LocalizationManager.shared.language = .en
    }

    override func tearDown() {
        if let savedLanguage {
            UserDefaults.standard.set(savedLanguage, forKey: LocalizationManager.deviceKey)
        } else {
            UserDefaults.standard.removeObject(forKey: LocalizationManager.deviceKey)
        }
        super.tearDown()
    }

    // MARK: - Relative date parsing

    func testParseDatePlusOne() {
        let parsed = CommandPaletteCatalog.parseRelativeDayQuery("date+1")
        XCTAssertEqual(parsed?.days, 1)
        XCTAssertEqual(parsed?.trigger, "date+1")
        XCTAssertTrue(parsed?.exactQuery == true)
    }

    func testParseDateMinusTwo() {
        let parsed = CommandPaletteCatalog.parseRelativeDayQuery("date-2")
        XCTAssertEqual(parsed?.days, -2)
    }

    func testParseBarePlusOneD() {
        let parsed = CommandPaletteCatalog.parseRelativeDayQuery("+1d")
        XCTAssertEqual(parsed?.days, 1)
    }

    func testParseNextFullDate() {
        let parsed = CommandPaletteCatalog.parseRelativeDayQuery("next full date")
        XCTAssertEqual(parsed?.days, 1)
        XCTAssertEqual(parsed?.format, "full")
    }

    func testResolveDatePlusOneISOPath() {
        let text = CommandPaletteCatalog.resolveDate(
            .offsetDays(1, format: "iso"),
            now: base,
            locale: posix,
            timeZone: utc
        )
        XCTAssertEqual(text, "2024-06-16")
    }

    func testResolveYesterday() {
        let text = CommandPaletteCatalog.resolveDate(
            .offsetDays(-1, format: "iso"),
            now: base,
            locale: posix,
            timeZone: utc
        )
        XCTAssertEqual(text, "2024-06-14")
    }

    // MARK: - Alias / NL matching

    func testMakeThisFormalSurfacesFormalAI() {
        let hits = CommandPaletteCatalog.matchCommands(
            query: "make this formal",
            loc: .shared,
            now: base,
            locale: posix,
            timeZone: utc
        )
        XCTAssertTrue(
            hits.contains { hit in
                if case .ai(.formal) = hit.command.action { return true }
                return false
            },
            "Expected formal AI in \(hits.map(\.command.id))"
        )
        XCTAssertEqual(hits.first?.command.id, "ai.formal")
    }

    func testProofReadSurfacesProofread() {
        let hits = CommandPaletteCatalog.matchCommands(query: "proof read", loc: .shared)
        XCTAssertTrue(hits.contains { $0.command.id == "ai.proofread" })
    }

    func testEnhancePromptSurfacesPromptEnhance() {
        let hits = CommandPaletteCatalog.matchCommands(query: "enhance prompt", loc: .shared)
        XCTAssertTrue(hits.contains { $0.command.id == "ai.promptenhance" })
    }

    /// The phrasings someone reaching for Telugu/Hindi → English would actually type.
    func testTranslateIsReachableByItsEverydayPhrasings() {
        for query in [
            "translate", "translation", "to english", "telugu to english",
            "hindi to english"
        ] {
            let hits = CommandPaletteCatalog.matchCommands(query: query, loc: .shared)
            XCTAssertTrue(
                hits.contains { $0.command.id == "ai.translate" },
                "\(query) should surface the translate action."
            )
        }
    }

    func testOutboundTranslationIsReachableByItsEverydayPhrasings() {
        for query in ["to telugu", "english to telugu", "say in telugu", "translate to telugu"] {
            let hits = CommandPaletteCatalog.matchCommands(query: query, loc: .shared)
            XCTAssertTrue(
                hits.contains { $0.command.id == "ai.totelugu" },
                "\(query) should surface translate-to-Telugu."
            )
        }
        for query in ["to hindi", "english to hindi", "say in hindi", "translate to hindi"] {
            let hits = CommandPaletteCatalog.matchCommands(query: query, loc: .shared)
            XCTAssertTrue(
                hits.contains { $0.command.id == "ai.tohindi" },
                "\(query) should surface translate-to-Hindi."
            )
        }
    }

    /// Proofread no longer claims Telugu / Hindi: the on-device model cannot do it,
    /// so those phrasings must reach the translate rows rather than a row that only
    /// ever returns an error.
    func testTeluguHindiPhrasingsReachTranslationNotProofread() {
        for (query, expected) in [
            ("to telugu", "ai.totelugu"),
            ("to hindi", "ai.tohindi"),
            ("telugu to english", "ai.translate")
        ] {
            let hits = CommandPaletteCatalog.matchCommands(query: query, loc: .shared)
            guard let top = hits.first else {
                return XCTFail("no hits for \(query)")
            }
            XCTAssertEqual(top.command.id, expected, "\(query) should rank \(expected) first")
        }
        let proofreadHits = CommandPaletteCatalog.matchCommands(query: "fix telugu", loc: .shared)
        XCTAssertFalse(
            proofreadHits.contains { $0.command.id == "ai.proofread" },
            "Proofread must not advertise a language it cannot handle."
        )
    }

    // MARK: - What the palette shows before anything is typed

    /// Registering a command is not the same as making it discoverable: the empty-query
    /// list is a hardcoded set of IDs, so anything left out of it is invisible until the
    /// user already knows its name.
    func testOpeningThePaletteShowsTheTranslationActions() {
        let ids = Set(CommandPaletteCatalog.matchCommands(query: "", loc: .shared).map(\.id))
        for id in ["ai.translate", "ai.totelugu", "ai.tohindi"] {
            XCTAssertTrue(ids.contains(id), "\(id) should be offered on an empty palette.")
        }
    }

    /// The suggestion loop skips IDs it cannot resolve (`guard let … else { continue }`),
    /// so a typo'd entry silently shows nothing rather than failing. Every ID named in
    /// that list must resolve to a real command.
    func testEveryDefaultSuggestionResolvesToARealCommand() {
        let ids = Set(CommandPaletteCatalog.matchCommands(query: "", loc: .shared).map(\.id))
        let expected = [
            "date.today", "date.tomorrow", "date.time", "tool.clipboard",
            "ai.proofread", "ai.translate", "ai.totelugu", "ai.tohindi",
            "ai.formal", "ai.promptenhance",
            "nav.preferences", "nav.snippets", "tool.upper", "tool.uuid"
        ]
        for id in expected {
            XCTAssertTrue(ids.contains(id), "\(id) is listed as a default but resolves to nothing.")
        }
    }

    // MARK: - Translation direction

    /// "telugu to english" and "english to telugu" share every token — only word order
    /// tells them apart, so the ranking has to read the phrase, not the token bag.
    func testDirectionDecidesWhichTranslationWins() {
        let inbound = CommandPaletteCatalog.matchCommands(query: "telugu to english", loc: .shared)
        XCTAssertEqual(
            inbound.first?.command.id,
            "ai.translate",
            "'telugu to english' must translate INTO English."
        )

        let outbound = CommandPaletteCatalog.matchCommands(query: "english to telugu", loc: .shared)
        XCTAssertEqual(
            outbound.first?.command.id,
            "ai.totelugu",
            "'english to telugu' must translate INTO Telugu."
        )

        let hindi = CommandPaletteCatalog.matchCommands(query: "english to hindi", loc: .shared)
        XCTAssertEqual(hindi.first?.command.id, "ai.tohindi")
    }

    /// A bare language name does not say which way to go, so both directions must be
    /// offered rather than one being unreachable.
    func testBareLanguageNameOffersBothDirections() {
        for (language, outbound) in [("telugu", "ai.totelugu"), ("hindi", "ai.tohindi")] {
            let ids = Set(
                CommandPaletteCatalog.matchCommands(query: language, loc: .shared)
                    .map(\.command.id)
            )
            XCTAssertTrue(ids.contains("ai.translate"), "\(language) should offer → English.")
            XCTAssertTrue(ids.contains(outbound), "\(language) should offer → \(language).")
        }
    }

    func testTomorrowsDateSurfacesTomorrow() {
        let hits = CommandPaletteCatalog.matchCommands(
            query: "tomorrow's date",
            loc: .shared,
            now: base,
            locale: posix,
            timeZone: utc
        )
        XCTAssertTrue(
            hits.contains {
                if case .date(.offsetDays(1, _)) = $0.command.action { return true }
                return false
            }
        )
    }

    func testDatePlusOneQueryInsertsTomorrow() {
        let hits = CommandPaletteCatalog.matchCommands(
            query: "date+1",
            loc: .shared,
            now: base,
            locale: posix,
            timeZone: utc
        )
        guard let top = hits.first else {
            return XCTFail("expected hits for date+1")
        }
        XCTAssertFalse(top.insertText.isEmpty)
        // Medium format for dynamic relative; value must be 16 June in some form.
        XCTAssertTrue(
            top.insertText.contains("16") || top.insertText.contains("2024-06-16"),
            "unexpected insertText: \(top.insertText)"
        )
    }

    func testClipboardAndNavAreReachable() {
        let clip = CommandPaletteCatalog.matchCommands(query: "clipboard", loc: .shared)
        XCTAssertTrue(clip.contains { $0.command.id == "tool.clipboard" })

        let prefs = CommandPaletteCatalog.matchCommands(query: "preferences", loc: .shared)
        XCTAssertTrue(prefs.contains { $0.command.id == "nav.preferences" })
    }

    func testCustomPrefixCreatesOneshootAI() {
        let hits = CommandPaletteCatalog.matchCommands(
            query: "> make this sound like Slack",
            loc: .shared
        )
        guard let top = hits.first else {
            return XCTFail("expected custom AI hit")
        }
        guard case .aiCustom(let instructions) = top.command.action else {
            return XCTFail("expected aiCustom, got \(top.command.action)")
        }
        XCTAssertEqual(instructions, "make this sound like Slack")
        XCTAssertEqual(top.score, 1200)
    }

    func testMathPrefixEvaluatesExpression() {
        let hits = CommandPaletteCatalog.matchCommands(query: "= 12 * 10", loc: .shared)
        guard let top = hits.first else {
            return XCTFail("expected math hit")
        }
        XCTAssertEqual(top.insertText, "120")
    }

    func testTextOpsUpperAndSort() {
        XCTAssertEqual(PaletteTextOps.apply(.upper, to: "Hi"), "HI")
        XCTAssertEqual(
            PaletteTextOps.apply(.sortLines, to: "b\na\nc"),
            "a\nb\nc"
        )
    }

    func testAIUndoStoreRoundTrip() {
        AIUndoStore.clear()
        XCTAssertFalse(AIUndoStore.hasUndo)
        AIUndoStore.stash("original")
        XCTAssertTrue(AIUndoStore.hasUndo)
        XCTAssertEqual(AIUndoStore.consume(), "original")
        XCTAssertFalse(AIUndoStore.hasUndo)
    }

    func testCatalogIncludesEveryBuiltInAITransform() {
        let aiIDs = Set(CommandPaletteCatalog.commands.compactMap { command -> String? in
            if case .ai(let kind) = command.action { return kind.rawValue }
            return nil
        })
        for kind in AITransformKind.builtInPalette {
            XCTAssertTrue(aiIDs.contains(kind.rawValue), "missing \(kind.rawValue)")
        }
    }

    func testBuildRowsSectionsKeepSnippetSearch() {
        let group = SnippetGroup(
            name: "Work",
            snippets: [
                SnippetModel(title: "Signature", triggerKeyword: ":sig", replacementText: "Best,\nAlex")
            ]
        )
        let rows = CommandPaletteCatalog.buildRows(
            query: "sig",
            groups: [group],
            loc: .shared
        )
        XCTAssertTrue(rows.contains {
            if case .snippet(let hit) = $0 { return hit.snippet.triggerKeyword == ":sig" }
            return false
        })
        XCTAssertTrue(rows.contains {
            if case .header(.snippets) = $0 { return true }
            return false
        })
    }

    // MARK: - Weighted Ranking & Caching

    func testEmptyQueryPrioritizesFrequentlyUsedCommands() {
        CommandUsageStatsStore.shared.resetAll()
        CommandPaletteCatalog.invalidateCache()

        // Record usage for a specific command
        for _ in 0..<15 {
            CommandUsageStatsStore.shared.recordUsage(for: "tool.uuid")
        }

        let hits = CommandPaletteCatalog.matchCommands(query: "", loc: .shared)
        XCTAssertEqual(
            hits.first?.command.id,
            "tool.uuid",
            "Frequently used command 'tool.uuid' must float to the top on an empty query."
        )

        CommandUsageStatsStore.shared.resetAll()
        CommandPaletteCatalog.invalidateCache()
    }

    func testSearchQueryPrioritizesFrequentlyUsedCommandsOnTies() {
        CommandUsageStatsStore.shared.resetAll()
        CommandPaletteCatalog.invalidateCache()

        // Boost formal AI command
        for _ in 0..<20 {
            CommandUsageStatsStore.shared.recordUsage(for: "ai.formal")
        }

        let hits = CommandPaletteCatalog.matchCommands(
            query: "make",
            loc: .shared,
            commandUsageBoost: { CommandUsageStatsStore.shared.rankBoost(for: $0) }
        )
        XCTAssertFalse(hits.isEmpty)
        XCTAssertEqual(
            hits.first?.command.id,
            "ai.formal",
            "Frequently used command should rank higher among matching commands."
        )

        CommandUsageStatsStore.shared.resetAll()
        CommandPaletteCatalog.invalidateCache()
    }

    func testEmptyQueryPrioritizesFrequentlyUsedSnippets() {
        UsageStatsStore.shared.resetAll()
        CommandPaletteCatalog.invalidateCache()

        let snipA = SnippetModel(title: "Unused Snippet", triggerKeyword: ":unused", replacementText: "A")
        let snipB = SnippetModel(title: "Popular Snippet", triggerKeyword: ":popular", replacementText: "B")
        let group = SnippetGroup(name: "Work", snippets: [snipA, snipB])

        for _ in 0..<25 {
            UsageStatsStore.shared.recordUsage(for: snipB.id)
        }

        let rows = CommandPaletteCatalog.buildRows(
            query: "",
            groups: [group],
            loc: .shared,
            usageBoost: { UsageStatsStore.shared.rankBoost(for: $0) }
        )

        let snippetHits = rows.compactMap { row -> SearchHit? in
            if case .snippet(let hit) = row { return hit }
            return nil
        }

        XCTAssertEqual(snippetHits.first?.snippet.id, snipB.id, "Most frequently used snippet must appear first on empty palette.")

        UsageStatsStore.shared.resetAll()
        CommandPaletteCatalog.invalidateCache()
    }

    /// Proves the cache is *consulted*, not merely that two identical computations agree.
    ///
    /// The previous version asserted `rows1 == rows2` and `rows1 == rows3`, which holds
    /// whether or not a cache exists — it tested determinism and would have passed against a
    /// build with caching ripped out entirely.
    func testPaletteQueryCachingAndInvalidation() {
        CommandUsageStatsStore.shared.resetAll()
        CommandPaletteCatalog.invalidateCache()

        let group = SnippetGroup(
            name: "Work",
            snippets: [
                SnippetModel(title: "Cached Signature", triggerKeyword: ":cached", replacementText: "Best")
            ]
        )

        let rows1 = CommandPaletteCatalog.buildRows(query: "cached", groups: [group], loc: .shared)
        XCTAssertEqual(CommandPaletteCatalog.rowCacheHitCount, 0, "First build must compute.")

        let rows2 = CommandPaletteCatalog.buildRows(query: "cached", groups: [group], loc: .shared)
        XCTAssertEqual(rows1, rows2)
        XCTAssertEqual(CommandPaletteCatalog.rowCacheHitCount, 1, "Second build must be served from cache.")

        // After invalidation the same query must be recomputed, not served.
        CommandPaletteCatalog.invalidateCache()
        let rows3 = CommandPaletteCatalog.buildRows(query: "cached", groups: [group], loc: .shared)
        XCTAssertEqual(rows1, rows3)
        XCTAssertEqual(CommandPaletteCatalog.rowCacheHitCount, 0, "Invalidation must force a recompute.")

        CommandUsageStatsStore.shared.resetAll()
        CommandPaletteCatalog.invalidateCache()
    }

    /// Recording usage must not be served a stale ranking: the stats revision is part of the
    /// cache key precisely so weights take effect on the next keystroke.
    func testUsageChangeBypassesTheRowCache() {
        CommandUsageStatsStore.shared.resetAll()
        CommandPaletteCatalog.invalidateCache()

        let group = SnippetGroup(name: "Work", snippets: [])
        _ = CommandPaletteCatalog.buildRows(query: "upper", groups: [group], loc: .shared)
        _ = CommandPaletteCatalog.buildRows(query: "upper", groups: [group], loc: .shared)
        XCTAssertEqual(CommandPaletteCatalog.rowCacheHitCount, 1, "Precondition: the cache is warm.")

        for _ in 0..<10 { CommandUsageStatsStore.shared.recordUsage(for: "tool.upper") }
        _ = CommandPaletteCatalog.buildRows(query: "upper", groups: [group], loc: .shared)
        XCTAssertEqual(
            CommandPaletteCatalog.rowCacheHitCount, 1,
            "A usage change must miss the cache rather than replay the old ranking."
        )

        CommandUsageStatsStore.shared.resetAll()
        CommandPaletteCatalog.invalidateCache()
    }

    /// A caller whose boost closure reads its own store, not the shared singleton, must still
    /// invalidate. Without `boostRevision` in the key the shared revision never moves and the
    /// cache replays rankings built from counts that have already changed.
    func testInjectedBoostRevisionInvalidatesTheRowCache() {
        CommandPaletteCatalog.invalidateCache()
        let group = SnippetGroup(name: "Work", snippets: [])

        _ = CommandPaletteCatalog.buildRows(
            query: "upper", groups: [group], loc: .shared, boostRevision: 1
        )
        _ = CommandPaletteCatalog.buildRows(
            query: "upper", groups: [group], loc: .shared, boostRevision: 1
        )
        XCTAssertEqual(CommandPaletteCatalog.rowCacheHitCount, 1, "Same revision should hit.")

        _ = CommandPaletteCatalog.buildRows(
            query: "upper", groups: [group], loc: .shared, boostRevision: 2
        )
        XCTAssertEqual(
            CommandPaletteCatalog.rowCacheHitCount, 1,
            "A moved boost revision must miss the cache."
        )
        CommandPaletteCatalog.invalidateCache()
    }

    /// Usage-boost closures are cacheable only when the caller names their source and revision.
    /// A repeated identical query with both closures supplied must hit; a revision bump must miss.
    func testRowCacheHitsWhenUsageBoostsAreSupplied() {
        CommandPaletteCatalog.invalidateCache()
        let group = SnippetGroup(
            name: "Work",
            snippets: [
                SnippetModel(title: "Boosted", triggerKeyword: ":boost", replacementText: "x")
            ]
        )
        let source = ObjectIdentifier(UsageStatsStore.shared)
        let usageBoost: (UUID) -> Int = { _ in 3 }
        let commandBoost: (String) -> Int = { _ in 2 }

        _ = CommandPaletteCatalog.buildRows(
            query: "boost", groups: [group], loc: .shared,
            usageBoost: usageBoost, commandUsageBoost: commandBoost,
            boostRevision: 1, boostSource: source
        )
        XCTAssertEqual(CommandPaletteCatalog.rowCacheHitCount, 0, "First build must compute.")

        _ = CommandPaletteCatalog.buildRows(
            query: "boost", groups: [group], loc: .shared,
            usageBoost: usageBoost, commandUsageBoost: commandBoost,
            boostRevision: 1, boostSource: source
        )
        XCTAssertEqual(CommandPaletteCatalog.rowCacheHitCount, 1, "Same boosts and revision must hit.")

        _ = CommandPaletteCatalog.buildRows(
            query: "boost", groups: [group], loc: .shared,
            usageBoost: usageBoost, commandUsageBoost: commandBoost,
            boostRevision: 2, boostSource: source
        )
        XCTAssertEqual(CommandPaletteCatalog.rowCacheHitCount, 1, "A moved boost revision must miss.")
        CommandPaletteCatalog.invalidateCache()
    }

    func testClipboardPreviewIsThePrefixWindow() {
        let body = String(repeating: "ab\n", count: 100_000)
        XCTAssertEqual(
            CommandPaletteCatalog.clippedClipboardPreview(body),
            CommandPaletteCatalog.clippedClipboardPreview(String(body.prefix(81)))
        )
        XCTAssertTrue(CommandPaletteCatalog.clippedClipboardPreview(body).hasSuffix("…"))
        XCTAssertEqual(CommandPaletteCatalog.clippedClipboardPreview("hi\nthere"), "hi there")
        XCTAssertEqual(CommandPaletteCatalog.clippedClipboardPreview(""), "")
    }

    func testCountSummaryIsCachedPerClipboardChange() {
        CommandPaletteCatalog.invalidateCache()
        let text = String(repeating: "word ", count: 4_000)
        let first = CommandPaletteCatalog.matchCommands(
            query: "count", clipboardPreview: text, clipboardChangeCount: 41, limit: 8
        )
        let firstPreview = first.first { $0.command.id == "tool.count" }?.preview
        XCTAssertNotNil(firstPreview)
        XCTAssertEqual(CommandPaletteCatalog.countSummaryCacheHitCount, 0)

        let second = CommandPaletteCatalog.matchCommands(
            query: "word count", clipboardPreview: text, clipboardChangeCount: 41, limit: 8
        )
        XCTAssertEqual(second.first { $0.command.id == "tool.count" }?.preview, firstPreview)
        XCTAssertGreaterThanOrEqual(CommandPaletteCatalog.countSummaryCacheHitCount, 1)

        let hits = CommandPaletteCatalog.countSummaryCacheHitCount
        _ = CommandPaletteCatalog.matchCommands(
            query: "count", clipboardPreview: text, clipboardChangeCount: 42, limit: 8
        )
        XCTAssertEqual(CommandPaletteCatalog.countSummaryCacheHitCount, hits, "A new change count recomputes.")
        _ = CommandPaletteCatalog.matchCommands(
            query: "char count", clipboardPreview: text, clipboardChangeCount: 42, limit: 8
        )
        XCTAssertEqual(CommandPaletteCatalog.countSummaryCacheHitCount, hits + 1)
        CommandPaletteCatalog.invalidateCache()
        XCTAssertEqual(CommandPaletteCatalog.countSummaryCacheHitCount, 0)
    }

    func testCommandUsageStatsStoreMethodsAndRevisions() {
        let store = CommandUsageStatsStore(fileURL: URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("test-cmd-stats-\(UUID()).json"), flushInterval: 0)
        XCTAssertEqual(store.totalUsage(), 0)
        let rev0 = store.revision

        store.recordUsage(for: "cmd.a")
        store.recordUsage(for: "cmd.a")
        store.recordUsage(for: "cmd.b")
        XCTAssertGreaterThan(store.revision, rev0)
        XCTAssertEqual(store.usageCount(for: "cmd.a"), 2)
        XCTAssertEqual(store.usageCount(for: "cmd.b"), 1)
        XCTAssertEqual(store.totalUsage(), 3)
        XCTAssertEqual(store.topCommandIDs(limit: 5), ["cmd.a", "cmd.b"])

        store.reset(for: "cmd.a")
        XCTAssertEqual(store.usageCount(for: "cmd.a"), 0)
        XCTAssertEqual(store.topCommandIDs(limit: 5), ["cmd.b"])

        store.resetAll()
        XCTAssertEqual(store.totalUsage(), 0)
        XCTAssertTrue(store.topCommandIDs(limit: 5).isEmpty)
    }

    func testCreateSnippetFromClipboardMatchesTriggerAndShowsLivePreview() {
        for query in ["clipnew", "create snippet from clipboard", "clipboard snippet"] {
            let hits = CommandPaletteCatalog.matchCommands(
                query: query,
                loc: .shared,
                clipboardPreview: "git status -sb\n# check changes"
            )
            let hit = hits.first { $0.command.id == "nav.createSnippetFromClipboard" }
            XCTAssertNotNil(hit, "Query '\(query)' should match nav.createSnippetFromClipboard")
            if case .navigate(.createSnippetFromClipboard) = hit?.command.action {
                XCTAssertEqual(hit?.preview, "git status -sb # check changes")
            } else {
                XCTFail("Expected .navigate(.createSnippetFromClipboard) action")
            }
        }
    }

    func testCreateSnippetFromClipboardFallsBackWhenClipboardIsEmpty() {
        let hits = CommandPaletteCatalog.matchCommands(
            query: "clipnew",
            loc: .shared,
            clipboardPreview: ""
        )
        let hit = hits.first { $0.command.id == "nav.createSnippetFromClipboard" }
        XCTAssertNotNil(hit)
        XCTAssertEqual(hit?.preview, LocalizationManager.shared.s("palette.tool.clipboard.empty"))
    }
}
