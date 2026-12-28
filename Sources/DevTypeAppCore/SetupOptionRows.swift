import AppKit
import ExpanderEngine

/// Text size for DevType's own windows, with the way to the rest of the accessibility options.
/// Shown on Setup's first step, whichever that is: a clean install skips Welcome, and nobody
/// should have to read the wizard at a size they cannot read.
final class SetupTextSizeRowView: NSView {
    var onOpenOptions: (() -> Void)?

    private let loc = LocalizationManager.shared
    private let titleLabel = AutoWrappingLabel()
    private let popup = DevTypeTheme.makePopUpButton()
    private let optionsButton = CapsuleButton(title: "", style: .secondary)
    private let buttonBar: AdaptiveButtonBar
    /// Menu order: `nil` follows macOS.
    private let choices: [Double?] = [nil] + AccessibilityDisplayPreferences.allowedTextScales.map(Optional.some)

    init() {
        buttonBar = AdaptiveButtonBar(buttons: [popup, optionsButton])
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false

        titleLabel.dtBindFont(style: .caption, weight: .semibold)
        titleLabel.textColor = DevTypeTheme.textPrimary
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        popup.target = self
        popup.action = #selector(textSizeChanged)
        popup.setAccessibilityTitleUIElement(titleLabel)
        optionsButton.target = self
        optionsButton.action = #selector(openOptions)

        addSubview(titleLabel)
        addSubview(buttonBar)
        NSLayoutConstraint.activate([
            titleLabel.topAnchor.constraint(equalTo: topAnchor),
            titleLabel.leadingAnchor.constraint(equalTo: leadingAnchor),
            titleLabel.trailingAnchor.constraint(equalTo: trailingAnchor),
            buttonBar.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 6),
            buttonBar.leadingAnchor.constraint(equalTo: leadingAnchor),
            buttonBar.trailingAnchor.constraint(equalTo: trailingAnchor),
            buttonBar.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])
        refresh()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// Re-reads the saved size and renders in the current language.
    func refresh() {
        titleLabel.stringValue = loc.s("onboarding.accessibility.textSize")
        popup.setAccessibilityLabel(titleLabel.stringValue)
        optionsButton.title = loc.s("onboarding.accessibility.options")
        let titles = choices.map { scale in
            scale.map { "\(Int(($0 * 100).rounded()))%" } ?? loc.s("onboarding.accessibility.matchMac")
        }
        if popup.itemTitles != titles {
            popup.removeAllItems()
            popup.addItems(withTitles: titles)
        }
        popup.selectItem(at: choices.firstIndex(of: AccessibilityDisplayPreferences.textScale) ?? 0)
        buttonBar.invalidateLayout()
    }

    @objc private func textSizeChanged() {
        let index = popup.indexOfSelectedItem
        guard choices.indices.contains(index) else { return }
        AccessibilityDisplayPreferences.textScale = choices[index]
        buttonBar.invalidateLayout()
    }

    @objc private func openOptions() { onOpenOptions?() }

    var popupForTesting: NSPopUpButton { popup }
    var optionsButtonForTesting: CapsuleButton { optionsButton }
}

/// The Open at Login switch on Setup's Done step. It shows the live state and changes nothing
/// until the user moves the switch.
final class SetupLoginItemRowView: NSView {
    /// Called with text for VoiceOver after the user's change settled.
    var onAnnounce: ((String) -> Void)?

    private let controller: LoginItemControlling
    private let loc = LocalizationManager.shared
    private let titleLabel = AutoWrappingLabel()
    private let toggle = NSSwitch()
    private let detailLabel = AutoWrappingLabel()
    private let settingsButton = CapsuleButton(title: "", style: .secondary)
    private let buttonBar: AdaptiveButtonBar

    /// `nil` until read. Reading asks a system service, so it happens once per visit to the step
    /// and once per return to the app, not on every render.
    private var state: LoginItemState?
    private var needsReading = true
    private var failure: String?
    private var isInstalled = false

