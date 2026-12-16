import BenchmarkTestSupport
import Foundation
import XCTest
@testable import ExpanderEngine

final class SnippetStoreAsyncMutationBenchmarkTests: XCTestCase {
    private func makeStore(snippets: [SnippetModel]) throws -> (SnippetStore, URL) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SnippetStoreAsyncMutationBenchmarkTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("snippets.json")
        let suite = "SnippetStoreAsyncMutationBenchmarkTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: dir)
        }
        let store = SnippetStore(
            location: SnippetStore.Location(fileURL: file, expectsExistingLibrary: false),
            deviceDefaults: defaults,
            localSupportDirectory: dir
        )
        let outcome = store.saveGroups([SnippetGroup(name: "General", snippets: snippets)])
        XCTAssertTrue(outcome.didSave)
        return (store, dir)
    }

    /// Benchmark verifying sub-millisecond main-thread dispatch time on a 2,000-snippet library.
    /// Set `DEVTYPE_BENCH=1` to run.
    func testAsyncMutationMainThreadDispatchUnder1msOn2000SnippetLibrary() throws {
        try BenchmarkGate.requireBenchMode()
        let snippets = (0..<2_000).map { idx in
            SnippetModel(
                title: "Snippet \(idx)",
                triggerKeyword: ":s\(idx)",
                replacementText: "Replacement payload for snippet \(idx)"
            )
        }
        let (store, _) = try makeStore(snippets: snippets)

        let iterations = 10
        let syncStart = CFAbsoluteTimeGetCurrent()
        for i in 0..<iterations {
            _ = store.mutateGroups { groups in
                groups[0].snippets[i].enabled.toggle()
                return true
            }
        }
        let syncPerOpMs = ((CFAbsoluteTimeGetCurrent() - syncStart) / Double(iterations)) * 1_000.0

        let done = expectation(description: "async benchmark mutations")
        done.expectedFulfillmentCount = iterations
        let asyncDispatchStart = CFAbsoluteTimeGetCurrent()
        for i in 0..<iterations {
            store.mutateGroupsAsync({ groups in
                groups[0].snippets[i].enabled.toggle()
                return true
            }) { _ in
                done.fulfill()
            }
        }
        let asyncDispatchPerOpMs = ((CFAbsoluteTimeGetCurrent() - asyncDispatchStart) / Double(iterations)) * 1_000.0

        wait(for: [done], timeout: 30)
        BenchmarkGate.recordMetric(
            id: "snippet_store.async_dispatch_2000",
            suite: "SnippetStoreAsyncMutationTests",
            measuredMs: asyncDispatchPerOpMs,
            ceilingMs: 1.0
        )
        XCTAssertLessThan(
            asyncDispatchPerOpMs,
            1.0,
            "Main-thread dispatch must stay under 1 ms (sync baseline was \(String(format: "%.2f", syncPerOpMs)) ms)"
        )
    }
}
