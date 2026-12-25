import AppKit
import ExpanderEngine

final class VaultPassphraseKeyablePanel: FormKeyablePanel {
    override var canBecomeMain: Bool { false }
}

/// Native `FormKeyablePanel` sheet for creating or unlocking an encrypted `.devtypevault`
/// or `secrets.syncvault` passphrase. Validates length and confirmation match inline, connects
/// Tab focus via `KeyViewLoopCoordinator`, displays an inline KDF busy spinner, announces
/// validation and status changes via `VoiceOverAnnouncementCoordinator`, and zeroes passphrase
/// text buffers on submit, cancel, and `deinit`.
final class VaultPassphraseSheetController: NSViewController, NSTextFieldDelegate {
    enum Mode: Equatable {
        case createNew(minimumLength: Int)
        case unlockExisting
    }

    struct Copy: Equatable {
        let createTitleKey: String
        let createMessageKey: String
        let createSubmitKey: String
        let unlockTitleKey: String
        let unlockMessageKey: String
        let unlockSubmitKey: String

        static let backupVault = Copy(
            createTitleKey: "secrets.vault.passphrase.new.title",
            createMessageKey: "secrets.vault.passphrase.new.message",
            createSubmitKey: "secrets.vault.passphrase.continue",
            unlockTitleKey: "secrets.vault.passphrase.enter.title",
            unlockMessageKey: "secrets.vault.passphrase.enter.message",
            unlockSubmitKey: "secrets.vault.passphrase.unlock"
        )

        static let syncVault = Copy(
            createTitleKey: "secrets.syncVault.passphrase.new.title",
            createMessageKey: "secrets.syncVault.passphrase.new.message",
            createSubmitKey: "secrets.vault.passphrase.continue",
            unlockTitleKey: "secrets.syncVault.passphrase.unlock.title",
            unlockMessageKey: "secrets.syncVault.passphrase.unlock.message",
            unlockSubmitKey: "secrets.vault.passphrase.unlock"
        )
    }

    struct ValidationState: Equatable {
        let isValid: Bool
        let errorMessage: String?
    }

    private let mode: Mode
    private let copy: Copy
    private let loc: LocalizationManager
    let keyViewLoopCoordinator = KeyViewLoopCoordinator()
    let announcementCoordinator: VoiceOverAnnouncementCoordinator
    private let onSubmit: (String, VaultPassphraseSheetController) -> Void
    private let onCancel: () -> Void

    private let passphrasePair = ConcealableFieldPair()
    private let confirmPassphrasePair = ConcealableFieldPair()
    /// Advice on a new passphrase. Never the reason Continue is disabled.
    private let strengthLabel = DevTypeTheme.makeLabel(
        "",
        style: .caption2,
        color: DevTypeTheme.textSecondary,
        wrapping: true
    )
    private var strength = PassphraseStrength.tooShort
    /// The verdict VoiceOver last heard, so typing within one verdict stays quiet.
    private var announcedStrength = PassphraseStrength.tooShort
    private var revealButton: CapsuleButton?
    private let validationLabel = DevTypeTheme.makeLabel(
        "",
        style: .caption2,
        weight: .medium,
        color: DevTypeTheme.accentBright,
        wrapping: true
    )
    private let busySpinner = NSProgressIndicator()
    private let busyStatusLabel = DevTypeTheme.makeLabel(
        "",
        style: .caption2,
        color: DevTypeTheme.textSecondary,
        wrapping: true
    )
    private let busyRow = NSStackView()
    private var cancelButton: CapsuleButton?
    private var submitButton: CapsuleButton?

    private var isBusy = false
    private var hasAttemptedSubmit = false
    private var externalErrorMessage: String?

    private var titleLabelForTestingStorage: NSTextField?
    private var subtitleLabelForTestingStorage: NSTextField?

    private var passphraseField: NSTextField { passphrasePair.activeField }
    private var confirmPassphraseField: NSTextField { confirmPassphrasePair.activeField }

