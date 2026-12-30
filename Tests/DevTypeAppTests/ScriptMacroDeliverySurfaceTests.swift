import ExpanderEngine
import Foundation
import XCTest
@testable import DevTypeAppCore

final class ScriptMacroDeliverySurfaceTests: XCTestCase {

    private final class TestBox<Value>: @unchecked Sendable {
        private let lock = NSLock()
        private var storage: Value

        init(_ value: Value) {
            storage = value
        }

        var value: Value {
            get {
                lock.lock()
                defer { lock.unlock() }
                return storage
            }
            set {
                lock.lock()
                defer { lock.unlock() }
                storage = newValue
            }
        }
    }

    private func makeTempDir(_ prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    private func makeCoordinator(
        tempDir: URL,
        enabled: Bool = true,
        secureInput: @escaping @Sendable () -> Bool = { false },
        commandExecutor: ScriptMacroExecutionCoordinator.CommandExecutor? = nil
    ) throws -> (coordinator: ScriptMacroExecutionCoordinator, ledger: ScriptTrustLedger, defaults: UserDefaults) {
        let ledger = ScriptTrustLedger(fileURL: tempDir.appendingPathComponent("ledger.json"))
        let suiteName = "com.devtype.tests.delivery.scripts.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        addTeardownBlock { defaults.removePersistentDomain(forName: suiteName) }
        ScriptMacroPreferences.setEnabled(enabled, defaults: defaults)
        let coordinator = ScriptMacroExecutionCoordinator(
            trustLedger: ledger,
            defaults: defaults,
            isSecureInputActive: secureInput,
            commandExecutor: commandExecutor ?? ScriptMacroExecutionCoordinator.defaultCommandExecutor
        )
        return (coordinator, ledger, defaults)
    }

    // MARK: - Inline Search Script Expansion

    func testInlineSearchExpandsApprovedSearchOnlyScriptSnippetDirectly() throws {
        let dir = try makeTempDir("inline-search-direct")
        let (coordinator, ledger, _) = try makeCoordinator(tempDir: dir)
        let snippet = SnippetModel(
            title: "Search-Only Shell",
            triggerKeyword: "",
            replacementText: "TE=%shell:printf ok-te% M={{script:printf ok-mu}}"
        )
        try ledger.approve(snippetID: snippet.id, content: snippet.replacementText)

        let delegate = AppDelegate()
        delegate.scriptExecutionCoordinator = coordinator

        let deliveredExp = expectation(description: "inline search delivers expanded script output")
        var deliveredText: String?
        var deliveryPerformerCalled = false
        var observedToasts: [String] = []

        delegate.scriptMacroToastPresenter = { message, _ in
            observedToasts.append(message)
        }
        delegate.onSearchExpansionPreparedForDelivery = { _, resolved in
            deliveredText = resolved.text
        }
        delegate.searchExpansionDeliveryPerformer = { _, allowInitialThirdApp, _, _, _ in
            deliveryPerformerCalled = true
            XCTAssertFalse(allowInitialThirdApp)
            deliveredExp.fulfill()
        }

        delegate.expandFromSearch(snippet, sourceApp: nil)
        waitForExpectations(timeout: 5)

        XCTAssertTrue(deliveryPerformerCalled)
        XCTAssertEqual(deliveredText, "TE=ok-te M=ok-mu")
        XCTAssertTrue(observedToasts.isEmpty)
    }

    func testInlineSearchPresentsFillInFirstAndExecutesOnlyActiveBranch() throws {
        let dir = try makeTempDir("inline-search-fillin")
        let executedCommands = TestBox<[ScriptCommandDescriptor]>([])
        let capturedFillInputs = TestBox<[String: String]>([:])
        let (coordinator, ledger, _) = try makeCoordinator(
            tempDir: dir,
            commandExecutor: { commands, timeout, fillInputs, completion in
                executedCommands.value = commands
                capturedFillInputs.value = fillInputs
                ScriptMacroRunner.resolveAllAsync(
                    commands: commands,
                    timeout: timeout,
                    fillInputs: fillInputs,
                    completion: completion
                )
            }
        )

        let template = "%filltext:name=Env:default=dev% "
            + "%fillcond:name=Action:default=Deploy%"
            + "%fillbranch:Deploy%Deploy: {{shell:printf 'env=%s' \"$DEVTYPE_FILL_ENV\"}}"
            + "%fillbranch:Audit%Audit: {{shell:printf 'audit-only'}}"
            + "%fillcondend%"
        let snippet = SnippetModel(title: "Deploy Helper", triggerKeyword: "", replacementText: template)
        try ledger.approve(snippetID: snippet.id, content: template)

        let delegate = AppDelegate()
        delegate.scriptExecutionCoordinator = coordinator

        let deliveredExp = expectation(description: "post-Fill-In inline search delivers script output")
        var fillInPresented = false
        var deliveredText: String?
        var observedAllowInitialThirdApp: Bool?

        delegate.searchFillInPresenter = { _, fields, _, _, completion in
            fillInPresented = true
            XCTAssertEqual(fields.count, 2)
            // Submit values selecting Deploy branch with Env=prod.
            completion([0: "prod", 1: "Deploy"])
        }
        delegate.onSearchExpansionPreparedForDelivery = { _, resolved in
            deliveredText = resolved.text
        }
        delegate.searchExpansionDeliveryPerformer = { _, allowInitialThirdApp, _, _, _ in
            observedAllowInitialThirdApp = allowInitialThirdApp
            deliveredExp.fulfill()
        }

        delegate.expandFromSearch(snippet, sourceApp: nil)
        waitForExpectations(timeout: 5)

        XCTAssertTrue(fillInPresented)
        XCTAssertEqual(deliveredText, "prod Deploy: env=prod")
        XCTAssertEqual(observedAllowInitialThirdApp, true)
        XCTAssertEqual(
            executedCommands.value,
            [ScriptCommandDescriptor(kind: .shell, command: "printf 'env=%s' \"$DEVTYPE_FILL_ENV\"", syntax: .mustache)]
        )
        XCTAssertEqual(capturedFillInputs.value["Env"], "prod")
        XCTAssertEqual(capturedFillInputs.value["Action"], "Deploy")
    }

    func testInlineSearchRefusesUnapprovedDisabledAndSecureInputWithoutSpawning() throws {
        let dir = try makeTempDir("inline-search-refuse")
        let spawnCount = TestBox(0)
        let secureInput = TestBox(false)

        let (coordinator, ledger, defaults) = try makeCoordinator(
            tempDir: dir,
            enabled: false,
            secureInput: { secureInput.value },
            commandExecutor: { _, _, _, completion in
                spawnCount.value += 1
                completion(.success([:]))
            }
        )

        let snippet = SnippetModel(title: "Blocked", triggerKeyword: "", replacementText: "{{shell:echo nope}}")
        let delegate = AppDelegate()
        delegate.scriptExecutionCoordinator = coordinator

        var toasts: [String] = []
        var deliveryCount = 0
        delegate.scriptMacroToastPresenter = { message, _ in toasts.append(message) }
        delegate.searchExpansionDeliveryPerformer = { _, _, _, _, _ in deliveryCount += 1 }

        // 1. Globally disabled.
        delegate.expandFromSearch(snippet, sourceApp: nil)
        XCTAssertEqual(toasts.count, 1)
        XCTAssertEqual(deliveryCount, 0)

        // 2. Enabled globally but unapproved.
        ScriptMacroPreferences.setEnabled(true, defaults: defaults)
        delegate.expandFromSearch(snippet, sourceApp: nil)
        XCTAssertEqual(toasts.count, 2)
        XCTAssertEqual(deliveryCount, 0)

        // 3. Approved, but Secure Input is active.
        try ledger.approve(snippetID: snippet.id, content: snippet.replacementText)
        secureInput.value = true
        delegate.expandFromSearch(snippet, sourceApp: nil)
        XCTAssertEqual(toasts.count, 3)
        XCTAssertEqual(deliveryCount, 0)

        XCTAssertEqual(spawnCount.value, 0, "Blocked script snippets must never spawn any subprocess")
    }

    func testInlineSearchCancelsStaleAsyncScriptWhenSelectionGenerationAdvances() throws {
        let dir = try makeTempDir("inline-search-cancel")
        typealias Completion = @Sendable (Result<[ScriptCommandDescriptor: String], ScriptExecutionFailure>) -> Void
        let pendingCompletion = TestBox<Completion?>(nil)
        let (coordinator, ledger, _) = try makeCoordinator(
            tempDir: dir,
            commandExecutor: { _, _, _, completion in
                pendingCompletion.value = completion
            }
        )

        let snippet = SnippetModel(title: "Slow Script", triggerKeyword: "", replacementText: "{{shell:echo slow}}")
        try ledger.approve(snippetID: snippet.id, content: snippet.replacementText)

        let delegate = AppDelegate()
        delegate.scriptExecutionCoordinator = coordinator

        var deliveredCount = 0
        delegate.searchExpansionDeliveryPerformer = { _, _, _, _, _ in
            deliveredCount += 1
        }

        delegate.expandFromSearch(snippet, sourceApp: nil)
        XCTAssertNotNil(pendingCompletion.value)

        // Simulate a newer Inline Search pick advancing searchSelectionGeneration before completion.
        delegate.searchSelectionGeneration &+= 1
        let command = ScriptCommandDescriptor(kind: .shell, command: "echo slow", syntax: .mustache)
        pendingCompletion.value?(.success([command: "stale-output"]))

        let drainExp = expectation(description: "drain main queue")
        DispatchQueue.main.async { drainExp.fulfill() }
        waitForExpectations(timeout: 2)

        XCTAssertEqual(deliveredCount, 0, "Superseded async script completion must not inject")
    }

    // MARK: - Menu Copy Script Resolution

    func testMenuCopyResolvesApprovedScriptSnippetDirectAndPostFillIn() throws {
        let dir = try makeTempDir("menu-copy-scripts")
        let (coordinator, ledger, _) = try makeCoordinator(tempDir: dir)

        // 1. Direct search-only snippet (Mustache + TextExpander).
        let directSnippet = SnippetModel(
            title: "Direct Copy",
            triggerKeyword: "",
            replacementText: "A=%shell:printf one% B={{script:printf two}}"
        )
        try ledger.approve(snippetID: directSnippet.id, content: directSnippet.replacementText)

        let directExp = expectation(description: "direct menu copy resolves")
        var directResult: Result<SecretMenuFlow.CopyPayload, SecretMenuFlow.ResolveFailure>?
        SecretMenuFlow.resolve(
            directSnippet,
            preferenceEnabled: false,
            scriptCoordinator: coordinator
        ) { result in
            XCTAssertTrue(Thread.isMainThread)
            directResult = result
            directExp.fulfill()
        }
        waitForExpectations(timeout: 5)
        XCTAssertEqual(directResult, .success(.plainText("A=one B=two")))

        // 2. Snippet with fill-in fields + conditional script returns .needsFillIn first, then resolves.
        let template = "%filltext:name=Target:default=world% "
            + "%fillcond:name=Kind:default=Greet%"
            + "%fillbranch:Greet%{{shell:printf 'hello-%s' \"$DEVTYPE_FILL_TARGET\"}}"
            + "%fillbranch:Plain%No script"
            + "%fillcondend%"
        let fillSnippet = SnippetModel(title: "Fill Copy", triggerKeyword: "", replacementText: template)
        try ledger.approve(snippetID: fillSnippet.id, content: template)

        let firstExp = expectation(description: "fill-in copy asks for fields first")
        var firstResult: Result<SecretMenuFlow.CopyPayload, SecretMenuFlow.ResolveFailure>?
        SecretMenuFlow.resolve(
            fillSnippet,
            preferenceEnabled: false,
            scriptCoordinator: coordinator
        ) { result in
            firstResult = result
            firstExp.fulfill()
        }
        waitForExpectations(timeout: 5)
        guard case .failure(.needsFillIn(let fields)) = firstResult else {
            return XCTFail("Expected .needsFillIn, got \(String(describing: firstResult))")
        }
        XCTAssertEqual(fields.count, 2)

        let secondExp = expectation(description: "post-Fill-In copy executes active branch")
        var secondResult: Result<SecretMenuFlow.CopyPayload, SecretMenuFlow.ResolveFailure>?
        SecretMenuFlow.resolve(
            fillSnippet,
            preferenceEnabled: false,
            fillValues: [0: "devtype", 1: "Greet"],
            scriptCoordinator: coordinator
        ) { result in
            secondResult = result
            secondExp.fulfill()
        }
        waitForExpectations(timeout: 5)
        XCTAssertEqual(secondResult, .success(.plainText("devtype hello-devtype")))
    }

    func testMenuCopyRejectsStaleSnippetEditedOrDisabledDuringAsyncScript() throws {
        let dir = try makeTempDir("menu-copy-stale")
        let libraryURL = dir.appendingPathComponent("library.json")
        let snippet = SnippetModel(
            title: "Mutable Script",
            triggerKeyword: "",
            replacementText: "Val: {{shell:echo v1}}"
        )
        let library = SnippetStore(fileURL: libraryURL)
        _ = library.saveGroups([SnippetGroup(name: "General", snippets: [snippet])])

        typealias Completion = @Sendable (Result<[ScriptCommandDescriptor: String], ScriptExecutionFailure>) -> Void
        let pendingCompletion = TestBox<Completion?>(nil)
        let (coordinator, ledger, _) = try makeCoordinator(
            tempDir: dir,
            commandExecutor: { _, _, _, completion in
                pendingCompletion.value = completion
            }
        )
        try ledger.approve(snippetID: snippet.id, content: snippet.replacementText)

        let exp = expectation(description: "stale snippet rejected with .selectionChanged")
        var observedResult: Result<SecretMenuFlow.CopyPayload, SecretMenuFlow.ResolveFailure>?
        SecretMenuFlow.resolve(
            snippet,
            libraryStore: library,
            preferenceEnabled: false,
            scriptCoordinator: coordinator
        ) { result in
            observedResult = result
            exp.fulfill()
        }
        XCTAssertNotNil(pendingCompletion.value)

        // Disable the snippet in the library while the script is still running.
        var disabled = snippet
        disabled.enabled = false
        _ = library.saveGroups([SnippetGroup(name: "General", snippets: [disabled])])

        let command = ScriptCommandDescriptor(kind: .shell, command: "echo v1", syntax: .mustache)
        pendingCompletion.value?(.success([command: "v1"]))
        waitForExpectations(timeout: 5)

        XCTAssertEqual(observedResult, .failure(.selectionChanged))
    }

    func testMenuCopyResolveForCopySupportsPreResolvedScriptResolverAndSecretsBypassScripts() throws {
        let snippet = SnippetModel(
            title: "Sync Pre-Resolved",
            triggerKeyword: "",
            replacementText: "Sync: {{shell:echo hi}}"
        )
        let command = ScriptCommandDescriptor(kind: .shell, command: "echo hi", syntax: .mustache)
        let env = ScriptMacroExecutionCoordinator.environment(
            from: .default,
            resolvedOutputs: [command: "hi-sync"]
        )
        let context = MacroRenderContext(clipboardText: "", environment: env)
        let syncResult = SecretMenuFlow.resolveForCopy(snippet, renderContext: context)
        XCTAssertEqual(syncResult, .success(.plainText("Sync: hi-sync")))

        // Secret snippets keep Touch ID gating and verbatim keychain delivery, never invoking scripts.
        let dir = try makeTempDir("menu-copy-secret")
        let libraryURL = dir.appendingPathComponent("library.json")
        let secret = SnippetModel(
            title: "Secret Literal",
            triggerKeyword: ";sec",
            replacementText: "",
            isSecret: true
        )
        try JSONEncoder().encode(SnippetDocument(snippets: [secret])).write(to: libraryURL)
        let library = SnippetStore(fileURL: libraryURL)
        let secretStore = SecretStore(backing: InMemorySecretBackingStore())
        let literalValue = "pass_{{shell:echo never}}"
        XCTAssertNoThrow(try secretStore.store(literalValue, for: secret.id).get())

        let scriptCalled = TestBox(false)
        let (coordinator, _, _) = try makeCoordinator(
            tempDir: dir,
            commandExecutor: { _, _, _, completion in
                scriptCalled.value = true
                completion(.success([:]))
            }
        )
        let gate = BiometricGate(authenticator: StubBiometricAuthenticator(outcomes: [.authorized]))
        let secretExp = expectation(description: "secret delivered verbatim through biometric gate")
        var secretResult: Result<SecretMenuFlow.CopyPayload, SecretMenuFlow.ResolveFailure>?
        SecretMenuFlow.resolve(
            secret,
            secretStore: secretStore,
            libraryStore: library,
            gate: gate,
            preferenceEnabled: true,
            pendingMigration: { [] },
            scriptCoordinator: coordinator,
            completion: { result in
                secretResult = result
                secretExp.fulfill()
            }
        )
        waitForExpectations(timeout: 5)

        XCTAssertEqual(secretResult, .success(.secret(literalValue)))
        XCTAssertFalse(scriptCalled.value, "Secret snippets must never run through ScriptMacroExecutionCoordinator")
    }
}
