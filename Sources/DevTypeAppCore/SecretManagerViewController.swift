import AppKit
import ExpanderEngine

/// A table that answers the keyboard.
///
/// Delete is handled here rather than as a button key equivalent on purpose: a key equivalent
/// fires wherever focus happens to be, so ⌫ would delete the selected secret while the user was
/// editing the search field. Bound to the table, it can only fire when the list has focus.
private final class SecretTableView: NSTableView {
    var onReturn: () -> Void = {}
    var onDelete: () -> Void = {}
    var onCopy: () -> Void = {}

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 36, 76: onReturn()          // Return, numpad Enter
        case 51, 117: onDelete()         // Delete, forward delete
        default: super.keyDown(with: event)
        }
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if window?.firstResponder === self && KeyboardNavigation.isCopyShortcut(event) {
            onCopy()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

/// One secret, as two lines: what it is, and what it carries.
///
/// The value is never among the things it can render — `SecretModel` has no field holding one —
/// so the dots are a fixed mask rather than a redaction of something present.
private final class SecretRowView: NSView {
    private let titleLabel = DevTypeTheme.makeLabel("", style: .body, weight: .semibold, color: DevTypeTheme.textPrimary)
    private let maskLabel = DevTypeTheme.makeLabel("", style: .caption2, color: DevTypeTheme.textTertiary)
    private let detailLabel = DevTypeTheme.makeLabel("", style: .caption2, color: DevTypeTheme.textSecondary)
    private let disabledBadge = DevTypeTheme.makeLabel("", style: .tiny, weight: .semibold, color: DevTypeTheme.textTertiary)

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false
        disabledBadge.wantsLayer = true
        disabledBadge.layer?.cornerRadius = 4
        titleLabel.lineBreakMode = .byTruncatingTail
        detailLabel.lineBreakMode = .byTruncatingTail

        let top = NSStackView(views: [titleLabel, disabledBadge])
        top.orientation = .horizontal
        top.alignment = .firstBaseline
        top.spacing = 6
        let bottom = NSStackView(views: [maskLabel, detailLabel])
        bottom.orientation = .horizontal
        bottom.alignment = .firstBaseline
        bottom.spacing = 8
        let stack = NSStackView(views: [top, bottom])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 1
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -10),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(_ secret: SecretModel, loc: LocalizationManager) {
        titleLabel.stringValue = secret.displayTitle
        maskLabel.stringValue = "••••••••"
        detailLabel.stringValue = secret.tags.joined(separator: " · ")
        detailLabel.isHidden = secret.tags.isEmpty
        disabledBadge.stringValue = secret.enabled ? "" : "  " + loc.s("manager.filter.disabled") + "  "
        disabledBadge.isHidden = secret.enabled
        titleLabel.textColor = secret.enabled ? DevTypeTheme.textPrimary : DevTypeTheme.textTertiary
        toolTip = secret.displayTitle
        // One spoken string per row: VoiceOver should not make the reader assemble four labels.
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        setAccessibilityLabel(
            [secret.displayTitle,
             secret.tags.isEmpty ? nil : secret.tags.joined(separator: ", "),
             secret.enabled ? nil : loc.s("manager.filter.disabled")]
                .compactMap { $0 }.joined(separator: ", ")
        )
    }
}

