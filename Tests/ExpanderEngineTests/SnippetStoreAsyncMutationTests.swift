import BenchmarkTestSupport
import Foundation
import XCTest
@testable import ExpanderEngine

final class SnippetStoreAsyncMutationTests: XCTestCase {
    private func makeStore(snippets: [SnippetModel]) throws -> (SnippetStore, URL) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SnippetStoreAsyncMutationTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("snippets.json")
        let suite = "SnippetStoreAsyncMutationTests.\(UUID().uuidString)"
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

    func testMutateGroupsAsyncRunsOffMainAndDeliversListenersAndCompletionOnMainWithoutRmwLock() throws {
        let initial = SnippetModel(title: "One", triggerKeyword: ":one", replacementText: "one")
        let (store, _) = try makeStore(snippets: [initial])

        var mutationRanOffMain = false
        var listenerRanOnMain = false
        var groupListenerRanOnMain = false
        var rmwLockWasFreeInListener = false
        var events: [String] = []

        let listenerDone = expectation(description: "snippet listener delivered on main")
        let groupListenerDone = expectation(description: "group listener delivered on main")
        let completionDone = expectation(description: "mutation completion delivered on main")

        var armed = false
        let snippetToken = store.addListener { _ in
            guard armed else { return }
            listenerRanOnMain = Thread.isMainThread
            rmwLockWasFreeInListener = store.loadCurrentSecrets() != nil
            events.append("snippetListener")
            listenerDone.fulfill()
        }
        let groupToken = store.addGroupListener { _ in
            guard armed else { return }
            groupListenerRanOnMain = Thread.isMainThread
            events.append("groupListener")
            groupListenerDone.fulfill()
        }
        armed = true
        defer {
            store.removeListener(token: snippetToken)
            store.removeListener(token: groupToken)
        }

        store.mutateGroupsAsync({ groups in
            mutationRanOffMain = !Thread.isMainThread
            groups[0].snippets[0].enabled.toggle()
            return true
        }) { result in
            XCTAssertTrue(Thread.isMainThread, "completion must run on main thread")
            events.append("completion")
            guard case let .saved(before, after) = result else {
                XCTFail("Expected .saved, got \(result)")
                completionDone.fulfill()
                return
            }
            XCTAssertTrue(before[0].snippets[0].enabled)
            XCTAssertFalse(after[0].snippets[0].enabled)
            completionDone.fulfill()
        }

        wait(for: [listenerDone, groupListenerDone, completionDone], timeout: 5)
        XCTAssertTrue(mutationRanOffMain, "mutateGroupsAsync must run off the main thread")
        XCTAssertTrue(listenerRanOnMain, "snippet listeners must run on the main thread")
        XCTAssertTrue(groupListenerRanOnMain, "group listeners must run on the main thread")
        XCTAssertTrue(rmwLockWasFreeInListener, "rmwLock must be released before listeners fire")
        XCTAssertEqual(events.last, "completion", "store listeners must fire before completion")
    }

    func testMutateGroupsAsyncPreservesUnchangedRejectedAndRefusedOutcomes() throws {
        let initial = SnippetModel(title: "One", triggerKeyword: ":one", replacementText: "one")
        let (store, _) = try makeStore(snippets: [initial])

        let unchangedExp = expectation(description: "unchanged")
        store.mutateGroupsAsync({ _ in true }) { result in
            XCTAssertTrue(Thread.isMainThread)
            if case .unchanged = result {
                unchangedExp.fulfill()
            } else {
                XCTFail("Expected .unchanged, got \(result)")
            }
        }

        let rejectedExp = expectation(description: "rejected")
        store.mutateGroupsAsync({ _ in false }) { result in
            XCTAssertTrue(Thread.isMainThread)
            if case .rejected = result {
                rejectedExp.fulfill()
            } else {
                XCTFail("Expected .rejected, got \(result)")
            }
        }

        wait(for: [unchangedExp, rejectedExp], timeout: 5)

        // Simulate external modification to trigger .refused(.blockedByRemoteChange)
        let externalPayload = try JSONEncoder().encode(
            SnippetDocument(groups: [
                SnippetGroup(name: "External", snippets: [
                    SnippetModel(title: "Ext", triggerKeyword: ":ext", replacementText: "ext")
                ])
            ])
        )
        try externalPayload.write(to: store.activeLocationURL, options: .atomic)

        let refusedExp = expectation(description: "refused")
        let failureListenerExp = expectation(description: "save failure listener on main")
        let failureToken = store.addSaveFailureListener { outcome in
            guard outcome == .blockedByRemoteChange else { return }
            XCTAssertTrue(Thread.isMainThread, "saveFailureListeners must run on the main thread")
            failureListenerExp.fulfill()
        }
        defer { store.removeListener(token: failureToken) }

        store.mutateGroupsAsync({ groups in
            groups[0].snippets[0].title = "Local edit"
            return true
        }) { result in
            XCTAssertTrue(Thread.isMainThread)
            if case .refused(.blockedByRemoteChange) = result {
                refusedExp.fulfill()
            } else {
                XCTFail("Expected .refused(.blockedByRemoteChange), got \(result)")
            }
        }

        wait(for: [refusedExp, failureListenerExp], timeout: 5)
    }

