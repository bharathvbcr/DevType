import AppKit
import SourceTreeTestSupport
import XCTest
@testable import DevTypeAppCore
@testable import ExpanderEngine

@MainActor
final class SecretSyncCoordinatorFlowTests: XCTestCase {
    private var root: URL!
    private var defaultsSuite: String!
    private var defaults: UserDefaults!

    override func setUpWithError() throws {
        _ = NSApplication.shared
        root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("devtype-secret-sync-ui-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defaultsSuite = "devtype.secret-sync-ui.tests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: defaultsSuite)
        SecretSyncVault.resetSessionForTesting()
    }

    override func tearDownWithError() throws {
        SecretSyncVault.resetSessionForTesting()
        defaults.removePersistentDomain(forName: defaultsSuite)
        try? FileManager.default.removeItem(at: root)
    }

    func testPreferencesShowsSyncNowButtonWhenUnlockedAndReflectsPendingWhileLockedState() throws {
        let pkg = LibraryPackage.packageURL(in: root.appendingPathComponent("pkg-parent", isDirectory: true))
        try LibraryPackage.ensurePackageStructure(at: pkg)
        let supportDir = root.appendingPathComponent("support", isDirectory: true)
        try FileManager.default.createDirectory(at: supportDir, withIntermediateDirectories: true)
        let tombstoneFile = supportDir.appendingPathComponent("tombstones.json")

        let backing = InMemorySecretBackingStore()
        let secretStore = SecretStore(backing: backing)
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

        let coordinator = SecretSyncCoordinator(
            store: store,
            tombstoneFileURL: tombstoneFile,
            debounceInterval: 0.05,
            iterations: SecretSyncVault.minimumIterations
        )
        coordinator.start()
        defer { coordinator.flushAndShutdownForTermination() }

        let pane = SnippetsPreferencesViewController(
            secretSyncCoordinator: coordinator,
            store: store
        )
        _ = pane.view
        pane.reload()

        // No vault yet: button hidden.
        XCTAssertTrue(pane.secretSyncVaultUnlockButton?.isHidden == true)

        // Enable sync so vault is present and unlocked: Sync Now button must be visible and enabled.
        let enableDone = expectation(description: "enableSync")
        coordinator.enableSync(in: pkg, passphrase: "prefs-sync-passphrase", secretStore: secretStore) { _ in
            enableDone.fulfill()
        }
        wait(for: [enableDone], timeout: 5)

        pane.refreshSecretsCard()
        let syncButton = try XCTUnwrap(pane.secretSyncVaultUnlockButton)
        XCTAssertFalse(syncButton.isHidden, "Sync Now button must stay visible while unlocked")
        XCTAssertTrue(syncButton.isEnabled)
        XCTAssertEqual(syncButton.title, LocalizationManager.shared.s("secrets.syncVault.syncNowButton"))

        // Lock vault and delete/add a secret: state transitions to pendingWhileLocked and UI updates.
        SecretSyncVault.lock(packageURL: pkg)
        let secret = SecretModel(id: UUID(), title: "Pending Secret")
        _ = secretStore.store("pending-val", for: secret.id)
        _ = store.mutateGroups { groups in
            var doc = SnippetDocument(groups: groups)
            doc.secrets = [secret]
            groups = doc.transactionGroups
            return true
        }

        let mainDrained = expectation(description: "uiUpdated")
        DispatchQueue.main.async { mainDrained.fulfill() }
        wait(for: [mainDrained], timeout: 2)

        XCTAssertEqual(coordinator.state, .pendingWhileLocked)
        XCTAssertEqual(
            pane.secretSyncVaultNoteLabel.stringValue,
            LocalizationManager.shared.s("secrets.syncVault.note.pendingWhileLocked")
        )
        XCTAssertFalse(syncButton.isHidden)
        XCTAssertEqual(syncButton.title, LocalizationManager.shared.s("secrets.syncVault.unlockButton"))
    }

    func testUIControllersDoNotCallSecretSyncVaultDirectlyAndAppDelegateOwnsCoordinatorLifecycle() throws {
        let editorSource = try SourceTree.text("Sources/DevTypeAppCore/SecretEditorSheet.swift")
        let managerSource = try SourceTree.text("Sources/DevTypeAppCore/SecretManagerViewController.swift")
        let appDelegateSource = try SourceTree.text("Sources/DevTypeAppCore/AppDelegate.swift")
        let flowSource = try SourceTree.text("Sources/DevTypeAppCore/SecretSyncVaultFlow.swift")

        XCTAssertFalse(
            editorSource.contains("SecretSyncVault."),
            "SecretEditorSheet must rely on SecretSyncCoordinator instead of direct SecretSyncVault calls"
        )
        XCTAssertFalse(
            managerSource.contains("SecretSyncVault."),
            "SecretManagerViewController must rely on SecretSyncCoordinator instead of direct SecretSyncVault calls"
        )
        XCTAssertTrue(
            appDelegateSource.contains("secretSyncCoordinator.start()"),
            "AppDelegate must start SecretSyncCoordinator during launch"
        )
        XCTAssertTrue(
            appDelegateSource.contains("secretSyncCoordinator.flushAndShutdownForTermination()"),
            "AppDelegate must flush and shut down SecretSyncCoordinator on termination"
        )
        XCTAssertTrue(
            flowSource.contains("coordinator.syncNow("),
            "SecretSyncVaultFlow must route manual Sync Now through SecretSyncCoordinator"
        )
        XCTAssertTrue(
            flowSource.contains("coordinator.unlockAndReconcile("),
            "SecretSyncVaultFlow must route unlock through SecretSyncCoordinator"
        )
        XCTAssertTrue(
            flowSource.contains("coordinator.enableSync("),
            "SecretSyncVaultFlow must route enable through SecretSyncCoordinator"
        )
        XCTAssertTrue(
            flowSource.contains("coordinator.disableSync("),
            "SecretSyncVaultFlow must route disable through SecretSyncCoordinator"
        )
    }
}
