import AppKit
import XCTest
@testable import DevTypeAppCore
@testable import ExpanderEngine

/// Warnings and ways out around the secrets vault: missing values, a locked sync vault, backups,
/// turning sync off, a changed passphrase and Vault Recovery.
final class SecretSetupGuidanceTests: XCTestCase {
    private var directory: URL!
    private var suiteName: String!
    private var defaults: UserDefaults!
    private let loc = LocalizationManager.shared
    private let passphrase = "guidance-passphrase"

    override func setUpWithError() throws {
        try super.setUpWithError()
        let suffix = UUID().uuidString
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("secret-guidance-\(suffix)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        suiteName = "com.devtype.tests.secret-guidance.\(suffix)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        SecretSyncVault.resetSessionForTesting()
    }

    override func tearDown() {
        DevTypeAlert.presenterOverride = nil
        ToastPanel.showObserverForTesting = nil
        ToastPanel.dismiss()
        VaultPassphraseSheet.dismiss()
        SecretSyncVault.resetSessionForTesting()
        defaults.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: directory)
        super.tearDown()
    }

    // MARK: - Fixtures

    private struct Library {
        let package: URL
        let store: SnippetStore
        let secretStore: SecretStore
        let secret: SecretModel
    }

    /// A library with one secret, in a `.devtype` package synced under `passphrase` or, without
    /// `synced`, in a plain file.
    private func makeLibrary(synced: Bool) throws -> Library {
        let package = LibraryPackage.packageURL(in: directory)
        if synced { try LibraryPackage.ensurePackageStructure(at: package) }
        let secretStore = SecretStore(backing: InMemorySecretBackingStore())
        let store = SnippetStore(
            location: .init(
                fileURL: synced
                    ? LibraryPackage.snippetsFileURL(in: package)
                    : directory.appendingPathComponent("snippets.json"),
                expectsExistingLibrary: false
            ),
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
        if synced {
            try SecretSyncVault.enableSync(
                in: package,
                passphrase: passphrase,
                snippetStore: store,
                secretStore: secretStore,
                iterations: SecretSyncVault.minimumIterations
            )
        }
        return Library(package: package, store: store, secretStore: secretStore, secret: secret)
    }

    private func makeGate(
        _ availability: BiometricGate.Availability = .biometry("Touch ID"),
        outcomes: [BiometricGate.Outcome] = [.authorized]
    ) -> BiometricGate {
        BiometricGate(
            authenticator: StubBiometricAuthenticator(availability: availability, outcomes: outcomes),
            defaults: defaults
        )
    }

    private func makeManager(
        _ library: Library,
        gate: BiometricGate,
        monitor: VaultHealthMonitor? = nil,
        coordinator: SecretVaultOperationCoordinator? = nil,
        unlockKeychain: @escaping VaultRecoverySheet.KeychainUnlocker = { $0(.cancelled) },
        settingsOpener: SystemSettingsPaneOpener = SystemSettingsPaneOpener(openURL: { _ in true })
    ) -> SecretManagerViewController {
        let manager = SecretManagerViewController(
            store: library.store,
            secretStore: library.secretStore,
            checklistStore: OnboardingChecklistStore(defaults: defaults, notificationCenter: NotificationCenter()),
            biometricGate: gate,
            defaults: defaults,
            notificationCenter: NotificationCenter(),
            secretClipboard: SecretClipboard(),
            vaultMonitor: monitor,
            vaultCoordinator: coordinator,
            unlockKeychain: unlockKeychain,
            settingsOpener: settingsOpener,
            onCopy: { _ in },
            onRepair: {}
        )
        _ = manager.view
        return manager
    }

    private func waitUntil(
        _ description: String,
        timeout: TimeInterval = 10,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ condition: () -> Bool
    ) {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        XCTAssertTrue(condition(), "Timed out waiting until \(description)", file: file, line: line)
    }

    // MARK: - Missing values

    func testSecretsWindowMarksMissingValuesAndOffersToUnlockTheSyncVault() throws {
        let library = try makeLibrary(synced: true)
        _ = library.secretStore.remove(for: library.secret.id)
        SecretSyncVault.lock(packageURL: library.package)
        var unlockedPackages: [String] = []
        let gate = makeGate()
        let coordinator = SecretVaultOperationCoordinator(
            store: library.store,
            secretStore: library.secretStore,
            biometricGate: gate,
            defaults: defaults,
            syncEnableOrUnlockHandler: { package, _, _, _, _, _, _, onFinished in
                unlockedPackages.append(package.standardizedFileURL.path)
                onFinished()
            }
        )
        let manager = makeManager(library, gate: gate, coordinator: coordinator)

        waitUntil("the missing value is found") { manager.missingValueIDsForTesting == [library.secret.id] }

        XCTAssertFalse(manager.noticeBannerForTesting.isHidden)
        XCTAssertFalse(manager.isSetupBannerVisibleForTesting, "Only one banner may occupy the slot")
        XCTAssertEqual(
            manager.noticeBannerForTesting.messageTextForTesting,
            loc.s("secrets.syncVault.locked.banner")
        )
        let row = try XCTUnwrap(manager.tableView(manager.tableViewForTesting, viewFor: nil, row: 0))
        XCTAssertTrue(row.accessibilityLabel()?.contains(loc.s("secrets.row.missingValue")) ?? false)
        XCTAssertEqual(manager.librarySyncTextForTesting, loc.s("secrets.vaultSync.library.locked"))

        manager.noticeBannerForTesting.actionButtonForTesting.performClick(nil)
        XCTAssertEqual(unlockedPackages, [library.package.standardizedFileURL.path])
    }

    func testUnlockBannerExplainsWhenThisMacCannotAuthenticate() throws {
        let library = try makeLibrary(synced: true)
        _ = library.secretStore.remove(for: library.secret.id)
        SecretSyncVault.lock(packageURL: library.package)
        var opened: [URL] = []
        let opener = SystemSettingsPaneOpener(openURL: { opened.append($0); return true })
        let manager = makeManager(library, gate: makeGate(.unavailable), settingsOpener: opener)
        waitUntil("the missing value is found") { !manager.missingValueIDsForTesting.isEmpty }

        var messages: [String] = []
        DevTypeAlert.presenterOverride = { _, message, _, _, _, handler in
            messages.append(message)
            handler?(0)
        }
        manager.noticeBannerForTesting.actionButtonForTesting.performClick(nil)

        XCTAssertEqual(messages, [loc.s("secrets.syncVault.authUnavailable")])
        XCTAssertEqual(opened, [SystemSettingsPane.touchID.urls[0]])
    }

    /// Unlocking elsewhere stores values but leaves the library as it was, so no store listener
    /// tells this window.
    func testSecretsWindowPicksUpValuesUnlockedFromAnotherWindow() throws {
        let library = try makeLibrary(synced: true)
        _ = library.secretStore.remove(for: library.secret.id)
        SecretSyncVault.lock(packageURL: library.package)
        let gate = makeGate()
        let coordinator = SecretVaultOperationCoordinator(
            store: library.store,
            secretStore: library.secretStore,
            biometricGate: gate,
            defaults: defaults,
            syncEnableOrUnlockHandler: { _, _, _, secretStore, _, _, _, onFinished in
                _ = secretStore.store("token-value", for: library.secret.id)
                onFinished()
            }
        )
        let manager = makeManager(library, gate: gate, coordinator: coordinator)
        waitUntil("the missing value is found") { !manager.missingValueIDsForTesting.isEmpty }

        XCTAssertTrue(coordinator.beginSyncEnableOrUnlock(in: library.package, from: nil))

        waitUntil("the value is noticed") { manager.missingValueIDsForTesting.isEmpty }
        XCTAssertTrue(manager.noticeBannerForTesting.isHidden)
    }

    func testEditorOffersToUnlockTheSyncVaultForAMissingValue() throws {
        let library = try makeLibrary(synced: true)
        _ = library.secretStore.remove(for: library.secret.id)
        SecretSyncVault.lock(packageURL: library.package)
        let gate = makeGate()
        let coordinator = SecretVaultOperationCoordinator(
            store: library.store,
            secretStore: library.secretStore,
            biometricGate: gate,
            defaults: defaults,
            syncEnableOrUnlockHandler: { package, _, store, secretStore, _, _, _, onFinished in
                _ = try? SecretSyncVault.reconcileFromPackage(
                    at: package,
                    passphrase: "guidance-passphrase",
                    snippetStore: store,
                    secretStore: secretStore,
                    iterations: SecretSyncVault.minimumIterations
                )
                onFinished()
            }
        )
        let editor = SecretEditorController(
            existing: library.secret,
            store: library.store,
            revealStoredValue: { snippet, completion in
                if let value = library.secretStore.secret(for: snippet.id) {
                    completion(.success(.secret(value)))
                } else {
                    completion(.failure(.secretUnavailable))
                }
            },
            biometricGate: gate,
            defaults: defaults,
            announce: { _, _ in },
            vaultCoordinator: coordinator,
            onDismiss: {}
        )
        _ = editor.view
        editor.revealButtonForTesting.performClick(nil)
        let recovery = editor.recoveryButtonForTesting
        XCTAssertFalse(recovery.isHidden)
        XCTAssertEqual(recovery.title, loc.s("secrets.syncVault.unlockButton"))

        recovery.performClick(nil)
        XCTAssertEqual(editor.revealedField.stringValue, "token-value")
        XCTAssertTrue(recovery.isHidden)
    }

    // MARK: - A Mac with no login password

    func testSetupBannerRecommendsALoginPasswordWithoutBlocking() throws {
        let library = try makeLibrary(synced: false)
        _ = library.store.mutateGroups { groups in
            var document = SnippetDocument(groups: groups)
            document.secrets = []
            groups = document.transactionGroups
            return true
        }
        var opened: [URL] = []
        let opener = SystemSettingsPaneOpener(openURL: { opened.append($0); return true })
        let manager = makeManager(library, gate: makeGate(.unavailable), settingsOpener: opener)

        XCTAssertTrue(manager.isSetupBannerVisibleForTesting)
        XCTAssertEqual(manager.protectionStepTextForTesting, loc.s("secrets.setup.step.unavailable"))
        XCTAssertEqual(manager.protectionStepStatusForTesting, loc.s("secrets.setup.recommended"))
        XCTAssertFalse(manager.bannerAddSecretButtonForTesting.isHidden)
        XCTAssertTrue(manager.bannerAddSecretButtonForTesting.isEnabled)
        manager.enableProtectionButtonForTesting.performClick(nil)
        XCTAssertEqual(opened, [SystemSettingsPane.touchID.urls[0]])
    }

    @MainActor
    func testSyncStatusAndSetupStepsWrapInsteadOfTruncating() throws {
        let savedScale = DevTypeAccessibility.textScaleOverride
        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(textScale: 1.5))
        defer {
            ThemeEngine.shared.resetSimulation()
            DevTypeAccessibility.textScaleOverride = savedScale
        }
        let library = try makeLibrary(synced: false)
        // The setup steps show only until the first secret is added.
        _ = library.store.mutateGroups { groups in
            var document = SnippetDocument(groups: groups)
            document.secrets = []
            groups = document.transactionGroups
            return true
        }
        let manager = makeManager(library, gate: makeGate(.unavailable))
        XCTAssertTrue(manager.isSetupBannerVisibleForTesting)
        let window = NSWindow(contentViewController: manager)
        window.isReleasedWhenClosed = false
        window.setContentSize(NSSize(width: 740, height: 500))
        // The first pass gives the labels their width, the next the height that width needs.
        for _ in 0..<3 { window.layoutIfNeeded() }

        for label in manager.wrappingStatusLabelsForTesting {
            XCTAssertFalse(label.isHiddenOrHasHiddenAncestor, label.stringValue)
            let cell = try XCTUnwrap(label.cell)
            XCTAssertTrue(cell.wraps, label.stringValue)
            XCTAssertEqual(label.lineBreakMode, .byWordWrapping, label.stringValue)
            let needed = cell.cellSize(
                forBounds: NSRect(x: 0, y: 0, width: label.bounds.width, height: 10_000)
            )
            XCTAssertGreaterThanOrEqual(label.bounds.height + 1, needed.height, label.stringValue)
        }
        let text = try XCTUnwrap(manager.wrappingStatusLabelsForTesting.first)
        XCTAssertGreaterThan(text.bounds.width, 400, "Only the switch may share a row with the status")
    }

