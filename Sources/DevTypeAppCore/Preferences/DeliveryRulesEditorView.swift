import AppKit
import ExpanderEngine

extension PasteShortcut {
    init?(shortcut: DevTypeShortcut) {
        guard !shortcut.isModifierOnly, shortcut.hasModifier else { return nil }
        self.init(keyCode: shortcut.keyCode, carbonModifiers: shortcut.carbonModifiers)
    }

    var devTypeShortcut: DevTypeShortcut {
        DevTypeShortcut(keyCode: keyCode, carbonModifiers: carbonModifiers)
    }
}

/// Native AppKit editor for global and per-app injection delivery policies
/// (backend mode, optional custom paste chord, post-paste actions, plain-text override,
/// and per-app settle delay).
final class DeliveryRulesEditorView: NSView, NSTableViewDataSource, NSTableViewDelegate {

    private let policyStore: AppInjectionPolicyStore
    private let timingStore: InjectTimingStore
    private let tracker: LastExternalAppTracker
    private let loc = LocalizationManager.shared
    private let announcement: (String) -> Void
    private let feedbackSound: () -> Void
    private let excludedSelfBundleID: () -> String?

    let globalBackendPopup = DevTypeTheme.makePopUpButton()
    let globalShortcutRecorder: ShortcutRecorderView
    private(set) var globalResetShortcutButton: CapsuleButton!
    let globalPostPasteActionsPopup = DevTypeTheme.makePopUpButton()
    let globalForcePlainTextPopup = DevTypeTheme.makePopUpButton()

    let rulesTableView = NSTableView()
    let bundleIDField = NSTextField()
    let appBackendPopup = DevTypeTheme.makePopUpButton()
    let appShortcutRecorder: ShortcutRecorderView
    private(set) var appResetShortcutButton: CapsuleButton!
    let appPostPasteActionsPopup = DevTypeTheme.makePopUpButton()
    let appForcePlainTextPopup = DevTypeTheme.makePopUpButton()
    let appSettleDelayField = NSTextField()
    let appDelimiterModePopup = DevTypeTheme.makePopUpButton()
    let appDelimiterSetPopup = DevTypeTheme.makePopUpButton()
    let appCustomDelimitersField = NSTextField()
    private(set) var quickActionButton: CapsuleButton!
    private(set) var chooseAppButton: CapsuleButton!
    private(set) var saveRuleButton: CapsuleButton!
    private(set) var removeRuleButton: CapsuleButton!

    private let tableContainer = PreferenceTableAreaView()
    private let emptyLabel = DevTypeTheme.makeLabel(
        "",
        style: .caption,
        color: DevTypeTheme.textTertiary
    )
    private let feedbackBanner = NSView()
    private let feedbackLabel = DevTypeTheme.makeLabel(
        "",
        style: .caption2,
        weight: .medium,
        color: DevTypeTheme.statusOrange,
        wrapping: true
    )

    private var rules: [(bundleID: String, policy: AppInjectionPolicy)] = []
    private var trackerToken: UUID?
    private var keyWindowObserver: NSObjectProtocol?

    var validationFeedback: String? {
        feedbackBanner.isHidden ? nil : feedbackLabel.stringValue
    }

