import XCTest
@testable import ExpanderEngine

final class SecretSyncPassphraseChangeTests: XCTestCase {
    private var directory: URL!
    private var suiteName: String!
    private var defaults: UserDefaults!
    private let oldPassphrase = "old-sync-passphrase"
    private let newPassphrase = "new-sync-passphrase"

    override func setUpWithError() throws {
        try super.setUpWithError()
        let suffix = UUID().uuidString
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("sync-passphrase-\(suffix)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        suiteName = "com.devtype.tests.sync-passphrase.\(suffix)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        SecretSyncVault.resetSessionForTesting()
    }

    override func tearDown() {
        SecretSyncVault.resetSessionForTesting()
        defaults.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: directory)
        super.tearDown()
    }

    private struct Fixture {
        let package: URL
        let store: SnippetStore
        let secretStore: SecretStore
        let secret: SecretModel
    }

    /// A package with one secret, synced and unlocked under `oldPassphrase`.
    private func makeSyncedLibrary() throws -> Fixture {
        let package = LibraryPackage.packageURL(in: directory)
        try LibraryPackage.ensurePackageStructure(at: package)
        let secretStore = SecretStore(backing: InMemorySecretBackingStore())
        let store = SnippetStore(
            location: .init(fileURL: LibraryPackage.snippetsFileURL(in: package), expectsExistingLibrary: false),
            deviceDefaults: defaults,
            localSupportDirectory: directory,
            watcherFactory: { _ in nil },
            secretStore: secretStore
        )
        let secret = SecretModel(title: "Deploy Token")
        _ = secretStore.store("token-value", for: secret.id)
        _ = store.mutateGroups { groups in
            var document = SnippetDocument(groups: groups)
            document.secrets = [secret]
            groups = document.transactionGroups
            return true
        }
        try SecretSyncVault.enableSync(
            in: package,
            passphrase: oldPassphrase,
            snippetStore: store,
            secretStore: secretStore,
            iterations: SecretSyncVault.minimumIterations
        )
        return Fixture(package: package, store: store, secretStore: secretStore, secret: secret)
    }

    private func changePassphrase(_ fixture: Fixture) throws {
        try SecretSyncVault.changePassphrase(
            in: fixture.package,
            newPassphrase: newPassphrase,
            snippetStore: fixture.store,
            secretStore: fixture.secretStore,
            iterations: SecretSyncVault.minimumIterations
        )
    }

    private func value(of fixture: Fixture, passphrase: String) throws -> String? {
        let data = try SecretSyncVault.readEncryptedVault(in: fixture.package)
        return try SecretSyncVault.decrypt(data, passphrase: passphrase).records
            .first { $0.id == fixture.secret.id }?.value
    }

    func testChangeReplacesThePassphraseAndKeepsEveryValue() throws {
        let fixture = try makeSyncedLibrary()

        try changePassphrase(fixture)

        XCTAssertEqual(try value(of: fixture, passphrase: newPassphrase), "token-value")
        XCTAssertThrowsError(try value(of: fixture, passphrase: oldPassphrase))
        // The session continues under the new passphrase, without another prompt.
        XCTAssertTrue(SecretSyncVault.isUnlocked(for: fixture.package))
        XCTAssertNotNil(try SecretSyncVault.reconcileIfUnlocked(
            in: fixture.package,
            snippetStore: fixture.store,
            secretStore: fixture.secretStore,
            iterations: SecretSyncVault.minimumIterations
        ))
    }

    func testChangeIsRefusedWhileLockedAndTouchesNothing() throws {
        let fixture = try makeSyncedLibrary()
        let before = try SecretSyncVault.readEncryptedVault(in: fixture.package)
        SecretSyncVault.lock(packageURL: fixture.package)

        XCTAssertThrowsError(try changePassphrase(fixture)) { error in
            XCTAssertEqual(error as? SecretSyncVault.SyncError, .authenticationFailed)
        }
        XCTAssertEqual(try SecretSyncVault.readEncryptedVault(in: fixture.package), before)
        XCTAssertTrue(SecretSyncVault.isLocked(in: fixture.package))
    }

