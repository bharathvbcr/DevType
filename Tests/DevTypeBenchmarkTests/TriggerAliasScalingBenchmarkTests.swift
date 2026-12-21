import BenchmarkTestSupport
import Foundation
import XCTest
@testable import ExpanderEngine

/// Dedicated benchmarks for secondary trigger alias fan-out up to `SnippetModel.maxTriggerAliases`
/// (16 aliases per snippet = 17 effective triggers per snippet) across `TriggerPrefixIndex`,
/// `SnippetStore.triggerConflicts`, `AbbreviationMatcher`, and `SnippetSearch`.
///
/// - Tier 1 tests run on every CI build with `DEVTYPE_BENCH` unset.
/// - Tier 2 tests require `DEVTYPE_BENCH=1` and emit `DEVTYPE_BENCH_RESULT` JSON metrics.
final class TriggerAliasScalingBenchmarkTests: XCTestCase {
    private enum Ceiling {
        static let prefixIndex500x16Ms: Double = 50
        static let conflicts500x16Ms: Double = 100
        static let matcher20k500x16Ms: Double = 60
        static let search500x16Ms: Double = 80
    }

    private static let benchmarkSuite = "TriggerAliasScalingBenchmarkTests"

    private static func makeAliasedLibrary(
        snippetCount: Int,
        aliasesPerSnippet: Int = SnippetModel.maxTriggerAliases
    ) -> [SnippetGroup] {
        let snippets = (0..<snippetCount).map { index in
            let aliases = (0..<aliasesPerSnippet).map { aliasIndex in
                ";s\(index)a\(aliasIndex)"
            }
            return SnippetModel(
                title: "Aliased Snippet \(index)",
                triggerKeyword: ";primary\(index)",
                triggerAliases: aliases,
                replacementText: "Replacement payload for snippet \(index)",
                isCaseSensitive: false,
                requireWordBoundary: true
            )
        }
        return [SnippetGroup(name: "Aliased", snippets: snippets)]
    }

    // MARK: - Tier 1: Always-on thread-CPU scaling checks

    func testAlgorithmicAliasFanOutPrefixIndexScalesSubQuadratically() {
        let base = Self.makeAliasedLibrary(snippetCount: 100)[0].snippets
        let scaled = Self.makeAliasedLibrary(snippetCount: 400)[0].snippets
        XCTAssertEqual(base[0].triggerAliases.count, SnippetModel.maxTriggerAliases)
        XCTAssertEqual(scaled[0].triggerAliases.count, SnippetModel.maxTriggerAliases)

        let growth = BenchmarkGate.growthMinimums(rounds: 5, base: base, scaled: scaled) { snippets in
            _ = TriggerPrefixIndex(snippets: snippets)
        }
        let ratio = growth.scaled / growth.base
        XCTAssertLessThan(
            ratio,
            10.0,
            "4x 16-alias snippet count must scale sub-quadratically for TriggerPrefixIndex (\(growth.base)s -> \(growth.scaled)s, ratio \(ratio)x)"
        )
    }

    func testAlgorithmicAliasFanOutConflictScanScalesSubQuadratically() {
        let base = Self.makeAliasedLibrary(snippetCount: 100)
        let scaled = Self.makeAliasedLibrary(snippetCount: 400)

        let growth = BenchmarkGate.growthMinimums(rounds: 5, base: base, scaled: scaled) { groups in
            _ = SnippetStore.triggerConflicts(in: groups)
        }
        let ratio = growth.scaled / growth.base
        XCTAssertLessThan(
            ratio,
            10.0,
            "4x 16-alias snippet count must scale sub-quadratically for triggerConflicts (\(growth.base)s -> \(growth.scaled)s, ratio \(ratio)x)"
        )
    }

    // MARK: - Tier 2: Release benchmark gate (DEVTYPE_BENCH=1)

    func testBenchAliasPrefixIndex500x16() throws {
        try BenchmarkGate.requireBenchMode()
        let snippets = Self.makeAliasedLibrary(snippetCount: 500)[0].snippets
        XCTAssertEqual(snippets.count, 500)
        XCTAssertEqual(snippets[0].triggerAliases.count, SnippetModel.maxTriggerAliases)

        BenchmarkGate.assertWithin(
            "TriggerPrefixIndex build @ 500 snippets x 16 aliases (8500 triggers)",
            metricID: "trigger_alias.prefix_index_500x16",
            suite: Self.benchmarkSuite,
            ceilingMs: Ceiling.prefixIndex500x16Ms,
            warmup: 1,
            runs: 5
        ) {
            let index = TriggerPrefixIndex(snippets: snippets)
            XCTAssertTrue(index.hasViableExtension(after: ";s499a1"))
        }
    }

    func testBenchAliasConflictScan500x16() throws {
        try BenchmarkGate.requireBenchMode()
        let groups = Self.makeAliasedLibrary(snippetCount: 500)

        BenchmarkGate.assertWithin(
            "triggerConflicts scan @ 500 snippets x 16 aliases (8500 triggers)",
            metricID: "trigger_alias.conflicts_500x16",
            suite: Self.benchmarkSuite,
            ceilingMs: Ceiling.conflicts500x16Ms,
            warmup: 1,
            runs: 5
        ) {
            _ = SnippetStore.triggerConflicts(in: groups)
        }
    }

    func testBenchAliasMatcher20kKeystrokes500x16() throws {
        try BenchmarkGate.requireBenchMode()
        let snippets = Self.makeAliasedLibrary(snippetCount: 500)[0].snippets
        let matcher = AbbreviationMatcher(snippets: snippets)
        let chars = Array("hello world typing prose with occasional ;s49x tokens ")

        BenchmarkGate.assertWithin(
            "AbbreviationMatcher x20k keystrokes @ 500 snippets x 16 aliases",
            metricID: "trigger_alias.matcher_20k_500x16",
            suite: Self.benchmarkSuite,
            ceilingMs: Ceiling.matcher20k500x16Ms,
            warmup: 1,
            runs: 5
        ) {
            for _ in 0..<20_000 {
                _ = matcher.match(characters: chars)
            }
        }
    }

    func testBenchAliasSearch500x16() throws {
        try BenchmarkGate.requireBenchMode()
        let groups = Self.makeAliasedLibrary(snippetCount: 500)
        let index = SnippetSearch.makeIndex(for: groups, includeDisabled: true)
        let queries = (0..<100).map { "s\($0 % 50)a\($0 % 16)" }

        BenchmarkGate.assertWithin(
            "SnippetSearch x100 queries @ 500 snippets x 16 aliases",
            metricID: "trigger_alias.search_500x16",
            suite: Self.benchmarkSuite,
            ceilingMs: Ceiling.search500x16Ms,
            warmup: 1,
            runs: 5
        ) {
            for query in queries {
                let hits = SnippetSearch.run(query: query, index: index, limit: 20)
                XCTAssertFalse(hits.isEmpty)
            }
        }
    }
}
