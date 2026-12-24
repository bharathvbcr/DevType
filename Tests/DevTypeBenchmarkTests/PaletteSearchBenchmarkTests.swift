import BenchmarkTestSupport
import CryptoKit
import XCTest
@testable import ExpanderEngine

/// Palette / manager search benchmarks.
///
/// Tier 1 (`testAlgorithmic*`) runs on every CI test job with `DEVTYPE_BENCH` unset using
/// `CLOCK_THREAD_CPUTIME_ID` interleaved A/B comparisons. Tier 2 (`testQ1`–`testQ6`) requires
/// `DEVTYPE_BENCH=1`, asserts release ceilings, and emits structured JSON metrics for baseline
/// regression tracking.
final class PaletteSearchBenchmarkTests: XCTestCase {

    private func library(_ count: Int) -> [SnippetGroup] {
        let snippets = (0..<count).map { index in
            SnippetModel(
                title: "Snippet number \(index) about topic \(index % 37)",
                triggerKeyword: ";w\(index % 97)x\(index)",
                replacementText: String(repeating: "Lorem ipsum dolor sit amet \(index). ", count: 12),
                tags: ["tag\(index % 11)"]
            )
        }
        return [SnippetGroup(name: "All", snippets: snippets)]
    }

    private func aliasDenseLibrary(_ count: Int) -> [SnippetGroup] {
        let snippets = (0..<count).map { index in
            SnippetModel(
                title: "Alias snippet \(index) about topic \(index % 37)",
                triggerKeyword: ";w\(index % 97)x\(index)",
                triggerAliases: [
                    ";a\(index % 97)x\(index)p",
                    ";a\(index % 97)x\(index)q",
                    ";b\(index % 53)y\(index)",
                    ";c\(index % 29)z\(index)"
                ],
                replacementText: String(repeating: "Lorem ipsum dolor sit amet \(index). ", count: 12),
                tags: ["tag\(index % 11)"]
            )
        }
        return [SnippetGroup(name: "All", snippets: snippets)]
    }

    private let source = ObjectIdentifier(PaletteSearchBenchmarkTests.self)

    private func report(_ label: String, _ result: (a: Double, b: Double)) {
        print(String(format: "  %-52@ before %8.3f ms   after %8.3f ms", label as NSString, result.a, result.b))
    }

    // MARK: - Tier 1: Always-on interleaved thread-CPU A/B checks (no DEVTYPE_BENCH)

    func testAlgorithmicQ1NarrowingBeatsFullRescan() {
        let groups = library(500)
        let typed = ["w1", "w12", "w12x", "w12x1", "w12x12"]
        let indexA = SnippetSearch.makeIndex(for: groups, includeDisabled: true)
        let indexB = SnippetSearch.makeIndex(for: groups, includeDisabled: true)

        func measurePureFullScan() -> Double {
            var total = 0.0
            for query in typed {
                SnippetSearch.invalidateIndexCache()
                total += BenchmarkGate.threadCPUMilliseconds {
                    _ = SnippetSearch.run(query: query, index: indexA)
                }
            }
            return total
        }

        func measureNarrowing() -> Double {
            SnippetSearch.invalidateIndexCache()
            return BenchmarkGate.threadCPUMilliseconds {
                for query in typed {
                    _ = SnippetSearch.run(query: query, index: indexB)
                }
            }
        }

        _ = measurePureFullScan()
        _ = measureNarrowing()
        var bestFull = Double.infinity
        var bestNarrow = Double.infinity
        for _ in 0..<5 {
            bestFull = min(bestFull, measurePureFullScan())
            bestNarrow = min(bestNarrow, measureNarrowing())
        }
        XCTAssertLessThan(
            bestNarrow,
            bestFull,
            "narrowing (\(bestNarrow) ms) must beat full rescan (\(bestFull) ms)"
        )
    }

