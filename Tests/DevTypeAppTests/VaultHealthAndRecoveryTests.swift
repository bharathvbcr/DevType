import AppKit
import XCTest
import ExpanderEngine
@testable import DevTypeAppCore

private final class VaultKeyMismatchBackingStore: SecretBackingStore {
    var authAccounts: [String] = [ConsolidatedSecretBackingStore.masterKeyAccount]
    var failReadsUntilAuthorized = true
    var probeThreadsWereMain: [Bool] = []
    var quarantined: [QuarantinedVaultArchive] = []
    var migrateCalls = 0
    var deletedFileNames: [String] = []

    func performExclusiveTransaction(_ body: () -> Void) -> Bool {
        body()
        return true
    }

    func set(_ value: String, account: String) -> OSStatus { errSecSuccess }

    func value(account: String) -> String? {
        failReadsUntilAuthorized ? nil : "resolved-value"
    }

    func contains(account: String) -> Bool { true }
    func delete(account: String) -> OSStatus { errSecSuccess }
    func accounts() -> Set<String> { Set(authAccounts) }
    func accountsNeedingAuthorization() -> [String] { authAccounts }

    func migrateLegacy(allowInteraction: Bool) -> SecretMigrationSummary {
        migrateCalls += 1
        if allowInteraction {
            authAccounts = []
            failReadsUntilAuthorized = false
            return SecretMigrationSummary(migrated: 1, needsUser: 0, failed: 0)
        }
        return SecretMigrationSummary(migrated: 0, needsUser: authAccounts.count, failed: 0)
    }

    func probeVaultHealth() -> VaultHealthSnapshot {
        probeThreadsWereMain.append(Thread.isMainThread)
        return VaultHealthSnapshot(
            vaultKeyACLMismatch: authAccounts.contains(ConsolidatedSecretBackingStore.masterKeyAccount),
            unreadableLiveArchive: false,
            quarantinedArchives: quarantined,
            pendingLegacyAccountCount: 0,
            totalAccountsNeedingAuthorization: authAccounts.count,
            keychainLocked: false
        )
    }

    func quarantinedArchives() -> [QuarantinedVaultArchive] { quarantined }

    func deleteQuarantinedArchive(named fileName: String) -> Bool {
        deletedFileNames.append(fileName)
        quarantined.removeAll { $0.fileName == fileName }
        return true
    }
}

final class VaultHealthAndRecoveryTests: XCTestCase {
    private var tempDirectory: URL!

