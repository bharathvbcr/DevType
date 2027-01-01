import AppKit
import ExpanderEngine

/// Native `NSPopover` content controller for inspecting and toggling Touch ID / password
/// protection for the Secrets vault directly from `SecretManagerViewController`.
final class SecretProtectionPopoverController: AccessiblePanelController {
    private final class PopoverRootView: NSView {
        var onEscape: (() -> Void)?
        var onDidMoveToWindow: ((NSWindow?) -> Void)?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            onDidMoveToWindow?(window)
        }

        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            if event.keyCode == 53 {
                onEscape?()
                return true
            }
            return super.performKeyEquivalent(with: event)
        }
    }

    private let biometricGate: BiometricGate
    private let defaults: UserDefaults
    private let loc: LocalizationManager
    private let coordinator: SecretVaultOperationCoordinator
    private let settingsOpener: SystemSettingsPaneOpener
    private let lockdownCoordinator: SecretSessionLockdownCoordinator
    private let onOpenPreferences: () -> Void
    private let onDismiss: (_ handoffToAnotherWindow: Bool) -> Void

    private let requireBiometrySwitch = NSSwitch()
    private let toggleTitleLabel = DevTypeTheme.makeLabel(
        "",
        style: .body,
        weight: .medium,
        color: DevTypeTheme.textPrimary,
        wrapping: true
    )
    private let descriptionLabel = DevTypeTheme.makeLabel(
        "",
        style: .caption2,
        color: DevTypeTheme.textSecondary,
        wrapping: true
    )
    private let scopeLabel = DevTypeTheme.makeLabel(
        "",
        style: .micro,
        color: DevTypeTheme.textTertiary,
        wrapping: true
    )
    /// What this Mac still needs for stronger protection. Hidden when there is nothing to do.
    private let setupHintLabel = DevTypeTheme.makeLabel(
        "",
        style: .caption2,
        color: DevTypeTheme.statusOrange,
        wrapping: true
    )
    private let openSystemSettingsButton = CapsuleButton(
        title: "",
        symbol: "gear",
        style: .secondary,
        target: nil,
        action: nil
    )
    private let lockNowButton = CapsuleButton(
        title: "",
        symbol: "lock.fill",
        style: .secondary,
        target: nil,
        action: nil
    )
    private let openPreferencesButton = DevTypeTheme.makeButton(title: "", target: nil, action: nil)
    private var coordinatorObserver: UUID?
    private var biometricObserver: UUID?
    private var adaptiveLayout: AdaptiveFloatingPanelLayout?

    var focusCandidates: [NSView] {
        var candidates: [NSView] = [requireBiometrySwitch]
        if !openSystemSettingsButton.isHidden { candidates.append(openSystemSettingsButton) }
        candidates.append(contentsOf: [lockNowButton, openPreferencesButton])
        return candidates
    }

    var toggleSwitchForTesting: NSSwitch { requireBiometrySwitch }
    var lockNowButtonForTesting: NSButton { lockNowButton }
    var openPreferencesButtonForTesting: NSButton { openPreferencesButton }
    var descriptionTextForTesting: String { descriptionLabel.stringValue }
    var toggleTitleForTesting: String { toggleTitleLabel.stringValue }
    var setupHintTextForTesting: String? { setupHintLabel.isHidden ? nil : setupHintLabel.stringValue }
    var openSystemSettingsButtonForTesting: NSButton { openSystemSettingsButton }
    var scopeTextForTesting: String { scopeLabel.stringValue }
    var focusManagerForTesting: WindowFocusManager { focusManager }

    override var keyViewLoopSections: [[NSView]] {
        [[requireBiometrySwitch, openSystemSettingsButton, lockNowButton, openPreferencesButton]]
    }

    override var preferredInitialFocusView: NSView? {
        requireBiometrySwitch
    }

    init(
        coordinator: SecretVaultOperationCoordinator,
        biometricGate: BiometricGate = .shared,
        defaults: UserDefaults = .standard,
        loc: LocalizationManager = .shared,
        settingsOpener: SystemSettingsPaneOpener = .shared,
        lockdownCoordinator: SecretSessionLockdownCoordinator? = nil,
        onOpenPreferences: @escaping () -> Void,
        onDismiss: @escaping (_ handoffToAnotherWindow: Bool) -> Void
    ) {
        self.coordinator = coordinator
        self.biometricGate = biometricGate
        self.defaults = defaults
        self.loc = loc
        self.settingsOpener = settingsOpener
        if let lockdownCoordinator {
            self.lockdownCoordinator = lockdownCoordinator
        } else if biometricGate === BiometricGate.shared {
            self.lockdownCoordinator = .shared
        } else {
            self.lockdownCoordinator = SecretSessionLockdownCoordinator(biometricGate: biometricGate)
        }
        self.onOpenPreferences = onOpenPreferences
        self.onDismiss = onDismiss
        super.init()
    }

    deinit {
        focusManager.detach()
        if let coordinatorObserver {
            coordinator.removeStateObserver(coordinatorObserver)
        }
        if let biometricObserver {
            biometricGate.removeStateObserver(biometricObserver)
        }
    }

    override func loadView() {
        let root = PopoverRootView(frame: NSRect(x: 0, y: 0, width: 300, height: 196))
        root.translatesAutoresizingMaskIntoConstraints = false
        root.onEscape = { [weak self] in
            self?.onDismiss(false)
        }
        root.onDidMoveToWindow = { [weak self] window in
            guard let self else { return }
            if let window {
                self.rebuildKeyViewLoop(in: window)
            } else {
                self.focusManager.detach()
            }
        }
        view = root

        let titleLabel = DevTypeTheme.makeLabel(
            loc.s("secrets.protection.title"),
            style: .headline,
            weight: .semibold,
            color: DevTypeTheme.textPrimary
        )

        // The switch carries the same words as its accessibility label; both are set in
        // `refreshState`, because what this Mac can ask for may change while the popover is open.
        toggleTitleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        requireBiometrySwitch.controlSize = .small
        requireBiometrySwitch.target = self
        requireBiometrySwitch.action = #selector(requireBiometryToggled)
        requireBiometrySwitch.identifier = .init("secrets.protection.switch")
        requireBiometrySwitch.translatesAutoresizingMaskIntoConstraints = false

        let toggleRow = NSStackView(views: [toggleTitleLabel, requireBiometrySwitch])
        toggleRow.orientation = .horizontal
        toggleRow.alignment = .centerY
        toggleRow.spacing = 12
        toggleRow.translatesAutoresizingMaskIntoConstraints = false

        descriptionLabel.translatesAutoresizingMaskIntoConstraints = false
        scopeLabel.stringValue = loc.s("prefs.secrets.note.scope")
        scopeLabel.translatesAutoresizingMaskIntoConstraints = false

        setupHintLabel.translatesAutoresizingMaskIntoConstraints = false
        setupHintLabel.identifier = .init("secrets.protection.setupHint")
        openSystemSettingsButton.title = loc.s("secret.setupHint.openSettings")
        openSystemSettingsButton.target = self
        openSystemSettingsButton.action = #selector(openSystemSettingsTapped)
        openSystemSettingsButton.identifier = .init("secrets.protection.openSystemSettings")
        openSystemSettingsButton.isHidden = true
        setupHintLabel.isHidden = true

        lockNowButton.title = loc.s("secrets.protection.lockNow")
        lockNowButton.target = self
        lockNowButton.action = #selector(lockNowTapped)
        lockNowButton.identifier = .init("secrets.protection.lockNow")
        lockNowButton.setAccessibilityLabel(loc.s("secrets.protection.lockNow"))
        lockNowButton.translatesAutoresizingMaskIntoConstraints = false

        openPreferencesButton.title = loc.s("secrets.protection.openPreferences")
        openPreferencesButton.target = self
        openPreferencesButton.action = #selector(openPreferencesTapped)
        openPreferencesButton.isBordered = false
        openPreferencesButton.dtBindFont(style: .caption, weight: .medium)
        openPreferencesButton.contentTintColor = DevTypeTheme.accentBright
        openPreferencesButton.alignment = .left
        openPreferencesButton.identifier = .init("secrets.protection.openPreferences")
        openPreferencesButton.setAccessibilityRole(.button)
        openPreferencesButton.setAccessibilityLabel(loc.s("secrets.protection.openPreferences"))
        openPreferencesButton.translatesAutoresizingMaskIntoConstraints = false

        let stack = NSStackView(views: [
            titleLabel,
            toggleRow,
            descriptionLabel,
            setupHintLabel,
            openSystemSettingsButton,
            scopeLabel,
            lockNowButton,
            openPreferencesButton
        ])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.setCustomSpacing(8, after: toggleRow)
        stack.setCustomSpacing(8, after: descriptionLabel)
        stack.setCustomSpacing(12, after: scopeLabel)
        stack.translatesAutoresizingMaskIntoConstraints = false

        root.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: root.topAnchor, constant: 16),
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -16),
            stack.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -16),
            toggleRow.widthAnchor.constraint(equalTo: stack.widthAnchor),
            descriptionLabel.widthAnchor.constraint(equalTo: stack.widthAnchor),
            setupHintLabel.widthAnchor.constraint(equalTo: stack.widthAnchor),
            scopeLabel.widthAnchor.constraint(equalTo: stack.widthAnchor)
        ])

        adaptiveLayout = AdaptiveFloatingPanelLayout(
            containerView: root,
            baseWidth: 300,
            minimumHeight: 160,
            horizontalInset: 24,
            verticalInset: 24,
            visibleFrameProvider: { [weak self] in
                AdaptiveFloatingPanelLayout.activeVisibleFrame(for: self?.view.window)
            },
            onReflow: { [weak self] size, _ in
                self?.preferredContentSize = size
            }
        )

        coordinatorObserver = coordinator.addStateObserver { [weak self] _ in
            self?.refreshState()
        }
        biometricObserver = biometricGate.addStateObserver { [weak self] _ in
            self?.refreshState()
        }
        refreshState()
    }

    override func viewWillDisappear() {
        super.viewWillDisappear()
        focusManager.detach()
    }

    override func cancelOperation(_ sender: Any?) {
        onDismiss(false)
    }

    func refreshState() {
        let availability = biometricGate.availability()
        let required = SecretPreferences.requireBiometry(
            defaults: defaults,
            availability: availability
        )
        requireBiometrySwitch.state = required ? .on : .off
        setControlEnabled(requireBiometrySwitch, isEnabled: availability.canGate && !coordinator.isBusy)

        let isUnlocked: Bool
        if case .unlocked = biometricGate.lockState(defaults: defaults) {
            isUnlocked = true
        } else {
            isUnlocked = false
        }
        setViewVisibility(lockNowButton, isHidden: !isUnlocked)
        setControlEnabled(lockNowButton, isEnabled: isUnlocked && !coordinator.isBusy)

        let title = SecretProtectionCopy.requirementTitle(for: availability, loc: loc)
        toggleTitleLabel.stringValue = title
        requireBiometrySwitch.setAccessibilityLabel(title)
        descriptionLabel.stringValue = SecretProtectionCopy.detail(for: availability, defaults: defaults, loc: loc)

        let hint = biometricGate.setupHint()
        let hintText = SecretProtectionCopy.setupHint(hint, loc: loc)
        setupHintLabel.stringValue = hintText ?? ""
        setupHintLabel.isHidden = hintText == nil
        setViewVisibility(openSystemSettingsButton, isHidden: !hint.opensSystemSettings)
        rebuildKeyViewLoop()
        adaptiveLayout?.reflow()
    }

    @objc private func lockNowTapped() {
        lockdownCoordinator.lock(.manualLock)
        onDismiss(false)
    }

    @objc private func requireBiometryToggled() {
        guard !coordinator.isBusy else { return }
        let requested = requireBiometrySwitch.state == .on
        setControlEnabled(requireBiometrySwitch, isEnabled: false)
        coordinator.requestRequireBiometry(requested) { [weak self] _ in
            self?.refreshState()
        }
    }

    @objc private func openSystemSettingsTapped() {
        settingsOpener.open(.touchID)
    }

    @objc private func openPreferencesTapped() {
        onDismiss(true)
        onOpenPreferences()
    }
}
