import AppKit
import XCTest
@testable import DevTypeAppCore
@testable import ExpanderEngine

/// What the user sees while setting up secret protection, passphrases, and API keys. Every
/// Keychain, browser, and System Settings call is a fake.
final class SecretSetupUXTests: XCTestCase {
    private var suite = ""
    private var defaults: UserDefaults!
    private var directory: URL!
    private let loc = LocalizationManager.shared

    override func setUpWithError() throws {
        try super.setUpWithError()
        suite = "devtype.tests.secrets.setup.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("secret-setup-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() {
        DevTypeAlert.presenterOverride = nil
        SnippetImportFlow.addSecretsOverride = nil
        SnippetImportFlow.exportReportOverride = nil
        SnippetImportFlow.tagImportedLibraryOverride = nil
        defaults?.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: directory)
        super.tearDown()
    }

    private func makeStore(_ secrets: [SecretModel]) -> SnippetStore {
        let store = SnippetStore(
            location: .init(
                fileURL: directory.appendingPathComponent("snippets.json"),
                expectsExistingLibrary: false
            ),
            localSupportDirectory: directory,
            secretStore: SecretStore(backing: InMemorySecretBackingStore())
        )
        if !secrets.isEmpty {
            _ = store.saveGroups([
                SnippetGroup(name: SnippetDocument.defaultGroupName, snippets: secrets.map(\.snippetAdapter))
            ])
        }
        return store
    }

    private func change(_ field: NSTextField, to text: String, in controller: NSControlTextEditingDelegate) {
        field.stringValue = text
        controller.controlTextDidChange?(
            Notification(name: NSControl.textDidChangeNotification, object: field)
        )
    }

    // MARK: - Wording

    func testProtectionCopyNamesWhatThisMacAsksForAndTheRealTimes() {
        XCTAssertEqual(
            SecretProtectionCopy.requirementTitle(for: .biometry("Touch ID"), loc: loc),
            loc.s("prefs.secrets.requireBiometry", "Touch ID")
        )
        XCTAssertFalse(
            SecretProtectionCopy.requirementTitle(for: .passwordOnly, loc: loc).contains("Touch ID"),
            "a Mac without a sensor must not be promised Touch ID"
        )

        let standard = SecretProtectionCopy.detail(for: .biometry("Touch ID"), defaults: defaults, loc: loc)
        XCTAssertTrue(standard.contains(loc.s("prefs.secrets.note.reuse", "30")))
        XCTAssertTrue(standard.contains(loc.s("prefs.secrets.note.clipboard", "90")))

        SecretPreferences.setAsksEveryTime(true, defaults: defaults)
        SecretPreferences.setClipboardClearSeconds(30, defaults: defaults)
        let strict = SecretProtectionCopy.detail(for: .biometry("Touch ID"), defaults: defaults, loc: loc)
        XCTAssertTrue(strict.contains(loc.s("prefs.secrets.note.everyTime")))
        XCTAssertTrue(strict.contains(loc.s("prefs.secrets.note.clipboard", "30")))
    }

    // MARK: - Popover

    func testPopoverOffersSystemSettingsOnlyWhenThatIsTheFix() {
        let auth = StubBiometricAuthenticator(availability: .unavailable)
        auth.stubbedSetupHint = .setLoginPassword
        let gate = BiometricGate(authenticator: auth, defaults: defaults)
        var opened: [URL] = []
        let controller = SecretProtectionPopoverController(
            coordinator: SecretVaultOperationCoordinator(
                store: makeStore([]), biometricGate: gate, defaults: defaults
            ),
            biometricGate: gate,
            defaults: defaults,
            settingsOpener: SystemSettingsPaneOpener(openURL: { opened.append($0); return true }),
            onOpenPreferences: {},
            onDismiss: { _ in }
        )
        _ = controller.view

        XCTAssertEqual(controller.setupHintTextForTesting, loc.s("secret.setupHint.setLoginPassword"))
        let button = controller.openSystemSettingsButtonForTesting
        XCTAssertFalse(button.isHidden)
        XCTAssertTrue(controller.focusCandidates.contains(button))
        button.performClick(nil)
        XCTAssertEqual(opened, [SystemSettingsPane.touchID.urls[0]])

        // The password was set while the popover stayed open.
        auth.stubbedAvailability = .passwordOnly
        auth.stubbedSetupHint = .none
        XCTAssertTrue(gate.notifyIfProtectionSetupChanged())
        XCTAssertNil(controller.setupHintTextForTesting)
        XCTAssertTrue(button.isHidden)
        XCTAssertEqual(controller.toggleTitleForTesting, loc.s("prefs.secrets.requireBiometry.password"))
        XCTAssertEqual(
            controller.toggleSwitchForTesting.accessibilityLabel(),
            loc.s("prefs.secrets.requireBiometry.password")
        )
    }