final class SecretManagerViewController: NSViewController, NSTableViewDataSource, NSTableViewDelegate, NSMenuItemValidation {
    private let store: SnippetStore
    private let checklistStore: OnboardingChecklistStore
    private let biometricGate: BiometricGate
    private let preferencesDefaults: UserDefaults?
    private let notificationCenter: NotificationCenter
    private let secretClipboard: SecretClipboard
    private let clock: () -> Date
    private let onCopy: (SecretModel) -> Void
    private let onRepair: () -> Void
    private let onClearClipboard: (() -> Void)?
    private let loc: LocalizationManager
    private let protectionIcon = IconBadgeView(symbol: "touchid", tint: DevTypeTheme.textSecondary, size: 28, pointSize: 13)
    private let protectionTitleLabel = DevTypeTheme.makeLabel(
        "",
        style: .callout,
        weight: .medium,
        color: DevTypeTheme.textPrimary,
        wrapping: true
    )
    private let protectionNoteLabel = DevTypeTheme.makeLabel(
        "",
        style: .micro,
        color: DevTypeTheme.textTertiary,
        wrapping: true
    )
    private let requireBiometrySwitch = NSSwitch()
    private let search = NSSearchField()
    private var searchFieldHandoff: SearchFieldTableHandoffDelegate?
    private let table = SecretTableView()
    private let status = NSTextField(wrappingLabelWithString: "")
    private let lockStatusBadge = PillBadgeView(text: "", tint: DevTypeTheme.statusGray, showsDot: true)
    private let clearClipboardButton = CapsuleButton(title: "", symbol: "trash", style: .secondary, target: nil, action: nil)
    private var secrets: [SecretModel] = []
    private var listener: UUID?
    private var biometricObserver: UUID?
    private var clipboardObserver: UUID?
    private var preferencesObserver: NSObjectProtocol?
    private var countdownTimer: Timer?
    private var isViewVisible = false
    private var selectionButtons: [NSButton] = []
    private var actionButtons: [NSButton] = []
    private var copyButton: NSButton?
    private var repairButton: NSButton?
    private let emptyState = EmptyStateView(symbol: "key.fill", ctaIdentifier: "secrets.empty.cta")

    var lockStatusTextForTesting: String { lockStatusBadge.accessibilityValue() as? String ?? "" }
    var isCountdownTimerActiveForTesting: Bool { countdownTimer != nil }
    var isClearClipboardButtonVisibleForTesting: Bool { !clearClipboardButton.isHidden }
    var isRequireBiometrySwitchOnForTesting: Bool { requireBiometrySwitch.state == .on }
    var isRequireBiometrySwitchEnabledForTesting: Bool { requireBiometrySwitch.isEnabled }
    var protectionTitleForTesting: String { protectionTitleLabel.stringValue }
    var protectionNoteForTesting: String { protectionNoteLabel.stringValue }

