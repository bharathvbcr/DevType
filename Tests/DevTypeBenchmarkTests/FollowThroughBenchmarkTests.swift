import BenchmarkTestSupport
import ExpanderEngine
import XCTest
@testable import DevTypeAppCore

/// App-side follow-through measurements.
///
/// Tier 1 (`testAlgorithmic*`) runs on every CI test job with `DEVTYPE_BENCH` unset using
/// `CLOCK_THREAD_CPUTIME_ID` interleaved A/B checks. Tier 2 (`testB4*`, `testB9*`) requires
/// `DEVTYPE_BENCH=1`, enforces release ceilings, and emits structured JSON metrics for baseline
/// regression tracking.
final class FollowThroughBenchmarkTests: XCTestCase {

    /// Equivalent uncached ranking pipeline: folds every macro field on every call via
    /// `MacroPaletteRanking.termScores`, then applies the exact same combining, usage boost,
    /// category ordering, and per-category sorting as `MacroPaletteRanking.rank`.
    private func uncachedRank(
        query: String,
        loc: LocalizationManager,
        usageBoost: (String) -> Int
    ) -> [MacroPaletteRanking.Section] {
        let terms = query
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .split(separator: " ")
            .map(String.init)
        let scoredTerms = CommandPaletteCatalog.contentTerms(terms)
        let browsing = scoredTerms.isEmpty

        var perMacro: [(descriptor: MacroDescriptor, category: MacroCategory, scores: [Int?])] = []
        var discriminating = [Bool](repeating: false, count: scoredTerms.count)
        for category in MacroCategory.allCases {
            let title = loc.s(category.titleKey)
            for descriptor in CommandPaletteCatalog.macros(in: category) {
                let scores = MacroPaletteRanking.termScores(
                    descriptor, terms: scoredTerms, categoryTitle: title, loc: loc
                )
                for (index, value) in scores.enumerated()
                    where (value ?? 0) >= CommandPaletteCatalog.minimumDiscriminatingTermScore {
                    discriminating[index] = true
                }
                perMacro.append((descriptor, category, scores))
            }
        }

        var ranked: [MacroCategory: [MacroPaletteRanking.Match]] = [:]
        for item in perMacro {
            let relevance: Int
            if browsing {
                relevance = 0
            } else if let value = CommandPaletteCatalog.combinedScore(
                termScores: item.scores, discriminating: discriminating
            ) {
                relevance = value
            } else {
                continue
            }
            ranked[item.category, default: []].append(
                MacroPaletteRanking.Match(
                    descriptor: item.descriptor,
                    score: relevance + usageBoost(MacroPaletteRanking.usageID(item.descriptor))
                )
            )
        }

        let ordered: [MacroCategory] = browsing
            ? MacroCategory.allCases
            : MacroCategory.allCases.sorted {
                (ranked[$0]?.map(\.score).max() ?? Int.min)
                    > (ranked[$1]?.map(\.score).max() ?? Int.min)
            }

        return ordered.compactMap { category in
            guard var matches = ranked[category], !matches.isEmpty else { return nil }
            if !browsing {
                matches.sort {
                    $0.score != $1.score
                        ? $0.score > $1.score
                        : $0.descriptor.token.count < $1.descriptor.token.count
                }
            }
            return MacroPaletteRanking.Section(category: category, matches: matches)
        }
    }

    // MARK: - Tier 1: Always-on interleaved thread-CPU A/B checks (no DEVTYPE_BENCH)

    func testAlgorithmicB4FoldedMacroRankBeatsPerCallFold() {
        let loc = LocalizationManager.shared
        let boost: (String) -> Int = { _ in 1 }
        for query in ["tomorrow uuid", ""] {
            let cached = MacroPaletteRanking.rank(query: query, loc: loc, usageBoost: boost)
            let uncached = uncachedRank(query: query, loc: loc, usageBoost: boost)
            XCTAssertEqual(cached, uncached, "uncached reference must produce identical ranked sections")
        }

        // Timed on the empty query, which folds the same fields and scores none. With terms, the
        // scoring both sides share left the fold as about 15% of the time, within runner noise.
        let pair = BenchmarkGate.interleavedThreadCPU(warmup: 1, rounds: 5, {
            for _ in 0..<20 {
                _ = MacroPaletteRanking.rank(query: "", loc: loc, usageBoost: boost)
            }
        }, {
            for _ in 0..<20 {
                _ = uncachedRank(query: "", loc: loc, usageBoost: boost)
            }
        })
        XCTAssertLessThan(
            pair.a,
            pair.b,
            "cached folded macro rank (\(pair.a) ms) must beat uncached per-call fold (\(pair.b) ms)"
        )
    }