    func testExportAndSyncRefusalsOpenSystemSettings() throws {
        let library = try makeLibrary(synced: true)
        let before = try SecretSyncVault.readEncryptedVault(in: library.package)
        let gate = makeGate(.unavailable)
        var opened: [URL] = []
        let opener = SystemSettingsPaneOpener(openURL: { opened.append($0); return true })
        var messages: [String] = []
        var choice = 0
        DevTypeAlert.presenterOverride = { _, message, _, buttons, _, handler in
            XCTAssertEqual(buttons.first, LocalizationManager.shared.s("secret.setupHint.openSettings"))
            messages.append(message)
            handler?(choice)
        }
        func refuseAll() {
            SecretVaultFlow.beginExport(
                from: nil,
                store: library.store,
                gate: gate,
                backupPreferences: SecretBackupPreferences(defaults: defaults),
                settingsOpener: opener
            )
            SecretSyncVaultFlow.beginEnableOrUnlock(
                in: library.package,
                from: nil,
                store: library.store,
                gate: gate,
                settingsOpener: opener,
                onCompleted: {}
            )
            SecretSyncVaultFlow.beginChangePassphrase(
                in: library.package,
                from: nil,
                store: library.store,
                gate: gate,
                settingsOpener: opener,
                onCompleted: {}
            )
        }

        refuseAll()
        XCTAssertEqual(messages, [
            loc.s("secrets.vault.export.authUnavailable"),
            loc.s("secrets.syncVault.authUnavailable"),
            loc.s("secrets.syncVault.authUnavailable")
        ])
        XCTAssertEqual(opened, Array(repeating: SystemSettingsPane.touchID.urls[0], count: 3))

        choice = 1 // Cancel
        refuseAll()
        XCTAssertEqual(opened.count, 3)
        XCTAssertFalse(VaultPassphraseSheet.isOpen)
        XCTAssertEqual(try SecretSyncVault.readEncryptedVault(in: library.package), before)
    }

