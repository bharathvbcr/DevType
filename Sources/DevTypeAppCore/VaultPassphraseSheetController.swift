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

    private let passphraseField = ThemedSecureTextField()
    private let confirmPassphraseField = ThemedSecureTextField()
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

    var passphraseFieldForTesting: NSSecureTextField { passphraseField }
    var confirmPassphraseFieldForTesting: NSSecureTextField { confirmPassphraseField }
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

        passphraseField.identifier = .init("vault.passphrase.primary")
        passphraseField.placeholderString = loc.s("secrets.vault.passphrase.placeholder")
        passphraseField.setAccessibilityLabel(loc.s("secrets.vault.passphrase.placeholder"))
        passphraseField.delegate = self
        passphraseField.translatesAutoresizingMaskIntoConstraints = false

        confirmPassphraseField.identifier = .init("vault.passphrase.confirm")
        confirmPassphraseField.placeholderString = loc.s("secrets.vault.passphrase.confirmPlaceholder")
        confirmPassphraseField.setAccessibilityLabel(loc.s("secrets.vault.passphrase.confirmPlaceholder"))
        confirmPassphraseField.delegate = self
        confirmPassphraseField.translatesAutoresizingMaskIntoConstraints = false
        confirmPassphraseField.isHidden = mode == .unlockExisting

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

        var stackViews: [NSView] = [header, passphraseField]
        if mode != .unlockExisting {
            stackViews.append(confirmPassphraseField)
        }
        stackViews.append(contentsOf: [validationLabel, busyRow, footer])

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
            passphraseField.widthAnchor.constraint(equalTo: stack.widthAnchor),
            validationLabel.widthAnchor.constraint(equalTo: stack.widthAnchor),
            busyRow.widthAnchor.constraint(equalTo: stack.widthAnchor),
            footer.widthAnchor.constraint(equalTo: stack.widthAnchor)
        ]
        if mode != .unlockExisting {
            constraints.append(confirmPassphraseField.widthAnchor.constraint(equalTo: stack.widthAnchor))
        }
        NSLayoutConstraint.activate(constraints)

        applyValidationState(announce: false)
        rebuildKeyViewLoop()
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
        if busy, let window = view.window {
            let disablingControls: [NSView] = [
                passphraseField,
                confirmPassphraseField,
                cancelButton,
                submitButton
            ].compactMap { $0 }
            if disablingControls.contains(where: { Self.ownsFirstResponder($0, in: window) }) {
                _ = window.makeFirstResponder(nil)
            }
        }
        passphraseField.isEnabled = !busy
        confirmPassphraseField.isEnabled = !busy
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
        validationLabel.stringValue = message
        validationLabel.isHidden = message.isEmpty
        submitButton?.isEnabled = false
        rebuildKeyViewLoop()
        if !message.isEmpty {
            announcementCoordinator.announceImmediate(message, priority: .high, deduplicate: false)
        }
        view.window?.makeFirstResponder(passphraseField)
    }

    /// Clears both secure text fields and their active field editors so the UI stops holding the
    /// passphrase. This is not memory zeroing: Swift `String` copies already taken (the value
    /// passed to `onSubmit`, AppKit's internal copies) cannot be wiped from here.
    func clearPassphraseBuffers() {
        if let editor = passphraseField.currentEditor() as? NSTextView {
            editor.string = ""
        }
        if let editor = confirmPassphraseField.currentEditor() as? NSTextView {
            editor.string = ""
        }
        passphraseField.stringValue = ""
        confirmPassphraseField.stringValue = ""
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
        rebuildKeyViewLoop()

        if announce, !message.isEmpty {
            announcementCoordinator.announceCoalesced(message, priority: .medium)
        }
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