    // MARK: - Preferences card

    private func makePane(
        auth: StubBiometricAuthenticator,
        secrets: [SecretModel] = [],
        openSecretManager: @escaping () -> Void = {}
    ) -> SnippetsPreferencesViewController {
        let gate = BiometricGate(authenticator: auth, defaults: defaults)
        let store = makeStore(secrets)
        let pane = SnippetsPreferencesViewController(
            store: store,
            vaultCoordinator: SecretVaultOperationCoordinator(store: store, biometricGate: gate, defaults: defaults),
            biometricGate: gate,
            defaults: defaults,
            notificationCenter: NotificationCenter(),
            settingsOpener: SystemSettingsPaneOpener(openURL: { _ in true }),
            openSecretManager: openSecretManager
        )
        _ = pane.view
        return pane
    }

    func testSecretsCardCountsSecretsAndOpensTheManager() {
        var opens = 0
        let pane = makePane(
            auth: StubBiometricAuthenticator(availability: .biometry("Touch ID")),
            secrets: [SecretModel(title: "Work login"), SecretModel(title: "Deploy key")],
            openSecretManager: { opens += 1 }
        )
        XCTAssertEqual(pane.secretCountTextForTesting, loc.p("prefs.secrets.count", count: 2, "2"))
        pane.manageSecretsButtonForTesting?.performClick(nil)
        XCTAssertEqual(opens, 1)
    }

    func testSecretsCardSpringsBackWhenAWeakerSettingIsDeclined() throws {
        let auth = StubBiometricAuthenticator(availability: .biometry("Touch ID"), outcomes: [.cancelled])
        let pane = makePane(auth: auth)
        let popup = pane.clipboardClearPopupForTesting
        XCTAssertEqual(popup.numberOfItems, SecretPreferences.allowedClipboardClearSeconds.count)
        XCTAssertEqual(popup.selectedItem?.representedObject as? Int, 90)

        popup.selectItem(at: try XCTUnwrap(SecretPreferences.allowedClipboardClearSeconds.firstIndex(of: 180)))
        popup.sendAction(popup.action, to: popup.target)
        XCTAssertEqual(SecretPreferences.clipboardClearSeconds(defaults: defaults), 90)
        XCTAssertEqual(popup.selectedItem?.representedObject as? Int, 90)
        XCTAssertTrue(popup.isEnabled)

        popup.selectItem(at: 0)
        popup.sendAction(popup.action, to: popup.target)
        XCTAssertEqual(SecretPreferences.clipboardClearSeconds(defaults: defaults), 15)
        XCTAssertTrue(pane.secretProtectionNoteForTesting.contains(loc.s("prefs.secrets.note.clipboard", "15")))

        let everyTime = pane.askEveryTimeSwitchForTesting
        everyTime.state = .on
        everyTime.sendAction(everyTime.action, to: everyTime.target)
        XCTAssertTrue(SecretPreferences.asksEveryTime(defaults: defaults))
        everyTime.state = .off
        everyTime.sendAction(everyTime.action, to: everyTime.target)
        XCTAssertTrue(SecretPreferences.asksEveryTime(defaults: defaults))
        XCTAssertEqual(everyTime.state, .on)
    }

