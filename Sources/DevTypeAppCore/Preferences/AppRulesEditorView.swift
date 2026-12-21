import AppKit
import ExpanderEngine

/// Native AppKit editor consolidating global app filter mode (`allExcept` vs. `onlyListed`),
/// global delivery defaults, and per-app rules (enablement, optional trigger/delimiter override,
/// optional delivery policy, and optional post-paste settle delay) in a single preferences card.
final class AppRulesEditorView: NSView, NSTableViewDataSource, NSTableViewDelegate {

    private let ruleStore: AppRuleStore
    private let legacyPolicyStore: AppInjectionPolicyStore?
    private let timingStore: InjectTimingStore
    private let tracker: LastExternalAppTracker
    private let loc = LocalizationManager.shared
    private let announcement: (String) -> Void
    private let feedbackSound: () -> Void
    private let excludedSelfBundleID: () -> String?

    let filterModePopup = DevTypeTheme.makePopUpButton()
    private let filterModeHintLabel = DevTypeTheme.makeLabel(
        "",
        style: .micro,
        color: DevTypeTheme.textTertiary,
        wrapping: true
    )

    let cloudEgressModePopup = DevTypeTheme.makePopUpButton()
    private let cloudEgressModeHintLabel = DevTypeTheme.makeLabel(
        "",
        style: .micro,
        color: DevTypeTheme.textTertiary,
        wrapping: true
    )

    let globalBackendPopup = DevTypeTheme.makePopUpButton()
    let globalShortcutRecorder: ShortcutRecorderView
    private(set) var globalResetShortcutButton: CapsuleButton!
    let globalPostPasteActionsPopup = DevTypeTheme.makePopUpButton()
    let globalForcePlainTextPopup = DevTypeTheme.makePopUpButton()

    let rulesTableView = NSTableView()
    let bundleIDField = NSTextField()
    let appStatusPopup = DevTypeTheme.makePopUpButton()
    let appTriggerModePopup = DevTypeTheme.makePopUpButton()
    let appDelimiterSetPopup = DevTypeTheme.makePopUpButton()
    let appCustomDelimitersField = NSTextField()
    let appBackendPopup = DevTypeTheme.makePopUpButton()
    let appShortcutRecorder: ShortcutRecorderView
    private(set) var appResetShortcutButton: CapsuleButton!
    let appPostPasteActionsPopup = DevTypeTheme.makePopUpButton()
    let appForcePlainTextPopup = DevTypeTheme.makePopUpButton()
    let appCloudEgressPopup = DevTypeTheme.makePopUpButton()
    let appSettleDelayField = NSTextField()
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

    private var appDelimiterRow: NSStackView?
    private var rules: [(bundleID: String, rule: AppRule)] = []
    private var trackerToken: UUID?
    private var keyWindowObserver: NSObjectProtocol?

    var validationFeedback: String? {
        feedbackBanner.isHidden ? nil : feedbackLabel.stringValue
    }

