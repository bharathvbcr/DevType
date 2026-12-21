import Carbon.HIToolbox
import XCTest
@testable import ExpanderEngine

final class AppInjectionPolicyStoreTests: XCTestCase {

    private func makeTempStoreURL() throws -> (dir: URL, fileURL: URL) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("DevTypePolicyStore-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return (dir, dir.appendingPathComponent("injection-policies.json"))
    }

    func testPoliciesPersistAcrossLaunches() throws {
        let (dir, url) = try makeTempStoreURL()
        defer { try? FileManager.default.removeItem(at: dir) }

        let ctrlShiftV = PasteShortcut(
            keyCode: UInt32(kVK_ANSI_V),
            modifiers: [.control, .shift]
        )
        let shiftCmdV = PasteShortcut(
            keyCode: UInt32(kVK_ANSI_V),
            modifiers: [.shift, .command]
        )

        let first = AppInjectionPolicyStore(fileURL: url)
        first.setGlobalPolicy(AppInjectionPolicy(backend: .clipboard, pasteShortcut: ctrlShiftV))
        first.setPolicy(
            AppInjectionPolicy(backend: .unicode, pasteShortcut: nil),
            for: "com.utmapp.UTM"
        )
        first.setPolicy(
            AppInjectionPolicy(backend: .clipboard, pasteShortcut: shiftCmdV),
            for: "com.googlecode.iterm2"
        )

        let reloaded = AppInjectionPolicyStore(fileURL: url)
        XCTAssertEqual(reloaded.globalPolicy(), AppInjectionPolicy(backend: .clipboard, pasteShortcut: ctrlShiftV))
        XCTAssertEqual(
            reloaded.policy(for: "com.utmapp.UTM"),
            AppInjectionPolicy(backend: .unicode, pasteShortcut: nil)
        )
        XCTAssertEqual(
            reloaded.policy(for: "com.googlecode.iterm2"),
            AppInjectionPolicy(backend: .clipboard, pasteShortcut: shiftCmdV)
        )
        XCTAssertEqual(
            reloaded.resolvedPolicy(for: "com.utmapp.UTM"),
            ResolvedInjectionPolicy(
                backend: .unicode,
                pasteShortcut: ctrlShiftV,
                keystrokeDelayMs: 6,
                backspaceDelayMs: 10
            )
        )
        XCTAssertEqual(
            reloaded.resolvedPolicy(for: "com.googlecode.iterm2"),
            ResolvedInjectionPolicy(backend: .clipboard, pasteShortcut: shiftCmdV)
        )
        XCTAssertEqual(
            reloaded.resolvedPolicy(for: "com.apple.TextEdit"),
            ResolvedInjectionPolicy(backend: .clipboard, pasteShortcut: ctrlShiftV)
        )
    }

    func testCanonicalizesChromiumAndSafariWebAppBundleIDs() throws {
        let (dir, url) = try makeTempStoreURL()
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = AppInjectionPolicyStore(fileURL: url)
        let chromePWA = "com.google.Chrome.app.mjoklplbddabcmpepnokjaffbmgbkkgg"
        let safariWebApp = "com.apple.Safari.WebApp.12345678-1234-1234-1234-1234567890AB"
        let shiftCmdV = PasteShortcut(keyCode: UInt32(kVK_ANSI_V), modifiers: [.shift, .command])

        store.setPolicy(AppInjectionPolicy(backend: .unicode, pasteShortcut: shiftCmdV), for: chromePWA)
        XCTAssertEqual(store.policy(for: "com.google.Chrome")?.backend, .unicode)
        XCTAssertEqual(store.resolvedPolicy(for: chromePWA).pasteShortcut, shiftCmdV)
        XCTAssertEqual(store.allAppPolicies().map(\.bundleID), ["com.google.Chrome"])

        store.setPolicy(AppInjectionPolicy(backend: .clipboard, pasteShortcut: nil), for: "com.apple.Safari")
        XCTAssertEqual(store.resolvedPolicy(for: safariWebApp).backend, .clipboard)
    }

