import XCTest
@testable import ExpanderEngine

final class MacroCounterPersistenceTests: XCTestCase {
    private final class ObservedDefaults: UserDefaults {
        var beforeCounterSet: (([String: Int]) -> Void)?

        override func set(_ value: Any?, forKey defaultName: String) {
            if defaultName == "testCounters", let counters = value as? [String: Int] {
                beforeCounterSet?(counters)
            }
            super.set(value, forKey: defaultName)
        }
    }

    func testPersistentSnapshotsCannotCommitOutOfOrder() throws {
        let suite = "devtype.counter.order.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(ObservedDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = MacroCounterStore(defaults: defaults, defaultsKey: "testCounters")
        let firstWrite = DispatchSemaphore(value: 0)
        let releaseFirst = DispatchSemaphore(value: 0)
        let secondDone = DispatchSemaphore(value: 0)
        let done = expectation(description: "both counter mutations")
        done.expectedFulfillmentCount = 2
        defaults.beforeCounterSet = { values in
            if values["x"] == 1 {
                firstWrite.signal()
                _ = releaseFirst.wait(timeout: .now() + 10)
            }
        }
        DispatchQueue.global().async { store.advance("x"); done.fulfill() }
        XCTAssertEqual(firstWrite.wait(timeout: .now() + 10), .success)
        DispatchQueue.global().async { store.advance("x"); secondDone.signal(); done.fulfill() }
        _ = secondDone.wait(timeout: .now() + 0.1)
        releaseFirst.signal()
        wait(for: [done], timeout: 10)
        XCTAssertEqual(store.value(for: "x"), 2)
        XCTAssertEqual(defaults.dictionary(forKey: "testCounters")?["x"] as? Int, 2)
        XCTAssertEqual(MacroCounterStore(defaults: defaults, defaultsKey: "testCounters").value(for: "x"), 2)
    }

    func testPersistenceDoesNotHoldTheValueReadLockAcrossDefaultsCallbacks() throws {
        let suite = "devtype.counter.callback.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(ObservedDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = MacroCounterStore(defaults: defaults, defaultsKey: "testCounters")
        defaults.beforeCounterSet = { _ in
            let readDone = DispatchSemaphore(value: 0)
            DispatchQueue.global().async { _ = store.value(for: "x"); readDone.signal() }
            XCTAssertEqual(readDone.wait(timeout: .now() + 0.2), .success,
                           "Preference observers must be able to read counters during persistence")
        }
        XCTAssertEqual(store.advance("x"), 1)
    }

    func testSetResetAndAdvancePersistOneCoherentSnapshot() throws {
        let suite = "devtype.counter.all.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = MacroCounterStore(defaults: defaults, defaultsKey: "testCounters")
        DispatchQueue.concurrentPerform(iterations: 100) { index in
            if index.isMultiple(of: 3) { store.set("x", to: index) }
            else if index.isMultiple(of: 5) { store.resetAll() }
            else { store.advance("x") }
        }
        let reopened = MacroCounterStore(defaults: defaults, defaultsKey: "testCounters")
        XCTAssertEqual(reopened.value(for: "x"), store.value(for: "x"))
        store.reset("x")
        XCTAssertEqual(MacroCounterStore(defaults: defaults, defaultsKey: "testCounters").value(for: "x"), 0)
    }

    func testReloadFromDefaultsRefreshesInMemoryWithoutPostingNotification() throws {
        let suite = "devtype.counter.reload.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = MacroCounterStore(defaults: defaults)
        var notificationCount = 0
        let token = NotificationCenter.default.addObserver(
            forName: .devTypePreferencesChanged,
            object: nil,
            queue: nil
        ) { _ in
            notificationCount += 1
        }
        defer { NotificationCenter.default.removeObserver(token) }

        defaults.set(["Invoice": 9, "ticket": 3], forKey: MacroCounterStore.defaultDefaultsKey)
        store.reloadFromDefaults()

        XCTAssertEqual(store.value(for: "invoice"), 9)
        XCTAssertEqual(store.value(for: "ticket"), 3)
        XCTAssertEqual(notificationCount, 0)
    }