    init(
        ruleStore: AppRuleStore = .shared,
        legacyPolicyStore: AppInjectionPolicyStore? = nil,
        timingStore: InjectTimingStore = .shared,
        tracker: LastExternalAppTracker = .shared,
        excludedSelfBundleID: @escaping () -> String? = { Bundle.main.bundleIdentifier },
        announcement: @escaping (String) -> Void = DevTypeAccessibility.announce,
        feedbackSound: @escaping () -> Void = { NSSound.beep() }
    ) {
        self.ruleStore = ruleStore
        self.legacyPolicyStore = legacyPolicyStore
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

    // MARK: - Store Bridging

    private func currentGlobalDeliveryPolicy() -> AppInjectionPolicy {
        if let legacyPolicyStore {
            return legacyPolicyStore.globalPolicy()
        }
        return ruleStore.globalInjectionPolicy()
    }

    private func updateGlobalDeliveryPolicy(_ policy: AppInjectionPolicy) {
        if let legacyPolicyStore {
            legacyPolicyStore.setGlobalPolicy(policy)
        } else {
            ruleStore.setGlobalInjectionPolicy(policy)
        }
    }

    // MARK: - Reload

    func reload() {
        let mode = ruleStore.filterMode()
        selectFilterMode(mode)
        updateFilterModeHint(for: mode)

        let egressMode = ruleStore.cloudEgressMode()
        selectCloudEgressMode(egressMode)
        updateCloudEgressModeHint(for: egressMode)

        let global = currentGlobalDeliveryPolicy()
        selectBackend(global.backend, in: globalBackendPopup)
        globalShortcutRecorder.setShortcut(global.pasteShortcut?.devTypeShortcut)
        globalResetShortcutButton.isEnabled = global.pasteShortcut != nil
        selectGlobalPostPasteActionMode(global.postPasteActions ?? .disabled)
        selectGlobalForcePlainText(global.forcePlainText ?? false)

        rules = ruleStore.allRules()
        rulesTableView.reloadData()
        emptyLabel.stringValue = rules.isEmpty ? loc.s("prefs.general.appRules.empty") : ""
        emptyLabel.isHidden = !rules.isEmpty
        refreshQuickAction()
        refreshRemoveButton()
        updateDelimiterControlsVisibility()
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
        configureFilterModePopup()
        let filterModeLabel = DevTypeTheme.makeLabel(
            loc.s("prefs.general.appRules.filterMode"),
            style: .caption,
            color: DevTypeTheme.textSecondary
        )
        let filterModeRow = NSStackView(views: [filterModeLabel, filterModePopup])
        filterModeRow.orientation = .horizontal
        filterModeRow.alignment = .centerY
        filterModeRow.spacing = 8
        filterModeRow.translatesAutoresizingMaskIntoConstraints = false

        filterModeHintLabel.translatesAutoresizingMaskIntoConstraints = false

        configureCloudEgressModePopup()
        let cloudEgressModeLabel = DevTypeTheme.makeLabel(
            loc.s("prefs.general.appRules.cloudEgressMode"),
            style: .caption,
            color: DevTypeTheme.textSecondary
        )
        let cloudEgressModeRow = NSStackView(views: [cloudEgressModeLabel, cloudEgressModePopup])
        cloudEgressModeRow.orientation = .horizontal
        cloudEgressModeRow.alignment = .centerY
        cloudEgressModeRow.spacing = 8
        cloudEgressModeRow.translatesAutoresizingMaskIntoConstraints = false

        cloudEgressModeHintLabel.translatesAutoresizingMaskIntoConstraints = false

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
            loc.s("prefs.general.appRules.perAppSection"),
            style: .footnote,
            weight: .semibold,
            color: DevTypeTheme.textPrimary
        )
        perAppSectionLabel.translatesAutoresizingMaskIntoConstraints = false

        configureRulesTable()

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

        configureAppStatusPopup()
        configureAppTriggerModePopup()
        let appStatusLabel = DevTypeTheme.makeLabel(
            loc.s("prefs.general.appRules.status"),
            style: .caption,
            color: DevTypeTheme.textSecondary
        )
        let appTriggerModeLabel = DevTypeTheme.makeLabel(
            loc.s("prefs.general.appRules.triggerMode"),
            style: .caption,
            color: DevTypeTheme.textSecondary
        )
        let appBehaviorRow = NSStackView(views: [
            appStatusLabel,
            appStatusPopup,
            appTriggerModeLabel,
            appTriggerModePopup
        ])
        appBehaviorRow.orientation = .horizontal
        appBehaviorRow.alignment = .centerY
        appBehaviorRow.spacing = 8
        appBehaviorRow.translatesAutoresizingMaskIntoConstraints = false

        configureAppDelimiterSetPopup()
        appCustomDelimitersField.translatesAutoresizingMaskIntoConstraints = false
        appCustomDelimitersField.placeholderString = loc.s("prefs.general.appRules.customDelimiters.placeholder")
        appCustomDelimitersField.dtBindFont(style: .footnote)
        appCustomDelimitersField.setAccessibilityLabel(loc.s("prefs.general.appRules.customDelimiters"))
        appCustomDelimitersField.target = self
        appCustomDelimitersField.action = #selector(saveRuleTapped)
        appCustomDelimitersField.widthAnchor.constraint(greaterThanOrEqualToConstant: 110).isActive = true

        let appDelimiterSetLabel = DevTypeTheme.makeLabel(
            loc.s("prefs.general.appRules.delimiterSet"),
            style: .caption,
            color: DevTypeTheme.textSecondary
        )
        let delimiterRow = NSStackView(views: [
            appDelimiterSetLabel,
            appDelimiterSetPopup,
            appCustomDelimitersField
        ])
        delimiterRow.orientation = .horizontal
        delimiterRow.alignment = .centerY
        delimiterRow.spacing = 8
        delimiterRow.translatesAutoresizingMaskIntoConstraints = false
        appDelimiterRow = delimiterRow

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

        configureAppCloudEgressPopup()
        let appCloudEgressLabel = DevTypeTheme.makeLabel(
            loc.s("prefs.general.appRules.cloudEgress"),
            style: .caption,
            color: DevTypeTheme.textSecondary
        )
        let appCloudEgressRow = NSStackView(views: [
            appCloudEgressLabel,
            appCloudEgressPopup
        ])
        appCloudEgressRow.orientation = .horizontal
        appCloudEgressRow.alignment = .centerY
        appCloudEgressRow.spacing = 8
        appCloudEgressRow.translatesAutoresizingMaskIntoConstraints = false

        saveRuleButton = CapsuleButton(
            title: loc.s("prefs.general.appRules.saveRule"),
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
            filterModeRow,
            filterModeHintLabel,
            cloudEgressModeRow,
            cloudEgressModeHintLabel,
            globalSectionLabel,
            globalControlsRow,
            globalPostPasteRow,
            globalForcePlainTextRow,
            unicodeHint,
            postPasteHint,
            perAppSectionLabel,
            tableContainer,
            appPickerRow,
            appBehaviorRow,
            delimiterRow,
            appRuleControlsRow,
            appPostPasteRow,
            appForcePlainTextRow,
            appCloudEgressRow,
            actionRow,
            feedbackBanner
        ])
        rootStack.orientation = .vertical
        rootStack.alignment = .leading
        rootStack.spacing = 8
        rootStack.detachesHiddenViews = true
        rootStack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(rootStack)

