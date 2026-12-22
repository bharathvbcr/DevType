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

private final class KeyHealthBacking: SecretBackingStore {
    var health = SecretVaultHealth.healthy
    var resets = 0

    func set(_ value: String, account: String) -> OSStatus { errSecSuccess }
    func value(account: String) -> String? { nil }
    func contains(account: String) -> Bool { false }
    func delete(account: String) -> OSStatus { errSecSuccess }
    func accounts() -> Set<String> { [] }
    func vaultHealth() -> SecretVaultHealth { health }
    func resetVault() -> Bool { resets += 1; return true }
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

    private func statusItem(
        vault: VaultCondition?,
        display: EngineDisplayStatus = .active,
        snapshot: PermissionSnapshot = PermissionSnapshot(canListenTap: true, canUseAX: true, canPostEvents: true),
        muted: Bool = false,
        urgentInject: Bool = false,
        posture: OnboardingPosture = .completedFull,
        loc: LocalizationManager = .shared
    ) -> StatusItemPresentation {
        StatusItemPresentation(
            display: display,
            snapshot: snapshot,
            isSecureInputActive: false,
            isFrontmostAppMuted: muted,
            urgentInject: urgentInject,
            vaultCondition: vault,
            differentiateWithoutColor: false,
            highlighted: false,
            onboardingPosture: posture,
            loc: loc
        )
    }

    private let vaultKeyMismatch = VaultCondition.vaultKeyACLMismatch(pendingAuthorizations: 1, quarantinedCount: 0)

    /// A vault problem used to show the attention badge beside the word "Active", which read as
    /// unfinished setup. The button names the vault; the menu's engine rows keep saying the
    /// engine is active, because it is.
    func testStatusItemNamesTheVaultProblemInsteadOfActive() {
        let loc = LocalizationManager.shared
        let repair = loc.s("status.vaultNeedsRepair")
        let attention = loc.s("status.vaultNeedsAttention")
        let archive = QuarantinedVaultArchive(
            url: URL(fileURLWithPath: "/tmp/secrets.enc.unreadable"),
            fileName: "secrets.enc.unreadable",
            modificationDate: nil,
            byteSize: 1
        )
        let cases: [(VaultCondition, String)] = [
            (vaultKeyMismatch, repair),
            (.unreadableLiveArchive(quarantinedCount: 0), repair),
            (.keyUnusable(.vaultKeyMissing(sealedCount: 5)), repair),
            (.quarantinedArchives([archive]), attention),
            (.pendingLegacyAccounts(count: 2), attention)
        ]
        for (condition, label) in cases {
            let subject = statusItem(vault: condition)
            XCTAssertEqual(subject.title, " \(label)")
            XCTAssertEqual(subject.accessibilityValue, label)
            XCTAssertEqual(subject.image.accessibilityDescription, label)
            XCTAssertTrue(subject.accessibilityHelp.contains(label))
            XCTAssertTrue(subject.toolTip.contains(condition.bannerText(loc: loc)))
            XCTAssertTrue(subject.accessibilityHelp.contains(condition.bannerText(loc: loc)))
            XCTAssertEqual(subject.statusName, loc.s("status.active"))
            XCTAssertEqual(subject.headerStatusName, loc.s("status.active"))
        }
        XCTAssertEqual(statusItem(vault: vaultKeyMismatch, muted: true).title, " \(repair)")
    }

