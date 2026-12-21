import BenchmarkTestSupport
import XCTest
@testable import ExpanderEngine

final class TriggerConflictBenchmarkTests: XCTestCase {
    func testSingleCandidateBenchmarkOutperformsWholeLibraryScan() throws {
        try BenchmarkGate.requireBenchMode()

        let snippets = (0..<2_000).map { index in
            SnippetModel(
                title: "Snippet \(index)",
                triggerKeyword: ";trigger\(index)",
                replacementText: "Replacement \(index)",
                isCaseSensitive: false,
                requireWordBoundary: true
            )
        }
        let groups = [SnippetGroup(name: "All", snippets: snippets)]
        let candidate = SnippetModel(
            title: "Draft",
            triggerKeyword: ";newtrigger",
            replacementText: "Draft"
        )

        let (singleMs, wholeMs) = BenchmarkGate.interleaved(
            warmup: 1,
            rounds: 5,
            {
                _ = SnippetStore.triggerConflict(for: candidate, excludingID: nil, in: groups)
            },
            {
                var probe = groups
                probe[0].snippets.append(candidate)
                _ = SnippetStore.triggerConflicts(in: probe).first { $0.snippetIDs.contains(candidate.id) }
            }
        )

        print(String(
            format: "BENCH triggerConflict(single) @ 2000: %.3f ms vs triggerConflicts(whole): %.3f ms (%.1fx faster)",
            singleMs,
            wholeMs,
            wholeMs / max(singleMs, 0.0_001)
        ))
        BenchmarkGate.recordMetric(
            id: "trigger_conflict.single_candidate_2000",
            suite: "TriggerConflictTests",
            measuredMs: singleMs,
            ceilingMs: 25.0
        )
        XCTAssertLessThan(
            singleMs,
            wholeMs,
            "Single-candidate conflict check (\(singleMs) ms) should beat whole-library scan (\(wholeMs) ms)"
        )
    }

    func testSingleCandidateAliasDenseBenchmarkOutperformsWholeLibraryScan() throws {
        try BenchmarkGate.requireBenchMode()

        let snippets = (0..<2_000).map { index in
            SnippetModel(
                title: "Alias Snippet \(index)",
                triggerKeyword: ";trigger\(index)",
                triggerAliases: [
                    ";alias\(index)a",
                    ";alias\(index)b",
                    ";alias\(index)c",
                    ";alias\(index)d"
                ],
                replacementText: "Replacement \(index)",
                isCaseSensitive: false,
                requireWordBoundary: true
            )
        }
        let groups = [SnippetGroup(name: "All", snippets: snippets)]
        let candidate = SnippetModel(
            title: "Alias Draft",
            triggerKeyword: ";newtrigger",
            triggerAliases: [";newalias1", ";newalias2", ";newalias3", ";newalias4"],
            replacementText: "Draft"
        )

        let (singleMs, wholeMs) = BenchmarkGate.interleaved(
            warmup: 1,
            rounds: 5,
            {
                _ = SnippetStore.triggerConflict(for: candidate, excludingID: nil, in: groups)
            },
            {
                var probe = groups
                probe[0].snippets.append(candidate)
                _ = SnippetStore.triggerConflicts(in: probe).first { $0.snippetIDs.contains(candidate.id) }
            }
        )

        print(String(
            format: "BENCH triggerConflict(single, alias-dense) @ 2000: %.3f ms vs triggerConflicts(whole): %.3f ms (%.1fx faster)",
            singleMs,
            wholeMs,
            wholeMs / max(singleMs, 0.0_001)
        ))
        BenchmarkGate.recordMetric(
            id: "trigger_conflict.single_candidate_alias_dense_2000",
            suite: "TriggerConflictTests",
            measuredMs: singleMs,
            ceilingMs: 40.0
        )
        XCTAssertLessThan(
            singleMs,
            wholeMs,
            "Alias-dense single-candidate conflict check (\(singleMs) ms) should beat whole-library scan (\(wholeMs) ms)"
        )
        XCTAssertLessThan(singleMs, 40.0)
    }
}