    func testSecretsCardExplainsAMacWithNoLoginPassword() {
        let auth = StubBiometricAuthenticator(availability: .unavailable)
        auth.stubbedSetupHint = .setLoginPassword
        let pane = makePane(auth: auth)
        XCTAssertEqual(pane.secretSetupHintTextForTesting, loc.s("secret.setupHint.setLoginPassword"))
        XCTAssertEqual(pane.secretSetupHintButtonForTesting?.isHidden, false)
        XCTAssertFalse(pane.askEveryTimeSwitchForTesting.isEnabled)

        auth.stubbedAvailability = .biometry("Touch ID")
        auth.stubbedSetupHint = .none
        pane.refreshSecretsCard()
        XCTAssertNil(pane.secretSetupHintTextForTesting)
        XCTAssertEqual(pane.secretSetupHintButtonForTesting?.isHidden, true)
        XCTAssertEqual(pane.requireBiometryTitleForTesting, loc.s("prefs.secrets.requireBiometry", "Touch ID"))
        XCTAssertTrue(pane.askEveryTimeSwitchForTesting.isEnabled)
    }

    // MARK: - Passphrase sheet

    private func makeSheet(_ mode: VaultPassphraseSheetController.Mode) -> VaultPassphraseSheetController {
        let controller = VaultPassphraseSheetController(
            mode: mode,
            announcementCoordinator: VoiceOverAnnouncementCoordinator(coalesceInterval: 0, post: { _, _, _ in }),
            onSubmit: { _, _ in },
            onCancel: {}
        )
        _ = controller.view
        return controller
    }

    func testPassphraseSheetShowsBothFieldsAndHidesThemWhenBusyOrDismissed() throws {
        let sheet = makeSheet(.createNew(minimumLength: 8))
        change(sheet.passphraseFieldForTesting, to: " correct-horse ", in: sheet)
        change(sheet.confirmPassphraseFieldForTesting, to: " correct-horse ", in: sheet)
        let reveal = try XCTUnwrap(sheet.revealButtonForTesting)
        XCTAssertEqual(reveal.title, loc.s("secrets.vault.passphrase.show"))

        reveal.performClick(nil)
        XCTAssertTrue(sheet.isRevealedForTesting)
        XCTAssertEqual(reveal.title, loc.s("secrets.vault.passphrase.hide"))
        XCTAssertEqual(sheet.revealedPassphraseFieldForTesting.stringValue, " correct-horse ", "never trimmed")
        XCTAssertEqual(sheet.revealedConfirmPassphraseFieldForTesting.stringValue, " correct-horse ")
        XCTAssertTrue(sheet.passphraseFieldForTesting.stringValue.isEmpty)
        XCTAssertEqual(sheet.submitButtonForTesting?.isEnabled, true)

        sheet.setBusy(true, statusMessage: nil)
        XCTAssertFalse(sheet.isRevealedForTesting)
        XCTAssertFalse(reveal.isEnabled)
        sheet.setBusy(false)

        reveal.performClick(nil)
        sheet.submitTapped()
        XCTAssertFalse(sheet.isRevealedForTesting)
        for field in [
            sheet.passphraseFieldForTesting, sheet.confirmPassphraseFieldForTesting,
            sheet.revealedPassphraseFieldForTesting, sheet.revealedConfirmPassphraseFieldForTesting
        ] {
            XCTAssertTrue(field.stringValue.isEmpty)
        }
    }

    func testStrengthAdvisesButNeverBlocks() {
        let sheet = makeSheet(.createNew(minimumLength: 8))
        XCTAssertTrue(sheet.strengthTextForTesting.isEmpty)

        change(sheet.passphraseFieldForTesting, to: "password123", in: sheet)
        change(sheet.confirmPassphraseFieldForTesting, to: "password123", in: sheet)
        XCTAssertEqual(sheet.strengthTextForTesting, loc.s("secrets.vault.passphrase.strength.weak"))
        XCTAssertEqual(sheet.submitButtonForTesting?.isEnabled, true)
        XCTAssertTrue(sheet.validationTextForTesting.isEmpty)

        change(sheet.passphraseFieldForTesting, to: "orbit candle fern tuba", in: sheet)
        XCTAssertEqual(sheet.strengthTextForTesting, loc.s("secrets.vault.passphrase.strength.strong"))
    }

