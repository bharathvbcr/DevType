import AppKit
import ExpanderEngine

/// Shared inline recovery action bar rendering Request and Open Settings buttons
/// for a target `PermissionKind` using `CapsuleButton` and `DevTypeTheme` primitives.
final class PermissionActionBar: NSView {
    let requestButton: CapsuleButton
    let openSettingsButton: CapsuleButton

    private(set) var targetKind: PermissionKind?
    var onRequest: ((PermissionKind) -> Void)?
    var onOpenSettings: ((PermissionKind) -> Void)?

    private let stackView = NSStackView()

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

    init(controlSize: NSControl.ControlSize = .small) {
        requestButton = CapsuleButton(title: "", style: .secondary)
        openSettingsButton = CapsuleButton(title: "", style: .secondary)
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

        stackView.orientation = .horizontal
        stackView.alignment = .centerY
        stackView.spacing = 8
        stackView.detachesHiddenViews = true
        stackView.translatesAutoresizingMaskIntoConstraints = false
        stackView.addArrangedSubview(requestButton)
        stackView.addArrangedSubview(openSettingsButton)

        addSubview(stackView)
        NSLayoutConstraint.activate([
            stackView.topAnchor.constraint(equalTo: topAnchor),
            stackView.leadingAnchor.constraint(equalTo: leadingAnchor),
            stackView.trailingAnchor.constraint(equalTo: trailingAnchor),
            stackView.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])

        isHidden = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func configure(
        for kind: PermissionKind?,
        isRequestInFlight: Bool = false,
        localization: LocalizationManager = .shared
    ) {
        targetKind = kind
        guard let kind else {
            isHidden = true
            requestButton.isHidden = true
            openSettingsButton.isHidden = true
            return
        }

        isHidden = false
        requestButton.isHidden = false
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
}