    init(
        policyStore: AppInjectionPolicyStore = .shared,
        timingStore: InjectTimingStore = .shared,
        tracker: LastExternalAppTracker = .shared,
        excludedSelfBundleID: @escaping () -> String? = { Bundle.main.bundleIdentifier },
        announcement: @escaping (String) -> Void = DevTypeAccessibility.announce,
        feedbackSound: @escaping () -> Void = { NSSound.beep() }
    ) {
        self.policyStore = policyStore
        self.timingStore = timingStore
        self.tracker = tracker
        self.excludedSelfBundleID = excludedSelfBundleID
        self.announcement = announcement
        self.feedbackSound = feedbackSound
        self.globalShortcutRecorder = ShortcutRecorderView(
            shortcut: nil,
            accessibilityLabel: LocalizationManager.shared.s("prefs.general.deliveryRules.globalShortcut"),
            allowsModifierOnly: false
        )
        self.appShortcutRecorder = ShortcutRecorderView(
            shortcut: nil,
            accessibilityLabel: LocalizationManager.shared.s("prefs.general.deliveryRules.appShortcut"),
            allowsModifierOnly: false
        )
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        setupUI()
        trackerToken = tracker.addObserver { [weak self] in
            if Thread.isMainThread {
                self?.refreshQuickAction()
            } else {
                DispatchQueue.main.async { [weak self] in
                    self?.refreshQuickAction()
                }
            }
        }
        reload()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        if let trackerToken {
            tracker.removeObserver(trackerToken)
        }
        if let keyWindowObserver {
            NotificationCenter.default.removeObserver(keyWindowObserver)
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let keyWindowObserver {
            NotificationCenter.default.removeObserver(keyWindowObserver)
            self.keyWindowObserver = nil
        }
        if let window {
            keyWindowObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.didBecomeKeyNotification,
                object: window,
                queue: .main
            ) { [weak self] _ in
                self?.refreshQuickAction()
            }
            refreshQuickAction()
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyDynamicLayerColors()
    }

    // MARK: - Reload

    func reload() {
        let global = policyStore.globalPolicy()
        selectBackend(global.backend, in: globalBackendPopup)
        globalShortcutRecorder.setShortcut(global.pasteShortcut?.devTypeShortcut)
        globalResetShortcutButton.isEnabled = global.pasteShortcut != nil
        selectGlobalPostPasteActionMode(global.postPasteActions ?? .disabled)
        selectGlobalForcePlainText(global.forcePlainText ?? false)

        rules = policyStore.allAppPolicies()
        rulesTableView.reloadData()
        emptyLabel.stringValue = rules.isEmpty ? loc.s("prefs.general.deliveryRules.empty") : ""
        emptyLabel.isHidden = !rules.isEmpty
        refreshQuickAction()
        refreshRemoveButton()
    }

    func refreshQuickAction() {
        if let externalApp = tracker.lastExternalApp {
            quickActionButton.title = loc.s("prefs.general.deliveryRules.useRecent", externalApp.localizedName)
            quickActionButton.isEnabled = true
        } else {
            quickActionButton.title = loc.s("applist.noRecentApp")
            quickActionButton.isEnabled = false
        }
    }

    func clearFeedback() {
        feedbackLabel.stringValue = ""
        feedbackLabel.setAccessibilityLabel("")
        feedbackLabel.setAccessibilityHelp(nil)
        feedbackBanner.isHidden = true
    }

    // MARK: - Setup

    private func setupUI() {
        let globalSectionLabel = DevTypeTheme.makeLabel(
            loc.s("prefs.general.deliveryRules.globalSection"),
            style: .footnote,
            weight: .semibold,
            color: DevTypeTheme.textPrimary
        )
        globalSectionLabel.translatesAutoresizingMaskIntoConstraints = false

        configureBackendPopup(
            globalBackendPopup,
            accessibilityLabel: loc.s("prefs.general.deliveryRules.globalBackend"),
            action: #selector(globalBackendChanged)
        )

        globalShortcutRecorder.onChange = { [weak self] recorded in
            self?.applyGlobalShortcut(recorded)
        }
        globalResetShortcutButton = CapsuleButton(
            title: loc.s("prefs.general.deliveryRules.resetShortcut"),
            symbol: "arrow.counterclockwise",
            style: .secondary,
            target: self,
            action: #selector(resetGlobalShortcutTapped)
        )

        let globalBackendLabel = DevTypeTheme.makeLabel(
            loc.s("prefs.general.deliveryRules.backend"),
            style: .caption,
            color: DevTypeTheme.textSecondary
        )
        let globalShortcutLabel = DevTypeTheme.makeLabel(
            loc.s("prefs.general.deliveryRules.pasteShortcut"),
            style: .caption,
            color: DevTypeTheme.textSecondary
        )

        let globalControlsRow = NSStackView(views: [
            globalBackendLabel,
            globalBackendPopup,
            globalShortcutLabel,
            globalShortcutRecorder,
            globalResetShortcutButton
        ])
        globalControlsRow.orientation = .horizontal
        globalControlsRow.alignment = .centerY
        globalControlsRow.spacing = 8
        globalControlsRow.translatesAutoresizingMaskIntoConstraints = false

        configurePostPasteActionsPopup(
            globalPostPasteActionsPopup,
            includeInheritDefault: false,
            accessibilityLabel: loc.s("prefs.general.deliveryRules.globalPostPasteActions"),
            accessibilityHelp: loc.s("prefs.general.deliveryRules.postPasteActions.help"),
            action: #selector(globalPostPasteActionsChanged)
        )
        let globalPostPasteLabel = DevTypeTheme.makeLabel(
            loc.s("prefs.general.deliveryRules.postPasteActions"),
            style: .caption,
            color: DevTypeTheme.textSecondary
        )
        let globalPostPasteRow = NSStackView(views: [
            globalPostPasteLabel,
            globalPostPasteActionsPopup
        ])
        globalPostPasteRow.orientation = .horizontal
        globalPostPasteRow.alignment = .centerY
        globalPostPasteRow.spacing = 8
        globalPostPasteRow.translatesAutoresizingMaskIntoConstraints = false

        configureForcePlainTextPopup(
            globalForcePlainTextPopup,
            includeInheritDefault: false,
            accessibilityLabel: loc.s("prefs.general.deliveryRules.globalForcePlainText"),
            accessibilityHelp: loc.s("prefs.general.deliveryRules.forcePlainText.help"),
            action: #selector(globalForcePlainTextChanged)
        )
        let globalForcePlainTextLabel = DevTypeTheme.makeLabel(
            loc.s("prefs.general.deliveryRules.forcePlainText"),
            style: .caption,
            color: DevTypeTheme.textSecondary
        )
        let globalForcePlainTextRow = NSStackView(views: [
            globalForcePlainTextLabel,
            globalForcePlainTextPopup
        ])
        globalForcePlainTextRow.orientation = .horizontal
        globalForcePlainTextRow.alignment = .centerY
        globalForcePlainTextRow.spacing = 8
        globalForcePlainTextRow.translatesAutoresizingMaskIntoConstraints = false

        let unicodeHint = DevTypeTheme.makeLabel(
            loc.s("prefs.general.deliveryRules.unicodeHint"),
            style: .micro,
            color: DevTypeTheme.textTertiary,
            wrapping: true
        )
        unicodeHint.translatesAutoresizingMaskIntoConstraints = false

        let postPasteHint = DevTypeTheme.makeLabel(
            loc.s("prefs.general.deliveryRules.postPasteHint"),
            style: .micro,
            color: DevTypeTheme.textTertiary,
            wrapping: true
        )
        postPasteHint.translatesAutoresizingMaskIntoConstraints = false

        let perAppSectionLabel = DevTypeTheme.makeLabel(
            loc.s("prefs.general.deliveryRules.perAppSection"),
            style: .footnote,
            weight: .semibold,
            color: DevTypeTheme.textPrimary
        )
        perAppSectionLabel.translatesAutoresizingMaskIntoConstraints = false

        rulesTableView.headerView = nil
        rulesTableView.dtBindRowHeight(base: 24)
        rulesTableView.backgroundColor = .clear
        rulesTableView.gridStyleMask = []
        rulesTableView.usesAlternatingRowBackgroundColors = false
        rulesTableView.allowsMultipleSelection = false
        rulesTableView.dataSource = self
        rulesTableView.delegate = self
        rulesTableView.addTableColumn(NSTableColumn(
            identifier: NSUserInterfaceItemIdentifier("deliveryRule")
        ))
        rulesTableView.setAccessibilityLabel(loc.s("prefs.general.deliveryRules.perAppSection"))

        let scroll = NSScrollView()
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        scroll.drawsBackground = false
        scroll.documentView = rulesTableView

        tableContainer.translatesAutoresizingMaskIntoConstraints = false
        tableContainer.wantsLayer = true
        tableContainer.layer?.cornerRadius = DevTypeTheme.Radius.control
        tableContainer.layer?.borderWidth = 1

        emptyLabel.translatesAutoresizingMaskIntoConstraints = false
        emptyLabel.alignment = .center
        emptyLabel.maximumNumberOfLines = 2
        emptyLabel.stringValue = loc.s("prefs.general.deliveryRules.empty")
        tableContainer.addSubview(scroll)
        tableContainer.addSubview(emptyLabel)

        NSLayoutConstraint.activate([
            tableContainer.heightAnchor.constraint(equalToConstant: 110),
            scroll.topAnchor.constraint(equalTo: tableContainer.topAnchor, constant: 4),
            scroll.leadingAnchor.constraint(equalTo: tableContainer.leadingAnchor, constant: 6),
            scroll.trailingAnchor.constraint(equalTo: tableContainer.trailingAnchor, constant: -6),
            scroll.bottomAnchor.constraint(equalTo: tableContainer.bottomAnchor, constant: -4),
            emptyLabel.centerYAnchor.constraint(equalTo: tableContainer.centerYAnchor),
            emptyLabel.leadingAnchor.constraint(greaterThanOrEqualTo: tableContainer.leadingAnchor, constant: 16),
            emptyLabel.trailingAnchor.constraint(lessThanOrEqualTo: tableContainer.trailingAnchor, constant: -16),
            emptyLabel.centerXAnchor.constraint(equalTo: tableContainer.centerXAnchor)
        ])

        bundleIDField.translatesAutoresizingMaskIntoConstraints = false
        bundleIDField.placeholderString = loc.s("prefs.general.mutedApps.bundleID")
        bundleIDField.dtBindFont(style: .footnote)
        bundleIDField.setAccessibilityLabel(loc.s("prefs.general.mutedApps.bundleID"))
        bundleIDField.target = self
        bundleIDField.action = #selector(saveRuleTapped)
        bundleIDField.setContentHuggingPriority(.defaultLow, for: .horizontal)
        bundleIDField.widthAnchor.constraint(greaterThanOrEqualToConstant: 160).isActive = true

        chooseAppButton = CapsuleButton(
            title: loc.s("appscope.chooseApp"),
            symbol: "macwindow.badge.plus",
            style: .secondary,
            target: self,
            action: #selector(chooseAppTapped)
        )
        quickActionButton = CapsuleButton(
            title: loc.s("applist.noRecentApp"),
            symbol: "clock.arrow.circlepath",
            style: .secondary,
            target: self,
            action: #selector(quickActionTapped)
        )
        quickActionButton.isEnabled = false

        let appPickerRow = NSStackView(views: [bundleIDField, chooseAppButton, quickActionButton])
        appPickerRow.orientation = .horizontal
        appPickerRow.alignment = .centerY
        appPickerRow.spacing = 8
        appPickerRow.translatesAutoresizingMaskIntoConstraints = false

        configureBackendPopup(
            appBackendPopup,
            accessibilityLabel: loc.s("prefs.general.deliveryRules.appBackend"),
            action: nil
        )
        selectBackend(.auto, in: appBackendPopup)

        appShortcutRecorder.onChange = { [weak self] recorded in
            self?.appResetShortcutButton.isEnabled = recorded != nil
        }
        appResetShortcutButton = CapsuleButton(
            title: loc.s("prefs.general.deliveryRules.inheritShortcut"),
            symbol: "arrow.counterclockwise",
            style: .secondary,
            target: self,
            action: #selector(clearAppShortcutTapped)
        )
        appResetShortcutButton.isEnabled = false

        let appRuleControlsRow = NSStackView(views: [
            appBackendPopup,
            appShortcutRecorder,
            appResetShortcutButton
        ])
        appRuleControlsRow.orientation = .horizontal
        appRuleControlsRow.alignment = .centerY
        appRuleControlsRow.spacing = 8
        appRuleControlsRow.translatesAutoresizingMaskIntoConstraints = false

        configurePostPasteActionsPopup(
            appPostPasteActionsPopup,
            includeInheritDefault: true,
            accessibilityLabel: loc.s("prefs.general.deliveryRules.appPostPasteActions"),
            accessibilityHelp: loc.s("prefs.general.deliveryRules.postPasteActions.help"),
            action: nil
        )
        selectAppPostPasteActionMode(nil)

        let appPostPasteLabel = DevTypeTheme.makeLabel(
            loc.s("prefs.general.deliveryRules.postPasteActions"),
            style: .caption,
            color: DevTypeTheme.textSecondary
        )
        let appSettleDelayLabel = DevTypeTheme.makeLabel(
            loc.s("prefs.general.deliveryRules.settleDelay"),
            style: .caption,
            color: DevTypeTheme.textSecondary
        )

        appSettleDelayField.translatesAutoresizingMaskIntoConstraints = false
        appSettleDelayField.placeholderString = loc.s("prefs.general.deliveryRules.settleDelayPlaceholder")
        appSettleDelayField.dtBindFont(style: .footnote)
        appSettleDelayField.setAccessibilityLabel(loc.s("prefs.general.deliveryRules.appSettleDelay"))
        appSettleDelayField.setAccessibilityHelp(loc.s("prefs.general.deliveryRules.settleDelay.help"))
        appSettleDelayField.target = self
        appSettleDelayField.action = #selector(saveRuleTapped)
        appSettleDelayField.widthAnchor.constraint(equalToConstant: 110).isActive = true

        let appPostPasteRow = NSStackView(views: [
            appPostPasteLabel,
            appPostPasteActionsPopup,
            appSettleDelayLabel,
            appSettleDelayField
        ])
        appPostPasteRow.orientation = .horizontal
        appPostPasteRow.alignment = .centerY
        appPostPasteRow.spacing = 8
        appPostPasteRow.translatesAutoresizingMaskIntoConstraints = false

        configureForcePlainTextPopup(
            appForcePlainTextPopup,
            includeInheritDefault: true,
            accessibilityLabel: loc.s("prefs.general.deliveryRules.appForcePlainText"),
            accessibilityHelp: loc.s("prefs.general.deliveryRules.forcePlainText.help"),
            action: nil
        )
        selectAppForcePlainText(nil)

        let appForcePlainTextLabel = DevTypeTheme.makeLabel(
            loc.s("prefs.general.deliveryRules.forcePlainText"),
            style: .caption,
            color: DevTypeTheme.textSecondary
        )
        let appForcePlainTextRow = NSStackView(views: [
            appForcePlainTextLabel,
            appForcePlainTextPopup
        ])
        appForcePlainTextRow.orientation = .horizontal
        appForcePlainTextRow.alignment = .centerY
        appForcePlainTextRow.spacing = 8
        appForcePlainTextRow.translatesAutoresizingMaskIntoConstraints = false

        configureAppDelimiterModePopup()
        configureAppDelimiterSetPopup()
        appCustomDelimitersField.translatesAutoresizingMaskIntoConstraints = false
        appCustomDelimitersField.placeholderString = loc.s("prefs.general.deliveryRules.customDelimitersPlaceholder")
        appCustomDelimitersField.dtBindFont(style: .footnote, family: .monospaced)
        appCustomDelimitersField.setAccessibilityLabel(loc.s("prefs.general.deliveryRules.customDelimiters"))
        appCustomDelimitersField.target = self
        appCustomDelimitersField.action = #selector(saveRuleTapped)
        appCustomDelimitersField.widthAnchor.constraint(greaterThanOrEqualToConstant: 100).isActive = true

        let appTriggerLabel = DevTypeTheme.makeLabel(
            loc.s("prefs.general.deliveryRules.triggerMode"),
            style: .caption,
            color: DevTypeTheme.textSecondary
        )
        let appTriggerRow = NSStackView(views: [
            appTriggerLabel,
            appDelimiterModePopup,
            appDelimiterSetPopup,
            appCustomDelimitersField
        ])
        appTriggerRow.orientation = .horizontal
        appTriggerRow.alignment = .centerY
        appTriggerRow.spacing = 8
        appTriggerRow.translatesAutoresizingMaskIntoConstraints = false
        selectAppExpansionPolicy(nil)

        saveRuleButton = CapsuleButton(
            title: loc.s("prefs.general.deliveryRules.saveRule"),
            symbol: "plus",
            style: .primary,
            target: self,
            action: #selector(saveRuleTapped)
        )
        removeRuleButton = CapsuleButton(
            title: loc.s("common.remove"),
            symbol: "trash",
            style: .destructive,
            target: self,
            action: #selector(removeSelectedRuleTapped)
        )
        removeRuleButton.isEnabled = false

        let actionRow = NSStackView(views: [saveRuleButton, removeRuleButton])
        actionRow.orientation = .horizontal
        actionRow.alignment = .centerY
        actionRow.spacing = 8
        actionRow.translatesAutoresizingMaskIntoConstraints = false

        feedbackBanner.translatesAutoresizingMaskIntoConstraints = false
        feedbackBanner.wantsLayer = true
        feedbackBanner.layer?.cornerRadius = DevTypeTheme.Radius.control
        feedbackBanner.layer?.borderWidth = 1
        feedbackBanner.isHidden = true

        feedbackLabel.translatesAutoresizingMaskIntoConstraints = false
        feedbackBanner.addSubview(feedbackLabel)
        NSLayoutConstraint.activate([
            feedbackLabel.topAnchor.constraint(equalTo: feedbackBanner.topAnchor, constant: 6),
            feedbackLabel.bottomAnchor.constraint(equalTo: feedbackBanner.bottomAnchor, constant: -6),
            feedbackLabel.leadingAnchor.constraint(equalTo: feedbackBanner.leadingAnchor, constant: 10),
            feedbackLabel.trailingAnchor.constraint(equalTo: feedbackBanner.trailingAnchor, constant: -10)
        ])

        let rootStack = NSStackView(views: [
            globalSectionLabel,
            globalControlsRow,
            globalPostPasteRow,
            globalForcePlainTextRow,
            unicodeHint,
            postPasteHint,
            perAppSectionLabel,
            tableContainer,
            appPickerRow,
            appRuleControlsRow,
            appPostPasteRow,
            appForcePlainTextRow,
            appTriggerRow,
            actionRow,
            feedbackBanner
        ])
        rootStack.orientation = .vertical
        rootStack.alignment = .leading
        rootStack.spacing = 8
        rootStack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(rootStack)

        NSLayoutConstraint.activate([
            rootStack.topAnchor.constraint(equalTo: topAnchor),
            rootStack.leadingAnchor.constraint(equalTo: leadingAnchor),
            rootStack.trailingAnchor.constraint(equalTo: trailingAnchor),
            rootStack.bottomAnchor.constraint(equalTo: bottomAnchor),
            unicodeHint.widthAnchor.constraint(equalTo: rootStack.widthAnchor),
            postPasteHint.widthAnchor.constraint(equalTo: rootStack.widthAnchor),
            tableContainer.widthAnchor.constraint(equalTo: rootStack.widthAnchor),
            appPickerRow.widthAnchor.constraint(equalTo: rootStack.widthAnchor),
            feedbackBanner.widthAnchor.constraint(equalTo: rootStack.widthAnchor)
        ])

        applyDynamicLayerColors()
    }

    private func configureBackendPopup(
        _ popup: NSPopUpButton,
        accessibilityLabel: String,
        action: Selector?
    ) {
        popup.translatesAutoresizingMaskIntoConstraints = false
        popup.removeAllItems()
        for mode in InjectionBackendMode.allCases {
            popup.addItem(withTitle: backendTitle(for: mode))
            popup.lastItem?.representedObject = mode.rawValue
        }
        popup.target = action == nil ? nil : self
        popup.action = action
        popup.setAccessibilityLabel(accessibilityLabel)
    }

    private func selectBackend(_ mode: InjectionBackendMode, in popup: NSPopUpButton) {
        for (index, item) in InjectionBackendMode.allCases.enumerated() where item == mode {
            popup.selectItem(at: index)
            return
        }
    }

    private func selectedBackend(in popup: NSPopUpButton) -> InjectionBackendMode {
        guard let raw = popup.selectedItem?.representedObject as? String,
              let mode = InjectionBackendMode(rawValue: raw) else {
            return .auto
        }
        return mode
    }

    private func backendTitle(for mode: InjectionBackendMode) -> String {
        switch mode {
        case .auto: return loc.s("prefs.general.deliveryRules.backend.auto")
        case .unicode: return loc.s("prefs.general.deliveryRules.backend.unicode")
        case .clipboard: return loc.s("prefs.general.deliveryRules.backend.clipboard")
        }
    }

    private func configurePostPasteActionsPopup(
        _ popup: NSPopUpButton,
        includeInheritDefault: Bool,
        accessibilityLabel: String,
        accessibilityHelp: String,
        action: Selector?
    ) {
        popup.translatesAutoresizingMaskIntoConstraints = false
        popup.removeAllItems()
        if includeInheritDefault {
            popup.addItem(withTitle: loc.s("prefs.general.deliveryRules.inheritPostPasteActions"))
            popup.lastItem?.representedObject = nil
        }
        for mode in PostPasteActionMode.allCases {
            popup.addItem(withTitle: postPasteActionTitle(for: mode))
            popup.lastItem?.representedObject = mode.rawValue
        }
        popup.target = action == nil ? nil : self
        popup.action = action
        popup.setAccessibilityLabel(accessibilityLabel)
        popup.setAccessibilityHelp(accessibilityHelp)
    }

    private func selectGlobalPostPasteActionMode(_ mode: PostPasteActionMode) {
        for (index, item) in PostPasteActionMode.allCases.enumerated() where item == mode {
            globalPostPasteActionsPopup.selectItem(at: index)
            return
        }
    }

    private func selectedGlobalPostPasteActionMode() -> PostPasteActionMode {
        guard let raw = globalPostPasteActionsPopup.selectedItem?.representedObject as? String,
              let mode = PostPasteActionMode(rawValue: raw) else {
            return .disabled
        }
        return mode
    }

    private func selectAppPostPasteActionMode(_ mode: PostPasteActionMode?) {
        guard let mode else {
            appPostPasteActionsPopup.selectItem(at: 0)
            return
        }
        for (index, item) in PostPasteActionMode.allCases.enumerated() where item == mode {
            appPostPasteActionsPopup.selectItem(at: index + 1)
            return
        }
    }

    private func selectedAppPostPasteActionMode() -> PostPasteActionMode? {
        guard let raw = appPostPasteActionsPopup.selectedItem?.representedObject as? String else {
            return nil
        }
        return PostPasteActionMode(rawValue: raw)
    }

    private func postPasteActionTitle(for mode: PostPasteActionMode) -> String {
        switch mode {
        case .disabled: return loc.s("prefs.general.deliveryRules.postPasteActions.disabled")
        case .cursorOnly: return loc.s("prefs.general.deliveryRules.postPasteActions.cursorOnly")
        case .cursorAndTrailingKeys: return loc.s("prefs.general.deliveryRules.postPasteActions.cursorAndTrailingKeys")
        }
    }

    private func configureForcePlainTextPopup(
        _ popup: NSPopUpButton,
        includeInheritDefault: Bool,
        accessibilityLabel: String,
        accessibilityHelp: String,
        action: Selector?
    ) {
        popup.translatesAutoresizingMaskIntoConstraints = false
        popup.removeAllItems()
        if includeInheritDefault {
            popup.addItem(withTitle: loc.s("prefs.general.deliveryRules.inheritForcePlainText"))
            popup.lastItem?.representedObject = nil
        }
        popup.addItem(withTitle: forcePlainTextTitle(for: false))
        popup.lastItem?.representedObject = false
        popup.addItem(withTitle: forcePlainTextTitle(for: true))
        popup.lastItem?.representedObject = true
        popup.target = action == nil ? nil : self
        popup.action = action
        popup.setAccessibilityLabel(accessibilityLabel)
        popup.setAccessibilityHelp(accessibilityHelp)
    }

    private func selectGlobalForcePlainText(_ forcePlainText: Bool) {
        globalForcePlainTextPopup.selectItem(at: forcePlainText ? 1 : 0)
    }

    private func selectedGlobalForcePlainText() -> Bool {
        globalForcePlainTextPopup.selectedItem?.representedObject as? Bool ?? false
    }

    private func selectAppForcePlainText(_ forcePlainText: Bool?) {
        guard let forcePlainText else {
            appForcePlainTextPopup.selectItem(at: 0)
            return
        }
        appForcePlainTextPopup.selectItem(at: forcePlainText ? 2 : 1)
    }

    private func selectedAppForcePlainText() -> Bool? {
        appForcePlainTextPopup.selectedItem?.representedObject as? Bool
    }

    private func forcePlainTextTitle(for forcePlainText: Bool) -> String {
        forcePlainText
            ? loc.s("prefs.general.deliveryRules.forcePlainText.on")
            : loc.s("prefs.general.deliveryRules.forcePlainText.off")
    }

    private func configureAppDelimiterModePopup() {
        appDelimiterModePopup.translatesAutoresizingMaskIntoConstraints = false
        appDelimiterModePopup.removeAllItems()
        appDelimiterModePopup.addItem(withTitle: loc.s("prefs.general.deliveryRules.triggerMode.inherit"))
        appDelimiterModePopup.lastItem?.representedObject = nil
        for mode in ExpansionDelimiterMode.allCases {
            appDelimiterModePopup.addItem(withTitle: delimiterModeTitle(for: mode))
            appDelimiterModePopup.lastItem?.representedObject = mode.rawValue
        }
        appDelimiterModePopup.target = self
        appDelimiterModePopup.action = #selector(appTriggerControlsChanged)
        appDelimiterModePopup.setAccessibilityLabel(loc.s("prefs.general.deliveryRules.triggerMode"))
    }

    private func configureAppDelimiterSetPopup() {
        appDelimiterSetPopup.translatesAutoresizingMaskIntoConstraints = false
        appDelimiterSetPopup.removeAllItems()
        appDelimiterSetPopup.addItem(withTitle: loc.s("prefs.general.deliveryRules.delimiterSet.allNonWord"))
        appDelimiterSetPopup.lastItem?.representedObject = "allNonWord"
        appDelimiterSetPopup.addItem(withTitle: loc.s("prefs.general.deliveryRules.delimiterSet.whitespaceOnly"))
        appDelimiterSetPopup.lastItem?.representedObject = "whitespaceOnly"
        appDelimiterSetPopup.addItem(withTitle: loc.s("prefs.general.deliveryRules.delimiterSet.custom"))
        appDelimiterSetPopup.lastItem?.representedObject = "custom"
        appDelimiterSetPopup.target = self
        appDelimiterSetPopup.action = #selector(appTriggerControlsChanged)
        appDelimiterSetPopup.setAccessibilityLabel(loc.s("prefs.general.deliveryRules.delimiterSet"))
    }

    private func delimiterModeTitle(for mode: ExpansionDelimiterMode) -> String {
        switch mode {
        case .immediate:
            return loc.s("prefs.general.deliveryRules.triggerMode.immediate")
        case .keepDelimiter:
            return loc.s("prefs.general.deliveryRules.triggerMode.keepDelimiter")
        case .abandonDelimiter:
            return loc.s("prefs.general.deliveryRules.triggerMode.abandonDelimiter")
        }
    }

    private func selectedAppDelimiterMode() -> ExpansionDelimiterMode? {
        guard let raw = appDelimiterModePopup.selectedItem?.representedObject as? String else {
            return nil
        }
        return ExpansionDelimiterMode(rawValue: raw)
    }

    private func selectAppExpansionPolicy(_ policy: ExpansionPolicy?) {
        guard let policy else {
            appDelimiterModePopup.selectItem(at: 0)
            appDelimiterSetPopup.selectItem(at: 0)
            appCustomDelimitersField.stringValue = ""
            refreshAppTriggerControlStates()
            return
        }
        for (index, mode) in ExpansionDelimiterMode.allCases.enumerated() where mode == policy.delimiterMode {
            appDelimiterModePopup.selectItem(at: index + 1)
            break
        }
        switch policy.delimiterSet {
        case .allNonWord:
            appDelimiterSetPopup.selectItem(at: 0)
            appCustomDelimitersField.stringValue = ""
        case .whitespaceOnly:
            appDelimiterSetPopup.selectItem(at: 1)
            appCustomDelimitersField.stringValue = ""
        case .custom(let chars):
            appDelimiterSetPopup.selectItem(at: 2)
            appCustomDelimitersField.stringValue = chars
        }
        refreshAppTriggerControlStates()
    }

    private func refreshAppTriggerControlStates() {
        let mode = selectedAppDelimiterMode()
        let usesDelimiters = mode == .keepDelimiter || mode == .abandonDelimiter
        appDelimiterSetPopup.isEnabled = usesDelimiters
        appDelimiterSetPopup.isHidden = !usesDelimiters
        let selectedSet = appDelimiterSetPopup.selectedItem?.representedObject as? String
        let showCustom = usesDelimiters && selectedSet == "custom"
        appCustomDelimitersField.isEnabled = showCustom
        appCustomDelimitersField.isHidden = !showCustom
    }

    private func parseAppExpansionPolicyInput() -> (valid: Bool, policy: ExpansionPolicy?) {
        guard let mode = selectedAppDelimiterMode() else {
            return (true, nil)
        }
        guard mode != .immediate else {
            return (true, ExpansionPolicy(delimiterMode: .immediate, delimiterSet: .allNonWord))
        }
        let selectedSet = appDelimiterSetPopup.selectedItem?.representedObject as? String
        let delimiterSet: DelimiterSet
        switch selectedSet {
        case "whitespaceOnly":
            delimiterSet = .whitespaceOnly
        case "custom":
            let custom = appCustomDelimitersField.stringValue
            guard !custom.isEmpty else {
                return (false, nil)
            }
            delimiterSet = .custom(custom)
        default:
            delimiterSet = .allNonWord
        }
        return (true, ExpansionPolicy(delimiterMode: mode, delimiterSet: delimiterSet))
    }

    private func expansionPolicySummary(for policy: ExpansionPolicy) -> String {
        let modeText = delimiterModeTitle(for: policy.delimiterMode)
        guard policy.delimiterMode != .immediate else {
            return modeText
        }
        let setText: String
        switch policy.delimiterSet {
        case .allNonWord:
            setText = loc.s("prefs.general.deliveryRules.delimiterSet.allNonWord")
        case .whitespaceOnly:
            setText = loc.s("prefs.general.deliveryRules.delimiterSet.whitespaceOnly")
        case .custom(let chars):
            setText = chars
        }
        return "\(modeText) (\(setText))"
    }

    @objc func appTriggerControlsChanged() {
        refreshAppTriggerControlStates()
    }

    private func parseSettleDelayInput() -> (valid: Bool, seconds: TimeInterval?) {
        let trimmed = appSettleDelayField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return (true, nil)
        }
        guard let milliseconds = Double(trimmed),
              milliseconds.isFinite,
              milliseconds > 0,
              let clamped = InjectTiming.clampedOptionalPostPasteSettle(milliseconds / 1000.0) else {
            return (false, nil)
        }
        return (true, clamped)
    }

