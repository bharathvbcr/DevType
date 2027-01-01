import AppKit
import ExpanderEngine

/// The menu-bar route to a secret: click, copy, paste yourself.
///
/// Everything else DevType does needs the keyboard. Inside a password field macOS withholds
/// keyboard events from every event tap *and* from hotkey registration (TN2150), so a typed
/// trigger is never seen and ⌘/ never fires — there is no version of DevType that can expand into
/// a password field on its own. What still works is a mouse click on the status item and an
/// ordinary pasteboard write, followed by the user's own ⌘V, which is their keystroke going to
/// their app with nothing of ours in the path.
enum SecretMenuFlow {
    /// Typed resolution output distinguishing concealed secrets from persistent plain text.
    enum CopyPayload: Equatable, Sendable {
        case secret(String)
        case plainText(String)
    }

    /// Resolve a snippet to a typed copy payload, asking for Touch ID first when the snippet is a secret.
    ///
    /// **Every** read of a secret goes through here — the menu, the copy palette, the insert
    /// palette. Putting the gate in the resolver rather than at each call site is what makes it
    /// impossible for the next surface that wants a secret to forget it; `SourceContractTests`
    /// pins that no one calls `SecretStore.secret(for:)` directly.
    ///
    /// Completion is on the main queue, always, so callers can touch AppKit without thinking.
    static func resolve(
        _ snippet: SnippetModel,
        secretStore: SecretStore = .shared,
        libraryStore: SnippetStore = .shared,
        gate: BiometricGate = .shared,
        preferenceEnabled: Bool? = nil,
        clipboardText: String? = nil,
        lookup: ((String) -> String?)? = nil,
        fillValues: [Int: String] = [:],
        renderContext: MacroRenderContext? = nil,
        pendingMigration: (() -> Set<UUID>)? = nil,
        scriptCoordinator: ScriptMacroExecutionCoordinator = .shared,
        loc: LocalizationManager = .shared,
        allowDisabled: Bool = false,
        completion: @escaping (Result<CopyPayload, ResolveFailure>) -> Void
    ) {
        guard Thread.isMainThread else {
            DispatchQueue.main.async {
                resolve(snippet, secretStore: secretStore, libraryStore: libraryStore, gate: gate,
                        preferenceEnabled: preferenceEnabled, clipboardText: clipboardText,
                        lookup: lookup, fillValues: fillValues, renderContext: renderContext,
                        pendingMigration: pendingMigration, scriptCoordinator: scriptCoordinator,
                        loc: loc, allowDisabled: allowDisabled, completion: completion)
            }
            return
        }
        let selectedSecret = snippet.isSecret ? SnippetDocument(snippets: [snippet]).secrets.first : nil
        let findStoredNonSecret: () -> SnippetModel? = {
            for group in libraryStore.loadGroups() {
                if let match = group.snippets.first(where: { $0.id == snippet.id }) {
                    return match
                }
            }
            return nil
        }
        let initialStoredSnippet: SnippetModel? = snippet.isSecret ? nil : findStoredNonSecret()
        let selectionIsCurrent: () -> Bool = {
            if snippet.isSecret {
                return (allowDisabled || snippet.enabled) &&
                    libraryStore.loadCurrentSecrets()?.first(where: { $0.id == snippet.id }) == selectedSecret
            }
            guard allowDisabled || snippet.enabled else { return false }
            guard initialStoredSnippet != nil else { return true }
            guard let current = findStoredNonSecret() else {
                return false
            }
            return (allowDisabled || current.enabled)
                && !current.isSecret
                && current.replacementText == snippet.replacementText
        }
        guard selectionIsCurrent() else { completion(.failure(.selectionChanged)); return }
        let deliverIfCurrent = { (result: Result<CopyPayload, ResolveFailure>) in
            completion(selectionIsCurrent() ? result : .failure(.selectionChanged))
        }
        // A busy archive lock must not be answered as "no secret" before the off-main wait
        // finishes. Uncontended reads still complete before `resolve` returns.
        let beginResolve = {
            guard selectionIsCurrent() else {
                completion(.failure(.selectionChanged))
                return
            }
            if snippet.isSecret {
                _ = secretStore.deliverSecret(for: snippet.id) { value in
                    guard selectionIsCurrent() else {
                        completion(.failure(.selectionChanged))
                        return
                    }
                    completion(resultForSecretValue(value, secretStore: secretStore))
                }
                return
            }
            if snippet.isImageSnippet || snippet.isAITransformSnippet {
                deliverIfCurrent(resolveForCopy(snippet, secretStore: secretStore,
                                                clipboardText: clipboardText, lookup: lookup,
                                                fillValues: fillValues, renderContext: renderContext))
                return
            }
            let resolvedLookup = lookup ?? { _ in nil }
            let scriptPlan: ScriptMacroExecutionCoordinator.PreparedPlan
            switch scriptCoordinator.prepare(
                snippet: snippet,
                lookup: resolvedLookup,
                checkSecureInput: true
            ) {
            case .success(let plan):
                scriptPlan = plan
            case .failure(let failure):
                deliverIfCurrent(.failure(.macroFailed(failure.localizedToastMessage(loc: loc))))
                return
            }
            if scriptPlan.hasExecutableCommands {
                let effectiveContext = renderContext ?? MacroRenderContext(clipboardText: clipboardText ?? "")
                if fillValues.isEmpty {
                    let probe = MacroRenderer.expand(
                        content: snippet.replacementText,
                        fillValues: [:],
                        lookup: resolvedLookup,
                        clipboardText: clipboardText,
                        context: effectiveContext
                    )
                    if probe.needsFillIn {
                        deliverIfCurrent(.failure(.needsFillIn(probe.fillFields)))
                        return
                    }
                }
                scriptCoordinator.execute(
                    plan: scriptPlan,
                    fillValues: fillValues,
                    baseEnvironment: effectiveContext.environment,
                    checkSecureInput: true
                ) { result in
                    let finish = {
                        guard selectionIsCurrent() else {
                            completion(.failure(.selectionChanged))
                            return
                        }
                        switch result {
                        case .failure(let failure):
                            completion(.failure(.macroFailed(failure.localizedToastMessage(loc: loc))))
                        case .success(let scriptEnv):
                            let scriptContext = effectiveContext.withEnvironment(scriptEnv)
                            deliverIfCurrent(resolveForCopy(
                                snippet,
                                secretStore: secretStore,
                                clipboardText: clipboardText,
                                lookup: lookup,
                                fillValues: fillValues,
                                renderContext: scriptContext
                            ))
                        }
                    }
                    if Thread.isMainThread {
                        finish()
                    } else {
                        DispatchQueue.main.async(execute: finish)
                    }
                }
                return
            }
            deliverIfCurrent(resolveForCopy(snippet, secretStore: secretStore,
                                            clipboardText: clipboardText, lookup: lookup,
                                            fillValues: fillValues, renderContext: renderContext))
        }
        // §8.10: a secret still stored the old way cannot be read without a system password
        // dialog, and an ordinary copy is never allowed to surprise the user with one. Fail
        // into the migration flow instead, which explains itself before any dialog appears.
        // Checked before Touch ID so the user is not authenticated into a dead end.
        if snippet.isSecret {
            if let pendingMigration {
                let pending = pendingMigration()
                if pending.contains(snippet.id) {
                    completion(.failure(.migrationRequired(pendingCount: pending.count)))
                    return
                }
            } else {
                let pending = secretStore.snippetIDsPendingMigration()
                let totalNeedingAuth = secretStore.accountsNeedingAuthorizationCount()
                if pending.contains(snippet.id) || totalNeedingAuth > pending.count {
                    completion(.failure(.migrationRequired(pendingCount: max(pending.count, totalNeedingAuth))))
                    return
                }
            }
        }

        let availability = gate.availability()
        let enabled = preferenceEnabled
            ?? SecretPreferences.requireBiometry(availability: availability)

        guard BiometricGate.shouldGate(
            isSecret: snippet.isSecret,
            preferenceEnabled: enabled,
            availability: availability
        ) else {
            beginResolve()
            return
        }

        // The prompt names the snippet, never its value: this string is rendered by macOS in a
        // system dialog and, on a shared screen, is the one part of this flow everyone can read.
        gate.authorize(reason: loc.s("secret.auth.reason", snippet.displayTitle)) { outcome in
            switch outcome {
            case .authorized:
                beginResolve()
            case .cancelled:
                completion(.failure(.authenticationCancelled))
            case .failed(let reason):
                completion(.failure(.authenticationFailed(reason)))
            }
        }
    }

