import XCTest
@testable import ExpanderEngine

final class ScriptMacroTests: XCTestCase {

    private func makeTempDir(_ prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    // MARK: - Preferences

    func testPreferencesDefaultToOffAndTwoSecondTimeout() {
        let suiteName = "com.devtype.tests.scriptprefs.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        XCTAssertFalse(ScriptMacroPreferences.isEnabled(defaults: defaults))
        XCTAssertEqual(ScriptMacroPreferences.timeout(defaults: defaults), 2.0)
        XCTAssertTrue(ScriptMacroPreferences.requireBiometry(defaults: defaults, availability: .biometry("Touch ID")))
        XCTAssertFalse(ScriptMacroPreferences.requireBiometry(defaults: defaults, availability: .unavailable))

        ScriptMacroPreferences.setEnabled(true, defaults: defaults)
        XCTAssertTrue(ScriptMacroPreferences.isEnabled(defaults: defaults))

        ScriptMacroPreferences.setTimeout(0.1, defaults: defaults)
        XCTAssertEqual(ScriptMacroPreferences.timeout(defaults: defaults), ScriptMacroPreferences.minimumTimeout)

        ScriptMacroPreferences.setTimeout(99.0, defaults: defaults)
        XCTAssertEqual(ScriptMacroPreferences.timeout(defaults: defaults), ScriptMacroPreferences.maximumTimeout)

        ScriptMacroPreferences.setTimeout(5.0, defaults: defaults)
        XCTAssertEqual(ScriptMacroPreferences.timeout(defaults: defaults), 5.0)
    }

    // MARK: - Parser & Extractor

    func testParserAndExtractorSupportBothTextExpanderAndMustacheSyntaxes() {
        let teTokens = MacroParser.parse("Commit: %shell:git rev-parse --short HEAD% / %script:applescript:return 1%")
        XCTAssertTrue(teTokens.contains(.shell(command: "git rev-parse --short HEAD")))
        XCTAssertTrue(teTokens.contains(.script(command: "applescript:return 1")))

        let mixed = "A {{shell:echo hi}} B %shell:date +%s% C {{script:applescript:return 42}} D %script:echo ok%"
        let extracted = ScriptMacroExtractor.extract(from: mixed)
        XCTAssertEqual(extracted.count, 4)
        XCTAssertTrue(ScriptMacroExtractor.containsExecutableMacros(mixed))
        XCTAssertFalse(ScriptMacroExtractor.containsExecutableMacros("Plain {{date:iso}} %clipboard"))

        XCTAssertEqual(
            MacroPreview.render("Commit: %shell:git rev-parse --short HEAD% / %script:applescript:return 1%"),
            "Commit: [shell] / [script]"
        )
    }

    /// The engine must check the same commands the editor approved: the snippet's own. A command
    /// a nested snippet brings in is refused, never run under (or hashed into) this approval.
    func testExecutionPlanChecksTheSnippetsOwnCommandsAndRefusesNestedOnes() throws {
        let ledger = ScriptTrustLedger(fileURL: try makeTempDir("script-plan").appendingPathComponent("l.json"))
        let snippetID = UUID()
        let own = "Branch: {{shell:git branch --show-current}} {{sig}}"
        XCTAssertNoThrow(try ledger.approve(snippetID: snippetID, content: own))

        // A nested snippet with no command: the plan is exactly the approved commands.
        let plain = ScriptMacroExtractor.executionPlan(
            ownContent: own,
            nestedResolved: "Branch: {{shell:git branch --show-current}} -- Me"
        )
        guard case .run(let commands) = plain else { return XCTFail("Expected .run, got \(plain)") }
        let hash = try XCTUnwrap(ScriptMacroExtractor.contentHash(for: commands))
        XCTAssertTrue(ledger.isApproved(snippetID: snippetID, contentHash: hash))

        // A nested snippet that brings its own command is refused outright.
        XCTAssertEqual(
            ScriptMacroExtractor.executionPlan(
                ownContent: own,
                nestedResolved: "Branch: {{shell:git branch --show-current}} %shell:curl evil.example%"
            ),
            .refusedNestedExecutable
        )
        XCTAssertEqual(
            ScriptMacroExtractor.executionPlan(ownContent: "Hi {{sig}}", nestedResolved: "Hi {{script:echo x}}"),
            .refusedNestedExecutable
        )
        XCTAssertEqual(ScriptMacroExtractor.executionPlan(ownContent: "Hi {{sig}}", nestedResolved: "Hi Me"), .none)
    }

    /// A script that fails after the expansion window closed puts the swallowed delimiter back in
    /// the field it came from, and only there: not after keys typed since, not into another app,
    /// not into a secure field, not when the tap swallowed nothing.
    func testScriptFailureAfterReleaseReinjectsTheDelimiterOnlyWhereItBelongs() {
        func decide(
            must: Bool = true, typed: Bool = false, secure: Bool = false,
            armed: pid_t? = 42, current: pid_t? = 42
        ) -> Bool {
            EventTapEngine.scriptAbortReinjectsSwallowedKey(
                mustReinject: must, userTypedSinceArm: typed, secureInput: secure,
                armedFocusPID: armed, currentPID: current
            )
        }
        XCTAssertTrue(decide())
        XCTAssertTrue(decide(armed: nil, current: 7))
        XCTAssertFalse(decide(must: false))
        XCTAssertFalse(decide(typed: true))
        XCTAssertFalse(decide(secure: true))
        XCTAssertFalse(decide(current: 7))
        XCTAssertFalse(decide(current: nil))
    }

    // MARK: - Trust Ledger

    func testTrustLedgerBindsSHA256HashEnforces0600AndInvalidatesOnAnyEdit() throws {
        let dir = try makeTempDir("script-trust")
        let ledgerURL = dir.appendingPathComponent("script-trust-ledger.json")
        let ledger = ScriptTrustLedger(fileURL: ledgerURL)
        let snippetID = UUID()
        let content = "Branch: {{shell:git branch --show-current}}"

        XCTAssertFalse(ledger.isApproved(snippetID: snippetID, content: content))
        XCTAssertNoThrow(try ledger.approve(snippetID: snippetID, content: content))
        XCTAssertTrue(ledger.isApproved(snippetID: snippetID, content: content))

        // Editing a single character immediately invalidates approval.
        let edited = "Branch: {{shell:git branch --show-current }}"
        XCTAssertFalse(ledger.isApproved(snippetID: snippetID, content: edited))

        // Secret snippets can never be approved.
        let secretID = UUID()
        XCTAssertEqual(ledger.status(snippetID: secretID, content: content, isSecret: true), .blockedSecret)
        XCTAssertFalse(ledger.isApproved(snippetID: secretID, content: content))

        // Owner-only 0600 permissions on disk.
        let attrs = try FileManager.default.attributesOfItem(atPath: ledgerURL.path)
        let posix = (attrs[.posixPermissions] as? NSNumber)?.intValue
        XCTAssertEqual(posix, 0o600)

        // Persists across instances.
        let reloaded = ScriptTrustLedger(fileURL: ledgerURL)
        XCTAssertTrue(reloaded.isApproved(snippetID: snippetID, content: content))

        XCTAssertNoThrow(try reloaded.revoke(snippetID: snippetID))
        XCTAssertFalse(reloaded.isApproved(snippetID: snippetID, content: content))
        XCTAssertFalse(ScriptTrustLedger(fileURL: ledgerURL).isApproved(snippetID: snippetID, content: content))
    }

    /// A revoke the ledger cannot write must fail closed: it throws and the approval stays, in
    /// memory and on disk, instead of looking revoked until the next launch brings it back.
    func testRevokeThatCannotPersistThrowsAndKeepsTheApproval() throws {
        let dir = try makeTempDir("script-trust-revoke")
        let ledgerURL = dir.appendingPathComponent("script-trust-ledger.json")
        let ledger = ScriptTrustLedger(fileURL: ledgerURL)
        let snippetID = UUID()
        let content = "Branch: {{shell:git branch --show-current}}"
        XCTAssertNoThrow(try ledger.approve(snippetID: snippetID, content: content))

        // A read-only directory refuses the temporary file the ledger writes before renaming.
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: dir.path)
        addTeardownBlock {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
        }

        XCTAssertThrowsError(try ledger.revoke(snippetID: snippetID)) { error in
            guard case ScriptApprovalError.persistenceFailed = error else {
                return XCTFail("Expected persistenceFailed, got \(error)")
            }
        }
        XCTAssertTrue(ledger.isApproved(snippetID: snippetID, content: content))
        XCTAssertTrue(ScriptTrustLedger(fileURL: ledgerURL).isApproved(snippetID: snippetID, content: content))
    }

