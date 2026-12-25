import AppKit
import CryptoKit
import ExpanderEngine

final class SecretEditorKeyablePanel: FormKeyablePanel {
    override var canBecomeMain: Bool { false }
}

/// Secret mutations delegate to the existing atomic library and resource transactions.
/// The compatibility snippet is confined to that seam; the editor handles SecretModel only.
enum SecretLibraryEdit {
    static func applying(_ candidate: SecretModel?, replacing existing: SecretModel?,
                         to groups: inout [SnippetGroup]) -> Bool {
        var document = SnippetDocument(groups: groups)
        if let existing {
            guard let index = document.secrets.firstIndex(where: { $0.id == existing.id }),
                  document.secrets[index] == existing else { return false }
            if let candidate {
                guard candidate.id == existing.id else { return false }
                document.secrets[index] = candidate
            } else {
                document.secrets.remove(at: index)
            }
        } else {
            guard let candidate,
                  !document.snippets.contains(where: { $0.id == candidate.id }) else { return false }
            document.secrets.append(candidate)
        }
        groups = document.transactionGroups
        return true
    }
}

final class SecretEditorController: NSViewController, NSTextFieldDelegate, ModalSheetDirtyStateChecking {
    private struct MetadataSnapshot: Equatable {
        let name: String
        let tags: [String]
        let enabled: Bool
    }

    /// Fetching a stored secret so it can be shown is a read of secret material, so it takes the
    /// same Touch ID gate as the copy flow. Injected only so tests can drive the gate's outcomes
    /// without a prompt — the default is the one gated resolver, never `SecretStore` directly.
    typealias GatedSecretRead =
        (SnippetModel, @escaping (Result<SecretMenuFlow.CopyPayload, SecretMenuFlow.ResolveFailure>) -> Void) -> Void
    typealias AccessibilityAnnouncer = (String, NSAccessibilityPriorityLevel) -> Void

    let nameField = ThemedTextField()
    /// Owns the concealed (`NSSecureTextField`) and revealed (`NSTextField`) twins so exactly one
    /// is installed in the view hierarchy at any moment and swaps never hijack focus from other
    /// fields.
    let valueFieldPair = ConcealableFieldPair()
    var valueField: NSSecureTextField { valueFieldPair.concealedField }
    var revealedField: NSTextField { valueFieldPair.revealedField }
    let tagsField = ThemedTextField()
    private let revealButton = CapsuleButton(title: "", symbol: "eye", style: .secondary, target: nil, action: nil)
    private let authSpinner = NSProgressIndicator()
    private var isRevealed: Bool { valueFieldPair.isRevealed }
    private let valueRow = NSStackView()
    private let revealNotice = NSTextField(wrappingLabelWithString: "")
    private let unchangedHint = NSTextField(wrappingLabelWithString: "")
    private let errorLabel = NSTextField(wrappingLabelWithString: "")
    private let recoveryButton = CapsuleButton(title: "", style: .secondary, target: nil, action: nil)
    let enabledButton = DevTypeTheme.makeButton(checkboxWithTitle: "", target: nil, action: nil)
    private let existing: SecretModel?
    private let draft: SecretModel
    private let store: SnippetStore
    private let checklistStore: OnboardingChecklistStore
    private let biometricGate: BiometricGate
    private let defaults: UserDefaults
    private let transaction: SnippetEditTransaction
    private let loc: LocalizationManager
    private let revealStoredValue: GatedSecretRead
    private let customAnnounce: AccessibilityAnnouncer?
    private let notificationCenter: NotificationCenter
    private let secretAccessCoordinator: SecretAccessCoordinator
    private let vaultAccessibilityCoordinator: SecretVaultAccessibilityCoordinator
    /// Runs the sync vault unlock offered for a value that is not on this Mac.
    private let vaultCoordinator: SecretVaultOperationCoordinator
    private let onDismiss: () -> Void
    var onRequestCancel: (() -> Void)?
    private var initialMetadataSnapshot: MetadataSnapshot?
    /// Digest of the Touch-ID-loaded secret value. Dirty checks use it to detect edits, and a
    /// lock or deactivation uses it to tell an unmodified cached value (purged) from unsaved
    /// user-typed edits (kept, concealed), all without a plaintext copy of secret material.
    private var loadedValueDigest: SHA256.Digest?
    private var resignActiveObserver: NSObjectProtocol?
    private var biometricLockObserver: UUID?
    /// Fetched at most once per unlock window: a second Show while unlocked does not ask for
    /// Touch ID again, while a lock or deactivation purges an unmodified stored value so the next
    /// Show re-authenticates.
    private var hasLoadedStoredValue = false
    /// Recoverable failure (`.keychainLocked`, `.migrationRequired`, or `.secretUnavailable` under
    /// a locked sync vault) currently offered via `recoveryButton`.
    private var pendingRecoveryFailure: SecretMenuFlow.ResolveFailure?
    /// A prompt is already on screen; a second click must not stack another one behind it.
    private var isAuthenticating = false
    /// Prevents duplicate save submissions or premature cancel while an async save is in flight.
    private(set) var isSaving = false
    let keyViewLoopCoordinator = KeyViewLoopCoordinator()
    private var cancelButton: CapsuleButton?
    private var saveButton: CapsuleButton?
    private var savingStatusStack: NSStackView?
    private var savingSpinner: NSProgressIndicator?