    func testOnlySpacesIsRefusedForANewPassphraseButNotForUnlocking() {
        let blank = String(repeating: " ", count: 12)
        let new = VaultPassphraseSheetController.validate(
            passphrase: blank, confirmation: blank, mode: .createNew(minimumLength: 8)
        )
        XCTAssertFalse(new.isValid)
        XCTAssertEqual(new.errorMessage, loc.s("secrets.vault.passphrase.blank"))
        // A file made before this rule must stay openable.
        XCTAssertTrue(
            VaultPassphraseSheetController.validate(passphrase: blank, confirmation: "", mode: .unlockExisting).isValid
        )

        let unlock = makeSheet(.unlockExisting)
        change(unlock.passphraseFieldForTesting, to: "password123", in: unlock)
        XCTAssertTrue(unlock.strengthTextForTesting.isEmpty, "an existing passphrase is not rated")
        XCTAssertNotNil(unlock.revealButtonForTesting)
    }

    // MARK: - Cloud API key

    func testCloudKeyControlsFollowDraftAndStoredKey() {
        func action(_ draft: Bool, _ state: GeminiCredentialDisplayState) -> CloudAPIKeyControls.PrimaryAction {
            CloudAPIKeyControls.resolve(hasDraft: draft, credential: state).primaryAction
        }
        XCTAssertEqual(action(true, .missing), .saveDraft)
        XCTAssertEqual(action(true, .configured), .saveDraft)
        XCTAssertEqual(action(false, .configured), .testStored)
        XCTAssertEqual(action(false, .missing), .unavailable)
        XCTAssertEqual(action(false, .unavailable), .unavailable)
        XCTAssertFalse(CloudAPIKeyControls.resolve(hasDraft: true, credential: .missing).canDelete)
        XCTAssertTrue(CloudAPIKeyControls.resolve(hasDraft: false, credential: .unavailable).canDelete)
    }

    func testEveryCloudVerdictHasItsOwnSentence() {
        let results: [APIKeyValidationResult] = [
            .valid(modelName: "m"), .invalidKey(reason: "raw provider text"), .rateLimited,
            .quotaExhausted, .networkError(reason: "raw provider text")
        ]
        var sentences = Set<String>()
        for purpose in [CloudAPIKeyVerdict.Purpose.saveDraft, .testStored] {
            for result in results {
                let verdict = CloudAPIKeyVerdict.resolve(result, purpose: purpose)
                let sentence = loc.s(verdict.localizationKey, "Provider")
                XCTAssertNotEqual(sentence, verdict.localizationKey)
                XCTAssertFalse(sentence.contains("raw provider text"))
                XCTAssertEqual(verdict.isSuccess, result.isValid)
                sentences.insert(sentence)
            }
        }
        XCTAssertEqual(sentences.count, results.count * 2)
    }

    /// In-memory stand-in for the Keychain and the provider.
    private final class KeyWorld {
        var stored: String?
        var result = APIKeyValidationResult.valid(modelName: "m")
        var validated: [String] = []
        var saves = 0
        var opened: [URL] = []

        var access: CloudAPIKeyAccess {
            CloudAPIKeyAccess(
                readState: { _ in self.stored.map { .available($0) } ?? .missing },
                save: { key, _ in
                    self.stored = key
                    self.saves += 1
                },
                delete: { _ in self.stored = nil },
                validate: { key, _ in
                    await MainActor.run {
                        self.validated.append(key)
                        return self.result
                    }
                },
                readVoiceGeminiState: { .missing },
                openURL: { self.opened.append($0) }
            )
        }
    }

    private func makeAIPane(_ world: KeyWorld) -> AIPreferencesViewController {
        let pane = AIPreferencesViewController(
            featureAvailable: true, showExperimentalLappi: false, cloudKeyAccess: world.access
        )
        _ = pane.view
        return pane
    }

    private func typeKey(_ key: String, in pane: AIPreferencesViewController) {
        pane.cloudAPIKeyField.stringValue = key
        pane.controlTextDidChange(
            Notification(name: NSControl.textDidChangeNotification, object: pane.cloudAPIKeyField)
        )
    }