    private func applyDynamicLayerColors() {
        // swiftlint:disable no_raw_layer_cgcolor
        dtPerformWithEffectiveAppearance {
            tableContainer.layer?.backgroundColor = DevTypeTheme.contrastOverlay(0.035).cgColor
            tableContainer.layer?.borderColor = DevTypeTheme.hairline.cgColor
            feedbackBanner.layer?.backgroundColor = DevTypeTheme.statusOrange.withAlphaComponent(0.10).cgColor
            feedbackBanner.layer?.borderColor = DevTypeTheme.statusOrange.withAlphaComponent(0.35).cgColor
        }
        // swiftlint:enable no_raw_layer_cgcolor
    }

    private func showFeedback(_ message: String) {
        feedbackLabel.stringValue = message
        feedbackLabel.textColor = DevTypeTheme.statusOrange
        feedbackLabel.setAccessibilityLabel(message)
        feedbackLabel.setAccessibilityHelp(message)
        feedbackBanner.isHidden = false
        feedbackSound()
        announcement(message)
    }

    private func refreshRemoveButton() {
        removeRuleButton.isEnabled = rulesTableView.selectedRow >= 0 && rulesTableView.selectedRow < rules.count
    }

    // MARK: - Actions

    @objc private func globalBackendChanged() {
        var policy = policyStore.globalPolicy()
        policy.backend = selectedBackend(in: globalBackendPopup)
        policyStore.setGlobalPolicy(policy)
        reload()
    }