    /// The concealed twins: what the sheet shows until the user asks to see the passphrase.
    var passphraseFieldForTesting: NSSecureTextField { passphrasePair.concealedField }
    var confirmPassphraseFieldForTesting: NSSecureTextField { confirmPassphrasePair.concealedField }
    var revealedPassphraseFieldForTesting: NSTextField { passphrasePair.revealedField }
    var revealedConfirmPassphraseFieldForTesting: NSTextField { confirmPassphrasePair.revealedField }
    var revealButtonForTesting: NSButton? { revealButton }
    var isRevealedForTesting: Bool { passphrasePair.isRevealed }
    var strengthTextForTesting: String { strengthLabel.isHidden ? "" : strengthLabel.stringValue }
    var submitButtonForTesting: NSButton? { submitButton }
    var cancelButtonForTesting: NSButton? { cancelButton }
    var busySpinnerForTesting: NSProgressIndicator { busySpinner }
    var validationTextForTesting: String { validationLabel.stringValue }
    var titleTextForTesting: String { titleLabelForTestingStorage?.stringValue ?? "" }
    var subtitleTextForTesting: String { subtitleLabelForTestingStorage?.stringValue ?? "" }
    var isBusyForTesting: Bool { isBusy }

    init(
        mode: Mode,
        copy: Copy = .backupVault,
        loc: LocalizationManager = .shared,
        announcementCoordinator: VoiceOverAnnouncementCoordinator = VoiceOverAnnouncementCoordinator(),
        onSubmit: @escaping (String, VaultPassphraseSheetController) -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.mode = mode
        self.copy = copy
        self.loc = loc
        self.announcementCoordinator = announcementCoordinator
        self.onSubmit = onSubmit
        self.onCancel = onCancel
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        announcementCoordinator.reset()
        clearPassphraseBuffers()
    }

    /// Pure validation helper so length and confirmation rules are deterministic and value-free.
    static func validate(
        passphrase: String,
        confirmation: String,
        mode: Mode,
        showEmptyErrors: Bool = false,
        loc: LocalizationManager = .shared
    ) -> ValidationState {
        switch mode {
        case .createNew(let minimumLength):
            if passphrase.isEmpty && confirmation.isEmpty {
                return ValidationState(
                    isValid: false,
                    errorMessage: showEmptyErrors
                        ? loc.s("secrets.vault.passphrase.tooShort", "\(minimumLength)")
                        : nil
                )
            }
            if passphrase.count < minimumLength {
                return ValidationState(
                    isValid: false,
                    errorMessage: loc.s("secrets.vault.passphrase.tooShort", "\(minimumLength)")
                )
            }
            // Spaces inside a passphrase are fine and are never trimmed; only spaces is a typo.
            if passphrase.allSatisfy(\.isWhitespace) {
                return ValidationState(isValid: false, errorMessage: loc.s("secrets.vault.passphrase.blank"))
            }
            if confirmation.isEmpty {
                return ValidationState(
                    isValid: false,
                    errorMessage: showEmptyErrors ? loc.s("secrets.vault.passphrase.mismatch") : nil
                )
            }
            if passphrase != confirmation {
                return ValidationState(
                    isValid: false,
                    errorMessage: loc.s("secrets.vault.passphrase.mismatch")
                )
            }
            return ValidationState(isValid: true, errorMessage: nil)

        case .unlockExisting:
            if passphrase.isEmpty {
                return ValidationState(isValid: false, errorMessage: nil)
            }
            return ValidationState(isValid: true, errorMessage: nil)
        }
    }

    static func titleKey(for mode: Mode, copy: Copy = .backupVault) -> String {
        switch mode {
        case .createNew:
            return copy.createTitleKey
        case .unlockExisting:
            return copy.unlockTitleKey
        }
    }

