import AppKit
import XCTest
@testable import ExpanderEngine

final class LibraryPackageTests: XCTestCase {
    private var root: URL!
    private var defaultsSuite: String!
    private var defaults: UserDefaults!

    override func setUpWithError() throws {
        root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("devtype-package-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defaultsSuite = "devtype.package.tests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: defaultsSuite)
        SecretSyncVault.resetSessionForTesting()
    }

    override func tearDownWithError() throws {
        SecretSyncVault.resetSessionForTesting()
        ImageAttachmentStore.startUbiquitousDownload = {
            try FileManager.default.startDownloadingUbiquitousItem(at: $0)
        }
        defaults.removePersistentDomain(forName: defaultsSuite)
        try? FileManager.default.removeItem(at: root)
    }

    private func makeSubdir(_ name: String) throws -> URL {
        let url = root.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func makeSamplePNGData() throws -> Data {
        guard let rep = NSBitmapImageRep(
                  bitmapDataPlanes: nil,
                  pixelsWide: 2,
                  pixelsHigh: 2,
                  bitsPerSample: 8,
                  samplesPerPixel: 4,
                  hasAlpha: true,
                  isPlanar: false,
                  colorSpaceName: .deviceRGB,
                  bytesPerRow: 0,
                  bitsPerPixel: 0
              ),
              let png = rep.representation(using: .png, properties: [:]) else {
            throw XCTSkip("Could not synthesize PNG fixture")
        }
        return png
    }

    // MARK: - 1. Package Layout & O_NOFOLLOW Bounds

    func testPackagePathHelpersAndSymlinkRefusal() throws {
        let folder = try makeSubdir("cloud")
        let pkg = LibraryPackage.packageURL(in: folder)
        XCTAssertTrue(LibraryPackage.isPackageURL(pkg))
        XCTAssertFalse(LibraryPackage.isPackageURL(folder))
        XCTAssertTrue(LibraryPackage.isPackageZipURL(folder.appendingPathComponent("Backup.devtype.zip")))
        XCTAssertFalse(LibraryPackage.isPackageZipURL(folder.appendingPathComponent("Archive.zip")))

        let snippetsURL = LibraryPackage.resolveSnippetsFileURL(from: pkg)
        XCTAssertEqual(snippetsURL, LibraryPackage.snippetsFileURL(in: pkg))
        XCTAssertEqual(LibraryPackage.packageURL(forLibraryFile: snippetsURL), pkg)
        XCTAssertFalse(LibraryPackage.isLegacyLooseSnippetsLocation(snippetsURL))

        let legacyFile = folder.appendingPathComponent(SnippetStore.syncedFileName)
        XCTAssertTrue(LibraryPackage.isLegacyLooseSnippetsLocation(legacyFile))
        XCTAssertNil(LibraryPackage.packageURL(forLibraryFile: legacyFile))

        try LibraryPackage.ensurePackageStructure(at: pkg)
        let outside = root.appendingPathComponent("outside.txt")
        try Data("secret".utf8).write(to: outside)
        let symlink = LibraryPackage.mutedAppsFileURL(in: pkg)
        try FileManager.default.createSymbolicLink(at: symlink, withDestinationURL: outside)

        XCTAssertThrowsError(try LibraryPackage.readBoundedMember(at: symlink, maxBytes: 1_024)) { error in
            XCTAssertEqual(error as? LibraryPackage.MemberReadError, .notRegularFile)
        }

        let bigFile = LibraryPackage.preferencesFileURL(in: pkg)
        try Data(repeating: 0x41, count: 512).write(to: bigFile)
        XCTAssertThrowsError(try LibraryPackage.readBoundedMember(at: bigFile, maxBytes: 128)) { error in
            XCTAssertEqual(error as? LibraryPackage.MemberReadError, .oversized)
        }
    }

    // MARK: - 2. Legacy Loose Folder Migration & Package Linking

    func testMigrateLegacySyncFolderToPackagePreservesPreSaveAsBackup() throws {
        let home = try makeSubdir("home")
        let legacyDir = try makeSubdir("legacy-cloud")
        let legacyFile = legacyDir.appendingPathComponent(SnippetStore.syncedFileName)
        let snippet = SnippetModel(title: "Greet", triggerKeyword: ":hi", replacementText: "Hello")
        try SnippetStore.exportLibraryData(groups: [SnippetGroup(name: "General", snippets: [snippet])])
            .write(to: legacyFile)

        let store = SnippetStore(
            location: .init(fileURL: legacyFile, expectsExistingLibrary: true),
            deviceDefaults: defaults,
            localSupportDirectory: home,
            watcherFactory: { _ in nil }
        )
        XCTAssertTrue(store.isUsingLegacyLooseSyncLocation)

        let result = store.migrateLegacySyncFolderToPackage()
        XCTAssertTrue(result.success, "migration failed: \(result.message ?? "no message")")
        let expectedPackage = LibraryPackage.packageURL(in: legacyDir)
        XCTAssertEqual(store.activePackageURL, expectedPackage)
        XCTAssertFalse(store.isUsingLegacyLooseSyncLocation)
        XCTAssertNotNil(result.backupURL, "migration must preserve a pre-save-as backup")
        XCTAssertTrue(FileManager.default.fileExists(atPath: legacyFile.path),
                      "legacy loose file must remain intact on disk")
        XCTAssertEqual(
            defaults.string(forKey: SnippetStore.DeviceStateKey.storeLocationPath),
            LibraryPackage.snippetsFileURL(in: expectedPackage).path,
            "the persisted location is the package's snippets.json, which a pre-package build can open"
        )
    }

    func testLinkToPackageURLAdoptsPackageSnippets() throws {
        let home = try makeSubdir("link-home")
        let store = SnippetStore(
            location: .init(fileURL: home.appendingPathComponent("snippets.json"), expectsExistingLibrary: false),
            deviceDefaults: defaults,
            localSupportDirectory: home,
            watcherFactory: { _ in nil }
        )
        let pkg = LibraryPackage.packageURL(in: try makeSubdir("shared-pkg"))
        try LibraryPackage.ensurePackageStructure(at: pkg)
        let remoteSnippet = SnippetModel(title: "Remote", triggerKeyword: ":rem", replacementText: "FromPackage")
        try SnippetStore.exportLibraryData(groups: [SnippetGroup(name: "Synced", snippets: [remoteSnippet])])
            .write(to: LibraryPackage.snippetsFileURL(in: pkg))

        let result = store.linkToSnippets(at: pkg)
        XCTAssertTrue(result.success, "link failed: \(result.message ?? "no message")")
        XCTAssertEqual(store.activePackageURL, pkg)
        XCTAssertEqual(store.loadGroups().flatMap(\.snippets).map(\.triggerKeyword), [":rem"])
        XCTAssertEqual(
            defaults.string(forKey: SnippetStore.DeviceStateKey.storeLocationPath),
            LibraryPackage.snippetsFileURL(in: pkg).path
        )
    }

    // MARK: - 3. AppMuteStore & SyncedPreferencesStore Package Sync

    func testAppMuteStoreAndSyncedPreferencesStoreCoordinateInsidePackageAndExcludeDeviceLocalKeys() throws {
        let pkg = LibraryPackage.packageURL(in: try makeSubdir("prefs-pkg"))
        try LibraryPackage.ensurePackageStructure(at: pkg)

        // Populate both portable and device-local keys in isolated UserDefaults.
        defaults.set(true, forKey: VoicePreferences.soundFeedbackKey)
        defaults.set("ko", forKey: LocalizationManager.deviceKey)
        defaults.set("/should/never/sync/DevTypeLibrary.devtype", forKey: SnippetStore.DeviceStateKey.storeLocationPath)
        defaults.set(true, forKey: ScriptMacroPreferences.requireBiometryKey)
        defaults.set(true, forKey: "devtype.onboarding.completed")
        defaults.set(true, forKey: ScriptMacroPreferences.enabledKey)

        let localA = try makeSubdir("prefs-local-a")
        let prefsStore = SyncedPreferencesStore(defaults: defaults, localDirectory: localA)
        let snapshot = prefsStore.currentSnapshot()
        XCTAssertEqual(snapshot.voiceSoundFeedback, true)
        XCTAssertEqual(snapshot.appLanguageRawValue, "ko")

        prefsStore.adoptLibraryDirectory(pkg, migrateExisting: true)
        let prefsFile = LibraryPackage.preferencesFileURL(in: pkg)
        XCTAssertTrue(FileManager.default.fileExists(atPath: prefsFile.path))
        let written = String(decoding: try Data(contentsOf: prefsFile), as: UTF8.self)
        for deviceLocal in ["/should/never/sync", "requireBiometry", "onboarding", "scriptMacros.enabled", "storeLocationPath"] {
            XCTAssertFalse(written.contains(deviceLocal), "preferences.json leaked \(deviceLocal)")
        }

        // Simulate a second Mac reading preferences.json into a clean UserDefaults suite.
        let secondSuite = "devtype.package.tests.mac2.\(UUID().uuidString)"
        let secondDefaults = try XCTUnwrap(UserDefaults(suiteName: secondSuite))
        defer { secondDefaults.removePersistentDomain(forName: secondSuite) }

        let secondPrefsStore = SyncedPreferencesStore(defaults: secondDefaults, localDirectory: try makeSubdir("prefs-local-b"))
        secondPrefsStore.adoptLibraryDirectory(pkg, migrateExisting: false)
        XCTAssertTrue(secondDefaults.bool(forKey: VoicePreferences.soundFeedbackKey))
        XCTAssertEqual(secondDefaults.string(forKey: LocalizationManager.deviceKey), "ko")
        XCTAssertNil(secondDefaults.string(forKey: SnippetStore.DeviceStateKey.storeLocationPath))
        XCTAssertNil(secondDefaults.object(forKey: ScriptMacroPreferences.requireBiometryKey))

        // AppMuteStore inside the package.
        let muteURL = LibraryPackage.mutedAppsFileURL(in: pkg)
        let muteStoreA = AppMuteStore(fileURL: muteURL)
        muteStoreA.mute("com.example.SecretApp")
        let muteStoreB = AppMuteStore(fileURL: muteURL)
        XCTAssertEqual(muteStoreB.allMuted(), ["com.example.SecretApp"])
    }

    func testSyncedPreferencesStoreSyncsAllSixSpeechKeysAndSystemDefaultReset() throws {
        let speechKeys: Set<String> = [
            VoicePreferences.ttsEnabledKey,
            VoicePreferences.ttsVoiceIdentifierKey,
            VoicePreferences.ttsAutoDetectLanguageKey,
            VoicePreferences.ttsRateKey,
            VoicePreferences.ttsPitchKey,
            VoicePreferences.ttsVolumeKey
        ]
        XCTAssertTrue(speechKeys.isSubset(of: SyncedPreferencesStore.portableDefaultsKeys))
        XCTAssertTrue(SyncedPreferencesStore.portableDefaultsKeys.isDisjoint(with: SyncedPreferencesStore.excludedDeviceLocalKeys))

        let pkg = LibraryPackage.packageURL(in: try makeSubdir("speech-sync-pkg"))
        try LibraryPackage.ensurePackageStructure(at: pkg)

        defaults.set(false, forKey: VoicePreferences.ttsEnabledKey)
        defaults.set("com.apple.voice.premium.en-US.Ava", forKey: VoicePreferences.ttsVoiceIdentifierKey)
        defaults.set(false, forKey: VoicePreferences.ttsAutoDetectLanguageKey)
        defaults.set(Float(0.65), forKey: VoicePreferences.ttsRateKey)
        defaults.set(Float(1.35), forKey: VoicePreferences.ttsPitchKey)
        defaults.set(Float(0.45), forKey: VoicePreferences.ttsVolumeKey)

        let storeA = SyncedPreferencesStore(defaults: defaults, localDirectory: try makeSubdir("speech-local-a"))
        storeA.adoptLibraryDirectory(pkg, migrateExisting: true)

        let secondSuite = "devtype.package.tests.speech.mac2.\(UUID().uuidString)"
        let secondDefaults = try XCTUnwrap(UserDefaults(suiteName: secondSuite))
        defer { secondDefaults.removePersistentDomain(forName: secondSuite) }

        let storeB = SyncedPreferencesStore(defaults: secondDefaults, localDirectory: try makeSubdir("speech-local-b"))
        var listenerFireCount = 0
        let token = storeB.addListener {
            listenerFireCount += 1
        }
        storeB.adoptLibraryDirectory(pkg, migrateExisting: false)

        XCTAssertEqual(listenerFireCount, 1)
        XCTAssertFalse(secondDefaults.bool(forKey: VoicePreferences.ttsEnabledKey))
        XCTAssertEqual(
            secondDefaults.string(forKey: VoicePreferences.ttsVoiceIdentifierKey),
            "com.apple.voice.premium.en-US.Ava"
        )
        XCTAssertFalse(secondDefaults.bool(forKey: VoicePreferences.ttsAutoDetectLanguageKey))
        XCTAssertEqual(secondDefaults.float(forKey: VoicePreferences.ttsRateKey), 0.65, accuracy: 0.001)
        XCTAssertEqual(secondDefaults.float(forKey: VoicePreferences.ttsPitchKey), 1.35, accuracy: 0.001)
        XCTAssertEqual(secondDefaults.float(forKey: VoicePreferences.ttsVolumeKey), 0.45, accuracy: 0.001)

        // Resetting on Mac A clears local keys, encodes explicit System Default ("") + defaults, and propagates to Mac B.
        defaults.removeObject(forKey: VoicePreferences.ttsVoiceIdentifierKey)
        defaults.removeObject(forKey: VoicePreferences.ttsAutoDetectLanguageKey)
        defaults.removeObject(forKey: VoicePreferences.ttsRateKey)
        defaults.removeObject(forKey: VoicePreferences.ttsPitchKey)
        defaults.removeObject(forKey: VoicePreferences.ttsVolumeKey)

        let resetSnapshot = storeA.currentSnapshot()
        XCTAssertEqual(resetSnapshot.speechVoiceIdentifier, "")
        XCTAssertEqual(resetSnapshot.speechAutoDetectLanguage, true)
        XCTAssertEqual(try XCTUnwrap(resetSnapshot.speechRate), VoicePreferences.defaultSpeechRate, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(resetSnapshot.speechPitch), VoicePreferences.defaultSpeechPitch, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(resetSnapshot.speechVolume), VoicePreferences.defaultSpeechVolume, accuracy: 0.001)

        storeA.saveSnapshot(resetSnapshot)
        storeB.reloadFromDisk()

        XCTAssertEqual(listenerFireCount, 2)
        XCTAssertNil(secondDefaults.string(forKey: VoicePreferences.ttsVoiceIdentifierKey))
        XCTAssertTrue(secondDefaults.bool(forKey: VoicePreferences.ttsAutoDetectLanguageKey))
        XCTAssertEqual(
            secondDefaults.float(forKey: VoicePreferences.ttsRateKey),
            VoicePreferences.defaultSpeechRate,
            accuracy: 0.001
        )
        XCTAssertEqual(
            secondDefaults.float(forKey: VoicePreferences.ttsPitchKey),
            VoicePreferences.defaultSpeechPitch,
            accuracy: 0.001
        )
        XCTAssertEqual(
            secondDefaults.float(forKey: VoicePreferences.ttsVolumeKey),
            VoicePreferences.defaultSpeechVolume,
            accuracy: 0.001
        )

        // Removing the listener stops subsequent callbacks.
        storeB.removeListener(token)
        storeB.applySnapshot(SyncedPreferencesSnapshot(speechVolume: 0.8), persistToDisk: false)
        XCTAssertEqual(listenerFireCount, 2)
    }

    func testLegacyPreferencesSnapshotDecodesCleanlyWithoutAlteringLocalSpeechSettings() throws {
        let legacyJSON = """
        {
          "appLanguageRawValue": "en",
          "schemaVersion": 1,
          "updatedAt": "2026-01-01T00:00:00Z",
          "voiceSoundFeedback": true
        }
        """
        let decoded = try SyncedPreferencesStore.decodeSnapshot(from: Data(legacyJSON.utf8))
        XCTAssertEqual(decoded.schemaVersion, 1)
        XCTAssertEqual(decoded.voiceSoundFeedback, true)
        XCTAssertNil(decoded.speechSynthesisEnabled)
        XCTAssertNil(decoded.speechVoiceIdentifier)
        XCTAssertNil(decoded.speechAutoDetectLanguage)
        XCTAssertNil(decoded.speechRate)
        XCTAssertNil(decoded.speechPitch)
        XCTAssertNil(decoded.speechVolume)

        defaults.set(false, forKey: VoicePreferences.ttsEnabledKey)
        defaults.set("com.apple.voice.compact.en-US.Samantha", forKey: VoicePreferences.ttsVoiceIdentifierKey)
        defaults.set(false, forKey: VoicePreferences.ttsAutoDetectLanguageKey)
        defaults.set(Float(0.7), forKey: VoicePreferences.ttsRateKey)
        defaults.set(Float(1.4), forKey: VoicePreferences.ttsPitchKey)
        defaults.set(Float(0.35), forKey: VoicePreferences.ttsVolumeKey)

        let store = SyncedPreferencesStore(defaults: defaults, localDirectory: try makeSubdir("legacy-local"))
        store.applySnapshot(decoded, persistToDisk: false)

        XCTAssertFalse(defaults.bool(forKey: VoicePreferences.ttsEnabledKey))
        XCTAssertEqual(
            defaults.string(forKey: VoicePreferences.ttsVoiceIdentifierKey),
            "com.apple.voice.compact.en-US.Samantha"
        )
        XCTAssertFalse(defaults.bool(forKey: VoicePreferences.ttsAutoDetectLanguageKey))
        XCTAssertEqual(defaults.float(forKey: VoicePreferences.ttsRateKey), 0.7, accuracy: 0.001)
        XCTAssertEqual(defaults.float(forKey: VoicePreferences.ttsPitchKey), 1.4, accuracy: 0.001)
        XCTAssertEqual(defaults.float(forKey: VoicePreferences.ttsVolumeKey), 0.35, accuracy: 0.001)
    }

    func testApplySnapshotClampsSpeechCadenceAndEnforcesOnDeviceVoiceFilter() throws {
        let store = SyncedPreferencesStore(defaults: defaults, localDirectory: try makeSubdir("clamp-filter-local"))
        defaults.set("com.apple.voice.compact.en-US.Samantha", forKey: VoicePreferences.ttsVoiceIdentifierKey)

        let clampedSnapshot = SyncedPreferencesSnapshot(
            speechRate: 9.5,
            speechPitch: 0.1,
            speechVolume: -2.0
        )
        store.applySnapshot(clampedSnapshot, persistToDisk: false)
        XCTAssertEqual(
            defaults.float(forKey: VoicePreferences.ttsRateKey),
            VoicePreferences.clampSpeechRate(9.5),
            accuracy: 0.001
        )
        XCTAssertEqual(
            defaults.float(forKey: VoicePreferences.ttsPitchKey),
            VoicePreferences.clampSpeechPitch(0.1),
            accuracy: 0.001
        )
        XCTAssertEqual(
            defaults.float(forKey: VoicePreferences.ttsVolumeKey),
            VoicePreferences.clampSpeechVolume(-2.0),
            accuracy: 0.001
        )

        let nonFiniteSnapshot = SyncedPreferencesSnapshot(
            speechRate: .nan,
            speechPitch: .infinity,
            speechVolume: -.infinity
        )
        store.applySnapshot(nonFiniteSnapshot, persistToDisk: false)
        XCTAssertEqual(
            defaults.float(forKey: VoicePreferences.ttsRateKey),
            VoicePreferences.defaultSpeechRate,
            accuracy: 0.001
        )
        XCTAssertEqual(
            defaults.float(forKey: VoicePreferences.ttsPitchKey),
            VoicePreferences.defaultSpeechPitch,
            accuracy: 0.001
        )
        XCTAssertEqual(
            defaults.float(forKey: VoicePreferences.ttsVolumeKey),
            VoicePreferences.defaultSpeechVolume,
            accuracy: 0.001
        )

        let untrustedIdentifiers = [
            "com.thirdparty.voice.CloudVoice",
            "com.apple.",
            "com.apple.voice/evil",
            "com.apple.voice\\evil",
            " com.apple.voice.en-US.Samantha ",
            "   ",
            "com.apple.voice.en-US.Bad\u{0007}"
        ]
        for badID in untrustedIdentifiers {
            store.applySnapshot(SyncedPreferencesSnapshot(speechVoiceIdentifier: badID), persistToDisk: false)
            XCTAssertEqual(
                defaults.string(forKey: VoicePreferences.ttsVoiceIdentifierKey),
                "com.apple.voice.compact.en-US.Samantha",
                "Untrusted voice identifier '\(badID)' must be ignored"
            )
        }

        // Explicit empty string selects System Default by removing the stored voice key.
        store.applySnapshot(SyncedPreferencesSnapshot(speechVoiceIdentifier: ""), persistToDisk: false)
        XCTAssertNil(defaults.string(forKey: VoicePreferences.ttsVoiceIdentifierKey))
    }

    // MARK: - 4. ImageAttachmentStore Evicted iCloud Prefetch

    func testPrefetchReferencedImagesTriggersUbiquitousDownloadForEvictedPlaceholders() throws {
        let pkg = LibraryPackage.packageURL(in: try makeSubdir("icloud-img-pkg"))
        try LibraryPackage.ensurePackageStructure(at: pkg)
        let imagesDir = LibraryPackage.imagesDirectoryURL(in: pkg)

        let evictedImage = imagesDir.appendingPathComponent("logo.png")
        let placeholder = ImageAttachmentStore.ubiquitousPlaceholderURL(for: evictedImage)
        try Data("evicted".utf8).write(to: placeholder)

        let materializedImage = imagesDir.appendingPathComponent("ready.png")
        try makeSamplePNGData().write(to: materializedImage)

        var requestedURLs: [URL] = []
        let requestLock = NSLock()
        let exp = expectation(description: "startDownloadingUbiquitousItem called for evicted image")
        ImageAttachmentStore.startUbiquitousDownload = { url in
            requestLock.lock()
            requestedURLs.append(url)
            requestLock.unlock()
            exp.fulfill()
        }

        let imageStore = ImageAttachmentStore(directory: imagesDir)
        let groups = [
            SnippetGroup(name: "Images", snippets: [
                SnippetModel(title: "Logo", triggerKeyword: ":logo", replacementText: "", imagePath: "logo.png"),
                SnippetModel(title: "Ready", triggerKeyword: ":ready", replacementText: "", imagePath: "ready.png")
            ])
        ]
        imageStore.prefetchReferencedImages(in: groups)
        wait(for: [exp], timeout: 3.0)

        requestLock.lock()
        let captured = requestedURLs
        requestLock.unlock()
        XCTAssertEqual(captured, [evictedImage])
    }

    // MARK: - 5. SecretSyncVault Multi-Mac Reconciliation & Disable

    func testSecretSyncVaultReconcilesUpdatesAndTombstonesAcrossTwoMacsAndDisableKeepsLocalSecrets() throws {
        let pkg = LibraryPackage.packageURL(in: try makeSubdir("syncvault-pkg"))
        try LibraryPackage.ensurePackageStructure(at: pkg)
        let passphrase = "correct-horse-battery-staple"
        let fastIterations = SecretSyncVault.minimumIterations

        let macADir = try makeSubdir("macA")
        let macBDir = try makeSubdir("macB")
        let backingA = InMemorySecretBackingStore()
        let backingB = InMemorySecretBackingStore()
        let secretStoreA = SecretStore(backing: backingA)
        let secretStoreB = SecretStore(backing: backingB)
        let storeA = SnippetStore(
            location: .init(fileURL: macADir.appendingPathComponent("snippets.json"), expectsExistingLibrary: false),
            deviceDefaults: defaults,
            localSupportDirectory: macADir,
            watcherFactory: { _ in nil },
            secretStore: secretStoreA
        )
        let storeB = SnippetStore(
            location: .init(fileURL: macBDir.appendingPathComponent("snippets.json"), expectsExistingLibrary: false),
            deviceDefaults: defaults,
            localSupportDirectory: macBDir,
            watcherFactory: { _ in nil },
            secretStore: secretStoreB
        )

        let t1 = Date(timeIntervalSince1970: 1_700_000_000)
        let t2 = Date(timeIntervalSince1970: 1_700_000_100)
        let t3 = Date(timeIntervalSince1970: 1_700_000_200)

        let secret1 = SecretModel(id: UUID(), title: "API Key", label: "prod", createdAt: t1, updatedAt: t1)
        let secret2 = SecretModel(id: UUID(), title: "Old Token", label: "legacy", createdAt: t1, updatedAt: t1)
        _ = secretStoreA.store("value-v1", for: secret1.id)
        _ = secretStoreA.store("delete-me", for: secret2.id)
        _ = storeA.mutateGroups { groups in
            var doc = SnippetDocument(groups: groups)
            doc.secrets = [secret1, secret2]
            groups = doc.transactionGroups
            return true
        }

        // Mac A enables encrypted secret sync.
        let enableResult = try SecretSyncVault.enableSync(
            in: pkg,
            passphrase: passphrase,
            snippetStore: storeA,
            secretStore: secretStoreA,
            iterations: fastIterations,
            now: t1
        )
        XCTAssertEqual(enableResult.totalRecords, 2)
        XCTAssertTrue(SecretSyncVault.hasSyncVault(in: pkg))

        // Passphrase must never appear in the package on disk.
        let vaultBytes = try Data(contentsOf: LibraryPackage.secretSyncVaultURL(in: pkg))
        XCTAssertNil(String(bytes: vaultBytes, encoding: .utf8)?.range(of: passphrase))

        // Wrong passphrase must fail authentication.
        XCTAssertThrowsError(try SecretSyncVault.decrypt(vaultBytes, passphrase: "wrong-passphrase")) { error in
            XCTAssertEqual(error as? SecretSyncVault.SyncError, .authenticationFailed)
        }

        // Mac B reconciles from the package and receives both secrets into its own local SecretStore.
        let reconcileB = try SecretSyncVault.reconcileFromPackage(
            at: pkg,
            passphrase: passphrase,
            snippetStore: storeB,
            secretStore: secretStoreB,
            iterations: fastIterations,
            now: t2
        )
        XCTAssertEqual(reconcileB.inserted, 2)
        XCTAssertEqual(secretStoreB.secret(for: secret1.id), "value-v1")
        XCTAssertEqual(secretStoreB.secret(for: secret2.id), "delete-me")

        // Mac B updates secret1 and deletes secret2 (with tombstone at t3).
        var updatedSecret1 = secret1
        updatedSecret1.updatedAt = t3
        _ = secretStoreB.store("value-v2", for: secret1.id)
        _ = secretStoreB.remove(for: secret2.id)
        _ = storeB.mutateGroups { groups in
            var doc = SnippetDocument(groups: groups)
            doc.secrets = [updatedSecret1]
            groups = doc.transactionGroups
            return true
        }
        SecretSyncVault.recordLocalDeletion(id: secret2.id, at: t3)
        _ = try SecretSyncVault.reconcileFromPackage(
            at: pkg,
            passphrase: passphrase,
            snippetStore: storeB,
            secretStore: secretStoreB,
            iterations: fastIterations,
            now: t3
        )

        // Mac A reconciles and receives updated value + deletion tombstone.
        SecretSyncVault.resetSessionForTesting()
        let reconcileA = try SecretSyncVault.reconcileFromPackage(
            at: pkg,
            passphrase: passphrase,
            snippetStore: storeA,
            secretStore: secretStoreA,
            iterations: fastIterations,
            now: t3
        )
        XCTAssertEqual(reconcileA.updated, 1)
        XCTAssertEqual(reconcileA.deleted, 1)
        XCTAssertEqual(secretStoreA.secret(for: secret1.id), "value-v2")
        XCTAssertNil(secretStoreA.secret(for: secret2.id))
        XCTAssertEqual(storeA.loadSecrets().map(\.id), [secret1.id])

        // Disabling secret sync removes secrets.syncvault without deleting local secrets.
        try SecretSyncVault.disableSync(in: pkg)
        XCTAssertFalse(SecretSyncVault.hasSyncVault(in: pkg))
        XCTAssertEqual(secretStoreA.secret(for: secret1.id), "value-v2")
        XCTAssertEqual(storeA.loadSecrets().map(\.id), [secret1.id])
    }

    // MARK: - 6. Package & .devtype.zip Export / Import Preserving Image-Only Snippets

    func testPackageAndPackageZipExportImportRoundTripPreservesImageOnlySnippets() throws {
        let sourceImages = try makeSubdir("export-src-images")
        let exportImageStore = ImageAttachmentStore(directory: sourceImages)
        let pngData = try makeSamplePNGData()
        let savedName = try exportImageStore.save(data: pngData, preferredExtension: "png")

        let imageOnlySnippet = SnippetModel(
            title: "Signature",
            triggerKeyword: ":sig",
            replacementText: "",
            imagePath: savedName
        )
        let textSnippet = SnippetModel(
            title: "Greeting",
            triggerKeyword: ":hello",
            replacementText: "Hello, world!"
        )
        let groups = [SnippetGroup(name: "General", snippets: [imageOnlySnippet, textSnippet])]
        let mutedApps = ["com.apple.Terminal"]
        let snapshot = SyncedPreferencesSnapshot(
            voiceSoundFeedback: true,
            speechSynthesisEnabled: false,
            speechVoiceIdentifier: "com.apple.voice.enhanced.en-US.Zoe",
            speechAutoDetectLanguage: false,
            speechRate: 0.62,
            speechPitch: 1.25,
            speechVolume: 0.75
        )

        // 1. Export & import .devtype package bundle.
        let exportedPkg = root.appendingPathComponent("Exported.devtype", isDirectory: true)
        try SnippetExporter.writeDevTypePackage(
            from: groups,
            to: exportedPkg,
            mutedApps: mutedApps,
            preferences: snapshot,
            options: .init(includeDisabled: true, imageStore: exportImageStore)
        )
        XCTAssertEqual(SnippetImporter.detectKind(at: exportedPkg), .devTypePackage)

        let importImagesA = try makeSubdir("import-dst-images-pkg")
        let importStoreA = ImageAttachmentStore(directory: importImagesA)
        let pkgResult = try DevTypeJSONImporter.importPackage(exportedPkg, imageStore: importStoreA)
        XCTAssertEqual(pkgResult.snippetCount, 2)
        XCTAssertEqual(pkgResult.imageCount, 1)
        XCTAssertEqual(pkgResult.mutedApps, mutedApps)
        XCTAssertEqual(pkgResult.preferences, snapshot)
        let importedSig = try XCTUnwrap(pkgResult.groups.flatMap(\.snippets).first { $0.triggerKeyword == ":sig" })
        XCTAssertTrue(importedSig.replacementText.isEmpty)
        XCTAssertFalse(importedSig.imagePath.isEmpty)

        // 2. Export & import .devtype.zip archive via InMemoryZipReader.
        let zipData = try SnippetExporter.devTypePackageZipData(
            from: groups,
            mutedApps: mutedApps,
            preferences: snapshot,
            options: .init(includeDisabled: true, imageStore: exportImageStore)
        )
        let zipURL = root.appendingPathComponent("Exported.devtype.zip")
        try zipData.write(to: zipURL, options: .atomic)
        XCTAssertEqual(SnippetImporter.detectKind(at: zipURL), .devTypePackage)

        let importImagesB = try makeSubdir("import-dst-images-zip")
        let importStoreB = ImageAttachmentStore(directory: importImagesB)
        let plan = try SnippetImporter.prepareImport(from: zipURL, imageStore: importStoreB)
        XCTAssertEqual(plan.kind, .devTypePackage)
        XCTAssertEqual(plan.snippetCount, 2)
        XCTAssertEqual(plan.imageCount, 1)

        let importImagesC = try makeSubdir("import-dst-images-zip-direct")
        let importStoreC = ImageAttachmentStore(directory: importImagesC)
        let zipResult = try DevTypeJSONImporter.importPackageZip(zipURL, imageStore: importStoreC)
        XCTAssertEqual(zipResult.preferences, snapshot)
    }

    func testImportPackageEnforcesResourceBudgetAndMaxImportedImageBytes() throws {
        let pkg = root.appendingPathComponent("Oversized.devtype", isDirectory: true)
        try LibraryPackage.ensurePackageStructure(at: pkg)
        let pngData = try makeSamplePNGData()
        try pngData.write(to: LibraryPackage.imagesDirectoryURL(in: pkg).appendingPathComponent("pic.png"))
        let imageOnly = SnippetModel(title: "Pic", triggerKeyword: ":pic", replacementText: "", imagePath: "pic.png")
        try SnippetStore.exportLibraryData(groups: [SnippetGroup(name: "General", snippets: [imageOnly])])
            .write(to: LibraryPackage.snippetsFileURL(in: pkg))

        // Enforce ResourceBudget maxAggregateBytes.
        let tinyLimits = SnippetImporter.ResourceLimits(maxFileCount: 10, maxAggregateBytes: 16, maxSnippetCount: 10)
        XCTAssertThrowsError(try DevTypeJSONImporter.importPackage(pkg, limits: tinyLimits)) { error in
            XCTAssertEqual(error as? SnippetImporter.ImportError, .resourceLimitExceeded(.aggregateBytes))
        }

        // Enforce ImageAttachmentStore.maxImportedImageBytes.
        let previousLimit = ImageAttachmentStore.maxImportedImageBytes
        ImageAttachmentStore.maxImportedImageBytes = 8
        defer { ImageAttachmentStore.maxImportedImageBytes = previousLimit }

        let dstImages = try makeSubdir("oversized-img-dst")
        let result = try DevTypeJSONImporter.importPackage(pkg, imageStore: ImageAttachmentStore(directory: dstImages))
        XCTAssertEqual(result.imageCount, 0)
        XCTAssertEqual(result.skippedImage, 1)
    }

    // MARK: - Upgrade and downgrade safety

    func testPersistedPackageLocationIsAJSONFileAnOlderBuildCanOpen() throws {
        let home = try makeSubdir("downgrade-home")
        let store = SnippetStore(
            location: .init(fileURL: home.appendingPathComponent("snippets.json"), expectsExistingLibrary: false),
            deviceDefaults: defaults,
            localSupportDirectory: home,
            watcherFactory: { _ in nil },
            muteStore: AppMuteStore(localDirectory: home),
            preferencesStore: SyncedPreferencesStore(defaults: defaults, localDirectory: home)
        )
        XCTAssertTrue(store.saveGroups([SnippetGroup(name: "General", snippets: [
            SnippetModel(title: "Keep", triggerKeyword: ":keep", replacementText: "kept")
        ])]).didSave)
        let cloud = try makeSubdir("downgrade-cloud")
        XCTAssertTrue(store.saveSnippetsAs(toDirectory: cloud).success)

        let persisted = try XCTUnwrap(defaults.string(forKey: SnippetStore.DeviceStateKey.storeLocationPath))
        var isDirectory: ObjCBool = true
        XCTAssertTrue(FileManager.default.fileExists(atPath: persisted, isDirectory: &isDirectory))
        XCTAssertFalse(isDirectory.boolValue, "an older build opens this path as a file")
        let document = try SnippetStore.decodeDocument(from: Data(contentsOf: URL(fileURLWithPath: persisted)))
        XCTAssertEqual(document.groups.flatMap(\.snippets).map(\.triggerKeyword), [":keep"])

        // Both spellings resolve to the same library in this build.
        let package = LibraryPackage.packageURL(in: cloud)
        XCTAssertEqual(SnippetStore.resolveLocation(environment: [:], defaults: defaults).fileURL.path, persisted)
        defaults.set(package.path, forKey: SnippetStore.DeviceStateKey.storeLocationPath)
        XCTAssertEqual(SnippetStore.resolveLocation(environment: [:], defaults: defaults).fileURL.path, persisted)
    }

    func testMuteListStaysInApplicationSupportWhileTheLibraryIsALooseSyncedFile() throws {
        let local = try makeSubdir("upgrade-support")
        let looseSyncFolder = try makeSubdir("upgrade-icloud")
        try JSONEncoder().encode(["com.example.Kept"])
            .write(to: local.appendingPathComponent(LibraryPackage.mutedAppsFileName))

        let previous = SnippetStore.activeLibraryDirectory
        SnippetStore.setActiveLibraryDirectory(looseSyncFolder)
        defer { SnippetStore.setActiveLibraryDirectory(previous) }

        let muteStore = AppMuteStore(localDirectory: local)
        XCTAssertEqual(muteStore.allMuted(), ["com.example.Kept"],
                       "an upgrade with a loose synced library must keep reading the existing mute list")
        XCTAssertFalse(muteStore.isFollowingLibraryPackage)
        XCTAssertEqual(muteStore.activeFileURL.deletingLastPathComponent().standardizedFileURL,
                       local.standardizedFileURL)
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: looseSyncFolder.appendingPathComponent(LibraryPackage.mutedAppsFileName).path
        ))