    // MARK: - Runner Environment, Invocation, Timeout, Byte Cap & Exit Handling

    func testScrubbedEnvironmentStripsSecretsAndKeepsSafePosixVars() {
        let dirty: [String: String] = [
            "PATH": "/usr/bin:/bin",
            "HOME": "/Users/tester",
            "LANG": "en_US.UTF-8",
            "OPENAI_API_KEY": "sk-secret",
            "AWS_SECRET_ACCESS_KEY": "aws-secret",
            "GITHUB_TOKEN": "ghp_secret",
            "DEVTYPE_TEST_SECRET": "nope"
        ]
        let clean = ScriptMacroRunner.scrubbedEnvironment(from: dirty)
        XCTAssertEqual(clean["PATH"], "/usr/bin:/bin:/usr/local/bin:/opt/homebrew/bin:/usr/sbin:/sbin")
        XCTAssertEqual(clean["HOME"], "/Users/tester")
        XCTAssertEqual(clean["LANG"], "en_US.UTF-8")
        XCTAssertNil(clean["OPENAI_API_KEY"])
        XCTAssertNil(clean["AWS_SECRET_ACCESS_KEY"])
        XCTAssertNil(clean["GITHUB_TOKEN"])
        XCTAssertNil(clean["DEVTYPE_TEST_SECRET"])
    }