    func testRejectsModifierLessPasteShortcuts() throws {
        let (dir, url) = try makeTempStoreURL()
        defer { try? FileManager.default.removeItem(at: dir) }

        XCTAssertNil(PasteShortcut(keyCode: UInt32(kVK_ANSI_V), carbonModifiers: 0))
        let invalid = PasteShortcut(keyCode: UInt32(kVK_ANSI_V), modifiers: [])
        XCTAssertFalse(invalid.hasModifier)
        XCTAssertFalse(invalid.isValid)

        let policy = AppInjectionPolicy(backend: .clipboard, pasteShortcut: invalid)
        XCTAssertNil(policy.pasteShortcut)

        // Even if a hand-edited JSON file omits modifiers, loading strips the invalid shortcut.
        let rawJSON = """
        {
          "version": 1,
          "globalPolicy": {
            "backend": "clipboard",
            "pasteShortcut": { "keyCode": 9, "modifiers": { "rawValue": 0 } }
          },
          "appPolicies": {
            "com.example.App": {
              "backend": "auto",
              "pasteShortcut": { "keyCode": 9, "modifiers": { "rawValue": 0 } }
            }
          }
        }
        """
        try Data(rawJSON.utf8).write(to: url, options: .atomic)

        let store = AppInjectionPolicyStore(fileURL: url)
        XCTAssertNil(store.globalPolicy().pasteShortcut)
        XCTAssertNil(store.policy(for: "com.example.App")?.pasteShortcut)
    }

    func testCaseInsensitiveDeduplicationAndSelfExclusion() throws {
        let (dir, url) = try makeTempStoreURL()
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = AppInjectionPolicyStore(fileURL: url)
        store.selfBundleIdentifierProvider = { "com.devtype.DevType" }

        store.setPolicy(AppInjectionPolicy(backend: .unicode), for: "COM.DEVTYPE.DEVTYPE")
        XCTAssertTrue(store.allAppPolicies().isEmpty)

        store.setPolicy(AppInjectionPolicy(backend: .unicode), for: "com.example.Term")
        store.setPolicy(AppInjectionPolicy(backend: .clipboard), for: "COM.EXAMPLE.TERM")
        XCTAssertEqual(store.allAppPolicies().count, 1)
        XCTAssertEqual(store.policy(for: "com.example.term")?.backend, .clipboard)

        store.removePolicy(for: "com.example.term")
        XCTAssertTrue(store.allAppPolicies().isEmpty)
    }

    func testListenersFireOnMutations() throws {
        let (dir, url) = try makeTempStoreURL()
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = AppInjectionPolicyStore(fileURL: url)
        var notifications = 0
        store.addListener { notifications += 1 }

        store.setGlobalPolicy(AppInjectionPolicy(backend: .unicode))
        store.setPolicy(AppInjectionPolicy(backend: .clipboard), for: "com.example.App")
        store.removePolicy(for: "com.example.App")
        XCTAssertEqual(notifications, 3)
    }

    func testAdoptLibraryDirectoryAndReleaseLibraryPackageRoundTrip() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("DevTypePolicyPackage-\(UUID().uuidString)", isDirectory: true)
        let localDir = root.appendingPathComponent("local", isDirectory: true)
        let pkgDir = root.appendingPathComponent("Library.devtype", isDirectory: true)
        try FileManager.default.createDirectory(at: localDir, withIntermediateDirectories: true)
        try LibraryPackage.ensurePackageStructure(at: pkgDir)
        defer { try? FileManager.default.removeItem(at: root) }

        let previous = SnippetStore.activeLibraryDirectory
        SnippetStore.setActiveLibraryDirectory(localDir)
        defer { SnippetStore.setActiveLibraryDirectory(previous) }

        let store = AppInjectionPolicyStore(localDirectory: localDir)
        store.setGlobalPolicy(AppInjectionPolicy(backend: .clipboard))
        store.setPolicy(AppInjectionPolicy(backend: .unicode), for: "com.example.Local")
        XCTAssertFalse(store.isFollowingLibraryPackage)

        // Move into package: local rules migrate into package/injection-policies.json.
        store.adoptLibraryDirectory(pkgDir, migrateExisting: true)
        XCTAssertTrue(store.isFollowingLibraryPackage)
        XCTAssertEqual(
            store.activeFileURL.standardizedFileURL,
            LibraryPackage.injectionPoliciesFileURL(in: pkgDir).standardizedFileURL
        )

        // Second Mac links the package with migrateExisting: false and sees the migrated rules.
        let secondLocal = root.appendingPathComponent("local-b", isDirectory: true)
        try FileManager.default.createDirectory(at: secondLocal, withIntermediateDirectories: true)
        let secondStore = AppInjectionPolicyStore(localDirectory: secondLocal)
        secondStore.adoptLibraryDirectory(pkgDir, migrateExisting: false)
        XCTAssertEqual(secondStore.globalPolicy().backend, .clipboard)
        XCTAssertEqual(secondStore.policy(for: "com.example.Local")?.backend, .unicode)