        let prefs = SyncedPreferencesStore(defaults: defaults, localDirectory: local)
        XCTAssertFalse(prefs.isFollowingLibraryPackage)
    }

    func testRelocationMovesOnlyItsOwnSidecarsAndOnlyIntoAPackage() throws {
        let home = try makeSubdir("sidecar-home")
        try JSONEncoder().encode(["com.example.Local"])
            .write(to: home.appendingPathComponent(LibraryPackage.mutedAppsFileName))
        let previous = SnippetStore.activeLibraryDirectory
        defer { SnippetStore.setActiveLibraryDirectory(previous) }
        // A local library, as at launch; an earlier test may have left a package active.
        SnippetStore.setActiveLibraryDirectory(home)
        let muteStore = AppMuteStore(localDirectory: home)
        let prefsStore = SyncedPreferencesStore(defaults: defaults, localDirectory: home)
        let store = SnippetStore(
            location: .init(fileURL: home.appendingPathComponent("snippets.json"), expectsExistingLibrary: false),
            deviceDefaults: defaults,
            localSupportDirectory: home,
            watcherFactory: { _ in nil },
            muteStore: muteStore,
            preferencesStore: prefsStore
        )
        XCTAssertEqual(muteStore.allMuted(), ["com.example.Local"])
        let sharedMuteFile = AppMuteStore.shared.activeFileURL

        // Into a package: the injected stores follow it and carry the local list along.
        let cloud = try makeSubdir("sidecar-cloud")
        XCTAssertTrue(store.saveSnippetsAs(toDirectory: cloud).success)
        let package = LibraryPackage.packageURL(in: cloud)
        XCTAssertTrue(muteStore.isFollowingLibraryPackage)
        XCTAssertTrue(prefsStore.isFollowingLibraryPackage)
        XCTAssertEqual(AppMuteStore(fileURL: LibraryPackage.mutedAppsFileURL(in: package)).allMuted(),
                       ["com.example.Local"])
        XCTAssertEqual(AppMuteStore.shared.activeFileURL, sharedMuteFile,
                       "a relocation must not move the process-wide mute store")

        // A mute made while syncing comes back when the library leaves the package.
        muteStore.mute("com.example.Synced")
        let looseFolder = try makeSubdir("sidecar-loose")
        let looseFile = looseFolder.appendingPathComponent(SnippetStore.syncedFileName)
        try SnippetStore.exportLibraryData(groups: [SnippetGroup(name: "Loose", snippets: [])]).write(to: looseFile)
        XCTAssertTrue(store.linkToSnippets(at: looseFile).success)
        XCTAssertFalse(muteStore.isFollowingLibraryPackage)
        XCTAssertFalse(prefsStore.isFollowingLibraryPackage)
        XCTAssertEqual(muteStore.activeFileURL.deletingLastPathComponent().standardizedFileURL,
                       home.standardizedFileURL)
        XCTAssertEqual(AppMuteStore(fileURL: home.appendingPathComponent(LibraryPackage.mutedAppsFileName)).allMuted(),
                       ["com.example.Local", "com.example.Synced"])
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: looseFolder.appendingPathComponent(LibraryPackage.mutedAppsFileName).path
        ), "a loose synced .json library never receives the mute list")
    }
}
