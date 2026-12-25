import AppKit
import ExpanderEngine

// MARK: - Accessibility options

/// Everything that changes how DevType looks, speaks, sounds and waits, in one place.
///
/// Not to be confused with the macOS Accessibility *permission*, which lets DevType type into other
/// apps. The first card says so and links to both.
final class AccessibilityPreferencesViewController: PreferencesPaneViewController, ThemeReactive {

    enum AssistiveTechnology: CaseIterable {
        case voiceOver
        case switchControl
        case fullKeyboardAccess

        var localizationKey: String {
            switch self {
            case .voiceOver: return "prefs.accessibility.assistive.voiceOver"
            case .switchControl: return "prefs.accessibility.assistive.switchControl"
            case .fullKeyboardAccess: return "prefs.accessibility.assistive.fullKeyboardAccess"
            }
        }
    }

    /// The live settings and system calls behind the pane. Injected so tests never change real
    /// preferences, play sounds or open System Settings.
    struct Environment {
        var systemDisplayOptions: () -> DevTypeAccessibility.SystemDisplayOptions
        var assistiveTechnologies: @MainActor () -> [AssistiveTechnology]
        var isExpansionUndoEnabled: () -> Bool
        var undoWindow: () -> TimeInterval
        var setUndoWindow: (TimeInterval?) -> Void
        var shorterTriggerWait: () -> TimeInterval
        var setShorterTriggerWait: (TimeInterval?) -> Void
        var expansionVerbosity: () -> VoiceOverFeedbackVerbosity
        var setExpansionVerbosity: (VoiceOverFeedbackVerbosity) -> Void
        var isSoundFeedbackEnabled: () -> Bool
        var setSoundFeedbackEnabled: (Bool) -> Void
        var previewSoundCues: () async -> Void
        var aiPreviewStyle: () -> AIPreviewStyle
        var setAIPreviewStyle: (AIPreviewStyle) -> Void
        var openSystemAccessibilityOptions: () -> Bool
        var openPermissionRecovery: @MainActor () -> Void
        var openPreferencesTab: @MainActor (PreferencesTab) -> Void

        static var live: Environment {
            Environment(
                systemDisplayOptions: { .current },
                assistiveTechnologies: {
                    var detected: [AssistiveTechnology] = []
                    if NSWorkspace.shared.isVoiceOverEnabled { detected.append(.voiceOver) }
                    if NSWorkspace.shared.isSwitchControlEnabled { detected.append(.switchControl) }
                    if NSApp?.isFullKeyboardAccessEnabled == true { detected.append(.fullKeyboardAccess) }
                    return detected
                },
                isExpansionUndoEnabled: { TextInjectionPipeline.shared.expansionUndoEnabled },
                undoWindow: { InjectTiming.effectiveUndoWindow },
                setUndoWindow: { InjectTiming.setUndoWindow($0) },
                shorterTriggerWait: { EventTapEngine.prefixDebounceInterval },
                setShorterTriggerWait: { EventTapEngine.setPrefixDebounceInterval($0) },
                expansionVerbosity: { VoiceOverFeedbackPreferences.verbosity },
                setExpansionVerbosity: { VoiceOverFeedbackPreferences.verbosity = $0 },
                isSoundFeedbackEnabled: { VoicePreferences.isSoundFeedbackEnabled },
                setSoundFeedbackEnabled: { VoicePreferences.isSoundFeedbackEnabled = $0 },
                previewSoundCues: {
                    // Through the arbitrator, so a preview never plays into a live recording.
                    for cue in VoiceSoundCue.allCases {
                        await VoiceAudioArbitrator.shared.playCue(cue)
                        try? await Task.sleep(nanoseconds: 700_000_000)
                    }
                },
                aiPreviewStyle: { AIPreferences.previewStyle },
                setAIPreviewStyle: { AIPreferences.previewStyle = $0 },
                openSystemAccessibilityOptions: {
                    SystemSettingsPaneOpener.shared.open(.accessibilityOptions)
                },
                openPermissionRecovery: {
                    (NSApp.delegate as? AppDelegate)?.openPermissionRecovery(nil)
                },
                openPreferencesTab: { tab in
                    (NSApp.delegate as? AppDelegate)?.openPreferences(nil, tab: tab)
                }
            )
        }
    }

