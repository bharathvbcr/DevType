import XCTest
@testable import ExpanderEngine

final class MountedLibraryTests: XCTestCase {
    private var tempRoot: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("DevType-MountedLibraryTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempRoot {
            try? FileManager.default.removeItem(at: tempRoot)
        }
        try super.tearDownWithError()
    }

    // MARK: - Helpers

    private func makePrimaryAndCoordinator() throws -> (
        primary: SnippetStore,
        coordinator: LibraryMountCoordinator,
        registryURL: URL
    ) {
        let primaryDir = tempRoot.appendingPathComponent("Primary", isDirectory: true)
        try FileManager.default.createDirectory(at: primaryDir, withIntermediateDirectories: true)
        let primaryFile = primaryDir.appendingPathComponent("snippets.json")
        let primary = SnippetStore(
            location: SnippetStore.Location(fileURL: primaryFile, expectsExistingLibrary: false),
            localSupportDirectory: tempRoot.appendingPathComponent("PrimarySupport", isDirectory: true),
            watcherFactory: { _ in nil },
            secretStore: SecretStore(backing: InMemorySecretBackingStore()),
            secretPurgeEnabled: false
        )
        let registryURL = tempRoot.appendingPathComponent("mounted-libraries.json")
        let registry = MountedLibraryRegistry(fileURL: registryURL)
        let coordinator = LibraryMountCoordinator(
            registry: registry,
            supportRoot: tempRoot.appendingPathComponent("MountSupport", isDirectory: true),
            watcherFactory: { _ in nil }
        )
        primary.attachMountCoordinator(coordinator)
        return (primary, coordinator, registryURL)
    }

    private func writePerGroupDirectory(at dir: URL, groups: [SnippetGroup]) throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let doc = SnippetDocument(groups: groups)
        try LibraryDirectoryFormat.writeDirectory(at: dir, document: doc)
    }

    private func writeSingleJSON(at fileURL: URL, groups: [SnippetGroup]) throws {
        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let doc = SnippetDocument(groups: groups)
        let data = try JSONEncoder().encode(doc)
        try data.write(to: fileURL, options: .atomic)
    }

    private func writeDevTypePackage(at packageURL: URL, groups: [SnippetGroup]) throws {
        try FileManager.default.createDirectory(at: packageURL, withIntermediateDirectories: true)
        let doc = SnippetDocument(groups: groups)
        try LibraryDirectoryFormat.writeDirectory(at: packageURL, document: doc)
    }

    // MARK: - Tests

    func testRegistryPersistenceRoundTrip() throws {
        let registryURL = tempRoot.appendingPathComponent("mounted-libraries.json")
        let folderA = tempRoot.appendingPathComponent("TeamSnippets", isDirectory: true)
        let folderB = tempRoot.appendingPathComponent("Playbooks.devtype", isDirectory: true)

        let registry = MountedLibraryRegistry(fileURL: registryURL)
        let (recA, insertedA) = try registry.add(
            MountedLibraryRecord(url: folderA, displayName: "Team", accessMode: .readOnly, isEnabled: true)
        )
        XCTAssertTrue(insertedA)

        // Adding the same path again deduplicates instead of creating a second record.
        let (dupA, insertedDup) = try registry.add(
            MountedLibraryRecord(url: folderA, displayName: "Team Again", accessMode: .readWrite, isEnabled: true)
        )
        XCTAssertFalse(insertedDup)
        XCTAssertEqual(dupA.id, recA.id)

        let (recB, insertedB) = try registry.add(
            MountedLibraryRecord(url: folderB, displayName: "Playbooks", accessMode: .readWrite, isEnabled: false)
        )
        XCTAssertTrue(insertedB)

        // Reload from disk in a fresh registry instance.
        let reloaded = MountedLibraryRegistry(fileURL: registryURL)
        let all = reloaded.records()
        XCTAssertEqual(all.count, 2)
        XCTAssertEqual(all[0].id, recA.id)
        XCTAssertEqual(all[0].accessMode, .readOnly)
        XCTAssertTrue(all[0].isEnabled)
        XCTAssertEqual(all[1].id, recB.id)
        XCTAssertEqual(all[1].accessMode, .readWrite)
        XCTAssertFalse(all[1].isEnabled)

        var updatedA = recA
        updatedA.accessMode = .readWrite
        try reloaded.update(updatedA)
        XCTAssertEqual(reloaded.record(id: recA.id)?.accessMode, .readWrite)

        let removed = try reloaded.remove(id: recB.id)
        XCTAssertNotNil(removed)
        XCTAssertEqual(reloaded.records().count, 1)
    }

    func testMountAllThreeFormatsAndTransientMountOrigin() throws {
        let (primary, coordinator, _) = try makePrimaryAndCoordinator()

        let personalSnippet = SnippetModel(triggerKeyword: ";me", replacementText: "Personal")
        let personalGroup = SnippetGroup(name: "Personal", snippets: [personalSnippet])
        XCTAssertTrue(primary.saveGroups([personalGroup]).didSave)

        let dirURL = tempRoot.appendingPathComponent("TeamDir", isDirectory: true)
        let dirSnippet = SnippetModel(triggerKeyword: ";dir", replacementText: "FromDir")
        try writePerGroupDirectory(at: dirURL, groups: [SnippetGroup(name: "Team Dir", snippets: [dirSnippet])])

        let jsonURL = tempRoot.appendingPathComponent("Standalone/team.json")
        let jsonSnippet = SnippetModel(triggerKeyword: ";json", replacementText: "FromJSON")
        try writeSingleJSON(at: jsonURL, groups: [SnippetGroup(name: "Team JSON", snippets: [jsonSnippet])])

        let pkgURL = tempRoot.appendingPathComponent("Shared.devtype", isDirectory: true)
        let pkgSnippet = SnippetModel(triggerKeyword: ";pkg", replacementText: "FromPkg")
        try writeDevTypePackage(at: pkgURL, groups: [SnippetGroup(name: "Team Pkg", snippets: [pkgSnippet])])

        let recDir = try coordinator.mount(url: dirURL, displayName: "Dir Mount", accessMode: .readOnly)
        let recJSON = try coordinator.mount(url: jsonURL, displayName: "JSON Mount", accessMode: .readOnly)
        let recPkg = try coordinator.mount(url: pkgURL, displayName: "Pkg Mount", accessMode: .readWrite)

        let merged = primary.loadGroups()
        XCTAssertEqual(merged.count, 4)

        let loadedPersonal = try XCTUnwrap(merged.first(where: { $0.name == "Personal" }))
        XCTAssertFalse(loadedPersonal.isMounted)
        XCTAssertNil(loadedPersonal.mountOrigin)

        let loadedDir = try XCTUnwrap(merged.first(where: { $0.name == "Team Dir" }))
        XCTAssertTrue(loadedDir.isMounted)
        XCTAssertTrue(loadedDir.isReadOnly)
        XCTAssertEqual(loadedDir.mountID, recDir.id)
        XCTAssertEqual(loadedDir.snippets.first?.mountOrigin?.mountID, recDir.id)

        let loadedJSON = try XCTUnwrap(merged.first(where: { $0.name == "Team JSON" }))
        XCTAssertEqual(loadedJSON.mountID, recJSON.id)
        XCTAssertTrue(loadedJSON.isReadOnly)

        let loadedPkg = try XCTUnwrap(merged.first(where: { $0.name == "Team Pkg" }))
        XCTAssertEqual(loadedPkg.mountID, recPkg.id)
        XCTAssertFalse(loadedPkg.isReadOnly)

        // Expandable snippets include all four triggers with mountOrigin preserved.
        let expandable = SnippetStore.expandableSnippets(in: merged)
        XCTAssertEqual(Set(expandable.map(\.triggerKeyword)), [";me", ";dir", ";json", ";pkg"])

        // Runtime-only mountOrigin must never be serialized to JSON.
        let encoded = try JSONEncoder().encode(loadedDir)
        let jsonString = try XCTUnwrap(String(bytes: encoded, encoding: .utf8))
        XCTAssertFalse(jsonString.contains("mountOrigin"))
    }

    func testReadOnlyMountRejectsMutations() throws {
        let (primary, coordinator, _) = try makePrimaryAndCoordinator()
        let personalGroup = SnippetGroup(
            name: "Personal",
            snippets: [SnippetModel(triggerKeyword: ";me", replacementText: "Mine")]
        )
        XCTAssertTrue(primary.saveGroups([personalGroup]).didSave)

        let roDir = tempRoot.appendingPathComponent("ReadOnlyTeam", isDirectory: true)
        let roGroup = SnippetGroup(
            name: "Subscribed",
            snippets: [SnippetModel(triggerKeyword: ";sub", replacementText: "Original")]
        )
        try writePerGroupDirectory(at: roDir, groups: [roGroup])
        _ = try coordinator.mount(url: roDir, displayName: "Subscribed Team", accessMode: .readOnly)

        let result = primary.mutateGroups { groups in
            guard let gi = groups.firstIndex(where: { $0.name == "Subscribed" }) else { return false }
            groups[gi].snippets[0].replacementText = "Tampered"
            return true
        }

        if case .refused(.failed(let message)) = result {
            XCTAssertFalse(message.isEmpty)
        } else {
            XCTFail("Expected .refused(.failed) for read-only mount edit, got \(result)")
        }

        // Disk contents of the read-only mount remain unchanged.
        let reloadedDoc = try XCTUnwrap(LibraryDirectoryFormat.readDirectory(at: roDir).document)
        XCTAssertEqual(reloadedDoc.groups.first?.snippets.first?.replacementText, "Original")
    }

    func testReadWriteMountRoutesMutationsToOwningStoreOnly() throws {
        let (primary, coordinator, _) = try makePrimaryAndCoordinator()
        let personalGroup = SnippetGroup(
            name: "Personal",
            snippets: [SnippetModel(triggerKeyword: ";me", replacementText: "Mine")]
        )
        XCTAssertTrue(primary.saveGroups([personalGroup]).didSave)
        let primaryDigestBefore = SnippetStore.currentDigest(at: primary.fileURL)

        let rwDir = tempRoot.appendingPathComponent("SharedTeam", isDirectory: true)
        let rwGroup = SnippetGroup(
            name: "Shared",
            snippets: [SnippetModel(triggerKeyword: ";team", replacementText: "Before")]
        )
        try writePerGroupDirectory(at: rwDir, groups: [rwGroup])
        _ = try coordinator.mount(url: rwDir, displayName: "Shared Team", accessMode: .readWrite)

        let result = primary.mutateGroups { groups in
            guard let gi = groups.firstIndex(where: { $0.name == "Shared" }) else { return false }
            groups[gi].snippets[0].replacementText = "After"
            return true
        }
        guard case .saved = result else {
            XCTFail("Expected .saved for read-write mount edit, got \(result)")
            return
        }

        // Mounted folder on disk received the edit.
        let reloadedDoc = try XCTUnwrap(LibraryDirectoryFormat.readDirectory(at: rwDir).document)
        XCTAssertEqual(reloadedDoc.groups.first?.snippets.first?.replacementText, "After")

        // Primary store on disk was not rewritten.
        let primaryDigestAfter = SnippetStore.currentDigest(at: primary.fileURL)
        XCTAssertEqual(primaryDigestBefore, primaryDigestAfter)
    }

    func testSecretIsolationInMountedFolders() throws {
        let (primary, coordinator, _) = try makePrimaryAndCoordinator()
        XCTAssertTrue(primary.saveGroups([
            SnippetGroup(name: "Personal", snippets: [SnippetModel(triggerKeyword: ";ok", replacementText: "Hi")])
        ]).didSave)

        let rwDir = tempRoot.appendingPathComponent("SecretsTest", isDirectory: true)
        let normal = SnippetModel(triggerKeyword: ";pub", replacementText: "Public")
        let secret = SnippetModel(triggerKeyword: ";sec", replacementText: "", isSecret: true)
        try writePerGroupDirectory(at: rwDir, groups: [SnippetGroup(name: "Shared", snippets: [normal, secret])])

        let rec = try coordinator.mount(url: rwDir, displayName: "Shared", accessMode: .readWrite)
        let mounted = coordinator.mountedGroups()
        let sharedGroup = try XCTUnwrap(mounted.first(where: { $0.mountID == rec.id }))
        XCTAssertEqual(sharedGroup.snippets.map(\.triggerKeyword), [";pub"])
        XCTAssertFalse(sharedGroup.snippets.contains(where: \.isSecret))

        // Refuses writing a secret snippet into a read-write mount.
        let result = primary.mutateGroups { groups in
            guard let gi = groups.firstIndex(where: { $0.mountID == rec.id }) else { return false }
            groups[gi].snippets.append(SnippetModel(triggerKeyword: ";leak", replacementText: "", isSecret: true))
            return true
        }
        guard case .refused(.failed) = result else {
            XCTFail("Expected .refused(.failed) when saving a secret into a mount, got \(result)")
            return
        }
    }

    func testCrossMountTriggerCollisionsAndResolution() throws {
        let (primary, coordinator, _) = try makePrimaryAndCoordinator()
        let personalSnippet = SnippetModel(triggerKeyword: ";dup", replacementText: "Personal")
        XCTAssertTrue(primary.saveGroups([SnippetGroup(name: "Personal", snippets: [personalSnippet])]).didSave)

        let roDir = tempRoot.appendingPathComponent("CollisionRO", isDirectory: true)
        let mountedSnippet = SnippetModel(triggerKeyword: ";dup", replacementText: "Mounted")
        try writePerGroupDirectory(at: roDir, groups: [SnippetGroup(name: "Subscribed", snippets: [mountedSnippet])])
        _ = try coordinator.mount(url: roDir, displayName: "Subscribed", accessMode: .readOnly)

        let conflicts = SnippetStore.triggerConflicts(in: primary.loadGroups())
        XCTAssertEqual(conflicts.count, 1)
        XCTAssertEqual(conflicts[0].kind, .duplicateTrigger)
        XCTAssertEqual(conflicts[0].trigger, ";dup")

        // Resolving against the read-only mounted snippet is refused.
        let roOutcome = primary.resolveTriggerConflict(snippetID: mountedSnippet.id, action: .disable)
        guard case .refused(.failed) = roOutcome else {
            XCTFail("Expected .refused(.failed) when resolving conflict on read-only mount, got \(roOutcome)")
            return
        }

        // Resolving against the personal snippet succeeds.
        let personalOutcome = primary.resolveTriggerConflict(snippetID: personalSnippet.id, action: .disable)
        XCTAssertEqual(personalOutcome, .persisted)
        XCTAssertTrue(SnippetStore.triggerConflicts(in: primary.loadGroups()).isEmpty)
    }

    func testOfflineAndCorruptedMountIsolation() throws {
        let (primary, coordinator, _) = try makePrimaryAndCoordinator()
        XCTAssertTrue(primary.saveGroups([
            SnippetGroup(name: "Personal", snippets: [SnippetModel(triggerKeyword: ";p", replacementText: "1")])
        ]).didSave)

        let offlineDir = tempRoot.appendingPathComponent("MissingFolder", isDirectory: true)
        let offlineRec = try coordinator.mount(url: offlineDir, displayName: "Offline", accessMode: .readOnly)

        let corruptFile = tempRoot.appendingPathComponent("corrupt.json")
        try Data("{not valid json".utf8).write(to: corruptFile)
        let corruptRec = try coordinator.mount(url: corruptFile, displayName: "Corrupt", accessMode: .readOnly)

        let states = coordinator.mountStates()
        let offlineState = try XCTUnwrap(states.first(where: { $0.record.id == offlineRec.id }))
        let corruptState = try XCTUnwrap(states.first(where: { $0.record.id == corruptRec.id }))
        XCTAssertTrue(offlineState.status.hasWarning)
        XCTAssertTrue(corruptState.status.hasWarning)

        // Primary library saves remain completely unaffected.
        let saveResult = primary.mutateGroups { groups in
            groups[0].snippets[0].replacementText = "2"
            return true
        }
        guard case .saved = saveResult else {
            XCTFail("Primary save should succeed despite unhealthy mounts, got \(saveResult)")
            return
        }

        // Re-materializing the offline folder and reloading brings it back online.
        try writePerGroupDirectory(
            at: offlineDir,
            groups: [SnippetGroup(name: "BackOnline", snippets: [SnippetModel(triggerKeyword: ";back", replacementText: "OK")])]
        )
        coordinator.reloadMount(id: offlineRec.id)
        let refreshed = try XCTUnwrap(coordinator.mountStates().first(where: { $0.record.id == offlineRec.id }))
        XCTAssertEqual(refreshed.status, .available)
        XCTAssertEqual(refreshed.snippetCount, 1)
    }

    func testPublishGroupOmitsSecretsCopiesAttachmentsAndMounts() throws {
        let (primary, coordinator, _) = try makePrimaryAndCoordinator()

        let primaryImagesDir = primary.fileURL.deletingLastPathComponent().appendingPathComponent("Images", isDirectory: true)
        try FileManager.default.createDirectory(at: primaryImagesDir, withIntermediateDirectories: true)
        let primaryImageStore = ImageAttachmentStore(directory: primaryImagesDir)
        let sampleImageName = "logo.png"
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: primaryImagesDir.appendingPathComponent(sampleImageName))

        let keepGroup = SnippetGroup(
            name: "Keep",
            snippets: [SnippetModel(triggerKeyword: ";keep", replacementText: "Stay")]
        )
        let publishGroup = SnippetGroup(
            name: "Engineering",
            snippets: [
                SnippetModel(triggerKeyword: ";eng", replacementText: "Shared"),
                SnippetModel(triggerKeyword: ";img", replacementText: "", imagePath: sampleImageName),
                SnippetModel(triggerKeyword: ";tok", replacementText: "", isSecret: true)
            ]
        )
        XCTAssertTrue(primary.saveGroups([keepGroup, publishGroup]).didSave)

        let destDir = tempRoot.appendingPathComponent("PublishedEngineering", isDirectory: true)
        let result = coordinator.publishGroup(
            publishGroup,
            toDirectory: destDir,
            primaryStore: primary,
            removeFromPrimary: true,
            imageStore: primaryImageStore
        )

        XCTAssertTrue(result.success)
        XCTAssertNotNil(result.backupURL)
        XCTAssertNotNil(result.record)
        XCTAssertEqual(result.omittedSecretCount, 1)

        // Published folder contains the per-group directory without the secret, and has the copied image.
        let exportedDoc = try XCTUnwrap(LibraryDirectoryFormat.readDirectory(at: destDir).document)
        XCTAssertEqual(exportedDoc.groups.count, 1)
        XCTAssertEqual(exportedDoc.groups[0].snippets.count, 2)
        XCTAssertFalse(exportedDoc.groups[0].snippets.contains(where: \.isSecret))

        let copiedImage = LibraryLocation.directory(destDir).effectiveImagesDirectory
            .appendingPathComponent(sampleImageName)
        XCTAssertTrue(FileManager.default.fileExists(atPath: copiedImage.path))

        // Original group removed from primary, but still visible in merged view via the mount.
        // The omitted secret is not destroyed: it stays local in the reserved secrets projection.
        let userGroups: ([SnippetGroup]) -> [String] = { groups in
            groups.filter { $0.id != SnippetDocument.secretGroupID }.map(\.name)
        }
        XCTAssertEqual(userGroups(primary.loadPrimaryGroups()), ["Keep"])
        XCTAssertEqual(Set(userGroups(primary.loadGroups())), ["Keep", "Engineering"])
        let retainedSecrets = primary.loadPrimaryGroups()
            .filter { $0.id == SnippetDocument.secretGroupID }
            .flatMap(\.snippets)
        let originalSecretID = try XCTUnwrap(publishGroup.snippets.last).id
        XCTAssertEqual(retainedSecrets.map(\.id), [originalSecretID])
        XCTAssertEqual(primary.loadGroups().flatMap(\.snippets).filter(\.isSecret).count, 1)
    }

    func testPerMountAttachmentResolution() throws {
        let mountDir = tempRoot.appendingPathComponent("MountAttachments.devtype", isDirectory: true)
        let location = LibraryLocation.package(packageURL: mountDir)
        try FileManager.default.createDirectory(at: location.effectiveImagesDirectory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: location.effectiveRichTextDirectory, withIntermediateDirectories: true)

        let imgFile = location.effectiveImagesDirectory.appendingPathComponent("banner.png")
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: imgFile)

        let rtfdPkg = location.effectiveRichTextDirectory.appendingPathComponent("note.rtfd", isDirectory: true)
        try FileManager.default.createDirectory(at: rtfdPkg, withIntermediateDirectories: true)
        try Data("{\\rtf1 hello}".utf8).write(to: rtfdPkg.appendingPathComponent("TXT.rtf"))

        let resolvedImg = ImageAttachmentStore.shared.resolvedURL(
            forImagePath: "banner.png",
            in: location.effectiveImagesDirectory
        )
        XCTAssertEqual(resolvedImg?.standardizedFileURL, imgFile.resolvingSymlinksInPath().standardizedFileURL)

        let resolvedRTFD = RichTextDocumentStore.shared.resolvedPackageURL(
            forRTFDPath: "note.rtfd",
            in: location.effectiveRichTextDirectory
        )
        XCTAssertEqual(resolvedRTFD?.standardizedFileURL, rtfdPkg.resolvingSymlinksInPath().standardizedFileURL)
    }

    func testMountConflictDetectionPreviewAndResolutionRestoresLiveStatus() throws {
        let (_, coordinator, _) = try makePrimaryAndCoordinator()

        let jsonURL = tempRoot.appendingPathComponent("SharedTeam/team.json")
        let sharedID = UUID()
        let groupID = UUID()
        let localSnippet = SnippetModel(
            id: sharedID,
            title: ";deploy",
            triggerKeyword: ";deploy",
            replacementText: "Local Deploy"
        )
        let localGroup = SnippetGroup(id: groupID, name: "Team", snippets: [localSnippet])
        try writeSingleJSON(at: jsonURL, groups: [localGroup])

        let record = try coordinator.mount(url: jsonURL, displayName: "Shared Team", accessMode: .readWrite)
        XCTAssertEqual(coordinator.mountStates().first?.status, .available)

        // Simulate a concurrent Dropbox conflict copy.
        let remoteSnippet = SnippetModel(
            id: sharedID,
            title: ";deploy",
            triggerKeyword: ";deploy",
            replacementText: "Remote Deploy"
        )
        let remoteGroup = SnippetGroup(id: groupID, name: "Team", snippets: [remoteSnippet])
        let conflictURL = jsonURL.deletingLastPathComponent()
            .appendingPathComponent("team (Teammate's conflicted copy 2026-12-29).json")
        try writeSingleJSON(at: conflictURL, groups: [remoteGroup])

        coordinator.reloadMount(id: record.id)

        XCTAssertEqual(coordinator.mountStates().first?.status, .conflicted(versionCount: 1))
        XCTAssertTrue(coordinator.mountedGroups().isEmpty)
        XCTAssertEqual(coordinator.pendingConflicts(forMountID: record.id).count, 1)

        let mergePreview = try XCTUnwrap(coordinator.previewThreeWayConflictMerge(forMountID: record.id))
        XCTAssertEqual(mergePreview.conflictCount, 1)
        XCTAssertNotNil(coordinator.previewConflictDiff(forMountID: record.id))

        var listenerCallCount = 0
        let token = coordinator.addChangeListener {
            listenerCallCount += 1
        }
        defer { coordinator.removeChangeListener(token: token) }

        let outcome = coordinator.resolveConflicts(
            forMountID: record.id,
            keeping: .selective([sharedID: .remote])
        )
        XCTAssertTrue(outcome.didAdopt)
        XCTAssertGreaterThanOrEqual(listenerCallCount, 1)
        XCTAssertEqual(coordinator.mountStates().first?.status, .available)
        XCTAssertTrue(coordinator.pendingConflicts(forMountID: record.id).isEmpty)

        let restoredGroups = coordinator.mountedGroups()
        XCTAssertEqual(restoredGroups.count, 1)
        XCTAssertEqual(restoredGroups[0].snippets.first?.replacementText, "Remote Deploy")
    }

    func testResolvingAPrimaryConflictLeavesMountedGroupsOutOfThePrimaryLibrary() throws {
        let (primary, coordinator, _) = try makePrimaryAndCoordinator()
        let shared = SnippetModel(title: "Shared", triggerKeyword: ";shared", replacementText: "Local")
        let primaryGroup = SnippetGroup(name: "Own", snippets: [shared])
        XCTAssertTrue(primary.saveGroups([primaryGroup]).didSave)

        let mountURL = tempRoot.appendingPathComponent("SharedTeam/team.json")
        let mounted = SnippetModel(title: "Mounted", triggerKeyword: ";mounted", replacementText: "Team text")
        try writeSingleJSON(at: mountURL, groups: [SnippetGroup(name: "Team", snippets: [mounted])])
        _ = try coordinator.mount(url: mountURL, displayName: "Shared Team", accessMode: .readWrite)
        XCTAssertTrue(primary.loadGroups().contains { $0.name == "Team" })

        var remote = primaryGroup
        remote.snippets[0].replacementText = "Remote"
        try writeSingleJSON(
            at: tempRoot.appendingPathComponent("Primary/snippets (MacBook's conflicted copy 2026-12-29).json"),
            groups: [remote]
        )

        let preview = try XCTUnwrap(primary.previewThreeWayConflictMerge())
        XCTAssertEqual(preview.items.map(\.snippetID), [shared.id])
        XCTAssertTrue(primary.resolveConflicts(keeping: .local).didAdopt)

        let stored = try JSONDecoder().decode(
            SnippetDocument.self,
            from: Data(contentsOf: tempRoot.appendingPathComponent("Primary/snippets.json"))
        )
        XCTAssertEqual(stored.groups.flatMap(\.snippets).map(\.id), [shared.id])
    }

    func testReadOnlyMountBlocksConflictResolutionAndBackupRestore() throws {
        let (_, coordinator, _) = try makePrimaryAndCoordinator()

        let jsonURL = tempRoot.appendingPathComponent("ReadOnlyTeam/team.json")
        let snippetID = UUID()
        let groupID = UUID()
        let original = SnippetGroup(
            id: groupID,
            name: "Subscribed",
            snippets: [SnippetModel(id: snippetID, title: ";ro", triggerKeyword: ";ro", replacementText: "V1")]
        )
        try writeSingleJSON(at: jsonURL, groups: [original])

        let record = try coordinator.mount(url: jsonURL, displayName: "Subscribed Team", accessMode: .readWrite)

        // Create a backup by editing once while read-write, then switch to read-only.
        let edited = SnippetGroup(
            id: groupID,
            name: "Subscribed",
            snippets: [SnippetModel(id: snippetID, title: ";ro", triggerKeyword: ";ro", replacementText: "V2")]
        )
        let entry = try XCTUnwrap(coordinator.mountEntry(for: record.id))
        let mountStore = try XCTUnwrap(entry.store)
        XCTAssertTrue(mountStore.saveGroups([edited]).didSave)

        let backups = coordinator.libraryBackups(forMountID: record.id)
        let firstBackup = try XCTUnwrap(backups.first)

        // Switch mount to read-only and inject a conflict copy.
        try coordinator.setAccessMode(.readOnly, for: record.id)
        let conflictURL = jsonURL.deletingLastPathComponent()
            .appendingPathComponent("team (Other's conflicted copy 2026-12-29).json")
        try writeSingleJSON(at: conflictURL, groups: [original])
        coordinator.reloadMount(id: record.id)

        XCTAssertEqual(coordinator.mountStates().first?.status, .conflicted(versionCount: 1))

        let resolveOutcome = coordinator.resolveConflicts(forMountID: record.id, keeping: .local)
        XCTAssertFalse(resolveOutcome.didAdopt)

        let fullRestoreResult = coordinator.restoreLibrary(forMountID: record.id, fromBackup: firstBackup.url)
        XCTAssertFalse(fullRestoreResult.didRestore)

        let selectiveRestoreResult = coordinator.restoreSnippets(
            forMountID: record.id,
            fromBackup: firstBackup.url,
            snippetIDs: [snippetID]
        )
        XCTAssertFalse(selectiveRestoreResult.didRestore)

        // Conflict remains unresolved and disk file remains untouched.
        XCTAssertEqual(coordinator.mountStates().first?.status, .conflicted(versionCount: 1))
        XCTAssertTrue(FileManager.default.fileExists(atPath: conflictURL.path))
    }

    func testPerMountBackupListPreviewAndFullAndSelectiveRestore() throws {
        let (_, coordinator, _) = try makePrimaryAndCoordinator()

        let jsonURL = tempRoot.appendingPathComponent("BackupTeam/team.json")
        let snippetA = SnippetModel(id: UUID(), title: ";a", triggerKeyword: ";a", replacementText: "Alpha V1")
        let snippetB = SnippetModel(id: UUID(), title: ";b", triggerKeyword: ";b", replacementText: "Beta V1")
        let groupID = UUID()
        let v1 = SnippetGroup(id: groupID, name: "Team", snippets: [snippetA, snippetB])
        try writeSingleJSON(at: jsonURL, groups: [v1])

        let record = try coordinator.mount(url: jsonURL, displayName: "Backup Team", accessMode: .readWrite)
        XCTAssertTrue(coordinator.hasBackingStore(forMountID: record.id))
        let backupDir = try XCTUnwrap(coordinator.backupDirectory(forMountID: record.id))
        XCTAssertTrue(backupDir.path.contains("MountedLibraries/\(record.id.uuidString)/Backups"))

        // Mutate via mount store to generate a rolling backup of V1.
        let mountStore = try XCTUnwrap(coordinator.mountEntry(for: record.id)?.store)
        let v2 = SnippetGroup(
            id: groupID,
            name: "Team",
            snippets: [
                SnippetModel(id: snippetA.id, title: ";a", triggerKeyword: ";a", replacementText: "Alpha V2"),
                SnippetModel(id: snippetB.id, title: ";b", triggerKeyword: ";b", replacementText: "Beta V2")
            ]
        )
        XCTAssertTrue(mountStore.saveGroups([v2]).didSave)

        let backups = coordinator.libraryBackups(forMountID: record.id)
        let v1Backup = try XCTUnwrap(backups.first)
        let diff = try coordinator.previewBackupRestoreDiff(forMountID: record.id, fromBackup: v1Backup.url).get()
        XCTAssertEqual(diff.modifiedCount, 2)

        var listenerNotifications = 0
        let token = coordinator.addChangeListener {
            listenerNotifications += 1
        }
        defer { coordinator.removeChangeListener(token: token) }

        // Selective restore only restores snippetA back to V1 while keeping snippetB at V2.
        let selective = coordinator.restoreSnippets(
            forMountID: record.id,
            fromBackup: v1Backup.url,
            snippetIDs: [snippetA.id]
        )
        XCTAssertTrue(selective.didRestore)
        XCTAssertGreaterThanOrEqual(listenerNotifications, 1)

        let afterSelective = coordinator.mountedGroups().flatMap(\.snippets)
        XCTAssertEqual(afterSelective.first(where: { $0.id == snippetA.id })?.replacementText, "Alpha V1")
        XCTAssertEqual(afterSelective.first(where: { $0.id == snippetB.id })?.replacementText, "Beta V2")

        // Full restore restores both snippetA and snippetB to V1.
        let full = coordinator.restoreLibrary(forMountID: record.id, fromBackup: v1Backup.url)
        XCTAssertTrue(full.didRestore)
        let afterFull = coordinator.mountedGroups().flatMap(\.snippets)
        XCTAssertEqual(afterFull.first(where: { $0.id == snippetA.id })?.replacementText, "Alpha V1")
        XCTAssertEqual(afterFull.first(where: { $0.id == snippetB.id })?.replacementText, "Beta V1")
    }
}

private extension SnippetModel {
    /// Test-local convenience: the tests identify snippets by trigger, so the required `title`
    /// mirrors it.
    init(triggerKeyword: String, replacementText: String, imagePath: String = "", isSecret: Bool = false) {
        self.init(
            title: triggerKeyword,
            triggerKeyword: triggerKeyword,
            replacementText: replacementText,
            imagePath: imagePath,
            isSecret: isSecret
        )
    }
}