    @objc func globalPostPasteActionsChanged() {
        var policy = policyStore.globalPolicy()
        policy.postPasteActions = selectedGlobalPostPasteActionMode()
        policyStore.setGlobalPolicy(policy)
        reload()
    }

    @objc func globalForcePlainTextChanged() {
        var policy = policyStore.globalPolicy()
        policy.forcePlainText = selectedGlobalForcePlainText()
        policyStore.setGlobalPolicy(policy)
        reload()
    }

    private func applyGlobalShortcut(_ recorded: DevTypeShortcut?) {
        var policy = policyStore.globalPolicy()
        if let recorded {
            guard let pasteShortcut = PasteShortcut(shortcut: recorded) else {
                showFeedback(loc.s("shortcut.needsModifier"))
                reload()
                return
            }
            policy.pasteShortcut = pasteShortcut
        } else {
            policy.pasteShortcut = nil
        }
        clearFeedback()
        policyStore.setGlobalPolicy(policy)
        reload()
    }

    @objc private func resetGlobalShortcutTapped() {
        var policy = policyStore.globalPolicy()
        policy.pasteShortcut = nil
        policyStore.setGlobalPolicy(policy)
        clearFeedback()
        reload()
    }

    @objc private func clearAppShortcutTapped() {
        appShortcutRecorder.setShortcut(nil)
        appResetShortcutButton.isEnabled = false
    }