    override func setUp() {
        super.setUp()
        tempDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("vault-health-ui-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: tempDirectory)
        super.tearDown()
    }

    func testVaultHealthMonitorProbesOffMainThreadAndNotifiesOnMain() {
        let backing = VaultKeyMismatchBackingStore()
        let store = SecretStore(backing: backing)
        let monitor = VaultHealthMonitor(store: store)

        let expectation = expectation(description: "vault probe completes on main thread")
        var observed: [VaultCondition?] = []
        let token = monitor.addObserver { condition in
            XCTAssertTrue(Thread.isMainThread)
            observed.append(condition)
            if case .vaultKeyACLMismatch = condition {
                expectation.fulfill()
            }
        }
        defer { monitor.removeObserver(token) }

        monitor.refresh()
        wait(for: [expectation], timeout: 3.0)

        XCTAssertFalse(backing.probeThreadsWereMain.isEmpty)
        XCTAssertTrue(backing.probeThreadsWereMain.allSatisfy { !$0 })
        XCTAssertEqual(monitor.snapshot.vaultKeyACLMismatch, true)
        XCTAssertNotNil(observed.last.flatMap { $0 })
    }

    func testSecretMenuFlowRoutesUnfilteredVaultKeyMismatchToMigrationRequired() throws {
        try FileManager.default.createDirectory(at: tempDirectory, withIntermediateDirectories: true)
        let libraryURL = tempDirectory.appendingPathComponent("snippets.json")
        let library = SnippetStore(fileURL: libraryURL)
        let secret = SecretModel(title: "Prod API Key")
        _ = library.saveGroups([SnippetGroup(name: SnippetDocument.defaultGroupName, snippets: [secret.snippetAdapter])])

        let backing = VaultKeyMismatchBackingStore()
        let secretStore = SecretStore(backing: backing)
        let gate = BiometricGate()

        var resolved: Result<SecretMenuFlow.CopyPayload, SecretMenuFlow.ResolveFailure>?
        SecretMenuFlow.resolve(
            secret.snippetAdapter,
            secretStore: secretStore,
            libraryStore: library,
            gate: gate,
            preferenceEnabled: false
        ) { result in
            resolved = result
        }

        XCTAssertEqual(resolved, .failure(.migrationRequired(pendingCount: 1)))

        // Also verify resolveForCopy / resultForSecretValue routes unfiltered auth needs
        let direct = SecretMenuFlow.resolveForCopy(secret.snippetAdapter, secretStore: secretStore)
        XCTAssertEqual(direct, .failure(.migrationRequired(pendingCount: 1)))
    }

    func testStatusItemPresentationReflectsVaultUnhealthyWarning() {
        let snapshot = PermissionSnapshot(canListenTap: true, canUseAX: true, canPostEvents: true)
        let warningText = "Vault key needs authorization"
        let presentation = StatusItemPresentation(
            display: .active,
            snapshot: snapshot,
            isSecureInputActive: false,
            urgentInject: false,
            libraryUnhealthy: false,
            vaultUnhealthy: true,
            vaultWarningText: warningText,
            differentiateWithoutColor: false,
            highlighted: false
        )

        XCTAssertFalse(presentation.title.isEmpty)
        XCTAssertTrue(presentation.toolTip.contains(warningText))
        XCTAssertTrue(presentation.accessibilityHelp.contains(warningText))
    }

    func testSecretManagerBannerShowsAndHidesWithVaultHealthMonitor() throws {
        try FileManager.default.createDirectory(at: tempDirectory, withIntermediateDirectories: true)
        let library = SnippetStore(fileURL: tempDirectory.appendingPathComponent("snippets.json"))
        let monitor = VaultHealthMonitor(store: SecretStore(backing: InMemorySecretBackingStore()))

        var recoveryOpened = 0
        let controller = SecretManagerViewController(
            store: library,
            vaultMonitor: monitor,
            onCopy: { _ in },
            onRepair: {},
            onOpenVaultRecovery: { recoveryOpened += 1 }
        )
        _ = controller.view
        XCTAssertFalse(controller.isVaultBannerVisibleForTesting)

        monitor.applySnapshotForTesting(
            VaultHealthSnapshot(
                vaultKeyACLMismatch: true,
                totalAccountsNeedingAuthorization: 1
            )
        )
        XCTAssertTrue(controller.isVaultBannerVisibleForTesting)
        XCTAssertFalse(controller.vaultBannerTextForTesting.isEmpty)

        monitor.applySnapshotForTesting(.healthy)
        XCTAssertFalse(controller.isVaultBannerVisibleForTesting)
        XCTAssertEqual(recoveryOpened, 0)
    }

    /// The secret manager has one banner slot above the search field: a vault-health / recovery
    /// banner outranks the setup banner, and the setup banner comes back once the vault is healthy.
    func testVaultHealthBannerTakesTheSingleBannerSlotFromTheSetupBanner() throws {
        try FileManager.default.createDirectory(at: tempDirectory, withIntermediateDirectories: true)
        let library = SnippetStore(fileURL: tempDirectory.appendingPathComponent("snippets.json"))
        let monitor = VaultHealthMonitor(store: SecretStore(backing: InMemorySecretBackingStore()))
        // The setup banner is hidden once the vault is configured, and another test can leave that
        // flag in the process-wide defaults. This manager reads its own.
        let suiteName = "vault-health-banner-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let controller = SecretManagerViewController(
            store: library,
            secretStore: SecretStore(backing: InMemorySecretBackingStore()),
            checklistStore: OnboardingChecklistStore(defaults: defaults),
            defaults: defaults,
            vaultMonitor: monitor,
            highlightSetup: true,
            onCopy: { _ in },
            onRepair: {}
        )
        _ = controller.view
        XCTAssertTrue(controller.isSetupBannerVisibleForTesting)
        XCTAssertFalse(controller.isVaultBannerVisibleForTesting)

        monitor.applySnapshotForTesting(
            VaultHealthSnapshot(vaultKeyACLMismatch: true, totalAccountsNeedingAuthorization: 1)
        )
        XCTAssertTrue(controller.isVaultBannerVisibleForTesting)
        XCTAssertFalse(controller.isSetupBannerVisibleForTesting, "Only one banner may occupy the slot")

        monitor.applySnapshotForTesting(.healthy)
        XCTAssertFalse(controller.isVaultBannerVisibleForTesting)
        XCTAssertTrue(controller.isSetupBannerVisibleForTesting)
    }

    func testVaultRecoverySheetDisplaysValueFreeMetadataAndSanitizedDiagnostics() {
        let backing = VaultKeyMismatchBackingStore()
        let quarantinedURL = tempDirectory.appendingPathComponent("secrets.enc.unreadable")
        let archive = QuarantinedVaultArchive(
            url: quarantinedURL,
            fileName: "secrets.enc.unreadable",
            modificationDate: Date(timeIntervalSince1970: 1_700_000_000),
            byteSize: 2_048
        )
        backing.quarantined = [archive]
        let store = SecretStore(backing: backing)
        let monitor = VaultHealthMonitor(store: store)
        monitor.applySnapshotForTesting(
            VaultHealthSnapshot(
                vaultKeyACLMismatch: true,
                unreadableLiveArchive: false,
                quarantinedArchives: [archive],
                pendingLegacyAccountCount: 0,
                totalAccountsNeedingAuthorization: 1,
                keychainLocked: false
            )
        )

        var copiedPayload: String?
        let controller = VaultRecoveryViewController(
            monitor: monitor,
            store: store,
            copyToPasteboard: { text in
                copiedPayload = text
                return true
            }
        )
        _ = controller.view

        XCTAssertEqual(controller.quarantinedArchivesForTesting, [archive])
        XCTAssertFalse(controller.activeIssuesTextForTesting.isEmpty)

        controller.copyDiagnosticsTapped()
        let report = copiedPayload ?? ""
        XCTAssertTrue(report.contains("master_key_acl_mismatch: true"))
        XCTAssertTrue(report.contains("secrets.enc.unreadable"))
        XCTAssertTrue(report.contains("bytes=2048"))
        XCTAssertFalse(report.contains(tempDirectory.path))
    }
}