    init(controller: LoginItemControlling) {
        self.controller = controller
        buttonBar = AdaptiveButtonBar(buttons: [settingsButton])
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false

        titleLabel.dtBindFont(style: .callout, weight: .semibold)
        titleLabel.textColor = DevTypeTheme.textPrimary
        detailLabel.dtBindFont(style: .caption2)
        toggle.target = self
        toggle.action = #selector(toggled)
        toggle.setContentHuggingPriority(.required, for: .horizontal)
        toggle.setContentCompressionResistancePriority(.required, for: .horizontal)
        settingsButton.target = self
        settingsButton.action = #selector(openSettings)

        for view in [titleLabel, toggle] {
            view.translatesAutoresizingMaskIntoConstraints = false
        }
        let header = NSView()
        header.addSubview(titleLabel)
        header.addSubview(toggle)
        let stack = NSStackView(views: [header, detailLabel, buttonBar])
        stack.orientation = .vertical
        stack.spacing = 6
        stack.detachesHiddenViews = true
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.fillWidth()
        addSubview(stack)
        NSLayoutConstraint.activate([
            titleLabel.topAnchor.constraint(equalTo: header.topAnchor),
            titleLabel.leadingAnchor.constraint(equalTo: header.leadingAnchor),
            titleLabel.trailingAnchor.constraint(equalTo: toggle.leadingAnchor, constant: -12),
            titleLabel.bottomAnchor.constraint(equalTo: header.bottomAnchor),
            toggle.centerYAnchor.constraint(equalTo: titleLabel.centerYAnchor),
            toggle.trailingAnchor.constraint(equalTo: header.trailingAnchor),
            header.heightAnchor.constraint(greaterThanOrEqualTo: toggle.heightAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])
        render()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// Makes the next `refresh` ask macOS again. The last reading stays, to notice an approval.
    func invalidate() {
        needsReading = true
        failure = nil
    }

    /// `isInstalled` is false for a copy outside Applications, where a new login item would point
    /// at a path that is about to move. One that exists already can still be turned off.
    func refresh(isInstalled: Bool) {
        self.isInstalled = isInstalled
        let previous = state
        if needsReading {
            needsReading = false
            state = controller.state
        }
        render()
        if previous == .requiresApproval, state == .enabled {
            onAnnounce?(loc.s("onboarding.login.approved"))
        }
    }

    private var canChange: Bool { isInstalled || state?.isRequested == true }

    private var detail: (text: String, color: NSColor) {
        guard canChange else {
            return (loc.s("onboarding.login.needsApplications"), DevTypeTheme.textSecondary)
        }
        if let failure {
            return (failure, DevTypeTheme.statusOrange)
        }
        if state == .requiresApproval {
            return (loc.s("onboarding.login.waiting"), DevTypeTheme.statusOrange)
        }
        return (loc.s("onboarding.login.hint"), DevTypeTheme.textSecondary)
    }

    private func render() {
        titleLabel.stringValue = loc.s("onboarding.login.title")
        let current = detail
        detailLabel.stringValue = current.text
        detailLabel.textColor = current.color
        toggle.isEnabled = canChange
        toggle.state = state?.isRequested == true ? .on : .off
        toggle.setAccessibilityLabel(titleLabel.stringValue)
        toggle.setAccessibilityHelp(current.text)
        settingsButton.title = loc.s("onboarding.login.openSettings")
        let needsSettings = state == .requiresApproval
        settingsButton.isHidden = !needsSettings
        buttonBar.isHidden = !needsSettings
        buttonBar.invalidateLayout()
    }

    @objc private func toggled() {
        failure = nil
        do {
            state = try controller.setEnabled(toggle.state == .on)
        } catch {
            state = controller.state
            failure = loc.s("onboarding.login.failed", error.localizedDescription)
        }
        render()
        if failure != nil || state == .requiresApproval {
            onAnnounce?(detail.text)
        }
    }

    @objc private func openSettings() { controller.openSystemSettings() }

    var switchForTesting: NSSwitch { toggle }
    var detailTextForTesting: String { detailLabel.stringValue }
    var settingsButtonForTesting: CapsuleButton { settingsButton }
}
