import AppKit
import ExpanderEngine

/// Inline recovery actions for a target `PermissionKind`: Request, Open Settings and whatever else
/// the host wants on the same line. The buttons wrap when the text size or language needs it.
final class PermissionActionBar: NSView {
    let requestButton: CapsuleButton
    let openSettingsButton: CapsuleButton

    private(set) var targetKind: PermissionKind?
    var onRequest: ((PermissionKind) -> Void)?
    var onOpenSettings: ((PermissionKind) -> Void)?

    private let buttonBar: AdaptiveButtonBar

    /// Resolves which permission should be recovered inline on Step 4.
    /// Accessibility takes priority because it is required to expand or finish setup;
    /// once Accessibility is granted, missing Input Monitoring becomes the active target.
    static func targetKind(for snapshot: PermissionSnapshot) -> PermissionKind? {
        if !snapshot.canUseAX {
            return .accessibility
        }
        if !snapshot.canListenTap {
            return .inputMonitoring
        }
        return nil
    }

    /// The host titles `extraButtons` and shows or hides them, then calls `configure`.
    init(controlSize: NSControl.ControlSize = .small, extraButtons: [NSView] = []) {
        requestButton = CapsuleButton(title: "", style: .secondary)
        openSettingsButton = CapsuleButton(title: "", style: .secondary)
        buttonBar = AdaptiveButtonBar(buttons: [requestButton, openSettingsButton] + extraButtons)
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false

        requestButton.target = self
        requestButton.action = #selector(requestTapped)
        requestButton.controlSize = controlSize
        requestButton.keyEquivalent = ""

        openSettingsButton.target = self
        openSettingsButton.action = #selector(openSettingsTapped)
        openSettingsButton.controlSize = controlSize
        openSettingsButton.keyEquivalent = ""

        addSubview(buttonBar)
        NSLayoutConstraint.activate([
            buttonBar.topAnchor.constraint(equalTo: topAnchor),
            buttonBar.leadingAnchor.constraint(equalTo: leadingAnchor),
            buttonBar.trailingAnchor.constraint(equalTo: trailingAnchor),
            buttonBar.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])

        isHidden = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// Shows the actions for `kind`. With no kind only the extra buttons are left, and the bar
    /// hides once none of those is visible either.
    func configure(
        for kind: PermissionKind?,
        isRequestInFlight: Bool = false,
        localization: LocalizationManager = .shared
    ) {
        targetKind = kind
        defer {
            isHidden = buttonBar.arrangedButtons.allSatisfy(\.isHidden)
            buttonBar.invalidateLayout()
        }
        guard let kind else {
            requestButton.isHidden = true
            openSettingsButton.isHidden = true
            return
        }

        requestButton.isHidden = false
        // Text expansion needs both of these, so asking for one is the thing to do here.
        requestButton.style = kind == .accessibility || kind == .inputMonitoring ? .primary : .secondary
        requestButton.isEnabled = !isRequestInFlight
        openSettingsButton.isHidden = false
        openSettingsButton.isEnabled = true

        switch kind {
        case .accessibility:
            requestButton.title = localization.s("onboarding.requestAccessibility")
            openSettingsButton.title = localization.s("onboarding.openAccessibility")
        case .inputMonitoring:
            requestButton.title = localization.s("onboarding.requestInputMonitoring")
            openSettingsButton.title = localization.s("onboarding.openSettings")
        case .postEvent:
            requestButton.title = localization.s("onboarding.requestPostEvents")
            openSettingsButton.title = localization.s("onboarding.openAccessibility")
        case .microphone, .speechRecognition:
            requestButton.title = localization.s("onboarding.request")
            openSettingsButton.title = localization.s("onboarding.openSettings")
        }
    }

    @objc private func requestTapped() {
        guard let targetKind else { return }
        onRequest?(targetKind)
    }

    @objc private func openSettingsTapped() {
        guard let targetKind else { return }
        onOpenSettings?(targetKind)
    }

    var rowCountForTesting: Int { buttonBar.rowCountForTesting }
}
