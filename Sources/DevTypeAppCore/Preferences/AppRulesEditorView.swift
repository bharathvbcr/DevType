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

/// Native AppKit editor consolidating global app filter mode (`allExcept` vs. `onlyListed`),
/// global delivery defaults, and per-app rules (enablement, optional trigger/delimiter override,
/// optional delivery policy including keystroke/backspace pacing delays, and optional post-paste
/// settle delay) in a single preferences card.
final class AppRulesEditorView: NSView, NSTableViewDataSource, NSTableViewDelegate, NSTextFieldDelegate, ThemeReactive {

    private let ruleStore: AppRuleStore
    private let legacyPolicyStore: AppInjectionPolicyStore?
    private let timingStore: InjectTimingStore
    private let tracker: LastExternalAppTracker
    private let loc = LocalizationManager.shared
    private let announcement: (String) -> Void
    private let feedbackSound: () -> Void
    private let excludedSelfBundleID: () -> String?
    private let activeContextProvider: () -> (bundleID: String?, windowTitle: String?, browserURL: String?)

    let filterModePopup = DevTypeTheme.makePopUpButton()
    private let filterModeHintLabel = DevTypeTheme.makeLabel(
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
    let urlPatternField = NSTextField()
    let windowTitlePatternField = NSTextField()
    let appStatusPopup = DevTypeTheme.makePopUpButton()
    let appTriggerModePopup = DevTypeTheme.makePopUpButton()
    let appDelimiterSetPopup = DevTypeTheme.makePopUpButton()
    let appCustomDelimitersField = NSTextField()
    let appBackendPopup = DevTypeTheme.makePopUpButton()
    let appShortcutRecorder: ShortcutRecorderView
    private(set) var appResetShortcutButton: CapsuleButton!
    let appPostPasteActionsPopup = DevTypeTheme.makePopUpButton()
    let appForcePlainTextPopup = DevTypeTheme.makePopUpButton()
    let appAIEgressPolicyPopup = DevTypeTheme.makePopUpButton()
    let appSettleDelayField = NSTextField()
    let appKeystrokeDelayField = NSTextField()
    let appBackspaceDelayField = NSTextField()
    private(set) var quickActionButton: CapsuleButton!
    private(set) var useActiveContextButton: CapsuleButton!
    private(set) var chooseAppButton: CapsuleButton!
    private(set) var saveRuleButton: CapsuleButton!
    private(set) var moveRuleUpButton: CapsuleButton!
    private(set) var moveRuleDownButton: CapsuleButton!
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

    private var appDelimiterRow: AdaptiveFlowRow?
    private var appPickerFlowRow: AdaptiveFlowRow?
    private var flowRows: [AdaptiveFlowRow] = []
    /// Labels of every setting row, kept at one shared width so the controls start on one line.
    private var columnLabels: [(label: NSTextField, width: NSLayoutConstraint)] = []
    private var lastSnapshot: ThemeSnapshot = ThemeEngine.shared.snapshot
    private var tableHeightConstraint: NSLayoutConstraint?
    private var settleDelayWidthConstraint: NSLayoutConstraint?
    private var keystrokeDelayWidthConstraint: NSLayoutConstraint?
    private var backspaceDelayWidthConstraint: NSLayoutConstraint?
    private enum RuleRowItem {
        case app(bundleID: String, rule: AppRule)
        case context(AppContextRule)
    }

    private var rowItems: [RuleRowItem] = []
    private var appRuleCount: Int = 0
    /// Bundle ID of the stored per-app rule whose values the form is showing, if any.
    private var formRuleBundleID: String?
    /// Identifier of the stored context rule whose values the form is showing, if any.
    private var editingContextRuleID: UUID?
    private var trackerToken: UUID?
    private var keyWindowObserver: NSObjectProtocol?

    var tableContainerForTesting: NSView { tableContainer }
    var feedbackBannerForTesting: NSView { feedbackBanner }
    var feedbackLabelForTesting: NSTextField { feedbackLabel }
    var tableHeightConstraintForTesting: NSLayoutConstraint? { tableHeightConstraint }
    var settleDelayWidthConstraintForTesting: NSLayoutConstraint? { settleDelayWidthConstraint }
    var keystrokeDelayWidthConstraintForTesting: NSLayoutConstraint? { keystrokeDelayWidthConstraint }
    var backspaceDelayWidthConstraintForTesting: NSLayoutConstraint? { backspaceDelayWidthConstraint }
    var flowRowsForTesting: [AdaptiveFlowRow] { flowRows }
    var appDelimiterRowForTesting: AdaptiveFlowRow? { appDelimiterRow }

    var validationFeedback: String? {
        feedbackBanner.isHidden ? nil : feedbackLabel.stringValue
    }

    init(
        ruleStore: AppRuleStore = .shared,
        legacyPolicyStore: AppInjectionPolicyStore? = nil,
        timingStore: InjectTimingStore = .shared,
        tracker: LastExternalAppTracker = .shared,
        excludedSelfBundleID: @escaping () -> String? = { Bundle.main.bundleIdentifier },
        activeContextProvider: @escaping () -> (bundleID: String?, windowTitle: String?, browserURL: String?) = {
            let context = EventTapEngine.shared.externalFrontmostContext
            return (context.bundleID, context.windowTitle, context.browserURL)
        },
        announcement: @escaping (String) -> Void = DevTypeAccessibility.announce,
        feedbackSound: @escaping () -> Void = { NSSound.beep() }
    ) {
        self.ruleStore = ruleStore
        self.legacyPolicyStore = legacyPolicyStore
        self.timingStore = timingStore
        self.tracker = tracker
        self.excludedSelfBundleID = excludedSelfBundleID
        self.activeContextProvider = activeContextProvider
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
        ThemeEngine.shared.register(self)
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

    func applyTheme(_ snapshot: ThemeSnapshot) {
        lastSnapshot = snapshot
        tableContainer.layer?.borderWidth = snapshot.borderWidth
        feedbackBanner.layer?.borderWidth = snapshot.borderWidth
        tableHeightConstraint?.constant = snapshot.scaled(120)
        settleDelayWidthConstraint?.constant = snapshot.scaled(110)
        keystrokeDelayWidthConstraint?.constant = snapshot.scaled(110)
        backspaceDelayWidthConstraint?.constant = snapshot.scaled(110)
        applyDynamicLayerColors()
        updateLabelColumnWidth()
        needsLayout = true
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

        let global = currentGlobalDeliveryPolicy()
        selectBackend(global.backend, in: globalBackendPopup)
        globalShortcutRecorder.setShortcut(global.pasteShortcut?.devTypeShortcut)
        globalResetShortcutButton.isEnabled = global.pasteShortcut != nil
        selectGlobalPostPasteActionMode(global.postPasteActions ?? .disabled)
        selectGlobalForcePlainText(global.forcePlainText ?? false)

        let appRules = ruleStore.allRules()
        let contextRules = ruleStore.allContextRules()
        appRuleCount = appRules.count
        rowItems = appRules.map { .app(bundleID: $0.bundleID, rule: $0.rule) }
            + contextRules.map { .context($0) }
        rulesTableView.reloadData()
        emptyLabel.stringValue = rowItems.isEmpty ? loc.s("prefs.general.appRules.empty") : ""
        emptyLabel.isHidden = !rowItems.isEmpty
        refreshQuickAction()
        refreshActionButtons()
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
        useActiveContextButton.isEnabled = resolvedActiveContextPrefill() != nil
        appPickerFlowRow?.invalidateLayout()
    }

    func clearFeedback() {
        feedbackLabel.stringValue = ""
        feedbackLabel.setAccessibilityLabel("")
        feedbackLabel.setAccessibilityHelp(nil)
        feedbackBanner.isHidden = true
    }

    // MARK: - Setup

    /// One setting per row: a label in the shared column, then its controls. The row still wraps
    /// its controls under the label when the card is too narrow for both.
    private func makeSettingRow(_ titleKey: String, controls: [NSView]) -> AdaptiveFlowRow {
        let label = DevTypeTheme.makeLabel(
            loc.s(titleKey),
            style: .caption,
            color: DevTypeTheme.textSecondary
        )
        label.translatesAutoresizingMaskIntoConstraints = false
        let width = label.widthAnchor.constraint(equalToConstant: 0)
        columnLabels.append((label, width))
        let row = AdaptiveFlowRow(views: [label] + controls, horizontalSpacing: 8, rowSpacing: 8)
        flowRows.append(row)
        return row
    }

    /// Text scale and language change how wide the longest label is.
    private func updateLabelColumnWidth() {
        let widest = columnLabels.map { ceil($0.label.intrinsicContentSize.width) }.max() ?? 0
        for entry in columnLabels {
            entry.width.constant = widest
            entry.width.isActive = true
        }
        for row in flowRows {
            row.invalidateLayout()
        }
    }

    private func setupUI() {
        configureFilterModePopup()
        let filterModeRow = makeSettingRow(
            "prefs.general.appRules.filterMode",
            controls: [filterModePopup]
        )

        filterModeHintLabel.translatesAutoresizingMaskIntoConstraints = false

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

        let globalBackendRow = makeSettingRow(
            "prefs.general.deliveryRules.backend",
            controls: [globalBackendPopup]
        )
        let globalShortcutRow = makeSettingRow(
            "prefs.general.deliveryRules.pasteShortcut",
            controls: [globalShortcutRecorder, globalResetShortcutButton]
        )

        configurePostPasteActionsPopup(
            globalPostPasteActionsPopup,
            includeInheritDefault: false,
            accessibilityLabel: loc.s("prefs.general.deliveryRules.globalPostPasteActions"),
            accessibilityHelp: loc.s("prefs.general.deliveryRules.postPasteActions.help"),
            action: #selector(globalPostPasteActionsChanged)
        )
        let globalPostPasteRow = makeSettingRow(
            "prefs.general.deliveryRules.postPasteActions",
            controls: [globalPostPasteActionsPopup]
        )

        configureForcePlainTextPopup(
            globalForcePlainTextPopup,
            includeInheritDefault: false,
            accessibilityLabel: loc.s("prefs.general.deliveryRules.globalForcePlainText"),
            accessibilityHelp: loc.s("prefs.general.deliveryRules.forcePlainText.help"),
            action: #selector(globalForcePlainTextChanged)
        )
        let globalForcePlainTextRow = makeSettingRow(
            "prefs.general.deliveryRules.forcePlainText",
            controls: [globalForcePlainTextPopup]
        )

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

        // A wrapping label otherwise asks for its single-line width, which stretches the whole
        // pane and leaves the rows below with no reason to wrap.
        for label in [filterModeHintLabel, unicodeHint, postPasteHint, feedbackLabel] {
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }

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
        bundleIDField.delegate = self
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

        useActiveContextButton = CapsuleButton(
            title: loc.s("prefs.general.appRules.useActiveContext"),
            symbol: "macwindow.on.rectangle",
            style: .secondary,
            target: self,
            action: #selector(useActiveContextTapped)
        )
        useActiveContextButton.isEnabled = false

        let appPickerRow = AdaptiveFlowRow(
            views: [bundleIDField, chooseAppButton, quickActionButton, useActiveContextButton],
            horizontalSpacing: 8,
            rowSpacing: 8
        )
        appPickerFlowRow = appPickerRow
        flowRows.append(appPickerRow)

        urlPatternField.translatesAutoresizingMaskIntoConstraints = false
        urlPatternField.placeholderString = loc.s("prefs.general.appRules.urlPattern.placeholder")
        urlPatternField.dtBindFont(style: .footnote)
        urlPatternField.setAccessibilityLabel(loc.s("prefs.general.appRules.urlPattern"))
        urlPatternField.target = self
        urlPatternField.action = #selector(saveRuleTapped)
        urlPatternField.setContentHuggingPriority(.defaultLow, for: .horizontal)
        urlPatternField.widthAnchor.constraint(greaterThanOrEqualToConstant: 200).isActive = true

        windowTitlePatternField.translatesAutoresizingMaskIntoConstraints = false
        windowTitlePatternField.placeholderString = loc.s("prefs.general.appRules.windowTitlePattern.placeholder")
        windowTitlePatternField.dtBindFont(style: .footnote)
        windowTitlePatternField.setAccessibilityLabel(loc.s("prefs.general.appRules.windowTitlePattern"))
        windowTitlePatternField.target = self
        windowTitlePatternField.action = #selector(saveRuleTapped)
        windowTitlePatternField.setContentHuggingPriority(.defaultLow, for: .horizontal)
        windowTitlePatternField.widthAnchor.constraint(greaterThanOrEqualToConstant: 200).isActive = true

        let urlPatternRow = makeSettingRow(
            "prefs.general.appRules.urlPattern",
            controls: [urlPatternField]
        )
        let windowTitlePatternRow = makeSettingRow(
            "prefs.general.appRules.windowTitlePattern",
            controls: [windowTitlePatternField]
        )

        configureAppStatusPopup()
        configureAppTriggerModePopup()
        let appStatusRow = makeSettingRow(
            "prefs.general.appRules.status",
            controls: [appStatusPopup]
        )
        let appTriggerModeRow = makeSettingRow(
            "prefs.general.appRules.triggerMode",
            controls: [appTriggerModePopup]
        )

        configureAppDelimiterSetPopup()
        appCustomDelimitersField.translatesAutoresizingMaskIntoConstraints = false
        appCustomDelimitersField.placeholderString = loc.s("prefs.general.appRules.customDelimiters.placeholder")
        appCustomDelimitersField.dtBindFont(style: .footnote)
        appCustomDelimitersField.setAccessibilityLabel(loc.s("prefs.general.appRules.customDelimiters"))
        appCustomDelimitersField.target = self
        appCustomDelimitersField.action = #selector(saveRuleTapped)
        appCustomDelimitersField.widthAnchor.constraint(greaterThanOrEqualToConstant: 110).isActive = true

        let delimiterRow = makeSettingRow(
            "prefs.general.appRules.delimiterSet",
            controls: [appDelimiterSetPopup, appCustomDelimitersField]
        )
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

        let appBackendRow = makeSettingRow(
            "prefs.general.deliveryRules.backend",
            controls: [appBackendPopup]
        )
        let appShortcutRow = makeSettingRow(
            "prefs.general.deliveryRules.pasteShortcut",
            controls: [appShortcutRecorder, appResetShortcutButton]
        )

        configurePostPasteActionsPopup(
            appPostPasteActionsPopup,
            includeInheritDefault: true,
            accessibilityLabel: loc.s("prefs.general.deliveryRules.appPostPasteActions"),
            accessibilityHelp: loc.s("prefs.general.deliveryRules.postPasteActions.help"),
            action: nil
        )
        selectAppPostPasteActionMode(nil)

        let appPostPasteRow = makeSettingRow(
            "prefs.general.deliveryRules.postPasteActions",
            controls: [appPostPasteActionsPopup]
        )

        appSettleDelayField.translatesAutoresizingMaskIntoConstraints = false
        appSettleDelayField.placeholderString = loc.s("prefs.general.deliveryRules.settleDelayPlaceholder")
        appSettleDelayField.dtBindFont(style: .footnote)
        appSettleDelayField.setAccessibilityLabel(loc.s("prefs.general.deliveryRules.appSettleDelay"))
        appSettleDelayField.setAccessibilityHelp(loc.s("prefs.general.deliveryRules.settleDelay.help"))
        appSettleDelayField.target = self
        appSettleDelayField.action = #selector(saveRuleTapped)
        let settleDelayWidth = appSettleDelayField.widthAnchor.constraint(equalToConstant: lastSnapshot.scaled(110))
        settleDelayWidth.isActive = true
        settleDelayWidthConstraint = settleDelayWidth

        let appSettleDelayRow = makeSettingRow(
            "prefs.general.deliveryRules.settleDelay",
            controls: [appSettleDelayField]
        )

        appKeystrokeDelayField.translatesAutoresizingMaskIntoConstraints = false
        appKeystrokeDelayField.dtBindFont(style: .footnote)
        appKeystrokeDelayField.setAccessibilityLabel(loc.s("prefs.general.deliveryRules.appKeystrokeDelay"))
        appKeystrokeDelayField.setAccessibilityHelp(loc.s("prefs.general.deliveryRules.keystrokeDelay.help"))
        appKeystrokeDelayField.target = self
        appKeystrokeDelayField.action = #selector(saveRuleTapped)
        let keystrokeDelayWidth = appKeystrokeDelayField.widthAnchor.constraint(equalToConstant: lastSnapshot.scaled(110))
        keystrokeDelayWidth.isActive = true
        keystrokeDelayWidthConstraint = keystrokeDelayWidth

        let appKeystrokeDelayRow = makeSettingRow(
            "prefs.general.deliveryRules.keystrokeDelay",
            controls: [appKeystrokeDelayField]
        )

        appBackspaceDelayField.translatesAutoresizingMaskIntoConstraints = false
        appBackspaceDelayField.dtBindFont(style: .footnote)
        appBackspaceDelayField.setAccessibilityLabel(loc.s("prefs.general.deliveryRules.appBackspaceDelay"))
        appBackspaceDelayField.setAccessibilityHelp(loc.s("prefs.general.deliveryRules.backspaceDelay.help"))
        appBackspaceDelayField.target = self
        appBackspaceDelayField.action = #selector(saveRuleTapped)
        let backspaceDelayWidth = appBackspaceDelayField.widthAnchor.constraint(equalToConstant: lastSnapshot.scaled(110))
        backspaceDelayWidth.isActive = true
        backspaceDelayWidthConstraint = backspaceDelayWidth

        let appBackspaceDelayRow = makeSettingRow(
            "prefs.general.deliveryRules.backspaceDelay",
            controls: [appBackspaceDelayField]
        )
        updateDelayPlaceholders(for: nil)

        configureForcePlainTextPopup(
            appForcePlainTextPopup,
            includeInheritDefault: true,
            accessibilityLabel: loc.s("prefs.general.deliveryRules.appForcePlainText"),
            accessibilityHelp: loc.s("prefs.general.deliveryRules.forcePlainText.help"),
            action: nil
        )
        selectAppForcePlainText(nil)

        let appForcePlainTextRow = makeSettingRow(
            "prefs.general.deliveryRules.forcePlainText",
            controls: [appForcePlainTextPopup]
        )

        configureAppAIEgressPolicyPopup()
        let appAIEgressPolicyRow = makeSettingRow(
            "prefs.general.appRules.aiEgress",
            controls: [appAIEgressPolicyPopup]
        )

        saveRuleButton = CapsuleButton(
            title: loc.s("prefs.general.appRules.saveRule"),
            symbol: "plus",
            style: .primary,
            target: self,
            action: #selector(saveRuleTapped)
        )
        moveRuleUpButton = CapsuleButton(
            title: loc.s("prefs.general.appRules.moveUp"),
            symbol: "arrow.up",
            style: .secondary,
            target: self,
            action: #selector(moveRuleUpTapped)
        )
        moveRuleUpButton.isEnabled = false
        moveRuleDownButton = CapsuleButton(
            title: loc.s("prefs.general.appRules.moveDown"),
            symbol: "arrow.down",
            style: .secondary,
            target: self,
            action: #selector(moveRuleDownTapped)
        )
        moveRuleDownButton.isEnabled = false
        removeRuleButton = CapsuleButton(
            title: loc.s("common.remove"),
            symbol: "trash",
            style: .destructive,
            target: self,
            action: #selector(removeSelectedRuleTapped)
        )
        removeRuleButton.isEnabled = false

        let actionRow = AdaptiveFlowRow(
            views: [saveRuleButton, moveRuleUpButton, moveRuleDownButton, removeRuleButton],
            horizontalSpacing: 8,
            rowSpacing: 8
        )
        flowRows.append(actionRow)

        feedbackBanner.translatesAutoresizingMaskIntoConstraints = false
        feedbackBanner.wantsLayer = true
        feedbackBanner.layer?.cornerRadius = DevTypeTheme.Radius.control
        feedbackBanner.layer?.borderWidth = lastSnapshot.borderWidth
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
            globalSectionLabel,
            globalBackendRow,
            globalShortcutRow,
            globalPostPasteRow,
            globalForcePlainTextRow,
            unicodeHint,
            postPasteHint,
            perAppSectionLabel,
            tableContainer,
            appPickerRow,
            urlPatternRow,
            windowTitlePatternRow,
            appStatusRow,
            appTriggerModeRow,
            delimiterRow,
            appBackendRow,
            appShortcutRow,
            appPostPasteRow,
            appSettleDelayRow,
            appKeystrokeDelayRow,
            appBackspaceDelayRow,
            appForcePlainTextRow,
            appAIEgressPolicyRow,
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
            unicodeHint.widthAnchor.constraint(equalTo: rootStack.widthAnchor),
            postPasteHint.widthAnchor.constraint(equalTo: rootStack.widthAnchor),
            tableContainer.widthAnchor.constraint(equalTo: rootStack.widthAnchor),
            feedbackBanner.widthAnchor.constraint(equalTo: rootStack.widthAnchor)
        ] + flowRows.map { $0.widthAnchor.constraint(equalTo: rootStack.widthAnchor) })
        updateLabelColumnWidth()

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
        tableContainer.layer?.borderWidth = lastSnapshot.borderWidth

        emptyLabel.translatesAutoresizingMaskIntoConstraints = false
        emptyLabel.alignment = .center
        emptyLabel.maximumNumberOfLines = 2
        emptyLabel.stringValue = loc.s("prefs.general.appRules.empty")
        tableContainer.addSubview(scroll)
        tableContainer.addSubview(emptyLabel)

        let tableHeight = tableContainer.heightAnchor.constraint(equalToConstant: lastSnapshot.scaled(120))
        tableHeightConstraint = tableHeight

        NSLayoutConstraint.activate([
            tableHeight,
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
        appDelimiterRow?.invalidateLayout()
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

    private func configureAppAIEgressPolicyPopup() {
        appAIEgressPolicyPopup.translatesAutoresizingMaskIntoConstraints = false
        appAIEgressPolicyPopup.removeAllItems()
        for policy in AIEgressPolicy.allCases {
            appAIEgressPolicyPopup.addItem(withTitle: aiEgressPolicyTitle(for: policy))
            appAIEgressPolicyPopup.lastItem?.representedObject = policy.rawValue
        }
        appAIEgressPolicyPopup.setAccessibilityLabel(loc.s("prefs.general.appRules.aiEgress"))
        appAIEgressPolicyPopup.setAccessibilityHelp(loc.s("prefs.general.appRules.aiEgress.help"))
        selectAppAIEgressPolicy(nil)
    }

    private func selectAppAIEgressPolicy(_ policy: AIEgressPolicy?) {
        let target = policy ?? .inherit
        for (index, item) in AIEgressPolicy.allCases.enumerated() where item == target {
            appAIEgressPolicyPopup.selectItem(at: index)
            return
        }
    }

    private func selectedAppAIEgressPolicy() -> AIEgressPolicy? {
        guard let raw = appAIEgressPolicyPopup.selectedItem?.representedObject as? String,
              let policy = AIEgressPolicy(rawValue: raw),
              policy != .inherit else {
            return nil
        }
        return policy
    }

    private func aiEgressPolicyTitle(for policy: AIEgressPolicy) -> String {
        switch policy {
        case .inherit: return loc.s("prefs.general.appRules.aiEgress.inherit")
        case .allowCloud: return loc.s("prefs.general.appRules.aiEgress.allowCloud")
        case .localOnly: return loc.s("prefs.general.appRules.aiEgress.localOnly")
        case .blockAI: return loc.s("prefs.general.appRules.aiEgress.blockAI")
        }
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

    private func parseDelayInput(
        from field: NSTextField,
        floor: Int,
        ceiling: Int
    ) -> (valid: Bool, milliseconds: Int?) {
        let trimmed = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return (true, nil)
        }
        guard let milliseconds = Int(trimmed),
              milliseconds >= floor,
              milliseconds <= ceiling else {
            return (false, nil)
        }
        return (true, milliseconds)
    }

    private func updateDelayPlaceholders(for bundleID: String?) {
        if let preset = AppInjectionPolicyStore.builtInPacingPreset(for: bundleID) {
            appKeystrokeDelayField.placeholderString = loc.s(
                "prefs.general.deliveryRules.delayPresetPlaceholder",
                preset.keystrokeDelayMs
            )
            appBackspaceDelayField.placeholderString = loc.s(
                "prefs.general.deliveryRules.delayPresetPlaceholder",
                preset.backspaceDelayMs
            )
        } else {
            let defaultPlaceholder = loc.s("prefs.general.deliveryRules.delayDefaultPlaceholder")
            appKeystrokeDelayField.placeholderString = defaultPlaceholder
            appBackspaceDelayField.placeholderString = defaultPlaceholder
        }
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
        feedbackLabel.setAccessibilityHelp(nil)
        feedbackBanner.isHidden = false
        feedbackSound()
        announcement(message)
    }

    private func refreshActionButtons() {
        let row = rulesTableView.selectedRow
        let hasSelection = row >= 0 && row < rowItems.count
        removeRuleButton.isEnabled = hasSelection
        guard hasSelection, case .context = rowItems[row] else {
            moveRuleUpButton.isEnabled = false
            moveRuleDownButton.isEnabled = false
            return
        }
        let contextIndex = row - appRuleCount
        let contextCount = rowItems.count - appRuleCount
        moveRuleUpButton.isEnabled = contextIndex > 0
        moveRuleDownButton.isEnabled = contextIndex >= 0 && contextIndex + 1 < contextCount
    }

    // MARK: - Actions

    @objc func filterModeChanged() {
        let mode = selectedFilterMode()
        ruleStore.setFilterMode(mode)
        updateFilterModeHint(for: mode)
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
        fillBundleID(bundleID)
    }

    private func isSelfBundleID(_ bundleID: String) -> Bool {
        guard let selfID = excludedSelfBundleID()?.trimmingCharacters(in: .whitespacesAndNewlines),
              !selfID.isEmpty else {
            return false
        }
        return bundleID.caseInsensitiveCompare(selfID) == .orderedSame
    }

    private static func extractedHost(from rawURL: String?) -> String? {
        guard let trimmed = rawURL?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return nil
        }
        if let host = URL(string: trimmed)?.host, !host.isEmpty {
            return host.lowercased()
        }
        if !trimmed.contains("://"),
           let host = URL(string: "https://\(trimmed)")?.host,
           !host.isEmpty {
            return host.lowercased()
        }
        return nil
    }

    private func resolvedActiveContextPrefill() -> (bundleID: String?, urlHost: String?, windowTitle: String?)? {
        let active = activeContextProvider()
        let externalBundleID: String? = {
            if let raw = active.bundleID?.trimmingCharacters(in: .whitespacesAndNewlines),
               !raw.isEmpty,
               !isSelfBundleID(raw) {
                return raw
            }
            if let tracked = tracker.lastExternalApp?.bundleIdentifier.trimmingCharacters(in: .whitespacesAndNewlines),
               !tracked.isEmpty,
               !isSelfBundleID(tracked) {
                return tracked
            }
            return nil
        }()
        let host = Self.extractedHost(from: active.browserURL)
        let title = active.windowTitle?.trimmingCharacters(in: .whitespacesAndNewlines)
        let validTitle = (title?.isEmpty == false) ? title : nil
        guard host != nil || validTitle != nil else { return nil }
        return (externalBundleID, host, validTitle)
    }

    @objc func useActiveContextTapped() {
        guard let prefill = resolvedActiveContextPrefill() else {
            showFeedback(loc.s("prefs.general.appRules.error.noActiveContext"))
            return
        }
        formRuleBundleID = nil
        if let host = prefill.urlHost {
            urlPatternField.stringValue = host
            windowTitlePatternField.stringValue = ""
        } else if let title = prefill.windowTitle {
            windowTitlePatternField.stringValue = title
            urlPatternField.stringValue = ""
            if bundleIDField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               let bundleID = prefill.bundleID {
                bundleIDField.stringValue = bundleID
            }
        }
        clearFeedback()
    }

    @objc private func chooseAppTapped() {
        AppBundlePicker.present(from: window, prompt: loc.s("appscope.chooseApp")) { [weak self] bundleIDs in
            guard let first = bundleIDs.first else { return }
            self?.fillBundleID(first)
        }
    }

    /// Puts a picked app in the form, along with its stored rule when it has one.
    func fillBundleID(_ bundleID: String) {
        editingContextRuleID = nil
        urlPatternField.stringValue = ""
        windowTitlePatternField.stringValue = ""
        bundleIDField.stringValue = bundleID
        clearFeedback()
        if let row = ruleRow(for: bundleID) {
            showStoredRule(at: row)
        } else {
            updateDelayPlaceholders(for: bundleID)
        }
    }

    private func ruleRow(for bundleID: String) -> Int? {
        guard let canonical = AppRuleStore.normalizeBundleID(bundleID) else { return nil }
        return rowItems.firstIndex { item in
            guard case .app(let existingBundleID, _) = item else { return false }
            return existingBundleID.caseInsensitiveCompare(canonical) == .orderedSame
        }
    }

    /// Selects the row too, so Remove acts on the rule the form shows.
    private func showStoredRule(at row: Int) {
        rulesTableView.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        loadRowIntoForm(rowItems[row])
    }

    @objc func saveRuleTapped() {
        let rawBundleID = bundleIDField.stringValue
        let canonicalBundleID = AppRuleStore.normalizeBundleID(rawBundleID)
        let trimmedURL = urlPatternField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let urlPattern = trimmedURL.isEmpty ? nil : trimmedURL
        let trimmedTitle = windowTitlePatternField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let windowTitlePattern = trimmedTitle.isEmpty ? nil : trimmedTitle
        let isContextRule = editingContextRuleID != nil || urlPattern != nil || windowTitlePattern != nil

        if let canonical = canonicalBundleID, isSelfBundleID(canonical) {
            showFeedback(loc.s("applist.error.selfExcluded"))
            return
        }

        if isContextRule {
            guard canonicalBundleID != nil || urlPattern != nil || windowTitlePattern != nil else {
                showFeedback(loc.s("prefs.general.appRules.error.emptyContextRule"))
                return
            }
            if let windowTitlePattern,
               case .failure(let error) = AppRuleStore.validateWindowTitlePattern(windowTitlePattern) {
                showFeedback(loc.s("prefs.general.appRules.error.invalidRegex", error.localizedDescription))
                return
            }
        } else {
            guard let canonical = canonicalBundleID else {
                showFeedback(loc.s("prefs.general.deliveryRules.error.emptyBundleID"))
                return
            }
            // A typed or picked app may already have a rule the form never loaded, and saving would
            // replace it (AI policy included) with the form's values. Show the stored rule instead.
            if formRuleBundleID?.caseInsensitiveCompare(canonical) != .orderedSame,
               let row = ruleRow(for: canonical),
               case .app(let existingBundleID, _) = rowItems[row] {
                showStoredRule(at: row)
                showFeedback(loc.s("prefs.general.appRules.error.existingRuleLoaded", existingBundleID))
                return
            }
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

        let keystrokeParse = parseDelayInput(
            from: appKeystrokeDelayField,
            floor: InjectTiming.keystrokeDelayFloorMs,
            ceiling: InjectTiming.keystrokeDelayCeilingMs
        )
        guard keystrokeParse.valid else {
            showFeedback(loc.s("prefs.general.deliveryRules.error.invalidKeystrokeDelay"))
            return
        }

        let backspaceParse = parseDelayInput(
            from: appBackspaceDelayField,
            floor: InjectTiming.backspaceDelayFloorMs,
            ceiling: InjectTiming.backspaceDelayCeilingMs
        )
        guard backspaceParse.valid else {
            showFeedback(loc.s("prefs.general.deliveryRules.error.invalidBackspaceDelay"))
            return
        }

        if isContextRule {
            // The settle delay is stored per app, so a site or window rule cannot carry one.
            guard settleParse.seconds == nil else {
                showFeedback(loc.s("prefs.general.appRules.error.settleDelayNeedsApp"))
                return
            }
            let existingContextRule = editingContextRuleID.flatMap { ruleStore.contextRule(id: $0) }
            let candidateDelivery = AppInjectionPolicy(
                backend: selectedBackend(in: appBackendPopup),
                pasteShortcut: pasteShortcut,
                postPasteActions: selectedAppPostPasteActionMode(),
                forcePlainText: selectedAppForcePlainText(),
                keystrokeDelayMs: keystrokeParse.milliseconds,
                backspaceDelayMs: backspaceParse.milliseconds
            )
            let deliveryPolicy: AppInjectionPolicy? = candidateDelivery == .default ? nil : candidateDelivery

            var rule = existingContextRule?.rule ?? AppRule()
            rule.enabled = selectedAppEnabled()
            rule.expansionPolicy = expansionPolicy
            rule.injectionPolicy = deliveryPolicy
            rule.aiEgressPolicy = selectedAppAIEgressPolicy()

            let contextRule = AppContextRule(
                id: editingContextRuleID ?? UUID(),
                bundleID: canonicalBundleID,
                urlPattern: urlPattern,
                windowTitlePattern: windowTitlePattern,
                rule: rule
            )
            guard ruleStore.upsertContextRule(contextRule) else {
                showFeedback(loc.s("prefs.general.appRules.error.emptyContextRule"))
                return
            }
            let descriptor = contextRuleDescriptor(contextRule)
            DevTypeLog.app.info("[Prefs] saved context rule")
            clearFeedback()
            resetForm()
            reload()
            announcement(loc.s("prefs.general.appRules.announced.saved", descriptor))
            return
        }

        guard let canonical = canonicalBundleID else { return }

        let candidateDelivery = AppInjectionPolicy(
            backend: selectedBackend(in: appBackendPopup),
            pasteShortcut: pasteShortcut,
            postPasteActions: selectedAppPostPasteActionMode(),
            forcePlainText: selectedAppForcePlainText(),
            keystrokeDelayMs: keystrokeParse.milliseconds,
            backspaceDelayMs: backspaceParse.milliseconds
        )
        let deliveryPolicy: AppInjectionPolicy? = candidateDelivery == .default ? nil : candidateDelivery

        // Start from the stored rule: it carries AI and writing-style settings this form never shows.
        var rule = ruleStore.rule(for: canonical) ?? AppRule()
        rule.enabled = selectedAppEnabled()
        rule.expansionPolicy = expansionPolicy
        rule.injectionPolicy = deliveryPolicy
        rule.aiEgressPolicy = selectedAppAIEgressPolicy()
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
        announcement(loc.s("prefs.general.appRules.announced.saved", canonical))
    }

    private func resetForm() {
        formRuleBundleID = nil
        editingContextRuleID = nil
        bundleIDField.stringValue = ""
        urlPatternField.stringValue = ""
        windowTitlePatternField.stringValue = ""
        selectAppEnabled(true)
        selectAppTriggerMode(nil)
        selectAppDelimiterSet(.allNonWord)
        selectBackend(.auto, in: appBackendPopup)
        appShortcutRecorder.setShortcut(nil)
        appResetShortcutButton.isEnabled = false
        selectAppPostPasteActionMode(nil)
        selectAppForcePlainText(nil)
        selectAppAIEgressPolicy(nil)
        appSettleDelayField.stringValue = ""
        appKeystrokeDelayField.stringValue = ""
        appBackspaceDelayField.stringValue = ""
        updateDelayPlaceholders(for: nil)
        updateDelimiterControlsVisibility()
    }

    @objc func moveRuleUpTapped() {
        let row = rulesTableView.selectedRow
        guard row >= appRuleCount, row < rowItems.count else { return }
        let contextIndex = row - appRuleCount
        guard contextIndex > 0 else { return }
        ruleStore.moveContextRule(fromIndex: contextIndex, toIndex: contextIndex - 1)
        reload()
        let newRow = appRuleCount + contextIndex - 1
        rulesTableView.selectRowIndexes(IndexSet(integer: newRow), byExtendingSelection: false)
        refreshActionButtons()
    }

    @objc func moveRuleDownTapped() {
        let row = rulesTableView.selectedRow
        guard row >= appRuleCount, row < rowItems.count else { return }
        let contextIndex = row - appRuleCount
        let contextCount = rowItems.count - appRuleCount
        guard contextIndex + 1 < contextCount else { return }
        ruleStore.moveContextRule(fromIndex: contextIndex, toIndex: contextIndex + 1)
        reload()
        let newRow = appRuleCount + contextIndex + 1
        rulesTableView.selectRowIndexes(IndexSet(integer: newRow), byExtendingSelection: false)
        refreshActionButtons()
    }

    @objc func removeSelectedRuleTapped() {
        let row = rulesTableView.selectedRow
        guard row >= 0, row < rowItems.count else { return }
        switch rowItems[row] {
        case .app(let bundleID, _):
            ruleStore.removeRule(for: bundleID)
            legacyPolicyStore?.removePolicy(for: bundleID)
            timingStore.setPostPasteSettleProfile(nil, forBundleID: bundleID)
            clearFeedback()
            resetForm()
            reload()
            announcement(loc.s("prefs.general.appRules.announced.removed", bundleID))
        case .context(let contextRule):
            let descriptor = contextRuleDescriptor(contextRule)
            ruleStore.removeContextRule(id: contextRule.id)
            clearFeedback()
            resetForm()
            reload()
            announcement(loc.s("prefs.general.appRules.announced.removed", descriptor))
        }
    }

    // MARK: - NSTableViewDataSource / NSTableViewDelegate

    func numberOfRows(in tableView: NSTableView) -> Int {
        rowItems.count
    }

    private func contextRuleDescriptor(_ contextRule: AppContextRule) -> String {
        var matchers: [String] = []
        if let bundleID = contextRule.bundleID {
            matchers.append(bundleID)
        }
        if let urlPattern = contextRule.urlPattern {
            matchers.append("url:\(urlPattern)")
        }
        if let titlePattern = contextRule.windowTitlePattern {
            matchers.append("title:\(titlePattern)")
        }
        return matchers.joined(separator: " + ")
    }

    private func policySummaryParts(for rule: AppRule, bundleIDForSettle: String?) -> [String] {
        var parts: [String] = [
            rule.enabled
                ? loc.s("prefs.general.appRules.status.allow")
                : loc.s("prefs.general.appRules.status.disable")
        ]
        if let expansion = rule.expansionPolicy {
            parts.append(triggerModeTitle(for: expansion.delimiterMode))
        }
        if let delivery = rule.injectionPolicy {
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
            if let keystrokeDelayMs = delivery.keystrokeDelayMs {
                parts.append(loc.s("prefs.general.deliveryRules.keystrokeDelayValue", keystrokeDelayMs))
            }
            if let backspaceDelayMs = delivery.backspaceDelayMs {
                parts.append(loc.s("prefs.general.deliveryRules.backspaceDelayValue", backspaceDelayMs))
            }
        }
        if let aiEgressPolicy = rule.aiEgressPolicy, aiEgressPolicy != .inherit {
            parts.append(aiEgressPolicyTitle(for: aiEgressPolicy))
        }
        if let bundleIDForSettle,
           let settleSeconds = timingStore.persistedPostPasteSettleProfile(forBundleID: bundleIDForSettle) {
            let settleMs = Int((settleSeconds * 1_000).rounded())
            parts.append(loc.s("prefs.general.deliveryRules.settleDelayValue", settleMs))
        }
        return parts
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard row >= 0, row < rowItems.count else { return nil }
        let summary: String
        switch rowItems[row] {
        case .app(let bundleID, let rule):
            let parts = policySummaryParts(for: rule, bundleIDForSettle: bundleID)
            summary = "\(bundleID) — \(parts.joined(separator: " · "))"
        case .context(let contextRule):
            let parts = policySummaryParts(for: contextRule.rule, bundleIDForSettle: nil)
            let descriptor = contextRuleDescriptor(contextRule)
            summary = "[\(loc.s("prefs.general.appRules.contextBadge"))] \(descriptor) — \(parts.joined(separator: " · "))"
        }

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
        refreshActionButtons()
        let row = rulesTableView.selectedRow
        guard row >= 0, row < rowItems.count else { return }
        loadRowIntoForm(rowItems[row])
    }

    // MARK: - NSTextFieldDelegate

    func controlTextDidChange(_ obj: Notification) {
        guard let field = obj.object as? NSTextField, field === bundleIDField else { return }
        updateDelayPlaceholders(for: bundleIDField.stringValue)
    }

    private func loadRowIntoForm(_ item: RuleRowItem) {
        switch item {
        case .app(let bundleID, let rule):
            formRuleBundleID = bundleID
            editingContextRuleID = nil
            bundleIDField.stringValue = bundleID
            urlPatternField.stringValue = ""
            windowTitlePatternField.stringValue = ""
            applyRuleFieldsToForm(rule, settleBundleID: bundleID)
        case .context(let contextRule):
            formRuleBundleID = nil
            editingContextRuleID = contextRule.id
            bundleIDField.stringValue = contextRule.bundleID ?? ""
            urlPatternField.stringValue = contextRule.urlPattern ?? ""
            windowTitlePatternField.stringValue = contextRule.windowTitlePattern ?? ""
            applyRuleFieldsToForm(contextRule.rule, settleBundleID: nil)
        }
    }

    private func applyRuleFieldsToForm(_ rule: AppRule, settleBundleID: String?) {
        selectAppEnabled(rule.enabled)
        if let expansion = rule.expansionPolicy {
            selectAppTriggerMode(expansion.delimiterMode)
            selectAppDelimiterSet(expansion.delimiterSet)
        } else {
            selectAppTriggerMode(nil)
            selectAppDelimiterSet(.allNonWord)
        }
        let delivery = rule.injectionPolicy ?? .default
        selectBackend(delivery.backend, in: appBackendPopup)
        appShortcutRecorder.setShortcut(delivery.pasteShortcut?.devTypeShortcut)
        appResetShortcutButton.isEnabled = delivery.pasteShortcut != nil
        selectAppPostPasteActionMode(delivery.postPasteActions)
        selectAppForcePlainText(delivery.forcePlainText)
        selectAppAIEgressPolicy(rule.aiEgressPolicy)
        if let settleBundleID,
           let settleSeconds = timingStore.persistedPostPasteSettleProfile(forBundleID: settleBundleID) {
            appSettleDelayField.stringValue = "\(Int((settleSeconds * 1_000).rounded()))"
        } else {
            appSettleDelayField.stringValue = ""
        }
        appKeystrokeDelayField.stringValue = delivery.keystrokeDelayMs.map(String.init) ?? ""
        appBackspaceDelayField.stringValue = delivery.backspaceDelayMs.map(String.init) ?? ""
        updateDelayPlaceholders(for: bundleIDField.stringValue)
        updateDelimiterControlsVisibility()
        clearFeedback()
    }
}