    override func loadView() {
        let initialHeight: CGFloat = mode == .unlockExisting ? 236 : 276
        let root = ThemedSurfaceView(
            frame: NSRect(x: 0, y: 0, width: 440, height: initialHeight),
            background: { DevTypeTheme.windowBackground }
        )
        view = root

        let titleKey = Self.titleKey(for: mode, copy: copy)
        let messageText: String
        let submitKey: String
        switch mode {
        case .createNew(let minimumLength):
            messageText = loc.s(copy.createMessageKey, "\(minimumLength)")
            submitKey = copy.createSubmitKey
        case .unlockExisting:
            messageText = loc.s(copy.unlockMessageKey)
            submitKey = copy.unlockSubmitKey
        }

        let badge = IconBadgeView(
            symbol: "lock.shield.fill",
            tint: DevTypeTheme.accent,
            size: 34,
            pointSize: 15
        )
        let titleLabel = DevTypeTheme.makeLabel(
            loc.s(titleKey),
            style: .title,
            weight: .semibold,
            color: DevTypeTheme.textPrimary,
            wrapping: true
        )
        let subtitleLabel = DevTypeTheme.makeLabel(
            messageText,
            style: .caption2,
            color: DevTypeTheme.textTertiary,
            wrapping: true
        )
        titleLabelForTestingStorage = titleLabel
        subtitleLabelForTestingStorage = subtitleLabel
        let headingStack = NSStackView(views: [titleLabel, subtitleLabel])
        headingStack.orientation = .vertical
        headingStack.alignment = .leading
        headingStack.spacing = 2
        headingStack.setContentHuggingPriority(.defaultLow, for: .horizontal)
        headingStack.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let header = NSStackView(views: [badge, headingStack])
        header.orientation = .horizontal
        header.alignment = .top
        header.spacing = 10

        let passphraseLabel = loc.s("secrets.vault.passphrase.placeholder")
        passphrasePair.configure(
            placeholder: passphraseLabel,
            delegate: self,
            concealedIdentifier: .init("vault.passphrase.primary"),
            revealedIdentifier: .init("vault.passphrase.primary.revealed")
        )
        passphrasePair.bindAccessibility(label: passphraseLabel, titleUIElement: nil)
        let passphraseRow = Self.makeFieldRow(for: passphrasePair)

        let confirmLabel = loc.s("secrets.vault.passphrase.confirmPlaceholder")
        confirmPassphrasePair.configure(
            placeholder: confirmLabel,
            delegate: self,
            concealedIdentifier: .init("vault.passphrase.confirm"),
            revealedIdentifier: .init("vault.passphrase.confirm.revealed")
        )
        confirmPassphrasePair.bindAccessibility(label: confirmLabel, titleUIElement: nil)
        let confirmRow = Self.makeFieldRow(for: confirmPassphrasePair)
        confirmPassphrasePair.concealedField.isHidden = mode == .unlockExisting

        let revealBtn = CapsuleButton(
            title: loc.s("secrets.vault.passphrase.show"),
            symbol: "eye",
            style: .secondary,
            target: self,
            action: #selector(toggleReveal)
        )
        revealBtn.identifier = .init("vault.passphrase.reveal")
        revealButton = revealBtn

        strengthLabel.identifier = .init("vault.passphrase.strength")
        strengthLabel.isHidden = true

        validationLabel.identifier = .init("vault.passphrase.validation")
        validationLabel.maximumNumberOfLines = 0
        validationLabel.lineBreakMode = .byWordWrapping
        validationLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        validationLabel.isHidden = true

        busySpinner.style = .spinning
        busySpinner.controlSize = .small
        busySpinner.isDisplayedWhenStopped = false
        busySpinner.translatesAutoresizingMaskIntoConstraints = false
        busySpinner.setAccessibilityLabel(loc.s("secrets.vault.passphrase.busy"))

        busyStatusLabel.maximumNumberOfLines = 0
        busyStatusLabel.lineBreakMode = .byWordWrapping
        busyStatusLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        busyRow.orientation = .horizontal
        busyRow.alignment = .centerY
        busyRow.spacing = 8
        busyRow.addArrangedSubview(busySpinner)
        busyRow.addArrangedSubview(busyStatusLabel)
        busyRow.isHidden = true

        let cancelBtn = CapsuleButton(
            title: loc.s("common.cancel"),
            style: .secondary,
            target: self,
            action: #selector(cancelTapped)
        )
        cancelBtn.identifier = .init("vault.passphrase.cancel")
        cancelBtn.keyEquivalent = "\u{1b}"
        cancelButton = cancelBtn

        let submitBtn = CapsuleButton(
            title: loc.s(submitKey),
            style: .primary,
            target: self,
            action: #selector(submitTapped)
        )
        submitBtn.identifier = .init("vault.passphrase.submit")
        submitBtn.keyEquivalent = "\r"
        submitButton = submitBtn

        let footerSpacer = NSView()
        footerSpacer.translatesAutoresizingMaskIntoConstraints = false
        footerSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let footer = NSStackView(views: [footerSpacer, cancelBtn, submitBtn])
        footer.orientation = .horizontal
        footer.alignment = .centerY
        footer.spacing = 8

        var stackViews: [NSView] = [header, passphraseRow]
        if mode != .unlockExisting {
            stackViews.append(confirmRow)
        }
        stackViews.append(contentsOf: [revealBtn, strengthLabel, validationLabel, busyRow, footer])

        let stack = NSStackView(views: stackViews)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.setCustomSpacing(14, after: header)
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)