    func testMissingSecretWordingFollowsTheLibrary() throws {
        XCTAssertEqual(
            MissingSecretPrompt.message(title: "Token", libraryURL: nil),
            loc.s("secret.missing.message", "Token")
        )
        let library = try makeLibrary(synced: true)
        XCTAssertEqual(
            MissingSecretPrompt.message(title: "Token", libraryURL: library.package),
            loc.s("secret.missing.message", "Token")
        )
        SecretSyncVault.lock(packageURL: library.package)
        XCTAssertEqual(
            MissingSecretPrompt.message(title: "Token", libraryURL: library.package),
            loc.s("secret.missing.syncLocked", "Token")
        )

        var choices: [MissingSecretPrompt.Choice] = []
        DevTypeAlert.presenterOverride = { _, _, _, buttons, _, handler in
            XCTAssertEqual(buttons.first, LocalizationManager.shared.s("secrets.syncVault.unlockButton"))
            for index in buttons.indices { handler?(index) }
        }
        MissingSecretPrompt.present(title: "Token", libraryURL: library.package) { choices.append($0) }
        XCTAssertEqual(choices, [.unlockSyncVault, .manageSecrets, .dismiss])
    }

    /// A cancelled unlock must not repeat the copy, which would bring the same alert back.
    func testCopyIsRetriedOnlyAfterTheVaultWasUnlocked() throws {
        let library = try makeLibrary(synced: true)
        SecretSyncVault.lock(packageURL: library.package)
        var unlocks = false
        let coordinator = SecretVaultOperationCoordinator(
            store: library.store,
            secretStore: library.secretStore,
            biometricGate: makeGate(),
            defaults: defaults,
            syncEnableOrUnlockHandler: { package, _, store, secretStore, _, _, _, onFinished in
                if unlocks {
                    _ = try? SecretSyncVault.reconcileFromPackage(
                        at: package,
                        passphrase: "guidance-passphrase",
                        snippetStore: store,
                        secretStore: secretStore,
                        iterations: SecretSyncVault.minimumIterations
                    )
                }
                onFinished()
            }
        )
        var retries = 0
        func unlock() {
            MissingSecretPrompt.unlockSyncVault(in: library.package, from: nil, coordinator: coordinator) {
                retries += 1
            }
        }

        unlock()
        XCTAssertEqual(retries, 0)
        unlocks = true
        unlock()
        XCTAssertEqual(retries, 1)
    }