    func testReplaceGroupsAsyncRestoresExpectedSnapshotAndRejectsStaleSnapshot() throws {
        let initial = SnippetModel(title: "One", triggerKeyword: ":one", replacementText: "one")
        let (store, _) = try makeStore(snippets: [initial])

        let before = store.loadGroups()
        guard case let .saved(_, after) = store.mutateGroups({ groups in
            groups[0].snippets[0].title = "Updated"
            return true
        }) else {
            return XCTFail("Expected initial edit to save")
        }

        let staleExp = expectation(description: "stale replace rejected")
        store.replaceGroupsAsync(ifCurrent: before, with: before) { result in
            XCTAssertTrue(Thread.isMainThread)
            if case .rejected = result {
                staleExp.fulfill()
            } else {
                XCTFail("Expected .rejected for stale snapshot, got \(result)")
            }
        }

        let restoreExp = expectation(description: "valid replace saved")
        store.replaceGroupsAsync(ifCurrent: after, with: before) { result in
            XCTAssertTrue(Thread.isMainThread)
            if case .saved = result {
                restoreExp.fulfill()
            } else {
                XCTFail("Expected .saved for matching snapshot, got \(result)")
            }
        }

        wait(for: [staleExp, restoreExp], timeout: 5)
        XCTAssertEqual(store.loadGroups()[0].snippets[0].title, "One")
    }

    func testMutateGroupsAsyncSerializesFIFOOnMutationQueue() throws {
        let initial = SnippetModel(title: "0", triggerKeyword: ":n", replacementText: "0")
        let (store, _) = try makeStore(snippets: [initial])

        var observedTitles: [String] = []
        let allDone = expectation(description: "all 5 mutations completed")
        allDone.expectedFulfillmentCount = 5

        for step in 1...5 {
            store.mutateGroupsAsync({ groups in
                groups[0].snippets[0].title = "\(step)"
                return true
            }) { result in
                if case let .saved(_, after) = result {
                    observedTitles.append(after[0].snippets[0].title)
                }
                allDone.fulfill()
            }
        }

        wait(for: [allDone], timeout: 5)
        XCTAssertEqual(observedTitles, ["1", "2", "3", "4", "5"])
        XCTAssertEqual(store.loadGroups()[0].snippets[0].title, "5")
    }

    /// Tier 1 always-on relative check (no `DEVTYPE_BENCH`): verifies async mutation enqueue on
    /// the calling thread uses strictly less thread CPU time than synchronous save+hash+write.
    func testAlgorithmicAsyncMutationDispatchBeatsSyncMutation() throws {
        let snippets = (0..<500).map { idx in
            SnippetModel(
                title: "Snippet \(idx)",
                triggerKeyword: ":s\(idx)",
                replacementText: "Replacement payload for snippet \(idx)"
            )
        }
        let (store, _) = try makeStore(snippets: snippets)

        let rounds = 5
        var bestSyncMs = Double.infinity
        var bestAsyncMs = Double.infinity
        for round in 0..<rounds {
            let syncMs = BenchmarkGate.threadCPUMilliseconds {
                _ = store.mutateGroups { groups in
                    groups[0].snippets[round].enabled.toggle()
                    return true
                }
            }
            bestSyncMs = min(bestSyncMs, syncMs)

            let done = expectation(description: "async algorithmic round \(round)")
            let asyncMs = BenchmarkGate.threadCPUMilliseconds {
                store.mutateGroupsAsync(
                    { groups in
                        groups[0].snippets[round].enabled.toggle()
                        return true
                    },
                    completion: { _ in
                        done.fulfill()
                    }
                )
            }
            bestAsyncMs = min(bestAsyncMs, asyncMs)
            wait(for: [done], timeout: 10)
        }

        XCTAssertLessThan(
            bestAsyncMs,
            bestSyncMs,
            "async dispatch thread CPU (\(bestAsyncMs) ms) must beat synchronous save (\(bestSyncMs) ms)"
        )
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
