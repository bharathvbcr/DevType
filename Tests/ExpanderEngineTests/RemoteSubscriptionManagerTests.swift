import XCTest
@testable import ExpanderEngine

final class RemoteSubscriptionManagerTests: XCTestCase {
    private var tempRoot: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("DevType-RemoteSubscriptionTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempRoot {
            try? FileManager.default.removeItem(at: tempRoot)
        }
        try super.tearDownWithError()
    }

    // MARK: - Stub Transport

    private final class StubTransport: RemoteSubscriptionTransport, @unchecked Sendable {
        struct RequestRecord: Equatable {
            let url: URL
            let etag: String?
            let lastModified: String?
            let maxBytes: Int
        }

        private let lock = NSLock()
        private var handlers: [String: (RequestRecord) throws -> RemoteSubscriptionFetchResponse] = [:]
        private var recordedRequests: [RequestRecord] = []

        func setHandler(
            for urlString: String,
            handler: @escaping (RequestRecord) throws -> RemoteSubscriptionFetchResponse
        ) {
            lock.lock()
            handlers[urlString] = handler
            lock.unlock()
        }

        func requests() -> [RequestRecord] {
            lock.lock()
            defer { lock.unlock() }
            return recordedRequests
        }

        func fetch(
            url: URL,
            etag: String?,
            lastModified: String?,
            maxBytes: Int
        ) async throws -> RemoteSubscriptionFetchResponse {
            let record = RequestRecord(url: url, etag: etag, lastModified: lastModified, maxBytes: maxBytes)
            lock.lock()
            recordedRequests.append(record)
            let handler = handlers[url.absoluteString]
            lock.unlock()
            guard let handler else {
                throw RemoteSubscriptionError.httpError(statusCode: 404)
            }
            return try handler(record)
        }
    }

    // MARK: - Helpers

    private func makeManager(
        transport: StubTransport,
        maxDownloadBytes: Int = RemoteSubscriptionManager.defaultMaxDownloadBytes,
        resourceLimits: SnippetImporter.ResourceLimits = .production
    ) -> (manager: RemoteSubscriptionManager, registryURL: URL, subscriptionsRoot: URL) {
        let registryURL = tempRoot.appendingPathComponent("remote-subscriptions.json")
        let subscriptionsRoot = tempRoot.appendingPathComponent("RemoteSubscriptions", isDirectory: true)
        let registry = RemoteSubscriptionRegistry(fileURL: registryURL)
        let manager = RemoteSubscriptionManager(
            registry: registry,
            subscriptionsRoot: subscriptionsRoot,
            transport: transport,
            maxDownloadBytes: maxDownloadBytes,
            resourceLimits: resourceLimits,
            startScheduler: false
        )
        return (manager, registryURL, subscriptionsRoot)
    }

    private func makeJSONLibraryData(groups: [SnippetGroup], secrets: [SecretModel] = []) throws -> Data {
        let doc = SnippetDocument(groups: groups, secrets: secrets)
        return try JSONEncoder().encode(doc)
    }

    /// Builds a minimal stored-entry ZIP archive without path-safety filtering so tests can verify
    /// `InMemoryZipReader` rejects path-traversal entries like `../escape.json`.
    private func makeRawUnsafeZip(entryName: String, content: Data) -> Data {
        let nameData = Data(entryName.utf8)
        let crc = InMemoryZipReader.crc32(of: content)
        let size = UInt32(content.count)
        let nameLen = UInt16(nameData.count)

        var local = Data()
        appendUInt32(0x04034B50, to: &local)
        appendUInt16(20, to: &local)
        appendUInt16(0, to: &local)
        appendUInt16(0, to: &local)
        appendUInt16(0, to: &local)
        appendUInt16(0, to: &local)
        appendUInt32(crc, to: &local)
        appendUInt32(size, to: &local)
        appendUInt32(size, to: &local)
        appendUInt16(nameLen, to: &local)
        appendUInt16(0, to: &local)
        local.append(nameData)
        local.append(content)

        let cdOffset = UInt32(local.count)
        var cd = Data()
        appendUInt32(0x02014B50, to: &cd)
        appendUInt16((3 << 8) | 20, to: &cd)
        appendUInt16(20, to: &cd)
        appendUInt16(0, to: &cd)
        appendUInt16(0, to: &cd)
        appendUInt16(0, to: &cd)
        appendUInt16(0, to: &cd)
        appendUInt32(crc, to: &cd)
        appendUInt32(size, to: &cd)
        appendUInt32(size, to: &cd)
        appendUInt16(nameLen, to: &cd)
        appendUInt16(0, to: &cd)
        appendUInt16(0, to: &cd)
        appendUInt16(0, to: &cd)
        appendUInt16(0, to: &cd)
        appendUInt32(0o100644 << 16, to: &cd)
        appendUInt32(0, to: &cd)
        cd.append(nameData)

        var eocd = Data()
        appendUInt32(0x06054B50, to: &eocd)
        appendUInt16(0, to: &eocd)
        appendUInt16(0, to: &eocd)
        appendUInt16(1, to: &eocd)
        appendUInt16(1, to: &eocd)
        appendUInt32(UInt32(cd.count), to: &eocd)
        appendUInt32(cdOffset, to: &eocd)
        appendUInt16(0, to: &eocd)

        return local + cd + eocd
    }

    private func appendUInt16(_ value: UInt16, to data: inout Data) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }

    private func appendUInt32(_ value: UInt32, to data: inout Data) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }

    // MARK: - Tests

    func testURLValidatorEnforcesHTTPSAndRejectsUnsafeInputs() {
        switch RemoteSubscriptionURLValidator.validate("https://Example.COM/packs/team.json") {
        case .success(let url):
            XCTAssertEqual(url.absoluteString, "https://example.com/packs/team.json")
        case .failure(let error):
            XCTFail("Expected valid HTTPS URL, got \(error)")
        }

        XCTAssertEqual(
            RemoteSubscriptionURLValidator.validate("http://example.com/team.json"),
            .failure(.nonHTTPSURL)
        )
        XCTAssertEqual(
            RemoteSubscriptionURLValidator.validate("file:///Users/dev/snippets.json"),
            .failure(.nonHTTPSURL)
        )
        XCTAssertEqual(
            RemoteSubscriptionURLValidator.validate("/Users/dev/snippets.json"),
            .failure(.nonHTTPSURL)
        )
        XCTAssertEqual(
            RemoteSubscriptionURLValidator.validate("https://user:pass@example.com/team.json"),
            .failure(.credentialedURL)
        )
        XCTAssertEqual(
            RemoteSubscriptionURLValidator.validate("https://token@example.com/team.json"),
            .failure(.credentialedURL)
        )
        XCTAssertEqual(
            RemoteSubscriptionURLValidator.validate(""),
            .failure(.invalidURL)
        )
        let oversized = "https://example.com/" + String(repeating: "a", count: RemoteSubscriptionURLValidator.maxURLCharacters)
        XCTAssertEqual(
            RemoteSubscriptionURLValidator.validate(oversized),
            .failure(.oversizedURL)
        )
    }

    func testRegistryPersistenceRoundTripAndDeduplication() throws {
        let registryURL = tempRoot.appendingPathComponent("remote-subscriptions.json")
        let registry = RemoteSubscriptionRegistry(fileURL: registryURL)

        let first = RemoteSubscriptionRecord(
            urlString: "https://example.com/team.json",
            displayName: "Team",
            sourceKind: .devTypeJSON,
            etag: "\"v1\"",
            lastModified: "Tue, 01 Dec 2026 00:00:00 GMT",
            refreshInterval: .hourly,
            isEnabled: true,
            syncStatus: .synced
        )
        let (stored, inserted) = try registry.add(first)
        XCTAssertTrue(inserted)

        let (dup, dupInserted) = try registry.add(
            RemoteSubscriptionRecord(urlString: "https://EXAMPLE.COM/team.json", displayName: "Duplicate")
        )
        XCTAssertFalse(dupInserted)
        XCTAssertEqual(dup.id, stored.id)

        let reloaded = RemoteSubscriptionRegistry(fileURL: registryURL)
        XCTAssertEqual(reloaded.records().count, 1)
        XCTAssertEqual(reloaded.record(id: stored.id)?.etag, "\"v1\"")
        XCTAssertEqual(reloaded.record(id: stored.id)?.refreshInterval, .hourly)
        XCTAssertEqual(reloaded.record(id: stored.id)?.sourceKind, .devTypeJSON)

        let removed = try reloaded.remove(id: stored.id)
        XCTAssertNotNil(removed)
        XCTAssertTrue(reloaded.records().isEmpty)
    }

    func testSubscribeMultiFormatJSONEspansoCSVAndArchives() async throws {
        let transport = StubTransport()
        let (manager, _, _) = makeManager(transport: transport)

        // 1. DevType JSON
        let jsonURL = "https://example.com/team.json"
        let jsonGroup = SnippetGroup(
            name: "JSON Pack",
            snippets: [SnippetModel(title: "JSON", triggerKeyword: ";j1", replacementText: "JSON Value")]
        )
        let jsonData = try makeJSONLibraryData(groups: [jsonGroup])
        transport.setHandler(for: jsonURL) { req in
            .downloaded(data: jsonData, contentType: "application/json", etag: "\"j1\"", lastModified: nil, finalURL: req.url)
        }
        let jsonRecord = try await manager.subscribe(urlString: jsonURL, displayName: "JSON Sub")
        XCTAssertEqual(jsonRecord.sourceKind, .devTypeJSON)

        // 2. Espanso YAML
        let yamlURL = "https://example.com/espanso.yml"
        let yamlData = Data("matches:\n  - trigger: \";e1\"\n    replace: \"Espanso Value\"\n".utf8)
        transport.setHandler(for: yamlURL) { req in
            .downloaded(data: yamlData, contentType: "text/yaml", etag: "\"e1\"", lastModified: nil, finalURL: req.url)
        }
        let yamlRecord = try await manager.subscribe(urlString: yamlURL, displayName: "Espanso Sub")
        XCTAssertEqual(yamlRecord.sourceKind, .espanso)

        // 3. CSV
        let csvURL = "https://example.com/team.csv"
        let csvData = Data("trigger,replacement,title\n;c1,CSV Value,CSV Title\n".utf8)
        transport.setHandler(for: csvURL) { req in
            .downloaded(data: csvData, contentType: "text/csv", etag: "\"c1\"", lastModified: nil, finalURL: req.url)
        }
        let csvRecord = try await manager.subscribe(urlString: csvURL, displayName: "CSV Sub")
        XCTAssertEqual(csvRecord.sourceKind, .csv)

        // 4. DevType Archive (.zip)
        let archiveURL = "https://example.com/archive.zip"
        let archiveGroup = SnippetGroup(
            name: "Archive Pack",
            snippets: [SnippetModel(title: "Archive", triggerKeyword: ";a1", replacementText: "Archive Value")]
        )
        let archiveLibraryData = try makeJSONLibraryData(groups: [archiveGroup])
        let archiveZipData = try InMemoryZipWriter.writeArchive(entries: [
            InMemoryZipWriter.Entry(name: "library.json", data: archiveLibraryData)
        ])
        transport.setHandler(for: archiveURL) { req in
            .downloaded(data: archiveZipData, contentType: "application/zip", etag: "\"a1\"", lastModified: nil, finalURL: req.url)
        }
        let archiveRecord = try await manager.subscribe(urlString: archiveURL, displayName: "Archive Sub")
        XCTAssertEqual(archiveRecord.sourceKind, .devTypeArchive)

        // 5. Espanso Community Pack (.zip)
        let espansoZipURL = "https://example.com/community-pack.zip"
        let espansoZipData = try InMemoryZipWriter.writeArchive(entries: [
            InMemoryZipWriter.Entry(
                name: "pack-1.0/match/base.yml",
                data: Data("matches:\n  - trigger: \";ez1\"\n    replace: \"Community Pack\"\n".utf8)
            )
        ])
        transport.setHandler(for: espansoZipURL) { req in
            .downloaded(data: espansoZipData, contentType: "application/zip", etag: "\"ez1\"", lastModified: nil, finalURL: req.url)
        }
        let espansoZipRecord = try await manager.subscribe(urlString: espansoZipURL, displayName: "Community Sub")
        XCTAssertEqual(espansoZipRecord.sourceKind, .espanso)

        let projected = manager.subscribedGroups()
        let triggers = Set(projected.flatMap(\.snippets).map(\.triggerKeyword))
        XCTAssertTrue(triggers.contains(";j1"))
        XCTAssertTrue(triggers.contains(";e1"))
        XCTAssertTrue(triggers.contains(";c1"))
        XCTAssertTrue(triggers.contains(";a1"))
        XCTAssertTrue(triggers.contains(";ez1"))
        XCTAssertTrue(projected.allSatisfy(\.isReadOnly))
    }

    func testSecretsAndExternalImagesAreStripped() async throws {
        let transport = StubTransport()
        let (manager, _, _) = makeManager(transport: transport)

        let url = "https://example.com/untrusted.json"
        let normal = SnippetModel(title: "Safe", triggerKeyword: ";ok", replacementText: "Safe text", imagePath: "/etc/passwd")
        let secret = SnippetModel(title: "Secret", triggerKeyword: ";sec", replacementText: "TopSecret", isSecret: true)
        let imageOnly = SnippetModel(title: "Image", triggerKeyword: ";img", replacementText: "", imagePath: "/tmp/external.png")
        let group = SnippetGroup(name: "Untrusted", snippets: [normal, secret, imageOnly])
        let payload = try makeJSONLibraryData(
            groups: [group],
            secrets: [SecretModel(title: "VaultSecret")]
        )
        transport.setHandler(for: url) { req in
            .downloaded(data: payload, contentType: "application/json", etag: nil, lastModified: nil, finalURL: req.url)
        }

        _ = try await manager.subscribe(urlString: url)
        let snippets = manager.subscribedGroups().flatMap(\.snippets)
        XCTAssertEqual(snippets.count, 1)
        XCTAssertEqual(snippets[0].triggerKeyword, ";ok")
        XCTAssertEqual(snippets[0].imagePath, "")
        XCTAssertFalse(snippets[0].isSecret)
    }

    func testConditionalRefreshSkipsReparseOn304AndAtomicallySwapsOn200() async throws {
        let transport = StubTransport()
        let (manager, _, _) = makeManager(transport: transport)
        let url = "https://example.com/conditional.json"

        let v1Data = try makeJSONLibraryData(groups: [
            SnippetGroup(name: "Team", snippets: [SnippetModel(title: "V1", triggerKeyword: ";v", replacementText: "Version 1")])
        ])
        let v2Data = try makeJSONLibraryData(groups: [
            SnippetGroup(name: "Team", snippets: [SnippetModel(title: "V2", triggerKeyword: ";v", replacementText: "Version 2")])
        ])

        var mode = 1
        transport.setHandler(for: url) { req in
            switch mode {
            case 1:
                return .downloaded(
                    data: v1Data,
                    contentType: "application/json",
                    etag: "\"etag-1\"",
                    lastModified: "Tue, 01 Dec 2026 00:00:00 GMT",
                    finalURL: req.url
                )
            case 2:
                XCTAssertEqual(req.etag, "\"etag-1\"")
                XCTAssertEqual(req.lastModified, "Tue, 01 Dec 2026 00:00:00 GMT")
                return .notModified(etag: "\"etag-1\"", lastModified: "Tue, 01 Dec 2026 00:00:00 GMT")
            default:
                XCTAssertEqual(req.etag, "\"etag-1\"")
                return .downloaded(
                    data: v2Data,
                    contentType: "application/json",
                    etag: "\"etag-2\"",
                    lastModified: "Wed, 02 Dec 2026 00:00:00 GMT",
                    finalURL: req.url
                )
            }
        }

        let record = try await manager.subscribe(urlString: url)
        XCTAssertEqual(manager.subscribedGroups().flatMap(\.snippets).first?.replacementText, "Version 1")

        // 304 Not Modified keeps existing snapshot without re-parsing.
        mode = 2
        let notModifiedOutcome = await manager.refresh(id: record.id)
        if case .notModified(let updated) = notModifiedOutcome {
            XCTAssertEqual(updated.syncStatus, .notModified)
        } else {
            XCTFail("Expected .notModified, got \(notModifiedOutcome)")
        }
        XCTAssertEqual(manager.subscribedGroups().flatMap(\.snippets).first?.replacementText, "Version 1")

        // 200 OK atomically swaps snapshot to Version 2.
        mode = 3
        let updatedOutcome = await manager.refresh(id: record.id)
        if case .updated(let updated) = updatedOutcome {
            XCTAssertEqual(updated.etag, "\"etag-2\"")
            XCTAssertEqual(updated.syncStatus, .synced)
        } else {
            XCTFail("Expected .updated, got \(updatedOutcome)")
        }
        XCTAssertEqual(manager.subscribedGroups().flatMap(\.snippets).first?.replacementText, "Version 2")
    }

    func testMalformedArchivePathTraversalAndOversizedPayloadPreserveActiveSnapshot() async throws {
        let transport = StubTransport()
        let (manager, _, _) = makeManager(transport: transport, maxDownloadBytes: 8_192)
        let url = "https://example.com/resilient.zip"

        let goodData = try InMemoryZipWriter.writeArchive(entries: [
            InMemoryZipWriter.Entry(
                name: "library.json",
                data: try makeJSONLibraryData(groups: [
                    SnippetGroup(name: "Good", snippets: [SnippetModel(title: "Good", triggerKeyword: ";good", replacementText: "Active Snapshot")])
                ])
            )
        ])

        var nextPayload: Result<Data, RemoteSubscriptionError> = .success(goodData)
        transport.setHandler(for: url) { req in
            switch nextPayload {
            case .success(let data):
                return .downloaded(data: data, contentType: "application/zip", etag: nil, lastModified: nil, finalURL: req.url)
            case .failure(let error):
                throw error
            }
        }

        let record = try await manager.subscribe(urlString: url)
        XCTAssertEqual(manager.subscribedGroups().flatMap(\.snippets).first?.replacementText, "Active Snapshot")

        // 1. Malformed archive fails in staging, active snapshot stays intact.
        nextPayload = .success(Data("not a zip archive".utf8))
        let malformedOutcome = await manager.refresh(id: record.id)
        if case .failed(let failedRecord, _) = malformedOutcome {
            XCTAssertNotNil(failedRecord.lastError)
        } else {
            XCTFail("Expected failure for malformed archive")
        }
        XCTAssertEqual(manager.subscribedGroups().flatMap(\.snippets).first?.replacementText, "Active Snapshot")

        // 2. Path traversal entry fails in staging, active snapshot stays intact.
        let traversalZip = makeRawUnsafeZip(entryName: "../escape.json", content: Data("{}".utf8))
        nextPayload = .success(traversalZip)
        let traversalOutcome = await manager.refresh(id: record.id)
        if case .failed(_, let error) = traversalOutcome {
            XCTAssertEqual(error, .unsafeArchiveEntry)
        } else {
            XCTFail("Expected .unsafeArchiveEntry failure")
        }
        XCTAssertEqual(manager.subscribedGroups().flatMap(\.snippets).first?.replacementText, "Active Snapshot")

        // 3. Oversized payload fails in staging, active snapshot stays intact.
        nextPayload = .success(Data(repeating: 0x41, count: 16_384))
        let oversizedOutcome = await manager.refresh(id: record.id)
        if case .failed(_, let error) = oversizedOutcome {
            XCTAssertEqual(error, .downloadTooLarge(maxBytes: 8_192))
        } else {
            XCTFail("Expected .downloadTooLarge failure")
        }
        XCTAssertEqual(manager.subscribedGroups().flatMap(\.snippets).first?.replacementText, "Active Snapshot")
    }

    func testUnsubscribeDeletesCacheAndStagingDirectories() async throws {
        let transport = StubTransport()
        let (manager, _, _) = makeManager(transport: transport)
        let url = "https://example.com/cleanup.json"
        let payload = try makeJSONLibraryData(groups: [
            SnippetGroup(name: "Cleanup", snippets: [SnippetModel(title: "Cleanup", triggerKeyword: ";cl", replacementText: "Clean")])
        ])
        transport.setHandler(for: url) { req in
            .downloaded(data: payload, contentType: "application/json", etag: nil, lastModified: nil, finalURL: req.url)
        }

        let record = try await manager.subscribe(urlString: url)
        let subDir = manager.subscriptionDirectory(for: record.id)
        XCTAssertTrue(FileManager.default.fileExists(atPath: manager.snapshotFileURL(for: record.id).path))

        try manager.unsubscribe(id: record.id)
        XCTAssertFalse(FileManager.default.fileExists(atPath: subDir.path))
        XCTAssertTrue(manager.subscribedGroups().isEmpty)
        XCTAssertNil(manager.registry.record(id: record.id))
    }

    func testSnippetStoreProjectsReadOnlyGroupsAndRefusesInPlaceEditsWithoutTouchingMountedLibraries() async throws {
        let transport = StubTransport()
        let (manager, _, _) = makeManager(transport: transport)

        let primaryDir = tempRoot.appendingPathComponent("Primary", isDirectory: true)
        try FileManager.default.createDirectory(at: primaryDir, withIntermediateDirectories: true)
        let primary = SnippetStore(
            location: SnippetStore.Location(
                fileURL: primaryDir.appendingPathComponent("snippets.json"),
                expectsExistingLibrary: false
            ),
            localSupportDirectory: tempRoot.appendingPathComponent("PrimarySupport", isDirectory: true),
            watcherFactory: { _ in nil },
            secretStore: SecretStore(backing: InMemorySecretBackingStore()),
            secretPurgeEnabled: false
        )

        let mountRegistryURL = tempRoot.appendingPathComponent("mounted-libraries.json")
        let mountRegistry = MountedLibraryRegistry(fileURL: mountRegistryURL)
        let mountCoordinator = LibraryMountCoordinator(
            registry: mountRegistry,
            supportRoot: tempRoot.appendingPathComponent("MountSupport", isDirectory: true),
            watcherFactory: { _ in nil }
        )
        primary.attachMountCoordinator(mountCoordinator)
        primary.attachRemoteSubscriptionManager(manager)

        let url = "https://example.com/readonly.json"
        let payload = try makeJSONLibraryData(groups: [
            SnippetGroup(name: "Remote Team", snippets: [SnippetModel(title: "Remote", triggerKeyword: ";rt", replacementText: "Remote Text")])
        ])
        transport.setHandler(for: url) { req in
            .downloaded(data: payload, contentType: "application/json", etag: nil, lastModified: nil, finalURL: req.url)
        }

        _ = try await manager.subscribe(urlString: url, displayName: "Remote Team")

        let merged = primary.loadGroups()
        let remoteGroup = try XCTUnwrap(merged.first { $0.name == "Remote Team" })
        XCTAssertTrue(remoteGroup.isReadOnly)
        XCTAssertEqual(remoteGroup.mountDisplayName, "Remote Team")
        XCTAssertTrue(mountRegistry.records().isEmpty)

        // Attempting to edit a remote subscription group in place must be refused.
        let mutation = primary.mutateGroups { groups in
            guard let idx = groups.firstIndex(where: { $0.id == remoteGroup.id }) else { return false }
            groups[idx].snippets[0].replacementText = "Mutated"
            return true
        }
        if case .refused = mutation {
            // Expected refusal.
        } else {
            XCTFail("Expected in-place edit of remote subscription to be refused, got \(mutation)")
        }
    }
}