    func testStatusItemKeepsEngineLabelWhenTheEngineNeedsActionOrTheVaultIsHealthy() {
        let loc = LocalizationManager.shared
        let healthy = statusItem(vault: nil)
        XCTAssertEqual(healthy.title, "")
        XCTAssertEqual(healthy.accessibilityValue, loc.s("status.active"))

        let engineStates: [(EngineDisplayStatus, String)] = [
            (.needsPermissions, "status.needsPermissions"),
            (.tapFailed, "status.tapFailed"),
            (.paused, "status.paused")
        ]
        for (display, key) in engineStates {
            XCTAssertEqual(statusItem(vault: vaultKeyMismatch, display: display).title, " \(loc.s(key))")
        }
        XCTAssertEqual(
            statusItem(vault: vaultKeyMismatch, posture: .deferred).title,
            " \(loc.s("status.setupIncomplete"))"
        )
        XCTAssertEqual(
            statusItem(vault: vaultKeyMismatch, urgentInject: true).title,
            " \(loc.s("status.injectIssue"))"
        )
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

    // MARK: - Lost or damaged vault key

    /// The probe reported these states and `VaultCondition` ignored them, so the menu bar and
    /// Vault Recovery both called a vault healthy that could not open a single secret.
    func testEveryKeyProblemBecomesAVaultCondition() {
        for health in [
            SecretVaultHealth.vaultKeyMissing(sealedCount: 5),
            .vaultKeyMismatch(sealedCount: 5),
            .vaultKeyMalformed(sealedCount: 5)
        ] {
            let condition = VaultCondition.from(snapshot: VaultHealthSnapshot(keyEpoch: health))
            XCTAssertEqual(condition, .keyUnusable(health))
            XCTAssertEqual(condition?.isBlocking, true)
            XCTAssertEqual(condition?.bannerText(), health.bannerText())
        }
        XCTAssertEqual(
            VaultCondition.from(snapshot: VaultHealthSnapshot(keyEpoch: .vaultKeyUnreadable(sealedCount: 1))),
            .vaultKeyACLMismatch(pendingAuthorizations: 1, quarantinedCount: 0)
        )
        XCTAssertEqual(
            VaultCondition.from(snapshot: VaultHealthSnapshot(keyEpoch: .archiveUnavailable)),
            .unreadableLiveArchive(quarantinedCount: 0)
        )
        XCTAssertNil(VaultCondition.from(snapshot: .healthy))
    }

    func testRecoverySheetNamesALostKeyAndNeverCallsItHealthy() {
        let loc = LocalizationManager.shared
        let lost = SecretVaultHealth.vaultKeyMissing(sealedCount: 5)
        let monitor = VaultHealthMonitor(store: SecretStore(backing: InMemorySecretBackingStore()))
        let controller = VaultRecoveryViewController(
            monitor: monitor,
            store: SecretStore(backing: InMemorySecretBackingStore())
        )
        _ = controller.view
        monitor.applySnapshotForTesting(VaultHealthSnapshot(keyEpoch: lost))

        XCTAssertTrue(controller.activeIssuesTextForTesting.contains(lost.bannerText() ?? "missing"))
        XCTAssertTrue(controller.activeIssuesTextForTesting.contains(loc.s("vault.issue.keyUnusable.hint")))

        var alerts = 0
        DevTypeAlert.presenterOverride = { _, _, _, _, _, _ in alerts += 1 }
        defer { DevTypeAlert.presenterOverride = nil }
        controller.repairKeychainTapped()
        XCTAssertEqual(alerts, 0, "No password dialog can repair a lost key")
        XCTAssertEqual(controller.feedbackTextForTesting, lost.bannerText())
        XCTAssertTrue(monitor.sanitizedDiagnosticsReport().contains("key_epoch: vaultKeyMissing"))
    }

    /// Restore and Reset exist only on the key banner, so the generic vault banner must not
    /// cover it. Once the key works again the banner goes away without reopening the window.
    func testSecretManagerKeepsRestoreAndResetForALostKey() throws {
        try FileManager.default.createDirectory(at: tempDirectory, withIntermediateDirectories: true)
        let backing = KeyHealthBacking()
        let secretStore = SecretStore(backing: backing)
        let monitor = VaultHealthMonitor(store: secretStore)
        let controller = SecretManagerViewController(
            store: SnippetStore(fileURL: tempDirectory.appendingPathComponent("snippets.json")),
            secretStore: secretStore,
            vaultMonitor: monitor,
            onCopy: { _ in },
            onRepair: {}
        )
        _ = controller.view

        backing.health = .vaultKeyMissing(sealedCount: 5)
        monitor.applySnapshotForTesting(VaultHealthSnapshot(keyEpoch: backing.health))
        XCTAssertTrue(controller.isKeyEpochBannerVisibleForTesting)
        XCTAssertFalse(controller.isVaultBannerVisibleForTesting)

        backing.health = .healthy
        monitor.applySnapshotForTesting(.healthy)
        XCTAssertFalse(controller.isKeyEpochBannerVisibleForTesting)
    }

    func testMonitorReprobesOnMenuOpenOnlyWhenTheAnswerMayBeStale() {
        let backing = VaultKeyMismatchBackingStore()
        let monitor = VaultHealthMonitor(store: SecretStore(backing: backing))
        func probesAfterMenuOpen(_ snapshot: VaultHealthSnapshot) -> Int {
            monitor.applySnapshotForTesting(snapshot)
            let before = backing.probeThreadsWereMain.count
            monitor.refreshIfUnresolved()
            let settled = expectation(description: "main queue drained")
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.2) {
                DispatchQueue.main.async { settled.fulfill() }
            }
            wait(for: [settled], timeout: 3)
            return backing.probeThreadsWereMain.count - before
        }
        XCTAssertEqual(probesAfterMenuOpen(.healthy), 0)
        XCTAssertEqual(probesAfterMenuOpen(VaultHealthSnapshot(keychainLocked: true)), 1)
        XCTAssertEqual(probesAfterMenuOpen(VaultHealthSnapshot(vaultKeyACLMismatch: true)), 1)
    }

