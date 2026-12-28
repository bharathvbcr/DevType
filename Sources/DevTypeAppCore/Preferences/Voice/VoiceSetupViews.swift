import AppKit
import ExpanderEngine

/// One unmet setup step: what is missing, and the one button that deals with it.
final class VoiceSetupStepRow: PreferenceRowView {
    var onAction: ((VoiceSetupPresentation.Action) -> Void)?

    let button = CapsuleButton(title: "", style: .secondary)
    private let label = AutoWrappingLabel()
    private lazy var buttonBar = AdaptiveButtonBar(buttons: [button])
    private(set) var step: VoiceSetupPresentation.Step?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false
        label.dtBindFont(style: .caption, weight: .medium)
        label.textColor = DevTypeTheme.statusOrange
        button.target = self
        button.action = #selector(performStep)

        let stack = NSStackView(views: [label, buttonBar])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            label.widthAnchor.constraint(equalTo: stack.widthAnchor),
            buttonBar.widthAnchor.constraint(equalTo: stack.widthAnchor)
        ])
        isHidden = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// Nil hides the row. An unchanged step is skipped, so a refresh never disturbs keyboard focus.
    func present(_ step: VoiceSetupPresentation.Step?, loc: LocalizationManager) {
        guard step != self.step else { return }
        self.step = step
        isHidden = step == nil
        label.stringValue = step?.text ?? ""
        button.isHidden = step?.action == nil
        buttonBar.isHidden = button.isHidden
        if let action = step?.action {
            button.title = loc.s(action.titleKey)
            // The title alone ("Try Again") does not say what for.
            button.setAccessibilityHelp(step?.text)
        }
        buttonBar.invalidateLayout()
    }

    var textForTesting: String { label.stringValue }

    @objc private func performStep() {
        guard let action = step?.action else { return }
        onAction?(action)
    }
}

/// The input dictation will record from, and a test that shows whether it hears anything.
final class VoiceMicrophoneTestRow: PreferenceRowView {
    enum State: Equatable {
        case idle
        case testing
        case finished(MicrophoneLevelTester.Outcome)
    }

    var onToggleTest: (() -> Void)?
    var onOpenSoundSettings: (() -> Void)?

    let testButton = CapsuleButton(title: "", symbol: "waveform", style: .secondary)
    let soundSettingsButton = CapsuleButton(title: "", symbol: "gearshape", style: .secondary)
    let meter = AccessibleProgressBarView(
        baseHeight: 8,
        baseBorderWidth: 1,
        borderColorProvider: { DevTypeTheme.hairline }
    )
    private let loc: LocalizationManager
    private let deviceLabel = AutoWrappingLabel()
    private let resultLabel = AutoWrappingLabel()
    private lazy var buttonBar = AdaptiveButtonBar(buttons: [testButton, soundSettingsButton])
    private(set) var state: State = .idle

    init(loc: LocalizationManager) {
        self.loc = loc
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        deviceLabel.dtBindFont(style: .caption, weight: .medium)
        deviceLabel.textColor = DevTypeTheme.textPrimary
        resultLabel.dtBindFont(style: .caption2)
        meter.setAccessibilityLabel(loc.s("prefs.voice.mic.level"))
        testButton.target = self
        testButton.action = #selector(toggleTest)
        soundSettingsButton.title = loc.s("prefs.voice.mic.openSound")
        soundSettingsButton.target = self
        soundSettingsButton.action = #selector(openSoundSettings)

        let stack = NSStackView(views: [deviceLabel, meter, resultLabel, buttonBar])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            deviceLabel.widthAnchor.constraint(equalTo: stack.widthAnchor),
            meter.widthAnchor.constraint(equalTo: stack.widthAnchor),
            resultLabel.widthAnchor.constraint(equalTo: stack.widthAnchor),
            buttonBar.widthAnchor.constraint(equalTo: stack.widthAnchor)
        ])
        present(.idle)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// `canTest` is false until the microphone is allowed: the permission row offers that step.
    func update(device: VoiceInputDevice, canTest: Bool) {
        switch device {
        case .none: deviceLabel.stringValue = loc.s("prefs.voice.mic.noInput")
        case .device(let name?): deviceLabel.stringValue = loc.s("prefs.voice.mic.input", name)
        case .device(nil): deviceLabel.stringValue = loc.s("prefs.voice.mic.inputUnnamed")
        }
        // Never while a test runs: that would take away its Stop button.
        testButton.isHidden = state != .testing && (!canTest || device == .none)
        buttonBar.invalidateLayout()
    }

    func present(_ state: State) {
        self.state = state
        let isTesting = state == .testing
        testButton.title = loc.s(isTesting ? "prefs.voice.mic.stop" : "prefs.voice.mic.test")
        testButton.setSymbol(isTesting ? "stop.fill" : "waveform")
        testButton.setAccessibilityHelp(isTesting ? nil : loc.s("prefs.voice.mic.test.help"))
        meter.isHidden = !isTesting
        meter.fraction = 0
        switch state {
        case .idle:
            resultLabel.stringValue = ""
        case .testing:
            resultLabel.stringValue = loc.s("prefs.voice.mic.speakNow")
            resultLabel.textColor = DevTypeTheme.textSecondary
        case .finished(let outcome):
            resultLabel.stringValue = Self.resultKey(for: outcome).map { loc.s($0) } ?? ""
            resultLabel.textColor = outcome == .heard ? DevTypeTheme.statusGreen : DevTypeTheme.statusOrange
        }
        resultLabel.isHidden = resultLabel.stringValue.isEmpty
        buttonBar.invalidateLayout()
    }

    /// Steps of a tenth: enough to see, without a VoiceOver value change for every chunk.
    func showLevel(_ level: Float) {
        guard state == .testing else { return }
        meter.fraction = (MicrophoneLevelTester.meterFraction(forLevel: level) * 10).rounded() / 10
    }

    var resultText: String { resultLabel.stringValue }
    var deviceTextForTesting: String { deviceLabel.stringValue }

    static func resultKey(for outcome: MicrophoneLevelTester.Outcome) -> String? {
        switch outcome {
        case .heard: return "prefs.voice.mic.result.heard"
        case .silent: return "prefs.voice.mic.result.silent"
        case .stopped: return nil
        case .noDevice: return "prefs.voice.mic.noInput"
        case .notPermitted: return "prefs.voice.mic.result.notPermitted"
        case .busy: return "prefs.voice.mic.result.busy"
        case .failed: return "prefs.voice.mic.result.failed"
        }
    }

    @objc private func toggleTest() { onToggleTest?() }
    @objc private func openSoundSettings() { onOpenSoundSettings?() }
}