        var constraints: [NSLayoutConstraint] = [
            root.widthAnchor.constraint(greaterThanOrEqualToConstant: 420),
            stack.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -20),
            stack.topAnchor.constraint(equalTo: view.topAnchor, constant: 18),
            stack.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -18),
            header.widthAnchor.constraint(equalTo: stack.widthAnchor),
            passphraseRow.widthAnchor.constraint(equalTo: stack.widthAnchor),
            strengthLabel.widthAnchor.constraint(equalTo: stack.widthAnchor),
            validationLabel.widthAnchor.constraint(equalTo: stack.widthAnchor),
            busyRow.widthAnchor.constraint(equalTo: stack.widthAnchor),
            footer.widthAnchor.constraint(equalTo: stack.widthAnchor)
        ]
        if mode != .unlockExisting {
            constraints.append(confirmRow.widthAnchor.constraint(equalTo: stack.widthAnchor))
        }
        NSLayoutConstraint.activate(constraints)

        applyValidationState(announce: false)
        rebuildKeyViewLoop()
    }

    /// One field wide. The pair swaps its twins inside this row, so a swap cannot shift the sheet.
    private static func makeFieldRow(for pair: ConcealableFieldPair) -> NSStackView {
        let row = NSStackView()
        row.orientation = .horizontal
        row.translatesAutoresizingMaskIntoConstraints = false
        for field in [pair.concealedField, pair.revealedField] {
            field.translatesAutoresizingMaskIntoConstraints = false
            field.setContentHuggingPriority(.init(1), for: .horizontal)
        }
        pair.install(in: row)
        return row
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        rebuildKeyViewLoop()
        view.window?.makeFirstResponder(passphraseField)
    }

    @discardableResult
    func rebuildKeyViewLoop(in panel: FormKeyablePanel? = nil) -> [NSView] {
        var fieldSection: [NSView] = [passphraseField]
        if mode != .unlockExisting {
            fieldSection.append(confirmPassphraseField)
        }
        if let revealButton { fieldSection.append(revealButton) }
        var actionSection: [NSView] = []
        if let cancelButton { actionSection.append(cancelButton) }
        if let submitButton { actionSection.append(submitButton) }
        let targetPanel = panel ?? (isViewLoaded ? view.window as? FormKeyablePanel : nil)
        return keyViewLoopCoordinator.update(
            sections: [fieldSection, actionSection],
            in: targetPanel,
            preferredInitialFirstResponder: passphraseField
        )
    }

    /// Transitions the sheet into or out of an inline KDF busy state, disabling input controls
    /// and showing an inline spinning progress indicator.
    func setBusy(_ busy: Bool, statusMessage: String? = nil) {
        isBusy = busy
        if busy { setRevealed(false, announce: false) }
        if busy, let window = view.window {
            let disablingControls: [NSView] = [
                passphraseField,
                confirmPassphraseField,
                revealButton,
                cancelButton,
                submitButton
            ].compactMap { $0 }
            if disablingControls.contains(where: { Self.ownsFirstResponder($0, in: window) }) {
                _ = window.makeFirstResponder(nil)
            }
        }
        passphrasePair.isEnabled = !busy
        confirmPassphrasePair.isEnabled = !busy
        revealButton?.isEnabled = !busy
        cancelButton?.isEnabled = !busy
        if busy {
            submitButton?.isEnabled = false
            let trimmedStatus = statusMessage?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let spinnerLabel = trimmedStatus.isEmpty
                ? loc.s("secrets.vault.passphrase.busy")
                : trimmedStatus
            busySpinner.setAccessibilityLabel(spinnerLabel)
            busyStatusLabel.stringValue = statusMessage ?? ""
            busyStatusLabel.isHidden = busyStatusLabel.stringValue.isEmpty
            busyRow.isHidden = false
            busySpinner.dtBindIndeterminateProgress(isRunning: true)
            if !trimmedStatus.isEmpty {
                announcementCoordinator.announceImmediate(trimmedStatus, priority: .medium, deduplicate: false)
            }
        } else {
            busySpinner.dtBindIndeterminateProgress(isRunning: false)
            busySpinner.setAccessibilityLabel(loc.s("secrets.vault.passphrase.busy"))
            busyRow.isHidden = true
            busyStatusLabel.stringValue = ""
            applyValidationState(announce: false)
            if let window = view.window,
               window.firstResponder == nil || window.firstResponder === window {
                _ = window.makeFirstResponder(passphraseField)
            }
        }
        rebuildKeyViewLoop()
    }

    /// Displays an inline value-free error (such as incorrect passphrase during unlock), clears
    /// passphrase buffers, announces the error via VoiceOver, and focuses the primary field so
    /// the user can retry without dismissing the sheet.
    func showInlineError(_ message: String) {
        setBusy(false)
        clearPassphraseBuffers()
        externalErrorMessage = message
        applyStrength()
        validationLabel.stringValue = message
        validationLabel.isHidden = message.isEmpty
        submitButton?.isEnabled = false
        rebuildKeyViewLoop()
        if !message.isEmpty {
            announcementCoordinator.announceImmediate(message, priority: .high, deduplicate: false)
        }
        view.window?.makeFirstResponder(passphraseField)
    }

    /// Clears all four text fields (both twins of each) and their active field editors so the UI
    /// stops holding the passphrase. This is not memory zeroing: Swift `String` copies already taken (the value
    /// passed to `onSubmit`, AppKit's internal copies) cannot be wiped from here.
    func clearPassphraseBuffers() {
        passphrasePair.clear()
        confirmPassphrasePair.clear()
    }

    @objc private func toggleReveal() {
        guard !isBusy else { return }
        setRevealed(!passphrasePair.isRevealed, announce: true)
    }

    /// Both fields together: comparing one shown passphrase with one hidden one helps nobody.
    private func setRevealed(_ revealed: Bool, announce: Bool) {
        let window = isViewLoaded ? view.window : nil
        let changed = passphrasePair.setRevealed(revealed, window: window)
        confirmPassphrasePair.setRevealed(revealed, window: window)
        guard changed else { return }
        revealButton?.title = loc.s(revealed ? "secrets.vault.passphrase.hide" : "secrets.vault.passphrase.show")
        revealButton?.setSymbol(revealed ? "eye.slash" : "eye")
        rebuildKeyViewLoop()
        if announce {
            // The state only, never the passphrase.
            announcementCoordinator.announceImmediate(
                loc.s(revealed ? "secrets.vault.passphrase.shown" : "secrets.vault.passphrase.hidden"),
                priority: .medium,
                deduplicate: false
            )
        }
    }

    override func viewWillDisappear() {
        super.viewWillDisappear()
        setRevealed(false, announce: false)
    }

    func controlTextDidChange(_ obj: Notification) {
        guard !isBusy else { return }
        externalErrorMessage = nil
        applyValidationState(announce: true)
    }

    private func applyValidationState(announce: Bool) {
        let state = Self.validate(
            passphrase: passphraseField.stringValue,
            confirmation: confirmPassphraseField.stringValue,
            mode: mode,
            showEmptyErrors: hasAttemptedSubmit,
            loc: loc
        )
        let message = externalErrorMessage ?? state.errorMessage ?? ""
        validationLabel.stringValue = message
        validationLabel.isHidden = message.isEmpty
        let shouldEnableSubmit = !isBusy && state.isValid
        if !shouldEnableSubmit,
           let submitButton,
           let window = isViewLoaded ? view.window : nil,
           Self.ownsFirstResponder(submitButton, in: window) {
            if passphraseField.isEnabled {
                _ = window.makeFirstResponder(passphraseField)
            } else if let cancelButton, cancelButton.isEnabled {
                _ = window.makeFirstResponder(cancelButton)
            } else {
                _ = window.makeFirstResponder(nil)
            }
        }
        submitButton?.isEnabled = shouldEnableSubmit
        applyStrength()
        rebuildKeyViewLoop()

        guard announce else { return }
        if !message.isEmpty {
            announcementCoordinator.announceCoalesced(message, priority: .medium)
        } else if strength != announcedStrength, !strengthLabel.isHidden {
            announcedStrength = strength
            announcementCoordinator.announceCoalesced(strengthLabel.stringValue, priority: .medium)
        }
    }

    /// Updates the advice line. Only for a new passphrase: rating one that already protects a
    /// file would help nobody but an onlooker.
    private func applyStrength() {
        guard case .createNew(let minimumLength) = mode else { return }
        strength = PassphraseStrength.evaluate(passphraseField.stringValue, minimumLength: minimumLength)
        let text: String
        let color: NSColor
        switch strength {
        case .tooShort:
            // The validation line already says so.
            text = ""
            color = DevTypeTheme.textSecondary
        case .weak:
            text = loc.s("secrets.vault.passphrase.strength.weak")
            color = DevTypeTheme.statusOrange
        case .fair:
            text = loc.s("secrets.vault.passphrase.strength.fair")
            color = DevTypeTheme.textSecondary
        case .strong:
            text = loc.s("secrets.vault.passphrase.strength.strong")
            color = DevTypeTheme.statusGreen
        }
        strengthLabel.stringValue = text
        strengthLabel.textColor = color
        strengthLabel.isHidden = text.isEmpty
    }

    private static func ownsFirstResponder(_ view: NSView, in window: NSWindow) -> Bool {
        guard let responder = window.firstResponder else { return false }
        if responder === view { return true }
        if let responderView = responder as? NSView, responderView.isDescendant(of: view) {
            return true
        }
        return false
    }

    @objc func submitTapped() {
        guard !isBusy else { return }
        hasAttemptedSubmit = true
        let state = Self.validate(
            passphrase: passphraseField.stringValue,
            confirmation: confirmPassphraseField.stringValue,
            mode: mode,
            showEmptyErrors: true,
            loc: loc
        )
        guard state.isValid else {
            applyValidationState(announce: false)
            if let errorMessage = state.errorMessage, !errorMessage.isEmpty {
                announcementCoordinator.announceImmediate(errorMessage, priority: .high, deduplicate: false)
            }
            return
        }

        let passphrase = passphraseField.stringValue
        setRevealed(false, announce: false)
        clearPassphraseBuffers()
        onSubmit(passphrase, self)
    }

    @objc func cancelTapped() {
        guard !isBusy else { return }
        clearPassphraseBuffers()
        onCancel()
    }
}