    /// The window kept the key status it read before the repair. When the repair succeeded, the
    /// "Recover Vault" banner left and uncovered a stale one offering to reset a working vault.
    func testSecretManagerDoesNotOfferAResetAfterASuccessfulRepair() throws {
        try FileManager.default.createDirectory(at: tempDirectory, withIntermediateDirectories: true)
        let backing = KeyHealthBacking()
        backing.health = .vaultKeyUnreadable(sealedCount: 5)
        let secretStore = SecretStore(backing: backing)
        let monitor = VaultHealthMonitor(store: secretStore)
        monitor.applySnapshotForTesting(
            VaultHealthSnapshot(vaultKeyACLMismatch: true, totalAccountsNeedingAuthorization: 1)
        )
        let controller = SecretManagerViewController(
            store: SnippetStore(fileURL: tempDirectory.appendingPathComponent("snippets.json")),
            secretStore: secretStore,
            vaultMonitor: monitor,
            onCopy: { _ in },
            onRepair: {}
        )
        _ = controller.view
        XCTAssertTrue(controller.isVaultBannerVisibleForTesting)

        backing.health = .healthy
        monitor.applySnapshotForTesting(.healthy)

        XCTAssertFalse(controller.isVaultBannerVisibleForTesting)
        XCTAssertFalse(controller.isKeyEpochBannerVisibleForTesting)
    }

    /// Reset deletes the vault key. While the key exists the secrets are recoverable, so the
    /// confirmation must say that and name the repair, not call the archive unreadable.
    func testResetConfirmationSaysWhenTheSecretsAreStillRecoverable() {
        let loc = LocalizationManager.shared
        let backing = KeyHealthBacking()
        var messages: [String] = []
        DevTypeAlert.presenterOverride = { _, message, _, _, _, handler in
            messages.append(message)
            handler?(1) // cancel
        }
        defer { DevTypeAlert.presenterOverride = nil }

        for health in [
            SecretVaultHealth.vaultKeyUnreadable(sealedCount: 5), .healthy, .vaultKeyMissing(sealedCount: 5)
        ] {
            backing.health = health
            SecretVaultFlow.beginReset(from: nil, secretStore: SecretStore(backing: backing), onReset: {})
        }

        XCTAssertEqual(messages, [
            loc.s("secrets.vault.reset.message.recoverable"),
            loc.s("secrets.vault.reset.message.healthy"),
            loc.s("secrets.vault.reset.message")
        ])
        XCTAssertEqual(backing.resets, 0)
    }
}