    func testAlgorithmicQ2BoostRevisionCacheBeatsUncached() {
        let groups = library(500)
        let index = SnippetSearch.makeIndex(for: groups, includeDisabled: true)
        let boost: (UUID) -> Int = { Int($0.uuid.0) % 5 }
        _ = SnippetSearch.run(query: "w1", index: index)
        let result = BenchmarkGate.interleavedThreadCPU(
            warmup: 1,
            rounds: 5,
            { for _ in 0..<50 { _ = SnippetSearch.run(query: "w1", index: index, limit: 40, boost: boost) } },
            {
                for _ in 0..<50 {
                    _ = SnippetSearch.run(
                        query: "w1", index: index, limit: 40, boost: boost, boostRevision: 1, boostSource: source
                    )
                }
            }
        )
        XCTAssertLessThan(
            result.b,
            result.a,
            "boost-revision cache (\(result.b) ms) must beat uncached repeats (\(result.a) ms)"
        )
    }

    func testAlgorithmicQ3RevisionAvoidsFingerprinting() {
        let groups = library(500)
        let libraryID = UUID()
        let result = BenchmarkGate.interleavedThreadCPU(
            warmup: 1,
            rounds: 5,
            // One repeated query, so the result cache serves both sides and the fingerprint is what
            // differs. Two hundred, because each side also rebuilds the index once: the other side
            // left one stamped its own way. With 30 changing queries the gap was about 11%.
            { for _ in 0..<200 { _ = SnippetSearch.run(query: "w1x", in: groups) } },
            { for _ in 0..<200 { _ = SnippetSearch.run(query: "w1x", in: groups, revision: 3, libraryID: libraryID) } }
        )
        XCTAssertLessThan(
            result.b,
            result.a,
            "revision-keyed search (\(result.b) ms) must beat fingerprinting (\(result.a) ms)"
        )
    }

    func testAlgorithmicQ4PaletteRowCacheBeatsUncached() {
        let groups = library(500)
        let libraryID = UUID()
        let clipboard = String(repeating: "clipboard text ", count: 5_000)
        func build(revision: UInt64?) {
            _ = CommandPaletteCatalog.buildRows(
                query: "w1", groups: groups, loc: .shared,
                usageBoost: { _ in 1 }, clipboardPreview: clipboard,
                commandUsageBoost: { _ in 1 },
                boostRevision: revision, boostSource: revision == nil ? nil : source,
                clipboardChangeCount: revision == nil ? nil : 4,
                libraryRevision: 1, libraryID: libraryID
            )
        }
        build(revision: 1)
        let result = BenchmarkGate.interleavedThreadCPU(
            warmup: 1,
            rounds: 5,
            { for _ in 0..<20 { build(revision: nil) } },
            { for _ in 0..<20 { build(revision: 1) } }
        )
        XCTAssertLessThan(
            result.b,
            result.a,
            "cached palette rows (\(result.b) ms) must beat uncached row builds (\(result.a) ms)"
        )
    }

    func testAlgorithmicQ6DigestHexBeatsStringFormat() {
        let digest = SHA256.hash(data: Data("benchmark".utf8))
        let result = BenchmarkGate.interleavedThreadCPU(
            warmup: 1,
            rounds: 5,
            { for _ in 0..<5_000 { _ = digest.map { String(format: "%02x", $0) }.joined() } },
            { for _ in 0..<5_000 { _ = SnippetStore.hexString(of: digest) } }
        )
        XCTAssertLessThan(
            result.b,
            result.a,
            "lookup-table hex (\(result.b) ms) must beat String(format:) (\(result.a) ms)"
        )
    }

    // MARK: - Tier 2: Release benchmarks (DEVTYPE_BENCH=1)

    /// Five-keystroke typing sequence: with narrowing (B) vs the full scan every keystroke needed
    /// before (A). A defeats the narrowing slot by searching a second index between keystrokes.
    func testQ1ExtendingQueryNarrowsInsteadOfRescanning() throws {
        try BenchmarkGate.requireBenchMode()
        let groups = library(2_000)
        let typed = ["w1", "w12", "w12x", "w12x1", "w12x12"]
        let indexA = SnippetSearch.makeIndex(for: groups, includeDisabled: true)
        let indexB = SnippetSearch.makeIndex(for: groups, includeDisabled: true)
        let result = BenchmarkGate.interleaved(
            warmup: 0,
            rounds: 7,
            reset: { SnippetSearch.invalidateIndexCache() },
            {
                for query in typed {
                    _ = SnippetSearch.run(query: query + "q", index: indexB)
                    _ = SnippetSearch.run(query: query, index: indexA)
                }
            },
            {
                for query in typed { _ = SnippetSearch.run(query: query, index: indexB) }
            }
        )
        var pureA = Double.infinity
        for _ in 0..<7 {
            var total = 0.0
            for query in typed {
                SnippetSearch.invalidateIndexCache()
                total += BenchmarkGate.measure(warmup: 0, runs: 1) {
                    _ = SnippetSearch.run(query: query, index: indexA)
                }
            }
            pureA = min(pureA, total)
        }
        report("Q1 5-key typing @2000, full scan vs narrowing", (pureA, result.b))
        BenchmarkGate.recordMetric(
            id: "palette.q1_narrowing_2000",
            suite: "PaletteSearchBenchmarkTests",
            measuredMs: result.b,
            ceilingMs: 2_000
        )
        XCTAssertLessThan(result.b, pureA, "narrowing must not be slower than rescanning")
        XCTAssertLessThan(result.b, 2_000, "ceiling for five keystrokes at 2,000 snippets")
    }