    var revealButtonForTesting: NSButton { revealButton }
    var recoveryButtonForTesting: NSButton { recoveryButton }

    init(existing: SecretModel?, store: SnippetStore = .shared,
         resources: SnippetEditResourceAccess = .live, loc: LocalizationManager = .shared,
         revealStoredValue: GatedSecretRead? = nil,
         checklistStore: OnboardingChecklistStore = .shared,
         biometricGate: BiometricGate = .shared,
         defaults: UserDefaults = .standard,
         announce: AccessibilityAnnouncer? = nil,
         notificationCenter: NotificationCenter = .default,
         secretAccessCoordinator: SecretAccessCoordinator = .shared,
         vaultAccessibilityCoordinator: SecretVaultAccessibilityCoordinator = .shared,
         vaultCoordinator: SecretVaultOperationCoordinator? = nil,
         onDismiss: @escaping () -> Void) {
        self.existing = existing
        self.draft = existing ?? SecretModel(title: "")
        self.store = store
        self.checklistStore = checklistStore
        self.biometricGate = biometricGate
        self.defaults = defaults
        self.transaction = SnippetEditTransaction(resources: resources)
        self.loc = loc
        self.revealStoredValue = revealStoredValue ?? { snippet, completion in
            SecretMenuFlow.resolve(
                snippet,
                secretStore: store.secretStore,
                libraryStore: store,
                gate: biometricGate,
                preferenceEnabled: SecretPreferences.requireBiometry(
                    defaults: defaults,
                    availability: biometricGate.availability()
                ),
                loc: loc,
                allowDisabled: true,
                completion: completion
            )
        }
        self.customAnnounce = announce
        self.notificationCenter = notificationCenter
        self.secretAccessCoordinator = secretAccessCoordinator
        self.vaultAccessibilityCoordinator = vaultAccessibilityCoordinator
        self.vaultCoordinator = vaultCoordinator ?? (store === SnippetStore.shared
            ? .shared
            : SecretVaultOperationCoordinator(
                store: store,
                biometricGate: biometricGate,
                defaults: defaults,
                loc: loc,
                accessibilityCoordinator: vaultAccessibilityCoordinator
            ))
        self.onDismiss = onDismiss
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { nil }

    /// The field currently presenting the value. Exactly one of the twins is ever installed.
    private var activeValueField: NSTextField { valueFieldPair.activeField }

    /// What the user has typed, whichever twin is showing it.
    var secretValue: String { valueFieldPair.stringValue }

    override func loadView() {
        let root = ThemedSurfaceView(
            frame: NSRect(origin: .zero, size: SecretEditorSheet.panelSize),
            background: { DevTypeTheme.windowBackground }
        )
        view = root

        let sheetScroll = ThemedSheetScrollContainer()
        root.addSubview(sheetScroll)
        let body = sheetScroll.bodyView
        let footer = sheetScroll.footerView

        nameField.stringValue = draft.displayTitle
        nameField.identifier = .init("secret.name")
        let valuePlaceholder = loc.s(existing == nil ? "editor.secret.placeholder" : "editor.secret.unchanged")
        valueFieldPair.configure(
            placeholder: valuePlaceholder,
            delegate: self,
            concealedIdentifier: .init("secret.value"),
            revealedIdentifier: .init("secret.value.revealed")
        )
        tagsField.stringValue = draft.tags.joined(separator: ", ")
        enabledButton.title = loc.s("editor.enabled")
        enabledButton.state = draft.enabled ? .on : .off

        errorLabel.textColor = .systemRed
        errorLabel.dtBindFont(style: .caption2)
        errorLabel.maximumNumberOfLines = 3
        errorLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        recoveryButton.identifier = .init("secret.recovery")
        recoveryButton.target = self
        recoveryButton.action = #selector(recoveryTapped)
        recoveryButton.isHidden = true

        // Shown only while the value is on screen, so the state is never ambiguous.
        revealNotice.stringValue = loc.s("secrets.value.revealed")
        revealNotice.dtBindFont(style: .caption2)
        revealNotice.textColor = DevTypeTheme.textTertiary
        revealNotice.isHidden = true
        revealNotice.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        // Editing never prefills a value, so say what blank means rather than letting the user
        // guess whether saving wipes the stored one.
        unchangedHint.stringValue = loc.s("secrets.value.keep")
        unchangedHint.dtBindFont(style: .caption2)
        unchangedHint.textColor = DevTypeTheme.textTertiary
        unchangedHint.isHidden = existing == nil
        unchangedHint.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        authSpinner.style = .spinning
        authSpinner.controlSize = .small
        authSpinner.isDisplayedWhenStopped = false
        authSpinner.translatesAutoresizingMaskIntoConstraints = false
        authSpinner.isHidden = true
        authSpinner.setAccessibilityLabel(loc.s("secrets.value.authenticating"))

        revealButton.identifier = .init("secret.reveal")
        revealButton.target = self
        revealButton.action = #selector(toggleReveal)
        applyRevealState()

        let hairline = DevTypeTheme.makeHairline()
        footer.addSubview(hairline)

        let savingSpinner = NSProgressIndicator()
        savingSpinner.style = .spinning
        savingSpinner.controlSize = .small
        savingSpinner.isIndeterminate = true
        savingSpinner.isDisplayedWhenStopped = false
        savingSpinner.translatesAutoresizingMaskIntoConstraints = false
        self.savingSpinner = savingSpinner

        let savingStatusLabel = DevTypeTheme.makeLabel(
            loc.s("editor.saving"),
            style: .caption2,
            weight: .medium,
            color: DevTypeTheme.textSecondary
        )
        savingStatusLabel.translatesAutoresizingMaskIntoConstraints = false
        savingStatusLabel.lineBreakMode = .byTruncatingTail
        savingStatusLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let savingStatusStack = NSStackView(views: [savingSpinner, savingStatusLabel])
        savingStatusStack.identifier = .init("secret.savingStatus")
        savingStatusStack.orientation = .horizontal
        savingStatusStack.alignment = .centerY
        savingStatusStack.spacing = 6
        savingStatusStack.translatesAutoresizingMaskIntoConstraints = false
        savingStatusStack.isHidden = true
        self.savingStatusStack = savingStatusStack
        footer.addSubview(savingStatusStack)

        let save = CapsuleButton(title: loc.s("secrets.save"), style: .primary, target: self, action: #selector(saveTapped))
        save.identifier = .init("secret.save")
        save.keyEquivalent = "\r"
        self.saveButton = save
        let cancel = CapsuleButton(title: loc.s("common.cancel"), target: self, action: #selector(cancelTapped))
        cancel.identifier = .init("secret.cancel")
        cancel.keyEquivalent = "\u{1b}"
        self.cancelButton = cancel
        footer.addSubview(cancel)
        footer.addSubview(save)

        let badge = IconBadgeView(symbol: "key.fill", tint: DevTypeTheme.accent, size: 34, pointSize: 15)
        let heading = DevTypeTheme.makeLabel(loc.s(existing == nil ? "secrets.add" : "secrets.edit"),
                                             style: .title, weight: .semibold, color: DevTypeTheme.textPrimary)
        let subtitle = DevTypeTheme.makeLabel(loc.s("secrets.editor.subtitle"),
                                              style: .caption2, color: DevTypeTheme.textTertiary,
                                              wrapping: true)
        subtitle.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let headingText = NSStackView(views: [heading, subtitle])
        headingText.orientation = .vertical
        headingText.alignment = .leading
        headingText.spacing = 2
        headingText.setContentHuggingPriority(.defaultLow, for: .horizontal)
        headingText.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let header = NSStackView(views: [badge, headingText])
        header.orientation = .horizontal
        header.alignment = .centerY
        header.spacing = 10

        valueRow.orientation = .horizontal
        valueRow.alignment = .centerY
        valueRow.spacing = 8
        valueFieldPair.install(in: valueRow, at: 0)
        valueRow.addArrangedSubview(authSpinner)
        valueRow.addArrangedSubview(revealButton)
        revealButton.setContentHuggingPriority(.required, for: .horizontal)
        revealButton.setContentCompressionResistancePriority(.required, for: .horizontal)

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.addArrangedSubview(header)
        stack.setCustomSpacing(16, after: header)

        // Caption and accessibility wiring in one pass, so a field cannot gain a caption without
        // the association VoiceOver reads it by. Both value twins share the one caption via
        // `ConcealableFieldPair.bindAccessibility`: they are two presentations of a single field,
        // not two fields. `P1UICompletionTests` pins this.
        var captions: [String: NSTextField] = [:]
        for (key, field) in [("secrets.name", nameField), ("secrets.value", valueField), ("secrets.tags", tagsField)] {
            let label = captions[key] ?? DevTypeTheme.makeFieldCaption(loc.s(key))
            captions[key] = label
            field.setAccessibilityLabel(loc.s(key))
            field.setAccessibilityTitleUIElement(label)
        }
        if let valueCaption = captions["secrets.value"] {
            valueFieldPair.bindAccessibility(label: loc.s("secrets.value"), titleUIElement: valueCaption)
        }
        func caption(_ key: String) -> NSTextField {
            captions[key] ?? DevTypeTheme.makeFieldCaption(loc.s(key))
        }

        stack.addArrangedSubview(caption("secrets.name"))
        stack.addArrangedSubview(nameField)
        stack.setCustomSpacing(14, after: nameField)

        stack.addArrangedSubview(caption("secrets.value"))
        stack.addArrangedSubview(valueRow)
        stack.addArrangedSubview(unchangedHint)
        stack.addArrangedSubview(revealNotice)
        stack.setCustomSpacing(14, after: revealNotice)

        stack.addArrangedSubview(caption("secrets.tags"))
        stack.addArrangedSubview(tagsField)
        stack.setCustomSpacing(14, after: tagsField)

        stack.addArrangedSubview(enabledButton)
        stack.addArrangedSubview(errorLabel)
        stack.addArrangedSubview(recoveryButton)

        stack.translatesAutoresizingMaskIntoConstraints = false
        body.addSubview(stack)
        NSLayoutConstraint.activate([
            sheetScroll.topAnchor.constraint(equalTo: root.topAnchor),
            sheetScroll.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            sheetScroll.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            sheetScroll.bottomAnchor.constraint(equalTo: root.bottomAnchor),

            stack.leadingAnchor.constraint(equalTo: body.leadingAnchor, constant: 24),
            stack.trailingAnchor.constraint(equalTo: body.trailingAnchor, constant: -24),
            stack.topAnchor.constraint(equalTo: body.topAnchor, constant: 22),
            stack.bottomAnchor.constraint(equalTo: body.bottomAnchor, constant: -16),

            header.widthAnchor.constraint(equalTo: stack.widthAnchor),
            nameField.widthAnchor.constraint(equalTo: stack.widthAnchor),
            tagsField.widthAnchor.constraint(equalTo: stack.widthAnchor),
            valueRow.widthAnchor.constraint(equalTo: stack.widthAnchor),
            unchangedHint.widthAnchor.constraint(equalTo: stack.widthAnchor),
            revealNotice.widthAnchor.constraint(equalTo: stack.widthAnchor),
            errorLabel.widthAnchor.constraint(equalTo: stack.widthAnchor),

            hairline.topAnchor.constraint(equalTo: footer.topAnchor),
            hairline.leadingAnchor.constraint(equalTo: footer.leadingAnchor, constant: 16),
            hairline.trailingAnchor.constraint(equalTo: footer.trailingAnchor, constant: -16),

            savingStatusStack.leadingAnchor.constraint(equalTo: footer.leadingAnchor, constant: 24),
            savingStatusStack.centerYAnchor.constraint(equalTo: cancel.centerYAnchor),
            savingStatusStack.trailingAnchor.constraint(lessThanOrEqualTo: cancel.leadingAnchor, constant: -10),

            cancel.topAnchor.constraint(equalTo: hairline.bottomAnchor, constant: 12),
            cancel.trailingAnchor.constraint(equalTo: save.leadingAnchor, constant: -8),
            cancel.bottomAnchor.constraint(equalTo: footer.bottomAnchor, constant: -16),

            save.topAnchor.constraint(equalTo: hairline.bottomAnchor, constant: 12),
            save.trailingAnchor.constraint(equalTo: footer.trailingAnchor, constant: -24),
            save.bottomAnchor.constraint(equalTo: footer.bottomAnchor, constant: -16)
        ])
        rebuildKeyViewLoop()
        initialMetadataSnapshot = currentMetadataSnapshot()
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        rebuildKeyViewLoop()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        resignActiveObserver = notificationCenter.addObserver(
            forName: NSApplication.didResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.handleSecurityLockTransition()
        }
        biometricLockObserver = secretAccessCoordinator.addLockObserver { [weak self] in
            self?.handleSecurityLockTransition()
        }
    }

    deinit {
        if let resignActiveObserver {
            notificationCenter.removeObserver(resignActiveObserver)
        }
        if let biometricLockObserver {
            secretAccessCoordinator.removeLockObserver(biometricLockObserver)
        }
    }

    func controlTextDidChange(_ obj: Notification) {
        applyRevealState()
    }

    /// Responds to app deactivation or any `BiometricGate` lock transition (invalidation or
    /// reuse-window expiry): conceals any revealed value, purges an unmodified cached stored
    /// value so the next Show requires fresh authentication, and preserves unsaved user-typed
    /// edits in a concealed state.
    private func handleSecurityLockTransition() {
        let shouldPurgeUnmodifiedStoredValue = hasLoadedStoredValue
            && loadedValueDigest == Self.digest(secretValue)
        if isRevealed {
            swapValueTwins()
        }
        if shouldPurgeUnmodifiedStoredValue {
            clearValueFields()
            hasLoadedStoredValue = false
            applyRevealState()
        }
    }

    private static func digest(_ value: String) -> SHA256Digest {
        SHA256.hash(data: Data(value.utf8))
    }

    private func clearRecoveryAction() {
        pendingRecoveryFailure = nil
        if !recoveryButton.isHidden {
            recoveryButton.isHidden = true
            recoveryButton.nextKeyView = nil
            rebuildKeyViewLoop()
        }
    }

    private func configureRecoveryAction(for failure: SecretMenuFlow.ResolveFailure) {
        switch failure {
        case .keychainLocked:
            pendingRecoveryFailure = failure
            recoveryButton.title = loc.s("secret.keychainLocked.unlock")
            recoveryButton.setSymbol("lock.open")
            recoveryButton.isHidden = false
            rebuildKeyViewLoop()
        case .migrationRequired:
            pendingRecoveryFailure = failure
            recoveryButton.title = loc.s("secret.migrate.continue")
            recoveryButton.setSymbol("arrow.triangle.2.circlepath")
            recoveryButton.isHidden = false
            rebuildKeyViewLoop()
        case .secretUnavailable where vaultCoordinator.isSyncVaultLocked(in: store.activePackageURL):
            pendingRecoveryFailure = failure
            recoveryButton.title = loc.s("secrets.syncVault.unlockButton")
            recoveryButton.setSymbol("lock.open")
            recoveryButton.isHidden = false
            rebuildKeyViewLoop()
        default:
            clearRecoveryAction()
        }
    }

    private func unlockSyncVaultThenReveal() {
        let reveal: () -> Void = { [weak self] in
            guard let self else { return }
            // A replacement typed in the meantime must not be overwritten by the stored value.
            guard self.needsStoredValue else {
                self.setError("")
                self.clearRecoveryAction()
                return
            }
            self.authenticateThenReveal()
        }
        guard let packageURL = store.activePackageURL, vaultCoordinator.isSyncVaultLocked(in: packageURL) else {
            reveal()
            return
        }
        MissingSecretPrompt.unlockSyncVault(
            in: packageURL,
            from: view.window,
            coordinator: vaultCoordinator,
            loc: loc,
            retry: reveal
        )
    }

    @objc private func recoveryTapped() {
        guard let existing, let failure = pendingRecoveryFailure, !isAuthenticating, !isSaving else { return }
        if case .secretUnavailable = failure {
            unlockSyncVaultThenReveal()
            return
        }
        secretAccessCoordinator.recover(from: failure, for: existing.snippetAdapter) { [weak self] outcome in
            guard let self else { return }
            switch outcome {
            case .recovered:
                self.authenticateThenReveal()
            case .cancelled:
                // User dismissed the recovery alert; keep the inline recovery control without an error.
                break
            case .failed:
                if let notice = AppDelegate.unrecoveredSecretAccessNotice(
                    for: failure,
                    snippet: existing.snippetAdapter,
                    loc: self.loc
                ) {
                    self.setError(notice.message)
                }
            }
        }
    }

    private func setError(_ message: String) {
        errorLabel.stringValue = message
        if !message.isEmpty {
            if let customAnnounce {
                customAnnounce(message, .high)
            } else {
                vaultAccessibilityCoordinator.announceErrorMessage(
                    message,
                    priority: .high,
                    deduplicate: false
                )
            }
        }
    }

    /// Editing an existing secret never prefills its value, so Show had nothing to swap in: it
    /// flipped the caption over a blank field and claimed the value was on screen. Fetch it
    /// first — through the one gated resolver, so this surface cannot become the path around
    /// Touch ID that the next one copies.
    @objc private func toggleReveal() {
        guard !isSaving else { return }
        if !isRevealed, needsStoredValue {
            authenticateThenReveal()
            return
        }
        swapValueTwins()
    }

    /// True only when Show would otherwise present an empty field: the secret is already stored,
    /// its value has not been fetched yet, and the user has not typed a replacement over it.
    private var needsStoredValue: Bool {
        existing != nil && !hasLoadedStoredValue && secretValue.isEmpty
    }

    /// Nothing reaches the screen until the gate says so: on cancellation or failure the value
    /// stays concealed, so a refused prompt can never be mistaken for an empty secret.
    private func authenticateThenReveal() {
        guard let existing, !isAuthenticating, !isSaving else { return }
        let focusCheckpoint = vaultAccessibilityCoordinator.captureFocusCheckpoint(for: revealButton)
        isAuthenticating = true
        setError("")
        clearRecoveryAction()
        applyRevealState()
        rebuildKeyViewLoop()
        if let customAnnounce {
            customAnnounce(loc.s("secrets.value.authenticating"), .medium)
        } else {
            vaultAccessibilityCoordinator.announceAuthStarted()
        }
        revealStoredValue(existing.snippetAdapter) { [weak self] result in
            guard let self else { return }
            self.isAuthenticating = false
            switch result {
            case .success(.secret(let value)):
                self.hasLoadedStoredValue = true
                self.loadedValueDigest = Self.digest(value)
                self.clearRecoveryAction()
                // The concealed twin is the installed one here, so the swap carries it across.
                self.valueFieldPair.stringValue = value
                self.swapValueTwins()
            case .success(.plainText):
                self.applyRevealState()
                self.rebuildKeyViewLoop()
                self.setError(self.loc.s("editor.transaction.secretReadFailed"))
            case .failure(let failure):
                self.applyRevealState()
                self.rebuildKeyViewLoop()
                // A dismissed prompt is the user's own decision, already visible to them.
                if !failure.isSilent {
                    self.setError(self.revealFailureMessage(failure))
                    self.configureRecoveryAction(for: failure)
                }
            }
            focusCheckpoint.restore(if: !self.isSaving)
        }
    }

    /// Why the value could not be shown, in the words the copy flow already uses for the same
    /// failures — a reveal blocked by a locked keychain must not say "no secret stored", because
    /// that sends the user to re-enter a value they have not lost.
    private func revealFailureMessage(_ failure: SecretMenuFlow.ResolveFailure) -> String {
        switch failure {
        case .secretUnavailable:
            return MissingSecretPrompt.message(title: draft.displayTitle, libraryURL: store.activePackageURL, loc: loc)
        case .keychainLocked:
            return loc.s("secret.keychainLocked.message")
        case .migrationRequired(let pendingCount):
            return loc.s("secret.migrate.message", "\(pendingCount)")
        case .authenticationFailed(let reason):
            // The system's own wording for a lockout is more accurate than anything we invent.
            return reason.isEmpty ? loc.s("secret.auth.failed") : reason
        case .selectionChanged:
            return loc.s("manager.action.stale.message")
        case .authenticationCancelled, .emptySnippet, .imageSnippet, .aiTransformSnippet, .macroFailed, .needsFillIn:
            // A secret resolves inside the resolver's `isSecret` branch and never reaches the
            // snippet failures; a cancellation is answered silently before this is reached.
            return loc.s("editor.transaction.secretReadFailed")
        }
    }

    /// Swaps the concealed and plain twins in place via `ConcealableFieldPair`, preserving
    /// focus in unrelated fields (such as `nameField` or `tagsField`) and transferring focus
    /// and caret position only when the outgoing value twin owned first responder.
    private func swapValueTwins() {
        let targetWindow = (!isSaving && isViewLoaded) ? view.window : nil
        guard valueFieldPair.setRevealed(!isRevealed, window: targetWindow) else { return }
        applyRevealState()
        rebuildKeyViewLoop()
        let transitionKey = isRevealed ? "secrets.value.revealed" : "secrets.value.concealed"
        if let customAnnounce {
            customAnnounce(loc.s(transitionKey), .medium)
        } else {
            vaultAccessibilityCoordinator.announceLocalized(
                key: transitionKey,
                priority: .medium,
                deduplicate: false
            )
        }
    }

    @discardableResult
    func rebuildKeyViewLoop(in window: NSWindow? = nil) -> [NSView] {
        let formSection: [NSView] = [nameField, activeValueField, revealButton, tagsField, enabledButton, recoveryButton]
        let footerSection: [NSView] = [cancelButton, saveButton].compactMap { $0 }
        let targetWindow = window ?? (isViewLoaded ? view.window : nil)
        let active = keyViewLoopCoordinator.update(
            sections: [formSection, footerSection],
            in: targetWindow,
            preferredInitialFirstResponder: nameField
        )
        ensureFirstResponderIsEligible(
            in: targetWindow,
            orderedCandidates: formSection + footerSection,
            activeViews: active
        )
        return active
    }

    private func ensureFirstResponderIsEligible(
        in window: NSWindow?,
        orderedCandidates: [NSView],
        activeViews: [NSView]
    ) {
        guard let window, !activeViews.isEmpty, let focused = focusedControl(in: window) else { return }
        guard !KeyViewLoopCoordinator.isEligible(focused) else { return }
        if let index = orderedCandidates.firstIndex(where: { $0 === focused }) {
            let tail = orderedCandidates.suffix(from: orderedCandidates.index(after: index))
            let head = orderedCandidates.prefix(upTo: index)
            if let next = (Array(tail) + Array(head)).first(where: { candidate in
                activeViews.contains(where: { $0 === candidate })
            }) {
                _ = window.makeFirstResponder(next)
                return
            }
        }
        _ = window.makeFirstResponder(activeViews[0])
    }

    private func focusedControl(in window: NSWindow) -> NSView? {
        guard let responderView = window.firstResponder as? NSView else { return nil }
        if let textView = responderView as? NSTextView, let delegateView = textView.delegate as? NSView {
            return delegateView
        }
        return responderView
    }

    private func focusValidationField(_ field: NSView) {
        field.scrollToVisible(field.bounds)
        view.window?.makeFirstResponder(field)
    }

    private func applySavingState(announce: Bool = false) {
        let editable = !isSaving
        nameField.isEnabled = editable
        valueFieldPair.isEnabled = editable
        tagsField.isEnabled = editable
        enabledButton.isEnabled = editable
        revealButton.isEnabled = editable && !isAuthenticating
        recoveryButton.isEnabled = editable
        cancelButton?.isEnabled = editable
        saveButton?.isEnabled = editable
        saveButton?.title = loc.s(isSaving ? "editor.saving.button" : "secrets.save")
        savingStatusStack?.isHidden = !isSaving
        if isSaving && !DevTypeAccessibility.reduceMotion {
            savingSpinner?.startAnimation(nil)
        } else {
            savingSpinner?.stopAnimation(nil)
        }
        if announce && isSaving {
            if let customAnnounce {
                customAnnounce(loc.s("editor.saving"), .medium)
            } else {
                vaultAccessibilityCoordinator.announceLocalized(
                    key: "editor.saving",
                    priority: .medium,
                    deduplicate: false
                )
            }
        }
        rebuildKeyViewLoop()
    }

    private func applyRevealState() {
        if isAuthenticating {
            authSpinner.isHidden = false
            if DevTypeAccessibility.reduceMotion {
                authSpinner.stopAnimation(nil)
            } else {
                authSpinner.startAnimation(nil)
            }
            revealButton.isEnabled = false
            revealButton.title = loc.s("secrets.value.authenticating")
            revealButton.setSymbol(nil)
        } else {
            authSpinner.stopAnimation(nil)
            authSpinner.isHidden = true
            revealButton.isEnabled = !isSaving
            revealButton.title = loc.s(isRevealed ? "secrets.value.hide" : "secrets.value.show")
            revealButton.setSymbol(isRevealed ? "eye.slash" : "eye")
        }
        revealNotice.isHidden = !isRevealed
        let showUnchanged = existing != nil && !isRevealed && !hasLoadedStoredValue && secretValue.isEmpty
        unchangedHint.isHidden = !showUnchanged
        valueField.setAccessibilityHelp(showUnchanged ? unchangedHint.stringValue : nil)
        if !isAuthenticating && !isRevealed && needsStoredValue {
            let availability = biometricGate.availability()
            let requiresAuth = BiometricGate.shouldGate(
                isSecret: true,
                preferenceEnabled: SecretPreferences.requireBiometry(
                    defaults: defaults,
                    availability: availability
                ),
                availability: availability
            )
            if requiresAuth {
                switch availability {
                case .biometry(let name):
                    revealButton.setAccessibilityHelp(loc.s("secrets.value.reveal.biometryHelp", name))
                case .passwordOnly:
                    revealButton.setAccessibilityHelp(loc.s("secrets.value.reveal.passwordHelp"))
                case .unavailable:
                    revealButton.setAccessibilityHelp(nil)
                }
            } else {
                revealButton.setAccessibilityHelp(nil)
            }
        } else {
            revealButton.setAccessibilityHelp(nil)
        }
    }

    @objc func saveTapped() {
        guard !isSaving else { return }
        let name = nameField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.count <= 256 else {
            setError(loc.s("secrets.name.required"))
            focusValidationField(nameField)
            return
        }
        let value = secretValue
        guard existing != nil || !value.isEmpty else {
            setError(loc.s("editor.secret.placeholder"))
            focusValidationField(activeValueField)
            return
        }
        var candidate = draft
        candidate.title = name
        candidate.label = ""
        candidate.tags = tagsField.stringValue.split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        candidate.enabled = enabledButton.state == .on
        candidate.updatedAt = Date()
        isSaving = true
        applySavingState(announce: true)
        transaction.saveAsync(
            on: store.mutationQueue,
            snippet: candidate.snippetAdapter,
            existing: existing?.snippetAdapter,
            pickedImageURL: nil,
            secretIntent: value.isEmpty ? .unchanged : .set(value),
            groupID: nil,
            persist: { [store, existing] _, _ in
                .mutating(store: store, mutation: { groups in
                    SecretLibraryEdit.applying(candidate, replacing: existing, to: &groups)
                }, finalize: { _, _ in })
            },
            completion: { [weak self] outcome in
                guard let self else { return }
                self.isSaving = false
                self.applySavingState()
                switch outcome {
                case .committed:
                    self.markSecretVaultConfiguredIfEligible()
                    self.clearValueFields()
                    self.onDismiss()
                case .committedWithWarning:
                    self.markSecretVaultConfiguredIfEligible()
                    self.setError(self.loc.s("editor.transaction.commitWarning.message"))
                case .failed(let failure):
                    let key: String
                    switch failure {
                    case .secretRead: key = "editor.transaction.secretReadFailed"
                    case .secretWrite: key = "editor.transaction.secretWriteFailed"
                    case .rollback: key = "editor.transaction.rollbackFailed"
                    case .persistence: key = "secrets.save.failed"
                    case .imageStaging, .rtfdStaging, .commitCleanup: key = "editor.transaction.commitWarning.message"
                    }
                    self.setError(self.loc.s(key))
                }
            }
        )
    }

    private func currentMetadataSnapshot() -> MetadataSnapshot {
        MetadataSnapshot(
            name: nameField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines),
            tags: tagsField.stringValue.split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty },
            enabled: enabledButton.state == .on
        )
    }

    private var hasModifiedSecretValue: Bool {
        let current = secretValue
        if let loadedValueDigest {
            return SHA256.hash(data: Data(current.utf8)) != loadedValueDigest
        }
        return !current.isEmpty
    }

    var hasUnsavedChanges: Bool {
        guard isViewLoaded else { return false }
        if let initialMetadataSnapshot, currentMetadataSnapshot() != initialMetadataSnapshot {
            return true
        }
        return hasModifiedSecretValue
    }

    @objc func cancelTapped() {
        guard !isSaving else { return }
        if let onRequestCancel {
            onRequestCancel()
            return
        }
        if prepareForDiscard() {
            onDismiss()
        }
    }

    func prepareForDiscard() -> Bool {
        guard !isSaving else { return false }
        guard transaction.cancel() == .clean else {
            setError(loc.s("editor.transaction.rollbackFailed"))
            return false
        }
        clearValueFields()
        return true
    }

    private func markSecretVaultConfiguredIfEligible() {
        let availability = biometricGate.availability()
        let requireBiometry = SecretPreferences.requireBiometry(
            defaults: defaults,
            availability: availability
        )
        if OnboardingChecklistStore.shouldMarkSecretVaultConfigured(
            hasSecrets: true,
            availability: availability,
            requireBiometry: requireBiometry
        ) {
            checklistStore.markSecretVaultConfigured()
        }
    }

    /// Both twins, always: the hidden one still holds whatever was typed before the last toggle
    /// if it is not cleared, and a dismissed editor must not leave a value anywhere in the view
    /// tree for a later reader to find.
    private func clearValueFields() {
        valueFieldPair.clear()
        loadedValueDigest = nil
    }
}

enum SecretEditorSheet {
    static let panelSize = NSSize(width: 480, height: 410)
    private static let presenter = ModalSheetPresenter(context: "SecretEditor")