    func testAlgorithmicB9FormatterCacheBeatsFreshDateFormatter() {
        let cache = LocalizedFormatterCache()
        let pair = BenchmarkGate.interleavedThreadCPU(warmup: 1, rounds: 5, {
            for _ in 0..<40 {
                _ = cache.formatter(kind: "follow-through-date", languageCode: "en") { DateFormatter() }
            }
        }, {
            for _ in 0..<40 { _ = DateFormatter() }
        })
        XCTAssertLessThan(
            pair.a,
            pair.b,
            "cached formatter (\(pair.a) ms) must beat fresh DateFormatter (\(pair.b) ms)"
        )
    }

    // MARK: - Tier 2: Release benchmarks (DEVTYPE_BENCH=1)

    /// B4: `rank` serves a per-language folded catalogue. The comparison side runs the equivalent
    /// full ranking pipeline (term scoring + score combining + boost + sorting) while folding
    /// every field on every call. Ceiling 80 ms.
    func testB4FoldedMacroRankVersusPerCallFold() throws {
        try BenchmarkGate.requireBenchMode()
        let loc = LocalizationManager.shared
        let boost: (String) -> Int = { _ in 1 }
        let cached = MacroPaletteRanking.rank(query: "tomorrow uuid", loc: loc, usageBoost: boost)
        let uncached = uncachedRank(query: "tomorrow uuid", loc: loc, usageBoost: boost)
        XCTAssertEqual(cached, uncached, "uncached reference must produce identical ranked sections")

        let pair = BenchmarkGate.interleaved(warmup: 1, rounds: 5, {
            for _ in 0..<40 {
                _ = MacroPaletteRanking.rank(query: "tomorrow uuid", loc: loc, usageBoost: boost)
            }
        }, {
            for _ in 0..<40 {
                _ = uncachedRank(query: "tomorrow uuid", loc: loc, usageBoost: boost)
            }
        })
        print(String(format: "  B4 folded rank x40 %8.2f ms vs per-call fold x40 %8.2f ms", pair.a, pair.b))
        let ceiling = 80.0
        BenchmarkGate.recordMetric(
            id: "follow_through.b4_folded_macro_rank_40",
            suite: "FollowThroughBenchmarkTests",
            measuredMs: pair.a,
            ceilingMs: ceiling
        )
        // The recorded pair keeps its terms for the baseline, but the scoring both sides share leaves
        // the fold within runner noise. Compare on the empty query, by CPU time, as Tier 1 does.
        let fold = BenchmarkGate.interleavedThreadCPU(warmup: 1, rounds: 9, {
            for _ in 0..<40 {
                _ = MacroPaletteRanking.rank(query: "", loc: loc, usageBoost: boost)
            }
        }, {
            for _ in 0..<40 {
                _ = uncachedRank(query: "", loc: loc, usageBoost: boost)
            }
        })
        XCTAssertLessThan(
            fold.a,
            fold.b,
            String(format: "B4 folded rank (%.2f ms) must beat uncached per-call fold (%.2f ms)", fold.a, fold.b)
        )
        XCTAssertLessThanOrEqual(pair.a, ceiling, String(format: "B4 folded rank %.2f ms exceeds %.0f ms", pair.a, ceiling))
    }

    /// B9 / B10: one formatter per language, against building a `DateFormatter` per value.
    /// Release 2026-10-14, min of 5: cached x80 0.00 ms vs fresh x80 0.01 ms. Ceiling 30 ms.
    func testB9FormatterCacheVersusFreshDateFormatter() throws {
        try BenchmarkGate.requireBenchMode()
        let cache = LocalizedFormatterCache()
        let pair = BenchmarkGate.interleaved(warmup: 1, rounds: 5, {
            for _ in 0..<80 {
                _ = cache.formatter(kind: "follow-through-date", languageCode: "en") { DateFormatter() }
            }
        }, {
            for _ in 0..<80 { _ = DateFormatter() }
        })
        print(String(format: "  B9/B10 cached formatter x80 %8.2f ms vs fresh %8.2f ms", pair.a, pair.b))
        BenchmarkGate.recordMetric(
            id: "follow_through.b9_cached_formatter_80",
            suite: "FollowThroughBenchmarkTests",
            measuredMs: pair.a,
            ceilingMs: 30.0
        )
        XCTAssertLessThan(pair.a, pair.b)
        XCTAssertLessThanOrEqual(pair.a, 30, String(format: "cached formatters %.2f ms exceeds 30 ms", pair.a))
    }
}