    func testEmptyPassphraseIsRefused() throws {
        let fixture = try makeSyncedLibrary()
        XCTAssertThrowsError(try SecretSyncVault.changePassphrase(
            in: fixture.package,
            newPassphrase: "",
            snippetStore: fixture.store,
            secretStore: fixture.secretStore,
            iterations: SecretSyncVault.minimumIterations
        )) { error in
            XCTAssertEqual(error as? SecretSyncVault.SyncError, .emptyPassphrase)
        }
        XCTAssertEqual(try value(of: fixture, passphrase: oldPassphrase), "token-value")
    }

    /// The case that would lose data: the new vault cannot be written.
    func testAFailedWriteLeavesTheOldVaultAndPassphraseWorking() throws {
        try XCTSkipIf(geteuid() == 0, "root ignores directory permissions")
        let fixture = try makeSyncedLibrary()
        let fileManager = FileManager.default
        let before = try SecretSyncVault.readEncryptedVault(in: fixture.package)
        try fileManager.setAttributes([.posixPermissions: 0o555], ofItemAtPath: fixture.package.path)
        defer { try? fileManager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fixture.package.path) }

        XCTAssertThrowsError(try changePassphrase(fixture))

        XCTAssertEqual(try SecretSyncVault.readEncryptedVault(in: fixture.package), before)
        XCTAssertEqual(try value(of: fixture, passphrase: oldPassphrase), "token-value")
        XCTAssertTrue(SecretSyncVault.isUnlocked(for: fixture.package))
        try fileManager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fixture.package.path)
        XCTAssertNotNil(try SecretSyncVault.reconcileIfUnlocked(
            in: fixture.package,
            snippetStore: fixture.store,
            secretStore: fixture.secretStore,
            iterations: SecretSyncVault.minimumIterations
        ), "The session must still hold the old passphrase")
    }

    func testAPassphraseChangedOnAnotherMacLocksThisSession() throws {
        let fixture = try makeSyncedLibrary()
        let theirs = try SecretSyncVault.encrypt(
            records: [.live(secret: fixture.secret, value: "token-value")],
            passphrase: newPassphrase,
            iterations: SecretSyncVault.minimumIterations,
            now: Date()
        )
        try SecretSyncVault.writeEncryptedVault(theirs, in: fixture.package)
        XCTAssertFalse(SecretSyncVault.isLocked(in: fixture.package))

        XCTAssertThrowsError(try changePassphrase(fixture)) { error in
            XCTAssertEqual(error as? SecretSyncVault.SyncError, .authenticationFailed)
        }

        XCTAssertTrue(SecretSyncVault.isLocked(in: fixture.package))
        XCTAssertEqual(try SecretSyncVault.readEncryptedVault(in: fixture.package), theirs)
        XCTAssertEqual(fixture.secretStore.secret(for: fixture.secret.id), "token-value")
    }

    func testIsLockedNeedsAPackageWithAVault() throws {
        XCTAssertFalse(SecretSyncVault.isLocked(in: nil))
        let package = LibraryPackage.packageURL(in: directory)
        try LibraryPackage.ensurePackageStructure(at: package)
        XCTAssertFalse(SecretSyncVault.isLocked(in: package))
    }
}

final class SecretBackupPreferencesTests: XCTestCase {
    private let export = Date(timeIntervalSince1970: 1_700_000_000)

    func testStatusFollowsEditsSinceTheLastExport() {
        func status(_ updated: [Date], exported: Date?, synced: Bool = false) -> BackupStatus {
            .evaluate(secretUpdatedAt: updated, lastExportDate: exported, hasSyncVault: synced)
        }
        let older = export.addingTimeInterval(-60)
        let newer = export.addingTimeInterval(60)

        XCTAssertEqual(status([], exported: nil), .notNeeded)
        XCTAssertEqual(status([older], exported: nil), .never)
        XCTAssertEqual(status([older], exported: nil, synced: true), .syncedCopy)
        XCTAssertEqual(status([older, export], exported: export), .current(export))
        XCTAssertEqual(status([older, newer, newer], exported: export), .stale(2))
        XCTAssertEqual(status([newer], exported: export, synced: true), .stale(1))
    }