        NSLayoutConstraint.activate([
            rootStack.topAnchor.constraint(equalTo: topAnchor),
            rootStack.leadingAnchor.constraint(equalTo: leadingAnchor),
            rootStack.trailingAnchor.constraint(equalTo: trailingAnchor),
            rootStack.bottomAnchor.constraint(equalTo: bottomAnchor),
            filterModeHintLabel.widthAnchor.constraint(equalTo: rootStack.widthAnchor),
            cloudEgressModeHintLabel.widthAnchor.constraint(equalTo: rootStack.widthAnchor),
            unicodeHint.widthAnchor.constraint(equalTo: rootStack.widthAnchor),
            postPasteHint.widthAnchor.constraint(equalTo: rootStack.widthAnchor),
            tableContainer.widthAnchor.constraint(equalTo: rootStack.widthAnchor),
            appPickerRow.widthAnchor.constraint(equalTo: rootStack.widthAnchor),
            feedbackBanner.widthAnchor.constraint(equalTo: rootStack.widthAnchor)
        ])

        applyDynamicLayerColors()
    }

    private func configureRulesTable() {
        rulesTableView.headerView = nil
        rulesTableView.dtBindRowHeight(base: 24)
        rulesTableView.backgroundColor = .clear
        rulesTableView.gridStyleMask = []
        rulesTableView.usesAlternatingRowBackgroundColors = false
        rulesTableView.allowsMultipleSelection = false
        rulesTableView.dataSource = self
        rulesTableView.delegate = self
        rulesTableView.addTableColumn(NSTableColumn(
            identifier: NSUserInterfaceItemIdentifier("appRule")
        ))
        rulesTableView.setAccessibilityLabel(loc.s("prefs.general.appRules.perAppSection"))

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
        emptyLabel.stringValue = loc.s("prefs.general.appRules.empty")
        tableContainer.addSubview(scroll)
        tableContainer.addSubview(emptyLabel)

        NSLayoutConstraint.activate([
            tableContainer.heightAnchor.constraint(equalToConstant: 120),
            scroll.topAnchor.constraint(equalTo: tableContainer.topAnchor, constant: 4),
            scroll.leadingAnchor.constraint(equalTo: tableContainer.leadingAnchor, constant: 6),
            scroll.trailingAnchor.constraint(equalTo: tableContainer.trailingAnchor, constant: -6),
            scroll.bottomAnchor.constraint(equalTo: tableContainer.bottomAnchor, constant: -4),
            emptyLabel.centerYAnchor.constraint(equalTo: tableContainer.centerYAnchor),
            emptyLabel.leadingAnchor.constraint(greaterThanOrEqualTo: tableContainer.leadingAnchor, constant: 16),
            emptyLabel.trailingAnchor.constraint(lessThanOrEqualTo: tableContainer.trailingAnchor, constant: -16),
            emptyLabel.centerXAnchor.constraint(equalTo: tableContainer.centerXAnchor)
        ])
    }

    // MARK: - Popup Configuration Helpers

    private func configureFilterModePopup() {
        filterModePopup.translatesAutoresizingMaskIntoConstraints = false
        filterModePopup.removeAllItems()
        for mode in AppFilterMode.allCases {
            filterModePopup.addItem(withTitle: filterModeTitle(for: mode))
            filterModePopup.lastItem?.representedObject = mode.rawValue
        }
        filterModePopup.target = self
        filterModePopup.action = #selector(filterModeChanged)
        filterModePopup.setAccessibilityLabel(loc.s("prefs.general.appRules.filterMode"))
    }

    private func selectFilterMode(_ mode: AppFilterMode) {
        for (index, item) in AppFilterMode.allCases.enumerated() where item == mode {
            filterModePopup.selectItem(at: index)
            return
        }
    }

    private func selectedFilterMode() -> AppFilterMode {
        guard let raw = filterModePopup.selectedItem?.representedObject as? String,
              let mode = AppFilterMode(rawValue: raw) else {
            return .allExcept
        }
        return mode
    }

    private func filterModeTitle(for mode: AppFilterMode) -> String {
        switch mode {
        case .allExcept: return loc.s("prefs.general.appRules.filterMode.allExcept")
        case .onlyListed: return loc.s("prefs.general.appRules.filterMode.onlyListed")
        }
    }

    private func updateFilterModeHint(for mode: AppFilterMode) {
        switch mode {
        case .allExcept:
            filterModeHintLabel.stringValue = loc.s("prefs.general.appRules.filterMode.hint.allExcept")
        case .onlyListed:
            filterModeHintLabel.stringValue = loc.s("prefs.general.appRules.filterMode.hint.onlyListed")
        }
    }

    private func configureCloudEgressModePopup() {
        cloudEgressModePopup.translatesAutoresizingMaskIntoConstraints = false
        cloudEgressModePopup.removeAllItems()
        for mode in CloudEgressMode.allCases {
            cloudEgressModePopup.addItem(withTitle: cloudEgressModeTitle(for: mode))
            cloudEgressModePopup.lastItem?.representedObject = mode.rawValue
        }
        cloudEgressModePopup.target = self
        cloudEgressModePopup.action = #selector(cloudEgressModeChanged)
        cloudEgressModePopup.setAccessibilityLabel(loc.s("prefs.general.appRules.cloudEgressMode"))
    }

    private func selectCloudEgressMode(_ mode: CloudEgressMode) {
        for (index, item) in CloudEgressMode.allCases.enumerated() where item == mode {
            cloudEgressModePopup.selectItem(at: index)
            return
        }
    }

    private func selectedCloudEgressMode() -> CloudEgressMode {
        guard let raw = cloudEgressModePopup.selectedItem?.representedObject as? String,
              let mode = CloudEgressMode(rawValue: raw) else {
            return .allExceptBlocked
        }
        return mode
    }

    private func cloudEgressModeTitle(for mode: CloudEgressMode) -> String {
        switch mode {
        case .allExceptBlocked: return loc.s("prefs.general.appRules.cloudEgressMode.allExceptBlocked")
        case .onlyListed: return loc.s("prefs.general.appRules.cloudEgressMode.onlyListed")
        }
    }

    private func updateCloudEgressModeHint(for mode: CloudEgressMode) {
        switch mode {
        case .allExceptBlocked:
            cloudEgressModeHintLabel.stringValue = loc.s("prefs.general.appRules.cloudEgressMode.hint.allExceptBlocked")
        case .onlyListed:
            cloudEgressModeHintLabel.stringValue = loc.s("prefs.general.appRules.cloudEgressMode.hint.onlyListed")
        }
    }

    private func configureAppCloudEgressPopup() {
        appCloudEgressPopup.translatesAutoresizingMaskIntoConstraints = false
        appCloudEgressPopup.removeAllItems()
        appCloudEgressPopup.addItem(withTitle: loc.s("prefs.general.appRules.cloudEgress.inherit"))
        appCloudEgressPopup.lastItem?.representedObject = nil
        appCloudEgressPopup.addItem(withTitle: loc.s("prefs.general.appRules.cloudEgress.allow"))
        appCloudEgressPopup.lastItem?.representedObject = true
        appCloudEgressPopup.addItem(withTitle: loc.s("prefs.general.appRules.cloudEgress.block"))
        appCloudEgressPopup.lastItem?.representedObject = false
        appCloudEgressPopup.setAccessibilityLabel(loc.s("prefs.general.appRules.cloudEgress"))
        selectAppCloudEgress(nil)
    }

    private func selectAppCloudEgress(_ allowed: Bool?) {
        guard let allowed else {
            appCloudEgressPopup.selectItem(at: 0)
            return
        }
        appCloudEgressPopup.selectItem(at: allowed ? 1 : 2)
    }

    private func selectedAppCloudEgress() -> Bool? {
        appCloudEgressPopup.selectedItem?.representedObject as? Bool
    }

    private func cloudEgressSummaryTitle(for allowed: Bool) -> String {
        allowed
            ? loc.s("prefs.general.appRules.cloudEgress.allow")
            : loc.s("prefs.general.appRules.cloudEgress.block")
    }

    private func configureAppStatusPopup() {
        appStatusPopup.translatesAutoresizingMaskIntoConstraints = false
        appStatusPopup.removeAllItems()
        appStatusPopup.addItem(withTitle: loc.s("prefs.general.appRules.status.allow"))
        appStatusPopup.lastItem?.representedObject = true
        appStatusPopup.addItem(withTitle: loc.s("prefs.general.appRules.status.disable"))
        appStatusPopup.lastItem?.representedObject = false
        appStatusPopup.setAccessibilityLabel(loc.s("prefs.general.appRules.status"))
        selectAppEnabled(true)
    }

    private func selectAppEnabled(_ enabled: Bool) {
        appStatusPopup.selectItem(at: enabled ? 0 : 1)
    }

    private func selectedAppEnabled() -> Bool {
        appStatusPopup.selectedItem?.representedObject as? Bool ?? true
    }

    private func configureAppTriggerModePopup() {
        appTriggerModePopup.translatesAutoresizingMaskIntoConstraints = false
        appTriggerModePopup.removeAllItems()
        appTriggerModePopup.addItem(withTitle: loc.s("prefs.general.appRules.triggerMode.inherit"))
        appTriggerModePopup.lastItem?.representedObject = nil
        for mode in ExpansionDelimiterMode.allCases {
            appTriggerModePopup.addItem(withTitle: triggerModeTitle(for: mode))
            appTriggerModePopup.lastItem?.representedObject = mode.rawValue
        }
        appTriggerModePopup.target = self
        appTriggerModePopup.action = #selector(appTriggerModeChanged)
        appTriggerModePopup.setAccessibilityLabel(loc.s("prefs.general.appRules.triggerMode"))
        selectAppTriggerMode(nil)
    }

    private func selectAppTriggerMode(_ mode: ExpansionDelimiterMode?) {
        guard let mode else {
            appTriggerModePopup.selectItem(at: 0)
            return
        }
        for (index, item) in ExpansionDelimiterMode.allCases.enumerated() where item == mode {
            appTriggerModePopup.selectItem(at: index + 1)
            return
        }
    }

    private func selectedAppTriggerMode() -> ExpansionDelimiterMode? {
        guard let raw = appTriggerModePopup.selectedItem?.representedObject as? String else {
            return nil
        }
        return ExpansionDelimiterMode(rawValue: raw)
    }

    private func triggerModeTitle(for mode: ExpansionDelimiterMode) -> String {
        switch mode {
        case .immediate: return loc.s("prefs.general.appRules.triggerMode.immediate")
        case .keepDelimiter: return loc.s("prefs.general.appRules.triggerMode.keepDelimiter")
        case .abandonDelimiter: return loc.s("prefs.general.appRules.triggerMode.abandonDelimiter")
        }
    }

    private enum DelimiterSetChoice: String, CaseIterable {
        case allNonWord
        case whitespaceOnly
        case custom
    }

    private func configureAppDelimiterSetPopup() {
        appDelimiterSetPopup.translatesAutoresizingMaskIntoConstraints = false
        appDelimiterSetPopup.removeAllItems()
        for choice in DelimiterSetChoice.allCases {
            appDelimiterSetPopup.addItem(withTitle: delimiterSetTitle(for: choice))
            appDelimiterSetPopup.lastItem?.representedObject = choice.rawValue
        }
        appDelimiterSetPopup.target = self
        appDelimiterSetPopup.action = #selector(appDelimiterSetChanged)
        appDelimiterSetPopup.setAccessibilityLabel(loc.s("prefs.general.appRules.delimiterSet"))
        selectAppDelimiterSet(.allNonWord)
    }

    private func selectAppDelimiterSet(_ set: DelimiterSet) {
        switch set {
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
        updateDelimiterControlsVisibility()
    }

    private func selectedDelimiterSetChoice() -> DelimiterSetChoice {
        guard let raw = appDelimiterSetPopup.selectedItem?.representedObject as? String,
              let choice = DelimiterSetChoice(rawValue: raw) else {
            return .allNonWord
        }
        return choice
    }

    private func delimiterSetTitle(for choice: DelimiterSetChoice) -> String {
        switch choice {
        case .allNonWord: return loc.s("prefs.general.appRules.delimiterSet.allNonWord")
        case .whitespaceOnly: return loc.s("prefs.general.appRules.delimiterSet.whitespaceOnly")
        case .custom: return loc.s("prefs.general.appRules.delimiterSet.custom")
        }
    }

    private func updateDelimiterControlsVisibility() {
        let mode = selectedAppTriggerMode()
        let showDelimiterRow = mode?.requiresDelimiter == true
        appDelimiterRow?.isHidden = !showDelimiterRow
        let showCustomField = showDelimiterRow && selectedDelimiterSetChoice() == .custom
        appCustomDelimitersField.isHidden = !showCustomField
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

    private func parseSettleDelayInput() -> (valid: Bool, seconds: TimeInterval?) {
        let trimmed = appSettleDelayField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return (true, nil)
        }
        guard let milliseconds = Double(trimmed),
              milliseconds.isFinite,
              milliseconds > 0,
              let clamped = InjectTiming.clampedOptionalPostPasteSettle(milliseconds / 1_000.0) else {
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

    @objc func filterModeChanged() {
        let mode = selectedFilterMode()
        ruleStore.setFilterMode(mode)
        updateFilterModeHint(for: mode)
        reload()
    }

    @objc func cloudEgressModeChanged() {
        let mode = selectedCloudEgressMode()
        ruleStore.setCloudEgressMode(mode)
        updateCloudEgressModeHint(for: mode)
        reload()
    }

    @objc func globalBackendChanged() {
        var policy = currentGlobalDeliveryPolicy()
        policy.backend = selectedBackend(in: globalBackendPopup)
        updateGlobalDeliveryPolicy(policy)
        reload()
    }

    @objc func globalPostPasteActionsChanged() {
        var policy = currentGlobalDeliveryPolicy()
        policy.postPasteActions = selectedGlobalPostPasteActionMode()
        updateGlobalDeliveryPolicy(policy)
        reload()
    }

    @objc func globalForcePlainTextChanged() {
        var policy = currentGlobalDeliveryPolicy()
        policy.forcePlainText = selectedGlobalForcePlainText()
        updateGlobalDeliveryPolicy(policy)
        reload()
    }

    private func applyGlobalShortcut(_ recorded: DevTypeShortcut?) {
        var policy = currentGlobalDeliveryPolicy()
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
        updateGlobalDeliveryPolicy(policy)
        reload()
    }

    @objc private func resetGlobalShortcutTapped() {
        var policy = currentGlobalDeliveryPolicy()
        policy.pasteShortcut = nil
        updateGlobalDeliveryPolicy(policy)
        clearFeedback()
        reload()
    }

    @objc func appTriggerModeChanged() {
        updateDelimiterControlsVisibility()
    }

    @objc func appDelimiterSetChanged() {
        updateDelimiterControlsVisibility()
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
        guard let canonical = AppRuleStore.normalizeBundleID(rawBundleID) else {
            showFeedback(loc.s("prefs.general.deliveryRules.error.emptyBundleID"))
            return
        }
        if let selfID = excludedSelfBundleID()?.trimmingCharacters(in: .whitespacesAndNewlines),
           !selfID.isEmpty,
           canonical.caseInsensitiveCompare(selfID) == .orderedSame {
            showFeedback(loc.s("applist.error.selfExcluded"))
            return
        }

        let expansionPolicy: ExpansionPolicy?
        if let triggerMode = selectedAppTriggerMode() {
            if triggerMode.requiresDelimiter {
                switch selectedDelimiterSetChoice() {
                case .allNonWord:
                    expansionPolicy = ExpansionPolicy(delimiterMode: triggerMode, delimiterSet: .allNonWord)
                case .whitespaceOnly:
                    expansionPolicy = ExpansionPolicy(delimiterMode: triggerMode, delimiterSet: .whitespaceOnly)
                case .custom:
                    let customChars = appCustomDelimitersField.stringValue
                    guard !customChars.isEmpty else {
                        showFeedback(loc.s("prefs.general.appRules.error.emptyCustomDelimiters"))
                        return
                    }
                    expansionPolicy = ExpansionPolicy(delimiterMode: triggerMode, delimiterSet: .custom(customChars))
                }
            } else {
                expansionPolicy = ExpansionPolicy(delimiterMode: triggerMode, delimiterSet: .allNonWord)
            }
        } else {
            expansionPolicy = nil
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

        // This editor has no keystroke/backspace delay fields: keep whatever pacing the rule already
        // carries (set by the Delivery Rules editor or migrated from injection-policies.json).
        let existingDelivery = ruleStore.injectionPolicy(for: canonical)
        let candidateDelivery = AppInjectionPolicy(
            backend: selectedBackend(in: appBackendPopup),
            pasteShortcut: pasteShortcut,
            postPasteActions: selectedAppPostPasteActionMode(),
            forcePlainText: selectedAppForcePlainText(),
            keystrokeDelayMs: existingDelivery?.keystrokeDelayMs,
            backspaceDelayMs: existingDelivery?.backspaceDelayMs
        )
        let deliveryPolicy: AppInjectionPolicy? = candidateDelivery == .default ? nil : candidateDelivery

        let rule = AppRule(
            enabled: selectedAppEnabled(),
            expansionPolicy: expansionPolicy,
            injectionPolicy: deliveryPolicy,
            cloudEgressAllowed: selectedAppCloudEgress()
        )
        ruleStore.setRule(rule, for: canonical)
        if let legacyPolicyStore {
            if let deliveryPolicy {
                legacyPolicyStore.setPolicy(deliveryPolicy, for: canonical)
            } else {
                legacyPolicyStore.removePolicy(for: canonical)
            }
        }
        timingStore.setPostPasteSettleProfile(settleParse.seconds, forBundleID: canonical)
        DevTypeLog.app.info(
            "[Prefs] saved app rule for \(DevTypeLog.boundedPublicIdentifier(canonical, label: "bundleID"), privacy: .public)"
        )
        clearFeedback()
        resetForm()
        reload()
    }

    private func resetForm() {
        bundleIDField.stringValue = ""
        selectAppEnabled(true)
        selectAppTriggerMode(nil)
        selectAppDelimiterSet(.allNonWord)
        selectBackend(.auto, in: appBackendPopup)
        appShortcutRecorder.setShortcut(nil)
        appResetShortcutButton.isEnabled = false
        selectAppPostPasteActionMode(nil)
        selectAppForcePlainText(nil)
        selectAppCloudEgress(nil)
        appSettleDelayField.stringValue = ""
        updateDelimiterControlsVisibility()
    }

    @objc func removeSelectedRuleTapped() {
        let row = rulesTableView.selectedRow
        guard row >= 0, row < rules.count else { return }
        let bundleID = rules[row].bundleID
        ruleStore.removeRule(for: bundleID)
        legacyPolicyStore?.removePolicy(for: bundleID)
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
        var parts: [String] = [
            entry.rule.enabled
                ? loc.s("prefs.general.appRules.status.allow")
                : loc.s("prefs.general.appRules.status.disable")
        ]
        if let expansion = entry.rule.expansionPolicy {
            parts.append(triggerModeTitle(for: expansion.delimiterMode))
        }
        if let delivery = entry.rule.injectionPolicy {
            if delivery.backend != .auto {
                parts.append(backendTitle(for: delivery.backend))
            }
            if let shortcut = delivery.pasteShortcut {
                parts.append(shortcut.devTypeShortcut.displayString)
            }
            if let postPasteActions = delivery.postPasteActions {
                parts.append(postPasteActionTitle(for: postPasteActions))
            }
            if let forcePlainText = delivery.forcePlainText {
                parts.append(forcePlainTextTitle(for: forcePlainText))
            }
        }
        if let cloudAllowed = entry.rule.cloudEgressAllowed {
            parts.append(cloudEgressSummaryTitle(for: cloudAllowed))
        }
        if let settleSeconds = timingStore.persistedPostPasteSettleProfile(forBundleID: entry.bundleID) {
            let settleMs = Int((settleSeconds * 1_000).rounded())
            parts.append(loc.s("prefs.general.deliveryRules.settleDelayValue", settleMs))
        }
        let summary = "\(entry.bundleID) — \(parts.joined(separator: " · "))"

        let identifier = NSUserInterfaceItemIdentifier("appRuleRow")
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
        selectAppEnabled(entry.rule.enabled)
        if let expansion = entry.rule.expansionPolicy {
            selectAppTriggerMode(expansion.delimiterMode)
            selectAppDelimiterSet(expansion.delimiterSet)
        } else {
            selectAppTriggerMode(nil)
            selectAppDelimiterSet(.allNonWord)
        }
        let delivery = entry.rule.injectionPolicy ?? .default
        selectBackend(delivery.backend, in: appBackendPopup)
        appShortcutRecorder.setShortcut(delivery.pasteShortcut?.devTypeShortcut)
        appResetShortcutButton.isEnabled = delivery.pasteShortcut != nil
        selectAppPostPasteActionMode(delivery.postPasteActions)
        selectAppForcePlainText(delivery.forcePlainText)
        selectAppCloudEgress(entry.rule.cloudEgressAllowed)
        if let settleSeconds = timingStore.persistedPostPasteSettleProfile(forBundleID: entry.bundleID) {
            appSettleDelayField.stringValue = "\(Int((settleSeconds * 1_000).rounded()))"
        } else {
            appSettleDelayField.stringValue = ""
        }
        updateDelimiterControlsVisibility()
        clearFeedback()
    }
}