    /// A repeated palette keystroke with a usage boost: cached by boostRevision (B) vs
    /// re-sorted on every call (A, no revision).
    func testQ2BoostedResultsCachedByRevision() throws {
        try BenchmarkGate.requireBenchMode()
        let groups = library(2_000)
        let index = SnippetSearch.makeIndex(for: groups, includeDisabled: true)
        let boost: (UUID) -> Int = { Int($0.uuid.0) % 5 }
        _ = SnippetSearch.run(query: "w1", index: index)
        let result = BenchmarkGate.interleaved(
            warmup: 0,
            rounds: 9,
            { for _ in 0..<200 { _ = SnippetSearch.run(query: "w1", index: index, limit: 40, boost: boost) } },
            { for _ in 0..<200 { _ = SnippetSearch.run(query: "w1", index: index, limit: 40, boost: boost, boostRevision: 1, boostSource: source) } }
        )
        report("Q2 200 boosted repeats @2000", result)
        BenchmarkGate.recordMetric(
            id: "palette.q2_boost_revision_2000",
            suite: "PaletteSearchBenchmarkTests",
            measuredMs: result.b,
            ceilingMs: 500
        )
        XCTAssertLessThan(result.b, result.a)
        XCTAssertLessThan(result.b, 500)
    }

    /// Identity by revision vs fingerprinting the whole library per keystroke (the manager filter).
    func testQ3RevisionAvoidsFingerprintingTheLibrary() throws {
        try BenchmarkGate.requireBenchMode()
        let groups = library(2_000)
        let libraryID = UUID()
        let result = BenchmarkGate.interleaved(
            warmup: 0,
            rounds: 9,
            { for i in 0..<100 { _ = SnippetSearch.run(query: "w\(i % 9)x", in: groups) } },
            { for i in 0..<100 { _ = SnippetSearch.run(query: "w\(i % 9)x", in: groups, revision: 3, libraryID: libraryID) } }
        )
        report("Q3 100 manager filters @2000, fingerprint vs revision", result)
        BenchmarkGate.recordMetric(
            id: "palette.q3_revision_filter_2000",
            suite: "PaletteSearchBenchmarkTests",
            measuredMs: result.b,
            ceilingMs: 2_000
        )
        XCTAssertLessThan(result.b, result.a)
        XCTAssertLessThan(result.b, 2_000)
    }

    /// The palette's row build for an identical repeated query, with boost closures supplied.
    func testQ4PaletteRowCacheWithBoosts() throws {
        try BenchmarkGate.requireBenchMode()
        let groups = library(2_000)
        let libraryID = UUID()
        let clipboard = String(repeating: "clipboard text ", count: 20_000)
        func build(revision: UInt64?) {
            _ = CommandPaletteCatalog.buildRows(
                query: "w1", groups: groups, loc: .shared,
                usageBoost: { _ in 1 }, clipboardPreview: clipboard,
                commandUsageBoost: { _ in 1 },
                boostRevision: revision, boostSource: revision == nil ? nil : source, clipboardChangeCount: revision == nil ? nil : 4,
                libraryRevision: 1, libraryID: libraryID
            )
        }
        build(revision: 1)
        let result = BenchmarkGate.interleaved(
            warmup: 0,
            rounds: 9,
            { for _ in 0..<50 { build(revision: nil) } },
            { for _ in 0..<50 { build(revision: 1) } }
        )
        report("Q4 50 palette rows builds @2000, no cache vs cached", result)
        BenchmarkGate.recordMetric(
            id: "palette.q4_palette_rows_2000",
            suite: "PaletteSearchBenchmarkTests",
            measuredMs: result.b,
            ceilingMs: 500
        )
        XCTAssertLessThan(result.b, result.a)
        XCTAssertLessThan(result.b, 500)
    }