    // MARK: - Turning sync off

    private func makeDisableCoordinator(
        _ library: Library,
        onUnlock: @escaping () -> Void = {}
    ) -> SecretVaultOperationCoordinator {
        SecretVaultOperationCoordinator(
            store: library.store,
            secretStore: library.secretStore,
            biometricGate: makeGate(),
            defaults: defaults,
            syncEnableOrUnlockHandler: { _, _, _, _, _, _, _, onFinished in
                onUnlock()
                onFinished()
            }
        )
    }

    func testTurningSyncOffWhileLockedWarnsAndUnlocksFirst() throws {
        let library = try makeLibrary(synced: true)
        SecretSyncVault.lock(packageURL: library.package)
        var unlocks = 0
        let coordinator = makeDisableCoordinator(library) { unlocks += 1 }
        var alert: (message: String, style: NSAlert.Style, buttons: [String])?
        DevTypeAlert.presenterOverride = { _, message, style, buttons, _, handler in
            alert = (message, style, buttons)
            handler?(0)
        }

        XCTAssertTrue(coordinator.beginSyncDisable(in: library.package, from: nil))
        waitUntil("the operation ends") { alert != nil && coordinator.state == .idle }

        XCTAssertEqual(alert?.message, loc.s("secrets.syncVault.disable.message.locked"))
        XCTAssertEqual(alert?.style, .critical)
        XCTAssertEqual(alert?.buttons, [
            loc.s("secrets.syncVault.unlockButton"),
            loc.s("common.cancel"),
            loc.s("secrets.syncVault.disable.anyway")
        ])
        XCTAssertEqual(unlocks, 1)
        XCTAssertTrue(SecretSyncVault.hasSyncVault(in: library.package))
    }