    @objc private func quickActionTapped() {
        guard let bundleID = tracker.lastExternalApp?.bundleIdentifier else { return }
        bundleIDField.stringValue = bundleID
        clearFeedback()
    }

    @objc private func chooseAppTapped() {
        AppBundlePicker.present(from: window, prompt: loc.s("appscope.chooseApp")) { [weak self] bundleIDs in
            guard let first = bundleIDs.first else { return }
            self?.bundleIDField.stringValue = first
            self?.clearFeedback()
        }
    }

    @objc func saveRuleTapped() {
        let rawBundleID = bundleIDField.stringValue
        guard let canonical = AppInjectionPolicyStore.normalizeBundleID(rawBundleID) else {
            showFeedback(loc.s("prefs.general.deliveryRules.error.emptyBundleID"))
            return
        }
        if let selfID = excludedSelfBundleID()?.trimmingCharacters(in: .whitespacesAndNewlines),
           !selfID.isEmpty,
           canonical.caseInsensitiveCompare(selfID) == .orderedSame {
            showFeedback(loc.s("applist.error.selfExcluded"))
            return
        }

        let pasteShortcut: PasteShortcut?
        if let recorded = appShortcutRecorder.shortcut {
            guard let converted = PasteShortcut(shortcut: recorded) else {
                showFeedback(loc.s("shortcut.needsModifier"))
                return
            }
            pasteShortcut = converted
        } else {
            pasteShortcut = nil
        }

        let settleParse = parseSettleDelayInput()
        guard settleParse.valid else {
            showFeedback(loc.s("prefs.general.deliveryRules.error.invalidSettleDelay"))
            return
        }

        let triggerParse = parseAppExpansionPolicyInput()
        guard triggerParse.valid else {
            showFeedback(loc.s("prefs.general.deliveryRules.error.emptyCustomDelimiters"))
            return
        }

        let policy = AppInjectionPolicy(
            backend: selectedBackend(in: appBackendPopup),
            pasteShortcut: pasteShortcut,
            postPasteActions: selectedAppPostPasteActionMode(),
            forcePlainText: selectedAppForcePlainText(),
            expansionPolicy: triggerParse.policy
        )
        policyStore.setPolicy(policy, for: canonical)
        timingStore.setPostPasteSettleProfile(settleParse.seconds, forBundleID: canonical)
        DevTypeLog.app.info(
            "[Prefs] saved delivery rule for \(DevTypeLog.boundedPublicIdentifier(canonical, label: "bundleID"), privacy: .public)"
        )
        clearFeedback()
        bundleIDField.stringValue = ""
        selectBackend(.auto, in: appBackendPopup)
        appShortcutRecorder.setShortcut(nil)
        appResetShortcutButton.isEnabled = false
        selectAppPostPasteActionMode(nil)
        selectAppForcePlainText(nil)
        selectAppExpansionPolicy(nil)
        appSettleDelayField.stringValue = ""
        reload()
    }