    init(store: SnippetStore = .shared, loc: LocalizationManager = .shared,
         checklistStore: OnboardingChecklistStore = .shared,
         biometricGate: BiometricGate = .shared,
         preferencesDefaults: UserDefaults? = nil,
         notificationCenter: NotificationCenter = .default,
         secretClipboard: SecretClipboard = .shared,
         clock: @escaping () -> Date = Date.init,
         onCopy: @escaping (SecretModel) -> Void, onRepair: @escaping () -> Void,
         onClearClipboard: (() -> Void)? = nil) {
        self.store = store
        self.loc = loc
        self.checklistStore = checklistStore
        self.biometricGate = biometricGate
        self.preferencesDefaults = preferencesDefaults
        self.notificationCenter = notificationCenter
        self.secretClipboard = secretClipboard
        self.clock = clock
        self.onCopy = onCopy
        self.onRepair = onRepair
        self.onClearClipboard = onClearClipboard
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { nil }

    override func loadView() {
        let root = ThemedSurfaceView(
            frame: NSRect(x: 0, y: 0, width: 620, height: 470),
            background: { DevTypeTheme.windowBackground }
        )
        root.onPerformKeyEquivalent = { [weak self] event in
            guard let self else { return false }
            return KeyboardNavigation.handleSearchShortcut(event, searchField: self.search)
        }
        view = root

        let badge = IconBadgeView(symbol: "key.fill", tint: DevTypeTheme.accent, size: 34, pointSize: 15)
        let title = DevTypeTheme.makeLabel(loc.s("secrets.title"),
                                           style: .largeTitle, weight: .semibold, color: DevTypeTheme.textPrimary)
        let hint = DevTypeTheme.makeLabel(loc.s("secrets.hint"),
                                          style: .caption2, color: DevTypeTheme.textTertiary, wrapping: true)
        let headingText = NSStackView(views: [title, hint])
        headingText.orientation = .vertical
        headingText.alignment = .leading
        headingText.spacing = 2
        headingText.setContentHuggingPriority(.defaultLow, for: .horizontal)
        headingText.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        lockStatusBadge.identifier = .init("secrets.lockStatus")
        lockStatusBadge.setAccessibilityRole(.staticText)
        lockStatusBadge.setAccessibilityLabel(loc.s("secrets.lockStatus.axLabel"))

        let header = NSStackView(views: [badge, headingText, lockStatusBadge])
        header.orientation = .horizontal
        header.alignment = .top
        header.spacing = 10

        let protectionCard = makeProtectionBar()

        search.placeholderString = loc.s("menu.searchSecrets.placeholder")
        search.target = self
        search.action = #selector(reload)
        search.sendsSearchStringImmediately = true
        search.setAccessibilityLabel(loc.s("menu.searchSecrets.placeholder"))

        let column = NSTableColumn(identifier: .init("secret"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.headerView = nil
        table.dtBindRowHeight(base: 44)
        table.style = .inset
        table.backgroundColor = .clear
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.doubleAction = #selector(editSecret)
        table.onReturn = { [weak self] in self?.copySecret() }
        table.onDelete = { [weak self] in self?.deleteSecret() }
        table.onCopy = { [weak self] in self?.copySecret() }
        table.setAccessibilityLabel(loc.s("secrets.title"))

        let handoff = SearchFieldTableHandoffDelegate(
            searchField: search,
            tableView: table,
            onClearSearch: { [weak self] in self?.reload() }
        )
        searchFieldHandoff = handoff
        search.delegate = handoff

        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.translatesAutoresizingMaskIntoConstraints = false

        let card = GlassCardView(tint: DevTypeTheme.accent.withAlphaComponent(0.05))
        card.translatesAutoresizingMaskIntoConstraints = false
        card.contentView.addSubview(scroll)

        emptyState.isHidden = true
        card.contentView.addSubview(emptyState)

        status.dtBindFont(style: .caption2)
        status.textColor = .systemOrange

        let keyboardHint = DevTypeTheme.makeLabel(loc.s("secrets.keyboard.hint"),
                                                  style: .tiny, color: DevTypeTheme.textTertiary)

        let buttons = NSStackView()
        buttons.orientation = .horizontal
        buttons.spacing = 8
        // Symbols match the snippet manager's action bar: the two windows are siblings and should
        // not read as two different apps.
        actionButtons = []
        for (key, symbol, action, style) in [
            ("secrets.add", "plus", #selector(addSecret), CapsuleButton.Style.primary),
            ("secrets.edit", "pencil", #selector(editSecret), .secondary),
            ("menu.copySecret", "doc.on.doc", #selector(copySecret), .secondary),
            ("secrets.delete", "trash", #selector(deleteSecret), .destructive)
        ] {
            let button = CapsuleButton(title: loc.s(key), symbol: symbol, style: style, target: self, action: action)
            buttons.addArrangedSubview(button)
            actionButtons.append(button)
            if key != "secrets.add" { selectionButtons.append(button) }
            if key == "menu.copySecret" { copyButton = button }
            // Modifier-based only. An unmodified key equivalent fires from the search field too.
            if key == "secrets.add" { button.keyEquivalent = "n"; button.keyEquivalentModifierMask = .command }
            if key == "secrets.edit" { button.keyEquivalent = "e"; button.keyEquivalentModifierMask = .command }
        }
        let buttonSpacer = NSView()
        buttonSpacer.translatesAutoresizingMaskIntoConstraints = false
        buttonSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        buttons.addArrangedSubview(buttonSpacer)

        clearClipboardButton.title = loc.s("secrets.clearClipboard")
        clearClipboardButton.identifier = .init("secrets.clearClipboard")
        clearClipboardButton.target = self
        clearClipboardButton.action = #selector(clearClipboardTapped)
        clearClipboardButton.isHidden = !secretClipboard.hasOutstandingSecret

        let repair = CapsuleButton(title: loc.s("secrets.repair"), target: self, action: #selector(repairStorage))
        repair.toolTip = loc.s("secrets.repair.hint")
        repair.dtBindFont(style: .caption2, weight: .medium)
        repairButton = repair

        let footer = NSStackView(views: [keyboardHint, repair])
        footer.orientation = .horizontal
        footer.alignment = .centerY
        footer.spacing = 12

        let stack = NSStackView(views: [header, protectionCard, search, card, status, clearClipboardButton, buttons, footer])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        stack.setCustomSpacing(14, after: header)
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)

        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 24),
            stack.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -24),
            stack.topAnchor.constraint(equalTo: view.topAnchor, constant: 22),
            stack.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -22),
            header.widthAnchor.constraint(equalTo: stack.widthAnchor),
            protectionCard.widthAnchor.constraint(equalTo: stack.widthAnchor),
            search.widthAnchor.constraint(equalTo: stack.widthAnchor),
            card.widthAnchor.constraint(equalTo: stack.widthAnchor),
            status.widthAnchor.constraint(equalTo: stack.widthAnchor),
            buttons.widthAnchor.constraint(equalTo: stack.widthAnchor),
            footer.widthAnchor.constraint(equalTo: stack.widthAnchor),
            card.heightAnchor.constraint(greaterThanOrEqualToConstant: 160),
            scroll.leadingAnchor.constraint(equalTo: card.contentView.leadingAnchor, constant: 4),
            scroll.trailingAnchor.constraint(equalTo: card.contentView.trailingAnchor, constant: -4),
            scroll.topAnchor.constraint(equalTo: card.contentView.topAnchor, constant: 4),
            scroll.bottomAnchor.constraint(equalTo: card.contentView.bottomAnchor, constant: -4),
            emptyState.centerXAnchor.constraint(equalTo: card.contentView.centerXAnchor),
            emptyState.centerYAnchor.constraint(equalTo: card.contentView.centerYAnchor),
            emptyState.leadingAnchor.constraint(greaterThanOrEqualTo: card.contentView.leadingAnchor, constant: 24),
            emptyState.trailingAnchor.constraint(lessThanOrEqualTo: card.contentView.trailingAnchor, constant: -24)
        ])

        rebuildKeyViewLoop()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        listener = store.addGroupListener { [weak self] _ in
            DispatchQueue.main.async { self?.reload() }
        }
        biometricObserver = biometricGate.addStateObserver { [weak self] state in
            self?.refreshLockStatus(state: state)
        }
        clipboardObserver = secretClipboard.addObserver { [weak self] _ in
            self?.refreshClipboardAction()
        }
        preferencesObserver = notificationCenter.addObserver(
            forName: .devTypePreferencesChanged,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            self.refreshProtectionBar()
            self.refreshLockStatus()
            self.syncSecretVaultMilestone(hasSecrets: !self.store.loadSecrets().isEmpty)
        }
        refreshProtectionBar()
        reload()
        refreshLockStatus()
        refreshClipboardAction()
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        isViewVisible = true
        refreshProtectionBar()
        refreshLockStatus()
        refreshClipboardAction()
        // The list is what this window is for; typing should filter, but arrowing should work
        // without a click first.
        view.window?.makeFirstResponder(table)
    }

    override func viewWillDisappear() {
        super.viewWillDisappear()
        isViewVisible = false
        stopCountdownTimer()
    }

    deinit {
        countdownTimer?.invalidate()
        if let listener { store.removeListener(token: listener) }
        if let biometricObserver { biometricGate.removeStateObserver(biometricObserver) }
        if let clipboardObserver { secretClipboard.removeObserver(clipboardObserver) }
        if let preferencesObserver { notificationCenter.removeObserver(preferencesObserver) }
    }

    private func makeProtectionBar() -> GlassCardView {
        let bar = GlassCardView(tint: DevTypeTheme.accent.withAlphaComponent(0.05))
        bar.identifier = .init("secrets.protection.bar")
        bar.translatesAutoresizingMaskIntoConstraints = false

        protectionTitleLabel.translatesAutoresizingMaskIntoConstraints = false
        protectionNoteLabel.translatesAutoresizingMaskIntoConstraints = false

        let textStack = NSStackView(views: [protectionTitleLabel, protectionNoteLabel])
        textStack.orientation = .vertical
        textStack.alignment = .leading
        textStack.spacing = 1
        textStack.setContentHuggingPriority(.defaultLow, for: .horizontal)
        textStack.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        requireBiometrySwitch.controlSize = .small
        requireBiometrySwitch.identifier = .init("secrets.protection.switch")
        requireBiometrySwitch.target = self
        requireBiometrySwitch.action = #selector(requireBiometryChanged)
        requireBiometrySwitch.translatesAutoresizingMaskIntoConstraints = false
        requireBiometrySwitch.setContentHuggingPriority(.required, for: .horizontal)
        requireBiometrySwitch.setContentCompressionResistancePriority(.required, for: .horizontal)

        let row = NSStackView(views: [protectionIcon, textStack, requireBiometrySwitch])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 10
        row.translatesAutoresizingMaskIntoConstraints = false
        bar.contentView.addSubview(row)

        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: bar.contentView.leadingAnchor, constant: 12),
            row.trailingAnchor.constraint(equalTo: bar.contentView.trailingAnchor, constant: -12),
            row.topAnchor.constraint(equalTo: bar.contentView.topAnchor, constant: 10),
            row.bottomAnchor.constraint(equalTo: bar.contentView.bottomAnchor, constant: -10)
        ])
        return bar
    }

    private var resolvedPreferencesDefaults: UserDefaults {
        preferencesDefaults ?? .standard
    }

    func refreshProtectionBar() {
        let availability = biometricGate.availability()
        let required = SecretPreferences.requireBiometry(
            defaults: resolvedPreferencesDefaults,
            availability: availability
        )
        requireBiometrySwitch.isEnabled = availability.canGate
        requireBiometrySwitch.state = required ? .on : .off

        let title: String
        let note: String
        let axLabel: String
        let symbol: String
        switch availability {
        case .biometry(let name):
            title = loc.s("secrets.protection.title.biometry", name)
            note = loc.s(required ? "secrets.protection.note.biometry" : "secrets.protection.note.off")
            axLabel = loc.s("secrets.protection.switch.axLabel.biometry", name)
            symbol = "touchid"
        case .passwordOnly:
            title = loc.s("secrets.protection.title.password")
            note = loc.s(required ? "secrets.protection.note.password" : "secrets.protection.note.off")
            axLabel = loc.s("secrets.protection.switch.axLabel.password")
            symbol = "lock.shield"
        case .unavailable:
            title = loc.s("secrets.protection.title.unavailable")
            note = loc.s("secrets.protection.note.unavailable")
            axLabel = loc.s("secrets.protection.switch.axLabel.unavailable")
            symbol = "lock.shield"
        }

        protectionIcon.setSymbol(
            symbol,
            tint: required ? DevTypeTheme.accent : DevTypeTheme.textSecondary
        )
        protectionTitleLabel.stringValue = title
        protectionNoteLabel.stringValue = note
        requireBiometrySwitch.setAccessibilityLabel(axLabel)
        requireBiometrySwitch.setAccessibilityHelp(note)
        rebuildKeyViewLoop()
    }

    @objc private func requireBiometryChanged() {
        let requested = requireBiometrySwitch.state == .on
        SecretPreferences.requestRequireBiometry(
            requested,
            defaults: resolvedPreferencesDefaults,
            gate: biometricGate
        ) { [weak self] inForce in
            guard let self else { return }
            self.requireBiometrySwitch.state = inForce ? .on : .off
            self.refreshProtectionBar()
            self.refreshLockStatus()
            self.syncSecretVaultMilestone(
                hasSecrets: !self.store.loadSecrets().isEmpty,
                requireBiometry: inForce
            )
            self.notificationCenter.post(name: .devTypePreferencesChanged, object: nil)
        }
    }

    private func syncSecretVaultMilestone(
        hasSecrets: Bool,
        requireBiometry overrideRequireBiometry: Bool? = nil
    ) {
        let availability = biometricGate.availability()
        let required = overrideRequireBiometry ?? SecretPreferences.requireBiometry(
            defaults: resolvedPreferencesDefaults,
            availability: availability
        )
        if OnboardingChecklistStore.shouldMarkSecretVaultConfigured(
            hasSecrets: hasSecrets,
            availability: availability,
            requireBiometry: required
        ) {
            checklistStore.markSecretVaultConfigured()
        }
    }

    func refreshLockStatus(state overrideState: BiometricGate.LockState? = nil) {
        let state = overrideState ?? biometricGate.lockState(defaults: preferencesDefaults)
        switch state {
        case .locked:
            let text: String
            switch biometricGate.availability() {
            case .biometry(let name):
                text = loc.s("secrets.lockStatus.required", name)
            case .passwordOnly, .unavailable:
                text = loc.s("secrets.lockStatus.passwordRequired")
            }
            lockStatusBadge.update(text: text, tint: DevTypeTheme.statusOrange)
            stopCountdownTimer()
        case .unlocked(let expiresAt):
            let remaining = expiresAt.timeIntervalSince(clock())
            guard remaining > 0 else {
                refreshLockStatus(state: .locked)
                return
            }
            let seconds = max(1, Int(ceil(remaining)))
            lockStatusBadge.update(
                text: loc.s("secrets.lockStatus.unlocked", "\(seconds)"),
                tint: DevTypeTheme.statusGreen
            )
            if isViewVisible {
                startCountdownTimerIfNeeded()
            } else {
                stopCountdownTimer()
            }
        case .disabled:
            lockStatusBadge.update(text: loc.s("secrets.lockStatus.disabled"), tint: DevTypeTheme.statusGray)
            stopCountdownTimer()
        case .unavailable:
            lockStatusBadge.update(text: loc.s("secrets.lockStatus.unavailable"), tint: DevTypeTheme.statusGray)
            stopCountdownTimer()
        }
    }

    private func startCountdownTimerIfNeeded() {
        guard countdownTimer == nil else { return }
        countdownTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            self?.refreshLockStatus()
        }
    }

    private func stopCountdownTimer() {
        countdownTimer?.invalidate()
        countdownTimer = nil
    }

    func refreshClipboardAction() {
        clearClipboardButton.isHidden = !secretClipboard.hasOutstandingSecret
        if clearClipboardButton.isHidden {
            clearClipboardButton.nextKeyView = nil
        }
        rebuildKeyViewLoop()
    }

    private func rebuildKeyViewLoop() {
        var chain: [NSView] = []
        if requireBiometrySwitch.isEnabled {
            chain.append(requireBiometrySwitch)
        } else {
            requireBiometrySwitch.nextKeyView = nil
        }
        chain.append(contentsOf: [search, table, clearClipboardButton])
        chain.append(contentsOf: actionButtons)
        if let repairButton {
            chain.append(repairButton)
        }
        KeyViewLoop.connect(chain)
    }

    @objc private func clearClipboardTapped() {
        if let onClearClipboard {
            onClearClipboard()
        } else {
            let outcome = secretClipboard.clearIfStillOurs()
            let key: String
            let symbol: String
            switch outcome {
            case .cleared:
                key = "secret.clipboard.cleared.toast"
                symbol = "checkmark.shield.fill"
            case .supersededByUser:
                key = "secret.clipboard.superseded.toast"
                symbol = "info.circle.fill"
            case .nothingToClear:
                key = "secret.clipboard.nothingToClear.toast"
                symbol = "info.circle.fill"
            }
            ToastPanel.show(loc.s(key), symbol: symbol)
        }
        refreshClipboardAction()
    }

    @objc private func reload() {
        let selectedID = selection?.id
        let query = search.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let all = store.loadSecrets()
        syncSecretVaultMilestone(hasSecrets: !all.isEmpty)
        secrets = all.filter {
            query.isEmpty || ([$0.title, $0.label] + $0.tags).contains { $0.localizedCaseInsensitiveContains(query) }
        }.sorted { $0.displayTitle.localizedStandardCompare($1.displayTitle) == .orderedAscending }
        table.reloadData()
        if let selectedID, let row = secrets.firstIndex(where: { $0.id == selectedID }) {
            table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        }
        refreshActions()
        applyEmptyState(hasAnySecret: !all.isEmpty, isSearching: !query.isEmpty)
        if store.isLibraryReadFailed {
            status.stringValue = loc.s("secrets.save.failed")
        } else if store.pendingSecretCleanupCount > 0 {
            status.stringValue = loc.s("secrets.cleanup.pending")
        } else {
            status.stringValue = ""
        }
        status.isHidden = status.stringValue.isEmpty
    }

    /// Two different empty lists. "You have none yet" invites adding one; "none match" invites
    /// changing the query — offering "Add Secret" to someone whose search simply missed would be
    /// answering a question they did not ask.
    private func applyEmptyState(hasAnySecret: Bool, isSearching: Bool) {
        emptyState.isHidden = !secrets.isEmpty
        guard secrets.isEmpty else { return }
        let searching = isSearching && hasAnySecret
        emptyState.configure(
            title: loc.s(searching ? "secrets.empty.noMatch.title" : "secrets.empty.title"),
            subtitle: loc.s(searching ? "secrets.empty.noMatch.subtitle" : "secrets.empty.subtitle"),
            ctaTitle: searching ? nil : loc.s("secrets.add"),
            target: self,
            action: #selector(addSecret)
        )
    }

    private func refreshActions() {
        for button in selectionButtons { button.isEnabled = selection != nil }
        copyButton?.isEnabled = selection?.enabled == true
    }

    func tableViewSelectionDidChange(_ notification: Notification) { refreshActions() }

    private var selection: SecretModel? {
        secrets.indices.contains(table.selectedRow) ? secrets[table.selectedRow] : nil
    }

    func numberOfRows(in tableView: NSTableView) -> Int { secrets.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard secrets.indices.contains(row) else { return nil }
        let identifier = NSUserInterfaceItemIdentifier("secretRow")
        let cell: SecretRowView
        if let reused = tableView.makeView(withIdentifier: identifier, owner: self) as? SecretRowView {
            cell = reused
        } else {
            cell = SecretRowView()
            cell.identifier = identifier
        }
        cell.configure(secrets[row], loc: loc)
        return cell
    }

    @objc private func addSecret() {
        guard let window = view.window else { return }
        SecretEditorSheet.present(
            from: window,
            existing: nil,
            store: store,
            checklistStore: checklistStore,
            biometricGate: biometricGate,
            preferencesDefaults: resolvedPreferencesDefaults
        )
    }

    @objc private func editSecret() {
        guard let secret = selection, let window = view.window else { return }
        SecretEditorSheet.present(
            from: window,
            existing: secret,
            store: store,
            checklistStore: checklistStore,
            biometricGate: biometricGate,
            preferencesDefaults: resolvedPreferencesDefaults
        )
    }

    @objc func copy(_ sender: Any?) {
        guard view.window?.firstResponder === table else { return }
        copySecret()
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if menuItem.action == #selector(NSText.copy(_:)) {
            return view.window?.firstResponder === table && selection?.enabled == true
        }
        return true
    }

    @objc private func copySecret() {
        guard let secret = selection, secret.enabled,
              store.loadSecrets().contains(secret) else { return }
        onCopy(secret)
    }

    @objc private func repairStorage() { onRepair() }

    @objc private func deleteSecret() {
        guard let secret = selection else { return }
        DevTypeAlert.present(title: loc.s("secrets.delete"),
            message: loc.s("manager.delete.confirm.secret", secret.displayTitle), style: .warning,
            buttons: [loc.s("secrets.delete"), loc.s("common.cancel")]) { [weak self] index in
            guard index == 0, let self else { return }
            self.store.mutateGroupsAsync({ groups in
                SecretLibraryEdit.applying(nil, replacing: secret, to: &groups)
            }) { [weak self] result in
                guard let self else { return }
                self.reload()
                switch result {
                case .saved, .unchanged:
                    self.store.requestOrphanSecretCleanupRetry { [weak self] _ in
                        DispatchQueue.main.async { self?.reload() }
                    }
                case .rejected, .refused:
                    self.status.stringValue = self.loc.s("secrets.save.failed")
                    self.status.isHidden = false
                }
            }
        }
    }
}