    func testTurningSyncOffNamesHowManyValuesCouldBeLostAndCancelKeepsTheVault() throws {
        let library = try makeLibrary(synced: true)
        _ = library.secretStore.remove(for: library.secret.id)
        let coordinator = makeDisableCoordinator(library)
        var messages: [String] = []
        DevTypeAlert.presenterOverride = { _, message, _, _, _, handler in
            messages.append(message)
            handler?(1) // Cancel
        }

        XCTAssertTrue(coordinator.beginSyncDisable(in: library.package, from: nil))
        waitUntil("the operation ends") { !messages.isEmpty && coordinator.state == .idle }

        XCTAssertEqual(messages, [loc.s("secrets.syncVault.disable.message.missing", "1")])
        XCTAssertTrue(SecretSyncVault.hasSyncVault(in: library.package))
    }

    /// Another Mac's new value for a secret that also has an old one here, delivered to the synced
    /// folder but not read yet.
    private func deliverNewerValue(to library: Library) throws {
        var newer = library.secret
        newer.updatedAt = library.secret.updatedAt.addingTimeInterval(60)
        let data = try SecretSyncVault.encrypt(
            records: [.live(secret: newer, value: "newer-value")],
            passphrase: passphrase,
            iterations: SecretSyncVault.minimumIterations
        )
        try data.write(to: SecretSyncVault.vaultURL(in: library.package))
    }

    func testTurningSyncOffWarnsAboutChangesThisMacHasNotRead() throws {
        let library = try makeLibrary(synced: true)
        try deliverNewerValue(to: library)
        let coordinator = makeDisableCoordinator(library)
        var alert: (message: String, buttons: [String])?
        DevTypeAlert.presenterOverride = { _, message, _, buttons, _, handler in
            alert = (message, buttons)
            handler?(1) // Cancel
        }

        XCTAssertTrue(coordinator.beginSyncDisable(in: library.package, from: nil))
        waitUntil("the operation ends") { alert != nil && coordinator.state == .idle }

        XCTAssertEqual(alert?.message, loc.s("secrets.syncVault.disable.message.changed"))
        XCTAssertEqual(alert?.buttons.first, loc.s("secrets.syncVault.syncNowButton"))
        XCTAssertTrue(SecretSyncVault.hasSyncVault(in: library.package))
    }

    /// The change arrives while the harmless confirmation is open.
    func testConfirmedDisableStopsWhenTheVaultChangedMeanwhile() throws {
        let library = try makeLibrary(synced: true)
        let coordinator = makeDisableCoordinator(library)
        var messages: [String] = []
        DevTypeAlert.presenterOverride = { _, message, _, buttons, _, handler in
            messages.append(message)
            if messages.count == 1 {
                try? self.deliverNewerValue(to: library)
                handler?(0) // Turn off
            } else {
                handler?(buttons.count - 2) // Cancel
            }
        }

        XCTAssertTrue(coordinator.beginSyncDisable(in: library.package, from: nil))
        waitUntil("the operation ends") { messages.count == 2 && coordinator.state == .idle }

        XCTAssertEqual(messages, [
            loc.s("secrets.syncVault.disable.message"),
            loc.s("secrets.syncVault.disable.message.changed")
        ])
        XCTAssertTrue(SecretSyncVault.hasSyncVault(in: library.package))
    }