    static var isOpen: Bool { presenter.isOpen }

    static func present(
        from host: NSWindow?,
        existing: SecretModel?,
        store: SnippetStore = .shared,
        resources: SnippetEditResourceAccess = .live,
        loc: LocalizationManager = .shared,
        checklistStore: OnboardingChecklistStore = .shared,
        biometricGate: BiometricGate = .shared,
        defaults: UserDefaults = .standard,
        secretAccessCoordinator: SecretAccessCoordinator = .shared,
        vaultAccessibilityCoordinator: SecretVaultAccessibilityCoordinator = .shared,
        vaultCoordinator: SecretVaultOperationCoordinator? = nil,
        revealStoredValue: SecretEditorController.GatedSecretRead? = nil
    ) {
        if presenter.isOpen { return }
        if let host, host.attachedSheet != nil { return }
        let panelTitle = loc.s(existing == nil ? "secrets.add" : "secrets.edit")
        let panel = SecretEditorKeyablePanel(
            contentRect: NSRect(origin: .zero, size: panelSize),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        panel.configureTitle(panelTitle)
        panel.keyboardPolicy = .form
        let controller = SecretEditorController(
            existing: existing,
            store: store,
            resources: resources,
            loc: loc,
            revealStoredValue: revealStoredValue,
            checklistStore: checklistStore,
            biometricGate: biometricGate,
            defaults: defaults,
            secretAccessCoordinator: secretAccessCoordinator,
            vaultAccessibilityCoordinator: vaultAccessibilityCoordinator,
            vaultCoordinator: vaultCoordinator,
            onDismiss: {
                presenter.dismiss()
            }
        )
        controller.onRequestCancel = { [weak controller] in
            presenter.requestCancel(
                loc: loc,
                canDiscard: { controller?.prepareForDiscard() ?? true }
            )
        }
        panel.contentViewController = controller
        panel.dtLockContentSize(panelSize)
        panel.submitHandler = { [weak controller] in
            controller?.saveTapped()
        }
        panel.cancelHandler = { [weak controller] in
            controller?.cancelTapped()
        }
        presenter.present(
            window: panel,
            controller: controller,
            from: host,
            initialFocus: {
                panel.makeFirstResponder(controller.nameField)
            }
        )
    }

    static func dismiss() {
        presenter.dismiss()
    }
}
