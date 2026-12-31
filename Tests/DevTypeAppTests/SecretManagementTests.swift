import AppKit
import XCTest
import ExpanderEngine
@testable import DevTypeAppCore

@MainActor
final class SecretManagementTests: XCTestCase {
    private final class Values {
        var values: [UUID: String] = [:]
        var reads = 0
        var writes = 0
        var unavailable = false
        var failWrite = false
        var access: SnippetEditResourceAccess {
            .init(importImage: { _ in .failure(.unavailable) }, deleteImage: { _ in .failure(.unavailable) },
                  readSecret: { [self] id in
                      reads += 1
                      if unavailable { return .unavailable }
                      return values[id].map(SnippetEditSecretSnapshot.value) ?? .missing
                  }, storeSecret: { [self] value, id in
                      writes += 1
                      if failWrite { return .failure(.unavailable) }
                      values[id] = value
                      return .success(())
                  }, removeSecret: { [self] id in values.removeValue(forKey: id); return .success(()) },
                  protectSecretFromOrphanPurge: { _ in nil })
        }
    }

    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
    }

    /// A temporary `.devtype` package whose `secrets.syncvault` is unlocked in this session, for
    /// asserting that Lock Now also forgets cached sync-vault passphrases.
    private func unlockedSyncVaultPackage(defaults: UserDefaults) throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let pkg = LibraryPackage.packageURL(in: directory)
        try LibraryPackage.ensurePackageStructure(at: pkg)
        let secretStore = SecretStore(backing: InMemorySecretBackingStore())
        let snippetStore = SnippetStore(
            location: .init(fileURL: LibraryPackage.snippetsFileURL(in: pkg), expectsExistingLibrary: false),
            deviceDefaults: defaults,
            localSupportDirectory: directory,
            watcherFactory: { _ in nil },
            secretStore: secretStore
        )
        _ = try SecretSyncVault.enableSync(
            in: pkg,
            passphrase: "lock-now-sync-passphrase",
            snippetStore: snippetStore,
            secretStore: secretStore,
            iterations: SecretSyncVault.minimumIterations
        )
        XCTAssertTrue(SecretSyncVault.isUnlocked(for: pkg))
        return pkg
    }

    private func store(
        secrets: [SecretModel] = [],
        snippets: [SnippetModel] = [],
        secretStore: SecretStore = SecretStore(backing: InMemorySecretBackingStore())
    ) throws -> SnippetStore {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appendingPathComponent("library.json")
        try JSONEncoder().encode(SnippetDocument(groups: [SnippetGroup(name: "General", snippets: snippets)],
                                                secrets: secrets)).write(to: file)
        let suite = "SecretManagementTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock {
            defaults.removePersistentDomain(forName: suite)
            try FileManager.default.removeItem(at: directory)
        }
        return SnippetStore(location: .init(fileURL: file, expectsExistingLibrary: true),
                            deviceDefaults: defaults, localSupportDirectory: directory,
                            secretStore: secretStore)
    }

    private func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }

    private func waitForSave(_ editor: SecretEditorController, timeout: TimeInterval = 5) {
        let deadline = Date().addingTimeInterval(timeout)
        while editor.isSaving && Date() < deadline {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.005))
        }
        XCTAssertFalse(editor.isSaving, "Secret editor save did not complete within \(timeout)s")
    }

    func testEditorCreatesSecretWithoutTriggerOrSnippetAndNeverPrefillsValue() throws {
        let store = try store()
        let values = Values()
        var dismissed = false
        let editor = SecretEditorController(existing: nil, store: store, resources: values.access) { dismissed = true }
        let fields = descendants(editor.view).compactMap { $0 as? NSTextField }.filter(\.isEditable)
        XCTAssertEqual(fields.count, 3, "Only name, secure value and tags are authored")
        XCTAssertTrue(fields.contains { $0 is NSSecureTextField })
        XCTAssertTrue(descendants(editor.view).compactMap { $0 as? NSButton }
            .contains { $0.title == LocalizationManager.shared.s("secrets.save") })
        XCTAssertEqual(values.reads, 0)
        editor.nameField.stringValue = "Synthetic login"
        editor.valueField.stringValue = "synthetic-{{verbatim}}"
        editor.saveTapped()
        waitForSave(editor)
        XCTAssertTrue(dismissed)
        let secret = try XCTUnwrap(store.loadSecrets().first)
        XCTAssertEqual(values.values[secret.id], "synthetic-{{verbatim}}")
        XCTAssertEqual(secret.displayTitle, "Synthetic login")
        XCTAssertTrue(store.loadSnippetGroups().flatMap(\.snippets).isEmpty)
        XCTAssertEqual(editor.valueField.stringValue, "")
        let data = try Data(contentsOf: store.activeLocationURL)
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("synthetic-{{verbatim}}"))
    }

    func testEmptyNameEmptyValueAndOversizedNameCannotCreateASecret() throws {
        let store = try store()
        let values = Values()
        let editor = SecretEditorController(existing: nil, store: store, resources: values.access) { XCTFail("Invalid draft dismissed") }
        _ = editor.view
        editor.saveTapped()
        editor.nameField.stringValue = "Login"
        editor.saveTapped()
        editor.nameField.stringValue = String(repeating: "x", count: 257)
        editor.valueField.stringValue = "synthetic"
        editor.saveTapped()
        XCTAssertTrue(store.loadSecrets().isEmpty)
        XCTAssertEqual(values.writes, 0)
    }

    func testCancelDropsDraftWithoutWritingOrChangingSnippets() throws {
        let plain = SnippetModel(title: "Code", triggerKeyword: ";code", replacementText: "original")
        let store = try store(snippets: [plain])
        let before = try Data(contentsOf: store.activeLocationURL)
        let values = Values()
        var dismissed = false
        let editor = SecretEditorController(existing: nil, store: store, resources: values.access) { dismissed = true }
        _ = editor.view
        editor.valueField.stringValue = "discard synthetic"
        editor.cancelTapped()
        XCTAssertTrue(dismissed)
        XCTAssertEqual(editor.valueField.stringValue, "")
        XCTAssertEqual(values.writes, 0)
        XCTAssertEqual(try Data(contentsOf: store.activeLocationURL), before)
    }

    func testMetadataEditKeepsStoredValueAndAppScope() throws {
        let secret = SecretModel(title: "Old", includeApps: ["com.allowed"], excludeApps: ["com.blocked"])
        let store = try store(secrets: [secret])
        let values = Values()
        values.values[secret.id] = "synthetic"
        var dismissed = false
        let editor = SecretEditorController(existing: secret, store: store, resources: values.access) { dismissed = true }
        _ = editor.view
        XCTAssertEqual(editor.valueField.stringValue, "")
        XCTAssertEqual(values.reads, 0)
        editor.nameField.stringValue = "Renamed"
        editor.saveTapped()
        waitForSave(editor)
        XCTAssertTrue(dismissed)
        XCTAssertEqual(values.writes, 0)
        XCTAssertEqual(values.values[secret.id], "synthetic")
        let updated = try XCTUnwrap(store.loadSecrets().first)
        XCTAssertEqual(updated.id, secret.id)
        XCTAssertEqual(updated.title, "Renamed")
        XCTAssertEqual(updated.includeApps, secret.includeApps)
        XCTAssertEqual(updated.excludeApps, secret.excludeApps)
    }

    func testFailedPersistenceRollsBackReplacementAndPreservesNewerMetadata() throws {
        let secret = SecretModel(title: "Old")
        let store = try store(secrets: [secret])
        let values = Values()
        values.values[secret.id] = "original synthetic"
        let editor = SecretEditorController(existing: secret, store: store, resources: values.access) { XCTFail("Stale draft dismissed") }
        _ = editor.view
        editor.valueField.stringValue = "replacement synthetic"
        var newer = secret
        newer.title = "Concurrent rename"
        _ = store.mutateGroups { SecretLibraryEdit.applying(newer, replacing: secret, to: &$0) }
        editor.saveTapped()
        waitForSave(editor)
        XCTAssertEqual(values.values[secret.id], "original synthetic")
        XCTAssertEqual(store.loadSecrets(), [newer])
    }

    func testUnavailableFallbackAndFailedValueWriteLeaveMetadataUntouched() throws {
        let secret = SecretModel(title: "Login")
        for unavailable in [true, false] {
            let store = try store(secrets: [secret])
            let before = try Data(contentsOf: store.activeLocationURL)
            let values = Values()
            values.values[secret.id] = "original synthetic"
            values.unavailable = unavailable
            values.failWrite = !unavailable
            let editor = SecretEditorController(existing: secret, store: store, resources: values.access) { XCTFail("Failed save dismissed") }
            _ = editor.view
            editor.valueField.stringValue = "replacement synthetic"
            editor.saveTapped()
            waitForSave(editor)
            XCTAssertEqual(values.values[secret.id], "original synthetic")
            XCTAssertEqual(try Data(contentsOf: store.activeLocationURL), before)
            XCTAssertFalse(descendants(editor.view).compactMap { $0 as? NSTextField }
                .filter { !$0.isEditable }.allSatisfy { $0.stringValue.isEmpty })
        }
    }

    func testManagerListsOnlySecretsAndOffersMouseCopyAndExistingRepairRoute() throws {
        let secret = SecretModel(title: "Synthetic login")
        let store = try store(secrets: [secret], snippets: [SnippetModel(title: "Code", triggerKeyword: ";code", replacementText: "code")])
        var copied: SecretModel?
        var repairs = 0
        let manager = SecretManagerViewController(store: store, onCopy: { copied = $0 }, onRepair: { repairs += 1 })
        let views = descendants(manager.view)
        let table = try XCTUnwrap(views.compactMap { $0 as? NSTableView }.first)
        XCTAssertEqual(table.numberOfRows, 1)
        let buttons = views.compactMap { $0 as? NSButton }
        let copy = try XCTUnwrap(buttons.first { $0.title == LocalizationManager.shared.s("menu.copySecret") })
        XCTAssertFalse(copy.isEnabled)
        table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        XCTAssertTrue(copy.isEnabled)
        copy.performClick(nil)
        XCTAssertEqual(copied, secret)
        try XCTUnwrap(buttons.first { $0.title == LocalizationManager.shared.s("secrets.repair") }).performClick(nil)
        XCTAssertEqual(repairs, 1)
        let search = try XCTUnwrap(views.compactMap { $0 as? NSSearchField }.first)
        search.stringValue = "Code"
        search.sendAction(search.action, to: search.target)
        XCTAssertEqual(table.numberOfRows, 0)
    }

    func testFilteringCannotRetargetAnExistingSelectionToAnotherSecret() throws {
        let first = SecretModel(title: "Alpha")
        let second = SecretModel(title: "Beta")
        let store = try store(secrets: [first, second])
        var copied: [UUID] = []
        let manager = SecretManagerViewController(store: store, onCopy: { copied.append($0.id) }, onRepair: {})
        let views = descendants(manager.view)
        let table = try XCTUnwrap(views.compactMap { $0 as? NSTableView }.first)
        let search = try XCTUnwrap(views.compactMap { $0 as? NSSearchField }.first)
        let copy = try XCTUnwrap(views.compactMap { $0 as? NSButton }.first { $0.title == LocalizationManager.shared.s("menu.copySecret") })
        table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        search.stringValue = "Beta"
        search.sendAction(search.action, to: search.target)
        XCTAssertEqual(table.numberOfRows, 1)
        XCTAssertEqual(table.selectedRow, -1, "Filtering out Alpha must not select Beta in the same row")
        XCTAssertFalse(copy.isEnabled)
        copy.performClick(nil)
        XCTAssertTrue(copied.isEmpty)
    }

    func testDeletingSecretMetadataPreservesSnippetAndRefusesStaleDeletion() {
        let secret = SecretModel(title: "Login")
        let plain = SnippetModel(title: "Code", triggerKeyword: ";code", replacementText: "code")
        let original = [SnippetGroup(name: "General", snippets: [plain])]
        var groups = SnippetDocument(groups: original, secrets: [secret]).transactionGroups
        var stale = secret
        stale.title = "Old title"
        XCTAssertFalse(SecretLibraryEdit.applying(nil, replacing: stale, to: &groups))
        XCTAssertTrue(SecretLibraryEdit.applying(nil, replacing: secret, to: &groups))
        XCTAssertEqual(groups, original)
    }

    func testSnippetCreationWithOnlySecretsUsesAnOrdinaryGroupAndPreservesSecrets() throws {
        let secret = SecretModel(title: "Login")
        let groups = SnippetDocument(groups: [], secrets: [secret]).transactionGroups
        let plain = SnippetModel(title: "Code", triggerKeyword: ";code", replacementText: "code")
        let after = try XCTUnwrap(SnippetLibraryEdit.applying(snippet: plain, existingID: nil,
            chosenGroupID: nil, fallbackGroupID: groups.first?.id, to: groups))
        let document = SnippetDocument(groups: after)
        XCTAssertEqual(document.groups.first?.name, SnippetDocument.defaultGroupName)
        XCTAssertEqual(document.groups.flatMap(\.snippets), [plain])
        XCTAssertEqual(document.secrets, [secret])
        XCTAssertNoThrow(try JSONEncoder().encode(document))
    }

    // MARK: - Reveal toggle

    /// Revealing swaps the concealed field for its plain twin rather than adding one, so the
    /// editor still authors exactly three fields and nothing walking the view tree finds a
    /// second copy of the value.
    func testRevealingSwapsTheFieldInPlaceAndLeavesNoSecondCopy() throws {
        let store = try store()
        let editor = SecretEditorController(existing: nil, store: store, resources: Values().access, onDismiss: {})
        _ = editor.view
        editor.valueField.stringValue = "synthetic-reveal"

        let reveal = try XCTUnwrap(descendants(editor.view).compactMap { $0 as? NSButton }
            .first { $0.title == LocalizationManager.shared.s("secrets.value.show") })
        reveal.performClick(nil)

        XCTAssertEqual(editor.revealedField.stringValue, "synthetic-reveal", "the typed value must survive the swap")
        XCTAssertEqual(editor.valueField.stringValue, "", "the concealed twin must not keep a copy")
        XCTAssertEqual(editor.secretValue, "synthetic-reveal")

        let editable = descendants(editor.view).compactMap { $0 as? NSTextField }.filter(\.isEditable)
        XCTAssertEqual(editable.count, 3, "revealing must not add a fourth authored field")
        XCTAssertFalse(editable.contains { $0 is NSSecureTextField }, "the concealed twin must leave the tree")
        XCTAssertTrue(descendants(editor.view).compactMap { $0 as? NSButton }
            .contains { $0.title == LocalizationManager.shared.s("secrets.value.hide") })

        reveal.performClick(nil)
        XCTAssertEqual(editor.valueField.stringValue, "synthetic-reveal", "hiding must carry it back")
        XCTAssertEqual(editor.revealedField.stringValue, "", "the plain twin must not keep a copy")
        let afterHide = descendants(editor.view).compactMap { $0 as? NSTextField }.filter(\.isEditable)
        XCTAssertEqual(afterHide.count, 3)
        XCTAssertTrue(afterHide.contains { $0 is NSSecureTextField })
    }

    /// A value typed while revealed must still be the value that is stored.
    func testASecretAuthoredWhileRevealedSavesAndClearsBothTwins() throws {
        let store = try store()
        let values = Values()
        var dismissed = false
        let editor = SecretEditorController(existing: nil, store: store, resources: values.access) { dismissed = true }
        _ = editor.view
        let reveal = try XCTUnwrap(descendants(editor.view).compactMap { $0 as? NSButton }
            .first { $0.title == LocalizationManager.shared.s("secrets.value.show") })
        reveal.performClick(nil)
        editor.nameField.stringValue = "Revealed login"
        editor.revealedField.stringValue = "synthetic-revealed-value"
        editor.saveTapped()
        waitForSave(editor)

        XCTAssertTrue(dismissed)
        let secret = try XCTUnwrap(store.loadSecrets().first)
        XCTAssertEqual(values.values[secret.id], "synthetic-revealed-value")
        XCTAssertEqual(editor.valueField.stringValue, "")
        XCTAssertEqual(editor.revealedField.stringValue, "", "a dismissed editor must keep no value anywhere")
        let data = try Data(contentsOf: store.activeLocationURL)
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("synthetic-revealed-value"))
    }

    /// Cancelling while revealed must not leave the value behind either.
    func testCancellingWhileRevealedClearsBothTwins() throws {
        let store = try store()
        let editor = SecretEditorController(existing: nil, store: store, resources: Values().access, onDismiss: {})
        _ = editor.view
        try XCTUnwrap(descendants(editor.view).compactMap { $0 as? NSButton }
            .first { $0.title == LocalizationManager.shared.s("secrets.value.show") }).performClick(nil)
        editor.revealedField.stringValue = "synthetic-abandoned"
        editor.cancelTapped()
        XCTAssertEqual(editor.revealedField.stringValue, "")
        XCTAssertEqual(editor.valueField.stringValue, "")
    }

    // MARK: - Revealing a stored value

    /// The editor never prefills, so Show on an already-stored secret used to flip the caption
    /// and the icon over a blank field while the notice claimed the value was on screen. It must
    /// fetch the stored value and put it there.
    func testShowingAStoredSecretAuthenticatesAndRevealsTheStoredValue() throws {
        let secret = SecretModel(title: "Work login")
        var gatedReads: [UUID] = []
        let editor = SecretEditorController(
            existing: secret, store: try store(secrets: [secret]), resources: Values().access,
            revealStoredValue: { snippet, completion in
                XCTAssertTrue(snippet.isSecret, "the reveal must take the gated secret path")
                gatedReads.append(snippet.id)
                completion(.success(.secret("synthetic-stored-value")))
            }, onDismiss: {})
        _ = editor.view
        XCTAssertEqual(editor.valueField.stringValue, "", "opening one must still never prefill")

        try revealButton(editor).performClick(nil)

        XCTAssertEqual(gatedReads, [secret.id], "exactly one gated read, for this secret")
        XCTAssertEqual(editor.revealedField.stringValue, "synthetic-stored-value")
        XCTAssertEqual(editor.secretValue, "synthetic-stored-value")
        XCTAssertTrue(descendants(editor.view).compactMap { $0 as? NSButton }
            .contains { $0.title == LocalizationManager.shared.s("secrets.value.hide") },
                      "the button must now offer Hide")
    }

    func testShowingADisabledStoredSecretUsesDefaultResolverAndRevealsAfterAuthentication() throws {
        final class StubAuth: BiometricAuthenticating {
            var evaluateCount = 0
            func availability() -> BiometricGate.Availability { .biometry("Touch ID") }
            func evaluate(reason: String, completion: @escaping (BiometricGate.Outcome) -> Void) {
                evaluateCount += 1
                completion(.authorized)
            }
            func invalidate() {}
        }

        let secret = SecretModel(title: "Disabled login", enabled: false)
        let secretStore = SecretStore(
            backing: InMemorySecretBackingStore(seed: [secret.id.uuidString: "synthetic-disabled-value"])
        )
        let library = try store(secrets: [secret], secretStore: secretStore)
        let suite = "SecretManagementTests.DisabledReveal.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }

        let auth = StubAuth()
        let editor = SecretEditorController(
            existing: secret,
            store: library,
            resources: Values().access,
            biometricGate: BiometricGate(authenticator: auth),
            defaults: defaults,
            announce: { _, _ in },
            onDismiss: {}
        )
        _ = editor.view

        try revealButton(editor).performClick(nil)

        XCTAssertEqual(auth.evaluateCount, 1, "disabled editor reveal must still require biometric authentication")
        XCTAssertEqual(editor.revealedField.stringValue, "synthetic-disabled-value")
        XCTAssertEqual(editor.secretValue, "synthetic-disabled-value")
        XCTAssertEqual(try errorText(editor), "")

        var renamed = secret
        renamed.title = "Renamed externally"
        XCTAssertTrue(library.saveGroups(SnippetDocument(groups: [], secrets: [renamed]).transactionGroups).didSave)

        let staleAuth = StubAuth()
        let staleEditor = SecretEditorController(
            existing: secret,
            store: library,
            resources: Values().access,
            biometricGate: BiometricGate(authenticator: staleAuth),
            defaults: defaults,
            announce: { _, _ in },
            onDismiss: {}
        )
        _ = staleEditor.view

        try revealButton(staleEditor).performClick(nil)

        XCTAssertEqual(staleAuth.evaluateCount, 0, "stale disabled secret must fail before prompting")
        XCTAssertEqual(staleEditor.secretValue, "")
        XCTAssertEqual(try errorText(staleEditor), LocalizationManager.shared.s("manager.action.stale.message"))
    }

    /// A dismissed prompt is not an empty secret. Nothing may reach the screen, and nothing may
    /// be said back to the user about a decision they just made themselves.
    func testACancelledPromptLeavesTheValueConcealedAndSaysNothing() throws {
        let secret = SecretModel(title: "Work login")
        let editor = SecretEditorController(
            existing: secret, store: try store(secrets: [secret]), resources: Values().access,
            revealStoredValue: { _, completion in completion(.failure(.authenticationCancelled)) },
            onDismiss: {})
        _ = editor.view

        try revealButton(editor).performClick(nil)

        XCTAssertEqual(editor.revealedField.stringValue, "", "no value may reach the screen")
        XCTAssertEqual(editor.secretValue, "")
        XCTAssertTrue(descendants(editor.view).compactMap { $0 as? NSTextField }
            .filter(\.isEditable).contains { $0 is NSSecureTextField },
                      "the concealed twin must still be the installed one")
        XCTAssertEqual(try errorText(editor), "", "the user's own cancellation is not an error")
        XCTAssertNoThrow(try revealButton(editor), "the button must still offer Show")
    }

    /// A locked keychain has not lost the value. Reporting it as a missing secret would send the
    /// user to re-enter something they still have, so each failure keeps the copy flow's wording.
    func testAFailedReadIsReportedAndKeepsTheValueConcealed() throws {
        let secret = SecretModel(title: "Work login")
        let cases: [(SecretMenuFlow.ResolveFailure, String)] = [
            (.keychainLocked, LocalizationManager.shared.s("secret.keychainLocked.message")),
            (.secretUnavailable, LocalizationManager.shared.s("secret.missing.message", "Work login")),
            (.selectionChanged, LocalizationManager.shared.s("manager.action.stale.message")),
            (.authenticationFailed("Biometry is locked out."), "Biometry is locked out.")
        ]
        for (failure, expected) in cases {
            let editor = SecretEditorController(
                existing: secret, store: try store(secrets: [secret]), resources: Values().access,
                revealStoredValue: { _, completion in completion(.failure(failure)) }, onDismiss: {})
            _ = editor.view

            try revealButton(editor).performClick(nil)

            XCTAssertEqual(try errorText(editor), expected, "\(failure) must explain itself")
            XCTAssertEqual(editor.secretValue, "", "\(failure) must not put a value on screen")
            XCTAssertTrue(descendants(editor.view).compactMap { $0 as? NSTextField }
                .filter(\.isEditable).contains { $0 is NSSecureTextField },
                          "\(failure) must leave the concealed twin installed")
        }
    }

    /// Showing what the user just typed is not a read of stored material, and neither is a second
    /// look at a value already fetched — neither may raise a prompt.
    func testRevealingDoesNotAskAgainForATypedOrAlreadyFetchedValue() throws {
        let secret = SecretModel(title: "Work login")
        var reads = 0
        let typed = SecretEditorController(
            existing: secret, store: try store(secrets: [secret]), resources: Values().access,
            revealStoredValue: { _, _ in reads += 1 }, onDismiss: {})
        _ = typed.view
        typed.valueField.stringValue = "typed-replacement"

        try revealButton(typed).performClick(nil)

        XCTAssertEqual(reads, 0, "a typed replacement is already on screen; nothing to fetch")
        XCTAssertEqual(typed.revealedField.stringValue, "typed-replacement")

        let fetched = SecretEditorController(
            existing: secret, store: try store(secrets: [secret]), resources: Values().access,
            revealStoredValue: { _, completion in reads += 1; completion(.success(.secret("synthetic-stored-value"))) },
            onDismiss: {})
        _ = fetched.view
        try revealButton(fetched).performClick(nil)
        try XCTUnwrap(descendants(fetched.view).compactMap { $0 as? NSButton }
            .first { $0.title == LocalizationManager.shared.s("secrets.value.hide") }).performClick(nil)
        try revealButton(fetched).performClick(nil)

        XCTAssertEqual(reads, 1, "the stored value is fetched once, not once per toggle")
        XCTAssertEqual(fetched.revealedField.stringValue, "synthetic-stored-value")
    }

    /// The Show button, by the title the user reads.
    private func revealButton(_ editor: SecretEditorController) throws -> NSButton {
        try XCTUnwrap(descendants(editor.view).compactMap { $0 as? NSButton }
            .first { $0.title == LocalizationManager.shared.s("secrets.value.show") })
    }

    /// The editor's error line: the non-editable label drawn in the error colour.
    private func errorText(_ editor: SecretEditorController) throws -> String {
        try XCTUnwrap(descendants(editor.view).compactMap { $0 as? NSTextField }
            .first { !$0.isEditable && $0.textColor == .systemRed }).stringValue
    }

    // MARK: - Manager empty states and keyboard

    /// An empty library invites adding one; a search that matched nothing must not, because the
    /// user asked a different question.
    func testEmptyLibraryOffersAddWhileAnUnmatchedSearchDoesNot() throws {
        // The CTA lives inside the empty-state container, which is itself hidden when there are
        // rows — so "can the user see it" has to walk the ancestors, not read one flag.
        func ctaIsVisible(_ controller: NSViewController) throws -> Bool {
            let cta = try XCTUnwrap(descendants(controller.view).compactMap { $0 as? NSButton }
                .first { $0.identifier?.rawValue == "secrets.empty.cta" })
            return !sequence(first: cta as NSView, next: \.superview).contains { $0.isHidden }
        }

        let empty = SecretManagerViewController(store: try store(), onCopy: { _ in }, onRepair: {})
        _ = empty.view
        XCTAssertTrue(try ctaIsVisible(empty), "an empty library must offer the way to fill it")

        let populated = SecretManagerViewController(
            store: try store(secrets: [SecretModel(title: "Bank login")]), onCopy: { _ in }, onRepair: {})
        _ = populated.view
        XCTAssertFalse(try ctaIsVisible(populated), "a populated list has nothing to prompt")

        let search = try XCTUnwrap(descendants(populated.view).compactMap { $0 as? NSSearchField }.first)
        search.stringValue = "nothing-matches-this"
        search.sendAction(search.action, to: search.target)
        let table = try XCTUnwrap(descendants(populated.view).compactMap { $0 as? NSTableView }.first)
        XCTAssertEqual(table.numberOfRows, 0)
        XCTAssertFalse(try ctaIsVisible(populated),
                       "a search that matched nothing must not answer with \"add one\"")
    }

    /// Return copies and Delete removes, but only from the list: bound as button key equivalents
    /// they would fire while the user was typing in the search field.
    func testTheListAnswersReturnAndDeleteWithoutTouchingTheSearchField() throws {
        let secret = SecretModel(title: "Bank login")
        let store = try store(secrets: [secret])
        var copied: [UUID] = []
        let manager = SecretManagerViewController(store: store, onCopy: { copied.append($0.id) }, onRepair: {})
        _ = manager.view
        let table = try XCTUnwrap(descendants(manager.view).compactMap { $0 as? NSTableView }.first)
        table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)

        table.keyDown(with: try key(36))
        XCTAssertEqual(copied, [secret.id], "Return on the list must copy the selection")

        // The search field is an ordinary responder: the key equivalents must not be global.
        let search = try XCTUnwrap(descendants(manager.view).compactMap { $0 as? NSSearchField }.first)
        XCTAssertFalse(descendants(manager.view).compactMap { $0 as? NSButton }
            .contains { $0.keyEquivalent == "\u{7f}" || $0.keyEquivalent == "\u{8}" },
            "a delete key equivalent would fire while typing in \(search.className)")
    }

    private func key(_ code: UInt16) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                                       timestamp: 0, windowNumber: 0, context: nil,
                                       characters: "\r", charactersIgnoringModifiers: "\r",
                                       isARepeat: false, keyCode: code))
    }

    /// The shared empty state caps its subtitle at two lines and 280pt. A string that needs
    /// three is silently truncated, which would hide guidance in whichever language ran long —
    /// so every shipped table is measured, not just English.
    func testEveryLanguageEmptyStateSubtitleFitsTheSharedTwoLineCap() throws {
        let font = DevTypeTheme.font(.caption2)
        for language in AppLanguage.concreteCases {
            let table = LocalizationManager.stringTable(for: language)
            for key in ["secrets.empty.subtitle", "secrets.empty.noMatch.subtitle"] {
                let text = try XCTUnwrap(table[key])
                let bounding = (text as NSString).boundingRect(
                    with: NSSize(width: 280, height: CGFloat.greatestFiniteMagnitude),
                    options: [.usesLineFragmentOrigin, .usesFontLeading],
                    attributes: [.font: font]
                )
                let lines = Int((bounding.height / font.boundingRectForFont.height).rounded(.up))
                XCTAssertLessThanOrEqual(
                    lines, 2,
                    "\(language.rawValue) \(key) needs \(lines) lines at 280pt and would truncate"
                )
            }
        }
    }

    func testSecretViewsFitTheirWindows() throws {
        try XCTSkipUnless(CGSessionCopyCurrentDictionary() != nil && !NSScreen.screens.isEmpty, "No WindowServer")
        let secret = SecretModel(title: "Synthetic work login", tags: ["work"])
        let store = try store(secrets: [secret])
        let editor = SecretEditorController(existing: secret, store: store, resources: Values().access, onDismiss: {})
        let manager = SecretManagerViewController(store: store, onCopy: { _ in }, onRepair: {})

        // The empty state adds a call-to-action button, and revealing adds the Hide button and a
        // notice line: both are states the populated editor and list never render, so both are
        // laid out here rather than assumed to fit.
        let emptyManager = SecretManagerViewController(store: try self.store(), onCopy: { _ in }, onRepair: {})
        let revealedEditor = SecretEditorController(existing: nil, store: store,
                                                    resources: Values().access, onDismiss: {})
        _ = revealedEditor.view
        try XCTUnwrap(descendants(revealedEditor.view).compactMap { $0 as? NSButton }
            .first { $0.title == LocalizationManager.shared.s("secrets.value.show") }).performClick(nil)

        for (name, controller, size) in [("editor", editor as NSViewController, NSSize(width: 480, height: 410)),
                                          ("editor-revealed", revealedEditor as NSViewController, NSSize(width: 480, height: 410)),
                                          ("manager", manager as NSViewController, NSSize(width: 620, height: 470)),
                                          ("manager-empty", emptyManager as NSViewController, NSSize(width: 620, height: 470))] {
            let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled], backing: .buffered, defer: false)
            window.contentViewController = controller
            window.setContentSize(size)
            window.makeKeyAndOrderFront(nil)
            defer { window.orderOut(nil) }
            controller.view.layoutSubtreeIfNeeded()
            for button in descendants(controller.view).compactMap({ $0 as? NSButton }) where !button.isHidden {
                let frame = button.convert(button.bounds, to: controller.view)
                XCTAssertTrue(controller.view.bounds.contains(frame), "\(name): \(button.title) must remain visible")
            }
            if let directory = ProcessInfo.processInfo.environment["DEVTYPE_SECRET_UI_SNAPSHOT_DIR"] {
                let view = controller.view
                let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
                view.cacheDisplay(in: view.bounds, to: bitmap)
                let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                try data.write(to: URL(fileURLWithPath: directory).appendingPathComponent("secret-\(name).png"))
            }
        }
    }

    // MARK: - Biometric lock status & clipboard feedback

    func testSecretManagerDisplaysLockStatusBadgeCountdownAndResetsOnInvalidate() throws {
        let suite = "SecretManagementTests.biometric.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let stub = StubBiometricAuthenticator(availability: .biometry("Touch ID"), outcomes: [.authorized])
        var now = Date(timeIntervalSince1970: 1_800_000_000)
        let gate = BiometricGate(authenticator: stub, clock: { now }, defaults: defaults)
        let manager = SecretManagerViewController(
            store: try store(),
            biometricGate: gate,
            secretClipboard: SecretClipboard(),
            clock: { now },
            onCopy: { _ in },
            onRepair: {}
        )
        _ = manager.view
        XCTAssertEqual(
            manager.lockStatusTextForTesting,
            LocalizationManager.shared.s("secrets.lockStatus.required", "Touch ID")
        )
        XCTAssertFalse(manager.isCountdownTimerActiveForTesting)

        manager.viewDidAppear()
        gate.authorize(reason: "reveal") { _ in }
        XCTAssertEqual(
            manager.lockStatusTextForTesting,
            LocalizationManager.shared.s("secrets.lockStatus.unlocked", "30")
        )
        XCTAssertTrue(manager.isCountdownTimerActiveForTesting)

        now = now.addingTimeInterval(6)
        manager.refreshLockStatus()
        XCTAssertEqual(
            manager.lockStatusTextForTesting,
            LocalizationManager.shared.s("secrets.lockStatus.unlocked", "24")
        )

        manager.viewWillDisappear()
        XCTAssertFalse(manager.isCountdownTimerActiveForTesting)

        manager.viewDidAppear()
        XCTAssertTrue(manager.isCountdownTimerActiveForTesting)

        gate.invalidate()
        XCTAssertEqual(
            manager.lockStatusTextForTesting,
            LocalizationManager.shared.s("secrets.lockStatus.required", "Touch ID")
        )
        XCTAssertFalse(manager.isCountdownTimerActiveForTesting)
    }

    func testSecretManagerShowsConditionalClearClipboardButtonAndClearsOnClick() throws {
        let board = NSPasteboard(name: NSPasteboard.Name("devtype.tests.manager.clipboard.\(UUID())"))
        defer { board.releaseGlobally() }
        let clipboard = SecretClipboard()
        var clearClicks = 0
        let manager = SecretManagerViewController(
            store: try store(),
            biometricGate: BiometricGate(authenticator: StubBiometricAuthenticator()),
            secretClipboard: clipboard,
            onCopy: { _ in },
            onRepair: {},
            onClearClipboard: {
                clearClicks += 1
                _ = clipboard.clearIfStillOurs(pasteboard: board)
            }
        )
        _ = manager.view
        XCTAssertFalse(manager.isClearClipboardButtonVisibleForTesting)

        XCTAssertTrue(clipboard.copyResult(
            "synthetic-secret",
            pasteboard: board,
            broker: nil,
            schedule: { _, _ in }
        ).didCopy)
        XCTAssertTrue(manager.isClearClipboardButtonVisibleForTesting)

        let clearButton = try XCTUnwrap(descendants(manager.view).compactMap { $0 as? NSButton }
            .first { $0.identifier?.rawValue == "secrets.clearClipboard" })
        clearButton.performClick(nil)

        XCTAssertEqual(clearClicks, 1)
        XCTAssertFalse(clipboard.hasOutstandingSecret)
        XCTAssertFalse(manager.isClearClipboardButtonVisibleForTesting)
    }

    func testEditorShowsAuthenticatingProgressAndRestoresButtonOnCancelAndSuccess() throws {
        let secret = SecretModel(title: "Work login")
        var pendingCompletion: ((Result<SecretMenuFlow.CopyPayload, SecretMenuFlow.ResolveFailure>) -> Void)?
        let editor = SecretEditorController(
            existing: secret,
            store: try store(secrets: [secret]),
            resources: Values().access,
            revealStoredValue: { _, completion in pendingCompletion = completion },
            announce: { _, _ in },
            onDismiss: {}
        )
        _ = editor.view

        try revealButton(editor).performClick(nil)
        let spinner = try XCTUnwrap(descendants(editor.view).compactMap { $0 as? NSProgressIndicator }.first)
        let authButton = try XCTUnwrap(descendants(editor.view).compactMap { $0 as? NSButton }
            .first { $0.title == LocalizationManager.shared.s("secrets.value.authenticating") })
        XCTAssertFalse(spinner.isHidden)
        XCTAssertFalse(authButton.isEnabled)

        pendingCompletion?(.failure(.authenticationCancelled))
        XCTAssertTrue(spinner.isHidden)
        XCTAssertTrue(authButton.isEnabled)
        XCTAssertEqual(authButton.title, LocalizationManager.shared.s("secrets.value.show"))

        try revealButton(editor).performClick(nil)
        XCTAssertFalse(spinner.isHidden)
        pendingCompletion?(.success(.secret("synthetic-secret")))
        XCTAssertTrue(spinner.isHidden)
        XCTAssertTrue(authButton.isEnabled)
        XCTAssertEqual(authButton.title, LocalizationManager.shared.s("secrets.value.hide"))
    }

    func testEditorKeepsUnchangedHintAndRevealNoticeMutuallyExclusive() throws {
        let secret = SecretModel(title: "Work login")
        let editor = SecretEditorController(
            existing: secret,
            store: try store(secrets: [secret]),
            resources: Values().access,
            revealStoredValue: { _, completion in completion(.success(.secret("synthetic-stored"))) },
            announce: { _, _ in },
            onDismiss: {}
        )
        _ = editor.view

        let labels = descendants(editor.view).compactMap { $0 as? NSTextField }.filter { !$0.isEditable }
        let unchangedHint = try XCTUnwrap(labels.first { $0.stringValue == LocalizationManager.shared.s("secrets.value.keep") })
        let revealNotice = try XCTUnwrap(labels.first { $0.stringValue == LocalizationManager.shared.s("secrets.value.revealed") })

        XCTAssertFalse(unchangedHint.isHidden)
        XCTAssertTrue(revealNotice.isHidden)

        try revealButton(editor).performClick(nil)
        XCTAssertTrue(unchangedHint.isHidden, "unchangedHint must hide once revealed")
        XCTAssertFalse(revealNotice.isHidden)

        let hideButton = try XCTUnwrap(descendants(editor.view).compactMap { $0 as? NSButton }
            .first { $0.title == LocalizationManager.shared.s("secrets.value.hide") })
        hideButton.performClick(nil)
        XCTAssertTrue(unchangedHint.isHidden, "unchangedHint must remain hidden after stored value was loaded")
        XCTAssertTrue(revealNotice.isHidden)
    }

    func testEditorAnnouncesErrorsAtHighPriorityAndRevealTransitionsAtMediumPriority() throws {
        let secret = SecretModel(title: "Work login")
        var announcements: [(String, NSAccessibilityPriorityLevel)] = []
        let editor = SecretEditorController(
            existing: secret,
            store: try store(secrets: [secret]),
            resources: Values().access,
            revealStoredValue: { _, completion in completion(.failure(.keychainLocked)) },
            announce: { announcements.append(($0, $1)) },
            onDismiss: {}
        )
        _ = editor.view

        try revealButton(editor).performClick(nil)
        XCTAssertEqual(announcements.last?.0, LocalizationManager.shared.s("secret.keychainLocked.message"))
        XCTAssertEqual(announcements.last?.1, .high)

        editor.nameField.stringValue = ""
        editor.saveTapped()
        XCTAssertEqual(announcements.last?.0, LocalizationManager.shared.s("secrets.name.required"))
        XCTAssertEqual(announcements.last?.1, .high)

        editor.valueField.stringValue = "typed-secret"
        try revealButton(editor).performClick(nil)
        XCTAssertEqual(announcements.last?.0, LocalizationManager.shared.s("secrets.value.revealed"))
        XCTAssertEqual(announcements.last?.1, .medium)

        let hideButton = try XCTUnwrap(descendants(editor.view).compactMap { $0 as? NSButton }
            .first { $0.title == LocalizationManager.shared.s("secrets.value.hide") })
        hideButton.performClick(nil)
        XCTAssertEqual(announcements.last?.0, LocalizationManager.shared.s("secrets.value.concealed"))
        XCTAssertEqual(announcements.last?.1, .medium)
    }

    func testEditorConcealsRevealedValueWhenAppResignsActive() throws {
        let center = NotificationCenter()
        var announcements: [(String, NSAccessibilityPriorityLevel)] = []
        let editor = SecretEditorController(
            existing: nil,
            store: try store(),
            resources: Values().access,
            announce: { announcements.append(($0, $1)) },
            notificationCenter: center,
            onDismiss: {}
        )
        _ = editor.view
        editor.valueField.stringValue = "synthetic-resign-secret"

        try revealButton(editor).performClick(nil)
        XCTAssertEqual(editor.revealedField.stringValue, "synthetic-resign-secret")

        center.post(name: NSApplication.didResignActiveNotification, object: nil)
        XCTAssertEqual(editor.valueField.stringValue, "synthetic-resign-secret")
        XCTAssertEqual(editor.revealedField.stringValue, "")
        let editable = descendants(editor.view).compactMap { $0 as? NSTextField }.filter(\.isEditable)
        XCTAssertEqual(editable.count, 3)
        XCTAssertTrue(editable.contains { $0 is NSSecureTextField })
        XCTAssertEqual(announcements.last?.0, LocalizationManager.shared.s("secrets.value.concealed"))
        XCTAssertEqual(announcements.last?.1, .medium)
    }

    func testAppDelegateSecretsMenuAndToastsReflectSecretClipboardLifecycle() {
        let board = NSPasteboard(name: NSPasteboard.Name("devtype.tests.appdelegate.clipboard.\(UUID())"))
        defer { board.releaseGlobally() }

        let delegate = AppDelegate()
        let clipboard = SecretClipboard()
        let submenu = NSMenu(title: "Secrets")
        delegate.secretClipboard = clipboard
        delegate.secretsSubmenu = submenu

        var toasts: [(String, String)] = []
        delegate.bindSecretClipboard { message, symbol in
            toasts.append((message, symbol))
        }
        defer {
            if let token = delegate.secretClipboardObserverToken {
                clipboard.removeObserver(token)
            }
        }

        delegate.rebuildSecretsMenu()
        let clearTitle = LocalizationManager.shared.s("secrets.clearClipboard")
        XCTAssertFalse(submenu.items.contains { $0.title == clearTitle })

        var fireAutoClear: (() -> Void)?
        XCTAssertTrue(clipboard.copyResult(
            "synthetic-secret",
            pasteboard: board,
            broker: nil,
            schedule: { action, _ in fireAutoClear = action }
        ).didCopy)
        XCTAssertTrue(submenu.items.contains { $0.title == clearTitle })

        // Auto-clear that removes our secret shows a toast and hides the menu item.
        fireAutoClear?()
        XCTAssertFalse(submenu.items.contains { $0.title == clearTitle })
        XCTAssertEqual(toasts.count, 1)
        XCTAssertEqual(toasts.first?.0, LocalizationManager.shared.s("secret.clipboard.autoCleared.toast"))

        // Auto-clear superseded by user must stay silent (no disruptive toast).
        var fireSuperseded: (() -> Void)?
        XCTAssertTrue(clipboard.copyResult(
            "synthetic-secret-2",
            pasteboard: board,
            broker: nil,
            schedule: { action, _ in fireSuperseded = action }
        ).didCopy)
        board.clearContents()
        board.setString("user-copy", forType: .string)
        fireSuperseded?()
        XCTAssertFalse(submenu.items.contains { $0.title == clearTitle })
        XCTAssertEqual(toasts.count, 1, "Auto-clear supersededByUser must not show a toast.")

        // Manual clear confirms via toast and hides the menu item.
        XCTAssertTrue(clipboard.copyResult(
            "synthetic-secret-3",
            pasteboard: board,
            broker: nil,
            schedule: { _, _ in }
        ).didCopy)
        XCTAssertTrue(submenu.items.contains { $0.title == clearTitle })
        delegate.clearSecretClipboard(pasteboard: board) { message, symbol in
            toasts.append((message, symbol))
        }
        XCTAssertFalse(submenu.items.contains { $0.title == clearTitle })
        XCTAssertEqual(toasts.count, 2)
        XCTAssertEqual(toasts.last?.0, LocalizationManager.shared.s("secret.clipboard.cleared.toast"))

        // Superseding an active secret via ClipboardCopyRouter clears the menu item immediately without an auto-clear toast.
        let router = ClipboardCopyRouter(pasteboardBroker: PasteboardBroker(), secretClipboard: clipboard)
        var fireSupersededByRouter: (() -> Void)?
        XCTAssertTrue(router.copy(
            .secret("synthetic-secret-4"),
            pasteboard: board,
            secretSchedule: { action, _ in fireSupersededByRouter = action }
        ).didCopy)
        XCTAssertTrue(submenu.items.contains { $0.title == clearTitle })

        XCTAssertEqual(router.copy(.userText("regular snippet"), pasteboard: board), .copiedUserContent)
        XCTAssertFalse(clipboard.hasOutstandingSecret)
        XCTAssertFalse(submenu.items.contains { $0.title == clearTitle })
        XCTAssertEqual(board.string(forType: .string), "regular snippet")
        XCTAssertNil(board.data(forType: PasteboardBroker.concealedType))
        XCTAssertEqual(toasts.count, 2, "Superseding a secret with user text must not flash an auto-clear toast.")

        fireSupersededByRouter?()
        XCTAssertEqual(board.string(forType: .string), "regular snippet")
        XCTAssertEqual(toasts.count, 2)
    }

    // MARK: - Guided vault setup banner & protection popover

    func testSetupBannerVisibilityAndEnableTouchIDCompletesMilestoneAndCollapses() throws {
        let suite = "SecretManagementTests.setupBanner.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(false, forKey: SecretPreferences.requireBiometryKey)

        let center = NotificationCenter()
        let checklistStore = OnboardingChecklistStore(defaults: defaults, notificationCenter: center)
        let stub = StubBiometricAuthenticator(availability: .biometry("Touch ID"), outcomes: [])
        let gate = BiometricGate(authenticator: stub, defaults: defaults)
        let secret = SecretModel(title: "GitHub Deploy Token")
        let store = try store(secrets: [secret])

        var biometrySyncCount = 0
        var preferencesNotifications = 0
        let token = center.addObserver(forName: .devTypePreferencesChanged, object: nil, queue: nil) { _ in
            preferencesNotifications += 1
        }
        defer { center.removeObserver(token) }

        let manager = SecretManagerViewController(
            store: store,
            checklistStore: checklistStore,
            biometricGate: gate,
            defaults: defaults,
            notificationCenter: center,
            secretClipboard: SecretClipboard(),
            highlightSetup: true,
            onCopy: { _ in },
            onRepair: {},
            onBiometryPreferenceChanged: { biometrySyncCount += 1 }
        )
        _ = manager.view

        XCTAssertFalse(
            checklistStore.isSecretVaultConfigured,
            "A saved secret with Touch ID off must not mark the vault milestone complete"
        )
        XCTAssertTrue(manager.isSetupBannerVisibleForTesting)
        XCTAssertFalse(manager.enableProtectionButtonForTesting.isHidden)
        XCTAssertTrue(manager.bannerAddSecretButtonForTesting.isHidden)
        XCTAssertEqual(
            manager.lockStatusButtonForTesting.nextKeyView,
            manager.vaultSyncDetailsButtonForTesting,
            "Tab order must visit vaultSyncBar controls after the lock status pill"
        )
        // The in-memory store reports key sharing unprovisioned, so the switch is hidden and left
        // out of the Tab loop with its stale link cleared; Tab goes from the sync details button
        // to the library sync button and then to the banner action.
        XCTAssertFalse(manager.isVaultSyncToggleEnabledForTesting)
        XCTAssertTrue(manager.vaultSyncSwitchForTesting.isHidden)
        XCTAssertNil(manager.vaultSyncSwitchForTesting.nextKeyView)
        XCTAssertEqual(
            manager.vaultSyncDetailsButtonForTesting.nextKeyView,
            manager.librarySyncButtonForTesting
        )
        XCTAssertEqual(
            manager.librarySyncButtonForTesting.nextKeyView,
            manager.enableProtectionButtonForTesting,
            "Visible banner action button must sit in the key view loop after vaultSyncBar"
        )

        manager.enableProtectionButtonForTesting.performClick(nil)

        XCTAssertTrue(
            SecretPreferences.requireBiometry(defaults: defaults, availability: .biometry("Touch ID"))
        )
        XCTAssertTrue(checklistStore.isSecretVaultConfigured)
        XCTAssertFalse(
            manager.isSetupBannerVisibleForTesting,
            "Completing both vault steps must automatically collapse the setup banner"
        )
        XCTAssertEqual(biometrySyncCount, 1)
        XCTAssertEqual(preferencesNotifications, 1)
        XCTAssertEqual(
            manager.lockStatusTextForTesting,
            LocalizationManager.shared.s("secrets.lockStatus.required", "Touch ID")
        )
    }

    func testReopeningConfiguredVaultWithHighlightSetupClearsHighlightAndHidesSetupBanner() throws {
        let suite = "SecretManagementTests.reopenConfigured.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: SecretPreferences.requireBiometryKey)

        let center = NotificationCenter()
        let checklistStore = OnboardingChecklistStore(defaults: defaults, notificationCenter: center)
        checklistStore.markSecretVaultConfigured()
        let stub = StubBiometricAuthenticator(availability: .biometry("Touch ID"), outcomes: [])
        let gate = BiometricGate(authenticator: stub, defaults: defaults)
        let store = try store(secrets: [SecretModel(title: "Saved Token")])

        let manager = SecretManagerViewController(
            store: store,
            checklistStore: checklistStore,
            biometricGate: gate,
            defaults: defaults,
            notificationCenter: center,
            secretClipboard: SecretClipboard(),
            highlightSetup: true,
            onCopy: { _ in },
            onRepair: {}
        )
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 740, height: 500),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.contentViewController = manager
        _ = manager.view
        manager.viewDidAppear()

        XCTAssertFalse(manager.isSetupBannerVisibleForTesting)
        XCTAssertTrue(window.firstResponder === manager.tableViewForTesting)

        manager.setHighlightSetup(true)
        XCTAssertFalse(manager.isSetupBannerVisibleForTesting)
    }

    func testEmptyVaultViewDidAppearFocusesActiveSetupButtonInsteadOfEmptyTable() throws {
        let suite = "SecretManagementTests.emptyVaultFocus.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(false, forKey: SecretPreferences.requireBiometryKey)

        let center = NotificationCenter()
        let checklistStore = OnboardingChecklistStore(defaults: defaults, notificationCenter: center)
        let stub = StubBiometricAuthenticator(availability: .biometry("Touch ID"), outcomes: [])
        let gate = BiometricGate(authenticator: stub, defaults: defaults)

        let managerOff = SecretManagerViewController(
            store: try store(),
            checklistStore: checklistStore,
            biometricGate: gate,
            defaults: defaults,
            notificationCenter: center,
            secretClipboard: SecretClipboard(),
            highlightSetup: true,
            onCopy: { _ in },
            onRepair: {}
        )
        let windowOff = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 740, height: 500),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        windowOff.contentViewController = managerOff
        _ = managerOff.view
        managerOff.viewDidAppear()

        XCTAssertTrue(managerOff.isSetupBannerVisibleForTesting)
        XCTAssertTrue(windowOff.firstResponder === managerOff.enableProtectionButtonForTesting)

        defaults.set(true, forKey: SecretPreferences.requireBiometryKey)
        let managerProtectionDone = SecretManagerViewController(
            store: try store(),
            checklistStore: checklistStore,
            biometricGate: gate,
            defaults: defaults,
            notificationCenter: center,
            secretClipboard: SecretClipboard(),
            highlightSetup: true,
            onCopy: { _ in },
            onRepair: {}
        )
        let windowProtectionDone = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 740, height: 500),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        windowProtectionDone.contentViewController = managerProtectionDone
        _ = managerProtectionDone.view
        managerProtectionDone.viewDidAppear()

        XCTAssertTrue(managerProtectionDone.isSetupBannerVisibleForTesting)
        XCTAssertTrue(windowProtectionDone.firstResponder === managerProtectionDone.bannerAddSecretButtonForTesting)
    }

    func testUnavailableBiometryCompletesMilestoneAndHidesBannerOnceSecretExists() throws {
        let suite = "SecretManagementTests.unavailable.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let center = NotificationCenter()
        let checklistStore = OnboardingChecklistStore(defaults: defaults, notificationCenter: center)
        let stub = StubBiometricAuthenticator(availability: .unavailable, outcomes: [])
        let gate = BiometricGate(authenticator: stub, defaults: defaults)

        let emptyManager = SecretManagerViewController(
            store: try store(),
            checklistStore: checklistStore,
            biometricGate: gate,
            defaults: defaults,
            notificationCenter: center,
            secretClipboard: SecretClipboard(),
            onCopy: { _ in },
            onRepair: {}
        )
        _ = emptyManager.view
        XCTAssertFalse(checklistStore.isSecretVaultConfigured)
        XCTAssertTrue(emptyManager.isSetupBannerVisibleForTesting)
        // Setting a login password is offered but never required.
        XCTAssertEqual(
            emptyManager.enableProtectionButtonForTesting.title,
            LocalizationManager.shared.s("secret.setupHint.openSettings")
        )
        XCTAssertFalse(emptyManager.bannerAddSecretButtonForTesting.isHidden)

        let populatedManager = SecretManagerViewController(
            store: try store(secrets: [SecretModel(title: "SSH Passphrase")]),
            checklistStore: checklistStore,
            biometricGate: gate,
            defaults: defaults,
            notificationCenter: center,
            secretClipboard: SecretClipboard(),
            onCopy: { _ in },
            onRepair: {}
        )
        _ = populatedManager.view
        XCTAssertTrue(checklistStore.isSecretVaultConfigured)
        XCTAssertFalse(populatedManager.isSetupBannerVisibleForTesting)
    }

    func testProtectionPopoverToggleRollbackAuthorizedDowngradeAndOpenPreferences() throws {
        let suite = "SecretManagementTests.popover.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let center = NotificationCenter()
        let checklistStore = OnboardingChecklistStore(defaults: defaults, notificationCenter: center)
        let stub = StubBiometricAuthenticator(
            availability: .biometry("Touch ID"),
            outcomes: [.cancelled, .authorized]
        )
        let gate = BiometricGate(authenticator: stub, defaults: defaults)
        var openPreferencesCount = 0
        var biometrySyncCount = 0

        let manager = SecretManagerViewController(
            store: try store(secrets: [SecretModel(title: "NPM Token")]),
            checklistStore: checklistStore,
            biometricGate: gate,
            defaults: defaults,
            notificationCenter: center,
            secretClipboard: SecretClipboard(),
            onCopy: { _ in },
            onRepair: {},
            onOpenPreferences: { openPreferencesCount += 1 },
            onBiometryPreferenceChanged: { biometrySyncCount += 1 }
        )
        _ = manager.view

        let lockButton = try XCTUnwrap(
            descendants(manager.view).compactMap { $0 as? NSButton }
                .first { $0.identifier?.rawValue == "secrets.lockStatus" }
        )
        lockButton.performClick(nil)

        let popover = try XCTUnwrap(manager.protectionPopoverControllerForTesting)
        _ = popover.view
        XCTAssertEqual(popover.scopeTextForTesting, LocalizationManager.shared.s("prefs.secrets.note.scope"))
        XCTAssertEqual(popover.toggleSwitchForTesting.state, .on)

        // Cancelled downgrade must revert the switch back to on.
        popover.toggleSwitchForTesting.state = .off
        popover.toggleSwitchForTesting.sendAction(
            popover.toggleSwitchForTesting.action,
            to: popover.toggleSwitchForTesting.target
        )
        XCTAssertEqual(stub.evaluateCount, 1)
        XCTAssertEqual(popover.toggleSwitchForTesting.state, .on)
        XCTAssertTrue(
            SecretPreferences.requireBiometry(defaults: defaults, availability: .biometry("Touch ID"))
        )

        // Authorized downgrade must apply and update lock status.
        popover.toggleSwitchForTesting.state = .off
        popover.toggleSwitchForTesting.sendAction(
            popover.toggleSwitchForTesting.action,
            to: popover.toggleSwitchForTesting.target
        )
        XCTAssertEqual(stub.evaluateCount, 2)
        XCTAssertEqual(popover.toggleSwitchForTesting.state, .off)
        XCTAssertFalse(
            SecretPreferences.requireBiometry(defaults: defaults, availability: .biometry("Touch ID"))
        )
        XCTAssertEqual(
            manager.lockStatusTextForTesting,
            LocalizationManager.shared.s("secrets.lockStatus.disabled")
        )
        XCTAssertEqual(biometrySyncCount, 2)

        popover.openPreferencesButtonForTesting.performClick(nil)
        XCTAssertEqual(openPreferencesCount, 1)
        XCTAssertNil(manager.protectionPopoverControllerForTesting)
    }

    // MARK: - SecretAccessCoordinator lock transitions & recovery

    func testSecretAccessCoordinatorPurgesUnmodifiedEditorSecretOnInvalidateAndReuseWindowExpiry() throws {
        let suite = "SecretManagementTests.coordinator.lock.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let stub = StubBiometricAuthenticator(availability: .biometry("Touch ID"), outcomes: [.authorized])
        var now = Date(timeIntervalSince1970: 1_800_000_000)
        let gate = BiometricGate(authenticator: stub, clock: { now }, defaults: defaults)
        var fireExpiry: (() -> Void)?
        let coordinator = SecretAccessCoordinator(
            gate: gate,
            clock: { now },
            scheduleExpiry: { _, block in
                fireExpiry = block
                return { fireExpiry = nil }
            }
        )

        let secret = SecretModel(title: "Prod API key")
        var reads = 0
        let editor = SecretEditorController(
            existing: secret,
            store: try store(secrets: [secret]),
            resources: Values().access,
            revealStoredValue: { _, completion in
                reads += 1
                gate.authorize(reason: "reveal") { outcome in
                    switch outcome {
                    case .authorized:
                        completion(.success(.secret("synthetic-stored-value")))
                    case .cancelled:
                        completion(.failure(.authenticationCancelled))
                    case .failed(let reason):
                        completion(.failure(.authenticationFailed(reason)))
                    }
                }
            },
            announce: { _, _ in },
            secretAccessCoordinator: coordinator,
            onDismiss: {}
        )
        _ = editor.view

        // Initial reveal authenticates and caches the stored value.
        try revealButton(editor).performClick(nil)
        XCTAssertEqual(reads, 1)
        XCTAssertEqual(stub.evaluateCount, 1)
        XCTAssertEqual(editor.revealedField.stringValue, "synthetic-stored-value")

        // BiometricGate.invalidate() notifies coordinator -> conceals and purges unmodified value.
        gate.invalidate()
        XCTAssertEqual(editor.revealedField.stringValue, "")
        XCTAssertEqual(editor.valueField.stringValue, "")
        XCTAssertEqual(editor.secretValue, "")
        let editableAfterInvalidate = descendants(editor.view).compactMap { $0 as? NSTextField }.filter(\.isEditable)
        XCTAssertEqual(editableAfterInvalidate.count, 3)
        XCTAssertTrue(editableAfterInvalidate.contains { $0 is NSSecureTextField })

        // Clicking Show again must force fresh Touch ID authentication.
        try revealButton(editor).performClick(nil)
        XCTAssertEqual(reads, 2)
        XCTAssertEqual(stub.evaluateCount, 2)
        XCTAssertEqual(editor.revealedField.stringValue, "synthetic-stored-value")
        XCTAssertNotNil(fireExpiry)

        // Reuse-window expiry notifies coordinator -> conceals and purges unmodified value again.
        now = now.addingTimeInterval(BiometricGate.reuseWindow + 1)
        fireExpiry?()
        XCTAssertEqual(editor.revealedField.stringValue, "")
        XCTAssertEqual(editor.valueField.stringValue, "")
        XCTAssertEqual(editor.secretValue, "")

        // Next Show click forces another fresh Touch ID prompt.
        try revealButton(editor).performClick(nil)
        XCTAssertEqual(reads, 3)
        XCTAssertEqual(stub.evaluateCount, 3)
        XCTAssertEqual(editor.revealedField.stringValue, "synthetic-stored-value")
    }

    func testEditorPreservesUnsavedUserEditsOnLockWhileConcealing() throws {
        let suite = "SecretManagementTests.coordinator.edits.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let stub = StubBiometricAuthenticator(availability: .biometry("Touch ID"), outcomes: [.authorized])
        let gate = BiometricGate(authenticator: stub, defaults: defaults)
        let coordinator = SecretAccessCoordinator(gate: gate)

        let secret = SecretModel(title: "Work login")
        let editor = SecretEditorController(
            existing: secret,
            store: try store(secrets: [secret]),
            resources: Values().access,
            revealStoredValue: { _, completion in
                gate.authorize(reason: "reveal") { _ in
                    completion(.success(.secret("synthetic-original")))
                }
            },
            announce: { _, _ in },
            secretAccessCoordinator: coordinator,
            onDismiss: {}
        )
        _ = editor.view

        try revealButton(editor).performClick(nil)
        editor.revealedField.stringValue = "synthetic-user-edited"

        gate.invalidate()
        XCTAssertEqual(editor.revealedField.stringValue, "")
        XCTAssertEqual(editor.valueField.stringValue, "synthetic-user-edited")
        XCTAssertEqual(editor.secretValue, "synthetic-user-edited")
        let editable = descendants(editor.view).compactMap { $0 as? NSTextField }.filter(\.isEditable)
        XCTAssertEqual(editable.count, 3)
        XCTAssertTrue(editable.contains { $0 is NSSecureTextField })
    }

    func testEditorRecoveryButtonInvokesSecretAccessCoordinatorAndRetriesReveal() throws {
        let secret = SecretModel(title: "Locked login")
        let cases: [(SecretMenuFlow.ResolveFailure, String)] = [
            (.keychainLocked, LocalizationManager.shared.s("secret.keychainLocked.unlock")),
            (.migrationRequired(pendingCount: 2), LocalizationManager.shared.s("secret.migrate.continue"))
        ]

        for (failure, expectedTitle) in cases {
            var unlockCalls = 0
            var migrationCalls: [(UUID, Int)] = []
            var revealAttempts = 0
            let coordinator = SecretAccessCoordinator(
                gate: BiometricGate(authenticator: StubBiometricAuthenticator()),
                offerKeychainUnlock: { completion in
                    unlockCalls += 1
                    completion(.recovered)
                },
                offerSecretMigration: { snippet, pendingCount, completion in
                    migrationCalls.append((snippet.id, pendingCount))
                    completion(.recovered)
                }
            )
            let editor = SecretEditorController(
                existing: secret,
                store: try store(secrets: [secret]),
                resources: Values().access,
                revealStoredValue: { _, completion in
                    revealAttempts += 1
                    if revealAttempts == 1 {
                        completion(.failure(failure))
                    } else {
                        completion(.success(.secret("synthetic-recovered")))
                    }
                },
                announce: { _, _ in },
                secretAccessCoordinator: coordinator,
                onDismiss: {}
            )
            _ = editor.view

            try revealButton(editor).performClick(nil)
            let recovery = try XCTUnwrap(descendants(editor.view).compactMap { $0 as? NSButton }
                .first { $0.identifier?.rawValue == "secret.recovery" })
            XCTAssertFalse(recovery.isHidden)
            XCTAssertEqual(recovery.title, expectedTitle)

            recovery.performClick(nil)
            XCTAssertEqual(revealAttempts, 2)
            XCTAssertEqual(editor.revealedField.stringValue, "synthetic-recovered")
            XCTAssertTrue(recovery.isHidden)
            if case .keychainLocked = failure {
                XCTAssertEqual(unlockCalls, 1)
                XCTAssertTrue(migrationCalls.isEmpty)
            } else {
                XCTAssertEqual(unlockCalls, 0)
                XCTAssertEqual(migrationCalls.count, 1)
                XCTAssertEqual(migrationCalls.first?.0, secret.id)
                XCTAssertEqual(migrationCalls.first?.1, 2)
            }
            let editable = descendants(editor.view).compactMap { $0 as? NSTextField }.filter(\.isEditable)
            XCTAssertEqual(editable.count, 3)
        }
    }

    func testSecretAccessCoordinatorRoutesCopyAndSearchRecoveryAndRetriesAutomatically() {
        let secret = SecretModel(title: "Deploy token").snippetAdapter

        // Locked keychain recovery + retry
        var unlockAttempts = 0
        var unlockResolveCalls = 0
        let unlockCoordinator = SecretAccessCoordinator(
            gate: BiometricGate(authenticator: StubBiometricAuthenticator()),
            resolver: { _, _, _, _, _, completion in
                unlockResolveCalls += 1
                completion(unlockResolveCalls == 1 ? .failure(.keychainLocked) : .success(.secret("unlocked-token")))
            },
            offerKeychainUnlock: { completion in
                unlockAttempts += 1
                completion(.recovered)
            }
        )
        let delegate = AppDelegate()
        delegate.secretAccessCoordinator = unlockCoordinator
        var unlockResult: Result<SecretMenuFlow.CopyPayload, SecretMenuFlow.ResolveFailure>?
        delegate.resolveWithSecretCoordinator(secret) { unlockResult = $0 }
        XCTAssertEqual(unlockAttempts, 1)
        XCTAssertEqual(unlockResolveCalls, 2)
        XCTAssertEqual(unlockResult, .success(.secret("unlocked-token")))

        // Legacy migration recovery + retry
        var migrationAttempts: [(UUID, Int)] = []
        var migrationResolveCalls = 0
        let migrationCoordinator = SecretAccessCoordinator(
            gate: BiometricGate(authenticator: StubBiometricAuthenticator()),
            resolver: { _, _, _, _, _, completion in
                migrationResolveCalls += 1
                completion(
                    migrationResolveCalls == 1
                        ? .failure(.migrationRequired(pendingCount: 3))
                        : .success(.secret("migrated-token"))
                )
            },
            offerSecretMigration: { snippet, pendingCount, completion in
                migrationAttempts.append((snippet.id, pendingCount))
                completion(.recovered)
            }
        )
        delegate.secretAccessCoordinator = migrationCoordinator
        var migrationResult: Result<SecretMenuFlow.CopyPayload, SecretMenuFlow.ResolveFailure>?
        delegate.resolveWithSecretCoordinator(secret) { migrationResult = $0 }
        XCTAssertEqual(migrationAttempts.count, 1)
        XCTAssertEqual(migrationAttempts.first?.0, secret.id)
        XCTAssertEqual(migrationAttempts.first?.1, 3)
        XCTAssertEqual(migrationResolveCalls, 2)
        XCTAssertEqual(migrationResult, .success(.secret("migrated-token")))

        // Binding an unconfigured coordinator wires AppDelegate's single recovery doorways.
        let freshDelegate = AppDelegate()
        let freshCoordinator = SecretAccessCoordinator(gate: BiometricGate(authenticator: StubBiometricAuthenticator()))
        freshDelegate.secretAccessCoordinator = freshCoordinator
        XCTAssertFalse(freshCoordinator.hasConfiguredRecovery)
        freshDelegate.bindSecretAccessCoordinator()
        XCTAssertTrue(freshCoordinator.hasConfiguredRecovery)
    }

    func testSecretAccessCoordinatorInvokesCompletionOnceOnCancelFailAndBoundedRetry() {
        let secret = SecretModel(title: "Deploy token").snippetAdapter
        let recoverableFailures: [SecretMenuFlow.ResolveFailure] = [
            .keychainLocked,
            .migrationRequired(pendingCount: 2)
        ]

        for failure in recoverableFailures {
            // Cancelled recovery -> completes once with .authenticationCancelled, no retry.
            var cancelResolveCalls = 0
            var cancelCompletions: [Result<SecretMenuFlow.CopyPayload, SecretMenuFlow.ResolveFailure>] = []
            let cancelCoordinator = SecretAccessCoordinator(
                gate: BiometricGate(authenticator: StubBiometricAuthenticator()),
                resolver: { _, _, _, _, _, completion in
                    cancelResolveCalls += 1
                    completion(.failure(failure))
                },
                offerKeychainUnlock: { completion in
                    completion(.cancelled)
                    completion(.cancelled)
                },
                offerSecretMigration: { _, _, completion in
                    completion(.cancelled)
                    completion(.cancelled)
                }
            )
            cancelCoordinator.resolve(secret) { cancelCompletions.append($0) }
            XCTAssertEqual(cancelResolveCalls, 1)
            XCTAssertEqual(cancelCompletions, [.failure(.authenticationCancelled)])

            // Failed recovery -> completes once with the original failure, no retry.
            var failResolveCalls = 0
            var failCompletions: [Result<SecretMenuFlow.CopyPayload, SecretMenuFlow.ResolveFailure>] = []
            let failCoordinator = SecretAccessCoordinator(
                gate: BiometricGate(authenticator: StubBiometricAuthenticator()),
                resolver: { _, _, _, _, _, completion in
                    failResolveCalls += 1
                    completion(.failure(failure))
                },
                offerKeychainUnlock: { completion in
                    completion(.failed)
                    completion(.failed)
                },
                offerSecretMigration: { _, _, completion in
                    completion(.failed)
                    completion(.failed)
                }
            )
            failCoordinator.resolve(secret) { failCompletions.append($0) }
            XCTAssertEqual(failResolveCalls, 1)
            XCTAssertEqual(failCompletions, [.failure(failure)])

            // Recovered but retry still fails -> retries at most once, completes once with failure.
            var retryResolveCalls = 0
            var retryCompletions: [Result<SecretMenuFlow.CopyPayload, SecretMenuFlow.ResolveFailure>] = []
            let retryCoordinator = SecretAccessCoordinator(
                gate: BiometricGate(authenticator: StubBiometricAuthenticator()),
                resolver: { _, _, _, _, _, completion in
                    retryResolveCalls += 1
                    completion(.failure(failure))
                },
                offerKeychainUnlock: { completion in
                    completion(.recovered)
                },
                offerSecretMigration: { _, _, completion in
                    completion(.recovered)
                }
            )
            retryCoordinator.resolve(secret) { retryCompletions.append($0) }
            XCTAssertEqual(retryResolveCalls, 2)
            XCTAssertEqual(retryCompletions, [.failure(failure)])
        }
    }

    func testCopyToClipboardAndExpandFromSearchShowSingleToastOnFailureAndNoneOnCancel() {
        defer {
            ToastPanel.showObserverForTesting = nil
            ToastPanel.dismiss()
            DevTypeAlert.presenterOverride = nil
        }

        let loc = LocalizationManager.shared
        let secret = SecretModel(title: "Deploy token").snippetAdapter
        let cases: [(SecretMenuFlow.ResolveFailure, String)] = [
            (.keychainLocked, loc.s("secret.keychainLocked.stillLocked")),
            (.migrationRequired(pendingCount: 2), loc.s("secret.migrate.declined.toast", secret.displayTitle))
        ]

        for (failure, expectedMessage) in cases {
            // 1. Recovery .failed -> exactly 1 toast on copyToClipboard and 1 toast on expandFromSearch.
            let failDelegate = AppDelegate()
            failDelegate.secretAccessCoordinator = SecretAccessCoordinator(
                gate: BiometricGate(authenticator: StubBiometricAuthenticator()),
                resolver: { _, _, _, _, _, completion in
                    completion(.failure(failure))
                },
                offerKeychainUnlock: { completion in
                    completion(.failed)
                },
                offerSecretMigration: { _, _, completion in
                    completion(.failed)
                }
            )

            var copyFailToasts: [String] = []
            ToastPanel.showObserverForTesting = { message, _, _, _ in
                copyFailToasts.append(message)
            }
            failDelegate.copyToClipboard(secret)
            XCTAssertEqual(copyFailToasts, [expectedMessage])

            var searchFailToasts: [String] = []
            ToastPanel.showObserverForTesting = { message, _, _, _ in
                searchFailToasts.append(message)
            }
            failDelegate.expandFromSearch(secret, sourceApp: nil)
            XCTAssertEqual(searchFailToasts, [expectedMessage])

            // 2. Recovery .cancelled -> 0 toasts on copyToClipboard and 0 toasts on expandFromSearch.
            let cancelDelegate = AppDelegate()
            DevTypeAlert.presenterOverride = { _, _, _, _, _, handler in
                handler?(1) // Cancel button
            }
            cancelDelegate.secretAccessCoordinator = SecretAccessCoordinator(
                gate: BiometricGate(authenticator: StubBiometricAuthenticator()),
                resolver: { _, _, _, _, _, completion in
                    completion(.failure(failure))
                },
                offerKeychainUnlock: { [weak cancelDelegate] completion in
                    cancelDelegate?.offerKeychainUnlock(completion: completion)
                },
                offerSecretMigration: { [weak cancelDelegate] snippet, pendingCount, completion in
                    cancelDelegate?.offerSecretMigration(
                        for: snippet,
                        pendingCount: pendingCount,
                        completion: completion
                    )
                }
            )

            var cancelToasts: [String] = []
            ToastPanel.showObserverForTesting = { message, _, _, _ in
                cancelToasts.append(message)
            }
            cancelDelegate.copyToClipboard(secret)
            cancelDelegate.expandFromSearch(secret, sourceApp: nil)
            XCTAssertTrue(cancelToasts.isEmpty)
        }
    }

    /// A failure that survives `SecretAccessCoordinator`'s single recovery attempt maps to the
    /// existing locked / migration toast text instead of being dropped.
    func testUnrecoveredKeychainLockAndMigrationMapToTheExistingToasts() {
        let loc = LocalizationManager.shared
        let snippet = SecretModel(title: "Deploy token").snippetAdapter
        let locked = AppDelegate.unrecoveredSecretAccessNotice(for: .keychainLocked, snippet: snippet, loc: loc)
        XCTAssertEqual(locked?.message, loc.s("secret.keychainLocked.stillLocked"))
        XCTAssertEqual(locked?.symbol, "lock.fill")
        let migration = AppDelegate.unrecoveredSecretAccessNotice(
            for: .migrationRequired(pendingCount: 2), snippet: snippet, loc: loc
        )
        XCTAssertEqual(migration?.message, loc.s("secret.migrate.declined.toast", snippet.displayTitle))
        XCTAssertNil(AppDelegate.unrecoveredSecretAccessNotice(for: .authenticationCancelled, snippet: snippet, loc: loc))
        XCTAssertNil(AppDelegate.unrecoveredSecretAccessNotice(for: .secretUnavailable, snippet: snippet, loc: loc))
    }

    func testManagerShowsExportRestoreButtonsAndVaultBannerWhenVaultKeyIsMissing() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let suite = "SecretManagementTests.VaultBanner.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: dir)
        }

        let secret = SecretModel(title: "Synthetic API Key")
        let libraryURL = dir.appendingPathComponent("library.json")
        try JSONEncoder().encode(SnippetDocument(groups: [], secrets: [secret])).write(to: libraryURL)

        let tier = InMemorySecretBackingStore()
        let archiveURL = dir.appendingPathComponent(ConsolidatedSecretBackingStore.archiveFileName)
        let consolidated = ConsolidatedSecretBackingStore(
            fileURL: archiveURL,
            tier: tier,
            diagnostics: SecretAccessDiagnostics()
        )
        let store = SnippetStore(
            location: .init(fileURL: libraryURL, expectsExistingLibrary: true),
            deviceDefaults: defaults,
            localSupportDirectory: dir,
            secretStore: SecretStore(backing: consolidated)
        )
        XCTAssertNoThrow(try store.secretStore.store("synthetic-secret-value", for: secret.id).get())

        // Healthy vault: banner hidden, Export Vault and Restore Vault buttons present.
        let healthyManager = SecretManagerViewController(store: store, onCopy: { _ in }, onRepair: {})
        let healthyViews = descendants(healthyManager.view)
        let healthyButtons = healthyViews.compactMap { $0 as? NSButton }
        XCTAssertFalse(healthyManager.isKeyEpochBannerVisibleForTesting)
        XCTAssertTrue(healthyButtons.contains { $0.title == LocalizationManager.shared.s("secrets.vault.export") })
        XCTAssertTrue(healthyButtons.contains { $0.title == LocalizationManager.shared.s("secrets.vault.restore") })

        // Missing master key: amber warning banner appears with Restore and Reset actions.
        XCTAssertEqual(tier.delete(account: ConsolidatedSecretBackingStore.masterKeyAccount), errSecSuccess)
        let brokenBacking = ConsolidatedSecretBackingStore(
            fileURL: archiveURL,
            tier: tier,
            diagnostics: SecretAccessDiagnostics()
        )
        let brokenStore = SnippetStore(
            location: .init(fileURL: libraryURL, expectsExistingLibrary: true),
            deviceDefaults: defaults,
            localSupportDirectory: dir,
            secretStore: SecretStore(backing: brokenBacking)
        )
        let brokenManager = SecretManagerViewController(store: brokenStore, onCopy: { _ in }, onRepair: {})
        _ = brokenManager.view
        XCTAssertTrue(brokenManager.isKeyEpochBannerVisibleForTesting)
        XCTAssertTrue(brokenManager.keyEpochBannerTextForTesting.contains("1"))
        let brokenButtons = descendants(brokenManager.view).compactMap { $0 as? NSButton }
        XCTAssertTrue(brokenButtons.contains { $0.title == LocalizationManager.shared.s("secrets.vault.reset") })
    }

    func testVaultExportAuthorizationRequiresFreshBiometricGateApproval() {
        final class StubAuth: BiometricAuthenticating {
            var nextOutcome: BiometricGate.Outcome = .cancelled
            var evaluateCount = 0
            var invalidateCount = 0

            func availability() -> BiometricGate.Availability { .biometry("Touch ID") }

            func evaluate(reason: String, completion: @escaping (BiometricGate.Outcome) -> Void) {
                evaluateCount += 1
                completion(nextOutcome)
            }

            func invalidate() {
                invalidateCount += 1
            }
        }

        let stub = StubAuth()
        let gate = BiometricGate(authenticator: stub)

        var cancelledResult: SecretVaultFlow.AuthorizationResult?
        SecretVaultFlow.authorizeExport(gate: gate) { cancelledResult = $0 }
        XCTAssertEqual(cancelledResult, .cancelled)
        XCTAssertEqual(stub.invalidateCount, 1)
        XCTAssertEqual(stub.evaluateCount, 1)

        stub.nextOutcome = .authorized
        var authorizedResult: SecretVaultFlow.AuthorizationResult?
        SecretVaultFlow.authorizeExport(gate: gate) { authorizedResult = $0 }
        XCTAssertEqual(authorizedResult, .authorized)
        XCTAssertEqual(stub.invalidateCount, 2)
        XCTAssertEqual(stub.evaluateCount, 2)
    }

    /// A Mac that can evaluate neither Touch ID nor the login password must not export every
    /// plaintext secret unauthenticated: authorization fails closed and never evaluates.
    func testVaultExportAuthorizationFailsClosedWhenTheMacCannotAuthenticate() {
        final class UnavailableAuth: BiometricAuthenticating {
            var evaluateCount = 0
            func availability() -> BiometricGate.Availability { .unavailable }
            func evaluate(reason: String, completion: @escaping (BiometricGate.Outcome) -> Void) {
                evaluateCount += 1
                completion(.authorized)
            }
            func invalidate() {}
        }
        let stub = UnavailableAuth()
        var result: SecretVaultFlow.AuthorizationResult?
        SecretVaultFlow.authorizeExport(gate: BiometricGate(authenticator: stub)) { result = $0 }
        XCTAssertEqual(result, .failed(LocalizationManager.shared.s("secrets.vault.export.authUnavailable")))
        XCTAssertNotEqual(result, .authorized)
        XCTAssertEqual(stub.evaluateCount, 0)
    }

    func testSecretEditorValidationRoutesFocusToInvalidField() throws {
        let store = try store()
        let values = Values()
        let editor = SecretEditorController(
            existing: nil,
            store: store,
            resources: values.access,
            announce: { _, _ in },
            onDismiss: { XCTFail("Invalid draft dismissed") }
        )
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: SecretEditorSheet.panelSize),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.contentViewController = editor
        _ = editor.view

        func isFocused(_ field: NSTextField) -> Bool {
            window.firstResponder === field || window.firstResponder === field.currentEditor()
        }

        // Blank name focuses nameField.
        _ = window.makeFirstResponder(editor.tagsField)
        editor.saveTapped()
        XCTAssertEqual(try errorText(editor), LocalizationManager.shared.s("secrets.name.required"))
        XCTAssertTrue(isFocused(editor.nameField), "Blank name validation must focus nameField")

        // Oversized name (> 256 chars) focuses nameField.
        editor.nameField.stringValue = String(repeating: "x", count: 257)
        editor.valueField.stringValue = "synthetic"
        _ = window.makeFirstResponder(editor.tagsField)
        editor.saveTapped()
        XCTAssertEqual(try errorText(editor), LocalizationManager.shared.s("secrets.name.required"))
        XCTAssertTrue(isFocused(editor.nameField), "Oversized name validation must focus nameField")

        // Empty concealed value focuses valueField.
        editor.nameField.stringValue = "Valid Secret"
        editor.valueField.stringValue = ""
        _ = window.makeFirstResponder(editor.tagsField)
        editor.saveTapped()
        XCTAssertEqual(try errorText(editor), LocalizationManager.shared.s("editor.secret.placeholder"))
        XCTAssertTrue(isFocused(editor.valueField), "Empty value validation must focus concealed valueField")

        // Empty revealed value focuses revealedField.
        editor.revealButtonForTesting.performClick(nil)
        _ = window.makeFirstResponder(editor.tagsField)
        editor.saveTapped()
        XCTAssertEqual(try errorText(editor), LocalizationManager.shared.s("editor.secret.placeholder"))
        XCTAssertTrue(isFocused(editor.revealedField), "Empty revealed value validation must focus revealedField")
    }

    func testSecretEditorLocksControlsAndShowsSavingStatusDuringAsyncSave() throws {
        let secret = SecretModel(title: "Deploy Key")
        let store = try store(secrets: [secret])
        let saveGate = DispatchSemaphore(value: 0)
        defer { saveGate.signal() }

        let resources = SnippetEditResourceAccess(
            importImage: { _ in .failure(.unavailable) },
            deleteImage: { _ in .failure(.unavailable) },
            readSecret: { _ in .missing },
            storeSecret: { _, _ in
                _ = saveGate.wait(timeout: .now() + 5)
                return .failure(.unavailable)
            },
            removeSecret: { _ in .success(()) },
            protectSecretFromOrphanPurge: { _ in nil }
        )

        var pendingReveal: ((Result<SecretMenuFlow.CopyPayload, SecretMenuFlow.ResolveFailure>) -> Void)?
        var announced: [(String, NSAccessibilityPriorityLevel)] = []
        let editor = SecretEditorController(
            existing: secret,
            store: store,
            resources: resources,
            revealStoredValue: { _, completion in
                pendingReveal = completion
            },
            announce: { message, priority in
                announced.append((message, priority))
            },
            onDismiss: { XCTFail("Failed save must not dismiss") }
        )
        _ = editor.view

        let loc = LocalizationManager.shared
        let cancelButton = try XCTUnwrap(
            descendants(editor.view).compactMap { $0 as? NSButton }
                .first { $0.identifier?.rawValue == "secret.cancel" }
        )
        let saveButton = try XCTUnwrap(
            descendants(editor.view).compactMap { $0 as? NSButton }
                .first { $0.identifier?.rawValue == "secret.save" }
        )
        let savingStatusStack = try XCTUnwrap(
            descendants(editor.view).first { $0.identifier?.rawValue == "secret.savingStatus" }
        )

        XCTAssertTrue(savingStatusStack.isHidden)
        XCTAssertEqual(saveButton.title, loc.s("secrets.save"))

        // Start a reveal prompt concurrently, then trigger an async save.
        editor.revealButtonForTesting.performClick(nil)
        editor.valueField.stringValue = "synthetic-updated-secret"
        editor.saveTapped()

        XCTAssertTrue(editor.isSaving)
        XCTAssertFalse(editor.nameField.isEnabled)
        XCTAssertFalse(editor.valueField.isEnabled)
        XCTAssertFalse(editor.revealedField.isEnabled)
        XCTAssertFalse(editor.tagsField.isEnabled)
        XCTAssertFalse(editor.enabledButton.isEnabled)
        XCTAssertFalse(editor.revealButtonForTesting.isEnabled)
        XCTAssertFalse(cancelButton.isEnabled)
        XCTAssertFalse(saveButton.isEnabled)
        XCTAssertEqual(saveButton.title, loc.s("editor.saving.button"))
        XCTAssertFalse(savingStatusStack.isHidden)
        XCTAssertTrue(announced.contains { $0.0 == loc.s("editor.saving") })

        // Finishing the concurrent reveal while isSaving is true must not re-enable revealButton.
        pendingReveal?(.failure(.authenticationCancelled))
        XCTAssertFalse(
            editor.revealButtonForTesting.isEnabled,
            "revealButton must stay disabled while an async save is in flight"
        )

        // Release the save failure and verify all controls and titles restore cleanly.
        saveGate.signal()
        waitForSave(editor)

        XCTAssertTrue(editor.nameField.isEnabled)
        XCTAssertTrue(editor.valueField.isEnabled)
        XCTAssertTrue(editor.revealedField.isEnabled)
        XCTAssertTrue(editor.tagsField.isEnabled)
        XCTAssertTrue(editor.enabledButton.isEnabled)
        XCTAssertTrue(editor.revealButtonForTesting.isEnabled)
        XCTAssertTrue(cancelButton.isEnabled)
        XCTAssertTrue(saveButton.isEnabled)
        XCTAssertEqual(saveButton.title, loc.s("secrets.save"))
        XCTAssertTrue(savingStatusStack.isHidden)
    }

    func testSecretEditorPreservesNameAndTagsFocusDuringTouchIDLock() throws {
        let suite = "SecretManagementTests.lockFocus.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let stub = StubBiometricAuthenticator(availability: .biometry("Touch ID"), outcomes: [.authorized, .authorized])
        let gate = BiometricGate(authenticator: stub, defaults: defaults)
        let coordinator = SecretAccessCoordinator(gate: gate)

        let secret = SecretModel(title: "Deploy Token", tags: ["prod"])
        let editor = SecretEditorController(
            existing: secret,
            store: try store(secrets: [secret]),
            resources: Values().access,
            revealStoredValue: { _, completion in
                gate.authorize(reason: "reveal") { _ in
                    completion(.success(.secret("synthetic-stored-secret")))
                }
            },
            announce: { _, _ in },
            secretAccessCoordinator: coordinator,
            onDismiss: {}
        )
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: SecretEditorSheet.panelSize),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentViewController = editor
        defer { window.close() }
        _ = editor.view

        func isFocused(_ field: NSTextField) -> Bool {
            window.firstResponder === field || window.firstResponder === field.currentEditor()
        }

        // Reveal secret, then focus nameField and trigger Touch ID lock.
        try revealButton(editor).performClick(nil)
        XCTAssertEqual(editor.revealedField.stringValue, "synthetic-stored-secret")
        XCTAssertTrue(window.makeFirstResponder(editor.nameField))
        XCTAssertTrue(isFocused(editor.nameField))

        gate.invalidate()
        XCTAssertEqual(editor.revealedField.stringValue, "")
        XCTAssertEqual(editor.valueField.stringValue, "")
        XCTAssertTrue(isFocused(editor.nameField), "Touch ID lock must not hijack focus from nameField")

        // Re-reveal secret, focus tagsField, and trigger Touch ID lock again.
        try revealButton(editor).performClick(nil)
        XCTAssertEqual(editor.revealedField.stringValue, "synthetic-stored-secret")
        XCTAssertTrue(window.makeFirstResponder(editor.tagsField))
        XCTAssertTrue(isFocused(editor.tagsField))

        gate.invalidate()
        XCTAssertEqual(editor.revealedField.stringValue, "")
        XCTAssertEqual(editor.valueField.stringValue, "")
        XCTAssertTrue(isFocused(editor.tagsField), "Touch ID lock must not hijack focus from tagsField")
    }
    func testKeyEpochBannerIconIsHiddenFromAccessibility() throws {
        let store = try store()
        let manager = SecretManagerViewController(
            store: store,
            onCopy: { _ in },
            onRepair: {}
        )
        _ = manager.view

        let banner = try XCTUnwrap(
            descendants(manager.view).first { $0.identifier?.rawValue == "secrets.keyEpochBanner" }
        )
        let icon = try XCTUnwrap(
            descendants(banner).compactMap { $0 as? NSImageView }.first
        )
        XCTAssertFalse(
            icon.isAccessibilityElement(),
            "Decorative keyEpochBannerIcon must be hidden from VoiceOver"
        )
    }

    // MARK: - Manual vault lock, wrapping action bar & single-flight copy guard

    func testProtectionPopoverLockNowVisibilityKeyLoopAndImmediateInvalidation() throws {
        let suite = "SecretManagementTests.popoverLockNow.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let loc = LocalizationManager.shared
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let stub = StubBiometricAuthenticator(availability: .biometry("Touch ID"), outcomes: [.authorized])
        let gate = BiometricGate(authenticator: stub, clock: { now }, defaults: defaults)

        var announced: [String] = []
        let voCoordinator = VoiceOverAnnouncementCoordinator(
            coalesceInterval: 0.25,
            post: { message, _, _ in announced.append(message) },
            schedule: { _, block in
                block()
                return {}
            }
        )
        let axCoordinator = SecretVaultAccessibilityCoordinator(
            gate: gate,
            loc: loc,
            clock: { now },
            announcementCoordinator: voCoordinator,
            scheduleExpiry: { _, _ in {} },
            scheduleDeferred: { _, _ in {} }
        )

        let manager = SecretManagerViewController(
            store: try store(secrets: [SecretModel(title: "Deploy Key")]),
            biometricGate: gate,
            defaults: defaults,
            secretClipboard: SecretClipboard(),
            vaultAccessibilityCoordinator: axCoordinator,
            clock: { now },
            onCopy: { _ in },
            onRepair: {}
        )
        _ = manager.view

        // Locked: Lock Now is hidden and excluded from the popover key view loop.
        manager.lockStatusButtonForTesting.performClick(nil)
        let lockedPopover = try XCTUnwrap(manager.protectionPopoverControllerForTesting)
        _ = lockedPopover.view
        XCTAssertTrue(lockedPopover.lockNowButtonForTesting.isHidden)
        XCTAssertNil(lockedPopover.lockNowButtonForTesting.nextKeyView)
        XCTAssertEqual(
            lockedPopover.toggleSwitchForTesting.nextKeyView,
            lockedPopover.openPreferencesButtonForTesting
        )
        manager.closeProtectionPopover()

        // Unlocked: Lock Now is visible, in the key view loop, invalidates immediately, dismisses, and announces.
        var authOutcome: BiometricGate.Outcome?
        gate.authorize(reason: "copy") { authOutcome = $0 }
        XCTAssertEqual(authOutcome, .authorized)
        XCTAssertEqual(manager.lockStatusTextForTesting, loc.s("secrets.lockStatus.unlocked", "30"))

        manager.lockStatusButtonForTesting.performClick(nil)
        let unlockedPopover = try XCTUnwrap(manager.protectionPopoverControllerForTesting)
        _ = unlockedPopover.view
        XCTAssertFalse(unlockedPopover.lockNowButtonForTesting.isHidden)
        XCTAssertTrue(unlockedPopover.lockNowButtonForTesting.isEnabled)
        XCTAssertEqual(
            unlockedPopover.toggleSwitchForTesting.nextKeyView,
            unlockedPopover.lockNowButtonForTesting
        )
        XCTAssertEqual(
            unlockedPopover.lockNowButtonForTesting.nextKeyView,
            unlockedPopover.openPreferencesButtonForTesting
        )
        // The centralized popover focus presenter (#407) walks focusCandidates; Lock Now (#398)
        // sits between the switch and Open Preferences so it can receive initial focus too.
        XCTAssertEqual(
            unlockedPopover.focusCandidates,
            [
                unlockedPopover.toggleSwitchForTesting,
                unlockedPopover.lockNowButtonForTesting,
                unlockedPopover.openPreferencesButtonForTesting
            ]
        )

        let syncPackage = try unlockedSyncVaultPackage(defaults: defaults)
        defer { SecretSyncVault.lock(packageURL: syncPackage) }
        unlockedPopover.lockNowButtonForTesting.performClick(nil)
        XCTAssertEqual(gate.lockState(defaults: defaults), .locked)
        XCTAssertFalse(SecretSyncVault.isUnlocked(for: syncPackage), "Lock Now must also lock secrets.syncvault")
        XCTAssertNil(manager.protectionPopoverControllerForTesting)
        XCTAssertEqual(manager.lockStatusTextForTesting, loc.s("secrets.lockStatus.required", "Touch ID"))
        XCTAssertTrue(announced.contains(loc.s("secrets.ax.vaultLocked")))

        // Disabled: Lock Now is hidden.
        defaults.set(false, forKey: SecretPreferences.requireBiometryKey)
        manager.lockStatusButtonForTesting.performClick(nil)
        let disabledPopover = try XCTUnwrap(manager.protectionPopoverControllerForTesting)
        _ = disabledPopover.view
        XCTAssertTrue(disabledPopover.lockNowButtonForTesting.isHidden)
        manager.closeProtectionPopover()

        // Unavailable: Lock Now is hidden.
        let unavailableGate = BiometricGate(
            authenticator: StubBiometricAuthenticator(availability: .unavailable),
            defaults: defaults
        )
        let unavailableManager = SecretManagerViewController(
            store: try store(secrets: [SecretModel(title: "Deploy Key")]),
            biometricGate: unavailableGate,
            defaults: defaults,
            secretClipboard: SecretClipboard(),
            onCopy: { _ in },
            onRepair: {}
        )
        _ = unavailableManager.view
        unavailableManager.lockStatusButtonForTesting.performClick(nil)
        let unavailablePopover = try XCTUnwrap(unavailableManager.protectionPopoverControllerForTesting)
        _ = unavailablePopover.view
        XCTAssertTrue(unavailablePopover.lockNowButtonForTesting.isHidden)
    }

    func testSecretsMenuShowsLockSecretsNowWhenUnlockedAndRefreshesOnTransitions() throws {
        let suite = "SecretManagementTests.menuLockNow.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let loc = LocalizationManager.shared
        var now = Date(timeIntervalSince1970: 1_700_000_000)
        var fireExpiry: (() -> Void)?
        let stub = StubBiometricAuthenticator(
            availability: .biometry("Touch ID"),
            outcomes: [.authorized, .authorized]
        )
        let gate = BiometricGate(authenticator: stub, clock: { now }, defaults: defaults)
        let accessCoordinator = SecretAccessCoordinator(
            gate: gate,
            clock: { now },
            scheduleExpiry: { _, block in
                fireExpiry = block
                return { fireExpiry = nil }
            }
        )
        let vaultCoordinator = SecretVaultOperationCoordinator(
            store: try store(),
            biometricGate: gate,
            defaults: defaults
        )

        let clipboard = SecretClipboard(clock: { now })
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        let ledger = RecentSecretFingerprintLedger(ttl: 900)
        let lockdownCoordinator = SecretSessionLockdownCoordinator(
            biometricGate: gate,
            secretClipboard: clipboard,
            pasteboardBroker: PasteboardBroker(),
            fingerprintLedger: ledger,
            pasteboard: pasteboard
        )

        let delegate = AppDelegate()
        let submenu = NSMenu()
        delegate.secretsSubmenu = submenu
        delegate.secretClipboard = clipboard
        delegate.secretAccessCoordinator = accessCoordinator
        delegate.secretVaultOperationCoordinator = vaultCoordinator
        delegate.secretSessionLockdownCoordinator = lockdownCoordinator
        delegate.bindBiometricLockMenuObserver()
        defer {
            delegate.cancelBiometricLockMenuObservers?()
            delegate.cancelBiometricLockMenuObservers = nil
        }

        let lockTitle = loc.s("menu.lockSecretsNow")
        delegate.rebuildSecretsMenu()
        XCTAssertFalse(submenu.items.contains { $0.title == lockTitle })

        // Unlocking automatically refreshes the submenu to include Lock Secrets Now.
        gate.authorize(reason: "copy") { _ in }
        XCTAssertTrue(submenu.items.contains { $0.title == lockTitle })

        // Selecting Lock Secrets Now invalidates immediately, locks the sync vault, clears
        // SecretClipboard and RecentSecretFingerprintLedger, and removes the menu item.
        _ = clipboard.copy("manual-lock-secret", clearAfter: 90, pasteboard: pasteboard, broker: nil) { _, _ in }
        ledger.record(secret: "manual-lock-secret")
        let syncPackage = try unlockedSyncVaultPackage(defaults: defaults)
        defer { SecretSyncVault.lock(packageURL: syncPackage) }
        delegate.lockSecretsNow(nil)
        XCTAssertEqual(gate.lockState(defaults: defaults), .locked)
        XCTAssertFalse(SecretSyncVault.isUnlocked(for: syncPackage), "Lock Secrets Now must also lock secrets.syncvault")
        XCTAssertFalse(clipboard.hasOutstandingSecret, "Lock Secrets Now must clear SecretClipboard")
        XCTAssertNil(pasteboard.string(forType: .string), "Lock Secrets Now must remove copied secret from pasteboard")
        XCTAssertEqual(ledger.activeCount, 0, "Lock Secrets Now must clear RecentSecretFingerprintLedger")
        XCTAssertFalse(submenu.items.contains { $0.title == lockTitle })

        // Reuse-window expiry also refreshes the submenu automatically.
        gate.authorize(reason: "copy again") { _ in }
        XCTAssertTrue(submenu.items.contains { $0.title == lockTitle })
        now = now.addingTimeInterval(BiometricGate.reuseWindow + 1)
        fireExpiry?()
        XCTAssertEqual(gate.lockState(defaults: defaults), .locked)
        XCTAssertFalse(submenu.items.contains { $0.title == lockTitle })
    }

    func testProtectionPopoverLockNowClearsSecretClipboardAndLedger() throws {
        let suite = "devtype.tests.popover-lock-now.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let stub = StubBiometricAuthenticator(
            availability: .biometry("Touch ID"),
            outcomes: [.authorized]
        )
        let gate = BiometricGate(authenticator: stub, clock: { now }, defaults: defaults)
        let clipboard = SecretClipboard(clock: { now })
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        let ledger = RecentSecretFingerprintLedger(ttl: 900)
        let lockdownCoordinator = SecretSessionLockdownCoordinator(
            biometricGate: gate,
            secretClipboard: clipboard,
            pasteboardBroker: PasteboardBroker(),
            fingerprintLedger: ledger,
            pasteboard: pasteboard
        )
        let vaultCoordinator = SecretVaultOperationCoordinator(
            store: try store(),
            biometricGate: gate,
            defaults: defaults
        )

        var dismissed = false
        let popover = SecretProtectionPopoverController(
            coordinator: vaultCoordinator,
            biometricGate: gate,
            defaults: defaults,
            lockdownCoordinator: lockdownCoordinator,
            onOpenPreferences: {},
            onDismiss: { _ in dismissed = true }
        )
        _ = popover.view

        gate.authorize(reason: "copy secret") { _ in }
        _ = clipboard.copy("popover-lock-secret", clearAfter: 90, pasteboard: pasteboard, broker: nil) { _, _ in }
        ledger.record(secret: "popover-lock-secret")
        let syncPackage = try unlockedSyncVaultPackage(defaults: defaults)
        defer { SecretSyncVault.lock(packageURL: syncPackage) }

        popover.lockNowButtonForTesting.performClick(nil)

        XCTAssertTrue(dismissed)
        XCTAssertEqual(gate.lockState(defaults: defaults), .locked)
        XCTAssertFalse(SecretSyncVault.isUnlocked(for: syncPackage))
        XCTAssertFalse(clipboard.hasOutstandingSecret)
        XCTAssertNil(pasteboard.string(forType: .string))
        XCTAssertEqual(ledger.activeCount, 0)
    }

    func testSecretManagerBottomActionBarWrapsWithoutClippingAtMinimumWidthAndLargeTextScale() throws {
        defer {
            ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(textScale: 1.0))
        }
        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(textScale: 1.5))

        let manager = SecretManagerViewController(
            store: try store(secrets: [SecretModel(title: "Prod API Key")]),
            secretClipboard: SecretClipboard(),
            onCopy: { _ in },
            onRepair: {}
        )
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 740, height: 500),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.minSize = NSSize(width: 740, height: 500)
        window.isReleasedWhenClosed = false
        window.contentViewController = manager
        defer { window.close() }
        _ = manager.view
        manager.view.frame = NSRect(x: 0, y: 0, width: 740, height: 500)
        manager.view.layoutSubtreeIfNeeded()

        let actionBar = try XCTUnwrap(manager.actionBarRowForTesting)
        actionBar.layoutSubtreeIfNeeded()
        XCTAssertEqual(actionBar.arrangedSubviews.count, 8)
        XCTAssertEqual(actionBar.bounds.width, 692, accuracy: 0.5)
        XCTAssertGreaterThanOrEqual(
            actionBar.rowCountForTesting,
            2,
            "Bottom action bar must wrap onto multiple rows at 740pt width and 1.5x text scale"
        )
        for subview in actionBar.arrangedSubviews where !subview.isHidden {
            XCTAssertGreaterThanOrEqual(subview.frame.minX, -0.5)
            XCTAssertLessThanOrEqual(
                subview.frame.maxX,
                actionBar.bounds.width + 0.5,
                "Action bar control must not clip past the 692pt content width"
            )
            XCTAssertLessThanOrEqual(
                subview.frame.maxY,
                actionBar.bounds.height + 0.5,
                "Wrapped action bar control must fit within the action bar height"
            )
        }

        // Key view loop order across the wrapped action buttons remains intact.
        let addBtn = try XCTUnwrap(manager.firstActionButtonForTesting)
        let exportBtn = try XCTUnwrap(manager.exportVaultButtonForTesting)
        let restoreBtn = try XCTUnwrap(manager.restoreVaultButtonForTesting)
        XCTAssertEqual(addBtn.nextKeyView, exportBtn)
        XCTAssertEqual(exportBtn.nextKeyView, restoreBtn)
    }

    func testSingleFlightSecretCopyDeduplicatesPromptsDisablesTriggersAnnouncesAndRestoresFocus() throws {
        let suite = "SecretManagementTests.singleFlightCopy.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let loc = LocalizationManager.shared
        let stub = StubBiometricAuthenticator(availability: .biometry("Touch ID"), outcomes: [])
        let gate = BiometricGate(authenticator: stub, defaults: defaults)

        var announced: [String] = []
        let voCoordinator = VoiceOverAnnouncementCoordinator(
            coalesceInterval: 0.25,
            post: { message, _, _ in announced.append(message) },
            schedule: { _, block in
                block()
                return {}
            }
        )
        let axCoordinator = SecretVaultAccessibilityCoordinator(
            gate: gate,
            loc: loc,
            announcementCoordinator: voCoordinator,
            scheduleExpiry: { _, _ in {} },
            scheduleDeferred: { _, _ in {} }
        )

        var resolveCalls = 0
        var pendingCompletion: ((Result<SecretMenuFlow.CopyPayload, SecretMenuFlow.ResolveFailure>) -> Void)?
        let coordinator = SecretAccessCoordinator(
            gate: gate,
            accessibilityCoordinator: axCoordinator,
            resolver: { _, _, _, _, _, completion in
                resolveCalls += 1
                pendingCompletion = completion
            }
        )

        let secret = SecretModel(title: "Database Password")
        let secretStore = try store(secrets: [secret])
        let manager = SecretManagerViewController(
            store: secretStore,
            biometricGate: gate,
            defaults: defaults,
            secretClipboard: SecretClipboard(),
            secretAccessCoordinator: coordinator,
            vaultAccessibilityCoordinator: axCoordinator,
            onCopy: { selected in
                coordinator.resolve(selected.snippetAdapter) { _ in }
            },
            onRepair: {}
        )
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 740, height: 500),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentViewController = manager
        defer { window.close() }
        _ = manager.view

        manager.tableViewForTesting.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        let copyButton = try XCTUnwrap(manager.copyButtonForTesting)
        let editCopyItem = NSMenuItem(title: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")

        // Focus Copy Secret button, trigger copy, and attempt overlapping Return / Cmd-C / Edit Copy / direct resolve.
        XCTAssertTrue(window.makeFirstResponder(copyButton))
        copyButton.performClick(nil)

        XCTAssertEqual(resolveCalls, 1)
        XCTAssertTrue(coordinator.isResolving)
        XCTAssertFalse(copyButton.isEnabled)
        XCTAssertEqual(copyButton.title, loc.s("secrets.value.authenticating"))
        XCTAssertTrue(manager.isVaultOperationSpinnerActiveForTesting)
        XCTAssertFalse(manager.validateMenuItem(editCopyItem))
        XCTAssertEqual(
            announced.filter { $0 == loc.s("secrets.value.authenticating") }.count,
            1
        )

        // Rapid overlapping triggers must not start a second authentication prompt or announcement.
        copyButton.performClick(nil)
        if let returnEvent = NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            characters: "\r",
            charactersIgnoringModifiers: "\r",
            isARepeat: false,
            keyCode: 36
        ) {
            manager.tableViewForTesting.keyDown(with: returnEvent)
        }
        if let cmdCEvent = NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: .command,
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            characters: "c",
            charactersIgnoringModifiers: "c",
            isARepeat: false,
            keyCode: 8
        ) {
            _ = manager.tableViewForTesting.performKeyEquivalent(with: cmdCEvent)
        }
        manager.copy(nil)
        var duplicateResults: [Result<SecretMenuFlow.CopyPayload, SecretMenuFlow.ResolveFailure>] = []
        let acceptedDuplicate = coordinator.resolve(secret.snippetAdapter) { duplicateResults.append($0) }
        XCTAssertFalse(acceptedDuplicate)
        // The dropped duplicate still completes, silently, instead of vanishing.
        XCTAssertEqual(duplicateResults.count, 1)
        if case .failure(.authenticationCancelled)? = duplicateResults.first {} else {
            XCTFail("a deduplicated secret request must complete with .authenticationCancelled")
        }
        XCTAssertTrue(coordinator.isResolving, "the duplicate's completion must not end the in-flight resolve")
        XCTAssertEqual(resolveCalls, 1)
        XCTAssertEqual(
            announced.filter { $0 == loc.s("secrets.value.authenticating") }.count,
            1
        )

        // Cancellation re-enables controls and restores focus cleanly to Copy Secret.
        pendingCompletion?(.failure(.authenticationCancelled))
        XCTAssertFalse(coordinator.isResolving)
        XCTAssertTrue(copyButton.isEnabled)
        XCTAssertEqual(copyButton.title, loc.s("menu.copySecret"))
        XCTAssertFalse(manager.isVaultOperationSpinnerActiveForTesting)
        XCTAssertTrue(window.firstResponder === copyButton)

        // Focus table, verify Edit -> Copy is enabled, trigger failure, then success.
        XCTAssertTrue(window.makeFirstResponder(manager.tableViewForTesting))
        XCTAssertTrue(manager.validateMenuItem(editCopyItem))
        manager.copy(nil)
        XCTAssertEqual(resolveCalls, 2)
        XCTAssertFalse(manager.validateMenuItem(editCopyItem))
        pendingCompletion?(.failure(.authenticationFailed("Biometry locked out")))
        XCTAssertTrue(copyButton.isEnabled)
        XCTAssertTrue(manager.validateMenuItem(editCopyItem))
        XCTAssertTrue(window.firstResponder === manager.tableViewForTesting)

        manager.copy(nil)
        XCTAssertEqual(resolveCalls, 3)
        pendingCompletion?(.success(.secret("synthetic-secret")))
        XCTAssertFalse(coordinator.isResolving)
        XCTAssertTrue(copyButton.isEnabled)
        XCTAssertTrue(manager.validateMenuItem(editCopyItem))
        XCTAssertTrue(window.firstResponder === manager.tableViewForTesting)
    }

    func testReopeningConfiguredVaultWithHighlightSetupKeepsSetupBannerHiddenAndFocusesTable() throws {
        _ = NSApplication.shared
        let suite = "SecretManagementTests.reopenConfigured.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: SecretPreferences.requireBiometryKey)

        let center = NotificationCenter()
        let checklistStore = OnboardingChecklistStore(defaults: defaults, notificationCenter: center)
        checklistStore.markSecretVaultConfigured()
        let stub = StubBiometricAuthenticator(availability: .biometry("Touch ID"), outcomes: [])
        let gate = BiometricGate(authenticator: stub, defaults: defaults)
        let secretStore = try store(secrets: [SecretModel(title: "Deploy Key")])

        let manager = SecretManagerViewController(
            store: secretStore,
            checklistStore: checklistStore,
            biometricGate: gate,
            defaults: defaults,
            notificationCenter: center,
            secretClipboard: SecretClipboard(),
            highlightSetup: true,
            onCopy: { _ in },
            onRepair: {}
        )
        let window = NSWindow(contentViewController: manager)
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }
        manager.viewDidAppear()

        XCTAssertFalse(
            manager.isSetupBannerVisibleForTesting,
            "Reopening an already-configured vault with highlightSetup must keep setupBanner hidden"
        )
        XCTAssertTrue(window.firstResponder === manager.tableViewForTesting)

        // Calling setHighlightSetup(true) on an existing window must not re-open the banner.
        manager.setHighlightSetup(true)
        XCTAssertFalse(manager.isSetupBannerVisibleForTesting)
    }

    func testReopeningUnconfiguredVaultWithHighlightSetupFocusesActiveSetupButton() throws {
        _ = NSApplication.shared
        let suite = "SecretManagementTests.reopenUnconfigured.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        // 1. Unconfigured, zero secrets, protection off -> setHighlightSetup(true) focuses enableProtectionButton.
        defaults.set(false, forKey: SecretPreferences.requireBiometryKey)
        let centerOff = NotificationCenter()
        let checklistOff = OnboardingChecklistStore(defaults: defaults, notificationCenter: centerOff)
        let gateOff = BiometricGate(
            authenticator: StubBiometricAuthenticator(availability: .biometry("Touch ID"), outcomes: []),
            defaults: defaults
        )
        let managerOff = SecretManagerViewController(
            store: try store(),
            checklistStore: checklistOff,
            biometricGate: gateOff,
            defaults: defaults,
            notificationCenter: centerOff,
            secretClipboard: SecretClipboard(),
            highlightSetup: false,
            onCopy: { _ in },
            onRepair: {}
        )
        let windowOff = NSWindow(contentViewController: managerOff)
        windowOff.makeKeyAndOrderFront(nil)
        defer { windowOff.close() }
        managerOff.viewDidAppear()

        windowOff.makeFirstResponder(managerOff.tableViewForTesting)
        XCTAssertTrue(windowOff.firstResponder === managerOff.tableViewForTesting)

        // highlight: false must refresh banner state without stealing focus.
        managerOff.setHighlightSetup(false)
        XCTAssertTrue(windowOff.firstResponder === managerOff.tableViewForTesting)

        // highlight: true on a visible window must move focus to enableProtectionButton.
        managerOff.setHighlightSetup(true)
        XCTAssertTrue(managerOff.isSetupBannerVisibleForTesting)
        XCTAssertTrue(
            windowOff.firstResponder === managerOff.enableProtectionButtonForTesting,
            "Reopening an unconfigured vault with protection off must focus enableProtectionButton"
        )

        // 2. Unconfigured, zero secrets, protection on -> setHighlightSetup(true) focuses bannerAddSecretButton.
        defaults.set(true, forKey: SecretPreferences.requireBiometryKey)
        let centerOn = NotificationCenter()
        let checklistOn = OnboardingChecklistStore(defaults: defaults, notificationCenter: centerOn)
        let gateOn = BiometricGate(
            authenticator: StubBiometricAuthenticator(availability: .biometry("Touch ID"), outcomes: []),
            defaults: defaults
        )
        let managerOn = SecretManagerViewController(
            store: try store(),
            checklistStore: checklistOn,
            biometricGate: gateOn,
            defaults: defaults,
            notificationCenter: centerOn,
            secretClipboard: SecretClipboard(),
            highlightSetup: false,
            onCopy: { _ in },
            onRepair: {}
        )
        let windowOn = NSWindow(contentViewController: managerOn)
        windowOn.makeKeyAndOrderFront(nil)
        defer { windowOn.close() }
        managerOn.viewDidAppear()

        windowOn.makeFirstResponder(managerOn.tableViewForTesting)
        XCTAssertTrue(windowOn.firstResponder === managerOn.tableViewForTesting)

        managerOn.setHighlightSetup(true)
        XCTAssertTrue(managerOn.isSetupBannerVisibleForTesting)
        XCTAssertTrue(
            windowOn.firstResponder === managerOn.bannerAddSecretButtonForTesting,
            "Reopening an unconfigured vault with protection on must focus bannerAddSecretButton"
        )

        // 3. Existing secrets with protection off -> normal appear focuses table, highlightSetup focuses enableProtectionButton.
        defaults.set(false, forKey: SecretPreferences.requireBiometryKey)
        let centerExisting = NotificationCenter()
        let checklistExisting = OnboardingChecklistStore(defaults: defaults, notificationCenter: centerExisting)
        let gateExisting = BiometricGate(
            authenticator: StubBiometricAuthenticator(availability: .biometry("Touch ID"), outcomes: []),
            defaults: defaults
        )
        let managerExisting = SecretManagerViewController(
            store: try store(secrets: [SecretModel(title: "Deploy Key")]),
            checklistStore: checklistExisting,
            biometricGate: gateExisting,
            defaults: defaults,
            notificationCenter: centerExisting,
            secretClipboard: SecretClipboard(),
            highlightSetup: false,
            onCopy: { _ in },
            onRepair: {}
        )
        let windowExisting = NSWindow(contentViewController: managerExisting)
        windowExisting.makeKeyAndOrderFront(nil)
        defer { windowExisting.close() }
        managerExisting.viewDidAppear()

        XCTAssertTrue(managerExisting.isSetupBannerVisibleForTesting)
        XCTAssertTrue(
            windowExisting.firstResponder === managerExisting.tableViewForTesting,
            "Normal open with existing secrets must keep focus on the secrets table"
        )

        managerExisting.setHighlightSetup(true)
        XCTAssertTrue(
            windowExisting.firstResponder === managerExisting.enableProtectionButtonForTesting,
            "Reopening with highlightSetup when secrets exist and protection is off must focus enableProtectionButton"
        )

        // 4. Closed-window reopen defers focus via pendingHighlightSetup until viewDidAppear and consumes it once.
        windowExisting.makeFirstResponder(managerExisting.tableViewForTesting)
        managerExisting.viewWillDisappear()
        managerExisting.setHighlightSetup(true)
        XCTAssertTrue(windowExisting.firstResponder === managerExisting.tableViewForTesting)

        managerExisting.viewDidAppear()
        XCTAssertTrue(
            windowExisting.firstResponder === managerExisting.enableProtectionButtonForTesting,
            "Deferred highlightSetup must focus enableProtectionButton once the closed window reappears"
        )

        managerExisting.viewWillDisappear()
        managerExisting.viewDidAppear()
        XCTAssertTrue(
            windowExisting.firstResponder === managerExisting.tableViewForTesting,
            "Consumed pendingHighlightSetup must not persist into subsequent normal appearances"
        )
    }

    func testReopeningUnconfiguredVaultWithHighlightSetupRespectsHigherPriorityBannersAndDisabledButton() throws {
        _ = NSApplication.shared
        let suite = "SecretManagementTests.reopenGuardrails.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(false, forKey: SecretPreferences.requireBiometryKey)

        let center = NotificationCenter()
        let checklist = OnboardingChecklistStore(defaults: defaults, notificationCenter: center)
        let gate = BiometricGate(
            authenticator: StubBiometricAuthenticator(availability: .biometry("Touch ID"), outcomes: []),
            defaults: defaults
        )
        let secretStore = SecretStore(backing: InMemorySecretBackingStore())
        let monitor = VaultHealthMonitor(store: secretStore)
        let manager = SecretManagerViewController(
            store: try store(),
            secretStore: secretStore,
            checklistStore: checklist,
            biometricGate: gate,
            defaults: defaults,
            notificationCenter: center,
            secretClipboard: SecretClipboard(),
            vaultMonitor: monitor,
            highlightSetup: false,
            onCopy: { _ in },
            onRepair: {}
        )
        let window = NSWindow(contentViewController: manager)
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }
        manager.viewDidAppear()

        // 1. Disabled enableProtectionButton (e.g. during a vault operation) must not steal focus.
        window.makeFirstResponder(manager.tableViewForTesting)
        manager.enableProtectionButtonForTesting.isEnabled = false
        manager.setHighlightSetup(true)
        XCTAssertTrue(
            window.firstResponder === manager.tableViewForTesting,
            "Disabled enableProtectionButton must not steal focus during a vault operation"
        )
        manager.enableProtectionButtonForTesting.isEnabled = true

        // 2. Higher-priority keyEpochBanner suppresses setupBanner and leaves focus intact.
        manager.refreshVaultHealthBanner(health: .vaultKeyMissing(sealedCount: 1))
        XCTAssertTrue(manager.isKeyEpochBannerVisibleForTesting)
        XCTAssertFalse(manager.isSetupBannerVisibleForTesting)
        window.makeFirstResponder(manager.tableViewForTesting)
        manager.setHighlightSetup(true)
        XCTAssertFalse(manager.isSetupBannerVisibleForTesting)
        XCTAssertTrue(
            window.firstResponder === manager.tableViewForTesting,
            "setHighlightSetup(true) must not steal focus when keyEpochBanner outranks setupBanner"
        )

        // 3. Higher-priority vaultBanner suppresses setupBanner and leaves focus intact.
        manager.refreshVaultHealthBanner(health: .healthy)
        monitor.applySnapshotForTesting(
            VaultHealthSnapshot(vaultKeyACLMismatch: true, totalAccountsNeedingAuthorization: 1)
        )
        XCTAssertTrue(manager.isVaultBannerVisibleForTesting)
        XCTAssertFalse(manager.isSetupBannerVisibleForTesting)
        window.makeFirstResponder(manager.tableViewForTesting)
        manager.setHighlightSetup(true)
        XCTAssertFalse(manager.isSetupBannerVisibleForTesting)
        XCTAssertTrue(
            window.firstResponder === manager.tableViewForTesting,
            "setHighlightSetup(true) must not steal focus when vaultBanner outranks setupBanner"
        )
    }

    func testUnconfiguredEmptyVaultFocusesActiveSetupButtonOnAppearAndRespectsHigherPriorityBanners() throws {
        _ = NSApplication.shared
        let suite = "SecretManagementTests.initialFocus.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        // 1. Unconfigured, zero secrets, Touch ID off -> focuses enableProtectionButton.
        defaults.set(false, forKey: SecretPreferences.requireBiometryKey)
        let center1 = NotificationCenter()
        let checklist1 = OnboardingChecklistStore(defaults: defaults, notificationCenter: center1)
        let gate1 = BiometricGate(
            authenticator: StubBiometricAuthenticator(availability: .biometry("Touch ID"), outcomes: []),
            defaults: defaults
        )
        let manager1 = SecretManagerViewController(
            store: try store(),
            checklistStore: checklist1,
            biometricGate: gate1,
            defaults: defaults,
            notificationCenter: center1,
            secretClipboard: SecretClipboard(),
            highlightSetup: true,
            onCopy: { _ in },
            onRepair: {}
        )
        let window1 = NSWindow(contentViewController: manager1)
        window1.makeKeyAndOrderFront(nil)
        defer { window1.close() }
        manager1.viewDidAppear()

        XCTAssertTrue(manager1.isSetupBannerVisibleForTesting)
        XCTAssertTrue(
            window1.firstResponder === manager1.enableProtectionButtonForTesting,
            "Empty unconfigured vault with Touch ID off must focus enableProtectionButton on appear"
        )

        // 2. Unconfigured, zero secrets, Touch ID already on -> focuses bannerAddSecretButton.
        defaults.set(true, forKey: SecretPreferences.requireBiometryKey)
        let center2 = NotificationCenter()
        let checklist2 = OnboardingChecklistStore(defaults: defaults, notificationCenter: center2)
        let gate2 = BiometricGate(
            authenticator: StubBiometricAuthenticator(availability: .biometry("Touch ID"), outcomes: []),
            defaults: defaults
        )
        let manager2 = SecretManagerViewController(
            store: try store(),
            checklistStore: checklist2,
            biometricGate: gate2,
            defaults: defaults,
            notificationCenter: center2,
            secretClipboard: SecretClipboard(),
            highlightSetup: true,
            onCopy: { _ in },
            onRepair: {}
        )
        let window2 = NSWindow(contentViewController: manager2)
        window2.makeKeyAndOrderFront(nil)
        defer { window2.close() }
        manager2.viewDidAppear()

        XCTAssertTrue(manager2.isSetupBannerVisibleForTesting)
        XCTAssertTrue(
            window2.firstResponder === manager2.bannerAddSecretButtonForTesting,
            "Empty unconfigured vault with protection satisfied must focus bannerAddSecretButton on appear"
        )

        // 3. Higher-priority keyEpochBanner suppresses setupBanner and leaves table focus intact.
        manager2.refreshVaultHealthBanner(health: .vaultKeyMissing(sealedCount: 1))
        XCTAssertTrue(manager2.isKeyEpochBannerVisibleForTesting)
        XCTAssertFalse(
            manager2.isSetupBannerVisibleForTesting,
            "keyEpochBanner must outrank setupBanner"
        )
    }

}