        // Edit while syncing, then release back to local storage.
        store.setPolicy(AppInjectionPolicy(backend: .clipboard), for: "com.example.Synced")
        store.releaseLibraryPackage()
        XCTAssertFalse(store.isFollowingLibraryPackage)
        XCTAssertEqual(
            store.activeFileURL.deletingLastPathComponent().standardizedFileURL,
            localDir.standardizedFileURL
        )
        let reloadedLocal = AppInjectionPolicyStore(
            fileURL: localDir.appendingPathComponent(LibraryPackage.injectionPoliciesFileName)
        )
        XCTAssertEqual(reloadedLocal.policy(for: "com.example.Local")?.backend, .unicode)
        XCTAssertEqual(reloadedLocal.policy(for: "com.example.Synced")?.backend, .clipboard)
    }

    func testReloadFromDiskRejectsFutureSchemaAndSymlinksAndSanitizesOnMainThread() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("DevTypePolicyReload-\(UUID().uuidString)", isDirectory: true)
        let pkgDir = root.appendingPathComponent("Reload.devtype", isDirectory: true)
        try LibraryPackage.ensurePackageStructure(at: pkgDir)
        defer { try? FileManager.default.removeItem(at: root) }

        let policyURL = LibraryPackage.injectionPoliciesFileURL(in: pkgDir)
        let store = AppInjectionPolicyStore(fileURL: policyURL)
        store.selfBundleIdentifierProvider = { "com.devtype.DevType" }
        store.setPolicy(AppInjectionPolicy(backend: .unicode), for: "com.example.Initial")

        var notificationCount = 0
        var notifiedOnMain = false
        let reloadExp = expectation(description: "reload notifies listener on main thread")
        store.addListener {
            notificationCount += 1
            notifiedOnMain = Thread.isMainThread
            reloadExp.fulfill()
        }

        // Write a valid v1 update with an uncanonical Chrome PWA ID, self bundle ID, and invalid shortcut.
        let updatedJSON = """
        {
          "version": 1,
          "globalPolicy": {
            "backend": "clipboard",
            "pasteShortcut": { "keyCode": 9, "modifiers": 0 }
          },
          "appPolicies": {
            "com.google.Chrome.app.mjoklplbddabcmpepnokjaffbmgbkkgg": { "backend": "unicode" },
            "COM.DEVTYPE.DEVTYPE": { "backend": "clipboard" }
          }
        }
        """
        try LibraryPackage.coordinatedWriteMember(Data(updatedJSON.utf8), to: policyURL)
        DispatchQueue.global(qos: .utility).async {
            store.reloadFromDisk()
        }
        wait(for: [reloadExp], timeout: 3.0)
        XCTAssertTrue(notifiedOnMain)
        XCTAssertEqual(notificationCount, 1)
        XCTAssertEqual(store.globalPolicy().backend, .clipboard)
        XCTAssertNil(store.globalPolicy().pasteShortcut)
        XCTAssertEqual(store.policy(for: "com.google.Chrome")?.backend, .unicode)
        XCTAssertNil(store.policy(for: "com.devtype.DevType"))

        // Future schema version must be rejected without clobbering in-memory policies or firing listeners.
        let futureJSON = """
        {
          "version": 99,
          "globalPolicy": { "backend": "unicode" },
          "appPolicies": {}
        }
        """
        try LibraryPackage.coordinatedWriteMember(Data(futureJSON.utf8), to: policyURL)
        store.reloadFromDisk()
        XCTAssertEqual(notificationCount, 1)
        XCTAssertEqual(store.globalPolicy().backend, .clipboard)
        XCTAssertEqual(store.policy(for: "com.google.Chrome")?.backend, .unicode)

        // Symlinked injection-policies.json must be rejected via O_NOFOLLOW.
        let outside = root.appendingPathComponent("outside.json")
        let outsideSnapshot = AppInjectionPolicySnapshot(
            globalPolicy: AppInjectionPolicy(backend: .auto),
            appPolicies: ["com.example.Evil": AppInjectionPolicy(backend: .unicode)]
        )
        try AppInjectionPolicyStore.encodeSnapshot(outsideSnapshot).write(to: outside)
        try FileManager.default.removeItem(at: policyURL)
        try FileManager.default.createSymbolicLink(at: policyURL, withDestinationURL: outside)
        store.reloadFromDisk()
        XCTAssertEqual(notificationCount, 1)
        XCTAssertNil(store.policy(for: "com.example.Evil"))
        XCTAssertEqual(store.policy(for: "com.google.Chrome")?.backend, .unicode)
    }

    func testRemoteWatcherReloadsPackageChanges() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("DevTypePolicyWatcher-\(UUID().uuidString)", isDirectory: true)
        let localDir = root.appendingPathComponent("local", isDirectory: true)
        let pkgDir = root.appendingPathComponent("Watched.devtype", isDirectory: true)
        try FileManager.default.createDirectory(at: localDir, withIntermediateDirectories: true)
        try LibraryPackage.ensurePackageStructure(at: pkgDir)
        defer { try? FileManager.default.removeItem(at: root) }

        let previous = SnippetStore.activeLibraryDirectory
        SnippetStore.setActiveLibraryDirectory(localDir)
        defer { SnippetStore.setActiveLibraryDirectory(previous) }

        let store = AppInjectionPolicyStore(localDirectory: localDir)
        store.adoptLibraryDirectory(pkgDir, migrateExisting: true)

        let exp = expectation(description: "DirectoryWatcher reloads remote injection-policies.json")
        var fulfilled = false
        store.addListener {
            if !fulfilled && store.policy(for: "com.example.Remote")?.backend == .unicode {
                fulfilled = true
                exp.fulfill()
            }
        }

        let remoteSnapshot = AppInjectionPolicySnapshot(
            globalPolicy: AppInjectionPolicy(backend: .auto),
            appPolicies: ["com.example.Remote": AppInjectionPolicy(backend: .unicode)]
        )
        try LibraryPackage.coordinatedWriteMember(
            try AppInjectionPolicyStore.encodeSnapshot(remoteSnapshot),
            to: LibraryPackage.injectionPoliciesFileURL(in: pkgDir)
        )

        wait(for: [exp], timeout: 3.0)
        XCTAssertEqual(store.policy(for: "com.example.Remote")?.backend, .unicode)
    }

    func testCurrentSnapshotAndReplaceAllExcludeSelfBundleID() throws {
        let (dir, url) = try makeTempStoreURL()
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = AppInjectionPolicyStore(fileURL: url)
        store.selfBundleIdentifierProvider = { "com.devtype.DevType" }
        let incoming = AppInjectionPolicySnapshot(
            globalPolicy: AppInjectionPolicy(backend: .clipboard),
            appPolicies: [
                "com.example.App": AppInjectionPolicy(backend: .unicode),
                "com.devtype.DevType": AppInjectionPolicy(backend: .clipboard)
            ]
        )
        store.replaceAll(incoming)

        let snapshot = store.currentSnapshot()
        XCTAssertEqual(snapshot.globalPolicy.backend, .clipboard)
        XCTAssertEqual(snapshot.appPolicies["com.example.App"]?.backend, .unicode)
        XCTAssertNil(snapshot.appPolicies["com.devtype.DevType"])
    }

    /// Upgrade with a `.devtype` library already active: earlier builds kept delivery rules only
    /// in Application Support, so the package has no `injection-policies.json`. The store seeds it
    /// from the local file once instead of loading empty defaults.
    func testUpgradeWithAnActivePackageSeedsItFromTheLocalRulesOnce() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("DevTypePolicySeed-\(UUID().uuidString)", isDirectory: true)
        let localDir = root.appendingPathComponent("local", isDirectory: true)
        let pkgDir = root.appendingPathComponent("Upgraded.devtype", isDirectory: true)
        try FileManager.default.createDirectory(at: localDir, withIntermediateDirectories: true)
        try LibraryPackage.ensurePackageStructure(at: pkgDir)
        defer { try? FileManager.default.removeItem(at: root) }

        let localURL = localDir.appendingPathComponent(LibraryPackage.injectionPoliciesFileName)
        try AppInjectionPolicyStore.encodeSnapshot(AppInjectionPolicySnapshot(
            globalPolicy: AppInjectionPolicy(backend: .clipboard),
            appPolicies: ["com.example.Existing": AppInjectionPolicy(backend: .unicode)]
        )).write(to: localURL)

        let previous = SnippetStore.activeLibraryDirectory
        SnippetStore.setActiveLibraryDirectory(pkgDir)
        defer { SnippetStore.setActiveLibraryDirectory(previous) }

        let store = AppInjectionPolicyStore(localDirectory: localDir)
        XCTAssertTrue(store.isFollowingLibraryPackage)
        XCTAssertEqual(store.globalPolicy().backend, .clipboard)
        XCTAssertEqual(store.policy(for: "com.example.Existing")?.backend, .unicode)
        let packageURL = LibraryPackage.injectionPoliciesFileURL(in: pkgDir)
        let seeded = try AppInjectionPolicyStore.decodeSnapshot(from: Data(contentsOf: packageURL))
        XCTAssertEqual(seeded.appPolicies["com.example.Existing"]?.backend, .unicode)

        // Once the package has its own rules they win; the local file is not re-applied.
        store.removePolicy(for: "com.example.Existing")
        try AppInjectionPolicyStore.encodeSnapshot(AppInjectionPolicySnapshot(
            appPolicies: ["com.example.LaterLocal": AppInjectionPolicy(backend: .clipboard)]
        )).write(to: localURL)
        let relaunched = AppInjectionPolicyStore(localDirectory: localDir)
        XCTAssertNil(relaunched.policy(for: "com.example.Existing"))
        XCTAssertNil(relaunched.policy(for: "com.example.LaterLocal"))
        XCTAssertEqual(relaunched.globalPolicy().backend, .clipboard)
    }

    /// Linking a package written by an older build (no `injection-policies.json`) keeps the
    /// current rules and writes them into the package, instead of adopting empty defaults.
    func testLinkingAPackageWithoutDeliveryRulesKeepsAndSeedsTheCurrentRules() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("DevTypePolicyLinkSeed-\(UUID().uuidString)", isDirectory: true)
        let localDir = root.appendingPathComponent("local", isDirectory: true)
        let pkgDir = root.appendingPathComponent("Older.devtype", isDirectory: true)
        try FileManager.default.createDirectory(at: localDir, withIntermediateDirectories: true)
        try LibraryPackage.ensurePackageStructure(at: pkgDir)
        defer { try? FileManager.default.removeItem(at: root) }

        let previous = SnippetStore.activeLibraryDirectory
        SnippetStore.setActiveLibraryDirectory(localDir)
        defer { SnippetStore.setActiveLibraryDirectory(previous) }

        let store = AppInjectionPolicyStore(localDirectory: localDir)
        store.setPolicy(AppInjectionPolicy(backend: .unicode), for: "com.example.Local")
        store.adoptLibraryDirectory(pkgDir, migrateExisting: false)

        XCTAssertTrue(store.isFollowingLibraryPackage)
        XCTAssertEqual(store.policy(for: "com.example.Local")?.backend, .unicode)
        let seeded = try AppInjectionPolicyStore.decodeSnapshot(
            from: Data(contentsOf: LibraryPackage.injectionPoliciesFileURL(in: pkgDir))
        )
        XCTAssertEqual(seeded.appPolicies["com.example.Local"]?.backend, .unicode)
    }

    func testFreshInstallDefaultsPostPasteActionModeToDisabled() throws {
        let (dir, url) = try makeTempStoreURL()
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = AppInjectionPolicyStore(fileURL: url)
        // Unverified pastes post nothing after them unless the user opts in (main's default).
        XCTAssertEqual(AppInjectionPolicyStore.persistenceSchemaVersion, 1)
        XCTAssertEqual(store.resolvedPolicy(for: nil).postPasteActions, .disabled)
        XCTAssertEqual(store.resolvedPolicy(for: "com.google.Chrome").postPasteActions, .disabled)
        XCTAssertEqual(store.resolvedPolicy(for: "com.microsoft.VSCode").postPasteActions, .disabled)
        XCTAssertEqual(store.resolvedPolicy(for: "com.apple.Terminal").postPasteActions, .disabled)
    }

    func testV1FileWithoutPostPasteActionsLoadsAndStaysV1WithoutDataLoss() throws {
        let (dir, url) = try makeTempStoreURL()
        defer { try? FileManager.default.removeItem(at: dir) }

        let v1JSON = """
        {
          "version": 1,
          "globalPolicy": {
            "backend": "clipboard",
            "pasteShortcut": { "keyCode": 9, "modifiers": 10 }
          },
          "appPolicies": {
            "com.utmapp.UTM": {
              "backend": "unicode"
            },
            "com.googlecode.iterm2": {
              "backend": "clipboard",
              "pasteShortcut": { "keyCode": 9, "modifiers": 9 }
            }
          }
        }
        """
        try Data(v1JSON.utf8).write(to: url, options: .atomic)

        let store = AppInjectionPolicyStore(fileURL: url)
        let ctrlShiftV = PasteShortcut(keyCode: UInt32(kVK_ANSI_V), modifiers: [.control, .shift])
        let shiftCmdV = PasteShortcut(keyCode: UInt32(kVK_ANSI_V), modifiers: [.shift, .command])

        XCTAssertEqual(store.globalPolicy().backend, .clipboard)
        XCTAssertEqual(store.globalPolicy().pasteShortcut, ctrlShiftV)
        XCTAssertEqual(store.resolvedPolicy(for: nil).postPasteActions, .disabled)
        XCTAssertEqual(store.resolvedPolicy(for: "com.utmapp.UTM").backend, .unicode)
        XCTAssertEqual(store.resolvedPolicy(for: "com.utmapp.UTM").pasteShortcut, ctrlShiftV)
        XCTAssertEqual(store.resolvedPolicy(for: "com.utmapp.UTM").postPasteActions, .disabled)
        XCTAssertEqual(store.resolvedPolicy(for: "com.googlecode.iterm2").pasteShortcut, shiftCmdV)
        XCTAssertEqual(store.resolvedPolicy(for: "com.googlecode.iterm2").postPasteActions, .disabled)

        // Writing a rule that uses the additive field keeps the file at v1, so older readers and
        // package-synced Macs still load it, while preserving existing rules.
        store.setPolicy(
            AppInjectionPolicy(backend: .auto, postPasteActions: .cursorAndTrailingKeys),
            for: "com.microsoft.VSCode"
        )
        let writtenData = try Data(contentsOf: url)
        let jsonObject = try JSONSerialization.jsonObject(with: writtenData) as? [String: Any]
        XCTAssertEqual(jsonObject?["version"] as? Int, 1)

        let reloaded = AppInjectionPolicyStore(fileURL: url)
        XCTAssertEqual(reloaded.resolvedPolicy(for: "com.utmapp.UTM").backend, .unicode)
        XCTAssertEqual(reloaded.resolvedPolicy(for: "com.googlecode.iterm2").pasteShortcut, shiftCmdV)
        XCTAssertEqual(
            reloaded.resolvedPolicy(for: "com.microsoft.VSCode").postPasteActions,
            .cursorAndTrailingKeys
        )
    }

    func testPerAppPostPasteActionModeResolutionPrecedence() throws {
        let (dir, url) = try makeTempStoreURL()
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = AppInjectionPolicyStore(fileURL: url)
        store.setGlobalPolicy(AppInjectionPolicy(backend: .auto, postPasteActions: .disabled))
        store.setPolicy(
            AppInjectionPolicy(backend: .unicode, postPasteActions: nil),
            for: "com.utmapp.UTM"
        )
        store.setPolicy(
            AppInjectionPolicy(backend: .auto, postPasteActions: .cursorAndTrailingKeys),
            for: "com.apple.Terminal"
        )
        store.setPolicy(
            AppInjectionPolicy(backend: .auto, postPasteActions: .cursorOnly),
            for: "com.google.Chrome"
        )

        // Unconfigured app inherits global (.disabled).
        XCTAssertEqual(store.resolvedPolicy(for: "com.tinyspeck.slackmacgap").postPasteActions, .disabled)
        // Per-app rule with nil postPasteActions inherits global (.disabled).
        XCTAssertEqual(store.resolvedPolicy(for: "com.utmapp.UTM").postPasteActions, .disabled)
        // Explicit per-app overrides take precedence over global.
        XCTAssertEqual(store.resolvedPolicy(for: "com.apple.Terminal").postPasteActions, .cursorAndTrailingKeys)
        XCTAssertEqual(store.resolvedPolicy(for: "com.google.Chrome").postPasteActions, .cursorOnly)
        // Chromium PWA canonicalizes to Chrome's per-app rule.
        XCTAssertEqual(
            store.resolvedPolicy(for: "com.google.Chrome.app.mjoklplbddabcmpepnokjaffbmgbkkgg").postPasteActions,
            .cursorOnly
        )
    }

    func testV1FileWithoutForcePlainTextDefaultsToFalseAndStaysV1() throws {
        let (dir, url) = try makeTempStoreURL()
        defer { try? FileManager.default.removeItem(at: dir) }

        let v1JSON = """
        {
          "version": 1,
          "globalPolicy": {
            "backend": "auto",
            "postPasteActions": "cursorOnly"
          },
          "appPolicies": {
            "com.apple.Terminal": {
              "backend": "unicode"
            }
          }
        }
        """
        try Data(v1JSON.utf8).write(to: url, options: .atomic)

        let store = AppInjectionPolicyStore(fileURL: url)
        XCTAssertNil(store.globalPolicy().forcePlainText)
        XCTAssertFalse(store.resolvedPolicy(for: nil).forcePlainText)
        XCTAssertNil(store.policy(for: "com.apple.Terminal")?.forcePlainText)
        XCTAssertFalse(store.resolvedPolicy(for: "com.apple.Terminal").forcePlainText)

        store.setPolicy(
            AppInjectionPolicy(backend: .unicode, forcePlainText: true),
            for: "com.apple.Terminal"
        )
        let writtenData = try Data(contentsOf: url)
        let jsonObject = try JSONSerialization.jsonObject(with: writtenData) as? [String: Any]
        XCTAssertEqual(jsonObject?["version"] as? Int, 1)

        let reloaded = AppInjectionPolicyStore(fileURL: url)
        XCTAssertEqual(reloaded.policy(for: "com.apple.Terminal")?.forcePlainText, true)
        XCTAssertTrue(reloaded.resolvedPolicy(for: "com.apple.Terminal").forcePlainText)
        XCTAssertFalse(reloaded.resolvedPolicy(for: "com.apple.TextEdit").forcePlainText)
    }

    func testGlobalAndPerAppForcePlainTextInheritanceAndOverrides() throws {
        let (dir, url) = try makeTempStoreURL()
        defer { try? FileManager.default.removeItem(at: dir) }

        XCTAssertTrue(AppInjectionPolicy.default.isDefault)
        XCTAssertFalse(AppInjectionPolicy(forcePlainText: true).isDefault)
        XCTAssertFalse(AppInjectionPolicy(forcePlainText: false).isDefault)

        let store = AppInjectionPolicyStore(fileURL: url)
        XCTAssertFalse(store.resolvedPolicy(for: nil).forcePlainText)
        XCTAssertFalse(store.resolvedPolicy(for: "com.example.App").forcePlainText)

        // Enable globally: unconfigured apps and per-app rules with nil inherit true.
        store.setGlobalPolicy(AppInjectionPolicy(backend: .auto, forcePlainText: true))
        store.setPolicy(
            AppInjectionPolicy(backend: .unicode, forcePlainText: nil),
            for: "com.utmapp.UTM"
        )
        store.setPolicy(
            AppInjectionPolicy(backend: .auto, forcePlainText: false),
            for: "com.google.Chrome"
        )

        XCTAssertTrue(store.resolvedPolicy(for: nil).forcePlainText)
        XCTAssertTrue(store.resolvedPolicy(for: "com.tinyspeck.slackmacgap").forcePlainText)
        XCTAssertTrue(store.resolvedPolicy(for: "com.utmapp.UTM").forcePlainText)
        // Explicit per-app false overrides global true, including canonicalized Chromium PWAs.
        XCTAssertFalse(store.resolvedPolicy(for: "com.google.Chrome").forcePlainText)
        XCTAssertFalse(
            store.resolvedPolicy(for: "com.google.Chrome.app.mjoklplbddabcmpepnokjaffbmgbkkgg").forcePlainText
        )

        // Disable globally: per-app true still forces plain text, nil inherits false.
        store.setGlobalPolicy(AppInjectionPolicy(backend: .auto, forcePlainText: false))
        store.setPolicy(
            AppInjectionPolicy(backend: .unicode, forcePlainText: true),
            for: "com.googlecode.iterm2"
        )
        XCTAssertFalse(store.resolvedPolicy(for: "com.utmapp.UTM").forcePlainText)
        XCTAssertTrue(store.resolvedPolicy(for: "com.googlecode.iterm2").forcePlainText)
    }

    func testBuiltInRemotePacingPresetsAndPerAppOverrides() throws {
        let (dir, url) = try makeTempStoreURL()
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = AppInjectionPolicyStore(fileURL: url)

        // Known remote desktop and VM bundle IDs resolve non-zero preset delays with no manual rule.
        let rdp = store.resolvedPolicy(for: "com.microsoft.rdc.macos")
        XCTAssertEqual(rdp.keystrokeDelayMs, 8)
        XCTAssertEqual(rdp.backspaceDelayMs, 12)

        let citrix = store.resolvedPolicy(for: "com.citrix.receiver.icaviewer.mac")
        XCTAssertEqual(citrix.keystrokeDelayMs, 12)
        XCTAssertEqual(citrix.backspaceDelayMs, 16)

        let parallels = store.resolvedPolicy(for: "com.parallels.desktop.console")
        XCTAssertEqual(parallels.keystrokeDelayMs, 6)
        XCTAssertEqual(parallels.backspaceDelayMs, 10)

        let vmware = store.resolvedPolicy(for: "com.vmware.fusion")
        XCTAssertEqual(vmware.keystrokeDelayMs, 6)
        XCTAssertEqual(vmware.backspaceDelayMs, 10)

        // Native local apps stay at zero delay.
        let local = store.resolvedPolicy(for: "com.apple.TextEdit")
        XCTAssertEqual(local.keystrokeDelayMs, 0)
        XCTAssertEqual(local.backspaceDelayMs, 0)
        XCTAssertNil(AppInjectionPolicyStore.builtInPacingPreset(for: "com.apple.TextEdit"))

        // Explicit 0 ms per-app overrides a built-in remote preset for unpaced input.
        store.setPolicy(
            AppInjectionPolicy(backend: .auto, keystrokeDelayMs: 0, backspaceDelayMs: 0),
            for: "com.microsoft.rdc.macos"
        )
        let unpacedRDP = store.resolvedPolicy(for: "com.microsoft.rdc.macos")
        XCTAssertEqual(unpacedRDP.keystrokeDelayMs, 0)
        XCTAssertEqual(unpacedRDP.backspaceDelayMs, 0)

        // Explicit non-zero per-app delays override presets and persist across reloads.
        store.setPolicy(
            AppInjectionPolicy(backend: .unicode, keystrokeDelayMs: 18, backspaceDelayMs: 24),
            for: "com.citrix.workspace"
        )
        let reloaded = AppInjectionPolicyStore(fileURL: url)
        let reloadedCitrix = reloaded.resolvedPolicy(for: "com.citrix.workspace")
        XCTAssertEqual(reloadedCitrix.keystrokeDelayMs, 18)
        XCTAssertEqual(reloadedCitrix.backspaceDelayMs, 24)
        XCTAssertEqual(reloaded.resolvedPolicy(for: "com.microsoft.rdc.macos").keystrokeDelayMs, 0)
        XCTAssertEqual(reloaded.resolvedPolicy(for: "com.microsoft.rdc.macos").backspaceDelayMs, 0)
    }

    func testPacingDelayClampingAndV1SchemaCompatibility() throws {
        let (dir, url) = try makeTempStoreURL()
        defer { try? FileManager.default.removeItem(at: dir) }

        XCTAssertEqual(AppInjectionPolicyStore.persistenceSchemaVersion, 1)
        XCTAssertFalse(AppInjectionPolicy(keystrokeDelayMs: 0).isDefault)
        XCTAssertFalse(AppInjectionPolicy(backspaceDelayMs: 10).isDefault)

        // Hand-edited JSON with out-of-range delays clamps to [0, 50] on decode.
        let rawJSON = """
        {
          "version": 1,
          "globalPolicy": {
            "backend": "auto"
          },
          "appPolicies": {
            "com.example.SlowSSH": {
              "backend": "unicode",
              "keystrokeDelayMs": 250,
              "backspaceDelayMs": -15
            }
          }
        }
        """
        try Data(rawJSON.utf8).write(to: url, options: .atomic)

        let store = AppInjectionPolicyStore(fileURL: url)
        let loaded = store.policy(for: "com.example.SlowSSH")
        XCTAssertEqual(loaded?.keystrokeDelayMs, 50)
        XCTAssertEqual(loaded?.backspaceDelayMs, 0)

        let resolved = store.resolvedPolicy(for: "com.example.SlowSSH")
        XCTAssertEqual(resolved.keystrokeDelayMs, 50)
        XCTAssertEqual(resolved.backspaceDelayMs, 0)

        // Persisting keeps schema version at 1.
        store.setPolicy(
            AppInjectionPolicy(backend: .unicode, keystrokeDelayMs: 99, backspaceDelayMs: -4),
            for: "com.example.SlowSSH"
        )
        let written = try Data(contentsOf: url)
        let jsonObject = try JSONSerialization.jsonObject(with: written) as? [String: Any]
        XCTAssertEqual(jsonObject?["version"] as? Int, 1)
        XCTAssertEqual(store.policy(for: "com.example.SlowSSH")?.keystrokeDelayMs, 50)
        XCTAssertEqual(store.policy(for: "com.example.SlowSSH")?.backspaceDelayMs, 0)
    }
}