    /// Counter mutations run on the expansion path. They must not post the app-wide
    /// `.devTypePreferencesChanged` (menu rebuilds, Home refresh, secret reload, a synchronous
    /// package write per expansion); a burst coalesces into one `.devTypeMacroCountersChanged`
    /// posted off the calling thread, observed after the last value was persisted.
    func testLocalMutationsPostOneCoalescedCountersNotificationAndNoPreferencesChanged() throws {
        let suite = "devtype.counter.notify.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = MacroCounterStore(defaults: defaults, changeNotificationDelay: 0.2)
        let observationLock = NSLock()
        var preferencesChangedCount = 0
        var countersChangedValues: [Int] = []
        var postedOnCallingThread = false
        let callingThread = Thread.current
        let prefsToken = NotificationCenter.default.addObserver(
            forName: .devTypePreferencesChanged,
            object: nil,
            queue: nil
        ) { _ in
            observationLock.lock()
            preferencesChangedCount += 1
            observationLock.unlock()
        }
        let countersPosted = expectation(description: "coalesced counters notification")
        let countersToken = NotificationCenter.default.addObserver(
            forName: .devTypeMacroCountersChanged,
            object: store,
            queue: nil
        ) { _ in
            observationLock.lock()
            countersChangedValues.append(store.value(for: "x"))
            if Thread.current == callingThread { postedOnCallingThread = true }
            observationLock.unlock()
            countersPosted.fulfill()
        }
        defer {
            NotificationCenter.default.removeObserver(prefsToken)
            NotificationCenter.default.removeObserver(countersToken)
        }

        for _ in 0..<50 { store.advance("x") }
        store.set("x", to: 10)
        store.reset("x")
        store.advance("x", by: 7)

        wait(for: [countersPosted], timeout: 10)
        // Leave time for a second (wrong) post before asserting there was only one.
        Thread.sleep(forTimeInterval: 0.4)
        observationLock.lock()
        defer { observationLock.unlock() }
        XCTAssertEqual(preferencesChangedCount, 0)
        XCTAssertEqual(countersChangedValues, [7])
        XCTAssertFalse(postedOnCallingThread)
    }

    func testSyncedPreferencesStoreSyncsMacroCountersWithoutNotificationLoop() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("DevTypeCounterSync-\(UUID().uuidString)", isDirectory: true)
        let localA = root.appendingPathComponent("local-a", isDirectory: true)
        let localB = root.appendingPathComponent("local-b", isDirectory: true)
        let pkg = root.appendingPathComponent("Synced.devtype", isDirectory: true)
        try FileManager.default.createDirectory(at: localA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: localB, withIntermediateDirectories: true)
        try LibraryPackage.ensurePackageStructure(at: pkg)
        defer { try? FileManager.default.removeItem(at: root) }

        let suiteA = "devtype.counter.syncA.\(UUID().uuidString)"
        let suiteB = "devtype.counter.syncB.\(UUID().uuidString)"
        let defaultsA = try XCTUnwrap(UserDefaults(suiteName: suiteA))
        let defaultsB = try XCTUnwrap(UserDefaults(suiteName: suiteB))
        defer {
            defaultsA.removePersistentDomain(forName: suiteA)
            defaultsB.removePersistentDomain(forName: suiteB)
        }

        let countersA = MacroCounterStore(defaults: defaultsA, changeNotificationDelay: 0.05)
        let prefsA = SyncedPreferencesStore(defaults: defaultsA, localDirectory: localA, counterStore: countersA)
        prefsA.adoptLibraryDirectory(pkg, migrateExisting: true)

        // A local counter mutation posts the coalesced counters notification, and only that
        // notification carries the counters into preferences.json.
        let countersSynced = expectation(
            forNotification: .devTypeMacroCountersChanged,
            object: countersA,
            handler: nil
        )
        countersA.advance("invoice", by: 5)
        wait(for: [countersSynced], timeout: 10)
        var writtenSnapshot: SyncedPreferencesSnapshot?
        let deadline = Date().addingTimeInterval(3)
        repeat {
            if let prefsData = try? LibraryPackage.coordinatedReadMember(
                   at: LibraryPackage.preferencesFileURL(in: pkg),
                   maxBytes: LibraryPackage.maxSidecarBytes
               ), let decoded = try? SyncedPreferencesStore.decodeSnapshot(from: prefsData),
               decoded.macroCounters != nil {
                writtenSnapshot = decoded
                break
            }
            Thread.sleep(forTimeInterval: 0.02)
        } while Date() < deadline
        XCTAssertEqual(writtenSnapshot?.macroCounters, ["invoice": 5])

        // Applying remote snapshot on Mac B updates defaults and in-memory MacroCounterStore
        // without posting .devTypePreferencesChanged (avoiding notification loops).
        let countersB = MacroCounterStore(defaults: defaultsB)
        let prefsB = SyncedPreferencesStore(defaults: defaultsB, localDirectory: localB, counterStore: countersB)
        var applyNotifications = 0
        let token = NotificationCenter.default.addObserver(
            forName: .devTypePreferencesChanged,
            object: nil,
            queue: nil
        ) { _ in
            applyNotifications += 1
        }
        defer { NotificationCenter.default.removeObserver(token) }

        prefsB.adoptLibraryDirectory(pkg, migrateExisting: false)
        XCTAssertEqual(countersB.value(for: "invoice"), 5)
        XCTAssertEqual(
            defaultsB.dictionary(forKey: MacroCounterStore.defaultDefaultsKey) as? [String: Int],
            ["invoice": 5]
        )
        XCTAssertEqual(applyNotifications, 0)
    }

}