    /// Resolve without asking. Not for direct use by UI: `resolve` is the gated entry point, and
    /// this exists only as the step that runs *after* authorization has been established.
    ///
    /// A secret is fetched from the keychain and used **verbatim** — never run through
    /// `MacroRenderer`. A password containing `{{` or `%` is not a template, and expanding one
    /// would either corrupt it silently or, worse, resolve `{{snippet:…}}` inside it.
    static func resolveForCopy(
        _ snippet: SnippetModel,
        secretStore: SecretStore = .shared,
        clipboardText: String? = nil,
        lookup: ((String) -> String?)? = nil,
        fillValues: [Int: String] = [:],
        renderContext: MacroRenderContext? = nil
    ) -> Result<CopyPayload, ResolveFailure> {
        if snippet.isSecret {
            // Synchronous callers (coverage, edit rollback) still read here. The menu path uses
            // `deliverSecret`, which does not report a busy lock as a missing secret.
            return resultForSecretValue(secretStore.secret(for: snippet.id), secretStore: secretStore)
        }
        // An image snippet has no text to render. Reporting it as "empty" was wrong twice: it is
        // not empty, and the advice implied there was something to go and fix.
        if snippet.isImageSnippet {
            return .failure(.imageSnippet(snippet.imagePath))
        }
        // AI-transform snippets execute on selected text in another app; copying their raw
        // prompt instructions or treating an empty replacement body as an empty snippet is wrong.
        if snippet.isAITransformSnippet {
            return .failure(.aiTransformSnippet)
        }
        let rendered = MacroRenderer.expand(
            content: snippet.replacementText,
            fillValues: fillValues,
            lookup: lookup ?? { _ in nil },
            clipboardText: clipboardText,
            context: renderContext
        )
        // `needsFillIn` describes the template, not this render: it stays true when the
        // fill-in panel's values are supplied. Only an unfilled render must ask for them;
        // otherwise copying after the panel loops back to the panel and never copies.
        // Check fill-in requirements before failing on unresolved script tokens so snippets
        // combining fill-ins and script macros still present `FillInPanel`.
        if rendered.needsFillIn && fillValues.isEmpty { return .failure(.needsFillIn(rendered.fillFields)) }
        if let failure = rendered.failure { return .failure(.macroFailed(failure.message)) }
        guard !rendered.text.isEmpty else { return .failure(.emptySnippet) }
        return .success(.plainText(rendered.text))
    }