    private func waitUntil(_ condition: () -> Bool) {
        let deadline = Date().addingTimeInterval(5)
        while !condition(), Date() < deadline { runMainLoop(for: 0.01) }
        XCTAssertTrue(condition())
    }

    func testUnverifiableKeyIsKeptAndRejectedKeyIsNot() throws {
        let world = KeyWorld()
        let pane = makeAIPane(world)
        let provider = loc.s(AIPreferences.cloudProvider.localizationKey)
        let primary = try XCTUnwrap(pane.cloudKeyPrimaryButtonForTesting)
        XCTAssertFalse(primary.isEnabled)
        XCTAssertEqual(pane.cloudKeyDeleteButtonForTesting?.isEnabled, false)

        world.result = .invalidKey(reason: "no")
        typeKey("bad-key", in: pane)
        XCTAssertTrue(primary.isEnabled)
        primary.performClick(nil)
        waitUntil { pane.cloudKeyStatusTextForTesting == loc.s("prefs.ai.cloud.key.saveResult.invalid", provider) }
        XCTAssertNil(world.stored)
        XCTAssertEqual(pane.cloudAPIKeyField.stringValue, "bad-key", "left in place to be corrected")

        world.result = .networkError(reason: "offline")
        typeKey("good-key", in: pane)
        primary.performClick(nil)
        waitUntil { pane.cloudKeyStatusTextForTesting == loc.s("prefs.ai.cloud.key.saveResult.networkError", provider) }
        XCTAssertEqual(world.stored, "good-key")
        XCTAssertTrue(pane.cloudAPIKeyField.stringValue.isEmpty)
        XCTAssertEqual(primary.title, loc.s("prefs.ai.cloud.key.testSaved"))
    }

    func testTestingAStoredKeyNeverWritesOrShowsIt() throws {
        let world = KeyWorld()
        world.stored = "stored-key"
        let pane = makeAIPane(world)
        let provider = loc.s(AIPreferences.cloudProvider.localizationKey)
        let primary = try XCTUnwrap(pane.cloudKeyPrimaryButtonForTesting)
        XCTAssertEqual(primary.title, loc.s("prefs.ai.cloud.key.testSaved"))

        primary.performClick(nil)
        waitUntil { pane.cloudKeyStatusTextForTesting == loc.s("prefs.ai.cloud.key.testResult.valid", provider) }
        XCTAssertEqual(world.validated, ["stored-key"])
        XCTAssertEqual(world.saves, 0)
        XCTAssertTrue(pane.cloudAPIKeyField.stringValue.isEmpty)

        pane.cloudKeyGetButtonForTesting?.performClick(nil)
        XCTAssertEqual(world.opened, [try XCTUnwrap(AIPreferences.cloudProvider.apiKeyPageURL)])
    }

    func testDeletingAKeyAsksFirst() throws {
        let world = KeyWorld()
        world.stored = "stored-key"
        let pane = makeAIPane(world)
        let delete = try XCTUnwrap(pane.cloudKeyDeleteButtonForTesting)

        DevTypeAlert.presenterOverride = { _, _, _, _, _, handler in handler?(1) }
        delete.performClick(nil)
        XCTAssertEqual(world.stored, "stored-key")

        DevTypeAlert.presenterOverride = { _, _, _, _, _, handler in handler?(0) }
        delete.performClick(nil)
        XCTAssertNil(world.stored)
    }

    // MARK: - Ways into the Secrets window

    private func makeSecretPalette(
        _ secrets: [SecretModel],
        onOpenSecrets: @escaping (Bool) -> Void
    ) -> InlineSearchController {
        let controller = InlineSearchController(
            store: makeStore(secrets),
            loc: loc,
            mode: .copySecrets,
            onPick: { _ in XCTFail("nothing to pick") },
            onCancel: {},
            onOpenSecrets: onOpenSecrets
        )
        _ = controller.view
        controller.viewDidAppear()
        return controller
    }