    /// Tied triggers force the comparator down to the locale-aware compare and the id tie-break.
    func testQ5TiedRanking() throws {
        try BenchmarkGate.requireBenchMode()
        let snippets = (0..<2_000).map { _ in
            SnippetModel(title: "Same", triggerKeyword: ":same", replacementText: "x")
        }
        let index = SnippetSearch.makeIndex(for: [SnippetGroup(name: "G", snippets: snippets)], includeDisabled: true)
        var best = Double.infinity
        for round in 0..<7 {
            SnippetSearch.invalidateIndexCache()
            best = min(best, BenchmarkGate.measure(warmup: 0, runs: 1) {
                _ = SnippetSearch.run(query: "same\(round % 2 == 0 ? "" : " ")", index: index)
            })
        }
        print(String(format: "  %-52@ %8.3f ms", "Q5 rank 2000 fully tied hits" as NSString, best))
        BenchmarkGate.recordMetric(
            id: "palette.q5_tied_ranking_2000",
            suite: "PaletteSearchBenchmarkTests",
            measuredMs: best,
            ceilingMs: 1_000
        )
        XCTAssertLessThan(best, 1_000)
    }

    func testQ6DigestHex() throws {
        try BenchmarkGate.requireBenchMode()
        let digest = SHA256.hash(data: Data("benchmark".utf8))
        let result = BenchmarkGate.interleaved(
            warmup: 0,
            rounds: 9,
            { for _ in 0..<20_000 { _ = digest.map { String(format: "%02x", $0) }.joined() } },
            { for _ in 0..<20_000 { _ = SnippetStore.hexString(of: digest) } }
        )
        report("Q6 digest hex x20k", result)
        BenchmarkGate.recordMetric(
            id: "palette.q6_digest_hex_20k",
            suite: "PaletteSearchBenchmarkTests",
            measuredMs: result.b,
            ceilingMs: 500
        )
        XCTAssertLessThan(result.b, result.a)
        XCTAssertLessThan(result.b, 500)
    }

    /// Alias-dense 2,000-snippet library (5 effective triggers per snippet): narrowing search
    /// over trigger aliases vs full rescan.
    func testQ7AliasDenseSearch2000() throws {
        try BenchmarkGate.requireBenchMode()
        let groups = aliasDenseLibrary(2_000)
        let typed = ["a1", "a12", "a12x", "a12x1", "a12x12"]
        let indexA = SnippetSearch.makeIndex(for: groups, includeDisabled: true)
        let indexB = SnippetSearch.makeIndex(for: groups, includeDisabled: true)
        let result = BenchmarkGate.interleaved(
            warmup: 0,
            rounds: 7,
            reset: { SnippetSearch.invalidateIndexCache() },
            {
                for query in typed {
                    _ = SnippetSearch.run(query: query + "z", index: indexB)
                    _ = SnippetSearch.run(query: query, index: indexA)
                }
            },
            {
                for query in typed { _ = SnippetSearch.run(query: query, index: indexB) }
            }
        )
        var pureA = Double.infinity
        for _ in 0..<7 {
            var total = 0.0
            for query in typed {
                SnippetSearch.invalidateIndexCache()
                total += BenchmarkGate.measure(warmup: 0, runs: 1) {
                    _ = SnippetSearch.run(query: query, index: indexA)
                }
            }
            pureA = min(pureA, total)
        }
        report("Q7 5-key alias-dense typing @2000, full scan vs narrowing", (pureA, result.b))
        BenchmarkGate.recordMetric(
            id: "palette.q7_alias_dense_search_2000",
            suite: "PaletteSearchBenchmarkTests",
            measuredMs: result.b,
            ceilingMs: 2_000
        )
        XCTAssertLessThan(result.b, pureA, "alias-dense narrowing must not be slower than rescanning")
        XCTAssertLessThan(result.b, 2_000, "ceiling for five alias-dense keystrokes at 2,000 snippets")
    }
}
