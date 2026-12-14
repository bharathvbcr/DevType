import AppKit
import ExpanderEngine

/// Native `NSPopover` content controller for inspecting and toggling Touch ID / password
/// protection for the Secrets vault directly from `SecretManagerViewController`.
final class SecretProtectionPopoverController: NSViewController {
    private final class PopoverRootView: NSView {
        var onEscape: (() -> Void)?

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
    private let onBiometryChanged: (Bool) -> Void
    private let onOpenPreferences: () -> Void
    private let onDismiss: () -> Void

    private let requireBiometrySwitch = NSSwitch()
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
    private let openPreferencesButton = NSButton(title: "", target: nil, action: nil)
    private var isUpdating = false

    var toggleSwitchForTesting: NSSwitch { requireBiometrySwitch }
    var openPreferencesButtonForTesting: NSButton { openPreferencesButton }
    var descriptionTextForTesting: String { descriptionLabel.stringValue }
    var scopeTextForTesting: String { scopeLabel.stringValue }

    init(
        biometricGate: BiometricGate = .shared,
        defaults: UserDefaults = .standard,
        loc: LocalizationManager = .shared,
        onBiometryChanged: @escaping (Bool) -> Void,
        onOpenPreferences: @escaping () -> Void,
        onDismiss: @escaping () -> Void
    ) {
        self.biometricGate = biometricGate
        self.defaults = defaults
        self.loc = loc
        self.onBiometryChanged = onBiometryChanged
        self.onOpenPreferences = onOpenPreferences
        self.onDismiss = onDismiss
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func loadView() {
        let root = PopoverRootView(frame: NSRect(x: 0, y: 0, width: 300, height: 196))
        root.translatesAutoresizingMaskIntoConstraints = false
        root.onEscape = { [weak self] in
            self?.onDismiss()
        }
        view = root

        let titleLabel = DevTypeTheme.makeLabel(
            loc.s("secrets.protection.title"),
            style: .headline,
            weight: .semibold,
            color: DevTypeTheme.textPrimary
        )

        let toggleTitleLabel = DevTypeTheme.makeLabel(
            loc.s("prefs.secrets.requireBiometry"),
            style: .body,
            weight: .medium,
            color: DevTypeTheme.textPrimary,
            wrapping: true
        )
        toggleTitleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        requireBiometrySwitch.controlSize = .small
        requireBiometrySwitch.target = self
        requireBiometrySwitch.action = #selector(requireBiometryToggled)
        requireBiometrySwitch.identifier = .init("secrets.protection.switch")
        requireBiometrySwitch.setAccessibilityLabel(loc.s("prefs.secrets.requireBiometry"))
        requireBiometrySwitch.translatesAutoresizingMaskIntoConstraints = false

        let toggleRow = NSStackView(views: [toggleTitleLabel, requireBiometrySwitch])
        toggleRow.orientation = .horizontal
        toggleRow.alignment = .centerY
        toggleRow.spacing = 12
        toggleRow.translatesAutoresizingMaskIntoConstraints = false

        descriptionLabel.translatesAutoresizingMaskIntoConstraints = false
        scopeLabel.stringValue = loc.s("prefs.secrets.note.scope")
        scopeLabel.translatesAutoresizingMaskIntoConstraints = false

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
            scopeLabel,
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
            root.widthAnchor.constraint(equalToConstant: 300),
            stack.topAnchor.constraint(equalTo: root.topAnchor, constant: 16),
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -16),
            stack.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -16),
            toggleRow.widthAnchor.constraint(equalTo: stack.widthAnchor),
            descriptionLabel.widthAnchor.constraint(equalTo: stack.widthAnchor),
            scopeLabel.widthAnchor.constraint(equalTo: stack.widthAnchor)
        ])

        KeyViewLoop.connect([requireBiometrySwitch, openPreferencesButton])
        refreshState()
    }

    override func cancelOperation(_ sender: Any?) {
        onDismiss()
    }

    func refreshState() {
        let availability = biometricGate.availability()
        let required = SecretPreferences.requireBiometry(
            defaults: defaults,
            availability: availability
        )
        requireBiometrySwitch.state = required ? .on : .off
        requireBiometrySwitch.isEnabled = availability.canGate && !isUpdating

        switch availability {
        case .biometry(let name):
            descriptionLabel.stringValue = loc.s("prefs.secrets.note.biometry", name)
        case .passwordOnly:
            descriptionLabel.stringValue = loc.s("prefs.secrets.note.password")
        case .unavailable:
            descriptionLabel.stringValue = loc.s("prefs.secrets.note.unavailable")
        }
    }

    @objc private func requireBiometryToggled() {
        guard !isUpdating else { return }
        let requested = requireBiometrySwitch.state == .on
        isUpdating = true
        requireBiometrySwitch.isEnabled = false
        SecretPreferences.requestRequireBiometry(
            requested,
            defaults: defaults,
            gate: biometricGate
        ) { [weak self] inForce in
            guard let self else { return }
            self.isUpdating = false
            self.refreshState()
            self.onBiometryChanged(inForce)
        }
    }

    @objc private func openPreferencesTapped() {
        onDismiss()
        onOpenPreferences()
    }
}