    /// One "… in DevType" switch paired with the macOS setting it adds to.
    private struct DisplayFlag {
        let titleKey: String
        let toggle: NSSwitch
        let systemNote: NSTextField
        let systemValue: (DevTypeAccessibility.SystemDisplayOptions) -> Bool
        let preference: () -> Bool
        let setPreference: (Bool) -> Void
    }

    static let undoWindowStep: TimeInterval = 0.5
    static let shorterTriggerWaitStep: TimeInterval = 0.1

    private let environment: Environment
    private var isPreviewingSounds = false
    private var activationObserver: NSObjectProtocol?

    private let textSizePopup = DevTypeTheme.makePopUpButton()
    private let expansionAnnouncementsPopup = DevTypeTheme.makePopUpButton()
    private let messageSpeechPopup = DevTypeTheme.makePopUpButton()
    private let shortcutHintsSwitch = NSSwitch()
    private let messageDurationPopup = DevTypeTheme.makePopUpButton()
    private let soundCuesSwitch = NSSwitch()
    private let alertSoundSwitch = NSSwitch()
    private let aiResultStylePopup = DevTypeTheme.makePopUpButton()
    private lazy var displayFlags = makeDisplayFlags()
    private lazy var undoHint = makeHint("prefs.accessibility.undoWindow.hint")
    private lazy var detectedLabel = DevTypeTheme.makeLabel(
        "",
        style: .callout,
        color: DevTypeTheme.textSecondary,
        wrapping: true
    )
    private lazy var undoSlider = AccessibleSliderRow(
        accessibilityLabel: loc.s("prefs.accessibility.undoWindow"),
        range: InjectTiming.undoWindowFloor...InjectTiming.undoWindowCeiling,
        numberOfTickMarks: Self.tickCount(
            from: InjectTiming.undoWindowFloor,
            to: InjectTiming.undoWindowCeiling,
            step: Self.undoWindowStep
        ),
        allowsTickMarkValuesOnly: true,
        onValueChanged: { [weak self] in self?.environment.setUndoWindow($0) },
        formatValue: { LocalizationManager.shared.s("prefs.accessibility.seconds", $0) }
    )
    private lazy var waitSlider = AccessibleSliderRow(
        accessibilityLabel: loc.s("prefs.accessibility.shorterTriggerWait"),
        range: EventTapEngine.prefixDebounceFloor...EventTapEngine.prefixDebounceCeiling,
        valueLabelWidth: 64,
        numberOfTickMarks: Self.tickCount(
            from: EventTapEngine.prefixDebounceFloor,
            to: EventTapEngine.prefixDebounceCeiling,
            step: Self.shorterTriggerWaitStep
        ),
        allowsTickMarkValuesOnly: true,
        onValueChanged: { [weak self] in self?.environment.setShorterTriggerWait($0) },
        formatValue: {
            LocalizationManager.shared.s("prefs.accessibility.milliseconds", Int(($0 * 1_000).rounded()))
        }
    )

    var undoSliderForTesting: AccessibleSliderRow { undoSlider }
    var waitSliderForTesting: AccessibleSliderRow { waitSlider }
    var detectedLabelForTesting: NSTextField { detectedLabel }

    init(environment: Environment = .live) {
        self.environment = environment
        super.init()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        if let activationObserver {
            NotificationCenter.default.removeObserver(activationObserver)
        }
    }

    // MARK: Layout