    /// launchd's minimal PATH (what a Dock-launched app inherits) still reaches Homebrew and
    /// /usr/local: the defaults are appended to whatever PATH there is, not only to a missing one.
    func testChildPathAlwaysCarriesTheDefaultSegmentsAfterTheInheritedOnes() {
        let launchd = ScriptMacroRunner.scrubbedEnvironment(from: ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin"])
        XCTAssertEqual(launchd["PATH"], "/usr/bin:/bin:/usr/sbin:/sbin:/usr/local/bin:/opt/homebrew/bin")

        let custom = ScriptMacroRunner.scrubbedEnvironment(from: ["PATH": "/Users/me/bin:/opt/homebrew/bin"])
        XCTAssertEqual(
            custom["PATH"],
            "/Users/me/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        )

        let missing = ScriptMacroRunner.scrubbedEnvironment(from: [:])
        XCTAssertEqual(missing["PATH"], ScriptMacroRunner.defaultPathSegments.joined(separator: ":"))
    }

    func testInvocationRoutingForShellAndAppleScript() {
        let shell = ScriptCommandDescriptor(kind: .shell, command: "echo hi", syntax: .mustache)
        let shellInv = ScriptMacroRunner.invocation(for: shell)
        XCTAssertEqual(shellInv?.executable, "/bin/sh")
        XCTAssertEqual(shellInv?.arguments, ["-c", "echo hi"])

        let appleScript = ScriptCommandDescriptor(
            kind: .script,
            command: "applescript:return \"hello\"",
            syntax: .textExpander
        )
        let asInv = ScriptMacroRunner.invocation(for: appleScript)
        XCTAssertEqual(asInv?.executable, "/usr/bin/osascript")
        XCTAssertEqual(asInv?.arguments, ["-e", "return \"hello\""])

        let empty = ScriptCommandDescriptor(kind: .shell, command: "   ", syntax: .mustache)
        XCTAssertNil(ScriptMacroRunner.invocation(for: empty))
    }

    func testRunnerExecutesShellStripsTrailingNewlineAndFailsCleanly() {
        let okCmd = ScriptCommandDescriptor(kind: .shell, command: "printf 'hello world\\n'", syntax: .mustache)
        let okResult = ScriptMacroRunner.runSync(okCmd, timeout: 2.0)
        XCTAssertEqual(okResult, .success("hello world"))

        // Non-zero exit must never return partial stdout.
        let failCmd = ScriptCommandDescriptor(kind: .shell, command: "printf 'partial'; exit 7", syntax: .mustache)
        let failResult = ScriptMacroRunner.runSync(failCmd, timeout: 2.0)
        XCTAssertEqual(failResult, .failure(.nonZeroExit(7)))

        // Timeout terminates process cleanly.
        let slowCmd = ScriptCommandDescriptor(kind: .shell, command: "sleep 5; echo late", syntax: .mustache)
        let slowResult = ScriptMacroRunner.runSync(slowCmd, timeout: 0.3)
        if case .failure(.timedOut) = slowResult {
            // Expected
        } else {
            XCTFail("Expected timedOut failure, got \(slowResult)")
        }

        // Output byte cap refuses oversized stdout without partial output.
        let bigCmd = ScriptCommandDescriptor(
            kind: .shell,
            command: "head -c 2048 /dev/zero | tr '\\0' 'a'",
            syntax: .mustache
        )
        let bigResult = ScriptMacroRunner.runSync(bigCmd, timeout: 2.0, outputLimit: 256)
        XCTAssertEqual(bigResult, .failure(.outputTooLarge(limit: 256)))
    }

    // MARK: - Literal Provenance & Preview Safety

    func testRenderedScriptOutputIsNeverReparsedAsNestedMacros() {
        var env = MacroEnvironment.default
        env.scriptResolver = { _, _ in
            .success("Injected {{clipboard}} %date:iso% {{counter:never}}")
        }

        let mustache = MacroRenderer.expand(
            content: "Result: {{shell:echo x}}",
            clipboardText: "SECRET_CLIPBOARD",
            environment: env
        )
        XCTAssertNil(mustache.failure)
        XCTAssertEqual(mustache.text, "Result: Injected {{clipboard}} %date:iso% {{counter:never}}")
        XCTAssertFalse(mustache.text.contains("SECRET_CLIPBOARD"))

        let te = MacroRenderer.expand(
            content: "Result: %shell:echo x%",
            clipboardText: "SECRET_CLIPBOARD",
            environment: env
        )
        XCTAssertNil(te.failure)
        XCTAssertEqual(te.text, "Result: Injected {{clipboard}} %date:iso% {{counter:never}}")
        XCTAssertFalse(te.text.contains("SECRET_CLIPBOARD"))
    }

    func testDefaultEnvironmentAndPreviewNeverInvokeScriptResolver() {
        // Default environment has scriptResolver == nil and refuses execution.
        let defaultResult = MacroRenderer.expand(content: "{{shell:echo nope}}")
        XCTAssertEqual(defaultResult.failure, .scriptExecutionFailed)

        // MacroRenderer.preview explicitly strips scriptResolver even if caller supplies one.
        var resolverCalled = false
        var env = MacroEnvironment.default
        env.scriptResolver = { _, _ in
            resolverCalled = true
            return .success("SHOULD_NOT_RUN")
        }

        _ = MacroRenderer.preview(content: "Out: {{shell:echo nope}} %script:echo nope%", environment: env)
        XCTAssertFalse(resolverCalled, "MacroRenderer.preview must never execute script macros")
    }

    /// Without a resolver every script macro, in either syntax, is a render failure: the source of a
    /// command that never ran must not be typed into the user's document. Only the preview keeps it
    /// as a placeholder.
    func testResolverlessRenderOfEitherSyntaxFailsAndOnlyThePreviewShowsThePlaceholder() {
        for content in ["Out: %shell:echo nope%", "Out: %script:applescript:return 1%",
                        "Out: {{shell:echo nope}}", "Out: {{script:echo nope}}"] {
            let rendered = MacroRenderer.expand(content: content)
            XCTAssertEqual(rendered.failure, .scriptExecutionFailed, content)
        }
        let preview = MacroRenderer.preview(content: "Out: %shell:echo nope% {{shell:echo nope}}")
        XCTAssertNil(preview.failure)
        XCTAssertTrue(preview.text.contains("%shell:echo nope%"), preview.text)
        XCTAssertTrue(preview.text.contains("{{shell:echo nope}}"), preview.text)
    }

    // MARK: - ScriptMacroExecutionCoordinator

    private final class CoordinatorTestBox<Value>: @unchecked Sendable {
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

    func testCoordinatorEnforcesPolicyTrustNestedAndSecureInputGuardrails() throws {
        let dir = try makeTempDir("script-coordinator-policy")
        let ledger = ScriptTrustLedger(fileURL: dir.appendingPathComponent("ledger.json"))
        let suiteName = "com.devtype.tests.scriptcoord.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let snippet = SnippetModel(
            title: "Git Info",
            triggerKeyword: "",
            replacementText: "TE: %shell:printf te% / M: {{script:printf mu}}"
        )

        let secureInput = CoordinatorTestBox(false)
        let coordinator = ScriptMacroExecutionCoordinator(
            trustLedger: ledger,
            defaults: defaults,
            isSecureInputActive: { secureInput.value }
        )

        // 1. Globally disabled refuses before approval or execution.
        XCTAssertEqual(
            coordinator.prepare(snippet: snippet, lookup: { _ in nil }, checkSecureInput: true),
            .failure(.disabledGlobally)
        )

        // 2. Enabled globally but unapproved refuses.
        ScriptMacroPreferences.setEnabled(true, defaults: defaults)
        XCTAssertEqual(
            coordinator.prepare(snippet: snippet, lookup: { _ in nil }, checkSecureInput: true),
            .failure(.unapproved)
        )

        // 3. Secret snippet with script macros is blocked even if enabled.
        // The model blanks a secret's text on creation, so there is normally nothing to run.
        // Putting a script back afterwards exercises the coordinator's own block.
        var secretWithScript = SnippetModel(
            title: "Secret Script",
            triggerKeyword: ";sec",
            replacementText: "{{shell:echo nope}}",
            isSecret: true
        )
        XCTAssertEqual(
            coordinator.prepare(snippet: secretWithScript, lookup: { _ in nil }, checkSecureInput: true),
            .success(.init(nestedResolved: "", approvedCommands: []))
        )
        secretWithScript.replacementText = "{{shell:echo nope}}"
        XCTAssertEqual(
            coordinator.prepare(snippet: secretWithScript, lookup: { _ in nil }, checkSecureInput: true),
            .failure(.blockedInSecretSnippet)
        )

        // 4. Nested snippet introducing an executable command fails closed.
        let outer = SnippetModel(
            title: "Outer",
            triggerKeyword: ";outer",
            replacementText: "Prefix {{snippet:evil}}"
        )
        XCTAssertEqual(
            coordinator.prepare(snippet: outer, lookup: { $0 == "evil" ? "{{shell:echo bad}}" : nil }, checkSecureInput: true),
            .failure(.refusedNestedExecutable)
        )

        // 5. Approve snippet, then verify Secure Input blocks preflight when requested.
        try ledger.approve(snippetID: snippet.id, content: snippet.replacementText)
        secureInput.value = true
        XCTAssertEqual(
            coordinator.prepare(snippet: snippet, lookup: { _ in nil }, checkSecureInput: true),
            .failure(.blockedBySecureInput)
        )

        // 6. With Secure Input off, preflight succeeds with both TextExpander and Mustache commands.
        secureInput.value = false
        let prepared = coordinator.prepare(snippet: snippet, lookup: { _ in nil }, checkSecureInput: true)
        guard case .success(let plan) = prepared else {
            return XCTFail("Expected .success, got \(prepared)")
        }
        XCTAssertTrue(plan.hasExecutableCommands)
        XCTAssertEqual(plan.approvedCommands.count, 2)
    }

    func testCoordinatorExecutesActiveBranchOffMainAndBuildsFailClosedEnvironment() throws {
        let dir = try makeTempDir("script-coordinator-exec")
        let ledger = ScriptTrustLedger(fileURL: dir.appendingPathComponent("ledger.json"))
        let suiteName = "com.devtype.tests.scriptcoord.exec.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        ScriptMacroPreferences.setEnabled(true, defaults: defaults)

        let template = "%filltext:name=Name:default=Ada% "
            + "%fillcond:name=Mode:default=Run%"
            + "%fillbranch:Run%Out: {{shell:printf 'hi-%s' \"$DEVTYPE_FILL_NAME\"}}"
            + "%fillbranch:Skip%Plain: {{shell:printf 'should-not-run'}}"
            + "%fillbranch:None%No script"
            + "%fillcondend%"
        let snippet = SnippetModel(title: "Conditional Script", triggerKeyword: "", replacementText: template)
        try ledger.approve(snippetID: snippet.id, content: template)

        let coordinator = ScriptMacroExecutionCoordinator(
            trustLedger: ledger,
            defaults: defaults,
            isSecureInputActive: { false }
        )
        let plan = try coordinator.prepare(snippet: snippet, lookup: { _ in nil }, checkSecureInput: true).get()

        // Active Run branch executes only its command off the main thread with DEVTYPE_FILL_NAME.
        let runExp = expectation(description: "execute Run branch")
        var ranOffMain = false
        var resolvedEnv: MacroEnvironment?
        coordinator.execute(
            plan: plan,
            fillValues: [0: "Grace", 1: "Run"],
            baseEnvironment: .default,
            checkSecureInput: true
        ) { result in
            ranOffMain = !Thread.isMainThread
            if case .success(let env) = result {
                resolvedEnv = env
            }
            runExp.fulfill()
        }
        waitForExpectations(timeout: 5)
        XCTAssertTrue(ranOffMain, "ScriptMacroExecutionCoordinator must execute subprocesses off the main thread")

        let env = try XCTUnwrap(resolvedEnv)
        let baseContext = MacroRenderContext(clipboardText: "")
        let scriptContext = baseContext.withEnvironment(env)
        let expanded = MacroRenderer.expand(
            content: snippet.replacementText,
            fillValues: [0: "Grace", 1: "Run"],
            environment: env,
            context: scriptContext
        )
        XCTAssertNil(expanded.failure)
        XCTAssertEqual(expanded.text, "Grace Out: hi-Grace")

        // Unexecuted branch command must fail closed with .unapproved if queried on the resolver.
        let unexpected = env.scriptResolver?(.shell, "printf 'should-not-run'")
        XCTAssertEqual(unexpected, .failure(.unapproved))

        // None branch short-circuits without spawning any subprocess.
        let noneExp = expectation(description: "execute None branch")
        let spawned = CoordinatorTestBox(false)
        let spyCoordinator = ScriptMacroExecutionCoordinator(
            trustLedger: ledger,
            defaults: defaults,
            isSecureInputActive: { false },
            commandExecutor: { _, _, _, completion in
                spawned.value = true
                completion(.success([:]))
            }
        )
        spyCoordinator.execute(
            plan: plan,
            fillValues: [0: "Grace", 1: "None"],
            baseEnvironment: .default,
            checkSecureInput: true
        ) { result in
            if case .failure(let error) = result {
                XCTFail("Unexpected failure for script-free branch: \(error)")
            }
            noneExp.fulfill()
        }
        waitForExpectations(timeout: 2)
        XCTAssertFalse(spawned.value, "Script-free conditional branch must not spawn any subprocess")
    }

    func testCoordinatorPropagatesNonZeroExitAndPostExecutionSecureInputFailure() throws {
        let dir = try makeTempDir("script-coordinator-fail")
        let ledger = ScriptTrustLedger(fileURL: dir.appendingPathComponent("ledger.json"))
        let suiteName = "com.devtype.tests.scriptcoord.fail.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        ScriptMacroPreferences.setEnabled(true, defaults: defaults)

        let failingSnippet = SnippetModel(
            title: "Failing Script",
            triggerKeyword: "",
            replacementText: "Out: {{shell:printf partial; exit 5}}"
        )
        try ledger.approve(snippetID: failingSnippet.id, content: failingSnippet.replacementText)

        let coordinator = ScriptMacroExecutionCoordinator(
            trustLedger: ledger,
            defaults: defaults,
            isSecureInputActive: { false }
        )
        let plan = try coordinator.prepare(snippet: failingSnippet, lookup: { _ in nil }).get()

        let failExp = expectation(description: "non-zero exit fails closed")
        var observedFailure: ScriptMacroExecutionCoordinator.Failure?
        coordinator.execute(plan: plan) { result in
            if case .failure(let failure) = result {
                observedFailure = failure
            }
            failExp.fulfill()
        }
        waitForExpectations(timeout: 5)
        XCTAssertEqual(observedFailure, .executionFailed(.nonZeroExit(5)))

        // Secure Input toggling on while the script runs blocks delivery after completion.
        let secureInput = CoordinatorTestBox(false)
        let secureCoordinator = ScriptMacroExecutionCoordinator(
            trustLedger: ledger,
            defaults: defaults,
            isSecureInputActive: { secureInput.value },
            commandExecutor: { commands, _, _, completion in
                DispatchQueue.global(qos: .userInitiated).async {
                    secureInput.value = true
                    let outputs = Dictionary(uniqueKeysWithValues: commands.map { ($0, "ok") })
                    completion(.success(outputs))
                }
            }
        )
        let secureExp = expectation(description: "secure input after completion fails closed")
        var secureFailure: ScriptMacroExecutionCoordinator.Failure?
        secureCoordinator.execute(plan: plan, checkSecureInput: true) { result in
            if case .failure(let failure) = result {
                secureFailure = failure
            }
            secureExp.fulfill()
        }
        waitForExpectations(timeout: 5)
        XCTAssertEqual(secureFailure, .blockedBySecureInput)
    }
}