    func testOnlyNeverAndStaleNeedAttention() {
        XCTAssertTrue(BackupStatus.never.needsAttention)
        XCTAssertTrue(BackupStatus.stale(1).needsAttention)
        XCTAssertFalse(BackupStatus.syncedCopy.needsAttention)
        XCTAssertFalse(BackupStatus.current(export).needsAttention)
        XCTAssertFalse(BackupStatus.notNeeded.needsAttention)
    }

    func testNudgeShowsOnceAndResetForgetsTheRecord() throws {
        let suiteName = "com.devtype.tests.secret-backup.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let preferences = SecretBackupPreferences(defaults: defaults)

        XCTAssertNil(preferences.lastExportDate)
        XCTAssertTrue(preferences.shouldShowNudge(for: .never))
        XCTAssertFalse(preferences.shouldShowNudge(for: .stale(3)))
        XCTAssertFalse(preferences.shouldShowNudge(for: .syncedCopy))

        preferences.dismissNudge(at: export)
        preferences.recordExport(startedAt: export)
        XCTAssertFalse(preferences.shouldShowNudge(for: .never))
        XCTAssertEqual(preferences.lastExportDate, export)

        preferences.clear()
        XCTAssertNil(preferences.lastExportDate)
        XCTAssertTrue(preferences.shouldShowNudge(for: .never))
    }
}

final class SecretSyncStatusPresentationTests: XCTestCase {
    private func present(
        package: Bool = true,
        vault: Bool = true,
        unlocked: Bool = true,
        state: SecretSyncCoordinator.State = .idle,
        availability: BiometricGate.Availability = .biometry("Touch ID"),
        busy: Bool = false
    ) -> SecretSyncStatusPresentation {
        SecretSyncStatusPresentation(
            hasPackage: package,
            hasVault: vault,
            isUnlocked: unlocked,
            state: state,
            availability: availability,
            isBusy: busy
        )
    }

    func testALibraryOutsideAPackageOffersToMoveIt() {
        let status = present(package: false, vault: false, unlocked: false)
        XCTAssertEqual(status.summary, .off)
        XCTAssertEqual(status.note, .requiresPackage)
        XCTAssertTrue(status.showsMoveLibrary)
        XCTAssertFalse(status.isSwitchEnabled)
        XCTAssertNil(status.primaryAction)
    }

    func testLockedAndUnlockedVaultsOfferDifferentActions() {
        let locked = present(unlocked: false)
        XCTAssertEqual(locked.summary, .locked)
        XCTAssertEqual(locked.primaryAction, .unlock)
        XCTAssertFalse(locked.showsChangePassphrase)

        let unlocked = present()
        XCTAssertEqual(unlocked.summary, .on)
        XCTAssertEqual(unlocked.primaryAction, .syncNow)
        XCTAssertTrue(unlocked.showsChangePassphrase)
        XCTAssertTrue(unlocked.isChangePassphraseEnabled)

        let off = present(vault: false, unlocked: false)
        XCTAssertEqual(off.note, .off)
        XCTAssertTrue(off.isSwitchEnabled)
        XCTAssertNil(off.primaryAction)
    }

    func testAMacThatCannotAuthenticateMaySyncButNotUnlock() {
        XCTAssertFalse(present(unlocked: false, availability: .unavailable).isPrimaryActionEnabled)
        XCTAssertTrue(present(availability: .unavailable).isPrimaryActionEnabled)
        XCTAssertFalse(present(availability: .unavailable).isChangePassphraseEnabled)
    }

    func testRunningOperationsDisableEveryControl() {
        for status in [present(busy: true), present(state: .syncing)] {
            XCTAssertFalse(status.isSwitchEnabled)
            XCTAssertFalse(status.isPrimaryActionEnabled)
            XCTAssertFalse(status.isChangePassphraseEnabled)
        }
    }

    func testOnlyPendingAndErrorNotesNeedAttention() {
        XCTAssertTrue(present(unlocked: false, state: .pendingWhileLocked).noteNeedsAttention)
        XCTAssertTrue(present(state: .error(nil)).noteNeedsAttention)
        XCTAssertFalse(present().noteNeedsAttention)
        XCTAssertFalse(present(unlocked: false).noteNeedsAttention)
    }
}