enum VaultPassphraseSheet {
    private static let presenter = ModalSheetPresenter(context: "VaultPassphrase")
    private weak static var activeController: VaultPassphraseSheetController?

    static var isOpen: Bool { presenter.isOpen }
    static var activeControllerForTesting: VaultPassphraseSheetController? {
        presenter.isOpen ? activeController : nil
    }

    @discardableResult
    static func present(
        from host: NSWindow?,
        mode: VaultPassphraseSheetController.Mode,
        copy: VaultPassphraseSheetController.Copy = .backupVault,
        loc: LocalizationManager = .shared,
        onSubmit: @escaping (String, VaultPassphraseSheetController) -> Void,
        onCancel: @escaping () -> Void
    ) -> VaultPassphraseSheetController? {
        if presenter.isOpen { return nil }
        let initialHeight: CGFloat = mode == .unlockExisting ? 236 : 276
        let panel = VaultPassphraseKeyablePanel(
            contentRect: NSRect(x: 0, y: 0, width: 440, height: initialHeight),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        panel.configureTitle(loc.s(VaultPassphraseSheetController.titleKey(for: mode, copy: copy)))
        panel.keyboardPolicy = .form

        let controller = VaultPassphraseSheetController(
            mode: mode,
            copy: copy,
            loc: loc,
            onSubmit: onSubmit,
            onCancel: {
                presenter.dismiss(afterDismiss: onCancel)
            }
        )
        panel.contentViewController = controller
        panel.submitHandler = { [weak controller] in
            controller?.submitTapped()
        }
        panel.cancelHandler = { [weak controller] in
            controller?.cancelTapped()
        }
        _ = controller.rebuildKeyViewLoop(in: panel)

        let targetHost = (host?.attachedSheet == nil) ? host : nil
        presenter.present(
            window: panel,
            controller: controller,
            from: targetHost,
            onExternalClose: { [weak controller] in
                controller?.clearPassphraseBuffers()
                onCancel()
            },
            initialFocus: { [weak controller] in
                if let field = controller?.passphraseFieldForTesting {
                    panel.makeFirstResponder(field)
                }
            }
        )
        activeController = controller
        return controller
    }

    static func dismiss(afterDismiss: (() -> Void)? = nil) {
        presenter.dismiss(afterDismiss: afterDismiss)
    }

    /// Whether `controller` is the sheet currently on screen (not one the user already closed).
    static func isPresenting(_ controller: VaultPassphraseSheetController) -> Bool {
        presenter.isPresenting(controller)
    }
}