    func testEmptySecretPaletteOffersToAddOne() {
        var requests: [Bool] = []
        let palette = makeSecretPalette([]) { requests.append($0) }
        defer { palette.viewWillDisappear() }
        XCTAssertEqual(palette.emptyTitleForTesting, loc.s("secrets.search.empty.title"))
        let button = palette.emptyActionButtonForTesting
        XCTAssertFalse(button.isHidden)
        XCTAssertEqual(button.title, loc.s("secrets.search.empty.add"))
        XCTAssertTrue(palette.keyViewLoopSections.flatMap { $0 }.contains(button))
        button.performClick(nil)
        palette.expandSelected()
        XCTAssertEqual(requests, [true, true], "the button and Return do the same thing")
    }

    func testPaletteWithEverySecretTurnedOffOffersTheManager() {
        var requests: [Bool] = []
        let palette = makeSecretPalette([SecretModel(title: "Old login", enabled: false)]) { requests.append($0) }
        defer { palette.viewWillDisappear() }
        XCTAssertEqual(palette.emptyTitleForTesting, loc.s("secrets.search.disabled.title"))
        palette.emptyActionButtonForTesting.performClick(nil)
        XCTAssertEqual(requests, [false])
    }

    func testAnUnmatchedSearchOffersNothingExtra() {
        let palette = makeSecretPalette([SecretModel(title: "Work login")]) { _ in XCTFail("not offered") }
        defer { palette.viewWillDisappear() }
        change(palette.searchField, to: "zzzzqqqq", in: palette)
        XCTAssertEqual(palette.emptyTitleForTesting, loc.s("secrets.empty.noMatch.title"))
        XCTAssertTrue(palette.emptyActionButtonForTesting.isHidden)
        palette.expandSelected()
    }

    func testImportSummaryOffersToAddTheSecretsItSkipped() {
        let result = SnippetImporter.ImportResult(
            kind: .devTypePackage,
            groups: [],
            snippetCount: 0,
            imageCount: 0,
            sourcePath: "",
            notes: [.secretSnippetSkipped(3)],
            diagnostics: [],
            skippedOversized: 0
        )
        let summary = SnippetStore.ImportSummary(
            mode: .merge,
            groupsCreated: [],
            groupsUpdated: [],
            snippetsAdded: 0,
            snippetsUpdated: 0,
            snippetsUnchanged: 0,
            outcome: .saved
        )
        var buttons: [String] = []
        var adds = 0
        var tags = 0
        var choice = 0
        SnippetImportFlow.addSecretsOverride = { adds += 1 }
        SnippetImportFlow.tagImportedLibraryOverride = { _, _ in tags += 1 }
        DevTypeAlert.presenterOverride = { _, _, _, titles, _, handler in
            buttons = titles
            handler?(choice)
        }
        func report(tagging: Bool) {
            SnippetImportFlow.report(
                .success((result: result, summary: summary)),
                window: nil,
                loc: loc,
                completion: nil,
                tagSuggesterActive: tagging,
                eligibleForTagging: 2
            )
        }

        report(tagging: false)
        XCTAssertEqual(buttons, [loc.s("import.summary.addSecrets"), loc.s("common.notNow")])
        XCTAssertEqual(adds, 1)

        choice = 1
        report(tagging: true)
        XCTAssertEqual(
            buttons,
            [
                loc.s("import.summary.addSecrets"),
                loc.s("alert.import.tagOffer.confirm"),
                loc.s("common.notNow")
            ]
        )
        XCTAssertEqual(tags, 1)

        choice = 2
        report(tagging: true)
        XCTAssertEqual([adds, tags], [1, 1])
    }

    func testPaletteFindsTheSecretsCommands() {
        for (query, id) in [
            ("manage secrets", "nav.secrets"), ("vault", "nav.secrets"), ("credentials", "nav.secrets"),
            ("new secret", "nav.createSecret"), ("save password", "nav.createSecret")
        ] {
            let hits = CommandPaletteCatalog.matchCommands(query: query, loc: loc)
            XCTAssertEqual(hits.first?.command.id, id, query)
        }
        XCTAssertEqual(
            CommandPaletteCatalog.matchCommands(query: "password", loc: loc).first?.command.id,
            "tool.password",
            "the generator keeps its own word"
        )
    }
}
