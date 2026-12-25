import AppKit
import XCTest
@testable import ExpanderEngine

final class LibraryPackageTests: XCTestCase {
    private var root: URL!
    private var defaultsSuite: String!
    private var defaults: UserDefaults!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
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

        let policySymlink = LibraryPackage.injectionPoliciesFileURL(in: pkg)
        XCTAssertEqual(policySymlink.lastPathComponent, LibraryPackage.injectionPoliciesFileName)
        try FileManager.default.createSymbolicLink(at: policySymlink, withDestinationURL: outside)
        XCTAssertThrowsError(try LibraryPackage.readBoundedMember(at: policySymlink, maxBytes: 1_024)) { error in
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
        defaults.set(["invoice": 7, "ticket": 12], forKey: MacroCounterStore.defaultDefaultsKey)
        defaults.set("/should/never/sync/DevTypeLibrary.devtype", forKey: SnippetStore.DeviceStateKey.storeLocationPath)
        defaults.set(true, forKey: ScriptMacroPreferences.requireBiometryKey)
        defaults.set(true, forKey: "devtype.onboarding.completed")
        defaults.set(true, forKey: ScriptMacroPreferences.enabledKey)

        let localA = try makeSubdir("prefs-local-a")
        let countersA = MacroCounterStore(defaults: defaults)
        let prefsStore = SyncedPreferencesStore(
            defaults: defaults,
            localDirectory: localA,
            counterStore: countersA
        )
        let snapshot = prefsStore.currentSnapshot()
        XCTAssertEqual(snapshot.voiceSoundFeedback, true)
        XCTAssertEqual(snapshot.appLanguageRawValue, "ko")
        XCTAssertEqual(snapshot.macroCounters, ["invoice": 7, "ticket": 12])

        prefsStore.adoptLibraryDirectory(pkg, migrateExisting: true)
        let prefsFile = LibraryPackage.preferencesFileURL(in: pkg)
        XCTAssertTrue(FileManager.default.fileExists(atPath: prefsFile.path))
        let written = try XCTUnwrap(String(bytes: Data(contentsOf: prefsFile), encoding: .utf8))
        for deviceLocal in ["/should/never/sync", "requireBiometry", "onboarding", "scriptMacros.enabled", "storeLocationPath"] {
            XCTAssertFalse(written.contains(deviceLocal), "preferences.json leaked \(deviceLocal)")
        }

        // Simulate a second Mac reading preferences.json into a clean UserDefaults suite.
        let secondSuite = "devtype.package.tests.mac2.\(UUID().uuidString)"
        let secondDefaults = try XCTUnwrap(UserDefaults(suiteName: secondSuite))
        defer { secondDefaults.removePersistentDomain(forName: secondSuite) }

        let secondCounters = MacroCounterStore(defaults: secondDefaults)
        let secondPrefsStore = SyncedPreferencesStore(
            defaults: secondDefaults,
            localDirectory: try makeSubdir("prefs-local-b"),
            counterStore: secondCounters
        )
        secondPrefsStore.adoptLibraryDirectory(pkg, migrateExisting: false)
        XCTAssertTrue(secondDefaults.bool(forKey: VoicePreferences.soundFeedbackKey))
        XCTAssertEqual(secondDefaults.string(forKey: LocalizationManager.deviceKey), "ko")
        XCTAssertEqual(secondCounters.value(for: "invoice"), 7)
        XCTAssertEqual(secondCounters.value(for: "ticket"), 12)
        XCTAssertNil(secondDefaults.string(forKey: SnippetStore.DeviceStateKey.storeLocationPath))
        XCTAssertNil(secondDefaults.object(forKey: ScriptMacroPreferences.requireBiometryKey))

        // AppMuteStore inside the package.
        let muteURL = LibraryPackage.mutedAppsFileURL(in: pkg)
        let muteStoreA = AppMuteStore(fileURL: muteURL)
        muteStoreA.mute("com.example.SecretApp")
        let muteStoreB = AppMuteStore(fileURL: muteURL)
        XCTAssertEqual(muteStoreB.allMuted(), ["com.example.SecretApp"])

        // AppInjectionPolicyStore inside the package.
        let policyURL = LibraryPackage.injectionPoliciesFileURL(in: pkg)
        let policyStoreA = AppInjectionPolicyStore(fileURL: policyURL)
        policyStoreA.setGlobalPolicy(AppInjectionPolicy(backend: .clipboard))
        policyStoreA.setPolicy(AppInjectionPolicy(backend: .unicode), for: "com.example.Terminal")
        let policyStoreB = AppInjectionPolicyStore(fileURL: policyURL)
        XCTAssertEqual(policyStoreB.globalPolicy().backend, .clipboard)
        XCTAssertEqual(policyStoreB.policy(for: "com.example.Terminal")?.backend, .unicode)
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

    func testSyncedPreferencesChangeReportsOnlyEffectiveKeyChangesAndPreservesLegacyListeners() throws {
        let store = SyncedPreferencesStore(defaults: defaults, localDirectory: try makeSubdir("diff-local"))
        var receivedChanges: [SyncedPreferencesChange] = []
        var legacyFireCount = 0

        let typedToken = store.addChangeListener { change in
            receivedChanges.append(change)
        }
        let legacyToken = store.addListener {
            legacyFireCount += 1
        }

        // `ttsEnabledKey` defaults to `true` when absent, so applying `true` must not mark it changed.
        let matchingDefaultsSnapshot = SyncedPreferencesSnapshot(
            expansionUndoEnabled: true,
            conflictDetectionEnabled: true,
            speechSynthesisEnabled: true,
            speechVoiceIdentifier: "",
            speechAutoDetectLanguage: true,
            speechRate: VoicePreferences.defaultSpeechRate,
            speechPitch: VoicePreferences.defaultSpeechPitch,
            speechVolume: VoicePreferences.defaultSpeechVolume
        )
        store.applySnapshot(matchingDefaultsSnapshot, persistToDisk: false)

        XCTAssertEqual(legacyFireCount, 1)
        XCTAssertEqual(receivedChanges.count, 1)
        XCTAssertEqual(receivedChanges[0].snapshot, matchingDefaultsSnapshot)
        XCTAssertTrue(
            receivedChanges[0].changedKeys.isEmpty,
            "Applying values identical to effective defaults must produce an empty changedKeys set"
        )

        // Disabling Read Aloud changes the effective value of `ttsEnabledKey` from true to false.
        let disableSpeechSnapshot = SyncedPreferencesSnapshot(speechSynthesisEnabled: false)
        store.applySnapshot(disableSpeechSnapshot, persistToDisk: false)

        XCTAssertEqual(legacyFireCount, 2)
        XCTAssertEqual(receivedChanges.count, 2)
        XCTAssertEqual(receivedChanges[1].snapshot, disableSpeechSnapshot)
        XCTAssertEqual(receivedChanges[1].changedKeys, [VoicePreferences.ttsEnabledKey])

        // Re-applying `false` (or `nil`) must not report `ttsEnabledKey` as changed again.
        store.applySnapshot(SyncedPreferencesSnapshot(speechSynthesisEnabled: false), persistToDisk: false)
        XCTAssertEqual(receivedChanges.count, 3)
        XCTAssertTrue(receivedChanges[2].changedKeys.isEmpty)

        store.applySnapshot(SyncedPreferencesSnapshot(), persistToDisk: false)
        XCTAssertEqual(receivedChanges.count, 4)
        XCTAssertTrue(receivedChanges[3].changedKeys.isEmpty)

        // Updating unrelated portable keys reports only those keys, never `ttsEnabledKey`.
        store.applySnapshot(
            SyncedPreferencesSnapshot(
                expansionUndoEnabled: false,
                conflictDetectionEnabled: false,
                speechVoiceIdentifier: "com.apple.voice.compact.en-US.Samantha",
                speechRate: 9.5,
                macroCounters: ["Invoice": 3]
            ),
            persistToDisk: false
        )
        XCTAssertEqual(receivedChanges.count, 5)
        XCTAssertEqual(
            receivedChanges[4].changedKeys,
            [
                TextInjectionPipeline.expansionUndoEnabledDefaultsKey,
                SnippetStore.conflictDetectionDisabledDefaultsKey,
                VoicePreferences.ttsVoiceIdentifierKey,
                VoicePreferences.ttsRateKey,
                MacroCounterStore.defaultDefaultsKey
            ]
        )

        // Clamped equivalent rate and normalized equivalent counters report no changes.
        store.applySnapshot(
            SyncedPreferencesSnapshot(
                speechRate: VoicePreferences.clampSpeechRate(9.5),
                macroCounters: ["invoice": 3]
            ),
            persistToDisk: false
        )
        XCTAssertEqual(receivedChanges.count, 6)
        XCTAssertTrue(receivedChanges[5].changedKeys.isEmpty)

        // Removing listeners stops further callbacks for both typed and legacy registrations.
        store.removeListener(typedToken)
        store.removeListener(legacyToken)
        store.applySnapshot(SyncedPreferencesSnapshot(speechSynthesisEnabled: true), persistToDisk: false)
        XCTAssertEqual(receivedChanges.count, 6)
        XCTAssertEqual(legacyFireCount, 6)
    }

    /// What DevType speaks follows the user to another Mac; how it looks depends on that Mac's display.
    func testSpokenFeedbackPreferencesSyncWhileDisplayPreferencesStayOnTheDevice() throws {
        let speechKeys: Set<String> = [
            VoiceOverFeedbackVerbosity.defaultsKey,
            AccessibilityDisplayPreferences.messageSpeechKey
        ]
        XCTAssertTrue(speechKeys.isSubset(of: SyncedPreferencesStore.portableDefaultsKeys))
        XCTAssertTrue(
            SyncedPreferencesStore.portableDefaultsKeys.isDisjoint(with: SyncedPreferencesStore.excludedDeviceLocalKeys)
        )
        for key in [
            AccessibilityDisplayPreferences.textScaleKey,
            AccessibilityDisplayPreferences.increaseContrastKey,
            AccessibilityDisplayPreferences.messageDurationKey
        ] {
            XCTAssertTrue(SyncedPreferencesStore.excludedDeviceLocalKeys.contains(key), key)
        }

        let store = SyncedPreferencesStore(defaults: defaults, localDirectory: try makeSubdir("spoken-feedback"))
        XCTAssertNil(store.currentSnapshot().messageSpeechRawValue, "An untouched setting is not exported")
        var changes: [SyncedPreferencesChange] = []
        store.addChangeListener { changes.append($0) }

        let incoming = try SyncedPreferencesStore.decodeSnapshot(from: SyncedPreferencesStore.encodeSnapshot(
            SyncedPreferencesSnapshot(
                voiceOverFeedbackRawValue: VoiceOverFeedbackVerbosity.errorsAndUndoOnly.rawValue,
                messageSpeechRawValue: MessageSpeechPreference.warningsAndErrors.rawValue
            )
        ))
        store.applySnapshot(incoming)
        XCTAssertEqual(changes.last?.changedKeys, speechKeys)
        XCTAssertEqual(store.currentSnapshot().voiceOverFeedbackRawValue, "errorsAndUndoOnly")
        XCTAssertEqual(store.currentSnapshot().messageSpeechRawValue, "warningsAndErrors")

        // A value from a newer version, or a snapshot from an older one, leaves the choice alone.
        store.applySnapshot(SyncedPreferencesSnapshot(voiceOverFeedbackRawValue: "x", messageSpeechRawValue: "y"))
        store.applySnapshot(SyncedPreferencesSnapshot())
        XCTAssertEqual(defaults.string(forKey: VoiceOverFeedbackVerbosity.defaultsKey), "errorsAndUndoOnly")
        XCTAssertEqual(defaults.string(forKey: AccessibilityDisplayPreferences.messageSpeechKey), "warningsAndErrors")
    }

    func testSyncedPreferencesStoreExcludesLocalVoiceOverrideFromExportAndImport() throws {
        XCTAssertTrue(
            SyncedPreferencesStore.excludedDeviceLocalKeys.contains(VoicePreferences.ttsLocalVoiceOverrideKey)
        )
        XCTAssertFalse(
            SyncedPreferencesStore.portableDefaultsKeys.contains(VoicePreferences.ttsLocalVoiceOverrideKey)
        )

        let pkg = LibraryPackage.packageURL(in: try makeSubdir("local-voice-override-pkg"))
        try LibraryPackage.ensurePackageStructure(at: pkg)

        defaults.set("com.apple.voice.premium.en-US.Ava", forKey: VoicePreferences.ttsVoiceIdentifierKey)
        defaults.set("", forKey: VoicePreferences.ttsLocalVoiceOverrideKey)

        let store = SyncedPreferencesStore(defaults: defaults, localDirectory: try makeSubdir("local-voice-override-local"))
        store.adoptLibraryDirectory(pkg, migrateExisting: true)

        let snapshot = store.currentSnapshot()
        XCTAssertEqual(snapshot.speechVoiceIdentifier, "com.apple.voice.premium.en-US.Ava")

        let persistedData = try Data(contentsOf: store.activeFileURL)
        let persistedJSON = try XCTUnwrap(String(data: persistedData, encoding: .utf8))
        XCTAssertFalse(persistedJSON.contains("localVoiceOverride"))

        // Applying a remote synced voice updates the synced key while leaving the local override untouched.
        store.applySnapshot(
            SyncedPreferencesSnapshot(speechVoiceIdentifier: "com.apple.voice.enhanced.ja-JP.Otoya"),
            persistToDisk: false
        )
        XCTAssertEqual(
            defaults.string(forKey: VoicePreferences.ttsVoiceIdentifierKey),
            "com.apple.voice.enhanced.ja-JP.Otoya"
        )
        XCTAssertEqual(defaults.string(forKey: VoicePreferences.ttsLocalVoiceOverrideKey), "")

        // Applying a remote pinned voice also preserves a pinned local voice override.
        defaults.set("com.apple.voice.compact.en-US.Samantha", forKey: VoicePreferences.ttsLocalVoiceOverrideKey)
        store.applySnapshot(SyncedPreferencesSnapshot(speechVoiceIdentifier: ""), persistToDisk: false)
        XCTAssertNil(defaults.string(forKey: VoicePreferences.ttsVoiceIdentifierKey))
        XCTAssertEqual(
            defaults.string(forKey: VoicePreferences.ttsLocalVoiceOverrideKey),
            "com.apple.voice.compact.en-US.Samantha"
        )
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
        wait(for: [exp], timeout: 10)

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
        SecretSyncVault.recordLocalDeletion(id: secret2.id, packageURL: pkg, at: t3, secretStore: secretStoreB)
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
        try SecretSyncVault.disableSync(in: pkg, secretStore: secretStoreA)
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
            speechVolume: 0.75,
            macroCounters: ["invoice": 42]
        )
        let injectionPolicies = AppInjectionPolicySnapshot(
            globalPolicy: AppInjectionPolicy(backend: .clipboard),
            appPolicies: [
                "com.googlecode.iterm2": AppInjectionPolicy(backend: .unicode)
            ]
        )

        // 1. Export & import .devtype package bundle.
        let exportedPkg = root.appendingPathComponent("Exported.devtype", isDirectory: true)
        try SnippetExporter.writeDevTypePackage(
            from: groups,
            to: exportedPkg,
            mutedApps: mutedApps,
            preferences: snapshot,
            injectionPolicies: injectionPolicies,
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
        XCTAssertEqual(pkgResult.preferences?.macroCounters, ["invoice": 42])
        XCTAssertEqual(pkgResult.injectionPolicies, injectionPolicies)
        let importedSig = try XCTUnwrap(pkgResult.groups.flatMap(\.snippets).first { $0.triggerKeyword == ":sig" })
        XCTAssertTrue(importedSig.replacementText.isEmpty)
        XCTAssertFalse(importedSig.imagePath.isEmpty)

        // 2. Export & import .devtype.zip archive via InMemoryZipReader.
        let zipData = try SnippetExporter.devTypePackageZipData(
            from: groups,
            mutedApps: mutedApps,
            preferences: snapshot,
            injectionPolicies: injectionPolicies,
            options: .init(includeDisabled: true, imageStore: exportImageStore)
        )
        let zipURL = root.appendingPathComponent("Exported.devtype.zip")
        try zipData.write(to: zipURL, options: .atomic)
        XCTAssertEqual(SnippetImporter.detectKind(at: zipURL), .devTypePackage)

        let importImagesB = try makeSubdir("import-dst-images-zip")
        let importStoreB = ImageAttachmentStore(directory: importImagesB)
        let zipResult = try DevTypeJSONImporter.importPackageZip(zipURL, imageStore: importStoreB)
        XCTAssertEqual(zipResult.injectionPolicies, injectionPolicies)
        XCTAssertEqual(zipResult.preferences, snapshot)
        XCTAssertEqual(zipResult.preferences?.macroCounters, ["invoice": 42])

        let importImagesC = try makeSubdir("import-dst-images-plan")
        let importStoreC = ImageAttachmentStore(directory: importImagesC)
        let plan = try SnippetImporter.prepareImport(from: zipURL, imageStore: importStoreC)
        XCTAssertEqual(plan.kind, .devTypePackage)
        XCTAssertEqual(plan.snippetCount, 2)
        XCTAssertEqual(plan.imageCount, 1)
    }

    func testImportOlderPackageWithoutInjectionPoliciesOrMacroCountersDecodesCleanly() throws {
        let pkg = root.appendingPathComponent("Legacy.devtype", isDirectory: true)
        try LibraryPackage.ensurePackageStructure(at: pkg)
        let snippet = SnippetModel(title: "Hi", triggerKeyword: ":hi", replacementText: "Hello")
        try SnippetStore.exportLibraryData(groups: [SnippetGroup(name: "General", snippets: [snippet])])
            .write(to: LibraryPackage.snippetsFileURL(in: pkg))

        // Legacy preferences.json written before macroCounters existed.
        let legacyPrefsJSON = """
        {
          "schemaVersion": 1,
          "updatedAt": 0,
          "voiceSoundFeedback": true
        }
        """
        try Data(legacyPrefsJSON.utf8).write(to: LibraryPackage.preferencesFileURL(in: pkg))

        let pkgResult = try DevTypeJSONImporter.importPackage(
            pkg,
            imageStore: ImageAttachmentStore(directory: try makeSubdir("legacy-import-images"))
        )
        XCTAssertEqual(pkgResult.snippetCount, 1)
        XCTAssertNil(pkgResult.injectionPolicies)
        XCTAssertEqual(pkgResult.preferences?.voiceSoundFeedback, true)
        XCTAssertNil(pkgResult.preferences?.macroCounters)

        // Legacy .devtype.zip without injection-policies.json or macroCounters.
        let zipData = try SnippetExporter.devTypePackageZipData(
            from: [SnippetGroup(name: "General", snippets: [snippet])],
            preferences: SyncedPreferencesSnapshot(voiceSoundFeedback: true)
        )
        let zipURL = root.appendingPathComponent("Legacy.devtype.zip")
        try zipData.write(to: zipURL, options: .atomic)
        let zipResult = try DevTypeJSONImporter.importPackageZip(
            zipURL,
            imageStore: ImageAttachmentStore(directory: try makeSubdir("legacy-zip-images"))
        )
        XCTAssertEqual(zipResult.snippetCount, 1)
        XCTAssertNil(zipResult.injectionPolicies)
        XCTAssertNil(zipResult.preferences?.macroCounters)
    }

    func testImportPackageRejectsSymlinkedInjectionPoliciesSidecar() throws {
        let pkg = root.appendingPathComponent("SymlinkPolicy.devtype", isDirectory: true)
        try LibraryPackage.ensurePackageStructure(at: pkg)
        let snippet = SnippetModel(title: "Hi", triggerKeyword: ":hi", replacementText: "Hello")
        try SnippetStore.exportLibraryData(groups: [SnippetGroup(name: "General", snippets: [snippet])])
            .write(to: LibraryPackage.snippetsFileURL(in: pkg))

        let outside = root.appendingPathComponent("outside-policies.json")
        try AppInjectionPolicyStore.encodeSnapshot(AppInjectionPolicySnapshot()).write(to: outside)
        try FileManager.default.createSymbolicLink(
            at: LibraryPackage.injectionPoliciesFileURL(in: pkg),
            withDestinationURL: outside
        )

        XCTAssertThrowsError(try DevTypeJSONImporter.importPackage(pkg)) { error in
            XCTAssertEqual(error as? SnippetImporter.ImportError, .unsafeArchiveEntry)
        }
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
            preferencesStore: SyncedPreferencesStore(defaults: defaults, localDirectory: home),
            injectionPolicyStore: AppInjectionPolicyStore(localDirectory: home)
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

        let policySnapshot = AppInjectionPolicySnapshot(
            globalPolicy: AppInjectionPolicy(backend: .unicode)
        )
        try AppInjectionPolicyStore.encodeSnapshot(policySnapshot)
            .write(to: local.appendingPathComponent(LibraryPackage.injectionPoliciesFileName))
        let policyStore = AppInjectionPolicyStore(localDirectory: local)
        XCTAssertEqual(policyStore.globalPolicy().backend, .unicode)
        XCTAssertFalse(policyStore.isFollowingLibraryPackage)
        XCTAssertEqual(policyStore.activeFileURL.deletingLastPathComponent().standardizedFileURL,
                       local.standardizedFileURL)
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: looseSyncFolder.appendingPathComponent(LibraryPackage.injectionPoliciesFileName).path
        ))
    }

    func testRelocationMovesOnlyItsOwnSidecarsAndOnlyIntoAPackage() throws {
        let home = try makeSubdir("sidecar-home")
        try JSONEncoder().encode(["com.example.Local"])
            .write(to: home.appendingPathComponent(LibraryPackage.mutedAppsFileName))
        try AppInjectionPolicyStore.encodeSnapshot(
            AppInjectionPolicySnapshot(
                globalPolicy: AppInjectionPolicy(backend: .clipboard),
                appPolicies: ["com.example.LocalApp": AppInjectionPolicy(backend: .unicode)]
            )
        ).write(to: home.appendingPathComponent(LibraryPackage.injectionPoliciesFileName))
        let previous = SnippetStore.activeLibraryDirectory
        defer { SnippetStore.setActiveLibraryDirectory(previous) }
        // A local library, as at launch; an earlier test may have left a package active.
        SnippetStore.setActiveLibraryDirectory(home)
        let muteStore = AppMuteStore(localDirectory: home)
        let prefsStore = SyncedPreferencesStore(defaults: defaults, localDirectory: home)
        let policyStore = AppInjectionPolicyStore(localDirectory: home)
        let store = SnippetStore(
            location: .init(fileURL: home.appendingPathComponent("snippets.json"), expectsExistingLibrary: false),
            deviceDefaults: defaults,
            localSupportDirectory: home,
            watcherFactory: { _ in nil },
            muteStore: muteStore,
            preferencesStore: prefsStore,
            injectionPolicyStore: policyStore
        )
        XCTAssertEqual(muteStore.allMuted(), ["com.example.Local"])
        XCTAssertEqual(policyStore.policy(for: "com.example.LocalApp")?.backend, .unicode)
        let sharedMuteFile = AppMuteStore.shared.activeFileURL
        let sharedPolicyFile = AppInjectionPolicyStore.shared.activeFileURL

        // Into a package: the injected stores follow it and carry the local list and rules along.
        let cloud = try makeSubdir("sidecar-cloud")
        XCTAssertTrue(store.saveSnippetsAs(toDirectory: cloud).success)
        let package = LibraryPackage.packageURL(in: cloud)
        XCTAssertTrue(muteStore.isFollowingLibraryPackage)
        XCTAssertTrue(prefsStore.isFollowingLibraryPackage)
        XCTAssertTrue(policyStore.isFollowingLibraryPackage)
        XCTAssertEqual(AppMuteStore(fileURL: LibraryPackage.mutedAppsFileURL(in: package)).allMuted(),
                       ["com.example.Local"])
        XCTAssertEqual(
            AppInjectionPolicyStore(fileURL: LibraryPackage.injectionPoliciesFileURL(in: package))
                .policy(for: "com.example.LocalApp")?.backend,
            .unicode
        )
        XCTAssertEqual(AppMuteStore.shared.activeFileURL, sharedMuteFile,
                       "a relocation must not move the process-wide mute store")
        XCTAssertEqual(AppInjectionPolicyStore.shared.activeFileURL, sharedPolicyFile,
                       "a relocation must not move the process-wide injection policy store")

        // Mutes and rules made while syncing come back when the library leaves the package.
        muteStore.mute("com.example.Synced")
        policyStore.setPolicy(AppInjectionPolicy(backend: .clipboard), for: "com.example.SyncedApp")
        let looseFolder = try makeSubdir("sidecar-loose")
        let looseFile = looseFolder.appendingPathComponent(SnippetStore.syncedFileName)
        try SnippetStore.exportLibraryData(groups: [SnippetGroup(name: "Loose", snippets: [])]).write(to: looseFile)
        XCTAssertTrue(store.linkToSnippets(at: looseFile).success)
        XCTAssertFalse(muteStore.isFollowingLibraryPackage)
        XCTAssertFalse(prefsStore.isFollowingLibraryPackage)
        XCTAssertFalse(policyStore.isFollowingLibraryPackage)
        XCTAssertEqual(muteStore.activeFileURL.deletingLastPathComponent().standardizedFileURL,
                       home.standardizedFileURL)
        XCTAssertEqual(policyStore.activeFileURL.deletingLastPathComponent().standardizedFileURL,
                       home.standardizedFileURL)
        XCTAssertEqual(AppMuteStore(fileURL: home.appendingPathComponent(LibraryPackage.mutedAppsFileName)).allMuted(),
                       ["com.example.Local", "com.example.Synced"])
        let returnedPolicies = AppInjectionPolicyStore(
            fileURL: home.appendingPathComponent(LibraryPackage.injectionPoliciesFileName)
        )
        XCTAssertEqual(returnedPolicies.policy(for: "com.example.LocalApp")?.backend, .unicode)
        XCTAssertEqual(returnedPolicies.policy(for: "com.example.SyncedApp")?.backend, .clipboard)
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: looseFolder.appendingPathComponent(LibraryPackage.mutedAppsFileName).path
        ), "a loose synced .json library never receives the mute list")
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: looseFolder.appendingPathComponent(LibraryPackage.injectionPoliciesFileName).path
        ), "a loose synced .json library never receives delivery rules")
    }

    func testSecretSyncVaultDigestTrackingAndExternalChangeReconcilesWithoutEchoLoop() throws {
        let pkg = LibraryPackage.packageURL(in: try makeSubdir("external-syncvault-pkg"))
        try LibraryPackage.ensurePackageStructure(at: pkg)
        let passphrase = "correct-horse-battery-staple"
        let fastIterations = SecretSyncVault.minimumIterations

        let supportDir = try makeSubdir("external-syncvault-support")
        let secretStore = SecretStore(backing: InMemorySecretBackingStore())
        let store = SnippetStore(
            location: .init(
                fileURL: LibraryPackage.snippetsFileURL(in: pkg),
                expectsExistingLibrary: false
            ),
            deviceDefaults: defaults,
            localSupportDirectory: supportDir,
            watcherFactory: { _ in nil },
            secretStore: secretStore
        )

        let t1 = Date(timeIntervalSince1970: 1_700_000_000)
        let t2 = Date(timeIntervalSince1970: 1_700_000_100)
        let secret1 = SecretModel(id: UUID(), title: "API Key", label: "prod", createdAt: t1, updatedAt: t1)
        let secret2 = SecretModel(id: UUID(), title: "Old Token", label: "legacy", createdAt: t1, updatedAt: t1)
        _ = secretStore.store("value-v1", for: secret1.id)
        _ = secretStore.store("delete-me", for: secret2.id)
        _ = store.mutateGroups { groups in
            var doc = SnippetDocument(groups: groups)
            doc.secrets = [secret1, secret2]
            groups = doc.transactionGroups
            return true
        }

        // Enabling sync records the written vault digest so self-writes do not trigger echo reloads.
        _ = try SecretSyncVault.enableSync(
            in: pkg,
            passphrase: passphrase,
            snippetStore: store,
            secretStore: secretStore,
            iterations: fastIterations,
            now: t1
        )
        let initialDigest = try XCTUnwrap(SecretSyncVault.currentVaultDigest(in: pkg))
        XCTAssertEqual(SecretSyncVault.lastKnownVaultDigest(for: pkg), initialDigest)
        XCTAssertFalse(SecretSyncVault.hasExternalVaultChange(in: pkg))

        // Simulate another Mac delivering an updated secrets.syncvault into the synced package.
        var rotatedSecret1 = secret1
        rotatedSecret1.updatedAt = t2
        let remoteBytes = try SecretSyncVault.encrypt(
            records: [
                .live(secret: rotatedSecret1, value: "value-v2"),
                .tombstone(id: secret2.id, deletedAt: t2)
            ],
            passphrase: passphrase,
            iterations: fastIterations,
            now: t2
        )
        try FilePermissions.atomicWrite(remoteBytes, to: LibraryPackage.secretSyncVaultURL(in: pkg))
        let remoteDigest = try XCTUnwrap(SecretSyncVault.currentVaultDigest(in: pkg))
        XCTAssertNotEqual(remoteDigest, initialDigest)
        XCTAssertTrue(SecretSyncVault.hasExternalVaultChange(in: pkg))

        // Trigger external change detection on coalesceQueue; it must reconcile outside rmwLock.
        store.externalChangeDetected()

        let deadline = Date().addingTimeInterval(5.0)
        while Date() < deadline {
            if secretStore.secret(for: secret1.id) == "value-v2",
               secretStore.secret(for: secret2.id) == nil,
               store.loadSecrets().map(\.id) == [secret1.id],
               !SecretSyncVault.hasExternalVaultChange(in: pkg) {
                break
            }
            Thread.sleep(forTimeInterval: 0.02)
        }

        XCTAssertEqual(secretStore.secret(for: secret1.id), "value-v2")
        XCTAssertNil(secretStore.secret(for: secret2.id))
        XCTAssertEqual(store.loadSecrets().map(\.id), [secret1.id])
        XCTAssertEqual(SecretSyncVault.lastKnownVaultDigest(for: pkg), remoteDigest)
        XCTAssertFalse(
            SecretSyncVault.hasExternalVaultChange(in: pkg),
            "Reconciled digest must match disk so subsequent watcher events do not loop."
        )

        // Locking clears the tracked digest and disables external vault reconciliation.
        SecretSyncVault.lock(packageURL: pkg)
        XCTAssertNil(SecretSyncVault.lastKnownVaultDigest(for: pkg))
        XCTAssertFalse(SecretSyncVault.hasExternalVaultChange(in: pkg))

        // Re-unlocking and disabling sync also clears the tracked digest.
        _ = try SecretSyncVault.reconcileFromPackage(
            at: pkg,
            passphrase: passphrase,
            snippetStore: store,
            secretStore: secretStore,
            iterations: fastIterations,
            now: t2
        )
        XCTAssertEqual(SecretSyncVault.lastKnownVaultDigest(for: pkg), remoteDigest)
        try SecretSyncVault.disableSync(in: pkg, secretStore: secretStore)
        XCTAssertNil(SecretSyncVault.lastKnownVaultDigest(for: pkg))
        XCTAssertFalse(SecretSyncVault.hasExternalVaultChange(in: pkg))
    }

    // MARK: - 5. Package Sidecar Propagation & AppMuteStore.merge(_:)

    func testPrepareImportPropagatesPackageSidecarsAndVaultNoteForDirectoryAndZip() throws {
        let snippetA = SnippetModel(title: "Alpha", triggerKeyword: ":alpha", replacementText: "One")
        let snippetB = SnippetModel(title: "Beta", triggerKeyword: ":beta", replacementText: "Two")
        let groups = [SnippetGroup(name: "Backup", snippets: [snippetA, snippetB])]
        let muted = ["com.example.AppOne", "com.example.AppTwo"]
        let snapshot = SyncedPreferencesSnapshot(
            expansionUndoEnabled: false,
            appLanguageRawValue: "ja",
            conflictDetectionEnabled: false,
            voiceSoundFeedback: true
        )
        let vaultStub = Data("encrypted-vault-bytes".utf8)

        let pkgURL = root.appendingPathComponent("Exported.devtype", isDirectory: true)
        try SnippetExporter.writeDevTypePackage(
            from: groups,
            to: pkgURL,
            mutedApps: muted,
            preferences: snapshot,
            encryptedSyncVault: vaultStub
        )

        let dirPlan = try SnippetImporter.prepareImport(from: pkgURL)
        XCTAssertEqual(dirPlan.kind, .devTypePackage)
        XCTAssertFalse(dirPlan.isBatchImport)
        XCTAssertEqual(dirPlan.mutedApps, muted)
        XCTAssertEqual(dirPlan.restorableMutedAppCount, 2)
        XCTAssertTrue(dirPlan.hasMutedAppsSidecar)
        XCTAssertTrue(dirPlan.hasPreferencesSidecar)
        XCTAssertTrue(dirPlan.hasRestorableSidecars)
        XCTAssertEqual(dirPlan.preferences?.expansionUndoEnabled, false)
        XCTAssertEqual(dirPlan.preferences?.appLanguageRawValue, "ja")
        XCTAssertEqual(dirPlan.preferences?.conflictDetectionEnabled, false)
        XCTAssertEqual(dirPlan.preferences?.voiceSoundFeedback, true)
        XCTAssertTrue(dirPlan.hasEncryptedSyncVault)
        XCTAssertTrue(dirPlan.notes.contains(.encryptedSyncVaultNotRestored))

        // Overwrite preferences.json with ISO-8601 encoding (as written by SyncedPreferencesStore)
        // and confirm DevTypeJSONImporter still decodes it cleanly.
        let isoPrefsData = try SyncedPreferencesStore.encodeSnapshot(snapshot)
        try isoPrefsData.write(to: LibraryPackage.preferencesFileURL(in: pkgURL), options: .atomic)
        let isoPlan = try SnippetImporter.prepareImport(from: pkgURL)
        XCTAssertEqual(isoPlan.preferences?.appLanguageRawValue, "ja")
        XCTAssertEqual(isoPlan.preferences?.voiceSoundFeedback, true)

        // Remediations preserve sidecar payloads and explicit selection flags.
        let remediated = dirPlan.applyingRemediations(
            excludedSnippetIDs: [snippetB.id],
            restoreMutedApps: true,
            restorePreferences: true
        )
        XCTAssertEqual(remediated.snippetCount, 1)
        XCTAssertEqual(remediated.mutedApps, muted)
        XCTAssertEqual(remediated.preferences?.appLanguageRawValue, "ja")
        XCTAssertTrue(remediated.hasEncryptedSyncVault)
        XCTAssertTrue(remediated.restoreMutedApps)
        XCTAssertTrue(remediated.restorePreferences)
        XCTAssertFalse(remediated.isBatchImport)

        // .devtype.zip round-trip also propagates sidecars and vault flag.
        let zipURL = root.appendingPathComponent("Exported.devtype.zip")
        try SnippetExporter.devTypePackageZipData(
            from: groups,
            mutedApps: muted,
            preferences: snapshot,
            encryptedSyncVault: vaultStub
        ).write(to: zipURL, options: .atomic)

        let zipPlan = try SnippetImporter.prepareImport(from: zipURL)
        XCTAssertEqual(zipPlan.kind, .devTypePackage)
        XCTAssertFalse(zipPlan.isBatchImport)
        XCTAssertEqual(zipPlan.mutedApps, muted)
        XCTAssertEqual(zipPlan.preferences?.appLanguageRawValue, "ja")
        XCTAssertTrue(zipPlan.hasEncryptedSyncVault)
        XCTAssertTrue(zipPlan.notes.contains(.encryptedSyncVaultNotRestored))

        // Multi-package batch import marks isBatchImport = true even when all sources are packages.
        let batchPlan = try SnippetImporter.prepareImport(from: [pkgURL, zipURL])
        XCTAssertTrue(batchPlan.isBatchImport)
        XCTAssertEqual(batchPlan.mutedApps, muted)
        XCTAssertTrue(batchPlan.hasPreferencesSidecar)
        XCTAssertTrue(batchPlan.hasEncryptedSyncVault)
    }

    func testAppMuteStoreMergeUnionsEntriesAndExcludesEmptyAndSelfBundleIDs() {
        let muteFile = root.appendingPathComponent("muted-apps.json")
        let store = AppMuteStore(fileURL: muteFile)
        store.selfBundleIdentifierProvider = { "com.devtype.app" }
        store.mute("com.example.Existing")

        let added = store.merge([
            "com.example.Existing",
            "COM.EXAMPLE.EXISTING",
            "  com.example.Imported  ",
            "",
            "   ",
            "com.devtype.app",
            "COM.DEVTYPE.APP",
            "com.example.Second"
        ])

        XCTAssertEqual(added, 2)
        XCTAssertEqual(
            store.allMuted(),
            ["com.example.Existing", "com.example.Imported", "com.example.Second"]
        )
        XCTAssertFalse(store.isMuted("com.devtype.app"))

        let reloaded = AppMuteStore(fileURL: muteFile)
        XCTAssertEqual(
            reloaded.allMuted(),
            ["com.example.Existing", "com.example.Imported", "com.example.Second"]
        )
    }

    /// #319 decoded `injection-policies.json` with `try?`, so a malformed file looked exactly like
    /// a package without one. It is now reported as an import note.
    func testUnreadableInjectionPoliciesSidecarIsReportedAsANoteNotSilentlyDropped() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("DevTypeBadPolicies-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let pkgURL = root.appendingPathComponent("Bad.devtype", isDirectory: true)
        try SnippetExporter.writeDevTypePackage(
            from: [SnippetGroup(name: "G", snippets: [
                SnippetModel(title: "A", triggerKeyword: ":a", replacementText: "a")
            ])],
            to: pkgURL
        )
        let policiesURL = LibraryPackage.injectionPoliciesFileURL(in: pkgURL)

        try Data("{not json".utf8).write(to: policiesURL)
        let malformed = try SnippetImporter.prepareImport(from: pkgURL)
        XCTAssertNil(malformed.injectionPolicies)
        XCTAssertFalse(malformed.hasInjectionPoliciesSidecar)
        XCTAssertTrue(malformed.notes.contains(.injectionPoliciesUnreadable))

        let future = #"{"version": 99, "globalPolicy": {"backend": "auto"}, "appPolicies": {}}"#
        try Data(future.utf8).write(to: policiesURL)
        XCTAssertTrue(try SnippetImporter.prepareImport(from: pkgURL).notes.contains(.injectionPoliciesUnreadable))

        try AppInjectionPolicyStore.encodeSnapshot(AppInjectionPolicySnapshot(
            appPolicies: ["com.example.A": AppInjectionPolicy(backend: .clipboard)]
        )).write(to: policiesURL)
        let wellFormed = try SnippetImporter.prepareImport(from: pkgURL)
        XCTAssertEqual(wellFormed.injectionPolicies?.appPolicies["com.example.A"]?.backend, .clipboard)
        XCTAssertFalse(wellFormed.notes.contains(.injectionPoliciesUnreadable))
        XCTAssertFalse(wellFormed.restoreInjectionPolicies)
    }

    /// #314 starts vault pushes from the edit path, the external-change watcher, the Secrets
    /// window and Preferences on different queues. Every read-merge-write of `secrets.syncvault`
    /// must be serialized so one push cannot overwrite another's records.
    func testConcurrentSecretSyncVaultPushesNeverOverlap() throws {
        let pkg = LibraryPackage.packageURL(in: try makeSubdir("serialized-syncvault-pkg"))
        try LibraryPackage.ensurePackageStructure(at: pkg)
        let fastIterations = SecretSyncVault.minimumIterations
        let secretStore = SecretStore(backing: InMemorySecretBackingStore())
        let store = SnippetStore(
            location: .init(fileURL: LibraryPackage.snippetsFileURL(in: pkg), expectsExistingLibrary: false),
            deviceDefaults: defaults,
            localSupportDirectory: try makeSubdir("serialized-syncvault-support"),
            watcherFactory: { _ in nil },
            secretStore: secretStore
        )
        defer {
            SecretSyncVault.reconciliationProbe = nil
            SecretSyncVault.lock(packageURL: pkg)
        }

        let t1 = Date(timeIntervalSince1970: 1_700_000_000)
        let secrets = (0..<6).map { index in
            SecretModel(id: UUID(), title: "Key \(index)", label: "l\(index)", createdAt: t1, updatedAt: t1)
        }
        _ = secretStore.store("seed", for: secrets[0].id)
        _ = store.mutateGroups { groups in
            var doc = SnippetDocument(groups: groups)
            doc.secrets = [secrets[0]]
            groups = doc.transactionGroups
            return true
        }
        _ = try SecretSyncVault.enableSync(
            in: pkg,
            passphrase: "correct-horse-battery-staple",
            snippetStore: store,
            secretStore: secretStore,
            iterations: fastIterations,
            now: t1
        )

        // New local records give the concurrent pushes something to write.
        for secret in secrets.dropFirst() {
            _ = secretStore.store("value-\(secret.title)", for: secret.id)
        }
        _ = store.mutateGroups { groups in
            var doc = SnippetDocument(groups: groups)
            doc.secrets = secrets
            groups = doc.transactionGroups
            return true
        }

        let counterLock = NSLock()
        var active = 0
        var maximumActive = 0
        var reconciliations = 0
        SecretSyncVault.reconciliationProbe = { entering in
            counterLock.lock()
            if entering {
                active += 1
                reconciliations += 1
                maximumActive = max(maximumActive, active)
            } else {
                active -= 1
            }
            counterLock.unlock()
            if entering { Thread.sleep(forTimeInterval: 0.02) }
        }

        let failures = NSLock()
        var errors: [Error] = []
        DispatchQueue.concurrentPerform(iterations: 6) { _ in
            do {
                _ = try SecretSyncVault.pushLocalChangesIfUnlocked(
                    in: pkg,
                    snippetStore: store,
                    secretStore: secretStore,
                    iterations: fastIterations
                )
            } catch {
                failures.lock()
                errors.append(error)
                failures.unlock()
            }
        }

        XCTAssertTrue(errors.isEmpty, "\(errors)")
        XCTAssertEqual(reconciliations, 6)
        XCTAssertEqual(maximumActive, 1, "two vault reconciliations overlapped")
        let payload = try SecretSyncVault.decrypt(
            SecretSyncVault.readEncryptedVault(in: pkg),
            passphrase: "correct-horse-battery-staple"
        )
        XCTAssertEqual(Set(payload.records.map(\.id)), Set(secrets.map(\.id)))
    }

    func testRelocationLocksPreviousPackageAndReportsLockedSecretSyncVault() throws {
        let fastIterations = SecretSyncVault.minimumIterations
        let passphrase = "relocation-secret-sync-passphrase"

        let dirA = try makeSubdir("pkg-a-host")
        let dirB = try makeSubdir("pkg-b-host")
        let dirC = try makeSubdir("pkg-c-host")

        let pkgA = LibraryPackage.packageURL(in: dirA)
        let pkgB = LibraryPackage.packageURL(in: dirB)
        let pkgC = LibraryPackage.packageURL(in: dirC)
        try LibraryPackage.ensurePackageStructure(at: pkgA)
        try LibraryPackage.ensurePackageStructure(at: pkgB)
        try LibraryPackage.ensurePackageStructure(at: pkgC)

        // Seed pkgB and pkgC with valid snippets.json files, and put a secrets.syncvault only in pkgB.
        let emptyLibrary = try SnippetStore.encodeLibrary([])
        try emptyLibrary.write(to: LibraryPackage.snippetsFileURL(in: pkgB))
        try emptyLibrary.write(to: LibraryPackage.snippetsFileURL(in: pkgC))
        let remoteSecret = SecretModel(id: UUID(), title: "Remote", label: "r")
        let vaultBBytes = try SecretSyncVault.encrypt(
            records: [.live(secret: remoteSecret, value: "remote-val")],
            passphrase: passphrase,
            iterations: fastIterations
        )
        try SecretSyncVault.writeEncryptedVault(vaultBBytes, in: pkgB)

        let secretStore = SecretStore(backing: InMemorySecretBackingStore())
        let store = SnippetStore(
            location: .init(fileURL: LibraryPackage.snippetsFileURL(in: pkgA), expectsExistingLibrary: false),
            deviceDefaults: defaults,
            localSupportDirectory: root,
            watcherFactory: { _ in nil },
            secretStore: secretStore
        )
        let localSecret = SecretModel(id: UUID(), title: "Local", label: "l")
        _ = secretStore.store("local-val", for: localSecret.id)
        _ = store.mutateGroups { groups in
            var doc = SnippetDocument(groups: groups)
            doc.secrets = [localSecret]
            groups = doc.transactionGroups
            return true
        }

        _ = try SecretSyncVault.enableSync(
            in: pkgA,
            passphrase: passphrase,
            snippetStore: store,
            secretStore: secretStore,
            iterations: fastIterations
        )
        XCTAssertTrue(SecretSyncVault.isUnlocked(for: pkgA))

        // Link to pkgB (contains a locked secrets.syncvault): pkgA must be locked and flag must be true.
        let linkBResult = store.linkToSnippets(at: pkgB)
        XCTAssertTrue(linkBResult.success)
        XCTAssertFalse(SecretSyncVault.isUnlocked(for: pkgA), "Previous package must be locked on relocation")
        XCTAssertFalse(SecretSyncVault.isUnlocked(for: pkgB), "Passphrase must never carry across packages")
        XCTAssertTrue(linkBResult.hasLockedSecretSyncVault)

        // Link to pkgC (no secrets.syncvault): flag must be false.
        let linkCResult = store.linkToSnippets(at: pkgC)
        XCTAssertTrue(linkCResult.success)
        XCTAssertFalse(linkCResult.hasLockedSecretSyncVault)
    }

    func testMoveLibraryTransfersUnlockedSecretSyncVaultAndTombstones() throws {
        defer { SecretSyncVault.resetSessionForTesting() }
        let fastIterations = SecretSyncVault.minimumIterations
        let passphrase = "move-library-unlocked-handoff-passphrase"

        let dirA = try makeSubdir("move-unlocked-a")
        let dirB = try makeSubdir("move-unlocked-b")
        let pkgA = LibraryPackage.packageURL(in: dirA)
        let pkgB = LibraryPackage.packageURL(in: dirB)
        try LibraryPackage.ensurePackageStructure(at: pkgA)

        let secretStore = SecretStore(backing: InMemorySecretBackingStore())
        let store = SnippetStore(
            location: .init(fileURL: LibraryPackage.snippetsFileURL(in: pkgA), expectsExistingLibrary: false),
            deviceDefaults: defaults,
            localSupportDirectory: root,
            watcherFactory: { _ in nil },
            secretStore: secretStore
        )

        let liveSecret = SecretModel(id: UUID(), title: "API Key", label: "api")
        _ = secretStore.store("secret-token-123", for: liveSecret.id)
        _ = store.mutateGroups { groups in
            var doc = SnippetDocument(groups: groups)
            doc.secrets = [liveSecret]
            groups = doc.transactionGroups
            return true
        }

        _ = try SecretSyncVault.enableSync(
            in: pkgA,
            passphrase: passphrase,
            snippetStore: store,
            secretStore: secretStore,
            iterations: fastIterations
        )
        XCTAssertTrue(SecretSyncVault.isUnlocked(for: pkgA))
        let originalVaultBytes = try SecretSyncVault.readEncryptedVault(in: pkgA)

        let deletedID = UUID()
        let deletedAt = Date()
        SecretSyncVault.recordLocalDeletion(
            id: deletedID,
            packageURL: pkgA,
            at: deletedAt,
            secretStore: secretStore
        )
        XCTAssertEqual(SecretSyncVault.localTombstones(for: pkgA, secretStore: secretStore)[deletedID], deletedAt)

        let moveResult = store.saveSnippetsAs(toDirectory: dirB)
        XCTAssertTrue(moveResult.success, "Move Library failed: \(moveResult.message ?? "")")
        XCTAssertFalse(moveResult.hasLockedSecretSyncVault)
        XCTAssertTrue(moveResult.secretSyncVaultRemainedUnlocked)
        XCTAssertFalse(moveResult.secretSyncVaultMigrated)
        XCTAssertFalse(SecretSyncVault.isUnlocked(for: pkgA), "Previous package must be locked after move")
        XCTAssertTrue(SecretSyncVault.isUnlocked(for: pkgB), "Destination package must stay unlocked after move")
        XCTAssertTrue(SecretSyncVault.hasSyncVault(in: pkgB))
        XCTAssertEqual(try SecretSyncVault.readEncryptedVault(in: pkgB), originalVaultBytes)

        // Verify 0600 permissions on migrated vault.
        let attrs = try FileManager.default.attributesOfItem(atPath: SecretSyncVault.vaultURL(in: pkgB).path)
        let mode = (attrs[.posixPermissions] as? Int ?? 0) & 0o777
        XCTAssertEqual(mode, 0o600)

        // Verify pending deletion tombstones moved from pkgA to pkgB.
        XCTAssertTrue(SecretSyncVault.localTombstones(for: pkgA, secretStore: secretStore).isEmpty)
        XCTAssertEqual(
            SecretSyncVault.localTombstones(for: pkgB, secretStore: secretStore)[deletedID]?.timeIntervalSince1970 ?? 0,
            deletedAt.timeIntervalSince1970,
            accuracy: 1.0
        )

        // Verify subsequent background push succeeds at the new path without re-unlocking.
        let pushed = try SecretSyncVault.pushLocalChangesIfUnlocked(
            in: pkgB,
            snippetStore: store,
            secretStore: secretStore,
            iterations: fastIterations
        )
        XCTAssertTrue(pushed)
        let decrypted = try SecretSyncVault.decrypt(
            SecretSyncVault.readEncryptedVault(in: pkgB),
            passphrase: passphrase
        )
        XCTAssertTrue(decrypted.records.contains { $0.id == liveSecret.id && !$0.isDeleted })
        XCTAssertTrue(decrypted.records.contains { $0.id == deletedID && $0.isDeleted })
    }

    func testMoveLibraryAsyncDigestMismatchFallsBackToLocked() throws {
        defer { SecretSyncVault.resetSessionForTesting() }
        let fastIterations = SecretSyncVault.minimumIterations
        let passphrase = "move-library-digest-mismatch-passphrase"

        let dirA = try makeSubdir("move-mismatch-a")
        let dirB = try makeSubdir("move-mismatch-b")
        let pkgA = LibraryPackage.packageURL(in: dirA)
        let pkgB = LibraryPackage.packageURL(in: dirB)
        try LibraryPackage.ensurePackageStructure(at: pkgA)

        let secretStore = SecretStore(backing: InMemorySecretBackingStore())
        let store = SnippetStore(
            location: .init(fileURL: LibraryPackage.snippetsFileURL(in: pkgA), expectsExistingLibrary: false),
            deviceDefaults: defaults,
            localSupportDirectory: root,
            watcherFactory: { _ in nil },
            secretStore: secretStore
        )

        _ = try SecretSyncVault.enableSync(
            in: pkgA,
            passphrase: passphrase,
            snippetStore: store,
            secretStore: secretStore,
            iterations: fastIterations
        )
        XCTAssertTrue(SecretSyncVault.isUnlocked(for: pkgA))

        let swappedVault = try SecretSyncVault.encrypt(
            records: [],
            passphrase: "different-passphrase",
            iterations: fastIterations
        )

        let done = expectation(description: "saveSnippetsAsAsync completed")
        var result: SnippetStore.RelocationResult?
        store.saveSnippetsAsAsync(
            toDirectory: dirB,
            beforeCommitHook: {
                try? SecretSyncVault.writeEncryptedVault(swappedVault, in: pkgB)
            },
            completion: { moveResult in
                result = moveResult
                done.fulfill()
            }
        )
        wait(for: [done], timeout: 10.0)

        let moveResult = try XCTUnwrap(result)
        XCTAssertTrue(moveResult.success)
        XCTAssertFalse(SecretSyncVault.isUnlocked(for: pkgA))
        XCTAssertFalse(SecretSyncVault.isUnlocked(for: pkgB), "Digest mismatch must decline session handoff")
        XCTAssertTrue(moveResult.hasLockedSecretSyncVault)
        XCTAssertFalse(moveResult.secretSyncVaultRemainedUnlocked)
        XCTAssertTrue(moveResult.secretSyncVaultMigrated)
    }

    func testMoveLibraryMigratesLockedSecretSyncVaultWithoutUnlocking() throws {
        defer { SecretSyncVault.resetSessionForTesting() }
        let fastIterations = SecretSyncVault.minimumIterations
        let passphrase = "move-library-locked-passphrase"

        let dirA = try makeSubdir("move-locked-a")
        let dirB = try makeSubdir("move-locked-b")
        let pkgA = LibraryPackage.packageURL(in: dirA)
        let pkgB = LibraryPackage.packageURL(in: dirB)
        try LibraryPackage.ensurePackageStructure(at: pkgA)

        let secretStore = SecretStore(backing: InMemorySecretBackingStore())
        let store = SnippetStore(
            location: .init(fileURL: LibraryPackage.snippetsFileURL(in: pkgA), expectsExistingLibrary: false),
            deviceDefaults: defaults,
            localSupportDirectory: root,
            watcherFactory: { _ in nil },
            secretStore: secretStore
        )

        let vaultBytes = try SecretSyncVault.encrypt(
            records: [],
            passphrase: passphrase,
            iterations: fastIterations
        )
        try SecretSyncVault.writeEncryptedVault(vaultBytes, in: pkgA)
        SecretSyncVault.lock(packageURL: pkgA)
        XCTAssertFalse(SecretSyncVault.isUnlocked(for: pkgA))

        let moveResult = store.saveSnippetsAs(toDirectory: dirB)
        XCTAssertTrue(moveResult.success)
        XCTAssertTrue(SecretSyncVault.hasSyncVault(in: pkgB))
        XCTAssertEqual(try SecretSyncVault.readEncryptedVault(in: pkgB), vaultBytes)
        XCTAssertFalse(SecretSyncVault.isUnlocked(for: pkgB))
        XCTAssertTrue(moveResult.hasLockedSecretSyncVault)
        XCTAssertFalse(moveResult.secretSyncVaultRemainedUnlocked)
        XCTAssertTrue(moveResult.secretSyncVaultMigrated)
    }

    func testMoveLibraryOverwritingExistingPackageBacksUpAndReplacesOldVault() throws {
        defer { SecretSyncVault.resetSessionForTesting() }
        let fastIterations = SecretSyncVault.minimumIterations
        let passphrase = "overwrite-vault-passphrase"

        let dirA = try makeSubdir("overwrite-vault-a")
        let dirB = try makeSubdir("overwrite-vault-b")
        let pkgA = LibraryPackage.packageURL(in: dirA)
        let pkgB = LibraryPackage.packageURL(in: dirB)
        try LibraryPackage.ensurePackageStructure(at: pkgA)
        try LibraryPackage.ensurePackageStructure(at: pkgB)

        let emptyLibrary = try SnippetStore.encodeLibrary([])
        try emptyLibrary.write(to: LibraryPackage.snippetsFileURL(in: pkgB))
        let oldSecret = SecretModel(id: UUID(), title: "Old Target", label: "old")
        let oldVaultBytes = try SecretSyncVault.encrypt(
            records: [.live(secret: oldSecret, value: "old-val")],
            passphrase: passphrase,
            iterations: fastIterations
        )
        try SecretSyncVault.writeEncryptedVault(oldVaultBytes, in: pkgB)

        let secretStore = SecretStore(backing: InMemorySecretBackingStore())
        let store = SnippetStore(
            location: .init(fileURL: LibraryPackage.snippetsFileURL(in: pkgA), expectsExistingLibrary: false),
            deviceDefaults: defaults,
            localSupportDirectory: root,
            watcherFactory: { _ in nil },
            secretStore: secretStore
        )
        let sourceSecret = SecretModel(id: UUID(), title: "Source", label: "src")
        _ = secretStore.store("src-val", for: sourceSecret.id)
        _ = store.mutateGroups { groups in
            var doc = SnippetDocument(groups: groups)
            doc.secrets = [sourceSecret]
            groups = doc.transactionGroups
            return true
        }
        _ = try SecretSyncVault.enableSync(
            in: pkgA,
            passphrase: passphrase,
            snippetStore: store,
            secretStore: secretStore,
            iterations: fastIterations
        )
        let sourceVaultBytes = try SecretSyncVault.readEncryptedVault(in: pkgA)

        let result = store.saveSnippetsAs(toDirectory: dirB)
        XCTAssertTrue(result.success, "Overwrite move failed: \(result.message ?? "no message")")
        XCTAssertFalse(result.hasLockedSecretSyncVault)
        XCTAssertTrue(result.secretSyncVaultRemainedUnlocked)
        XCTAssertFalse(result.secretSyncVaultMigrated)
        XCTAssertTrue(SecretSyncVault.isUnlocked(for: pkgB))
        XCTAssertFalse(SecretSyncVault.isUnlocked(for: pkgA))
        XCTAssertEqual(try SecretSyncVault.readEncryptedVault(in: pkgB), sourceVaultBytes)

        let backupDir = root.appendingPathComponent("Backups", isDirectory: true)
        let vaultBackups = try FileManager.default.contentsOfDirectory(atPath: backupDir.path)
            .filter { $0.hasPrefix("secrets-syncvault-pre-save-as-") && $0.hasSuffix(".bak") }
        XCTAssertEqual(vaultBackups.count, 1)
        let backedUpBytes = try Data(contentsOf: backupDir.appendingPathComponent(vaultBackups[0]))
        XCTAssertEqual(backedUpBytes, oldVaultBytes)
    }

    func testMoveLibraryWithoutVaultOverwritingPackageWithStaleVaultBacksUpAndRemovesStaleVault() throws {
        defer { SecretSyncVault.resetSessionForTesting() }
        let fastIterations = SecretSyncVault.minimumIterations
        let passphrase = "stale-vault-passphrase"

        let dirA = try makeSubdir("novault-src")
        let dirB = try makeSubdir("stale-vault-dst")
        let pkgA = LibraryPackage.packageURL(in: dirA)
        let pkgB = LibraryPackage.packageURL(in: dirB)
        try LibraryPackage.ensurePackageStructure(at: pkgA)
        try LibraryPackage.ensurePackageStructure(at: pkgB)

        let emptyLibrary = try SnippetStore.encodeLibrary([])
        try emptyLibrary.write(to: LibraryPackage.snippetsFileURL(in: pkgB))
        let staleSecret = SecretModel(id: UUID(), title: "Stale", label: "stale")
        let staleVaultBytes = try SecretSyncVault.encrypt(
            records: [.live(secret: staleSecret, value: "stale-val")],
            passphrase: passphrase,
            iterations: fastIterations
        )
        try SecretSyncVault.writeEncryptedVault(staleVaultBytes, in: pkgB)

        let secretStore = SecretStore(backing: InMemorySecretBackingStore())
        SecretSyncVault.recordLocalDeletion(id: UUID(), packageURL: pkgB, secretStore: secretStore)
        let store = SnippetStore(
            location: .init(fileURL: LibraryPackage.snippetsFileURL(in: pkgA), expectsExistingLibrary: false),
            deviceDefaults: defaults,
            localSupportDirectory: root,
            watcherFactory: { _ in nil },
            secretStore: secretStore
        )

        let result = store.saveSnippetsAs(toDirectory: dirB)
        XCTAssertTrue(result.success, "Overwrite move without vault failed: \(result.message ?? "no message")")
        XCTAssertFalse(result.hasLockedSecretSyncVault)
        XCTAssertFalse(result.secretSyncVaultRemainedUnlocked)
        XCTAssertFalse(result.secretSyncVaultMigrated)
        XCTAssertFalse(SecretSyncVault.hasSyncVault(in: pkgB))
        XCTAssertTrue(SecretSyncVault.localTombstones(for: pkgB, secretStore: secretStore).isEmpty)

        let backupDir = root.appendingPathComponent("Backups", isDirectory: true)
        let vaultBackups = try FileManager.default.contentsOfDirectory(atPath: backupDir.path)
            .filter { $0.hasPrefix("secrets-syncvault-pre-save-as-") && $0.hasSuffix(".bak") }
        XCTAssertEqual(vaultBackups.count, 1)
        let backedUpBytes = try Data(contentsOf: backupDir.appendingPathComponent(vaultBackups[0]))
        XCTAssertEqual(backedUpBytes, staleVaultBytes)
    }

    func testMoveLibraryMaterializesEvictedSecretSyncVaultAndHandlesTimeoutWithoutFalseWait() throws {
        defer { SecretSyncVault.resetSessionForTesting() }
        let fastIterations = SecretSyncVault.minimumIterations
        let passphrase = "evicted-vault-passphrase"
        let fm = FileManager.default

        // 1. Evicted `.secrets.syncvault.icloud` triggers download and migrates once materialized.
        let dirA = try makeSubdir("evicted-src")
        let dirB = try makeSubdir("evicted-dst")
        let pkgA = LibraryPackage.packageURL(in: dirA)
        let pkgB = LibraryPackage.packageURL(in: dirB)
        try LibraryPackage.ensurePackageStructure(at: pkgA)

        let vaultSecret = SecretModel(id: UUID(), title: "Evicted", label: "ev")
        let vaultBytes = try SecretSyncVault.encrypt(
            records: [.live(secret: vaultSecret, value: "evicted-val")],
            passphrase: passphrase,
            iterations: fastIterations
        )
        let vaultURLA = SecretSyncVault.vaultURL(in: pkgA)
        let placeholderA = SecretSyncVault.evictedPlaceholderURL(in: pkgA)
        try Data("icloud-placeholder".utf8).write(to: placeholderA)

        let storeA = SnippetStore(
            location: .init(fileURL: LibraryPackage.snippetsFileURL(in: pkgA), expectsExistingLibrary: false),
            deviceDefaults: defaults,
            localSupportDirectory: root,
            watcherFactory: { _ in nil },
            secretStore: SecretStore(backing: InMemorySecretBackingStore())
        )
        var requestedDownloads: [URL] = []
        let materializedDone = expectation(description: "evicted vault materialized")
        var materializedResult: SnippetStore.RelocationResult?
        storeA.saveSnippetsAsAsync(
            toDirectory: dirB,
            materializationTimeout: 5.0,
            materializationPollInterval: 0.01,
            startUbiquitousDownload: { url in
                requestedDownloads.append(url)
                if url == vaultURLA {
                    DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.02) {
                        try? vaultBytes.write(to: vaultURLA)
                        try? fm.removeItem(at: placeholderA)
                    }
                }
            },
            completion: { res in
                materializedResult = res
                materializedDone.fulfill()
            }
        )
        wait(for: [materializedDone], timeout: 5.0)

        let moved = try XCTUnwrap(materializedResult)
        XCTAssertTrue(moved.success, "Expected materialized move to succeed: \(moved.message ?? "no message")")
        XCTAssertTrue(requestedDownloads.contains(vaultURLA))
        XCTAssertTrue(moved.hasLockedSecretSyncVault)
        XCTAssertTrue(moved.secretSyncVaultMigrated)
        XCTAssertEqual(try SecretSyncVault.readEncryptedVault(in: pkgB), vaultBytes)

        // 2. Evicted placeholder that never materializes times out cleanly.
        let dirC = try makeSubdir("evicted-timeout-src")
        let dirD = try makeSubdir("evicted-timeout-dst")
        let pkgC = LibraryPackage.packageURL(in: dirC)
        try LibraryPackage.ensurePackageStructure(at: pkgC)
        try Data("icloud-placeholder".utf8).write(to: SecretSyncVault.evictedPlaceholderURL(in: pkgC))

        let storeC = SnippetStore(
            location: .init(fileURL: LibraryPackage.snippetsFileURL(in: pkgC), expectsExistingLibrary: false),
            deviceDefaults: defaults,
            localSupportDirectory: root,
            watcherFactory: { _ in nil },
            secretStore: SecretStore(backing: InMemorySecretBackingStore())
        )
        let timeoutDone = expectation(description: "evicted vault timed out")
        var timeoutResult: SnippetStore.RelocationResult?
        storeC.saveSnippetsAsAsync(
            toDirectory: dirD,
            materializationTimeout: 0.06,
            materializationPollInterval: 0.01,
            startUbiquitousDownload: { _ in },
            completion: { res in
                timeoutResult = res
                timeoutDone.fulfill()
            }
        )
        wait(for: [timeoutDone], timeout: 5.0)

        let timedOut = try XCTUnwrap(timeoutResult)
        XCTAssertFalse(timedOut.success)
        XCTAssertEqual(timedOut.failureKind, .materializationTimedOut(pendingFiles: [SecretSyncVault.fileName]))

        // 3. Package in an iCloud container path with NO vault and NO placeholder never waits or times out.
        let cloudRoot = root
            .appendingPathComponent("com~apple~CloudDocs", isDirectory: true)
            .appendingPathComponent("NoVaultCloud", isDirectory: true)
        try fm.createDirectory(at: cloudRoot, withIntermediateDirectories: true)
        let cloudPkg = LibraryPackage.packageURL(in: cloudRoot)
        try LibraryPackage.ensurePackageStructure(at: cloudPkg)
        let cloudTarget = try makeSubdir("cloud-novault-dst")

        let cloudStore = SnippetStore(
            location: .init(fileURL: LibraryPackage.snippetsFileURL(in: cloudPkg), expectsExistingLibrary: false),
            deviceDefaults: defaults,
            localSupportDirectory: root,
            watcherFactory: { _ in nil },
            secretStore: SecretStore(backing: InMemorySecretBackingStore())
        )
        let noWaitDone = expectation(description: "no-vault iCloud move completed without download wait")
        var noWaitResult: SnippetStore.RelocationResult?
        var unexpectedDownloads: [URL] = []
        cloudStore.saveSnippetsAsAsync(
            toDirectory: cloudTarget,
            materializationTimeout: 0.05,
            materializationPollInterval: 0.01,
            startUbiquitousDownload: { url in
                unexpectedDownloads.append(url)
            },
            completion: { res in
                noWaitResult = res
                noWaitDone.fulfill()
            }
        )
        wait(for: [noWaitDone], timeout: 5.0)

        let cloudMoved = try XCTUnwrap(noWaitResult)
        XCTAssertTrue(cloudMoved.success)
        XCTAssertTrue(unexpectedDownloads.isEmpty)
        XCTAssertFalse(cloudMoved.hasLockedSecretSyncVault)
        XCTAssertFalse(cloudMoved.secretSyncVaultMigrated)
    }

    func testMoveLibraryCancellationRollsBackStagedAndOverwrittenVaultsAndKeepsSourceUnlocked() throws {
        defer { SecretSyncVault.resetSessionForTesting() }
        let fastIterations = SecretSyncVault.minimumIterations
        let passphrase = "move-rollback-passphrase"

        let dirA = try makeSubdir("move-rollback-a")
        let dirB = try makeSubdir("move-rollback-b")
        let dirC = try makeSubdir("move-rollback-c")
        let pkgA = LibraryPackage.packageURL(in: dirA)
        let pkgB = LibraryPackage.packageURL(in: dirB)
        let pkgC = LibraryPackage.packageURL(in: dirC)
        try LibraryPackage.ensurePackageStructure(at: pkgA)
        try LibraryPackage.ensurePackageStructure(at: pkgC)

        let existingCBytes = try SecretSyncVault.encrypt(
            records: [],
            passphrase: "existing-c-passphrase",
            iterations: fastIterations
        )
        try SecretSyncVault.writeEncryptedVault(existingCBytes, in: pkgC)
        SecretSyncVault.lock(packageURL: pkgC)

        let secretStore = SecretStore(backing: InMemorySecretBackingStore())
        let store = SnippetStore(
            location: .init(fileURL: LibraryPackage.snippetsFileURL(in: pkgA), expectsExistingLibrary: false),
            deviceDefaults: defaults,
            localSupportDirectory: root,
            watcherFactory: { _ in nil },
            secretStore: secretStore
        )
        _ = try SecretSyncVault.enableSync(
            in: pkgA,
            passphrase: passphrase,
            snippetStore: store,
            secretStore: secretStore,
            iterations: fastIterations
        )
        XCTAssertTrue(SecretSyncVault.isUnlocked(for: pkgA))

        // 1. Cancel after staging into fresh pkgB -> pkgB vault removed, pkgA stays unlocked.
        let tokenB = SnippetStore.RelocationCancellationToken()
        let doneB = expectation(description: "cancelled move to pkgB")
        var resultB: SnippetStore.RelocationResult?
        store.saveSnippetsAsAsync(
            toDirectory: dirB,
            cancellation: tokenB,
            beforeCommitHook: {
                XCTAssertTrue(SecretSyncVault.hasSyncVault(in: pkgB))
                tokenB.cancel()
            },
            completion: { moveResult in
                resultB = moveResult
                doneB.fulfill()
            }
        )
        wait(for: [doneB], timeout: 10.0)
        XCTAssertEqual(resultB?.failureKind, .cancelled)
        XCTAssertFalse(SecretSyncVault.hasSyncVault(in: pkgB), "Newly staged vault must be removed on rollback")
        XCTAssertTrue(SecretSyncVault.isUnlocked(for: pkgA), "Source session must remain unlocked on rollback")

        // 2. Cancel after overwriting pre-existing pkgC vault -> pkgC restored, pkgA stays unlocked.
        let tokenC = SnippetStore.RelocationCancellationToken()
        let doneC = expectation(description: "cancelled move to pkgC")
        var resultC: SnippetStore.RelocationResult?
        store.saveSnippetsAsAsync(
            toDirectory: dirC,
            cancellation: tokenC,
            beforeCommitHook: {
                tokenC.cancel()
            },
            completion: { moveResult in
                resultC = moveResult
                doneC.fulfill()
            }
        )
        wait(for: [doneC], timeout: 10.0)
        XCTAssertEqual(resultC?.failureKind, .cancelled)
        XCTAssertEqual(try SecretSyncVault.readEncryptedVault(in: pkgC), existingCBytes)
        XCTAssertFalse(SecretSyncVault.isUnlocked(for: pkgC))
        XCTAssertTrue(SecretSyncVault.isUnlocked(for: pkgA))
    }

    func testMoveLibraryRollbackRestoresOverwrittenVaultAndRemovesNewlyStagedVault() throws {
        defer { SecretSyncVault.resetSessionForTesting() }
        let fastIterations = SecretSyncVault.minimumIterations
        let passphrase = "rollback-vault-passphrase"

        let dirA = try makeSubdir("rollback-src")
        let pkgA = LibraryPackage.packageURL(in: dirA)
        try LibraryPackage.ensurePackageStructure(at: pkgA)

        let secretStore = SecretStore(backing: InMemorySecretBackingStore())
        let store = SnippetStore(
            location: .init(fileURL: LibraryPackage.snippetsFileURL(in: pkgA), expectsExistingLibrary: false),
            deviceDefaults: defaults,
            localSupportDirectory: root,
            watcherFactory: { _ in nil },
            secretStore: secretStore
        )
        let secretA = SecretModel(id: UUID(), title: "Src", label: "s")
        _ = secretStore.store("src-secret", for: secretA.id)
        _ = store.mutateGroups { groups in
            var doc = SnippetDocument(groups: groups)
            doc.secrets = [secretA]
            groups = doc.transactionGroups
            return true
        }
        _ = try SecretSyncVault.enableSync(
            in: pkgA,
            passphrase: passphrase,
            snippetStore: store,
            secretStore: secretStore,
            iterations: fastIterations
        )

        // 1. Fresh destination: concurrent edit triggers rollback and deletes newly staged vault.
        let freshDir = try makeSubdir("rollback-fresh-dst")
        let freshPkg = LibraryPackage.packageURL(in: freshDir)
        let freshDone = expectation(description: "fresh rollback finished")
        var freshResult: SnippetStore.RelocationResult?
        store.saveSnippetsAsAsync(
            toDirectory: freshDir,
            afterMaterializationHook: {
                _ = store.mutateGroups { groups in
                    groups.append(SnippetGroup(name: "Concurrent", snippets: []))
                    return true
                }
            },
            completion: { res in
                freshResult = res
                freshDone.fulfill()
            }
        )
        wait(for: [freshDone], timeout: 5.0)
        XCTAssertEqual(freshResult?.failureKind, .concurrentModification)
        XCTAssertFalse(SecretSyncVault.hasSyncVault(in: freshPkg))

        // 2. Existing destination with a vault: concurrent edit restores the original destination vault.
        let existingDir = try makeSubdir("rollback-existing-dst")
        let existingPkg = LibraryPackage.packageURL(in: existingDir)
        try LibraryPackage.ensurePackageStructure(at: existingPkg)
        try SnippetStore.encodeLibrary([]).write(to: LibraryPackage.snippetsFileURL(in: existingPkg))
        let existingSecret = SecretModel(id: UUID(), title: "Existing", label: "e")
        let existingVaultBytes = try SecretSyncVault.encrypt(
            records: [.live(secret: existingSecret, value: "existing-val")],
            passphrase: passphrase,
            iterations: fastIterations
        )
        try SecretSyncVault.writeEncryptedVault(existingVaultBytes, in: existingPkg)

        let existingDone = expectation(description: "overwrite rollback finished")
        var existingResult: SnippetStore.RelocationResult?
        store.saveSnippetsAsAsync(
            toDirectory: existingDir,
            afterMaterializationHook: {
                _ = store.mutateGroups { groups in
                    groups.append(SnippetGroup(name: "Concurrent2", snippets: []))
                    return true
                }
            },
            completion: { res in
                existingResult = res
                existingDone.fulfill()
            }
        )
        wait(for: [existingDone], timeout: 5.0)
        XCTAssertEqual(existingResult?.failureKind, .concurrentModification)
        XCTAssertEqual(try SecretSyncVault.readEncryptedVault(in: existingPkg), existingVaultBytes)

        let backupDir = root.appendingPathComponent("Backups", isDirectory: true)
        let orphanedBackups = (try? FileManager.default.contentsOfDirectory(atPath: backupDir.path))?
            .filter { $0.hasPrefix("secrets-syncvault-") } ?? []
        XCTAssertTrue(orphanedBackups.isEmpty)
    }

    /// #482 backs up a destination vault it cannot read as a hard link. If the move is then rolled
    /// back, the restore cannot read that backup either. The move must say so, keep the backup and
    /// lock the destination, instead of reporting a plain failure and deleting the only copy.
    func testMoveLibraryRollbackThatCannotRestoreTheDestinationVaultKeepsTheBackupAndSaysSo() throws {
        defer { SecretSyncVault.resetSessionForTesting() }
        let fastIterations = SecretSyncVault.minimumIterations
        let passphrase = "restore-failure-passphrase"

        let dirA = try makeSubdir("restore-failure-src")
        let pkgA = LibraryPackage.packageURL(in: dirA)
        try LibraryPackage.ensurePackageStructure(at: pkgA)
        let secretStore = SecretStore(backing: InMemorySecretBackingStore())
        let store = SnippetStore(
            location: .init(fileURL: LibraryPackage.snippetsFileURL(in: pkgA), expectsExistingLibrary: false),
            deviceDefaults: defaults,
            localSupportDirectory: root,
            watcherFactory: { _ in nil },
            secretStore: secretStore
        )
        let secretA = SecretModel(id: UUID(), title: "Src", label: "s")
        _ = secretStore.store("src-secret", for: secretA.id)
        _ = store.mutateGroups { groups in
            var doc = SnippetDocument(groups: groups)
            doc.secrets = [secretA]
            groups = doc.transactionGroups
            return true
        }
        _ = try SecretSyncVault.enableSync(
            in: pkgA,
            passphrase: passphrase,
            snippetStore: store,
            secretStore: secretStore,
            iterations: fastIterations
        )

        // The destination holds a vault this session unlocked, which then becomes unreadable.
        let existingDir = try makeSubdir("restore-failure-dst")
        let existingPkg = LibraryPackage.packageURL(in: existingDir)
        try LibraryPackage.ensurePackageStructure(at: existingPkg)
        try SnippetStore.encodeLibrary([]).write(to: LibraryPackage.snippetsFileURL(in: existingPkg))
        _ = try SecretSyncVault.enableSync(
            in: existingPkg,
            passphrase: passphrase,
            snippetStore: store,
            secretStore: secretStore,
            iterations: fastIterations
        )
        XCTAssertTrue(SecretSyncVault.isUnlocked(for: existingPkg))
        let destinationVault = SecretSyncVault.vaultURL(in: existingPkg)
        let previousDestinationBytes = try SecretSyncVault.readEncryptedVault(in: existingPkg)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: destinationVault.path)

        let done = expectation(description: "rolled-back move finished")
        var result: SnippetStore.RelocationResult?
        store.saveSnippetsAsAsync(
            toDirectory: existingDir,
            afterMaterializationHook: {
                _ = store.mutateGroups { groups in
                    groups.append(SnippetGroup(name: "Concurrent", snippets: []))
                    return true
                }
            },
            completion: { res in
                result = res
                done.fulfill()
            }
        )
        wait(for: [done], timeout: 5.0)
        let outcome = try XCTUnwrap(result)
        XCTAssertFalse(outcome.success)
        XCTAssertEqual(outcome.failureKind, .concurrentModification)
        XCTAssertEqual(outcome.activeLocation.standardizedFileURL, LibraryPackage.snippetsFileURL(in: pkgA).standardizedFileURL)

        // The backup of the destination's previous vault is kept, unchanged, and the result names it.
        let backupDir = root.appendingPathComponent("Backups", isDirectory: true)
        let keptBackups = ((try? FileManager.default.contentsOfDirectory(atPath: backupDir.path)) ?? [])
            .filter { $0.hasPrefix("secrets-syncvault-") }
        XCTAssertEqual(keptBackups.count, 1, "a failed restore must not delete the only copy of the previous vault")
        if let name = keptBackups.first {
            let keptURL = backupDir.appendingPathComponent(name)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: keptURL.path)
            XCTAssertEqual(try Data(contentsOf: keptURL), previousDestinationBytes)
            let failure = try XCTUnwrap(outcome.secretSyncVaultRestoreFailure, "the failed restore must reach the caller")
            XCTAssertEqual(failure.backupURL?.lastPathComponent, name)
            XCTAssertEqual(failure.vaultURL.standardizedFileURL, destinationVault.standardizedFileURL)
        }

        // What is at the destination is no longer the vault this session unlocked, so it is locked.
        // The library that stayed active keeps its session.
        XCTAssertFalse(SecretSyncVault.isUnlocked(for: existingPkg))
        XCTAssertTrue(SecretSyncVault.isUnlocked(for: pkgA))
    }

    func testStopSyncingAndLinkToSnippetsLeaveSecretSyncVaultUntouched() throws {
        defer { SecretSyncVault.resetSessionForTesting() }
        let fastIterations = SecretSyncVault.minimumIterations
        let passphrase = "isolation-vault-passphrase"

        let dirA = try makeSubdir("isolation-src")
        let pkgA = LibraryPackage.packageURL(in: dirA)
        try LibraryPackage.ensurePackageStructure(at: pkgA)

        let secretStore = SecretStore(backing: InMemorySecretBackingStore())
        let store = SnippetStore(
            location: .init(fileURL: LibraryPackage.snippetsFileURL(in: pkgA), expectsExistingLibrary: false),
            deviceDefaults: defaults,
            localSupportDirectory: root,
            watcherFactory: { _ in nil },
            secretStore: secretStore
        )
        _ = try SecretSyncVault.enableSync(
            in: pkgA,
            passphrase: passphrase,
            snippetStore: store,
            secretStore: secretStore,
            iterations: fastIterations
        )
        let originalBytes = try SecretSyncVault.readEncryptedVault(in: pkgA)

        // stopSyncing moves to local default without touching pkgA's vault.
        let stopResult = store.stopSyncing()
        XCTAssertTrue(stopResult.success)
        XCTAssertFalse(stopResult.hasLockedSecretSyncVault)
        XCTAssertFalse(stopResult.secretSyncVaultRemainedUnlocked)
        XCTAssertFalse(stopResult.secretSyncVaultMigrated)
        XCTAssertFalse(SecretSyncVault.isUnlocked(for: pkgA))
        XCTAssertEqual(try SecretSyncVault.readEncryptedVault(in: pkgA), originalBytes)

        // linkToSnippets adopts pkgA without migrating or mutating its vault.
        let linkResult = store.linkToSnippets(at: pkgA)
        XCTAssertTrue(linkResult.success)
        XCTAssertTrue(linkResult.hasLockedSecretSyncVault)
        XCTAssertFalse(linkResult.secretSyncVaultRemainedUnlocked)
        XCTAssertFalse(linkResult.secretSyncVaultMigrated)
        XCTAssertEqual(try SecretSyncVault.readEncryptedVault(in: pkgA), originalBytes)
    }

    // MARK: - Per-Group Package Layout

    func testPerGroupPackageCreationSidecarsAndSecretSyncVault() throws {
        let fm = FileManager.default
        let home = try makeSubdir("pergroup-pkg-home")
        try JSONEncoder().encode(["com.example.Muted"])
            .write(to: home.appendingPathComponent(LibraryPackage.mutedAppsFileName))
        try AppInjectionPolicyStore.encodeSnapshot(
            AppInjectionPolicySnapshot(
                globalPolicy: AppInjectionPolicy(backend: .clipboard),
                appPolicies: ["com.example.Term": AppInjectionPolicy(backend: .unicode)]
            )
        ).write(to: home.appendingPathComponent(LibraryPackage.injectionPoliciesFileName))

        let previous = SnippetStore.activeLibraryDirectory
        defer { SnippetStore.setActiveLibraryDirectory(previous) }
        SnippetStore.setActiveLibraryDirectory(home)

        let muteStore = AppMuteStore(localDirectory: home)
        let prefsStore = SyncedPreferencesStore(defaults: defaults, localDirectory: home)
        let policyStore = AppInjectionPolicyStore(localDirectory: home)
        let secretStore = SecretStore(backing: InMemorySecretBackingStore())
        let store = SnippetStore(
            location: .init(fileURL: home.appendingPathComponent("snippets.json"), expectsExistingLibrary: false),
            deviceDefaults: defaults,
            localSupportDirectory: home,
            watcherFactory: { _ in nil },
            secretStore: secretStore,
            muteStore: muteStore,
            preferencesStore: prefsStore,
            injectionPolicyStore: policyStore
        )

        let groupA = SnippetGroup(name: "Work", snippets: [
            SnippetModel(title: "Greeting", triggerKeyword: ":work", replacementText: "Hello team")
        ])
        let groupB = SnippetGroup(name: "Personal", snippets: [
            SnippetModel(title: "Sign-off", triggerKeyword: ":bye", replacementText: "Cheers")
        ])
        XCTAssertTrue(store.saveGroups([groupA, groupB]).didSave)

        let cloud = try makeSubdir("pergroup-pkg-cloud")
        let moveResult = store.saveSnippetsAs(toDirectory: cloud, layout: .perGroup)
        XCTAssertTrue(moveResult.success, "per-group move failed: \(moveResult.message ?? "no message")")

        let pkg = LibraryPackage.packageURL(in: cloud)
        defer { SecretSyncVault.lock(packageURL: pkg) }

        XCTAssertEqual(store.activePackageURL?.standardizedFileURL, pkg.standardizedFileURL)
        XCTAssertEqual(store.activeLibraryLocation, .package(packageURL: pkg, layout: .perGroup))
        XCTAssertTrue(store.activeLibraryLocation.isPerGroupPackage)
        XCTAssertTrue(store.activeLibraryLocation.isDirectory)
        XCTAssertTrue(fm.fileExists(atPath: LibraryDirectoryFormat.manifestURL(in: pkg).path))
        XCTAssertTrue(fm.fileExists(atPath: LibraryDirectoryFormat.secretsURL(in: pkg).path))
        XCTAssertTrue(fm.fileExists(atPath: LibraryDirectoryFormat.groupsDirectoryURL(in: pkg).path))
        XCTAssertFalse(
            fm.fileExists(atPath: LibraryPackage.snippetsFileURL(in: pkg).path),
            "per-group package must not also contain an active snippets.json"
        )

        // All sidecar stores follow the .devtype package automatically.
        XCTAssertTrue(muteStore.isFollowingLibraryPackage)
        XCTAssertTrue(prefsStore.isFollowingLibraryPackage)
        XCTAssertTrue(policyStore.isFollowingLibraryPackage)
        XCTAssertEqual(
            AppMuteStore(fileURL: LibraryPackage.mutedAppsFileURL(in: pkg)).allMuted(),
            ["com.example.Muted"]
        )
        XCTAssertEqual(
            AppInjectionPolicyStore(fileURL: LibraryPackage.injectionPoliciesFileURL(in: pkg))
                .policy(for: "com.example.Term")?.backend,
            .unicode
        )

        // SecretSyncVault works identically inside a per-group .devtype package.
        let t1 = Date(timeIntervalSince1970: 1_700_000_000)
        let secret = SecretModel(id: UUID(), title: "API Token", label: "tok", createdAt: t1, updatedAt: t1)
        _ = secretStore.store("super-secret", for: secret.id)
        _ = store.mutateGroups { groups in
            var doc = SnippetDocument(groups: groups)
            doc.secrets = [secret]
            groups = doc.transactionGroups
            return true
        }
        let vaultResult = try SecretSyncVault.enableSync(
            in: pkg,
            passphrase: "correct-horse-battery-staple",
            snippetStore: store,
            secretStore: secretStore,
            iterations: SecretSyncVault.minimumIterations,
            now: t1
        )
        XCTAssertEqual(vaultResult.totalRecords, 1)
        XCTAssertTrue(SecretSyncVault.hasSyncVault(in: pkg))

        // Re-opening from persisted defaults resolves back to the per-group package.
        let resolved = SnippetStore.resolveLocation(environment: [:], defaults: defaults)
        XCTAssertEqual(LibraryLocation.resolve(from: resolved.fileURL), .package(packageURL: pkg, layout: .perGroup))
        let reopened = SnippetStore(
            location: resolved,
            deviceDefaults: defaults,
            localSupportDirectory: home,
            watcherFactory: { _ in nil }
        )
        let loadedTriggers = Set(reopened.loadSnippetGroups().flatMap(\.snippets).map(\.triggerKeyword))
        XCTAssertEqual(loadedTriggers, [":work", ":bye"])
    }

    func testConvertPerGroupToSingleFileRefusesWhenDiskDiffersFromTheLoadedLibrary() throws {
        let home = try makeSubdir("convert-disk-home")
        let cloud = try makeSubdir("convert-disk-cloud")
        let previous = SnippetStore.activeLibraryDirectory
        defer { SnippetStore.setActiveLibraryDirectory(previous) }
        SnippetStore.setActiveLibraryDirectory(home)
        let store = SnippetStore(
            location: .init(fileURL: home.appendingPathComponent("snippets.json"), expectsExistingLibrary: false),
            deviceDefaults: defaults,
            localSupportDirectory: home,
            watcherFactory: { _ in nil }
        )
        XCTAssertTrue(store.saveGroups([
            SnippetGroup(name: "Loaded", snippets: [
                SnippetModel(title: "A", triggerKeyword: ":a", replacementText: "A")
            ])
        ]).didSave)
        XCTAssertTrue(store.saveSnippetsAs(toDirectory: cloud, layout: .perGroup).success)
        let pkg = LibraryPackage.packageURL(in: cloud)
        _ = store.loadSnippetGroups()

        // Another Mac adds a group behind this store's back (the watcher is off).
        let synced = SnippetGroup(name: "Synced", snippets: [
            SnippetModel(title: "B", triggerKeyword: ":b", replacementText: "B")
        ])
        let onDisk = try XCTUnwrap(LibraryDirectoryFormat.readDirectory(at: pkg).document)
        _ = try LibraryDirectoryFormat.writeDirectory(
            at: pkg,
            document: SnippetDocument(groups: onDisk.groups + [synced], secrets: onDisk.secrets)
        )

        let result = store.convertPackageLayout(to: .monolithicFile)
        XCTAssertFalse(result.success, "converting from a stale cache would drop the synced group")
        XCTAssertTrue(FileManager.default.fileExists(atPath: LibraryDirectoryFormat.manifestURL(in: pkg).path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: LibraryPackage.snippetsFileURL(in: pkg).path))
    }

    func testInterruptedLayoutSwitchResolvesToTheCompleteSingleFileAndBothLayoutsBlockSaves() throws {
        let fm = FileManager.default
        let root = try makeSubdir("layout-resolve")
        let pkg = LibraryPackage.packageURL(in: root)
        try LibraryPackage.ensurePackageStructure(at: pkg)
        let document = SnippetDocument(groups: [SnippetGroup(name: "G", snippets: [
            SnippetModel(title: "A", triggerKeyword: ":a", replacementText: "A")
        ])])
        try SnippetStore.encodeLibrary(document.groups).write(to: LibraryPackage.snippetsFileURL(in: pkg))
        _ = try LibraryDirectoryFormat.writeDirectory(at: pkg, document: document)

        // Both layouts present: read as per-group, but saving is refused.
        XCTAssertTrue(LibraryLocation.packageHasBothLayouts(at: pkg))
        let both = SnippetStore.loadFrom(
            .init(libraryLocation: LibraryLocation.resolve(from: pkg), expectsExistingLibrary: true),
            backups: LibraryBackupStore(directory: try makeSubdir("layout-resolve-backups"))
        )
        XCTAssertNotNil(both.blocked)

        // A switch interrupted after manifest.json moved aside leaves groups/ behind:
        // the complete snippets.json is the library.
        try fm.removeItem(at: LibraryDirectoryFormat.manifestURL(in: pkg))
        XCTAssertTrue(fm.fileExists(atPath: LibraryDirectoryFormat.groupsDirectoryURL(in: pkg).path))
        XCTAssertEqual(LibraryLocation.resolve(from: pkg), .package(packageURL: pkg, layout: .monolithicFile))

        // Retiring the per-group files moves them aside first and leaves nothing behind.
        _ = try LibraryDirectoryFormat.writeDirectory(at: pkg, document: document)
        try SnippetStore.removePerGroupLayoutFilesThrowing(in: pkg)
        XCTAssertFalse(LibraryDirectoryFormat.hasPerGroupMarkers(at: pkg))
        let leftovers = try fm.contentsOfDirectory(atPath: pkg.path).filter { $0.hasPrefix(".devtype-layout-aside") }
        XCTAssertTrue(leftovers.isEmpty)
    }

    func testPackageImportReadsOnlyGroupFilesTheManifestLists() throws {
        let root = try makeSubdir("import-unlisted")
        let pkg = LibraryPackage.packageURL(in: root)
        try LibraryPackage.ensurePackageStructure(at: pkg)
        let listed = SnippetGroup(name: "Listed", snippets: [
            SnippetModel(title: "A", triggerKeyword: ":a", replacementText: "A")
        ])
        _ = try LibraryDirectoryFormat.writeDirectory(at: pkg, document: SnippetDocument(groups: [listed]))
        let stray = SnippetGroup(name: "Stray", snippets: [
            SnippetModel(title: "S", triggerKeyword: ":s", replacementText: "S")
        ])
        try JSONEncoder().encode(stray).write(
            to: LibraryDirectoryFormat.groupsDirectoryURL(in: pkg).appendingPathComponent("stray-leftover.json")
        )

        let imported = try DevTypeJSONImporter.importPackage(
            pkg,
            imageStore: ImageAttachmentStore(directory: try makeSubdir("import-unlisted-images")),
            richTextStore: RichTextDocumentStore(directory: try makeSubdir("import-unlisted-rich"))
        )
        XCTAssertEqual(imported.groups.map(\.name), ["Listed"])
    }

    func testConvertPackageLayoutRoundTripPreservesSidecarsAndAvoidsDualSources() throws {
        let fm = FileManager.default
        let home = try makeSubdir("convert-pkg-home")
        let cloud = try makeSubdir("convert-pkg-cloud")
        let previous = SnippetStore.activeLibraryDirectory
        defer { SnippetStore.setActiveLibraryDirectory(previous) }
        SnippetStore.setActiveLibraryDirectory(home)

        let muteStore = AppMuteStore(localDirectory: home)
        let prefsStore = SyncedPreferencesStore(defaults: defaults, localDirectory: home)
        let policyStore = AppInjectionPolicyStore(localDirectory: home)
        let store = SnippetStore(
            location: .init(fileURL: home.appendingPathComponent("snippets.json"), expectsExistingLibrary: false),
            deviceDefaults: defaults,
            localSupportDirectory: home,
            watcherFactory: { _ in nil },
            muteStore: muteStore,
            preferencesStore: prefsStore,
            injectionPolicyStore: policyStore
        )

        let groups = [
            SnippetGroup(name: "Engineering", snippets: [
                SnippetModel(title: "PR", triggerKeyword: ":pr", replacementText: "Pull Request")
            ]),
            SnippetGroup(name: "Support", snippets: [
                SnippetModel(title: "Thanks", triggerKeyword: ":ty", replacementText: "Thank you")
            ])
        ]
        XCTAssertTrue(store.saveGroups(groups).didSave)
        XCTAssertTrue(store.saveSnippetsAs(toDirectory: cloud, layout: .monolithicFile).success)

        let pkg = LibraryPackage.packageURL(in: cloud)
        muteStore.mute("com.example.KeepMuted")
        policyStore.setPolicy(AppInjectionPolicy(backend: .unicode), for: "com.example.KeepPolicy")
        let imgFile = LibraryPackage.imagesDirectoryURL(in: pkg).appendingPathComponent("sample.png")
        try makeSamplePNGData().write(to: imgFile)

        // 1. Convert monolithic -> per-group.
        let toPerGroup = store.convertPackageLayout(to: .perGroup)
        XCTAssertTrue(toPerGroup.success, "monolithic -> perGroup failed: \(toPerGroup.message ?? "no message")")
        XCTAssertNotNil(toPerGroup.backupURL, "layout conversion must save a pre-migration backup")
        XCTAssertEqual(store.activeLibraryLocation, .package(packageURL: pkg, layout: .perGroup))
        XCTAssertTrue(fm.fileExists(atPath: LibraryDirectoryFormat.manifestURL(in: pkg).path))
        XCTAssertTrue(fm.fileExists(atPath: LibraryDirectoryFormat.groupsDirectoryURL(in: pkg).path))
        XCTAssertFalse(
            fm.fileExists(atPath: LibraryPackage.snippetsFileURL(in: pkg).path),
            "snippets.json must be removed after converting to per-group layout"
        )
        XCTAssertTrue(fm.fileExists(atPath: imgFile.path), "Images/ must remain untouched")
        XCTAssertEqual(muteStore.allMuted(), ["com.example.KeepMuted"])
        XCTAssertEqual(policyStore.policy(for: "com.example.KeepPolicy")?.backend, .unicode)
        XCTAssertEqual(
            Set(store.loadSnippetGroups().flatMap(\.snippets).map(\.triggerKeyword)),
            [":pr", ":ty"]
        )

        // 2. Convert per-group -> monolithic.
        let toSingle = store.convertPackageLayout(to: .monolithicFile)
        XCTAssertTrue(toSingle.success, "perGroup -> monolithic failed: \(toSingle.message ?? "no message")")
        XCTAssertNotNil(toSingle.backupURL, "layout conversion must save a pre-migration backup")
        XCTAssertEqual(store.activeLibraryLocation, .package(packageURL: pkg, layout: .monolithicFile))
        XCTAssertTrue(fm.fileExists(atPath: LibraryPackage.snippetsFileURL(in: pkg).path))
        XCTAssertFalse(
            fm.fileExists(atPath: LibraryDirectoryFormat.manifestURL(in: pkg).path),
            "manifest.json must be removed after converting to single-file layout"
        )
        XCTAssertFalse(
            fm.fileExists(atPath: LibraryDirectoryFormat.groupsDirectoryURL(in: pkg).path),
            "groups/ must be removed after converting to single-file layout"
        )
        XCTAssertTrue(fm.fileExists(atPath: imgFile.path), "Images/ must remain untouched")
        XCTAssertEqual(muteStore.allMuted(), ["com.example.KeepMuted"])
        XCTAssertEqual(policyStore.policy(for: "com.example.KeepPolicy")?.backend, .unicode)
        XCTAssertEqual(
            Set(store.loadSnippetGroups().flatMap(\.snippets).map(\.triggerKeyword)),
            [":pr", ":ty"]
        )
    }

    func testPerGroupPackageExportAndImportRoundTrip() throws {
        let fm = FileManager.default
        let srcImagesDir = try makeSubdir("pergroup-export-src-img")
        let srcImageStore = ImageAttachmentStore(directory: srcImagesDir)
        let savedImageName = try srcImageStore.save(
            prepared: try srcImageStore.prepareImage(
                data: try makeSamplePNGData(),
                preferredExtension: "png",
                sourceDescription: "logo.png"
            )
        )

        let groups = [
            SnippetGroup(name: "General", snippets: [
                SnippetModel(title: "Hello", triggerKeyword: ":hi", replacementText: "Hello!"),
                SnippetModel(title: "Logo", triggerKeyword: ":logo", replacementText: "", imagePath: savedImageName)
            ]),
            SnippetGroup(name: "Code", snippets: [
                SnippetModel(title: "Guard", triggerKeyword: ":grd", replacementText: "guard let self else { return }")
            ])
        ]
        let mutedApps = ["com.example.Terminal"]
        let policies = AppInjectionPolicySnapshot(
            globalPolicy: AppInjectionPolicy(backend: .clipboard),
            appPolicies: ["com.example.IDE": AppInjectionPolicy(backend: .unicode)]
        )
        let exportOptions = SnippetExporter.Options(includeDisabled: true, imageStore: srcImageStore)

        // 1. Directory `.devtype` package export & import
        let exportedPkg = root.appendingPathComponent("ExportedPerGroup.devtype", isDirectory: true)
        try SnippetExporter.writeDevTypePackage(
            from: groups,
            to: exportedPkg,
            mutedApps: mutedApps,
            injectionPolicies: policies,
            layout: .perGroup,
            options: exportOptions
        )
        XCTAssertTrue(fm.fileExists(atPath: LibraryDirectoryFormat.manifestURL(in: exportedPkg).path))
        XCTAssertTrue(fm.fileExists(atPath: LibraryDirectoryFormat.groupsDirectoryURL(in: exportedPkg).path))
        XCTAssertFalse(fm.fileExists(atPath: LibraryPackage.snippetsFileURL(in: exportedPkg).path))

        let dstImages1 = ImageAttachmentStore(directory: try makeSubdir("pergroup-import-img-1"))
        let importedPkg = try DevTypeJSONImporter.importPackage(exportedPkg, imageStore: dstImages1)
        XCTAssertEqual(importedPkg.groups.map(\.name), ["General", "Code"])
        XCTAssertEqual(importedPkg.snippetCount, 3)
        XCTAssertEqual(importedPkg.imageCount, 1)
        XCTAssertEqual(importedPkg.mutedApps, mutedApps)
        XCTAssertEqual(importedPkg.injectionPolicies?.appPolicies["com.example.IDE"]?.backend, .unicode)

        // 2. `.devtype.zip` archive export & import
        let zipData = try SnippetExporter.devTypePackageZipData(
            from: groups,
            mutedApps: mutedApps,
            injectionPolicies: policies,
            layout: .perGroup,
            options: exportOptions
        )
        let zipURL = root.appendingPathComponent("ExportedPerGroup.devtype.zip")
        try zipData.write(to: zipURL)

        let dstImages2 = ImageAttachmentStore(directory: try makeSubdir("pergroup-import-img-2"))
        let importedZip = try DevTypeJSONImporter.importPackageZip(zipURL, imageStore: dstImages2)
        XCTAssertEqual(importedZip.groups.map(\.name), ["General", "Code"])
        XCTAssertEqual(importedZip.snippetCount, 3)
        XCTAssertEqual(importedZip.imageCount, 1)
        XCTAssertEqual(importedZip.mutedApps, mutedApps)
        XCTAssertEqual(importedZip.injectionPolicies?.appPolicies["com.example.IDE"]?.backend, .unicode)
    }
}
