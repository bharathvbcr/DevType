import XCTest
@testable import ExpanderEngine

final class ConflictAdoptionRegressionTests: XCTestCase {
    func testRemoteResolutionMustActuallyDecodeAndAdoptTheSelectedCandidate() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = "devtype.conflict.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let file = root.appendingPathComponent("snippets.json")
        let store = SnippetStore(location: .init(fileURL: file, expectsExistingLibrary: false),
                                 deviceDefaults: defaults, localSupportDirectory: root)
        let good = [SnippetGroup(name: "Preserve", snippets: [SnippetModel(
            title: "local", triggerKeyword: ";local", replacementText: "keep me"
        )])]
        XCTAssertTrue(store.saveGroups(good).didSave)
        for invalid in [Data("not json".utf8), Data(), Data("{\"schemaVersion\":999,\"groups\":[]}".utf8)] {
            try invalid.write(to: file, options: .atomic)
            XCTAssertFalse(store.resolveConflictsKeepingRemote())
            XCTAssertEqual(store.loadGroups(), good)
            XCTAssertEqual(try Data(contentsOf: file), invalid)
        }
        try FileManager.default.removeItem(at: file)
        XCTAssertFalse(store.resolveConflictsKeepingRemote())
        XCTAssertEqual(store.loadGroups(), good)
    }

    func testFreshStoreLoadsVerifiedLocalRemoteAndEmptyAdoption() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("snippets.json")
        let store = SnippetStore(location: .init(fileURL: file, expectsExistingLibrary: false), localSupportDirectory: root)
        let groups = [SnippetGroup(name: "Local", snippets: [SnippetModel(title: "local", triggerKeyword: ";local", replacementText: "chosen")])]
        XCTAssertTrue(store.saveGroups(groups).didSave)
        try Data("invalid current file".utf8).write(to: file, options: .atomic)
        XCTAssertTrue(store.resolveConflicts(keeping: .local).didAdopt)
        let fresh = SnippetStore(location: .init(fileURL: file, expectsExistingLibrary: true), localSupportDirectory: root)
        XCTAssertEqual(fresh.loadGroups(), groups)
        try JSONEncoder().encode(SnippetDocument(groups: [])).write(to: file, options: .atomic)
        XCTAssertTrue(store.resolveConflicts(keeping: .remote).didAdopt)
        XCTAssertEqual(store.loadGroups(), [])
        XCTAssertEqual(SnippetStore(location: .init(fileURL: file, expectsExistingLibrary: true), localSupportDirectory: root).loadGroups(), [])
    }

    /// Registration snapshots immediately; resolve then notifies again on main after the
    /// mutation lock is released. That is the live conflict-observer path — not a leftover
    /// synchronous setter.
    func testResolveConflictsNotifiesConflictListenersOnMain() {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("snippets.json")
        let store = SnippetStore(
            location: .init(fileURL: file, expectsExistingLibrary: false),
            localSupportDirectory: root
        )
        let notified = expectation(description: "conflict listener after resolve")
        var snapshots = 0
        _ = store.addConflictListener { _ in
            snapshots += 1
            if snapshots == 2 {
                XCTAssertTrue(Thread.isMainThread)
                notified.fulfill()
            }
        }
        XCTAssertEqual(snapshots, 1, "addConflictListener must snapshot the current conflicts immediately")
        _ = store.resolveConflicts(keeping: .local)
        wait(for: [notified], timeout: 10)
        XCTAssertEqual(snapshots, 2)
    }

    func testMultiVersionICloudMergeFoldsAllVersionsAndRemovesAfterVerifiedAdoption() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("snippets.json")
        let store = SnippetStore(
            location: .init(fileURL: file, expectsExistingLibrary: false),
            localSupportDirectory: root,
            watcherFactory: { _ in nil }
        )

        let groupID = UUID()
        let sharedID = UUID()
        let localSnippet = SnippetModel(
            title: "Local",
            triggerKeyword: ";local",
            replacementText: "local text",
            updatedAt: Date(timeIntervalSince1970: 100)
        )
        let localGroups = [SnippetGroup(id: groupID, name: "Shared", snippets: [localSnippet])]
        XCTAssertTrue(store.saveGroups(localGroups).didSave)

        let mac1URL = root.appendingPathComponent("icloud-v1.json")
        let mac2URL = root.appendingPathComponent("icloud-v2.json")
        let mac3URL = root.appendingPathComponent("icloud-v3.json")

        let mac1Doc = SnippetDocument(groups: [
            SnippetGroup(id: groupID, name: "Shared", snippets: [
                localSnippet,
                SnippetModel(title: "Mac1", triggerKeyword: ";m1", replacementText: "from mac1", updatedAt: Date(timeIntervalSince1970: 110)),
                SnippetModel(id: sharedID, title: "Shared", triggerKeyword: ";sh", replacementText: "v1 text", updatedAt: Date(timeIntervalSince1970: 120))
            ])
        ])
        let mac2Doc = SnippetDocument(groups: [
            SnippetGroup(id: groupID, name: "Shared", snippets: [
                localSnippet,
                SnippetModel(title: "Mac2", triggerKeyword: ";m2", replacementText: "from mac2", updatedAt: Date(timeIntervalSince1970: 210)),
                SnippetModel(id: sharedID, title: "Shared", triggerKeyword: ";sh", replacementText: "v2 text", updatedAt: Date(timeIntervalSince1970: 220))
            ])
        ])
        let mac3Doc = SnippetDocument(groups: [
            SnippetGroup(id: groupID, name: "Shared", snippets: [
                localSnippet,
                SnippetModel(title: "Mac3", triggerKeyword: ";m3", replacementText: "from mac3", updatedAt: Date(timeIntervalSince1970: 310)),
                SnippetModel(id: sharedID, title: "Shared", triggerKeyword: ";sh", replacementText: "v3 text", updatedAt: Date(timeIntervalSince1970: 320))
            ])
        ])
        let encoder = JSONEncoder()
        try encoder.encode(mac1Doc).write(to: mac1URL, options: .atomic)
        try encoder.encode(mac2Doc).write(to: mac2URL, options: .atomic)
        try encoder.encode(mac3Doc).write(to: mac3URL, options: .atomic)

        var removedURLs: [URL] = []
        var activeURLs: [(url: URL, date: Date, device: String)] = [
            (mac3URL, Date(timeIntervalSince1970: 300), "Mac 3"),
            (mac1URL, Date(timeIntervalSince1970: 100), "Mac 1"),
            (mac2URL, Date(timeIntervalSince1970: 200), "Mac 2")
        ]
        store.iCloudConflictVersionsProvider = { target in
            guard target.standardizedFileURL == file.standardizedFileURL else { return [] }
            return activeURLs.map { entry in
                SnippetStore.CapturedICloudVersion(
                    url: entry.url,
                    modificationDate: entry.date,
                    deviceName: entry.device,
                    remove: {
                        // Live file must already hold the adopted merged content before any removal.
                        let liveDoc = try SnippetStore.decodeDocument(from: Data(contentsOf: file))
                        let liveTriggers = Set(liveDoc.snippets.map(\.triggerKeyword))
                        XCTAssertTrue(liveTriggers.isSuperset(of: [";local", ";m1", ";m2", ";m3", ";sh"]))
                        removedURLs.append(entry.url)
                        activeURLs.removeAll { $0.url == entry.url }
                        try FileManager.default.removeItem(at: entry.url)
                    }
                )
            }
        }

        // Preview diff must reflect additions from all 3 conflict versions.
        let diff = try XCTUnwrap(store.previewConflictDiff())
        let addedTriggers = Set(diff.allChanges.filter { $0.kind == .added }.map(\.triggerKeyword))
        XCTAssertEqual(addedTriggers, [";m1", ";m2", ";m3", ";sh"])

        let outcome = store.resolveConflicts(keeping: .merge)
        guard case .adopted = outcome else {
            return XCTFail("Expected .adopted, got \(outcome)")
        }
        XCTAssertEqual(removedURLs.count, 3)
        XCTAssertTrue(store.unresolvedConflicts().isEmpty)

        let mergedSnippets = store.loadGroups().flatMap(\.snippets)
        XCTAssertEqual(Set(mergedSnippets.map(\.triggerKeyword)), [";local", ";m1", ";m2", ";m3", ";sh"])
        XCTAssertEqual(mergedSnippets.first(where: { $0.id == sharedID })?.replacementText, "v3 text")
    }

    func testMultiVersionICloudRemoteFoldsAllVersionsChronologically() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("snippets.json")
        let store = SnippetStore(
            location: .init(fileURL: file, expectsExistingLibrary: false),
            localSupportDirectory: root,
            watcherFactory: { _ in nil }
        )

        let groupID = UUID()
        let sharedID = UUID()
        let localGroups = [SnippetGroup(id: groupID, name: "Work", snippets: [
            SnippetModel(title: "LocalOnly", triggerKeyword: ";local", replacementText: "drop me")
        ])]
        XCTAssertTrue(store.saveGroups(localGroups).didSave)

        let v1URL = root.appendingPathComponent("remote-1.json")
        let v2URL = root.appendingPathComponent("remote-2.json")
        let v3URL = root.appendingPathComponent("remote-3.json")

        let encoder = JSONEncoder()
        try encoder.encode(SnippetDocument(groups: [
            SnippetGroup(id: groupID, name: "Work", snippets: [
                SnippetModel(title: "R1", triggerKeyword: ";r1", replacementText: "one", updatedAt: Date(timeIntervalSince1970: 100)),
                SnippetModel(id: sharedID, title: "Shared", triggerKeyword: ";sh", replacementText: "old", updatedAt: Date(timeIntervalSince1970: 150))
            ])
        ])).write(to: v1URL, options: .atomic)
        try encoder.encode(SnippetDocument(groups: [
            SnippetGroup(id: groupID, name: "Work", snippets: [
                SnippetModel(title: "R2", triggerKeyword: ";r2", replacementText: "two", updatedAt: Date(timeIntervalSince1970: 200)),
                SnippetModel(id: sharedID, title: "Shared", triggerKeyword: ";sh", replacementText: "newest", updatedAt: Date(timeIntervalSince1970: 400))
            ])
        ])).write(to: v2URL, options: .atomic)
        try encoder.encode(SnippetDocument(groups: [
            SnippetGroup(id: groupID, name: "Work", snippets: [
                SnippetModel(title: "R3", triggerKeyword: ";r3", replacementText: "three", updatedAt: Date(timeIntervalSince1970: 300)),
                SnippetModel(id: sharedID, title: "Shared", triggerKeyword: ";sh", replacementText: "middle", updatedAt: Date(timeIntervalSince1970: 250))
            ])
        ])).write(to: v3URL, options: .atomic)

        var activeURLs: [(url: URL, date: Date)] = [
            (v3URL, Date(timeIntervalSince1970: 300)),
            (v1URL, Date(timeIntervalSince1970: 100)),
            (v2URL, Date(timeIntervalSince1970: 200))
        ]
        store.iCloudConflictVersionsProvider = { target in
            guard target.standardizedFileURL == file.standardizedFileURL else { return [] }
            return activeURLs.map { entry in
                SnippetStore.CapturedICloudVersion(
                    url: entry.url,
                    modificationDate: entry.date,
                    deviceName: "RemoteMac",
                    remove: {
                        activeURLs.removeAll { $0.url == entry.url }
                        try FileManager.default.removeItem(at: entry.url)
                    }
                )
            }
        }

        let outcome = store.resolveConflicts(keeping: .remote)
        guard case .adopted = outcome else {
            return XCTFail("Expected .adopted, got \(outcome)")
        }
        let adoptedSnippets = store.loadGroups().flatMap(\.snippets)
        XCTAssertEqual(Set(adoptedSnippets.map(\.triggerKeyword)), [";r1", ";r2", ";r3", ";sh"])
        XCTAssertEqual(adoptedSnippets.first(where: { $0.id == sharedID })?.replacementText, "newest")
        XCTAssertTrue(activeURLs.isEmpty)
    }

    func testCorruptOrFutureSchemaICloudConflictFailsClosedBeforeWritingOrDeleting() throws {
        let invalidPayloads: [(name: String, data: Data)] = [
            ("corrupt", Data("{ not valid json".utf8)),
            ("future-schema", Data("{\"schemaVersion\":999,\"groups\":[]}".utf8))
        ]

        for payload in invalidPayloads {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let file = root.appendingPathComponent("snippets.json")
            let store = SnippetStore(
                location: .init(fileURL: file, expectsExistingLibrary: false),
                localSupportDirectory: root,
                watcherFactory: { _ in nil }
            )

            let localGroups = [SnippetGroup(name: "Local", snippets: [
                SnippetModel(title: "Keep", triggerKeyword: ";keep", replacementText: "safe")
            ])]
            XCTAssertTrue(store.saveGroups(localGroups).didSave)
            let originalLiveBytes = try Data(contentsOf: file)

            let goodURL = root.appendingPathComponent("good-version.json")
            let badURL = root.appendingPathComponent("\(payload.name)-version.json")
            try JSONEncoder().encode(SnippetDocument(groups: [
                SnippetGroup(name: "Remote", snippets: [
                    SnippetModel(title: "Good", triggerKeyword: ";good", replacementText: "ok")
                ])
            ])).write(to: goodURL, options: .atomic)
            try payload.data.write(to: badURL, options: .atomic)

            var removeCallCount = 0
            store.iCloudConflictVersionsProvider = { target in
                guard target.standardizedFileURL == file.standardizedFileURL else { return [] }
                return [
                    SnippetStore.CapturedICloudVersion(
                        url: goodURL,
                        modificationDate: Date(timeIntervalSince1970: 100),
                        deviceName: "GoodMac",
                        remove: { removeCallCount += 1 }
                    ),
                    SnippetStore.CapturedICloudVersion(
                        url: badURL,
                        modificationDate: Date(timeIntervalSince1970: 200),
                        deviceName: "BadMac",
                        remove: { removeCallCount += 1 }
                    )
                ]
            }

            XCTAssertNil(store.previewConflictDiff(), "Partial diff must not be shown for \(payload.name)")

            for choice in [SnippetStore.ConflictChoice.merge, .remote] {
                let outcome = store.resolveConflicts(keeping: choice)
                guard case .adoptionFailed = outcome else {
                    return XCTFail("Expected .adoptionFailed for \(payload.name) with \(choice), got \(outcome)")
                }
                XCTAssertEqual(removeCallCount, 0, "No conflict version may be removed on failed \(choice)")
                XCTAssertEqual(try Data(contentsOf: file), originalLiveBytes)
                XCTAssertEqual(store.loadGroups(), localGroups)
                XCTAssertTrue(FileManager.default.fileExists(atPath: goodURL.path))
                XCTAssertTrue(FileManager.default.fileExists(atPath: badURL.path))
            }
        }
    }
}