    override func build(into stack: NSStackView) {
        let cards = [
            makeOverviewCard(),
            makeDisplayCard(),
            makeSpokenFeedbackCard(),
            makeTimingCard(),
            makeSoundCard(),
            makeAssistiveCard()
        ]
        for card in cards {
            stack.addArrangedSubview(card)
        }
        pinWidth(of: cards, to: stack)

        ThemeEngine.shared.register(self, applyImmediately: false)
        // VoiceOver, Switch Control and the system display options change in System Settings, so
        // coming back from there must show the new state.
        activationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshSystemState() }
        }
    }

    private func makeOverviewCard() -> NSView {
        let card = makeCard(title: loc.s("prefs.accessibility.overview"), symbol: "accessibility")
        let buttons = AdaptiveButtonBar(buttons: [
            CapsuleButton(
                title: loc.s("prefs.accessibility.openSystem"),
                target: self,
                action: #selector(openSystemOptions)
            ),
            CapsuleButton(
                title: loc.s("prefs.accessibility.checkPermission"),
                target: self,
                action: #selector(openPermissionRecovery)
            )
        ])
        stackInCard(card, views: [makeHint("prefs.accessibility.overview.hint"), buttons])
        return card
    }

    private func makeDisplayCard() -> NSView {
        let card = makeCard(title: loc.s("prefs.accessibility.display"), symbol: "textformat.size")
        textSizePopup.removeAllItems()
        textSizePopup.addItem(withTitle: loc.s("prefs.accessibility.textSize.standard"))
        for scale in AccessibilityDisplayPreferences.allowedTextScales where scale > 1 {
            textSizePopup.addItem(withTitle: "\(Int((scale * 100).rounded()))%")
            textSizePopup.lastItem?.representedObject = scale
        }
        var views: [NSView] = [
            makePopupRow("prefs.accessibility.textSize", popup: textSizePopup, action: #selector(textSizeChanged)),
            makeHint("prefs.accessibility.textSize.hint")
        ]
        for flag in displayFlags {
            views.append(makeToggleRow(
                title: loc.s(flag.titleKey),
                toggle: flag.toggle,
                action: #selector(displayFlagChanged(_:))
            ))
            views.append(flag.systemNote)
        }
        views.append(makeHint("prefs.accessibility.display.hint"))
        stackInCard(card, views: views)
        return card
    }

    private func makeSpokenFeedbackCard() -> NSView {
        let card = makeCard(title: loc.s("prefs.accessibility.spoken"), symbol: "speaker.wave.2")
        fill(
            expansionAnnouncementsPopup,
            with: VoiceOverFeedbackVerbosity.allCases.map { (loc.s($0.localizationKey), $0.rawValue) }
        )
        fill(messageSpeechPopup, with: MessageSpeechPreference.allCases.map { (loc.s(Self.titleKey($0)), $0.rawValue) })
        stackInCard(card, views: [
            makePopupRow(
                "prefs.general.voiceOverFeedback",
                popup: expansionAnnouncementsPopup,
                action: #selector(expansionAnnouncementsChanged)
            ),
            makeHint("prefs.general.voiceOverFeedback.hint"),
            makePopupRow(
                "prefs.accessibility.messageSpeech",
                popup: messageSpeechPopup,
                action: #selector(messageSpeechChanged)
            ),
            makeHint("prefs.accessibility.messageSpeech.hint"),
            makeToggleRow(
                title: loc.s("prefs.accessibility.shortcutHints"),
                toggle: shortcutHintsSwitch,
                action: #selector(shortcutHintsChanged)
            )
        ])
        return card
    }

    private func makeTimingCard() -> NSView {
        let card = makeCard(title: loc.s("prefs.accessibility.timing"), symbol: "timer")
        fill(
            messageDurationPopup,
            with: MessageDurationPreference.allCases.map { (loc.s(Self.titleKey($0)), $0.rawValue) }
        )
        let reset = AdaptiveButtonBar(buttons: [
            CapsuleButton(
                title: loc.s("prefs.accessibility.timing.reset"),
                symbol: "arrow.counterclockwise",
                target: self,
                action: #selector(resetTiming)
            )
        ])
        stackInCard(card, views: [
            makePopupRow(
                "prefs.accessibility.messageDuration",
                popup: messageDurationPopup,
                action: #selector(messageDurationChanged)
            ),
            makeHint("prefs.accessibility.messageDuration.hint"),
            makeSliderTitle("prefs.accessibility.undoWindow"),
            undoSlider,
            undoHint,
            makeSliderTitle("prefs.accessibility.shorterTriggerWait"),
            waitSlider,
            makeHint("prefs.accessibility.shorterTriggerWait.hint"),
            reset
        ])
        return card
    }

    private func makeSoundCard() -> NSView {
        let card = makeCard(title: loc.s("prefs.accessibility.sound"), symbol: "music.note")
        let preview = AdaptiveButtonBar(buttons: [
            CapsuleButton(
                title: loc.s("prefs.accessibility.sound.preview"),
                symbol: "play.circle",
                target: self,
                action: #selector(previewSounds)
            )
        ])
        stackInCard(card, views: [
            makeToggleRow(
                title: loc.s("prefs.accessibility.sound.dictation"),
                toggle: soundCuesSwitch,
                action: #selector(soundCuesChanged)
            ),
            makeHint("prefs.accessibility.sound.hint"),
            makeToggleRow(
                title: loc.s("prefs.accessibility.sound.alert"),
                toggle: alertSoundSwitch,
                action: #selector(alertSoundChanged)
            ),
            makeHint("prefs.accessibility.sound.alert.hint"),
            preview
        ])
        return card
    }

    private func makeAssistiveCard() -> NSView {
        let card = makeCard(title: loc.s("prefs.accessibility.assistive"), symbol: "keyboard")
        fill(aiResultStylePopup, with: AIPreviewStyle.allCases.map { (loc.s($0.localizationKey), $0.rawValue) })
        let hotkeys = AdaptiveButtonBar(buttons: [
            CapsuleButton(
                title: loc.s("prefs.accessibility.openHotkeys"),
                target: self,
                action: #selector(openHotkeys)
            )
        ])
        detectedLabel.translatesAutoresizingMaskIntoConstraints = false
        stackInCard(card, views: [
            detectedLabel,
            makePopupRow(
                "prefs.accessibility.aiResults",
                popup: aiResultStylePopup,
                action: #selector(aiResultStyleChanged)
            ),
            makeHint("prefs.ai.previewStyle.hint"),
            makeHint("prefs.accessibility.hotkeys.hint"),
            hotkeys
        ])
        return card
    }

    private func makeDisplayFlags() -> [DisplayFlag] {
        func flag(
            _ titleKey: String,
            system: @escaping (DevTypeAccessibility.SystemDisplayOptions) -> Bool,
            get: @escaping () -> Bool,
            set: @escaping (Bool) -> Void
        ) -> DisplayFlag {
            DisplayFlag(
                titleKey: titleKey,
                toggle: NSSwitch(),
                systemNote: makeHint("prefs.accessibility.onInSystemSettings"),
                systemValue: system,
                preference: get,
                setPreference: set
            )
        }
        typealias Preferences = AccessibilityDisplayPreferences
        return [
            flag(
                "prefs.accessibility.increaseContrast",
                system: { $0.increaseContrast },
                get: { Preferences.increaseContrast },
                set: { Preferences.increaseContrast = $0 }
            ),
            flag(
                "prefs.accessibility.reduceMotion",
                system: { $0.reduceMotion },
                get: { Preferences.reduceMotion },
                set: { Preferences.reduceMotion = $0 }
            ),
            flag(
                "prefs.accessibility.reduceTransparency",
                system: { $0.reduceTransparency },
                get: { Preferences.reduceTransparency },
                set: { Preferences.reduceTransparency = $0 }
            ),
            flag(
                "prefs.accessibility.differentiateWithoutColor",
                system: { $0.differentiateWithoutColor },
                get: { Preferences.differentiateWithoutColor },
                set: { Preferences.differentiateWithoutColor = $0 }
            )
        ]
    }

    private static func titleKey(_ preference: MessageSpeechPreference) -> String {
        switch preference {
        case .all: return "prefs.accessibility.messageSpeech.all"
        case .warningsAndErrors: return "prefs.accessibility.messageSpeech.warningsAndErrors"
        }
    }

    private static func titleKey(_ preference: MessageDurationPreference) -> String {
        switch preference {
        case .standard: return "prefs.accessibility.messageDuration.standard"
        case .longer: return "prefs.accessibility.messageDuration.longer"
        case .longest: return "prefs.accessibility.messageDuration.longest"
        }
    }

    private static func tickCount(from floor: TimeInterval, to ceiling: TimeInterval, step: TimeInterval) -> Int {
        Int(((ceiling - floor) / step).rounded()) + 1
    }

    private func makeHint(_ key: String) -> NSTextField {
        let label = DevTypeTheme.makeLabel(
            loc.s(key),
            style: .micro,
            color: DevTypeTheme.textTertiary,
            wrapping: true
        )
        label.translatesAutoresizingMaskIntoConstraints = false
        return label
    }

    /// A slider's title sits on its own line: beside the slider it would clip at the text sizes
    /// this pane offers.
    private func makeSliderTitle(_ key: String) -> NSTextField {
        let label = DevTypeTheme.makeLabel(
            loc.s(key),
            style: .callout,
            weight: .medium,
            color: DevTypeTheme.textPrimary,
            wrapping: true
        )
        label.translatesAutoresizingMaskIntoConstraints = false
        // The slider carries this text as its own label; reading it twice helps nobody.
        label.dtSetAccessibilityElement(false)
        return label
    }

    /// `makeLabeledControlRow` with a title that wraps instead of clipping at large text sizes.
    private func makePopupRow(_ titleKey: String, popup: NSPopUpButton, action: Selector) -> NSView {
        let title = loc.s(titleKey)
        popup.translatesAutoresizingMaskIntoConstraints = false
        popup.target = self
        popup.action = action
        popup.setAccessibilityLabel(title)

        let label = DevTypeTheme.makeLabel(
            title,
            style: .callout,
            weight: .medium,
            color: DevTypeTheme.textPrimary,
            wrapping: true
        )
        label.translatesAutoresizingMaskIntoConstraints = false
        let row = PreferenceRowView()
        row.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(label)
        row.addSubview(popup)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: row.leadingAnchor),
            label.trailingAnchor.constraint(lessThanOrEqualTo: popup.leadingAnchor, constant: -12),
            label.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            label.topAnchor.constraint(greaterThanOrEqualTo: row.topAnchor, constant: 2),
            label.bottomAnchor.constraint(lessThanOrEqualTo: row.bottomAnchor, constant: -2),
            popup.trailingAnchor.constraint(equalTo: row.trailingAnchor),
            popup.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            popup.topAnchor.constraint(greaterThanOrEqualTo: row.topAnchor),
            popup.bottomAnchor.constraint(lessThanOrEqualTo: row.bottomAnchor),
            row.heightAnchor.constraint(greaterThanOrEqualToConstant: 26)
        ])
        return row
    }

    private func fill(_ popup: NSPopUpButton, with items: [(title: String, rawValue: String)]) {
        popup.removeAllItems()
        for item in items {
            popup.addItem(withTitle: item.title)
            popup.lastItem?.representedObject = item.rawValue
        }
    }

    private func select(_ rawValue: String, in popup: NSPopUpButton) {
        popup.selectItem(at: popup.indexOfItem(withRepresentedObject: rawValue))
    }

    // MARK: State

    override func reload() {
        guard isViewLoaded else { return }
        let scale = AccessibilityDisplayPreferences.textScale
        let scaleIndex = textSizePopup.itemArray.firstIndex { $0.representedObject as? Double == scale }
        // An explicit 100% has no row of its own; it is what Standard looks like.
        textSizePopup.selectItem(at: scaleIndex ?? 0)
        select(environment.expansionVerbosity().rawValue, in: expansionAnnouncementsPopup)
        select(AccessibilityDisplayPreferences.messageSpeech.rawValue, in: messageSpeechPopup)
        shortcutHintsSwitch.state = AccessibilityDisplayPreferences.speaksShortcutHints ? .on : .off
        soundCuesSwitch.state = environment.isSoundFeedbackEnabled() ? .on : .off
        alertSoundSwitch.state = VoiceSoundCuePreferences.usesSystemAlertSound ? .on : .off
        select(environment.aiPreviewStyle().rawValue, in: aiResultStylePopup)
        reloadTiming()
        refreshSystemState()
    }

    override var refreshesOnSelect: Bool { true }

    func applyTheme(_ snapshot: ThemeSnapshot) {
        refreshSystemState()
    }

    private func reloadTiming() {
        select(AccessibilityDisplayPreferences.messageDuration.rawValue, in: messageDurationPopup)
        undoSlider.setValue(environment.undoWindow())
        waitSlider.setValue(environment.shorterTriggerWait())
        let undoEnabled = environment.isExpansionUndoEnabled()
        undoSlider.slider.isEnabled = undoEnabled
        undoHint.stringValue = loc.s(
            undoEnabled ? "prefs.accessibility.undoWindow.hint" : "prefs.accessibility.undoWindow.disabled"
        )
    }

    /// The parts macOS owns: which display options are already on, and which assistive
    /// technologies are running.
    private func refreshSystemState() {
        let system = environment.systemDisplayOptions()
        for flag in displayFlags {
            let onInSystem = flag.systemValue(system)
            flag.toggle.state = onInSystem || flag.preference() ? .on : .off
            flag.toggle.isEnabled = !onInSystem
            flag.systemNote.isHidden = !onInSystem
            flag.toggle.setAccessibilityHelp(onInSystem ? flag.systemNote.stringValue : nil)
        }
        let detected = environment.assistiveTechnologies().map { loc.s($0.localizationKey) }
        detectedLabel.stringValue = detected.isEmpty
            ? loc.s("prefs.accessibility.assistive.none")
            : loc.s("prefs.accessibility.assistive.detected", detected.joined(separator: ", "))
    }

    // MARK: Actions

    @objc private func openSystemOptions() {
        if !environment.openSystemAccessibilityOptions() {
            ToastPanel.show(
                loc.s("prefs.accessibility.openSystem.failed"),
                symbol: "exclamationmark.triangle.fill",
                tone: .warning
            )
        }
    }

    @objc private func openPermissionRecovery() {
        environment.openPermissionRecovery()
    }

    @objc private func openHotkeys() {
        environment.openPreferencesTab(.hotkeys)
    }

    @objc private func textSizeChanged() {
        AccessibilityDisplayPreferences.textScale = textSizePopup.selectedItem?.representedObject as? Double
    }

    @objc private func displayFlagChanged(_ sender: NSSwitch) {
        displayFlags.first { $0.toggle === sender }?.setPreference(sender.state == .on)
    }

    @objc private func expansionAnnouncementsChanged() {
        guard let raw = expansionAnnouncementsPopup.selectedItem?.representedObject as? String,
              let verbosity = VoiceOverFeedbackVerbosity(rawValue: raw) else { return }
        environment.setExpansionVerbosity(verbosity)
        NotificationCenter.default.post(name: .devTypePreferencesChanged, object: nil)
    }

    @objc private func messageSpeechChanged() {
        guard let raw = messageSpeechPopup.selectedItem?.representedObject as? String,
              let speech = MessageSpeechPreference(rawValue: raw) else { return }
        AccessibilityDisplayPreferences.messageSpeech = speech
        NotificationCenter.default.post(name: .devTypePreferencesChanged, object: nil)
    }

    @objc private func shortcutHintsChanged() {
        AccessibilityDisplayPreferences.speaksShortcutHints = shortcutHintsSwitch.state == .on
        NotificationCenter.default.post(name: .devTypePreferencesChanged, object: nil)
    }

    @objc private func messageDurationChanged() {
        guard let raw = messageDurationPopup.selectedItem?.representedObject as? String,
              let duration = MessageDurationPreference(rawValue: raw) else { return }
        AccessibilityDisplayPreferences.messageDuration = duration
    }

    @objc private func resetTiming() {
        AccessibilityDisplayPreferences.messageDuration = .standard
        environment.setUndoWindow(nil)
        environment.setShorterTriggerWait(nil)
        reloadTiming()
        statusAnnouncer.announce(loc.s("prefs.accessibility.timing.reset.done"), deduplicate: false)
    }

    @objc private func soundCuesChanged() {
        environment.setSoundFeedbackEnabled(soundCuesSwitch.state == .on)
    }

    @objc private func alertSoundChanged() {
        VoiceSoundCuePreferences.usesSystemAlertSound = alertSoundSwitch.state == .on
    }

    @objc private func previewSounds() {
        // Ignored rather than disabled: disabling the focused button would drop keyboard focus.
        guard !isPreviewingSounds else { return }
        isPreviewingSounds = true
        let play = environment.previewSoundCues
        Task { @MainActor [weak self] in
            await play()
            self?.isPreviewingSounds = false
        }
    }

    @objc private func aiResultStyleChanged() {
        guard let raw = aiResultStylePopup.selectedItem?.representedObject as? String,
              let style = AIPreviewStyle(rawValue: raw) else { return }
        environment.setAIPreviewStyle(style)
    }
}