    @objc func removeSelectedRuleTapped() {
        let row = rulesTableView.selectedRow
        guard row >= 0, row < rules.count else { return }
        let bundleID = rules[row].bundleID
        policyStore.removePolicy(for: bundleID)
        timingStore.setPostPasteSettleProfile(nil, forBundleID: bundleID)
        clearFeedback()
        reload()
    }

    // MARK: - NSTableViewDataSource / NSTableViewDelegate

    func numberOfRows(in tableView: NSTableView) -> Int {
        rules.count
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard row >= 0, row < rules.count else { return nil }
        let entry = rules[row]
        let shortcutLabel = entry.policy.pasteShortcut?.devTypeShortcut.displayString
            ?? loc.s("prefs.general.deliveryRules.defaultShortcutLabel")
        var parts = [
            backendTitle(for: entry.policy.backend),
            shortcutLabel
        ]
        if let postPasteActions = entry.policy.postPasteActions {
            parts.append(postPasteActionTitle(for: postPasteActions))
        }
        if let forcePlainText = entry.policy.forcePlainText {
            parts.append(forcePlainTextTitle(for: forcePlainText))
        }
        if let expansionPolicy = entry.policy.expansionPolicy {
            parts.append(expansionPolicySummary(for: expansionPolicy))
        }
        if let settleSeconds = timingStore.persistedPostPasteSettleProfile(forBundleID: entry.bundleID) {
            let settleMs = Int((settleSeconds * 1000).rounded())
            parts.append(loc.s("prefs.general.deliveryRules.settleDelayValue", settleMs))
        }
        let summary = "\(entry.bundleID) — \(parts.joined(separator: " · "))"

        let identifier = NSUserInterfaceItemIdentifier("deliveryRuleRow")
        let label: NSTextField
        if let reused = tableView.makeView(withIdentifier: identifier, owner: self) as? NSTextField {
            label = reused
        } else {
            label = NSTextField(labelWithString: "")
            label.identifier = identifier
            label.lineBreakMode = .byTruncatingTail
            label.dtBindFont(style: .caption2, family: .monospaced)
        }
        label.stringValue = summary
        label.textColor = DevTypeTheme.textPrimary
        label.setAccessibilityLabel(summary)
        return label
    }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        let rowView = RoundedSelectionRowView.dequeue(from: tableView, owner: self)
        rowView.selectionRadius = 5
        rowView.selectionInset = NSEdgeInsets(top: 1, left: 2, bottom: 1, right: 2)
        return rowView
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        refreshRemoveButton()
        let row = rulesTableView.selectedRow
        guard row >= 0, row < rules.count else { return }
        let entry = rules[row]
        bundleIDField.stringValue = entry.bundleID
        selectBackend(entry.policy.backend, in: appBackendPopup)
        appShortcutRecorder.setShortcut(entry.policy.pasteShortcut?.devTypeShortcut)
        appResetShortcutButton.isEnabled = entry.policy.pasteShortcut != nil
        selectAppPostPasteActionMode(entry.policy.postPasteActions)
        selectAppForcePlainText(entry.policy.forcePlainText)
        selectAppExpansionPolicy(entry.policy.expansionPolicy)
        if let settleSeconds = timingStore.persistedPostPasteSettleProfile(forBundleID: entry.bundleID) {
            appSettleDelayField.stringValue = "\(Int((settleSeconds * 1000).rounded()))"
        } else {
            appSettleDelayField.stringValue = ""
        }
        clearFeedback()
    }
}
