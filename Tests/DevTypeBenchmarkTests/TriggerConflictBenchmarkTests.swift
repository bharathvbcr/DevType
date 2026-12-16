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
            wholeMs / max(singleMs, 0.0001)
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
}
