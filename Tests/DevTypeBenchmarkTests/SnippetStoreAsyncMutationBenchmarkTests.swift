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
            }, completion: { _ in
                done.fulfill()
            })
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

    private func makeDirectoryStore(groups: [SnippetGroup]) throws -> (SnippetStore, URL) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SnippetStoreAsyncMutationDirBench-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let seedFile = dir.appendingPathComponent("snippets.json")
        let suite = "SnippetStoreAsyncMutationDirBench.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: dir)
        }
        let seedStore = SnippetStore(
            location: SnippetStore.Location(fileURL: seedFile, expectsExistingLibrary: false),
            deviceDefaults: defaults,
            localSupportDirectory: dir,
            watcherFactory: { _ in nil }
        )
        XCTAssertTrue(seedStore.saveGroups(groups).didSave)
        let packageURL = dir.appendingPathComponent("Library.devtype", isDirectory: true)
        let migration = seedStore.migrateToDirectoryLibrary(at: packageURL)
        XCTAssertTrue(migration.success, migration.message ?? "Per-group migration failed")
        XCTAssertTrue(LibraryDirectoryFormat.isDirectoryLibrary(at: packageURL))
        let dirStore = SnippetStore(
            location: SnippetStore.Location(fileURL: packageURL, expectsExistingLibrary: true),
            deviceDefaults: defaults,
            localSupportDirectory: dir,
            watcherFactory: { _ in nil }
        )
        return (dirStore, packageURL)
    }

    /// Benchmark verifying sub-millisecond main-thread dispatch time on a 2,000-snippet
    /// per-group `LibraryDirectoryFormat` library (10 groups × 200 snippets).
    /// Set `DEVTYPE_BENCH=1` to run.
    func testAsyncMutationMainThreadDispatchUnder1msOn2000SnippetDirectoryLibrary() throws {
        try BenchmarkGate.requireBenchMode()
        let groups: [SnippetGroup] = (0..<10).map { groupIdx in
            let snippets = (0..<200).map { idx in
                let globalIdx = groupIdx * 200 + idx
                return SnippetModel(
                    title: "Snippet \(globalIdx)",
                    triggerKeyword: ":d\(globalIdx)",
                    replacementText: "Replacement payload for directory snippet \(globalIdx)"
                )
            }
            return SnippetGroup(name: "Group \(groupIdx)", snippets: snippets)
        }
        let (store, _) = try makeDirectoryStore(groups: groups)

        let iterations = 10
        let syncStart = CFAbsoluteTimeGetCurrent()
        for i in 0..<iterations {
            _ = store.mutateGroups { current in
                current[0].snippets[i].enabled.toggle()
                return true
            }
        }
        let syncPerOpMs = ((CFAbsoluteTimeGetCurrent() - syncStart) / Double(iterations)) * 1_000.0

        let done = expectation(description: "async directory benchmark mutations")
        done.expectedFulfillmentCount = iterations
        let asyncDispatchStart = CFAbsoluteTimeGetCurrent()
        for i in 0..<iterations {
            store.mutateGroupsAsync({ current in
                current[0].snippets[i].enabled.toggle()
                return true
            }, completion: { _ in
                done.fulfill()
            })
        }
        let asyncDispatchPerOpMs = ((CFAbsoluteTimeGetCurrent() - asyncDispatchStart) / Double(iterations)) * 1_000.0

        wait(for: [done], timeout: 30)
        BenchmarkGate.recordMetric(
            id: "snippet_store.async_dispatch_directory_2000",
            suite: "SnippetStoreAsyncMutationTests",
            measuredMs: asyncDispatchPerOpMs,
            ceilingMs: 1.0
        )
        XCTAssertLessThan(
            asyncDispatchPerOpMs,
            1.0,
            "Directory main-thread dispatch must stay under 1 ms (sync baseline was \(String(format: "%.2f", syncPerOpMs)) ms)"
        )
    }
}