    func testDisableRiskPutsMissingValuesFirst() {
        typealias Risk = SecretSyncVaultFlow.DisableRisk
        XCTAssertEqual(Risk.evaluate(isUnlocked: true, missingValueCount: 0, localVaultNeedsRecovery: false), Risk.none)
        XCTAssertEqual(Risk.evaluate(isUnlocked: false, missingValueCount: 0, localVaultNeedsRecovery: false), .lockedVault)
        XCTAssertEqual(
            Risk.evaluate(isUnlocked: true, missingValueCount: 0, localVaultNeedsRecovery: true),
            .unreadableLocalVault
        )
        XCTAssertEqual(
            Risk.evaluate(
                isUnlocked: true,
                missingValueCount: 0,
                localVaultNeedsRecovery: false,
                hasUnseenChanges: true
            ),
            .unseenChanges
        )
        XCTAssertEqual(
            Risk.evaluate(isUnlocked: false, missingValueCount: 2, localVaultNeedsRecovery: true),
            .missingValues(count: 2)
        )
    }

    // MARK: - Changing the passphrase

    func testChangePassphraseAsksFirstAndReencryptsTheVault() throws {
        let library = try makeLibrary(synced: true)
        var toasts: [String] = []
        ToastPanel.showObserverForTesting = { message, _, _, _ in toasts.append(message) }
        var finished = false

        SecretSyncVaultFlow.beginChangePassphrase(
            in: library.package,
            from: nil,
            store: library.store,
            secretStore: library.secretStore,
            gate: makeGate(),
            iterations: SecretSyncVault.minimumIterations,
            onCompleted: { finished = true }
        )
        let sheet = try XCTUnwrap(VaultPassphraseSheet.activeControllerForTesting)
        XCTAssertEqual(sheet.titleTextForTesting, loc.s("secrets.syncVault.changePassphrase.title"))
        for field in [sheet.passphraseFieldForTesting, sheet.confirmPassphraseFieldForTesting] {
            field.stringValue = "replacement-passphrase"
            sheet.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: field))
        }
        sheet.submitTapped()
        waitUntil("the passphrase changes") { finished && !toasts.isEmpty }

        XCTAssertEqual(toasts, [loc.s("secrets.syncVault.changePassphrase.success")])
        let data = try SecretSyncVault.readEncryptedVault(in: library.package)
        XCTAssertNoThrow(try SecretSyncVault.decrypt(data, passphrase: "replacement-passphrase"))
        XCTAssertThrowsError(try SecretSyncVault.decrypt(data, passphrase: passphrase))
    }

    func testChangePassphraseStopsWhenAuthenticationIsCancelled() throws {
        let library = try makeLibrary(synced: true)
        let before = try SecretSyncVault.readEncryptedVault(in: library.package)
        var finished = 0

        SecretSyncVaultFlow.beginChangePassphrase(
            in: library.package,
            from: nil,
            store: library.store,
            secretStore: library.secretStore,
            gate: makeGate(outcomes: [.cancelled]),
            iterations: SecretSyncVault.minimumIterations,
            onCompleted: { finished += 1 }
        )

        XCTAssertFalse(VaultPassphraseSheet.isOpen)
        XCTAssertEqual(finished, 1)
        XCTAssertEqual(try SecretSyncVault.readEncryptedVault(in: library.package), before)
    }

    func testPreferencesOffersChangePassphraseOnlyWhileUnlocked() throws {
        let library = try makeLibrary(synced: true)
        let gate = makeGate()
        let pane = SnippetsPreferencesViewController(
            store: library.store,
            vaultCoordinator: makeDisableCoordinator(library),
            biometricGate: gate,
            defaults: defaults
        )
        pane.loadView()
        XCTAssertEqual(pane.changeSyncPassphraseButton?.isHidden, false)
        XCTAssertEqual(pane.moveLibraryForSyncButton?.isHidden, true)
        XCTAssertEqual(
            pane.secretBackupStatusLabel.stringValue,
            loc.s("secrets.backup.status.syncedCopy"),
            "A synced copy must not be called a backup"
        )

        SecretSyncVault.lock(packageURL: library.package)
        pane.refreshSecretsCard()
        XCTAssertEqual(pane.changeSyncPassphraseButton?.isHidden, true)
    }

    // MARK: - Backups

    /// A secret added while the vault is locked, as it is after every launch, exists only here.
    func testASecretAddedWhileTheVaultIsLockedIsNotCalledSynced() throws {
        let library = try makeLibrary(synced: true)
        SecretSyncVault.lock(packageURL: library.package)
        let manager = makeManager(library, gate: makeGate())
        XCTAssertEqual(manager.backupStatusTextForTesting, loc.s("secrets.backup.status.syncedCopy"))

        let added = SecretModel(title: "Added while locked")
        _ = library.secretStore.store("local-only", for: added.id)
        _ = library.store.mutateGroups { groups in
            var document = SnippetDocument(groups: groups)
            document.secrets.append(added)
            groups = document.transactionGroups
            return true
        }
        let expected = loc.p("secrets.backup.status.unsynced", count: 1, "1")
        waitUntil("the status changes") { manager.backupStatusTextForTesting == expected }

        try SecretSyncVault.reconcileFromPackage(
            at: library.package,
            passphrase: passphrase,
            snippetStore: library.store,
            secretStore: library.secretStore,
            iterations: SecretSyncVault.minimumIterations
        )
        manager.vaultCoordinatorForTesting.onRefreshSyncStatus?()
        XCTAssertEqual(manager.backupStatusTextForTesting, loc.s("secrets.backup.status.syncedCopy"))
    }

    func testExportIsRecordedOnlyAfterTheFileIsWritten() throws {
        let library = try makeLibrary(synced: false)
        let preferences = SecretBackupPreferences(defaults: defaults)
        let started = Date(timeIntervalSince1970: 1_800_000_000)
        func export(to url: URL) throws {
            try SecretVaultFlow.writeExport(
                to: url,
                store: library.store,
                secretStore: library.secretStore,
                passphrase: passphrase,
                backupPreferences: preferences,
                iterations: SecretVaultBackup.minimumIterations,
                now: { started }
            )
        }

        // A plain file where the folder should be makes the write fail.
        let blocker = directory.appendingPathComponent("blocker")
        try Data().write(to: blocker)
        XCTAssertThrowsError(try export(to: blocker.appendingPathComponent("vault.devtypevault")))
        XCTAssertNil(preferences.lastExportDate)

        try export(to: directory.appendingPathComponent("vault.devtypevault"))
        XCTAssertEqual(preferences.lastExportDate, started)
    }

    func testSecretsWindowRemindsOnceToBackUpAndKeepsTheStatusLine() throws {
        let library = try makeLibrary(synced: false)
        let manager = makeManager(library, gate: makeGate())

        XCTAssertFalse(manager.isSetupBannerVisibleForTesting)
        XCTAssertFalse(manager.noticeBannerForTesting.isHidden)
        XCTAssertEqual(
            manager.noticeBannerForTesting.messageTextForTesting,
            loc.s("secrets.backup.nudge.message")
        )
        XCTAssertEqual(manager.backupStatusTextForTesting, loc.s("secrets.backup.status.never"))

        manager.noticeBannerForTesting.dismissButtonForTesting.performClick(nil)

        XCTAssertTrue(manager.noticeBannerForTesting.isHidden)
        XCTAssertEqual(manager.backupStatusTextForTesting, loc.s("secrets.backup.status.never"))
        XCTAssertTrue(makeManager(library, gate: makeGate()).noticeBannerForTesting.isHidden)
    }

    func testUnprovisionedBuildLeadsWithLibrarySync() throws {
        let library = try makeLibrary(synced: false)
        let manager = makeManager(library, gate: makeGate())
        XCTAssertTrue(manager.vaultSyncSwitchForTesting.isHidden)
        XCTAssertEqual(manager.librarySyncButtonForTesting.style, .primary)
        XCTAssertEqual(manager.librarySyncTextForTesting, loc.s("secrets.vaultSync.library.off"))
    }

    // MARK: - Vault Recovery

    func testRecoveryActionsMatchTheProblem() {
        func actions(_ condition: VaultCondition?, locked: Bool = false) -> [VaultRecoveryActions.Action] {
            let result = VaultRecoveryActions.actions(for: condition, keychainLocked: locked)
            return [result.primary].compactMap { $0 } + result.secondary
        }
        let mismatch = VaultCondition.vaultKeyACLMismatch(pendingAuthorizations: 1, quarantinedCount: 0)
        XCTAssertEqual(actions(nil), [])
        XCTAssertEqual(actions(nil, locked: true), [.unlockKeychain])
        XCTAssertEqual(actions(.keyUnusable(.vaultKeyMissing(sealedCount: 1)), locked: true), [.unlockKeychain])
        // These secrets are recoverable, so Reset must not be offered.
        XCTAssertEqual(actions(mismatch), [.repair])
        XCTAssertEqual(actions(.pendingLegacyAccounts(count: 1)), [.repair])
        XCTAssertEqual(actions(.unreadableLiveArchive(quarantinedCount: 0)), [.restore, .reset])
        XCTAssertEqual(actions(.keyUnusable(.vaultKeyMissing(sealedCount: 1))), [.restore, .reset])
        XCTAssertEqual(actions(.quarantinedArchives([])), [.review])
    }

    func testRecoverySheetOffersUnlockForALockedKeychainAndNeverCallsItHealthy() {
        let store = SecretStore(backing: InMemorySecretBackingStore())
        let monitor = VaultHealthMonitor(store: store)
        var unlocks = 0
        let controller = VaultRecoveryViewController(
            monitor: monitor,
            store: store,
            unlockKeychain: { completion in
                unlocks += 1
                completion(.failed)
            }
        )
        _ = controller.view
        monitor.applySnapshotForTesting(VaultHealthSnapshot(keychainLocked: true))

        XCTAssertEqual(controller.statusTextForTesting, loc.s("vault.status.locked"))
        XCTAssertEqual(controller.unlockButtonForTesting?.isHidden, false)
        XCTAssertEqual(controller.repairButtonForTesting?.isHidden, true)
        XCTAssertEqual(controller.resetButtonForTesting?.isHidden, true)

        controller.unlockKeychainTapped()
        XCTAssertEqual(unlocks, 1)
        XCTAssertEqual(controller.feedbackTextForTesting, loc.s("secret.keychainLocked.stillLocked"))
        XCTAssertEqual(controller.unlockButtonForTesting?.isEnabled, true)
    }

    func testRecoverySheetStartsRestoreAndResetForAnUnusableKey() throws {
        let store = SecretStore(backing: InMemorySecretBackingStore())
        let monitor = VaultHealthMonitor(store: store)
        let library = try makeLibrary(synced: false)
        var started: [VaultRecoverySheet.VaultOperation] = []
        let controller = VaultRecoveryViewController(
            monitor: monitor,
            store: store,
            vaultCoordinator: makeDisableCoordinator(library),
            onStartVaultOperation: { started.append($0) }
        )
        _ = controller.view
        monitor.applySnapshotForTesting(VaultHealthSnapshot(keyEpoch: .vaultKeyMissing(sealedCount: 3)))

        XCTAssertEqual(controller.restoreButtonForTesting?.isHidden, false)
        XCTAssertEqual(controller.resetButtonForTesting?.isHidden, false)
        XCTAssertEqual(controller.repairButtonForTesting?.isHidden, true)
        controller.restoreVaultTapped()
        controller.resetVaultTapped()
        XCTAssertEqual(started, [.restore, .reset])

        monitor.applySnapshotForTesting(
            VaultHealthSnapshot(vaultKeyACLMismatch: true, totalAccountsNeedingAuthorization: 1)
        )
        XCTAssertEqual(controller.resetButtonForTesting?.isHidden, true)
        XCTAssertEqual(controller.repairButtonForTesting?.isHidden, false)
    }

    func testSecretsWindowOffersToUnlockALockedKeychain() throws {
        let library = try makeLibrary(synced: false)
        let monitor = VaultHealthMonitor(store: library.secretStore)
        var unlocks = 0
        let manager = makeManager(library, gate: makeGate(), monitor: monitor, unlockKeychain: { completion in
            unlocks += 1
            completion(.recovered)
        })
        XCTAssertFalse(manager.isVaultBannerVisibleForTesting)

        monitor.applySnapshotForTesting(VaultHealthSnapshot(keychainLocked: true))
        XCTAssertEqual(manager.vaultBannerTextForTesting, loc.s("vault.banner.keychainLocked"))
        XCTAssertTrue(manager.noticeBannerForTesting.isHidden, "Only one banner may occupy the slot")
        manager.vaultBannerActionButtonForTesting?.performClick(nil)
        XCTAssertEqual(unlocks, 1)

        monitor.applySnapshotForTesting(.healthy)
        XCTAssertFalse(manager.isVaultBannerVisibleForTesting)
    }
}