    /// A locked login keychain fails every decrypt while metadata still answers — reporting
    /// that as "no secret stored" is a lie with the wrong fix attached. Lock state is checked
    /// only after the read failed, so the common path costs nothing extra.
    private static func resultForSecretValue(
        _ value: String?,
        secretStore: SecretStore
    ) -> Result<CopyPayload, ResolveFailure> {
        guard let value, !value.isEmpty else {
            if secretStore.isKeychainLocked() {
                return .failure(.keychainLocked)
            }
            let needingAuth = secretStore.accountsNeedingAuthorizationCount()
            if needingAuth > 0 {
                return .failure(.migrationRequired(pendingCount: needingAuth))
            }
            return .failure(.secretUnavailable)
        }
        RecentSecretFingerprintLedger.shared.record(secret: value)
        return .success(.secret(value))
    }

    enum ResolveFailure: Error, Equatable {
        /// The selected record was disabled, deleted, edited or could not be revalidated.
        case selectionChanged
        /// Marked secret, but the keychain has nothing (or refused to answer).
        case secretUnavailable
        /// An image snippet: copyable, but as image data rather than as text.
        case imageSnippet(String)
        /// An AI-transform snippet: runs on selected text in another app rather than copying text.
        case aiTransformSnippet
        /// A plain snippet that renders to nothing — copying "" would silently wipe the clipboard.
        case emptySnippet
        /// The snippet contains fill-in fields that must be collected before copying.
        case needsFillIn([FillField])
        case macroFailed(String)
        /// The user dismissed the Touch ID prompt. Their own decision, already visible to them:
        /// callers must stay silent rather than answer it with a dialog of our own.
        case authenticationCancelled
        /// Authentication could not complete — biometry lockout, no password set. Carries the
        /// system's own wording, which is more accurate than anything we would invent.
        case authenticationFailed(String)
        /// The secret is stored the pre-§8.10 way and reading it needs the one-time migration
        /// flow — the only place a keychain dialog is allowed. Carries how many secrets that
        /// flow will cover, so the alert can say how many dialogs to expect at most.
        case migrationRequired(pendingCount: Int)
        /// The login keychain is locked (auto-lock settings, `security lock-keychain`). The
        /// value exists; nothing can decrypt it until the user unlocks. Distinct from
        /// `secretUnavailable` because the fix is "unlock", not "re-enter your secret".
        case keychainLocked

        /// True when the user already knows what happened because they did it.
        var isSilent: Bool { self == .authenticationCancelled }
    }

    /// Pure policy: which snippets appear in the mouse-only *Copy Secret* submenu, and in what
    /// order? Secrets only, most recently updated first, so the one just added is at the top.
    static func secretMenuEntries(from snippets: [SnippetModel], limit: Int = 20) -> [SnippetModel] {
        SecretMenuEntryPolicy.entries(from: snippets, limit: limit)
    }
}
