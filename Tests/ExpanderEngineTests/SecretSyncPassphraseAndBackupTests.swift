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

    /// The check that runs as the vault is deleted, after the user confirmed.
    func testDisableRefusesAVaultAnotherMacChanged() throws {
        let fixture = try makeSyncedLibrary()
        XCTAssertFalse(SecretSyncVault.mayHoldUnseenChanges(in: fixture.package))
        let theirs = try SecretSyncVault.encrypt(
            records: [.live(secret: fixture.secret, value: "newer-value")],
            passphrase: oldPassphrase,
            iterations: SecretSyncVault.minimumIterations
        )
        try theirs.write(to: SecretSyncVault.vaultURL(in: fixture.package))
        XCTAssertTrue(SecretSyncVault.mayHoldUnseenChanges(in: fixture.package))

        XCTAssertThrowsError(try SecretSyncVault.disableSync(
            in: fixture.package,
            secretStore: fixture.secretStore,
            refusingUnseenChanges: true
        )) { error in
            XCTAssertEqual(error as? SecretSyncVault.SyncError, .unseenVaultChanges)
        }
        XCTAssertEqual(try SecretSyncVault.readEncryptedVault(in: fixture.package), theirs)
        XCTAssertTrue(SecretSyncVault.isUnlocked(for: fixture.package), "The user must be able to sync first")

        try SecretSyncVault.disableSync(in: fixture.package, secretStore: fixture.secretStore)
        XCTAssertFalse(SecretSyncVault.hasSyncVault(in: fixture.package))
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

    private func status(
        _ secrets: [SecretModel],
        exported: [SecretModel]? = nil,
        synced: [SecretModel]? = nil
    ) -> BackupStatus {
        .evaluate(
            secrets: secrets,
            lastExport: exported.map { (export, SecretVersions($0)) },
            synced: synced.map(SecretVersions.init)
        )
    }

    func testStatusFollowsWhatTheExportHolds() {
        let first = SecretModel(title: "First", updatedAt: export.addingTimeInterval(-60))
        var second = SecretModel(title: "Second", updatedAt: export.addingTimeInterval(-30))
        let exported = [first, second]

        XCTAssertEqual(status([]), .notNeeded)
        XCTAssertEqual(status([first]), .never)
        XCTAssertEqual(status(exported, exported: exported), .current(export))
        XCTAssertEqual(status([first], exported: exported), .current(export))

        second.updatedAt = export.addingTimeInterval(60)
        XCTAssertEqual(status([first, second], exported: exported), .stale(1))
        XCTAssertEqual(status([first, second], exported: exported, synced: [first, second]), .stale(1))
    }

    /// A secret or a new value from another Mac keeps the edit date it got there.
    func testASecretSyncedInAfterTheExportIsNotBackedUpByIt() {
        let exported = SecretModel(title: "Here", updatedAt: export.addingTimeInterval(-600))
        let arrived = SecretModel(title: "From another Mac", updatedAt: export.addingTimeInterval(-300))
        XCTAssertEqual(status([exported, arrived], exported: [exported]), .stale(1))

        var updated = exported
        updated.updatedAt = export.addingTimeInterval(-300)
        XCTAssertEqual(status([updated], exported: [exported]), .stale(1))
    }

    func testOnlySecretsKnownToBeInTheSyncVaultCountAsCopied() {
        let synced = SecretModel(title: "Synced", updatedAt: export)
        let added = SecretModel(title: "Added while locked", updatedAt: export)
        XCTAssertEqual(status([synced], synced: [synced]), .syncedCopy)
        XCTAssertEqual(status([synced, added], synced: [synced]), .unsynced(1))
        XCTAssertEqual(status([synced], synced: []), .unsynced(1))

        // The vault stores whole seconds.
        var precise = synced
        precise.updatedAt = export.addingTimeInterval(0.4)
        XCTAssertEqual(status([precise], synced: [synced]), .syncedCopy)
    }

    func testSyncedCopyBelongsToOneLibraryAndFollowsItsMove() throws {
        let suiteName = "com.devtype.tests.synced-copy.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let preferences = SecretBackupPreferences(defaults: defaults)
        let old = URL(fileURLWithPath: "/tmp/old/Library.devtype")
        let new = URL(fileURLWithPath: "/tmp/new/Library.devtype")
        let versions = SecretVersions([SecretModel(title: "Token", updatedAt: export)])

        preferences.recordSyncedCopy(versions, in: old)
        XCTAssertEqual(preferences.syncedCopy(in: old), versions)
        XCTAssertNil(preferences.syncedCopy(in: new))
        preferences.moveSyncedCopy(from: old, to: new)
        XCTAssertEqual(preferences.syncedCopy(in: new), versions)
        preferences.clear()
        XCTAssertNotNil(preferences.syncedCopy(in: new), "A vault reset does not empty the sync vault")
        preferences.forgetSyncedCopy(in: new)
        XCTAssertNil(preferences.syncedCopy(in: new))
    }

    func testOnlyNeverAndStaleNeedAttention() {
        XCTAssertTrue(BackupStatus.never.needsAttention)
        XCTAssertTrue(BackupStatus.stale(1).needsAttention)
        XCTAssertTrue(BackupStatus.unsynced(1).needsAttention)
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
        let secret = SecretModel(title: "Token", updatedAt: export)

        preferences.dismissNudge(at: export)
        preferences.recordExport(startedAt: export, secrets: [secret])
        XCTAssertFalse(preferences.shouldShowNudge(for: .never))
        XCTAssertEqual(preferences.lastExportDate, export)
        XCTAssertEqual(preferences.lastExport?.versions, SecretVersions([secret]))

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
